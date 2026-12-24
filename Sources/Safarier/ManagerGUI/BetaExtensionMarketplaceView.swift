import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SafarierCore

/// 外接市场搜索行与右侧筛选控件的自适应布局：
/// - 可用宽度 `>= 600pt` 时单行并排（高 `34pt`）；
/// - `< 600pt` 时自动折为「全宽搜索框 + 横向可滚动筛选下拉条」两行；
/// - 始终保持搜索框处于恒定视图结构身份（零 `ViewThatFits` 分支），防止中文 IME 输入选词时失焦。
private struct AdaptiveMarketplaceSearchRowLayout: Layout {
    var singleRowThreshold: CGFloat = 600
    var rowHeight: CGFloat = 34
    var horizontalSpacing: CGFloat = 8
    var verticalSpacing: CGFloat = 8
    var minSingleRowSearchWidth: CGFloat = 180

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let proposedWidth = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        guard subviews.count >= 2 else {
            guard let width = proposedWidth, width > 0 else {
                return CGSize(width: 240, height: rowHeight)
            }
            return CGSize(width: width, height: rowHeight)
        }

        guard let width = proposedWidth, width > 0 else {
            // 向父容器报告保守最小宽度，避免搜索行在窄窗下反向撑大窗口。
            return CGSize(width: 240, height: rowHeight * 2 + verticalSpacing)
        }

        if width >= singleRowThreshold {
            return CGSize(width: width, height: rowHeight)
        } else {
            return CGSize(width: width, height: rowHeight * 2 + verticalSpacing)
        }
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let searchSubview = subviews.first else { return }
        guard subviews.count >= 2 else {
            searchSubview.place(
                at: bounds.origin,
                proposal: ProposedViewSize(width: bounds.width, height: rowHeight)
            )
            return
        }

        let controlsSubview = subviews[1]
        if bounds.width >= singleRowThreshold {
            let controlsIdealWidth = controlsSubview
                .sizeThatFits(ProposedViewSize(width: nil, height: rowHeight))
                .width
            let maxControlsWidth = max(0, bounds.width - minSingleRowSearchWidth - horizontalSpacing)
            let controlsWidth = min(max(0, controlsIdealWidth), maxControlsWidth)
            let searchWidth = max(0, bounds.width - controlsWidth - horizontalSpacing)
            searchSubview.place(
                at: CGPoint(x: bounds.minX, y: bounds.minY),
                proposal: ProposedViewSize(width: searchWidth, height: rowHeight)
            )
            controlsSubview.place(
                at: CGPoint(x: bounds.minX + searchWidth + horizontalSpacing, y: bounds.minY),
                proposal: ProposedViewSize(width: controlsWidth, height: rowHeight)
            )
        } else {
            searchSubview.place(
                at: CGPoint(x: bounds.minX, y: bounds.minY),
                proposal: ProposedViewSize(width: bounds.width, height: rowHeight)
            )
            controlsSubview.place(
                at: CGPoint(x: bounds.minX, y: bounds.minY + rowHeight + verticalSpacing),
                proposal: ProposedViewSize(width: bounds.width, height: rowHeight)
            )
        }
    }
}

/// 测试版外接扩展市场与油猴脚本平台工作台：
/// - 恒定单行频道栏 + 统一原生感搜索行（零 `ViewThatFits` 防失焦）+ 轻量胶囊筛选轨
/// - 接入开放扩展库（AMO v5）实时在线检索与四层 Safari 兼容预检
/// - 油猴脚本平台支持四源并发聚合与单源检索，安装前审阅高危权限/兼容提醒并串行写入 Userscripts 引擎
/// - 高质感方卡：受控白名单缓存图标、极简状态微点、左竖线单行说明、高对比度置灰态与胶囊主按钮
struct BetaExtensionMarketplaceView: View {
    enum Channel: Hashable {
        case extensions
        case userscripts
        case localDiscovery
    }

    enum CompatibilityFilter: Hashable {
        case compatibleOnly
        case partial
        case incompatible
        case all
    }

    private struct ExtensionListingSnapshot {
        let baseFiltered: [BetaMarketExtensionItem]
        let compatibleCount: Int
        let partialCount: Int
        let blockedCount: Int
        let visibleItems: [BetaMarketExtensionItem]
        let hiddenSearchHitCount: Int
    }

    @ObservedObject var model: ManagerModel
    @Environment(\.managerAppearancePalette) private var palette
    @AppStorage(ManagerSidebarStyle.defaultsKey) private var sidebarStyleRawValue = ManagerSidebarStyle.defaultStyle.rawValue
    @AppStorage(ManagerColorTheme.defaultsKey) private var colorThemeRawValue = ManagerColorTheme.defaultTheme.rawValue

    @State private var activeChannel: Channel = .extensions
    @State private var compatibilityFilter: CompatibilityFilter = .all
    @State private var localDiscoveryCompatibilityFilter: CompatibilityFilter = .all
    @State private var selectedOrigin: BetaMarketOrigin?
    @State private var selectedCategory: BetaMarketCategory?
    @State private var extensionSearchQuery = ""
    @State private var userscriptSearchQuery = ""
    @State private var localDiscoverySearchQuery = ""
    @State private var selectedUserscriptScene: BetaUserscriptScene?
    @State private var selectedUserscriptSort: BetaUserscriptSort = .todayDownload
    @State private var suggestedLocalBrowserDirectories: [BetaLocalBrowserDirectoryCandidate] = []

    @State private var inspectedItem: BetaMarketExtensionItem?
    @State private var inspectedUserscript: BetaUserscriptMarketItem?
    @State private var showingImportSheet = false
    @State private var importLinkInput = ""
    @FocusState private var isSearchFieldFocused: Bool

    private var currentSidebarStyle: ManagerSidebarStyle {
        ManagerSidebarStyle.resolve(sidebarStyleRawValue)
    }

    private var currentColorTheme: ManagerColorTheme {
        ManagerColorTheme.resolve(colorThemeRawValue)
    }

    private var currentSearchQuery: String {
        switch activeChannel {
        case .extensions: return extensionSearchQuery
        case .userscripts: return userscriptSearchQuery
        case .localDiscovery: return localDiscoverySearchQuery
        }
    }

    private var currentSearchQueryBinding: Binding<String> {
        Binding(
            get: { currentSearchQuery },
            set: { newValue in
                switch activeChannel {
                case .extensions: extensionSearchQuery = newValue
                case .userscripts: userscriptSearchQuery = newValue
                case .localDiscovery: localDiscoverySearchQuery = newValue
                }
            }
        )
    }

    private var currentSearchPlaceholder: String {
        switch activeChannel {
        case .extensions:
            return L10n.text("搜扩展名、功能关键词，或粘贴商店链接回车…")
        case .userscripts:
            return L10n.text("搜索脚本或域名（如 bilibili.com），或粘贴脚本链接…")
        case .localDiscovery:
            return L10n.text("筛选已发现的本机扩展，或粘贴本地路径回车…")
        }
    }

    private var gridColumns: [GridItem] {
        [GridItem(.adaptive(minimum: 220, maximum: 280), spacing: 14, alignment: .top)]
    }

    private func computeExtensionListingSnapshot() -> ExtensionListingSnapshot {
        let combined: [BetaMarketExtensionItem]
        if model.betaOnlineExtensionItems.isEmpty {
            combined = model.betaMarketplaceItems
        } else {
            var seenIDs = Set<String>()
            var merged: [BetaMarketExtensionItem] = []
            merged.reserveCapacity(model.betaOnlineExtensionItems.count + model.betaMarketplaceItems.count)
            for item in model.betaOnlineExtensionItems where seenIDs.insert(item.id).inserted {
                merged.append(item)
            }
            for item in model.betaMarketplaceItems where seenIDs.insert(item.id).inserted {
                merged.append(item)
            }
            combined = merged
        }

        let query = extensionSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasMatchingLiveQuery = !model.betaOnlineExtensionItems.isEmpty
            && query.caseInsensitiveCompare(model.betaOnlineSearchQuery) == .orderedSame
        let onlineIDs = hasMatchingLiveQuery ? Set(model.betaOnlineExtensionItems.map(\.id)) : []

        var baseFiltered: [BetaMarketExtensionItem] = []
        baseFiltered.reserveCapacity(combined.count)
        var compatibleCount = 0
        var partialCount = 0
        var blockedCount = 0

        for item in combined {
            if let origin = selectedOrigin, item.origin != origin { continue }
            if let category = selectedCategory, item.category != category { continue }
            if !query.isEmpty {
                if !(hasMatchingLiveQuery && onlineIDs.contains(item.id)) {
                    let matched = item.name.localizedCaseInsensitiveContains(query)
                        || item.descriptionText.localizedCaseInsensitiveContains(query)
                        || item.sourceLabel.localizedCaseInsensitiveContains(query)
                        || item.category.title.localizedCaseInsensitiveContains(query)
                    if !matched { continue }
                }
            }
            baseFiltered.append(item)
            switch item.evaluation.verdict {
            case .compatible: compatibleCount += 1
            case .partial: partialCount += 1
            case .incompatible: blockedCount += 1
            }
        }

        let sortedBase = BetaExtensionCompatibilityGate.sortByAvailability(baseFiltered)

        let visibleItems: [BetaMarketExtensionItem]
        switch compatibilityFilter {
        case .compatibleOnly:
            visibleItems = sortedBase.filter { $0.evaluation.verdict == .compatible }
        case .partial:
            visibleItems = sortedBase.filter { $0.evaluation.verdict == .partial }
        case .incompatible:
            visibleItems = sortedBase.filter { $0.evaluation.verdict == .incompatible }
        case .all:
            visibleItems = sortedBase
        }

        let hiddenCount = (compatibilityFilter == .compatibleOnly && !query.isEmpty)
            ? (partialCount + blockedCount)
            : 0

        return ExtensionListingSnapshot(
            baseFiltered: sortedBase,
            compatibleCount: compatibleCount,
            partialCount: partialCount,
            blockedCount: blockedCount,
            visibleItems: visibleItems,
            hiddenSearchHitCount: hiddenCount
        )
    }

    private func supportsSiteDomainLookup(_ source: BetaUserscriptSource) -> Bool {
        switch source {
        case .all, .greasyFork, .greasyForkCSS:
            return true
        case .scriptCat, .userStylesWorld:
            return false
        }
    }

    private func domainLookupBannerText(domain: String, count: Int) -> String {
        switch model.selectedBetaUserscriptSource {
        case .all:
            return L10n.text("已按目标网站「%@」聚合反查到 %lld 条适用脚本与样式。", domain, count)
        case .greasyForkCSS:
            return L10n.text("已按目标网站「%@」从 Greasy Fork 样式反查到 %lld 条适用样式。", domain, count)
        case .greasyFork, .scriptCat, .userStylesWorld:
            return L10n.text("已按目标网站「%@」从 Greasy Fork 反查到 %lld 条适用脚本。", domain, count)
        }
    }

    private func userscriptErrorBannerText(_ errorDetail: String) -> String {
        switch model.selectedBetaUserscriptSource {
        case .all:
            return L10n.text("全部公开脚本与样式源拉取失败（%@），当前展示内置精选脚本。", errorDetail)
        case .scriptCat:
            return L10n.text("ScriptCat 实时拉取失败（%@），当前展示内置精选脚本。", errorDetail)
        case .greasyFork, .greasyForkCSS, .userStylesWorld:
            return L10n.text("%@ 实时拉取失败（%@），可重试或切回全部来源。", model.selectedBetaUserscriptSource.title, errorDetail)
        }
    }

    private func computeVisibleUserscripts() -> [BetaUserscriptMarketItem] {
        let query = userscriptSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let matchesServerQuery = model.hasLoadedLiveBetaUserscripts
            && model.betaUserscriptLoadedSource == model.selectedBetaUserscriptSource
            && query.caseInsensitiveCompare(model.betaUserscriptLoadedQuery) == .orderedSame
        return model.betaUserscriptItems.filter { item in
            if let scene = selectedUserscriptScene, item.scene != scene {
                return false
            }
            if !query.isEmpty && !matchesServerQuery {
                return item.name.localizedCaseInsensitiveContains(query)
                    || item.descriptionText.localizedCaseInsensitiveContains(query)
                    || item.author.localizedCaseInsensitiveContains(query)
                    || item.matches.joined(separator: " ").localizedCaseInsensitiveContains(query)
            }
            return true
        }
    }

    private func computeLocalDiscoveryListingSnapshot() -> ExtensionListingSnapshot {
        let query = localDiscoverySearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        var filtered: [BetaMarketExtensionItem] = []
        filtered.reserveCapacity(model.betaLocalDiscoveredItems.count)
        var compatibleCount = 0
        var partialCount = 0
        var blockedCount = 0

        for item in model.betaLocalDiscoveredItems {
            if !query.isEmpty {
                let matched = item.name.localizedCaseInsensitiveContains(query)
                    || item.descriptionText.localizedCaseInsensitiveContains(query)
                    || item.sourceLabel.localizedCaseInsensitiveContains(query)
                    || item.category.title.localizedCaseInsensitiveContains(query)
                if !matched { continue }
            }
            filtered.append(item)
            switch item.evaluation.verdict {
            case .compatible: compatibleCount += 1
            case .partial: partialCount += 1
            case .incompatible: blockedCount += 1
            }
        }

        let sortedBase = BetaExtensionCompatibilityGate.sortByAvailability(filtered)
        let visibleItems: [BetaMarketExtensionItem]
        switch localDiscoveryCompatibilityFilter {
        case .compatibleOnly:
            visibleItems = sortedBase.filter { $0.evaluation.verdict == .compatible }
        case .partial:
            visibleItems = sortedBase.filter { $0.evaluation.verdict == .partial }
        case .incompatible:
            visibleItems = sortedBase.filter { $0.evaluation.verdict == .incompatible }
        case .all:
            visibleItems = sortedBase
        }

        return ExtensionListingSnapshot(
            baseFiltered: sortedBase,
            compatibleCount: compatibleCount,
            partialCount: partialCount,
            blockedCount: blockedCount,
            visibleItems: visibleItems,
            hiddenSearchHitCount: 0
        )
    }

    private func refreshSuggestedLocalBrowserDirectories() {
        Task {
            let detected = await Task.detached(priority: .utility) {
                BetaLocalChromiumDiscovery.detectSuggestedBrowserDirectories()
            }.value
            suggestedLocalBrowserDirectories = detected
        }
    }

    private func candidateDisplayTitle(
        _ candidate: BetaLocalBrowserDirectoryCandidate,
        browserCounts: [String: Int]
    ) -> String {
        if (browserCounts[candidate.browserName] ?? 0) > 1 {
            return "\(candidate.browserName) (\(candidate.profileName))"
        }
        return candidate.browserName
    }

    private func latestItem(matching fallback: BetaMarketExtensionItem) -> BetaMarketExtensionItem {
        if let found = model.betaOnlineExtensionItems.first(where: { $0.id == fallback.id }) { return found }
        if let found = model.betaMarketplaceItems.first(where: { $0.id == fallback.id }) { return found }
        if let found = model.betaLocalDiscoveredItems.first(where: { $0.id == fallback.id }) { return found }
        return fallback
    }

    var body: some View {
        // 单次派生计算当前频道所需的列表与计数，避免单帧内重复 O(N) 过滤。
        let extSnapshot: ExtensionListingSnapshot? = activeChannel == .extensions ? computeExtensionListingSnapshot() : nil

        VStack(spacing: 0) {
            slimTwoRowHeader(extensionSnapshot: extSnapshot)
            Rectangle()
                .fill(palette.borderColor)
                .frame(height: 0.5)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if model.isBetaMarketplaceSettingsCorrupted {
                        corruptedSettingsBanner
                    }

                    switch activeChannel {
                    case .extensions:
                        if let extSnapshot {
                            extensionsContent(snapshot: extSnapshot)
                        }
                    case .userscripts:
                        userscriptsContent
                    case .localDiscovery:
                        localDiscoveryContent
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 16)
            }
            .background(palette.canvasBackground)
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
        .onAppear {
            model.ensureBetaMarketplaceReady()
            model.refreshUserscriptsDirectoryStatus(allowWithoutExtension: true)
            model.refreshUserscriptsState(allowWithoutExtension: true)
            refreshSuggestedLocalBrowserDirectories()
            if extensionSearchQuery.isEmpty && !model.betaOnlineSearchQuery.isEmpty {
                extensionSearchQuery = model.betaOnlineSearchQuery
            }
            if userscriptSearchQuery.isEmpty && !model.betaUserscriptLoadedQuery.isEmpty {
                userscriptSearchQuery = model.betaUserscriptLoadedQuery
            }
        }
        .onChange(of: activeChannel) { _, newChannel in
            if newChannel == .userscripts {
                model.refreshUserscriptsDirectoryStatus(allowWithoutExtension: true)
                model.refreshUserscriptsState(allowWithoutExtension: true)
                if !model.hasLoadedLiveBetaUserscripts && !model.isLoadingBetaUserscripts {
                    model.loadBetaUserscripts(query: "", sort: selectedUserscriptSort)
                }
            } else if newChannel == .localDiscovery {
                refreshSuggestedLocalBrowserDirectories()
            }
        }
        .sheet(item: $inspectedItem) { snapshotItem in
            let current = latestItem(matching: snapshotItem)
            ManagerAppearanceProvider(sidebarStyle: currentSidebarStyle, colorTheme: currentColorTheme) {
                BetaCompatibilityReportSheet(
                    item: current,
                    installState: model.betaMarketInstallState(for: current),
                    isLoading: model.loadingBetaMarketItemIDs.contains(current.id),
                    onOpenStorePage: {
                        _ = model.openSafeHTTPSURL(current.storePageURL)
                    },
                    onConfirmInstall: {
                        inspectedItem = nil
                        model.startLoadBetaMarketItem(current, allowPartialConfirmed: current.evaluation.verdict == .partial)
                    }
                )
            }
        }
        .sheet(item: $inspectedUserscript) { script in
            ManagerAppearanceProvider(sidebarStyle: currentSidebarStyle, colorTheme: currentColorTheme) {
                BetaUserscriptDetailSheet(
                    script: script,
                    isInstalled: model.isBetaUserscriptInstalled(script),
                    isInstalling: model.installingBetaUserscriptIDs.contains(script.id),
                    onOpenDetailPage: {
                        _ = model.openSafeHTTPSURL(script.detailPageURL)
                    },
                    onInstall: {
                        inspectedUserscript = nil
                        model.startInstallBetaUserscript(script)
                    }
                )
            }
        }
        .sheet(item: $model.pendingBetaPartialConfirmationItem) { item in
            ManagerAppearanceProvider(sidebarStyle: currentSidebarStyle, colorTheme: currentColorTheme) {
                BetaPartialConfirmationSheet(
                    item: item,
                    onConfirm: {
                        model.pendingBetaPartialConfirmationItem = nil
                        model.startLoadBetaMarketItem(item, allowPartialConfirmed: true)
                    },
                    onCancel: {
                        model.pendingBetaPartialConfirmationItem = nil
                    }
                )
            }
        }
        .sheet(item: $model.pendingBetaUserscriptConfirmation) { pending in
            ManagerAppearanceProvider(sidebarStyle: currentSidebarStyle, colorTheme: currentColorTheme) {
                BetaUserscriptInstallConfirmSheet(
                    pending: pending,
                    onConfirm: {
                        Task { _ = await model.confirmPendingBetaUserscriptInstall() }
                    },
                    onCancel: {
                        model.cancelPendingBetaUserscriptInstall()
                    }
                )
            }
        }
        .sheet(isPresented: $showingImportSheet) {
            ManagerAppearanceProvider(sidebarStyle: currentSidebarStyle, colorTheme: currentColorTheme) {
                BetaImportAndCheckSheet(
                    model: model,
                    linkInput: $importLinkInput
                )
            }
        }
    }

    // MARK: - 顶部提示条（配置损坏告警）

    private var corruptedSettingsBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.shield.fill")
                .foregroundStyle(palette.dangerBadgeText)
            VStack(alignment: .leading, spacing: 2) {
                Text("测试版外接市场配置文件损坏，已保护原文件未覆写")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.dangerBadgeText)
                if let detail = model.betaMarketplaceSettingsCorruptedDetail, !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(palette.secondaryText)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            Button("备份并重置配置") {
                model.resetCorruptedBetaMarketplaceSettings()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 10).fill(palette.dangerBadgeFill))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(palette.dangerBadgeStroke, lineWidth: 0.75))
    }

    // MARK: - 恒定对称顶部控制区（第 1 行频道栏 + 第 2 行统一搜索行 + 第 3 行轻量筛选轨）

    private func slimTwoRowHeader(extensionSnapshot: ExtensionListingSnapshot?) -> some View {
        let hasQuery = !currentSearchQuery.isEmpty
        let isSearchingOnline = (activeChannel == .extensions && model.isSearchingBetaOnlineExtensions)
            || (activeChannel == .userscripts && model.isLoadingBetaUserscripts)

        let channelSwitcher = HStack(spacing: 3) {
            channelSegmentButton(.extensions, title: L10n.text("浏览器扩展"), badge: nil)
            channelSegmentButton(.userscripts, title: L10n.text("油猴脚本"), badge: L10n.text("平台"))
            channelSegmentButton(.localDiscovery, title: L10n.text("本机发现"), badge: nil)
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: 10).fill(palette.cardSecondaryBackground))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(palette.borderColor, lineWidth: 0.5))
        .fixedSize()

        let trailingActions = HStack(spacing: 8) {
            Button {
                showingImportSheet = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                    Text("本地包 / 链接")
                        .font(.system(size: 11.5, weight: .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(palette.primaryText)
                .padding(.horizontal, 10)
                .frame(height: 32)
                .background(RoundedRectangle(cornerRadius: 9).fill(palette.cardBackground))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(palette.borderColor, lineWidth: 0.5))
                .fixedSize()
            }
            .buttonStyle(.plain)
            .help("导入本地扩展包（.crx / .zip / .xpi / 目录）、.user.js / .user.css 脚本样式或粘贴链接体检")

            Button {
                model.showingBetaModuleSheet = true
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 12.5))
                    .foregroundStyle(palette.secondaryText)
                    .frame(width: 32, height: 32)
                    .background(RoundedRectangle(cornerRadius: 9).fill(palette.cardBackground))
                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(palette.borderColor, lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .help("测试版外接市场设置、规则基线与模块开关")
        }
        .fixedSize()

        // 唯一恒定结构身份的搜索框：严禁置于 ViewThatFits 或随输入切换的分支中，确保打字与中文 IME 选词永不失焦。
        let unifiedSearchField = HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(isSearchFieldFocused ? palette.accentColor.opacity(0.85) : palette.tertiaryText)

            TextField(
                "",
                text: currentSearchQueryBinding,
                prompt: Text(currentSearchPlaceholder).foregroundColor(palette.tertiaryText)
            )
            .focused($isSearchFieldFocused)
            .textFieldStyle(.plain)
            .font(.system(size: 12.5))
            .foregroundStyle(palette.primaryText)
            .onSubmit {
                handleOmniSearchSubmit()
            }

            Button {
                currentSearchQueryBinding.wrappedValue = ""
                if activeChannel == .extensions {
                    model.clearBetaOnlineSearch()
                } else if activeChannel == .userscripts {
                    model.loadBetaUserscripts(query: "", sort: selectedUserscriptSort)
                }
                isSearchFieldFocused = true
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.tertiaryText)
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
            .opacity(hasQuery ? 1 : 0)
            .allowsHitTesting(hasQuery)
            .accessibilityHidden(!hasQuery)

            if activeChannel != .localDiscovery {
                Button {
                    handleOmniSearchSubmit()
                } label: {
                    ZStack {
                        Text("搜索")
                            .font(.system(size: 11.5, weight: .medium))
                            .lineLimit(1)
                            .opacity(isSearchingOnline ? 0 : 1)
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.75)
                            .opacity(isSearchingOnline ? 1 : 0)
                    }
                    .foregroundStyle(palette.accentColor)
                    .padding(.horizontal, 10)
                    .frame(height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 6.5)
                            .fill(palette.accentSoftBackground)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6.5)
                            .strokeBorder(palette.accentColor.opacity(0.2), lineWidth: 0.5)
                    )
                    .fixedSize()
                }
                .buttonStyle(.plain)
                .disabled(isSearchingOnline)
            }
        }
        .padding(.leading, 11)
        .padding(.trailing, 5)
        .frame(minWidth: 0, maxWidth: .infinity)
        .frame(height: 34)
        .background(RoundedRectangle(cornerRadius: 9).fill(palette.cardSecondaryBackground))
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(
                    isSearchFieldFocused ? palette.accentColor.opacity(0.65) : palette.borderColor,
                    lineWidth: isSearchFieldFocused ? 1.25 : 0.75
                )
        )

        return VStack(spacing: 10) {
            // 第 1 行：频道切换 + 全局操作（全频道 100% 恒定单行）
            HStack(spacing: 10) {
                ScrollView(.horizontal, showsIndicators: false) {
                    channelSwitcher
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                Spacer(minLength: 8)
                trailingActions
            }
            .frame(height: 32)

            // 第 2 行：统一原生感搜索行 + 右侧频道核心筛选/操作（宽窗 >= 600pt 单行高 34pt，窄窗自动两行且不重建搜索框）
            AdaptiveMarketplaceSearchRowLayout {
                unifiedSearchField

                if activeChannel == .extensions {
                    ScrollView(.horizontal, showsIndicators: false) {
                        extensionsSearchRowControls
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                } else if activeChannel == .userscripts {
                    ScrollView(.horizontal, showsIndicators: false) {
                        userscriptsSearchRowControls
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                }
            }

            // 第 3 行：轻量胶囊筛选轨（扩展页与油猴页视觉完全对称）
            if activeChannel == .extensions, let extensionSnapshot {
                extensionsFilterRow(snapshot: extensionSnapshot)
            } else if activeChannel == .userscripts {
                userscriptsFilterRow
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(palette.cardBackground)
    }

    private var extensionsSearchRowControls: some View {
        HStack(spacing: 6) {
            Menu {
                Button(L10n.text("全部分类")) { selectedCategory = nil }
                Divider()
                ForEach(BetaMarketCategory.allCases, id: \.self) { cat in
                    Button(cat.title) { selectedCategory = cat }
                }
            } label: {
                filterDropdownLabel(
                    title: selectedCategory.map { L10n.text("分类：%@", $0.title) } ?? L10n.text("分类：全部分类"),
                    height: 34,
                    cornerRadius: 9
                )
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            Menu {
                Button(L10n.text("全部生态")) { selectedOrigin = nil }
                Divider()
                ForEach(BetaMarketOrigin.allCases, id: \.self) { origin in
                    Button(origin.title) { selectedOrigin = origin }
                }
            } label: {
                filterDropdownLabel(
                    title: selectedOrigin.map { L10n.text("来源：%@", $0.title) } ?? L10n.text("来源：全部生态"),
                    height: 34,
                    cornerRadius: 9
                )
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .fixedSize()
    }

    private var userscriptsSearchRowControls: some View {
        HStack(spacing: 6) {
            Menu {
                ForEach(BetaUserscriptSource.allCases, id: \.self) { source in
                    Button {
                        model.fetchBetaUserscripts(
                            query: userscriptSearchQuery,
                            sort: selectedUserscriptSort,
                            source: source
                        )
                    } label: {
                        if model.selectedBetaUserscriptSource == source {
                            Label(source.title, systemImage: "checkmark")
                        } else {
                            Text(source.title)
                        }
                    }
                }
            } label: {
                filterDropdownLabel(
                    title: L10n.text("来源：%@", model.selectedBetaUserscriptSource.title),
                    height: 34,
                    cornerRadius: 9
                )
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            Menu {
                ForEach(BetaUserscriptSort.allCases, id: \.self) { sort in
                    Button(sort.title) {
                        selectedUserscriptSort = sort
                        model.fetchBetaUserscripts(query: userscriptSearchQuery, sort: sort)
                    }
                }
            } label: {
                filterDropdownLabel(
                    title: L10n.text("排序：%@", selectedUserscriptSort.title),
                    height: 34,
                    cornerRadius: 9
                )
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            Button {
                model.fetchBetaUserscripts(query: userscriptSearchQuery, sort: selectedUserscriptSort)
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.secondaryText)
                    .frame(width: 34, height: 34)
                    .background(RoundedRectangle(cornerRadius: 9).fill(palette.cardSecondaryBackground))
                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(palette.borderColor, lineWidth: 0.75))
            }
            .buttonStyle(.plain)
            .disabled(model.isLoadingBetaUserscripts)
            .help("刷新当前来源实时脚本列表")
        }
        .fixedSize()
    }

    private func channelSegmentButton(_ channel: Channel, title: String, badge: String?) -> some View {
        let isActive = activeChannel == channel
        return Button {
            activeChannel = channel
        } label: {
            HStack(spacing: 5) {
                Text(title)
                    .font(.system(size: 12, weight: isActive ? .semibold : .medium))
                    .foregroundStyle(isActive ? palette.primaryText : palette.secondaryText)
                    .lineLimit(1)
                if let badge {
                    Text(badge)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.positiveBadgeText)
                        .lineLimit(1)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(palette.positiveBadgeBackground))
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(
                RoundedRectangle(cornerRadius: 7.5)
                    .fill(isActive ? palette.cardBackground : .clear)
                    .shadow(color: isActive ? palette.floatingShadowColor.opacity(0.35) : .clear, radius: 2, y: 1)
            )
            .fixedSize()
        }
        .buttonStyle(.plain)
    }

    private func extensionsFilterRow(snapshot: ExtensionListingSnapshot) -> some View {
        compatibilityFilterRow(snapshot: snapshot, selection: $compatibilityFilter)
    }

    private func compatibilityFilterRow(
        snapshot: ExtensionListingSnapshot,
        selection: Binding<CompatibilityFilter>
    ) -> some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    compatFilterButton(.all, title: L10n.text("全部 (%lld)", snapshot.baseFiltered.count), selection: selection)
                    compatFilterButton(.compatibleOnly, title: L10n.text("仅看可用 (%lld)", snapshot.compatibleCount), selection: selection)
                    compatFilterButton(.partial, title: L10n.text("部分受限 (%lld)", snapshot.partialCount), selection: selection)
                    compatFilterButton(.incompatible, title: L10n.text("已置灰 (%lld)", snapshot.blockedCount), selection: selection)
                }
            }
        }
    }

    private func compatFilterButton(
        _ filter: CompatibilityFilter,
        title: String,
        selection: Binding<CompatibilityFilter>
    ) -> some View {
        let isActive = selection.wrappedValue == filter
        return Button {
            selection.wrappedValue = filter
        } label: {
            Text(title)
                .font(.system(size: 11.5, weight: isActive ? .semibold : .medium))
                .monospacedDigit()
                .lineLimit(1)
                .foregroundStyle(isActive ? palette.accentColor : palette.secondaryText)
                .padding(.horizontal, 9)
                .padding(.vertical, 4.5)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill(isActive ? palette.accentSoftBackground : .clear)
                )
                .fixedSize()
        }
        .buttonStyle(.plain)
    }

    private var userscriptsFilterRow: some View {
        let hostRecord = model.userscriptsExtensionRecord
        return HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    sceneFilterButton(nil, title: L10n.text("全部脚本"))
                    ForEach(BetaUserscriptScene.allCases, id: \.self) { scene in
                        sceneFilterButton(scene, title: scene.title)
                    }
                }
            }

            if model.isBetaUserscriptsHostInstalled {
                Button {
                    if let hostRecord {
                        model.openExtensionsWorkspace(tab: .installed, selecting: hostRecord.id)
                    } else {
                        model.openUserscriptsDirectory()
                    }
                } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(palette.runningDotColor)
                            .frame(width: 6, height: 6)
                        Text(L10n.text("脚本库 (%lld)", model.userscriptsList.count))
                            .font(.system(size: 11.5, weight: .medium))
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                    .foregroundStyle(palette.secondaryText)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4.5)
                    .background(Capsule().fill(palette.cardSecondaryBackground))
                    .overlay(Capsule().strokeBorder(palette.borderColor, lineWidth: 0.5))
                    .fixedSize()
                }
                .buttonStyle(.plain)
                .help("管理本地已安装脚本与宿主扩展")
            }
        }
    }

    private func sceneFilterButton(_ scene: BetaUserscriptScene?, title: String) -> some View {
        let isActive = selectedUserscriptScene == scene
        return Button {
            selectedUserscriptScene = scene
        } label: {
            Text(title)
                .font(.system(size: 11.5, weight: isActive ? .semibold : .medium))
                .lineLimit(1)
                .foregroundStyle(isActive ? palette.accentColor : palette.secondaryText)
                .padding(.horizontal, 9)
                .padding(.vertical, 4.5)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill(isActive ? palette.accentSoftBackground : .clear)
                )
                .fixedSize()
        }
        .buttonStyle(.plain)
    }

    private func filterDropdownLabel(title: String, height: CGFloat = 26, cornerRadius: CGFloat = 7) -> some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(palette.primaryText)
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(palette.tertiaryText)
        }
        .padding(.horizontal, 10)
        .frame(height: height)
        .background(RoundedRectangle(cornerRadius: cornerRadius).fill(palette.cardSecondaryBackground))
        .overlay(RoundedRectangle(cornerRadius: cornerRadius).strokeBorder(palette.borderColor, lineWidth: 0.75))
        .fixedSize()
    }

    // MARK: - 浏览器扩展视图

    @ViewBuilder
    private func extensionsContent(snapshot: ExtensionListingSnapshot) -> some View {
        if !model.betaOnlineExtensionItems.isEmpty {
            HStack(spacing: 10) {
                Image(systemName: "globe")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.accentColor)
                Text(
                    model.betaOnlineSearchQuery.isEmpty
                        ? L10n.text("已联网聚合开放扩展库（AMO）热门扩展，并在下载前完成静态 Safari 权限预检。")
                        : L10n.text("已联网检索开放扩展库「%@」，共命中 %lld 款扩展（已静态预检 Safari 兼容档位）。", model.betaOnlineSearchQuery, model.betaOnlineExtensionItems.count)
                )
                .font(.system(size: 11.5))
                .foregroundStyle(palette.accentColor)
                Spacer()
                Button("返回精选列表") {
                    extensionSearchQuery = ""
                    model.clearBetaOnlineSearch()
                }
                .font(.system(size: 11.5, weight: .semibold))
                .buttonStyle(.plain)
                .foregroundStyle(palette.accentColor)
                .fixedSize()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 10).fill(palette.accentSoftBackground))
        }

        if let onlineError = model.betaOnlineSearchError {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(palette.warningBadgeText)
                Text(L10n.text("在线扩展搜索暂不可用（%@），当前展示本地精选清单。", onlineError))
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.warningBadgeText)
                Spacer(minLength: 8)
                Button("重试") {
                    model.searchBetaOnlineExtensions(query: extensionSearchQuery)
                }
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(palette.warningBadgeText)
                .padding(.horizontal, 9)
                .padding(.vertical, 3.5)
                .background(RoundedRectangle(cornerRadius: 6).fill(palette.cardBackground))
                .buttonStyle(.plain)
                .disabled(model.isSearchingBetaOnlineExtensions)
                .fixedSize()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 10).fill(palette.warningBadgeBackground))
        }

        if snapshot.hiddenSearchHitCount > 0 {
            HStack(spacing: 10) {
                Image(systemName: "sparkles")
                    .foregroundStyle(palette.warningBadgeText)
                Text(L10n.text("「仅看可用」下隐藏了 %lld 款匹配「%@」的部分受限或已置灰扩展。", snapshot.hiddenSearchHitCount, extensionSearchQuery))
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.warningBadgeText)
                Spacer()
                Button("一键查看全部") {
                    compatibilityFilter = .all
                }
                .font(.system(size: 11.5, weight: .semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 7).fill(palette.cardBackground))
                .buttonStyle(.plain)
                .fixedSize()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 10).fill(palette.warningBadgeBackground))
        }

        if snapshot.visibleItems.isEmpty && model.isSearchingBetaOnlineExtensions {
            loadingPlaceholderView(
                title: L10n.text("正在检索开放扩展库…"),
                subtitle: L10n.text("正在联网查询匹配扩展并执行静态 Safari 权限预检，请稍候。")
            )
        } else if snapshot.visibleItems.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "magnifyingglass.circle")
                    .font(.system(size: 28))
                    .foregroundStyle(palette.tertiaryText)
                Text("当前筛选下暂无本地精选匹配")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(palette.primaryText)
                Text("可点击「立即在线搜索」检索开放扩展库 12 万+ 标准扩展，或粘贴商店链接回车直接体检。")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.secondaryText)
                    .multilineTextAlignment(.center)
                HStack(spacing: 10) {
                    Button {
                        model.searchBetaOnlineExtensions(query: extensionSearchQuery)
                        compatibilityFilter = .all
                    } label: {
                        Text(model.isSearchingBetaOnlineExtensions ? L10n.text("搜索中…") : L10n.text("立即在线搜索全网扩展"))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(palette.accentForeground)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(palette.accentColor))
                    }
                    .buttonStyle(.plain)
                    .disabled(model.isSearchingBetaOnlineExtensions)

                    if compatibilityFilter != .all || selectedCategory != nil || selectedOrigin != nil {
                        Button("重置筛选") {
                            compatibilityFilter = .all
                            selectedCategory = nil
                            selectedOrigin = nil
                        }
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.secondaryText)
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 44)
            .background(
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(palette.borderColor, style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
            )
        } else {
            let installStatesByID: [String: BetaMarketInstallState] = Dictionary(
                uniqueKeysWithValues: snapshot.visibleItems.map { ($0.id, model.betaMarketInstallState(for: $0)) }
            )
            LazyVGrid(columns: gridColumns, spacing: 14) {
                ForEach(snapshot.visibleItems) { item in
                    BetaMarketSquareCard(
                        item: item,
                        installState: installStatesByID[item.id] ?? .notInstalled,
                        isLoading: model.loadingBetaMarketItemIDs.contains(item.id),
                        onLoad: {
                            if item.evaluation.verdict == .partial {
                                model.pendingBetaPartialConfirmationItem = item
                            } else {
                                model.startLoadBetaMarketItem(item)
                            }
                        },
                        onInspect: { inspectedItem = item },
                        onOpenInstalled: { recordID in
                            model.extensionsWorkspaceTab = .installed
                            model.selectedExtensionID = recordID
                        }
                    )
                }
            }
        }
    }

    // MARK: - 油猴脚本平台视图

    @ViewBuilder
    private var userscriptsContent: some View {
        let visibleScripts = computeVisibleUserscripts()
        let installedIndex = model.buildBetaInstalledUserscriptIndex()

        if !model.isBetaUserscriptsHostInstalled {
            if model.detectedNativeUserscriptsAppURL != nil {
                // 态 B：本机已装 Userscripts.app，但尚未导入 Safarier 扩展库
                HStack(spacing: 10) {
                    Circle()
                        .fill(palette.runningDotColor)
                        .frame(width: 7, height: 7)
                    Text(L10n.text("检测到本机已安装 Userscripts，一键导入后脚本即刻生效（已收藏 %lld 个）。", model.userscriptsList.count))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.primaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 8)
                    Button {
                        model.importDetectedNativeUserscriptsHost()
                    } label: {
                        HStack(spacing: 5) {
                            if model.isImportingExtension {
                                ProgressView()
                                    .controlSize(.mini)
                                    .scaleEffect(0.75)
                            }
                            Text("一键导入启用")
                                .font(.system(size: 11.5, weight: .semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(palette.accentForeground)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(palette.accentColor))
                        .fixedSize()
                    }
                    .buttonStyle(.plain)
                    .disabled(model.isImportingExtension)

                    if !model.userscriptsList.isEmpty {
                        Button {
                            model.openUserscriptsDirectory()
                        } label: {
                            Text("打开脚本目录")
                                .font(.system(size: 11.5, weight: .medium))
                                .lineLimit(1)
                                .foregroundStyle(palette.secondaryText)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(Capsule().fill(palette.cardSecondaryBackground))
                                .overlay(Capsule().strokeBorder(palette.borderColor, lineWidth: 0.5))
                                .fixedSize()
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 10).fill(palette.cardBackground))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(palette.borderColor, lineWidth: 0.5))
            } else {
                // 态 C：本机尚未安装 Userscripts，引导直达官方免费 Mac App Store 页面
                HStack(spacing: 10) {
                    Circle()
                        .fill(palette.startingDotColor)
                        .frame(width: 7, height: 7)
                    Text(L10n.text("油猴脚本需搭配免费开源 Userscripts 扩展运行（已收藏 %lld 个）。", model.userscriptsList.count))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.primaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 8)
                    Button {
                        _ = model.openUserscriptsAppStorePage()
                    } label: {
                        Text("安装免费 Userscripts")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(palette.accentForeground)
                            .lineLimit(1)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(palette.accentColor))
                            .fixedSize()
                    }
                    .buttonStyle(.plain)

                    Button {
                        model.refreshUserscriptsDirectoryStatus(allowWithoutExtension: true)
                        model.refreshUserscriptsState(allowWithoutExtension: true)
                    } label: {
                        Text("重新检测")
                            .font(.system(size: 11.5, weight: .medium))
                            .lineLimit(1)
                            .foregroundStyle(palette.accentColor)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(palette.accentSoftBackground))
                            .fixedSize()
                    }
                    .buttonStyle(.plain)

                    if !model.userscriptsList.isEmpty {
                        Button {
                            model.openUserscriptsDirectory()
                        } label: {
                            Text("打开脚本目录")
                                .font(.system(size: 11.5, weight: .medium))
                                .lineLimit(1)
                                .foregroundStyle(palette.secondaryText)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(Capsule().fill(palette.cardSecondaryBackground))
                                .overlay(Capsule().strokeBorder(palette.borderColor, lineWidth: 0.5))
                                .fixedSize()
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 10).fill(palette.cardBackground))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(palette.borderColor, lineWidth: 0.5))
            }
        }

        if supportsSiteDomainLookup(model.selectedBetaUserscriptSource),
           model.hasLoadedLiveBetaUserscripts,
           model.betaUserscriptLoadedSource == model.selectedBetaUserscriptSource,
           let matchedDomain = BetaGreasyForkClient.extractSiteDomainQuery(from: model.betaUserscriptLoadedQuery) {
            HStack(spacing: 8) {
                Image(systemName: "globe")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.accentColor)
                Text(domainLookupBannerText(domain: matchedDomain, count: visibleScripts.count))
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.accentColor)
                Spacer(minLength: 8)
                Button("查看全部热门") {
                    userscriptSearchQuery = ""
                    model.fetchBetaUserscripts(
                        query: "",
                        sort: selectedUserscriptSort,
                        source: model.selectedBetaUserscriptSource
                    )
                }
                .font(.system(size: 11.5, weight: .semibold))
                .buttonStyle(.plain)
                .foregroundStyle(palette.accentColor)
                .fixedSize()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 10).fill(palette.accentSoftBackground))
        }

        if let usError = model.betaUserscriptError {
            HStack(spacing: 8) {
                Image(systemName: "wifi.exclamationmark")
                    .foregroundStyle(palette.warningBadgeText)
                Text(userscriptErrorBannerText(usError))
                .font(.system(size: 11.5))
                .foregroundStyle(palette.warningBadgeText)
                Spacer(minLength: 8)
                if model.selectedBetaUserscriptSource != .all {
                    Button("切回全部来源") {
                        model.fetchBetaUserscripts(
                            query: userscriptSearchQuery,
                            sort: selectedUserscriptSort,
                            source: .all
                        )
                    }
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(palette.accentColor)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3.5)
                    .background(RoundedRectangle(cornerRadius: 6).fill(palette.cardBackground))
                    .buttonStyle(.plain)
                    .disabled(model.isLoadingBetaUserscripts)
                    .fixedSize()
                }
                Button("重试") {
                    model.fetchBetaUserscripts(query: userscriptSearchQuery, sort: selectedUserscriptSort)
                }
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(palette.warningBadgeText)
                .padding(.horizontal, 9)
                .padding(.vertical, 3.5)
                .background(RoundedRectangle(cornerRadius: 6).fill(palette.cardBackground))
                .buttonStyle(.plain)
                .disabled(model.isLoadingBetaUserscripts)
                .fixedSize()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 10).fill(palette.warningBadgeBackground))
        }

        if visibleScripts.isEmpty && model.isLoadingBetaUserscripts {
            loadingPlaceholderView(
                title: L10n.text("正在拉取油猴脚本列表…"),
                subtitle: model.selectedBetaUserscriptSource == .all
                    ? L10n.text("正在并发检索全部公开脚本与样式源并融合结果，请稍候。")
                    : L10n.text("正在检索 %@ 社区脚本并解析元信息，请稍候。", model.selectedBetaUserscriptSource.title)
            )
        } else if visibleScripts.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "scroll")
                    .font(.system(size: 28))
                    .foregroundStyle(palette.tertiaryText)
                Text("未找到匹配的油猴脚本")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(palette.primaryText)
                Text("试试搜索关键词或网站域名（如「B站」「bilibili.com」「site:github.com」），或在顶部搜索栏粘贴 Greasy Fork / ScriptCat / OpenUserJS / UserStyles.world 链接（.user.js / .user.css）回车安装。")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.secondaryText)
                    .multilineTextAlignment(.center)
                if model.selectedBetaUserscriptSource != .all {
                    Button("切回全部来源") {
                        model.fetchBetaUserscripts(
                            query: userscriptSearchQuery,
                            sort: selectedUserscriptSort,
                            source: .all
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 44)
            .background(
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(palette.borderColor, style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
            )
        } else {
            LazyVGrid(columns: gridColumns, spacing: 14) {
                ForEach(visibleScripts) { script in
                    BetaUserscriptSquareCard(
                        script: script,
                        isInstalled: installedIndex.contains(script),
                        isInstalling: model.installingBetaUserscriptIDs.contains(script.id),
                        onInstall: { model.startInstallBetaUserscript(script) },
                        onInspect: { inspectedUserscript = script }
                    )
                }
            }
        }
    }

    // MARK: - 本机浏览器扩展发现视图

    @ViewBuilder
    private var localDiscoveryContent: some View {
        let localSnapshot = computeLocalDiscoveryListingSnapshot()
        let visibleLocal = localSnapshot.visibleItems
        let inaccessibleSet = Set(model.betaLocalInaccessibleDirectories)
        let authorizedPathSet = Set(
            model.betaMarketplaceSettings.authorizedLocalDirectories.map {
                URL(fileURLWithPath: $0).standardizedFileURL.path
            }
        )
        let browserCounts = Dictionary(grouping: suggestedLocalBrowserDirectories, by: \.browserName).mapValues(\.count)
        let unauthorizedCandidates = suggestedLocalBrowserDirectories.filter {
            !authorizedPathSet.contains($0.directoryURL.standardizedFileURL.path)
        }
        let authorizeButtonTitle = model.betaMarketplaceSettings.authorizedLocalDirectories.isEmpty
            ? L10n.text("授权选择目录…")
            : L10n.text("添加目录…")

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("本机浏览器扩展按需只读发现")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.primaryText)
                    Text("支持 Chrome / Edge / Brave / Arc 等 Chromium 浏览器；绝不静默扫描，仅在你显式授权目录后读取清单并执行四层 Safari 兼容性体检。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.secondaryText)
                }
                Spacer()
                if !suggestedLocalBrowserDirectories.isEmpty {
                    Menu {
                        ForEach(suggestedLocalBrowserDirectories) { candidate in
                            let title = candidateDisplayTitle(candidate, browserCounts: browserCounts)
                            let isAuthorized = authorizedPathSet.contains(candidate.directoryURL.standardizedFileURL.path)
                            Button {
                                presentLocalBrowserDirectoryPicker(
                                    initialDirectory: candidate.directoryURL,
                                    suggestedBrowserName: title
                                )
                            } label: {
                                if isAuthorized {
                                    Label(title, systemImage: "checkmark")
                                } else {
                                    Label(title, systemImage: "folder")
                                }
                            }
                        }
                        Divider()
                        Button("选择其他目录…") {
                            presentLocalBrowserDirectoryPicker(
                                initialDirectory: FileManager.default.homeDirectoryForCurrentUser
                                    .appendingPathComponent("Library/Application Support", isDirectory: true)
                            )
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(authorizeButtonTitle)
                                .font(.system(size: 12, weight: .semibold))
                                .lineLimit(1)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9.5, weight: .bold))
                        }
                        .foregroundStyle(palette.accentForeground)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6.5)
                        .background(Capsule().fill(palette.accentColor))
                        .fixedSize()
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                } else {
                    Button {
                        presentLocalBrowserDirectoryPicker()
                    } label: {
                        Text(authorizeButtonTitle)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(palette.accentForeground)
                            .lineLimit(1)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6.5)
                            .background(Capsule().fill(palette.accentColor))
                            .fixedSize()
                    }
                    .buttonStyle(.plain)
                }

                if !model.betaMarketplaceSettings.authorizedLocalDirectories.isEmpty {
                    Button {
                        model.scanAuthorizedLocalChromiumDirectories()
                    } label: {
                        Text(model.isScanningBetaLocalExtensions ? L10n.text("扫描中…") : L10n.text("重新扫描"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.primaryText)
                            .lineLimit(1)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6.5)
                            .background(Capsule().fill(palette.cardSecondaryBackground))
                            .fixedSize()
                    }
                    .buttonStyle(.plain)
                    .disabled(model.isScanningBetaLocalExtensions)
                }
            }

            if !unauthorizedCandidates.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("检测到本机浏览器扩展目录（点击定位授权）")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.secondaryText)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(unauthorizedCandidates) { candidate in
                                let title = candidateDisplayTitle(candidate, browserCounts: browserCounts)
                                Button {
                                    presentLocalBrowserDirectoryPicker(
                                        initialDirectory: candidate.directoryURL,
                                        suggestedBrowserName: title
                                    )
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: "folder.badge.plus")
                                            .font(.system(size: 11))
                                            .foregroundStyle(palette.accentColor)
                                        Text(verbatim: title)
                                            .font(.system(size: 11.5, weight: .medium))
                                            .foregroundStyle(palette.primaryText)
                                            .lineLimit(1)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Capsule().fill(palette.accentSoftBackground))
                                    .overlay(Capsule().strokeBorder(palette.accentColor.opacity(0.22), lineWidth: 0.5))
                                    .fixedSize()
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }

            if !model.betaMarketplaceSettings.authorizedLocalDirectories.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.text("已授权目录（%lld）", model.betaMarketplaceSettings.authorizedLocalDirectories.count))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.secondaryText)

                    ForEach(model.betaMarketplaceSettings.authorizedLocalDirectories, id: \.self) { dirPath in
                        let isInaccessible = inaccessibleSet.contains(dirPath)
                        let displayDir = (dirPath as NSString).abbreviatingWithTildeInPath
                        HStack(spacing: 8) {
                            Image(systemName: isInaccessible ? "exclamationmark.triangle.fill" : "folder")
                                .font(.system(size: 11))
                                .foregroundStyle(isInaccessible ? palette.warningBadgeText : palette.secondaryText)
                            Text(verbatim: displayDir)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(isInaccessible ? palette.warningBadgeText : palette.primaryText)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if isInaccessible {
                                Text("无法读取")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(palette.warningBadgeText)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(Capsule().fill(palette.warningBadgeBackground))
                                    .fixedSize()
                            }
                            Spacer(minLength: 6)
                            Button {
                                model.removeAuthorizedLocalChromiumDirectory(dirPath)
                            } label: {
                                Text("移除")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(palette.dangerBadgeText)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(RoundedRectangle(cornerRadius: 6).fill(palette.dangerBadgeFill))
                            }
                            .buttonStyle(.plain)
                            .fixedSize()
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 8).fill(palette.cardSecondaryBackground))
                    }
                }
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14).fill(palette.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(palette.borderColor, lineWidth: 0.5))

        if !model.betaLocalInaccessibleDirectories.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: "lock.shield")
                    .foregroundStyle(palette.warningBadgeText)
                Text(L10n.text("有 %lld 个已登记目录暂时无法读取，可在上方直接移除失效目录或重新授权。", model.betaLocalInaccessibleDirectories.count))
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.warningBadgeText)
                Spacer()
                Button("重新授权目录…") {
                    presentLocalBrowserDirectoryPicker()
                }
                .font(.system(size: 11.5, weight: .semibold))
                .buttonStyle(.plain)
                .foregroundStyle(palette.warningBadgeText)
                .fixedSize()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 10).fill(palette.warningBadgeBackground))
        }

        if !localSnapshot.baseFiltered.isEmpty {
            compatibilityFilterRow(snapshot: localSnapshot, selection: $localDiscoveryCompatibilityFilter)
        }

        if visibleLocal.isEmpty && model.isScanningBetaLocalExtensions {
            loadingPlaceholderView(
                title: L10n.text("正在扫描已授权本机扩展目录…"),
                subtitle: L10n.text("正在读取扩展清单、执行版本去重与静态 Safari 兼容体检，请稍候。")
            )
        } else if visibleLocal.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "folder.badge.questionmark")
                    .font(.system(size: 26))
                    .foregroundStyle(palette.tertiaryText)
                Text(
                    model.betaMarketplaceSettings.authorizedLocalDirectories.isEmpty
                        ? L10n.text("尚未授权本机浏览器扩展目录")
                        : (model.betaLocalDiscoveredItems.isEmpty
                           ? L10n.text("在已授权目录中未发现可解析的 Web 扩展")
                           : L10n.text("未找到匹配的本机扩展"))
                )
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(palette.secondaryText)
                if !localSnapshot.baseFiltered.isEmpty && localDiscoveryCompatibilityFilter != .all {
                    Button("查看全部") {
                        localDiscoveryCompatibilityFilter = .all
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 44)
        } else {
            let installStatesByID: [String: BetaMarketInstallState] = Dictionary(
                uniqueKeysWithValues: visibleLocal.map { ($0.id, model.betaMarketInstallState(for: $0)) }
            )
            LazyVGrid(columns: gridColumns, spacing: 14) {
                ForEach(visibleLocal) { item in
                    BetaMarketSquareCard(
                        item: item,
                        installState: installStatesByID[item.id] ?? .notInstalled,
                        isLoading: model.loadingBetaMarketItemIDs.contains(item.id),
                        onLoad: {
                            if item.evaluation.verdict == .partial {
                                model.pendingBetaPartialConfirmationItem = item
                            } else {
                                model.startLoadBetaMarketItem(item)
                            }
                        },
                        onInspect: { inspectedItem = item },
                        onOpenInstalled: { recordID in
                            model.extensionsWorkspaceTab = .installed
                            model.selectedExtensionID = recordID
                        }
                    )
                }
            }
        }
    }

    private func loadingPlaceholderView(title: String, subtitle: String) -> some View {
        VStack(spacing: 10) {
            ProgressView()
                .controlSize(.regular)
            Text(title)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(palette.primaryText)
            Text(subtitle)
                .font(.system(size: 12))
                .foregroundStyle(palette.secondaryText)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(palette.cardBackground.opacity(0.6))
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .strokeBorder(palette.borderColor, lineWidth: 0.75)
                )
        )
    }

    // MARK: - 统一智能搜索与链接路由

    private func handleOmniSearchSubmit() {
        let trimmed = currentSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("https://") || trimmed.lowercased().hasPrefix("http://") {
            if BetaUserscriptURLResolver.resolveScriptDownloadURL(trimmed) != nil {
                model.startInstallBetaUserscript(fromURLString: trimmed)
            } else if activeChannel == .userscripts,
                      supportsSiteDomainLookup(model.selectedBetaUserscriptSource),
                      BetaGreasyForkClient.extractSiteDomainQuery(from: trimmed) != nil {
                model.fetchBetaUserscripts(
                    query: trimmed,
                    sort: selectedUserscriptSort,
                    source: model.selectedBetaUserscriptSource
                )
            } else {
                importLinkInput = trimmed
                showingImportSheet = true
                model.runBetaPackageCheck(rawInput: trimmed)
            }
            return
        }

        // 支持直接粘贴本地文件路径（含 ~/ 展开）回车安装油猴脚本 / 用户样式或启动四层扩展体检
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~/") {
            let expanded = (trimmed as NSString).expandingTildeInPath
            if FileManager.default.fileExists(atPath: expanded) {
                let localURL = URL(fileURLWithPath: expanded)
                if BetaUserscriptURLResolver.isSupportedScriptFileExtension(localURL.lastPathComponent) {
                    model.startInstallBetaUserscript(fromLocalFile: localURL)
                } else {
                    importLinkInput = expanded
                    showingImportSheet = true
                    model.runBetaPackageCheck(rawInput: expanded)
                }
                return
            }
        }

        switch activeChannel {
        case .extensions:
            model.searchBetaOnlineExtensions(query: trimmed)
            if !trimmed.isEmpty {
                compatibilityFilter = .all
            }
        case .userscripts:
            model.fetchBetaUserscripts(query: trimmed, sort: selectedUserscriptSort)
        case .localDiscovery:
            break
        }
    }

    /// 非阻塞异步选择本机浏览器扩展目录（禁止模态 `runModal()` 阻塞主线程）。
    private func presentLocalBrowserDirectoryPicker(
        initialDirectory: URL? = nil,
        suggestedBrowserName: String? = nil
    ) {
        let panel = NSOpenPanel()
        if let suggestedBrowserName, !suggestedBrowserName.isEmpty {
            panel.title = L10n.text("授权只读发现 %@ 扩展目录", suggestedBrowserName)
        } else {
            panel.title = L10n.text("选择本机浏览器扩展目录（仅只读发现）")
        }
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true

        let fm = FileManager.default
        let authorizedPathSet = Set(
            model.betaMarketplaceSettings.authorizedLocalDirectories.map {
                URL(fileURLWithPath: $0).standardizedFileURL.path
            }
        )
        let firstUnauthorized = suggestedLocalBrowserDirectories.first {
            !authorizedPathSet.contains($0.directoryURL.standardizedFileURL.path)
        }?.directoryURL
        let appSupport = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)

        if let initialDirectory, fm.fileExists(atPath: initialDirectory.path) {
            panel.directoryURL = initialDirectory
        } else if let firstUnauthorized, fm.fileExists(atPath: firstUnauthorized.path) {
            panel.directoryURL = firstUnauthorized
        } else if fm.fileExists(atPath: appSupport.path) {
            panel.directoryURL = appSupport
        }

        let handleResponse: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                model.authorizeAndScanLocalChromiumDirectory(url)
            }
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: window, completionHandler: handleResponse)
        } else {
            panel.begin(completionHandler: handleResponse)
        }
    }
}

// MARK: - 扩展方卡（受控缓存图标 + 极简状态微点 + 高对比度置灰态 + 胶囊主按钮）

private struct BetaMarketSquareCard: View {
    let item: BetaMarketExtensionItem
    let installState: BetaMarketInstallState
    let isLoading: Bool
    let onLoad: () -> Void
    let onInspect: () -> Void
    let onOpenInstalled: (UUID) -> Void

    @Environment(\.managerAppearancePalette) private var palette
    @State private var isHovering = false

    private var isBlocked: Bool {
        if case .upgradeBlockedIncompatible = installState { return true }
        return item.evaluation.verdict == .incompatible
    }

    private var isPartial: Bool {
        item.evaluation.verdict == .partial && !isBlocked
    }

    private var isStorePageOnly: Bool {
        item.localPath == nil && item.downloadURL == nil && item.storePageURL != nil
    }

    private var hoverTooltipText: String {
        var lines = ["\(item.name)  v\(item.version) · \(item.sourceLabel)", item.descriptionText]
        if let reason = item.evaluation.blockReason, !reason.isEmpty {
            lines.append(L10n.text("拦截原因：%@", reason))
        } else if let firstWarn = item.evaluation.degradedCapabilities.first {
            lines.append(L10n.text("部分受限：%@", firstWarn))
        }
        if let alt = item.evaluation.alternativeHint, !alt.isEmpty {
            lines.append(L10n.text("替代建议：%@", alt))
        }
        return lines.joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                BetaItemIconBadge(
                    symbol: item.iconSymbol,
                    tintHex: item.iconTintHex,
                    imageURLString: item.iconImageURL,
                    desaturated: isBlocked
                )
                Spacer(minLength: 6)
                statusMicroBadge
            }

            Text(item.name)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(isBlocked ? palette.secondaryText : palette.primaryText)
                .lineLimit(1)
                .padding(.top, 11)

            HStack(spacing: 4) {
                Text(item.sourceLabel)
                if let rating = item.ratingText {
                    Text(verbatim: "· ★ \(rating)")
                }
                if let users = item.usersCountText {
                    Text(verbatim: "· \(users)")
                } else if item.ratingText == nil {
                    Text(verbatim: "· v\(item.version)")
                }
            }
            .font(.system(size: 11))
            .monospacedDigit()
            .foregroundStyle(palette.secondaryText)
            .lineLimit(1)
            .padding(.top, 2)

            Text(item.descriptionText)
                .font(.system(size: 12))
                .foregroundStyle(palette.secondaryText)
                .lineLimit(2)
                .lineSpacing(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 7)

            if let note = compactSemanticNote {
                HStack(spacing: 7) {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(note.barColor)
                        .frame(width: 2.5, height: 14)
                    Text(note.text)
                        .font(.system(size: 11))
                        .foregroundStyle(note.textColor)
                        .lineLimit(1)
                }
                .padding(.top, 9)
            }

            Spacer(minLength: 10)

            Rectangle()
                .fill(palette.borderColor.opacity(0.75))
                .frame(height: 0.5)
                .padding(.bottom, 9)

            HStack(spacing: 8) {
                Button("体检详情", action: onInspect)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(palette.secondaryText)
                    .buttonStyle(.plain)

                Spacer(minLength: 4)

                capsuleActionButton
            }
        }
        .padding(14)
        .frame(minHeight: 206, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(isBlocked ? palette.cardSecondaryBackground : palette.cardBackground)
                .shadow(
                    color: palette.floatingShadowColor.opacity(isHovering ? 0.55 : 0.16),
                    radius: isHovering ? 12 : 3,
                    y: isHovering ? 5 : 1
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(isHovering ? palette.strongBorderColor : palette.borderColor, lineWidth: 0.5)
        )
        .offset(y: isHovering && !isBlocked ? -1.5 : 0)
        .animation(.easeOut(duration: 0.16), value: isHovering)
        .help(hoverTooltipText)
        .onHover { hovering in
            isHovering = hovering
        }
    }

    @ViewBuilder
    private var statusMicroBadge: some View {
        switch installState {
        case .nativeSafariInstalled:
            microPill(dot: palette.runningDotColor, text: L10n.text("已有原生版"), textColor: palette.positiveBadgeText, bg: palette.positiveBadgeBackground)
        case .installed:
            microPill(dot: palette.runningDotColor, text: L10n.text("已安装"), textColor: palette.positiveBadgeText, bg: palette.positiveBadgeBackground)
        case .upgradeAvailable:
            microPill(dot: palette.accentColor, text: L10n.text("可升级"), textColor: palette.accentColor, bg: palette.accentSoftBackground)
        case .upgradeBlockedIncompatible:
            microDot(color: palette.dangerBadgeText, text: L10n.text("升级受阻"), textColor: palette.dangerBadgeText)
        case .notInstalled:
            if isBlocked {
                microDot(color: palette.secondaryText, text: L10n.text("不支持"), textColor: palette.secondaryText)
            } else if isPartial {
                microDot(color: palette.startingDotColor, text: L10n.text("部分受限"), textColor: palette.warningBadgeText)
            } else {
                microDot(color: palette.runningDotColor, text: L10n.text("可用"), textColor: palette.positiveBadgeText)
            }
        }
    }

    private func microDot(color: Color, text: String, textColor: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(textColor)
        }
    }

    private func microPill(dot: Color, text: String, textColor: Color, bg: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(dot).frame(width: 6, height: 6)
            Text(text)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(textColor)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Capsule().fill(bg))
    }

    private var compactSemanticNote: (barColor: Color, textColor: Color, text: String)? {
        switch installState {
        case .nativeSafariInstalled(let rec):
            return (palette.runningDotColor, palette.positiveBadgeText, L10n.text("已装原生 Safari 版 v%@", rec.version))
        case .upgradeBlockedIncompatible(_, _, let reason):
            return (palette.dangerBadgeText, palette.dangerBadgeText, reason)
        default:
            if isBlocked, let reason = item.evaluation.blockReason {
                return (palette.secondaryText, palette.secondaryText, reason)
            }
            if isPartial, let firstWarn = item.evaluation.degradedCapabilities.first {
                return (palette.startingDotColor, palette.secondaryText, L10n.text("降级 · %@", firstWarn))
            }
            return nil
        }
    }

    @ViewBuilder
    private var capsuleActionButton: some View {
        switch installState {
        case .nativeSafariInstalled(let rec):
            Button { onOpenInstalled(rec.id) } label: {
                Text("看原生版")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(palette.secondaryText)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 4.5)
                    .background(Capsule().fill(palette.cardSecondaryBackground))
            }
            .buttonStyle(.plain)
        case .installed(let rec):
            Button { onOpenInstalled(rec.id) } label: {
                Text("已安装")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(palette.secondaryText)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 4.5)
                    .background(Capsule().fill(palette.cardSecondaryBackground))
            }
            .buttonStyle(.plain)
        case .upgradeBlockedIncompatible:
            Button(action: onInspect) {
                Text("查看原因")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(palette.secondaryText)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 4.5)
                    .background(Capsule().fill(palette.cardBackground))
                    .overlay(Capsule().strokeBorder(palette.borderColor, lineWidth: 0.5))
            }
            .buttonStyle(.plain)
        case .upgradeAvailable:
            Button(action: onLoad) {
                Text(isLoading ? L10n.text("升级中…") : (isStorePageOnly ? L10n.text("前往商店页") : L10n.text("升级")))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(palette.accentForeground)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 4.5)
                    .background(Capsule().fill(palette.accentColor))
            }
            .buttonStyle(.plain)
            .disabled(isLoading)
        case .notInstalled:
            if isBlocked {
                Button(action: onInspect) {
                    Text("查看原因")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.secondaryText)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 4.5)
                        .background(Capsule().fill(palette.cardBackground))
                        .overlay(Capsule().strokeBorder(palette.borderColor, lineWidth: 0.5))
                }
                .buttonStyle(.plain)
            } else if isStorePageOnly {
                Button(action: onLoad) {
                    Text("前往商店页")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.primaryText)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 4.5)
                        .background(Capsule().fill(palette.cardSecondaryBackground))
                        .overlay(Capsule().strokeBorder(palette.borderColor, lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .disabled(isLoading)
            } else if isPartial {
                Button(action: onLoad) {
                    Text(isLoading ? L10n.text("安装中…") : L10n.text("了解并安装"))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(palette.warningBadgeText)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 4.5)
                        .background(Capsule().fill(palette.warningBadgeBackground))
                        .overlay(Capsule().strokeBorder(palette.warningBadgeBorder, lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .disabled(isLoading)
            } else {
                Button(action: onLoad) {
                    Text(isLoading ? L10n.text("安装中…") : L10n.text("安装"))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(palette.accentForeground)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 4.5)
                        .background(Capsule().fill(palette.accentColor))
                }
                .buttonStyle(.plain)
                .disabled(isLoading)
            }
        }
    }
}

// MARK: - 油猴脚本方卡

private struct BetaUserscriptSquareCard: View {
    let script: BetaUserscriptMarketItem
    let isInstalled: Bool
    let isInstalling: Bool
    let onInstall: () -> Void
    let onInspect: () -> Void

    @Environment(\.managerAppearancePalette) private var palette
    @State private var isHovering = false

    private var primaryMatchBadge: String? {
        guard let raw = script.matches.first else { return nil }
        return raw
            .replacingOccurrences(of: "*://", with: "")
            .replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "/*", with: "")
    }

    private var hoverTooltipText: String {
        var lines = ["\(script.name)  v\(script.version) · \(script.author)", script.descriptionText]
        if !script.matches.isEmpty {
            lines.append("@match: \(script.matches.joined(separator: ", "))")
        }
        return lines.joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                BetaItemIconBadge(
                    symbol: script.iconSymbol,
                    tintHex: script.iconTintHex,
                    imageURLString: script.iconImageURL,
                    desaturated: false
                )
                Spacer(minLength: 6)
                Text(isInstalled ? L10n.text("✓ 已入脚本库") : L10n.text("原生脚本免受限"))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(isInstalled ? palette.positiveBadgeText : palette.secondaryText)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(isInstalled ? palette.positiveBadgeBackground : palette.cardSecondaryBackground))
            }

            Text(script.name)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(palette.primaryText)
                .lineLimit(1)
                .padding(.top, 11)

            HStack(spacing: 4) {
                Text(script.sourceLabel)
                if let rating = script.ratingText {
                    Text(verbatim: "· ★ \(rating)")
                }
                if let installs = script.installCountText {
                    Text(verbatim: "· \(installs)")
                }
            }
            .font(.system(size: 11))
            .monospacedDigit()
            .foregroundStyle(palette.secondaryText)
            .lineLimit(1)
            .padding(.top, 2)

            Text(script.descriptionText)
                .font(.system(size: 12))
                .foregroundStyle(palette.secondaryText)
                .lineLimit(2)
                .lineSpacing(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 7)

            if primaryMatchBadge != nil || script.todayInstallText != nil {
                HStack(spacing: 6) {
                    if let match = primaryMatchBadge {
                        Text(verbatim: match)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(palette.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 5).fill(palette.cardSecondaryBackground))
                    }
                    Spacer(minLength: 4)
                    if let today = script.todayInstallText {
                        Text(L10n.text("今日 %@", today))
                            .font(.system(size: 10.5))
                            .monospacedDigit()
                            .foregroundStyle(palette.tertiaryText)
                            .fixedSize()
                    }
                }
                .padding(.top, 9)
            }

            Spacer(minLength: 10)

            Rectangle()
                .fill(palette.borderColor.opacity(0.75))
                .frame(height: 0.5)
                .padding(.bottom, 9)

            HStack(spacing: 8) {
                Button("元信息与权限", action: onInspect)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(palette.secondaryText)
                    .buttonStyle(.plain)

                Spacer(minLength: 4)

                if isInstalled {
                    Button(action: onInspect) {
                        Text("已安装")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(palette.secondaryText)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 4.5)
                            .background(Capsule().fill(palette.cardSecondaryBackground))
                    }
                    .buttonStyle(.plain)
                } else {
                    Button(action: onInstall) {
                        Text(isInstalling ? L10n.text("安装中…") : L10n.text("安装脚本"))
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(palette.accentForeground)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 4.5)
                            .background(Capsule().fill(palette.accentColor))
                    }
                    .buttonStyle(.plain)
                    .disabled(isInstalling)
                }
            }
        }
        .padding(14)
        .frame(minHeight: 206, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(palette.cardBackground)
                .shadow(
                    color: palette.floatingShadowColor.opacity(isHovering ? 0.55 : 0.16),
                    radius: isHovering ? 12 : 3,
                    y: isHovering ? 5 : 1
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(isHovering ? palette.strongBorderColor : palette.borderColor, lineWidth: 0.5)
        )
        .offset(y: isHovering ? -1.5 : 0)
        .animation(.easeOut(duration: 0.16), value: isHovering)
        .help(hoverTooltipText)
        .onHover { hovering in
            isHovering = hovering
        }
    }
}

// MARK: - 受控安全图标组件（NSCache + 白名单 + .ephemeral 有界流式，零裸 AsyncImage）

private struct BetaItemIconBadge: View {
    let symbol: String
    let tintHex: String
    let imageURLString: String?
    let desaturated: Bool

    @Environment(\.managerAppearancePalette) private var palette
    @State private var loadedImage: NSImage?

    private var baseColor: Color {
        Color(betaHex: tintHex)
    }

    private var cachedOrLoadedImage: NSImage? {
        if let loadedImage { return loadedImage }
        if let imageURLString {
            return BetaSafeIconLoader.shared.cachedImage(for: imageURLString)
        }
        return nil
    }

    var body: some View {
        Group {
            if let nsImage = cachedOrLoadedImage {
                Image(nsImage: nsImage)
                    .resizable()
                    .scaledToFit()
                    .padding(4)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.04)))
            } else {
                fallbackBadge
            }
        }
        .frame(width: 40, height: 40)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .saturation(desaturated ? 0.15 : 1.0)
        .task(id: imageURLString) {
            guard let imageURLString, !imageURLString.isEmpty else {
                loadedImage = nil
                return
            }
            if let hit = BetaSafeIconLoader.shared.cachedImage(for: imageURLString) {
                loadedImage = hit
                return
            }
            loadedImage = nil
            let fetched = await BetaSafeIconLoader.shared.loadImage(from: imageURLString)
            guard !Task.isCancelled else { return }
            loadedImage = fetched
        }
    }

    private var fallbackBadge: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10)
                .fill(
                    LinearGradient(
                        colors: [baseColor.opacity(0.92), baseColor],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            Text(verbatim: symbol)
                .font(.system(size: 13.5, weight: .bold, design: .rounded))
                .foregroundStyle(palette.accentForeground)
        }
    }
}

// MARK: - 弹窗：统一导入与链接体检 / 四层体检 / 油猴详情 / 油猴高危权限确认 / 部分受限确认 / 首次告知 / 模块管理

private struct BetaImportAndCheckSheet: View {
    @ObservedObject var model: ManagerModel
    @Binding var linkInput: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managerAppearancePalette) private var palette

    private var isInstallingUserscript: Bool {
        !model.installingBetaUserscriptIDs.isEmpty
    }

    private var isBusy: Bool {
        model.betaPackageCheckState?.isRunning == true || isInstallingUserscript
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("通过链接或本地文件导入")
                    .font(.headline)
                    .foregroundStyle(palette.primaryText)
                Spacer()
                Button("关闭") { dismiss() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("粘贴扩展商店、GitHub 发布包或油猴脚本 / 用户样式链接")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.secondaryText)
                HStack(spacing: 8) {
                    TextField(
                        "支持 Chrome / Edge / AMO / GitHub / Greasy Fork / OpenUserJS / UserStyles.world（.user.js / .user.css）",
                        text: $linkInput
                    )
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        submitImportInput()
                    }
                    Button(isInstallingUserscript ? L10n.text("导入中…") : L10n.text("解析并体检")) {
                        submitImportInput()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(linkInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isBusy)
                }
            }

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("选择本地扩展包或油猴脚本 / 用户样式文件")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.primaryText)
                    Text("自动识别 .crx / .zip / .xpi / 扩展目录（走四层体检）或 .user.js / .user.css（预览权限后写入脚本库）")
                        .font(.caption2)
                        .foregroundStyle(palette.secondaryText)
                }
                Spacer()
                Button("选择本地文件…") {
                    presentUnifiedLocalFilePicker()
                }
                .buttonStyle(.bordered)
                .disabled(isBusy)
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10).fill(palette.cardSecondaryBackground))

            if isInstallingUserscript {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在解析并导入脚本或样式，请稍候…")
                        .font(.caption)
                        .foregroundStyle(palette.secondaryText)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(palette.cardSecondaryBackground))
            }

            if let check = model.betaPackageCheckState {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(check.candidateName)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(palette.primaryText)
                            Text(verbatim: "\(check.origin.title) · v\(check.candidateVersion)")
                                .font(.caption)
                                .foregroundStyle(palette.secondaryText)
                        }
                        Spacer()
                        if check.isRunning {
                            ProgressView().controlSize(.small)
                        } else if check.isLoaded {
                            Text("已加载")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.positiveBadgeText)
                        } else if check.evaluation.verdict == .incompatible {
                            Text("已拦截")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.dangerBadgeText)
                        } else {
                            Button(model.isLoadingCheckedBetaPackage ? L10n.text("加载中…") : L10n.text("确认加载为现有扩展")) {
                                model.startLoadCheckedBetaPackage {
                                    dismiss()
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(model.isLoadingCheckedBetaPackage)
                        }
                    }

                    ScrollView {
                        VStack(spacing: 6) {
                            ForEach(check.evaluation.layers) { step in
                                BetaLayerStepRow(step: step)
                            }
                        }
                    }
                    .frame(maxHeight: 260)
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10).fill(palette.cardSecondaryBackground))
            }
        }
        .padding(18)
        .frame(width: 560)
        .onDisappear {
            model.cancelBetaPackageCheck()
        }
    }

    private func submitImportInput() {
        let trimmed = linkInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isBusy else { return }
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~/") {
            let expanded = (trimmed as NSString).expandingTildeInPath
            if FileManager.default.fileExists(atPath: expanded) {
                let localURL = URL(fileURLWithPath: expanded)
                if BetaUserscriptURLResolver.isSupportedScriptFileExtension(localURL.lastPathComponent) {
                    model.startInstallBetaUserscript(fromLocalFile: localURL) {
                        dismiss()
                    }
                    return
                }
            }
        }
        if BetaUserscriptURLResolver.resolveScriptDownloadURL(trimmed) != nil {
            model.startInstallBetaUserscript(fromURLString: trimmed) {
                dismiss()
            }
        } else {
            model.runBetaPackageCheck(rawInput: trimmed)
        }
    }

    /// 非阻塞异步打开本地文件选择器，避免在已打开 Sheet 内执行同步 `runModal()` 阻塞主线程。
    private func presentUnifiedLocalFilePicker() {
        let panel = NSOpenPanel()
        panel.title = L10n.text("选择扩展包（.crx / .zip / .xpi / 目录）或脚本样式（.user.js / .user.css）")
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        var types: [UTType] = [.zip, .folder]
        if let crx = UTType(filenameExtension: "crx") { types.append(crx) }
        if let xpi = UTType(filenameExtension: "xpi") { types.append(xpi) }
        if let js = UTType(filenameExtension: "js") { types.append(js) }
        if let css = UTType(filenameExtension: "css") { types.append(css) }
        panel.allowedContentTypes = types

        let handleResponse: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                if BetaUserscriptURLResolver.isSupportedScriptFileExtension(url.lastPathComponent) {
                    model.startInstallBetaUserscript(fromLocalFile: url) {
                        dismiss()
                    }
                } else {
                    model.startBetaLocalPackageCheck(
                        sourceURL: url,
                        display: url.lastPathComponent,
                        origin: .openSource,
                        logicalID: nil,
                        cleanupDir: nil
                    )
                }
            }
        }
        panel.begin(completionHandler: handleResponse)
    }
}

private struct BetaLayerStepRow: View {
    let step: BetaCompatibilityLayerStep
    @Environment(\.managerAppearancePalette) private var palette

    private var iconName: String {
        switch step.status {
        case .passed: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .failed: return "xmark.octagon.fill"
        case .skipped: return "minus.circle"
        case .pending: return "clock"
        }
    }

    private var iconColor: Color {
        switch step.status {
        case .passed: return palette.positiveBadgeText
        case .warning: return palette.warningBadgeText
        case .failed: return palette.dangerBadgeText
        case .skipped: return palette.secondaryText
        case .pending: return palette.accentColor
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: iconName)
                .foregroundStyle(iconColor)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(step.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.primaryText)
                Text(step.detail)
                    .font(.caption)
                    .foregroundStyle(palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(palette.cardSecondaryBackground))
    }
}

private struct BetaCompatibilityReportSheet: View {
    let item: BetaMarketExtensionItem
    let installState: BetaMarketInstallState
    let isLoading: Bool
    let onOpenStorePage: () -> Void
    let onConfirmInstall: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managerAppearancePalette) private var palette

    private var isStorePageOnly: Bool {
        item.localPath == nil && item.downloadURL == nil && item.storePageURL != nil
    }

    private var canInstallDirectly: Bool {
        switch installState {
        case .notInstalled, .upgradeAvailable:
            return item.evaluation.verdict != .incompatible
        default:
            return false
        }
    }

    private var primaryActionTitle: String {
        if isLoading { return L10n.text("安装中…") }
        if isStorePageOnly { return L10n.text("前往商店页") }
        return item.evaluation.verdict == .partial
            ? L10n.text("知情并加载为现有扩展")
            : L10n.text("执行引擎预检并安装")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                BetaItemIconBadge(
                    symbol: item.iconSymbol,
                    tintHex: item.iconTintHex,
                    imageURLString: item.iconImageURL,
                    desaturated: item.evaluation.verdict == .incompatible
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name)
                        .font(.headline)
                        .foregroundStyle(palette.primaryText)
                    Text(verbatim: "\(item.sourceLabel) · v\(item.version)")
                        .font(.caption)
                        .foregroundStyle(palette.secondaryText)
                }
                Spacer()
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(item.descriptionText)
                        .font(.caption)
                        .foregroundStyle(palette.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)

                    VStack(spacing: 7) {
                        ForEach(item.evaluation.layers) { step in
                            BetaLayerStepRow(step: step)
                        }
                    }

                    if let hint = item.evaluation.alternativeHint {
                        Text(L10n.text("替代建议：%@", hint))
                            .font(.caption)
                            .foregroundStyle(palette.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .frame(maxHeight: 360)

            HStack {
                if item.storePageURL != nil {
                    Button("打开商店页", action: onOpenStorePage)
                        .buttonStyle(.bordered)
                }
                Spacer()
                Button("关闭") { dismiss() }
                    .buttonStyle(.bordered)
                if canInstallDirectly {
                    Button(primaryActionTitle, action: onConfirmInstall)
                        .buttonStyle(.borderedProminent)
                        .disabled(isLoading)
                }
            }
        }
        .padding(18)
        .frame(width: 520)
    }
}

private struct BetaUserscriptDetailSheet: View {
    let script: BetaUserscriptMarketItem
    let isInstalled: Bool
    let isInstalling: Bool
    let onOpenDetailPage: () -> Void
    let onInstall: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managerAppearancePalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                BetaItemIconBadge(
                    symbol: script.iconSymbol,
                    tintHex: script.iconTintHex,
                    imageURLString: script.iconImageURL,
                    desaturated: false
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(script.name)
                        .font(.headline)
                        .foregroundStyle(palette.primaryText)
                    Text(L10n.text("%@ · 作者 %@ · v%@", script.sourceLabel, script.author, script.version))
                        .font(.caption)
                        .foregroundStyle(palette.secondaryText)
                }
                Spacer()
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(script.descriptionText)
                        .font(.caption)
                        .foregroundStyle(palette.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)

                    if !script.matches.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("生效站点范围（@match）")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.primaryText)
                            Text(verbatim: script.matches.joined(separator: "\n"))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(palette.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 8).fill(palette.cardSecondaryBackground))
                    }

                    if !script.grants.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("声明接口权限（@grant）")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.primaryText)
                            Text(verbatim: script.grants.joined(separator: "  ·  "))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(palette.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 8).fill(palette.cardSecondaryBackground))
                    }
                }
            }
            .frame(maxHeight: 340)

            HStack {
                if script.detailPageURL != nil {
                    Button("打开脚本主页", action: onOpenDetailPage)
                        .buttonStyle(.bordered)
                }
                Spacer()
                Button("关闭") { dismiss() }
                    .buttonStyle(.bordered)
                if !isInstalled {
                    Button(isInstalling ? L10n.text("安装中…") : L10n.text("下载并写入 Userscripts 脚本库"), action: onInstall)
                        .buttonStyle(.borderedProminent)
                        .disabled(isInstalling)
                }
            }
        }
        .padding(18)
        .frame(width: 500)
    }
}

private struct BetaUserscriptInstallConfirmSheet: View {
    let pending: PendingBetaUserscriptConfirmation
    let onConfirm: () -> Void
    let onCancel: () -> Void

    @Environment(\.managerAppearancePalette) private var palette

    var body: some View {
        let preview = pending.preview
        let isUserStyle = preview.scriptType == "css"
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: preview.isDowngrade || !preview.highRiskGrants.isEmpty ? "exclamationmark.shield.fill" : "exclamationmark.triangle.fill")
                    .font(.title2)
                    .foregroundStyle(palette.warningBadgeText)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text(
                            isUserStyle
                                ? L10n.text("确认安装用户样式「%@」", preview.name)
                                : L10n.text("确认安装油猴脚本「%@」", preview.name)
                        )
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(palette.primaryText)
                        if isUserStyle {
                            Text("用户样式 (.user.css)")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.accentColor)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(palette.accentSoftBackground))
                                .fixedSize()
                        }
                    }
                    Text(
                        isUserStyle
                            ? L10n.text("用户样式（.user.css）· 版本 v%@ · 请在写入脚本库前核对生效站点与覆盖信息。", preview.version.isEmpty ? "1.0" : preview.version)
                            : L10n.text("版本 v%@ · 请在写入脚本库前核对以下真实解析出的权限、兼容提示与生效范围。", preview.version.isEmpty ? "1.0" : preview.version)
                    )
                    .font(.callout)
                    .lineSpacing(2)
                    .foregroundStyle(palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if preview.willOverwriteExisting {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: preview.isDowngrade ? "arrow.down.circle.fill" : "arrow.triangle.2.circlepath")
                                .foregroundStyle(preview.isDowngrade ? palette.dangerBadgeText : palette.warningBadgeText)
                            Text(
                                preview.isDowngrade
                                    ? L10n.text("版本降级提醒：将用 v%@ 覆盖当前已安装的更高版本 v%@。", preview.version, preview.existingVersion ?? "—")
                                    : L10n.text("覆盖提醒：将按同身份覆盖当前已安装脚本（%@，v%@）。", preview.existingFilename ?? preview.name, preview.existingVersion ?? "—")
                            )
                            .font(.callout)
                            .lineSpacing(2)
                            .foregroundStyle(preview.isDowngrade ? palette.dangerBadgeText : palette.warningBadgeText)
                            .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 10).fill(preview.isDowngrade ? palette.dangerBadgeFill : palette.warningBadgeBackground))
                    }

                    if !preview.unsupportedSafariGrants.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 6) {
                                Image(systemName: "info.circle.fill")
                                    .foregroundStyle(palette.accentColor)
                                Text("Safari Userscripts 兼容提醒")
                                    .font(.callout.weight(.semibold))
                                    .foregroundStyle(palette.primaryText)
                            }
                            Text(L10n.text("该脚本声明了以下 Tampermonkey 专属接口，在 Safari Userscripts 宿主中可能暂不受支持或部分受限：%@", preview.unsupportedSafariGrants.joined(separator: ", ")))
                                .font(.callout)
                                .lineSpacing(2)
                                .foregroundStyle(palette.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 10).fill(palette.accentSoftBackground))
                    }

                    if !preview.highRiskGrants.isEmpty || pending.hasAllSitesMatch {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("高危权限与大范围作用提示")
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(palette.warningBadgeText)
                            if pending.hasAllSitesMatch {
                                Text("• 该脚本声明在全部网站（全站通配）运行，可读取或修改访问过的任意网页内容。")
                                    .font(.callout)
                                    .lineSpacing(2)
                                    .foregroundStyle(palette.warningBadgeText)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if !preview.highRiskGrants.isEmpty {
                                Text(L10n.text("• 申请敏感能力：%@", preview.highRiskGrants.joined(separator: ", ")))
                                    .font(.callout)
                                    .lineSpacing(2)
                                    .foregroundStyle(palette.warningBadgeText)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 10).fill(palette.warningBadgeBackground))
                    }

                    if !preview.matches.isEmpty || !preview.includes.isEmpty {
                        metadataBlock(
                            title: L10n.text("生效站点（@match / @include）"),
                            lines: preview.matches + preview.includes
                        )
                    }
                    if !preview.grants.isEmpty {
                        metadataBlock(
                            title: L10n.text("接口权限（@grant）"),
                            lines: [preview.grants.joined(separator: "  ·  ")]
                        )
                    }
                    if !preview.connects.isEmpty {
                        metadataBlock(
                            title: L10n.text("允许跨域连接（@connect）"),
                            lines: preview.connects
                        )
                    }
                    if !preview.requires.isEmpty {
                        metadataBlock(
                            title: L10n.text("外部依赖脚本（@require）"),
                            lines: preview.requires
                        )
                    }
                }
            }
            .frame(maxHeight: 360)

            HStack {
                Spacer()
                Button("取消", action: onCancel)
                    .buttonStyle(.bordered)
                Button(
                    preview.willOverwriteExisting
                        ? L10n.text("确认覆盖并安装")
                        : (isUserStyle ? L10n.text("知情并安装样式") : L10n.text("知情并安装脚本")),
                    action: onConfirm
                )
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 560)
    }

    private func metadataBlock(title: String, lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.callout.weight(.semibold))
                .foregroundStyle(palette.primaryText)
            Text(verbatim: lines.joined(separator: "\n"))
                .font(.system(size: 12, design: .monospaced))
                .lineSpacing(2)
                .foregroundStyle(palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(palette.cardSecondaryBackground))
    }
}

private struct BetaPartialConfirmationSheet: View {
    let item: BetaMarketExtensionItem
    let onConfirm: () -> Void
    let onCancel: () -> Void

    @Environment(\.managerAppearancePalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title2)
                    .foregroundStyle(palette.warningBadgeText)
                VStack(alignment: .leading, spacing: 5) {
                    Text(L10n.text("确认加载「%@」（部分辅助功能受限）", item.name))
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(palette.primaryText)
                    Text("核心功能满足 Safari 使用要求，加载后将以现有扩展方式运行；以下未支持的辅助权限会自动静默降级。")
                        .font(.callout)
                        .lineSpacing(2)
                        .foregroundStyle(palette.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            ScrollView {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("可正常使用的核心能力")
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(palette.positiveBadgeText)
                        ForEach(item.evaluation.coreCapabilities, id: \.self) { cap in
                            Text(verbatim: "• \(cap)")
                                .font(.callout)
                                .lineSpacing(2)
                                .foregroundStyle(palette.positiveBadgeText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10).fill(palette.positiveBadgeBackground))

                    VStack(alignment: .leading, spacing: 8) {
                        Text("将自动降级的辅助能力")
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(palette.warningBadgeText)
                        ForEach(item.evaluation.degradedCapabilities, id: \.self) { warn in
                            Text(verbatim: "• \(warn)")
                                .font(.callout)
                                .lineSpacing(2)
                                .foregroundStyle(palette.warningBadgeText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10).fill(palette.warningBadgeBackground))
                }
            }
            .frame(maxHeight: 340)

            HStack {
                Spacer()
                Button("取消", action: onCancel)
                    .buttonStyle(.bordered)
                Button("知情并加载为现有扩展", action: onConfirm)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 560)
    }
}

struct BetaMarketplaceOptInSheet: View {
    @ObservedObject var model: ManagerModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managerAppearancePalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "flask.fill")
                    .font(.title2)
                    .foregroundStyle(palette.warningBadgeText)
                Text("启用「外接扩展市场」测试版")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(palette.primaryText)
            }

            Text("该能力仅包含在测试版构建包（Safarier Beta）中，不进入正式版默认体验。开启前请知悉：")
                .font(.body)
                .lineSpacing(2)
                .foregroundStyle(palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 10) {
                Text("• Chrome / Edge 与开源扩展的 Safari 兼容规则持续迭代，个别扩展可能存在运行差异。")
                    .fixedSize(horizontal: false, vertical: true)
                Text("• 不满足 Safari 要求的扩展会自动置灰拦截并说明原因，绝不静默写入扩展库。")
                    .fixedSize(horizontal: false, vertical: true)
                Text("• 测试版与正式版共享当前工作区数据目录（切入测试版前会自动备份配置文件），可随时停用此模块并保留已加载扩展。")
                    .fixedSize(horizontal: false, vertical: true)
                Text("• 外接市场在线检索与扩展包下载走系统网络，不经过单个浏览器环境的代理配置。")
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.body)
            .lineSpacing(3)
            .foregroundStyle(palette.primaryText)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(palette.cardSecondaryBackground))

            HStack {
                Spacer()
                Button("暂不开启") { dismiss() }
                    .buttonStyle(.bordered)
                Button("已知悉，启用测试版") {
                    model.confirmEnableBetaMarketplaceFromNotice()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(22)
        .frame(width: 540)
    }
}

struct BetaMarketplaceModuleSheet: View {
    @ObservedObject var model: ManagerModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managerAppearancePalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("测试版外接扩展市场管理")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(palette.primaryText)
                Spacer()
                Text("Beta")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(palette.warningBadgeText)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(Capsule().fill(palette.warningBadgeBackground))
            }

            Toggle(
                "启用跨浏览器外接扩展市场（测试版）",
                isOn: Binding(
                    get: { model.betaMarketplaceSettings.isEnabled },
                    set: { model.setBetaMarketplaceEnabled($0) }
                )
            )
            .font(.body)

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("兼容判定规则基线")
                        .foregroundStyle(palette.secondaryText)
                    Spacer()
                    Text(verbatim: model.betaMarketplaceSettings.ruleBaselineVersion)
                        .monospaced()
                        .foregroundStyle(palette.primaryText)
                }
                HStack {
                    Text("数据目录")
                        .foregroundStyle(palette.secondaryText)
                    Spacer()
                    Text(verbatim: model.workspace.root.lastPathComponent)
                        .monospaced()
                        .foregroundStyle(palette.primaryText)
                }
                HStack {
                    Text("停用模块保留策略")
                        .foregroundStyle(palette.secondaryText)
                    Spacer()
                    Text("保留已加载扩展继续运行")
                        .foregroundStyle(palette.primaryText)
                }
                HStack {
                    Text("网络通道说明")
                        .foregroundStyle(palette.secondaryText)
                    Spacer()
                    Text("走系统网络（不经单环境代理）")
                        .foregroundStyle(palette.primaryText)
                }
            }
            .font(.callout)
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 10).fill(palette.cardSecondaryBackground))

            if model.isBetaMarketplaceSettingsCorrupted {
                HStack(spacing: 8) {
                    Text("当前磁盘配置文件已损坏且受保护未覆写。")
                        .font(.callout)
                        .lineSpacing(2)
                        .foregroundStyle(palette.dangerBadgeText)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("备份并重置配置") {
                        model.resetCorruptedBetaMarketplaceSettings()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10).fill(palette.dangerBadgeFill))
            }

            HStack(spacing: 8) {
                Button("复制脱敏诊断摘要") {
                    model.copyBetaDiagnosticsToPasteboard()
                }
                .buttonStyle(.bordered)

                Spacer()

                Button("完成") { dismiss() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}

private extension Color {
    init(betaHex hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var value: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&value)
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b)
    }
}
