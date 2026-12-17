import Foundation
import SafarierCore
import SafarierNetwork

extension ManagerModel {
    // MARK: - 宿主机 VPN / TUN 工作区策略

    var hostVPNBannerPresentation: HostVPNBannerPresentation {
        let primary = localNetworkSnapshot.primaryOnlinePhysicalService
        return HostVPNBannerPresentation.resolve(
            policy: hostVPNPolicy,
            hasActiveTunnel: localNetworkSnapshot.hasActiveTunnel,
            primaryPhysicalDisplayName: primary?.resolvedDisplayName,
            primaryPhysicalInterfaceName: primary?.interfaceName
        )
    }

    func setHostVPNPolicy(_ policy: HostVPNPolicy) {
        let previousPolicy = hostVPNPolicy
        let previousDiskPolicy = workspace.hostVPNPolicy
        do {
            let saved = try workspace.networkSettings.setHostVPNPolicy(policy)
            HostNetworkUnderlayResolver.resetCache()
            invalidatePendingBackgroundReload()
            if previousPolicy != saved.hostVPNPolicy || previousDiskPolicy != saved.hostVPNPolicy {
                hostVPNPolicy = saved.hostVPNPolicy
                invalidateTestsAfterHostVPNPolicyChange()
            }
        } catch {
            report(L10n.text("保存宿主机 VPN 策略失败"), error)
        }
    }

    /// 宿主机 VPN 策略变化后，取消旧策略下运行中/排队中的测速并清空过期的延迟结果，避免旧策略结果污染界面或误触发逃生条。
    func invalidateTestsAfterHostVPNPolicyChange() {
        for task in proxyTestTasks.values {
            task.cancel()
        }
        proxyTestTasks.removeAll()
        if !proxyTests.isEmpty {
            proxyTests = [:]
        }

        nodeTestQueue.removeAll()
        nodeTestRuns.removeAll()
        for task in nodeTestFlushTasks.values {
            task.cancel()
        }
        nodeTestFlushTasks.removeAll()
        nodeTestPendingBuffers.removeAll()
        // 保留 `nodeTestTasks` 条目直到旧批次收尾清理完，防止连续取消堆积后台辅助进程。
        for task in nodeTestTasks.values {
            task.cancel()
        }
        if !probeState.nodeTests.isEmpty {
            probeState.nodeTests = [:]
        }
    }

    /// 绕过本机 VPN 测速全部失败时的一键逃生闭环：切至允许经本机 VPN 中转并立即复测当前订阅全部节点。
    func switchToHostVPNRelayAndRetest(subscription: Subscription) {
        setHostVPNPolicy(.allowRelay)
        guard hostVPNPolicy == .allowRelay else { return }
        let latest = (try? workspace.subscriptions.record(id: subscription.id)) ?? subscription
        guard !latest.nodes.isEmpty else { return }
        if isTestingNodes(subscriptionID: latest.id) {
            cancelNodeTests(subscriptionID: latest.id)
        }
        testNodes(latest.nodes, subscriptionID: latest.id)
    }

    // MARK: - 代理管理与连通性测试

    func proxies(using subscription: Subscription) -> [ProxySettings] {
        proxies.filter { $0.upstream?.subscriptionID == subscription.id }
    }

    func upstreamName(_ upstream: ProxyUpstream) -> String {
        switch upstream {
        case .proxy(let id): return proxy(id)?.name ?? L10n.text("前置代理已删除")
        case .node(let id, let name):
            guard let subscription = subscription(id) else { return L10n.text("前置订阅已删除") }
            return subscription.nodes.contains(where: { $0.name == name }) ? name : L10n.text("前置节点已失效：%@", name)
        case .custom: return L10n.text("自定义前置")
        }
    }

    func connectionPath(_ proxy: ProxySettings) -> String {
        proxy.upstream.map { L10n.text("%@ → %@ → 网站", upstreamName($0), proxy.name) }
            ?? L10n.text("%@ → 网站", proxy.name)
    }

    func testProxy(_ proxy: ProxySettings) {
        guard proxyTestTasks[proxy.id] == nil else { return }
        do {
            let records = try workspace.proxies.all()
            guard let current = records.first(where: { $0.id == proxy.id }) else { throw RepositoryError.notFound(proxy.id) }
            let chain = try ProxyChainBuilder.resolve(current, in: workspace, credentials: credentials)
            let password: String?
            if chain == nil, current.username?.isEmpty == false {
                password = try credentials.password(forKey: current.credentialKey)
                if password == nil { throw ProxyConnectionError.missingPassword }
            } else {
                password = nil
            }
            let tester = proxyTester
            let currentPolicy = workspace.hostVPNPolicy
            let snapshotProvider = localNetworkSnapshotProvider
            proxyTests[current.id] = .running
            proxyTestTasks[current.id] = Task { @MainActor [weak self] in
                let outcome: ProxyTestState?
                do {
                    if let chain {
                        let plan = try await CooperativePoolOffloader.run { _ in
                            try HostVPNUnderlayPlanner.plan(
                                forChain: chain,
                                policy: currentPolicy,
                                snapshotProvider: snapshotProvider
                            )
                        }
                        outcome = .success(try await ProxyConnectionTester.check(
                            chain: chain,
                            underlay: plan.underlay,
                            using: tester
                        ))
                    } else {
                        outcome = .success(try await tester(current, password))
                    }
                } catch is CancellationError {
                    outcome = nil
                } catch {
                    outcome = .failure(DisplayText.describe(error))
                }
                guard !Task.isCancelled, let self else { return }
                // 仅当前未取消的任务负责收尾；旧任务不能清掉后来启动的测试。
                defer { self.proxyTestTasks[current.id] = nil }
                // CLI 或其它窗口在测试中修改了出口或前置代理时，丢弃旧快照的结果。只读一次代理文件；
                // 前置直接与生成链路时捕获的快照比较，避免解析过程中刷新订阅后误用新节点作比较依据。
                // 不重新解析链路或读取钥匙串。
                let latest = try? self.workspace.proxies.all()
                guard self.workspace.hostVPNPolicy == currentPolicy,
                      latest?.first(where: { $0.id == current.id }) == current else {
                    self.proxyTests[current.id] = nil
                    return
                }
                if case .proxy(let entry) = chain?.upstream,
                   latest?.first(where: { $0.id == entry.id }) != entry {
                    self.proxyTests[current.id] = nil
                    return
                }
                if case .node(let subscriptionNode) = chain?.upstream, let id = current.upstream?.subscriptionID {
                    let latestNode = try? self.workspace.subscriptions.record(id: id)?.nodes.first {
                        $0.name == current.upstream?.nodeName
                    }
                    guard latestNode == subscriptionNode else {
                        self.proxyTests[current.id] = nil
                        return
                    }
                }
                self.proxyTests[current.id] = outcome
            }
        } catch {
            proxyTests[proxy.id] = .failure(DisplayText.describe(error))
        }
    }

    func cancelProxyTest(_ id: UUID) {
        proxyTestTasks.removeValue(forKey: id)?.cancel()
        proxyTests[id] = nil
    }

    func nodeTestState(subscriptionID: UUID, node: SubscriptionNode) -> ProxyTestState? {
        probeState.nodeTestState(subscriptionID: subscriptionID, node: node)
    }

    func isTestingNodes(subscriptionID: UUID) -> Bool {
        probeState.isTestingNodes(subscriptionID: subscriptionID)
    }

    /// 一次启动整批请求，完成一个就显示一个；打开节点选择器不会自动拨测。
    func testNodes(_ nodes: [SubscriptionNode], subscriptionID: UUID) {
        guard let current = try? workspace.subscriptions.record(id: subscriptionID) else { return }
        let currentByID = Dictionary(current.nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let willStartImmediately = (nodeTestTasks[subscriptionID] == nil)
        var queuedNodes: [SubscriptionNode] = []
        var queuedIDs = Set<UUID>()
        var updatedNodeTests = probeState.nodeTests
        var changed = false

        for node in nodes where currentByID[node.id] == node {
            let key = NodeTestKey(subscriptionID: subscriptionID, nodeID: node.id)
            guard updatedNodeTests[key] != .running,
                  updatedNodeTests[key] != .queued,
                  queuedIDs.insert(node.id).inserted else { continue }
            queuedNodes.append(node)
            if !willStartImmediately {
                updatedNodeTests[key] = .queued
                changed = true
            }
        }
        if !queuedNodes.isEmpty {
            nodeTestQueue[subscriptionID, default: []].append(contentsOf: queuedNodes)
        }
        if changed {
            probeState.nodeTests = updatedNodeTests
        }
        startQueuedNodeTests()
    }

    func cancelNodeTests(subscriptionID: UUID) {
        nodeTestQueue[subscriptionID] = nil
        nodeTestRuns[subscriptionID] = nil
        nodeTestFlushTasks.removeValue(forKey: subscriptionID)?.cancel()
        nodeTestPendingBuffers[subscriptionID] = nil
        // 等旧批次清理完再启动重试，避免连续取消累积后台辅助进程。
        nodeTestTasks[subscriptionID]?.cancel()
        let filtered = probeState.nodeTests.filter {
            $0.key.subscriptionID != subscriptionID || ($0.value != .running && $0.value != .queued)
        }
        if filtered != probeState.nodeTests {
            probeState.nodeTests = filtered
        }
        startQueuedNodeTests()
    }

    private func startQueuedNodeTests() {
        var startedBatches: [(subscriptionID: UUID, run: UUID, nodes: [SubscriptionNode], nodesByID: [UUID: SubscriptionNode])] = []
        var updatedNodeTests = probeState.nodeTests
        var changed = false

        for subscriptionID in Array(nodeTestQueue.keys) where nodeTestTasks[subscriptionID] == nil {
            guard let nodes = nodeTestQueue.removeValue(forKey: subscriptionID), !nodes.isEmpty else { continue }
            let run = UUID()
            let nodesByID = Dictionary(nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            nodeTestRuns[subscriptionID] = run
            for node in nodes {
                let key = NodeTestKey(subscriptionID: subscriptionID, nodeID: node.id)
                if updatedNodeTests[key] != .running {
                    updatedNodeTests[key] = .running
                    changed = true
                }
            }
            startedBatches.append((subscriptionID, run, nodes, nodesByID))
        }

        if changed {
            probeState.nodeTests = updatedNodeTests
        }

        let tester = nodeBatchTester
        let batchPolicy = workspace.hostVPNPolicy
        for batch in startedBatches {
            let subscriptionID = batch.subscriptionID
            let run = batch.run
            let nodes = batch.nodes
            let nodesByID = batch.nodesByID
            nodeTestTasks[subscriptionID] = Task { @MainActor [weak self] in
                var failure: ProxyTestState?
                do {
                    try await tester(nodes) { [weak self] id, result in
                        await self?.receiveNodeTest(result, nodeID: id, nodesByID: nodesByID,
                                                    subscriptionID: subscriptionID, run: run,
                                                    batchPolicy: batchPolicy)
                    }
                } catch is CancellationError { }
                catch { failure = .failure(DisplayText.describe(error)) }
                guard let self else { return }
                self.nodeTestTasks[subscriptionID] = nil
                if self.nodeTestRuns[subscriptionID] == run {
                    self.nodeTestFlushTasks.removeValue(forKey: subscriptionID)?.cancel()
                    self.flushPendingNodeTests(for: subscriptionID, expectedRun: run, expectedPolicy: batchPolicy)
                    self.nodeTestRuns[subscriptionID] = nil
                    let currentNodeTests = self.probeState.nodeTests
                    let hasRemainingRunning = nodes.contains {
                        currentNodeTests[NodeTestKey(subscriptionID: subscriptionID, nodeID: $0.id)] == .running
                    }
                    if hasRemainingRunning {
                        let policyUnchanged = (self.workspace.hostVPNPolicy == batchPolicy)
                        let latest = policyUnchanged ? (try? self.workspace.subscriptions.record(id: subscriptionID)) : nil
                        let latestByID = latest.map {
                            Dictionary($0.nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                        } ?? [:]
                        var finalNodeTests = currentNodeTests
                        var finalChanged = false
                        for node in nodes {
                            let key = NodeTestKey(subscriptionID: subscriptionID, nodeID: node.id)
                            if finalNodeTests[key] == .running {
                                let nextState: ProxyTestState? = (policyUnchanged && latestByID[node.id] == node) ? failure : nil
                                if finalNodeTests[key] != nextState {
                                    finalNodeTests[key] = nextState
                                    finalChanged = true
                                }
                            }
                        }
                        if finalChanged {
                            self.probeState.nodeTests = finalNodeTests
                        }
                    }
                }
                self.startQueuedNodeTests()
            }
        }
    }

    private func receiveNodeTest(
        _ result: Result<ProxyConnectionResult, Error>,
        nodeID: UUID,
        nodesByID: [UUID: SubscriptionNode],
        subscriptionID: UUID,
        run: UUID,
        batchPolicy: HostVPNPolicy
    ) {
        guard nodeTestRuns[subscriptionID] == run, nodesByID[nodeID] != nil else { return }
        let key = NodeTestKey(subscriptionID: subscriptionID, nodeID: nodeID)
        guard probeState.nodeTests[key] == .running else { return }

        var buffer = nodeTestPendingBuffers[subscriptionID] ?? PendingNodeTestBuffer(
            run: run,
            policy: batchPolicy,
            nodesByID: nodesByID,
            results: [:]
        )
        guard buffer.run == run, buffer.policy == batchPolicy else { return }
        buffer.results[nodeID] = result
        nodeTestPendingBuffers[subscriptionID] = buffer

        if nodeTestFlushTasks[subscriptionID] == nil {
            nodeTestFlushTasks[subscriptionID] = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(80))
                guard !Task.isCancelled, let self else { return }
                self.nodeTestFlushTasks[subscriptionID] = nil
                self.flushPendingNodeTests(for: subscriptionID, expectedRun: run, expectedPolicy: batchPolicy)
            }
        }
    }

    private func flushPendingNodeTests(for subscriptionID: UUID, expectedRun: UUID, expectedPolicy: HostVPNPolicy) {
        guard nodeTestRuns[subscriptionID] == expectedRun,
              let buffer = nodeTestPendingBuffers.removeValue(forKey: subscriptionID),
              buffer.run == expectedRun,
              buffer.policy == expectedPolicy,
              !buffer.results.isEmpty else {
            return
        }
        let policyUnchanged = (workspace.hostVPNPolicy == expectedPolicy)
        let latest = policyUnchanged ? (try? workspace.subscriptions.record(id: subscriptionID)) : nil
        let latestByID = latest.map {
            Dictionary($0.nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        } ?? [:]

        var updated = probeState.nodeTests
        var changed = false
        for (nodeID, result) in buffer.results {
            guard let node = buffer.nodesByID[nodeID] else { continue }
            let key = NodeTestKey(subscriptionID: subscriptionID, nodeID: nodeID)
            guard updated[key] == .running else { continue }
            // 刷新、删除、外部 CLI 修改节点或切换宿主机 VPN 策略后，旧批次延迟不能覆盖新状态。
            let nextState: ProxyTestState?
            if policyUnchanged && latestByID[nodeID] == node {
                switch result {
                case .success(let value): nextState = .success(value)
                case .failure(let error): nextState = .failure(DisplayText.describe(error))
                }
            } else {
                nextState = nil
            }
            if updated[key] != nextState {
                updated[key] = nextState
                changed = true
            }
        }
        if changed {
            probeState.nodeTests = updated
        }
    }

    /// `allowExistingPassword` 为 `true` 时，空密码表示保留已有钥匙串密码；
    /// 编辑态若通过粘贴覆盖了认证账号但未提供新密码，调用方须传 `false` 以防新账号静默沿用旧密码。
    func saveProxyValidated(
        _ draft: ProxySettings,
        password: String?,
        isNew: Bool,
        allowExistingPassword: Bool = true
    ) async throws {
        var checked = draft
        if case .custom(let json) = draft.upstream {
            let normalized = try await Task.detached { try CustomOutbound.checked(json) }.value
            checked.upstream = .custom(normalized)
        }
        try saveProxy(checked, password: password, isNew: isNew, allowExistingPassword: allowExistingPassword)
    }

    func saveProxy(
        _ draft: ProxySettings,
        password: String?,
        isNew: Bool,
        allowExistingPassword: Bool = true
    ) throws {
        var proxy = draft
        proxy.name = proxy.name.trimmingCharacters(in: .whitespacesAndNewlines)
        proxy.host = proxy.host.trimmingCharacters(in: .whitespacesAndNewlines)
        proxy.username = proxy.username?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !proxy.name.isEmpty else { throw ProxyManagementError.emptyName }
        if proxy.username?.isEmpty == true { throw ProxyManagementError.emptyUsername }
        try workspace.validateProxyChain(proxy)
        if case .custom(let json) = proxy.upstream {
            proxy.upstream = .custom(try CustomOutbound.encoded(CustomOutbound.parse(json)))
        }
        // 仅在编辑已有且开启了认证的代理时读取旧密码，避免无认证代理触碰钥匙串。
        let existing = isNew ? nil : try workspace.proxies.record(id: proxy.id)
        let previous: String? = existing?.username?.isEmpty == false
            ? try credentials.password(forKey: proxy.credentialKey)
            : nil
        let next: String?
        if proxy.username == nil {
            next = nil
        } else if let password {
            next = password
        } else {
            next = allowExistingPassword ? previous : nil
        }
        if proxy.username != nil, next?.isEmpty != false { throw ProxyManagementError.missingPassword }
        try withProxyPassword(next, previous: previous, key: proxy.credentialKey) {
            if isNew { try workspace.insertProxy(proxy) }
            else { try workspace.updateProxy(proxy) }
        }
        cancelProxyTest(proxy.id)
        // 只改密码时记录不变，reload 看不出来；以它为前置的出口要在这里取消。
        for exit in proxies where exit.upstream?.proxyID == proxy.id { cancelProxyTest(exit.id) }
        reload()
        selection = .proxy(proxy.id)
    }

    func deleteProxy(_ proxy: ProxySettings, detachReferences: Bool = false) throws {
        var clearedUpstreamIDs: [UUID] = []
        let removed: ProxySettings
        if detachReferences {
            var detachedProfiles: [UUID: Profile] = [:]
            if try workspace.profiles.all().contains(where: { $0.proxyID == proxy.id }) {
                try workspace.profiles.mutateAll { records in
                    for index in records.indices where records[index].proxyID == proxy.id {
                        detachedProfiles[records[index].id] = records[index]
                        records[index].setOutbound(.direct(bypassSystemProxy: false))
                        records[index].followProxyLanguages = false
                        records[index].followProxyTimeZone = false
                    }
                }
            }
            do {
                let (deletedProxy, affected) = try workspace.proxies.mutateAll { records -> (ProxySettings, [UUID]) in
                    guard let index = records.firstIndex(where: { $0.id == proxy.id }) else {
                        throw RepositoryError.notFound(proxy.id)
                    }
                    var affected: [UUID] = []
                    for i in records.indices where records[i].upstream?.proxyID == proxy.id {
                        records[i].upstream = nil
                        affected.append(records[i].id)
                    }
                    let target = records.remove(at: index)
                    return (target, affected)
                }
                removed = deletedProxy
                clearedUpstreamIDs = affected
            } catch {
                // 若代理已被外部进程删除，不再把环境回滚指向不存在的代理；其他失败仅定点恢复出站与区域跟随字段。
                if !detachedProfiles.isEmpty, (error as? RepositoryError) != .notFound(proxy.id) {
                    try? workspace.profiles.mutateAll { records in
                        for index in records.indices {
                            guard let original = detachedProfiles[records[index].id],
                                  records[index].outbound == .direct(bypassSystemProxy: false) else {
                                continue
                            }
                            records[index].setOutbound(original.outbound)
                            records[index].followProxyLanguages = original.followProxyLanguages
                            records[index].followProxyTimeZone = original.followProxyTimeZone
                        }
                    }
                }
                throw error
            }
        } else {
            // 使用最新磁盘记录，避免侧边栏尚未刷新时删除仍被环境引用的代理。
            let users = try workspace.profiles.all().filter { $0.proxyID == proxy.id }
            guard users.isEmpty else { throw ProxyManagementError.inUse(users.map(\.name)) }
            try beforeDeleteProxyLock?()
            // 在删除的同一把文件锁内原子核验下游前置引用并删除，避免锁外预检与锁内删除之间的窗口。
            removed = try workspace.proxies.delete(id: proxy.id) { records in
                let exits = records.filter { $0.upstream?.proxyID == proxy.id }
                guard exits.isEmpty else { throw ProxyManagementError.usedAsUpstream(exits.map(\.name)) }
            }
        }
        // 仅在被删代理实际启用过认证时清理钥匙串密码，避免无认证代理触发聚合 vault 读取弹窗或因拒签阻断删除。
        if removed.username?.isEmpty == false {
            try? credentials.removePassword(forKey: removed.credentialKey)
        }
        cancelProxyTest(proxy.id)
        for id in clearedUpstreamIDs { cancelProxyTest(id) }
        reload()
    }

    /// 元数据保存失败时恢复原凭据，不能留下“旧配置 + 新密码”。
    private func withProxyPassword(_ password: String?, previous: String?, key: String, write: () throws -> Void) throws {
        func set(_ value: String?) throws {
            if let value { try credentials.setPassword(value, forKey: key) }
            else { try credentials.removePassword(forKey: key) }
        }
        if password != previous { try set(password) }
        do {
            try write()
        } catch {
            let writeError = error
            if password != previous {
                do { try set(previous) }
                catch { throw ProxyManagementError.credentialRollbackFailed }
            }
            throw writeError
        }
    }

    // MARK: - 订阅

    /// 与命令行 `sub add` 一致：订阅网址先拉取成功再保存；直接粘贴的节点链接先解析成功，原文存成本机文件，订阅地址指向它。
    /// 混着不支持的协议时导入其余节点，并提示跳过了哪些。
    func addSubscription(name: String, input: String) async throws {
        let id = UUID()
        let url: URL
        let result: SubscriptionParseResult
        if let remote = InlineSubscription.subscriptionURL(from: input) {
            url = remote
            result = try await SubscriptionFetcher().fetchResult(from: remote)
        } else {
            let stored = try InlineSubscription.store(input, id: id, in: workspace.root)
            url = stored.url
            result = stored.result
        }
        let subscription = Subscription(id: id, name: name, url: url, updatedAt: Date(), nodes: result.nodes)
        do {
            try workspace.subscriptions.insert(subscription)
        } catch {
            InlineSubscription.remove(url, in: workspace.root)
            throw error
        }
        reload()
        selection = .subscription(subscription.id)
        if result.skippedCount > 0 {
            message = Message(title: L10n.text("已添加「%@」", name), detail: DisplayText.importSummary(result))
        }
    }

    /// 只改显示名称：订阅来源、已缓存的节点和环境绑定（按订阅 ID 引用）都不动，刷新订阅也只替换节点，所以新名称会一直保留。
    @discardableResult
    func renameSubscription(_ subscription: Subscription, to newName: String) throws -> String {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        try workspace.subscriptions.mutate(id: subscription.id) { $0.name = trimmed }
        reload()
        return trimmed
    }

    /// 订阅是不是直接粘贴的节点链接（保存在本机）。
    func isInline(_ subscription: Subscription) -> Bool {
        InlineSubscription.isInline(subscription.url, in: workspace.root)
    }

    func refresh(_ subscription: Subscription) {
        guard !refreshing.contains(subscription.id) else { return }
        refreshing.insert(subscription.id)
        Task {
            defer { refreshing.remove(subscription.id) }
            do {
                let result = try await SubscriptionFetcher().fetchResult(from: subscription.url)
                let nodes = result.nodes
                // 拉取期间记录可能在别处被改动或删除：以文件里的最新记录为准，只换节点。
                guard var latest = try workspace.subscriptions.record(id: subscription.id) else { return }
                // 订阅这次返回的内容里没有节点（服务器偶尔返回空内容）：不拿空列表覆盖已有节点，否则绑定它们的环境全部失效。
                if nodes.isEmpty, !latest.nodes.isEmpty {
                    message = Message(title: L10n.text("刷新「%@」没有拿到节点", subscription.name),
                                      detail: L10n.text("订阅这次返回的内容里没有可用节点，保留原来的 %lld 个节点。", latest.nodes.count))
                    return
                }
                latest.nodes = nodes
                latest.updatedAt = Date()
                try workspace.subscriptions.update(latest)
                reload()
                if result.skippedCount > 0 {
                    message = Message(title: L10n.text("已更新「%@」", latest.name), detail: DisplayText.importSummary(result))
                }
            } catch {
                report(L10n.text("刷新「%@」失败", subscription.name), error)
            }
        }
    }

    func refreshAllSubscriptions() {
        subscriptions.forEach(refresh)
    }

    func delete(_ subscription: Subscription) {
        do {
            let users = try workspace.profiles.all().filter { $0.subscriptionID == subscription.id }
            let exits = try workspace.proxies(usingSubscriptionID: subscription.id)
            guard users.isEmpty, exits.isEmpty else {
                message = Message(
                    title: L10n.text("订阅「%@」还在使用", subscription.name),
                    detail: L10n.text("以下环境或代理仍引用此订阅：%@。请先更换出站或前置连接。",
                                      (users.map(\.name) + exits.map(\.name)).joined(separator: L10n.text("、")))
                )
                return
            }
            try workspace.subscriptions.delete(id: subscription.id)
            InlineSubscription.remove(subscription.url, in: workspace.root)
            reload()
        } catch {
            report(L10n.text("删除订阅「%@」失败", subscription.name), error)
        }
    }
}
