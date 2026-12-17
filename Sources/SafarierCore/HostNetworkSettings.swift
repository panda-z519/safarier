import Foundation

/// 宿主机开启 VPN / TUN 时的工作区级全局流量策略。
public enum HostVPNPolicy: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    /// 检测到活跃 TUN 时，代理出站与节点测速默认绑定物理网卡与物理直连 DNS，防止二次套娃。
    case bypassWhenTunnelActive = "bypass_when_tunnel_active"
    /// 允许代理出站与节点测速经由宿主机当前 VPN / TUN 中转（用于必须依托企业内网或宿主机隧道的场景）。
    case allowRelay = "allow_relay"

    public var allowsHostVPNRelay: Bool {
        self == .allowRelay
    }
}

/// 工作区级网络设置，持久保存在 `<workspace>/network-settings.json`。
public struct HostNetworkSettings: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    public var hostVPNPolicy: HostVPNPolicy

    public init(
        version: Int = HostNetworkSettings.currentVersion,
        hostVPNPolicy: HostVPNPolicy = .bypassWhenTunnelActive
    ) {
        self.version = version
        self.hostVPNPolicy = hostVPNPolicy
    }

    enum CodingKeys: String, CodingKey {
        case version
        case hostVPNPolicy
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedVersion = try container.decodeIfPresent(Int.self, forKey: .version) ?? Self.currentVersion
        guard decodedVersion <= Self.currentVersion else {
            throw HostNetworkSettingsStoreError.unsupportedVersion(decodedVersion)
        }
        self.version = decodedVersion
        self.hostVPNPolicy = try container.decodeIfPresent(HostVPNPolicy.self, forKey: .hostVPNPolicy)
            ?? .bypassWhenTunnelActive
    }
}

public enum HostNetworkSettingsStoreError: Error, Equatable, LocalizedError {
    case unsupportedVersion(Int)

    public var errorDescription: String? {
        switch self {
        case .unsupportedVersion(let version):
            return L10n.text("网络配置文件版本过新（v%lld），当前版本无法安全读取。", version)
        }
    }
}

/// 工作区级宿主机网络策略存储：跨进程共享文件锁 + `0600` 原子写入，缺失默认向后兼容，损坏绝不静默覆盖。
public final class HostNetworkSettingsStore: @unchecked Sendable {
    public let workspaceRoot: URL
    public let fileURL: URL
    public let lockURL: URL
    private let fileManager: FileManager
    private let fileLock: AdvisoryFileLock

    public init(workspaceRoot: URL, fileManager: FileManager = .default) {
        self.workspaceRoot = workspaceRoot
        self.fileURL = workspaceRoot.appendingPathComponent("network-settings.json", isDirectory: false)
        self.lockURL = workspaceRoot.appendingPathComponent("network-settings.lock", isDirectory: false)
        self.fileManager = fileManager
        self.fileLock = AdvisoryFileLock(lockURL: self.lockURL, fileManager: fileManager)
    }

    /// 严格读取配置：文件不存在时返回默认值；文件损坏或版本不支持时显式抛错。
    public func load() throws -> HostNetworkSettings {
        try fileLock.withLock(exclusive: false, createIfMissing: false) {
            try loadUnlocked()
        }
    }

    /// 尽力读取配置（适合只读 UI 展示与非致命状态回退）；损坏或无法加锁时回退默认值而不写盘。
    public func loadBestEffort() -> HostNetworkSettings {
        (try? load()) ?? HostNetworkSettings()
    }

    /// 原子保存配置（确保目录 `0700`、文件 `0600`）。
    public func save(_ settings: HostNetworkSettings) throws {
        try fileLock.withLock(exclusive: true, createIfMissing: true) {
            try saveUnlocked(settings)
        }
    }

    /// 事务性修改并保存宿主机 VPN 策略。
    @discardableResult
    public func setHostVPNPolicy(_ policy: HostVPNPolicy) throws -> HostNetworkSettings {
        try fileLock.withLock(exclusive: true, createIfMissing: true) {
            var current = try loadUnlocked()
            current.version = HostNetworkSettings.currentVersion
            current.hostVPNPolicy = policy
            try saveUnlocked(current)
            return current
        }
    }

    private func loadUnlocked() throws -> HostNetworkSettings {
        do {
            let data = try Data(contentsOf: fileURL)
            return try JSONDecoder().decode(HostNetworkSettings.self, from: data)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return HostNetworkSettings()
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            return HostNetworkSettings()
        }
    }

    private func saveUnlocked(_ settings: HostNetworkSettings) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(settings)
        try FileSystemSecurity.writePrivateAtomically(data, to: fileURL, fileManager: fileManager)
    }
}
