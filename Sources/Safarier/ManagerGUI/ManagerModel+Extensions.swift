import AppKit
import Foundation
import ObjectiveC
import SwiftUI
import SafarierCore

/// ManagerGUI 待确认的 2A 扩展权限请求封装。
@MainActor
final class PendingExtensionConsentRequest: Identifiable {
    let id: UUID
    let content: ExtensionConsentPromptContent
    private let onConfirm: @MainActor () -> Void
    private let onCancel: (@MainActor () -> Void)?
    private var resolved = false

    init(
        content: ExtensionConsentPromptContent,
        onConfirm: @escaping @MainActor () -> Void,
        onCancel: (@MainActor () -> Void)? = nil
    ) {
        self.id = content.id
        self.content = content
        self.onConfirm = onConfirm
        self.onCancel = onCancel
    }

    func confirm() {
        guard !resolved else { return }
        resolved = true
        onConfirm()
    }

    func cancel() {
        guard !resolved else { return }
        resolved = true
        onCancel?()
    }
}

/// 驱动 SwiftUI `.sheet(item:)` 的响应式权限确认协调器（挂载于 `ManagerModel` 关联对象，不改动 `ManagerModel.swift`）。
@MainActor
final class ExtensionConsentCoordinator: ObservableObject {
    @Published var pendingRequest: PendingExtensionConsentRequest?

    func present(
        _ content: ExtensionConsentPromptContent,
        onConfirm: @escaping @MainActor () -> Void,
        onCancel: (@MainActor () -> Void)? = nil
    ) {
        if let existing = pendingRequest {
            pendingRequest = nil
            existing.cancel()
        }
        pendingRequest = PendingExtensionConsentRequest(
            content: content,
            onConfirm: onConfirm,
            onCancel: onCancel
        )
    }

    func confirmPending() {
        guard let request = pendingRequest else { return }
        pendingRequest = nil
        request.confirm()
    }

    func cancelPending() {
        guard let request = pendingRequest else { return }
        pendingRequest = nil
        request.cancel()
    }
}

@MainActor
private final class ManagerExtensionConsentStorage: NSObject {
    let coordinator = ExtensionConsentCoordinator()
    var confirmer: (@MainActor (ExtensionConsentPromptContent) -> Bool)?
    var requireExplicitConsentInTests = false
}

@MainActor
private var managerExtensionConsentStorageKey: UInt8 = 0

/// 独立扩展工作台的子分页（含「已安装」「发现本机 Safari 扩展」「外接市场 · Beta」）。
enum ExtensionsWorkspaceTab: Hashable, Sendable, CaseIterable {
    case installed
    case discover
    case betaMarketplace
}

/// 发现页扩展相对当前已安装库的安装与升级状态。
enum DiscoveredExtensionInstallState: Equatable, Sendable {
    case notInstalled
    case installed(SafarierExtensionRecord)
    case upgradeAvailable(installed: SafarierExtensionRecord, newVersion: String)
    case olderThanInstalled(installed: SafarierExtensionRecord)
}

/// 扩展工作台顶部非阻塞式成功提示条数据模型。
struct ExtensionActionBanner: Equatable, Identifiable, Sendable {
    var id: UUID = UUID()
    let title: String
    var detail: String? = nil
    var quickGlobalRecordID: UUID? = nil
}

@MainActor
extension ManagerModel {
    // MARK: - 初始化辅助与工作台导航

    static func makeExtensionDiscoveryReport(
        extensionDiscovery: (@Sendable () -> [DiscoveredLocalExtension])?,
        extensionDiscoveryReport: (@Sendable () -> LocalExtensionDiscoveryReport)?
    ) -> @Sendable () -> LocalExtensionDiscoveryReport {
        if let extensionDiscoveryReport { return extensionDiscoveryReport }
        if let extensionDiscovery {
            return { LocalExtensionDiscoveryReport(extensions: extensionDiscovery()) }
        }
        return {
            LocalExtensionDiscovery.default.discoverAllWithReport()
        }
    }

    var isViewingExtensions: Bool { selection == .extensions }

    /// 打开独立「扩展工作台」并定位到指定分页（已安装 / 发现本机扩展 / 测试版外接市场）及可选目标扩展。
    func openExtensionsWorkspace(tab: ExtensionsWorkspaceTab = .installed, selecting extensionID: UUID? = nil) {
        let effectiveTab: ExtensionsWorkspaceTab = (tab == .betaMarketplace && !AboutAndUpdateController.isPrereleaseBuild)
            ? .installed
            : tab
        extensionsWorkspaceTab = effectiveTab
        if let extensionID, extensions.contains(where: { $0.id == extensionID }) {
            selectedExtensionID = extensionID
        } else if selectedExtensionID == nil || !extensions.contains(where: { $0.id == selectedExtensionID }) {
            selectedExtensionID = extensions.first?.id
        }
        selection = .extensions
    }

    /// 在环境详情与独立「扩展工作台」之间切换，返回时尽量恢复上次选中的环境。
    func toggleExtensionsWorkspace() {
        if isViewingExtensions { restoreLastSelectedProfile() } else { selection = .extensions }
    }

    // MARK: - 跨进程同步监听

    /// 监听同工作目录的扩展库与 Userscripts 跨进程变更通知，确保浏览器或 CLI 修改后管理器即时刷新。
    func startObservingExtensionsSync() {
        stopObservingExtensionsSync()
        extensionsSyncObserver = DistributedNotificationCenter.default().addObserver(
            forName: ExtensionsSyncNotification.notificationName,
            object: ExtensionsSyncNotification.workspaceScope(for: workspace.root),
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reloadExtensions() }
        }
        startObservingUserscriptsSync()
    }

    func stopObservingExtensionsSync() {
        if let extensionsSyncObserver {
            DistributedNotificationCenter.default().removeObserver(extensionsSyncObserver)
            self.extensionsSyncObserver = nil
        }
        stopObservingUserscriptsSync()
    }

    // MARK: - 2A 扩展权限确认协调器与评估查询

    private var consentStorage: ManagerExtensionConsentStorage {
        if let existing = objc_getAssociatedObject(self, &managerExtensionConsentStorageKey) as? ManagerExtensionConsentStorage {
            return existing
        }
        let created = ManagerExtensionConsentStorage()
        objc_setAssociatedObject(self, &managerExtensionConsentStorageKey, created, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return created
    }

    /// 供 SwiftUI 视图绑定 `.sheet` 的 2A 权限确认协调器。
    var extensionConsentCoordinator: ExtensionConsentCoordinator {
        consentStorage.coordinator
    }

    /// 可注入的同步权限确认器（单测使用，避免卡在交互弹窗上）。
    var extensionConsentConfirmer: (@MainActor (ExtensionConsentPromptContent) -> Bool)? {
        get { consentStorage.confirmer }
        set { consentStorage.confirmer = newValue }
    }

    /// 单测模式下是否强制走 SwiftUI `extensionConsentCoordinator.pendingRequest` 弹窗（默认 `false`，兼容既有同步单测）。
    var requireExplicitExtensionConsentInTests: Bool {
        get { consentStorage.requireExplicitConsentInTests }
        set { consentStorage.requireExplicitConsentInTests = newValue }
    }

    /// 统一 2A 确认分发：
    /// - 若注入了 `extensionConsentConfirmer`，同步走回调；
    /// - 正式运行态或 `requireExplicitExtensionConsentInTests == true` 时挂入 `extensionConsentCoordinator` 弹出 SwiftUI Sheet；
    /// - 单测未注入回调时：仅对 `.initialEnable` 自动放行兼容既有单测，对 `.permissionsExpanded` 严守不静默放行。
    private func requestConsentOrApply(
        content: ExtensionConsentPromptContent,
        onApprove: @escaping @MainActor () -> Void,
        onReject: (@MainActor () -> Void)? = nil
    ) {
        if let confirmer = extensionConsentConfirmer {
            if confirmer(content) {
                onApprove()
            } else {
                onReject?()
            }
            return
        }
        let isXCTest = NSClassFromString("XCTestCase") != nil
        if isXCTest && !requireExplicitExtensionConsentInTests && content.reason == .initialEnable {
            onApprove()
            return
        }
        extensionConsentCoordinator.present(content, onConfirm: onApprove, onCancel: onReject)
    }

    /// 评估指定扩展在目标作用域下的 2A 权限确认状态。
    func extensionConsentEvaluation(
        for record: SafarierExtensionRecord,
        scope: ExtensionConsentScope
    ) -> ExtensionConsentEvaluation? {
        let latest = extensions.first(where: { $0.id == record.id }) ?? record
        return try? workspace.evaluateExtensionConsent(for: latest, scope: scope)
    }

    /// 评估指定扩展在目标环境下的 2A 权限确认状态。
    func extensionConsentEvaluation(
        for record: SafarierExtensionRecord,
        profile: Profile
    ) -> ExtensionConsentEvaluation? {
        let latest = extensions.first(where: { $0.id == record.id }) ?? record
        return try? workspace.evaluateExtensionConsent(for: latest, profile: profile)
    }

    /// 检查指定扩展当前是否存在「升级后权限扩张待重新确认」状态，并返回建议重新确认的作用域。
    func pendingPermissionExpansion(
        for record: SafarierExtensionRecord
    ) -> (scope: ExtensionConsentScope, profile: Profile?, evaluation: ExtensionConsentEvaluation)? {
        let latest = extensions.first(where: { $0.id == record.id }) ?? record
        if latest.isEnabledGlobally,
           let globalEval = try? workspace.evaluateExtensionConsent(for: latest, scope: .global),
           globalEval.status == .needsConfirmation(reason: .permissionsExpanded) {
            return (.global, nil, globalEval)
        }
        for profile in profiles where latest.isEnabled(for: profile.id, ignoreGlobal: profile.ignoreGlobalExtensions) {
            if let eval = try? workspace.evaluateExtensionConsent(for: latest, profile: profile),
               eval.status == .needsConfirmation(reason: .permissionsExpanded) {
                return (.profile(profile.id, ignoreGlobal: profile.ignoreGlobalExtensions), profile, eval)
            }
        }
        return nil
    }

    /// 为升级后权限扩张的扩展发起重新确认（确认后写入全局或单环境 consent 并即时通知运行中窗口热重载）。
    func reconfirmExtensionPermissions(
        for record: SafarierExtensionRecord,
        scope: ExtensionConsentScope,
        targetProfile: Profile? = nil
    ) {
        let latest = extensions.first(where: { $0.id == record.id }) ?? record
        let evaluation: ExtensionConsentEvaluation
        do {
            evaluation = try workspace.evaluateExtensionConsent(for: latest, scope: scope)
        } catch {
            report(L10n.text("读取扩展「%@」权限失败", latest.name), error)
            return
        }
        guard evaluation.requiresConfirmation else {
            reloadExtensions()
            return
        }
        let targetScope: ExtensionConsentTargetScope
        switch scope {
        case .global:
            targetScope = .global
        case .profile(let profileID, _):
            let resolved = targetProfile ?? profile(profileID)
            targetScope = .profile(
                name: resolved?.name ?? profileID.uuidString,
                isEphemeral: resolved?.mode == .ephemeral
            )
        }
        let content = ExtensionConsentPromptContent(
            record: latest,
            evaluation: evaluation,
            targetScope: targetScope
        )
        requestConsentOrApply(content: content) { [weak self] in
            guard let self else { return }
            do {
                switch scope {
                case .global:
                    try self.workspace.recordGlobalExtensionConsent(latest.id, summary: evaluation.currentSummary)
                case .profile(let profileID, _):
                    try self.workspace.recordProfileExtensionConsent(latest.id, for: profileID, summary: evaluation.currentSummary)
                }
                self.reloadExtensions()
                self.showExtensionBanner(
                    ExtensionActionBanner(
                        title: L10n.text("已重新确认扩展「%@」的新权限", latest.name),
                        detail: L10n.text("权限变更已生效，运行中窗口将自动重新加载。")
                    )
                )
            } catch {
                self.reloadExtensions()
                self.report(L10n.text("重新确认扩展「%@」权限失败", latest.name), error)
            }
        }
    }

    // MARK: - 扩展库读写与作用域管理

    func reloadExtensions() {
        let previousSelectedIndex = selectedExtensionID.flatMap { currentID in
            extensions.firstIndex(where: { $0.id == currentID })
        }
        do {
            let loaded = try workspace.extensionRecords()
            if loaded != extensions { extensions = loaded }
        } catch {
            if !extensions.isEmpty { extensions = [] }
            if message == nil { report(L10n.text("读取扩展列表失败"), error) }
        }
        if let currentID = selectedExtensionID, !extensions.contains(where: { $0.id == currentID }) {
            if !extensions.isEmpty {
                let targetIndex = min(previousSelectedIndex ?? 0, extensions.count - 1)
                selectedExtensionID = extensions[targetIndex].id
            } else {
                selectedExtensionID = nil
            }
        } else if selectedExtensionID == nil {
            selectedExtensionID = extensions.first?.id
        }
        let allowWithoutExtension = AboutAndUpdateController.isPrereleaseBuild
            && betaMarketplaceSettings.isEnabled
            && extensionsWorkspaceTab == .betaMarketplace
        refreshUserscriptsDirectoryStatus(allowWithoutExtension: allowWithoutExtension)
        if !hasInstalledUserscriptsExtension && !allowWithoutExtension {
            clearUserscriptsState()
        } else if hasLoadedUserscriptsState || allowWithoutExtension {
            refreshUserscriptsState(allowWithoutExtension: allowWithoutExtension)
        }
    }

    /// 异步导入或原地升级 Safari 扩展（支持解包目录、`.app`、`.appex`、`.zip`）。
    /// 解压、校验与文件拷贝全部在后台 `Task.detached` 执行，彻底消除 `@MainActor` 主线程冻结，并带防重入保护。
    @discardableResult
    func importExtension(
        from url: URL, logicalID: String? = nil, enableFor profileID: UUID? = nil,
        allowSameVersionReinstall: Bool = false, trackingKey: String? = nil,
        expectedManifestName: String? = nil, failureTitle: String? = nil
    ) async -> ExtensionImportResult? {
        let key = trackingKey ?? url.standardizedFileURL.path
        guard !importingExtensionIDs.contains(key) else { return nil }
        importingExtensionIDs.insert(key)
        isImportingExtension = !importingExtensionIDs.isEmpty
        defer {
            importingExtensionIDs.remove(key)
            isImportingExtension = !importingExtensionIDs.isEmpty
        }

        let effectiveFailureTitle = failureTitle ?? L10n.text("导入扩展失败")
        if let expectedManifestName {
            let expectedNormalized = expectedManifestName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let validatedName: String
            do {
                validatedName = try await Task.detached(priority: .userInitiated) {
                    try SafarierWorkspace.inspectExtensionManifest(at: url).name
                }.value
            } catch {
                report(effectiveFailureTitle, error)
                return nil
            }
            guard validatedName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == expectedNormalized else {
                message = Message(
                    title: effectiveFailureTitle,
                    detail: L10n.text("所选扩展包「%@」与待修复扩展「%@」名称不一致，已拒绝覆盖。", validatedName, expectedManifestName)
                )
                return nil
            }
        }

        let targetWorkspace = workspace
        let importResult: ExtensionImportResult
        do {
            importResult = try await Task.detached(priority: .userInitiated) {
                try targetWorkspace.importOrUpgradeExtension(from: url, logicalID: logicalID, allowSameVersionReinstall: allowSameVersionReinstall)
            }.value
        } catch {
            report(effectiveFailureTitle, error)
            return nil
        }

        if case .upgraded = importResult.action {
            ExtensionIconCache.shared.invalidateInstalledIcon(for: importResult.record.id)
        } else if allowSameVersionReinstall {
            ExtensionIconCache.shared.invalidateInstalledIcon(for: importResult.record.id)
        }

        let ignoredGloballyForTargetProfile = profileID.flatMap { profile($0)?.ignoreGlobalExtensions } == true
            && importResult.record.isEnabledGlobally

        if let profileID, !ignoredGloballyForTargetProfile {
            let resolvedProfile = profile(profileID)
            let ignoreGlobal = resolvedProfile?.ignoreGlobalExtensions ?? false
            let scope: ExtensionConsentScope = .profile(profileID, ignoreGlobal: ignoreGlobal)
            let evaluation: ExtensionConsentEvaluation
            do {
                evaluation = try workspace.evaluateExtensionConsent(for: importResult.record, scope: scope)
            } catch {
                reloadExtensions()
                report(L10n.text("启用扩展「%@」失败", importResult.record.name), error)
                return importResult
            }

            if evaluation.requiresConfirmation {
                let targetScope = ExtensionConsentTargetScope.profile(
                    name: resolvedProfile?.name ?? profileID.uuidString,
                    isEphemeral: resolvedProfile?.mode == .ephemeral
                )
                let content = ExtensionConsentPromptContent(
                    record: importResult.record,
                    evaluation: evaluation,
                    targetScope: targetScope
                )
                let isAlreadyEnabled = importResult.record.isEnabled(for: profileID, ignoreGlobal: ignoreGlobal)
                requestConsentOrApply(
                    content: content,
                    onApprove: { [weak self] in
                        guard let self else { return }
                        do {
                            if isAlreadyEnabled {
                                try self.workspace.recordProfileExtensionConsent(
                                    importResult.record.id,
                                    for: profileID,
                                    summary: evaluation.currentSummary
                                )
                            } else {
                                try self.workspace.enableExtension(
                                    importResult.record.id,
                                    for: profileID,
                                    consentedTo: evaluation.currentSummary
                                )
                            }
                            self.reloadExtensions()
                            self.presentImportBanner(
                                for: importResult,
                                enabledForProfileID: profileID,
                                ignoredGloballyForProfileID: nil
                            )
                        } catch {
                            self.reloadExtensions()
                            self.report(L10n.text("启用扩展「%@」失败", importResult.record.name), error)
                        }
                    },
                    onReject: { [weak self] in
                        guard let self else { return }
                        self.reloadExtensions()
                        self.presentImportBanner(
                            for: importResult,
                            enabledForProfileID: nil,
                            ignoredGloballyForProfileID: nil,
                            consentCancelled: true
                        )
                    }
                )
                reloadExtensions()
                return importResult
            } else {
                do {
                    try await Task.detached(priority: .userInitiated) {
                        try targetWorkspace.enableExtension(importResult.record.id, for: profileID)
                    }.value
                } catch {
                    reloadExtensions()
                    report(L10n.text("启用扩展「%@」失败", importResult.record.name), error)
                    return importResult
                }
            }
        }

        reloadExtensions()
        presentImportBanner(
            for: importResult,
            enabledForProfileID: ignoredGloballyForTargetProfile ? nil : profileID,
            ignoredGloballyForProfileID: ignoredGloballyForTargetProfile ? profileID : nil
        )
        return importResult
    }

    /// 使用同版本覆写模式重新安装指定扩展（用于修复损坏或手动覆盖同版本扩展包）。
    /// 覆写前在同一个防重入锁内校验所选扩展包名称与目标扩展一致，防止误选覆盖或连点竞态。
    @discardableResult
    func reinstallExtension(_ record: SafarierExtensionRecord, from url: URL) async -> ExtensionImportResult? {
        await importExtension(
            from: url,
            logicalID: record.logicalID,
            allowSameVersionReinstall: true,
            trackingKey: "reinstall:\(record.id.uuidString)",
            expectedManifestName: record.name,
            failureTitle: L10n.text("重新安装扩展失败")
        )
    }

    func dismissExtensionBanner() {
        extensionBannerDismissTask?.cancel()
        extensionBannerDismissTask = nil
        extensionBanner = nil
    }

    func showExtensionBanner(_ banner: ExtensionActionBanner) {
        extensionBannerDismissTask?.cancel()
        extensionBanner = banner
        let bannerID = banner.id
        extensionBannerDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                if self?.extensionBanner?.id == bannerID {
                    self?.extensionBanner = nil
                    self?.extensionBannerDismissTask = nil
                }
            }
        }
    }

    private func presentImportBanner(
        for result: ExtensionImportResult,
        enabledForProfileID: UUID?,
        ignoredGloballyForProfileID: UUID? = nil,
        consentCancelled: Bool = false
    ) {
        let record = result.record
        let versionText = ExtensionVersion.displayString(record.version)
        let hasPermissionExpansion = pendingPermissionExpansion(for: record) != nil
        let title: String
        let detail: String?
        switch result.action {
        case .installed:
            title = L10n.text("已导入扩展「%@」%@", record.name, versionText)
            if consentCancelled {
                detail = L10n.text("已取消权限确认，扩展暂未启用。")
            } else if let enabledForProfileID, let profileName = profile(enabledForProfileID)?.name {
                detail = L10n.text("已自动在环境「%@」中启用。", profileName)
            } else {
                detail = L10n.text("可设为全局启用，或在扩展详情中按环境分组勾选生效范围。")
            }
        case .upgraded(let previousVersion):
            if previousVersion == record.version {
                title = L10n.text("已重新安装扩展「%@」%@", record.name, versionText)
                if hasPermissionExpansion {
                    detail = L10n.text("扩展权限已变更，重新确认后生效。")
                } else {
                    detail = ignoredGloballyForProfileID != nil
                        ? L10n.text("当前环境已开启「忽略全局启用的扩展」，全局扩展不生效。")
                        : L10n.text("已写入新版本资源目录，现有启用环境设置保持不变。")
                }
            } else {
                title = L10n.text("已将扩展「%@」从 %@ 升级到 %@", record.name, ExtensionVersion.displayString(previousVersion), versionText)
                if hasPermissionExpansion {
                    detail = L10n.text("扩展权限已变更，重新确认后生效。")
                } else {
                    detail = ignoredGloballyForProfileID != nil
                        ? L10n.text("当前环境已开启「忽略全局启用的扩展」，全局扩展不生效。")
                        : L10n.text("已保留现有启用环境设置，运行中窗口将自动热同步。")
                }
            }
        }
        showExtensionBanner(ExtensionActionBanner(title: title, detail: detail, quickGlobalRecordID: record.isEnabledGlobally ? nil : record.id))
    }

    func setExtension(_ record: SafarierExtensionRecord, enabled: Bool, for profileID: UUID) {
        let latest = extensions.first(where: { $0.id == record.id }) ?? record
        if !enabled {
            do {
                try workspace.disableExtension(latest.id, for: profileID)
                reloadExtensions()
            } catch {
                reloadExtensions()
                report(L10n.text("停用扩展「%@」失败", latest.name), error)
            }
            return
        }

        let resolvedProfile = profile(profileID)
        let ignoreGlobal = resolvedProfile?.ignoreGlobalExtensions ?? false
        let scope: ExtensionConsentScope = .profile(profileID, ignoreGlobal: ignoreGlobal)
        let evaluation: ExtensionConsentEvaluation
        do {
            evaluation = try workspace.evaluateExtensionConsent(for: latest, scope: scope)
        } catch WorkspaceError.invalidExtensionManifest, WorkspaceError.extensionSourceNotFound {
            // 存量或损坏扩展缺少 manifest.json 时写入显式零权限指纹启用，避免阻断既有记录操作；
            // 运行时将直接进入 .failed 且不会退化为 .legacyInherited，日后修复带权限的 manifest 仍强制走 2A 确认。
            do {
                try workspace.enableExtension(latest.id, for: profileID, consentedTo: ExtensionPermissionSummary())
                reloadExtensions()
            } catch {
                reloadExtensions()
                report(L10n.text("启用扩展「%@」失败", latest.name), error)
            }
            return
        } catch {
            reloadExtensions()
            report(L10n.text("启用扩展「%@」失败", latest.name), error)
            return
        }

        guard evaluation.requiresConfirmation else {
            do {
                try workspace.enableExtension(latest.id, for: profileID)
                reloadExtensions()
            } catch {
                reloadExtensions()
                report(L10n.text("启用扩展「%@」失败", latest.name), error)
            }
            return
        }

        let content = ExtensionConsentPromptContent(
            record: latest,
            evaluation: evaluation,
            targetScope: .profile(
                name: resolvedProfile?.name ?? profileID.uuidString,
                isEphemeral: resolvedProfile?.mode == .ephemeral
            )
        )
        requestConsentOrApply(content: content) { [weak self] in
            guard let self else { return }
            do {
                if latest.isEnabled(for: profileID, ignoreGlobal: ignoreGlobal) {
                    try self.workspace.recordProfileExtensionConsent(latest.id, for: profileID, summary: evaluation.currentSummary)
                } else {
                    try self.workspace.enableExtension(latest.id, for: profileID, consentedTo: evaluation.currentSummary)
                }
                self.reloadExtensions()
            } catch {
                self.reloadExtensions()
                self.report(L10n.text("启用扩展「%@」失败", latest.name), error)
            }
        }
    }

    /// 原子批量在多个环境中启用或停用同一扩展（单次加锁写盘，启用时接入 2A 权限确认，失败时同步回读磁盘保持 UI 一致）。
    func setExtension(_ record: SafarierExtensionRecord, enabled: Bool, for profileIDs: [UUID]) {
        guard !profileIDs.isEmpty else { return }
        let latest = extensions.first(where: { $0.id == record.id }) ?? record
        if !enabled {
            do {
                try workspace.setExtension(latest.id, enabled: false, for: profileIDs)
                reloadExtensions()
            } catch {
                reloadExtensions()
                report(L10n.text("停用扩展「%@」失败", latest.name), error)
            }
            return
        }

        var firstPendingEvaluation: ExtensionConsentEvaluation?
        for profileID in profileIDs {
            let ignoreGlobal = profile(profileID)?.ignoreGlobalExtensions ?? false
            do {
                let eval = try workspace.evaluateExtensionConsent(
                    for: latest,
                    scope: .profile(profileID, ignoreGlobal: ignoreGlobal)
                )
                if eval.requiresConfirmation {
                    if firstPendingEvaluation == nil || eval.status == .needsConfirmation(reason: .permissionsExpanded) {
                        firstPendingEvaluation = eval
                    }
                }
            } catch {
                reloadExtensions()
                report(L10n.text("启用扩展「%@」失败", latest.name), error)
                return
            }
        }

        guard let pendingEvaluation = firstPendingEvaluation else {
            do {
                try workspace.setExtension(latest.id, enabled: true, for: profileIDs)
                reloadExtensions()
            } catch {
                reloadExtensions()
                report(L10n.text("启用扩展「%@」失败", latest.name), error)
            }
            return
        }

        let includesEphemeral = profileIDs.contains { profile($0)?.mode == .ephemeral }
        let targetScope: ExtensionConsentTargetScope
        if profileIDs.count == 1, let singleID = profileIDs.first {
            let resolved = profile(singleID)
            targetScope = .profile(
                name: resolved?.name ?? singleID.uuidString,
                isEphemeral: resolved?.mode == .ephemeral
            )
        } else {
            targetScope = .profiles(count: profileIDs.count, includesEphemeral: includesEphemeral)
        }
        let content = ExtensionConsentPromptContent(
            record: latest,
            evaluation: pendingEvaluation,
            targetScope: targetScope
        )
        requestConsentOrApply(content: content) { [weak self] in
            guard let self else { return }
            do {
                try self.workspace.setExtension(
                    latest.id,
                    enabled: true,
                    for: profileIDs,
                    consentedTo: pendingEvaluation.currentSummary
                )
                self.reloadExtensions()
            } catch {
                self.reloadExtensions()
                self.report(L10n.text("启用扩展「%@」失败", latest.name), error)
            }
        }
    }

    /// 原子清除某个全局扩展在各环境下的全部单独禁用覆盖，使所有环境恢复继承全局启用。
    func clearDisabledProfileOverrides(for record: SafarierExtensionRecord) {
        let latest = extensions.first(where: { $0.id == record.id }) ?? record
        guard latest.isEnabledGlobally, !latest.disabledProfileIDs.isEmpty else { return }
        if let globalEval = try? workspace.evaluateExtensionConsent(for: latest, scope: .global),
           globalEval.requiresConfirmation {
            let content = ExtensionConsentPromptContent(
                record: latest,
                evaluation: globalEval,
                targetScope: .global
            )
            requestConsentOrApply(content: content) { [weak self] in
                guard let self else { return }
                do {
                    try self.workspace.recordGlobalExtensionConsent(latest.id, summary: globalEval.currentSummary)
                    try self.workspace.clearDisabledProfileOverrides(for: latest.id)
                    self.reloadExtensions()
                } catch {
                    self.reloadExtensions()
                    self.report(L10n.text("启用扩展「%@」失败", latest.name), error)
                }
            }
            return
        }
        do {
            try workspace.clearDisabledProfileOverrides(for: latest.id)
            reloadExtensions()
        } catch {
            reloadExtensions()
            report(L10n.text("启用扩展「%@」失败", latest.name), error)
        }
    }

    func setExtensionGlobal(_ record: SafarierExtensionRecord, enabled: Bool) {
        let latest = extensions.first(where: { $0.id == record.id }) ?? record
        if !enabled {
            do {
                try workspace.setGlobalExtension(latest.id, enabled: false)
                reloadExtensions()
            } catch {
                reloadExtensions()
                report(L10n.text("取消全局扩展「%@」失败", latest.name), error)
            }
            return
        }

        let evaluation: ExtensionConsentEvaluation
        do {
            evaluation = try workspace.evaluateExtensionConsent(for: latest, scope: .global)
        } catch {
            reloadExtensions()
            report(L10n.text("全局启用扩展「%@」失败", latest.name), error)
            return
        }

        guard evaluation.requiresConfirmation else {
            do {
                try workspace.setGlobalExtension(latest.id, enabled: true)
                reloadExtensions()
                if extensionBanner?.quickGlobalRecordID == latest.id { dismissExtensionBanner() }
            } catch {
                reloadExtensions()
                report(L10n.text("全局启用扩展「%@」失败", latest.name), error)
            }
            return
        }

        let content = ExtensionConsentPromptContent(
            record: latest,
            evaluation: evaluation,
            targetScope: .global
        )
        requestConsentOrApply(content: content) { [weak self] in
            guard let self else { return }
            do {
                try self.workspace.setGlobalExtension(
                    latest.id,
                    enabled: true,
                    consentedTo: evaluation.currentSummary
                )
                self.reloadExtensions()
                if self.extensionBanner?.quickGlobalRecordID == latest.id {
                    self.dismissExtensionBanner()
                }
            } catch {
                self.reloadExtensions()
                self.report(L10n.text("全局启用扩展「%@」失败", latest.name), error)
            }
        }
    }

    func removeExtension(_ record: SafarierExtensionRecord) {
        do {
            _ = try workspace.removeExtension(id: record.id)
            ExtensionIconCache.shared.invalidateInstalledIcon(for: record.id)
            if extensionBanner?.quickGlobalRecordID == record.id { dismissExtensionBanner() }
            reloadExtensions()
        } catch {
            reloadExtensions()
            report(L10n.text("卸载扩展「%@」失败", record.name), error)
        }
    }

    func revealExtensionInFinder(_ record: SafarierExtensionRecord) {
        let targetDir = workspace.extensionResourceDirectory(for: record)
        let fallbackDir = workspace.extensionResourceURL(for: record.id)
        let url = FileManager.default.fileExists(atPath: targetDir.path) ? targetDir : fallbackDir
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func isExtensionEnabled(_ record: SafarierExtensionRecord, for profileID: UUID) -> Bool {
        let ignoreGlobal = profile(profileID)?.ignoreGlobalExtensions ?? false
        return (extensions.first(where: { $0.id == record.id }) ?? record)
            .isEnabled(for: profileID, ignoreGlobal: ignoreGlobal)
    }

    func extensionScopeState(_ record: SafarierExtensionRecord, for profileID: UUID) -> ExtensionProfileScopeState {
        let ignoreGlobal = profile(profileID)?.ignoreGlobalExtensions ?? false
        return (extensions.first(where: { $0.id == record.id }) ?? record)
            .scopeState(for: profileID, ignoreGlobal: ignoreGlobal)
    }

    func effectiveExtensionCount(for profileID: UUID) -> Int {
        let ignoreGlobal = profile(profileID)?.ignoreGlobalExtensions ?? false
        return extensions.filter { $0.isEnabled(for: profileID, ignoreGlobal: ignoreGlobal) }.count
    }

    // MARK: - 本机发现匹配与一键导入 / 原地升级

    /// 按 Core 权威逻辑（`logicalID` 精确优先，否则至少一方无 `logicalID` 时忽略大小写名称匹配）返回四态结果。
    func installState(for item: DiscoveredLocalExtension) -> DiscoveredExtensionInstallState {
        guard let installed = SafarierWorkspace.matchingInstalledExtension(
            forLogicalID: item.logicalID,
            name: item.name,
            in: extensions
        ) else {
            return .notInstalled
        }
        switch ExtensionVersion.compare(item.version, installed.version) {
        case .orderedSame: return .installed(installed)
        case .orderedDescending: return .upgradeAvailable(installed: installed, newVersion: item.version)
        case .orderedAscending: return .olderThanInstalled(installed: installed)
        }
    }

    /// 单次 O(E + D) 派生构建「已安装扩展 ID → 可升级本机发现项」查找表，避免视图渲染期重复扫描。
    func upgradableDiscoveredExtensionsByRecordID() -> [UUID: DiscoveredLocalExtension] {
        guard hasCompletedExtensionDiscovery, !extensions.isEmpty, !discoveredExtensions.isEmpty else { return [:] }
        var byLogicalID: [String: SafarierExtensionRecord] = [:]
        var firstByLowerName: [String: SafarierExtensionRecord] = [:]
        var firstWithoutIDByLowerName: [String: SafarierExtensionRecord] = [:]
        for record in extensions {
            let trimmedID = record.logicalID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let validID = (trimmedID?.isEmpty == false) ? trimmedID : nil
            if let validID, byLogicalID[validID] == nil { byLogicalID[validID] = record }
            let lowerName = record.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !lowerName.isEmpty else { continue }
            if firstByLowerName[lowerName] == nil { firstByLowerName[lowerName] = record }
            if validID == nil, firstWithoutIDByLowerName[lowerName] == nil { firstWithoutIDByLowerName[lowerName] = record }
        }
        var lookup: [UUID: DiscoveredLocalExtension] = [:]
        for item in discoveredExtensions {
            let trimmedID = item.logicalID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let candidateID = (trimmedID?.isEmpty == false) ? trimmedID : nil
            let lowerName = item.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let matched: SafarierExtensionRecord? = candidateID.flatMap { byLogicalID[$0] }
                ?? (lowerName.isEmpty ? nil : (candidateID != nil ? firstWithoutIDByLowerName[lowerName] : firstByLowerName[lowerName]))
            if let installed = matched,
               ExtensionVersion.compare(item.version, installed.version) == .orderedDescending {
                if let existing = lookup[installed.id] {
                    if ExtensionVersion.compare(item.version, existing.version) == .orderedDescending {
                        lookup[installed.id] = item
                    }
                } else {
                    lookup[installed.id] = item
                }
            }
        }
        return lookup
    }

    /// 当本机发现已完成时，按目标已安装扩展去重并返回各扩展对应的最高可升级版本，保证计数、详情与一键批量升级完全一致。
    var upgradableDiscoveredExtensions: [DiscoveredLocalExtension] {
        guard hasCompletedExtensionDiscovery else { return [] }
        let winningIDs = Set(upgradableDiscoveredExtensionsByRecordID().values.map(\.id))
        guard !winningIDs.isEmpty else { return [] }
        var seen = Set<String>()
        return discoveredExtensions.filter { item in
            winningIDs.contains(item.id) && seen.insert(item.id).inserted
        }
    }

    /// 查询指定已安装扩展在本机发现结果中是否存在可升级版本。
    func upgradableDiscoveredExtension(for record: SafarierExtensionRecord) -> DiscoveredLocalExtension? {
        upgradableDiscoveredExtensionsByRecordID()[record.id]
    }

    func importedExtensionRecord(matching item: DiscoveredLocalExtension) -> SafarierExtensionRecord? {
        switch installState(for: item) {
        case .installed(let record), .olderThanInstalled(let record): return record
        case .notInstalled, .upgradeAvailable: return nil
        }
    }

    func isDiscoveredExtensionImported(_ item: DiscoveredLocalExtension) -> Bool {
        importedExtensionRecord(matching: item) != nil
    }

    @discardableResult
    func importDiscoveredExtension(_ item: DiscoveredLocalExtension, enableFor profileID: UUID? = nil) async -> ExtensionImportResult? {
        await importExtension(from: item.resourceURL, logicalID: item.logicalID, enableFor: profileID, trackingKey: item.id)
    }

    /// 一键批量升级当前已发现的全部可升级扩展，全部 I/O 在后台线程执行。
    @discardableResult
    func upgradeAllDiscoveredExtensions() async -> Int {
        let candidates = upgradableDiscoveredExtensions.filter { !importingExtensionIDs.contains($0.id) }
        guard !candidates.isEmpty, !isBatchUpgradingExtensions else { return 0 }
        isBatchUpgradingExtensions = true
        for item in candidates { importingExtensionIDs.insert(item.id) }
        isImportingExtension = true
        defer {
            isBatchUpgradingExtensions = false
            for item in candidates { importingExtensionIDs.remove(item.id) }
            isImportingExtension = !importingExtensionIDs.isEmpty
        }

        let targetWorkspace = workspace
        let outcomes = await Task.detached(priority: .userInitiated) { () -> (upgraded: [SafarierExtensionRecord], failedNames: [String]) in
            var upgraded: [SafarierExtensionRecord] = []
            var failed: [String] = []
            for item in candidates {
                do { upgraded.append(try targetWorkspace.importOrUpgradeExtension(from: item.resourceURL, logicalID: item.logicalID).record) }
                catch { failed.append(item.name) }
            }
            return (upgraded, failed)
        }.value

        for record in outcomes.upgraded { ExtensionIconCache.shared.invalidateInstalledIcon(for: record.id) }
        reloadExtensions()

        if !outcomes.upgraded.isEmpty {
            let detail: String? = outcomes.failedNames.isEmpty
                ? L10n.text("所有现有启用环境设置均已保留。")
                : L10n.text("以下扩展未能升级：%@", outcomes.failedNames.joined(separator: L10n.text("、")))
            showExtensionBanner(ExtensionActionBanner(title: L10n.text("已批量升级 %lld 个扩展", outcomes.upgraded.count), detail: detail))
        } else if !outcomes.failedNames.isEmpty {
            message = Message(
                title: L10n.text("批量升级扩展失败"),
                detail: L10n.text("以下扩展未能升级：%@", outcomes.failedNames.joined(separator: L10n.text("、")))
            )
        }
        return outcomes.upgraded.count
    }

    // MARK: - 按需后台发现本机 Safari 扩展

    /// 按需触发一次本机 Safari 扩展后台浅层扫描；已缓存或正在扫描时不重复执行。
    func discoverLocalExtensionsIfNeeded() {
        guard !hasCompletedExtensionDiscovery && !isDiscoveringExtensions else { return }
        discoverLocalExtensions(force: false)
    }

    /// 在后台线程执行本机 Safari 扩展发现并测量耗时；连续触发时取消旧任务并以代数校验防止旧结果覆盖新结果。
    func discoverLocalExtensions(force: Bool = false) {
        if !force, hasCompletedExtensionDiscovery || isDiscoveringExtensions { return }
        discoveryTask?.cancel()
        discoveryGeneration &+= 1
        let generation = discoveryGeneration
        let discover = extensionDiscoveryReport
        isDiscoveringExtensions = true

        discoveryTask = Task.detached(priority: .userInitiated) { [weak self] in
            let startedAt = ContinuousClock.now
            let report = discover()
            let elapsed = startedAt.duration(to: .now)
            let durationMs = max(0, Int((Double(elapsed.components.seconds) * 1000.0) + (Double(elapsed.components.attoseconds) / 1_000_000_000_000_000.0)))
            guard !Task.isCancelled else { return }
            await self?.finishExtensionDiscovery(report: report, durationMs: durationMs, generation: generation)
        }
    }

    private func finishExtensionDiscovery(report: LocalExtensionDiscoveryReport, durationMs: Int, generation: UInt64) {
        guard generation == discoveryGeneration else { return }
        discoveredExtensions = report.extensions
        lastExtensionDiscoveryDurationMs = durationMs
        hasCompletedExtensionDiscovery = true
        isDiscoveringExtensions = false
        discoveryTask = nil
    }
}
