import Combine
import XCTest
import SafarierCore
import SafarierNetwork
@testable import Safarier

@MainActor
final class ManagerProbeStateTests: XCTestCase {
    private var root: URL!
    private var workspace: SafarierWorkspace!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("probe-state-\(UUID())")
        workspace = SafarierWorkspace(root: root)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testUpdatingProbeStateDoesNotEmitManagerModelObjectWillChangeAndForwardsCompatibly() async throws {
        let proxy = ProxySettings(name: "Proxy", kind: .socks5, host: "127.0.0.1", port: 1080)
        try workspace.proxies.insert(proxy)
        let node = SubscriptionNode(name: "N1", type: .vless, server: "example.com", serverPort: 443, uuid: UUID().uuidString)
        let subscription = Subscription(name: "Sub", url: URL(string: "https://example.com/sub")!, nodes: [node])
        try workspace.subscriptions.insert(subscription)

        let wifi = NetworkServiceState(
            id: "svc-wifi",
            interfaceName: "en0",
            displayName: "Wi-Fi",
            kind: .wifi,
            ipv4Addresses: ["192.168.1.20"],
            router: "192.168.1.1"
        )
        let snapshot = NetworkStateSnapshot(
            primaryInterface: "en0",
            primaryServiceID: "svc-wifi",
            serviceOrder: ["svc-wifi"],
            services: [wifi]
        )

        let model = ManagerModel(
            workspace: workspace,
            proxyTester: { _, _ in ProxyConnectionResult(exitIP: "203.0.113.10", duration: 0.1) },
            nodeTester: { _ in ProxyConnectionResult(exitIP: "203.0.113.20", duration: 0.2) },
            localNetworkSnapshotProvider: { snapshot },
            localNetworkExitIPProber: { _ in "198.51.100.77" },
            syncInitialLocalNetworkSnapshot: true
        )

        var modelObjectWillChangeCount = 0
        var probeObjectWillChangeCount = 0
        let modelSub = model.objectWillChange.sink { _ in
            modelObjectWillChangeCount += 1
        }
        let probeSub = model.probeState.objectWillChange.sink { _ in
            probeObjectWillChangeCount += 1
        }
        defer {
            modelSub.cancel()
            probeSub.cancel()
        }

        // 1. 节点测速状态读写隔离与转发一致性
        model.testNodes([node], subscriptionID: subscription.id)
        let nodeDeadline = Date().addingTimeInterval(2)
        while model.isTestingNodes(subscriptionID: subscription.id), Date() < nodeDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(modelObjectWillChangeCount, 0)
        XCTAssertGreaterThan(probeObjectWillChangeCount, 0)
        XCTAssertEqual(model.nodeTestState(subscriptionID: subscription.id, node: node), model.probeState.nodeTestState(subscriptionID: subscription.id, node: node))

        let manualNodeKey = ManagerModel.NodeTestKey(subscriptionID: subscription.id, nodeID: node.id)
        let manualNodeFailure = ManagerModel.ProxyTestState.failure("manual")
        model.nodeTests[manualNodeKey] = manualNodeFailure
        XCTAssertEqual(model.probeState.nodeTests[manualNodeKey], manualNodeFailure)
        XCTAssertEqual(model.nodeTests[manualNodeKey], manualNodeFailure)
        XCTAssertEqual(modelObjectWillChangeCount, 0)

        // 2. 独立代理测速状态读写隔离与转发一致性
        let changesBeforeProxy = probeObjectWillChangeCount
        model.testProxy(proxy)
        let proxyDeadline = Date().addingTimeInterval(2)
        while model.proxyTests[proxy.id] == .running, Date() < proxyDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(modelObjectWillChangeCount, 0)
        XCTAssertGreaterThan(probeObjectWillChangeCount, changesBeforeProxy)
        XCTAssertEqual(model.proxyTests[proxy.id], model.probeState.proxyTests[proxy.id])

        // 3. 本机物理网卡出口 IP 与刷新状态读写隔离与转发一致性
        let changesBeforeNIC = probeObjectWillChangeCount
        model.ensureLocalNetworkExitIPsLoaded()
        let nicDeadline = Date().addingTimeInterval(2)
        while model.localNetworkExitIPState(for: wifi) == .loading, Date() < nicDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(modelObjectWillChangeCount, 0)
        XCTAssertGreaterThan(probeObjectWillChangeCount, changesBeforeNIC)
        XCTAssertEqual(model.localNetworkExitIPState(for: wifi), .resolved("198.51.100.77"))
        XCTAssertEqual(model.localNetworkExitIPs["svc-wifi"], model.probeState.localNetworkExitIPs["svc-wifi"])

        model.isRefreshingLocalNetworks = true
        XCTAssertTrue(model.probeState.isRefreshingLocalNetworks)
        XCTAssertTrue(model.isRefreshingLocalNetworks)
        model.isRefreshingLocalNetworks = false
        XCTAssertFalse(model.probeState.isRefreshingLocalNetworks)
        XCTAssertEqual(modelObjectWillChangeCount, 0)
    }
}
