import XCTest
import AppKit
import SafarierCore
@testable import Safarier

/// 关闭窗口 / 退出前的确认：`shouldConfirmBeforeClose` 的规则、确认框文字和按钮、「不再询问」和「关闭窗口前询问」开关，
/// 以及 ⌘W / 红叉 / ⇧⌘W / ⌘Q 各条路径。代码直接调 window.close() 不经过确认（Agent、测试用）。
@MainActor
final class CloseConfirmationTests: XCTestCase {
    private var environment: TestBrowserEnvironment!

    override func setUp() async throws {
        environment = try TestBrowserEnvironment()
    }

    override func tearDown() async throws {
        environment.tearDown()
        environment = nil
    }

    private func url(_ text: String) -> URL { URL(string: text)! }

    // MARK: - 规则

    func testShouldConfirmBeforeCloseRules() {
        func ask(_ enabled: Bool = true, tabs: Int, browsing: Bool, last: Bool) -> Bool {
            BrowserSession.shouldConfirmBeforeClose(enabled: enabled, tabCount: tabs, browsingPage: browsing, closesEnvironment: last)
        }
        XCTAssertTrue(ask(tabs: 1, browsing: false, last: true), "关掉环境的最后一个窗口（或 ⌘Q）：就算是空白起始页也问")
        XCTAssertTrue(ask(tabs: 3, browsing: false, last: false), "多标签窗口")
        XCTAssertTrue(ask(tabs: 1, browsing: true, last: false), "正在浏览网页的窗口")
        XCTAssertFalse(ask(tabs: 1, browsing: false, last: false), "环境还有别的窗口时，关一个空白起始页窗口不问")
        XCTAssertFalse(ask(false, tabs: 5, browsing: true, last: true), "关掉「关闭窗口前询问」后一律不问")
        XCTAssertFalse(ask(tabs: 0, browsing: false, last: true), "没有标签可关")
    }

    func testConfirmationTextForPersistentAndPrivateEnvironments() {
        let persistent = BrowserSession.closeConfirmationText(profileName: "工作", isPrivate: false, tabCount: 3, closesEnvironment: true)
        XCTAssertEqual(persistent.message, "确认关闭环境「工作」的浏览窗口吗？")
        XCTAssertEqual(persistent.informative, "当前共有 3 个打开的标签页。\n已自动保存当前打开的标签页与登录状态，下次可在「历史记录」中一键恢复。")

        let privateText = BrowserSession.closeConfirmationText(profileName: "无痕", isPrivate: true, tabCount: 1, closesEnvironment: true)
        XCTAssertEqual(privateText.message, "确认关闭环境「无痕」的浏览窗口吗？")
        XCTAssertEqual(privateText.informative, "这是临时无痕环境，关闭后所有网站数据将立即销毁。", "单标签不提标签数")

        // 环境还有别的窗口时不说「数据销毁」「已保存会话」这类只在环境关闭时才成立的话。
        let otherWindowPrivate = BrowserSession.closeConfirmationText(profileName: "无痕", isPrivate: true, tabCount: 2, closesEnvironment: false).informative
        XCTAssertFalse(otherWindowPrivate.contains("立即销毁"))
        XCTAssertTrue(otherWindowPrivate.hasPrefix("当前共有 2 个打开的标签页。"))
        XCTAssertFalse(BrowserSession.closeConfirmationText(profileName: "工作", isPrivate: false, tabCount: 2, closesEnvironment: false).informative.contains("已自动保存"))
    }

    func testAlertButtonsKeysAndSuppression() throws {
        let session = try environment.makeSession(mode: .persistent, name: "工作")
        let alert = session.makeCloseConfirmationAlert(tabCount: 2, closesEnvironment: true)
        XCTAssertEqual(alert.messageText, "确认关闭环境「工作」的浏览窗口吗？")
        XCTAssertEqual(alert.buttons.map(\.title), ["关闭", "取消"])
        XCTAssertEqual(alert.buttons[0].keyEquivalent, "\r", "「关闭」是默认按钮（回车）")
        XCTAssertEqual(alert.buttons[1].keyEquivalent, "\u{1b}", "「取消」接 Esc")
        XCTAssertTrue(alert.showsSuppressionButton)
        XCTAssertEqual(alert.suppressionButton?.title, "不再询问（直接关闭）")

        XCTAssertTrue(session.confirmsBeforeClose, "默认开启")
        alert.suppressionButton?.state = .on
        XCTAssertFalse(session.acceptCloseConfirmation(alert, response: .alertSecondButtonReturn), "取消不关")
        XCTAssertTrue(session.confirmsBeforeClose, "取消时不采用「不再询问」")
        XCTAssertTrue(session.acceptCloseConfirmation(alert, response: .alertFirstButtonReturn))
        XCTAssertFalse(session.confirmsBeforeClose, "勾了「不再询问」再关闭：之后直接关")
        XCTAssertEqual(environment.preferences.object(forKey: BrowserSession.confirmBeforeCloseKey) as? Bool, false, "存进偏好")
    }

    func testMenuToggleDefaultsOnAndFlips() throws {
        let fileMenu = try XCTUnwrap(BrowserMenu.make().items.first { $0.title == "文件" }?.submenu)
        let menuItem = try XCTUnwrap(fileMenu.items.first { $0.action == #selector(BrowserActions.toggleConfirmBeforeClose(_:)) })
        XCTAssertEqual(menuItem.title, "关闭窗口前询问")

        let session = try environment.makeSession(mode: .persistent)
        let controller = session.openWindow(url: nil)
        XCTAssertTrue(controller.validateMenuItem(menuItem))
        XCTAssertEqual(menuItem.state, .on)
        controller.toggleConfirmBeforeClose(menuItem)
        _ = controller.validateMenuItem(menuItem)
        XCTAssertEqual(menuItem.state, .off)
        XCTAssertFalse(session.confirmsBeforeClose)
        session.toggleConfirmBeforeClose(nil)
        XCTAssertTrue(session.confirmsBeforeClose)
    }

    // MARK: - ⌘W / 标签栏 ×

    func testClosingOneTabOfSeveralNeverAsks() throws {
        let session = try environment.makeSession(mode: .persistent)
        let host = session.openWindow(url: nil)
        TestBrowserEnvironment.load(host, url: url("https://tab.example.invalid/"), title: "Tab")
        let middle = session.openTab(in: host, url: nil)
        _ = session.openTab(in: host, url: nil)
        XCTAssertTrue(middle.windowShouldClose(middle.window), "多标签窗口里只关一个标签，不问")
        XCTAssertNil(middle.window.attachedSheet)

        middle.closeTab(nil)
        TestBrowserEnvironment.spin()
        XCTAssertEqual(session.openControllers.count, 2)
    }

    func testClosingLastWindowAsksAndOnlyClosesAfterConfirming() throws {
        let session = try environment.makeSession(mode: .persistent, name: "工作")
        let controller = session.openWindow(url: nil)
        let page = url("https://last.example.invalid/")
        TestBrowserEnvironment.load(controller, url: page, title: "Last")

        XCTAssertFalse(controller.windowShouldClose(controller.window), "⌘W 关最后一个窗口：先确认")
        var alert = try XCTUnwrap(controller.closeConfirmation)
        XCTAssertTrue(controller.window.attachedSheet === alert.window, "确认框是窗口上的 sheet")
        XCTAssertEqual(alert.informativeText, "已自动保存当前打开的标签页与登录状态，下次可在「历史记录」中一键恢复。")
        XCTAssertFalse(controller.windowShouldClose(controller.window), "已经在问时不重复弹")

        controller.window.endSheet(alert.window, returnCode: .alertSecondButtonReturn)
        TestBrowserEnvironment.spin()
        XCTAssertEqual(session.openControllers.count, 1, "取消：窗口还在")
        XCTAssertTrue(controller.window.isVisible)
        XCTAssertEqual(session.history.lastSessionTabURLs, [], "没关就不记上次会话")

        controller.closeTab(nil)
        alert = try XCTUnwrap(controller.closeConfirmation)
        controller.window.endSheet(alert.window, returnCode: .alertFirstButtonReturn)
        TestBrowserEnvironment.spin()
        XCTAssertTrue(session.openControllers.isEmpty, "确认后关掉")
        XCTAssertEqual(session.history.lastSessionTabURLs, [page], "关掉环境的最后一个窗口时记下上次会话")
    }

    /// 红叉、⌘W 在 AppKit 里是同一个关闭动作：按触发事件落在哪里分辨。
    func testCloseButtonClickIsRecognizedFromTheTriggeringEvent() throws {
        let session = try environment.makeSession(mode: .persistent)
        let controller = session.openWindow(url: nil)
        let window = controller.window
        let button = try XCTUnwrap(window.standardWindowButton(.closeButton))
        let center = try XCTUnwrap(button.superview).convert(NSPoint(x: button.frame.midX, y: button.frame.midY), to: nil)
        func mouse(_ type: NSEvent.EventType, at point: NSPoint, window number: Int) -> NSEvent? {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: number, context: nil,
                               eventNumber: 0, clickCount: 1, pressure: 1)
        }
        XCTAssertTrue(BrowserWindowController.isCloseButtonClick(mouse(.leftMouseUp, at: center, window: window.windowNumber), in: window))
        XCTAssertFalse(BrowserWindowController.isCloseButtonClick(mouse(.leftMouseUp, at: NSPoint(x: 300, y: 200), window: window.windowNumber), in: window),
                       "点在别处（标签栏上的 × 等）")
        XCTAssertFalse(BrowserWindowController.isCloseButtonClick(mouse(.leftMouseUp, at: center, window: window.windowNumber + 999), in: window), "别的窗口")
        let commandW = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber,
                                        context: nil, characters: "w", charactersIgnoringModifiers: "w", isARepeat: false, keyCode: 13)
        XCTAssertFalse(BrowserWindowController.isCloseButtonClick(commandW, in: window), "⌘W")
        XCTAssertFalse(BrowserWindowController.isCloseButtonClick(nil, in: window))
    }

    func testRedCloseButtonClosesWholeWindowLikeSafari() throws {
        let session = try environment.makeSession(mode: .ephemeral, name: "无痕")
        let other = session.openWindow(url: nil)
        let host = session.openWindow(url: nil)
        _ = session.openTab(in: host, url: nil)
        let selected = session.openTab(in: host, url: nil)
        XCTAssertEqual(host.tabs.count, 3)

        XCTAssertFalse(selected.shouldClose(fromCloseButton: true), "红叉：由控制器自己关整个窗口")
        let alert = try XCTUnwrap(selected.closeConfirmation, "关多标签窗口：先确认")
        XCTAssertEqual(alert.informativeText, "当前共有 3 个打开的标签页。\n环境的其他窗口还开着，网站数据保留到环境关闭为止。")
        selected.window.endSheet(alert.window, returnCode: .alertFirstButtonReturn)
        TestBrowserEnvironment.spin()
        XCTAssertEqual(session.openControllers.count, 1, "红叉关掉整个窗口（所有标签），不只当前标签")
        XCTAssertTrue(session.openControllers.first === other)

        // 剩下这个是空白起始页但已经是最后一个窗口：照样问，说明是无痕环境。
        XCTAssertFalse(other.shouldClose(fromCloseButton: true))
        XCTAssertEqual(other.closeConfirmation?.informativeText, "这是临时无痕环境，关闭后所有网站数据将立即销毁。")
    }

    func testBlankWindowWithOtherWindowsOpenClosesWithoutAsking() throws {
        let session = try environment.makeSession(mode: .persistent)
        _ = session.openWindow(url: nil)
        let blank = session.openWindow(url: nil)
        XCTAssertTrue(blank.windowShouldClose(blank.window))
        blank.requestCloseWindow()
        TestBrowserEnvironment.spin()
        XCTAssertNil(blank.closeConfirmation)
        XCTAssertEqual(session.openControllers.count, 1)
    }

    func testTurningConfirmationOffClosesImmediately() throws {
        let session = try environment.makeSession(mode: .persistent)
        session.confirmsBeforeClose = false
        let host = session.openWindow(url: nil)
        let page = url("https://off.example.invalid/")
        TestBrowserEnvironment.load(host, url: page, title: "Off")
        _ = session.openTab(in: host, url: nil)
        host.requestCloseWindow()
        TestBrowserEnvironment.spin()
        XCTAssertNil(host.closeConfirmation)
        XCTAssertTrue(session.openControllers.isEmpty)
        XCTAssertEqual(session.history.lastSessionTabURLs, [page], "不问也照样记下上次会话")
    }

    func testProgrammaticCloseNeverAsks() throws {
        let session = try environment.makeSession(mode: .persistent)
        let controller = session.openWindow(url: nil)
        TestBrowserEnvironment.load(controller, url: url("https://agent.example.invalid/"), title: "Agent")
        controller.window.close()
        TestBrowserEnvironment.spin()
        XCTAssertNil(controller.closeConfirmation, "Agent / 测试直接 close() 不弹确认")
        XCTAssertTrue(session.openControllers.isEmpty)
    }

    // MARK: - ⌘Q

    func testQuitAsksOnFrontWindowAndRepliesWithTheChoice() throws {
        let session = try environment.makeSession(mode: .persistent)
        var replies: [Bool] = []
        session.replyToTermination = { replies.append($0) }
        XCTAssertEqual(session.applicationShouldTerminate(NSApp), .terminateNow, "没有浏览窗口时直接退出")

        let controller = session.openWindow(url: nil)
        _ = session.openTab(in: controller, url: nil)
        XCTAssertEqual(session.applicationShouldTerminate(NSApp), .terminateLater)
        let host = try XCTUnwrap(session.openControllers.first { $0.closeConfirmation != nil })
        let alert = try XCTUnwrap(host.closeConfirmation)
        XCTAssertEqual(alert.informativeText, "当前共有 2 个打开的标签页。\n已自动保存当前打开的标签页与登录状态，下次可在「历史记录」中一键恢复。")
        XCTAssertEqual(session.applicationShouldTerminate(NSApp), .terminateCancel, "已经在问时不叠第二个")
        host.window.endSheet(alert.window, returnCode: .alertSecondButtonReturn)
        TestBrowserEnvironment.spin()
        XCTAssertEqual(replies, [false], "取消：不退出")

        XCTAssertEqual(session.applicationShouldTerminate(NSApp), .terminateLater)
        let again = try XCTUnwrap(host.closeConfirmation)
        host.window.endSheet(again.window, returnCode: .alertFirstButtonReturn)
        TestBrowserEnvironment.spin()
        XCTAssertEqual(replies, [false, true], "确认：退出")

        session.confirmsBeforeClose = false
        XCTAssertEqual(session.applicationShouldTerminate(NSApp), .terminateNow)
    }

    func testCleanDisposableProfileCloseDecisionKeepAndDestroy() throws {
        // 1. 洁净注册试用环境即使关掉了普通「关闭前询问」，关最后一个窗口仍必须弹出三选一询问，且选保留会写盘转正
        let keepProfile = Profile(name: "Oracle试用-保留", mode: .persistent, cleanDisposable: true)
        try environment.workspace.profiles.insert(keepProfile)
        let keepSession = try environment.makeSession(profile: keepProfile)
        keepSession.confirmsBeforeClose = false

        let keepController = keepSession.openWindow(url: nil)
        let page = url("https://signup.example.invalid/")
        TestBrowserEnvironment.load(keepController, url: page, title: "Signup")

        XCTAssertFalse(keepController.windowShouldClose(keepController.window), "洁净注册试用环境关闭最后窗口必须询问保留或销毁")
        let keepAlert = try XCTUnwrap(keepController.closeConfirmation)
        XCTAssertEqual(keepAlert.buttons.map(\.title), ["保留为正式环境", "销毁环境与数据", "取消"])
        XCTAssertFalse(keepAlert.showsSuppressionButton, "洁净试用决策不允许通过「不再询问」跳过")

        keepController.window.endSheet(keepAlert.window, returnCode: .alertFirstButtonReturn)
        TestBrowserEnvironment.spin()
        XCTAssertTrue(keepSession.openControllers.isEmpty)
        XCTAssertFalse(keepSession.profile.cleanDisposable, "选保留后内存态应转为正式环境")
        XCTAssertEqual(try environment.workspace.profiles.record(id: keepProfile.id)?.cleanDisposable, false, "选保留后 profiles.json 应同步转正")
        XCTAssertEqual(keepSession.history.lastSessionTabURLs, [page], "保留转正后应正常记录上次会话")

        // 2. 选「销毁环境与数据」：先清持久网站数据，再删记录和产物，且阻止写入历史会话
        let destroyProfile = Profile(name: "Oracle试用-销毁", mode: .persistent, cleanDisposable: true)
        try environment.workspace.profiles.insert(destroyProfile)
        let destroySession = try environment.makeSession(profile: destroyProfile)
        var removedStoreIDs: [UUID] = []
        destroySession.removePersistentWebsiteData = { id in
            removedStoreIDs.append(id)
        }

        let destroyController = destroySession.openWindow(url: nil)
        TestBrowserEnvironment.load(destroyController, url: page, title: "FailedSignup")
        XCTAssertFalse(destroyController.windowShouldClose(destroyController.window))
        let destroyAlert = try XCTUnwrap(destroyController.closeConfirmation)
        destroyController.window.endSheet(destroyAlert.window, returnCode: .alertSecondButtonReturn)
        TestBrowserEnvironment.spin()

        XCTAssertTrue(destroySession.openControllers.isEmpty)
        XCTAssertFalse(destroySession.configuration.websiteDataStore.isPersistent, "销毁前必须释放持久数据存储强引用")
        XCTAssertEqual(removedStoreIDs, [destroyProfile.id], "销毁前必须触发底层持久网站数据清除")
        XCTAssertNil(try environment.workspace.profiles.record(id: destroyProfile.id), "销毁后应从 profiles.json 删除该环境")
        XCTAssertEqual(destroySession.history.lastSessionTabURLs, [], "销毁后不得再向磁盘写回上次会话")

        // 3. 运行中环境若已在管理器/CLI 转正，关闭窗口时必须重读磁盘最新状态并跳过销毁询问
        let externallyPromoted = Profile(name: "Oracle试用-外部转正", mode: .persistent, cleanDisposable: true)
        try environment.workspace.profiles.insert(externallyPromoted)
        let promotedSession = try environment.makeSession(profile: externallyPromoted)
        promotedSession.confirmsBeforeClose = false
        try environment.workspace.profiles.mutate(id: externallyPromoted.id) { $0.cleanDisposable = false }

        let promotedController = promotedSession.openWindow(url: nil)
        XCTAssertFalse(promotedSession.requiresDisposableCloseDecision, "磁盘已转正时不得再弹销毁决策框")
        XCTAssertTrue(promotedController.windowShouldClose(promotedController.window))
        XCTAssertNil(promotedController.closeConfirmation)
    }

    func testCleanDisposableDestroyRetriesOnInUseAndDefersWhenNetworkProcessHoldsStore() async throws {
        let inUseError = NSError(
            domain: "WKErrorDomain",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Data store is in use (by network process)"]
        )

        // 1. 前两次报占用、第三次成功：应同进程内完成删除，不触发退出后延迟清理
        let retryProfile = Profile(name: "洁净重试成功", mode: .persistent, cleanDisposable: true)
        try environment.workspace.profiles.insert(retryProfile)
        let retrySession = try environment.makeSession(profile: retryProfile)
        retrySession.disposableRemovalRetryDelayMilliseconds = 1
        var attempts = 0
        var deferredIDs: [UUID] = []
        retrySession.removePersistentWebsiteData = { _ in
            attempts += 1
            if attempts < 3 { throw inUseError }
        }
        retrySession.scheduleDeferredDataStoreRemoval = { id in
            deferredIDs.append(id)
        }
        _ = retrySession.openWindow(url: nil)
        try await retrySession.destroyDisposableProfileAndData()
        XCTAssertEqual(attempts, 3)
        XCTAssertTrue(deferredIDs.isEmpty, "同进程重试成功时不应再拉起延迟清理子进程")
        XCTAssertNil(try environment.workspace.profiles.record(id: retryProfile.id))

        // 2. 全部重试仍被 WebKit 网络进程占用：不抛错弹窗，改由延迟清理接管并删除环境记录
        let deferredProfile = Profile(name: "洁净延迟交接", mode: .persistent, cleanDisposable: true)
        try environment.workspace.profiles.insert(deferredProfile)
        let deferredSession = try environment.makeSession(profile: deferredProfile)
        deferredSession.disposableRemovalRetryDelayMilliseconds = 1
        deferredSession.removePersistentWebsiteData = { _ in throw inUseError }
        deferredSession.scheduleDeferredDataStoreRemoval = { id in
            deferredIDs.append(id)
        }
        _ = deferredSession.openWindow(url: nil)
        try await deferredSession.destroyDisposableProfileAndData()
        XCTAssertEqual(deferredIDs, [deferredProfile.id], "持续被网络进程占用时应交接给退出后子进程清理")
        XCTAssertNil(try environment.workspace.profiles.record(id: deferredProfile.id))
        XCTAssertTrue(deferredSession.openControllers.isEmpty)

        // 3. 非占用类真实错误（如权限失败）：不重试空转、不触发延迟清理，原样抛出并保留记录以便排查重试
        let failedProfile = Profile(name: "洁净真实错误", mode: .persistent, cleanDisposable: true)
        try environment.workspace.profiles.insert(failedProfile)
        let failedSession = try environment.makeSession(profile: failedProfile)
        failedSession.disposableRemovalRetryDelayMilliseconds = 1
        var failedAttempts = 0
        failedSession.removePersistentWebsiteData = { _ in
            failedAttempts += 1
            throw CocoaError(.fileWriteNoPermission)
        }
        var failedDeferred: [UUID] = []
        failedSession.scheduleDeferredDataStoreRemoval = { id in
            failedDeferred.append(id)
        }
        _ = failedSession.openWindow(url: nil)
        do {
            try await failedSession.destroyDisposableProfileAndData()
            XCTFail("非占用类错误必须继续抛出，不能静默吞掉")
        } catch {
            XCTAssertEqual(failedAttempts, 1, "非占用类真实错误应立即抛出，不得空转重试")
            XCTAssertTrue(failedDeferred.isEmpty)
            XCTAssertNotNil(try environment.workspace.profiles.record(id: failedProfile.id))
        }
    }
}
