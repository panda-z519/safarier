import AppKit
import SwiftUI
import SafarierCore

/// 图形管理器入口：不带子命令运行（双击 .app、从访达打开、终端里直接运行）时进入这里。
@MainActor
enum ManagerGUI {
    /// 单实例文件锁：进程存活期间持有，退出或重启拉起新实例前释放。
    private(set) static var managerLock: ManagerLock?

    static func start() -> Never {
        if UILanguage.isRevoked() { exit(0) }
        UILanguage.announceInstance()
        let workspace: SafarierWorkspace
        do {
            workspace = try SafarierWorkspace.default()
            ManagerApp.workspace = workspace
        } catch {
            ManagerCLI.printError(L10n.text("无法打开元数据目录：%@", String(describing: error)))
            exit(1)
        }
        guard acquireManagerLock(for: workspace, onAlreadyRunning: { pid in
            guard !ManagerLauncher.passOnQuickSwitcherRequest(workspace: workspace) else { return }
            ManagerLauncher.wakeExistingManager(pid: pid, workspace: workspace)
        }) else {
            exit(0)
        }
        // 保存的界面语言要在建窗口前套用：没按它启动过就带 -AppleLanguages 重启自己。
        // 放在拿锁之后，确保双开时只唤醒运行中的管理器，不会先自我重启。
        guard UILanguage.applyAtLaunch(workspace: workspace) else { exit(0) }
        _ = try? AgentSkillGuide.install()
        ManagerApp.main()
        releaseManagerLock()
        exit(0)
    }

    /// 抢占同工作目录的管理器单实例锁；已被其他管理器持有时回调 `onAlreadyRunning` 并返回 false。
    @discardableResult
    static func acquireManagerLock(
        for workspace: SafarierWorkspace,
        onAlreadyRunning: ((Int32?) -> Void)? = nil
    ) -> Bool {
        if managerLock != nil { return true }
        do {
            managerLock = try ManagerLock.acquire(in: workspace.locksDirectory)
            // 切语言交接失败后回收锁：当前实例早已完成初始化，立即重新上报就绪状态。
            if hasFinishedStarting { managerLock?.markReady() }
            return true
        } catch ManagerLockError.alreadyRunning(let pid) {
            onAlreadyRunning?(pid)
            return false
        } catch {
            // 文件系统异常不阻断界面启动。
            return true
        }
    }

    /// 界面已初始化且开始监听跨进程请求：等待被替代的旧管理器可以安全退出了。
    static func finishedStarting() {
        if UILanguage.isRevoked() { exit(0) }
        hasFinishedStarting = true
        managerLock?.markReady()
    }

    private static var hasFinishedStarting = false

    /// 重启拉起新实例或退出前释放单实例锁，避免新实例误判双开。
    static func releaseManagerLock() {
        managerLock?.release()
        managerLock = nil
    }

    /// 在释放锁后执行重启启动；若启动失败则尝试重新拿回单实例锁。
    static func withLockReleasedForRelaunch(
        workspace: SafarierWorkspace?,
        launch: () throws -> Void
    ) rethrows {
        releaseManagerLock()
        do {
            try launch()
        } catch {
            if let workspace { _ = acquireManagerLock(for: workspace) }
            throw error
        }
    }

    /// 关闭所有会拦截 `NSApp.terminate(nil)` 的模态窗口与附属 sheet（按由内到外的顺序摘除，防嵌套残留）。
    static func dismissBlockingSheetsAndModals(in app: NSApplication? = nil) {
        let application = app ?? NSApp
        guard let application else { return }
        if application.modalWindow != nil {
            application.abortModal()
        }
        for window in application.windows {
            window.preventsApplicationTerminationWhenModal = false
            dismissAttachedSheets(on: window)
        }
    }

    private static func dismissAttachedSheets(on window: NSWindow) {
        var seen: Set<ObjectIdentifier> = [ObjectIdentifier(window)]
        dismissSheetsRecursively(on: window, seen: &seen)
    }

    private static func dismissSheetsRecursively(on window: NSWindow, seen: inout Set<ObjectIdentifier>) {
        // 同时覆盖正在展示的 attachedSheet 与 window.sheets 中排队等待的 sheet，从最内层向外逐一摘除。
        var children: [NSWindow] = window.sheets
        if let attached = window.attachedSheet, !children.contains(where: { $0 === attached }) {
            children.append(attached)
        }
        for sheet in children.reversed() {
            guard seen.insert(ObjectIdentifier(sheet)).inserted else { continue }
            dismissSheetsRecursively(on: sheet, seen: &seen)
            window.endSheet(sheet)
            sheet.orderOut(nil)
        }
    }

    /// 重启拉起新实例后结束旧进程：先摘除会阻断退出的 sheet/模态窗，再走正常 `NSApp?.terminate(nil)`；
    /// 若 `terminate` 仍意外返回，兜底释放单实例锁并退出，避免新旧两个管理器同时存活。
    static func terminateForRelaunch(
        dismissUI: (() -> Void)? = nil,
        terminate: (() -> Void)? = nil,
        fallbackExit: (() -> Void)? = nil
    ) {
        if let dismissUI {
            dismissUI()
        } else {
            dismissBlockingSheetsAndModals()
        }
        if let terminate {
            terminate()
        } else {
            NSApp?.terminate(nil)
        }
        releaseManagerLock()
        if let fallbackExit {
            fallbackExit()
        } else {
            exit(0)
        }
    }

    static func showAgentSetup() {
        let alert = NSAlert()
        alert.messageText = L10n.text("AI Agent 接入")
        do {
            _ = try AgentSkillGuide.install()
            alert.informativeText = L10n.text("已同步 safarier-browser Skill 到 Claude Code 与 Codex 的技能目录。重新加载 Agent 的技能列表后，即可操作环境、填表和截图。其他客户端可导入指南。\n\n遇到验证码或需要确认的步骤，可用 agent focus 切回窗口人工完成。")
        } catch {
            alert.informativeText = L10n.text("Skill 同步失败：%@\n可拷贝指南后手动导入。", error.localizedDescription)
        }
        alert.addButton(withTitle: L10n.text("拷贝接入指南"))
        alert.addButton(withTitle: L10n.text("关闭"))
        if alert.runModal() == .alertFirstButtonReturn {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(AgentSkillGuide.markdown, forType: .string)
        }
    }
}

struct ManagerApp: App {
    static let mainWindowID = "manager"

    /// `ManagerGUI.start()` 在调用 `main()` 之前设置。
    static var workspace: SafarierWorkspace!

    @NSApplicationDelegateAdaptor(ManagerAppDelegate.self) private var appDelegate
    @StateObject private var model: ManagerModel
    @Environment(\.openWindow) private var openWindow

    init() {
        let managerModel = ManagerModel(workspace: ManagerApp.workspace)
        // 在主窗出现前立即绑定菜单控制器，避免 `.onAppear` 之前触发菜单造成状态漂移。
        UpdateChannelMenuController.shared.bind(model: managerModel)
        _model = StateObject(wrappedValue: managerModel)
    }

    var body: some Scene {
        Window("Safarier", id: Self.mainWindowID) {
            SafarierAppView(model: model)
                .frame(minWidth: 860, minHeight: 540)
                .background(ManagerWindowTracker { window in
                    appDelegate.trackMainWindow(window)
                })
                .onAppear {
                    appDelegate.registerModel(model)
                    appDelegate.registerOpenWindow { openWindow(id: Self.mainWindowID) }
                }
        }
        .defaultSize(width: 1080, height: 700)
        .windowResizability(.contentMinSize)
        .commands {
            SidebarCommands()
            CommandGroup(replacing: .appInfo) {
                Button("关于 Safarier") { model.showAbout() }
                Button("检查更新…") { model.checkForUpdatesManually() }
                    .disabled(model.isInstallingUpdate)
            }
            CommandGroup(replacing: .help) {
                Button("Safarier GitHub 主页") { AboutAndUpdateController.openGitHub() }
                Button("查看最新版本 (GitHub Releases)") { model.openReleasesPage() }
                Button("反馈问题 (GitHub Issues)") { AboutAndUpdateController.openIssues() }
            }
            CommandGroup(replacing: .newItem) {
                Button("新建环境…") { model.sheet = .newProfile() }
                    .keyboardShortcut("n")
                Button("添加订阅…") { model.sheet = .newSubscription }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                Button("添加代理…") { model.sheet = .newProxy }
            }
            CommandGroup(after: .pasteboard) {
                Divider()
                Button("查找环境…") {
                    appDelegate.registerOpenWindow { openWindow(id: Self.mainWindowID) }
                    appDelegate.showMainWindow()
                    model.wantsSearchFocus = true
                }
                .keyboardShortcut("f")
                .disabled(model.sheet != nil)
            }
            CommandMenu("环境") {
                Button("快速切换环境…") {
                    appDelegate.registerModel(model)
                    appDelegate.toggleQuickSwitcher()
                }
                .keyboardShortcut("k", modifiers: [.command, .option])
                Divider()
                Button("启动浏览器") { model.selectedProfile.map(model.launch) }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(model.selectedProfile.map { model.runState($0.id) != .stopped } ?? true)
                Button("复制环境") { model.selectedProfile.map { _ = model.duplicate($0) } }
                    .keyboardShortcut("d", modifiers: .command)
                    .disabled(model.selectedProfile == nil)
                Divider()
                Button("刷新全部订阅") { model.refreshAllSubscriptions() }
                    .disabled(model.subscriptions.isEmpty)
                Button("重新读取数据") { model.reload() }
                    .keyboardShortcut("r")
            }
            CommandMenu("AI Agent") {
                Button("AI Agent 接入…") { ManagerGUI.showAgentSetup() }
            }
            CommandGroup(after: .windowArrangement) {
                Button("打开环境管理器") {
                    appDelegate.registerOpenWindow { openWindow(id: Self.mainWindowID) }
                    appDelegate.showMainWindow()
                }
                .keyboardShortcut("0", modifiers: [.command, .option])
                // 每个环境的浏览器是独立进程：⌘` 在管理器和正在运行的浏览器窗口之间轮换（中文输入法下的 ⌘· 由 ManagerAppDelegate 接住）。
                Button("循环显示浏览器窗口") {
                    if !WindowCycler.activateOtherSafarier(forward: true) { NSSound.beep() }
                }
                .keyboardShortcut("`", modifiers: .command)
            }
        }
    }
}

/// 只读捕获 SwiftUI 主窗口引用，不覆盖 SwiftUI 内部维护的 `NSWindow.delegate`。
private struct ManagerWindowTracker: NSViewRepresentable {
    let onWindow: @MainActor (NSWindow) -> Void

    func makeNSView(context: Context) -> TrackerView {
        let view = TrackerView()
        view.onWindow = onWindow
        return view
    }

    func updateNSView(_ nsView: TrackerView, context: Context) {
        nsView.onWindow = onWindow
        if let window = nsView.window { onWindow(window) }
    }

    final class TrackerView: NSView {
        var onWindow: (@MainActor (NSWindow) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { onWindow?(window) }
        }
    }
}

@MainActor
final class ManagerAppDelegate: NSObject, NSApplicationDelegate {
    private var keyMonitor: Any?
    private var wakeupObserver: NSObjectProtocol?
    private var openMainWindowHandler: (@MainActor () -> Void)?
    private weak var trackedMainWindow: NSWindow?
    private var hasFinishedLaunching = false
    private(set) var quickSwitcher: QuickSwitcherController?
    /// 请求在模型初始化完成前抵达时的待处理标记。
    private var wantsQuickSwitcher = false
    private var quickSwitcherRequester: Int32?
    private var quickSwitcherObserver: NSObjectProtocol?

    func registerModel(_ model: ManagerModel) {
        guard quickSwitcher == nil else { return }
        quickSwitcher = QuickSwitcherController(model: model) { [weak self] in self?.showMainWindow() }
        guard wantsQuickSwitcher else { return }
        wantsQuickSwitcher = false
        // 主窗口此刻正在展示并可能抢回焦点，延后到下一轮主循环弹出切换面板。
        DispatchQueue.main.async { [weak self] in
            self?.quickSwitcher?.show(returningTo: self?.quickSwitcherRequester)
        }
    }

    /// `requester` 为发起请求的浏览器进程 PID，按 Esc 关闭面板时把焦点交还给它。
    func toggleQuickSwitcher(requester: Int32? = nil) {
        if let quickSwitcher {
            quickSwitcher.toggle(returningTo: requester)
        } else {
            wantsQuickSwitcher = true
            quickSwitcherRequester = requester
        }
    }

    func registerOpenWindow(_ action: @escaping @MainActor () -> Void) {
        openMainWindowHandler = action
    }

    func trackMainWindow(_ window: NSWindow) {
        trackedMainWindow = window
        // 主窗口首次挂载时 SwiftUI 可能同步完成主菜单建构，顺手幂等补检一次注入。
        AppMenuSubmenuInjector.shared.install()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // 终端里直接运行裸二进制（没有 Info.plist）时，默认不进 Dock，窗口也不会到前台。
        TestWindowPresentation.setActivationPolicy(.regular)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        hasFinishedLaunching = true
        if let requester = ManagerLauncher.requester(in: ProcessInfo.processInfo.environment) {
            // 后续从本管理器启动的浏览器进程会继承环境变量，立即清除避免继续透传请求。
            unsetenv(ManagerLauncher.quickSwitcherEnvironmentKey)
            toggleQuickSwitcher(requester: requester)
        }
        // SwiftUI 的 Commands 会把嵌套二级菜单摊平，语言与更新通道二级菜单统一用 AppKit 插进 App 菜单；
        // 启动完成即刻注册并主动幂等注入，若此时主菜单尚未就绪，由注入器主队列退避重试 + 通知观察者兜底，
        // 并在下一拍 runloop 再次幂等校验，确保纯后台冷启动无事件流时也稳定落地。
        LanguageMenuController.shared.install()
        UpdateChannelMenuController.shared.install()
        AppMenuSubmenuInjector.shared.install()
        DispatchQueue.main.async {
            AppMenuSubmenuInjector.shared.install()
        }
        TestWindowPresentation.activateApp(ignoringOtherApps: true)
        if let workspace = ManagerApp.workspace {
            startObservingWakeup(scope: workspace.managerWakeupScope)
        }
        DispatchQueue.main.async { ManagerGUI.finishedStarting() }
        // SwiftUI 菜单不能放隐藏的备用快捷键：⌘·（中文输入法下的 ⌘`）和 ⇧⌘` 等反向组合在这里接住。⌘` 本身交给菜单。
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard let forward = WindowCycler.direction(for: event),
                  !(forward && event.charactersIgnoringModifiers == "`") else { return event }
            MainActor.assumeIsolated {
                if !WindowCycler.activateOtherSafarier(forward: forward) { NSSound.beep() }
            }
            return nil
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        UILanguage.cancelPendingRelaunch()
        stopObservingWakeup()
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        ManagerGUI.releaseManagerLock()
    }

    /// 遵循 macOS 原生惯例：关掉主窗口后管理器留在后台，随时可再次唤醒；⌘Q 才退出。
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag || !hasVisibleMainWindow {
            showMainWindow()
        }
        return true
    }

    /// 从浏览器按 ⌘` 切回隐藏中的管理器进程时，自动把主窗口重新拉出来。
    func applicationDidBecomeActive(_ notification: Notification) {
        guard hasFinishedLaunching, !hasVisibleMainWindow, quickSwitcher?.isVisible != true else { return }
        showMainWindow()
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        let item = NSMenuItem(title: L10n.text("打开环境管理器"), action: #selector(openManagerFromDock(_:)), keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        return menu
    }

    @objc func openManagerFromDock(_ sender: Any?) {
        showMainWindow()
    }

    /// 监听同工作目录的本机唤醒通知，供浏览器进程或重复启动的管理器唤出主窗。
    func startObservingWakeup(scope: String) {
        stopObservingWakeup()
        wakeupObserver = DistributedNotificationCenter.default().addObserver(
            forName: ManagerWakeup.notificationName,
            object: scope,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.showMainWindow()
            }
        }
        quickSwitcherObserver = DistributedNotificationCenter.default().addObserver(
            forName: ManagerWakeup.quickSwitcherNotificationName,
            object: scope,
            queue: .main
        ) { [weak self] notification in
            let requester = notification.userInfo?[ManagerWakeup.requesterKey] as? Int
            MainActor.assumeIsolated {
                self?.toggleQuickSwitcher(requester: requester.flatMap { Int32(exactly: $0) })
            }
        }
    }

    func stopObservingWakeup() {
        if let quickSwitcherObserver {
            DistributedNotificationCenter.default().removeObserver(quickSwitcherObserver)
            self.quickSwitcherObserver = nil
        }
        if let wakeupObserver {
            DistributedNotificationCenter.default().removeObserver(wakeupObserver)
            self.wakeupObserver = nil
        }
    }

    var hasVisibleMainWindow: Bool {
        if let window = trackedMainWindow, window.isVisible, !window.isMiniaturized {
            return true
        }
        return NSApp.windows.contains { $0.isVisible && !$0.isMiniaturized && $0.canBecomeMain && !($0 is NSPanel) && !$0.isSheet }
    }

    /// 统一唤出主管理窗口：已有窗口直接前置/取消最小化，已关闭时经 SwiftUI `openWindow` 重新打开。
    func showMainWindow() {
        NSApp.unhide(nil)
        TestWindowPresentation.activateApp(ignoringOtherApps: true)
        if let window = trackedMainWindow, window.isVisible || window.isMiniaturized {
            if window.isMiniaturized { window.deminiaturize(nil) }
            TestWindowPresentation.present(window)
            return
        }
        if let openMainWindowHandler {
            openMainWindowHandler()
            DispatchQueue.main.async { [weak self] in
                if let window = self?.trackedMainWindow {
                    TestWindowPresentation.present(window)
                }
                TestWindowPresentation.activateApp(ignoringOtherApps: true)
            }
        } else if let window = trackedMainWindow {
            TestWindowPresentation.present(window)
        }
    }
}
