import AppKit
import WebKit
import SafarierCore
import SafarierWebKit

/// 浏览器会话与 `WKWebExtensionController` 之间的双向代理桥接器。
/// 负责：
/// 1. 维护稳定的窗口/标签包装对象；
/// 2. 在窗口/标签生命周期变化时向扩展控制器上报事件；
/// 3. 协调扩展发起的新建窗口、新建标签、打开选项页，并将 Action Popup 与动态权限审批委派给专用子控制器；
/// 4. 通过 `ExtensionNativeMessagingHandler` 列表分发原生消息与端口连接；
/// 5. 将扩展状态变更广播到全部浏览器窗口工具栏与扩展管理面板。
@MainActor
@available(macOS 15.4, *)
final class BrowserExtensionBridge: NSObject, WKWebExtensionControllerDelegate {
    weak var session: BrowserSession?
    weak var runtime: WebExtensionRuntime?

    let popupController = BrowserExtensionPopupController()
    let permissionPrompter = BrowserExtensionPermissionPrompter()

    /// 可注入的动态权限审批回调（单测或自动化场景使用，避免阻塞在模态 NSAlert 上）。
    var permissionPromptHandler: (@MainActor (BrowserExtensionPermissionRequest) -> Bool)? {
        get { permissionPrompter.permissionPromptHandler }
        set { permissionPrompter.permissionPromptHandler = newValue }
    }

    /// 细粒度动态权限审批回调（支持返回「仅本次允许（带有效期）/ 始终允许 / 拒绝」）。
    var permissionDecisionHandler: (@MainActor (BrowserExtensionPermissionRequest) -> BrowserExtensionPermissionDecision)? {
        get { permissionPrompter.permissionDecisionHandler }
        set { permissionPrompter.permissionDecisionHandler = newValue }
    }

    var activePopover: NSPopover? { popupController.activePopover }
    var activePopupDelegate: ExtensionPopupWebViewDelegate? { popupController.activePopupDelegate }
    var activePopoverHostController: BrowserWindowController? { popupController.activePopoverHostController }
    var popoverRetainer: PopoverBehaviorRetainer { popupController.popoverRetainer }

    struct TabCreateDedupeKey: Hashable {
        let extensionContextID: ObjectIdentifier
        let windowID: ObjectIdentifier?
        let url: URL
        let shouldBeActive: Bool
    }

    struct RecentTabCreateEntry {
        let timestamp: Date
        weak var controller: BrowserWindowController?
    }

    var tabsByControllerID: [ObjectIdentifier: BrowserExtensionTab] = [:]
    var windowByControllerID: [ObjectIdentifier: BrowserExtensionWindow] = [:]
    var trackedWindows: [BrowserExtensionWindow] = []
    private var lastFocusedWindowID: ObjectIdentifier?
    var lastActiveTabIDByWindow: [ObjectIdentifier: ObjectIdentifier] = [:]
    var lastKnownTabPlacement: [ObjectIdentifier: (window: BrowserExtensionWindow, index: Int)] = [:]
    /// 短窗口防重记录：合并 Service Worker 重启期间 WebKit 重放的相同 `tabs.create` 请求。
    var recentTabCreateRequests: [TabCreateDedupeKey: RecentTabCreateEntry] = [:]
    var duplicateTabCreateWindow: TimeInterval = 5
    var nativeMessagingHandlers: [any ExtensionNativeMessagingHandler]
    /// 当前正在展示的扩展 Action Popup 所属扩展记录 ID，用于扩展卸载/重载时精准关闭失效弹窗。
    private(set) var activePopupRecordID: UUID?

    init(
        session: BrowserSession,
        runtime: WebExtensionRuntime,
        nativeMessagingHandlers: [any ExtensionNativeMessagingHandler]? = nil
    ) {
        self.session = session
        self.runtime = runtime
        self.nativeMessagingHandlers = nativeMessagingHandlers ?? [UserscriptsNativeMessagingAdapter(session: session, runtime: runtime)]
        super.init()
        popupController.bridge = self
        runtime.setDelegate(self)
        runtime.onStateChange = { [weak self] in
            self?.handleRuntimeStateChange()
        }
    }

    /// 按特定 `NSPopover` 实例引用计数保活 `behavior`，供 Popup 弹窗与动态权限审批面板共用。
    func retainPopoverBehavior(for popover: NSPopover, requireShown: Bool = true) -> (@MainActor () -> Void) {
        popupController.retainPopoverBehavior(for: popover, requireShown: requireShown)
    }

    /// 当指定扩展被停用、卸载或热重载时，主动关闭该扩展正在显示的 Action Popup 弹窗。
    func closeActivePopupIfOwned(by recordID: UUID) {
        guard activePopupRecordID == recordID else { return }
        activePopupRecordID = nil
        popupController.shutdown()
    }

    /// 会话终止前主动关闭活动弹出框、清理权限面板与原生消息处理器并关停扩展运行时，防止退出阶段触发悬空回调或异步回写。
    func shutdown() {
        activePopupRecordID = nil
        permissionPrompter.shutdown()
        popupController.shutdown()
        for handler in nativeMessagingHandlers {
            handler.shutdown()
        }
        runtime?.shutdown()
        tabsByControllerID.removeAll()
        windowByControllerID.removeAll()
        trackedWindows.removeAll()
        lastActiveTabIDByWindow.removeAll()
        lastKnownTabPlacement.removeAll()
        recentTabCreateRequests.removeAll()
        lastFocusedWindowID = nil
    }

    // MARK: - 生命周期事件同步

    func didOpenWindow(_ controller: BrowserWindowController) {
        let id = ObjectIdentifier(controller)
        let extWindow: BrowserExtensionWindow
        let isNewWindow: Bool
        if let existing = windowByControllerID[id] {
            extWindow = existing
            extWindow.tabGroup = effectiveTabGroup(for: controller)
            isNewWindow = false
        } else {
            let created = BrowserExtensionWindow(bridge: self, tabGroup: effectiveTabGroup(for: controller))
            windowByControllerID[id] = created
            trackedWindows.append(created)
            extWindow = created
            isNewWindow = true
        }
        let isNewTab = tabsByControllerID[id] == nil
        let extTab = tab(for: controller)
        lastActiveTabIDByWindow[ObjectIdentifier(extWindow)] = ObjectIdentifier(extTab)

        if isNewWindow {
            runtime?.controller.didOpenWindow(extWindow)
        }
        if isNewTab {
            runtime?.controller.didOpenTab(extTab)
        }
        if controller.window.isKeyWindow {
            notifyWindowFocused(extWindow)
        }
        recordCurrentTabPlacements()
        controller.refreshExtensionToolbar()
    }

    func didOpenTab(_ controller: BrowserWindowController, inWindowOf host: BrowserWindowController, active: Bool) {
        let extWindow = window(for: host)
        extWindow.tabGroup = effectiveTabGroup(for: host) ?? effectiveTabGroup(for: controller)
        let id = ObjectIdentifier(controller)
        windowByControllerID[id] = extWindow
        let previousActive = activeTabRecord(for: extWindow)
        let isNewTab = tabsByControllerID[id] == nil
        let extTab = tab(for: controller)

        if isNewTab {
            runtime?.controller.didOpenTab(extTab)
        }
        if active {
            notifyTabActivated(extTab, in: extWindow, previous: previousActive)
        }
        recordCurrentTabPlacements()
        controller.refreshExtensionToolbar()
    }

    func didFocusController(_ controller: BrowserWindowController) {
        // 仅对已登记且仍存活的控制器上报焦点，避免窗口构造或关闭阶段乱序触发产生孤儿对象。
        let id = ObjectIdentifier(controller)
        guard session?.openControllers.contains(where: { $0 === controller }) == true,
              windowByControllerID[id] != nil || tabsByControllerID[id] != nil else {
            return
        }
        reconcileWindows(emitMoveEvents: true)
        let extWindow = window(for: controller)
        let extTab = tab(for: controller)
        notifyWindowFocused(extWindow)
        let previous = activeTabRecord(for: extWindow)
        if previous !== extTab {
            notifyTabActivated(extTab, in: extWindow, previous: previous)
        }
        controller.refreshExtensionToolbar()
    }

    func activateTab(_ controller: BrowserWindowController) {
        reconcileWindows(emitMoveEvents: true)
        let extWindow = window(for: controller)
        let previous = activeTabRecord(for: extWindow)
        controller.window.tabGroup?.selectedWindow = controller.window
        controller.window.makeKeyAndOrderFront(nil)
        controller.loadDeferredIfNeeded()
        notifyWindowFocused(extWindow)
        let extTab = tab(for: controller)
        notifyTabActivated(extTab, in: extWindow, previous: previous)
        controller.refreshExtensionToolbar()
    }

    func notifyWindowFocused(_ extWindow: BrowserExtensionWindow) {
        let winID = ObjectIdentifier(extWindow)
        guard lastFocusedWindowID != winID else { return }
        lastFocusedWindowID = winID
        runtime?.controller.didFocusWindow(extWindow)
    }

    private func activeTabRecord(for extWindow: BrowserExtensionWindow) -> BrowserExtensionTab? {
        guard let lastID = lastActiveTabIDByWindow[ObjectIdentifier(extWindow)] else { return nil }
        return tabsByControllerID.values.first { ObjectIdentifier($0) == lastID }
    }

    private func notifyTabActivated(
        _ activated: BrowserExtensionTab,
        in extWindow: BrowserExtensionWindow,
        previous: BrowserExtensionTab?
    ) {
        let winID = ObjectIdentifier(extWindow)
        let tabID = ObjectIdentifier(activated)
        guard lastActiveTabIDByWindow[winID] != tabID else { return }
        // 切到新激活标签时清理同窗标签的显式多选标记。
        for member in controllers(in: extWindow) {
            tabsByControllerID[ObjectIdentifier(member)]?.clearExplicitSelection()
        }
        lastActiveTabIDByWindow[winID] = tabID
        let prev = previous === activated ? nil : previous
        runtime?.controller.didActivateTab(activated, previousActiveTab: prev)
    }

    func didChangeTabProperties(
        _ properties: WKWebExtension.TabChangedProperties,
        for controller: BrowserWindowController
    ) {
        guard properties != [],
              let extTab = tabsByControllerID[ObjectIdentifier(controller)] else { return }
        runtime?.controller.didChangeTabProperties(properties, for: extTab)
    }

    func willCloseController(_ controller: BrowserWindowController, batchWindowClosing: Bool) {
        // 仅在关闭的是当前活动 Popover 所属宿主窗口时关闭该 Popover，绝不误杀其他窗口弹窗。
        popupController.closeIfHosted(by: controller)

        let id = ObjectIdentifier(controller)
        let extTab = tabsByControllerID.removeValue(forKey: id)
        let extWindow = windowByControllerID.removeValue(forKey: id)
        lastKnownTabPlacement.removeValue(forKey: id)
        recentTabCreateRequests = recentTabCreateRequests.filter {
            $0.value.controller != nil && $0.value.controller !== controller
        }

        let remainingInWindow: [BrowserWindowController]
        if let extWindow, let session {
            remainingInWindow = session.openControllers.filter {
                $0 !== controller && windowByControllerID[ObjectIdentifier($0)] === extWindow
            }
        } else {
            remainingInWindow = []
        }

        let windowIsClosing = batchWindowClosing || remainingInWindow.isEmpty
        if let extTab {
            runtime?.controller.didCloseTab(extTab, windowIsClosing: windowIsClosing)
        }
        if let extWindow, remainingInWindow.isEmpty {
            trackedWindows.removeAll { $0 === extWindow }
            let winID = ObjectIdentifier(extWindow)
            lastActiveTabIDByWindow.removeValue(forKey: winID)
            if lastFocusedWindowID == winID {
                lastFocusedWindowID = nil
            }
            runtime?.controller.didCloseWindow(extWindow)
        } else if let extWindow, let nextActive = extWindow.activeController {
            let nextTab = tab(for: nextActive)
            notifyTabActivated(nextTab, in: extWindow, previous: extTab)
        }
        recordCurrentTabPlacements()
    }

    // MARK: - 扩展运行状态与交互辅助

    func handleRuntimeStateChange() {
        session?.refreshAllExtensionToolbars(includeSheets: true)
    }

    @discardableResult
    func openOptionsPage(for recordID: UUID, preferredHost: BrowserWindowController? = nil) -> BrowserWindowController? {
        guard let context = runtime?.context(for: recordID),
              let optionsURL = context.optionsPageURL else { return nil }
        return openExtensionPage(url: optionsURL, context: context, preferredHost: preferredHost, background: false)
    }

    /// 扩展尝试导航、新建标签或新建窗口访问被拦截的本机/局域网地址时返回的统一错误。
    static let localNetworkBlockedError = NSError(
        domain: "SafarierWebExtensions",
        code: 2,
        userInfo: [NSLocalizedDescriptionKey: "Local network addresses are blocked in this environment."]
    )

    /// 扩展尝试导航、新建标签或新建窗口访问受限协议（`file://`、`data:`、`javascript:`）时返回的统一错误。
    static let blockedSchemeError = NSError(
        domain: "SafarierWebExtensions",
        code: 3,
        userInfo: [NSLocalizedDescriptionKey: "Extensions are not allowed to navigate to file://, data:, or javascript: URLs."]
    )

    /// 扩展严禁通过标签或窗口导航 API 打开本地文件（`file://`）、内联数据页（`data:`）或脚本伪协议（`javascript:`）。
    static func isBlockedExtensionScheme(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "file" || scheme == "data" || scheme == "javascript"
    }

    /// 预检扩展发起的目标 URL 是否应被拦截（无条件拦截 `file://`、`data:` 与 `javascript:`，并按环境策略拦截本地网络地址）。
    func extensionNavigationBlockError(for url: URL?) -> NSError? {
        guard let url else { return nil }
        if Self.isBlockedExtensionScheme(url) {
            return Self.blockedSchemeError
        }
        if let session, session.blocksLocalNetwork,
           !LocalNetworkGuard.allowsTopLevelNavigation(to: url, from: nil, browserInitiated: false, revisitsHistory: false) {
            return Self.localNetworkBlockedError
        }
        return nil
    }

    /// 预检扩展发起的目标 URL 是否应被拦截（阻止在建窗/建标签之前，避免残留空白窗口或标签）。
    func blocksExtensionNavigation(to url: URL?) -> Bool {
        extensionNavigationBlockError(for: url) != nil
    }

    @discardableResult
    func openTabForExtension(
        in host: BrowserWindowController?,
        url: URL?,
        background: Bool
    ) -> BrowserWindowController? {
        if let blockError = extensionNavigationBlockError(for: url) {
            if blockError === Self.localNetworkBlockedError {
                FileHandle.standardError.write(Data(LocalNetworkGuard.blockedNavigationLog.utf8))
            }
            return nil
        }
        if let url, let extContext = runtime?.controller.extensionContext(for: url) {
            return openExtensionPage(url: url, context: extContext, preferredHost: host, background: background)
        }
        guard let session else { return nil }
        return session.openTab(in: host, url: url, background: background, initiator: .content(source: nil))
    }

    @discardableResult
    func openExtensionPage(
        url: URL,
        context: WKWebExtensionContext,
        preferredHost: BrowserWindowController?,
        background: Bool
    ) -> BrowserWindowController? {
        guard let session else { return nil }
        let host = preferredHost ?? session.frontmostController
        let source: BrowserSession.WebViewContentSource = context.webViewConfiguration.map {
            .extensionPage($0, contextID: context.uniqueIdentifier)
        } ?? .standard(url)
        return session.openTab(
            in: host,
            source: source,
            url: url,
            isPopup: false,
            background: background
        )
    }

    // MARK: - WKWebExtensionControllerDelegate

    func webExtensionController(_ controller: WKWebExtensionController, openWindowsFor extensionContext: WKWebExtensionContext) -> [any WKWebExtensionWindow] {
        orderedOpenWindows()
    }

    func webExtensionController(_ controller: WKWebExtensionController, focusedWindowFor extensionContext: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
        focusedWindow()
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        openNewWindowUsing configuration: WKWebExtension.WindowConfiguration,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping ((any WKWebExtensionWindow)?, Error?) -> Void
    ) {
        guard let session else {
            completionHandler(nil, nil)
            return
        }
        let urls = configuration.tabURLs
        if let blockError = urls.lazy.compactMap({ self.extensionNavigationBlockError(for: $0) }).first {
            if blockError === Self.localNetworkBlockedError {
                FileHandle.standardError.write(Data(LocalNetworkGuard.blockedWindowLog.utf8))
            }
            completionHandler(nil, blockError)
            return
        }
        let requestedFrame = configuration.frame
        let contentSize: NSSize? = (requestedFrame.size.width.isFinite && requestedFrame.size.width > 0
            && requestedFrame.size.height.isFinite && requestedFrame.size.height > 0)
            ? NSSize(width: requestedFrame.size.width, height: requestedFrame.size.height)
            : nil

        // 支持将已有标签迁入新建独立窗口（如 browser.windows.create({ tabId })），并在迁移完成后上报 didMoveTab。
        let movableTabs: [(extTab: BrowserExtensionTab, controller: BrowserWindowController, oldWindow: BrowserExtensionWindow, oldIndex: Int)] = configuration.tabs.compactMap { rawTab in
            guard let extTab = rawTab as? BrowserExtensionTab,
                  let tabController = extTab.controller,
                  session.openControllers.contains(where: { $0 === tabController }) else {
                return nil
            }
            return (extTab, tabController, window(for: tabController), indexOfTab(for: tabController))
        }

        if let firstMoved = movableTabs.first {
            let movedIDs = Set(movableTabs.map { ObjectIdentifier($0.controller) })
            var stayingByOldWindowID: [ObjectIdentifier: [BrowserWindowController]] = [:]
            for moved in movableTabs {
                let winID = ObjectIdentifier(moved.oldWindow)
                if stayingByOldWindowID[winID] == nil {
                    stayingByOldWindowID[winID] = controllers(in: moved.oldWindow).filter { !movedIDs.contains(ObjectIdentifier($0)) }
                }
            }

            let firstController = firstMoved.controller
            if (firstController.window.tabbedWindows?.count ?? 0) > 1 {
                firstController.window.moveTabToNewWindow(nil)
            }
            if let contentSize { firstController.window.setContentSize(contentSize) }
            applyRequestedOrigin(requestedFrame.origin, to: firstController.window)
            if configuration.shouldBeFocused { firstController.window.makeKeyAndOrderFront(nil) } else { firstController.window.orderBack(nil) }

            var anchor = firstController
            for moved in movableTabs.dropFirst() where moved.controller.window !== anchor.window {
                if (moved.controller.window.tabbedWindows?.count ?? 0) > 1 { moved.controller.window.moveTabToNewWindow(nil) }
                anchor.window.addTabbedWindow(moved.controller.window, ordered: .above)
                session.syncTabGroupMembers(for: anchor.window)
                anchor = moved.controller
            }
            session.syncTabGroupMembers(for: firstController.window)

            // 同步留守原窗口的 tabGroup 状态，并解除“原窗口仍有留守成员”的被迁出标签旧窗口映射，
            // 确保原窗口对象稳定保留给留守成员，迁出组分配全新窗口而不发生窗口身份反转。
            var existingWindowIDs = Set(trackedWindows.map(ObjectIdentifier.init))
            for stayingMembers in stayingByOldWindowID.values {
                for staying in stayingMembers {
                    session.syncTabGroupMembers(for: staying.window)
                }
            }
            for moved in movableTabs {
                if !(stayingByOldWindowID[ObjectIdentifier(moved.oldWindow)]?.isEmpty ?? true) {
                    windowByControllerID.removeValue(forKey: ObjectIdentifier(moved.controller))
                }
            }

            reconcileWindows(emitMoveEvents: false)
            let newExtWindow = window(for: firstController)
            if !existingWindowIDs.contains(ObjectIdentifier(newExtWindow)) {
                existingWindowIDs.insert(ObjectIdentifier(newExtWindow))
                runtime?.controller.didOpenWindow(newExtWindow)
            }
            appendExtraExtensionTabs(configuration.tabURLs, after: anchor)
            reconcileWindows(emitMoveEvents: false)

            for moved in movableTabs where moved.oldIndex != NSNotFound {
                let currentIndex = indexOfTab(for: moved.controller)
                if moved.oldWindow !== newExtWindow || moved.oldIndex != currentIndex {
                    runtime?.controller.didMoveTab(moved.extTab, from: moved.oldIndex, in: moved.oldWindow)
                }
            }
            recordCurrentTabPlacements()
            applyWindowState(configuration.windowState, to: newExtWindow, for: extensionContext) { completionHandler(newExtWindow, nil) }
            return
        }

        let firstURL = urls.first
        let firstController: BrowserWindowController
        if let firstURL, let firstExtContext = controller.extensionContext(for: firstURL),
           let extConfig = firstExtContext.webViewConfiguration {
            firstController = session.openWindow(
                source: .extensionPage(extConfig, contextID: firstExtContext.uniqueIdentifier),
                url: firstURL,
                contentSize: contentSize,
                isPopup: configuration.windowType == .popup,
                background: !configuration.shouldBeFocused
            )
        } else {
            firstController = session.openWindow(
                url: firstURL,
                contentSize: contentSize,
                isPopup: configuration.windowType == .popup,
                background: !configuration.shouldBeFocused,
                initiator: .content(source: nil)
            )
        }
        applyRequestedOrigin(requestedFrame.origin, to: firstController.window)
        appendExtraExtensionTabs(Array(urls.dropFirst()), after: firstController)

        let createdWindow = window(for: firstController)
        applyWindowState(configuration.windowState, to: createdWindow, for: extensionContext) { completionHandler(createdWindow, nil) }
    }

    private func applyRequestedOrigin(_ origin: NSPoint, to window: NSWindow) {
        guard origin.x.isFinite, origin.y.isFinite else { return }
        var frame = window.frame
        frame.origin = origin
        window.setFrame(frame, display: true)
    }

    private func appendExtraExtensionTabs(_ urls: [URL], after initialAnchor: BrowserWindowController) {
        var anchor = initialAnchor
        for extraURL in urls {
            if let opened = openTabForExtension(in: anchor, url: extraURL, background: true) {
                anchor = opened
            }
        }
    }

    private func applyWindowState(_ state: WKWebExtension.WindowState, to extWindow: BrowserExtensionWindow, for extensionContext: WKWebExtensionContext, completion: @escaping () -> Void) {
        guard state != .normal else { completion(); return }
        extWindow.setWindowState(state, for: extensionContext) { _ in completion() }
    }

    func webExtensionController(_ controller: WKWebExtensionController, openOptionsPageFor extensionContext: WKWebExtensionContext, completionHandler: @escaping (Error?) -> Void) {
        if let optionsURL = extensionContext.optionsPageURL {
            _ = openExtensionPage(url: optionsURL, context: extensionContext, preferredHost: nil, background: false)
        }
        completionHandler(nil)
    }

    func webExtensionController(_ controller: WKWebExtensionController, didUpdate action: WKWebExtension.Action, forExtensionContext context: WKWebExtensionContext) {
        session?.refreshAllExtensionToolbars(includeSheets: false)
    }

    func webExtensionController(_ controller: WKWebExtensionController, presentActionPopup action: WKWebExtension.Action, for context: WKWebExtensionContext, completionHandler: @escaping (Error?) -> Void) {
        if let session {
            activePopupRecordID = runtime?.recordID(for: context) ?? UUID(uuidString: context.uniqueIdentifier)
            popupController.presentActionPopup(action, for: context, session: session)
        }
        completionHandler(nil)
    }
}
