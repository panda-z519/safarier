import SwiftUI
import SafarierCore

/// 扩展中心右栏常驻详情检查器（Inspector）：承接扩展身份卡、原地升级、兼容性体检、权限摘要、Userscripts 全局脚本目录、按 `ProfileGroup` 分组批量勾选与安全卸载。
struct InstalledExtensionDetailDrawer: View {
    @ObservedObject var model: ManagerModel
    let record: SafarierExtensionRecord
    var upgradable: DiscoveredLocalExtension? = nil
    var onRemove: (() -> Void)? = nil

    @Environment(\.managerAppearancePalette) private var palette
    @State private var loadedManifest: WebExtensionManifest?

    private var effectiveDescription: String? {
        if let desc = record.descriptionText, !desc.isEmpty { return desc }
        if let desc = loadedManifest?.description, !desc.isEmpty { return desc }
        return nil
    }

    private var effectiveRequiresNativeHost: Bool {
        record.requiresNativeHost ?? loadedManifest?.requiresNativeHost ?? false
    }

    private var manifestTaskKey: String {
        "\(record.id.uuidString):\(record.revision ?? record.version)"
    }

    var body: some View {
        let isUserscripts = UserscriptsNativeHost.isBuiltInUserscriptsHostExtension(
            logicalID: record.logicalID,
            name: record.name
        )
        VStack(alignment: .leading, spacing: 14) {
            identityAndActionsCard
            compatibilityAndPermissionsSection
            if isUserscripts, let status = model.userscriptsDirectoryStatus {
                VStack(spacing: 0) {
                    UserscriptsExtensionAccessoryView(model: model, status: status)
                }
                .background(RoundedRectangle(cornerRadius: 12).fill(palette.cardBackground))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(palette.borderColor, lineWidth: 1))
            }
            groupedProfilesSection
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .task(id: manifestTaskKey) {
            loadedManifest = nil
            let dir = model.workspace.extensionResourceDirectory(for: record)
            let manifest = await Task.detached(priority: .utility) {
                try? WebExtensionManifest.load(from: dir)
            }.value
            guard !Task.isCancelled else { return }
            loadedManifest = manifest
        }
    }

    private var identityAndActionsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                ExtensionThumbnailView(
                    recordID: record.id,
                    resourceRoot: model.workspace.extensionResourceDirectory(for: record),
                    version: record.revision ?? record.version,
                    isActive: record.isEnabledGlobally || !record.enabledProfileIDs.isEmpty,
                    size: 42
                )

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(record.name)
                            .font(.system(size: 14.5, weight: .bold))
                            .foregroundStyle(palette.primaryText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        ManifestVersionBadge(record: record)
                            .fixedSize()
                        Text(verbatim: ExtensionVersion.displayString(record.version))
                            .font(.caption)
                            .monospaced()
                            .foregroundStyle(palette.secondaryText)
                            .lineLimit(1)
                            .fixedSize()
                        if let sourceKind = record.sourceKind, sourceKind.hasPrefix("beta-market:") {
                            Text("外接兼容")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(palette.accentColor)
                                .lineLimit(1)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(palette.accentColor.opacity(0.14)))
                                .fixedSize()
                        }
                    }

                    if let description = effectiveDescription {
                        Text(description)
                            .font(.caption)
                            .foregroundStyle(palette.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            }

            if let pendingExpansion = model.pendingPermissionExpansion(for: record) {
                let addedItems = pendingExpansion.evaluation.addedSummary.permissions + pendingExpansion.evaluation.addedSummary.hosts
                let infoBlock = HStack(alignment: .center, spacing: 10) {
                    Image(systemName: "exclamationmark.shield.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.warningBadgeText)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("扩展权限已变更，重新确认后生效")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.warningBadgeText)
                            .fixedSize(horizontal: false, vertical: true)
                        if !addedItems.isEmpty {
                            Text(L10n.text("新增权限：%@", addedItems.joined(separator: L10n.text("、"))))
                                .font(.caption2)
                                .foregroundStyle(palette.secondaryText)
                                .lineLimit(2)
                        }
                    }
                }
                let actionButton = Button("重新确认权限") {
                    model.reconfirmExtensionPermissions(
                        for: record,
                        scope: pendingExpansion.scope,
                        targetProfile: pendingExpansion.profile
                    )
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .fixedSize()

                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: 10) {
                        infoBlock
                        Spacer(minLength: 6)
                        actionButton
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        infoBlock
                        actionButton
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 9).fill(palette.warningBadgeBackground))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(palette.warningBadgeBorder, lineWidth: 1))
            }

            if let upgradable {
                let isUpgrading = model.importingExtensionIDs.contains(upgradable.id)
                let infoBlock = HStack(spacing: 10) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.warningBadgeText)
                    Text(L10n.text("本机发现新版本 %@", ExtensionVersion.displayString(upgradable.version)))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(palette.warningBadgeText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                let upgradeButton = Button {
                    Task { await model.importDiscoveredExtension(upgradable) }
                } label: {
                    HStack(spacing: 4) {
                        if isUpgrading {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.up.circle")
                        }
                        Text("一键原地升级")
                            .lineLimit(1)
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .fixedSize()
                .disabled(isUpgrading)

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        infoBlock
                        Spacer(minLength: 6)
                        upgradeButton
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        infoBlock
                        upgradeButton
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 9).fill(palette.warningBadgeBackground))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(palette.warningBadgeBorder, lineWidth: 0.75))
            }

            let finderButton = Button {
                model.revealExtensionInFinder(record)
            } label: {
                Label("在 Finder 中显示", systemImage: "folder")
                    .lineLimit(1)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize()

            let reinstallButton = Button {
                ExtensionImportPanel.present(
                    title: L10n.text("重新安装扩展「%@」", record.name),
                    message: L10n.text("选择相同或更新版本的扩展包以覆盖修复，现有环境启用范围保持不变。"),
                    prompt: L10n.text("覆盖安装")
                ) { url in
                    Task { await model.reinstallExtension(record, from: url) }
                }
            } label: {
                Label("覆盖修复…", systemImage: "arrow.triangle.2.circlepath")
                    .lineLimit(1)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize()
            .disabled(model.isImportingExtension)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    finderButton
                    reinstallButton
                    Spacer(minLength: 6)
                    if let onRemove {
                        Button(role: .destructive, action: onRemove) {
                            Label("卸载", systemImage: "trash")
                                .lineLimit(1)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize()
                        .tint(palette.dangerBadgeText)
                        .help("卸载扩展（将从所有环境移除）")
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        finderButton
                        reinstallButton
                        Spacer(minLength: 0)
                    }
                    if let onRemove {
                        HStack {
                            Button(role: .destructive, action: onRemove) {
                                Label("卸载", systemImage: "trash")
                                    .lineLimit(1)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .fixedSize()
                            .tint(palette.dangerBadgeText)
                            .help("卸载扩展（将从所有环境移除）")
                            Spacer(minLength: 0)
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(palette.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(palette.borderColor, lineWidth: 1))
    }

    private var compatibilityAndPermissionsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "lock.shield")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(palette.accentColor)
                Text("权限与宿主能力摘要")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.primaryText)
                Spacer(minLength: 0)
            }

            VStack(alignment: .leading, spacing: 8) {
                if effectiveRequiresNativeHost {
                    let builtIn = UserscriptsNativeHost.isBuiltInUserscriptsHostExtension(
                        logicalID: record.logicalID,
                        name: record.name
                    )
                    SemanticStatusBadge(
                        title: builtIn
                            ? L10n.text("已内置 Userscripts 原生宿主")
                            : L10n.text("声明需外部原生宿主（nativeMessaging）"),
                        systemImage: builtIn ? "checkmark.shield.fill" : "exclamationmark.shield.fill",
                        tone: builtIn ? .positive : .warning
                    )
                }

                if let manifest = loadedManifest {
                    let pendingExpansion = model.pendingPermissionExpansion(for: record)
                    let addedPermissionSet = Set(pendingExpansion?.evaluation.addedSummary.permissions ?? [])
                    let addedHostSet = Set(pendingExpansion?.evaluation.addedSummary.hosts ?? [])
                    let allPermissions = manifest.permissions + manifest.optionalPermissions
                    if !allPermissions.isEmpty || !manifest.hostPermissions.isEmpty {
                        if effectiveRequiresNativeHost {
                            Rectangle()
                                .fill(palette.borderColor)
                                .frame(height: 0.75)
                        }

                        if !allPermissions.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("声明权限")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(palette.secondaryText)
                                chipWrap(allPermissions, warningItems: addedPermissionSet)
                            }
                        }
                        if !manifest.hostPermissions.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("站点访问权限")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(palette.secondaryText)
                                chipWrap(manifest.hostPermissions, warningItems: addedHostSet)
                            }
                        }
                    } else if !effectiveRequiresNativeHost {
                        Text("未声明额外扩展权限。")
                            .font(.caption2)
                            .foregroundStyle(palette.tertiaryText)
                    }
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(palette.cardBackground))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.borderColor, lineWidth: 0.75))
        }
    }

    private func chipWrap(_ items: [String], warningItems: Set<String> = []) -> some View {
        var seen = Set<String>()
        let uniqueItems = items.filter { seen.insert($0).inserted }
        return FlowChipLayout(horizontalSpacing: 6, verticalSpacing: 5) {
            ForEach(uniqueItems, id: \.self) { item in
                let isWarning = warningItems.contains(item)
                Text(verbatim: item)
                    .font(.caption2)
                    .monospaced()
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .foregroundStyle(isWarning ? palette.warningBadgeText : palette.secondaryText)
                    .background(
                        RoundedRectangle(cornerRadius: 5)
                            .fill(isWarning ? palette.warningBadgeBackground : palette.cardSecondaryBackground)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5)
                            .strokeBorder(isWarning ? palette.warningBadgeBorder : palette.borderColor, lineWidth: 0.75)
                    )
                    .help(isWarning ? L10n.text("新增待确认权限：%@", item) : item)
            }
        }
    }

    private var groupedProfilesSection: some View {
        let latest = model.extensions.first(where: { $0.id == record.id }) ?? record
        let groups: [(id: String, name: String, color: ProfileGroupColor?, profiles: [Profile])] = {
            var rows: [(id: String, name: String, color: ProfileGroupColor?, profiles: [Profile])] = []
            for group in model.profileGroups {
                let members = model.profiles(inGroup: group.id)
                if !members.isEmpty {
                    rows.append((group.id.uuidString, group.name, group.color, members))
                }
            }
            let ungrouped = model.profiles(inGroup: nil)
            if !ungrouped.isEmpty {
                rows.append((ManagerModel.ungroupedCollapseKey, L10n.text("未分组"), nil, ungrouped))
            }
            return rows
        }()

        let headerTitle = HStack(spacing: 8) {
            Image(systemName: "rectangle.stack.badge.person.crop")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(palette.accentColor)
            Text("按环境分组批量配置生效范围")
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.primaryText)
                .lineLimit(1)
        }

        let clearOverridesButton = Button {
            model.clearDisabledProfileOverrides(for: latest)
        } label: {
            Label("清除全部单独禁用覆盖", systemImage: "arrow.uturn.backward.circle")
                .lineLimit(1)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .fixedSize()
        .help("恢复所有环境继承此扩展的全局默认启用状态")

        return VStack(alignment: .leading, spacing: 8) {
            if latest.isEnabledGlobally && !latest.disabledProfileIDs.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        headerTitle
                        Spacer(minLength: 8)
                        clearOverridesButton
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        headerTitle
                        clearOverridesButton
                    }
                }
            } else {
                HStack(spacing: 8) {
                    headerTitle
                    Spacer(minLength: 0)
                }
            }

            if model.profiles.isEmpty {
                Text("当前还没有创建浏览器环境。")
                    .font(.caption)
                    .foregroundStyle(palette.secondaryText)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(palette.cardBackground))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.borderColor, lineWidth: 0.75))
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(groups, id: \.id) { group in
                        profileGroupBatchRow(
                            record: latest,
                            name: group.name,
                            color: group.color,
                            profiles: group.profiles
                        )
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(palette.cardBackground))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.borderColor, lineWidth: 0.75))
            }
        }
    }

    private func profileGroupBatchRow(
        record: SafarierExtensionRecord,
        name: String,
        color: ProfileGroupColor?,
        profiles: [Profile]
    ) -> some View {
        let enabledCount = profiles.filter { record.isEnabled(for: $0.id, ignoreGlobal: $0.ignoreGlobalExtensions) }.count
        let eligibleProfiles = profiles.filter { !(record.isEnabledGlobally && $0.ignoreGlobalExtensions) }
        let allEnabled = !eligibleProfiles.isEmpty && enabledCount == eligibleProfiles.count
        let columns = [GridItem(.adaptive(minimum: 140), spacing: 6, alignment: .leading)]

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if let color {
                    Circle()
                        .fill(DisplayText.groupColor(color))
                        .frame(width: 7, height: 7)
                } else {
                    Image(systemName: "tray")
                        .font(.system(size: 10))
                        .foregroundStyle(palette.tertiaryText)
                }
                Text(name)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.primaryText)
                    .lineLimit(1)
                Text(verbatim: "\(enabledCount)/\(profiles.count)")
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(palette.tertiaryText)
                Spacer(minLength: 8)
                Button(allEnabled ? L10n.text("整组取消") : L10n.text("整组全选")) {
                    model.setExtension(record, enabled: !allEnabled, for: eligibleProfiles.map(\.id))
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .fixedSize()
                .disabled(eligibleProfiles.isEmpty)
            }

            LazyVGrid(columns: columns, alignment: .leading, spacing: 6) {
                ForEach(profiles) { profile in
                    let ignoredGlobally = record.isEnabledGlobally && profile.ignoreGlobalExtensions
                    let isOn = record.isEnabled(for: profile.id, ignoreGlobal: profile.ignoreGlobalExtensions)
                    let isGlobalOverrideOff = record.scopeState(for: profile.id, ignoreGlobal: profile.ignoreGlobalExtensions) == .globalDisabledForProfile
                    Button {
                        model.setExtension(record, enabled: !isOn, for: profile.id)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: isOn ? "checkmark.square.fill" : "square")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(
                                    isOn
                                        ? palette.accentColor
                                        : (isGlobalOverrideOff ? palette.warningBadgeText : palette.tertiaryText)
                                )
                            Text(profile.name)
                                .font(.caption)
                                .foregroundStyle(isOn ? palette.primaryText : palette.secondaryText)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                            if isGlobalOverrideOff {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(palette.warningBadgeText)
                                    .help(ignoredGlobally ? L10n.text("该环境已忽略全局扩展") : L10n.text("已在本环境单独禁用全局扩展"))
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(isOn ? palette.accentColor.opacity(0.09) : palette.cardSecondaryBackground.opacity(0.75))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(
                                    isOn
                                        ? palette.accentColor.opacity(0.35)
                                        : (isGlobalOverrideOff ? palette.warningBadgeBorder : palette.borderColor),
                                    lineWidth: 0.75
                                )
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .disabled(ignoredGlobally)
                    .opacity(ignoredGlobally ? 0.65 : 1)
                }
            }
        }
    }
}

/// 原生流式自动换行布局，避免长权限名称在固定等宽网格中被截断。
private struct FlowChipLayout: Layout {
    var horizontalSpacing: CGFloat = 6
    var verticalSpacing: CGFloat = 5

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let finiteMaxWidth = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        let maxWidth = finiteMaxWidth ?? .infinity
        let itemProposal = finiteMaxWidth.map { ProposedViewSize(width: $0, height: nil) } ?? .unspecified
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for subview in subviews {
            let rawSize = subview.sizeThatFits(itemProposal)
            let itemWidth = min(rawSize.width, maxWidth)
            if x > 0 && x + itemWidth > maxWidth {
                x = 0
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            usedWidth = max(usedWidth, x + itemWidth)
            x += itemWidth + horizontalSpacing
            rowHeight = max(rowHeight, rawSize.height)
        }
        return CGSize(width: finiteMaxWidth ?? usedWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let itemProposal = ProposedViewSize(width: bounds.width, height: nil)
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let rawSize = subview.sizeThatFits(itemProposal)
            let itemWidth = min(rawSize.width, bounds.width)
            if x > bounds.minX && x + itemWidth > bounds.maxX {
                x = bounds.minX
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            subview.place(
                at: CGPoint(x: x, y: y),
                proposal: ProposedViewSize(width: itemWidth, height: rawSize.height)
            )
            x += itemWidth + horizontalSpacing
            rowHeight = max(rowHeight, rawSize.height)
        }
    }
}
