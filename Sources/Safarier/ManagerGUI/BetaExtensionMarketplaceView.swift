import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SafarierCore

/// 测试版外接扩展市场与油猴脚本平台工作台（V2 精修版）：
/// - 两层极简顶部控制区（浏览器扩展 / 油猴脚本 / 本机发现 + 统一在线搜与链接体检）
/// - 接入开放扩展库（AMO v5，12.7 万+）实时在线检索与静态 Safari 权限预检
/// - 新增「油猴脚本」平台分页，直连 ScriptCat 热门与搜索并原子写入现有 Userscripts 引擎
/// - 高质感方卡：微渐变/真实图标、极简状态微点、左竖线 1 行降级说明、悬停完整描述与胶囊主按钮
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

    @ObservedObject var model: ManagerModel
    @Environment(\.managerAppearancePalette) private var palette

    @State private var activeChannel: Channel = .extensions
    @State private var compatibilityFilter: CompatibilityFilter = .compatibleOnly
    @State private var selectedOrigin: BetaMarketOrigin?
    @State private var selectedCategory: BetaMarketCategory?
    @State private var extensionSearchQuery = ""
    @State private var userscriptSearchQuery = ""
    @State private var localDiscoverySearchQuery = ""
    @State private var selectedUserscriptScene: BetaUserscriptScene?
    @State private var selectedUserscriptSort: BetaUserscriptSort = .todayDownload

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
            return L10n.text("搜全网扩展（如 dark、cookie、translate），或粘贴商店链接回车体检…")
        case .userscripts:
            return L10n.text("搜油猴脚本（如 B站、知乎、翻译），或粘贴 .user.js 链接回车安装…")
        case .localDiscovery:
            return L10n.text("筛选已发现的本机扩展，或粘贴本地扩展包路径回车体检…")
        }
    }

    @State private var inspectedItem: BetaMarketExtensionItem?
    @State private var inspectedUserscript: BetaUserscriptMarketItem?
    @State private var showingImportSheet = false
    @State private var importLinkInput = ""

    private var gridColumns: [GridItem] {
        [GridItem(.adaptive(minimum: 224, maximum: 280), spacing: 14, alignment: .top)]
    }

    private var combinedExtensionItems: [BetaMarketExtensionItem] {
        guard !model.betaOnlineExtensionItems.isEmpty else {
            return model.betaMarketplaceItems
        }
        var seenIDs = Set<String>()
        var merged: [BetaMarketExtensionItem] = []
        for item in model.betaOnlineExtensionItems where seenIDs.insert(item.id).inserted {
            merged.append(item)
        }
        for item in model.betaMarketplaceItems where seenIDs.insert(item.id).inserted {
            merged.append(item)
        }
        return merged
    }

    private var baseFilteredExtensions: [BetaMarketExtensionItem] {
        let query = extensionSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasMatchingLiveQuery = !model.betaOnlineExtensionItems.isEmpty
            && query.caseInsensitiveCompare(model.betaOnlineSearchQuery) == .orderedSame
        let onlineIDs = Set(model.betaOnlineExtensionItems.map(\.id))

        return combinedExtensionItems.filter { item in
            if let origin = selectedOrigin, item.origin != origin {
                return false
            }
            if let category = selectedCategory, item.category != category {
                return false
            }
            if !query.isEmpty {
                // 在线检索命中的当前查询结果直接展示；其余本地精选条目严格按关键词过滤，不把无关精选混进搜索结果。
                if hasMatchingLiveQuery && onlineIDs.contains(item.id) {
                    return true
                }
                let matched = item.name.localizedCaseInsensitiveContains(query)
                    || item.descriptionText.localizedCaseInsensitiveContains(query)
                    || item.sourceLabel.localizedCaseInsensitiveContains(query)
                    || item.category.title.localizedCaseInsensitiveContains(query)
                if !matched { return false }
            }
            return true
        }
    }

    private var visibleExtensions: [BetaMarketExtensionItem] {
        switch compatibilityFilter {
        case .compatibleOnly:
            return baseFilteredExtensions.filter { $0.evaluation.verdict == .compatible }
        case .partial:
            return baseFilteredExtensions.filter { $0.evaluation.verdict == .partial }
        case .incompatible:
            return baseFilteredExtensions.filter { $0.evaluation.verdict == .incompatible }
        case .all:
            return baseFilteredExtensions
        }
    }

    private var hiddenSearchHitCount: Int {
        let query = extensionSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard compatibilityFilter == .compatibleOnly, !query.isEmpty else { return 0 }
        return baseFilteredExtensions.filter { $0.evaluation.verdict != .compatible }.count
    }

    private var visibleUserscripts: [BetaUserscriptMarketItem] {
        let query = userscriptSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let matchesServerQuery = model.hasLoadedLiveBetaUserscripts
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

    private var visibleLocalDiscoveredItems: [BetaMarketExtensionItem] {
        let query = localDiscoverySearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return model.betaLocalDiscoveredItems }
        return model.betaLocalDiscoveredItems.filter { item in
            item.name.localizedCaseInsensitiveContains(query)
                || item.descriptionText.localizedCaseInsensitiveContains(query)
                || item.sourceLabel.localizedCaseInsensitiveContains(query)
                || item.category.title.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            slimTwoRowHeader
            Rectangle()
                .fill(palette.borderColor)
                .frame(height: 0.5)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch activeChannel {
                    case .extensions:
                        extensionsContent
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
        .onAppear {
            model.refreshUserscriptsDirectoryStatus()
            model.refreshUserscriptsState()
            if extensionSearchQuery.isEmpty && !model.betaOnlineSearchQuery.isEmpty {
                extensionSearchQuery = model.betaOnlineSearchQuery
            }
            if userscriptSearchQuery.isEmpty && !model.betaUserscriptLoadedQuery.isEmpty {
                userscriptSearchQuery = model.betaUserscriptLoadedQuery
            }
        }
        .onChange(of: activeChannel) { _, newChannel in
            if newChannel == .userscripts && !model.hasLoadedLiveBetaUserscripts && !model.isLoadingBetaUserscripts {
                model.loadBetaUserscripts(query: "", sort: selectedUserscriptSort)
            }
        }
        .sheet(item: $inspectedItem) { item in
            BetaCompatibilityReportSheet(
                item: item,
                installState: model.betaMarketInstallState(for: item),
                onConfirmInstall: {
                    inspectedItem = nil
                    model.startLoadBetaMarketItem(item, allowPartialConfirmed: item.evaluation.verdict == .partial)
                }
            )
        }
        .sheet(item: $inspectedUserscript) { script in
            BetaUserscriptDetailSheet(
                script: script,
                isInstalled: model.isBetaUserscriptInstalled(script),
                onInstall: {
                    inspectedUserscript = nil
                    model.startInstallBetaUserscript(script)
                }
            )
        }
        .sheet(item: $model.pendingBetaPartialConfirmationItem) { item in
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
        .sheet(isPresented: $showingImportSheet) {
            BetaImportAndCheckSheet(
                model: model,
                linkInput: $importLinkInput
            )
        }
    }

    // MARK: - 两层极简顶部控制区

    private var slimTwoRowHeader: some View {
        VStack(spacing: 10) {
            // 第 1 行：主频道切换 + 统一智能搜索（搜全网/粘链接回车直检）+ 本地包/链接 + 设置
            HStack(spacing: 10) {
                HStack(spacing: 3) {
                    channelSegmentButton(.extensions, title: L10n.text("浏览器扩展"), badge: nil)
                    channelSegmentButton(.userscripts, title: L10n.text("油猴脚本"), badge: L10n.text("平台"))
                    channelSegmentButton(.localDiscovery, title: L10n.text("本机发现"), badge: nil)
                }
                .padding(3)
                .background(RoundedRectangle(cornerRadius: 10).fill(palette.cardSecondaryBackground))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(palette.borderColor, lineWidth: 0.5))

                // 统一智能搜索框
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.tertiaryText)
                    TextField(currentSearchPlaceholder, text: currentSearchQueryBinding)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .onSubmit {
                        handleOmniSearchSubmit()
                    }
                    if !currentSearchQuery.isEmpty {
                        Button {
                            currentSearchQueryBinding.wrappedValue = ""
                            if activeChannel == .extensions {
                                model.clearBetaOnlineSearch()
                            } else if activeChannel == .userscripts {
                                model.loadBetaUserscripts(query: "", sort: selectedUserscriptSort)
                            }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(palette.tertiaryText)
                        }
                        .buttonStyle(.plain)
                    }
                    if activeChannel != .localDiscovery {
                        Button {
                            handleOmniSearchSubmit()
                        } label: {
                            HStack(spacing: 4) {
                                if (activeChannel == .extensions && model.isSearchingBetaOnlineExtensions)
                                    || (activeChannel == .userscripts && model.isLoadingBetaUserscripts) {
                                    ProgressView()
                                        .controlSize(.mini)
                                        .scaleEffect(0.75)
                                }
                                Text("在线搜")
                                    .font(.system(size: 11, weight: .semibold))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(RoundedRectangle(cornerRadius: 7).fill(palette.accentColor))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.leading, 10)
                .padding(.trailing, 5)
                .frame(height: 32)
                .background(RoundedRectangle(cornerRadius: 10).fill(palette.cardSecondaryBackground))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(palette.borderColor, lineWidth: 0.5))

                // 统一本地包 / 链接入口按钮
                Button {
                    showingImportSheet = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .semibold))
                        Text("本地包 / 链接")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(palette.primaryText)
                    .padding(.horizontal, 10)
                    .frame(height: 32)
                    .background(RoundedRectangle(cornerRadius: 10).fill(palette.cardBackground))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(palette.borderColor, lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .help("导入本地扩展包（.crx / .zip / .xpi / 目录）、.user.js 脚本或粘贴链接体检")

                // 测试版设置按钮
                Button {
                    model.showingBetaModuleSheet = true
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 12.5))
                        .foregroundStyle(palette.secondaryText)
                        .frame(width: 32, height: 32)
                        .background(RoundedRectangle(cornerRadius: 10).fill(palette.cardBackground))
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(palette.borderColor, lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .help("测试版外接市场设置、规则基线与模块开关")
            }

            // 第 2 行：按频道切换的轻量化单行过滤轨
            if activeChannel == .extensions {
                extensionsFilterRow
            } else if activeChannel == .userscripts {
                userscriptsFilterRow
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(palette.cardBackground)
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
                if let badge {
                    Text(badge)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.positiveBadgeText)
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
        }
        .buttonStyle(.plain)
    }

    private var extensionsFilterRow: some View {
        let compatibleCount = baseFilteredExtensions.filter { $0.evaluation.verdict == .compatible }.count
        let partialCount = baseFilteredExtensions.filter { $0.evaluation.verdict == .partial }.count
        let blockedCount = baseFilteredExtensions.filter { $0.evaluation.verdict == .incompatible }.count
        let totalCount = baseFilteredExtensions.count

        return HStack(spacing: 8) {
            HStack(spacing: 4) {
                compatFilterButton(.compatibleOnly, title: L10n.text("仅看可用 (%lld)", compatibleCount))
                compatFilterButton(.partial, title: L10n.text("部分受限 (%lld)", partialCount))
                compatFilterButton(.incompatible, title: L10n.text("已置灰 (%lld)", blockedCount))
                compatFilterButton(.all, title: L10n.text("全部 (%lld)", totalCount))
            }

            Spacer(minLength: 8)

            // 干净的原生 Menu 下拉选择器（零滚动条、零双排胶囊拥挤）
            Menu {
                Button(L10n.text("全部分类")) { selectedCategory = nil }
                Divider()
                ForEach(BetaMarketCategory.allCases, id: \.self) { cat in
                    Button(cat.title) { selectedCategory = cat }
                }
            } label: {
                filterDropdownLabel(
                    title: selectedCategory.map { L10n.text("分类：%@", $0.title) } ?? L10n.text("分类：全部分类")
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
                    title: selectedOrigin.map { L10n.text("来源：%@", $0.title) } ?? L10n.text("来源：全部生态")
                )
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }

    private func compatFilterButton(_ filter: CompatibilityFilter, title: String) -> some View {
        let isActive = compatibilityFilter == filter
        return Button {
            compatibilityFilter = filter
        } label: {
            Text(title)
                .font(.system(size: 11.5, weight: isActive ? .semibold : .medium))
                .monospacedDigit()
                .foregroundStyle(isActive ? palette.accentColor : palette.secondaryText)
                .padding(.horizontal, 9)
                .padding(.vertical, 4.5)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill(isActive ? palette.accentSoftBackground : .clear)
                )
        }
        .buttonStyle(.plain)
    }

    private var userscriptsFilterRow: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                sceneFilterButton(nil, title: L10n.text("全部脚本"))
                ForEach(BetaUserscriptScene.allCases, id: \.self) { scene in
                    sceneFilterButton(scene, title: scene.title)
                }
            }

            Spacer(minLength: 8)

            Menu {
                ForEach(BetaUserscriptSort.allCases, id: \.self) { sort in
                    Button(sort.title) {
                        selectedUserscriptSort = sort
                        model.loadBetaUserscripts(query: userscriptSearchQuery, sort: sort)
                    }
                }
            } label: {
                filterDropdownLabel(title: L10n.text("排序：%@", selectedUserscriptSort.title))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            Button {
                model.loadBetaUserscripts(query: userscriptSearchQuery, sort: selectedUserscriptSort)
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.secondaryText)
                    .frame(width: 26, height: 26)
                    .background(RoundedRectangle(cornerRadius: 7).fill(palette.cardSecondaryBackground))
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(palette.borderColor, lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .disabled(model.isLoadingBetaUserscripts)
            .help("刷新 ScriptCat 实时脚本列表")
        }
    }

    private func sceneFilterButton(_ scene: BetaUserscriptScene?, title: String) -> some View {
        let isActive = selectedUserscriptScene == scene
        return Button {
            selectedUserscriptScene = scene
        } label: {
            Text(title)
                .font(.system(size: 11.5, weight: isActive ? .semibold : .medium))
                .foregroundStyle(isActive ? palette.accentColor : palette.secondaryText)
                .padding(.horizontal, 9)
                .padding(.vertical, 4.5)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill(isActive ? palette.accentSoftBackground : .clear)
                )
        }
        .buttonStyle(.plain)
    }

    private func filterDropdownLabel(title: String) -> some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(palette.primaryText)
            Image(systemName: "chevron.down")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(palette.tertiaryText)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4.5)
        .background(RoundedRectangle(cornerRadius: 7).fill(palette.cardSecondaryBackground))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(palette.borderColor, lineWidth: 0.5))
    }

    // MARK: - 浏览器扩展视图

    @ViewBuilder
    private var extensionsContent: some View {
        // 在线联网检索结果提示条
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
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 10).fill(palette.warningBadgeBackground))
        }

        // 默认「仅看可用」时搜索命中受限/置灰项的智能跳转提示
        if hiddenSearchHitCount > 0 {
            HStack(spacing: 10) {
                Image(systemName: "sparkles")
                    .foregroundStyle(palette.warningBadgeText)
                Text(L10n.text("「仅看可用」下隐藏了 %lld 款匹配「%@」的部分受限或已置灰扩展。", hiddenSearchHitCount, extensionSearchQuery))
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
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 10).fill(palette.warningBadgeBackground))
        }

        if visibleExtensions.isEmpty {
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
                        Text("立即在线搜索全网扩展")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(palette.accentColor))
                    }
                    .buttonStyle(.plain)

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
            LazyVGrid(columns: gridColumns, spacing: 14) {
                ForEach(visibleExtensions) { item in
                    BetaMarketSquareCard(
                        item: item,
                        installState: model.betaMarketInstallState(for: item),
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
        // 顶部自感知 Userscripts 宿主状态条
        HStack(spacing: 10) {
            Circle()
                .fill(model.isBetaUserscriptsHostInstalled ? palette.runningDotColor : palette.startingDotColor)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(
                    model.isBetaUserscriptsHostInstalled
                        ? L10n.text("Userscripts 原生宿主已就绪 · 已管理 %lld 个脚本", model.userscriptsList.count)
                        : L10n.text("尚未启用 Userscripts 原生运行宿主")
                )
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(palette.primaryText)
                Text(
                    model.isBetaUserscriptsHostInstalled
                        ? L10n.text("安装后的 .user.js 自动落盘至 Safarier 脚本库，并在各浏览器环境独立开关生效（零 Chrome API 限制）。")
                        : L10n.text("现在仍可先下载收藏脚本；前往「发现本机 Safari 扩展」启用免费开源 Userscripts 后即刻在网页生效。")
                )
                .font(.system(size: 11))
                .foregroundStyle(palette.secondaryText)
            }
            Spacer(minLength: 8)
            if !model.isBetaUserscriptsHostInstalled {
                Button {
                    model.extensionsWorkspaceTab = .discover
                } label: {
                    Text("去发现宿主")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(palette.warningBadgeText)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(palette.warningBadgeBackground))
                }
                .buttonStyle(.plain)
            }
            Button {
                model.extensionsWorkspaceTab = .installed
            } label: {
                Text(L10n.text("管理脚本 (%lld)", model.userscriptsList.count))
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(palette.accentColor)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(palette.accentSoftBackground))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12).fill(palette.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(palette.borderColor, lineWidth: 0.5))

        if let usError = model.betaUserscriptError {
            HStack(spacing: 8) {
                Image(systemName: "wifi.exclamationmark")
                    .foregroundStyle(palette.warningBadgeText)
                Text(L10n.text("ScriptCat 实时拉取失败（%@），当前展示内置精选脚本。", usError))
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.warningBadgeText)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 10).fill(palette.warningBadgeBackground))
        }

        if visibleUserscripts.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "scroll")
                    .font(.system(size: 28))
                    .foregroundStyle(palette.tertiaryText)
                Text("未找到匹配的油猴脚本")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(palette.primaryText)
                Text("试试搜索「B站」「知乎」「GitHub」「翻译」，或直接在顶部搜索栏粘贴 ScriptCat / Greasy Fork .user.js 链接回车安装。")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.secondaryText)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 44)
            .background(
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(palette.borderColor, style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
            )
        } else {
            LazyVGrid(columns: gridColumns, spacing: 14) {
                ForEach(visibleUserscripts) { script in
                    BetaUserscriptSquareCard(
                        script: script,
                        isInstalled: model.isBetaUserscriptInstalled(script),
                        isInstalling: model.installingBetaUserscriptIDs.contains(script.id),
                        onInstall: { model.startInstallBetaUserscript(script) },
                        onInspect: { inspectedUserscript = script }
                    )
                }
            }
        }
    }

    // MARK: - 本机 Chrome / Edge 发现视图

    @ViewBuilder
    private var localDiscoveryContent: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("本机 Chrome / Edge 扩展按需只读发现")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.primaryText)
                Text("绝不静默扫描；仅在你显式授权目录后读取清单、自动版本去重并执行四层 Safari 兼容性体检。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.secondaryText)
            }
            Spacer()
            Button {
                presentLocalBrowserDirectoryPicker()
            } label: {
                Text(model.betaMarketplaceSettings.authorizedLocalDirectories.isEmpty ? L10n.text("授权选择目录…") : L10n.text("添加目录…"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6.5)
                    .background(Capsule().fill(palette.accentColor))
            }
            .buttonStyle(.plain)

            if !model.betaMarketplaceSettings.authorizedLocalDirectories.isEmpty {
                Button {
                    model.scanAuthorizedLocalChromiumDirectories()
                } label: {
                    Text(model.isScanningBetaLocalExtensions ? L10n.text("扫描中…") : L10n.text("重新扫描"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.primaryText)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6.5)
                        .background(Capsule().fill(palette.cardSecondaryBackground))
                }
                .buttonStyle(.plain)
                .disabled(model.isScanningBetaLocalExtensions)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14).fill(palette.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(palette.borderColor, lineWidth: 0.5))

        if !model.betaLocalInaccessibleDirectories.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: "lock.shield")
                    .foregroundStyle(palette.warningBadgeText)
                Text(L10n.text("有 %lld 个已登记目录暂时无法读取，可重新选择目录授权。", model.betaLocalInaccessibleDirectories.count))
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.warningBadgeText)
                Spacer()
                Button("重新授权目录…") {
                    presentLocalBrowserDirectoryPicker()
                }
                .font(.system(size: 11.5, weight: .semibold))
                .buttonStyle(.plain)
                .foregroundStyle(palette.warningBadgeText)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 10).fill(palette.warningBadgeBackground))
        }

        if visibleLocalDiscoveredItems.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "folder.badge.questionmark")
                    .font(.system(size: 26))
                    .foregroundStyle(palette.tertiaryText)
                Text(
                    model.betaMarketplaceSettings.authorizedLocalDirectories.isEmpty
                        ? L10n.text("尚未授权本机 Chrome 或 Edge 扩展目录")
                        : (model.betaLocalDiscoveredItems.isEmpty
                           ? L10n.text("在已授权目录中未发现可解析的 Web 扩展")
                           : L10n.text("未找到匹配的本机扩展"))
                )
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(palette.secondaryText)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 44)
        } else {
            LazyVGrid(columns: gridColumns, spacing: 14) {
                ForEach(visibleLocalDiscoveredItems) { item in
                    BetaMarketSquareCard(
                        item: item,
                        installState: model.betaMarketInstallState(for: item),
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

    // MARK: - 统一智能搜索与链接路由

    private func handleOmniSearchSubmit() {
        let trimmed = currentSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("https://") || trimmed.lowercased().hasPrefix("http://") {
            if BetaUserscriptURLResolver.resolveScriptDownloadURL(trimmed) != nil {
                model.startInstallBetaUserscript(fromURLString: trimmed)
            } else {
                importLinkInput = trimmed
                showingImportSheet = true
                model.runBetaPackageCheck(rawInput: trimmed)
            }
            return
        }

        // 支持直接粘贴本地文件路径（含 ~/ 展开）回车安装油猴脚本或启动四层扩展体检
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~/") {
            let expanded = (trimmed as NSString).expandingTildeInPath
            if FileManager.default.fileExists(atPath: expanded) {
                let localURL = URL(fileURLWithPath: expanded)
                if localURL.lastPathComponent.lowercased().hasSuffix(".user.js") {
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
            model.loadBetaUserscripts(query: trimmed, sort: selectedUserscriptSort)
        case .localDiscovery:
            break
        }
    }

    private func presentLocalBrowserDirectoryPicker() {
        let panel = NSOpenPanel()
        panel.title = L10n.text("选择本机 Chrome / Edge 扩展目录（仅只读发现）")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        let chromeDefault = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Google/Chrome/Default/Extensions", isDirectory: true)
        if FileManager.default.fileExists(atPath: chromeDefault.path) {
            panel.directoryURL = chromeDefault
        }
        if panel.runModal() == .OK, let url = panel.url {
            model.authorizeAndScanLocalChromiumDirectory(url)
        }
    }
}

// MARK: - V2 精修扩展方卡（柔光渐变/真实图标 + 极简状态微点 + 左竖线 1 行降级 + 胶囊按钮）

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
            // 顶部：精致图标 + 极简状态微点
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

            // 标题与元数据行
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
            .foregroundStyle(palette.tertiaryText)
            .lineLimit(1)
            .padding(.top, 2)

            // 2 行截断描述
            Text(item.descriptionText)
                .font(.system(size: 12))
                .foregroundStyle(palette.secondaryText)
                .lineLimit(2)
                .lineSpacing(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 7)

            // 左侧 2px 语义竖线单行精炼说明（取代突兀大橙盒）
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

            // 底部操作栏：低噪详情按钮 + 胶囊主按钮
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
        .opacity(isBlocked ? (isHovering ? 0.88 : 0.72) : 1.0)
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
                microDot(color: palette.tertiaryText, text: L10n.text("不支持"), textColor: palette.tertiaryText)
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
                return (palette.tertiaryText, palette.tertiaryText, reason)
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
                    .foregroundStyle(palette.tertiaryText)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 4.5)
                    .background(Capsule().fill(palette.cardSecondaryBackground))
            }
            .buttonStyle(.plain)
        case .upgradeAvailable:
            Button(action: onLoad) {
                Text(isLoading ? L10n.text("升级中…") : L10n.text("升级"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white)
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
                        .foregroundStyle(palette.tertiaryText)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 4.5)
                        .background(Capsule().fill(palette.cardSecondaryBackground))
                }
                .buttonStyle(.plain)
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
                        .foregroundStyle(.white)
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
            .foregroundStyle(palette.tertiaryText)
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
                            .foregroundStyle(.white)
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

// MARK: - 图标组件（优先真实高清图标，无图柔光渐变回退）

private struct BetaItemIconBadge: View {
    let symbol: String
    let tintHex: String
    let imageURLString: String?
    let desaturated: Bool

    private var baseColor: Color {
        Color(betaHex: tintHex)
    }

    var body: some View {
        Group {
            if let imageURLString, let url = URL(string: imageURLString) {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .scaledToFit()
                            .padding(4)
                            .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.04)))
                    default:
                        fallbackBadge
                    }
                }
            } else {
                fallbackBadge
            }
        }
        .frame(width: 40, height: 40)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .saturation(desaturated ? 0.15 : 1.0)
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
            Text(symbol)
                .font(.system(size: 13.5, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
        }
    }
}

// MARK: - 弹窗：统一导入与链接体检 / 四层体检 / 油猴详情 / 部分受限确认 / 首次告知 / 模块管理

private struct BetaImportAndCheckSheet: View {
    @ObservedObject var model: ManagerModel
    @Binding var linkInput: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managerAppearancePalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("通过链接或本地文件导入")
                    .font(.headline)
                Spacer()
                Button("关闭") { dismiss() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("粘贴扩展商店、GitHub 发布包或油猴脚本链接")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.secondaryText)
                HStack(spacing: 8) {
                    TextField(
                        "支持 Chrome / Edge / AMO / GitHub .zip / ScriptCat & Greasy Fork .user.js",
                        text: $linkInput
                    )
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        submitImportInput()
                    }
                    Button("解析并体检") {
                        submitImportInput()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(linkInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.betaPackageCheckState?.isRunning == true)
                }
            }

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("选择本地扩展包或油猴脚本文件")
                        .font(.caption.weight(.semibold))
                    Text("自动识别 .crx / .zip / .xpi / 扩展目录（走四层体检）或 .user.js（写入脚本库）")
                        .font(.caption2)
                        .foregroundStyle(palette.secondaryText)
                }
                Spacer()
                Button("选择本地文件…") {
                    presentUnifiedLocalFilePicker()
                }
                .buttonStyle(.bordered)
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10).fill(palette.cardSecondaryBackground))

            if let check = model.betaPackageCheckState {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(check.candidateName)
                                .font(.subheadline.weight(.semibold))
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

                    VStack(spacing: 6) {
                        ForEach(check.evaluation.layers) { step in
                            BetaLayerStepRow(step: step)
                        }
                    }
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
        guard !trimmed.isEmpty, model.betaPackageCheckState?.isRunning != true else { return }
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~/") {
            let expanded = (trimmed as NSString).expandingTildeInPath
            if FileManager.default.fileExists(atPath: expanded) {
                let localURL = URL(fileURLWithPath: expanded)
                if localURL.lastPathComponent.lowercased().hasSuffix(".user.js") {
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

    private func presentUnifiedLocalFilePicker() {
        let panel = NSOpenPanel()
        panel.title = L10n.text("选择扩展包（.crx / .zip / .xpi / 目录）或油猴脚本（.user.js）")
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        var types: [UTType] = [.zip, .folder]
        if let crx = UTType(filenameExtension: "crx") { types.append(crx) }
        if let xpi = UTType(filenameExtension: "xpi") { types.append(xpi) }
        if let js = UTType(filenameExtension: "js") { types.append(js) }
        panel.allowedContentTypes = types
        if panel.runModal() == .OK, let url = panel.url {
            if url.lastPathComponent.lowercased().hasSuffix(".user.js") {
                model.startInstallBetaUserscript(fromLocalFile: url) {
                    dismiss()
                }
            } else {
                model.startBetaLocalPackageCheck(
                    sourceURL: url,
                    display: url.lastPathComponent,
                    origin: .openSource,
                    cleanupDir: nil
                )
            }
        }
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
    let onConfirmInstall: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managerAppearancePalette) private var palette

    private var canInstallDirectly: Bool {
        switch installState {
        case .notInstalled, .upgradeAvailable:
            return item.evaluation.verdict != .incompatible
        default:
            return false
        }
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
                    Text(verbatim: "\(item.sourceLabel) · v\(item.version)")
                        .font(.caption)
                        .foregroundStyle(palette.secondaryText)
                }
                Spacer()
            }

            Text(item.descriptionText)
                .font(.caption)
                .foregroundStyle(palette.secondaryText)

            VStack(spacing: 7) {
                ForEach(item.evaluation.layers) { step in
                    BetaLayerStepRow(step: step)
                }
            }

            if let hint = item.evaluation.alternativeHint {
                Text(L10n.text("替代建议：%@", hint))
                    .font(.caption)
                    .foregroundStyle(palette.secondaryText)
            }

            HStack {
                if let pageStr = item.storePageURL, let pageURL = URL(string: pageStr) {
                    Button("打开商店页") {
                        NSWorkspace.shared.open(pageURL)
                    }
                    .buttonStyle(.bordered)
                }
                Spacer()
                Button("关闭") { dismiss() }
                    .buttonStyle(.bordered)
                if canInstallDirectly {
                    Button(
                        item.evaluation.verdict == .partial
                            ? L10n.text("知情并加载为现有扩展")
                            : L10n.text("执行引擎预检并安装"),
                        action: onConfirmInstall
                    )
                    .buttonStyle(.borderedProminent)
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
                    Text(L10n.text("%@ · 作者 %@ · v%@", script.sourceLabel, script.author, script.version))
                        .font(.caption)
                        .foregroundStyle(palette.secondaryText)
                }
                Spacer()
            }

            Text(script.descriptionText)
                .font(.caption)
                .foregroundStyle(palette.secondaryText)

            if !script.matches.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("生效站点范围（@match）")
                        .font(.caption.weight(.semibold))
                    Text(verbatim: script.matches.joined(separator: "\n"))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.secondaryText)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(palette.cardSecondaryBackground))
            }

            if !script.grants.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("声明接口权限（@grant）")
                        .font(.caption.weight(.semibold))
                    Text(verbatim: script.grants.joined(separator: "  ·  "))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.secondaryText)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(palette.cardSecondaryBackground))
            }

            HStack {
                if let pageStr = script.detailPageURL, let pageURL = URL(string: pageStr) {
                    Button("打开脚本主页") {
                        NSWorkspace.shared.open(pageURL)
                    }
                    .buttonStyle(.bordered)
                }
                Spacer()
                Button("关闭") { dismiss() }
                    .buttonStyle(.bordered)
                if !isInstalled {
                    Button("下载并写入 Userscripts 脚本库", action: onInstall)
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(18)
        .frame(width: 500)
    }
}

private struct BetaPartialConfirmationSheet: View {
    let item: BetaMarketExtensionItem
    let onConfirm: () -> Void
    let onCancel: () -> Void

    @Environment(\.managerAppearancePalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title2)
                    .foregroundStyle(palette.warningBadgeText)
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.text("确认加载「%@」（部分辅助功能受限）", item.name))
                        .font(.headline)
                    Text("核心功能满足 Safari 使用要求，加载后将以现有扩展方式运行；以下未支持的辅助权限会自动静默降级。")
                        .font(.caption)
                        .foregroundStyle(palette.secondaryText)
                }
            }

            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("可正常使用的核心能力")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.positiveBadgeText)
                    ForEach(item.evaluation.coreCapabilities, id: \.self) { cap in
                        Text("• \(cap)")
                            .font(.caption)
                            .foregroundStyle(palette.positiveBadgeText)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(palette.positiveBadgeBackground))

                VStack(alignment: .leading, spacing: 6) {
                    Text("将自动降级的辅助能力")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.warningBadgeText)
                    ForEach(item.evaluation.degradedCapabilities, id: \.self) { warn in
                        Text("• \(warn)")
                            .font(.caption)
                            .foregroundStyle(palette.warningBadgeText)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(palette.warningBadgeBackground))
            }

            HStack {
                Spacer()
                Button("取消", action: onCancel)
                    .buttonStyle(.bordered)
                Button("知情并加载为现有扩展", action: onConfirm)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(18)
        .frame(width: 520)
    }
}

struct BetaMarketplaceOptInSheet: View {
    @ObservedObject var model: ManagerModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managerAppearancePalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "flask.fill")
                    .font(.title2)
                    .foregroundStyle(palette.warningBadgeText)
                Text("启用「外接扩展市场」测试版")
                    .font(.headline)
                    .foregroundStyle(palette.primaryText)
            }

            Text("该能力仅包含在测试版构建包（Safarier Beta）中，不进入正式版默认体验。开启前请知悉：")
                .font(.caption)
                .foregroundStyle(palette.secondaryText)

            VStack(alignment: .leading, spacing: 6) {
                Text("• Chrome / Edge 与开源扩展的 Safari 兼容规则持续迭代，个别扩展可能存在运行差异。")
                Text("• 不满足 Safari 要求的扩展会自动置灰拦截并说明原因，绝不静默写入扩展库。")
                Text("• 可随时一键关闭此模块，主界面立即回归纯 Safari 体验，且不影响正式版独立数据目录。")
            }
            .font(.caption)
            .foregroundStyle(palette.primaryText)
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8).fill(palette.cardSecondaryBackground))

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
        .padding(18)
        .frame(width: 460)
    }
}

struct BetaMarketplaceModuleSheet: View {
    @ObservedObject var model: ManagerModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managerAppearancePalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("测试版外接扩展市场管理")
                    .font(.headline)
                    .foregroundStyle(palette.primaryText)
                Spacer()
                Text("Beta")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(palette.warningBadgeText)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(palette.warningBadgeBackground))
            }

            Toggle(
                "启用跨浏览器外接扩展市场（测试版）",
                isOn: Binding(
                    get: { model.betaMarketplaceSettings.isEnabled },
                    set: { model.setBetaMarketplaceEnabled($0) }
                )
            )

            VStack(alignment: .leading, spacing: 6) {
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
                    Text(verbatim: "Safarier")
                        .monospaced()
                        .foregroundStyle(palette.primaryText)
                }
                HStack {
                    Text("关闭模块保留策略（4A）")
                        .foregroundStyle(palette.secondaryText)
                    Spacer()
                    Text("保留已加载扩展继续运行")
                        .foregroundStyle(palette.primaryText)
                }
            }
            .font(.caption)
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8).fill(palette.cardSecondaryBackground))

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
        .padding(18)
        .frame(width: 480)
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
