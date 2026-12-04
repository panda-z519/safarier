import Foundation
import Darwin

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

/// 本地元数据目录的布局。Manager 和 Runner 用同一个根目录（默认 Application Support，可用 SAFARIER_HOME 覆盖）。
public struct SafarierWorkspace: Sendable {
    public let root: URL
    public var rootDirectory: URL { root }

    public init(root: URL) {
        self.root = root
    }

    public static func `default`() throws -> SafarierWorkspace {
        SafarierWorkspace(root: try FileManager.safarierSupportDirectory())
    }

    public var profiles: ProfileRepository { .profiles(in: root) }
    public var profileGroups: ProfileGroupRepository { .profileGroups(in: root) }
    public var proxies: ProxyRepository { .proxies(in: root) }
    public var subscriptions: SubscriptionRepository { .subscriptions(in: root) }
    public var locksDirectory: URL { root.appendingPathComponent("locks", isDirectory: true) }
    public var logsDirectory: URL { root.appendingPathComponent("logs", isDirectory: true) }
    /// AI Agent 自动化桥接的本地 Unix Domain Socket 目录（每个运行中的环境一个 `.sock`）。
    public var agentSocketDirectory: URL { rootDirectory.appendingPathComponent("agent", isDirectory: true) }
    /// sing-box 的配置和 pid 文件（每个 profile 一份）。配置里有节点凭据，Runner 退出时删除。
    public var singboxDirectory: URL { root.appendingPathComponent("sing-box", isDirectory: true) }
    /// 导入的 WebExtension 资源目录，独立于单个环境元数据之外，便于同一扩展按环境按需启用。
    public var extensionsDirectory: URL { root.appendingPathComponent("extensions", isDirectory: true) }
    public var extensionsStoreURL: URL { root.appendingPathComponent("extensions.json") }
    /// 扩展库跨进程互斥锁文件，保护 `extensions.json` 与 `extensions/` 目录的一致性。
    public var extensionsLockURL: URL { root.appendingPathComponent("extensions.lock") }

    /// 返回指定扩展 ID 对应的本地资源目录路径。
    public func extensionResourceURL(for id: UUID) -> URL {
        extensionsDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    public func extensionRecords() throws -> [SafarierExtensionRecord] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: extensionsStoreURL.path) || fm.fileExists(atPath: extensionsLockURL.path) else {
            return []
        }
        return try withExtensionsLock(exclusive: false) {
            try JSONDocumentStore<SafarierExtensionRecord>(fileURL: extensionsStoreURL).load()
        }
    }

    /// 按「精确 UUID → 精确名 → 大小写不敏感名」查找扩展记录，区分精确命中、多条重名歧义与未找到。
    public func lookupExtension(matching query: String) throws -> ExtensionLookupResult {
        Self.lookupExtension(matching: query, in: try extensionRecords())
    }

    /// 在已有记录集合上按「精确 UUID → 精确名 → 大小写不敏感名」查找扩展记录。
    public static func lookupExtension(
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

    /// 按 UUID 字符串精确匹配，或按名称匹配已安装的扩展记录（向后兼容接口）。
    public func extensionRecord(matching query: String) throws -> SafarierExtensionRecord? {
        switch try lookupExtension(matching: query) {
        case .exact(let record):
            return record
        case .ambiguous(let matches):
            return matches.first
        case .notFound:
            return nil
        }
    }

    /// 导入新扩展或按逻辑 ID / 名称原地升级已有扩展（支持解包目录、`.app`、`.appex`、`.zip`、`.crx`）。
    /// - 升级时先校验并解包至临时目录，再原子替换原 `record.id` 资源目录，失败自动恢复旧目录；
    /// - 保留既有 `id`、`enabledProfileIDs`、`isEnabledGlobally`、`disabledProfileIDs`；
    /// - 版本相同抛 `.extensionAlreadyInstalled`，版本更低抛 `.extensionDowngradeNotAllowed`。
    @discardableResult
    public func importOrUpgradeExtension(
        from sourceURL: URL,
        logicalID: String? = nil
    ) throws -> ExtensionImportResult {
        // 先在锁外完成归档解压、安全校验与 manifest 解析，避免非法来源污染工作区目录。
        let prepared = try ExtensionArchiveExtractor.prepareResource(from: sourceURL)
        defer {
            if let cleanupDirectory = prepared.cleanupDirectory {
                try? FileManager.default.removeItem(at: cleanupDirectory)
            }
        }

        let manifest = try WebExtensionManifest.load(from: prepared.resourceRoot)
        let candidateLogicalID = Self.normalizedLogicalID(logicalID)

        let result: ExtensionImportResult = try withExtensionsLock(exclusive: true) {
            let store = JSONDocumentStore<SafarierExtensionRecord>(fileURL: extensionsStoreURL)
            var records = try store.load()
            let fm = FileManager.default

            if let existingIndex = try Self.findMatchingRecordIndex(
                in: records,
                logicalID: candidateLogicalID,
                name: manifest.name
            ) {
                let existing = records[existingIndex]
                switch ExtensionVersion.compare(manifest.version, existing.version) {
                case .orderedSame:
                    throw WorkspaceError.extensionAlreadyInstalled(existing.name)
                case .orderedAscending:
                    throw WorkspaceError.extensionDowngradeNotAllowed(
                        name: existing.name,
                        installedVersion: existing.version,
                        candidateVersion: manifest.version
                    )
                case .orderedDescending:
                    let destination = extensionResourceURL(for: existing.id)
                    try fm.createDirectory(at: extensionsDirectory, withIntermediateDirectories: true)

                    let staging = extensionsDirectory.appendingPathComponent(
                        ".\(existing.id.uuidString).upgrade-\(UUID().uuidString)",
                        isDirectory: true
                    )
                    let backup = extensionsDirectory.appendingPathComponent(
                        ".\(existing.id.uuidString).backup-\(UUID().uuidString)",
                        isDirectory: true
                    )

                    try fm.copyItem(at: prepared.resourceRoot, to: staging)
                    var movedExistingToBackup = false
                    var movedStagingToDestination = false
                    do {
                        if fm.fileExists(atPath: destination.path) {
                            try fm.moveItem(at: destination, to: backup)
                            movedExistingToBackup = true
                        }
                        try fm.moveItem(at: staging, to: destination)
                        movedStagingToDestination = true

                        let updated = SafarierExtensionRecord(
                            id: existing.id,
                            name: manifest.name,
                            version: manifest.version,
                            manifestVersion: manifest.manifestVersion,
                            enabledProfileIDs: existing.enabledProfileIDs,
                            isEnabledGlobally: existing.isEnabledGlobally,
                            disabledProfileIDs: existing.disabledProfileIDs,
                            logicalID: candidateLogicalID ?? existing.logicalID
                        )
                        records[existingIndex] = updated
                        try store.save(records)
                        if movedExistingToBackup {
                            try? fm.removeItem(at: backup)
                        }
                        return ExtensionImportResult(
                            record: updated,
                            action: .upgraded(previousVersion: existing.version)
                        )
                    } catch {
                        // 任一步骤失败均自动回滚目录替换并清理临时目录，确保原扩展完好可用。
                        if movedStagingToDestination {
                            try? fm.removeItem(at: destination)
                        } else {
                            try? fm.removeItem(at: staging)
                        }
                        if movedExistingToBackup {
                            try? fm.moveItem(at: backup, to: destination)
                        }
                        throw error
                    }
                }
            }

            let id = UUID()
            let destination = extensionResourceURL(for: id)
            try fm.createDirectory(at: extensionsDirectory, withIntermediateDirectories: true)
            try fm.copyItem(at: prepared.resourceRoot, to: destination)

            let record = SafarierExtensionRecord(
                id: id,
                name: manifest.name,
                version: manifest.version,
                manifestVersion: manifest.manifestVersion,
                logicalID: candidateLogicalID
            )
            records.append(record)
            do {
                try store.save(records)
            } catch {
                try? fm.removeItem(at: destination)
                throw error
            }
            return ExtensionImportResult(record: record, action: .installed)
        }

        ExtensionsSyncNotification.post(for: root)
        return result
    }

    /// 导入扩展包（向后兼容接口，内部委托给 `importOrUpgradeExtension(from:logicalID:)`）。
    @discardableResult
    public func importExtension(from source: URL) throws -> SafarierExtensionRecord {
        try importOrUpgradeExtension(from: source).record
    }

    /// 切换指定扩展的全局默认启用状态；关闭全局启用时强制清空所有单环境禁用覆盖记录，消除非全局态残留。
    public func setGlobalExtension(_ id: UUID, enabled: Bool) throws {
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

    /// 在指定环境下启用扩展：若为全局扩展则移出禁用覆盖集（恢复继承全局），否则加入该环境的单独启用集。
    public func enableExtension(_ id: UUID, for profileID: UUID) throws {
        try mutateExtensions { records in
            guard let index = records.firstIndex(where: { $0.id == id }) else {
                throw WorkspaceError.extensionNotFound(id)
            }
            if records[index].isEnabledGlobally {
                records[index].disabledProfileIDs.remove(profileID)
            } else {
                records[index].enabledProfileIDs.insert(profileID)
            }
        }
    }

    /// 在指定环境下停用扩展：若为全局扩展则加入禁用覆盖集（本环境单独禁用全局），否则从该环境的单独启用集移除。
    public func disableExtension(_ id: UUID, for profileID: UUID) throws {
        try mutateExtensions { records in
            guard let index = records.firstIndex(where: { $0.id == id }) else {
                throw WorkspaceError.extensionNotFound(id)
            }
            if records[index].isEnabledGlobally {
                records[index].disabledProfileIDs.insert(profileID)
            } else {
                records[index].enabledProfileIDs.remove(profileID)
            }
        }
    }

    public func enabledExtensions(for profileID: UUID) throws -> [SafarierExtensionRecord] {
        try extensionRecords().filter { $0.isEnabled(for: profileID) }
    }

    /// 按扩展 UUID 卸载扩展并清理其本地资源目录。
    @discardableResult
    public func removeExtension(id: UUID) throws -> SafarierExtensionRecord {
        try removeExtension { records in
            guard let index = records.firstIndex(where: { $0.id == id }) else {
                throw WorkspaceError.extensionNotFound(id)
            }
            return index
        }
    }

    /// 按扩展名称卸载扩展（精确名优先，其次大小写不敏感；命中多条时抛 `.extensionAmbiguousName` 拒绝误删）。
    @discardableResult
    public func removeExtension(name: String) throws -> SafarierExtensionRecord {
        try removeExtension { records in
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw WorkspaceError.extensionNameNotFound(name)
            }

            let exactIndices = records.indices.filter {
                records[$0].name.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed
            }
            if exactIndices.count == 1 {
                return exactIndices[0]
            }
            if exactIndices.count > 1 {
                throw WorkspaceError.extensionAmbiguousName(name)
            }

            let ciIndices = records.indices.filter {
                records[$0].name.trimmingCharacters(in: .whitespacesAndNewlines)
                    .caseInsensitiveCompare(trimmed) == .orderedSame
            }
            if ciIndices.count == 1 {
                return ciIndices[0]
            }
            if ciIndices.count > 1 {
                throw WorkspaceError.extensionAmbiguousName(name)
            }

            throw WorkspaceError.extensionNameNotFound(name)
        }
    }

    public func isRunning(_ profileID: UUID) -> Bool {
        ProfileLock.isHeld(profileID: profileID, in: locksDirectory)
    }

    /// 正在运行的 Runner 的 pid（从锁文件读）。
    public func runnerPID(_ profileID: UUID) -> Int32? {
        ProfileLock.holderPID(profileID: profileID, in: locksDirectory)
    }

    /// 图形管理器是否正在运行（按 `locks/manager.lock` 判断）。
    public func isManagerRunning() -> Bool {
        ManagerLock.isHeld(in: locksDirectory)
    }

    /// 正在运行的图形管理器 pid（从 `locks/manager.lock` 读）。
    public func managerPID() -> Int32? {
        ManagerLock.holderPID(in: locksDirectory)
    }

    /// 当前工作目录对应的跨进程唤醒通知隔离键。
    public var managerWakeupScope: String {
        ManagerWakeup.workspaceScope(for: root)
    }

    /// Runner 的 stdout/stderr 追加到这里，和 `RunnerLauncher` 的命名一致。
    public func runnerLogURL(for profileID: UUID) -> URL {
        logsDirectory.appendingPathComponent("\(profileID.uuidString).log")
    }

    /// 指定环境的 AI Agent 本地自动化 socket 路径。
    public func agentSocketURL(for profileID: UUID) -> URL {
        agentSocketDirectory.appendingPathComponent("\(profileID.uuidString).sock")
    }

    /// 持久环境的浏览历史和上次会话的标签（每个环境一个文件，见 `BrowsingHistoryStore`）。
    public var historyDirectory: URL { root.appendingPathComponent("history", isDirectory: true) }

    public func historyURL(for profileID: UUID) -> URL {
        historyDirectory.appendingPathComponent("\(profileID.uuidString).json")
    }

    /// 删除环境之后清掉它留下的文件：Runner 日志、锁文件、Agent socket、sing-box 的配置（含节点凭据）和 pid、浏览历史，
    /// 以及 `extensions.json` 里该环境的启用记录与全局禁用覆盖记录（仅在已有扩展记录引用该环境时写回，避免无扩展时凭空创建文件）。
    /// 只在环境没在运行时调用。
    public func removeRunnerArtifacts(for profileID: UUID) {
        let id = profileID.uuidString
        for url in [
            runnerLogURL(for: profileID),
            historyURL(for: profileID),
            locksDirectory.appendingPathComponent("\(id).lock"),
            agentSocketURL(for: profileID),
            singboxDirectory.appendingPathComponent("\(id).json"),
            singboxDirectory.appendingPathComponent("\(id).pid"),
            singboxDirectory.appendingPathComponent("mieru/\(id).json"),
            singboxDirectory.appendingPathComponent("mieru/\(id).pid"),
        ] {
            try? FileManager.default.removeItem(at: url)
        }

        guard FileManager.default.fileExists(atPath: extensionsStoreURL.path) else {
            return
        }
        let didModify = (try? withExtensionsLock(exclusive: true) { () -> Bool in
            let store = JSONDocumentStore<SafarierExtensionRecord>(fileURL: extensionsStoreURL)
            var records = try store.load()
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
            if modified {
                try store.save(records)
            }
            return modified
        }) ?? false

        if didModify {
            ExtensionsSyncNotification.post(for: root)
        }
    }

    /// 显式网址覆盖本次启动列表；否则按顺序打开启用项，探针只取第一项。
    public func runnerSpec(
        for profile: Profile,
        url: URL? = nil,
        probe: Bool = false,
        spiOverride: SPIFeatures? = nil,
        background: Bool = false
    ) -> RunnerLaunchSpec {
        let urls = url.map { [$0] } ?? profile.startupURLs
        return RunnerLaunchSpec(
            profileID: profile.id,
            languages: profile.resolvedLanguages(),
            timeZoneIdentifier: profile.followProxyTimeZone ? nil : profile.timeZoneIdentifier,
            probe: probe,
            spiOverride: spiOverride,
            background: background,
            startURLs: probe ? Array(urls.prefix(1)) : urls
        )
    }

    /// 起一个独立的 Runner 窗口进程，返回 pid。命令行 `launch` 和图形管理器共用。
    /// `launcher` 为 nil 时用当前可执行文件，日志写到 `logsDirectory`。
    @discardableResult
    public func launch(
        _ profile: Profile,
        url: URL? = nil,
        spiOverride: SPIFeatures? = nil,
        background: Bool = false,
        launcher: RunnerLauncher? = nil
    ) throws -> Int32 {
        guard !isRunning(profile.id) else { throw WorkspaceError.alreadyRunning(profile.id) }
        let launcher = launcher ?? RunnerLauncher(logDirectory: logsDirectory)
        return try launcher.launch(runnerSpec(for: profile, url: url, spiOverride: spiOverride, background: background))
    }

    // MARK: - 扩展库文件锁与内部辅助

    private func removeExtension(resolvingIndex: ([SafarierExtensionRecord]) throws -> Int) throws -> SafarierExtensionRecord {
        let removed: SafarierExtensionRecord = try withExtensionsLock(exclusive: true) {
            let store = JSONDocumentStore<SafarierExtensionRecord>(fileURL: extensionsStoreURL)
            var records = try store.load()
            let index = try resolvingIndex(records)
            let removed = records.remove(at: index)
            try store.save(records)
            try? FileManager.default.removeItem(at: extensionResourceURL(for: removed.id))
            return removed
        }
        ExtensionsSyncNotification.post(for: root)
        return removed
    }

    private func mutateExtensions(_ body: (inout [SafarierExtensionRecord]) throws -> Void) throws {
        try withExtensionsLock(exclusive: true) {
            let store = JSONDocumentStore<SafarierExtensionRecord>(fileURL: extensionsStoreURL)
            var records = try store.load()
            try body(&records)
            try store.save(records)
        }
        ExtensionsSyncNotification.post(for: root)
    }

    /// 跨进程与跨线程保护 `extensions.json` 与扩展资源目录的文件锁（独立锁文件，不随解锁删除）。
    private func withExtensionsLock<T>(exclusive: Bool, _ body: () throws -> T) throws -> T {
        let lockURL = extensionsLockURL
        try FileManager.default.createDirectory(
            at: lockURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let fd = open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: lockURL.path])
        }
        defer { close(fd) }

        let lockMode = exclusive ? LOCK_EX : LOCK_SH
        while flock(fd, lockMode) != 0 {
            if errno == EINTR { continue }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: lockURL.path])
        }
        defer { flock(fd, LOCK_UN) }

        return try body()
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

public extension SafarierWorkspace {
    /// profile 绑定的订阅节点；没绑定时返回 nil，绑定了但找不到时抛错。
    func boundNode(for profile: Profile) throws -> (subscription: Subscription, node: SubscriptionNode)? {
        guard let subscriptionID = profile.subscriptionID else { return nil }
        guard let subscription = try subscriptions.record(id: subscriptionID) else {
            throw WorkspaceError.subscriptionNotFound(subscriptionID)
        }
        let name = profile.nodeName ?? ""
        guard let node = subscription.nodes.first(where: { $0.name == name }) else {
            throw WorkspaceError.nodeNotFound(subscription: subscription.name, node: name)
        }
        return (subscription, node)
    }
}

public enum WorkspaceError: Error, Equatable {
    case alreadyRunning(UUID)
    case subscriptionNotFound(UUID)
    case nodeNotFound(subscription: String, node: String)
    case extensionSourceNotFound(String)
    case invalidExtensionManifest
    case unsupportedExtensionManifestVersion(Double)
    case extensionAlreadyInstalled(String)
    case extensionDowngradeNotAllowed(name: String, installedVersion: String, candidateVersion: String)
    case extensionNotFound(UUID)
    case extensionNameNotFound(String)
    case extensionAmbiguousName(String)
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

public struct SafarierExtensionRecord: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public var version: String
    public var manifestVersion: Double
    public var enabledProfileIDs: Set<UUID>
    public var isEnabledGlobally: Bool
    public var disabledProfileIDs: Set<UUID>
    public var logicalID: String?

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case version
        case manifestVersion
        case enabledProfileIDs
        case isEnabledGlobally
        case disabledProfileIDs
        case logicalID
    }

    public init(
        id: UUID = UUID(),
        name: String,
        version: String,
        manifestVersion: Double,
        enabledProfileIDs: Set<UUID> = [],
        isEnabledGlobally: Bool = false,
        disabledProfileIDs: Set<UUID> = [],
        logicalID: String? = nil
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.manifestVersion = manifestVersion
        self.enabledProfileIDs = enabledProfileIDs
        self.isEnabledGlobally = isEnabledGlobally
        self.disabledProfileIDs = disabledProfileIDs
        self.logicalID = logicalID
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
    }

    /// 判断该扩展在指定环境下是否实际生效。
    public func isEnabled(for profileID: UUID) -> Bool {
        isEnabledGlobally ? !disabledProfileIDs.contains(profileID) : enabledProfileIDs.contains(profileID)
    }

    /// 返回该扩展在指定环境下的详细作用域状态。
    public func scopeState(for profileID: UUID) -> ExtensionProfileScopeState {
        if isEnabledGlobally {
            return disabledProfileIDs.contains(profileID) ? .globalDisabledForProfile : .globalInherited
        }
        return enabledProfileIDs.contains(profileID) ? .profileEnabled : .disabled
    }
}
