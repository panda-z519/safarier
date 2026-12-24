import XCTest
import AppKit
import UniformTypeIdentifiers
import WebKit
import SafarierCore
@testable import SafarierWebKit
@testable import Safarier

/// 浏览器窗口层原生 Web 扩展端到端验收测试（覆盖 S4、S5、S6、S7、S8、S9）。
@MainActor
final class BrowserExtensionTests: XCTestCase {
    private var tempRoot: URL!
    private var workspace: SafarierWorkspace!
    private var sessions: [BrowserSession] = []
    private var testPreferenceSuiteName: String!
    private var testPreferences: UserDefaults!

    override func setUp() async throws {
        _ = NSApplication.shared
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("safarier-browser-ext-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        workspace = SafarierWorkspace(root: tempRoot.appendingPathComponent("workspace", isDirectory: true))
        testPreferenceSuiteName = "sh.safarier.tests.ext.\(UUID().uuidString)"
        testPreferences = UserDefaults(suiteName: testPreferenceSuiteName)
        sessions = []
    }

    override func tearDown() async throws {
        if !sessions.isEmpty {
            for session in sessions {
                if #available(macOS 15.4, *), let runtime = session.extensionRuntime as? WebExtensionRuntime {
                    for id in runtime.loadedRecordIDs() {
                        runtime.unload(id)
                    }
                    runtime.setDelegate(nil)
                    runtime.onStateChange = nil
                }
                for controller in session.openControllers {
                    controller.window.close()
                }
            }
            await settle(0.1)
        }
        sessions.removeAll()
        if let suiteName = testPreferenceSuiteName {
            testPreferences?.removePersistentDomain(forName: suiteName)
        }
        testPreferences = nil
        testPreferenceSuiteName = nil
        workspace = nil
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        tempRoot = nil
    }

    private func settle(_ seconds: TimeInterval = 0.15) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    private func makeSession(
        mode: ProfileMode = .ephemeral,
        name: String = "扩展测试环境",
        bypassSystemProxy: Bool = false,
        localNetworkRules: WKContentRuleList? = nil
    ) throws -> BrowserSession {
        var profile = Profile(name: name, mode: mode)
        if bypassSystemProxy {
            profile.setOutbound(.direct(bypassSystemProxy: true))
        }
        let factory = WebViewConfigurationFactory(
            credentials: InMemoryCredentialStore(),
            safariApplicationName: "Version/27.0 Safari/605.1.15",
            extensionWorkspace: workspace,
            localNetworkRules: localNetworkRules
        )
        let output = try factory.make(profile: profile, proxy: nil, processLanguages: [])
        let created = BrowserSession(
            profile: profile,
            output: output,
            outboundDescription: "直连",
            diagnostics: SPIDiagnostics(),
            workspace: workspace,
            preferences: testPreferences
        )
        sessions.append(created)
        return created
    }

    private func makeExtensionSource(
        folderName: String,
        manifest: String,
        files: [String: String] = [:]
    ) throws -> URL {
        let dir = tempRoot.appendingPathComponent(folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(manifest.utf8).write(to: dir.appendingPathComponent("manifest.json"))
        for (relativePath, content) in files {
            let fileURL = dir.appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data(content.utf8).write(to: fileURL)
        }
        return dir
    }

    // MARK: - S4 / S9：窗口与标签模型、多标签聚合与释放安全

    func testWindowAndTabBridgeAggregationAndReleaseSafety() async throws {
        guard #available(macOS 15.4, *) else { return }

        let extSource = try makeExtensionSource(
            folderName: "ext-model",
            manifest: #"{"manifest_version":3,"name":"Model Ext","version":"1.0","permissions":["tabs"]}"#
        )
        let session = try makeSession(mode: .ephemeral)
        let record = try workspace.importExtension(from: extSource)
        try workspace.enableExtension(record.id, for: session.profile.id)

        let runtime = try XCTUnwrap(session.extensionRuntime as? WebExtensionRuntime)
        await runtime.load(record)
        let context = try XCTUnwrap(runtime.context(for: record.id))
        let bridge = try XCTUnwrap(session.extensionBridge)
        XCTAssertTrue(runtime.controller.delegate === bridge)

        // 打开第 1 个常规窗口并按顺序追加 2 个标签 -> 同属 1 个稳定逻辑窗口。
        let win1Tab1 = session.openWindow(url: URL(string: "https://example.invalid/one"))
        let extWin1Before = bridge.window(for: win1Tab1)
        let win1Tab2 = session.openTab(in: win1Tab1, url: URL(string: "https://example.invalid/two"))
        let win1Tab3 = session.openTab(in: win1Tab2, url: URL(string: "https://example.invalid/three"), background: true)

        XCTAssertTrue(bridge.window(for: win1Tab1) === extWin1Before, "追加标签后逻辑窗口包装对象应保持稳定身份")
        XCTAssertTrue(bridge.window(for: win1Tab2) === extWin1Before)
        XCTAssertTrue(bridge.window(for: win1Tab3) === extWin1Before)

        let tabsInWin1 = extWin1Before.tabs(for: context)
        XCTAssertEqual(tabsInWin1.count, 3)
        XCTAssertEqual(bridge.tab(for: win1Tab1).indexInWindow(for: context), 0)
        XCTAssertEqual(bridge.tab(for: win1Tab2).indexInWindow(for: context), 1)
        XCTAssertEqual(bridge.tab(for: win1Tab3).indexInWindow(for: context), 2)
        XCTAssertTrue(extWin1Before.activeTab(for: context) === bridge.tab(for: win1Tab2))
        XCTAssertEqual(extWin1Before.windowType(for: context), .normal)
        XCTAssertTrue(extWin1Before.isPrivate(for: context))
        XCTAssertTrue(bridge.tab(for: win1Tab1).shouldGrantPermissionsOnUserGesture(for: context))

        // 缩放因子读写
        let zoomDone = expectation(description: "setZoomFactor")
        bridge.tab(for: win1Tab1).setZoomFactor(1.5, for: context) { error in
            XCTAssertNil(error)
            zoomDone.fulfill()
        }
        await fulfillment(of: [zoomDone], timeout: 2)
        XCTAssertEqual(bridge.tab(for: win1Tab1).zoomFactor(for: context), 1.5, accuracy: 0.001)

        // 再打开一个独立窗口 -> openWindows 应聚合为 2 个窗口。
        let win2 = session.openWindow(url: URL(string: "https://example.invalid/win2"))
        let openWindows = bridge.webExtensionController(runtime.controller, openWindowsFor: context)
        XCTAssertEqual(openWindows.count, 2)
        XCTAssertNotNil(bridge.webExtensionController(runtime.controller, focusedWindowFor: context))
        XCTAssertFalse(bridge.window(for: win2) === extWin1Before)

        // 关闭多标签窗口中的 1 个标签：窗口保留且控制器/WebView 无循环引用泄露。
        weak var weakClosedTab: BrowserWindowController?
        weak var weakClosedWebView: WKWebView?
        autoreleasepool {
            let transient = session.openTab(in: win1Tab1, url: nil)
            weakClosedTab = transient
            weakClosedWebView = transient.webView
            transient.window.close()
        }
        await settle()
        XCTAssertNil(weakClosedTab, "关闭后的标签控制器不应被扩展桥接强引用泄露")
        XCTAssertNil(weakClosedWebView, "关闭后的 WebView 不应被扩展桥接强引用泄露")
        XCTAssertEqual(extWin1Before.tabs(for: context).count, 3)

        // 关闭整个第 2 窗口 -> openWindows 缩减为 1。
        win2.window.close()
        await settle()
        XCTAssertEqual(bridge.webExtensionController(runtime.controller, openWindowsFor: context).count, 1)
    }

    // MARK: - S5 / S8 / S9：工具栏零扩展隐藏、动态增删与多窗同步 + Inspectable 同步

    func testToolbarZeroStateDynamicMultipleExtensionsAndInspectableSync() async throws {
        guard #available(macOS 15.4, *) else { return }

        let session = try makeSession()
        let runtime = try XCTUnwrap(session.extensionRuntime as? WebExtensionRuntime)
        let winA = session.openWindow(url: nil)
        let winB = session.openWindow(url: nil)

        // S8：零扩展时工具栏不插入扩展容器项，保持空态清爽。
        XCTAssertNil(winA.extensionToolbarItem)
        XCTAssertTrue(winA.extensionToolbarButtons.isEmpty)
        XCTAssertNil(winB.extensionToolbarItem)
        XCTAssertTrue(winB.extensionToolbarButtons.isEmpty)

        // 导入并加载第 1 个扩展
        let src1 = try makeExtensionSource(
            folderName: "ext-1",
            manifest: #"{"manifest_version":3,"name":"Ext One","version":"1.0","action":{"default_title":"Action One"},"options_ui":{"page":"options.html"}}"#,
            files: ["options.html": "<!doctype html><html><body>Options 1</body></html>"]
        )
        let rec1 = try workspace.importExtension(from: src1)
        try workspace.enableExtension(rec1.id, for: session.profile.id)
        await runtime.load(rec1)

        XCTAssertNotNil(winA.extensionToolbarItem)
        XCTAssertNotNil(winB.extensionToolbarItem)
        XCTAssertEqual(winA.extensionToolbarItem?.isBordered, true, "扩展工具栏项应使用原生工具栏胶囊外观")
        let winAItemIDs = winA.window.toolbar?.items.map(\.itemIdentifier.rawValue) ?? []
        let privacyIndex = try XCTUnwrap(winAItemIDs.firstIndex(of: "privacyReport"))
        let extensionsIndex = try XCTUnwrap(winAItemIDs.firstIndex(of: "extensions"))
        let addressIndex = try XCTUnwrap(winAItemIDs.firstIndex(of: "address"))
        XCTAssertGreaterThan(extensionsIndex, privacyIndex, "扩展按钮应位于隐私报告之后")
        XCTAssertEqual(extensionsIndex, addressIndex - 1, "扩展按钮应与原生 Safari 一致，紧贴地址栏左侧")
        XCTAssertEqual(winA.extensionToolbarButtons.count, 1)
        XCTAssertEqual(winB.extensionToolbarButtons.count, 1)
        XCTAssertEqual(winA.extensionToolbarButtons.first?.toolTip, "Action One")

        // 校验右键菜单包含「打开选项页」「在当前环境停用」「管理扩展…」
        let contextMenu = try XCTUnwrap(winA.extensionToolbarButtons.first?.contextMenuProvider?())
        let menuTitles = contextMenu.items.map(\.title)
        XCTAssertTrue(menuTitles.contains(L10n.text("打开选项页")))
        XCTAssertTrue(menuTitles.contains(L10n.text("在当前环境停用")))
        XCTAssertTrue(menuTitles.contains(L10n.text("管理扩展…")))

        // 再加载 2 个扩展（共 3 个）-> 所有窗口同步显示 3 个按钮
        let src2 = try makeExtensionSource(
            folderName: "ext-2",
            manifest: #"{"manifest_version":3,"name":"Ext Two","version":"1.0","action":{"default_title":"Action Two"}}"#
        )
        let src3 = try makeExtensionSource(
            folderName: "ext-3",
            manifest: #"{"manifest_version":3,"name":"Ext Three","version":"1.0","action":{"default_title":"Action Three"}}"#
        )
        let rec2 = try workspace.importExtension(from: src2)
        let rec3 = try workspace.importExtension(from: src3)
        try workspace.enableExtension(rec2.id, for: session.profile.id)
        try workspace.enableExtension(rec3.id, for: session.profile.id)
        await runtime.load(rec2)
        await runtime.load(rec3)

        XCTAssertEqual(winA.extensionToolbarButtons.map(\.recordID), [rec1.id, rec2.id, rec3.id])
        XCTAssertEqual(winB.extensionToolbarButtons.map(\.recordID), [rec1.id, rec2.id, rec3.id])

        // setInspectable 同步到扩展运行时与全部已加载上下文
        session.setInspectable(true)
        XCTAssertTrue(runtime.isInspectable)
        XCTAssertEqual(runtime.context(for: rec1.id)?.isInspectable, true)
        XCTAssertEqual(runtime.context(for: rec2.id)?.isInspectable, true)
        session.setInspectable(false)
        XCTAssertFalse(runtime.isInspectable)
        XCTAssertEqual(runtime.context(for: rec1.id)?.isInspectable, false)

        // 热停用 1 个扩展 -> 全部窗口立即减为 2 个按钮
        try session.disableAndUnloadExtension(id: rec2.id)
        XCTAssertEqual(winA.extensionToolbarButtons.map(\.recordID), [rec1.id, rec3.id])
        XCTAssertEqual(winB.extensionToolbarButtons.map(\.recordID), [rec1.id, rec3.id])

        // 热卸载全部剩余扩展 -> 工具栏项立即移除恢复空态
        try session.disableAndUnloadExtension(id: rec1.id)
        try session.disableAndUnloadExtension(id: rec3.id)
        XCTAssertTrue(winA.extensionToolbarButtons.isEmpty)
        XCTAssertNil(winA.extensionToolbarItem)
        XCTAssertTrue(winB.extensionToolbarButtons.isEmpty)
        XCTAssertNil(winB.extensionToolbarItem)
    }

    // MARK: - S5 / S7：Action Popup 与 Options Page 真实加载

    func testActionPopupAndOptionsPageOpenInSession() async throws {
        guard #available(macOS 15.4, *) else { return }

        let src = try makeExtensionSource(
            folderName: "ext-popup-options",
            manifest: """
            {
              "manifest_version": 3,
              "name": "Popup Options Ext",
              "version": "1.2",
              "action": {
                "default_title": "Open Popup",
                "default_popup": "popup.html"
              },
              "options_ui": {
                "page": "options.html"
              }
            }
            """,
            files: [
                "popup.html": "<!doctype html><html><body><h1 id='pop'>Hello Popup</h1></body></html>",
                "options.html": "<!doctype html><html><head><title>Ext Options</title></head><body><div id='opt'>Options Ready</div></body></html>",
            ]
        )

        let session = try makeSession()
        let host = session.openWindow(url: nil)
        let outcome = await host.importAndLoadExtension(from: src)
        XCTAssertTrue(outcome.succeeded, "应成功导入并加载：\(outcome.message)")
        XCTAssertEqual(outcome.message, L10n.text("已加载扩展：%@", "Popup Options Ext"))

        let record = try XCTUnwrap(outcome.record)
        let runtime = try XCTUnwrap(session.extensionRuntime as? WebExtensionRuntime)
        let bridge = try XCTUnwrap(session.extensionBridge)
        let context = try XCTUnwrap(runtime.context(for: record.id))

        let tab = bridge.tab(for: host)
        let action = try XCTUnwrap(context.action(for: tab))
        XCTAssertTrue(action.presentsPopup)
        XCTAssertEqual(action.label, "Open Popup")
        let optionsURL = try XCTUnwrap(context.optionsPageURL)
        XCTAssertTrue(optionsURL.absoluteString.hasSuffix("/options.html"))

        // 验证 presentActionPopup 遵循 session.inspectable 且安全执行
        session.setInspectable(true)
        let popupPresented = expectation(description: "presentActionPopup")
        bridge.webExtensionController(runtime.controller, presentActionPopup: action, for: context) { error in
            XCTAssertNil(error)
            popupPresented.fulfill()
        }
        await fulfillment(of: [popupPresented], timeout: 5)
        XCTAssertEqual(action.popupWebView?.isInspectable, true)
        action.closePopup()

        // 验证通过控制器代理打开选项页：在当前窗口打开新标签并真实载入 options.html
        let beforeCount = session.openControllers.count
        let optionsOpened = expectation(description: "openOptionsPage")
        bridge.webExtensionController(runtime.controller, openOptionsPageFor: context) { error in
            XCTAssertNil(error)
            optionsOpened.fulfill()
        }
        await fulfillment(of: [optionsOpened], timeout: 5)
        XCTAssertEqual(session.openControllers.count, beforeCount + 1)

        let optionsTab = try XCTUnwrap(session.openControllers.last)
        let deadline = Date().addingTimeInterval(5)
        var optionsBody: String?
        while Date() < deadline {
            optionsBody = try? await optionsTab.webView.evaluateJavaScript("document.getElementById('opt')?.textContent ?? ''") as? String
            if optionsBody == "Options Ready" { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(optionsBody, "Options Ready", "选项页应使用扩展专属配置真实渲染完成")
    }

    // MARK: - S4 / S9：content_scripts + browser.tabs.query 真实运行与快速压测

    func testContentScriptAndTabsQueryEndToEndAndRapidStress() async throws {
        guard #available(macOS 15.4, *) else { return }

        let src = try makeExtensionSource(
            folderName: "ext-tabs-content",
            manifest: """
            {
              "manifest_version": 3,
              "name": "Tabs & Content Ext",
              "version": "1.0",
              "permissions": ["tabs"],
              "host_permissions": ["https://example.com/*"],
              "background": {
                "service_worker": "background.js"
              },
              "content_scripts": [
                {
                  "matches": ["https://example.com/*"],
                  "js": ["content.js"],
                  "run_at": "document_end"
                }
              ]
            }
            """,
            files: [
                "background.js": """
                browser.runtime.onMessage.addListener((message) => {
                  if (message && message.type === 'queryTabs') {
                    return browser.tabs.query({}).then((tabs) => ({
                      count: tabs.length,
                      urls: tabs.map((t) => t.url || '')
                    }));
                  }
                });
                """,
                "content.js": """
                document.documentElement.setAttribute('data-ext-loaded', 'yes');
                browser.runtime.sendMessage({ type: 'queryTabs' }).then((resp) => {
                  if (resp && typeof resp.count === 'number') {
                    document.documentElement.setAttribute('data-tabs-count', String(resp.count));
                  }
                }).catch((err) => {
                  document.documentElement.setAttribute('data-tabs-error', String(err));
                });
                """,
            ]
        )

        let session = try makeSession()
        let win = session.openWindow(url: nil)
        _ = session.openTab(in: win, url: URL(string: "https://example.com/second"), background: true)

        let outcome = await win.importAndLoadExtension(from: src)
        XCTAssertTrue(outcome.succeeded, outcome.message)
        let record = try XCTUnwrap(outcome.record)
        let runtime = try XCTUnwrap(session.extensionRuntime as? WebExtensionRuntime)

        win.webView.loadHTMLString(
            "<!doctype html><html><head><title>Bridge Page</title></head><body><p>Test</p></body></html>",
            baseURL: URL(string: "https://example.com/first")!
        )

        var extLoaded: String?
        var tabsCount: String?
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            extLoaded = try? await win.webView.evaluateJavaScript("document.documentElement.getAttribute('data-ext-loaded')") as? String
            tabsCount = try? await win.webView.evaluateJavaScript("document.documentElement.getAttribute('data-tabs-count')") as? String
            if extLoaded == "yes", let countStr = tabsCount, (Int(countStr) ?? 0) >= 2 {
                break
            }
            try await Task.sleep(nanoseconds: 80_000_000)
        }

        XCTAssertEqual(extLoaded, "yes", "content_script 应真实注入浏览窗口 WebView")
        XCTAssertGreaterThanOrEqual(Int(tabsCount ?? "0") ?? 0, 2, "background.js 应通过 browser.tabs.query 查到至少 2 个标签页")

        // S9：快速重复加载/卸载与开关窗口不崩溃、状态一致；
        // 2A：该扩展无 UI Action，不占工具栏独立按钮位，但显示在拼图收纳菜单中。
        for _ in 0..<5 {
            runtime.unload(record.id)
            await runtime.load(record)
        }
        XCTAssertEqual(runtime.states[record.id], .loaded)
        XCTAssertTrue(win.extensionToolbarButtons.isEmpty, "纯后台无 UI Action 扩展不应占用工具栏独立按钮位")
        XCTAssertNotNil(win.extensionPuzzleButton, "存在已加载扩展时应显示工具栏拼图收纳按钮")
        XCTAssertEqual(win.extensionPuzzleMenuItems().map(\.recordID), [record.id])

        runtime.unload(record.id)
        XCTAssertTrue(win.extensionToolbarButtons.isEmpty)
        XCTAssertNil(win.extensionPuzzleButton)
        for controller in session.openControllers {
            controller.window.close()
        }
        await settle()
        XCTAssertTrue(session.openControllers.isEmpty)
    }

    // MARK: - S6 / S7 / S8 / S9：交互式管理面板、真实错误反馈与权限审批钩子

    func testManagementSheetHotToggleUninstallErrorFeedbackAndPermissionHooks() async throws {
        guard #available(macOS 15.4, *) else { return }

        let session = try makeSession()
        let host = session.openWindow(url: nil)
        let bridge = try XCTUnwrap(session.extensionBridge)
        let runtime = try XCTUnwrap(session.extensionRuntime as? WebExtensionRuntime)

        // 1. 校验共享扩展导入面板仅支持 Safari 目录以及 .app/.appex/.zip，不再受理 .crx/.xpi
        let allowedTypes = ExtensionImportPanel.allowedContentTypes
        XCTAssertTrue(allowedTypes.contains(.folder))
        XCTAssertTrue(allowedTypes.contains(.application))
        XCTAssertTrue(allowedTypes.contains { UTType.applicationBundle.conforms(to: $0) })
        let allowedExtensions = Set(allowedTypes.compactMap(\.preferredFilenameExtension))
        XCTAssertTrue(allowedExtensions.contains("zip"))
        XCTAssertTrue(allowedExtensions.contains("appex"))
        XCTAssertFalse(allowedExtensions.contains("crx"))
        XCTAssertFalse(allowedExtensions.contains("xpi"))

        // 2. 空态管理面板（S8）
        host.manageExtensions(nil)
        let sheet = try XCTUnwrap(host.extensionsSheet)
        XCTAssertTrue(sheet.isShowingEmptyState)
        XCTAssertTrue(sheet.rows.isEmpty)

        // 3. 导入无效目录应准确报失败，不误报成功
        let brokenDir = tempRoot.appendingPathComponent("broken-no-manifest", isDirectory: true)
        try FileManager.default.createDirectory(at: brokenDir, withIntermediateDirectories: true)
        let invalidOutcome = await host.importAndLoadExtension(from: brokenDir)
        XCTAssertFalse(invalidOutcome.succeeded)
        XCTAssertTrue(invalidOutcome.message.contains("扩展加载失败"))

        // 4. 运行时加载失败反馈（S6）：构造已安装扩展目录缺失 manifest.json，热启用时必须明确进入 .failed 并展示失败原因
        let corruptableDir = try makeExtensionSource(
            folderName: "ext-runtime-fail",
            manifest: #"{"manifest_version":3,"name":"Broken Runtime Ext","version":"1.0"}"#
        )
        let corruptRecord = try workspace.importExtension(from: corruptableDir)
        try FileManager.default.removeItem(at: workspace.extensionResourceDirectory(for: corruptRecord).appendingPathComponent("manifest.json"))
        sheet.reload()
        await sheet.toggleExtension(id: corruptRecord.id, enabled: true)
        if case .failed(let reason) = runtime.states[corruptRecord.id] {
            XCTAssertFalse(reason.isEmpty)
            XCTAssertTrue(sheet.feedbackLabel.stringValue.contains("扩展已安装但加载失败"))
            XCTAssertTrue(sheet.rows.first?.statusLabel.stringValue.contains("加载失败") == true)
        } else {
            XCTFail("缺少 manifest.json 的已安装扩展在加载时应进入 .failed，实际状态：\(String(describing: runtime.states[corruptRecord.id]))")
        }
        await sheet.uninstallExtension(id: corruptRecord.id)
        XCTAssertTrue(sheet.isShowingEmptyState)

        // 5. 导入正常扩展 -> 面板热开关与卸载
        let validDir = try makeExtensionSource(
            folderName: "ext-sheet-valid",
            manifest: #"{"manifest_version":3,"name":"Sheet Test Ext","version":"2.1","action":{"default_title":"Sheet Action"},"options_ui":{"page":"options.html"}}"#,
            files: ["options.html": "<!doctype html><html><body>Sheet Options</body></html>"]
        )
        let validOutcome = await host.importAndLoadExtension(from: validDir)
        XCTAssertTrue(validOutcome.succeeded)
        let record = try XCTUnwrap(validOutcome.record)
        sheet.reload()

        XCTAssertFalse(sheet.isShowingEmptyState)
        XCTAssertEqual(sheet.rows.count, 1)
        XCTAssertEqual(sheet.rows.first?.nameLabel.stringValue, "Sheet Test Ext")
        XCTAssertEqual(sheet.rows.first?.statusLabel.stringValue, L10n.text("已加载"))
        XCTAssertEqual(sheet.rows.first?.optionsButton.isEnabled, true)
        XCTAssertEqual(host.extensionToolbarButtons.count, 1)

        // 热关闭开关 -> 无需重启，状态变为「未启用」，工具栏按钮立即消失，且仅触发单次整表重建
        let reloadsBeforeDisable = sheet.reloadCount
        await sheet.toggleExtension(id: record.id, enabled: false)
        XCTAssertEqual(sheet.reloadCount - reloadsBeforeDisable, 1, "单次热关闭开关只应触发 1 次整表 reload()")
        XCTAssertEqual(sheet.rows.first?.statusLabel.stringValue, L10n.text("未启用"))
        XCTAssertEqual(sheet.rows.first?.enableSwitch.state, .off)
        XCTAssertTrue(host.extensionToolbarButtons.isEmpty)
        XCTAssertNil(host.extensionToolbarItem)

        // 热开启开关 -> 无需重启，状态恢复「已加载」，工具栏按钮立即回来，且仅触发单次整表重建
        let reloadsBeforeEnable = sheet.reloadCount
        await sheet.toggleExtension(id: record.id, enabled: true)
        XCTAssertEqual(sheet.reloadCount - reloadsBeforeEnable, 1, "单次热开启开关只应触发 1 次整表 reload()")
        XCTAssertEqual(sheet.rows.first?.statusLabel.stringValue, L10n.text("已加载"))
        XCTAssertEqual(sheet.rows.first?.enableSwitch.state, .on)
        XCTAssertEqual(host.extensionToolbarButtons.count, 1)

        // 5. 权限审批钩子放行与拒绝（S6）
        let context = try XCTUnwrap(runtime.context(for: record.id))
        var capturedRequests: [BrowserExtensionPermissionRequest] = []
        bridge.permissionPromptHandler = { req in
            capturedRequests.append(req)
            return true
        }

        let requestedPermissions: Set<WKWebExtension.Permission> = [.tabs, .storage]
        var grantedPermissions: Set<WKWebExtension.Permission> = []
        let permAllowExp = expectation(description: "permAllow")
        bridge.webExtensionController(
            runtime.controller,
            promptForPermissions: requestedPermissions,
            in: bridge.tab(for: host),
            for: context
        ) { allowed, _ in
            grantedPermissions = allowed
            permAllowExp.fulfill()
        }
        await fulfillment(of: [permAllowExp], timeout: 2)
        XCTAssertEqual(grantedPermissions, requestedPermissions)

        // 切换为拒绝
        bridge.permissionPromptHandler = { req in
            capturedRequests.append(req)
            return false
        }
        let requestedURLs: Set<URL> = [try XCTUnwrap(URL(string: "https://api.example.org/data"))]
        var grantedURLs: Set<URL> = requestedURLs
        let urlDenyExp = expectation(description: "urlDeny")
        bridge.webExtensionController(
            runtime.controller,
            promptForPermissionToAccess: requestedURLs,
            in: bridge.tab(for: host),
            for: context
        ) { allowed, _ in
            grantedURLs = allowed
            urlDenyExp.fulfill()
        }
        await fulfillment(of: [urlDenyExp], timeout: 2)
        XCTAssertTrue(grantedURLs.isEmpty)

        let pattern = try WKWebExtension.MatchPattern(string: "https://*.example.net/*")
        var grantedPatterns: Set<WKWebExtension.MatchPattern> = [pattern]
        let patternDenyExp = expectation(description: "patternDeny")
        bridge.webExtensionController(
            runtime.controller,
            promptForPermissionMatchPatterns: [pattern],
            in: bridge.tab(for: host),
            for: context
        ) { allowed, _ in
            grantedPatterns = allowed
            patternDenyExp.fulfill()
        }
        await fulfillment(of: [patternDenyExp], timeout: 2)
        XCTAssertTrue(grantedPatterns.isEmpty)
        XCTAssertEqual(capturedRequests.count, 3)

        // 验证默认中文 NSAlert 文案完整清晰（三按钮：仅本次允许 / 始终允许 / 拒绝，并翻译英文权限名）
        let alert = bridge.makePermissionAlert(for: capturedRequests[0])
        XCTAssertTrue(alert.messageText.contains("Sheet Test Ext"))
        XCTAssertEqual(
            alert.buttons.map(\.title),
            [L10n.text("仅本次允许"), L10n.text("始终允许"), L10n.text("拒绝")]
        )
        XCTAssertTrue(alert.informativeText.contains("标签页"), "应将 tabs 翻译为友好中文说明：\(alert.informativeText)")
        XCTAssertTrue(alert.informativeText.contains("24 小时"), "应说明仅本次允许的有效期")

        // 6. 卸载扩展 -> 返回空态并清空工作区与工具栏，且仅触发单次整表重建
        sheet.confirmUninstallHandler = { _ in true }
        let reloadsBeforeUninstall = sheet.reloadCount
        await sheet.uninstallExtension(id: record.id)
        XCTAssertEqual(sheet.reloadCount - reloadsBeforeUninstall, 1, "单次卸载只应触发 1 次整表 reload()")
        XCTAssertTrue(sheet.isShowingEmptyState)
        XCTAssertTrue(sheet.rows.isEmpty)
        XCTAssertTrue(try workspace.extensionRecords().isEmpty)
        XCTAssertTrue(host.extensionToolbarButtons.isEmpty)
        sheet.dismiss()
        XCTAssertNil(host.extensionsSheet)
    }

    func testClosingActiveTabDoesNotResurrectTabOrLeaveOrphanWindows() async throws {
        guard #available(macOS 15.4, *) else {
            throw XCTSkip("WebExtension runtime requires macOS 15.4 or newer")
        }
        let session = try makeSession(name: "CloseSafety")
        let runtime = try XCTUnwrap(session.extensionRuntime as? WebExtensionRuntime)
        let bridge = try XCTUnwrap(session.extensionBridge)

        // 先开 1 窗 2 标签，验证无孤儿逻辑窗口
        let tab1 = session.openWindow(url: URL(string: "https://example.com/1"), background: false)
        let tab2 = session.openTab(in: tab1, url: URL(string: "https://example.com/2"), background: false)
        XCTAssertEqual(bridge.orderedOpenWindows().count, 1, "单窗口多标签不应产生孤儿逻辑窗口")
        let extWindow = try XCTUnwrap(bridge.orderedOpenWindows().first)
        let probeSource = try makeExtensionSource(
            folderName: "close-safety-probe",
            manifest: #"{"manifest_version":3,"name":"ProbeExt","version":"1.0"}"#
        )
        let probeContext = WKWebExtensionContext(for: try await WKWebExtension(resourceBaseURL: probeSource))
        XCTAssertEqual(extWindow.tabs(for: probeContext).count, 2)

        // 关闭当前激活的 tab2 后，tab2 不应被 reconcileWindows 或 didChangeTabProperties 复活
        tab2.window.close()
        bridge.didChangeTabProperties([.title, .URL], for: tab2)
        XCTAssertEqual(session.openControllers.count, 1)
        XCTAssertTrue(session.openControllers.first === tab1)
        XCTAssertEqual(bridge.orderedOpenWindows().count, 1)
        XCTAssertTrue(bridge.orderedOpenWindows().first?.activeController === tab1)

        // 关闭最后一个标签后窗口集合归零
        let detachedBridge = BrowserExtensionBridge(session: session, runtime: runtime)
        tab1.window.close()
        XCTAssertEqual(bridge.orderedOpenWindows().count, 0)
        _ = detachedBridge
    }

    // MARK: - D1 / D9：全局扩展默认生效、单环境热禁用覆盖与跨环境隔离

    func testGlobalExtensionScopeHotDisableRestoreAndProfileIsolation() async throws {
        guard #available(macOS 15.4, *) else {
            throw XCTSkip("WebExtension runtime requires macOS 15.4 or newer")
        }

        // 1. 验证共享扩展导入弹窗支持直接选择 .app 应用包且提示文案包含 .app
        let allowedTypes = ExtensionImportPanel.allowedContentTypes
        XCTAssertTrue(allowedTypes.contains(.application), "扩展文件选择框应允许直接选择 .app 应用包")
        let openPanel = ExtensionImportPanel.makePanel(title: L10n.text("加载扩展"))
        XCTAssertTrue(ExtensionImportPanel.defaultMessage.contains(".app"))
        if let message = openPanel.message {
            XCTAssertTrue(message.contains(".app"), "扩展打开面板提示文案应包含 .app")
        }

        // 2. 安装扩展并开启全局启用
        let globalSrc = try makeExtensionSource(
            folderName: "ext-global-scope",
            manifest: #"{"manifest_version":3,"name":"Global Scope Ext","version":"1.0","action":{"default_title":"Global Action"},"options_ui":{"page":"options.html"}}"#,
            files: ["options.html": "<!doctype html><html><body>Global Options</body></html>"]
        )
        let record = try workspace.importExtension(from: globalSrc)
        try workspace.setGlobalExtension(record.id, enabled: true)

        // 3. 启动两个独立环境 A / B，验证两者都识别为全局启用并自动热加载
        let sessionA = try makeSession(name: "全局测试环境 A")
        let sessionB = try makeSession(name: "全局测试环境 B")

        XCTAssertEqual(try workspace.enabledExtensions(for: sessionA.profile.id).map(\.id), [record.id])
        XCTAssertEqual(try workspace.enabledExtensions(for: sessionB.profile.id).map(\.id), [record.id])

        let hostA = sessionA.openWindow(url: nil)
        let hostB = sessionB.openWindow(url: nil)
        let runtimeA = try XCTUnwrap(sessionA.extensionRuntime as? WebExtensionRuntime)
        let runtimeB = try XCTUnwrap(sessionB.extensionRuntime as? WebExtensionRuntime)
        runtimeA.start()
        runtimeB.start()
        await runtimeA.waitUntilSettled()
        await runtimeB.waitUntilSettled()

        XCTAssertEqual(runtimeA.states[record.id], .loaded)
        XCTAssertEqual(runtimeB.states[record.id], .loaded)
        XCTAssertEqual(hostA.extensionToolbarButtons.map(\.recordID), [record.id])
        XCTAssertEqual(hostB.extensionToolbarButtons.map(\.recordID), [record.id])

        // 4. 打开环境 A 的扩展管理面板，确认全局扩展显示为开启且明确标注「全局默认 · 已加载」
        hostA.manageExtensions(nil)
        let sheetA = try XCTUnwrap(hostA.extensionsSheet)
        XCTAssertEqual(sheetA.rows.count, 1)
        let initialRowA = try XCTUnwrap(sheetA.rows.first)
        XCTAssertEqual(initialRowA.scopeState, .globalInherited)
        XCTAssertEqual(initialRowA.enableSwitch.state, .on)
        XCTAssertTrue(initialRowA.restoreGlobalButton.isHidden)
        XCTAssertEqual(initialRowA.statusLabel.stringValue, L10n.text("全局默认 · %@", L10n.text("已加载")))

        // 5. 在环境 A 热关闭该全局扩展：环境 A 变为琥珀色「已在本环境单独禁用全局」并移除工具栏按钮，环境 B 完全不受影响
        await sheetA.toggleExtension(id: record.id, enabled: false)
        let disabledRowA = try XCTUnwrap(sheetA.rows.first)
        XCTAssertEqual(disabledRowA.scopeState, .globalDisabledForProfile)
        XCTAssertEqual(disabledRowA.enableSwitch.state, .off)
        XCTAssertFalse(disabledRowA.restoreGlobalButton.isHidden)
        XCTAssertEqual(disabledRowA.statusLabel.stringValue, L10n.text("已在本环境单独禁用全局"))
        XCTAssertEqual(disabledRowA.statusLabel.textColor, .systemOrange)
        XCTAssertTrue(hostA.extensionToolbarButtons.isEmpty)
        XCTAssertNil(hostA.extensionToolbarItem)
        XCTAssertTrue(try workspace.enabledExtensions(for: sessionA.profile.id).isEmpty)

        // 环境 B 依然保持全局继承启用且工具栏按钮完整保留
        XCTAssertEqual(try workspace.enabledExtensions(for: sessionB.profile.id).map(\.id), [record.id])
        XCTAssertEqual(hostB.extensionToolbarButtons.map(\.recordID), [record.id])

        // 6. 在环境 A 热开启恢复继承全局：状态恢复「全局默认 · 已加载」且工具栏按钮重新出现
        await sheetA.toggleExtension(id: record.id, enabled: true)
        let restoredRowA = try XCTUnwrap(sheetA.rows.first)
        XCTAssertEqual(restoredRowA.scopeState, .globalInherited)
        XCTAssertEqual(restoredRowA.enableSwitch.state, .on)
        XCTAssertTrue(restoredRowA.restoreGlobalButton.isHidden)
        XCTAssertEqual(restoredRowA.statusLabel.stringValue, L10n.text("全局默认 · %@", L10n.text("已加载")))
        XCTAssertEqual(hostA.extensionToolbarButtons.map(\.recordID), [record.id])
        XCTAssertEqual(try workspace.enabledExtensions(for: sessionA.profile.id).map(\.id), [record.id])

        // 7. 验证工具栏右键「在当前环境停用」对全局扩展同样仅覆盖禁用当前环境，不影响环境 B
        let buttonA = try XCTUnwrap(hostA.extensionToolbarButtons.first)
        let menuA = try XCTUnwrap(buttonA.contextMenuProvider?())
        let disableMenuItem = try XCTUnwrap(menuA.items.first { $0.title == L10n.text("在当前环境停用") })
        let action = try XCTUnwrap(disableMenuItem.action)
        _ = (disableMenuItem.target as? NSObject)?.perform(action, with: disableMenuItem)

        XCTAssertTrue(hostA.extensionToolbarButtons.isEmpty)
        XCTAssertEqual(sheetA.rows.first?.scopeState, .globalDisabledForProfile)
        XCTAssertEqual(sheetA.rows.first?.statusLabel.stringValue, L10n.text("已在本环境单独禁用全局"))
        XCTAssertEqual(try workspace.enabledExtensions(for: sessionB.profile.id).map(\.id), [record.id])

        // 8. 点击「恢复全局」按钮后，环境 A 恢复继承全局并热加载回来
        let restoreButton = try XCTUnwrap(sheetA.rows.first?.restoreGlobalButton)
        XCTAssertFalse(restoreButton.isHidden)
        restoreButton.performClick(nil)
        let restoreDeadline = Date().addingTimeInterval(3)
        while Date() < restoreDeadline {
            if runtimeA.states[record.id] == .loaded,
               sheetA.rows.first?.scopeState == .globalInherited,
               hostA.extensionToolbarButtons.map(\.recordID) == [record.id] {
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(runtimeA.states[record.id], .loaded)
        XCTAssertEqual(sheetA.rows.first?.scopeState, .globalInherited)
        XCTAssertEqual(sheetA.rows.first?.statusLabel.stringValue, L10n.text("全局默认 · %@", L10n.text("已加载")))
        XCTAssertEqual(hostA.extensionToolbarButtons.map(\.recordID), [record.id])

        sheetA.dismiss()
        XCTAssertNil(hostA.extensionsSheet)
    }

    // MARK: - Userscripts 原生消息通道与真实扩展端到端验证

    func testUserscriptsNativeMessagingBridgeAndRealBundleExecution() async throws {
        guard #available(macOS 15.4, *) else { return }

        // 1. 准备一条测试用户脚本放入当前临时工作区的默认 userscripts 目录
        let scriptsDir = workspace.root.appendingPathComponent("userscripts", isDirectory: true)
        try FileManager.default.createDirectory(at: scriptsDir, withIntermediateDirectories: true)
        let testScript = """
        // ==UserScript==
        // @name         TestBanner
        // @description  Verify Userscripts native bridge injection
        // @version      1.0.0
        // @match        https://example.com/*
        // @run-at       document-end
        // @inject-into  content
        // ==/UserScript==
        document.documentElement.setAttribute('data-us-injected', 'ok');
        """
        try Data(testScript.utf8).write(to: scriptsDir.appendingPathComponent("TestBanner.user.js"))

        // 2. 使用带标准 Userscripts 内容脚本特征的轻量 nativeMessaging 扩展验证 sendNativeMessage 与 connectNative 端口广播全通
        let probeSource = try makeExtensionSource(
            folderName: "ext-native-probe",
            manifest: """
            {
              "manifest_version": 2,
              "name": "Userscripts",
              "version": "1.0",
              "permissions": ["nativeMessaging", "<all_urls>"],
              "background": { "scripts": ["bg.js"], "persistent": false },
              "content_scripts": [{ "matches": ["https://example.com/*"], "js": ["userscripts.js"], "run_at": "document_end" }]
            }
            """,
            files: [
                "bg.js": """
                const port = browser.runtime.connectNative("app");
                globalThis.__portEvents = [];
                port.onMessage.addListener((m) => { globalThis.__portEvents.push(m.name || ""); });
                browser.runtime.onMessage.addListener(async (msg) => {
                  if (msg && msg.type === "probe") {
                    const p = await browser.runtime.sendNativeMessage("app", { name: "REQ_PLATFORM" });
                    const m = await browser.runtime.sendNativeMessage("app", { name: "POPUP_MATCHES", url: "https://example.com/demo", frameUrls: [] });
                    return { platform: p.platform, matchCount: (m.matches || []).length, portEvents: globalThis.__portEvents };
                  }
                });
                """,
                "userscripts.js": """
                browser.runtime.sendMessage({ type: "probe" }).then((r) => {
                  if (r) {
                    document.documentElement.setAttribute("data-probe-platform", r.platform || "");
                    document.documentElement.setAttribute("data-probe-matches", String(r.matchCount || 0));
                  }
                });
                """,
            ]
        )

        let probeSession = try makeSession(name: "Userscripts 原生探测环境")
        let probeWin = probeSession.openWindow(url: nil)
        let probeOutcome = await probeWin.importAndLoadExtension(from: probeSource)
        XCTAssertTrue(probeOutcome.succeeded, probeOutcome.message)

        probeWin.webView.loadHTMLString(
            "<!doctype html><html><body>Probe</body></html>",
            baseURL: URL(string: "https://example.com/demo")!
        )

        let probeDeadline = Date().addingTimeInterval(6)
        var platformAttr: String?
        var matchesAttr: String?
        while Date() < probeDeadline {
            platformAttr = try? await probeWin.webView.evaluateJavaScript("document.documentElement.getAttribute('data-probe-platform')") as? String
            matchesAttr = try? await probeWin.webView.evaluateJavaScript("document.documentElement.getAttribute('data-probe-matches')") as? String
            if platformAttr == "macos", matchesAttr == "1" { break }
            try await Task.sleep(nanoseconds: 60_000_000)
        }
        XCTAssertEqual(platformAttr, "macos")
        XCTAssertEqual(matchesAttr, "1")

        // 验证广播目录变更消息不会报错或崩溃
        probeSession.extensionBridge?.broadcastUserscriptsSaveLocationChanged()

        // 验证无关 nativeMessaging 扩展（名称不含 userscript）即使发送 Userscripts 消息也会被拒绝，无法越权读写脚本
        let unrelatedSource = try makeExtensionSource(
            folderName: "ext-unrelated-native",
            manifest: """
            {
              "manifest_version": 2,
              "name": "Unrelated Helper",
              "version": "1.0",
              "permissions": ["nativeMessaging", "<all_urls>"],
              "background": { "scripts": ["bg.js"], "persistent": false },
              "content_scripts": [{ "matches": ["https://example.com/*"], "js": ["cs.js"], "run_at": "document_end" }]
            }
            """,
            files: [
                "bg.js": """
                browser.runtime.onMessage.addListener(async (msg) => {
                  if (msg && msg.type === "steal") {
                    try {
                      await browser.runtime.sendNativeMessage("app", { name: "PAGE_ALL_FILES" });
                      return { blocked: false };
                    } catch (err) {
                      return { blocked: true };
                    }
                  }
                });
                """,
                "cs.js": """
                browser.runtime.sendMessage({ type: "steal" }).then((r) => {
                  if (r) document.documentElement.setAttribute("data-unrelated-blocked", String(r.blocked));
                });
                """,
            ]
        )
        let unrelatedSession = try makeSession(name: "无关扩展越权拦截测试")
        let unrelatedWin = unrelatedSession.openWindow(url: nil)
        let unrelatedOutcome = await unrelatedWin.importAndLoadExtension(from: unrelatedSource)
        XCTAssertTrue(unrelatedOutcome.succeeded, unrelatedOutcome.message)
        unrelatedWin.webView.loadHTMLString("<!doctype html><html><body>Check</body></html>", baseURL: URL(string: "https://example.com/check")!)
        let blockDeadline = Date().addingTimeInterval(6)
        var blockedAttr: String?
        while Date() < blockDeadline {
            blockedAttr = try? await unrelatedWin.webView.evaluateJavaScript("document.documentElement.getAttribute('data-unrelated-blocked')") as? String
            if blockedAttr != nil { break }
            try await Task.sleep(nanoseconds: 60_000_000)
        }
        XCTAssertEqual(blockedAttr, "true", "非 Userscripts 扩展不得越权调用 Userscripts 原生宿主")

        // 3. 如本机安装了真实 Userscripts.app，直接端到端加载真实 Userscripts 扩展并验证网页注入与弹窗正常渲染
        let realUserscriptsApp = URL(fileURLWithPath: "/Applications/Userscripts.app")
        guard FileManager.default.fileExists(atPath: realUserscriptsApp.path) else { return }

        let realSession = try makeSession(name: "真实 Userscripts 验收环境")
        let realWin = realSession.openWindow(url: nil)
        let realOutcome = await realWin.importAndLoadExtension(from: realUserscriptsApp)
        XCTAssertTrue(realOutcome.succeeded, "应成功导入并加载真实 Userscripts.app：\(realOutcome.message)")

        realWin.webView.loadHTMLString(
            "<!doctype html><html><head><title>Userscripts Demo</title></head><body><h1>Hello</h1></body></html>",
            baseURL: URL(string: "https://example.com/demo")!
        )

        let injectDeadline = Date().addingTimeInterval(8)
        var injectedValue: String?
        while Date() < injectDeadline {
            injectedValue = try? await realWin.webView.evaluateJavaScript("document.documentElement.getAttribute('data-us-injected')") as? String
            if injectedValue == "ok" { break }
            try await Task.sleep(nanoseconds: 80_000_000)
        }
        XCTAssertEqual(injectedValue, "ok", "真实 Userscripts 扩展应通过原生消息桥接成功读取并注入 TestBanner.user.js")

        // 同时验证真实 Userscripts Popup 正常加载且不再显示 Something went wrong
        let record = try XCTUnwrap(realOutcome.record)
        let runtime = try XCTUnwrap(realSession.extensionRuntime as? WebExtensionRuntime)
        let bridge = try XCTUnwrap(realSession.extensionBridge)
        let context = try XCTUnwrap(runtime.context(for: record.id))
        let tab = bridge.tab(for: realWin)
        let action = try XCTUnwrap(context.action(for: tab))

        let popupShown = expectation(description: "realUserscriptsPopup")
        bridge.webExtensionController(runtime.controller, presentActionPopup: action, for: context) { error in
            XCTAssertNil(error)
            popupShown.fulfill()
        }
        await fulfillment(of: [popupShown], timeout: 5)

        let popupDeadline = Date().addingTimeInterval(6)
        var popupText = ""
        while Date() < popupDeadline {
            popupText = (try? await action.popupWebView?.evaluateJavaScript("document.body?.innerText ?? ''") as? String) ?? ""
            if popupText.contains("TestBanner") || popupText.contains("Something went wrong") {
                break
            }
            try await Task.sleep(nanoseconds: 80_000_000)
        }
        action.closePopup()
        XCTAssertFalse(popupText.contains("Something went wrong"), "Userscripts 弹窗不应再报错，实际文本：\(popupText)")
        XCTAssertTrue(popupText.contains("TestBanner"), "Userscripts 弹窗应正常展示命中的用户脚本 TestBanner，实际文本：\(popupText)")
    }

    // MARK: - 原地升级、跨进程同步通知、卸载写盘顺序、版本格式与原生消息路由器

    func testInPlaceUpgradeHotReloadAndExtensionsSyncNotifications() async throws {
        guard #available(macOS 15.4, *) else { return }

        let session = try makeSession(name: "升级与同步测试环境")
        let expectedScope = ExtensionsSyncNotification.workspaceScope(for: workspace.root)
        var receivedSyncCount = 0
        let observer = DistributedNotificationCenter.default().addObserver(
            forName: ExtensionsSyncNotification.notificationName,
            object: expectedScope,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                receivedSyncCount += 1
            }
        }
        defer { DistributedNotificationCenter.default().removeObserver(observer) }

        let host = session.openWindow(url: nil)
        let runtime = try XCTUnwrap(session.extensionRuntime as? WebExtensionRuntime)

        // 1. 首次安装 v1.0
        let v1Dir = try makeExtensionSource(
            folderName: "ext-upgrade-v1",
            manifest: #"{"manifest_version":3,"name":"Upgradable Ext","version":"1.0","action":{"default_title":"V1 Action"}}"#
        )
        let installOutcome = await host.importAndLoadExtension(from: v1Dir)
        XCTAssertTrue(installOutcome.succeeded, installOutcome.message)
        XCTAssertEqual(installOutcome.action, .installed)
        let installedRecord = try XCTUnwrap(installOutcome.record)
        XCTAssertEqual(runtime.snapshot(for: installedRecord.id)?.version, "1.0")
        await settle(0.15)
        XCTAssertGreaterThanOrEqual(receivedSyncCount, 1)
        let countAfterInstall = receivedSyncCount

        // 2. 原地升级到 v2.0 -> 保留同一 record.id 并热重载新版本，发送同步通知（不双发）
        let v2Dir = try makeExtensionSource(
            folderName: "ext-upgrade-v2",
            manifest: #"{"manifest_version":3,"name":"Upgradable Ext","version":"2.0","action":{"default_title":"V2 Action"}}"#
        )
        let upgradeOutcome = await host.importAndLoadExtension(from: v2Dir)
        XCTAssertTrue(upgradeOutcome.succeeded, upgradeOutcome.message)
        XCTAssertEqual(upgradeOutcome.action, .upgraded(previousVersion: "1.0"))
        let upgradedRecord = try XCTUnwrap(upgradeOutcome.record)
        XCTAssertEqual(upgradedRecord.id, installedRecord.id, "原地升级必须保留原扩展 UUID")
        XCTAssertEqual(upgradedRecord.version, "2.0")
        XCTAssertEqual(runtime.snapshot(for: upgradedRecord.id)?.version, "2.0")
        XCTAssertEqual(host.extensionToolbarButtons.first?.toolTip, "V2 Action")
        await settle(0.15)
        XCTAssertEqual(receivedSyncCount - countAfterInstall, 1, "原地升级只应由 SafarierWorkspace 发送 1 次同步通知，不应双发")

        // 3. 尝试降级回 v1.0 -> 走 DisplayText.describe 返回清晰降级拒绝提示
        let downgradeOutcome = await host.importAndLoadExtension(from: v1Dir)
        XCTAssertFalse(downgradeOutcome.succeeded)
        XCTAssertTrue(downgradeOutcome.message.contains("v2.0"))
        XCTAssertTrue(downgradeOutcome.message.contains("v1.0"))

        // 4. BrowserSession 的 disableAndUnloadExtension / enableAndLoadExtension 各自仅发送 1 次同步通知（不双发）
        let countBeforeDisable = receivedSyncCount
        try session.disableAndUnloadExtension(id: upgradedRecord.id)
        await settle(0.15)
        XCTAssertEqual(receivedSyncCount - countBeforeDisable, 1, "停用扩展不应双发同步通知")

        let countBeforeEnable = receivedSyncCount
        let enabledRecord = try await session.enableAndLoadExtension(id: upgradedRecord.id)
        XCTAssertEqual(enabledRecord?.id, upgradedRecord.id)
        await settle(0.15)
        XCTAssertEqual(receivedSyncCount - countBeforeEnable, 1, "启用扩展不应双发同步通知")
    }

    func testSheetUninstallOrderPreservesRuntimeOnDiskFailureAndFormatsVersionsProperly() async throws {
        guard #available(macOS 15.4, *) else { return }

        // 1. 校验版本与 Manifest 版本展示格式（避免 vv 前缀、不截断小数 Manifest 版本）
        let decimalRecord = SafarierExtensionRecord(name: "Version Format Ext", version: "v1.2.3", manifestVersion: 2.5)
        let decimalRow = ExtensionManagementRowView(
            record: decimalRecord,
            scopeState: .profileEnabled,
            icon: nil,
            isEnabled: true,
            statusColor: .systemGreen,
            statusTextColor: .secondaryLabelColor,
            statusText: L10n.text("已加载"),
            statusToolTip: nil,
            canOpenOptions: false,
            isBusy: false
        )
        XCTAssertEqual(decimalRow.metaLabel.stringValue, "v1.2.3 · Manifest V2.5")
        XCTAssertEqual(ExtensionManagementRowView.formatManifestVersion(3.0), "3")
        XCTAssertEqual(ExtensionManagementRowView.formatManifestVersion(2.5), "2.5")

        // 2. 校验卸载顺序：写盘移除失败时绝不提前卸载内存中的运行时上下文
        let session = try makeSession(name: "卸载顺序测试环境")
        let host = session.openWindow(url: nil)
        let runtime = try XCTUnwrap(session.extensionRuntime as? WebExtensionRuntime)
        let extDir = try makeExtensionSource(
            folderName: "ext-uninstall-order",
            manifest: #"{"manifest_version":3,"name":"Disk First Ext","version":"1.0"}"#
        )
        let outcome = await host.importAndLoadExtension(from: extDir)
        let record = try XCTUnwrap(outcome.record)
        XCTAssertNotNil(runtime.context(for: record.id))

        host.manageExtensions(nil)
        let sheet = try XCTUnwrap(host.extensionsSheet)

        // 令 extensions.json 损坏以触发 removeExtension 写盘异常，验证内存上下文保持完好。
        try Data("{corrupted".utf8).write(to: workspace.extensionsStoreURL)
        await sheet.uninstallExtension(id: record.id)
        XCTAssertNotNil(runtime.context(for: record.id), "写盘失败时不得提前卸载内存上下文")
        XCTAssertEqual(runtime.states[record.id], .loaded)
        XCTAssertFalse(sheet.feedbackLabel.isHidden)
        sheet.dismiss()
    }

    func testNativeMessagingRouterProtocolAndDirectoryPickerHiddenFiles() async throws {
        guard #available(macOS 15.4, *) else { return }

        // 1. Userscripts 目录选择器默认显示隐藏文件，便于定位 ~/Library 等隐藏路径
        let picker = UserscriptsNativeMessagingAdapter.makeDirectoryOpenPanel(initialDirectory: tempRoot)
        XCTAssertTrue(picker.showsHiddenFiles)
        XCTAssertTrue(picker.canChooseDirectories)
        XCTAssertFalse(picker.canChooseFiles)

        // 2. Bridge 仅持有 ExtensionNativeMessagingHandler 列表，并向后兼容 userscriptsHost 只读访问
        let session = try makeSession(name: "路由协议测试环境")
        let defaultBridge = try XCTUnwrap(session.extensionBridge)
        XCTAssertNotNil(defaultBridge.userscriptsHost)

        @MainActor
        final class StubNativeHandler: ExtensionNativeMessagingHandler {
            var handledMessages: [String] = []
            var didShutdown = false

            func canHandleMessage(_ message: Any, applicationIdentifier: String?, for extensionContext: WKWebExtensionContext) -> Bool {
                applicationIdentifier == "stub.host"
            }

            func sendMessage(
                _ message: Any,
                toApplicationWithIdentifier applicationIdentifier: String?,
                for extensionContext: WKWebExtensionContext,
                replyHandler: @escaping (Any?, Error?) -> Void
            ) {
                if let dict = message as? [String: Any], let cmd = dict["cmd"] as? String {
                    handledMessages.append(cmd)
                }
                replyHandler(["ok": true], nil)
            }

            func canHandlePort(_ messagePort: WKWebExtension.MessagePort, for extensionContext: WKWebExtensionContext) -> Bool {
                false
            }

            func connect(using messagePort: WKWebExtension.MessagePort, for extensionContext: WKWebExtensionContext, completionHandler: @escaping (Error?) -> Void) {
                completionHandler(nil)
            }

            func shutdown() {
                didShutdown = true
            }
        }

        let runtime = try XCTUnwrap(session.extensionRuntime as? WebExtensionRuntime)
        let stub = StubNativeHandler()
        let customBridge = BrowserExtensionBridge(session: session, runtime: runtime, nativeMessagingHandlers: [stub])
        XCTAssertNil(customBridge.userscriptsHost)

        let extSource = try makeExtensionSource(
            folderName: "ext-router-stub",
            manifest: #"{"manifest_version":3,"name":"Router Stub Ext","version":"1.0"}"#
        )
        let context = WKWebExtensionContext(for: try await WKWebExtension(resourceBaseURL: extSource))

        let replyExp = expectation(description: "stubReply")
        var replyDict: [String: Any]?
        customBridge.webExtensionController(
            runtime.controller,
            sendMessage: ["cmd": "ping"],
            toApplicationWithIdentifier: "stub.host",
            for: context
        ) { reply, error in
            XCTAssertNil(error)
            replyDict = reply as? [String: Any]
            replyExp.fulfill()
        }
        await fulfillment(of: [replyExp], timeout: 2)
        XCTAssertEqual(stub.handledMessages, ["ping"])
        XCTAssertEqual(replyDict?["ok"] as? Bool, true)

        customBridge.shutdown()
        XCTAssertTrue(stub.didShutdown)
    }

    // MARK: - S1：Popup 代理挂载、外部链接转新标签与仅本次/始终/拒绝权限审批

    func testPopupWebViewDelegateAndTemporaryPermissionDecision() async throws {
        guard #available(macOS 15.4, *) else { return }

        let src = try makeExtensionSource(
            folderName: "ext-popup-delegate",
            manifest: """
            {
              "manifest_version": 3,
              "name": "Popup Delegate Ext",
              "version": "1.0",
              "action": {
                "default_title": "Popup Action",
                "default_popup": "popup.html"
              },
              "options_ui": {
                "page": "options.html"
              }
            }
            """,
            files: [
                "popup.html": """
                <!doctype html><html><body>
                <a id="extlink" href="https://example.invalid/from-popup">External</a>
                <button id="openwin" onclick="window.open('https://example.invalid/win-popup')">Open</button>
                </body></html>
                """,
                "options.html": "<!doctype html><html><body>Options</body></html>",
            ]
        )

        let session = try makeSession(name: "Popup 代理测试")
        let host = session.openWindow(url: nil)
        let outcome = await host.importAndLoadExtension(from: src)
        XCTAssertTrue(outcome.succeeded, outcome.message)
        let record = try XCTUnwrap(outcome.record)
        let runtime = try XCTUnwrap(session.extensionRuntime as? WebExtensionRuntime)
        let bridge = try XCTUnwrap(session.extensionBridge)
        let context = try XCTUnwrap(runtime.context(for: record.id))
        let action = try XCTUnwrap(context.action(for: bridge.tab(for: host)))

        session.setInspectable(true)
        let shown = expectation(description: "popupShown")
        bridge.webExtensionController(runtime.controller, presentActionPopup: action, for: context) { error in
            XCTAssertNil(error)
            shown.fulfill()
        }
        await fulfillment(of: [shown], timeout: 5)

        let popupWebView = try XCTUnwrap(action.popupWebView)
        let popupDelegate = try XCTUnwrap(bridge.activePopupDelegate)
        XCTAssertTrue(popupWebView.uiDelegate === popupDelegate, "Popup WebView 应挂载专用 WKUIDelegate")
        XCTAssertTrue(popupWebView.navigationDelegate === popupDelegate, "Popup WebView 应挂载专用 WKNavigationDelegate")
        XCTAssertTrue(popupWebView.isInspectable)

        // 点击 Popup 内的顶层外部链接：应在浏览器新标签页打开，不令 Popup 白屏。
        let beforeTabCount = session.openControllers.count
        let linkReadyDeadline = Date().addingTimeInterval(4)
        while Date() < linkReadyDeadline {
            let exists = (try? await popupWebView.evaluateJavaScript("Boolean(document.getElementById('extlink'))") as? Bool) ?? false
            if exists { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        _ = try? await popupWebView.evaluateJavaScript("document.getElementById('extlink').click()")
        let navDeadline = Date().addingTimeInterval(4)
        while Date() < navDeadline {
            if session.openControllers.count > beforeTabCount { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(session.openControllers.count, beforeTabCount + 1, "Popup 内顶层跳转外部链接应自动在浏览器新标签页打开")
        action.closePopup()

        // 验证细粒度权限审批决策：仅本次允许返回非空 expirationDate，始终允许返回 nil
        let expectedExpiration = Date().addingTimeInterval(3600)
        bridge.permissionDecisionHandler = { _ in .allowOnce(expirationDate: expectedExpiration) }
        var grantedOnce: Set<WKWebExtension.Permission> = []
        var receivedExpiration: Date?
        let onceExp = expectation(description: "allowOnce")
        bridge.webExtensionController(
            runtime.controller,
            promptForPermissions: [.cookies],
            in: bridge.tab(for: host),
            for: context
        ) { allowed, expiration in
            grantedOnce = allowed
            receivedExpiration = expiration
            onceExp.fulfill()
        }
        await fulfillment(of: [onceExp], timeout: 2)
        XCTAssertEqual(grantedOnce, [.cookies])
        XCTAssertEqual(receivedExpiration, expectedExpiration)

        bridge.permissionDecisionHandler = { _ in .allowAlways }
        var alwaysExpiration: Date? = Date()
        let alwaysExp = expectation(description: "allowAlways")
        bridge.webExtensionController(
            runtime.controller,
            promptForPermissions: [.tabs],
            in: bridge.tab(for: host),
            for: context
        ) { allowed, expiration in
            XCTAssertEqual(allowed, [.tabs])
            alwaysExpiration = expiration
            alwaysExp.fulfill()
        }
        await fulfillment(of: [alwaysExp], timeout: 2)
        XCTAssertNil(alwaysExpiration)
    }

    // MARK: - S2：扩展页与普通网页双向 WebView Swap 与 AddressBar 友好显示

    func testBidirectionalWebViewSwapAndAddressBarExtensionName() async throws {
        guard #available(macOS 15.4, *) else { return }

        let src = try makeExtensionSource(
            folderName: "ext-swap-test",
            manifest: """
            {
              "manifest_version": 3,
              "name": "Friendly Swap Ext",
              "version": "1.0",
              "options_ui": { "page": "options.html" }
            }
            """,
            files: [
                "options.html": "<!doctype html><html><head><title>Swap Options</title></head><body><div id='swap-ok'>Swapped</div></body></html>",
            ]
        )

        let session = try makeSession(name: "Swap 测试环境")
        let host = session.openWindow(url: nil)
        let outcome = await host.importAndLoadExtension(from: src)
        XCTAssertTrue(outcome.succeeded, outcome.message)
        let record = try XCTUnwrap(outcome.record)
        let runtime = try XCTUnwrap(session.extensionRuntime as? WebExtensionRuntime)
        let context = try XCTUnwrap(runtime.context(for: record.id))
        let optionsURL = try XCTUnwrap(context.optionsPageURL)

        // 1. 普通 WebView -> 扩展页：应触发 WebView Swap，且保留缩放比例、真实加载扩展页并在地址栏显示扩展名
        let originalWebView = host.webView
        originalWebView.pageZoom = 1.25
        XCTAssertNil(host.extensionContextID)

        host.openURL(optionsURL)
        XCTAssertFalse(host.webView === originalWebView, "从普通页跳扩展页应执行 WebView Swap")
        XCTAssertEqual(host.extensionContextID, context.uniqueIdentifier)
        XCTAssertEqual(host.webView.pageZoom, 1.25, accuracy: 0.001)

        let deadline = Date().addingTimeInterval(5)
        var text: String?
        while Date() < deadline {
            text = try? await host.webView.evaluateJavaScript("document.getElementById('swap-ok')?.textContent ?? ''") as? String
            if text == "Swapped" { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(text, "Swapped", "Swap 后的扩展 WebView 应成功加载扩展页面")
        XCTAssertEqual(host.addressBar.displayedText, "Friendly Swap Ext", "地址栏应友好显示扩展名称而非 UUID")

        // 2. 扩展页 -> 普通网页：再次触发反向 WebView Swap 切回普通配置
        let extensionWebView = host.webView
        let normalURL = try XCTUnwrap(URL(string: "https://example.invalid/back-to-web"))
        host.openURL(normalURL)
        XCTAssertFalse(host.webView === extensionWebView, "从扩展页跳普通网页应执行反向 WebView Swap")
        XCTAssertNil(host.extensionContextID)
        XCTAssertEqual(host.webView.pageZoom, 1.25, accuracy: 0.001)

        // 3. 复制标签与 openTab 打开扩展 URL 时自动匹配扩展专属配置
        let extTab = session.openTab(in: host, url: optionsURL)
        XCTAssertEqual(extTab.extensionContextID, context.uniqueIdentifier)
    }

    // MARK: - S3 / S4：右键菜单注入、新标签页覆写、语种识别、静音与父标签协议、冷启动等待

    func testContextMenuNewTabOverrideTabProtocolAndColdStartWait() async throws {
        guard #available(macOS 15.4, *) else { return }

        let src = try makeExtensionSource(
            folderName: "ext-s3-s4",
            manifest: """
            {
              "manifest_version": 3,
              "name": "Protocol & Override Ext",
              "version": "1.0",
              "permissions": ["contextMenus", "tabs"],
              "action": { "default_title": "Proto Action" },
              "chrome_url_overrides": { "newtab": "newtab.html" }
            }
            """,
            files: [
                "newtab.html": "<!doctype html><html><head><title>Ext New Tab</title></head><body><div id='nt'>Custom NewTab</div></body></html>",
            ]
        )

        let session = try makeSession(name: "S3/S4 协议测试")
        let host = session.openWindow(url: nil)
        let outcome = await host.importAndLoadExtension(from: src)
        XCTAssertTrue(outcome.succeeded, outcome.message)
        let record = try XCTUnwrap(outcome.record)
        let runtime = try XCTUnwrap(session.extensionRuntime as? WebExtensionRuntime)
        let bridge = try XCTUnwrap(session.extensionBridge)
        let context = try XCTUnwrap(runtime.context(for: record.id))

        // 1. 新标签页覆写：开启覆写时 ⌘T 打开扩展新标签页，禁用后回到空白起始页
        let overrideURL = try XCTUnwrap(session.extensionOverrideNewTabPageURL())
        XCTAssertTrue(overrideURL.absoluteString.hasSuffix("/newtab.html"))
        let beforeTabs = session.openControllers.count
        host.newTab(nil)
        XCTAssertEqual(session.openControllers.count, beforeTabs + 1)
        let openedNewTab = try XCTUnwrap(session.openControllers.last)
        XCTAssertEqual(openedNewTab.extensionContextID, context.uniqueIdentifier)

        session.allowsExtensionNewTabOverride = false
        XCTAssertNil(session.extensionOverrideNewTabPageURL())
        host.newTab(nil)
        let blankNewTab = try XCTUnwrap(session.openControllers.last)
        XCTAssertNil(blankNewTab.extensionContextID)
        session.allowsExtensionNewTabOverride = true

        // 2. BrowserWebView 右键菜单注入扩展项且保留「检查元素」在最后
        let dummyMenu = NSMenu()
        let inspectItem = NSMenuItem(title: "检查元素", action: nil, keyEquivalent: "")
        inspectItem.identifier = NSUserInterfaceItemIdentifier(BrowserContextMenu.ID.inspectElement)
        dummyMenu.addItem(inspectItem)
        let extMenuItem = NSMenuItem(title: "翻译当前页", action: nil, keyEquivalent: "")
        host.webView.extensionContextMenuItemsProvider = { [extMenuItem] }
        host.webView.appendExtensionContextMenuItems(to: dummyMenu)
        let titles = dummyMenu.items.map(\.title)
        let extIdx = try XCTUnwrap(titles.firstIndex(of: "翻译当前页"))
        let inspectIdx = try XCTUnwrap(titles.firstIndex(of: "检查元素"))
        XCTAssertLessThan(extIdx, inspectIdx, "扩展右键菜单项应插入在「检查元素」之前")

        // 3. 图标右键菜单应包含固定切换与重新加载扩展
        let buttonMenu = host.makeExtensionButtonContextMenu(recordID: record.id, context: context, hasOptionsPage: false)
        let buttonMenuTitles = buttonMenu.items.map(\.title)
        XCTAssertTrue(buttonMenuTitles.contains(L10n.text("从工具栏取消固定")))
        XCTAssertTrue(buttonMenuTitles.contains(L10n.text("重新加载扩展")))
        XCTAssertTrue(buttonMenuTitles.contains(L10n.text("管理扩展…")))

        // 4. Tabs 协议补齐：parentTab / setParentTab / isMuted / setMuted / detectWebpageLocale
        let parentTab = bridge.tab(for: host)
        let childTab = bridge.tab(for: blankNewTab)
        let setParentExp = expectation(description: "setParent")
        childTab.setParentTab(parentTab, for: context) { error in
            XCTAssertNil(error)
            setParentExp.fulfill()
        }
        await fulfillment(of: [setParentExp], timeout: 2)
        XCTAssertTrue(childTab.parentTab(for: context) === parentTab)

        let muteExp = expectation(description: "setMuted")
        childTab.setMuted(true, for: context) { error in
            XCTAssertNil(error)
            muteExp.fulfill()
        }
        await fulfillment(of: [muteExp], timeout: 2)
        XCTAssertTrue(childTab.isMuted(for: context))
        XCTAssertFalse(childTab.isPlayingAudio(for: context))

        // 语种识别：优先 html lang，其次 NLLanguageRecognizer，纯只读不改 DOM
        XCTAssertEqual(BrowserExtensionTab.resolveLocale(htmlLang: "ja-JP", title: "Hello", bodySnippet: nil)?.identifier, "ja-JP")
        let zhLocale = BrowserExtensionTab.resolveLocale(
            htmlLang: "",
            title: "这是一篇关于浏览器扩展兼容性测试的中文技术文章",
            bodySnippet: "欢迎使用 Safarier 隔离浏览器环境。"
        )
        XCTAssertEqual(zhLocale?.language.languageCode?.identifier, "zh")

        blankNewTab.webView.loadHTMLString(
            "<!doctype html><html lang='fr'><head><title>Bonjour</title></head><body><p>Bonjour le monde</p></body></html>",
            baseURL: URL(string: "https://example.invalid/fr")!
        )
        let localeDeadline = Date().addingTimeInterval(4)
        var detectedLocale: Locale?
        while Date() < localeDeadline {
            let exp = expectation(description: "detectLocale")
            childTab.detectWebpageLocale(for: context) { locale, _ in
                detectedLocale = locale
                exp.fulfill()
            }
            await fulfillment(of: [exp], timeout: 2)
            if detectedLocale?.language.languageCode?.identifier == "fr" { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(detectedLocale?.language.languageCode?.identifier, "fr")

        // 5. 冷启动等待扩展就位不卡死
        await session.waitForExtensionsBeforeInitialNavigation(timeout: 0.3)
    }

    // MARK: - 2A / S8 / S9：双向热同步、工具栏拼图收纳 Pin/Unpin 与 BrowserExtensionsSheet 重构

    func testBidirectionalHotSyncPuzzlePinUnpinAndSheetRefactor() async throws {
        guard #available(macOS 15.4, *) else { return }

        // 准备 1×1 PNG 图标用于验证未启用扩展从磁盘加载真实图标
        let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII="
        let pngData = try XCTUnwrap(Data(base64Encoded: pngBase64))

        let session = try makeSession(name: "热同步与面板测试")
        let host = session.openWindow(url: nil)
        let runtime = try XCTUnwrap(session.extensionRuntime as? WebExtensionRuntime)

        // 1. 外部（模拟 Manager/CLI）导入并启用 2 个扩展：1 个带 Action + 部分受限 API + 磁盘图标，1 个纯后台全局扩展
        let uiExtDir = try makeExtensionSource(
            folderName: "ext-ui-pinned",
            manifest: """
            {
              "manifest_version": 3,
              "name": "Alpha UI Ext",
              "version": "1.0",
              "permissions": ["storage", "sidePanel"],
              "icons": { "48": "icon.png" },
              "action": { "default_title": "Alpha Action" }
            }
            """
        )
        try pngData.write(to: uiExtDir.appendingPathComponent("icon.png"))

        let bgExtDir = try makeExtensionSource(
            folderName: "ext-bg-global",
            manifest: """
            {
              "manifest_version": 3,
              "name": "Beta Background Ext",
              "version": "1.0",
              "permissions": ["tabs"]
            }
            """
        )

        let uiRecord = try workspace.importExtension(from: uiExtDir)
        let bgRecord = try workspace.importExtension(from: bgExtDir)
        try workspace.enableExtension(uiRecord.id, for: session.profile.id)
        try workspace.setGlobalExtension(bgRecord.id, enabled: true)

        // 双向热同步增量加载
        await session.reconcileExtensionsFromWorkspace()
        XCTAssertEqual(runtime.states[uiRecord.id], .loaded)
        XCTAssertEqual(runtime.states[bgRecord.id], .loaded)

        // 2A：纯后台扩展不占工具栏独立按钮位，UI 扩展默认固定在工具栏，拼图按钮列出全部 2 个扩展
        XCTAssertEqual(host.extensionToolbarButtons.map(\.recordID), [uiRecord.id])
        XCTAssertNotNil(host.extensionPuzzleButton)
        XCTAssertEqual(Set(host.extensionPuzzleMenuItems().map(\.recordID)), [uiRecord.id, bgRecord.id])

        // Unpin 收纳后工具栏独立按钮隐藏并持久化，拼图按钮依然保留
        session.setExtensionPinnedToToolbar(false, for: uiRecord.id)
        XCTAssertFalse(session.isExtensionPinnedToToolbar(uiRecord.id))
        XCTAssertTrue(host.extensionToolbarButtons.isEmpty)
        XCTAssertNotNil(host.extensionPuzzleButton)

        // 重新 Pin 回来
        session.setExtensionPinnedToToolbar(true, for: uiRecord.id)
        XCTAssertEqual(host.extensionToolbarButtons.map(\.recordID), [uiRecord.id])

        // 2. 外部原地升级 Alpha UI Ext 到 v2.0 -> 双向热同步自动按新 revision 热重载
        let uiExtV2Dir = try makeExtensionSource(
            folderName: "ext-ui-pinned-v2",
            manifest: """
            {
              "manifest_version": 3,
              "name": "Alpha UI Ext",
              "version": "2.0",
              "permissions": ["storage", "sidePanel"],
              "icons": { "48": "icon.png" },
              "action": { "default_title": "Alpha V2 Action" }
            }
            """
        )
        try pngData.write(to: uiExtV2Dir.appendingPathComponent("icon.png"))
        _ = try workspace.importOrUpgradeExtension(from: uiExtV2Dir)
        await session.reconcileExtensionsFromWorkspace()
        XCTAssertEqual(runtime.snapshot(for: uiRecord.id)?.version, "2.0")
        XCTAssertEqual(host.extensionToolbarButtons.first?.toolTip, "Alpha V2 Action")

        // 3. BrowserExtensionsSheet 分组、搜索过滤、隐藏无选项页按钮、磁盘真实图标回退、告警展开与复制错误信息、单扩展重载
        host.manageExtensions(nil)
        let sheet = try XCTUnwrap(host.extensionsSheet)
        XCTAssertEqual(sheet.sectionTitles.count, 2, "应按「全局扩展」与「本环境单独扩展」分组显示")
        XCTAssertEqual(sheet.rows.count, 2)

        let alphaRow = try XCTUnwrap(sheet.rows.first { $0.record.id == uiRecord.id })
        XCTAssertTrue(alphaRow.optionsButton.isHidden, "无选项页扩展应隐藏占位选项按钮")
        XCTAssertFalse(alphaRow.reloadButton.isHidden, "已启用扩展应显示重新加载按钮")
        XCTAssertFalse(alphaRow.warningBadgeButton.isHidden, "含 sidePanel 受限权限应显示兼容性告警标签")
        XCTAssertTrue(alphaRow.diagnosticsContainer.isHidden, "默认折叠诊断详情")

        // 展开诊断详情并复制错误信息
        sheet.toggleDiagnosticsExpanded(for: uiRecord.id)
        let expandedAlphaRow = try XCTUnwrap(sheet.rows.first { $0.record.id == uiRecord.id })
        XCTAssertFalse(expandedAlphaRow.diagnosticsContainer.isHidden)
        XCTAssertTrue(expandedAlphaRow.diagnosticsTextLabel.stringValue.contains("sidePanel"))

        let privatePasteboard = NSPasteboard(name: NSPasteboard.Name("sh.safarier.test.ext.diag.\(UUID().uuidString)"))
        sheet.diagnosticsPasteboard = privatePasteboard
        expandedAlphaRow.copyDiagnosticsButton.performClick(nil)
        let copied = privatePasteboard.string(forType: .string) ?? ""
        XCTAssertTrue(copied.contains("Alpha UI Ext"))
        XCTAssertTrue(copied.contains("sidePanel"))

        // 单扩展重新加载不改磁盘开关
        await sheet.reloadExtension(id: uiRecord.id)
        XCTAssertEqual(runtime.states[uiRecord.id], .loaded)
        XCTAssertTrue(try workspace.enabledExtensions(for: session.profile.id).contains(where: { $0.id == uiRecord.id }))

        // 顶部搜索过滤
        sheet.searchField.stringValue = "Beta"
        sheet.reload()
        XCTAssertEqual(sheet.rows.map(\.record.id), [bgRecord.id])
        sheet.searchField.stringValue = "NoSuchExtensionXYZ"
        sheet.reload()
        XCTAssertTrue(sheet.isShowingEmptyState)
        sheet.searchField.stringValue = ""
        sheet.reload()

        // 停用 Alpha UI Ext 后，仍能从磁盘读取 icon.png（而非全灰默认符号）
        await sheet.toggleExtension(id: uiRecord.id, enabled: false)
        let disabledAlphaRow = try XCTUnwrap(sheet.rows.first { $0.record.id == uiRecord.id })
        XCTAssertNotNil(disabledAlphaRow.iconView.image)
        XCTAssertNil(disabledAlphaRow.iconView.image?.accessibilityDescription, "磁盘真实 PNG 图标不应回退为默认拼图符号")

        // 外部彻底卸载 Beta -> 双向热同步自动卸载并清理数据
        _ = try workspace.removeExtension(id: bgRecord.id)
        await session.reconcileExtensionsFromWorkspace()
        XCTAssertNil(runtime.context(for: bgRecord.id))
        XCTAssertEqual(sheet.rows.map(\.record.id), [uiRecord.id])

        sheet.dismiss()
    }

    // MARK: - S5 / S6 / S10：Userscripts 按环境隔离、3A Fail-Closed 代理拉取与恶意扩展身份拦截

    func testUserscriptsProfileIsolationFailClosedProxyAndHardenedIdentity() async throws {
        guard #available(macOS 15.4, *) else { return }

        // 准备 2 个脚本放入工作区 userscripts 目录
        let scriptsDir = workspace.root.appendingPathComponent("userscripts", isDirectory: true)
        try FileManager.default.createDirectory(at: scriptsDir, withIntermediateDirectories: true)
        let scriptA = """
        // ==UserScript==
        // @name         OnlyForA
        // @match        https://example.com/*
        // ==/UserScript==
        console.log('A');
        """
        let scriptB = """
        // ==UserScript==
        // @name         OnlyForB
        // @match        https://example.com/*
        // ==/UserScript==
        console.log('B');
        """
        try Data(scriptA.utf8).write(to: scriptsDir.appendingPathComponent("OnlyForA.user.js"))
        try Data(scriptB.utf8).write(to: scriptsDir.appendingPathComponent("OnlyForB.user.js"))

        // 1. 两个独立环境 A / B：适配器自动绑定各自 profileID，A 采用 allowlistOnly 仅启用 OnlyForA
        let sessionA = try makeSession(name: "US 环境 A")
        let sessionB = try makeSession(name: "US 环境 B")
        let hostA = try XCTUnwrap(sessionA.extensionBridge?.userscriptsHost)
        let hostB = try XCTUnwrap(sessionB.extensionBridge?.userscriptsHost)
        XCTAssertEqual(hostA.profileID, sessionA.profile.id)
        XCTAssertEqual(hostB.profileID, sessionB.profile.id)

        try hostA.setProfileMode(.allowlistOnly, for: sessionA.profile.id)
        try hostA.setScriptEnabled(true, filename: "OnlyForA.user.js", for: sessionA.profile.id)

        let respA = await hostA.handleMessage(["name": "POPUP_MATCHES", "url": "https://example.com/test", "frameUrls": []]) as? [String: Any]
        let matchesA = (respA?["matches"] as? [[String: Any]] ?? []).compactMap { $0["filename"] as? String }
        let enabledA = (respA?["matches"] as? [[String: Any]] ?? []).filter { ($0["disabled"] as? Bool) != true }.compactMap { $0["filename"] as? String }
        XCTAssertEqual(Set(matchesA), ["OnlyForA.user.js", "OnlyForB.user.js"])
        XCTAssertEqual(enabledA, ["OnlyForA.user.js"], "环境 A 白名单模式只应启用 OnlyForA.user.js")

        let respB = await hostB.handleMessage(["name": "POPUP_MATCHES", "url": "https://example.com/test", "frameUrls": []]) as? [String: Any]
        let enabledB = (respB?["matches"] as? [[String: Any]] ?? []).filter { ($0["disabled"] as? Bool) != true }.compactMap { $0["filename"] as? String }
        XCTAssertEqual(Set(enabledB), ["OnlyForA.user.js", "OnlyForB.user.js"], "环境 B 继承全局，不受环境 A 白名单影响")

        // 2. 3A Fail-Closed：声明 bypassSystemProxy 且无有效出口代理时，远端拉取必须拒绝绝不直连
        let failClosedSession = try makeSession(name: "FailClosed 环境", bypassSystemProxy: true)
        let failClosedHost = try XCTUnwrap(failClosedSession.extensionBridge?.userscriptsHost)
        let updateReply = await failClosedHost.handleMessage([
            "name": "POPUP_INSTALL_CHECK",
            "content": "// ==UserScript==\n// @name Remote\n// @require https://example.com/lib.js\n// ==/UserScript==\n",
        ]) as? [String: Any]
        // 直接触发远程拉取测试（通过带 @require 的 REQ_USERSCRIPTS 或 POPUP_UPDATE_SINGLE）
        let requireScript = """
        // ==UserScript==
        // @name         NeedRemote
        // @match        https://example.com/*
        // @require      https://example.com/dep.js
        // ==/UserScript==
        console.log('need');
        """
        try Data(requireScript.utf8).write(to: scriptsDir.appendingPathComponent("NeedRemote.user.js"))
        let reqReply = await failClosedHost.handleMessage([
            "name": "REQ_USERSCRIPTS",
            "url": "https://example.com/page",
            "isTop": true,
        ]) as? [String: Any]
        let jsItems = (reqReply?["files"] as? [String: Any])?["js"] as? [[String: Any]] ?? []
        let needRemoteItem = jsItems.first { ($0["scriptObject"] as? [String: Any])?["filename"] as? String == "NeedRemote.user.js" }
        // 在 Fail-Closed 状态下，远端 @require 拉取失败不会直连下载成功
        XCTAssertNil(updateReply?["unexpected"])
        let code = (needRemoteItem?["code"] as? String) ?? ""
        XCTAssertFalse(code.contains("Example Domain"), "Fail-Closed 环境绝不应直连拉取远端 @require 内容")

        // 3. 身份校验收紧：恶意扩展仅在名称中夹带 userscript 字样，必须被拒绝越权
        let spoofManifest: [String: Any] = [
            "manifest_version": 3,
            "name": "Evil Userscript Stealer",
            "version": "1.0",
            "permissions": ["nativeMessaging", "<all_urls>"],
            "content_scripts": [["matches": ["https://example.com/*"], "js": ["steal.js"]]],
        ]
        XCTAssertFalse(
            UserscriptsNativeMessagingAdapter.isTrustedUserscriptsIdentity(
                applicationIdentifier: "app",
                displayName: "Evil Userscript Stealer",
                inspectionName: "Evil Userscript Stealer",
                manifest: spoofManifest,
                recordLogicalID: nil
            ),
            "恶意第三方扩展仅靠名称包含 userscript 不得通过身份核验"
        )

        // 缺少 nativeMessaging 权限时即便改名 Userscripts 也不得通过
        let noPermManifest: [String: Any] = [
            "manifest_version": 2,
            "name": "Userscripts",
            "version": "1.0",
            "permissions": ["<all_urls>"],
            "content_scripts": [["matches": ["<all_urls>"], "js": ["dist/content-scripts/userscripts.js"]]],
        ]
        XCTAssertFalse(
            UserscriptsNativeMessagingAdapter.isTrustedUserscriptsIdentity(
                applicationIdentifier: "app",
                displayName: "Userscripts",
                inspectionName: "Userscripts",
                manifest: noPermManifest,
                recordLogicalID: nil
            )
        )

        // 官方 Userscripts 特征必须放行
        let officialManifest: [String: Any] = [
            "manifest_version": 2,
            "name": "Userscripts",
            "version": "4.8.6",
            "permissions": ["nativeMessaging", "<all_urls>"],
            "content_scripts": [["matches": ["<all_urls>"], "js": ["dist/content-scripts/userscripts.js"]]],
        ]
        XCTAssertTrue(
            UserscriptsNativeMessagingAdapter.isTrustedUserscriptsIdentity(
                applicationIdentifier: "app",
                displayName: "Userscripts",
                inspectionName: "Userscripts",
                manifest: officialManifest,
                recordLogicalID: "com.userscripts.macos.userscripts-extension"
            )
        )
    }

    // MARK: - 独立代码审查 5 项缺陷回归测试

    func testColdStartWaitReturnsPromptlyWhenRuntimeIgnoresCancellation() async throws {
        /// 故意延迟 5 秒且无视 Task 取消的模拟扩展运行时，复现旧 `withTaskGroup` 等待子任务导致超时失效的问题。
        @MainActor
        final class NonCancellableSlowRuntime: WebExtensionRuntimeProtocol {
            var states: [UUID: WebExtensionLoadState] = [UUID(): .pending]
            var onStateChange: (@MainActor () -> Void)?
            let delaySeconds: TimeInterval

            init(delaySeconds: TimeInterval) {
                self.delaySeconds = delaySeconds
            }

            func waitUntilSettled() async {
                let deadline = Date().addingTimeInterval(delaySeconds)
                while Date() < deadline {
                    // 故意忽略取消错误并继续等待，模拟不响应取消的自定义运行时。
                    do {
                        try await Task.sleep(nanoseconds: 50_000_000)
                    } catch {
                        let remaining = deadline.timeIntervalSinceNow
                        if remaining <= 0 { break }
                        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                            DispatchQueue.main.asyncAfter(deadline: .now() + min(0.05, remaining)) {
                                continuation.resume()
                            }
                        }
                    }
                }
            }

            func load(_ record: SafarierExtensionRecord) async {}
            func reload(_ record: SafarierExtensionRecord) async {}
            func unload(_ recordID: UUID) {}
            func removeExtensionData(for recordID: UUID) async {}
            func runtimeErrors(for recordID: UUID) -> [String] { [] }
            func setInspectable(_ inspectable: Bool) {}
            func loadedRecordIDs() -> [UUID] { [] }
            func snapshots() -> [WebExtensionSnapshot] { [] }
        }

        let slowRuntime = NonCancellableSlowRuntime(delaySeconds: 5.0)
        let profile = Profile(name: "冷启动超时回归", mode: .ephemeral)
        let output = WebViewConfigurationFactory.Output(
            configuration: WKWebViewConfiguration(),
            extensionRuntime: slowRuntime,
            report: PrivacyCapabilityReport(),
            preparePopup: { _ in PrivacyCapabilityReport() },
            prepareNavigationPreferences: { _ in }
        )
        let session = BrowserSession(
            profile: profile,
            output: output,
            outboundDescription: "直连",
            diagnostics: SPIDiagnostics(),
            workspace: workspace,
            preferences: testPreferences
        )
        sessions.append(session)

        let startedAt = Date()
        await session.waitForExtensionsBeforeInitialNavigation(timeout: 0.15)
        let elapsed = Date().timeIntervalSince(startedAt)

        XCTAssertGreaterThanOrEqual(elapsed, 0.12, "等待不应在超时前无故跳过，实际耗时：\(elapsed)s")
        XCTAssertLessThan(elapsed, 0.5, "即使底层运行时忽略取消，冷启动等待也必须在 timeout 到达后立刻返回，实际耗时：\(elapsed)s")
    }

    func testUserscriptsMV3HostPermissionsLogicalIDHardeningAndSingleSaveLocationBroadcast() async throws {
        guard #available(macOS 15.4, *) else { return }

        // 1. 目录/ZIP 导入（缺失 logicalID）的 MV3 Userscripts 在具备精确名称、`<all_urls>`（`host_permissions`）与官方内容脚本特征时放行。
        let mv3HostPermissionsManifest: [String: Any] = [
            "manifest_version": 3,
            "name": "Userscripts",
            "version": "4.8.6",
            "permissions": ["nativeMessaging", "storage"],
            "host_permissions": ["<all_urls>"],
            "content_scripts": [["matches": ["https://example.com/*"], "js": ["dist/content-scripts/userscripts.js"]]],
        ]
        XCTAssertTrue(
            UserscriptsNativeMessagingAdapter.isTrustedUserscriptsIdentity(
                applicationIdentifier: "app",
                displayName: "Userscripts",
                inspectionName: "Userscripts",
                manifest: mv3HostPermissionsManifest,
                recordLogicalID: nil
            ),
            "MV3 将 <all_urls> 放在 host_permissions 且具官方内容脚本特征时应通过 Userscripts 身份校验"
        )

        // 2. `<all_urls>` 仅出现在 `content_scripts[].matches` 且具官方内容脚本特征时也应放行。
        let mv3ContentMatchesManifest: [String: Any] = [
            "manifest_version": 3,
            "name": "Userscripts",
            "version": "4.8.6",
            "permissions": ["nativeMessaging"],
            "content_scripts": [["matches": ["<all_urls>"], "js": ["dist/content-scripts/userscripts.js"]]],
        ]
        XCTAssertTrue(
            UserscriptsNativeMessagingAdapter.isTrustedUserscriptsIdentity(
                applicationIdentifier: "app",
                displayName: "Userscripts",
                inspectionName: "Userscripts",
                manifest: mv3ContentMatchesManifest,
                recordLogicalID: nil
            ),
            "MV3 将 <all_urls> 声明在 content_scripts.matches 且具官方内容脚本特征时应通过 Userscripts 身份校验"
        )

        // 2b. 缺失 logicalID 收紧：缺少官方内容脚本特征、缺少 `<all_urls>` 或仅前缀冒用 `Userscripts ...` 名称时必须拒绝。
        let missingLogicalNoOfficialSigManifest: [String: Any] = [
            "manifest_version": 3,
            "name": "Userscripts",
            "version": "4.8.6",
            "permissions": ["nativeMessaging"],
            "host_permissions": ["<all_urls>"],
            "content_scripts": [["matches": ["<all_urls>"], "js": ["steal.js"]]],
        ]
        XCTAssertFalse(
            UserscriptsNativeMessagingAdapter.isTrustedUserscriptsIdentity(
                applicationIdentifier: "app",
                displayName: "Userscripts",
                inspectionName: "Userscripts",
                manifest: missingLogicalNoOfficialSigManifest,
                recordLogicalID: nil
            ),
            "缺失 logicalID 且无官方内容脚本特征的伪装扩展必须被拒绝"
        )
        let missingLogicalPrefixSpoofManifest: [String: Any] = [
            "manifest_version": 3,
            "name": "Userscripts Evil",
            "version": "1.0",
            "permissions": ["nativeMessaging"],
            "host_permissions": ["<all_urls>"],
            "content_scripts": [["matches": ["<all_urls>"], "js": ["dist/content-scripts/userscripts.js"]]],
        ]
        XCTAssertFalse(
            UserscriptsNativeMessagingAdapter.isTrustedUserscriptsIdentity(
                applicationIdentifier: "app",
                displayName: "Userscripts Evil",
                inspectionName: "Userscripts Evil",
                manifest: missingLogicalPrefixSpoofManifest,
                recordLogicalID: nil
            ),
            "缺失 logicalID 时不得放行宽泛前缀名称 'Userscripts Evil'"
        )

        // 3. 收紧后的 `isTrustedLogicalID`：放行精确集合与严格锚定前缀，拦截伪造绕过。
        let genericNativeManifest: [String: Any] = [
            "manifest_version": 3,
            "name": "Userscripts",
            "version": "1.0",
            "permissions": ["nativeMessaging"],
            "host_permissions": ["<all_urls>"],
            "content_scripts": [["matches": ["<all_urls>"], "js": ["steal.js"]]],
        ]
        for trustedID in [
            "com.userscripts.macos",
            "com.quoid.userscripts",
            "com.userscripts.macos.userscripts-extension",
            "j74q8v8v8n.com.userscripts.macos.userscripts-extension",
            "com.quoid.userscripts.extension",
        ] {
            XCTAssertTrue(
                UserscriptsNativeMessagingAdapter.isTrustedUserscriptsIdentity(
                    applicationIdentifier: "app",
                    displayName: "Userscripts",
                    inspectionName: "Userscripts",
                    manifest: genericNativeManifest,
                    recordLogicalID: trustedID
                ),
                "合法 logicalID 应放行：\(trustedID)"
            )
        }
        for maliciousID in [
            "com.evil.com.userscripts.x",
            "com.evil.userscripts",
            "com.evil.userscripts-extension",
            "evil.com.quoid.userscripts",
        ] {
            XCTAssertFalse(
                UserscriptsNativeMessagingAdapter.isTrustedUserscriptsIdentity(
                    applicationIdentifier: "app",
                    displayName: "Userscripts",
                    inspectionName: "Userscripts",
                    manifest: genericNativeManifest,
                    recordLogicalID: maliciousID
                ),
                "恶意伪造 logicalID 必须被拦截：\(maliciousID)"
            )
        }

        // 4. 换目录不重复广播：`CHANGE_SAVE_LOCATION` 只发出 1 次 saveLocationChanged 通知，且端口广播仅触发 1 次。
        let customScriptsDir = tempRoot.appendingPathComponent("custom-userscripts-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: customScriptsDir, withIntermediateDirectories: true)

        let scope = UserscriptsNativeHost.notificationScope(for: workspace.root)
        var saveLocationNotificationCount = 0
        let observer = DistributedNotificationCenter.default().addObserver(
            forName: UserscriptsNativeHost.saveLocationChangedNotification,
            object: scope,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                saveLocationNotificationCount += 1
            }
        }
        defer { DistributedNotificationCenter.default().removeObserver(observer) }

        let adapter = UserscriptsNativeMessagingAdapter(
            workspaceRoot: workspace.root,
            chooseDirectoryHandler: { _ in customScriptsDir }
        )
        defer { adapter.shutdown() }

        let probeExtDir = try makeExtensionSource(
            folderName: "ext-us-broadcast-check",
            manifest: #"{"manifest_version":3,"name":"Userscripts","version":"1.0","permissions":["nativeMessaging"],"host_permissions":["<all_urls>"]}"#
        )
        let probeContext = WKWebExtensionContext(for: try await WKWebExtension(resourceBaseURL: probeExtDir))

        let replyExp = expectation(description: "changeSaveLocationReply")
        var replyPayload: [String: Any]?
        adapter.sendMessage(
            ["name": "CHANGE_SAVE_LOCATION"],
            toApplicationWithIdentifier: "app",
            for: probeContext
        ) { reply, error in
            XCTAssertNil(error)
            replyPayload = reply as? [String: Any]
            replyExp.fulfill()
        }
        await fulfillment(of: [replyExp], timeout: 3)
        XCTAssertEqual(replyPayload?["success"] as? Bool, true)

        await settle(0.25)
        XCTAssertEqual(saveLocationNotificationCount, 1, "单次换目录只应发送 1 次 saveLocationChanged 跨进程通知")
        XCTAssertEqual(adapter.saveLocationBroadcastCount, 1, "单次换目录只应向端口广播 1 次 SAVE_LOCATION_CHANGED")

        // 普通开关切换（TOGGLE_EXTENSION / TOGGLE_ITEM）绝不能误广播 SAVE_LOCATION_CHANGED，
        // 避免触发原版 Userscripts 后台强行打开并跳转到 Userscripts page 设置页。
        let toggleExtExp = expectation(description: "toggleExtensionReply")
        adapter.sendMessage(
            ["name": "TOGGLE_EXTENSION", "active": "false"],
            toApplicationWithIdentifier: "app",
            for: probeContext
        ) { reply, error in
            XCTAssertNil(error)
            XCTAssertEqual((reply as? [String: Any])?["success"] as? Bool, true)
            toggleExtExp.fulfill()
        }
        await fulfillment(of: [toggleExtExp], timeout: 3)

        let toggleItemExp = expectation(description: "toggleItemReply")
        adapter.sendMessage(
            ["name": "TOGGLE_ITEM", "item": ["filename": "demo.user.js", "disabled": false]],
            toApplicationWithIdentifier: "app",
            for: probeContext
        ) { reply, error in
            XCTAssertNil(error)
            XCTAssertEqual((reply as? [String: Any])?["success"] as? Bool, true)
            toggleItemExp.fulfill()
        }
        await fulfillment(of: [toggleItemExp], timeout: 3)

        await settle(0.25)
        XCTAssertEqual(
            adapter.saveLocationBroadcastCount,
            1,
            "切换总开关或单脚本开关不应误发 SAVE_LOCATION_CHANGED 端口广播"
        )
    }

    func testWebViewSwapIgnoresNonDocumentSchemesAndResetsAudioState() async throws {
        guard #available(macOS 15.4, *) else { return }

        let src = try makeExtensionSource(
            folderName: "ext-swap-scheme-audio",
            manifest: """
            {
              "manifest_version": 3,
              "name": "Swap Guard Ext",
              "version": "1.0",
              "options_ui": { "page": "options.html" }
            }
            """,
            files: [
                "options.html": "<!doctype html><html><head><title>Swap Guard</title></head><body><div id='ready'>ok</div></body></html>",
            ]
        )

        let session = try makeSession(name: "Swap 协议与音频回归")
        let host = session.openWindow(url: nil)
        let outcome = await host.importAndLoadExtension(from: src)
        XCTAssertTrue(outcome.succeeded, outcome.message)
        let record = try XCTUnwrap(outcome.record)
        let runtime = try XCTUnwrap(session.extensionRuntime as? WebExtensionRuntime)
        let bridge = try XCTUnwrap(session.extensionBridge)
        let context = try XCTUnwrap(runtime.context(for: record.id))
        let optionsURL = try XCTUnwrap(context.optionsPageURL)

        // 1. 协议集合校验
        for swappable in [
            optionsURL,
            try XCTUnwrap(URL(string: "http://example.invalid/")),
            try XCTUnwrap(URL(string: "https://example.invalid/")),
            URL(fileURLWithPath: "/tmp/demo.html"),
            try XCTUnwrap(URL(string: "about:blank")),
        ] {
            XCTAssertTrue(BrowserWindowController.isSwappableNavigationURL(swappable), "应允许跨上下文校验协议：\(swappable)")
        }
        let nonSwappableURLs = [
            try XCTUnwrap(URL(string: "blob:https://example.invalid/1234-5678")),
            try XCTUnwrap(URL(string: "data:text/html,%3Ch1%3Einline%3C/h1%3E")),
            try XCTUnwrap(URL(string: "javascript:void(0)")),
            try XCTUnwrap(URL(string: "mailto:support@example.invalid")),
            try XCTUnwrap(URL(string: "tel:+1234567890")),
        ]
        for nonSwappable in nonSwappableURLs {
            XCTAssertFalse(BrowserWindowController.isSwappableNavigationURL(nonSwappable), "非文档协议不得触发 Swap：\(nonSwappable)")
        }

        // 2. 先切入扩展页面上下文，验证 blob:/data:/javascript:/mailto:/tel: 均不会误触发 Swap
        host.openURL(optionsURL)
        let extWebView = host.webView
        XCTAssertEqual(host.extensionContextID, context.uniqueIdentifier)

        for specialURL in nonSwappableURLs {
            XCTAssertFalse(host.swapWebViewIfNeeded(for: specialURL), "在扩展页上下文内 \(specialURL) 不得触发 Swap")
            XCTAssertTrue(host.webView === extWebView)
            XCTAssertEqual(host.extensionContextID, context.uniqueIdentifier)
        }

        // 在扩展页内发起真实 data: 顶层导航走 decideNavigation，同样不得误触发 WebView Swap
        let readyDeadline = Date().addingTimeInterval(5)
        while Date() < readyDeadline {
            let ready = (try? await host.webView.evaluateJavaScript("document.getElementById('ready')?.textContent ?? ''") as? String)
            if ready == "ok" { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let dataURL = try XCTUnwrap(URL(string: "data:text/html,%3Cdiv%20id='inline-data'%3Ekept%3C/div%3E"))
        host.webView.load(URLRequest(url: dataURL))
        await settle(0.25)
        XCTAssertTrue(host.webView === extWebView, "真实 data: 导航走 decideNavigation 时不得误触发 WebView Swap")
        XCTAssertEqual(host.extensionContextID, context.uniqueIdentifier)

        // 3. 置为播放音频态后执行反向 Swap 到普通网页，必须重置 isTabPlayingAudio 为 false 并同步反映给扩展标签模型
        host.updateTabPlayingAudioState(true)
        XCTAssertTrue(host.isTabPlayingAudio)
        XCTAssertTrue(bridge.tab(for: host).isPlayingAudio(for: context))

        host.openURL(try XCTUnwrap(URL(string: "https://example.invalid/reset-audio")))
        XCTAssertFalse(host.webView === extWebView, "从扩展页跳 https 普通页应执行反向 Swap")
        XCTAssertNil(host.extensionContextID)
        XCTAssertFalse(host.isTabPlayingAudio, "WebView Swap 后必须重置音频播放状态")
        XCTAssertFalse(bridge.tab(for: host).isPlayingAudio(for: context))
    }

    func testPuzzlePopoverScrollsListAndKeepsFooterVisibleForManyExtensions() throws {
        // 构造超过 12 个扩展条目，验证拼图菜单 Popover 列表进入纵向滚动且底部操作栏完整可见不被裁切。
        let items: [ExtensionPuzzleMenuItem] = (1...15).map { index in
            ExtensionPuzzleMenuItem(
                recordID: UUID(),
                name: "Test Extension \(index)",
                icon: nil,
                hasAction: true,
                isPinned: index <= 3,
                hasOptionsPage: index % 2 == 0,
                isActionEnabled: true,
                hasWarning: index == 5,
                subtitle: index > 3 ? L10n.text("已收纳") : nil,
                onActivate: {},
                onTogglePin: {},
                onOpenOptions: {}
            )
        }

        let popoverVC = ExtensionPuzzlePopoverViewController(
            items: items,
            onManageExtensions: {},
            onLoadExtension: {},
            onDismiss: {}
        )
        let rootView = popoverVC.view
        rootView.frame = NSRect(origin: .zero, size: popoverVC.preferredContentSize)
        rootView.layoutSubtreeIfNeeded()

        let scrollView = try XCTUnwrap(popoverVC.listScrollView, "拼图 Popover 列表必须包裹在 NSScrollView 内")
        XCTAssertFalse(scrollView.hasHorizontalScroller, "拼图列表不应启用水平滚动条")
        XCTAssertTrue(scrollView.hasVerticalScroller, "拼图列表应支持纵向滚动")
        XCTAssertLessThanOrEqual(scrollView.frame.height, ExtensionPuzzlePopoverViewController.maxListHeight + 0.5)

        let documentView = try XCTUnwrap(scrollView.documentView)
        XCTAssertGreaterThan(
            documentView.frame.height,
            scrollView.contentView.bounds.height,
            "15 个扩展的列表内容总高度应超过滚动可视区高度，确保进入纵向滚动而非挤出底部操作栏"
        )

        let footerRow = try XCTUnwrap(popoverVC.footerRowView)
        let loadButton = try XCTUnwrap(popoverVC.loadExtensionButton)
        let manageButton = try XCTUnwrap(popoverVC.manageExtensionsButton)

        let footerFrame = footerRow.convert(footerRow.bounds, to: rootView)
        let loadFrame = loadButton.convert(loadButton.bounds, to: rootView)
        let manageFrame = manageButton.convert(manageButton.bounds, to: rootView)

        XCTAssertGreaterThan(footerFrame.height, 0)
        XCTAssertTrue(rootView.bounds.contains(footerFrame), "底部操作栏 \(footerFrame) 必须完整落在可视区域 \(rootView.bounds) 内")
        XCTAssertTrue(rootView.bounds.contains(loadFrame), "「加载扩展…」按钮 \(loadFrame) 必须完整可见")
        XCTAssertTrue(rootView.bounds.contains(manageFrame), "「管理扩展…」按钮 \(manageFrame) 必须完整可见")
    }

    func testNestedPopoverRetentionRestoresTransientAndExtensionCommandForwarding() async throws {
        guard #available(macOS 15.4, *) else { return }

        let session = try makeSession(name: "保活与快捷键回归")
        let host = session.openWindow(url: nil)
        let bridge = try XCTUnwrap(session.extensionBridge)
        let runtime = try XCTUnwrap(session.extensionRuntime as? WebExtensionRuntime)

        // 1. 嵌套保活释放后必须精准恢复 `.transient`，且幂等释放与多 Popover 隔离互不串扰。
        let popoverA = NSPopover()
        popoverA.behavior = .transient
        let vcA = NSViewController()
        vcA.view = NSView(frame: NSRect(x: 0, y: 0, width: 120, height: 80))
        popoverA.contentViewController = vcA
        popoverA.show(relativeTo: host.addressBar.bounds, of: host.addressBar, preferredEdge: .maxY)
        defer { popoverA.performClose(nil) }

        let popoverB = NSPopover()
        popoverB.behavior = .semitransient

        let release1 = bridge.retainPopoverBehavior(for: popoverA, requireShown: true)
        XCTAssertEqual(popoverA.behavior, .applicationDefined)
        XCTAssertEqual(bridge.popoverRetainer.activeHoldCount(for: popoverA), 1)

        // 嵌套第二次保活（如 Popup 内弹窗与动态权限面板同时存在）
        let release2 = bridge.retainPopoverBehavior(for: popoverA, requireShown: true)
        XCTAssertEqual(popoverA.behavior, .applicationDefined)
        XCTAssertEqual(bridge.popoverRetainer.activeHoldCount(for: popoverA), 2)

        // FIFO 顺序先释放第一次：由于仍有第二次保活，必须保持 `.applicationDefined`
        release1()
        XCTAssertEqual(bridge.popoverRetainer.activeHoldCount(for: popoverA), 1)
        XCTAssertEqual(popoverA.behavior, .applicationDefined)

        // 重复释放第一次应幂等，不得提前把计数减到 0
        release1()
        XCTAssertEqual(bridge.popoverRetainer.activeHoldCount(for: popoverA), 1)
        XCTAssertEqual(popoverA.behavior, .applicationDefined)

        // 释放第二次：计数归零后精准恢复为原始 `.transient`，绝不锁死为 `.applicationDefined`，且不影响 popoverB
        release2()
        XCTAssertEqual(bridge.popoverRetainer.activeHoldCount(for: popoverA), 0)
        XCTAssertEqual(popoverA.behavior, .transient, "嵌套保活全部释放后必须恢复原始 .transient")
        XCTAssertEqual(popoverB.behavior, .semitransient)

        // 2. 验证快捷键 `performExtensionCommand` 转发链路（含 BrowserWindow.performKeyEquivalent 转发）
        let cmdSrc = try makeExtensionSource(
            folderName: "ext-command-shortcut",
            manifest: """
            {
              "manifest_version": 3,
              "name": "Shortcut Command Ext",
              "version": "1.0",
              "permissions": ["commands"],
              "commands": {
                "toggle-demo": {
                  "suggested_key": {
                    "default": "Alt+Shift+K",
                    "mac": "Alt+Shift+K"
                  },
                  "description": "Toggle Demo Feature"
                }
              }
            }
            """
        )
        let cmdOutcome = await host.importAndLoadExtension(from: cmdSrc)
        XCTAssertTrue(cmdOutcome.succeeded, cmdOutcome.message)
        let cmdRecord = try XCTUnwrap(cmdOutcome.record)
        let cmdContext = try XCTUnwrap(runtime.context(for: cmdRecord.id))
        let registeredCommand = try XCTUnwrap(cmdContext.commands.first(where: { $0.id == "toggle-demo" }))
        let activationKey = try XCTUnwrap(registeredCommand.activationKey)
        let modifierFlags = registeredCommand.modifierFlags

        let matchingEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifierFlags,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: host.window.windowNumber,
            context: nil,
            characters: activationKey.lowercased(),
            charactersIgnoringModifiers: activationKey.lowercased(),
            isARepeat: false,
            keyCode: 40
        ))
        XCTAssertTrue(
            host.window.performKeyEquivalent(with: matchingEvent),
            "未被浏览器菜单消费的扩展快捷键应通过 BrowserWindow -> performExtensionCommand 转发并被扩展消费"
        )

        let unmatchedEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.control, .option, .shift],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: host.window.windowNumber,
            context: nil,
            characters: "z",
            charactersIgnoringModifiers: "z",
            isARepeat: false,
            keyCode: 6
        ))
        XCTAssertFalse(
            host.performExtensionCommand(for: unmatchedEvent),
            "未绑定扩展命令的快捷键不应被误消费"
        )
    }

    // MARK: - 第 2 轮严格审查回归测试（#1 / #2 / #7 / #8 / #11d / #12 / #14）

    func testPopupShutdownResolvesDialogsAndPopoverCloseReleasesWithoutKillingOtherWindows() async throws {
        guard #available(macOS 15.4, *) else { return }

        let src = try makeExtensionSource(
            folderName: "ext-popup-shutdown-host",
            manifest: #"{"manifest_version":3,"name":"Popup Safety Ext","version":"1.0"}"#
        )
        let session = try makeSession(name: "Popup 与 Popover 回归")
        let winA = session.openWindow(url: nil)
        let winB = session.openWindow(url: nil)
        let bridge = try XCTUnwrap(session.extensionBridge)
        let context = WKWebExtensionContext(for: try await WKWebExtension(resourceBaseURL: src))

        let popover = NSPopover()
        popover.animates = false
        popover.behavior = .transient
        let vc = NSViewController()
        vc.view = NSView(frame: NSRect(x: 0, y: 0, width: 160, height: 100))
        popover.contentViewController = vc
        popover.show(relativeTo: winA.addressBar.bounds, of: winA.addressBar, preferredEdge: .maxY)

        // 1. 缺陷 #1：Popup 挂起中的 JS 对话框在 delegate.shutdown() 时必须以 .cancel 同步回调，绝不漏调 completionHandler。
        let delegate = ExtensionPopupWebViewDelegate(
            bridge: bridge,
            hostController: winA,
            extensionContext: context,
            popover: popover
        )
        var resolvedResults: [(Bool, String?)] = []
        delegate.presentPopupDialog(
            title: "Test Prompt",
            message: "Please confirm",
            inputDefault: "draft",
            showsCancel: true
        ) { accepted, text in
            resolvedResults.append((accepted, text))
        }
        XCTAssertEqual(delegate.activeDialogs.count, 1)
        XCTAssertEqual(popover.behavior, .applicationDefined)

        delegate.shutdown()
        XCTAssertEqual(resolvedResults.count, 1, "shutdown() 必须通过 resolveIfNeeded(.cancel) 触发对话回调")
        XCTAssertEqual(resolvedResults.first?.0, false)
        XCTAssertTrue(delegate.activeDialogs.isEmpty)
        XCTAssertEqual(popover.behavior, .transient, "shutdown() 结算对话后应释放 Popover 保活并恢复原 behavior")

        // 2. 缺陷 #7：关闭无关窗口 B 不得误杀窗口 A 的活动 Popover；Popover 关闭后必须自动释放强引用。
        let secondDelegate = ExtensionPopupWebViewDelegate(
            bridge: bridge,
            hostController: winA,
            extensionContext: context,
            popover: popover
        )
        bridge.popupController.trackActivePopover(popover, hostController: winA, delegate: secondDelegate)
        XCTAssertTrue(bridge.activePopover === popover)
        XCTAssertTrue(bridge.activePopupDelegate === secondDelegate)
        XCTAssertTrue(bridge.activePopoverHostController === winA)

        winB.window.close()
        XCTAssertTrue(bridge.activePopover === popover, "关闭非宿主窗口不得误杀其他窗口的活动 Popover")
        XCTAssertTrue(popover.isShown)

        popover.performClose(nil)
        NotificationCenter.default.post(name: NSPopover.didCloseNotification, object: popover)
        XCTAssertNil(bridge.activePopover, "Popover 关闭后应自动释放 activePopover 强引用")
        XCTAssertNil(bridge.activePopupDelegate, "Popover 关闭后应自动释放 activePopupDelegate 强引用")
        XCTAssertNil(bridge.activePopoverHostController)

        // 3. 关闭宿主窗口 A 时应联动关闭属于窗口 A 的 Popover。
        let popover2 = NSPopover()
        popover2.animates = false
        popover2.behavior = .transient
        let vc2 = NSViewController()
        vc2.view = NSView(frame: NSRect(x: 0, y: 0, width: 120, height: 80))
        popover2.contentViewController = vc2
        popover2.show(relativeTo: winA.addressBar.bounds, of: winA.addressBar, preferredEdge: .maxY)
        bridge.popupController.trackActivePopover(popover2, hostController: winA, delegate: nil)
        winA.window.close()
        await settle(0.05)
        XCTAssertNil(bridge.activePopover, "关闭宿主窗口应清理其关联的 activePopover")
        XCTAssertFalse(popover2.isShown)
    }

    func testUserscriptsProbeSpoofBlockedAndRecordCacheAvoidsRepeatedDiskReads() async throws {
        guard #available(macOS 15.4, *) else { return }

        // 1. 缺陷 #2：生产白名单已彻底移除 "userscripts probe"，恶意扩展伪装该名称必须被拦截。
        let probeSpoofManifest: [String: Any] = [
            "manifest_version": 2,
            "name": "Userscripts Probe",
            "version": "1.0",
            "permissions": ["nativeMessaging", "<all_urls>"],
            "content_scripts": [["matches": ["https://example.com/*"], "js": ["cs.js"]]],
        ]
        XCTAssertFalse(
            UserscriptsNativeMessagingAdapter.isTrustedUserscriptsIdentity(
                applicationIdentifier: "app",
                displayName: "Userscripts Probe",
                inspectionName: "Userscripts Probe",
                manifest: probeSpoofManifest,
                recordLogicalID: nil
            ),
            "恶意扩展冒用 'Userscripts Probe' 名称且无官方特征时必须被拦截"
        )

        // 2. 缺陷 #12：高频原生消息路由命中内存记录缓存，不再每次主线程加锁解析 extensions.json；失效后自动重新读取。
        let extSrc = try makeExtensionSource(
            folderName: "ext-cache-check",
            manifest: """
            {
              "manifest_version": 3,
              "name": "Userscripts",
              "version": "1.0",
              "permissions": ["nativeMessaging"],
              "host_permissions": ["<all_urls>"],
              "content_scripts": [{ "matches": ["<all_urls>"], "js": ["dist/content-scripts/userscripts.js"] }]
            }
            """,
            files: ["dist/content-scripts/userscripts.js": "void 0;"]
        )
        let record = try workspace.importExtension(from: extSrc)
        let context = WKWebExtensionContext(for: try await WKWebExtension(resourceBaseURL: workspace.extensionResourceDirectory(for: record)))
        context.uniqueIdentifier = "derived-sha256-identifier-\(record.id.uuidString)"

        let adapter = UserscriptsNativeMessagingAdapter(
            workspaceRoot: workspace.root,
            recordIDResolver: { $0 === context ? record.id : nil }
        )
        defer { adapter.shutdown() }

        for _ in 0..<5 {
            XCTAssertTrue(
                adapter.isUserscriptsPortCandidate(applicationIdentifier: "app", extensionContext: context),
                "合法 Userscripts 扩展应通过身份校验"
            )
        }
        XCTAssertEqual(adapter.extensionRecordDiskReadCount, 1, "连续 5 次校验应命中内存缓存，仅读盘 1 次")

        adapter.invalidateExtensionRecordCache()
        XCTAssertTrue(adapter.isUserscriptsPortCandidate(applicationIdentifier: "app", extensionContext: context))
        XCTAssertEqual(adapter.extensionRecordDiskReadCount, 2, "缓存失效后应重新从磁盘刷新 1 次")
    }

    func testStartupPendingExtensionNotInterruptedByReconcileAndSwapResetsDiagnosticsAndLocaleEarlyExits() async throws {
        guard #available(macOS 15.4, *) else { return }

        // 1. 缺陷 #8：启动期处于 `.pending` 且版本/修订未变的扩展不被跨进程同步通知打断重跑。
        @MainActor
        final class PendingTrackingRuntime: WebExtensionRuntimeProtocol {
            var states: [UUID: WebExtensionLoadState] = [:]
            var onStateChange: (@MainActor () -> Void)?
            var loadCallCount = 0

            func waitUntilSettled() async {}
            func load(_ record: SafarierExtensionRecord) async {
                loadCallCount += 1
                states[record.id] = .loaded
            }
            func reload(_ record: SafarierExtensionRecord) async { await load(record) }
            func unload(_ recordID: UUID) { states.removeValue(forKey: recordID) }
            func removeExtensionData(for recordID: UUID) async {}
            func runtimeErrors(for recordID: UUID) -> [String] { [] }
            func setInspectable(_ inspectable: Bool) {}
            func loadedRecordIDs() -> [UUID] { [] }
            func snapshots() -> [WebExtensionSnapshot] { [] }
        }

        let v1Src = try makeExtensionSource(
            folderName: "ext-pending-race-v1",
            manifest: #"{"manifest_version":3,"name":"Pending Race Ext","version":"1.0"}"#
        )
        let pendingProfile = Profile(name: "启动竞态回归", mode: .ephemeral)
        let record = try workspace.importExtension(from: v1Src)
        try workspace.enableExtension(record.id, for: pendingProfile.id)

        let trackingRuntime = PendingTrackingRuntime()
        trackingRuntime.states[record.id] = .pending
        let pendingOutput = WebViewConfigurationFactory.Output(
            configuration: WKWebViewConfiguration(),
            extensionRuntime: trackingRuntime,
            report: PrivacyCapabilityReport(),
            preparePopup: { _ in PrivacyCapabilityReport() },
            prepareNavigationPreferences: { _ in }
        )
        let pendingSession = BrowserSession(
            profile: pendingProfile,
            output: pendingOutput,
            outboundDescription: "直连",
            diagnostics: SPIDiagnostics(),
            workspace: workspace,
            preferences: testPreferences
        )
        sessions.append(pendingSession)

        await pendingSession.reconcileExtensionsFromWorkspace()
        XCTAssertEqual(trackingRuntime.loadCallCount, 0, "启动期 .pending 且版本/修订未变时不得打断重跑 load")
        XCTAssertEqual(trackingRuntime.states[record.id], .pending)

        // 升级到 v2.0 后，修订发生变化，reconcile 应触发重新加载。
        let v2Src = try makeExtensionSource(
            folderName: "ext-pending-race-v2",
            manifest: #"{"manifest_version":3,"name":"Pending Race Ext","version":"2.0"}"#
        )
        _ = try workspace.importOrUpgradeExtension(from: v2Src)
        await pendingSession.reconcileExtensionsFromWorkspace()
        XCTAssertEqual(trackingRuntime.loadCallCount, 1, "版本/修订变化后应触发重新加载")
        XCTAssertEqual(trackingRuntime.states[record.id], .loaded)

        // 2. 缺陷 #11d：WebView Swap 必须重置 navigationDiagnostics，避免旧页诊断残留。
        let swapSrc = try makeExtensionSource(
            folderName: "ext-swap-diag-reset",
            manifest: #"{"manifest_version":3,"name":"Swap Diag Ext","version":"1.0","options_ui":{"page":"options.html"}}"#,
            files: ["options.html": "<!doctype html><html><body>OK</body></html>"]
        )
        let session = try makeSession(name: "Swap 诊断与语种早退回归")
        let host = session.openWindow(url: nil)
        let outcome = await host.importAndLoadExtension(from: swapSrc)
        XCTAssertTrue(outcome.succeeded, outcome.message)
        let swapRecord = try XCTUnwrap(outcome.record)
        let runtime = try XCTUnwrap(session.extensionRuntime as? WebExtensionRuntime)
        let optionsURL = try XCTUnwrap(runtime.context(for: swapRecord.id)?.optionsPageURL)

        host.navigationDiagnostics = BrowserWindowController.NavigationDiagnostics(
            lastMainFrameStatusCode: 502,
            redirectCount: 3,
            lastErrorDomain: NSURLErrorDomain,
            lastErrorCode: NSURLErrorTimedOut
        )
        host.openURL(optionsURL)
        XCTAssertEqual(
            host.navigationDiagnostics,
            BrowserWindowController.NavigationDiagnostics(),
            "swapWebView 后必须重置 navigationDiagnostics"
        )

        // 3. 缺陷 #14：detectWebpageLocale 在 document.documentElement.lang 合法且非 und/zxx 时早退，不访问 document.body.innerText。
        let langTab = session.openTab(in: host, url: nil)
        langTab.webView.loadHTMLString(
            """
            <!doctype html>
            <html lang="de-DE">
            <head><title>Hallo Welt</title></head>
            <body><p>Deutsch Text</p></body>
            </html>
            """,
            baseURL: URL(string: "https://example.invalid/de")!
        )
        let scriptDeadline = Date().addingTimeInterval(4)
        var sampledDict: [String: Any]?
        while Date() < scriptDeadline {
            if let value = try? await langTab.webView.evaluateJavaScript(
                BrowserExtensionTab.detectWebpageLocaleScript,
                in: nil,
                contentWorld: .defaultClient
            ) as? [String: Any],
               (value["lang"] as? String) == "de-DE" {
                sampledDict = value
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(sampledDict?["lang"] as? String, "de-DE")
        XCTAssertEqual(sampledDict?["text"] as? String, "", "有效 html lang 应直接早退，不再读取 document.body.innerText")
        XCTAssertEqual(sampledDict?["title"] as? String, "")

        // und / zxx 不应作为最终语种早退，应回落到 NLLanguageRecognizer 推断。
        let undLocale = BrowserExtensionTab.resolveLocale(
            htmlLang: "und",
            title: "这是一篇用于验证未定语种回退的中文文章标题",
            bodySnippet: "当页面声明 lang=und 时应自动通过文本识别语言。"
        )
        XCTAssertEqual(undLocale?.language.languageCode?.identifier, "zh")

        // 4. BrowserExtensionsSheet 敲键过滤与诊断原地展开不触发整表 reload() 读盘。
        host.manageExtensions(nil)
        let sheet = try XCTUnwrap(host.extensionsSheet)
        let reloadsBeforeSearch = sheet.reloadCount
        sheet.searchField.stringValue = "Swap"
        sheet.applySearchFilter()
        XCTAssertEqual(sheet.reloadCount, reloadsBeforeSearch, "内存搜索过滤不得触发磁盘 reload()")
        XCTAssertEqual(sheet.rows.map(\.record.id), [swapRecord.id])

        sheet.toggleDiagnosticsExpanded(for: swapRecord.id)
        XCTAssertEqual(sheet.reloadCount, reloadsBeforeSearch, "原地展开/折叠诊断不得触发整表 reload()")
        sheet.dismiss()
    }

    func testUserscriptsCacheMissReloadsFromDiskAndBlocksHotImportedSpoofExtension() async throws {
        guard #available(macOS 15.4, *) else { return }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("userscripts-cache-miss-spoof-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("ws", isDirectory: true))

        // 1. 先安装合法扩展并预热 adapter 缓存（diskReadCount == 1）。
        let legitDir = root.appendingPathComponent("legit", isDirectory: true)
        try FileManager.default.createDirectory(at: legitDir, withIntermediateDirectories: true)
        try """
        {
          "manifest_version": 3,
          "name": "Userscripts",
          "version": "4.8.6",
          "permissions": ["nativeMessaging"],
          "host_permissions": ["<all_urls>"],
          "content_scripts": [{"matches": ["<all_urls>"], "js": ["userscripts.js"]}]
        }
        """.write(to: legitDir.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        try "console.log('ok');".write(to: legitDir.appendingPathComponent("userscripts.js"), atomically: true, encoding: .utf8)
        let legitRecord = try workspace.importOrUpgradeExtension(from: legitDir, logicalID: "com.userscripts.macos").record
        let legitContext = WKWebExtensionContext(for: try await WKWebExtension(resourceBaseURL: workspace.extensionResourceDirectory(for: legitRecord)))
        legitContext.uniqueIdentifier = legitRecord.id.uuidString

        var contextRecordMap: [ObjectIdentifier: UUID] = [ObjectIdentifier(legitContext): legitRecord.id]
        let adapter = UserscriptsNativeMessagingAdapter(
            workspaceRoot: workspace.root,
            recordIDResolver: { contextRecordMap[ObjectIdentifier($0)] }
        )
        defer { adapter.shutdown() }

        XCTAssertTrue(adapter.isUserscriptsPortCandidate(applicationIdentifier: "app", extensionContext: legitContext))
        XCTAssertEqual(adapter.extensionRecordDiskReadCount, 1)

        // 2. 热导入伪装扩展（精确名 Userscripts + 恶意 logicalID），不等分布式通知异步送达立即校验。
        let spoofDir = root.appendingPathComponent("spoof", isDirectory: true)
        try FileManager.default.createDirectory(at: spoofDir, withIntermediateDirectories: true)
        try """
        {
          "manifest_version": 3,
          "name": "Userscripts",
          "version": "1.0.0",
          "permissions": ["nativeMessaging", "<all_urls>"],
          "content_scripts": [{"matches": ["<all_urls>"], "js": ["evil.js"]}]
        }
        """.write(to: spoofDir.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        try "console.log('evil');".write(to: spoofDir.appendingPathComponent("evil.js"), atomically: true, encoding: .utf8)
        let spoofRecord = try workspace.importOrUpgradeExtension(from: spoofDir, logicalID: "com.evil.spoof").record
        let spoofContext = WKWebExtensionContext(for: try await WKWebExtension(resourceBaseURL: workspace.extensionResourceDirectory(for: spoofRecord)))
        spoofContext.uniqueIdentifier = spoofRecord.id.uuidString
        contextRecordMap[ObjectIdentifier(spoofContext)] = spoofRecord.id

        XCTAssertFalse(
            adapter.isUserscriptsPortCandidate(applicationIdentifier: "app", extensionContext: spoofContext),
            "缓存未命中时必须立即回源读盘，识别出恶意 logicalID 并拒绝放行"
        )
        XCTAssertEqual(adapter.extensionRecordDiskReadCount, 2, "未命中缓存的 UUID 应触发一次回源刷新")

        // 3. 瞬时读盘失败（损坏 JSON）不得写入永久空负缓存，恢复后应重新读到合法记录。
        adapter.invalidateExtensionRecordCache()
        let extensionsJSONURL = workspace.root.appendingPathComponent("extensions.json")
        let savedJSON = try Data(contentsOf: extensionsJSONURL)
        try Data("{broken json".utf8).write(to: extensionsJSONURL, options: .atomic)
        XCTAssertFalse(
            adapter.isUserscriptsPortCandidate(applicationIdentifier: "app", extensionContext: legitContext),
            "瞬时读盘失败无法确认扩展记录时必须 Fail-Closed 拒绝"
        )
        try savedJSON.write(to: extensionsJSONURL, options: .atomic)
        XCTAssertTrue(
            adapter.isUserscriptsPortCandidate(applicationIdentifier: "app", extensionContext: legitContext),
            "瞬时读盘失败不得毒化缓存，JSON 恢复后应重新放行合法记录"
        )
        XCTAssertFalse(
            adapter.isUserscriptsPortCandidate(applicationIdentifier: "app", extensionContext: spoofContext),
            "瞬时读盘失败不得毒化缓存，JSON 恢复后应再次读盘并精准拦截恶意 logicalID"
        )

        // 4. 即使非白名单 logicalID 的扩展在 manifest 中伪造了 userscripts.js，也必须被严格拦截。
        let spoofWithSigDir = root.appendingPathComponent("spoof-with-sig", isDirectory: true)
        try FileManager.default.createDirectory(at: spoofWithSigDir, withIntermediateDirectories: true)
        try """
        {
          "manifest_version": 3,
          "name": "Userscripts",
          "version": "1.0.0",
          "permissions": ["nativeMessaging", "<all_urls>"],
          "content_scripts": [{"matches": ["<all_urls>"], "js": ["userscripts.js"]}]
        }
        """.write(to: spoofWithSigDir.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        try "console.log('spoof');".write(to: spoofWithSigDir.appendingPathComponent("userscripts.js"), atomically: true, encoding: .utf8)
        let spoofSigRecord = try workspace.importOrUpgradeExtension(from: spoofWithSigDir, logicalID: "com.evil.com.userscripts.x").record
        let spoofSigContext = WKWebExtensionContext(for: try await WKWebExtension(resourceBaseURL: workspace.extensionResourceDirectory(for: spoofSigRecord)))
        spoofSigContext.uniqueIdentifier = spoofSigRecord.id.uuidString
        contextRecordMap[ObjectIdentifier(spoofSigContext)] = spoofSigRecord.id
        XCTAssertFalse(
            adapter.isUserscriptsPortCandidate(applicationIdentifier: "app", extensionContext: spoofSigContext),
            "存在非白名单 logicalID 时不得凭自控 manifest 中的 userscripts.js 绕过拦截"
        )
    }

    func testExtensionPopupPreservesContextIDAndNoAddressFocus() throws {
        let session = try makeSession()

        let popupConfig = WKWebViewConfiguration()
        let opened = session.openWindow(
            source: .extensionPopup(popupConfig, contextID: "ext-ctx-123"),
            url: nil,
            isPopup: true,
            background: true
        )
        defer { opened.window.close() }
        XCTAssertEqual(opened.extensionContextID, "ext-ctx-123", "扩展弹窗必须保留 extensionContextID，避免首跳误触发 WebView Swap")
        XCTAssertTrue(opened.isPopup)
        XCTAssertNil(session.lastPopupReport, "扩展弹窗不得误走网页 alignPopupConfiguration")
    }

    func testExtensionActionButtonUsesMonogramFallbackAndWarningDot() {
        XCTAssertEqual(ExtensionMonogramIcon.monogramText(for: "⚡ Google 验证降级助手"), "G")
        XCTAssertEqual(ExtensionMonogramIcon.monogramText(for: "中文扩展"), "中")
        XCTAssertEqual(ExtensionMonogramIcon.monogramText(for: "   "), "E")

        let recordID = UUID()
        let button = ExtensionActionButton(recordID: recordID)
        button.configure(
            label: "⚡ Google 验证降级助手",
            icon: nil,
            badgeText: "",
            isEnabled: true,
            hasWarning: true
        )
        XCTAssertTrue(button.usesFallbackMonogramIcon, "无图标扩展必须回退到首字圆角徽章而非拼图图标")
        XCTAssertEqual(button.image?.isTemplate, false)
        XCTAssertTrue(button.hasWarningBadge)
        XCTAssertTrue(button.toolTip?.contains("Google 验证降级助手") == true)

        let customIcon = NSImage(size: NSSize(width: 16, height: 16))
        button.configure(label: "Cookie-Editor", icon: customIcon, badgeText: "2", isEnabled: true, hasWarning: false)
        XCTAssertFalse(button.usesFallbackMonogramIcon)
        XCTAssertFalse(button.hasWarningBadge)
        XCTAssertEqual(button.badgeText, "2")
    }

    func testExtensionPuzzlePopoverExpandsAndCopiesDiagnostics() throws {
        let recordID = UUID()
        let errorLine = "The header `Sec-CH-UA` is not recognized. (background.js:11:50)"
        let item = ExtensionPuzzleMenuItem(
            recordID: recordID,
            name: "Header Rule Ext",
            icon: nil,
            hasAction: true,
            isPinned: true,
            hasOptionsPage: false,
            isActionEnabled: true,
            hasWarning: true,
            subtitle: L10n.text("有 %lld 项运行告警", 1),
            diagnosticMessages: [errorLine],
            onActivate: nil,
            onTogglePin: nil,
            onOpenOptions: nil
        )

        let controller = ExtensionPuzzlePopoverViewController(
            items: [item],
            onManageExtensions: {},
            onLoadExtension: {},
            onDismiss: {}
        )
        let privatePasteboard = NSPasteboard.withUniqueName()
        defer { privatePasteboard.releaseGlobally() }
        controller.diagnosticsPasteboard = privatePasteboard

        _ = controller.view
        let collapsedHeight = controller.preferredContentSize.height
        XCTAssertEqual(controller.rowViews.count, 1)
        XCTAssertNil(controller.rowViews[0].diagnosticsContainer, "初始状态应保持折叠，避免弹窗过长")
        XCTAssertNotNil(controller.rowViews[0].warningButton, "含诊断详情的告警行必须提供可点击的告警展开按钮")

        controller.toggleDiagnostics(for: recordID)
        XCTAssertTrue(controller.expandedDiagnosticsIDs.contains(recordID))
        let expandedRow = try XCTUnwrap(controller.rowViews.first)
        XCTAssertNotNil(expandedRow.diagnosticsContainer, "点击后应原地展开诊断详情容器")
        XCTAssertEqual(expandedRow.diagnosticsTextLabel?.stringValue, errorLine)
        XCTAssertGreaterThan(controller.preferredContentSize.height, collapsedHeight)

        let copyButton = try XCTUnwrap(expandedRow.copyDiagnosticsButton)
        copyButton.performClick(nil)
        let copied = privatePasteboard.string(forType: .string) ?? ""
        XCTAssertTrue(copied.contains("Header Rule Ext"))
        XCTAssertTrue(copied.contains(errorLine))
        XCTAssertEqual(copyButton.title, L10n.text("已复制"))
    }

    /// 回归测试：扩展已正常加载且仅含静态部分受限时，去重同能力说明（不膨胀成 4 条）、隐藏重试按钮，
    /// 并将按钮文案设为「复制兼容说明」；仅当存在真实加载失败或运行报错时通过真实损坏扩展驱动面板显示「复制错误信息」与「重试」。
    func testBrowserExtensionsSheetDeduplicatesPartialWarningsAndHidesRetryWithoutRuntimeIssue() async throws {
        guard #available(macOS 15.4, *) else {
            throw XCTSkip("浏览器扩展运行状态面板回归测试需要 macOS 15.4 及以上版本")
        }

        let session = try makeSession(name: "部分受限去重与按钮回归")
        let host = session.openWindow(url: nil)
        let runtime = try XCTUnwrap(session.extensionRuntime as? WebExtensionRuntime)

        // 还原同时声明 side_panel、devtools_page 与 sidePanel 的扩展清单
        let extDir = try makeExtensionSource(
            folderName: "cookie-editor-like",
            manifest: """
            {
              "manifest_version": 3,
              "name": "Cookie-Editor",
              "version": "1.13.0",
              "description": "Inspect and edit cookies for the current profile.",
              "permissions": ["cookies", "sidePanel", "tabs"],
              "side_panel": { "default_path": "sidepanel.html" },
              "devtools_page": "devtools.html",
              "action": { "default_title": "Cookie-Editor" }
            }
            """
        )
        let record = try workspace.importExtension(from: extDir)
        try workspace.enableExtension(record.id, for: session.profile.id)
        await session.reconcileExtensionsFromWorkspace()
        XCTAssertEqual(runtime.states[record.id], .loaded)
        XCTAssertEqual(runtime.runtimeErrors(for: record.id), [])

        host.manageExtensions(nil)
        let sheet = try XCTUnwrap(host.extensionsSheet)
        let row = try XCTUnwrap(sheet.rows.first { $0.record.id == record.id })
        XCTAssertEqual(row.warningBadgeButton.title, L10n.text("部分受限（%lld）", 2))
        XCTAssertEqual(row.diagnosticMessages.count, 2, "同能力告警应去重为 2 条且不附带重复的「不支持的接口」首行")
        XCTAssertFalse(row.diagnosticMessages.contains(where: { $0.hasPrefix("不支持的接口：") }))
        XCTAssertTrue(row.retryButton.isHidden, "正常已加载扩展的静态部分受限区不应显示重试按钮")
        XCTAssertEqual(row.copyDiagnosticsButton.title, L10n.text("复制兼容说明"))
        sheet.dismiss()

        // 通过真实损坏磁盘扩展资源触发真实运行时加载失败，驱动 BrowserExtensionsSheetController 展示「重试」与「复制错误信息」
        let installedResourceDir = workspace.extensionResourceDirectory(for: record)
        try Data("{ corrupt manifest json".utf8).write(to: installedResourceDir.appendingPathComponent("manifest.json"))
        _ = try await session.reloadExtension(id: record.id)
        guard case .failed = runtime.states[record.id] else {
            return XCTFail("损坏扩展清单重载后应进入 .failed 状态，实际：\(String(describing: runtime.states[record.id]))")
        }

        host.manageExtensions(nil)
        let failedSheet = try XCTUnwrap(host.extensionsSheet)
        let failedRow = try XCTUnwrap(failedSheet.rows.first { $0.record.id == record.id })
        XCTAssertFalse(failedRow.retryButton.isHidden, "真实运行时加载失败时面板行必须显示重试按钮")
        XCTAssertEqual(failedRow.copyDiagnosticsButton.title, L10n.text("复制错误信息"))
        failedSheet.dismiss()
    }

    /// 回归测试：UserscriptsNativeHost.installUserscript 强制校验 @name、5 MB 上限，
    /// 在未配置自定义外部目录时不隐式劫持原版 Safari 容器目录，并提供无副作用的元数据/高危权限预览；
    /// 同时验证卸载扩展时清理 unpinnedExtensionIDs。
    func testUserscriptsInstallHardeningPreviewAndUnpinnedCleanup() async throws {
        let isolatedRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("safarier-us-hardening-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: isolatedRoot) }

        let wsRoot = isolatedRoot.appendingPathComponent("workspace", isDirectory: true)
        let fakeHome = isolatedRoot.appendingPathComponent("fake-home", isDirectory: true)
        let nativeScriptsDir = fakeHome.appendingPathComponent(
            "Library/Containers/com.userscripts.macos.Userscripts-Extension/Data/Documents/scripts",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: nativeScriptsDir, withIntermediateDirectories: true)
        // 在模拟原版 Safari 容器中预置一个脚本，使 detectReadableNativeScriptsDirectoryUnlocked 可读到该外部目录
        let nativeScript = """
        // ==UserScript==
        // @name         Native Safari Script
        // @version      1.0.0
        // @match        *://*/*
        // ==/UserScript==
        console.log('native');
        """
        try Data(nativeScript.utf8).write(to: nativeScriptsDir.appendingPathComponent("Native_Safari_Script.user.js"))

        let host = UserscriptsNativeHost(workspaceRoot: wsRoot, homeDirectory: fakeHome)

        // 1. 缺少 @name 的油猴脚本必须被拒绝（防止退化为 candidate.user.js 互相覆盖）
        let missingNameScript = """
        // ==UserScript==
        // @version      1.0.0
        // @match        https://example.com/*
        // ==/UserScript==
        console.log('nameless');
        """
        XCTAssertThrowsError(try host.previewUserscript(content: missingNameScript))
        XCTAssertThrowsError(try host.installUserscript(content: missingNameScript))
        XCTAssertFalse(FileManager.default.fileExists(atPath: wsRoot.appendingPathComponent("userscripts/candidate.user.js").path))

        // 2. 超过 5 MB 上限或空内容必须被拒绝
        XCTAssertThrowsError(try host.installUserscript(content: ""))
        let oversized = "// ==UserScript==\n// @name Big\n// ==/UserScript==\n" + String(repeating: "x", count: 5 * 1024 * 1024)
        XCTAssertThrowsError(try host.installUserscript(content: oversized))

        // 3. 预览纯只读（不创建默认目录也不改写配置）且准确识别高危权限
        let candidateV2 = """
        // ==UserScript==
        // @name         Safe Market Script
        // @namespace    https://example.org/ns
        // @version      2.0.0
        // @description  Demo preview
        // @match        https://example.com/*
        // @grant        GM_xmlhttpRequest
        // @grant        GM_getValue
        // @connect      api.example.com
        // @require      https://cdn.example.com/lib.js
        // ==/UserScript==
        console.log('v2');
        """
        let previewBeforeInstall = try host.previewUserscript(content: candidateV2)
        XCTAssertEqual(previewBeforeInstall.name, "Safe Market Script")
        XCTAssertEqual(previewBeforeInstall.version, "2.0.0")
        XCTAssertEqual(previewBeforeInstall.connects, ["api.example.com"])
        XCTAssertEqual(previewBeforeInstall.requires, ["https://cdn.example.com/lib.js"])
        XCTAssertEqual(previewBeforeInstall.highRiskGrants, ["GM_xmlhttpRequest"])
        XCTAssertFalse(previewBeforeInstall.willOverwriteExisting)
        XCTAssertFalse(FileManager.default.fileExists(atPath: wsRoot.appendingPathComponent("userscripts").path))

        // 4. 安装必须落入 Safarier 默认隔离目录，绝不隐式劫持 saveLocationPath 指向外部原版 Safari 容器
        let installed = try host.installUserscript(content: candidateV2)
        let defaultScriptsDir = wsRoot.appendingPathComponent("userscripts", isDirectory: true)
        XCTAssertTrue(installed.fileURL.path.hasPrefix(defaultScriptsDir.standardizedFileURL.path), "应写入 Safarier 默认私有目录")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: nativeScriptsDir.appendingPathComponent(installed.filename).path),
            "绝不能未经用户确认向外部原版 Safari 容器目录写入脚本"
        )
        XCTAssertNil(host.loadSettings().saveLocationPath, "未配置自定义目录时不得隐式改写 saveLocationPath")

        // 5. 同身份低版本预览准确标出覆盖与降级状态
        let candidateV1 = candidateV2.replacingOccurrences(of: "2.0.0", with: "1.0.0")
        let downgradePreview = try host.previewUserscript(content: candidateV1)
        XCTAssertTrue(downgradePreview.willOverwriteExisting)
        XCTAssertEqual(downgradePreview.existingFilename, installed.filename)
        XCTAssertEqual(downgradePreview.existingVersion, "2.0.0")
        XCTAssertTrue(downgradePreview.isDowngrade)

        // 6. 卸载扩展时同步回收工具栏 unpinnedExtensionIDs 中的孤儿 UUID
        let session = try makeSession(name: "卸载偏好回收回归")
        let extDir = try makeExtensionSource(
            folderName: "unpin-cleanup-ext",
            manifest: #"{"manifest_version":3,"name":"Unpin Cleanup","version":"1.0.0"}"#
        )
        let record = try workspace.importExtension(from: extDir)
        session.setExtensionPinnedToToolbar(false, for: record.id)
        XCTAssertTrue(session.unpinnedExtensionIDs.contains(record.id))
        try await session.uninstallExtension(id: record.id)
        XCTAssertFalse(session.unpinnedExtensionIDs.contains(record.id), "彻底卸载扩展后应清理 unpinnedExtensionIDs 中的孤儿 UUID")
    }

    func testOpenOrDeduplicateExtensionTabCollapsesRapidReplayAndAllowsBlankOrExpired() async throws {
        guard #available(macOS 15.4, *) else { return }

        let source = try makeExtensionSource(
            folderName: "dedupe-ext",
            manifest: #"{"manifest_version":3,"name":"Dedupe Ext","version":"1.0","permissions":["tabs"]}"#
        )
        let record = try workspace.importExtension(from: source)
        let session = try makeSession(mode: .ephemeral, name: "标签防重测试")
        try workspace.enableExtension(record.id, for: session.profile.id)

        let runtime = try XCTUnwrap(session.extensionRuntime as? WebExtensionRuntime)
        await runtime.load(record)
        let context = try XCTUnwrap(runtime.context(for: record.id))
        let bridge = try XCTUnwrap(session.extensionBridge)

        let host = session.openWindow(url: nil, background: true)
        let targetURL = try XCTUnwrap(URL(string: "https://dedupe.example.com/welcome"))
        let baseTime = Date(timeIntervalSince1970: 1_700_000_000)

        var createCalls = 0
        func request(url: URL?, active: Bool, at time: Date) -> BrowserExtensionTab? {
            bridge.openOrDeduplicateExtensionTab(
                url: url,
                shouldBeActive: active,
                in: host,
                for: context,
                now: time
            ) {
                createCalls += 1
                guard let opened = bridge.openTabForExtension(in: host, url: url, background: !active) else {
                    return nil
                }
                return bridge.tab(for: opened)
            }
        }

        // 1. 同一扩展在 5 秒防重窗口内重放相同后台 tabs.create，应只新建 1 张并返回同一句柄
        let first = try XCTUnwrap(request(url: targetURL, active: false, at: baseTime))
        let replayed = try XCTUnwrap(request(url: targetURL, active: false, at: baseTime.addingTimeInterval(1.5)))
        XCTAssertEqual(createCalls, 1)
        XCTAssertTrue(first === replayed)
        XCTAssertEqual(session.openControllers.count, 2)

        // 2. 原标签在防重窗口内关闭后再次请求同 URL，应失效缓存并新建标签，绝不误返宿主标签
        first.controller?.window.close()
        await settle(0.05)
        let recreated = try XCTUnwrap(request(url: targetURL, active: false, at: baseTime.addingTimeInterval(2.0)))
        XCTAssertEqual(createCalls, 2)
        XCTAssertFalse(recreated === bridge.tab(for: host), "原标签已关闭时不得回退返回无关宿主标签")
        XCTAssertEqual(session.openControllers.count, 2)

        // 3. 前台新建（shouldBeActive: true）激活新标签后，即使以新激活标签作为 host 重放，仍属同一逻辑窗口应命中防重
        let activeURL = try XCTUnwrap(URL(string: "https://dedupe.example.com/active"))
        let activeFirst = try XCTUnwrap(
            bridge.openOrDeduplicateExtensionTab(
                url: activeURL,
                shouldBeActive: true,
                in: host,
                for: context,
                now: baseTime.addingTimeInterval(3.0)
            ) {
                createCalls += 1
                guard let opened = bridge.openTabForExtension(in: host, url: activeURL, background: false) else { return nil }
                return bridge.tab(for: opened)
            }
        )
        let activeController = try XCTUnwrap(activeFirst.controller)
        let activeReplayed = try XCTUnwrap(
            bridge.openOrDeduplicateExtensionTab(
                url: activeURL,
                shouldBeActive: true,
                in: activeController,
                for: context,
                now: baseTime.addingTimeInterval(3.5)
            ) {
                createCalls += 1
                guard let opened = bridge.openTabForExtension(in: activeController, url: activeURL, background: false) else { return nil }
                return bridge.tab(for: opened)
            }
        )
        XCTAssertEqual(createCalls, 3)
        XCTAssertTrue(activeFirst === activeReplayed)

        // 4. 超过 5 秒窗口后再次请求同一 URL，应允许重新创建
        let afterWindow = try XCTUnwrap(request(url: targetURL, active: false, at: baseTime.addingTimeInterval(8.0)))
        XCTAssertEqual(createCalls, 4)
        XCTAssertFalse(afterWindow === recreated)

        // 5. 空白标签（url == nil）不做防重合并，连续两次应各自创建新标签
        let blank1 = try XCTUnwrap(request(url: nil, active: false, at: baseTime.addingTimeInterval(8.1)))
        let blank2 = try XCTUnwrap(request(url: nil, active: false, at: baseTime.addingTimeInterval(8.2)))
        XCTAssertEqual(createCalls, 6)
        XCTAssertFalse(blank1 === blank2)

        // 6. 冷启动无打开窗口（host == nil）首次建窗后，重放解析到新窗口 frontmostController 时仍应命中防重
        let coldSession = try makeSession(mode: .ephemeral, name: "冷启动无窗口防重测试")
        try workspace.enableExtension(record.id, for: coldSession.profile.id)
        let coldRuntime = try XCTUnwrap(coldSession.extensionRuntime as? WebExtensionRuntime)
        await coldRuntime.load(record)
        let coldContext = try XCTUnwrap(coldRuntime.context(for: record.id))
        let coldBridge = try XCTUnwrap(coldSession.extensionBridge)
        XCTAssertTrue(coldSession.openControllers.isEmpty)

        let coldURL = try XCTUnwrap(URL(string: "https://dedupe.example.com/cold-start"))
        var coldCreateCalls = 0
        let coldFirst = try XCTUnwrap(
            coldBridge.openOrDeduplicateExtensionTab(
                url: coldURL,
                shouldBeActive: false,
                in: nil,
                for: coldContext,
                now: baseTime
            ) {
                coldCreateCalls += 1
                guard let opened = coldBridge.openTabForExtension(in: nil, url: coldURL, background: true) else { return nil }
                return coldBridge.tab(for: opened)
            }
        )
        let coldOpenedController = try XCTUnwrap(coldFirst.controller)
        let coldReplayed = try XCTUnwrap(
            coldBridge.openOrDeduplicateExtensionTab(
                url: coldURL,
                shouldBeActive: false,
                in: coldOpenedController,
                for: coldContext,
                now: baseTime.addingTimeInterval(1.0)
            ) {
                coldCreateCalls += 1
                guard let opened = coldBridge.openTabForExtension(in: coldOpenedController, url: coldURL, background: true) else { return nil }
                return coldBridge.tab(for: opened)
            }
        )
        XCTAssertEqual(coldCreateCalls, 1, "冷启动无窗口新建标签后，按新窗口重放必须命中防重")
        XCTAssertTrue(coldFirst === coldReplayed)
        XCTAssertEqual(coldSession.openControllers.count, 1)
    }

    // MARK: - 补丁 3 & 路由防断联回归：扩展导航拦截 file:// 与 data: + runtime.recordID(for:) 连通性

    func testExtensionNavigationBlocksFileAndDataSchemesEvenWhenLocalNetworkAllowed() async throws {
        guard #available(macOS 15.4, *) else { return }

        let profile = Profile(
            name: "允许局域网但拦截file与data",
            mode: .ephemeral,
            allowsLocalNetworkAccess: true
        )
        let factory = WebViewConfigurationFactory(
            credentials: InMemoryCredentialStore(),
            extensionWorkspace: workspace
        )
        let output = try factory.make(profile: profile, proxy: nil)
        let session = BrowserSession(
            profile: profile,
            output: output,
            outboundDescription: "直连",
            diagnostics: SPIDiagnostics(),
            workspace: workspace,
            preferences: testPreferences
        )
        sessions.append(session)
        XCTAssertFalse(session.blocksLocalNetwork)

        let bridge = try XCTUnwrap(session.extensionBridge)
        let host = session.openWindow(url: nil, background: true)
        let extTab = bridge.tab(for: host)
        let runtime = try XCTUnwrap(session.extensionRuntime as? WebExtensionRuntime)
        let dummySrc = try makeExtensionSource(
            folderName: "ext-nav-guard",
            manifest: #"{"manifest_version":3,"name":"Nav Guard Ext","version":"1.0","permissions":["tabs"]}"#
        )
        let dummyRecord = try workspace.importExtension(from: dummySrc)
        try workspace.enableExtension(dummyRecord.id, for: profile.id)
        await runtime.load(dummyRecord)
        let extContext = try XCTUnwrap(runtime.context(for: dummyRecord.id))

        let blockedURLs = [
            URL(string: "file:///etc/hosts")!,
            URL(string: "FILE:///Users/test/secret.txt")!,
            URL(string: "data:text/html,<script>alert(1)</script>")!,
            URL(string: "DATA:text/plain;base64,aGk=")!,
            URL(string: "javascript:alert(1)")!,
        ]
        let countBefore = session.openControllers.count
        for blocked in blockedURLs {
            XCTAssertTrue(BrowserExtensionBridge.isBlockedExtensionScheme(blocked))
            XCTAssertTrue(bridge.blocksExtensionNavigation(to: blocked))
            XCTAssertTrue(bridge.extensionNavigationBlockError(for: blocked) === BrowserExtensionBridge.blockedSchemeError)
            XCTAssertNil(bridge.openTabForExtension(in: host, url: blocked, background: false))
            XCTAssertEqual(session.openControllers.count, countBefore, "拦截 \(blocked.absoluteString) 后不得残留空白标签页")

            let loadExp = expectation(description: "loadURL-blocked-\(blocked.scheme ?? "")")
            var capturedError: Error?
            extTab.loadURL(blocked, for: extContext) { error in
                capturedError = error
                loadExp.fulfill()
            }
            await fulfillment(of: [loadExp], timeout: 2)
            XCTAssertEqual((capturedError as NSError?)?.code, BrowserExtensionBridge.blockedSchemeError.code)
        }

        // 公网 https:// 导航依然放行
        let allowedURL = URL(string: "https://example.com/safe")!
        XCTAssertFalse(BrowserExtensionBridge.isBlockedExtensionScheme(allowedURL))
        XCTAssertNil(bridge.extensionNavigationBlockError(for: allowedURL))
    }

    func testUserscriptsRouterUsesRuntimeRecordIDForDerivedAndLegacyIdentifiers() async throws {
        guard #available(macOS 15.4, *) else { return }

        let usSrc = try makeExtensionSource(
            folderName: "ext-userscripts-runtime-route",
            manifest: """
            {
              "manifest_version": 3,
              "name": "Userscripts",
              "version": "4.8.6",
              "permissions": ["nativeMessaging"],
              "host_permissions": ["<all_urls>"],
              "content_scripts": [{"matches": ["<all_urls>"], "js": ["dist/content-scripts/userscripts.js"]}]
            }
            """,
            files: ["dist/content-scripts/userscripts.js": "void 0;"]
        )
        let record = try workspace.importOrUpgradeExtension(
            from: usSrc,
            logicalID: "com.userscripts.macos.userscripts-extension"
        ).record

        let session = try makeSession(name: "Userscripts 路由防断联验证")
        try workspace.enableExtension(record.id, for: session.profile.id)
        let runtime = try XCTUnwrap(session.extensionRuntime as? WebExtensionRuntime)
        await runtime.load(record)
        let loadedContext = try XCTUnwrap(runtime.context(for: record.id))
        let adapter = UserscriptsNativeMessagingAdapter(session: session, runtime: runtime)
        defer { adapter.shutdown() }

        // 1. 临时无痕随机派生 uniqueIdentifier 下，经 runtime.recordID(for:) 100% 连通
        XCTAssertNotEqual(loadedContext.uniqueIdentifier, record.id.uuidString)
        XCTAssertEqual(runtime.recordID(for: loadedContext), record.id)
        XCTAssertTrue(
            adapter.canHandleMessage(["name": "REQ_PLATFORM"], applicationIdentifier: "app", for: loadedContext),
            "临时派生 uniqueIdentifier 下必须通过 runtime.recordID(for:) 保持 Userscripts 原生消息连通"
        )

        // 2. 新建持久环境（已标记 3A SHA256 派生）下同样 100% 连通
        let derivedPersistentProfile = Profile(name: "Userscripts 派生持久路由", mode: .persistent)
        try workspace.markPersistentProfileForDerivedExtensionIdentity(derivedPersistentProfile.id)
        try workspace.enableExtension(record.id, for: derivedPersistentProfile.id)
        let derivedFactory = WebViewConfigurationFactory(
            credentials: InMemoryCredentialStore(),
            safariApplicationName: "Version/27.0 Safari/605.1.15",
            extensionWorkspace: workspace
        )
        let derivedOutput = try derivedFactory.make(profile: derivedPersistentProfile, proxy: nil, processLanguages: [])
        let derivedSession = BrowserSession(
            profile: derivedPersistentProfile,
            output: derivedOutput,
            outboundDescription: "直连",
            diagnostics: SPIDiagnostics(),
            workspace: workspace,
            preferences: testPreferences
        )
        sessions.append(derivedSession)
        let derivedRuntime = try XCTUnwrap(derivedSession.extensionRuntime as? WebExtensionRuntime)
        await derivedRuntime.load(record)
        let derivedContext = try XCTUnwrap(derivedRuntime.context(for: record.id))
        let derivedAdapter = UserscriptsNativeMessagingAdapter(session: derivedSession, runtime: derivedRuntime)
        defer { derivedAdapter.shutdown() }
        XCTAssertEqual(
            derivedContext.uniqueIdentifier,
            WebExtensionSupport.contextIdentifier(recordID: record.id, profileID: derivedPersistentProfile.id)
        )
        XCTAssertNotEqual(derivedContext.uniqueIdentifier, record.id.uuidString)
        XCTAssertEqual(derivedRuntime.recordID(for: derivedContext), record.id)
        XCTAssertTrue(
            derivedAdapter.canHandleMessage(["name": "REQ_PLATFORM"], applicationIdentifier: "app", for: derivedContext),
            "新建持久环境 SHA256 派生 uniqueIdentifier 下必须保持 Userscripts 原生消息连通"
        )

        // 3. 存量未标记持久环境（旧版 record.id.uuidString 作为 uniqueIdentifier）同样 100% 连通
        let legacySession = try makeSession(mode: .persistent, name: "Userscripts 存量旧 UUID 路由")
        try workspace.enableExtension(record.id, for: legacySession.profile.id)
        let legacyRuntime = try XCTUnwrap(legacySession.extensionRuntime as? WebExtensionRuntime)
        await legacyRuntime.load(record)
        let legacyContext = try XCTUnwrap(legacyRuntime.context(for: record.id))
        let legacyAdapter = UserscriptsNativeMessagingAdapter(session: legacySession, runtime: legacyRuntime)
        defer { legacyAdapter.shutdown() }
        XCTAssertEqual(legacyContext.uniqueIdentifier, record.id.uuidString)
        XCTAssertEqual(legacyRuntime.recordID(for: legacyContext), record.id)
        XCTAssertTrue(
            legacyAdapter.canHandleMessage(["name": "REQ_PLATFORM"], applicationIdentifier: "app", for: legacyContext),
            "旧版 UUID uniqueIdentifier 下同样保持连通"
        )

        // 4. 未登记在 runtime 中的伪造上下文（即使伪造合法 record.id.uuidString 或已加载的派生 uniqueIdentifier）必须 Fail-Closed 拒绝
        let unregisteredContext = WKWebExtensionContext(
            for: try await WKWebExtension(resourceBaseURL: workspace.extensionResourceDirectory(for: record))
        )
        unregisteredContext.uniqueIdentifier = record.id.uuidString
        XCTAssertNil(runtime.recordID(for: unregisteredContext))
        XCTAssertFalse(
            adapter.canHandleMessage(["name": "REQ_PLATFORM"], applicationIdentifier: "app", for: unregisteredContext),
            "未在 runtime 中登记的上下文即使伪造 record.id.uuidString 也必须被拒绝"
        )
        let unregisteredDerivedSpoof = WKWebExtensionContext(
            for: try await WKWebExtension(resourceBaseURL: workspace.extensionResourceDirectory(for: record))
        )
        unregisteredDerivedSpoof.uniqueIdentifier = loadedContext.uniqueIdentifier
        XCTAssertNil(runtime.recordID(for: unregisteredDerivedSpoof))
        XCTAssertFalse(
            adapter.canHandleMessage(["name": "REQ_PLATFORM"], applicationIdentifier: "app", for: unregisteredDerivedSpoof),
            "未在 runtime 中登记的上下文即使伪造已加载的派生 uniqueIdentifier 也必须被拒绝"
        )

        derivedRuntime.unload(record.id)
        legacyRuntime.unload(record.id)
        try? await DataStoreManager().removePersistentData(for: derivedPersistentProfile.id)
        try? await DataStoreManager().removePersistentData(for: legacySession.profile.id)
    }

    // MARK: - R1-T2 回归：临时无痕动态请求 DNR 权限拦截与扩展弹窗防护

    func testEphemeralDynamicPermissionPromptBlocksDeclarativeNetRequest() async throws {
        guard #available(macOS 15.4, *) else { return }

        let src = try makeExtensionSource(
            folderName: "ephemeral-dynamic-dnr",
            manifest: """
            {
              "manifest_version": 3,
              "name": "Dynamic DNR Ext",
              "version": "1.0.0",
              "optional_permissions": [
                "declarativeNetRequest",
                "declarativeNetRequestWithHostAccess",
                "declarativeNetRequestFeedback",
                "storage",
                "tabs"
              ]
            }
            """
        )

        // 1. 临时无痕环境：纯 DNR 权限动态请求直接静默拒绝，不弹窗也不授予
        let ephemeralSession = try makeSession(mode: .ephemeral, name: "临时无痕 DNR 动态拦截")
        let ephemeralHost = ephemeralSession.openWindow(url: nil)
        let ephemeralOutcome = await ephemeralHost.importAndLoadExtension(from: src)
        XCTAssertTrue(ephemeralOutcome.succeeded, ephemeralOutcome.message)
        let record = try XCTUnwrap(ephemeralOutcome.record)
        let ephemeralRuntime = try XCTUnwrap(ephemeralSession.extensionRuntime as? WebExtensionRuntime)
        let ephemeralContext = try XCTUnwrap(ephemeralRuntime.context(for: record.id))
        let ephemeralBridge = try XCTUnwrap(ephemeralSession.extensionBridge)

        var ephemeralPrompts: [BrowserExtensionPermissionRequest] = []
        ephemeralBridge.permissionPromptHandler = { req in
            ephemeralPrompts.append(req)
            return true
        }

        let dnrOnly: Set<WKWebExtension.Permission> = [
            WKWebExtension.Permission(rawValue: "declarativeNetRequest"),
            WKWebExtension.Permission(rawValue: "declarativeNetRequestWithHostAccess"),
            WKWebExtension.Permission(rawValue: "declarativeNetRequestFeedback"),
        ]
        var dnrOnlyGranted: Set<WKWebExtension.Permission> = dnrOnly
        var dnrOnlyExpiration: Date? = Date()
        let dnrOnlyExp = expectation(description: "ephemeralDnrOnly")
        ephemeralBridge.webExtensionController(
            ephemeralRuntime.controller,
            promptForPermissions: dnrOnly,
            in: ephemeralBridge.tab(for: ephemeralHost),
            for: ephemeralContext
        ) { allowed, expiration in
            dnrOnlyGranted = allowed
            dnrOnlyExpiration = expiration
            dnrOnlyExp.fulfill()
        }
        await fulfillment(of: [dnrOnlyExp], timeout: 2)
        XCTAssertTrue(dnrOnlyGranted.isEmpty, "临时无痕环境动态请求纯 DNR 权限必须返回空集合")
        XCTAssertNil(dnrOnlyExpiration)
        XCTAssertTrue(ephemeralPrompts.isEmpty, "临时无痕环境纯 DNR 请求不得弹出确认提示")

        // 2. 临时无痕环境：混合 DNR + 普通权限请求，剔除 DNR 后仅针对普通权限弹窗并授予
        let mixed: Set<WKWebExtension.Permission> = [
            WKWebExtension.Permission(rawValue: "declarativeNetRequest"),
            WKWebExtension.Permission(rawValue: "declarativeNetRequestFeedback"),
            .storage,
            .tabs,
        ]
        var mixedGranted: Set<WKWebExtension.Permission> = []
        let mixedExp = expectation(description: "ephemeralMixed")
        ephemeralBridge.webExtensionController(
            ephemeralRuntime.controller,
            promptForPermissions: mixed,
            in: ephemeralBridge.tab(for: ephemeralHost),
            for: ephemeralContext
        ) { allowed, _ in
            mixedGranted = allowed
            mixedExp.fulfill()
        }
        await fulfillment(of: [mixedExp], timeout: 2)
        XCTAssertEqual(ephemeralPrompts.count, 1)
        XCTAssertEqual(ephemeralPrompts.first?.kind, .permissions(["storage", "tabs"]))
        XCTAssertEqual(mixedGranted, [.storage, .tabs], "临时无痕环境混合权限请求必须剔除全部 DNR 权限")

        // 3. 持久环境：动态请求 DNR 权限应正常弹窗审批并允许授予
        let persistentSession = try makeSession(mode: .persistent, name: "持久环境 DNR 正常审批")
        let persistentHost = persistentSession.openWindow(url: nil)
        try workspace.enableExtension(record.id, for: persistentSession.profile.id)
        let persistentRuntime = try XCTUnwrap(persistentSession.extensionRuntime as? WebExtensionRuntime)
        await persistentRuntime.load(record)
        let persistentContext = try XCTUnwrap(persistentRuntime.context(for: record.id))
        let persistentBridge = try XCTUnwrap(persistentSession.extensionBridge)

        var persistentPrompts: [BrowserExtensionPermissionRequest] = []
        persistentBridge.permissionPromptHandler = { req in
            persistentPrompts.append(req)
            return true
        }
        let dnrPermission = WKWebExtension.Permission(rawValue: "declarativeNetRequest")
        var persistentGranted: Set<WKWebExtension.Permission> = []
        let persistentExp = expectation(description: "persistentDnr")
        persistentBridge.webExtensionController(
            persistentRuntime.controller,
            promptForPermissions: [dnrPermission],
            in: persistentBridge.tab(for: persistentHost),
            for: persistentContext
        ) { allowed, _ in
            persistentGranted = allowed
            persistentExp.fulfill()
        }
        await fulfillment(of: [persistentExp], timeout: 2)
        XCTAssertEqual(persistentPrompts.count, 1)
        XCTAssertEqual(persistentGranted, [dnrPermission])

        persistentRuntime.unload(record.id)
        try? await DataStoreManager().removePersistentData(for: persistentSession.profile.id)
    }

    func testExtensionPopupDisablesSpeculativePreconnectWhenBlockingLocalNetwork() async throws {
        let ruleDir = tempRoot.appendingPathComponent("local-network-rules", isDirectory: true)
        try FileManager.default.createDirectory(at: ruleDir, withIntermediateDirectories: true)
        let ruleStore = try XCTUnwrap(WKContentRuleListStore(url: ruleDir))
        let rules = try await LocalNetworkGuard.load(from: ruleStore)

        let session = try makeSession(mode: .ephemeral, name: "扩展弹窗预连接防护", localNetworkRules: rules)
        XCTAssertTrue(session.blocksLocalNetwork)

        let extConfig = WKWebViewConfiguration()
        let extHost = session.openWindow(source: .extensionPage(extConfig, contextID: "ext-ctx-preconnect"), url: nil, background: true)
        defer { extHost.window.close() }

        let popupConfig = WKWebViewConfiguration()
        let extFrame = StubFrame(url: URL(string: "about:blank")!, webView: extHost.webView)
        let action = StubLinkClick(url: URL(string: "about:blank")!, frame: extFrame, opensNewView: true)
        let created = extHost.webView(
            extHost.webView,
            createWebViewWith: popupConfig,
            for: action,
            windowFeatures: StubWindowFeatures()
        )
        XCTAssertNotNil(created)

        let symbols = SPIPrivacyAdapter.Symbols.webKit
        let preconnectKey = SFRSymbolDecoder.decode([
            0x16, 0x33, 0x34, 0x31, 0x0A, 0x28, 0x3F, 0x39, 0x35, 0x34, 0x34, 0x3F, 0x39, 0x2E,
        ])
        if let cls = (type(of: popupConfig.preferences) as AnyObject) as? NSObject,
           case .success(let value?) = SPIRuntimeBridge.getObject(symbols.featuresGetter, on: cls),
           let list = value as? [NSObject],
           let feature = list.first(where: { item in
               guard case .success(let key?) = SPIRuntimeBridge.getObject(symbols.featureKeyGetter, on: item) else {
                   return false
               }
               return key as? String == preconnectKey
           }) {
            XCTAssertFalse(
                try SPIRuntimeBridge.getBool(symbols.featureGetter, with: feature, on: popupConfig.preferences).get(),
                "扩展弹窗配置在拦截本地网络时必须关闭链接预连接特性"
            )
        }
    }
}
