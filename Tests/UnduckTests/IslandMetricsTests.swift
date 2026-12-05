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
        #expect(notched.size(style: .compact, content: .level(8), open: false) == CGSize(width: 196, height: 32))
        #expect(external.size(style: .expanded, content: .level(8), open: false).height == 0)
        #expect(external.bottomRadius(style: .expanded, open: false) == 0)
    }

    @Test("Compact stays at menu-bar height; expanded drops below it")
    func open() {
        for m in [notched, external] {
            let compact = m.size(style: .compact, content: .level(12), open: true)
            let expanded = m.size(style: .expanded, content: .level(12), open: true)
            #expect(compact.height == m.bandHeight)
            #expect(expanded.height == m.bandHeight + IslandMetrics.dropHeight)
            #expect(compact.width > m.notchWidth)
            #expect(expanded.width > compact.width)
        }
    }

    @Test("Every open state fits the panel, ears included", arguments: IslandStyle.allCases)
    func fitsCanvas(style: IslandStyle) {
        for m in [notched, external] {
            for content in [IslandContent.level(16), .failed] {
                let size = m.size(style: style, content: content, open: true)
                #expect(size.width + 2 * IslandMetrics.earRadius <= m.canvasSize.width)
                #expect(size.height <= m.canvasSize.height)
            }
        }
    }

    @Test("Corners never exceed half the island's height")
    func radii() {
        for m in [notched, external] {
            #expect(m.bottomRadius(style: .compact, open: true) <= m.bandHeight / 2)
            #expect(m.bottomRadius(style: .expanded, open: true)
                    <= (m.bandHeight + IslandMetrics.dropHeight) / 2)
        }
    }
}
