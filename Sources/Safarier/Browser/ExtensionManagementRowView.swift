import AppKit
import SafarierCore

/// 自顶向下排布列表项的共享翻转文档容器，供扩展管理面板与拼图收纳 Popover 共同复用。
@MainActor
final class FlippedStackContainerView: NSView {
    override var isFlipped: Bool { true }
}

/// 扩展管理面板中的分组标题视图（区分「全局扩展」与「本环境单独扩展」）。
@MainActor
final class ExtensionSectionHeaderView: NSView {
    let titleLabel: NSTextField

    init(title: String) {
        titleLabel = NSTextField(labelWithString: title)
        super.init(frame: .zero)
        titleLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            titleLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

/// 扩展管理面板中的单行视图：展示真实图标、名称、版本、Manifest 版本、作用域/实时运行状态、可原地展开告警诊断详情与热操作控件。
@MainActor
final class ExtensionManagementRowView: NSView {
    let record: SafarierExtensionRecord
    let scopeState: ExtensionProfileScopeState
    private let statusColor: NSColor
    private let canOpenOptions: Bool
    private let canReload: Bool
    private let hasRuntimeIssue: Bool
    private let isBetaExternal: Bool
    let diagnosticMessages: [String]
    let iconView = NSImageView()
    let nameLabel = NSTextField(labelWithString: "")
    let metaLabel = NSTextField(labelWithString: "")
    let betaExternalBadgeContainer = NSView()
    let betaExternalBadgeLabel = NSTextField(labelWithString: "")
    let statusDot = NSView()
    let statusLabel = NSTextField(labelWithString: "")
    let warningBadgeButton: NSButton
    let restoreGlobalButton: NSButton
    let reloadButton: NSButton
    let optionsButton: NSButton
    let enableSwitch = NSSwitch()
    let uninstallButton: NSButton
    let diagnosticsContainer = NSView()
    let diagnosticsTextLabel = NSTextField(wrappingLabelWithString: "")
    let copyDiagnosticsButton: NSButton
    let retryButton: NSButton

    var onToggle: ((Bool) -> Void)?
    var onRestoreGlobal: (() -> Void)?
    var onReload: (() -> Void)?
    var onOpenOptions: (() -> Void)?
    var onUninstall: (() -> Void)?
    var onToggleDiagnostics: (() -> Void)?
    var onCopyDiagnostics: (() -> Void)?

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
        isBusy: Bool,
        isGlobalIgnored: Bool = false,
        warningBadgeTitle: String? = nil,
        diagnosticMessages: [String] = [],
        isDiagnosticsExpanded: Bool = false,
        hasRuntimeIssue: Bool = true,
        isBetaExternal: Bool = false
    ) {
        self.record = record
        self.scopeState = scopeState
        self.statusColor = statusColor
        self.canOpenOptions = canOpenOptions
        self.canReload = isEnabled
        self.hasRuntimeIssue = hasRuntimeIssue
        self.isBetaExternal = isBetaExternal
        self.diagnosticMessages = diagnosticMessages
        warningBadgeButton = NSButton(title: warningBadgeTitle ?? "", target: nil, action: nil)
        restoreGlobalButton = NSButton(title: L10n.text("恢复全局"), target: nil, action: nil)
        reloadButton = NSButton(title: L10n.text("重新加载"), target: nil, action: nil)
        optionsButton = NSButton(title: L10n.text("选项"), target: nil, action: nil)
        uninstallButton = NSButton(title: L10n.text("卸载"), target: nil, action: nil)
        // 仅在加载失败或存在运行时报错时显示“复制错误信息”和“重试”，静态部分受限说明不误导用户以为运行报错。
        let copyTitle = hasRuntimeIssue ? L10n.text("复制错误信息") : L10n.text("复制兼容说明")
        copyDiagnosticsButton = NSButton(title: copyTitle, target: nil, action: nil)
        retryButton = NSButton(title: L10n.text("重试"), target: nil, action: nil)
        super.init(frame: .zero)

        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 0.5

        let resolvedIcon = icon ?? ExtensionMonogramIcon.make(for: record.name, size: NSSize(width: 22, height: 22))
        resolvedIcon.size = NSSize(width: 22, height: 22)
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

        warningBadgeButton.bezelStyle = .inline
        warningBadgeButton.controlSize = .mini
        warningBadgeButton.font = .systemFont(ofSize: 10.5, weight: .medium)
        warningBadgeButton.contentTintColor = .systemOrange
        warningBadgeButton.isHidden = warningBadgeTitle == nil || diagnosticMessages.isEmpty
        warningBadgeButton.target = self
        warningBadgeButton.action = #selector(warningBadgeClicked(_:))

        let statusRow = NSStackView(views: [statusDot, statusLabel, warningBadgeButton])
        statusRow.orientation = .horizontal
        statusRow.alignment = .centerY
        statusRow.spacing = 5

        betaExternalBadgeLabel.stringValue = L10n.text("外接兼容")
        betaExternalBadgeLabel.font = .systemFont(ofSize: 9.5, weight: .semibold)
        betaExternalBadgeLabel.textColor = .controlAccentColor
        betaExternalBadgeLabel.translatesAutoresizingMaskIntoConstraints = false

        betaExternalBadgeContainer.wantsLayer = true
        betaExternalBadgeContainer.layer?.cornerRadius = 6
        betaExternalBadgeContainer.isHidden = !isBetaExternal
        betaExternalBadgeContainer.translatesAutoresizingMaskIntoConstraints = false
        betaExternalBadgeContainer.addSubview(betaExternalBadgeLabel)
        NSLayoutConstraint.activate([
            betaExternalBadgeLabel.leadingAnchor.constraint(equalTo: betaExternalBadgeContainer.leadingAnchor, constant: 5),
            betaExternalBadgeLabel.trailingAnchor.constraint(equalTo: betaExternalBadgeContainer.trailingAnchor, constant: -5),
            betaExternalBadgeLabel.topAnchor.constraint(equalTo: betaExternalBadgeContainer.topAnchor, constant: 1.5),
            betaExternalBadgeLabel.bottomAnchor.constraint(equalTo: betaExternalBadgeContainer.bottomAnchor, constant: -1.5),
        ])

        let titleRow = NSStackView(views: [nameLabel, metaLabel, betaExternalBadgeContainer])
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 6

        let infoStack = NSStackView(views: [titleRow, statusRow])
        infoStack.orientation = .vertical
        infoStack.alignment = .leading
        infoStack.spacing = 3
        infoStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        restoreGlobalButton.bezelStyle = .rounded
        restoreGlobalButton.controlSize = .small
        restoreGlobalButton.font = .systemFont(ofSize: 11)
        restoreGlobalButton.isHidden = isGlobalIgnored || scopeState != .globalDisabledForProfile
        restoreGlobalButton.isEnabled = !isBusy && !isGlobalIgnored
        restoreGlobalButton.target = self
        restoreGlobalButton.action = #selector(restoreGlobalClicked(_:))

        reloadButton.bezelStyle = .rounded
        reloadButton.controlSize = .small
        reloadButton.font = .systemFont(ofSize: 11)
        reloadButton.isHidden = !canReload
        reloadButton.isEnabled = canReload && !isBusy
        reloadButton.target = self
        reloadButton.action = #selector(reloadClicked(_:))

        optionsButton.bezelStyle = .rounded
        optionsButton.controlSize = .small
        optionsButton.font = .systemFont(ofSize: 11)
        // 无选项页时直接隐藏占位按钮，保持行内控件紧凑清爽。
        optionsButton.isHidden = !canOpenOptions
        optionsButton.isEnabled = canOpenOptions && !isBusy
        optionsButton.target = self
        optionsButton.action = #selector(optionsClicked(_:))

        enableSwitch.controlSize = .small
        enableSwitch.state = isEnabled ? .on : .off
        enableSwitch.isEnabled = !isBusy && !isGlobalIgnored
        enableSwitch.target = self
        enableSwitch.action = #selector(switchChanged(_:))
        if isGlobalIgnored {
            enableSwitch.toolTip = L10n.text("当前环境已开启「忽略全局启用的扩展」，全局扩展不生效。")
        } else {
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

        let controlsStack = NSStackView(views: [restoreGlobalButton, reloadButton, optionsButton, enableSwitch, uninstallButton])
        controlsStack.orientation = .horizontal
        controlsStack.alignment = .centerY
        controlsStack.spacing = 6

        let mainRow = NSStackView(views: [iconView, infoStack, spacer, controlsStack])
        mainRow.orientation = .horizontal
        mainRow.alignment = .centerY
        mainRow.spacing = 10

        // 可原地展开/折叠的兼容性告警与运行时错误详情区
        diagnosticsContainer.wantsLayer = true
        diagnosticsContainer.layer?.cornerRadius = 6
        diagnosticsContainer.layer?.borderWidth = 0.5
        diagnosticsContainer.isHidden = !isDiagnosticsExpanded || diagnosticMessages.isEmpty

        diagnosticsTextLabel.stringValue = diagnosticMessages.map { "• \($0)" }.joined(separator: "\n")
        diagnosticsTextLabel.font = .systemFont(ofSize: 11)
        diagnosticsTextLabel.textColor = .labelColor
        diagnosticsTextLabel.isSelectable = true

        copyDiagnosticsButton.bezelStyle = .rounded
        copyDiagnosticsButton.controlSize = .small
        copyDiagnosticsButton.font = .systemFont(ofSize: 10.5)
        copyDiagnosticsButton.target = self
        copyDiagnosticsButton.action = #selector(copyDiagnosticsClicked(_:))

        retryButton.bezelStyle = .rounded
        retryButton.controlSize = .small
        retryButton.font = .systemFont(ofSize: 10.5)
        retryButton.isHidden = !canReload || !hasRuntimeIssue
        retryButton.isEnabled = canReload && hasRuntimeIssue && !isBusy
        retryButton.target = self
        retryButton.action = #selector(reloadClicked(_:))

        let diagActionSpacer = NSView()
        diagActionSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let diagActions = NSStackView(views: [copyDiagnosticsButton, retryButton, diagActionSpacer])
        diagActions.orientation = .horizontal
        diagActions.alignment = .centerY
        diagActions.spacing = 6

        let diagStack = NSStackView(views: [diagnosticsTextLabel, diagActions])
        diagStack.orientation = .vertical
        diagStack.alignment = .leading
        diagStack.spacing = 6
        diagStack.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
        diagStack.translatesAutoresizingMaskIntoConstraints = false
        diagnosticsContainer.addSubview(diagStack)
        NSLayoutConstraint.activate([
            diagStack.leadingAnchor.constraint(equalTo: diagnosticsContainer.leadingAnchor),
            diagStack.trailingAnchor.constraint(equalTo: diagnosticsContainer.trailingAnchor),
            diagStack.topAnchor.constraint(equalTo: diagnosticsContainer.topAnchor),
            diagStack.bottomAnchor.constraint(equalTo: diagnosticsContainer.bottomAnchor),
        ])

        let outerStack = NSStackView(views: [mainRow, diagnosticsContainer])
        outerStack.orientation = .vertical
        outerStack.alignment = .leading
        outerStack.spacing = 8
        outerStack.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        outerStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(outerStack)

        NSLayoutConstraint.activate([
            outerStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            outerStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            outerStack.topAnchor.constraint(equalTo: topAnchor),
            outerStack.bottomAnchor.constraint(equalTo: bottomAnchor),
            mainRow.widthAnchor.constraint(equalTo: outerStack.widthAnchor, constant: -24),
            diagnosticsContainer.widthAnchor.constraint(equalTo: outerStack.widthAnchor, constant: -24),
        ])
        applyAppearanceColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearanceColors()
    }

    /// 随系统浅色/深色外观动态解析并刷新所有 `CALayer` 背景色与边框色。
    private func applyAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.65).cgColor
            self.layer?.borderColor = NSColor.separatorColor.cgColor
            self.statusDot.layer?.backgroundColor = self.statusColor.cgColor
            self.betaExternalBadgeContainer.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.14).cgColor
            self.diagnosticsContainer.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.08).cgColor
            self.diagnosticsContainer.layer?.borderColor = NSColor.systemOrange.withAlphaComponent(0.35).cgColor
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// 轻量切换当前行控件的忙碌禁用态，避免操作开始时整表销毁重建。
    func setBusy(_ busy: Bool) {
        restoreGlobalButton.isEnabled = !busy
        reloadButton.isEnabled = canReload && !busy
        retryButton.isEnabled = canReload && hasRuntimeIssue && !busy
        optionsButton.isEnabled = canOpenOptions && !busy
        enableSwitch.isEnabled = !busy
        uninstallButton.isEnabled = !busy
    }

    /// 原地切换诊断详情容器可见性，无需重建整表或重新读盘。
    func setDiagnosticsExpanded(_ expanded: Bool) {
        diagnosticsContainer.isHidden = !expanded || diagnosticMessages.isEmpty
    }

    /// 格式化 Manifest 版本号（复用 Core 单一权威真源）。
    static func formatManifestVersion(_ version: Double) -> String {
        SafarierExtensionRecord.formatManifestVersion(version)
    }

    @objc private func switchChanged(_ sender: NSSwitch) { onToggle?(sender.state == .on) }
    @objc private func restoreGlobalClicked(_ sender: Any?) { onRestoreGlobal?() }
    @objc private func reloadClicked(_ sender: Any?) { onReload?() }
    @objc private func optionsClicked(_ sender: Any?) { onOpenOptions?() }
    @objc private func uninstallClicked(_ sender: Any?) { onUninstall?() }
    @objc private func warningBadgeClicked(_ sender: Any?) { onToggleDiagnostics?() }
    @objc private func copyDiagnosticsClicked(_ sender: Any?) { onCopyDiagnostics?() }
}
