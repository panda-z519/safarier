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
        let allowWithoutExtension = AboutAndUpdateController.isPrereleaseBuild
            && betaMarketplaceSettings.isEnabled
            && extensionsWorkspaceTab == .betaMarketplace
        refreshUserscriptsDirectoryStatus(allowWithoutExtension: allowWithoutExtension)
        if hasLoadedUserscriptsState || isLoadingUserscripts || allowWithoutExtension {
            refreshUserscriptsState(allowWithoutExtension: allowWithoutExtension)
        }
    }

    private func handleUserscriptsConfigChanged() {
        let allowWithoutExtension = AboutAndUpdateController.isPrereleaseBuild
            && betaMarketplaceSettings.isEnabled
            && extensionsWorkspaceTab == .betaMarketplace
        if hasLoadedUserscriptsState || allowWithoutExtension {
            // 配置变更且脚本面板已加载时仅刷一次状态（复用 mtime 缓存），若脚本数发生变化再按需补刷目录状态。
            refreshUserscriptsState(allowWithoutExtension: allowWithoutExtension)
        } else {
            refreshUserscriptsDirectoryStatus(allowWithoutExtension: false)
        }
    }

    // MARK: - 目录状态与脚本清单刷新

    var userscriptsExtensionRecord: SafarierExtensionRecord? {
        extensions.first(where: {
            UserscriptsNativeHost.isBuiltInUserscriptsHostExtension(logicalID: $0.logicalID, name: $0.name)
        })
    }

    var hasInstalledUserscriptsExtension: Bool {
        userscriptsExtensionRecord != nil
    }

    /// 后台按需刷新 Userscripts 脚本目录状态（默认仅在已安装 Userscripts 时执行；外接市场油猴分页可传 `allowWithoutExtension: true` 独立盘点脚本目录与原生应用）。
    /// 连续刷新或卸载时取消旧任务并递增代数令牌，返回主线程前校验代数匹配才允许写回，防止乱序覆写。
    func refreshUserscriptsDirectoryStatus(
        allowWithoutExtension: Bool = false,
        statusLoader: (@Sendable (URL) -> UserscriptsDirectoryStatus)? = nil
    ) {
        userscriptsStatusTask?.cancel()
        userscriptsStatusGeneration &+= 1
        guard allowWithoutExtension || hasInstalledUserscriptsExtension else {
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
            await self?.finishUserscriptsDirectoryStatusRefresh(
                status: status,
                generation: generation,
                allowWithoutExtension: allowWithoutExtension
            )
        }
    }

    /// 在主线程校验代数匹配后写回 Userscripts 目录状态，拦截滞后返回的旧任务结果。
    func finishUserscriptsDirectoryStatusRefresh(
        status: UserscriptsDirectoryStatus,
        generation: UInt64,
        allowWithoutExtension: Bool = false
    ) {
        guard generation == userscriptsStatusGeneration,
              allowWithoutExtension || hasInstalledUserscriptsExtension else { return }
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

    /// 后台刷新 Userscripts 全部脚本清单、宿主配置与原生 Safari 状态。
    func refreshUserscriptsState(
        allowWithoutExtension: Bool = false,
        stateLoader: (@Sendable (URL) -> (UserscriptsHostSettings, [ParsedUserscriptFile]))? = nil
    ) {
        guard allowWithoutExtension || hasInstalledUserscriptsExtension else {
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
        let loadState: @Sendable () -> (UserscriptsHostSettings, NativeSafariUserscriptsState, [ParsedUserscriptFile], Bool)
        if let stateLoader {
            loadState = {
                let (s, scripts) = stateLoader(root)
                return (s, .notAvailable, scripts, false)
            }
        } else {
            loadState = {
                let settings = host.loadSettings()
                let nativeState = host.nativeSafariState()
                do {
                    return (settings, nativeState, try host.loadAllScripts(), false)
                } catch {
                    return (settings, nativeState, [], FileSystemSecurity.isPermissionDeniedError(error))
                }
            }
        }
        isLoadingUserscripts = true

        userscriptsListTask = Task.detached(priority: .utility) { [weak self] in
            let (settings, nativeState, scripts, accessDenied) = loadState()
            guard !Task.isCancelled else { return }
            await self?.finishUserscriptsStateRefresh(
                settings: settings,
                nativeState: nativeState,
                scripts: scripts,
                isAccessDenied: accessDenied,
                generation: generation,
                mutationGeneration: capturedMutationGeneration,
                allowSettingsUpdate: startedWithoutPendingMutations,
                allowWithoutExtension: allowWithoutExtension
            )
        }
    }

    /// 在主线程校验代数匹配与扩展安装态后写回脚本清单、原生状态与宿主配置，防止卸载、连点刷新或并发写盘后被旧快照倒退覆写。
    func finishUserscriptsStateRefresh(
        settings: UserscriptsHostSettings,
        nativeState: NativeSafariUserscriptsState = .notAvailable,
        scripts: [ParsedUserscriptFile],
        isAccessDenied: Bool = false,
        generation: UInt64,
        mutationGeneration: UInt64? = nil,
        allowSettingsUpdate: Bool = true,
        allowWithoutExtension: Bool = false
    ) {
        guard generation == userscriptsStateGeneration,
              allowWithoutExtension || hasInstalledUserscriptsExtension else { return }
        if allowSettingsUpdate,
           pendingUserscriptsMutationCount == 0,
           mutationGeneration == nil || mutationGeneration == userscriptsMutationGeneration {
            userscriptsSettings = settings
        }
        userscriptsNativeState = nativeState
        userscriptsList = scripts
        isUserscriptsDirectoryAccessDenied = isAccessDenied
        hasLoadedUserscriptsState = true
        isLoadingUserscripts = false
        userscriptsListTask = nil
        if let currentStatus = userscriptsDirectoryStatus,
           currentStatus.scriptCount != scripts.count || currentStatus.isDirectoryAccessDenied != isAccessDenied {
            refreshUserscriptsDirectoryStatus(allowWithoutExtension: allowWithoutExtension)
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
        userscriptsNativeState = .notAvailable
        isUserscriptsDirectoryAccessDenied = false
        hasLoadedUserscriptsState = false
        isLoadingUserscripts = false
    }

    // MARK: - 查询辅助

    func userscriptsProfileMode(for profileID: UUID) -> UserscriptsProfileMode {
        userscriptsSettings.profileConfigs[profileID]?.mode ?? .inheritGlobal
    }

    func userscriptsGlobalPolicy(for filename: String) -> UserscriptsGlobalScriptPolicy {
        userscriptsSettings.globalPolicy(for: filename)
    }

    func userscriptsGlobalEffectiveSource(for filename: String) -> UserscriptsScriptEffectiveSource {
        userscriptsSettings.globalEffectiveSource(filename, nativeState: userscriptsNativeState)
    }

    func userscriptsEffectiveSource(_ filename: String, for profileID: UUID) -> UserscriptsScriptEffectiveSource {
        userscriptsSettings.scriptEffectiveSource(filename, for: profileID, nativeState: userscriptsNativeState)
    }

    func isUserscriptEnabled(_ filename: String, for profileID: UUID?) -> Bool {
        userscriptsSettings.isScriptEnabled(filename, for: profileID, nativeState: userscriptsNativeState)
    }

    func effectiveUserscriptsCount(for profileID: UUID) -> Int {
        userscriptsList.filter { userscriptsSettings.isScriptEnabled($0.filename, for: profileID, nativeState: userscriptsNativeState) }.count
    }

    func globalEnabledUserscriptsCount() -> Int {
        userscriptsList.filter { userscriptsSettings.isScriptEnabled($0.filename, for: nil, nativeState: userscriptsNativeState) }.count
    }

    // MARK: - 后台串行写盘与目录操作

    /// 切换指定环境的 Userscripts 策略模式（继承全局/原生 vs 精选白名单），后台写盘并直接消费宿主返回的最新配置更新 UI。
    @discardableResult
    func setUserscriptsProfileMode(_ mode: UserscriptsProfileMode, for profileID: UUID) -> Task<Void, Never> {
        var optimistic = userscriptsSettings
        optimistic.setProfileMode(mode, for: profileID, nativeState: userscriptsNativeState)
        userscriptsSettings = optimistic
        return enqueueUserscriptsSettingsMutation(errorTitle: L10n.text("切换脚本运行模式失败")) { host in
            try host.setProfileMode(mode, for: profileID)
        }
    }

    /// 在指定环境下启用或停用单个 Userscripts 脚本，后台写盘并直接消费宿主返回的最新配置更新 UI。
    @discardableResult
    func setUserscriptsScriptEnabled(_ enabled: Bool, filename: String, for profileID: UUID) -> Task<Void, Never> {
        var optimistic = userscriptsSettings
        optimistic.setScriptEnabled(enabled, filename: filename, for: profileID, nativeState: userscriptsNativeState)
        userscriptsSettings = optimistic
        return enqueueUserscriptsSettingsMutation(errorTitle: L10n.text("更新脚本开关状态失败")) { host in
            try host.setScriptEnabled(enabled, filename: filename, for: profileID)
        }
    }

    /// 清除指定环境对单个脚本的独立覆写，恢复继承全局/原生 Safari 基准态。
    @discardableResult
    func restoreUserscriptsProfileInherit(filename: String, for profileID: UUID) -> Task<Void, Never> {
        var optimistic = userscriptsSettings
        optimistic.restoreProfileScriptInherit(filename: filename, for: profileID)
        userscriptsSettings = optimistic
        return enqueueUserscriptsSettingsMutation(errorTitle: L10n.text("恢复脚本继承失败")) { host in
            try host.restoreProfileScriptInherit(filename: filename, for: profileID)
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
        optimistic.setAllScriptsEnabled(enabled, filenames: targets, for: profileID, nativeState: userscriptsNativeState)
        userscriptsSettings = optimistic
        return enqueueUserscriptsSettingsMutation(errorTitle: L10n.text("批量更新脚本开关状态失败")) { host in
            try host.setAllScriptsEnabled(enabled, filenames: targets, for: profileID)
        }
    }

    /// 设置单个脚本的全局三态默认策略（跟随原生 Safari / 全局默认启用 / 全局默认禁用）。
    @discardableResult
    func setGlobalUserscriptsScriptPolicy(_ policy: UserscriptsGlobalScriptPolicy, filename: String) -> Task<Void, Never> {
        var optimistic = userscriptsSettings
        optimistic.setGlobalScriptPolicy(policy, filename: filename, nativeState: userscriptsNativeState)
        userscriptsSettings = optimistic
        return enqueueUserscriptsSettingsMutation(errorTitle: L10n.text("更新全局脚本策略失败")) { host in
            try host.setGlobalScriptPolicy(policy, filename: filename)
        }
    }

    /// 设置单个脚本的全局默认启用状态（所有继承全局模式的环境将自动跟随，已单独覆写的环境不受破坏）。
    @discardableResult
    func setGlobalUserscriptsScriptEnabled(_ enabled: Bool, filename: String) -> Task<Void, Never> {
        var optimistic = userscriptsSettings
        optimistic.setGlobalScriptEnabled(enabled, filename: filename, nativeState: userscriptsNativeState)
        userscriptsSettings = optimistic
        return enqueueUserscriptsSettingsMutation(errorTitle: L10n.text("更新全局脚本开关失败")) { host in
            try host.setGlobalScriptEnabled(enabled, filename: filename)
        }
    }

    /// 记录用户授权的原生 Safari Userscripts 配置目录并串行写盘直接同步最新配置与原生状态，消除跨进程通知时序竞态。
    @discardableResult
    func setUserscriptsNativeStateDirectory(_ directoryURL: URL) -> Task<Void, Never> {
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
                let (updatedSettings, updatedNativeState) = try await Task.detached(priority: .userInitiated) {
                    try host.setNativeStateDirectory(directoryURL)
                }.value
                guard let self else { return }
                if self.userscriptsMutationGeneration == generation {
                    self.userscriptsSettings = updatedSettings
                    self.userscriptsNativeState = updatedNativeState
                }
                decrementIfNeeded()
                // 仅在已安装 Userscripts、未挂载配置变更观察者且尚未加载脚本列表时，补一次完整刷新。
                if self.hasInstalledUserscriptsExtension && self.userscriptsConfigObserver == nil && !self.hasLoadedUserscriptsState {
                    self.refreshUserscriptsState()
                }
            } catch {
                decrementIfNeeded()
                self?.report(L10n.text("授权原生 Userscripts 状态目录失败"), error)
            }
        }
        userscriptsMutationTask = task
        return task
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

    /// 将油猴脚本落盘接入 `userscriptsMutationTask` 串行队列，避免与脚本开关或目录切换产生并发写盘竞态。
    func enqueueUserscriptsInstallMutation(
        content: String,
        maxBytes: Int = 5 * 1024 * 1024
    ) async throws -> ParsedUserscriptFile {
        userscriptsMutationGeneration &+= 1
        pendingUserscriptsMutationCount += 1
        let previousTask = userscriptsMutationTask
        let host = userscriptsHost
        var installResult: Result<ParsedUserscriptFile, Error> = .failure(CancellationError())

        let serialTask = Task { @MainActor [weak self] in
            defer {
                if let self {
                    self.pendingUserscriptsMutationCount = max(0, self.pendingUserscriptsMutationCount - 1)
                }
            }
            if let previousTask {
                await previousTask.value
            }
            guard !Task.isCancelled else {
                installResult = .failure(CancellationError())
                return
            }
            do {
                let installed = try await Task.detached(priority: .userInitiated) {
                    try host.installUserscript(content: content, maxBytes: maxBytes)
                }.value
                installResult = .success(installed)
            } catch {
                installResult = .failure(error)
            }
        }
        userscriptsMutationTask = serialTask
        await serialTask.value
        return try installResult.get()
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
