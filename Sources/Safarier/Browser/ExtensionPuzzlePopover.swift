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
    let onActivate: (() -> Void)?
    let onTogglePin: (() -> Void)?
    let onOpenOptions: (() -> Void)?
}

/// 拼图收纳弹出菜单视图控制器：列出当前环境全部已加载扩展（含无 Action 与未固定扩展），支持 Pin/Unpin、触发动作、打开选项与管理扩展。
@MainActor
final class ExtensionPuzzlePopoverViewController: NSViewController {
    static let popoverWidth: CGFloat = 310
    static let maxListHeight: CGFloat = 320

    let items: [ExtensionPuzzleMenuItem]
    private(set) var listScrollView: NSScrollView?
    private(set) var footerRowView: NSView?
    private(set) var loadExtensionButton: NSButton?
    private(set) var manageExtensionsButton: NSButton?
    private let onManageExtensions: () -> Void
    private let onLoadExtension: () -> Void
    private let onDismiss: () -> Void

    init(
        items: [ExtensionPuzzleMenuItem],
        onManageExtensions: @escaping () -> Void,
        onLoadExtension: @escaping () -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.items = items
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
        for item in items {
            let row = makeRowView(for: item, width: contentWidth)
            listStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: listStack.widthAnchor).isActive = true
        }

        // 复用共享 `FlippedStackContainerView`：少量扩展时紧贴内容高度，超过 maxListHeight 时纵向滚动，确保底部操作栏永不被裁切。
        let documentView = FlippedStackContainerView(frame: NSRect(x: 0, y: 0, width: contentWidth, height: 1))
        documentView.addSubview(listStack)
        NSLayoutConstraint.activate([
            listStack.leadingAnchor.constraint(equalTo: documentView.leadingAnchor),
            listStack.trailingAnchor.constraint(equalTo: documentView.trailingAnchor),
            listStack.topAnchor.constraint(equalTo: documentView.topAnchor),
            listStack.widthAnchor.constraint(equalToConstant: contentWidth),
        ])
        documentView.layoutSubtreeIfNeeded()
        let listContentHeight = max(1, ceil(listStack.fittingSize.height))
        documentView.frame = NSRect(x: 0, y: 0, width: contentWidth, height: listContentHeight)
        listStack.bottomAnchor.constraint(equalTo: documentView.bottomAnchor).isActive = true
        documentView.layoutSubtreeIfNeeded()

        let visibleListHeight = min(Self.maxListHeight, listContentHeight)
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: contentWidth, height: visibleListHeight))
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = documentView
        documentView.scroll(.zero)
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

        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            root.widthAnchor.constraint(equalToConstant: width),
            headerRow.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24),
            scrollView.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24),
            scrollView.heightAnchor.constraint(equalToConstant: visibleListHeight),
            separator.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24),
            footerRow.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24),
        ])
        root.layoutSubtreeIfNeeded()
        let targetHeight = max(120, ceil(root.fittingSize.height))
        root.frame = NSRect(x: 0, y: 0, width: width, height: targetHeight)
        root.layoutSubtreeIfNeeded()
        preferredContentSize = NSSize(width: width, height: targetHeight)
        self.view = root
    }

    private func makeRowView(for item: ExtensionPuzzleMenuItem, width: CGFloat) -> NSView {
        let row = ExtensionPuzzleRowView(item: item, onDismiss: onDismiss)
        row.translatesAutoresizingMaskIntoConstraints = false
        row.widthAnchor.constraint(greaterThanOrEqualToConstant: min(260, width)).isActive = true
        return row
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

/// 拼图收纳菜单单行视图。
@MainActor
private final class ExtensionPuzzleRowView: NSView {
    private let item: ExtensionPuzzleMenuItem
    private let onDismiss: () -> Void

    init(item: ExtensionPuzzleMenuItem, onDismiss: @escaping () -> Void) {
        self.item = item
        self.onDismiss = onDismiss
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6

        let iconView = NSImageView()
        let fallback = NSImage(systemSymbolName: "puzzlepiece.extension", accessibilityDescription: item.name)
        let resolvedIcon = (item.icon ?? fallback)?.copy() as? NSImage ?? (item.icon ?? fallback)
        resolvedIcon?.size = NSSize(width: 18, height: 18)
        iconView.image = resolvedIcon
        iconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 20),
            iconView.heightAnchor.constraint(equalToConstant: 20),
        ])

        let titleButton = NSButton(title: item.name, target: self, action: #selector(activateClicked(_:)))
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

        if let subtitle = item.subtitle, !subtitle.isEmpty {
            let subLabel = NSTextField(labelWithString: subtitle)
            subLabel.font = .systemFont(ofSize: 10.5)
            subLabel.textColor = item.hasWarning ? .systemOrange : .secondaryLabelColor
            subLabel.lineBreakMode = .byTruncatingTail
            textStack.addArrangedSubview(subLabel)
        }

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        var trailingControls: [NSView] = []
        if item.hasWarning {
            let warnIcon = NSImageView()
            warnIcon.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: L10n.text("告警"))
            warnIcon.contentTintColor = .systemOrange
            warnIcon.symbolConfiguration = .init(pointSize: 11, weight: .medium)
            trailingControls.append(warnIcon)
        }
        if item.hasOptionsPage {
            let optButton = makeSymbolIconButton(
                symbolName: "gearshape",
                accessibilityTitle: L10n.text("打开选项页"),
                weight: .regular,
                tintColor: .secondaryLabelColor,
                action: #selector(optionsClicked(_:))
            )
            trailingControls.append(optButton)
        }
        if item.hasAction {
            let pinSymbol = item.isPinned ? "pin.fill" : "pin"
            let pinTitle = item.isPinned ? L10n.text("从工具栏取消固定") : L10n.text("固定到工具栏")
            let pinButton = makeSymbolIconButton(
                symbolName: pinSymbol,
                accessibilityTitle: pinTitle,
                weight: .medium,
                tintColor: item.isPinned ? .controlAccentColor : .secondaryLabelColor,
                action: #selector(pinClicked(_:))
            )
            trailingControls.append(pinButton)
        }

        let controlsStack = NSStackView(views: trailingControls)
        controlsStack.orientation = .horizontal
        controlsStack.alignment = .centerY
        controlsStack.spacing = 6

        let rowStack = NSStackView(views: [iconView, textStack, spacer, controlsStack])
        rowStack.orientation = .horizontal
        rowStack.alignment = .centerY
        rowStack.spacing = 8
        rowStack.edgeInsets = NSEdgeInsets(top: 5, left: 6, bottom: 5, right: 6)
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

    /// 安全构造 SF Symbol 图标按钮，避免强解包 `NSImage(systemSymbolName:)!`。
    private func makeSymbolIconButton(
        symbolName: String,
        accessibilityTitle: String,
        weight: NSFont.Weight,
        tintColor: NSColor,
        action: Selector
    ) -> NSButton {
        let button = NSButton(title: "", target: self, action: action)
        button.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: accessibilityTitle)
        button.imagePosition = .imageOnly
        button.isBordered = false
        button.symbolConfiguration = .init(pointSize: 12, weight: weight)
        button.contentTintColor = tintColor
        button.toolTip = accessibilityTitle
        button.setAccessibilityLabel(accessibilityTitle)
        return button
    }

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
}
