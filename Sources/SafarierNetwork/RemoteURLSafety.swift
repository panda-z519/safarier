import Foundation
import Darwin
import SafarierCore

/// 远端 URL 协议与 SSRF / DNS Rebinding 安全校验器。
public enum RemoteURLSafety {
    /// 主机名解析函数：返回解析出的全部 IPv4 / IPv6 文本地址（可由测试注入桩实现）。
    public typealias HostResolver = @Sendable (_ host: String) async throws -> [String]

    /// 宿主机 TUN Fake-IP 场景下的域名真实公网归属复核函数：
    /// 仅当确认存在活跃 TUN 且经物理网卡真实 DNS 解析得到非空且全部为合法公网地址时返回 `true`。
    public typealias FakeIPDomainVerifier = @Sendable (_ host: String) -> Bool

    /// 校验远端 URL 协议与主机名，拦截非 http/https 协议以及本地、回环、私网、CGNAT、Fake-IP、组播与保留网段。
    public static func validateRemoteURL(_ url: URL) throws {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw ProxyRemoteTextFetchError.invalidURLScheme(url.scheme ?? "")
        }
        guard let rawHost = url.host, !rawHost.isEmpty else {
            throw ProxyRemoteTextFetchError.missingHost
        }
        let normalizedHost = normalizeHost(rawHost)
        guard !normalizedHost.isEmpty else {
            throw ProxyRemoteTextFetchError.missingHost
        }
        if isForbiddenHostname(normalizedHost) || classifyIPAddress(normalizedHost) == true {
            throw ProxyRemoteTextFetchError.forbiddenHost(rawHost)
        }
    }

    /// 仅用于无代理直连路径的 DNS Rebinding 防护：先校验 URL，再解析域名并确认全部 IP 均不在禁止网段。
    /// 当非字面量域名经系统解析的全部结果均命中 `198.18.0.0/15`（TUN Fake-IP）时，
    /// 会通过 `fakeIPVerifier` 复核宿主机活跃 TUN 与物理网卡真实 DNS 解析结果，确认全为合法公网地址后放行；
    /// 代理路径严禁调用本方法（应严格由 `socks5h` / HTTP 代理在远端解析，防止本地 DNS 泄露）。
    public static func validateResolvedHostForDirectConnection(
        _ url: URL,
        resolver: @escaping HostResolver = systemHostResolver,
        fakeIPVerifier: FakeIPDomainVerifier? = nil
    ) async throws {
        try validateRemoteURL(url)
        guard let rawHost = url.host else { throw ProxyRemoteTextFetchError.missingHost }
        let normalizedHost = normalizeHost(rawHost)
        // 字面量 IP 已在 validateRemoteURL 完成网段校验，绝不重复触发 DNS 解析或 Fake-IP 复核。
        if classifyIPAddress(normalizedHost) != nil { return }

        try Task.checkCancellation()
        let addresses = try await resolver(normalizedHost)
        guard !addresses.isEmpty else { throw URLError(.cannotFindHost) }

        let normalizedAddresses = addresses.map(normalizeHost)
        // 全部解析地址均为合法公网 IP 时直接放行。
        guard normalizedAddresses.contains(where: isForbiddenAddress) else { return }

        // 仅当全部系统解析结果都落在 Fake-IP 网段（198.18.0.0/15）时，才触发物理网卡真实 DNS 复核；
        // 混合 Fake-IP 与私网/回环/非法文本等情况一律按 Fail-Closed 立即拒绝。
        if normalizedAddresses.allSatisfy(LocalNetworkInterfaceResolver.isFakeIPAddress) {
            try Task.checkCancellation()
            let verified = await CooperativePoolOffloader.run(on: CooperativePoolOffloader.userInitiatedQueue) { isCancelled in
                if isCancelled() { return false }
                if let fakeIPVerifier {
                    return fakeIPVerifier(normalizedHost)
                }
                return verifyFakeIPDomain(normalizedHost, isCancelled: isCancelled)
            }
            try Task.checkCancellation()
            if verified { return }
        }

        throw ProxyRemoteTextFetchError.forbiddenHost(rawHost)
    }

    /// 默认 Fake-IP 域名复核器：仅当宿主机存在活跃虚拟隧道，且经在线主物理网卡真实 UDP DNS
    /// 解析出的 A 记录列表非空且全部为合法公网地址时返回 `true`；其余情况严格 Fail-Closed 返回 `false`。
    public static let defaultVerifyFakeIPDomain: FakeIPDomainVerifier = { host in
        verifyFakeIPDomain(host)
    }

    /// 可注入网络快照与物理 DNS 解析器的 Fake-IP 域名复核核心逻辑（供默认实现与离线单测共用）。
    static func verifyFakeIPDomain(
        _ host: String,
        isCancelled: @escaping @Sendable () -> Bool = { Task.isCancelled },
        snapshotProvider: HostNetworkUnderlayResolver.SnapshotProvider = {
            LocalNetworkInterfaceResolver.captureCurrentSnapshot()
        },
        physicalResolver: ((_ host: String, _ snapshot: NetworkStateSnapshot) -> PhysicalDNSLookupResult?)? = nil
    ) -> Bool {
        if isCancelled() { return false }
        let normalized = normalizeHost(host)
        guard !normalized.isEmpty,
              !isForbiddenHostname(normalized),
              classifyIPAddress(normalized) == nil else {
            return false
        }

        let snapshot = snapshotProvider()
        guard !isCancelled(), snapshot.hasActiveTunnel else {
            return false
        }

        let resolved: PhysicalDNSLookupResult?
        if let physicalResolver {
            resolved = physicalResolver(normalized, snapshot)
        } else {
            resolved = HostNetworkUnderlayResolver.resolvePhysicalARecords(
                for: normalized,
                snapshot: snapshot,
                isCancelled: isCancelled
            )
        }
        guard !isCancelled(),
              let result = resolved,
              !result.addresses.isEmpty else {
            return false
        }

        // 真实物理 DNS 返回任意禁止地址（私网/回环/CGNAT/链路本地/Fake-IP/无法识别文本）均严格拒绝。
        return !result.addresses.contains(where: isForbiddenAddress)
    }

    /// 判断单个已解析 IP 文本是否命中禁止网段或无法识别（Fail-Closed：非合法公网 IP 一律返回 `true`）。
    public static func isForbiddenAddress(_ rawAddress: String) -> Bool {
        classifyIPAddress(normalizeHost(rawAddress)) != false
    }

    /// 默认主机名解析器：在后台队列调用 POSIX `getaddrinfo`，避免阻塞 Swift 并发协作线程池。
    public static let systemHostResolver: HostResolver = { host in
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: resolveHostAddressesSync(host))
            }
        }
    }

    private static func resolveHostAddressesSync(_ host: String) -> Result<[String], Error> {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &list) == 0, let first = list else {
            return .failure(URLError(.cannotFindHost))
        }
        defer { freeaddrinfo(first) }

        var results: [String] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ai_next }
            guard let sa = current.pointee.ai_addr else { continue }
            if let ip = formatSocketAddress(sa, family: current.pointee.ai_family) {
                results.append(ip)
            }
        }
        return .success(results)
    }

    private static func formatSocketAddress(_ sa: UnsafePointer<sockaddr>, family: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        if family == AF_INET {
            var addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            return inet_ntop(AF_INET, &addr, &buffer, socklen_t(buffer.count)).map { _ in String(cString: buffer) }
        }
        if family == AF_INET6 {
            var addr6 = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
            return inet_ntop(AF_INET6, &addr6, &buffer, socklen_t(buffer.count)).map { _ in String(cString: buffer) }
        }
        return nil
    }

    // MARK: - 主机名与 IP 网段规则

    static func normalizeHost(_ rawHost: String) -> String {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        // 去除 IPv6 作用域后缀（如 `fe80::1%en0` 或 URL 编码的 `fe80::1%25en0`）。
        if let percent = host.firstIndex(of: "%") { host = String(host[..<percent]) }
        while host.hasSuffix(".") { host.removeLast() }
        return host
    }

    static func isForbiddenHostname(_ host: String) -> Bool {
        host == "localhost" || host.hasSuffix(".localhost")
            || host == "local" || host.hasSuffix(".local")
            || host == "home.arpa" || host.hasSuffix(".home.arpa")
            || host == "localhost.localdomain"
    }

    /// 识别字面量 IP 并判定是否命中禁止网段：`true` 为禁止、`false` 为允许的公网 IP、`nil` 表示非 IP 字面量。
    private static func classifyIPAddress(_ normalizedHost: String) -> Bool? {
        let ipv4Candidates = parseIPv4Addresses(normalizedHost)
        if !ipv4Candidates.isEmpty { return ipv4Candidates.contains(where: isForbiddenIPv4) }
        if let ipv6Bytes = parseIPv6Address(normalizedHost) { return isForbiddenIPv6(ipv6Bytes) }
        return nil
    }

    /// 同时用 `inet_aton`（识别八进制/十六进制/简写 IPv4，如 `0177.0.0.1`、`127.1`、`0x7f000001`）
    /// 与 `inet_pton` 解析，消除 Darwin 平台前导零解析差异导致的 SSRF 绕过。
    static func parseIPv4Addresses(_ host: String) -> [UInt32] {
        var results: [UInt32] = []
        var addr = in_addr()
        if !host.isEmpty,
           host.allSatisfy({ $0.isASCII && ($0.isHexDigit || $0 == "." || $0 == "x" || $0 == "X") }),
           inet_aton(host, &addr) == 1 {
            results.append(UInt32(bigEndian: addr.s_addr))
        }
        var ptonAddr = in_addr()
        if inet_pton(AF_INET, host, &ptonAddr) == 1 {
            let value = UInt32(bigEndian: ptonAddr.s_addr)
            if !results.contains(value) { results.append(value) }
        }
        return results
    }

    static func isForbiddenIPv4(_ address: UInt32) -> Bool {
        let o1 = (address >> 24) & 0xFF
        let o2 = (address >> 16) & 0xFF
        return o1 == 0                                  // 0.0.0.0/8（未指定/本网络）
            || o1 == 10                                 // 10.0.0.0/8（RFC 1918 私网）
            || (o1 == 100 && (64...127).contains(o2))   // 100.64.0.0/10（CGNAT / RFC 6598）
            || o1 == 127                                // 127.0.0.0/8（回环）
            || (o1 == 169 && o2 == 254)                 // 169.254.0.0/16（链路本地 / 云元数据）
            || (o1 == 172 && (16...31).contains(o2))    // 172.16.0.0/12（RFC 1918 私网）
            || (o1 == 192 && o2 == 168)                 // 192.168.0.0/16（RFC 1918 私网）
            || (o1 == 198 && (o2 == 18 || o2 == 19))    // 198.18.0.0/15（基准测试 / TUN Fake-IP）
            || (o1 >= 224 && o1 <= 239)                 // 224.0.0.0/4（组播）
            || o1 >= 240                                // 240.0.0.0/4（保留与 255.255.255.255 广播）
    }

    static func parseIPv6Address(_ host: String) -> [UInt8]? {
        var addr6 = in6_addr()
        guard inet_pton(AF_INET6, host, &addr6) == 1 else { return nil }
        return withUnsafeBytes(of: &addr6) { Array($0) }
    }

    static func isForbiddenIPv6(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return true }
        if bytes.allSatisfy({ $0 == 0 })                                      // ::（未指定）
            || (bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1)      // ::1（回环）
            || (bytes[0] & 0xFE) == 0xFC                                      // fc00::/7（ULA）
            || (bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80)                // fe80::/10（链路本地）
            || bytes[0] == 0xFF {                                             // ff00::/8（组播）
            return true
        }
        // RFC 8215 本地用途 NAT64 前缀 `64:ff9b:1::/48`
        if bytes[0..<6].elementsEqual([0x00, 0x64, 0xFF, 0x9B, 0x00, 0x01]) { return true }

        // IPv4 映射 `::ffff:0:0/96`、兼容 `::a.b.c.d` 与 NAT64 `64:ff9b::/96`：检查内嵌 IPv4
        let isMapped = bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF
        let isCompatible = bytes[0..<12].allSatisfy({ $0 == 0 })
        let isNAT64 = bytes[0..<4].elementsEqual([0x00, 0x64, 0xFF, 0x9B]) && bytes[4..<12].allSatisfy({ $0 == 0 })
        if isMapped || isCompatible || isNAT64 {
            let embedded = (UInt32(bytes[12]) << 24) | (UInt32(bytes[13]) << 16)
                | (UInt32(bytes[14]) << 8) | UInt32(bytes[15])
            return isForbiddenIPv4(embedded)
        }
        return false
    }
}
