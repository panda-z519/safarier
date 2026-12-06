import AppKit
import WebKit
import SafarierCore
import SafarierWebKit

// MARK: - BrowserWindowController 扩展导入、右键菜单与工具栏协调

extension BrowserWindowController {
    typealias ExtensionLoadOutcome = BrowserSession.ExtensionLoadOutcome

    /// 委托会话统一门面异步导入/升级并热加载扩展。
    func importAndLoadExtension(from url: URL) async -> ExtensionLoadOutcome {
        await session.importAndLoadExtension(from: url)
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

    // MARK: - 工具栏扩展按钮与拼图收纳菜单

    var extensionToolbarItem: NSToolbarItem? {
        window.toolbar?.items.first { $0.itemIdentifier == Item.extensions }
    }

    var extensionToolbarButtons: [ExtensionActionButton] {
        extensionsToolbarContainer.buttons
    }

    var extensionPuzzleButton: ExtensionPuzzleButton? {
        extensionsToolbarContainer.showsPuzzleButton ? extensionsToolbarContainer.puzzleButton : nil
    }

    func extensionToolbarAnchorView(for recordID: UUID) -> NSView? {
        extensionsToolbarContainer.button(for: recordID)
    }

    func extensionToolbarFallbackAnchorView() -> NSView? {
        if extensionsToolbarContainer.showsPuzzleButton,
           extensionsToolbarContainer.puzzleButton.window != nil {
            return extensionsToolbarContainer.puzzleButton
        }
        return extensionsToolbarContainer.window != nil && !extensionsToolbarContainer.buttons.isEmpty
            ? extensionsToolbarContainer
            : nil
    }

    /// 构造当前环境拼图收纳菜单中的全部扩展条目（供界面弹窗与单元测试共用）。
    func extensionPuzzleMenuItems() -> [ExtensionPuzzleMenuItem] {
        guard #available(macOS 15.4, *),
              let runtime = session.extensionRuntime as? WebExtensionRuntime else {
            return []
        }
        let tab = session.extensionBridge?.tab(for: self)
        let recordsByID = Dictionary(
            uniqueKeysWithValues: ((try? session.workspace.extensionRecords()) ?? []).map { ($0.id, $0) }
        )
        var result: [ExtensionPuzzleMenuItem] = []

        for snapshot in runtime.snapshots() {
            let recordID = snapshot.id
            let context = runtime.context(for: recordID)
            let record = recordsByID[recordID]
            let action = context?.action(for: tab) ?? context?.action(for: nil)
            let icon = action?.icon(for: CGSize(width: 18, height: 18))
                ?? record.flatMap { Self.loadDiskExtensionIcon(for: $0, in: session.workspace) }
            let isPinned = session.isExtensionPinnedToToolbar(recordID)
            let hasFailure: Bool
            var diagnosticMessages: [String] = []
            if case .failed(let reason) = snapshot.state {
                hasFailure = true
                if !reason.isEmpty {
                    diagnosticMessages.append(L10n.text("加载失败：%@", reason))
                }
            } else {
                hasFailure = false
            }
            for message in snapshot.runtimeErrors where !message.isEmpty && !diagnosticMessages.contains(message) {
                diagnosticMessages.append(message)
            }
            let hasWarning = hasFailure || !snapshot.runtimeErrors.isEmpty
            let subtitle: String?
            if case .failed(let reason) = snapshot.state {
                subtitle = L10n.text("加载失败：%@", reason)
            } else if !snapshot.runtimeErrors.isEmpty {
                subtitle = L10n.text("有 %lld 项运行告警", snapshot.runtimeErrors.count)
            } else if !snapshot.hasAction {
                subtitle = L10n.text("后台运行（无工具栏图标）")
            } else if !isPinned {
                subtitle = L10n.text("已收纳")
            } else {
                subtitle = nil
            }

            result.append(
                ExtensionPuzzleMenuItem(
                    recordID: recordID,
                    name: snapshot.displayName,
                    icon: icon,
                    hasAction: snapshot.hasAction && context != nil,
                    isPinned: isPinned,
                    hasOptionsPage: snapshot.hasOptionsPage && context?.optionsPageURL != nil,
                    isActionEnabled: action?.isEnabled ?? true,
                    hasWarning: hasWarning,
                    subtitle: subtitle,
                    diagnosticMessages: diagnosticMessages,
                    onActivate: context.map { ctx in
                        { [weak self, weak ctx] in
                            guard let self, let ctx else { return }
                            let currentTab = self.session.extensionBridge?.tab(for: self)
                            ctx.performAction(for: currentTab)
                        }
                    },
                    onTogglePin: { [weak self] in
                        // `setExtensionPinnedToToolbar` 已触发 `refreshAllExtensionToolbars` -> `refreshExtensionsPuzzlePopoverIfShown`，此处不二次重建 Popover。
                        self?.session.setExtensionPinnedToToolbar(!isPinned, for: recordID)
                    },
                    onOpenOptions: { [weak self] in
                        self?.session.openExtensionOptionsPage(for: recordID, preferredHost: self)
                    }
                )
            )
        }
        return result
    }

    static func loadDiskExtensionIcon(for record: SafarierExtensionRecord, in workspace: SafarierWorkspace) -> NSImage? {
        let dir = workspace.extensionResourceDirectory(for: record)
        guard let iconURL = WebExtensionManifest.resolveBestIconURL(in: dir) else { return nil }
        return NSImage(contentsOf: iconURL)
    }

    /// 同步刷新本窗口工具栏中的扩展按钮、图标、徽标、拼图收纳入口与启用态；零扩展时隐藏工具栏项。
    func refreshExtensionToolbar() {
        guard let toolbar = window.toolbar else { return }
        guard #available(macOS 15.4, *),
              let runtime = session.extensionRuntime as? WebExtensionRuntime else {
            extensionsToolbarContainer.update(items: [])
            removeExtensionsToolbarItemIfPresent(from: toolbar)
            return
        }

        let snapshots = runtime.snapshots()
        let snapshotsByID = Dictionary(uniqueKeysWithValues: snapshots.map { ($0.id, $0) })
        let loaded = runtime.orderedLoadedContexts
        let hasAnyVisibleExtension = !loaded.isEmpty || snapshots.contains {
            if case .failed = $0.state { return true }
            return false
        }
        guard hasAnyVisibleExtension else {
            extensionsToolbarContainer.update(items: [])
            removeExtensionsToolbarItemIfPresent(from: toolbar)
            if let popover = extensionsPuzzlePopover, popover.isShown {
                popover.performClose(nil)
            }
            return
        }

        let hasRuntimeWarning = snapshots.contains { snapshot in
            if case .failed = snapshot.state { return true }
            return !snapshot.runtimeErrors.isEmpty
        }

        let tab = session.extensionBridge?.tab(for: self)
        let recordsByID = Dictionary(
            uniqueKeysWithValues: ((try? session.workspace.extensionRecords()) ?? []).map { ($0.id, $0) }
        )
        let descriptors: [ExtensionToolbarContainerView.ItemDescriptor] = loaded.compactMap { entry in
            let recordID = entry.id
            // 直接复用本次已取的 `snapshotsByID`，避免循环内重复调用 `runtime.snapshot(for:)` 反复运行错误脱敏正则。
            guard let snapshot = snapshotsByID[recordID],
                  snapshot.hasAction,
                  session.isExtensionPinnedToToolbar(recordID) else {
                return nil
            }
            let context = entry.context
            let record = recordsByID[recordID]
            let action = context.action(for: tab) ?? context.action(for: nil)
            let icon = action?.icon(for: CGSize(width: 18, height: 18))
                ?? record.flatMap { Self.loadDiskExtensionIcon(for: $0, in: session.workspace) }
            let actionLabel = action?.label.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let displayName = context.webExtension.displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let label = !actionLabel.isEmpty ? actionLabel : (!displayName.isEmpty ? displayName : (context.inspectionName ?? L10n.text("扩展")))
            let itemHasWarning: Bool
            if case .failed = snapshot.state {
                itemHasWarning = true
            } else {
                itemHasWarning = !snapshot.runtimeErrors.isEmpty
            }

            return ExtensionToolbarContainerView.ItemDescriptor(
                recordID: recordID,
                label: label,
                icon: icon,
                badgeText: action?.badgeText ?? "",
                isEnabled: action?.isEnabled ?? true,
                hasWarning: itemHasWarning,
                fallbackIconName: snapshot.displayName,
                onActivate: { [weak self, weak context] in
                    guard let self, let context else { return }
                    let currentTab = self.session.extensionBridge?.tab(for: self)
                    context.performAction(for: currentTab)
                },
                contextMenuProvider: { [weak self, weak context] in
                    self?.makeExtensionButtonContextMenu(
                        recordID: recordID,
                        context: context,
                        hasOptionsPage: context?.optionsPageURL != nil
                    ) ?? NSMenu()
                }
            )
        }

        extensionsToolbarContainer.update(
            items: descriptors,
            showPuzzleButton: true,
            hasWarning: hasRuntimeWarning,
            loadedCount: loaded.count,
            onTogglePuzzle: { [weak self] in self?.toggleExtensionsPuzzleMenu() }
        )
        if !toolbar.items.contains(where: { $0.itemIdentifier == Item.extensions }) {
            // 与原生 Safari 一致：扩展按钮紧贴地址栏左侧（在隐私报告与地址栏之间）。
            let insertIndex = toolbar.items.firstIndex(where: { $0.itemIdentifier == Item.address })
                ?? toolbar.items.firstIndex(where: { $0.itemIdentifier == Item.privacyReport }).map { $0 + 1 }
                ?? toolbar.items.count
            toolbar.insertItem(withItemIdentifier: Item.extensions, at: insertIndex)
        }
        refreshExtensionsPuzzlePopoverIfShown()
    }

    private func makeExtensionsPuzzlePopoverViewController(
        items: [ExtensionPuzzleMenuItem],
        expandedDiagnosticsIDs: Set<UUID> = []
    ) -> ExtensionPuzzlePopoverViewController {
        ExtensionPuzzlePopoverViewController(
            items: items,
            expandedDiagnosticsIDs: expandedDiagnosticsIDs,
            onManageExtensions: { [weak self] in self?.manageExtensions(nil) },
            onLoadExtension: { [weak self] in self?.loadExtension(nil) },
            onDismiss: { [weak self] in
                self?.extensionsPuzzlePopover?.performClose(nil)
                self?.extensionsPuzzlePopover = nil
            }
        )
    }

    func toggleExtensionsPuzzleMenu() {
        if let popover = extensionsPuzzlePopover, popover.isShown {
            popover.performClose(nil)
            extensionsPuzzlePopover = nil
            return
        }
        let items = extensionPuzzleMenuItems()
        guard !items.isEmpty else { return }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = makeExtensionsPuzzlePopoverViewController(items: items)
        let anchorView: NSView = extensionsToolbarContainer.puzzleButton.window != nil
            ? extensionsToolbarContainer.puzzleButton
            : addressBar
        popover.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: .maxY)
        extensionsPuzzlePopover = popover
    }

    private func refreshExtensionsPuzzlePopoverIfShown() {
        guard let popover = extensionsPuzzlePopover, popover.isShown else { return }
        let items = extensionPuzzleMenuItems()
        if items.isEmpty {
            popover.performClose(nil)
            extensionsPuzzlePopover = nil
            return
        }
        let previousExpanded = (popover.contentViewController as? ExtensionPuzzlePopoverViewController)?.expandedDiagnosticsIDs ?? []
        popover.contentViewController = makeExtensionsPuzzlePopoverViewController(
            items: items,
            expandedDiagnosticsIDs: previousExpanded
        )
    }

    private func removeExtensionsToolbarItemIfPresent(from toolbar: NSToolbar) {
        if let index = toolbar.items.firstIndex(where: { $0.itemIdentifier == Item.extensions }) {
            toolbar.removeItem(at: index)
        }
    }

    /// 构造扩展工具栏图标右键菜单：动态拼接扩展 `action.menuItems` 于顶部，再附固定切换、选项页、重载、停用与管理入口。
    @available(macOS 15.4, *)
    func makeExtensionButtonContextMenu(
        recordID: UUID,
        context: WKWebExtensionContext?,
        hasOptionsPage: Bool
    ) -> NSMenu {
        let menu = NSMenu()
        let tab = session.extensionBridge?.tab(for: self)
        let actionMenuItems = (context?.action(for: tab) ?? context?.action(for: nil))?.menuItems ?? []
        if !actionMenuItems.isEmpty {
            for item in actionMenuItems { menu.addItem(item) }
            menu.addItem(.separator())
        }

        let isPinned = session.isExtensionPinnedToToolbar(recordID)
        let pinItem = NSMenuItem(
            title: isPinned ? L10n.text("从工具栏取消固定") : L10n.text("固定到工具栏"),
            action: #selector(toggleExtensionPinnedFromMenu(_:)),
            keyEquivalent: ""
        )
        pinItem.target = self
        pinItem.representedObject = recordID
        menu.addItem(pinItem)

        if hasOptionsPage {
            let optionsItem = NSMenuItem(title: L10n.text("打开选项页"), action: #selector(openExtensionOptionsFromMenu(_:)), keyEquivalent: "")
            optionsItem.target = self
            optionsItem.representedObject = recordID
            menu.addItem(optionsItem)
        }

        let reloadItem = NSMenuItem(title: L10n.text("重新加载扩展"), action: #selector(reloadExtensionFromMenu(_:)), keyEquivalent: "")
        reloadItem.target = self
        reloadItem.representedObject = recordID
        menu.addItem(reloadItem)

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

    @objc private func toggleExtensionPinnedFromMenu(_ sender: NSMenuItem) {
        guard let recordID = sender.representedObject as? UUID else { return }
        session.setExtensionPinnedToToolbar(!session.isExtensionPinnedToToolbar(recordID), for: recordID)
    }

    @objc private func reloadExtensionFromMenu(_ sender: NSMenuItem) {
        guard let recordID = sender.representedObject as? UUID else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let record = try await self.session.reloadExtension(id: recordID)
                if let record,
                   let runtime = self.session.extensionRuntime,
                   case .failed(let reason) = runtime.states[recordID] {
                    self.presentExtensionMessage(L10n.text("重新加载扩展失败：%@（%@）", record.name, reason))
                }
            } catch {
                self.presentExtensionMessage(L10n.text("重新加载扩展失败：%@", DisplayText.describe(error)))
            }
        }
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
