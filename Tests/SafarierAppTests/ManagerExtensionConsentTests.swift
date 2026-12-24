import AppKit
import WebKit
import XCTest
import SafarierCore
@testable import SafarierWebKit
@testable import Safarier

/// 增量 2A 全端（ManagerGUI + Browser）扩展权限确认兼容模型端到端单测。
@MainActor
final class ManagerExtensionConsentTests: XCTestCase {
    private var tempRoot: URL!
    private var workspace: SafarierWorkspace!
    private var sessions: [BrowserSession] = []
    private var testPreferenceSuiteName: String!
    private var testPreferences: UserDefaults!

    override func setUp() async throws {
        _ = NSApplication.shared
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("safarier-consent-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        workspace = SafarierWorkspace(root: tempRoot.appendingPathComponent("workspace", isDirectory: true))
        testPreferenceSuiteName = "sh.safarier.tests.consent.\(UUID().uuidString)"
        testPreferences = UserDefaults(suiteName: testPreferenceSuiteName)
        sessions = []
    }

    override func tearDown() async throws {
        if !sessions.isEmpty {
            for session in sessions {
                session.extensionConsentPresenter.shutdown()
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
            try? await Task.sleep(nanoseconds: 100_000_000)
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

    private func makeExtensionDir(
        folder: String,
        name: String,
        version: String,
        permissions: [String] = [],
        hostPermissions: [String] = [],
        contentScriptMatches: [String] = []
    ) throws -> URL {
        let dir = tempRoot.appendingPathComponent(folder, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var manifest: [String: Any] = [
            "manifest_version": 3,
            "name": name,
            "version": version,
        ]
        if !permissions.isEmpty { manifest["permissions"] = permissions }
        if !hostPermissions.isEmpty { manifest["host_permissions"] = hostPermissions }
        if !contentScriptMatches.isEmpty {
            manifest["content_scripts"] = [["matches": contentScriptMatches, "js": ["content.js"]]]
            try Data("void 0;".utf8).write(to: dir.appendingPathComponent("content.js"))
        }
        let data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted])
        try data.write(to: dir.appendingPathComponent("manifest.json"))
        return dir
    }

    private func makeSession(profile: Profile) throws -> BrowserSession {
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
            workspace: workspace,
            preferences: testPreferences
        )
        sessions.append(created)
        return created
    }

    // MARK: - ManagerGUI 2A 测试

    func testManagerLegacyEnabledExtensionsAndUserscriptsInheritWithoutPrompt() throws {
        let profile = Profile(name: "存量工作环境", mode: .persistent)
        try workspace.profiles.insert(profile)

        let userscriptsDir = try makeExtensionDir(
            folder: "legacy-userscripts",
            name: "Userscripts",
            version: "4.8.6",
            permissions: ["nativeMessaging", "storage"],
            hostPermissions: ["<all_urls>"]
        )
        let legacyRecord = try workspace.importOrUpgradeExtension(from: userscriptsDir, logicalID: "com.userscripts.macos").record
        // 模拟存量已全局启用且无任何 consent 记录
        try workspace.setGlobalExtension(legacyRecord.id, enabled: true)

        let model = ManagerModel(workspace: workspace)
        var promptCount = 0
        model.extensionConsentConfirmer = { _ in
            promptCount += 1
            return false
        }

        let loaded = try XCTUnwrap(model.extensions.first { $0.id == legacyRecord.id })
        XCTAssertTrue(UserscriptsNativeHost.isUserscriptsExtensionName(loaded.name))
        XCTAssertEqual(model.extensionConsentEvaluation(for: loaded, scope: .global)?.status, .legacyInherited)
        XCTAssertEqual(model.extensionConsentEvaluation(for: loaded, profile: profile)?.status, .legacyInherited)
        XCTAssertNil(model.pendingPermissionExpansion(for: loaded))

        // 重新启用/恢复存量继承扩展不得弹窗打断
        model.setExtensionGlobal(loaded, enabled: true)
        XCTAssertEqual(promptCount, 0)
        XCTAssertTrue(model.isExtensionEnabled(loaded, for: profile.id))
    }

    func testManagerGlobalEnableConsentCoversInheritedProfilesAndCancelLeavesDisabled() throws {
        let profileA = Profile(name: "环境 A", mode: .persistent)
        let profileB = Profile(name: "环境 B", mode: .persistent)
        let isolated = Profile(name: "忽略全局环境", mode: .persistent, ignoreGlobalExtensions: true)
        try workspace.profiles.insert(profileA)
        try workspace.profiles.insert(profileB)
        try workspace.profiles.insert(isolated)

        let extDir = try makeExtensionDir(
            folder: "global-consent-ext",
            name: "Global Consent Ext",
            version: "1.0.0",
            permissions: ["storage", "tabs"],
            hostPermissions: ["https://example.com/*"]
        )
        let installed = try workspace.importOrUpgradeExtension(from: extDir, logicalID: "com.test.global").record

        let model = ManagerModel(workspace: workspace)
        var capturedPrompts: [ExtensionConsentPromptContent] = []
        var shouldApprove = false
        model.extensionConsentConfirmer = { content in
            capturedPrompts.append(content)
            return shouldApprove
        }

        // 1. 用户取消全局启用：不得启用、不得写入 globalConsentFingerprint
        model.setExtensionGlobal(installed, enabled: true)
        XCTAssertEqual(capturedPrompts.count, 1)
        XCTAssertEqual(capturedPrompts[0].reason, .initialEnable)
        XCTAssertEqual(capturedPrompts[0].targetScope, .global)
        let afterCancel = try XCTUnwrap(model.extensions.first { $0.id == installed.id })
        XCTAssertFalse(afterCancel.isEnabledGlobally)
        XCTAssertNil(afterCancel.globalConsentFingerprint)

        // 2. 用户同意全局启用：写入 globalConsentFingerprint 并覆盖所有继承环境
        shouldApprove = true
        model.setExtensionGlobal(afterCancel, enabled: true)
        XCTAssertEqual(capturedPrompts.count, 2)
        let afterApprove = try XCTUnwrap(model.extensions.first { $0.id == installed.id })
        XCTAssertTrue(afterApprove.isEnabledGlobally)
        XCTAssertNotNil(afterApprove.globalConsentFingerprint)
        XCTAssertEqual(model.extensionConsentEvaluation(for: afterApprove, profile: profileA)?.status, .consented)
        XCTAssertEqual(model.extensionConsentEvaluation(for: afterApprove, profile: profileB)?.status, .consented)
        XCTAssertEqual(
            model.extensionConsentEvaluation(for: afterApprove, profile: isolated)?.status,
            .needsConfirmation(reason: .initialEnable)
        )

        // 3. 在环境 A 单独禁用后再恢复继承全局：全局已授权，恢复时无需重复弹窗
        model.setExtension(afterApprove, enabled: false, for: profileA.id)
        let promptsBeforeRestore = capturedPrompts.count
        model.setExtension(afterApprove, enabled: true, for: profileA.id)
        XCTAssertEqual(capturedPrompts.count, promptsBeforeRestore)
        XCTAssertTrue(model.isExtensionEnabled(afterApprove, for: profileA.id))
    }

    func testManagerProfileEnableAndCoordinatorSheetConfirmAndCancel() async throws {
        let profile = Profile(name: "单环境确认测试", mode: .persistent)
        try workspace.profiles.insert(profile)

        let extDir = try makeExtensionDir(
            folder: "profile-sheet-ext",
            name: "Profile Sheet Ext",
            version: "1.0.0",
            permissions: ["cookies"]
        )
        let installed = try workspace.importOrUpgradeExtension(from: extDir, logicalID: "com.test.sheet").record

        let model = ManagerModel(workspace: workspace)
        model.requireExplicitExtensionConsentInTests = true

        // 1. 触发单环境启用 -> 入队 SwiftUI 确认弹窗 -> 取消
        model.setExtension(installed, enabled: true, for: profile.id)
        let pending1 = try XCTUnwrap(model.extensionConsentCoordinator.pendingRequest)
        XCTAssertEqual(pending1.content.reason, .initialEnable)
        XCTAssertEqual(pending1.content.record.id, installed.id)
        model.extensionConsentCoordinator.cancelPending()
        XCTAssertNil(model.extensionConsentCoordinator.pendingRequest)
        XCTAssertFalse(model.isExtensionEnabled(installed, for: profile.id))

        // 2. 再次触发 -> 确认启用
        model.setExtension(installed, enabled: true, for: profile.id)
        XCTAssertNotNil(model.extensionConsentCoordinator.pendingRequest)
        model.extensionConsentCoordinator.confirmPending()
        XCTAssertNil(model.extensionConsentCoordinator.pendingRequest)
        XCTAssertTrue(model.isExtensionEnabled(installed, for: profile.id))
        let updated = try XCTUnwrap(model.extensions.first { $0.id == installed.id })
        XCTAssertNotNil(updated.profileConsents[profile.id.uuidString])

        // 3. 导入并启用入口也必须经过确认：取消时保持已安装未启用
        let secondDir = try makeExtensionDir(
            folder: "import-enable-ext",
            name: "Import Enable Ext",
            version: "1.0.0",
            permissions: ["tabs"]
        )
        _ = await model.importExtension(from: secondDir, logicalID: "com.test.import-enable", enableFor: profile.id)
        let importPending = try XCTUnwrap(model.extensionConsentCoordinator.pendingRequest)
        XCTAssertEqual(importPending.content.record.name, "Import Enable Ext")
        model.extensionConsentCoordinator.cancelPending()
        let secondRecord = try XCTUnwrap(model.extensions.first { $0.name == "Import Enable Ext" })
        XCTAssertFalse(model.isExtensionEnabled(secondRecord, for: profile.id))
    }

    func testManagerUpgradePermissionReductionPassesAndExpansionTriggersReconfirmation() throws {
        let profile = Profile(name: "升级确认环境", mode: .persistent)
        try workspace.profiles.insert(profile)

        let v1Dir = try makeExtensionDir(
            folder: "mgr-upgrade-v1",
            name: "Upgrade Consent Ext",
            version: "1.0.0",
            permissions: ["storage", "tabs"],
            hostPermissions: ["https://a.example.com/*"]
        )
        let v2ReducedDir = try makeExtensionDir(
            folder: "mgr-upgrade-v2",
            name: "Upgrade Consent Ext",
            version: "2.0.0",
            permissions: ["storage"],
            hostPermissions: ["https://a.example.com/*"]
        )
        let v3ExpandedDir = try makeExtensionDir(
            folder: "mgr-upgrade-v3",
            name: "Upgrade Consent Ext",
            version: "3.0.0",
            permissions: ["storage", "tabs", "cookies"],
            hostPermissions: ["https://a.example.com/*", "https://c.example.com/*"]
        )

        let v1 = try workspace.importOrUpgradeExtension(from: v1Dir, logicalID: "com.test.upgrade").record
        let model = ManagerModel(workspace: workspace)
        var capturedPrompts: [ExtensionConsentPromptContent] = []
        var approveNext = true
        model.extensionConsentConfirmer = { content in
            capturedPrompts.append(content)
            return approveNext
        }

        // 首次全局启用并确认
        model.setExtensionGlobal(v1, enabled: true)
        XCTAssertEqual(capturedPrompts.count, 1)

        // 升级到 v2（权限缩减）：无需重新确认
        _ = try workspace.importOrUpgradeExtension(from: v2ReducedDir, logicalID: "com.test.upgrade")
        model.reloadExtensions()
        let v2 = try XCTUnwrap(model.extensions.first { $0.id == v1.id })
        XCTAssertNil(model.pendingPermissionExpansion(for: v2))

        // 升级到 v3（权限扩张）：检测到待重新确认，且精准标出新增权限
        _ = try workspace.importOrUpgradeExtension(from: v3ExpandedDir, logicalID: "com.test.upgrade")
        model.reloadExtensions()
        let v3 = try XCTUnwrap(model.extensions.first { $0.id == v1.id })
        let expansion = try XCTUnwrap(model.pendingPermissionExpansion(for: v3))
        XCTAssertEqual(expansion.scope, .global)
        XCTAssertEqual(expansion.evaluation.addedSummary.permissions, ["cookies"])
        XCTAssertEqual(expansion.evaluation.addedSummary.hosts, ["https://c.example.com/*"])

        // 取消重新确认：保持待确认告警不清除
        approveNext = false
        model.reconfirmExtensionPermissions(for: v3, scope: expansion.scope, targetProfile: expansion.profile)
        XCTAssertEqual(capturedPrompts.last?.reason, .permissionsExpanded)
        XCTAssertFalse(capturedPrompts.last?.addedPermissionLines.isEmpty ?? true)
        XCTAssertNotNil(model.pendingPermissionExpansion(for: v3))

        // 同意重新确认：更新全局指纹，告警清除且覆盖所有继承环境
        approveNext = true
        model.reconfirmExtensionPermissions(for: v3, scope: expansion.scope, targetProfile: expansion.profile)
        let afterReconfirm = try XCTUnwrap(model.extensions.first { $0.id == v1.id })
        XCTAssertNil(model.pendingPermissionExpansion(for: afterReconfirm))
        XCTAssertEqual(model.extensionConsentEvaluation(for: afterReconfirm, profile: profile)?.status, .consented)
    }

    // MARK: - Browser 2A 测试

    func testBrowserEnableImportCancelAndExpansionReconfirmation() async throws {
        let profile = Profile(name: "浏览器确认环境", mode: .ephemeral)
        try workspace.profiles.insert(profile)
        let session = try makeSession(profile: profile)

        var prompts: [ExtensionConsentPromptContent] = []
        var approve = false
        session.extensionConsentHandler = { content in
            prompts.append(content)
            return approve
        }

        // 1. Browser importAndLoadExtension：取消确认则保留已安装但不启用，且提示包含临时环境 DNR 限制说明
        let v1Dir = try makeExtensionDir(
            folder: "browser-ext-v1",
            name: "Browser Consent Ext",
            version: "1.0.0",
            permissions: ["storage", "declarativeNetRequest"],
            hostPermissions: ["https://a.example.com/*"]
        )
        let cancelledOutcome = await session.importAndLoadExtension(from: v1Dir)
        XCTAssertFalse(cancelledOutcome.succeeded)
        let installedRecord = try XCTUnwrap(cancelledOutcome.record)
        XCTAssertFalse(installedRecord.isEnabled(for: profile.id))
        XCTAssertEqual(prompts.count, 1)
        XCTAssertTrue(prompts[0].formattedMessage.contains("declarativeNetRequest"))

        // 2. Browser enableAndLoadExtension：取消保持未启用，同意后写入单环境 consent 并启用
        let deniedEnable = try await session.enableAndLoadExtension(id: installedRecord.id)
        XCTAssertNil(deniedEnable)
        XCTAssertFalse(try XCTUnwrap(workspace.extensionRecords().first { $0.id == installedRecord.id }).isEnabled(for: profile.id))

        approve = true
        let approvedEnable = try await session.enableAndLoadExtension(id: installedRecord.id)
        XCTAssertNotNil(approvedEnable)
        let enabledRecord = try XCTUnwrap(workspace.extensionRecords().first { $0.id == installedRecord.id })
        XCTAssertTrue(enabledRecord.isEnabled(for: profile.id))
        XCTAssertNotNil(enabledRecord.profileConsents[profile.id.uuidString])

        // 3. 升级后权限扩张：先验证 BrowserExtensionsSheet 告警展示，再经确认恢复
        let v2ExpandedDir = try makeExtensionDir(
            folder: "browser-ext-v2",
            name: "Browser Consent Ext",
            version: "2.0.0",
            permissions: ["storage", "declarativeNetRequest", "cookies"],
            hostPermissions: ["https://a.example.com/*", "https://b.example.com/*"]
        )
        _ = try workspace.importOrUpgradeExtension(from: v2ExpandedDir)

        let host = session.openWindow(url: nil)
        let sheet = BrowserExtensionsSheetController(session: session, hostController: host)
        sheet.reload()
        let row = try XCTUnwrap(sheet.rows.first { $0.record.id == installedRecord.id })
        XCTAssertEqual(row.statusLabel.stringValue, L10n.text("扩展权限已变更，重新确认后生效"))
        XCTAssertEqual(row.warningBadgeButton.title, L10n.text("权限已变更"))

        // 在 Sheet 中先取消重新确认，再同意重新确认
        var sheetPrompts: [ExtensionConsentPromptContent] = []
        sheet.confirmConsentHandler = { content in
            sheetPrompts.append(content)
            return false
        }
        let rejectedReconfirm = await sheet.reconfirmExtensionPermissions(id: installedRecord.id)
        XCTAssertFalse(rejectedReconfirm)
        XCTAssertEqual(sheetPrompts.last?.reason, .permissionsExpanded)
        XCTAssertEqual(sheetPrompts.last?.evaluation.addedSummary.permissions, ["cookies"])

        sheet.confirmConsentHandler = { content in
            sheetPrompts.append(content)
            return true
        }
        let acceptedReconfirm = await sheet.reconfirmExtensionPermissions(id: installedRecord.id)
        XCTAssertTrue(acceptedReconfirm)
        let afterBrowserReconfirm = try XCTUnwrap(workspace.extensionRecords().first { $0.id == installedRecord.id })
        XCTAssertEqual(
            try workspace.evaluateExtensionConsent(for: afterBrowserReconfirm, profile: profile).status,
            .consented
        )
    }

    func testBrowserConsentPresenterShutdownCancelsPendingPanelWithoutDeadlock() async throws {
        let presenter = BrowserExtensionConsentPresenter()
        let record = SafarierExtensionRecord(name: "Shutdown Test Ext", version: "1.0.0", manifestVersion: 3)
        let summary = ExtensionPermissionSummary(permissions: ["storage"])
        let evaluation = ExtensionConsentEvaluation(
            recordID: record.id,
            scope: .global,
            status: .needsConfirmation(reason: .initialEnable),
            currentSummary: summary,
            addedSummary: summary
        )
        let content = ExtensionConsentPromptContent(
            record: record,
            evaluation: evaluation,
            targetScope: .global
        )

        let task = Task { @MainActor in
            await presenter.requestConsent(content, relativeTo: nil)
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(presenter.activePanelCount, 1)
        presenter.shutdown()
        let result = await task.value
        XCTAssertFalse(result)
        XCTAssertEqual(presenter.activePanelCount, 0)
    }

    func testBrowserSessionClosesPendingConsentPanelOnLastWindowCloseAndTermination() async throws {
        let profile = Profile(name: "会话收口测试环境", mode: .ephemeral)
        try workspace.profiles.insert(profile)
        let session = try makeSession(profile: profile)
        let host = session.openWindow(url: nil)

        let record = SafarierExtensionRecord(name: "Session Shutdown Ext", version: "1.0.0", manifestVersion: 3)
        let summary = ExtensionPermissionSummary(permissions: ["storage"])
        let evaluation = ExtensionConsentEvaluation(
            recordID: record.id,
            scope: .profile(profile.id, ignoreGlobal: false),
            status: .needsConfirmation(reason: .initialEnable),
            currentSummary: summary,
            addedSummary: summary
        )
        let content = ExtensionConsentPromptContent(
            record: record,
            evaluation: evaluation,
            targetScope: .profile(name: profile.name, isEphemeral: true)
        )

        // 1. 最后一个窗口关闭时自动收口挂起的权限确认面板
        let taskOnWindowClose = Task { @MainActor in
            await session.extensionConsentPresenter.requestConsent(content, relativeTo: host.window)
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(session.extensionConsentPresenter.activePanelCount, 1)
        host.window.close()
        let resultAfterWindowClose = await taskOnWindowClose.value
        XCTAssertFalse(resultAfterWindowClose)
        XCTAssertEqual(session.extensionConsentPresenter.activePanelCount, 0)

        // 2. applicationWillTerminate 时同样安全收口挂起的权限确认面板
        let taskOnTerminate = Task { @MainActor in
            await session.extensionConsentPresenter.requestConsent(content, relativeTo: nil)
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(session.extensionConsentPresenter.activePanelCount, 1)
        session.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        let resultAfterTerminate = await taskOnTerminate.value
        XCTAssertFalse(resultAfterTerminate)
        XCTAssertEqual(session.extensionConsentPresenter.activePanelCount, 0)
    }

    func testLegacyEnabledExtensionUpgradeExpansionInterceptedByManagerAndRuntime() async throws {
        guard #available(macOS 15.4, *) else { return }

        let profile = Profile(name: "存量升级校验环境", mode: .persistent)
        try workspace.profiles.insert(profile)

        let v1Dir = try makeExtensionDir(
            folder: "legacy-upg-v1",
            name: "Legacy Guard Ext",
            version: "1.0.0",
            permissions: ["storage", "tabs"]
        )
        let v2SameDir = try makeExtensionDir(
            folder: "legacy-upg-v2",
            name: "Legacy Guard Ext",
            version: "2.0.0",
            permissions: ["storage"]
        )
        let v3ExpandedDir = try makeExtensionDir(
            folder: "legacy-upg-v3",
            name: "Legacy Guard Ext",
            version: "3.0.0",
            permissions: ["storage", "tabs", "cookies"],
            hostPermissions: ["https://new.example.com/*"]
        )

        // 模拟存量全局已启且无任何 consent 字段
        let v1 = try workspace.importOrUpgradeExtension(from: v1Dir, logicalID: "com.test.legacy.guard").record
        try workspace.setGlobalExtension(v1.id, enabled: true)

        // 1. 升级到权限缩减的 v2：补记 v1 基线，管理端与运行时均免打扰放行
        _ = try workspace.importOrUpgradeExtension(from: v2SameDir, logicalID: "com.test.legacy.guard")
        let model = ManagerModel(workspace: workspace)
        let v2 = try XCTUnwrap(model.extensions.first { $0.id == v1.id })
        XCTAssertNotNil(v2.globalConsentFingerprint)
        XCTAssertNil(model.pendingPermissionExpansion(for: v2))

        // 2. 升级到权限扩张的 v3：管理端必检出 .permissionsExpanded，运行时必拒绝静默加载
        let v3 = try workspace.importOrUpgradeExtension(from: v3ExpandedDir, logicalID: "com.test.legacy.guard").record
        model.reloadExtensions()
        let reloadedV3 = try XCTUnwrap(model.extensions.first { $0.id == v1.id })
        let expansion = try XCTUnwrap(model.pendingPermissionExpansion(for: reloadedV3))
        XCTAssertEqual(expansion.evaluation.status, .needsConfirmation(reason: .permissionsExpanded))
        XCTAssertEqual(expansion.evaluation.addedSummary.permissions, ["cookies"])
        XCTAssertEqual(expansion.evaluation.addedSummary.hosts, ["https://new.example.com/*"])

        let runtime = WebExtensionRuntime(
            controller: WKWebExtensionController(configuration: .nonPersistent()),
            workspace: workspace,
            profileID: profile.id,
            profileMode: profile.mode,
            records: []
        )
        await runtime.load(v3)
        guard case .failed = runtime.states[v3.id] else {
            return XCTFail("存量扩展升级扩张权限后在重新确认前必须被运行时拦截，实际：\(String(describing: runtime.states[v3.id]))")
        }
        XCTAssertNil(runtime.context(for: v3.id))
    }

    func testPendingExtensionConsentRequestDismissCancelFallbackIsIdempotent() {
        let record = SafarierExtensionRecord(name: "Sheet Dismiss Ext", version: "1.0.0", manifestVersion: 3)
        let summary = ExtensionPermissionSummary(permissions: ["storage"])
        let evaluation = ExtensionConsentEvaluation(
            recordID: record.id,
            scope: .global,
            status: .needsConfirmation(reason: .initialEnable),
            currentSummary: summary,
            addedSummary: summary
        )
        let content = ExtensionConsentPromptContent(
            record: record,
            evaluation: evaluation,
            targetScope: .global
        )

        // 1. 模拟用户按 Esc / 拖拽关闭 Sheet：绑定先被置空后，onDismiss 兜底调用 dismissed.cancel() 应触发且仅触发一次 onCancel
        let coordinator = ExtensionConsentCoordinator()
        var cancelCount = 0
        coordinator.present(content, onConfirm: {}, onCancel: { cancelCount += 1 })
        let captured = coordinator.pendingRequest
        coordinator.pendingRequest = nil
        coordinator.cancelPending()
        captured?.cancel()
        captured?.cancel()
        XCTAssertEqual(cancelCount, 1)

        // 2. 正常确认后，随后触发 onDismiss 兜底 cancel() 绝不得误调用 onCancel
        var confirmCount = 0
        var cancelAfterConfirmCount = 0
        coordinator.present(
            content,
            onConfirm: { confirmCount += 1 },
            onCancel: { cancelAfterConfirmCount += 1 }
        )
        let confirmedRequest = coordinator.pendingRequest
        coordinator.confirmPending()
        confirmedRequest?.cancel()
        XCTAssertEqual(confirmCount, 1)
        XCTAssertEqual(cancelAfterConfirmCount, 0)
    }
}
