import AppKit
import WebKit
import SafarierCore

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

/// Userscripts 扩展的原生消息适配器：承载 `UserscriptsNativeHost`、长连接端口广播与脚本目录选择。
@MainActor
@available(macOS 15.4, *)
final class UserscriptsNativeMessagingAdapter: ExtensionNativeMessagingHandler {
    private static var isPresentingDirectoryPicker = false

    let host: UserscriptsNativeHost
    private let workspaceRoot: URL
    private var messagePorts: [WKWebExtension.MessagePort] = []
    private var syncObserver: NSObjectProtocol?

    init(workspaceRoot: URL, allowDirectRemoteFetch: Bool) {
        self.workspaceRoot = workspaceRoot
        let remoteFetcher: UserscriptsNativeHost.RemoteTextFetcher?
        if allowDirectRemoteFetch {
            remoteFetcher = { url in try await Self.fetchRemoteText(url) }
        } else {
            remoteFetcher = nil
        }
        self.host = UserscriptsNativeHost(
            workspaceRoot: workspaceRoot,
            remoteFetcher: remoteFetcher,
            openDirectoryHandler: { dirURL in
                DispatchQueue.main.async {
                    NSWorkspace.shared.open(dirURL)
                }
                return true
            },
            chooseDirectoryHandler: { currentDir in
                await MainActor.run {
                    guard !Self.isPresentingDirectoryPicker else { return nil }
                    Self.isPresentingDirectoryPicker = true
                    defer { Self.isPresentingDirectoryPicker = false }
                    return Self.presentDirectoryPicker(initialDirectory: currentDir)
                }
            }
        )
        syncObserver = DistributedNotificationCenter.default().addObserver(
            forName: UserscriptsNativeHost.saveLocationChangedNotification,
            object: UserscriptsNativeHost.notificationScope(for: workspaceRoot),
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.broadcastSaveLocationChanged()
            }
        }
    }

    convenience init(session: BrowserSession) {
        let allowDirectRemoteFetch = !session.profile.hasOutboundProxy && !session.profile.bypassSystemProxy
        self.init(workspaceRoot: session.workspace.root, allowDirectRemoteFetch: allowDirectRemoteFetch)
    }

    deinit {
        if let syncObserver {
            DistributedNotificationCenter.default().removeObserver(syncObserver)
        }
    }

    func shutdown() {
        if let syncObserver {
            DistributedNotificationCenter.default().removeObserver(syncObserver)
            self.syncObserver = nil
        }
        for port in messagePorts where !port.isDisconnected {
            port.disconnect()
        }
        messagePorts.removeAll()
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

    /// 向所有活跃的 Userscripts 原生消息端口广播脚本目录变更事件，驱动弹窗、编辑器与后台自动刷新。
    func broadcastSaveLocationChanged() {
        messagePorts.removeAll { $0.isDisconnected }
        let payload: [String: Any] = ["name": "SAVE_LOCATION_CHANGED"]
        for port in messagePorts {
            port.sendMessage(payload, completionHandler: nil)
        }
    }

    // MARK: - 内部路由与辅助

    private func handleIncomingMessage(_ message: Any) async -> Any {
        let root = workspaceRoot
        return await host.handleMessage(message) {
            Task { @MainActor in
                // 跨进程通知立即投递给全部进程（含本进程观察者），统一驱动端口广播。
                UserscriptsNativeHost.postSaveLocationChanged(for: root)
            }
        }
    }

    private func isUserscriptsPortCandidate(
        applicationIdentifier: String?,
        extensionContext: WKWebExtensionContext
    ) -> Bool {
        let appID = applicationIdentifier?.lowercased()
        let isValidAppID = appID == nil || appID == "" || appID == "app" || appID?.contains("userscripts") == true
        guard isValidAppID else { return false }
        let name = extensionContext.safarierDisplayName
        let inspectName = extensionContext.inspectionName ?? ""
        return UserscriptsNativeHost.isUserscriptsExtensionName(name)
            || UserscriptsNativeHost.isUserscriptsExtensionName(inspectName)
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

    private final class HTTPOnlyRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            if let scheme = request.url?.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                completionHandler(request)
            } else {
                completionHandler(nil)
            }
        }
    }

    private nonisolated static func fetchRemoteText(_ url: URL) async throws -> String {
        guard let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host, !host.isEmpty else {
            throw URLError(.unsupportedURL)
        }
        let maxBytes = 5 * 1024 * 1024
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 20
        let redirectDelegate = HTTPOnlyRedirectDelegate()
        let urlSession = URLSession(configuration: config, delegate: redirectDelegate, delegateQueue: nil)
        defer { urlSession.finishTasksAndInvalidate() }
        let (data, response) = try await urlSession.data(from: url)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        guard data.count <= maxBytes else {
            throw URLError(.dataLengthExceedsMaximum)
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        return text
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
