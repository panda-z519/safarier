import AppKit
import WebKit
import SafarierCore
import SafarierNetwork
import SafarierWebKit

/// WebExtension 原生消息处理协议：由 `BrowserExtensionBridge` 按顺序路由单次消息与长连接端口，避免桥接层硬编码具体扩展宿主。
@MainActor
@available(macOS 15.4, *)
protocol ExtensionNativeMessagingHandler: AnyObject {
    /// 判断是否应接管该次 `sendNativeMessage` 调用。
    func canHandleMessage(
        _ message: Any,
        applicationIdentifier: String?,
        for extensionContext: WKWebExtensionContext
    ) -> Bool

    /// 处理单次原生消息并通过 `replyHandler` 返回 JSON 兼容响应。
    func sendMessage(
        _ message: Any,
        toApplicationWithIdentifier applicationIdentifier: String?,
        for extensionContext: WKWebExtensionContext,
        replyHandler: @escaping (Any?, Error?) -> Void
    )

    /// 判断是否应接管该 `connectNative` 端口连接。
    func canHandlePort(
        _ messagePort: WKWebExtension.MessagePort,
        for extensionContext: WKWebExtensionContext
    ) -> Bool

    /// 绑定并接管原生消息长连接端口。
    func connect(
        using messagePort: WKWebExtension.MessagePort,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping (Error?) -> Void
    )

    /// 会话关闭时清理活跃端口与跨进程观察者。
    func shutdown()
}

@available(macOS 15.4, *)
extension WKWebExtensionContext {
    /// 统一解析用于权限提示与路由身份校验的扩展展示名称。
    var safarierDisplayName: String {
        if let name = webExtension.displayName, !name.isEmpty {
            return name
        }
        return inspectionName ?? uniqueIdentifier
    }
}

/// Userscripts 扩展的原生消息适配器：承载按环境隔离的 `UserscriptsNativeHost`、代理安全远程拉取、长连接端口广播与脚本目录选择。
@MainActor
@available(macOS 15.4, *)
final class UserscriptsNativeMessagingAdapter: ExtensionNativeMessagingHandler {
    private static var isPresentingDirectoryPicker = false

    /// 跨隔离安全管理跨进程分布式通知观察者令牌，确保 `shutdown` 与 `deinit` 可靠注销。
    private final class DistributedObserverRegistry: @unchecked Sendable {
        private let lock = NSLock()
        private var tokens: [NSObjectProtocol] = []

        func add(_ token: NSObjectProtocol) {
            lock.lock()
            tokens.append(token)
            lock.unlock()
        }

        func removeAll() {
            let all: [NSObjectProtocol]
            lock.lock()
            all = tokens
            tokens.removeAll()
            lock.unlock()
            for token in all {
                DistributedNotificationCenter.default().removeObserver(token)
            }
        }

        deinit {
            removeAll()
        }
    }

    let host: UserscriptsNativeHost
    private let workspace: SafarierWorkspace
    private let workspaceRoot: URL
    private weak var runtime: WebExtensionRuntime?
    private let recordIDResolver: (@MainActor (WKWebExtensionContext) -> UUID?)?
    private var messagePorts: [WKWebExtension.MessagePort] = []
    private let observerRegistry = DistributedObserverRegistry()
    private var pendingBroadcastTask: Task<Void, Never>?
    /// 按扩展记录 UUID 缓存 `extensions.json` 中的记录元数据，避免每次原生消息都在主线程加锁读盘。
    private var cachedRecordsByID: [UUID: SafarierExtensionRecord]?
    /// 记录从磁盘刷新 `extensions.json` 缓存的次数（供单测验证高频消息不重复读盘）。
    private(set) var extensionRecordDiskReadCount = 0
    /// 记录已执行的端口广播次数（供测试与诊断核验无重复广播）。
    private(set) var saveLocationBroadcastCount = 0

    init(
        workspaceRoot: URL,
        profileID: UUID? = nil,
        effectiveOutboundProxy: WebViewConfigurationFactory.Output.EffectiveOutboundProxy? = nil,
        bypassSystemProxy: Bool = false,
        allowsLocalNetworkAccess: Bool = false,
        runtime: WebExtensionRuntime? = nil,
        recordIDResolver: (@MainActor (WKWebExtensionContext) -> UUID?)? = nil,
        chooseDirectoryHandler: UserscriptsNativeHost.ChooseDirectoryHandler? = nil
    ) {
        self.workspaceRoot = workspaceRoot
        self.workspace = SafarierWorkspace(root: workspaceRoot)
        self.runtime = runtime
        self.recordIDResolver = recordIDResolver
        let outboundProxy = effectiveOutboundProxy
        let bypass = bypassSystemProxy
        let allowsLocalNetwork = allowsLocalNetworkAccess
        // 3A 严格复用当前环境生效代理与 Fail-Closed 策略，绝不绕过代理直连；
        // 当环境开启本地网络拦截时，前置拦截全部本地/局域网地址，与底层 SSRF 校验形成双保险；
        // 同时将调用方指定的 `maxBytes` 透传至传输层硬截断，避免超大远端响应读入内存。
        let boundedRemoteFetcher: UserscriptsNativeHost.BoundedRemoteTextFetcher = { url, maxBytes in
            if !allowsLocalNetwork, LocalNetworkGuard.isLocal(url) {
                throw ProxyRemoteTextFetchError.forbiddenHost(url.host ?? url.absoluteString)
            }
            return try await ProxyRemoteTextFetcher.fetchText(
                from: url,
                proxy: outboundProxy?.proxy,
                password: outboundProxy?.password,
                bypassSystemProxy: bypass,
                maxBytes: maxBytes
            )
        }
        let resolvedChooseDirectoryHandler: UserscriptsNativeHost.ChooseDirectoryHandler = chooseDirectoryHandler ?? { currentDir in
            await MainActor.run {
                guard !Self.isPresentingDirectoryPicker else { return nil }
                Self.isPresentingDirectoryPicker = true
                defer { Self.isPresentingDirectoryPicker = false }
                return Self.presentDirectoryPicker(initialDirectory: currentDir)
            }
        }
        self.host = UserscriptsNativeHost(
            workspaceRoot: workspaceRoot,
            profileID: profileID,
            openDirectoryHandler: { dirURL in
                DispatchQueue.main.async {
                    NSWorkspace.shared.open(dirURL)
                }
                return true
            },
            chooseDirectoryHandler: resolvedChooseDirectoryHandler,
            boundedRemoteFetcher: boundedRemoteFetcher
        )
        let scope = UserscriptsNativeHost.notificationScope(for: workspaceRoot)
        let saveLocationObserver = DistributedNotificationCenter.default().addObserver(
            forName: UserscriptsNativeHost.saveLocationChangedNotification,
            object: scope,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.invalidateExtensionRecordCache()
                self?.scheduleCoalescedSaveLocationBroadcast()
            }
        }
        observerRegistry.add(saveLocationObserver)

        let configObserver = DistributedNotificationCenter.default().addObserver(
            forName: UserscriptsNativeHost.configChangedNotification,
            object: scope,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                // 普通脚本启停/策略变更仅刷新扩展记录内存缓存；
                // 切勿向长连接广播 SAVE_LOCATION_CHANGED，否则原版 Userscripts 后台会强行打开并切换到 Userscripts page 设置页，
                // 导致弹窗重载后变成 "Popup inactive on extension page"。
                self?.invalidateExtensionRecordCache()
            }
        }
        observerRegistry.add(configObserver)

        let extScope = ExtensionsSyncNotification.workspaceScope(for: workspaceRoot)
        let extensionsSyncObserver = DistributedNotificationCenter.default().addObserver(
            forName: ExtensionsSyncNotification.notificationName,
            object: extScope,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.invalidateExtensionRecordCache()
            }
        }
        observerRegistry.add(extensionsSyncObserver)
    }

    convenience init(workspaceRoot: URL, allowDirectRemoteFetch: Bool) {
        self.init(
            workspaceRoot: workspaceRoot,
            profileID: nil,
            effectiveOutboundProxy: nil,
            bypassSystemProxy: !allowDirectRemoteFetch
        )
    }

    convenience init(session: BrowserSession, runtime: WebExtensionRuntime? = nil) {
        // 若环境声明了代理/节点/本机直连但有效出口代理缺失，也保持 bypassSystemProxy = true 强制 Fail-Closed。
        let failClosedIfNoProxy = session.profile.hasOutboundProxy || session.profile.bypassSystemProxy
        let resolvedRuntime = runtime ?? (session.extensionRuntime as? WebExtensionRuntime)
        self.init(
            workspaceRoot: session.workspace.root,
            profileID: session.profile.id,
            effectiveOutboundProxy: session.effectiveOutboundProxy,
            bypassSystemProxy: failClosedIfNoProxy,
            allowsLocalNetworkAccess: session.profile.allowsLocalNetworkAccess,
            runtime: resolvedRuntime
        )
    }

    deinit {
        observerRegistry.removeAll()
    }

    func shutdown() {
        pendingBroadcastTask?.cancel()
        pendingBroadcastTask = nil
        observerRegistry.removeAll()
        cachedRecordsByID = nil
        for port in messagePorts where !port.isDisconnected {
            port.disconnect()
        }
        messagePorts.removeAll()
    }

    /// 主动失效扩展记录内存缓存（跨进程扩展变更或配置刷新时调用）。
    func invalidateExtensionRecordCache() {
        cachedRecordsByID = nil
    }

    /// 通过 `WebExtensionRuntime.recordID(for:)` 解析当前上下文对应的扩展记录 ID：
    /// 彻底兼容新的派生 `uniqueIdentifier`（SHA256/随机隔离标识）与旧版 `record.id.uuidString`，避免原生宿主路由断联。
    private func resolveRecordID(for extensionContext: WKWebExtensionContext) -> UUID? {
        if let recordIDResolver {
            return recordIDResolver(extensionContext)
        }
        if let runtime {
            return runtime.recordID(for: extensionContext)
        }
        return nil
    }

    private func cachedExtensionRecord(for recordUUID: UUID) -> SafarierExtensionRecord? {
        if let cached = cachedRecordsByID?[recordUUID] {
            return cached
        }
        // 首次查询或缓存未命中该 UUID 时立即回源刷新（消除分布式通知异步窗口期脏缓存），
        // 且仅在读盘成功时写回缓存，避免瞬时读盘错误永久写入空负缓存。
        extensionRecordDiskReadCount += 1
        guard let records = try? workspace.extensionRecords() else {
            return nil
        }
        let updated = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })
        cachedRecordsByID = updated
        return updated[recordUUID]
    }

    // MARK: - ExtensionNativeMessagingHandler

    func canHandleMessage(
        _ message: Any,
        applicationIdentifier: String?,
        for extensionContext: WKWebExtensionContext
    ) -> Bool {
        // 严格校验发送方扩展身份为 Userscripts，防止同环境其他 nativeMessaging 扩展越权读写脚本目录。
        guard isUserscriptsPortCandidate(applicationIdentifier: applicationIdentifier, extensionContext: extensionContext) else {
            return false
        }
        return UserscriptsNativeHost.isUserscriptsMessage(message)
    }

    func sendMessage(
        _ message: Any,
        toApplicationWithIdentifier applicationIdentifier: String?,
        for extensionContext: WKWebExtensionContext,
        replyHandler: @escaping (Any?, Error?) -> Void
    ) {
        let capturedMessage = message
        Task { @MainActor [weak self] in
            guard let self else {
                replyHandler(nil, nil)
                return
            }
            let reply = await self.handleIncomingMessage(capturedMessage)
            replyHandler(reply, nil)
        }
    }

    func canHandlePort(
        _ messagePort: WKWebExtension.MessagePort,
        for extensionContext: WKWebExtensionContext
    ) -> Bool {
        isUserscriptsPortCandidate(
            applicationIdentifier: messagePort.applicationIdentifier,
            extensionContext: extensionContext
        )
    }

    func connect(
        using messagePort: WKWebExtension.MessagePort,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping (Error?) -> Void
    ) {
        messagePorts.append(messagePort)
        messagePort.disconnectHandler = { [weak self, weak messagePort] _ in
            guard let self, let messagePort else { return }
            self.messagePorts.removeAll { $0 === messagePort }
        }
        messagePort.messageHandler = { [weak self, weak messagePort] incoming, _ in
            guard let self, let messagePort, let incoming else { return }
            Task { @MainActor [weak self, weak messagePort] in
                guard let self else { return }
                let reply = await self.handleIncomingMessage(incoming)
                guard let messagePort, !messagePort.isDisconnected else { return }
                try? await messagePort.sendMessage(reply)
            }
        }
        completionHandler(nil)
    }

    /// 合并短窗口内重复的 `saveLocationChanged` 跨进程通知，避免向端口重复广播。
    private func scheduleCoalescedSaveLocationBroadcast() {
        guard pendingBroadcastTask == nil else { return }
        pendingBroadcastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 30_000_000)
            guard !Task.isCancelled, let self else { return }
            self.pendingBroadcastTask = nil
            self.broadcastSaveLocationChanged()
        }
    }

    /// 向所有活跃的 Userscripts 原生消息端口广播脚本目录变更事件，驱动弹窗、编辑器与后台自动刷新。
    func broadcastSaveLocationChanged() {
        saveLocationBroadcastCount += 1
        messagePorts.removeAll { $0.isDisconnected }
        let payload: [String: Any] = ["name": "SAVE_LOCATION_CHANGED"]
        for port in messagePorts {
            port.sendMessage(payload, completionHandler: nil)
        }
    }

    // MARK: - 内部路由与辅助

    private func handleIncomingMessage(_ message: Any) async -> Any {
        // `UserscriptsNativeHost.handleChangeSaveLocation` 内部已统一发出跨进程变更通知，此处不再重复补发。
        await host.handleMessage(message)
    }

    /// 严格核验发送方扩展身份为 Userscripts：先通过 `runtime.recordID(for:)` 定位工作区已登记扩展记录（未命中一律 Fail-Closed 拒绝），
    /// 再结合应用标识、manifest 权限与官方内容脚本结构特征、工作区记录 `logicalID` 精确白名单校验，防止越权访问脚本目录。
    func isUserscriptsPortCandidate(
        applicationIdentifier: String?,
        extensionContext: WKWebExtensionContext
    ) -> Bool {
        guard let recordID = resolveRecordID(for: extensionContext),
              let record = cachedExtensionRecord(for: recordID) else {
            return false
        }
        return Self.isTrustedUserscriptsIdentity(
            applicationIdentifier: applicationIdentifier,
            displayName: extensionContext.safarierDisplayName,
            inspectionName: extensionContext.inspectionName,
            manifest: extensionContext.webExtension.manifest,
            recordLogicalID: record.logicalID
        )
    }

    static func isTrustedUserscriptsIdentity(
        applicationIdentifier: String?,
        displayName: String,
        inspectionName: String?,
        manifest: [String: Any],
        recordLogicalID: String?
    ) -> Bool {
        let appID = applicationIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isValidAppID = appID == nil
            || appID == ""
            || appID == "app"
            || appID == "com.userscripts.macos"
            || appID == "com.quoid.userscripts"
            || appID?.hasPrefix("com.userscripts.") == true
            || appID?.hasPrefix("j74q8v8v8n.com.userscripts.") == true
            || appID?.hasPrefix("com.quoid.userscripts.") == true
        guard isValidAppID else { return false }

        // 必须在 manifest 中显式声明 nativeMessaging 权限。
        let permissions = (manifest["permissions"] as? [String] ?? [])
            + (manifest["optional_permissions"] as? [String] ?? [])
        guard permissions.contains("nativeMessaging") else { return false }

        // 合并读取 MV3 `host_permissions` 以及 `content_scripts[].matches`，避免目录/ZIP 导入的 MV3 Userscripts 被误拒。
        let hostPermissions = manifest["host_permissions"] as? [String] ?? []
        let contentScripts = manifest["content_scripts"] as? [[String: Any]] ?? []
        let contentScriptMatches = contentScripts.flatMap { $0["matches"] as? [String] ?? [] }
        let hasAllURLsPermission = permissions.contains("<all_urls>")
            || hostPermissions.contains("<all_urls>")
            || contentScriptMatches.contains("<all_urls>")

        let hasOfficialContentScriptSignature = contentScripts.contains { entry in
            let jsFiles = (entry["js"] as? [String] ?? []).map { $0.lowercased() }
            let matches = (entry["matches"] as? [String] ?? []).map { $0.lowercased() }
            return jsFiles.contains(where: { $0.contains("userscripts.js") || $0.contains("dot-user-js") })
                || matches.contains(where: { $0.contains(".user.js") || $0.contains(".user.css") })
        }

        // 若工作区记录存在 logicalID，则仅放行精确白名单或严格锚定前缀，阻断 `com.evil.com.userscripts.x` 等绕过。
        let normalizedLogicalID = recordLogicalID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let logicalID = normalizedLogicalID, !logicalID.isEmpty {
            let trustedExactLogicalIDs: Set<String> = [
                "com.userscripts.macos",
                "com.quoid.userscripts",
            ]
            let trustedLogicalIDPrefixes = [
                "com.userscripts.",
                "j74q8v8v8n.com.userscripts.",
                "com.quoid.userscripts.",
            ]
            let isTrustedLogicalID = trustedExactLogicalIDs.contains(logicalID)
                || trustedLogicalIDPrefixes.contains(where: { logicalID.hasPrefix($0) })
            return isTrustedLogicalID
        }

        // 缺失 logicalID（例如目录/ZIP 导入的未签名扩展）时收紧为三重强校验，缺一不可：
        // 1. 精确名称白名单（禁止宽泛前缀绕过）；
        // 2. 具备 `<all_urls>` 权限（permissions / host_permissions / content_scripts.matches 之一）；
        // 3. 具备官方 Userscripts 内容脚本签名（userscripts.js / dot-user-js / .user.js / .user.css）。
        let normalizedNames = [displayName, inspectionName ?? ""]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        let trustedExactNames: Set<String> = [
            "userscripts",
            "userscripts safari",
        ]
        let hasTrustedExactName = normalizedNames.contains { trustedExactNames.contains($0) }
        return hasTrustedExactName
            && !contentScripts.isEmpty
            && hasAllURLsPermission
            && hasOfficialContentScriptSignature
    }

    static func makeDirectoryOpenPanel(initialDirectory: URL) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.title = L10n.text("选择 Userscripts 脚本目录")
        panel.message = L10n.text("选择一个文件夹用于保存和加载 .user.js / .user.css 用户脚本（可直接指向原版 Safari Userscripts 目录）")
        panel.prompt = L10n.text("选择目录")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.directoryURL = initialDirectory
        return panel
    }

    private static func presentDirectoryPicker(initialDirectory: URL) -> URL? {
        let panel = makeDirectoryOpenPanel(initialDirectory: initialDirectory)
        return panel.runModal() == .OK ? panel.url : nil
    }
}

// MARK: - BrowserExtensionBridge 原生消息路由

@available(macOS 15.4, *)
extension BrowserExtensionBridge {
    /// 兼容既有访问点的只读转发属性：返回已注册的 Userscripts 原生宿主实例。
    var userscriptsHost: UserscriptsNativeHost? {
        nativeMessagingHandlers.compactMap { ($0 as? UserscriptsNativeMessagingAdapter)?.host }.first
    }

    /// 向已注册的 Userscripts 适配器广播脚本目录变更事件（兼容既有调用点）。
    func broadcastUserscriptsSaveLocationChanged() {
        for handler in nativeMessagingHandlers {
            (handler as? UserscriptsNativeMessagingAdapter)?.broadcastSaveLocationChanged()
        }
    }

    /// 同步失效原生消息适配器的扩展记录缓存，避免热导入/升级窗口期命中旧缓存。
    func invalidateNativeMessagingCaches() {
        for handler in nativeMessagingHandlers {
            (handler as? UserscriptsNativeMessagingAdapter)?.invalidateExtensionRecordCache()
        }
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        sendMessage message: Any,
        toApplicationWithIdentifier applicationIdentifier: String?,
        for extensionContext: WKWebExtensionContext,
        replyHandler: @escaping (Any?, Error?) -> Void
    ) {
        guard let handler = nativeMessagingHandlers.first(where: {
            $0.canHandleMessage(message, applicationIdentifier: applicationIdentifier, for: extensionContext)
        }) else {
            let error = NSError(
                domain: "Safarier.WebExtension.NativeMessaging",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Native messaging host unavailable for application identifier: \(applicationIdentifier ?? "default")"]
            )
            replyHandler(nil, error)
            return
        }
        handler.sendMessage(
            message,
            toApplicationWithIdentifier: applicationIdentifier,
            for: extensionContext,
            replyHandler: replyHandler
        )
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        connectUsing messagePort: WKWebExtension.MessagePort,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping (Error?) -> Void
    ) {
        guard let handler = nativeMessagingHandlers.first(where: {
            $0.canHandlePort(messagePort, for: extensionContext)
        }) else {
            let error = NSError(
                domain: "Safarier.WebExtension.NativeMessaging",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Native messaging port unavailable"]
            )
            completionHandler(error)
            return
        }
        handler.connect(using: messagePort, for: extensionContext, completionHandler: completionHandler)
    }
}
