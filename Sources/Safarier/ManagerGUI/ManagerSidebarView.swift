import SwiftUI
import SafarierCore

/// 纯净的环境与分组侧边栏：支持 4 种独立侧边栏风格与 4 种独立配色主题自由组合。
struct ManagerSidebar: View {
    @ObservedObject var model: ManagerModel
    @Environment(\.managerSidebarStyle) private var sidebarStyle
    @Environment(\.managerAppearancePalette) private var palette
    @State private var searchText = ""
    @State private var groupFilter: SidebarGroupFilter = .all

    var body: some View {
        let visibleIDs = model.visibleProfileIDs(
            matching: searchText,
            sidebarStyle: sidebarStyle,
            groupFilter: effectiveGroupFilter
        )
        VStack(spacing: 0) {
            searchBar(visibleIDs: visibleIDs)

            if sidebarStyle == .pills && !model.profileGroups.isEmpty {
                groupPillsBar
            }

            ScrollViewReader { scroll in
                ScrollView {
                    SidebarProfilesSection(
                        model: model,
                        searchText: searchText,
                        groupFilter: effectiveGroupFilter
                    )
                    .padding(.horizontal, 10)
                    .padding(.bottom, 12)
                }
                .scrollIndicators(.automatic)
                .focusable()
                .focusEffectDisabled()
                .onMoveCommand { direction in
                    switch direction {
                    case .up:
                        model.stepSelectProfile(
                            direction: -1,
                            matching: searchText,
                            sidebarStyle: sidebarStyle,
                            groupFilter: effectiveGroupFilter
                        )
                    case .down:
                        model.stepSelectProfile(
                            direction: 1,
                            matching: searchText,
                            sidebarStyle: sidebarStyle,
                            groupFilter: effectiveGroupFilter
                        )
                    default:
                        break
                    }
                }
                .onChange(of: model.selection) { _, selection in
                    // 搜索框内按 ↑/↓ 切换选中项时，让侧栏列表同步滚动到对应行。
                    if case .profile(let id) = selection, visibleIDs.contains(id) {
                        scroll.scrollTo(id)
                    }
                }
            }

            Divider()

            footerBar
        }
        .background {
            if !palette.usesSystemChrome {
                palette.sidebarBackground.ignoresSafeArea()
            }
        }
        .onChange(of: model.profileGroups.map(\.id)) { _, validIDs in
            if case .group(let id) = groupFilter, !validIDs.contains(id) {
                groupFilter = .all
            }
        }
        // 输入检索词时自动高亮最佳命中，直接按 ↩ 即可打开该环境。
        .onChange(of: searchText) { _, newQuery in
            guard !ProfileSearch.isBlank(newQuery),
                  let best = model.visibleSearchHits(
                      matching: newQuery,
                      sidebarStyle: sidebarStyle,
                      groupFilter: effectiveGroupFilter
                  ).first else { return }
            model.selection = .profile(best.id)
        }
    }

    private var effectiveGroupFilter: SidebarGroupFilter {
        sidebarStyle == .pills ? groupFilter : .all
    }

    private func searchBar(visibleIDs: [UUID]) -> some View {
        ProfileSearchField(
            text: $searchText,
            prompt: L10n.text("搜索环境、账号或备注"),
            wantsFocus: model.wantsSearchFocus,
            onFocused: { model.wantsSearchFocus = false },
            onCommand: { performSearchCommand($0, on: visibleIDs) }
        )
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 8)
    }

    private func performSearchCommand(_ command: ProfileSearchField.Command, on ids: [UUID]) -> Bool {
        var selected: UUID?
        if case .profile(let id) = model.selection { selected = id }
        switch command {
        case .next, .previous:
            if let id = ResultNavigation.neighbor(of: selected, in: ids, offset: command == .next ? 1 : -1) {
                model.selection = .profile(id)
            }
        case .open:
            if let id = ResultNavigation.target(selected: selected, in: ids), let profile = model.profile(id) {
                model.openOrBringToFront(profile)
            } else {
                NSSound.beep()
            }
        case .cancel:
            // 第二次按 Esc 交给系统将焦点移出搜索框。
            guard !searchText.isEmpty else { return false }
            searchText = ""
        }
        return true
    }

    /// 「分组胶囊」风格专用的横向可滚动胶囊筛选栏（溢出时仅在溢出侧施加平滑边缘渐隐，不遮挡点击）。
    private var groupPillsBar: some View {
        HorizontalOverflowFadeScrollView {
            HStack(spacing: 6) {
                groupPill(title: L10n.text("全部"), color: nil, count: model.profiles.count, target: .all)
                ForEach(model.profileGroups) { group in
                    groupPill(
                        title: group.name,
                        color: group.color,
                        count: model.profiles(inGroup: group.id).count,
                        target: .group(group.id)
                    )
                }
                let ungroupedCount = model.profiles(inGroup: nil).count
                if ungroupedCount > 0 {
                    groupPill(title: L10n.text("未分组"), color: nil, count: ungroupedCount, target: .ungrouped)
                }
            }
            .padding(.horizontal, 12)
        }
        .padding(.bottom, 8)
    }

    private func groupPill(title: String, color: ProfileGroupColor?, count: Int, target: SidebarGroupFilter) -> some View {
        let isActive = groupFilter == target
        return Button {
            groupFilter = target
        } label: {
            HStack(spacing: 5) {
                if let color, !isActive {
                    Circle()
                        .fill(DisplayText.groupColor(color))
                        .frame(width: 6.5, height: 6.5)
                }
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
                Text("\(count)")
                    .font(.system(size: 10.5))
                    .monospacedDigit()
                    .opacity(isActive ? 0.85 : 0.65)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .foregroundStyle(isActive ? palette.accentForeground : palette.secondaryText)
            .background(
                Capsule().fill(isActive ? palette.accentColor : palette.cardBackground)
            )
            .overlay(
                Capsule().strokeBorder(isActive ? palette.accentColor : palette.borderColor, lineWidth: 1)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private var footerBar: some View {
        let upgradableCount = model.upgradableDiscoveredExtensionsByRecordID().count
        let extensionsHelpText: String = {
            if model.extensions.isEmpty {
                return L10n.text("扩展中心")
            }
            if upgradableCount > 0 {
                return L10n.text("扩展中心（%lld 个已安装 · %lld 个可升级）", model.extensions.count, upgradableCount)
            }
            return L10n.text("扩展中心（%lld 个已安装）", model.extensions.count)
        }()

        let totalNetworkResources = model.proxies.count + model.subscriptions.count
        let networkResourcesHelpText: String = {
            if totalNetworkResources == 0 {
                return L10n.text("代理与订阅")
            }
            return L10n.text("代理与订阅（%lld 个代理 · %lld 个订阅）", model.proxies.count, model.subscriptions.count)
        }()

        return ZStack {
            // 与右侧原生详情页底栏（中文原生 Button + 16pt 边距）保持同源高度，确保左右底部分割线 0pt 齐平。
            Button("保存") {}
                .hidden()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .padding(.vertical, 16)

            HStack(spacing: 4) {
            // 左组：创建动作（新建环境 / 新建分组）
            HStack(spacing: 4) {
                SidebarDockIconButton(
                    helpText: L10n.text("新建环境"),
                    accessibilityText: L10n.text("新建环境"),
                    action: {
                        if case .group(let id) = effectiveGroupFilter {
                            model.sheet = .newProfile(groupID: id)
                        } else {
                            model.sheet = .newProfile()
                        }
                    }
                ) { hovered in
                    Image(systemName: "plus")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(hovered ? palette.primaryText : palette.secondaryText)
                }

                SidebarDockIconButton(
                    helpText: L10n.text("新建环境分组"),
                    accessibilityText: L10n.text("新建环境分组"),
                    action: { model.sheet = .newGroup(assigningProfileID: nil) }
                ) { hovered in
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(hovered ? palette.primaryText : palette.secondaryText)
                }
            }

            // 极轻竖向分隔线：清晰区分“创建动作”与“全局工作台”
            Rectangle()
                .fill(palette.strongBorderColor)
                .frame(width: 1, height: 20)
                .padding(.horizontal, 2)

            // 右组：全局工作台（代理与订阅 / 扩展中心）
            HStack(spacing: 4) {
                SidebarDockIconButton(
                    isActive: model.isViewingNetworkResources,
                    helpText: networkResourcesHelpText,
                    accessibilityText: L10n.text("代理与订阅"),
                    action: { model.toggleNetworkResources() }
                ) { hovered in
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "network")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(
                                model.isViewingNetworkResources
                                    ? palette.selectedRowText
                                    : (hovered ? palette.primaryText : palette.secondaryText)
                            )
                        if totalNetworkResources > 0 {
                            let badgeText = totalNetworkResources > 99 ? "99+" : "\(totalNetworkResources)"
                            Text(verbatim: badgeText)
                                .font(.system(size: 8.5, weight: .bold))
                                .monospacedDigit()
                                .foregroundStyle(
                                    model.isViewingNetworkResources
                                        ? palette.selectedPillText
                                        : palette.accentForeground
                                )
                                .padding(.horizontal, 3.5)
                                .frame(minWidth: 13, minHeight: 12)
                                .background(
                                    Capsule().fill(
                                        model.isViewingNetworkResources
                                            ? palette.selectedPillBackground
                                            : palette.accentColor
                                    )
                                )
                                .overlay(
                                    Capsule().strokeBorder(
                                        model.isViewingNetworkResources
                                            ? palette.selectedPillBorder
                                            : Color.clear,
                                        lineWidth: 0.75
                                    )
                                )
                                .offset(x: 9, y: -7)
                                .allowsHitTesting(false)
                        }
                    }
                }

                SidebarDockIconButton(
                    isActive: model.isViewingExtensions,
                    helpText: extensionsHelpText,
                    accessibilityText: L10n.text("扩展中心"),
                    action: { model.toggleExtensionsWorkspace() }
                ) { hovered in
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "puzzlepiece.extension")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(
                                model.isViewingExtensions
                                    ? palette.selectedRowText
                                    : (hovered ? palette.primaryText : palette.secondaryText)
                            )
                        if !model.extensions.isEmpty {
                            let badgeText = model.extensions.count > 99 ? "99+" : "\(model.extensions.count)"
                            let hasUpgrade = upgradableCount > 0
                            Text(verbatim: badgeText)
                                .font(.system(size: 8.5, weight: .bold))
                                .monospacedDigit()
                                .foregroundStyle(
                                    model.isViewingExtensions
                                        ? palette.selectedPillText
                                        : (hasUpgrade ? palette.warningBadgeText : palette.accentForeground)
                                )
                                .padding(.horizontal, 3.5)
                                .frame(minWidth: 13, minHeight: 12)
                                .background(
                                    Capsule().fill(
                                        model.isViewingExtensions
                                            ? palette.selectedPillBackground
                                            : (hasUpgrade ? palette.warningBadgeBackground : palette.accentColor)
                                    )
                                )
                                .overlay(
                                    Capsule().strokeBorder(
                                        model.isViewingExtensions
                                            ? palette.selectedPillBorder
                                            : (hasUpgrade ? palette.warningBadgeBorder : Color.clear),
                                        lineWidth: 0.75
                                    )
                                )
                                .offset(x: 9, y: -7)
                                .allowsHitTesting(false)
                        }
                    }
                }
            }
            }
            .padding(.horizontal, 10)
        }
        .background {
            if !palette.usesSystemChrome {
                palette.sidebarBottomBarBackground
            }
        }
    }
}

/// 侧边栏底部超薄单行无框图标停靠按钮（4 等分均分热区，悬停柔和浮底，激活工作台高对比高亮）。
private struct SidebarDockIconButton<LabelContent: View>: View {
    var isActive = false
    let helpText: String
    let accessibilityText: String
    let action: () -> Void
    @ViewBuilder let label: (_ isHovered: Bool) -> LabelContent

    @Environment(\.managerAppearancePalette) private var palette
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            label(isHovered)
                .frame(maxWidth: .infinity)
                .frame(height: 34)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(
                            isActive
                                ? palette.selectedRowBackground
                                : (isHovered ? palette.hoverBackground : Color.clear)
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(isActive ? palette.selectedRowBorder : Color.clear, lineWidth: 1)
                )
                .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(helpText)
        .accessibilityLabel(accessibilityText)
    }
}

/// 横向滚动区溢出边缘渐隐状态：仅在对应一侧存在真实内容溢出时启用透明渐隐遮罩。
struct HorizontalScrollFadeState: Equatable, Sendable {
    var showsLeadingFade: Bool = false
    var showsTrailingFade: Bool = false

    static func compute(
        contentMinX: CGFloat,
        contentWidth: CGFloat,
        viewportWidth: CGFloat,
        threshold: CGFloat = 2
    ) -> HorizontalScrollFadeState {
        guard viewportWidth > 0, contentWidth > viewportWidth + threshold else {
            return HorizontalScrollFadeState()
        }
        let leadingOverflow = -contentMinX
        let trailingOverflow = (contentMinX + contentWidth) - viewportWidth
        return HorizontalScrollFadeState(
            showsLeadingFade: leadingOverflow > threshold,
            showsTrailingFade: trailingOverflow > threshold
        )
    }

    func maskStops(viewportWidth: CGFloat, fadeWidth: CGFloat = 22) -> [Gradient.Stop] {
        guard showsLeadingFade || showsTrailingFade, viewportWidth > 0 else {
            return [
                .init(color: .black, location: 0),
                .init(color: .black, location: 1),
            ]
        }
        let edgeFraction = min(0.24, max(0, fadeWidth / viewportWidth))
        var stops: [Gradient.Stop] = []
        if showsLeadingFade {
            stops.append(.init(color: .clear, location: 0))
            stops.append(.init(color: .black, location: edgeFraction))
        } else {
            stops.append(.init(color: .black, location: 0))
        }
        if showsTrailingFade {
            stops.append(.init(color: .black, location: max(edgeFraction, 1 - edgeFraction)))
            stops.append(.init(color: .clear, location: 1))
        } else {
            stops.append(.init(color: .black, location: 1))
        }
        return stops
    }
}

private struct HorizontalScrollContentBounds: Equatable {
    let minX: CGFloat
    let width: CGFloat
}

private struct HorizontalScrollContentBoundsKey: PreferenceKey {
    static var defaultValue = HorizontalScrollContentBounds(minX: 0, width: 0)
    static func reduce(value: inout HorizontalScrollContentBounds, nextValue: () -> HorizontalScrollContentBounds) {
        value = nextValue()
    }
}

private struct HorizontalScrollViewportWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// 具备动态溢出感知的横向滚动容器：利用 `.mask` 渐隐而非实色叠加层，天然适配系统毛玻璃且零拦截点击事件。
private struct HorizontalOverflowFadeScrollView<Content: View>: View {
    private static var coordinateSpaceName: String { "ManagerSidebar.HorizontalOverflowFadeScrollView" }

    @ViewBuilder let content: () -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var viewportWidth: CGFloat = 0
    @State private var contentBounds = HorizontalScrollContentBounds(minX: 0, width: 0)

    private var fadeState: HorizontalScrollFadeState {
        HorizontalScrollFadeState.compute(
            contentMinX: contentBounds.minX,
            contentWidth: contentBounds.width,
            viewportWidth: viewportWidth
        )
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            content()
                .background(
                    GeometryReader { proxy in
                        let frame = proxy.frame(in: .named(Self.coordinateSpaceName))
                        Color.clear.preference(
                            key: HorizontalScrollContentBoundsKey.self,
                            value: HorizontalScrollContentBounds(minX: frame.minX, width: frame.width)
                        )
                    }
                )
        }
        .coordinateSpace(name: Self.coordinateSpaceName)
        .background(
            GeometryReader { proxy in
                Color.clear.preference(key: HorizontalScrollViewportWidthKey.self, value: proxy.size.width)
            }
        )
        .mask {
            LinearGradient(
                stops: fadeState.maskStops(viewportWidth: viewportWidth),
                startPoint: .leading,
                endPoint: .trailing
            )
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: fadeState)
        }
        .onPreferenceChange(HorizontalScrollViewportWidthKey.self) { newWidth in
            if abs(newWidth - viewportWidth) > 0.5 {
                viewportWidth = newWidth
            }
        }
        .onPreferenceChange(HorizontalScrollContentBoundsKey.self) { newBounds in
            if abs(newBounds.minX - contentBounds.minX) > 0.5
                || abs(newBounds.width - contentBounds.width) > 0.5 {
                contentBounds = newBounds
            }
        }
    }
}

/// 侧边栏单条环境行：头像尺寸、形态与行高自动跟随 `ManagerSidebarStyle`，配色跟随 `ManagerColorTheme`。
/// 去掉默认「持久」蓝色胶囊噪音，仅突出非默认的「临时」微标、运行绿点与行尾克制的生效扩展数。
struct ProfileRow: View {
    let profile: Profile
    let proxy: ProxyBinding
    let state: RunState
    var isSelected = false
    var extensionCount: Int = 0
    /// 搜索结果中透传命中范围与命中原因，用于名称高亮与字段解释。
    var match: ProfileSearch.Result? = nil
    let onSelect: () -> Void

    @Environment(\.managerSidebarStyle) private var sidebarStyle
    @Environment(\.managerAppearancePalette) private var palette

    var body: some View {
        let ringColor: Color = isSelected
            ? palette.selectedRowBackground
            : (palette.usesSystemChrome ? Color(nsColor: .windowBackgroundColor) : palette.sidebarBackground)
        let isCompact = sidebarStyle == .compact

        SelectableSidebarRow(isSelected: isSelected, verticalPadding: sidebarStyle.rowVerticalPadding, action: onSelect) {
            HStack(spacing: isCompact ? 8 : 10) {
                ZStack(alignment: .bottomTrailing) {
                    ProfileAvatar(profile: profile, size: sidebarStyle.avatarSize, style: sidebarStyle.avatarStyle)
                    if state != .stopped {
                        Circle()
                            .fill(state == .running ? palette.runningDotColor : palette.startingDotColor)
                            .frame(width: isCompact ? 8 : 9, height: isCompact ? 8 : 9)
                            .overlay(Circle().strokeBorder(ringColor, lineWidth: 1.6))
                            .offset(x: 2, y: 2)
                            .help(state == .running ? L10n.text("运行中") : L10n.text("正在启动"))
                    }
                }

                VStack(alignment: .leading, spacing: isCompact ? 1.5 : 2.5) {
                    HStack(spacing: 6) {
                        Text(SearchHighlight.attributed(profile.name, ranges: match?.nameRanges ?? []))
                            .font(.system(size: isCompact ? 12 : 12.5, weight: .medium))
                            .foregroundStyle(isSelected ? palette.selectedRowText : palette.primaryText)
                            .lineLimit(1)
                        if profile.mode == .ephemeral {
                            ModeBadge(mode: profile.mode, isSelected: isSelected)
                                .fixedSize()
                        } else if profile.isCleanDisposablePersistent {
                            Text("试用")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(isSelected ? palette.selectedPillText : palette.positiveBadgeText)
                                .padding(.horizontal, 5.5)
                                .padding(.vertical, 1.5)
                                .background(
                                    Capsule().fill(isSelected ? palette.selectedPillBackground : palette.positiveBadgeBackground)
                                )
                                .overlay(
                                    Capsule().strokeBorder(isSelected ? palette.selectedPillBorder : palette.positiveBadgeBorder, lineWidth: 0.75)
                                )
                                .fixedSize()
                                .help(L10n.text("洁净注册试用环境：关闭窗口时询问保留为正式环境或销毁"))
                        }
                    }
                    HStack(spacing: 8) {
                        Label(DisplayText.proxyName(proxy), systemImage: proxySymbol)
                        Label(DisplayText.shortTimeZone(of: profile), systemImage: "clock")
                    }
                    .labelStyle(CompactLabelStyle())
                    .font(.system(size: isCompact ? 10.5 : 11))
                    .foregroundStyle(isSelected ? palette.selectedRowSubtitle : palette.secondaryText)
                    .lineLimit(1)
                    ForEach(Array((match?.otherMatches ?? []).prefix(2).enumerated()), id: \.offset) { _, reason in
                        SearchMatchReason(match: reason, isSelected: isSelected)
                    }
                }

                Spacer(minLength: 4)

                if extensionCount > 0 {
                    Text(verbatim: extensionCount > 99 ? "99+" : "\(extensionCount)")
                        .font(.system(size: 10, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(isSelected ? palette.selectedPillText : palette.tertiaryText)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1.5)
                        .background(
                            Capsule().fill(
                                isSelected
                                    ? palette.selectedPillBackground
                                    : palette.cardSecondaryBackground
                            )
                        )
                        .overlay(
                            Capsule().strokeBorder(
                                isSelected ? palette.selectedPillBorder : Color.clear,
                                lineWidth: 0.75
                            )
                        )
                        .help(L10n.text("当前环境生效 %lld 个扩展", extensionCount))
                }
            }
        }
        .help("\(profile.name) · \(DisplayText.proxyName(proxy))")
    }

    private var proxySymbol: String {
        switch proxy {
        case .direct: return "arrow.up.right"
        case .localDirect(let state):
            switch state {
            case .automatic:
                return "laptopcomputer"
            case .pinned(_, _, let kind, let isOnline):
                return DisplayText.interfaceSymbol(for: kind, isOnline: isOnline)
            }
        case .proxy, .custom: return "network"
        case .node: return "antenna.radiowaves.left.and.right"
        case .missing, .missingNode: return "exclamationmark.triangle"
        }
    }
}
