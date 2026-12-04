import XCTest
import AppKit
import UniformTypeIdentifiers
import WebKit
import SafarierCore
import SafarierWebKit
@testable import Safarier

/// 浏览器窗口层原生 Web 扩展端到端验收测试（覆盖 S4、S5、S6、S7、S8、S9）。
@MainActor
final class BrowserExtensionTests: XCTestCase {
    private var tempRoot: URL!
    private var workspace: SafarierWorkspace!
    private var sessions: [BrowserSession] = []

    override func setUp() async throws {
        _ = NSApplication.shared
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("safarier-browser-ext-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        workspace = SafarierWorkspace(root: tempRoot.appendingPathComponent("workspace", isDirectory: true))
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
        name: String = "扩展测试环境"
    ) throws -> BrowserSession {
        let profile = Profile(name: name, mode: mode)
        let factory = WebViewConfigurationFactory(
            credentials: InMemoryCredentialStore(),
            safariApplicationName: "Version/27.0 Safari/605.1.15",
            extensionWorkspace: workspace
        )
        let output = try factory.make(profile: profile, proxy: nil, processLanguages: [])
        let created = BrowserSession(
            profile: profile,
            output: output,
            outboundDescription: "直连",
            diagnostics: SPIDiagnostics(),
            workspace: workspace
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

        // S9：快速重复加载/卸载与开关窗口不崩溃、状态一致
        for _ in 0..<5 {
            runtime.unload(record.id)
            await runtime.load(record)
        }
        XCTAssertEqual(runtime.states[record.id], .loaded)
        XCTAssertEqual(win.extensionToolbarButtons.count, 1)

        runtime.unload(record.id)
        XCTAssertTrue(win.extensionToolbarButtons.isEmpty)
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

        // 1. 校验共享扩展导入面板支持目录以及 .app/.appex/.zip/.crx
        let allowedTypes = ExtensionImportPanel.allowedContentTypes
        XCTAssertTrue(allowedTypes.contains(.folder))
        XCTAssertTrue(allowedTypes.contains(.application))
        XCTAssertTrue(allowedTypes.contains { UTType.applicationBundle.conforms(to: $0) })
        let allowedExtensions = Set(allowedTypes.compactMap(\.preferredFilenameExtension))
        XCTAssertTrue(allowedExtensions.contains("zip"))
        XCTAssertTrue(allowedExtensions.contains("appex"))
        XCTAssertTrue(allowedExtensions.contains("crx"))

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
        try FileManager.default.removeItem(at: workspace.extensionResourceURL(for: corruptRecord.id).appendingPathComponent("manifest.json"))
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

        // 验证默认中文 NSAlert 文案完整清晰
        let alert = bridge.makePermissionAlert(for: capturedRequests[0])
        XCTAssertTrue(alert.messageText.contains("Sheet Test Ext"))
        XCTAssertEqual(alert.buttons.map(\.title), [L10n.text("允许"), L10n.text("拒绝")])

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
        XCTAssertTrue(openPanel.message.contains(".app"), "扩展打开面板提示文案应包含 .app")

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

        // 2. 使用轻量 nativeMessaging 扩展验证 sendNativeMessage 与 connectNative 端口广播全通
        let probeSource = try makeExtensionSource(
            folderName: "ext-native-probe",
            manifest: """
            {
              "manifest_version": 2,
              "name": "Userscripts Probe",
              "version": "1.0",
              "permissions": ["nativeMessaging", "<all_urls>"],
              "background": { "scripts": ["bg.js"], "persistent": false },
              "content_scripts": [{ "matches": ["https://example.com/*"], "js": ["cs.js"], "run_at": "document_end" }]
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
                "cs.js": """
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
        var syncScopes: [String] = []
        session.onExtensionsDidChange = { scope in
            syncScopes.append(scope)
        }
        let expectedScope = ExtensionsSyncNotification.workspaceScope(for: workspace.root)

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
        XCTAssertEqual(syncScopes.last, expectedScope)
        let countAfterInstall = syncScopes.count

        // 2. 原地升级到 v2.0 -> 保留同一 record.id 并热重载新版本，发送同步通知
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
        XCTAssertGreaterThan(syncScopes.count, countAfterInstall)
        XCTAssertEqual(syncScopes.last, expectedScope)

        // 3. 尝试降级回 v1.0 -> 走 DisplayText.describe 返回清晰降级拒绝提示
        let downgradeOutcome = await host.importAndLoadExtension(from: v1Dir)
        XCTAssertFalse(downgradeOutcome.succeeded)
        XCTAssertTrue(downgradeOutcome.message.contains("v2.0"))
        XCTAssertTrue(downgradeOutcome.message.contains("v1.0"))

        // 4. BrowserSession 的 disableAndUnloadExtension / enableAndLoadExtension 均广播同步通知
        let countBeforeToggle = syncScopes.count
        try session.disableAndUnloadExtension(id: upgradedRecord.id)
        XCTAssertEqual(syncScopes.count, countBeforeToggle + 1)
        XCTAssertEqual(syncScopes.last, expectedScope)

        let enabledRecord = try await session.enableAndLoadExtension(id: upgradedRecord.id)
        XCTAssertEqual(enabledRecord?.id, upgradedRecord.id)
        XCTAssertEqual(syncScopes.count, countBeforeToggle + 2)
        XCTAssertEqual(syncScopes.last, expectedScope)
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
}
