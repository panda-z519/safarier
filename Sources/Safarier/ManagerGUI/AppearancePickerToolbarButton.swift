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
            Label(L10n.text("外观风格"), systemImage: "paintpalette")
        }
        .help(L10n.text("外观风格（%@ · %@）", currentStyle.title, currentTheme.title))
        .accessibilityLabel(L10n.text("外观风格"))
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            ManagerAppearanceProvider(sidebarStyle: currentStyle, colorTheme: currentTheme) {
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

                    // 区块 2：经典三档外观模式（跟随系统 / 浅色 / 深色）
                    VStack(alignment: .leading, spacing: 8) {
                        Text("外观模式")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)

                        HStack(spacing: 6) {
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
}

private struct StyleOptionRow: View {
    let style: ManagerSidebarStyle
    let isSelected: Bool
    let action: () -> Void

    @Environment(\.managerAppearancePalette) private var palette
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: style.systemImage)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(isSelected ? palette.selectedOptionIconColor : palette.secondaryText)
                    .frame(width: 22, height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(isSelected ? palette.selectedOptionIconBackground : palette.cardSecondaryBackground)
                    )

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Text(style.title)
                            .font(.callout.weight(.medium))
                            .foregroundStyle(palette.primaryText)
                        if style == .defaultStyle {
                            Text("默认")
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 0.5)
                                .foregroundStyle(palette.secondaryText)
                                .background(Capsule().fill(palette.hoverBackground))
                        }
                    }
                    Text(style.subtitle)
                        .font(.caption2)
                        .foregroundStyle(palette.secondaryText)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Image(systemName: "checkmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(palette.selectedOptionIconColor)
                    .opacity(isSelected ? 1 : 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(RoundedRectangle(cornerRadius: 8))
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isSelected ? palette.selectedOptionBackground : (isHovered ? palette.hoverBackground : Color.clear))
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

    @Environment(\.managerAppearancePalette) private var palette
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: theme.systemImage)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isSelected ? palette.selectedOptionIconColor : palette.secondaryText)
                Text(theme.title)
                    .font(.caption2.weight(isSelected ? .semibold : .medium))
                    .foregroundStyle(palette.primaryText)
                    .lineLimit(1)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity)
            .contentShape(RoundedRectangle(cornerRadius: 8))
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isSelected ? palette.selectedOptionBackground : (isHovered ? palette.hoverBackground : palette.cardSecondaryBackground))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(isSelected ? palette.selectedOptionBorder : palette.borderColor, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}
