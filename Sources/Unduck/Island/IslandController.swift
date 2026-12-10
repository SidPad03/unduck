import AppKit
import SwiftUI

/// A borderless panel above the menu bar. It never takes focus or clicks, sits
/// on every Space, and shows over full-screen apps.
private final class IslandPanel: NSPanel {
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: true)
        isFloatingPanel = true
        level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// AppKit nudges windows out from under the menu bar. This one belongs there.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// Shows the island on the screen the pointer is on, keeps it open while key
/// presses keep coming, then folds it back into the notch.
@MainActor
final class IslandController {
    private let model = IslandViewModel()
    private lazy var panel: IslandPanel = {
        let panel = IslandPanel()
        let host = NSHostingView(rootView: IslandView(model: model))
        host.sizingOptions = []
        panel.contentView = host
        return panel
    }()
    private var screenID: NSNumber?
    private var closeWork: DispatchWorkItem?
    private var orderOutWork: DispatchWorkItem?

    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    private var openAnimation: Animation {
        reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.42, dampingFraction: 0.78)
    }
    private var closeAnimation: Animation {
        reduceMotion ? .easeIn(duration: 0.15) : .spring(response: 0.34, dampingFraction: 0.92)
    }

    func show(_ content: IslandContent, style: IslandStyle, for duration: TimeInterval = 1.5) {
        guard let screen = Self.screenUnderPointer() else { return }
        let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        let metrics = Self.metrics(for: screen)
        orderOutWork?.cancel()

        if panel.isVisible, id == screenID, model.metrics == metrics {
            withAnimation(openAnimation) {
                model.style = style
                model.content = content
                model.isOpen = true
            }
        } else {
            // Start from the closed state (the notch itself) on this screen, put
            // the panel up, and open on the next pass so the growth animates.
            screenID = id
            model.metrics = metrics
            model.style = style
            model.content = content
            model.isOpen = false
            panel.setFrame(Self.frame(for: metrics, on: screen), display: false)
            panel.orderFrontRegardless()
            DispatchQueue.main.async { [self] in
                withAnimation(openAnimation) { model.isOpen = true }
            }
        }

        announce(content)
        closeWork?.cancel()
        let close = DispatchWorkItem { [weak self] in self?.close() }
        closeWork = close
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: close)
    }

    private func close() {
        withAnimation(closeAnimation) { model.isOpen = false }
        let orderOut = DispatchWorkItem { [weak self] in
            guard let self, !self.model.isOpen else { return }
            self.panel.orderOut(nil)
        }
        orderOutWork = orderOut
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: orderOut)
    }

    private func announce(_ content: IslandContent) {
        let text: String
        switch content {
        case .level(let level): text = level == 0 ? "Background off" : "Background \(BackgroundLevel.percent(level)) percent"
        case .muted: text = "Background muted"
        case .failed: text = "Couldn’t restore background audio"
        }
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text,
                                        .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    private static func screenUnderPointer() -> NSScreen? {
        let pointer = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(pointer, $0.frame, false) } ?? NSScreen.main
    }

    static func metrics(for screen: NSScreen) -> IslandMetrics {
        IslandMetrics.make(frame: screen.frame,
                           visibleFrame: screen.visibleFrame,
                           safeAreaTop: screen.safeAreaInsets.top,
                           auxLeftWidth: screen.auxiliaryTopLeftArea?.width,
                           auxRightWidth: screen.auxiliaryTopRightArea?.width)
    }

    /// Centred on the notch (or the top-centre of a screen without one), with
    /// its top edge on the top of the screen.
    private static func frame(for metrics: IslandMetrics, on screen: NSScreen) -> NSRect {
        let canvas = metrics.canvasSize
        var centerX = screen.frame.midX
        if metrics.hasNotch, let left = screen.auxiliaryTopLeftArea?.width {
            centerX = screen.frame.minX + left + metrics.notchWidth / 2
        }
        return NSRect(x: (centerX - canvas.width / 2).rounded(),
                      y: screen.frame.maxY - canvas.height,
                      width: canvas.width, height: canvas.height)
    }
}
