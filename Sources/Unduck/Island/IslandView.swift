import SwiftUI

@MainActor
final class IslandViewModel: ObservableObject {
    @Published var metrics = IslandMetrics(hasNotch: false, notchWidth: IslandMetrics.virtualNotchWidth,
                                           bandHeight: IslandMetrics.fallbackMenuBarHeight)
    @Published var style: IslandStyle = .compact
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
        let size = m.size(style: model.style, content: model.content, open: model.isOpen)
        let radius = m.bottomRadius(style: model.style, open: model.isOpen)
        IslandShape(bottomRadius: radius)
            .fill(Color.black)
            .frame(width: size.width + 2 * IslandMetrics.earRadius, height: size.height)
            .overlay(alignment: .top) {
                content(band: m.bandHeight)
                    .frame(width: size.width, height: size.height, alignment: .top)
                    .opacity(model.isOpen ? 1 : 0)
                    .scaleEffect(model.isOpen ? 1 : 0.86, anchor: .top)
            }
            // Content leaving during a change of style fades out inside the
            // island as it shrinks, never on the desktop below it.
            .clipShape(IslandShape(bottomRadius: radius))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .accessibilityHidden(true)   // announced instead; the panel takes no input
    }

    @ViewBuilder
    private func content(band: CGFloat) -> some View {
        switch (model.style, model.content) {
        case (.compact, .level(let level)):
            HStack(spacing: 0) {
                SpeakerGlyph(level: level).font(.system(size: 14, weight: .semibold))
                Spacer(minLength: 0)
                LevelBar(fraction: fraction(level), height: 5).frame(width: 44)
            }
            .padding(.leading, 18)
            .padding(.trailing, 16)
            .frame(height: band)

        case (.compact, .failed):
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

        case (.expanded, .level(let level)):
            VStack(spacing: 0) {
                HStack {
                    Text("Background").font(.system(size: 12, weight: .semibold)).opacity(0.92)
                    Spacer(minLength: 0)
                    Text(level == 0 ? "Off" : "\(BackgroundLevel.percent(level))%")
                        .font(.system(size: 12, weight: .medium))
                        .monospacedDigit()
                        .contentTransition(.numericText(value: Double(level)))
                        .opacity(0.6)
                }
                .padding(.horizontal, 16)
                .frame(height: band)

                HStack(spacing: 12) {
                    SpeakerGlyph(level: level).font(.system(size: 16, weight: .semibold)).frame(width: 22)
                    LevelBar(fraction: fraction(level), height: 6)
                }
                .padding(.horizontal, 22)
                .frame(height: IslandMetrics.dropHeight - 6)
            }

        case (.expanded, .failed):
            VStack(spacing: 0) {
                HStack {
                    Text("Unduck").font(.system(size: 12, weight: .semibold)).opacity(0.92)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .frame(height: band)

                HStack(spacing: 10) {
                    WarningGlyph().font(.system(size: 16))
                    Text("Couldn’t restore background audio").font(.system(size: 13, weight: .medium))
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 22)
                .frame(height: IslandMetrics.dropHeight - 6)
            }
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

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.22))
                Capsule().fill(Color.white)
                    .frame(width: fraction > 0 ? max(height, geo.size.width * fraction) : 0)
            }
        }
        .frame(height: height)
        .animation(.easeOut(duration: 0.15), value: fraction)
    }
}
