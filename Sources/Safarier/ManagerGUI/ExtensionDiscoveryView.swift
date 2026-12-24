import AppKit
import SwiftUI
import SafarierCore

/// 扩展工作台「发现本机 Safari 扩展」分页视图：仅扫描本机已安装的 Safari Web 扩展，支持搜索、仅看可导入/可升级、一键升级全部与重新扫描。
struct ExtensionDiscoveryView: View {
    @ObservedObject var model: ManagerModel
    @Binding var pendingRemoval: SafarierExtensionRecord?

    @Environment(\.managerAppearancePalette) private var palette
    @State private var searchQuery = ""
    @State private var onlyActionable = false

    private var filteredDiscoveredExtensions: [DiscoveredLocalExtension] {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return model.discoveredExtensions.filter { item in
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
    }

    // MARK: - 顶部工具条

    private var filterBar: some View {
        let titleBlock = VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Image(systemName: "safari")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.accentColor)
                Text("本机已安装的 Safari 扩展")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(palette.primaryText)
                    .lineLimit(1)
            }
            Text("自动扫描 /Applications 与系统已注册 Safari 扩展，无需额外磁盘权限。")
                .font(.caption)
                .foregroundStyle(palette.secondaryText)
                .lineLimit(1)
        }

        let actionControls = HStack(spacing: 8) {
            Toggle("仅看可导入/可升级", isOn: $onlyActionable)
                .toggleStyle(.checkbox)
                .font(.caption)
                .foregroundStyle(palette.secondaryText)
                .fixedSize()

            if !upgradableItems.isEmpty {
                Button {
                    Task { await model.upgradeAllDiscoveredExtensions() }
                } label: {
                    HStack(spacing: 5) {
                        if model.isBatchUpgradingExtensions {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        Text(L10n.text("全部升级 (%lld)", upgradableItems.count))
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .fixedSize()
                .disabled(model.isBatchUpgradingExtensions || model.isImportingExtension)
            }

            if model.isDiscoveringExtensions {
                HStack(spacing: 5) {
                    ProgressView().controlSize(.small)
                    Text("扫描中…")
                        .font(.caption)
                        .foregroundStyle(palette.secondaryText)
                }
                .fixedSize()
            } else {
                Button {
                    model.discoverLocalExtensions(force: true)
                } label: {
                    Label("重新扫描", systemImage: "arrow.clockwise")
                        .lineLimit(1)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
            }
        }

        let controls = HStack(spacing: 8) {
            InlineSearchField(
                placeholder: L10n.text("搜索 Safari 扩展…"),
                text: $searchQuery
            )
            .frame(minWidth: 160, maxWidth: 240)

            actionControls
        }

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                titleBlock
                Spacer(minLength: 8)
                controls
            }

            VStack(alignment: .leading, spacing: 8) {
                titleBlock
                controls
            }

            VStack(alignment: .leading, spacing: 8) {
                titleBlock
                InlineSearchField(
                    placeholder: L10n.text("搜索 Safari 扩展…"),
                    text: $searchQuery
                )
                .frame(minWidth: 0, maxWidth: .infinity)
                ScrollView(.horizontal, showsIndicators: false) {
                    actionControls
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // MARK: - 主体列表与空态

    @ViewBuilder
    private var bodyContent: some View {
        if model.isDiscoveringExtensions && !model.hasCompletedExtensionDiscovery {
            VStack(spacing: 12) {
                ProgressView()
                Text("正在扫描本机已安装的 Safari 扩展…")
                    .font(.callout)
                    .foregroundStyle(palette.secondaryText)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.discoveredExtensions.isEmpty {
            ContentUnavailableView {
                Label("未发现本机 Safari 扩展", systemImage: "safari")
            } description: {
                Text("将自动扫描 /Applications 与系统已注册的 Safari Web 扩展；也可以直接手动选择 .app、.appex、.zip 或解包扩展目录导入。")
            } actions: {
                HStack(spacing: 10) {
                    Button {
                        model.discoverLocalExtensions(force: true)
                    } label: {
                        Label("重新扫描", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isDiscoveringExtensions)

                    Button {
                        ExtensionImportPanel.present { url in
                            Task { await model.importExtension(from: url) }
                        }
                    } label: {
                        Label("导入 Safari 扩展…", systemImage: "plus")
                    }
                    .buttonStyle(.bordered)
                    .disabled(model.isImportingExtension)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if filteredDiscoveredExtensions.isEmpty {
            ContentUnavailableView {
                Label("没有匹配的 Safari 扩展", systemImage: "magnifyingglass")
            } description: {
                Text("尝试清空搜索词或取消勾选「仅看可导入/可升级」。")
            } actions: {
                Button("重置筛选") {
                    searchQuery = ""
                    onlyActionable = false
                }
                .buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(filteredDiscoveredExtensions) { item in
                        discoveredCard(item)
                    }
                }
                .padding(16)
            }
        }
    }

    private func discoveredCard(_ item: DiscoveredLocalExtension) -> some View {
        let installState = model.installState(for: item)
        let isImporting = model.importingExtensionIDs.contains(item.id)

        return HStack(alignment: .center, spacing: 12) {
            ExtensionThumbnailView(
                iconURL: item.iconURL,
                isActive: true,
                size: 36
            )

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(item.name)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(palette.primaryText)
                        .lineLimit(1)
                    Text(verbatim: ExtensionVersion.displayString(item.version))
                        .font(.caption)
                        .monospaced()
                        .foregroundStyle(palette.secondaryText)
                        .fixedSize()
                    ManifestVersionBadge(version: item.manifestVersion)
                        .fixedSize()
                    if item.hasBuiltInNativeHostSupport {
                        SemanticStatusBadge(
                            title: L10n.text("内置宿主"),
                            systemImage: "checkmark.shield.fill",
                            tone: .positive
                        )
                        .fixedSize()
                    }
                }

                if !item.description.isEmpty {
                    Text(item.description)
                        .font(.caption)
                        .foregroundStyle(palette.secondaryText)
                        .lineLimit(2)
                }

                HStack(spacing: 6) {
                    Text(verbatim: item.sourceDetail)
                        .font(.caption2)
                        .foregroundStyle(palette.tertiaryText)
                        .lineLimit(1)
                    Text(verbatim: "·")
                        .font(.caption2)
                        .foregroundStyle(palette.tertiaryText)
                    Text(verbatim: item.displayPath)
                        .font(.caption2)
                        .monospaced()
                        .foregroundStyle(palette.tertiaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(item.resourceURL.path)
                }
            }

            Spacer(minLength: 10)

            actionControl(for: item, state: installState, isImporting: isImporting)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 11).fill(palette.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(palette.borderColor, lineWidth: 1))
    }

    @ViewBuilder
    private func actionControl(
        for item: DiscoveredLocalExtension,
        state: DiscoveredExtensionInstallState,
        isImporting: Bool
    ) -> some View {
        switch state {
        case .notInstalled:
            Button {
                Task { await model.importDiscoveredExtension(item) }
            } label: {
                if isImporting {
                    ProgressView().controlSize(.small)
                } else {
                    Text("导入到 Safarier")
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .fixedSize()
            .disabled(isImporting)

        case .upgradeAvailable(_, let newVersion):
            Button {
                Task { await model.importDiscoveredExtension(item) }
            } label: {
                if isImporting {
                    ProgressView().controlSize(.small)
                } else {
                    Text(L10n.text("升级到 %@", ExtensionVersion.displayString(newVersion)))
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .fixedSize()
            .disabled(isImporting)

        case .installed(let record), .olderThanInstalled(let record):
            HStack(spacing: 6) {
                Text("已安装")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(palette.secondaryText)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 6).fill(palette.cardSecondaryBackground))
                Button("查看") {
                    model.openExtensionsWorkspace(tab: .installed, selecting: record.id)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
            }
        }
    }
}
