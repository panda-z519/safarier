import SwiftUI
import SafarierCore

/// 顶栏独立的调色盘纯图标按钮：点击后弹出浮层，上半区独立选「侧边栏风格」，下半区独立选「配色主题」，自由组合。
struct AppearancePickerToolbarButton: View {
    @Binding var styleRawValue: String
    @Binding var themeRawValue: String
    @State private var isPresented = false

    private var currentStyle: ManagerSidebarStyle {
        ManagerSidebarStyle.resolve(styleRawValue)
    }

    private var currentTheme: ManagerColorTheme {
        ManagerColorTheme.resolve(themeRawValue)
    }

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            Label("外观风格", systemImage: "paintpalette")
        }
        .help(L10n.text("外观风格（%@ · %@）", currentStyle.title, currentTheme.title))
        .accessibilityLabel(Text("外观风格"))
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 12) {
                // 区块 1：侧边栏风格（独立设置）
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("侧边栏风格")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("即时生效")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 6)

                    ForEach(ManagerSidebarStyle.allCases) { style in
                        StyleOptionRow(style: style, isSelected: style == currentStyle) {
                            styleRawValue = style.rawValue
                        }
                    }
                }

                Divider()

                // 区块 2：配色主题（独立设置）
                VStack(alignment: .leading, spacing: 8) {
                    Text("配色主题")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)

                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                        ForEach(ManagerColorTheme.allCases) { theme in
                            ThemeOptionTile(theme: theme, isSelected: theme == currentTheme) {
                                themeRawValue = theme.rawValue
                            }
                        }
                    }
                    .padding(.horizontal, 4)
                }
            }
            .padding(10)
            .frame(width: 268)
        }
    }
}

private struct StyleOptionRow: View {
    let style: ManagerSidebarStyle
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: style.systemImage)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    .frame(width: 22, height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(isSelected ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.05))
                    )

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Text(style.title)
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.primary)
                        if style == .defaultStyle {
                            Text("默认")
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 0.5)
                                .foregroundStyle(.secondary)
                                .background(Capsule().fill(Color.primary.opacity(0.08)))
                        }
                    }
                    Text(style.subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Image(systemName: "checkmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Color.accentColor)
                    .opacity(isSelected ? 1 : 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(RoundedRectangle(cornerRadius: 8))
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isSelected ? Color.accentColor.opacity(0.10) : (isHovered ? Color.primary.opacity(0.055) : Color.clear))
            )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

private struct ThemeOptionTile: View {
    let theme: ManagerColorTheme
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        let swatch = theme.previewColors
        Button(action: action) {
            HStack(spacing: 7) {
                ZStack {
                    Circle()
                        .fill(swatch.surface)
                        .frame(width: 18, height: 18)
                        .overlay(Circle().strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.8))
                    Circle()
                        .fill(swatch.accent)
                        .frame(width: 8, height: 8)
                }
                Text(theme.title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 2)
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity)
            .contentShape(RoundedRectangle(cornerRadius: 8))
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isSelected ? Color.accentColor.opacity(0.12) : (isHovered ? Color.primary.opacity(0.055) : Color.primary.opacity(0.03)))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(isSelected ? Color.accentColor.opacity(0.65) : Color.primary.opacity(0.08), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}
