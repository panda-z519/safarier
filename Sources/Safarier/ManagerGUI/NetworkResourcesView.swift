import SwiftUI
import SafarierCore

/// 独立的「代理与订阅」管理工作台：单一数据源驱动 Tab 切换，复用共享选中行与当前配色。
struct NetworkResourcesView: View {
    enum Tab: Hashable, Sendable {
        case proxies
        case subscriptions
    }

    @ObservedObject var model: ManagerModel
    @Environment(\.managerAppearancePalette) private var palette
    /// 仅在 selection == .networkResources（当前分页为空）时记住用户选中的分页。
    @State private var emptySelectionTab: Tab = .proxies

    /// 供视图与单元测试共用的分页解析逻辑：用户手动切到空分页（`.networkResources`）时忠实保持所选分页，不强行弹回。
    static func resolvedTab(selection: ManagerModel.Selection?, emptyTab: Tab) -> Tab {
        switch selection {
        case .proxy:
            return .proxies
        case .subscription:
            return .subscriptions
        case .networkResources, .profile, .extensions, nil:
            return emptyTab
        }
    }

    private var activeTab: Tab {
        Self.resolvedTab(selection: model.selection, emptyTab: emptySelectionTab)
    }

    private var tabBinding: Binding<Tab> {
        Binding(
            get: { activeTab },
            set: { next in
                emptySelectionTab = next
                switch next {
                case .proxies:
                    model.selection = activeProxy.map { .proxy($0.id) } ?? .networkResources
                case .subscriptions:
                    model.selection = activeSubscription.map { .subscription($0.id) } ?? .networkResources
                }
            }
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Rectangle()
                .fill(palette.borderColor)
                .frame(height: 1)
            if model.hostVPNBannerPresentation.isVisible {
                HostVPNStatusBannerView(presentation: model.hostVPNBannerPresentation) { nextPolicy in
                    model.setHostVPNPolicy(nextPolicy)
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 6)
            }
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .themedWindowBackground()
        .navigationTitle("代理与订阅")
        .navigationSubtitle(L10n.text("%lld 个代理 · %lld 个订阅", model.proxies.count, model.subscriptions.count))
        .onAppear { syncEmptySelectionTab(with: model.selection) }
        .onChange(of: model.selection) { _, next in syncEmptySelectionTab(with: next) }
    }

    private func syncEmptySelectionTab(with selection: ManagerModel.Selection?) {
        switch selection {
        case .proxy: emptySelectionTab = .proxies
        case .subscription: emptySelectionTab = .subscriptions
        default: break
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            if !model.profiles.isEmpty {
                WorkspaceTopBarButton(
                    style: .back,
                    title: L10n.text("返回环境"),
                    systemImage: "chevron.left"
                ) {
                    model.toggleNetworkResources()
                }
                .help("返回环境列表")
            }

            Picker("网络资源", selection: tabBinding) {
                Text(L10n.text("独立代理（%lld）", model.proxies.count)).tag(Tab.proxies)
                Text(L10n.text("订阅（%lld）", model.subscriptions.count)).tag(Tab.subscriptions)
            }
            .pickerStyle(.segmented)
            .controlSize(.regular)
            .labelsHidden()
            .frame(maxWidth: 260)

            Spacer(minLength: 8)

            if activeTab == .proxies {
                WorkspaceTopBarButton(
                    style: .primary,
                    title: L10n.text("添加代理"),
                    systemImage: "plus"
                ) {
                    model.sheet = .newProxy
                }
            } else {
                if model.subscriptions.count > 1 {
                    WorkspaceTopBarButton(
                        style: .secondary,
                        title: L10n.text("刷新全部"),
                        systemImage: "arrow.clockwise",
                        showsProgress: !model.refreshing.isEmpty,
                        disabled: !model.refreshing.isEmpty
                    ) {
                        model.refreshAllSubscriptions()
                    }
                }
                WorkspaceTopBarButton(
                    style: .primary,
                    title: L10n.text("添加订阅"),
                    systemImage: "plus"
                ) {
                    model.sheet = .newSubscription
                }
            }
        }
        .workspaceTopBarChrome()
    }

    @ViewBuilder
    private var content: some View {
        switch activeTab {
        case .proxies:
            if model.proxies.isEmpty {
                ContentUnavailableView {
                    Label("还没有代理", systemImage: "network")
                } description: {
                    Text("统一管理 HTTP / SOCKS5 独立代理和前置连接，供多个环境按需选用。")
                } actions: {
                    Button("添加代理…") { model.sheet = .newProxy }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                splitPane(list: { proxyList }) {
                    if let proxy = activeProxy {
                        ProxyDetailView(model: model, proxy: proxy)
                            .id(proxy.id)
                    } else {
                        ContentUnavailableView("选择代理", systemImage: "network", description: Text("在左侧列表里选择要查看的独立代理。"))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }

        case .subscriptions:
            if model.subscriptions.isEmpty {
                ContentUnavailableView {
                    Label("还没有订阅", systemImage: "antenna.radiowaves.left.and.right")
                } description: {
                    Text("添加订阅链接、节点链接或 Clash YAML，批量测速并在环境里选择节点。")
                } actions: {
                    Button("添加订阅…") { model.sheet = .newSubscription }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                splitPane(list: { subscriptionList }) {
                    if let subscription = activeSubscription {
                        SubscriptionDetailView(model: model, subscription: subscription)
                            .id(subscription.id)
                    } else {
                        ContentUnavailableView("选择订阅", systemImage: "antenna.radiowaves.left.and.right", description: Text("在左侧列表里选择要查看的订阅。"))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
    }

    /// 统一的左右分栏骨架（228pt 列表 + 1pt 分割线 + 详情区）。
    private func splitPane<ListContent: View, DetailContent: View>(
        @ViewBuilder list: () -> ListContent,
        @ViewBuilder detail: () -> DetailContent
    ) -> some View {
        HStack(spacing: 0) {
            list()
                .frame(width: 228)
            Rectangle()
                .fill(palette.borderColor)
                .frame(width: 1)
            detail()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var proxyList: some View {
        ScrollView {
            LazyVStack(spacing: 4) {
                ForEach(model.proxies) { proxy in
                    let isSelected = activeProxy?.id == proxy.id
                    SelectableSidebarRow(isSelected: isSelected, verticalPadding: 7) {
                        model.selection = .proxy(proxy.id)
                    } content: {
                        HStack(spacing: 10) {
                            Image(systemName: "network")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(isSelected ? palette.selectedRowText : palette.accentColor)
                                .frame(width: 28, height: 28)
                                .background(
                                    RoundedRectangle(cornerRadius: 7)
                                        .fill(isSelected ? Color.white.opacity(0.18) : palette.accentColor.opacity(0.12))
                                )
                            VStack(alignment: .leading, spacing: 2) {
                                Text(proxy.name)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(isSelected ? palette.selectedRowText : palette.primaryText)
                                    .lineLimit(1)
                                Text(verbatim: "\(DisplayText.proxyKind(proxy.kind)) · \(proxy.host):\(proxy.port)")
                                    .font(.system(size: 11))
                                    .foregroundStyle(isSelected ? palette.selectedRowSubtitle : palette.secondaryText)
                                    .lineLimit(1)
                                ProxySidebarLatencyBadge(probeState: model.probeState, proxyID: proxy.id)
                            }
                            Spacer(minLength: 0)
                        }
                    }
                    .contextMenu {
                        Button("编辑代理…") { model.sheet = .editProxy(proxy) }
                        Button("删除代理…", role: .destructive) { model.requestDeleteProxy(proxy) }
                    }
                }
            }
            .padding(10)
        }
        .background(palette.usesSystemChrome ? Color.clear : palette.sidebarBackground)
    }

    private var subscriptionList: some View {
        ScrollView {
            LazyVStack(spacing: 4) {
                ForEach(model.subscriptions) { subscription in
                    let isSelected = activeSubscription?.id == subscription.id
                    let refreshing = model.refreshing.contains(subscription.id)
                    SelectableSidebarRow(isSelected: isSelected, verticalPadding: 7) {
                        model.selection = .subscription(subscription.id)
                    } content: {
                        HStack(spacing: 10) {
                            Image(systemName: "antenna.radiowaves.left.and.right")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 28, height: 28)
                                .background(RoundedRectangle(cornerRadius: 7).fill(Color.indigo.gradient))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(subscription.name)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(isSelected ? palette.selectedRowText : palette.primaryText)
                                    .lineLimit(1)
                                Text(L10n.text("%lld 个节点", subscription.nodes.count))
                                    .font(.system(size: 11))
                                    .foregroundStyle(isSelected ? palette.selectedRowSubtitle : palette.secondaryText)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                            if refreshing {
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .contextMenu {
                        Button("刷新订阅") { model.refresh(subscription) }
                        Button("重命名订阅…") { model.sheet = .renameSubscription(subscription) }
                        Divider()
                        Button("删除订阅…", role: .destructive) { model.confirmation = .deleteSubscription(subscription) }
                    }
                }
            }
            .padding(10)
        }
        .background(palette.usesSystemChrome ? Color.clear : palette.sidebarBackground)
    }

    private var activeProxy: ProxySettings? {
        if case .proxy(let id) = model.selection, let proxy = model.proxy(id) {
            return proxy
        }
        return model.proxies.first
    }

    private var activeSubscription: Subscription? {
        if case .subscription(let id) = model.selection, let subscription = model.subscription(id) {
            return subscription
        }
        return model.subscriptions.first
    }
}

/// 仅订阅 `probeState` 的独立代理侧栏延迟徽章，避免测速期间整张列表重绘。
private struct ProxySidebarLatencyBadge: View {
    @ObservedObject var probeState: ManagerProbeState
    let proxyID: UUID

    var body: some View {
        if let testState = probeState.proxyTests[proxyID] {
            ProxyLatencyView(state: testState)
                .font(.caption2)
        }
    }
}
