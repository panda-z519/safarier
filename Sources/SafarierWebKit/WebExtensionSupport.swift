import Foundation
import WebKit
import SafarierCore

/// 第 4 层 Safari 扩展引擎装载预检器：仅调用苹果公开 `WKWebExtension(resourceBaseURL:)`，
/// 在不写入正式扩展库、不挂载浏览器会话的前提下验证当前系统 WebKit 能否成功解析并装载扩展资源。
/// 返回 `nil` 表示预检通过；返回非空字符串表示可读失败原因。
public enum WebExtensionPreflightValidator: Sendable {
    @MainActor
    public static func validate(resourceRoot: URL) async -> String? {
        if #available(macOS 15.4, *) {
            do {
                _ = try await WKWebExtension(resourceBaseURL: resourceRoot)
                return nil
            } catch {
                let raw = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
                let detail = raw.isEmpty ? L10n.text("当前 Safari 扩展引擎无法装载该扩展包") : raw
                return L10n.text("Safari 引擎预检失败：%@", detail)
            }
        } else {
            return L10n.text("当前 macOS 版本低于原生 Safari 扩展运行要求（需 macOS 15.4 及以上）")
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
    func runtimeErrors(for recordID: UUID) -> [String]
    func setInspectable(_ inspectable: Bool)
    func loadedRecordIDs() -> [UUID]
    func snapshots() -> [WebExtensionSnapshot]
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

    /// 宿主与 Apple WKWebExtension 明确未实现的 Chrome 独有 API 名称集合（直接复用 Core 单一权威真源）。
    public static let defaultUnsupportedChromeAPIs: Set<String> = WebExtensionUnsupportedAPI.runtimeAPINames

    /// 传入 `WKWebExtensionContext.unsupportedAPIs` 的完整禁用声明（直接复用 Core 单一权威真源，
    /// 包含短名以及 `browser.*` / `chrome.*` 命名空间路径），让扩展可通过标准特性探测优雅降级。
    public static let defaultUnsupportedAPIs: Set<String> = WebExtensionUnsupportedAPI.runtimeUnsupportedAPIIdentifiers

    public let controller: WKWebExtensionController
    public private(set) var states: [UUID: WebExtensionLoadState] = [:]
    public var onStateChange: (@MainActor () -> Void)?
    public private(set) var isInspectable: Bool = false

    private let workspace: SafarierWorkspace
    private let profileID: UUID
    private let profileMode: ProfileMode
    private var contexts: [UUID: WKWebExtensionContext] = [:]
    private var recordsByID: [UUID: SafarierExtensionRecord] = [:]
    private var orderedRecordIDs: [UUID] = []
    /// 每条扩展异步启动后台脚本时捕获到的脱敏诊断错误（独立于 `.loaded` 主状态）。
    private var backgroundLoadErrors: [UUID: [String]] = [:]
    private let errorObservers = ContextErrorObserverRegistry()
    /// 每条扩展的加载代数令牌，用于防止并发 `load`/`unload` 交错导致重复加载或脏状态回写。
    private var loadGenerations: [UUID: UInt64] = [:]
    private var loadTask: Task<Void, Never>?
    private var isStartTaskRunning = false
    private var activeLoadCount = 0
    private var settledContinuations: [UUID: CheckedContinuation<Void, Never>] = [:]
    /// 单测注入的卸载钩子；为 `nil` 时直接调用 `controller.unload(context)`。
    var unloadContextHook: ((WKWebExtensionContext) throws -> Void)?

    /// 预编译本地敏感路径脱敏正则，避免每次描述错误时重复编译。
    private static let localPathRedactionRegexes: [NSRegularExpression] = [
        #"file://[^\s"'”’）,;:>\]\}]+"#,
        #"(?:/(?:Users|private|var|tmp|Volumes|Library|Applications|System|opt|etc|home)(?:/[^\s"'”’）,;:>\]\}]+)*)"#
    ].compactMap { try? NSRegularExpression(pattern: $0, options: []) }

    init(
        controller: WKWebExtensionController,
        workspace: SafarierWorkspace,
        profileID: UUID,
        profileMode: ProfileMode,
        records: [SafarierExtensionRecord]
    ) {
        self.controller = controller
        self.workspace = workspace
        self.profileID = profileID
        self.profileMode = profileMode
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
    }

    public func start() {
        guard loadTask == nil else { return }
        isStartTaskRunning = true
        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isStartTaskRunning = false
                self.resumeSettledWaitersIfIdle()
            }
            let records: [SafarierExtensionRecord]
            do {
                records = try self.workspace.enabledExtensions(for: self.profileID)
            } catch {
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

            for record in records {
                // 若在启动任务轮到该扩展前已有显式 load 或 unload，则不再重复触发初始加载。
                guard self.loadGenerations[record.id] == nil else { continue }
                await self.load(record)
            }
        }
    }

    public func waitUntilSettled() async {
        while true {
            if Task.isCancelled {
                return
            }
            if !isStartTaskRunning && activeLoadCount == 0 {
                return
            }
            let waiterID = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    // 挂起前再次检查任务取消与空闲状态，避免进入挂起窗口时错过恢复或取消信号。
                    if Task.isCancelled || (!isStartTaskRunning && activeLoadCount == 0) {
                        continuation.resume()
                        return
                    }
                    settledContinuations[waiterID] = continuation
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.cancelSettledWaiter(id: waiterID)
                }
            }
        }
    }

    /// 在当前会话中加载或重载指定扩展记录，并授予声明的基础权限与匹配规则。
    public func load(_ record: SafarierExtensionRecord) async {
        activeLoadCount += 1
        defer {
            activeLoadCount -= 1
            resumeSettledWaitersIfIdle()
        }
        let generation = nextGeneration(for: record.id)
        recordsByID[record.id] = record
        if !orderedRecordIDs.contains(record.id) {
            orderedRecordIDs.append(record.id)
        }
        errorObservers.removeObserver(for: record.id)
        backgroundLoadErrors.removeValue(forKey: record.id)
        if let existing = contexts.removeValue(forKey: record.id) {
            try? controller.unload(existing)
        }
        states[record.id] = .pending
        notifyStateChange()

        do {
            let baseURL = resolveResourceBaseURL(for: record)
            let extensionObject = try await WKWebExtension(resourceBaseURL: baseURL)
            // 异步解析返回后校验代数，若期间发生新的 load 或 unload 则放弃本次过时结果。
            guard loadGenerations[record.id] == generation else { return }

            let context = WKWebExtensionContext(for: extensionObject)
            context.uniqueIdentifier = record.id.uuidString
            if profileMode == .ephemeral {
                context.hasAccessToPrivateData = true
            }
            context.isInspectable = isInspectable
            context.inspectionName = record.name
            context.unsupportedAPIs = Self.defaultUnsupportedAPIs
            Self.grantRequiredPermissions(on: context, for: extensionObject)

            if let existing = contexts.removeValue(forKey: record.id) {
                try? controller.unload(existing)
            }
            try controller.load(context)
            contexts[record.id] = context
            observeContextErrors(for: context, recordID: record.id, generation: generation)
            states[record.id] = .loaded
            notifyStateChange()

            if extensionObject.hasBackgroundContent {
                let recordID = record.id
                Task { @MainActor [weak self] in
                    do {
                        try await context.loadBackgroundContent()
                    } catch {
                        guard let self, self.loadGenerations[recordID] == generation else { return }
                        self.recordBackgroundLoadError(error, for: recordID)
                    }
                }
            }
        } catch {
            guard loadGenerations[record.id] == generation else { return }
            states[record.id] = .failed(Self.describe(error))
            notifyStateChange()
        }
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
            contexts.removeValue(forKey: recordID)
            states.removeValue(forKey: recordID)
            recordsByID.removeValue(forKey: recordID)
            orderedRecordIDs.removeAll { $0 == recordID }
            notifyStateChange()
        } catch {
            if !controller.extensionContexts.contains(context) {
                _ = nextGeneration(for: recordID)
                errorObservers.removeObserver(for: recordID)
                backgroundLoadErrors.removeValue(forKey: recordID)
                contexts.removeValue(forKey: recordID)
            }
            states[recordID] = .failed(Self.describe(error))
            notifyStateChange()
        }
    }

    /// 兼容按记录对象卸载的便捷重载。
    public func unload(_ record: SafarierExtensionRecord) {
        unload(record.id)
    }

    /// 清理指定扩展在当前扩展控制器中留存的本地存储数据。
    public func removeExtensionData(for recordID: UUID) async {
        let dataTypes = WKWebExtensionController.allExtensionDataTypes
        if let context = contexts[recordID] {
            if let dataRecord = await controller.dataRecord(ofTypes: dataTypes, for: context) {
                await controller.removeData(ofTypes: dataTypes, from: [dataRecord])
            }
            return
        }
        let targetIdentifier = recordID.uuidString
        let dataRecords = await controller.dataRecords(ofTypes: dataTypes)
        let matchingRecords = dataRecords.filter { $0.uniqueIdentifier == targetIdentifier }
        guard !matchingRecords.isEmpty else { return }
        await controller.removeData(ofTypes: dataTypes, from: matchingRecords)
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

    public func recordID(for context: WKWebExtensionContext) -> UUID? {
        contexts.first(where: { $0.value === context })?.key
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
                    guard let self, self.loadGenerations[recordID] == generation else { return }
                    self.notifyStateChange()
                }
            } else {
                Task { @MainActor [weak self] in
                    guard let self, self.loadGenerations[recordID] == generation else { return }
                    self.notifyStateChange()
                }
            }
        }
        errorObservers.setObserver(token, for: recordID)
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
        guard !isStartTaskRunning, activeLoadCount == 0, !settledContinuations.isEmpty else { return }
        let waiters = Array(settledContinuations.values)
        settledContinuations.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func cancelSettledWaiter(id: UUID) {
        settledContinuations.removeValue(forKey: id)?.resume()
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
    /// 完整保留 `requestedPermissionMatchPatterns` 与 `content_scripts[].matches`，仅排除纯可选且非必需的规则。
    static func requiredMatchPatterns(
        for extensionObject: WKWebExtension
    ) -> Set<WKWebExtension.MatchPattern> {
        let contentScriptPatterns = contentScriptMatchPatterns(from: extensionObject.manifest)
        let protectedRequiredPatterns = extensionObject.requestedPermissionMatchPatterns
            .union(contentScriptPatterns)
        let optionalOnlyPatterns = extensionObject.optionalPermissionMatchPatterns
            .subtracting(protectedRequiredPatterns)
        return protectedRequiredPatterns
            .union(extensionObject.allRequestedMatchPatterns.subtracting(optionalOnlyPatterns))
    }

    /// 显式授予扩展声明的必需权限与非可选匹配规则，使内容脚本和宿主权限在加载后立即可用。
    private static func grantRequiredPermissions(
        on context: WKWebExtensionContext,
        for extensionObject: WKWebExtension
    ) {
        for permission in extensionObject.requestedPermissions {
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
    static func describe(_ error: Error) -> String {
        let nsError = error as NSError
        let sanitized = sanitizeLocalPaths(in: nsError.localizedDescription)
        if sanitized.isEmpty {
            return "error \(nsError.domain) code \(nsError.code)"
        }
        return "\(sanitized) [\(nsError.domain):\(nsError.code)]"
    }

    private static func sanitizeLocalPaths(in raw: String) -> String {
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
        to configuration: WKWebViewConfiguration
    ) -> (runtime: (any WebExtensionRuntimeProtocol)?, state: CapabilityState) {
        guard #available(macOS 15.4, *) else {
            return (nil, .unavailable("WebExtension engine requires macOS 15.4 or newer"))
        }
        let records: [SafarierExtensionRecord]
        do {
            records = try workspace.enabledExtensions(for: profile.id)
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
        // 确保后台脚本、弹窗与选项页严格复用当前环境的隔离存储、进程池、代理链路、UA 与公开偏好设置。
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

        controllerConfig.defaultWebsiteDataStore = effectiveStore
        controllerConfig.webViewConfiguration = extensionWebViewConfiguration

        let controller = WKWebExtensionController(configuration: controllerConfig)
        configuration.webExtensionController = controller
        let runtime = WebExtensionRuntime(
            controller: controller,
            workspace: workspace,
            profileID: profile.id,
            profileMode: profile.mode,
            records: records
        )
        runtime.start()
        let state: CapabilityState = records.isEmpty
            ? .notRequested
            : .active("\(records.count) extension context(s) scheduled for native loading")
        return (runtime, state)
    }

    public static var isRuntimeAvailable: Bool {
        if #available(macOS 15.4, *) { return true }
        return false
    }
}
