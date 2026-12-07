import AppKit
import XCTest
import SafarierCore
@testable import Safarier

@MainActor
final class ManagerSkinAndNavigationTests: XCTestCase {
    private func makeModel() throws -> (ManagerModel, SafarierWorkspace) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("safarier-skin-nav-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let workspace = SafarierWorkspace(root: dir)
        let model = ManagerModel(workspace: workspace)
        return (model, workspace)
    }

    func testSidebarStyleAndColorThemePersistIndependently() {
        // 侧边栏风格默认回退与形态映射
        XCTAssertEqual(ManagerSidebarStyle.defaultStyle, .upstream)
        XCTAssertEqual(ManagerSidebarStyle.resolve(nil), .upstream)
        XCTAssertEqual(ManagerSidebarStyle.resolve("unknown-style"), .upstream)
        XCTAssertEqual(ManagerSidebarStyle.upstream.avatarStyle, .gradientSquare)
        XCTAssertEqual(ManagerSidebarStyle.pills.avatarStyle, .solidRounded)
        XCTAssertEqual(ManagerSidebarStyle.drawer.avatarStyle, .softCircle)
        XCTAssertEqual(ManagerSidebarStyle.compact.avatarStyle, .monochromeBadge)
        XCTAssertLessThan(ManagerSidebarStyle.compact.rowVerticalPadding, ManagerSidebarStyle.upstream.rowVerticalPadding)

        // 外观模式经典三档、旧主题键平滑迁移、AppKit 窗口外观映射与系统色板契约
        XCTAssertEqual(ManagerColorTheme.allCases, [.system, .light, .dark])
        XCTAssertEqual(ManagerColorTheme.defaultTheme, .system)
        XCTAssertEqual(ManagerColorTheme.resolve(nil), .system)
        XCTAssertEqual(ManagerColorTheme.resolve("unknown-theme"), .system)
        XCTAssertEqual(ManagerColorTheme.resolve("appleBlue"), .light)
        XCTAssertEqual(ManagerColorTheme.resolve("warmPaper"), .light)
        XCTAssertEqual(ManagerColorTheme.resolve("darkConsole"), .dark)
        XCTAssertNil(ManagerColorTheme.system.appearanceName)
        XCTAssertNil(ManagerColorTheme.system.nsAppearance)
        XCTAssertNil(ManagerColorTheme.system.accentColor)
        XCTAssertEqual(ManagerColorTheme.light.appearanceName, .aqua)
        XCTAssertEqual(ManagerColorTheme.light.nsAppearance?.name, .aqua)
        XCTAssertEqual(ManagerColorTheme.dark.appearanceName, .darkAqua)
        XCTAssertEqual(ManagerColorTheme.dark.nsAppearance?.name, .darkAqua)
        XCTAssertTrue(ManagerColorTheme.system.palette(for: .light, active: true).usesSystemChrome)
        XCTAssertTrue(ManagerColorTheme.light.palette(for: .light, active: true).usesSystemChrome)
        XCTAssertTrue(ManagerColorTheme.dark.palette(for: .dark, active: true).usesSystemChrome)

        // 两个偏好键独立读写、互不覆盖
        XCTAssertNotEqual(ManagerSidebarStyle.defaultsKey, ManagerColorTheme.defaultsKey)

        let suiteName = "safarier.appearance.test.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("无法创建隔离的 UserDefaults")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(ManagerSidebarStyle.load(from: defaults), .upstream)
        XCTAssertEqual(ManagerColorTheme.load(from: defaults), .system)

        ManagerSidebarStyle.save(.drawer, to: defaults)
        XCTAssertEqual(ManagerSidebarStyle.load(from: defaults), .drawer)
        XCTAssertEqual(ManagerColorTheme.load(from: defaults), .system)

        ManagerColorTheme.save(.dark, to: defaults)
        XCTAssertEqual(ManagerSidebarStyle.load(from: defaults), .drawer)
        XCTAssertEqual(ManagerColorTheme.load(from: defaults), .dark)

        ManagerSidebarStyle.save(.compact, to: defaults)
        ManagerColorTheme.save(.light, to: defaults)
        XCTAssertEqual(ManagerSidebarStyle.load(from: defaults), .compact)
        XCTAssertEqual(ManagerColorTheme.load(from: defaults), .light)
    }

    func testToggleNetworkResourcesSwitchesAndRestoresLastProfile() throws {
        let (model, workspace) = try makeModel()
        let p1 = Profile(name: "个人 Muse", mode: .persistent)
        let p2 = Profile(name: "Google", mode: .persistent)
        try workspace.profiles.insert(p1)
        try workspace.profiles.insert(p2)
        model.reload()

        model.selection = .profile(p2.id)
        XCTAssertFalse(model.isViewingNetworkResources)

        // 空代理/订阅时打开独立工作台进入 .networkResources
        model.toggleNetworkResources()
        XCTAssertTrue(model.isViewingNetworkResources)
        XCTAssertEqual(model.selection, .networkResources)

        // 再次点击恢复上次选中的环境 p2
        model.toggleNetworkResources()
        XCTAssertFalse(model.isViewingNetworkResources)
        XCTAssertEqual(model.selection, .profile(p2.id))

        // 存在独立代理时，打开工作台直接定位到首个代理
        let proxy = ProxySettings(name: "测试代理", kind: .socks5, host: "192.0.2.10", port: 1080)
        try workspace.insertProxy(proxy)
        model.reload()

        model.openNetworkResources()
        XCTAssertTrue(model.isViewingNetworkResources)
        XCTAssertEqual(model.selection, .proxy(proxy.id))

        // 再点切回环境 p2
        model.toggleNetworkResources()
        XCTAssertEqual(model.selection, .profile(p2.id))
    }

    func testNetworkResourcesAllowsSwitchingToEmptyProxiesTabEvenWhenSubscriptionsExist() {
        let subID = UUID()
        let proxyID = UUID()
        // 选中具体订阅/代理时，分页忠实跟随选中项类型
        XCTAssertEqual(NetworkResourcesView.resolvedTab(selection: .subscription(subID), emptyTab: .proxies), .subscriptions)
        XCTAssertEqual(NetworkResourcesView.resolvedTab(selection: .proxy(proxyID), emptyTab: .subscriptions), .proxies)
        // 用户手动切到空的「独立代理」页（selection 变为 .networkResources）时，不得被弹回 .subscriptions
        XCTAssertEqual(NetworkResourcesView.resolvedTab(selection: .networkResources, emptyTab: .proxies), .proxies)
        XCTAssertEqual(NetworkResourcesView.resolvedTab(selection: .networkResources, emptyTab: .subscriptions), .subscriptions)
    }

    func testSidebarKeyboardSteppingFollowsVisibleGroupOrderPillsFilterAndSearch() throws {
        let (model, workspace) = try makeModel()
        let p1 = Profile(name: "个人 Muse", mode: .persistent)
        let p2 = Profile(name: "弟 Muse", mode: .persistent)
        let p3 = Profile(name: "Google 主号", mode: .persistent)
        try workspace.profiles.insert(p1)
        try workspace.profiles.insert(p2)
        try workspace.profiles.insert(p3)
        model.reload()

        let gMuse = try model.createGroup(name: "Muse", color: .blue, assigningProfileID: p1.id)
        model.moveProfile(p2.id, toGroup: gMuse.id)

        // 默认展开：Muse(p1, p2) 后接未分组(p3)
        XCTAssertEqual(model.visibleProfileIDs(), [p1.id, p2.id, p3.id])
        model.selection = .profile(p1.id)
        model.stepSelectProfile(direction: 1)
        XCTAssertEqual(model.selection, .profile(p2.id))
        model.stepSelectProfile(direction: 1)
        XCTAssertEqual(model.selection, .profile(p3.id))
        // 到底不越界
        model.stepSelectProfile(direction: 1)
        XCTAssertEqual(model.selection, .profile(p3.id))
        model.stepSelectProfile(direction: -1)
        XCTAssertEqual(model.selection, .profile(p2.id))

        // 折叠 Muse 分组后，分组视图跳过已折叠成员；搜索自动命中折叠组
        model.toggleGroupCollapsed(gMuse.id.uuidString)
        XCTAssertEqual(model.visibleProfileIDs(), [p3.id])
        XCTAssertEqual(model.visibleProfileIDs(matching: "muse"), [p1.id, p2.id])

        // 「分组胶囊」风格下：按当前胶囊筛选顺序导航，不受其他风格的折叠状态干扰
        XCTAssertEqual(model.visibleProfileIDs(sidebarStyle: .pills, groupFilter: .all), [p1.id, p3.id, p2.id])
        XCTAssertEqual(model.visibleProfileIDs(sidebarStyle: .pills, groupFilter: .group(gMuse.id)), [p1.id, p2.id])
        XCTAssertEqual(model.visibleProfileIDs(sidebarStyle: .pills, groupFilter: .ungrouped), [p3.id])

        // 在 Muse 胶囊中按 ↓ 停留在 Muse 组末尾，不会越界跳进未显示的 Google 主号
        model.selection = .profile(p1.id)
        model.stepSelectProfile(direction: 1, sidebarStyle: .pills, groupFilter: .group(gMuse.id))
        XCTAssertEqual(model.selection, .profile(p2.id))
        model.stepSelectProfile(direction: 1, sidebarStyle: .pills, groupFilter: .group(gMuse.id))
        XCTAssertEqual(model.selection, .profile(p2.id))
    }
}
