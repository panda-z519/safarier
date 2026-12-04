import AppKit
import WebKit
import SafarierCore
import SafarierWebKit

/// 扩展动态权限申请的描述模型，便于界面展示与无头单测钩子拦截。
enum BrowserExtensionPermissionRequestKind: Equatable {
    case permissions([String])
    case urls([URL])
    case matchPatterns([String])
}

struct BrowserExtensionPermissionRequest: Equatable {
    let extensionName: String
    let kind: BrowserExtensionPermissionRequestKind
}

/// 浏览器会话与 `WKWebExtensionController` 之间的双向代理桥接器。
/// 负责：
/// 1. 维护稳定的窗口/标签包装对象；
/// 2. 在窗口/标签生命周期变化时向扩展控制器上报事件；
/// 3. 处理扩展发起的新建窗口、新建标签、打开选项页、Action Popup 展示与动态权限审批；
/// 4. 通过 `ExtensionNativeMessagingHandler` 列表分发原生消息与端口连接；
/// 5. 将扩展状态变更广播到全部浏览器窗口工具栏与扩展管理面板。
@MainActor
@available(macOS 15.4, *)
final class BrowserExtensionBridge: NSObject, WKWebExtensionControllerDelegate {
    weak var session: BrowserSession?
    weak var runtime: WebExtensionRuntime?

    /// 可注入的动态权限审批回调（单测或自动化场景使用，避免阻塞在模态 NSAlert 上）。
    var permissionPromptHandler: (@MainActor (BrowserExtensionPermissionRequest) -> Bool)?

    var tabsByControllerID: [ObjectIdentifier: BrowserExtensionTab] = [:]
    var windowByControllerID: [ObjectIdentifier: BrowserExtensionWindow] = [:]
    var trackedWindows: [BrowserExtensionWindow] = []
    private var lastFocusedWindowID: ObjectIdentifier?
    var lastActiveTabIDByWindow: [ObjectIdentifier: ObjectIdentifier] = [:]
    private var activePopover: NSPopover?
    var nativeMessagingHandlers: [any ExtensionNativeMessagingHandler]

    init(
        session: BrowserSession,
        runtime: WebExtensionRuntime,
        nativeMessagingHandlers: [any ExtensionNativeMessagingHandler]? = nil
    ) {
        self.session = session
        self.runtime = runtime
        self.nativeMessagingHandlers = nativeMessagingHandlers ?? [UserscriptsNativeMessagingAdapter(session: session)]
        super.init()
        runtime.setDelegate(self)
        runtime.onStateChange = { [weak self] in
            self?.handleRuntimeStateChange()
        }
    }

    deinit {
        activePopover = nil
    }

    /// 会话终止前主动关闭活动弹出框、清理原生消息处理器并解除运行时委托，防止退出阶段触发悬空回调。
    func shutdown() {
        if let popover = activePopover, popover.isShown {
            popover.performClose(nil)
        }
        activePopover = nil
        for handler in nativeMessagingHandlers {
            handler.shutdown()
        }
        if let runtime {
            for id in runtime.loadedRecordIDs() {
                runtime.unload(id)
            }
            runtime.setDelegate(nil)
            runtime.onStateChange = nil
        }
        tabsByControllerID.removeAll()
        windowByControllerID.removeAll()
        trackedWindows.removeAll()
        lastActiveTabIDByWindow.removeAll()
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
        controller.refreshExtensionToolbar()
    }

    func didFocusController(_ controller: BrowserWindowController) {
        // 仅对已登记且仍存活的控制器上报焦点，避免窗口构造或关闭阶段乱序触发产生孤儿对象。
        let id = ObjectIdentifier(controller)
        guard session?.openControllers.contains(where: { $0 === controller }) == true,
              windowByControllerID[id] != nil || tabsByControllerID[id] != nil else {
            return
        }
        reconcileWindows()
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
        reconcileWindows()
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
        if let popover = activePopover, popover.isShown {
            popover.performClose(nil)
            activePopover = nil
        }
        let id = ObjectIdentifier(controller)
        let extTab = tabsByControllerID.removeValue(forKey: id)
        let extWindow = windowByControllerID.removeValue(forKey: id)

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
    }

    // MARK: - 扩展运行状态与交互辅助

    func handleRuntimeStateChange() {
        guard let session else { return }
        for controller in session.openControllers {
            controller.refreshExtensionToolbar()
            controller.extensionsSheet?.reloadFromExternalChange()
        }
    }

    @discardableResult
    func openOptionsPage(for recordID: UUID, preferredHost: BrowserWindowController? = nil) -> BrowserWindowController? {
        guard let context = runtime?.context(for: recordID),
              let optionsURL = context.optionsPageURL else { return nil }
        return openExtensionPage(url: optionsURL, context: context, preferredHost: preferredHost, background: false)
    }

    @discardableResult
    func openTabForExtension(
        in host: BrowserWindowController?,
        url: URL?,
        background: Bool
    ) -> BrowserWindowController? {
        if let url, let extContext = runtime?.controller.extensionContext(for: url) {
            return openExtensionPage(url: url, context: extContext, preferredHost: host, background: background)
        }
        guard let session else { return nil }
        return session.openTab(in: host, url: url, background: background)
    }

    @discardableResult
    private func openExtensionPage(
        url: URL,
        context: WKWebExtensionContext,
        preferredHost: BrowserWindowController?,
        background: Bool
    ) -> BrowserWindowController? {
        guard let session else { return nil }
        let host = preferredHost ?? session.frontmostController
        let customConfig = context.webViewConfiguration
        return session.openTab(in: host, url: url, configuration: customConfig, isPopup: false, alignPopup: false, background: background)
    }

    // MARK: - WKWebExtensionControllerDelegate

    func webExtensionController(
        _ controller: WKWebExtensionController,
        openWindowsFor extensionContext: WKWebExtensionContext
    ) -> [any WKWebExtensionWindow] {
        orderedOpenWindows()
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        focusedWindowFor extensionContext: WKWebExtensionContext
    ) -> (any WKWebExtensionWindow)? {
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
        let requestedFrame = configuration.frame
        let contentSize: NSSize?
        if requestedFrame.size.width.isFinite, requestedFrame.size.width > 0,
           requestedFrame.size.height.isFinite, requestedFrame.size.height > 0 {
            contentSize = NSSize(width: requestedFrame.size.width, height: requestedFrame.size.height)
        } else {
            contentSize = nil
        }

        let urls = configuration.tabURLs
        let firstURL = urls.first
        let firstExtContext = firstURL.flatMap { controller.extensionContext(for: $0) }
        let firstController: BrowserWindowController
        if let firstURL, let firstExtContext {
            firstController = session.openWindow(
                url: firstURL,
                configuration: firstExtContext.webViewConfiguration,
                contentSize: contentSize,
                isPopup: configuration.windowType == .popup,
                alignPopup: false,
                background: !configuration.shouldBeFocused
            )
        } else {
            firstController = session.openWindow(
                url: firstURL,
                contentSize: contentSize,
                isPopup: configuration.windowType == .popup,
                background: !configuration.shouldBeFocused
            )
        }

        if requestedFrame.origin.x.isFinite, requestedFrame.origin.y.isFinite {
            var frame = firstController.window.frame
            frame.origin = requestedFrame.origin
            firstController.window.setFrame(frame, display: true)
        }

        var anchor = firstController
        for extraURL in urls.dropFirst() {
            if let opened = openTabForExtension(in: anchor, url: extraURL, background: true) {
                anchor = opened
            }
        }

        completionHandler(window(for: firstController), nil)
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        openNewTabUsing configuration: WKWebExtension.TabConfiguration,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping ((any WKWebExtensionTab)?, Error?) -> Void
    ) {
        guard let session else {
            completionHandler(nil, nil)
            return
        }
        let host: BrowserWindowController?
        if let targetWindow = configuration.window as? BrowserExtensionWindow {
            host = targetWindow.activeController ?? targetWindow.liveControllers.last
        } else if let parentTab = configuration.parentTab as? BrowserExtensionTab {
            host = parentTab.controller
        } else {
            host = session.frontmostController
        }
        guard let opened = openTabForExtension(
            in: host,
            url: configuration.url,
            background: !configuration.shouldBeActive
        ) else {
            completionHandler(nil, nil)
            return
        }
        completionHandler(tab(for: opened), nil)
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        openOptionsPageFor extensionContext: WKWebExtensionContext,
        completionHandler: @escaping (Error?) -> Void
    ) {
        guard let optionsURL = extensionContext.optionsPageURL else {
            completionHandler(nil)
            return
        }
        _ = openExtensionPage(url: optionsURL, context: extensionContext, preferredHost: nil, background: false)
        completionHandler(nil)
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        didUpdate action: WKWebExtension.Action,
        forExtensionContext context: WKWebExtensionContext
    ) {
        guard let session else { return }
        for windowController in session.openControllers {
            windowController.refreshExtensionToolbar()
        }
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        presentActionPopup action: WKWebExtension.Action,
        for context: WKWebExtensionContext,
        completionHandler: @escaping (Error?) -> Void
    ) {
        guard let session else {
            completionHandler(nil)
            return
        }
        let targetController = (action.associatedTab as? BrowserExtensionTab)?.controller ?? session.frontmostController
        guard let targetController else {
            completionHandler(nil)
            return
        }

        action.popupWebView?.isInspectable = session.inspectable
        guard let popover = action.popupPopover else {
            completionHandler(nil)
            return
        }

        if let previous = activePopover, previous !== popover, previous.isShown {
            previous.performClose(nil)
        }
        activePopover = popover

        let recordID = runtime?.recordID(for: context)
        if let recordID,
           let anchorButton = targetController.extensionToolbarAnchorView(for: recordID),
           anchorButton.window != nil, !anchorButton.isHidden {
            popover.show(relativeTo: anchorButton.bounds, of: anchorButton, preferredEdge: .maxY)
        } else if let container = targetController.extensionToolbarFallbackAnchorView(),
                  container.window != nil, !container.isHidden {
            popover.show(relativeTo: container.bounds, of: container, preferredEdge: .maxY)
        } else if let contentView = targetController.window.contentView {
            let anchorRect = NSRect(
                x: max(0, contentView.bounds.maxX - 40),
                y: max(0, contentView.bounds.maxY - 8),
                width: 28,
                height: 8
            )
            popover.show(relativeTo: anchorRect, of: contentView, preferredEdge: .maxY)
        }
        completionHandler(nil)
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        promptForPermissions permissions: Set<WKWebExtension.Permission>,
        in tab: (any WKWebExtensionTab)?,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping (Set<WKWebExtension.Permission>, Date?) -> Void
    ) {
        promptForPermissionSet(
            permissions,
            kind: .permissions(permissions.map(\.rawValue).sorted()),
            in: tab,
            for: extensionContext,
            completionHandler: completionHandler
        )
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        promptForPermissionToAccess urls: Set<URL>,
        in tab: (any WKWebExtensionTab)?,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping (Set<URL>, Date?) -> Void
    ) {
        promptForPermissionSet(
            urls,
            kind: .urls(urls.sorted { $0.absoluteString < $1.absoluteString }),
            in: tab,
            for: extensionContext,
            completionHandler: completionHandler
        )
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        promptForPermissionMatchPatterns matchPatterns: Set<WKWebExtension.MatchPattern>,
        in tab: (any WKWebExtensionTab)?,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping (Set<WKWebExtension.MatchPattern>, Date?) -> Void
    ) {
        promptForPermissionSet(
            matchPatterns,
            kind: .matchPatterns(matchPatterns.map(\.string).sorted()),
            in: tab,
            for: extensionContext,
            completionHandler: completionHandler
        )
    }

    // MARK: - 权限弹窗公共辅助

    private func promptForPermissionSet<Item>(
        _ items: Set<Item>,
        kind: BrowserExtensionPermissionRequestKind,
        in tab: (any WKWebExtensionTab)?,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping (Set<Item>, Date?) -> Void
    ) {
        let request = BrowserExtensionPermissionRequest(
            extensionName: extensionContext.safarierDisplayName,
            kind: kind
        )
        let targetWindow = (tab as? BrowserExtensionTab)?.controller?.window ?? session?.frontmostController?.window
        promptPermission(request: request, attachedTo: targetWindow) { granted in
            completionHandler(granted ? items : [], nil)
        }
    }

    private func promptPermission(
        request: BrowserExtensionPermissionRequest,
        attachedTo window: NSWindow?,
        completion: @escaping (Bool) -> Void
    ) {
        if let handler = permissionPromptHandler {
            completion(handler(request))
            return
        }
        let alert = makePermissionAlert(for: request)
        if let window, window.attachedSheet == nil {
            alert.beginSheetModal(for: window) { response in
                completion(response == .alertFirstButtonReturn)
            }
        } else {
            completion(alert.runModal() == .alertFirstButtonReturn)
        }
    }

    func makePermissionAlert(for request: BrowserExtensionPermissionRequest) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = L10n.text("扩展「%@」请求额外权限", request.extensionName)
        switch request.kind {
        case .permissions(let list):
            let items = list.map { "• \($0)" }.joined(separator: "\n")
            alert.informativeText = L10n.text("此扩展请求获得以下权限：\n%@", items)
        case .urls(let urls):
            let items = urls.map { "• \($0.host ?? $0.absoluteString)" }.joined(separator: "\n")
            alert.informativeText = L10n.text("此扩展请求访问以下网站：\n%@", items)
        case .matchPatterns(let patterns):
            let items = patterns.map { "• \($0)" }.joined(separator: "\n")
            alert.informativeText = L10n.text("此扩展请求访问以下网址规则：\n%@", items)
        }
        alert.addButton(withTitle: L10n.text("允许"))
        alert.addButton(withTitle: L10n.text("拒绝")).keyEquivalent = "\u{1b}"
        return alert
    }
}
