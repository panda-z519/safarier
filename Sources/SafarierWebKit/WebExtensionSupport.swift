import Foundation
import WebKit
import SafarierCore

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

    public init(
        id: UUID,
        name: String,
        displayName: String,
        version: String,
        manifestVersion: Double,
        state: WebExtensionLoadState,
        hasOptionsPage: Bool,
        hasAction: Bool
    ) {
        self.id = id
        self.name = name
        self.displayName = displayName
        self.version = version
        self.manifestVersion = manifestVersion
        self.state = state
        self.hasOptionsPage = hasOptionsPage
        self.hasAction = hasAction
    }
}

@MainActor
public protocol WebExtensionRuntimeProtocol: AnyObject {
    var states: [UUID: WebExtensionLoadState] { get }
    var onStateChange: (@MainActor () -> Void)? { get set }
    func waitUntilSettled() async
    func load(_ record: SafarierExtensionRecord) async
    func unload(_ recordID: UUID)
    func setInspectable(_ inspectable: Bool)
    func loadedRecordIDs() -> [UUID]
    func snapshots() -> [WebExtensionSnapshot]
}

@MainActor
@available(macOS 15.4, *)
public final class WebExtensionRuntime: WebExtensionRuntimeProtocol {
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
    /// 每条扩展的加载代数令牌，用于防止并发 `load`/`unload` 交错导致重复加载或脏状态回写。
    private var loadGenerations: [UUID: UInt64] = [:]
    private var loadTask: Task<Void, Never>?
    private var isStartTaskRunning = false
    private var activeLoadCount = 0
    private var settledContinuations: [CheckedContinuation<Void, Never>] = []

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
            if isStartTaskRunning, let task = loadTask {
                await task.value
            }
            if !isStartTaskRunning && activeLoadCount == 0 {
                return
            }
            await withCheckedContinuation { continuation in
                settledContinuations.append(continuation)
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
        if let existing = contexts.removeValue(forKey: record.id) {
            try? controller.unload(existing)
        }
        states[record.id] = .pending
        notifyStateChange()

        do {
            let baseURL = workspace.extensionsDirectory.appendingPathComponent(record.id.uuidString, isDirectory: true)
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
            Self.grantRequiredPermissions(on: context, for: extensionObject)

            if let existing = contexts.removeValue(forKey: record.id) {
                try? controller.unload(existing)
            }
            try controller.load(context)
            contexts[record.id] = context
            states[record.id] = .loaded
            notifyStateChange()
        } catch {
            guard loadGenerations[record.id] == generation else { return }
            states[record.id] = .failed(Self.describe(error))
            notifyStateChange()
        }
    }

    /// 按扩展记录标识卸载扩展上下文，并令进行中的异步加载失效。
    /// 仅在 WebKit 控制器卸载成功后才移出 `recordsByID` 与 `orderedRecordIDs`；失败时保留记录可见以便上层展示错误。
    public func unload(_ recordID: UUID) {
        _ = nextGeneration(for: recordID)
        guard let context = contexts[recordID] else {
            let hadTrackedState = states.removeValue(forKey: recordID) != nil
            let hadRecord = recordsByID.removeValue(forKey: recordID) != nil
            orderedRecordIDs.removeAll { $0 == recordID }
            if hadTrackedState || hadRecord {
                notifyStateChange()
            }
            return
        }
        do {
            try controller.unload(context)
            contexts.removeValue(forKey: recordID)
            states.removeValue(forKey: recordID)
            recordsByID.removeValue(forKey: recordID)
            orderedRecordIDs.removeAll { $0 == recordID }
            notifyStateChange()
        } catch {
            if !controller.extensionContexts.contains(context) {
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
        return WebExtensionSnapshot(
            id: record.id,
            name: record.name,
            displayName: displayName,
            version: record.version,
            manifestVersion: record.manifestVersion,
            state: state,
            hasOptionsPage: hasOptionsPage,
            hasAction: hasAction
        )
    }

    public func snapshots() -> [WebExtensionSnapshot] {
        orderedRecordIDs.compactMap { snapshot(for: $0) }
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
        let waiters = settledContinuations
        settledContinuations.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    /// 显式授予扩展声明的必需权限与非可选匹配规则，使内容脚本和宿主权限在加载后立即可用。
    private static func grantRequiredPermissions(
        on context: WKWebExtensionContext,
        for extensionObject: WKWebExtension
    ) {
        for permission in extensionObject.requestedPermissions {
            context.setPermissionStatus(.grantedExplicitly, for: permission)
        }
        let optionalOnlyPatterns = extensionObject.optionalPermissionMatchPatterns
            .subtracting(extensionObject.requestedPermissionMatchPatterns)
        let requiredMatchPatterns = extensionObject.requestedPermissionMatchPatterns
            .union(extensionObject.allRequestedMatchPatterns)
            .subtracting(optionalOnlyPatterns)
        for pattern in requiredMatchPatterns {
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
        // 确保后台脚本、弹窗与选项页严格复用当前环境的隔离存储、代理链路、UA 与公开偏好设置。
        let extensionWebViewConfiguration = WKWebViewConfiguration()
        extensionWebViewConfiguration.websiteDataStore = effectiveStore
        extensionWebViewConfiguration.applicationNameForUserAgent = configuration.applicationNameForUserAgent
        extensionWebViewConfiguration.preferences.isElementFullscreenEnabled = configuration.preferences.isElementFullscreenEnabled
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
