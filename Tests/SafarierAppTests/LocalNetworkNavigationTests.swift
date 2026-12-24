import AppKit
import Network
import WebKit
import XCTest
import SafarierCore
import SafarierNetwork
@testable import SafarierWebKit
@testable import Safarier

/// 顶层导航和弹窗去本地地址：内容拦截规则按顶层 URL 放行本地页面，网页或扩展把标签、弹窗跳到本地地址要由浏览器按发起方拦下；
/// 用户在浏览器里直接打开（含重定向、出错页）、本地网页里的跳转、回到历史里的页面照常；
/// 停止加载、前进/后退、下载、回到起始页与打开检查器均立即回收旧加载信任。
@MainActor
final class LocalNetworkNavigationTests: XCTestCase {
    private var session: BrowserSession?
    private var tempDirs: [URL] = []
    private var root: URL!
    private var target: LocalServer!

    override func setUpWithError() throws {
        _ = NSApplication.shared
        root = FileManager.default.temporaryDirectory.appendingPathComponent("local-network-navigation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        target = try LocalServer()
    }

    override func tearDownWithError() throws {
        for controller in session?.openControllers ?? [] { controller.window.close() }
        session = nil
        target?.stop()
        target = nil
        try? FileManager.default.removeItem(at: root)
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
    }

    private var base: String { "http://127.0.0.1:\(target.port)" }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    @discardableResult
    private func spin(_ timeout: TimeInterval = 10, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        return condition()
    }

    private func evaluate(_ script: String, in webView: WKWebView) -> Any? {
        var result: Any?
        var done = false
        webView.evaluateJavaScript(script) { value, _ in result = value; done = true }
        spin { done }
        return result
    }

    /// `proxy`：环境代理（HTTP CONNECT），用来让「公网」网址经代理得到指向本地的重定向。
    private func makeSession(allowsLocalNetwork: Bool = false, proxy: LocalServer? = nil) throws -> BrowserSession {
        _ = NSApplication.shared
        let rules = try LocalNetworkGuard.loadBlocking(from: try XCTUnwrap(WKContentRuleListStore(url: root)))
        let settings = proxy.map { ProxySettings(name: "probe", kind: .httpConnect, host: "127.0.0.1", port: Int($0.port)) }
        let profile = Profile(name: "guard", mode: .ephemeral, proxyID: settings?.id, allowsLocalNetworkAccess: allowsLocalNetwork)
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("workspace-\(UUID().uuidString)", isDirectory: true))
        let output = try WebViewConfigurationFactory(
            credentials: InMemoryCredentialStore(),
            safariApplicationName: nil,
            localNetworkRules: rules
        ).make(profile: profile, proxy: settings, processLanguages: [])
        let session = BrowserSession(profile: profile, output: output, outboundDescription: "直连", diagnostics: SPIDiagnostics(), workspace: workspace)
        self.session = session
        return session
    }

    private func makeAsyncSession(
        allowsLocalNetworkAccess: Bool,
        withRules: Bool = true
    ) async throws -> BrowserSession {
        let wsRoot = try makeTempDir("local-nav-ws")
        let workspace = SafarierWorkspace(root: wsRoot)
        let rules: WKContentRuleList?
        if withRules {
            let ruleDir = try makeTempDir("local-nav-rules")
            let store = try XCTUnwrap(WKContentRuleListStore(url: ruleDir))
            rules = try await LocalNetworkGuard.load(from: store)
        } else {
            rules = nil
        }

        let profile = Profile(
            name: allowsLocalNetworkAccess ? "LocalAllowed" : "LocalBlocked",
            mode: .ephemeral,
            allowsLocalNetworkAccess: allowsLocalNetworkAccess
        )
        let factory = WebViewConfigurationFactory(
            credentials: InMemoryCredentialStore(),
            extensionWorkspace: workspace,
            localNetworkRules: rules
        )
        let output = try factory.make(profile: profile, proxy: nil)
        let session = BrowserSession(
            profile: profile,
            output: output,
            outboundDescription: "直连",
            diagnostics: SPIDiagnostics(),
            workspace: workspace
        )
        return session
    }

    private func publicPage(in session: BrowserSession) -> BrowserWindowController {
        let tab = session.openWindow(url: nil)
        tab.webView.loadHTMLString("<!doctype html><title>public</title>", baseURL: URL(string: "https://public.example.invalid/"))
        XCTAssertTrue(spin { tab.webView.url?.host == "public.example.invalid" && !tab.webView.isLoading })
        return tab
    }

    /// 等一会儿再断言没有连接：被放行的导航在这段时间里一定连得上本机。
    private func assertNoConnection(_ message: String, file: StaticString = #filePath, line: UInt = #line) {
        spin(1.5) { false }
        XCTAssertEqual(target.accepted, 0, "\(message): \(target.paths)", file: file, line: line)
    }

    // MARK: - 本地既有扩展与 Userscripts 守卫回归

    func testContentAndExtensionNavigationsToLocalNetworkAreBlockedWhileBrowserAndLocalSourcesPass() async throws {
        let session = try await makeAsyncSession(allowsLocalNetworkAccess: false)
        XCTAssertTrue(session.blocksLocalNetwork)

        let controller = session.openWindow(url: nil, background: true)
        defer { controller.window.close() }

        let localURL = URL(string: "http://127.0.0.1:43210/probe")!
        let localSource = URL(string: "http://127.0.0.1:8080/dashboard")!
        let publicSource = URL(string: "https://example.com/page")!
        let publicTarget = URL(string: "https://example.org/next")!

        // 1. 网页或扩展（source 为公网或 nil）试图打开本地地址（含无尾部 `/` 的 ?query / #fragment）→ 直接拦截
        XCTAssertFalse(controller.load(localURL, initiator: .content(source: publicSource)))
        XCTAssertFalse(controller.load(localURL, initiator: .content(source: nil)))
        XCTAssertFalse(controller.openURL(localURL, initiator: .content(source: nil)))
        XCTAssertFalse(controller.openURL(URL(string: "http://127.0.0.1?probe=1")!, initiator: .content(source: nil)))
        XCTAssertFalse(controller.openURL(URL(string: "http://localhost#top")!, initiator: .content(source: publicSource)))

        // 1b. 扩展通过 openTabForExtension 尝试打开本地地址 → 直接拒绝且不弹出空白标签
        if #available(macOS 15.4, *), let bridge = session.extensionBridge {
            let countBefore = session.openControllers.count
            XCTAssertNil(bridge.openTabForExtension(in: controller, url: URL(string: "http://127.0.0.1?tab=1")!, background: false))
            XCTAssertEqual(session.openControllers.count, countBefore, "被拦截的扩展建标签不得残留空白标签页")
        }

        // 2. 网页或扩展打开公网地址 → 放行
        XCTAssertTrue(controller.load(publicTarget, initiator: .content(source: publicSource)))

        // 3. 浏览器自身操作（地址栏/历史/Agent）打开本地地址 → 放行
        XCTAssertTrue(controller.load(localURL, initiator: .browser))

        // 4. 本身就在本地地址的页面跳去另一个本地地址 → 放行
        XCTAssertTrue(controller.load(localURL, initiator: .content(source: localSource)))

        // 5. 外部自定义协议（即便 host 叫 localhost）必须交给外部协议确认，不被 LocalNetworkGuard 误拦
        var capturedExternalURL: URL?
        controller.externalAppResolver = { _ in
            BrowserWindowController.ExternalAppTarget(
                appURL: URL(fileURLWithPath: "/Applications/Safari.app"),
                displayName: "MockApp"
            )
        }
        controller.externalAppConfirmationPresenter = { url, _, _, completion in
            capturedExternalURL = url
            completion(false)
        }
        let customSchemeURL = URL(string: "myapp://localhost/oauth?code=123")!
        XCTAssertTrue(controller.openURL(customSchemeURL, initiator: .content(source: publicSource)))
        XCTAssertEqual(capturedExternalURL, customSchemeURL)
    }

    func testAllowedLocalNetworkProfileDoesNotBlockContentNavigations() async throws {
        let session = try await makeAsyncSession(allowsLocalNetworkAccess: true)
        XCTAssertFalse(session.blocksLocalNetwork)

        let controller = session.openWindow(url: nil, background: true)
        defer { controller.window.close() }

        let localURL = URL(string: "http://127.0.0.1:43210/callback")!
        XCTAssertTrue(controller.load(localURL, initiator: .content(source: URL(string: "https://accounts.example.com/")!)))
    }

    func testUserscriptsNativeHostRejectsLocalAndHomeArpaURLsWhenGuardActive() async throws {
        guard #available(macOS 15.4, *) else { return }
        let wsRoot = try makeTempDir("userscripts-local-guard")
        let adapter = UserscriptsNativeMessagingAdapter(
            workspaceRoot: wsRoot,
            profileID: UUID(),
            effectiveOutboundProxy: nil,
            bypassSystemProxy: false,
            allowsLocalNetworkAccess: false
        )
        defer { adapter.shutdown() }

        let localScriptContent = """
        // ==UserScript==
        // @name Local Probe Script
        // @version 1.0
        // @updateURL http://router.home.arpa/script.user.js
        // ==/UserScript==
        console.log('hi');
        """
        let reply = await adapter.host.handleMessage([
            "name": "PAGE_UPDATE",
            "content": localScriptContent,
        ])
        let replyDict = try XCTUnwrap(reply as? [String: Any])
        let errorText = try XCTUnwrap(replyDict["error"] as? String)
        XCTAssertTrue(errorText.contains("Failed to fetch update"), "应拒绝访问本地/home.arpa 更新地址，实际：\(errorText)")
    }

    // MARK: - 真实 WebKit 导航、弹窗、重定向与 5 处守卫漏洞回归

    func testPageCannotNavigateItselfToLocalAddress() throws {
        let tab = publicPage(in: try makeSession())
        _ = evaluate("location.href = '\(base)/self'; 1", in: tab.webView)
        assertNoConnection("page navigated itself to a local address")
        XCTAssertEqual(tab.webView.url?.host, "public.example.invalid")
    }

    func testPagePopupsCannotOpenLocalAddresses() throws {
        let session = try makeSession()
        let tab = publicPage(in: session)
        XCTAssertEqual(evaluate("window.open('\(base)/popup') === null", in: tab.webView) as? Bool, true)
        _ = evaluate("const a = document.createElement('a'); a.href = '\(base)/blank'; a.target = '_blank'; a.click(); 1", in: tab.webView)
        assertNoConnection("page popup reached a local address")
        XCTAssertEqual(session.openControllers.count, 1)

        // 先开空白弹窗再给它跳本地地址：弹窗和打开它的页一样受控。
        XCTAssertEqual(evaluate("const w = window.open('about:blank', '_blank'); if (w) w.location.href = '\(base)/deferred'; w !== null", in: tab.webView) as? Bool, true)
        assertNoConnection("deferred popup navigation reached a local address")
    }

    func testExtensionCannotLoadLocalAddressInTab() throws {
        let tab = publicPage(in: try makeSession())
        XCTAssertFalse(tab.load(URL(string: "\(base)/extension-update"), initiator: .content(source: nil)))
        assertNoConnection("extension load reached a local address")
        XCTAssertEqual(tab.webView.url?.host, "public.example.invalid")
    }

    /// 漏洞 4 回归：被拒绝的扩展加载不得清空恢复中的后台标签 `deferredURL`。
    func testRefusedExtensionLoadKeepsDeferredAddress() throws {
        let tab = publicPage(in: try makeSession())
        let restored = try XCTUnwrap(URL(string: "https://restored.example.invalid/"))
        tab.prepareDeferredLoad(restored)
        XCTAssertFalse(tab.load(URL(string: "\(base)/extension-update"), initiator: .content(source: nil)))
        XCTAssertEqual(tab.deferredURL, restored)
        assertNoConnection("extension load reached a local address")
    }

    /// `createWebViewWith` 按来源页面决定是否返回新视图。
    func testCreateWebViewAnswersBySourcePage() throws {
        let session = try makeSession()
        let tab = publicPage(in: session)
        let local = try XCTUnwrap(URL(string: "\(base)/blank-target"))
        func newView(from source: String) throws -> WKWebView? {
            let frame = StubFrame(url: try XCTUnwrap(URL(string: source)), webView: tab.webView)
            return tab.webView(
                tab.webView,
                createWebViewWith: session.configuration,
                for: StubLinkClick(url: local, frame: frame, opensNewView: true),
                windowFeatures: StubWindowFeatures()
            )
        }
        XCTAssertNil(try newView(from: "https://public.example.invalid/"))
        XCTAssertEqual(session.openControllers.count, 1)
        XCTAssertNotNil(try newView(from: "\(base)/router"), "本地页面可以弹窗打开另一个本地页面")
        XCTAssertEqual(session.openControllers.count, 2)
    }

    /// 真实本地页面通过 `window.open` 打开另一个本地页面正常放行。
    func testLocalPageOpensLocalPopup() throws {
        let session = try makeSession()
        let tab = session.openWindow(url: URL(string: "\(base)/router"))
        XCTAssertTrue(spin { tab.webView.url?.path == "/router" && !tab.webView.isLoading })
        XCTAssertEqual(evaluate("window.open('\(base)/local-popup') !== null", in: tab.webView) as? Bool, true)
        XCTAssertTrue(spin { self.target.paths.contains("/local-popup") }, "\(target.paths)")
        XCTAssertEqual(session.openControllers.count, 2)
    }

    /// 漏洞 3 回归：用户访问不可达本地地址时，`showErrorPage` 的 `loadSimulatedRequest` 标记为浏览器发起，
    /// 正常渲染出错页，不被本地网络守卫误拦。
    func testUnreachableLocalAddressShowsErrorPageWhenGuarded() throws {
        let probe = try LocalServer()
        let closedPort = probe.port
        probe.stop()

        let tab = publicPage(in: try makeSession())
        let unreachable = try XCTUnwrap(URL(string: "http://127.0.0.1:\(closedPort)/unreachable"))
        tab.openURL(unreachable)
        XCTAssertTrue(
            spin {
                tab.failedURL == unreachable
                    && !tab.isLoadingErrorPage
                    && tab.webView.url == unreachable
                    && !tab.webView.isLoading
            },
            "不可达本地地址的出错页应成功加载且不被守卫误拦：failedURL=\(String(describing: tab.failedURL)) url=\(String(describing: tab.webView.url))"
        )
    }

    /// 漏洞 5 回归：`goHome` 与 `openInspector` 载入空白页时覆盖旧 `pendingLoad`，防止残留本地地址信任。
    func testPageGetsNoTrustAfterGoHomeOrOpenInspector() throws {
        let slowGoHome = try LocalServer(delay: 8)
        defer { slowGoHome.stop() }
        let session = try makeSession()
        let tab = publicPage(in: session)
        let typed = try XCTUnwrap(URL(string: "http://127.0.0.1:\(slowGoHome.port)/typed"))

        // 发起本地加载后立即 ⇧⌘H 回到起始页：旧 pendingLoad 必须被空白页载入替换。
        tab.openURL(typed)
        tab.goHome(nil)
        XCTAssertTrue(spin { tab.webView.url?.absoluteString == "about:blank" && !tab.webView.isLoading })
        spin(0.5) { false }
        let beforeGoHome = slowGoHome.accepted
        _ = evaluate("location.href = 'http://127.0.0.1:\(slowGoHome.port)/steal-home'; 1", in: tab.webView)
        spin(1.2) { false }
        XCTAssertEqual(slowGoHome.accepted, beforeGoHome, "goHome 后不应残留旧本地地址信任：\(slowGoHome.paths)")
        XCTAssertFalse(slowGoHome.paths.contains("/steal-home"))

        // 空白起始页处于 `isShowingStartPage == true && webView.url == nil` 且存在未决本地 `pendingLoad` 时，
        // 直接触发 `openInspector`：必须真实命中 `loadBlankPage()` 分支并覆写旧 `pendingLoad`，不得残留本地地址信任。
        let slowInspector = try LocalServer(delay: 8)
        defer { slowInspector.stop() }
        let blankTab = session.openWindow(url: nil)
        let typedInspector = try XCTUnwrap(URL(string: "http://127.0.0.1:\(slowInspector.port)/typed"))
        blankTab.openURL(typedInspector)
        // 同步拆除旧 WebView 并换入未加载过任何页面的新 WebView（不清除 pendingLoad），
        // 精确构造 `isShowingStartPage == true && webView.url == nil` 且旧本地 `pendingLoad` 仍未匹配的前置条件。
        let previousWebView = blankTab.webView
        blankTab.observations.removeAll()
        previousWebView.navigationDelegate = nil
        previousWebView.uiDelegate = nil
        previousWebView.stopLoading()
        previousWebView.loadHTMLString("", baseURL: nil)
        previousWebView.removeFromSuperview()
        let freshWebView = BrowserWebView(frame: blankTab.pageArea.bounds, configuration: session.configuration)
        freshWebView.autoresizingMask = [.width, .height]
        blankTab.pageArea.addSubview(freshWebView)
        blankTab.webView = freshWebView
        blankTab.attachWebViewCallbacks(to: freshWebView)
        blankTab.observe()
        blankTab.updateState()
        XCTAssertTrue(blankTab.isShowingStartPage, "触发 openInspector 前应处于起始页展示状态")
        XCTAssertNil(blankTab.webView.url, "触发 openInspector 前 webView.url 应为 nil，以真实命中 loadBlankPage() 分支")

        blankTab.showWebInspector(nil)
        XCTAssertFalse(blankTab.isShowingStartPage, "openInspector 应隐藏起始页遮罩")
        XCTAssertTrue(
            spin { blankTab.webView.url?.absoluteString == "about:blank" && !blankTab.webView.isLoading },
            "openInspector 在 webView.url == nil 时应真实命中 loadBlankPage() 载入 about:blank"
        )
        spin(0.5) { false }
        let beforeInspector = slowInspector.accepted
        _ = evaluate("location.href = 'http://127.0.0.1:\(slowInspector.port)/steal-inspector'; 1", in: blankTab.webView)
        spin(1.2) { false }
        XCTAssertEqual(slowInspector.accepted, beforeInspector, "openInspector 后不应残留旧本地地址信任：\(slowInspector.paths)")
        XCTAssertFalse(slowInspector.paths.contains("/steal-inspector"))
    }

    func testPublicRedirectToLocalIsBlocked() throws {
        let proxy = try LocalServer(redirectTarget: "\(base)/from-redirect")
        defer { proxy.stop() }
        let session = try makeSession(proxy: proxy)
        let tab = publicPage(in: session)
        let redirector = try XCTUnwrap(URL(string: "http://public.example.invalid/to-local"))
        _ = evaluate("location.href = '\(redirector.absoluteString)'; 1", in: tab.webView)
        XCTAssertTrue(spin { proxy.paths.contains("/to-local") }, "the public hop ran through the proxy")
        assertNoConnection("server redirect reached a local address")

        let frame = StubFrame(url: try XCTUnwrap(tab.webView.url), webView: tab.webView)
        var policy: WKNavigationActionPolicy?
        tab.webView(tab.webView, decidePolicyFor: StubLinkClick(url: redirector, frame: frame, flags: .command)) { policy = $0 }
        XCTAssertEqual(policy, .cancel)
        XCTAssertTrue(spin { session.openControllers.count == 2 })
        XCTAssertTrue(spin { proxy.paths.filter { $0 == "/to-local" }.count == 2 })
        assertNoConnection("a link opened in a new tab followed a redirect to a local address")
        let viaClick = try XCTUnwrap(session.openControllers.first { $0 !== tab })
        XCTAssertNotEqual(viaClick.webView.url?.host, "127.0.0.1")

        tab.openURL(redirector)
        XCTAssertTrue(spin { proxy.paths.filter { $0 == "/to-local" }.count == 3 })
        assertNoConnection("a typed public address followed a redirect to a local address")
    }

    func testPublicReloadRedirectToLocalIsBlocked() throws {
        let proxy = try LocalServer(redirectTarget: "\(base)/from-reload")
        defer { proxy.stop() }
        let session = try makeSession(proxy: proxy)
        let tab = session.openWindow(url: URL(string: "http://public.example.invalid/flip"))
        XCTAssertTrue(spin { tab.webView.url?.path == "/flip" && !tab.webView.isLoading }, "\(proxy.paths)")
        _ = evaluate("location.reload(); 1", in: tab.webView)
        XCTAssertTrue(spin { proxy.paths.filter { $0 == "/flip" }.count == 2 })
        assertNoConnection("a reload followed a redirect to a local address")
    }

    func testBrowserReloadAfterReplaceState() throws {
        let tab = try localPageRenamed(to: "/renamed")
        tab.reloadPage(nil)
        XCTAssertTrue(spin { self.target.paths.contains("/renamed") && !tab.webView.isLoading }, "\(target.paths)")
        XCTAssertEqual(tab.webView.url?.path, "/renamed")
    }

    func testScriptReloadAfterReplaceState() throws {
        let tab = try localPageRenamed(to: "/renamed-by-script")
        _ = evaluate("location.reload(); 1", in: tab.webView)
        XCTAssertTrue(spin { self.target.paths.contains("/renamed-by-script") && !tab.webView.isLoading }, "\(target.paths)")
        XCTAssertEqual(tab.webView.url?.path, "/renamed-by-script")
    }

    func testLinkFromLocalPageCannotRedirectToOtherLocalAddress() throws {
        let other = try LocalServer()
        defer { other.stop() }
        let proxy = try LocalServer(redirectTarget: "http://127.0.0.1:\(other.port)/via-click")
        defer { proxy.stop() }
        let session = try makeSession(proxy: proxy)
        let tab = session.openWindow(url: URL(string: "\(base)/router"))
        XCTAssertTrue(spin { tab.webView.url?.path == "/router" && !tab.webView.isLoading })
        let frame = StubFrame(url: try XCTUnwrap(tab.webView.url), webView: tab.webView)
        let link = try XCTUnwrap(URL(string: "http://public.example.invalid/to-local"))
        var policy: WKNavigationActionPolicy?
        tab.webView(tab.webView, decidePolicyFor: StubLinkClick(url: link, frame: frame, flags: .command)) { policy = $0 }
        XCTAssertEqual(policy, .cancel)
        XCTAssertTrue(spin { proxy.paths.contains("/to-local") })
        spin(1.5) { false }
        XCTAssertEqual(other.accepted, 0, "a link from a local page followed a public redirect to a local address: \(other.paths)")
    }

    func testCrashRecoveryReloadsLocalPage() throws {
        let tab = try localPageRenamed(to: "/before-crash")
        tab.webViewWebContentProcessDidTerminate(tab.webView)
        XCTAssertTrue(spin { self.target.paths.contains("/before-crash") && !tab.webView.isLoading }, "\(target.paths)")
    }

    private func localPageRenamed(to path: String) throws -> BrowserWindowController {
        let tab = publicPage(in: try makeSession())
        tab.openURL(try XCTUnwrap(URL(string: "\(base)/page")))
        XCTAssertTrue(spin { tab.webView.url?.path == "/page" && !tab.webView.isLoading })
        _ = evaluate("history.replaceState(null, '', '\(path)'); 1", in: tab.webView)
        XCTAssertTrue(spin { tab.webView.url?.path == path })
        XCTAssertFalse(target.paths.contains(path))
        return tab
    }

    func testExtensionLoadFromLocalTabCannotRedirectToLocal() throws {
        let other = try LocalServer()
        defer { other.stop() }
        let proxy = try LocalServer(redirectTarget: "http://127.0.0.1:\(other.port)/via-extension")
        defer { proxy.stop() }
        let session = try makeSession(proxy: proxy)
        let tab = session.openWindow(url: URL(string: "\(base)/router"))
        XCTAssertTrue(spin { tab.webView.url?.path == "/router" && !tab.webView.isLoading })
        XCTAssertTrue(tab.load(URL(string: "http://public.example.invalid/to-local"), initiator: .content(source: nil)))
        XCTAssertTrue(spin { proxy.paths.contains("/to-local") })
        spin(1.5) { false }
        XCTAssertEqual(other.accepted, 0, "extension reached a local address through a public redirect: \(other.paths)")
    }

    func testRestoredBackgroundLocalTabLoads() throws {
        let session = try makeSession()
        session.confirmsBeforeClose = false
        let first = session.openWindow(url: URL(string: "\(base)/restored"))
        let second = session.openTab(in: first, url: URL(string: "\(base)/selected"))
        XCTAssertTrue(spin { [first, second].allSatisfy { $0.webView.url != nil && !$0.webView.isLoading } }, "\(target.paths)")
        second.closeWindow(nil)
        spin(0.3) { false }
        let loads = target.paths.count
        _ = try XCTUnwrap(session.reopenLastClosed(in: nil))
        let deferred = try XCTUnwrap(session.openControllers.first { $0.deferredURL != nil })
        deferred.reloadPage(nil)
        XCTAssertTrue(spin { self.target.paths.dropFirst(loads).contains("/restored") }, "\(target.paths)")
    }

    func testBrowserOpenLocalLinksAndHistoryWork() throws {
        let tab = publicPage(in: try makeSession())
        tab.openURL(try XCTUnwrap(URL(string: "\(base)/redirect")))
        XCTAssertTrue(spin { tab.webView.url?.path == "/after" && !tab.webView.isLoading }, "\(target.paths)")
        _ = evaluate("location.href = '\(base)/from-local'; 1", in: tab.webView)
        XCTAssertTrue(spin { tab.webView.url?.path == "/from-local" && !tab.webView.isLoading })
        tab.webView.goBack()
        XCTAssertTrue(spin { tab.webView.url?.path == "/after" && !tab.webView.isLoading })
        let requests = target.paths.count
        tab.reloadPage(nil)
        XCTAssertTrue(spin { target.paths.count > requests && !tab.webView.isLoading && tab.webView.url?.path == "/after" },
                      "\(target.paths) \(String(describing: tab.webView.url)) loading \(tab.webView.isLoading)")
    }

    func testPageNavigationDuringBrowserLoadDoesNotInheritTrust() throws {
        let slow = try LocalServer(delay: 1.5)
        defer { slow.stop() }
        let tab = publicPage(in: try makeSession())
        tab.openURL(try XCTUnwrap(URL(string: "http://127.0.0.1:\(slow.port)/typed")))
        XCTAssertTrue(spin { slow.accepted > 0 })
        _ = evaluate("location.href = '\(base)/sneak'; 1", in: tab.webView)
        XCTAssertTrue(spin { tab.webView.url?.path == "/landing" && !tab.webView.isLoading }, "\(slow.paths) \(String(describing: tab.webView.url))")
        XCTAssertEqual(slow.paths, ["/typed", "/landing"])
        XCTAssertEqual(target.accepted, 0, "a page navigation inherited the browser's trust: \(target.paths)")
    }

    /// 用户的本地载入在未产生新页面时结束，原公网页面仍留在标签页内，绝不能沿用该次载入的本地地址信任。
    private func assertPageGetsNoTrust(_ tab: BrowserWindowController, on server: LocalServer, after event: String, file: StaticString = #filePath, line: UInt = #line) {
        spin(0.5) { false }
        let before = server.accepted
        _ = evaluate("location.href = 'http://127.0.0.1:\(server.port)/steal'; 1", in: tab.webView)
        spin(1.5) { false }
        XCTAssertEqual(server.accepted, before, "after \(event) the page reached the address: \(server.paths)", file: file, line: line)
        XCTAssertFalse(server.paths.contains("/steal"), "after \(event)", file: file, line: line)
        XCTAssertEqual(tab.webView.url?.host, "public.example.invalid", "after \(event)", file: file, line: line)
    }

    func testPageGetsNoTrustFromADownload() throws {
        let session = try makeSession()
        let tab = publicPage(in: session)
        tab.openURL(try XCTUnwrap(URL(string: "\(base)/attachment")))
        XCTAssertTrue(spin { !session.downloads.items.isEmpty }, "the response becomes a download: \(target.paths)")
        defer {
            for item in session.downloads.items {
                item.download.cancel { _ in }
                if let file = item.destination { try? FileManager.default.removeItem(at: file) }
            }
        }
        assertPageGetsNoTrust(tab, on: target, after: "a download")
    }

    /// 漏洞 1 回归：菜单 `stopLoading` 与地址栏 `onStop` 均须立即清除 `pendingLoad`。
    func testPageGetsNoTrustFromAStoppedLoad() throws {
        let tab = publicPage(in: try makeSession())
        let button = try XCTUnwrap(tab.addressBar.onStop)
        for (name, stop) in [("the menu command", { tab.stopLoading(nil) }), ("the address bar button", button)] {
            let slow = try LocalServer(delay: 8)
            defer { slow.stop() }
            let typed = try XCTUnwrap(URL(string: "http://127.0.0.1:\(slow.port)/typed"))
            tab.openURL(typed)
            stop()
            assertPageGetsNoTrust(tab, on: slow, after: "\(name), at once")
            tab.openURL(typed)
            XCTAssertTrue(spin { slow.paths.contains("/typed") }, name)
            stop()
            assertPageGetsNoTrust(tab, on: slow, after: "\(name), during a slow load")
        }
    }

    /// 漏洞 2 回归：在存在可导航历史项时执行 `goBack` / `goForward` 须立即清除 `pendingLoad`。
    func testPageGetsNoTrustFromALoadLeftWithBackOrForward() throws {
        let proxy = try LocalServer()
        defer { proxy.stop() }
        let tab = try makeSession(proxy: proxy).openWindow(url: nil)
        func open(_ path: String) throws {
            tab.openURL(try XCTUnwrap(URL(string: "http://public.example.invalid\(path)")))
            XCTAssertTrue(spin { tab.webView.url?.path == path && !tab.webView.isLoading }, "\(path) \(proxy.paths)")
        }
        func openSlow(_ server: LocalServer) throws {
            tab.openURL(try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/typed")))
        }
        try open("/one")

        try open("/two")
        let first = try LocalServer(delay: 8)
        defer { first.stop() }
        XCTAssertTrue(tab.webView.canGoBack)
        try openSlow(first)
        tab.goBack(nil)
        spin(1) { false }
        XCTAssertTrue(spin { !tab.webView.isLoading })
        assertPageGetsNoTrust(tab, on: first, after: "going back at once")

        try open("/three")
        let second = try LocalServer(delay: 8)
        defer { second.stop() }
        XCTAssertTrue(tab.webView.canGoBack)
        try openSlow(second)
        XCTAssertTrue(spin { second.paths.contains("/typed") })
        tab.goBack(nil)
        XCTAssertTrue(spin { tab.webView.url?.path != "/three" && !tab.webView.isLoading })
        assertPageGetsNoTrust(tab, on: second, after: "going back during a slow load")

        try open("/four")
        tab.goBack(nil)
        XCTAssertTrue(spin { tab.webView.url?.path != "/four" && !tab.webView.isLoading })
        let third = try LocalServer(delay: 8)
        defer { third.stop() }
        XCTAssertTrue(tab.webView.canGoForward)
        try openSlow(third)
        XCTAssertTrue(spin { third.paths.contains("/typed") })
        tab.goForward(nil)
        XCTAssertTrue(spin { tab.webView.url?.path == "/four" && !tab.webView.isLoading })
        assertPageGetsNoTrust(tab, on: third, after: "going forward during a slow load")
    }

    func testBlockedNavigationLogOmitsURL() throws {
        let tab = publicPage(in: try makeSession())
        let logURL = root.appendingPathComponent("stderr.log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: logURL)
        let saved = dup(STDERR_FILENO)
        dup2(handle.fileDescriptor, STDERR_FILENO)
        defer {
            dup2(saved, STDERR_FILENO)
            close(saved)
        }
        _ = evaluate("location.href = '\(base)/callback?code=SECRET-4242'; 1", in: tab.webView)
        let logged = spin(5) {
            (try? String(contentsOf: logURL, encoding: .utf8))?.contains(LocalNetworkGuard.blockedNavigationLog) == true
        }
        try handle.close()
        let log = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertTrue(logged, log)
        XCTAssertFalse(log.contains("SECRET-4242"))
        XCTAssertFalse(log.contains(String(target.port)))
        XCTAssertEqual(target.accepted, 0)
    }

    func testEnvironmentCanAllowLocalNavigation() throws {
        let tab = publicPage(in: try makeSession(allowsLocalNetwork: true))
        _ = evaluate("location.href = '\(base)/self'; 1", in: tab.webView)
        XCTAssertTrue(spin { self.target.paths.contains("/self") })
    }
}

/// HTTP 服务（只听 127.0.0.1），记下 TCP 接入次数和请求路径。`/redirect` 302 到 `/after`。
/// 给了 `redirectTarget` 时还充当 HTTP CONNECT 代理：隧道里的 `/to-local`、第二次起的 `/flip` 302 到这个地址，其它路径回一个网页。
private final class LocalServer: @unchecked Sendable {
    private(set) var port: UInt16 = 0
    private let listener: NWListener
    private let queue = DispatchQueue(label: "LocalServer")
    private let redirectTarget: String?
    private var recordedPaths: [String] = []
    private var acceptedCount = 0
    private var flipped = false
    /// 回应前等这么久，让一次载入停在未提交状态；这时 `/typed` 302 到 `/landing`。
    private let delay: TimeInterval?

    init(redirectTarget: String? = nil, delay: TimeInterval? = nil) throws {
        self.redirectTarget = redirectTarget
        self.delay = delay
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
            if case .failed = state { ready.signal() }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            self.acceptedCount += 1
            connection.start(queue: self.queue)
            self.read(connection)
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success, let port = listener.port?.rawValue else {
            listener.cancel()
            throw POSIXError(.EADDRNOTAVAIL)
        }
        self.port = port
    }

    var paths: [String] { queue.sync { recordedPaths } }
    var accepted: Int { queue.sync { acceptedCount } }

    func stop() { listener.cancel() }

    private func read(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, _, _ in
            guard let self, let data, let line = String(decoding: data, as: UTF8.self).components(separatedBy: "\r\n").first else {
                return connection.cancel()
            }
            let parts = line.split(separator: " ").map(String.init)
            guard parts.count >= 2 else { return connection.cancel() }
            if parts[0] == "CONNECT" {
                connection.send(content: Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8), completion: .contentProcessed { [weak self] _ in
                    self?.read(connection)
                })
                return
            }
            let path = URLComponents(string: parts[1])?.path ?? parts[1]
            self.recordedPaths.append(path)
            let response: String
            if path == "/redirect" || (path == "/typed" && self.delay != nil) {
                let location = path == "/typed" ? "/landing" : "/after"
                response = "HTTP/1.1 302 Found\r\nLocation: \(location)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            } else if let redirectTarget = self.redirectTarget, path == "/to-local" || (path == "/flip" && self.flipped) {
                response = "HTTP/1.1 302 Found\r\nLocation: \(redirectTarget)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            } else if path == "/attachment" {
                response = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Disposition: attachment; filename=\"safarier-guard-test.bin\"\r\nContent-Length: 4\r\nConnection: close\r\n\r\ndata"
            } else {
                // `/flip` 第一次回网页，之后（刷新）重定向到 `redirectTarget`。
                if path == "/flip" { self.flipped = true }
                response = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: 13\r\nConnection: close\r\n\r\n<p>local</p>\n"
            }
            let send = { connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() }) }
            if let delay = self.delay, path == "/typed" { self.queue.asyncAfter(deadline: .now() + delay, execute: send) } else { send() }
        }
    }
}
