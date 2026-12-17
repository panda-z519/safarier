import Darwin
import Foundation
import SafarierCore

/// 物理网卡直连 HTTP/HTTPS 拉取过程中的错误类型（所有错误描述严格脱敏，不包含完整 URL、查询参数或凭据）。
public enum PhysicalDirectHTTPSFetchError: Error, Equatable, LocalizedError, CustomStringConvertible, Sendable {
    case invalidURLScheme(String)
    case missingHost
    case invalidPort(Int)
    case forbiddenHost(String)
    case noPhysicalInterface
    case invalidInterfaceName(String)
    case invalidRequestConfiguration
    case dnsResolutionFailed(host: String)
    case invalidMaxBytes(Int)
    case responseTooLarge(limit: Int)
    case tooManyRedirects(limit: Int)
    case invalidRedirect(String)
    case invalidHTTPResponse
    case responseBodyReadFailed(String)
    case invalidTextEncoding
    case curlExecutionFailed(exitCode: Int32)
    case curlTimedOut
    case curlLaunchFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURLScheme(let scheme):
            return L10n.text("不支持的远端协议：%@（仅允许 http / https）", scheme.isEmpty ? "<empty>" : scheme)
        case .missingHost:
            return L10n.text("远端地址缺少主机名")
        case .invalidPort(let port):
            return L10n.text("远端地址端口无效：%lld", port)
        case .forbiddenHost(let host):
            return L10n.text("出于 SSRF 防护，已拒绝访问本地或私网地址：%@", host)
        case .noPhysicalInterface:
            return L10n.text("找不到可用的在线物理网卡，无法发起物理直连请求")
        case .invalidInterfaceName(let name):
            return L10n.text("物理网络接口名无效：%@", name)
        case .invalidRequestConfiguration:
            return L10n.text("远端请求地址或参数包含非法控制字符")
        case .dnsResolutionFailed(let host):
            return L10n.text("经本机物理网卡解析主机名失败：%@", host)
        case .invalidMaxBytes(let limit):
            return L10n.text("最大响应字节数配置无效：%lld", limit)
        case .responseTooLarge(let limit):
            return L10n.text("远端响应体积超过上限（%lld 字节）", limit)
        case .tooManyRedirects(let limit):
            return L10n.text("重定向次数超过上限（%lld）", limit)
        case .invalidRedirect(let reason):
            return L10n.text("重定向目标已被安全策略拦截：%@", reason)
        case .invalidHTTPResponse:
            return L10n.text("物理直连通道未收到有效的 HTTP 响应头")
        case .responseBodyReadFailed(let detail):
            return L10n.text("读取物理直连响应内容失败：%@", detail)
        case .invalidTextEncoding:
            return L10n.text("远端响应正文不是有效的文本编码")
        case .curlExecutionFailed(let code):
            return L10n.text("物理直连拉取失败（退出码 %d）", code)
        case .curlTimedOut:
            return L10n.text("物理直连拉取超时")
        case .curlLaunchFailed(let detail):
            return L10n.text("无法启动物理直连拉取进程：%@", detail)
        }
    }

    public var description: String {
        errorDescription ?? String(reflecting: self)
    }
}

/// 经本机物理网卡直连（绕过系统代理、虚拟隧道 TUN 与 Fake-IP）拉取远端 HTTP/HTTPS 文本资源的拉取器。
///
/// 核心保障：
/// 1. 每跳先执行 `RemoteURLSafety.validateRemoteURL` 拦截非 `http`/`https` 及字面量私网/回环/Fake-IP；
/// 2. 域名通过当前在线主物理网卡直连 UDP DNS 查询 `A` 记录，并对全部解析结果执行 `RemoteURLSafety.isForbiddenIPv4`
///    与 `LocalNetworkExitIPProber.isPublicIPv4` 严格 Fail-Closed 校验，防止重定向与 DNS Rebinding SSRF；
/// 3. 通过 `/usr/bin/curl` 配合 `--interface`、`--resolve`、`--noproxy "*"`、纯净环境变量与禁用自动重定向逐跳拉取，
///    并经 `CooperativePoolOffloader` 在任务取消或超时时立即强杀回收子进程与 `0700` 临时目录。
public enum PhysicalDirectHTTPSFetcher {
    public static let defaultTimeout: TimeInterval = 15
    public static let defaultMaxBytes: Int = 5 * 1024 * 1024
    public static let defaultMaxRedirects: Int = 5

    static let maxHeaderFileBytes: Int = 256 * 1024
    private static let redirectStatusCodes: Set<Int> = [301, 302, 303, 307, 308]

    /// 网络状态快照提供函数（默认采集实时系统快照，测试可注入离线快照）。
    public typealias SnapshotProvider = @Sendable () -> NetworkStateSnapshot

    /// 物理网卡直连 UDP DNS `A` 记录查询函数（默认走 `HostNetworkUnderlayResolver.resolvePhysicalARecords`）。
    public typealias PhysicalDNSResolver = @Sendable (
        _ host: String,
        _ snapshot: NetworkStateSnapshot,
        _ timeout: TimeInterval,
        _ isCancelled: @escaping @Sendable () -> Bool
    ) -> PhysicalDNSLookupResult?

    /// 单跳请求上下文（包含最终构建的 `curl` 参数，供测试校验参数边界并模拟单跳响应）。
    struct CurlHopRequest: Equatable, Sendable {
        let url: URL
        let host: String
        let port: UInt16
        let resolvedIP: String
        let interfaceName: String
        let userAgent: String
        let timeout: TimeInterval
        let maxBytes: Int
        let arguments: [String]
    }

    /// 单跳原始执行结果。
    struct CurlHopResult: Equatable, Sendable {
        let statusCode: Int
        let headers: [String: String]
        let bodyData: Data
    }

    /// 单跳执行器（默认调用系统 `/usr/bin/curl`，单元测试可注入离线桩）。
    typealias CurlHopExecutor = @Sendable (
        _ request: CurlHopRequest,
        _ isCancelled: @escaping @Sendable () -> Bool
    ) throws -> CurlHopResult

    /// 通过当前在线主物理网卡直连拉取远端 HTTP/HTTPS 文本与响应头。
    ///
    /// - Returns: `(text, statusCode, headers)`，其中 `headers` 的键统一转为小写（保留 `subscription-userinfo` 等响应头）。
    public static func fetchText(
        from url: URL,
        userAgent: String,
        timeout: TimeInterval = defaultTimeout,
        maxBytes: Int = defaultMaxBytes,
        maxRedirects: Int = defaultMaxRedirects,
        snapshotProvider: @escaping SnapshotProvider = { LocalNetworkInterfaceResolver.captureCurrentSnapshot() },
        dnsResolver: PhysicalDNSResolver? = nil
    ) async throws -> (text: String, statusCode: Int, headers: [String: String]) {
        try await performFetchText(
            from: url,
            userAgent: userAgent,
            timeout: timeout,
            maxBytes: maxBytes,
            maxRedirects: maxRedirects,
            snapshotProvider: snapshotProvider,
            dnsResolver: dnsResolver,
            hopExecutor: nil
        )
    }

    /// 供内部与离线单测注入单跳 `curl` 执行器的入口（`hopExecutor` 为必传参数，避免与公开接口重载歧义）。
    static func fetchText(
        from url: URL,
        userAgent: String,
        timeout: TimeInterval = defaultTimeout,
        maxBytes: Int = defaultMaxBytes,
        maxRedirects: Int = defaultMaxRedirects,
        snapshotProvider: @escaping SnapshotProvider = { LocalNetworkInterfaceResolver.captureCurrentSnapshot() },
        dnsResolver: PhysicalDNSResolver? = nil,
        hopExecutor: @escaping CurlHopExecutor
    ) async throws -> (text: String, statusCode: Int, headers: [String: String]) {
        try await performFetchText(
            from: url,
            userAgent: userAgent,
            timeout: timeout,
            maxBytes: maxBytes,
            maxRedirects: maxRedirects,
            snapshotProvider: snapshotProvider,
            dnsResolver: dnsResolver,
            hopExecutor: hopExecutor
        )
    }

    private static func performFetchText(
        from url: URL,
        userAgent: String,
        timeout: TimeInterval,
        maxBytes: Int,
        maxRedirects: Int,
        snapshotProvider: @escaping SnapshotProvider,
        dnsResolver: PhysicalDNSResolver?,
        hopExecutor: CurlHopExecutor?
    ) async throws -> (text: String, statusCode: Int, headers: [String: String]) {
        try Task.checkCancellation()
        guard maxBytes > 0 else {
            throw PhysicalDirectHTTPSFetchError.invalidMaxBytes(maxBytes)
        }
        let clampedMaxRedirects = max(0, maxRedirects)
        let totalTimeout = timeout.isFinite ? max(0.1, timeout) : defaultTimeout
        let deadline = BoundedPipeSubprocessRunner.makeDeadline(timeout: totalTimeout)

        let snapshot = await CooperativePoolOffloader.run { _ in snapshotProvider() }
        guard let service = snapshot.primaryOnlinePhysicalService else {
            throw PhysicalDirectHTTPSFetchError.noPhysicalInterface
        }
        let defaultInterface = service.interfaceName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidPhysicalInterfaceName(defaultInterface) else {
            throw PhysicalDirectHTTPSFetchError.invalidInterfaceName(defaultInterface)
        }

        let resolveDNS: PhysicalDNSResolver = dnsResolver ?? { host, currentSnapshot, dnsTimeout, isCancelled in
            HostNetworkUnderlayResolver.resolvePhysicalARecords(
                for: host,
                snapshot: currentSnapshot,
                dnsTimeout: dnsTimeout,
                isCancelled: isCancelled
            )
        }

        var currentURL = url
        var redirectCount = 0

        while true {
            try Task.checkCancellation()
            guard let remaining = Self.remainingSeconds(until: deadline) else {
                throw PhysicalDirectHTTPSFetchError.curlTimedOut
            }

            let hopURL = currentURL
            let (normalizedHost, port) = try validateHopURL(hopURL)

            let resolvedTarget: (interfaceName: String, ipAddress: String) = try await resolveHopIPv4(
                rawHost: hopURL.host ?? normalizedHost,
                normalizedHost: normalizedHost,
                defaultInterface: defaultInterface,
                snapshot: snapshot,
                timeout: min(remaining, 2.5),
                dnsResolver: resolveDNS
            )

            try Task.checkCancellation()
            guard let hopRemaining = Self.remainingSeconds(until: deadline) else {
                throw PhysicalDirectHTTPSFetchError.curlTimedOut
            }

            let hopResult: CurlHopResult
            if let hopExecutor {
                guard buildCurlStdinConfig(url: hopURL) != nil,
                      let arguments = buildCurlArguments(
                        url: hopURL,
                        host: normalizedHost,
                        port: port,
                        resolvedIP: resolvedTarget.ipAddress,
                        interfaceName: resolvedTarget.interfaceName,
                        userAgent: userAgent,
                        timeout: hopRemaining,
                        maxBytes: maxBytes,
                        headersFilePath: "/tmp/safarier-headers.tmp",
                        bodyFilePath: "/tmp/safarier-body.tmp"
                      ) else {
                    throw PhysicalDirectHTTPSFetchError.invalidRequestConfiguration
                }
                let request = CurlHopRequest(
                    url: hopURL,
                    host: normalizedHost,
                    port: port,
                    resolvedIP: resolvedTarget.ipAddress,
                    interfaceName: resolvedTarget.interfaceName,
                    userAgent: sanitizeUserAgent(userAgent),
                    timeout: hopRemaining,
                    maxBytes: maxBytes,
                    arguments: arguments
                )
                hopResult = try await CooperativePoolOffloader.run { isCancelled in
                    try hopExecutor(request, isCancelled)
                }
            } else {
                hopResult = try await CooperativePoolOffloader.run { isCancelled in
                    try executeSingleCurlHop(
                        url: hopURL,
                        host: normalizedHost,
                        port: port,
                        resolvedIP: resolvedTarget.ipAddress,
                        interfaceName: resolvedTarget.interfaceName,
                        userAgent: userAgent,
                        timeout: hopRemaining,
                        maxBytes: maxBytes,
                        isCancelled: isCancelled
                    )
                }
            }

            if hopResult.bodyData.count > maxBytes {
                throw PhysicalDirectHTTPSFetchError.responseTooLarge(limit: maxBytes)
            }

            if redirectStatusCodes.contains(hopResult.statusCode) {
                redirectCount += 1
                guard redirectCount <= clampedMaxRedirects else {
                    throw PhysicalDirectHTTPSFetchError.tooManyRedirects(limit: clampedMaxRedirects)
                }
                guard let rawLocation = hopResult.headers["location"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !rawLocation.isEmpty else {
                    throw PhysicalDirectHTTPSFetchError.invalidRedirect(L10n.text("重定向响应缺少有效的 Location 头"))
                }
                guard let nextURL = URL(string: rawLocation, relativeTo: hopURL)?.absoluteURL else {
                    throw PhysicalDirectHTTPSFetchError.invalidRedirect(L10n.text("重定向目标地址无效"))
                }
                // 立即校验下一跳 URL（防止重定向至非 http/https、私网、回环或 Fake-IP）。
                _ = try validateHopURL(nextURL)
                currentURL = nextURL
                continue
            }

            guard let text = decodeResponseText(hopResult.bodyData) else {
                throw PhysicalDirectHTTPSFetchError.invalidTextEncoding
            }
            return (text: text, statusCode: hopResult.statusCode, headers: hopResult.headers)
        }
    }

    // MARK: - URL、主机与公网 IPv4 严格校验

    static func validateHopURL(_ url: URL) throws -> (normalizedHost: String, port: UInt16) {
        do {
            try RemoteURLSafety.validateRemoteURL(url)
        } catch let error as ProxyRemoteTextFetchError {
            switch error {
            case .invalidURLScheme(let scheme):
                throw PhysicalDirectHTTPSFetchError.invalidURLScheme(scheme)
            case .missingHost:
                throw PhysicalDirectHTTPSFetchError.missingHost
            case .forbiddenHost(let host):
                throw PhysicalDirectHTTPSFetchError.forbiddenHost(host)
            default:
                throw PhysicalDirectHTTPSFetchError.invalidRedirect(error.localizedDescription)
            }
        }

        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw PhysicalDirectHTTPSFetchError.invalidURLScheme(url.scheme ?? "")
        }
        guard let rawHost = url.host, !rawHost.isEmpty else {
            throw PhysicalDirectHTTPSFetchError.missingHost
        }
        let normalizedHost = RemoteURLSafety.normalizeHost(rawHost)
        guard !normalizedHost.isEmpty else {
            throw PhysicalDirectHTTPSFetchError.missingHost
        }

        let resolvedPort = url.port ?? (scheme == "https" ? 443 : 80)
        guard (1...65535).contains(resolvedPort) else {
            throw PhysicalDirectHTTPSFetchError.invalidPort(resolvedPort)
        }
        return (normalizedHost, UInt16(resolvedPort))
    }

    private static func resolveHopIPv4(
        rawHost: String,
        normalizedHost: String,
        defaultInterface: String,
        snapshot: NetworkStateSnapshot,
        timeout: TimeInterval,
        dnsResolver: @escaping PhysicalDNSResolver
    ) async throws -> (interfaceName: String, ipAddress: String) {
        // 字面量 IPv6 不支持通过物理网卡 IPv4 UDP A 记录 + --ipv4 直连。
        if RemoteURLSafety.parseIPv6Address(normalizedHost) != nil {
            throw PhysicalDirectHTTPSFetchError.dnsResolutionFailed(host: normalizedHost)
        }

        // 若目标是字面量 IPv4，严格校验公网性并还原标准点分十进制，避免八进制/简写 IPv4 绕过。
        let literalIPv4Values = RemoteURLSafety.parseIPv4Addresses(normalizedHost)
        if !literalIPv4Values.isEmpty {
            guard !literalIPv4Values.contains(where: { RemoteURLSafety.isForbiddenIPv4($0) }),
                  let canonical = formatIPv4(literalIPv4Values[0]),
                  LocalNetworkExitIPProber.isPublicIPv4(canonical) else {
                throw PhysicalDirectHTTPSFetchError.forbiddenHost(rawHost)
            }
            return (defaultInterface, canonical)
        }

        guard isSafeDomainHostname(normalizedHost) else {
            throw PhysicalDirectHTTPSFetchError.forbiddenHost(rawHost)
        }

        let dnsTimeout = max(0.2, timeout)
        let lookupResult: PhysicalDNSLookupResult? = await CooperativePoolOffloader.run { isCancelled in
            dnsResolver(normalizedHost, snapshot, dnsTimeout, isCancelled)
        }
        try Task.checkCancellation()

        guard let lookupResult, !lookupResult.addresses.isEmpty else {
            throw PhysicalDirectHTTPSFetchError.dnsResolutionFailed(host: normalizedHost)
        }

        let resolvedInterface = lookupResult.interfaceName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidPhysicalInterfaceName(resolvedInterface) else {
            throw PhysicalDirectHTTPSFetchError.invalidInterfaceName(resolvedInterface)
        }

        // Fail-Closed：只要物理 DNS 返回的任一 A 记录落入禁止网段或非公网 IPv4，整跳直接拒绝。
        var validatedIPs: [String] = []
        for candidate in lookupResult.addresses {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let canonical = validatePublicIPv4Address(trimmed) else {
                throw PhysicalDirectHTTPSFetchError.forbiddenHost(rawHost)
            }
            validatedIPs.append(canonical)
        }
        guard let firstPublicIP = validatedIPs.first else {
            throw PhysicalDirectHTTPSFetchError.dnsResolutionFailed(host: normalizedHost)
        }
        return (resolvedInterface, firstPublicIP)
    }

    /// 双重校验单个 IPv4 字符串必须为标准公网地址（同时通过 `RemoteURLSafety.isForbiddenIPv4` 与 `LocalNetworkExitIPProber.isPublicIPv4`）。
    static func validatePublicIPv4Address(_ rawAddress: String) -> String? {
        let trimmed = rawAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let values = RemoteURLSafety.parseIPv4Addresses(trimmed)
        guard !values.isEmpty,
              !values.contains(where: { RemoteURLSafety.isForbiddenIPv4($0) }),
              let canonical = formatIPv4(values[0]),
              LocalNetworkExitIPProber.isPublicIPv4(canonical) else {
            return nil
        }
        return canonical
    }

    private static func formatIPv4(_ hostOrder: UInt32) -> String? {
        var addr = in_addr(s_addr: hostOrder.bigEndian)
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        return inet_ntop(AF_INET, &addr, &buffer, socklen_t(buffer.count)).map { _ in String(cString: buffer) }
    }

    static func isValidPhysicalInterfaceName(_ interfaceName: String) -> Bool {
        let trimmed = interfaceName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count <= 32,
              !LocalNetworkInterfaceResolver.isVirtualInterface(trimmed),
              let first = trimmed.first,
              first.isASCII && (first.isLetter || first.isNumber),
              trimmed.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) else {
            return false
        }
        return true
    }

    static func isSafeDomainHostname(_ host: String) -> Bool {
        guard !host.isEmpty,
              host.count <= 253,
              let first = host.first,
              first.isASCII && (first.isLetter || first.isNumber),
              host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }) else {
            return false
        }
        return true
    }

    static func sanitizeUserAgent(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Safarier/1.0" : cleaned
    }

    // MARK: - curl 参数构建与进程执行

    /// 构建经标准输入喂给 `/usr/bin/curl -K -` 的配置文件内容。
    ///
    /// 将订阅 URL（可能含查询参数 token 或认证凭据）与命令行参数彻底隔离，防止出现在进程列表中。
    static func buildCurlStdinConfig(url: URL) -> String? {
        let raw = url.absoluteString
        guard !raw.isEmpty,
              !raw.contains("\r"),
              !raw.contains("\n"),
              !raw.contains("\0") else {
            return nil
        }
        return "url = \"\(ProxyGeoResolver.curlEscape(raw))\"\n"
    }

    /// 构建单跳物理网卡直连 `/usr/bin/curl` 参数。
    ///
    /// - `-q` 置于首位以禁用 `~/.curlrc`；
    /// - 显式绑定 `--interface`、`--resolve` 与 `--noproxy "*"`；
    /// - 严禁传入 `-L` / `--location`（由 Swift 层逐跳做 SSRF 校验并控制最多 5 跳）；
    /// - 不传入 `-f` / `--fail`，以便保留 4xx/5xx 的状态码与响应头给上层判定；
    /// - 订阅目标 URL 仅经 `-K -` 标准输入传递，严禁出现在命令行参数中。
    static func buildCurlArguments(
        url: URL,
        host: String,
        port: UInt16,
        resolvedIP: String,
        interfaceName: String,
        userAgent: String,
        timeout: TimeInterval,
        maxBytes: Int,
        headersFilePath: String,
        bodyFilePath: String
    ) -> [String]? {
        let trimmedInterface = interfaceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedHost = RemoteURLSafety.normalizeHost(host)
        guard port > 0,
              maxBytes > 0,
              buildCurlStdinConfig(url: url) != nil,
              isValidPhysicalInterfaceName(trimmedInterface),
              !trimmedHost.isEmpty,
              isSafeDomainHostname(trimmedHost),
              let canonicalIP = validatePublicIPv4Address(resolvedIP),
              !headersFilePath.isEmpty,
              !bodyFilePath.isEmpty else {
            return nil
        }

        let safeMaxTime = timeout.isFinite ? max(0.1, timeout) : defaultTimeout
        let safeConnectTime = min(safeMaxTime, 10.0)
        let posixLocale = Locale(identifier: "en_US_POSIX")
        let connectTimeoutText = String(format: "%.2f", locale: posixLocale, safeConnectTime)
        let maxTimeText = String(format: "%.2f", locale: posixLocale, safeMaxTime)
        let safeUserAgent = sanitizeUserAgent(userAgent)

        return [
            "-q",
            "--globoff",
            "--ipv4",
            "--proto", "=http,https",
            "--proto-redir", "=http,https",
            "--interface", trimmedInterface,
            "--resolve", "\(trimmedHost):\(port):\(canonicalIP)",
            "--noproxy", "*",
            "--connect-timeout", connectTimeoutText,
            "--max-time", maxTimeText,
            "--max-filesize", String(maxBytes),
            "-A", safeUserAgent,
            "-D", headersFilePath,
            "-o", bodyFilePath,
            "-sS",
            "-K", "-",
        ]
    }

    static func createPrivateEmptyFile(at url: URL) throws {
        let fd = open(url.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            let code = errno
            throw PhysicalDirectHTTPSFetchError.curlLaunchFailed(
                L10n.text("无法创建私有临时文件（errno=%d）", code)
            )
        }
        _ = close(fd)
        _ = chmod(url.path, 0o600)
    }

    private static func executeSingleCurlHop(
        url: URL,
        host: String,
        port: UInt16,
        resolvedIP: String,
        interfaceName: String,
        userAgent: String,
        timeout: TimeInterval,
        maxBytes: Int,
        isCancelled: @escaping @Sendable () -> Bool
    ) throws -> CurlHopResult {
        if isCancelled() {
            throw CancellationError()
        }
        guard if_nametoindex(interfaceName) != 0 else {
            throw PhysicalDirectHTTPSFetchError.invalidInterfaceName(interfaceName)
        }

        let tempDir = try createPrivateTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let headersFile = tempDir.appendingPathComponent("headers.txt")
        let bodyFile = tempDir.appendingPathComponent("body.bin")
        try createPrivateEmptyFile(at: headersFile)
        try createPrivateEmptyFile(at: bodyFile)

        guard let stdinConfig = buildCurlStdinConfig(url: url),
              let arguments = buildCurlArguments(
                url: url,
                host: host,
                port: port,
                resolvedIP: resolvedIP,
                interfaceName: interfaceName,
                userAgent: userAgent,
                timeout: timeout,
                maxBytes: maxBytes,
                headersFilePath: headersFile.path,
                bodyFilePath: bodyFile.path
              ) else {
            throw PhysicalDirectHTTPSFetchError.invalidRequestConfiguration
        }

        let inputPipe = Pipe()
        let inputReadHandle = inputPipe.fileHandleForReading
        let inputWriteHandle = inputPipe.fileHandleForWriting
        var inputReadClosed = false
        var inputWriteClosed = false

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        process.arguments = arguments
        // 纯净环境：绝不继承宿主机 HTTP_PROXY / HTTPS_PROXY / ALL_PROXY / NO_PROXY。
        process.environment = ProxyGeoResolver.curlEnvironment
        process.standardInput = inputPipe
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        var processStarted = false
        var killedAndReaped = false
        func killAndReapImmediately() {
            guard processStarted, !killedAndReaped else { return }
            killedAndReaped = true
            let pid = process.processIdentifier
            if process.isRunning, pid > 0 {
                _ = Darwin.kill(pid, SIGKILL)
            }
            process.waitUntilExit()
        }

        defer {
            if !killedAndReaped {
                killAndReapImmediately()
            }
            if !inputWriteClosed { try? inputWriteHandle.close() }
            if !inputReadClosed { try? inputReadHandle.close() }
        }

        do {
            try process.run()
            processStarted = true
        } catch {
            throw PhysicalDirectHTTPSFetchError.curlLaunchFailed(error.localizedDescription)
        }
        inputReadClosed = true
        try? inputReadHandle.close()

        let wroteConfig = ProxyGeoResolver.writeConfig(Data(stdinConfig.utf8), to: inputWriteHandle)
        inputWriteClosed = true
        if !wroteConfig {
            killAndReapImmediately()
            if isCancelled() {
                throw CancellationError()
            }
            throw PhysicalDirectHTTPSFetchError.curlExecutionFailed(exitCode: process.terminationStatus)
        }

        let deadline = BoundedPipeSubprocessRunner.makeDeadline(timeout: max(0.1, timeout) + 0.5)
        while process.isRunning {
            if isCancelled() {
                killAndReapImmediately()
                throw CancellationError()
            }
            if BoundedPipeSubprocessRunner.remainingMilliseconds(until: deadline) == nil {
                killAndReapImmediately()
                throw PhysicalDirectHTTPSFetchError.curlTimedOut
            }
            if let bodySize = fileSizeBytes(atPath: bodyFile.path), bodySize > maxBytes {
                killAndReapImmediately()
                throw PhysicalDirectHTTPSFetchError.responseTooLarge(limit: maxBytes)
            }
            if let headerSize = fileSizeBytes(atPath: headersFile.path), headerSize > maxHeaderFileBytes {
                killAndReapImmediately()
                throw PhysicalDirectHTTPSFetchError.responseTooLarge(limit: maxBytes)
            }
            usleep(10_000)
        }

        process.waitUntilExit()
        killedAndReaped = true

        if isCancelled() {
            throw CancellationError()
        }

        if process.terminationReason != .exit || process.terminationStatus != 0 {
            let status = process.terminationStatus
            if process.terminationReason == .exit && status == 28 {
                throw PhysicalDirectHTTPSFetchError.curlTimedOut
            }
            if process.terminationReason == .exit && status == 63 {
                throw PhysicalDirectHTTPSFetchError.responseTooLarge(limit: maxBytes)
            }
            throw PhysicalDirectHTTPSFetchError.curlExecutionFailed(exitCode: status)
        }

        if let headerSize = fileSizeBytes(atPath: headersFile.path), headerSize > maxHeaderFileBytes {
            throw PhysicalDirectHTTPSFetchError.responseTooLarge(limit: maxBytes)
        }
        if let bodySize = fileSizeBytes(atPath: bodyFile.path), bodySize > maxBytes {
            throw PhysicalDirectHTTPSFetchError.responseTooLarge(limit: maxBytes)
        }

        guard let headerData = try? Data(contentsOf: headersFile),
              let parsedHeaders = parseHTTPResponseHeaders(headerData) else {
            throw PhysicalDirectHTTPSFetchError.invalidHTTPResponse
        }

        let bodyData: Data
        do {
            bodyData = try Data(contentsOf: bodyFile)
        } catch {
            throw PhysicalDirectHTTPSFetchError.responseBodyReadFailed(error.localizedDescription)
        }
        if bodyData.count > maxBytes {
            throw PhysicalDirectHTTPSFetchError.responseTooLarge(limit: maxBytes)
        }
        return CurlHopResult(
            statusCode: parsedHeaders.statusCode,
            headers: parsedHeaders.headers,
            bodyData: bodyData
        )
    }

    private static func createPrivateTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("safarier-physical-fetch-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            _ = Darwin.chmod(dir.path, mode_t(0o700))
            return dir
        } catch {
            throw PhysicalDirectHTTPSFetchError.curlLaunchFailed(error.localizedDescription)
        }
    }

    private static func fileSizeBytes(atPath path: String) -> Int? {
        var st = Darwin.stat()
        guard stat(path, &st) == 0 else { return nil }
        return Int(clamping: st.st_size)
    }

    private static func remainingSeconds(until deadline: UInt64) -> TimeInterval? {
        guard let ms = BoundedPipeSubprocessRunner.remainingMilliseconds(until: deadline) else {
            return nil
        }
        return TimeInterval(ms) / 1000.0
    }

    // MARK: - HTTP 响应头与正文解析

    /// 解析 `curl -D` 写入的 HTTP 响应头文本：
    /// 自动跳过 `100 Continue` 等中间响应头块，取最后一个 `HTTP/` 响应块并将响应头键统一转为小写。
    static func parseHTTPResponseHeaders(_ rawData: Data) -> (statusCode: Int, headers: [String: String])? {
        guard !rawData.isEmpty else { return nil }
        let rawText = String(data: rawData, encoding: .utf8)
            ?? String(data: rawData, encoding: .isoLatin1)
            ?? ""
        guard !rawText.isEmpty else { return nil }

        let normalized = rawText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let blocks = normalized
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard let finalBlock = blocks.last(where: { $0.uppercased().hasPrefix("HTTP/") }) else {
            return nil
        }

        let lines = finalBlock.components(separatedBy: "\n")
        guard let statusLine = lines.first else { return nil }
        let statusParts = statusLine.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard statusParts.count >= 2,
              statusParts[0].uppercased().hasPrefix("HTTP/"),
              let statusCode = Int(statusParts[1]),
              (100...599).contains(statusCode) else {
            return nil
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colonIndex = line.firstIndex(of: ":") else { continue }
            let key = line[..<colonIndex]
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            guard !key.isEmpty else { continue }
            let value = line[line.index(after: colonIndex)...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let existing = headers[key], key != "location" {
                headers[key] = "\(existing), \(value)"
            } else {
                headers[key] = value
            }
        }

        return (statusCode: statusCode, headers: headers)
    }

    /// 优先按 UTF-8 解码响应正文；若含非 UTF-8 字节则安全回退 ISO-Latin-1，避免解码崩溃。
    static func decodeResponseText(_ data: Data) -> String? {
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        return String(data: data, encoding: .isoLatin1)
    }
}
