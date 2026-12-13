import Foundation
import SwiftUI
import SafarierCore
import SafarierNetwork

/// 高频动态探活状态：从 `ManagerModel` 拆出独立发布，避免代理测速、节点测速或网卡出口 IP 刷新触发侧边栏与编辑表单重绘。
@MainActor
final class ManagerProbeState: ObservableObject {
    @Published var proxyTests: [UUID: ManagerModel.ProxyTestState] = [:]
    @Published var nodeTests: [ManagerModel.NodeTestKey: ManagerModel.ProxyTestState] = [:]
    @Published var localNetworkExitIPs: [String: LocalNetworkExitIPState] = [:]
    @Published var isRefreshingLocalNetworks = false

    /// 镜像 `ManagerModel.localNetworkExitIPTask != nil`，保证仅观察 `probeState` 的视图与原有判定完全一致。
    var hasActiveLocalNetworkExitIPTask = false

    func nodeTestState(subscriptionID: UUID, node: SubscriptionNode) -> ManagerModel.ProxyTestState? {
        nodeTests[ManagerModel.NodeTestKey(subscriptionID: subscriptionID, nodeID: node.id)]
    }

    func isTestingNodes(subscriptionID: UUID) -> Bool {
        nodeTests.contains { $0.key.subscriptionID == subscriptionID && ($0.value == .running || $0.value == .queued) }
    }

    /// 供界面读取某物理网卡的公网出口 IP 状态；无后台探测任务时绝不永久停在 `.loading`。
    func localNetworkExitIPState(for service: NetworkServiceState) -> LocalNetworkExitIPState {
        guard service.isOnline else { return .failed }
        if let state = localNetworkExitIPs[service.id] {
            return state
        }
        return (isRefreshingLocalNetworks || hasActiveLocalNetworkExitIPTask) ? .loading : .failed
    }
}
