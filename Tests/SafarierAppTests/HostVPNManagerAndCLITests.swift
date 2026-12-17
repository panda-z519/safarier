import Foundation
import os
import XCTest
import SafarierCore
import SafarierNetwork
@testable import Safarier

@MainActor
final class HostVPNManagerAndCLITests: XCTestCase {
    private var tempDir: URL!
    private var previousSafarierHome: String?
    private var previousSnapshotProvider: (() -> NetworkStateSnapshot)!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("safarier-host-vpn-gui-cli-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        previousSafarierHome = ProcessInfo.processInfo.environment["SAFARIER_HOME"]
        setenv("SAFARIER_HOME", tempDir.path, 1)
        previousSnapshotProvider = ManagerCLI.localNetworkSnapshotProvider
        HostNetworkUnderlayResolver.resetCache()
    }

    override func tearDownWithError() throws {
        ManagerCLI.localNetworkSnapshotProvider = previousSnapshotProvider
        if let previousSafarierHome {
            setenv("SAFARIER_HOME", previousSafarierHome, 1)
        } else {
            unsetenv("SAFARIER_HOME")
        }
        HostNetworkUnderlayResolver.resetCache()
        try? FileManager.default.removeItem(at: tempDir)
    }

    private nonisolated static func makeTunnelSnapshot() -> NetworkStateSnapshot {
        NetworkStateSnapshot(
            primaryInterface: "utun4",
            primaryServiceID: "svc-tun",
            serviceOrder: ["svc-wifi"],
            services: [
                NetworkServiceState(
                    id: "svc-wifi",
                    interfaceName: "en0",
                    displayName: "Wi-Fi",
                    kind: .wifi,
                    ipv4Addresses: ["192.168.1.20"],
                    router: "192.168.1.1",
                    dnsServers: ["223.5.5.5"]
                )
            ],
            hasActiveTunnel: true,
            hasActiveSystemProxy: false
        )
    }

    func testManagerModelLoadsPersistsAndReloadsHostVPNPolicy() throws {
        let workspace = SafarierWorkspace(root: tempDir)
        let model = ManagerModel(
            workspace: workspace,
            localNetworkSnapshotProvider: { Self.makeTunnelSnapshot() },
            syncInitialLocalNetworkSnapshot: true
        )

        XCTAssertEqual(model.hostVPNPolicy, .bypassWhenTunnelActive)
        XCTAssertEqual(
            model.hostVPNBannerPresentation.mode,
            .bypassingActiveTunnel(interfaceDisplayName: "Wi-Fi", interfaceName: "en0")
        )

        model.setHostVPNPolicy(.allowRelay)
        XCTAssertEqual(model.hostVPNPolicy, .allowRelay)
        XCTAssertEqual(workspace.hostVPNPolicy, .allowRelay)
        XCTAssertEqual(model.hostVPNBannerPresentation.mode, .relayingThroughHostVPN(hasActiveTunnel: true))

        // 模拟 CLI 外部修改后 Manager 重新加载同步
        try workspace.networkSettings.setHostVPNPolicy(.bypassWhenTunnelActive)
        model.reload()
        XCTAssertEqual(model.hostVPNPolicy, .bypassWhenTunnelActive)
    }

    func testSwitchToHostVPNRelayAndRetestUpdatesPolicyAndTriggersBatchRetest() async throws {
        let workspace = SafarierWorkspace(root: tempDir)
        let node = SubscriptionNode(
            name: "US Node",
            type: .socks,
            server: "node.example.com",
            serverPort: 1080
        )
        let sub = Subscription(
            name: "Demo Sub",
            url: URL(string: "https://example.com/sub")!,
            nodes: [node]
        )
        try workspace.subscriptions.insert(sub)

        let testedPolicyLog = OSAllocatedUnfairLock(initialState: [HostVPNPolicy]())
        let retestCompleted = expectation(description: "retest completed")
        let model = ManagerModel(
            workspace: workspace,
            nodeBatchTester: { nodes, update in
                testedPolicyLog.withLock { $0.append(workspace.hostVPNPolicy) }
                for item in nodes {
                    await update(item.id, .success(ProxyConnectionResult(exitIP: "1.2.3.4", duration: 0.12)))
                }
                retestCompleted.fulfill()
            },
            localNetworkSnapshotProvider: { Self.makeTunnelSnapshot() },
            syncInitialLocalNetworkSnapshot: true
        )

        XCTAssertEqual(model.hostVPNPolicy, .bypassWhenTunnelActive)
        model.switchToHostVPNRelayAndRetest(subscription: sub)

        XCTAssertEqual(model.hostVPNPolicy, .allowRelay)
        XCTAssertEqual(workspace.hostVPNPolicy, .allowRelay)
        await fulfillment(of: [retestCompleted], timeout: 3.0)
        XCTAssertEqual(testedPolicyLog.withLock { $0 }, [.allowRelay])
    }

    func testCLINetworkStatusAndHostVPNPolicyCommands() throws {
        let workspace = SafarierWorkspace(root: tempDir)
        ManagerCLI.localNetworkSnapshotProvider = { Self.makeTunnelSnapshot() }

        XCTAssertEqual(ManagerCLI.run(["network", "status"]), 0)
        XCTAssertEqual(workspace.hostVPNPolicy, .bypassWhenTunnelActive)

        XCTAssertEqual(ManagerCLI.run(["network", "host-vpn", "relay"]), 0)
        XCTAssertEqual(workspace.hostVPNPolicy, .allowRelay)

        XCTAssertEqual(ManagerCLI.run(["network", "host-vpn", "bypass"]), 0)
        XCTAssertEqual(workspace.hostVPNPolicy, .bypassWhenTunnelActive)

        // 非法参数与缺失参数应返回退出码 64
        XCTAssertEqual(ManagerCLI.run(["network", "host-vpn", "unknown"]), 64)
        XCTAssertEqual(ManagerCLI.run(["network", "host-vpn"]), 64)
    }

    func testProxyTestDiscardsStaleResultWhenHostVPNPolicyChangesMidFlight() async throws {
        let workspace = SafarierWorkspace(root: tempDir)
        let proxy = ProxySettings(name: "Standalone", kind: .socks5, host: "proxy.example.com", port: 1080)
        try workspace.proxies.insert(proxy)

        let started = expectation(description: "proxy test started")
        let finished = expectation(description: "proxy test closure finished")
        let releaseGate = OSAllocatedUnfairLock(initialState: false)
        let model = ManagerModel(
            workspace: workspace,
            proxyTester: { _, _ in
                started.fulfill()
                defer { finished.fulfill() }
                while !releaseGate.withLock({ $0 }) {
                    if Task.isCancelled { throw CancellationError() }
                    try await Task.sleep(for: .milliseconds(10))
                }
                return ProxyConnectionResult(exitIP: "93.184.216.34", duration: 0.15)
            },
            localNetworkSnapshotProvider: { Self.makeTunnelSnapshot() },
            syncInitialLocalNetworkSnapshot: true
        )

        model.testProxy(proxy)
        await fulfillment(of: [started], timeout: 2.0)

        // 模拟外部 CLI 直接修改磁盘策略（不经过 GUI 主动取消），验证测试收尾仍会丢弃过期结果
        try workspace.networkSettings.setHostVPNPolicy(.allowRelay)
        releaseGate.withLock { $0 = true }
        await fulfillment(of: [finished], timeout: 2.0)

        let deadline = Date().addingTimeInterval(2.0)
        while model.proxyTests[proxy.id] == .running && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        await Task.yield()
        XCTAssertNil(model.proxyTests[proxy.id], "测试期间切换宿主机 VPN 策略后，旧策略的测速结果不得写回")
    }

    func testNodeBatchTestDiscardsStaleResultsWhenHostVPNPolicyChangesExternallyMidFlight() async throws {
        let workspace = SafarierWorkspace(root: tempDir)
        try workspace.networkSettings.setHostVPNPolicy(.allowRelay)
        let node1 = SubscriptionNode(name: "Node A", type: .socks, server: "a.example.com", serverPort: 1080)
        let node2 = SubscriptionNode(name: "Node B", type: .socks, server: "b.example.com", serverPort: 1080)
        let sub = Subscription(
            name: "Sub External Policy Change",
            url: URL(string: "https://example.com/sub")!,
            nodes: [node1, node2]
        )
        try workspace.subscriptions.insert(sub)

        let started = expectation(description: "node batch test started")
        let finished = expectation(description: "node batch test finished")
        let releaseGate = OSAllocatedUnfairLock(initialState: false)
        let model = ManagerModel(
            workspace: workspace,
            nodeBatchTester: { nodes, update in
                started.fulfill()
                while !releaseGate.withLock({ $0 }) {
                    try await Task.sleep(for: .milliseconds(10))
                }
                if let first = nodes.first {
                    await update(first.id, .failure(ProxyConnectionError.timeout))
                }
                defer { finished.fulfill() }
                throw ProxyConnectionError.timeout
            },
            localNetworkSnapshotProvider: { Self.makeTunnelSnapshot() },
            syncInitialLocalNetworkSnapshot: true
        )

        XCTAssertEqual(model.hostVPNPolicy, .allowRelay)
        model.testNodes(sub.nodes, subscriptionID: sub.id)
        await fulfillment(of: [started], timeout: 2.0)

        // 模拟外部 CLI 在节点批量测速中途将磁盘策略改为自动绕过
        try workspace.networkSettings.setHostVPNPolicy(.bypassWhenTunnelActive)
        releaseGate.withLock { $0 = true }
        await fulfillment(of: [finished], timeout: 2.0)

        let deadline = Date().addingTimeInterval(2.0)
        while model.isTestingNodes(subscriptionID: sub.id) && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertNil(model.nodeTestState(subscriptionID: sub.id, node: node1), "外部 CLI 切策略后，旧批次流式结果必须被丢弃")
        XCTAssertNil(model.nodeTestState(subscriptionID: sub.id, node: node2), "外部 CLI 切策略后，旧批次收尾错误必须被丢弃")
    }

    func testSetHostVPNPolicyCancelsActiveNodeTestsSerializesRetestAndClearsStaleFailures() async throws {
        let workspace = SafarierWorkspace(root: tempDir)
        try workspace.networkSettings.setHostVPNPolicy(.allowRelay)
        let node = SubscriptionNode(name: "Node C", type: .socks, server: "c.example.com", serverPort: 1080)
        let sub = Subscription(
            name: "Sub GUI Policy Change",
            url: URL(string: "https://example.com/sub-gui")!,
            nodes: [node]
        )
        try workspace.subscriptions.insert(sub)

        let firstStarted = expectation(description: "first active batch started")
        let firstCancelled = expectation(description: "first active batch observed cancellation")
        let secondFinished = expectation(description: "second batch finished after first exited")
        let callState = OSAllocatedUnfairLock(initialState: (count: 0, active: 0, maxConcurrent: 0, policies: [HostVPNPolicy]()))
        let releaseFirstCleanup = OSAllocatedUnfairLock(initialState: false)

        let model = ManagerModel(
            workspace: workspace,
            nodeBatchTester: { nodes, update in
                let invocation = callState.withLock { state -> Int in
                    state.count += 1
                    state.active += 1
                    state.maxConcurrent = max(state.maxConcurrent, state.active)
                    state.policies.append(workspace.hostVPNPolicy)
                    return state.count
                }
                defer {
                    callState.withLock { $0.active -= 1 }
                }

                if invocation == 1 {
                    firstStarted.fulfill()
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(10))
                    }
                    firstCancelled.fulfill()
                    // 模拟旧 sing-box 进程回收耗时，确保新批次不会并发重叠启动
                    while !releaseFirstCleanup.withLock({ $0 }) {
                        try? await Task.sleep(for: .milliseconds(10))
                    }
                    throw CancellationError()
                } else {
                    for item in nodes {
                        await update(item.id, .failure(ProxyConnectionError.timeout))
                    }
                    secondFinished.fulfill()
                }
            },
            localNetworkSnapshotProvider: { Self.makeTunnelSnapshot() },
            syncInitialLocalNetworkSnapshot: true
        )

        // 1. 启动进行中的 allowRelay 测速，然后通过 GUI 切换至 bypassWhenTunnelActive 并立即发起新一轮测速
        model.testNodes(sub.nodes, subscriptionID: sub.id)
        await fulfillment(of: [firstStarted], timeout: 2.0)

        model.setHostVPNPolicy(.bypassWhenTunnelActive)
        await fulfillment(of: [firstCancelled], timeout: 2.0)
        XCTAssertNil(model.nodeTestState(subscriptionID: sub.id, node: node), "GUI 切策略后应立即清空进行中状态")

        // 旧批次尚未完成清理时发起新测速，应排队而非并发重叠
        model.testNodes(sub.nodes, subscriptionID: sub.id)
        XCTAssertEqual(model.nodeTestState(subscriptionID: sub.id, node: node), .queued)
        XCTAssertEqual(callState.withLock { $0.count }, 1, "旧批次未退出前不得提前并发启动第二批")

        releaseFirstCleanup.withLock { $0 = true }
        await fulfillment(of: [secondFinished], timeout: 2.0)

        let deadline = Date().addingTimeInterval(2.0)
        while model.isTestingNodes(subscriptionID: sub.id) && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let snapshot = callState.withLock { $0 }
        XCTAssertEqual(snapshot.maxConcurrent, 1, "同一订阅前后两批测速必须严格串行回收")
        XCTAssertEqual(snapshot.policies, [.allowRelay, .bypassWhenTunnelActive])
        guard case .failure = model.nodeTestState(subscriptionID: sub.id, node: node) else {
            return XCTFail("预期第二批绕过测速已记录失败结果")
        }

        // 2. 切至 allowRelay 后再切回 bypassWhenTunnelActive：旧策略失败记录应清空，且不会残留误触发逃生条
        model.setHostVPNPolicy(.allowRelay)
        XCTAssertNil(model.nodeTestState(subscriptionID: sub.id, node: node))
        model.setHostVPNPolicy(.bypassWhenTunnelActive)
        let escape = SubscriptionAllTimeoutEscapePresentation.resolve(
            policy: model.hostVPNPolicy,
            hasActiveTunnel: model.localNetworkSnapshot.hasActiveTunnel,
            testedNodeCount: model.nodeTestState(subscriptionID: sub.id, node: node) == nil ? 0 : 1,
            succeededNodeCount: 0,
            isTesting: model.isTestingNodes(subscriptionID: sub.id)
        )
        XCTAssertFalse(escape.isVisible, "切换策略清空旧失败后不得误触发绕过全败逃生条")
    }

    func testSetHostVPNPolicyInvalidatesInFlightBackgroundReload() async throws {
        let workspace = SafarierWorkspace(root: tempDir)
        let model = ManagerModel(
            workspace: workspace,
            localNetworkSnapshotProvider: { Self.makeTunnelSnapshot() },
            syncInitialLocalNetworkSnapshot: true
        )
        XCTAssertEqual(model.hostVPNPolicy, .bypassWhenTunnelActive)

        let bgTask = model.reloadInBackground()
        model.setHostVPNPolicy(.allowRelay)
        await bgTask.value

        XCTAssertEqual(model.hostVPNPolicy, .allowRelay, "写盘切换策略后，在途的旧后台重载不得将策略回滚为旧值")
        XCTAssertEqual(workspace.hostVPNPolicy, .allowRelay)
    }
}
