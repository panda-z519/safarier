import SwiftUI
import SafarierCore

/// 独立的「扩展工作台」：与「代理与订阅」工作台 1:1 视觉对称，承载全局扩展管理、兼容性体检详情抽屉、按分组批量编排与按需本机发现。
struct ExtensionsWorkspaceView: View {
    enum InstalledFilter: Hashable, CaseIterable {
        case all
        case global
        case partialProfiles
        case unused
        case attention

        var title: String {
            switch self {
            case .all: return L10n.text("全部")
            case .global: return L10n.text("全局启用")
            case .partialProfiles: return L10n.text("部分环境")
            case .unused: return L10n.text("未启用")
            case .attention: return L10n.text("受限或有更新")
            }
        }

        var systemImage: String {
            switch self {
            case .all: return "square.grid.2x2"
            case .global: return "globe"
            case .partialProfiles: return "person.2"
            case .unused: return "moon"
            case .attention: return "exclamationmark.triangle"
            }
        }
    }

    @ObservedObject var model: ManagerModel
    @Environment(\.managerAppearancePalette) private var palette
    @State private var pendingRemoval: SafarierExtensionRecord?
    @State private var searchQuery = ""
    @State private var installedFilter: InstalledFilter = .all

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
        }
        .themedWindowBackground()
        .navigationTitle("扩展工作台")
        .navigationSubtitle(L10n.text("%lld 个已安装 · %lld 个全局启用", model.extensions.count, globalEnabledCount))
        .onAppear {
            model.refreshUserscriptsDirectoryStatus()
        }
        .extensionRemovalConfirmation($pendingRemoval, model: model)
    }

    // MARK: - 顶栏（与 NetworkResourcesView.topBar 1:1 对称）

    private func topBar(upgradableCount: Int) -> some View {
        HStack(spacing: 10) {
            if !model.profiles.isEmpty {
                Button { model.toggleExtensionsWorkspace() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11, weight: .semibold))
                        Text("返回环境")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(palette.secondaryText)
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(RoundedRectangle(cornerRadius: 7).fill(palette.cardBackground))
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(palette.borderColor, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help("返回环境列表")
            }

            Picker("扩展工作台", selection: $model.extensionsWorkspaceTab) {
                Text(
                    upgradableCount > 0
                        ? L10n.text("已安装（%lld · %lld 可升级）", model.extensions.count, upgradableCount)
                        : L10n.text("已安装（%lld）", model.extensions.count)
                )
                .tag(ExtensionsWorkspaceTab.installed)
                Text(model.hasCompletedExtensionDiscovery
                     ? L10n.text("发现本机扩展（%lld）", model.discoveredExtensions.count)
                     : L10n.text("发现本机扩展"))
                    .tag(ExtensionsWorkspaceTab.discover)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 380)

            Spacer(minLength: 8)

            if model.extensionsWorkspaceTab == .installed {
                topBarPrimaryButton(
                    title: model.isImportingExtension ? L10n.text("正在导入…") : L10n.text("导入扩展…"),
                    systemImage: "plus",
                    showsProgress: model.isImportingExtension,
                    disabled: model.isImportingExtension
                ) {
                    ExtensionImportPanel.present { url in
                        Task { await model.importExtension(from: url) }
                    }
                }
            } else {
                topBarPrimaryButton(
                    title: L10n.text("重新扫描"),
                    systemImage: "arrow.clockwise",
                    showsProgress: false,
                    disabled: model.isDiscoveringExtensions
                ) {
                    model.discoverLocalExtensions(force: true)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background {
            if palette.usesSystemChrome {
                Rectangle().fill(.bar)
            } else {
                palette.cardBackground
            }
        }
    }

    /// 顶部非阻塞式成功提示条：导入或升级后给出清晰反馈，并提供「设为全局启用」快捷入口。
    private func extensionSuccessBanner(_ banner: ExtensionActionBanner) -> some View {
        let quickGlobalTarget: SafarierExtensionRecord? = banner.quickGlobalRecordID.flatMap { id in
            model.extensions.first(where: { $0.id == id && !$0.isEnabledGlobally })
        }
        return HStack(spacing: 10) {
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

            Button {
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
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(palette.positiveBadgeBackground)
    }

    /// 与左侧「返回环境」按钮严格同高（28pt）、同圆角（7pt）、同字号（12pt）的顶栏主操作按钮，避免视觉大小不一。
    private func topBarPrimaryButton(
        title: String,
        systemImage: String,
        showsProgress: Bool,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if showsProgress {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: systemImage)
                        .font(.system(size: 11, weight: .semibold))
                }
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(palette.accentForeground)
            .padding(.horizontal, 11)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 7).fill(palette.accentColor))
            .opacity(disabled ? 0.55 : 1)
            .contentShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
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
                Label("还没有已安装扩展", systemImage: "puzzlepiece.extension")
            } description: {
                Text("可从本机 Safari、Chrome、Edge、Arc、Brave、Vivaldi、Opera 自动发现并一键导入，或手动选择 .app、.appex、.zip、.xpi、.crx 或解包扩展目录。")
            } actions: {
                HStack(spacing: 10) {
                    Button {
                        model.extensionsWorkspaceTab = .discover
                    } label: {
                        Label("发现本机扩展", systemImage: "magnifyingglass")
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
                        let isSplitLayout = proxy.size.width >= 800
                        if isSplitLayout {
                            HStack(spacing: 0) {
                                installedListColumn(
                                    filtered: filtered,
                                    selectedRecordID: selectedRecord?.id,
                                    upgradableByRecordID: upgradableByRecordID
                                )
                                .frame(width: min(max(340, proxy.size.width * 0.46), 440))

                                Rectangle()
                                    .fill(palette.borderColor)
                                    .frame(width: 1)

                                inspectorColumn(
                                    record: selectedRecord,
                                    upgradableByRecordID: upgradableByRecordID
                                )
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                            }
                        } else {
                            VStack(spacing: 0) {
                                installedListColumn(
                                    filtered: filtered,
                                    selectedRecordID: selectedRecord?.id,
                                    upgradableByRecordID: upgradableByRecordID
                                )
                                .frame(height: min(max(200, proxy.size.height * 0.44), proxy.size.height * 0.55))

                                Rectangle()
                                    .fill(palette.borderColor)
                                    .frame(height: 1)

                                inspectorColumn(
                                    record: selectedRecord,
                                    upgradableByRecordID: upgradableByRecordID
                                )
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                            }
                        }
                    }
                }
            }
        }
    }

    private func installedListColumn(
        filtered: [SafarierExtensionRecord],
        selectedRecordID: UUID?,
        upgradableByRecordID: [UUID: DiscoveredLocalExtension]
    ) -> some View {
        ScrollView {
            LazyVStack(spacing: 8) {
                ForEach(filtered) { record in
                    installedExtensionCard(
                        record,
                        isSelected: selectedRecordID == record.id,
                        upgradable: upgradableByRecordID[record.id]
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
                Text("在左侧列表点选任意扩展，即可查看兼容性体检、权限摘要与按分组环境配置。")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.cardSecondaryBackground.opacity(0.45))
        }
    }

    private func installedFilterBar(upgradableByRecordID: [UUID: DiscoveredLocalExtension]) -> some View {
        HStack(spacing: 10) {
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

            InlineSearchField(
                placeholder: L10n.text("搜索已安装扩展名称、简介或能力…"),
                text: $searchQuery
            )
            .frame(width: 220)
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
            if let features = record.compatibility?.unsupportedFeatures,
               features.contains(where: { $0.lowercased().contains(trimmed) }) {
                return true
            }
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
                || (record.isEnabledGlobally && !record.disabledProfileIDs.isEmpty)
        case .unused:
            return !record.isEnabledGlobally && record.enabledProfileIDs.isEmpty
        case .attention:
            let hasCompatibilityIssue = record.compatibility.map { $0.level != .full } ?? false
            return hasCompatibilityIssue || upgradableByRecordID[record.id] != nil
        }
    }

    private func installedExtensionCard(
        _ record: SafarierExtensionRecord,
        isSelected: Bool,
        upgradable: DiscoveredLocalExtension?
    ) -> some View {
        let enabledCount = model.profiles.filter { record.isEnabled(for: $0.id) }.count
        let compatIndicator: (color: Color, help: String)? = {
            guard let level = record.compatibility?.level else { return nil }
            switch level {
            case .partial:
                return (palette.warningBadgeText, L10n.text("部分受限：含少量暂不支持的 Chrome 专属能力"))
            case .unsupported:
                return (palette.dangerBadgeText, L10n.text("核心受限：依赖当前内核未实现的专属能力"))
            case .full:
                return (palette.runningDotColor, L10n.text("完全兼容当前内核"))
            }
        }()

        return HStack(alignment: .center, spacing: 12) {
            ZStack(alignment: .topTrailing) {
                ExtensionThumbnailView(
                    recordID: record.id,
                    resourceRoot: model.workspace.extensionResourceDirectory(for: record),
                    version: record.revision ?? record.version,
                    isActive: record.isEnabledGlobally || !record.enabledProfileIDs.isEmpty,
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
                    Text(verbatim: ExtensionVersion.displayString(record.version))
                        .font(.caption)
                        .monospaced()
                        .foregroundStyle(palette.tertiaryText)
                        .lineLimit(1)
                        .fixedSize()
                    if let compatIndicator {
                        Circle()
                            .fill(compatIndicator.color)
                            .frame(width: 7, height: 7)
                            .help(compatIndicator.help)
                    }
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
                    if let upgradable {
                        Text(L10n.text("· 可升级 %@", ExtensionVersion.displayString(upgradable.version)))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.warningBadgeText)
                            .lineLimit(1)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                Text("全局")
                    .font(.caption)
                    .foregroundStyle(palette.tertiaryText)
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
            }
        }
        .padding(.horizontal, 13)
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
            model.selectedExtensionID = record.id
        }
        .accessibilityAction(named: L10n.text("选择扩展查看详情")) {
            model.selectedExtensionID = record.id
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
