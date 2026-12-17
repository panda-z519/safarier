import Foundation
import Darwin
import SafarierCore

public struct ProxyConnectionResult: Equatable, Sendable {
    public let exitIP: String
    public let duration: TimeInterval
    public let testedAt: Date

    public init(exitIP: String, duration: TimeInterval, testedAt: Date = Date()) {
        self.exitIP = exitIP
        self.duration = duration
        self.testedAt = testedAt
    }
}

public enum ProxyConnectionError: Error, LocalizedError {
    case missingPassword
    case proxyDNS
    case targetDNS
    case connection
    case authentication
    case handshake
    case timeout
    case tls
    case http(Int)
    case invalidResponse
    case transfer(Int32)

    public var errorDescription: String? {
        switch self {
        case .missingPassword: return L10n.text("没有找到代理认证密码，请编辑代理并重新保存密码。")
        case .proxyDNS: return L10n.text("无法解析代理服务器地址。")
        case .targetDNS: return L10n.text("无法解析测试站点地址。")
        case .connection: return L10n.text("无法连接代理服务器，请检查地址、端口及服务是否开启。")
        case .authentication: return L10n.text("代理认证失败，请检查用户名和密码。")
        case .handshake: return L10n.text("SOCKS5 握手或认证失败，请检查协议和认证信息。")
        case .timeout: return L10n.text("连接测试超时，代理或测试站点没有及时响应。")
        case .tls: return L10n.text("HTTPS 握手或证书校验失败。")
        case .http(let status): return L10n.text("测试站点返回 HTTP %lld，未确认 HTTPS 访问成功。", status)
        case .invalidResponse: return L10n.text("测试响应无效，无法确认出口 IP。")
        case .transfer(let code): return L10n.text("代理传输失败（错误码 %lld），未回退直连。", Int(code))
        }
    }
}

public enum ProxyConnectionTester {
    public static let endpoint = URL(string: "https://www.cloudflare.com/cdn-cgi/trace")!
    public static let timeout: TimeInterval = 15
    public typealias Test = @Sendable (ProxySettings, String?) async throws -> ProxyConnectionResult
    public typealias UnderlayDecisionProvider = @Sendable (
        _ policy: HostVPNPolicy,
        _ targetHosts: [String]
    ) throws -> HostNetworkUnderlayDecision

    static func defaultUnderlayDecision(
        policy: HostVPNPolicy,
        targetHosts: [String]
    ) throws -> HostNetworkUnderlayDecision {
        try HostNetworkUnderlayResolver.resolve(policy: policy, targetHosts: targetHosts)
    }

    public static func check(
        proxy: ProxySettings,
        password: String?,
        hostVPNPolicy: HostVPNPolicy = .bypassWhenTunnelActive,
        snapshotProvider: HostNetworkUnderlayResolver.SnapshotProvider? = nil
    ) async throws -> ProxyConnectionResult {
        let decisionProvider: UnderlayDecisionProvider? = snapshotProvider.map { provider in
            { @Sendable policy, targetHosts in
                try HostNetworkUnderlayResolver.resolve(
                    policy: policy,
                    targetHosts: targetHosts,
                    snapshotProvider: provider
                )
            }
        }
        return try await check(
            proxy: proxy,
            password: password,
            target: endpoint,
            certificate: nil,
            timeout: timeout,
            hostVPNPolicy: hostVPNPolicy,
            underlayDecisionProvider: decisionProvider
        )
    }

    /// 测试可注入本地 HTTPS 服务、专用 CA、sing-box 路径与底座决策器；产品入口始终使用系统证书校验和固定测试目标。
    static func check(
        proxy: ProxySettings,
        password: String?,
        target: URL,
        certificate: URL?,
        timeout: TimeInterval,
        executableURL: URL = SingboxProcessManager.defaultExecutableURL,
        hostVPNPolicy: HostVPNPolicy = .bypassWhenTunnelActive,
        underlayDecisionProvider: UnderlayDecisionProvider? = nil
    ) async throws -> ProxyConnectionResult {
        guard proxy.upstream == nil else { throw ProxyChainError.unresolvedChain }
        try proxy.validate()
        if proxy.username?.isEmpty == false, password == nil { throw ProxyConnectionError.missingPassword }
        guard target.scheme == "https" else { throw ProxyConnectionError.invalidResponse }
        try Task.checkCancellation()

        let resolveDecision = underlayDecisionProvider ?? defaultUnderlayDecision
        let decision = try await CooperativePoolOffloader.run { isCancelled in
            if isCancelled() { throw CancellationError() }
            let resolved = try resolveDecision(hostVPNPolicy, [proxy.host])
            if isCancelled() { throw CancellationError() }
            return resolved
        }

        switch decision {
        case .passthrough:
            return try await CooperativePoolOffloader.run { isCancelled in
                try run(
                    proxy: proxy,
                    password: password,
                    target: target,
                    certificate: certificate,
                    timeout: timeout,
                    isCancelled: isCancelled
                )
            }
        case .bindPhysical(let underlay):
            return try await runViaManagedSingbox(
                proxy: proxy,
                password: password,
                underlay: underlay,
                target: target,
                certificate: certificate,
                timeout: timeout,
                executableURL: executableURL
            )
        }
    }

    /// 活跃 TUN 下测速公网单跳代理时，经带物理网卡底座的临时 sing-box 承接，防止经本机 VPN 二次套娃。
    private static func runViaManagedSingbox(
        proxy: ProxySettings,
        password: String?,
        underlay: SingboxUnderlay,
        target: URL,
        certificate: URL?,
        timeout: TimeInterval,
        executableURL: URL
    ) async throws -> ProxyConnectionResult {
        try Task.checkCancellation()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("safarier-underlay-proxy-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let manager = SingboxProcessManager(executableURL: executableURL, stateDirectory: directory)
        let profileID = UUID()
        defer {
            try? manager.stop(profileID: profileID)
            manager.stopAll()
            try? FileManager.default.removeItem(at: directory)
        }

        let localPort = try await CooperativePoolOffloader.run { isCancelled in
            if isCancelled() { throw CancellationError() }
            _ = try manager.start(
                profileID: profileID,
                proxy: proxy,
                password: password,
                underlay: underlay
            )
            let port = try manager.waitUntilReady(
                profileID: profileID,
                timeout: min(5, max(1, timeout)),
                isCancelled: isCancelled
            )
            if isCancelled() { throw CancellationError() }
            return port
        }
        try Task.checkCancellation()

        let localProxy = ProxySettings(
            name: "Underlay proxy test",
            kind: .socks5,
            host: SingboxConfigBuilder.defaultInboundAddress,
            port: localPort
        )
        return try await CooperativePoolOffloader.run { isCancelled in
            try run(
                proxy: localProxy,
                password: nil,
                target: target,
                certificate: certificate,
                timeout: timeout,
                isCancelled: isCancelled
            )
        }
    }

    private static func run(
        proxy: ProxySettings,
        password: String?,
        target: URL,
        certificate: URL?,
        timeout: TimeInterval,
        isCancelled: () -> Bool
    ) throws -> ProxyConnectionResult {
        try proxy.validate()
        if proxy.username?.isEmpty == false, password == nil { throw ProxyConnectionError.missingPassword }
        guard target.scheme == "https" else { throw ProxyConnectionError.invalidResponse }
        if isCancelled() { throw CancellationError() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("safarier-proxy-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let bodyURL = directory.appendingPathComponent("body")
        let metricsURL = directory.appendingPathComponent("metrics")
        guard FileManager.default.createFile(atPath: metricsURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let output = try FileHandle(forWritingTo: metricsURL)
        var outputClosed = false
        let input = Pipe()
        let inputReadHandle = input.fileHandleForReading
        let inputWriteHandle = input.fileHandleForWriting
        var inputReadClosed = false
        var inputWriteClosed = false
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        var arguments = [
            "-q", "-fsS", "--proto", "=https", "--max-time", String(max(0.1, timeout)),
            "--connect-timeout", String(min(8, max(0.1, timeout))), "--max-filesize", "65536",
            "--output", bodyURL.path, "--write-out", "%{http_code}\n%{http_connect}\n%{time_total}\n", "-K", "-",
        ]
        if let certificate { arguments += ["--cacert", certificate.path] }
        process.arguments = arguments
        process.environment = ProxyGeoResolver.curlEnvironment
        process.standardInput = input
        process.standardOutput = output
        // 不显示 curl 原始错误，避免服务端响应或代理地址泄露认证信息。
        process.standardError = FileHandle.nullDevice
        var processStarted = false
        defer {
            if processStarted {
                if process.isRunning, process.processIdentifier > 0 {
                    kill(process.processIdentifier, SIGKILL)
                }
                process.waitUntilExit()
            }
            if !inputWriteClosed { try? inputWriteHandle.close() }
            if !inputReadClosed { try? inputReadHandle.close() }
            if !outputClosed { try? output.close() }
        }
        try process.run()
        processStarted = true
        inputReadClosed = true
        try? inputReadHandle.close()
        outputClosed = true
        try? output.close()

        let wroteConfig = ProxyGeoResolver.writeConfig(
            Data(ProxyGeoResolver.curlConfig(url: target.absoluteString, proxy: proxy, password: password).utf8),
            to: inputWriteHandle
        )
        inputWriteClosed = true
        guard wroteConfig else {
            throw ProxyConnectionError.connection
        }
        let deadline = BoundedPipeSubprocessRunner.makeDeadline(timeout: timeout + 2)
        while process.isRunning {
            if isCancelled() { throw CancellationError() }
            guard BoundedPipeSubprocessRunner.remainingMilliseconds(until: deadline) != nil else {
                throw ProxyConnectionError.timeout
            }
            usleep(25_000)
        }
        process.waitUntilExit()
        if isCancelled() { throw CancellationError() }
        return try readResult(exitCode: process.terminationStatus, metricsURL: metricsURL, bodyURL: bodyURL)
    }

    /// 执行与结果判定分开，失败优先分类，只有 HTTPS 成功才读取并验证出口 IP。
    private static func readResult(exitCode: Int32, metricsURL: URL, bodyURL: URL) throws -> ProxyConnectionResult {
        try readResult(exitCode: exitCode, metrics: String(contentsOf: metricsURL, encoding: .utf8), bodyURL: bodyURL)
    }

    static func readResult(exitCode: Int32, metrics: String, bodyURL: URL) throws -> ProxyConnectionResult {
        let metrics = metrics.split(separator: "\n")
        let status = metrics.first.flatMap { Int($0) } ?? 0
        let connectStatus = metrics.count > 1 ? Int(metrics[1]) ?? 0 : 0
        if connectStatus == 407 || status == 407 { throw ProxyConnectionError.authentication }
        switch exitCode {
        case 0: break
        case 5: throw ProxyConnectionError.proxyDNS
        case 6: throw ProxyConnectionError.targetDNS
        case 7: throw ProxyConnectionError.connection
        case 28: throw ProxyConnectionError.timeout
        case 35, 51, 58, 60: throw ProxyConnectionError.tls
        case 67: throw ProxyConnectionError.authentication
        case 97: throw ProxyConnectionError.handshake
        case 22: throw ProxyConnectionError.http(status)
        default: throw ProxyConnectionError.transfer(exitCode)
        }
        guard status == 200 else { throw ProxyConnectionError.http(status) }
        guard metrics.count == 3, let duration = Double(metrics[2]), duration.isFinite, duration >= 0,
              let body = try? String(contentsOf: bodyURL, encoding: .utf8),
              let line = body.split(separator: "\n").first(where: { $0.hasPrefix("ip=") }) else {
            throw ProxyConnectionError.invalidResponse
        }
        let ip = String(line.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        var ipv4 = in_addr(), ipv6 = in6_addr()
        guard inet_pton(AF_INET, ip, &ipv4) == 1 || inet_pton(AF_INET6, ip, &ipv6) == 1 else {
            throw ProxyConnectionError.invalidResponse
        }
        return ProxyConnectionResult(exitIP: ip, duration: duration)
    }
}
