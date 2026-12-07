import Foundation

/// 原生 Safari `Userscripts` 单脚本启停状态的只读探测结果。
public enum NativeSafariUserscriptsAuthStatus: String, Codable, Equatable, Sendable {
    /// 已成功读取原生 Safari Userscripts 配置（脚本目录同级清单或原生容器配置）
    case synced
    /// 检测到原版容器但受 macOS 沙盒保护，需要用户通过标准目录选择器授权
    case permissionRequired
    /// 本机未检测到原版 Userscripts 状态配置
    case notAvailable
}

/// 原生 Safari `Userscripts` 的只读状态快照（纯 Foundation 值类型）。
public struct NativeSafariUserscriptsState: Equatable, Sendable {
    public let status: NativeSafariUserscriptsAuthStatus
    public let disabledFilenames: Set<String>
    public let sourceDescription: String?
    public let suggestedAuthorizationDirectory: URL?

    public static let notAvailable = NativeSafariUserscriptsState(
        status: .notAvailable,
        disabledFilenames: [],
        sourceDescription: nil,
        suggestedAuthorizationDirectory: nil
    )

    public init(
        status: NativeSafariUserscriptsAuthStatus,
        disabledFilenames: Set<String> = [],
        sourceDescription: String? = nil,
        suggestedAuthorizationDirectory: URL? = nil
    ) {
        self.status = status
        self.disabledFilenames = disabledFilenames
        self.sourceDescription = sourceDescription
        self.suggestedAuthorizationDirectory = suggestedAuthorizationDirectory
    }

    /// 当原生状态已同步时，返回指定脚本在原生 Safari 中的启用态；未同步时返回 `nil`。
    public func isEnabledInNativeSafari(_ filename: String) -> Bool? {
        guard status == .synced else { return nil }
        return !disabledFilenames.contains(filename)
    }
}

/// 单条 Userscripts 脚本在 Safarier 内的全局默认策略。
public enum UserscriptsGlobalScriptPolicy: String, Codable, Equatable, CaseIterable, Sendable {
    /// 跟随原生 Safari Userscripts 的当前启停状态（默认）
    case followNativeSafari
    /// 全局默认启用（覆盖原生 Safari 状态）
    case forceEnabled
    /// 全局默认禁用（覆盖原生 Safari 状态）
    case forceDisabled
}

/// 单条脚本在指定环境下的实际生效来源（供 UI 精准展示来源微标与「恢复继承」按钮）。
public enum UserscriptsScriptEffectiveSource: Equatable, Sendable {
    case allowlistEnabled
    case allowlistDisabled
    case profileOverrideEnabled
    case profileOverrideDisabled
    case globalForcedEnabled
    case globalForcedDisabled
    case nativeSafariEnabled
    case nativeSafariDisabled
    case nativeSafariFallbackEnabled

    public var isEnabled: Bool {
        switch self {
        case .allowlistEnabled, .profileOverrideEnabled, .globalForcedEnabled, .nativeSafariEnabled, .nativeSafariFallbackEnabled:
            return true
        case .allowlistDisabled, .profileOverrideDisabled, .globalForcedDisabled, .nativeSafariDisabled:
            return false
        }
    }

    public var isProfileOverride: Bool {
        switch self {
        case .profileOverrideEnabled, .profileOverrideDisabled:
            return true
        default:
            return false
        }
    }
}

/// 单个浏览器环境的 Userscripts 脚本启用策略模式。
public enum UserscriptsProfileMode: String, Codable, Equatable, Sendable {
    /// 继承全局/原生脚本启用状态，允许按单脚本进行启用/禁用覆盖。
    case inheritGlobal
    /// 仅白名单模式：仅启用该环境明确勾选的脚本，新安装的脚本不会自动启用。
    case allowlistOnly
}

/// 单个浏览器环境的 Userscripts 脚本与开关覆盖配置。
public struct UserscriptsProfileScriptConfig: Codable, Equatable, Sendable {
    public var mode: UserscriptsProfileMode
    public var enabledFilenames: [String]
    public var disabledFilenames: [String]
    public var isActiveOverride: Bool?
    public var blacklistOverride: [String]?

    private enum CodingKeys: String, CodingKey {
        case mode
        case enabledFilenames
        case disabledFilenames
        case isActiveOverride
        case blacklistOverride
    }

    public init(
        mode: UserscriptsProfileMode = .inheritGlobal,
        enabledFilenames: [String] = [],
        disabledFilenames: [String] = [],
        isActiveOverride: Bool? = nil,
        blacklistOverride: [String]? = nil
    ) {
        self.mode = mode
        self.enabledFilenames = enabledFilenames
        self.disabledFilenames = disabledFilenames
        self.isActiveOverride = isActiveOverride
        self.blacklistOverride = blacklistOverride
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.mode = try container.decodeIfPresent(UserscriptsProfileMode.self, forKey: .mode) ?? .inheritGlobal
        self.enabledFilenames = try container.decodeIfPresent([String].self, forKey: .enabledFilenames) ?? []
        self.disabledFilenames = try container.decodeIfPresent([String].self, forKey: .disabledFilenames) ?? []
        self.isActiveOverride = try container.decodeIfPresent(Bool.self, forKey: .isActiveOverride)
        self.blacklistOverride = try container.decodeIfPresent([String].self, forKey: .blacklistOverride)
    }
}

/// Userscripts 兼容原生消息宿主的持久化配置（支持原生 Safari 基准 → 全局三态默认 → 单环境继承覆写/白名单三层启停）。
public struct UserscriptsHostSettings: Codable, Equatable, Sendable {
    public var saveLocationPath: String?
    public var nativeStateDirectoryPath: String?
    public var isActive: Bool
    public var disabledFilenames: [String]
    public var globalScriptPolicies: [String: UserscriptsGlobalScriptPolicy]
    public var blacklist: [String]
    public var profileConfigs: [UUID: UserscriptsProfileScriptConfig]

    private enum CodingKeys: String, CodingKey {
        case saveLocationPath
        case nativeStateDirectoryPath
        case isActive
        case disabledFilenames
        case globalScriptPolicies
        case blacklist
        case profileConfigs
    }

    public init(
        saveLocationPath: String? = nil,
        nativeStateDirectoryPath: String? = nil,
        isActive: Bool = true,
        disabledFilenames: [String] = [],
        globalScriptPolicies: [String: UserscriptsGlobalScriptPolicy] = [:],
        blacklist: [String] = [],
        profileConfigs: [UUID: UserscriptsProfileScriptConfig] = [:]
    ) {
        self.saveLocationPath = saveLocationPath
        self.nativeStateDirectoryPath = nativeStateDirectoryPath
        self.isActive = isActive
        var mergedPolicies = globalScriptPolicies
        for filename in disabledFilenames where mergedPolicies[filename] == nil {
            mergedPolicies[filename] = .forceDisabled
        }
        let normalizedPolicies = mergedPolicies.filter { $0.value != .followNativeSafari }
        self.globalScriptPolicies = normalizedPolicies
        self.disabledFilenames = Self.derivedDisabledFilenames(from: normalizedPolicies)
        self.blacklist = blacklist
        self.profileConfigs = profileConfigs
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.saveLocationPath = try container.decodeIfPresent(String.self, forKey: .saveLocationPath)
        self.nativeStateDirectoryPath = try container.decodeIfPresent(String.self, forKey: .nativeStateDirectoryPath)
        self.isActive = try container.decodeIfPresent(Bool.self, forKey: .isActive) ?? true
        let legacyDisabled = try container.decodeIfPresent([String].self, forKey: .disabledFilenames) ?? []
        var rawPolicies = try container.decodeIfPresent([String: UserscriptsGlobalScriptPolicy].self, forKey: .globalScriptPolicies) ?? [:]
        for filename in legacyDisabled where rawPolicies[filename] == nil {
            rawPolicies[filename] = .forceDisabled
        }
        let policies = rawPolicies.filter { $0.value != .followNativeSafari }
        self.globalScriptPolicies = policies
        self.disabledFilenames = Self.derivedDisabledFilenames(from: policies)
        self.blacklist = try container.decodeIfPresent([String].self, forKey: .blacklist) ?? []

        if let rawMap = try container.decodeIfPresent([String: UserscriptsProfileScriptConfig].self, forKey: .profileConfigs) {
            var parsed: [UUID: UserscriptsProfileScriptConfig] = [:]
            parsed.reserveCapacity(rawMap.count)
            for (key, value) in rawMap {
                if let id = UUID(uuidString: key) {
                    parsed[id] = value
                }
            }
            self.profileConfigs = parsed
        } else {
            self.profileConfigs = [:]
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(saveLocationPath, forKey: .saveLocationPath)
        try container.encodeIfPresent(nativeStateDirectoryPath, forKey: .nativeStateDirectoryPath)
        try container.encode(isActive, forKey: .isActive)
        try container.encode(disabledFilenames, forKey: .disabledFilenames)
        if !globalScriptPolicies.isEmpty {
            try container.encode(globalScriptPolicies, forKey: .globalScriptPolicies)
        }
        try container.encode(blacklist, forKey: .blacklist)
        if !profileConfigs.isEmpty {
            let stringKeyed = Dictionary(uniqueKeysWithValues: profileConfigs.map { ($0.key.uuidString, $0.value) })
            try container.encode(stringKeyed, forKey: .profileConfigs)
        }
    }

    private static func derivedDisabledFilenames(from policies: [String: UserscriptsGlobalScriptPolicy]) -> [String] {
        policies.compactMap { $0.value == .forceDisabled ? $0.key : nil }.sorted()
    }

    /// 返回指定脚本的全局默认策略（未显式配置时默认为 `.followNativeSafari`）。
    public func globalPolicy(for filename: String) -> UserscriptsGlobalScriptPolicy {
        if let explicit = globalScriptPolicies[filename] {
            return explicit
        }
        return disabledFilenames.contains(filename) ? .forceDisabled : .followNativeSafari
    }

    /// 返回指定环境下实际生效的 Userscripts 总开关状态。
    public func effectiveIsActive(for profileID: UUID?) -> Bool {
        if let profileID, let override = profileConfigs[profileID]?.isActiveOverride {
            return override
        }
        return isActive
    }

    /// 返回指定环境下实际生效的站点黑名单列表。
    public func effectiveBlacklist(for profileID: UUID?) -> [String] {
        if let profileID, let override = profileConfigs[profileID]?.blacklistOverride {
            return override
        }
        return blacklist
    }

    /// 计算单条脚本在第 1 层（原生 Safari 基准）+ 第 2 层（全局默认策略）合并后的全局生效来源。
    public func globalEffectiveSource(
        _ filename: String,
        nativeState: NativeSafariUserscriptsState? = nil
    ) -> UserscriptsScriptEffectiveSource {
        switch globalPolicy(for: filename) {
        case .forceEnabled:
            return .globalForcedEnabled
        case .forceDisabled:
            return .globalForcedDisabled
        case .followNativeSafari:
            if let nativeEnabled = nativeState?.isEnabledInNativeSafari(filename) {
                return nativeEnabled ? .nativeSafariEnabled : .nativeSafariDisabled
            }
            return .nativeSafariFallbackEnabled
        }
    }

    /// 计算单条脚本在指定环境下的三层最终生效来源。
    public func scriptEffectiveSource(
        _ filename: String,
        for profileID: UUID,
        nativeState: NativeSafariUserscriptsState? = nil
    ) -> UserscriptsScriptEffectiveSource {
        if let config = profileConfigs[profileID] {
            switch config.mode {
            case .allowlistOnly:
                return config.enabledFilenames.contains(filename) ? .allowlistEnabled : .allowlistDisabled
            case .inheritGlobal:
                if config.disabledFilenames.contains(filename) { return .profileOverrideDisabled }
                if config.enabledFilenames.contains(filename) { return .profileOverrideEnabled }
            }
        }
        return globalEffectiveSource(filename, nativeState: nativeState)
    }

    /// 判断指定脚本在给定环境下是否启用（支持三层合并：原生 Safari 基准 → 全局默认策略 → 单环境策略）。
    public func isScriptEnabled(
        _ filename: String,
        for profileID: UUID?,
        nativeState: NativeSafariUserscriptsState? = nil
    ) -> Bool {
        if let profileID {
            return scriptEffectiveSource(filename, for: profileID, nativeState: nativeState).isEnabled
        }
        return globalEffectiveSource(filename, nativeState: nativeState).isEnabled
    }

    /// 切换指定环境的脚本启用模式，并同步清理无意义的覆盖项，杜绝幽灵态残留。
    public mutating func setProfileMode(
        _ mode: UserscriptsProfileMode,
        for profileID: UUID,
        initialEnabledFilenames: [String]? = nil,
        nativeState: NativeSafariUserscriptsState? = nil
    ) {
        var config = profileConfigs[profileID] ?? UserscriptsProfileScriptConfig()
        let previousMode = config.mode
        config.mode = mode
        switch mode {
        case .allowlistOnly:
            config.disabledFilenames = []
            if let initialEnabledFilenames {
                config.enabledFilenames = Array(Set(initialEnabledFilenames)).sorted()
            } else if previousMode == .allowlistOnly {
                config.enabledFilenames = Array(Set(config.enabledFilenames)).sorted()
            } else {
                config.enabledFilenames = []
            }
        case .inheritGlobal:
            config.disabledFilenames = []
            config.enabledFilenames = Set(config.enabledFilenames)
                .filter { !globalEffectiveSource($0, nativeState: nativeState).isEnabled }
                .sorted()
        }
        profileConfigs[profileID] = config
    }

    /// 设置单个脚本在指定环境（或 `profileID == nil` 时的全局）下的启用状态，自动消除幽灵覆盖态。
    public mutating func setScriptEnabled(
        _ enabled: Bool,
        filename: String,
        for profileID: UUID?,
        nativeState: NativeSafariUserscriptsState? = nil
    ) {
        guard let profileID else {
            setGlobalScriptEnabled(enabled, filename: filename, nativeState: nativeState)
            return
        }
        var config = profileConfigs[profileID] ?? UserscriptsProfileScriptConfig()
        var enabledSet = Set(config.enabledFilenames)
        var disabledSet = Set(config.disabledFilenames)

        switch config.mode {
        case .allowlistOnly:
            disabledSet.removeAll()
            if enabled {
                enabledSet.insert(filename)
            } else {
                enabledSet.remove(filename)
            }
        case .inheritGlobal:
            let baseEnabled = globalEffectiveSource(filename, nativeState: nativeState).isEnabled
            if enabled {
                disabledSet.remove(filename)
                if !baseEnabled {
                    enabledSet.insert(filename)
                } else {
                    enabledSet.remove(filename)
                }
            } else {
                enabledSet.remove(filename)
                if !baseEnabled {
                    disabledSet.remove(filename)
                } else {
                    disabledSet.insert(filename)
                }
            }
        }

        config.enabledFilenames = enabledSet.sorted()
        config.disabledFilenames = disabledSet.sorted()
        profileConfigs[profileID] = config
    }

    /// 移除单环境对指定脚本的独立覆写，恢复继承全局/原生 Safari 基准态。
    public mutating func restoreProfileScriptInherit(filename: String, for profileID: UUID) {
        guard var config = profileConfigs[profileID], config.mode == .inheritGlobal else { return }
        config.enabledFilenames.removeAll { $0 == filename }
        config.disabledFilenames.removeAll { $0 == filename }
        profileConfigs[profileID] = config
    }

    /// 设置单个脚本的全局三态默认策略（跟随原生 Safari / 全局默认启用 / 全局默认禁用），并清理与新全局态重合的冗余单环境覆写。
    public mutating func setGlobalScriptPolicy(
        _ policy: UserscriptsGlobalScriptPolicy,
        filename: String,
        nativeState: NativeSafariUserscriptsState? = nil
    ) {
        if policy == .followNativeSafari {
            globalScriptPolicies.removeValue(forKey: filename)
        } else {
            globalScriptPolicies[filename] = policy
        }
        disabledFilenames = Self.derivedDisabledFilenames(from: globalScriptPolicies)

        let effectiveNow = globalEffectiveSource(filename, nativeState: nativeState).isEnabled
        for (pid, var config) in profileConfigs where config.mode == .inheritGlobal {
            var changed = false
            if effectiveNow {
                var enabledSet = Set(config.enabledFilenames)
                if enabledSet.remove(filename) != nil {
                    config.enabledFilenames = enabledSet.sorted()
                    changed = true
                }
            } else {
                var disabledSet = Set(config.disabledFilenames)
                if disabledSet.remove(filename) != nil {
                    config.disabledFilenames = disabledSet.sorted()
                    changed = true
                }
            }
            if changed {
                profileConfigs[pid] = config
            }
        }
    }

    /// 兼容旧接口：设置单个脚本的全局启用/禁用状态。
    public mutating func setGlobalScriptEnabled(
        _ enabled: Bool,
        filename: String,
        nativeState: NativeSafariUserscriptsState? = nil
    ) {
        setGlobalScriptPolicy(enabled ? .forceEnabled : .forceDisabled, filename: filename, nativeState: nativeState)
    }

    /// 批量设置指定环境下给定脚本列表的启用或禁用状态（单次 `Set` 运算与排序，时间复杂度 O(N log N)）。
    public mutating func setAllScriptsEnabled(
        _ enabled: Bool,
        filenames: [String],
        for profileID: UUID,
        nativeState: NativeSafariUserscriptsState? = nil
    ) {
        if filenames.isEmpty {
            if !enabled, var existing = profileConfigs[profileID], existing.mode == .allowlistOnly {
                guard !existing.enabledFilenames.isEmpty || !existing.disabledFilenames.isEmpty else {
                    return
                }
                existing.enabledFilenames = []
                existing.disabledFilenames = []
                profileConfigs[profileID] = existing
            }
            return
        }

        let hadExistingConfig = profileConfigs[profileID] != nil
        var config = profileConfigs[profileID] ?? UserscriptsProfileScriptConfig()
        let targets = Set(filenames)
        var enabledSet = Set(config.enabledFilenames)
        var disabledSet = Set(config.disabledFilenames)

        switch config.mode {
        case .allowlistOnly:
            disabledSet.removeAll()
            if enabled {
                enabledSet.formUnion(targets)
            } else {
                enabledSet.subtract(targets)
            }
        case .inheritGlobal:
            let targetsBaseDisabled = Set(targets.filter { !globalEffectiveSource($0, nativeState: nativeState).isEnabled })
            let targetsBaseEnabled = targets.subtracting(targetsBaseDisabled)
            if enabled {
                disabledSet.subtract(targets)
                enabledSet.formUnion(targetsBaseDisabled)
                enabledSet.subtract(targetsBaseEnabled)
            } else {
                enabledSet.subtract(targets)
                disabledSet.formUnion(targetsBaseEnabled)
                disabledSet.subtract(targetsBaseDisabled)
            }
        }

        config.enabledFilenames = enabledSet.sorted()
        config.disabledFilenames = disabledSet.sorted()

        if !hadExistingConfig && config == UserscriptsProfileScriptConfig() {
            return
        }
        profileConfigs[profileID] = config
    }

    /// 将源环境的 Userscripts 单环境配置完整克隆到目标环境。
    public mutating func cloneProfileConfig(from sourceID: UUID, to targetID: UUID) {
        guard sourceID != targetID else { return }
        if let sourceConfig = profileConfigs[sourceID] {
            profileConfigs[targetID] = sourceConfig
        } else {
            profileConfigs.removeValue(forKey: targetID)
        }
    }

    /// 移除指定环境的独立配置记录。
    public mutating func removeProfileConfig(for profileID: UUID) {
        profileConfigs.removeValue(forKey: profileID)
    }
}

/// Userscripts 脚本目录当前状态（供管理器展示已加载脚本数、沙盒权限拦截状态与一键授权/关联原版目录）。
public struct UserscriptsDirectoryStatus: Equatable, Sendable {
    public let directoryURL: URL
    public let scriptCount: Int
    public let isCustomDirectory: Bool
    public let isDirectoryAccessDenied: Bool
    public let detectedRestrictedNativeContainer: Bool
    public let suggestedNativeContainerURL: URL?
    public let nativeAppURL: URL?

    /// 是否需要提示用户授权读取脚本目录（涵盖当前配置目录直接拒读，以及未配置自定义目录时检测到受限原版容器）。
    public var needsDirectoryAuthorization: Bool {
        isDirectoryAccessDenied || (!isCustomDirectory && scriptCount == 0 && detectedRestrictedNativeContainer)
    }

    public init(
        directoryURL: URL,
        scriptCount: Int,
        isCustomDirectory: Bool,
        isDirectoryAccessDenied: Bool = false,
        detectedRestrictedNativeContainer: Bool,
        suggestedNativeContainerURL: URL?,
        nativeAppURL: URL? = nil
    ) {
        self.directoryURL = directoryURL
        self.scriptCount = scriptCount
        self.isCustomDirectory = isCustomDirectory
        self.isDirectoryAccessDenied = isDirectoryAccessDenied
        self.detectedRestrictedNativeContainer = detectedRestrictedNativeContainer
        self.suggestedNativeContainerURL = suggestedNativeContainerURL
        self.nativeAppURL = nativeAppURL
    }
}
