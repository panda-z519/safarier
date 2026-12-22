import Foundation
import SafarierCore

/// 「分组胶囊」风格下的过滤目标。
enum SidebarGroupFilter: Hashable, Sendable {
    case all
    case group(UUID)
    case ungrouped
}

extension ManagerModel {
    /// 未分组折叠键标识。
    static let ungroupedCollapseKey = "__ungrouped__"

    static func collapsedGroupsDefaultsKey(for workspace: SafarierWorkspace) -> String {
        "safarier.collapsedGroups.\(ProfilesSyncNotification.workspaceScope(for: workspace.root))"
    }

    func effectiveGroupID(for profile: Profile) -> UUID? {
        guard let groupID = profile.groupID, profileGroups.contains(where: { $0.id == groupID }) else {
            return nil
        }
        return groupID
    }

    func profiles(inGroup groupID: UUID?) -> [Profile] {
        profiles.filter { effectiveGroupID(for: $0) == groupID }
    }

    func isGroupCollapsed(_ key: String) -> Bool {
        collapsedGroupKeys.contains(key)
    }

    func toggleGroupCollapsed(_ key: String) {
        if collapsedGroupKeys.contains(key) {
            collapsedGroupKeys.remove(key)
        } else {
            collapsedGroupKeys.insert(key)
        }
        persistCollapsedGroups()
    }

    private func persistCollapsedGroups() {
        UserDefaults.standard.set(Array(collapsedGroupKeys), forKey: Self.collapsedGroupsDefaultsKey(for: workspace))
    }

    // MARK: - 分组 CRUD

    @discardableResult
    func createGroup(name: String, color: ProfileGroupColor?, assigningProfileID: UUID? = nil) throws -> ProfileGroup {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let group = ProfileGroup(name: trimmed, color: color)
        try workspace.profileGroups.insert(group)
        if let profileID = assigningProfileID {
            do {
                try workspace.profiles.mutateAll { records in
                    guard let idx = records.firstIndex(where: { $0.id == profileID }) else { return }
                    records[idx].groupID = group.id
                }
            } catch {
                // 第二步写入失败时回滚新分组，避免留下幽灵分组导致磁盘与界面状态不一致。
                _ = try? workspace.profileGroups.delete(id: group.id)
                reload()
                throw error
            }
        }
        postProfilesSync()
        reload()
        return group
    }

    func updateGroup(_ group: ProfileGroup) throws {
        var updated = group
        updated.name = group.name.trimmingCharacters(in: .whitespacesAndNewlines)
        try workspace.profileGroups.update(updated)
        postProfilesSync()
        reload()
    }

    /// 解散分组：删除分组元数据，并将组内环境的 `groupID` 置空（安全保留全部环境）。
    func dissolveGroup(_ group: ProfileGroup) {
        do {
            _ = try workspace.profileGroups.delete(id: group.id)
            try workspace.profiles.mutateAll { records in
                for index in records.indices where records[index].groupID == group.id {
                    records[index].groupID = nil
                }
            }
            if collapsedGroupKeys.remove(group.id.uuidString) != nil {
                persistCollapsedGroups()
            }
            postProfilesSync()
            reload()
        } catch {
            // 若分组已从磁盘删除但清理引用失败，仍需刷新视图避免残留已删除的分组。
            reload()
            report(L10n.text("解散分组「%@」失败", group.name), error)
        }
    }

    // MARK: - 环境与分组排序

    /// 将环境移动到目标分组末尾（nil 表示移出分组至「未分组」）。
    func moveProfile(_ profileID: UUID, toGroup targetGroupID: UUID?) {
        do {
            try workspace.profiles.mutateAll { records in
                guard let fromIndex = records.firstIndex(where: { $0.id == profileID }) else { return }
                var moved = records.remove(at: fromIndex)
                moved.groupID = targetGroupID
                records.append(moved)
            }
            postProfilesSync()
            reload()
        } catch {
            report(L10n.text("移动环境失败"), error)
        }
    }

    /// 将环境拖拽排序到指定参考环境之前或之后，并同步更新目标分组。
    /// `insertAfter == nil` 时按移动方向自动决定（往上拖插到目标之前，往下拖插到目标之后）。
    func moveProfile(_ profileID: UUID, toGroup targetGroupID: UUID?, relativeTo targetProfileID: UUID, insertAfter: Bool? = nil) {
        guard profileID != targetProfileID else { return }
        do {
            try workspace.profiles.mutateAll { records in
                guard let fromIndex = records.firstIndex(where: { $0.id == profileID }),
                      let targetIndex = records.firstIndex(where: { $0.id == targetProfileID }) else { return }
                records[fromIndex].groupID = targetGroupID
                records.moveElement(from: fromIndex, relativeTo: targetIndex, insertAfter: insertAfter)
            }
            postProfilesSync()
            reload()
        } catch {
            report(L10n.text("调整环境顺序失败"), error)
        }
    }

    /// 在当前所属分组内上移（direction = -1）或下移（direction = 1）。
    func stepMoveProfile(_ profileID: UUID, direction: Int) {
        guard direction == -1 || direction == 1,
              let target = profile(profileID) else { return }
        let groupID = effectiveGroupID(for: target)
        let siblings = profiles(inGroup: groupID)
        guard let pos = siblings.firstIndex(where: { $0.id == profileID }) else { return }
        let neighborPos = pos + direction
        guard siblings.indices.contains(neighborPos) else { return }
        let neighborID = siblings[neighborPos].id
        do {
            try workspace.profiles.mutateAll { records in
                guard let idxA = records.firstIndex(where: { $0.id == profileID }),
                      let idxB = records.firstIndex(where: { $0.id == neighborID }) else { return }
                records.swapAt(idxA, idxB)
            }
            postProfilesSync()
            reload()
        } catch {
            report(L10n.text("调整环境顺序失败"), error)
        }
    }

    /// 拖拽调整分组顺序；`insertAfter == nil` 时按拖拽方向自动决定插在目标之前或之后。
    func moveGroup(_ groupID: UUID, relativeTo targetGroupID: UUID, insertAfter: Bool? = nil) {
        guard groupID != targetGroupID else { return }
        do {
            try workspace.profileGroups.mutateAll { records in
                guard let fromIndex = records.firstIndex(where: { $0.id == groupID }),
                      let targetIndex = records.firstIndex(where: { $0.id == targetGroupID }) else { return }
                records.moveElement(from: fromIndex, relativeTo: targetIndex, insertAfter: insertAfter)
            }
            postProfilesSync()
            reload()
        } catch {
            report(L10n.text("调整分组顺序失败"), error)
        }
    }

    /// 上移（direction = -1）或下移（direction = 1）分组。
    func stepMoveGroup(_ groupID: UUID, direction: Int) {
        guard direction == -1 || direction == 1 else { return }
        do {
            try workspace.profileGroups.mutateAll { records in
                guard let idx = records.firstIndex(where: { $0.id == groupID }) else { return }
                let target = idx + direction
                guard records.indices.contains(target) else { return }
                records.swapAt(idx, target)
            }
            postProfilesSync()
            reload()
        } catch {
            report(L10n.text("调整分组顺序失败"), error)
        }
    }

    /// 侧边栏搜索匹配：按环境名、备注、代理/订阅/节点名、启动页签网址、时区或所属分组名不区分大小写过滤。
    func matchesSearch(_ profile: Profile, query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        if profile.name.localizedCaseInsensitiveContains(trimmed) { return true }
        if profile.notes.localizedCaseInsensitiveContains(trimmed) { return true }
        let binding = proxyBinding(for: profile)
        if DisplayText.proxyName(binding).localizedCaseInsensitiveContains(trimmed) { return true }
        switch binding {
        case .node(let subscription, _):
            if subscription.name.localizedCaseInsensitiveContains(trimmed) { return true }
        case .missingNode(let subscription, let node):
            if subscription?.localizedCaseInsensitiveContains(trimmed) == true
                || node.localizedCaseInsensitiveContains(trimmed) {
                return true
            }
        default:
            break
        }
        if profile.startupTabs.contains(where: { $0.url.absoluteString.localizedCaseInsensitiveContains(trimmed) }) {
            return true
        }
        if DisplayText.shortTimeZone(of: profile).localizedCaseInsensitiveContains(trimmed)
            || (!profile.followProxyTimeZone && profile.timeZoneIdentifier?.localizedCaseInsensitiveContains(trimmed) == true) {
            return true
        }
        if let groupID = profile.groupID,
           let groupName = profileGroups.first(where: { $0.id == groupID })?.name,
           groupName.localizedCaseInsensitiveContains(trimmed) {
            return true
        }
        return false
    }

    /// 侧边栏当前可见环境的单一数据源（同时供列表渲染与键盘 ↑/↓ 导航复用，确保所见即所选）。
    func visibleProfiles(
        matching query: String = "",
        sidebarStyle: ManagerSidebarStyle = .upstream,
        groupFilter: SidebarGroupFilter = .all
    ) -> [Profile] {
        let isSearching = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if profileGroups.isEmpty {
            return profiles.filter { matchesSearch($0, query: query) }
        }
        if sidebarStyle == .pills {
            let candidates: [Profile]
            switch groupFilter {
            case .all:
                candidates = profiles
            case .group(let id):
                candidates = profiles(inGroup: id)
            case .ungrouped:
                candidates = profiles(inGroup: nil)
            }
            return candidates.filter { matchesSearch($0, query: query) }
        }
        var ordered: [Profile] = []
        for group in profileGroups {
            if !isSearching && isGroupCollapsed(group.id.uuidString) { continue }
            ordered.append(contentsOf: profiles(inGroup: group.id).filter { matchesSearch($0, query: query) })
        }
        if isSearching || !isGroupCollapsed(Self.ungroupedCollapseKey) {
            ordered.append(contentsOf: profiles(inGroup: nil).filter { matchesSearch($0, query: query) })
        }
        return ordered
    }

    /// 按侧边栏当前渲染顺序（含胶囊筛选、分组折叠与搜索状态）返回所有可见环境 ID，供键盘上下导航使用。
    func visibleProfileIDs(
        matching query: String = "",
        sidebarStyle: ManagerSidebarStyle = .upstream,
        groupFilter: SidebarGroupFilter = .all
    ) -> [UUID] {
        visibleProfiles(matching: query, sidebarStyle: sidebarStyle, groupFilter: groupFilter).map(\.id)
    }

    /// 响应侧边栏键盘 ↑（-1）/ ↓（1）方向键切换选中环境。
    func stepSelectProfile(
        direction: Int,
        matching query: String = "",
        sidebarStyle: ManagerSidebarStyle = .upstream,
        groupFilter: SidebarGroupFilter = .all
    ) {
        guard direction == -1 || direction == 1 else { return }
        let visible = visibleProfileIDs(matching: query, sidebarStyle: sidebarStyle, groupFilter: groupFilter)
        guard !visible.isEmpty else { return }
        if case .profile(let currentID) = selection, let index = visible.firstIndex(of: currentID) {
            let target = max(0, min(visible.count - 1, index + direction))
            selection = .profile(visible[target])
        } else {
            selection = .profile(direction > 0 ? visible[0] : visible[visible.count - 1])
        }
    }

    private func postProfilesSync() {
        ProfilesSyncNotification.post(scope: ProfilesSyncNotification.workspaceScope(for: workspace.root))
    }
}

private extension Array {
    /// 将 `sourceIndex` 处的元素搬移到 `targetIndex` 的前或后；`insertAfter` 为 nil 时按拖拽方向自动决定。
    mutating func moveElement(from sourceIndex: Int, relativeTo targetIndex: Int, insertAfter: Bool?) {
        guard sourceIndex != targetIndex, indices.contains(sourceIndex), indices.contains(targetIndex) else { return }
        let after = insertAfter ?? (sourceIndex < targetIndex)
        let element = remove(at: sourceIndex)
        let adjustedTarget = sourceIndex < targetIndex ? targetIndex - 1 : targetIndex
        let insertIndex = after ? adjustedTarget + 1 : adjustedTarget
        insert(element, at: Swift.max(0, Swift.min(count, insertIndex)))
    }
}
