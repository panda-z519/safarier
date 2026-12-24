import AppKit
import ObjectiveC
import WebKit
import SafarierCore
import SafarierWebKit

/// 挂载在 `BrowserSession` 上的 2A 权限确认关联存储（不改动 `BrowserSession.swift`）。
@MainActor
private final class BrowserSessionConsentStorage: NSObject {
    let presenter = BrowserExtensionConsentPresenter()
    var requireExplicitConsentInTests = false
    var promptedExpansionKeys: Set<String> = []
    var activeExpansionPrompts: Set<UUID> = []
}

@MainActor
private var browserSessionConsentStorageKey: UInt8 = 0

/// 浏览器会话扩展生命周期、跨进程双向热同步、固定持久化与统一增删改查门面。
extension BrowserSession {
    struct ExtensionLoadOutcome: Equatable {
        let succeeded: Bool
        let message: String
        let record: SafarierExtensionRecord?
        let action: ExtensionImportAction?

        init(
            succeeded: Bool,
            message: String,
            record: SafarierExtensionRecord?,
            action: ExtensionImportAction? = nil
        ) {
            self.succeeded = succeeded
            self.message = message
            self.record = record
            self.action = action
        }
    }

    // MARK: - 扩展上下文交换与标签重排

    /// 为 WebView Swap 创建新实例，同步应用机型模拟与检查器状态。
    func makeWebViewForSwap(configuration customConfiguration: WKWebViewConfiguration?) -> BrowserWebView {
        let webView = makeWebView(configuration: customConfiguration, alignPopup: false)
        if let deviceSimulation { _ = deviceSimulation.apply(to: webView) }
        return webView
    }

    /// 按目标索引重排多标签窗口中的标签顺序（供 `browser.tabs.create` / `duplicate` 的 `index` 参数使用）。
    func reorderTab(_ controller: BrowserWindowController, toIndex rawIndex: Int, inWindowOf host: BrowserWindowController) {
        guard let tabGroup = host.window.tabGroup ?? controller.window.tabGroup else { return }
        let existing = tabGroup.windows
        guard existing.count > 1, let currentIndex = existing.firstIndex(where: { $0 === controller.window }) else { return }
        let targetIndex = min(max(0, rawIndex), existing.count - 1)
        guard currentIndex != targetIndex else { return }
        let previouslySelected = tabGroup.selectedWindow
        tabGroup.removeWindow(controller.window)
        tabGroup.insertWindow(controller.window, at: min(max(0, targetIndex), tabGroup.windows.count))
        if let previouslySelected, tabGroup.windows.contains(where: { $0 === previouslySelected }) {
            tabGroup.selectedWindow = previouslySelected
        }
        syncTabGroupMembers(for: host.window)
    }

    /// 启动初始化阶段加载当前已启用扩展的版本/修订快照并挂载原生扩展桥接与跨进程同步监听，
    /// 并在初始化完成后异步回收离线/停用期间已卸载扩展遗留的孤儿持久化数据。
    func bootstrapExtensionSupport() {
        if let enabledRecords = try? workspace.enabledExtensions(for: profile) {
            for record in enabledRecords {
                syncedExtensionSnapshots[record.id] = (record.version, record.revision)
            }
        }
        if #available(macOS 15.4, *), let runtime = extensionRuntime as? WebExtensionRuntime {
            extensionBridgeStorage = BrowserExtensionBridge(session: self, runtime: runtime)
        }
        installExtensionsSyncObserver()
        if extensionRuntime != nil {
            Task { @MainActor [weak self] in
                await self?.pruneOrphanedExtensionDataOnStartup()
            }
        }
    }

    /// 对比当前扩展控制器持久化数据记录与工作区已安装扩展清单，回收离线或停用期间彻底卸载的扩展孤儿数据。
    func pruneOrphanedExtensionDataOnStartup() async {
        guard let runtime = extensionRuntime else { return }
        guard let allRecords = try? workspace.extensionRecords() else { return }
        let validIDs = Set(allRecords.map(\.id))
        await runtime.pruneOrphanedExtensionData(keeping: validIDs)
    }

    // MARK: - 跨进程扩展通知监听

    func installExtensionsSyncObserver() {
        let scope = ExtensionsSyncNotification.workspaceScope(for: workspace.root)
        extensionsSyncObserver = DistributedNotificationCenter.default().addObserver(
            forName: ExtensionsSyncNotification.notificationName,
            object: scope,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.reconcileExtensionsFromWorkspace()
            }
        }
    }

    func removeExtensionsSyncObserver() {
        if let observer = extensionsSyncObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            extensionsSyncObserver = nil
        }
        shutdownExtensionConsentPresenterIfLoaded()
    }

    /// 若当前会话曾初始化过 2A 权限确认协调器，则立即安全收口全部挂起中的确认面板（避免无确认会话额外懒分配存储）。
    func shutdownExtensionConsentPresenterIfLoaded() {
        if let existing = objc_getAssociatedObject(self, &browserSessionConsentStorageKey) as? BrowserSessionConsentStorage {
            existing.presenter.shutdown()
        }
    }

    // MARK: - 2A 扩展权限确认接入

    private var consentStorage: BrowserSessionConsentStorage {
        if let existing = objc_getAssociatedObject(self, &browserSessionConsentStorageKey) as? BrowserSessionConsentStorage {
            return existing
        }
        let created = BrowserSessionConsentStorage()
        objc_setAssociatedObject(self, &browserSessionConsentStorageKey, created, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return created
    }

    var extensionConsentPresenter: BrowserExtensionConsentPresenter {
        consentStorage.presenter
    }

    /// 可注入的 2A 扩展启用/权限扩张确认回调（单测使用，避免卡在交互面板上）。
    var extensionConsentHandler: (@MainActor (ExtensionConsentPromptContent) async -> Bool)? {
        get { consentStorage.presenter.consentHandler }
        set { consentStorage.presenter.consentHandler = newValue }
    }

    /// 测试模式下是否强制走非阻塞确认面板而不自动放行首次启用（默认 `false`，兼容既有单测）。
    var requireExplicitExtensionConsentInTests: Bool {
        get { consentStorage.requireExplicitConsentInTests }
        set { consentStorage.requireExplicitConsentInTests = newValue }
    }

    /// 统一的 2A 权限确认入口：
    /// - 注入了 `extensionConsentHandler` 时严格走回调；
    /// - 正式运行态或开启 `requireExplicitExtensionConsentInTests` 时弹出非阻塞面板（自动兼容 `TestWindowPresentation`）；
    /// - 静默单测未注入回调时：仅对 `.initialEnable` 自动放行以兼容既有测试，对 `.permissionsExpanded` 严守 Fail-Closed 返回 `false`。
    func confirmExtensionConsent(
        _ content: ExtensionConsentPromptContent,
        relativeTo anchorWindow: NSWindow? = nil
    ) async -> Bool {
        if extensionConsentHandler != nil {
            return await extensionConsentPresenter.requestConsent(content, relativeTo: anchorWindow)
        }
        let isXCTest = NSClassFromString("XCTestCase") != nil
        if isXCTest && !requireExplicitExtensionConsentInTests {
            return content.reason == .initialEnable
        }
        return await extensionConsentPresenter.requestConsent(
            content,
            relativeTo: anchorWindow ?? frontmostController?.window
        )
    }

    /// 针对权限扩张的扩展触发一次非阻塞重新确认；用户同意后写入单环境 consent 并立即热加载生效。
    @discardableResult
    func reconfirmExtensionPermissions(
        id: UUID,
        relativeTo anchorWindow: NSWindow? = nil
    ) async throws -> Bool {
        guard let existing = try workspace.extensionRecords().first(where: { $0.id == id }) else {
            throw WorkspaceError.extensionNotFound(id)
        }
        let evaluation = try workspace.evaluateExtensionConsent(for: existing, profile: profile)
        guard evaluation.requiresConfirmation else {
            if existing.isEnabled(for: profile.id, ignoreGlobal: profile.ignoreGlobalExtensions),
               let runtime = extensionRuntime {
                markExtensionSynced(existing)
                await runtime.reload(existing)
            }
            return true
        }
        let content = ExtensionConsentPromptContent(
            record: existing,
            evaluation: evaluation,
            targetScope: .profile(name: profile.name, isEphemeral: isPrivate)
        )
        let approved = await confirmExtensionConsent(content, relativeTo: anchorWindow)
        guard approved else {
            refreshAllExtensionToolbars(includeSheets: true)
            return false
        }
        if existing.isEnabled(for: profile.id, ignoreGlobal: profile.ignoreGlobalExtensions) {
            try workspace.recordProfileExtensionConsent(existing.id, for: profile.id, summary: evaluation.currentSummary)
        } else {
            try workspace.enableExtension(existing.id, for: profile.id, consentedTo: evaluation.currentSummary)
        }
        if let updated = try workspace.extensionRecords().first(where: { $0.id == id }) {
            markExtensionSynced(updated)
            if let runtime = extensionRuntime {
                await runtime.reload(updated)
            }
        }
        refreshAllExtensionToolbars(includeSheets: true)
        return true
    }

    private func expansionPromptKey(for record: SafarierExtensionRecord) -> String {
        "\(record.id.uuidString)|\(record.revision ?? record.version)"
    }

    private func schedulePermissionExpansionPromptIfNeeded(
        for record: SafarierExtensionRecord,
        evaluation: ExtensionConsentEvaluation
    ) {
        let isXCTest = NSClassFromString("XCTestCase") != nil
        guard extensionConsentHandler != nil || !isXCTest || requireExplicitExtensionConsentInTests else {
            return
        }
        let storage = consentStorage
        let key = expansionPromptKey(for: record)
        guard !storage.promptedExpansionKeys.contains(key),
              !storage.activeExpansionPrompts.contains(record.id) else {
            return
        }
        storage.promptedExpansionKeys.insert(key)
        storage.activeExpansionPrompts.insert(record.id)
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.consentStorage.activeExpansionPrompts.remove(record.id) }
            let content = ExtensionConsentPromptContent(
                record: record,
                evaluation: evaluation,
                targetScope: .profile(name: self.profile.name, isEphemeral: self.isPrivate)
            )
            let approved = await self.confirmExtensionConsent(content)
            guard approved else {
                self.refreshAllExtensionToolbars(includeSheets: true)
                return
            }
            do {
                try self.workspace.recordProfileExtensionConsent(
                    record.id,
                    for: self.profile.id,
                    summary: evaluation.currentSummary
                )
                if let latest = try self.workspace.extensionRecords().first(where: { $0.id == record.id }) {
                    self.markExtensionSynced(latest)
                    if let runtime = self.extensionRuntime {
                        await runtime.load(latest)
                    }
                }
            } catch {
                // 保持当前失败状态，待用户在管理面板中手动重试。
            }
            self.refreshAllExtensionToolbars(includeSheets: true)
        }
    }

    // MARK: - 冷启动等待扩展就位

    /// 带短超时等待当前环境已启用的扩展就位（超时绝不卡死），随后再打开首批 URL。
    func startAfterWaitingForExtensions(
        urls: [URL],
        background: Bool = false,
        timeout: TimeInterval = 1.5
    ) async {
        await waitForExtensionsBeforeInitialNavigation(timeout: timeout)
        scheduleStart(urls: urls, background: background)
    }

    /// 等待扩展运行时完成首批加载，最多等待 `timeout` 秒后立刻放行。
    /// 使用单次触发续体与独立超时任务竞速：超时或外层取消时立即返回并取消等待任务，即使自定义运行时未响应取消也绝不阻塞冷启动。
    func waitForExtensionsBeforeInitialNavigation(timeout: TimeInterval = 1.5) async {
        guard let runtime = extensionRuntime, !runtime.states.isEmpty else { return }
        let clampedTimeout = max(0.05, timeout)
        let timeoutNanoseconds = UInt64(clampedTimeout * 1_000_000_000)

        @MainActor
        final class WaitRaceState {
            var continuation: CheckedContinuation<Void, Never>?
            var finished = false
            var settleTask: Task<Void, Never>?
            var timeoutTask: Task<Void, Never>?

            func finish() {
                guard !finished else { return }
                finished = true
                let pending = continuation
                continuation = nil
                settleTask?.cancel()
                timeoutTask?.cancel()
                settleTask = nil
                timeoutTask = nil
                pending?.resume()
            }
        }

        let state = WaitRaceState()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if Task.isCancelled || state.finished {
                    state.finish()
                    continuation.resume()
                    return
                }
                state.continuation = continuation
                state.settleTask = Task { @MainActor in
                    await runtime.waitUntilSettled()
                    state.finish()
                }
                state.timeoutTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                    state.finish()
                }
            }
        } onCancel: {
            Task { @MainActor in
                state.finish()
            }
        }
    }

    // MARK: - 扩展页面配置与生命周期桥接

    /// 解析目标 URL 所需的 `WKWebViewConfiguration` 与扩展上下文标识（非扩展 URL 返回 `(nil, nil)` 使用默认网页配置）。
    func resolvedWebViewConfiguration(for url: URL?) -> (configuration: WKWebViewConfiguration?, extensionContextID: String?) {
        guard let url,
              #available(macOS 15.4, *),
              let runtime = extensionRuntime as? WebExtensionRuntime,
              let extContext = runtime.controller.extensionContext(for: url) else {
            return (nil, nil)
        }
        return (extContext.webViewConfiguration, extContext.uniqueIdentifier)
    }

    /// 查询扩展页面 URL 对应的友好扩展名称（供地址栏与标签标题显示）。
    func extensionDisplayName(for url: URL) -> String? {
        guard #available(macOS 15.4, *),
              let runtime = extensionRuntime as? WebExtensionRuntime,
              let extContext = runtime.controller.extensionContext(for: url) else {
            return nil
        }
        return extContext.safarierDisplayName
    }

    func notifyExtensionWindowOpened(_ controller: BrowserWindowController) {
        if #available(macOS 15.4, *) { extensionBridge?.didOpenWindow(controller) }
    }

    func notifyExtensionTabOpened(_ controller: BrowserWindowController, inWindowOf host: BrowserWindowController, active: Bool) {
        if #available(macOS 15.4, *) { extensionBridge?.didOpenTab(controller, inWindowOf: host, active: active) }
    }

    func notifyExtensionControllerFocused(_ controller: BrowserWindowController) {
        if #available(macOS 15.4, *) { extensionBridge?.didFocusController(controller) }
    }

    @available(macOS 15.4, *)
    func notifyExtensionTabProperties(_ properties: WKWebExtension.TabChangedProperties, for controller: BrowserWindowController) {
        extensionBridge?.didChangeTabProperties(properties, for: controller)
    }

    func reconcileExtensionWindowsIfNeeded() {
        if #available(macOS 15.4, *) {
            extensionBridge?.reconcileWindows(emitMoveEvents: true)
        }
    }

    // MARK: - 新标签页覆写与工具栏固定持久化

    /// 是否允许已加载扩展覆写新建空白标签页（默认开启，可在偏好中关闭）。
    var allowsExtensionNewTabOverride: Bool {
        get { preferences.object(forKey: Self.allowExtensionNewTabOverrideKey) as? Bool ?? true }
        set { preferences.set(newValue, forKey: Self.allowExtensionNewTabOverrideKey) }
    }

    /// 返回当前已加载扩展声明的新标签页覆写 URL（未声明或已禁用覆写时返回 `nil`）。
    func extensionOverrideNewTabPageURL() -> URL? {
        guard allowsExtensionNewTabOverride,
              #available(macOS 15.4, *),
              let runtime = extensionRuntime as? WebExtensionRuntime else {
            return nil
        }
        for entry in runtime.orderedLoadedContexts {
            if let overrideURL = entry.context.overrideNewTabPageURL {
                return overrideURL
            }
        }
        return nil
    }

    private var unpinnedExtensionsKey: String {
        Self.unpinnedExtensionsKeyPrefix + profile.id.uuidString
    }

    var unpinnedExtensionIDs: Set<UUID> {
        let raw = preferences.stringArray(forKey: unpinnedExtensionsKey) ?? []
        return Set(raw.compactMap(UUID.init(uuidString:)))
    }

    func isExtensionPinnedToToolbar(_ recordID: UUID) -> Bool {
        !unpinnedExtensionIDs.contains(recordID)
    }

    func setExtensionPinnedToToolbar(_ pinned: Bool, for recordID: UUID) {
        var current = unpinnedExtensionIDs
        if pinned {
            current.remove(recordID)
        } else {
            current.insert(recordID)
        }
        let sorted = current.map(\.uuidString).sorted()
        preferences.set(sorted, forKey: unpinnedExtensionsKey)
        refreshAllExtensionToolbars(includeSheets: false)
    }

    /// 彻底卸载扩展时回收 `unpinnedExtensionIDs` 中残留的孤儿 UUID。
    func removeUnpinnedExtensionID(_ recordID: UUID) {
        var current = unpinnedExtensionIDs
        guard current.remove(recordID) != nil else { return }
        let sorted = current.map(\.uuidString).sorted()
        preferences.set(sorted, forKey: unpinnedExtensionsKey)
    }

    func refreshAllExtensionToolbars(includeSheets: Bool = true) {
        for controller in openControllers {
            controller.refreshExtensionToolbar()
            if includeSheets {
                controller.extensionsSheet?.reloadFromExternalChange()
            }
        }
    }

    func notifyExtensionsChanged() {
        onExtensionsDidChange(ExtensionsSyncNotification.workspaceScope(for: workspace.root))
    }

    @discardableResult
    func openExtensionOptionsPage(for recordID: UUID, preferredHost: BrowserWindowController? = nil) -> BrowserWindowController? {
        if #available(macOS 15.4, *) {
            return extensionBridge?.openOptionsPage(for: recordID, preferredHost: preferredHost)
        }
        return nil
    }

    // MARK: - 扩展启停 / 重载 / 卸载 / 导入统一门面

    /// 记录指定扩展已同步的磁盘版本与修订信息，供跨进程双向热同步增量比对。
    func markExtensionSynced(_ record: SafarierExtensionRecord) {
        syncedExtensionSnapshots[record.id] = (record.version, record.revision)
    }

    /// 后台异步解压并导入/原地升级扩展，回到主线程完成 2A 权限确认后再启用并热加载，绝不冻结主线程。
    func importAndLoadExtension(from url: URL, relativeTo anchorWindow: NSWindow? = nil) async -> ExtensionLoadOutcome {
        let workspace = self.workspace
        let profileID = self.profile.id
        let ignoreGlobal = self.profile.ignoreGlobalExtensions
        do {
            let importResult: ExtensionImportResult = try await Task.detached(priority: .userInitiated) {
                try workspace.importOrUpgradeExtension(from: url)
            }.value
            var record = importResult.record
            if #available(macOS 15.4, *) {
                extensionBridge?.invalidateNativeMessagingCaches()
            }

            let displayLabel: String
            switch importResult.action {
            case .installed:
                displayLabel = record.name
            case .upgraded(let previousVersion):
                let prevText = ExtensionVersion.displayString(previousVersion)
                let nextText = ExtensionVersion.displayString(record.version)
                displayLabel = "\(record.name) (\(prevText) → \(nextText))"
            }

            if ignoreGlobal && record.isEnabledGlobally {
                markExtensionSynced(record)
                refreshAllExtensionToolbars()
                return ExtensionLoadOutcome(
                    succeeded: true,
                    message: L10n.text("已更新全局扩展：%@；当前环境已开启「忽略全局启用的扩展」，未在此环境加载。", displayLabel),
                    record: record,
                    action: importResult.action
                )
            }

            let isAlreadyEnabled = record.isEnabled(for: profileID, ignoreGlobal: ignoreGlobal)
            let evaluation = try workspace.evaluateExtensionConsent(for: record, profile: profile)
            if evaluation.requiresConfirmation {
                let content = ExtensionConsentPromptContent(
                    record: record,
                    evaluation: evaluation,
                    targetScope: .profile(name: profile.name, isEphemeral: isPrivate)
                )
                let approved = await confirmExtensionConsent(content, relativeTo: anchorWindow)
                guard approved else {
                    if isAlreadyEnabled, let runtime = extensionRuntime {
                        markExtensionSynced(record)
                        await runtime.load(record)
                    } else {
                        refreshAllExtensionToolbars()
                    }
                    let cancelledMessage: String
                    if case .needsConfirmation(reason: .permissionsExpanded) = evaluation.status {
                        cancelledMessage = L10n.text("已升级扩展「%@」，但权限已变更，重新确认后生效。", displayLabel)
                    } else {
                        cancelledMessage = L10n.text("已安装扩展「%@」，但未启用（已取消权限确认）。", displayLabel)
                    }
                    return ExtensionLoadOutcome(
                        succeeded: false,
                        message: cancelledMessage,
                        record: record,
                        action: importResult.action
                    )
                }
                if isAlreadyEnabled {
                    try workspace.recordProfileExtensionConsent(record.id, for: profileID, summary: evaluation.currentSummary)
                } else {
                    try workspace.enableExtension(record.id, for: profileID, consentedTo: evaluation.currentSummary)
                }
                if let refreshed = try workspace.extensionRecords().first(where: { $0.id == record.id }) {
                    record = refreshed
                }
            } else if !isAlreadyEnabled {
                try workspace.enableExtension(record.id, for: profileID)
                if let refreshed = try workspace.extensionRecords().first(where: { $0.id == record.id }) {
                    record = refreshed
                }
            }

            markExtensionSynced(record)

            if let runtime = extensionRuntime {
                await runtime.load(record)
                if #available(macOS 15.4, *), extensionBridge != nil {
                    // runtime.load 已通过 handleRuntimeStateChange 同步刷新全部窗口工具栏与管理面板。
                } else {
                    refreshAllExtensionToolbars()
                }
                switch runtime.states[record.id] {
                case .loaded?:
                    return ExtensionLoadOutcome(
                        succeeded: true,
                        message: L10n.text("已加载扩展：%@", displayLabel),
                        record: record,
                        action: importResult.action
                    )
                case .failed(let reason)?:
                    return ExtensionLoadOutcome(
                        succeeded: false,
                        message: L10n.text("扩展已安装但加载失败：%@（%@）", record.name, reason),
                        record: record,
                        action: importResult.action
                    )
                case .pending?:
                    return ExtensionLoadOutcome(
                        succeeded: true,
                        message: L10n.text("扩展已安装，正在加载：%@", displayLabel),
                        record: record,
                        action: importResult.action
                    )
                case nil:
                    return ExtensionLoadOutcome(
                        succeeded: false,
                        message: L10n.text("扩展已安装但未完成加载：%@", record.name),
                        record: record,
                        action: importResult.action
                    )
                }
            } else {
                refreshAllExtensionToolbars()
                return ExtensionLoadOutcome(
                    succeeded: true,
                    message: L10n.text("已安装扩展：%@；当前 WebKit 不提供扩展运行时，重启环境后仍会保留。", displayLabel),
                    record: record,
                    action: importResult.action
                )
            }
        } catch {
            return ExtensionLoadOutcome(
                succeeded: false,
                message: L10n.text("扩展加载失败：%@", DisplayText.describe(error)),
                record: nil,
                action: nil
            )
        }
    }

    /// 在当前环境启用并立即热加载指定扩展（接入 2A 权限确认；用户取消时返回 `nil` 且保持原状态不启用）。
    @discardableResult
    func enableAndLoadExtension(id: UUID, relativeTo anchorWindow: NSWindow? = nil) async throws -> SafarierExtensionRecord? {
        guard let existing = try workspace.extensionRecords().first(where: { $0.id == id }) else {
            return nil
        }
        if profile.ignoreGlobalExtensions && existing.isEnabledGlobally {
            refreshAllExtensionToolbars()
            return existing
        }

        let evaluation: ExtensionConsentEvaluation?
        do {
            evaluation = try workspace.evaluateExtensionConsent(for: existing, profile: profile)
        } catch WorkspaceError.invalidExtensionManifest, WorkspaceError.extensionSourceNotFound {
            // 已安装扩展目录缺失或损坏 manifest.json 时，写入显式零权限指纹（绝不退化为 .legacyInherited），
            // 再交由 runtime.load 进入 .failed 向用户展示明确的加载失败原因；日后修复带权限的 manifest 仍强制走 2A 确认。
            evaluation = nil
        }

        if let evaluation {
            if evaluation.requiresConfirmation {
                let content = ExtensionConsentPromptContent(
                    record: existing,
                    evaluation: evaluation,
                    targetScope: .profile(name: profile.name, isEphemeral: isPrivate)
                )
                let approved = await confirmExtensionConsent(content, relativeTo: anchorWindow)
                guard approved else {
                    refreshAllExtensionToolbars()
                    return nil
                }
                if existing.isEnabled(for: profile.id, ignoreGlobal: profile.ignoreGlobalExtensions) {
                    try workspace.recordProfileExtensionConsent(id, for: profile.id, summary: evaluation.currentSummary)
                } else {
                    try workspace.enableExtension(id, for: profile.id, consentedTo: evaluation.currentSummary)
                }
            } else {
                try workspace.enableExtension(id, for: profile.id)
            }
        } else {
            try workspace.enableExtension(id, for: profile.id, consentedTo: ExtensionPermissionSummary())
        }

        let record = try workspace.extensionRecords().first(where: { $0.id == id })
        if let record, record.isEnabled(for: profile.id, ignoreGlobal: profile.ignoreGlobalExtensions), let runtime = extensionRuntime {
            syncedExtensionSnapshots[record.id] = (record.version, record.revision)
            await runtime.load(record)
        } else {
            refreshAllExtensionToolbars()
        }
        return record
    }

    /// 在当前环境停用并立即热卸载指定扩展（`SafarierWorkspace.disableExtension` 已发送跨进程同步通知，此处不重复双发）。
    func disableAndUnloadExtension(id: UUID) throws {
        try workspace.disableExtension(id, for: profile.id)
        syncedExtensionSnapshots.removeValue(forKey: id)
        if #available(macOS 15.4, *) {
            extensionBridge?.closeActivePopupIfOwned(by: id)
        }
        let hadTrackedRuntime = extensionRuntime?.states[id] != nil
        extensionRuntime?.unload(id)
        if extensionRuntime == nil || !hadTrackedRuntime {
            refreshAllExtensionToolbars()
        }
    }

    /// 显式重载当前环境中的单条扩展（仅重载运行时上下文，不修改磁盘启用开关）。
    @discardableResult
    func reloadExtension(id: UUID) async throws -> SafarierExtensionRecord? {
        guard let record = try workspace.extensionRecords().first(where: { $0.id == id }) else {
            throw WorkspaceError.extensionNotFound(id)
        }
        guard record.isEnabled(for: profile.id, ignoreGlobal: profile.ignoreGlobalExtensions) else { return record }
        markExtensionSynced(record)
        if #available(macOS 15.4, *) {
            extensionBridge?.closeActivePopupIfOwned(by: id)
        }
        if let runtime = extensionRuntime {
            await runtime.reload(record)
        }
        refreshAllExtensionToolbars()
        return record
    }

    /// 从本地工作区彻底卸载扩展，并同步清理会话快照、关闭激活弹窗、清理工具栏固定偏好、卸载运行时上下文及清除扩展本地数据。
    /// 写盘失败时抛错且保持内存运行时与快照完整，避免状态脱节。
    func uninstallExtension(id: UUID) async throws {
        _ = try workspace.removeExtension(id: id)
        syncedExtensionSnapshots.removeValue(forKey: id)
        removeUnpinnedExtensionID(id)
        if #available(macOS 15.4, *) {
            extensionBridge?.closeActivePopupIfOwned(by: id)
            extensionBridge?.invalidateNativeMessagingCaches()
        }
        extensionRuntime?.unload(id)
        await extensionRuntime?.removeExtensionData(for: id)
    }

    // MARK: - 双向热同步

    /// 监听到跨进程 `ExtensionsSyncNotification` 后的增量双向热同步：
    /// 新增或版本/revision 变化的扩展自动加载/重载；启动期仍处于 `.pending` 且版本/修订未变的扩展不被打断重跑；
    /// 被禁用或卸载的扩展自动卸载（彻底卸载时联动清理扩展数据），并刷新工具栏与已打开面板。
    func reconcileExtensionsFromWorkspace() async {
        if isReconcilingExtensions {
            needsAnotherExtensionReconcile = true
            return
        }
        isReconcilingExtensions = true
        defer {
            isReconcilingExtensions = false
            if needsAnotherExtensionReconcile {
                needsAnotherExtensionReconcile = false
                Task { @MainActor [weak self] in
                    await self?.reconcileExtensionsFromWorkspace()
                }
            }
        }

        let allRecords: [SafarierExtensionRecord]
        do {
            allRecords = try workspace.extensionRecords()
        } catch {
            return
        }
        if #available(macOS 15.4, *) {
            extensionBridge?.invalidateNativeMessagingCaches()
        }
        let allIDs = Set(allRecords.map(\.id))
        let enabledRecords = allRecords.filter { $0.isEnabled(for: profile.id, ignoreGlobal: profile.ignoreGlobalExtensions) }
        let enabledIDs = Set(enabledRecords.map(\.id))

        if let runtime = extensionRuntime {
            // 1. 卸载被禁用或已彻底卸载的扩展；若已从扩展库彻底移除则联动关闭弹窗、清理工具栏偏好与扩展本地数据。
            let trackedIDs = Set(runtime.loadedRecordIDs()).union(runtime.states.keys)
            for id in trackedIDs where !enabledIDs.contains(id) {
                if #available(macOS 15.4, *) {
                    extensionBridge?.closeActivePopupIfOwned(by: id)
                }
                runtime.unload(id)
                syncedExtensionSnapshots.removeValue(forKey: id)
                if !allIDs.contains(id) {
                    removeUnpinnedExtensionID(id)
                    await runtime.removeExtensionData(for: id)
                }
            }

            // 回收此前已停用（不在 trackedIDs 中）但本次被彻底卸载的扩展固定偏好项
            for unpinnedID in unpinnedExtensionIDs where !allIDs.contains(unpinnedID) {
                removeUnpinnedExtensionID(unpinnedID)
            }

            // 2. 单次构建已加载集合；加载新增启用或版本/修订变化的扩展，不打断未变化的 `.pending` 启动加载。
            // 若升级后权限清单扩张（`.permissionsExpanded`），先由 runtime 拦截停用旧上下文，并触发非阻塞重新确认面板。
            let loadedSet = Set(runtime.loadedRecordIDs())
            for record in enabledRecords {
                let isLoaded = loadedSet.contains(record.id)
                let previous = syncedExtensionSnapshots[record.id]
                let changedVersionOrRevision = previous == nil
                    || previous?.version != record.version
                    || previous?.revision != record.revision
                if runtime.states[record.id] == .pending && !changedVersionOrRevision {
                    continue
                }
                let consentEvaluation = try? workspace.evaluateExtensionConsent(for: record, profile: profile)
                let isExpanded = consentEvaluation?.status == .needsConfirmation(reason: .permissionsExpanded)
                if !isLoaded || changedVersionOrRevision {
                    if isLoaded, #available(macOS 15.4, *) {
                        extensionBridge?.closeActivePopupIfOwned(by: record.id)
                    }
                    syncedExtensionSnapshots[record.id] = (record.version, record.revision)
                    await runtime.load(record)
                    if isExpanded, let consentEvaluation {
                        schedulePermissionExpansionPromptIfNeeded(for: record, evaluation: consentEvaluation)
                    }
                } else if isExpanded, let consentEvaluation {
                    await runtime.load(record)
                    schedulePermissionExpansionPromptIfNeeded(for: record, evaluation: consentEvaluation)
                }
            }
        } else {
            for unpinnedID in unpinnedExtensionIDs where !allIDs.contains(unpinnedID) {
                removeUnpinnedExtensionID(unpinnedID)
            }
            syncedExtensionSnapshots = Dictionary(
                uniqueKeysWithValues: enabledRecords.map { ($0.id, ($0.version, $0.revision)) }
            )
        }

        refreshAllExtensionToolbars(includeSheets: true)
    }
}
