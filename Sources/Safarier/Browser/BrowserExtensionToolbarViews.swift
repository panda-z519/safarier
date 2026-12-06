import AppKit
import SafarierCore

/// 鼠标穿透角标容器：避免点击徽标区域时吞掉扩展按钮自身的左键/右键事件。
@MainActor
private final class NonInteractiveBadgeView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// 浏览器工具栏上的单个扩展动作按钮：支持自定义图标、角标徽标、禁用态及左右键交互。
@MainActor
final class ExtensionActionButton: NSButton {
    let recordID: UUID
    private(set) var badgeText: String = ""
    private let badgeContainer = NonInteractiveBadgeView()
    private let badgeLabel = NSTextField(labelWithString: "")

    var onActivate: (() -> Void)?
    var contextMenuProvider: (() -> NSMenu)?

    init(recordID: UUID) {
        self.recordID = recordID
        super.init(frame: NSRect(x: 0, y: 0, width: 26, height: 24))
        bezelStyle = .toolbar
        setButtonType(.momentaryPushIn)
        imagePosition = .imageOnly
        imageScaling = .scaleProportionallyDown
        // 外层 NSToolbarItem 已提供系统原生工具栏胶囊背景，内部按钮不再叠加边框。
        isBordered = false
        focusRingType = .none
        target = self
        action = #selector(buttonClicked(_:))
        translatesAutoresizingMaskIntoConstraints = false

        badgeContainer.wantsLayer = true
        badgeContainer.layer?.cornerRadius = 5.5
        badgeContainer.layer?.backgroundColor = NSColor.systemRed.cgColor
        badgeContainer.translatesAutoresizingMaskIntoConstraints = false
        badgeContainer.isHidden = true

        badgeLabel.font = .systemFont(ofSize: 8.5, weight: .bold)
        badgeLabel.textColor = .white
        badgeLabel.alignment = .center
        badgeLabel.lineBreakMode = .byTruncatingTail
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false

        badgeContainer.addSubview(badgeLabel)
        addSubview(badgeContainer)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 26),
            heightAnchor.constraint(equalToConstant: 24),
            badgeLabel.leadingAnchor.constraint(equalTo: badgeContainer.leadingAnchor, constant: 3),
            badgeLabel.trailingAnchor.constraint(equalTo: badgeContainer.trailingAnchor, constant: -3),
            badgeLabel.topAnchor.constraint(equalTo: badgeContainer.topAnchor, constant: 0.5),
            badgeLabel.bottomAnchor.constraint(equalTo: badgeContainer.bottomAnchor, constant: -0.5),
            // 与原生 Safari 一致：角标徽标显示在扩展图标右上角。
            badgeContainer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: 0),
            badgeContainer.topAnchor.constraint(equalTo: topAnchor, constant: 0),
            badgeContainer.heightAnchor.constraint(equalToConstant: 11),
            badgeContainer.widthAnchor.constraint(greaterThanOrEqualToConstant: 11),
            badgeContainer.widthAnchor.constraint(lessThanOrEqualToConstant: 24),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(label: String, icon: NSImage?, badgeText: String, isEnabled: Bool) {
        let fallback = NSImage(systemSymbolName: "puzzlepiece.extension", accessibilityDescription: label)
        let resolved = (icon ?? fallback)?.copy() as? NSImage ?? (icon ?? fallback)
        resolved?.size = NSSize(width: 16, height: 16)
        self.image = resolved
        self.toolTip = label
        self.setAccessibilityLabel(label)
        self.isEnabled = isEnabled
        self.alphaValue = isEnabled ? 1.0 : 0.45

        self.badgeText = badgeText
        badgeLabel.stringValue = badgeText
        badgeContainer.isHidden = badgeText.isEmpty
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenuProvider?()
    }

    @objc private func buttonClicked(_ sender: Any?) {
        onActivate?()
    }
}

/// 工具栏右侧的「扩展拼图收纳按钮」：汇总全部已加载扩展（含无 UI Action 与未固定扩展），有运行时告警时展示醒目徽标点。
@MainActor
final class ExtensionPuzzleButton: NSButton {
    private let warningDot = NonInteractiveBadgeView()
    private(set) var hasWarningBadge = false
    var onToggleMenu: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: NSRect(x: 0, y: 0, width: 26, height: 24))
        bezelStyle = .toolbar
        setButtonType(.momentaryPushIn)
        imagePosition = .imageOnly
        imageScaling = .scaleProportionallyDown
        isBordered = false
        focusRingType = .none
        let icon = NSImage(systemSymbolName: "puzzlepiece.extension", accessibilityDescription: L10n.text("扩展"))
        icon?.size = NSSize(width: 15, height: 15)
        image = icon
        toolTip = L10n.text("扩展")
        setAccessibilityLabel(L10n.text("扩展"))
        target = self
        action = #selector(clicked(_:))
        translatesAutoresizingMaskIntoConstraints = false

        warningDot.wantsLayer = true
        warningDot.layer?.cornerRadius = 3.5
        warningDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
        warningDot.translatesAutoresizingMaskIntoConstraints = false
        warningDot.isHidden = true
        addSubview(warningDot)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 26),
            heightAnchor.constraint(equalToConstant: 24),
            warningDot.widthAnchor.constraint(equalToConstant: 7),
            warningDot.heightAnchor.constraint(equalToConstant: 7),
            warningDot.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            warningDot.topAnchor.constraint(equalTo: topAnchor, constant: 2),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(hasWarning: Bool, loadedCount: Int) {
        hasWarningBadge = hasWarning
        warningDot.isHidden = !hasWarning
        toolTip = hasWarning
            ? L10n.text("扩展（%lld 个运行中，存在告警）", loadedCount)
            : L10n.text("扩展（%lld 个运行中）", loadedCount)
    }

    @objc private func clicked(_ sender: Any?) {
        onToggleMenu?()
    }
}

/// 浏览器工具栏上的紧凑扩展按钮容器视图（承载已固定的扩展动作按钮 + 拼图收纳按钮）。
@MainActor
final class ExtensionToolbarContainerView: NSView {
    struct ItemDescriptor {
        let recordID: UUID
        let label: String
        let icon: NSImage?
        let badgeText: String
        let isEnabled: Bool
        let onActivate: () -> Void
        let contextMenuProvider: () -> NSMenu
    }

    private let stack = NSStackView()
    private(set) var buttons: [ExtensionActionButton] = []
    let puzzleButton = ExtensionPuzzleButton()
    private(set) var showsPuzzleButton = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 2, bottom: 0, right: 2)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            heightAnchor.constraint(equalToConstant: 24),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func button(for recordID: UUID) -> ExtensionActionButton? {
        buttons.first { $0.recordID == recordID }
    }

    func update(
        items: [ItemDescriptor],
        showPuzzleButton: Bool = false,
        hasWarning: Bool = false,
        loadedCount: Int = 0,
        onTogglePuzzle: (() -> Void)? = nil
    ) {
        var existingByID: [UUID: ExtensionActionButton] = [:]
        for button in buttons {
            existingByID[button.recordID] = button
        }
        for view in stack.arrangedSubviews {
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        var nextButtons: [ExtensionActionButton] = []
        for item in items {
            let button = existingByID[item.recordID] ?? ExtensionActionButton(recordID: item.recordID)
            button.configure(label: item.label, icon: item.icon, badgeText: item.badgeText, isEnabled: item.isEnabled)
            button.onActivate = item.onActivate
            button.contextMenuProvider = item.contextMenuProvider
            stack.addArrangedSubview(button)
            nextButtons.append(button)
        }
        buttons = nextButtons

        showsPuzzleButton = showPuzzleButton
        if showPuzzleButton {
            puzzleButton.configure(hasWarning: hasWarning, loadedCount: loadedCount)
            puzzleButton.onToggleMenu = onTogglePuzzle
            stack.addArrangedSubview(puzzleButton)
        }
        invalidateIntrinsicContentSize()
    }
}
