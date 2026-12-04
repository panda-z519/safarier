import Foundation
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
            source: .chrome,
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
            source: .arc,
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

        // 从详情页「扩展」分区快捷直达「发现本机扩展」分页，再切到「已安装」，返回仍恢复 p2 且保留「扩展」分区
        XCTAssertEqual(model.detailTab(for: p2.id), .general)
        model.setDetailTab(.extensions, for: p2.id)
        XCTAssertEqual(model.detailTab(for: p2.id), .extensions)

        model.openExtensionsWorkspace(tab: .discover)
        XCTAssertEqual(model.selection, .extensions)
        XCTAssertEqual(model.extensionsWorkspaceTab, .discover)

        model.openExtensionsWorkspace(tab: .installed)
        XCTAssertEqual(model.selection, .extensions)
        XCTAssertEqual(model.extensionsWorkspaceTab, .installed)

        model.toggleExtensionsWorkspace()
        XCTAssertEqual(model.selection, .profile(p2.id))
        XCTAssertEqual(model.detailTab(for: p2.id), .extensions, "从扩展工作台返回后应保留离开前的详情分区，不能重置为常规与网络")

        // 若上次选中的环境被删除，返回时回退到剩余首个环境并清理已删除环境的分区缓存
        model.openExtensionsWorkspace(tab: .discover)
        try workspace.profiles.delete(id: p2.id)
        model.reload()
        XCTAssertNil(model.profileDetailTabs[p2.id], "删除环境后应清理其详情分区缓存")
        model.toggleExtensionsWorkspace()
        XCTAssertEqual(model.selection, .profile(p1.id))
        XCTAssertEqual(model.detailTab(for: p1.id), .general)
    }

    // MARK: - 全局启用、单环境覆盖禁用与一键导入去重

    func testGlobalScopeOverridesEffectiveCountAndDiscoveredImportDeduplication() throws {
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
            source: .chrome,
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
        model.importDiscoveredExtension(alphaDiscovered)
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
        model.importDiscoveredExtension(betaDiscovered, enableFor: p1.id)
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
        XCTAssertEqual(ProfileDetailTab.allCases, [.general, .environment, .privacy, .extensions])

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
        XCTAssertEqual(AboutAndUpdateController.fallbackVersion, "1.5.13")
        XCTAssertFalse(AboutAndUpdateController.isBundledApp, "单元测试运行态不是 .app bundle")

        let workspace = SafarierWorkspace(root: FileManager.default.temporaryDirectory.appendingPathComponent("safarier-update-\(UUID().uuidString)", isDirectory: true))
        let model = ManagerModel(workspace: workspace, extensionDiscovery: { [] })
        model.checkForUpdateOnLaunch(isBundledApp: false)
        XCTAssertNil(model.availableUpdate, "非 .app 开发态运行启动检查不得弹出更新横幅")
    }

    func testDiscoveredInstallStatesAndInPlaceUpgradePreserveScope() throws {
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
            description: "v1", source: .chrome, sourceDetail: "Google Chrome · Default",
            resourceURL: v1Dir, displayPath: "~/v1", iconURL: nil, requiresNativeHost: false,
            logicalID: logicalID
        )
        let itemV2 = DiscoveredLocalExtension(
            id: v2Dir.path, name: "Shield Pro", version: "1.2.0", manifestVersion: 3,
            description: "v2", source: .edge, sourceDetail: "Microsoft Edge · Default",
            resourceURL: v2Dir, displayPath: "~/v2", iconURL: nil, requiresNativeHost: false,
            logicalID: logicalID, additionalSources: ["Google Chrome · Profile 1"]
        )
        let itemOlder = DiscoveredLocalExtension(
            id: oldDir.path, name: "shield pro", version: "0.9.0", manifestVersion: 3,
            description: "old", source: .brave, sourceDetail: "Brave · Default",
            resourceURL: oldDir, displayPath: "~/old", iconURL: nil, requiresNativeHost: false,
            logicalID: nil
        )

        let model = ManagerModel(workspace: workspace, extensionDiscovery: { [itemV1] })
        XCTAssertEqual(model.installState(for: itemV1), .notInstalled)

        // 1. 导入 v1 并设为全局启用 + p1 单独禁用覆盖
        let installResult = try XCTUnwrap(model.importDiscoveredExtension(itemV1))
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
        let upgradeResult = try XCTUnwrap(model.importDiscoveredExtension(itemV2))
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

        let imported = try XCTUnwrap(model.importExtension(from: usDir))
        try await waitUntil { model.userscriptsDirectoryStatus != nil }

        // 模拟图标缓存已写入并随 removeExtension 统一失效
        _ = await ExtensionIconCache.shared.thumbnail(
            forInstalledExtension: imported.record.id,
            resourceRoot: workspace.extensionResourceURL(for: imported.record.id)
        )
        model.removeExtension(imported.record)
        XCTAssertNil(model.userscriptsDirectoryStatus, "卸载 Userscripts 后 reloadExtensions 应自动清空目录状态")
    }
}
