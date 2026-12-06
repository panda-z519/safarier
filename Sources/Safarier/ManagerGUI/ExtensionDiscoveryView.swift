import AppKit
import SwiftUI
import SafarierCore

/// 扩展工作台「发现本机扩展」分页视图：支持全浏览器来源筛选（含 Vivaldi / Opera）、实时搜索、仅看未安装/可升级、一键升级全部与已授权目录管理。
struct ExtensionDiscoveryView: View {
    @ObservedObject var model: ManagerModel
    @Binding var pendingRemoval: SafarierExtensionRecord?

    @Environment(\.managerAppearancePalette) private var palette
    /// `nil` 表示「全部」来源；非空表示按指定浏览器来源过滤。
    @State private var selectedSource: LocalExtensionSourceKind?
    @State private var searchQuery = ""
    @State private var onlyActionable = false
    @State private var showingFullDiskAccessGuide = false
    @State private var showingAuthorizedDirectoriesPopover = false

    private static let sourceFilterOptions: [LocalExtensionSourceKind?] =
        [nil] + LocalExtensionSourceKind.allCases.map(Optional.some)

    private var filteredDiscoveredExtensions: [DiscoveredLocalExtension] {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return model.discoveredExtensions.filter { item in
            if let kind = selectedSource, item.source != kind {
                return false
            }
            if onlyActionable {
                switch model.installState(for: item) {
                case .notInstalled, .upgradeAvailable:
                    break
                case .installed, .olderThanInstalled:
                    return false
                }
            }
            guard !trimmed.isEmpty else { return true }
            return item.name.lowercased().contains(trimmed)
                || item.description.lowercased().contains(trimmed)
                || item.sourceDetail.lowercased().contains(trimmed)
                || item.additionalSources.contains(where: { $0.lowercased().contains(trimmed) })
        }
    }

    private var matchingRestrictedSources: [RestrictedLocalExtensionSource] {
        guard let kind = selectedSource else {
            return model.restrictedExtensionSources
        }
        return model.restrictedExtensionSources.filter { $0.source == kind }
    }

    private var upgradableItems: [DiscoveredLocalExtension] {
        model.upgradableDiscoveredExtensions
    }

    var body: some View {
        VStack(spacing: 0) {
            filterBar
            Rectangle()
                .fill(palette.borderColor)
                .frame(height: 1)
            bodyContent
        }
        .onAppear {
            model.discoverLocalExtensionsIfNeeded()
        }
        .alert("如何开启系统完全磁盘访问权限", isPresented: $showingFullDiskAccessGuide) {
            Button("打开系统设置") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                    NSWorkspace.shared.open(url)
                }
            }
            Button("复制 Safarier 程序路径") {
                let bundleURL = Bundle.main.bundleURL
                let path = AboutAndUpdateController.isBundledApp
                    ? bundleURL.path
                    : (Bundle.main.executableURL?.path ?? bundleURL.path)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(path, forType: .string)
            }
            Button("关闭", role: .cancel) {}
        } message: {
            Text("更推荐直接点「一键扫描 Chrome / Edge」，弹窗已自动定位好目录，点右下角确认即可。\n\n若希望以后免点自动扫描：打开「隐私与安全性 → 完全磁盘访问权限」→ 点左下角「+」→ 按 ⌘⇧G 粘贴本程序路径并勾选允许，重启 Safarier 即可。")
        }
    }

    // MARK: - 顶部来源筛选与搜索工具条

    private var filterBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Self.sourceFilterOptions, id: \.self) { kind in
                            let count: Int? = model.hasCompletedExtensionDiscovery
                                ? (kind == nil
                                    ? model.discoveredExtensions.count
                                    : model.discoveredExtensions.filter { $0.source == kind }.count)
                                : nil
                            FilterPillButton(
                                title: Self.filterTitle(for: kind),
                                systemImage: Self.filterSystemImage(for: kind),
                                count: count,
                                isSelected: selectedSource == kind
                            ) {
                                selectedSource = kind
                            }
                        }
                    }
                }

                Spacer(minLength: 8)

                if model.isDiscoveringExtensions {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                        Text("正在扫描本机扩展…")
                            .font(.caption)
                            .foregroundStyle(palette.secondaryText)
                    }
                    .fixedSize()
                } else if let durationMs = model.lastExtensionDiscoveryDurationMs {
                    Label(
                        L10n.text("已缓存 · 耗时 %lld ms", durationMs),
                        systemImage: "clock"
                    )
                    .labelStyle(CompactLabelStyle())
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(palette.tertiaryText)
                    .fixedSize()
                }

                Button {
                    showingAuthorizedDirectoriesPopover.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "folder.badge.gearshape")
                            .font(.system(size: 10.5, weight: .medium))
                        Text(
                            model.authorizedExtensionScanDirectories.isEmpty
                                ? L10n.text("管理已授权目录")
                                : L10n.text("已授权目录（%lld）", model.authorizedExtensionScanDirectories.count)
                        )
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    }
                    .foregroundStyle(palette.secondaryText)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 6).fill(palette.cardBackground))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(palette.borderColor, lineWidth: 0.75))
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showingAuthorizedDirectoriesPopover, arrowEdge: .bottom) {
                    authorizedDirectoriesPopoverContent
                }
                .help("查看、添加或移除已记住的附加扩展扫描目录")
            }

            HStack(spacing: 10) {
                InlineSearchField(
                    placeholder: L10n.text("搜索扩展名称、简介或来源…"),
                    text: $searchQuery
                )
                .frame(maxWidth: 280)

                Toggle("仅看未安装/可升级", isOn: $onlyActionable)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                    .foregroundStyle(palette.secondaryText)

                Spacer(minLength: 8)

                if upgradableItems.count > 1 {
                    Button {
                        Task { await model.upgradeAllDiscoveredExtensions() }
                    } label: {
                        HStack(spacing: 5) {
                            if model.isBatchUpgradingExtensions {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "arrow.up.circle.fill")
                            }
                            Text(L10n.text("一键升级全部（%lld）", upgradableItems.count))
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(model.isImportingExtension)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(palette.usesSystemChrome ? Color.clear : palette.cardSecondaryBackground.opacity(0.6))
    }

    private var authorizedDirectoriesPopoverContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "folder.badge.gearshape")
                    .foregroundStyle(palette.accentColor)
                Text("已授权的附加扫描目录")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(palette.primaryText)
                Spacer(minLength: 8)
            }

            if model.authorizedExtensionScanDirectories.isEmpty {
                Text("还没有手动授权的附加扫描目录。点下方「添加目录…」可指定自定义浏览器或扩展目录。")
                    .font(.caption)
                    .foregroundStyle(palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(model.authorizedExtensionScanDirectories, id: \.path) { dir in
                            HStack(spacing: 8) {
                                Image(systemName: "folder")
                                    .font(.caption)
                                    .foregroundStyle(palette.secondaryText)
                                Text(verbatim: (dir.path as NSString).abbreviatingWithTildeInPath)
                                    .font(.caption2)
                                    .monospaced()
                                    .foregroundStyle(palette.primaryText)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(dir.path)
                                Spacer(minLength: 6)
                                Button(role: .destructive) {
                                    model.removeAuthorizedExtensionScanDirectory(dir)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.caption)
                                }
                                .buttonStyle(.borderless)
                                .foregroundStyle(palette.dangerBadgeText)
                                .help("移除此授权扫描目录")
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 6).fill(palette.cardSecondaryBackground))
                        }
                    }
                }
                .frame(maxHeight: 180)
            }

            HStack {
                Button {
                    showingAuthorizedDirectoriesPopover = false
                    ExtensionImportPanel.presentDirectoryPicker(
                        title: L10n.text("添加附加扩展扫描目录"),
                        message: L10n.text("选择浏览器用户数据目录、Extensions 目录或包含 manifest.json 的扩展目录。"),
                        prompt: L10n.text("授权并扫描"),
                        initialDirectory: FileManager.default.homeDirectoryForCurrentUser
                            .appendingPathComponent("Library/Application Support", isDirectory: true),
                        canCreateDirectories: false
                    ) { chosen in
                        model.authorizeExtensionScanDirectory(chosen)
                    }
                } label: {
                    Label("添加目录…", systemImage: "folder.badge.plus")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Spacer(minLength: 8)

                Button("关闭") {
                    showingAuthorizedDirectoriesPopover = false
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 380)
    }

    private static func filterTitle(for kind: LocalExtensionSourceKind?) -> String {
        switch kind {
        case nil: return L10n.text("全部")
        case .safari: return "Safari"
        case .chrome: return "Chrome"
        case .edge: return "Edge"
        case .arc: return "Arc"
        case .brave: return "Brave"
        case .vivaldi: return "Vivaldi"
        case .opera: return "Opera"
        }
    }

    private static func filterSystemImage(for kind: LocalExtensionSourceKind?) -> String {
        switch kind {
        case nil: return "square.grid.2x2"
        case .safari: return "safari"
        case .chrome, .edge, .arc, .brave, .vivaldi, .opera: return "globe"
        }
    }

    // MARK: - 主体状态

    @ViewBuilder
    private var bodyContent: some View {
        if model.isDiscoveringExtensions && !model.hasCompletedExtensionDiscovery {
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.regular)
                Text("正在扫描本机已安装的 Safari 与 Chromium 浏览器扩展…")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(palette.primaryText)
                Text("仅只读检查标准目录中的扩展清单，不读取外部浏览器的 Cookie、历史记录或登录凭据。")
                    .font(.caption)
                    .foregroundStyle(palette.secondaryText)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(24)
        } else if filteredDiscoveredExtensions.isEmpty && matchingRestrictedSources.isEmpty {
            let hasActiveFilter = selectedSource != nil || !searchQuery.isEmpty || onlyActionable
            ContentUnavailableView {
                Label(
                    hasActiveFilter ? L10n.text("当前筛选条件下未发现可导入扩展") : L10n.text("未发现本机可导入扩展"),
                    systemImage: "magnifyingglass"
                )
            } description: {
                Text("支持自动扫描 Safari（/Applications 与已注册扩展）及 Chrome、Edge、Arc、Brave、Vivaldi、Opera 标准扩展目录，也可以直接手动选择 .app、.appex、.zip、.xpi、.crx 或目录导入。")
            } actions: {
                HStack(spacing: 10) {
                    if hasActiveFilter {
                        Button("重置筛选") {
                            selectedSource = nil
                            searchQuery = ""
                            onlyActionable = false
                        }
                        .buttonStyle(.bordered)
                    }
                    Button {
                        model.discoverLocalExtensions(force: true)
                    } label: {
                        Label("重新扫描", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .disabled(model.isDiscoveringExtensions)

                    Button {
                        ExtensionImportPanel.present { url in
                            Task { await model.importExtension(from: url) }
                        }
                    } label: {
                        Label("手动导入扩展…", systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isImportingExtension)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 10) {
                    if !matchingRestrictedSources.isEmpty {
                        restrictedBrowserPermissionCard(matchingRestrictedSources)
                    }
                    ForEach(filteredDiscoveredExtensions) { item in
                        discoveredExtensionCard(item)
                    }
                }
                .padding(16)
            }
        }
    }

    // MARK: - 权限引导卡与发现扩展卡片

    private func restrictedBrowserPermissionCard(_ sources: [RestrictedLocalExtensionSource]) -> some View {
        let names = sources.map(\.displayName).joined(separator: L10n.text("、"))
        let columns = [GridItem(.adaptive(minimum: 150), spacing: 8, alignment: .leading)]
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(palette.warningBadgeText)
                    .frame(width: 32, height: 32)
                    .background(RoundedRectangle(cornerRadius: 8).fill(palette.warningBadgeBackground))

                VStack(alignment: .leading, spacing: 3) {
                    Text(L10n.text("检测到本机已安装 %@，需点一下授权读取扩展", names))
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(palette.primaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("不用自己找文件夹：点下方按钮后弹窗会自动停在对应浏览器目录，直接点右下角「授权并扫描」即可立即可见。")
                        .font(.caption)
                        .foregroundStyle(palette.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                Button {
                    showingFullDiskAccessGuide = true
                } label: {
                    Label("免点设置说明", systemImage: "questionmark.circle")
                        .lineLimit(1)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
            }

            LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
                ForEach(sources) { restricted in
                    Button {
                        ExtensionImportPanel.presentDirectoryPicker(
                            title: L10n.text("授权扫描 %@ 扩展", restricted.displayName),
                            message: L10n.text("已自动定位到 %@ 目录，无需手动翻找，直接点击右下角「授权并扫描」即可", restricted.displayName),
                            prompt: L10n.text("授权并扫描"),
                            initialDirectory: restricted.directoryURL,
                            canCreateDirectories: false
                        ) { chosen in
                            model.authorizeExtensionScanDirectory(chosen)
                        }
                    } label: {
                        Label(L10n.text("一键扫描 %@", restricted.displayName), systemImage: "folder.badge.plus")
                            .lineLimit(1)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
            .padding(.leading, 44)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 10).fill(palette.cardBackground))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(palette.warningBadgeBorder, lineWidth: 1)
        )
    }

    private func discoveredExtensionCard(_ item: DiscoveredLocalExtension) -> some View {
        let state = model.installState(for: item)
        let isInstalledOrNewer: Bool
        switch state {
        case .notInstalled: isInstalledOrNewer = false
        case .installed, .upgradeAvailable, .olderThanInstalled: isInstalledOrNewer = true
        }

        return HStack(alignment: .top, spacing: 12) {
            ExtensionThumbnailView(iconURL: item.iconURL, isActive: isInstalledOrNewer, size: 32)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(item.name)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(palette.primaryText)
                        .lineLimit(1)
                    Text(verbatim: ExtensionVersion.displayString(item.version))
                        .font(.caption)
                        .monospaced()
                        .foregroundStyle(palette.secondaryText)
                    ManifestVersionBadge(version: item.manifestVersion)
                    sourceTag(item)
                    if !item.additionalSources.isEmpty {
                        additionalSourcesTag(item)
                    }
                }

                if item.hasBuiltInNativeHostSupport {
                    SemanticStatusBadge(
                        title: L10n.text("已内置原生宿主兼容（完整可用）"),
                        systemImage: "checkmark.seal.fill",
                        tone: .positive
                    )
                } else if item.requiresNativeHost {
                    SemanticStatusBadge(
                        title: L10n.text("含原生宿主依赖（部分功能可能受限）"),
                        systemImage: "exclamationmark.triangle.fill",
                        tone: .warning
                    )
                } else {
                    SemanticStatusBadge(
                        title: L10n.text("纯 Web 扩展（完整兼容）"),
                        systemImage: "checkmark.circle.fill",
                        tone: .positive
                    )
                }

                if !item.description.isEmpty {
                    Text(item.description)
                        .font(.caption)
                        .foregroundStyle(palette.secondaryText)
                        .lineLimit(2)
                }

                Text(verbatim: item.displayPath)
                    .font(.caption2)
                    .monospaced()
                    .foregroundStyle(palette.tertiaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(item.resourceURL.path)
            }

            Spacer(minLength: 12)

            actionArea(for: item, state: state)
                .padding(.top, 2)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 10).fill(palette.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(palette.borderColor, lineWidth: 1))
    }

    @ViewBuilder
    private func actionArea(for item: DiscoveredLocalExtension, state: DiscoveredExtensionInstallState) -> some View {
        let isBusy = model.importingExtensionIDs.contains(item.id)
        switch state {
        case .notInstalled:
            Button {
                Task { await model.importDiscoveredExtension(item) }
            } label: {
                HStack(spacing: 4) {
                    if isBusy {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "square.and.arrow.down")
                    }
                    Text(isBusy ? L10n.text("正在导入…") : L10n.text("一键导入"))
                        .lineLimit(1)
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(isBusy)

        case .upgradeAvailable(let installed, let newVersion):
            HStack(spacing: 8) {
                Button {
                    Task { await model.importDiscoveredExtension(item) }
                } label: {
                    HStack(spacing: 4) {
                        if isBusy {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.up.circle")
                        }
                        Text(L10n.text("升级到 %@", ExtensionVersion.displayString(newVersion)))
                            .lineLimit(1)
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isBusy)
                .help(L10n.text(
                    "将已安装的 %@ 原地升级到 %@（保留现有启用环境设置）",
                    ExtensionVersion.displayString(installed.version),
                    ExtensionVersion.displayString(newVersion)
                ))

                removeButton(for: installed)
            }

        case .installed(let installed):
            HStack(spacing: 8) {
                SemanticStatusBadge(
                    title: L10n.text("已安装"),
                    systemImage: "checkmark.circle.fill",
                    tone: .positive
                )
                removeButton(for: installed)
            }

        case .olderThanInstalled(let installed):
            HStack(spacing: 8) {
                SemanticStatusBadge(
                    title: L10n.text("已装更高版 %@", ExtensionVersion.displayString(installed.version)),
                    systemImage: "checkmark.seal.fill",
                    tone: .neutral
                )
                removeButton(for: installed)
            }
        }
    }

    private func removeButton(for record: SafarierExtensionRecord) -> some View {
        Button(role: .destructive) {
            pendingRemoval = record
        } label: {
            Label("移除", systemImage: "trash")
                .font(.caption.weight(.medium))
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .tint(palette.dangerBadgeText)
        .help("从 Safarier 移除此已导入扩展（不影响原浏览器中的扩展）")
    }

    private func sourceTag(_ item: DiscoveredLocalExtension) -> some View {
        HStack(spacing: 3) {
            Image(systemName: item.source == .safari ? "safari" : "globe")
                .font(.system(size: 9.5, weight: .semibold))
            Text(verbatim: item.sourceDetail)
                .font(.caption2.weight(.medium))
                .lineLimit(1)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .foregroundStyle(palette.secondaryText)
        .background(Capsule().fill(palette.cardSecondaryBackground))
        .overlay(Capsule().strokeBorder(palette.borderColor, lineWidth: 0.75))
    }

    private func additionalSourcesTag(_ item: DiscoveredLocalExtension) -> some View {
        let allSources = ([item.sourceDetail] + item.additionalSources).joined(separator: "\n")
        return Text(L10n.text("另有 %lld 处来源", item.additionalSources.count))
            .font(.caption2.weight(.medium))
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .foregroundStyle(palette.secondaryText)
            .background(Capsule().fill(palette.cardSecondaryBackground))
            .overlay(Capsule().strokeBorder(palette.borderColor, lineWidth: 0.75))
            .help(allSources)
    }
}
