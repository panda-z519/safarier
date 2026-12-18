import SwiftUI
import AppKit
import SafarierCore
import SafarierNetwork

/// 新建 / 编辑环境并选择出站；模式创建后不能改（数据目录跟着 id 走）。
struct ProfileEditorView: View {
    enum OutboundKind: Hashable {
        case direct
        case proxy
        case node
        case custom
    }

    /// 语言 / 时区从哪来。
    enum RegionSource: Hashable {
        /// 启动时按代理出口 IP 的国家自动匹配。
        case proxy
        case system
        case custom
    }

    @ObservedObject var model: ManagerModel
    private let inline: Bool
    @State private var initialModalValues: ProfileEditorValues
    @StateObject private var editor: ProfileEditorState
    private var original: Profile? { editor.original }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.managerAppearancePalette) private var palette
    @AppStorage(ManagerSidebarStyle.defaultsKey) private var sidebarStyleRaw = ManagerSidebarStyle.defaultStyle.rawValue
    @AppStorage(ManagerColorTheme.defaultsKey) private var colorThemeRaw = ManagerColorTheme.defaultTheme.rawValue
    @State private var showProxyPicker = false
    @State private var showNodePicker = false
    @State private var showInlineNewProxy = false
    @State private var showInlineNewSubscription = false
    @State private var showStrictSignupAudit = false
    @State private var strictSignupFeedback: String?
    /// 仅记录新建环境因切换出站被自动设为 `.proxy` 的标记，便于切回直连时对称还原。
    @State private var autoEnabledFollowProxyLanguage = false
    @State private var autoEnabledFollowProxyTimeZone = false

    private static let languagePresets: [(title: String, value: String)] = [
        ("英语（美国）", "en-US, en"),
        ("英语（英国）", "en-GB, en"),
        ("日语", "ja-JP, ja"),
        ("韩语", "ko-KR, ko"),
        ("泰语", "th-TH, th"),
        ("简体中文", "zh-CN, zh"),
        ("繁体中文（台湾）", "zh-TW, zh"),
        ("繁体中文（香港）", "zh-HK, zh"),
        ("德语", "de-DE, de"),
        ("法语", "fr-FR, fr"),
        ("西班牙语", "es-ES, es"),
    ]

    init(model: ManagerModel, original: Profile?, inline: Bool = false, defaultGroupID: UUID? = nil) {
        self.model = model
        self.inline = inline
        _initialModalValues = State(initialValue: ProfileEditorValues(original: original, defaultGroupID: defaultGroupID))
        if inline, let original {
            _editor = StateObject(wrappedValue: model.editor(for: original))
        } else {
            _editor = StateObject(wrappedValue: ProfileEditorState(original: original, defaultGroupID: defaultGroupID))
        }
    }

    private var hasUnsavedModalInput: Bool {
        guard !inline else { return false }
        return editor.values != initialModalValues
    }

    var body: some View {
        baseContent
            .onChange(of: [editor.values.name, editor.values.languages, editor.values.timeZone]) { editor.errorText = nil }
            .onChange(of: editor.values.startupTabs) { editor.errorText = nil }
            .onChange(of: [editor.values.languageSource, editor.values.timeZoneSource]) { editor.errorText = nil }
            .onChange(of: editor.values.mode) { handleModeChange() }
            .sheet(isPresented: $showStrictSignupAudit) {
                ManagerAppearanceProvider(
                    sidebarStyle: ManagerSidebarStyle.resolve(sidebarStyleRaw),
                    colorTheme: ManagerColorTheme.resolve(colorThemeRaw)
                ) {
                    StrictSignupAuditSheet(model: model, editor: editor, isNew: original == nil)
                        .dismissOnOutsideClick()
                }
            }
            .sheet(isPresented: $showInlineNewProxy) {
                ManagerAppearanceProvider(
                    sidebarStyle: ManagerSidebarStyle.resolve(sidebarStyleRaw),
                    colorTheme: ManagerColorTheme.resolve(colorThemeRaw)
                ) {
                    ProxyEditorView(
                        model: model,
                        original: nil,
                        allowUpstream: true,
                        selectSavedProxy: false
                    ) { saved in
                        editor.values.proxyID = saved.id
                    }
                    .dismissOnOutsideClick()
                }
            }
            .sheet(isPresented: $showInlineNewSubscription) {
                ManagerAppearanceProvider(
                    sidebarStyle: ManagerSidebarStyle.resolve(sidebarStyleRaw),
                    colorTheme: ManagerColorTheme.resolve(colorThemeRaw)
                ) {
                    SubscriptionEditorView(model: model, selectSavedSubscription: false) { saved in
                        editor.values.subscriptionID = saved.id
                        let runnableNodes = saved.nodes.filter { (try? $0.validateForRuntime()) != nil }
                        editor.values.nodeName = runnableNodes.first?.name
                    }
                    .dismissOnOutsideClick()
                }
            }
    }

    private var baseContent: some View {
        VStack(spacing: 0) {
            editorForm
            Divider()
            footerBar
        }
        .frame(width: inline ? nil : 620, height: inline ? nil : 600)
        .disabled(editor.isSaving)
        .interactiveDismissDisabled(editor.isSaving || hasUnsavedModalInput)
        .outsideClickDismissDisabled(editor.isSaving || hasUnsavedModalInput)
        .onChange(of: editor.values.subscriptionID) { handleSubscriptionChange() }
        .onChange(of: editor.values.outboundKind) { handleOutboundKindChange() }
        .onChange(of: editor.values.bypassSystemProxy) { handleBypassSystemProxyChange() }
        .onChange(of: editor.values.localNetworkInterface) {
            editor.errorText = nil
            syncAutomaticWebRTCState()
        }
    }

    private var editorForm: some View {
        Form {
            if inline, let original {
                Section {
                    ProfileDetailHeader(model: model, profile: original, editor: editor)
                }

                if !model.profileGroups.isEmpty {
                    Section {
                        Picker("所属分组", selection: Binding(
                            get: { model.effectiveGroupID(for: original) },
                            set: { newGroupID in
                                guard newGroupID != model.effectiveGroupID(for: original) else { return }
                                model.moveProfile(original.id, toGroup: newGroupID)
                            }
                        )) {
                            Text("未分组").tag(UUID?.none)
                            ForEach(model.profileGroups) { group in
                                Text(group.name).tag(UUID?.some(group.id))
                            }
                        }
                    }
                }

                networkSection
                regionSection
                StartupTabsSection(tabs: $editor.values.startupTabs, showsAllValidationErrors: editor.errorText != nil)
                ProfileExtensionsSection(model: model, profile: original)
                deviceModelSection
                privacySection
                ProfileMetadataSections(model: model, profile: original)
                otherSection(original: original)
            } else {
                modalIdentitySection
                networkSection
                regionSection
                StartupTabsSection(tabs: $editor.values.startupTabs, showsAllValidationErrors: editor.errorText != nil)
                deviceModelSection
                privacySection
                otherSection(original: nil)
            }
        }
        .formStyle(.grouped)
    }

    private var footerBar: some View {
        HStack(spacing: 10) {
            if let errorText = editor.errorText {
                Label(errorText, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .lineLimit(2)
            } else if let original, model.runState(original.id) != .stopped {
                Label("这个环境正在运行，修改在下次启动时生效", systemImage: "info.circle")
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if editor.isSaving { ProgressView().controlSize(.small) }
            if inline, let original {
                if editor.hasChanges { Text("未保存的修改").foregroundStyle(.secondary).lineLimit(1) }
                Button("还原") {
                    strictSignupFeedback = nil
                    editor.reset(to: model.profile(original.id) ?? original)
                }
                .fixedSize(horizontal: true, vertical: false)
                .disabled(!editor.hasChanges && editor.errorText == nil)
            } else {
                Button("取消", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .fixedSize(horizontal: true, vertical: false)
            }
            Button(original == nil ? L10n.text("创建") : L10n.text("保存")) { save() }
                .keyboardShortcut(.defaultAction)
                .fixedSize(horizontal: true, vertical: false)
                .disabled(editor.values.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (inline && !editor.hasChanges))
        }
        .padding(16)
    }

    private func handleSubscriptionChange() {
        // 单节点订阅仅在该节点可运行时自动选中，否则保持未选中；多节点订阅保留仍然有效的原选择。
        if let nodes = selectedSubscription?.nodes, nodes.count == 1 {
            editor.values.nodeName = (try? nodes[0].validateForRuntime()) != nil ? nodes[0].name : nil
        } else if let nodeName = editor.values.nodeName, selectedSubscription?.nodes.contains(where: { $0.name == nodeName }) != true {
            editor.values.nodeName = nil
        }
        editor.errorText = nil
    }

    private func handleOutboundKindChange() {
        editor.errorText = nil
        strictSignupFeedback = nil
        if editor.values.outboundKind != .direct {
            editor.values.bypassSystemProxy = false
            editor.values.localNetworkInterface = nil
        }
        syncAutomaticWebRTCState()
        // 新环境：选了代理或节点就默认跟随代理出口；若随后又切回直连，对称还原自动开启的跟随项。
        guard original == nil else { return }
        if editor.values.outboundKind == .direct {
            if autoEnabledFollowProxyLanguage && editor.values.languageSource == .proxy {
                editor.values.languageSource = .system
            }
            if autoEnabledFollowProxyTimeZone && editor.values.timeZoneSource == .proxy {
                editor.values.timeZoneSource = .system
            }
            autoEnabledFollowProxyLanguage = false
            autoEnabledFollowProxyTimeZone = false
            return
        }
        if editor.values.languageSource == .system {
            editor.values.languageSource = .proxy
            autoEnabledFollowProxyLanguage = true
        }
        if editor.values.timeZoneSource == .system {
            editor.values.timeZoneSource = .proxy
            autoEnabledFollowProxyTimeZone = true
        }
    }

    private func handleBypassSystemProxyChange() {
        editor.errorText = nil
        if !editor.values.bypassSystemProxy {
            editor.values.localNetworkInterface = nil
        }
        syncAutomaticWebRTCState()
    }

    private func handleModeChange() {
        if editor.values.mode == .ephemeral {
            editor.values.cleanDisposable = false
            if original == nil {
                strictSignupFeedback = nil
            }
        }
    }

    private var outboundPicker: some View {
        Picker("出站", selection: $editor.values.outboundKind) {
            Text("直连").tag(OutboundKind.direct)
            Text("独立代理").tag(OutboundKind.proxy)
            Text("订阅节点").tag(OutboundKind.node)
            Text("高级 JSON").tag(OutboundKind.custom)
        }
    }

    // MARK: - 表单分区

    private var modalIdentitySection: some View {
        Section {
            TextField("名称", text: $editor.values.name, prompt: Text("例如：美国-工作"))
            Picker("沙盒模式", selection: $editor.values.mode) {
                Text("持久").tag(ProfileMode.persistent)
                Text("临时").tag(ProfileMode.ephemeral)
            }
            .pickerStyle(.segmented)
            .disabled(original != nil)
            if editor.values.mode == .persistent {
                Toggle(isOn: $editor.values.cleanDisposable) {
                    Text("洁净注册试用")
                    Text("底层使用持久存储避开无痕检测；关闭窗口时询问转为正式环境或彻底销毁数据。")
                }
            }
            if !model.profileGroups.isEmpty {
                Picker("所属分组", selection: $editor.values.groupID) {
                    Text("未分组").tag(UUID?.none)
                    ForEach(model.profileGroups) { group in
                        Text(group.name).tag(UUID?.some(group.id))
                    }
                }
            }
        } footer: {
            Text(DisplayText.modeDetail(editor.values.mode) + (original == nil ? L10n.text("。") : L10n.text("。模式创建后不能更改。")))
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var networkSection: some View {
        Section {
            if inline {
                outboundPicker.pickerStyle(.menu)
            } else {
                outboundPicker
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .accessibilityLabel(L10n.text("出站"))
            }
            switch editor.values.outboundKind {
            case .direct:
                Toggle(isOn: $editor.values.bypassSystemProxy) {
                    Text("强制使用本机网络")
                    Text("即使电脑开着 Clash 等代理软件或 VPN，这个窗口也直接走指定物理网卡，不影响其他软件。")
                }
                if editor.values.bypassSystemProxy {
                    LocalNetworkOutboundView(model: model, probeState: model.probeState, editor: editor)
                }
            case .custom:
                CustomOutboundJSONEditor(json: $editor.values.customJSON)
            case .proxy:
                LabeledContent("代理") {
                    HStack(spacing: 6) {
                        Button { showProxyPicker = true } label: {
                            HStack(spacing: 6) {
                                if let proxy = editor.values.proxyID.flatMap(model.proxy) {
                                    Text(proxy.name)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .help("\(proxy.name) · \(DisplayText.proxyKind(proxy.kind)) · \(proxy.host):\(proxy.port)")
                                    Text(DisplayText.proxyKind(proxy.kind))
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                    if proxy.upstream != nil {
                                        Text("两跳")
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(palette.persistentPillText)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Capsule().fill(palette.persistentPillBackground))
                                            .fixedSize(horizontal: true, vertical: false)
                                    }
                                } else if let missingID = editor.values.proxyID {
                                    Text(L10n.text("已被删除的代理（%@）", String(missingID.uuidString.prefix(8))))
                                        .foregroundStyle(palette.dangerBadgeText)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                } else {
                                    Text("选择代理…")
                                        .lineLimit(1)
                                }
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.caption)
                                    .accessibilityHidden(true)
                            }
                        }
                        .popover(isPresented: $showProxyPicker, arrowEdge: .trailing) {
                            ProxyPickerPopover(
                                model: model,
                                probeState: model.probeState,
                                selection: editor.values.proxyID,
                                currentProfileID: original?.id
                            ) { chosenID in
                                editor.values.proxyID = chosenID
                                showProxyPicker = false
                            } onAddNew: {
                                showProxyPicker = false
                                showInlineNewProxy = true
                            }
                        }

                        Button {
                            showInlineNewProxy = true
                        } label: {
                            Image(systemName: "plus")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("就地新增代理并自动选中")
                        .accessibilityLabel(L10n.text("就地新增代理并自动选中"))
                    }
                }
                if model.proxies.isEmpty {
                    HStack(spacing: 8) {
                        Text("还没有独立代理。可直接点击右侧「+」新增，或在左下角「代理与订阅」工作台批量导入。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("新增代理…") { showInlineNewProxy = true }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                if let proxy = editor.values.proxyID.flatMap(model.proxy) {
                    ProfileSelectedProxyStatusRow(model: model, probeState: model.probeState, proxy: proxy)
                }
            case .node:
                HStack(spacing: 6) {
                    Picker("订阅", selection: $editor.values.subscriptionID) {
                        Text("选择订阅").tag(UUID?.none)
                        ForEach(model.subscriptions) { subscription in
                            Text(L10n.text("%@（%lld 个节点）", subscription.name, subscription.nodes.count)).tag(UUID?.some(subscription.id))
                        }
                        if let subID = editor.values.subscriptionID, model.subscription(subID) == nil {
                            Text(L10n.text("已删除的订阅（%@）", String(subID.uuidString.prefix(8)))).tag(UUID?.some(subID))
                        }
                    }
                    Button {
                        showInlineNewSubscription = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("就地添加订阅并自动选中")
                    .accessibilityLabel(L10n.text("就地添加订阅并自动选中"))
                }
                if model.subscriptions.isEmpty {
                    HStack(spacing: 8) {
                        Text("还没有订阅。可直接点击右侧「+」添加订阅链接、节点或 Clash 文件。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("添加订阅…") { showInlineNewSubscription = true }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                LabeledContent("节点") {
                    let hasDuplicateSelectedName = selectedNode.map { node in
                        (selectedSubscription?.nodes.filter { $0.name == node.name }.count ?? 0) > 1
                    } ?? false
                    Button { showNodePicker = true } label: {
                        HStack(spacing: 6) {
                            if let node = selectedNode {
                                let endpoint = "\(node.server):\(node.serverPort)"
                                Text(node.name)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help("\(node.name) · \(DisplayText.nodeType(node.type)) · \(endpoint)")
                                if hasDuplicateSelectedName {
                                    Text(verbatim: endpoint)
                                        .font(.caption2)
                                        .monospaced()
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                ProtocolBadge(type: node.type)
                                    .fixedSize(horizontal: true, vertical: false)
                            } else {
                                Text(editor.values.nodeName.map { L10n.text("「%@」已不在订阅里", $0) } ?? L10n.text("选择节点…"))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption)
                                .accessibilityHidden(true)
                        }
                    }
                    .disabled(selectedSubscription == nil)
                    .popover(isPresented: $showNodePicker, arrowEdge: .trailing) {
                        NodePickerView(
                            model: model,
                            probeState: model.probeState,
                            subscriptionID: selectedSubscription?.id,
                            nodes: selectedSubscription?.nodes ?? [],
                            selection: editor.values.nodeName,
                            currentProfileID: editor.original?.id
                        ) { name in
                            editor.values.nodeName = name
                            showNodePicker = false
                        }
                    }
                }
                if let subID = selectedSubscription?.id, let node = selectedNode {
                    ProfileSelectedNodeStatusRow(model: model, probeState: model.probeState, subscriptionID: subID, node: node)
                }
            }
        } header: {
            Text("网络")
        } footer: {
            if showsOutboundFooter {
                Text(outboundFooter)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var regionSection: some View {
        Section {
            regionSourcePicker(L10n.text("语言"), selection: $editor.values.languageSource, isLanguage: true)
            if editor.values.languageSource == .custom {
                LabeledContent("语言标签") {
                    HStack(spacing: 6) {
                        TextField("语言标签", text: $editor.values.languages, prompt: Text("例如 en-US, en"))
                            .labelsHidden()
                            .autocorrectionDisabled()
                        Menu {
                            ForEach(Self.languagePresets, id: \.value) { preset in
                                Button(L10n.text(preset.title) + "  " + preset.value) { editor.values.languages = preset.value }
                            }
                        } label: {
                            Image(systemName: "character.bubble")
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .help("常用语言")
                        .accessibilityLabel(L10n.text("常用语言"))
                    }
                }
            }
            regionSourcePicker(L10n.text("时区"), selection: $editor.values.timeZoneSource)
            if editor.values.timeZoneSource == .custom {
                LabeledContent("时区标识") {
                    HStack(spacing: 6) {
                        TextField("时区标识", text: $editor.values.timeZone, prompt: Text("例如 America/Los_Angeles"))
                            .labelsHidden()
                            .autocorrectionDisabled()
                        TimeZoneMenu(selection: $editor.values.timeZone)
                    }
                }
            }
        } header: {
            Text("区域与语言")
        } footer: {
            if !inline {
                Text(regionFooter)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var deviceModelSection: some View {
        Section {
            Picker(inline ? L10n.text("机型") : L10n.text("模拟机型"), selection: $editor.values.deviceModel) {
                Text("跟随系统（默认）").tag(String?.none)
                ForEach(MacDeviceModel.categories, id: \.self) { category in
                    Section(L10n.text(category)) {
                        ForEach(MacDeviceModel.presets.filter { $0.category == category }) { preset in
                            Text(preset.name).tag(String?.some(preset.id))
                        }
                    }
                }
            }
            if let preset = editor.values.deviceModel.flatMap(MacDeviceModel.preset) {
                LabeledContent("芯片规格", value: DisplayText.hardware(preset))
                LabeledContent("屏幕", value: DisplayText.screen(preset))
                LabeledContent("网页看到的", value: DisplayText.webVisible(preset))
                LabeledContent("推荐视口", value: DisplayText.viewport(preset))
            }
        } header: {
            Text("机型模拟")
        } footer: {
            Text(DisplayText.deviceModelNote)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var localDirectResolution: LocalDirectResolution {
        LocalNetworkInterfaceResolver.evaluate(
            from: model.localNetworkSnapshot,
            pinned: editor.values.localNetworkInterface
        )
    }

    private var shouldRecommendDisablingWebRTC: Bool {
        if editor.values.outboundKind != .direct { return true }
        guard editor.values.bypassSystemProxy else { return false }
        return localDirectResolution.isIsolatedFromPrimary
            || (model.localNetworkSnapshot.hasActiveProxyOrTunnel && localDirectResolution.onlineService != nil)
    }

    private var shouldAutoDisableWebRTC: Bool {
        editor.values.outboundKind != .direct
            || (editor.values.bypassSystemProxy && localDirectResolution.isIsolatedFromPrimary)
    }

    private func syncAutomaticWebRTCState() {
        let originalWasPlainDirect: Bool = {
            guard let original else { return true }
            if original.hasOutboundProxy { return false }
            if original.bypassSystemProxy,
               LocalNetworkInterfaceResolver.evaluate(
                   from: model.localNetworkSnapshot,
                   pinned: original.localNetworkInterface
               ).isIsolatedFromPrimary {
                return false
            }
            return true
        }()
        guard !editor.userToggledWebRTC, original == nil || originalWasPlainDirect else { return }
        if shouldAutoDisableWebRTC {
            editor.values.spi.insert(.disableWebRTC)
        } else if original == nil {
            editor.values.spi.remove(.disableWebRTC)
        }
    }

    private var privacySection: some View {
        let isNew = original == nil
        let isStrictPresetApplied = editor.values.matchesStrictSignupPreset(
            isNew: isNew,
            shouldDisableWebRTC: shouldRecommendDisablingWebRTC
        )
        return Section {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("强风控注册 / 支付兼容")
                    Text("适用于甲骨文云注册、3DS 绑卡验证：关闭高级防指纹与智能防跟踪、允许自动弹窗并忽略全局扩展。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                HStack(spacing: 6) {
                    Button {
                        showStrictSignupAudit = true
                    } label: {
                        Label("注册体检", systemImage: "stethoscope")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    if isStrictPresetApplied {
                        SemanticStatusBadge(
                            title: L10n.text("已适配"),
                            systemImage: "checkmark.shield",
                            tone: .positive
                        )
                    } else {
                        Button("一键套用") {
                            let switched = editor.values.applyStrictSignupPreset(
                                isNew: isNew,
                                shouldDisableWebRTC: shouldRecommendDisablingWebRTC
                            )
                            if shouldRecommendDisablingWebRTC {
                                editor.userToggledWebRTC = true
                            }
                            if switched {
                                strictSignupFeedback = L10n.text("已套用强风控注册配置，并切换为洁净持久环境以避开无痕存储风控（关闭窗口时可转正或销毁）。")
                            } else if !isNew && editor.values.mode == .ephemeral {
                                strictSignupFeedback = L10n.text("已套用强风控注册配置。当前环境为临时模式，若仍触发无痕检测建议新建洁净持久环境。")
                            } else {
                                strictSignupFeedback = L10n.text("已套用强风控注册配置，请确认后点击保存。")
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
            if isStrictPresetApplied, let feedback = strictSignupFeedback {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .font(.caption)
                        .foregroundStyle(palette.positiveBadgeText)
                    Text(feedback)
                        .font(.caption)
                        .foregroundStyle(palette.positiveBadgeText)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 8).fill(palette.positiveBadgeBackground))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.positiveBadgeBorder, lineWidth: 1))
            }
            ForEach(SPIFeatures.tokens, id: \.name) { token in
                let text = DisplayText.spi(token.feature)
                Toggle(isOn: binding(for: token.feature)) {
                    Text(text.title)
                    Text(text.detail)
                }
            }
            Toggle(isOn: $editor.values.hideApplePayCardStatus) {
                Text("隐藏 Apple Pay 银行卡状态")
                Text("仅在 Safari 专有接口开启时生效。关闭银行卡状态查询以改善检测兼容性；不提供 Apple Pay 支付权限。修改后重启环境生效。")
            }
            .disabled(!editor.values.spi.contains(.safariAPIs))
            Toggle(isOn: $editor.values.disableTrackingPrevention) {
                Text("关闭智能防跟踪（ITP）")
                Text("允许第三方支付网关与 3DS 验证 iframe 跨站读取 Cookie；注册强风控站点或绑卡失败时建议开启。")
            }
            Toggle(isOn: $editor.values.allowAutomaticPopups) {
                Text("允许网页自动打开弹窗")
                Text("允许异步脚本触发 window.open（兼容银行 3DS 验证等非点击直触发弹窗）。")
            }
            Toggle(isOn: $editor.values.ignoreGlobalExtensions) {
                Text("忽略全局启用的扩展")
                Text("本环境不继承全局扩展，仅加载单独为本环境启用的扩展，避免广告拦截器或油猴脚本干扰注册与支付。")
            }
            Toggle(isOn: $editor.values.allowsLocalNetworkAccess) {
                Text("允许网页访问本地网络")
                Text("默认阻止公网网页和扩展探测本机端口与局域网设备（不影响直接打开本地网址，也不影响浏览器通过本机 127.0.0.1 代理出网）。仅在需要本机应用 OAuth 回调到 127.0.0.1 等场景时开启，修改后重启环境生效。")
            }
        } header: {
            Text("隐私与指纹保护")
        } footer: {
            Text("基于系统 WebKit 原生能力实现，不向网页注入任何篡改脚本。高级隐私保护、Safari 专有接口与字体、按语言收窄字体已默认开启；配置代理、节点或锁定副网卡隔离时默认一并关闭 WebRTC，防止出口分裂。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func otherSection(original: Profile?) -> some View {
        Section("其他") {
            TextField("备注", text: $editor.values.notes, prompt: Text("可选"), axis: .vertical)
                .lineLimit(3...6)
            if inline, let original {
                LabeledContent("创建时间", value: original.createdAt.formatted(date: .long, time: .shortened))
                LabeledContent("环境 ID") {
                    Text(original.id.uuidString).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                }
            }
        }
    }

    private var selectedSubscription: Subscription? {
        editor.values.subscriptionID.flatMap(model.subscription)
    }

    private var selectedNode: SubscriptionNode? {
        guard let nodeName = editor.values.nodeName else { return nil }
        return selectedSubscription?.nodes.first { $0.name == nodeName }
    }

    private var showsOutboundFooter: Bool {
        !inline || editor.values.outboundKind == .custom || editor.values.outboundKind == .direct
    }

    private var outboundFooter: String {
        switch editor.values.outboundKind {
        case .direct:
            guard editor.values.bypassSystemProxy else {
                return L10n.text("不设置应用内代理；如果电脑开着代理软件或 VPN，这个窗口会跟着电脑一起走。")
            }
            if case .pinnedOnline(let resolved, _) = LocalNetworkInterfaceResolver.evaluate(
                from: model.localNetworkSnapshot,
                pinned: editor.values.localNetworkInterface
            ) {
                return L10n.text("已锁定经 %@（%@）直连；若该网络断开，窗口会直接停止加载，绝不回退到其他网卡或代理软件。切网后重启本环境生效。", resolved.resolvedDisplayName, resolved.interfaceName)
            }
            return L10n.text("支持启动前实时 DNS 探活兜底并自动放行本机 localhost。若目标网络断开，窗口将严格停止加载，绝不回退到代理软件；切网后重启环境生效。")
        case .custom: return L10n.text("保存前使用 sing-box 校验，校验成功不代表节点可达。配置随环境保存，修改在下次启动时生效；本地入站和默认路由由应用管理。")
        case .proxy: return L10n.text("可在左下角「代理与订阅」工作台或直接点击上方「+」管理 HTTP / SOCKS5 代理和前置连接，供多个环境复用。已配置前置时使用完整两跳链路，修改后需重启环境。")
        case .node: return L10n.text("启动时为这个环境单独起一个 sing-box，把节点转成本地 SOCKS5 交给 WebKit；节点连不上时页面加载失败，不会退回直连。节点按名字匹配，订阅刷新后仍然有效。")
        }
    }

    private var regionFooter: String {
        guard editor.values.languageSource == .proxy || editor.values.timeZoneSource == .proxy else {
            return L10n.text("自动语言按配置的时区匹配；未设置地区时区时跟随系统。自定义语言优先，字体按生效语言过滤。修改后需重启环境。")
        }
        if editor.values.outboundKind == .direct && editor.values.bypassSystemProxy {
            return L10n.text("跟随本机网卡出口：每次启动经目标物理网卡查询出口地区与时区，时区跟随时一并开启引擎层同步；查询失败时跟随系统。自定义语言优先。")
        }
        return L10n.text("跟随代理：每次启动经代理查询出口地区和时区，时区跟随时一并开启引擎层同步。自动语言优先匹配生效时区；查询失败时按节点名称推断，仍无法判断则跟随系统。自定义语言优先。")
    }

    /// 选了「自定义」却没填：报错，不悄悄存成「跟随系统」。
    static func customRegionError(languageSource: RegionSource, languages: String, timeZoneSource: RegionSource, timeZone: String) -> String? {
        if languageSource == .custom, !languages.split(separator: ",").contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
            return L10n.text("请填写语言标签（例如 en-US, en），或改选「跟随时区」。")
        }
        if timeZoneSource == .custom, timeZone.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return L10n.text("请填写时区（例如 America/Los_Angeles），或改选「跟随系统」。")
        }
        return nil
    }

    private func regionSourcePicker(_ title: String, selection: Binding<RegionSource>, isLanguage: Bool = false) -> some View {
        let followLabel = editor.values.outboundKind == .direct
            ? L10n.text("跟随出口（按出口 IP 自动匹配）")
            : DisplayText.followProxy
        return Picker(title, selection: selection) {
            Text(followLabel).tag(RegionSource.proxy)
            if isLanguage {
                Text("跟随时区").tag(RegionSource.system)
            } else {
                Text("跟随系统").tag(RegionSource.system)
            }
            Text("自定义").tag(RegionSource.custom)
        }
    }

    /// 新环境默认开启全部原生隐私保护（直连时 WebRTC 和 WebGPU 除外，配置代理时一并开启关闭 WebRTC），持久和临时环境一样。
    static func defaultSPI(for mode: ProfileMode, hasProxy: Bool = false) -> SPIFeatures {
        SPIFeatures.defaultFeatures(hasProxy: hasProxy)
    }

    private func binding(for feature: SPIFeatures) -> Binding<Bool> {
        Binding(
            get: { editor.values.spi.contains(feature) },
            set: { enabled in
                if feature == .disableWebRTC { editor.userToggledWebRTC = true }
                if enabled { editor.values.spi.insert(feature) } else { editor.values.spi.remove(feature) }
            }
        )
    }

    private func save() {
        Task { @MainActor in
            if await editor.save(using: model, selectSavedProfile: !inline) {
                strictSignupFeedback = nil
                if !inline { dismiss() }
            }
        }
    }

}

/// 常用时区 + 按地区分组的完整列表。
struct TimeZoneMenu: View {
    @Binding var selection: String

    private static let common = [
        "America/Los_Angeles", "America/Denver", "America/Chicago", "America/New_York",
        "Europe/London", "Europe/Paris", "Europe/Berlin",
        "Asia/Tokyo", "Asia/Seoul", "Asia/Bangkok", "Asia/Singapore", "Asia/Hong_Kong", "Asia/Taipei", "Asia/Shanghai",
        "Australia/Sydney",
    ]

    private static let regions: [(name: String, zones: [String])] = Dictionary(
        grouping: TimeZone.knownTimeZoneIdentifiers.filter { $0.contains("/") },
        by: { String($0.prefix { $0 != "/" }) }
    )
    .map { (name: $0.key, zones: $0.value.sorted()) }
    .sorted { $0.name < $1.name }

    var body: some View {
        Menu {
            Section("常用") {
                ForEach(Self.common, id: \.self) { zone in
                    Button(DisplayText.timeZone(zone)) { selection = zone }
                }
            }
            Divider()
            ForEach(Self.regions, id: \.name) { region in
                Menu(region.name) {
                    ForEach(region.zones, id: \.self) { zone in
                        Button(zone) { selection = zone }
                    }
                }
            }
        } label: {
            Image(systemName: "globe")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("选择时区")
        .accessibilityLabel(L10n.text("选择时区"))
    }
}

/// 环境页已选独立代理的紧凑状态行：展示地址/两跳路径、最新延迟与快捷测速、编辑入口（不离开当前环境页）。
private struct ProfileSelectedProxyStatusRow: View {
    let model: ManagerModel
    @ObservedObject var probeState: ManagerProbeState
    let proxy: ProxySettings
    @AppStorage(ManagerSidebarStyle.defaultsKey) private var sidebarStyleRaw = ManagerSidebarStyle.defaultStyle.rawValue
    @AppStorage(ManagerColorTheme.defaultsKey) private var colorThemeRaw = ManagerColorTheme.defaultTheme.rawValue
    @State private var editingProxy: ProxySettings?

    var body: some View {
        let state = probeState.proxyTests[proxy.id]
        let endpoint = "\(proxy.host):\(proxy.port)"
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: endpoint)
                    .font(.caption)
                    .monospaced()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(endpoint)
                if proxy.upstream != nil {
                    let path = model.connectionPath(proxy)
                    Text(path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(path)
                }
            }
            Spacer(minLength: 6)
            ProxyLatencyView(state: state)
                .font(.caption)
                .fixedSize(horizontal: true, vertical: false)
            if state == .running {
                Button("取消") { model.cancelProxyTest(proxy.id) }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .fixedSize(horizontal: true, vertical: false)
            } else {
                Button("测速") { model.testProxy(proxy) }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .fixedSize(horizontal: true, vertical: false)
            }
            Button("编辑…") { editingProxy = proxy }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .fixedSize(horizontal: true, vertical: false)
        }
        .sheet(item: $editingProxy) { current in
            ManagerAppearanceProvider(
                sidebarStyle: ManagerSidebarStyle.resolve(sidebarStyleRaw),
                colorTheme: ManagerColorTheme.resolve(colorThemeRaw)
            ) {
                ProxyEditorView(
                    model: model,
                    original: current,
                    allowUpstream: true,
                    selectSavedProxy: false
                )
                .dismissOnOutsideClick()
            }
        }
    }
}

/// 环境页已选订阅节点的紧凑状态行：展示延迟、单点测速以及 `SOCKS5+TLS` 不可运行拦截提醒。
private struct ProfileSelectedNodeStatusRow: View {
    let model: ManagerModel
    @ObservedObject var probeState: ManagerProbeState
    let subscriptionID: UUID
    let node: SubscriptionNode
    @Environment(\.managerAppearancePalette) private var palette

    private var runtimeError: String? {
        do {
            try node.validateForRuntime()
            return nil
        } catch {
            return DisplayText.describe(error)
        }
    }

    var body: some View {
        let state = probeState.nodeTestState(subscriptionID: subscriptionID, node: node)
        let endpoint = "\(node.server):\(node.serverPort)"
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(verbatim: endpoint)
                    .font(.caption)
                    .monospaced()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(endpoint)
                if node.type == .mieru {
                    MieruTunnelLimitationBadgeView(
                        policy: model.hostVPNPolicy,
                        hasActiveTunnel: model.localNetworkSnapshot.hasActiveTunnel,
                        nodeType: node.type,
                        style: .compactBadge
                    )
                }
                Spacer(minLength: 6)
                if runtimeError == nil {
                    ProxyLatencyView(state: state)
                        .font(.caption)
                        .fixedSize(horizontal: true, vertical: false)
                    Button("测速") { model.testNodes([node], subscriptionID: subscriptionID) }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .fixedSize(horizontal: true, vertical: false)
                        .disabled(state == .running || state == .queued)
                }
            }
            if let runtimeError {
                Label(runtimeError, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(palette.dangerBadgeText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// 带搜索、协议筛选、键盘导航、延迟与占用人数透出的独立代理弹出选择器。
struct ProxyPickerPopover: View {
    let model: ManagerModel
    @ObservedObject var probeState: ManagerProbeState
    let selection: UUID?
    let currentProfileID: UUID?
    let onSelect: (UUID) -> Void
    let onAddNew: () -> Void

    @Environment(\.managerAppearancePalette) private var palette
    @FocusState private var focus: PickerFocus?
    @State private var query = ""
    @State private var kindFilter: ProxyKind?

    private enum PickerFocus: Hashable {
        case search
        case list
    }
    @State private var highlightedProxyID: UUID?

    private var filteredProxies: [ProxySettings] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return model.proxies.filter { proxy in
            if let kindFilter, proxy.kind != kindFilter { return false }
            guard !trimmed.isEmpty else { return true }
            return proxy.name.localizedCaseInsensitiveContains(trimmed)
                || proxy.host.localizedCaseInsensitiveContains(trimmed)
                || "\(proxy.port)".contains(trimmed)
        }
    }

    var body: some View {
        let currentProxies = filteredProxies
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                TextField("搜索代理名称、主机或端口", text: $query)
                    .multilineTextAlignment(.leading)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                    .focused($focus, equals: .search)
                    .onSubmit {
                        guard !isCurrentTextInputComposing() else { return }
                        _ = confirmHighlightedOrFirst(in: currentProxies)
                    }
                Button {
                    onAddNew()
                } label: {
                    Label("新增", systemImage: "plus")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(10)

            HStack(spacing: 6) {
                filterPill(title: L10n.text("全部"), kind: nil)
                filterPill(title: "SOCKS5", kind: .socks5)
                filterPill(title: "HTTP CONNECT", kind: .httpConnect)
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 8)

            Divider()

            if currentProxies.isEmpty {
                ContentUnavailableView {
                    Label(model.proxies.isEmpty ? L10n.text("还没有独立代理") : L10n.text("没有匹配的代理"), systemImage: "network")
                } description: {
                    Text(model.proxies.isEmpty ? L10n.text("点击上方「新增」创建一个代理。") : L10n.text("调整关键词或协议筛选后重试。"))
                } actions: {
                    if model.proxies.isEmpty {
                        Button("新增代理…") { onAddNew() }.buttonStyle(.borderedProminent)
                    } else {
                        Button("重置筛选") { query = ""; kindFilter = nil }.buttonStyle(.bordered)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { scrollProxy in
                    List(currentProxies) { proxy in
                        let users = model.directProfiles(using: proxy).filter { $0.id != currentProfileID }
                        let testState = probeState.proxyTests[proxy.id]
                        let isSelected = proxy.id == selection
                        let isHighlighted = highlightedProxyID == proxy.id
                        HStack(spacing: 8) {
                            Button { onSelect(proxy.id) } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "checkmark")
                                        .font(.caption.weight(.bold))
                                        .foregroundStyle(isHighlighted ? palette.selectedRowText : palette.primaryText)
                                        .opacity(isSelected ? 1 : 0)
                                        .accessibilityHidden(true)
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(proxy.name)
                                                .font(.callout.weight(.medium))
                                                .foregroundStyle(isHighlighted ? palette.selectedRowText : palette.primaryText)
                                                .lineLimit(1)
                                                .truncationMode(.tail)
                                            if proxy.upstream != nil {
                                                Text("两跳")
                                                    .font(.caption2.weight(.medium))
                                                    .foregroundStyle(isHighlighted ? palette.selectedPillText : palette.persistentPillText)
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 1)
                                                    .background(Capsule().fill(isHighlighted ? palette.selectedPillBackground : palette.persistentPillBackground))
                                                    .fixedSize(horizontal: true, vertical: false)
                                            }
                                            if !users.isEmpty {
                                                Text(L10n.text("%lld 个环境在用", users.count))
                                                    .font(.caption2.weight(.medium))
                                                    .foregroundStyle(isHighlighted ? Color.white : palette.warningBadgeText)
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 1)
                                                    .background(
                                                        Capsule().fill(
                                                            isHighlighted
                                                                ? Color.black.opacity(0.45)
                                                                : palette.warningBadgeBackground
                                                        )
                                                    )
                                                    .fixedSize(horizontal: true, vertical: false)
                                                    .help(users.map(\.name).joined(separator: L10n.text("、")))
                                            }
                                        }
                                        Text(verbatim: "\(DisplayText.proxyKind(proxy.kind)) · \(proxy.host):\(proxy.port)")
                                            .font(.caption)
                                            .monospaced()
                                            .foregroundStyle(isHighlighted ? palette.selectedRowSubtitle : palette.secondaryText)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                    Spacer(minLength: 6)
                                    ContrastAwareLatencyView(state: testState, isHighlighted: isHighlighted)
                                        .font(.caption)
                                        .fixedSize(horizontal: true, vertical: false)
                                }
                                .padding(.vertical, 3)
                                .padding(.horizontal, 6)
                                .background(
                                    RoundedRectangle(cornerRadius: 6)
                                        .fill(isHighlighted ? palette.selectedRowBackground : Color.clear)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(isSelected ? .isSelected : [])

                            Button {
                                if testState == .running {
                                    model.cancelProxyTest(proxy.id)
                                } else {
                                    model.testProxy(proxy)
                                }
                            } label: {
                                Image(systemName: testState == .running ? "stop.circle" : "speedometer")
                            }
                            .buttonStyle(.borderless)
                            .help(testState == .running ? L10n.text("取消测试") : L10n.text("测试延迟"))
                            .accessibilityLabel(testState == .running ? L10n.text("取消测试") : L10n.text("测试延迟"))
                        }
                        .id(proxy.id)
                    }
                    .listStyle(.plain)
                    .focused($focus, equals: .list)
                    .onAppear {
                        if let currentID = selection, currentProxies.contains(where: { $0.id == currentID }) {
                            highlightedProxyID = currentID
                            scrollProxy.scrollTo(currentID, anchor: .center)
                        } else {
                            highlightedProxyID = currentProxies.first?.id
                        }
                    }
                    .onChange(of: highlightedProxyID) { _, nextID in
                        if let nextID {
                            scrollProxy.scrollTo(nextID)
                        }
                    }
                    .onChange(of: currentProxies.map(\.id)) { _, ids in
                        if let current = highlightedProxyID, ids.contains(current) {
                            return
                        }
                        highlightedProxyID = selection.flatMap { ids.contains($0) ? $0 : nil } ?? ids.first
                    }
                }
            }

            Divider()
            Text(L10n.text("共 %lld 个代理", currentProxies.count))
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(6)
        }
        .frame(width: 520, height: 430)
        .onKeyPress(.downArrow) {
            guard !isCurrentTextInputComposing() else { return .ignored }
            if focus != .search {
                focus = .list
            }
            moveHighlight(by: 1, in: currentProxies)
            return .handled
        }
        .onKeyPress(.upArrow) {
            guard !isCurrentTextInputComposing() else { return .ignored }
            if focus != .search {
                focus = .list
            }
            moveHighlight(by: -1, in: currentProxies)
            return .handled
        }
        .onKeyPress(.return) {
            guard !isCurrentTextInputComposing() else { return .ignored }
            guard focus == .list else { return .ignored }
            _ = confirmHighlightedOrFirst(in: currentProxies)
            return .handled
        }
        .task {
            await Task.yield()
            focus = .search
        }
    }

    private func filterPill(title: String, kind: ProxyKind?) -> some View {
        let active = kindFilter == kind
        return Button {
            kindFilter = kind
        } label: {
            Text(title)
                .font(.caption2.weight(.medium))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(active ? palette.accentForeground : palette.secondaryText)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(active ? palette.accentColor : palette.cardBackground))
                .overlay(Capsule().strokeBorder(active ? palette.accentColor : palette.borderColor, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func moveHighlight(by delta: Int, in currentProxies: [ProxySettings]) {
        guard !currentProxies.isEmpty else { return }
        if let current = highlightedProxyID, let index = currentProxies.firstIndex(where: { $0.id == current }) {
            let nextIndex = min(max(index + delta, 0), currentProxies.count - 1)
            highlightedProxyID = currentProxies[nextIndex].id
        } else {
            highlightedProxyID = delta > 0 ? currentProxies.first?.id : currentProxies.last?.id
        }
    }

    @discardableResult
    private func confirmHighlightedOrFirst(in currentProxies: [ProxySettings]) -> Bool {
        guard let target = currentProxies.first(where: { $0.id == highlightedProxyID }) ?? currentProxies.first else {
            return false
        }
        onSelect(target.id)
        return true
    }
}

/// 订阅节点选择：支持自动聚焦搜索、稳定容器方向键/回车导航（兼容中文输入法）、预计算百节点缓存、重名区分、协议筛选、仅看可用、选最快与占用数透出。
struct NodePickerView: View {
    let model: ManagerModel
    @ObservedObject var probeState: ManagerProbeState
    let subscriptionID: UUID?
    let nodes: [SubscriptionNode]
    let selection: String?
    var currentProfileID: UUID? = nil
    let onSelect: (String) -> Void

    @Environment(\.managerAppearancePalette) private var palette
    @FocusState private var focus: PickerFocus?
    @State private var query = ""
    @State private var latencyOrder = SortOrder.forward

    private enum PickerFocus: Hashable {
        case search
        case list
    }
    @State private var selectedProtocol: SubscriptionNodeType?
    @State private var onlyAvailable = false
    @State private var highlightedNodeID: UUID?
    @State private var nodeIndex: SubscriptionNodeIndex
    @State private var cachedRows: [SubscriptionNodeTableRow]
    @State private var cachedRunnableFiltered: [SubscriptionNode]
    @State private var cachedFastestRunnable: SubscriptionNodeTableRow?

    init(
        model: ManagerModel,
        probeState: ManagerProbeState,
        subscriptionID: UUID?,
        nodes: [SubscriptionNode],
        selection: String?,
        currentProfileID: UUID? = nil,
        onSelect: @escaping (String) -> Void
    ) {
        self.model = model
        self.probeState = probeState
        self.subscriptionID = subscriptionID
        self.nodes = nodes
        self.selection = selection
        self.currentProfileID = currentProfileID
        self.onSelect = onSelect

        let initialIndex = SubscriptionNodeIndex(nodes: nodes)
        let initialResult = initialIndex.makeSortedRows(
            query: "",
            protocolFilter: nil,
            onlyAvailable: false,
            sortOrder: [SubscriptionLatencyComparator(order: .forward)]
        ) { node in
            subscriptionID.flatMap { probeState.nodeTestState(subscriptionID: $0, node: node) }
        }
        _nodeIndex = State(initialValue: initialIndex)
        _cachedRows = State(initialValue: initialResult.rows)
        _cachedRunnableFiltered = State(initialValue: initialResult.runnableFiltered)
        _cachedFastestRunnable = State(initialValue: initialResult.fastestRunnable)
    }

    private var subscription: Subscription? {
        subscriptionID.flatMap(model.subscription)
    }

    private var usageByNodeName: [String: [Profile]] {
        guard let subscriptionID else { return [:] }
        return Dictionary(
            grouping: model.profiles.filter { $0.subscriptionID == subscriptionID && $0.id != currentProfileID },
            by: { $0.nodeName ?? "" }
        )
    }

    private var tunnelEscapePresentation: SubscriptionAllTimeoutEscapePresentation {
        guard let subscriptionID else {
            return SubscriptionAllTimeoutEscapePresentation.resolve(
                policy: model.hostVPNPolicy,
                hasActiveTunnel: false,
                testedNodeCount: 0,
                succeededNodeCount: 0,
                isTesting: false
            )
        }
        var tested = 0
        var succeeded = 0
        for node in nodes {
            switch probeState.nodeTestState(subscriptionID: subscriptionID, node: node) {
            case .success:
                tested += 1
                succeeded += 1
            case .failure:
                tested += 1
            case .queued, .running, nil:
                break
            }
        }
        return SubscriptionAllTimeoutEscapePresentation.resolve(
            policy: model.hostVPNPolicy,
            hasActiveTunnel: model.localNetworkSnapshot.hasActiveTunnel,
            testedNodeCount: tested,
            succeededNodeCount: succeeded,
            isTesting: probeState.isTestingNodes(subscriptionID: subscriptionID)
        )
    }

    private func rebuildIndexAndRows() {
        let updatedIndex = SubscriptionNodeIndex(nodes: nodes)
        nodeIndex = updatedIndex
        if let selectedProtocol, !updatedIndex.availableProtocols.contains(selectedProtocol) {
            self.selectedProtocol = nil
        }
        recomputeRows(using: updatedIndex)
    }

    private func recomputeRows(using index: SubscriptionNodeIndex? = nil) {
        let activeIndex = index ?? nodeIndex
        let computed = activeIndex.makeSortedRows(
            query: query,
            protocolFilter: selectedProtocol,
            onlyAvailable: onlyAvailable,
            sortOrder: [SubscriptionLatencyComparator(order: latencyOrder)]
        ) { node in
            subscriptionID.flatMap { probeState.nodeTestState(subscriptionID: $0, node: node) }
        }
        cachedRows = computed.rows
        cachedRunnableFiltered = computed.runnableFiltered
        cachedFastestRunnable = computed.fastestRunnable
        if let current = highlightedNodeID, computed.rows.contains(where: { $0.id == current }) {
            return
        }
        highlightedNodeID = computed.rows.first(where: { $0.node.name == selection })?.id ?? computed.rows.first?.id
    }

    var body: some View {
        let currentRows = cachedRows
        let runnableFilteredNodes = cachedRunnableFiltered
        let fastestRunnableRow = cachedFastestRunnable
        let usage = usageByNodeName
        let escape = tunnelEscapePresentation
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                TextField("搜索名称或服务器（↑↓ 选择，回车确认）", text: $query)
                    .multilineTextAlignment(.leading)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                    .focused($focus, equals: .search)
                    .onSubmit {
                        guard !isCurrentTextInputComposing() else { return }
                        _ = confirmHighlightedOrFirst(in: currentRows)
                    }
                if let sub = subscription, !model.isInline(sub) {
                    let isRefreshing = model.refreshing.contains(sub.id)
                    Button {
                        model.refresh(sub)
                    } label: {
                        if isRefreshing {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isRefreshing)
                    .help("刷新此订阅节点列表")
                    .accessibilityLabel(L10n.text("刷新此订阅节点列表"))
                }
            }
            .padding(10)

            if nodeIndex.availableProtocols.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        protocolPill(title: L10n.text("全部"), type: nil)
                        ForEach(nodeIndex.availableProtocols, id: \.self) { type in
                            protocolPill(title: DisplayText.nodeType(type), type: type)
                        }
                    }
                    .padding(.horizontal, 10)
                }
                .padding(.bottom, 8)
            }

            if escape.isVisible, let sub = subscription {
                SubscriptionAllTimeoutEscapeBannerView(presentation: escape) {
                    model.switchToHostVPNRelayAndRetest(subscription: sub)
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
            }

            Divider()

            if let subscriptionID {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        latencySortButton
                        onlyAvailableToggle
                        Spacer(minLength: 6)
                        if let fastest = fastestRunnableRow {
                            fastestButton(for: fastest)
                        }
                        batchTestButton(subscriptionID: subscriptionID, runnableNodes: runnableFilteredNodes)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 10) {
                            latencySortButton
                            onlyAvailableToggle
                            Spacer(minLength: 0)
                        }
                        HStack(spacing: 8) {
                            Spacer(minLength: 0)
                            if let fastest = fastestRunnableRow {
                                fastestButton(for: fastest)
                            }
                            batchTestButton(subscriptionID: subscriptionID, runnableNodes: runnableFilteredNodes)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                Divider()
            }

            if currentRows.isEmpty {
                ContentUnavailableView {
                    Label("没有匹配的节点", systemImage: "magnifyingglass")
                } description: {
                    Text(onlyAvailable
                         ? L10n.text("尚未有测速成功的节点，请先点击「测试当前列表」或关闭「仅看可用」。")
                         : L10n.text("没有找到符合当前关键词或协议筛选条件的节点。"))
                } actions: {
                    Button("重置筛选") {
                        query = ""
                        selectedProtocol = nil
                        onlyAvailable = false
                    }
                    .buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { scrollProxy in
                    List(currentRows) { row in
                        let node = row.node
                        let entry = nodeIndex.entryByID[row.id]
                        let blockedReason = entry?.runtimeBlockReason
                        let endpoint = entry?.endpoint ?? "\(node.server):\(node.serverPort)"
                        let duplicateTag = entry?.duplicateTag
                        let usedProfiles = usage[node.name] ?? []
                        let isSelected = node.name == selection
                        let isHighlighted = highlightedNodeID == node.id
                        HStack(spacing: 8) {
                            Button {
                                guard blockedReason == nil else { return }
                                onSelect(node.name)
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "checkmark")
                                        .font(.caption.weight(.bold))
                                        .foregroundStyle(isHighlighted ? palette.selectedRowText : palette.primaryText)
                                        .opacity(isSelected ? 1 : 0)
                                        .accessibilityHidden(true)
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 5) {
                                            Text(node.name)
                                                .lineLimit(1)
                                                .truncationMode(.tail)
                                                .foregroundStyle(
                                                    isHighlighted
                                                        ? palette.selectedRowText
                                                        : (blockedReason == nil ? palette.primaryText : palette.secondaryText)
                                                )
                                                .help(duplicateTag.map { "\(node.name) · \($0)" } ?? node.name)
                                            if let blockedReason {
                                                Text(node.type == .socks && node.tls ? L10n.text("暂不支持 TLS") : L10n.text("不可运行"))
                                                    .font(.caption2.weight(.medium))
                                                    .foregroundStyle(isHighlighted ? Color.white : palette.dangerBadgeText)
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 1)
                                                    .background(
                                                        Capsule().fill(
                                                            isHighlighted
                                                                ? Color(red: 0.62, green: 0.06, blue: 0.06).opacity(0.92)
                                                                : palette.dangerBadgeFill
                                                        )
                                                    )
                                                    .fixedSize(horizontal: true, vertical: false)
                                                    .help(blockedReason)
                                            }
                                            if !usedProfiles.isEmpty {
                                                Text(L10n.text("%lld 环境", usedProfiles.count))
                                                    .font(.caption2.weight(.medium))
                                                    .foregroundStyle(isHighlighted ? Color.white : palette.warningBadgeText)
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 1)
                                                    .background(
                                                        Capsule().fill(
                                                            isHighlighted
                                                                ? Color.black.opacity(0.45)
                                                                : palette.warningBadgeBackground
                                                        )
                                                    )
                                                    .fixedSize(horizontal: true, vertical: false)
                                                    .help(usedProfiles.map(\.name).joined(separator: L10n.text("、")))
                                            }
                                        }
                                        Text(verbatim: duplicateTag ?? endpoint)
                                            .font(.caption)
                                            .monospaced()
                                            .foregroundStyle(isHighlighted ? palette.selectedRowSubtitle : palette.secondaryText)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                            .help(duplicateTag ?? endpoint)
                                    }
                                    Spacer(minLength: 8)
                                    ProtocolBadge(type: node.type)
                                        .fixedSize(horizontal: true, vertical: false)
                                    if node.type == .mieru {
                                        MieruTunnelLimitationBadgeView(
                                            policy: model.hostVPNPolicy,
                                            hasActiveTunnel: model.localNetworkSnapshot.hasActiveTunnel,
                                            nodeType: node.type,
                                            style: .compactBadge
                                        )
                                    }
                                    if subscriptionID != nil && blockedReason == nil {
                                        ContrastAwareLatencyView(state: row.testState, isHighlighted: isHighlighted)
                                            .font(.caption)
                                            .fixedSize(horizontal: true, vertical: false)
                                    }
                                }
                                .padding(.vertical, 3)
                                .padding(.horizontal, 6)
                                .background(
                                    RoundedRectangle(cornerRadius: 6)
                                        .fill(isHighlighted ? palette.selectedRowBackground : Color.clear)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(blockedReason != nil)
                            .accessibilityAddTraits(isSelected ? .isSelected : [])

                            if let subscriptionID {
                                Button { model.testNodes([node], subscriptionID: subscriptionID) } label: {
                                    Image(systemName: "speedometer")
                                }
                                .buttonStyle(.borderless)
                                .help(blockedReason ?? L10n.text("测试延迟"))
                                .accessibilityLabel(L10n.text("测试延迟"))
                                .disabled(blockedReason != nil || row.testState == .running || row.testState == .queued)
                            }
                        }
                        .id(node.id)
                    }
                    .listStyle(.plain)
                    .focused($focus, equals: .list)
                    .onAppear {
                        if let selected = currentRows.first(where: { $0.node.name == selection }) {
                            highlightedNodeID = selected.node.id
                            scrollProxy.scrollTo(selected.node.id, anchor: .center)
                        } else if highlightedNodeID == nil {
                            highlightedNodeID = currentRows.first?.node.id
                        }
                    }
                    .onChange(of: highlightedNodeID) { _, nextID in
                        if let nextID {
                            scrollProxy.scrollTo(nextID)
                        }
                    }
                }
            }

            Divider()
            Text(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && selectedProtocol == nil && !onlyAvailable
                 ? L10n.text("共 %lld 个节点", nodes.count)
                 : L10n.text("%lld / %lld 个节点", currentRows.count, nodes.count))
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(6)
        }
        .frame(width: 600, height: 520)
        .onKeyPress(.downArrow) {
            guard !isCurrentTextInputComposing() else { return .ignored }
            if focus != .search {
                focus = .list
            }
            moveHighlight(by: 1, in: currentRows)
            return .handled
        }
        .onKeyPress(.upArrow) {
            guard !isCurrentTextInputComposing() else { return .ignored }
            if focus != .search {
                focus = .list
            }
            moveHighlight(by: -1, in: currentRows)
            return .handled
        }
        .onKeyPress(.return) {
            guard !isCurrentTextInputComposing() else { return .ignored }
            guard focus == .list else { return .ignored }
            _ = confirmHighlightedOrFirst(in: currentRows)
            return .handled
        }
        .onChange(of: nodes) { rebuildIndexAndRows() }
        .onChange(of: query) { recomputeRows() }
        .onChange(of: selectedProtocol) { recomputeRows() }
        .onChange(of: onlyAvailable) { recomputeRows() }
        .onChange(of: latencyOrder) { recomputeRows() }
        .onChange(of: probeState.nodeTests) { recomputeRows() }
        .task {
            await Task.yield()
            focus = .search
        }
    }

    private var latencySortButton: some View {
        Button {
            latencyOrder = latencyOrder == .forward ? .reverse : .forward
        } label: {
            Label("HTTPS 延迟", systemImage: latencyOrder == .forward ? "arrow.up" : "arrow.down")
                .font(.caption)
                .lineLimit(1)
        }
        .buttonStyle(.borderless)
        .fixedSize(horizontal: true, vertical: false)
        .help("切换延迟升序或降序，失败节点始终置底。")
        .accessibilityValue(latencyOrder == .forward ? L10n.text("延迟从低到高") : L10n.text("延迟从高到低"))
    }

    private var onlyAvailableToggle: some View {
        Toggle("仅看可用", isOn: $onlyAvailable)
            .toggleStyle(.checkbox)
            .font(.caption)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
    }

    private func fastestButton(for fastest: SubscriptionNodeTableRow) -> some View {
        Button {
            onSelect(fastest.node.name)
        } label: {
            Label("选最快", systemImage: "hare")
                .font(.caption)
                .lineLimit(1)
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
        .fixedSize(horizontal: true, vertical: false)
        .help(L10n.text("直接选择当前延迟最低的节点「%@」", fastest.node.name))
    }

    @ViewBuilder
    private func batchTestButton(subscriptionID: UUID, runnableNodes: [SubscriptionNode]) -> some View {
        if probeState.isTestingNodes(subscriptionID: subscriptionID) {
            Button("取消测试") { model.cancelNodeTests(subscriptionID: subscriptionID) }
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
        } else {
            Button("测试当前列表") {
                model.testNodes(runnableNodes, subscriptionID: subscriptionID)
            }
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)
            .disabled(runnableNodes.isEmpty)
        }
    }

    private func protocolPill(title: String, type: SubscriptionNodeType?) -> some View {
        let active = selectedProtocol == type
        return Button {
            selectedProtocol = type
        } label: {
            Text(title)
                .font(.caption2.weight(.medium))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(active ? palette.accentForeground : palette.secondaryText)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(active ? palette.accentColor : palette.cardBackground))
                .overlay(Capsule().strokeBorder(active ? palette.accentColor : palette.borderColor, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func moveHighlight(by delta: Int, in currentRows: [SubscriptionNodeTableRow]) {
        guard !currentRows.isEmpty else { return }
        if let current = highlightedNodeID, let index = currentRows.firstIndex(where: { $0.node.id == current }) {
            let nextIndex = min(max(index + delta, 0), currentRows.count - 1)
            highlightedNodeID = currentRows[nextIndex].node.id
        } else {
            highlightedNodeID = delta > 0 ? currentRows.first?.node.id : currentRows.last?.node.id
        }
    }

    @discardableResult
    private func confirmHighlightedOrFirst(in currentRows: [SubscriptionNodeTableRow]) -> Bool {
        let target = currentRows.first(where: { $0.node.id == highlightedNodeID }) ?? currentRows.first
        guard let node = target?.node,
              nodeIndex.entryByID[node.id]?.isRunnable ?? ((try? node.validateForRuntime()) != nil) else {
            return false
        }
        onSelect(node.name)
        return true
    }
}

/// 使用公开 AppKit 文本输入接口检测当前第一响应者是否处于输入法组合态（如拼音候选未上屏），
/// 避免选择器键盘快捷键在中文/日文/韩文输入期间误截获方向键或回车。
@MainActor
private func isCurrentTextInputComposing() -> Bool {
    guard let responder = NSApp.keyWindow?.firstResponder else { return false }
    if let textInput = responder as? any NSTextInputClient {
        return textInput.hasMarkedText()
    }
    return false
}
