import SwiftUI
import SafarierCore

/// 单环境详情页内嵌的 Userscripts 脚本精选精控台：
/// 可折叠策略胶囊摘要条（「继承全局 / 精选白名单」一键切换）+ 无双层滚轮打架的单列脚本清单。
struct ProfileUserscriptsSection: View {
    @ObservedObject var model: ManagerModel
    let profileID: UUID
    var onConfigureGlobal: (() -> Void)? = nil

    @Environment(\.managerAppearancePalette) private var palette
    @State private var isExpanded = true
    @State private var searchQuery = ""
    @State private var onlyEnabled = false

    private var needsDirectoryAuthorization: Bool {
        model.isUserscriptsDirectoryAccessDenied
            || model.userscriptsDirectoryStatus?.needsDirectoryAuthorization == true
    }

    private var mode: UserscriptsProfileMode {
        model.userscriptsProfileMode(for: profileID)
    }

    private var effectiveCount: Int {
        model.effectiveUserscriptsCount(for: profileID)
    }

    private var filteredScripts: [ParsedUserscriptFile] {
        let base = UserscriptRowHelper.filter(model.userscriptsList, query: searchQuery)
        guard onlyEnabled else { return base }
        return base.filter { model.isUserscriptEnabled($0.filename, for: profileID) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            strategyHeaderRow

            if isExpanded {
                VStack(alignment: .leading, spacing: 10) {
                    if !needsDirectoryAuthorization {
                        toolbarRow
                    }
                    scriptGridBody
                    footerBar
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10).fill(palette.cardSecondaryBackground.opacity(0.75)))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(palette.borderColor, lineWidth: 0.75))
            }
        }
        .onAppear {
            model.refreshUserscriptsDirectoryStatus()
            model.loadUserscriptsStateIfNeeded()
        }
    }

    // MARK: - 策略胶囊摘要条

    private var strategyHeaderRow: some View {
        let titleAndCount = HStack(spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(palette.accentColor)
                        .frame(width: 12)
                    Text("脚本启停（跟随原生 Safari · 全局 · 本环境）")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.primaryText)
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Text(L10n.text("生效 %lld / %lld", effectiveCount, model.userscriptsList.count))
                .font(.caption2.weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(effectiveCount > 0 ? palette.positiveBadgeText : palette.secondaryText)
                .padding(.horizontal, 8)
                .padding(.vertical, 2.5)
                .background(
                    Capsule().fill(effectiveCount > 0 ? palette.positiveBadgeBackground : palette.cardSecondaryBackground)
                )
                .overlay(
                    Capsule().strokeBorder(effectiveCount > 0 ? palette.positiveBadgeBorder : palette.borderColor, lineWidth: 0.75)
                )
        }

        let modeToggle = HStack(spacing: 2) {
            modePill(title: L10n.text("继承全局/原生"), target: .inheritGlobal)
            modePill(title: L10n.text("精选白名单"), target: .allowlistOnly)
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 8).fill(palette.cardSecondaryBackground))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.borderColor, lineWidth: 0.75))
        .fixedSize()

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                titleAndCount
                Spacer(minLength: 6)
                modeToggle
            }
            VStack(alignment: .leading, spacing: 6) {
                titleAndCount
                modeToggle
            }
        }
    }

    private func modePill(title: String, target: UserscriptsProfileMode) -> some View {
        let isSelected = mode == target
        return Button {
            model.setUserscriptsProfileMode(target, for: profileID)
        } label: {
            Text(title)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .foregroundStyle(
                    isSelected
                        ? (target == .allowlistOnly ? palette.accentForeground : palette.primaryText)
                        : palette.secondaryText
                )
                .background(
                    RoundedRectangle(cornerRadius: 6).fill(
                        isSelected
                            ? (target == .allowlistOnly ? palette.accentColor : palette.cardBackground)
                            : Color.clear
                    )
                )
                .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .help(
            target == .allowlistOnly
                ? L10n.text("精选白名单模式：仅运行下方已勾选的脚本，新安装的脚本不会自动在本环境生效。")
                : L10n.text("继承全局模式：默认同步全局脚本开关，单独拨动某条脚本仅覆写当前环境。")
        )
    }

    // MARK: - 搜索与批量操作条

    private var toolbarRow: some View {
        let searchField = InlineSearchField(
            placeholder: L10n.text("按脚本名、文件名或匹配规则过滤…"),
            text: $searchQuery
        )

        let controls = HStack(spacing: 8) {
            Button {
                onlyEnabled.toggle()
            } label: {
                Text("仅看已启用")
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .foregroundStyle(onlyEnabled ? palette.accentColor : palette.secondaryText)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(onlyEnabled ? palette.accentSoftBackground : palette.cardBackground)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(onlyEnabled ? palette.accentColor : palette.borderColor, lineWidth: 0.75)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .help("仅显示当前环境已启用的脚本")

            Button("全选") {
                let targets = filteredScripts.map(\.filename)
                model.setAllUserscriptsEnabled(true, for: profileID, filenames: targets)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize()
            .disabled(filteredScripts.isEmpty)
            .help("在当前环境启用列表中全部脚本")

            Button("清空") {
                let targets = filteredScripts.map(\.filename)
                model.setAllUserscriptsEnabled(false, for: profileID, filenames: targets)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize()
            .disabled(filteredScripts.isEmpty)
            .help("在当前环境停用列表中全部脚本")

            Button {
                model.openUserscriptsDirectory()
            } label: {
                Image(systemName: "folder")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize()
            .help("在 Finder 中打开 Userscripts 脚本目录")
        }

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                searchField
                    .frame(minWidth: 160)
                controls
            }

            VStack(alignment: .leading, spacing: 8) {
                searchField
                HStack(spacing: 8) {
                    controls
                    Spacer(minLength: 0)
                }
            }
        }
    }

    // MARK: - 无嵌套滚轮的单列脚本清单

    @ViewBuilder
    private var scriptGridBody: some View {
        if model.isLoadingUserscripts && model.userscriptsList.isEmpty {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在读取脚本列表…")
                    .font(.caption)
                    .foregroundStyle(palette.secondaryText)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
        } else if needsDirectoryAuthorization {
            let displayURL = model.userscriptsDirectoryStatus?.suggestedNativeContainerURL
                ?? model.userscriptsDirectoryStatus?.directoryURL
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(palette.warningBadgeText)
                        .padding(.top, 1)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("脚本目录受 macOS 隐私保护，未授权读取")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.warningBadgeText)
                        if let dirPath = displayURL?.path {
                            Text(verbatim: (dirPath as NSString).abbreviatingWithTildeInPath)
                                .font(.caption2)
                                .monospaced()
                                .foregroundStyle(palette.secondaryText)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Text("点击下方按钮在系统弹窗中确认该脚本目录，授权后立即展示全部脚本开关。")
                            .font(.caption2)
                            .foregroundStyle(palette.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 4)
                }
                HStack(spacing: 8) {
                    Button("授权读取脚本目录…") {
                        ExtensionImportPanel.presentDirectoryPicker(
                            title: L10n.text("授权读取 Userscripts 脚本目录"),
                            message: L10n.text("已自动定位到你的脚本目录，点击右下角「授权并读取」后即可显示并管理全部脚本开关。"),
                            prompt: L10n.text("授权并读取"),
                            initialDirectory: displayURL,
                            canCreateDirectories: false
                        ) { chosen in
                            model.setUserscriptsSaveLocation(chosen)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Button("刷新") {
                        model.refreshUserscriptsDirectoryStatus()
                        model.refreshUserscriptsState()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8).fill(palette.warningBadgeBackground))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.warningBadgeBorder, lineWidth: 0.75))
        } else if model.userscriptsList.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: "doc.text.magnifyingglass")
                    .foregroundStyle(palette.tertiaryText)
                Text("脚本目录中还没有 .user.js 或 .user.css 脚本，可点击右侧文件夹图标放入脚本。")
                    .font(.caption)
                    .foregroundStyle(palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button("打开目录") {
                    model.openUserscriptsDirectory()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.vertical, 6)
        } else if filteredScripts.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(palette.tertiaryText)
                Text("未找到匹配的脚本。")
                    .font(.caption)
                    .foregroundStyle(palette.secondaryText)
                Spacer(minLength: 0)
                Button("重置筛选") {
                    searchQuery = ""
                    onlyEnabled = false
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.vertical, 6)
        } else {
            UserscriptsBoundedScrollArea(maxHeight: 300, fadeBackground: palette.cardBackground) {
                VStack(spacing: 6) {
                    ForEach(filteredScripts, id: \.filename) { script in
                        scriptGridCard(script)
                    }
                }
            }
        }
    }

    private var footerBar: some View {
        HStack(spacing: 8) {
            Text(
                mode == .allowlistOnly
                    ? L10n.text("白名单模式：仅运行勾选脚本，不受原生 Safari 或全局新增影响")
                    : L10n.text("继承模式下可按单脚本覆写本环境启停；去扩展中心可改全局默认策略")
            )
            .font(.caption2)
            .foregroundStyle(palette.tertiaryText)
            .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 8)

            if let onConfigureGlobal {
                Button("配置全局脚本 →") {
                    onConfigureGlobal()
                }
                .buttonStyle(.plain)
                .font(.caption2.weight(.medium))
                .foregroundStyle(palette.accentColor)
                .fixedSize()
            }
        }
        .padding(.top, 2)
    }

    private func scriptGridCard(_ script: ParsedUserscriptFile) -> some View {
        let source = model.userscriptsEffectiveSource(script.filename, for: profileID)
        let isEnabled = source.isEnabled
        let isCSS = script.type.lowercased() == "css"
        let matchSummary = script.matches.first ?? script.includes.first ?? script.filename
        let trimmedVersion = script.version.trimmingCharacters(in: .whitespacesAndNewlines)

        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3.5) {
                HStack(spacing: 6) {
                    Text(verbatim: isCSS ? "CSS" : "JS")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .foregroundStyle(isCSS ? palette.ephemeralPillText : palette.persistentPillText)
                        .background(
                            RoundedRectangle(cornerRadius: 4)
                                .fill(isCSS ? palette.ephemeralPillBackground : palette.persistentPillBackground)
                        )
                    Text(script.name)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(palette.primaryText)
                        .lineLimit(1)
                }

                HStack(spacing: 5) {
                    Text(sourceLabel(for: source))
                        .font(.caption2.weight(source.isProfileOverride ? .medium : .regular))
                        .foregroundStyle(source.isProfileOverride ? palette.warningBadgeText : palette.secondaryText)
                        .lineLimit(1)
                    Text(verbatim: "·")
                        .font(.caption2)
                        .foregroundStyle(palette.tertiaryText)
                    Text(verbatim: matchSummary)
                        .font(.caption2)
                        .monospaced()
                        .foregroundStyle(palette.tertiaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if !trimmedVersion.isEmpty {
                        Text(verbatim: "· v\(trimmedVersion)")
                            .font(.caption2)
                            .monospaced()
                            .foregroundStyle(palette.tertiaryText)
                            .lineLimit(1)
                    }
                }
            }

            Spacer(minLength: 6)

            if source.isProfileOverride {
                Button("恢复继承") {
                    model.restoreUserscriptsProfileInherit(filename: script.filename, for: profileID)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .fixedSize()
                .help("移除当前环境的独立覆写，恢复跟随全局/原生 Safari 状态")
            }

            Toggle(
                script.name,
                isOn: Binding(
                    get: { model.isUserscriptEnabled(script.filename, for: profileID) },
                    set: { model.setUserscriptsScriptEnabled($0, filename: script.filename, for: profileID) }
                )
            )
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()
            .fixedSize()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 9).fill(palette.cardBackground))
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(isEnabled ? palette.positiveBadgeBorder : palette.borderColor, lineWidth: 0.75)
        )
        .help(script.filename)
    }

    private func sourceLabel(for source: UserscriptsScriptEffectiveSource) -> String {
        switch source {
        case .allowlistEnabled:
            return L10n.text("白名单已勾选")
        case .allowlistDisabled:
            return L10n.text("白名单未勾选")
        case .profileOverrideEnabled:
            return L10n.text("本环境单独启用")
        case .profileOverrideDisabled:
            return L10n.text("本环境单独禁用")
        case .globalForcedEnabled:
            return L10n.text("继承：全局默认启用")
        case .globalForcedDisabled:
            return L10n.text("继承：全局默认禁用")
        case .nativeSafariEnabled:
            return L10n.text("继承：跟随原生 Safari（已启用）")
        case .nativeSafariDisabled:
            return L10n.text("继承：跟随原生 Safari（已禁用）")
        case .nativeSafariFallbackEnabled:
            return L10n.text("继承：默认启用")
        }
    }
}
