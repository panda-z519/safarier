import AppKit
import XCTest
import SafarierCore
@testable import Safarier

/// 管理器界面语言：保存值、重启参数、菜单里的语言清单、AppKit「语言」子菜单的条目/勾选，
/// 以及启动期语言重启决策与双实例无缝交接握手状态机。
@MainActor
final class UILanguageTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var bundleRoot: URL!

    override func setUpWithError() throws {
        suiteName = "SafarierUILanguageTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        bundleRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ui-language-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        if let bundleRoot {
            try? FileManager.default.removeItem(at: bundleRoot)
        }
        bundleRoot = nil
    }

    /// 没存过语言返回 nil（跟随系统）；空值也按没存处理；其余原样返回，不做白名单校验。
    func testStoredReportsMissingEmptyAndRawValues() {
        XCTAssertNil(UILanguage.stored(in: defaults), "没存过语言")

        defaults.set("", forKey: UILanguage.defaultsKey)
        XCTAssertNil(UILanguage.stored(in: defaults), "空字符串按没存处理")

        for raw in ["en", "zh-Hans", "fr"] {
            defaults.set(raw, forKey: UILanguage.defaultsKey)
            XCTAssertEqual(UILanguage.stored(in: defaults), raw)
        }
    }

    /// 重启参数：跟随系统不带参数；显式语言带成对的 `-AppleLanguages` 和带括号的语言标签。
    func testLaunchArgumentsUseAppleLanguagesOnlyForExplicitChoice() {
        XCTAssertEqual(UILanguage.launchArguments(for: nil), [])
        XCTAssertEqual(UILanguage.launchArguments(for: "en"), ["-AppleLanguages", "(en)"])
        XCTAssertEqual(UILanguage.launchArguments(for: "zh-Hans"), ["-AppleLanguages", "(zh-Hans)"])
    }

    /// 菜单只列出真正带 `Localizable.strings` 的语言：空的 .lproj 不能出现在菜单里。
    func testAvailableListsOnlyLanguagesWithLocalizedTable() throws {
        let bundle = try makeBundle(localized: ["en", "zh-Hans"], empty: "fr")

        let languages = UILanguage.available(in: bundle)

        XCTAssertEqual(Set(languages.map(\.id)), Set(["en", "zh-Hans"]))
        XCTAssertEqual(languages.count, 2, "没有 Localizable.strings 的 .lproj 必须被排除")
        for language in languages {
            XCTAssertFalse(language.id.isEmpty)
            XCTAssertFalse(language.title.isEmpty, "\(language.id) 的菜单标题为空")
        }
        XCTAssertEqual(languages.first { $0.id == "en" }?.title, "English")
    }

    /// 一个带本地化表的都没有时，菜单为空而不是崩掉。
    func testAvailableIsEmptyWithoutLocalizedTables() throws {
        let bundle = try makeBundle(localized: [], empty: "en")

        XCTAssertEqual(UILanguage.available(in: bundle).map(\.id), [])
    }

    /// 标题是语言自称；未知代码退回显示原始代码，而不是空字符串。
    func testTitleUsesEndonymAndFallsBackToIdentifier() {
        XCTAssertEqual(UILanguage.title(for: "en"), "English")
        XCTAssertFalse(UILanguage.title(for: "zh-Hans").isEmpty)
        XCTAssertNotEqual(UILanguage.title(for: "zh-Hans"), "zh-Hans", "已知语言要用自称")
        XCTAssertEqual(UILanguage.title(for: "zz"), "zz")
    }

    /// 没有可选语言时只有一个「跟随系统」条目：不能多出分隔线，条目要能触发动作。
    func testSubmenuShowsOnlyFollowSystemWhenNoLanguages() throws {
        let menu = LanguageMenuController.makeSubmenu(languages: [], selected: nil)

        XCTAssertEqual(menu.items.count, 1, "空语言表不应出现分隔线或额外条目")
        let item = try XCTUnwrap(menu.items.first)
        XCTAssertFalse(item.isSeparatorItem)
        XCTAssertEqual(item.title, L10n.text("跟随系统"))
        XCTAssertEqual(item.state, .on, "没存语言时跟随系统应勾上")
        XCTAssertNil(item.representedObject, "跟随系统用 nil 表示")
        XCTAssertNotNil(item.target)
        XCTAssertNotNil(item.action)

        let notFollowing = LanguageMenuController.makeSubmenu(languages: [], selected: "en")
        XCTAssertEqual(notFollowing.items.count, 1)
        XCTAssertEqual(notFollowing.items.first?.state, .off, "存了语言时跟随系统不勾")
    }

    /// 语言条目按传入顺序排列（不再排序），勾选只落在当前选择上，语言值放进 representedObject。
    func testSubmenuListsLanguagesInGivenOrderAndChecksSelection() throws {
        let languages = [UILanguage.Language(id: "zh-Hans"), UILanguage.Language(id: "en")]

        for selected in [nil, "en", "zh-Hans"] as [String?] {
            let menu = LanguageMenuController.makeSubmenu(languages: languages, selected: selected)

            XCTAssertEqual(menu.items.count, 4, "1 个跟随系统 + 1 条分隔线 + 2 个语言")
            let system = menu.items[0]
            XCTAssertEqual(system.title, L10n.text("跟随系统"))
            XCTAssertEqual(system.state, selected == nil ? .on : .off, "选中 \(selected ?? "nil")")
            XCTAssertTrue(menu.items[1].isSeparatorItem, "分隔线必须紧跟跟随系统")

            for (offset, language) in languages.enumerated() {
                let item = menu.items[offset + 2]
                XCTAssertEqual(item.title, language.title)
                XCTAssertEqual(item.representedObject as? String, language.id)
                XCTAssertEqual(
                    item.state,
                    selected == language.id ? .on : .off,
                    "选中 \(selected ?? "nil") 时检查 \(language.id) 的勾选"
                )
                XCTAssertFalse(item.isSeparatorItem)
                XCTAssertNotNil(item.target, "\(language.id) 必须能被点")
                XCTAssertNotNil(item.action, "\(language.id) 必须有选择动作")
            }
        }
    }

    /// 重启时带的参数要能穿过 `ExecutableRole.resolve` 回到图形管理器；
    /// 否则进程按命令行 Manager 解析参数并退出，界面根本不会出现。
    func testRelaunchArgumentsResolveToManager() {
        for identifier in [nil, "en", "zh-Hans"] as [String?] {
            let arguments = UILanguage.launchArguments(for: identifier)
            XCTAssertEqual(ExecutableRole.resolve(arguments), .manager, "\(arguments)")
        }
        XCTAssertEqual(ExecutableRole.resolve(["-AppleLanguages", "(en)", "-NSFoo", "bar"]), .manager)
    }

    /// 语言参数不能盖掉真正的子命令路由。
    func testSubcommandRoutingIsUnchanged() {
        XCTAssertEqual(ExecutableRole.resolve(["profile", "list"]), .cli)
        XCTAssertEqual(ExecutableRole.resolve(["run", "--profile", "X"]), .runner)
    }

    // MARK: - 启动期决策

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func decide(
        stored: String?,
        shipped: [String] = ["en", "ru", "tr", "zh-Hans"],
        active: String? = "en",
        requested: String? = nil,
        attempt: String? = nil,
        attemptAge: TimeInterval = 1,
        attemptCount: Int = 1
    ) -> UILanguageLaunchPolicy.Decision {
        UILanguageLaunchPolicy.decision(
            stored: stored,
            shipped: shipped,
            active: active,
            requested: requested,
            lastAttempt: attempt.map { .init(language: $0, date: now.addingTimeInterval(-attemptAge), count: attemptCount) },
            now: now
        )
    }

    func testLaunchRelaunchesOnlyWhenAnotherShippedLanguageIsWanted() {
        XCTAssertEqual(decide(stored: "ru"), .relaunch("ru"))
        XCTAssertEqual(decide(stored: "en"), .proceed, "已在目标语言中运行")
        XCTAssertEqual(decide(stored: nil), .proceed)
        XCTAssertEqual(decide(stored: "zh_hans"), .relaunch("zh-Hans"), "应归一化为安装包内置拼写")
    }

    /// 请求已下架语言表会回退到开发语言（中文），必须按跟随系统放行。
    func testLaunchIgnoresLanguageThatIsNoLongerShipped() {
        XCTAssertEqual(decide(stored: "fr"), .proceed)
        XCTAssertEqual(decide(stored: "ru", shipped: ["en", "zh-Hans"]), .proceed)
        XCTAssertNil(UILanguageLaunchPolicy.effectiveLanguage(stored: "fr", shipped: ["en"]))
    }

    /// 参数已送达但系统未生效时，继续重启无法改变结果，不能死循环。
    func testLaunchDoesNotLoopWhenArgumentHasNoEffect() {
        XCTAssertEqual(decide(stored: "ru", active: "en", requested: "ru", attempt: "ru"), .proceed)
    }

    /// 启动参数在途中丢失时，达到最大尝试次数后停止，但过一段时间或时钟跳变后允许新尝试。
    func testLaunchDoesNotLoopWhenArgumentIsLost() {
        XCTAssertEqual(decide(stored: "ru", active: "en", attempt: "ru", attemptCount: 2), .proceed)
        XCTAssertEqual(decide(stored: "ru", active: "en", attempt: "ru", attemptAge: 3600, attemptCount: 2), .relaunch("ru"),
                       "用户稍后重新启动应获得新的尝试机会")
        XCTAssertEqual(decide(stored: "ru", active: "en", attempt: "ru", attemptAge: -3600, attemptCount: 2), .relaunch("ru"),
                       "来自未来的时钟记录不应永久阻断重启")
    }

    /// 锁释放瞬间若用户或更新器启动了新管理器，首次仍允许其切语言。
    func testLaunchDuringHandoverStillAppliesLanguage() {
        XCTAssertEqual(decide(stored: "ru", active: "en", attempt: "ru", attemptCount: 1), .relaunch("ru"))
    }

    func testAttemptsAreCountedPerLanguageAndTime() {
        typealias Attempt = UILanguageLaunchPolicy.Attempt
        let first = Attempt.next("ru", after: nil, now: now)
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(Attempt.next("ru", after: first, now: now.addingTimeInterval(5)).count, 2)
        XCTAssertEqual(Attempt.next("tr", after: first, now: now.addingTimeInterval(5)).count, 1)
        XCTAssertEqual(Attempt.next("ru", after: first, now: now.addingTimeInterval(500)).count, 1)
    }

    /// 第一次重启尚未结束时用户又切换了第二种语言，新实例应跟进二次切换。
    func testLaunchFollowsSecondQuickSwitch() {
        XCTAssertEqual(decide(stored: "tr", active: "ru", requested: "ru", attempt: "ru"), .relaunch("tr"))
        XCTAssertEqual(decide(stored: nil, active: "ru", requested: "ru", attempt: "ru"), .relaunch(nil))
    }

    func testLaunchRespectsLanguageGivenByHand() {
        XCTAssertEqual(decide(stored: "ru", active: "tr", requested: "tr"), .proceed)
    }

    /// 无论启动参数是否送达、是否生效，重启链都必须在有限步内终止。
    func testRelaunchChainAlwaysEnds() {
        for argumentArrives in [true, false] {
            for takesEffect in [true, false] {
                var requested: String?
                var active = "en"
                var attempt: UILanguageLaunchPolicy.Attempt?
                var relaunches = 0
                while case .relaunch(let language) = decide(
                    stored: "ru", active: active, requested: requested, attempt: attempt?.language, attemptCount: attempt?.count ?? 1
                ) {
                    relaunches += 1
                    guard relaunches < 5 else { break }
                    attempt = language.map { .next($0, after: attempt, now: now) }
                    requested = argumentArrives ? language : nil
                    if argumentArrives, takesEffect, let language { active = language }
                }
                XCTAssertEqual(relaunches, argumentArrives ? 1 : 2, "arrives \(argumentArrives), takes effect \(takesEffect)")
            }
        }
    }

    func testRequestedLanguageIsReadFromArguments() {
        XCTAssertEqual(UILanguageLaunchPolicy.requestedLanguage(in: ["Safarier"] + UILanguage.launchArguments(for: "zh-Hans")), "zh-Hans")
        XCTAssertEqual(UILanguageLaunchPolicy.requestedLanguage(in: ["-AppleLanguages", "(\"en-GB\", ru)"]), "en-GB")
        XCTAssertNil(UILanguageLaunchPolicy.requestedLanguage(in: ["Safarier"]))
        XCTAssertNil(UILanguageLaunchPolicy.requestedLanguage(in: ["-AppleLanguages"]))
        XCTAssertNil(UILanguageLaunchPolicy.requestedLanguage(in: ["-AppleLanguages", "()"]))
    }

    func testMenuChoiceRelaunchesOnlyWhenItChangesSomething() {
        XCTAssertTrue(UILanguageLaunchPolicy.needsRelaunch(wanted: "ru", active: "en", requested: nil))
        XCTAssertFalse(UILanguageLaunchPolicy.needsRelaunch(wanted: "en", active: "en", requested: nil))
        XCTAssertTrue(UILanguageLaunchPolicy.needsRelaunch(wanted: nil, active: "ru", requested: "ru"))
        XCTAssertFalse(UILanguageLaunchPolicy.needsRelaunch(wanted: nil, active: "en", requested: nil))
    }

    func testRelaunchRecordRoundTrips() {
        XCTAssertNil(UILanguage.lastAttempt(in: defaults))
        let attempt = UILanguageLaunchPolicy.Attempt(language: "ru", date: now, count: 2)
        UILanguage.recordAttempt(attempt, in: defaults)
        XCTAssertEqual(UILanguage.lastAttempt(in: defaults), attempt)
        UILanguage.recordAttempt(nil, in: defaults)
        XCTAssertNil(UILanguage.lastAttempt(in: defaults))
    }

    func testNewInstanceAnnouncesItself() {
        XCTAssertNil(UILanguage.announcedInstance("a", in: defaults))
        UILanguage.announceInstance(nil, pid: 1, in: defaults)
        UILanguage.announceInstance("a", pid: 4242, in: defaults)
        XCTAssertEqual(UILanguage.announcedInstance("a", in: defaults), 4242)
        XCTAssertNil(UILanguage.announcedInstance("b", in: defaults), "不能误读先前重启留下的 PID")
    }

    func testOnlyTheRevokedRelaunchIsStopped() {
        XCTAssertFalse(UILanguage.isRevoked("a", in: defaults))
        UILanguage.revokeRelaunch("a", in: defaults)
        XCTAssertTrue(UILanguage.isRevoked("a", in: defaults))
        XCTAssertFalse(UILanguage.isRevoked("b", in: defaults))
        UILanguage.revokeRelaunch("b", in: defaults)
        XCTAssertTrue(UILanguage.isRevoked("a", in: defaults), "第二次撤回不能把第一次的撤回覆盖掉")
        XCTAssertTrue(UILanguage.isRevoked("b", in: defaults))
        for index in 0..<100 { UILanguage.revokeRelaunch("\(index)", in: defaults) }
        XCTAssertFalse(UILanguage.isRevoked("a", in: defaults), "撤回队列有容量上限，不无限增长")
        XCTAssertTrue(UILanguage.isRevoked("98", in: defaults))
        XCTAssertFalse(UILanguage.isRevoked(nil, in: defaults), "普通启动不受撤回影响")
    }

    // MARK: - 无缝交接握手

    /// 模拟多进程与锁/就绪状态环境。
    private final class FakeSystem {
        static let ownPID: Int32 = 100
        var wanted: String? = "ru"
        var lockWorks = true
        var holder: Int32? = FakeSystem.ownPID
        /// 已上报就绪的管理器 PID。
        var ready: Int32?
        var openedIDs: [String] = []
        var revoked: [String] = []
        var terminated: [Int32] = []
        var killed: [Int32] = []
        var alive: Set<Int32> = [FakeSystem.ownPID]
        var state = UILanguageRelauncher.LaunchState.pending
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var opened: [String?] = []
        var holderWhenOpened: Int32?
        var attempt: UILanguageLaunchPolicy.Attempt?

        /// 模拟按 `ManagerGUI.start()` 抢锁启动的新管理器进程。
        func startManager(pid: Int32) {
            alive.insert(pid)
            guard holder == nil else { alive.remove(pid); return }
            holder = pid
        }

        func exit(pid: Int32) {
            alive.remove(pid)
            if holder == pid { holder = nil }
        }

        var managers: Set<Int32> { alive }

        @MainActor
        func makeRelauncher() -> UILanguageRelauncher {
            UILanguageRelauncher(environment: .init(
                wantedLanguage: { self.wanted },
                ownsLock: { self.lockWorks },
                releaseLock: { if self.holder == Self.ownPID { self.holder = nil } },
                reclaimLock: {
                    guard self.holder == nil else { return false }
                    self.holder = Self.ownPID
                    return true
                },
                lockOwner: { self.holder },
                readyManager: { self.holder == self.ready ? self.ready : nil },
                isAlive: { self.alive.contains($0) },
                lastAttempt: { self.attempt },
                recordAttempt: { self.attempt = $0 },
                open: { language, id in
                    self.openedIDs.append(id)
                    self.opened.append(language)
                    self.holderWhenOpened = self.holder
                    return { self.state }
                },
                revoke: { self.revoked.append($0) },
                terminate: { pid, force in
                    if force { self.killed.append(pid) } else { self.terminated.append(pid) }
                },
                now: { self.now }
            ))
        }
    }

    func testHandoverWaitsUntilNewInstanceIsReady() {
        let system = FakeSystem()
        let relauncher = system.makeRelauncher()
        relauncher.begin(language: "ru")
        XCTAssertEqual(system.opened, ["ru"])
        XCTAssertNil(system.holderWhenOpened, "拉起新实例前必须先释放锁")
        XCTAssertEqual(system.attempt?.language, "ru")
        XCTAssertEqual(relauncher.poll(), .waiting)

        system.alive.insert(200)
        system.state = .running(pid: 200)
        XCTAssertEqual(relauncher.poll(), .waiting, "进程存活还不够，仍可能提前退出")

        system.startManager(pid: 200)
        XCTAssertEqual(relauncher.poll(), .waiting, "刚拿到锁但尚未完成界面初始化")

        system.ready = 200
        XCTAssertEqual(relauncher.poll(), .handedOver)
        XCTAssertFalse(relauncher.isBusy)
        XCTAssertEqual(system.holder, 200)
    }

    func testNewInstanceThatDiesWithTheLockKeepsThisManager() {
        let system = FakeSystem()
        let relauncher = system.makeRelauncher()
        relauncher.begin(language: "ru")
        system.state = .running(pid: 200)
        system.startManager(pid: 200)
        XCTAssertEqual(relauncher.poll(), .waiting)
        system.exit(pid: 200)
        XCTAssertEqual(relauncher.poll(), .failed)
        XCTAssertEqual(system.holder, FakeSystem.ownPID)
    }

    /// 新实例拿锁后卡死，超时后必须先礼貌退出再强杀并由旧管理器收回锁继续运行。
    func testNewInstanceThatHangsWithTheLockIsStopped() {
        for needsForce in [false, true] {
            let system = FakeSystem()
            let relauncher = system.makeRelauncher()
            relauncher.begin(language: "ru")
            system.state = .running(pid: 200)
            system.startManager(pid: 200)
            system.now += 29
            XCTAssertEqual(relauncher.poll(), .waiting)
            XCTAssertEqual(system.terminated, [], "慢启动应给足等待窗口")

            system.now += 2
            XCTAssertEqual(relauncher.poll(), .waiting)
            XCTAssertEqual(system.terminated, [200])
            XCTAssertEqual(relauncher.poll(), .waiting)
            XCTAssertEqual(system.killed, [])
            if needsForce {
                system.now += UILanguageRelauncher.terminationGrace
                XCTAssertEqual(relauncher.poll(), .waiting)
                XCTAssertEqual(system.killed, [200])
            }
            system.exit(pid: 200)
            XCTAssertEqual(relauncher.poll(), .failed)
            XCTAssertEqual(system.holder, FakeSystem.ownPID)
            XCTAssertEqual(system.terminated, [200], "SIGTERM 只发一次")
        }
    }

    func testManagerStaysEvenIfHangingInstanceCannotBeKilled() {
        let system = FakeSystem()
        let relauncher = system.makeRelauncher()
        relauncher.begin(language: "ru")
        system.state = .running(pid: 200)
        system.startManager(pid: 200)
        system.now += UILanguageRelauncher.handoverTimeout + 1
        XCTAssertEqual(relauncher.poll(), .waiting)
        system.now += UILanguageRelauncher.terminationTimeout + 1
        XCTAssertEqual(relauncher.poll(), .failed)
        XCTAssertFalse(relauncher.isBusy)
    }

    /// 重启途中用户退出旧管理器时，必须撤回或终止尚未接管的新实例。
    func testQuittingStopsNewInstance() {
        let system = FakeSystem()
        let relauncher = system.makeRelauncher()
        relauncher.cancel()
        XCTAssertEqual(system.revoked, [], "未处于重启中不应写入撤回记录")

        relauncher.begin(language: nil)
        relauncher.cancel()
        XCTAssertEqual(system.revoked, system.openedIDs, "新实例尚未拿到 PID 时必须通过撤回标识使其自退")
        XCTAssertEqual(system.revoked.count, 1)
        XCTAssertEqual(system.terminated, [])
        XCTAssertFalse(relauncher.isBusy)

        relauncher.begin(language: "ru")
        system.alive.insert(200)
        system.state = .running(pid: 200)
        relauncher.cancel()
        XCTAssertEqual(system.terminated, [200])
        XCTAssertNil(system.attempt)
    }

    func testFailedLaunchKeepsThisManager() {
        let system = FakeSystem()
        let relauncher = system.makeRelauncher()
        relauncher.begin(language: "ru")
        system.state = .failed
        XCTAssertEqual(relauncher.poll(), .failed)
        XCTAssertEqual(system.holder, FakeSystem.ownPID)
        XCTAssertNil(system.attempt, "失败交接不消耗防循环次数，允许下次重试")
        XCTAssertFalse(relauncher.isBusy)
    }

    func testNewInstanceThatDiesBeforeTakingLockKeepsThisManager() {
        let system = FakeSystem()
        let relauncher = system.makeRelauncher()
        relauncher.begin(language: "ru")
        system.state = .running(pid: 200)
        XCTAssertEqual(relauncher.poll(), .failed)
        XCTAssertEqual(system.holder, FakeSystem.ownPID)
    }

    func testHangingLaunchKeepsThisManagerAndLateInstanceLeaves() {
        let system = FakeSystem()
        let relauncher = system.makeRelauncher()
        relauncher.begin(language: "ru")
        system.now += UILanguageRelauncher.handoverTimeout - 1
        XCTAssertEqual(relauncher.poll(), .waiting)
        system.now += 2
        XCTAssertEqual(relauncher.poll(), .failed)
        XCTAssertEqual(system.holder, FakeSystem.ownPID)

        system.startManager(pid: 200)
        XCTAssertEqual(system.managers, [FakeSystem.ownPID], "最终仅保留一个管理器")
    }

    func testSomebodyElseTakingLockIsGivenTimeToStart() {
        let system = FakeSystem()
        let relauncher = system.makeRelauncher()
        relauncher.begin(language: "ru")
        system.state = .failed
        system.startManager(pid: 300)
        XCTAssertEqual(relauncher.poll(), .waiting)
        system.now += UILanguageRelauncher.handoverTimeout + 1
        XCTAssertEqual(relauncher.poll(), .handedOver, "绝不双开管理器")
        XCTAssertEqual(system.terminated, [], "不是本进程拉起的管理器不得越权终止")
        XCTAssertEqual(system.holder, 300)
    }

    /// 新实例因为用户再次切语言而自我替换为后继者时，旧实例也应认可后继者就绪。
    func testHandoverAcceptsSuccessorOfNewInstance() {
        let system = FakeSystem()
        let relauncher = system.makeRelauncher()
        relauncher.begin(language: "ru")
        system.state = .running(pid: 200)
        system.startManager(pid: 200)
        system.exit(pid: 200)
        system.startManager(pid: 201)
        XCTAssertEqual(relauncher.poll(), .waiting)
        system.ready = 201
        XCTAssertEqual(relauncher.poll(), .handedOver)
    }

    func testSecondSwitchDoesNotOpenAnotherInstance() {
        let system = FakeSystem()
        let relauncher = system.makeRelauncher()
        relauncher.begin(language: "ru")
        system.wanted = "tr"
        relauncher.begin(language: "tr")
        XCTAssertEqual(system.opened, ["ru"])
        XCTAssertEqual(system.attempt?.language, "ru", "启动记录仍保留正在交接的语言供新进程比对")
        XCTAssertTrue(relauncher.choiceChanged(since: "ru"))
        XCTAssertFalse(relauncher.choiceChanged(since: "tr"))

        system.state = .failed
        XCTAssertEqual(relauncher.poll(), .failed)
        relauncher.begin(language: "tr")
        XCTAssertEqual(system.opened, ["ru", "tr"])
    }

    func testUnusableLockFallsBackToLaunchResult() {
        let system = FakeSystem()
        system.lockWorks = false
        system.holder = nil
        let relauncher = system.makeRelauncher()
        relauncher.begin(language: nil)
        XCTAssertEqual(relauncher.poll(), .waiting)
        system.alive.insert(200)
        system.state = .running(pid: 200)
        XCTAssertEqual(relauncher.poll(), .handedOver)
    }

    // MARK: - 回归：防自杀、二次切语言新 ID、didForceKill 与一次性观察者

    func testAnnouncedInstanceIgnoresOwnPID() {
        let ownPID = getpid()
        let otherPID = ownPID == 4242 ? Int32(4243) : Int32(4242)

        UILanguage.announceInstance("self-relaunch", pid: ownPID, in: defaults)
        XCTAssertNil(UILanguage.announcedInstance("self-relaunch", in: defaults), "读取已宣告实例必须过滤自身 PID")

        UILanguage.announceInstance("other-relaunch", pid: otherPID, in: defaults)
        XCTAssertEqual(UILanguage.announcedInstance("other-relaunch", in: defaults), otherPID)
        XCTAssertNil(
            UILanguage.announcedInstance("other-relaunch", excluding: otherPID, in: defaults),
            "显式排除对应 PID 时应返回 nil"
        )
    }

    func testMenuRelaunchGeneratesFreshRelaunchIDWhileStartupRelayCanInherit() {
        let system = FakeSystem()
        let relauncher = system.makeRelauncher()

        // 模拟启动期接力：沿用上一段 relaunchID。
        relauncher.begin(language: "ru", inheritedRelaunchID: "inherited-chain-id")
        XCTAssertEqual(system.openedIDs.last, "inherited-chain-id")
        system.state = .failed
        XCTAssertEqual(relauncher.poll(), .failed)

        // 模拟已就绪进程从菜单发起新一轮与二次切语言：每次必须生成全新 UUID，绝不复用旧 ID。
        system.state = .pending
        relauncher.begin(language: "tr")
        let firstMenuID = system.openedIDs.last
        XCTAssertNotNil(firstMenuID.flatMap(UUID.init(uuidString:)))
        XCTAssertNotEqual(firstMenuID, "inherited-chain-id")
        system.state = .failed
        XCTAssertEqual(relauncher.poll(), .failed)

        system.state = .pending
        relauncher.begin(language: "en")
        let secondMenuID = system.openedIDs.last
        XCTAssertNotNil(secondMenuID.flatMap(UUID.init(uuidString:)))
        XCTAssertNotEqual(secondMenuID, firstMenuID, "二次切语言必须使用全新的 relaunchID")
        XCTAssertNotEqual(secondMenuID, "inherited-chain-id")
    }

    func testDidForceKillTracksForcedTerminationAndOnlyKillsOnce() {
        // 1. 优雅退出场景：不触发强杀，didForceKill 保持 false。
        let gracefulSystem = FakeSystem()
        let gracefulRelauncher = gracefulSystem.makeRelauncher()
        gracefulRelauncher.begin(language: "ru")
        gracefulSystem.state = .running(pid: 200)
        gracefulSystem.startManager(pid: 200)
        gracefulSystem.now += UILanguageRelauncher.handoverTimeout + 1
        XCTAssertEqual(gracefulRelauncher.poll(), .waiting)
        XCTAssertFalse(gracefulRelauncher.didForceKill)
        gracefulSystem.exit(pid: 200)
        XCTAssertEqual(gracefulRelauncher.poll(), .failed)
        XCTAssertFalse(gracefulRelauncher.didForceKill)
        XCTAssertEqual(gracefulSystem.killed, [])

        // 2. 超宽限时间场景：触发强杀，didForceKill 置 true 且后续轮询不重复发送 SIGKILL。
        let forceSystem = FakeSystem()
        let forceRelauncher = forceSystem.makeRelauncher()
        forceRelauncher.begin(language: "ru")
        forceSystem.state = .running(pid: 200)
        forceSystem.startManager(pid: 200)
        forceSystem.now += UILanguageRelauncher.handoverTimeout + 1
        XCTAssertEqual(forceRelauncher.poll(), .waiting)
        XCTAssertFalse(forceRelauncher.didForceKill)

        forceSystem.now += UILanguageRelauncher.terminationGrace
        XCTAssertEqual(forceRelauncher.poll(), .waiting)
        XCTAssertTrue(forceRelauncher.didForceKill)
        XCTAssertEqual(forceSystem.killed, [200])

        forceSystem.now += 1
        XCTAssertEqual(forceRelauncher.poll(), .waiting)
        XCTAssertEqual(forceSystem.killed, [200], "SIGKILL 只应发出一次")

        forceSystem.exit(pid: 200)
        XCTAssertEqual(forceRelauncher.poll(), .failed)
        XCTAssertTrue(forceRelauncher.didForceKill, "交接结束后仍应保留本次强杀状态")

        // 再次发起新一轮交接时重置标志。
        forceSystem.state = .pending
        forceRelauncher.begin(language: "tr")
        XCTAssertFalse(forceRelauncher.didForceKill)
    }

    func testObserveOnceUnregistersAfterFirstNotification() {
        let center = NotificationCenter()
        let name = Notification.Name("tests.safarier.ui-language.observe-once.\(UUID().uuidString)")
        var triggerCount = 0

        UILanguage.observeOnce(forName: name, in: center) {
            triggerCount += 1
        }

        center.post(name: name, object: nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        center.post(name: name, object: nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(triggerCount, 1, "一次性通知观察者在首次触发后必须立即注销")
    }

    // MARK: - Helpers

    /// 造一个最小 .app 结构：只把 `localized` 的语言放 `Localizable.strings`；
    /// `empty` 里的语言只有 .lproj 目录，用来证明菜单不按目录猜语言。
    private func makeBundle(localized: [String], empty: String) throws -> Bundle {
        let resources = bundleRoot.appendingPathComponent("Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)

        let info: [String: Any] = [
            "CFBundleIdentifier": "tests.safarier.ui-language",
            "CFBundleExecutable": "Safarier",
            "CFBundlePackageType": "APPL",
            "CFBundleDevelopmentRegion": "en",
        ]
        let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try plist.write(to: bundleRoot.appendingPathComponent("Contents/Info.plist"))

        for code in localized {
            let lproj = resources.appendingPathComponent("\(code).lproj", isDirectory: true)
            try FileManager.default.createDirectory(at: lproj, withIntermediateDirectories: true)
            try "\"greeting\" = \"hello\";\n".write(
                to: lproj.appendingPathComponent("Localizable.strings"),
                atomically: true,
                encoding: .utf8
            )
        }

        let emptyLproj = resources.appendingPathComponent("\(empty).lproj", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyLproj, withIntermediateDirectories: true)

        return try XCTUnwrap(Bundle(path: bundleRoot.path))
    }
}
