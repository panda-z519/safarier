import AppKit
import WebKit
import XCTest
import SafarierCore
import SafarierNetwork
import SafarierWebKit
@testable import Safarier

@MainActor
final class LocalNetworkNavigationTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
    }

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeSession(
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

    func testContentAndExtensionNavigationsToLocalNetworkAreBlockedWhileBrowserAndLocalSourcesPass() async throws {
        let session = try await makeSession(allowsLocalNetworkAccess: false)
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
        let session = try await makeSession(allowsLocalNetworkAccess: true)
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
}
