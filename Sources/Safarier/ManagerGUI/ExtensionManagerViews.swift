import SwiftUI
import SafarierCore

/// 共享的内联搜索输入框，100% 消费外观色板令牌，供已安装扩展、本机发现与 Userscripts 面板统一复用。
struct InlineSearchField: View {
    let placeholder: String
    @Binding var text: String

    @Environment(\.managerAppearancePalette) private var palette

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.tertiaryText)
            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .font(.caption)
                .foregroundStyle(palette.primaryText)
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.tertiaryText)
                }
                .buttonStyle(.plain)
                .help("清除搜索")
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 26)
        .background(RoundedRectangle(cornerRadius: 7).fill(palette.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(palette.borderColor, lineWidth: 0.75))
    }
}

/// 共享的胶囊筛选按钮，支持可选计数徽标，100% 消费外观色板令牌。
struct FilterPillButton: View {
    let title: String
    let systemImage: String
    let count: Int?
    let isSelected: Bool
    let action: () -> Void

    @Environment(\.managerAppearancePalette) private var palette

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 10.5, weight: .medium))
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
                if let count {
                    Text(verbatim: "\(count)")
                        .font(.system(size: 10.5))
                        .monospacedDigit()
                        .opacity(isSelected ? 0.85 : 0.65)
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 26)
            .foregroundStyle(isSelected ? palette.accentForeground : palette.secondaryText)
            .background(Capsule().fill(isSelected ? palette.accentColor : palette.cardBackground))
            .overlay(Capsule().strokeBorder(isSelected ? palette.accentColor : palette.borderColor, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// 共享的扩展卸载二次确认弹窗，供环境详情页、已安装工作台与发现页复用。
struct ExtensionRemovalConfirmationModifier: ViewModifier {
    @Binding var pendingRemoval: SafarierExtensionRecord?
    @ObservedObject var model: ManagerModel

    func body(content: Content) -> some View {
        content.confirmationDialog(
            pendingRemoval.map { L10n.text("卸载扩展「%@」？", $0.name) } ?? "",
            isPresented: Binding(
                get: { pendingRemoval != nil },
                set: { if !$0 { pendingRemoval = nil } }
            ),
            presenting: pendingRemoval
        ) { record in
            Button("卸载扩展", role: .destructive) {
                model.removeExtension(record)
            }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("卸载会从本地删除此扩展，并同时从所有环境中移除。如果只想在当前环境停用，关闭开关即可。")
        }
    }
}

extension View {
    func extensionRemovalConfirmation(
        _ pendingRemoval: Binding<SafarierExtensionRecord?>,
        model: ManagerModel
    ) -> some View {
        modifier(ExtensionRemovalConfirmationModifier(pendingRemoval: pendingRemoval, model: model))
    }
}

/// 静态兼容性体检徽章（同时供环境详情页与扩展工作台复用，100% 消费外观色板）。
struct ExtensionCompatibilityBadge: View {
    let report: WebExtensionCompatibilityReport
    var compact: Bool = false

    private var title: String {
        switch report.level {
        case .full:
            return compact ? L10n.text("兼容") : L10n.text("完全兼容")
        case .partial:
            return L10n.text("部分受限")
        case .unsupported:
            return L10n.text("核心受限")
        }
    }

    private var systemImage: String {
        switch report.level {
        case .full: return "checkmark.seal.fill"
        case .partial: return "exclamationmark.triangle.fill"
        case .unsupported: return "xmark.octagon.fill"
        }
    }

    private var helpText: String {
        if !report.warnings.isEmpty {
            return report.warnings.joined(separator: "\n")
        }
        switch report.level {
        case .full:
            return L10n.text("静态体检通过：仅使用当前内核完整支持的 WebExtension 标准能力。")
        case .partial:
            return L10n.text("包含部分当前内核暂不支持的 Chrome 专属能力，核心功能仍可能降级运行。")
        case .unsupported:
            return L10n.text("核心功能强依赖当前内核未实现的专属 API 或外部原生宿主。")
        }
    }

    var body: some View {
        Group {
            switch report.level {
            case .full:
                SemanticStatusBadge(title: title, systemImage: systemImage, tone: .positive)
            case .partial:
                SemanticStatusBadge(title: title, systemImage: systemImage, tone: .warning)
            case .unsupported:
                SemanticStatusBadge(title: title, systemImage: systemImage, tone: .danger)
            }
        }
        .help(helpText)
    }
}

/// 环境详情页「扩展 (N)」分页视图（原生 `Form` `Section` 风格）：顶部精炼摘要 + 全局/单环境分组 + 防误删「详情」直达 + 无嵌套滚动 Userscripts 精控台。
struct ProfileExtensionsSection: View {
    @ObservedObject var model: ManagerModel
    let profile: Profile

    @Environment(\.managerAppearancePalette) private var palette
    @State private var pendingRemoval: SafarierExtensionRecord?

    private var globalExtensions: [SafarierExtensionRecord] {
        model.extensions.filter(\.isEnabledGlobally)
    }

    private var localExtensions: [SafarierExtensionRecord] {
        model.extensions.filter { !$0.isEnabledGlobally }
    }

    private var effectiveCount: Int {
        model.effectiveExtensionCount(for: profile.id)
    }

    var body: some View {
        Group {
            overviewSection

            if model.extensions.isEmpty {
                Section {
                    emptyStateView
                }
            } else {
                globalExtensionsSection
                localExtensionsSection
            }
        }
        .extensionRemovalConfirmation($pendingRemoval, model: model)
    }

    // MARK: - 顶部精炼摘要

    private var overviewSection: some View {
        let isRunning = model.runState(profile.id) == .running
        let isUserscriptsEnabledInProfile = model.extensions.contains {
            UserscriptsNativeHost.isUserscriptsExtensionName($0.name)
                && model.isExtensionEnabled($0, for: profile.id)
        }
        let showUserscriptsSummary = isUserscriptsEnabledInProfile && model.hasLoadedUserscriptsState
        let usMode = model.userscriptsProfileMode(for: profile.id)
        let usEffective = model.effectiveUserscriptsCount(for: profile.id)

        let infoBlock = HStack(spacing: 12) {
            Image(systemName: "puzzlepiece.extension.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(palette.accentColor)
                .frame(width: 32, height: 32)
                .background(RoundedRectangle(cornerRadius: 8).fill(palette.accentSoftBackground))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.text("当前环境生效 %lld 个扩展", effectiveCount))
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(palette.primaryText)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(L10n.text("共安装 %lld 个扩展（其中 %lld 个全局默认启用）", model.extensions.count, globalExtensions.count))
                        .font(.caption)
                        .foregroundStyle(palette.secondaryText)
                        .lineLimit(1)
                    if showUserscriptsSummary {
                        Text(verbatim: "·")
                            .font(.caption)
                            .foregroundStyle(palette.tertiaryText)
                        Text(usMode == .allowlistOnly ? L10n.text("精选白名单") : L10n.text("继承全局"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(palette.secondaryText)
                            .lineLimit(1)
                            .fixedSize()
                        if !model.userscriptsList.isEmpty {
                            Text(verbatim: "\(usEffective)/\(model.userscriptsList.count)")
                                .font(.caption2.weight(.semibold))
                                .monospacedDigit()
                                .foregroundStyle(usEffective > 0 ? palette.positiveBadgeText : palette.secondaryText)
                                .fixedSize()
                        }
                    }
                }
            }
        }

        let actionButtons = HStack(spacing: 8) {
            Button {
                model.openExtensionsWorkspace(tab: .discover)
            } label: {
                Label("发现本机扩展", systemImage: "magnifyingglass")
                    .lineLimit(1)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .fixedSize()

            Button {
                model.openExtensionsWorkspace(tab: .installed)
            } label: {
                Label("扩展中心", systemImage: "puzzlepiece.extension")
                    .lineLimit(1)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize()
        }

        return Section {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    infoBlock
                    Spacer(minLength: 8)
                    actionButtons
                }

                VStack(alignment: .leading, spacing: 10) {
                    infoBlock
                    actionButtons
                }
            }
            .padding(.vertical, 2)
        } footer: {
            if isRunning {
                Label("环境运行中修改扩展或脚本开关后，运行中窗口将实时热生效。", systemImage: "bolt.circle")
                    .font(.caption)
                    .foregroundStyle(palette.secondaryText)
            }
        }
    }

    // MARK: - 分组 1：全局默认扩展

    private var globalExtensionsSection: some View {
        Section {
            if globalExtensions.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "globe")
                        .foregroundStyle(palette.tertiaryText)
                    Text("还没有设为全局启用的扩展，可在「扩展中心」中开启全局启用。")
                        .font(.caption)
                        .foregroundStyle(palette.secondaryText)
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 4)
            } else {
                ForEach(globalExtensions) { record in
                    profileExtensionEntry(record, isGlobalSection: true)
                }
            }
        } header: {
            HStack(spacing: 6) {
                Text("全局默认扩展")
                Spacer()
                countBadge(globalExtensions.count)
            }
        } footer: {
            Text("在此关闭仅针对当前环境单独禁用，不影响其他环境")
                .font(.caption)
                .foregroundStyle(palette.secondaryText)
        }
    }

    // MARK: - 分组 2：按环境单独启用

    private var localExtensionsSection: some View {
        Section {
            if localExtensions.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle")
                        .foregroundStyle(palette.tertiaryText)
                    Text("当前所有已安装扩展均已设为全局扩展。")
                        .font(.caption)
                        .foregroundStyle(palette.secondaryText)
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 4)
            } else {
                ForEach(localExtensions) { record in
                    profileExtensionEntry(record, isGlobalSection: false)
                }
            }

            importFooterRow
        } header: {
            HStack(spacing: 6) {
                Text("按环境单独启用")
                Spacer()
                countBadge(localExtensions.count)
            }
        } footer: {
            Text("支持直接导入 /Applications/*.app、.appex、.zip、.xpi、.crx 或解包扩展目录；未设为全局的扩展按环境独立开关。")
                .font(.caption)
                .foregroundStyle(palette.secondaryText)
        }
    }

    @ViewBuilder
    private func profileExtensionEntry(_ record: SafarierExtensionRecord, isGlobalSection: Bool) -> some View {
        let isEnabledInProfile = model.isExtensionEnabled(record, for: profile.id)
        let isUserscripts = UserscriptsNativeHost.isUserscriptsExtensionName(record.name)
        let scopeState = model.extensionScopeState(record, for: profile.id)

        VStack(alignment: .leading, spacing: 10) {
            ProfileExtensionRow(
                record: record,
                resourceRoot: model.workspace.extensionResourceDirectory(for: record),
                scopeState: scopeState,
                isEnabled: Binding(
                    get: { model.isExtensionEnabled(record, for: profile.id) },
                    set: { model.setExtension(record, enabled: $0, for: profile.id) }
                ),
                onRestoreGlobal: isGlobalSection ? { model.setExtension(record, enabled: true, for: profile.id) } : nil,
                onInspect: { model.openExtensionsWorkspace(tab: .installed, selecting: record.id) },
                onRemove: { pendingRemoval = record }
            )

            if isUserscripts && isEnabledInProfile {
                ProfileUserscriptsSection(model: model, profileID: profile.id)
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: - 共用子视图

    private func countBadge(_ count: Int) -> some View {
        Text(verbatim: "\(count)")
            .font(.caption2.weight(.semibold))
            .monospacedDigit()
            .padding(.horizontal, 7)
            .padding(.vertical, 1.5)
            .foregroundStyle(palette.secondaryText)
            .background(Capsule().fill(palette.cardSecondaryBackground))
            .overlay(Capsule().strokeBorder(palette.borderColor, lineWidth: 0.75))
    }

    private var emptyStateView: some View {
        VStack(spacing: 10) {
            Image(systemName: "puzzlepiece.extension")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(palette.secondaryText)
                .frame(width: 36, height: 36)
                .background(RoundedRectangle(cornerRadius: 9).fill(palette.cardSecondaryBackground))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(palette.borderColor, lineWidth: 0.75))
                .accessibilityHidden(true)

            VStack(spacing: 3) {
                Text("还没有已安装扩展")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(palette.primaryText)
                Text("可前往「发现本机扩展」一键导入 Safari / Chrome / Edge / Arc / Brave / Vivaldi / Opera 扩展，或手动导入 .app、.appex、.zip、.xpi、.crx 或目录。")
                    .font(.caption)
                    .foregroundStyle(palette.secondaryText)
                    .multilineTextAlignment(.center)
            }

            HStack(spacing: 8) {
                Button {
                    model.openExtensionsWorkspace(tab: .discover)
                } label: {
                    Label("从本机发现导入", systemImage: "magnifyingglass")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button {
                    ExtensionImportPanel.present { url in
                        Task { await model.importExtension(from: url, enableFor: profile.id) }
                    }
                } label: {
                    Label("导入扩展…", systemImage: "plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(model.isImportingExtension)
            }
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
    }

    private var importFooterRow: some View {
        HStack(spacing: 10) {
            Button {
                ExtensionImportPanel.present { url in
                    Task { await model.importExtension(from: url, enableFor: profile.id) }
                }
            } label: {
                HStack(spacing: 5) {
                    if model.isImportingExtension {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "plus")
                    }
                    Text("导入扩展到此环境…")
                }
                .font(.callout.weight(.medium))
                .foregroundStyle(palette.accentColor)
            }
            .buttonStyle(.plain)
            .disabled(model.isImportingExtension)
            Spacer(minLength: 8)
            Text("导入后自动为当前环境启用")
                .font(.caption)
                .foregroundStyle(palette.tertiaryText)
        }
        .padding(.vertical, 2)
    }
}

/// 原生分组行风格的单环境扩展条目：两层清爽排版 + 防误删「详情」直达扩展中心，卸载收纳进右键菜单。
private struct ProfileExtensionRow: View {
    let record: SafarierExtensionRecord
    let resourceRoot: URL
    let scopeState: ExtensionProfileScopeState
    let isEnabled: Binding<Bool>
    let onRestoreGlobal: (() -> Void)?
    let onInspect: () -> Void
    let onRemove: () -> Void

    @Environment(\.managerAppearancePalette) private var palette

    private var versionText: String {
        ExtensionVersion.displayString(record.version)
    }

    private var scopeSubtitle: String {
        switch scopeState {
        case .globalInherited:
            return L10n.text("继承全局默认启用")
        case .globalDisabledForProfile:
            return L10n.text("已在本环境单独禁用（全局仍开启）")
        case .profileEnabled:
            return L10n.text("仅本环境单独启用")
        case .disabled:
            return L10n.text("当前环境未启用")
        }
    }

    private var toggleHelpText: String {
        switch scopeState {
        case .globalInherited:
            return L10n.text("仅在当前环境单独禁用此全局扩展")
        case .globalDisabledForProfile:
            return L10n.text("在当前环境恢复继承全局启用")
        case .profileEnabled:
            return L10n.text("在当前环境停用此扩展")
        case .disabled:
            return L10n.text("在当前环境启用此扩展")
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            ExtensionThumbnailView(
                recordID: record.id,
                resourceRoot: resourceRoot,
                version: record.revision ?? record.version,
                isActive: isEnabled.wrappedValue,
                size: 30
            )

            VStack(alignment: .leading, spacing: 2.5) {
                HStack(spacing: 6) {
                    Text(record.name)
                        .font(.body.weight(.medium))
                        .foregroundStyle(palette.primaryText)
                        .lineLimit(1)
                    Text(verbatim: versionText)
                        .font(.caption)
                        .monospaced()
                        .foregroundStyle(palette.secondaryText)
                        .fixedSize()
                    ManifestVersionBadge(record: record)
                        .fixedSize()
                    if let compatibility = record.compatibility {
                        ExtensionCompatibilityBadge(report: compatibility, compact: true)
                            .fixedSize()
                    }
                }

                Text(scopeSubtitle)
                    .font(.caption)
                    .foregroundStyle(scopeState == .globalDisabledForProfile ? palette.warningBadgeText : palette.secondaryText)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if scopeState == .globalDisabledForProfile, let onRestoreGlobal {
                Button("恢复全局") {
                    onRestoreGlobal()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("移除当前环境的禁用覆盖，恢复继承全局默认启用")
            }

            Toggle("启用扩展", isOn: isEnabled)
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
                .fixedSize()
                .help(toggleHelpText)
                .accessibilityLabel(Text(L10n.text("在当前环境启用扩展「%@」", record.name)))

            Button("详情") {
                onInspect()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("在扩展中心查看详情、权限与按分组批量配置")
        }
        .contextMenu {
            switch scopeState {
            case .globalDisabledForProfile:
                if let onRestoreGlobal {
                    Button("恢复全局") { onRestoreGlobal() }
                }
            case .globalInherited, .profileEnabled:
                Button("在当前环境停用") { isEnabled.wrappedValue = false }
            case .disabled:
                Button("在当前环境启用") { isEnabled.wrappedValue = true }
            }
            Button("在扩展中心查看详情") { onInspect() }
            Divider()
            Button("卸载扩展…", role: .destructive) { onRemove() }
        }
    }
}

/// Manifest V2 / V3 胶囊标签（统一复用 Core `SafarierExtensionRecord.manifestVersionLabel` / `formatManifestVersion`，100% 消费色板令牌）。
struct ManifestVersionBadge: View {
    let version: Double
    private let labelText: String

    @Environment(\.managerAppearancePalette) private var palette

    init(version: Double) {
        self.version = version
        self.labelText = "MV\(SafarierExtensionRecord.formatManifestVersion(version))"
    }

    init(record: SafarierExtensionRecord) {
        self.version = record.manifestVersion
        self.labelText = record.manifestVersionLabel
    }

    private var isMV3OrNewer: Bool {
        Int(version.rounded()) >= 3
    }

    var body: some View {
        Text(verbatim: labelText)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .foregroundStyle(isMV3OrNewer ? palette.persistentPillText : palette.ephemeralPillText)
            .background(Capsule().fill(isMV3OrNewer ? palette.persistentPillBackground : palette.ephemeralPillBackground))
    }
}
