import AppKit
import SwiftUI
import SafarierCore

/// 2A 扩展权限确认的目标作用范围描述（供 ManagerGUI / Browser / CLI 统一复用）。
enum ExtensionConsentTargetScope: Equatable, Sendable {
    /// 全局启用作用域（确认后写入 `globalConsentFingerprint` 并覆盖所有继承环境）。
    case global
    /// 单个环境作用域（含是否临时无痕环境，用于说明 DNR 限制与数据隔离范围）。
    case profile(name: String, isEphemeral: Bool)
    /// 批量多环境作用域。
    case profiles(count: Int, includesEphemeral: Bool)

    var isEphemeralContext: Bool {
        switch self {
        case .global:
            return false
        case .profile(_, let isEphemeral):
            return isEphemeral
        case .profiles(_, let includesEphemeral):
            return includesEphemeral
        }
    }
}

/// 2A 扩展权限确认的共享展示内容模型，统一承接首次启用与升级后权限扩张两类场景。
struct ExtensionConsentPromptContent: Equatable, Sendable, Identifiable {
    let id: UUID
    let record: SafarierExtensionRecord
    let evaluation: ExtensionConsentEvaluation
    let reason: ExtensionConsentReason
    let targetScope: ExtensionConsentTargetScope
    let title: String
    let subtitle: String
    let addedPermissionLines: [String]
    let allPermissionLines: [String]
    let primaryButtonTitle: String
    let cancelButtonTitle: String

    init(
        id: UUID = UUID(),
        record: SafarierExtensionRecord,
        evaluation: ExtensionConsentEvaluation,
        targetScope: ExtensionConsentTargetScope
    ) {
        self.id = id
        self.record = record
        self.evaluation = evaluation
        let resolvedReason: ExtensionConsentReason
        if case .needsConfirmation(let reason) = evaluation.status {
            resolvedReason = reason
        } else {
            resolvedReason = .initialEnable
        }
        self.reason = resolvedReason
        self.targetScope = targetScope

        let ephemeral = targetScope.isEphemeralContext

        switch (resolvedReason, targetScope) {
        case (.initialEnable, .global):
            self.title = L10n.text("全局启用扩展「%@」？", record.name)
            self.subtitle = L10n.text("开启后将对所有继承全局设置的环境生效，请确认以下权限：")
        case (.initialEnable, .profile(let profileName, let isEphemeral)):
            self.title = L10n.text("在「%@」启用扩展「%@」？", profileName, record.name)
            self.subtitle = isEphemeral
                ? L10n.text("扩展数据仅在本次临时会话内保留，关闭窗口后清除。")
                : L10n.text("扩展数据仅保存在当前环境内，不与其他环境共享。")
        case (.initialEnable, .profiles(let count, _)):
            self.title = L10n.text("在 %lld 个环境启用扩展「%@」？", count, record.name)
            self.subtitle = L10n.text("将在选中的 %lld 个环境中启用此扩展，各环境扩展数据彼此隔离。", count)
        case (.permissionsExpanded, .global):
            self.title = L10n.text("扩展「%@」权限已变更（全局）", record.name)
            self.subtitle = L10n.text("扩展升级后申请了新的权限。确认后将对所有继承全局的环境立即生效；取消则暂不加载。")
        case (.permissionsExpanded, .profile(let profileName, _)):
            self.title = L10n.text("扩展「%@」权限已变更（%@）", record.name, profileName)
            self.subtitle = L10n.text("扩展升级后申请了新的权限。确认后新权限将立即生效；取消则维持暂不加载。")
        case (.permissionsExpanded, .profiles):
            self.title = L10n.text("扩展「%@」权限已变更", record.name)
            self.subtitle = L10n.text("扩展升级后申请了新的权限。确认后新权限将立即生效；取消则维持暂不加载。")
        }

        if resolvedReason == .permissionsExpanded && !evaluation.addedSummary.isEmpty {
            self.addedPermissionLines = ExtensionConsentDialog.detailLines(
                for: evaluation.addedSummary,
                ephemeral: ephemeral
            )
        } else {
            self.addedPermissionLines = []
        }

        self.allPermissionLines = ExtensionConsentDialog.detailLines(
            for: evaluation.currentSummary,
            ephemeral: ephemeral
        )

        switch resolvedReason {
        case .initialEnable:
            self.primaryButtonTitle = L10n.text("确认启用")
        case .permissionsExpanded:
            self.primaryButtonTitle = L10n.text("确认并重新生效")
        }
        self.cancelButtonTitle = L10n.text("取消")
    }

    /// 供非阻塞 AppKit 面板与命令行终端直接复用的多行结构化说明文本。
    var formattedMessage: String {
        var blocks: [String] = [subtitle]
        if !addedPermissionLines.isEmpty {
            let addedBody = addedPermissionLines.map { "• \($0)" }.joined(separator: "\n")
            blocks.append(L10n.text("新增权限：\n%@", addedBody))
        }
        let allBody = allPermissionLines.map { "• \($0)" }.joined(separator: "\n")
        if !addedPermissionLines.isEmpty {
            blocks.append(L10n.text("当前全部权限：\n%@", allBody))
        } else {
            blocks.append(allBody)
        }
        return blocks.joined(separator: "\n\n")
    }
}

/// 2A 扩展权限确认共享辅助（不限 macOS 版本，供 ManagerGUI / Browser / CLI 共用）。
enum ExtensionConsentDialog {
    /// 将英文 WebExtension 权限名映射为易懂的中文说明（供启用前确认与动态审批复用）。
    static func localizedPermissionDescription(for rawPermission: String) -> String {
        switch rawPermission {
        case "tabs":
            return L10n.text("读取和管理打开的标签页（%@）", rawPermission)
        case "activeTab":
            return L10n.text("访问当前正在浏览的标签页（%@）", rawPermission)
        case "storage":
            return L10n.text("读写扩展本地配置与数据（%@）", rawPermission)
        case "unlimitedStorage":
            return L10n.text("使用不限容量的本地扩展存储（%@）", rawPermission)
        case "cookies":
            return L10n.text("读取和修改网站 Cookie（%@）", rawPermission)
        case "webNavigation":
            return L10n.text("监听网页跳转与导航事件（%@）", rawPermission)
        case "webRequest":
            return L10n.text("观察网页网络请求（%@）", rawPermission)
        case "scripting":
            return L10n.text("在网页中执行脚本或注入样式（%@）", rawPermission)
        case "declarativeNetRequest", "declarativeNetRequestWithHostAccess", "declarativeNetRequestFeedback":
            return L10n.text("按规则拦截或修改网页网络请求（%@）", rawPermission)
        case "alarms":
            return L10n.text("设置后台定时提醒任务（%@）", rawPermission)
        case "clipboardRead":
            return L10n.text("读取系统剪贴板内容（%@）", rawPermission)
        case "clipboardWrite":
            return L10n.text("写入内容到系统剪贴板（%@）", rawPermission)
        case "contextMenus", "menus":
            return L10n.text("向右键菜单添加扩展功能项（%@）", rawPermission)
        case "nativeMessaging":
            return L10n.text("与本机原生宿主应用通信（%@）", rawPermission)
        case "idle":
            return L10n.text("检测系统空闲状态（%@）", rawPermission)
        case "bookmarks":
            return L10n.text("读取和修改书签（%@）", rawPermission)
        case "history":
            return L10n.text("读取浏览历史记录（%@）", rawPermission)
        case "downloads":
            return L10n.text("管理浏览器下载任务（%@）", rawPermission)
        case "notifications":
            return L10n.text("发送系统通知（%@）", rawPermission)
        default:
            return rawPermission
        }
    }

    /// 生成面向用户展示的权限摘要行（基于 Core `ExtensionPermissionSummary` 并补充可读中文权限说明）。
    static func detailLines(
        for summary: ExtensionPermissionSummary,
        ephemeral: Bool = false
    ) -> [String] {
        var lines: [String] = []
        let effectivePermissions = summary.permissions.filter {
            !(ephemeral && ExtensionPermissionSummary.declarativeNetRequestPermissions.contains($0))
        }
        let skippedDNR = ephemeral && summary.permissions.contains {
            ExtensionPermissionSummary.declarativeNetRequestPermissions.contains($0)
        }

        if summary.coversAllSites {
            lines.append(L10n.text("可读取和修改所有网站的数据"))
        } else if !summary.hosts.isEmpty {
            lines.append(L10n.text("可访问以下网站：%@", summary.hosts.joined(separator: L10n.text("、"))))
        }
        for permission in effectivePermissions {
            lines.append(localizedPermissionDescription(for: permission))
        }
        if skippedDNR {
            lines.append(L10n.text("临时无痕环境不会授予网络过滤规则权限（declarativeNetRequest）"))
        }
        if lines.isEmpty {
            lines.append(L10n.text("此扩展未请求额外站点或浏览器权限"))
        }
        return lines
    }

    /// 构造非阻塞 AppKit 权限确认面板（用于浏览器窗口内确认，自动兼容 `TestWindowPresentation`）。
    @MainActor
    static func makeNonBlockingPanel(
        for content: ExtensionConsentPromptContent
    ) -> NonBlockingExtensionDialogPanel {
        NonBlockingExtensionDialogPanel(
            title: content.title,
            message: content.formattedMessage,
            inputDefault: nil,
            primaryTitle: content.primaryButtonTitle,
            secondaryTitle: nil,
            cancelTitle: content.cancelButtonTitle
        )
    }
}

/// ManagerGUI 原生 SwiftUI 权限确认弹窗（100% 消费 `ManagerAppearancePalette` 语义令牌）。
struct ExtensionConsentSheetView: View {
    let content: ExtensionConsentPromptContent
    let onConfirm: () -> Void
    let onCancel: () -> Void

    @Environment(\.managerAppearancePalette) private var palette

    private var isExpansion: Bool {
        content.reason == .permissionsExpanded
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: isExpansion ? "exclamationmark.shield.fill" : "checkmark.shield.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(isExpansion ? palette.warningBadgeText : palette.accentColor)
                    .frame(width: 34, height: 34)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(isExpansion ? palette.warningBadgeBackground : palette.accentSoftBackground)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(isExpansion ? palette.warningBadgeBorder : palette.borderColor, lineWidth: 0.75)
                    )

                VStack(alignment: .leading, spacing: 4) {
                    Text(content.title)
                        .font(.headline)
                        .foregroundStyle(palette.primaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 6) {
                        Text(content.record.name)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(palette.secondaryText)
                        Text(verbatim: ExtensionVersion.displayString(content.record.version))
                            .font(.caption)
                            .monospaced()
                            .foregroundStyle(palette.tertiaryText)
                        ManifestVersionBadge(record: content.record)
                    }
                }
            }

            Text(content.subtitle)
                .font(.callout)
                .foregroundStyle(palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if !content.addedPermissionLines.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 5) {
                                Image(systemName: "plus.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(palette.warningBadgeText)
                                Text("本次新增权限")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(palette.warningBadgeText)
                            }
                            ForEach(content.addedPermissionLines, id: \.self) { line in
                                HStack(alignment: .top, spacing: 6) {
                                    Text(verbatim: "•")
                                        .font(.caption.weight(.bold))
                                        .foregroundStyle(palette.warningBadgeText)
                                    Text(line)
                                        .font(.caption)
                                        .foregroundStyle(palette.primaryText)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 8).fill(palette.warningBadgeBackground))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.warningBadgeBorder, lineWidth: 1))
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text(isExpansion ? L10n.text("当前完整权限清单") : L10n.text("请求授予的权限"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.secondaryText)
                        ForEach(content.allPermissionLines, id: \.self) { line in
                            HStack(alignment: .top, spacing: 6) {
                                Text(verbatim: "•")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(palette.accentColor)
                                Text(line)
                                    .font(.caption)
                                    .foregroundStyle(palette.primaryText)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(palette.cardBackground))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.borderColor, lineWidth: 0.75))
                }
            }
            .frame(maxHeight: 240)

            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button(content.cancelButtonTitle, role: .cancel) {
                    onCancel()
                }
                .buttonStyle(.bordered)
                .keyboardShortcut(.cancelAction)

                Button(content.primaryButtonTitle) {
                    onConfirm()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 460)
        .background(palette.windowBackground)
    }
}

/// 挂接在 ManagerGUI 扩展视图上的响应式权限确认弹窗修饰器。
struct ExtensionConsentSheetModifier: ViewModifier {
    @ObservedObject var coordinator: ExtensionConsentCoordinator
    @AppStorage(ManagerSidebarStyle.defaultsKey) private var sidebarStyleRaw = ManagerSidebarStyle.defaultStyle.rawValue
    @AppStorage(ManagerColorTheme.defaultsKey) private var colorThemeRaw = ManagerColorTheme.defaultTheme.rawValue
    /// 跟踪已呈现的挂起请求，在用户按 Esc 或拖拽关闭 Sheet 导致绑定先被系统置空时，通过 `onDismiss` 可靠触发取消回调。
    @State private var presentedRequest: PendingExtensionConsentRequest?

    func body(content: Content) -> some View {
        content
            .onChange(of: coordinator.pendingRequest?.id) { _, _ in
                if let active = coordinator.pendingRequest {
                    presentedRequest = active
                }
            }
            .sheet(
                item: $coordinator.pendingRequest,
                onDismiss: {
                    let dismissed = presentedRequest
                    presentedRequest = nil
                    coordinator.cancelPending()
                    dismissed?.cancel()
                }
            ) { request in
                ManagerAppearanceProvider(
                    sidebarStyle: ManagerSidebarStyle.resolve(sidebarStyleRaw),
                    colorTheme: ManagerColorTheme.resolve(colorThemeRaw)
                ) {
                    ExtensionConsentSheetView(
                        content: request.content,
                        onConfirm: { coordinator.confirmPending() },
                        onCancel: { coordinator.cancelPending() }
                    )
                    .onAppear {
                        presentedRequest = request
                    }
                }
            }
    }
}

extension View {
    func extensionConsentSheet(model: ManagerModel) -> some View {
        modifier(ExtensionConsentSheetModifier(coordinator: model.extensionConsentCoordinator))
    }
}
