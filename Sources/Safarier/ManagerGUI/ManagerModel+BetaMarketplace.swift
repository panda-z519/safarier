import AppKit
import Foundation
import SafarierCore
import SafarierNetwork
import SafarierWebKit

/// 携带实例令牌的异步任务句柄，避免取消或重开后旧任务 `defer` 误删新任务防重入锁。
struct BetaTrackedTask {
    let token: UUID
    let task: Task<Void, Never>
}

/// 线程安全追踪 `$TMPDIR/safarier-beta-dl-*` 下载暂存目录，确保 `ManagerModel.deinit` 与应用退出时零残留。
final class BetaStagingDirectoryTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var directories: Set<URL> = []

    func register(_ directory: URL) {
        lock.withLock {
            _ = directories.insert(directory)
        }
    }

    func unregister(_ directory: URL) {
        lock.withLock {
            _ = directories.remove(directory)
        }
    }

    func cleanup(_ directory: URL?) {
        guard let directory else { return }
        unregister(directory)
        try? FileManager.default.removeItem(at: directory)
    }

    func cleanupAll() {
        let targets: [URL] = lock.withLock {
            let copy = Array(directories)
            directories.removeAll()
            return copy
        }
        for dir in targets {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    var trackedDirectories: Set<URL> {
        lock.withLock { directories }
    }

    deinit {
        cleanupAll()
    }
}

/// 商店链接 / 开源包 / 本地包四层实时体检状态。
struct BetaPackageCheckState: Equatable, Sendable {
    var id: UUID = UUID()
    var inputDisplay: String
    var candidateName: String
    var candidateVersion: String
    var origin: BetaMarketOrigin
    var logicalID: String? = nil
    var sourceFileURL: URL?
    var temporaryCleanupDirectory: URL?
    var isRunning: Bool
    var isLoaded: Bool
    var evaluation: BetaCompatibilityEvaluation
}

/// 油猴脚本安装前高危权限 / 全站匹配 / 覆盖或降级知情确认数据模型。
struct PendingBetaUserscriptConfirmation: Identifiable, Equatable, Sendable {
    let id: UUID
    let sourceItemID: String?
    let displayName: String
    let content: String
    let preview: UserscriptInstallPreview
    let hasAllSitesMatch: Bool

    init(
        id: UUID = UUID(),
        sourceItemID: String?,
        displayName: String,
        content: String,
        preview: UserscriptInstallPreview,
        hasAllSitesMatch: Bool
    ) {
        self.id = id
        self.sourceItemID = sourceItemID
        self.displayName = displayName
        self.content = content
        self.preview = preview
        self.hasAllSitesMatch = hasAllSitesMatch
    }
}

/// 捕获结构化第 4 层预检报告的并发安全容器，用于桥接 `evaluateLocalPackage` 回调。
private final class PreflightReportBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: WebExtensionPreflightReport?

    func set(_ report: WebExtensionPreflightReport) {
        lock.withLock { stored = report }
    }

    func get() -> WebExtensionPreflightReport? {
        lock.withLock { stored }
    }
}

@MainActor
extension ManagerModel {
    // MARK: - 懒加载与配置损坏保护

    /// 按需懒加载外接市场内置目录与持久化配置（避开 `ManagerModel.init` 冷启动主线程同步锁盘）。
    func ensureBetaMarketplaceReady() {
        guard AboutAndUpdateController.isPrereleaseBuild else { return }
        ensureBetaCatalogsLoaded()
        loadBetaMarketplaceSettingsIfNeededAsync()
    }

    func ensureBetaCatalogsLoaded() {
        guard !hasLoadedBetaCatalogs else { return }
        hasLoadedBetaCatalogs = true
        if betaMarketplaceItems.isEmpty {
            betaMarketplaceItems = BetaExtensionCatalog.builtInItems()
        }
        if betaUserscriptItems.isEmpty {
            betaUserscriptItems = BetaScriptCatClient.builtInFeaturedScripts()
        }
    }

    /// 后台按需加载 `beta-marketplace.json`，区分正常加载、首次不存在与文件损坏。
    func loadBetaMarketplaceSettingsIfNeededAsync() {
        guard !hasLoadedBetaMarketplaceSettings, betaSettingsLoadTask == nil else { return }
        betaSettingsLoadGeneration &+= 1
        let expectedGen = betaSettingsLoadGeneration
        let store = betaMarketplaceSettingsStore
        betaSettingsLoadTask = Task { [weak self] in
            let outcome = await Task.detached(priority: .userInitiated) {
                store.loadResult()
            }.value
            guard let self, !Task.isCancelled, self.betaSettingsLoadGeneration == expectedGen else { return }
            self.betaSettingsLoadTask = nil
            self.applyBetaSettingsLoadOutcome(outcome)
        }
    }

    /// 同步读取一次配置（仅在用户显式点击启用/开关且异步尚未完成时调用，确保状态真源不丢失）。
    private func loadBetaMarketplaceSettingsIfNeededSync() {
        guard !hasLoadedBetaMarketplaceSettings else { return }
        betaSettingsLoadTask?.cancel()
        betaSettingsLoadTask = nil
        betaSettingsLoadGeneration &+= 1
        let outcome = betaMarketplaceSettingsStore.loadResult()
        applyBetaSettingsLoadOutcome(outcome)
    }

    private func applyBetaSettingsLoadOutcome(_ outcome: BetaMarketplaceSettingsLoadOutcome) {
        hasLoadedBetaMarketplaceSettings = true
        switch outcome {
        case .loaded(let settings), .notFound(let settings):
            betaMarketplaceSettings = settings
            isBetaMarketplaceSettingsCorrupted = false
            betaMarketplaceSettingsCorruptedDetail = nil
        case .corrupted(let fallback, let errorDescription):
            betaMarketplaceSettings = fallback
            isBetaMarketplaceSettingsCorrupted = true
            let sanitized = Self.sanitizeBetaErrorText(errorDescription)
            betaMarketplaceSettingsCorruptedDetail = sanitized
            showExtensionBanner(
                ExtensionActionBanner(
                    title: L10n.text("检测到测试版市场配置文件损坏"),
                    detail: L10n.text("已保留原配置文件未做静默覆写，可在外接市场顶部或模块管理中备份并重置。")
                )
            )
        }
    }

    /// 原子保存测试版配置；当原文件损坏且未显式要求覆盖时拒绝静默覆写并提示用户。
    @discardableResult
    private func persistBetaMarketplaceSettings(forceOverwriteCorrupted: Bool = false) -> Bool {
        do {
            try betaMarketplaceSettingsStore.save(
                betaMarketplaceSettings,
                forceOverwriteCorrupted: forceOverwriteCorrupted
            )
            if forceOverwriteCorrupted {
                isBetaMarketplaceSettingsCorrupted = false
                betaMarketplaceSettingsCorruptedDetail = nil
            }
            return true
        } catch BetaMarketplaceSettingsStoreError.corruptedExistingFile {
            isBetaMarketplaceSettingsCorrupted = true
            showExtensionBanner(
                ExtensionActionBanner(
                    title: L10n.text("未覆写损坏的测试版配置文件"),
                    detail: L10n.text("原配置文件解析失败已被保护，请点击「备份并重置配置」后再保存更改。")
                )
            )
            return false
        } catch {
            presentBetaFailure(
                title: L10n.text("保存测试版外接市场配置失败"),
                detail: Self.sanitizeBetaErrorText(error.localizedDescription)
            )
            return false
        }
    }

    /// 显式备份损坏的 `beta-marketplace.json` 至 `.corrupted` 后重置为干净配置。
    func resetCorruptedBetaMarketplaceSettings() {
        betaMarketplaceSettings = BetaMarketplaceSettings(
            isEnabled: betaMarketplaceSettings.isEnabled,
            hasAcceptedBetaNotice: betaMarketplaceSettings.hasAcceptedBetaNotice
        )
        if persistBetaMarketplaceSettings(forceOverwriteCorrupted: true) {
            showExtensionBanner(
                ExtensionActionBanner(
                    title: L10n.text("已备份并重置测试版市场配置"),
                    detail: L10n.text("原损坏文件已备份留存，新配置已安全写入。")
                )
            )
        }
    }

    // MARK: - 测试版模块可插拔生命周期

    /// 从主窗口快捷直达扩展中心的「外接市场 · Beta」分页；正式版构建统一安全回退至「已安装」分页。
    func openBetaMarketplaceTab() {
        guard AboutAndUpdateController.isPrereleaseBuild else {
            openExtensionsWorkspace(tab: .installed)
            return
        }
        ensureBetaMarketplaceReady()
        selection = .extensions
        extensionsWorkspaceTab = .betaMarketplace
        reloadExtensions()
        if !hasCompletedExtensionDiscovery && !isDiscoveringExtensions {
            discoverLocalExtensions(force: false)
        }
    }

    /// 用户请求启用测试版外接市场：首次启用先弹测试版知情告知窗，确认过则直接挂载。
    func requestEnableBetaMarketplace() {
        guard AboutAndUpdateController.isPrereleaseBuild else { return }
        ensureBetaCatalogsLoaded()
        loadBetaMarketplaceSettingsIfNeededSync()
        if betaMarketplaceSettings.hasAcceptedBetaNotice {
            setBetaMarketplaceEnabled(true)
        } else {
            showingBetaOptInAlert = true
        }
    }

    /// 用户在知情弹窗点击确认后启用测试版外接市场。
    func confirmEnableBetaMarketplaceFromNotice() {
        guard AboutAndUpdateController.isPrereleaseBuild else { return }
        ensureBetaCatalogsLoaded()
        loadBetaMarketplaceSettingsIfNeededSync()
        betaMarketplaceSettings.hasAcceptedBetaNotice = true
        showingBetaOptInAlert = false
        setBetaMarketplaceEnabled(true)
    }

    /// 挂载或拔出测试版外接市场：停用时取消进行中任务、清理临时包、退回「已安装」分页，
    /// 并保留已加载进现有扩展库的扩展继续正常运行。
    func setBetaMarketplaceEnabled(_ enabled: Bool) {
        if enabled {
            guard AboutAndUpdateController.isPrereleaseBuild else { return }
            ensureBetaCatalogsLoaded()
        }
        loadBetaMarketplaceSettingsIfNeededSync()
        betaMarketplaceSettings.isEnabled = enabled
        _ = persistBetaMarketplaceSettings()

        if !enabled {
            betaLocalScanTask?.cancel()
            betaLocalScanTask = nil
            betaLocalScanGeneration &+= 1
            isScanningBetaLocalExtensions = false
            betaOnlineSearchTask?.cancel()
            betaOnlineSearchTask = nil
            betaOnlineSearchGeneration &+= 1
            isSearchingBetaOnlineExtensions = false
            betaOnlineExtensionItems = []
            betaOnlineSearchQuery = ""
            betaOnlineSearchError = nil
            betaUserscriptFetchTask?.cancel()
            betaUserscriptFetchTask = nil
            betaUserscriptFetchGeneration &+= 1
            isLoadingBetaUserscripts = false
            hasLoadedLiveBetaUserscripts = false
            betaUserscriptLoadedQuery = ""
            selectedBetaUserscriptSource = .all
            betaUserscriptLoadedSource = .all
            betaUserscriptError = nil
            betaPackageLoadTask?.task.cancel()
            betaPackageLoadTask = nil
            for entry in betaMarketLoadTasks.values {
                entry.task.cancel()
            }
            betaMarketLoadTasks.removeAll()
            loadingBetaMarketItemIDs.removeAll()
            for entry in betaUserscriptInstallTasks.values {
                entry.task.cancel()
            }
            betaUserscriptInstallTasks.removeAll()
            installingBetaUserscriptIDs.removeAll()
            pendingBetaPartialConfirmationItem = nil
            pendingBetaUserscriptConfirmation = nil
            cancelBetaPackageCheck()
            if extensionsWorkspaceTab == .betaMarketplace {
                extensionsWorkspaceTab = .installed
            }
            if !hasInstalledUserscriptsExtension {
                clearUserscriptsState()
                userscriptsDirectoryStatus = nil
            }
            showExtensionBanner(
                ExtensionActionBanner(
                    title: L10n.text("已停用测试版外接市场"),
                    detail: L10n.text("已停用外接扩展市场并清理临时缓存，已加载的扩展会继续保留运行，可随时重新启用。")
                )
            )
        } else {
            extensionsWorkspaceTab = .betaMarketplace
            refreshUserscriptsDirectoryStatus(allowWithoutExtension: true)
            refreshUserscriptsState(allowWithoutExtension: true)
            showExtensionBanner(
                ExtensionActionBanner(
                    title: L10n.text("已启用测试版外接市场"),
                    detail: L10n.text("默认优先展示符合 Safari 要求的扩展，可随时停用并回到纯 Safari 体验。")
                )
            )
        }
    }

    // MARK: - 安全打开外部 HTTPS 页面

    /// 二次校验目标 URL 满足安全 HTTPS 约束（禁非 HTTPS、禁凭据、禁私网/环回）后再交付系统打开。
    @discardableResult
    func openSafeHTTPSURL(_ rawURLString: String?) -> Bool {
        guard let rawURLString,
              let url = URL(string: rawURLString.trimmingCharacters(in: .whitespacesAndNewlines)),
              BetaMarketURLResolver.isSafeHTTPSURL(url) else {
            return false
        }
        return NSWorkspace.shared.open(url)
    }

    // MARK: - 安装状态计算与第 4 层结构化预检

    func betaMarketInstallState(for item: BetaMarketExtensionItem) -> BetaMarketInstallState {
        BetaExtensionCompatibilityGate.resolveInstallState(for: item, in: extensions)
    }

    private func effectiveDetailedPreflight() -> @Sendable (URL) async -> WebExtensionPreflightReport {
        if let legacy = betaEnginePreflight {
            return { url in
                WebExtensionPreflightReport(blockingError: await legacy(url))
            }
        }
        return betaEnginePreflightDetailed
    }

    /// 复用 Core 四层门禁并接入 WebKit 结构化第 4 层预检：
    /// 若存在非致命引擎告警（`warnings` 非空），自动将原本 `.compatible` 结论降级为 `.partial` 并附脱敏告警明细。
    nonisolated private static func evaluatePackageWithDetailedPreflight(
        at sourceURL: URL,
        origin: BetaMarketOrigin,
        category: BetaMarketCategory = .efficiency,
        preflight: @escaping @Sendable (URL) async -> WebExtensionPreflightReport
    ) async -> (manifest: WebExtensionManifest?, evaluation: BetaCompatibilityEvaluation) {
        let reportBox = PreflightReportBox()
        let (manifest, baseEvaluation) = await BetaExtensionCompatibilityGate.evaluateLocalPackage(
            at: sourceURL,
            origin: origin,
            category: category,
            enginePreflight: { resourceRoot in
                let report = await preflight(resourceRoot)
                reportBox.set(report)
                return report.blockingError
            }
        )

        guard baseEvaluation.verdict != .incompatible,
              let detailed = reportBox.get(),
              !detailed.warnings.isEmpty else {
            return (manifest, baseEvaluation)
        }

        var mergedDegraded = baseEvaluation.degradedCapabilities
        var seen = Set(mergedDegraded)
        for warning in detailed.warnings {
            let cleaned = sanitizeBetaErrorText(warning)
            guard !cleaned.isEmpty, seen.insert(cleaned).inserted else { continue }
            mergedDegraded.append(cleaned)
        }

        var layers = baseEvaluation.layers
        if layers.count >= 4 {
            let warningDetail = detailed.warnings
                .map { sanitizeBetaErrorText($0) }
                .filter { !$0.isEmpty }
                .joined(separator: "；")
            layers[3] = BetaCompatibilityLayerStep(
                title: L10n.text("4. Safari 引擎装载预检"),
                status: .warning,
                detail: warningDetail.isEmpty
                    ? L10n.text("Safari 引擎预演存在非致命兼容告警，部分辅助能力可能受限")
                    : warningDetail
            )
        }

        let downgraded = BetaCompatibilityEvaluation(
            verdict: .partial,
            coreCapabilities: baseEvaluation.coreCapabilities,
            degradedCapabilities: mergedDegraded,
            blockReason: nil,
            alternativeHint: baseEvaluation.alternativeHint,
            requiresNativeHost: baseEvaluation.requiresNativeHost,
            layers: layers
        )
        return (manifest, downgraded)
    }

    // MARK: - 加载候选扩展（实例令牌防重入 + 结构化第 4 层预检 + 实机降级强拦截确认）

    func startLoadBetaMarketItem(_ item: BetaMarketExtensionItem, allowPartialConfirmed: Bool = false) {
        guard betaMarketLoadTasks[item.id] == nil else { return }
        let token = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.betaMarketLoadTasks[item.id]?.token == token {
                    self.betaMarketLoadTasks.removeValue(forKey: item.id)
                }
            }
            await self.loadBetaMarketItem(item, allowPartialConfirmed: allowPartialConfirmed, taskToken: token)
        }
        betaMarketLoadTasks[item.id] = BetaTrackedTask(token: token, task: task)
    }

    func loadBetaMarketItem(
        _ item: BetaMarketExtensionItem,
        allowPartialConfirmed: Bool = false,
        taskToken: UUID? = nil
    ) async {
        guard !loadingBetaMarketItemIDs.contains(item.id) else { return }
        guard item.evaluation.verdict != .incompatible else { return }

        // 1. 若有本机已发现路径，直接走本地四层门禁 + 入库
        if let localPath = item.localPath {
            let localURL = URL(fileURLWithPath: localPath)
            await loadValidatedBetaSource(
                item: item,
                sourceURL: localURL,
                cleanupDirectory: nil,
                allowPartialConfirmed: allowPartialConfirmed,
                taskToken: taskToken
            )
            return
        }

        // 2. 若有官方直链（Chrome/Edge CRX 或开源发布包），经独立无 Cookie 流式会话下载并走四层门禁
        if let downloadString = item.downloadURL, let downloadURL = URL(string: downloadString) {
            loadingBetaMarketItemIDs.insert(item.id)
            defer {
                if taskToken == nil || betaMarketLoadTasks[item.id]?.token == taskToken {
                    loadingBetaMarketItemIDs.remove(item.id)
                }
            }

            let sessionConfig = betaDownloadSessionConfiguration
            let tracker = betaStagingTracker
            let downloaded: (fileURL: URL, cleanupDir: URL)
            do {
                let pathExt = downloadURL.pathExtension.lowercased()
                let ext: String
                switch pathExt {
                case "zip": ext = "zip"
                case "xpi": ext = "xpi"
                default: ext = "crx"
                }
                downloaded = try await Self.downloadBetaPackageToPrivateStaging(
                    from: downloadURL,
                    fileExtension: ext,
                    tracker: tracker,
                    sessionConfiguration: sessionConfig
                )
            } catch {
                guard !Task.isCancelled else { return }
                presentBetaFailure(
                    title: L10n.text("获取扩展包「%@」失败", item.name),
                    detail: Self.sanitizeBetaErrorText(error.localizedDescription)
                )
                return
            }

            guard !Task.isCancelled else {
                tracker.cleanup(downloaded.cleanupDir)
                return
            }

            await runGateAndImport(
                item: item,
                sourceURL: downloaded.fileURL,
                cleanupDirectory: downloaded.cleanupDir,
                allowPartialConfirmed: allowPartialConfirmed
            )
            return
        }

        // 3. 无直链的商店条目：安全校验 HTTPS 后在浏览器打开官方商店页并引导使用「本地包 / 链接」
        if openSafeHTTPSURL(item.storePageURL) {
            showExtensionBanner(
                ExtensionActionBanner(
                    title: L10n.text("已打开「%@」官方商店页", item.name),
                    detail: L10n.text("复制该扩展页面链接或下载本地扩展包后，可在「本地包 / 链接」中直接检测并加载。")
                )
            )
        }
    }

    private func loadValidatedBetaSource(
        item: BetaMarketExtensionItem,
        sourceURL: URL,
        cleanupDirectory: URL?,
        allowPartialConfirmed: Bool,
        taskToken: UUID?
    ) async {
        loadingBetaMarketItemIDs.insert(item.id)
        defer {
            if taskToken == nil || betaMarketLoadTasks[item.id]?.token == taskToken {
                loadingBetaMarketItemIDs.remove(item.id)
            }
        }
        await runGateAndImport(
            item: item,
            sourceURL: sourceURL,
            cleanupDirectory: cleanupDirectory,
            allowPartialConfirmed: allowPartialConfirmed
        )
    }

    private func runGateAndImport(
        item: BetaMarketExtensionItem,
        sourceURL: URL,
        cleanupDirectory: URL?,
        allowPartialConfirmed: Bool
    ) async {
        let tracker = betaStagingTracker
        defer {
            tracker.cleanup(cleanupDirectory)
        }

        let preflight = effectiveDetailedPreflight()
        let (_, evaluation) = await Task.detached(priority: .userInitiated) {
            await Self.evaluatePackageWithDetailedPreflight(
                at: sourceURL,
                origin: item.origin,
                category: item.category,
                preflight: preflight
            )
        }.value

        guard !Task.isCancelled else { return }

        guard evaluation.verdict != .incompatible else {
            // 静态通过但第 4 层 Safari 引擎预检失败时，回填卡片为置灰态，绝不写入正式扩展库
            updateBetaItemEvaluation(itemID: item.id, evaluation: evaluation)
            presentBetaFailure(
                title: L10n.text("「%@」未通过 Safari 兼容预检", item.name),
                detail: Self.sanitizeBetaErrorText(evaluation.blockReason ?? L10n.text("已中止入库并清理临时文件，卡片已自动置灰。"))
            )
            return
        }

        // 若精选清单原标为完全兼容、但本机实测降级为「部分受限」，拦截直入库并弹出两栏知情确认
        if evaluation.verdict == .partial && !allowPartialConfirmed {
            let updatedItem = updateBetaItemEvaluation(itemID: item.id, evaluation: evaluation) ?? item
            pendingBetaPartialConfirmationItem = updatedItem
            return
        }

        // 原生 Safari 优先去重保护
        if case .nativeSafariInstalled(let nativeRecord) = betaMarketInstallState(for: item) {
            showExtensionBanner(
                ExtensionActionBanner(
                    title: L10n.text("已保留原生 Safari 版「%@」", nativeRecord.name),
                    detail: L10n.text("当前已安装原生 Safari 版本（%@），已跳过外接包覆盖。", ExtensionVersion.displayString(nativeRecord.version))
                )
            )
            return
        }

        guard !Task.isCancelled else { return }

        let targetWorkspace = workspace
        do {
            let importResult = try await Task.detached(priority: .userInitiated) {
                try targetWorkspace.importOrUpgradeExtension(
                    from: sourceURL,
                    logicalID: item.logicalID,
                    allowSameVersionReinstall: false,
                    sourceKindOverride: item.origin.sourceKindValue,
                    allowCrossBrowserArchives: true,
                    rejectBuiltInChromiumApps: true
                )
            }.value
            // 一旦扩展已落盘，即便外层 UI 任务在收尾瞬间被取消，也必须刷新图标缓存与内存列表以对齐磁盘真源。
            ExtensionIconCache.shared.invalidateInstalledIcon(for: importResult.record.id)
            reloadExtensions()
            guard !Task.isCancelled else { return }
            showExtensionBanner(
                ExtensionActionBanner(
                    title: L10n.text("已加载「%@」为现有扩展", importResult.record.name),
                    detail: L10n.text("已归档至现有扩展中心，可统一设置全局启用或按环境独立开关。"),
                    quickGlobalRecordID: importResult.record.isEnabledGlobally ? nil : importResult.record.id
                )
            )
        } catch {
            guard !Task.isCancelled else { return }
            presentBetaFailure(
                title: L10n.text("加载扩展「%@」失败", item.name),
                detail: Self.sanitizeBetaErrorText(error.localizedDescription)
            )
        }
    }

    @discardableResult
    private func updateBetaItemEvaluation(itemID: String, evaluation: BetaCompatibilityEvaluation) -> BetaMarketExtensionItem? {
        func rebuild(_ old: BetaMarketExtensionItem) -> BetaMarketExtensionItem {
            BetaMarketExtensionItem(
                id: old.id,
                logicalID: old.logicalID,
                canonicalKey: old.canonicalKey,
                name: old.name,
                version: old.version,
                origin: old.origin,
                category: old.category,
                sourceLabel: old.sourceLabel,
                descriptionText: old.descriptionText,
                iconSymbol: old.iconSymbol,
                iconTintHex: old.iconTintHex,
                iconImageURL: old.iconImageURL,
                ratingText: old.ratingText,
                usersCountText: old.usersCountText,
                storePageURL: old.storePageURL,
                downloadURL: old.downloadURL,
                localPath: old.localPath,
                permissionsSummary: old.permissionsSummary,
                evaluation: evaluation
            )
        }
        var updatedItem: BetaMarketExtensionItem?
        if let idx = betaMarketplaceItems.firstIndex(where: { $0.id == itemID }) {
            let rebuilt = rebuild(betaMarketplaceItems[idx])
            betaMarketplaceItems[idx] = rebuilt
            updatedItem = rebuilt
        }
        if let idx = betaOnlineExtensionItems.firstIndex(where: { $0.id == itemID }) {
            let rebuilt = rebuild(betaOnlineExtensionItems[idx])
            betaOnlineExtensionItems[idx] = rebuilt
            if updatedItem == nil { updatedItem = rebuilt }
        }
        if let idx = betaLocalDiscoveredItems.firstIndex(where: { $0.id == itemID }) {
            let rebuilt = rebuild(betaLocalDiscoveredItems[idx])
            betaLocalDiscoveredItems[idx] = rebuilt
            if updatedItem == nil { updatedItem = rebuilt }
        }
        return updatedItem
    }

    // MARK: - 本机 Chrome / Edge 按需只读授权与扫描

    func authorizeAndScanLocalChromiumDirectory(_ directoryURL: URL) {
        loadBetaMarketplaceSettingsIfNeededSync()
        let standardized = directoryURL.standardizedFileURL.path
        if !betaMarketplaceSettings.authorizedLocalDirectories.contains(standardized) {
            betaMarketplaceSettings.authorizedLocalDirectories.append(standardized)
            _ = persistBetaMarketplaceSettings()
        }
        scanAuthorizedLocalChromiumDirectories()
    }

    /// 移除单个已授权本机目录（含失效目录），并刷新发现结果与告警列表。
    func removeAuthorizedLocalChromiumDirectory(_ path: String) {
        loadBetaMarketplaceSettingsIfNeededSync()
        betaMarketplaceSettings.authorizedLocalDirectories.removeAll { $0 == path }
        _ = persistBetaMarketplaceSettings()
        betaLocalInaccessibleDirectories.removeAll { $0 == path }
        scanAuthorizedLocalChromiumDirectories()
    }

    func scanAuthorizedLocalChromiumDirectories() {
        let dirs = betaMarketplaceSettings.authorizedLocalDirectories.map { URL(fileURLWithPath: $0, isDirectory: true) }
        guard !dirs.isEmpty else {
            betaLocalScanTask?.cancel()
            betaLocalScanTask = nil
            betaLocalScanGeneration &+= 1
            isScanningBetaLocalExtensions = false
            betaLocalDiscoveredItems = []
            betaLocalInaccessibleDirectories = []
            return
        }
        betaLocalScanTask?.cancel()
        betaLocalScanGeneration &+= 1
        let expectedGen = betaLocalScanGeneration
        isScanningBetaLocalExtensions = true

        betaLocalScanTask = Task { [weak self] in
            let report = await Task.detached(priority: .userInitiated) {
                BetaLocalChromiumDiscovery.discoverWithReport(inAuthorizedDirectories: dirs)
            }.value
            guard let self, !Task.isCancelled, self.betaLocalScanGeneration == expectedGen else { return }
            self.betaLocalDiscoveredItems = report.items
            self.betaLocalInaccessibleDirectories = report.inaccessibleDirectories
            self.isScanningBetaLocalExtensions = false
        }
    }

    // MARK: - 商店链接 / 开源包 / 本地包四层实时体检

    func runBetaPackageCheck(rawInput: String) {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        cancelBetaPackageCheck()

        // 本地路径（仅对绝对路径或 ~/ 路径检测，避免普通词误撞进程当前工作目录文件）
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~/") {
            let expandedLocalPath = (trimmed as NSString).expandingTildeInPath
            if FileManager.default.fileExists(atPath: expandedLocalPath) {
                let localURL = URL(fileURLWithPath: expandedLocalPath)
                startBetaLocalPackageCheck(
                    sourceURL: localURL,
                    display: trimmed,
                    origin: .openSource,
                    logicalID: nil,
                    cleanupDir: nil
                )
                return
            }
        }

        // 在线 Chrome / Edge 商店链接或开源发布链接
        guard let target = BetaMarketURLResolver.resolve(trimmed) else {
            let reason = L10n.text("仅支持有效的 Chrome 商店链接、Edge 商店链接、HTTPS 开源发布包（.zip / .crx / .xpi）或本地扩展包路径。")
            betaPackageCheckState = BetaPackageCheckState(
                inputDisplay: trimmed,
                candidateName: L10n.text("无法识别的来源"),
                candidateVersion: "—",
                origin: .openSource,
                logicalID: nil,
                sourceFileURL: nil,
                temporaryCleanupDirectory: nil,
                isRunning: false,
                isLoaded: false,
                evaluation: BetaCompatibilityEvaluation(
                    verdict: .incompatible,
                    blockReason: reason,
                    layers: [
                        BetaCompatibilityLayerStep(title: L10n.text("1. 环境与结构准入"), status: .failed, detail: reason),
                        BetaCompatibilityLayerStep(title: L10n.text("2. 核心能力与冲突检测"), status: .skipped, detail: L10n.text("已中止")),
                        BetaCompatibilityLayerStep(title: L10n.text("3. 辅助能力降级评估"), status: .skipped, detail: L10n.text("已中止")),
                        BetaCompatibilityLayerStep(title: L10n.text("4. Safari 引擎装载预检"), status: .skipped, detail: L10n.text("已中止")),
                    ]
                )
            )
            return
        }

        let (origin, downloadURL, ext, resolvedLogicalID): (BetaMarketOrigin, URL, String, String?)
        switch target {
        case .chromeStoreCRX(let extID, let dl):
            (origin, downloadURL, ext, resolvedLogicalID) = (.chrome, dl, "crx", "chromium:\(extID)")
        case .edgeStoreCRX(let extID, let dl):
            (origin, downloadURL, ext, resolvedLogicalID) = (.edge, dl, "crx", "chromium:\(extID)")
        case .openSourceArchive(let dl, let fileExt):
            (origin, downloadURL, ext, resolvedLogicalID) = (.openSource, dl, fileExt, nil)
        }

        betaPackageCheckGeneration &+= 1
        let expectedGen = betaPackageCheckGeneration
        let checkID = UUID()

        betaPackageCheckState = BetaPackageCheckState(
            id: checkID,
            inputDisplay: trimmed,
            candidateName: L10n.text("正在获取扩展包…"),
            candidateVersion: "…",
            origin: origin,
            logicalID: resolvedLogicalID,
            sourceFileURL: nil,
            temporaryCleanupDirectory: nil,
            isRunning: true,
            isLoaded: false,
            evaluation: BetaCompatibilityEvaluation(
                verdict: .compatible,
                layers: [
                    BetaCompatibilityLayerStep(title: L10n.text("1. 环境与结构准入"), status: .pending, detail: L10n.text("正在安全下载扩展包…")),
                    BetaCompatibilityLayerStep(title: L10n.text("2. 核心能力与冲突检测"), status: .pending, detail: L10n.text("等待下载完成")),
                    BetaCompatibilityLayerStep(title: L10n.text("3. 辅助能力降级评估"), status: .pending, detail: L10n.text("等待前一层完成")),
                    BetaCompatibilityLayerStep(title: L10n.text("4. Safari 引擎装载预检"), status: .pending, detail: L10n.text("等待前一层完成")),
                ]
            )
        )

        let sessionConfig = betaDownloadSessionConfiguration
        let tracker = betaStagingTracker
        betaPackageCheckTask = Task { [weak self] in
            guard let self else { return }
            do {
                let downloaded = try await Self.downloadBetaPackageToPrivateStaging(
                    from: downloadURL,
                    fileExtension: ext,
                    tracker: tracker,
                    sessionConfiguration: sessionConfig
                )
                guard !Task.isCancelled, self.betaPackageCheckGeneration == expectedGen else {
                    tracker.cleanup(downloaded.cleanupDir)
                    return
                }
                self.startBetaLocalPackageCheck(
                    sourceURL: downloaded.fileURL,
                    display: trimmed,
                    origin: origin,
                    logicalID: resolvedLogicalID,
                    cleanupDir: downloaded.cleanupDir
                )
            } catch {
                guard !Task.isCancelled, self.betaPackageCheckGeneration == expectedGen else { return }
                let failDetail = L10n.text("下载扩展包失败：%@", Self.sanitizeBetaErrorText(error.localizedDescription))
                self.betaPackageCheckState = BetaPackageCheckState(
                    id: checkID,
                    inputDisplay: trimmed,
                    candidateName: L10n.text("下载失败"),
                    candidateVersion: "—",
                    origin: origin,
                    logicalID: resolvedLogicalID,
                    sourceFileURL: nil,
                    temporaryCleanupDirectory: nil,
                    isRunning: false,
                    isLoaded: false,
                    evaluation: BetaCompatibilityEvaluation(
                        verdict: .incompatible,
                        blockReason: failDetail,
                        alternativeHint: L10n.text("请检查网络连接或改用本地扩展包直接检测。"),
                        layers: [
                            BetaCompatibilityLayerStep(title: L10n.text("1. 环境与结构准入"), status: .failed, detail: failDetail),
                            BetaCompatibilityLayerStep(title: L10n.text("2. 核心能力与冲突检测"), status: .skipped, detail: L10n.text("已中止")),
                            BetaCompatibilityLayerStep(title: L10n.text("3. 辅助能力降级评估"), status: .skipped, detail: L10n.text("已中止")),
                            BetaCompatibilityLayerStep(title: L10n.text("4. Safari 引擎装载预检"), status: .skipped, detail: L10n.text("未写入任何扩展文件")),
                        ]
                    )
                )
            }
        }
    }

    func startBetaLocalPackageCheck(
        sourceURL: URL,
        display: String,
        origin: BetaMarketOrigin,
        logicalID: String? = nil,
        cleanupDir: URL?
    ) {
        let tracker = betaStagingTracker
        betaPackageCheckTask?.cancel()
        if let oldState = betaPackageCheckState,
           !oldState.isRunning,
           !isLoadingCheckedBetaPackage,
           let oldCleanup = oldState.temporaryCleanupDirectory,
           oldCleanup != cleanupDir {
            tracker.cleanup(oldCleanup)
        }
        if let cleanupDir {
            tracker.register(cleanupDir)
        }

        betaPackageCheckGeneration &+= 1
        let expectedGen = betaPackageCheckGeneration
        let checkID = UUID()

        betaPackageCheckState = BetaPackageCheckState(
            id: checkID,
            inputDisplay: display,
            candidateName: sourceURL.lastPathComponent,
            candidateVersion: "…",
            origin: origin,
            logicalID: logicalID,
            sourceFileURL: sourceURL,
            temporaryCleanupDirectory: cleanupDir,
            isRunning: true,
            isLoaded: false,
            evaluation: BetaCompatibilityEvaluation(
                verdict: .compatible,
                layers: [
                    BetaCompatibilityLayerStep(title: L10n.text("1. 环境与结构准入"), status: .pending, detail: L10n.text("正在校验结构与安全边界…")),
                    BetaCompatibilityLayerStep(title: L10n.text("2. 核心能力与冲突检测"), status: .pending, detail: L10n.text("正在检测 Safari 兼容性…")),
                    BetaCompatibilityLayerStep(title: L10n.text("3. 辅助能力降级评估"), status: .pending, detail: L10n.text("正在评估辅助能力…")),
                    BetaCompatibilityLayerStep(title: L10n.text("4. Safari 引擎装载预检"), status: .pending, detail: L10n.text("正在执行引擎预演…")),
                ]
            )
        )

        let preflight = effectiveDetailedPreflight()
        betaPackageCheckTask = Task { [weak self] in
            let (manifest, evaluation) = await Task.detached(priority: .userInitiated) {
                await Self.evaluatePackageWithDetailedPreflight(
                    at: sourceURL,
                    origin: origin,
                    preflight: preflight
                )
            }.value
            // 无论被取消还是代数过期，都等到后台读取完全结束后再清理临时目录，消除删除与读盘并发竞态。
            guard let self, !Task.isCancelled, self.betaPackageCheckGeneration == expectedGen else {
                tracker.cleanup(cleanupDir)
                return
            }

            // 不满足要求时立即清理临时下载目录，绝不残留
            let retainedSource: URL?
            let retainedCleanup: URL?
            if evaluation.verdict == .incompatible {
                tracker.cleanup(cleanupDir)
                retainedSource = nil
                retainedCleanup = nil
            } else {
                retainedSource = sourceURL
                retainedCleanup = cleanupDir
            }

            self.betaPackageCheckState = BetaPackageCheckState(
                id: checkID,
                inputDisplay: display,
                candidateName: manifest?.name ?? sourceURL.lastPathComponent,
                candidateVersion: manifest?.version ?? "—",
                origin: origin,
                logicalID: logicalID,
                sourceFileURL: retainedSource,
                temporaryCleanupDirectory: retainedCleanup,
                isRunning: false,
                isLoaded: false,
                evaluation: evaluation
            )
        }
    }

    func cancelBetaPackageCheck() {
        betaPackageCheckTask?.cancel()
        betaPackageCheckTask = nil
        betaPackageCheckGeneration &+= 1
        // 若体检正在后台读盘，则由后台任务退出时安全清理临时目录；仅在非运行且非入库状态下主线程立即清理。
        if let state = betaPackageCheckState,
           !state.isRunning,
           !isLoadingCheckedBetaPackage,
           let cleanup = state.temporaryCleanupDirectory {
            betaStagingTracker.cleanup(cleanup)
        }
        betaPackageCheckState = nil
    }

    func startLoadCheckedBetaPackage(onSuccess: @escaping () -> Void = {}) {
        guard betaPackageLoadTask == nil, let capturedStateID = betaPackageCheckState?.id else { return }
        let token = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.betaPackageLoadTask?.token == token {
                    self.betaPackageLoadTask = nil
                }
            }
            let ok = await self.loadCheckedBetaPackage(taskToken: token)
            if ok && !Task.isCancelled && self.betaPackageCheckState?.id == capturedStateID {
                onSuccess()
            }
        }
        betaPackageLoadTask = BetaTrackedTask(token: token, task: task)
    }

    @discardableResult
    func loadCheckedBetaPackage(taskToken: UUID? = nil) async -> Bool {
        guard !isLoadingCheckedBetaPackage,
              let state = betaPackageCheckState,
              !state.isRunning,
              !state.isLoaded,
              state.evaluation.verdict != .incompatible,
              let sourceURL = state.sourceFileURL else {
            return false
        }

        let capturedStateID = state.id
        let cleanupDir = state.temporaryCleanupDirectory
        let tracker = betaStagingTracker

        // 原生 Safari 扩展优先去重检查，避免本地同名包或商店链接覆盖原生 Safari 扩展
        let canonicalCandidateKey = state.candidateName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: " ", with: "-")
        let syntheticItem = BetaMarketExtensionItem(
            id: "checked:\(state.id.uuidString)",
            logicalID: state.logicalID ?? "",
            canonicalKey: canonicalCandidateKey.isEmpty ? nil : canonicalCandidateKey,
            name: state.candidateName,
            version: state.candidateVersion,
            origin: state.origin,
            category: .efficiency,
            sourceLabel: state.origin.title,
            descriptionText: "",
            iconSymbol: "",
            iconTintHex: "#2563EB",
            evaluation: state.evaluation
        )
        if case .nativeSafariInstalled(let nativeRecord) = betaMarketInstallState(for: syntheticItem) {
            tracker.cleanup(cleanupDir)
            if betaPackageCheckState?.id == capturedStateID {
                betaPackageCheckState?.temporaryCleanupDirectory = nil
                betaPackageCheckState?.sourceFileURL = nil
            }
            presentBetaFailure(
                title: L10n.text("已安装原生 Safari 版「%@」", nativeRecord.name),
                detail: L10n.text("当前已安装原生 Safari 扩展（%@），为避免覆盖冲突已中止外接包导入。", ExtensionVersion.displayString(nativeRecord.version))
            )
            return false
        }

        isLoadingCheckedBetaPackage = true
        defer {
            if taskToken == nil || betaPackageLoadTask?.token == taskToken {
                isLoadingCheckedBetaPackage = false
            }
        }

        guard !Task.isCancelled else {
            tracker.cleanup(cleanupDir)
            return false
        }

        let targetWorkspace = workspace
        do {
            let importResult = try await Task.detached(priority: .userInitiated) {
                try targetWorkspace.importOrUpgradeExtension(
                    from: sourceURL,
                    logicalID: state.logicalID,
                    allowSameVersionReinstall: false,
                    sourceKindOverride: state.origin.sourceKindValue,
                    allowCrossBrowserArchives: true,
                    rejectBuiltInChromiumApps: true
                )
            }.value
            tracker.cleanup(cleanupDir)
            // 一旦扩展落盘，立即失效图标缓存并刷新扩展库以保持磁盘真源同步。
            ExtensionIconCache.shared.invalidateInstalledIcon(for: importResult.record.id)
            reloadExtensions()
            guard !Task.isCancelled else { return false }
            if betaPackageCheckState?.id == capturedStateID {
                betaPackageCheckState?.temporaryCleanupDirectory = nil
                betaPackageCheckState?.sourceFileURL = nil
                betaPackageCheckState?.isLoaded = true
            }
            showExtensionBanner(
                ExtensionActionBanner(
                    title: L10n.text("已加载「%@」为现有扩展", importResult.record.name),
                    detail: L10n.text("已通过四层体检并归档至现有扩展中心。"),
                    quickGlobalRecordID: importResult.record.isEnabledGlobally ? nil : importResult.record.id
                )
            )
            return true
        } catch {
            tracker.cleanup(cleanupDir)
            if betaPackageCheckState?.id == capturedStateID {
                betaPackageCheckState?.temporaryCleanupDirectory = nil
                betaPackageCheckState?.sourceFileURL = nil
            }
            guard !Task.isCancelled else { return false }
            presentBetaFailure(
                title: L10n.text("加载扩展失败"),
                detail: Self.sanitizeBetaErrorText(error.localizedDescription)
            )
            return false
        }
    }

    // MARK: - 脱敏诊断摘要

    func copyBetaDiagnosticsToPasteboard() {
        let allItems = betaMarketplaceItems + betaOnlineExtensionItems + betaLocalDiscoveredItems
        let text = BetaCompatibilityDiagnosticsExporter.buildRedactedSummary(
            settings: betaMarketplaceSettings,
            items: allItems
        )
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        showExtensionBanner(
            ExtensionActionBanner(
                title: L10n.text("已复制脱敏测试版兼容诊断摘要"),
                detail: L10n.text("仅含规则基线版本与体检统计，不含任何个人路径或浏览数据。")
            )
        )
    }

    // MARK: - 开放扩展库（AMO v5）实时在线搜索

    func searchBetaOnlineExtensions(query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = BetaAMOExtensionClient.searchURL(query: trimmed, page: 1, pageSize: 24) else { return }

        betaOnlineSearchTask?.cancel()
        betaOnlineSearchGeneration &+= 1
        let generation = betaOnlineSearchGeneration
        betaOnlineSearchQuery = trimmed
        betaOnlineSearchError = nil
        isSearchingBetaOnlineExtensions = true

        let sessionConfig = betaDownloadSessionConfiguration
        betaOnlineSearchTask = Task { [weak self] in
            guard let self else { return }
            do {
                let data = try await Self.fetchBetaHTTPSData(
                    from: url,
                    maxBytes: 4 * 1024 * 1024,
                    timeout: 15,
                    sessionConfiguration: sessionConfig
                )
                try Task.checkCancellation()
                let items = try await Task.detached(priority: .userInitiated) {
                    try BetaAMOExtensionClient.parseSearchResponse(from: data)
                }.value
                guard !Task.isCancelled, self.betaOnlineSearchGeneration == generation else { return }
                self.betaOnlineExtensionItems = items
                self.isSearchingBetaOnlineExtensions = false
            } catch {
                guard !Task.isCancelled, self.betaOnlineSearchGeneration == generation else { return }
                self.isSearchingBetaOnlineExtensions = false
                self.betaOnlineSearchError = Self.sanitizeBetaErrorText(error.localizedDescription)
            }
        }
    }

    func clearBetaOnlineSearch() {
        betaOnlineSearchTask?.cancel()
        betaOnlineSearchTask = nil
        betaOnlineSearchGeneration &+= 1
        isSearchingBetaOnlineExtensions = false
        betaOnlineExtensionItems = []
        betaOnlineSearchQuery = ""
        betaOnlineSearchError = nil
    }

    // MARK: - 油猴脚本与网页样式平台（四源并发聚合 + 单源检索 + 安装前预览确认 + 串行写入现有 Userscripts 引擎）

    /// 官方免费开源 Userscripts Mac App Store 链接。
    static let userscriptsAppStoreURLString = "https://apps.apple.com/app/id1463298887"

    /// 当前是否已把官方 Userscripts 扩展真正导入 Safarier 扩展库（态 A：已就绪）。
    /// 严禁把“仅本机存在 Userscripts.app 但尚未导入 Safarier”误判为已就绪，避免隐藏引导条导致脚本实际未运行。
    var isBetaUserscriptsHostInstalled: Bool {
        hasInstalledUserscriptsExtension
    }

    /// 探测到的本机原生 Userscripts 应用路径（用于区分态 B“已装未导入”与态 C“本机未安装”）。
    var detectedNativeUserscriptsAppURL: URL? {
        userscriptsDirectoryStatus?.nativeAppURL
    }

    /// 打开官方免费 Userscripts Mac App Store 页面（走统一 HTTPS 安全校验）。
    @discardableResult
    func openUserscriptsAppStorePage() -> Bool {
        openSafeHTTPSURL(Self.userscriptsAppStoreURLString)
    }

    /// 一键导入探测到的本机 Userscripts 应用内扩展并默认设为全局启用（防重入、后台导入、主线程刷新状态）。
    func importDetectedNativeUserscriptsHost() {
        guard !isImportingExtension, let appURL = detectedNativeUserscriptsAppURL else { return }
        let trackingKey = "native-userscripts-host"
        guard !importingExtensionIDs.contains(trackingKey) else { return }
        importingExtensionIDs.insert(trackingKey)
        isImportingExtension = !importingExtensionIDs.isEmpty

        let targetWorkspace = workspace
        Task { [weak self] in
            guard let self else { return }
            defer {
                self.importingExtensionIDs.remove(trackingKey)
                self.isImportingExtension = !self.importingExtensionIDs.isEmpty
            }
            do {
                let importResult = try await Task.detached(priority: .userInitiated) {
                    let result = try targetWorkspace.importOrUpgradeExtension(
                        from: appURL,
                        allowSameVersionReinstall: true
                    )
                    try targetWorkspace.setGlobalExtension(result.record.id, enabled: true)
                    return result
                }.value

                ExtensionIconCache.shared.invalidateInstalledIcon(for: importResult.record.id)
                self.reloadExtensions()
                self.refreshUserscriptsDirectoryStatus(allowWithoutExtension: true)
                self.refreshUserscriptsState(allowWithoutExtension: true)
                self.showExtensionBanner(
                    ExtensionActionBanner(
                        title: L10n.text("已导入并全局启用 Userscripts 宿主"),
                        detail: L10n.text("已收藏的油猴脚本与样式将在浏览器中自动生效。")
                    )
                )
            } catch {
                self.showExtensionBanner(
                    ExtensionActionBanner(
                        title: L10n.text("导入 Userscripts 宿主失败"),
                        detail: Self.sanitizeBetaErrorText(error.localizedDescription)
                    )
                )
            }
        }
    }

    /// 供视图层单次构建已安装油猴脚本与用户样式索引，避免每张卡片逐条 O(S) 扫描与重复文件名清洗。
    struct BetaInstalledUserscriptIndex {
        let filenames: Set<String>
        let normalizedNames: Set<String>
        let remoteURLs: [String]
        let mappedFilenamesByItemID: [String: String]

        func contains(_ item: BetaUserscriptMarketItem) -> Bool {
            if let mapped = mappedFilenamesByItemID[item.id], filenames.contains(mapped.lowercased()) {
                return true
            }
            let codeURL = item.scriptCodeURL.lowercased()
            let scriptCatToken: String? = item.id.hasPrefix("scriptcat:")
                ? "/scripts/code/\(item.id.dropFirst("scriptcat:".count))/"
                : nil
            let greasyForkID: String? = {
                if item.id.hasPrefix("greasyfork-css:") {
                    return String(item.id.dropFirst("greasyfork-css:".count))
                }
                if item.id.hasPrefix("greasyfork:") {
                    return String(item.id.dropFirst("greasyfork:".count))
                }
                return nil
            }()
            let userStylesWorldID: String? = item.id.hasPrefix("userstylesworld:")
                ? String(item.id.dropFirst("userstylesworld:".count))
                : nil
            if remoteURLs.contains(where: { remote in
                if remote == codeURL { return true }
                if let scriptCatToken, remote.contains(scriptCatToken) { return true }
                if let greasyForkID,
                   remote.contains("/scripts/\(greasyForkID)/") || remote.contains("/scripts/\(greasyForkID)-") {
                    return true
                }
                if let userStylesWorldID,
                   remote.contains("/api/style/\(userStylesWorldID).user.css")
                    || remote.hasSuffix("/style/\(userStylesWorldID)")
                    || remote.contains("/style/\(userStylesWorldID)/") {
                    return true
                }
                return false
            }) {
                return true
            }
            let targetName = item.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if normalizedNames.contains(targetName) {
                return true
            }
            let expectedJSFilename = UserscriptParser.sanitizedFilename(name: item.name, type: "js").lowercased()
            let expectedCSSFilename = UserscriptParser.sanitizedFilename(name: item.name, type: "css").lowercased()
            return filenames.contains(expectedJSFilename) || filenames.contains(expectedCSSFilename)
        }
    }

    func buildBetaInstalledUserscriptIndex() -> BetaInstalledUserscriptIndex {
        var filenames = Set<String>()
        var normalizedNames = Set<String>()
        var remoteURLs: [String] = []
        for parsed in userscriptsList {
            filenames.insert(parsed.filename.lowercased())
            normalizedNames.insert(parsed.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            if let dl = parsed.downloadURL?.lowercased() { remoteURLs.append(dl) }
            if let upd = parsed.updateURL?.lowercased() { remoteURLs.append(upd) }
        }
        return BetaInstalledUserscriptIndex(
            filenames: filenames,
            normalizedNames: normalizedNames,
            remoteURLs: remoteURLs,
            mappedFilenamesByItemID: betaInstalledUserscriptFilenamesByItemID
        )
    }

    /// 判断某条平台油猴脚本或用户样式是否已安装于本地 `Userscripts` 脚本库。
    func isBetaUserscriptInstalled(_ item: BetaUserscriptMarketItem) -> Bool {
        buildBetaInstalledUserscriptIndex().contains(item)
    }

    /// 兼容旧入口：按当前所选来源（默认「全部来源」）拉取多源聚合或单源实时列表。
    func loadBetaUserscripts(
        query: String = "",
        sort: BetaUserscriptSort = .todayDownload,
        source: BetaUserscriptSource? = nil
    ) {
        fetchBetaUserscripts(query: query, sort: sort, source: source)
    }

    /// 按固定轮询顺序交错融合多源检索结果，并按条目 ID 与规范化下载链接去重。
    nonisolated static func mergeMultiSourceUserscripts(
        _ resultsBySource: [BetaUserscriptSource: [BetaUserscriptMarketItem]]
    ) -> [BetaUserscriptMarketItem] {
        let priorityOrder: [BetaUserscriptSource] = [.greasyFork, .scriptCat, .greasyForkCSS, .userStylesWorld]
        let buckets = priorityOrder.compactMap { source -> [BetaUserscriptMarketItem]? in
            guard let items = resultsBySource[source], !items.isEmpty else { return nil }
            return items
        }
        guard !buckets.isEmpty else { return [] }

        let maxCount = buckets.map(\.count).max() ?? 0
        var seenIDs = Set<String>()
        var seenCodeURLs = Set<String>()
        var merged: [BetaUserscriptMarketItem] = []
        merged.reserveCapacity(buckets.reduce(0) { $0 + $1.count })

        for idx in 0..<maxCount {
            for bucket in buckets where idx < bucket.count {
                let item = bucket[idx]
                let normalizedURL = item.scriptCodeURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard seenIDs.insert(item.id).inserted else { continue }
                if !normalizedURL.isEmpty && !seenCodeURLs.insert(normalizedURL).inserted {
                    continue
                }
                merged.append(item)
            }
        }
        return merged
    }

    /// 后台拉取单个具体油猴脚本/样式源并解析为统一卡片条目。
    nonisolated private static func fetchSingleUserscriptSource(
        _ source: BetaUserscriptSource,
        query: String,
        sort: BetaUserscriptSort,
        sessionConfiguration: URLSessionConfiguration?
    ) async throws -> [BetaUserscriptMarketItem] {
        let url: URL?
        switch source {
        case .all:
            return []
        case .scriptCat:
            url = BetaScriptCatClient.searchURL(query: query, sort: sort, page: 1, size: 24)
        case .greasyFork:
            url = BetaGreasyForkClient.searchURL(query: query, sort: sort, page: 1)
        case .greasyForkCSS:
            url = BetaGreasyForkClient.searchURL(query: query, sort: sort, page: 1, language: "css")
        case .userStylesWorld:
            url = BetaUserStylesWorldClient.searchURL(query: query, page: 1)
        }
        guard let url else {
            throw URLError(.badURL)
        }

        let data = try await Self.fetchBetaHTTPSData(
            from: url,
            maxBytes: 4 * 1024 * 1024,
            timeout: 15,
            sessionConfiguration: sessionConfiguration
        )
        try Task.checkCancellation()
        return try await Task.detached(priority: .userInitiated) {
            switch source {
            case .all:
                return []
            case .scriptCat:
                return try BetaScriptCatClient.parseListResponse(from: data)
            case .greasyFork:
                return try BetaGreasyForkClient.parseListResponse(from: data, isCSS: false)
            case .greasyForkCSS:
                return try BetaGreasyForkClient.parseListResponse(from: data, isCSS: true)
            case .userStylesWorld:
                return try BetaUserStylesWorldClient.parseExploreHTML(from: data)
            }
        }.value
    }

    /// 拉取全部公开来源（四源并发聚合 + 单源容错）或指定单源的实时脚本与样式列表：
    /// - `.all` 并发请求 ScriptCat + Greasy Fork + Greasy Fork 样式 + UserStyles.world，任一源失败不拖垮其它成功源，
    ///   仅 4 源全部失败时回退内置精选并展示可读错误；
    /// - `.scriptCat` 离线/失败回退内置精选；其余单源失败展示可读错误与「切回全部来源」恢复入口。
    func fetchBetaUserscripts(
        query: String = "",
        sort: BetaUserscriptSort = .todayDownload,
        source: BetaUserscriptSource? = nil
    ) {
        let effectiveSource = source ?? selectedBetaUserscriptSource
        if selectedBetaUserscriptSource != effectiveSource {
            selectedBetaUserscriptSource = effectiveSource
        }
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)

        if betaUserscriptLoadedSource != effectiveSource {
            betaUserscriptItems = []
            hasLoadedLiveBetaUserscripts = false
        }

        betaUserscriptFetchTask?.cancel()
        betaUserscriptFetchGeneration &+= 1
        let generation = betaUserscriptFetchGeneration
        betaUserscriptError = nil
        isLoadingBetaUserscripts = true

        let sessionConfig = betaDownloadSessionConfiguration
        betaUserscriptFetchTask = Task { [weak self] in
            guard let self else { return }

            if effectiveSource == .all {
                let targetSources: [BetaUserscriptSource] = [.greasyFork, .scriptCat, .greasyForkCSS, .userStylesWorld]
                var resultsBySource: [BetaUserscriptSource: [BetaUserscriptMarketItem]] = [:]
                var succeededCount = 0
                var firstErrorMessage: String?

                await withTaskGroup(of: (BetaUserscriptSource, Result<[BetaUserscriptMarketItem], Error>).self) { group in
                    for subSource in targetSources {
                        group.addTask {
                            do {
                                let items = try await Self.fetchSingleUserscriptSource(
                                    subSource,
                                    query: trimmedQuery,
                                    sort: sort,
                                    sessionConfiguration: sessionConfig
                                )
                                return (subSource, .success(items))
                            } catch {
                                return (subSource, .failure(error))
                            }
                        }
                    }
                    for await (subSource, outcome) in group {
                        switch outcome {
                        case .success(let items):
                            succeededCount += 1
                            resultsBySource[subSource] = items
                        case .failure(let error):
                            if firstErrorMessage == nil {
                                firstErrorMessage = Self.sanitizeBetaErrorText(error.localizedDescription)
                            }
                        }
                    }
                }

                guard !Task.isCancelled, self.betaUserscriptFetchGeneration == generation else { return }
                if succeededCount > 0 {
                    let merged = Self.mergeMultiSourceUserscripts(resultsBySource)
                    self.betaUserscriptItems = merged
                    self.betaUserscriptError = nil
                    self.hasLoadedLiveBetaUserscripts = true
                    self.betaUserscriptLoadedQuery = trimmedQuery
                    self.betaUserscriptLoadedSource = .all
                    self.isLoadingBetaUserscripts = false
                } else {
                    self.isLoadingBetaUserscripts = false
                    self.betaUserscriptError = firstErrorMessage ?? L10n.text("网络请求失败")
                    self.betaUserscriptLoadedSource = .all
                    if self.betaUserscriptItems.isEmpty {
                        self.betaUserscriptItems = BetaScriptCatClient.builtInFeaturedScripts()
                    }
                }
                return
            }

            do {
                let remoteItems = try await Self.fetchSingleUserscriptSource(
                    effectiveSource,
                    query: trimmedQuery,
                    sort: sort,
                    sessionConfiguration: sessionConfig
                )
                guard !Task.isCancelled, self.betaUserscriptFetchGeneration == generation else { return }
                switch effectiveSource {
                case .scriptCat:
                    if trimmedQuery.isEmpty {
                        var seenIDs = Set(remoteItems.map(\.id))
                        let extras = BetaScriptCatClient.builtInFeaturedScripts().filter { seenIDs.insert($0.id).inserted }
                        self.betaUserscriptItems = remoteItems + extras
                    } else {
                        self.betaUserscriptItems = remoteItems
                    }
                case .all, .greasyFork, .greasyForkCSS, .userStylesWorld:
                    self.betaUserscriptItems = remoteItems
                }
                self.hasLoadedLiveBetaUserscripts = true
                self.betaUserscriptLoadedQuery = trimmedQuery
                self.betaUserscriptLoadedSource = effectiveSource
                self.isLoadingBetaUserscripts = false
            } catch {
                guard !Task.isCancelled, self.betaUserscriptFetchGeneration == generation else { return }
                self.isLoadingBetaUserscripts = false
                self.betaUserscriptError = Self.sanitizeBetaErrorText(error.localizedDescription)
                self.betaUserscriptLoadedSource = effectiveSource
                if effectiveSource == .scriptCat && self.betaUserscriptItems.isEmpty {
                    self.betaUserscriptItems = BetaScriptCatClient.builtInFeaturedScripts()
                }
            }
        }
    }

    func startInstallBetaUserscript(_ item: BetaUserscriptMarketItem) {
        guard betaUserscriptInstallTasks[item.id] == nil else { return }
        let token = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.betaUserscriptInstallTasks[item.id]?.token == token {
                    self.betaUserscriptInstallTasks.removeValue(forKey: item.id)
                }
            }
            _ = await self.installBetaUserscript(item, taskToken: token)
        }
        betaUserscriptInstallTasks[item.id] = BetaTrackedTask(token: token, task: task)
    }

    func startInstallBetaUserscript(fromURLString rawURL: String, onSuccess: @escaping () -> Void = {}) {
        let taskKey = "url:\(rawURL.trimmingCharacters(in: .whitespacesAndNewlines))"
        guard betaUserscriptInstallTasks[taskKey] == nil else { return }
        let token = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.betaUserscriptInstallTasks[taskKey]?.token == token {
                    self.betaUserscriptInstallTasks.removeValue(forKey: taskKey)
                }
            }
            let ok = await self.installBetaUserscript(fromURLString: rawURL, taskToken: token, taskKey: taskKey)
            if ok && !Task.isCancelled {
                onSuccess()
            }
        }
        betaUserscriptInstallTasks[taskKey] = BetaTrackedTask(token: token, task: task)
    }

    func startInstallBetaUserscript(fromLocalFile fileURL: URL, onSuccess: @escaping () -> Void = {}) {
        let taskKey = "file:\(fileURL.standardizedFileURL.path)"
        guard betaUserscriptInstallTasks[taskKey] == nil else { return }
        let token = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.betaUserscriptInstallTasks[taskKey]?.token == token {
                    self.betaUserscriptInstallTasks.removeValue(forKey: taskKey)
                }
            }
            let ok = await self.installBetaUserscript(fromLocalFile: fileURL, taskToken: token, taskKey: taskKey)
            if ok && !Task.isCancelled {
                onSuccess()
            }
        }
        betaUserscriptInstallTasks[taskKey] = BetaTrackedTask(token: token, task: task)
    }

    /// 判断油猴脚本是否声明了全站通配规则（高危作用面）。
    nonisolated static func isAllSitesUserscriptPreview(_ preview: UserscriptInstallPreview) -> Bool {
        let patterns = preview.matches + preview.includes
        return patterns.contains { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return trimmed == "<all_urls>"
                || trimmed == "*://*/*"
                || trimmed == "http*://*/*"
                || trimmed == "https://*/*"
                || trimmed == "http://*/*"
                || trimmed == "*"
        }
    }

    @discardableResult
    func installBetaUserscript(
        _ item: BetaUserscriptMarketItem,
        skipConfirmation: Bool = false,
        taskToken: UUID? = nil,
        taskKey: String? = nil
    ) async -> Bool {
        let activeKey = taskKey ?? item.id
        guard !installingBetaUserscriptIDs.contains(activeKey) else { return false }
        guard let downloadURL = BetaUserscriptURLResolver.resolveScriptDownloadURL(item.scriptCodeURL) else {
            presentBetaFailure(
                title: L10n.text("无法安装脚本「%@」", item.name),
                detail: L10n.text("脚本下载地址不在允许的 HTTPS 安全来源白名单内。")
            )
            return false
        }

        installingBetaUserscriptIDs.insert(activeKey)
        defer {
            if taskToken == nil || betaUserscriptInstallTasks[activeKey]?.token == taskToken {
                installingBetaUserscriptIDs.remove(activeKey)
            }
        }

        let sessionConfig = betaDownloadSessionConfiguration
        do {
            let data = try await Self.fetchBetaHTTPSData(
                from: downloadURL,
                maxBytes: 5 * 1024 * 1024,
                timeout: 30,
                sessionConfiguration: sessionConfig
            )
            try Task.checkCancellation()
            let content = try await Task.detached(priority: .userInitiated) { () throws -> String in
                guard let decoded = Self.decodeUserscriptText(from: data) else {
                    throw NSError(
                        domain: "SafarierBetaUserscripts",
                        code: -3,
                        userInfo: [NSLocalizedDescriptionKey: L10n.text("无法解码油猴脚本源码文本")]
                    )
                }
                return decoded
            }.value
            guard !Task.isCancelled else { return false }
            return await previewAndCommitBetaUserscript(
                content: content,
                sourceItemID: item.id,
                displayName: item.name,
                isLocalImport: false,
                skipConfirmation: skipConfirmation
            )
        } catch {
            guard !Task.isCancelled else { return false }
            presentBetaFailure(
                title: L10n.text("安装油猴脚本「%@」失败", item.name),
                detail: Self.sanitizeBetaErrorText(error.localizedDescription)
            )
            return false
        }
    }

    @discardableResult
    func installBetaUserscript(
        fromURLString rawURL: String,
        skipConfirmation: Bool = false,
        taskToken: UUID? = nil,
        taskKey: String? = nil
    ) async -> Bool {
        guard let downloadURL = BetaUserscriptURLResolver.resolveScriptDownloadURL(rawURL) else {
            presentBetaFailure(
                title: L10n.text("无法识别的脚本或样式链接"),
                detail: L10n.text("支持 ScriptCat 脚本猫、Greasy Fork / Sleazy Fork、OpenUserJS、UserStyles.world 及 GitHub / Gist / GitLab / Codeberg 的 HTTPS .user.js / .user.css 链接。")
            )
            return false
        }
        let isStyleURL = downloadURL.path.lowercased().hasSuffix(".user.css")
            || (downloadURL.host?.lowercased().contains("userstyles.world") == true)
        let synthetic = BetaUserscriptMarketItem(
            id: "url:\(downloadURL.absoluteString)",
            name: downloadURL.lastPathComponent,
            version: "1.0",
            author: downloadURL.host ?? "Web",
            sourceLabel: L10n.text("远程链接"),
            scene: .general,
            descriptionText: "",
            iconSymbol: isStyleURL ? "CSS" : "JS",
            iconTintHex: isStyleURL ? "#0F766E" : "#4F46E5",
            scriptCodeURL: downloadURL.absoluteString
        )
        return await installBetaUserscript(
            synthetic,
            skipConfirmation: skipConfirmation,
            taskToken: taskToken,
            taskKey: taskKey
        )
    }

    @discardableResult
    func installBetaUserscript(
        fromLocalFile fileURL: URL,
        skipConfirmation: Bool = false,
        taskToken: UUID? = nil,
        taskKey: String? = nil
    ) async -> Bool {
        let activeKey = taskKey ?? "file:\(fileURL.standardizedFileURL.path)"
        guard !installingBetaUserscriptIDs.contains(activeKey) else { return false }
        installingBetaUserscriptIDs.insert(activeKey)
        defer {
            if taskToken == nil || betaUserscriptInstallTasks[activeKey]?.token == taskToken {
                installingBetaUserscriptIDs.remove(activeKey)
            }
        }

        do {
            let content = try await Task.detached(priority: .userInitiated) { () throws -> String in
                let maxBytes = 5 * 1024 * 1024
                let data = try Self.readBoundedLocalFile(at: fileURL, maxBytes: maxBytes)
                guard !data.isEmpty, let decoded = Self.decodeUserscriptText(from: data) else {
                    throw NSError(
                        domain: "SafarierBetaUserscripts",
                        code: -4,
                        userInfo: [NSLocalizedDescriptionKey: L10n.text("脚本内容为空、编码不支持或超出 5 MB 安全上限")]
                    )
                }
                return decoded
            }.value
            guard !Task.isCancelled else { return false }
            return await previewAndCommitBetaUserscript(
                content: content,
                sourceItemID: nil,
                displayName: fileURL.lastPathComponent,
                isLocalImport: true,
                skipConfirmation: skipConfirmation
            )
        } catch {
            guard !Task.isCancelled else { return false }
            presentBetaFailure(
                title: L10n.text("导入本地油猴脚本失败"),
                detail: Self.sanitizeBetaErrorText(error.localizedDescription)
            )
            return false
        }
    }

    /// 安装前先解析真实油猴脚本元数据与高危权限/覆盖关系；触发风险条件时挂起等待用户弹窗确认后再串行落盘。
    @discardableResult
    private func previewAndCommitBetaUserscript(
        content: String,
        sourceItemID: String?,
        displayName: String,
        isLocalImport: Bool,
        skipConfirmation: Bool
    ) async -> Bool {
        let host = userscriptsHost
        let preview: UserscriptInstallPreview
        do {
            preview = try await Task.detached(priority: .userInitiated) {
                try host.previewUserscript(content: content)
            }.value
        } catch {
            guard !Task.isCancelled else { return false }
            presentBetaFailure(
                title: isLocalImport ? L10n.text("导入本地油猴脚本失败") : L10n.text("安装油猴脚本「%@」失败", displayName),
                detail: Self.sanitizeBetaErrorText(error.localizedDescription)
            )
            return false
        }

        guard !Task.isCancelled else { return false }

        let allSites = Self.isAllSitesUserscriptPreview(preview)
        let needsConfirmation = !preview.highRiskGrants.isEmpty
            || !preview.unsupportedSafariGrants.isEmpty
            || allSites
            || preview.willOverwriteExisting
            || preview.isDowngrade
        if needsConfirmation && !skipConfirmation {
            pendingBetaUserscriptConfirmation = PendingBetaUserscriptConfirmation(
                sourceItemID: sourceItemID,
                displayName: preview.name,
                content: content,
                preview: preview,
                hasAllSitesMatch: allSites
            )
            return false
        }

        return await commitVerifiedBetaUserscript(
            content: content,
            sourceItemID: sourceItemID,
            displayName: preview.name,
            isLocalImport: isLocalImport
        )
    }

    /// 用户在油猴权限/覆盖确认弹窗点击确认后，正式经串行写盘队列落盘。
    @discardableResult
    func confirmPendingBetaUserscriptInstall() async -> Bool {
        guard let pending = pendingBetaUserscriptConfirmation else { return false }
        pendingBetaUserscriptConfirmation = nil
        let activeKey = pending.sourceItemID ?? "confirm:\(pending.id.uuidString)"
        installingBetaUserscriptIDs.insert(activeKey)
        defer { installingBetaUserscriptIDs.remove(activeKey) }
        return await commitVerifiedBetaUserscript(
            content: pending.content,
            sourceItemID: pending.sourceItemID,
            displayName: pending.displayName,
            isLocalImport: pending.sourceItemID == nil
        )
    }

    func cancelPendingBetaUserscriptInstall() {
        pendingBetaUserscriptConfirmation = nil
    }

    private func commitVerifiedBetaUserscript(
        content: String,
        sourceItemID: String?,
        displayName: String,
        isLocalImport: Bool
    ) async -> Bool {
        do {
            let installed = try await enqueueUserscriptsInstallMutation(content: content)
            if let sourceItemID {
                betaInstalledUserscriptFilenamesByItemID[sourceItemID] = installed.filename
            }
            // 同步以 allowWithoutExtension: true 刷新，确保未安装 Userscripts 宿主扩展时列表与计数即时闭环。
            refreshUserscriptsDirectoryStatus(allowWithoutExtension: true)
            refreshUserscriptsState(allowWithoutExtension: true)
            guard !Task.isCancelled else { return true }
            let isStyle = installed.type == "css"
            if isLocalImport {
                showExtensionBanner(
                    ExtensionActionBanner(
                        title: isStyle
                            ? L10n.text("已导入本地用户样式「%@」", installed.name)
                            : L10n.text("已导入本地油猴脚本「%@」", installed.name),
                        detail: L10n.text("已归档为 %@，各浏览器环境可独立启停。", installed.filename)
                    )
                )
            } else {
                showExtensionBanner(
                    ExtensionActionBanner(
                        title: isStyle
                            ? L10n.text("已安装用户样式「%@」", installed.name)
                            : L10n.text("已安装油猴脚本「%@」", installed.name),
                        detail: isBetaUserscriptsHostInstalled
                            ? L10n.text("已写入脚本库（%@），可在各环境设置页独立开关或切白名单运行。", installed.filename)
                            : L10n.text("已写入脚本库（%@）；请先在「发现本机 Safari 扩展」启用免费开源的 Userscripts 宿主即可生效。", installed.filename)
                    )
                )
            }
            return true
        } catch {
            guard !Task.isCancelled else { return false }
            presentBetaFailure(
                title: isLocalImport ? L10n.text("导入本地油猴脚本失败") : L10n.text("安装油猴脚本「%@」失败", displayName),
                detail: Self.sanitizeBetaErrorText(error.localizedDescription)
            )
            return false
        }
    }

    /// 后台有界读取本地文件（至多读取 `maxBytes + 1` 字节），避免误选超大文件导致主线程卡死或 OOM。
    nonisolated private static func readBoundedLocalFile(at fileURL: URL, maxBytes: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        let chunk = try handle.read(upToCount: maxBytes + 1) ?? Data()
        guard !chunk.isEmpty, chunk.count <= maxBytes else {
            throw NSError(
                domain: "SafarierBetaUserscripts",
                code: -4,
                userInfo: [NSLocalizedDescriptionKey: L10n.text("脚本内容为空、编码不支持或超出 5 MB 安全上限")]
            )
        }
        return chunk
    }

    /// 统一解码 `.user.js` 文本：优先 UTF-8，回退 UTF-16，并剥离文件开头的 UTF-8/UTF-16 BOM。
    nonisolated private static func decodeUserscriptText(from data: Data) -> String? {
        guard let decoded = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .unicode) else {
            return nil
        }
        if decoded.hasPrefix("\u{FEFF}") {
            return String(decoded.dropFirst())
        }
        return decoded
    }

    // MARK: - 统一错误文案脱敏

    nonisolated private static let errorRedactionRegexes: [(NSRegularExpression, String)] = {
        let patterns: [(String, String)] = [
            (#"file://[^\s"'”’）,;:>\]\}]+"#, "[local-path]"),
            (#"(?:/(?:Users|private|var|tmp|Volumes|Library|Applications|System|opt|etc|home)(?:/[^\s"'”’）,;:>\]\}]+)*)"#, "[local-path]"),
            (#"https?://([^\s/?#]+)(?:/[^\s?#]*)?\?[^\s"'”’）,;:>\]\}]+"#, "https://$1/...?[redacted]"),
        ]
        return patterns.compactMap { pattern, replacement in
            guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
            return (regex, replacement)
        }
    }()

    /// 过滤本机临时目录路径与带查询参数的完整 URL，避免 UI 报错弹窗或横幅泄露隐私路径或令牌参数。
    nonisolated static func sanitizeBetaErrorText(_ raw: String) -> String {
        var sanitized = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sanitized.isEmpty else { return "" }
        for (regex, replacement) in errorRedactionRegexes {
            let range = NSRange(sanitized.startIndex..., in: sanitized)
            sanitized = regex.stringByReplacingMatches(in: sanitized, options: [], range: range, withTemplate: replacement)
        }
        return sanitized
    }

    /// 通用安全 HTTPS JSON / 文本拉取（后台分块流式接收，无 Cookie 会话、严格白名单与禁非 HTTPS/私网重定向、硬限制字节上限）。
    nonisolated private static func fetchBetaHTTPSData(
        from url: URL,
        maxBytes: Int,
        timeout: TimeInterval,
        sessionConfiguration: URLSessionConfiguration? = nil
    ) async throws -> Data {
        guard BetaMarketURLResolver.isSafeHTTPSURL(url) else {
            throw NSError(
                domain: "SafarierBetaMarketplace",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: L10n.text("仅允许通过 HTTPS 安全访问远程市场接口")]
            )
        }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        let appVer = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? AboutAndUpdateController.fallbackVersion
        request.setValue("Safarier/\(appVer)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json, text/html, text/plain, */*", forHTTPHeaderField: "Accept")

        return try await BetaBoundedStreamDownloader.fetchData(
            request: request,
            maxBytes: UInt64(maxBytes),
            httpsErrorDetail: L10n.text("仅允许通过 HTTPS 安全访问远程市场接口"),
            sizeErrorDetail: L10n.text("远程响应超出安全体积上限"),
            sessionConfiguration: sessionConfiguration
        )
    }

    // MARK: - 内部私有分块流式安全下载（后台线程执行，防超大流 OOM + 严格白名单与禁 HTTP/内网重定向）

    nonisolated private static func downloadBetaPackageToPrivateStaging(
        from url: URL,
        fileExtension: String,
        tracker: BetaStagingDirectoryTracker,
        sessionConfiguration: URLSessionConfiguration? = nil
    ) async throws -> (fileURL: URL, cleanupDir: URL) {
        guard BetaMarketURLResolver.isSafeHTTPSURL(url),
              let host = url.host,
              BetaMarketURLResolver.isAllowedDownloadHost(host) else {
            throw NSError(
                domain: "SafarierBetaMarketplace",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: L10n.text("仅允许通过 HTTPS 安全下载扩展包")]
            )
        }
        var request = URLRequest(url: url, timeoutInterval: 30)
        let appVer = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? AboutAndUpdateController.fallbackVersion
        request.setValue("Safarier/\(appVer)", forHTTPHeaderField: "User-Agent")

        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("safarier-beta-dl-\(UUID().uuidString)", isDirectory: true)
        tracker.register(stagingDir)
        var succeeded = false
        defer {
            if !succeeded {
                tracker.cleanup(stagingDir)
            }
        }
        try FileSystemSecurity.ensurePrivateDirectory(stagingDir)
        let targetFile = stagingDir.appendingPathComponent("package.\(fileExtension)", isDirectory: false)
        guard FileManager.default.createFile(atPath: targetFile.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw WorkspaceError.invalidExtensionManifest
        }

        let totalBytes = try await BetaBoundedStreamDownloader.downloadToFile(
            request: request,
            destinationURL: targetFile,
            maxBytes: BetaExtensionCompatibilityGate.maxPackageFileBytes,
            httpsErrorDetail: L10n.text("仅允许通过 HTTPS 安全下载扩展包"),
            sizeErrorDetail: L10n.text("扩展包为空或超出 150 MB 安全体积上限"),
            sessionConfiguration: sessionConfiguration
        )
        guard totalBytes > 0 else {
            throw NSError(
                domain: "SafarierBetaMarketplace",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: L10n.text("扩展包为空或超出 150 MB 安全体积上限")]
            )
        }
        succeeded = true
        return (targetFile, stagingDir)
    }

    private func presentBetaFailure(title: String, detail: String) {
        message = Message(title: title, detail: Self.sanitizeBetaErrorText(detail))
    }
}

// MARK: - 分块流式安全下载器（支持单测注入自定义 URLSessionConfiguration / URLProtocol）

/// 分块流式安全下载器：
/// - 默认强制 `.ephemeral` 会话，显式关闭缓存与 Cookie，收紧请求/资源超时防 Slowloris；
/// - 发起前及每次重定向均核验 `isSafeHTTPSURL`（拒非 HTTPS / 凭据 / 字面量私网、环回、Fake-IP 及前导零八进制 IP）、官方域名白名单与跳数上限（≤5）；
/// - 默认不执行前置本机 `getaddrinfo` 校验，避免在 TUN Fake-IP（`198.18.0.0/15`）或系统代理（本机 DNS 污染）下误杀官方白名单域名并产生本地 DNS 泄露；仅显式传 `validateDNS: true` 时启用；
/// - 流式写入内存或私有文件句柄，超限即刻中断，严格保证续体仅恢复一次且不泄漏文件句柄。
internal final class BetaBoundedStreamDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let defaultMaxRedirects = 5
    static let defaultRequestTimeout: TimeInterval = 30
    static let defaultResourceTimeout: TimeInterval = 120

    private let lock = NSLock()
    private let maxBytes: UInt64
    private let maxRedirects: Int
    private let httpsErrorDetail: String
    private let sizeErrorDetail: String
    private let sessionConfiguration: URLSessionConfiguration
    private let allowedHostValidator: (@Sendable (String) -> Bool)?
    private let shouldValidateDNS: Bool
    private let dnsResolver: RemoteURLSafety.HostResolver
    private var memoryBuffer: Data?
    private var fileHandle: FileHandle?
    private var receivedBytes: UInt64 = 0
    private var redirectCount = 0
    private var blockedRedirectError: Error?
    private var continuation: CheckedContinuation<Data, Error>?
    private var activeTask: URLSessionDataTask?
    private var session: URLSession?
    private var finished = false

    static func makeDefaultSessionConfiguration(
        requestTimeout: TimeInterval = defaultRequestTimeout,
        resourceTimeout: TimeInterval = defaultResourceTimeout
    ) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = resourceTimeout
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return config
    }

    private init(
        memoryBuffer: Data?,
        fileHandle: FileHandle?,
        maxBytes: UInt64,
        maxRedirects: Int,
        httpsErrorDetail: String,
        sizeErrorDetail: String,
        sessionConfiguration: URLSessionConfiguration?,
        allowedHostValidator: (@Sendable (String) -> Bool)?,
        validateDNS: Bool?,
        dnsResolver: @escaping RemoteURLSafety.HostResolver
    ) {
        let resolvedConfig: URLSessionConfiguration
        if let custom = sessionConfiguration?.copy() as? URLSessionConfiguration {
            custom.urlCache = nil
            custom.httpCookieStorage = nil
            custom.httpShouldSetCookies = false
            if custom.timeoutIntervalForRequest <= 0 {
                custom.timeoutIntervalForRequest = Self.defaultRequestTimeout
            }
            if custom.timeoutIntervalForResource <= 0 || custom.timeoutIntervalForResource > 300 {
                custom.timeoutIntervalForResource = Self.defaultResourceTimeout
            }
            resolvedConfig = custom
        } else {
            resolvedConfig = Self.makeDefaultSessionConfiguration()
        }
        self.memoryBuffer = memoryBuffer
        self.fileHandle = fileHandle
        self.maxBytes = maxBytes
        self.maxRedirects = max(0, maxRedirects)
        self.httpsErrorDetail = httpsErrorDetail
        self.sizeErrorDetail = sizeErrorDetail
        self.sessionConfiguration = resolvedConfig
        self.allowedHostValidator = allowedHostValidator
        // 本下载器受静态官方域名白名单 + isSafeHTTPSURL（拒绝所有字面量私网/环回/Fake-IP/前导零八进制 IP）+ ≤5 跳重定向保护；
        // 默认不执行前置本地 getaddrinfo 校验，避免在 TUN Fake-IP（198.18.x.x）与系统代理下误杀官方白名单域名或引发本地明文 DNS 泄露。
        self.shouldValidateDNS = validateDNS ?? false
        self.dnsResolver = dnsResolver
        super.init()
    }

    deinit {
        closeFileSinkUnlocked()
    }

    static func fetchData(
        request: URLRequest,
        maxBytes: UInt64,
        httpsErrorDetail: String,
        sizeErrorDetail: String,
        maxRedirects: Int = defaultMaxRedirects,
        sessionConfiguration: URLSessionConfiguration? = nil,
        allowedHostValidator: (@Sendable (String) -> Bool)? = nil,
        validateDNS: Bool? = nil,
        dnsResolver: @escaping RemoteURLSafety.HostResolver = RemoteURLSafety.systemHostResolver
    ) async throws -> Data {
        var initialBuffer = Data()
        initialBuffer.reserveCapacity(Int(min(maxBytes, 64 * 1024)))
        let downloader = BetaBoundedStreamDownloader(
            memoryBuffer: initialBuffer,
            fileHandle: nil,
            maxBytes: maxBytes,
            maxRedirects: maxRedirects,
            httpsErrorDetail: httpsErrorDetail,
            sizeErrorDetail: sizeErrorDetail,
            sessionConfiguration: sessionConfiguration,
            allowedHostValidator: allowedHostValidator,
            validateDNS: validateDNS,
            dnsResolver: dnsResolver
        )
        return try await downloader.run(request: request)
    }

    static func downloadToFile(
        request: URLRequest,
        destinationURL: URL,
        maxBytes: UInt64,
        httpsErrorDetail: String,
        sizeErrorDetail: String,
        maxRedirects: Int = defaultMaxRedirects,
        rejectEmptyResponse: Bool = true,
        sessionConfiguration: URLSessionConfiguration? = nil,
        allowedHostValidator: (@Sendable (String) -> Bool)? = nil,
        validateDNS: Bool? = nil,
        dnsResolver: @escaping RemoteURLSafety.HostResolver = RemoteURLSafety.systemHostResolver
    ) async throws -> UInt64 {
        let writer = try FileHandle(forWritingTo: destinationURL)
        let downloader = BetaBoundedStreamDownloader(
            memoryBuffer: nil,
            fileHandle: writer,
            maxBytes: maxBytes,
            maxRedirects: maxRedirects,
            httpsErrorDetail: httpsErrorDetail,
            sizeErrorDetail: sizeErrorDetail,
            sessionConfiguration: sessionConfiguration,
            allowedHostValidator: allowedHostValidator,
            validateDNS: validateDNS,
            dnsResolver: dnsResolver
        )
        _ = try await downloader.run(request: request)
        let received = downloader.totalReceivedBytes
        if rejectEmptyResponse && received == 0 {
            throw NSError(
                domain: "SafarierBetaMarketplace",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: sizeErrorDetail]
            )
        }
        return received
    }

    private var totalReceivedBytes: UInt64 {
        lock.withLock { receivedBytes }
    }

    private func makeSecurityError(_ detail: String? = nil, code: Int = -2) -> NSError {
        NSError(
            domain: "SafarierBetaMarketplace",
            code: code,
            userInfo: [NSLocalizedDescriptionKey: detail ?? httpsErrorDetail]
        )
    }

    private func isAllowedTargetHost(_ host: String) -> Bool {
        if let allowedHostValidator {
            return allowedHostValidator(host)
        }
        return BetaMarketURLResolver.isAllowedRedirectHost(host)
    }

    private func run(request: URLRequest) async throws -> Data {
        try Task.checkCancellation()
        guard let url = request.url,
              BetaMarketURLResolver.isSafeHTTPSURL(url),
              let host = url.host,
              isAllowedTargetHost(host) else {
            lock.withLock { closeFileSinkUnlocked() }
            throw makeSecurityError()
        }
        if shouldValidateDNS {
            do {
                try await RemoteURLSafety.validateResolvedHostForDirectConnection(url, resolver: dnsResolver)
            } catch {
                lock.withLock { closeFileSinkUnlocked() }
                throw makeSecurityError()
            }
        }
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let queue = OperationQueue()
                queue.maxConcurrentOperationCount = 1
                queue.name = "sh.safarier.beta.stream-downloader"
                let urlSession = URLSession(configuration: sessionConfiguration, delegate: self, delegateQueue: queue)
                let task = urlSession.dataTask(with: request)
                let alreadyCancelled: Bool = lock.withLock {
                    if finished {
                        return true
                    }
                    self.continuation = continuation
                    self.session = urlSession
                    self.activeTask = task
                    return false
                }
                if alreadyCancelled {
                    urlSession.invalidateAndCancel()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                task.resume()
            }
        } onCancel: {
            self.cancel(with: CancellationError())
        }
    }

    private func cancel(with error: Error) {
        let (task, cont, urlSession): (URLSessionDataTask?, CheckedContinuation<Data, Error>?, URLSession?) = lock.withLock {
            if finished { return (nil, nil, nil) }
            finished = true
            closeFileSinkUnlocked()
            memoryBuffer = nil
            let t = activeTask
            let c = continuation
            let s = session
            activeTask = nil
            continuation = nil
            session = nil
            return (t, c, s)
        }
        task?.cancel()
        urlSession?.invalidateAndCancel()
        cont?.resume(throwing: error)
    }

    private func finishSuccess() {
        let (resultData, cont, urlSession): (Data, CheckedContinuation<Data, Error>?, URLSession?) = lock.withLock {
            if finished { return (Data(), nil, nil) }
            finished = true
            let payload = memoryBuffer ?? Data()
            memoryBuffer = nil
            closeFileSinkUnlocked()
            let c = continuation
            let s = session
            activeTask = nil
            continuation = nil
            session = nil
            return (payload, c, s)
        }
        urlSession?.finishTasksAndInvalidate()
        cont?.resume(returning: resultData)
    }

    private func closeFileSinkUnlocked() {
        if let handle = fileHandle {
            try? handle.close()
            fileHandle = nil
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let exceededRedirects: Bool = lock.withLock {
            if finished { return true }
            redirectCount += 1
            return redirectCount > maxRedirects
        }
        if exceededRedirects {
            let err = makeSecurityError(L10n.text("重定向次数超出安全上限，已中止下载"), code: -5)
            lock.withLock { blockedRedirectError = err }
            completionHandler(nil)
            task.cancel()
            cancel(with: err)
            return
        }

        guard let url = request.url,
              BetaMarketURLResolver.isSafeHTTPSURL(url),
              let host = url.host,
              isAllowedTargetHost(host) else {
            let err = makeSecurityError()
            lock.withLock { blockedRedirectError = err }
            completionHandler(nil)
            task.cancel()
            cancel(with: err)
            return
        }

        if shouldValidateDNS {
            let resolver = dnsResolver
            Task.detached(priority: .userInitiated) { [weak self] in
                guard let self else {
                    completionHandler(nil)
                    return
                }
                do {
                    try await RemoteURLSafety.validateResolvedHostForDirectConnection(url, resolver: resolver)
                    let isFinished = self.lock.withLock { self.finished }
                    if isFinished {
                        completionHandler(nil)
                    } else {
                        completionHandler(request)
                    }
                } catch {
                    let err = self.makeSecurityError()
                    self.lock.withLock { self.blockedRedirectError = err }
                    completionHandler(nil)
                    task.cancel()
                    self.cancel(with: err)
                }
            }
            return
        }

        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let redirectErr = lock.withLock({ blockedRedirectError }) {
            completionHandler(.cancel)
            cancel(with: redirectErr)
            return
        }
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            completionHandler(.cancel)
            cancel(with: NSError(
                domain: "SafarierBetaMarketplace",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: L10n.text("服务器返回 HTTP %lld", http.statusCode)]
            ))
            return
        }
        if let finalURL = response.url,
           !BetaMarketURLResolver.isSafeHTTPSURL(finalURL)
           || !isAllowedTargetHost(finalURL.host ?? "") {
            completionHandler(.cancel)
            cancel(with: makeSecurityError())
            return
        }
        if response.expectedContentLength > 0, UInt64(response.expectedContentLength) > maxBytes {
            completionHandler(.cancel)
            cancel(with: NSError(
                domain: "SafarierBetaMarketplace",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: sizeErrorDetail]
            ))
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let writeError: Error? = lock.withLock {
            guard !finished else { return nil }
            let nextTotal = receivedBytes &+ UInt64(data.count)
            if nextTotal < receivedBytes || nextTotal > maxBytes {
                return NSError(
                    domain: "SafarierBetaMarketplace",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: sizeErrorDetail]
                )
            }
            receivedBytes = nextTotal
            if let handle = fileHandle {
                do {
                    try handle.write(contentsOf: data)
                    return nil
                } catch {
                    return error
                }
            }
            if memoryBuffer != nil {
                memoryBuffer?.append(data)
            }
            return nil
        }
        if let writeError {
            cancel(with: writeError)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let redirectErr = lock.withLock({ blockedRedirectError }) {
            cancel(with: redirectErr)
        } else if let error {
            cancel(with: error)
        } else {
            finishSuccess()
        }
    }
}

// MARK: - 受控安全图标缓存加载器（替代裸 AsyncImage，零 Cookie / 白名单 / 有界 / NSCache）

/// 基于 `NSCache` 与 `.ephemeral` 有界流式下载器的安全图标加载器：
/// - 严格校验 `BetaMarketURLResolver.isSafeHTTPSURL` 与 `isAllowedIconHost`（含重定向目标）；
/// - 硬限制单图标最大 256 KB，非白名单或拉取失败静默返回 `nil` 回退渐变徽标；
/// - 同一 URL 并发请求合并去重，消除滚动回收闪烁与重复网络请求。
@MainActor
internal final class BetaSafeIconLoader {
    static let shared = BetaSafeIconLoader()
    static let maxIconBytes: UInt64 = 256 * 1024

    private let cache = NSCache<NSString, NSImage>()
    private var inFlightTasks: [String: Task<NSImage?, Never>] = [:]
    var sessionConfiguration: URLSessionConfiguration?

    init() {
        cache.countLimit = 200
        cache.totalCostLimit = 16 * 1024 * 1024
    }

    func cachedImage(for urlString: String) -> NSImage? {
        cache.object(forKey: urlString as NSString)
    }

    func clearCache() {
        cache.removeAllObjects()
        for task in inFlightTasks.values {
            task.cancel()
        }
        inFlightTasks.removeAll()
    }

    func loadImage(from rawURLString: String) async -> NSImage? {
        let trimmed = rawURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              BetaMarketURLResolver.isSafeHTTPSURL(url),
              let host = url.host,
              BetaMarketURLResolver.isAllowedIconHost(host) else {
            return nil
        }

        if let hit = cache.object(forKey: trimmed as NSString) {
            return hit
        }

        if let existing = inFlightTasks[trimmed] {
            return await existing.value
        }

        let sessionConfig = sessionConfiguration
        let task = Task<NSImage?, Never> {
            var request = URLRequest(url: url, timeoutInterval: 10)
            let appVer = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? AboutAndUpdateController.fallbackVersion
            request.setValue("Safarier/\(appVer)", forHTTPHeaderField: "User-Agent")
            request.setValue("image/*", forHTTPHeaderField: "Accept")

            do {
                let data = try await BetaBoundedStreamDownloader.fetchData(
                    request: request,
                    maxBytes: Self.maxIconBytes,
                    httpsErrorDetail: L10n.text("仅允许从可信图标源安全加载图标"),
                    sizeErrorDetail: L10n.text("图标文件超出安全体积上限"),
                    maxRedirects: 3,
                    sessionConfiguration: sessionConfig,
                    allowedHostValidator: { BetaMarketURLResolver.isAllowedIconHost($0) }
                )
                guard !data.isEmpty, !Task.isCancelled else { return nil }
                return await Task.detached(priority: .utility) {
                    NSImage(data: data)
                }.value
            } catch {
                return nil
            }
        }

        inFlightTasks[trimmed] = task
        let image = await task.value
        inFlightTasks.removeValue(forKey: trimmed)
        if let image {
            let cost = Int(image.size.width * image.size.height * 4)
            cache.setObject(image, forKey: trimmed as NSString, cost: max(1024, cost))
        }
        return image
    }
}
