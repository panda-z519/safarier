import AppKit
import SwiftUI
import XCTest
import SafarierCore
@testable import Safarier

/// 管理器搜索与快速切换面板测试：检索覆盖面（含分组与物理网卡）、索引缓存复用、键盘导航，以及浏览器跨进程唤醒。
/// 底层匹配算法本身由 `ProfileSearchTests` 覆盖。
@MainActor
final class QuickSwitcherTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("quick-switcher-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private var workspace: SafarierWorkspace { SafarierWorkspace(root: root) }

    private func spin(until condition: () -> Bool, timeout: TimeInterval = 5) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    // MARK: - 检索范围与缓存

    func testSearchCoversExitsUpstreamsAddressesGroupsAndNetworkInterfaces() throws {
        let node = SubscriptionNode(name: "Tokyo 01", type: .socks, server: "node.example", serverPort: 1080)
        let subscription = Subscription(name: "Airport", url: URL(string: "https://sub.example/x")!, nodes: [node])
        try workspace.subscriptions.insert(subscription)
        let entry = ProxySettings(name: "Entry hop", kind: .socks5, host: "10.0.0.1", port: 1080)
        try workspace.proxies.insert(entry)
        let exit = ProxySettings(name: "Final exit", kind: .socks5, host: "exit.example", port: 1080, username: "secretuser", upstream: .proxy(entry.id))
        try workspace.proxies.insert(exit)
        let group = ProfileGroup(name: "跨境电商", color: .blue)
        try workspace.profileGroups.insert(group)

        let proxied = Profile(name: "A", mode: .persistent, proxyID: exit.id, groupID: group.id)
        let bound = Profile(name: "B", mode: .persistent, startURL: URL(string: "https://seller.example/login")!,
                            subscriptionID: subscription.id, nodeName: "Tokyo 01")
        let pinnedNIC = Profile(
            name: "C",
            mode: .persistent,
            bypassSystemProxy: true,
            localNetworkInterface: LocalNetworkInterfacePin(serviceID: "svc-eth", displayName: "USB 10/100/1000 LAN", interfaceName: "en6")
        )
        try workspace.profiles.insert(proxied)
        try workspace.profiles.insert(bound)
        try workspace.profiles.insert(pinnedNIC)
        let model = ManagerModel(workspace: workspace, syncInitialLocalNetworkSnapshot: true)

        for query in ["final", "exit.example", "entry hop", "跨境电商", "kjds"] {
            XCTAssertEqual(model.profiles(matching: query).map(\.id), [proxied.id], query)
        }
        for query in ["tokyo", "airport", "seller.example", "airport 01"] {
            XCTAssertEqual(model.profiles(matching: query).map(\.id), [bound.id], query)
        }
        for query in ["USB 10/100/1000", "en6"] {
            XCTAssertEqual(model.profiles(matching: query).map(\.id), [pinnedNIC.id], query)
        }
        XCTAssertEqual(model.profiles(matching: "secretuser").count, 0, "代理用户名不得进入检索或结果回显")
        XCTAssertEqual(model.searchProfiles("tokyo").first?.match.otherMatches.map(\.field), [.node])
        XCTAssertEqual(model.searchProfiles("kjds").first?.match.otherMatches.map(\.field), [.groupName])
        XCTAssertEqual(model.searchProfiles("en6").first?.match.otherMatches.map(\.field), [.networkInterface])

        let groupReason = SearchMatchReason(match: ProfileSearch.Match(field: .groupName, text: "跨境电商", ranges: []))
        XCTAssertEqual(groupReason.symbol, "folder")
        XCTAssertEqual(groupReason.title, L10n.text("分组"))

        let nicReason = SearchMatchReason(match: ProfileSearch.Match(field: .networkInterface, text: "en6", ranges: []))
        XCTAssertEqual(nicReason.symbol, "cable.connector")
        XCTAssertEqual(nicReason.title, L10n.text("物理网卡"))

        let tzReason = SearchMatchReason(match: ProfileSearch.Match(field: .timezone, text: "Los Angeles", ranges: []))
        XCTAssertEqual(tzReason.symbol, "clock")
        XCTAssertEqual(tzReason.title, L10n.text("时区"))
    }

    func testSearchCoversEffectiveTimezoneAndMatchesSearchAlignment() throws {
        let explicitTZ = Profile(
            name: "West Coast Store",
            mode: .persistent,
            timeZoneIdentifier: "America/Los_Angeles",
            followProxyTimeZone: false
        )
        let followProxyTZ = Profile(
            name: "Dynamic Geo Store",
            mode: .persistent,
            timeZoneIdentifier: "Asia/Tokyo",
            followProxyTimeZone: true
        )
        let systemTZ = Profile(
            name: "Local Default",
            mode: .persistent,
            timeZoneIdentifier: nil,
            followProxyTimeZone: false
        )
        try workspace.profiles.insert(explicitTZ)
        try workspace.profiles.insert(followProxyTZ)
        try workspace.profiles.insert(systemTZ)
        let model = ManagerModel(workspace: workspace, syncInitialLocalNetworkSnapshot: true)

        // 显式有效时区的短名与 IANA 原值：搜索索引、侧栏可见结果与 matchesSearch 必须 100% 对齐。
        for query in ["los angeles", "los_angeles", "America/Los_Angeles"] {
            XCTAssertEqual(model.profiles(matching: query).map(\.id), [explicitTZ.id], query)
            XCTAssertEqual(model.visibleSearchHits(matching: query).map(\.id), [explicitTZ.id], query)
            XCTAssertEqual(model.searchProfiles(query).first?.match.otherMatches.map(\.field), [.timezone], query)
            XCTAssertTrue(model.matchesSearch(explicitTZ, query: query), query)
            XCTAssertFalse(model.matchesSearch(followProxyTZ, query: query), query)
        }

        // 开启跟随代理时：历史遗留的手动时区绝不能命中，但有效标签（跟随代理）可搜索并高亮。
        XCTAssertEqual(model.profiles(matching: "tokyo").map(\.id), [])
        XCTAssertEqual(model.visibleSearchHits(matching: "tokyo").map(\.id), [])
        XCTAssertFalse(model.matchesSearch(followProxyTZ, query: "tokyo"))

        let followLabel = DisplayText.shortTimeZone(of: followProxyTZ)
        XCTAssertEqual(model.profiles(matching: followLabel).map(\.id), [followProxyTZ.id])
        XCTAssertEqual(model.visibleSearchHits(matching: followLabel).map(\.id), [followProxyTZ.id])
        XCTAssertEqual(model.searchProfiles(followLabel).first?.match.otherMatches.map(\.field), [.timezone])
        XCTAssertTrue(model.matchesSearch(followProxyTZ, query: followLabel))

        let systemLabel = DisplayText.shortTimeZone(of: systemTZ)
        XCTAssertEqual(model.profiles(matching: systemLabel).map(\.id), [systemTZ.id])
        XCTAssertTrue(model.matchesSearch(systemTZ, query: systemLabel))
    }

    func testIndexIsRebuiltOnlyWhenDataChanges() throws {
        var group = ProfileGroup(name: "老分组", color: .blue)
        try workspace.profileGroups.insert(group)
        var proxy = ProxySettings(name: "old exit", kind: .socks5, host: "p.example", port: 1080)
        try workspace.proxies.insert(proxy)
        let profile = Profile(name: "支付宝", mode: .persistent, proxyID: proxy.id, groupID: group.id)
        try workspace.profiles.insert(profile)
        let model = ManagerModel(workspace: workspace, syncInitialLocalNetworkSnapshot: true)

        for query in ["z", "zf", "zfb", "zfb", ""] {
            XCTAssertEqual(model.profiles(matching: query).map(\.id), [profile.id], query)
        }
        model.reload()
        _ = model.profiles(matching: "zfb")
        XCTAssertEqual(model.profileSearchCache.buildCount, 1, "连续输入与无变动刷新应复用拼音索引")

        proxy.name = "new exit"
        try workspace.proxies.update(proxy)
        model.reload()
        XCTAssertEqual(model.profiles(matching: "new").map(\.id), [profile.id])
        XCTAssertEqual(model.profiles(matching: "old").map(\.id), [])
        XCTAssertEqual(model.profileSearchCache.buildCount, 2)

        group.name = "新分组"
        try workspace.profileGroups.update(group)
        model.reload()
        XCTAssertEqual(model.profiles(matching: "xfz").map(\.id), [profile.id])
        XCTAssertEqual(model.profiles(matching: "lfz").map(\.id), [])
        XCTAssertEqual(model.profileSearchCache.buildCount, 3, "分组改名必须失效索引并即时可搜")

        var renamed = profile
        renamed.name = "微信"
        try workspace.profiles.update(renamed)
        model.reload()
        XCTAssertEqual(model.profiles(matching: "zfb").map(\.id), [])
        XCTAssertEqual(model.profiles(matching: "weixin").map(\.id), [profile.id])
    }

    func testOpenEnvironmentsComeFirstInSwitcher() throws {
        for name in ["a", "b", "c", "d"] { try workspace.profiles.insert(Profile(name: name, mode: .persistent)) }
        let hits = ManagerModel(workspace: workspace, syncInitialLocalNetworkSnapshot: true).searchProfiles("")
        let open = Set([hits[1].id, hits[3].id])
        XCTAssertEqual(ManagerModel.openFirst(hits) { open.contains($0) }.map(\.id), [hits[1].id, hits[3].id, hits[0].id, hits[2].id])
    }

    // MARK: - 键盘交互

    func testArrowKeysStopAtTheEnds() {
        let ids = [UUID(), UUID(), UUID()]
        XCTAssertEqual(ResultNavigation.neighbor(of: ids[0], in: ids, offset: 1), ids[1])
        XCTAssertEqual(ResultNavigation.neighbor(of: ids[2], in: ids, offset: 1), ids[2])
        XCTAssertEqual(ResultNavigation.neighbor(of: ids[0], in: ids, offset: -1), ids[0])
        XCTAssertEqual(ResultNavigation.neighbor(of: nil, in: ids, offset: 1), ids[0])
        XCTAssertEqual(ResultNavigation.neighbor(of: UUID(), in: ids, offset: -1), ids[2])
        XCTAssertNil(ResultNavigation.neighbor(of: ids[0], in: [], offset: 1))
    }

    func testReturnOpensSelectionOrBestMatch() {
        let ids = [UUID(), UUID()]
        XCTAssertEqual(ResultNavigation.target(selected: ids[1], in: ids), ids[1])
        XCTAssertEqual(ResultNavigation.target(selected: UUID(), in: ids), ids[0])
        XCTAssertEqual(ResultNavigation.target(selected: nil, in: ids), ids[0])
        XCTAssertNil(ResultNavigation.target(selected: ids[0], in: []))
    }

    private struct Harness: View {
        final class Record: ObservableObject {
            @Published var text = ""
            @Published var wantsFocus = true
            var commands: [ProfileSearchField.Command] = []
        }

        @ObservedObject var record: Record

        var body: some View {
            ProfileSearchField(text: $record.text, prompt: "p", wantsFocus: record.wantsFocus,
                               onFocused: { record.wantsFocus = false }) {
                record.commands.append($0)
                return $0 != .cancel
            }
        }
    }

    private func firstSearchField(in view: NSView) -> NSSearchField? {
        if let field = view as? NSSearchField { return field }
        return view.subviews.lazy.compactMap { self.firstSearchField(in: $0) }.first
    }

    func testFieldTakesFocusAndForwardsKeys() throws {
        _ = NSApplication.shared
        let record = Harness.Record()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: Harness(record: record))
        window.contentView = host
        TestWindowPresentation.present(window, makeKey: false)
        spin(until: { !record.wantsFocus })

        let field = try XCTUnwrap(firstSearchField(in: host))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView, "⌘F 必须将光标落入搜索输入框")
        editor.insertText("支付", replacementRange: NSRange(location: NSNotFound, length: 0))
        spin(until: { record.text == "支付" })
        XCTAssertEqual(record.text, "支付")

        let coordinator = try XCTUnwrap(field.delegate as? ProfileSearchField.Coordinator)
        let handled = [#selector(NSResponder.moveDown(_:)), #selector(NSResponder.moveUp(_:)), #selector(NSResponder.insertNewline(_:))]
        for selector in handled {
            XCTAssertTrue(coordinator.control(field, textView: editor, doCommandBy: selector))
        }
        XCTAssertFalse(coordinator.control(field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        XCTAssertFalse(coordinator.control(field, textView: editor, doCommandBy: #selector(NSResponder.moveLeft(_:))))
        XCTAssertEqual(record.commands, [.next, .previous, .open, .cancel])

        record.text = ""
        spin(until: { field.stringValue.isEmpty })
        XCTAssertEqual(field.stringValue, "", "Esc 应通过绑定清空搜索框内容")
    }

    func testHighlightKeepsTextAndMarksRanges() {
        let text = "我的支付宝"
        let range = text.index(text.startIndex, offsetBy: 2)..<text.endIndex
        let attributed = SearchHighlight.attributed(text, ranges: [range])
        XCTAssertEqual(String(attributed.characters), text)
        let marked = attributed.runs.filter { $0.inlinePresentationIntent == .stronglyEmphasized }
        XCTAssertEqual(marked.map { String(attributed.characters[$0.range]) }, ["支付宝"])
        XCTAssertEqual(String(SearchHighlight.attributed(text, ranges: []).characters), text)
    }

    /// 空结果提示文案较长，即使处于默认单行限制的侧栏列表中也必须完整折行不截断。
    func testEmptyResultHintWraps() {
        func height(width: CGFloat) -> CGFloat {
            let view = NoSearchResults(query: "qqq").frame(width: width, alignment: .leading).lineLimit(1)
            return NSHostingView(rootView: view).fittingSize.height
        }
        XCTAssertGreaterThan(height(width: 200), height(width: 2000) + 10)
    }

    // MARK: - 浏览器跨进程唤醒

    private func launcherEnvironment(
        pid: Int32?, woken: @escaping () -> Void, requested: @escaping (String, Int32, Int32) -> Void,
        opened: @escaping ([String: String]) -> Void, isReady: @escaping () -> Bool = { true },
        retryLater: @escaping (@escaping @MainActor () -> Void) -> Void = { _ in XCTFail("不应进入等待重试") }
    ) -> ManagerLauncher.Environment {
        ManagerLauncher.Environment(
            managerPID: { pid },
            isProcessAlive: { _ in true },
            postWakeupNotification: { _ in woken() },
            activateProcess: { _ in woken(); return true },
            bundleURL: { URL(fileURLWithPath: "/Applications/Safarier.app") },
            executableURL: { URL(fileURLWithPath: "/tmp/Safarier") },
            processEnvironment: { [ManagerLauncher.quickSwitcherEnvironmentKey: "77", "SAFARIER_HOME": "/tmp/home", "TZ": "UTC"] },
            openAppBundle: { _, environment in opened(environment) },
            spawnExecutable: { _, _ in XCTFail("非 .app 包路径不应触发") },
            requestQuickSwitcher: { requested($0, $1, $2) },
            isManagerReady: { _ in isReady() },
            retryLater: retryLater
        )
    }

    func testBrowserAsksRunningManagerForSwitcherOnly() {
        var requests: [String] = []
        let environment = launcherEnvironment(
            pid: 42, woken: { XCTFail("不应误弹主窗口") },
            requested: { scope, pid, requester in requests.append("\(pid) \(scope) \(requester)") },
            opened: { _ in XCTFail("管理器已在运行") }
        )
        XCTAssertEqual(ManagerLauncher.openOrWakeManager(workspace: workspace, request: .showQuickSwitcher, environment: environment),
                       .wokeRunningManager(pid: 42))
        XCTAssertEqual(requests, ["42 \(workspace.managerWakeupScope) \(getpid())"])
    }

    /// 管理器刚拿到锁时尚未监听跨进程通知，请求必须等待其就绪后再发。
    func testRequestWaitsForManagerThatIsStarting() {
        var isReady = false
        var requests = 0
        var wakeups = 0
        var retry: (@MainActor () -> Void)?
        let environment = launcherEnvironment(
            pid: 42, woken: { wakeups += 1 }, requested: { _, _, _ in requests += 1 },
            opened: { _ in XCTFail("管理器已在运行") }, isReady: { isReady }, retryLater: { retry = $0 }
        )
        func request() -> ManagerLauncher.ActionResult {
            ManagerLauncher.openOrWakeManager(workspace: workspace, request: .showQuickSwitcher, environment: environment)
        }
        XCTAssertEqual(request(), .requestPending)
        retry?()
        XCTAssertEqual(requests, 0)
        isReady = true
        XCTAssertEqual(request(), .requestPending, "等待期间再次按键不得把刚打开的切换器关掉")
        XCTAssertEqual(requests, 0)
        retry?()
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(request(), .wokeRunningManager(pid: 42))
        XCTAssertEqual(requests, 2)
        XCTAssertEqual(wakeups, 0)
    }

    func testRequestFallsBackToMainWindowWhenManagerNeverGetsReady() {
        var wakeups = 0
        var retry: (@MainActor () -> Void)?
        let environment = launcherEnvironment(
            pid: 42, woken: { wakeups += 1 }, requested: { _, _, _ in XCTFail("未就绪不应发切换通知") },
            opened: { _ in XCTFail("管理器已在运行") }, isReady: { false }, retryLater: { retry = $0 }
        )
        ManagerLauncher.openOrWakeManager(workspace: workspace, request: .showQuickSwitcher, environment: environment)
        var rounds = 0
        while let next = retry, rounds < 1000 {
            retry = nil
            rounds += 1
            next()
        }
        XCTAssertLessThan(rounds, 1000)
        XCTAssertEqual(wakeups, 2, "超时后回退为一次通知加一次激活")
    }

    /// 为快速切换而拉起的第二个管理器发现已有管理器正在启动时，应等待后者就绪后转交原始浏览器请求。
    func testSecondManagerPassesRequestOn() {
        var pauses = 0
        var requesters: [Int32] = []
        let environment = launcherEnvironment(
            pid: 42, woken: { XCTFail("不应唤醒主窗口") }, requested: { _, _, requester in requesters.append(requester) },
            opened: { _ in XCTFail("管理器已在运行") }, isReady: { pauses == 3 }
        )
        XCTAssertTrue(ManagerLauncher.passOnQuickSwitcherRequest(workspace: workspace, environment: environment, pause: { pauses += 1 }))
        XCTAssertEqual(requesters, [77], "应转发原始发起浏览器的 PID，而非当前进程")
    }

    func testFocusReturnsToTheProcessThatAsked() throws {
        _ = NSApplication.shared
        let other = try XCTUnwrap(NSWorkspace.shared.runningApplications.first {
            $0.processIdentifier > 0 && $0.processIdentifier != getpid()
                && $0.processIdentifier != NSWorkspace.shared.frontmostApplication?.processIdentifier
        })
        let delegate = ManagerAppDelegate()
        delegate.startObservingWakeup(scope: workspace.managerWakeupScope)
        defer { delegate.stopObservingWakeup() }
        delegate.registerModel(ManagerModel(workspace: workspace, syncInitialLocalNetworkSnapshot: true))
        let switcher = try XCTUnwrap(delegate.quickSwitcher)
        ManagerLauncher.requestQuickSwitcher(scope: workspace.managerWakeupScope, pid: getpid(), requester: other.processIdentifier)
        spin(until: { switcher.isVisible })
        XCTAssertEqual(switcher.previousApplication?.processIdentifier, other.processIdentifier)
        switcher.toggle()

        // 刚为此请求拉起的管理器也必须保留发起浏览器 PID。
        let starting = ManagerAppDelegate()
        starting.toggleQuickSwitcher(requester: other.processIdentifier)
        starting.registerModel(ManagerModel(workspace: workspace, syncInitialLocalNetworkSnapshot: true))
        spin(until: { starting.quickSwitcher?.isVisible == true })
        XCTAssertEqual(starting.quickSwitcher?.previousApplication?.processIdentifier, other.processIdentifier)
        starting.toggleQuickSwitcher()
    }

    func testOnlyProblemsOfTheLaunchOpenTheMainWindow() throws {
        let profile = Profile(name: "a", mode: .persistent)
        try workspace.profiles.insert(profile)
        let model = ManagerModel(workspace: workspace, syncInitialLocalNetworkSnapshot: true)
        var opened = 0
        let switcher = QuickSwitcherController(model: model) { opened += 1 }
        // 未保存草稿时模型拒绝启动并报错，应拉起主窗展示错误。
        model.editor(for: profile).values.name = "changed"
        switcher.open(profile)
        XCTAssertNotNil(model.message)
        XCTAssertEqual(opened, 1)
        model.message = .init(title: "later", detail: "")
        XCTAssertEqual(opened, 1, "与本次启动无关的后续消息不应拉起主窗")
    }

    func testBrowserStartsManagerWithRequest() {
        var environments: [[String: String]] = []
        let environment = launcherEnvironment(
            pid: nil, woken: { XCTFail("未运行") }, requested: { _, _, _ in XCTFail("未运行") }, opened: { environments.append($0) }
        )
        ManagerLauncher.openOrWakeManager(workspace: workspace, request: .showQuickSwitcher, environment: environment)
        ManagerLauncher.openOrWakeManager(workspace: workspace, environment: environment)
        XCTAssertEqual(environments.map { $0[ManagerLauncher.quickSwitcherEnvironmentKey] }, [String(getpid()), nil],
                       "普通打开管理器不应继承旧的快速切换环境变量")
        XCTAssertEqual(environments.first.map { ManagerLauncher.forwardedEnvironment($0) },
                       [ManagerLauncher.quickSwitcherEnvironmentKey: String(getpid()), "SAFARIER_HOME": "/tmp/home"])
    }

    func testManagerShowsSwitcherOnRequestFromItsWorkspace() throws {
        _ = NSApplication.shared
        try workspace.profiles.insert(Profile(name: "a", mode: .persistent))
        let delegate = ManagerAppDelegate()
        var openedMainWindow = 0
        delegate.registerOpenWindow { openedMainWindow += 1 }
        delegate.registerModel(ManagerModel(workspace: workspace, syncInitialLocalNetworkSnapshot: true))
        delegate.startObservingWakeup(scope: workspace.managerWakeupScope)
        defer { delegate.stopObservingWakeup() }
        let switcher = try XCTUnwrap(delegate.quickSwitcher)

        func post(_ scope: String) {
            DistributedNotificationCenter.default().postNotificationName(
                ManagerWakeup.quickSwitcherNotificationName, object: scope, userInfo: nil, deliverImmediately: true)
        }
        post(workspace.managerWakeupScope + "-other")
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertFalse(switcher.isVisible)

        post(workspace.managerWakeupScope)
        spin(until: { switcher.isVisible })
        XCTAssertTrue(switcher.isVisible)
        XCTAssertEqual(openedMainWindow, 0)

        delegate.toggleQuickSwitcher()
        XCTAssertFalse(switcher.isVisible, "再次按相同快捷键应关闭面板")
    }

    func testRequestBeforeModelExistsIsKept() throws {
        _ = NSApplication.shared
        let delegate = ManagerAppDelegate()
        delegate.toggleQuickSwitcher()
        XCTAssertNil(delegate.quickSwitcher)
        delegate.registerModel(ManagerModel(workspace: workspace, syncInitialLocalNetworkSnapshot: true))
        spin(until: { delegate.quickSwitcher?.isVisible == true })
        XCTAssertEqual(delegate.quickSwitcher?.isVisible, true)
        delegate.toggleQuickSwitcher()
        XCTAssertEqual(delegate.quickSwitcher?.isVisible, false)
    }

    func testBrowserMenuOffersSwitcher() throws {
        _ = NSApplication.shared
        let windowMenu = try XCTUnwrap(BrowserMenu.make().items.first { $0.title == L10n.text("窗口") }?.submenu)
        let item = try XCTUnwrap(windowMenu.items.first { $0.action == #selector(BrowserActions.quickSwitchEnvironment(_:)) })
        XCTAssertEqual(item.keyEquivalent, "k")
        XCTAssertEqual(item.keyEquivalentModifierMask, [.command, .option])
        let session = try BrowserFixesTests.makeSession(Profile(name: "menu", mode: .ephemeral))
        XCTAssertTrue(session.validateMenuItem(item), "无可见浏览窗口时也应保持可用")
    }
}
