import CryptoKit
import Foundation
import WebKit
import SafarierCore

/// 第 4 层 Safari 扩展引擎装载预检的结构化结果。
public struct WebExtensionPreflightReport: Equatable, Sendable {
    /// 阻断入库的脱敏失败原因；为 `nil` 表示当前系统 Safari 扩展引擎成功装载且无致命解析错误。
    public let blockingError: String?
    /// 解析期捕获到的非致命诊断告警（均已经过本地敏感路径脱敏并按序去重），供上层降级展示。
    public let warnings: [String]

    /// 是否存在阻断入库的致命引擎错误。
    public var isBlocked: Bool { blockingError != nil }

    public init(blockingError: String? = nil, warnings: [String] = []) {
        self.blockingError = blockingError
        self.warnings = warnings
    }
}

/// 第 4 层 Safari 扩展引擎装载预检器：仅调用苹果公开 `WKWebExtension(resourceBaseURL:)`，
/// 在不写入正式扩展库、不挂载浏览器会话的前提下验证当前系统 WebKit 能否成功解析并装载扩展资源。
/// 所有抛出的错误与 `WKWebExtension.errors` 均经过本地敏感路径脱敏处理，绝不暴露本机目录路径。
public enum WebExtensionPreflightValidator: Sendable {
    /// 执行结构化第 4 层引擎预检，区分致命阻断错误（`blockingError`）与非致命解析告警（`warnings`）。
    @MainActor
    public static func validateDetailed(resourceRoot: URL) async -> WebExtensionPreflightReport {
        if #available(macOS 15.4, *) {
            do {
                let ext = try await WKWebExtension(resourceBaseURL: resourceRoot)
                let report = classifyExtensionErrors(ext.errors)
                if report.blockingError == nil,
                   ext.manifest.isEmpty || (ext.manifestVersion != 2 && ext.manifestVersion != 3) {
                    let detail = report.warnings.first ?? L10n.text("当前 Safari 扩展引擎无法装载该扩展包")
                    return WebExtensionPreflightReport(
                        blockingError: L10n.text("Safari 引擎预检失败：%@", detail),
                        warnings: report.warnings
                    )
                }
                return report
            } catch {
                let sanitized = WebExtensionRuntime.describe(error)
                let detail = sanitized.isEmpty ? L10n.text("当前 Safari 扩展引擎无法装载该扩展包") : sanitized
                return WebExtensionPreflightReport(
                    blockingError: L10n.text("Safari 引擎预检失败：%@", detail),
                    warnings: []
                )
            }
        } else {
            return WebExtensionPreflightReport(
                blockingError: L10n.text("当前 macOS 版本低于原生 Safari 扩展运行要求（需 macOS 15.4 及以上）"),
                warnings: []
            )
        }
    }

    /// 兼容旧签名预检入口：返回 `nil` 表示预检通过；返回非空脱敏字符串表示阻断原因。
    @MainActor
    public static func validate(resourceRoot: URL) async -> String? {
        let report = await validateDetailed(resourceRoot: resourceRoot)
        return report.blockingError
    }

    /// 对 `WKWebExtension.errors` 按错误码分级并统一脱敏去重。
    @available(macOS 15.4, *)
    internal static func classifyExtensionErrors(_ errors: [Error]) -> WebExtensionPreflightReport {
        guard !errors.isEmpty else {
            return WebExtensionPreflightReport()
        }
        var blockingMessages: [String] = []
        var warningMessages: [String] = []
        var seenBlocking = Set<String>()
        var seenWarnings = Set<String>()

        for error in errors {
            let sanitized = WebExtensionRuntime.describe(error)
            guard !sanitized.isEmpty else { continue }
            if isFatalPreflightError(error) {
                if seenBlocking.insert(sanitized).inserted {
                    blockingMessages.append(sanitized)
                }
            } else {
                if seenWarnings.insert(sanitized).inserted {
                    warningMessages.append(sanitized)
                }
            }
        }

        let blockingError: String?
        if let firstFatal = blockingMessages.first {
            blockingError = L10n.text("Safari 引擎预检失败：%@", firstFatal)
        } else {
            blockingError = nil
        }
        return WebExtensionPreflightReport(blockingError: blockingError, warnings: warningMessages)
    }

    /// 判定 `WKWebExtension.errors` 中的错误是否属于致命解析/缺失资源错误（应直接阻断入库）。
    @available(macOS 15.4, *)
    private static func isFatalPreflightError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain || nsError.domain == NSPOSIXErrorDomain {
            return true
        }
        guard nsError.domain == WKWebExtension.errorDomain,
              let code = WKWebExtension.Error.Code(rawValue: nsError.code) else {
            return false
        }
        switch code {
        case .resourceNotFound,
             .invalidResourceCodeSignature,
             .invalidManifest,
             .unsupportedManifestVersion,
             .invalidBackgroundPersistence,
             .invalidArchive:
            return true
        case .invalidManifestEntry,
             .invalidDeclarativeNetRequestEntry,
             .unknown:
            return false
        @unknown default:
            return false
        }
    }
}

/// 单条已导入扩展在当前浏览器会话中的运行状态。
/// 扩展包的解析与拷贝由 `SafarierWorkspace` 负责；本模块仅管理 WebKit 扩展控制器与上下文生命周期。
public enum WebExtensionLoadState: Equatable, Sendable {
    case pending
    case loaded
    case failed(String)
}

/// 单条扩展在当前会话中的只读快照，供上层界面跨并发边界安全展示。
public struct WebExtensionSnapshot: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public let displayName: String
    public let version: String
    public let manifestVersion: Double
    public let state: WebExtensionLoadState
    public let hasOptionsPage: Bool
    public let hasAction: Bool
    public let runtimeErrors: [String]

    public init(
        id: UUID,
        name: String,
        displayName: String,
        version: String,
        manifestVersion: Double,
        state: WebExtensionLoadState,
        hasOptionsPage: Bool,
        hasAction: Bool,
        runtimeErrors: [String] = []
    ) {
        self.id = id
        self.name = name
        self.displayName = displayName
        self.version = version
        self.manifestVersion = manifestVersion
        self.state = state
        self.hasOptionsPage = hasOptionsPage
        self.hasAction = hasAction
        self.runtimeErrors = runtimeErrors
    }
}

@MainActor
public protocol WebExtensionRuntimeProtocol: AnyObject {
    var states: [UUID: WebExtensionLoadState] { get }
    var onStateChange: (@MainActor () -> Void)? { get set }
    func waitUntilSettled() async
    func load(_ record: SafarierExtensionRecord) async
    func reload(_ record: SafarierExtensionRecord) async
    func unload(_ recordID: UUID)
    func removeExtensionData(for recordID: UUID) async
    func pruneOrphanedExtensionData(keeping validRecordIDs: Set<UUID>) async
    func shutdown()
    func runtimeErrors(for recordID: UUID) -> [String]
    func setInspectable(_ inspectable: Bool)
    func loadedRecordIDs() -> [UUID]
    func snapshots() -> [WebExtensionSnapshot]
}

public extension WebExtensionRuntimeProtocol {
    func pruneOrphanedExtensionData(keeping validRecordIDs: Set<UUID>) async {}
    func shutdown() {}

    /// 等待当前环境已安排的扩展及其后台脚本就绪，或在超过 `timeout` 秒或当前任务被取消后及时返回（供启动页签延迟打开调用）。
    /// - Returns: 在超时与取消前收敛完成返回 `true`，达到超时上限或任务被取消返回 `false`。
    @discardableResult
    @MainActor
    func waitUntilBackgroundReady(timeout: TimeInterval = 5.0) async -> Bool {
        if Task.isCancelled {
            return false
        }
        let clampedTimeout = min(max(0, timeout), 3_600)
        let state = BackgroundWaitTimeoutState()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: false)
                    return
                }
                state.start(continuation: continuation) {
                    let waitTask = Task { @MainActor in
                        await self.waitUntilSettled()
                        guard !Task.isCancelled else { return }
                        state.complete(ready: true)
                    }
                    let timeoutTask = Task { @MainActor in
                        if clampedTimeout > 0 {
                            try? await Task.sleep(nanoseconds: UInt64(clampedTimeout * 1_000_000_000))
                        }
                        guard !Task.isCancelled else { return }
                        state.complete(ready: false)
                    }
                    return (waitTask, timeoutTask)
                }
            }
        } onCancel: {
            Task { @MainActor in
                state.cancel()
            }
        }
    }
}

/// 协调 `waitUntilBackgroundReady(timeout:)` 的单次完成、取消与双任务互取消状态。
@MainActor
fileprivate final class BackgroundWaitTimeoutState {
    private var continuation: CheckedContinuation<Bool, Never>?
    private var waitTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var isCancelled = false

    func start(
        continuation: CheckedContinuation<Bool, Never>,
        launchTasks: () -> (waitTask: Task<Void, Never>, timeoutTask: Task<Void, Never>)
    ) {
        guard !isCancelled else {
            continuation.resume(returning: false)
            return
        }
        self.continuation = continuation
        let tasks = launchTasks()
        self.waitTask = tasks.waitTask
        self.timeoutTask = tasks.timeoutTask
        if self.continuation == nil {
            tasks.waitTask.cancel()
            tasks.timeoutTask.cancel()
        }
    }

    func cancel() {
        isCancelled = true
        complete(ready: false)
    }

    func complete(ready: Bool) {
        guard let pending = continuation else { return }
        continuation = nil
        waitTask?.cancel()
        timeoutTask?.cancel()
        waitTask = nil
        timeoutTask = nil
        pending.resume(returning: ready)
    }
}

/// 一次性后台脚本就绪等待句柄：在 WebKit 回调返回或上下文被卸载二者先到时唤醒，绝不永久挂起。
@MainActor
public final class BackgroundWait {
    private var continuation: CheckedContinuation<(any Error)?, Never>?
    public private(set) var isFinished: Bool = false

    public init(_ continuation: CheckedContinuation<(any Error)?, Never>) {
        self.continuation = continuation
    }

    /// 结束本次等待并最多恢复一次 continuation。
    public func finish(_ error: (any Error)? = nil) {
        guard !isFinished else { return }
        isFinished = true
        continuation?.resume(returning: error)
        continuation = nil
    }
}

@MainActor
@available(macOS 15.4, *)
public final class WebExtensionRuntime: WebExtensionRuntimeProtocol {
    /// 跨隔离边界安全管理 `WKWebExtensionContext.errorsDidUpdateNotification` 观察者令牌，
    /// 确保在卸载与 `deinit` 时可靠移除观察者，不产生内存泄漏或主隔离告警。
    private final class ContextErrorObserverRegistry: @unchecked Sendable {
        private let lock = NSLock()
        private var tokens: [UUID: NSObjectProtocol] = [:]

        func setObserver(_ token: NSObjectProtocol, for recordID: UUID) {
            let previous: NSObjectProtocol?
            lock.lock()
            previous = tokens.updateValue(token, forKey: recordID)
            lock.unlock()
            if let previous {
                NotificationCenter.default.removeObserver(previous)
            }
        }

        func removeObserver(for recordID: UUID) {
            let removed: NSObjectProtocol?
            lock.lock()
            removed = tokens.removeValue(forKey: recordID)
            lock.unlock()
            if let removed {
                NotificationCenter.default.removeObserver(removed)
            }
        }

        func removeAll() {
            let all: [NSObjectProtocol]
            lock.lock()
            all = Array(tokens.values)
            tokens.removeAll()
            lock.unlock()
            for token in all {
                NotificationCenter.default.removeObserver(token)
            }
        }

        deinit {
            removeAll()
        }
    }

    /// 跨隔离边界安全管理启动任务与 `waitUntilSettled` 续体，确保 `shutdown()` 与 `deinit` 均能可靠取消任务并恢复续体，杜绝 Swift continuation 泄漏。
    private final class LifecycleWaiterBox: @unchecked Sendable {
        private let lock = NSLock()
        private var loadTask: Task<Void, Never>?
        private var settledContinuations: [UUID: CheckedContinuation<Void, Never>] = [:]

        func hasLoadTask() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return loadTask != nil
        }

        func setLoadTask(_ task: Task<Void, Never>?) {
            let previous: Task<Void, Never>?
            lock.lock()
            previous = loadTask
            loadTask = task
            lock.unlock()
            previous?.cancel()
        }

        func cancelLoadTask() {
            let existing: Task<Void, Never>?
            lock.lock()
            existing = loadTask
            loadTask = nil
            lock.unlock()
            existing?.cancel()
        }

        func insertWaiter(_ continuation: CheckedContinuation<Void, Never>, id: UUID) {
            lock.lock()
            settledContinuations[id] = continuation
            lock.unlock()
        }

        func removeWaiter(id: UUID) -> CheckedContinuation<Void, Never>? {
            lock.lock()
            defer { lock.unlock() }
            return settledContinuations.removeValue(forKey: id)
        }

        func drainAllWaiters() -> [CheckedContinuation<Void, Never>] {
            lock.lock()
            let all = Array(settledContinuations.values)
            settledContinuations.removeAll()
            lock.unlock()
            return all
        }

        deinit {
            cancelLoadTask()
            let waiters = drainAllWaiters()
            for waiter in waiters {
                waiter.resume()
            }
        }
    }

    /// 宿主与 Apple WKWebExtension 明确未实现的跨浏览器专属 API 名称集合（直接复用 Core 单一权威真源）。
    public static let defaultUnsupportedChromeAPIs: Set<String> = WebExtensionUnsupportedAPI.runtimeAPINames

    /// 传入 `WKWebExtensionContext.unsupportedAPIs` 的完整禁用声明（直接复用 Core 单一权威真源，
    /// 包含短名以及 `browser.*` / `chrome.*` 命名空间路径），让扩展可通过标准特性探测优雅降级。
    public static let defaultUnsupportedAPIs: Set<String> = WebExtensionUnsupportedAPI.runtimeUnsupportedAPIIdentifiers

    /// 启动页签等待扩展后台脚本就绪的默认超时时长（秒）。
    public nonisolated static let defaultBackgroundWaitTimeout: TimeInterval = 5.0

    public let controller: WKWebExtensionController
    /// 当前会话生效的扩展上下文 `uniqueIdentifier` 策略（3A 渐进派生）。
    public let identityPolicy: ExtensionContextIdentityPolicy
    public private(set) var states: [UUID: WebExtensionLoadState] = [:]
    public var onStateChange: (@MainActor () -> Void)?
    public private(set) var isInspectable: Bool = false

    private let workspace: SafarierWorkspace
    private let profileID: UUID
    private let profileMode: ProfileMode
    private let ignoreGlobalExtensions: Bool
    /// 临时无痕环境本次启动独占的随机派生种子。
    private let ephemeralIdentityScope: UUID
    private var contexts: [UUID: WKWebExtensionContext] = [:]
    /// 运行时内部 `context.uniqueIdentifier` → 真实扩展 `record.id` 反查表（覆盖临时随机、新建派生、存量旧 ID）。
    private var recordIDsByUniqueIdentifier: [String: UUID] = [:]
    private var recordsByID: [UUID: SafarierExtensionRecord] = [:]
    private var orderedRecordIDs: [UUID] = []
    /// 每条扩展异步启动后台脚本时捕获到的脱敏诊断错误（独立于 `.loaded` 主状态）。
    private var backgroundLoadErrors: [UUID: [String]] = [:]
    /// 正在等待后台脚本就绪的活跃句柄；卸载上下文时立即唤醒避免挂死。
    private var backgroundWaits: [UUID: BackgroundWait] = [:]
    private let errorObservers = ContextErrorObserverRegistry()
    /// 每条扩展的加载代数令牌，用于防止并发 `load`/`unload`/`shutdown` 交错导致重复加载或脏状态回写。
    private var loadGenerations: [UUID: UInt64] = [:]
    private let lifecycleWaiters = LifecycleWaiterBox()
    private var isStartTaskRunning = false
    private var isShutDown = false
    private var activeLoadCount = 0
    /// 单测注入的卸载钩子；为 `nil` 时直接调用 `controller.unload(context)`。
    var unloadContextHook: ((WKWebExtensionContext) throws -> Void)?
    /// 单测注入的扩展解析钩子；默认调用 `WKWebExtension(resourceBaseURL:)`。
    var parseExtensionHook: @MainActor (URL) async throws -> WKWebExtension = {
        try await WKWebExtension(resourceBaseURL: $0)
    }
    /// 单测注入的后台脚本启动钩子；为 `nil` 时直接调用 `WKWebExtensionContext.loadBackgroundContent(completionHandler:)`。
    var loadBackgroundContentHook: (@MainActor (WKWebExtensionContext) async -> (any Error)?)?
    /// 单条扩展后台脚本启动等待的有界超时上限（秒），防止 WebKit 丢回调时永久阻塞 `load`/`start`/`waitUntilSettled`。
    var backgroundLoadTimeout: TimeInterval = WebExtensionRuntime.defaultBackgroundWaitTimeout

    /// 预编译本地敏感路径脱敏正则，避免每次描述错误时重复编译。
    private nonisolated static let localPathRedactionRegexes: [NSRegularExpression] = [
        #"file://[^\s"'”’）,;:>\]\}]+"#,
        #"(?:/(?:Users|private|var|tmp|Volumes|Library|Applications|System|opt|etc|home)(?:/[^\s"'”’）,;:>\]\}]+)*)"#
    ].compactMap { try? NSRegularExpression(pattern: $0, options: []) }

    init(
        controller: WKWebExtensionController,
        workspace: SafarierWorkspace,
        profileID: UUID,
        profileMode: ProfileMode,
        ignoreGlobalExtensions: Bool = false,
        identityPolicy: ExtensionContextIdentityPolicy? = nil,
        records: [SafarierExtensionRecord]
    ) {
        self.controller = controller
        self.workspace = workspace
        self.profileID = profileID
        self.profileMode = profileMode
        self.ignoreGlobalExtensions = ignoreGlobalExtensions
        if let identityPolicy {
            self.identityPolicy = identityPolicy
        } else {
            switch profileMode {
            case .ephemeral:
                self.identityPolicy = .ephemeralRandom
            case .persistent:
                self.identityPolicy = workspace.extensionIdentityPolicy(forPersistentProfileID: profileID)
            }
        }
        self.ephemeralIdentityScope = UUID()
        for record in records {
            recordsByID[record.id] = record
            if !orderedRecordIDs.contains(record.id) {
                orderedRecordIDs.append(record.id)
            }
            states[record.id] = .pending
        }
    }

    deinit {
        errorObservers.removeAll()
        lifecycleWaiters.cancelLoadTask()
        for waiter in lifecycleWaiters.drainAllWaiters() {
            waiter.resume()
        }
    }

    /// 幂等终止扩展运行时：取消启动任务、递增全部追踪 ID 代数阻断在途异步解析回写、
    /// 卸载全部已加载上下文、清空观察者与委托并立即恢复全部挂起中的 `waitUntilSettled()` 续体。
    public func shutdown() {
        isShutDown = true
        isStartTaskRunning = false
        lifecycleWaiters.cancelLoadTask()

        let trackedIDs = Set(contexts.keys)
            .union(states.keys)
            .union(orderedRecordIDs)
            .union(recordsByID.keys)
        for id in trackedIDs {
            _ = nextGeneration(for: id)
        }

        let loadedContexts = Array(contexts.values)
        contexts.removeAll()
        recordIDsByUniqueIdentifier.removeAll()
        for context in loadedContexts {
            if let unloadContextHook {
                try? unloadContextHook(context)
            } else {
                try? controller.unload(context)
            }
        }

        let pendingWaits = Array(backgroundWaits.values)
        backgroundWaits.removeAll()
        for wait in pendingWaits {
            wait.finish(nil)
        }

        errorObservers.removeAll()
        backgroundLoadErrors.removeAll()
        states.removeAll()
        recordsByID.removeAll()
        orderedRecordIDs.removeAll()
        controller.delegate = nil
        onStateChange = nil

        for waiter in lifecycleWaiters.drainAllWaiters() {
            waiter.resume()
        }
    }

    /// 计算指定扩展记录在当前会话下应使用的 `WKWebExtensionContext.uniqueIdentifier`。
    public func contextIdentifier(for recordID: UUID) -> String {
        switch identityPolicy {
        case .legacyRecordID:
            return recordID.uuidString
        case .derivedPerProfile:
            return WebExtensionSupport.contextIdentifier(recordID: recordID, profileID: profileID)
        case .ephemeralRandom:
            return WebExtensionSupport.contextIdentifier(recordID: recordID, profileID: ephemeralIdentityScope)
        }
    }

    public func start() {
        guard !isShutDown, !lifecycleWaiters.hasLoadTask() else { return }
        isStartTaskRunning = true
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isStartTaskRunning = false
                self.resumeSettledWaitersIfIdle()
            }
            guard !self.isShutDown, !Task.isCancelled else { return }
            let records: [SafarierExtensionRecord]
            do {
                records = try self.workspace.enabledExtensions(for: self.profileID, ignoreGlobal: self.ignoreGlobalExtensions)
            } catch {
                guard !self.isShutDown, !Task.isCancelled else { return }
                // 启动阶段读取扩展列表失败时，将未显式操作过的初始 `.pending` 条目标记为 `.failed`，避免永久卡死。
                let reason = Self.describe(error)
                var didUpdate = false
                for id in self.orderedRecordIDs where self.loadGenerations[id] == nil && self.states[id] == .pending {
                    self.states[id] = .failed(reason)
                    didUpdate = true
                }
                if didUpdate {
                    self.notifyStateChange()
                }
                return
            }

            guard !self.isShutDown, !Task.isCancelled else { return }

            // 基于最新启用列表同步清理在启动前已被禁用或卸载的初始 `.pending` 条目，消除列表漂移。
            let enabledIDs = Set(records.map(\.id))
            let stalePendingIDs = self.orderedRecordIDs.filter { id in
                self.loadGenerations[id] == nil && !enabledIDs.contains(id) && self.contexts[id] == nil
            }
            if !stalePendingIDs.isEmpty {
                let staleSet = Set(stalePendingIDs)
                for id in stalePendingIDs {
                    self.recordsByID.removeValue(forKey: id)
                    self.states.removeValue(forKey: id)
                }
                self.orderedRecordIDs.removeAll { staleSet.contains($0) }
                self.notifyStateChange()
            }

            // 先把全部已启用扩展加载到控制器，再并发等待各扩展后台脚本就绪，避免单个慢扩展串行耗尽启动窗口。
            var pendingBackgrounds: [(recordID: UUID, context: WKWebExtensionContext, generation: UInt64)] = []
            for record in records {
                guard !self.isShutDown, !Task.isCancelled else { return }
                // 若在启动任务轮到该扩展前已有显式 load 或 unload，则不再重复触发初始加载。
                guard self.loadGenerations[record.id] == nil else { continue }
                if let pending = await self.loadContext(record) {
                    pendingBackgrounds.append((recordID: record.id, context: pending.context, generation: pending.generation))
                }
            }

            if !pendingBackgrounds.isEmpty {
                await withTaskGroup(of: Void.self) { group in
                    for item in pendingBackgrounds {
                        let recordID = item.recordID
                        let context = item.context
                        let generation = item.generation
                        group.addTask { @MainActor [weak self] in
                            guard let self else { return }
                            guard self.loadGenerations[recordID] == generation,
                                  self.contexts[recordID] === context else {
                                return
                            }
                            await self.awaitBackgroundStartup(
                                for: context,
                                recordID: recordID,
                                generation: generation
                            )
                        }
                    }
                    await group.waitForAll()
                }
            }
        }
        lifecycleWaiters.setLoadTask(task)
    }

    public func waitUntilSettled() async {
        while true {
            if Task.isCancelled || isShutDown {
                return
            }
            if !isStartTaskRunning && activeLoadCount == 0 {
                return
            }
            let waiterID = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    // 挂起前再次检查任务取消、关停与空闲状态，避免进入挂起窗口时错过恢复或取消信号。
                    if Task.isCancelled || isShutDown || (!isStartTaskRunning && activeLoadCount == 0) {
                        continuation.resume()
                        return
                    }
                    lifecycleWaiters.insertWaiter(continuation, id: waiterID)
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.cancelSettledWaiter(id: waiterID)
                }
            }
        }
    }

    /// 在当前会话中加载或重载指定扩展记录，并授予声明的基础权限与匹配规则。
    /// 若热重载时旧上下文卸载失败且仍驻留在控制器内，保留旧上下文与错误观察者并中止重载报错，杜绝僵尸上下文泄漏与标识冲突。
    public func load(_ record: SafarierExtensionRecord) async {
        guard !isShutDown else { return }
        activeLoadCount += 1
        defer {
            activeLoadCount -= 1
            resumeSettledWaitersIfIdle()
        }
        if let pending = await loadContext(record) {
            await awaitBackgroundStartup(
                for: pending.context,
                recordID: record.id,
                generation: pending.generation
            )
        }
    }

    /// 阶段一：解析并向控制器装载扩展上下文与基础权限；若扩展含后台内容则返回待等待后台启动的句柄信息。
    private func loadContext(
        _ record: SafarierExtensionRecord
    ) async -> (context: WKWebExtensionContext, generation: UInt64)? {
        guard !isShutDown else { return nil }
        let generation = nextGeneration(for: record.id)
        recordsByID[record.id] = record
        if !orderedRecordIDs.contains(record.id) {
            orderedRecordIDs.append(record.id)
        }

        if !unloadExistingContextBeforeLoad(for: record.id) {
            return nil
        }

        errorObservers.removeObserver(for: record.id)
        backgroundLoadErrors.removeValue(forKey: record.id)
        backgroundWaits.removeValue(forKey: record.id)?.finish(nil)
        states[record.id] = .pending
        notifyStateChange()

        do {
            // 幂等剥离受管扩展副本中可能残留的 devtools_page，防止检查器加载绕过环境隔离。
            try? workspace.sanitizeExtensionManifest(for: record)

            // 2A 权限扩张防护：仅当该扩展已受权限确认纳管且升级后权限清单扩张时拒绝静默加载；
            // 存量无 consent 记录的已启用扩展（.legacyInherited）与未扩张扩展（.consented）均平稳放行。
            if let persisted = try? workspace.extensionRecords().first(where: { $0.id == record.id }),
               let consentEval = try? workspace.evaluateExtensionConsent(
                   for: persisted,
                   scope: .profile(profileID, ignoreGlobal: ignoreGlobalExtensions)
               ),
               consentEval.status == .needsConfirmation(reason: .permissionsExpanded) {
                guard loadGenerations[record.id] == generation else { return nil }
                states[record.id] = .failed(L10n.text("扩展权限已变更，重新确认后生效"))
                notifyStateChange()
                return nil
            }

            let baseURL = resolveResourceBaseURL(for: record)
            let extensionObject = try await parseExtensionHook(baseURL)
            // 异步解析返回后校验关停状态与代数，若期间发生 shutdown / 新 load / unload 则立即放弃本次过时结果。
            guard !isShutDown, loadGenerations[record.id] == generation else { return nil }

            let context = WKWebExtensionContext(for: extensionObject)
            let resolvedIdentifier = contextIdentifier(for: record.id)
            context.uniqueIdentifier = resolvedIdentifier
            // 本仓以「按环境显式启用 + ignoreGlobalExtensions」作为临时环境的扩展授权边界；
            // 临时环境底层使用 nonPersistent 数据存储，必须开启 hasAccessToPrivateData，
            // 否则未声明 tabs 权限的扩展（如 nativeMessaging / Userscripts）其内容脚本无法与后台页通信。
            context.hasAccessToPrivateData = (profileMode == .ephemeral)
            context.isInspectable = isInspectable
            context.inspectionName = record.name
            context.unsupportedAPIs = Self.defaultUnsupportedAPIs
            Self.grantRequiredPermissions(
                on: context,
                for: extensionObject,
                ephemeral: profileMode == .ephemeral
            )

            guard unloadExistingContextBeforeLoad(for: record.id) else {
                return nil
            }

            try controller.load(context)
            contexts[record.id] = context
            recordIDsByUniqueIdentifier[context.uniqueIdentifier] = record.id
            observeContextErrors(for: context, recordID: record.id, generation: generation)
            states[record.id] = .loaded
            notifyStateChange()

            if extensionObject.hasBackgroundContent {
                return (context: context, generation: generation)
            }
            return nil
        } catch {
            guard !isShutDown, loadGenerations[record.id] == generation else { return nil }
            states[record.id] = .failed(Self.describe(error))
            notifyStateChange()
            return nil
        }
    }

    /// 尝试卸载指定扩展当前的旧上下文；卸载失败且旧上下文仍驻留在控制器内时，保留原上下文并上报 `.failed` 返回 `false`。
    private func unloadExistingContextBeforeLoad(for recordID: UUID) -> Bool {
        guard let existing = contexts[recordID] else { return true }
        do {
            if let unloadContextHook {
                try unloadContextHook(existing)
            } else {
                try controller.unload(existing)
            }
            contexts.removeValue(forKey: recordID)
            recordIDsByUniqueIdentifier.removeValue(forKey: existing.uniqueIdentifier)
            backgroundWaits.removeValue(forKey: recordID)?.finish(nil)
            return true
        } catch {
            if !controller.extensionContexts.contains(existing) {
                contexts.removeValue(forKey: recordID)
                recordIDsByUniqueIdentifier.removeValue(forKey: existing.uniqueIdentifier)
                backgroundWaits.removeValue(forKey: recordID)?.finish(nil)
                return true
            }
            states[recordID] = .failed(Self.describe(error))
            notifyStateChange()
            return false
        }
    }

    /// 阶段二：等待已装载扩展的后台脚本启动完成，并将捕获到的启动失败记为运行期诊断告警。
    private func awaitBackgroundStartup(
        for context: WKWebExtensionContext,
        recordID: UUID,
        generation: UInt64
    ) async {
        let backgroundError = await startBackground(of: context, id: recordID)
        guard !isShutDown, loadGenerations[recordID] == generation, contexts[recordID] === context else {
            return
        }
        if let backgroundError {
            recordBackgroundLoadError(backgroundError, for: recordID)
        }
    }

    /// 通过 `BackgroundWait` 等待扩展后台脚本启动完成；若期间该扩展被卸载、WebKit 上报后台加载失败或达到超时上限则立即唤醒避免挂死。
    private func startBackground(of context: WKWebExtensionContext, id: UUID) async -> (any Error)? {
        if let existingFailure = Self.backgroundContentLoadError(in: context) {
            return existingFailure
        }
        let clampedTimeout = min(max(0, backgroundLoadTimeout), 3_600)
        var activeWait: BackgroundWait?
        var timeoutTask: Task<Void, Never>?
        let error: (any Error)? = await withCheckedContinuation { continuation in
            backgroundWaits.removeValue(forKey: id)?.finish(nil)
            let wait = BackgroundWait(continuation)
            activeWait = wait
            backgroundWaits[id] = wait
            if let hook = loadBackgroundContentHook {
                Task { @MainActor in
                    let result = await hook(context)
                    wait.finish(result)
                }
            } else {
                context.loadBackgroundContent { error in
                    wait.finish(error)
                }
            }
            timeoutTask = Task { @MainActor in
                if clampedTimeout > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(clampedTimeout * 1_000_000_000))
                }
                guard !Task.isCancelled else { return }
                wait.finish(Self.backgroundContentLoadError(in: context))
            }
        }
        timeoutTask?.cancel()
        if let activeWait, backgroundWaits[id] === activeWait {
            backgroundWaits.removeValue(forKey: id)
        }
        return error
    }
    /// 显式重载指定扩展记录，卸载旧上下文并按最新磁盘目录重新装载。
    public func reload(_ record: SafarierExtensionRecord) async {
        await load(record)
    }

    /// 按扩展记录标识卸载扩展上下文，并令进行中的异步加载失效。
    /// 仅在 WebKit 控制器卸载成功或确认上下文已脱离控制器后才摘除错误观察者与记录；失败且上下文仍驻留时保留观察者与记录可见。
    public func unload(_ recordID: UUID) {
        guard let context = contexts[recordID] else {
            _ = nextGeneration(for: recordID)
            errorObservers.removeObserver(for: recordID)
            backgroundLoadErrors.removeValue(forKey: recordID)
            backgroundWaits.removeValue(forKey: recordID)?.finish(nil)
            let hadTrackedState = states.removeValue(forKey: recordID) != nil
            let hadRecord = recordsByID.removeValue(forKey: recordID) != nil
            orderedRecordIDs.removeAll { $0 == recordID }
            if hadTrackedState || hadRecord {
                notifyStateChange()
            }
            return
        }
        do {
            if let unloadContextHook {
                try unloadContextHook(context)
            } else {
                try controller.unload(context)
            }
            _ = nextGeneration(for: recordID)
            errorObservers.removeObserver(for: recordID)
            backgroundLoadErrors.removeValue(forKey: recordID)
            backgroundWaits.removeValue(forKey: recordID)?.finish(nil)
            contexts.removeValue(forKey: recordID)
            recordIDsByUniqueIdentifier.removeValue(forKey: context.uniqueIdentifier)
            states.removeValue(forKey: recordID)
            recordsByID.removeValue(forKey: recordID)
            orderedRecordIDs.removeAll { $0 == recordID }
            notifyStateChange()
        } catch {
            if !controller.extensionContexts.contains(context) {
                _ = nextGeneration(for: recordID)
                errorObservers.removeObserver(for: recordID)
                backgroundLoadErrors.removeValue(forKey: recordID)
                backgroundWaits.removeValue(forKey: recordID)?.finish(nil)
                contexts.removeValue(forKey: recordID)
                recordIDsByUniqueIdentifier.removeValue(forKey: context.uniqueIdentifier)
            }
            states[recordID] = .failed(Self.describe(error))
            notifyStateChange()
        }
    }

    /// 兼容按记录对象卸载的便捷重载。
    public func unload(_ record: SafarierExtensionRecord) {
        unload(record.id)
    }

    /// 清理指定扩展在当前扩展控制器中留存的本地存储数据（兼容存量旧 ID 与 3A 派生 ID）。
    public func removeExtensionData(for recordID: UUID) async {
        let dataTypes = WKWebExtensionController.allExtensionDataTypes
        if let context = contexts[recordID] {
            if let dataRecord = await controller.dataRecord(ofTypes: dataTypes, for: context) {
                await controller.removeData(ofTypes: dataTypes, from: [dataRecord])
            }
            return
        }
        let targetIdentifiers: Set<String> = [recordID.uuidString, contextIdentifier(for: recordID)]
        let dataRecords = await controller.dataRecords(ofTypes: dataTypes)
        let matchingRecords = dataRecords.filter { targetIdentifiers.contains($0.uniqueIdentifier) }
        guard !matchingRecords.isEmpty else { return }
        await controller.removeData(ofTypes: dataTypes, from: matchingRecords)
    }

    /// 回收离线或停用期间在扩展库已被彻底卸载、但仍遗留在当前环境控制器中的孤儿扩展存储数据。
    public func pruneOrphanedExtensionData(keeping validRecordIDs: Set<UUID>) async {
        guard !isShutDown else { return }
        let dataTypes = WKWebExtensionController.allExtensionDataTypes
        let dataRecords = await controller.dataRecords(ofTypes: dataTypes)
        guard !isShutDown else { return }
        let activeIDs = validRecordIDs.union(contexts.keys)
        let orphanedRecords = dataRecords.filter { record in
            guard let recordID = UUID(uuidString: record.uniqueIdentifier) else { return false }
            return !activeIDs.contains(recordID)
        }
        guard !orphanedRecords.isEmpty else { return }
        await controller.removeData(ofTypes: dataTypes, from: orphanedRecords)
    }

    /// 收集并脱敏指定扩展的解析期、运行期与后台脚本启动诊断错误（按出现顺序去重）。
    public func runtimeErrors(for recordID: UUID) -> [String] {
        var collected: [String] = []
        var seen = Set<String>()
        func appendUnique(_ message: String) {
            guard !message.isEmpty, seen.insert(message).inserted else { return }
            collected.append(message)
        }

        if let context = contexts[recordID] {
            for error in context.webExtension.errors {
                appendUnique(Self.describe(error))
            }
            for error in context.errors {
                appendUnique(Self.describe(error))
            }
        }
        if let backgroundErrors = backgroundLoadErrors[recordID] {
            for message in backgroundErrors {
                appendUnique(message)
            }
        }
        return collected
    }

    /// 同步切换所有已加载及后续加载扩展上下文的 Web 检查器调试状态。
    public func setInspectable(_ inspectable: Bool) {
        isInspectable = inspectable
        for context in contexts.values {
            context.isInspectable = inspectable
        }
    }

    public func loadedRecordIDs() -> [UUID] {
        orderedRecordIDs.filter { contexts[$0] != nil }
    }

    public func context(for recordID: UUID) -> WKWebExtensionContext? {
        contexts[recordID]
    }

    /// 通过运行时内部上下文映射表可靠反查出真实的扩展 `record.id`（按已登记对象身份精确匹配，未登记上下文一律 Fail-Closed 返回 `nil`）。
    /// 覆盖临时无痕随机派生、新建持久 SHA256 派生以及存量旧 `record.id.uuidString` 三种场景。
    public func recordID(for context: WKWebExtensionContext) -> UUID? {
        contexts.first(where: { $0.value === context })?.key
    }

    /// 按 `WKWebExtensionContext.uniqueIdentifier` 反查真实扩展 `record.id`。
    public func recordID(forUniqueIdentifier identifier: String) -> UUID? {
        if let mapped = recordIDsByUniqueIdentifier[identifier] {
            return mapped
        }
        if let legacyUUID = UUID(uuidString: identifier),
           recordsByID[legacyUUID] != nil || contexts[legacyUUID] != nil {
            return legacyUUID
        }
        return nil
    }

    public var orderedLoadedContexts: [(id: UUID, context: WKWebExtensionContext)] {
        orderedRecordIDs.compactMap { id in
            contexts[id].map { (id: id, context: $0) }
        }
    }

    public func setDelegate(_ delegate: (any WKWebExtensionControllerDelegate)?) {
        controller.delegate = delegate
    }

    public func snapshot(for recordID: UUID) -> WebExtensionSnapshot? {
        guard let record = recordsByID[recordID] else { return nil }
        let state = states[recordID] ?? .pending
        let context = contexts[recordID]
        let webExtension = context?.webExtension
        let displayName = webExtension?.displayName.flatMap { $0.isEmpty ? nil : $0 } ?? record.name
        let hasOptionsPage = (webExtension?.hasOptionsPage ?? false) || (context?.optionsPageURL != nil)
        let hasAction = Self.detectHasAction(context: context)
        let errors = runtimeErrors(for: recordID)
        return WebExtensionSnapshot(
            id: record.id,
            name: record.name,
            displayName: displayName,
            version: record.version,
            manifestVersion: record.manifestVersion,
            state: state,
            hasOptionsPage: hasOptionsPage,
            hasAction: hasAction,
            runtimeErrors: errors
        )
    }

    public func snapshots() -> [WebExtensionSnapshot] {
        orderedRecordIDs.compactMap { snapshot(for: $0) }
    }

    /// 解析扩展资源根目录：统一委派 `SafarierWorkspace.extensionResourceDirectory(for:)`（已承接精确 revision 与旧目录安全兜底）。
    func resolveResourceBaseURL(for record: SafarierExtensionRecord) -> URL {
        workspace.extensionResourceDirectory(for: record)
    }

    private func observeContextErrors(
        for context: WKWebExtensionContext,
        recordID: UUID,
        generation: UInt64
    ) {
        let token = NotificationCenter.default.addObserver(
            forName: WKWebExtensionContext.errorsDidUpdateNotification,
            object: context,
            queue: nil
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.handleContextErrorsUpdated(for: recordID, generation: generation)
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.handleContextErrorsUpdated(for: recordID, generation: generation)
                }
            }
        }
        errorObservers.setObserver(token, for: recordID)
    }

    private func handleContextErrorsUpdated(for recordID: UUID, generation: UInt64) {
        guard loadGenerations[recordID] == generation else { return }
        if let context = contexts[recordID],
           let wait = backgroundWaits[recordID],
           let backgroundFailure = Self.backgroundContentLoadError(in: context) {
            wait.finish(backgroundFailure)
        }
        notifyStateChange()
    }

    /// 从 `WKWebExtensionContext.errors` 中提取后台内容加载失败错误（WebKit 发出该错误时可能不会再触发 `loadBackgroundContent` 回调）。
    private static func backgroundContentLoadError(in context: WKWebExtensionContext) -> (any Error)? {
        context.errors.first { error in
            let nsError = error as NSError
            return nsError.domain == WKWebExtensionContext.errorDomain
                && nsError.code == WKWebExtensionContext.Error.backgroundContentFailedToLoad.rawValue
        }
    }

    /// 记录后台脚本异步启动失败错误（脱敏去重），仅作为运行期诊断告警通知上层，不覆盖 `.loaded` 主状态。
    func recordBackgroundLoadError(_ error: Error, for recordID: UUID) {
        let summary = Self.describe(error)
        guard !summary.isEmpty else { return }
        var existing = backgroundLoadErrors[recordID] ?? []
        if !existing.contains(summary) {
            existing.append(summary)
            backgroundLoadErrors[recordID] = existing
        }
        notifyStateChange()
    }

    private func nextGeneration(for recordID: UUID) -> UInt64 {
        let next = loadGenerations[recordID, default: 0] &+ 1
        loadGenerations[recordID] = next
        return next
    }

    private func notifyStateChange() {
        onStateChange?()
    }

    private func resumeSettledWaitersIfIdle() {
        guard isShutDown || (!isStartTaskRunning && activeLoadCount == 0) else { return }
        let waiters = lifecycleWaiters.drainAllWaiters()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func cancelSettledWaiter(id: UUID) {
        lifecycleWaiters.removeWaiter(id: id)?.resume()
    }

    /// 解析 `manifest.json` 中 `content_scripts[].matches` 声明的必需注入匹配模式，
    /// 防止同时出现在 `optional_host_permissions` 中的内容脚本匹配规则被误判为纯可选权限。
    private static func contentScriptMatchPatterns(
        from manifest: [String: Any]
    ) -> Set<WKWebExtension.MatchPattern> {
        guard let contentScripts = manifest["content_scripts"] as? [[String: Any]] else {
            return []
        }
        var patterns = Set<WKWebExtension.MatchPattern>()
        for entry in contentScripts {
            guard let matches = entry["matches"] as? [String] else { continue }
            for rawPattern in matches {
                if let pattern = try? WKWebExtension.MatchPattern(string: rawPattern) {
                    patterns.insert(pattern)
                }
            }
        }
        return patterns
    }

    /// 计算扩展在加载时应默认显式授予的必需匹配规则集合：
    /// 仅保留 manifest 声明的 `requestedPermissionMatchPatterns` 与 `content_scripts[].matches`，
    /// 严禁并入 `allRequestedMatchPatterns`（其包含 `externally_connectable` 与纯可选权限）。
    static func requiredMatchPatterns(
        for extensionObject: WKWebExtension
    ) -> Set<WKWebExtension.MatchPattern> {
        extensionObject.requestedPermissionMatchPatterns
            .union(contentScriptMatchPatterns(from: extensionObject.manifest))
    }

    /// 显式授予扩展声明的必需权限与非可选匹配规则，使内容脚本和宿主权限在加载后立即可用。
    /// 临时无痕环境（`ephemeral == true`）禁止授予 `declarativeNetRequest*` 权限，避免 WebKit 在系统临时目录留痕。
    private static func grantRequiredPermissions(
        on context: WKWebExtensionContext,
        for extensionObject: WKWebExtension,
        ephemeral: Bool
    ) {
        for permission in extensionObject.requestedPermissions {
            if ephemeral,
               ExtensionPermissionSummary.declarativeNetRequestPermissions.contains(permission.rawValue) {
                continue
            }
            context.setPermissionStatus(.grantedExplicitly, for: permission)
        }
        for pattern in requiredMatchPatterns(for: extensionObject) {
            context.setPermissionStatus(.grantedExplicitly, for: pattern)
        }
    }

    private static func detectHasAction(context: WKWebExtensionContext?) -> Bool {
        guard let context else { return false }
        let manifest = context.webExtension.manifest
        if manifest["action"] != nil || manifest["browser_action"] != nil || manifest["page_action"] != nil {
            return true
        }
        return context.action(for: nil)?.presentsPopup == true
    }

    /// 生成简明且不包含本机敏感路径的错误摘要。
    nonisolated static func describe(_ error: Error) -> String {
        let nsError = error as NSError
        let sanitized = sanitizeLocalPaths(in: nsError.localizedDescription)
        if sanitized.isEmpty {
            return "error \(nsError.domain) code \(nsError.code)"
        }
        return "\(sanitized) [\(nsError.domain):\(nsError.code)]"
    }

    private nonisolated static func sanitizeLocalPaths(in raw: String) -> String {
        var text = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }

        for regex in localPathRedactionRegexes {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            text = regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "<path>")
        }
        let maxLength = 240
        if text.count > maxLength {
            text = String(text.prefix(maxLength - 1)) + "…"
        }
        return text
    }
}

public enum WebExtensionSupport {
    /// 在首个 `WKWebView` 创建之前挂载隔离的扩展控制器，并异步启动当前环境已启用扩展的加载。
    /// 返回的运行时由浏览器会话持有，并在 `controller.configuration` 上绑定与当前环境一致的隔离数据存储及基础网页配置。
    @MainActor
    public static func attach(
        profile: Profile,
        workspace: SafarierWorkspace,
        store: WKWebsiteDataStore? = nil,
        localNetworkRules: WKContentRuleList? = nil,
        to configuration: WKWebViewConfiguration,
        identityPolicy: ExtensionContextIdentityPolicy? = nil
    ) -> (runtime: (any WebExtensionRuntimeProtocol)?, state: CapabilityState) {
        var unusedReport = PrivacyCapabilityReport()
        return attach(
            profile: profile,
            workspace: workspace,
            store: store,
            localNetworkRules: localNetworkRules,
            to: configuration,
            identityPolicy: identityPolicy,
            proxyBypassGuard: nil,
            report: &unusedReport
        )
    }

    /// 挂载隔离扩展控制器并将扩展基础配置的 `ProxyBypassGuard` 应用结果合并入环境 `report[.proxyBypassGuard]`。
    /// 代理环境下若扩展配置无法关闭旁路通道则按 Fail-Closed 拒绝挂载控制器，并在本地网络拦截生效时同步关闭链接预连接。
    @MainActor
    public static func attach(
        profile: Profile,
        workspace: SafarierWorkspace,
        store: WKWebsiteDataStore? = nil,
        localNetworkRules: WKContentRuleList? = nil,
        to configuration: WKWebViewConfiguration,
        identityPolicy: ExtensionContextIdentityPolicy? = nil,
        proxyBypassGuard: ProxyBypassGuard? = nil,
        report: inout PrivacyCapabilityReport
    ) -> (runtime: (any WebExtensionRuntimeProtocol)?, state: CapabilityState) {
        let effectiveIdentityPolicy = identityPolicy ?? workspace.extensionIdentityPolicy(for: profile)

        // 持久环境在控制器打开扩展存储目录之前清理已卸载扩展的遗留数据目录。
        // 直接读取原子写入的清单文件：仅当文件可读且成功解码时执行清理，文件损坏或不可读时不误删任何目录。
        if profile.mode == .persistent,
           let data = try? Data(contentsOf: workspace.extensionsStoreURL),
           let installed = try? JSONDocumentStore<SafarierExtensionRecord>.decode(data) {
            removeStorageOfUninstalledExtensions(
                in: DataStoreManager.extensionStorageDirectory(for: profile.id),
                profileID: profile.id,
                installed: installed,
                identityPolicy: effectiveIdentityPolicy
            )
        }

        guard #available(macOS 15.4, *) else {
            return (nil, .unavailable("WebExtension engine requires macOS 15.4 or newer"))
        }
        let records: [SafarierExtensionRecord]
        do {
            records = try workspace.enabledExtensions(for: profile)
        } catch {
            return (nil, .degraded("Extension metadata could not be read"))
        }

        let effectiveStore = store ?? configuration.websiteDataStore
        let controllerConfig: WKWebExtensionController.Configuration
        switch profile.mode {
        case .persistent:
            controllerConfig = WKWebExtensionController.Configuration(identifier: profile.id)
        case .ephemeral:
            controllerConfig = WKWebExtensionController.Configuration.nonPersistent()
        }

        // 构造独立的扩展基础配置（不挂载 webExtensionController，避免循环引用），
        // 确保后台脚本、弹窗与选项页严格复用当前环境的隔离存储、进程池、代理链路、代理防泄漏防护、UA 与公开偏好设置。
        let extensionWebViewConfiguration = WKWebViewConfiguration()
        extensionWebViewConfiguration.websiteDataStore = effectiveStore
        if case .success(let pool?) = SPIRuntimeBridge.getObject(
            SPIPrivacyAdapter.Symbols.webKit.processPoolGetter,
            on: configuration
        ) {
            _ = SPIRuntimeBridge.setObject(
                pool,
                SPIPrivacyAdapter.Symbols.webKit.processPoolSetter,
                on: extensionWebViewConfiguration
            )
        }
        extensionWebViewConfiguration.applicationNameForUserAgent = configuration.applicationNameForUserAgent
        extensionWebViewConfiguration.preferences.isElementFullscreenEnabled = configuration.preferences.isElementFullscreenEnabled
        extensionWebViewConfiguration.preferences.javaScriptCanOpenWindowsAutomatically = true
        extensionWebViewConfiguration.mediaTypesRequiringUserActionForPlayback = configuration.mediaTypesRequiringUserActionForPlayback
        extensionWebViewConfiguration.upgradeKnownHostsToHTTPS = configuration.upgradeKnownHostsToHTTPS
        if !effectiveStore.proxyConfigurations.isEmpty {
            let effectiveBypassGuard = proxyBypassGuard ?? ProxyBypassGuard()
            let bypassState = effectiveBypassGuard.apply(to: extensionWebViewConfiguration)
            ProxyBypassGuard.merge(bypassState, into: &report)
            guard case .active = bypassState else {
                return (nil, bypassState)
            }
        }
        if let localNetworkRules {
            // 扩展后台页、弹出面板与选项页使用独立配置，必须显式挂载同一套本地网络拦截规则并关闭链接预连接。
            extensionWebViewConfiguration.userContentController.add(localNetworkRules)
            LocalNetworkGuard.disableSpeculativePreconnect(on: extensionWebViewConfiguration)
        }

        controllerConfig.defaultWebsiteDataStore = effectiveStore
        controllerConfig.webViewConfiguration = extensionWebViewConfiguration

        let controller = WKWebExtensionController(configuration: controllerConfig)
        configuration.webExtensionController = controller
        let runtime = WebExtensionRuntime(
            controller: controller,
            workspace: workspace,
            profileID: profile.id,
            profileMode: profile.mode,
            ignoreGlobalExtensions: profile.ignoreGlobalExtensions,
            identityPolicy: effectiveIdentityPolicy,
            records: records
        )
        runtime.start()
        let state: CapabilityState = records.isEmpty
            ? .notRequested
            : .active("\(records.count) extension context(s) scheduled for native loading")
        return (runtime, state)
    }

    /// 确定性派生按环境隔离的扩展上下文标识符（SHA256 UUIDv5 风格，不落盘、同对同值、跨环境隔离）。
    public static func contextIdentifier(recordID: UUID, profileID: UUID) -> String {
        var hasher = SHA256()
        hasher.update(data: Data("safarier.webextension.context".utf8))
        withUnsafeBytes(of: recordID.uuid) { hasher.update(bufferPointer: $0) }
        withUnsafeBytes(of: profileID.uuid) { hasher.update(bufferPointer: $0) }
        var bytes = Array(hasher.finalize().prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return bytes.withUnsafeBytes { UUID(uuid: $0.load(as: uuid_t.self)) }.uuidString
    }

    /// 删除指定持久环境扩展存储目录中已卸载扩展的遗留子目录（仅删除合法 UUID 目录，跳过普通文件与符号链接）。
    /// 对每条已安装扩展无论 `identityPolicy` 为何，均同时保留 `record.id`（legacy）与 `contextIdentifier(recordID:profileID:)`（derived），
    /// 绝不因身份注册表损坏或策略回退误删新建持久环境或存量环境的合法扩展存储。
    public static func removeStorageOfUninstalledExtensions(
        in directory: URL,
        profileID: UUID,
        installed: [SafarierExtensionRecord],
        identityPolicy: ExtensionContextIdentityPolicy? = nil
    ) {
        _ = identityPolicy
        var keep = Set<UUID>()
        for record in installed {
            keep.insert(record.id)
            if let derived = UUID(uuidString: contextIdentifier(recordID: record.id, profileID: profileID)) {
                keep.insert(derived)
            }
        }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        let folders = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: Array(keys)
        )) ?? []
        for folder in folders {
            guard let id = UUID(uuidString: folder.lastPathComponent),
                  !keep.contains(id),
                  let values = try? folder.resourceValues(forKeys: keys),
                  values.isDirectory == true,
                  values.isSymbolicLink != true else {
                continue
            }
            try? FileManager.default.removeItem(at: folder)
        }
    }

    public static var isRuntimeAvailable: Bool {
        if #available(macOS 15.4, *) { return true }
        return false
    }
}
