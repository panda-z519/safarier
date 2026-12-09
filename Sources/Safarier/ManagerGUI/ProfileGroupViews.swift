import SwiftUI
import SafarierCore

/// 侧边栏拖拽载荷编解码（采用带前缀的纯文本载荷，避免无 Info.plist 声明的自定义 UTType 在开发/测试态丢弃）。
enum SidebarDragPayload {
    private static let profilePrefix = "safarier-profile:"
    private static let groupPrefix = "safarier-group:"

    enum Kind: Equatable {
        case profile(UUID)
        case group(UUID)
    }

    static func encodeProfile(_ id: UUID) -> String {
        profilePrefix + id.uuidString
    }

    static func encodeGroup(_ id: UUID) -> String {
        groupPrefix + id.uuidString
    }

    static func decode(_ raw: String) -> Kind? {
        if raw.hasPrefix(profilePrefix),
           let id = UUID(uuidString: String(raw.dropFirst(profilePrefix.count))) {
            return .profile(id)
        }
        if raw.hasPrefix(groupPrefix),
           let id = UUID(uuidString: String(raw.dropFirst(groupPrefix.count))) {
            return .group(id)
        }
        return nil
    }

    static func handleGroupDrop(
        items: [String],
        onDropProfile: (UUID) -> Void,
        onDropGroup: ((UUID) -> Void)?
    ) -> Bool {
        guard let raw = items.first, let payload = decode(raw) else { return false }
        switch payload {
        case .profile(let profileID):
            onDropProfile(profileID)
            return true
        case .group(let groupID):
            guard let onDropGroup else { return false }
            onDropGroup(groupID)
            return true
        }
    }
}

/// 侧边栏分组标题行：统一承载原生悬停头与抽屉卡片头，一致支持细线展开、悬停「＋ / ⋯」、减弱动效与拖拽落点高亮。
struct ProfileGroupHeaderRow<MenuContent: View>: View {
    let title: String
    let color: ProfileGroupColor?
    let count: Int
    let isCollapsed: Bool
    var isDrawerCard = false
    let onToggle: () -> Void
    let onAddProfile: (() -> Void)?
    let onDropProfile: (UUID) -> Void
    let onDropGroup: ((UUID) -> Void)?
    @ViewBuilder let menuContent: () -> MenuContent

    @Environment(\.managerAppearancePalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDropTargeted = false
    @State private var isHovered = false
    @State private var isPlusHovered = false
    @State private var isMoreHovered = false

    private var showsQuickActions: Bool {
        isHovered || isDropTargeted
    }

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onToggle) {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(palette.tertiaryText)
                        .frame(width: 12, height: 12)
                        .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: isCollapsed)

                    groupIndicator

                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(isDrawerCard ? palette.primaryText : palette.secondaryText)
                        .lineLimit(1)

                    countBadge

                    Spacer(minLength: 4)
                }
                .frame(height: 28)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let onAddProfile {
                HStack(spacing: 2) {
                    Button(action: onAddProfile) {
                        Image(systemName: "plus")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(isPlusHovered ? palette.primaryText : palette.secondaryText)
                            .frame(width: 22, height: 22)
                            .background(
                                RoundedRectangle(cornerRadius: 5)
                                    .fill(isPlusHovered ? palette.hoverBackground : Color.clear)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 5))
                    }
                    .buttonStyle(.plain)
                    .onHover { isPlusHovered = $0 }
                    .help("新建环境到此分组…")
                    .accessibilityLabel(Text("新建环境到此分组…"))

                    Menu {
                        menuContent()
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(isMoreHovered ? palette.primaryText : palette.secondaryText)
                            .frame(width: 22, height: 22)
                            .background(
                                RoundedRectangle(cornerRadius: 5)
                                    .fill(isMoreHovered ? palette.hoverBackground : Color.clear)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 5))
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .onHover { isMoreHovered = $0 }
                    .help("分组操作")
                    .accessibilityLabel(Text("分组操作"))
                }
                .opacity(showsQuickActions ? 1 : 0)
                .allowsHitTesting(showsQuickActions)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.14), value: showsQuickActions)
            }
        }
        .padding(.horizontal, isDrawerCard ? 8 : 6)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isDropTargeted ? palette.accentColor.opacity(0.14) : (isHovered ? palette.hoverBackground : Color.clear))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(isDropTargeted ? palette.accentColor : Color.clear, lineWidth: 1.5)
        )
        .onHover { isHovered = $0 }
        .modifier(GroupHeaderDropModifier(
            enabled: !isDrawerCard,
            onDropProfile: onDropProfile,
            onDropGroup: onDropGroup,
            isDropTargeted: $isDropTargeted
        ))
    }

    @ViewBuilder
    private var groupIndicator: some View {
        if isDrawerCard {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(color.map(DisplayText.groupColor) ?? palette.strongBorderColor)
                .frame(width: 3, height: 13)
        } else if let color {
            Circle()
                .fill(DisplayText.groupColor(color))
                .frame(width: 7.5, height: 7.5)
        } else {
            Circle()
                .strokeBorder(palette.tertiaryText, lineWidth: 1.2)
                .frame(width: 7.5, height: 7.5)
        }
    }

    @ViewBuilder
    private var countBadge: some View {
        if isDrawerCard {
            Text("\(count)")
                .font(.caption2.weight(.medium))
                .monospacedDigit()
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .foregroundStyle(palette.tertiaryText)
                .background(Capsule().fill(palette.cardSecondaryBackground))
        } else {
            Text("\(count)")
                .font(.system(size: 11))
                .foregroundStyle(palette.tertiaryText)
                .monospacedDigit()
        }
    }
}

/// 仅在非抽屉卡片模式下为分组标题行挂载拖拽落点（抽屉模式由外层卡片统一承接，避免双层套娃高亮）。
private struct GroupHeaderDropModifier: ViewModifier {
    let enabled: Bool
    let onDropProfile: (UUID) -> Void
    let onDropGroup: ((UUID) -> Void)?
    @Binding var isDropTargeted: Bool

    func body(content: Content) -> some View {
        if enabled {
            content.dropDestination(for: String.self) { items, _ in
                SidebarDragPayload.handleGroupDrop(
                    items: items,
                    onDropProfile: onDropProfile,
                    onDropGroup: onDropGroup
                )
            } isTargeted: { targeted in
                isDropTargeted = targeted
            }
        } else {
            content
        }
    }
}

/// 空分组占位行：提示用户可直接拖入环境。
struct EmptyGroupDropRow: View {
    let onDropProfile: (UUID) -> Void

    @Environment(\.managerAppearancePalette) private var palette
    @State private var isDropTargeted = false

    var body: some View {
        Text("拖入环境到此分组")
            .font(.caption)
            .foregroundStyle(isDropTargeted ? palette.accentColor : palette.tertiaryText)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 8)
            .padding(.horizontal, 8)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(isDropTargeted ? palette.accentColor.opacity(0.12) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .stroke(
                        isDropTargeted ? palette.accentColor : palette.borderColor,
                        style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                    )
            )
            .padding(.horizontal, 6)
            .dropDestination(for: String.self) { items, _ in
                guard let raw = items.first, case .profile(let profileID) = SidebarDragPayload.decode(raw) else {
                    return false
                }
                onDropProfile(profileID)
                return true
            } isTargeted: { targeted in
                isDropTargeted = targeted
            }
    }
}

/// 带点击选中、拖拽排序和落点高亮提示的环境行包装。
struct DraggableProfileRow: View {
    let profile: Profile
    let proxy: ProxyBinding
    let state: RunState
    let isSelected: Bool
    var extensionCount: Int = 0
    let onSelect: () -> Void
    let onDropProfile: (UUID) -> Void

    @Environment(\.managerAppearancePalette) private var palette
    @State private var isDropTargeted = false

    var body: some View {
        ProfileRow(
            profile: profile,
            proxy: proxy,
            state: state,
            isSelected: isSelected,
            extensionCount: extensionCount,
            onSelect: onSelect
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(isDropTargeted ? palette.accentColor : Color.clear, lineWidth: 1.5)
        )
        .draggable(SidebarDragPayload.encodeProfile(profile.id))
        .dropDestination(for: String.self) { items, _ in
            guard let raw = items.first,
                  case .profile(let draggedID) = SidebarDragPayload.decode(raw),
                  draggedID != profile.id else {
                return false
            }
            onDropProfile(draggedID)
            return true
        } isTargeted: { targeted in
            isDropTargeted = targeted
        }
    }
}

/// 统一的分组段容器：同时服务有色分组与未分组（`group == nil`），并在 `.drawer` 风格下自动套用圆角卡片壳与拖拽高亮。
private struct SidebarGroupSection<MenuContent: View, RowsContent: View>: View {
    let group: ProfileGroup?
    let title: String
    let count: Int
    let isCollapsed: Bool
    let isDrawerCard: Bool
    let bottomSpacing: CGFloat
    let onToggle: () -> Void
    let onAddProfile: (() -> Void)?
    let onDropProfile: (UUID) -> Void
    let onDropGroup: ((UUID) -> Void)?
    @ViewBuilder let menuContent: () -> MenuContent
    @ViewBuilder let rowsContent: () -> RowsContent

    @Environment(\.managerAppearancePalette) private var palette
    @State private var isCardDropTargeted = false

    var body: some View {
        let header = ProfileGroupHeaderRow(
            title: title,
            color: group?.color,
            count: count,
            isCollapsed: isCollapsed,
            isDrawerCard: isDrawerCard,
            onToggle: onToggle,
            onAddProfile: onAddProfile,
            onDropProfile: onDropProfile,
            onDropGroup: onDropGroup,
            menuContent: menuContent
        )

        if isDrawerCard {
            VStack(alignment: .leading, spacing: 4) {
                configuredHeader(header)
                    .padding(.top, 4)
                    .padding(.bottom, isCollapsed ? 4 : 0)

                if !isCollapsed {
                    VStack(spacing: 2) {
                        rowsContent()
                    }
                    .padding(.horizontal, 4)
                    .padding(.bottom, 5)
                }
            }
            .background(RoundedRectangle(cornerRadius: 10).fill(palette.drawerBackground))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(isCardDropTargeted ? palette.accentColor : palette.borderColor, lineWidth: isCardDropTargeted ? 1.5 : 1)
            )
            .dropDestination(for: String.self) { items, _ in
                SidebarDragPayload.handleGroupDrop(
                    items: items,
                    onDropProfile: onDropProfile,
                    onDropGroup: onDropGroup
                )
            } isTargeted: { targeted in
                isCardDropTargeted = targeted
            }
        } else {
            VStack(alignment: .leading, spacing: 2) {
                configuredHeader(header)
                if !isCollapsed {
                    rowsContent()
                }
            }
            .padding(.bottom, bottomSpacing)
        }
    }

    @ViewBuilder
    private func configuredHeader<H: View>(_ header: H) -> some View {
        if let group {
            header
                .draggable(SidebarDragPayload.encodeGroup(group.id))
                .contextMenu { menuContent() }
        } else {
            header
        }
    }
}

/// 侧边栏「环境」分区：与 `ManagerModel.visibleProfiles` 共用筛选逻辑，支持 4 种独立侧边栏风格。
struct SidebarProfilesSection: View {
    @ObservedObject var model: ManagerModel
    let searchText: String
    var groupFilter: SidebarGroupFilter = .all

    @Environment(\.managerSidebarStyle) private var sidebarStyle
    @Environment(\.managerAppearancePalette) private var palette

    private var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: sidebarStyle == .drawer ? 8 : 2) {
            if model.profiles.isEmpty {
                Text("还没有环境")
                    .font(.caption)
                    .foregroundStyle(palette.tertiaryText)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 24)
            } else if model.profileGroups.isEmpty || sidebarStyle == .pills {
                flatOrPillsContent
            } else {
                groupedContent
            }
        }
    }

    @ViewBuilder
    private var flatOrPillsContent: some View {
        if sidebarStyle == .pills, case .group(let id) = groupFilter, let group = model.profileGroup(id) {
            HStack(spacing: 6) {
                if let color = group.color {
                    Circle().fill(DisplayText.groupColor(color)).frame(width: 7, height: 7)
                }
                Text(group.name)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.secondaryText)
                    .lineLimit(1)
                Spacer()
                Menu {
                    groupMenu(group)
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.secondaryText)
                        .frame(width: 22, height: 20)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("分组操作")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 7).fill(palette.drawerBackground))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(palette.borderColor, lineWidth: 1))
            .padding(.bottom, 4)
        }

        let matched = model.visibleProfiles(matching: searchText, sidebarStyle: sidebarStyle, groupFilter: groupFilter)
        if matched.isEmpty {
            if !isSearching, sidebarStyle == .pills, case .group(let id) = groupFilter {
                EmptyGroupDropRow { draggedID in
                    model.moveProfile(draggedID, toGroup: id)
                }
            } else {
                emptySearchPlaceholder
            }
        } else {
            ForEach(matched) { profile in
                let targetGroupID: UUID? = {
                    if case .group(let id) = groupFilter, sidebarStyle == .pills { return id }
                    return model.effectiveGroupID(for: profile)
                }()
                profileRow(profile, groupID: targetGroupID)
            }
        }
    }

    @ViewBuilder
    private var groupedContent: some View {
        let anyMatched = model.profiles.contains { model.matchesSearch($0, query: searchText) }
        if isSearching && !anyMatched {
            emptySearchPlaceholder
        } else {
            let isDrawer = sidebarStyle == .drawer
            let sectionGap: CGFloat = sidebarStyle == .compact ? 4 : 8

            ForEach(model.profileGroups) { group in
                let visibleMembers = model.profiles(inGroup: group.id).filter { model.matchesSearch($0, query: searchText) }
                if !isSearching || !visibleMembers.isEmpty {
                    let collapsed = !isSearching && model.isGroupCollapsed(group.id.uuidString)
                    SidebarGroupSection(
                        group: group,
                        title: group.name,
                        count: visibleMembers.count,
                        isCollapsed: collapsed,
                        isDrawerCard: isDrawer,
                        bottomSpacing: sectionGap,
                        onToggle: { model.toggleGroupCollapsed(group.id.uuidString) },
                        onAddProfile: { model.sheet = .newProfile(groupID: group.id) },
                        onDropProfile: { model.moveProfile($0, toGroup: group.id) },
                        onDropGroup: { model.moveGroup($0, relativeTo: group.id) },
                        menuContent: { groupMenu(group) }
                    ) {
                        if visibleMembers.isEmpty {
                            EmptyGroupDropRow { model.moveProfile($0, toGroup: group.id) }
                        } else {
                            ForEach(visibleMembers) { profile in
                                profileRow(profile, groupID: group.id)
                            }
                        }
                    }
                }
            }

            let ungrouped = model.profiles(inGroup: nil).filter { model.matchesSearch($0, query: searchText) }
            if !ungrouped.isEmpty {
                let collapsed = !isSearching && model.isGroupCollapsed(ManagerModel.ungroupedCollapseKey)
                SidebarGroupSection(
                    group: nil,
                    title: L10n.text("未分组"),
                    count: ungrouped.count,
                    isCollapsed: collapsed,
                    isDrawerCard: isDrawer,
                    bottomSpacing: sectionGap,
                    onToggle: { model.toggleGroupCollapsed(ManagerModel.ungroupedCollapseKey) },
                    onAddProfile: nil,
                    onDropProfile: { model.moveProfile($0, toGroup: nil) },
                    onDropGroup: nil,
                    menuContent: { EmptyView() }
                ) {
                    ForEach(ungrouped) { profile in
                        profileRow(profile, groupID: nil)
                    }
                }
            }
        }
    }

    private var emptySearchPlaceholder: some View {
        VStack(spacing: 4) {
            Text("没有匹配的环境")
                .font(.caption.weight(.medium))
                .foregroundStyle(palette.secondaryText)
            Text("试试搜索其他名称、代理或时区")
                .font(.caption2)
                .foregroundStyle(palette.tertiaryText)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
    }

    @ViewBuilder
    private func profileRow(_ profile: Profile, groupID: UUID?) -> some View {
        DraggableProfileRow(
            profile: profile,
            proxy: model.proxyBinding(for: profile),
            state: model.runState(profile.id),
            isSelected: model.selection == .profile(profile.id),
            extensionCount: model.effectiveExtensionCount(for: profile.id),
            onSelect: { model.selection = .profile(profile.id) },
            onDropProfile: { draggedID in
                model.moveProfile(draggedID, toGroup: groupID, relativeTo: profile.id)
            }
        )
        .contextMenu { profileMenu(profile) }
    }

    @ViewBuilder
    private func groupMenu(_ group: ProfileGroup) -> some View {
        let index = model.profileGroups.firstIndex(where: { $0.id == group.id })
        Button("新建环境到此分组…") { model.sheet = .newProfile(groupID: group.id) }
        Button("编辑分组…") { model.sheet = .editGroup(group) }
        Divider()
        Button("上移分组") { model.stepMoveGroup(group.id, direction: -1) }
            .disabled(index == nil || index == 0)
        Button("下移分组") { model.stepMoveGroup(group.id, direction: 1) }
            .disabled(index == nil || index == model.profileGroups.count - 1)
        Divider()
        Button("解散分组…", role: .destructive) { model.confirmation = .dissolveGroup(group) }
    }

    @ViewBuilder
    private func profileMenu(_ profile: Profile) -> some View {
        let state = model.runState(profile.id)
        let currentGroupID = model.effectiveGroupID(for: profile)
        let siblings = model.profiles(inGroup: currentGroupID)
        let siblingIndex = siblings.firstIndex(where: { $0.id == profile.id })

        if state == .running {
            Button("切换到窗口") { model.bringToFront(profile) }
            Button("结束运行") { model.stop(profile) }
        } else {
            Button("启动浏览器") { model.launch(profile) }
                .disabled(state != .stopped)
        }
        Button("复制环境") { model.duplicate(profile) }
        Button("导入 Cookie…") { model.sheet = .importCookies(profile) }
            .disabled(profile.mode == .ephemeral || state != .stopped || model.purging.contains(profile.id) || model.importingCookies.contains(profile.id))
        Divider()
        Button("上移") { model.stepMoveProfile(profile.id, direction: -1) }
            .disabled(siblingIndex == nil || siblingIndex == 0)
        Button("下移") { model.stepMoveProfile(profile.id, direction: 1) }
            .disabled(siblingIndex == nil || siblingIndex == siblings.count - 1)
        Menu("移动到分组") {
            ForEach(model.profileGroups) { group in
                Button {
                    model.moveProfile(profile.id, toGroup: group.id)
                } label: {
                    if currentGroupID == group.id {
                        Label(group.name, systemImage: "checkmark")
                    } else {
                        Text(group.name)
                    }
                }
            }
            if !model.profileGroups.isEmpty {
                Button {
                    model.moveProfile(profile.id, toGroup: nil)
                } label: {
                    if currentGroupID == nil {
                        Label("未分组", systemImage: "checkmark")
                    } else {
                        Text("未分组")
                    }
                }
                Divider()
            }
            Button("新建分组并移入…") {
                model.sheet = .newGroup(assigningProfileID: profile.id)
            }
        }
        Divider()
        Button("清理沙盒数据…") { model.confirmation = .purgeProfile(profile) }
            .disabled(profile.mode == .ephemeral || state != .stopped)
        Button("删除环境…", role: .destructive) { model.confirmation = .deleteProfile(profile) }
            .disabled(state != .stopped)
    }
}
