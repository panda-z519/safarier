import AppKit
import WebKit
import SafarierCore
import SafarierWebKit

/// 浏览器内原生 AppKit 交互式扩展管理面板（支持分组展示、纯内存搜索过滤、原地诊断展开、热开关、单扩展重载、打开选项页与卸载确认）。
@MainActor
final class BrowserExtensionsSheetController: NSObject, NSSearchFieldDelegate {
    static let sheetWidth: CGFloat = 620
    static let listHeight: CGFloat = 340

    unowned let session: BrowserSession
    weak var hostController: BrowserWindowController?

    let panel: NSPanel
    let titleLabel: NSTextField
    let subtitleLabel: NSTextField
    let searchField = NSSearchField()
    let feedbackLabel: NSTextField
    let scrollView = NSScrollView()
    private let listDocumentView = FlippedStackContainerView()
    let listStack = NSStackView()
    let emptyContainer = NSView()
    private let emptyTitleLabel = NSTextField(labelWithString: "")
    private let emptyDescLabel = NSTextField(wrappingLabelWithString: "")
    let emptyLoadButton: NSButton
    let footerLoadButton: NSButton
    let closeButton: NSButton

    private(set) var rows: [ExtensionManagementRowView] = []
    private(set) var sectionTitles: [String] = []
    private(set) var reloadCount = 0
    /// 缓存已从磁盘读取的扩展列表与磁盘图标，避免搜索敲键或诊断展开反复读盘。
    private var cachedRecords: [SafarierExtensionRecord] = []
    private var cachedDiskIcons: [String: NSImage] = [:]
    private var busyRecordIDs: Set<UUID> = []
    private var expandedDiagnosticsIDs: Set<UUID> = []
    private var suppressExternalReloadsCount = 0
    private var isImporting = false
    private weak var hostWindow: NSWindow?

    /// 复制错误信息写入的剪贴板（测试可替换为私有剪贴板）。
    var diagnosticsPasteboard: NSPasteboard = .general
    /// 关闭面板后的清理回调。
    var onFinished: (() -> Void)?
    /// 可注入的卸载确认钩子（单测使用，避免阻塞在模态确认框）。
    var confirmUninstallHandler: ((SafarierExtensionRecord) -> Bool)?
    /// 可注入的 2A 权限确认钩子（单测使用，优先级高于 `session.extensionConsentHandler`）。
    var confirmConsentHandler: (@MainActor (ExtensionConsentPromptContent) async -> Bool)?

    var isShowingEmptyState: Bool { !emptyContainer.isHidden }

    init(session: BrowserSession, hostController: BrowserWindowController) {
        self.session = session
        self.hostController = hostController

        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.sheetWidth, height: 480),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true

        titleLabel = NSTextField(labelWithString: L10n.text("管理扩展"))
        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLabel.textColor = .labelColor

        subtitleLabel = NSTextField(wrappingLabelWithString: L10n.text("环境「%@」的扩展，开关与卸载均立即生效。", session.profile.name))
        subtitleLabel.font = .systemFont(ofSize: 11)
        subtitleLabel.textColor = .secondaryLabelColor

        searchField.placeholderString = L10n.text("搜索已安装扩展")
        searchField.sendsSearchStringImmediately = true

        feedbackLabel = NSTextField(wrappingLabelWithString: "")
        feedbackLabel.font = .systemFont(ofSize: 11)
        feedbackLabel.textColor = .systemRed
        feedbackLabel.isHidden = true

        emptyLoadButton = NSButton(title: L10n.text("加载扩展…"), target: nil, action: nil)
        emptyLoadButton.bezelStyle = .rounded

        footerLoadButton = NSButton(title: L10n.text("加载扩展…"), target: nil, action: nil)
        footerLoadButton.bezelStyle = .rounded

        closeButton = NSButton(title: L10n.text("关闭"), target: nil, action: nil)
        closeButton.bezelStyle = .rounded
        closeButton.keyEquivalent = "\u{1b}"

        super.init()

        searchField.delegate = self
        searchField.target = self
        searchField.action = #selector(searchChanged(_:))
        emptyLoadButton.target = self
        emptyLoadButton.action = #selector(loadExtensionClicked(_:))
        footerLoadButton.target = self
        footerLoadButton.action = #selector(loadExtensionClicked(_:))
        closeButton.target = self
        closeButton.action = #selector(closeClicked(_:))

        buildLayout()
        reload()
    }

    func present(attachedTo window: NSWindow) {
        hostWindow = window
        reload()
        window.beginSheet(panel) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.hostWindow = nil
                let finish = self.onFinished
                self.onFinished = nil
                finish?()
            }
        }
    }

    func dismiss() {
        let window = hostWindow
        hostWindow = nil
        let finish = onFinished
        onFinished = nil
        if let window, window.attachedSheet === panel {
            window.endSheet(panel)
        } else {
            panel.orderOut(nil)
        }
        finish?()
    }

    /// 响应外部运行时或工具栏变更的刷新入口；面板内部正在执行切换/卸载/导入操作时延后至收口单次刷新。
    func reloadFromExternalChange() {
        guard suppressExternalReloadsCount == 0 else { return }
        reload()
    }

    func controlTextDidChange(_ notification: Notification) {
        applySearchFilter()
    }

    @objc private func searchChanged(_ sender: Any?) {
        applySearchFilter()
    }

    /// 从磁盘读取最新扩展列表并更新缓存后重建视图（供首次展示与外部/操作变更刷新调用）。
    func reload() {
        reloadCount += 1
        do {
            cachedRecords = try session.workspace.extensionRecords()
        } catch {
            showFeedback(L10n.text("无法读取扩展列表：%@", DisplayText.describe(error)), isError: true)
            cachedRecords = []
        }
        let validKeys = Set(cachedRecords.map(Self.iconCacheKey(for:)))
        cachedDiskIcons = cachedDiskIcons.filter { validKeys.contains($0.key) }
        applySearchFilter()
    }

    /// 仅基于内存缓存 `cachedRecords` 与 `cachedDiskIcons` 按关键词过滤渲染，避免敲键搜索阻塞主线程读盘。
    func applySearchFilter() {
        for view in listStack.arrangedSubviews {
            listStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        rows.removeAll()
        sectionTitles.removeAll()

        let query = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let filteredRecords: [SafarierExtensionRecord]
        if query.isEmpty {
            filteredRecords = cachedRecords
        } else {
            filteredRecords = cachedRecords.filter { record in
                record.name.localizedCaseInsensitiveContains(query)
                    || record.version.localizedCaseInsensitiveContains(query)
                    || (record.descriptionText?.localizedCaseInsensitiveContains(query) ?? false)
            }
        }

        if filteredRecords.isEmpty {
            if cachedRecords.isEmpty {
                emptyTitleLabel.stringValue = L10n.text("当前没有已安装扩展。")
                emptyDescLabel.stringValue = L10n.text("支持导入 Safari 原生扩展目录、.app、.appex 或 .zip 扩展包，加载后立即在当前环境生效。")
                emptyLoadButton.isHidden = false
            } else {
                emptyTitleLabel.stringValue = L10n.text("没有找到与「%@」相符的扩展", query)
                emptyDescLabel.stringValue = L10n.text("请尝试其他关键词，或清空搜索框查看全部扩展。")
                emptyLoadButton.isHidden = true
            }
            emptyContainer.isHidden = false
            scrollView.isHidden = true
            return
        }

        emptyContainer.isHidden = true
        scrollView.isHidden = false

        let globalRecords = filteredRecords.filter(\.isEnabledGlobally)
        let profileRecords = filteredRecords.filter { !$0.isEnabledGlobally }
        let groups: [(title: String, records: [SafarierExtensionRecord])] = [
            (L10n.text("全局扩展（%lld）", globalRecords.count), globalRecords),
            (L10n.text("本环境单独扩展（%lld）", profileRecords.count), profileRecords),
        ].filter { !$0.records.isEmpty }

        let profileID = session.profile.id
        for group in groups {
            let header = ExtensionSectionHeaderView(title: group.title)
            header.translatesAutoresizingMaskIntoConstraints = false
            listStack.addArrangedSubview(header)
            header.widthAnchor.constraint(equalTo: listStack.widthAnchor).isActive = true
            sectionTitles.append(group.title)

            for record in group.records {
                let row = makeRowView(for: record, profileID: profileID)
                row.translatesAutoresizingMaskIntoConstraints = false
                listStack.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: listStack.widthAnchor).isActive = true
                rows.append(row)
            }
        }
        listDocumentView.layoutSubtreeIfNeeded()
    }

    private func makeRowView(for record: SafarierExtensionRecord, profileID: UUID) -> ExtensionManagementRowView {
        let ignoreGlobal = session.profile.ignoreGlobalExtensions
        let ignoredGlobally = ignoreGlobal && record.isEnabledGlobally
        let scopeState = record.scopeState(for: profileID, ignoreGlobal: ignoreGlobal)
        let enabled = record.isEnabled(for: profileID, ignoreGlobal: ignoreGlobal)
        let presentation = resolvePresentation(for: record, scopeState: scopeState)
        let row = ExtensionManagementRowView(
            record: record,
            scopeState: scopeState,
            icon: presentation.icon,
            isEnabled: enabled,
            statusColor: presentation.color,
            statusTextColor: presentation.textColor,
            statusText: ignoredGlobally ? L10n.text("已忽略全局扩展") : presentation.text,
            statusToolTip: ignoredGlobally ? L10n.text("当前环境已开启「忽略全局启用的扩展」，全局扩展不生效。") : presentation.toolTip,
            canOpenOptions: presentation.canOpenOptions,
            isBusy: busyRecordIDs.contains(record.id),
            isGlobalIgnored: ignoredGlobally,
            warningBadgeTitle: presentation.warningBadgeTitle,
            diagnosticMessages: presentation.diagnosticMessages,
            isDiagnosticsExpanded: expandedDiagnosticsIDs.contains(record.id),
            hasRuntimeIssue: presentation.hasRuntimeIssue,
            isBetaExternal: record.sourceKind?.hasPrefix("beta-market:") == true
        )
        row.onToggle = { [weak self] newValue in
            Task { @MainActor [weak self] in await self?.toggleExtension(id: record.id, enabled: newValue) }
        }
        row.onRestoreGlobal = { [weak self] in
            Task { @MainActor [weak self] in await self?.toggleExtension(id: record.id, enabled: true) }
        }
        row.onReload = { [weak self] in
            Task { @MainActor [weak self] in await self?.reloadExtension(id: record.id) }
        }
        row.onOpenOptions = { [weak self] in self?.openOptions(id: record.id) }
        row.onUninstall = { [weak self] in self?.requestUninstall(record) }
        row.onToggleDiagnostics = { [weak self] in self?.toggleDiagnosticsExpanded(for: record.id) }
        row.onCopyDiagnostics = { [weak self] in self?.copyDiagnostics(for: record, messages: presentation.diagnosticMessages) }
        return row
    }

    /// 原地切换单行诊断详情区可见性，不触发整表重建或磁盘重读。
    func toggleDiagnosticsExpanded(for recordID: UUID) {
        let expanded: Bool
        if expandedDiagnosticsIDs.contains(recordID) {
            expandedDiagnosticsIDs.remove(recordID)
            expanded = false
        } else {
            expandedDiagnosticsIDs.insert(recordID)
            expanded = true
        }
        if let row = rows.first(where: { $0.record.id == recordID }) {
            row.setDiagnosticsExpanded(expanded)
            listDocumentView.layoutSubtreeIfNeeded()
        }
    }

    func copyDiagnostics(for record: SafarierExtensionRecord, messages: [String]) {
        guard !messages.isEmpty else { return }
        let header = "\(record.name) (\(ExtensionVersion.displayString(record.version)))"
        let text = ([header] + messages.map { "- \($0)" }).joined(separator: "\n")
        diagnosticsPasteboard.clearContents()
        diagnosticsPasteboard.setString(text, forType: .string)
        showFeedback(L10n.text("已复制扩展「%@」的诊断信息", record.name), isError: false)
    }

    /// 统一承接单行异步操作（重载 / 启停 / 卸载）的防重入、忙碌态切换、外部通知抑制与单次收口刷新。
    private func performRowOperation(
        for id: UUID,
        clearExpandedDiagnostics: Bool = false,
        operation: () async -> Void
    ) async {
        guard !busyRecordIDs.contains(id) else { return }
        busyRecordIDs.insert(id)
        rows.first(where: { $0.record.id == id })?.setBusy(true)
        hideFeedback()
        suppressExternalReloadsCount += 1
        defer {
            suppressExternalReloadsCount -= 1
            busyRecordIDs.remove(id)
            if clearExpandedDiagnostics {
                expandedDiagnosticsIDs.remove(id)
            }
            reload()
            session.refreshAllExtensionToolbars(includeSheets: false)
        }
        await operation()
    }

    /// 在单次异步操作期间临时桥接面板注入的 `confirmConsentHandler`（如有）到 `session`。
    private func withScopedConsentHandler<T>(_ operation: () async throws -> T) async rethrows -> T {
        guard let confirmConsentHandler else {
            return try await operation()
        }
        let previous = session.extensionConsentHandler
        session.extensionConsentHandler = confirmConsentHandler
        defer { session.extensionConsentHandler = previous }
        return try await operation()
    }

    /// 显式重载单条扩展；若该扩展处于升级后权限扩张待确认态，先弹出非阻塞确认面板，确认后立即热加载生效。
    func reloadExtension(id: UUID) async {
        await performRowOperation(for: id) {
            do {
                if let cached = cachedRecords.first(where: { $0.id == id }),
                   let evaluation = try? session.workspace.evaluateExtensionConsent(for: cached, profile: session.profile),
                   evaluation.status == .needsConfirmation(reason: .permissionsExpanded) {
                    let approved = try await withScopedConsentHandler {
                        try await session.reconfirmExtensionPermissions(id: id, relativeTo: panel)
                    }
                    if approved {
                        showFeedback(L10n.text("已重新确认扩展「%@」权限并生效。", cached.name), isError: false)
                    } else {
                        showFeedback(L10n.text("已取消权限确认，扩展「%@」暂不加载。", cached.name), isError: false)
                    }
                    return
                }
                let record = try await session.reloadExtension(id: id)
                if let record,
                   let runtime = session.extensionRuntime,
                   case .failed(let reason) = runtime.states[id] {
                    showFeedback(L10n.text("重新加载扩展失败：%@（%@）", record.name, reason), isError: true)
                }
            } catch {
                showFeedback(L10n.text("重新加载扩展失败：%@", DisplayText.describe(error)), isError: true)
            }
        }
    }

    /// 针对权限扩张的扩展显式发起一次重新确认并立即热加载。
    @discardableResult
    func reconfirmExtensionPermissions(id: UUID) async -> Bool {
        var confirmed = false
        await performRowOperation(for: id) {
            do {
                confirmed = try await withScopedConsentHandler {
                    try await session.reconfirmExtensionPermissions(id: id, relativeTo: panel)
                }
                let name = cachedRecords.first(where: { $0.id == id })?.name ?? id.uuidString
                if confirmed {
                    showFeedback(L10n.text("已重新确认扩展「%@」权限并生效。", name), isError: false)
                } else {
                    showFeedback(L10n.text("已取消权限确认，扩展「%@」暂不加载。", name), isError: false)
                }
            } catch {
                showFeedback(L10n.text("重新确认扩展权限失败：%@", DisplayText.describe(error)), isError: true)
            }
        }
        return confirmed
    }

    /// 实时热启用或热停用单条扩展（内置防重入保护，启用时接入 2A 权限确认，取消则保持原状并复位开关）。
    func toggleExtension(id: UUID, enabled: Bool) async {
        await performRowOperation(for: id) {
            do {
                if enabled {
                    let record = try await withScopedConsentHandler {
                        try await session.enableAndLoadExtension(id: id, relativeTo: panel)
                    }
                    guard let record else {
                        let name = cachedRecords.first(where: { $0.id == id })?.name ?? id.uuidString
                        showFeedback(L10n.text("已取消启用扩展「%@」", name), isError: false)
                        return
                    }
                    if let runtime = session.extensionRuntime,
                       case .failed(let reason) = runtime.states[id] {
                        showFeedback(L10n.text("扩展已安装但加载失败：%@（%@）", record.name, reason), isError: true)
                    }
                } else {
                    try session.disableAndUnloadExtension(id: id)
                }
            } catch {
                if enabled {
                    showFeedback(L10n.text("扩展加载失败：%@", DisplayText.describe(error)), isError: true)
                } else {
                    let name = cachedRecords.first(where: { $0.id == id })?.name ?? id.uuidString
                    showFeedback(L10n.text("停用扩展「%@」失败", name) + "\n" + DisplayText.describe(error), isError: true)
                }
            }
        }
    }

    func openOptions(id: UUID) {
        guard session.openExtensionOptionsPage(for: id, preferredHost: hostController) != nil else { return }
        dismiss()
    }

    private func requestUninstall(_ record: SafarierExtensionRecord) {
        guard !busyRecordIDs.contains(record.id) else { return }
        if let confirmUninstallHandler {
            if confirmUninstallHandler(record) {
                Task { @MainActor [weak self] in await self?.uninstallExtension(id: record.id) }
            }
            return
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.text("卸载扩展「%@」？", record.name)
        alert.informativeText = L10n.text("卸载会从本地删除此扩展，并同时从所有环境中移除。如果只想在当前环境停用，关闭开关即可。")
        alert.addButton(withTitle: L10n.text("卸载扩展"))
        alert.addButton(withTitle: L10n.text("取消")).keyEquivalent = "\u{1b}"
        TestWindowPresentation.silenceAlertSheetIfTesting(alert)
        alert.beginSheetModal(for: panel) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            Task { @MainActor [weak self] in await self?.uninstallExtension(id: record.id) }
        }
    }

    /// 经由会话统一门面热卸载扩展：写盘移除成功后同步清理会话快照、卸载运行时并清理扩展数据。
    func uninstallExtension(id: UUID) async {
        await performRowOperation(for: id, clearExpandedDiagnostics: true) {
            do {
                try await session.uninstallExtension(id: id)
            } catch {
                showFeedback(L10n.text("卸载扩展失败：%@", DisplayText.describe(error)), isError: true)
            }
        }
    }

    // MARK: - 动作

    @objc private func loadExtensionClicked(_ sender: Any?) {
        guard !isImporting else { return }
        let openPanel = ExtensionImportPanel.makePanel(title: L10n.text("加载扩展"))
        isImporting = true
        openPanel.beginSheetModal(for: panel) { [weak self] response in
            guard let self else { return }
            guard response == .OK, let url = openPanel.url else {
                self.isImporting = false
                return
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.suppressExternalReloadsCount += 1
                defer {
                    self.suppressExternalReloadsCount -= 1
                    self.isImporting = false
                    self.reload()
                    self.session.refreshAllExtensionToolbars(includeSheets: false)
                }
                let outcome = await self.withScopedConsentHandler {
                    await self.session.importAndLoadExtension(from: url, relativeTo: self.panel)
                }
                self.showFeedback(outcome.message, isError: !outcome.succeeded)
            }
        }
    }

    @objc private func closeClicked(_ sender: Any?) { dismiss() }

    // MARK: - 状态展示辅助

    private struct RowPresentation {
        let icon: NSImage?
        let color: NSColor
        let textColor: NSColor
        let text: String
        let toolTip: String?
        let canOpenOptions: Bool
        let warningBadgeTitle: String?
        let diagnosticMessages: [String]
        let hasRuntimeIssue: Bool
    }

    private static func iconCacheKey(for record: SafarierExtensionRecord) -> String {
        "\(record.id.uuidString)|\(record.revision ?? "")"
    }

    private func cachedDiskIcon(for record: SafarierExtensionRecord) -> NSImage? {
        let key = Self.iconCacheKey(for: record)
        if let cached = cachedDiskIcons[key] { return cached }
        guard let loaded = BrowserWindowController.loadDiskExtensionIcon(for: record, in: session.workspace) else { return nil }
        cachedDiskIcons[key] = loaded
        return loaded
    }

    private func resolvePresentation(
        for record: SafarierExtensionRecord,
        scopeState: ExtensionProfileScopeState
    ) -> RowPresentation {
        var icon: NSImage?
        var canOpenOptions = false
        var runtimeErrors: [String] = []
        if #available(macOS 15.4, *),
           let runtime = session.extensionRuntime as? WebExtensionRuntime {
            if let context = runtime.context(for: record.id) {
                icon = context.action(for: nil)?.icon(for: CGSize(width: 22, height: 22))
                canOpenOptions = context.optionsPageURL != nil && runtime.states[record.id] == .loaded
            }
            runtimeErrors = runtime.runtimeErrors(for: record.id)
        } else if let runtime = session.extensionRuntime {
            runtimeErrors = runtime.runtimeErrors(for: record.id)
        }

        // 未启用、未加载或加载失败时优先命中内存磁盘图标缓存，避免反复读盘与全灰拼图。
        if icon == nil {
            icon = cachedDiskIcon(for: record)
        }

        var diagnostics: [String] = []
        var seen = Set<String>()
        func appendUnique(_ message: String) {
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { return }
            diagnostics.append(trimmed)
        }

        let consentEvaluation = try? session.workspace.evaluateExtensionConsent(for: record, profile: session.profile)
        let hasPermissionExpansion = (scopeState == .profileEnabled || scopeState == .globalInherited)
            && consentEvaluation?.status == .needsConfirmation(reason: .permissionsExpanded)

        if hasPermissionExpansion, let consentEvaluation {
            appendUnique(L10n.text("扩展权限已变更，重新确认后生效"))
            for line in ExtensionConsentDialog.detailLines(for: consentEvaluation.addedSummary, ephemeral: session.isPrivate) {
                appendUnique(L10n.text("新增权限：%@", line))
            }
        }

        let isRuntimeFailed: Bool
        if let runtime = session.extensionRuntime, case .failed(let reason) = runtime.states[record.id] {
            appendUnique(L10n.text("加载失败：%@", reason))
            isRuntimeFailed = true
        } else {
            isRuntimeFailed = false
        }
        for error in runtimeErrors { appendUnique(error) }
        if let compatibility = record.compatibility {
            for warning in compatibility.warnings { appendUnique(warning) }
            if !compatibility.unsupportedFeatures.isEmpty {
                let warningSet = Set(compatibility.warnings)
                let compactWarnings = compatibility.warnings.map {
                    $0.lowercased().replacingOccurrences(of: "_", with: "")
                }
                let coveredByDescriptorTokens: Set<String> = Set(
                    WebExtensionUnsupportedAPI.descriptors
                        .filter { warningSet.contains($0.warning) || warningSet.contains($0.warningKey) }
                        .map { $0.name.lowercased().replacingOccurrences(of: "_", with: "") }
                )
                let uncoveredFeatures = compatibility.unsupportedFeatures.filter { feature in
                    let trimmed = feature.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return false }
                    let compact = trimmed.lowercased().replacingOccurrences(of: "_", with: "")
                    if compactWarnings.contains(where: { $0.contains(compact) }) {
                        return false
                    }
                    if coveredByDescriptorTokens.contains(where: { compact == $0 || compact.hasPrefix($0) || $0.hasPrefix(compact) }) {
                        return false
                    }
                    return true
                }
                if !uncoveredFeatures.isEmpty {
                    appendUnique(L10n.text("不支持的接口：%@", uncoveredFeatures.joined(separator: ", ")))
                }
            }
        }

        let hasRuntimeIssue = isRuntimeFailed || !runtimeErrors.isEmpty
        let warningBadgeTitle: String?
        if hasPermissionExpansion {
            warningBadgeTitle = L10n.text("权限已变更")
        } else if !diagnostics.isEmpty {
            if record.compatibility?.level == .unsupported {
                warningBadgeTitle = L10n.text("不兼容（%lld）", diagnostics.count)
            } else if hasRuntimeIssue {
                warningBadgeTitle = L10n.text("告警（%lld）", diagnostics.count)
            } else {
                warningBadgeTitle = L10n.text("部分受限（%lld）", diagnostics.count)
            }
        } else {
            warningBadgeTitle = nil
        }

        switch scopeState {
        case .disabled:
            return RowPresentation(icon: icon, color: .tertiaryLabelColor, textColor: .secondaryLabelColor, text: L10n.text("未启用"), toolTip: nil, canOpenOptions: false, warningBadgeTitle: warningBadgeTitle, diagnosticMessages: diagnostics, hasRuntimeIssue: hasRuntimeIssue)
        case .globalDisabledForProfile:
            return RowPresentation(icon: icon, color: .systemOrange, textColor: .systemOrange, text: L10n.text("已在本环境单独禁用全局"), toolTip: nil, canOpenOptions: false, warningBadgeTitle: warningBadgeTitle, diagnosticMessages: diagnostics, hasRuntimeIssue: hasRuntimeIssue)
        case .profileEnabled, .globalInherited:
            if hasPermissionExpansion {
                return RowPresentation(
                    icon: icon,
                    color: .systemOrange,
                    textColor: .systemOrange,
                    text: L10n.text("扩展权限已变更，重新确认后生效"),
                    toolTip: L10n.text("点击「重新加载」可查看新增权限并重新确认生效。"),
                    canOpenOptions: false,
                    warningBadgeTitle: warningBadgeTitle,
                    diagnosticMessages: diagnostics,
                    hasRuntimeIssue: hasRuntimeIssue
                )
            }
            let runtimePresentation = resolveRuntimePresentation(for: record, canOpenOptions: canOpenOptions)
            let text = scopeState == .globalInherited ? L10n.text("全局默认 · %@", runtimePresentation.text) : runtimePresentation.text
            return RowPresentation(icon: icon, color: runtimePresentation.color, textColor: runtimePresentation.textColor, text: text, toolTip: runtimePresentation.toolTip, canOpenOptions: runtimePresentation.canOpenOptions, warningBadgeTitle: warningBadgeTitle, diagnosticMessages: diagnostics, hasRuntimeIssue: hasRuntimeIssue)
        }
    }

    private func resolveRuntimePresentation(
        for record: SafarierExtensionRecord,
        canOpenOptions: Bool
    ) -> (color: NSColor, textColor: NSColor, text: String, toolTip: String?, canOpenOptions: Bool) {
        guard let runtime = session.extensionRuntime else {
            return (.systemYellow, .secondaryLabelColor, L10n.text("已启用（系统不支持扩展运行时）"), nil, false)
        }
        switch runtime.states[record.id] {
        case .loaded?: return (.systemGreen, .secondaryLabelColor, L10n.text("已加载"), nil, canOpenOptions)
        case .pending?: return (.systemOrange, .secondaryLabelColor, L10n.text("加载中…"), nil, false)
        case .failed(let reason)?: return (.systemRed, .systemRed, L10n.text("加载失败：%@", reason), reason, false)
        case nil: return (.tertiaryLabelColor, .secondaryLabelColor, L10n.text("未加载"), nil, false)
        }
    }

    private func showFeedback(_ text: String, isError: Bool) {
        feedbackLabel.stringValue = text
        feedbackLabel.textColor = isError ? .systemRed : .secondaryLabelColor
        feedbackLabel.isHidden = text.isEmpty
    }

    private func hideFeedback() {
        feedbackLabel.stringValue = ""
        feedbackLabel.isHidden = true
    }

    // MARK: - 布局

    private func buildLayout() {
        let headerStack = NSStackView(views: [titleLabel, subtitleLabel])
        headerStack.orientation = .vertical
        headerStack.alignment = .leading
        headerStack.spacing = 3

        listStack.orientation = .vertical
        listStack.alignment = .leading
        listStack.spacing = 8
        listStack.edgeInsets = NSEdgeInsets(top: 2, left: 2, bottom: 2, right: 2)
        listStack.translatesAutoresizingMaskIntoConstraints = false

        listDocumentView.translatesAutoresizingMaskIntoConstraints = false
        listDocumentView.addSubview(listStack)
        NSLayoutConstraint.activate([
            listStack.leadingAnchor.constraint(equalTo: listDocumentView.leadingAnchor),
            listStack.trailingAnchor.constraint(equalTo: listDocumentView.trailingAnchor),
            listStack.topAnchor.constraint(equalTo: listDocumentView.topAnchor),
            listStack.bottomAnchor.constraint(lessThanOrEqualTo: listDocumentView.bottomAnchor),
        ])

        scrollView.documentView = listDocumentView
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        let emptyIcon = NSImageView()
        let symbol = NSImage(systemSymbolName: "puzzlepiece.extension", accessibilityDescription: L10n.text("扩展"))
        symbol?.size = NSSize(width: 30, height: 30)
        emptyIcon.image = symbol
        emptyIcon.contentTintColor = .tertiaryLabelColor

        emptyTitleLabel.stringValue = L10n.text("当前没有已安装扩展。")
        emptyTitleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        emptyTitleLabel.textColor = .labelColor

        emptyDescLabel.stringValue = L10n.text("支持导入 Safari 原生扩展目录、.app、.appex 或 .zip 扩展包，加载后立即在当前环境生效。")
        emptyDescLabel.font = .systemFont(ofSize: 11)
        emptyDescLabel.textColor = .secondaryLabelColor
        emptyDescLabel.alignment = .center

        let emptyStack = NSStackView(views: [emptyIcon, emptyTitleLabel, emptyDescLabel, emptyLoadButton])
        emptyStack.orientation = .vertical
        emptyStack.alignment = .centerX
        emptyStack.spacing = 8
        emptyStack.translatesAutoresizingMaskIntoConstraints = false

        emptyContainer.wantsLayer = true
        emptyContainer.layer?.cornerRadius = 10
        emptyContainer.layer?.borderWidth = 0.5
        emptyContainer.layer?.borderColor = NSColor.separatorColor.cgColor
        emptyContainer.layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.45).cgColor
        emptyContainer.translatesAutoresizingMaskIntoConstraints = false
        emptyContainer.addSubview(emptyStack)
        NSLayoutConstraint.activate([
            emptyStack.centerXAnchor.constraint(equalTo: emptyContainer.centerXAnchor),
            emptyStack.centerYAnchor.constraint(equalTo: emptyContainer.centerYAnchor),
            emptyStack.widthAnchor.constraint(lessThanOrEqualTo: emptyContainer.widthAnchor, constant: -48),
        ])

        let bodyBox = NSView()
        bodyBox.translatesAutoresizingMaskIntoConstraints = false
        bodyBox.addSubview(scrollView)
        bodyBox.addSubview(emptyContainer)
        NSLayoutConstraint.activate([
            bodyBox.heightAnchor.constraint(equalToConstant: Self.listHeight),
            scrollView.leadingAnchor.constraint(equalTo: bodyBox.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: bodyBox.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: bodyBox.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bodyBox.bottomAnchor),
            listDocumentView.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
            emptyContainer.leadingAnchor.constraint(equalTo: bodyBox.leadingAnchor),
            emptyContainer.trailingAnchor.constraint(equalTo: bodyBox.trailingAnchor),
            emptyContainer.topAnchor.constraint(equalTo: bodyBox.topAnchor),
            emptyContainer.bottomAnchor.constraint(equalTo: bodyBox.bottomAnchor),
        ])

        let footerSpacer = NSView()
        footerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let footerRow = NSStackView(views: [footerLoadButton, footerSpacer, closeButton])
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY
        footerRow.spacing = 8

        let rootStack = NSStackView(views: [headerStack, searchField, bodyBox, feedbackLabel, footerRow])
        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 10
        rootStack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 16, right: 20)
        rootStack.translatesAutoresizingMaskIntoConstraints = false

        let contentView = NSView(frame: NSRect(x: 0, y: 0, width: Self.sheetWidth, height: 480))
        contentView.addSubview(rootStack)
        NSLayoutConstraint.activate([
            rootStack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            rootStack.topAnchor.constraint(equalTo: contentView.topAnchor),
            rootStack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            contentView.widthAnchor.constraint(equalToConstant: Self.sheetWidth),
            headerStack.widthAnchor.constraint(equalTo: rootStack.widthAnchor, constant: -40),
            searchField.widthAnchor.constraint(equalTo: rootStack.widthAnchor, constant: -40),
            bodyBox.widthAnchor.constraint(equalTo: rootStack.widthAnchor, constant: -40),
            feedbackLabel.widthAnchor.constraint(equalTo: rootStack.widthAnchor, constant: -40),
            footerRow.widthAnchor.constraint(equalTo: rootStack.widthAnchor, constant: -40),
        ])
        panel.contentView = contentView
        contentView.layoutSubtreeIfNeeded()
        panel.setContentSize(NSSize(width: Self.sheetWidth, height: max(440, contentView.fittingSize.height)))
    }
}
