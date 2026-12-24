import AppKit
import Foundation
import SafarierCore

/// 跨进程唤醒或拉起图形管理器：
/// 1. 管理器在同工作目录下存活时，发本机唤醒通知并激活该进程，避免双开；
/// 2. 管理器未运行（例如已被 ⌘Q 退出或仅由 CLI 拉起浏览器）时，在 `.app` 下以多实例模式启动新管理器，
///    裸二进制开发模式下回落为直接拉起当前可执行文件（无参数即进入图形管理器）。
@MainActor
enum ManagerLauncher {
    enum ActionResult: Equatable {
        case wokeRunningManager(pid: Int32)
        case launchedAppBundle(URL)
        case launchedRawExecutable(URL)
        case failed
        /// 之前的快速切换请求仍在等待正在启动中的管理器就绪。
        case requestPending
    }

    /// 唤醒或拉起管理器后希望执行的动作。
    enum Request {
        case showMainWindow
        case showQuickSwitcher
    }

    /// 通知刚启动的管理器直接弹出快速切换面板；运行中的管理器则走跨进程通知。值存放发起进程的 PID。
    static let quickSwitcherEnvironmentKey = "SAFARIER_QUICK_SWITCHER"

    struct Environment {
        var managerPID: () -> Int32?
        var isProcessAlive: (Int32) -> Bool
        var postWakeupNotification: (String) -> Void
        var activateProcess: (Int32) -> Bool
        var bundleURL: () -> URL
        var executableURL: () -> URL
        var processEnvironment: () -> [String: String]
        var openAppBundle: (URL, [String: String]) -> Void
        var spawnExecutable: (URL, [String: String]) throws -> Void
        var requestQuickSwitcher: @MainActor (_ scope: String, _ manager: Int32, _ requester: Int32) -> Void = {
            ManagerLauncher.requestQuickSwitcher(scope: $0, pid: $1, requester: $2)
        }
        /// 管理器仍在启动初始化阶段、尚未开始监听通知时返回 false。
        var isManagerReady: (Int32) -> Bool = { _ in true }
        var retryLater: (@escaping @MainActor () -> Void) -> Void = { retry in
            DispatchQueue.main.asyncAfter(deadline: .now() + ManagerLauncher.retryInterval) { MainActor.assumeIsolated { retry() } }
        }
    }

    static func liveEnvironment(workspace: SafarierWorkspace) -> Environment {
        Environment(
            managerPID: { workspace.managerPID() },
            isProcessAlive: { pid in
                guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
                return !app.isTerminated
            },
            postWakeupNotification: { scope in
                postWakeupNotification(scope: scope)
            },
            activateProcess: { pid in
                NSRunningApplication(processIdentifier: pid)?.activate(options: [.activateAllWindows]) ?? false
            },
            bundleURL: { Bundle.main.bundleURL },
            executableURL: { RunnerLauncher.currentExecutableURL() },
            processEnvironment: { ProcessInfo.processInfo.environment },
            openAppBundle: { bundle, env in
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.createsNewApplicationInstance = true
                configuration.activates = true
                configuration.environment = forwardedEnvironment(env)
                NSWorkspace.shared.openApplication(at: bundle, configuration: configuration) { _, _ in }
            },
            spawnExecutable: { executable, env in
                let process = Process()
                process.executableURL = executable
                process.arguments = []
                process.environment = env
                try process.run()
            },
            isManagerReady: { ManagerLock.readyPID(in: workspace.locksDirectory) == $0 }
        )
    }

    /// 拉起新实例时需要透传的环境变量白名单。
    static func forwardedEnvironment(_ environment: [String: String]) -> [String: String] {
        environment.filter { ["SAFARIER_HOME", quickSwitcherEnvironmentKey].contains($0.key) && !$0.value.isEmpty }
    }

    static func requester(in environment: [String: String]) -> Int32? {
        environment[quickSwitcherEnvironmentKey].flatMap { Int32($0) }
    }

    nonisolated private static let retryInterval: TimeInterval = 0.1
    /// 总时长约覆盖一次管理器自我替换重启的耗时。
    private static let maximumRetries = 300
    private static var isRequestPending = false

    /// 当为快速切换而启动的管理器发现已有另一管理器持锁（且后者可能仍在初始化）时，等待后者就绪后转交请求。
    /// 没有待转交请求或找不到目标管理器时返回 false。
    static func passOnQuickSwitcherRequest(
        workspace: SafarierWorkspace,
        environment: Environment? = nil,
        pause: () -> Void = { Thread.sleep(forTimeInterval: retryInterval) }
    ) -> Bool {
        let env = environment ?? liveEnvironment(workspace: workspace)
        guard let requester = Self.requester(in: env.processEnvironment()) else { return false }
        for _ in 0..<maximumRetries {
            guard let pid = env.managerPID() else { return false }
            if env.isManagerReady(pid) {
                env.requestQuickSwitcher(workspace.managerWakeupScope, pid, requester)
                return true
            }
            pause()
        }
        return false
    }

    static func requestQuickSwitcher(scope: String, pid: Int32, requester: Int32) {
        // 管理器先展示切换面板再自我激活；若此处提前激活，尚无可见窗口的管理器可能会先弹出主窗口。
        if !TestWindowPresentation.isQuietTesting, let app = NSRunningApplication(processIdentifier: pid) {
            NSApp?.yieldActivation(to: app)
        }
        DistributedNotificationCenter.default().postNotificationName(
            ManagerWakeup.quickSwitcherNotificationName,
            object: scope,
            userInfo: [ManagerWakeup.requesterKey: Int(requester)],
            deliverImmediately: true
        )
    }

    static func postWakeupNotification(scope: String) {
        DistributedNotificationCenter.default().postNotificationName(
            ManagerWakeup.notificationName,
            object: scope,
            userInfo: nil,
            deliverImmediately: true
        )
    }

    /// 供重复启动的管理器进程直接唤醒已有管理器。
    static func wakeExistingManager(pid: Int32?, workspace: SafarierWorkspace) {
        postWakeupNotification(scope: workspace.managerWakeupScope)
        if let pid, let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated {
            _ = app.activate(options: [.activateAllWindows])
        }
    }

    @discardableResult
    static func openOrWakeManager(
        workspace: SafarierWorkspace,
        request: Request = .showMainWindow,
        environment: Environment? = nil
    ) -> ActionResult {
        // 等待就绪期间再次按快捷键会直接把刚打开的切换面板又关掉。
        if request == .showQuickSwitcher, isRequestPending { return .requestPending }
        return openOrWakeManager(workspace: workspace, request: request, environment: environment, retries: maximumRetries)
    }

    private static func openOrWakeManager(
        workspace: SafarierWorkspace,
        request: Request,
        environment: Environment?,
        retries: Int
    ) -> ActionResult {
        let env = environment ?? liveEnvironment(workspace: workspace)
        let scope = workspace.managerWakeupScope

        if let pid = env.managerPID(), env.isProcessAlive(pid) {
            if request == .showQuickSwitcher, env.isManagerReady(pid) {
                env.requestQuickSwitcher(scope, pid, getpid())
            } else if request == .showQuickSwitcher, retries > 0 {
                isRequestPending = true
                env.retryLater {
                    isRequestPending = false
                    _ = openOrWakeManager(workspace: workspace, request: request, environment: environment, retries: retries - 1)
                }
                return .requestPending
            } else {
                env.postWakeupNotification(scope)
                _ = env.activateProcess(pid)
            }
            return .wokeRunningManager(pid: pid)
        }

        var currentEnv = env.processEnvironment()
        currentEnv[quickSwitcherEnvironmentKey] = request == .showQuickSwitcher ? String(getpid()) : nil
        let bundle = env.bundleURL()
        if bundle.pathExtension == "app" {
            env.openAppBundle(bundle, currentEnv)
            return .launchedAppBundle(bundle)
        }

        let executable = env.executableURL()
        do {
            try env.spawnExecutable(executable, currentEnv)
            return .launchedRawExecutable(executable)
        } catch {
            return .failed
        }
    }
}
