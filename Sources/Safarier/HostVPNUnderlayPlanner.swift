import Foundation
import SafarierCore
import SafarierNetwork

/// Runner 与 Manager 共用的宿主机 VPN / TUN 防套娃底座规划器（纯函数可注入快照与 DNS 探活器，确保两端口径一致）。
struct HostVPNUnderlayPlan: Equatable, Sendable {
    let decision: HostNetworkUnderlayDecision
    /// 是否命中 Mieru 暂不支持自动绕过本机 TUN 的边界。
    let mieruLimitationActive: Bool
    /// 自定义出站 JSON 已显式指定 `bind_interface`，直接尊重用户配置。
    let userExplicitBindInterface: Bool

    var underlay: SingboxUnderlay? {
        decision.underlay
    }

    var isBypassingHostVPN: Bool {
        decision.isBypassingHostVPN
    }
}

enum HostVPNUnderlayPlanner {
    static func plan(
        forSingleHopProxy proxy: ProxySettings,
        policy: HostVPNPolicy,
        snapshotProvider: HostNetworkUnderlayResolver.SnapshotProvider = {
            LocalNetworkInterfaceResolver.captureCurrentSnapshot()
        },
        dnsSelector: HostNetworkUnderlayResolver.DNSSelector? = nil
    ) throws -> HostVPNUnderlayPlan {
        let decision = try HostNetworkUnderlayResolver.resolve(
            policy: policy,
            targetHosts: [proxy.host],
            snapshotProvider: snapshotProvider,
            dnsSelector: dnsSelector
        )
        return HostVPNUnderlayPlan(
            decision: decision,
            mieruLimitationActive: false,
            userExplicitBindInterface: false
        )
    }

    static func plan(
        forNode node: SubscriptionNode,
        policy: HostVPNPolicy,
        snapshotProvider: HostNetworkUnderlayResolver.SnapshotProvider = {
            LocalNetworkInterfaceResolver.captureCurrentSnapshot()
        },
        dnsSelector: HostNetworkUnderlayResolver.DNSSelector? = nil
    ) throws -> HostVPNUnderlayPlan {
        if node.type == .mieru {
            let hasActiveTunnel = (policy == .bypassWhenTunnelActive) && snapshotProvider().hasActiveTunnel
            let reason: HostNetworkUnderlayPassthroughReason
            if policy == .allowRelay {
                reason = .policyAllowsRelay
            } else if hasActiveTunnel {
                reason = .protocolUnsupported
            } else {
                reason = .noActiveTunnel
            }
            return HostVPNUnderlayPlan(
                decision: .passthrough(reason: reason),
                mieruLimitationActive: hasActiveTunnel,
                userExplicitBindInterface: false
            )
        }
        let decision = try HostNetworkUnderlayResolver.resolve(
            policy: policy,
            targetHosts: [node.server],
            snapshotProvider: snapshotProvider,
            dnsSelector: dnsSelector
        )
        return HostVPNUnderlayPlan(
            decision: decision,
            mieruLimitationActive: false,
            userExplicitBindInterface: false
        )
    }

    static func plan(
        forCustomOutboundJSON json: String,
        policy: HostVPNPolicy,
        snapshotProvider: HostNetworkUnderlayResolver.SnapshotProvider = {
            LocalNetworkInterfaceResolver.captureCurrentSnapshot()
        },
        dnsSelector: HostNetworkUnderlayResolver.DNSSelector? = nil
    ) throws -> HostVPNUnderlayPlan {
        let parsed = try CustomOutbound.parse(json)
        return try plan(
            forCustomOutbound: parsed,
            policy: policy,
            snapshotProvider: snapshotProvider,
            dnsSelector: dnsSelector
        )
    }

    static func plan(
        forChain chain: ResolvedProxyChain,
        policy: HostVPNPolicy,
        snapshotProvider: HostNetworkUnderlayResolver.SnapshotProvider = {
            LocalNetworkInterfaceResolver.captureCurrentSnapshot()
        },
        dnsSelector: HostNetworkUnderlayResolver.DNSSelector? = nil
    ) throws -> HostVPNUnderlayPlan {
        switch chain.upstream {
        case .proxy(let entryProxy):
            return try plan(
                forSingleHopProxy: entryProxy,
                policy: policy,
                snapshotProvider: snapshotProvider,
                dnsSelector: dnsSelector
            )
        case .node(let entryNode):
            return try plan(
                forNode: entryNode,
                policy: policy,
                snapshotProvider: snapshotProvider,
                dnsSelector: dnsSelector
            )
        case .custom:
            return try plan(
                forCustomOutbound: chain.entry,
                policy: policy,
                snapshotProvider: snapshotProvider,
                dnsSelector: dnsSelector
            )
        }
    }

    static func plan(
        forCustomOutbound outbound: [String: SingboxJSONValue],
        policy: HostVPNPolicy,
        snapshotProvider: HostNetworkUnderlayResolver.SnapshotProvider = {
            LocalNetworkInterfaceResolver.captureCurrentSnapshot()
        },
        dnsSelector: HostNetworkUnderlayResolver.DNSSelector? = nil
    ) throws -> HostVPNUnderlayPlan {
        if let explicit = outbound["bind_interface"], explicit != .null {
            let hasExplicitInterface: Bool
            if case .string(let rawInterface) = explicit {
                hasExplicitInterface = !rawInterface.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            } else {
                hasExplicitInterface = true
            }
            if hasExplicitInterface {
                return HostVPNUnderlayPlan(
                    decision: .passthrough(reason: .allTargetHostsExempt),
                    mieruLimitationActive: false,
                    userExplicitBindInterface: true
                )
            }
        }
        var targetHosts: [String] = []
        if case .string(let server) = outbound["server"] {
            let trimmed = server.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                targetHosts.append(trimmed)
            }
        }
        let decision = try HostNetworkUnderlayResolver.resolve(
            policy: policy,
            targetHosts: targetHosts,
            snapshotProvider: snapshotProvider,
            dnsSelector: dnsSelector
        )
        return HostVPNUnderlayPlan(
            decision: decision,
            mieruLimitationActive: false,
            userExplicitBindInterface: false
        )
    }

    static func applyMetadata(
        _ plan: HostVPNUnderlayPlan,
        policy: HostVPNPolicy,
        to outbound: inout [String: Any]
    ) {
        outbound["hostVPNPolicy"] = policy.rawValue
        outbound["hostVPNBypassed"] = plan.isBypassingHostVPN
        if let underlay = plan.underlay {
            outbound["underlayInterface"] = underlay.interfaceName
            outbound["underlayDNS"] = underlay.dnsServer
        }
        if plan.mieruLimitationActive {
            outbound["mieruUnderlayLimitation"] = true
        }
        if plan.userExplicitBindInterface {
            outbound["userExplicitBindInterface"] = true
        }
    }
}
