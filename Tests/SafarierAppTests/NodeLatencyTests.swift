import XCTest
import os
@testable import SafarierCore
import SafarierNetwork
@testable import Safarier

@MainActor
final class NodeLatencyTests: XCTestCase {
    private var root: URL!
    private var workspace: SafarierWorkspace!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        workspace = SafarierWorkspace(root: root)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func subscription(count: Int = 1) throws -> Subscription {
        let nodes = (0..<count).map { SubscriptionNode(name: "Node \($0)", type: .anytls,
            server: "proxy.example.com", serverPort: 443, password: "sample") }
        let subscription = Subscription(name: "Example", url: URL(string: "https://example.com/sub")!, nodes: nodes)
        try workspace.subscriptions.insert(subscription)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("subscriptions.json").path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        return subscription
    }

    private func finish(_ model: ManagerModel, _ subscription: Subscription) async throws {
        let deadline = Date().addingTimeInterval(3)
        while model.isTestingNodes(subscriptionID: subscription.id), Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(model.isTestingNodes(subscriptionID: subscription.id))
    }

    func testWholeBatchStartsConcurrentlyAndDeduplicatesRequests() async throws {
        let subscription = try subscription(count: 226)
        let recorder = Recorder()
        let gate = Gate()
        let result = ProxyConnectionResult(exitIP: "203.0.113.1", duration: 0.125)
        let model = ManagerModel(workspace: workspace, nodeTester: { node in
            await recorder.begin(node.id)
            await gate.hold()
            await recorder.end()
            return result
        })
        model.testNodes(subscription.nodes, subscriptionID: subscription.id)
        model.testNodes(subscription.nodes, subscriptionID: subscription.id)
        XCTAssertEqual(model.nodeTests.values.filter { $0 == .running }.count, 226)
        XCTAssertEqual(model.nodeTests.values.filter { $0 == .queued }.count, 0)
        await waitForCalls(226, gate: gate)
        await gate.releaseAll()
        try await finish(model, subscription)
        let (calls, maximum) = await recorder.summary()
        XCTAssertEqual(calls.count, 226)
        XCTAssertEqual(Set(calls).count, 226)
        XCTAssertEqual(maximum, 226)
        for node in subscription.nodes {
            XCTAssertEqual(model.nodeTestState(subscriptionID: subscription.id, node: node), .success(result))
        }
        XCTAssertEqual(try workspace.subscriptions.record(id: subscription.id), subscription)
    }

    func testPickerStartsTheWholeFilteredListInOneBatch() async throws {
        let subscription = try subscription(count: 228)
        let started = expectation(description: "All filtered nodes dispatched together")
        let selected = SubscriptionNodeTableRow.makeRows(subscription.nodes, query: "Node 2") { _ in nil }
            .sorted(using: SubscriptionLatencyComparator())
        let model = ManagerModel(workspace: workspace, nodeBatchTester: { nodes, update in
            XCTAssertEqual(nodes.map(\.id), selected.map(\.id))
            XCTAssertEqual(nodes.count, 39)
            started.fulfill()
            for node in nodes {
                await update(node.id, .success(ProxyConnectionResult(exitIP: "203.0.113.1", duration: 0.1)))
            }
        })
        model.testNodes(selected.map(\.node), subscriptionID: subscription.id)
        await fulfillment(of: [started], timeout: 2)
        try await finish(model, subscription)
        XCTAssertEqual(model.nodeTests.count, selected.count)
        for node in subscription.nodes where !selected.contains(where: { $0.id == node.id }) {
            XCTAssertNil(model.nodeTestState(subscriptionID: subscription.id, node: node))
        }
    }

    func testCancelClearsQueueAndIgnoresLateSuccessThenAllowsRetry() async throws {
        let subscription = try subscription(count: 5)
        let started = expectation(description: "started")
        started.expectedFulfillmentCount = 5
        let model = ManagerModel(workspace: workspace, nodeTester: { _ in
            started.fulfill()
            try? await Task.sleep(for: .milliseconds(150))
            return ProxyConnectionResult(exitIP: "203.0.113.2", duration: 0.15)
        })
        model.testNodes(subscription.nodes, subscriptionID: subscription.id)
        await fulfillment(of: [started], timeout: 2)
        model.cancelNodeTests(subscriptionID: subscription.id)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(model.nodeTests.isEmpty)
        let retry = ManagerModel(workspace: workspace, nodeTester: { _ in throw ProxyConnectionError.timeout })
        retry.testNodes(subscription.nodes, subscriptionID: subscription.id)
        try await finish(retry, subscription)
        XCTAssertTrue(retry.nodeTests.values.allSatisfy { $0 == .failure(ProxyConnectionError.timeout.localizedDescription) })
    }

    func testRefreshAndExternalChangesDiscardOldResults() async throws {
        var subscription = try subscription()
        let result = ProxyConnectionResult(exitIP: "203.0.113.3", duration: 0.2)
        let model = ManagerModel(workspace: workspace, nodeTester: { _ in
            try await Task.sleep(for: .milliseconds(50))
            return result
        })
        model.testNodes(subscription.nodes, subscriptionID: subscription.id)
        subscription.nodes[0].password = "updated"
        try workspace.subscriptions.update(subscription)
        try await finish(model, subscription)
        XCTAssertTrue(model.nodeTests.isEmpty)
        model.reload()
        model.testNodes(subscription.nodes, subscriptionID: subscription.id)
        try await finish(model, subscription)
        XCTAssertEqual(model.nodeTests.count, 1)
        try workspace.subscriptions.delete(id: subscription.id)
        model.reload()
        XCTAssertTrue(model.nodeTests.isEmpty)
        model.testNodes(subscription.nodes, subscriptionID: subscription.id)
        XCTAssertTrue(model.nodeTests.isEmpty)
    }

    func testExecutorCancellationDoesNotLeaveRunningState() async throws {
        let subscription = try subscription(count: 5)
        let model = ManagerModel(workspace: workspace, nodeTester: { _ in throw CancellationError() })
        model.testNodes(subscription.nodes, subscriptionID: subscription.id)
        try await finish(model, subscription)
        XCTAssertTrue(model.nodeTests.isEmpty)
    }

    func testCancelAndImmediateRetryWaitForOldWorkersToCleanUp() async throws {
        let subscription = try subscription(count: 3)
        let gate = Gate()
        let result = ProxyConnectionResult(exitIP: "203.0.113.4", duration: 0.25)
        let model = ManagerModel(workspace: workspace, nodeTester: { _ in
            await gate.hold()
            return result
        })
        model.testNodes(subscription.nodes, subscriptionID: subscription.id)
        await waitForCalls(3, gate: gate)
        model.cancelNodeTests(subscriptionID: subscription.id)
        model.testNodes([subscription.nodes[0]], subscriptionID: subscription.id)
        XCTAssertEqual(model.nodeTestState(subscriptionID: subscription.id, node: subscription.nodes[0]), .queued)
        let callsBeforeCleanup = await gate.calls
        XCTAssertEqual(callsBeforeCleanup, 3)
        await gate.releaseAll()
        await waitForCalls(4, gate: gate)
        await gate.releaseAll()
        try await finish(model, subscription)
        XCTAssertEqual(model.nodeTests.count, 1)
        XCTAssertEqual(model.nodeTestState(subscriptionID: subscription.id, node: subscription.nodes[0]), .success(result))
    }

    func testBatch500NodesDecodesSubscriptionsJSONOnlyOnceAndCountsProtocolsInSinglePass() async throws {
        let allTypes = SubscriptionNodeType.allCases
        let nodes = (0..<500).map { index -> SubscriptionNode in
            let type = allTypes[index % allTypes.count]
            return SubscriptionNode(
                name: "Node \(index)",
                type: type,
                server: "proxy.example.com",
                serverPort: 443,
                uuid: (type == .vless || type == .vmess) ? UUID().uuidString : nil,
                username: type == .mieru ? "user" : nil,
                password: (type == .socks || type == .http || type == .vless || type == .vmess) ? nil : "sample",
                method: type == .shadowsocks ? "aes-256-gcm" : nil
            )
        }
        let subscription = Subscription(name: "Large", url: URL(string: "https://example.com/large")!, nodes: nodes)
        try workspace.subscriptions.insert(subscription)

        let subscriptionsURL = root.appendingPathComponent("subscriptions.json")
        let model = ManagerModel(
            workspace: workspace,
            nodeBatchTester: { batch, update in
                // 分两段回传并在中间跨越一次 80ms 合帧窗，确保同时验证定时 flush 与批末同步 flush 均命中缓存。
                for node in batch.prefix(250) {
                    await update(node.id, .success(ProxyConnectionResult(exitIP: "203.0.113.10", duration: 0.05)))
                }
                try await Task.sleep(for: .milliseconds(110))
                for node in batch.dropFirst(250) {
                    await update(node.id, .success(ProxyConnectionResult(exitIP: "203.0.113.10", duration: 0.06)))
                }
            },
            syncInitialLocalNetworkSnapshot: true
        )

        JSONDocumentSnapshotCache.invalidateAll()
        JSONDocumentSnapshotCache.resetMetrics()

        model.testNodes(subscription.nodes, subscriptionID: subscription.id)
        try await finish(model, subscription)

        XCTAssertEqual(model.nodeTests.count, 500)
        XCTAssertEqual(JSONDocumentSnapshotCache.decodeCount(for: subscriptionsURL), 1, "500 节点测速期间 subscriptions.json 未变更时仅应解码 1 次")

        let counts = SubscriptionDetailView.protocolCounts(for: subscription.nodes)
        XCTAssertEqual(counts.map(\.type), allTypes)
        XCTAssertEqual(counts.reduce(0) { $0 + $1.count }, 500)
    }

    func testCancelDuring80msBufferWindowDropsPendingResultsAndDoesNotPolluteRetry() async throws {
        let subscription = try subscription(count: 4)
        let nodes = subscription.nodes
        let oldBufferedResult = ProxyConnectionResult(exitIP: "198.51.100.1", duration: 0.9)
        let newRetryResult = ProxyConnectionResult(exitIP: "203.0.113.99", duration: 0.1)

        let firstBatchBuffered = expectation(description: "old batch buffered within 80ms window")
        let gate = Gate()
        let invocationCount = OSAllocatedUnfairLock<Int>(initialState: 0)

        let model = ManagerModel(
            workspace: workspace,
            nodeBatchTester: { batch, update in
                let batchIndex = invocationCount.withLock { count -> Int in
                    count += 1
                    return count
                }

                if batchIndex == 1 {
                    await update(nodes[0].id, .success(oldBufferedResult))
                    await update(nodes[1].id, .success(oldBufferedResult))
                    firstBatchBuffered.fulfill()
                    // 保持旧批次尚未完全结束，确保前两条结果停留在 80ms 待刷出缓冲中。
                    await gate.hold()
                    await update(nodes[2].id, .success(oldBufferedResult))
                    await update(nodes[3].id, .success(oldBufferedResult))
                } else {
                    for node in batch {
                        await update(node.id, .success(newRetryResult))
                    }
                }
            },
            syncInitialLocalNetworkSnapshot: true
        )

        model.testNodes(nodes, subscriptionID: subscription.id)
        await fulfillment(of: [firstBatchBuffered], timeout: 2)
        // 在 80ms flush 到期前，节点状态仍处于 .running（结果尚未刷出缓冲）。
        XCTAssertEqual(model.nodeTestState(subscriptionID: subscription.id, node: nodes[0]), .running)
        XCTAssertEqual(model.nodeTestState(subscriptionID: subscription.id, node: nodes[1]), .running)

        // 取消旧测速并立即对其中 1 个节点发起新测速。
        model.cancelNodeTests(subscriptionID: subscription.id)
        model.testNodes([nodes[2]], subscriptionID: subscription.id)

        // 放行旧批次阻塞任务，并等待足够超过 80ms 的时间窗口，确认旧缓冲与旧批次晚到回调绝不污染新状态。
        await gate.releaseAll()
        try await finish(model, subscription)
        try await Task.sleep(for: .milliseconds(120))

        XCTAssertNil(model.nodeTestState(subscriptionID: subscription.id, node: nodes[0]), "取消时旧批次缓冲结果必须被物理清空")
        XCTAssertNil(model.nodeTestState(subscriptionID: subscription.id, node: nodes[1]), "取消时旧批次缓冲结果必须被物理清空")
        XCTAssertEqual(model.nodeTestState(subscriptionID: subscription.id, node: nodes[2]), .success(newRetryResult))
        XCTAssertNil(model.nodeTestState(subscriptionID: subscription.id, node: nodes[3]))
    }

    private func waitForCalls(_ count: Int, gate: Gate) async {
        let deadline = Date().addingTimeInterval(2)
        while await gate.calls < count, Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        let calls = await gate.calls
        XCTAssertEqual(calls, count)
    }

    private actor Gate {
        var calls = 0
        var waiters: [CheckedContinuation<Void, Never>] = []
        func hold() async {
            calls += 1
            await withCheckedContinuation { waiters.append($0) }
        }
        func releaseAll() {
            let pending = waiters
            waiters.removeAll()
            for waiter in pending { waiter.resume() }
        }
    }

    private actor Recorder {
        var active = 0
        var maximum = 0
        var calls: [UUID] = []
        func begin(_ id: UUID) { active += 1; maximum = max(maximum, active); calls.append(id) }
        func end() { active -= 1 }
        func summary() -> ([UUID], Int) { (calls, maximum) }
    }
}
