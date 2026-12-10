import Foundation
import Combine
import AppKit
import CoreAudio
import ServiceManagement
import OSLog

private let log = Logger(subsystem: "io.github.sidpad03.unduck", category: "AppModel")

@MainActor
final class AppModel: ObservableObject {

    enum SessionState: Equatable {
        case idle, arming, active, error(String), unsupportedOS
    }

    /// Single shared instance so the AppDelegate and the settings window reach the same model.
    static let shared = AppModel()

    // Persisted settings. Each `didSet` guards on an actual change: SwiftUI writes
    // bindings back freely, and the side effects (Service Management
    // registration, a gain change on the audio thread) shouldn't run on a no-op.
    @Published var level: Int {
        didSet {
            guard level != oldValue else { return }
            defaults.set(level, forKey: Keys.level)
            // With the call's mic down the gain is heading back to normal, and a
            // new level waits for the mic (or the next call) to come back.
            if micLive { router.setGain(callGain, dbPerSecond: Ramp.step) }
        }
    }
    @Published var islandStyle: IslandStyle {
        didSet {
            guard islandStyle != oldValue else { return }
            defaults.set(islandStyle.rawValue, forKey: Keys.islandStyle)
        }
    }
    @Published var launchAtLogin: Bool {
        didSet {
            guard launchAtLogin != oldValue, !applyingLaunchAtLogin else { return }
            applyLaunchAtLogin(launchAtLogin)
        }
    }

    // Live state
    @Published private(set) var state: SessionState = .idle {
        didSet { updateIntercept() }
    }
    /// What the settings window says: on a call or not. Routing details stay out of it.
    @Published private(set) var isOnCall = false
    /// Accessibility permission, which ⌘ + Volume needs.
    @Published private(set) var volumeKeysAllowed = false

    /// While the settings window is in front, ⌘ + Volume previews the island and
    /// sets the level for the next call even when there is no call.
    var settingsFocused = false {
        didSet { if settingsFocused != oldValue { updateIntercept() } }
    }

    /// Estimated system duck depth (from the Phase 0 measurement). Full level and
    /// the limiter ceiling both derive from it.
    let duckDB: Float = 25.0

    let updater = Updater()

    private enum Keys {
        static let level = "backgroundLevel"
        static let islandStyle = "islandStyle"
        /// Settings that 0.1.x kept and this version replaced or dropped.
        static let legacyBoostDB = "boostDB"
        static let legacy = ["boostDB", "autoActivate", "appearance"]
    }

    private let defaults = UserDefaults.standard
    private let detector = CallDetector()
    private let router = AudioRouter()
    private let island = IslandController()
    private let keys = VolumeKeyMonitor()
    private var trustTimer: Timer?
    private var deviceListenerInstalled = false
    private var observedDevice = AudioObjectID(kAudioObjectUnknown)
    private var formatListener: AudioObjectPropertyListenerBlock?
    private var rebuildPending = false
    private var lastExclude: [AudioObjectID] = []
    private var armFailedThisCall = false
    private var applyingLaunchAtLogin = false

    /// Whether the call's microphone is running. It stops the moment a call
    /// ends, which is when the system lifts its duck - a second or two before
    /// the call is reported over - so the boost follows this, not the call.
    private var micLive = false
    /// The second half of the release when the mic stops: easing from the
    /// in-call level to the normal one. Cancelled if anything else happens first.
    private var easeBackWork: DispatchWorkItem?

    /// ⌘ + Mute. The background goes silent but keeps its level, so unmuting
    /// brings back what was playing. It lasts for the call and isn't saved:
    /// every call starts at the chosen level, unmuted.
    private var muted = false

    /// Main-thread view of whether the audio graph is up. The router builds and
    /// tears down asynchronously, so it can't be asked synchronously.
    private var routerRunning = false

    /// Bumped by every arm/disarm, so a completion from a superseded operation is
    /// recognised as stale and ignored.
    private var opToken = 0

    var isActive: Bool { state == .active }

    var isSupportedOS: Bool {
        // Process taps and tap-backed aggregate devices exist from 14.2. On 14.x
        // watch the logs for a tap/device sample-rate mismatch (spec section 3.4).
        if #available(macOS 14.2, *) { return true } else { return false }
    }

    init() {
        defaults.register(defaults: [Keys.level: BackgroundLevel.full,
                                     Keys.islandStyle: IslandStyle.bar.rawValue])
        // An update from 0.1.x carries its boost (in dB) over as the nearest level.
        if defaults.object(forKey: Keys.level) == nil,
           let boost = defaults.object(forKey: Keys.legacyBoostDB) as? Double {
            defaults.set(BackgroundLevel.level(fromBoostDB: boost, duckDB: duckDB), forKey: Keys.level)
        }
        Keys.legacy.forEach(defaults.removeObject(forKey:))

        level = BackgroundLevel.clamp(defaults.integer(forKey: Keys.level))
        // 0.2.x stored "compact" or "expanded"; both start out as the bar.
        islandStyle = IslandStyle(rawValue: defaults.string(forKey: Keys.islandStyle) ?? "") ?? .bar
        launchAtLogin = (SMAppService.mainApp.status == .enabled)

        router.expectedDuckDB = duckDB
        AudioRouter.sweepOrphans()   // clean up anything a prior crash left muted or aggregated

        if !isSupportedOS { state = .unsupportedOS }

        detector.onChange = { [weak self] active, comm in self?.handleCall(active: active, comm: comm) }
        detector.onMicChange = { [weak self] on in self?.handleMic(on: on) }
        detector.start()
        installDeviceListener()

        keys.onStep = { [weak self] delta in self?.step(delta) }
        keys.onMute = { [weak self] in self?.toggleMute() }
        refreshVolumeKeyAccess()

        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in self?.updater.check(interactive: false) }

        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.shutDown() }
        }
        // Coming back from System Settings is when permission usually changes.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshVolumeKeyAccess() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            // Must actually be down before the machine sleeps, so this one waits.
            MainActor.assumeIsolated { self?.disarm(synchronously: true) }
        }
    }

    // MARK: background level and the island

    /// ⌘ + Volume. The island shows even at the ends of the range, so a press
    /// never goes unanswered. As with the system's own keys, a press while
    /// muted unmutes, one step up or down from where the level was.
    private func step(_ delta: Int) {
        setMuted(false)
        level = BackgroundLevel.clamp(level + delta)
        island.show(.level(level), style: islandStyle)
    }

    /// ⌘ + Mute.
    private func toggleMute() {
        setMuted(!muted)
        island.show(muted ? .muted(level) : .level(level), style: islandStyle)
    }

    /// Going quiet is quick and coming back is gentler, but neither is a jump.
    /// With the call's mic down the gain is already heading back to normal,
    /// and the mic coming back picks up the new state.
    private func setMuted(_ on: Bool) {
        guard muted != on else { return }
        muted = on
        if micLive { router.setGain(callGain, dbPerSecond: on ? Ramp.mute : Ramp.step) }
    }

    /// Picking a style in the settings window shows it straight away.
    func previewIsland() {
        island.show(.level(level), style: islandStyle)
    }

    /// The keys are ours while background audio is being restored, and while the
    /// settings window is in front (to preview). Otherwise ⌘ + Volume is left to
    /// the system.
    private func updateIntercept() {
        keys.setIntercepting(state == .active || settingsFocused)
    }

    // MARK: volume key permission

    func requestVolumeKeyAccess() {
        keys.requestAccess()
        refreshVolumeKeyAccess()
    }

    /// Polls only while permission is missing: there is no notification for it.
    func refreshVolumeKeyAccess() {
        let trusted = keys.isTrusted
        if trusted { keys.start() }
        if volumeKeysAllowed != trusted { volumeKeysAllowed = trusted }
        if trusted {
            trustTimer?.invalidate()
            trustTimer = nil
        } else if trustTimer == nil {
            trustTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshVolumeKeyAccess() }
            }
        }
    }

    // MARK: call handling

    /// What the background plays at: the chosen level, or silence while muted.
    private var audibleLevel: Int { muted ? 0 : level }

    /// The background gain for the current level while the system is ducking.
    private var callGain: Float { BackgroundLevel.gain(level: audibleLevel, duckDB: duckDB) }

    private func handleCall(active: Bool, comm: [AudioObjectID]) {
        let starting = active && !isOnCall
        if isOnCall != active { isOnCall = active }
        guard isSupportedOS else { return }
        if active {
            if starting {
                // The system has just ducked everything. The graph takes over at
                // that ducked level and restores from there.
                micLive = true
                muted = false   // a ⌘ + Mute tried out in the window doesn't carry into a call
                cancelEaseBack()
                router.setGain(callGain, dbPerSecond: Ramp.restore)
            }
            let exclude = excludeList(comm: comm)
            if routerRunning {
                if exclude != lastExclude { arm(exclude: exclude) }
            } else if !armFailedThisCall {
                arm(exclude: exclude)
            }
        } else {
            armFailedThisCall = false
            micLive = false
            // The gain is already on its way back to normal (or about to be
            // handed back), so this changes nothing anyone hears.
            muted = false
            disarm()
        }
    }

    /// The call's microphone stopped or came back, reported the moment it
    /// happens rather than after the call-end debounce.
    ///
    /// Stopping nearly always means the call just ended, and the system lifted
    /// its duck at that instant: every millisecond at full boost from here is
    /// ~25 dB too loud. So the gain drops at once to where the background sat
    /// during the call (unity at the full level), and then eases on up to the
    /// normal level the system plays once the graph is gone, so even a lowered
    /// background comes back gradually. If the mic was only blinking, it
    /// restores again when it comes back.
    private func handleMic(on: Bool) {
        guard isOnCall, isSupportedOS, micLive != on else { return }
        micLive = on
        cancelEaseBack()
        if on {
            router.setGain(callGain, dbPerSecond: Ramp.restore)
            return
        }
        router.setGain(BackgroundLevel.gain(level: audibleLevel, duckDB: 0), dbPerSecond: Ramp.release)
        let easeBack = DispatchWorkItem { [weak self] in
            guard let self, !self.micLive else { return }
            self.router.setGain(1, dbPerSecond: Ramp.restore)
        }
        easeBackWork = easeBack
        // The release covers the full 25 dB in 100 ms.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: easeBack)
    }

    private func cancelEaseBack() {
        easeBackWork?.cancel()
        easeBackWork = nil
    }

    private func excludeList(comm: [AudioObjectID]) -> [AudioObjectID] {
        var list = comm
        if let own = CA.ownProcessObject { list.append(own) }   // never feed our own output back
        return list
    }

    /// Build (or rebuild) the graph. The HAL work happens off the main thread; the
    /// state flips to `.arming` immediately and settles when the completion lands.
    private func arm(exclude: [AudioObjectID]) {
        opToken &+= 1
        let token = opToken
        state = .arming
        log.notice("arming (\(exclude.count) processes excluded)")
        router.start(excludeProcesses: exclude) { [weak self] result in
            guard let self, token == self.opToken else { return }   // superseded
            switch result {
            case .success:
                self.lastExclude = exclude
                self.routerRunning = true
                self.state = .active
            case .failure(let error):
                self.armFailedThisCall = true
                self.routerRunning = false
                self.state = .error("\(error)")
                self.island.show(.failed, style: self.islandStyle, for: 3)
                log.error("arm failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    private func disarm(synchronously: Bool = false) {
        opToken &+= 1          // invalidate any arm still in flight
        if routerRunning { log.notice("disarming") }
        cancelEaseBack()
        routerRunning = false
        if state != .unsupportedOS { state = .idle }
        // Teardown is serialised behind any in-flight build on the router's own
        // queue, so ordering holds even if a start is still running.
        if synchronously { router.stopSynchronously() } else { router.stop() }
    }

    // MARK: device changes

    private func installDeviceListener() {
        guard !deviceListenerInstalled else { return }
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectAddPropertyListenerBlock(CA.system, &addr, DispatchQueue.main) { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.observeOutputFormat()      // follow the new device
                guard self.routerRunning else { return }
                log.notice("default output changed, rebuilding router")
                self.requestRebuild()
            }
        }
        deviceListenerInstalled = (status == noErr)
        observeOutputFormat()
    }

    /// Watch the *current* output device's format, not just which device it is.
    ///
    /// The graph is built around one specific layout and sample rate, and the
    /// process tap's format is fixed when the tap is created and is read-only
    /// afterwards. Bluetooth and AirPlay devices renegotiate their rate and
    /// channel count in place - same device, new format - which would leave the
    /// graph rendering against a layout that no longer exists. Rebuilding on the
    /// change re-creates the tap at the new format.
    private func observeOutputFormat() {
        let device = CA.defaultOutputDevice ?? AudioObjectID(kAudioObjectUnknown)
        guard device != observedDevice else { return }

        if let block = formatListener, observedDevice != AudioObjectID(kAudioObjectUnknown) {
            for var addr in Self.formatAddresses {
                AudioObjectRemovePropertyListenerBlock(observedDevice, &addr, DispatchQueue.main, block)
            }
        }
        formatListener = nil
        observedDevice = device
        guard device != AudioObjectID(kAudioObjectUnknown) else { return }

        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self, self.routerRunning else { return }
                log.notice("output device format changed, rebuilding router")
                self.requestRebuild()
            }
        }
        for var addr in Self.formatAddresses {
            AudioObjectAddPropertyListenerBlock(device, &addr, DispatchQueue.main, block)
        }
        formatListener = block
    }

    private static let formatAddresses = [
        AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                   mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain),
        AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                   mScope: kAudioObjectPropertyScopeOutput,
                                   mElement: kAudioObjectPropertyElementMain),
    ]

    /// A device switch fires several of these notifications in a burst (rate,
    /// then stream config, …). Rebuilding on each one would tear down a graph
    /// that is still being built, so they coalesce into one rebuild.
    private func requestRebuild() {
        guard !rebuildPending else { return }
        rebuildPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.rebuildPending = false
                guard self.routerRunning else { return }
                self.arm(exclude: self.lastExclude)
            }
        }
    }

    // MARK: launch at login

    private func applyLaunchAtLogin(_ on: Bool) {
        // SMAppService register/unregister is a synchronous XPC round-trip to
        // servicemanagementd, so it does not belong on the main thread.
        Task.detached(priority: .utility) {
            do {
                if on { try SMAppService.mainApp.register() } else { try await SMAppService.mainApp.unregister() }
            } catch {
                log.error("launch at login toggle failed: \(error.localizedDescription, privacy: .public)")
                let actual = (SMAppService.mainApp.status == .enabled)
                await MainActor.run { [weak self] in
                    guard let self, self.launchAtLogin != actual else { return }
                    // Put the switch back where reality is, without re-triggering.
                    self.applyingLaunchAtLogin = true
                    self.launchAtLogin = actual
                    self.applyingLaunchAtLogin = false
                }
            }
        }
    }

    // MARK: teardown

    func shutDown() {
        detector.stop()
        // Blocking: the process must not exit with the tap still installed, or
        // every media app stays muted.
        router.stopSynchronously()
    }
}
