import AppKit
import WebKit
import SafarierCore

/// 扩展动态权限申请的描述模型，便于界面展示与无头单测钩子拦截。
enum BrowserExtensionPermissionRequestKind: Equatable {
    case permissions([String])
    case urls([URL])
    case matchPatterns([String])
}

struct BrowserExtensionPermissionRequest: Equatable {
    let extensionName: String
    let kind: BrowserExtensionPermissionRequestKind
}

/// 扩展动态权限审批决策：支持仅本次允许（带过期时间）、始终允许与拒绝。
enum BrowserExtensionPermissionDecision: Equatable {
    case allowOnce(expirationDate: Date)
    case allowAlways
    case deny

    static let defaultTemporaryDuration: TimeInterval = 24 * 60 * 60
}

/// 2A 扩展启用/权限扩张的非阻塞确认协调器（不限 macOS 版本，供浏览器窗口与管理面板共用）。
/// 兼容 `TestWindowPresentation` 静默测试模式与依赖注入确认回调，绝不退化为阻塞主线程的 `NSAlert.runModal()`。
@MainActor
final class BrowserExtensionConsentPresenter {
    /// 可注入的权限确认回调（单测或自动化场景使用）。
    var consentHandler: (@MainActor (ExtensionConsentPromptContent) async -> Bool)?

    private var activePanels: [NonBlockingExtensionDialogPanel] = []

    var activePanelCount: Int { activePanels.count }

    /// 会话关闭或面板卸载前收口全部挂起中的确认面板，防止 continuation 泄漏。
    func shutdown() {
        let panels = activePanels
        activePanels.removeAll()
        for panel in panels {
            panel.resolveIfNeeded(.cancel)
        }
    }

    func requestConsent(
        _ content: ExtensionConsentPromptContent,
        relativeTo window: NSWindow?
    ) async -> Bool {
        if let consentHandler {
            return await consentHandler(content)
        }
        return await withCheckedContinuation { continuation in
            let panel = ExtensionConsentDialog.makeNonBlockingPanel(for: content)
            activePanels.append(panel)
            panel.onResolve = { [weak self, weak panel] choice, _ in
                if let panel {
                    self?.activePanels.removeAll { $0 === panel }
                }
                continuation.resume(returning: choice == .primary)
            }
            panel.present(relativeTo: window)
        }
    }
}

/// 扩展动态权限审批弹窗协调器：
/// 负责统一构造本地化权限说明，并在瞬态 Popup 打开或窗口已有 Sheet 时使用非阻塞独立面板，避免阻塞主线程或提前关闭 Popover。
@MainActor
@available(macOS 15.4, *)
final class BrowserExtensionPermissionPrompter {
    /// 可注入的动态权限审批回调（单测或自动化场景使用，避免阻塞在模态 NSAlert 上）。
    var permissionPromptHandler: (@MainActor (BrowserExtensionPermissionRequest) -> Bool)?
    /// 细粒度动态权限审批回调（支持返回「仅本次允许（带有效期）/ 始终允许 / 拒绝」）。
    var permissionDecisionHandler: (@MainActor (BrowserExtensionPermissionRequest) -> BrowserExtensionPermissionDecision)?

    private var activePermissionPanels: [NonBlockingExtensionDialogPanel] = []

    /// 会话终止前取消全部挂起中的权限审批面板，确保 WebKit 权限回调可靠收口。
    func shutdown() {
        let panels = activePermissionPanels
        activePermissionPanels.removeAll()
        for panel in panels {
            panel.resolveIfNeeded(.cancel)
        }
    }

    func promptForPermissionSet<Item>(
        _ items: Set<Item>,
        kind: BrowserExtensionPermissionRequestKind,
        extensionName: String,
        targetWindow: NSWindow?,
        popupController: BrowserExtensionPopupController,
        completionHandler: @escaping (Set<Item>, Date?) -> Void
    ) {
        let request = BrowserExtensionPermissionRequest(
            extensionName: extensionName,
            kind: kind
        )
        promptPermission(
            request: request,
            attachedTo: targetWindow,
            popupController: popupController
        ) { decision in
            switch decision {
            case .allowOnce(let expirationDate):
                completionHandler(items, expirationDate)
            case .allowAlways:
                completionHandler(items, nil)
            case .deny:
                completionHandler([], nil)
            }
        }
    }

    private func promptPermission(
        request: BrowserExtensionPermissionRequest,
        attachedTo window: NSWindow?,
        popupController: BrowserExtensionPopupController,
        completion: @escaping (BrowserExtensionPermissionDecision) -> Void
    ) {
        if let decisionHandler = permissionDecisionHandler {
            completion(decisionHandler(request))
            return
        }
        if let handler = permissionPromptHandler {
            completion(handler(request) ? .allowAlways : .deny)
            return
        }

        let activePopover = popupController.activePopover
        let popoverActive = activePopover?.isShown == true
        // 窗口已挂载 Sheet 或正打开瞬态 Popup 时使用独立非阻塞面板并按引用计数保活原 Popover，绝不退化阻塞 runModal() 或锁死 behavior。
        if popoverActive || window == nil || window?.attachedSheet != nil {
            let releasePopoverHold: (@MainActor () -> Void)? = activePopover.map {
                popupController.retainPopoverBehavior(for: $0, requireShown: true)
            }
            let message = Self.permissionInformativeText(for: request)
            let panel = NonBlockingExtensionDialogPanel(
                title: L10n.text("扩展「%@」请求额外权限", request.extensionName),
                message: message,
                inputDefault: nil,
                primaryTitle: L10n.text("仅本次允许"),
                secondaryTitle: L10n.text("始终允许"),
                cancelTitle: L10n.text("拒绝")
            )
            activePermissionPanels.append(panel)
            panel.onResolve = { [weak self, weak panel] choice, _ in
                if let panel {
                    self?.activePermissionPanels.removeAll { $0 === panel }
                }
                releasePopoverHold?()
                switch choice {
                case .primary:
                    completion(.allowOnce(expirationDate: Date().addingTimeInterval(BrowserExtensionPermissionDecision.defaultTemporaryDuration)))
                case .secondary:
                    completion(.allowAlways)
                case .cancel:
                    completion(.deny)
                }
            }
            panel.present(relativeTo: window)
            return
        }

        let alert = makePermissionAlert(for: request)
        alert.beginSheetModal(for: window!) { response in
            switch response {
            case .alertFirstButtonReturn:
                completion(.allowOnce(expirationDate: Date().addingTimeInterval(BrowserExtensionPermissionDecision.defaultTemporaryDuration)))
            case .alertSecondButtonReturn:
                completion(.allowAlways)
            default:
                completion(.deny)
            }
        }
    }

    /// 将英文 WebExtension 权限名翻译为清晰易懂的中文说明（复用共享 `ExtensionConsentDialog` 映射）。
    static func localizedPermissionDescription(for rawPermission: String) -> String {
        ExtensionConsentDialog.localizedPermissionDescription(for: rawPermission)
    }

    static func permissionInformativeText(for request: BrowserExtensionPermissionRequest) -> String {
        let base: String
        switch request.kind {
        case .permissions(let list):
            let items = list.map { "• \(localizedPermissionDescription(for: $0))" }.joined(separator: "\n")
            base = L10n.text("此扩展请求获得以下权限：\n%@", items)
        case .urls(let urls):
            let items = urls.map { "• \($0.host ?? $0.absoluteString)" }.joined(separator: "\n")
            base = L10n.text("此扩展请求访问以下网站：\n%@", items)
        case .matchPatterns(let patterns):
            let items = patterns.map { "• \($0)" }.joined(separator: "\n")
            base = L10n.text("此扩展请求访问以下网址规则：\n%@", items)
        }
        return base + "\n\n" + L10n.text("选择「仅本次允许」将在 24 小时内有效。")
    }

    func makePermissionAlert(for request: BrowserExtensionPermissionRequest) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = L10n.text("扩展「%@」请求额外权限", request.extensionName)
        alert.informativeText = Self.permissionInformativeText(for: request)
        alert.addButton(withTitle: L10n.text("仅本次允许"))
        alert.addButton(withTitle: L10n.text("始终允许"))
        alert.addButton(withTitle: L10n.text("拒绝")).keyEquivalent = "\u{1b}"
        return alert
    }
}

// MARK: - BrowserExtensionBridge 动态权限审批转发

@available(macOS 15.4, *)
extension BrowserExtensionBridge {
    static func localizedPermissionDescription(for rawPermission: String) -> String {
        BrowserExtensionPermissionPrompter.localizedPermissionDescription(for: rawPermission)
    }

    static func permissionInformativeText(for request: BrowserExtensionPermissionRequest) -> String {
        BrowserExtensionPermissionPrompter.permissionInformativeText(for: request)
    }

    func makePermissionAlert(for request: BrowserExtensionPermissionRequest) -> NSAlert {
        permissionPrompter.makePermissionAlert(for: request)
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        promptForPermissions permissions: Set<WKWebExtension.Permission>,
        in tab: (any WKWebExtensionTab)?,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping (Set<WKWebExtension.Permission>, Date?) -> Void
    ) {
        let filteredPermissions: Set<WKWebExtension.Permission>
        if session?.isPrivate == true {
            filteredPermissions = permissions.filter {
                !ExtensionPermissionSummary.declarativeNetRequestPermissions.contains($0.rawValue)
            }
            guard !filteredPermissions.isEmpty else {
                completionHandler([], nil)
                return
            }
        } else {
            filteredPermissions = permissions
        }
        promptForPermissionSet(
            filteredPermissions,
            kind: .permissions(filteredPermissions.map(\.rawValue).sorted()),
            in: tab,
            for: extensionContext,
            completionHandler: completionHandler
        )
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        promptForPermissionToAccess urls: Set<URL>,
        in tab: (any WKWebExtensionTab)?,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping (Set<URL>, Date?) -> Void
    ) {
        promptForPermissionSet(
            urls,
            kind: .urls(urls.sorted { $0.absoluteString < $1.absoluteString }),
            in: tab,
            for: extensionContext,
            completionHandler: completionHandler
        )
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        promptForPermissionMatchPatterns matchPatterns: Set<WKWebExtension.MatchPattern>,
        in tab: (any WKWebExtensionTab)?,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping (Set<WKWebExtension.MatchPattern>, Date?) -> Void
    ) {
        promptForPermissionSet(
            matchPatterns,
            kind: .matchPatterns(matchPatterns.map(\.string).sorted()),
            in: tab,
            for: extensionContext,
            completionHandler: completionHandler
        )
    }

    private func promptForPermissionSet<Item>(
        _ items: Set<Item>,
        kind: BrowserExtensionPermissionRequestKind,
        in tab: (any WKWebExtensionTab)?,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping (Set<Item>, Date?) -> Void
    ) {
        let targetWindow = (tab as? BrowserExtensionTab)?.controller?.window ?? session?.frontmostController?.window
        permissionPrompter.promptForPermissionSet(
            items,
            kind: kind,
            extensionName: extensionContext.safarierDisplayName,
            targetWindow: targetWindow,
            popupController: popupController,
            completionHandler: completionHandler
        )
    }
}
