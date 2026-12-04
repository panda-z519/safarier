import AppKit
import WebKit
import SafarierCore
import SafarierWebKit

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

/// 浏览器工具栏上的紧凑扩展按钮容器视图。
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

    func update(items: [ItemDescriptor]) {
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
        invalidateIntrinsicContentSize()
    }
}

// MARK: - BrowserWindowController 扩展导入、右键菜单与工具栏

extension BrowserWindowController {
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

    /// 导入或原地升级扩展、为当前环境启用并热加载，按真实运行状态返回精确结果文案并同步通知管理器。
    func importAndLoadExtension(from url: URL) async -> ExtensionLoadOutcome {
        do {
            let importResult = try session.workspace.importOrUpgradeExtension(from: url)
            let record = importResult.record
            if !record.isEnabled(for: session.profile.id) {
                try session.workspace.enableExtension(record.id, for: session.profile.id)
            }
            session.notifyExtensionsChanged()

            let displayLabel: String
            switch importResult.action {
            case .installed:
                displayLabel = record.name
            case .upgraded(let previousVersion):
                let prevText = ExtensionVersion.displayString(previousVersion)
                let nextText = ExtensionVersion.displayString(record.version)
                displayLabel = "\(record.name) (\(prevText) → \(nextText))"
            }

            if let runtime = session.extensionRuntime {
                await runtime.load(record)
                if #available(macOS 15.4, *), session.extensionBridge != nil {
                    // runtime.load 已通过 handleRuntimeStateChange 同步刷新全部窗口工具栏与管理面板。
                } else {
                    session.refreshAllExtensionToolbars()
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
                session.refreshAllExtensionToolbars()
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

    @objc func loadExtension(_ sender: Any?) {
        ExtensionImportPanel.present(
            attachedTo: window,
            title: L10n.text("加载扩展")
        ) { [weak self] url in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let outcome = await self.importAndLoadExtension(from: url)
                self.presentExtensionMessage(outcome.message)
            }
        }
    }

    @objc func manageExtensions(_ sender: Any?) {
        if extensionsSheet != nil { return }
        guard window.attachedSheet == nil else { return NSSound.beep() }
        let sheet = BrowserExtensionsSheetController(session: session, hostController: self)
        sheet.onFinished = { [weak self] in
            self?.extensionsSheet = nil
        }
        extensionsSheet = sheet
        sheet.present(attachedTo: window)
    }

    private func presentExtensionMessage(_ text: String) {
        lastExtensionMessage = text
        if let extensionMessagePresenter {
            extensionMessagePresenter(text)
            return
        }
        let alert = NSAlert()
        alert.messageText = L10n.text("Safarier 扩展")
        alert.informativeText = text
        alert.addButton(withTitle: L10n.text("好"))
        alert.beginSheetModal(for: window)
    }

    // MARK: - 工具栏扩展按钮

    var extensionToolbarItem: NSToolbarItem? {
        window.toolbar?.items.first { $0.itemIdentifier == Item.extensions }
    }

    var extensionToolbarButtons: [ExtensionActionButton] {
        extensionsToolbarContainer.buttons
    }

    func extensionToolbarAnchorView(for recordID: UUID) -> NSView? {
        extensionsToolbarContainer.button(for: recordID)
    }

    func extensionToolbarFallbackAnchorView() -> NSView? {
        extensionsToolbarContainer.window != nil && !extensionsToolbarContainer.buttons.isEmpty ? extensionsToolbarContainer : nil
    }

    /// 同步刷新本窗口工具栏中的扩展按钮、图标、徽标与启用态；零扩展时隐藏工具栏项。
    func refreshExtensionToolbar() {
        guard let toolbar = window.toolbar else { return }
        guard #available(macOS 15.4, *),
              let runtime = session.extensionRuntime as? WebExtensionRuntime else {
            extensionsToolbarContainer.update(items: [])
            removeExtensionsToolbarItemIfPresent(from: toolbar)
            return
        }

        let loaded = runtime.orderedLoadedContexts
        guard !loaded.isEmpty else {
            extensionsToolbarContainer.update(items: [])
            removeExtensionsToolbarItemIfPresent(from: toolbar)
            return
        }

        let tab = session.extensionBridge?.tab(for: self)
        let descriptors: [ExtensionToolbarContainerView.ItemDescriptor] = loaded.map { entry in
            let context = entry.context
            let recordID = entry.id
            let action = context.action(for: tab) ?? context.action(for: nil)
            let icon = action?.icon(for: CGSize(width: 18, height: 18))
            let actionLabel = action?.label.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let displayName = context.webExtension.displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let label = !actionLabel.isEmpty ? actionLabel : (!displayName.isEmpty ? displayName : (context.inspectionName ?? L10n.text("扩展")))
            let badgeText = action?.badgeText ?? ""
            let isEnabled = action?.isEnabled ?? true

            return ExtensionToolbarContainerView.ItemDescriptor(
                recordID: recordID,
                label: label,
                icon: icon,
                badgeText: badgeText,
                isEnabled: isEnabled,
                onActivate: { [weak self, weak context] in
                    guard let self, let context else { return }
                    let currentTab = self.session.extensionBridge?.tab(for: self)
                    context.performAction(for: currentTab)
                },
                contextMenuProvider: { [weak self, weak context] in
                    self?.makeExtensionButtonContextMenu(recordID: recordID, hasOptionsPage: context?.optionsPageURL != nil) ?? NSMenu()
                }
            )
        }

        extensionsToolbarContainer.update(items: descriptors)
        if !toolbar.items.contains(where: { $0.itemIdentifier == Item.extensions }) {
            // 与原生 Safari 一致：扩展按钮紧贴地址栏左侧（在隐私报告与地址栏之间）。
            let insertIndex = toolbar.items.firstIndex(where: { $0.itemIdentifier == Item.address })
                ?? toolbar.items.firstIndex(where: { $0.itemIdentifier == Item.privacyReport }).map { $0 + 1 }
                ?? toolbar.items.count
            toolbar.insertItem(withItemIdentifier: Item.extensions, at: insertIndex)
        }
    }

    private func removeExtensionsToolbarItemIfPresent(from toolbar: NSToolbar) {
        if let index = toolbar.items.firstIndex(where: { $0.itemIdentifier == Item.extensions }) {
            toolbar.removeItem(at: index)
        }
    }

    private func makeExtensionButtonContextMenu(recordID: UUID, hasOptionsPage: Bool) -> NSMenu {
        let menu = NSMenu()
        if hasOptionsPage {
            let optionsItem = NSMenuItem(title: L10n.text("打开选项页"), action: #selector(openExtensionOptionsFromMenu(_:)), keyEquivalent: "")
            optionsItem.target = self
            optionsItem.representedObject = recordID
            menu.addItem(optionsItem)
        }
        let disableItem = NSMenuItem(title: L10n.text("在当前环境停用"), action: #selector(disableExtensionFromMenu(_:)), keyEquivalent: "")
        disableItem.target = self
        disableItem.representedObject = recordID
        menu.addItem(disableItem)
        menu.addItem(.separator())
        let manageItem = NSMenuItem(title: L10n.text("管理扩展…"), action: #selector(manageExtensions(_:)), keyEquivalent: "")
        manageItem.target = self
        menu.addItem(manageItem)
        return menu
    }

    @objc private func openExtensionOptionsFromMenu(_ sender: NSMenuItem) {
        guard let recordID = sender.representedObject as? UUID else { return }
        session.openExtensionOptionsPage(for: recordID, preferredHost: self)
    }

    @objc private func disableExtensionFromMenu(_ sender: NSMenuItem) {
        guard let recordID = sender.representedObject as? UUID else { return }
        let name = (try? session.workspace.extensionRecords().first(where: { $0.id == recordID })?.name) ?? recordID.uuidString
        do {
            try session.disableAndUnloadExtension(id: recordID)
        } catch {
            presentExtensionMessage(L10n.text("停用扩展「%@」失败", name) + "\n" + DisplayText.describe(error))
        }
    }
}
