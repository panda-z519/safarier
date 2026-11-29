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
}

/// 侧边栏分组标题行：支持点击折叠/展开、拖拽分组调序、接收拖入的环境、以及右键菜单管理。
struct ProfileGroupHeaderRow: View {
    let title: String
    let color: ProfileGroupColor?
    let count: Int
    let isCollapsed: Bool
    let onToggle: () -> Void
    let onDropProfile: (UUID) -> Void
    let onDropGroup: ((UUID) -> Void)?

    @State private var isDropTargeted = false

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.primary.opacity(0.75))
                    .frame(width: 16, height: 16)
                    .rotationEffect(.degrees(isCollapsed ? -90 : 0))
                    .animation(.easeInOut(duration: 0.15), value: isCollapsed)

                if let color {
                    Circle()
                        .fill(DisplayText.groupColor(color))
                        .frame(width: 8, height: 8)
                }

                Text(title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text("\(count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()

                Spacer(minLength: 4)
            }
            .padding(.vertical, 4)
            .padding(.horizontal, 4)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isDropTargeted ? Color.accentColor.opacity(0.14) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(isDropTargeted ? Color.accentColor : Color.clear, lineWidth: 1.5)
            )
        }
        .buttonStyle(.plain)
        .dropDestination(for: String.self) { items, _ in
            guard let raw = items.first, let payload = SidebarDragPayload.decode(raw) else { return false }
            switch payload {
            case .profile(let profileID):
                onDropProfile(profileID)
                return true
            case .group(let groupID):
                guard let onDropGroup else { return false }
                onDropGroup(groupID)
                return true
            }
        } isTargeted: { targeted in
            isDropTargeted = targeted
        }
    }
}

/// 空分组占位行：提示用户可直接拖入环境。
struct EmptyGroupDropRow: View {
    let onDropProfile: (UUID) -> Void
    @State private var isDropTargeted = false

    var body: some View {
        Text("拖入环境到此分组")
            .font(.caption)
            .foregroundStyle(isDropTargeted ? Color.accentColor : .secondary)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 6)
            .padding(.horizontal, 8)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isDropTargeted ? Color.accentColor.opacity(0.12) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(
                        isDropTargeted ? Color.accentColor : Color.secondary.opacity(0.25),
                        style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                    )
            )
            .padding(.leading, 14)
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

/// 带拖拽排序和落点高亮提示的环境行包装。
struct DraggableProfileRow: View {
    let profile: Profile
    let proxy: ProxyBinding
    let state: RunState
    let indented: Bool
    let onDropProfile: (UUID) -> Void

    @State private var isDropTargeted = false

    var body: some View {
        ProfileRow(profile: profile, proxy: proxy, state: state)
            .padding(.leading, indented ? 12 : 0)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isDropTargeted ? Color.accentColor.opacity(0.12) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(isDropTargeted ? Color.accentColor : Color.clear, lineWidth: 1.5)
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

/// 侧边栏「环境」分区：支持无分组平铺排序、有分组折叠展示、跨组拖拽及右键菜单管理。
struct SidebarProfilesSection: View {
    @ObservedObject var model: ManagerModel

    var body: some View {
        Section {
            if model.profileGroups.isEmpty {
                ForEach(model.profiles) { profile in
                    profileRow(profile, groupID: nil, indented: false)
                }
                if model.profiles.isEmpty {
                    Text("还没有环境").foregroundStyle(.tertiary)
                }
            } else {
                ForEach(model.profileGroups) { group in
                    let members = model.profiles(inGroup: group.id)
                    let collapsed = model.isGroupCollapsed(group.id.uuidString)
                    ProfileGroupHeaderRow(
                        title: group.name,
                        color: group.color,
                        count: members.count,
                        isCollapsed: collapsed,
                        onToggle: { model.toggleGroupCollapsed(group.id.uuidString) },
                        onDropProfile: { draggedID in
                            model.moveProfile(draggedID, toGroup: group.id)
                        },
                        onDropGroup: { draggedGroupID in
                            model.moveGroup(draggedGroupID, relativeTo: group.id)
                        }
                    )
                    .draggable(SidebarDragPayload.encodeGroup(group.id))
                    .contextMenu { groupMenu(group) }

                    if !collapsed {
                        if members.isEmpty {
                            EmptyGroupDropRow { draggedID in
                                model.moveProfile(draggedID, toGroup: group.id)
                            }
                        } else {
                            ForEach(members) { profile in
                                profileRow(profile, groupID: group.id, indented: true)
                            }
                        }
                    }
                }

                let ungrouped = model.profiles(inGroup: nil)
                if !ungrouped.isEmpty {
                    let collapsed = model.isGroupCollapsed(ManagerModel.ungroupedCollapseKey)
                    ProfileGroupHeaderRow(
                        title: L10n.text("未分组"),
                        color: nil,
                        count: ungrouped.count,
                        isCollapsed: collapsed,
                        onToggle: { model.toggleGroupCollapsed(ManagerModel.ungroupedCollapseKey) },
                        onDropProfile: { draggedID in
                            model.moveProfile(draggedID, toGroup: nil)
                        },
                        onDropGroup: nil
                    )
                    if !collapsed {
                        ForEach(ungrouped) { profile in
                            profileRow(profile, groupID: nil, indented: true)
                        }
                    }
                }
            }
        } header: {
            HStack {
                Text("环境")
                Spacer()
                Button {
                    model.sheet = .newGroup(assigningProfileID: nil)
                } label: {
                    Label("分组", systemImage: "plus")
                        .labelStyle(CompactLabelStyle())
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help("新建环境分组")
            }
        }
    }

    @ViewBuilder
    private func profileRow(_ profile: Profile, groupID: UUID?, indented: Bool) -> some View {
        DraggableProfileRow(
            profile: profile,
            proxy: model.proxyBinding(for: profile),
            state: model.runState(profile.id),
            indented: indented,
            onDropProfile: { draggedID in
                model.moveProfile(draggedID, toGroup: groupID, relativeTo: profile.id)
            }
        )
        .tag(ManagerModel.Selection.profile(profile.id))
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

/// 详情页顶部展示的所属分组小徽章。
struct ProfileGroupBadge: View {
    let group: ProfileGroup

    var body: some View {
        HStack(spacing: 5) {
            if let color = group.color {
                Circle()
                    .fill(DisplayText.groupColor(color))
                    .frame(width: 7, height: 7)
            }
            Text(group.name)
                .font(.caption.weight(.medium))
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
        .foregroundStyle(.secondary)
        .background(Capsule().fill(Color.secondary.opacity(0.12)))
    }
}

/// 新建 / 编辑分组弹窗。
struct ProfileGroupEditorSheet: View {
    @ObservedObject var model: ManagerModel
    let original: ProfileGroup?
    let assigningProfileID: UUID?

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var selectedColor: ProfileGroupColor
    @State private var errorText: String?

    init(model: ManagerModel, original: ProfileGroup?, assigningProfileID: UUID? = nil) {
        self.model = model
        self.original = original
        self.assigningProfileID = assigningProfileID
        _name = State(initialValue: original?.name ?? "")
        _selectedColor = State(initialValue: original?.color ?? .blue)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(original == nil ? L10n.text("新建分组") : L10n.text("编辑分组"))
                .font(.title3.bold())

            VStack(alignment: .leading, spacing: 6) {
                Text("分组名称")
                    .font(.callout.weight(.medium))
                TextField("例如：主力账号、Muse 账号、测试环境", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(save)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("分组色标")
                    .font(.callout.weight(.medium))
                HStack(spacing: 10) {
                    ForEach(ProfileGroupColor.allCases, id: \.self) { color in
                        Button {
                            selectedColor = color
                        } label: {
                            ZStack {
                                Circle()
                                    .fill(DisplayText.groupColor(color))
                                    .frame(width: 22, height: 22)
                                if selectedColor == color {
                                    Circle()
                                        .stroke(Color.primary, lineWidth: 2)
                                        .frame(width: 28, height: 28)
                                }
                            }
                            .frame(width: 28, height: 28)
                        }
                        .buttonStyle(.plain)
                        .help(DisplayText.groupColorName(color))
                    }
                }
            }

            if let errorText {
                Text(errorText)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(original == nil ? L10n.text("创建") : L10n.text("保存")) { save() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    private func save() {
        errorText = nil
        do {
            if var updated = original {
                updated.name = name
                updated.color = selectedColor
                try model.updateGroup(updated)
            } else {
                try model.createGroup(name: name, color: selectedColor, assigningProfileID: assigningProfileID)
            }
            dismiss()
        } catch {
            errorText = DisplayText.describe(error)
        }
    }
}
