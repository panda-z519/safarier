import Foundation
import SafarierCore

/// 搜索结果中的单条环境命中记录，附带高亮范围与名称外的命中原因。
struct ProfileSearchHit: Identifiable {
    let profile: Profile
    let match: ProfileSearch.Result
    var id: UUID { profile.id }
}

/// 缓存拼音索引与最近一次查询结果：SwiftUI 在模型任意字段变化时都会重算侧栏，
/// 若每次输入或刷新状态都为数百个环境重建拼音展开，输入体验会明显掉帧。
struct ProfileSearchCache {
    private var index: ProfileSearch?
    private var isStale = true
    private var last: (query: String, results: [ProfileSearch.Result])?
    /// 索引重建次数，供单元测试断言打字与无变动刷新不重建索引。
    private(set) var buildCount = 0

    /// 保留旧索引对象，重建时自动复用未发生变化环境的拼音预处理结果。
    mutating func invalidate() {
        isStale = true
        last = nil
    }

    mutating func results(for query: String, items: () -> [ProfileSearch.Item]) -> [ProfileSearch.Result] {
        if !isStale, let last, last.query == query { return last.results }
        let current: ProfileSearch
        if let index, !isStale {
            current = index
        } else {
            current = ProfileSearch(items: items(), reusing: index)
            index = current
            isStale = false
            buildCount += 1
        }
        let results = current.search(query)
        last = (query, results)
        return results
    }
}

extension ManagerModel {
    /// 按匹配质量从高到低返回命中的环境；查询为空白时按原顺序返回全部环境。
    func searchProfiles(_ query: String) -> [ProfileSearchHit] {
        let results = profileSearchCache.results(for: query) { profiles.map { searchItem(for: $0) } }
        let byID = Dictionary(profiles.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return results.compactMap { result in byID[result.id].map { ProfileSearchHit(profile: $0, match: result) } }
    }

    /// 快速切换面板在未输入关键词时优先展示运行中/启动中的环境，方便一键切回已开窗口。
    func quickSwitcherHits(_ query: String) -> [ProfileSearchHit] {
        let hits = searchProfiles(query)
        guard ProfileSearch.isBlank(query) else { return hits }
        return Self.openFirst(hits) { runState($0) != .stopped }
    }

    static func openFirst(_ hits: [ProfileSearchHit], isOpen: (UUID) -> Bool) -> [ProfileSearchHit] {
        hits.filter { isOpen($0.id) } + hits.filter { !isOpen($0.id) }
    }

    /// 按名称、分组名、备注、出口代理/订阅节点/物理网卡、有效时区及启动网址搜索匹配的环境。
    func profiles(matching query: String) -> [Profile] {
        searchProfiles(query).map(\.profile)
    }

    func searchItem(for profile: Profile) -> ProfileSearch.Item {
        let groupName = effectiveGroupID(for: profile).flatMap { profileGroup($0)?.name }
        return ProfileSearch.Item(
            profile: profile,
            groupName: groupName,
            timeZoneLabel: DisplayText.shortTimeZone(of: profile),
            proxy: { proxy($0) },
            subscription: { subscription($0) }
        )
    }

    /// 所有入口统一的环境打开语义：已运行则前置窗口，未运行则启动浏览器。
    func openOrBringToFront(_ profile: Profile) {
        switch runState(profile.id) {
        case .running: bringToFront(profile)
        case .stopped: launch(profile)
        case .starting: break
        }
    }
}

/// 在保持搜索输入框焦点的同时，用方向键与回车在结果列表中导航。
enum ResultNavigation {
    /// 到达首尾两端时停止不循环；当前无选中项时，向下选首项、向上选末项。
    static func neighbor(of current: UUID?, in ids: [UUID], offset: Int) -> UUID? {
        guard !ids.isEmpty else { return nil }
        guard let current, let index = ids.firstIndex(of: current) else { return offset > 0 ? ids.first : ids.last }
        return ids[min(max(index + offset, 0), ids.count - 1)]
    }

    /// 按回车时真正打开的目标：若当前选中项在结果中则打开它，否则打开最佳匹配首项。
    static func target(selected: UUID?, in ids: [UUID]) -> UUID? {
        if let selected, ids.contains(selected) { return selected }
        return ids.first
    }
}
