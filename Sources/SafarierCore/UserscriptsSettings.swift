import Foundation

/// 单个浏览器环境的 Userscripts 脚本启用策略模式。
public enum UserscriptsProfileMode: String, Codable, Equatable, Sendable {
    /// 继承全局脚本启用状态，允许按单脚本进行启用/禁用覆盖。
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

/// Userscripts 兼容原生消息宿主的持久化配置（共享脚本目录，同时支持按环境精准覆盖开关、模式、脚本列表与黑名单）。
public struct UserscriptsHostSettings: Codable, Equatable, Sendable {
    public var saveLocationPath: String?
    public var isActive: Bool
    public var disabledFilenames: [String]
    public var blacklist: [String]
    public var profileConfigs: [UUID: UserscriptsProfileScriptConfig]

    private enum CodingKeys: String, CodingKey {
        case saveLocationPath
        case isActive
        case disabledFilenames
        case blacklist
        case profileConfigs
    }

    public init(
        saveLocationPath: String? = nil,
        isActive: Bool = true,
        disabledFilenames: [String] = [],
        blacklist: [String] = [],
        profileConfigs: [UUID: UserscriptsProfileScriptConfig] = [:]
    ) {
        self.saveLocationPath = saveLocationPath
        self.isActive = isActive
        self.disabledFilenames = disabledFilenames
        self.blacklist = blacklist
        self.profileConfigs = profileConfigs
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.saveLocationPath = try container.decodeIfPresent(String.self, forKey: .saveLocationPath)
        self.isActive = try container.decodeIfPresent(Bool.self, forKey: .isActive) ?? true
        self.disabledFilenames = try container.decodeIfPresent([String].self, forKey: .disabledFilenames) ?? []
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
        try container.encode(isActive, forKey: .isActive)
        try container.encode(disabledFilenames, forKey: .disabledFilenames)
        try container.encode(blacklist, forKey: .blacklist)
        if !profileConfigs.isEmpty {
            let stringKeyed = Dictionary(uniqueKeysWithValues: profileConfigs.map { ($0.key.uuidString, $0.value) })
            try container.encode(stringKeyed, forKey: .profileConfigs)
        }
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

    /// 判断指定脚本在给定环境下是否启用：
    /// - `inheritGlobal`：优先读取该环境的 `disabledFilenames` / `enabledFilenames` 覆盖，否则继承全局 `!disabledFilenames.contains(filename)`；
    /// - `allowlistOnly`：仅检查该环境的 `enabledFilenames`，新装脚本绝不自动启用。
    public func isScriptEnabled(_ filename: String, for profileID: UUID?) -> Bool {
        if let profileID, let config = profileConfigs[profileID] {
            switch config.mode {
            case .inheritGlobal:
                if config.disabledFilenames.contains(filename) { return false }
                if config.enabledFilenames.contains(filename) { return true }
                return !disabledFilenames.contains(filename)
            case .allowlistOnly:
                return config.enabledFilenames.contains(filename)
            }
        }
        return !disabledFilenames.contains(filename)
    }

    /// 切换指定环境的脚本启用模式，并同步清理无意义的覆盖项，杜绝幽灵态残留。
    /// - Parameters:
    ///   - mode: 目标策略模式（`.inheritGlobal` 或 `.allowlistOnly`）。
    ///   - profileID: 目标浏览器环境 ID。
    ///   - initialEnabledFilenames: 切换到 `.allowlistOnly` 时可选指定的初始白名单；为 `nil` 时清空为 `[]`，
    ///     绝不将原先 `inheritGlobal` 下对全局禁用脚本的反向覆写残留误当作白名单。
    public mutating func setProfileMode(
        _ mode: UserscriptsProfileMode,
        for profileID: UUID,
        initialEnabledFilenames: [String]? = nil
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
            let globalDisabled = Set(disabledFilenames)
            config.enabledFilenames = Set(config.enabledFilenames).intersection(globalDisabled).sorted()
        }
        profileConfigs[profileID] = config
    }

    /// 设置单个脚本在指定环境（或 `profileID == nil` 时的全局）下的启用状态，自动消除幽灵覆盖态。
    public mutating func setScriptEnabled(_ enabled: Bool, filename: String, for profileID: UUID?) {
        guard let profileID else {
            setGlobalScriptEnabled(enabled, filename: filename)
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
            let globallyDisabled = disabledFilenames.contains(filename)
            if enabled {
                disabledSet.remove(filename)
                if globallyDisabled {
                    enabledSet.insert(filename)
                } else {
                    enabledSet.remove(filename)
                }
            } else {
                enabledSet.remove(filename)
                if globallyDisabled {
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

    /// 设置单个脚本的全局启用状态，并清理继承模式下与新全局态重合的冗余覆盖项，避免幽灵状态。
    public mutating func setGlobalScriptEnabled(_ enabled: Bool, filename: String) {
        var globalDisabled = Set(disabledFilenames)
        if enabled {
            globalDisabled.remove(filename)
        } else {
            globalDisabled.insert(filename)
        }
        disabledFilenames = globalDisabled.sorted()

        for (pid, var config) in profileConfigs where config.mode == .inheritGlobal {
            var changed = false
            if enabled {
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

    /// 批量设置指定环境下给定脚本列表的启用或禁用状态（单次 `Set` 运算与排序，时间复杂度 O(N log N)）；
    /// 当输入为空操作且不产生实际状态变化时，绝不凭空创建默认单环境配置对象。
    public mutating func setAllScriptsEnabled(_ enabled: Bool, filenames: [String], for profileID: UUID) {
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
            let globalDisabled = Set(disabledFilenames)
            let targetsGloballyDisabled = targets.intersection(globalDisabled)
            let targetsGloballyEnabled = targets.subtracting(globalDisabled)
            if enabled {
                disabledSet.subtract(targets)
                enabledSet.formUnion(targetsGloballyDisabled)
                enabledSet.subtract(targetsGloballyEnabled)
            } else {
                enabledSet.subtract(targets)
                disabledSet.formUnion(targetsGloballyEnabled)
                disabledSet.subtract(targetsGloballyDisabled)
            }
        }

        config.enabledFilenames = enabledSet.sorted()
        config.disabledFilenames = disabledSet.sorted()

        // 若该环境原本无独立配置且运算结果与默认配置等价，则不凭空写入冗余默认对象。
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

/// Userscripts 脚本目录当前状态（供管理器展示已加载脚本数与一键关联原版目录）。
public struct UserscriptsDirectoryStatus: Equatable, Sendable {
    public let directoryURL: URL
    public let scriptCount: Int
    public let isCustomDirectory: Bool
    public let detectedRestrictedNativeContainer: Bool
    public let suggestedNativeContainerURL: URL?
    public let nativeAppURL: URL?

    public init(
        directoryURL: URL, scriptCount: Int, isCustomDirectory: Bool,
        detectedRestrictedNativeContainer: Bool, suggestedNativeContainerURL: URL?, nativeAppURL: URL? = nil
    ) {
        self.directoryURL = directoryURL
        self.scriptCount = scriptCount
        self.isCustomDirectory = isCustomDirectory
        self.detectedRestrictedNativeContainer = detectedRestrictedNativeContainer
        self.suggestedNativeContainerURL = suggestedNativeContainerURL
        self.nativeAppURL = nativeAppURL
    }
}
