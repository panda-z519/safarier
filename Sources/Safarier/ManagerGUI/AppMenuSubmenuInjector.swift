import AppKit
import SafarierCore

/// 统一的 App 菜单二级子菜单注入器：
/// SwiftUI 的 `Commands` 会将嵌套在 `.appInfo` 中的 `Menu` 摊平，且在状态变化时重建主菜单；
/// 除在首次注册与启动阶段主动幂等注入（含主菜单延迟就绪时的主队列异步重试）外，
/// 还集中维护唯一的通知观察者兜底，避免多个控制器各自扫描主菜单，也避免纯后台冷启动缺少事件流时漏注。
@MainActor
final class AppMenuSubmenuInjector {
    enum InsertionAnchor {
        case afterItemTitle(String)
        case beforeServices
    }

    struct Entry {
        let id: String
        let title: String
        let anchor: InsertionAnchor
        let autoenablesItems: Bool
        weak var delegate: NSMenuDelegate?
    }

    struct Environment {
        var appMenu: @MainActor () -> NSMenu?
        var servicesMenu: @MainActor () -> NSMenu?
        var notificationCenter: NotificationCenter
        var retryDelays: [TimeInterval]
        var scheduleRetry: @MainActor (_ delay: TimeInterval, _ action: @escaping @MainActor () -> Void) -> Void

        static let defaultRetryDelays: [TimeInterval] = [0, 0.02, 0.05, 0.1, 0.25, 0.5, 1.0]

        static let live = Environment(
            appMenu: { NSApp?.mainMenu?.items.first?.submenu },
            servicesMenu: { NSApp?.servicesMenu },
            notificationCenter: .default,
            retryDelays: defaultRetryDelays,
            scheduleRetry: { delay, action in
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    MainActor.assumeIsolated { action() }
                }
            }
        )
    }

    private final class InjectedItemMarker: NSObject {
        let id: String
        init(id: String) { self.id = id }
    }

    static let shared = AppMenuSubmenuInjector()

    private let environment: Environment
    private var entries: [Entry] = []
    private var installedItems: [String: NSMenuItem] = [:]
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
    private var isInstalling = false
    private var retryGeneration: UInt64 = 0
    private var isRetryScheduled = false

    init(environment: Environment = .live) {
        self.environment = environment
    }

    deinit {
        for observer in observers {
            environment.notificationCenter.removeObserver(observer)
        }
    }

    func register(_ entry: Entry) {
        if let index = entries.firstIndex(where: { $0.id == entry.id }) {
            entries[index] = entry
            // 覆盖同 id 注册时移除旧菜单项，确保新 title / anchor / delegate 立即生效。
            if let oldItem = installedItems.removeValue(forKey: entry.id) {
                oldItem.menu?.removeItem(oldItem)
            }
            if let appMenu = environment.appMenu() {
                for existing in appMenu.items where (existing.representedObject as? InjectedItemMarker)?.id == entry.id {
                    appMenu.removeItem(existing)
                }
            }
        } else {
            entries.append(entry)
        }
        install()
    }

    /// 首次注册或应用启动/主菜单就绪时调用：绑定兜底通知观察者并立即主动幂等注入；
    /// 若此时主菜单尚未就绪，则按主队列退避计划异步重试直至落地，不依赖用户先触发窗口或键盘事件。
    func install() {
        installObserversIfNeeded()
        if ensureAllInstalled() {
            cancelPendingRetries()
        } else if !entries.isEmpty {
            scheduleRetriesIfNeeded()
        }
    }

    private func installObserversIfNeeded() {
        guard observers.isEmpty else { return }
        let center = environment.notificationCenter
        let didUpdate = center.addObserver(
            forName: NSApplication.didUpdateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.ensureAllInstalled() {
                    self.cancelPendingRetries()
                }
            }
        }
        let didBeginTracking = center.addObserver(
            forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.ensureAllInstalled() {
                    self.cancelPendingRetries()
                }
            }
        }
        observers = [didUpdate, didBeginTracking]
    }

    private func scheduleRetriesIfNeeded() {
        guard !isRetryScheduled, !environment.retryDelays.isEmpty else { return }
        isRetryScheduled = true
        retryGeneration &+= 1
        let generation = retryGeneration
        scheduleRetryStep(at: 0, generation: generation)
    }

    private func scheduleRetryStep(at index: Int, generation: UInt64) {
        guard index < environment.retryDelays.count else {
            if retryGeneration == generation {
                isRetryScheduled = false
            }
            return
        }
        let delay = environment.retryDelays[index]
        environment.scheduleRetry(delay) { [weak self] in
            guard let self, self.retryGeneration == generation else { return }
            if self.ensureAllInstalled() {
                self.cancelPendingRetries()
            } else {
                self.scheduleRetryStep(at: index + 1, generation: generation)
            }
        }
    }

    private func cancelPendingRetries() {
        retryGeneration &+= 1
        isRetryScheduled = false
    }

    @discardableResult
    func ensureAllInstalled() -> Bool {
        guard !entries.isEmpty else { return true }
        guard let appMenu = environment.appMenu(), !appMenu.items.isEmpty else { return false }
        ensureAllInstalled(in: appMenu, servicesMenu: environment.servicesMenu())
        return true
    }

    /// 供运行时与单元测试共用：将所有已注册的二级菜单按锚点幂等注入指定 `appMenu`。
    func ensureAllInstalled(in appMenu: NSMenu, servicesMenu: NSMenu?) {
        guard !isInstalling else { return }
        isInstalling = true
        defer { isInstalling = false }

        for entry in entries {
            if let existing = installedItems[entry.id],
               existing.menu === appMenu,
               appMenu.items.contains(where: { $0 === existing }) {
                continue
            }
            if let existing = appMenu.items.first(where: { ($0.representedObject as? InjectedItemMarker)?.id == entry.id }) {
                installedItems[entry.id] = existing
                continue
            }
            let item = NSMenuItem(title: entry.title, action: nil, keyEquivalent: "")
            item.representedObject = InjectedItemMarker(id: entry.id)
            let submenu = NSMenu(title: entry.title)
            submenu.autoenablesItems = entry.autoenablesItems
            submenu.delegate = entry.delegate
            item.submenu = submenu
            let index = Self.insertionIndex(for: entry.anchor, in: appMenu, servicesMenu: servicesMenu)
            appMenu.insertItem(item, at: index)
            installedItems[entry.id] = item
        }
    }

    static func insertionIndex(for anchor: InsertionAnchor, in appMenu: NSMenu, servicesMenu: NSMenu?) -> Int {
        switch anchor {
        case .afterItemTitle(let title):
            if let match = appMenu.items.firstIndex(where: { $0.title == title }) {
                return match + 1
            }
            return beforeServicesIndex(in: appMenu, servicesMenu: servicesMenu)
        case .beforeServices:
            return beforeServicesIndex(in: appMenu, servicesMenu: servicesMenu)
        }
    }

    private static func beforeServicesIndex(in appMenu: NSMenu, servicesMenu: NSMenu?) -> Int {
        // 优先通过系统 servicesMenu 引用精准定位（兼容中文“服务”及所有系统语言），找不到再兜底英文标题。
        if let servicesMenu,
           let index = appMenu.items.firstIndex(where: { $0.submenu === servicesMenu }) {
            return max(0, index - 1)
        }
        let index = appMenu.items.firstIndex { $0.submenu?.title == "Services" || $0.title == "Services" } ?? appMenu.items.count
        return max(0, index - 1)
    }
}
