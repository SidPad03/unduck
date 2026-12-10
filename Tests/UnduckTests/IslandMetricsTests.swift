import Testing
import CoreGraphics
@testable import Unduck

@Suite("Island geometry")
struct IslandMetricsTests {
    /// A 14-inch MacBook Pro at its default scaling.
    let notched = IslandMetrics.make(frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
                                     visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 950),
                                     safeAreaTop: 32, auxLeftWidth: 658, auxRightWidth: 658)
    /// An external display with a 25-point menu bar.
    let external = IslandMetrics.make(frame: CGRect(x: 1512, y: 0, width: 2560, height: 1440),
                                      visibleFrame: CGRect(x: 1512, y: 70, width: 2560, height: 1345),
                                      safeAreaTop: 0, auxLeftWidth: nil, auxRightWidth: nil)

    @Test("A notch is measured from the menu bar on either side of it")
    func notch() {
        #expect(notched.hasNotch)
        #expect(notched.notchWidth == 196)
        #expect(notched.bandHeight == 32)
    }

    @Test("Without a notch there is a virtual one under the menu bar")
    func virtualNotch() {
        #expect(!external.hasNotch)
        #expect(external.notchWidth == IslandMetrics.virtualNotchWidth)
        #expect(external.bandHeight == 25)
    }

    @Test("A menu bar set to hide automatically still gets a band")
    func hiddenMenuBar() {
        let m = IslandMetrics.make(frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                                   visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                                   safeAreaTop: 0, auxLeftWidth: nil, auxRightWidth: nil)
        #expect(m.bandHeight == IslandMetrics.fallbackMenuBarHeight)
    }

    @Test("Closed, the island is the notch, or nothing at all")
    func closed() {
        #expect(notched.size(content: .level(8), open: false) == CGSize(width: 196, height: 32))
        #expect(external.size(content: .level(8), open: false).height == 0)
        #expect(external.bottomRadius(open: false) == 0)
    }

    @Test("Open, it grows sideways and stays at menu-bar height")
    func open() {
        for m in [notched, external] {
            let level = m.size(content: .level(12), open: true)
            #expect(level.height == m.bandHeight)
            #expect(level.width > m.notchWidth)
            #expect(m.size(content: .failed, open: true).height == m.bandHeight)
        }
    }

    @Test("Muting doesn't resize the island")
    func muting() {
        for m in [notched, external] {
            #expect(m.size(content: .muted(12), open: true) == m.size(content: .level(12), open: true))
        }
    }

    @Test("Every open state fits the panel, ears included")
    func fitsCanvas() {
        for m in [notched, external] {
            for content in [IslandContent.level(16), .muted(16), .failed] {
                let size = m.size(content: content, open: true)
                #expect(size.width + 2 * IslandMetrics.earRadius <= m.canvasSize.width)
                #expect(size.height <= m.canvasSize.height)
            }
        }
    }

    @Test("Corners never exceed half the island's height")
    func radii() {
        for m in [notched, external] {
            #expect(m.bottomRadius(open: true) <= m.bandHeight / 2)
        }
    }

    @Test("Bar and percentage are the two styles, and a 0.2.0 setting falls back to the bar")
    func styles() {
        #expect(IslandStyle.allCases == [.bar, .percentage])
        #expect(IslandStyle(rawValue: "compact") == nil)
        #expect(IslandStyle(rawValue: "expanded") == nil)
    }
}
