import AppKit
import Foundation
import SafarierCore

/// 管理器界面语言。macOS 只在进程启动时解析 Bundle 本地化，所以选了语言就带 `-AppleLanguages`
/// 重新启动自己；进程语言已经对得上时不再重启，避免启动循环。
/// 浏览器窗口的语言仍由各自环境的「区域与语言」决定，这里只影响管理器本身。
enum UILanguage {
    static let defaultsKey = "SafarierUILanguage"

    struct Language: Identifiable, Hashable {
        let id: String

        /// 语言自称，和系统设置里显示的一致。
        var title: String { UILanguage.title(for: id) }
    }

    /// 实际带 `Localizable.strings` 的语言；新增 .lproj 后菜单自动出现，不用改代码。
    static func available(in bundle: Bundle = .main) -> [Language] {
        let codes = Set(bundle.localizations)
            .filter { $0 != "Base" }
            .filter { bundle.path(forResource: "Localizable", ofType: "strings", inDirectory: nil, forLocalization: $0) != nil }
        return codes
            .sorted { title(for: $0).localizedStandardCompare(title(for: $1)) == .orderedAscending }
            .map(Language.init(id:))
    }

    static func title(for identifier: String) -> String {
        Locale(identifier: identifier).localizedString(forIdentifier: identifier) ?? identifier
    }

    static func stored(in defaults: UserDefaults = .standard) -> String? {
        guard let raw = defaults.string(forKey: defaultsKey), !raw.isEmpty else { return nil }
        return raw
    }

    /// 保存的选择里实际可用的语言；没存过或该语言已不再随 App 提供时返回 nil（跟随系统）。
    static func effective(in defaults: UserDefaults = .standard, bundle: Bundle = .main) -> String? {
        UILanguageLaunchPolicy.effectiveLanguage(stored: stored(in: defaults), shipped: available(in: bundle).map(\.id))
    }

    /// 当前进程实际生效的本地化标识（`L10n` 与 SwiftUI 均按它查表）。
    private static var active: String? { Bundle.main.preferredLocalizations.first }

    private static var requested: String? {
        UILanguageLaunchPolicy.requestedLanguage(in: ProcessInfo.processInfo.arguments)
    }

    @MainActor
    static func select(_ identifier: String?, in defaults: UserDefaults = .standard) {
        if let identifier {
            defaults.set(identifier, forKey: defaultsKey)
        } else {
            defaults.removeObject(forKey: defaultsKey)
        }
        // 菜单还在跟踪时不能立刻退出：等这次点击处理完再拉新实例。
        // 连续快速点击不同语言只会合并成一次重启；重启后若用户又改了选择，新实例会在启动期继续跟进。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            MainActor.assumeIsolated { relaunchFromMenu() }
        }
    }

    // MARK: - 重启握手记录

    private static let attemptLanguageKey = "SafarierUILanguageRelaunchLanguage"
    private static let attemptDateKey = "SafarierUILanguageRelaunchDate"
    private static let attemptCountKey = "SafarierUILanguageRelaunchCount"
    private static let revokedKey = "SafarierRevokedUILanguageRelaunches"
    /// 可能同时有多条待撤回实例，保留最近 8 条即可避免无限增长。
    private static let maximumRevoked = 8

    static let relaunchIDKey = "SAFARIER_RELAUNCH_ID"

    /// 标识本进程是为了替换另一管理器而拉起的；首次读取后立即从环境变量移出，避免子浏览器进程继承。
    static let relaunchID: String? = {
        let id = ProcessInfo.processInfo.environment[relaunchIDKey]
        unsetenv(relaunchIDKey)
        return id
    }()

    private static let instanceKey = "SafarierUILanguageRelaunchInstance"

    /// 新实例启动伊始即登记自己的 PID：若新实例早期卡死，LaunchServices 可能永远不会回调其 PID。
    static func announceInstance(_ id: String? = relaunchID, pid: Int32 = getpid(), in defaults: UserDefaults = .standard) {
        guard let id else { return }
        defaults.set("\(id) \(pid)", forKey: instanceKey)
        defaults.synchronize()
    }

    static func announcedInstance(
        _ id: String,
        excluding ownPID: Int32 = getpid(),
        in defaults: UserDefaults = .standard
    ) -> Int32? {
        defaults.synchronize()
        let parts = (defaults.string(forKey: instanceKey) ?? "").split(separator: " ")
        guard parts.count == 2, parts[0] == id, let pid = Int32(parts[1]), pid != ownPID else { return nil }
        return pid
    }

    static func revokeRelaunch(_ id: String, in defaults: UserDefaults = .standard) {
        let others = (defaults.stringArray(forKey: revokedKey) ?? []).filter { $0 != id }
        defaults.set(Array((others + [id]).suffix(maximumRevoked)), forKey: revokedKey)
        defaults.synchronize()
    }

    /// 发起本次重启的旧管理器已退出，当前新实例应自行退出。
    static func isRevoked(_ id: String? = relaunchID, in defaults: UserDefaults = .standard) -> Bool {
        guard let id else { return false }
        defaults.synchronize()
        return defaults.stringArray(forKey: revokedKey)?.contains(id) == true
    }

    static func lastAttempt(in defaults: UserDefaults = .standard) -> UILanguageLaunchPolicy.Attempt? {
        guard let language = defaults.string(forKey: attemptLanguageKey),
              let date = defaults.object(forKey: attemptDateKey) as? Date else { return nil }
        return .init(language: language, date: date, count: max(1, defaults.integer(forKey: attemptCountKey)))
    }

    static func recordAttempt(_ attempt: UILanguageLaunchPolicy.Attempt?, in defaults: UserDefaults = .standard) {
        if let attempt {
            defaults.set(attempt.language, forKey: attemptLanguageKey)
            defaults.set(attempt.date, forKey: attemptDateKey)
            defaults.set(attempt.count, forKey: attemptCountKey)
        } else {
            defaults.removeObject(forKey: attemptLanguageKey)
            defaults.removeObject(forKey: attemptDateKey)
            defaults.removeObject(forKey: attemptCountKey)
        }
        // 另一进程会在数毫秒内读取该记录，而当前进程可能紧接着退出。
        defaults.synchronize()
    }

    /// 重启时要带的参数；跟随系统时不带 `-AppleLanguages`。
    static func launchArguments(for identifier: String?) -> [String] {
        guard let identifier else { return [] }
        return ["-AppleLanguages", "(\(identifier))"]
    }

    /// 启动时套用保存的选择：在持有管理器锁之后、建窗口之前调用。
    /// 返回 `false` 表示新实例已完成就绪接管、当前进程应立即退出；返回 `true` 表示当前进程继续持有锁并启动界面。
    /// 裸可执行文件（`scripts/dev.sh`）没法重新拉起自己，保存后继续运行。
    @MainActor
    static func applyAtLaunch(workspace: SafarierWorkspace) -> Bool {
        let decision = UILanguageLaunchPolicy.decision(
            stored: stored(),
            shipped: available().map(\.id),
            active: active,
            requested: requested,
            lastAttempt: lastAttempt(),
            now: Date()
        )
        guard case .relaunch(let language) = decision else {
            if lastAttempt() != nil { recordAttempt(nil) }
            return true
        }
        guard let relauncher = makeRelauncher(workspace: workspace) else { return true }
        // 启动期接力替换自身时沿用上一段 relaunchID，保证原旧管理器的撤回信号可贯穿接力链。
        relauncher.begin(language: language, inheritedRelaunchID: relaunchID)
        while true {
            switch relauncher.poll() {
            case .waiting:
                let next = Date().addingTimeInterval(pollInterval)
                RunLoop.main.run(until: next)
                // RunLoop 当前无待等事件时会立即返回，补一段短休眠避免空转。
                Thread.sleep(until: next)
            case .handedOver:
                return false
            case .failed:
                // 弹窗需要运行中的事件循环，而此刻 App 尚未进入主循环。
                observeOnce(forName: NSApplication.didFinishLaunchingNotification) {
                    // 延迟半秒，避免阻塞主窗口初始绘制与就绪上报。
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        MainActor.assumeIsolated { showRelaunchFailure() }
                    }
                }
                return true
            }
        }
    }

    /// 注册一次性主线程通知观察者，首次触发后立即注销，避免常驻泄漏或被重复触发。
    @MainActor
    static func observeOnce(
        forName name: Notification.Name,
        in center: NotificationCenter = .default,
        perform action: @escaping @MainActor () -> Void
    ) {
        final class TokenBox: @unchecked Sendable {
            var token: NSObjectProtocol?
        }
        let box = TokenBox()
        box.token = center.addObserver(forName: name, object: nil, queue: .main) { _ in
            guard let token = box.token else { return }
            box.token = nil
            center.removeObserver(token)
            MainActor.assumeIsolated { action() }
        }
    }

    private static let pollInterval: TimeInterval = 0.05

    /// 进程存活期间持有，用于追踪菜单触发的重启交接是否正在进行。
    @MainActor private static var menuRelauncher: UILanguageRelauncher?

    @MainActor
    static func cancelPendingRelaunch() { menuRelauncher?.cancel() }

    @MainActor
    private static func makeRelauncher(workspace: SafarierWorkspace) -> UILanguageRelauncher? {
        let bundle = Bundle.main.bundleURL
        guard bundle.pathExtension == "app" else {
            FileHandle.standardError.write(Data("语言设置已保存，打包成 .app 后重新启动生效\n".utf8))
            return nil
        }
        return UILanguageRelauncher(environment: UILanguageRelauncher.liveEnvironment(workspace: workspace, bundle: bundle))
    }

    @MainActor
    private static func relaunchFromMenu() {
        let wanted = effective()
        guard menuRelauncher?.isBusy != true,
              UILanguageLaunchPolicy.needsRelaunch(wanted: wanted, active: active, requested: requested),
              let workspace = ManagerApp.workspace else { return }
        if menuRelauncher == nil { menuRelauncher = makeRelauncher(workspace: workspace) }
        guard let relauncher = menuRelauncher else { return }
        relauncher.begin(language: wanted)
        waitForHandover(relauncher, language: wanted)
    }

    @MainActor
    private static func waitForHandover(_ relauncher: UILanguageRelauncher, language: String?) {
        switch relauncher.poll() {
        case .waiting:
            DispatchQueue.main.asyncAfter(deadline: .now() + pollInterval) {
                MainActor.assumeIsolated { waitForHandover(relauncher, language: language) }
            }
        case .handedOver:
            // 先摘除嵌套 sheet/模态窗并解除模态拦截，避免旧实例残留导致双开管理器。
            ManagerGUI.terminateForRelaunch()
        case .failed:
            if relauncher.choiceChanged(since: language) {
                relaunchFromMenu()
            } else {
                showRelaunchFailure()
            }
        }
    }

    @MainActor
    private static func showRelaunchFailure() {
        let alert = NSAlert()
        alert.messageText = L10n.text("无法重新启动 Safarier")
        alert.informativeText = L10n.text("语言设置已保存，下次启动时生效。")
        alert.addButton(withTitle: L10n.text("好"))
        alert.runModal()
    }
}

/// App 菜单里的「语言」二级菜单，委托给公共 `AppMenuSubmenuInjector` 挂载；
/// 条目在菜单打开时按实际安装的 .lproj 重建，新增语言不用改代码。
@MainActor
final class LanguageMenuController: NSObject, NSMenuDelegate {
    static let shared = LanguageMenuController()

    func install() {
        AppMenuSubmenuInjector.shared.register(
            AppMenuSubmenuInjector.Entry(
                id: "language",
                title: L10n.text("语言"),
                anchor: .beforeServices,
                autoenablesItems: true,
                delegate: self
            )
        )
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        // 已下架的语言不在可选菜单中，按跟随系统勾选。
        rebuild(menu, languages: UILanguage.available(), selected: UILanguage.effective())
    }

    /// 菜单条目由语言表和当前选择决定；测试直接调它，不依赖运行中的 NSApp。
    static func makeSubmenu(languages: [UILanguage.Language], selected: String?) -> NSMenu {
        let menu = NSMenu(title: L10n.text("语言"))
        shared.rebuild(menu, languages: languages, selected: selected)
        return menu
    }

    private func rebuild(_ menu: NSMenu, languages: [UILanguage.Language], selected: String?) {
        menu.removeAllItems()
        let system = NSMenuItem(title: L10n.text("跟随系统"), action: #selector(choose(_:)), keyEquivalent: "")
        system.target = self
        system.representedObject = nil
        system.state = selected == nil ? .on : .off
        menu.addItem(system)
        guard !languages.isEmpty else { return }
        menu.addItem(.separator())
        for language in languages {
            let item = NSMenuItem(title: language.title, action: #selector(choose(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = language.id
            item.state = selected == language.id ? .on : .off
            menu.addItem(item)
        }
    }

    @objc private func choose(_ sender: NSMenuItem) {
        UILanguage.select(sender.representedObject as? String)
    }
}
