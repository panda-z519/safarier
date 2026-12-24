import SwiftUI
import SafarierCore

/// 管理窗口：左边纯环境与分组列表（支持风格与配色独立切换），右边保持上游原生主内容区或独立代理订阅工作台。
struct SafarierAppView: View {
    @ObservedObject var model: ManagerModel
    @AppStorage(ManagerSidebarStyle.defaultsKey) private var sidebarStyleRawValue = ManagerSidebarStyle.defaultStyle.rawValue
    @AppStorage(ManagerColorTheme.defaultsKey) private var colorThemeRawValue = ManagerColorTheme.defaultTheme.rawValue
    @State private var columnVisibility = NavigationSplitViewVisibility.automatic

    private var currentSidebarStyle: ManagerSidebarStyle {
        ManagerSidebarStyle.resolve(sidebarStyleRawValue)
    }

    private var currentColorTheme: ManagerColorTheme {
        ManagerColorTheme.resolve(colorThemeRawValue)
    }

    var body: some View {
        ManagerAppearanceProvider(sidebarStyle: currentSidebarStyle, colorTheme: currentColorTheme) {
            NavigationSplitView(columnVisibility: $columnVisibility) {
                ManagerSidebar(model: model)
                    .navigationSplitViewColumnWidth(min: 240, ideal: 270, max: 360)
            } detail: {
                VStack(spacing: 0) {
                    if let release = model.availableUpdate, !model.isUpdateBannerDismissed {
                        UpdateBannerView(model: model, release: release)
                        Divider()
                    }
                    detail
                        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
                }
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
                .navigationSplitViewColumnWidth(min: 500, ideal: 590)
            }
        }
        .tint(currentColorTheme.accentColor)
        .sheet(item: $model.showingUpdateNotes) { release in
            ManagerAppearanceProvider(sidebarStyle: currentSidebarStyle, colorTheme: currentColorTheme) {
                UpdateNotesSheet(model: model, release: release)
                    .dismissOnOutsideClick(isDisabled: model.isInstallingUpdate)
            }
        }
        .sheet(item: $model.sheet) { sheet in
            ManagerAppearanceProvider(sidebarStyle: currentSidebarStyle, colorTheme: currentColorTheme) {
                Group {
                    switch sheet {
                    case .newProfile(let groupID): ProfileEditorView(model: model, original: nil, defaultGroupID: groupID)
                    case .newGroup(let profileID): ProfileGroupEditorSheet(model: model, original: nil, assigningProfileID: profileID)
                    case .editGroup(let group): ProfileGroupEditorSheet(model: model, original: group)
                    case .newSubscription: SubscriptionEditorView(model: model)
                    case .renameSubscription(let subscription): SubscriptionRenameView(model: model, subscription: subscription)
                    case .editSubscriptionSource(let subscription): SubscriptionSourceEditorView(model: model, subscription: subscription)
                    case .deleteSubscription(let subscription): SubscriptionDeletionSheet(model: model, subscription: subscription)
                    case .newProxy: ProxyEditorView(model: model, original: nil)
                    case .editProxy(let proxy): ProxyEditorView(model: model, original: proxy)
                    case .deleteProxy(let proxy): ProxyDeletionSheet(model: model, proxy: proxy)
                    case .importCookies(let profile): CookieImportView(model: model, profile: profile)
                    }
                }
                .dismissOnOutsideClick()
            }
        }
        .confirmationDialog(
            confirmationTitle,
            isPresented: Binding(get: { model.confirmation != nil }, set: { if !$0 { model.confirmation = nil } }),
            presenting: model.confirmation,
            actions: confirmationActions,
            message: confirmationMessage
        )
        .alert(
            model.message?.title ?? "",
            isPresented: Binding(get: { model.message != nil }, set: { if !$0 { model.message = nil } }),
            presenting: model.message,
            actions: { _ in Button("好") {} },
            message: { Text($0.detail) }
        )
        .toolbar {
            if AboutAndUpdateController.isPrereleaseBuild {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        model.openBetaMarketplaceTab()
                    } label: {
                        Label("外接市场 · Beta", systemImage: "shippingbox")
                    }
                    .help(L10n.text("当前正在运行测试版 %@，点击直达外接扩展市场", AboutAndUpdateController.currentVersion))
                }
            }
            ToolbarItem(placement: .primaryAction) {
                AppearancePickerToolbarButton(
                    styleRawValue: $sidebarStyleRawValue,
                    themeRawValue: $colorThemeRawValue
                )
            }
            ToolbarItem(placement: .primaryAction) {
                Button { ManagerGUI.showAgentSetup() } label: {
                    Label(L10n.text("AI Agent 接入"), systemImage: "sparkles")
                }
                .help(L10n.text("同步 Skill 并查看 AI Agent 接入指南"))
                .accessibilityLabel(L10n.text("AI Agent 接入"))
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("检查更新…") { model.checkForUpdatesManually() }
                        .disabled(model.isInstallingUpdate)
                    Menu("更新通道") {
                        Picker("更新通道", selection: Binding(
                            get: { model.updateChannel },
                            set: { model.setUpdateChannel($0) }
                        )) {
                            ForEach(UpdateChannel.allCases, id: \.self) { channel in
                                Text(DisplayText.updateChannel(channel)).tag(channel)
                            }
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    }
                    .disabled(model.isInstallingUpdate)
                    Button("关于 Safarier") { model.showAbout() }
                    Divider()
                    Button("Safarier GitHub 主页") { AboutAndUpdateController.openGitHub() }
                    Button("查看最新版本 (GitHub Releases)") { model.openReleasesPage() }
                } label: {
                    Label(L10n.text("更多"), systemImage: "ellipsis.circle")
                }
                .menuIndicator(.hidden)
                .help(L10n.text("检查更新、关于 Safarier 与 GitHub 页面"))
                .accessibilityLabel(L10n.text("更多"))
            }
        }
        .onAppear { model.startMonitoring() }
        // 侧边栏折叠时按 ⌘F 先展开侧边栏再聚焦搜索框。
        .onChange(of: model.wantsSearchFocus) { _, wantsFocus in
            if wantsFocus { columnVisibility = .all }
        }
    }

    @ViewBuilder
    private var detail: some View {
        switch model.selection {
        case .proxy, .subscription, .networkResources:
            NetworkResourcesView(model: model)
        case .extensions:
            ExtensionsWorkspaceView(model: model)
        case .profile(let id):
            if let profile = model.profile(id) {
                ProfileDetailView(model: model, profile: profile)
            } else {
                placeholder
            }
        case nil:
            placeholder
        }
    }

    @ViewBuilder
    private var placeholder: some View {
        Group {
            if model.profiles.isEmpty {
                ContentUnavailableView {
                    Label("还没有环境", systemImage: "square.stack.3d.up")
                } description: {
                    Text("每个环境有独立的 Cookie、存储、语言、时区和代理，在自己的窗口里运行。")
                } actions: {
                    Button("新建环境…") { model.sheet = .newProfile() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                }
            } else {
                ContentUnavailableView("选择环境、代理或订阅", systemImage: "sidebar.left", description: Text("在左侧列表里选择要查看的项目。"))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Safarier")
        .navigationSubtitle("")
    }

    // MARK: - 确认框

    private var confirmationTitle: String {
        switch model.confirmation {
        case .deleteProfile(let profile): return L10n.text("删除环境「%@」？", profile.name)
        case .purgeProfile(let profile): return L10n.text("清理「%@」的沙盒数据？", profile.name)
        case .dissolveGroup(let group): return L10n.text("解散分组「%@」？", group.name)
        case nil: return ""
        }
    }

    @ViewBuilder
    private func confirmationActions(_ confirmation: ManagerModel.Confirmation) -> some View {
        switch confirmation {
        case .deleteProfile(let profile):
            if profile.mode == .persistent {
                Button("删除并清除网站数据", role: .destructive) { model.delete(profile, purgeData: true) }
                Button("只删除环境，保留数据") { model.delete(profile, purgeData: false) }
            } else {
                Button("删除", role: .destructive) { model.delete(profile, purgeData: false) }
            }
        case .purgeProfile(let profile):
            Button("清理", role: .destructive) { model.purgeData(profile) }
        case .dissolveGroup(let group):
            Button("解散分组", role: .destructive) { model.dissolveGroup(group) }
        }
        Button("取消", role: .cancel) {}
    }

    private func confirmationMessage(_ confirmation: ManagerModel.Confirmation) -> some View {
        switch confirmation {
        case .deleteProfile(let profile):
            return Text(L10n.text(profile.mode == .persistent
                ? "环境配置会被删除。网站数据（Cookie、登录状态、缓存）可以一起清除，也可以留在磁盘上。"
                : "临时环境没有保存在磁盘上的网站数据。"))
        case .purgeProfile:
            return Text("会删除这个环境的 Cookie、登录状态、本地存储和缓存，环境配置保留。此操作不能撤销。")
        case .dissolveGroup:
            return Text("仅删除分组本身，组内所有环境及网站数据都会安全保留并移回「未分组」。")
        }
    }
}

// MARK: - 更新提醒

/// 预发布测试版语义胶囊徽章（对齐 `ModeBadge`，供更新横幅与更新说明弹窗共用）。
struct PreviewReleaseBadge: View {
    var compact = false
    @Environment(\.managerAppearancePalette) private var palette

    var body: some View {
        Text("测试版")
            .font((compact ? Font.caption2 : Font.caption).weight(.semibold))
            .foregroundStyle(palette.warningBadgeText)
            .padding(.horizontal, compact ? 6 : 7)
            .padding(.vertical, compact ? 1.5 : 2)
            .background(Capsule().fill(palette.warningBadgeBackground))
            .overlay(Capsule().strokeBorder(palette.warningBadgeBorder, lineWidth: 0.75))
            .fixedSize()
    }
}

/// 详情区域顶部的新版本横幅。
struct UpdateBannerView: View {
    @ObservedObject var model: ManagerModel
    let release: ReleaseInfo
    @Environment(\.managerAppearancePalette) private var palette

    var body: some View {
        let copy = UpdateNoticeCopy.banner(currentVersion: AboutAndUpdateController.currentVersion, release: release)
        let infoBlock = HStack(spacing: 12) {
            Image(systemName: copy.showsPreviewBadge ? "flask.fill" : "arrow.down.circle.fill")
                .font(.title2)
                .foregroundStyle(copy.showsPreviewBadge ? palette.warningBadgeText : palette.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(copy.title)
                        .font(.headline)
                        .lineLimit(1)
                    if copy.showsPreviewBadge {
                        PreviewReleaseBadge(compact: true)
                    }
                }
                if let status = model.updateStatusText {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(palette.secondaryText)
                        .lineLimit(2)
                } else if let subtitle = copy.subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(palette.secondaryText)
                        .lineLimit(2)
                }
            }
            .layoutPriority(1)
        }

        let actionButtons = HStack(spacing: 8) {
            if model.isInstallingUpdate {
                ProgressView().controlSize(.small)
            }
            Button("点一下重启更新") { model.installAvailableUpdate() }
                .buttonStyle(.borderedProminent)
                .fixedSize()
                .disabled(model.isInstallingUpdate)
            Button("查看更新内容") { model.showingUpdateNotes = release }
                .fixedSize()
                .disabled(model.isInstallingUpdate)
            Button("查看 GitHub 项目") { AboutAndUpdateController.openGitHub() }
                .fixedSize()
        }

        let dismissButton = Button { model.isUpdateBannerDismissed = true } label: {
            Image(systemName: "xmark")
        }
        .buttonStyle(.borderless)
        .help(L10n.text("隐藏本次提醒"))
        .accessibilityLabel(L10n.text("隐藏本次提醒"))
        .disabled(model.isInstallingUpdate)

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                infoBlock
                Spacer(minLength: 8)
                actionButtons
                dismissButton
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    infoBlock
                    Spacer(minLength: 8)
                    dismissButton
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    actionButtons
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(copy.showsPreviewBadge ? palette.warningBadgeBackground.opacity(0.55) : palette.accentSoftBackground)
    }
}

/// 完整的版本更新说明（纯文本，不渲染 Markdown）。
struct UpdateNotesSheet: View {
    @ObservedObject var model: ManagerModel
    let release: ReleaseInfo
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managerAppearancePalette) private var palette

    var body: some View {
        let caption = UpdateNoticeCopy.notesCaption(currentVersion: AboutAndUpdateController.currentVersion, release: release)
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(L10n.text("%@ 更新内容", release.tagName)).font(.title3.bold())
                if release.isPreviewRelease {
                    PreviewReleaseBadge()
                }
            }
            if let caption {
                Text(caption)
                    .font(.caption)
                    .foregroundStyle(palette.secondaryText)
            }
            ScrollView {
                Text(release.body.isEmpty ? release.name : release.body)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 200, maxHeight: 360)
            if let status = model.updateStatusText {
                Text(status).font(.caption).foregroundStyle(palette.secondaryText)
            }
            HStack {
                Button("查看 GitHub 项目") { AboutAndUpdateController.openGitHub() }
                Spacer()
                if model.isInstallingUpdate { ProgressView().controlSize(.small) }
                Button("立即更新并重启") { model.installUpdate(release) }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isInstallingUpdate)
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}

// MARK: - 共用小部件

/// 名字首字母 + 按 id 固定的颜色；默认保持上游渐变方块，侧边栏按当前风格传入对应 `style`。
struct ProfileAvatar: View {
    let profile: Profile
    let size: CGFloat
    var style: ManagerAvatarStyle = .gradientSquare

    @Environment(\.managerAppearancePalette) private var palette
    private static let colorPool: [Color] = [.blue, .purple, .pink, .orange, .teal, .green, .indigo, .mint, .brown]

    var body: some View {
        let color = Self.colorPool[Int(profile.id.uuid.0) % Self.colorPool.count]
        let letter = profile.name.first.map { String($0).uppercased() } ?? "?"

        switch style {
        case .gradientSquare:
            Text(letter)
                .font(.system(size: size * 0.48, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(RoundedRectangle(cornerRadius: size * 0.24).fill(color.gradient))

        case .solidRounded:
            Text(letter)
                .font(.system(size: size * 0.46, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(RoundedRectangle(cornerRadius: size * 0.28).fill(color))

        case .monochromeBadge:
            Text(letter)
                .font(.system(size: size * 0.44, weight: .semibold, design: .monospaced))
                .foregroundStyle(palette.primaryText)
                .frame(width: size, height: size)
                .background(RoundedRectangle(cornerRadius: size * 0.24).fill(palette.cardSecondaryBackground))
                .overlay(
                    RoundedRectangle(cornerRadius: size * 0.24)
                        .strokeBorder(palette.strongBorderColor, lineWidth: 1)
                )

        case .softCircle:
            Text(letter)
                .font(.system(size: size * 0.46, weight: .semibold, design: .rounded))
                .foregroundStyle(color)
                .frame(width: size, height: size)
                .background(Circle().fill(color.opacity(0.14)))
                .overlay(Circle().strokeBorder(color.opacity(0.32), lineWidth: 1))
        }
    }
}

struct ModeBadge: View {
    let mode: ProfileMode
    var large = false
    var isSelected = false

    @Environment(\.managerAppearancePalette) private var palette

    var body: some View {
        let fg: Color = isSelected
            ? palette.selectedPillText
            : (mode == .persistent ? palette.persistentPillText : palette.ephemeralPillText)
        let bg: Color = isSelected
            ? palette.selectedPillBackground
            : (mode == .persistent ? palette.persistentPillBackground : palette.ephemeralPillBackground)

        Text(DisplayText.mode(mode))
            .font(large ? .callout.weight(.semibold) : .system(size: 10, weight: .semibold))
            .padding(.horizontal, large ? 8 : 6)
            .padding(.vertical, large ? 2 : 1.5)
            .foregroundStyle(fg)
            .background(Capsule().fill(bg))
            .overlay(Capsule().strokeBorder(isSelected ? palette.selectedPillBorder : .clear, lineWidth: 0.75))
    }
}

struct ProtocolBadge: View {
    let type: SubscriptionNodeType

    var body: some View {
        let color = DisplayText.nodeColor(type)
        Text(DisplayText.nodeType(type))
            .font(.caption.weight(.semibold))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .foregroundStyle(color)
            .background(Capsule().fill(color.opacity(0.15)))
    }
}

struct CompactLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) {
            configuration.icon
            configuration.title
        }
    }
}
