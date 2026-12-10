import CoreGraphics

/// What the island shows beside the speaker. Either way it grows sideways out
/// of the notch and stays at menu-bar height.
enum IslandStyle: String, CaseIterable {
    /// A level bar.
    case bar
    /// The level as a percentage.
    case percentage
}

enum IslandContent: Equatable {
    case level(Int)
    /// Muted with ⌘ + Mute, keeping the level that unmuting brings back.
    case muted(Int)
    /// Background audio could not be restored on this call.
    case failed
}

/// The island's shape on one screen. Pure geometry, so it can be tested
/// without a notched display.
///
/// On a notched MacBook the island starts as the notch itself and grows out of
/// it. Anywhere else (an older MacBook, an external display, clamshell mode)
/// there is a virtual notch of zero height at the top-centre of the screen, and
/// the island drops out of the top edge.
struct IslandMetrics: Equatable {
    var hasNotch: Bool
    /// The hardware notch's width, or the virtual one's.
    var notchWidth: CGFloat
    /// The notch's height, or the menu bar's.
    var bandHeight: CGFloat

    static let virtualNotchWidth: CGFloat = 180
    static let fallbackMenuBarHeight: CGFloat = 24
    /// The little outward curves where the island meets the top of the screen.
    static let earRadius: CGFloat = 8

    /// - Parameters:
    ///   - safeAreaTop: `NSScreen.safeAreaInsets.top`; non-zero only under a notch.
    ///   - auxLeftWidth, auxRightWidth: widths of `auxiliaryTopLeftArea` and
    ///     `auxiliaryTopRightArea`, the menu bar on either side of the notch.
    static func make(frame: CGRect, visibleFrame: CGRect, safeAreaTop: CGFloat,
                     auxLeftWidth: CGFloat?, auxRightWidth: CGFloat?) -> IslandMetrics {
        if safeAreaTop > 0, let left = auxLeftWidth, let right = auxRightWidth {
            let width = frame.width - left - right
            if width > 0 {
                return IslandMetrics(hasNotch: true, notchWidth: width, bandHeight: safeAreaTop)
            }
        }
        // With the menu bar set to hide automatically the visible frame reaches
        // the top of the screen, so there is no bar to measure.
        let menuBar = frame.maxY - visibleFrame.maxY
        return IslandMetrics(hasNotch: false, notchWidth: virtualNotchWidth,
                             bandHeight: menuBar > 0 ? menuBar : fallbackMenuBarHeight)
    }

    /// How far the island reaches past each side of the notch. Content lives in
    /// these wings: nothing can be drawn under the camera. The bar and a
    /// percentage take the same room, so switching styles doesn't resize it,
    /// and neither does muting.
    func wing(content: IslandContent) -> CGFloat {
        switch content {
        case .level, .muted: return 64
        case .failed: return 112
        }
    }

    /// The island's body, ears not included.
    func size(content: IslandContent, open: Bool) -> CGSize {
        guard open else {
            return CGSize(width: notchWidth, height: hasNotch ? bandHeight : 0)
        }
        return CGSize(width: notchWidth + 2 * wing(content: content), height: bandHeight)
    }

    func bottomRadius(open: Bool) -> CGFloat {
        guard open else { return hasNotch ? min(10, bandHeight / 3) : 0 }
        return min(14, bandHeight / 2)
    }

    /// The panel the island is drawn in: big enough for its largest state, so
    /// the panel never has to move or resize while the island animates.
    var canvasSize: CGSize {
        let widest = notchWidth + 2 * 112 + 2 * Self.earRadius
        return CGSize(width: widest + 24, height: bandHeight + 8)
    }
}
