import Foundation
import os
import XCTest
import SafarierCore
@testable import SafarierNetwork

final class HostNetworkUnderlayTests: XCTestCase {
    override func setUp() {
        super.setUp()
        HostNetworkUnderlayResolver.resetCache()
    }

    override func tearDown() {
        HostNetworkUnderlayResolver.resetCache()
        super.tearDown()
    }

    private func makeSnapshot(
        hasActiveTunnel: Bool,
        hasActiveSystemProxy: Bool = false,
        services: [NetworkServiceState] = [
            NetworkServiceState(
                id: "svc-wifi",
                interfaceName: "en0",
                displayName: "Wi-Fi",
                kind: .wifi,
                ipv4Addresses: ["192.168.1.25"],
                router: "192.168.1.1",
                dnsServers: ["223.5.5.5"]
            )
        ],
        serviceOrder: [String] = ["svc-wifi"],
        primaryInterface: String? = "en0",
        primaryServiceID: String? = "svc-wifi"
    ) -> NetworkStateSnapshot {
        NetworkStateSnapshot(
            primaryInterface: primaryInterface,
            primaryServiceID: primaryServiceID,
            serviceOrder: serviceOrder,
            services: services,
            hasActiveTunnel: hasActiveTunnel,
            hasActiveSystemProxy: hasActiveSystemProxy
        )
    }

    func testNoActiveTunnelSkipsProbeAndReturnsPassthrough() throws {
        let probeCalled = OSAllocatedUnfairLock(initialState: false)
        let snapshot = makeSnapshot(hasActiveTunnel: false, hasActiveSystemProxy: true)

        let decision = try HostNetworkUnderlayResolver.resolve(
            policy: .bypassWhenTunnelActive,
            snapshot: snapshot,
            targetHosts: ["proxy.example.com"],
            dnsSelector: { _, _ in
                probeCalled.withLock { $0 = true }
                return LocalNetworkDNSSelection(server: "223.5.5.5", probed: true, candidates: ["223.5.5.5"])
            }
        )

        XCTAssertEqual(decision, .passthrough(reason: .noActiveTunnel))
        XCTAssertFalse(decision.isBypassingHostVPN)
        XCTAssertFalse(probeCalled.withLock { $0 })
    }

    func testAllowRelaySkipsSnapshotAndProbe() throws {
        let snapshotCalled = OSAllocatedUnfairLock(initialState: false)
        let decision = try HostNetworkUnderlayResolver.resolve(
            policy: .allowRelay,
            targetHosts: ["proxy.example.com"],
            snapshotProvider: {
                snapshotCalled.withLock { $0 = true }
                return self.makeSnapshot(hasActiveTunnel: true)
            }
        )

        XCTAssertEqual(decision, .passthrough(reason: .policyAllowsRelay))
        XCTAssertFalse(snapshotCalled.withLock { $0 })
    }

    func testActiveTunnelWithNoPhysicalInterfaceFailsClosed() {
        let snapshot = makeSnapshot(
            hasActiveTunnel: true,
            services: [
                NetworkServiceState(
                    id: "svc-tun",
                    interfaceName: "utun4",
                    displayName: "Clash TUN",
                    ipv4Addresses: ["198.18.0.1"]
                )
            ],
            serviceOrder: ["svc-tun"],
            primaryInterface: "utun4",
            primaryServiceID: "svc-tun"
        )

        XCTAssertThrowsError(
            try HostNetworkUnderlayResolver.resolve(
                policy: .bypassWhenTunnelActive,
                snapshot: snapshot,
                targetHosts: ["node.example.com"]
            )
        ) { error in
            XCTAssertEqual(error as? LocalNetworkDirectError, .noPhysicalInterface)
        }
    }

    func testActiveTunnelExemptsLoopbackAndPrivateTargetsEvenWithoutPhysicalInterface() throws {
        let tunOnlySnapshot = makeSnapshot(
            hasActiveTunnel: true,
            services: [
                NetworkServiceState(
                    id: "svc-tun",
                    interfaceName: "utun4",
                    displayName: "Clash TUN",
                    ipv4Addresses: ["198.18.0.1"]
                )
            ],
            serviceOrder: ["svc-tun"],
            primaryInterface: "utun4",
            primaryServiceID: "svc-tun"
        )

        let decision = try HostNetworkUnderlayResolver.resolve(
            policy: .bypassWhenTunnelActive,
            snapshot: tunOnlySnapshot,
            targetHosts: ["127.0.0.1", "192.168.1.10", "localhost", "proxy.local"]
        )
        XCTAssertEqual(decision, .passthrough(reason: .allTargetHostsExempt))
    }

    func testShouldExemptHostCoversLoopbackRFC1918CGNATULALinkLocalAndLocalDomains() {
        let exemptHosts = [
            "127.0.0.1",
            "127.255.255.254",
            "0.0.0.0",
            "::1",
            "[::1]",
            "::",
            "localhost",
            "LOCALHOST.",
            "sub.localhost",
            "printer.local",
            "10.0.0.1",
            "172.16.0.1",
            "172.31.255.254",
            "192.168.0.1",
            "100.64.0.1",
            "100.127.255.254",
            "169.254.1.1",
            "fe80::1",
            "fe80::1%en0",
            "fc00::1",
            "fd12:3456::1",
            "::ffff:127.0.0.1",
            "::ffff:192.168.1.2",
        ]
        for host in exemptHosts {
            XCTAssertTrue(HostNetworkUnderlayResolver.shouldExemptHost(host), "应豁免 \(host)")
        }

        let publicHosts = [
            "1.1.1.1",
            "8.8.8.8",
            "172.32.0.1",
            "100.128.0.1",
            "198.18.0.1",
            "2606:4700:4700::1111",
            "proxy.example.com",
            "local.example.com",
            "localhost.example.com",
        ]
        for host in publicHosts {
            XCTAssertFalse(HostNetworkUnderlayResolver.shouldExemptHost(host), "不应豁免 \(host)")
        }
    }

    func testIsLiteralIPAddressDetection() {
        XCTAssertTrue(HostNetworkUnderlayResolver.isLiteralIPAddress("1.1.1.1"))
        XCTAssertTrue(HostNetworkUnderlayResolver.isLiteralIPAddress("2606:4700::1111"))
        XCTAssertTrue(HostNetworkUnderlayResolver.isLiteralIPAddress("[::1]"))
        XCTAssertFalse(HostNetworkUnderlayResolver.isLiteralIPAddress("node.example.com"))
        XCTAssertFalse(HostNetworkUnderlayResolver.isLiteralIPAddress("localhost"))
    }

    func testActiveTunnelSelectsHighestPriorityPhysicalInterfaceAndCachesFor15Seconds() throws {
        let probeCount = OSAllocatedUnfairLock(initialState: 0)
        var currentTime = Date(timeIntervalSince1970: 1_000)

        let wifi = NetworkServiceState(
            id: "svc-wifi",
            interfaceName: "en0",
            displayName: "Wi-Fi",
            kind: .wifi,
            ipv4Addresses: ["192.168.1.25"],
            router: "192.168.1.1",
            dnsServers: ["223.5.5.5"]
        )
        let ethernet = NetworkServiceState(
            id: "svc-eth",
            interfaceName: "en7",
            displayName: "USB 10/100/1000 LAN",
            kind: .ethernet,
            ipv4Addresses: ["10.0.0.15"],
            router: "10.0.0.1",
            dnsServers: ["1.1.1.1"]
        )
        let snapshot1 = makeSnapshot(
            hasActiveTunnel: true,
            services: [wifi, ethernet],
            serviceOrder: ["svc-eth", "svc-wifi"],
            primaryInterface: "utun4",
            primaryServiceID: "svc-tun"
        )

        let selector: HostNetworkUnderlayResolver.DNSSelector = { candidates, _ in
            probeCount.withLock { $0 += 1 }
            return LocalNetworkDNSSelection(server: candidates[0], probed: true, candidates: candidates)
        }

        // 首次解析应选中服务顺序更靠前的以太网 en7 并探活 1 次
        let first = try HostNetworkUnderlayResolver.resolve(
            policy: .bypassWhenTunnelActive,
            snapshot: snapshot1,
            targetHosts: ["node.example.com"],
            dnsSelector: selector,
            now: { currentTime }
        )
        XCTAssertEqual(
            first,
            .bindPhysical(SingboxUnderlay(interfaceName: "en7", dnsServer: "1.1.1.1", displayName: "USB 10/100/1000 LAN", serviceID: "svc-eth"))
        )
        XCTAssertEqual(probeCount.withLock { $0 }, 1)

        // 10 秒内同指纹命中缓存，不重复探活
        currentTime = currentTime.addingTimeInterval(10)
        let second = try HostNetworkUnderlayResolver.resolve(
            policy: .bypassWhenTunnelActive,
            snapshot: snapshot1,
            targetHosts: ["node2.example.com"],
            dnsSelector: selector,
            now: { currentTime }
        )
        XCTAssertEqual(second, first)
        XCTAssertEqual(probeCount.withLock { $0 }, 1)

        // 超过 15 秒 TTL 后自动失效重探
        currentTime = currentTime.addingTimeInterval(6)
        _ = try HostNetworkUnderlayResolver.resolve(
            policy: .bypassWhenTunnelActive,
            snapshot: snapshot1,
            targetHosts: ["node2.example.com"],
            dnsSelector: selector,
            now: { currentTime }
        )
        XCTAssertEqual(probeCount.withLock { $0 }, 2)

        // 网卡指纹变化（拔掉以太网仅剩 Wi-Fi）在 TTL 内也会立即失效重探
        currentTime = currentTime.addingTimeInterval(1)
        let snapshot2 = makeSnapshot(
            hasActiveTunnel: true,
            services: [wifi],
            serviceOrder: ["svc-wifi"],
            primaryInterface: "utun4",
            primaryServiceID: "svc-tun"
        )
        let third = try HostNetworkUnderlayResolver.resolve(
            policy: .bypassWhenTunnelActive,
            snapshot: snapshot2,
            targetHosts: ["node2.example.com"],
            dnsSelector: selector,
            now: { currentTime }
        )
        XCTAssertEqual(
            third,
            .bindPhysical(SingboxUnderlay(interfaceName: "en0", dnsServer: "223.5.5.5", displayName: "Wi-Fi", serviceID: "svc-wifi"))
        )
        XCTAssertEqual(probeCount.withLock { $0 }, 3)
    }

    func testResolvePhysicalARecordsReturnsRawAddressesFromWorkingDNS() {
        let snapshot = makeSnapshot(hasActiveTunnel: true)
        let queriedServers = OSAllocatedUnfairLock(initialState: [String]())

        let result = HostNetworkUnderlayResolver.resolvePhysicalARecords(
            for: "Example.COM.",
            snapshot: snapshot,
            dnsSelector: { candidates, _ in
                LocalNetworkDNSSelection(server: candidates[0], probed: true, candidates: candidates)
            },
            dnsLookup: { host, dnsServer, interfaceName, _ in
                XCTAssertEqual(host, "example.com")
                XCTAssertEqual(interfaceName, "en0")
                queriedServers.withLock { $0.append(dnsServer) }
                return dnsServer == "1.1.1.1" ? ["93.184.216.34"] : []
            }
        )

        XCTAssertEqual(result?.interfaceName, "en0")
        XCTAssertEqual(result?.dnsServer, "1.1.1.1")
        XCTAssertEqual(result?.addresses, ["93.184.216.34"])
        XCTAssertTrue(queriedServers.withLock { $0.contains("223.5.5.5") && $0.contains("1.1.1.1") })
    }

    func testChainedExitNodeDNSRewritesToUnderlayDNSWhenBypassingHostVPN() throws {
        let exitNode = SubscriptionNode(
            name: "Exit-IPv4",
            type: .vless,
            server: "exit.example.com",
            serverPort: 443,
            uuid: "11111111-1111-1111-1111-111111111111",
            parameters: ["ip-version": "ipv4"]
        )
        let entryOutbound: [String: SingboxJSONValue] = [
            "type": .string("socks"),
            "server": .string("entry.example.com"),
            "server_port": .number(1080),
            "version": .string("5"),
        ]
        let underlay = SingboxUnderlay(interfaceName: "en0", dnsServer: "223.5.5.5")
        let config = try SingboxConfigBuilder.makeConfiguration(
            inboundPort: 10808,
            outbound: SingboxConfigBuilder.makeOutbound(exitNode),
            upstream: entryOutbound,
            underlay: underlay
        )

        XCTAssertEqual(config.outbounds.count, 2)
        let entry = config.outbounds[0]
        let exit = config.outbounds[1]
        XCTAssertEqual(entry["bind_interface"], SingboxJSONValue.string("en0"))
        XCTAssertNil(exit["bind_interface"], "带 detour 的出口跳不得注入 bind_interface")
        XCTAssertEqual(exit["detour"], SingboxJSONValue.string("upstream"))
        XCTAssertEqual(
            exit["domain_resolver"],
            SingboxJSONValue.object([
                "server": .string(SingboxConfigBuilder.underlayDNSTag),
                "strategy": .string("ipv4_only"),
            ]),
            "链式出口跳带 ip-version 时应改走物理直连 DNS，避免在宿主机 Fake-IP 下向远端发送 198.18.x.x"
        )

        guard case .array(let servers)? = config.dns?["servers"] else {
            return XCTFail("启用物理网卡底座时应生成 DNS 配置")
        }
        let tags = servers.compactMap { server -> String? in
            guard case .object(let obj) = server, case .string(let tag) = obj["tag"] else { return nil }
            return tag
        }
        XCTAssertEqual(tags, [SingboxConfigBuilder.underlayDNSTag], "不应再保留走宿主机 local DNS 的 node-dns")
    }
}
