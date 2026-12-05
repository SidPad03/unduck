import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            hero

            if !model.volumeKeysAllowed {
                permissionCard.padding(.bottom, 16)
            }

            shortcuts
                .opacity(model.volumeKeysAllowed ? 1 : 0.45)

            preferences.padding(.top, 18)

            footer.padding(.top, 18)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 18)
        .frame(width: 400)
        .background(Color(nsColor: Palette.windowBackground))
    }

    // MARK: sections

    private var hero: some View {
        VStack(spacing: 0) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 76, height: 76)
                .padding(.bottom, 10)
                .accessibilityHidden(true)
            Text("Unduck")
                .font(.system(size: 22, weight: .semibold))
                .tracking(-0.2)
            HStack(spacing: 6) {
                Circle()
                    .fill(model.isOnCall ? Color(nsColor: .systemGreen) : Color(nsColor: .systemGray))
                    .frame(width: 7, height: 7)
                Text(model.isOnCall ? "On a call" : "Not on a call")
                    .font(.system(size: 13))
                    .foregroundStyle(Palette.secondary)
            }
            .padding(.top, 4)
            .accessibilityElement(children: .combine)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 12)
        .padding(.bottom, 22)
    }

    private var permissionCard: some View {
        HStack(alignment: .top, spacing: 12) {
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(nsColor: .systemOrange))
                .frame(width: 30, height: 30)
                .overlay(Image(systemName: "keyboard").font(.system(size: 14, weight: .semibold)).foregroundStyle(.white))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Allow Unduck to use the volume keys")
                    .font(.system(size: 13, weight: .semibold))
                Text("Turn on Unduck in Privacy & Security › Accessibility. It only listens for ⌘ + Volume.")
                    .font(.system(size: 12))
                    .foregroundStyle(Palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Open System Settings…") { model.requestVolumeKeyAccess() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .padding(.top, 8)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .groupStyle()
    }

    private var shortcuts: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("During a call")
                .font(.system(size: 13, weight: .semibold))
                .padding(.horizontal, 4)
                .padding(.bottom, 7)
            VStack(spacing: 0) {
                ShortcutRow(title: "Raise background audio", symbol: "speaker.wave.3.fill", keyName: "Volume Up")
                separator
                ShortcutRow(title: "Lower background audio", symbol: "speaker.wave.1.fill", keyName: "Volume Down")
            }
            .groupStyle()
            Text("Changes everything except the call. Your Mac’s own volume stays where it is.")
                .font(.system(size: 11))
                .foregroundStyle(Palette.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 4)
                .padding(.top, 7)
        }
    }

    private var preferences: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Island style").font(.system(size: 13))
                HStack(spacing: 12) {
                    ForEach(IslandStyle.allCases, id: \.self) { style in
                        IslandStyleTile(style: style, isSelected: model.islandStyle == style) {
                            model.islandStyle = style
                            model.previewIsland()
                        }
                    }
                }
            }
            .padding(12)

            separator

            HStack {
                Text("Open at Login").font(.system(size: 13))
                Spacer()
                Toggle("Open at Login", isOn: $model.launchAtLogin)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .frame(height: 42)
        }
        .groupStyle()
    }

    private var footer: some View {
        VStack(spacing: 4) {
            Text("Unduck keeps working after you close this window.\nPress ⌘Q to quit it.")
                .multilineTextAlignment(.center)
            Text("Version \(model.updater.currentVersion)")
        }
        .font(.system(size: 11))
        .foregroundStyle(Palette.secondary)
        .frame(maxWidth: .infinity)
    }

    private var separator: some View {
        Rectangle().fill(Palette.separator).frame(height: 1).padding(.leading, 12)
    }
}

private struct ShortcutRow: View {
    let title: String
    let symbol: String
    let keyName: String

    var body: some View {
        HStack {
            Text(title).font(.system(size: 13))
            Spacer()
            HStack(spacing: 4) {
                Keycap { Text("⌘").font(.system(size: 13, weight: .medium)) }
                Keycap { Image(systemName: symbol).font(.system(size: 11, weight: .semibold)) }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Command \(keyName)")
        }
        .padding(.horizontal, 12)
        .frame(height: 42)
    }
}

private struct Keycap<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        content
            .frame(minWidth: 26, minHeight: 24)
            .background(RoundedRectangle(cornerRadius: 6).fill(Palette.key))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Palette.keyBorder, lineWidth: 1))
            .shadow(color: .black.opacity(0.10), radius: 0, x: 0, y: 1)
    }
}

/// A preview tile in the style of the Appearance picker in System Settings: a
/// small menu bar with the island drawn in it.
private struct IslandStyleTile: View {
    let style: IslandStyle
    let isSelected: Bool
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            VStack(spacing: 6) {
                thumbnail
                    .frame(height: 60)
                    .frame(maxWidth: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 9))
                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Palette.tileBorder, lineWidth: 1))
                    .padding(2)
                    .overlay {
                        if isSelected {
                            RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor, lineWidth: 2.5).padding(-2)
                        }
                    }
                Text(style == .compact ? "Compact" : "Expanded")
                    .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(style == .compact ? "Compact island" : "Expanded island")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    private var thumbnail: some View {
        ZStack(alignment: .top) {
            RadialGradient(colors: [Color(red: 0x3A / 255, green: 0x4A / 255, blue: 0x60 / 255),
                                    Color(red: 0x1E / 255, green: 0x28 / 255, blue: 0x35 / 255)],
                           center: UnitPoint(x: 0.3, y: 0), startRadius: 0, endRadius: 150)
            Rectangle().fill(Color.black.opacity(0.3)).frame(height: 12)
            if style == .compact {
                UnevenRoundedRectangle(bottomLeadingRadius: 5, bottomTrailingRadius: 5)
                    .fill(Color.black)
                    .frame(width: 92, height: 12)
                    .overlay {
                        HStack {
                            Image(systemName: "speaker.wave.2.fill").font(.system(size: 6, weight: .bold))
                            Spacer()
                            miniBar(width: 18, height: 2)
                        }
                        .padding(.horizontal, 7)
                    }
            } else {
                UnevenRoundedRectangle(bottomLeadingRadius: 10, bottomTrailingRadius: 10)
                    .fill(Color.black)
                    .frame(width: 100, height: 28)
                    .overlay(alignment: .top) {
                        VStack(alignment: .leading, spacing: 5) {
                            Capsule().fill(Color.white.opacity(0.7)).frame(width: 22, height: 2)
                            HStack(spacing: 5) {
                                Image(systemName: "speaker.wave.2.fill").font(.system(size: 6, weight: .bold))
                                miniBar(width: nil, height: 3)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.top, 3)
                    }
            }
        }
        .foregroundStyle(.white)
        .accessibilityHidden(true)
    }

    private func miniBar(width: CGFloat?, height: CGFloat) -> some View {
        Capsule().fill(Color.white.opacity(0.3))
            .overlay(alignment: .leading) {
                GeometryReader { geo in
                    Capsule().fill(Color.white).frame(width: geo.size.width * 0.75)
                }
            }
            .frame(width: width, height: height)
    }
}

private extension View {
    func groupStyle() -> some View {
        background(RoundedRectangle(cornerRadius: 12).fill(Palette.group))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Palette.groupBorder, lineWidth: 1))
    }
}
