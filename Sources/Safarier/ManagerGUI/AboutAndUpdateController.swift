import AppKit
import Foundation
import SafarierCore

/// 「关于 Safarier」、更新弹窗展示、GitHub 页面入口与无状态安装执行器。
/// 管理器侧的更新通道、检查任务与安装互斥锁统一收口在 `ManagerModel+Updates.swift`；
/// 浏览器（Runner）进程仅使用无状态入口且绝不直连 GitHub API（防止绕过环境代理泄露真实 IP）。
@MainActor
enum AboutAndUpdateController {
    nonisolated static let fallbackVersion = "1.5.22-beta.10"
    static let notesLimit = 600

    /// 当前进程是否从正式 `.app` 应用包启动；开发构建与单元测试运行态返回 `false`。
    nonisolated static var isBundledApp: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? fallbackVersion
    }

    /// 测试用预发布渠道覆写钩子；生产环境恒为 `nil`，直接按当前版本号经 `BetaChannelGate` 判定。
    static var prereleaseOverrideForTesting: Bool?

    /// 当前构建是否属于测试版（预发布）渠道，作为主窗口与扩展工作台全部 Beta 入口的唯一门控真源。
    static var isPrereleaseBuild: Bool {
        if let override = prereleaseOverrideForTesting {
            return override
        }
        return BetaChannelGate.isBetaVersion(currentVersion)
    }

    static var buildNumber: String? {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String
    }

    static var versionLine: String {
        "Safarier v\(currentVersion)" + (buildNumber.map { " (Build \($0))" } ?? "")
    }

    static func openGitHub() { NSWorkspace.shared.open(UpdateChecker.repositoryURL) }
    static func openReleases(channel: UpdateChannel = UpdateChannel.load()) {
        NSWorkspace.shared.open(channel == .beta ? UpdateChecker.allReleasesURL : UpdateChecker.releasesURL)
    }
    static func openIssues() { NSWorkspace.shared.open(UpdateChecker.issuesURL) }

    static func showAbout(onCheckUpdates: @escaping () -> Void) {
        let alert = NSAlert()
        alert.icon = NSApp.applicationIconImage
        alert.messageText = versionLine
        alert.informativeText = L10n.text("基于 macOS 原生 WebKit 构建的多环境隔离浏览器\n\n%@", UpdateChecker.repositoryURL.absoluteString)
        alert.addButton(withTitle: L10n.text("访问 GitHub 主页"))
        alert.addButton(withTitle: L10n.text("检查更新…"))
        alert.addButton(withTitle: L10n.text("好"))
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            openGitHub()
        case .alertSecondButtonReturn:
            onCheckUpdates()
        default:
            break
        }
    }

    static func presentUpdateStatus(
        _ status: UpdateStatus,
        currentVersion: String,
        channel: UpdateChannel,
        onInstall: @escaping (ReleaseInfo) -> Void
    ) {
        let alert = NSAlert()
        alert.icon = NSApp.applicationIconImage
        switch status {
        case .updateAvailable(_, let latest):
            let copy = UpdateNoticeCopy.alertAvailable(
                currentVersion: currentVersion,
                release: latest,
                notesSummary: notesSummary(latest)
            )
            alert.messageText = copy.title
            alert.informativeText = copy.detail ?? ""
            alert.addButton(withTitle: L10n.text("立即更新并重启"))
            alert.addButton(withTitle: L10n.text("查看更新内容"))
            alert.addButton(withTitle: L10n.text("查看 GitHub 项目"))
            alert.addButton(withTitle: L10n.text("稍后"))
            switch alert.runModal() {
            case .alertFirstButtonReturn: onInstall(latest)
            case .alertSecondButtonReturn: NSWorkspace.shared.open(latest.htmlURL)
            case .alertThirdButtonReturn: openGitHub()
            default: break
            }
        case .upToDate:
            let copy = UpdateNoticeCopy.alertUpToDate(currentVersion: currentVersion, channel: channel)
            alert.messageText = copy.title
            alert.informativeText = copy.detail ?? ""
            alert.addButton(withTitle: L10n.text("查看 GitHub Releases"))
            alert.addButton(withTitle: L10n.text("好"))
            if alert.runModal() == .alertFirstButtonReturn { openReleases(channel: channel) }
        }
    }

    static func presentUpdateFailure(
        _ error: Error,
        title: String = L10n.text("检查更新失败"),
        channel: UpdateChannel
    ) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: L10n.text("前往 GitHub Releases"))
        alert.addButton(withTitle: L10n.text("好"))
        if alert.runModal() == .alertFirstButtonReturn { openReleases(channel: channel) }
    }

    /// 更新说明只取开头一段纯文本，不渲染 Markdown。
    static func notesSummary(_ release: ReleaseInfo) -> String {
        let notes = release.body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !notes.isEmpty else { return release.name }
        return notes.count > notesLimit ? String(notes.prefix(notesLimit - 1)) + "…" : notes
    }

    // MARK: - 下载、校验、替换并重启

    enum InstallError: LocalizedError, Equatable {
        case checksumMismatch
        case checksumDownloadFailed
        case downloadFailed(Int)
        case commandFailed(String, String)
        case appMissing
        case targetNotWritable(String)
        case backupFailed(String)

        var errorDescription: String? {
            switch self {
            case .checksumMismatch: return L10n.text("下载内容的 SHA-256 与发布的校验值不一致，已放弃安装")
            case .checksumDownloadFailed: return L10n.text("无法获取 SHA-256 校验文件，已放弃安装")
            case .downloadFailed(let code): return L10n.text("下载失败（HTTP %lld）", code)
            case .commandFailed(let tool, let detail): return L10n.text("%@ 执行失败：%@", tool, detail)
            case .appMissing: return L10n.text("更新包里没有 Safarier.app")
            case .targetNotWritable(let dir):
                return L10n.text("当前应用所在目录（%@）不可写入，请先将 Safarier.app 移入「应用程序」目录后再更新。", dir)
            case .backupFailed(let detail):
                return L10n.text("切入测试版前备份配置文件失败，已放弃安装：%@", detail)
            }
        }
    }

    #if arch(arm64)
    static let currentArch = "arm64"
    #else
    static let currentArch = "x86_64"
    #endif

    /// 预检目标 `.app` 父目录是否真实可写（拦截只读 DMG 或受限目录，避免白下大包）。
    static func ensureTargetParentWritable(_ target: URL, fileManager: FileManager = .default) throws {
        let parent = target.deletingLastPathComponent()
        let probe = parent.appendingPathComponent(".safarier-write-probe-\(UUID().uuidString)")
        guard fileManager.createFile(atPath: probe.path, contents: Data(), attributes: [.posixPermissions: 0o600]) else {
            throw InstallError.targetNotWritable(parent.path)
        }
        try? fileManager.removeItem(at: probe)
    }

    /// 首次从正式版切入测试版前执行配置快照；若备份失败则抛出 `InstallError.backupFailed` 中止安装。
    @discardableResult
    static func performPreBetaBackupIfNeeded(
        currentVersion: String,
        targetRelease: ReleaseInfo,
        workspace: SafarierWorkspace,
        onProgress: (@MainActor (String) -> Void)? = nil
    ) throws -> URL? {
        guard UpdateChecker.requiresPreBetaConfigBackup(currentVersion: currentVersion, targetRelease: targetRelease) else {
            return nil
        }
        onProgress?(L10n.text("正在备份当前配置…"))
        do {
            return try workspace.createPreBetaConfigBackup(fromVersion: currentVersion, toTag: targetRelease.tagName)
        } catch {
            throw InstallError.backupFailed(error.localizedDescription)
        }
    }

    /// 下载当前架构的 zip → 核对 SHA-256 → 解压 → 去隔离属性并验签 → 首次进测试版前备份配置 → 替换正在运行的 .app → 重新打开并退出。
    /// 调用方的互斥锁由 `ManagerModel.installUpdate` 统一守卫；只在管理器进程里调用（直连 GitHub）。
    /// 没有可用的 zip 时退回打开 Release 页面；有 `.sha256` 资产就必须校验通过，不匹配一律抛错。
    static func installUpdateAndRelaunch(
        _ release: ReleaseInfo,
        workspace: SafarierWorkspace,
        onProgress: (@MainActor (String) -> Void)? = nil
    ) async throws {
        guard let zipAsset = release.preferredZipAsset(arch: currentArch) else {
            NSWorkspace.shared.open(release.htmlURL)
            return
        }
        let target = isBundledApp
            ? Bundle.main.bundleURL
            : URL(fileURLWithPath: "/Applications/Safarier.app", isDirectory: true)
        try ensureTargetParentWritable(target)

        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }

        onProgress?(L10n.text("正在下载 %@…", zipAsset.name))
        let zipData = try await download(zipAsset.downloadURL, session: session)
        if let shaAsset = release.sha256Asset(for: zipAsset) {
            onProgress?(L10n.text("正在校验 SHA-256…"))
            guard let shaData = try? await download(shaAsset.downloadURL, session: session),
                  let shaText = String(data: shaData, encoding: .utf8) else { throw InstallError.checksumDownloadFailed }
            guard UpdateChecker.verifySHA256(data: zipData, expectedFileText: shaText) else { throw InstallError.checksumMismatch }
        }

        let workDir = URL(fileURLWithPath: "/private/tmp/safarier-update-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: workDir) }
        let zipURL = workDir.appendingPathComponent("update.zip")
        try zipData.write(to: zipURL, options: .atomic)

        onProgress?(L10n.text("正在解压并验证签名…"))
        let extracted = workDir.appendingPathComponent("extracted", isDirectory: true)
        try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: false)
        try await run("/usr/bin/ditto", ["-x", "-k", zipURL.path, extracted.path])
        let newApp = extracted.appendingPathComponent("Safarier.app", isDirectory: true)
        guard FileManager.default.fileExists(atPath: newApp.path) else { throw InstallError.appMissing }
        // Archives may preserve read-only resource files, which prevents xattr removal.
        try await run("/bin/chmod", ["-R", "u+w", newApp.path])
        try await run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", newApp.path])
        try await run("/usr/bin/codesign", ["--verify", "--deep", "--strict", newApp.path])

        _ = try performPreBetaBackupIfNeeded(
            currentVersion: currentVersion,
            targetRelease: release,
            workspace: workspace,
            onProgress: onProgress
        )

        onProgress?(L10n.text("正在替换并重启…"))
        // 先在同一目录里摆好新包再原子替换，中途失败不会丢掉旧版本。
        let staged = target.deletingLastPathComponent().appendingPathComponent(".Safarier-update-\(UUID().uuidString).app", isDirectory: true)
        try FileManager.default.copyItem(at: newApp, to: staged)
        do {
            _ = try FileManager.default.replaceItemAt(target, withItemAt: staged)
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw error
        }

        // 替换完成后立即清理临时目录：下面进程退出不会执行 defer，提前删掉避免在 /private/tmp 残留大体积压缩包。
        try? FileManager.default.removeItem(at: workDir)

        let relaunch = Process()
        relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
        relaunch.arguments = relaunchShellArguments(
            targetPath: target.path,
            launchArguments: UILanguage.launchArguments(for: UILanguage.stored())
        )
        relaunch.standardInput = FileHandle.nullDevice
        relaunch.standardOutput = FileHandle.nullDevice
        relaunch.standardError = FileHandle.nullDevice
        // 先释放单实例锁再启动新版，避免新版启动时撞到旧进程持有的 manager.lock。
        try ManagerGUI.withLockReleasedForRelaunch(workspace: workspace) {
            try relaunch.run()
            relaunch.waitUntilExit()
            guard relaunch.terminationStatus == 0 else {
                throw InstallError.commandFailed("sh", L10n.text("退出码 %lld", Int(relaunch.terminationStatus)))
            }
        }
        ManagerGUI.terminateForRelaunch()
    }

    /// 构造重启脚本参数：忽略 HUP 并在后台等待旧进程退出（最多 5 秒）后再拉起新版，避免新旧实例同框；
    /// 保留 `-n` 以便浏览器 Runner 仍在运行时也能拉起新的管理器进程，并在设置了 `SAFARIER_HOME` 或界面语言时一并透传。
    static func relaunchShellArguments(
        targetPath: String,
        oldPID: Int32 = getpid(),
        safarierHome: String? = ProcessInfo.processInfo.environment["SAFARIER_HOME"],
        launchArguments: [String] = []
    ) -> [String] {
        let normalizedHome = safarierHome?.isEmpty == false ? safarierHome! : ""
        let script = """
        trap '' HUP; (target=$1; pid=$2; home=$3; shift 3; i=0; while [ $i -lt 50 ] && kill -0 "$pid" 2>/dev/null; do sleep 0.1; i=$((i + 1)); done; if [ -n "$home" ]; then if [ $# -gt 0 ]; then /usr/bin/open -n --env "SAFARIER_HOME=$home" "$target" --args "$@"; else /usr/bin/open -n --env "SAFARIER_HOME=$home" "$target"; fi; else if [ $# -gt 0 ]; then /usr/bin/open -n "$target" --args "$@"; else /usr/bin/open -n "$target"; fi; fi) </dev/null >/dev/null 2>&1 &
        """
        return ["-c", script, "sh", targetPath, String(oldPID), normalizedHome] + launchArguments
    }

    private static func download(_ url: URL, session: URLSession) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 120)
        request.setValue("Safarier/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 { throw InstallError.downloadFailed(http.statusCode) }
        return data
    }

    /// 在后台线程跑系统工具，非 0 退出就把 stderr 带进错误里。
    private static func run(_ tool: String, _ arguments: [String]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global().async {
                let process = Process()
                let stderr = Pipe()
                process.executableURL = URL(fileURLWithPath: tool)
                process.arguments = arguments
                process.standardOutput = FileHandle.nullDevice
                process.standardError = stderr
                do {
                    try process.run()
                    let output = stderr.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    if process.terminationStatus == 0 {
                        continuation.resume()
                    } else {
                        let detail = String(data: output, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        continuation.resume(throwing: InstallError.commandFailed((tool as NSString).lastPathComponent, detail.isEmpty ? L10n.text("退出码 %lld", Int(process.terminationStatus)) : detail))
                    }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
