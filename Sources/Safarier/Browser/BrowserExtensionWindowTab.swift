import AppKit
import NaturalLanguage
import WebKit
import SafarierWebKit

/// 包装单个 `BrowserWindowController` 作为 WebKit 扩展标签页对象。
/// 仅弱引用控制器与桥接对象，确保标签或窗口关闭后可立即释放，不产生循环引用或野指针。
@MainActor
@available(macOS 15.4, *)
final class BrowserExtensionTab: NSObject, WKWebExtensionTab {
    weak var controller: BrowserWindowController?
    private weak var bridge: BrowserExtensionBridge?
    weak var parentTabRef: BrowserExtensionTab?
    private var explicitSelected: Bool?

    init(controller: BrowserWindowController, bridge: BrowserExtensionBridge) {
        self.controller = controller
        self.bridge = bridge
        super.init()
    }

    func clearExplicitSelection() {
        explicitSelected = nil
    }

    // MARK: - WKWebExtensionTab

    func window(for context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
        guard let controller, let bridge else { return nil }
        return bridge.window(for: controller)
    }

    func indexInWindow(for context: WKWebExtensionContext) -> Int {
        guard let controller, let bridge else { return NSNotFound }
        return bridge.indexOfTab(for: controller)
    }

    func parentTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? {
        guard let parent = parentTabRef, parent.controller != nil, parent !== self else {
            parentTabRef = nil
            return nil
        }
        return parent
    }

    func setParentTab(
        _ parentTab: (any WKWebExtensionTab)?,
        for context: WKWebExtensionContext,
        completionHandler: @escaping (Error?) -> Void
    ) {
        if let candidate = parentTab as? BrowserExtensionTab, candidate !== self, candidate.controller != nil {
            parentTabRef = candidate
        } else {
            parentTabRef = nil
        }
        completionHandler(nil)
    }

    func isPlayingAudio(for context: WKWebExtensionContext) -> Bool {
        guard let controller else { return false }
        controller.refreshMediaPlaybackState()
        return controller.isTabPlayingAudio
    }

    func isMuted(for context: WKWebExtensionContext) -> Bool {
        controller?.isTabMuted ?? false
    }

    func setMuted(
        _ muted: Bool,
        for context: WKWebExtensionContext,
        completionHandler: @escaping (Error?) -> Void
    ) {
        guard let controller else {
            completionHandler(nil)
            return
        }
        controller.setTabMuted(muted) {
            completionHandler(nil)
        }
    }

    func webView(for context: WKWebExtensionContext) -> WKWebView? {
        controller?.webView
    }

    func title(for context: WKWebExtensionContext) -> String? {
        guard let controller else { return nil }
        if let title = controller.webView.title, !title.isEmpty {
            return title
        }
        return controller.window.title
    }

    func url(for context: WKWebExtensionContext) -> URL? {
        guard let controller else { return nil }
        return controller.displayURL ?? controller.webView.url
    }

    func pendingURL(for context: WKWebExtensionContext) -> URL? {
        controller?.pendingNavigationURL
    }

    func isLoadingComplete(for context: WKWebExtensionContext) -> Bool {
        guard let controller else { return true }
        return !controller.webView.isLoading && controller.deferredURL == nil
    }

    func isSelected(for context: WKWebExtensionContext) -> Bool {
        guard let controller, let bridge else { return false }
        if let explicitSelected {
            return explicitSelected
        }
        return bridge.isActiveTab(controller)
    }

    func size(for context: WKWebExtensionContext) -> CGSize {
        controller?.webView.bounds.size ?? .zero
    }

    func zoomFactor(for context: WKWebExtensionContext) -> Double {
        Double(controller?.webView.pageZoom ?? 1.0)
    }

    func setZoomFactor(
        _ zoomFactor: Double,
        for context: WKWebExtensionContext,
        completionHandler: @escaping (Error?) -> Void
    ) {
        guard let controller else {
            completionHandler(nil)
            return
        }
        controller.webView.pageZoom = CGFloat(zoomFactor)
        bridge?.didChangeTabProperties(.zoomFactor, for: controller)
        completionHandler(nil)
    }

    func loadURL(
        _ url: URL,
        for context: WKWebExtensionContext,
        completionHandler: @escaping (Error?) -> Void
    ) {
        guard let controller else {
            completionHandler(nil)
            return
        }
        if BrowserExtensionBridge.isBlockedExtensionScheme(url) {
            completionHandler(BrowserExtensionBridge.blockedSchemeError)
            return
        }
        if let blockError = bridge?.extensionNavigationBlockError(for: url) {
            if blockError === BrowserExtensionBridge.localNetworkBlockedError {
                FileHandle.standardError.write(Data(LocalNetworkGuard.blockedNavigationLog.utf8))
            }
            completionHandler(blockError)
            return
        }
        guard controller.openURL(url, initiator: .content(source: nil)) else {
            completionHandler(BrowserExtensionBridge.localNetworkBlockedError)
            return
        }
        completionHandler(nil)
    }

    func reload(
        fromOrigin: Bool,
        for context: WKWebExtensionContext,
        completionHandler: @escaping (Error?) -> Void
    ) {
        guard let controller else {
            completionHandler(nil)
            return
        }
        controller.reload(fromOrigin: fromOrigin, initiator: .content(source: controller.webView.url))
        completionHandler(nil)
    }

    func goBack(
        for context: WKWebExtensionContext,
        completionHandler: @escaping (Error?) -> Void
    ) {
        controller?.goBack(nil)
        completionHandler(nil)
    }

    func goForward(
        for context: WKWebExtensionContext,
        completionHandler: @escaping (Error?) -> Void
    ) {
        controller?.goForward(nil)
        completionHandler(nil)
    }

    func activate(
        for context: WKWebExtensionContext,
        completionHandler: @escaping (Error?) -> Void
    ) {
        guard let controller, let bridge else {
            completionHandler(nil)
            return
        }
        bridge.activateTab(controller)
        completionHandler(nil)
    }

    func setSelected(
        _ selected: Bool,
        for context: WKWebExtensionContext,
        completionHandler: @escaping (Error?) -> Void
    ) {
        explicitSelected = selected
        if let bridge {
            if selected {
                bridge.runtime?.controller.didSelectTabs([self])
            } else {
                bridge.runtime?.controller.didDeselectTabs([self])
            }
        }
        completionHandler(nil)
    }

    func duplicate(
        using configuration: WKWebExtension.TabConfiguration,
        for context: WKWebExtensionContext,
        completionHandler: @escaping ((any WKWebExtensionTab)?, Error?) -> Void
    ) {
        guard let controller, let bridge else {
            completionHandler(nil, nil)
            return
        }
        let targetURL = configuration.url ?? controller.displayURL ?? controller.webView.url
        let targetHost: BrowserWindowController
        if let targetWindow = configuration.window as? BrowserExtensionWindow,
           let windowHost = targetWindow.activeController ?? targetWindow.liveControllers.last {
            targetHost = windowHost
        } else {
            targetHost = controller
        }
        if let blockError = bridge.extensionNavigationBlockError(for: targetURL) {
            if blockError === BrowserExtensionBridge.localNetworkBlockedError {
                FileHandle.standardError.write(Data(LocalNetworkGuard.blockedNavigationLog.utf8))
            }
            completionHandler(nil, blockError)
            return
        }
        let duplicatedTab = bridge.openConfiguredTab(
            url: targetURL,
            in: targetHost,
            configuration: configuration,
            fallbackParentTab: self
        )
        completionHandler(duplicatedTab, nil)
    }

    /// 在隔离的 `defaultClient` 脚本世界中只读采样页面语种；当 `document.documentElement.lang` 合法且非 `und`/`zxx` 时直接早退，
    /// 不再无条件访问 `document.body.innerText` 触发全页重排。
    static let detectWebpageLocaleScript = """
    (() => {
      try {
        const lang = ((document.documentElement && document.documentElement.lang) || '').trim();
        if (lang) {
          const primary = lang.replace(/_/g, '-').split(/[\\s,;]/)[0].toLowerCase();
          if (primary && primary !== 'und' && primary !== 'zxx' && /^[a-z0-9-]+$/i.test(primary)) {
            return { lang, title: '', text: '' };
          }
        }
        const title = document.title || '';
        const text = (document.body && document.body.innerText) ? document.body.innerText.slice(0, 1200) : '';
        return { lang, title, text };
      } catch (_) {
        return { lang: '', title: '', text: '' };
      }
    })()
    """

    func detectWebpageLocale(
        for context: WKWebExtensionContext,
        completionHandler: @escaping (Locale?, Error?) -> Void
    ) {
        guard let controller else {
            completionHandler(nil, nil)
            return
        }
        let fallbackTitle = controller.webView.title
        controller.webView.evaluateJavaScript(Self.detectWebpageLocaleScript, in: nil, in: .defaultClient) { result in
            MainActor.assumeIsolated {
                switch result {
                case .success(let value):
                    let dict = value as? [String: Any]
                    let htmlLang = dict?["lang"] as? String
                    let title = (dict?["title"] as? String) ?? fallbackTitle
                    let bodyText = dict?["text"] as? String
                    completionHandler(Self.resolveLocale(htmlLang: htmlLang, title: title, bodySnippet: bodyText), nil)
                case .failure:
                    completionHandler(Self.resolveLocale(htmlLang: nil, title: fallbackTitle, bodySnippet: nil), nil)
                }
            }
        }
    }

    /// 根据页面 `documentElement.lang` 或系统 `NLLanguageRecognizer` 推断页面语言（纯只读解析，供扩展翻译等功能使用）。
    static func resolveLocale(htmlLang: String?, title: String?, bodySnippet: String?) -> Locale? {
        if let rawLang = htmlLang?.trimmingCharacters(in: .whitespacesAndNewlines), !rawLang.isEmpty {
            let normalized = rawLang.replacingOccurrences(of: "_", with: "-")
            let firstTag = normalized.split(whereSeparator: { $0 == "," || $0 == " " || $0 == ";" }).first.map(String.init) ?? normalized
            let lowered = firstTag.lowercased()
            if !firstTag.isEmpty,
               lowered != "und",
               lowered != "zxx",
               firstTag.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) {
                return Locale(identifier: firstTag)
            }
        }
        let sample = [title, bodySnippet]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        guard !sample.isEmpty else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(sample)
        guard let dominant = recognizer.dominantLanguage, dominant != .undetermined else { return nil }
        return Locale(identifier: dominant.rawValue)
    }

    func close(
        for context: WKWebExtensionContext,
        completionHandler: @escaping (Error?) -> Void
    ) {
        controller?.window.close()
        completionHandler(nil)
    }

    func takeSnapshot(
        using configuration: WKSnapshotConfiguration,
        for context: WKWebExtensionContext,
        completionHandler: @escaping (NSImage?, Error?) -> Void
    ) {
        guard let controller else {
            completionHandler(nil, nil)
            return
        }
        controller.webView.takeSnapshot(with: configuration) { image, error in
            completionHandler(image, error)
        }
    }

    func shouldGrantPermissionsOnUserGesture(for context: WKWebExtensionContext) -> Bool {
        true
    }
}

/// 包装逻辑浏览器窗口（单个独立 `NSWindow` 或共享 `NSWindowTabGroup` 的多标签窗口组）。
/// 在标签增删过程中保持稳定对象身份，不强引用任何 `BrowserWindowController` 或 `NSWindow`。
@MainActor
@available(macOS 15.4, *)
final class BrowserExtensionWindow: NSObject, WKWebExtensionWindow {
    private weak var bridge: BrowserExtensionBridge?
    weak var tabGroup: NSWindowTabGroup?

    init(bridge: BrowserExtensionBridge, tabGroup: NSWindowTabGroup? = nil) {
        self.bridge = bridge
        self.tabGroup = tabGroup
        super.init()
    }

    var liveControllers: [BrowserWindowController] {
        bridge?.controllers(in: self) ?? []
    }

    var activeController: BrowserWindowController? {
        let members = liveControllers
        guard !members.isEmpty else { return nil }
        if let selected = tabGroup?.selectedWindow,
           let matched = members.first(where: { $0.window === selected }) {
            return matched
        }
        if let firstTabbedGroup = members.first?.window.tabbedWindows, firstTabbedGroup.count > 1,
           let selected = members.first?.window.tabGroup?.selectedWindow,
           let matched = members.first(where: { $0.window === selected }) {
            return matched
        }
        if let key = NSApp.keyWindow,
           let matched = members.first(where: { $0.window === key }) {
            return matched
        }
        return members.first
    }

    private var representativeWindow: NSWindow? {
        activeController?.window ?? liveControllers.first?.window
    }

    // MARK: - WKWebExtensionWindow

    func tabs(for context: WKWebExtensionContext) -> [any WKWebExtensionTab] {
        guard let bridge else { return [] }
        return liveControllers.map { bridge.tab(for: $0) }
    }

    func activeTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? {
        guard let bridge, let active = activeController else { return nil }
        return bridge.tab(for: active)
    }

    func windowType(for context: WKWebExtensionContext) -> WKWebExtension.WindowType {
        let members = liveControllers
        if members.count == 1, members.first?.isPopup == true {
            return .popup
        }
        return .normal
    }

    func windowState(for context: WKWebExtensionContext) -> WKWebExtension.WindowState {
        guard let window = representativeWindow else { return .normal }
        if window.styleMask.contains(.fullScreen) {
            return .fullscreen
        }
        if window.isMiniaturized {
            return .minimized
        }
        if window.isZoomed {
            return .maximized
        }
        return .normal
    }

    func setWindowState(
        _ state: WKWebExtension.WindowState,
        for context: WKWebExtensionContext,
        completionHandler: @escaping (Error?) -> Void
    ) {
        guard let window = representativeWindow else {
            completionHandler(nil)
            return
        }
        switch state {
        case .normal:
            if window.isMiniaturized { window.deminiaturize(nil) }
            if window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) }
            if window.isZoomed { window.zoom(nil) }
        case .minimized:
            if !window.isMiniaturized { window.miniaturize(nil) }
        case .maximized:
            if window.isMiniaturized { window.deminiaturize(nil) }
            if !window.isZoomed { window.zoom(nil) }
        case .fullscreen:
            if window.isMiniaturized { window.deminiaturize(nil) }
            if !window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) }
        @unknown default:
            break
        }
        completionHandler(nil)
    }

    func isPrivate(for context: WKWebExtensionContext) -> Bool {
        bridge?.session?.isPrivate ?? false
    }

    func screenFrame(for context: WKWebExtensionContext) -> CGRect {
        (representativeWindow?.screen ?? NSScreen.main)?.frame ?? .null
    }

    func frame(for context: WKWebExtensionContext) -> CGRect {
        representativeWindow?.frame ?? .null
    }

    func setFrame(
        _ frame: CGRect,
        for context: WKWebExtensionContext,
        completionHandler: @escaping (Error?) -> Void
    ) {
        guard let window = representativeWindow,
              frame.origin.x.isFinite, frame.origin.y.isFinite,
              frame.size.width.isFinite, frame.size.height.isFinite,
              frame.size.width > 0, frame.size.height > 0 else {
            completionHandler(nil)
            return
        }
        window.setFrame(frame, display: true)
        completionHandler(nil)
    }

    func focus(
        for context: WKWebExtensionContext,
        completionHandler: @escaping (Error?) -> Void
    ) {
        guard let window = representativeWindow else {
            completionHandler(nil)
            return
        }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        bridge?.notifyWindowFocused(self)
        completionHandler(nil)
    }

    func close(
        for context: WKWebExtensionContext,
        completionHandler: @escaping (Error?) -> Void
    ) {
        let members = liveControllers
        if members.count > 1, let host = representativeWindow, let session = bridge?.session {
            session.closeWindowGroup(members, hostWindow: host, savingSession: false)
        } else {
            for member in members {
                member.window.close()
            }
        }
        completionHandler(nil)
    }
}

// MARK: - BrowserExtensionBridge 窗口与标签映射对齐

@available(macOS 15.4, *)
extension BrowserExtensionBridge {
    /// 供 `openNewTabUsing` 与 `BrowserExtensionTab.duplicate` 共用的扩展配置化建标签辅助。
    func openConfiguredTab(
        url: URL?,
        in host: BrowserWindowController?,
        configuration: WKWebExtension.TabConfiguration,
        fallbackParentTab: BrowserExtensionTab? = nil
    ) -> BrowserExtensionTab? {
        guard let session,
              let opened = openTabForExtension(
                  in: host,
                  url: url,
                  background: !configuration.shouldBeActive
              ) else {
            return nil
        }
        let openedTab = tab(for: opened)
        if let parentTab = configuration.parentTab as? BrowserExtensionTab, parentTab !== openedTab {
            openedTab.parentTabRef = parentTab
        } else if let fallbackParentTab, fallbackParentTab !== openedTab {
            openedTab.parentTabRef = fallbackParentTab
        }
        if configuration.index != NSNotFound, let host {
            session.reorderTab(opened, toIndex: configuration.index, inWindowOf: host)
            recordCurrentTabPlacements()
        }
        if configuration.shouldBeMuted {
            opened.setTabMuted(true)
        }
        return openedTab
    }

    /// WebKit 在扩展 Service Worker 重启期间可能重放同一条 `tabs.create` 请求；
    /// 对带明确 URL 的重复请求在短窗口内按目标逻辑窗口合并，避免单次动作连开多张相同标签。
    func openOrDeduplicateExtensionTab(
        url: URL?,
        shouldBeActive: Bool,
        in host: BrowserWindowController?,
        for extensionContext: WKWebExtensionContext,
        now: Date = Date(),
        create: () -> BrowserExtensionTab?
    ) -> BrowserExtensionTab? {
        guard let session else { return nil }
        var dedupeKey: TabCreateDedupeKey?
        if duplicateTabCreateWindow > 0, let targetURL = url {
            let targetWindowID = host.map { ObjectIdentifier(window(for: $0)) }
            let key = TabCreateDedupeKey(
                extensionContextID: ObjectIdentifier(extensionContext),
                windowID: targetWindowID,
                url: targetURL,
                shouldBeActive: shouldBeActive
            )
            recentTabCreateRequests = recentTabCreateRequests.filter { _, entry in
                let elapsed = now.timeIntervalSince(entry.timestamp)
                return elapsed >= 0 && elapsed < duplicateTabCreateWindow && entry.controller != nil
            }
            if let existing = recentTabCreateRequests[key] {
                if let existingController = existing.controller,
                   session.openControllers.contains(where: { $0 === existingController }) {
                    return tab(for: existingController)
                }
                // 原标签已关闭时不能误返无关宿主标签，直接失效缓存并放行重建。
                recentTabCreateRequests.removeValue(forKey: key)
            }
            dedupeKey = key
        }
        let openedTab = create()
        if let dedupeKey, let openedTab {
            let entry = RecentTabCreateEntry(timestamp: now, controller: openedTab.controller)
            recentTabCreateRequests[dedupeKey] = entry
            // 冷启动尚无打开窗口时首次请求的 windowID 为 nil；新窗口建好后重放会解析到该窗口，
            // 同步登记实际归属的逻辑窗口键，确保冷启动重放同样命中防重。
            if dedupeKey.windowID == nil, let openedController = openedTab.controller {
                let resolvedKey = TabCreateDedupeKey(
                    extensionContextID: dedupeKey.extensionContextID,
                    windowID: ObjectIdentifier(window(for: openedController)),
                    url: dedupeKey.url,
                    shouldBeActive: dedupeKey.shouldBeActive
                )
                recentTabCreateRequests[resolvedKey] = entry
            }
        }
        return openedTab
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
        if let blockError = extensionNavigationBlockError(for: configuration.url) {
            if blockError === Self.localNetworkBlockedError {
                FileHandle.standardError.write(Data(LocalNetworkGuard.blockedNavigationLog.utf8))
            }
            completionHandler(nil, blockError)
            return
        }
        let openedTab = openOrDeduplicateExtensionTab(
            url: configuration.url,
            shouldBeActive: configuration.shouldBeActive,
            in: host,
            for: extensionContext
        ) {
            openConfiguredTab(url: configuration.url, in: host, configuration: configuration)
        }
        completionHandler(openedTab, nil)
    }

    func tab(for controller: BrowserWindowController) -> BrowserExtensionTab {
        let id = ObjectIdentifier(controller)
        if let existing = tabsByControllerID[id] {
            existing.controller = controller
            return existing
        }
        let created = BrowserExtensionTab(controller: controller, bridge: self)
        tabsByControllerID[id] = created
        return created
    }

    func window(for controller: BrowserWindowController) -> BrowserExtensionWindow {
        reconcileWindows(emitMoveEvents: false)
        let id = ObjectIdentifier(controller)
        if let existing = windowByControllerID[id] {
            return existing
        }
        let created = BrowserExtensionWindow(bridge: self, tabGroup: effectiveTabGroup(for: controller))
        windowByControllerID[id] = created
        trackedWindows.append(created)
        return created
    }

    func controllers(in extensionWindow: BrowserExtensionWindow) -> [BrowserWindowController] {
        guard let session else { return [] }
        reconcileWindows(emitMoveEvents: false)
        return rawControllers(in: extensionWindow, openControllers: session.openControllers)
    }

    private func rawControllers(
        in extensionWindow: BrowserExtensionWindow,
        openControllers: [BrowserWindowController]
    ) -> [BrowserWindowController] {
        let members = openControllers.filter {
            windowByControllerID[ObjectIdentifier($0)] === extensionWindow
        }
        guard members.count > 1 else { return members }
        // 按 AppKit 真实标签栏顺序排列。
        if let tabbed = members.first?.window.tabbedWindows, tabbed.count > 1 {
            let order = Dictionary(uniqueKeysWithValues: tabbed.enumerated().map { (ObjectIdentifier($0.element), $0.offset) })
            return members.sorted {
                (order[ObjectIdentifier($0.window)] ?? Int.max) < (order[ObjectIdentifier($1.window)] ?? Int.max)
            }
        }
        return members
    }

    func indexOfTab(for controller: BrowserWindowController) -> Int {
        let extWindow = window(for: controller)
        let ordered = controllers(in: extWindow)
        return ordered.firstIndex(where: { $0 === controller }) ?? NSNotFound
    }

    func isActiveTab(_ controller: BrowserWindowController) -> Bool {
        window(for: controller).activeController === controller
    }

    func orderedOpenWindows() -> [BrowserExtensionWindow] {
        reconcileWindows(emitMoveEvents: false)
        guard let session else { return [] }
        let liveSet = Set(windowByControllerID.values.map(ObjectIdentifier.init))
        trackedWindows.removeAll { !liveSet.contains(ObjectIdentifier($0)) }

        var ordered: [BrowserExtensionWindow] = []
        var seen = Set<ObjectIdentifier>()

        // 优先把当前聚焦/最前窗口排在首位，满足 WKWebExtensionControllerDelegate 契约。
        if let focused = focusedWindow(), seen.insert(ObjectIdentifier(focused)).inserted {
            ordered.append(focused)
        }

        // 其次按系统可见窗口顺序排列。
        for nsWindow in NSApp.orderedWindows {
            if let controller = session.openControllers.first(where: { $0.window === nsWindow }),
               let extWindow = windowByControllerID[ObjectIdentifier(controller)],
               seen.insert(ObjectIdentifier(extWindow)).inserted {
                ordered.append(extWindow)
            }
        }

        // 兜底保留尚未上屏或后台窗口。
        for extWindow in trackedWindows where seen.insert(ObjectIdentifier(extWindow)).inserted {
            ordered.append(extWindow)
        }
        return ordered
    }

    func focusedWindow() -> BrowserExtensionWindow? {
        reconcileWindows(emitMoveEvents: false)
        guard let session else { return nil }
        let target: BrowserWindowController?
        if let key = NSApp.keyWindow,
           let matched = session.openControllers.first(where: { $0.window === key }) {
            target = matched
        } else {
            target = session.frontmostController
        }
        guard let target else { return nil }
        return windowByControllerID[ObjectIdentifier(target)]
    }

    /// 根据当前存活的 `BrowserWindowController` 与 AppKit 标签组关系对齐逻辑窗口映射。
    /// 纯只读查询默认传 `emitMoveEvents: false` 以避免可重入副作用；仅在显式生命周期事件入口传入 `true` 补发 `didMoveTab`。
    func reconcileWindows(emitMoveEvents: Bool = false) {
        guard let session else {
            tabsByControllerID.removeAll()
            windowByControllerID.removeAll()
            trackedWindows.removeAll()
            lastKnownTabPlacement.removeAll()
            return
        }
        let open = session.openControllers
        let openIDs = Set(open.map(ObjectIdentifier.init))
        let previousPlacement = lastKnownTabPlacement

        tabsByControllerID = tabsByControllerID.filter { openIDs.contains($0.key) }
        windowByControllerID = windowByControllerID.filter { openIDs.contains($0.key) }
        lastKnownTabPlacement = lastKnownTabPlacement.filter { openIDs.contains($0.key) }

        var visited = Set<ObjectIdentifier>()
        var usedWindows = Set<ObjectIdentifier>()

        for controller in open {
            let id = ObjectIdentifier(controller)
            guard visited.insert(id).inserted else { continue }

            let groupMembers = appKitGroupMembers(for: controller, in: open)
            for member in groupMembers {
                visited.insert(ObjectIdentifier(member))
            }

            let groupRef = groupMembers.count > 1 ? effectiveTabGroup(for: controller) : nil

            var chosen: BrowserExtensionWindow?
            for member in groupMembers {
                if let existing = windowByControllerID[ObjectIdentifier(member)],
                   !usedWindows.contains(ObjectIdentifier(existing)) {
                    chosen = existing
                    break
                }
            }
            if chosen == nil, let groupRef {
                chosen = trackedWindows.first {
                    $0.tabGroup === groupRef && !usedWindows.contains(ObjectIdentifier($0))
                }
            }
            let targetWindow = chosen ?? BrowserExtensionWindow(bridge: self, tabGroup: groupRef)
            targetWindow.tabGroup = groupRef
            usedWindows.insert(ObjectIdentifier(targetWindow))
            if !trackedWindows.contains(where: { $0 === targetWindow }) {
                trackedWindows.append(targetWindow)
            }
            for member in groupMembers {
                windowByControllerID[ObjectIdentifier(member)] = targetWindow
            }
        }

        trackedWindows.removeAll { !usedWindows.contains(ObjectIdentifier($0)) }
        lastActiveTabIDByWindow = lastActiveTabIDByWindow.filter { usedWindows.contains($0.key) }

        guard emitMoveEvents else { return }

        var updatedPlacement: [ObjectIdentifier: (window: BrowserExtensionWindow, index: Int)] = [:]
        for extWindow in trackedWindows {
            let ordered = rawControllers(in: extWindow, openControllers: open)
            for (index, member) in ordered.enumerated() {
                updatedPlacement[ObjectIdentifier(member)] = (extWindow, index)
            }
        }
        lastKnownTabPlacement = updatedPlacement

        if let runtime {
            for (controllerID, current) in updatedPlacement {
                guard let previous = previousPlacement[controllerID],
                      let extTab = tabsByControllerID[controllerID] else { continue }
                if previous.window !== current.window || previous.index != current.index {
                    runtime.controller.didMoveTab(extTab, from: previous.index, in: previous.window)
                }
            }
        }
    }

    /// 刷新当前所有标签的窗口与索引基线快照（供正常开/关/主动重排标签后调用）。
    func recordCurrentTabPlacements() {
        guard let session else { return }
        let open = session.openControllers
        var updated: [ObjectIdentifier: (window: BrowserExtensionWindow, index: Int)] = [:]
        for extWindow in trackedWindows {
            let ordered = rawControllers(in: extWindow, openControllers: open)
            for (index, member) in ordered.enumerated() {
                updated[ObjectIdentifier(member)] = (extWindow, index)
            }
        }
        lastKnownTabPlacement = updated
    }

    func effectiveTabGroup(for controller: BrowserWindowController) -> NSWindowTabGroup? {
        if let tabbed = controller.window.tabbedWindows, tabbed.count > 1 {
            return controller.window.tabGroup
        }
        return controller.knownTabGroup
    }

    private func appKitGroupMembers(
        for controller: BrowserWindowController,
        in openControllers: [BrowserWindowController]
    ) -> [BrowserWindowController] {
        if let tabbed = controller.window.tabbedWindows, tabbed.count > 1 {
            let windowIDs = Set(tabbed.map(ObjectIdentifier.init))
            let matched = openControllers.filter { windowIDs.contains(ObjectIdentifier($0.window)) }
            if !matched.isEmpty { return matched }
        }
        if let known = controller.knownTabGroup {
            let matched = openControllers.filter {
                $0 === controller || $0.knownTabGroup === known || ((($0.window.tabbedWindows?.count ?? 0) > 1) && $0.window.tabGroup === known)
            }
            if matched.count > 1 { return matched }
        }
        return [controller]
    }
}
