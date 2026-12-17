import XCTest
import SafarierCore
@testable import Safarier

final class HostVPNStatusBannerTests: XCTestCase {
    // MARK: - HostVPNBannerPresentation

    func testHiddenWhenNoActiveTunnelAndDefaultBypassPolicy() {
        let withInterface = HostVPNBannerPresentation.resolve(
            policy: .bypassWhenTunnelActive,
            hasActiveTunnel: false,
            primaryPhysicalDisplayName: "Wi-Fi",
            primaryPhysicalInterfaceName: "en0"
        )
        XCTAssertEqual(withInterface.mode, .hidden)
        XCTAssertFalse(withInterface.isVisible)
        XCTAssertFalse(withInterface.isWarningTone)
        XCTAssertEqual(withInterface.targetPolicyOnToggle, .allowRelay)
        XCTAssertTrue(withInterface.title.isEmpty)
        XCTAssertTrue(withInterface.subtitle.isEmpty)
        XCTAssertTrue(withInterface.toggleButtonTitle.isEmpty)

        let withoutInterface = HostVPNBannerPresentation.resolve(
            policy: .bypassWhenTunnelActive,
            hasActiveTunnel: false,
            primaryPhysicalDisplayName: nil,
            primaryPhysicalInterfaceName: nil
        )
        XCTAssertEqual(withoutInterface, withInterface)
    }

    func testBypassingActiveTunnelWithOnlinePhysicalInterface() {
        let full = HostVPNBannerPresentation.resolve(
            policy: .bypassWhenTunnelActive,
            hasActiveTunnel: true,
            primaryPhysicalDisplayName: "Wi-Fi",
            primaryPhysicalInterfaceName: "en0"
        )
        XCTAssertEqual(
            full.mode,
            .bypassingActiveTunnel(interfaceDisplayName: "Wi-Fi", interfaceName: "en0")
        )
        XCTAssertTrue(full.isVisible)
        XCTAssertFalse(full.isWarningTone)
        XCTAssertEqual(full.targetPolicyOnToggle, .allowRelay)
        XCTAssertFalse(full.title.isEmpty)
        XCTAssertTrue(full.subtitle.contains("Wi-Fi"))
        XCTAssertTrue(full.subtitle.contains("en0"))
        XCTAssertFalse(full.toggleButtonTitle.isEmpty)

        // 仅提供 BSD 网卡名时依然进入绕过状态，且副标题展示网卡名。
        let interfaceOnly = HostVPNBannerPresentation.resolve(
            policy: .bypassWhenTunnelActive,
            hasActiveTunnel: true,
            primaryPhysicalDisplayName: "   ",
            primaryPhysicalInterfaceName: "en0"
        )
        XCTAssertEqual(
            interfaceOnly.mode,
            .bypassingActiveTunnel(interfaceDisplayName: nil, interfaceName: "en0")
        )
        XCTAssertTrue(interfaceOnly.isVisible)
        XCTAssertFalse(interfaceOnly.isWarningTone)
        XCTAssertEqual(interfaceOnly.targetPolicyOnToggle, .allowRelay)
        XCTAssertTrue(interfaceOnly.subtitle.contains("en0"))

        // 显示名与网卡名一致时不重复拼接括号。
        let sameName = HostVPNBannerPresentation.resolve(
            policy: .bypassWhenTunnelActive,
            hasActiveTunnel: true,
            primaryPhysicalDisplayName: "en0",
            primaryPhysicalInterfaceName: "en0"
        )
        XCTAssertEqual(
            sameName.mode,
            .bypassingActiveTunnel(interfaceDisplayName: "en0", interfaceName: "en0")
        )
        XCTAssertFalse(sameName.subtitle.contains("en0（en0）"))
    }

    func testBypassBlockedWhenActiveTunnelHasNoOnlinePhysicalInterface() {
        let nilInputs = HostVPNBannerPresentation.resolve(
            policy: .bypassWhenTunnelActive,
            hasActiveTunnel: true,
            primaryPhysicalDisplayName: nil,
            primaryPhysicalInterfaceName: nil
        )
        XCTAssertEqual(nilInputs.mode, .bypassBlockedNoPhysicalInterface)
        XCTAssertTrue(nilInputs.isVisible)
        XCTAssertTrue(nilInputs.isWarningTone)
        XCTAssertEqual(nilInputs.targetPolicyOnToggle, .allowRelay)
        XCTAssertFalse(nilInputs.title.isEmpty)
        XCTAssertFalse(nilInputs.subtitle.isEmpty)
        XCTAssertFalse(nilInputs.toggleButtonTitle.isEmpty)

        let whitespaceInputs = HostVPNBannerPresentation.resolve(
            policy: .bypassWhenTunnelActive,
            hasActiveTunnel: true,
            primaryPhysicalDisplayName: " \n ",
            primaryPhysicalInterfaceName: "\t"
        )
        XCTAssertEqual(whitespaceInputs, nilInputs)
    }

    func testAllowRelayAlwaysVisibleWithAndWithoutActiveTunnel() {
        let withTunnel = HostVPNBannerPresentation.resolve(
            policy: .allowRelay,
            hasActiveTunnel: true,
            primaryPhysicalDisplayName: "Wi-Fi",
            primaryPhysicalInterfaceName: "en0"
        )
        XCTAssertEqual(withTunnel.mode, .relayingThroughHostVPN(hasActiveTunnel: true))
        XCTAssertTrue(withTunnel.isVisible)
        XCTAssertTrue(withTunnel.isWarningTone)
        XCTAssertEqual(withTunnel.targetPolicyOnToggle, .bypassWhenTunnelActive)
        XCTAssertFalse(withTunnel.title.isEmpty)
        XCTAssertFalse(withTunnel.subtitle.isEmpty)
        XCTAssertFalse(withTunnel.toggleButtonTitle.isEmpty)

        let withoutTunnel = HostVPNBannerPresentation.resolve(
            policy: .allowRelay,
            hasActiveTunnel: false,
            primaryPhysicalDisplayName: nil,
            primaryPhysicalInterfaceName: nil
        )
        XCTAssertEqual(withoutTunnel.mode, .relayingThroughHostVPN(hasActiveTunnel: false))
        XCTAssertTrue(withoutTunnel.isVisible)
        XCTAssertTrue(withoutTunnel.isWarningTone)
        XCTAssertEqual(withoutTunnel.targetPolicyOnToggle, .bypassWhenTunnelActive)
        XCTAssertEqual(withoutTunnel.toggleButtonTitle, withTunnel.toggleButtonTitle)
        XCTAssertNotEqual(withoutTunnel.subtitle, withTunnel.subtitle)
    }

    // MARK: - SubscriptionAllTimeoutEscapePresentation

    func testSubscriptionAllTimeoutEscapeBoundaries() {
        // 绕过 + 活跃 TUN + 非测速中 + 已测节点 > 0 + 成功 == 0 → 显示
        XCTAssertTrue(
            SubscriptionAllTimeoutEscapePresentation.shouldShow(
                policy: .bypassWhenTunnelActive,
                hasActiveTunnel: true,
                testedNodeCount: 5,
                succeededNodeCount: 0,
                isTesting: false
            )
        )
        let visible = SubscriptionAllTimeoutEscapePresentation.resolve(
            policy: .bypassWhenTunnelActive,
            hasActiveTunnel: true,
            testedNodeCount: 5,
            succeededNodeCount: 0,
            isTesting: false
        )
        XCTAssertTrue(visible.isVisible)
        XCTAssertFalse(visible.title.isEmpty)
        XCTAssertTrue(visible.subtitle.contains("5"))
        XCTAssertFalse(visible.actionButtonTitle.isEmpty)

        // 测速中不显示
        XCTAssertFalse(
            SubscriptionAllTimeoutEscapePresentation.shouldShow(
                policy: .bypassWhenTunnelActive,
                hasActiveTunnel: true,
                testedNodeCount: 5,
                succeededNodeCount: 0,
                isTesting: true
            )
        )

        // 存在成功节点不显示
        XCTAssertFalse(
            SubscriptionAllTimeoutEscapePresentation.shouldShow(
                policy: .bypassWhenTunnelActive,
                hasActiveTunnel: true,
                testedNodeCount: 5,
                succeededNodeCount: 1,
                isTesting: false
            )
        )

        // 已允许经本机 VPN 中转不显示
        XCTAssertFalse(
            SubscriptionAllTimeoutEscapePresentation.shouldShow(
                policy: .allowRelay,
                hasActiveTunnel: true,
                testedNodeCount: 5,
                succeededNodeCount: 0,
                isTesting: false
            )
        )

        // 无活跃 TUN 不显示
        XCTAssertFalse(
            SubscriptionAllTimeoutEscapePresentation.shouldShow(
                policy: .bypassWhenTunnelActive,
                hasActiveTunnel: false,
                testedNodeCount: 5,
                succeededNodeCount: 0,
                isTesting: false
            )
        )

        // 0 个已测节点不显示
        XCTAssertFalse(
            SubscriptionAllTimeoutEscapePresentation.shouldShow(
                policy: .bypassWhenTunnelActive,
                hasActiveTunnel: true,
                testedNodeCount: 0,
                succeededNodeCount: 0,
                isTesting: false
            )
        )

        // 隐藏态文案清空
        let hidden = SubscriptionAllTimeoutEscapePresentation.resolve(
            policy: .bypassWhenTunnelActive,
            hasActiveTunnel: true,
            testedNodeCount: 5,
            succeededNodeCount: 2,
            isTesting: false
        )
        XCTAssertFalse(hidden.isVisible)
        XCTAssertTrue(hidden.title.isEmpty)
        XCTAssertTrue(hidden.subtitle.isEmpty)
        XCTAssertTrue(hidden.actionButtonTitle.isEmpty)
    }

    // MARK: - MieruTunnelNoticePresentation

    func testMieruTunnelNoticePresentationConditions() {
        let mieruNode = SubscriptionNode(
            name: "Mieru HK",
            type: .mieru,
            server: "mieru.example.com",
            serverPort: 443
        )
        let vlessNode = SubscriptionNode(
            name: "VLESS JP",
            type: .vless,
            server: "vless.example.com",
            serverPort: 443
        )

        // 仅在策略为绕过 + 活跃 TUN + 含 Mieru 节点时展示
        let shownByNodes = MieruTunnelNoticePresentation.resolve(
            policy: .bypassWhenTunnelActive,
            hasActiveTunnel: true,
            nodes: [vlessNode, mieruNode]
        )
        XCTAssertTrue(shownByNodes.isVisible)
        XCTAssertFalse(shownByNodes.badgeTitle.isEmpty)
        XCTAssertTrue(shownByNodes.message.contains("Mieru"))
        XCTAssertTrue(shownByNodes.message.contains("VPN/TUN"))

        let shownByType = MieruTunnelNoticePresentation.resolve(
            policy: .bypassWhenTunnelActive,
            hasActiveTunnel: true,
            nodeType: .mieru
        )
        XCTAssertEqual(shownByType, shownByNodes)

        // 无 Mieru 节点时不展示
        XCTAssertFalse(
            MieruTunnelNoticePresentation.shouldShow(
                policy: .bypassWhenTunnelActive,
                hasActiveTunnel: true,
                nodes: [vlessNode]
            )
        )
        XCTAssertFalse(
            MieruTunnelNoticePresentation.shouldShow(
                policy: .bypassWhenTunnelActive,
                hasActiveTunnel: true,
                nodes: []
            )
        )
        XCTAssertFalse(
            MieruTunnelNoticePresentation.shouldShow(
                policy: .bypassWhenTunnelActive,
                hasActiveTunnel: true,
                nodeType: .vless
            )
        )

        // 无活跃 TUN 时不展示
        XCTAssertFalse(
            MieruTunnelNoticePresentation.shouldShow(
                policy: .bypassWhenTunnelActive,
                hasActiveTunnel: false,
                nodes: [mieruNode]
            )
        )

        // 允许经本机 VPN 中转时不展示
        let hiddenInRelay = MieruTunnelNoticePresentation.resolve(
            policy: .allowRelay,
            hasActiveTunnel: true,
            nodes: [mieruNode]
        )
        XCTAssertFalse(hiddenInRelay.isVisible)
        XCTAssertTrue(hiddenInRelay.badgeTitle.isEmpty)
        XCTAssertTrue(hiddenInRelay.message.isEmpty)
    }

    // MARK: - SwiftUI 视图构造核对（无窗口）

    @MainActor
    func testSwiftUIViewsConstructForAllStates() {
        var switchedPolicy: HostVPNPolicy?
        let bypassBanner = HostVPNStatusBannerView(
            policy: .bypassWhenTunnelActive,
            hasActiveTunnel: true,
            primaryPhysicalDisplayName: "Wi-Fi",
            primaryPhysicalInterfaceName: "en0"
        ) { switchedPolicy = $0 }
        XCTAssertTrue(bypassBanner.presentation.isVisible)
        bypassBanner.onSwitchPolicy(bypassBanner.presentation.targetPolicyOnToggle)
        XCTAssertEqual(switchedPolicy, .allowRelay)

        let hiddenBanner = HostVPNStatusBannerView(
            presentation: HostVPNBannerPresentation.resolve(
                policy: .bypassWhenTunnelActive,
                hasActiveTunnel: false,
                primaryPhysicalDisplayName: "Wi-Fi",
                primaryPhysicalInterfaceName: "en0"
            )
        ) { _ in }
        XCTAssertFalse(hiddenBanner.presentation.isVisible)

        var didRetest = false
        let escapeBanner = SubscriptionAllTimeoutEscapeBannerView(
            policy: .bypassWhenTunnelActive,
            hasActiveTunnel: true,
            testedNodeCount: 3,
            succeededNodeCount: 0,
            isTesting: false
        ) { didRetest = true }
        XCTAssertTrue(escapeBanner.presentation.isVisible)
        escapeBanner.onSwitchAndRetest()
        XCTAssertTrue(didRetest)

        let badge = MieruTunnelLimitationBadgeView(
            policy: .bypassWhenTunnelActive,
            hasActiveTunnel: true,
            nodeType: .mieru
        )
        XCTAssertTrue(badge.presentation.isVisible)
        XCTAssertEqual(badge.style, .compactBadge)

        let inlineBanner = MieruTunnelLimitationBadgeView(
            policy: .bypassWhenTunnelActive,
            hasActiveTunnel: true,
            nodes: [
                SubscriptionNode(
                    name: "Mieru",
                    type: .mieru,
                    server: "mieru.example.com",
                    serverPort: 443
                )
            ]
        )
        XCTAssertTrue(inlineBanner.presentation.isVisible)
        XCTAssertEqual(inlineBanner.style, .inlineBanner)
    }
}
