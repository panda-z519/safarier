import SwiftUI
import SafarierCore

// MARK: - 纯逻辑展示状态（100% 确定性，便于无窗口单元测试）

/// 工作台宿主机 VPN / TUN 状态横幅的纯逻辑展示模型。
struct HostVPNBannerPresentation: Equatable, Sendable {
    enum Mode: Equatable, Sendable {
        /// 无活跃 TUN 且策略为自动绕过：常态不占位、零视觉噪音。
        case hidden
        /// 检测到活跃 TUN，当前自动通过物理网卡绕过宿主机隧道。
        case bypassingActiveTunnel(interfaceDisplayName: String?, interfaceName: String?)
        /// 检测到活跃 TUN 且策略为自动绕过，但当前找不到在线物理网卡（已 Fail-Closed 拦截）。
        case bypassBlockedNoPhysicalInterface
        /// 用户已开启「允许经本机 VPN 中转」逃生开关；无论当前有无活跃 TUN 均显式展示。
        case relayingThroughHostVPN(hasActiveTunnel: Bool)
    }

    let mode: Mode
    let isVisible: Bool
    let title: String
    let subtitle: String
    let toggleButtonTitle: String
    let targetPolicyOnToggle: HostVPNPolicy
    let isWarningTone: Bool

    static func resolve(
        policy: HostVPNPolicy,
        hasActiveTunnel: Bool,
        primaryPhysicalDisplayName: String?,
        primaryPhysicalInterfaceName: String?
    ) -> HostVPNBannerPresentation {
        switch policy {
        case .allowRelay:
            let title = hasActiveTunnel
                ? L10n.text("当前允许经本机 VPN 中转")
                : L10n.text("已开启经本机 VPN 中转")
            let subtitle = hasActiveTunnel
                ? L10n.text("检测到本机 VPN/TUN；代理出站与节点测速将跟随系统路由中转，可能带来二次加密或延迟升高。")
                : L10n.text("当前未检测到活跃本机 VPN/TUN；开启隧道后，代理出站与节点测速将跟随系统路由中转。")
            return HostVPNBannerPresentation(
                mode: .relayingThroughHostVPN(hasActiveTunnel: hasActiveTunnel),
                isVisible: true,
                title: title,
                subtitle: subtitle,
                toggleButtonTitle: L10n.text("恢复自动绕过"),
                targetPolicyOnToggle: .bypassWhenTunnelActive,
                isWarningTone: true
            )

        case .bypassWhenTunnelActive:
            guard hasActiveTunnel else {
                return HostVPNBannerPresentation(
                    mode: .hidden,
                    isVisible: false,
                    title: "",
                    subtitle: "",
                    toggleButtonTitle: "",
                    targetPolicyOnToggle: .allowRelay,
                    isWarningTone: false
                )
            }

            let displayName = normalized(primaryPhysicalDisplayName)
            let interfaceName = normalized(primaryPhysicalInterfaceName)

            guard displayName != nil || interfaceName != nil else {
                return HostVPNBannerPresentation(
                    mode: .bypassBlockedNoPhysicalInterface,
                    isVisible: true,
                    title: L10n.text("未找到可用物理网卡，自动绕过已拦截"),
                    subtitle: L10n.text("当前检测到本机 VPN/TUN，但没有在线物理网卡可直连；请连接 Wi-Fi 或有线网络，或切换为经本机 VPN 中转。"),
                    toggleButtonTitle: L10n.text("改走本机 VPN"),
                    targetPolicyOnToggle: .allowRelay,
                    isWarningTone: true
                )
            }

            let subtitle: String
            if let displayName, let interfaceName, displayName != interfaceName {
                subtitle = L10n.text("代理出站与节点测速正经由物理网卡 %@（%@）直连，避免代理二次套娃。", displayName, interfaceName)
            } else {
                let label = displayName ?? interfaceName ?? ""
                subtitle = L10n.text("代理出站与节点测速正经由物理网卡 %@ 直连，避免代理二次套娃。", label)
            }

            return HostVPNBannerPresentation(
                mode: .bypassingActiveTunnel(
                    interfaceDisplayName: displayName,
                    interfaceName: interfaceName
                ),
                isVisible: true,
                title: L10n.text("已自动绕过本机 VPN / TUN"),
                subtitle: subtitle,
                toggleButtonTitle: L10n.text("改走本机 VPN"),
                targetPolicyOnToggle: .allowRelay,
                isWarningTone: false
            )
        }
    }

    private static func normalized(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

/// 订阅节点测速在绕过本机 VPN 模式下全部失败时的逃生提示纯逻辑模型。
struct SubscriptionAllTimeoutEscapePresentation: Equatable, Sendable {
    let isVisible: Bool
    let title: String
    let subtitle: String
    let actionButtonTitle: String

    /// 仅当绕过策略生效、存在活跃 TUN、未在测速中、已测节点数大于 0 且全部失败时展示逃生条。
    static func shouldShow(
        policy: HostVPNPolicy,
        hasActiveTunnel: Bool,
        testedNodeCount: Int,
        succeededNodeCount: Int,
        isTesting: Bool
    ) -> Bool {
        policy == .bypassWhenTunnelActive
            && hasActiveTunnel
            && !isTesting
            && testedNodeCount > 0
            && succeededNodeCount == 0
    }

    static func resolve(
        policy: HostVPNPolicy,
        hasActiveTunnel: Bool,
        testedNodeCount: Int,
        succeededNodeCount: Int,
        isTesting: Bool
    ) -> SubscriptionAllTimeoutEscapePresentation {
        guard shouldShow(
            policy: policy,
            hasActiveTunnel: hasActiveTunnel,
            testedNodeCount: testedNodeCount,
            succeededNodeCount: succeededNodeCount,
            isTesting: isTesting
        ) else {
            return SubscriptionAllTimeoutEscapePresentation(
                isVisible: false,
                title: "",
                subtitle: "",
                actionButtonTitle: ""
            )
        }

        return SubscriptionAllTimeoutEscapePresentation(
            isVisible: true,
            title: L10n.text("绕过本机 VPN 测速全部失败"),
            subtitle: L10n.text("已测 %lld 个节点均不可达。若节点需依赖本机 VPN 或企业内网连通，可一键切换并复测。", testedNodeCount),
            actionButtonTitle: L10n.text("切换经本机 VPN 复测")
        )
    }
}

/// Mieru 协议在活跃 TUN 自动绕过模式下的诚实能力边界提示模型。
struct MieruTunnelNoticePresentation: Equatable, Sendable {
    let isVisible: Bool
    let badgeTitle: String
    let message: String

    static func shouldShow(
        policy: HostVPNPolicy,
        hasActiveTunnel: Bool,
        containsMieruNode: Bool
    ) -> Bool {
        policy == .bypassWhenTunnelActive && hasActiveTunnel && containsMieruNode
    }

    static func shouldShow(
        policy: HostVPNPolicy,
        hasActiveTunnel: Bool,
        nodes: [SubscriptionNode]
    ) -> Bool {
        shouldShow(
            policy: policy,
            hasActiveTunnel: hasActiveTunnel,
            containsMieruNode: nodes.contains { $0.type == .mieru }
        )
    }

    static func shouldShow(
        policy: HostVPNPolicy,
        hasActiveTunnel: Bool,
        nodeType: SubscriptionNodeType
    ) -> Bool {
        shouldShow(
            policy: policy,
            hasActiveTunnel: hasActiveTunnel,
            containsMieruNode: nodeType == .mieru
        )
    }

    static func resolve(
        policy: HostVPNPolicy,
        hasActiveTunnel: Bool,
        containsMieruNode: Bool
    ) -> MieruTunnelNoticePresentation {
        guard shouldShow(
            policy: policy,
            hasActiveTunnel: hasActiveTunnel,
            containsMieruNode: containsMieruNode
        ) else {
            return MieruTunnelNoticePresentation(isVisible: false, badgeTitle: "", message: "")
        }

        return MieruTunnelNoticePresentation(
            isVisible: true,
            badgeTitle: L10n.text("跟随系统路由"),
            message: L10n.text("Mieru 暂不支持自动绕过本机 VPN/TUN，将跟随系统路由")
        )
    }

    static func resolve(
        policy: HostVPNPolicy,
        hasActiveTunnel: Bool,
        nodes: [SubscriptionNode]
    ) -> MieruTunnelNoticePresentation {
        resolve(
            policy: policy,
            hasActiveTunnel: hasActiveTunnel,
            containsMieruNode: nodes.contains { $0.type == .mieru }
        )
    }

    static func resolve(
        policy: HostVPNPolicy,
        hasActiveTunnel: Bool,
        nodeType: SubscriptionNodeType
    ) -> MieruTunnelNoticePresentation {
        resolve(
            policy: policy,
            hasActiveTunnel: hasActiveTunnel,
            containsMieruNode: nodeType == .mieru
        )
    }
}

// MARK: - SwiftUI 高对比度无噪音组件

/// 工作台宿主机 VPN / TUN 状态横幅：常态隐藏，仅在检测到活跃 TUN 或启用中转逃生开关时展示。
struct HostVPNStatusBannerView: View {
    let presentation: HostVPNBannerPresentation
    let onSwitchPolicy: (HostVPNPolicy) -> Void

    @Environment(\.managerAppearancePalette) private var palette

    init(
        presentation: HostVPNBannerPresentation,
        onSwitchPolicy: @escaping (HostVPNPolicy) -> Void
    ) {
        self.presentation = presentation
        self.onSwitchPolicy = onSwitchPolicy
    }

    init(
        policy: HostVPNPolicy,
        hasActiveTunnel: Bool,
        primaryPhysicalDisplayName: String?,
        primaryPhysicalInterfaceName: String?,
        onSwitchPolicy: @escaping (HostVPNPolicy) -> Void
    ) {
        self.presentation = HostVPNBannerPresentation.resolve(
            policy: policy,
            hasActiveTunnel: hasActiveTunnel,
            primaryPhysicalDisplayName: primaryPhysicalDisplayName,
            primaryPhysicalInterfaceName: primaryPhysicalInterfaceName
        )
        self.onSwitchPolicy = onSwitchPolicy
    }

    @ViewBuilder
    var body: some View {
        switch presentation.mode {
        case .hidden:
            EmptyView()
        case .bypassingActiveTunnel:
            bannerCard(
                systemImage: "checkmark.shield.fill",
                foreground: palette.positiveBadgeText,
                background: palette.positiveBadgeBackground,
                border: palette.positiveBadgeBorder
            )
        case .bypassBlockedNoPhysicalInterface:
            bannerCard(
                systemImage: "exclamationmark.triangle.fill",
                foreground: palette.dangerBadgeText,
                background: palette.dangerBadgeFill,
                border: palette.dangerBadgeStroke
            )
        case .relayingThroughHostVPN:
            bannerCard(
                systemImage: "arrow.triangle.branch",
                foreground: palette.warningBadgeText,
                background: palette.warningBadgeBackground,
                border: palette.warningBadgeBorder
            )
        }
    }

    private func bannerCard(
        systemImage: String,
        foreground: Color,
        background: Color,
        border: Color
    ) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(foreground)
                .frame(width: 24, height: 24)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(presentation.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(foreground)
                    .lineLimit(1)
                Text(presentation.subtitle)
                    .font(.caption2)
                    .foregroundStyle(palette.primaryText)
                    .lineLimit(2)
            }
            .layoutPriority(1)

            Spacer(minLength: 8)

            Button {
                onSwitchPolicy(presentation.targetPolicyOnToggle)
            } label: {
                Text(presentation.toggleButtonTitle)
                    .lineLimit(1)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize()
            .accessibilityIdentifier("host-vpn-policy-toggle-button")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 8).fill(background))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(border, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("host-vpn-status-banner")
    }
}

/// 订阅节点在绕过活跃 TUN 模式下测速全部失败时的紧凑逃生警示条。
struct SubscriptionAllTimeoutEscapeBannerView: View {
    let presentation: SubscriptionAllTimeoutEscapePresentation
    let onSwitchAndRetest: () -> Void

    @Environment(\.managerAppearancePalette) private var palette

    init(
        presentation: SubscriptionAllTimeoutEscapePresentation,
        onSwitchAndRetest: @escaping () -> Void
    ) {
        self.presentation = presentation
        self.onSwitchAndRetest = onSwitchAndRetest
    }

    init(
        policy: HostVPNPolicy,
        hasActiveTunnel: Bool,
        testedNodeCount: Int,
        succeededNodeCount: Int,
        isTesting: Bool,
        onSwitchAndRetest: @escaping () -> Void
    ) {
        self.presentation = SubscriptionAllTimeoutEscapePresentation.resolve(
            policy: policy,
            hasActiveTunnel: hasActiveTunnel,
            testedNodeCount: testedNodeCount,
            succeededNodeCount: succeededNodeCount,
            isTesting: isTesting
        )
        self.onSwitchAndRetest = onSwitchAndRetest
    }

    @ViewBuilder
    var body: some View {
        if presentation.isVisible {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(palette.warningBadgeText)
                    .frame(width: 24, height: 24)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(presentation.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.warningBadgeText)
                        .lineLimit(1)
                    Text(presentation.subtitle)
                        .font(.caption2)
                        .foregroundStyle(palette.primaryText)
                        .lineLimit(2)
                }
                .layoutPriority(1)

                Spacer(minLength: 8)

                Button {
                    onSwitchAndRetest()
                } label: {
                    Label(presentation.actionButtonTitle, systemImage: "arrow.clockwise")
                        .lineLimit(1)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .fixedSize()
                .accessibilityIdentifier("host-vpn-retest-via-vpn-button")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 8).fill(palette.warningBadgeBackground))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.warningBadgeBorder, lineWidth: 1))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("host-vpn-all-timeout-escape-banner")
        } else {
            EmptyView()
        }
    }
}

/// 订阅详情与节点列表中用于说明 Mieru 暂不支持自动绕过本机 VPN/TUN 的诚实提示组件。
struct MieruTunnelLimitationBadgeView: View {
    enum Style: Equatable, Sendable {
        /// 行内紧凑胶囊徽标（附悬浮完整说明，适用于节点表协议/状态列）。
        case compactBadge
        /// 订阅头部紧凑说明条（适用于含 Mieru 节点的订阅详情页）。
        case inlineBanner
    }

    let presentation: MieruTunnelNoticePresentation
    let style: Style

    @Environment(\.managerAppearancePalette) private var palette

    init(
        presentation: MieruTunnelNoticePresentation,
        style: Style = .compactBadge
    ) {
        self.presentation = presentation
        self.style = style
    }

    init(
        policy: HostVPNPolicy,
        hasActiveTunnel: Bool,
        nodeType: SubscriptionNodeType,
        style: Style = .compactBadge
    ) {
        self.presentation = MieruTunnelNoticePresentation.resolve(
            policy: policy,
            hasActiveTunnel: hasActiveTunnel,
            nodeType: nodeType
        )
        self.style = style
    }

    init(
        policy: HostVPNPolicy,
        hasActiveTunnel: Bool,
        nodes: [SubscriptionNode],
        style: Style = .inlineBanner
    ) {
        self.presentation = MieruTunnelNoticePresentation.resolve(
            policy: policy,
            hasActiveTunnel: hasActiveTunnel,
            nodes: nodes
        )
        self.style = style
    }

    @ViewBuilder
    var body: some View {
        if presentation.isVisible {
            switch style {
            case .compactBadge:
                SemanticStatusBadge(
                    title: presentation.badgeTitle,
                    systemImage: "info.circle.fill",
                    tone: .warning
                )
                .fixedSize(horizontal: true, vertical: false)
                .help(presentation.message)
                .accessibilityLabel(Text(presentation.message))
                .accessibilityIdentifier("mieru-tunnel-limitation-badge")

            case .inlineBanner:
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.warningBadgeText)
                        .accessibilityHidden(true)
                    Text(presentation.message)
                        .font(.caption)
                        .foregroundStyle(palette.primaryText)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 8).fill(palette.warningBadgeBackground))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.warningBadgeBorder, lineWidth: 1))
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("mieru-tunnel-limitation-banner")
            }
        } else {
            EmptyView()
        }
    }
}
