import AppKit
import Foundation
import SafarierCore

/// 独立扩展工作台的两个子分页。
enum ExtensionsWorkspaceTab: Hashable, Sendable {
    case installed
    case discover
}

/// 发现页扩展相对当前已安装库的安装与升级状态。
enum DiscoveredExtensionInstallState: Equatable, Sendable {
    case notInstalled
    case installed(SafarierExtensionRecord)
    case upgradeAvailable(installed: SafarierExtensionRecord, newVersion: String)
    case olderThanInstalled(installed: SafarierExtensionRecord)
}

@MainActor
extension ManagerModel {
    // MARK: - 初始化辅助与工作台导航

    static func makeExtensionDiscoveryReport(
        extensionDiscovery: (@Sendable () -> [DiscoveredLocalExtension])?,
        extensionDiscoveryReport: (@Sendable ([URL]) -> LocalExtensionDiscoveryReport)?
    ) -> @Sendable ([URL]) -> LocalExtensionDiscoveryReport {
        if let extensionDiscoveryReport {
            return extensionDiscoveryReport
        }
        if let extensionDiscovery {
            return { _ in
                LocalExtensionDiscoveryReport(extensions: extensionDiscovery(), restrictedSources: [])
            }
        }
        return { additionalDirs in
            LocalExtensionDiscovery.default.discoverAllWithReport(additionalDirectories: additionalDirs)
        }
    }

    static func loadAuthorizedExtensionScanDirectories(for workspace: SafarierWorkspace) -> [URL] {
        let savedPaths = UserDefaults.standard.stringArray(forKey: authorizedScanDirsDefaultsKey(for: workspace)) ?? []
        return savedPaths.map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    var isViewingExtensions: Bool {
        selection == .extensions
    }

    /// 打开独立「扩展工作台」并定位到指定分页（已安装 / 发现本机扩展）。
    func openExtensionsWorkspace(tab: ExtensionsWorkspaceTab = .installed) {
        extensionsWorkspaceTab = tab
        selection = .extensions
    }

    /// 在环境详情与独立「扩展工作台」之间切换，返回时尽量恢复上次选中的环境。
    func toggleExtensionsWorkspace() {
        if isViewingExtensions {
            restoreLastSelectedProfile()
        } else {
            selection = .extensions
        }
    }

    // MARK: - 跨进程同步监听

    /// 监听同工作目录的扩展库与 Userscripts 目录跨进程变更通知，确保浏览器或 CLI 修改后管理器即时刷新。
    func startObservingExtensionsSync() {
        stopObservingExtensionsSync()
        extensionsSyncObserver = DistributedNotificationCenter.default().addObserver(
            forName: ExtensionsSyncNotification.notificationName,
            object: ExtensionsSyncNotification.workspaceScope(for: workspace.root),
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reloadExtensions() }
        }
        userscriptsSyncObserver = DistributedNotificationCenter.default().addObserver(
            forName: UserscriptsNativeHost.saveLocationChangedNotification,
            object: UserscriptsNativeHost.notificationScope(for: workspace.root),
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshUserscriptsDirectoryStatus() }
        }
    }

    func stopObservingExtensionsSync() {
        if let extensionsSyncObserver {
            DistributedNotificationCenter.default().removeObserver(extensionsSyncObserver)
            self.extensionsSyncObserver = nil
        }
        if let userscriptsSyncObserver {
            DistributedNotificationCenter.default().removeObserver(userscriptsSyncObserver)
            self.userscriptsSyncObserver = nil
        }
    }

    // MARK: - 扩展库读写与作用域管理

    func reloadExtensions() {
        do {
            let loaded = try workspace.extensionRecords()
            if loaded != extensions {
                extensions = loaded
            }
        } catch {
            if !extensions.isEmpty {
                extensions = []
            }
            if message == nil {
                report(L10n.text("读取扩展列表失败"), error)
            }
        }
        refreshUserscriptsDirectoryStatus()
    }

    /// 导入或原地升级扩展（支持解包目录、`.app`、`.appex`、`.zip`、`.crx`）；升级时保留原有启用作用域并失效旧图标缓存。
    @discardableResult
    func importExtension(
        from url: URL,
        logicalID: String? = nil,
        enableFor profileID: UUID? = nil
    ) -> ExtensionImportResult? {
        do {
            let result = try workspace.importOrUpgradeExtension(from: url, logicalID: logicalID)
            if case .upgraded = result.action {
                ExtensionIconCache.shared.invalidateInstalledIcon(for: result.record.id)
            }
            do {
                if let profileID {
                    try workspace.enableExtension(result.record.id, for: profileID)
                }
            } catch {
                reloadExtensions()
                report(L10n.text("启用扩展「%@」失败", result.record.name), error)
                return result
            }
            reloadExtensions()
            return result
        } catch {
            report(L10n.text("导入扩展失败"), error)
            return nil
        }
    }

    func setExtension(_ record: SafarierExtensionRecord, enabled: Bool, for profileID: UUID) {
        do {
            if enabled {
                try workspace.enableExtension(record.id, for: profileID)
            } else {
                try workspace.disableExtension(record.id, for: profileID)
            }
            reloadExtensions()
        } catch {
            report(
                enabled ? L10n.text("启用扩展「%@」失败", record.name) : L10n.text("停用扩展「%@」失败", record.name),
                error
            )
        }
    }

    func setExtensionGlobal(_ record: SafarierExtensionRecord, enabled: Bool) {
        do {
            try workspace.setGlobalExtension(record.id, enabled: enabled)
            reloadExtensions()
        } catch {
            report(
                enabled ? L10n.text("全局启用扩展「%@」失败", record.name) : L10n.text("取消全局扩展「%@」失败", record.name),
                error
            )
        }
    }

    func removeExtension(_ record: SafarierExtensionRecord) {
        do {
            _ = try workspace.removeExtension(id: record.id)
            ExtensionIconCache.shared.invalidateInstalledIcon(for: record.id)
            reloadExtensions()
        } catch {
            report(L10n.text("卸载扩展「%@」失败", record.name), error)
        }
    }

    func isExtensionEnabled(_ record: SafarierExtensionRecord, for profileID: UUID) -> Bool {
        let latest = extensions.first(where: { $0.id == record.id }) ?? record
        return latest.isEnabled(for: profileID)
    }

    func extensionScopeState(_ record: SafarierExtensionRecord, for profileID: UUID) -> ExtensionProfileScopeState {
        let latest = extensions.first(where: { $0.id == record.id }) ?? record
        return latest.scopeState(for: profileID)
    }

    func effectiveExtensionCount(for profileID: UUID) -> Int {
        extensions.filter { $0.isEnabled(for: profileID) }.count
    }

    // MARK: - 本机发现匹配与一键导入 / 原地升级

    /// 按 `logicalID`（优先）或大小写不敏感名称匹配已安装扩展，并结合语义版本比较返回四态结果。
    func installState(for item: DiscoveredLocalExtension) -> DiscoveredExtensionInstallState {
        guard let installed = matchingInstalledExtension(for: item) else {
            return .notInstalled
        }
        switch ExtensionVersion.compare(item.version, installed.version) {
        case .orderedSame:
            return .installed(installed)
        case .orderedDescending:
            return .upgradeAvailable(installed: installed, newVersion: item.version)
        case .orderedAscending:
            return .olderThanInstalled(installed: installed)
        }
    }

    func importedExtensionRecord(matching item: DiscoveredLocalExtension) -> SafarierExtensionRecord? {
        switch installState(for: item) {
        case .installed(let record), .olderThanInstalled(let record):
            return record
        case .notInstalled, .upgradeAvailable:
            return nil
        }
    }

    func isDiscoveredExtensionImported(_ item: DiscoveredLocalExtension) -> Bool {
        importedExtensionRecord(matching: item) != nil
    }

    @discardableResult
    func importDiscoveredExtension(
        _ item: DiscoveredLocalExtension,
        enableFor profileID: UUID? = nil
    ) -> ExtensionImportResult? {
        importExtension(from: item.resourceURL, logicalID: item.logicalID, enableFor: profileID)
    }

    private func matchingInstalledExtension(for item: DiscoveredLocalExtension) -> SafarierExtensionRecord? {
        let candidateID = Self.normalizedLogicalID(item.logicalID)
        if let candidateID,
           let matchedByID = extensions.first(where: { Self.normalizedLogicalID($0.logicalID) == candidateID }) {
            return matchedByID
        }
        let normalizedName = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
        // 与 SafarierWorkspace 保持一致：互异非空 logicalID 不按名称互相匹配。
        return extensions.first { record in
            let existingID = Self.normalizedLogicalID(record.logicalID)
            if candidateID != nil && existingID != nil {
                return false
            }
            return record.name.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(normalizedName) == .orderedSame
        }
    }

    private static func normalizedLogicalID(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - 授权目录与按需后台发现

    private static func authorizedScanDirsDefaultsKey(for workspace: SafarierWorkspace) -> String {
        "SafarierAuthorizedExtensionScanDirs.\(workspace.root.standardizedFileURL.path)"
    }

    /// 记录用户通过系统文件选择框授权的浏览器扩展目录，并立即重新扫描。
    func authorizeExtensionScanDirectory(_ directoryURL: URL) {
        let standardized = directoryURL.standardizedFileURL
        if !authorizedExtensionScanDirectories.contains(standardized) {
            authorizedExtensionScanDirectories.append(standardized)
            UserDefaults.standard.set(
                authorizedExtensionScanDirectories.map(\.path),
                forKey: Self.authorizedScanDirsDefaultsKey(for: workspace)
            )
        }
        discoverLocalExtensions(force: true)
    }

    /// 按需触发一次本机扩展后台浅层扫描；已缓存或正在扫描时不重复执行。
    func discoverLocalExtensionsIfNeeded() {
        guard !hasCompletedExtensionDiscovery && !isDiscoveringExtensions else { return }
        discoverLocalExtensions(force: false)
    }

    /// 在后台线程执行本机扩展发现并测量耗时；连续触发时取消旧任务并以代数校验防止旧结果覆盖新结果。
    func discoverLocalExtensions(force: Bool = false) {
        if !force, hasCompletedExtensionDiscovery || isDiscoveringExtensions {
            return
        }
        discoveryTask?.cancel()
        discoveryGeneration &+= 1
        let generation = discoveryGeneration
        let discover = extensionDiscoveryReport
        let extraDirs = authorizedExtensionScanDirectories
        isDiscoveringExtensions = true

        discoveryTask = Task.detached(priority: .userInitiated) { [weak self] in
            let startedAt = ContinuousClock.now
            let report = discover(extraDirs)
            let elapsed = startedAt.duration(to: .now)
            let durationMs = max(
                0,
                Int((Double(elapsed.components.seconds) * 1000.0)
                    + (Double(elapsed.components.attoseconds) / 1_000_000_000_000_000.0))
            )
            guard !Task.isCancelled else { return }
            await self?.finishExtensionDiscovery(report: report, durationMs: durationMs, generation: generation)
        }
    }

    private func finishExtensionDiscovery(
        report: LocalExtensionDiscoveryReport,
        durationMs: Int,
        generation: UInt64
    ) {
        guard generation == discoveryGeneration else { return }
        discoveredExtensions = report.extensions
        restrictedExtensionSources = report.restrictedSources
        lastExtensionDiscoveryDurationMs = durationMs
        hasCompletedExtensionDiscovery = true
        isDiscoveringExtensions = false
        discoveryTask = nil
    }

    // MARK: - Userscripts 脚本目录状态

    /// 后台按需刷新 Userscripts 脚本目录状态（仅在已安装 Userscripts 时执行，避免主线程 I/O 与无意义的容器探测）。
    func refreshUserscriptsDirectoryStatus() {
        guard extensions.contains(where: { UserscriptsNativeHost.isUserscriptsExtensionName($0.name) }) else {
            userscriptsStatusTask?.cancel()
            userscriptsDirectoryStatus = nil
            return
        }
        userscriptsStatusTask?.cancel()
        let root = workspace.root
        userscriptsStatusTask = Task.detached(priority: .utility) { [weak self] in
            let status = UserscriptsNativeHost(workspaceRoot: root).directoryStatus()
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                self?.userscriptsDirectoryStatus = status
            }
        }
    }

    /// 关联或更换全局 Userscripts 脚本目录，并跨进程立即通知运行中的浏览器窗口刷新。
    func setUserscriptsSaveLocation(_ directoryURL: URL) {
        let host = UserscriptsNativeHost(workspaceRoot: workspace.root)
        do {
            try host.setSaveLocation(directoryURL)
            refreshUserscriptsDirectoryStatus()
            UserscriptsNativeHost.postSaveLocationChanged(for: workspace.root)
        } catch {
            report(L10n.text("设置 Userscripts 脚本目录失败"), error)
        }
    }

    /// 在 Finder 中打开当前 Userscripts 脚本目录。
    func openUserscriptsDirectory() {
        let host = UserscriptsNativeHost(workspaceRoot: workspace.root)
        guard let dir = try? host.currentScriptsDirectory() else { return }
        NSWorkspace.shared.open(dir)
    }
}
