import Foundation
import CoreAudio
import CUnduckRender
import OSLog

private let log = Logger(subsystem: "io.github.sidpad03.unduck", category: "AudioRouter")

/// How fast the background gain moves, in dB per second. Every change Unduck
/// makes to the level is a ramp, linear in dB so loudness moves at an even
/// rate; none of them is a step.
///
/// Unity gain is the pivot. At unity our copy is exactly as loud as the
/// original would be without us - ducked during a call, normal after it - so a
/// graph starts there and is brought back there before it is taken away, and
/// neither the handover nor the teardown can be heard.
enum Ramp {
    /// ⌘ + Volume: one 2.5 dB step in about 30 ms. Direct, but not a click.
    static let step: Float = 80
    /// ⌘ + Mute, going silent: from the full level to the floor (the duck's
    /// 25 dB plus the floor's 40) in about 0.4 s, the first 20 dB of it in an
    /// eighth of a second. Unmuting comes back at `step`, the gentler of the two.
    static let mute: Float = 160
    /// Restoring background audio once a call is up (or a graph is rebuilt),
    /// and easing back to normal once it is over: the duck's 25 dB in ~1.7 s.
    static let restore: Float = 15
    /// Taking the boost away when the call's microphone stops. The call has
    /// almost certainly just ended and the system has already lifted its
    /// duck, so until this finishes the boost is that much too loud. 25 dB in
    /// 100 ms: quick enough to catch it, still a fade.
    static let release: Float = 250
    /// Handing a graph back to the system before it is torn down mid-call (a
    /// rebuild, quit, sleep): 25 dB in about 0.4 s.
    static let handBack: Float = 60
}

/// Owns the process tap + private aggregate device + IOProc that captures media
/// audio, boosts it (to cancel FaceTime's duck), and re-injects it to the real
/// output device. Build/teardown is all-or-nothing; teardown is fail-open
/// (un-mutes media first) and idempotent.
///
/// Every HAL object call is a synchronous XPC round-trip and the build path makes
/// several that routinely run into the hundreds of milliseconds
/// (`AudioHardwareCreateProcessTap`, `AudioHardwareCreateAggregateDevice`,
/// `AudioDeviceStart`). Running those inline from a SwiftUI toggle froze the menu
/// for the duration, so they are serialised onto a private queue and report back
/// on main.
final class AudioRouter {

    enum RouterError: Error, CustomStringConvertible {
        case noOutputDevice, noOutputUID, tapCreateFailed(OSStatus), aggregateCreateFailed(OSStatus), ioProcFailed(OSStatus), startFailed(OSStatus)
        var description: String {
            switch self {
            case .noOutputDevice: return "no default output device"
            case .noOutputUID: return "default output device has no UID"
            case .tapCreateFailed(let s): return "AudioHardwareCreateProcessTap failed (\(s))"
            case .aggregateCreateFailed(let s): return "AudioHardwareCreateAggregateDevice failed (\(s))"
            case .ioProcFailed(let s): return "AudioDeviceCreateIOProcIDWithBlock failed (\(s))"
            case .startFailed(let s): return "AudioDeviceStart failed (\(s))"
            }
        }
    }

    static let aggregateUIDPrefix = "io.github.sidpad03.unduck.aggregate."

    /// Serialises the whole HAL object lifecycle. Nothing here touches the UI.
    private let queue = DispatchQueue(label: "io.github.sidpad03.unduck.router", qos: .userInitiated)

    // Owned by `queue`.
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?

    /// The render state is allocated on `queue` and its gain is set from main,
    /// so the pointer lives behind a lock. The audio thread does not go through
    /// this - it captures the raw pointer for the life of the IOProc, and the
    /// IOProc is always stopped and destroyed before the state is freed.
    private let stateLock = NSLock()
    private var renderState: UnsafeMutablePointer<UnduckRenderState>?
    /// Where the gain is heading. Kept here as well as in the render state so a
    /// graph built later heads for it too. Behind `stateLock`.
    private var targetGain: Float = 1
    /// While a graph is being handed back ahead of teardown, a gain change is
    /// remembered for the next graph instead of undoing the fade. Behind `stateLock`.
    private var handingBack = false

    /// dB of duck we expect the system to apply to our re-injected output. The
    /// limiter ceiling is derived from this so we clamp in the right domain.
    var expectedDuckDB: Float = 25.0

    // MARK: lifecycle

    /// Build the tap + aggregate + IOProc off the main thread. `excludeProcesses`
    /// = our own process object + the communication app(s), so their audio stays
    /// on the normal path. The graph starts at unity and restores to the gain
    /// last given to `setGain`. A graph already running is handed back first.
    /// `completion` runs on the main queue.
    func start(excludeProcesses: [AudioObjectID],
               completion: @escaping (Result<Void, Error>) -> Void) {
        let duckDB = expectedDuckDB
        queue.async { [self] in
            let result: Result<Void, Error>
            do {
                try buildGraph(excludeProcesses: excludeProcesses, duckDB: duckDB)
                result = .success(())
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    /// Fade to unity, then tear down, in the background. Safe to call repeatedly
    /// and from any thread.
    func stop() {
        queue.async { [self] in handBack(); teardown() }
    }

    /// Fade to unity, tear down, and wait. Used on quit and sleep, where the
    /// process must not get away with the tap still installed - that would leave
    /// media apps muted.
    func stopSynchronously() {
        queue.sync { handBack(); teardown() }
    }

    private func buildGraph(excludeProcesses: [AudioObjectID], duckDB: Float) throws {
        // A rebuild always starts from a clean graph, and the old one goes
        // quietly: both steps are no-ops when nothing is running.
        handBack()
        teardown()

        guard let outputDevice = CA.defaultOutputDevice, outputDevice != 0 else { throw RouterError.noOutputDevice }
        guard let outputUID = CA.deviceUID(outputDevice) else { throw RouterError.noOutputUID }

        // 1) Tap everything EXCEPT the excluded processes, muting the originals so
        //    only our re-injected copy is heard. NOTE: the ...ButExcludeProcesses
        //    initializer sets the include/exclude polarity itself - do NOT touch
        //    isExclusive afterward or the set inverts (silent failure, spec §3.1).
        let tapDescription = CATapDescription(stereoGlobalTapButExcludeProcesses: excludeProcesses)
        tapDescription.uuid = UUID()
        tapDescription.name = "Unduck Media Tap"
        tapDescription.isPrivate = true
        tapDescription.muteBehavior = .mutedWhenTapped

        var newTap = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(tapDescription, &newTap)
        guard tapStatus == noErr, newTap != AudioObjectID(kAudioObjectUnknown) else {
            throw RouterError.tapCreateFailed(tapStatus)
        }
        tapID = newTap

        // 2) Private aggregate: real output device as the main sub-device (required -
        //    an empty sub-device list yields all-zero samples with no error), plus
        //    our tap. Same clock, so no sample-rate conversion between cap + playback.
        let aggUID = Self.aggregateUIDPrefix + UUID().uuidString
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey as String: "Unduck",
            kAudioAggregateDeviceUIDKey as String: aggUID,
            kAudioAggregateDeviceIsPrivateKey as String: true,
            kAudioAggregateDeviceIsStackedKey as String: false,
            kAudioAggregateDeviceMainSubDeviceKey as String: outputUID,
            kAudioAggregateDeviceTapAutoStartKey as String: true,
            kAudioAggregateDeviceSubDeviceListKey as String: [[kAudioSubDeviceUIDKey as String: outputUID]],
            kAudioAggregateDeviceTapListKey as String: [[
                kAudioSubTapDriftCompensationKey as String: true,
                kAudioSubTapUIDKey as String: tapDescription.uuid.uuidString,
            ]],
        ]
        var newAgg = AudioObjectID(kAudioObjectUnknown)
        let aggStatus = AudioHardwareCreateAggregateDevice(description as CFDictionary, &newAgg)
        guard aggStatus == noErr, newAgg != AudioObjectID(kAudioObjectUnknown) else {
            AudioHardwareDestroyProcessTap(tapID); tapID = AudioObjectID(kAudioObjectUnknown)
            throw RouterError.aggregateCreateFailed(aggStatus)
        }
        aggregateID = newAgg

        // 3) Render state. Ceiling lives in OUR boosted domain: keep output below
        //    (duck - 0.5) dBFS so that after the system attenuates by `duck`, the
        //    final level lands under -0.5 dBFS. The filter coefficients follow the
        //    rate we will actually run at - a 44.1 kHz AirPlay or Bluetooth device
        //    is not the 48 kHz this used to hard-code.
        //
        //    It starts at unity, which is exactly what the system is playing the
        //    originals at right now, so the tap taking over is inaudible; the
        //    level is then restored over a second or two instead of all at once.
        let deviceRate = CA.nominalSampleRate(aggregateID) ?? CA.nominalSampleRate(outputDevice) ?? 48_000
        let state = UnsafeMutablePointer<UnduckRenderState>.allocate(capacity: 1)
        let ceiling = powf(10.0, (duckDB - 0.5) / 20.0)
        unduck_init(state, Float(deviceRate), 1, ceiling)
        stateLock.lock()
        renderState = state
        unduck_set_gain(state, targetGain, Ramp.restore)
        let gain = targetGain
        stateLock.unlock()

        // Where this device wants stereo content. Not always channels 0 and 1 -
        // an eight-channel display picks front L/R out of the eight - and on a
        // multi-channel device the rest must be left silent rather than carrying a
        // smeared copy of the media. A device that names the same channel twice is
        // a mono sink and gets the downmix.
        let outputChannels = CA.outputChannelCount(aggregateID)
        var stereo = CA.stereoChannels(aggregateID) ?? CA.stereoChannels(outputDevice) ?? (left: 0, right: 1)
        if outputChannels > 0, stereo.left >= outputChannels || stereo.right >= outputChannels {
            // A pair the device does not actually have would render to silence.
            stereo = (left: 0, right: min(1, outputChannels - 1))
        }
        let leftChannel = stereo.left
        let rightChannel = stereo.right

        // Where the tap's channels start in the IOProc's input. The
        // aggregate's input list is the sub-device's own inputs first, then the tap.
        // Built-in speakers have no inputs (offset 0, which is all upstream handled);
        // an audio interface has its mic/line inputs there, and reading channel 0
        // played the microphone back instead of the media. See `tapInputOffset`.
        let deviceInputs = CA.inputChannelCount(outputDevice)
        let aggregateInputs = CA.inputChannelCount(aggregateID)
        let tapOffset = tapInputOffset(deviceInputs: deviceInputs, aggregateInputs: aggregateInputs)
        log.info("input layout: device inputs \(deviceInputs), aggregate inputs \(aggregateInputs); reading tap from channel \(tapOffset)")
        if aggregateInputs != deviceInputs + 2 {
            log.error("aggregate has \(aggregateInputs) inputs, expected \(deviceInputs + 2); reading the tap from channel \(tapOffset)")
        }

        if let tapFormat = CA.tapStreamFormat(tapID) {
            if tapFormat.mSampleRate != deviceRate {
                // The tap's format follows the system's default output device and is
                // read-only, so this means the device changed rate under us. The
                // render core degrades gracefully (short blocks render as silence)
                // and AppModel's rate listener rebuilds the graph.
                log.notice("tap rate \(tapFormat.mSampleRate) != device rate \(deviceRate); rebuilding on rate change")
            }
            log.info("tap \(tapFormat.mChannelsPerFrame)ch @\(tapFormat.mSampleRate) -> device \(outputChannels)ch @\(deviceRate), stereo pair (\(leftChannel), \(rightChannel))")
        }

        // 4) IOProc: tap audio arrives as input, real device is the output. Copy
        //    input → output through the C render core. Captures only raw pointers
        //    and Ints - no Swift objects, no ARC on the audio thread.
        var newProc: AudioDeviceIOProcID?
        let procStatus = AudioDeviceCreateIOProcIDWithBlock(&newProc, aggregateID, nil) {
            _, inInputData, _, outOutputData, _ in
            let outList = UnsafeMutableAudioBufferListPointer(outOutputData)
            silenceBuffers(outList)   // we fill two channels; the rest must not replay stale audio

            let outL = locateChannel(outList, leftChannel)
            guard outL.base != nil else { return }
            // A device that puts stereo in one channel (mono) is a mono sink: the
            // render core downmixes rather than dropping a side.
            let outR = leftChannel == rightChannel ? ChannelRef() : locateChannel(outList, rightChannel)
            let outFrames = outR.base == nil ? outL.frames : min(outL.frames, outR.frames)

            let inList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
            let inL = locateChannel(inList, tapOffset)
            let inR = locateChannel(inList, tapOffset + 1)
            // The tap and the device can disagree about block size. Pass both counts
            // so the render core never reads past the tap's buffer; when the tap gave
            // us nothing there is no buffer to overrun, so let it render silence
            // through the loop and keep the gain/limiter state gliding.
            let inFrames: Int
            if inL.base == nil {
                inFrames = outFrames
            } else if inR.base == nil {
                inFrames = inL.frames
            } else {
                inFrames = min(inL.frames, inR.frames)
            }

            unduck_render(state,
                          UnduckSrc(base: UnsafePointer(inL.base), stride: Int32(inL.stride)),
                          UnduckSrc(base: UnsafePointer(inR.base), stride: Int32(inR.stride)),
                          Int32(inFrames),
                          UnduckDst(base: outL.base, stride: Int32(outL.stride)),
                          UnduckDst(base: outR.base, stride: Int32(outR.stride)),
                          Int32(outFrames))
        }
        guard procStatus == noErr, let proc = newProc else {
            teardown(); throw RouterError.ioProcFailed(procStatus)
        }
        ioProcID = proc

        let startStatus = AudioDeviceStart(aggregateID, proc)
        guard startStatus == noErr else {
            teardown(); throw RouterError.startFailed(startStatus)
        }

        log.notice("router started (agg=\(self.aggregateID), tap=\(self.tapID), restoring to gain \(gain), output=\(outputUID, privacy: .public))")
    }

    /// Glide the running graph to unity before it is torn down. Unity is what the
    /// system plays the originals at once the tap is gone, so the teardown that
    /// follows can't be heard. Instant when the graph is already there, which
    /// it is at the end of a call; otherwise waits on `queue` for the audio
    /// thread to arrive, but never for a device that has stopped calling the
    /// IOProc.
    private func handBack() {
        stateLock.lock()
        let state = renderState
        if let state {
            handingBack = true
            unduck_set_gain(state, 1, Ramp.handBack)
        }
        stateLock.unlock()
        guard let state, ioProcID != nil else { return }

        // The audio thread publishes its gain once per block. Reading it here is
        // the same benign race as the UI's meters.
        let deadline = DispatchTime.now() + 1.0
        var last = state.pointee.currentGain
        var stalledSince = DispatchTime.now()
        while abs(last - 1) > 0.001, DispatchTime.now() < deadline {
            usleep(5_000)
            let now = state.pointee.currentGain
            if now != last {
                last = now
                stalledSince = DispatchTime.now()
            } else if DispatchTime.now() > stalledSince + 0.1 {
                log.notice("hand-back stalled at gain \(now); the device stopped rendering")
                break
            }
        }
    }

    /// Fail-open teardown: un-mute the media FIRST (destroy the tap) so a stall in
    /// a later step can never leave apps silent, then release everything else.
    /// Idempotent. Runs on `queue`. (NOT called from a signal handler - HAL reaping
    /// covers hard kills; see spec correction.)
    private func teardown() {
        if let proc = ioProcID {
            AudioDeviceStop(aggregateID, proc)
            AudioDeviceDestroyIOProcID(aggregateID, proc)
            ioProcID = nil
        }
        if tapID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyProcessTap(tapID)   // <- un-mutes media apps
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        if aggregateID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        // Clear under the lock before freeing, so a concurrent gain change on main
        // can never see a dangling pointer. The IOProc is already gone by here.
        stateLock.lock()
        let stale = renderState
        renderState = nil
        handingBack = false
        stateLock.unlock()
        stale?.deallocate()
    }

    // MARK: control

    /// Head for `gain` (linear; 0 is silence, 1 is what the system would play
    /// without us) at `dbPerSecond` - see `Ramp`. With no graph running it is
    /// remembered, and the next graph restores to it. Safe from any thread.
    func setGain(_ gain: Float, dbPerSecond: Float) {
        stateLock.lock()
        defer { stateLock.unlock() }
        targetGain = gain
        if let state = renderState, !handingBack {
            unduck_set_gain(state, gain, dbPerSecond)
        }
    }

    /// Destroy any private aggregates our app left behind after a crash. Call at
    /// launch. Runs in the background - enumerating devices is a pile of HAL IPC.
    static func sweepOrphans() {
        DispatchQueue.global(qos: .utility).async {
            for device in CA.array(CA.system, kAudioHardwarePropertyDevices, AudioObjectID.self) {
                if let uid = CA.deviceUID(device), uid.hasPrefix(aggregateUIDPrefix) {
                    AudioHardwareDestroyAggregateDevice(device)
                    log.notice("swept orphan aggregate \(uid, privacy: .public)")
                }
            }
        }
    }
}
