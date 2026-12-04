import SwiftUI
import SafarierCore

/// 独立的「扩展工作台」：与「代理与订阅」工作台 1:1 视觉对称，承载全局扩展管理与按需本机发现。
struct ExtensionsWorkspaceView: View {
    @ObservedObject var model: ManagerModel
    @Environment(\.managerAppearancePalette) private var palette
    @State private var pendingRemoval: SafarierExtensionRecord?

    private var globalEnabledCount: Int {
        model.extensions.filter(\.isEnabledGlobally).count
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Rectangle()
                .fill(palette.borderColor)
                .frame(height: 1)
            content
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

    private var topBar: some View {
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
                Text(L10n.text("已安装（%lld）", model.extensions.count))
                    .tag(ExtensionsWorkspaceTab.installed)
                Text(model.hasCompletedExtensionDiscovery
                     ? L10n.text("发现本机扩展（%lld）", model.discoveredExtensions.count)
                     : L10n.text("发现本机扩展"))
                    .tag(ExtensionsWorkspaceTab.discover)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 320)

            Spacer(minLength: 8)

            if model.extensionsWorkspaceTab == .installed {
                topBarPrimaryButton(
                    title: L10n.text("导入扩展…"),
                    systemImage: "plus",
                    disabled: false
                ) {
                    ExtensionImportPanel.present { url in
                        model.importExtension(from: url)
                    }
                }
            } else {
                topBarPrimaryButton(
                    title: L10n.text("重新扫描"),
                    systemImage: "arrow.clockwise",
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

    /// 与左侧「返回环境」按钮严格同高（28pt）、同圆角（7pt）、同字号（12pt）的顶栏主操作按钮，避免视觉大小不一。
    private func topBarPrimaryButton(
        title: String,
        systemImage: String,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .semibold))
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
    private var content: some View {
        switch model.extensionsWorkspaceTab {
        case .installed:
            installedContent
        case .discover:
            ExtensionDiscoveryView(model: model, pendingRemoval: $pendingRemoval)
        }
    }

    // MARK: - 分页 1：已安装扩展

    @ViewBuilder
    private var installedContent: some View {
        if model.extensions.isEmpty {
            ContentUnavailableView {
                Label("还没有已安装扩展", systemImage: "puzzlepiece.extension")
            } description: {
                Text("可从本机 Safari、Chrome、Edge、Arc、Brave 自动发现并一键导入，或手动选择 .app、.appex、.zip、.crx 或解包扩展目录。")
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
                            model.importExtension(from: url)
                        }
                    } label: {
                        Label("导入扩展…", systemImage: "plus")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(model.extensions) { record in
                        installedExtensionCard(record)
                    }

                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "info.circle")
                            .font(.system(size: 12.5))
                            .foregroundStyle(palette.tertiaryText)
                            .padding(.top, 1)
                        Text("支持直接选择 /Applications/*.app、.appex、.zip、.crx 或解包扩展目录导入；设为「全局启用」后所有环境默认继承，也可在单个环境详情页中单独禁用。")
                            .font(.caption)
                            .foregroundStyle(palette.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 4)
                    .padding(.top, 4)
                }
                .padding(16)
            }
        }
    }

    private func installedExtensionCard(_ record: SafarierExtensionRecord) -> some View {
        let isUserscripts = UserscriptsNativeHost.isUserscriptsExtensionName(record.name)
        return VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                ExtensionThumbnailView(
                    recordID: record.id,
                    resourceRoot: model.workspace.extensionResourceURL(for: record.id),
                    version: record.version,
                    isActive: record.isEnabledGlobally || !record.enabledProfileIDs.isEmpty,
                    size: 32
                )

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(record.name)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(palette.primaryText)
                            .lineLimit(1)
                        Text(verbatim: ExtensionVersion.displayString(record.version))
                            .font(.caption)
                            .monospaced()
                            .foregroundStyle(palette.secondaryText)
                        ManifestVersionBadge(version: record.manifestVersion)
                        if record.isEnabledGlobally {
                            SemanticStatusBadge(
                                title: L10n.text("全局扩展"),
                                systemImage: "globe",
                                tone: .positive
                            )
                        }
                    }

                    Text(scopeSummary(for: record))
                        .font(.caption)
                        .foregroundStyle(palette.secondaryText)
                        .lineLimit(2)
                }

                Spacer(minLength: 12)

                HStack(spacing: 12) {
                    HStack(spacing: 6) {
                        Text("全局启用")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(palette.secondaryText)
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

                    Button(role: .destructive) {
                        pendingRemoval = record
                    } label: {
                        Label("卸载", systemImage: "trash")
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(.red)
                    .help("卸载扩展（将从所有环境移除）")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            if isUserscripts, let status = model.userscriptsDirectoryStatus {
                Rectangle()
                    .fill(palette.borderColor)
                    .frame(height: 1)
                UserscriptsExtensionAccessoryView(model: model, status: status)
            }
        }
        .background(RoundedRectangle(cornerRadius: 10).fill(palette.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(palette.borderColor, lineWidth: 1))
    }

    private func scopeSummary(for record: SafarierExtensionRecord) -> String {
        if record.isEnabledGlobally {
            let disabledNames = model.profiles
                .filter { record.disabledProfileIDs.contains($0.id) }
                .map(\.name)
            if disabledNames.isEmpty {
                return L10n.text("全局默认启用 · 全部环境生效")
            }
            return L10n.text("全局默认启用 · 已在 %@ 单独禁用", formattedProfileNameList(disabledNames))
        }
        let enabledNames = model.profiles
            .filter { record.enabledProfileIDs.contains($0.id) }
            .map(\.name)
        if enabledNames.isEmpty {
            return L10n.text("暂未在任何环境启用")
        }
        return L10n.text("仅单独启用：%@", formattedProfileNameList(enabledNames))
    }

    private func formattedProfileNameList(_ names: [String]) -> String {
        let separator = L10n.text("、")
        if names.count <= 2 {
            return names.joined(separator: separator)
        }
        let prefix = names.prefix(2).joined(separator: separator)
        return L10n.text("%@ 等 %lld 个环境", prefix, names.count)
    }
}
