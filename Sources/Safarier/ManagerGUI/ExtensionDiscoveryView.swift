import AppKit
import SwiftUI
import SafarierCore

/// 扩展工作台「发现本机扩展」分页视图：支持来源筛选、权限授权、多来源聚合展示与四态导入/升级操作。
struct ExtensionDiscoveryView: View {
    enum SourceFilter: Hashable, CaseIterable {
        case all
        case safari
        case chrome
        case edge
        case arc
        case brave

        var sourceKind: LocalExtensionSourceKind? {
            switch self {
            case .all: return nil
            case .safari: return .safari
            case .chrome: return .chrome
            case .edge: return .edge
            case .arc: return .arc
            case .brave: return .brave
            }
        }

        var title: String {
            switch self {
            case .all: return L10n.text("全部")
            case .safari: return "Safari"
            case .chrome: return "Chrome"
            case .edge: return "Edge"
            case .arc: return "Arc"
            case .brave: return "Brave"
            }
        }

        var systemImage: String {
            switch self {
            case .all: return "square.grid.2x2"
            case .safari: return "safari"
            case .chrome, .edge, .arc, .brave: return "globe"
            }
        }
    }

    @ObservedObject var model: ManagerModel
    @Binding var pendingRemoval: SafarierExtensionRecord?

    @Environment(\.managerAppearancePalette) private var palette
    @State private var sourceFilter: SourceFilter = .all
    @State private var showingFullDiskAccessGuide = false

    private var filteredDiscoveredExtensions: [DiscoveredLocalExtension] {
        guard let kind = sourceFilter.sourceKind else {
            return model.discoveredExtensions
        }
        return model.discoveredExtensions.filter { $0.source == kind }
    }

    private var matchingRestrictedSources: [RestrictedLocalExtensionSource] {
        guard let kind = sourceFilter.sourceKind else {
            return model.restrictedExtensionSources
        }
        return model.restrictedExtensionSources.filter { $0.source == kind }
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

    // MARK: - 顶部来源筛选条

    private var filterBar: some View {
        HStack(spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(SourceFilter.allCases, id: \.self) { filter in
                        sourceFilterPill(filter)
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
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(palette.usesSystemChrome ? Color.clear : palette.cardSecondaryBackground.opacity(0.6))
    }

    private func sourceFilterPill(_ filter: SourceFilter) -> some View {
        let isActive = sourceFilter == filter
        let count: Int? = model.hasCompletedExtensionDiscovery
            ? (filter.sourceKind == nil
                ? model.discoveredExtensions.count
                : model.discoveredExtensions.filter { $0.source == filter.sourceKind }.count)
            : nil

        return Button {
            sourceFilter = filter
        } label: {
            HStack(spacing: 4) {
                Image(systemName: filter.systemImage)
                    .font(.system(size: 10.5, weight: .medium))
                Text(filter.title)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
                if let count {
                    Text(verbatim: "\(count)")
                        .font(.system(size: 10.5))
                        .monospacedDigit()
                        .opacity(isActive ? 0.85 : 0.65)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .foregroundStyle(isActive ? palette.accentForeground : palette.secondaryText)
            .background(Capsule().fill(isActive ? palette.accentColor : palette.cardBackground))
            .overlay(Capsule().strokeBorder(isActive ? palette.accentColor : palette.borderColor, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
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
            ContentUnavailableView {
                Label(
                    sourceFilter == .all ? L10n.text("未发现本机可导入扩展") : L10n.text("该来源下未发现可导入扩展"),
                    systemImage: "magnifyingglass"
                )
            } description: {
                Text("支持自动扫描 Safari（/Applications 与已注册扩展）及 Chrome、Edge、Arc、Brave 标准扩展目录，也可以直接手动选择 .app、.appex、.zip、.crx 或目录导入。")
            } actions: {
                HStack(spacing: 10) {
                    if sourceFilter != .all {
                        Button("查看全部来源") {
                            sourceFilter = .all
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
                            model.importExtension(from: url)
                        }
                    } label: {
                        Label("手动导入扩展…", systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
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
        switch state {
        case .notInstalled:
            Button {
                model.importDiscoveredExtension(item)
            } label: {
                Label("一键导入", systemImage: "square.and.arrow.down")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)

        case .upgradeAvailable(let installed, let newVersion):
            HStack(spacing: 8) {
                Button {
                    model.importDiscoveredExtension(item)
                } label: {
                    Label(
                        L10n.text("升级到 %@", ExtensionVersion.displayString(newVersion)),
                        systemImage: "arrow.up.circle"
                    )
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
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
        .tint(.red)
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
