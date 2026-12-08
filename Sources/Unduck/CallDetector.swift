import Foundation
import CoreAudio
import OSLog

private let log = Logger(subsystem: "io.github.sidpad03.unduck", category: "CallDetector")

/// Detects an active call by watching whether any communication process has its
/// mic running (`kAudioProcessPropertyIsRunningInput`), on a 4 Hz poll.
/// Debounced so transient mic blips do not flap the audio graph.
///
/// The poll is backed by a listener, because the debounce must not delay the
/// one moment that can't wait: the call's microphone stopping. That is when a
/// call ends and the system lifts its duck, and from then on the boost is ~25 dB
/// too loud. So while a call is up the mic's edges are reported at once
/// (`onMicChange`), and the call is only reported over once the mic has stayed
/// off. HAL listeners on `IsRunningInput` never fire (spec section 5.1, and
/// measured: neither of the per-direction properties notifies), but
/// `kAudioProcessPropertyIsRunning` does, within a few tens of ms, and a VoIP
/// engine stopping stops all of its IO. Each notification triggers an
/// immediate poll; the timer stays as the backstop.
///
/// The poll runs on a background queue and only touches the main thread when the
/// answer actually changes. Two things make it cheap:
///
///  * Bundle IDs are cached per process object. Every HAL read is a synchronous
///    XPC round-trip to coreaudiod, and asking every audio process for its bundle
///    ID four times a second meant hundreds of round-trips per second - on the
///    main thread, which is what made the menu stutter. Object IDs are stable for
///    the life of a process object, so the answer never needs re-fetching.
///  * `onChange` fires on transitions only. It used to fire every single tick
///    while a call was up, re-running the whole arm/rebuild decision at 4 Hz.
final class CallDetector {

    /// Verified on macOS 26.5: a FaceTime call's mic + voice are owned by
    /// `com.apple.avconferenced` (the AV Conference daemon), NOT FaceTime.app.
    /// We match the daemon; FaceTime.app is kept as a harmless extra.
    static let defaultCommBundleIDs: Set<String> = [
        "com.apple.avconferenced",
        "com.apple.FaceTime",
    ]

    private let commBundleIDs: Set<String>
    private let pollInterval: TimeInterval = 0.25
    // Debounce in time rather than poll ticks, since listener-triggered polls
    // arrive between the timer's.
    private let activateAfter: UInt64 = 500_000_000      // 0.5 s of continuous mic use
    private let deactivateAfter: UInt64 = 1_750_000_000  // 1.75 s of no mic use

    /// All HAL polling happens here, never on main.
    private let queue = DispatchQueue(label: "io.github.sidpad03.unduck.calldetector", qos: .utility)

    // Everything below is owned by `queue`.
    private var timer: DispatchSourceTimer?
    /// The mic state as last polled, and when (uptime ns) it last changed.
    private var micOn = false
    private var micChangedAt: UInt64 = 0
    private var reportedActive = false
    private var reportedComm: [AudioObjectID] = []
    private var lastComm: [AudioObjectID] = []
    /// Process object -> bundle ID (nil means "asked, it has none").
    private var bundleIDs: [AudioObjectID: String?] = [:]
    /// Communication processes with a run-state listener installed.
    private var watched: [AudioObjectID] = []
    private lazy var runStateListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.poll() }

    /// (callActive, communicationProcessObjectIDs). Delivered on the main queue.
    var onChange: ((Bool, [AudioObjectID]) -> Void)?
    /// While a call is reported: its microphone stopped (false) or came back
    /// (true). Immediate, not debounced; always between the call's `onChange`
    /// reports. Delivered on the main queue.
    var onMicChange: ((Bool) -> Void)?

    init(commBundleIDs: Set<String> = CallDetector.defaultCommBundleIDs) {
        self.commBundleIDs = commBundleIDs
    }

    func start() {
        stop()
        let t = DispatchSource.makeTimerSource(queue: queue)
        // Generous leeway: this is a background heartbeat, so let the kernel
        // coalesce it with other timers instead of waking the CPU on its own.
        t.schedule(deadline: .now() + pollInterval, repeating: pollInterval, leeway: .milliseconds(50))
        t.setEventHandler { [weak self] in self?.poll() }
        timer = t
        t.resume()
        log.info("call detector started (\(self.commBundleIDs.joined(separator: ","), privacy: .public))")
    }

    func stop() {
        timer?.cancel()
        timer = nil
        queue.async { [self] in watch([]) }
    }

    /// The communication processes seen by the most recent poll. Cheap - answers
    /// from the poller's cache rather than re-walking the HAL on the main thread.
    func currentCommProcesses() -> [AudioObjectID] {
        queue.sync { lastComm }
    }

    private func poll() {
        let processes = CA.processObjects

        // Forget processes that have gone away so the cache tracks reality rather
        // than growing for the life of the app.
        if bundleIDs.count > processes.count {
            let live = Set(processes)
            bundleIDs = bundleIDs.filter { live.contains($0.key) }
        }

        var comm: [AudioObjectID] = []
        var anyInput = false
        for process in processes {
            let bundleID: String?
            if let cached = bundleIDs[process] {
                bundleID = cached
            } else {
                bundleID = CA.bundleID(ofProcess: process)
                bundleIDs[process] = bundleID
            }
            guard let bundleID, commBundleIDs.contains(bundleID) else { continue }
            comm.append(process)
            if !anyInput, CA.isRunningInput(process) { anyInput = true }
        }
        // Stable order, so an unchanged set never looks like a change downstream.
        comm.sort()
        lastComm = comm
        watch(comm)

        let now = DispatchTime.now().uptimeNanoseconds
        if anyInput != micOn {
            micOn = anyInput
            micChangedAt = now
            if reportedActive {
                log.notice("call mic \(anyInput ? "back on" : "stopped", privacy: .public)")
                emitMic(anyInput)
            }
        }
        let held = now &- micChangedAt

        if !reportedActive, micOn, held >= activateAfter {
            reportedActive = true
            reportedComm = comm
            log.notice("call ACTIVE (\(self.describe(comm), privacy: .public))")
            emit(true, comm)
        } else if reportedActive, !micOn, held >= deactivateAfter {
            reportedActive = false
            reportedComm = []
            log.notice("call ENDED")
            emit(false, [])
        } else if reportedActive, comm != reportedComm {
            // Still on a call, but the comm-process set moved (PIDs can change);
            // the router's exclusion list has to follow.
            reportedComm = comm
            log.notice("call processes changed (\(self.describe(comm), privacy: .public))")
            emit(true, comm)
        }
    }

    /// Keep a run-state listener on exactly the current communication processes.
    private func watch(_ comm: [AudioObjectID]) {
        guard comm != watched else { return }
        var address = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyIsRunning,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        for process in watched where !comm.contains(process) {
            // Fails harmlessly for a process that has already gone.
            AudioObjectRemovePropertyListenerBlock(process, &address, queue, runStateListener)
        }
        for process in comm where !watched.contains(process) {
            let status = AudioObjectAddPropertyListenerBlock(process, &address, queue, runStateListener)
            if status != noErr { log.error("can't watch process \(process) (\(status)); polling only") }
        }
        watched = comm
    }

    private func describe(_ comm: [AudioObjectID]) -> String {
        comm.map { "\((bundleIDs[$0] ?? nil) ?? "?")#\($0)" }.joined(separator: ", ")
    }

    private func emit(_ active: Bool, _ comm: [AudioObjectID]) {
        DispatchQueue.main.async { [weak self] in self?.onChange?(active, comm) }
    }

    private func emitMic(_ on: Bool) {
        DispatchQueue.main.async { [weak self] in self?.onMicChange?(on) }
    }
}
