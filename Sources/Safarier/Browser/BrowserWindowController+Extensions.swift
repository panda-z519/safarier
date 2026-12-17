import AppKit
import WebKit
import SafarierWebKit

// MARK: - BrowserWindowController 扩展命令、WebView Swap、媒体状态与右键菜单辅助

extension BrowserWindowController {
    /// 需要校验扩展/普通网页跨文档上下文边界的 URL 协议集合；排除 `blob:`、`data:`、`javascript:`、`mailto:`、`tel:` 等非文档上下文协议。
    private static let swappableNavigationSchemes: Set<String> = [
        "webkit-extension",
        "http",
        "https",
        "file",
        "about",
    ]

    /// 判断目标 URL 是否属于需要执行 WebView 上下文边界校验的跨文档导航协议。
    static func isSwappableNavigationURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return swappableNavigationSchemes.contains(scheme)
    }

    /// 统一判断导航到目标 `url` 是否跨越普通网页与扩展页面上下文边界、需要执行 WebView Swap。
    func needsWebViewSwap(for url: URL) -> Bool {
        guard Self.isSwappableNavigationURL(url) else { return false }
        return session.resolvedWebViewConfiguration(for: url).extensionContextID != extensionContextID
    }

    /// 按目标 URL 判断当前 `webView` 与扩展上下文配置是否匹配；不匹配时原地安全替换 `BrowserWebView`。
    @discardableResult
    func swapWebViewIfNeeded(for url: URL) -> Bool {
        guard needsWebViewSwap(for: url) else { return false }
        let target = session.resolvedWebViewConfiguration(for: url)
        let replacement = session.makeWebViewForSwap(configuration: target.configuration)
        swapWebView(to: replacement, extensionContextID: target.extensionContextID)
        return true
    }

    /// 平滑替换当前标签承载的 `BrowserWebView`（用于扩展页与普通网页之间的双向导航切换）。
    func swapWebView(to newWebView: BrowserWebView, extensionContextID newContextID: String?) {
        let previousWebView = webView
        let preservedZoom = previousWebView.pageZoom
        let wasFirstResponder = window.firstResponder === previousWebView
        let wasPlayingAudio = isTabPlayingAudio

        // 拆除旧 WebView 前先关闭停靠或独立的网页检查器，防止检查器残留在旧视图树中引发布局异常。
        if WebViewSPI.isInspectorVisible(previousWebView) {
            _ = WebViewSPI.inspector(.close, on: previousWebView)
        }
        inspectorDismissedStartPage = false

        observations.removeAll()
        previousWebView.stopLoading()
        previousWebView.navigationDelegate = nil
        previousWebView.uiDelegate = nil
        previousWebView.onSearchWeb = nil
        previousWebView.extensionContextMenuItemsProvider = nil
        previousWebView.removeFromSuperview()

        webView = newWebView
        extensionContextID = newContextID
        isTabPlayingAudio = false
        committedURL = nil
        pendingNavigationURL = nil
        clearPendingLoad()
        isLoadingErrorPage = false
        failedURL = nil
        // 切换 WebView 后同步重置导航诊断状态，避免旧文档的状态码、重定向次数与错误码残留到新文档。
        navigationDiagnostics = NavigationDiagnostics()

        newWebView.pageZoom = preservedZoom
        newWebView.frame = pageArea.bounds
        newWebView.autoresizingMask = [.width, .height]
        pageArea.addSubview(newWebView)
        attachWebViewCallbacks(to: newWebView)
        observe()
        if isTabMuted {
            newWebView.setAllMediaPlaybackSuspended(true, completionHandler: nil)
        }
        if wasFirstResponder {
            window.makeFirstResponder(newWebView)
        }
        updateState()
        window.toolbar?.validateVisibleItems()
        if #available(macOS 15.4, *) {
            var changedProperties: WKWebExtension.TabChangedProperties = [.URL, .title, .loading]
            if wasPlayingAudio {
                changedProperties.insert(.playingAudio)
            }
            session.notifyExtensionTabProperties(changedProperties, for: self)
        }
        refreshExtensionToolbar()
    }

    /// 汇总全部已加载扩展为当前标签提供的右键菜单项。
    func extensionContextMenuItems() -> [NSMenuItem] {
        guard #available(macOS 15.4, *),
              let runtime = session.extensionRuntime as? WebExtensionRuntime,
              let bridge = session.extensionBridge else {
            return []
        }
        let tab = bridge.tab(for: self)
        var items: [NSMenuItem] = []
        for entry in runtime.orderedLoadedContexts {
            items.append(contentsOf: entry.context.menuItems(for: tab))
        }
        return items
    }

    /// 将未被浏览器菜单消费的键盘快捷键转发给已加载扩展。
    @discardableResult
    func performExtensionCommand(for event: NSEvent) -> Bool {
        guard #available(macOS 15.4, *),
              let runtime = session.extensionRuntime as? WebExtensionRuntime else {
            return false
        }
        for entry in runtime.orderedLoadedContexts {
            if entry.context.performCommand(for: event) {
                return true
            }
        }
        return false
    }

    /// 更新当前标签的音频播放状态并在状态变化时通知扩展。
    func updateTabPlayingAudioState(_ playing: Bool) {
        let effectivePlaying = playing && !isTabMuted
        guard effectivePlaying != isTabPlayingAudio else { return }
        isTabPlayingAudio = effectivePlaying
        if #available(macOS 15.4, *) {
            session.notifyExtensionTabProperties(.playingAudio, for: self)
        }
    }

    /// 切换当前标签的静音状态（通过公开媒体挂起接口实现），并向扩展控制器上报属性变更。
    func setTabMuted(_ muted: Bool, completion: (() -> Void)? = nil) {
        isTabMuted = muted
        webView.setAllMediaPlaybackSuspended(muted) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else {
                    completion?()
                    return
                }
                if muted && self.isTabPlayingAudio {
                    self.isTabPlayingAudio = false
                    if #available(macOS 15.4, *) {
                        self.session.notifyExtensionTabProperties([.muted, .playingAudio], for: self)
                    }
                } else if #available(macOS 15.4, *) {
                    self.session.notifyExtensionTabProperties(.muted, for: self)
                }
                completion?()
            }
        }
    }

    /// 异步刷新当前页面的媒体播放状态，并在变化时通知扩展。
    func refreshMediaPlaybackState() {
        webView.requestMediaPlaybackState { [weak self] state in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.updateTabPlayingAudioState(state == .playing)
            }
        }
    }
}
