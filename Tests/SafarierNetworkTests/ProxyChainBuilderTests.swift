import XCTest
import SafarierCore
@testable import SafarierNetwork

final class ProxyChainBuilderTests: XCTestCase {
    func testAllUpstreamSourcesUseManagedRoutingAndFreshReferences() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root)
        let credentials = InMemoryCredentialStore()
        let entry = ProxySettings(name: "Entry", kind: .socks5, host: "192.0.2.1", port: 1080, username: "entry-user")
        try workspace.proxies.insert(entry)
        try credentials.setPassword("entry-secret", forKey: entry.credentialKey)
        var exit = ProxySettings(name: "Exit", kind: .httpConnect, host: "exit.example.com", port: 8080, username: "exit-user", upstream: .proxy(entry.id))
        try credentials.setPassword("exit-secret", forKey: exit.credentialKey)
        var chain = try XCTUnwrap(ProxyChainBuilder.resolve(exit, in: workspace, credentials: credentials))
        let config = try chain.configuration(inboundPort: 23456)
        XCTAssertEqual(config.outbounds.count, 2)
        XCTAssertEqual(config.outbounds[0]["tag"], .string("upstream"))
        XCTAssertEqual(config.outbounds[0]["password"], .string("entry-secret"))
        XCTAssertEqual(config.outbounds[1]["detour"], .string("upstream"))
        XCTAssertEqual(config.outbounds[1]["password"], .string("exit-secret"))
        XCTAssertEqual(config.route["final"], config.outbounds[1]["tag"])
        XCTAssertFalse(config.outbounds.contains { $0["type"] == .string("direct") })
        XCTAssertEqual(config.inbounds[0]["listen"], .string("127.0.0.1"))

        var node = SubscriptionNode(name: "Node", type: .vless, server: "192.0.2.3", serverPort: 443, uuid: "00000000-0000-0000-0000-000000000001")
        var subscription = Subscription(name: "Subscription", url: URL(string: "https://example.com/sub")!, nodes: [node])
        try workspace.subscriptions.insert(subscription)
        exit.upstream = .node(subscriptionID: subscription.id, name: node.name)
        chain = try XCTUnwrap(ProxyChainBuilder.resolve(exit, in: workspace, credentials: credentials))
        XCTAssertEqual(chain.entry["type"], .string("vless"))
        // 刷新后节点 ID 改变，但仍按名字解析最新服务器。
        node = SubscriptionNode(name: "Node", type: .socks, server: "192.0.2.4", serverPort: 1081)
        subscription.nodes = [node]
        try workspace.subscriptions.update(subscription)
        chain = try XCTUnwrap(ProxyChainBuilder.resolve(exit, in: workspace, credentials: credentials))
        XCTAssertEqual(chain.entry["server"], .string("192.0.2.4"))
        subscription.nodes = []
        try workspace.subscriptions.update(subscription)
        XCTAssertThrowsError(try ProxyChainBuilder.resolve(exit, in: workspace, credentials: credentials)) { XCTAssertEqual($0 as? ProxyChainError, .missingNode) }

        exit.upstream = .custom(#"{"type":"socks","tag":"user-tag","server":"192.0.2.5","server_port":1080}"#)
        chain = try XCTUnwrap(ProxyChainBuilder.resolve(exit, in: workspace, credentials: credentials))
        XCTAssertEqual(try chain.configuration(inboundPort: 23456).outbounds[0]["tag"], .string("upstream"))
        exit.upstream = .custom(#"{"type":"socks","server":"192.0.2.5","server_port":1080,"detour":"direct"}"#)
        XCTAssertThrowsError(try ProxyChainBuilder.resolve(exit, in: workspace, credentials: credentials))
    }

    func testMissingCredentialsAndDeletedUpstreamCannotBecomeSingleHop() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root)
        let credentials = InMemoryCredentialStore()
        let entry = ProxySettings(name: "Entry", kind: .socks5, host: "192.0.2.1", port: 1080, username: "user")
        try workspace.proxies.insert(entry)
        let exit = ProxySettings(name: "Exit", kind: .httpConnect, host: "192.0.2.2", port: 8080, upstream: .proxy(entry.id))
        XCTAssertThrowsError(try ProxyChainBuilder.resolve(exit, in: workspace, credentials: credentials)) {
            guard case ProxyConnectionError.missingPassword = $0 else { return XCTFail("Expected missing credentials") }
        }
        try workspace.proxies.delete(id: entry.id)
        XCTAssertThrowsError(try ProxyChainBuilder.resolve(exit, in: workspace, credentials: credentials)) { XCTAssertEqual($0 as? ProxyChainError, .missingProxy) }
    }

    func testBracketedIPv6UsesIPAddressInsteadOfDomainResolution() throws {
        let proxy = ProxySettings(name: "IPv6", kind: .socks5, host: "[2001:db8::1]", port: 1080)
        XCTAssertEqual(try ProxyChainBuilder.outbound(proxy, credentials: InMemoryCredentialStore())["server"], .string("2001:db8::1"))
    }

    func testResolveReadsBothHopCredentialsInSingleBatch() throws {
        final class BatchSpyCredentials: CredentialStore, @unchecked Sendable {
            private let inner = InMemoryCredentialStore()
            private let lock = NSLock()
            private(set) var singleReads = 0
            private(set) var batchReads = 0
            private(set) var lastBatchKeys: [String] = []

            func password(forKey key: String) throws -> String? {
                lock.lock(); singleReads += 1; lock.unlock()
                return try inner.password(forKey: key)
            }

            func passwords(forKeys keys: [String]) throws -> [String: String] {
                lock.lock()
                batchReads += 1
                lastBatchKeys = keys
                lock.unlock()
                var result: [String: String] = [:]
                for key in keys {
                    if let value = try inner.password(forKey: key) {
                        result[key] = value
                    }
                }
                return result
            }

            func setPassword(_ password: String, forKey key: String) throws {
                try inner.setPassword(password, forKey: key)
            }

            func removePassword(forKey key: String) throws {
                try inner.removePassword(forKey: key)
            }
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root)
        let spy = BatchSpyCredentials()
        let entry = ProxySettings(name: "Entry", kind: .socks5, host: "192.0.2.1", port: 1080, username: "entry-user")
        try workspace.proxies.insert(entry)
        try spy.setPassword("entry-secret", forKey: entry.credentialKey)
        let exit = ProxySettings(name: "Exit", kind: .httpConnect, host: "192.0.2.2", port: 8080, username: "exit-user", upstream: .proxy(entry.id))
        try spy.setPassword("exit-secret", forKey: exit.credentialKey)

        let chain = try XCTUnwrap(ProxyChainBuilder.resolve(exit, in: workspace, credentials: spy))
        XCTAssertEqual(chain.entry["password"], .string("entry-secret"))
        XCTAssertEqual(chain.exit["password"], .string("exit-secret"))
        XCTAssertEqual(spy.batchReads, 1)
        XCTAssertEqual(spy.singleReads, 0)
        XCTAssertEqual(spy.lastBatchKeys, [entry.credentialKey, exit.credentialKey])
    }

    func testChainConfigurationInjectsUnderlayOnlyOnUpstreamNotDetouredExit() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root)
        let credentials = InMemoryCredentialStore()
        let underlay = SingboxUnderlay(interfaceName: "en0", dnsServer: "192.0.2.53")

        let entry = ProxySettings(name: "Entry", kind: .socks5, host: "entry.example.com", port: 1080, username: "entry-user")
        try workspace.proxies.insert(entry)
        try credentials.setPassword("entry-secret", forKey: entry.credentialKey)
        let exit = ProxySettings(name: "Exit", kind: .httpConnect, host: "exit.example.com", port: 8080, username: "exit-user", upstream: .proxy(entry.id))
        try credentials.setPassword("exit-secret", forKey: exit.credentialKey)

        let chain = try XCTUnwrap(ProxyChainBuilder.resolve(exit, in: workspace, credentials: credentials))
        let config = try chain.configuration(inboundPort: 23_456, underlay: underlay)

        XCTAssertEqual(config.outbounds.count, 2)
        XCTAssertEqual(config.outbounds[0]["tag"], .string("upstream"))
        XCTAssertEqual(config.outbounds[0]["bind_interface"], .string("en0"))
        XCTAssertEqual(config.outbounds[0]["domain_resolver"], .string(SingboxConfigBuilder.underlayDNSTag))

        XCTAssertEqual(config.outbounds[1]["tag"], .string("proxy"))
        XCTAssertEqual(config.outbounds[1]["detour"], .string("upstream"))
        XCTAssertNil(config.outbounds[1]["bind_interface"])
        XCTAssertNil(config.outbounds[1]["domain_resolver"])

        XCTAssertEqual(config.dns, ["servers": .array([.object(SingboxConfigBuilder.makeUnderlayDNSServer(underlay))])])

        // 入口跳为回环地址时自动豁免，整份链式配置不应注入 bind_interface 或 dns。
        let localEntry = ProxySettings(name: "LocalEntry", kind: .socks5, host: "127.0.0.1", port: 1080)
        try workspace.proxies.insert(localEntry)
        let exitOverLocal = ProxySettings(name: "Exit2", kind: .httpConnect, host: "exit.example.com", port: 8080, upstream: .proxy(localEntry.id))
        let localChain = try XCTUnwrap(ProxyChainBuilder.resolve(exitOverLocal, in: workspace, credentials: credentials))
        let localConfig = try localChain.configuration(inboundPort: 23_457, underlay: underlay)
        XCTAssertNil(localConfig.outbounds[0]["bind_interface"])
        XCTAssertNil(localConfig.outbounds[0]["domain_resolver"])
        XCTAssertNil(localConfig.outbounds[1]["bind_interface"])
        XCTAssertNil(localConfig.dns)

        // 若本机存在真实 sing-box，校验链式带 underlay 配置通过 sing-box check。
        if let executable = SingboxProcessManager.locateExecutable() {
            let fileURL = root.appendingPathComponent("chain-underlay.json")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try config.encoded().write(to: fileURL)
            let process = Process()
            process.executableURL = executable
            process.arguments = ["check", "-c", fileURL.path]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = output
            try process.run()
            process.waitUntilExit()
            let message = String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            XCTAssertEqual(process.terminationStatus, 0, message)
        }
    }

    func testMakeSingleHopConfigurationInjectsUnderlayExemptsLoopbackAndValidatesInput() throws {
        let underlay = SingboxUnderlay(interfaceName: "en0", dnsServer: "192.0.2.53")

        // 公网域名 SOCKS5：注入 bind_interface 与 underlay-dns，保持 Fail-Closed（无指向 direct 的路由规则）。
        let publicDomain = ProxySettings(name: "Pub", kind: .socks5, host: "proxy.example.com", port: 1080, username: "alice")
        let domainConfig = try ProxyChainBuilder.makeSingleHopConfiguration(
            inboundPort: 24_001,
            proxy: publicDomain,
            password: "secret",
            underlay: underlay
        )
        XCTAssertEqual(domainConfig.inbounds.first?["listen_port"], .number(24_001))
        XCTAssertEqual(domainConfig.outbounds.first?["tag"], .string("proxy"))
        XCTAssertEqual(domainConfig.outbounds.first?["type"], .string("socks"))
        XCTAssertEqual(domainConfig.outbounds.first?["username"], .string("alice"))
        XCTAssertEqual(domainConfig.outbounds.first?["password"], .string("secret"))
        XCTAssertEqual(domainConfig.outbounds.first?["bind_interface"], .string("en0"))
        XCTAssertEqual(domainConfig.outbounds.first?["domain_resolver"], .string(SingboxConfigBuilder.underlayDNSTag))
        XCTAssertEqual(domainConfig.route, ["final": .string("proxy")])
        XCTAssertNil(domainConfig.route["rules"])
        XCTAssertEqual(domainConfig.dns, ["servers": .array([.object(SingboxConfigBuilder.makeUnderlayDNSServer(underlay))])])

        // 公网字面量 IP HTTP：注入 bind_interface，不注 domain_resolver。
        let publicIP = ProxySettings(name: "PubIP", kind: .httpConnect, host: "192.0.2.20", port: 8080)
        let ipConfig = try ProxyChainBuilder.makeSingleHopConfiguration(
            inboundPort: 24_002,
            proxy: publicIP,
            password: nil,
            underlay: underlay
        )
        XCTAssertEqual(ipConfig.outbounds.first?["type"], .string("http"))
        XCTAssertEqual(ipConfig.outbounds.first?["bind_interface"], .string("en0"))
        XCTAssertNil(ipConfig.outbounds.first?["domain_resolver"])
        XCTAssertNil(ipConfig.dns)

        // 回环与私网目标：自动豁免 underlay。
        for exemptHost in ["127.0.0.1", "192.168.0.10", "localhost"] {
            let localProxy = ProxySettings(name: "Local", kind: .socks5, host: exemptHost, port: 1080)
            let localConfig = try ProxyChainBuilder.makeSingleHopConfiguration(
                inboundPort: 24_003,
                proxy: localProxy,
                password: nil,
                underlay: underlay
            )
            XCTAssertNil(localConfig.outbounds.first?["bind_interface"], exemptHost)
            XCTAssertNil(localConfig.outbounds.first?["domain_resolver"], exemptHost)
            XCTAssertNil(localConfig.dns, exemptHost)
        }

        // 带 upstream 的代理必须拒绝走单跳托管。
        let chained = ProxySettings(name: "Chained", kind: .socks5, host: "proxy.example.com", port: 1080, upstream: .proxy(UUID()))
        XCTAssertThrowsError(try ProxyChainBuilder.makeSingleHopConfiguration(inboundPort: 24_004, proxy: chained, password: nil, underlay: underlay)) {
            XCTAssertEqual($0 as? ProxyChainError, .unresolvedChain)
        }

        // 非法主机/端口与缺失密码必须抛错。
        let invalid = ProxySettings(name: "Bad", kind: .socks5, host: "", port: 1080)
        XCTAssertThrowsError(try ProxyChainBuilder.makeSingleHopConfiguration(inboundPort: 24_005, proxy: invalid, password: nil, underlay: underlay)) {
            XCTAssertEqual($0 as? ProxyValidationError, .emptyHost)
        }
        XCTAssertThrowsError(try ProxyChainBuilder.makeSingleHopConfiguration(inboundPort: 24_006, proxy: publicDomain, password: nil, underlay: underlay)) {
            guard case ProxyConnectionError.missingPassword = $0 else { return XCTFail("应抛出缺失密码错误") }
        }
    }
}
