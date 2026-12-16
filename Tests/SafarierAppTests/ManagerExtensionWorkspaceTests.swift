import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers
import XCTest
import SafarierCore
@testable import Safarier

@MainActor
final class ManagerExtensionWorkspaceTests: XCTestCase {
    private final class AtomicCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = 0

        @discardableResult
        func increment() -> Int {
            lock.lock()
            defer { lock.unlock() }
            storage += 1
            return storage
        }

        var value: Int {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }

    private func makeWorkspace() throws -> SafarierWorkspace {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("safarier-ext-workspace-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return SafarierWorkspace(root: dir)
    }

    private func makeUnpackedExtension(
        in parent: URL,
        folderName: String,
        name: String,
        version: String,
        manifestVersion: Int = 3
    ) throws -> URL {
        let dir = parent.appendingPathComponent(folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let manifest: [String: Any] = [
            "manifest_version": manifestVersion,
            "name": name,
            "version": version,
        ]
        let data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted])
        try data.write(to: dir.appendingPathComponent("manifest.json"))
        return dir
    }

    private func waitUntil(
        timeout: TimeInterval = 5.0,
        _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertTrue(condition(), "等待异步条件超时")
    }

    // MARK: - 按需扫描性能红线

    func testReloadAndSelectionSwitchNeverTriggerExtensionDiscovery() throws {
        let workspace = try makeWorkspace()
        let p1 = Profile(name: "工作环境", mode: .persistent)
        let p2 = Profile(name: "测试环境", mode: .ephemeral)
        try workspace.profiles.insert(p1)
        try workspace.profiles.insert(p2)

        let callCount = AtomicCounter()
        let model = ManagerModel(workspace: workspace, extensionDiscovery: {
            callCount.increment()
            return []
        })

        XCTAssertEqual(callCount.value, 0, "初始化 ManagerModel 不得触发本机扩展发现")
        XCTAssertFalse(model.isDiscoveringExtensions)
        XCTAssertFalse(model.hasCompletedExtensionDiscovery)

        model.reload()
        model.reload()
        model.selection = .profile(p1.id)
        model.selection = .profile(p2.id)
        model.toggleExtensionsWorkspace()
        model.toggleExtensionsWorkspace()
        model.reload()

        XCTAssertEqual(callCount.value, 0, "reload()、切换环境与切入扩展工作台（未进入发现页）均不得触发发现扫描")
    }

    func testDiscoverIfNeededCachesResultAndForceCancelsStaleTask() async throws {
        let workspace = try makeWorkspace()
        let extDir = workspace.root.appendingPathComponent("fixtures", isDirectory: true)
        let firstURL = try makeUnpackedExtension(in: extDir, folderName: "first", name: "First Ext", version: "1.0.0")
        let staleURL = try makeUnpackedExtension(in: extDir, folderName: "stale", name: "Stale Ext", version: "1.0.0")
        let freshURL = try makeUnpackedExtension(in: extDir, folderName: "fresh", name: "Fresh Ext", version: "2.0.0")

        let firstItem = DiscoveredLocalExtension(
            id: firstURL.path,
            name: "First Ext",
            version: "1.0.0",
            manifestVersion: 3,
            description: "首次扫描",
            source: .safari,
            sourceDetail: "Safari (.appex)",
            resourceURL: firstURL,
            displayPath: "~/First",
            iconURL: nil,
            requiresNativeHost: false
        )
        let staleItem = DiscoveredLocalExtension(
            id: staleURL.path,
            name: "Stale Ext",
            version: "1.0.0",
            manifestVersion: 3,
            description: "慢旧任务结果",
            source: .safari,
            sourceDetail: "Google Chrome · Default",
            resourceURL: staleURL,
            displayPath: "~/Stale",
            iconURL: nil,
            requiresNativeHost: false
        )
        let freshItem = DiscoveredLocalExtension(
            id: freshURL.path,
            name: "Fresh Ext",
            version: "2.0.0",
            manifestVersion: 3,
            description: "新任务结果",
            source: .safari,
            sourceDetail: "Arc · Default",
            resourceURL: freshURL,
            displayPath: "~/Fresh",
            iconURL: nil,
            requiresNativeHost: true
        )

        let callCount = AtomicCounter()
        let ranOffMainThread = AtomicCounter()
        let slowStarted = DispatchSemaphore(value: 0)
        let releaseSlow = DispatchSemaphore(value: 0)
        let slowFinished = DispatchSemaphore(value: 0)

        let model = ManagerModel(workspace: workspace, extensionDiscovery: {
            if !Thread.isMainThread {
                ranOffMainThread.increment()
            }
            let seq = callCount.increment()
            switch seq {
            case 1:
                return [firstItem]
            case 2:
                slowStarted.signal()
                _ = releaseSlow.wait(timeout: .now() + 5)
                defer { slowFinished.signal() }
                return [staleItem]
            default:
                return [freshItem]
            }
        })

        // 首次按需发现
        model.discoverLocalExtensionsIfNeeded()
        try await waitUntil { model.hasCompletedExtensionDiscovery && !model.isDiscoveringExtensions }

        XCTAssertEqual(callCount.value, 1)
        XCTAssertEqual(ranOffMainThread.value, 1, "扩展发现必须在后台线程执行")
        XCTAssertEqual(model.discoveredExtensions, [firstItem])
        XCTAssertNotNil(model.lastExtensionDiscoveryDurationMs)

        // 二次调用复用缓存，不重复扫盘
        model.discoverLocalExtensionsIfNeeded()
        model.discoverLocalExtensions(force: false)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(callCount.value, 1, "已缓存时不得重复触发磁盘发现")

        // 并发强制重扫：第 2 次慢任务尚未结束时启动第 3 次快任务，慢任务完成后不得覆写新结果
        model.discoverLocalExtensions(force: true)
        XCTAssertEqual(slowStarted.wait(timeout: .now() + 3), .success, "第 2 次慢扫描应已进入后台执行")
        XCTAssertTrue(model.isDiscoveringExtensions)

        model.discoverLocalExtensions(force: true)
        try await waitUntil { !model.isDiscoveringExtensions && model.discoveredExtensions == [freshItem] }
        XCTAssertEqual(callCount.value, 3)

        // 释放第 2 次慢旧任务，确认其被取消/代数校验拦截，不会覆盖 freshItem
        releaseSlow.signal()
        XCTAssertEqual(slowFinished.wait(timeout: .now() + 3), .success)
        try await Task.sleep(nanoseconds: 80_000_000)

        XCTAssertEqual(model.discoveredExtensions, [freshItem], "旧扫描任务返回时绝不能覆写新任务结果")
        XCTAssertFalse(model.isDiscoveringExtensions)
        XCTAssertTrue(model.hasCompletedExtensionDiscovery)
    }

    // MARK: - 独立扩展工作台导航

    func testExtensionsWorkspaceNavigationAndReturnRestoresLastProfile() throws {
        let workspace = try makeWorkspace()
        let p1 = Profile(name: "环境一", mode: .persistent)
        let p2 = Profile(name: "环境二", mode: .persistent)
        try workspace.profiles.insert(p1)
        try workspace.profiles.insert(p2)

        let model = ManagerModel(workspace: workspace, extensionDiscovery: { [] })
        model.selection = .profile(p2.id)
        XCTAssertFalse(model.isViewingExtensions)
        XCTAssertEqual(model.extensionsWorkspaceTab, .installed)

        // 切换进入独立扩展工作台
        model.toggleExtensionsWorkspace()
        XCTAssertTrue(model.isViewingExtensions)
        XCTAssertFalse(model.isViewingNetworkResources)
        XCTAssertEqual(model.selection, .extensions)
        XCTAssertEqual(NetworkResourcesView.resolvedTab(selection: .extensions, emptyTab: .subscriptions), .subscriptions)

        // 再次切换返回上次选中的环境 p2
        model.toggleExtensionsWorkspace()
        XCTAssertFalse(model.isViewingExtensions)
        XCTAssertEqual(model.selection, .profile(p2.id))

        // 从详情页快捷直达「发现本机 Safari 扩展」分页，再切到「已安装」，返回仍恢复 p2
        model.openExtensionsWorkspace(tab: .discover)
        XCTAssertEqual(model.selection, .extensions)
        XCTAssertEqual(model.extensionsWorkspaceTab, .discover)

        model.openExtensionsWorkspace(tab: .installed)
        XCTAssertEqual(model.selection, .extensions)
        XCTAssertEqual(model.extensionsWorkspaceTab, .installed)

        model.toggleExtensionsWorkspace()
        XCTAssertEqual(model.selection, .profile(p2.id))

        // 若上次选中的环境被删除，返回时回退到剩余首个环境
        model.openExtensionsWorkspace(tab: .discover)
        try workspace.profiles.delete(id: p2.id)
        model.reload()
        model.toggleExtensionsWorkspace()
        XCTAssertEqual(model.selection, .profile(p1.id))
    }

    // MARK: - 全局启用、单环境覆盖禁用与一键导入去重

    func testGlobalScopeOverridesEffectiveCountAndDiscoveredImportDeduplication() async throws {
        let workspace = try makeWorkspace()
        let p1 = Profile(name: "主环境", mode: .persistent)
        let p2 = Profile(name: "副环境", mode: .persistent)
        try workspace.profiles.insert(p1)
        try workspace.profiles.insert(p2)

        let fixtures = workspace.root.appendingPathComponent("ext-fixtures", isDirectory: true)
        let alphaURL = try makeUnpackedExtension(in: fixtures, folderName: "alpha", name: "Alpha Shield", version: "1.2.0")
        let betaURL = try makeUnpackedExtension(in: fixtures, folderName: "beta", name: "Beta Helper", version: "2.0.1")

        let alphaDiscovered = DiscoveredLocalExtension(
            id: alphaURL.path,
            name: "Alpha Shield",
            version: "1.2.0",
            manifestVersion: 3,
            description: "纯 Web 扩展",
            source: .safari,
            sourceDetail: "Google Chrome · Default",
            resourceURL: alphaURL,
            displayPath: "~/Alpha",
            iconURL: nil,
            requiresNativeHost: false
        )
        let betaDiscovered = DiscoveredLocalExtension(
            id: betaURL.path,
            name: "Beta Helper",
            version: "2.0.1",
            manifestVersion: 3,
            description: "辅助扩展",
            source: .safari,
            sourceDetail: "Safari (.appex)",
            resourceURL: betaURL,
            displayPath: "~/Beta",
            iconURL: nil,
            requiresNativeHost: true
        )

        let model = ManagerModel(workspace: workspace, extensionDiscovery: { [alphaDiscovered, betaDiscovered] })

        // 导入前去重判断为 false
        XCTAssertFalse(model.isDiscoveredExtensionImported(alphaDiscovered))
        XCTAssertFalse(model.isDiscoveredExtensionImported(betaDiscovered))

        // 一键导入 Alpha（默认不全局、不单独启用）
        await model.importDiscoveredExtension(alphaDiscovered)
        XCTAssertTrue(model.isDiscoveredExtensionImported(alphaDiscovered))
        XCTAssertEqual(model.extensions.count, 1)
        let alpha = try XCTUnwrap(model.extensions.first)
        XCTAssertEqual(model.effectiveExtensionCount(for: p1.id), 0)
        XCTAssertEqual(model.extensionScopeState(alpha, for: p1.id), .disabled)

        // 开启全局启用：两个环境均自动继承生效
        model.setExtensionGlobal(alpha, enabled: true)
        XCTAssertEqual(model.effectiveExtensionCount(for: p1.id), 1)
        XCTAssertEqual(model.effectiveExtensionCount(for: p2.id), 1)
        XCTAssertTrue(model.isExtensionEnabled(alpha, for: p1.id))
        XCTAssertTrue(model.isExtensionEnabled(alpha, for: p2.id))
        XCTAssertEqual(model.extensionScopeState(alpha, for: p1.id), .globalInherited)
        XCTAssertEqual(model.extensionScopeState(alpha, for: p2.id), .globalInherited)

        // 仅在 p1 单独禁用该全局扩展：p1 进入覆盖禁用态，p2 不受影响
        model.setExtension(alpha, enabled: false, for: p1.id)
        XCTAssertFalse(model.isExtensionEnabled(alpha, for: p1.id))
        XCTAssertEqual(model.extensionScopeState(alpha, for: p1.id), .globalDisabledForProfile)
        XCTAssertEqual(model.effectiveExtensionCount(for: p1.id), 0)
        XCTAssertTrue(model.isExtensionEnabled(alpha, for: p2.id))
        XCTAssertEqual(model.extensionScopeState(alpha, for: p2.id), .globalInherited)
        XCTAssertEqual(model.effectiveExtensionCount(for: p2.id), 1)

        // 在 p1 恢复全局继承
        model.setExtension(alpha, enabled: true, for: p1.id)
        XCTAssertTrue(model.isExtensionEnabled(alpha, for: p1.id))
        XCTAssertEqual(model.extensionScopeState(alpha, for: p1.id), .globalInherited)
        XCTAssertEqual(model.effectiveExtensionCount(for: p1.id), 1)

        // 再次在 p1 禁用后，直接关闭全局启用：强制清空覆盖禁用集，退回非全局态
        model.setExtension(alpha, enabled: false, for: p1.id)
        model.setExtensionGlobal(alpha, enabled: false)
        let updatedAlpha = try XCTUnwrap(model.extensions.first { $0.id == alpha.id })
        XCTAssertFalse(updatedAlpha.isEnabledGlobally)
        XCTAssertTrue(updatedAlpha.disabledProfileIDs.isEmpty)
        XCTAssertEqual(model.extensionScopeState(updatedAlpha, for: p1.id), .disabled)
        XCTAssertEqual(model.extensionScopeState(updatedAlpha, for: p2.id), .disabled)
        XCTAssertEqual(model.effectiveExtensionCount(for: p1.id), 0)
        XCTAssertEqual(model.effectiveExtensionCount(for: p2.id), 0)

        // 导入 Beta 并仅为 p1 启用
        XCTAssertNil(model.importedExtensionRecord(matching: betaDiscovered))
        await model.importDiscoveredExtension(betaDiscovered, enableFor: p1.id)
        XCTAssertTrue(model.isDiscoveredExtensionImported(betaDiscovered))
        let beta = try XCTUnwrap(model.importedExtensionRecord(matching: betaDiscovered))
        XCTAssertEqual(beta.name, "Beta Helper")
        XCTAssertEqual(model.extensionScopeState(beta, for: p1.id), .profileEnabled)
        XCTAssertEqual(model.extensionScopeState(beta, for: p2.id), .disabled)
        XCTAssertEqual(model.effectiveExtensionCount(for: p1.id), 1)
        XCTAssertEqual(model.effectiveExtensionCount(for: p2.id), 0)

        // D4：从发现页或已安装页移除后，已导入状态与记录查找必须同步恢复为空
        model.removeExtension(beta)
        XCTAssertNil(model.importedExtensionRecord(matching: betaDiscovered))
        XCTAssertFalse(model.isDiscoveredExtensionImported(betaDiscovered))
        XCTAssertEqual(model.effectiveExtensionCount(for: p1.id), 0)
    }

    // MARK: - 详情页 4 分区标签、导入文件类型与多行备注

    func testImportPanelAllowsAppPackageAndDetailTabsPreserveMultilineNotes() async throws {
        let allowedTypes = ExtensionImportPanel.allowedContentTypes
        XCTAssertTrue(allowedTypes.contains(.application), "扩展导入弹窗必须支持直接选择 .app 应用包")
        XCTAssertTrue(allowedTypes.contains(.folder))
        XCTAssertTrue(allowedTypes.contains(.zip))
        XCTAssertFalse(allowedTypes.contains(where: { $0.preferredFilenameExtension == "crx" || $0.preferredFilenameExtension == "xpi" }), "导入弹窗不再受理 .crx / .xpi")

        let workspace = try makeWorkspace()
        let profile = Profile(name: "多行备注环境", mode: .persistent)
        try workspace.profiles.insert(profile)

        let model = ManagerModel(workspace: workspace, extensionDiscovery: { [] })
        let editor = model.editor(for: profile)
        let multilineNotes = "第一行：主账号说明\n第二行：使用美区住宅 IP\n第三行：勿开启多余扩展"
        editor.values.notes = multilineNotes
        XCTAssertTrue(editor.hasChanges)

        let saved = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertTrue(saved)
        model.reload()

        let reloaded = try XCTUnwrap(model.profile(profile.id))
        XCTAssertEqual(reloaded.notes, multilineNotes, "多行备注保存并重载后必须完整保留换行")
    }

    // MARK: - 开发态更新横幅抑制、跨进程扩展同步与发现页四态升级

    func testLaunchUpdateCheckSkipsWhenNotBundledAppAndFallbackVersionSynced() {
        XCTAssertEqual(AboutAndUpdateController.fallbackVersion, "1.5.22-beta.10")
        XCTAssertFalse(AboutAndUpdateController.isBundledApp, "单元测试运行态不是 .app bundle")

        let workspace = SafarierWorkspace(root: FileManager.default.temporaryDirectory.appendingPathComponent("safarier-update-\(UUID().uuidString)", isDirectory: true))
        let model = ManagerModel(workspace: workspace, extensionDiscovery: { [] })
        model.checkForUpdateOnLaunch(isBundledApp: false)
        XCTAssertNil(model.availableUpdate, "非 .app 开发态运行启动检查不得弹出更新横幅")
    }

    func testDiscoveredInstallStatesAndInPlaceUpgradePreserveScope() async throws {
        let workspace = try makeWorkspace()
        let p1 = Profile(name: "环境一", mode: .persistent)
        let p2 = Profile(name: "环境二", mode: .persistent)
        try workspace.profiles.insert(p1)
        try workspace.profiles.insert(p2)

        let fixtures = workspace.root.appendingPathComponent("upgrade-fixtures", isDirectory: true)
        let v1Dir = try makeUnpackedExtension(in: fixtures, folderName: "v1", name: "Shield Pro", version: "1.0.0")
        let v2Dir = try makeUnpackedExtension(in: fixtures, folderName: "v2", name: "Shield Pro", version: "1.2.0")
        let oldDir = try makeUnpackedExtension(in: fixtures, folderName: "old", name: "shield pro", version: "0.9.0")
        let logicalID = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

        let itemV1 = DiscoveredLocalExtension(
            id: v1Dir.path, name: "Shield Pro", version: "1.0.0", manifestVersion: 3,
            description: "v1", source: .safari, sourceDetail: "Safari · AppV1.app",
            resourceURL: v1Dir, displayPath: "~/v1", iconURL: nil, requiresNativeHost: false,
            logicalID: logicalID
        )
        let itemV2 = DiscoveredLocalExtension(
            id: v2Dir.path, name: "Shield Pro", version: "1.2.0", manifestVersion: 3,
            description: "v2", source: .safari, sourceDetail: "Safari · AppV2.app",
            resourceURL: v2Dir, displayPath: "~/v2", iconURL: nil, requiresNativeHost: false,
            logicalID: logicalID, additionalSources: ["Google Chrome · Profile 1"]
        )
        let itemOlder = DiscoveredLocalExtension(
            id: oldDir.path, name: "shield pro", version: "0.9.0", manifestVersion: 3,
            description: "old", source: .safari, sourceDetail: "Safari · AppOld.app",
            resourceURL: oldDir, displayPath: "~/old", iconURL: nil, requiresNativeHost: false,
            logicalID: nil
        )

        let model = ManagerModel(workspace: workspace, extensionDiscovery: { [itemV1] })
        XCTAssertEqual(model.installState(for: itemV1), .notInstalled)

        // 1. 导入 v1 并设为全局启用 + p1 单独禁用覆盖
        let rawInstallResult = await model.importDiscoveredExtension(itemV1)
        let installResult = try XCTUnwrap(rawInstallResult)
        XCTAssertEqual(installResult.action, .installed)
        XCTAssertEqual(installResult.record.logicalID, logicalID)
        model.setExtensionGlobal(installResult.record, enabled: true)
        model.setExtension(installResult.record, enabled: false, for: p1.id)

        let installedAfterScope = try XCTUnwrap(model.extensions.first)
        XCTAssertEqual(model.installState(for: itemV1), .installed(installedAfterScope))
        XCTAssertEqual(model.installState(for: itemV2), .upgradeAvailable(installed: installedAfterScope, newVersion: "1.2.0"))
        XCTAssertEqual(model.installState(for: itemOlder), .olderThanInstalled(installed: installedAfterScope))
        XCTAssertFalse(model.isDiscoveredExtensionImported(itemV2))
        XCTAssertTrue(model.isDiscoveredExtensionImported(itemOlder))

        // 2. 通过发现页原地升级到 v2：保留原 UUID、全局启用态及 p1 禁用覆盖
        let rawUpgradeResult = await model.importDiscoveredExtension(itemV2)
        let upgradeResult = try XCTUnwrap(rawUpgradeResult)
        XCTAssertEqual(upgradeResult.action, .upgraded(previousVersion: "1.0.0"))
        XCTAssertEqual(upgradeResult.record.id, installedAfterScope.id)
        XCTAssertEqual(upgradeResult.record.version, "1.2.0")
        XCTAssertTrue(upgradeResult.record.isEnabledGlobally)
        XCTAssertEqual(upgradeResult.record.disabledProfileIDs, [p1.id])
        XCTAssertEqual(model.extensions.count, 1)
        XCTAssertEqual(model.installState(for: itemV2), .installed(upgradeResult.record))
        XCTAssertEqual(model.installState(for: itemV1), .olderThanInstalled(installed: upgradeResult.record))
        XCTAssertEqual(model.extensionScopeState(upgradeResult.record, for: p1.id), .globalDisabledForProfile)
        XCTAssertEqual(model.extensionScopeState(upgradeResult.record, for: p2.id), .globalInherited)
    }

    func testExtensionsSyncNotificationRefreshesManagerModelAutomatically() async throws {
        let workspace = try makeWorkspace()
        let fixtures = workspace.root.appendingPathComponent("sync-fixtures", isDirectory: true)
        let extURL = try makeUnpackedExtension(in: fixtures, folderName: "sync-ext", name: "Sync Ext", version: "1.0.0")

        let model = ManagerModel(workspace: workspace, extensionDiscovery: { [] })
        model.startObservingProfilesSync()
        defer { model.stopObservingProfilesSync() }
        XCTAssertTrue(model.extensions.isEmpty)

        // 模拟外部进程（浏览器或 CLI）写入扩展，触发 ExtensionsSyncNotification
        let installed = try workspace.importOrUpgradeExtension(from: extURL).record
        try await waitUntil { model.extensions.map(\.id) == [installed.id] }

        // 模拟外部进程卸载扩展，管理器同步清空
        _ = try workspace.removeExtension(id: installed.id)
        try await waitUntil { model.extensions.isEmpty }
    }

    func testUserscriptsDirectoryStatusRefreshesWithReloadExtensionsAndCacheInvalidatesOnRemove() async throws {
        let workspace = try makeWorkspace()
        let fixtures = workspace.root.appendingPathComponent("us-fixtures", isDirectory: true)
        let usDir = try makeUnpackedExtension(in: fixtures, folderName: "userscripts", name: "Userscripts", version: "4.6.0")

        let model = ManagerModel(workspace: workspace, extensionDiscovery: { [] })
        XCTAssertNil(model.userscriptsDirectoryStatus)

        let rawImported = await model.importExtension(from: usDir)
        let imported = try XCTUnwrap(rawImported)
        try await waitUntil { model.userscriptsDirectoryStatus != nil }

        // 模拟图标缓存已写入并随 removeExtension 统一失效
        _ = await ExtensionIconCache.shared.thumbnail(
            forInstalledExtension: imported.record.id,
            resourceRoot: workspace.extensionResourceDirectory(for: imported.record)
        )
        model.removeExtension(imported.record)
        XCTAssertNil(model.userscriptsDirectoryStatus, "卸载 Userscripts 后 reloadExtensions 应自动清空目录状态")
    }

    // MARK: - 异步导入、非阻塞提示条、覆盖重装与批量升级

    func testAsyncImportSetsBannerAndReinstallOverwritesSameVersion() async throws {
        let workspace = try makeWorkspace()
        let p1 = Profile(name: "主环境", mode: .persistent)
        try workspace.profiles.insert(p1)

        let fixtures = workspace.root.appendingPathComponent("async-import", isDirectory: true)
        let extDir = try makeUnpackedExtension(in: fixtures, folderName: "ext-v1", name: "Async Shield", version: "1.0.0")

        let model = ManagerModel(workspace: workspace, extensionDiscovery: { [] })
        XCTAssertNil(model.extensionBanner)

        let rawResult = await model.importExtension(from: extDir, enableFor: p1.id)
        let result = try XCTUnwrap(rawResult)
        XCTAssertEqual(result.action, .installed)
        XCTAssertFalse(model.isImportingExtension)
        XCTAssertTrue(model.importingExtensionIDs.isEmpty)
        XCTAssertNotNil(model.extensionBanner, "导入成功后应展示非阻塞式提示条")
        XCTAssertEqual(model.extensionBanner?.quickGlobalRecordID, result.record.id)
        let initialRevision = try XCTUnwrap(result.record.revision)

        // 同版本覆盖重装：生成新 revision 且保留原有环境启用范围
        let rawReinstalled = await model.reinstallExtension(result.record, from: extDir)
        let reinstalled = try XCTUnwrap(rawReinstalled)
        XCTAssertEqual(reinstalled.record.id, result.record.id)
        XCTAssertEqual(reinstalled.record.version, "1.0.0")
        XCTAssertNotEqual(reinstalled.record.revision, initialRevision)
        XCTAssertTrue(model.isExtensionEnabled(reinstalled.record, for: p1.id))

        // 通过快捷入口设为全局启用后，自动收起提示条
        model.setExtensionGlobal(reinstalled.record, enabled: true)
        XCTAssertNil(model.extensionBanner)
    }

    // MARK: - 克隆环境同步扩展与 Userscripts 配置

    func testDuplicateProfileClonesExtensionScopesAndUserscriptsConfig() async throws {
        let workspace = try makeWorkspace()
        let source = Profile(name: "母版环境", mode: .persistent)
        try workspace.profiles.insert(source)

        let fixtures = workspace.root.appendingPathComponent("clone-fixtures", isDirectory: true)
        let localDir = try makeUnpackedExtension(in: fixtures, folderName: "local", name: "Local Only", version: "1.0.0")
        let globalDir = try makeUnpackedExtension(in: fixtures, folderName: "global", name: "Global Ext", version: "1.0.0")

        let model = ManagerModel(workspace: workspace, extensionDiscovery: { [] })
        let rawLocal = await model.importExtension(from: localDir, enableFor: source.id)
        let local = try XCTUnwrap(rawLocal).record
        let rawGlobal = await model.importExtension(from: globalDir)
        let global = try XCTUnwrap(rawGlobal).record
        model.setExtensionGlobal(global, enabled: true)
        model.setExtension(global, enabled: false, for: source.id)

        // 配置源环境的 Userscripts 为精选白名单模式，仅勾选 alpha.user.js
        let host = UserscriptsNativeHost(workspaceRoot: workspace.root)
        try host.setProfileMode(.allowlistOnly, for: source.id)
        try host.setScriptEnabled(true, filename: "alpha.user.js", for: source.id)

        let duplicated = try XCTUnwrap(model.duplicate(source))
        XCTAssertNotEqual(duplicated.id, source.id)

        // 克隆环境应完整继承扩展作用域与 Userscripts 白名单脚本
        XCTAssertEqual(model.extensionScopeState(local, for: duplicated.id), .profileEnabled)
        XCTAssertEqual(model.extensionScopeState(global, for: duplicated.id), .globalDisabledForProfile)

        let clonedConfig = host.profileConfig(for: duplicated.id)
        XCTAssertEqual(clonedConfig.mode, .allowlistOnly)
        XCTAssertEqual(clonedConfig.enabledFilenames, ["alpha.user.js"])

        // 独立修改克隆环境脚本开关不影响母版环境
        try host.setScriptEnabled(false, filename: "alpha.user.js", for: duplicated.id)
        XCTAssertTrue(host.isScriptEnabled("alpha.user.js", for: source.id))
        XCTAssertFalse(host.isScriptEnabled("alpha.user.js", for: duplicated.id))
    }

    // MARK: - Userscripts 按环境精选模式、逐条开关与跨进程通知同步

    func testUserscriptsProfileControlsAndCrossProcessSync() async throws {
        let workspace = try makeWorkspace()
        let p1 = Profile(name: "精选环境", mode: .persistent)
        let p2 = Profile(name: "继承环境", mode: .persistent)
        try workspace.profiles.insert(p1)
        try workspace.profiles.insert(p2)

        let fixtures = workspace.root.appendingPathComponent("us-ctrl-fixtures", isDirectory: true)
        let usDir = try makeUnpackedExtension(in: fixtures, folderName: "userscripts", name: "Userscripts", version: "4.8.6")

        let host = UserscriptsNativeHost(workspaceRoot: workspace.root)
        let scriptsDir = try host.currentScriptsDirectory()
        try """
        // ==UserScript==
        // @name Alpha Helper
        // @version 1.0.0
        // @match https://example.com/*
        // ==/UserScript==
        console.log('alpha');
        """.write(to: scriptsDir.appendingPathComponent("alpha.user.js"), atomically: true, encoding: .utf8)
        try """
        /* ==UserStyle==
        @name Beta Theme
        @version 2.1.0
        @match https://*.example.com/*
        ==/UserStyle== */
        body { color: inherit; }
        """.write(to: scriptsDir.appendingPathComponent("beta.user.css"), atomically: true, encoding: .utf8)

        let discoveryCalls = AtomicCounter()
        let model = ManagerModel(workspace: workspace, extensionDiscovery: {
            discoveryCalls.increment()
            return []
        })
        model.startObservingProfilesSync()
        defer { model.stopObservingProfilesSync() }

        let rawUsImport = await model.importExtension(from: usDir)
        _ = try XCTUnwrap(rawUsImport)
        XCTAssertEqual(discoveryCalls.value, 0, "导入 Userscripts 不得触发本机扩展扫盘")
        XCTAssertFalse(model.hasLoadedUserscriptsState, "未进入脚本控制区前不得同步扫盘加载脚本清单")

        model.loadUserscriptsStateIfNeeded()
        try await waitUntil { model.hasLoadedUserscriptsState && model.userscriptsList.count == 2 }

        // 默认继承全局：两个环境均生效 2 条脚本
        XCTAssertEqual(model.userscriptsProfileMode(for: p1.id), .inheritGlobal)
        XCTAssertEqual(model.effectiveUserscriptsCount(for: p1.id), 2)
        XCTAssertEqual(model.effectiveUserscriptsCount(for: p2.id), 2)

        // 全局禁用 beta.user.css，但在 p2 单独覆写启用
        model.setGlobalUserscriptsScriptEnabled(false, filename: "beta.user.css")
        XCTAssertFalse(model.isUserscriptEnabled("beta.user.css", for: nil))
        XCTAssertFalse(model.isUserscriptEnabled("beta.user.css", for: p1.id))
        model.setUserscriptsScriptEnabled(true, filename: "beta.user.css", for: p2.id)
        XCTAssertTrue(model.isUserscriptEnabled("beta.user.css", for: p2.id))
        XCTAssertEqual(model.effectiveUserscriptsCount(for: p2.id), 2)

        // p1 切换为「仅运行勾选脚本（精选白名单）」并仅勾选 alpha.user.js
        model.setUserscriptsProfileMode(.allowlistOnly, for: p1.id)
        XCTAssertEqual(model.userscriptsProfileMode(for: p1.id), .allowlistOnly)
        XCTAssertEqual(model.effectiveUserscriptsCount(for: p1.id), 0)
        model.setUserscriptsScriptEnabled(true, filename: "alpha.user.js", for: p1.id)
        XCTAssertEqual(model.effectiveUserscriptsCount(for: p1.id), 1)
        XCTAssertTrue(model.isUserscriptEnabled("alpha.user.js", for: p1.id))
        XCTAssertFalse(model.isUserscriptEnabled("beta.user.css", for: p1.id))

        // 全选 / 全不选
        model.setAllUserscriptsEnabled(true, for: p1.id)
        XCTAssertEqual(model.effectiveUserscriptsCount(for: p1.id), 2)
        model.setAllUserscriptsEnabled(false, for: p1.id)
        XCTAssertEqual(model.effectiveUserscriptsCount(for: p1.id), 0)
        await model.waitForPendingUserscriptsMutations()

        // 模拟外部进程（CLI / 浏览器）修改 p2 模式，跨进程通知应驱动 ManagerModel 自动刷新
        try host.setProfileMode(.allowlistOnly, for: p2.id)
        try await waitUntil { model.userscriptsProfileMode(for: p2.id) == .allowlistOnly }
        XCTAssertEqual(discoveryCalls.value, 0)
    }

    // MARK: - 按分组批量编排、清除禁用覆盖、一键升级全部与授权目录管理

    func testBatchScopeClearOverridesUpgradeAllAndAuthorizedDirectories() async throws {
        let workspace = try makeWorkspace()
        let group = ProfileGroup(name: "工作组", color: .blue)
        try workspace.profileGroups.insert(group)
        let p1 = Profile(name: "工位 1", mode: .persistent, groupID: group.id)
        let p2 = Profile(name: "工位 2", mode: .persistent, groupID: group.id)
        let p3 = Profile(name: "个人环境", mode: .persistent)
        try workspace.profiles.insert(p1)
        try workspace.profiles.insert(p2)
        try workspace.profiles.insert(p3)

        let fixtures = workspace.root.appendingPathComponent("batch-fixtures", isDirectory: true)
        let aV1 = try makeUnpackedExtension(in: fixtures, folderName: "a-v1", name: "Ext A", version: "1.0.0")
        let aV2 = try makeUnpackedExtension(in: fixtures, folderName: "a-v2", name: "Ext A", version: "2.0.0")
        let bV1 = try makeUnpackedExtension(in: fixtures, folderName: "b-v1", name: "Ext B", version: "1.0.0")
        let bV2 = try makeUnpackedExtension(in: fixtures, folderName: "b-v2", name: "Ext B", version: "1.5.0")

        let discA2 = DiscoveredLocalExtension(
            id: aV2.path, name: "Ext A", version: "2.0.0", manifestVersion: 3,
            description: "A", source: .safari, sourceDetail: "Safari · AppA.app",
            resourceURL: aV2, displayPath: "~/a-v2", iconURL: nil, requiresNativeHost: false
        )
        let discB2 = DiscoveredLocalExtension(
            id: bV2.path, name: "Ext B", version: "1.5.0", manifestVersion: 3,
            description: "B", source: .safari, sourceDetail: "Safari · AppB.app",
            resourceURL: bV2, displayPath: "~/b-v2", iconURL: nil, requiresNativeHost: false
        )

        let model = ManagerModel(workspace: workspace, extensionDiscovery: { [discA2, discB2] })
        let rawExtA = await model.importExtension(from: aV1)
        let extA = try XCTUnwrap(rawExtA).record
        let rawExtB = await model.importExtension(from: bV1)
        let extB = try XCTUnwrap(rawExtB).record

        // 按分组批量勾选启用 & 批量取消
        model.setExtension(extA, enabled: true, for: [p1.id, p2.id])
        XCTAssertTrue(model.isExtensionEnabled(extA, for: p1.id))
        XCTAssertTrue(model.isExtensionEnabled(extA, for: p2.id))
        XCTAssertFalse(model.isExtensionEnabled(extA, for: p3.id))

        // 全局启用后在两个环境单独禁用，再一键清除全部禁用覆盖
        model.setExtensionGlobal(extA, enabled: true)
        model.setExtension(extA, enabled: false, for: [p1.id, p3.id])
        XCTAssertEqual(model.extensionScopeState(extA, for: p1.id), .globalDisabledForProfile)
        XCTAssertEqual(model.extensionScopeState(extA, for: p3.id), .globalDisabledForProfile)
        model.clearDisabledProfileOverrides(for: extA)
        XCTAssertEqual(model.extensionScopeState(extA, for: p1.id), .globalInherited)
        XCTAssertEqual(model.extensionScopeState(extA, for: p3.id), .globalInherited)

        // 完成发现后识别 2 个可升级项，一键升级全部
        model.discoverLocalExtensions(force: true)
        try await waitUntil { model.hasCompletedExtensionDiscovery && !model.isDiscoveringExtensions }
        XCTAssertEqual(model.upgradableDiscoveredExtensions.count, 2)
        XCTAssertNotNil(model.upgradableDiscoveredExtension(for: extA))
        XCTAssertNotNil(model.upgradableDiscoveredExtension(for: extB))

        let upgradedCount = await model.upgradeAllDiscoveredExtensions()
        XCTAssertEqual(upgradedCount, 2)
        XCTAssertTrue(model.upgradableDiscoveredExtensions.isEmpty)
        XCTAssertEqual(model.extensions.first(where: { $0.id == extA.id })?.version, "2.0.0")
        XCTAssertEqual(model.extensions.first(where: { $0.id == extB.id })?.version, "1.5.0")
    }

    // MARK: - Safari 导入类型、危险语义徽章对比度与 Userscripts 代数保护回归

    func testImportPanelAllowsSafariContentTypesAndExcludesCrxXpi() throws {
        let allowedTypes = ExtensionImportPanel.allowedContentTypes
        let xpiType = try XCTUnwrap(UTType(filenameExtension: "xpi"))
        let crxType = try XCTUnwrap(UTType(filenameExtension: "crx"))

        XCTAssertTrue(allowedTypes.contains(.application))
        XCTAssertTrue(allowedTypes.contains(.folder))
        XCTAssertTrue(allowedTypes.contains(.zip))
        XCTAssertFalse(allowedTypes.contains(xpiType), "ExtensionImportPanel 不应再允许导入 .xpi")
        XCTAssertFalse(allowedTypes.contains(crxType), "ExtensionImportPanel 不应再允许导入 .crx")

        let panel = ExtensionImportPanel.makePanel()
        XCTAssertFalse(panel.allowedContentTypes.contains(crxType))
        XCTAssertTrue(ExtensionImportPanel.defaultMessage.contains(".appex"))
        if let message = panel.message {
            XCTAssertTrue(message.contains(".appex"))
        }
    }

    func testAppearancePalettesProvideAccessibleDangerBadgeTokens() throws {
        func srgbComponents(_ color: Color, appearanceName: NSAppearance.Name) throws -> (r: Double, g: Double, b: Double, a: Double) {
            var resolved: NSColor?
            let appearance = NSAppearance(named: appearanceName)
            appearance?.performAsCurrentDrawingAppearance {
                resolved = NSColor(color).usingColorSpace(.sRGB)
            }
            let srgb = try XCTUnwrap(resolved, "无法在 \(appearanceName.rawValue) 外观下解析 sRGB 颜色")
            return (Double(srgb.redComponent), Double(srgb.greenComponent), Double(srgb.blueComponent), Double(srgb.alphaComponent))
        }

        func relativeLuminance(r: Double, g: Double, b: Double) -> Double {
            func linear(_ channel: Double) -> Double {
                channel <= 0.03928 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
        }

        func composite(fg: (r: Double, g: Double, b: Double, a: Double), over bg: (r: Double, g: Double, b: Double)) -> (r: Double, g: Double, b: Double) {
            let alpha = fg.a
            return (
                r: fg.r * alpha + bg.r * (1 - alpha),
                g: fg.g * alpha + bg.g * (1 - alpha),
                b: fg.b * alpha + bg.b * (1 - alpha)
            )
        }

        func contrastRatio(fg: (r: Double, g: Double, b: Double), bg: (r: Double, g: Double, b: Double)) -> Double {
            let l1 = relativeLuminance(r: fg.r, g: fg.g, b: fg.b)
            let l2 = relativeLuminance(r: bg.r, g: bg.g, b: bg.b)
            let lighter = max(l1, l2)
            let darker = min(l1, l2)
            return (lighter + 0.05) / (darker + 0.05)
        }

        let cases: [(theme: ManagerColorTheme, scheme: ColorScheme, appearance: NSAppearance.Name)] = [
            (.system, .light, .aqua),
            (.system, .dark, .darkAqua),
            (.light, .light, .aqua),
            (.dark, .dark, .darkAqua),
        ]

        for entry in cases {
            let palette = entry.theme.palette(for: entry.scheme, active: true)
            let surfaceRaw = try srgbComponents(palette.cardBackground, appearanceName: entry.appearance)
            let surface = (r: surfaceRaw.r, g: surfaceRaw.g, b: surfaceRaw.b)
            let fill = try srgbComponents(palette.dangerBadgeFill, appearanceName: entry.appearance)
            let stroke = try srgbComponents(palette.dangerBadgeStroke, appearanceName: entry.appearance)
            let text = try srgbComponents(palette.dangerBadgeText, appearanceName: entry.appearance)

            XCTAssertGreaterThan(fill.a, 0, "\(entry.theme.rawValue)/\(entry.scheme) 的 dangerBadgeFill 不得完全透明")
            XCTAssertGreaterThan(stroke.a, 0, "\(entry.theme.rawValue)/\(entry.scheme) 的 dangerBadgeStroke 不得完全透明")

            let effectiveBG = composite(fg: fill, over: surface)
            let effectiveFG = composite(fg: text, over: effectiveBG)
            let ratio = contrastRatio(fg: effectiveFG, bg: effectiveBG)
            XCTAssertGreaterThanOrEqual(
                ratio,
                4.5,
                "\(entry.theme.rawValue)/\(entry.scheme) 的危险徽章文字对比度应 ≥ 4.5:1，实际为 \(String(format: "%.2f", ratio)):1"
            )
        }

        // 确认 SemanticStatusBadge.Tone.danger 可正常构造
        let badge = SemanticStatusBadge(title: "卸载", systemImage: "xmark.octagon.fill", tone: .danger)
        XCTAssertEqual(badge.title, "卸载")
    }

    func testUserscriptsStatusAndStateRefreshGenerationPreventsStaleOverwrite() async throws {
        let workspace = try makeWorkspace()
        let fixtures = workspace.root.appendingPathComponent("us-gen-fixtures", isDirectory: true)
        let usDir = try makeUnpackedExtension(in: fixtures, folderName: "userscripts", name: "Userscripts", version: "4.8.6")

        let model = ManagerModel(workspace: workspace, extensionDiscovery: { [] })
        let rawImported = await model.importExtension(from: usDir)
        let imported = try XCTUnwrap(rawImported).record
        try await waitUntil { model.userscriptsDirectoryStatus != nil }

        let staleStatus = UserscriptsDirectoryStatus(
            directoryURL: workspace.root.appendingPathComponent("stale-scripts", isDirectory: true),
            scriptCount: 1,
            isCustomDirectory: true,
            detectedRestrictedNativeContainer: false,
            suggestedNativeContainerURL: nil
        )
        let freshStatus = UserscriptsDirectoryStatus(
            directoryURL: workspace.root.appendingPathComponent("fresh-scripts", isDirectory: true),
            scriptCount: 9,
            isCustomDirectory: true,
            detectedRestrictedNativeContainer: false,
            suggestedNativeContainerURL: nil
        )

        // 1. 并发连点刷新目录状态：第 1 次慢任务阻塞时启动第 2 次快任务，慢任务随后返回不得覆写 freshStatus
        let statusSlowStarted = DispatchSemaphore(value: 0)
        let releaseStatusSlow = DispatchSemaphore(value: 0)
        let statusSlowFinished = DispatchSemaphore(value: 0)

        model.refreshUserscriptsDirectoryStatus { _ in
            statusSlowStarted.signal()
            _ = releaseStatusSlow.wait(timeout: .now() + 5)
            defer { statusSlowFinished.signal() }
            return staleStatus
        }
        let staleStatusGeneration = model.userscriptsStatusGeneration
        XCTAssertEqual(statusSlowStarted.wait(timeout: .now() + 3), .success)

        model.refreshUserscriptsDirectoryStatus { _ in freshStatus }
        let freshStatusGeneration = model.userscriptsStatusGeneration
        XCTAssertGreaterThan(freshStatusGeneration, staleStatusGeneration)
        try await waitUntil { model.userscriptsDirectoryStatus == freshStatus }

        releaseStatusSlow.signal()
        XCTAssertEqual(statusSlowFinished.wait(timeout: .now() + 3), .success)
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(model.userscriptsDirectoryStatus, freshStatus, "旧目录状态任务返回时绝不能覆写新结果")

        // 模拟旧任务越过 Task.isCancelled 检查后才回到主线程的极端竞态，代数校验必须拦截
        model.finishUserscriptsDirectoryStatusRefresh(status: staleStatus, generation: staleStatusGeneration)
        XCTAssertEqual(model.userscriptsDirectoryStatus, freshStatus, "过时代数的目录状态写回必须被拦截")

        // 2. 并发连点刷新脚本清单与配置：旧结果不得覆写新结果
        let staleScript = try XCTUnwrap(UserscriptParser.parse(
            content: "// ==UserScript==\n// @name Stale\n// ==/UserScript==\n",
            filename: "stale.user.js",
            fileURL: workspace.root.appendingPathComponent("stale.user.js")
        ))
        let freshScript = try XCTUnwrap(UserscriptParser.parse(
            content: "// ==UserScript==\n// @name Fresh\n// ==/UserScript==\n",
            filename: "fresh.user.js",
            fileURL: workspace.root.appendingPathComponent("fresh.user.js")
        ))
        let staleSettings = UserscriptsHostSettings(saveLocationPath: "/tmp/stale", disabledFilenames: ["stale.user.js"])
        let freshSettings = UserscriptsHostSettings(saveLocationPath: "/tmp/fresh", disabledFilenames: [])

        let stateSlowStarted = DispatchSemaphore(value: 0)
        let releaseStateSlow = DispatchSemaphore(value: 0)
        let stateSlowFinished = DispatchSemaphore(value: 0)

        model.refreshUserscriptsState { _ in
            stateSlowStarted.signal()
            _ = releaseStateSlow.wait(timeout: .now() + 5)
            defer { stateSlowFinished.signal() }
            return (staleSettings, [staleScript])
        }
        let staleStateGeneration = model.userscriptsStateGeneration
        XCTAssertEqual(stateSlowStarted.wait(timeout: .now() + 3), .success)

        model.refreshUserscriptsState { _ in (freshSettings, [freshScript]) }
        let freshStateGeneration = model.userscriptsStateGeneration
        XCTAssertGreaterThan(freshStateGeneration, staleStateGeneration)
        try await waitUntil {
            !model.isLoadingUserscripts
                && model.userscriptsList == [freshScript]
                && model.userscriptsSettings == freshSettings
        }

        releaseStateSlow.signal()
        XCTAssertEqual(stateSlowFinished.wait(timeout: .now() + 3), .success)
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(model.userscriptsList, [freshScript], "旧脚本列表任务返回时绝不能覆写新结果")
        XCTAssertEqual(model.userscriptsSettings, freshSettings, "旧宿主配置任务返回时绝不能覆写新结果")

        model.finishUserscriptsStateRefresh(settings: staleSettings, scripts: [staleScript], generation: staleStateGeneration)
        XCTAssertEqual(model.userscriptsList, [freshScript])
        XCTAssertEqual(model.userscriptsSettings, freshSettings)

        // 3. 卸载 Userscripts 后递增代数并清空状态，滞后的旧写回均被拦截
        model.removeExtension(imported)
        XCTAssertGreaterThan(model.userscriptsStatusGeneration, freshStatusGeneration)
        XCTAssertGreaterThan(model.userscriptsStateGeneration, freshStateGeneration)
        XCTAssertNil(model.userscriptsDirectoryStatus)
        XCTAssertTrue(model.userscriptsList.isEmpty)
        XCTAssertEqual(model.userscriptsSettings, UserscriptsHostSettings())

        model.finishUserscriptsDirectoryStatusRefresh(status: freshStatus, generation: freshStatusGeneration)
        model.finishUserscriptsStateRefresh(settings: freshSettings, scripts: [freshScript], generation: freshStateGeneration)
        XCTAssertNil(model.userscriptsDirectoryStatus, "卸载 Userscripts 后旧目录状态写回不得恢复状态")
        XCTAssertTrue(model.userscriptsList.isEmpty, "卸载 Userscripts 后旧脚本清单写回不得恢复列表")
        XCTAssertEqual(model.userscriptsSettings, UserscriptsHostSettings(), "卸载 Userscripts 后旧宿主配置写回不得恢复配置")
    }

    // MARK: - 第 2 轮审查缺陷回归：原子批量写盘与失败回读、单实例 UserscriptsNativeHost、规范化路径键与 O(E+D) 查找表

    func testAtomicBatchScopeAndCatchReloadMaintainsDiskConsistency() async throws {
        let workspace = try makeWorkspace()
        let p1 = Profile(name: "环境一", mode: .persistent)
        let p2 = Profile(name: "环境二", mode: .persistent)
        let p3 = Profile(name: "环境三", mode: .persistent)
        try workspace.profiles.insert(p1)
        try workspace.profiles.insert(p2)
        try workspace.profiles.insert(p3)

        let fixtures = workspace.root.appendingPathComponent("atomic-batch", isDirectory: true)
        let extDir = try makeUnpackedExtension(in: fixtures, folderName: "atomic-ext", name: "Atomic Ext", version: "1.0.0")
        let model = ManagerModel(workspace: workspace, extensionDiscovery: { [] })
        let rawImported = await model.importExtension(from: extDir)
        let imported = try XCTUnwrap(rawImported).record

        let scope = ExtensionsSyncNotification.workspaceScope(for: workspace.root)
        let notificationCount = AtomicCounter()
        let observer = DistributedNotificationCenter.default().addObserver(
            forName: ExtensionsSyncNotification.notificationName,
            object: scope,
            queue: nil
        ) { _ in
            notificationCount.increment()
        }
        defer { DistributedNotificationCenter.default().removeObserver(observer) }

        // 1. 批量为 3 个环境启用：原子单次写盘并仅发出 1 次同步通知
        model.setExtension(imported, enabled: true, for: [p1.id, p2.id, p3.id])
        try await waitUntil { notificationCount.value >= 1 }
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(notificationCount.value, 1, "批量开关多环境必须单次原子写盘，仅触发 1 次跨进程通知")
        XCTAssertTrue(model.isExtensionEnabled(imported, for: p1.id))
        XCTAssertTrue(model.isExtensionEnabled(imported, for: p2.id))
        XCTAssertTrue(model.isExtensionEnabled(imported, for: p3.id))

        // 2. 全局启用后在 2 个环境单独禁用，再原子清除全部禁用覆盖
        model.setExtensionGlobal(imported, enabled: true)
        model.setExtension(imported, enabled: false, for: [p1.id, p2.id])
        try await Task.sleep(nanoseconds: 60_000_000)
        let countBeforeClear = notificationCount.value
        model.clearDisabledProfileOverrides(for: imported)
        try await waitUntil { notificationCount.value >= countBeforeClear + 1 }
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(notificationCount.value, countBeforeClear + 1, "清除全部禁用覆盖必须单次原子写盘")
        XCTAssertEqual(model.extensionScopeState(imported, for: p1.id), .globalInherited)
        XCTAssertEqual(model.extensionScopeState(imported, for: p2.id), .globalInherited)

        // 3. 模拟外部进程先卸载扩展（UI 仍缓存旧记录），再执行批量开关：catch 必须报错并回读磁盘保持 UI 一致
        _ = try workspace.removeExtension(id: imported.id)
        XCTAssertEqual(model.extensions.count, 1, "外部删除后未重载前 UI 仍持有陈旧记录")
        model.message = nil
        model.setExtension(imported, enabled: false, for: [p1.id, p2.id])
        XCTAssertNotNil(model.message, "写入不存在的扩展应向用户提示失败")
        XCTAssertTrue(model.extensions.isEmpty, "catch 必须同步调用 reloadExtensions()，消除 UI 与磁盘脱节")
    }

    func testUserscriptsSingleHostReuseAsyncWriteAndCleanAllowlistSwitch() async throws {
        let workspace = try makeWorkspace()
        let p1 = Profile(name: "白名单测试环境", mode: .persistent)
        try workspace.profiles.insert(p1)

        let fixtures = workspace.root.appendingPathComponent("us-single-host", isDirectory: true)
        let usDir = try makeUnpackedExtension(in: fixtures, folderName: "userscripts", name: "Userscripts", version: "4.8.6")

        let model = ManagerModel(workspace: workspace, extensionDiscovery: { [] })
        let hostRef = model.userscriptsHost
        XCTAssertTrue(model.userscriptsHost === hostRef, "ManagerModel 必须全程复用单个 UserscriptsNativeHost 实例")

        let scriptsDir = try hostRef.currentScriptsDirectory()
        try """
        // ==UserScript==
        // @name Script One
        // @version 1.0.0
        // @match https://example.com/*
        // ==/UserScript==
        console.log('1');
        """.write(to: scriptsDir.appendingPathComponent("one.user.js"), atomically: true, encoding: .utf8)
        try """
        // ==UserScript==
        // @name Script Two
        // @version 1.0.0
        // @match https://example.com/*
        // ==/UserScript==
        console.log('2');
        """.write(to: scriptsDir.appendingPathComponent("two.user.js"), atomically: true, encoding: .utf8)

        let rawUS = await model.importExtension(from: usDir)
        _ = try XCTUnwrap(rawUS)
        model.loadUserscriptsStateIfNeeded()
        try await waitUntil { model.hasLoadedUserscriptsState && model.userscriptsList.count == 2 }

        // 全局禁用 two.user.js 并在 p1（继承全局模式）下反向覆写启用
        model.setGlobalUserscriptsScriptEnabled(false, filename: "two.user.js")
        model.setUserscriptsScriptEnabled(true, filename: "two.user.js", for: p1.id)
        await model.waitForPendingUserscriptsMutations()
        XCTAssertEqual(hostRef.profileConfig(for: p1.id).enabledFilenames, ["two.user.js"])

        // 切为 allowlistOnly 时必须干净清空先前 inheritGlobal 的反向覆写残留，不得误把 two.user.js 带入白名单
        model.setUserscriptsProfileMode(.allowlistOnly, for: p1.id)
        XCTAssertEqual(model.userscriptsProfileMode(for: p1.id), .allowlistOnly)
        XCTAssertEqual(model.effectiveUserscriptsCount(for: p1.id), 0)
        await model.waitForPendingUserscriptsMutations()

        let persistedConfig = hostRef.profileConfig(for: p1.id)
        XCTAssertEqual(persistedConfig.mode, .allowlistOnly)
        XCTAssertTrue(persistedConfig.enabledFilenames.isEmpty, "切入 allowlistOnly 不得残留 inheritGlobal 下的反向覆写")
        XCTAssertTrue(persistedConfig.disabledFilenames.isEmpty)

        // 更换脚本目录在后台写盘并更新目录状态
        let customDir = workspace.root.appendingPathComponent("custom-us-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: customDir, withIntermediateDirectories: true)
        model.setUserscriptsSaveLocation(customDir)
        await model.waitForPendingUserscriptsMutations()
        try await waitUntil {
            model.userscriptsDirectoryStatus?.directoryURL.resolvingSymlinksInPath().standardizedFileURL
                == customDir.resolvingSymlinksInPath().standardizedFileURL
        }
        XCTAssertEqual(model.userscriptsDirectoryStatus?.scriptCount, 0)
    }

    func testUpgradableLookupMatchesCoreLogicalIDIsolation() async throws {
        let workspace = try makeWorkspace()

        // 验证单次 O(E + D) 查找表与 Core logicalID 隔离语义一致
        let fixtures = workspace.root.appendingPathComponent("lookup-fixtures", isDirectory: true)
        let v1Dir = try makeUnpackedExtension(in: fixtures, folderName: "same-v1", name: "Shared Name", version: "1.0.0")
        let v2SameID = try makeUnpackedExtension(in: fixtures, folderName: "same-v2", name: "Shared Name", version: "2.0.0")
        let v3OtherID = try makeUnpackedExtension(in: fixtures, folderName: "other-v3", name: "Shared Name", version: "3.0.0")

        let discOtherID = DiscoveredLocalExtension(
            id: v3OtherID.path, name: "Shared Name", version: "3.0.0", manifestVersion: 3,
            description: "不同 logicalID 同名扩展", source: .safari, sourceDetail: "Safari · Other.app",
            resourceURL: v3OtherID, displayPath: "~/other-v3", iconURL: nil, requiresNativeHost: false,
            logicalID: "com.example.other"
        )
        let discSameID = DiscoveredLocalExtension(
            id: v2SameID.path, name: "Shared Name", version: "2.0.0", manifestVersion: 3,
            description: "同 logicalID 新版本", source: .safari, sourceDetail: "Safari · Same.app",
            resourceURL: v2SameID, displayPath: "~/same-v2", iconURL: nil, requiresNativeHost: false,
            logicalID: "com.example.same"
        )

        let model = ManagerModel(workspace: workspace, extensionDiscovery: { [discOtherID, discSameID] })
        let rawInstalled = await model.importExtension(from: v1Dir, logicalID: "com.example.same")
        let installed = try XCTUnwrap(rawInstalled).record
        model.discoverLocalExtensions(force: true)
        try await waitUntil { model.hasCompletedExtensionDiscovery && !model.isDiscoveringExtensions }

        let lookup = model.upgradableDiscoveredExtensionsByRecordID()
        XCTAssertEqual(lookup[installed.id], discSameID, "单次查找表必须精确命中同 logicalID 新版，绝不误配互异 logicalID 同名扩展")
    }

    func testStaleUserscriptsStateRefreshDoesNotOverwriteNewerSettingsMutation() async throws {
        let workspace = try makeWorkspace()
        let profile = Profile(name: "并发脚本环境", mode: .persistent)
        try workspace.profiles.insert(profile)

        let extDir = try makeUnpackedExtension(
            in: workspace.root.appendingPathComponent("ext-fixtures", isDirectory: true),
            folderName: "userscripts-ext",
            name: "Userscripts",
            version: "4.8.6"
        )
        let model = ManagerModel(workspace: workspace)
        let imported = await model.importExtension(from: extDir, enableFor: profile.id)
        XCTAssertNotNil(imported)

        let scriptsDir = try model.userscriptsHost.currentScriptsDirectory()
        try """
        // ==UserScript==
        // @name        Demo Script
        // @match       https://example.com/*
        // ==/UserScript==
        console.log('demo');
        """.write(to: scriptsDir.appendingPathComponent("demo.user.js"), atomically: true, encoding: .utf8)

        let startedSemaphore = DispatchSemaphore(value: 0)
        let releaseSemaphore = DispatchSemaphore(value: 0)
        let oldSettings = UserscriptsHostSettings()
        let parsedScripts = try model.userscriptsHost.loadAllScripts()

        // 1. 发起一次滞后的后台刷新，先读出旧的 inheritGlobal 设置后挂起等待。
        model.refreshUserscriptsState { _ in
            startedSemaphore.signal()
            _ = releaseSemaphore.wait(timeout: .now() + 5)
            return (oldSettings, parsedScripts)
        }
        XCTAssertEqual(startedSemaphore.wait(timeout: .now() + 2), .success)

        // 2. 在旧刷新尚未回主线程前，写入新的 allowlistOnly 模式并等待落盘完成。
        let mutationTask = model.setUserscriptsProfileMode(.allowlistOnly, for: profile.id)
        await mutationTask.value
        await model.waitForPendingUserscriptsMutations()
        XCTAssertEqual(model.userscriptsProfileMode(for: profile.id), .allowlistOnly)

        // 3. 放行旧刷新回到主线程：脚本清单应正常加载完成，但 userscriptsSettings 绝不能被倒退回 inheritGlobal。
        releaseSemaphore.signal()
        try await waitUntil { model.hasLoadedUserscriptsState && !model.isLoadingUserscripts }
        XCTAssertEqual(model.userscriptsList.count, 1)
        XCTAssertEqual(
            model.userscriptsProfileMode(for: profile.id),
            .allowlistOnly,
            "滞后返回的旧刷新快照不得倒退覆写已完成的新写盘设置"
        )

        // 4. 在途写盘期间启动的刷新（启动时 pendingUserscriptsMutationCount > 0）即使在写盘完成后才回主线程，也不得倒退覆写设置。
        let inFlightStarted = DispatchSemaphore(value: 0)
        let inFlightRelease = DispatchSemaphore(value: 0)
        model.setUserscriptsScriptEnabled(true, filename: "demo.user.js", for: profile.id)
        XCTAssertGreaterThan(model.pendingUserscriptsMutationCount, 0)
        model.refreshUserscriptsState { _ in
            inFlightStarted.signal()
            _ = inFlightRelease.wait(timeout: .now() + 5)
            return (oldSettings, parsedScripts)
        }
        XCTAssertEqual(inFlightStarted.wait(timeout: .now() + 2), .success)
        await model.waitForPendingUserscriptsMutations()
        XCTAssertEqual(model.pendingUserscriptsMutationCount, 0)
        XCTAssertTrue(model.userscriptsSettings.isScriptEnabled("demo.user.js", for: profile.id))

        inFlightRelease.signal()
        try await waitUntil { !model.isLoadingUserscripts }
        XCTAssertTrue(
            model.userscriptsSettings.isScriptEnabled("demo.user.js", for: profile.id),
            "在途写盘期间启动的滞后刷新不得在写盘完成后用旧快照回弹脚本开关"
        )
    }

    func testReinstallRejectsMismatchedNameAndUpgradableDeduplicatesHighestVersion() async throws {
        let workspace = try makeWorkspace()
        let fixtures = workspace.root.appendingPathComponent("ocr-fix-fixtures", isDirectory: true)
        let extA = try makeUnpackedExtension(in: fixtures, folderName: "ext-a-v1", name: "Alpha Ext", version: "1.0.0")
        let extB = try makeUnpackedExtension(in: fixtures, folderName: "ext-b-v2", name: "Beta Other", version: "2.0.0")
        let extASafari = try makeUnpackedExtension(in: fixtures, folderName: "ext-a-safari", name: "Alpha Ext", version: "1.2.0")
        let extAChrome = try makeUnpackedExtension(in: fixtures, folderName: "ext-a-chrome", name: "Alpha Ext", version: "1.5.0")

        let discSafari = DiscoveredLocalExtension(
            id: extASafari.path, name: "Alpha Ext", version: "1.2.0", manifestVersion: 3,
            description: "Safari 版本", source: .safari, sourceDetail: "Safari",
            resourceURL: extASafari, displayPath: "~/ext-a-safari", iconURL: nil, requiresNativeHost: false,
            logicalID: "com.example.alpha.safari"
        )
        let discChrome = DiscoveredLocalExtension(
            id: extAChrome.path, name: "Alpha Ext", version: "1.5.0", manifestVersion: 3,
            description: "Safari 更高版本", source: .safari, sourceDetail: "Safari · Newer.app",
            resourceURL: extAChrome, displayPath: "~/ext-a-chrome", iconURL: nil, requiresNativeHost: false,
            logicalID: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        )

        let model = ManagerModel(workspace: workspace, extensionDiscovery: { [discSafari, discChrome] })
        let rawInstalled = await model.importExtension(from: extA)
        let installed = try XCTUnwrap(rawInstalled).record

        // 1. 重装误选异名包 Beta Other 必须拒绝，且原记录 Alpha Ext 完好无损。
        model.message = nil
        let rejected = await model.reinstallExtension(installed, from: extB)
        XCTAssertNil(rejected, "异名扩展包不得覆写目标扩展")
        XCTAssertNotNil(model.message)
        XCTAssertEqual(try workspace.extensionRecords().count, 1)
        XCTAssertEqual(try workspace.extensionRecords().first?.name, "Alpha Ext")
        XCTAssertEqual(try workspace.extensionRecords().first?.version, "1.0.0")

        // 2. 多来源同时发现可升级时，按目标去重并择优最高版本 Chrome v1.5.0，批量升级仅执行 1 次不产生重复记录。
        model.discoverLocalExtensions(force: true)
        try await waitUntil { model.hasCompletedExtensionDiscovery && !model.isDiscoveringExtensions }
        XCTAssertEqual(model.upgradableDiscoveredExtensions.count, 1)
        XCTAssertEqual(model.upgradableDiscoveredExtensions.first?.version, "1.5.0")
        XCTAssertEqual(model.upgradableDiscoveredExtensionsByRecordID()[installed.id]?.version, "1.5.0")

        await model.upgradeAllDiscoveredExtensions()
        let recordsAfterUpgrade = try workspace.extensionRecords()
        XCTAssertEqual(recordsAfterUpgrade.count, 1, "批量升级不得把第二来源误新装成重复扩展")
        XCTAssertEqual(recordsAfterUpgrade.first?.version, "1.5.0")
    }

    func testExtensionsWorkspaceSelectionFallbackAndProfileDetailDraftPreservation() async throws {
        let workspace = try makeWorkspace()
        let fixtures = workspace.root.appendingPathComponent("ui-refine-fixtures", isDirectory: true)
        let ext1Dir = try makeUnpackedExtension(in: fixtures, folderName: "ext1", name: "First Ext", version: "1.0.0")
        let ext2Dir = try makeUnpackedExtension(in: fixtures, folderName: "ext2", name: "Second Ext", version: "1.0.0")

        let profile = Profile(name: "推特", mode: .persistent)
        try workspace.profiles.insert(profile)

        let model = ManagerModel(workspace: workspace, extensionDiscovery: { [] })
        let raw1 = await model.importExtension(from: ext1Dir)
        let imported1 = try XCTUnwrap(raw1).record
        let raw2 = await model.importExtension(from: ext2Dir)
        let imported2 = try XCTUnwrap(raw2).record

        // 1. 从环境扩展页点击「详情」直达扩展中心并精准选中目标扩展
        model.openExtensionsWorkspace(tab: .installed, selecting: imported2.id)
        XCTAssertEqual(model.selection, .extensions)
        XCTAssertEqual(model.extensionsWorkspaceTab, .installed)
        XCTAssertEqual(model.selectedExtensionID, imported2.id)

        // 2. 卸载当前选中的扩展后，selectedExtensionID 自动回退至剩余首项而非悬空 UUID
        model.removeExtension(imported2)
        XCTAssertEqual(model.selectedExtensionID, imported1.id)
        model.removeExtension(imported1)
        XCTAssertNil(model.selectedExtensionID)

        // 3. 切换详情页 4 分区标签不丢失未保存的多行备注草稿
        let editor = model.editor(for: profile)
        editor.values.notes = "第一行说明\n第二行测试"
        XCTAssertTrue(editor.hasChanges)
        XCTAssertEqual(model.editor(for: profile).values.notes, "第一行说明\n第二行测试")
        XCTAssertTrue(model.editor(for: profile).hasChanges)

        // 4. 校验经典三档系统外观（跟随系统 / 浅色 / 深色）语义令牌均可正常构建，
        // 且浅色模式下画布底色与纯白卡片保持明度分离（防止白底叠白卡失去层次）。
        for theme in ManagerColorTheme.allCases {
            for scheme in [ColorScheme.light, ColorScheme.dark] {
                let palette = theme.palette(for: scheme, active: true)
                let canvas = try XCTUnwrap(NSColor(palette.canvasBackground).usingColorSpace(.sRGB))
                let card = try XCTUnwrap(NSColor(palette.cardBackground).usingColorSpace(.sRGB))
                XCTAssertNotNil(NSColor(palette.accentSoftBackground).usingColorSpace(.sRGB))
                XCTAssertNotNil(NSColor(palette.floatingShadowColor).usingColorSpace(.sRGB))
                if scheme == .light && theme != .dark {
                    XCTAssertNotEqual(
                        String(format: "%.3f-%.3f-%.3f", canvas.redComponent, canvas.greenComponent, canvas.blueComponent),
                        String(format: "%.3f-%.3f-%.3f", card.redComponent, card.greenComponent, card.blueComponent),
                        "\(theme.rawValue) 浅色模式下画布底色与卡片背景不得完全相同"
                    )
                }
            }
        }
    }

    func testSetUserscriptsNativeStateDirectoryUpdatesSettingsAndNativeStateAtomically() async throws {
        let workspace = try makeWorkspace()
        let model = ManagerModel(workspace: workspace)
        let authDir = workspace.root.appendingPathComponent("authorized-native-\(UUID().uuidString)", isDirectory: true)
        let docsDir = authDir.appendingPathComponent("Data/Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)
        try #"{"disabled":["blocked.user.js"]}"#.write(
            to: docsDir.appendingPathComponent("manifest.json"),
            atomically: true,
            encoding: .utf8
        )

        // 即使未挂载跨进程通知观察者，授权原生目录完成后也必须立即在内存同步配置路径与原生禁用状态
        await model.setUserscriptsNativeStateDirectory(authDir).value
        XCTAssertEqual(model.userscriptsSettings.nativeStateDirectoryPath, authDir.standardizedFileURL.path)
        XCTAssertEqual(model.userscriptsNativeState.status, .synced)
        XCTAssertEqual(model.userscriptsNativeState.disabledFilenames, ["blocked.user.js"])
        XCTAssertFalse(model.isUserscriptEnabled("blocked.user.js", for: nil))
    }

    /// 验证统一渠道门控在正式版（非 prerelease）下彻底阻断 Beta 入口，在测试版（prerelease）下正常开放。
    func testBetaChannelGateBlocksNonPrereleaseAndEnablesPrerelease() throws {
        defer { AboutAndUpdateController.prereleaseOverrideForTesting = nil }
        let workspace = try makeWorkspace()
        let model = ManagerModel(workspace: workspace, extensionDiscovery: { [] })

        // 1. 正式版构建：所有 Beta 入口与开启路径均被拦截或安全回退至「已安装」分页
        AboutAndUpdateController.prereleaseOverrideForTesting = false
        XCTAssertFalse(AboutAndUpdateController.isPrereleaseBuild)

        model.openBetaMarketplaceTab()
        XCTAssertEqual(model.selection, .extensions)
        XCTAssertEqual(model.extensionsWorkspaceTab, .installed, "正式版调用 openBetaMarketplaceTab 必须安全回退至已安装分页")

        model.openExtensionsWorkspace(tab: .betaMarketplace)
        XCTAssertEqual(model.extensionsWorkspaceTab, .installed, "正式版禁止通过 openExtensionsWorkspace 切入 Beta 分页")

        model.requestEnableBetaMarketplace()
        XCTAssertFalse(model.showingBetaOptInAlert, "正式版不得弹出 Beta 启用告知窗")
        XCTAssertFalse(model.betaMarketplaceSettings.isEnabled)

        model.setBetaMarketplaceEnabled(true)
        XCTAssertFalse(model.betaMarketplaceSettings.isEnabled, "正式版禁止开启测试版外接市场")

        // 2. 测试版构建：正常直达外接市场分页并允许开启
        AboutAndUpdateController.prereleaseOverrideForTesting = true
        XCTAssertTrue(AboutAndUpdateController.isPrereleaseBuild)

        model.openBetaMarketplaceTab()
        XCTAssertEqual(model.selection, .extensions)
        XCTAssertEqual(model.extensionsWorkspaceTab, .betaMarketplace)

        model.requestEnableBetaMarketplace()
        XCTAssertTrue(model.showingBetaOptInAlert)
        model.confirmEnableBetaMarketplaceFromNotice()
        XCTAssertTrue(model.betaMarketplaceSettings.isEnabled)
        XCTAssertEqual(model.extensionsWorkspaceTab, .betaMarketplace)
    }
}
