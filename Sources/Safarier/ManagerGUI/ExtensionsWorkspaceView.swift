import SwiftUI
import SafarierCore

/// 扩展中心已安装页的纯函数响应式布局决策：
/// - 详情区可用宽度 `>= 680pt`（覆盖默认 `1080×700` 主窗下约 `810pt` 详情区及更宽窗口）：左右双栏并排，列表弹性在 `290–380pt`，右侧详情抽屉拿到剩余全部宽（至少 `370pt`）；
/// - 详情区可用宽度 `< 680pt`（如 `860pt` 最小合法窗宽下约 `500–590pt` 详情区）：切换为全宽单栏列表 ↔ 详情面板，彻底杜绝双栏挤压或向右溢出裁切；
/// - 数学上严格满足 `totalWidth <= max(0, floor(availableWidth))`。
struct ExtensionsWorkspaceLayout: Equatable, Sendable {
    enum Mode: Equatable, Sendable {
        case split(listWidth: CGFloat, inspectorWidth: CGFloat)
        case compact(contentWidth: CGFloat)
    }

    static let dividerWidth: CGFloat = 1
    static let splitThresholdWidth: CGFloat = 680
    static let minListWidth: CGFloat = 290
    static let maxListWidth: CGFloat = 380
    static let minInspectorWidth: CGFloat = 370

    let mode: Mode

    static func resolve(availableWidth: CGFloat) -> ExtensionsWorkspaceLayout {
        let safeWidth = max(0, floor(availableWidth))
        guard safeWidth >= splitThresholdWidth else {
            return ExtensionsWorkspaceLayout(mode: .compact(contentWidth: safeWidth))
        }
        let maxAllowedListWidth = max(minListWidth, min(maxListWidth, safeWidth - dividerWidth - minInspectorWidth))
        let preferredListWidth = floor(safeWidth * 0.38)
        let listWidth = min(max(minListWidth, preferredListWidth), maxAllowedListWidth)
        let inspectorWidth = max(0, safeWidth - listWidth - dividerWidth)
        return ExtensionsWorkspaceLayout(mode: .split(listWidth: listWidth, inspectorWidth: inspectorWidth))
    }

    var totalWidth: CGFloat {
        switch mode {
        case .split(let listWidth, let inspectorWidth):
            return listWidth + Self.dividerWidth + inspectorWidth
        case .compact(let contentWidth):
            return contentWidth
        }
    }
}

/// 筛选胶囊条 + 内联搜索框的自适应布局：宽窗单行、窄窗自动折为两行，始终保持子视图结构身份不变以免搜索框失焦。
private struct AdaptiveFilterBarLayout: Layout {
    var singleRowThreshold: CGFloat = 640
    var horizontalSpacing: CGFloat = 10
    var verticalSpacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 2 else {
            return subviews.first?.sizeThatFits(proposal) ?? .zero
        }
        let proposedWidth = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        guard let width = proposedWidth, width > 0 else {
            // 向父容器报告保守最小宽度，避免筛选条反向撑大窗口。
            let pillsHeight = subviews[0].sizeThatFits(ProposedViewSize(width: 240, height: nil)).height
            let searchHeight = subviews[1].sizeThatFits(ProposedViewSize(width: 240, height: nil)).height
            return CGSize(width: 240, height: pillsHeight + verticalSpacing + searchHeight)
        }
        if width >= singleRowThreshold {
            let searchWidth = resolvedSearchWidth(for: width)
            let pillsWidth = max(0, width - searchWidth - horizontalSpacing)
            let h0 = subviews[0].sizeThatFits(ProposedViewSize(width: pillsWidth, height: nil)).height
            let h1 = subviews[1].sizeThatFits(ProposedViewSize(width: searchWidth, height: nil)).height
            return CGSize(width: width, height: max(h0, h1))
        } else {
            let h0 = subviews[0].sizeThatFits(ProposedViewSize(width: width, height: nil)).height
            let h1 = subviews[1].sizeThatFits(ProposedViewSize(width: width, height: nil)).height
            return CGSize(width: width, height: h0 + verticalSpacing + h1)
        }
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else {
            if let first = subviews.first {
                first.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
            }
            return
        }
        if bounds.width >= singleRowThreshold {
            let searchWidth = resolvedSearchWidth(for: bounds.width)
            let pillsWidth = max(0, bounds.width - searchWidth - horizontalSpacing)
            let h0 = subviews[0].sizeThatFits(ProposedViewSize(width: pillsWidth, height: nil)).height
            let h1 = subviews[1].sizeThatFits(ProposedViewSize(width: searchWidth, height: nil)).height
            let y0 = bounds.minY + (bounds.height - h0) / 2
            let y1 = bounds.minY + (bounds.height - h1) / 2
            subviews[0].place(
                at: CGPoint(x: bounds.minX, y: y0),
                proposal: ProposedViewSize(width: pillsWidth, height: h0)
            )
            subviews[1].place(
                at: CGPoint(x: bounds.minX + pillsWidth + horizontalSpacing, y: y1),
                proposal: ProposedViewSize(width: searchWidth, height: h1)
            )
        } else {
            let h0 = subviews[0].sizeThatFits(ProposedViewSize(width: bounds.width, height: nil)).height
            let h1 = subviews[1].sizeThatFits(ProposedViewSize(width: bounds.width, height: nil)).height
            subviews[0].place(
                at: CGPoint(x: bounds.minX, y: bounds.minY),
                proposal: ProposedViewSize(width: bounds.width, height: h0)
            )
            subviews[1].place(
                at: CGPoint(x: bounds.minX, y: bounds.minY + h0 + verticalSpacing),
                proposal: ProposedViewSize(width: bounds.width, height: h1)
            )
        }
    }

    private func resolvedSearchWidth(for totalWidth: CGFloat) -> CGFloat {
        min(220, max(170, floor(totalWidth * 0.28)))
    }
}

/// 独立的「扩展工作台」：与「代理与订阅」工作台 1:1 视觉对称，承载全局扩展管理、兼容性体检详情抽屉、按分组批量编排与按需本机发现。
struct ExtensionsWorkspaceView: View {
    enum InstalledFilter: Hashable, CaseIterable {
        case all
        case global
        case partialProfiles
        case unused
        case upgradable

        var title: String {
            switch self {
            case .all: return L10n.text("全部")
            case .global: return L10n.text("全局启用")
            case .partialProfiles: return L10n.text("部分环境")
            case .unused: return L10n.text("未启用")
            case .upgradable: return L10n.text("有更新")
            }
        }

        var systemImage: String {
            switch self {
            case .all: return "square.grid.2x2"
            case .global: return "globe"
            case .partialProfiles: return "person.2"
            case .unused: return "moon"
            case .upgradable: return "arrow.up.circle"
            }
        }
    }

    @ObservedObject var model: ManagerModel
    @Environment(\.managerAppearancePalette) private var palette
    @State private var pendingRemoval: SafarierExtensionRecord?
    @State private var searchQuery = ""
    @State private var installedFilter: InstalledFilter = .all
    @State private var showsCompactInspector = false

    private var globalEnabledCount: Int {
        model.extensions.filter(\.isEnabledGlobally).count
    }

    var body: some View {
        // 单次派生构建 [UUID: DiscoveredLocalExtension] 查找表，消除筛选计数与卡片渲染期重复 O(E × D) 扫描。
        let upgradableByRecordID = model.upgradableDiscoveredExtensionsByRecordID()
        VStack(spacing: 0) {
            topBar(upgradableCount: upgradableByRecordID.count)
            Rectangle()
                .fill(palette.borderColor)
                .frame(height: 1)
            if let banner = model.extensionBanner {
                extensionSuccessBanner(banner)
                Rectangle()
                    .fill(palette.borderColor)
                    .frame(height: 1)
            }
            content(upgradableByRecordID: upgradableByRecordID)
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
        .themedWindowBackground()
        .navigationTitle("Safari 扩展中心")
        .navigationSubtitle(L10n.text("%lld 个已安装 · %lld 个全局启用", model.extensions.count, globalEnabledCount))
        .onAppear {
            model.refreshUserscriptsDirectoryStatus()
        }
        .onChange(of: model.extensionsWorkspaceTab) { _, nextTab in
            if nextTab != .installed {
                showsCompactInspector = false
            }
        }
        .extensionRemovalConfirmation($pendingRemoval, model: model)
        .extensionConsentSheet(model: model)
    }

    // MARK: - 顶栏（与 NetworkResourcesView.topBar 1:1 对称，宽窗单行、窄窗自动两行并兼容 3 分页）

    private func topBar(upgradableCount: Int) -> some View {
        let tabItems = [
            WorkspaceSegmentedTabItem(
                tab: ExtensionsWorkspaceTab.installed,
                title: upgradableCount > 0
                    ? L10n.text("已安装（%lld · %lld 可升级）", model.extensions.count, upgradableCount)
                    : L10n.text("已安装（%lld）", model.extensions.count)
            ),
            WorkspaceSegmentedTabItem(
                tab: ExtensionsWorkspaceTab.discover,
                title: model.hasCompletedExtensionDiscovery
                    ? L10n.text("发现本机 Safari 扩展（%lld）", model.discoveredExtensions.count)
                    : L10n.text("发现本机 Safari 扩展")
            ),
        ]

        let trailingAction = Group {
            if model.extensionsWorkspaceTab == .installed {
                WorkspaceTopBarButton(
                    style: .primary,
                    title: model.isImportingExtension ? L10n.text("正在导入…") : L10n.text("导入 Safari 扩展…"),
                    systemImage: "plus",
                    showsProgress: model.isImportingExtension,
                    disabled: model.isImportingExtension
                ) {
                    ExtensionImportPanel.present { url in
                        Task { await model.importExtension(from: url) }
                    }
                }
            } else {
                WorkspaceTopBarButton(
                    style: .primary,
                    title: L10n.text("重新扫描"),
                    systemImage: "arrow.clockwise",
                    showsProgress: false,
                    disabled: model.isDiscoveringExtensions
                ) {
                    model.discoverLocalExtensions(force: true)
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
                        model.toggleExtensionsWorkspace()
                    }
                    .help("返回环境列表")
                }

                WorkspaceSegmentedTabBar(
                    accessibilityLabel: L10n.text("扩展工作台"),
                    items: tabItems,
                    selection: $model.extensionsWorkspaceTab
                )

                Spacer(minLength: 8)

                trailingAction
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    if !model.profiles.isEmpty {
                        WorkspaceTopBarButton(
                            style: .back,
                            title: L10n.text("返回环境"),
                            systemImage: "chevron.left"
                        ) {
                            model.toggleExtensionsWorkspace()
                        }
                        .help("返回环境列表")
                    }
                    Spacer(minLength: 8)
                    trailingAction
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    WorkspaceSegmentedTabBar(
                    accessibilityLabel: L10n.text("扩展工作台"),
                    items: tabItems,
                    selection: $model.extensionsWorkspaceTab
                )
                }
            }
        }
        .workspaceTopBarChrome()
    }

    /// 顶部非阻塞式成功提示条：导入或升级后给出清晰反馈，并提供「设为全局启用」快捷入口。
    private func extensionSuccessBanner(_ banner: ExtensionActionBanner) -> some View {
        let quickGlobalTarget: SafarierExtensionRecord? = banner.quickGlobalRecordID.flatMap { id in
            model.extensions.first(where: { $0.id == id && !$0.isEnabledGlobally })
        }
        let infoBlock = HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(palette.positiveBadgeText)

            VStack(alignment: .leading, spacing: 2) {
                Text(banner.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.primaryText)
                if let detail = banner.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(palette.secondaryText)
                        .lineLimit(2)
                }
            }
        }

        let dismissButton = Button {
            model.dismissExtensionBanner()
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(palette.secondaryText)
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("关闭提示")

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                infoBlock
                Spacer(minLength: 8)
                if let target = quickGlobalTarget {
                    Button {
                        model.setExtensionGlobal(target, enabled: true)
                    } label: {
                        Label("设为全局启用", systemImage: "globe")
                            .lineLimit(1)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .fixedSize()
                }
                dismissButton
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    infoBlock
                    Spacer(minLength: 8)
                    dismissButton
                }
                if let target = quickGlobalTarget {
                    Button {
                        model.setExtensionGlobal(target, enabled: true)
                    } label: {
                        Label("设为全局启用", systemImage: "globe")
                            .lineLimit(1)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .fixedSize()
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(palette.positiveBadgeBackground)
    }

    // MARK: - 主内容区

    @ViewBuilder
    private func content(upgradableByRecordID: [UUID: DiscoveredLocalExtension]) -> some View {
        switch model.extensionsWorkspaceTab {
        case .installed:
            installedContent(upgradableByRecordID: upgradableByRecordID)
        case .discover:
            ExtensionDiscoveryView(model: model, pendingRemoval: $pendingRemoval)
        }
    }

    // MARK: - 分页 1：已安装扩展

    @ViewBuilder
    private func installedContent(upgradableByRecordID: [UUID: DiscoveredLocalExtension]) -> some View {
        if model.extensions.isEmpty {
            ContentUnavailableView {
                Label("还没有已安装 Safari 扩展", systemImage: "puzzlepiece.extension")
            } description: {
                Text("可自动发现本机已安装的 Safari 扩展并一键导入，或手动选择 .app、.appex、.zip 或解包扩展目录。")
            } actions: {
                HStack(spacing: 10) {
                    Button {
                        model.extensionsWorkspaceTab = .discover
                    } label: {
                        Label("发现本机 Safari 扩展", systemImage: "magnifyingglass")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)

                    Button {
                        ExtensionImportPanel.present { url in
                            Task { await model.importExtension(from: url) }
                        }
                    } label: {
                        Label("导入扩展…", systemImage: "plus")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .disabled(model.isImportingExtension)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let filtered = filteredInstalledExtensions(upgradableByRecordID: upgradableByRecordID)
            VStack(spacing: 0) {
                installedFilterBar(upgradableByRecordID: upgradableByRecordID)
                Rectangle()
                    .fill(palette.borderColor)
                    .frame(height: 1)

                if filtered.isEmpty {
                    ContentUnavailableView {
                        Label("未找到匹配的已安装扩展", systemImage: "magnifyingglass")
                    } description: {
                        Text("可切换筛选条件或清除搜索关键词以查看全部扩展。")
                    } actions: {
                        Button("重置筛选") {
                            searchQuery = ""
                            installedFilter = .all
                        }
                        .buttonStyle(.bordered)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    let selectedRecord = filtered.first(where: { $0.id == model.selectedExtensionID }) ?? filtered.first
                    GeometryReader { proxy in
                        let layout = ExtensionsWorkspaceLayout.resolve(availableWidth: proxy.size.width)
                        switch layout.mode {
                        case .split(let listWidth, let inspectorWidth):
                            HStack(spacing: 0) {
                                installedListColumn(
                                    filtered: filtered,
                                    selectedRecordID: selectedRecord?.id,
                                    upgradableByRecordID: upgradableByRecordID,
                                    showsDisclosureChevron: false,
                                    onSelect: { record in
                                        model.selectedExtensionID = record.id
                                    }
                                )
                                .frame(width: listWidth, alignment: .topLeading)
                                .frame(maxHeight: .infinity)
                                .clipped()

                                Rectangle()
                                    .fill(palette.borderColor)
                                    .frame(width: ExtensionsWorkspaceLayout.dividerWidth)

                                inspectorColumn(
                                    record: selectedRecord,
                                    upgradableByRecordID: upgradableByRecordID
                                )
                                .frame(width: inspectorWidth, alignment: .topLeading)
                                .frame(maxHeight: .infinity)
                                .clipped()
                            }
                            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)

                        case .compact(let contentWidth):
                            if showsCompactInspector, let activeRecord = selectedRecord {
                                VStack(spacing: 0) {
                                    compactInspectorHeader(record: activeRecord)
                                    Rectangle()
                                        .fill(palette.borderColor)
                                        .frame(height: 1)
                                    inspectorColumn(
                                        record: activeRecord,
                                        upgradableByRecordID: upgradableByRecordID
                                    )
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                }
                                .frame(width: contentWidth, height: proxy.size.height, alignment: .topLeading)
                                .clipped()
                            } else {
                                installedListColumn(
                                    filtered: filtered,
                                    selectedRecordID: selectedRecord?.id,
                                    upgradableByRecordID: upgradableByRecordID,
                                    showsDisclosureChevron: true,
                                    onSelect: { record in
                                        model.selectedExtensionID = record.id
                                        showsCompactInspector = true
                                    }
                                )
                                .frame(width: contentWidth, height: proxy.size.height, alignment: .topLeading)
                                .clipped()
                            }
                        }
                    }
                }
            }
        }
    }

    private func compactInspectorHeader(record: SafarierExtensionRecord) -> some View {
        HStack(spacing: 10) {
            WorkspaceTopBarButton(
                style: .back,
                title: L10n.text("已安装"),
                systemImage: "chevron.left"
            ) {
                showsCompactInspector = false
            }

            Text(record.name)
                .font(.callout.weight(.semibold))
                .foregroundStyle(palette.primaryText)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            Button {
                showsCompactInspector = false
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.secondaryText)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L10n.text("关闭"))
            .accessibilityLabel(L10n.text("关闭"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(palette.cardSecondaryBackground.opacity(0.65))
    }

    private func installedListColumn(
        filtered: [SafarierExtensionRecord],
        selectedRecordID: UUID?,
        upgradableByRecordID: [UUID: DiscoveredLocalExtension],
        showsDisclosureChevron: Bool,
        onSelect: @escaping (SafarierExtensionRecord) -> Void
    ) -> some View {
        ScrollView {
            LazyVStack(spacing: 8) {
                ForEach(filtered) { record in
                    installedExtensionCard(
                        record,
                        isSelected: selectedRecordID == record.id,
                        upgradable: upgradableByRecordID[record.id],
                        showsDisclosureChevron: showsDisclosureChevron,
                        onSelect: { onSelect(record) }
                    )
                }
            }
            .padding(14)
        }
        .background(palette.canvasBackground)
    }

    @ViewBuilder
    private func inspectorColumn(
        record: SafarierExtensionRecord?,
        upgradableByRecordID: [UUID: DiscoveredLocalExtension]
    ) -> some View {
        if let record {
            ScrollView {
                InstalledExtensionDetailDrawer(
                    model: model,
                    record: record,
                    upgradable: upgradableByRecordID[record.id],
                    onRemove: { pendingRemoval = record }
                )
            }
            .id(record.id)
            .background(palette.cardSecondaryBackground.opacity(0.55))
        } else {
            ContentUnavailableView {
                Label("选择扩展查看详情", systemImage: "puzzlepiece.extension")
            } description: {
                Text("在左侧列表点选任意 Safari 扩展，即可查看权限摘要与按分组环境配置。")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.cardSecondaryBackground.opacity(0.45))
        }
    }

    private func installedFilterBar(upgradableByRecordID: [UUID: DiscoveredLocalExtension]) -> some View {
        AdaptiveFilterBarLayout {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(InstalledFilter.allCases, id: \.self) { filter in
                        FilterPillButton(
                            title: filter.title,
                            systemImage: filter.systemImage,
                            count: model.extensions.filter {
                                matchesFilter($0, filter: filter, upgradableByRecordID: upgradableByRecordID)
                            }.count,
                            isSelected: installedFilter == filter
                        ) {
                            installedFilter = filter
                        }
                    }
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            InlineSearchField(
                placeholder: L10n.text("搜索已安装扩展名称、简介或能力…"),
                text: $searchQuery
            )
            .frame(minWidth: 0, maxWidth: .infinity)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(palette.usesSystemChrome ? Color.clear : palette.cardSecondaryBackground.opacity(0.6))
    }

    private func filteredInstalledExtensions(
        upgradableByRecordID: [UUID: DiscoveredLocalExtension]
    ) -> [SafarierExtensionRecord] {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return model.extensions.filter { record in
            guard matchesFilter(record, filter: installedFilter, upgradableByRecordID: upgradableByRecordID) else {
                return false
            }
            guard !trimmed.isEmpty else { return true }
            if record.name.lowercased().contains(trimmed) { return true }
            if record.version.lowercased().contains(trimmed) { return true }
            if let desc = record.descriptionText?.lowercased(), desc.contains(trimmed) { return true }
            return false
        }
    }

    private func matchesFilter(
        _ record: SafarierExtensionRecord,
        filter: InstalledFilter,
        upgradableByRecordID: [UUID: DiscoveredLocalExtension]
    ) -> Bool {
        switch filter {
        case .all:
            return true
        case .global:
            return record.isEnabledGlobally
        case .partialProfiles:
            return (!record.isEnabledGlobally && !record.enabledProfileIDs.isEmpty)
                || (record.isEnabledGlobally && (!record.disabledProfileIDs.isEmpty || model.profiles.contains(where: \.ignoreGlobalExtensions)))
        case .unused:
            return !record.isEnabledGlobally && record.enabledProfileIDs.isEmpty
        case .upgradable:
            return upgradableByRecordID[record.id] != nil
        }
    }

    private func installedExtensionCard(
        _ record: SafarierExtensionRecord,
        isSelected: Bool,
        upgradable: DiscoveredLocalExtension?,
        showsDisclosureChevron: Bool,
        onSelect: @escaping () -> Void
    ) -> some View {
        let enabledCount = model.profiles.filter { record.isEnabled(for: $0.id, ignoreGlobal: $0.ignoreGlobalExtensions) }.count
        let hasPermissionExpansion = model.pendingPermissionExpansion(for: record) != nil

        return HStack(alignment: .center, spacing: 10) {
            ZStack(alignment: .topTrailing) {
                ExtensionThumbnailView(
                    recordID: record.id,
                    resourceRoot: model.workspace.extensionResourceDirectory(for: record),
                    version: record.revision ?? record.version,
                    isActive: enabledCount > 0 || (model.profiles.isEmpty && record.isEnabledGlobally),
                    size: 36
                )
                if let upgradable {
                    Circle()
                        .fill(palette.warningBadgeText)
                        .frame(width: 9, height: 9)
                        .overlay(Circle().strokeBorder(palette.cardBackground, lineWidth: 1.5))
                        .offset(x: 2, y: -2)
                        .help(L10n.text("可升级到 %@", ExtensionVersion.displayString(upgradable.version)))
                }
            }

            // 严格 2 层核心信息：第一行名称/版本/兼容微点；第二行作用域摘要与升级提示
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(record.name)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(palette.primaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(verbatim: ExtensionVersion.displayString(record.version))
                        .font(.caption)
                        .monospaced()
                        .foregroundStyle(palette.tertiaryText)
                        .lineLimit(1)
                        .fixedSize()
                }

                HStack(spacing: 6) {
                    Text(record.isEnabledGlobally ? L10n.text("全局默认") : L10n.text("按环境启用"))
                        .font(.caption)
                        .foregroundStyle(palette.secondaryText)
                        .lineLimit(1)
                    Text(verbatim: "·")
                        .font(.caption)
                        .foregroundStyle(palette.tertiaryText)
                    Text(L10n.text("%lld/%lld 环境生效", enabledCount, model.profiles.count))
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(palette.secondaryText)
                        .lineLimit(1)
                    if hasPermissionExpansion {
                        Text("· 权限已变更，待重新确认")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.warningBadgeText)
                            .lineLimit(1)
                    } else if let upgradable {
                        Text(L10n.text("· 可升级 %@", ExtensionVersion.displayString(upgradable.version)))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.warningBadgeText)
                            .lineLimit(1)
                    }
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                Text("全局")
                    .font(.caption)
                    .foregroundStyle(palette.tertiaryText)
                    .fixedSize()
                Toggle(
                    "全局启用",
                    isOn: Binding(
                        get: { record.isEnabledGlobally },
                        set: { model.setExtensionGlobal(record, enabled: $0) }
                    )
                )
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
                .help(record.isEnabledGlobally
                      ? L10n.text("关闭全局默认启用，改由各环境按需单独启用")
                      : L10n.text("开启全局默认启用，所有环境默认加载此扩展"))
                if showsDisclosureChevron {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.tertiaryText)
                }
            }
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(palette.cardBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(isSelected ? palette.accentColor : palette.borderColor, lineWidth: isSelected ? 1.5 : 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .onTapGesture {
            onSelect()
        }
        .accessibilityAction(named: L10n.text("选择扩展查看详情")) {
            onSelect()
        }
        .contextMenu {
            Button(record.isEnabledGlobally ? L10n.text("关闭全局启用") : L10n.text("设为全局启用")) {
                model.setExtensionGlobal(record, enabled: !record.isEnabledGlobally)
            }
            Button("在 Finder 中显示") {
                model.revealExtensionInFinder(record)
            }
            Divider()
            Button("卸载扩展…", role: .destructive) {
                pendingRemoval = record
            }
        }
    }
}
