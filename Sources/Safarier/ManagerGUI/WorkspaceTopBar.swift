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
