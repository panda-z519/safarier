import Foundation

/// 跨进程同步扩展库变更的本机通知标识（例如 CLI 或浏览器修改扩展列表后通知管理器实时刷新）。
/// 通知 `object` 绑定规范化的工作目录路径，确保 `SAFARIER_HOME` 隔离环境与自动化测试互不干扰。
public enum ExtensionsSyncNotification: Sendable {
    public static let notificationName = Notification.Name("sh.safarier.extensions.changed")

    public static func workspaceScope(for root: URL) -> String {
        root.resolvingSymlinksInPath().standardizedFileURL.path
    }

    public static func post(scope: String) {
        DistributedNotificationCenter.default().postNotificationName(
            notificationName,
            object: scope,
            userInfo: nil,
            deliverImmediately: true
        )
    }

    public static func post(for root: URL) {
        post(scope: workspaceScope(for: root))
    }
}

/// 扩展导入操作类型：全新安装或原地升级。
public enum ExtensionImportAction: Equatable, Sendable {
    case installed
    case upgraded(previousVersion: String)
}

/// 扩展导入或升级结果。
public struct ExtensionImportResult: Equatable, Sendable {
    public let record: SafarierExtensionRecord
    public let action: ExtensionImportAction

    public init(record: SafarierExtensionRecord, action: ExtensionImportAction) {
        self.record = record
        self.action = action
    }
}

/// 扩展查询结果：支持精确命中、重名歧义与未找到三种语义。
public enum ExtensionLookupResult: Equatable, Sendable {
    case exact(SafarierExtensionRecord)
    case ambiguous([SafarierExtensionRecord])
    case notFound
}

/// 扩展在指定环境下的最终作用域状态。
public enum ExtensionProfileScopeState: Equatable, Sendable {
    /// 扩展已全局启用，且当前环境继承启用
    case globalInherited
    /// 扩展已全局启用，但当前环境单独禁用覆盖
    case globalDisabledForProfile
    /// 扩展未全局启用，但当前环境单独启用
    case profileEnabled
    /// 未在当前环境启用
    case disabled
}

/// 已安装 WebExtension 的持久化元数据记录。
public struct SafarierExtensionRecord: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public var version: String
    public var manifestVersion: Double
    public var enabledProfileIDs: Set<UUID>
    public var isEnabledGlobally: Bool
    public var disabledProfileIDs: Set<UUID>
    public var logicalID: String?
    public var revision: String?
    public var descriptionText: String?
    public var requiresNativeHost: Bool?
    public var compatibility: WebExtensionCompatibilityReport?
    public var sourceKind: String?
    public var installedAt: Date?
    public var updatedAt: Date?

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case version
        case manifestVersion
        case enabledProfileIDs
        case isEnabledGlobally
        case disabledProfileIDs
        case logicalID
        case revision
        case descriptionText
        case requiresNativeHost
        case compatibility
        case sourceKind
        case installedAt
        case updatedAt
    }

    public init(
        id: UUID = UUID(),
        name: String,
        version: String,
        manifestVersion: Double,
        enabledProfileIDs: Set<UUID> = [],
        isEnabledGlobally: Bool = false,
        disabledProfileIDs: Set<UUID> = [],
        logicalID: String? = nil,
        revision: String? = nil,
        descriptionText: String? = nil,
        requiresNativeHost: Bool? = nil,
        compatibility: WebExtensionCompatibilityReport? = nil,
        sourceKind: String? = nil,
        installedAt: Date? = nil,
        updatedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.manifestVersion = manifestVersion
        self.enabledProfileIDs = enabledProfileIDs
        self.isEnabledGlobally = isEnabledGlobally
        self.disabledProfileIDs = disabledProfileIDs
        self.logicalID = logicalID
        self.revision = revision
        self.descriptionText = descriptionText
        self.requiresNativeHost = requiresNativeHost
        self.compatibility = compatibility
        self.sourceKind = sourceKind
        self.installedAt = installedAt
        self.updatedAt = updatedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        version = try container.decode(String.self, forKey: .version)
        manifestVersion = try container.decode(Double.self, forKey: .manifestVersion)
        enabledProfileIDs = try container.decodeIfPresent(Set<UUID>.self, forKey: .enabledProfileIDs) ?? []
        isEnabledGlobally = try container.decodeIfPresent(Bool.self, forKey: .isEnabledGlobally) ?? false
        disabledProfileIDs = try container.decodeIfPresent(Set<UUID>.self, forKey: .disabledProfileIDs) ?? []
        logicalID = try container.decodeIfPresent(String.self, forKey: .logicalID)
        revision = try container.decodeIfPresent(String.self, forKey: .revision)
        descriptionText = try container.decodeIfPresent(String.self, forKey: .descriptionText)
        requiresNativeHost = try container.decodeIfPresent(Bool.self, forKey: .requiresNativeHost)
        compatibility = try container.decodeIfPresent(WebExtensionCompatibilityReport.self, forKey: .compatibility)
        sourceKind = try container.decodeIfPresent(String.self, forKey: .sourceKind)
        installedAt = try container.decodeIfPresent(Date.self, forKey: .installedAt)
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt)
    }

    /// 将 Manifest 版本号格式化为紧凑数字文本（如 `3.0` → `"3"`、`2.5` → `"2.5"`）。
    public static func formatManifestVersion(_ version: Double) -> String {
        guard version.isFinite else { return String(version) }
        return version.rounded(.towardZero) == version ? String(Int(version)) : String(version)
    }

    /// 紧凑的 Manifest 版本标签（如 `"MV3"`、`"MV2"`），供 GUI 与 CLI 统一展示。
    public var manifestVersionLabel: String {
        "MV\(Self.formatManifestVersion(manifestVersion))"
    }

    /// 判断该扩展在指定环境下是否实际生效。
    /// 当环境开启 `ignoreGlobal` 时，全局启用的扩展一律不继承加载，仅非全局且单独为本环境启用的扩展生效。
    public func isEnabled(for profileID: UUID, ignoreGlobal: Bool = false) -> Bool {
        if isEnabledGlobally {
            return ignoreGlobal ? false : !disabledProfileIDs.contains(profileID)
        }
        return enabledProfileIDs.contains(profileID)
    }

    /// 返回该扩展在指定环境下的详细作用域状态。
    public func scopeState(for profileID: UUID, ignoreGlobal: Bool = false) -> ExtensionProfileScopeState {
        if isEnabledGlobally {
            if ignoreGlobal || disabledProfileIDs.contains(profileID) {
                return .globalDisabledForProfile
            }
            return .globalInherited
        }
        return enabledProfileIDs.contains(profileID) ? .profileEnabled : .disabled
    }
}

// MARK: - SafarierWorkspace 扩展库管理

public extension SafarierWorkspace {
    /// 导入的 WebExtension 资源目录，独立于单个环境元数据之外，便于同一扩展按环境按需启用。
    var extensionsDirectory: URL { root.appendingPathComponent("extensions", isDirectory: true) }
    var extensionsStoreURL: URL { root.appendingPathComponent("extensions.json") }
    /// 扩展库跨进程互斥锁文件，保护 `extensions.json` 与 `extensions/` 目录的一致性。
    var extensionsLockURL: URL { root.appendingPathComponent("extensions.lock") }

    /// 返回指定扩展 ID 对应的根容器目录路径（`extensions/<UUID>/`）。
    func extensionResourceURL(for id: UUID) -> URL {
        extensionsDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    /// 解析指定扩展记录对应的版本化资源目录：
    /// 1. 若 `record.revision` 非空且为合法单层目录名，优先精确命中 `extensions/<UUID>/<revision>/`（存在 `manifest.json` 时直接返回；若不存在而顶层存在旧版 `manifest.json` 则回退顶层）；
    /// 2. 若旧记录无 `revision`：顶层存在 `manifest.json` 时返回 `extensions/<UUID>/`，否则安全兜底扫描 `rev-*` 子目录取最高修订版（并校验符号链接不逃逸容器根目录）。
    func extensionResourceDirectory(for record: SafarierExtensionRecord) -> URL {
        let fm = FileManager.default
        let baseDir = extensionResourceURL(for: record.id)
        let baseManifestPath = baseDir.appendingPathComponent("manifest.json").path

        if let rawRevision = record.revision?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawRevision.isEmpty,
           rawRevision != ".",
           rawRevision != "..",
           !rawRevision.contains("/"),
           !rawRevision.contains("\\"),
           !rawRevision.contains("\0") {
            let explicitDir = baseDir.appendingPathComponent(rawRevision, isDirectory: true)
            if fm.fileExists(atPath: explicitDir.appendingPathComponent("manifest.json").path) {
                return explicitDir
            }
            if fm.fileExists(atPath: baseManifestPath) {
                return baseDir
            }
            return explicitDir
        }

        if fm.fileExists(atPath: baseManifestPath) {
            return baseDir
        }

        if let fallbackRevisionDir = Self.highestValidRevisionDirectory(in: baseDir, fileManager: fm) {
            return fallbackRevisionDir
        }
        return baseDir
    }

    func extensionRecords() throws -> [SafarierExtensionRecord] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: extensionsStoreURL.path) || fm.fileExists(atPath: extensionsLockURL.path) else {
            return []
        }
        return try withExtensionsLock(exclusive: false, createIfMissing: false) {
            try extensionsDocumentStore().load()
        }
    }

    /// 按「精确 UUID → 精确名 → 大小写不敏感名」查找扩展记录，区分精确命中、多条重名歧义与未找到。
    func lookupExtension(matching query: String) throws -> ExtensionLookupResult {
        Self.lookupExtension(matching: query, in: try extensionRecords())
    }

    /// 在已有记录集合上按「精确 UUID → 精确名 → 大小写不敏感名」查找扩展记录。
    static func lookupExtension(
        matching query: String,
        in records: [SafarierExtensionRecord]
    ) -> ExtensionLookupResult {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .notFound }

        if let id = UUID(uuidString: trimmed),
           let matchedByID = records.first(where: { $0.id == id }) {
            return .exact(matchedByID)
        }

        let exactNameMatches = records.filter {
            $0.name.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed
        }
        if exactNameMatches.count == 1 {
            return .exact(exactNameMatches[0])
        }
        if exactNameMatches.count > 1 {
            return .ambiguous(exactNameMatches)
        }

        let caseInsensitiveMatches = records.filter {
            $0.name.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(trimmed) == .orderedSame
        }
        if caseInsensitiveMatches.count == 1 {
            return .exact(caseInsensitiveMatches[0])
        }
        if caseInsensitiveMatches.count > 1 {
            return .ambiguous(caseInsensitiveMatches)
        }

        return .notFound
    }

    /// 按「规范化 `logicalID` 精确优先 → 至少一方缺少 `logicalID` 时回退大小写不敏感名称」匹配已安装扩展；
    /// 互异非空 `logicalID` 的两款同名扩展绝不互相匹配。供 GUI / CLI / 升级逻辑统一复用。
    static func matchingInstalledExtension(
        forLogicalID logicalID: String?,
        name: String,
        in records: [SafarierExtensionRecord]
    ) -> SafarierExtensionRecord? {
        let candidateID = normalizedLogicalID(logicalID)
        if let candidateID,
           let matchedByID = records.first(where: { normalizedLogicalID($0.logicalID) == candidateID }) {
            return matchedByID
        }
        let normalizedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedName.isEmpty else { return nil }
        return records.first { record in
            let existingID = normalizedLogicalID(record.logicalID)
            if candidateID != nil && existingID != nil {
                return false
            }
            return record.name.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(normalizedName) == .orderedSame
        }
    }

    /// 按 UUID 字符串精确匹配，或按名称匹配已安装的扩展记录（向后兼容接口）。
    func extensionRecord(matching query: String) throws -> SafarierExtensionRecord? {
        switch try lookupExtension(matching: query) {
        case .exact(let record):
            return record
        case .ambiguous(let matches):
            return matches.first
        case .notFound:
            return nil
        }
    }

    /// 在不写入工作区的前提下安全解包并读取扩展 manifest（供重装前身份核验等只读场景使用）。
    static func inspectExtensionManifest(at sourceURL: URL) throws -> WebExtensionManifest {
        let prepared = try ExtensionArchiveExtractor.prepareResource(from: sourceURL)
        defer {
            if let cleanupDirectory = prepared.cleanupDirectory {
                try? FileManager.default.removeItem(at: cleanupDirectory)
            }
        }
        return try WebExtensionManifest.load(from: prepared.resourceRoot)
    }

    /// 导入新扩展或按逻辑 ID / 名称原地升级已有 Safari 扩展（支持解包目录、`.app`、`.appex`、`.zip`）。
    /// - 安装与升级均写入独立的版本化子目录 `extensions/<UUID>/<revision>/`，原地升级安全保留上一版资源，避免覆写运行中 Runner 正在读取的文件；
    /// - 保留既有 `id`、`enabledProfileIDs`、`isEnabledGlobally`、`disabledProfileIDs`；
    /// - 版本相同且 `allowSameVersionReinstall == false` 时抛 `.extensionAlreadyInstalled`；显式传 `true` 时允许同版本重装修复；
    /// - 版本更低抛 `.extensionDowngradeNotAllowed`。
    @discardableResult
    func importOrUpgradeExtension(
        from sourceURL: URL,
        logicalID: String? = nil,
        allowSameVersionReinstall: Bool = false,
        sourceKindOverride: String? = nil,
        allowCrossBrowserArchives: Bool = false,
        rejectBuiltInChromiumApps: Bool = false
    ) throws -> ExtensionImportResult {
        // 先在锁外完成归档解压、安全校验与 manifest 解析，避免非法来源污染工作区目录。
        let prepared = try ExtensionArchiveExtractor.prepareResource(
            from: sourceURL,
            allowCrossBrowserArchives: allowCrossBrowserArchives
        )
        defer {
            if let cleanupDirectory = prepared.cleanupDirectory {
                try? FileManager.default.removeItem(at: cleanupDirectory)
            }
        }

        let manifest = try WebExtensionManifest.load(
            from: prepared.resourceRoot,
            rejectBuiltInChromiumApps: rejectBuiltInChromiumApps
        )
        let candidateLogicalID = Self.normalizedLogicalID(logicalID)
        let detectedSourceKind = sourceKindOverride ?? Self.inferSourceKind(from: sourceURL)
        let now = Date()

        let result: ExtensionImportResult = try withExtensionsLock(exclusive: true) {
            let store = extensionsDocumentStore()
            var records = try store.load()
            let fm = FileManager.default

            if let existingIndex = try Self.findMatchingRecordIndex(
                in: records,
                logicalID: candidateLogicalID,
                name: manifest.name
            ) {
                let existing = records[existingIndex]
                let versionOrder = ExtensionVersion.compare(manifest.version, existing.version)
                switch versionOrder {
                case .orderedSame where !allowSameVersionReinstall:
                    throw WorkspaceError.extensionAlreadyInstalled(existing.name)
                case .orderedAscending:
                    throw WorkspaceError.extensionDowngradeNotAllowed(
                        name: existing.name,
                        installedVersion: existing.version,
                        candidateVersion: manifest.version
                    )
                case .orderedDescending, .orderedSame:
                    try FileSystemSecurity.ensurePrivateDirectory(extensionsDirectory, fileManager: fm)
                    cleanupResidualUpgradeDirectoriesUnlocked()

                    let containerDir = extensionResourceURL(for: existing.id)
                    try FileSystemSecurity.ensurePrivateDirectory(containerDir, fileManager: fm)

                    let newRevision = Self.makeRevisionIdentifier()
                    let newDestination = containerDir.appendingPathComponent(newRevision, isDirectory: true)
                    try fm.copyItem(at: prepared.resourceRoot, to: newDestination)

                    let updated = SafarierExtensionRecord(
                        id: existing.id,
                        name: manifest.name,
                        version: manifest.version,
                        manifestVersion: manifest.manifestVersion,
                        enabledProfileIDs: existing.enabledProfileIDs,
                        isEnabledGlobally: existing.isEnabledGlobally,
                        disabledProfileIDs: existing.disabledProfileIDs,
                        logicalID: candidateLogicalID ?? existing.logicalID,
                        revision: newRevision,
                        descriptionText: manifest.description.isEmpty ? nil : manifest.description,
                        requiresNativeHost: manifest.requiresNativeHost,
                        compatibility: manifest.compatibility,
                        sourceKind: detectedSourceKind ?? existing.sourceKind,
                        installedAt: existing.installedAt ?? now,
                        updatedAt: now
                    )
                    records[existingIndex] = updated
                    do {
                        try store.save(records)
                    } catch {
                        // 保存失败时移除新写入的 revision 目录，旧版本目录与记录保持完全完好。
                        try? fm.removeItem(at: newDestination)
                        throw error
                    }
                    // 仅保留当前最新版与紧邻上一版 revision，安全清理更早的陈旧版本目录。
                    pruneStaleRevisionsUnlocked(in: containerDir, preserving: [newRevision, existing.revision].compactMap { $0 })
                    return ExtensionImportResult(
                        record: updated,
                        action: .upgraded(previousVersion: existing.version)
                    )
                }
            }

            let id = UUID()
            try FileSystemSecurity.ensurePrivateDirectory(extensionsDirectory, fileManager: fm)
            cleanupResidualUpgradeDirectoriesUnlocked()

            let containerDir = extensionResourceURL(for: id)
            try FileSystemSecurity.ensurePrivateDirectory(containerDir, fileManager: fm)
            let revision = Self.makeRevisionIdentifier()
            let destination = containerDir.appendingPathComponent(revision, isDirectory: true)
            try fm.copyItem(at: prepared.resourceRoot, to: destination)

            let record = SafarierExtensionRecord(
                id: id,
                name: manifest.name,
                version: manifest.version,
                manifestVersion: manifest.manifestVersion,
                logicalID: candidateLogicalID,
                revision: revision,
                descriptionText: manifest.description.isEmpty ? nil : manifest.description,
                requiresNativeHost: manifest.requiresNativeHost,
                compatibility: manifest.compatibility,
                sourceKind: detectedSourceKind,
                installedAt: now,
                updatedAt: now
            )
            records.append(record)
            do {
                try store.save(records)
            } catch {
                try? fm.removeItem(at: containerDir)
                throw error
            }
            return ExtensionImportResult(record: record, action: .installed)
        }

        ExtensionsSyncNotification.post(for: root)
        return result
    }

    /// 导入扩展包（向后兼容接口，内部委托给 `importOrUpgradeExtension(from:logicalID:)`）。
    @discardableResult
    func importExtension(from source: URL) throws -> SafarierExtensionRecord {
        try importOrUpgradeExtension(from: source).record
    }

    /// 切换指定扩展的全局默认启用状态；关闭全局启用时强制清空所有单环境禁用覆盖记录，消除非全局态残留。
    func setGlobalExtension(_ id: UUID, enabled: Bool) throws {
        try mutateExtensions { records in
            guard let index = records.firstIndex(where: { $0.id == id }) else {
                throw WorkspaceError.extensionNotFound(id)
            }
            records[index].isEnabledGlobally = enabled
            if !enabled {
                records[index].disabledProfileIDs.removeAll()
            }
        }
    }

    /// 原子批量为多个环境启用或停用指定扩展：单次加锁、单次写盘、单次发 `ExtensionsSyncNotification`。
    func setExtension(
        _ id: UUID,
        enabled: Bool,
        for profileIDs: some Sequence<UUID>
    ) throws {
        let targets = Set(profileIDs)
        guard !targets.isEmpty else { return }

        let didModify = try mutateExtensionsIfChanged { records in
            guard let index = records.firstIndex(where: { $0.id == id }) else {
                throw WorkspaceError.extensionNotFound(id)
            }
            let before = records[index]
            if records[index].isEnabledGlobally {
                if enabled {
                    records[index].disabledProfileIDs.subtract(targets)
                } else {
                    records[index].disabledProfileIDs.formUnion(targets)
                }
            } else {
                if enabled {
                    records[index].enabledProfileIDs.formUnion(targets)
                } else {
                    records[index].enabledProfileIDs.subtract(targets)
                }
            }
            return records[index] != before
        }
        if didModify {
            ExtensionsSyncNotification.post(for: root)
        }
    }

    /// 原子清空指定扩展的全部单环境禁用覆盖记录（恢复全部环境继承全局启用）：单次加锁、单次写盘、单次发通知。
    func clearDisabledProfileOverrides(for id: UUID) throws {
        let didModify = try mutateExtensionsIfChanged { records in
            guard let index = records.firstIndex(where: { $0.id == id }) else {
                throw WorkspaceError.extensionNotFound(id)
            }
            guard !records[index].disabledProfileIDs.isEmpty else {
                return false
            }
            records[index].disabledProfileIDs.removeAll()
            return true
        }
        if didModify {
            ExtensionsSyncNotification.post(for: root)
        }
    }

    /// 在指定环境下启用扩展：若为全局扩展则移出禁用覆盖集（恢复继承全局），否则加入该环境的单独启用集。
    func enableExtension(_ id: UUID, for profileID: UUID) throws {
        try setExtension(id, enabled: true, for: CollectionOfOne(profileID))
    }

    /// 在指定环境下停用扩展：若为全局扩展则加入禁用覆盖集（本环境单独禁用全局），否则从该环境的单独启用集移除。
    func disableExtension(_ id: UUID, for profileID: UUID) throws {
        try setExtension(id, enabled: false, for: CollectionOfOne(profileID))
    }

    func enabledExtensions(for profileID: UUID, ignoreGlobal: Bool) throws -> [SafarierExtensionRecord] {
        try extensionRecords().filter { $0.isEnabled(for: profileID, ignoreGlobal: ignoreGlobal) }
    }

    func enabledExtensions(for profile: Profile) throws -> [SafarierExtensionRecord] {
        try enabledExtensions(for: profile.id, ignoreGlobal: profile.ignoreGlobalExtensions)
    }

    func enabledExtensions(for profileID: UUID) throws -> [SafarierExtensionRecord] {
        let ignoreGlobal = try profiles.record(id: profileID)?.ignoreGlobalExtensions ?? false
        return try enabledExtensions(for: profileID, ignoreGlobal: ignoreGlobal)
    }

    /// 克隆指定环境的扩展作用域与 Userscripts 单环境脚本配置到目标环境：
    /// 同步复制 `extensions.json` 中的 `enabledProfileIDs` / `disabledProfileIDs` 以及 `UserscriptsNativeHost` 的 `profileConfigs`；
    /// 若 Userscripts 配置克隆失败，自动回滚 `extensions.json` 改动，避免残留孤立目标环境 UUID。
    func cloneExtensionScopes(from sourceProfileID: UUID, to targetProfileID: UUID) throws {
        guard sourceProfileID != targetProfileID else { return }

        var previousTargetScopes: [UUID: (enabled: Bool, disabled: Bool)] = [:]
        var didModifyExtensions = false

        if FileManager.default.fileExists(atPath: extensionsStoreURL.path) {
            didModifyExtensions = try mutateExtensionsIfChanged { records in
                guard !records.isEmpty else { return false }
                var modified = false
                for index in records.indices {
                    let recordID = records[index].id
                    let sourceEnabled = records[index].enabledProfileIDs.contains(sourceProfileID)
                    let targetEnabled = records[index].enabledProfileIDs.contains(targetProfileID)
                    let sourceDisabled = records[index].disabledProfileIDs.contains(sourceProfileID)
                    let targetDisabled = records[index].disabledProfileIDs.contains(targetProfileID)

                    if sourceEnabled != targetEnabled || sourceDisabled != targetDisabled {
                        previousTargetScopes[recordID] = (enabled: targetEnabled, disabled: targetDisabled)
                        if sourceEnabled {
                            records[index].enabledProfileIDs.insert(targetProfileID)
                        } else {
                            records[index].enabledProfileIDs.remove(targetProfileID)
                        }
                        if sourceDisabled {
                            records[index].disabledProfileIDs.insert(targetProfileID)
                        } else {
                            records[index].disabledProfileIDs.remove(targetProfileID)
                        }
                        modified = true
                    }
                }
                return modified
            }
        }

        do {
            try UserscriptsNativeHost(workspaceRoot: root).cloneProfileConfig(from: sourceProfileID, to: targetProfileID)
        } catch {
            if didModifyExtensions, FileManager.default.fileExists(atPath: extensionsStoreURL.path) {
                _ = try? mutateExtensionsIfChanged { records in
                    var restored = false
                    for index in records.indices {
                        guard let previous = previousTargetScopes[records[index].id] else { continue }
                        if previous.enabled {
                            if records[index].enabledProfileIDs.insert(targetProfileID).inserted { restored = true }
                        } else if records[index].enabledProfileIDs.remove(targetProfileID) != nil {
                            restored = true
                        }
                        if previous.disabled {
                            if records[index].disabledProfileIDs.insert(targetProfileID).inserted { restored = true }
                        } else if records[index].disabledProfileIDs.remove(targetProfileID) != nil {
                            restored = true
                        }
                    }
                    return restored
                }
            }
            throw error
        }

        if didModifyExtensions {
            ExtensionsSyncNotification.post(for: root)
        }
    }

    /// 按扩展 UUID 卸载扩展并清理其本地资源目录。
    @discardableResult
    func removeExtension(id: UUID) throws -> SafarierExtensionRecord {
        try removeExtension { records in
            guard let index = records.firstIndex(where: { $0.id == id }) else {
                throw WorkspaceError.extensionNotFound(id)
            }
            return index
        }
    }

    /// 按扩展名称卸载扩展（复用 `lookupExtension`：精确名优先，其次大小写不敏感；命中多条时抛 `.extensionAmbiguousName` 拒绝误删）。
    @discardableResult
    func removeExtension(name: String) throws -> SafarierExtensionRecord {
        try removeExtension { records in
            switch Self.lookupExtension(matching: name, in: records) {
            case .exact(let matched):
                guard let index = records.firstIndex(where: { $0.id == matched.id }) else {
                    throw WorkspaceError.extensionNameNotFound(name)
                }
                return index
            case .ambiguous:
                throw WorkspaceError.extensionAmbiguousName(name)
            case .notFound:
                throw WorkspaceError.extensionNameNotFound(name)
            }
        }
    }
}

// MARK: - 扩展库内部锁、清理与修订目录解析

extension SafarierWorkspace {
    /// 删除环境残留产物时，清理 `extensions.json` 与 Userscripts 宿主配置中该环境的引用。
    func removeProfileExtensionScopes(for profileID: UUID) {
        if FileManager.default.fileExists(atPath: extensionsStoreURL.path) {
            let didModify = (try? mutateExtensionsIfChanged { records in
                guard !records.isEmpty else { return false }
                var modified = false
                for index in records.indices {
                    if records[index].enabledProfileIDs.remove(profileID) != nil {
                        modified = true
                    }
                    if records[index].disabledProfileIDs.remove(profileID) != nil {
                        modified = true
                    }
                }
                return modified
            }) ?? false

            if didModify {
                ExtensionsSyncNotification.post(for: root)
            }
        }

        // 同步清理该环境在 Userscripts 宿主配置中的独立开关记录。
        try? UserscriptsNativeHost(workspaceRoot: root).removeProfileConfig(for: profileID)
    }

    private func extensionsDocumentStore() -> JSONDocumentStore<SafarierExtensionRecord> {
        JSONDocumentStore<SafarierExtensionRecord>(fileURL: extensionsStoreURL, privateFile: true)
    }

    private static func makeRevisionIdentifier() -> String {
        "rev-\(UUID().uuidString.lowercased())"
    }

    private static func inferSourceKind(from sourceURL: URL) -> String? {
        var isDir: ObjCBool = false
        let standardized = sourceURL.standardizedFileURL
        guard FileManager.default.fileExists(atPath: standardized.path, isDirectory: &isDir) else {
            return nil
        }
        let ext = standardized.pathExtension.lowercased()
        if isDir.boolValue {
            if ext == "app" || ext == "appex" { return ext }
            return "unpacked"
        }
        return ext.isEmpty ? nil : ext
    }

    /// 清理历史旧版本升级残留的 `.upgrade-*` 与 `.backup-*` 临时目录。
    private func cleanupResidualUpgradeDirectoriesUnlocked() {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: extensionsDirectory, includingPropertiesForKeys: nil, options: []) else {
            return
        }
        for entry in entries {
            let name = entry.lastPathComponent
            if name.hasPrefix("."), (name.contains(".upgrade-") || name.contains(".backup-")) {
                try? fm.removeItem(at: entry)
            }
        }
    }

    /// 在保留当前版本与紧邻上一版目录的前提下，安全回收更早的陈旧 `rev-*` 子目录。
    private func pruneStaleRevisionsUnlocked(in containerDir: URL, preserving keepNames: [String]) {
        let keepSet = Set(keepNames)
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: containerDir, includingPropertiesForKeys: [.isDirectoryKey], options: []) else {
            return
        }
        for entry in entries {
            let name = entry.lastPathComponent
            guard name.hasPrefix("rev-"), !keepSet.contains(name) else { continue }
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: entry.path, isDirectory: &isDir), isDir.boolValue {
                try? fm.removeItem(at: entry)
            }
        }
    }

    /// 当旧记录缺失 `revision` 且容器顶层无 `manifest.json` 时，安全扫描容器内合法 `rev-*` 子目录并返回最高修订版。
    private static func highestValidRevisionDirectory(in baseDir: URL, fileManager: FileManager) -> URL? {
        guard let children = try? fileManager.contentsOfDirectory(
            at: baseDir,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        let candidates = children.filter { child in
            guard child.lastPathComponent.lowercased().hasPrefix("rev-"),
                  FileSystemSecurity.isWithinCanonicalRoot(child, root: baseDir) else {
                return false
            }
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: child.path, isDirectory: &isDir), isDir.boolValue else {
                return false
            }
            let manifestURL = child.appendingPathComponent("manifest.json")
            return fileManager.fileExists(atPath: manifestURL.path)
                && FileSystemSecurity.isWithinCanonicalRoot(manifestURL, root: baseDir)
        }
        guard !candidates.isEmpty else { return nil }

        return candidates.sorted { lhs, rhs in
            let lhsNum = extractRevisionNumber(from: lhs.lastPathComponent)
            let rhsNum = extractRevisionNumber(from: rhs.lastPathComponent)
            if let lhsNum, let rhsNum, lhsNum != rhsNum {
                return lhsNum > rhsNum
            }
            if lhsNum != nil && rhsNum == nil {
                return true
            }
            if lhsNum == nil && rhsNum != nil {
                return false
            }
            let lhsDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rhsDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if lhsDate != rhsDate {
                return lhsDate > rhsDate
            }
            return lhs.lastPathComponent.localizedStandardCompare(rhs.lastPathComponent) == .orderedDescending
        }.first
    }

    private static func extractRevisionNumber(from directoryName: String) -> Int? {
        let lowered = directoryName.lowercased()
        guard lowered.hasPrefix("rev-") else { return nil }
        return Int(lowered.dropFirst(4))
    }

    private func removeExtension(resolvingIndex: ([SafarierExtensionRecord]) throws -> Int) throws -> SafarierExtensionRecord {
        let removed: SafarierExtensionRecord = try withExtensionsLock(exclusive: true) {
            let store = extensionsDocumentStore()
            var records = try store.load()
            let index = try resolvingIndex(records)
            let removed = records.remove(at: index)
            try store.save(records)
            try? FileManager.default.removeItem(at: extensionResourceURL(for: removed.id))
            cleanupResidualUpgradeDirectoriesUnlocked()
            return removed
        }
        ExtensionsSyncNotification.post(for: root)
        return removed
    }

    private func mutateExtensions(_ body: (inout [SafarierExtensionRecord]) throws -> Void) throws {
        try withExtensionsLock(exclusive: true) {
            let store = extensionsDocumentStore()
            var records = try store.load()
            try body(&records)
            try store.save(records)
        }
        ExtensionsSyncNotification.post(for: root)
    }

    private func mutateExtensionsIfChanged(_ body: (inout [SafarierExtensionRecord]) throws -> Bool) throws -> Bool {
        try withExtensionsLock(exclusive: true) {
            let store = extensionsDocumentStore()
            var records = try store.load()
            let didChange = try body(&records)
            if didChange {
                try store.save(records)
            }
            return didChange
        }
    }

    /// 统一通过 `AdvisoryFileLock` 提供跨进程与进程内互斥保护。
    private func withExtensionsLock<T>(
        exclusive: Bool,
        createIfMissing: Bool? = nil,
        _ body: () throws -> T
    ) throws -> T {
        let lock = AdvisoryFileLock(lockURL: extensionsLockURL)
        return try lock.withLock(
            exclusive: exclusive,
            createIfMissing: createIfMissing ?? exclusive,
            body
        )
    }

    private static func normalizedLogicalID(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func findMatchingRecordIndex(
        in records: [SafarierExtensionRecord],
        logicalID: String?,
        name: String
    ) throws -> Int? {
        if let logicalID,
           let matchedByID = records.firstIndex(where: {
               guard let existingID = normalizedLogicalID($0.logicalID) else { return false }
               return existingID == logicalID
           }) {
            return matchedByID
        }
        let normalizedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // 仅当待导入项或已有记录至少有一方缺少 logicalID 时才回退按名称匹配，避免互异 logicalID 的两款同名扩展互相覆盖。
        let nameMatches = records.indices.filter { index in
            let record = records[index]
            let existingID = normalizedLogicalID(record.logicalID)
            if logicalID != nil && existingID != nil {
                return false
            }
            return record.name.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(normalizedName) == .orderedSame
        }
        if nameMatches.count > 1 {
            throw WorkspaceError.extensionAmbiguousName(normalizedName)
        }
        return nameMatches.first
    }
}
