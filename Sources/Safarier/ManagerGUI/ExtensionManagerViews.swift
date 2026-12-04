import SwiftUI
import SafarierCore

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

/// 环境详情页「扩展 (N)」分页视图：区分「全局扩展」与「本环境单独扩展」，支持单环境覆盖禁用/恢复全局与快捷跳转工作台。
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

    // MARK: - 顶部概览与快捷入口

    private var overviewSection: some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: "puzzlepiece.extension.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(palette.accentColor)
                    .frame(width: 32, height: 32)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(palette.accentColor.opacity(0.14))
                    )
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.text("当前环境生效 %lld 个扩展", effectiveCount))
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(palette.primaryText)
                    Text(L10n.text("共安装 %lld 个扩展（其中 %lld 个全局默认启用）", model.extensions.count, globalExtensions.count))
                        .font(.caption)
                        .foregroundStyle(palette.secondaryText)
                }

                Spacer(minLength: 8)

                HStack(spacing: 8) {
                    Button {
                        model.openExtensionsWorkspace(tab: .discover)
                    } label: {
                        Label("从本机发现导入", systemImage: "magnifyingglass")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Button {
                        model.openExtensionsWorkspace(tab: .installed)
                    } label: {
                        Label("管理全局扩展", systemImage: "puzzlepiece.extension")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(.vertical, 2)
        } footer: {
            if model.runState(profile.id) == .running {
                Label("环境运行中修改扩展后，重新启动该环境或在浏览窗口菜单中立即生效。", systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(palette.secondaryText)
            }
        }
    }

    // MARK: - 分组 1：全局扩展

    private var globalExtensionsSection: some View {
        Section {
            if globalExtensions.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "globe")
                        .foregroundStyle(palette.tertiaryText)
                    Text("还没有设为全局启用的扩展，可在「扩展工作台」中开启全局启用。")
                        .font(.caption)
                        .foregroundStyle(palette.secondaryText)
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 4)
            } else {
                ForEach(globalExtensions) { record in
                    ProfileExtensionRow(
                        record: record,
                        resourceRoot: model.workspace.extensionResourceURL(for: record.id),
                        scopeState: model.extensionScopeState(record, for: profile.id),
                        isEnabled: Binding(
                            get: { model.isExtensionEnabled(record, for: profile.id) },
                            set: { model.setExtension(record, enabled: $0, for: profile.id) }
                        ),
                        onRestoreGlobal: { model.setExtension(record, enabled: true, for: profile.id) },
                        onRemove: { pendingRemoval = record }
                    )
                }
            }
        } header: {
            HStack(spacing: 6) {
                Text("全局扩展")
                Spacer()
                countBadge(globalExtensions.count)
            }
        } footer: {
            Text("全局扩展默认在全部环境自动启用；在此处关闭开关仅针对当前环境单独禁用，不会影响其他环境。")
                .font(.caption)
                .foregroundStyle(palette.secondaryText)
        }
    }

    // MARK: - 分组 2：本环境单独扩展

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
                    ProfileExtensionRow(
                        record: record,
                        resourceRoot: model.workspace.extensionResourceURL(for: record.id),
                        scopeState: model.extensionScopeState(record, for: profile.id),
                        isEnabled: Binding(
                            get: { model.isExtensionEnabled(record, for: profile.id) },
                            set: { model.setExtension(record, enabled: $0, for: profile.id) }
                        ),
                        onRestoreGlobal: nil,
                        onRemove: { pendingRemoval = record }
                    )
                }
            }

            importFooterRow
        } header: {
            HStack(spacing: 6) {
                Text("本环境单独扩展")
                Spacer()
                countBadge(localExtensions.count)
            }
        } footer: {
            Text("支持直接导入 /Applications/*.app、.appex、.zip、.crx 或解包扩展目录；未设为全局的扩展按环境独立开关。")
                .font(.caption)
                .foregroundStyle(palette.secondaryText)
        }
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
                Text("可前往「发现本机扩展」一键导入 Safari / Chrome / Edge / Arc / Brave 扩展，或手动导入 .app、.appex、.zip、.crx 或目录。")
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
                        model.importExtension(from: url, enableFor: profile.id)
                    }
                } label: {
                    Label("导入扩展…", systemImage: "plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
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
                    model.importExtension(from: url, enableFor: profile.id)
                }
            } label: {
                Label("导入扩展…", systemImage: "plus")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(palette.accentColor)
            }
            .buttonStyle(.plain)
            Spacer(minLength: 8)
            Text("导入后自动为当前环境启用")
                .font(.caption)
                .foregroundStyle(palette.tertiaryText)
        }
        .padding(.vertical, 2)
    }
}

/// 单个环境详情页中统一的扩展行视图（同时兼容全局扩展继承/覆盖与本环境单独扩展）。
private struct ProfileExtensionRow: View {
    let record: SafarierExtensionRecord
    let resourceRoot: URL
    let scopeState: ExtensionProfileScopeState
    let isEnabled: Binding<Bool>
    let onRestoreGlobal: (() -> Void)?
    let onRemove: () -> Void

    @Environment(\.managerAppearancePalette) private var palette
    @State private var isRemoveHovered = false

    private var isOverriddenOff: Bool {
        scopeState == .globalDisabledForProfile
    }

    private var versionText: String {
        ExtensionVersion.displayString(record.version)
    }

    private var toggleHelpText: String {
        if record.isEnabledGlobally {
            return isEnabled.wrappedValue
                ? L10n.text("仅在当前环境单独禁用此全局扩展")
                : L10n.text("在当前环境恢复继承全局启用")
        }
        return isEnabled.wrappedValue
            ? L10n.text("在当前环境停用此扩展")
            : L10n.text("在当前环境启用此扩展")
    }

    var body: some View {
        HStack(spacing: 10) {
            ExtensionThumbnailView(
                recordID: record.id,
                resourceRoot: resourceRoot,
                version: record.version,
                isActive: isEnabled.wrappedValue,
                size: 28
            )

            VStack(alignment: .leading, spacing: record.isEnabledGlobally ? 3 : 2) {
                HStack(spacing: 6) {
                    Text(record.name)
                        .font(.body.weight(.medium))
                        .foregroundStyle(palette.primaryText)
                        .lineLimit(1)
                    if record.isEnabledGlobally {
                        Text(verbatim: versionText)
                            .font(.caption)
                            .monospaced()
                            .foregroundStyle(palette.secondaryText)
                    }
                    ManifestVersionBadge(version: record.manifestVersion)
                }

                if record.isEnabledGlobally {
                    SemanticStatusBadge(
                        title: isOverriddenOff ? L10n.text("已在本环境单独禁用全局") : L10n.text("继承全局默认"),
                        systemImage: isOverriddenOff ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                        tone: isOverriddenOff ? .warning : .positive
                    )
                } else {
                    Text(verbatim: versionText)
                        .font(.caption)
                        .monospaced()
                        .foregroundStyle(palette.secondaryText)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            if isOverriddenOff, let onRestoreGlobal {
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

            Button(role: .destructive) { onRemove() } label: {
                Label("卸载扩展", systemImage: "trash")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isRemoveHovered ? .red : palette.secondaryText)
                    .frame(width: 24, height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 5)
                            .fill(isRemoveHovered ? Color.red.opacity(0.12) : .clear)
                    )
                    .contentShape(Rectangle())
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help("卸载扩展（将从所有环境移除）")
            .onHover { isRemoveHovered = $0 }
        }
        .padding(.vertical, 2)
        .contextMenu {
            if record.isEnabledGlobally {
                if isOverriddenOff, let onRestoreGlobal {
                    Button("恢复全局") { onRestoreGlobal() }
                } else {
                    Button("在当前环境停用") { isEnabled.wrappedValue = false }
                }
            } else {
                Button(isEnabled.wrappedValue ? L10n.text("在当前环境停用") : L10n.text("在当前环境启用")) {
                    isEnabled.wrappedValue.toggle()
                }
            }
            Divider()
            Button("卸载扩展…", role: .destructive) { onRemove() }
        }
    }
}

/// Manifest V2 / V3 胶囊标签（同时供环境详情页与扩展工作台复用）。
struct ManifestVersionBadge: View {
    let version: Double

    private var label: String {
        if version.rounded() == version {
            return "MV\(Int(version))"
        }
        return "MV\(version)"
    }

    private var color: Color {
        Int(version.rounded()) >= 3 ? .blue : .orange
    }

    var body: some View {
        Text(verbatim: label)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .foregroundStyle(color)
            .background(Capsule().fill(color.opacity(0.14)))
    }
}
