import AppKit
import Foundation
import SafarierCore

/// 统一的更新提示文案模型：以 `UpdateChecker.requiresPreBetaConfigBackup` 为唯一判定真源，
/// 供横幅、更新说明弹窗与手动检查弹窗共用，彻底消除多处重复文案分支及 Beta→Beta 失实备份提示。
struct UpdateNoticeCopy: Equatable {
    struct BannerContent: Equatable {
        let title: String
        let subtitle: String?
        let showsPreviewBadge: Bool
    }

    struct AlertContent: Equatable {
        let title: String
        let detail: String?
    }

    static func banner(currentVersion: String, release: ReleaseInfo) -> BannerContent {
        guard release.isPreviewRelease else {
            return BannerContent(
                title: L10n.text("发现新版本 %@（当前 v%@）", release.tagName, currentVersion),
                subtitle: nil,
                showsPreviewBadge: false
            )
        }
        let subtitle = UpdateChecker.requiresPreBetaConfigBackup(currentVersion: currentVersion, targetRelease: release)
            ? L10n.text("更新前会自动备份配置文件；稳定后将随正式版发布自动升级转正。")
            : L10n.text("这是预发布测试版；稳定后将随正式版发布自动升级转正。")
        return BannerContent(
            title: L10n.text("发现测试版 %@（当前 v%@）", release.tagName, currentVersion),
            subtitle: subtitle,
            showsPreviewBadge: true
        )
    }

    static func notesCaption(currentVersion: String, release: ReleaseInfo) -> String? {
        guard release.isPreviewRelease else { return nil }
        return UpdateChecker.requiresPreBetaConfigBackup(currentVersion: currentVersion, targetRelease: release)
            ? L10n.text("这是一个预发布测试版。首次切入测试版前会自动备份配置快照；正式版发布后将自动升级转正。")
            : L10n.text("这是预发布测试版；稳定后将随正式版发布自动升级转正。")
    }

    static func alertAvailable(currentVersion: String, release: ReleaseInfo, notesSummary: String) -> AlertContent {
        guard release.isPreviewRelease else {
            return AlertContent(
                title: L10n.text("发现新版本 %@", release.tagName),
                detail: L10n.text("当前版本 v%@。\n\n%@", currentVersion, notesSummary)
            )
        }
        let detail = UpdateChecker.requiresPreBetaConfigBackup(currentVersion: currentVersion, targetRelease: release)
            ? L10n.text(
                "当前版本 v%@。首次切入测试版前会自动备份配置文件；稳定后将随正式版发布自动升级转正。\n\n%@",
                currentVersion,
                notesSummary
            )
            : L10n.text(
                "当前版本 v%@。稳定后将随正式版发布自动升级转正。\n\n%@",
                currentVersion,
                notesSummary
            )
        return AlertContent(
            title: L10n.text("发现测试版 %@（预发布）", release.tagName),
            detail: detail
        )
    }

    static func alertUpToDate(currentVersion: String, channel: UpdateChannel) -> AlertContent {
        if channel == .stable, SemanticVersion(currentVersion)?.isPrerelease == true {
            return AlertContent(
                title: L10n.text("当前已是最新可用版本（测试版 v%@）", currentVersion),
                detail: L10n.text("你已切换回正式版通道，不会自动降级。待更高正式版发布后将自动升级转正。")
            )
        }
        if channel == .beta {
            return AlertContent(
                title: L10n.text("当前已是最新测试版通道版本（v%@）", currentVersion),
                detail: nil
            )
        }
        return AlertContent(
            title: L10n.text("当前已是最新版本（v%@）", currentVersion),
            detail: nil
        )
    }

    static func switchedBackToStableNotice(currentVersion: String) -> AlertContent? {
        guard SemanticVersion(currentVersion)?.isPrerelease == true else { return nil }
        return AlertContent(
            title: L10n.text("已切换回正式版更新通道"),
            detail: L10n.text("当前正在运行测试版（v%@），不会自动降级。待下一个更高的正式版发布后，将自动提示并平滑升级转正。", currentVersion)
        )
    }
}

/// 管理器更新编排（唯一真相源）：
/// 统一持有 `updateChannel`、`isInstallingUpdate` 与可取消的 `updateCheckTask`/`updateCheckGeneration`，
/// 让启动静默检查、手动检查、通道切换与安装重启共享同一状态机，彻底消除跨文件双锁与代次分裂。
extension ManagerModel {
    func showAbout() {
        AboutAndUpdateController.showAbout { [weak self] in
            self?.checkForUpdatesManually()
        }
    }

    func openReleasesPage() {
        AboutAndUpdateController.openReleases(channel: updateChannel)
    }

    /// 启动后静默查一次；非 `.app` bundle 运行态（开发构建 / 测试）跳过自动检查，消除开发版误报；失败不打扰用户。
    func checkForUpdateOnLaunch(isBundledApp: Bool? = nil, currentVersion: String? = nil) {
        guard !didCheckForUpdate else { return }
        didCheckForUpdate = true
        guard isBundledApp ?? AboutAndUpdateController.isBundledApp else { return }
        startUpdateCheck(
            channel: updateChannel,
            currentVersion: currentVersion ?? AboutAndUpdateController.currentVersion,
            onCompleted: nil
        )
    }

    /// 手动触发检查更新：与静默检查共用唯一检查骨架，安装进行中锁定拒绝触发，切换通道时立即取消并丢弃。
    func checkForUpdatesManually(
        currentVersion: String? = nil,
        onResult: (@MainActor (Result<UpdateStatus, Error>, UpdateChannel) -> Void)? = nil
    ) {
        let channel = updateChannel
        let version = currentVersion ?? AboutAndUpdateController.currentVersion
        startUpdateCheck(channel: channel, currentVersion: version) { [weak self] outcome in
            if let onResult {
                onResult(outcome, channel)
                return
            }
            switch outcome {
            case .success(let status):
                AboutAndUpdateController.presentUpdateStatus(
                    status,
                    currentVersion: version,
                    channel: channel,
                    onInstall: { [weak self] release in
                        self?.installUpdate(release)
                    }
                )
            case .failure(let error):
                AboutAndUpdateController.presentUpdateFailure(error, channel: channel)
            }
        }
    }

    /// 切换更新通道：安装进行中时锁定拒绝切换；切换后立即取消在途静默/手动检查任务、关闭旧说明弹窗并重新检查。
    /// 若当前正运行测试版而用户切回正式版通道，不执行静默降级，并给出明确说明。
    func setUpdateChannel(
        _ channel: UpdateChannel,
        isBundledApp: Bool? = nil,
        currentVersion: String? = nil
    ) {
        guard !isInstallingUpdate else { return }
        guard channel != updateChannel else { return }
        updateChannel = channel
        UpdateChannel.save(channel, to: updateDefaults)
        availableUpdate = nil
        showingUpdateNotes = nil
        isUpdateBannerDismissed = false
        cancelInFlightUpdateCheck()

        let version = currentVersion ?? AboutAndUpdateController.currentVersion
        if channel == .stable, let notice = UpdateNoticeCopy.switchedBackToStableNotice(currentVersion: version) {
            message = Message(title: notice.title, detail: notice.detail ?? "")
        }
        guard isBundledApp ?? AboutAndUpdateController.isBundledApp else { return }
        startUpdateCheck(channel: channel, currentVersion: version, onCompleted: nil)
    }

    private func cancelInFlightUpdateCheck() {
        updateCheckTask?.cancel()
        updateCheckTask = nil
        updateCheckGeneration &+= 1
    }

    /// 静默检查与手动检查共享的唯一编排骨架：安装期间拒绝触发，统一维护取消句柄、代次防漂移与 `availableUpdate` 同步。
    private func startUpdateCheck(
        channel: UpdateChannel,
        currentVersion: String,
        onCompleted: (@MainActor (Result<UpdateStatus, Error>) -> Void)?
    ) {
        guard !isInstallingUpdate else { return }
        cancelInFlightUpdateCheck()
        let generation = updateCheckGeneration
        let checker = updateChecker
        updateCheckTask = Task { @MainActor [weak self] in
            let outcome: Result<UpdateStatus, Error>
            do {
                outcome = .success(try await checker(currentVersion, channel))
            } catch {
                outcome = .failure(error)
            }
            guard let self,
                  !Task.isCancelled,
                  !self.isInstallingUpdate,
                  self.updateCheckGeneration == generation,
                  self.updateChannel == channel else {
                return
            }
            switch outcome {
            case .success(.updateAvailable(_, let latest)):
                self.availableUpdate = latest
                if onCompleted == nil {
                    self.isUpdateBannerDismissed = false
                }
            case .success(.upToDate):
                self.availableUpdate = nil
            case .failure:
                break
            }
            onCompleted?(outcome)
        }
    }

    func installAvailableUpdate() {
        guard let release = availableUpdate else { return }
        installUpdate(release)
    }

    /// 统一安装指定 Release（横幅、更新说明弹窗与手动检查弹窗共用），由单一 `isInstallingUpdate` 锁守卫全部入口。
    /// 启动时立刻取消在途检查任务防止状态覆写，且对逃逸 `onProgress` 回调施加完成态守卫。
    func installUpdate(
        _ release: ReleaseInfo,
        installer: (@MainActor (ReleaseInfo, SafarierWorkspace, @escaping @MainActor (String) -> Void) async throws -> Void)? = nil
    ) {
        guard !isInstallingUpdate else { return }
        cancelInFlightUpdateCheck()
        isInstallingUpdate = true
        updateStatusText = L10n.text("准备更新…")
        let execute = installer ?? { targetRelease, targetWorkspace, progress in
            try await AboutAndUpdateController.installUpdateAndRelaunch(
                targetRelease,
                workspace: targetWorkspace,
                onProgress: progress
            )
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            var isFinished = false
            do {
                try await execute(release, self.workspace) { [weak self] text in
                    guard let self, !isFinished, self.isInstallingUpdate else { return }
                    self.updateStatusText = text
                }
                isFinished = true
                self.updateStatusText = nil
            } catch {
                isFinished = true
                self.updateStatusText = nil
                self.message = .init(title: L10n.text("更新失败"), detail: DisplayText.describe(error))
            }
            self.isInstallingUpdate = false
        }
    }
}

/// App 菜单里的「更新通道」原生二级菜单，复用到 `AppMenuSubmenuInjector`。
@MainActor
final class UpdateChannelMenuController: NSObject, NSMenuDelegate {
    static let shared = UpdateChannelMenuController()

    private weak var boundModel: ManagerModel?

    func bind(model: ManagerModel) {
        boundModel = model
    }

    func install() {
        AppMenuSubmenuInjector.shared.register(
            AppMenuSubmenuInjector.Entry(
                id: "update-channel",
                title: L10n.text("更新通道"),
                anchor: .afterItemTitle(L10n.text("检查更新…")),
                autoenablesItems: false,
                delegate: self
            )
        )
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        let selected = boundModel?.updateChannel ?? UpdateChannel.load()
        let installing = boundModel?.isInstallingUpdate ?? false
        rebuild(menu, selected: selected, isInstalling: installing)
    }

    /// 供单元测试直接校验原生二级菜单条目、勾选态与安装中禁用态，不依赖运行中的 NSApp。
    static func makeSubmenu(selected: UpdateChannel, isInstalling: Bool = false) -> NSMenu {
        let menu = NSMenu(title: L10n.text("更新通道"))
        menu.autoenablesItems = false
        shared.rebuild(menu, selected: selected, isInstalling: isInstalling)
        return menu
    }

    private func rebuild(_ menu: NSMenu, selected: UpdateChannel, isInstalling: Bool) {
        menu.removeAllItems()
        for channel in UpdateChannel.allCases {
            let item = NSMenuItem(
                title: DisplayText.updateChannel(channel),
                action: #selector(choose(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = channel.rawValue
            item.state = selected == channel ? .on : .off
            item.isEnabled = !isInstalling
            menu.addItem(item)
        }
    }

    @objc private func choose(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let channel = UpdateChannel(rawValue: raw) else { return }
        boundModel?.setUpdateChannel(channel)
    }
}
