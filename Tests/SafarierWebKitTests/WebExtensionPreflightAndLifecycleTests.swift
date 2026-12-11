import XCTest
import WebKit
import SafarierCore
@testable import SafarierWebKit

@MainActor
final class WebExtensionPreflightAndLifecycleTests: XCTestCase {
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

    // MARK: - 第 4 层预检（真实 WKWebExtension + 错误分级 + 敏感路径脱敏）

    func testPreflightPassesValidExtensionAndBlocksCorruptOrMissingResourcesWithRedactedPaths() async throws {
        guard #available(macOS 15.4, *) else {
            throw XCTSkip("第 4 层 Safari 扩展引擎预检需要 macOS 15.4 及以上版本")
        }

        let root = try makeTempDirectory("preflight-real")
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. 合规扩展目录：validate 返回 nil，validateDetailed 无阻断错误与告警
        let validDir = root.appendingPathComponent("valid-ext", isDirectory: true)
        try writeExtensionSource(
            at: validDir,
            manifest: #"""
            {
              "manifest_version": 3,
              "name": "Valid Preflight Extension",
              "description": "A valid manifest for preflight testing.",
              "version": "1.0.0",
              "permissions": ["storage"],
              "content_scripts": [
                {
                  "matches": ["https://example.com/*"],
                  "js": ["content.js"]
                }
              ]
            }
            """#,
            files: ["content.js": "void 0;"]
        )
        let validError = await WebExtensionPreflightValidator.validate(resourceRoot: validDir)
        XCTAssertNil(validError, "合规扩展包应通过第 4 层引擎预检，实际：\(String(describing: validError))")
        let validReport = await WebExtensionPreflightValidator.validateDetailed(resourceRoot: validDir)
        XCTAssertFalse(validReport.isBlocked)
        XCTAssertNil(validReport.blockingError)
        XCTAssertTrue(validReport.warnings.isEmpty, "标准合规清单不应产生引擎告警，实际：\(validReport.warnings)")

        // 2. 畸形清单（非法 JSON）：必须被阻断且错误信息不得泄露本机临时目录路径
        let brokenJSONDir = root.appendingPathComponent("broken-json-ext", isDirectory: true)
        try writeExtensionSource(at: brokenJSONDir, manifest: "{ invalid json")
        let brokenReport = await WebExtensionPreflightValidator.validateDetailed(resourceRoot: brokenJSONDir)
        XCTAssertTrue(brokenReport.isBlocked)
        let brokenReason = try XCTUnwrap(brokenReport.blockingError)
        XCTAssertFalse(brokenReason.contains(root.path), "错误信息不得暴露临时目录路径：\(brokenReason)")
        XCTAssertFalse(brokenReason.contains("/var/folders"), "错误信息不得包含 /var/folders：\(brokenReason)")
        XCTAssertFalse(brokenReason.contains("/Users/"), "错误信息不得包含 /Users/：\(brokenReason)")
        let compatBrokenReason = await WebExtensionPreflightValidator.validate(resourceRoot: brokenJSONDir)
        XCTAssertEqual(compatBrokenReason, brokenReason)

        // 3. 缺失后台脚本资源：应由 WKWebExtension 或 ext.errors 捕获并脱敏阻断
        let missingScriptDir = root.appendingPathComponent("missing-script-ext", isDirectory: true)
        try writeExtensionSource(
            at: missingScriptDir,
            manifest: #"""
            {
              "manifest_version": 3,
              "name": "Missing Script Ext",
              "version": "1.0.0",
              "background": { "service_worker": "missing-bg.js" }
            }
            """#
        )
        let missingReport = await WebExtensionPreflightValidator.validateDetailed(resourceRoot: missingScriptDir)
        XCTAssertTrue(
            missingReport.isBlocked || !missingReport.warnings.isEmpty,
            "缺失后台脚本资源时第 4 层预检必须上报阻断或告警"
        )
        for text in ([missingReport.blockingError].compactMap { $0 } + missingReport.warnings) {
            XCTAssertFalse(text.contains(root.path), "预检诊断文本不得泄露本机路径：\(text)")
            XCTAssertFalse(text.contains("/var/folders"), "预检诊断文本不得泄露 /var/folders：\(text)")
        }
    }

    func testPreflightClassifyExtensionErrorsSeparatesFatalAndWarningsAndRedactsLocalPaths() throws {
        guard #available(macOS 15.4, *) else {
            throw XCTSkip("WKWebExtension 错误码分级需要 macOS 15.4 及以上版本")
        }

        let fatalError = NSError(
            domain: WKWebExtension.errorDomain,
            code: WKWebExtension.Error.resourceNotFound.rawValue,
            userInfo: [
                NSLocalizedDescriptionKey: "Resource missing at file:///var/folders/ab/secret-dir/manifest.json"
            ]
        )
        let entryWarning = NSError(
            domain: WKWebExtension.errorDomain,
            code: WKWebExtension.Error.invalidManifestEntry.rawValue,
            userInfo: [
                NSLocalizedDescriptionKey: "Ignored unsupported key in /Users/tester/Library/Caches/ext/manifest.json"
            ]
        )

        let reportWithFatal = WebExtensionPreflightValidator.classifyExtensionErrors([entryWarning, fatalError])
        XCTAssertTrue(reportWithFatal.isBlocked)
        let blocking = try XCTUnwrap(reportWithFatal.blockingError)
        XCTAssertFalse(blocking.contains("/var/folders"))
        XCTAssertTrue(blocking.contains("<path>"))
        XCTAssertEqual(reportWithFatal.warnings.count, 1)
        XCTAssertFalse(reportWithFatal.warnings[0].contains("/Users/tester"))
        XCTAssertTrue(reportWithFatal.warnings[0].contains("<path>"))

        let warningOnlyReport = WebExtensionPreflightValidator.classifyExtensionErrors([entryWarning, entryWarning])
        XCTAssertFalse(warningOnlyReport.isBlocked)
        XCTAssertNil(warningOnlyReport.blockingError)
        XCTAssertEqual(warningOnlyReport.warnings.count, 1, "重复的非致命告警必须去重")
    }

    // MARK: - WebExtensionRuntime 生命周期（热重载防泄漏 + shutdown 防续体泄漏）

    func testRuntimeReloadDoesNotLeakOrSwallowUnloadFailureWhenContextRemainsAttached() async throws {
        guard #available(macOS 15.4, *) else {
            throw XCTSkip("WebExtensionRuntime 需要 macOS 15.4 及以上版本")
        }

        let root = try makeTempDirectory("runtime-reload-unload-error")
        defer { try? FileManager.default.removeItem(at: root) }
        let extDir = root.appendingPathComponent("ext", isDirectory: true)
        try writeExtensionSource(
            at: extDir,
            manifest: #"{"manifest_version":3,"name":"Reload Guard","version":"1.0.0","permissions":["storage"]}"#
        )

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("ws", isDirectory: true))
        let profile = Profile(name: "reload-guard", mode: .ephemeral)
        let record = try workspace.importExtension(from: extDir)
        try workspace.enableExtension(record.id, for: profile.id)

        let config = WKWebViewConfiguration()
        let mount = WebExtensionSupport.attach(profile: profile, workspace: workspace, to: config)
        let runtime = try XCTUnwrap(mount.runtime as? WebExtensionRuntime)
        defer { runtime.shutdown() }

        await runtime.waitUntilSettled()
        XCTAssertEqual(runtime.states[record.id], .loaded)
        let originalContext = try XCTUnwrap(runtime.context(for: record.id))

        // 注入失败卸载钩子：模拟控制器拒绝卸载且旧上下文仍驻留在 controller.extensionContexts 中
        runtime.unloadContextHook = { _ in
            throw NSError(domain: "TestUnload", code: 500, userInfo: [NSLocalizedDescriptionKey: "simulated unload failure"])
        }
        await runtime.reload(record)

        // 必须保回旧上下文（不产生僵尸上下文泄漏）并明确上报 .failed 状态
        XCTAssertTrue(runtime.context(for: record.id) === originalContext, "卸载失败且上下文仍在控制器中时必须保回上下文引用")
        if case .failed(let reason)? = runtime.states[record.id] {
            XCTAssertTrue(reason.contains("simulated unload failure"))
        } else {
            XCTFail("重载时卸载旧上下文失败必须上报 .failed，实际：\(String(describing: runtime.states[record.id]))")
        }

        // 恢复正常卸载钩子后可正常关停
        runtime.unloadContextHook = nil
    }

    func testRuntimeShutdownCancelsInFlightLoadsUnloadsContextsAndResumesSettledWaiters() async throws {
        guard #available(macOS 15.4, *) else {
            throw XCTSkip("WebExtensionRuntime 需要 macOS 15.4 及以上版本")
        }

        let root = try makeTempDirectory("runtime-shutdown")
        defer { try? FileManager.default.removeItem(at: root) }
        let extDir = root.appendingPathComponent("ext", isDirectory: true)
        try writeExtensionSource(
            at: extDir,
            manifest: #"{"manifest_version":3,"name":"Shutdown Guard","version":"1.0.0","permissions":["storage"]}"#
        )

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("ws", isDirectory: true))
        let profile = Profile(name: "shutdown-guard", mode: .ephemeral)
        let record = try workspace.importExtension(from: extDir)
        try workspace.enableExtension(record.id, for: profile.id)

        let config = WKWebViewConfiguration()
        let mount = WebExtensionSupport.attach(profile: profile, workspace: workspace, to: config)
        let runtime = try XCTUnwrap(mount.runtime as? WebExtensionRuntime)

        // 在初始加载尚未完成前并发挂起 waitUntilSettled，并立即触发 shutdown()
        let waiterTask = Task { @MainActor in
            await runtime.waitUntilSettled()
            return true
        }
        runtime.shutdown()

        let settled = await waiterTask.value
        XCTAssertTrue(settled, "shutdown() 必须立即恢复所有挂起的 waitUntilSettled() 续体")
        XCTAssertTrue(runtime.loadedRecordIDs().isEmpty)
        XCTAssertTrue(runtime.states.isEmpty)
        XCTAssertNil(runtime.onStateChange)
        XCTAssertNil(runtime.controller.delegate)

        // shutdown 后再调用 load 不得重新挂载上下文
        await runtime.load(record)
        XCTAssertTrue(runtime.loadedRecordIDs().isEmpty)
        XCTAssertTrue(runtime.states.isEmpty)
        XCTAssertTrue(runtime.controller.extensionContexts.isEmpty)
    }

    // MARK: - Core 清单安全上限、Firefox 侧边栏、MV3 userScripts 与结构化 DNR 扫描

    func testManifestSecurityLimitsFirefoxSidebarUserScriptsAndStructuredDNRScan() throws {
        let root = try makeTempDirectory("manifest-hardening")
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. manifest.json 超过 4 MB 必须被拒绝
        let hugeDir = root.appendingPathComponent("huge-manifest", isDirectory: true)
        try FileManager.default.createDirectory(at: hugeDir, withIntermediateDirectories: true)
        let padding = String(repeating: "a", count: WebExtensionManifest.maxManifestFileBytes + 128)
        let hugeManifest = #"{"manifest_version":3,"name":"Huge","version":"1.0","description":"\#(padding)"}"#
        try Data(hugeManifest.utf8).write(to: hugeDir.appendingPathComponent("manifest.json"))
        XCTAssertThrowsError(try WebExtensionManifest.load(from: hugeDir))

        // 2. 纯 Firefox sidebar_action 无其他核心入口 -> .unsupported
        let firefoxSidebarDir = root.appendingPathComponent("fx-sidebar", isDirectory: true)
        try writeExtensionSource(
            at: firefoxSidebarDir,
            manifest: #"""
            {
              "manifest_version": 2,
              "name": "Firefox Sidebar Only",
              "version": "1.0.0",
              "sidebar_action": { "default_panel": "sidebar.html" }
            }
            """#
        )
        let fxManifest = try WebExtensionManifest.load(from: firefoxSidebarDir)
        XCTAssertEqual(fxManifest.compatibility.level, .unsupported)
        XCTAssertTrue(fxManifest.compatibility.unsupportedFeatures.contains("sidebarAction"))

        // 3. MV3 userScripts 权限被单一权威清单识别为受限项
        XCTAssertTrue(WebExtensionUnsupportedAPI.runtimeAPINames.contains("sidebarAction"))
        XCTAssertTrue(WebExtensionUnsupportedAPI.runtimeAPINames.contains("userScripts"))
        let userScriptsExtDir = root.appendingPathComponent("mv3-userscripts", isDirectory: true)
        try writeExtensionSource(
            at: userScriptsExtDir,
            manifest: #"""
            {
              "manifest_version": 3,
              "name": "MV3 Script Runner",
              "version": "1.0.0",
              "permissions": ["userScripts", "storage"],
              "action": { "default_title": "Run" }
            }
            """#
        )
        let userScriptsManifest = try WebExtensionManifest.load(from: userScriptsExtDir)
        XCTAssertEqual(userScriptsManifest.compatibility.level, .partial)
        XCTAssertTrue(userScriptsManifest.compatibility.unsupportedFeatures.contains("userScripts"))

        // 4. 大于 256 KB 的静态 DNR JSON 规则集仍能被结构化扫描检出 Sec-CH-UA* 请求头
        let bigDNRDir = root.appendingPathComponent("big-dnr", isDirectory: true)
        let fillerRules = (1...3000).map { idx in
            #"{"id":\#(idx),"priority":1,"action":{"type":"block"},"condition":{"urlFilter":"||tracker\#(idx).example.com^"}}"#
        }.joined(separator: ",")
        let secRule = #"{"id":9999,"priority":1,"action":{"type":"modifyHeaders","requestHeaders":[{"header":"Sec-CH-UA-Platform","operation":"remove"}]},"condition":{"urlFilter":"||example.com^"}}"#
        let bigRulesJSON = "[\(fillerRules),\(secRule)]"
        XCTAssertGreaterThan(bigRulesJSON.utf8.count, 256 * 1024, "测试规则 JSON 需超过旧 256 KB 阈值")
        try writeExtensionSource(
            at: bigDNRDir,
            manifest: #"""
            {
              "manifest_version": 3,
              "name": "Large DNR Rules",
              "version": "1.0.0",
              "permissions": ["declarativeNetRequest"],
              "declarative_net_request": {
                "rule_resources": [{ "id": "r1", "enabled": true, "path": "rules.json" }]
              }
            }
            """#,
            files: ["rules.json": bigRulesJSON]
        )
        let dnrManifest = try WebExtensionManifest.load(from: bigDNRDir)
        XCTAssertTrue(dnrManifest.compatibility.unsupportedFeatures.contains("declarativeNetRequest.secChUaHeaders"))

        // 5. 严格 Userscripts 宿主身份判定：第三方含 userscript 字样或跨浏览器 logicalID 不得冒充内置宿主
        XCTAssertTrue(UserscriptsNativeHost.isBuiltInUserscriptsHostExtension(logicalID: "com.userscripts.macos.Userscripts-Extension", name: "Any"))
        XCTAssertTrue(UserscriptsNativeHost.isBuiltInUserscriptsHostExtension(logicalID: nil, name: "Userscripts"))
        XCTAssertFalse(UserscriptsNativeHost.isBuiltInUserscriptsHostExtension(logicalID: "chromium:abcdef", name: "Userscripts"))
        XCTAssertFalse(UserscriptsNativeHost.isBuiltInUserscriptsHostExtension(logicalID: nil, name: "Violentmonkey Userscripts"))

        let spoofedDir = root.appendingPathComponent("spoofed-userscripts", isDirectory: true)
        try writeExtensionSource(
            at: spoofedDir,
            manifest: #"""
            {
              "manifest_version": 3,
              "name": "ThirdParty Userscripts Helper",
              "version": "1.0.0",
              "permissions": ["nativeMessaging"]
            }
            """#
        )
        let spoofedManifest = try WebExtensionManifest.load(from: spoofedDir)
        XCTAssertEqual(spoofedManifest.compatibility.level, .unsupported, "第三方名称含 userscript 的 nativeMessaging 扩展不得被误判为内置宿主")
        XCTAssertTrue(spoofedManifest.compatibility.unsupportedFeatures.contains("nativeMessaging"))
    }
}
