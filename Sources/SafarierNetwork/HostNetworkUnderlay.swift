import Darwin
import Foundation
import os
import SafarierCore

/// 传给 `sing-box` 的物理网卡与直连 DNS 底座参数。
public struct SingboxUnderlay: Equatable, Hashable, Sendable {
    public let interfaceName: String
    public let dnsServer: String
    public let displayName: String?
    public let serviceID: String?

    public init(
        interfaceName: String,
        dnsServer: String,
        displayName: String? = nil,
        serviceID: String? = nil
    ) {
        self.interfaceName = interfaceName
        self.dnsServer = dnsServer
        self.displayName = displayName
        self.serviceID = serviceID
    }
}

/// 不绑定物理网卡时的显式原因，用于日志、探针与单测断言。
public enum HostNetworkUnderlayPassthroughReason: String, Equatable, Sendable {
    case policyAllowsRelay = "policy_allows_relay"
    case noActiveTunnel = "no_active_tunnel"
    case allTargetHostsExempt = "all_target_hosts_exempt"
    case protocolUnsupported = "protocol_unsupported"
}

/// 统一宿主机 VPN / TUN 防套娃决策结果。
public enum HostNetworkUnderlayDecision: Equatable, Sendable {
    case passthrough(reason: HostNetworkUnderlayPassthroughReason)
    case bindPhysical(SingboxUnderlay)

    public var underlay: SingboxUnderlay? {
        if case .bindPhysical(let value) = self {
            return value
        }
        return nil
    }

    public var isBypassingHostVPN: Bool {
        underlay != nil
    }
}

/// 经物理网卡直连 UDP DNS 查询域名的结果（保留原始 A 记录，不做静默过滤，便于调用方按需做 SSRF/公网校验）。
public struct PhysicalDNSLookupResult: Equatable, Sendable {
    public let interfaceName: String
    public let dnsServer: String
    public let addresses: [String]

    public init(interfaceName: String, dnsServer: String, addresses: [String]) {
        self.interfaceName = interfaceName
        self.dnsServer = dnsServer
        self.addresses = addresses
    }
}

/// 全应用宿主机 VPN / TUN 底座决策与物理网卡 DNS 缓存唯一真源。
///
/// 规则：
/// 1. 策略为 `.allowRelay` → 直接放行（不触发网卡探测）；
/// 2. 未检测到活跃 TUN（`hasActiveTunnel == false`）→ 直接放行（零额外探活延迟）；
/// 3. 目标主机列表非空且全部为回环/私网/局域网地址 → 自动豁免（避免 `IP_BOUND_IF` 绑物理网卡阻断本地服务）；
/// 4. 检测到活跃 TUN 且存在公网目标 → 选取在线主物理网卡，无可用物理网卡时严格 Fail-Closed 抛出 `LocalNetworkDirectError.noPhysicalInterface`；
/// 5. 按网卡指纹对探活选中的 DNS 缓存 15 秒，避免高频测速与连续启窗重复等待 450ms UDP 探活。
public enum HostNetworkUnderlayResolver {
    public static let cacheTTL: TimeInterval = 15

    public typealias SnapshotProvider = @Sendable () -> NetworkStateSnapshot
    public typealias DNSSelector = @Sendable (
        _ candidates: [String],
        _ interfaceName: String
    ) throws -> LocalNetworkDNSSelection

    private struct InterfaceFingerprint: Equatable, Hashable, Sendable {
        let serviceID: String
        let interfaceName: String
        let primaryIPv4: String?
        let validRouter: String?
        let dnsServers: [String]
        let preferOverseasFallback: Bool
    }

    private struct CacheEntry: Sendable {
        let fingerprint: InterfaceFingerprint
        let underlay: SingboxUnderlay
        let expiresAt: Date
    }

    private static let cacheLock = OSAllocatedUnfairLock<CacheEntry?>(initialState: nil)

    /// 清除内存中的物理网卡 DNS 缓存（供单元测试或网络切换后主动失效使用）。
    public static func resetCache() {
        cacheLock.withLock { $0 = nil }
    }

    /// 评估当前是否应为本次代理出站/测速绑定物理网卡底座。
    public static func resolve(
        policy: HostVPNPolicy,
        targetHosts: [String] = [],
        preferOverseasFallback: Bool = false,
        useCache: Bool = true,
        snapshotProvider: SnapshotProvider = { LocalNetworkInterfaceResolver.captureCurrentSnapshot() },
        dnsSelector: DNSSelector? = nil,
        now: () -> Date = Date.init
    ) throws -> HostNetworkUnderlayDecision {
        if policy == .allowRelay {
            return .passthrough(reason: .policyAllowsRelay)
        }

        let snapshot = snapshotProvider()
        return try resolve(
            policy: policy,
            snapshot: snapshot,
            targetHosts: targetHosts,
            preferOverseasFallback: preferOverseasFallback,
            useCache: useCache,
            dnsSelector: dnsSelector,
            now: now
        )
    }

    /// 基于已有网络快照评估物理网卡底座决策（避免同一操作内重复抓取 `SCDynamicStore`）。
    public static func resolve(
        policy: HostVPNPolicy,
        snapshot: NetworkStateSnapshot,
        targetHosts: [String] = [],
        preferOverseasFallback: Bool = false,
        useCache: Bool = true,
        dnsSelector: DNSSelector? = nil,
        now: () -> Date = Date.init
    ) throws -> HostNetworkUnderlayDecision {
        if policy == .allowRelay {
            return .passthrough(reason: .policyAllowsRelay)
        }
        guard snapshot.hasActiveTunnel else {
            return .passthrough(reason: .noActiveTunnel)
        }

        let nonEmptyHosts = targetHosts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !nonEmptyHosts.isEmpty, nonEmptyHosts.allSatisfy(shouldExemptHost) {
            return .passthrough(reason: .allTargetHostsExempt)
        }

        let underlay = try resolvePhysicalUnderlay(
            from: snapshot,
            preferOverseasFallback: preferOverseasFallback,
            useCache: useCache,
            dnsSelector: dnsSelector,
            now: now
        )
        return .bindPhysical(underlay)
    }

    /// 直接从快照解析当前在线主物理网卡与可用直连 DNS（供订阅物理直连与 Fake-IP 复核等强制走物理网卡的路径复用）。
    public static func resolvePhysicalUnderlay(
        from snapshot: NetworkStateSnapshot,
        preferOverseasFallback: Bool = false,
        useCache: Bool = true,
        dnsSelector: DNSSelector? = nil,
        now: () -> Date = Date.init
    ) throws -> SingboxUnderlay {
        let target = try LocalNetworkInterfaceResolver.resolve(
            from: snapshot,
            pinned: nil,
            preferOverseasFallback: preferOverseasFallback
        )
        guard let service = snapshot.primaryOnlinePhysicalService else {
            throw LocalNetworkDirectError.noPhysicalInterface
        }

        let fingerprint = InterfaceFingerprint(
            serviceID: service.id,
            interfaceName: service.interfaceName,
            primaryIPv4: service.primaryIPv4,
            validRouter: service.validRouter,
            dnsServers: service.dnsServers,
            preferOverseasFallback: preferOverseasFallback
        )
        let currentTime = now()

        if useCache, let cached = cacheLock.withLock({ entry -> SingboxUnderlay? in
            guard let entry, entry.fingerprint == fingerprint, entry.expiresAt > currentTime else {
                return nil
            }
            return entry.underlay
        }) {
            return cached
        }

        let selectDNS = dnsSelector ?? { candidates, interfaceName in
            try LocalNetworkDNSProber.selectActiveDNS(
                candidates: candidates,
                interfaceName: interfaceName
            )
        }
        let selection = try selectDNS(target.candidateDNSServers, target.interfaceName)
        let underlay = SingboxUnderlay(
            interfaceName: target.interfaceName,
            dnsServer: selection.server,
            displayName: target.displayName,
            serviceID: target.serviceID
        )

        if useCache {
            let entry = CacheEntry(
                fingerprint: fingerprint,
                underlay: underlay,
                expiresAt: currentTime.addingTimeInterval(cacheTTL)
            )
            cacheLock.withLock { $0 = entry }
        }
        return underlay
    }

    /// 经当前在线主物理网卡与直连 DNS 执行标准 UDP `A` 记录解析（按已探活 DNS 优先，失败自动顺延候选 DNS）。
    /// 返回的 `addresses` 保持原始解析结果，由调用方决定做公网过滤或 SSRF 校验。
    public static func resolvePhysicalARecords(
        for host: String,
        snapshot: NetworkStateSnapshot? = nil,
        preferOverseasFallback: Bool = false,
        dnsTimeout: TimeInterval = LocalNetworkExitIPProber.defaultDNSTimeout,
        isCancelled: @escaping @Sendable () -> Bool = { Task.isCancelled },
        dnsSelector: DNSSelector? = nil,
        dnsLookup: LocalNetworkExitIPProber.DNSARecordLookup? = nil
    ) -> PhysicalDNSLookupResult? {
        let trimmedHost = normalizedHost(host)
        guard !trimmedHost.isEmpty else { return nil }
        if isCancelled() { return nil }

        let currentSnapshot = snapshot ?? LocalNetworkInterfaceResolver.captureCurrentSnapshot()
        guard let service = currentSnapshot.primaryOnlinePhysicalService else { return nil }

        var candidates = LocalNetworkInterfaceResolver.candidateDNSServers(
            for: service,
            preferOverseasFallback: preferOverseasFallback
        )
        if let activeUnderlay = try? resolvePhysicalUnderlay(
            from: currentSnapshot,
            preferOverseasFallback: preferOverseasFallback,
            dnsSelector: dnsSelector
        ), activeUnderlay.interfaceName == service.interfaceName {
            candidates.removeAll { $0 == activeUnderlay.dnsServer }
            candidates.insert(activeUnderlay.dnsServer, at: 0)
        }
        guard !candidates.isEmpty else { return nil }

        let lookup: LocalNetworkExitIPProber.DNSARecordLookup = dnsLookup ?? { host, dnsServer, interfaceName, timeout in
            LocalNetworkExitIPProber.queryARecordsUDP(
                host: host,
                dnsServer: dnsServer,
                interfaceName: interfaceName,
                timeout: timeout,
                isCancelled: isCancelled
            )
        }

        for server in candidates {
            if isCancelled() { return nil }
            let addresses = lookup(trimmedHost, server, service.interfaceName, dnsTimeout)
            if !addresses.isEmpty {
                return PhysicalDNSLookupResult(
                    interfaceName: service.interfaceName,
                    dnsServer: server,
                    addresses: addresses
                )
            }
        }
        return nil
    }

    // MARK: - 主机豁免与字面量 IP 判断

    /// 规范化主机名：去空白、去 IPv6 方括号、去末尾根域点并转小写。
    public static func normalizedHost(_ rawHost: String) -> String {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).withoutIPv6Brackets
        while host.hasSuffix(".") {
            host.removeLast()
        }
        return host.lowercased()
    }

    /// 判断目标地址是否为字面量 IPv4 / IPv6（用于区分是否需要注入 `domain_resolver`）。
    public static func isLiteralIPAddress(_ rawHost: String) -> Bool {
        let host = normalizedHost(rawHost)
        guard !host.isEmpty else { return false }
        let ipWithoutZone = host.split(separator: "%", maxSplits: 1).first.map(String.init) ?? host
        var addr4 = in_addr()
        if inet_pton(AF_INET, ipWithoutZone, &addr4) == 1 { return true }
        var addr6 = in6_addr()
        return inet_pton(AF_INET6, ipWithoutZone, &addr6) == 1
    }

    /// 判断目标主机是否属于回环、RFC 1918 私网、CGNAT、IPv6 ULA、链路本地或本地域名（`.local`/`.localhost`）。
    /// 此类主机必须豁免物理网卡 `bind_interface` 绑定，防止 macOS `IP_BOUND_IF` 导致本地或局域网代理/测试不可达。
    public static func shouldExemptHost(_ rawHost: String) -> Bool {
        let host = normalizedHost(rawHost)
        guard !host.isEmpty else { return false }

        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") {
            return true
        }

        let ipWithoutZone = host.split(separator: "%", maxSplits: 1).first.map(String.init) ?? host

        var addr4 = in_addr()
        if inet_pton(AF_INET, ipWithoutZone, &addr4) == 1 {
            return isExemptIPv4(UInt32(bigEndian: addr4.s_addr))
        }

        var addr6 = in6_addr()
        if inet_pton(AF_INET6, ipWithoutZone, &addr6) == 1 {
            return isExemptIPv6(addr6)
        }

        return false
    }

    private static func isExemptIPv4(_ hostOrder: UInt32) -> Bool {
        let b1 = (hostOrder >> 24) & 0xFF
        let b2 = (hostOrder >> 16) & 0xFF
        if b1 == 0 { return true }                              // 0.0.0.0/8 未指定
        if b1 == 10 { return true }                             // 10.0.0.0/8 RFC 1918
        if b1 == 100 && (64...127).contains(b2) { return true } // 100.64.0.0/10 CGNAT
        if b1 == 127 { return true }                            // 127.0.0.0/8 回环
        if b1 == 169 && b2 == 254 { return true }               // 169.254.0.0/16 链路本地
        if b1 == 172 && (16...31).contains(b2) { return true }  // 172.16.0.0/12 RFC 1918
        if b1 == 192 && b2 == 168 { return true }               // 192.168.0.0/16 RFC 1918
        return false
    }

    private static func isExemptIPv6(_ addr6: in6_addr) -> Bool {
        let bytes = withUnsafeBytes(of: addr6) { Array($0) }
        guard bytes.count == 16 else { return false }
        let isUnspecified = bytes.allSatisfy { $0 == 0 }
        let isLoopback = bytes.dropLast().allSatisfy { $0 == 0 } && bytes[15] == 1
        let isLinkLocal = bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80
        let isULA = (bytes[0] & 0xFE) == 0xFC
        if isUnspecified || isLoopback || isLinkLocal || isULA {
            return true
        }
        // 处理 IPv4-mapped IPv6（::ffff:a.b.c.d）
        let isIPv4Mapped = bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF
        if isIPv4Mapped {
            let v4 = (UInt32(bytes[12]) << 24)
                | (UInt32(bytes[13]) << 16)
                | (UInt32(bytes[14]) << 8)
                | UInt32(bytes[15])
            return isExemptIPv4(v4)
        }
        return false
    }
}
