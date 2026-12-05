import AppKit
import SwiftUI

/// The one window Unduck has. Showing it puts Unduck in the Dock; closing it
/// takes Unduck out again and leaves it running in the background.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private let model: AppModel
    private var window: NSWindow?

    init(model: AppModel) {
        self.model = model
    }

    func show() {
        let window = self.window ?? makeWindow()
        self.window = window
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        if !window.isVisible { window.center() }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        model.refreshVolumeKeyAccess()
    }

    private func makeWindow() -> NSWindow {
        let host = NSHostingController(rootView: SettingsView().environmentObject(model))
        // The window follows the view's size, so the permission card can come and go.
        host.sizingOptions = [.preferredContentSize]

        let window = NSWindow(contentViewController: host)
        window.title = "Unduck"
        window.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior.insert(.fullScreenNone)
        window.backgroundColor = Palette.windowBackground
        window.delegate = self
        return window
    }

    func windowWillClose(_ notification: Notification) {
        model.settingsFocused = false
        NSApp.setActivationPolicy(.accessory)
    }

    func windowDidBecomeKey(_ notification: Notification) { model.settingsFocused = true }
    func windowDidResignKey(_ notification: Notification) { model.settingsFocused = false }
}

/// The design's colours: a light grey window with white groups, or their dark
/// equivalents. The secondary text is darker than the system's so it keeps a
/// 4.5:1 contrast on the grey.
enum Palette {
    static let windowBackground = dynamic(light: 0xF2F2F4, dark: 0x1F1F21)
    static let group = Color(nsColor: dynamic(light: 0xFFFFFF, dark: 0x2B2B2E))
    static let groupBorder = Color(nsColor: dynamic(light: 0x000000, dark: 0xFFFFFF, alpha: 0.06))
    static let separator = Color(nsColor: dynamic(light: 0x000000, dark: 0xFFFFFF, alpha: 0.08))
    static let secondary = Color(nsColor: dynamic(light: 0x6B6B70, dark: 0x9A9AA0))
    static let key = Color(nsColor: dynamic(light: 0xFFFFFF, dark: 0x3A3A3D))
    static let keyBorder = Color(nsColor: dynamic(lightRGBA: (0x000000, 0.13), darkRGBA: (0xFFFFFF, 0.08)))
    static let tileBorder = Color(nsColor: dynamic(lightRGBA: (0x000000, 0.12), darkRGBA: (0xFFFFFF, 0.14)))

    private static func dynamic(light: UInt32, dark: UInt32, alpha: CGFloat = 1) -> NSColor {
        dynamic(lightRGBA: (light, alpha), darkRGBA: (dark, alpha))
    }

    private static func dynamic(lightRGBA: (UInt32, CGFloat), darkRGBA: (UInt32, CGFloat)) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let (hex, alpha) = isDark ? darkRGBA : lightRGBA
            return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                           green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255,
                           alpha: alpha)
        }
    }
}
