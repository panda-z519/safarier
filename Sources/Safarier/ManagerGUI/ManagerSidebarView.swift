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
        VStack(spacing: 0) {
            searchBar

            if sidebarStyle == .pills && !model.profileGroups.isEmpty {
                groupPillsBar
            }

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
    }

    private var effectiveGroupFilter: SidebarGroupFilter {
        sidebarStyle == .pills ? groupFilter : .all
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.tertiaryText)
            TextField("搜索环境…", text: $searchText)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .foregroundStyle(palette.primaryText)
            if !searchText.isEmpty {
                Button { searchText = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.tertiaryText)
                }
                .buttonStyle(.plain)
                .help("清空搜索")
                .accessibilityLabel(Text("清空搜索"))
            }
        }
        .padding(.horizontal, 9)
        .frame(height: 30)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(palette.cardBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(palette.borderColor, lineWidth: 1)
        )
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 8)
    }

    /// 「分组胶囊」风格专用的横向可滚动胶囊筛选栏。
    private var groupPillsBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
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
        ZStack {
            // 与右侧详情页底栏（中文原生 Button + 16pt 边距 = 56pt）完全同源基准，确保左右分割线 0pt 误差连成一线
            Button("保存") {}
                .hidden()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .padding(.vertical, 16)

            HStack(spacing: 8) {
                SidebarFooterButton(
                    fillsWidth: true,
                    helpText: "新建环境",
                    accessibilityText: "新建环境",
                    action: {
                        if case .group(let id) = effectiveGroupFilter {
                            model.sheet = .newProfile(groupID: id)
                        } else {
                            model.sheet = .newProfile()
                        }
                    }
                ) { _ in
                    HStack(spacing: 5) {
                        Image(systemName: "plus")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text("新建环境")
                            .font(.system(size: 12.5, weight: .medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    .foregroundStyle(palette.primaryText)
                }

                SidebarFooterButton(
                    helpText: "新建环境分组",
                    accessibilityText: "新建环境分组",
                    action: { model.sheet = .newGroup(assigningProfileID: nil) }
                ) { hovered in
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(hovered ? palette.primaryText : palette.secondaryText)
                }

                SidebarFooterButton(
                    isActive: model.isViewingNetworkResources,
                    helpText: "代理与订阅",
                    accessibilityText: "代理与订阅",
                    action: { model.toggleNetworkResources() }
                ) { hovered in
                    Image(systemName: "network")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(model.isViewingNetworkResources ? palette.accentForeground : (hovered ? palette.primaryText : palette.secondaryText))
                }

                SidebarFooterButton(
                    isActive: model.isViewingExtensions,
                    helpText: "扩展工作台",
                    accessibilityText: "扩展工作台",
                    action: { model.toggleExtensionsWorkspace() }
                ) { hovered in
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "puzzlepiece.extension")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(model.isViewingExtensions ? palette.accentForeground : (hovered ? palette.primaryText : palette.secondaryText))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        if !model.extensions.isEmpty {
                            Text(verbatim: model.extensions.count > 99 ? "99+" : "\(model.extensions.count)")
                                .font(.system(size: 8.5, weight: .bold))
                                .monospacedDigit()
                                .foregroundStyle(model.isViewingExtensions ? palette.accentColor : palette.accentForeground)
                                .padding(.horizontal, 3.5)
                                .frame(minWidth: 13, minHeight: 12)
                                .background(
                                    Capsule().fill(model.isViewingExtensions ? palette.accentForeground : palette.accentColor)
                                )
                                .offset(x: 4, y: -4)
                                .allowsHitTesting(false)
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
        }
        .background {
            if !palette.usesSystemChrome {
                palette.sidebarBottomBarBackground
            }
        }
    }
}

/// 侧边栏底部统一风格的圆角描边按钮（高度 26pt 与右侧 24pt 原生按钮体量协调、视觉基线齐平）。
private struct SidebarFooterButton<LabelContent: View>: View {
    var fillsWidth = false
    var isActive = false
    let helpText: LocalizedStringKey
    let accessibilityText: LocalizedStringKey
    let action: () -> Void
    @ViewBuilder let label: (_ isHovered: Bool) -> LabelContent

    @Environment(\.managerAppearancePalette) private var palette
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            label(isHovered)
                .frame(maxWidth: fillsWidth ? .infinity : nil)
                .frame(width: fillsWidth ? nil : 28, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill(isActive ? palette.accentColor : palette.cardBackground)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(isActive || isHovered ? palette.accentColor : palette.strongBorderColor, lineWidth: 1)
                )
                .contentShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(helpText)
        .accessibilityLabel(Text(accessibilityText))
    }
}

/// 侧边栏单条环境行：头像尺寸、形态与行高自动跟随 `ManagerSidebarStyle`，配色跟随 `ManagerColorTheme`。
struct ProfileRow: View {
    let profile: Profile
    let proxy: ProxyBinding
    let state: RunState
    var isSelected = false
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
                        Text(profile.name)
                            .font(.system(size: isCompact ? 12 : 12.5, weight: .medium))
                            .foregroundStyle(isSelected ? palette.selectedRowText : palette.primaryText)
                            .lineLimit(1)
                        ModeBadge(mode: profile.mode, isSelected: isSelected)
                            .fixedSize()
                    }
                    HStack(spacing: 8) {
                        Label(DisplayText.proxyName(proxy), systemImage: proxySymbol)
                        Label(DisplayText.shortTimeZone(of: profile), systemImage: "clock")
                    }
                    .labelStyle(CompactLabelStyle())
                    .font(.system(size: isCompact ? 10.5 : 11))
                    .foregroundStyle(isSelected ? palette.selectedRowSubtitle : palette.secondaryText)
                    .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
        }
        .help(profile.name)
    }

    private var proxySymbol: String {
        switch proxy {
        case .direct: return "arrow.up.right"
        case .localDirect: return "laptopcomputer"
        case .proxy, .custom: return "network"
        case .node: return "antenna.radiowaves.left.and.right"
        case .missing, .missingNode: return "exclamationmark.triangle"
        }
    }
}
