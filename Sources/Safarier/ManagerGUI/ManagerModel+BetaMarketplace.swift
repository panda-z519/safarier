import AppKit
import Foundation
import SafarierCore
import SafarierWebKit

/// 商店链接 / 开源包 / 本地包四层实时体检状态。
struct BetaPackageCheckState: Equatable, Sendable {
    var inputDisplay: String
    var candidateName: String
    var candidateVersion: String
    var origin: BetaMarketOrigin
    var sourceFileURL: URL?
    var temporaryCleanupDirectory: URL?
    var isRunning: Bool
    var isLoaded: Bool
    var evaluation: BetaCompatibilityEvaluation
}

@MainActor
extension ManagerModel {
    // MARK: - 测试版模块可插拔生命周期（1A / 4A）

    /// 从主窗口快捷直达扩展中心的「外接市场 · Beta」分页。
    func openBetaMarketplaceTab() {
        selection = .extensions
        extensionsWorkspaceTab = .betaMarketplace
        reloadExtensions()
        if !hasCompletedExtensionDiscovery && !isDiscoveringExtensions {
            discoverLocalExtensions(force: false)
        }
    }

    /// 用户请求启用测试版外接市场：首次启用先弹测试版知情告知窗，确认过则直接挂载。
    func requestEnableBetaMarketplace() {
        if betaMarketplaceSettings.hasAcceptedBetaNotice {
            setBetaMarketplaceEnabled(true)
        } else {
            showingBetaOptInAlert = true
        }
    }

    /// 用户在知情弹窗点击确认后启用测试版外接市场。
    func confirmEnableBetaMarketplaceFromNotice() {
        betaMarketplaceSettings.hasAcceptedBetaNotice = true
        showingBetaOptInAlert = false
        setBetaMarketplaceEnabled(true)
    }

    /// 挂载或拔出测试版外接市场：拔出时取消进行中任务、清理临时包、退回「已安装」分页，
    /// 并按 4A 策略保留已加载进现有扩展库的扩展继续正常运行。
    func setBetaMarketplaceEnabled(_ enabled: Bool) {
        betaMarketplaceSettings.isEnabled = enabled
        try? betaMarketplaceSettingsStore.save(betaMarketplaceSettings)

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
            betaPackageLoadTask?.cancel()
            betaPackageLoadTask = nil
            for task in betaMarketLoadTasks.values {
                task.cancel()
            }
            betaMarketLoadTasks.removeAll()
            loadingBetaMarketItemIDs.removeAll()
            for task in betaUserscriptInstallTasks.values {
                task.cancel()
            }
            betaUserscriptInstallTasks.removeAll()
            installingBetaUserscriptIDs.removeAll()
            pendingBetaPartialConfirmationItem = nil
            cancelBetaPackageCheck()
            if extensionsWorkspaceTab == .betaMarketplace {
                extensionsWorkspaceTab = .installed
            }
            presentBetaActionBanner(
                title: L10n.text("已关闭测试版外接市场"),
                detail: L10n.text("外接市场入口与临时缓存已隐藏清理，已加载的扩展按现有方式继续正常运行。")
            )
        } else {
            if betaMarketplaceItems.isEmpty {
                betaMarketplaceItems = BetaExtensionCatalog.builtInItems()
            }
            extensionsWorkspaceTab = .betaMarketplace
            presentBetaActionBanner(
                title: L10n.text("已挂载测试版外接市场"),
                detail: L10n.text("默认优先展示符合 Safari 要求的扩展，可随时点击右上角关闭并回到纯 Safari 体验。")
            )
        }
    }

    // MARK: - 安装状态计算（覆盖 S3 / S4 / S5 / S6 / S7）

    func betaMarketInstallState(for item: BetaMarketExtensionItem) -> BetaMarketInstallState {
        BetaExtensionCompatibilityGate.resolveInstallState(for: item, in: extensions)
    }

    // MARK: - 加载候选扩展（可取消登记 + 完整执行第 4 层 Safari 引擎预检 + 实机降级为部分受限时强拦截确认）

    func startLoadBetaMarketItem(_ item: BetaMarketExtensionItem, allowPartialConfirmed: Bool = false) {
        guard betaMarketLoadTasks[item.id] == nil else { return }
        betaMarketLoadTasks[item.id] = Task { [weak self] in
            guard let self else { return }
            defer { self.betaMarketLoadTasks.removeValue(forKey: item.id) }
            await self.loadBetaMarketItem(item, allowPartialConfirmed: allowPartialConfirmed)
        }
    }

    func loadBetaMarketItem(_ item: BetaMarketExtensionItem, allowPartialConfirmed: Bool = false) async {
        guard !loadingBetaMarketItemIDs.contains(item.id) else { return }
        guard item.evaluation.verdict != .incompatible else { return }

        // 1. 若有本机已发现路径，直接走本地四层门禁 + 入库
        if let localPath = item.localPath {
            let localURL = URL(fileURLWithPath: localPath)
            await loadValidatedBetaSource(
                item: item,
                sourceURL: localURL,
                cleanupDirectory: nil,
                allowPartialConfirmed: allowPartialConfirmed
            )
            return
        }

        // 2. 若有官方直链（Chrome/Edge CRX 或开源发布包），经独立无 Cookie 流式会话下载并走四层门禁
        if let downloadString = item.downloadURL, let downloadURL = URL(string: downloadString) {
            loadingBetaMarketItemIDs.insert(item.id)
            defer { loadingBetaMarketItemIDs.remove(item.id) }

            let downloaded: (fileURL: URL, cleanupDir: URL)
            do {
                let pathExt = downloadURL.pathExtension.lowercased()
                let ext: String
                switch pathExt {
                case "zip": ext = "zip"
                case "xpi": ext = "xpi"
                default: ext = "crx"
                }
                downloaded = try await Self.downloadBetaPackageToPrivateStaging(from: downloadURL, fileExtension: ext)
            } catch {
                guard !Task.isCancelled else { return }
                presentBetaFailure(
                    title: L10n.text("获取扩展包「%@」失败", item.name),
                    detail: error.localizedDescription
                )
                return
            }

            guard !Task.isCancelled else {
                try? FileManager.default.removeItem(at: downloaded.cleanupDir)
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

        // 3. 无直链的商店条目：在浏览器打开官方商店页并引导用户粘贴链接或拖入本地包
        if let pageString = item.storePageURL, let pageURL = URL(string: pageString) {
            NSWorkspace.shared.open(pageURL)
            presentBetaActionBanner(
                title: L10n.text("已打开「%@」官方商店页", item.name),
                detail: L10n.text("复制该扩展页面链接或下载本地扩展包后，可在「商店链接 / 开源包体检」中直接检测并加载。")
            )
        }
    }

    private func loadValidatedBetaSource(
        item: BetaMarketExtensionItem,
        sourceURL: URL,
        cleanupDirectory: URL?,
        allowPartialConfirmed: Bool
    ) async {
        loadingBetaMarketItemIDs.insert(item.id)
        defer { loadingBetaMarketItemIDs.remove(item.id) }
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
        defer {
            if let cleanupDirectory {
                try? FileManager.default.removeItem(at: cleanupDirectory)
            }
        }

        let preflight = betaEnginePreflight
        let (_, evaluation) = await Task.detached(priority: .userInitiated) {
            await BetaExtensionCompatibilityGate.evaluateLocalPackage(
                at: sourceURL,
                origin: item.origin,
                category: item.category,
                enginePreflight: preflight
            )
        }.value

        guard !Task.isCancelled else { return }

        guard evaluation.verdict != .incompatible else {
            // S12：静态通过但第 4 层 Safari 引擎预检失败时，回填卡片为置灰态，绝不写入正式扩展库
            updateBetaItemEvaluation(itemID: item.id, evaluation: evaluation)
            presentBetaFailure(
                title: L10n.text("「%@」未通过 Safari 兼容预检", item.name),
                detail: evaluation.blockReason ?? L10n.text("已中止入库并清理临时文件，卡片已自动置灰。")
            )
            return
        }

        // S5 / 2A：若精选清单原标为完全兼容、但本机实测降级为「部分受限」，拦截直入库并弹出两栏知情确认
        if evaluation.verdict == .partial && !allowPartialConfirmed {
            let updatedItem = updateBetaItemEvaluation(itemID: item.id, evaluation: evaluation) ?? item
            pendingBetaPartialConfirmationItem = updatedItem
            return
        }

        let targetWorkspace = workspace
        do {
            let importResult = try await Task.detached(priority: .userInitiated) {
                try targetWorkspace.importOrUpgradeExtension(
                    from: sourceURL,
                    logicalID: item.logicalID,
                    allowSameVersionReinstall: false,
                    sourceKindOverride: item.origin.sourceKindValue,
                    allowCrossBrowserArchives: true
                )
            }.value
            guard !Task.isCancelled else { return }
            reloadExtensions()
            presentBetaActionBanner(
                title: L10n.text("已加载「%@」为现有扩展", importResult.record.name),
                detail: L10n.text("已归档至现有扩展中心，可统一设置全局启用或按环境独立开关。"),
                quickGlobalRecordID: importResult.record.isEnabledGlobally ? nil : importResult.record.id
            )
        } catch {
            presentBetaFailure(
                title: L10n.text("加载扩展「%@」失败", item.name),
                detail: error.localizedDescription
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

    // MARK: - 本机 Chrome / Edge 按需只读授权与扫描（S10 / S11）

    func authorizeAndScanLocalChromiumDirectory(_ directoryURL: URL) {
        let standardized = directoryURL.standardizedFileURL.path
        if !betaMarketplaceSettings.authorizedLocalDirectories.contains(standardized) {
            betaMarketplaceSettings.authorizedLocalDirectories.append(standardized)
            try? betaMarketplaceSettingsStore.save(betaMarketplaceSettings)
        }
        scanAuthorizedLocalChromiumDirectories()
    }

    func scanAuthorizedLocalChromiumDirectories() {
        let dirs = betaMarketplaceSettings.authorizedLocalDirectories.map { URL(fileURLWithPath: $0, isDirectory: true) }
        guard !dirs.isEmpty else {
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

    // MARK: - 商店链接 / 开源包 / 本地包四层实时体检（S9 / S10 / S12）

    func runBetaPackageCheck(rawInput: String) {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        cancelBetaPackageCheck()

        // 本地路径（仅对绝对路径或 ~/ 路径检测，避免普通词误撞进程当前工作目录文件）
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~/") {
            let expandedLocalPath = (trimmed as NSString).expandingTildeInPath
            if FileManager.default.fileExists(atPath: expandedLocalPath) {
                let localURL = URL(fileURLWithPath: expandedLocalPath)
                startBetaLocalPackageCheck(sourceURL: localURL, display: trimmed, origin: .openSource, cleanupDir: nil)
                return
            }
        }

        // 在线 Chrome / Edge 商店链接或开源发布链接
        guard let target = BetaMarketURLResolver.resolve(trimmed) else {
            let reason = L10n.text("仅支持有效的 Chrome 商店链接、Edge 商店链接、HTTPS 开源发布包（.zip/.crx）或本地扩展包路径。")
            betaPackageCheckState = BetaPackageCheckState(
                inputDisplay: trimmed,
                candidateName: L10n.text("无法识别的来源"),
                candidateVersion: "—",
                origin: .openSource,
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

        let (origin, downloadURL, ext): (BetaMarketOrigin, URL, String)
        switch target {
        case .chromeStoreCRX(_, let dl): (origin, downloadURL, ext) = (.chrome, dl, "crx")
        case .edgeStoreCRX(_, let dl): (origin, downloadURL, ext) = (.edge, dl, "crx")
        case .openSourceArchive(let dl, let fileExt): (origin, downloadURL, ext) = (.openSource, dl, fileExt)
        }

        betaPackageCheckState = BetaPackageCheckState(
            inputDisplay: trimmed,
            candidateName: L10n.text("正在获取扩展包…"),
            candidateVersion: "…",
            origin: origin,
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

        betaPackageCheckTask = Task { [weak self] in
            guard let self else { return }
            do {
                let downloaded = try await Self.downloadBetaPackageToPrivateStaging(from: downloadURL, fileExtension: ext)
                guard !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: downloaded.cleanupDir)
                    return
                }
                self.startBetaLocalPackageCheck(
                    sourceURL: downloaded.fileURL,
                    display: trimmed,
                    origin: origin,
                    cleanupDir: downloaded.cleanupDir
                )
            } catch {
                guard !Task.isCancelled else { return }
                let failDetail = L10n.text("下载扩展包失败：%@", error.localizedDescription)
                self.betaPackageCheckState = BetaPackageCheckState(
                    inputDisplay: trimmed,
                    candidateName: L10n.text("下载失败"),
                    candidateVersion: "—",
                    origin: origin,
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
        cleanupDir: URL?
    ) {
        betaPackageCheckTask?.cancel()
        if let oldCleanup = betaPackageCheckState?.temporaryCleanupDirectory, oldCleanup != cleanupDir {
            try? FileManager.default.removeItem(at: oldCleanup)
        }
        betaPackageCheckState = BetaPackageCheckState(
            inputDisplay: display,
            candidateName: sourceURL.lastPathComponent,
            candidateVersion: "…",
            origin: origin,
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

        let preflight = betaEnginePreflight
        betaPackageCheckTask = Task { [weak self] in
            let (manifest, evaluation) = await Task.detached(priority: .userInitiated) {
                await BetaExtensionCompatibilityGate.evaluateLocalPackage(
                    at: sourceURL,
                    origin: origin,
                    enginePreflight: preflight
                )
            }.value
            guard let self, !Task.isCancelled else {
                if let cleanupDir { try? FileManager.default.removeItem(at: cleanupDir) }
                return
            }

            // 不满足要求时立即清理临时下载目录，绝不残留
            let retainedSource: URL?
            let retainedCleanup: URL?
            if evaluation.verdict == .incompatible {
                if let cleanupDir { try? FileManager.default.removeItem(at: cleanupDir) }
                retainedSource = nil
                retainedCleanup = nil
            } else {
                retainedSource = sourceURL
                retainedCleanup = cleanupDir
            }

            self.betaPackageCheckState = BetaPackageCheckState(
                inputDisplay: display,
                candidateName: manifest?.name ?? sourceURL.lastPathComponent,
                candidateVersion: manifest?.version ?? "—",
                origin: origin,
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
        if !isLoadingCheckedBetaPackage,
           let cleanup = betaPackageCheckState?.temporaryCleanupDirectory {
            try? FileManager.default.removeItem(at: cleanup)
        }
        betaPackageCheckState = nil
    }

    func startLoadCheckedBetaPackage(onSuccess: @escaping () -> Void = {}) {
        guard betaPackageLoadTask == nil else { return }
        betaPackageLoadTask = Task { [weak self] in
            guard let self else { return }
            defer { self.betaPackageLoadTask = nil }
            let ok = await self.loadCheckedBetaPackage()
            if ok && !Task.isCancelled {
                onSuccess()
            }
        }
    }

    @discardableResult
    func loadCheckedBetaPackage() async -> Bool {
        guard !isLoadingCheckedBetaPackage,
              let state = betaPackageCheckState,
              !state.isRunning,
              !state.isLoaded,
              state.evaluation.verdict != .incompatible,
              let sourceURL = state.sourceFileURL else {
            return false
        }

        isLoadingCheckedBetaPackage = true
        defer { isLoadingCheckedBetaPackage = false }

        let cleanupDir = state.temporaryCleanupDirectory
        let targetWorkspace = workspace
        do {
            let importResult = try await Task.detached(priority: .userInitiated) {
                try targetWorkspace.importOrUpgradeExtension(
                    from: sourceURL,
                    logicalID: nil,
                    allowSameVersionReinstall: false,
                    sourceKindOverride: state.origin.sourceKindValue,
                    allowCrossBrowserArchives: true
                )
            }.value
            if let cleanupDir {
                try? FileManager.default.removeItem(at: cleanupDir)
            }
            guard !Task.isCancelled else { return false }
            betaPackageCheckState?.temporaryCleanupDirectory = nil
            betaPackageCheckState?.sourceFileURL = nil
            betaPackageCheckState?.isLoaded = true
            reloadExtensions()
            presentBetaActionBanner(
                title: L10n.text("已加载「%@」为现有扩展", importResult.record.name),
                detail: L10n.text("已通过四层体检并归档至现有扩展中心。"),
                quickGlobalRecordID: importResult.record.isEnabledGlobally ? nil : importResult.record.id
            )
            return true
        } catch {
            if let cleanupDir {
                try? FileManager.default.removeItem(at: cleanupDir)
                betaPackageCheckState?.temporaryCleanupDirectory = nil
                betaPackageCheckState?.sourceFileURL = nil
            }
            guard !Task.isCancelled else { return false }
            presentBetaFailure(
                title: L10n.text("加载扩展失败"),
                detail: error.localizedDescription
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
        presentBetaActionBanner(
            title: L10n.text("已复制脱敏测试版兼容诊断摘要"),
            detail: L10n.text("仅含规则基线版本与体检统计，不含任何个人路径或浏览数据。")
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

        betaOnlineSearchTask = Task { [weak self] in
            guard let self else { return }
            do {
                let data = try await Self.fetchBetaHTTPSData(from: url, maxBytes: 4 * 1024 * 1024, timeout: 15)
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
                self.betaOnlineSearchError = error.localizedDescription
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

    // MARK: - 油猴脚本平台（ScriptCat 实时检索 + 直链 / 本地 .user.js 写入现有 Userscripts 引擎）

    /// 当前是否已安装 Userscripts 原生运行宿主（已安装扩展列表中含 Userscripts，或系统检测到原生 Userscripts 应用）。
    var isBetaUserscriptsHostInstalled: Bool {
        extensions.contains(where: { UserscriptsNativeHost.isUserscriptsExtensionName($0.name) })
            || userscriptsDirectoryStatus?.nativeAppURL != nil
    }

    /// 判断某条平台油猴脚本是否已安装于本地 `Userscripts` 脚本库：
    /// 优先按本次安装登记表与 `@downloadURL/@updateURL`（含 ScriptCat ID）精确匹配，最后回退规范化名称匹配。
    func isBetaUserscriptInstalled(_ item: BetaUserscriptMarketItem) -> Bool {
        if let mappedFilename = betaInstalledUserscriptFilenamesByItemID[item.id],
           userscriptsList.contains(where: { $0.filename == mappedFilename }) {
            return true
        }
        let codeURL = item.scriptCodeURL.lowercased()
        let scriptCatToken: String? = item.id.hasPrefix("scriptcat:")
            ? "/scripts/code/\(item.id.dropFirst("scriptcat:".count))/"
            : nil
        let targetName = item.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let expectedFilename = UserscriptParser.sanitizedFilename(name: item.name, type: "js").lowercased()
        return userscriptsList.contains { parsed in
            let remoteURLs = [parsed.downloadURL, parsed.updateURL]
                .compactMap { $0?.lowercased() }
            if remoteURLs.contains(where: { $0 == codeURL || (scriptCatToken.map($0.contains) ?? false) }) {
                return true
            }
            return parsed.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == targetName
                || parsed.filename.lowercased() == expectedFilename
        }
    }

    /// 拉取 ScriptCat 脚本猫热门或关键词搜索结果；网络不可用时平滑回退到内置精选脚本。
    func loadBetaUserscripts(query: String = "", sort: BetaUserscriptSort = .todayDownload) {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = BetaScriptCatClient.searchURL(query: trimmedQuery, sort: sort, page: 1, size: 24) else { return }

        betaUserscriptFetchTask?.cancel()
        betaUserscriptFetchGeneration &+= 1
        let generation = betaUserscriptFetchGeneration
        betaUserscriptError = nil
        isLoadingBetaUserscripts = true

        betaUserscriptFetchTask = Task { [weak self] in
            guard let self else { return }
            do {
                let data = try await Self.fetchBetaHTTPSData(from: url, maxBytes: 4 * 1024 * 1024, timeout: 15)
                try Task.checkCancellation()
                let remoteItems = try await Task.detached(priority: .userInitiated) {
                    try BetaScriptCatClient.parseListResponse(from: data)
                }.value
                guard !Task.isCancelled, self.betaUserscriptFetchGeneration == generation else { return }
                if trimmedQuery.isEmpty {
                    var seenIDs = Set(remoteItems.map(\.id))
                    let extras = BetaScriptCatClient.builtInFeaturedScripts().filter { seenIDs.insert($0.id).inserted }
                    self.betaUserscriptItems = remoteItems + extras
                } else {
                    self.betaUserscriptItems = remoteItems
                }
                self.hasLoadedLiveBetaUserscripts = true
                self.betaUserscriptLoadedQuery = trimmedQuery
                self.isLoadingBetaUserscripts = false
            } catch {
                guard !Task.isCancelled, self.betaUserscriptFetchGeneration == generation else { return }
                self.isLoadingBetaUserscripts = false
                self.betaUserscriptError = error.localizedDescription
                if self.betaUserscriptItems.isEmpty {
                    self.betaUserscriptItems = BetaScriptCatClient.builtInFeaturedScripts()
                }
            }
        }
    }

    func startInstallBetaUserscript(_ item: BetaUserscriptMarketItem) {
        guard betaUserscriptInstallTasks[item.id] == nil else { return }
        betaUserscriptInstallTasks[item.id] = Task { [weak self] in
            guard let self else { return }
            defer { self.betaUserscriptInstallTasks.removeValue(forKey: item.id) }
            _ = await self.installBetaUserscript(item)
        }
    }

    func startInstallBetaUserscript(fromURLString rawURL: String, onSuccess: @escaping () -> Void = {}) {
        let taskKey = "url:\(rawURL.trimmingCharacters(in: .whitespacesAndNewlines))"
        guard betaUserscriptInstallTasks[taskKey] == nil else { return }
        betaUserscriptInstallTasks[taskKey] = Task { [weak self] in
            guard let self else { return }
            defer { self.betaUserscriptInstallTasks.removeValue(forKey: taskKey) }
            let ok = await self.installBetaUserscript(fromURLString: rawURL)
            if ok && !Task.isCancelled {
                onSuccess()
            }
        }
    }

    func startInstallBetaUserscript(fromLocalFile fileURL: URL, onSuccess: @escaping () -> Void = {}) {
        let taskKey = "file:\(fileURL.standardizedFileURL.path)"
        guard betaUserscriptInstallTasks[taskKey] == nil else { return }
        betaUserscriptInstallTasks[taskKey] = Task { [weak self] in
            guard let self else { return }
            defer { self.betaUserscriptInstallTasks.removeValue(forKey: taskKey) }
            let ok = await self.installBetaUserscript(fromLocalFile: fileURL)
            if ok && !Task.isCancelled {
                onSuccess()
            }
        }
    }

    @discardableResult
    func installBetaUserscript(_ item: BetaUserscriptMarketItem) async -> Bool {
        guard !installingBetaUserscriptIDs.contains(item.id) else { return false }
        guard let downloadURL = BetaUserscriptURLResolver.resolveScriptDownloadURL(item.scriptCodeURL) else {
            presentBetaFailure(
                title: L10n.text("无法安装脚本「%@」", item.name),
                detail: L10n.text("脚本下载地址不在允许的 HTTPS 安全来源白名单内。")
            )
            return false
        }

        installingBetaUserscriptIDs.insert(item.id)
        defer { installingBetaUserscriptIDs.remove(item.id) }

        do {
            let host = userscriptsHost
            let data = try await Self.fetchBetaHTTPSData(from: downloadURL, maxBytes: 5 * 1024 * 1024, timeout: 30)
            try Task.checkCancellation()
            let installed = try await Task.detached(priority: .userInitiated) {
                guard let content = Self.decodeUserscriptText(from: data) else {
                    throw NSError(
                        domain: "SafarierBetaUserscripts",
                        code: -3,
                        userInfo: [NSLocalizedDescriptionKey: L10n.text("无法解码油猴脚本源码文本")]
                    )
                }
                return try host.installUserscript(content: content)
            }.value
            guard !Task.isCancelled else { return false }
            betaInstalledUserscriptFilenamesByItemID[item.id] = installed.filename
            refreshUserscriptsDirectoryStatus()
            refreshUserscriptsState()
            presentBetaActionBanner(
                title: L10n.text("已安装油猴脚本「%@」", installed.name),
                detail: isBetaUserscriptsHostInstalled
                    ? L10n.text("已写入脚本库（%@），可在各环境设置页独立开关或切白名单运行。", installed.filename)
                    : L10n.text("已写入脚本库（%@）；请先在「发现本机 Safari 扩展」启用免费开源的 Userscripts 宿主即可生效。", installed.filename)
            )
            return true
        } catch {
            guard !Task.isCancelled else { return false }
            presentBetaFailure(
                title: L10n.text("安装油猴脚本「%@」失败", item.name),
                detail: error.localizedDescription
            )
            return false
        }
    }

    @discardableResult
    func installBetaUserscript(fromURLString rawURL: String) async -> Bool {
        guard let downloadURL = BetaUserscriptURLResolver.resolveScriptDownloadURL(rawURL) else {
            presentBetaFailure(
                title: L10n.text("无法识别的油猴脚本链接"),
                detail: L10n.text("支持 ScriptCat 脚本猫、Greasy Fork、OpenUserJS 或 GitHub Raw 的 HTTPS .user.js 链接。")
            )
            return false
        }
        let synthetic = BetaUserscriptMarketItem(
            id: "url:\(downloadURL.absoluteString)",
            name: downloadURL.lastPathComponent,
            version: "1.0",
            author: downloadURL.host ?? "Web",
            sourceLabel: L10n.text("远程链接"),
            scene: .general,
            descriptionText: "",
            iconSymbol: "JS",
            iconTintHex: "#4F46E5",
            scriptCodeURL: downloadURL.absoluteString
        )
        return await installBetaUserscript(synthetic)
    }

    @discardableResult
    func installBetaUserscript(fromLocalFile fileURL: URL) async -> Bool {
        do {
            let host = userscriptsHost
            let installed = try await Task.detached(priority: .userInitiated) {
                let maxBytes = 5 * 1024 * 1024
                let data = try Self.readBoundedLocalFile(at: fileURL, maxBytes: maxBytes)
                guard !data.isEmpty, let content = Self.decodeUserscriptText(from: data) else {
                    throw NSError(
                        domain: "SafarierBetaUserscripts",
                        code: -4,
                        userInfo: [NSLocalizedDescriptionKey: L10n.text("脚本内容为空、编码不支持或超出 5 MB 安全上限")]
                    )
                }
                return try host.installUserscript(content: content, maxBytes: maxBytes)
            }.value
            guard !Task.isCancelled else { return false }
            refreshUserscriptsDirectoryStatus()
            refreshUserscriptsState()
            presentBetaActionBanner(
                title: L10n.text("已导入本地油猴脚本「%@」", installed.name),
                detail: L10n.text("已归档为 %@，各浏览器环境可独立启停。", installed.filename)
            )
            return true
        } catch {
            guard !Task.isCancelled else { return false }
            presentBetaFailure(
                title: L10n.text("导入本地油猴脚本失败"),
                detail: error.localizedDescription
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

    /// 通用安全 HTTPS JSON / 文本拉取（后台分块流式接收，无 Cookie 会话、禁非 HTTPS 与内网重定向、硬限制字节上限）。
    nonisolated private static func fetchBetaHTTPSData(from url: URL, maxBytes: Int, timeout: TimeInterval) async throws -> Data {
        guard url.scheme?.lowercased() == "https",
              let host = url.host, !BetaMarketURLResolver.isDisallowedLocalOrPrivateHost(host) else {
            throw NSError(
                domain: "SafarierBetaMarketplace",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: L10n.text("仅允许通过 HTTPS 安全访问远程市场接口")]
            )
        }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        let appVer = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? AboutAndUpdateController.fallbackVersion
        request.setValue("Safarier/\(appVer)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")

        return try await BetaBoundedStreamDownloader.fetchData(
            request: request,
            maxBytes: UInt64(maxBytes),
            httpsErrorDetail: L10n.text("仅允许通过 HTTPS 安全访问远程市场接口"),
            sizeErrorDetail: L10n.text("远程响应超出安全体积上限")
        )
    }

    // MARK: - 内部私有分块流式安全下载（后台线程执行，防超大流 OOM + 禁 HTTP/内网重定向）

    nonisolated private static func downloadBetaPackageToPrivateStaging(
        from url: URL,
        fileExtension: String
    ) async throws -> (fileURL: URL, cleanupDir: URL) {
        guard url.scheme?.lowercased() == "https",
              let host = url.host,
              BetaMarketURLResolver.isAllowedDownloadHost(host),
              !BetaMarketURLResolver.isDisallowedLocalOrPrivateHost(host) else {
            throw NSError(
                domain: "SafarierBetaMarketplace",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: L10n.text("仅允许通过 HTTPS 安全下载扩展包")]
            )
        }
        var request = URLRequest(url: url, timeoutInterval: 120)
        let appVer = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? AboutAndUpdateController.fallbackVersion
        request.setValue("Safarier/\(appVer)", forHTTPHeaderField: "User-Agent")

        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("safarier-beta-dl-\(UUID().uuidString)", isDirectory: true)
        var succeeded = false
        defer {
            if !succeeded {
                try? FileManager.default.removeItem(at: stagingDir)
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
            sizeErrorDetail: L10n.text("扩展包为空或超出 150 MB 安全体积上限")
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

    private func presentBetaActionBanner(
        title: String,
        detail: String? = nil,
        quickGlobalRecordID: UUID? = nil
    ) {
        extensionBannerDismissTask?.cancel()
        let banner = ExtensionActionBanner(
            title: title,
            detail: detail,
            quickGlobalRecordID: quickGlobalRecordID
        )
        extensionBanner = banner
        extensionBannerDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled else { return }
            if self?.extensionBanner?.id == banner.id {
                self?.extensionBanner = nil
            }
        }
    }

    private func presentBetaFailure(title: String, detail: String) {
        message = Message(title: title, detail: detail)
    }
}

/// 分块流式安全下载器：直接按系统网络层交付的数据块写入内存或文件句柄，避免逐字节异步迭代开销；
/// 全程拦截任何降级至非 HTTPS 或指向本机/内网（含 IPv4 / IPv6 / 映射地址）的重定向，并在超限时立即中止连接。
private final class BetaBoundedStreamDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let maxBytes: UInt64
    private let httpsErrorDetail: String
    private let sizeErrorDetail: String
    private var memoryBuffer: Data?
    private var fileHandle: FileHandle?
    private var receivedBytes: UInt64 = 0
    private var blockedUnsafeRedirect = false
    private var continuation: CheckedContinuation<Data, Error>?
    private var activeTask: URLSessionDataTask?
    private var session: URLSession?
    private var finished = false

    private init(memoryBuffer: Data?, fileHandle: FileHandle?, maxBytes: UInt64, httpsErrorDetail: String, sizeErrorDetail: String) {
        self.memoryBuffer = memoryBuffer
        self.fileHandle = fileHandle
        self.maxBytes = maxBytes
        self.httpsErrorDetail = httpsErrorDetail
        self.sizeErrorDetail = sizeErrorDetail
        super.init()
    }

    deinit {
        closeFileSinkUnlocked()
    }

    static func fetchData(
        request: URLRequest,
        maxBytes: UInt64,
        httpsErrorDetail: String,
        sizeErrorDetail: String
    ) async throws -> Data {
        var initialBuffer = Data()
        initialBuffer.reserveCapacity(Int(min(maxBytes, 64 * 1024)))
        let downloader = BetaBoundedStreamDownloader(
            memoryBuffer: initialBuffer,
            fileHandle: nil,
            maxBytes: maxBytes,
            httpsErrorDetail: httpsErrorDetail,
            sizeErrorDetail: sizeErrorDetail
        )
        return try await downloader.run(request: request)
    }

    static func downloadToFile(
        request: URLRequest,
        destinationURL: URL,
        maxBytes: UInt64,
        httpsErrorDetail: String,
        sizeErrorDetail: String
    ) async throws -> UInt64 {
        let writer = try FileHandle(forWritingTo: destinationURL)
        let downloader = BetaBoundedStreamDownloader(
            memoryBuffer: nil,
            fileHandle: writer,
            maxBytes: maxBytes,
            httpsErrorDetail: httpsErrorDetail,
            sizeErrorDetail: sizeErrorDetail
        )
        _ = try await downloader.run(request: request)
        return downloader.totalReceivedBytes
    }

    private var totalReceivedBytes: UInt64 {
        lock.withLock { receivedBytes }
    }

    private func run(request: URLRequest) async throws -> Data {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let queue = OperationQueue()
                queue.maxConcurrentOperationCount = 1
                queue.name = "sh.safarier.beta.stream-downloader"
                let urlSession = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: queue)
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
        if let url = request.url,
           url.scheme?.lowercased() == "https",
           let host = url.host,
           !BetaMarketURLResolver.isDisallowedLocalOrPrivateHost(host) {
            completionHandler(request)
        } else {
            lock.withLock { blockedUnsafeRedirect = true }
            completionHandler(nil)
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let wasBlockedRedirect = lock.withLock { blockedUnsafeRedirect }
        if wasBlockedRedirect {
            completionHandler(.cancel)
            cancel(with: NSError(
                domain: "SafarierBetaMarketplace",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: httpsErrorDetail]
            ))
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
           finalURL.scheme?.lowercased() != "https" || BetaMarketURLResolver.isDisallowedLocalOrPrivateHost(finalURL.host ?? "") {
            completionHandler(.cancel)
            cancel(with: NSError(
                domain: "SafarierBetaMarketplace",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: httpsErrorDetail]
            ))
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
        if let error {
            cancel(with: error)
        } else if lock.withLock({ blockedUnsafeRedirect }) {
            cancel(with: NSError(
                domain: "SafarierBetaMarketplace",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: httpsErrorDetail]
            ))
        } else {
            finishSuccess()
        }
    }
}
