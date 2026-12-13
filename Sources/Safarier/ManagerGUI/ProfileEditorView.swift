import SwiftUI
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
    @StateObject private var editor: ProfileEditorState
    private var original: Profile? { editor.original }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.managerAppearancePalette) private var palette
    @AppStorage(ManagerSidebarStyle.defaultsKey) private var sidebarStyleRaw = ManagerSidebarStyle.defaultStyle.rawValue
    @AppStorage(ManagerColorTheme.defaultsKey) private var colorThemeRaw = ManagerColorTheme.defaultTheme.rawValue
    @State private var showNodePicker = false
    @State private var showStrictSignupAudit = false
    @State private var strictSignupFeedback: String?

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
        if inline, let original {
            _editor = StateObject(wrappedValue: model.editor(for: original))
        } else {
            _editor = StateObject(wrappedValue: ProfileEditorState(original: original, defaultGroupID: defaultGroupID))
        }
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
    }

    private var baseContent: some View {
        VStack(spacing: 0) {
            editorForm
            Divider()
            footerBar
        }
        .frame(width: inline ? nil : 580, height: inline ? nil : 600)
        .disabled(editor.isSaving)
        .interactiveDismissDisabled(editor.isSaving)
        .outsideClickDismissDisabled(editor.isSaving)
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
                if editor.hasChanges { Text("未保存的修改").foregroundStyle(.secondary) }
                Button("还原") {
                    strictSignupFeedback = nil
                    editor.reset(to: model.profile(original.id) ?? original)
                }
                .disabled(!editor.hasChanges && editor.errorText == nil)
            } else {
                Button("取消", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            Button(original == nil ? L10n.text("创建") : L10n.text("保存")) { save() }
                .keyboardShortcut(.defaultAction)
                .disabled(editor.values.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (inline && !editor.hasChanges))
        }
        .padding(16)
    }

    private func handleSubscriptionChange() {
        // 单节点订阅直接选中；多节点订阅保留仍然有效的原选择。
        if let nodes = selectedSubscription?.nodes, nodes.count == 1 {
            editor.values.nodeName = nodes[0].name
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
        let supportsFollow = editor.values.outboundKind != .direct || editor.values.bypassSystemProxy
        syncAutomaticWebRTCState()
        if !supportsFollow {
            if editor.values.languageSource == .proxy { editor.values.languageSource = .system }
            if editor.values.timeZoneSource == .proxy { editor.values.timeZoneSource = .system }
            return
        }
        // 新环境：选了代理或节点就默认跟随代理出口（自定义的不动）。
        guard original == nil, editor.values.outboundKind != .direct else { return }
        if editor.values.languageSource == .system { editor.values.languageSource = .proxy }
        if editor.values.timeZoneSource == .system { editor.values.timeZoneSource = .proxy }
    }

    private func handleBypassSystemProxyChange() {
        editor.errorText = nil
        if !editor.values.bypassSystemProxy {
            editor.values.localNetworkInterface = nil
            if editor.values.outboundKind == .direct {
                if editor.values.languageSource == .proxy { editor.values.languageSource = .system }
                if editor.values.timeZoneSource == .proxy { editor.values.timeZoneSource = .system }
            }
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
                outboundPicker.pickerStyle(.segmented)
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
                Picker("代理", selection: $editor.values.proxyID) {
                    Text("选择代理").tag(UUID?.none)
                    ForEach(model.proxies) { proxy in
                        Text(verbatim: "\(proxy.name) — \(DisplayText.proxyKind(proxy.kind)) \(proxy.host):\(proxy.port)")
                            .tag(UUID?.some(proxy.id))
                    }
                    if let proxyID = editor.values.proxyID, !model.proxies.contains(where: { $0.id == proxyID }) {
                        Text(L10n.text("已被删除的代理（%@）", String(proxyID.uuidString.prefix(8)))).tag(UUID?.some(proxyID))
                    }
                }
                if model.proxies.isEmpty {
                    Text("还没有独立代理。请先在管理窗口左侧的「代理」中添加 HTTP 或 SOCKS5 代理。")
                        .foregroundStyle(.secondary)
                }
                if let proxy = editor.values.proxyID.flatMap(model.proxy), proxy.upstream != nil {
                    Text(model.connectionPath(proxy)).font(.caption).foregroundStyle(.secondary)
                }
            case .node:
                Picker("订阅", selection: $editor.values.subscriptionID) {
                    Text("选择订阅").tag(UUID?.none)
                    ForEach(model.subscriptions) { subscription in
                        Text(L10n.text("%@（%lld 个节点）", subscription.name, subscription.nodes.count)).tag(UUID?.some(subscription.id))
                    }
                }
                LabeledContent("节点") {
                    Button { showNodePicker = true } label: {
                        HStack(spacing: 6) {
                            if let node = selectedNode {
                                Text(node.name).lineLimit(1)
                                ProtocolBadge(type: node.type)
                            } else {
                                Text(editor.values.nodeName.map { L10n.text("「%@」已不在订阅里", $0) } ?? L10n.text("选择节点…"))
                            }
                            Image(systemName: "chevron.up.chevron.down").font(.caption)
                        }
                    }
                    .disabled(selectedSubscription == nil)
                    .popover(isPresented: $showNodePicker, arrowEdge: .trailing) {
                        NodePickerView(
                            model: model,
                            probeState: model.probeState,
                            subscriptionID: selectedSubscription?.id,
                            nodes: selectedSubscription?.nodes ?? [],
                            selection: editor.values.nodeName
                        ) { name in
                            editor.values.nodeName = name
                            showNodePicker = false
                        }
                    }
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
        case .proxy: return L10n.text("在左侧「代理」中统一管理 HTTP / SOCKS5 代理和前置连接，供多个环境复用。已配置前置时使用完整两跳链路，修改后需重启环境。")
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
        let followLabel = (editor.values.outboundKind == .direct && editor.values.bypassSystemProxy)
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
    }
}

/// 订阅节点选择：按名称或服务器搜索。
struct NodePickerView: View {
    let model: ManagerModel
    @ObservedObject var probeState: ManagerProbeState
    let subscriptionID: UUID?
    let nodes: [SubscriptionNode]
    let selection: String?
    let onSelect: (String) -> Void

    @State private var query = ""
    @State private var latencyOrder = SortOrder.forward

    private var rows: [SubscriptionNodeTableRow] {
        SubscriptionNodeTableRow.makeRows(nodes, query: query) { node in
            subscriptionID.flatMap { probeState.nodeTestState(subscriptionID: $0, node: node) }
        }.sorted(using: SubscriptionLatencyComparator(order: latencyOrder))
    }

    var body: some View {
        let rows = rows
        VStack(spacing: 0) {
            TextField("搜索名称或服务器", text: $query)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
                .padding(10)
            Divider()
            if let subscriptionID {
                HStack {
                    Button {
                        latencyOrder = latencyOrder == .forward ? .reverse : .forward
                    } label: {
                        Label("HTTPS 延迟", systemImage: latencyOrder == .forward ? "arrow.up" : "arrow.down")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .help("切换延迟升序或降序，失败节点始终置底。")
                    .accessibilityValue(latencyOrder == .forward ? L10n.text("延迟从低到高") : L10n.text("延迟从高到低"))
                    Spacer()
                    if probeState.isTestingNodes(subscriptionID: subscriptionID) {
                        Button("取消测试") { model.cancelNodeTests(subscriptionID: subscriptionID) }
                    } else {
                        Button("测试当前列表") { model.testNodes(rows.map(\.node), subscriptionID: subscriptionID) }
                            .disabled(rows.isEmpty)
                    }
                }.padding(.horizontal, 10).padding(.vertical, 6)
            }
            List(rows) { row in
                let node = row.node
                HStack(spacing: 8) {
                    Button { onSelect(node.name) } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark")
                                .font(.caption.weight(.bold))
                                .opacity(node.name == selection ? 1 : 0)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(node.name).lineLimit(1)
                                Text(verbatim: "\(node.server):\(node.serverPort)")
                                    .font(.caption)
                                    .monospaced()
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                            ProtocolBadge(type: node.type)
                            if subscriptionID != nil {
                                ProxyLatencyView(state: row.testState)
                                    .font(.caption)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if let subscriptionID {
                        Button { model.testNodes([node], subscriptionID: subscriptionID) } label: {
                            Image(systemName: "speedometer")
                        }
                        .buttonStyle(.borderless)
                        .help("测试延迟")
                        .disabled(row.testState == .running || row.testState == .queued)
                    }
                }
            }
            .listStyle(.plain)
            Divider()
            Text(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                 ? L10n.text("共 %lld 个节点", nodes.count) : L10n.text("%lld / %lld 个节点", rows.count, nodes.count))
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(6)
        }
        .frame(width: 520, height: 480)
    }
}
