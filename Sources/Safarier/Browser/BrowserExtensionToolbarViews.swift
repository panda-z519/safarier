import AppKit
import SafarierCore

/// 鼠标穿透角标容器：避免点击徽标区域时吞掉扩展按钮自身的左键/右键事件。
@MainActor
private final class NonInteractiveBadgeView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// 无图标扩展的首字圆角徽章生成器：避免与工具栏「拼图收纳按钮」撞脸，同时保持清晰高对比可读性。
@MainActor
enum ExtensionMonogramIcon {
    private static let palette: [NSColor] = [
        NSColor(calibratedRed: 0.16, green: 0.45, blue: 0.86, alpha: 1.0),
        NSColor(calibratedRed: 0.35, green: 0.34, blue: 0.84, alpha: 1.0),
        NSColor(calibratedRed: 0.56, green: 0.27, blue: 0.78, alpha: 1.0),
        NSColor(calibratedRed: 0.08, green: 0.53, blue: 0.62, alpha: 1.0),
        NSColor(calibratedRed: 0.15, green: 0.56, blue: 0.34, alpha: 1.0),
        NSColor(calibratedRed: 0.80, green: 0.43, blue: 0.10, alpha: 1.0),
        NSColor(calibratedRed: 0.78, green: 0.24, blue: 0.27, alpha: 1.0),
        NSColor(calibratedRed: 0.33, green: 0.41, blue: 0.50, alpha: 1.0),
    ]

    /// 提取扩展名称中的首字/首字母（跳过前导符号、表情与空白）。
    static func monogramText(for label: String) -> String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "E" }
        for scalar in trimmed.unicodeScalars where CharacterSet.alphanumerics.contains(scalar) {
            return String(scalar).uppercased()
        }
        return String(trimmed.prefix(1)).uppercased()
    }

    static func make(for label: String, size: NSSize = NSSize(width: 16, height: 16)) -> NSImage {
        let letter = monogramText(for: label)
        let colorIndex = stableHash(label) % palette.count
        let backgroundColor = palette[colorIndex]

        let image = NSImage(size: size, flipped: false) { rect in
            let insetRect = rect.insetBy(dx: 0.5, dy: 0.5)
            let radius = max(3, min(insetRect.width, insetRect.height) * 0.25)
            let path = NSBezierPath(roundedRect: insetRect, xRadius: radius, yRadius: radius)
            backgroundColor.setFill()
            path.fill()

            let fontSize = max(9, floor(min(rect.width, rect.height) * 0.62))
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: fontSize, weight: .bold),
                .foregroundColor: NSColor.white,
            ]
            let attrString = NSAttributedString(string: letter, attributes: attributes)
            let textSize = attrString.size()
            let drawOrigin = NSPoint(
                x: (rect.width - textSize.width) / 2,
                y: (rect.height - textSize.height) / 2
            )
            attrString.draw(at: drawOrigin)
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = label
        return image
    }

    private static func stableHash(_ text: String) -> Int {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return Int(hash & 0x7FFF_FFFF)
    }
}

/// 浏览器工具栏上的单个扩展动作按钮：支持自定义图标、无图标首字徽章、角标徽标、运行告警点、禁用态及左右键交互。
@MainActor
final class ExtensionActionButton: NSButton {
    let recordID: UUID
    private(set) var badgeText: String = ""
    private(set) var hasWarningBadge = false
    private(set) var usesFallbackMonogramIcon = false
    private let badgeContainer = NonInteractiveBadgeView()
    private let badgeLabel = NSTextField(labelWithString: "")
    private let warningDot = NonInteractiveBadgeView()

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

        warningDot.wantsLayer = true
        warningDot.layer?.cornerRadius = 3.0
        warningDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
        warningDot.translatesAutoresizingMaskIntoConstraints = false
        warningDot.isHidden = true

        badgeContainer.addSubview(badgeLabel)
        addSubview(badgeContainer)
        addSubview(warningDot)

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
            warningDot.widthAnchor.constraint(equalToConstant: 6),
            warningDot.heightAnchor.constraint(equalToConstant: 6),
            warningDot.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -1),
            warningDot.topAnchor.constraint(equalTo: topAnchor, constant: 1),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(
        label: String,
        icon: NSImage?,
        badgeText: String,
        isEnabled: Bool,
        hasWarning: Bool = false,
        fallbackIconName: String? = nil
    ) {
        let targetSize = NSSize(width: 16, height: 16)
        let resolved: NSImage
        if let icon {
            let copied = (icon.copy() as? NSImage) ?? icon
            copied.size = targetSize
            resolved = copied
            usesFallbackMonogramIcon = false
        } else {
            let monogramSource = (fallbackIconName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                ? fallbackIconName!
                : label
            resolved = ExtensionMonogramIcon.make(for: monogramSource, size: targetSize)
            usesFallbackMonogramIcon = true
        }
        self.image = resolved
        self.toolTip = label
        self.setAccessibilityLabel(label)
        self.isEnabled = isEnabled
        self.alphaValue = isEnabled ? 1.0 : 0.45

        self.badgeText = badgeText
        self.hasWarningBadge = hasWarning
        badgeLabel.stringValue = badgeText
        badgeContainer.isHidden = badgeText.isEmpty
        warningDot.isHidden = !hasWarning || !badgeText.isEmpty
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
        let hasWarning: Bool
        let fallbackIconName: String?
        let onActivate: () -> Void
        let contextMenuProvider: () -> NSMenu

        init(
            recordID: UUID,
            label: String,
            icon: NSImage?,
            badgeText: String,
            isEnabled: Bool,
            hasWarning: Bool = false,
            fallbackIconName: String? = nil,
            onActivate: @escaping () -> Void,
            contextMenuProvider: @escaping () -> NSMenu
        ) {
            self.recordID = recordID
            self.label = label
            self.icon = icon
            self.badgeText = badgeText
            self.isEnabled = isEnabled
            self.hasWarning = hasWarning
            self.fallbackIconName = fallbackIconName
            self.onActivate = onActivate
            self.contextMenuProvider = contextMenuProvider
        }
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
            button.configure(
                label: item.label,
                icon: item.icon,
                badgeText: item.badgeText,
                isEnabled: item.isEnabled,
                hasWarning: item.hasWarning,
                fallbackIconName: item.fallbackIconName
            )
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
