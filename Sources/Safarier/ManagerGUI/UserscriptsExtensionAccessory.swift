import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SafarierCore

/// Userscripts 扩展专属附属视图：展示脚本目录状态、打开/更换目录、拖放脚本文件夹关联与可折叠的全局脚本默认开关列表。
struct UserscriptsExtensionAccessoryView: View {
    @ObservedObject var model: ManagerModel
    let status: UserscriptsDirectoryStatus

    @Environment(\.managerAppearancePalette) private var palette
    @State private var isDropTargeted = false
    @State private var isGlobalScriptsExpanded = true
    @State private var searchQuery = ""

    private var needsDirectoryAuthorization: Bool {
        status.needsDirectoryAuthorization || model.isUserscriptsDirectoryAccessDenied
    }

    private var effectiveDisplayURL: URL {
        needsDirectoryAuthorization
            ? (status.suggestedNativeContainerURL ?? status.directoryURL)
            : status.directoryURL
    }

    private var displayPath: String {
        (effectiveDisplayURL.path as NSString).abbreviatingWithTildeInPath
    }

    private func presentDirectoryAuthorizationPanel() {
        ExtensionImportPanel.presentDirectoryPicker(
            title: L10n.text("授权读取 Userscripts 脚本目录"),
            message: L10n.text("已自动定位到你的脚本目录，点击右下角「授权并读取」后即可显示并管理全部脚本开关。"),
            prompt: L10n.text("授权并读取"),
            initialDirectory: status.suggestedNativeContainerURL ?? status.directoryURL,
            canCreateDirectories: false
        ) { chosen in
            model.setUserscriptsSaveLocation(chosen)
        }
    }

    private var filteredScripts: [ParsedUserscriptFile] {
        UserscriptRowHelper.filter(model.userscriptsList, query: searchQuery)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "folder.badge.gearshape")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.accentColor)
                    .padding(.top, 1)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(
                            needsDirectoryAuthorization
                                ? L10n.text("脚本目录受系统隐私保护，未授权读取")
                                : L10n.text("脚本目录 · 已加载 %lld 个脚本", status.scriptCount)
                        )
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(needsDirectoryAuthorization ? palette.warningBadgeText : palette.primaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(verbatim: displayPath)
                        .font(.caption2)
                        .monospaced()
                        .foregroundStyle(palette.tertiaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(effectiveDisplayURL.path)
                }

                Spacer(minLength: 0)
            }

            // 第 1 行：目录操作按钮（适配 Inspector 右栏窄宽及多语言，自动回退两行，零裁切）
            let openFolderButton = Button {
                model.openUserscriptsDirectory()
            } label: {
                Label("打开目录", systemImage: "folder")
                    .lineLimit(1)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize()

            let chooseFolderButton = Button {
                if needsDirectoryAuthorization {
                    presentDirectoryAuthorizationPanel()
                } else {
                    let startURL = status.detectedRestrictedNativeContainer
                        ? (status.suggestedNativeContainerURL ?? status.directoryURL)
                        : status.directoryURL
                    ExtensionImportPanel.presentDirectoryPicker(
                        title: L10n.text("选择 Userscripts 脚本文件夹"),
                        message: L10n.text("已自动定位到默认参考位置。若你在原版 Userscripts 改过路径，可先点「打开原版看目录」，或直接把 Finder 里的脚本文件夹拖进此弹窗后点「选择目录」。"),
                        prompt: L10n.text("选择目录"),
                        initialDirectory: startURL
                    ) { chosen in
                        model.setUserscriptsSaveLocation(chosen)
                    }
                }
            } label: {
                Label(
                    needsDirectoryAuthorization
                        ? L10n.text("授权读取脚本目录…")
                        : (status.scriptCount == 0 ? L10n.text("选择脚本目录…") : L10n.text("更换目录…")),
                    systemImage: needsDirectoryAuthorization ? "lock.open" : "arrow.triangle.branch"
                )
                .lineLimit(1)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .fixedSize()

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    openFolderButton
                    chooseFolderButton
                    if let nativeAppURL = status.nativeAppURL {
                        Button {
                            NSWorkspace.shared.open(nativeAppURL)
                        } label: {
                            Label("打开原版看目录", systemImage: "arrow.up.forward.app")
                                .lineLimit(1)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize()
                        .help("打开原版 Userscripts.app 查看当前脚本保存位置，打开后可直接把文件夹拖到此处关联")
                    }
                    Spacer(minLength: 0)
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        openFolderButton
                        chooseFolderButton
                        Spacer(minLength: 0)
                    }
                    if let nativeAppURL = status.nativeAppURL {
                        Button {
                            NSWorkspace.shared.open(nativeAppURL)
                        } label: {
                            Label("打开原版看目录", systemImage: "arrow.up.forward.app")
                                .lineLimit(1)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize()
                        .help("打开原版 Userscripts.app 查看当前脚本保存位置，打开后可直接把文件夹拖到此处关联")
                    }
                }
            }

            // 第 2 行：独占一行的全局脚本默认开关折叠条（避免在双栏 Inspector 中与目录按钮互相挤压裁切）
            if isGlobalScriptsExpanded || status.scriptCount > 0 || !model.userscriptsList.isEmpty {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        isGlobalScriptsExpanded.toggle()
                    }
                    if isGlobalScriptsExpanded {
                        model.loadUserscriptsStateIfNeeded()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isGlobalScriptsExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(palette.accentColor)
                        Text(
                            model.hasLoadedUserscriptsState
                                ? L10n.text("全局脚本默认开关（%lld / %lld）", model.globalEnabledUserscriptsCount(), model.userscriptsList.count)
                                : L10n.text("全局脚本默认开关")
                        )
                        .font(.caption.weight(.medium))
                        .foregroundStyle(palette.primaryText)
                        .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(palette.cardBackground))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.borderColor, lineWidth: 0.75))
                    .contentShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .help("展开查看并切换各脚本的全局默认启用状态")
            }

            if isGlobalScriptsExpanded {
                globalScriptsPanel
                    .padding(.top, 2)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(isDropTargeted ? palette.accentColor.opacity(0.12) : palette.cardSecondaryBackground.opacity(0.65))
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(palette.accentColor, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted, perform: handleDirectoryDrop)
        .onAppear {
            model.loadUserscriptsStateIfNeeded()
        }
    }

    private var nativeSafariSyncBanner: some View {
        let nativeState = model.userscriptsNativeState
        return HStack(spacing: 8) {
            switch nativeState.status {
            case .synced:
                let enabledInNative = model.userscriptsList.filter { !nativeState.disabledFilenames.contains($0.filename) }.count
                let disabledInNative = max(0, model.userscriptsList.count - enabledInNative)
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.positiveBadgeText)
                Text(L10n.text("已同步原生 Safari 状态（原生启用 %lld · 禁用 %lld）", enabledInNative, disabledInNative))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(palette.positiveBadgeText)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
            case .permissionRequired:
                Image(systemName: "lock.shield")
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.warningBadgeText)
                Text("受系统沙盒保护，未授权读取原生 Safari 脚本启停状态；暂按默认启用降级。")
                    .font(.caption2)
                    .foregroundStyle(palette.warningBadgeText)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                authorizeNativeDirectoryButton(nativeState: nativeState, status: status)
            case .notAvailable:
                Image(systemName: "safari")
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.secondaryText)
                Text("未检测到原生 Safari Userscripts 配置，可手动授权目录或直接指定全局策略。")
                    .font(.caption2)
                    .foregroundStyle(palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                authorizeNativeDirectoryButton(nativeState: nativeState, status: status)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 7).fill(
                nativeState.status == .synced
                    ? palette.positiveBadgeBackground
                    : (nativeState.status == .permissionRequired ? palette.warningBadgeBackground : palette.cardBackground)
            )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7).strokeBorder(
                nativeState.status == .synced
                    ? palette.positiveBadgeBorder
                    : (nativeState.status == .permissionRequired ? palette.warningBadgeBorder : palette.borderColor),
                lineWidth: 0.75
            )
        )
    }

    private func authorizeNativeDirectoryButton(
        nativeState: NativeSafariUserscriptsState,
        status: UserscriptsDirectoryStatus
    ) -> some View {
        Button("授权读取…") {
            ExtensionImportPanel.presentDirectoryPicker(
                title: L10n.text("授权读取原生 Userscripts 状态目录"),
                message: L10n.text("选择包含原版 Userscripts 配置（manifest.json）的目录后，即可自动跟随原生 Safari 判断脚本启停。"),
                prompt: L10n.text("授权读取"),
                initialDirectory: nativeState.suggestedAuthorizationDirectory ?? status.directoryURL,
                canCreateDirectories: false
            ) { chosen in
                model.setUserscriptsNativeStateDirectory(chosen)
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
        .fixedSize()
    }

    private var globalScriptsPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !needsDirectoryAuthorization {
                nativeSafariSyncBanner
            }

            HStack(spacing: 8) {
                InlineSearchField(
                    placeholder: L10n.text("搜索脚本名称、文件名或匹配规则…"),
                    text: $searchQuery
                )
                Button {
                    model.refreshUserscriptsDirectoryStatus()
                    model.refreshUserscriptsState()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(model.isLoadingUserscripts)
                .help("刷新脚本列表与原生 Safari 状态")
            }

            if model.isLoadingUserscripts && model.userscriptsList.isEmpty {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("正在读取脚本列表…")
                        .font(.caption)
                        .foregroundStyle(palette.secondaryText)
                }
                .padding(.vertical, 6)
            } else if needsDirectoryAuthorization {
                HStack(spacing: 8) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.warningBadgeText)
                    Text("当前脚本目录受 macOS 隐私保护无法读取，请点上方「授权读取脚本目录…」确认后立即加载全部脚本开关。")
                        .font(.caption)
                        .foregroundStyle(palette.warningBadgeText)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button("刷新") {
                        model.refreshUserscriptsDirectoryStatus()
                        model.refreshUserscriptsState()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .fixedSize()
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 7).fill(palette.warningBadgeBackground))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(palette.warningBadgeBorder, lineWidth: 0.75))
            } else if filteredScripts.isEmpty {
                Text(model.userscriptsList.isEmpty ? L10n.text("当前脚本目录暂无 .user.js / .user.css 脚本。") : L10n.text("未找到匹配的脚本。"))
                    .font(.caption)
                    .foregroundStyle(palette.secondaryText)
                    .padding(.vertical, 6)
            } else {
                UserscriptsBoundedScrollArea(maxHeight: 280, fadeBackground: palette.cardBackground) {
                    VStack(spacing: 0) {
                        ForEach(Array(filteredScripts.enumerated()), id: \.element.filename) { idx, script in
                            if idx > 0 {
                                Rectangle()
                                    .fill(palette.borderColor)
                                    .frame(height: 0.75)
                            }
                            globalScriptPolicyRow(script)
                        }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 8).fill(palette.cardBackground))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.borderColor, lineWidth: 0.75))
            }

            Text("每条脚本可设为「跟随 Safari」「全局启用」或「全局禁用」；各环境详情页中还可单独覆写或切为「精选白名单」。")
                .font(.caption2)
                .foregroundStyle(palette.tertiaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func globalScriptPolicyRow(_ script: ParsedUserscriptFile) -> some View {
        let policy = model.userscriptsGlobalPolicy(for: script.filename)
        let effective = model.userscriptsGlobalEffectiveSource(for: script.filename)
        let nativeEnabled = model.userscriptsNativeState.isEnabledInNativeSafari(script.filename)
        let isCSS = script.type.lowercased() == "css"

        let infoBlock = VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(script.name)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(effective.isEnabled ? palette.primaryText : palette.secondaryText)
                    .lineLimit(1)
                Text(verbatim: isCSS ? "CSS" : "JS")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .foregroundStyle(isCSS ? palette.ephemeralPillText : palette.persistentPillText)
                    .background(Capsule().fill(isCSS ? palette.ephemeralPillBackground : palette.persistentPillBackground))
                if let nativeEnabled {
                    Text(nativeEnabled ? L10n.text("原生: 已启用") : L10n.text("原生: 已禁用"))
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .foregroundStyle(nativeEnabled ? palette.positiveBadgeText : palette.secondaryText)
                        .background(Capsule().fill(nativeEnabled ? palette.positiveBadgeBackground : palette.cardSecondaryBackground))
                        .fixedSize()
                }
            }
            Text(globalEffectiveSummary(effective))
                .font(.caption2)
                .foregroundStyle(effective.isEnabled ? palette.positiveBadgeText : palette.tertiaryText)
                .lineLimit(1)
        }

        let policyControl = HStack(spacing: 2) {
            policyPill(title: L10n.text("跟随 Safari"), target: .followNativeSafari, current: policy, filename: script.filename)
            policyPill(title: L10n.text("全局启用"), target: .forceEnabled, current: policy, filename: script.filename)
            policyPill(title: L10n.text("全局禁用"), target: .forceDisabled, current: policy, filename: script.filename)
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 7).fill(palette.cardSecondaryBackground))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(palette.borderColor, lineWidth: 0.75))
        .fixedSize()

        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 10) {
                infoBlock
                Spacer(minLength: 6)
                policyControl
            }
            VStack(alignment: .leading, spacing: 6) {
                infoBlock
                policyControl
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    private func policyPill(
        title: String,
        target: UserscriptsGlobalScriptPolicy,
        current: UserscriptsGlobalScriptPolicy,
        filename: String
    ) -> some View {
        let isSelected = current == target
        return Button {
            model.setGlobalUserscriptsScriptPolicy(target, filename: filename)
        } label: {
            Text(title)
                .font(.caption2.weight(isSelected ? .semibold : .medium))
                .lineLimit(1)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .foregroundStyle(
                    isSelected
                        ? (target == .forceEnabled ? palette.accentForeground : (target == .forceDisabled ? palette.dangerBadgeText : palette.primaryText))
                        : palette.secondaryText
                )
                .background(
                    RoundedRectangle(cornerRadius: 5).fill(
                        isSelected
                            ? (target == .forceEnabled ? palette.accentColor : (target == .forceDisabled ? palette.dangerBadgeFill : palette.cardBackground))
                            : Color.clear
                    )
                )
                .contentShape(RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
    }

    private func globalEffectiveSummary(_ source: UserscriptsScriptEffectiveSource) -> String {
        switch source {
        case .globalForcedEnabled: return L10n.text("全局结果：启用（全局默认启用）")
        case .globalForcedDisabled: return L10n.text("全局结果：禁用（全局默认禁用）")
        case .nativeSafariEnabled: return L10n.text("全局结果：启用（跟随原生 Safari）")
        case .nativeSafariDisabled: return L10n.text("全局结果：禁用（跟随原生 Safari）")
        case .nativeSafariFallbackEnabled: return L10n.text("全局结果：启用（未同步原生状态，默认启用）")
        default: return ""
        }
    }

    private func handleDirectoryDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else {
            return false
        }
        let targetModel = model
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            let rawURL: URL?
            if let data = item as? Data {
                rawURL = URL(dataRepresentation: data, relativeTo: nil)
            } else if let url = item as? URL {
                rawURL = url
            } else if let str = item as? String {
                rawURL = str.hasPrefix("file://") ? URL(string: str) : URL(fileURLWithPath: str)
            } else {
                rawURL = nil
            }

            guard let fileURL = rawURL, fileURL.isFileURL else {
                Task { @MainActor in
                    targetModel.message = ManagerModel.Message(
                        title: L10n.text("无法关联拖入项目"),
                        detail: L10n.text("请拖入本地存放 .user.js / .user.css 的脚本文件夹。")
                    )
                }
                return
            }

            let standardized = fileURL.standardizedFileURL
            let values = try? standardized.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            guard values != nil else {
                Task { @MainActor in
                    targetModel.message = ManagerModel.Message(
                        title: L10n.text("无法关联拖入项目"),
                        detail: L10n.text("所拖入的路径不存在或无权限访问。")
                    )
                }
                return
            }
            if values?.isPackage == true {
                Task { @MainActor in
                    targetModel.message = ManagerModel.Message(
                        title: L10n.text("请拖入脚本文件夹"),
                        detail: L10n.text("检测到拖入的是应用程序包（.app），请先点「打开原版看目录」找到存放 .user.js 脚本的文件夹后再拖入。")
                    )
                }
                return
            }
            let targetDir = values?.isDirectory == true ? standardized : standardized.deletingLastPathComponent()
            Task { @MainActor in
                targetModel.setUserscriptsSaveLocation(targetDir)
            }
        }
        return true
    }
}

// MARK: - Userscripts 列表共用行原子组件

struct UserscriptRowStatusBadge {
    let title: String
    let systemImage: String
    let tone: SemanticStatusBadge.Tone
}

enum UserscriptRowHelper {
    static func filter(_ scripts: [ParsedUserscriptFile], query: String) -> [ParsedUserscriptFile] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return scripts }
        return scripts.filter { script in
            script.name.lowercased().contains(trimmed)
                || script.filename.lowercased().contains(trimmed)
                || script.description.lowercased().contains(trimmed)
                || script.matches.contains(where: { $0.lowercased().contains(trimmed) })
                || script.includes.contains(where: { $0.lowercased().contains(trimmed) })
        }
    }

    static func matchPreview(for script: ParsedUserscriptFile) -> String? {
        let rules = !script.matches.isEmpty ? script.matches : script.includes
        guard !rules.isEmpty else { return nil }
        let shown = rules.prefix(2).joined(separator: " · ")
        if rules.count > 2 {
            return "\(shown) +\(rules.count - 2)"
        }
        return shown
    }
}

struct UserscriptToggleRow: View {
    let script: ParsedUserscriptFile
    let statusBadge: UserscriptRowStatusBadge?
    let isEnabled: Binding<Bool>

    @Environment(\.managerAppearancePalette) private var palette

    private var isCSS: Bool {
        script.type.lowercased() == "css"
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(script.name)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(isEnabled.wrappedValue ? palette.primaryText : palette.secondaryText)
                        .lineLimit(1)

                    Text(verbatim: isCSS ? "CSS" : "JS")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .foregroundStyle(isCSS ? palette.ephemeralPillText : palette.persistentPillText)
                        .background(
                            Capsule().fill(isCSS ? palette.ephemeralPillBackground : palette.persistentPillBackground)
                        )

                    if !script.version.isEmpty {
                        Text(verbatim: ExtensionVersion.displayString(script.version))
                            .font(.caption2)
                            .monospaced()
                            .foregroundStyle(palette.tertiaryText)
                            .lineLimit(1)
                    }

                    if let statusBadge {
                        SemanticStatusBadge(
                            title: statusBadge.title,
                            systemImage: statusBadge.systemImage,
                            tone: statusBadge.tone
                        )
                    }
                }

                if let preview = UserscriptRowHelper.matchPreview(for: script) {
                    Text(verbatim: preview)
                        .font(.caption2)
                        .monospaced()
                        .foregroundStyle(palette.tertiaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help((!script.matches.isEmpty ? script.matches : script.includes).joined(separator: "\n"))
                } else {
                    Text(verbatim: script.filename)
                        .font(.caption2)
                        .monospaced()
                        .foregroundStyle(palette.tertiaryText)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            Toggle(script.name, isOn: isEnabled)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel(Text(L10n.text("启用脚本「%@」", script.name)))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }
}

// MARK: - 固定高度滚动区与上下居中箭头指示容器（macOS 14+ 通用）

private struct UserscriptsScrollContentMetrics: Equatable {
    let minY: CGFloat
    let maxY: CGFloat
    let totalHeight: CGFloat
}

private struct UserscriptsRawContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

private struct UserscriptsScrollContentMetricsKey: PreferenceKey {
    static var defaultValue: UserscriptsScrollContentMetrics = UserscriptsScrollContentMetrics(minY: 0, maxY: 0, totalHeight: 0)
    static func reduce(value: inout UserscriptsScrollContentMetrics, nextValue: () -> UserscriptsScrollContentMetrics) {
        value = nextValue()
    }
}

private struct UserscriptsViewportHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// 可复用的油猴脚本固定高度滚动容器：
/// - 内容未超 `maxHeight` 时贴合内容高度且零额外空白；
/// - 超出 `maxHeight` 时锁定高度并在内部滚动，顶部/底部存在可滚动内容时在边缘柔和渐隐并居中展示向上/向下箭头微胶囊。
struct UserscriptsBoundedScrollArea<Content: View>: View {
    let maxHeight: CGFloat
    let fadeBackground: Color
    @ViewBuilder let content: () -> Content

    @Environment(\.managerAppearancePalette) private var palette
    @State private var coordinateSpaceName = "userscripts-bounded-scroll-\(UUID().uuidString)"
    @State private var rawContentHeight: CGFloat = 0
    @State private var viewportHeight: CGFloat = 0
    @State private var contentMinY: CGFloat = 0
    @State private var contentMaxY: CGFloat = 0
    @State private var totalScrollableHeight: CGFloat = 0

    private var isOverflowing: Bool {
        rawContentHeight > maxHeight + 1
    }

    private var effectiveViewportHeight: CGFloat {
        viewportHeight > 0 ? viewportHeight : maxHeight
    }

    private var canScrollUp: Bool {
        isOverflowing && totalScrollableHeight > effectiveViewportHeight + 2 && contentMinY < -4
    }

    private var canScrollDown: Bool {
        isOverflowing && totalScrollableHeight > effectiveViewportHeight + 2 && contentMaxY > effectiveViewportHeight + 4
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(spacing: 0) {
                content()
                    .background(
                        GeometryReader { proxy in
                            Color.clear.preference(key: UserscriptsRawContentHeightKey.self, value: proxy.size.height)
                        }
                    )
                if isOverflowing {
                    Color.clear
                        .frame(height: 16)
                        .allowsHitTesting(false)
                }
            }
            .background(
                GeometryReader { proxy in
                    let frame = proxy.frame(in: .named(coordinateSpaceName))
                    Color.clear.preference(
                        key: UserscriptsScrollContentMetricsKey.self,
                        value: UserscriptsScrollContentMetrics(
                            minY: frame.minY,
                            maxY: frame.maxY,
                            totalHeight: frame.height
                        )
                    )
                }
            )
        }
        .scrollBounceBehavior(.basedOnSize)
        .coordinateSpace(name: coordinateSpaceName)
        .frame(height: rawContentHeight > 0 ? min(rawContentHeight, maxHeight) : nil)
        .background(
            GeometryReader { proxy in
                Color.clear.preference(key: UserscriptsViewportHeightKey.self, value: proxy.size.height)
            }
        )
        .onPreferenceChange(UserscriptsRawContentHeightKey.self) { newHeight in
            guard abs(newHeight - rawContentHeight) > 0.5 else { return }
            rawContentHeight = newHeight
        }
        .onPreferenceChange(UserscriptsViewportHeightKey.self) { newHeight in
            guard abs(newHeight - viewportHeight) > 0.5 else { return }
            viewportHeight = newHeight
        }
        .onPreferenceChange(UserscriptsScrollContentMetricsKey.self) { metrics in
            if abs(metrics.minY - contentMinY) > 0.5 {
                contentMinY = metrics.minY
            }
            if abs(metrics.maxY - contentMaxY) > 0.5 {
                contentMaxY = metrics.maxY
            }
            if abs(metrics.totalHeight - totalScrollableHeight) > 0.5 {
                totalScrollableHeight = metrics.totalHeight
            }
        }
        .overlay(alignment: .top) {
            scrollEdgeIndicator(direction: .up)
                .opacity(canScrollUp ? 1 : 0)
                .animation(.easeInOut(duration: 0.16), value: canScrollUp)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .bottom) {
            scrollEdgeIndicator(direction: .down)
                .opacity(canScrollDown ? 1 : 0)
                .animation(.easeInOut(duration: 0.16), value: canScrollDown)
                .allowsHitTesting(false)
        }
    }

    private enum IndicatorDirection {
        case up
        case down
    }

    private func scrollEdgeIndicator(direction: IndicatorDirection) -> some View {
        let isUp = direction == .up
        return ZStack(alignment: isUp ? .top : .bottom) {
            LinearGradient(
                colors: isUp
                    ? [fadeBackground.opacity(0.92), fadeBackground.opacity(0)]
                    : [fadeBackground.opacity(0), fadeBackground.opacity(0.92)],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 26)

            Image(systemName: isUp ? "chevron.up" : "chevron.down")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(palette.secondaryText)
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
                .background(Capsule().fill(palette.cardBackground.opacity(0.92)))
                .overlay(Capsule().strokeBorder(palette.borderColor, lineWidth: 0.75))
                .shadow(color: palette.floatingShadowColor.opacity(0.35), radius: 3, y: 1)
                .padding(isUp ? .top : .bottom, 3)
        }
        .frame(maxWidth: .infinity)
    }
}
