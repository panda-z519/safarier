import AppKit
import SafarierCore

/// 拼图收纳 Popover 中的单条扩展展示数据。
@MainActor
struct ExtensionPuzzleMenuItem {
    let recordID: UUID
    let name: String
    let icon: NSImage?
    let hasAction: Bool
    let isPinned: Bool
    let hasOptionsPage: Bool
    let isActionEnabled: Bool
    let hasWarning: Bool
    let subtitle: String?
    let diagnosticMessages: [String]
    let onActivate: (() -> Void)?
    let onTogglePin: (() -> Void)?
    let onOpenOptions: (() -> Void)?

    init(
        recordID: UUID,
        name: String,
        icon: NSImage?,
        hasAction: Bool,
        isPinned: Bool,
        hasOptionsPage: Bool,
        isActionEnabled: Bool,
        hasWarning: Bool,
        subtitle: String?,
        diagnosticMessages: [String] = [],
        onActivate: (() -> Void)?,
        onTogglePin: (() -> Void)?,
        onOpenOptions: (() -> Void)?
    ) {
        self.recordID = recordID
        self.name = name
        self.icon = icon
        self.hasAction = hasAction
        self.isPinned = isPinned
        self.hasOptionsPage = hasOptionsPage
        self.isActionEnabled = isActionEnabled
        self.hasWarning = hasWarning
        self.subtitle = subtitle
        self.diagnosticMessages = diagnosticMessages
        self.onActivate = onActivate
        self.onTogglePin = onTogglePin
        self.onOpenOptions = onOpenOptions
    }
}

/// 拼图收纳弹出菜单视图控制器：列出当前环境全部已加载扩展（含无 Action 与未固定扩展），支持 Pin/Unpin、触发动作、原地展开运行告警诊断与一键复制、打开选项与管理扩展。
@MainActor
final class ExtensionPuzzlePopoverViewController: NSViewController {
    static let popoverWidth: CGFloat = 310
    static let maxListHeight: CGFloat = 320

    let items: [ExtensionPuzzleMenuItem]
    private(set) var expandedDiagnosticsIDs: Set<UUID>
    private(set) var listScrollView: NSScrollView?
    private(set) var footerRowView: NSView?
    private(set) var loadExtensionButton: NSButton?
    private(set) var manageExtensionsButton: NSButton?
    private(set) var rowViews: [ExtensionPuzzleRowView] = []
    /// 复制告警诊断写入的剪贴板（测试可替换为私有剪贴板）。
    var diagnosticsPasteboard: NSPasteboard = .general

    private var listStack: NSStackView?
    private var documentView: FlippedStackContainerView?
    private var scrollHeightConstraint: NSLayoutConstraint?
    private let onManageExtensions: () -> Void
    private let onLoadExtension: () -> Void
    private let onDismiss: () -> Void

    init(
        items: [ExtensionPuzzleMenuItem],
        expandedDiagnosticsIDs: Set<UUID> = [],
        onManageExtensions: @escaping () -> Void,
        onLoadExtension: @escaping () -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.items = items
        self.expandedDiagnosticsIDs = expandedDiagnosticsIDs
        self.onManageExtensions = onManageExtensions
        self.onLoadExtension = onLoadExtension
        self.onDismiss = onDismiss
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let width = Self.popoverWidth
        let contentWidth = width - 24
        let root = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 120))

        let titleLabel = NSTextField(labelWithString: L10n.text("扩展"))
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = .labelColor

        let countLabel = NSTextField(labelWithString: L10n.text("%lld 个运行中", items.count))
        countLabel.font = .systemFont(ofSize: 11)
        countLabel.textColor = .secondaryLabelColor

        let headerSpacer = NSView()
        headerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let headerRow = NSStackView(views: [titleLabel, headerSpacer, countLabel])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY

        let listStack = NSStackView()
        listStack.orientation = .vertical
        listStack.alignment = .leading
        listStack.spacing = 4
        listStack.translatesAutoresizingMaskIntoConstraints = false
        self.listStack = listStack

        // 复用共享 `FlippedStackContainerView`：少量扩展时紧贴内容高度，超过 maxListHeight 时纵向滚动，确保底部操作栏永不被裁切。
        let documentView = FlippedStackContainerView(frame: NSRect(x: 0, y: 0, width: contentWidth, height: 1))
        documentView.addSubview(listStack)
        NSLayoutConstraint.activate([
            listStack.leadingAnchor.constraint(equalTo: documentView.leadingAnchor),
            listStack.trailingAnchor.constraint(equalTo: documentView.trailingAnchor),
            listStack.topAnchor.constraint(equalTo: documentView.topAnchor),
            listStack.widthAnchor.constraint(equalToConstant: contentWidth),
        ])
        self.documentView = documentView

        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: contentWidth, height: 1))
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = documentView
        listScrollView = scrollView

        let separator = NSBox()
        separator.boxType = .separator

        let loadButton = NSButton(title: L10n.text("加载扩展…"), target: self, action: #selector(loadClicked(_:)))
        loadButton.bezelStyle = .rounded
        loadButton.controlSize = .small
        loadExtensionButton = loadButton

        let manageButton = NSButton(title: L10n.text("管理扩展…"), target: self, action: #selector(manageClicked(_:)))
        manageButton.bezelStyle = .rounded
        manageButton.controlSize = .small
        manageExtensionsButton = manageButton

        let footerSpacer = NSView()
        footerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let footerRow = NSStackView(views: [loadButton, footerSpacer, manageButton])
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY
        footerRowView = footerRow

        let stack = NSStackView(views: [headerRow, scrollView, separator, footerRow])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let scrollHeightConstraint = scrollView.heightAnchor.constraint(equalToConstant: 1)
        self.scrollHeightConstraint = scrollHeightConstraint

        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            root.widthAnchor.constraint(equalToConstant: width),
            headerRow.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24),
            scrollView.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24),
            scrollHeightConstraint,
            separator.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24),
            footerRow.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24),
        ])
        self.view = root
        rebuildRows()
    }

    func toggleDiagnostics(for recordID: UUID) {
        if expandedDiagnosticsIDs.contains(recordID) {
            expandedDiagnosticsIDs.remove(recordID)
        } else {
            expandedDiagnosticsIDs.insert(recordID)
        }
        rebuildRows()
    }

    func copyDiagnostics(for item: ExtensionPuzzleMenuItem) {
        guard !item.diagnosticMessages.isEmpty else { return }
        let payload = ([item.name] + item.diagnosticMessages).joined(separator: "\n")
        diagnosticsPasteboard.clearContents()
        diagnosticsPasteboard.setString(payload, forType: .string)
    }

    private func rebuildRows() {
        guard let listStack, let documentView, let scrollHeightConstraint else { return }
        let width = Self.popoverWidth
        let contentWidth = width - 24

        for view in listStack.arrangedSubviews {
            listStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        rowViews.removeAll()

        for item in items {
            let isExpanded = expandedDiagnosticsIDs.contains(item.recordID) && !item.diagnosticMessages.isEmpty
            let row = ExtensionPuzzleRowView(
                item: item,
                isDiagnosticsExpanded: isExpanded,
                onDismiss: onDismiss,
                onToggleDiagnostics: { [weak self] in
                    self?.toggleDiagnostics(for: item.recordID)
                },
                onCopyDiagnostics: { [weak self] in
                    self?.copyDiagnostics(for: item)
                }
            )
            row.translatesAutoresizingMaskIntoConstraints = false
            listStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: listStack.widthAnchor).isActive = true
            rowViews.append(row)
        }

        documentView.layoutSubtreeIfNeeded()
        let listContentHeight = max(1, ceil(listStack.fittingSize.height))
        documentView.frame = NSRect(x: 0, y: 0, width: contentWidth, height: listContentHeight)
        let visibleListHeight = min(Self.maxListHeight, listContentHeight)
        scrollHeightConstraint.constant = visibleListHeight

        view.layoutSubtreeIfNeeded()
        let targetHeight = max(120, ceil(view.fittingSize.height))
        view.frame = NSRect(x: 0, y: 0, width: width, height: targetHeight)
        view.layoutSubtreeIfNeeded()
        preferredContentSize = NSSize(width: width, height: targetHeight)
    }

    @objc private func manageClicked(_ sender: Any?) {
        onDismiss()
        onManageExtensions()
    }

    @objc private func loadClicked(_ sender: Any?) {
        onDismiss()
        onLoadExtension()
    }
}

/// 拼图收纳菜单单行视图（支持原地展开运行告警详情与一键复制）。
@MainActor
final class ExtensionPuzzleRowView: NSView {
    let item: ExtensionPuzzleMenuItem
    let warningButton: NSButton?
    let diagnosticsContainer: NSView?
    let diagnosticsTextLabel: NSTextField?
    let copyDiagnosticsButton: NSButton?

    private let onDismiss: () -> Void
    private let onToggleDiagnostics: () -> Void
    private let onCopyDiagnostics: () -> Void

    init(
        item: ExtensionPuzzleMenuItem,
        isDiagnosticsExpanded: Bool = false,
        onDismiss: @escaping () -> Void,
        onToggleDiagnostics: @escaping () -> Void = {},
        onCopyDiagnostics: @escaping () -> Void = {}
    ) {
        self.item = item
        self.onDismiss = onDismiss
        self.onToggleDiagnostics = onToggleDiagnostics
        self.onCopyDiagnostics = onCopyDiagnostics

        let canExpandDiagnostics = item.hasWarning && !item.diagnosticMessages.isEmpty
        var createdWarningButton: NSButton?
        var createdDiagnosticsContainer: NSView?
        var createdDiagnosticsTextLabel: NSTextField?
        var createdCopyButton: NSButton?

        let iconView = NSImageView()
        let resolvedIcon: NSImage
        if let icon = item.icon {
            let copied = (icon.copy() as? NSImage) ?? icon
            copied.size = NSSize(width: 18, height: 18)
            resolvedIcon = copied
        } else {
            resolvedIcon = ExtensionMonogramIcon.make(for: item.name, size: NSSize(width: 18, height: 18))
        }
        iconView.image = resolvedIcon
        iconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 20),
            iconView.heightAnchor.constraint(equalToConstant: 20),
        ])

        let titleButton = NSButton(title: item.name, target: nil, action: nil)
        titleButton.isBordered = false
        titleButton.alignment = .left
        titleButton.font = .systemFont(ofSize: 12.5, weight: .medium)
        titleButton.contentTintColor = .labelColor
        titleButton.lineBreakMode = .byTruncatingTail
        titleButton.isEnabled = item.hasAction && item.isActionEnabled

        let textStack = NSStackView(views: [titleButton])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        var subtitleButton: NSButton?
        if let subtitle = item.subtitle, !subtitle.isEmpty {
            if canExpandDiagnostics {
                let button = NSButton(
                    title: isDiagnosticsExpanded ? L10n.text("%@（收起）", subtitle) : L10n.text("%@（查看详情）", subtitle),
                    target: nil,
                    action: nil
                )
                button.isBordered = false
                button.alignment = .left
                button.font = .systemFont(ofSize: 10.5, weight: .medium)
                button.contentTintColor = .systemOrange
                button.lineBreakMode = .byTruncatingTail
                subtitleButton = button
                textStack.addArrangedSubview(button)
            } else {
                let subLabel = NSTextField(labelWithString: subtitle)
                subLabel.font = .systemFont(ofSize: 10.5)
                subLabel.textColor = item.hasWarning ? .systemOrange : .secondaryLabelColor
                subLabel.lineBreakMode = .byTruncatingTail
                textStack.addArrangedSubview(subLabel)
            }
        }

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        var trailingControls: [NSView] = []
        var optButton: NSButton?
        var pinButton: NSButton?

        if item.hasWarning {
            if canExpandDiagnostics {
                let warnTitle = isDiagnosticsExpanded ? L10n.text("收起运行告警") : L10n.text("查看运行告警")
                let warnBtn = NSButton(title: "", target: nil, action: nil)
                warnBtn.image = NSImage(
                    systemSymbolName: "exclamationmark.triangle.fill",
                    accessibilityDescription: warnTitle
                )
                warnBtn.imagePosition = .imageOnly
                warnBtn.isBordered = false
                warnBtn.symbolConfiguration = .init(pointSize: 11.5, weight: .medium)
                warnBtn.contentTintColor = .systemOrange
                warnBtn.toolTip = warnTitle
                warnBtn.setAccessibilityLabel(warnTitle)
                createdWarningButton = warnBtn
                trailingControls.append(warnBtn)
            } else {
                let warnIcon = NSImageView()
                warnIcon.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: L10n.text("告警"))
                warnIcon.contentTintColor = .systemOrange
                warnIcon.symbolConfiguration = .init(pointSize: 11, weight: .medium)
                trailingControls.append(warnIcon)
            }
        }
        if item.hasOptionsPage {
            let optTitle = L10n.text("打开选项页")
            let button = NSButton(title: "", target: nil, action: nil)
            button.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: optTitle)
            button.imagePosition = .imageOnly
            button.isBordered = false
            button.symbolConfiguration = .init(pointSize: 12, weight: .regular)
            button.contentTintColor = .secondaryLabelColor
            button.toolTip = optTitle
            button.setAccessibilityLabel(optTitle)
            optButton = button
            trailingControls.append(button)
        }
        if item.hasAction {
            let pinSymbol = item.isPinned ? "pin.fill" : "pin"
            let pinTitle = item.isPinned ? L10n.text("从工具栏取消固定") : L10n.text("固定到工具栏")
            let button = NSButton(title: "", target: nil, action: nil)
            button.image = NSImage(systemSymbolName: pinSymbol, accessibilityDescription: pinTitle)
            button.imagePosition = .imageOnly
            button.isBordered = false
            button.symbolConfiguration = .init(pointSize: 12, weight: .medium)
            button.contentTintColor = item.isPinned ? .controlAccentColor : .secondaryLabelColor
            button.toolTip = pinTitle
            button.setAccessibilityLabel(pinTitle)
            pinButton = button
            trailingControls.append(button)
        }

        let controlsStack = NSStackView(views: trailingControls)
        controlsStack.orientation = .horizontal
        controlsStack.alignment = .centerY
        controlsStack.spacing = 6

        let topRowStack = NSStackView(views: [iconView, textStack, spacer, controlsStack])
        topRowStack.orientation = .horizontal
        topRowStack.alignment = .centerY
        topRowStack.spacing = 8

        var verticalViews: [NSView] = [topRowStack]

        if canExpandDiagnostics && isDiagnosticsExpanded {
            let container = NSView()
            container.wantsLayer = true
            container.layer?.cornerRadius = 6
            container.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.10).cgColor
            container.layer?.borderWidth = 0.5
            container.layer?.borderColor = NSColor.systemOrange.withAlphaComponent(0.35).cgColor
            container.translatesAutoresizingMaskIntoConstraints = false

            let detailsText = item.diagnosticMessages
                .enumerated()
                .map { idx, msg in item.diagnosticMessages.count > 1 ? "\(idx + 1). \(msg)" : msg }
                .joined(separator: "\n")
            let diagLabel = NSTextField(wrappingLabelWithString: detailsText)
            diagLabel.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
            diagLabel.textColor = .labelColor
            diagLabel.isSelectable = true
            diagLabel.preferredMaxLayoutWidth = ExtensionPuzzlePopoverViewController.popoverWidth - 56

            let copyBtn = NSButton(title: L10n.text("复制错误信息"), target: nil, action: nil)
            copyBtn.bezelStyle = .rounded
            copyBtn.controlSize = .mini

            let copySpacer = NSView()
            copySpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
            let diagFooter = NSStackView(views: [copySpacer, copyBtn])
            diagFooter.orientation = .horizontal
            diagFooter.alignment = .centerY

            let diagStack = NSStackView(views: [diagLabel, diagFooter])
            diagStack.orientation = .vertical
            diagStack.alignment = .leading
            diagStack.spacing = 6
            diagStack.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
            diagStack.translatesAutoresizingMaskIntoConstraints = false

            container.addSubview(diagStack)
            NSLayoutConstraint.activate([
                diagStack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                diagStack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                diagStack.topAnchor.constraint(equalTo: container.topAnchor),
                diagStack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
                diagFooter.widthAnchor.constraint(equalTo: diagStack.widthAnchor, constant: -16),
            ])

            createdDiagnosticsContainer = container
            createdDiagnosticsTextLabel = diagLabel
            createdCopyButton = copyBtn
            verticalViews.append(container)
        }

        self.warningButton = createdWarningButton
        self.diagnosticsContainer = createdDiagnosticsContainer
        self.diagnosticsTextLabel = createdDiagnosticsTextLabel
        self.copyDiagnosticsButton = createdCopyButton

        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6

        titleButton.target = self
        titleButton.action = #selector(activateClicked(_:))
        subtitleButton?.target = self
        subtitleButton?.action = #selector(toggleDiagnosticsClicked(_:))
        createdWarningButton?.target = self
        createdWarningButton?.action = #selector(toggleDiagnosticsClicked(_:))
        optButton?.target = self
        optButton?.action = #selector(optionsClicked(_:))
        pinButton?.target = self
        pinButton?.action = #selector(pinClicked(_:))
        createdCopyButton?.target = self
        createdCopyButton?.action = #selector(copyDiagnosticsClicked(_:))

        let outerStack = NSStackView(views: verticalViews)
        outerStack.orientation = .vertical
        outerStack.alignment = .leading
        outerStack.spacing = 6
        outerStack.edgeInsets = NSEdgeInsets(top: 5, left: 6, bottom: 5, right: 6)
        outerStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(outerStack)

        var constraints: [NSLayoutConstraint] = [
            outerStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            outerStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            outerStack.topAnchor.constraint(equalTo: topAnchor),
            outerStack.bottomAnchor.constraint(equalTo: bottomAnchor),
            topRowStack.widthAnchor.constraint(equalTo: outerStack.widthAnchor, constant: -12),
        ]
        if let createdDiagnosticsContainer {
            constraints.append(createdDiagnosticsContainer.widthAnchor.constraint(equalTo: outerStack.widthAnchor, constant: -12))
        }
        NSLayoutConstraint.activate(constraints)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc private func activateClicked(_ sender: Any?) {
        guard item.hasAction else { return }
        onDismiss()
        item.onActivate?()
    }

    @objc private func pinClicked(_ sender: Any?) { item.onTogglePin?() }

    @objc private func optionsClicked(_ sender: Any?) {
        onDismiss()
        item.onOpenOptions?()
    }

    @objc private func toggleDiagnosticsClicked(_ sender: Any?) {
        onToggleDiagnostics()
    }

    @objc private func copyDiagnosticsClicked(_ sender: Any?) {
        onCopyDiagnostics()
        copyDiagnosticsButton?.title = L10n.text("已复制")
    }
}
