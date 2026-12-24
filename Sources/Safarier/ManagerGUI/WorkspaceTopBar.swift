import SwiftUI

/// 独立工作台（代理与订阅 / Safari 扩展中心）共享的顶栏按钮与底栏规范：
/// 统一 28pt 高度、7pt 圆角、12pt medium 字号、单行不折行与完整点击热区，避免各工作台复制粘贴导致视觉或交互漂移。
struct WorkspaceTopBarButton: View {
    enum Style {
        case back
        case secondary
        case primary
    }

    let style: Style
    let title: String
    let systemImage: String
    var showsProgress: Bool = false
    var disabled: Bool = false
    let action: () -> Void

    @Environment(\.managerAppearancePalette) private var palette

    private var foregroundColor: Color {
        switch style {
        case .back: return palette.secondaryText
        case .secondary: return palette.primaryText
        case .primary: return palette.accentForeground
        }
    }

    private var backgroundColor: Color {
        switch style {
        case .back, .secondary: return palette.cardBackground
        case .primary: return palette.accentColor
        }
    }

    private var horizontalPadding: CGFloat {
        style == .primary ? 11 : 10
    }

    private var iconSpacing: CGFloat {
        style == .back ? 4 : 5
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: iconSpacing) {
                if showsProgress {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: systemImage)
                        .font(.system(size: 11, weight: .semibold))
                }
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, horizontalPadding)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 7).fill(backgroundColor))
            .overlay {
                if style != .primary {
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(palette.borderColor, lineWidth: 1)
                }
            }
            .opacity(disabled ? 0.55 : 1)
            .contentShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .disabled(disabled)
    }
}

private struct WorkspaceTopBarChromeModifier: ViewModifier {
    @Environment(\.managerAppearancePalette) private var palette

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background {
                if palette.usesSystemChrome {
                    Rectangle().fill(.bar)
                } else {
                    palette.cardBackground
                }
            }
    }
}

extension View {
    func workspaceTopBarChrome() -> some View {
        modifier(WorkspaceTopBarChromeModifier())
    }
}

/// 独立工作台共享的比例宽度分段切换条：
/// 按每个分段自身文本自然宽度排布（不强制按最长分段等宽拉伸），
/// 兼顾 2 分页与 Beta 3 分页在默认与窄窗下的零裁切、零撑窗表现。
struct WorkspaceSegmentedTabItem<Tab: Hashable>: Identifiable {
    let tab: Tab
    let title: String

    var id: Tab { tab }
}

struct WorkspaceSegmentedTabBar<Tab: Hashable>: View {
    let accessibilityLabel: String
    let items: [WorkspaceSegmentedTabItem<Tab>]
    @Binding var selection: Tab

    @Environment(\.managerAppearancePalette) private var palette

    var body: some View {
        HStack(spacing: 2) {
            ForEach(items) { item in
                let isSelected = selection == item.tab
                Button {
                    selection = item.tab
                } label: {
                    Text(item.title)
                        .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                        .lineLimit(1)
                        .foregroundStyle(isSelected ? palette.accentForeground : palette.primaryText)
                        .padding(.horizontal, 11)
                        .frame(height: 24)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(isSelected ? palette.accentColor : Color.clear)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(2)
        .frame(height: 28)
        .background(RoundedRectangle(cornerRadius: 8).fill(palette.cardSecondaryBackground))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.borderColor, lineWidth: 0.75))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityLabel)
    }
}
