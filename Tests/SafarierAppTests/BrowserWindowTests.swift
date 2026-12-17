import XCTest
import AppKit
import WebKit
import SafarierCore
import SafarierWebKit
@testable import Safarier

/// 浏览窗口的结构性检查：多标签 / 多窗口的创建与释放、窗口尺寸回调、地址栏焦点。
@MainActor
final class BrowserWindowTests: XCTestCase {
    private var session: BrowserSession!

    override func setUp() async throws {
        _ = NSApplication.shared
        let profile = Profile(name: "test", mode: .ephemeral)
        let choice = SafarierWebKitInfo.userAgentSafariVersion(loadedWebKit: "20621.3.11.11.3", installedSafari: "27.0", safariStagedWebKit: "20625.1.29.18.28")
        let factory = WebViewConfigurationFactory(credentials: InMemoryCredentialStore(), userAgentVersion: choice)
        let output = try factory.make(profile: profile, proxy: nil, processLanguages: [])
        session = BrowserSession(profile: profile, output: output, outboundDescription: "直连", diagnostics: SPIDiagnostics())
    }

    override func tearDown() async throws {
        for controller in session.openControllers { controller.window.close() }
        session = nil
    }

    private func spin(_ seconds: TimeInterval = 0.2) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    /// 快速连开连关标签：关掉的标签（控制器、窗口、WebView）都要被释放，不留在会话里。
    func testRapidNewAndCloseTabsReleasesEverything() {
        let first = session.openWindow(url: nil)
        weak var weakTab: BrowserWindowController?
        weak var weakWebView: WKWebView?
        autoreleasepool {
            var tabs: [BrowserWindowController] = []
            for _ in 0..<15 { tabs.append(session.openTab(in: first, url: nil)) }
            XCTAssertEqual(first.window.tabbedWindows?.count, 16)
            weakTab = tabs.last
            weakWebView = tabs.last?.webView
            for tab in tabs { tab.window.close() }
            tabs.removeAll()
        }
        spin()
        XCTAssertEqual(session.openControllers.count, 1)
        XCTAssertNil(weakTab, "关掉的标签控制器没有被释放（循环引用）")
        XCTAssertNil(weakWebView, "关掉的标签 WebView 没有被释放")
        XCTAssertTrue(first.window.tabbedWindows == nil || first.window.tabbedWindows?.count == 1)
    }

    func testClosingLastTabClosesWindowAndEmptiesSession() {
        let window = session.openWindow(url: nil)
        let tab = session.openTab(in: window, url: nil)
        tab.window.close()
        window.window.close()
        spin()
        XCTAssertTrue(session.openControllers.isEmpty)
    }

    /// 每个窗口和标签都要把真实窗口尺寸交给 WebKit，否则网页读到 outerWidth = outerHeight = 0。
    func testEveryTabReportsLiveWindowFrame() {
        let window = session.openWindow(url: nil, contentSize: NSSize(width: 900, height: 600))
        let tab = session.openTab(in: window, url: nil)
        for controller in [window, tab] {
            var reported: CGRect?
            controller.webViewGetWindowFrame(controller.webView) { reported = $0 }
            XCTAssertEqual(reported, controller.window.frame)
            XCTAssertGreaterThan(reported?.width ?? 0, 0)
        }
        // 改窗口大小后回调给的是新尺寸（不是创建时记下的值）。
        window.window.setContentSize(NSSize(width: 1000, height: 700))
        var resized: CGRect?
        window.webViewGetWindowFrame(window.webView) { resized = $0 }
        XCTAssertEqual(resized, window.window.frame)
        XCTAssertEqual(window.webView.uiDelegate as? BrowserWindowController, window)
        XCTAssertEqual(tab.webView.uiDelegate as? BrowserWindowController, tab)
    }

    /// 端到端：网页里读到的 outerWidth / outerHeight 就是窗口尺寸，outer − inner 是工具栏高度。
    func testPageSeesRealOuterSize() throws {
        let controller = session.openWindow(url: nil, contentSize: NSSize(width: 800, height: 500))
        let loaded = expectation(description: "loaded")
        controller.webView.loadHTMLString("<p>x</p>", baseURL: URL(string: "https://example.invalid/"))
        var result: [Double] = []
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            controller.webView.evaluateJavaScript("[outerWidth, outerHeight, innerWidth, innerHeight]") { value, _ in
                result = (value as? [NSNumber])?.map(\.doubleValue) ?? []
                loaded.fulfill()
            }
        }
        wait(for: [loaded], timeout: 15)
        XCTAssertEqual(result.count, 4)
        XCTAssertEqual(result.first, Double(controller.window.frame.width))
        XCTAssertEqual(result[1], Double(controller.window.frame.height))
        XCTAssertGreaterThan(result[1], result[3], "outerHeight 应当比 innerHeight 多出工具栏")
    }

    /// 地址栏获得焦点时显示完整网址并全选。
    func testAddressBarFocusSelectsWholeURL() {
        let bar = AddressBar(isPrivate: false)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = bar
        TestWindowPresentation.present(window)
        let url = URL(string: "https://www.example.com/path?q=1")!
        bar.update(url: url, isLoading: false, progress: 0, secure: true)
        bar.focus()
        spin()
        guard let editor = window.firstResponder as? NSTextView else { return XCTFail("焦点没有进地址栏：\(String(describing: window.firstResponder))") }
        XCTAssertEqual(editor.string, url.absoluteString)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: (url.absoluteString as NSString).length))
        window.close()
    }

    func testToolbarPlacesPrivacyReportImmediatelyLeftOfAddress() {
        let controller = session.openWindow(url: nil)
        let identifiers = controller.toolbarDefaultItemIdentifiers(NSToolbar(identifier: "test"))
        let privacy = NSToolbarItem.Identifier("privacyReport")
        let address = NSToolbarItem.Identifier("address")
        guard let privacyIndex = identifiers.firstIndex(of: privacy), let addressIndex = identifiers.firstIndex(of: address) else {
            return XCTFail("隐私报告和地址栏工具栏项必须存在")
        }
        XCTAssertEqual(privacyIndex + 1, addressIndex)

        let item = controller.toolbar(NSToolbar(identifier: "test"), itemForItemIdentifier: privacy, willBeInsertedIntoToolbar: true)
        XCTAssertEqual(item?.label, "隐私报告")
        XCTAssertEqual(item?.action, #selector(BrowserWindowController.showPrivacyReport(_:)))
    }

    func testResolvedPopupContentSizeClampsTinyDimensionsAndPreservesLargeOnes() {
        let fallback = NSSize(width: 640, height: 520)

        let tiny = BrowserWindowController.resolvedPopupContentSize(requestedWidth: 260, requestedHeight: 200, fallbackSize: fallback)
        XCTAssertEqual(tiny, BrowserWindowController.minimumPopupContentSize)

        let partial = BrowserWindowController.resolvedPopupContentSize(requestedWidth: 500, requestedHeight: 180, fallbackSize: fallback)
        XCTAssertEqual(partial, NSSize(width: 500, height: 360))

        let unspecified = BrowserWindowController.resolvedPopupContentSize(requestedWidth: nil, requestedHeight: nil, fallbackSize: fallback)
        XCTAssertEqual(unspecified, fallback)

        let tinyFallback = BrowserWindowController.resolvedPopupContentSize(requestedWidth: nil, requestedHeight: nil, fallbackSize: NSSize(width: 300, height: 240))
        XCTAssertEqual(tinyFallback, BrowserWindowController.minimumPopupContentSize)

        let large = BrowserWindowController.resolvedPopupContentSize(requestedWidth: 820, requestedHeight: 680, fallbackSize: fallback)
        XCTAssertEqual(large, NSSize(width: 820, height: 680))
    }

    func testQuietTestingSilencesBrowserWindowsAndAttachedSheets() {
        XCTAssertTrue(TestWindowPresentation.isQuietTesting(environment: [:], hasXCTestRuntime: true))
        XCTAssertFalse(
            TestWindowPresentation.isQuietTesting(
                environment: ["XCTestConfigurationFilePath": "/tmp/fake.xctestconfiguration"],
                hasXCTestRuntime: false
            ),
            "正式运行态即使继承了外部测试环境变量，只要未加载 XCTest 也不得启用静默窗口"
        )
        XCTAssertFalse(
            TestWindowPresentation.isQuietTesting(environment: ["SAFARIER_TEST_VISIBLE_WINDOWS": "1"], hasXCTestRuntime: true),
            "显式声明可见窗口环境变量时应允许恢复可见窗口"
        )

        let controller = session.openWindow(url: nil)
        XCTAssertTrue(controller.window.isVisible, "无论是否静默，窗口都应保留 isVisible 状态供层级判断")
        if TestWindowPresentation.isQuietTesting {
            XCTAssertEqual(controller.window.alphaValue, TestWindowPresentation.quietAlphaValue, accuracy: 0.0001)
            XCTAssertFalse(controller.window.hasShadow)
            XCTAssertTrue(controller.window.ignoresMouseEvents)
        } else {
            XCTAssertEqual(controller.window.alphaValue, 1, accuracy: 0.0001)
        }

        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 220, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
        controller.window.beginSheet(sheet) { _ in }
        spin(0.05)
        if TestWindowPresentation.isQuietTesting {
            XCTAssertEqual(sheet.alphaValue, TestWindowPresentation.quietAlphaValue, accuracy: 0.0001, "挂靠到浏览窗口的 Sheet 也应自动静默，避免桌面闪现弹窗")
            XCTAssertFalse(sheet.hasShadow)
            XCTAssertTrue(sheet.ignoresMouseEvents)
        } else {
            XCTAssertEqual(sheet.alphaValue, 1, accuracy: 0.0001)
        }
        controller.window.endSheet(sheet)
        spin(0.05)
    }
}
