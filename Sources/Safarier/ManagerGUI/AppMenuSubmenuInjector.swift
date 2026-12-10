import AppKit
import SafarierCore

/// 统一的 App 菜单二级子菜单注入器：
/// SwiftUI 的 `Commands` 会将嵌套在 `.appInfo` 中的 `Menu` 摊平，且在状态变化时重建主菜单；
/// 这里只注册**唯一一个** `NSApplication.didUpdateNotification` 观察者，集中维护「语言」「更新通道」等原生二级菜单，避免多个控制器各自扫描主菜单。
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

    static let shared = AppMenuSubmenuInjector()

    private var entries: [Entry] = []
    private var installedItems: [String: NSMenuItem] = [:]
    nonisolated(unsafe) private var observer: NSObjectProtocol?

    deinit {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func register(_ entry: Entry) {
        if let index = entries.firstIndex(where: { $0.id == entry.id }) {
            entries[index] = entry
            // 覆盖同 id 注册时移除旧菜单项，确保新 title / anchor / delegate 立即生效。
            if let oldItem = installedItems.removeValue(forKey: entry.id) {
                oldItem.menu?.removeItem(oldItem)
            }
        } else {
            entries.append(entry)
        }
        ensureAllInstalled()
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didUpdateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.ensureAllInstalled() }
        }
    }

    private func ensureAllInstalled() {
        guard let appMenu = NSApp?.mainMenu?.items.first?.submenu else { return }
        ensureAllInstalled(in: appMenu, servicesMenu: NSApp?.servicesMenu)
    }

    /// 供运行时与单元测试共用：将所有已注册的二级菜单按锚点幂等注入指定 `appMenu`。
    func ensureAllInstalled(in appMenu: NSMenu, servicesMenu: NSMenu?) {
        for entry in entries {
            if let existing = installedItems[entry.id],
               existing.menu === appMenu,
               appMenu.items.contains(where: { $0 === existing }) {
                continue
            }
            let item = NSMenuItem(title: entry.title, action: nil, keyEquivalent: "")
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
