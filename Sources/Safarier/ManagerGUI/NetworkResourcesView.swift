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
    @State private var listSearchQuery = ""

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
                VStack(alignment: .leading, spacing: 6) {
                    HostVPNStatusBannerView(presentation: model.hostVPNBannerPresentation) { nextPolicy in
                        model.setHostVPNPolicy(nextPolicy)
                    }
                    if activeTab == .proxies,
                       let proxy = activeProxy,
                       proxy.upstream == nil,
                       isLoopbackHost(proxy.host) {
                        HStack(spacing: 6) {
                            Image(systemName: "info.circle")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(L10n.text("当前选中的本地回环代理（%@）直接连接本机端口，不受自动绕过物理网卡策略影响。", proxy.host))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.horizontal, 6)
                    }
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
        .onChange(of: activeTab) { listSearchQuery = "" }
    }

    private func syncEmptySelectionTab(with selection: ManagerModel.Selection?) {
        switch selection {
        case .proxy: emptySelectionTab = .proxies
        case .subscription: emptySelectionTab = .subscriptions
        default: break
        }
    }

    private var topBar: some View {
        let tabItems = [
            WorkspaceSegmentedTabItem(
                tab: Tab.proxies,
                title: L10n.text("独立代理（%lld）", model.proxies.count)
            ),
            WorkspaceSegmentedTabItem(
                tab: Tab.subscriptions,
                title: L10n.text("订阅（%lld）", model.subscriptions.count)
            ),
        ]

        let trailingActions = HStack(spacing: 8) {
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

        return ViewThatFits(in: .horizontal) {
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

                WorkspaceSegmentedTabBar(
                    accessibilityLabel: L10n.text("网络资源"),
                    items: tabItems,
                    selection: tabBinding
                )

                Spacer(minLength: 8)

                trailingActions
            }

            VStack(alignment: .leading, spacing: 8) {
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
                    Spacer(minLength: 8)
                    trailingActions
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    WorkspaceSegmentedTabBar(
                    accessibilityLabel: L10n.text("网络资源"),
                    items: tabItems,
                    selection: tabBinding
                )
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

    /// 根据详情区可用宽度计算代理/订阅左列表宽度：宽窗保持 260pt，窄窗平滑压缩，确保左右栏与分割线之和严格不超出可用宽度。
    static func resolvedSplitListWidth(for availableWidth: CGFloat) -> CGFloat {
        let safeWidth = max(0, floor(availableWidth))
        guard safeWidth > 1 else { return 0 }
        if safeWidth >= 660 {
            return 260
        }
        return min(260, max(180, floor(safeWidth * 0.36)), max(0, safeWidth - 1))
    }

    /// 统一的左右分栏骨架：基于实际可用宽度分配左右两栏，避免内部表/表单固有宽度反推撑大主窗口。
    private func splitPane<ListContent: View, DetailContent: View>(
        @ViewBuilder list: () -> ListContent,
        @ViewBuilder detail: () -> DetailContent
    ) -> some View {
        let listView = list()
        let detailView = detail()
        return GeometryReader { proxy in
            let availableWidth = max(0, floor(proxy.size.width))
            let listWidth = Self.resolvedSplitListWidth(for: availableWidth)
            let detailWidth = max(0, availableWidth - listWidth - 1)
            HStack(spacing: 0) {
                listView
                    .frame(width: listWidth, alignment: .topLeading)
                    .frame(maxHeight: .infinity)
                    .clipped()
                Rectangle()
                    .fill(palette.borderColor)
                    .frame(width: 1)
                detailView
                    .frame(width: detailWidth, alignment: .topLeading)
                    .frame(maxHeight: .infinity)
                    .clipped()
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
        }
    }

    private var filteredProxies: [ProxySettings] {
        let query = listSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return model.proxies }
        return model.proxies.filter { proxy in
            proxy.name.localizedCaseInsensitiveContains(query)
                || proxy.host.localizedCaseInsensitiveContains(query)
                || "\(proxy.port)".contains(query)
        }
    }

    private var filteredSubscriptions: [Subscription] {
        let query = listSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return model.subscriptions }
        return model.subscriptions.filter { sub in
            sub.name.localizedCaseInsensitiveContains(query)
                || sub.url.absoluteString.localizedCaseInsensitiveContains(query)
                || sub.nodes.contains(where: { $0.name.localizedCaseInsensitiveContains(query) })
        }
    }

    private func isLoopbackHost(_ host: String) -> Bool {
        let lowered = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lowered == "127.0.0.1" || lowered == "localhost" || lowered == "::1" || lowered == "[::1]"
    }

    private var listSearchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5))
                .foregroundStyle(palette.tertiaryText)
            TextField(activeTab == .proxies ? L10n.text("搜索代理…") : L10n.text("搜索订阅或节点…"), text: $listSearchQuery)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
            if !listSearchQuery.isEmpty {
                Button { listSearchQuery = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.tertiaryText)
                }
                .buttonStyle(.plain)
                .help(L10n.text("清空搜索"))
                .accessibilityLabel(L10n.text("清空搜索"))
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 28)
        .background(RoundedRectangle(cornerRadius: 7).fill(palette.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(palette.borderColor, lineWidth: 1))
        .padding(.horizontal, 10)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }

    private var proxyList: some View {
        VStack(spacing: 0) {
            listSearchBar
            ScrollViewReader { scrollProxy in
                ScrollView {
                    LazyVStack(spacing: 4) {
                        if filteredProxies.isEmpty {
                            Text("无匹配代理")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 24)
                        }
                        ForEach(filteredProxies) { proxy in
                            let isSelected = activeProxy?.id == proxy.id
                            let usageCount = model.profiles(using: proxy).count
                            SelectableSidebarRow(isSelected: isSelected, verticalPadding: 7) {
                                model.selection = .proxy(proxy.id)
                            } content: {
                                HStack(spacing: 10) {
                                    Image(systemName: proxy.upstream == nil ? "network" : "link.circle")
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(isSelected ? palette.selectedRowText : palette.accentColor)
                                        .frame(width: 28, height: 28)
                                        .background(
                                            RoundedRectangle(cornerRadius: 7)
                                                .fill(isSelected ? Color.white.opacity(0.18) : palette.accentColor.opacity(0.12))
                                        )
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 4) {
                                            Text(proxy.name)
                                                .font(.system(size: 12.5, weight: .medium))
                                                .foregroundStyle(isSelected ? palette.selectedRowText : palette.primaryText)
                                                .lineLimit(1)
                                                .layoutPriority(1)
                                            if proxy.upstream != nil {
                                                Text("两跳")
                                                    .font(.system(size: 9.5, weight: .semibold))
                                                    .foregroundStyle(isSelected ? palette.selectedPillText : palette.secondaryText)
                                                    .padding(.horizontal, 4)
                                                    .padding(.vertical, 1)
                                                    .background(Capsule().fill(isSelected ? palette.selectedPillBackground : palette.cardSecondaryBackground))
                                                    .fixedSize()
                                            }
                                        }
                                        HStack(spacing: 4) {
                                            Text(DisplayText.proxyKind(proxy.kind))
                                                .font(.system(size: 9.5, weight: .medium))
                                                .foregroundStyle(isSelected ? palette.selectedPillText : palette.secondaryText)
                                                .padding(.horizontal, 4)
                                                .padding(.vertical, 0.5)
                                                .background(
                                                    RoundedRectangle(cornerRadius: 3.5)
                                                        .fill(isSelected ? palette.selectedPillBackground : palette.cardSecondaryBackground)
                                                )
                                                .fixedSize()
                                            Text(verbatim: "\(proxy.host):\(proxy.port)")
                                                .font(.system(size: 11))
                                                .monospacedDigit()
                                                .foregroundStyle(isSelected ? palette.selectedRowSubtitle : palette.secondaryText)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                                .layoutPriority(1)
                                        }
                                        HStack(spacing: 6) {
                                            ProxySidebarLatencyBadge(
                                                probeState: model.probeState,
                                                proxyID: proxy.id,
                                                isSelected: isSelected
                                            )
                                            if usageCount > 0 {
                                                Text(L10n.text("%lld 环境", usageCount))
                                                    .font(.system(size: 10, weight: .medium))
                                                    .foregroundStyle(isSelected ? palette.selectedRowSubtitle : palette.tertiaryText)
                                                    .lineLimit(1)
                                            }
                                        }
                                    }
                                    Spacer(minLength: 0)
                                }
                            }
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                            .id(proxy.id)
                            .contextMenu {
                                Button("编辑代理…") { model.sheet = .editProxy(proxy) }
                                Button("删除代理…", role: .destructive) { model.requestDeleteProxy(proxy) }
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 10)
                }
                .onAppear {
                    if let selectedID = activeProxy?.id {
                        scrollProxy.scrollTo(selectedID, anchor: .center)
                    }
                }
                .onChange(of: activeProxy?.id) { _, nextID in
                    guard let nextID else { return }
                    withAnimation(.easeInOut(duration: 0.18)) {
                        scrollProxy.scrollTo(nextID, anchor: .center)
                    }
                }
            }
            .focusable()
            .focusEffectDisabled()
            .onMoveCommand { direction in
                stepSelectProxy(direction: direction == .up ? -1 : (direction == .down ? 1 : 0))
            }
        }
        .background(palette.usesSystemChrome ? Color.clear : palette.sidebarBackground)
    }

    static func steppedSelectionIndex(currentIndex: Int?, count: Int, direction: Int) -> Int? {
        guard direction != 0, count > 0 else { return nil }
        if let currentIndex {
            return min(max(currentIndex + direction, 0), count - 1)
        }
        return direction > 0 ? 0 : count - 1
    }

    private func stepSelectProxy(direction: Int) {
        let currentIndex = activeProxy.flatMap { current in filteredProxies.firstIndex { $0.id == current.id } }
        guard let nextIndex = Self.steppedSelectionIndex(
            currentIndex: currentIndex,
            count: filteredProxies.count,
            direction: direction
        ) else { return }
        model.selection = .proxy(filteredProxies[nextIndex].id)
    }

    private var subscriptionList: some View {
        VStack(spacing: 0) {
            listSearchBar
            ScrollViewReader { scrollProxy in
                ScrollView {
                    LazyVStack(spacing: 4) {
                        if filteredSubscriptions.isEmpty {
                            Text("无匹配订阅")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 24)
                        }
                        ForEach(filteredSubscriptions) { subscription in
                            let isSelected = activeSubscription?.id == subscription.id
                            let refreshing = model.refreshing.contains(subscription.id)
                            let isInline = model.isInline(subscription)
                            let isFile = !isInline && subscription.url.isFileURL
                            let usageCount = model.directProfiles(using: subscription).count + model.proxies(using: subscription).count
                            SelectableSidebarRow(isSelected: isSelected, verticalPadding: 7) {
                                model.selection = .subscription(subscription.id)
                            } content: {
                                HStack(spacing: 10) {
                                    Image(systemName: isInline ? "doc.on.clipboard" : "antenna.radiowaves.left.and.right")
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .frame(width: 28, height: 28)
                                        .background(RoundedRectangle(cornerRadius: 7).fill(Color.indigo.gradient))
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(subscription.name)
                                            .font(.system(size: 12.5, weight: .medium))
                                            .foregroundStyle(isSelected ? palette.selectedRowText : palette.primaryText)
                                            .lineLimit(1)
                                        HStack(spacing: 5) {
                                            Text(L10n.text("%lld 个节点", subscription.nodes.count))
                                                .font(.system(size: 11))
                                                .foregroundStyle(isSelected ? palette.selectedRowSubtitle : palette.secondaryText)
                                                .lineLimit(1)
                                                .layoutPriority(1)
                                            Text(isInline ? L10n.text("粘贴") : (isFile ? L10n.text("文件") : L10n.text("远程")))
                                                .font(.system(size: 9.5, weight: .medium))
                                                .foregroundStyle(isSelected ? palette.selectedPillText : palette.secondaryText)
                                                .padding(.horizontal, 4)
                                                .padding(.vertical, 1)
                                                .background(Capsule().fill(isSelected ? palette.selectedPillBackground : palette.cardSecondaryBackground))
                                                .fixedSize()
                                            if usageCount > 0 {
                                                Text(L10n.text("%lld 占用", usageCount))
                                                    .font(.system(size: 10, weight: .medium))
                                                    .foregroundStyle(isSelected ? palette.selectedRowSubtitle : palette.tertiaryText)
                                                    .lineLimit(1)
                                            }
                                        }
                                    }
                                    Spacer(minLength: 0)
                                    if refreshing {
                                        ProgressView().controlSize(.small)
                                    }
                                }
                            }
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                            .id(subscription.id)
                            .contextMenu {
                                if isInline {
                                    Button("编辑节点内容…") { model.sheet = .editSubscriptionSource(subscription) }
                                } else {
                                    Button("刷新订阅") { model.refresh(subscription) }
                                        .disabled(refreshing)
                                    Button(isFile ? L10n.text("更改文件…") : L10n.text("编辑链接…")) {
                                        model.sheet = .editSubscriptionSource(subscription)
                                    }
                                    .disabled(refreshing)
                                }
                                Button("重命名订阅…") { model.sheet = .renameSubscription(subscription) }
                                Divider()
                                Button("删除订阅…", role: .destructive) { model.requestDeleteSubscription(subscription) }
                                    .disabled(refreshing)
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 10)
                }
                .onAppear {
                    if let selectedID = activeSubscription?.id {
                        scrollProxy.scrollTo(selectedID, anchor: .center)
                    }
                }
                .onChange(of: activeSubscription?.id) { _, nextID in
                    guard let nextID else { return }
                    withAnimation(.easeInOut(duration: 0.18)) {
                        scrollProxy.scrollTo(nextID, anchor: .center)
                    }
                }
            }
            .focusable()
            .focusEffectDisabled()
            .onMoveCommand { direction in
                stepSelectSubscription(direction: direction == .up ? -1 : (direction == .down ? 1 : 0))
            }
        }
        .background(palette.usesSystemChrome ? Color.clear : palette.sidebarBackground)
    }

    private func stepSelectSubscription(direction: Int) {
        let currentIndex = activeSubscription.flatMap { current in filteredSubscriptions.firstIndex { $0.id == current.id } }
        guard let nextIndex = Self.steppedSelectionIndex(
            currentIndex: currentIndex,
            count: filteredSubscriptions.count,
            direction: direction
        ) else { return }
        model.selection = .subscription(filteredSubscriptions[nextIndex].id)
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
/// 高亮蓝底选中行切换为高对比白字胶囊，确保 WCAG AA（>= 4.5:1）可读性。
private struct ProxySidebarLatencyBadge: View {
    @ObservedObject var probeState: ManagerProbeState
    let proxyID: UUID
    let isSelected: Bool

    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.managerAppearancePalette) private var palette

    var body: some View {
        if let testState = probeState.proxyTests[proxyID] {
            if isSelected && controlActiveState == .key {
                selectedLatencyBadge(for: testState)
                    .font(.caption2)
            } else {
                ProxyLatencyView(state: testState)
                    .font(.caption2)
            }
        }
    }

    @ViewBuilder
    private func selectedLatencyBadge(for state: ManagerModel.ProxyTestState) -> some View {
        switch state {
        case .queued:
            Text("等待测试")
                .foregroundStyle(palette.selectedRowSubtitle)
        case .running:
            ProgressView()
                .controlSize(.mini)
                .colorScheme(.dark)
                .help(L10n.text("正在测试延迟…"))
        case .success(let result):
            let indicatorColor: Color = result.duration < 0.5
                ? Color(red: 0.45, green: 0.96, blue: 0.62)
                : (result.duration < 1.5
                   ? Color(red: 1.0, green: 0.82, blue: 0.35)
                   : Color(red: 1.0, green: 0.55, blue: 0.55))
            HStack(spacing: 4) {
                Circle()
                    .fill(indicatorColor)
                    .frame(width: 5, height: 5)
                Text(L10n.text("%lld ms", Int((result.duration * 1000).rounded())))
                    .monospacedDigit()
                    .fontWeight(.medium)
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(Color.black.opacity(0.32)))
            .help(L10n.text("HTTPS 请求耗时 · %@", result.testedAt.formatted(date: .omitted, time: .standard)))
        case .failure(let message):
            Label("失败", systemImage: "exclamationmark.circle.fill")
                .fontWeight(.medium)
                .foregroundStyle(.white)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Capsule().fill(Color(red: 0.72, green: 0.10, blue: 0.10)))
                .help(message)
        }
    }
}
