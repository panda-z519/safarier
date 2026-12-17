import AppKit
import WebKit
import SafarierCore
import SafarierWebKit

/// 按特定 `NSPopover` 实例引用计数保活其 `behavior`：
/// 首次保活记录原始 `behavior` 并切换为 `.applicationDefined`；嵌套保活仅递增引用计数；
/// 仅当该实例的 `holdCount` 归零时恢复该特定 `popover` 的原始 `behavior`，防止嵌套释放时错改或永久锁死为 `.applicationDefined`。
@MainActor
final class PopoverBehaviorRetainer {
    private final class WeakBox {
        weak var popover: NSPopover?
        init(_ popover: NSPopover) { self.popover = popover }
    }

    private struct RetentionRecord {
        let popoverBox: WeakBox
        let originalBehavior: NSPopover.Behavior
        var holdCount: Int
    }

    private var records: [ObjectIdentifier: RetentionRecord] = [:]

    /// 为指定 `popover` 申请一次保活，返回幂等的单次释放闭包。
    func acquire(for popover: NSPopover, requireShown: Bool = true) -> (@MainActor () -> Void) {
        if requireShown && !popover.isShown { return {} }
        let id = ObjectIdentifier(popover)
        if var existing = records[id], existing.popoverBox.popover === popover {
            existing.holdCount += 1
            records[id] = existing
        } else {
            let originalBehavior = popover.behavior
            popover.behavior = .applicationDefined
            records[id] = RetentionRecord(popoverBox: WeakBox(popover), originalBehavior: originalBehavior, holdCount: 1)
        }
        var didRelease = false
        return { [weak self, weak popover] in
            guard !didRelease else { return }
            didRelease = true
            self?.release(id: id, expectedPopover: popover)
        }
    }

    private func release(id: ObjectIdentifier, expectedPopover: NSPopover?) {
        guard var record = records[id] else { return }
        guard let livePopover = record.popoverBox.popover,
              expectedPopover == nil || livePopover === expectedPopover else {
            records.removeValue(forKey: id)
            return
        }
        record.holdCount -= 1
        if record.holdCount <= 0 {
            records.removeValue(forKey: id)
            livePopover.behavior = record.originalBehavior
        } else {
            records[id] = record
        }
    }

    func releaseAll() {
        let remaining = Array(records.values)
        records.removeAll()
        for record in remaining {
            record.popoverBox.popover?.behavior = record.originalBehavior
        }
    }

    func activeHoldCount(for popover: NSPopover) -> Int {
        let id = ObjectIdentifier(popover)
        guard let record = records[id], record.popoverBox.popover === popover else { return 0 }
        return record.holdCount
    }
}

/// 专用于扩展 Action Popup `WKWebView` 的 UI 与导航代理：
/// 支持 `window.open` / `target="_blank"`、外部链接转新标签打开、下载接入、JS 弹窗与 `<input type="file">`。
@MainActor
@available(macOS 15.4, *)
final class ExtensionPopupWebViewDelegate: NSObject, WKUIDelegate, WKNavigationDelegate {
    private weak var bridge: BrowserExtensionBridge?
    private weak var hostController: BrowserWindowController?
    private weak var extensionContext: WKWebExtensionContext?
    private weak var popover: NSPopover?
    private(set) var activeDialogs: [NonBlockingExtensionDialogPanel] = []

    init(
        bridge: BrowserExtensionBridge,
        hostController: BrowserWindowController?,
        extensionContext: WKWebExtensionContext,
        popover: NSPopover?
    ) {
        self.bridge = bridge
        self.hostController = hostController
        self.extensionContext = extensionContext
        self.popover = popover
        super.init()
    }

    /// 退出或替换 Popup 前统一以 `.cancel` 结算全部未关闭 JS 对话框，确保绝不漏调 WebKit `completionHandler`。
    func shutdown() {
        let dialogs = activeDialogs
        activeDialogs.removeAll()
        for dialog in dialogs {
            dialog.resolveIfNeeded(.cancel)
        }
    }

    private func resolvedHost() -> BrowserWindowController? {
        if let hostController, bridge?.session?.openControllers.contains(where: { $0 === hostController }) == true {
            return hostController
        }
        return bridge?.session?.frontmostController
    }

    private var dialogTitle: String {
        L10n.text("%@ 显示：", extensionContext?.safarierDisplayName ?? L10n.text("扩展"))
    }

    /// 在 Popup 展示模态/文件面板期间通过桥接引用计数保活 `NSPopover`，避免焦点切换提前关闭或锁死 `.applicationDefined`。
    private func retainPopoverDuringInteraction() -> (@MainActor () -> Void) {
        guard let popover, let bridge else { return {} }
        return bridge.retainPopoverBehavior(for: popover, requireShown: true)
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let isTopLevel = navigationAction.targetFrame?.isMainFrame != false
        if let url = navigationAction.request.url, BrowserWindowController.isExternalAppURL(url) {
            decisionHandler(.cancel)
            let isSubframe = navigationAction.targetFrame?.isMainFrame == false
            let host = resolvedHost()
            Task { @MainActor in
                host?.handleExternalAppURL(url, sourceHost: nil, isSubframe: isSubframe)
            }
            return
        }
        // 在下载与新建标签之前先校验本地网络拦截，防止扩展弹窗通过 <a download> 或点击本地链接绕过或弹出空白标签。
        if isTopLevel,
           let url = navigationAction.request.url,
           bridge?.session?.blocksLocalNetwork == true,
           !LocalNetworkGuard.allowsTopLevelNavigation(to: url, from: nil, browserInitiated: false, revisitsHistory: false) {
            FileHandle.standardError.write(Data(LocalNetworkGuard.blockedNavigationLog.utf8))
            decisionHandler(.cancel)
            return
        }
        if navigationAction.shouldPerformDownload {
            decisionHandler(.download)
            return
        }
        if isTopLevel,
           let url = navigationAction.request.url,
           let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            bridge?.session?.openTab(in: resolvedHost(), url: url, background: false, initiator: .content(source: nil))
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        let disposition = (navigationResponse.response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Content-Disposition")?.lowercased() ?? ""
        if !navigationResponse.canShowMIMEType || (navigationResponse.isForMainFrame && disposition.hasPrefix("attachment")) {
            decisionHandler(.download)
        } else {
            decisionHandler(.allow)
        }
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        bridge?.session?.downloads.track(download)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        bridge?.session?.downloads.track(download)
    }

    // MARK: - WKUIDelegate

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard let bridge, let session = bridge.session else { return nil }
        let host = resolvedHost()
        let wantsWindow = windowFeatures.width != nil || windowFeatures.height != nil
        let targetSize: NSSize? = wantsWindow ? NSSize(
            width: CGFloat(windowFeatures.width?.doubleValue ?? Double(BrowserSession.defaultContentSize.width)),
            height: CGFloat(windowFeatures.height?.doubleValue ?? Double(BrowserSession.defaultContentSize.height))
        ) : nil

        if let targetURL = navigationAction.request.url,
           !targetURL.absoluteString.isEmpty,
           targetURL.absoluteString != "about:blank" {
            if BrowserWindowController.isExternalAppURL(targetURL) {
                Task { @MainActor in
                    host?.handleExternalAppURL(targetURL, sourceHost: nil, isSubframe: false)
                }
                return nil
            }
            if session.blocksLocalNetwork,
               !LocalNetworkGuard.allowsTopLevelNavigation(to: targetURL, from: nil, browserInitiated: false, revisitsHistory: false) {
                FileHandle.standardError.write(Data(LocalNetworkGuard.blockedWindowLog.utf8))
                return nil
            }
            if let extContext = bridge.runtime?.controller.extensionContext(for: targetURL) {
                if wantsWindow {
                    let source: BrowserSession.WebViewContentSource = extContext.webViewConfiguration.map {
                        .extensionPage($0, contextID: extContext.uniqueIdentifier)
                    } ?? .standard(targetURL)
                    session.openWindow(
                        source: source,
                        url: targetURL,
                        contentSize: targetSize,
                        isPopup: true,
                        background: false,
                        initiator: .content(source: nil)
                    )
                } else {
                    bridge.openTabForExtension(in: host, url: targetURL, background: false)
                }
            } else if wantsWindow {
                session.openWindow(url: targetURL, contentSize: targetSize, isPopup: true, background: false, initiator: .content(source: nil))
            } else {
                session.openTab(in: host, url: targetURL, background: false, initiator: .content(source: nil))
            }
            return nil
        }

        let source = BrowserSession.WebViewContentSource.extensionPopup(
            configuration,
            contextID: extensionContext?.uniqueIdentifier ?? ""
        )
        if wantsWindow {
            return session.openWindow(source: source, url: nil, contentSize: targetSize, isPopup: true, background: false).webView
        }
        return session.openTab(in: host, source: source, url: nil, isPopup: true, background: false).webView
    }

    func webViewDidClose(_ webView: WKWebView) {
        popover?.performClose(nil)
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        presentPopupDialog(title: dialogTitle, message: message, inputDefault: nil, showsCancel: false) { _, _ in
            completionHandler()
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        presentPopupDialog(title: dialogTitle, message: message, inputDefault: nil, showsCancel: true) { accepted, _ in
            completionHandler(accepted)
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        presentPopupDialog(title: dialogTitle, message: prompt, inputDefault: defaultText ?? "", showsCancel: true) { accepted, text in
            completionHandler(accepted ? text : nil)
        }
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        let restorePopover = retainPopoverDuringInteraction()
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        panel.begin { response in
            MainActor.assumeIsolated {
                restorePopover()
                completionHandler(response == .OK ? panel.urls : nil)
            }
        }
    }

    /// 以非阻塞独立面板展示 Popup 内 JS 弹窗，避免在瞬态 NSPopover 上调用 sheet 或同步模态阻塞导致弹窗提前关闭。
    func presentPopupDialog(
        title: String,
        message: String,
        inputDefault: String?,
        showsCancel: Bool,
        completion: @escaping @MainActor (Bool, String?) -> Void
    ) {
        let restorePopover = retainPopoverDuringInteraction()
        let dialog = NonBlockingExtensionDialogPanel(
            title: title,
            message: message,
            inputDefault: inputDefault,
            primaryTitle: L10n.text("好"),
            secondaryTitle: nil,
            cancelTitle: showsCancel ? L10n.text("取消") : nil
        )
        activeDialogs.append(dialog)
        dialog.onResolve = { [weak self, weak dialog] choice, text in
            if let dialog {
                self?.activeDialogs.removeAll { $0 === dialog }
            }
            restorePopover()
            completion(choice == .primary, text)
        }
        dialog.present(relativeTo: resolvedHost()?.window)
    }
}

/// 统一管理扩展 Action Popup `NSPopover` 的展示、所属宿主窗口隔离、关闭监听自动释放与引用计数保活。
@MainActor
@available(macOS 15.4, *)
final class BrowserExtensionPopupController {
    /// 线程安全的通知观察者令牌盒，确保 `deinit` 阶段跨隔离安全移除 `NSPopover.didCloseNotification` 监听。
    private final class CloseObserverBox: @unchecked Sendable {
        private let lock = NSLock()
        private var token: NSObjectProtocol?

        func replace(with next: NSObjectProtocol?) {
            let previous: NSObjectProtocol?
            lock.lock()
            previous = token
            token = next
            lock.unlock()
            if let previous {
                NotificationCenter.default.removeObserver(previous)
            }
        }

        deinit { replace(with: nil) }
    }

    weak var bridge: BrowserExtensionBridge?
    private(set) var activePopover: NSPopover?
    private(set) var activePopupDelegate: ExtensionPopupWebViewDelegate?
    private(set) weak var activePopoverHostController: BrowserWindowController?
    let popoverRetainer = PopoverBehaviorRetainer()
    private let closeObserverBox = CloseObserverBox()

    deinit {
        closeObserverBox.replace(with: nil)
    }

    /// 按特定 `NSPopover` 实例引用计数保活 `behavior`，供 Popup 弹窗与动态权限审批面板共用。
    func retainPopoverBehavior(for popover: NSPopover, requireShown: Bool = true) -> (@MainActor () -> Void) {
        popoverRetainer.acquire(for: popover, requireShown: requireShown)
    }

    /// 展示扩展 Action Popup，替换旧弹窗前安全清理旧代理与对话框，并监听关闭通知自动释放强引用。
    func presentActionPopup(_ action: WKWebExtension.Action, for context: WKWebExtensionContext, session: BrowserSession) {
        let targetController = (action.associatedTab as? BrowserExtensionTab)?.controller ?? session.frontmostController
        guard let targetController, let popover = action.popupPopover else { return }

        // 先彻底结算并释放旧 Popup 的对话框与代理，即使新 Popup 的 `popupWebView == nil` 也不留残骸。
        activePopupDelegate?.shutdown()
        activePopupDelegate = nil

        if let previous = activePopover, previous !== popover {
            closeObserverBox.replace(with: nil)
            if previous.isShown { previous.performClose(nil) }
        }

        var nextDelegate: ExtensionPopupWebViewDelegate?
        if let popupWebView = action.popupWebView, let bridge {
            popupWebView.isInspectable = session.inspectable
            let delegate = ExtensionPopupWebViewDelegate(
                bridge: bridge,
                hostController: targetController,
                extensionContext: context,
                popover: popover
            )
            popupWebView.uiDelegate = delegate
            popupWebView.navigationDelegate = delegate
            nextDelegate = delegate
        }

        trackActivePopover(popover, hostController: targetController, delegate: nextDelegate)
        showPopover(popover, for: context, in: targetController)
    }

    private func showPopover(_ popover: NSPopover, for context: WKWebExtensionContext, in targetController: BrowserWindowController) {
        let recordID = bridge?.runtime?.recordID(for: context)
        if let recordID,
           let anchorButton = targetController.extensionToolbarAnchorView(for: recordID),
           anchorButton.window != nil, !anchorButton.isHidden {
            popover.show(relativeTo: anchorButton.bounds, of: anchorButton, preferredEdge: .maxY)
        } else if let container = targetController.extensionToolbarFallbackAnchorView(),
                  container.window != nil, !container.isHidden {
            popover.show(relativeTo: container.bounds, of: container, preferredEdge: .maxY)
        } else if let contentView = targetController.window.contentView {
            let anchorRect = NSRect(x: max(0, contentView.bounds.maxX - 40), y: max(0, contentView.bounds.maxY - 8), width: 28, height: 8)
            popover.show(relativeTo: anchorRect, of: contentView, preferredEdge: .maxY)
        }
    }

    /// 登记当前活动 Popover 及其所属宿主窗口，并安装关闭观察者确保关闭后立即释放强引用。
    func trackActivePopover(_ popover: NSPopover, hostController: BrowserWindowController?, delegate: ExtensionPopupWebViewDelegate?) {
        activePopover = popover
        activePopoverHostController = hostController
        activePopupDelegate = delegate

        let token = NotificationCenter.default.addObserver(
            forName: NSPopover.didCloseNotification,
            object: popover,
            queue: nil
        ) { [weak self, weak popover] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.handlePopoverDidClose(popover) }
            } else {
                Task { @MainActor [weak self, weak popover] in self?.handlePopoverDidClose(popover) }
            }
        }
        closeObserverBox.replace(with: token)
    }

    /// 仅当关闭的窗口正是当前 Popover 所属宿主窗口时才关闭 Popover，绝不误杀其他窗口的活动弹窗。
    func closeIfHosted(by controller: BrowserWindowController) {
        guard activePopoverHostController === controller else { return }
        clearActivePopover(closingPopover: true)
    }

    /// 会话终止前清理活动弹窗、代理、观察者与所有行为保活。
    func shutdown() {
        clearActivePopover(closingPopover: true)
        popoverRetainer.releaseAll()
    }

    private func handlePopoverDidClose(_ closedPopover: NSPopover?) {
        guard let active = activePopover, closedPopover == nil || active === closedPopover else { return }
        clearActivePopover(closingPopover: false)
    }

    private func clearActivePopover(closingPopover: Bool) {
        closeObserverBox.replace(with: nil)
        let delegate = activePopupDelegate
        activePopupDelegate = nil
        delegate?.shutdown()
        let popover = activePopover
        activePopover = nil
        activePopoverHostController = nil
        if closingPopover, let popover, popover.isShown {
            popover.performClose(nil)
        }
    }
}
