import Foundation
import XCTest
import SafarierCore
@testable import SafarierNetwork
@testable import Safarier

final class RunnerHostVPNUnderlayTests: XCTestCase {
    override func setUp() {
        super.setUp()
        HostNetworkUnderlayResolver.resetCache()
    }

    override func tearDown() {
        HostNetworkUnderlayResolver.resetCache()
        super.tearDown()
    }

    private func makeSnapshot(hasActiveTunnel: Bool, withPhysical: Bool = true) -> NetworkStateSnapshot {
        let services: [NetworkServiceState] = withPhysical
            ? [
                NetworkServiceState(
                    id: "svc-wifi",
                    interfaceName: "en0",
                    displayName: "Wi-Fi",
                    kind: .wifi,
                    ipv4Addresses: ["192.168.1.25"],
                    router: "192.168.1.1",
                    dnsServers: ["223.5.5.5"]
                )
            ]
            : [
                NetworkServiceState(
                    id: "svc-tun",
                    interfaceName: "utun4",
                    displayName: "Clash TUN",
                    ipv4Addresses: ["198.18.0.1"]
                )
            ]
        return NetworkStateSnapshot(
            primaryInterface: hasActiveTunnel ? "utun4" : "en0",
            primaryServiceID: hasActiveTunnel ? "svc-tun" : "svc-wifi",
            serviceOrder: services.map(\.id),
            services: services,
            hasActiveTunnel: hasActiveTunnel,
            hasActiveSystemProxy: false
        )
    }

    private var stubDNSSelector: HostNetworkUnderlayResolver.DNSSelector {
        { candidates, _ in
            LocalNetworkDNSSelection(server: candidates[0], probed: true, candidates: candidates)
        }
    }

    func testSingleHopPublicProxyBypassesActiveTunnelAndSkipsWhenNoTunnelOrExempt() throws {
        let publicProxy = ProxySettings(name: "US SOCKS", kind: .socks5, host: "proxy.example.com", port: 1080)
        let localProxy = ProxySettings(name: "Clash Local", kind: .socks5, host: "127.0.0.1", port: 7890)

        let tunnelPlan = try HostVPNUnderlayPlanner.plan(
            forSingleHopProxy: publicProxy,
            policy: .bypassWhenTunnelActive,
            snapshotProvider: { self.makeSnapshot(hasActiveTunnel: true) },
            dnsSelector: stubDNSSelector
        )
        XCTAssertTrue(tunnelPlan.isBypassingHostVPN)
        XCTAssertEqual(tunnelPlan.underlay?.interfaceName, "en0")
        XCTAssertEqual(tunnelPlan.underlay?.dnsServer, "223.5.5.5")

        var outbound: [String: Any] = ["kind": "proxy"]
        HostVPNUnderlayPlanner.applyMetadata(tunnelPlan, policy: .bypassWhenTunnelActive, to: &outbound)
        XCTAssertEqual(outbound["hostVPNBypassed"] as? Bool, true)
        XCTAssertEqual(outbound["underlayInterface"] as? String, "en0")
        XCTAssertEqual(outbound["underlayDNS"] as? String, "223.5.5.5")

        // 无活跃 TUN 时不托管 sing-box
        let noTunnelPlan = try HostVPNUnderlayPlanner.plan(
            forSingleHopProxy: publicProxy,
            policy: .bypassWhenTunnelActive,
            snapshotProvider: { self.makeSnapshot(hasActiveTunnel: false) },
            dnsSelector: stubDNSSelector
        )
        XCTAssertFalse(noTunnelPlan.isBypassingHostVPN)
        XCTAssertEqual(noTunnelPlan.decision, .passthrough(reason: .noActiveTunnel))

        // 回环代理即使开着 TUN 也豁免
        let exemptPlan = try HostVPNUnderlayPlanner.plan(
            forSingleHopProxy: localProxy,
            policy: .bypassWhenTunnelActive,
            snapshotProvider: { self.makeSnapshot(hasActiveTunnel: true, withPhysical: false) },
            dnsSelector: stubDNSSelector
        )
        XCTAssertFalse(exemptPlan.isBypassingHostVPN)
        XCTAssertEqual(exemptPlan.decision, .passthrough(reason: .allTargetHostsExempt))
    }

    func testActiveTunnelWithoutPhysicalInterfaceFailsClosedForPublicTargets() {
        let publicProxy = ProxySettings(name: "US SOCKS", kind: .socks5, host: "proxy.example.com", port: 1080)
        XCTAssertThrowsError(
            try HostVPNUnderlayPlanner.plan(
                forSingleHopProxy: publicProxy,
                policy: .bypassWhenTunnelActive,
                snapshotProvider: { self.makeSnapshot(hasActiveTunnel: true, withPhysical: false) },
                dnsSelector: stubDNSSelector
            )
        ) { error in
            XCTAssertEqual(error as? LocalNetworkDirectError, .noPhysicalInterface)
        }
    }

    func testCustomOutboundWithExplicitBindInterfaceIsPreservedWithoutPhysicalFallback() throws {
        let explicitJSON = """
        {
          "type": "socks",
          "server": "proxy.example.com",
          "server_port": 1080,
          "bind_interface": "en7"
        }
        """
        let plan = try HostVPNUnderlayPlanner.plan(
            forCustomOutboundJSON: explicitJSON,
            policy: .bypassWhenTunnelActive,
            snapshotProvider: { self.makeSnapshot(hasActiveTunnel: true, withPhysical: false) },
            dnsSelector: stubDNSSelector
        )
        XCTAssertTrue(plan.userExplicitBindInterface)
        XCTAssertNil(plan.underlay)
    }

    func testMieruNodeReportsLimitationUnderActiveTunnelInsteadOfFailing() throws {
        let mieruNode = SubscriptionNode(
            name: "Mieru JP",
            type: .mieru,
            server: "mieru.example.com",
            serverPort: 443,
            username: "u",
            password: "p"
        )
        let plan = try HostVPNUnderlayPlanner.plan(
            forNode: mieruNode,
            policy: .bypassWhenTunnelActive,
            snapshotProvider: { self.makeSnapshot(hasActiveTunnel: true, withPhysical: false) },
            dnsSelector: stubDNSSelector
        )
        XCTAssertEqual(plan.decision, .passthrough(reason: .protocolUnsupported))
        XCTAssertNil(plan.underlay)
        XCTAssertTrue(plan.mieruLimitationActive)

        var outbound: [String: Any] = ["kind": "subscriptionNode"]
        HostVPNUnderlayPlanner.applyMetadata(plan, policy: .bypassWhenTunnelActive, to: &outbound)
        XCTAssertEqual(outbound["mieruUnderlayLimitation"] as? Bool, true)
        XCTAssertEqual(outbound["hostVPNBypassed"] as? Bool, false)
    }

    func testProxyChainUsesUpstreamEntryHostForUnderlayDecision() throws {
        let localEntry = ProxySettings(name: "Local Entry", kind: .socks5, host: "127.0.0.1", port: 7890)
        let publicExit = ProxySettings(name: "Public Exit", kind: .socks5, host: "exit.example.com", port: 1080)
        let localEntryChain = ResolvedProxyChain(
            upstream: .proxy(localEntry),
            entry: ["type": .string("socks"), "server": .string("127.0.0.1"), "server_port": .number(7890)],
            exit: ["type": .string("socks"), "server": .string("exit.example.com"), "server_port": .number(1080)],
            entryName: localEntry.name,
            exitName: publicExit.name
        )
        let localPlan = try HostVPNUnderlayPlanner.plan(
            forChain: localEntryChain,
            policy: .bypassWhenTunnelActive,
            snapshotProvider: { self.makeSnapshot(hasActiveTunnel: true) },
            dnsSelector: stubDNSSelector
        )
        XCTAssertEqual(localPlan.decision, .passthrough(reason: .allTargetHostsExempt))

        let publicEntry = ProxySettings(name: "Public Entry", kind: .socks5, host: "entry.example.com", port: 1080)
        let publicEntryChain = ResolvedProxyChain(
            upstream: .proxy(publicEntry),
            entry: ["type": .string("socks"), "server": .string("entry.example.com"), "server_port": .number(1080)],
            exit: ["type": .string("socks"), "server": .string("exit.example.com"), "server_port": .number(1080)],
            entryName: publicEntry.name,
            exitName: publicExit.name
        )
        let publicPlan = try HostVPNUnderlayPlanner.plan(
            forChain: publicEntryChain,
            policy: .bypassWhenTunnelActive,
            snapshotProvider: { self.makeSnapshot(hasActiveTunnel: true) },
            dnsSelector: stubDNSSelector
        )
        XCTAssertEqual(publicPlan.underlay?.interfaceName, "en0")
    }
}
