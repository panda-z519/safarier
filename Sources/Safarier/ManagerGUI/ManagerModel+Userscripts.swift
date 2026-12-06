import AppKit
import Foundation
import SafarierCore

/// `ManagerModel` 的 Userscripts 专属状态与异步写盘收口：
/// 全程复用单个 `userscriptsHost` 实例以激活 `UserscriptsStore` 的 mtime 缓存与实例锁，
/// 所有配置/目录写入均在后台串行执行并直接消费宿主返回的最新配置更新 UI，彻底消除主线程写盘阻塞与双通知重复扫盘。
@MainActor
extension ManagerModel {
    // MARK: - 跨进程通知监听

    func startObservingUserscriptsSync() {
        stopObservingUserscriptsSync()
        let userscriptsScope = UserscriptsNativeHost.notificationScope(for: workspace.root)
        userscriptsSyncObserver = DistributedNotificationCenter.default().addObserver(
            forName: UserscriptsNativeHost.saveLocationChangedNotification,
            object: userscriptsScope,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleUserscriptsSaveLocationChanged()
            }
        }
        userscriptsConfigObserver = DistributedNotificationCenter.default().addObserver(
            forName: UserscriptsNativeHost.configChangedNotification,
            object: userscriptsScope,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleUserscriptsConfigChanged()
            }
        }
    }

    func stopObservingUserscriptsSync() {
        if let userscriptsSyncObserver {
            DistributedNotificationCenter.default().removeObserver(userscriptsSyncObserver)
            self.userscriptsSyncObserver = nil
        }
        if let userscriptsConfigObserver {
            DistributedNotificationCenter.default().removeObserver(userscriptsConfigObserver)
            self.userscriptsConfigObserver = nil
        }
    }

    private func handleUserscriptsSaveLocationChanged() {
        refreshUserscriptsDirectoryStatus()
        if hasLoadedUserscriptsState {
            refreshUserscriptsState()
        }
    }

    private func handleUserscriptsConfigChanged() {
        if hasLoadedUserscriptsState {
            // 配置变更且脚本面板已加载时仅刷一次状态（复用 mtime 缓存），若脚本数发生变化再按需补刷目录状态。
            refreshUserscriptsState()
        } else {
            refreshUserscriptsDirectoryStatus()
        }
    }

    // MARK: - 目录状态与脚本清单刷新

    var hasInstalledUserscriptsExtension: Bool {
        extensions.contains(where: { UserscriptsNativeHost.isUserscriptsExtensionName($0.name) })
    }

    /// 后台按需刷新 Userscripts 脚本目录状态（仅在已安装 Userscripts 时执行，避免主线程 I/O 与无意义的容器探测）。
    /// 连续刷新或卸载时取消旧任务并递增代数令牌，返回主线程前校验代数匹配才允许写回，防止乱序覆写。
    func refreshUserscriptsDirectoryStatus(
        statusLoader: (@Sendable (URL) -> UserscriptsDirectoryStatus)? = nil
    ) {
        userscriptsStatusTask?.cancel()
        userscriptsStatusGeneration &+= 1
        guard hasInstalledUserscriptsExtension else {
            userscriptsStatusTask = nil
            userscriptsDirectoryStatus = nil
            return
        }
        let generation = userscriptsStatusGeneration
        let root = workspace.root
        let host = userscriptsHost
        let loadStatus: @Sendable () -> UserscriptsDirectoryStatus
        if let statusLoader {
            loadStatus = { statusLoader(root) }
        } else {
            loadStatus = { host.directoryStatus() }
        }
        userscriptsStatusTask = Task.detached(priority: .utility) { [weak self] in
            let status = loadStatus()
            guard !Task.isCancelled else { return }
            await self?.finishUserscriptsDirectoryStatusRefresh(status: status, generation: generation)
        }
    }

    /// 在主线程校验代数匹配后写回 Userscripts 目录状态，拦截滞后返回的旧任务结果。
    func finishUserscriptsDirectoryStatusRefresh(
        status: UserscriptsDirectoryStatus,
        generation: UInt64
    ) {
        guard generation == userscriptsStatusGeneration, hasInstalledUserscriptsExtension else { return }
        userscriptsDirectoryStatus = status
        userscriptsStatusTask = nil
    }

    /// 仅在视图首次展示 Userscripts 脚本控制区时按需后台加载脚本清单与单环境配置，保持 `init` 和 `reload()` 零额外扫盘。
    func loadUserscriptsStateIfNeeded() {
        guard hasInstalledUserscriptsExtension else {
            clearUserscriptsState()
            return
        }
        guard !hasLoadedUserscriptsState && !isLoadingUserscripts else { return }
        refreshUserscriptsState()
    }

    /// 后台刷新 Userscripts 全部脚本清单与宿主配置。
    func refreshUserscriptsState(
        stateLoader: (@Sendable (URL) -> (UserscriptsHostSettings, [ParsedUserscriptFile]))? = nil
    ) {
        guard hasInstalledUserscriptsExtension else {
            clearUserscriptsState()
            return
        }
        userscriptsListTask?.cancel()
        userscriptsStateGeneration &+= 1
        let generation = userscriptsStateGeneration
        let capturedMutationGeneration = userscriptsMutationGeneration
        let startedWithoutPendingMutations = pendingUserscriptsMutationCount == 0
        let root = workspace.root
        let host = userscriptsHost
        let loadState: @Sendable () -> (UserscriptsHostSettings, [ParsedUserscriptFile])
        if let stateLoader {
            loadState = { stateLoader(root) }
        } else {
            loadState = { (host.loadSettings(), (try? host.loadAllScripts()) ?? []) }
        }
        isLoadingUserscripts = true

        userscriptsListTask = Task.detached(priority: .utility) { [weak self] in
            let (settings, scripts) = loadState()
            guard !Task.isCancelled else { return }
            await self?.finishUserscriptsStateRefresh(
                settings: settings,
                scripts: scripts,
                generation: generation,
                mutationGeneration: capturedMutationGeneration,
                allowSettingsUpdate: startedWithoutPendingMutations
            )
        }
    }

    /// 在主线程校验代数匹配与扩展安装态后写回脚本清单与宿主配置，防止卸载、连点刷新或并发写盘后被旧快照倒退覆写。
    func finishUserscriptsStateRefresh(
        settings: UserscriptsHostSettings,
        scripts: [ParsedUserscriptFile],
        generation: UInt64,
        mutationGeneration: UInt64? = nil,
        allowSettingsUpdate: Bool = true
    ) {
        guard generation == userscriptsStateGeneration, hasInstalledUserscriptsExtension else { return }
        // 仅在刷新启动与完成瞬间均无排队中写盘、且期间无更新写盘提交时，才允许覆写 userscriptsSettings，杜绝旧快照回弹开关。
        if allowSettingsUpdate,
           pendingUserscriptsMutationCount == 0,
           mutationGeneration == nil || mutationGeneration == userscriptsMutationGeneration {
            userscriptsSettings = settings
        }
        userscriptsList = scripts
        hasLoadedUserscriptsState = true
        isLoadingUserscripts = false
        userscriptsListTask = nil
        if let currentStatus = userscriptsDirectoryStatus, currentStatus.scriptCount != scripts.count {
            refreshUserscriptsDirectoryStatus()
        }
    }

    func clearUserscriptsState() {
        userscriptsListTask?.cancel()
        userscriptsListTask = nil
        userscriptsStateGeneration &+= 1
        if !userscriptsList.isEmpty { userscriptsList = [] }
        if userscriptsSettings != UserscriptsHostSettings() {
            userscriptsSettings = UserscriptsHostSettings()
        }
        hasLoadedUserscriptsState = false
        isLoadingUserscripts = false
    }

    // MARK: - 查询辅助

    func userscriptsProfileMode(for profileID: UUID) -> UserscriptsProfileMode {
        userscriptsSettings.profileConfigs[profileID]?.mode ?? .inheritGlobal
    }

    func isUserscriptEnabled(_ filename: String, for profileID: UUID?) -> Bool {
        userscriptsSettings.isScriptEnabled(filename, for: profileID)
    }

    func effectiveUserscriptsCount(for profileID: UUID) -> Int {
        userscriptsList.filter { userscriptsSettings.isScriptEnabled($0.filename, for: profileID) }.count
    }

    func globalEnabledUserscriptsCount() -> Int {
        userscriptsList.filter { userscriptsSettings.isScriptEnabled($0.filename, for: nil) }.count
    }

    // MARK: - 后台串行写盘与目录操作

    /// 切换指定环境的 Userscripts 策略模式（继承全局 vs 仅运行勾选脚本），后台写盘并直接消费宿主返回的最新配置更新 UI。
    @discardableResult
    func setUserscriptsProfileMode(_ mode: UserscriptsProfileMode, for profileID: UUID) -> Task<Void, Never> {
        var optimistic = userscriptsSettings
        optimistic.setProfileMode(mode, for: profileID)
        userscriptsSettings = optimistic
        return enqueueUserscriptsSettingsMutation(errorTitle: L10n.text("切换脚本运行模式失败")) { host in
            try host.setProfileMode(mode, for: profileID)
        }
    }

    /// 在指定环境下启用或停用单个 Userscripts 脚本，后台写盘并直接消费宿主返回的最新配置更新 UI。
    @discardableResult
    func setUserscriptsScriptEnabled(_ enabled: Bool, filename: String, for profileID: UUID) -> Task<Void, Never> {
        var optimistic = userscriptsSettings
        optimistic.setScriptEnabled(enabled, filename: filename, for: profileID)
        userscriptsSettings = optimistic
        return enqueueUserscriptsSettingsMutation(errorTitle: L10n.text("更新脚本开关状态失败")) { host in
            try host.setScriptEnabled(enabled, filename: filename, for: profileID)
        }
    }

    /// 在指定环境下批量启用或停用一组脚本（默认全部已加载脚本），后台写盘并直接消费宿主返回的最新配置更新 UI。
    @discardableResult
    func setAllUserscriptsEnabled(
        _ enabled: Bool,
        for profileID: UUID,
        filenames: [String]? = nil
    ) -> Task<Void, Never> {
        let targets = filenames ?? userscriptsList.map(\.filename)
        var optimistic = userscriptsSettings
        optimistic.setAllScriptsEnabled(enabled, filenames: targets, for: profileID)
        userscriptsSettings = optimistic
        return enqueueUserscriptsSettingsMutation(errorTitle: L10n.text("批量更新脚本开关状态失败")) { host in
            try host.setAllScriptsEnabled(enabled, filenames: targets, for: profileID)
        }
    }

    /// 设置单个脚本的全局默认启用状态（所有继承全局模式的环境将自动跟随，已单独覆写的环境不受破坏）。
    @discardableResult
    func setGlobalUserscriptsScriptEnabled(_ enabled: Bool, filename: String) -> Task<Void, Never> {
        var optimistic = userscriptsSettings
        optimistic.setGlobalScriptEnabled(enabled, filename: filename)
        userscriptsSettings = optimistic
        return enqueueUserscriptsSettingsMutation(errorTitle: L10n.text("更新全局脚本开关失败")) { host in
            try host.setGlobalScriptEnabled(enabled, filename: filename)
        }
    }

    /// 关联或更换全局 Userscripts 脚本目录；在后台线程写盘，并避免与跨进程通知叠加触发两轮重复扫盘。
    @discardableResult
    func setUserscriptsSaveLocation(_ directoryURL: URL) -> Task<Void, Never> {
        userscriptsMutationGeneration &+= 1
        pendingUserscriptsMutationCount += 1
        let previousTask = userscriptsMutationTask
        let host = userscriptsHost
        let task = Task { @MainActor [weak self] in
            var decremented = false
            let decrementIfNeeded: () -> Void = {
                guard !decremented else { return }
                decremented = true
                if let self {
                    self.pendingUserscriptsMutationCount = max(0, self.pendingUserscriptsMutationCount - 1)
                }
            }
            defer { decrementIfNeeded() }

            if let previousTask {
                await previousTask.value
            }
            guard !Task.isCancelled else { return }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try host.setSaveLocation(directoryURL)
                }.value
                guard let self else { return }
                decrementIfNeeded()
                // 若未挂载跨进程通知监听（如独立单元测试），在此直接触发单次刷新；已挂载时由 saveLocationChangedNotification 驱动单次刷新。
                if self.userscriptsSyncObserver == nil {
                    self.handleUserscriptsSaveLocationChanged()
                }
            } catch {
                decrementIfNeeded()
                self?.report(L10n.text("设置 Userscripts 脚本目录失败"), error)
            }
        }
        userscriptsMutationTask = task
        return task
    }

    /// 在 Finder 中打开当前 Userscripts 脚本目录（目录解析脱离主线程）。
    func openUserscriptsDirectory() {
        let host = userscriptsHost
        Task {
            let dir = await Task.detached(priority: .userInitiated) {
                try? host.currentScriptsDirectory()
            }.value
            guard let dir else { return }
            NSWorkspace.shared.open(dir)
        }
    }

    /// 等待当前排队中的 Userscripts 后台写盘任务完成（供单元测试验证落盘一致性）。
    func waitForPendingUserscriptsMutations() async {
        while let task = userscriptsMutationTask {
            await task.value
            if userscriptsMutationTask == nil || userscriptsMutationTask == task {
                break
            }
        }
    }

    private func enqueueUserscriptsSettingsMutation(
        errorTitle: String,
        operation: @escaping @Sendable (UserscriptsNativeHost) throws -> UserscriptsHostSettings
    ) -> Task<Void, Never> {
        userscriptsMutationGeneration &+= 1
        pendingUserscriptsMutationCount += 1
        let generation = userscriptsMutationGeneration
        let previousTask = userscriptsMutationTask
        let host = userscriptsHost
        let task = Task { @MainActor [weak self] in
            var decremented = false
            let decrementIfNeeded: () -> Void = {
                guard !decremented else { return }
                decremented = true
                if let self {
                    self.pendingUserscriptsMutationCount = max(0, self.pendingUserscriptsMutationCount - 1)
                }
            }
            defer { decrementIfNeeded() }

            if let previousTask {
                await previousTask.value
            }
            guard !Task.isCancelled else { return }
            do {
                let updated = try await Task.detached(priority: .userInitiated) {
                    try operation(host)
                }.value
                guard let self, self.userscriptsMutationGeneration == generation else { return }
                self.userscriptsSettings = updated
            } catch {
                guard let self else { return }
                decrementIfNeeded()
                self.report(errorTitle, error)
                if self.pendingUserscriptsMutationCount == 0 {
                    self.refreshUserscriptsState()
                }
            }
        }
        userscriptsMutationTask = task
        return task
    }
}
