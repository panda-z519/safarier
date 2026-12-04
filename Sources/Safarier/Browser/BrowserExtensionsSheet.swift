import AppKit
import WebKit
import SafarierCore
import SafarierWebKit

/// 扩展管理面板内用于自顶向下排布列表项的翻转容器视图。
@MainActor
private final class FlippedStackContainerView: NSView {
    override var isFlipped: Bool { true }
}

/// 扩展管理面板中的单行视图：展示图标、名称、版本、Manifest 版本、作用域/实时运行状态与热操作控件。
@MainActor
final class ExtensionManagementRowView: NSView {
    let record: SafarierExtensionRecord
    let scopeState: ExtensionProfileScopeState
    private let canOpenOptions: Bool
    let iconView = NSImageView()
    let nameLabel = NSTextField(labelWithString: "")
    let metaLabel = NSTextField(labelWithString: "")
    let statusDot = NSView()
    let statusLabel = NSTextField(labelWithString: "")
    let restoreGlobalButton: NSButton
    let optionsButton: NSButton
    let enableSwitch = NSSwitch()
    let uninstallButton: NSButton

    var onToggle: ((Bool) -> Void)?
    var onRestoreGlobal: (() -> Void)?
    var onOpenOptions: (() -> Void)?
    var onUninstall: (() -> Void)?

    init(
        record: SafarierExtensionRecord,
        scopeState: ExtensionProfileScopeState,
        icon: NSImage?,
        isEnabled: Bool,
        statusColor: NSColor,
        statusTextColor: NSColor,
        statusText: String,
        statusToolTip: String?,
        canOpenOptions: Bool,
        isBusy: Bool
    ) {
        self.record = record
        self.scopeState = scopeState
        self.canOpenOptions = canOpenOptions
        restoreGlobalButton = NSButton(title: L10n.text("恢复全局"), target: nil, action: nil)
        optionsButton = NSButton(title: L10n.text("选项"), target: nil, action: nil)
        uninstallButton = NSButton(title: L10n.text("卸载"), target: nil, action: nil)
        super.init(frame: .zero)

        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.65).cgColor
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.separatorColor.cgColor

        let resolvedIcon = icon ?? NSImage(systemSymbolName: "puzzlepiece.extension", accessibilityDescription: record.name)
        resolvedIcon?.size = NSSize(width: 22, height: 22)
        iconView.image = resolvedIcon
        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 24),
            iconView.heightAnchor.constraint(equalToConstant: 24),
        ])

        nameLabel.stringValue = record.name
        nameLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        nameLabel.textColor = .labelColor
        nameLabel.lineBreakMode = .byTruncatingTail

        let versionText = ExtensionVersion.displayString(record.version)
        let manifestText = "Manifest V\(Self.formatManifestVersion(record.manifestVersion))"
        metaLabel.stringValue = versionText.isEmpty ? manifestText : "\(versionText) · \(manifestText)"
        metaLabel.font = .systemFont(ofSize: 11)
        metaLabel.textColor = .secondaryLabelColor
        metaLabel.lineBreakMode = .byTruncatingTail

        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 3.5
        statusDot.layer?.backgroundColor = statusColor.cgColor
        statusDot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            statusDot.widthAnchor.constraint(equalToConstant: 7),
            statusDot.heightAnchor.constraint(equalToConstant: 7),
        ])

        statusLabel.stringValue = statusText
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = statusTextColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.toolTip = statusToolTip

        let statusRow = NSStackView(views: [statusDot, statusLabel])
        statusRow.orientation = .horizontal
        statusRow.alignment = .centerY
        statusRow.spacing = 5

        let titleRow = NSStackView(views: [nameLabel, metaLabel])
        titleRow.orientation = .horizontal
        titleRow.alignment = .firstBaseline
        titleRow.spacing = 6

        let infoStack = NSStackView(views: [titleRow, statusRow])
        infoStack.orientation = .vertical
        infoStack.alignment = .leading
        infoStack.spacing = 3
        infoStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        restoreGlobalButton.bezelStyle = .rounded
        restoreGlobalButton.controlSize = .small
        restoreGlobalButton.font = .systemFont(ofSize: 11)
        restoreGlobalButton.isHidden = scopeState != .globalDisabledForProfile
        restoreGlobalButton.isEnabled = !isBusy
        restoreGlobalButton.target = self
        restoreGlobalButton.action = #selector(restoreGlobalClicked(_:))

        optionsButton.bezelStyle = .rounded
        optionsButton.controlSize = .small
        optionsButton.font = .systemFont(ofSize: 11)
        optionsButton.isEnabled = canOpenOptions && !isBusy
        optionsButton.target = self
        optionsButton.action = #selector(optionsClicked(_:))

        enableSwitch.controlSize = .small
        enableSwitch.state = isEnabled ? .on : .off
        enableSwitch.isEnabled = !isBusy
        enableSwitch.target = self
        enableSwitch.action = #selector(switchChanged(_:))
        switch scopeState {
        case .globalInherited:
            enableSwitch.toolTip = L10n.text("仅在当前环境停用此全局扩展")
        case .globalDisabledForProfile:
            enableSwitch.toolTip = L10n.text("在当前环境恢复继承全局扩展")
        case .profileEnabled:
            enableSwitch.toolTip = L10n.text("在当前环境停用此扩展")
        case .disabled:
            enableSwitch.toolTip = L10n.text("在当前环境启用此扩展")
        }

        uninstallButton.bezelStyle = .rounded
        uninstallButton.controlSize = .small
        uninstallButton.font = .systemFont(ofSize: 11)
        uninstallButton.contentTintColor = .systemRed
        uninstallButton.isEnabled = !isBusy
        uninstallButton.target = self
        uninstallButton.action = #selector(uninstallClicked(_:))

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let controlsStack = NSStackView(views: [restoreGlobalButton, optionsButton, enableSwitch, uninstallButton])
        controlsStack.orientation = .horizontal
        controlsStack.alignment = .centerY
        controlsStack.spacing = 8

        let rowStack = NSStackView(views: [iconView, infoStack, spacer, controlsStack])
        rowStack.orientation = .horizontal
        rowStack.alignment = .centerY
        rowStack.spacing = 10
        rowStack.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        rowStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rowStack)

        NSLayoutConstraint.activate([
            rowStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            rowStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            rowStack.topAnchor.constraint(equalTo: topAnchor),
            rowStack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// 轻量切换当前行控件的忙碌禁用态，避免操作开始时整表销毁重建。
    func setBusy(_ busy: Bool) {
        restoreGlobalButton.isEnabled = !busy
        optionsButton.isEnabled = canOpenOptions && !busy
        enableSwitch.isEnabled = !busy
        uninstallButton.isEnabled = !busy
    }

    /// 格式化 Manifest 版本号：整数输出整数形态，小数保留精度不粗暴截断。
    static func formatManifestVersion(_ version: Double) -> String {
        guard version.isFinite else { return String(version) }
        return version.rounded(.towardZero) == version ? String(Int(version)) : String(version)
    }

    @objc private func switchChanged(_ sender: NSSwitch) {
        onToggle?(sender.state == .on)
    }

    @objc private func restoreGlobalClicked(_ sender: Any?) {
        onRestoreGlobal?()
    }

    @objc private func optionsClicked(_ sender: Any?) {
        onOpenOptions?()
    }

    @objc private func uninstallClicked(_ sender: Any?) {
        onUninstall?()
    }
}

/// 浏览器内原生 AppKit 交互式扩展管理面板（支持热开关、实时状态徽标、打开选项页、卸载确认与空态引导）。
@MainActor
final class BrowserExtensionsSheetController: NSObject {
    static let sheetWidth: CGFloat = 580
    static let listHeight: CGFloat = 310

    unowned let session: BrowserSession
    weak var hostController: BrowserWindowController?

    let panel: NSPanel
    let titleLabel: NSTextField
    let subtitleLabel: NSTextField
    let feedbackLabel: NSTextField
    let scrollView = NSScrollView()
    private let listDocumentView = FlippedStackContainerView()
    let listStack = NSStackView()
    let emptyContainer = NSView()
    let emptyLoadButton: NSButton
    let footerLoadButton: NSButton
    let closeButton: NSButton

    private(set) var rows: [ExtensionManagementRowView] = []
    private(set) var reloadCount = 0
    private var busyRecordIDs: Set<UUID> = []
    private var suppressExternalReloadsCount = 0
    private var isImporting = false
    private weak var hostWindow: NSWindow?

    /// 关闭面板后的清理回调。
    var onFinished: (() -> Void)?
    /// 可注入的卸载确认钩子（单测使用，避免阻塞在模态确认框）。
    var confirmUninstallHandler: ((SafarierExtensionRecord) -> Bool)?

    var isShowingEmptyState: Bool { !emptyContainer.isHidden }

    init(session: BrowserSession, hostController: BrowserWindowController) {
        self.session = session
        self.hostController = hostController

        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.sheetWidth, height: 430),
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

    /// 刷新扩展列表与每条扩展的实时加载状态。
    func reload() {
        reloadCount += 1
        let records: [SafarierExtensionRecord]
        do {
            records = try session.workspace.extensionRecords()
        } catch {
            showFeedback(L10n.text("无法读取扩展列表：%@", DisplayText.describe(error)), isError: true)
            records = []
        }

        for view in listStack.arrangedSubviews {
            listStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        rows.removeAll()

        if records.isEmpty {
            emptyContainer.isHidden = false
            scrollView.isHidden = true
            return
        }

        emptyContainer.isHidden = true
        scrollView.isHidden = false

        let profileID = session.profile.id
        for record in records {
            let scopeState = record.scopeState(for: profileID)
            let enabled = record.isEnabled(for: profileID)
            let (icon, statusColor, statusTextColor, statusText, statusTip, canOpenOptions) = resolvePresentation(
                for: record,
                scopeState: scopeState
            )
            let isBusy = busyRecordIDs.contains(record.id)
            let row = ExtensionManagementRowView(
                record: record,
                scopeState: scopeState,
                icon: icon,
                isEnabled: enabled,
                statusColor: statusColor,
                statusTextColor: statusTextColor,
                statusText: statusText,
                statusToolTip: statusTip,
                canOpenOptions: canOpenOptions,
                isBusy: isBusy
            )
            row.onToggle = { [weak self] newValue in
                Task { @MainActor [weak self] in
                    await self?.toggleExtension(id: record.id, enabled: newValue)
                }
            }
            row.onRestoreGlobal = { [weak self] in
                Task { @MainActor [weak self] in
                    await self?.toggleExtension(id: record.id, enabled: true)
                }
            }
            row.onOpenOptions = { [weak self] in
                self?.openOptions(id: record.id)
            }
            row.onUninstall = { [weak self] in
                self?.requestUninstall(record)
            }
            row.translatesAutoresizingMaskIntoConstraints = false
            listStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: listStack.widthAnchor).isActive = true
            rows.append(row)
        }
        listDocumentView.layoutSubtreeIfNeeded()
    }

    /// 实时热启用或热停用单条扩展（内置防重入保护，操作过程收口为单次整表刷新）。
    func toggleExtension(id: UUID, enabled: Bool) async {
        guard !busyRecordIDs.contains(id) else { return }
        busyRecordIDs.insert(id)
        updateRowBusyState(for: id, isBusy: true)
        hideFeedback()
        suppressExternalReloadsCount += 1
        defer {
            suppressExternalReloadsCount -= 1
            busyRecordIDs.remove(id)
            reload()
            session.refreshAllExtensionToolbars(includeSheets: false)
        }

        do {
            if enabled {
                let record = try await session.enableAndLoadExtension(id: id)
                if let record,
                   let runtime = session.extensionRuntime,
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
                let name = (try? session.workspace.extensionRecords().first(where: { $0.id == id })?.name) ?? id.uuidString
                showFeedback(L10n.text("停用扩展「%@」失败", name) + "\n" + DisplayText.describe(error), isError: true)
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
                Task { @MainActor [weak self] in
                    await self?.uninstallExtension(id: record.id)
                }
            }
            return
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.text("卸载扩展「%@」？", record.name)
        alert.informativeText = L10n.text("卸载会从本地删除此扩展，并同时从所有环境中移除。如果只想在当前环境停用，关闭开关即可。")
        alert.addButton(withTitle: L10n.text("卸载扩展"))
        alert.addButton(withTitle: L10n.text("取消")).keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: panel) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            Task { @MainActor [weak self] in
                await self?.uninstallExtension(id: record.id)
            }
        }
    }

    /// 热卸载扩展并从本地工作区移除：先写盘移除成功再卸载运行时，避免写盘失败撕裂内存状态。
    func uninstallExtension(id: UUID) async {
        guard !busyRecordIDs.contains(id) else { return }
        busyRecordIDs.insert(id)
        updateRowBusyState(for: id, isBusy: true)
        hideFeedback()
        suppressExternalReloadsCount += 1
        defer {
            suppressExternalReloadsCount -= 1
            busyRecordIDs.remove(id)
            reload()
            session.refreshAllExtensionToolbars(includeSheets: false)
        }

        do {
            _ = try session.workspace.removeExtension(id: id)
            session.notifyExtensionsChanged()
            session.extensionRuntime?.unload(id)
        } catch {
            showFeedback(L10n.text("卸载扩展失败：%@", DisplayText.describe(error)), isError: true)
        }
    }

    private func updateRowBusyState(for id: UUID, isBusy: Bool) {
        rows.first(where: { $0.record.id == id })?.setBusy(isBusy)
    }

    // MARK: - 动作

    @objc private func loadExtensionClicked(_ sender: Any?) {
        guard !isImporting, let hostController else { return }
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
                let outcome = await hostController.importAndLoadExtension(from: url)
                self.showFeedback(outcome.message, isError: !outcome.succeeded)
            }
        }
    }

    @objc private func closeClicked(_ sender: Any?) {
        dismiss()
    }

    // MARK: - 状态展示辅助

    private func resolvePresentation(
        for record: SafarierExtensionRecord,
        scopeState: ExtensionProfileScopeState
    ) -> (icon: NSImage?, color: NSColor, textColor: NSColor, text: String, toolTip: String?, canOpenOptions: Bool) {
        var icon: NSImage?
        var canOpenOptions = false
        if #available(macOS 15.4, *),
           let runtime = session.extensionRuntime as? WebExtensionRuntime,
           let context = runtime.context(for: record.id) {
            icon = context.action(for: nil)?.icon(for: CGSize(width: 22, height: 22))
            canOpenOptions = context.optionsPageURL != nil && runtime.states[record.id] == .loaded
        }

        switch scopeState {
        case .disabled:
            return (icon, .tertiaryLabelColor, .secondaryLabelColor, L10n.text("未启用"), nil, false)
        case .globalDisabledForProfile:
            return (icon, .systemOrange, .systemOrange, L10n.text("已在本环境单独禁用全局"), nil, false)
        case .profileEnabled, .globalInherited:
            let runtimePresentation = resolveRuntimePresentation(for: record, canOpenOptions: canOpenOptions)
            let text = scopeState == .globalInherited
                ? L10n.text("全局默认 · %@", runtimePresentation.text)
                : runtimePresentation.text
            return (
                icon,
                runtimePresentation.color,
                runtimePresentation.textColor,
                text,
                runtimePresentation.toolTip,
                runtimePresentation.canOpenOptions
            )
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
        case .loaded?:
            return (.systemGreen, .secondaryLabelColor, L10n.text("已加载"), nil, canOpenOptions)
        case .pending?:
            return (.systemOrange, .secondaryLabelColor, L10n.text("加载中…"), nil, false)
        case .failed(let reason)?:
            return (.systemRed, .systemRed, L10n.text("加载失败：%@", reason), reason, false)
        case nil:
            return (.tertiaryLabelColor, .secondaryLabelColor, L10n.text("未加载"), nil, false)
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

        // 列表滚动区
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

        // 空态视图
        let emptyIcon = NSImageView()
        let symbol = NSImage(systemSymbolName: "puzzlepiece.extension", accessibilityDescription: L10n.text("扩展"))
        symbol?.size = NSSize(width: 30, height: 30)
        emptyIcon.image = symbol
        emptyIcon.contentTintColor = .tertiaryLabelColor

        let emptyTitle = NSTextField(labelWithString: L10n.text("当前没有已安装扩展。"))
        emptyTitle.font = .systemFont(ofSize: 13, weight: .medium)
        emptyTitle.textColor = .labelColor

        let emptyDesc = NSTextField(wrappingLabelWithString: L10n.text("支持导入解包扩展目录、.app、.appex、.zip 或 .crx 扩展包，加载后立即在当前环境生效。"))
        emptyDesc.font = .systemFont(ofSize: 11)
        emptyDesc.textColor = .secondaryLabelColor
        emptyDesc.alignment = .center

        let emptyStack = NSStackView(views: [emptyIcon, emptyTitle, emptyDesc, emptyLoadButton])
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

        let rootStack = NSStackView(views: [headerStack, bodyBox, feedbackLabel, footerRow])
        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 12
        rootStack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 16, right: 20)
        rootStack.translatesAutoresizingMaskIntoConstraints = false

        let contentView = NSView(frame: NSRect(x: 0, y: 0, width: Self.sheetWidth, height: 430))
        contentView.addSubview(rootStack)
        NSLayoutConstraint.activate([
            rootStack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            rootStack.topAnchor.constraint(equalTo: contentView.topAnchor),
            rootStack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            contentView.widthAnchor.constraint(equalToConstant: Self.sheetWidth),
            headerStack.widthAnchor.constraint(equalTo: rootStack.widthAnchor, constant: -40),
            bodyBox.widthAnchor.constraint(equalTo: rootStack.widthAnchor, constant: -40),
            feedbackLabel.widthAnchor.constraint(equalTo: rootStack.widthAnchor, constant: -40),
            footerRow.widthAnchor.constraint(equalTo: rootStack.widthAnchor, constant: -40),
        ])
        panel.contentView = contentView
        contentView.layoutSubtreeIfNeeded()
        panel.setContentSize(NSSize(width: Self.sheetWidth, height: max(400, contentView.fittingSize.height)))
    }
}
