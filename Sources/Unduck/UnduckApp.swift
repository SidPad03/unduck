import AppKit

/// Unduck runs in the background with nothing on screen. Opening the app
/// (Finder, Spotlight, Launchpad, the Dock) shows the settings window and puts
/// Unduck in the Dock; closing the window takes it back out. A launch at login
/// shows nothing.
///
/// Plain AppKit rather than a SwiftUI `App`: the window and the Dock icon come
/// and go on our terms, and a scene-based app opens a window at every launch.
@main
enum UnduckApp {
    @MainActor private static let delegate = AppDelegate()

    @MainActor
    static func main() {
        let app = NSApplication.shared
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private lazy var settings = SettingsWindowController(model: AppModel.shared)

    /// Set once 0.2's window has been seen. Up to 0.1.x Unduck lived in the menu
    /// bar, so the first launch after the update shows the window even at login:
    /// otherwise the app would seem to have vanished.
    private static let introducedKey = "introducedDockApp"

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Read before anything else handles an event: it describes the launch.
        let atLogin = Self.launchedAsLoginItem()

        NSApp.mainMenu = MainMenu.make(delegate: self)
        _ = AppModel.shared   // starts call detection and the volume keys

        let defaults = UserDefaults.standard
        if !atLogin || !defaults.bool(forKey: Self.introducedKey) {
            settings.show()
        }
        defaults.set(true, forKey: Self.introducedKey)
    }

    /// Opening the app again while it runs: show the window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        settings.show()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    @objc func checkForUpdates(_ sender: Any?) {
        AppModel.shared.updater.check(interactive: true)
    }

    /// Two signals, because neither is documented to hold for an app registered
    /// with `SMAppService`: the launch event's login-item flag, and a launch
    /// within two minutes of the user logging in. The second also keeps the
    /// window away when macOS reopens apps after a restart.
    private static func launchedAsLoginItem() -> Bool {
        if let event = NSAppleEventManager.shared().currentAppleEvent,
           event.eventID == kAEOpenApplication,
           event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem {
            return true
        }
        guard let login = consoleLoginDate() else { return false }
        return Date().timeIntervalSince(login) < 120
    }

    /// When this user's console session began, from the login records.
    private static func consoleLoginDate() -> Date? {
        let user = NSUserName()
        var latest: Date?
        setutxent()
        defer { endutxent() }
        while let entry = getutxent() {
            var record = entry.pointee
            guard record.ut_type == USER_PROCESS else { continue }
            let line = withUnsafeBytes(of: &record.ut_line) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            let name = withUnsafeBytes(of: &record.ut_user) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            guard line == "console", name == user else { continue }
            let date = Date(timeIntervalSince1970: TimeInterval(record.ut_tv.tv_sec)
                                                   + TimeInterval(record.ut_tv.tv_usec) / 1_000_000)
            if latest.map({ date > $0 }) ?? true { latest = date }
        }
        return latest
    }
}

/// The menu bar while the window is open. No Edit menu: nothing here takes text.
enum MainMenu {
    @MainActor
    static func make(delegate: AppDelegate) -> NSMenu {
        let main = NSMenu()

        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About Unduck",
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        let updates = appMenu.addItem(withTitle: "Check for Updates…",
                                      action: #selector(AppDelegate.checkForUpdates(_:)), keyEquivalent: "")
        updates.target = delegate
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Unduck", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let others = appMenu.addItem(withTitle: "Hide Others",
                                     action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        others.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All",
                        action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Unduck", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let appItem = NSMenuItem(title: "Unduck", action: nil, keyEquivalent: "")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let windowItem = NSMenuItem(title: "Window", action: nil, keyEquivalent: "")
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        NSApp.windowsMenu = windowMenu

        return main
    }
}
