import SwiftUI

@MainActor
final class IslandViewModel: ObservableObject {
    @Published var metrics = IslandMetrics(hasNotch: false, notchWidth: IslandMetrics.virtualNotchWidth,
                                           bandHeight: IslandMetrics.fallbackMenuBarHeight)
    @Published var style: IslandStyle = .bar
    @Published var content: IslandContent = .level(BackgroundLevel.full)
    @Published var isOpen = false
}

/// The island's outline: flush with the top of the screen, with small outward
/// curves (ears) where it meets the edge, the way the notch itself does, and
/// rounded bottom corners. The ears shrink with the height, so a virtual notch
/// at zero height draws nothing at all.
struct IslandShape: Shape {
    var bottomRadius: CGFloat
    var earRadius: CGFloat = IslandMetrics.earRadius

    var animatableData: CGFloat {
        get { bottomRadius }
        set { bottomRadius = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let left = rect.minX + earRadius
        let right = rect.maxX - earRadius
        let ear = min(earRadius, rect.height)
        let r = max(0, min(bottomRadius, rect.height / 2, (right - left) / 2))
        var p = Path()
        p.move(to: CGPoint(x: left - ear, y: rect.minY))
        p.addQuadCurve(to: CGPoint(x: left, y: rect.minY + ear), control: CGPoint(x: left, y: rect.minY))
        p.addLine(to: CGPoint(x: left, y: rect.maxY - r))
        p.addQuadCurve(to: CGPoint(x: left + r, y: rect.maxY), control: CGPoint(x: left, y: rect.maxY))
        p.addLine(to: CGPoint(x: right - r, y: rect.maxY))
        p.addQuadCurve(to: CGPoint(x: right, y: rect.maxY - r), control: CGPoint(x: right, y: rect.maxY))
        p.addLine(to: CGPoint(x: right, y: rect.minY + ear))
        p.addQuadCurve(to: CGPoint(x: right + ear, y: rect.minY), control: CGPoint(x: right, y: rect.minY))
        p.closeSubpath()
        return p
    }
}

struct IslandView: View {
    @ObservedObject var model: IslandViewModel

    var body: some View {
        let m = model.metrics
        let size = m.size(content: model.content, open: model.isOpen)
        let radius = m.bottomRadius(open: model.isOpen)
        IslandShape(bottomRadius: radius)
            .fill(Color.black)
            .frame(width: size.width + 2 * IslandMetrics.earRadius, height: size.height)
            .overlay(alignment: .top) {
                content(band: m.bandHeight)
                    .frame(width: size.width, height: size.height, alignment: .top)
                    .opacity(model.isOpen ? 1 : 0)
                    .scaleEffect(model.isOpen ? 1 : 0.86, anchor: .top)
            }
            // Content leaving as the island changes size fades out inside it,
            // never on the desktop below it.
            .clipShape(IslandShape(bottomRadius: radius))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .accessibilityHidden(true)   // announced instead; the panel takes no input
    }

    @ViewBuilder
    private func content(band: CGFloat) -> some View {
        switch model.content {
        // One branch for both, so muting and unmuting animate the same views
        // instead of swapping them out.
        case .level(let level), .muted(let level):
            let muted = model.content == .muted(level)
            HStack(spacing: 0) {
                SpeakerGlyph(level: muted ? 0 : level).font(.system(size: 14, weight: .semibold))
                Spacer(minLength: 0)
                switch model.style {
                case .bar:
                    // Muted, the bar keeps the level it will come back to, dimmed.
                    LevelBar(fraction: fraction(level), height: 5, dimmed: muted).frame(width: 44)
                case .percentage:
                    Text(muted ? "Muted" : "\(BackgroundLevel.percent(level))%")
                        .font(.system(size: 13, weight: .semibold))
                        .monospacedDigit()
                        .contentTransition(.numericText(value: Double(level)))
                        .frame(width: 44, alignment: .trailing)
                }
            }
            .padding(.leading, 18)
            .padding(.trailing, 16)
            .frame(height: band)

        case .failed:
            HStack(spacing: 0) {
                HStack(spacing: 6) {
                    WarningGlyph().font(.system(size: 12))
                    Text("Unduck").font(.system(size: 12, weight: .semibold)).opacity(0.92)
                }
                Spacer(minLength: 0)
                Text("Not restored").font(.system(size: 12, weight: .medium))
            }
            .padding(.horizontal, 16)
            .frame(height: band)
        }
    }

    private func fraction(_ level: Int) -> Double {
        Double(BackgroundLevel.clamp(level)) / Double(BackgroundLevel.full)
    }
}

/// A speaker whose waves light up with the level, or a slashed speaker at zero.
private struct SpeakerGlyph: View {
    let level: Int
    var body: some View {
        Image(systemName: level == 0 ? "speaker.slash.fill" : "speaker.wave.3.fill",
              variableValue: Double(level) / Double(BackgroundLevel.full))
            .contentTransition(.symbolEffect(.replace))
    }
}

private struct WarningGlyph: View {
    var body: some View {
        Image(systemName: "exclamationmark.triangle.fill")
            .symbolRenderingMode(.palette)
            .foregroundStyle(.black, Color(nsColor: .systemOrange))
    }
}

private struct LevelBar: View {
    let fraction: Double
    let height: CGFloat
    var dimmed = false

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.22))
                Capsule().fill(Color.white.opacity(dimmed ? 0.4 : 1))
                    .frame(width: fraction > 0 ? max(height, geo.size.width * fraction) : 0)
            }
        }
        .frame(height: height)
        .animation(.easeOut(duration: 0.15), value: fraction)
        .animation(.easeOut(duration: 0.15), value: dimmed)
    }
}
