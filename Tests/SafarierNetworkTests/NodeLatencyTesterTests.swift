import Foundation
import os
import XCTest
import SafarierCore
@testable import SafarierNetwork

final class NodeLatencyTesterTests: XCTestCase {
    private func makeSnapshot(
        hasActiveTunnel: Bool,
        services: [NetworkServiceState] = []
    ) -> NetworkStateSnapshot {
        NetworkStateSnapshot(
            primaryInterface: hasActiveTunnel ? "utun4" : services.first?.interfaceName,
            primaryServiceID: hasActiveTunnel ? "svc-tun" : services.first?.id,
            serviceOrder: services.map(\.id),
            services: services,
            hasActiveTunnel: hasActiveTunnel,
            hasActiveSystemProxy: false
        )
    }

    func testNodeTestConfigurationInjectsUnderlayForPublicNodesAndExemptsPrivateAndLoopback() throws {
        let publicDomain = SubscriptionNode(
            name: "Public Domain",
            type: .vless,
            server: "edge.example.com",
            serverPort: 443,
            uuid: "11111111-2222-3333-4444-555555555555",
            tls: true,
            serverName: "edge.example.com"
        )
        let publicDomainIPv4 = SubscriptionNode(
            name: "Public Domain IPv4",
            type: .trojan,
            server: "v4.example.com",
            serverPort: 443,
            password: "secret",
            tls: true,
            serverName: "v4.example.com",
            parameters: ["ip-version": "ipv4"]
        )
        let publicIP = SubscriptionNode(
            name: "Public IP",
            type: .hysteria2,
            server: "1.1.1.1",
            serverPort: 443,
            password: "secret",
            tls: true,
            serverName: "hy2.example.com"
        )
        let loopbackNode = SubscriptionNode(
            name: "Loopback",
            type: .http,
            server: "127.0.0.1",
            serverPort: 8080
        )
        let privateNode = SubscriptionNode(
            name: "LAN Proxy",
            type: .socks,
            server: "192.168.1.20",
            serverPort: 1080
        )
        let localDomainNode = SubscriptionNode(
            name: "Local Domain",
            type: .http,
            server: "gateway.local",
            serverPort: 8080
        )

        let nodes = [publicDomain, publicDomainIPv4, publicIP, loopbackNode, privateNode, localDomainNode]
        let underlay = SingboxUnderlay(interfaceName: "en0", dnsServer: "223.5.5.5", displayName: "Wi-Fi", serviceID: "svc-wifi")

        let config = try ProxyConnectionTester.nodeTestConfiguration(
            nodes: nodes,
            inboundPort: 23456,
            password: "batch-password",
            underlay: underlay
        )

        let byTag = Dictionary(uniqueKeysWithValues: config.outbounds.compactMap { outbound -> (String, [String: SingboxJSONValue])? in
            guard case .string(let tag) = outbound["tag"] else { return nil }
            return (tag, outbound)
        })

        // 公网域名节点：同时注入 bind_interface 与 domain_resolver: "underlay-dns"
        let publicDomainOutbound = try XCTUnwrap(byTag[publicDomain.id.uuidString])
        XCTAssertEqual(publicDomainOutbound["bind_interface"], .string("en0"))
        XCTAssertEqual(publicDomainOutbound["domain_resolver"], .string(SingboxConfigBuilder.underlayDNSTag))

        // 公网域名 + ip-version 节点：保留既有 ipv4_only 策略并将 server 替换为 underlay-dns
        let publicDomainIPv4Outbound = try XCTUnwrap(byTag[publicDomainIPv4.id.uuidString])
        XCTAssertEqual(publicDomainIPv4Outbound["bind_interface"], .string("en0"))
        XCTAssertEqual(
            publicDomainIPv4Outbound["domain_resolver"],
            .object([
                "server": .string(SingboxConfigBuilder.underlayDNSTag),
                "strategy": .string("ipv4_only"),
            ])
        )

        // 公网字面量 IP 节点：仅注入 bind_interface，不注入 domain_resolver
        let publicIPOutbound = try XCTUnwrap(byTag[publicIP.id.uuidString])
        XCTAssertEqual(publicIPOutbound["bind_interface"], .string("en0"))
        XCTAssertNil(publicIPOutbound["domain_resolver"])

        // 回环、RFC 1918 私网、*.local 节点：自动豁免不注入 bind_interface 与 domain_resolver
        for exempt in [loopbackNode, privateNode, localDomainNode] {
            let outbound = try XCTUnwrap(byTag[exempt.id.uuidString])
            XCTAssertNil(outbound["bind_interface"], "豁免节点 \(exempt.server) 不应注入 bind_interface")
            XCTAssertNil(outbound["domain_resolver"], "豁免节点 \(exempt.server) 不应注入 domain_resolver")
        }

        // 共享 dns.servers 恰好只包含 1 份对象式 UDP underlay-dns，不包含未使用的 node-dns
        guard case .array(let servers) = config.dns?["servers"] else {
            return XCTFail("预期共享 dns.servers 为数组")
        }
        XCTAssertEqual(servers.count, 1)
        XCTAssertEqual(servers.first, .object(SingboxConfigBuilder.makeUnderlayDNSServer(underlay)))

        // 未传 underlay 时保持原有行为：不注入 bind_interface，仅保留既有 node-dns
        let plainConfig = try ProxyConnectionTester.nodeTestConfiguration(
            nodes: nodes,
            inboundPort: 23456,
            password: "batch-password"
        )
        XCTAssertTrue(plainConfig.outbounds.allSatisfy { $0["bind_interface"] == nil })
        guard case .array(let plainServers) = plainConfig.dns?["servers"] else {
            return XCTFail("存在 ip-version 节点时预期生成 node-dns")
        }
        XCTAssertEqual(plainServers, [.object(["type": .string("local"), "tag": .string("node-dns")])])

        // 如本机存在 sing-box，使用真实 sing-box check 验证带 underlay 的批量配置完全合法
        if let executable = SingboxProcessManager.locateExecutable() {
            let tempFile = FileManager.default.temporaryDirectory
                .appendingPathComponent("safarier-node-underlay-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: tempFile) }
            try config.encoded().write(to: tempFile)

            let process = Process()
            process.executableURL = executable
            process.arguments = ["check", "-c", tempFile.path]
            let stderrPipe = Pipe()
            process.standardOutput = FileHandle.nullDevice
            process.standardError = stderrPipe
            try process.run()
            process.waitUntilExit()
            let stderrText = String(decoding: stderrPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            XCTAssertEqual(process.terminationStatus, 0, "sing-box check 应通过，实际 stderr：\(stderrText)")
        }
    }

    func testNodeTestConfigurationKeepsNodeDNSOnlyWhenExemptNodeStillReferencesIt() throws {
        let publicNode = SubscriptionNode(
            name: "Public",
            type: .http,
            server: "proxy.example.com",
            serverPort: 8080
        )
        let exemptWithIPVersion = SubscriptionNode(
            name: "Localhost IPv6",
            type: .http,
            server: "localhost",
            serverPort: 8080,
            parameters: ["ip-version": "ipv6"]
        )
        let underlay = SingboxUnderlay(interfaceName: "en0", dnsServer: "223.5.5.5")

        let config = try ProxyConnectionTester.nodeTestConfiguration(
            nodes: [publicNode, exemptWithIPVersion],
            inboundPort: 23457,
            password: "batch-password",
            underlay: underlay
        )

        guard case .array(let servers) = config.dns?["servers"] else {
            return XCTFail("预期共享 dns.servers 为数组")
        }
        XCTAssertEqual(servers.count, 2)
        XCTAssertTrue(servers.contains(.object(SingboxConfigBuilder.makeUnderlayDNSServer(underlay))))
        XCTAssertTrue(servers.contains(.object(["type": .string("local"), "tag": .string("node-dns")])))
    }

    func testCheckNodesFailsClosedWhenTunnelActiveAndNoPhysicalInterface() async {
        let node = SubscriptionNode(
            name: "Public Node",
            type: .http,
            server: "node.example.com",
            serverPort: 8080
        )
        let tunOnlySnapshot = makeSnapshot(
            hasActiveTunnel: true,
            services: [
                NetworkServiceState(
                    id: "svc-tun",
                    interfaceName: "utun4",
                    displayName: "Clash TUN",
                    ipv4Addresses: ["198.18.0.1"]
                )
            ]
        )
        let updatedCount = OSAllocatedUnfairLock(initialState: 0)
        let missingExecutable = URL(fileURLWithPath: "/nonexistent/safarier-sing-box-\(UUID().uuidString)")

        do {
            try await ProxyConnectionTester.check(
                nodes: [node],
                executableURL: missingExecutable,
                target: URL(string: "https://localhost:443/trace")!,
                certificate: nil,
                timeout: 2,
                hostVPNPolicy: .bypassWhenTunnelActive,
                underlayDecisionProvider: { policy, targetHosts in
                    try HostNetworkUnderlayResolver.resolve(
                        policy: policy,
                        snapshot: tunOnlySnapshot,
                        targetHosts: targetHosts,
                        useCache: false
                    )
                },
                update: { _, _ in
                    updatedCount.withLock { $0 += 1 }
                }
            )
            XCTFail("活跃 TUN 且无在线物理网卡时必须 Fail-Closed 抛错")
        } catch let error as LocalNetworkDirectError {
            XCTAssertEqual(error, .noPhysicalInterface)
        } catch {
            XCTFail("预期 LocalNetworkDirectError.noPhysicalInterface，实际：\(error)")
        }

        XCTAssertEqual(updatedCount.withLock { $0 }, 0)
    }

    func testCheckNodesWithAllowRelaySkipsUnderlayBypass() async {
        let node = SubscriptionNode(
            name: "Public Node",
            type: .http,
            server: "node.example.com",
            serverPort: 8080
        )
        let tunOnlySnapshot = makeSnapshot(
            hasActiveTunnel: true,
            services: [
                NetworkServiceState(
                    id: "svc-tun",
                    interfaceName: "utun4",
                    displayName: "Clash TUN",
                    ipv4Addresses: ["198.18.0.1"]
                )
            ]
        )
        let observedDecision = OSAllocatedUnfairLock<HostNetworkUnderlayDecision?>(initialState: nil)
        let missingExecutable = URL(fileURLWithPath: "/nonexistent/safarier-sing-box-\(UUID().uuidString)")

        do {
            try await ProxyConnectionTester.check(
                nodes: [node],
                executableURL: missingExecutable,
                target: URL(string: "https://localhost:443/trace")!,
                certificate: nil,
                timeout: 2,
                hostVPNPolicy: .allowRelay,
                underlayDecisionProvider: { policy, targetHosts in
                    let decision = try HostNetworkUnderlayResolver.resolve(
                        policy: policy,
                        snapshot: tunOnlySnapshot,
                        targetHosts: targetHosts,
                        useCache: false
                    )
                    observedDecision.withLock { $0 = decision }
                    return decision
                },
                update: { _, _ in }
            )
            XCTFail("缺失 sing-box 可执行文件时应报错，不应成功")
        } catch let error as SingboxProcessError {
            XCTAssertEqual(error, .executableNotFound(missingExecutable))
        } catch {
            XCTFail("allowRelay 应跳过物理网卡绑定并继续进入 sing-box 启动，实际错误：\(error)")
        }

        let decision = observedDecision.withLock { $0 }
        XCTAssertEqual(decision, .passthrough(reason: .policyAllowsRelay))
        XCTAssertNil(decision?.underlay)
    }
}
