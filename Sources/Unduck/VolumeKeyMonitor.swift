import AppKit
import ApplicationServices
import os

private let log = Logger(subsystem: "io.github.sidpad03.unduck", category: "VolumeKeys")

enum VolumeKey: Hashable { case up, down, mute }

/// A Volume Up, Volume Down or Mute press, decoded from an `NX_SYSDEFINED` event.
///
/// The media keys are not ordinary key events. They arrive as system-defined
/// events of subtype 8 (`NX_SUBTYPE_AUX_CONTROL_BUTTONS`), with the key and its
/// state packed into `data1`: the key code in the high 16 bits, then the state
/// (0xA down, 0xB up) and a repeat flag in the low 16.
struct VolumeKeyEvent: Equatable {
    let key: VolumeKey
    let isDown: Bool
    let isRepeat: Bool

    static let systemDefinedType: UInt32 = 14       // NX_SYSDEFINED
    static let auxControlButtons: Int16 = 8         // NX_SUBTYPE_AUX_CONTROL_BUTTONS
    static let soundUpKeyCode = 0                   // NX_KEYTYPE_SOUND_UP
    static let soundDownKeyCode = 1                 // NX_KEYTYPE_SOUND_DOWN
    static let muteKeyCode = 7                      // NX_KEYTYPE_MUTE

    /// Nil for anything that is not Volume Up, Volume Down or Mute.
    init?(subtype: Int16, data1: Int) {
        guard subtype == Self.auxControlButtons else { return nil }
        let keyCode = (data1 & 0xFFFF_0000) >> 16
        let flags = data1 & 0xFFFF
        switch keyCode {
        case Self.soundUpKeyCode: key = .up
        case Self.soundDownKeyCode: key = .down
        case Self.muteKeyCode: key = .mute
        default: return nil
        }
        switch (flags & 0xFF00) >> 8 {
        case 0x0A: isDown = true
        case 0x0B: isDown = false
        default: return nil
        }
        isRepeat = (flags & 0x1) != 0
    }

    /// ⌘ alone. ⌥, ⇧ and ⌃ combinations keep their system meanings (⌥ opens
    /// Sound settings, ⇧⌥ steps in quarters), so those pass through. Fn is
    /// allowed: on a laptop it can be what turns F10 to F12 into volume keys.
    static func isCommandOnly(_ flags: CGEventFlags) -> Bool {
        flags.contains(.maskCommand) && flags.isDisjoint(with: [.maskShift, .maskAlternate, .maskControl])
    }
}

/// Catches ⌘ + Volume Up/Down and ⌘ + Mute before the system sees them.
///
/// A Carbon hot key can't register a media key, so this is a CGEvent tap. It
/// has to be an active tap, not a listen-only one, to swallow the keystroke so
/// the system volume doesn't move as well. An active tap needs Accessibility
/// permission.
///
/// The tap runs on its own thread with its own run loop. On main, any stall
/// there would stall every volume key on the system, and macOS disables a tap
/// that keeps it waiting.
final class VolumeKeyMonitor {
    /// One call per step (a press or an auto-repeat): +1 or -1. Main queue.
    var onStep: ((Int) -> Void)?
    /// One call per press of Mute; holding it doesn't repeat. Main queue.
    var onMute: (() -> Void)?

    /// Whether ⌘ + Volume is ours right now. Read on the tap thread.
    private let intercepting = OSAllocatedUnfairLock(initialState: false)

    /// Keys whose press was swallowed, so their release is swallowed too even if
    /// ⌘ has been let go by then. Touched only on the tap thread.
    private var swallowed: Set<VolumeKey> = []

    private var tap: CFMachPort?

    func setIntercepting(_ on: Bool) {
        intercepting.withLock { $0 = on }
    }

    var isTrusted: Bool { AXIsProcessTrusted() }

    /// The first time, shows the system's Accessibility prompt, which also adds
    /// Unduck to the list in System Settings so there is a switch to turn on.
    /// macOS doesn't show that prompt twice, so after that this opens the pane.
    func requestAccess() {
        let askedKey = "askedForAccessibility"
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(options)
        if !trusted, UserDefaults.standard.bool(forKey: askedKey),
           let pane = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(pane)
        }
        UserDefaults.standard.set(true, forKey: askedKey)
    }

    /// Installs the tap if permission allows. Idempotent; re-enables a tap the
    /// system turned off. Returns whether the tap is live.
    @discardableResult
    func start() -> Bool {
        guard AXIsProcessTrusted() else { return false }
        if let tap {
            if !CGEvent.tapIsEnabled(tap: tap) { CGEvent.tapEnable(tap: tap, enable: true) }
            return CGEvent.tapIsEnabled(tap: tap)
        }

        let mask = CGEventMask(1) << CGEventMask(VolumeKeyEvent.systemDefinedType)
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                           place: .headInsertEventTap,
                                           options: .defaultTap,
                                           eventsOfInterest: mask,
                                           callback: volumeKeyTapCallback,
                                           userInfo: Unmanaged.passUnretained(self).toOpaque())
        else {
            log.error("could not create the volume key tap")
            return false
        }
        tap = port

        let source = CFMachPortCreateRunLoopSource(nil, port, 0)
        let thread = Thread {
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            CGEvent.tapEnable(tap: port, enable: true)
            CFRunLoopRun()
        }
        thread.name = "io.github.sidpad03.unduck.volumekeys"
        thread.qualityOfService = .userInteractive
        thread.start()
        log.info("volume key tap installed")
        return true
    }

    /// Tap thread. Must return quickly: every volume key on the system waits on it.
    fileprivate func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard type.rawValue == VolumeKeyEvent.systemDefinedType,
              let nsEvent = NSEvent(cgEvent: event),
              let press = VolumeKeyEvent(subtype: nsEvent.subtype.rawValue, data1: nsEvent.data1)
        else { return Unmanaged.passUnretained(event) }

        guard press.isDown else {
            return swallowed.remove(press.key) != nil ? nil : Unmanaged.passUnretained(event)
        }
        guard VolumeKeyEvent.isCommandOnly(event.flags), intercepting.withLock({ $0 }) else {
            swallowed.remove(press.key)
            return Unmanaged.passUnretained(event)
        }
        swallowed.insert(press.key)
        switch press.key {
        case .up, .down:
            let delta = press.key == .up ? 1 : -1
            DispatchQueue.main.async { [weak self] in self?.onStep?(delta) }
        case .mute:
            // A held toggle would flicker between muted and not, so a repeat
            // is swallowed and does nothing.
            if !press.isRepeat {
                DispatchQueue.main.async { [weak self] in self?.onMute?() }
            }
        }
        return nil
    }
}

/// A C callback can't capture context, so the monitor rides in `refcon`. The
/// monitor lives as long as the app, so the unretained reference stays valid.
private func volumeKeyTapCallback(proxy: CGEventTapProxy,
                                  type: CGEventType,
                                  event: CGEvent,
                                  refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    return Unmanaged<VolumeKeyMonitor>.fromOpaque(refcon).takeUnretainedValue().handle(type: type, event: event)
}
