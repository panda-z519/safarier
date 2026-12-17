import Foundation
import SafarierCore

/// 已解析的两跳快照；凭据只在内存和 sing-box 的私有运行配置中使用。
public struct ResolvedProxyChain: Equatable, Sendable {
    /// 生成配置时使用的前置记录，供测试结束后核验引用是否仍然有效。
    public let upstream: ProxyChainEntry
    public let entry: [String: SingboxJSONValue]
    public let exit: [String: SingboxJSONValue]
    public let entryName: String
    public let exitName: String

    public func configuration(
        inboundPort: Int,
        inboundAddress: String = SingboxConfigBuilder.defaultInboundAddress,
        logLevel: String = "warn",
        underlay: SingboxUnderlay? = nil
    ) throws -> SingboxConfiguration {
        guard !requiresMieruBridge else { throw SingboxConfigError.mieruRequiresBridge }
        return try SingboxConfigBuilder.makeConfiguration(
            inboundPort: inboundPort,
            outbound: exit,
            upstream: entry,
            inboundAddress: inboundAddress,
            logLevel: logLevel,
            underlay: underlay
        )
    }

    var requiresMieruBridge: Bool {
        if case .node(let node) = upstream { return node.type == .mieru }
        return false
    }
}

public enum ProxyChainBuilder {
    public static func resolve(
        _ proxy: ProxySettings, in workspace: SafarierWorkspace, credentials: any CredentialStore
    ) throws -> ResolvedProxyChain? {
        guard let upstream = try workspace.validateProxyChain(proxy) else { return nil }
        // 自定义 JSON 先解析校验，避免非法配置提前触发钥匙串读取。
        let parsedCustom: [String: SingboxJSONValue]?
        if case .custom(let json) = upstream {
            parsedCustom = try CustomOutbound.parse(json)
        } else {
            parsedCustom = nil
        }
        var requiredKeys: [String] = []
        if case .proxy(let saved) = upstream, saved.username?.isEmpty == false {
            requiredKeys.append(saved.credentialKey)
        }
        if proxy.username?.isEmpty == false {
            requiredKeys.append(proxy.credentialKey)
        }
        let secrets = requiredKeys.isEmpty ? [:] : try credentials.passwords(forKeys: requiredKeys)
        let entry: [String: SingboxJSONValue]
        let name: String
        switch upstream {
        case .proxy(let saved):
            entry = try outbound(saved, password: secrets[saved.credentialKey])
            name = saved.name
        case .node(let node):
            entry = node.type == .mieru ? [:] : SingboxConfigBuilder.makeOutbound(node)
            name = node.name
        case .custom:
            entry = parsedCustom ?? [:]
            name = L10n.text("自定义前置")
        }
        return ResolvedProxyChain(
            upstream: upstream,
            entry: entry,
            exit: try outbound(proxy, password: secrets[proxy.credentialKey]),
            entryName: name,
            exitName: proxy.name
        )
    }

    /// 为单跳手动代理生成由本地 `sing-box` 托管的 Fail-Closed 配置（带可选物理网卡防套娃底座）。
    public static func makeSingleHopConfiguration(
        inboundPort: Int,
        proxy: ProxySettings,
        password: String?,
        inboundAddress: String = SingboxConfigBuilder.defaultInboundAddress,
        logLevel: String = "warn",
        underlay: SingboxUnderlay? = nil
    ) throws -> SingboxConfiguration {
        try proxy.validate()
        guard proxy.upstream == nil else { throw ProxyChainError.unresolvedChain }
        var exit = try outbound(proxy, password: password)
        exit["tag"] = .string(SingboxConfigBuilder.proxyTag)
        return try SingboxConfigBuilder.makeConfiguration(
            inboundPort: inboundPort,
            outbound: exit,
            upstream: nil,
            inboundAddress: inboundAddress,
            logLevel: logLevel,
            underlay: underlay
        )
    }

    static func outbound(_ proxy: ProxySettings, credentials: any CredentialStore) throws -> [String: SingboxJSONValue] {
        let password = proxy.username?.isEmpty == false ? try credentials.password(forKey: proxy.credentialKey) : nil
        return try outbound(proxy, password: password)
    }

    private static func outbound(_ proxy: ProxySettings, password: String?) throws -> [String: SingboxJSONValue] {
        try proxy.validate()
        var value: [String: SingboxJSONValue] = [
            "type": .string(proxy.kind == .socks5 ? "socks" : "http"),
            "server": .string(proxy.host.withoutIPv6Brackets), "server_port": .number(proxy.port),
        ]
        if proxy.kind == .socks5 {
            value["version"] = .string("5")
            value["network"] = .string("tcp")
        }
        if let username = proxy.username, !username.isEmpty {
            guard let password, !password.isEmpty else {
                throw ProxyConnectionError.missingPassword
            }
            value["username"] = .string(username)
            value["password"] = .string(password)
        }
        return value
    }
}

public extension ProxyConnectionTester {
    typealias NodeTest = @Sendable (SubscriptionNode) async throws -> ProxyConnectionResult

    static func check(
        node: SubscriptionNode,
        executableURL: URL = SingboxProcessManager.defaultExecutableURL,
        underlay: SingboxUnderlay? = nil,
        using tester: @escaping Test = { try await check(proxy: $0, password: $1) }
    ) async throws -> ProxyConnectionResult {
        try await checkLocal(executableURL: executableURL, using: tester) { manager, id, _ in
            try manager.start(profileID: id, node: node, underlay: underlay)
        }
    }

    /// 测试和浏览使用同一份链路配置；取消或结束后清理独立的辅助进程与凭据文件。
    static func check(
        chain: ResolvedProxyChain,
        executableURL: URL = SingboxProcessManager.defaultExecutableURL,
        underlay: SingboxUnderlay? = nil,
        using tester: @escaping Test = { try await check(proxy: $0, password: $1) }
    ) async throws -> ProxyConnectionResult {
        try await checkLocal(executableURL: executableURL, using: tester) { manager, id, isCancelled in
            try manager.start(profileID: id, chain: chain, underlay: underlay, isCancelled: isCancelled)
        }
    }

    private static func checkLocal(
        executableURL: URL, using tester: @escaping Test,
        start: @escaping @Sendable (SingboxProcessManager, UUID, () -> Bool) throws -> Int32
    ) async throws -> ProxyConnectionResult {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("safarier-chain-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let manager = SingboxProcessManager(executableURL: executableURL, stateDirectory: directory)
        defer {
            manager.stopAll()
            try? FileManager.default.removeItem(at: directory)
        }
        let id = UUID()
        let port = try await CooperativePoolOffloader.run { isCancelled in
            if isCancelled() { throw CancellationError() }
            _ = try start(manager, id, isCancelled)
            let port = try manager.waitUntilReady(profileID: id, isCancelled: isCancelled)
            if isCancelled() { throw CancellationError() }
            return port
        }
        try Task.checkCancellation()
        let local = ProxySettings(name: L10n.text("链式代理测试"), kind: .socks5, host: "127.0.0.1", port: port)
        return try await tester(local, nil)
    }
}
