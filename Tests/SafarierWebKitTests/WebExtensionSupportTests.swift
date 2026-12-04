import XCTest
import WebKit
import SafarierCore
@testable import SafarierWebKit

@MainActor
final class WebExtensionSupportTests: XCTestCase {
    private func makeTempDirectory(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeExtensionSource(
        at directory: URL,
        manifest: String,
        files: [String: String] = [:]
    ) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(manifest.utf8).write(to: directory.appendingPathComponent("manifest.json"))
        for (name, content) in files {
            let fileURL = directory.appendingPathComponent(name)
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data(content.utf8).write(to: fileURL)
        }
    }

    func testAttachLoadsEnabledManifestOnSupportedRuntime() async throws {
        let root = try makeTempDirectory("webextension-runtime")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source", isDirectory: true)
        try writeExtensionSource(
            at: source,
            manifest: #"{"manifest_version":3,"name":"Runtime Test","version":"1.0","content_scripts":[{"matches":["https://example.com/*"],"js":["content.js"]}]}"#,
            files: ["content.js": "void 0;"]
        )

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let profile = Profile(name: "extensions", mode: .ephemeral)
        let record = try workspace.importExtension(from: source)
        try workspace.enableExtension(record.id, for: profile.id)
        let configuration = WKWebViewConfiguration()
        let mount = WebExtensionSupport.attach(profile: profile, workspace: workspace, to: configuration)
        if #available(macOS 15.4, *) {
            let runtime = try XCTUnwrap(mount.runtime)
            XCTAssertNotNil(configuration.webExtensionController)
            XCTAssertEqual(mount.state, .active("1 extension context(s) scheduled for native loading"))
            XCTAssertFalse(mount.state.summary.contains("(records.count)"))
            await runtime.waitUntilSettled()
            XCTAssertEqual(runtime.states[record.id], .loaded, "native extension loading failed: \(String(describing: runtime.states[record.id]))")
        } else {
            XCTAssertNil(mount.runtime)
            XCTAssertEqual(mount.state.name, "unavailable")
        }
    }

    func testAttachWithoutEnabledRecordsKeepsControllerReadyForLaterInstall() throws {
        let root = try makeTempDirectory("webextension-empty")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root)
        let configuration = WKWebViewConfiguration()
        let mount = WebExtensionSupport.attach(profile: Profile(name: "empty", mode: .ephemeral), workspace: workspace, to: configuration)
        XCTAssertNotNil(mount.runtime)
        XCTAssertEqual(mount.state.name, "notRequested")
        if #available(macOS 15.4, *) {
            XCTAssertNotNil(configuration.webExtensionController)
        }
    }

    func testControllerIsolationAndProxyBindingAcrossPersistentAndEphemeralProfiles() throws {
        guard #available(macOS 15.4, *) else { return }

        let root = try makeTempDirectory("webextension-isolation")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root)

        let credentials = InMemoryCredentialStore()
        let proxy = ProxySettings(name: "socks", kind: .socks5, host: "127.0.0.1", port: 21080, username: "user")
        try credentials.setPassword("pass", forKey: proxy.credentialKey)

        let safariUA = "Version/27.0 Safari/605.1.15"
        let factory = WebViewConfigurationFactory(
            credentials: credentials,
            safariApplicationName: safariUA,
            extensionWorkspace: workspace
        )

        // 1. 持久环境 + 代理绑定
        let persistentProfile = Profile(name: "persistent", mode: .persistent, proxyID: proxy.id)
        let persistentOutput = try factory.make(profile: persistentProfile, proxy: proxy, processLanguages: [])
        let persistentStore = persistentOutput.configuration.websiteDataStore
        let persistentController = try XCTUnwrap(persistentOutput.configuration.webExtensionController)
        let persistentConfig = persistentController.configuration

        XCTAssertTrue(persistentConfig.isPersistent)
        XCTAssertEqual(persistentConfig.identifier, persistentProfile.id)
        XCTAssertTrue(persistentConfig.defaultWebsiteDataStore === persistentStore)
        XCTAssertTrue(persistentConfig.webViewConfiguration.websiteDataStore === persistentStore)
        XCTAssertNil(persistentConfig.webViewConfiguration.webExtensionController)
        XCTAssertEqual(persistentConfig.defaultWebsiteDataStore.proxyConfigurations.count, 1)
        XCTAssertEqual(persistentConfig.webViewConfiguration.websiteDataStore.proxyConfigurations.count, 1)
        XCTAssertEqual(persistentConfig.webViewConfiguration.applicationNameForUserAgent, safariUA)
        XCTAssertTrue(persistentConfig.webViewConfiguration.preferences.isElementFullscreenEnabled)
        XCTAssertEqual(persistentConfig.webViewConfiguration.mediaTypesRequiringUserActionForPlayback, .audio)
        XCTAssertTrue(persistentConfig.webViewConfiguration.upgradeKnownHostsToHTTPS)

        // 2. 临时环境 + 代理绑定
        let ephemeralProfile = Profile(name: "ephemeral", mode: .ephemeral, proxyID: proxy.id)
        let ephemeralOutput = try factory.make(profile: ephemeralProfile, proxy: proxy, processLanguages: [])
        let ephemeralStore = ephemeralOutput.configuration.websiteDataStore
        let ephemeralController = try XCTUnwrap(ephemeralOutput.configuration.webExtensionController)
        let ephemeralConfig = ephemeralController.configuration

        XCTAssertFalse(ephemeralConfig.isPersistent)
        XCTAssertNil(ephemeralConfig.identifier)
        XCTAssertFalse(ephemeralStore.isPersistent)
        XCTAssertTrue(ephemeralConfig.defaultWebsiteDataStore === ephemeralStore)
        XCTAssertTrue(ephemeralConfig.webViewConfiguration.websiteDataStore === ephemeralStore)
        XCTAssertNil(ephemeralConfig.webViewConfiguration.webExtensionController)
        XCTAssertEqual(ephemeralConfig.defaultWebsiteDataStore.proxyConfigurations.count, 1)
        XCTAssertEqual(ephemeralConfig.webViewConfiguration.websiteDataStore.proxyConfigurations.count, 1)
        XCTAssertFalse(ephemeralStore === WKWebsiteDataStore.default())

        // 3. 代理缺失时必须 Fail-Closed 抛错，避免扩展回退直连
        XCTAssertThrowsError(try factory.make(profile: ephemeralProfile, proxy: nil, processLanguages: [])) { error in
            XCTAssertEqual(error as? WebViewConfigurationError, .proxyNotFound(proxy.id))
        }
    }

    func testStableIdentifierPrivateAccessAndDefaultPermissionGrants() async throws {
        guard #available(macOS 15.4, *) else { return }

        let root = try makeTempDirectory("webextension-permissions")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source", isDirectory: true)
        try writeExtensionSource(
            at: source,
            manifest: """
            {
              "manifest_version": 3,
              "name": "Permission Test",
              "version": "1.2.3",
              "permissions": ["storage", "tabs"],
              "host_permissions": ["https://api.example.com/*"],
              "optional_host_permissions": ["https://optional.example.net/*"],
              "action": { "default_title": "Test Action" },
              "options_page": "options.html",
              "content_scripts": [
                {
                  "matches": ["https://example.com/*"],
                  "js": ["content.js"]
                }
              ]
            }
            """,
            files: [
                "content.js": "void 0;",
                "options.html": "<!doctype html><html><body>Options</body></html>"
            ]
        )

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let record = try workspace.importExtension(from: source)

        let factory = WebViewConfigurationFactory(
            credentials: InMemoryCredentialStore(),
            safariApplicationName: "Version/27.0 Safari/605.1.15",
            extensionWorkspace: workspace
        )

        // 临时环境验证：hasAccessToPrivateData == true + 稳定标识 + 权限与匹配规则授予
        let ephemeralProfile = Profile(name: "ephemeral-perm", mode: .ephemeral)
        try workspace.enableExtension(record.id, for: ephemeralProfile.id)
        let ephemeralOutput = try factory.make(profile: ephemeralProfile, proxy: nil, processLanguages: [])
        let runtime = try XCTUnwrap(ephemeralOutput.extensionRuntime as? WebExtensionRuntime)
        await runtime.waitUntilSettled()

        XCTAssertEqual(runtime.states[record.id], .loaded)
        XCTAssertEqual(runtime.loadedRecordIDs(), [record.id])
        XCTAssertEqual(runtime.orderedLoadedContexts.map(\.id), [record.id])

        let context = try XCTUnwrap(runtime.context(for: record.id))
        XCTAssertEqual(runtime.recordID(for: context), record.id)
        XCTAssertEqual(context.uniqueIdentifier, record.id.uuidString)
        XCTAssertTrue(context.hasAccessToPrivateData)

        let ext = context.webExtension
        XCTAssertFalse(ext.requestedPermissions.isEmpty)
        for permission in ext.requestedPermissions {
            XCTAssertEqual(context.permissionStatus(for: permission), .grantedExplicitly)
        }
        XCTAssertFalse(ext.requestedPermissionMatchPatterns.isEmpty)
        for pattern in ext.requestedPermissionMatchPatterns {
            XCTAssertEqual(context.permissionStatus(for: pattern), .grantedExplicitly)
        }
        XCTAssertTrue(context.hasAccess(to: try XCTUnwrap(URL(string: "https://api.example.com/v1"))))
        XCTAssertTrue(context.hasAccess(to: try XCTUnwrap(URL(string: "https://example.com/page"))))

        // 纯可选 host 权限不应被自动显式授予
        for optionalPattern in ext.optionalPermissionMatchPatterns {
            XCTAssertNotEqual(context.permissionStatus(for: optionalPattern), .grantedExplicitly)
        }

        // 快照字段校验
        let snapshot = try XCTUnwrap(runtime.snapshots().first)
        XCTAssertEqual(snapshot.id, record.id)
        XCTAssertEqual(snapshot.name, "Permission Test")
        XCTAssertEqual(snapshot.displayName, "Permission Test")
        XCTAssertEqual(snapshot.version, "1.2.3")
        XCTAssertEqual(snapshot.manifestVersion, 3)
        XCTAssertEqual(snapshot.state, .loaded)
        XCTAssertTrue(snapshot.hasOptionsPage)
        XCTAssertTrue(snapshot.hasAction)

        // 持久环境验证：hasAccessToPrivateData 默认为 false
        let persistentProfile = Profile(name: "persistent-perm", mode: .persistent)
        try workspace.enableExtension(record.id, for: persistentProfile.id)
        let persistentOutput = try factory.make(profile: persistentProfile, proxy: nil, processLanguages: [])
        let persistentRuntime = try XCTUnwrap(persistentOutput.extensionRuntime as? WebExtensionRuntime)
        await persistentRuntime.waitUntilSettled()
        let persistentContext = try XCTUnwrap(persistentRuntime.context(for: record.id))
        XCTAssertEqual(persistentContext.uniqueIdentifier, record.id.uuidString)
        XCTAssertFalse(persistentContext.hasAccessToPrivateData)
    }

    func testUnloadSetInspectableStateChangeAndConcurrencyGuards() async throws {
        guard #available(macOS 15.4, *) else { return }

        let root = try makeTempDirectory("webextension-lifecycle")
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceA = root.appendingPathComponent("extA", isDirectory: true)
        let sourceB = root.appendingPathComponent("extB", isDirectory: true)
        try writeExtensionSource(
            at: sourceA,
            manifest: #"{"manifest_version":3,"name":"Ext A","version":"1.0"}"#
        )
        try writeExtensionSource(
            at: sourceB,
            manifest: #"{"manifest_version":3,"name":"Ext B","version":"2.0"}"#
        )

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let recordA = try workspace.importExtension(from: sourceA)
        let recordB = try workspace.importExtension(from: sourceB)
        let profile = Profile(name: "lifecycle", mode: .ephemeral)
        try workspace.enableExtension(recordA.id, for: profile.id)

        let factory = WebViewConfigurationFactory(
            credentials: InMemoryCredentialStore(),
            safariApplicationName: nil,
            extensionWorkspace: workspace
        )
        let output = try factory.make(profile: profile, proxy: nil, processLanguages: [])
        let runtime = try XCTUnwrap(output.extensionRuntime as? WebExtensionRuntime)
        var stateChangeCount = 0
        runtime.onStateChange = { stateChangeCount += 1 }

        await runtime.waitUntilSettled()
        XCTAssertEqual(runtime.states[recordA.id], .loaded)
        XCTAssertGreaterThan(stateChangeCount, 0)

        // setInspectable 应更新已加载上下文，且对后续新加载扩展自动生效
        let contextA = try XCTUnwrap(runtime.context(for: recordA.id))
        XCTAssertFalse(contextA.isInspectable)
        runtime.setInspectable(true)
        XCTAssertTrue(contextA.isInspectable)

        await runtime.load(recordB)
        let contextB = try XCTUnwrap(runtime.context(for: recordB.id))
        XCTAssertTrue(contextB.isInspectable)
        XCTAssertEqual(runtime.loadedRecordIDs(), [recordA.id, recordB.id])

        runtime.setInspectable(false)
        XCTAssertFalse(contextA.isInspectable)
        XCTAssertFalse(contextB.isInspectable)

        // 连续并发 load 同一条记录不应残留重复上下文
        async let firstReload: Void = runtime.load(recordA)
        async let secondReload: Void = runtime.load(recordA)
        _ = await (firstReload, secondReload)
        XCTAssertEqual(runtime.states[recordA.id], .loaded)
        XCTAssertEqual(runtime.controller.extensionContexts.count, 2)

        // 先发起异步 load 再立即 unload，旧的 load 完成后不得复活脏状态
        runtime.unload(recordB.id)
        XCTAssertNil(runtime.context(for: recordB.id))
        XCTAssertNil(runtime.states[recordB.id])
        XCTAssertEqual(runtime.loadedRecordIDs(), [recordA.id])
        XCTAssertEqual(runtime.controller.extensionContexts.count, 1)

        // 在 load 进入 .pending 并挂起等待 WKWebExtension 解析期间触发 unload，旧的 load 完成后不得复活脏状态
        var scheduledMidLoadUnload = false
        var midLoadUnloadTask: Task<Void, Never>?
        runtime.onStateChange = { [weak runtime] in
            guard let runtime, !scheduledMidLoadUnload, runtime.states[recordB.id] == .pending else { return }
            scheduledMidLoadUnload = true
            midLoadUnloadTask = Task { @MainActor in
                runtime.unload(recordB.id)
            }
        }
        await runtime.load(recordB)
        await midLoadUnloadTask?.value
        runtime.onStateChange = nil
        XCTAssertTrue(scheduledMidLoadUnload)
        XCTAssertNil(runtime.context(for: recordB.id))
        XCTAssertNil(runtime.states[recordB.id])
        XCTAssertEqual(runtime.controller.extensionContexts.count, 1)

        // 卸载全部扩展
        runtime.unload(recordA.id)
        XCTAssertTrue(runtime.loadedRecordIDs().isEmpty)
        XCTAssertTrue(runtime.orderedLoadedContexts.isEmpty)
        XCTAssertTrue(runtime.controller.extensionContexts.isEmpty)

        // 验证 delegate 绑定接口
        final class DummyDelegate: NSObject, WKWebExtensionControllerDelegate {}
        let delegate = DummyDelegate()
        runtime.setDelegate(delegate)
        XCTAssertTrue(runtime.controller.delegate === delegate)
        runtime.setDelegate(nil)
        XCTAssertNil(runtime.controller.delegate)
    }

    func testErrorDescriptionRedactsSensitiveLocalPaths() {
        guard #available(macOS 15.4, *) else { return }

        let posixError = NSError(
            domain: "TestDomain",
            code: 42,
            userInfo: [
                NSLocalizedDescriptionKey: "Failed to read /Users/alice/Library/Application Support/Safarier/extensions/manifest.json"
            ]
        )
        let posixSummary = WebExtensionRuntime.describe(posixError)
        XCTAssertTrue(posixSummary.contains("Failed to read"))
        XCTAssertTrue(posixSummary.contains("<path>"))
        XCTAssertFalse(posixSummary.contains("/Users/alice"))
        XCTAssertTrue(posixSummary.contains("TestDomain:42"))

        let fileURLError = NSError(
            domain: "TestDomain",
            code: 43,
            userInfo: [
                NSLocalizedDescriptionKey: "Invalid archive at file:///private/var/folders/xx/ext.zip"
            ]
        )
        let fileURLSummary = WebExtensionRuntime.describe(fileURLError)
        XCTAssertTrue(fileURLSummary.contains("Invalid archive at"))
        XCTAssertTrue(fileURLSummary.contains("<path>"))
        XCTAssertFalse(fileURLSummary.contains("file:///private"))
    }

    func testContentScriptInjectsAndMutatesRealWKWebViewDOM() async throws {
        guard #available(macOS 15.4, *) else { return }

        let root = try makeTempDirectory("webextension-dom-inject")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source", isDirectory: true)
        try writeExtensionSource(
            at: source,
            manifest: """
            {
              "manifest_version": 3,
              "name": "DOM Injector",
              "version": "1.0",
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
                "content.js": """
                document.documentElement.setAttribute('data-safarier-ext', 'injected-ok');
                const badge = document.createElement('div');
                badge.id = 'safarier-ext-marker';
                badge.textContent = 'extension-active';
                (document.body || document.documentElement).appendChild(badge);
                document.title = 'EXT_DOM_READY';
                """
            ]
        )

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let profile = Profile(name: "dom-test", mode: .ephemeral)
        let record = try workspace.importExtension(from: source)
        try workspace.enableExtension(record.id, for: profile.id)

        let factory = WebViewConfigurationFactory(
            credentials: InMemoryCredentialStore(),
            safariApplicationName: "Version/27.0 Safari/605.1.15",
            extensionWorkspace: workspace
        )
        let output = try factory.make(profile: profile, proxy: nil, processLanguages: [])
        let runtime = try XCTUnwrap(output.extensionRuntime as? WebExtensionRuntime)
        await runtime.waitUntilSettled()
        XCTAssertEqual(runtime.states[record.id], .loaded)

        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: output.configuration)
        let navDelegate = NavigationWaiter()
        webView.navigationDelegate = navDelegate

        webView.loadHTMLString(
            "<!doctype html><html><head><title>Initial</title></head><body><p>Origin</p></body></html>",
            baseURL: URL(string: "https://example.com/")!
        )
        try await navDelegate.waitForFinish(timeoutSeconds: 10)

        // 轮询等待 content_script 执行完成（document_end 可能紧随 didFinish 后一帧落地）
        var markerValue: String?
        var markerText: String?
        var pageTitle: String?
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            markerValue = try await webView.evaluateJavaScript("document.documentElement.getAttribute('data-safarier-ext')") as? String
            markerText = try await webView.evaluateJavaScript("document.getElementById('safarier-ext-marker')?.textContent ?? ''") as? String
            pageTitle = try await webView.evaluateJavaScript("document.title") as? String
            if markerValue == "injected-ok", markerText == "extension-active", pageTitle == "EXT_DOM_READY" {
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        XCTAssertEqual(markerValue, "injected-ok", "content_script 未注入或未修改根节点属性")
        XCTAssertEqual(markerText, "extension-active", "content_script 未写入预期 DOM 节点")
        XCTAssertEqual(pageTitle, "EXT_DOM_READY", "content_script 未更新页面标题")
    }

    func testStartCleansUpStalePendingRecordsWhenDisabledBeforeStart() async throws {
        guard #available(macOS 15.4, *) else { return }

        let root = try makeTempDirectory("webextension-stale-pending")
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceA = root.appendingPathComponent("extA", isDirectory: true)
        let sourceB = root.appendingPathComponent("extB", isDirectory: true)
        try writeExtensionSource(at: sourceA, manifest: #"{"manifest_version":3,"name":"Keep Ext","version":"1.0"}"#)
        try writeExtensionSource(at: sourceB, manifest: #"{"manifest_version":3,"name":"Disabled Ext","version":"1.0"}"#)

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let recordA = try workspace.importExtension(from: sourceA)
        let recordB = try workspace.importExtension(from: sourceB)
        let profile = Profile(name: "stale-pending", mode: .ephemeral)
        try workspace.enableExtension(recordA.id, for: profile.id)
        try workspace.enableExtension(recordB.id, for: profile.id)

        let controller = WKWebExtensionController(configuration: .nonPersistent())
        let runtime = WebExtensionRuntime(
            controller: controller,
            workspace: workspace,
            profileID: profile.id,
            profileMode: profile.mode,
            records: [recordA, recordB]
        )
        XCTAssertEqual(runtime.states[recordA.id], .pending)
        XCTAssertEqual(runtime.states[recordB.id], .pending)

        // 在 start() 执行前禁用 recordB，模拟初始列表漂移场景。
        try workspace.disableExtension(recordB.id, for: profile.id)
        runtime.start()
        await runtime.waitUntilSettled()

        XCTAssertEqual(runtime.states[recordA.id], .loaded)
        XCTAssertNil(runtime.states[recordB.id], "启动前已禁用的扩展不应永久滞留在 .pending")
        XCTAssertNil(runtime.snapshot(for: recordB.id))
        XCTAssertEqual(runtime.snapshots().map(\.id), [recordA.id])
    }

    func testUnloadFailurePreservesRecordForErrorDisplay() async throws {
        guard #available(macOS 15.4, *) else { return }

        let root = try makeTempDirectory("webextension-unload-fail")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("ext", isDirectory: true)
        try writeExtensionSource(at: source, manifest: #"{"manifest_version":3,"name":"Unload Fail Ext","version":"1.0"}"#)

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let record = try workspace.importExtension(from: source)
        let profile = Profile(name: "unload-fail", mode: .ephemeral)
        try workspace.enableExtension(record.id, for: profile.id)

        let controller = WKWebExtensionController(configuration: .nonPersistent())
        let runtime = WebExtensionRuntime(
            controller: controller,
            workspace: workspace,
            profileID: profile.id,
            profileMode: profile.mode,
            records: []
        )
        await runtime.load(record)
        let context = try XCTUnwrap(runtime.context(for: record.id))

        // 先直接从底层控制器卸掉上下文，令随后的 runtime.unload(record.id) 触发真实的 controller.unload 抛错。
        try controller.unload(context)
        runtime.unload(record.id)

        guard case .failed(let reason)? = runtime.states[record.id] else {
            return XCTFail("卸载失败应将状态置为 .failed，实际：\(String(describing: runtime.states[record.id]))")
        }
        XCTAssertFalse(reason.isEmpty)
        let snapshot = try XCTUnwrap(runtime.snapshot(for: record.id), "卸载失败时必须保留记录可见以供 UI 展示错误")
        XCTAssertEqual(snapshot.state, .failed(reason))
        XCTAssertEqual(runtime.snapshots().map(\.id), [record.id])

        // 再次卸载清理该错误条目后应彻底移除。
        runtime.unload(record.id)
        XCTAssertNil(runtime.states[record.id])
        XCTAssertNil(runtime.snapshot(for: record.id))
    }

    func testWaitUntilSettledWaitsForStandaloneLoadTasks() async throws {
        guard #available(macOS 15.4, *) else { return }

        let root = try makeTempDirectory("webextension-wait-single-load")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("ext", isDirectory: true)
        try writeExtensionSource(at: source, manifest: #"{"manifest_version":3,"name":"Single Load Ext","version":"1.0"}"#)

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let record = try workspace.importExtension(from: source)
        let profile = Profile(name: "single-load", mode: .ephemeral)
        let controller = WKWebExtensionController(configuration: .nonPersistent())
        let runtime = WebExtensionRuntime(
            controller: controller,
            workspace: workspace,
            profileID: profile.id,
            profileMode: profile.mode,
            records: []
        )

        var enteredPending = false
        var settledTask: Task<Void, Never>?
        runtime.onStateChange = { [weak runtime] in
            guard let runtime, !enteredPending, runtime.states[record.id] == .pending else { return }
            enteredPending = true
            settledTask = Task { @MainActor in
                await runtime.waitUntilSettled()
                XCTAssertEqual(runtime.states[record.id], .loaded, "waitUntilSettled 返回时进行中的单扩展 load 必须已完成")
            }
        }
        await runtime.load(record)
        await settledTask?.value
        runtime.onStateChange = nil
        XCTAssertTrue(enteredPending)
        XCTAssertEqual(runtime.states[record.id], .loaded)
    }
}

@MainActor
private final class NavigationWaiter: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Void, Error>?
    private var finished = false
    private var failedError: Error?

    func waitForFinish(timeoutSeconds: TimeInterval) async throws {
        if let failedError { throw failedError }
        if finished { return }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            self.continuation = cont
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                guard let self, let pending = self.continuation else { return }
                self.continuation = nil
                pending.resume(throwing: NSError(
                    domain: "NavigationWaiter",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "页面加载超时"]
                ))
            }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finished = true
        if let pending = continuation {
            continuation = nil
            pending.resume(returning: ())
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failedError = error
        if let pending = continuation {
            continuation = nil
            pending.resume(throwing: error)
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failedError = error
        if let pending = continuation {
            continuation = nil
            pending.resume(throwing: error)
        }
    }
}
