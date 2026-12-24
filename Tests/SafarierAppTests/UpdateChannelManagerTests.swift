import Foundation
import XCTest
@testable import Safarier
@testable import SafarierCore

@MainActor
final class UpdateChannelManagerTests: XCTestCase {
    private func makeWorkspace() throws -> (SafarierWorkspace, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("safarier-update-channel-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (SafarierWorkspace(root: root), root)
    }

    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suite = "sh.safarier.tests.manager.updatechannel.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (defaults, suite)
    }

    /// 模拟用户快速切到 Beta 后又切回 Stable，晚返回的 Beta 结果不得覆盖 Stable 状态（S8）。
    func testRapidChannelSwitchDiscardsStaleCheckResult() async throws {
        let (workspace, root) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let betaRelease = ReleaseInfo(
            tagName: "v1.6.0-beta.2",
            name: "Safarier v1.6.0-beta.2",
            body: "Beta notes",
            htmlURL: UpdateChecker.allReleasesURL,
            isPrerelease: true
        )
        let stableRelease = ReleaseInfo(
            tagName: "v1.5.20",
            name: "Safarier v1.5.20",
            body: "",
            htmlURL: UpdateChecker.releasesURL,
            isPrerelease: false
        )

        let betaStarted = expectation(description: "beta check started")
        let gate = AsyncGate()

        let model = ManagerModel(
            workspace: workspace,
            credentials: InMemoryCredentialStore(),
            updateDefaults: defaults,
            updateChecker: { current, channel in
                if channel == .beta {
                    betaStarted.fulfill()
                    await gate.wait()
                    return .updateAvailable(current: current, latest: betaRelease)
                }
                return .upToDate(current: current, latest: stableRelease)
            }
        )

        model.setUpdateChannel(.beta, isBundledApp: true, currentVersion: "1.5.20")
        await fulfillment(of: [betaStarted], timeout: 2.0)

        model.setUpdateChannel(.stable, isBundledApp: true, currentVersion: "1.5.20")
        await gate.open()
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(model.updateChannel, .stable)
        XCTAssertNil(model.availableUpdate, "晚返回的旧 Beta 通道结果不得污染已切回的 Stable 状态")
    }

    /// 手动检查在途时切换通道，必须真正取消并丢弃旧手动检查回调、且同步关闭旧通道的更新说明弹窗（S8）。
    func testChannelSwitchCancelsInFlightManualCheckAndDismissesNotesSheet() async throws {
        let (workspace, root) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let betaRelease = ReleaseInfo(
            tagName: "v1.6.0-beta.2",
            name: "Beta 2",
            body: "notes",
            htmlURL: UpdateChecker.allReleasesURL,
            isPrerelease: true
        )
        UpdateChannel.save(.beta, to: defaults)

        let manualStarted = expectation(description: "manual check started")
        let gate = AsyncGate()
        var manualCallbackInvoked = false

        let model = ManagerModel(
            workspace: workspace,
            credentials: InMemoryCredentialStore(),
            updateDefaults: defaults,
            updateChecker: { current, channel in
                if channel == .beta {
                    manualStarted.fulfill()
                    await gate.wait()
                    return .updateAvailable(current: current, latest: betaRelease)
                }
                return .upToDate(current: current, latest: betaRelease)
            }
        )
        model.showingUpdateNotes = betaRelease

        model.checkForUpdatesManually(currentVersion: "1.5.20") { _, _ in
            manualCallbackInvoked = true
        }
        await fulfillment(of: [manualStarted], timeout: 2.0)

        // 在手动检查返回前切换回正式通道，再放开阻塞
        model.setUpdateChannel(.stable, isBundledApp: false, currentVersion: "1.5.20")
        await gate.open()
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertNil(model.showingUpdateNotes, "切换通道后必须关闭旧通道的更新说明弹窗")
        XCTAssertFalse(manualCallbackInvoked, "通道切换后在途的旧手动检查响应必须被丢弃，不得回调弹窗")
        XCTAssertNil(model.availableUpdate)
    }

    /// 正在安装更新时必须锁定通道切换与手动检查，且安装抛错后异步晚到的逃逸 `onProgress` 不得重新写脏 `updateStatusText`（S8）。
    func testInstallLocksChannelAndCheckAndGuardsEscapingProgressCallback() async throws {
        let (workspace, root) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let release = ReleaseInfo(
            tagName: "v1.6.0-beta.1",
            name: "Beta 1",
            body: "",
            htmlURL: UpdateChecker.allReleasesURL,
            isPrerelease: true
        )
        let installStarted = expectation(description: "install started")
        let gate = AsyncGate()
        let manualCheckerCalled = AsyncFlag()

        let model = ManagerModel(
            workspace: workspace,
            credentials: InMemoryCredentialStore(),
            updateDefaults: defaults,
            updateChecker: { current, _ in
                await manualCheckerCalled.mark()
                return .upToDate(current: current, latest: release)
            }
        )
        model.availableUpdate = release

        model.installUpdate(release) { _, _, onProgress in
            onProgress("正在下载 Safarier-v1.6.0-beta.1-macOS-arm64.zip…")
            installStarted.fulfill()
            await gate.wait()
            // 模拟抛错后异步晚到触发逃逸的 onProgress 回调
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 40_000_000)
                onProgress("晚到的过期进度文案")
            }
            throw AboutAndUpdateController.InstallError.checksumMismatch
        }
        await fulfillment(of: [installStarted], timeout: 2.0)

        // 安装期间尝试切换通道与触发手动检查均必须被锁定拒绝，且不得抹掉 availableUpdate 横幅
        XCTAssertTrue(model.isInstallingUpdate)
        model.setUpdateChannel(.beta, isBundledApp: false, currentVersion: "1.5.20")
        model.checkForUpdatesManually(currentVersion: "1.5.20") { _, _ in
            XCTFail("安装期间手动检查不得回调结果")
        }
        XCTAssertEqual(model.updateChannel, .stable)
        XCTAssertEqual(UpdateChannel.load(from: defaults), .stable)
        let called = await manualCheckerCalled.value
        XCTAssertFalse(called)
        XCTAssertEqual(model.availableUpdate, release)

        // 放开安装失败，等待逃逸回调延迟触发后，确认 updateStatusText 仍为 nil
        await gate.open()
        try await Task.sleep(nanoseconds: 140_000_000)

        XCTAssertFalse(model.isInstallingUpdate)
        XCTAssertNil(model.updateStatusText, "安装结束后晚到的逃逸进度回调不得重新写脏状态文案")
        XCTAssertEqual(model.message?.title, L10n.text("更新失败"))
    }

    /// 在途检查尚未返回时触发 `installUpdate`，必须立即取消在途检查，防止旧检查返回 `.upToDate` 抹掉安装进度横幅（S8）。
    func testInstallCancelsInFlightCheckSoUpToDateCannotHideBanner() async throws {
        let (workspace, root) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let release = ReleaseInfo(
            tagName: "v1.6.0-beta.1",
            name: "Beta 1",
            body: "",
            htmlURL: UpdateChecker.allReleasesURL,
            isPrerelease: true
        )
        let checkStarted = expectation(description: "check started")
        let installStarted = expectation(description: "install started")
        let checkGate = AsyncGate()
        let installGate = AsyncGate()

        let model = ManagerModel(
            workspace: workspace,
            credentials: InMemoryCredentialStore(),
            updateDefaults: defaults,
            updateChecker: { current, _ in
                checkStarted.fulfill()
                await checkGate.wait()
                return .upToDate(current: current, latest: release)
            }
        )
        model.availableUpdate = release
        model.checkForUpdatesManually(currentVersion: "1.5.20") { _, _ in
            XCTFail("被 installUpdate 取消的在途检查不得再回调")
        }
        await fulfillment(of: [checkStarted], timeout: 2.0)

        model.installUpdate(release) { _, _, _ in
            installStarted.fulfill()
            await installGate.wait()
        }
        await fulfillment(of: [installStarted], timeout: 2.0)

        // 放开旧检查返回 .upToDate，横幅对应的 availableUpdate 不得被清空
        await checkGate.open()
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(model.availableUpdate, release)

        await installGate.open()
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertFalse(model.isInstallingUpdate)
    }

    /// 运行测试版时切回正式版通道，不执行静默降级并给出明确提示（S8）。
    func testSwitchingFromBetaToStableWhileRunningPrereleaseShowsNonDowngradeNotice() async throws {
        let (workspace, root) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        UpdateChannel.save(.beta, to: defaults)

        let olderStable = ReleaseInfo(
            tagName: "v1.5.20",
            name: "v1.5.20",
            body: "",
            htmlURL: UpdateChecker.releasesURL,
            isPrerelease: false
        )
        let model = ManagerModel(
            workspace: workspace,
            credentials: InMemoryCredentialStore(),
            updateDefaults: defaults,
            updateChecker: { current, _ in
                try UpdateChecker.compare(currentVersion: current, latest: olderStable)
            }
        )
        XCTAssertEqual(model.updateChannel, .beta)

        model.setUpdateChannel(.stable, isBundledApp: true, currentVersion: "1.6.0-beta.2")
        try await Task.sleep(nanoseconds: 80_000_000)

        XCTAssertEqual(model.updateChannel, .stable)
        XCTAssertNil(model.availableUpdate, "旧正式版 v1.5.20 不得触发对 v1.6.0-beta.2 的降级横幅")
        XCTAssertEqual(model.message?.title, L10n.text("已切换回正式版更新通道"))
    }

    /// 更新文案模型应严格与 `requiresPreBetaConfigBackup` 同源：仅正式版→测试版提示自动备份，Beta→Beta 升级不虚假承诺备份。
    func testUpdateNoticeCopyAlignsWithBackupEligibility() {
        let beta2 = ReleaseInfo(
            tagName: "v1.6.0-beta.2",
            name: "Beta 2",
            body: "fix",
            htmlURL: UpdateChecker.allReleasesURL,
            isPrerelease: true
        )

        let fromStableBanner = UpdateNoticeCopy.banner(currentVersion: "1.5.20", release: beta2)
        XCTAssertTrue(fromStableBanner.showsPreviewBadge)
        XCTAssertEqual(fromStableBanner.subtitle, L10n.text("更新前会自动备份配置文件；稳定后将随正式版发布自动升级转正。"))
        XCTAssertEqual(
            UpdateNoticeCopy.notesCaption(currentVersion: "1.5.20", release: beta2),
            L10n.text("这是一个预发布测试版。首次切入测试版前会自动备份配置快照；正式版发布后将自动升级转正。")
        )
        XCTAssertEqual(
            UpdateNoticeCopy.alertAvailable(currentVersion: "1.5.20", release: beta2, notesSummary: "fix").detail,
            L10n.text("当前版本 v%@。首次切入测试版前会自动备份配置文件；稳定后将随正式版发布自动升级转正。\n\n%@", "1.5.20", "fix")
        )

        let fromBetaBanner = UpdateNoticeCopy.banner(currentVersion: "1.6.0-beta.1", release: beta2)
        XCTAssertTrue(fromBetaBanner.showsPreviewBadge)
        XCTAssertEqual(fromBetaBanner.subtitle, L10n.text("这是预发布测试版；稳定后将随正式版发布自动升级转正。"))
        XCTAssertEqual(
            UpdateNoticeCopy.notesCaption(currentVersion: "1.6.0-beta.1", release: beta2),
            L10n.text("这是预发布测试版；稳定后将随正式版发布自动升级转正。")
        )
        XCTAssertEqual(
            UpdateNoticeCopy.alertAvailable(currentVersion: "1.6.0-beta.1", release: beta2, notesSummary: "fix").detail,
            L10n.text("当前版本 v%@。稳定后将随正式版发布自动升级转正。\n\n%@", "1.6.0-beta.1", "fix")
        )
    }

    /// 首次切入测试版前备份失败时，必须抛出 `InstallError.backupFailed` 中止安装流程（S9）。
    func testPerformPreBetaBackupThrowsBackupFailedWhenBackupDirectoryIsBlocked() throws {
        let (workspace, root) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }

        try Data("{\"version\":1,\"records\":[]}".utf8).write(to: root.appendingPathComponent("profiles.json"))
        // 把 backups 路径占成一个普通文件，制造真实 I/O 失败
        try Data("blocker".utf8).write(to: workspace.preBetaBackupsDirectory)

        let betaRelease = ReleaseInfo(
            tagName: "v1.6.0-beta.1",
            name: "Beta 1",
            body: "",
            htmlURL: UpdateChecker.allReleasesURL,
            isPrerelease: true
        )
        XCTAssertThrowsError(
            try AboutAndUpdateController.performPreBetaBackupIfNeeded(
                currentVersion: "1.5.20",
                targetRelease: betaRelease,
                workspace: workspace
            )
        ) { error in
            guard case AboutAndUpdateController.InstallError.backupFailed = error else {
                return XCTFail("预期 InstallError.backupFailed，实际为：\(error)")
            }
        }
    }

    /// 只读安装目录预检必须直接拒绝并抛出 targetNotWritable（S9）。
    func testEnsureTargetParentWritableRejectsReadOnlyDirectory() throws {
        let readOnlyParent = FileManager.default.temporaryDirectory
            .appendingPathComponent("safarier-readonly-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: readOnlyParent, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: readOnlyParent.path)
            try? FileManager.default.removeItem(at: readOnlyParent)
        }

        let appURL = readOnlyParent.appendingPathComponent("Safarier.app", isDirectory: true)
        XCTAssertNoThrow(try AboutAndUpdateController.ensureTargetParentWritable(appURL))

        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: readOnlyParent.path)
        XCTAssertThrowsError(try AboutAndUpdateController.ensureTargetParentWritable(appURL)) { error in
            XCTAssertEqual(error as? AboutAndUpdateController.InstallError, .targetNotWritable(readOnlyParent.path))
        }
    }

    /// 原生 AppKit 二级菜单「更新通道」应正确反映勾选状态与安装中禁用态。
    func testUpdateChannelNativeSubmenuReflectsSelectionAndInstallLock() {
        let betaMenu = UpdateChannelMenuController.makeSubmenu(selected: .beta, isInstalling: false)
        XCTAssertEqual(betaMenu.items.count, 2)
        XCTAssertEqual(betaMenu.items[0].state, .off)
        XCTAssertEqual(betaMenu.items[1].state, .on)
        XCTAssertTrue(betaMenu.items.allSatisfy(\.isEnabled))

        let lockedMenu = UpdateChannelMenuController.makeSubmenu(selected: .stable, isInstalling: true)
        XCTAssertEqual(lockedMenu.items[0].state, .on)
        XCTAssertEqual(lockedMenu.items[1].state, .off)
        XCTAssertTrue(lockedMenu.items.allSatisfy { !$0.isEnabled })
    }

    /// `AppMenuSubmenuInjector` 在中文系统「服务」菜单下应通过 `servicesMenu` 引用精准定位，且同 id 覆盖注册立即生效。
    func testAppMenuSubmenuInjectorSupportsLocalizedServicesMenuAndOverrideRegistration() {
        let appMenu = NSMenu(title: "Safarier")
        appMenu.addItem(NSMenuItem(title: "关于 Safarier", action: nil, keyEquivalent: ""))
        appMenu.addItem(NSMenuItem(title: "检查更新…", action: nil, keyEquivalent: ""))
        appMenu.addItem(.separator())
        let servicesMenu = NSMenu(title: "服务")
        let servicesItem = NSMenuItem(title: "服务", action: nil, keyEquivalent: "")
        servicesItem.submenu = servicesMenu
        appMenu.addItem(servicesItem)
        appMenu.addItem(NSMenuItem(title: "隐藏 Safarier", action: nil, keyEquivalent: ""))
        appMenu.addItem(NSMenuItem(title: "退出 Safarier", action: nil, keyEquivalent: ""))

        let injector = AppMenuSubmenuInjector(environment: .init(
            appMenu: { nil },
            servicesMenu: { nil },
            notificationCenter: NotificationCenter(),
            retryDelays: [],
            scheduleRetry: { _, _ in }
        ))
        injector.register(
            AppMenuSubmenuInjector.Entry(
                id: "lang",
                title: "语言",
                anchor: .beforeServices,
                autoenablesItems: true,
                delegate: nil
            )
        )
        injector.ensureAllInstalled(in: appMenu, servicesMenu: servicesMenu)

        let langIndex = appMenu.items.firstIndex(where: { $0.title == "语言" })
        let servicesIndex = appMenu.items.firstIndex(where: { $0.submenu === servicesMenu })
        XCTAssertNotNil(langIndex)
        XCTAssertNotNil(servicesIndex)
        XCTAssertLessThan(langIndex!, servicesIndex!, "中文系统下应插入在「服务」菜单之前，而非最底「退出」上方")

        // 覆盖同 id 注册新标题时，必须移除旧项并立即生效新标题
        injector.register(
            AppMenuSubmenuInjector.Entry(
                id: "lang",
                title: "界面语言",
                anchor: .beforeServices,
                autoenablesItems: true,
                delegate: nil
            )
        )
        injector.ensureAllInstalled(in: appMenu, servicesMenu: servicesMenu)
        XCTAssertNil(appMenu.items.first(where: { $0.title == "语言" }))
        XCTAssertNotNil(appMenu.items.first(where: { $0.title == "界面语言" }))
    }

    /// 纯后台冷启动无任何 AppKit 事件流（不发送 `didUpdateNotification`）时，
    /// 即使首次注册时主菜单尚未就绪，也应通过主动幂等注入与主队列重试自动落地「更新通道」「语言」菜单，
    /// 且随后触发 `didUpdateNotification` 或重复 `install()` 仍严格幂等不重复。
    func testAppMenuSubmenuInjectorColdStartInstallsWithoutDidUpdateNotificationAndStaysIdempotent() throws {
        let center = NotificationCenter()
        var currentAppMenu: NSMenu? = nil
        var currentServicesMenu: NSMenu? = nil
        var scheduledRetries: [@MainActor () -> Void] = []

        let injector = AppMenuSubmenuInjector(environment: .init(
            appMenu: { currentAppMenu },
            servicesMenu: { currentServicesMenu },
            notificationCenter: center,
            retryDelays: [0, 0.02, 0.05],
            scheduleRetry: { _, action in
                scheduledRetries.append(action)
            }
        ))

        injector.register(
            AppMenuSubmenuInjector.Entry(
                id: "language",
                title: "语言",
                anchor: .beforeServices,
                autoenablesItems: true,
                delegate: nil
            )
        )
        injector.register(
            AppMenuSubmenuInjector.Entry(
                id: "update-channel",
                title: "更新通道",
                anchor: .afterItemTitle("检查更新…"),
                autoenablesItems: false,
                delegate: nil
            )
        )

        // 首次注册时主菜单尚未建好：必须已挂起一步异步重试而非静默放弃。
        XCTAssertEqual(scheduledRetries.count, 1)

        // 第一拍重试时主菜单仅为空壳，尚未填充条目：继续排队下一拍重试。
        let appMenu = NSMenu(title: "Safarier")
        currentAppMenu = appMenu
        scheduledRetries.removeFirst()()
        XCTAssertTrue(appMenu.items.isEmpty, "主菜单为空壳时尚未就绪，不应提前注入错位")
        XCTAssertEqual(scheduledRetries.count, 1)

        // 第二拍重试前 SwiftUI 完成主菜单建构（全程未发出 didUpdateNotification）。
        appMenu.addItem(NSMenuItem(title: "关于 Safarier", action: nil, keyEquivalent: ""))
        appMenu.addItem(NSMenuItem(title: "检查更新…", action: nil, keyEquivalent: ""))
        appMenu.addItem(.separator())
        let servicesMenu = NSMenu(title: "服务")
        let servicesItem = NSMenuItem(title: "服务", action: nil, keyEquivalent: "")
        servicesItem.submenu = servicesMenu
        appMenu.addItem(servicesItem)
        appMenu.addItem(NSMenuItem(title: "退出 Safarier", action: nil, keyEquivalent: ""))
        currentServicesMenu = servicesMenu

        scheduledRetries.removeFirst()()

        // 无需任何 AppKit 通知，两项二级菜单已精准落地，且不再继续排队重试。
        XCTAssertTrue(scheduledRetries.isEmpty, "全部菜单落地后应立即停止后续重试")
        let channelItems = appMenu.items.filter { $0.title == "更新通道" }
        let languageItems = appMenu.items.filter { $0.title == "语言" }
        XCTAssertEqual(channelItems.count, 1)
        XCTAssertEqual(languageItems.count, 1)

        let checkUpdateIndex = try XCTUnwrap(appMenu.items.firstIndex(where: { $0.title == "检查更新…" }))
        let channelIndex = try XCTUnwrap(appMenu.items.firstIndex(where: { $0.title == "更新通道" }))
        let languageIndex = try XCTUnwrap(appMenu.items.firstIndex(where: { $0.title == "语言" }))
        let servicesIndex = try XCTUnwrap(appMenu.items.firstIndex(where: { $0.submenu === servicesMenu }))
        XCTAssertEqual(channelIndex, checkUpdateIndex + 1, "「更新通道」应紧随「检查更新…」之后")
        XCTAssertLessThan(languageIndex, servicesIndex, "「语言」应位于「服务」之前")

        let originalChannelItem = channelItems[0]
        let originalLanguageItem = languageItems[0]

        // 随后多次调用 install() 并发送 NSApplication.didUpdateNotification：严格幂等、不重复、不重建已有项。
        injector.install()
        injector.ensureAllInstalled()
        center.post(name: NSApplication.didUpdateNotification, object: nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(appMenu.items.filter { $0.title == "更新通道" }.count, 1)
        XCTAssertEqual(appMenu.items.filter { $0.title == "语言" }.count, 1)
        XCTAssertTrue(appMenu.items.first(where: { $0.title == "更新通道" }) === originalChannelItem)
        XCTAssertTrue(appMenu.items.first(where: { $0.title == "语言" }) === originalLanguageItem)
    }

    /// 主菜单在启动注入瞬间已经就绪时，应同步直接完成注入，无需等待通知或异步重试。
    func testAppMenuSubmenuInjectorInstallsSynchronouslyWhenMenuIsAlreadyReady() {
        let appMenu = NSMenu(title: "Safarier")
        appMenu.addItem(NSMenuItem(title: "关于 Safarier", action: nil, keyEquivalent: ""))
        appMenu.addItem(NSMenuItem(title: "检查更新…", action: nil, keyEquivalent: ""))
        let servicesMenu = NSMenu(title: "Services")
        let servicesItem = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        servicesItem.submenu = servicesMenu
        appMenu.addItem(servicesItem)

        var retryCount = 0
        let injector = AppMenuSubmenuInjector(environment: .init(
            appMenu: { appMenu },
            servicesMenu: { servicesMenu },
            notificationCenter: NotificationCenter(),
            retryDelays: [0, 0.02],
            scheduleRetry: { _, _ in retryCount += 1 }
        ))

        injector.register(
            AppMenuSubmenuInjector.Entry(
                id: "update-channel",
                title: "更新通道",
                anchor: .afterItemTitle("检查更新…"),
                autoenablesItems: false,
                delegate: nil
            )
        )
        injector.register(
            AppMenuSubmenuInjector.Entry(
                id: "language",
                title: "语言",
                anchor: .beforeServices,
                autoenablesItems: true,
                delegate: nil
            )
        )

        XCTAssertEqual(retryCount, 0, "主菜单已就绪时应立即同步注入，不产生多余重试")
        XCTAssertEqual(appMenu.items.filter { $0.title == "更新通道" }.count, 1)
        XCTAssertEqual(appMenu.items.filter { $0.title == "语言" }.count, 1)
    }
}

private actor AsyncFlag {
    private(set) var value = false
    func mark() { value = true }
}

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }
}
