import AppKit
import Foundation
import SafarierCore

/// 判断刚启动的管理器是否需要重启自身以套用用户选择的界面语言。
/// 纯函数设计：所有外部依赖均通过参数传入，无需真正启动应用即可完整单测。
enum UILanguageLaunchPolicy {
    /// 上一次发起的语言重启记录。存入 UserDefaults，供新拉起的进程读取以判断是否出现循环。
    struct Attempt: Equatable {
        var language: String
        var date: Date
        /// 连续请求同一语言的次数。
        var count = 1

        static func next(_ language: String, after previous: Attempt?, now: Date) -> Attempt {
            let continues = previous.map { $0.isRecent(at: now) && UILanguageLaunchPolicy.same($0.language, language) } ?? false
            return Attempt(language: language, date: now, count: continues ? (previous?.count ?? 0) + 1 : 1)
        }

        func isRecent(at now: Date) -> Bool { abs(now.timeIntervalSince(date)) < UILanguageLaunchPolicy.attemptLifetime }
    }

    enum Decision: Equatable {
        case proceed
        /// 以目标语言启动新实例；nil 表示跟随系统。
        case relaunch(String?)
    }

    /// 足够覆盖首次慢启动，又足够短以便用户稍后手动重启时获得新的尝试机会。
    static let attemptLifetime: TimeInterval = 60

    /// 允许最多 2 次：不带语言参数的进程可能是丢失参数的子进程（不得死循环），
    /// 也可能是锁释放瞬间用户手动拉起的管理器（仍需切换到目标语言）。
    static let maximumAttempts = 2

    /// 将已保存的语言选择收敛到当前安装包实际内置的语言列表中。
    /// 若版本更新移除了某语言表，继续请求缺失语言会静默回退到开发语言（中文），因此此类记录视为“跟随系统”。
    static func effectiveLanguage(stored: String?, shipped: [String]) -> String? {
        guard let stored else { return nil }
        let wanted = normalized(stored)
        return shipped.first { normalized($0) == wanted }
    }

    /// 从启动参数中解析 `-AppleLanguages (xx, …)` 的首项语言；未携带时返回 nil。
    static func requestedLanguage(in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: "-AppleLanguages"), index + 1 < arguments.count else { return nil }
        let first = arguments[index + 1].split(separator: ",").first ?? ""
        let language = first.trimmingCharacters(in: CharacterSet(charactersIn: "()\"' \n\t"))
        return language.isEmpty ? nil : language
    }

    /// - Parameters:
    ///   - active: 当前进程实际生效的本地化标识。
    ///   - requested: 当前进程启动参数显式指定的语言。
    static func decision(
        stored: String?,
        shipped: [String],
        active: String?,
        requested: String?,
        lastAttempt: Attempt?,
        now: Date
    ) -> Decision {
        let wanted = effectiveLanguage(stored: stored, shipped: shipped)
        let recent = lastAttempt.flatMap { $0.isRecent(at: now) ? $0 : nil }

        if let requested {
            // 已经带语言参数启动：若不是我们刚发起的那次重启，则视为外部显式指定；
            // 若是我们发起的，只有在等待期间用户又切了新语言时才再次重启。
            guard let recent, same(requested, recent.language), !same(requested, wanted) else { return .proceed }
            return .relaunch(wanted)
        }
        guard let wanted, !same(wanted, active) else { return .proceed }
        if let recent, same(wanted, recent.language), recent.count >= maximumAttempts { return .proceed }
        return .relaunch(wanted)
    }

    /// 菜单中选中 `wanted` 后，当前运行中的管理器是否需要重启。
    static func needsRelaunch(wanted: String?, active: String?, requested: String?) -> Bool {
        guard let wanted else { return requested != nil }
        return !same(wanted, active)
    }

    static func same(_ lhs: String?, _ rhs: String?) -> Bool {
        lhs.map(normalized) == rhs.map(normalized)
    }

    private static func normalized(_ language: String) -> String {
        language.replacingOccurrences(of: "_", with: "-").lowercased()
    }
}

/// 将当前管理器无缝交接给新实例，确保任何失败场景下都不会让用户失去全部管理器窗口。
///
/// 新实例需要抢占 `manager.lock`，因此旧实例先释放锁；但“应用已打开”或“刚拿到锁”都不代表新实例已正常起窗：
/// 旧实例只在另一管理器明确回报就绪后才退出。若启动失败、新实例提前退出、卡死或超时，则回收锁并保持当前实例运行；
/// 之后迟到的新实例发现锁已被占用，会自动唤醒当前实例并自行退出。
@MainActor
final class UILanguageRelauncher {
    enum LaunchState: Equatable, Sendable {
        case pending
        case running(pid: Int32)
        case failed
    }

    enum Outcome: Equatable {
        case waiting
        /// 新管理器已就绪接管，当前实例可以退出。
        case handedOver
        /// 交接失败，当前实例继续作为唯一管理器运行。
        case failed
    }

    struct Environment {
        /// 当前已收敛到内置语言表中的目标语言。
        var wantedLanguage: () -> String?
        /// 文件系统异常导致根本无法持锁时为 false，此时退回到按启动回调判断。
        var ownsLock: () -> Bool
        var releaseLock: () -> Void
        /// 若期间已被其他进程拿走锁则返回 false。
        var reclaimLock: () -> Bool
        /// 最近一次拿锁的进程 PID（不触碰文件锁）。
        var lockOwner: () -> Int32?
        /// 另一个持锁且已宣告就绪的管理器 PID（不触碰文件锁）。
        var readyManager: () -> Int32?
        var isAlive: (Int32) -> Bool
        var lastAttempt: () -> UILanguageLaunchPolicy.Attempt?
        var recordAttempt: (UILanguageLaunchPolicy.Attempt?) -> Void
        /// 以指定标识启动新实例，并返回轮询其启动状态的闭包。
        var open: (_ language: String?, _ id: String) -> () -> LaunchState
        /// 撤销指定标识的新实例，使其无论何时启动完成都会自行退出。
        var revoke: (_ id: String) -> Void
        /// 礼貌终止（SIGTERM）或强制结束（SIGKILL）卡死的新实例。
        var terminate: (_ pid: Int32, _ force: Bool) -> Void
        var now: () -> Date
    }

    /// 覆盖首次慢启动（如 Gatekeeper 校验）；超时后回收锁并保活旧窗口。
    static let handoverTimeout: TimeInterval = 30
    /// 终止卡死新实例时先等待 SIGTERM 优雅退出的宽限时间。
    static let terminationGrace: TimeInterval = 2
    /// 即使 SIGKILL 也未及时退出时的兜底上限，避免旧窗口无限卡住。
    static let terminationTimeout: TimeInterval = 10

    private struct Launch {
        let id: String
        let state: () -> LaunchState
        let deadline: Date
        /// 锁不可用时为 false，此时以“应用已成功拉起”作为交接完成信号。
        let watchesLock: Bool
        /// 因新实例持锁卡死而开始向其发送退出信号的时间点。
        var stoppingSince: Date?
    }

    private let environment: Environment
    private var launch: Launch?
    /// 精确反映最近一次交接流程中是否对卡死新实例发出过 SIGKILL 强杀信号。
    private(set) var didForceKill = false

    init(environment: Environment) {
        self.environment = environment
    }

    var isBusy: Bool { launch != nil }

    /// 重启进行中时忽略重复触发，避免同时拉起两个新实例竞争单实例锁。
    /// - Parameters:
    ///   - language: 目标语言；nil 表示跟随系统。
    ///   - inheritedRelaunchID: 仅在启动期接力替换自身时透传原 `relaunchID`，保证撤回信号贯穿接力链；
    ///     已就绪进程从菜单再次发起切语言时必须传 nil，始终生成全新的 UUID，避免复用旧环境变量 ID。
    func begin(language: String?, inheritedRelaunchID: String? = nil) {
        guard launch == nil else { return }
        didForceKill = false
        let watchesLock = environment.ownsLock()
        // 必须先落盘再拉起新进程，确保新进程启动瞬间就能读到本次记录。
        environment.recordAttempt(language.map { .next($0, after: environment.lastAttempt(), now: environment.now()) })
        environment.releaseLock()
        let id = inheritedRelaunchID ?? UUID().uuidString
        launch = Launch(
            id: id,
            state: environment.open(language, id),
            deadline: environment.now().addingTimeInterval(Self.handoverTimeout),
            watchesLock: watchesLock
        )
    }

    /// 反复轮询直到返回 `.handedOver` 或 `.failed`。
    func poll() -> Outcome {
        guard let launch else { return .failed }
        let state = launch.state()
        if let since = launch.stoppingSince, case .running(let pid) = state, environment.isAlive(pid) {
            let elapsed = environment.now().timeIntervalSince(since)
            if elapsed >= Self.terminationTimeout { return stay() }
            if elapsed >= Self.terminationGrace, !didForceKill {
                didForceKill = true
                environment.terminate(pid, true)
            }
            return .waiting
        }
        if launch.watchesLock {
            // 任意其他存活且已就绪的管理器均可接管：我们拉起的实例可能因用户再次切换而自我替换。
            if let manager = environment.readyManager(), environment.isAlive(manager) { return finish(.handedOver) }
        } else if case .running = state {
            return finish(.handedOver)
        }

        switch state {
        case .failed:
            return giveUp(launch)
        case .running(let pid) where !environment.isAlive(pid):
            return giveUp(launch)
        case .pending, .running:
            return environment.now() < launch.deadline ? .waiting : giveUp(launch)
        }
    }

    /// 用户主动退出旧管理器时撤销尚未就绪的新实例，防止应用退出后又自己弹出来。
    func cancel() {
        guard let launch else { return }
        self.launch = nil
        environment.revoke(launch.id)
        environment.recordAttempt(nil)
        if case .running(let pid) = launch.state(), environment.isAlive(pid) { environment.terminate(pid, false) }
    }

    /// 失败交接期间用户是否已经改选了另一种语言。
    func choiceChanged(since language: String?) -> Bool {
        !UILanguageLaunchPolicy.same(environment.wantedLanguage(), language)
    }

    private func giveUp(_ launch: Launch) -> Outcome {
        // 锁正被其他进程持有：可能是正在初始化的管理器，先给足时间。
        guard environment.reclaimLock() else {
            guard environment.now() >= launch.deadline else { return .waiting }
            // 不是我们拉起的进程（例如用户手动打开，或新实例又替换了后继者）则不越权终止。
            guard case .running(let pid) = launch.state(), environment.isAlive(pid), environment.lockOwner() == pid else {
                return finish(.handedOver)
            }
            environment.terminate(pid, false)
            self.launch?.stoppingSince = environment.now()
            return .waiting
        }
        return stay()
    }

    private func stay() -> Outcome {
        // 本次未能走到语言生效阶段，不计入防循环次数，允许下次重试。
        environment.recordAttempt(nil)
        return finish(.failed)
    }

    private func finish(_ outcome: Outcome) -> Outcome {
        launch = nil
        return outcome
    }
}

extension UILanguageRelauncher {
    /// 由 LaunchServices 后台队列写入、主线程读取；启动期主队列尚未进入事件循环，不能依赖主队列派发。
    private final class LaunchStateBox: @unchecked Sendable {
        private let lock = NSLock()
        private var state = LaunchState.pending

        func set(_ newValue: LaunchState) {
            lock.lock()
            defer { lock.unlock() }
            state = newValue
        }

        func get() -> LaunchState {
            lock.lock()
            defer { lock.unlock() }
            return state
        }
    }

    static func liveEnvironment(workspace: SafarierWorkspace, bundle: URL) -> Environment {
        Environment(
            wantedLanguage: { UILanguage.effective() },
            ownsLock: { ManagerGUI.managerLock != nil },
            releaseLock: { ManagerGUI.releaseManagerLock() },
            reclaimLock: { ManagerGUI.acquireManagerLock(for: workspace) },
            lockOwner: { ManagerLock.lastOwnerPID(in: workspace.locksDirectory) },
            readyManager: {
                let pid = ManagerLock.readyPID(in: workspace.locksDirectory)
                return pid == getpid() ? nil : pid
            },
            isAlive: { kill($0, 0) == 0 || errno == EPERM },
            lastAttempt: { UILanguage.lastAttempt() },
            recordAttempt: { UILanguage.recordAttempt($0) },
            open: { language, id in
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.createsNewApplicationInstance = true
                configuration.arguments = UILanguage.launchArguments(for: language)
                configuration.activates = true
                var variables = ManagerLauncher.forwardedEnvironment(ProcessInfo.processInfo.environment)
                variables[UILanguage.relaunchIDKey] = id
                configuration.environment = variables
                let box = LaunchStateBox()
                NSWorkspace.shared.openApplication(at: bundle, configuration: configuration) { @Sendable app, error in
                    if let app, error == nil {
                        box.set(.running(pid: app.processIdentifier))
                    } else {
                        box.set(.failed)
                    }
                }
                return {
                    let state = box.get()
                    if state == .pending, let pid = UILanguage.announcedInstance(id), pid != getpid() {
                        return .running(pid: pid)
                    }
                    return state
                }
            },
            revoke: { UILanguage.revokeRelaunch($0) },
            terminate: { pid, force in
                guard pid != getpid() else { return }
                kill(pid, force ? SIGKILL : SIGTERM)
            },
            now: { Date() }
        )
    }
}
