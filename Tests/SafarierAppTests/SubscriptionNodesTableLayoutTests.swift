import XCTest
import SwiftUI
import AppKit
@testable import SafarierCore
import SafarierNetwork
@testable import Safarier

@MainActor
final class SubscriptionNodesTableLayoutTests: XCTestCase {
    private var root: URL!
    private var workspace: SafarierWorkspace!

    override func setUpWithError() throws {
        _ = NSApplication.shared
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        workspace = SafarierWorkspace(root: root)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func findTableView(in root: NSView) -> NSTableView? {
        if let table = root as? NSTableView { return table }
        for subview in root.subviews {
            if let found = findTableView(in: subview) { return found }
        }
        return nil
    }

    private func pumpRunLoop(_ milliseconds: Int = 120) {
        RunLoop.main.run(until: Date().addingTimeInterval(Double(milliseconds) / 1000.0))
    }

    private func makeNetworkSnapshot(hasActiveTunnel: Bool) -> NetworkStateSnapshot {
        let wifi = NetworkServiceState(
            id: "svc-wifi",
            interfaceName: "en0",
            displayName: "Wi-Fi",
            kind: .wifi,
            ipv4Addresses: ["192.168.1.20"]
        )
        return NetworkStateSnapshot(
            primaryInterface: hasActiveTunnel ? "utun4" : "en0",
            primaryServiceID: hasActiveTunnel ? "svc-tun" : "svc-wifi",
            serviceOrder: [wifi.id],
            services: [wifi],
            hasActiveTunnel: hasActiveTunnel,
            hasActiveSystemProxy: false
        )
    }

    private struct GeometrySnapshot {
        let label: String
        let visibleRowRects: [CGRect]
        let allRowHeights: [Int]
        let colWidths: [Int]
        let tableWidth: Int
        let scrollOriginX: Int
    }

    private func capture(_ tableView: NSTableView, label: String) -> GeometrySnapshot {
        tableView.layoutSubtreeIfNeeded()
        let visibleRange = tableView.rows(in: tableView.visibleRect)
        let visibleIndices = visibleRange.location..<(visibleRange.location + visibleRange.length)
        let visibleRects = visibleIndices.map { tableView.rect(ofRow: $0) }
        let allHeights = (0..<tableView.numberOfRows).map { Int(tableView.rect(ofRow: $0).height.rounded()) }
        let cols = tableView.tableColumns.map { Int($0.width.rounded()) }
        let scrollX = Int((tableView.enclosingScrollView?.contentView.bounds.origin.x ?? 0).rounded())
        let tableW = Int(tableView.frame.width.rounded())
        return GeometrySnapshot(
            label: label,
            visibleRowRects: visibleRects,
            allRowHeights: allHeights,
            colWidths: cols,
            tableWidth: tableW,
            scrollOriginX: scrollX
        )
    }

    /// 窄窗口且存在长绑定环境名、多环境菜单与长前置代理名时，测速与排序重排期间行高、行宽、列宽与水平滚动位置必须全部保持稳定。
    func testRowHeightAndColumnWidthsStayStableDuringLatencyReordering() async throws {
        let nodes = [
            SubscriptionNode(name: "US-Edge-01", type: .vless, server: "198.51.100.11", serverPort: 443, uuid: UUID().uuidString, tls: true, transport: "ws"),
            SubscriptionNode(name: "US-Edge-02", type: .vless, server: "198.51.100.12", serverPort: 443, uuid: UUID().uuidString, tls: true, transport: "ws"),
            SubscriptionNode(name: "US-Edge-03", type: .vless, server: "198.51.100.13", serverPort: 443, uuid: UUID().uuidString, tls: true, transport: "ws"),
            SubscriptionNode(name: "US-Edge-04", type: .vless, server: "node-04.example.com", serverPort: 443, uuid: UUID().uuidString, tls: true, transport: "ws"),
            SubscriptionNode(name: "US-Edge-05", type: .vless, server: "198.51.100.15", serverPort: 443, uuid: UUID().uuidString, tls: true, transport: "ws"),
        ]
        let subscription = Subscription(
            name: "Example VPS",
            url: URL(string: "https://example.com/my-sub")!,
            nodes: nodes
        )
        try workspace.subscriptions.insert(subscription)

        var profile = Profile(name: "Workspace-long-profile-name@example.test", mode: .persistent)
        profile.subscriptionID = subscription.id
        profile.nodeName = nodes[0].name
        try workspace.profiles.insert(profile)

        for idx in 1...9 {
            var p = Profile(name: "Env-\(idx)", mode: .persistent)
            p.subscriptionID = subscription.id
            p.nodeName = nodes[3].name
            try workspace.profiles.insert(p)
        }

        var upstreamProxy = ProxySettings(name: "Upstream-very-long-proxy-name@example.org", kind: .httpConnect, host: "127.0.0.1", port: 8080)
        upstreamProxy.upstream = .node(subscriptionID: subscription.id, name: nodes[4].name)
        try workspace.proxies.insert(upstreamProxy)

        let snapshot = makeNetworkSnapshot(hasActiveTunnel: false)
        let model = ManagerModel(
            workspace: workspace,
            credentials: InMemoryCredentialStore(),
            localNetworkSnapshotProvider: { snapshot },
            syncInitialLocalNetworkSnapshot: true
        )
        let host = NSHostingView(
            rootView: ManagerAppearanceProvider(sidebarStyle: .upstream, colorTheme: .system) {
                SubscriptionDetailView(model: model, subscription: subscription)
            }
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 780, height: 560),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        TestWindowPresentation.present(window, makeKey: false)
        defer {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }

        pumpRunLoop(250)
        guard let tableView = findTableView(in: host) else {
            XCTFail("未找到底层 NSTableView")
            return
        }

        // 水平滚动至右侧以覆盖窄窗口露出「绑定环境 / 用作前置」列的场景
        if let scrollView = tableView.enclosingScrollView {
            scrollView.contentView.scroll(to: NSPoint(x: 260, y: 0))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            pumpRunLoop(80)
        }

        var snapshots: [GeometrySnapshot] = []
        snapshots.append(capture(tableView, label: "0-initial"))

        var runningMap: [ManagerModel.NodeTestKey: ManagerModel.ProxyTestState] = [:]
        for n in nodes {
            runningMap[ManagerModel.NodeTestKey(subscriptionID: subscription.id, nodeID: n.id)] = .running
        }
        model.probeState.nodeTests = runningMap
        for tick in [16, 40, 120] {
            pumpRunLoop(tick)
            snapshots.append(capture(tableView, label: "1-running-\(tick)ms"))
        }

        let updates: [(Int, ManagerModel.ProxyTestState, String)] = [
            (4, .success(ProxyConnectionResult(exitIP: "203.0.113.1", duration: 2.1)), "2-node4-done"),
            (1, .success(ProxyConnectionResult(exitIP: "203.0.113.2", duration: 1.765)), "3-node1-done"),
            (0, .success(ProxyConnectionResult(exitIP: "203.0.113.3", duration: 1.637)), "4-node0-done"),
            (3, .success(ProxyConnectionResult(exitIP: "203.0.113.4", duration: 1.2)), "5-node3-done"),
            (2, .failure("timeout"), "6-node2-fail"),
        ]

        for (index, state, label) in updates {
            runningMap[ManagerModel.NodeTestKey(subscriptionID: subscription.id, nodeID: nodes[index].id)] = state
            model.probeState.nodeTests = runningMap
            for tick in [16, 50, 120] {
                pumpRunLoop(tick)
                snapshots.append(capture(tableView, label: "\(label)-\(tick)ms"))
            }
        }

        let allVisibleHeights = Set(snapshots.flatMap { $0.visibleRowRects.map { Int($0.height.rounded()) } })
        let allRowHeights = Set(snapshots.flatMap(\.allRowHeights))
        let allVisibleWidths = Set(snapshots.flatMap { $0.visibleRowRects.map { Int($0.width.rounded()) } })
        let allColWidths = Set(snapshots.map(\.colWidths))
        let allScrollXs = Set(snapshots.map(\.scrollOriginX))
        let trace = snapshots.map { "\($0.label):h=\(Set($0.allRowHeights).sorted())" }.joined(separator: ", ")

        XCTAssertEqual(allVisibleHeights.count, 1, "可见行高在测速与排序过程中发生了跳变：\(allVisibleHeights.sorted()) (\(trace))")
        XCTAssertEqual(allRowHeights, allVisibleHeights, "估算行高与实际行高必须一致：all=\(allRowHeights.sorted()), visible=\(allVisibleHeights.sorted())")
        XCTAssertEqual(allVisibleWidths.count, 1, "可见行宽在测速与排序过程中发生了跳变：\(allVisibleWidths.sorted())")
        XCTAssertEqual(allColWidths.count, 1, "列宽在测速与排序过程中发生了跳变：\(allColWidths)")
        XCTAssertEqual(allScrollXs.count, 1, "水平滚动位置在测速与排序过程中发生了偏移：\(allScrollXs.sorted())")
    }

    /// 宽窗口 + 重名节点 + 不可运行节点 + 活跃隧道下的 Mieru 紧凑徽标 + 选中行 + 120 节点异步批刷与滚动复用，所有行高与列宽均保持一致。
    func testLargeListAndEdgeCellsStayUniformDuringAsyncBatchTesting() async throws {
        var nodes: [SubscriptionNode] = [
            SubscriptionNode(name: "DupNode", type: .vless, server: "198.51.100.21", serverPort: 443, uuid: UUID().uuidString, tls: true, transport: "ws"),
            SubscriptionNode(name: "DupNode", type: .vless, server: "198.51.100.22", serverPort: 443, uuid: UUID().uuidString, tls: true, transport: "ws"),
            SubscriptionNode(name: "BlockedNode", type: .socks, server: "198.51.100.23", serverPort: 443, tls: true),
            SubscriptionNode(name: "MieruNode", type: .mieru, server: "198.51.100.24", serverPort: 443, username: "u", password: "p"),
        ]
        for idx in 4..<120 {
            nodes.append(
                SubscriptionNode(
                    name: "Node-\(idx)",
                    type: .vless,
                    server: "10.0.\(idx / 256).\(idx % 256)",
                    serverPort: 443,
                    uuid: UUID().uuidString,
                    tls: true,
                    transport: "ws"
                )
            )
        }
        let subscription = Subscription(name: "大列表压测", url: URL(string: "https://example.com/large")!, nodes: nodes)
        try workspace.subscriptions.insert(subscription)

        var longProfile = Profile(name: "Super-Long-Profile-Name-That-Must-Not-Wrap@example.test", mode: .persistent)
        longProfile.subscriptionID = subscription.id
        longProfile.nodeName = nodes[10].name
        try workspace.profiles.insert(longProfile)

        let tunnelSnapshot = makeNetworkSnapshot(hasActiveTunnel: true)
        let model = ManagerModel(
            workspace: workspace,
            credentials: InMemoryCredentialStore(),
            nodeBatchTester: { batch, update in
                // 倒序分批返回，强迫后排长名称行高频上移至视口顶部。
                for (offset, node) in batch.reversed().enumerated() {
                    let duration = 0.08 + Double(offset % 17) * 0.05
                    if offset % 11 == 0 {
                        await update(node.id, .failure(ProxyConnectionError.timeout))
                    } else {
                        await update(node.id, .success(ProxyConnectionResult(exitIP: "203.0.113.1", duration: duration)))
                    }
                    if offset % 15 == 0 {
                        try await Task.sleep(for: .milliseconds(35))
                    }
                }
            },
            localNetworkSnapshotProvider: { tunnelSnapshot },
            syncInitialLocalNetworkSnapshot: true
        )

        let host = NSHostingView(
            rootView: ManagerAppearanceProvider(sidebarStyle: .upstream, colorTheme: .system) {
                SubscriptionDetailView(model: model, subscription: subscription)
            }
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1320, height: 600),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        TestWindowPresentation.present(window, makeKey: false)
        defer {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }

        pumpRunLoop(250)
        guard let tableView = findTableView(in: host) else {
            XCTFail("未找到底层 NSTableView")
            return
        }

        tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        pumpRunLoop(80)

        var snapshots: [GeometrySnapshot] = [capture(tableView, label: "large-0-initial")]

        let runnable = nodes.filter { (try? $0.validateForRuntime()) != nil }
        model.testNodes(runnable, subscriptionID: subscription.id)

        let deadline = Date().addingTimeInterval(5)
        var step = 0
        while model.isTestingNodes(subscriptionID: subscription.id), Date() < deadline {
            step += 1
            try await Task.sleep(for: .milliseconds(30))
            if step == 3 {
                tableView.scrollRowToVisible(60)
            } else if step == 6 {
                tableView.scrollRowToVisible(0)
            }
            snapshots.append(capture(tableView, label: "large-tick-\(step)"))
        }
        try await Task.sleep(for: .milliseconds(150))
        snapshots.append(capture(tableView, label: "large-final"))

        XCTAssertFalse(model.isTestingNodes(subscriptionID: subscription.id))

        let visibleHeights = Set(snapshots.flatMap { $0.visibleRowRects.map { Int($0.height.rounded()) } })
        let allRowHeights = Set(snapshots.flatMap(\.allRowHeights))
        let colWidths = Set(snapshots.map(\.colWidths))
        let trace = snapshots.map { "\($0.label):h=\(Set($0.allRowHeights).sorted())" }.joined(separator: ", ")

        XCTAssertEqual(visibleHeights.count, 1, "大列表测速期间可见行高出现不一致：\(visibleHeights.sorted()) (\(trace))")
        XCTAssertEqual(allRowHeights, visibleHeights, "大列表视口外估算行高与视口内实际行高必须一致：all=\(allRowHeights.sorted()), visible=\(visibleHeights.sorted())")
        XCTAssertEqual(colWidths.count, 1, "大列表测速期间列宽出现变化：\(colWidths)")
    }
}
