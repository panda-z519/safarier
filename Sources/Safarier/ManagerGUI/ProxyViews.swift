import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SafarierCore
import SafarierNetwork

enum ProxyManagementError: Error, LocalizedError {
    case emptyName
    case emptyHost
    case emptyUsername
    case missingPassword
    case invalidPort
    case inUse([String])
    case usedAsUpstream([String])
    case invalidReplacementProxy
    case invalidMigrationTarget
    case subscriptionRefreshing
    case credentialRollbackFailed

    var errorDescription: String? {
        switch self {
        case .emptyName: return L10n.text("请填写代理名称。")
        case .emptyHost: return L10n.text("请填写服务器主机名或 IP 地址。")
        case .emptyUsername: return L10n.text("开启认证后请填写用户名。")
        case .missingPassword: return L10n.text("请填写认证密码。编辑已有代理时留空可保留原密码。")
        case .invalidPort: return L10n.text("端口必须是 1–65535 之间的整数。")
        case .inUse(let names):
            return L10n.text("这些环境仍在使用此代理：%@。请先在环境中更换出站。",
                             names.joined(separator: L10n.text("、")))
        case .usedAsUpstream(let names):
            return L10n.text("这些代理仍将它用作前置：%@。请先更换前置连接。",
                             names.joined(separator: L10n.text("、")))
        case .invalidReplacementProxy:
            return L10n.text("请选择一个有效的替代代理。")
        case .invalidMigrationTarget:
            return L10n.text("所选迁移目标不可用或没有可运行节点，请重新选择。")
        case .subscriptionRefreshing:
            return L10n.text("该订阅正在刷新节点，请等待刷新完成后再操作。")
        case .credentialRollbackFailed: return L10n.text("配置保存失败，且原密码未能恢复。请重新设置该代理的认证密码。")
        }
    }
}

struct SubscriptionDeletionBlockedError: Error, LocalizedError {
    let referencerNames: [String]

    var errorDescription: String? {
        L10n.text("以下环境或代理仍引用此订阅：%@。请先更换出站或前置连接。",
                  referencerNames.joined(separator: L10n.text("、")))
    }
}

struct ProxyEditorView: View {
    private enum EditorMode: String, CaseIterable {
        case single
        case batch

        var title: String {
            switch self {
            case .single: return L10n.text("单条添加")
            case .batch: return L10n.text("批量导入")
            }
        }
    }

    enum UpstreamKind: String, CaseIterable {
        case proxy = "已保存代理"
        case node = "订阅节点"
        case custom = "自定义"

        /// raw value 只做标识，界面显示用本地化标题。
        var title: String {
            switch self {
            case .proxy: return L10n.text("已保存代理")
            case .node: return L10n.text("订阅节点")
            case .custom: return L10n.text("自定义")
            }
        }
    }

    private enum FieldFocus: Hashable {
        case passwordPlain
        case passwordSecure
    }

    @ObservedObject var model: ManagerModel
    let original: ProxySettings?
    let allowUpstream: Bool
    let selectSavedProxy: Bool
    var onSaved: ((ProxySettings) -> Void)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managerAppearancePalette) private var palette
    @AppStorage(ManagerSidebarStyle.defaultsKey) private var sidebarStyleRaw = ManagerSidebarStyle.defaultStyle.rawValue
    @AppStorage(ManagerColorTheme.defaultsKey) private var colorThemeRaw = ManagerColorTheme.defaultTheme.rawValue
    @FocusState private var focusedField: FieldFocus?
    @State private var editorMode: EditorMode = .single
    @State private var name: String
    @State private var kind: ProxyKind
    @State private var host: String
    @State private var port: String
    @State private var authenticated: Bool
    @State private var username: String
    @State private var password = ""
    @State private var showPassword = false
    @State private var errorText: String?
    @State private var autoFillNotice: String?
    /// 编辑已有带密码代理时，一旦自动填充或手动修改了用户名且未提供新密码，禁止静默复用旧钥匙串密码。
    @State private var requireExplicitPassword = false
    @State private var upstreamEnabled: Bool
    @State private var upstreamKind: UpstreamKind
    @State private var upstreamProxyID: UUID?
    @State private var subscriptionID: UUID?
    @State private var nodeName: String?
    @State private var customJSON: String
    @State private var showNodes = false
    @State private var showNewProxy = false
    @State private var isSaving = false
    @State private var isImportingBatch = false
    @State private var draftTestState: ManagerModel.ProxyTestState?
    @State private var draftTestTask: Task<Void, Never>?
    @State private var draftTestGeneration: UInt64 = 0

    // 批量导入态
    @State private var batchText = ""
    @State private var cachedBatchLines: [BatchProxyParseLine] = []
    @State private var batchDefaultKind: ProxyKind = .socks5
    @State private var batchReportText: String?
    @State private var preserveBatchReportOnNextTextChange = false
    @State private var filePickerLifecycle = BatchFilePickerLifecycle()

    init(
        model: ManagerModel,
        original: ProxySettings?,
        allowUpstream: Bool = true,
        selectSavedProxy: Bool = true,
        onSaved: ((ProxySettings) -> Void)? = nil
    ) {
        self.model = model
        self.original = original
        self.allowUpstream = allowUpstream
        self.selectSavedProxy = selectSavedProxy
        self.onSaved = onSaved
        _name = State(initialValue: original?.name ?? "")
        _kind = State(initialValue: original?.kind ?? .socks5)
        _host = State(initialValue: original?.host ?? "127.0.0.1")
        _port = State(initialValue: original.map { String($0.port) } ?? "1080")
        _authenticated = State(initialValue: original?.username != nil)
        _username = State(initialValue: original?.username ?? "")
        _upstreamEnabled = State(initialValue: original?.upstream != nil)
        var kind: UpstreamKind = .proxy
        var proxyID: UUID?
        var subscriptionID: UUID?
        var nodeName: String?
        var json = CustomOutbound.defaultJSON
        switch original?.upstream {
        case .proxy(let id): kind = .proxy; proxyID = id
        case .node(let id, let name): kind = .node; subscriptionID = id; nodeName = name
        case .custom(let value): kind = .custom; json = value
        case nil: break
        }
        _upstreamKind = State(initialValue: kind)
        _upstreamProxyID = State(initialValue: proxyID)
        _subscriptionID = State(initialValue: subscriptionID)
        _nodeName = State(initialValue: nodeName)
        _customJSON = State(initialValue: json)
    }

    private var supportsBatchMode: Bool { original == nil && onSaved == nil && allowUpstream }
    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedHost: String { host.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedPort: String { port.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isDraftTesting: Bool { draftTestState == .running }
    private var isBusy: Bool { isSaving || isImportingBatch }

    static func isBatchLineReady(_ line: BatchProxyParseLine) -> Bool {
        guard let parsed = line.parsed else { return false }
        let trimmedHost = parsed.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty,
              !trimmedHost.contains(where: \.isWhitespace),
              !trimmedHost.contains("://"),
              !trimmedHost.contains("/"),
              (1...65535).contains(parsed.port) else {
            return false
        }
        if let rawUsername = parsed.username {
            let trimmedUsername = rawUsername.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedUsername.isEmpty, parsed.password?.isEmpty == false else {
                return false
            }
        }
        return true
    }

    static func isBatchLineMissingPassword(_ line: BatchProxyParseLine) -> Bool {
        guard let parsed = line.parsed,
              let rawUsername = parsed.username else { return false }
        let trimmedUsername = rawUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUsername.isEmpty else { return false }
        return parsed.password?.isEmpty ?? true
    }

    private func isBatchLineReady(_ line: BatchProxyParseLine) -> Bool {
        Self.isBatchLineReady(line)
    }

    private var sheetHeight: CGFloat {
        if supportsBatchMode && editorMode == .batch {
            return 608
        }
        if upstreamEnabled {
            return upstreamKind == .custom ? 660 : 620
        }
        return 540
    }

    private var hasUnsavedBatchInput: Bool {
        !batchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var hasUnsavedSingleInput: Bool {
        if let original {
            if trimmedName != original.name
                || kind != original.kind
                || trimmedHost != original.host
                || trimmedPort != String(original.port)
                || authenticated != (original.username != nil)
                || (authenticated && username != (original.username ?? ""))
                || !password.isEmpty {
                return true
            }
            let initialUpstreamEnabled = (original.upstream != nil)
            if upstreamEnabled != initialUpstreamEnabled {
                return true
            }
            if upstreamEnabled {
                switch original.upstream {
                case .proxy(let id):
                    return upstreamKind != .proxy || upstreamProxyID != id
                case .node(let subID, let nName):
                    return upstreamKind != .node || subscriptionID != subID || nodeName != nName
                case .custom(let json):
                    return upstreamKind != .custom || customJSON != json
                case nil:
                    return true
                }
            }
            return false
        } else {
            return !trimmedName.isEmpty
                || trimmedHost != "127.0.0.1"
                || trimmedPort != "1080"
                || kind != .socks5
                || authenticated
                || !username.isEmpty
                || !password.isEmpty
                || upstreamEnabled
        }
    }

    private var hasUnsavedInput: Bool {
        if supportsBatchMode {
            return hasUnsavedSingleInput || hasUnsavedBatchInput
        }
        return hasUnsavedSingleInput
    }

    var body: some View {
        VStack(spacing: 0) {
            if supportsBatchMode {
                HStack {
                    Picker("添加方式", selection: $editorMode) {
                        ForEach(EditorMode.allCases, id: \.self) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(minWidth: 220, maxWidth: 380)
                    .disabled(isBusy)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 14)
                .padding(.bottom, 6)
                Divider()
            }

            if supportsBatchMode && editorMode == .batch {
                batchImportBody
            } else {
                singleEditorBody
            }
        }
        .frame(width: 600, height: sheetHeight)
        .interactiveDismissDisabled(isBusy)
        .outsideClickDismissDisabled(isBusy || hasUnsavedInput)
        .onAppear {
            filePickerLifecycle.isActive = true
        }
        .onDisappear {
            filePickerLifecycle.isActive = false
            filePickerLifecycle.generation &+= 1
            cancelDraftTest()
        }
        .onChange(of: editorMode) {
            filePickerLifecycle.generation &+= 1
            cancelDraftTest()
        }
        .onChange(of: username) { _, nextUsername in
            if let originalUsername = original?.username,
               nextUsername.trimmingCharacters(in: .whitespacesAndNewlines) != originalUsername {
                requireExplicitPassword = true
            }
        }
        .onChange(of: [name, host, port, username, password]) {
            errorText = nil
            clearDraftTestResult()
        }
        .onChange(of: kind) { clearDraftTestResult() }
        .onChange(of: authenticated) { clearDraftTestResult() }
        .onChange(of: subscriptionID) { _, nextID in
            if let nextID, let sub = model.subscription(nextID) {
                let runnableNodes = sub.nodes.filter { (try? $0.validateForRuntime()) != nil }
                nodeName = runnableNodes.count == 1 ? runnableNodes.first?.name : nil
            } else {
                nodeName = nil
            }
            errorText = nil
            clearDraftTestResult()
        }
        .onChange(of: upstreamEnabled) { errorText = nil; clearDraftTestResult() }
        .onChange(of: upstreamKind) { errorText = nil; clearDraftTestResult() }
        .onChange(of: upstreamProxyID) { errorText = nil; clearDraftTestResult() }
        .onChange(of: nodeName) { errorText = nil; clearDraftTestResult() }
        .onChange(of: customJSON) { errorText = nil; clearDraftTestResult() }
        .onChange(of: batchText) { _, next in
            cachedBatchLines = ProxyStringParser.parseBatch(next)
            if preserveBatchReportOnNextTextChange {
                preserveBatchReportOnNextTextChange = false
            } else {
                batchReportText = nil
            }
        }
        .sheet(isPresented: $showNewProxy) {
            ManagerAppearanceProvider(
                sidebarStyle: ManagerSidebarStyle.resolve(sidebarStyleRaw),
                colorTheme: ManagerColorTheme.resolve(colorThemeRaw)
            ) {
                ProxyEditorView(
                    model: model,
                    original: nil,
                    allowUpstream: false,
                    selectSavedProxy: false
                ) { saved in
                    upstreamProxyID = saved.id
                }
                .dismissOnOutsideClick()
            }
        }
    }

    private var singleEditorBody: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    if let autoFillNotice {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.positiveBadgeText)
                            Text(autoFillNotice)
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(palette.positiveBadgeText)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 6)
                            Button {
                                self.autoFillNotice = nil
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(palette.positiveBadgeText.opacity(0.8))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(L10n.text("关闭提示"))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(RoundedRectangle(cornerRadius: 8).fill(palette.positiveBadgeBackground))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.positiveBadgeBorder, lineWidth: 1))
                    }
                    TextField("名称", text: $name, prompt: Text("例如：本地代理（粘贴后可自动命名）"))
                    Picker("协议", selection: $kind) {
                        Text("SOCKS5").tag(ProxyKind.socks5)
                        Text("HTTP CONNECT").tag(ProxyKind.httpConnect)
                    }
                    TextField("服务器", text: $host, prompt: Text("主机名或 IP 地址"))
                        .autocorrectionDisabled()
                        .onChange(of: host) { oldValue, newValue in
                            applyParsedProxyIfNeeded(oldValue: oldValue, newValue: newValue)
                        }
                    TextField("端口", text: $port)
                        .autocorrectionDisabled()
                } header: {
                    HStack {
                        Text("出口代理")
                        Spacer()
                        Button {
                            pasteProxyFromClipboard()
                        } label: {
                            Label("粘贴并识别", systemImage: "doc.on.clipboard")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .help("从剪贴板识别 ip:端口:用户名:密码 或 socks5://…#备注 等代理字符串")
                    }
                }
                Section {
                    Toggle("用户名和密码认证", isOn: $authenticated)
                    if authenticated {
                        TextField("用户名", text: $username)
                            .autocorrectionDisabled()
                        LabeledContent("密码") {
                            HStack(spacing: 6) {
                                Group {
                                    if showPassword {
                                        TextField("", text: $password, prompt: Text(
                                            (original?.username == nil || requireExplicitPassword)
                                                ? L10n.text("请输入密码")
                                                : L10n.text("留空保留原密码")
                                        ))
                                        .autocorrectionDisabled()
                                        .focused($focusedField, equals: .passwordPlain)
                                    } else {
                                        SecureField("", text: $password, prompt: Text(
                                            (original?.username == nil || requireExplicitPassword)
                                                ? L10n.text("请输入密码")
                                                : L10n.text("留空保留原密码")
                                        ))
                                        .focused($focusedField, equals: .passwordSecure)
                                    }
                                }
                                .labelsHidden()
                                Button {
                                    let wasFocused = (focusedField == .passwordPlain || focusedField == .passwordSecure)
                                    showPassword.toggle()
                                    if wasFocused {
                                        let nextFocus: FieldFocus = showPassword ? .passwordPlain : .passwordSecure
                                        Task { @MainActor in
                                            focusedField = nextFocus
                                        }
                                    }
                                } label: {
                                    Image(systemName: showPassword ? "eye.slash" : "eye")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help(showPassword ? L10n.text("隐藏密码") : L10n.text("显示密码"))
                                .accessibilityLabel(showPassword ? L10n.text("隐藏密码") : L10n.text("显示密码"))
                            }
                        }
                    }
                } footer: {
                    Text("密码保存在 macOS 钥匙串中。保存后可供多个环境选择；已运行的环境需要重启后才会使用新设置。")
                }
                if !allowUpstream {
                    Section("前置连接") {
                        Label("当前正在新建前置代理；Safarier 仅支持最多两跳链路，前置代理不可再叠加前置。", systemImage: "info.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    upstreamSection
                }
            }
            .formStyle(.grouped)
            .disabled(isBusy)

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text("连接路径").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if original != nil {
                        Text("重启环境后生效").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text(connectionPath)
                    .font(.callout)
                    .textSelection(.enabled)
                if let draftTestState {
                    draftTestStatusRow(draftTestState)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            Divider()
            HStack(spacing: 10) {
                if isDraftTesting {
                    Button("取消测试") { cancelDraftTest() }
                        .buttonStyle(.bordered)
                        .fixedSize(horizontal: true, vertical: false)
                        .disabled(isBusy)
                } else {
                    Button {
                        runDraftTest()
                    } label: {
                        Label("测试连接", systemImage: "bolt")
                    }
                    .buttonStyle(.bordered)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(isBusy || trimmedHost.isEmpty || trimmedPort.isEmpty)
                    .help("保存前验证当前配置的连通性与出口 IP，不写入配置文件")
                }
                if let errorText {
                    Text(errorText)
                        .font(.caption)
                        .foregroundStyle(palette.dangerBadgeText)
                        .lineLimit(2)
                        .help(errorText)
                }
                Spacer(minLength: 8)
                if isSaving { ProgressView().controlSize(.small) }
                Button("取消", role: .cancel) {
                    cancelDraftTest()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .fixedSize(horizontal: true, vertical: false)
                .disabled(isBusy)
                Button("保存") { save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(isBusy || trimmedName.isEmpty || trimmedHost.isEmpty)
            }
            .padding(16)
        }
    }

    @ViewBuilder
    private func draftTestStatusRow(_ state: ManagerModel.ProxyTestState) -> some View {
        switch state {
        case .queued, .running:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("正在测试当前草稿连通性…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .success(let result):
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(palette.positiveBadgeText)
                Text(L10n.text("连通成功 · %lld ms · 出口 IP %@", Int(result.duration * 1000), result.exitIP))
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(palette.positiveBadgeText)
                    .textSelection(.enabled)
            }
        case .failure(let message):
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(palette.dangerBadgeText)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(palette.dangerBadgeText)
                    .lineLimit(2)
                    .help(message)
            }
        }
    }

    private var batchImportBody: some View {
        let parsedLines = cachedBatchLines
        let validLines = parsedLines.filter(isBatchLineReady)
        let invalidCount = parsedLines.count - validLines.count
        let draftNames = validLines.compactMap { $0.parsed?.defaultDisplayName(fallbackKind: batchDefaultKind) }
        let resolvedNames = ManagerModel.resolveBatchProxyNames(
            draftNames: draftNames,
            existingNames: model.proxies.map(\.name)
        )
        let previewNameByLineID = Dictionary(uniqueKeysWithValues: zip(validLines.map(\.id), resolvedNames))
        return VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("未标明协议时默认", selection: $batchDefaultKind) {
                        Text("SOCKS5").tag(ProxyKind.socks5)
                        Text("HTTP CONNECT").tag(ProxyKind.httpConnect)
                    }
                    .disabled(isBusy)

                    HStack(spacing: 8) {
                        Button {
                            chooseBatchFile()
                        } label: {
                            Label("选择文件…", systemImage: "doc.text")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize(horizontal: true, vertical: false)
                        .disabled(isBusy)

                        Button {
                            if let raw = NSPasteboard.general.string(forType: .string) {
                                batchText = raw
                                batchReportText = nil
                            }
                        } label: {
                            Label("粘贴剪贴板", systemImage: "doc.on.clipboard")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize(horizontal: true, vertical: false)
                        .disabled(isBusy)

                        Spacer(minLength: 8)

                        if !batchText.isEmpty {
                            Button("清空") {
                                batchText = ""
                                batchReportText = nil
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .fixedSize(horizontal: true, vertical: false)
                            .disabled(isBusy)
                        }
                    }
                }

                ZStack(alignment: .topLeading) {
                    TextEditor(text: $batchText)
                        .font(.system(.callout, design: .monospaced))
                        .scrollContentBackground(.hidden)
                        .padding(6)
                        .background(RoundedRectangle(cornerRadius: 8).fill(palette.cardBackground))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.strongBorderColor, lineWidth: 1))
                        .frame(height: 146)
                        .disabled(isBusy)

                    if batchText.isEmpty {
                        Text("每行一条代理，支持：\nsocks5://user:pass@1.2.3.4:1080#US-1\n192.168.1.10:8080:alice:secret\nhttp://10.0.0.2:3128")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .allowsHitTesting(false)
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text("解析预览")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if !parsedLines.isEmpty {
                            Text(L10n.text("有效 %lld 条", validLines.count))
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(palette.positiveBadgeText)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(palette.positiveBadgeBackground))
                                .fixedSize()
                            if invalidCount > 0 {
                                Text(L10n.text("无法识别 %lld 行", invalidCount))
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(palette.dangerBadgeText)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(palette.dangerBadgeFill))
                                    .fixedSize()
                            }
                        }
                    }

                    if parsedLines.isEmpty {
                        Text("粘贴或输入多行代理后，这里会实时显示解析结果与重名自动编号预览。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 12)
                            .frame(maxWidth: .infinity, minHeight: 150, alignment: .center)
                            .background(RoundedRectangle(cornerRadius: 8).fill(palette.cardSecondaryBackground))
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 6) {
                                ForEach(parsedLines) { line in
                                    if let parsed = line.parsed, isBatchLineReady(line) {
                                        let effectiveKind = parsed.kind ?? batchDefaultKind
                                        let resolvedDisplayName = previewNameByLineID[line.id]
                                            ?? parsed.defaultDisplayName(fallbackKind: batchDefaultKind)
                                        HStack(spacing: 8) {
                                            Image(systemName: "checkmark.circle.fill")
                                                .foregroundStyle(palette.positiveBadgeText)
                                                .font(.caption)
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(resolvedDisplayName)
                                                    .font(.callout.weight(.medium))
                                                    .lineLimit(1)
                                                Text(verbatim: "\(DisplayText.proxyKind(effectiveKind)) · \(parsed.host):\(parsed.port)")
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                                    .monospacedDigit()
                                            }
                                            Spacer()
                                            if parsed.username != nil {
                                                Text("含认证")
                                                    .font(.caption2.weight(.medium))
                                                    .foregroundStyle(palette.secondaryText)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(Capsule().fill(palette.cardSecondaryBackground))
                                                    .fixedSize()
                                            }
                                        }
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(RoundedRectangle(cornerRadius: 6).fill(palette.cardBackground))
                                    } else {
                                        let failureMessage = Self.isBatchLineMissingPassword(line)
                                            ? L10n.text("第 %lld 行缺少认证密码：%@", line.lineNumber, line.rawLine)
                                            : L10n.text("第 %lld 行无法识别：%@", line.lineNumber, line.rawLine)
                                        HStack(spacing: 8) {
                                            Image(systemName: "exclamationmark.triangle.fill")
                                                .foregroundStyle(palette.dangerBadgeText)
                                                .font(.caption)
                                            Text(failureMessage)
                                                .font(.caption)
                                                .foregroundStyle(palette.dangerBadgeText)
                                                .lineLimit(1)
                                                .truncationMode(.tail)
                                            Spacer()
                                        }
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(RoundedRectangle(cornerRadius: 6).fill(palette.dangerBadgeFill.opacity(0.5)))
                                    }
                                }
                            }
                            .padding(8)
                        }
                        .frame(height: 164)
                        .background(RoundedRectangle(cornerRadius: 8).fill(palette.cardSecondaryBackground))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.borderColor, lineWidth: 1))
                    }
                }

                if let batchReportText {
                    Text(batchReportText)
                        .font(.caption)
                        .foregroundStyle(palette.warningBadgeText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 14)

            Spacer(minLength: 0)
            Divider()
            HStack(spacing: 10) {
                Text("无认证代理不会访问钥匙串；同名项会自动追加序号。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button("取消", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(isBusy)
                Button(L10n.text("导入 %lld 条代理", validLines.count)) {
                    importBatch(validLines)
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .fixedSize(horizontal: true, vertical: false)
                .disabled(validLines.isEmpty || isBusy)
            }
            .padding(16)
        }
    }

    private func chooseBatchFile() {
        guard !isBusy else { return }
        let lifecycle = filePickerLifecycle
        let expectedGeneration = lifecycle.generation
        let message = L10n.text("选择包含代理列表的文本文件（最大 %lld MB）", ManagerModel.maxImportFileBytes / (1024 * 1024))
        BatchProxyFilePicker.present(message: message) { url in
            guard lifecycle.isActive,
                  lifecycle.generation == expectedGeneration,
                  editorMode == .batch,
                  !isBusy else {
                return
            }
            loadBatchFile(at: url)
        }
    }

    private func loadBatchFile(at url: URL) {
        do {
            try ManagerModel.validateImportFileSize(at: url)
            let data = try Data(contentsOf: url)
            guard let content = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) else {
                batchReportText = L10n.text("无法将所选文件解析为文本，请使用 UTF-8 编码的文本文件。")
                return
            }
            batchText = content
            batchReportText = nil
        } catch {
            batchReportText = DisplayText.describe(error)
        }
    }

    /// 按提交顺序与 `result.imported` 逐条对齐，定位本次成功落盘的原始物理行号（1-based）。
    static func importedLineNumbers(
        submitted: [(lineNumber: Int, proxy: ProxySettings, password: String?)],
        imported: [ProxySettings]
    ) -> Set<Int> {
        guard !imported.isEmpty else { return [] }
        var matched: Set<Int> = []
        var importIndex = 0
        for entry in submitted where importIndex < imported.count {
            let candidateHost = entry.proxy.host.trimmingCharacters(in: .whitespacesAndNewlines)
            let candidateUser = entry.proxy.username?.trimmingCharacters(in: .whitespacesAndNewlines)
            if candidateUser?.isEmpty == true { continue }
            if candidateUser != nil, entry.password?.isEmpty != false { continue }

            let saved = imported[importIndex]
            guard entry.proxy.kind == saved.kind,
                  candidateHost == saved.host,
                  entry.proxy.port == saved.port,
                  candidateUser == saved.username else {
                continue
            }

            let baseName = entry.proxy.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let expectedBaseName = baseName.isEmpty
                ? "\(DisplayText.proxyKind(entry.proxy.kind)) · \(candidateHost)"
                : baseName
            guard saved.name == expectedBaseName || saved.name.hasPrefix("\(expectedBaseName) (") else {
                continue
            }

            matched.insert(entry.lineNumber)
            importIndex += 1
        }
        return matched
    }

    /// 按与 `ProxyStringParser.parseBatch` 一致的物理行号切分，精准剔除指定行并保留注释与失败行。
    static func removingPhysicalLines(_ lineNumbers: Set<Int>, from raw: String) -> String {
        guard !lineNumbers.isEmpty else { return raw }
        var text = raw
        while text.hasPrefix("\u{FEFF}") {
            text.removeFirst()
        }
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{0085}", with: "\n")
            .replacingOccurrences(of: "\u{2028}", with: "\n")
            .replacingOccurrences(of: "\u{2029}", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let remaining = lines.enumerated().compactMap { index, line in
            lineNumbers.contains(index + 1) ? nil : line
        }
        return remaining.joined(separator: "\n")
    }

    private func importBatch(_ validLines: [BatchProxyParseLine]) {
        guard !isBusy else { return }
        isImportingBatch = true
        let submitted: [(lineNumber: Int, proxy: ProxySettings, password: String?)] = validLines.compactMap { line in
            guard let parsed = line.parsed else { return nil }
            let effectiveKind = parsed.kind ?? batchDefaultKind
            let proxy = ProxySettings(
                name: parsed.defaultDisplayName(fallbackKind: batchDefaultKind),
                kind: effectiveKind,
                host: parsed.host,
                port: parsed.port,
                username: parsed.username
            )
            return (lineNumber: line.lineNumber, proxy: proxy, password: parsed.password)
        }
        let result = model.importProxiesBatch(
            submitted.map { (proxy: $0.proxy, password: $0.password) },
            selectFirstImported: true
        )
        if result.skipped.isEmpty {
            dismiss()
        } else {
            isImportingBatch = false
            if !result.imported.isEmpty {
                let importedLines = Self.importedLineNumbers(submitted: submitted, imported: result.imported)
                let updatedText = Self.removingPhysicalLines(importedLines, from: batchText)
                if updatedText != batchText {
                    preserveBatchReportOnNextTextChange = true
                    batchText = updatedText
                    cachedBatchLines = ProxyStringParser.parseBatch(updatedText)
                }
            }
            let details = result.skipped.prefix(3)
                .map { L10n.text("%@：%@", $0.name, $0.reason) }
                .joined(separator: L10n.text("；"))
            batchReportText = L10n.text("已导入 %lld 条，跳过 %lld 条（%@）。",
                                        result.imported.count,
                                        result.skipped.count,
                                        details)
        }
    }

    private var availableProxies: [ProxySettings] {
        model.proxies.filter { $0.id != original?.id && $0.upstream == nil }
    }

    private var filteredOutChainedCount: Int {
        model.proxies.filter { $0.id != original?.id && $0.upstream != nil }.count
    }

    private var selectedSubscription: Subscription? { subscriptionID.flatMap(model.subscription) }

    private var connectionPath: String {
        let exit = trimmedName.isEmpty ? L10n.text("当前出口代理") : trimmedName
        guard upstreamEnabled else { return L10n.text("本机 → %@ → 网站", exit) }
        let entry: String
        switch upstreamKind {
        case .proxy: entry = upstreamProxyID.flatMap(model.proxy)?.name ?? L10n.text("选择前置代理")
        case .node: entry = nodeName ?? L10n.text("选择前置节点")
        case .custom: entry = L10n.text("自定义前置")
        }
        return L10n.text("本机 → %@ → %@ → 网站", entry, exit)
    }

    /// 已被其它代理用作前置时不能再加前置（只支持两跳），保存前就禁用选择。
    private var downstreamExits: [ProxySettings] {
        original.map(model.proxies(using:)) ?? []
    }

    private var upstreamSection: some View {
        Section {
            Toggle("前置连接", isOn: $upstreamEnabled)
                .disabled(!downstreamExits.isEmpty && !upstreamEnabled)
            if !downstreamExits.isEmpty {
                Text(L10n.text("此代理已被「%@」用作前置，不能再添加前置。",
                               downstreamExits.map(\.name).joined(separator: L10n.text("、"))))
                    .foregroundStyle(.secondary)
            }
            if upstreamEnabled {
                Picker("来源", selection: $upstreamKind) {
                    ForEach(UpstreamKind.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                upstreamOptions
            }
        } footer: {
            if upstreamEnabled {
                Text("先连接前置，再连接当前代理。")
            }
        }
    }

    @ViewBuilder
    private var upstreamOptions: some View {
        switch upstreamKind {
        case .proxy:
            Picker("前置代理", selection: $upstreamProxyID) {
                Text("选择代理").tag(UUID?.none)
                ForEach(availableProxies) { proxy in
                    Text("\(proxy.name) (\(DisplayText.proxyKind(proxy.kind)) · \(proxy.host):\(proxy.port))")
                        .tag(UUID?.some(proxy.id))
                }
                if let id = upstreamProxyID, !availableProxies.contains(where: { $0.id == id }) {
                    Text("前置代理已删除或不可用").tag(UUID?.some(id))
                }
            }
            if availableProxies.isEmpty {
                Text(filteredOutChainedCount > 0
                     ? L10n.text("现有 %lld 个代理均已配置前置；为保持最多两跳，请点击下方新增单跳前置代理。", filteredOutChainedCount)
                     : L10n.text("暂无可用的单跳前置代理，点击下方可就地新增。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Button("新增前置代理…") { showNewProxy = true }
            if let entry = upstreamProxyID.flatMap(model.proxy) {
                UpstreamProxyLatencyRow(model: model, probeState: model.probeState, entry: entry)
            }
        case .node:
            Picker("订阅", selection: $subscriptionID) {
                Text("选择订阅").tag(UUID?.none)
                ForEach(model.subscriptions) { Text($0.name).tag(UUID?.some($0.id)) }
                if let id = subscriptionID, model.subscription(id) == nil {
                    Text("订阅已删除").tag(UUID?.some(id))
                }
            }
            LabeledContent("前置节点") {
                Button {
                    showNodes = true
                } label: {
                    Text(nodeName ?? L10n.text("选择节点…")).lineLimit(1)
                }
                .disabled(selectedSubscription == nil)
                .popover(isPresented: $showNodes) {
                    NodePickerView(
                        model: model,
                        probeState: model.probeState,
                        subscriptionID: subscriptionID,
                        nodes: selectedSubscription?.nodes ?? [],
                        selection: nodeName
                    ) { name in
                        nodeName = name
                        showNodes = false
                    }
                }
            }
            if let subscriptionID, let node = selectedSubscription?.nodes.first(where: { $0.name == nodeName }) {
                UpstreamNodeLatencyRow(
                    model: model,
                    probeState: model.probeState,
                    subscriptionID: subscriptionID,
                    node: node
                )
            }
            if let nodeName, selectedSubscription?.nodes.contains(where: { $0.name == nodeName }) != true {
                Text("此节点已不在订阅中，请重新选择。").foregroundStyle(palette.warningBadgeText)
            }
        case .custom:
            CustomOutboundJSONEditor(json: $customJSON)
        }
    }

    private func pasteProxyFromClipboard() {
        guard let raw = NSPasteboard.general.string(forType: .string),
              let parsed = ProxyStringParser.parse(raw) else {
            autoFillNotice = nil
            errorText = L10n.text("剪贴板中没有可识别的代理字符串（支持 ip:端口:用户名:密码 或 socks5://…）。")
            return
        }
        applyParsedProxy(parsed)
    }

    private func applyParsedProxyIfNeeded(oldValue: String, newValue: String) {
        guard let parsed = ProxyStringParser.parseForAutoFill(oldValue: oldValue, newValue: newValue) else { return }
        applyParsedProxy(parsed)
    }

    private func applyParsedProxy(_ parsed: ParsedProxyString) {
        if host != parsed.host {
            host = parsed.host
        }
        port = String(parsed.port)
        let effectiveKind = parsed.kind ?? kind
        if let parsedKind = parsed.kind {
            kind = parsedKind
        }
        if trimmedName.isEmpty {
            name = parsed.defaultDisplayName(fallbackKind: effectiveKind)
        }
        let hasAuth: Bool
        if let parsedUser = parsed.username {
            authenticated = true
            username = parsedUser
            password = parsed.password ?? ""
            requireExplicitPassword = (original?.username != nil) && (parsed.password?.isEmpty != false)
            hasAuth = true
        } else {
            authenticated = false
            username = ""
            password = ""
            requireExplicitPassword = false
            hasAuth = false
        }
        errorText = nil
        let kindLabel = DisplayText.proxyKind(effectiveKind)
        autoFillNotice = hasAuth
            ? L10n.text("已自动识别 %@ · %@:%lld（含认证）", kindLabel, parsed.host, parsed.port)
            : L10n.text("已自动识别 %@ · %@:%lld", kindLabel, parsed.host, parsed.port)
    }

    private func buildDraftProxy() throws -> ProxySettings {
        guard let parsedPort = Int(trimmedPort), (1...65535).contains(parsedPort) else {
            throw ProxyManagementError.invalidPort
        }
        var proxy = original ?? ProxySettings(name: trimmedName, kind: kind, host: trimmedHost, port: parsedPort)
        proxy.name = trimmedName
        proxy.kind = kind
        proxy.host = trimmedHost
        proxy.port = parsedPort
        proxy.username = authenticated ? username : nil
        if !upstreamEnabled || !allowUpstream {
            proxy.upstream = nil
        } else {
            switch upstreamKind {
            case .proxy:
                guard let id = upstreamProxyID else { throw ProxyChainError.missingProxy }
                proxy.upstream = .proxy(id)
            case .node:
                guard let id = subscriptionID else { throw ProxyChainError.missingSubscription }
                guard let nodeName else { throw ProxyChainError.missingNode }
                proxy.upstream = .node(subscriptionID: id, name: nodeName)
            case .custom: proxy.upstream = .custom(customJSON)
            }
        }
        return proxy
    }

    private func runDraftTest() {
        guard !isBusy else { return }
        cancelDraftTest()
        errorText = nil
        do {
            let draft = try buildDraftProxy()
            let secret = password.isEmpty ? nil : password
            let allowExisting = !requireExplicitPassword
            let isNew = (original == nil)
            draftTestGeneration &+= 1
            let gen = draftTestGeneration
            draftTestState = .running
            draftTestTask = Task { @MainActor in
                defer {
                    if gen == draftTestGeneration {
                        draftTestTask = nil
                        if draftTestState == .running || draftTestState == .queued {
                            draftTestState = nil
                        }
                    }
                }
                do {
                    let result = try await model.testDraftProxy(
                        draft,
                        password: secret,
                        isNew: isNew,
                        allowExistingPassword: allowExisting
                    )
                    guard !Task.isCancelled, gen == draftTestGeneration else { return }
                    draftTestState = .success(result)
                } catch is CancellationError {
                    guard gen == draftTestGeneration else { return }
                    draftTestState = nil
                } catch {
                    guard !Task.isCancelled, gen == draftTestGeneration else { return }
                    draftTestState = .failure(DisplayText.describe(error))
                }
            }
        } catch {
            draftTestState = .failure(DisplayText.describe(error))
        }
    }

    private func cancelDraftTest() {
        draftTestGeneration &+= 1
        draftTestTask?.cancel()
        draftTestTask = nil
        draftTestState = nil
    }

    private func clearDraftTestResult() {
        cancelDraftTest()
    }

    private func save() {
        guard !isBusy else { return }
        do {
            let draft = try buildDraftProxy()
            let secret = password.isEmpty ? nil : password
            let allowExistingPassword = !requireExplicitPassword
            cancelDraftTest()
            isSaving = true
            Task { @MainActor in
                defer { isSaving = false }
                do {
                    try await model.saveProxyValidated(
                        draft,
                        password: secret,
                        isNew: original == nil,
                        allowExistingPassword: allowExistingPassword,
                        selectSavedProxy: selectSavedProxy
                    )
                    onSaved?(model.proxy(draft.id) ?? draft)
                    dismiss()
                } catch { errorText = DisplayText.describe(error) }
            }
        } catch { errorText = DisplayText.describe(error) }
    }
}

struct ProxyDetailView: View {
    @ObservedObject var model: ManagerModel
    @Environment(\.managerAppearancePalette) private var palette
    let proxy: ProxySettings

    private var directProfiles: [Profile] { model.directProfiles(using: proxy) }
    private var indirectProfiles: [(exit: ProxySettings, profile: Profile)] { model.indirectProfiles(using: proxy) }

    var body: some View {
        Form {
            Section {
                HStack {
                    Label(proxy.name, systemImage: "network")
                        .font(.title3.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Button("编辑…") { model.sheet = .editProxy(proxy) }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                        .fixedSize()
                    Button("删除…", role: .destructive) { model.requestDeleteProxy(proxy) }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                        .fixedSize()
                }
                LabeledContent("协议", value: DisplayText.proxyKind(proxy.kind))
                LabeledContent("服务器", value: proxy.host)
                LabeledContent("端口", value: String(proxy.port))
                LabeledContent("认证", value: proxy.username.map { L10n.text("用户名：%@ · 密码保存在钥匙串", $0) } ?? L10n.text("无认证"))
                if proxy.upstream != nil {
                    LabeledContent("连接路径", value: model.connectionPath(proxy))
                }
            } footer: {
                Text(proxy.upstream == nil
                     ? L10n.text("无前置时由 WebKit 直接连接。修改在关联环境下次启动时生效。")
                     : L10n.text("通过前置连接当前出口，任一跳失败都会阻止访问。修改在关联环境下次启动时生效。"))
            }
            ProxyConnectivitySection(model: model, probeState: model.probeState, proxy: proxy)
            Section("使用此代理的环境") {
                if directProfiles.isEmpty && indirectProfiles.isEmpty {
                    Text("尚未关联环境。在新建或编辑环境的「独立代理」中选择此代理。")
                        .foregroundStyle(.secondary)
                }
                ForEach(directProfiles) { profile in
                    Button {
                        model.selection = .profile(profile.id)
                    } label: {
                        HStack(spacing: 8) {
                            Text(profile.name)
                            Spacer()
                            Text("直接绑定")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(palette.persistentPillText)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(palette.persistentPillBackground))
                        }
                    }
                    .buttonStyle(.plain)
                }
                ForEach(indirectProfiles, id: \.profile.id) { item in
                    Button {
                        model.selection = .profile(item.profile.id)
                    } label: {
                        HStack(spacing: 8) {
                            Text(item.profile.name)
                            Spacer()
                            Text(L10n.text("经「%@」间接", item.exit.name))
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(palette.secondaryText)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(palette.cardSecondaryBackground))
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            if !model.proxies(using: proxy).isEmpty {
                Section("将此代理用作前置的代理") {
                    ForEach(model.proxies(using: proxy)) { exit in
                        Button(exit.name) { model.selection = .proxy(exit.id) }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// 独立代理删除确认弹窗：展示直接环境、下游代理及间接经过环境，并支持一键替换为其他代理（默认优先迁移）或解绑切直连。
struct ProxyDeletionSheet: View {
    enum ActionMode: String, CaseIterable {
        case replace
        case detach
    }

    /// 候选代理列表在弹窗打开期间变化时同步修正模式与目标，防止无可选替换项时确认按钮被锁死。
    static func reconciledSelection(
        actionMode: ActionMode,
        replacementProxyID: UUID?,
        candidateIDs: [UUID]
    ) -> (actionMode: ActionMode, replacementProxyID: UUID?) {
        guard !candidateIDs.isEmpty else {
            return (actionMode == .replace ? .detach : actionMode, nil)
        }
        let nextID = replacementProxyID.flatMap { id in candidateIDs.contains(id) ? id : nil } ?? candidateIDs.first
        return (actionMode, nextID)
    }

    @ObservedObject var model: ManagerModel
    let proxy: ProxySettings

    @Environment(\.dismiss) private var dismiss
    @Environment(\.managerAppearancePalette) private var palette
    @State private var actionMode: ActionMode
    @State private var replacementProxyID: UUID?
    @State private var errorText: String?

    init(model: ManagerModel, proxy: ProxySettings) {
        self.model = model
        self.proxy = proxy
        let candidates = model.replacementProxies(excluding: proxy)
        let hasReferences = model.proxyDeletionPlan(for: proxy).hasReferences
        if hasReferences, let first = candidates.first {
            _actionMode = State(initialValue: .replace)
            _replacementProxyID = State(initialValue: first.id)
        } else {
            _actionMode = State(initialValue: .detach)
            _replacementProxyID = State(initialValue: candidates.first?.id)
        }
    }

    private var directProfiles: [Profile] { model.directProfiles(using: proxy) }
    private var downstreamProxies: [ProxySettings] { model.proxies(using: proxy) }
    private var indirectProfiles: [(exit: ProxySettings, profile: Profile)] { model.indirectProfiles(using: proxy) }
    private var replacementCandidates: [ProxySettings] { model.replacementProxies(excluding: proxy) }
    private var selectedReplacement: ProxySettings? {
        replacementProxyID.flatMap { id in replacementCandidates.first { $0.id == id } }
    }
    private var plan: ManagerModel.ProxyDeletionPlan { model.proxyDeletionPlan(for: proxy) }

    private var confirmTitle: String {
        guard plan.hasReferences else { return L10n.text("删除") }
        switch actionMode {
        case .replace: return L10n.text("替换并删除")
        case .detach: return plan.confirmButtonTitle
        }
    }

    private var canConfirm: Bool {
        if !plan.hasReferences { return true }
        switch actionMode {
        case .replace: return selectedReplacement != nil
        case .detach: return true
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(palette.dangerBadgeFill)
                        .frame(width: 38, height: 38)
                    Image(systemName: plan.hasReferences ? "exclamationmark.triangle.fill" : "trash.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(palette.dangerBadgeText)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(L10n.text("删除代理「%@」？", proxy.name))
                        .font(.headline)
                        .lineLimit(2)
                    Text(verbatim: "\(DisplayText.proxyKind(proxy.kind)) · \(proxy.host):\(proxy.port)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .padding(.top, 20)
            .padding(.bottom, 14)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if plan.hasReferences {
                        VStack(alignment: .leading, spacing: 0) {
                            if !directProfiles.isEmpty {
                                profileImpactSection
                            }
                            if !directProfiles.isEmpty && !downstreamProxies.isEmpty {
                                Divider()
                            }
                            if !downstreamProxies.isEmpty {
                                downstreamImpactSection
                            }
                            if !indirectProfiles.isEmpty {
                                Divider()
                                indirectImpactSection
                            }
                        }
                        .background(
                            RoundedRectangle(cornerRadius: 10)
                                .fill(palette.cardBackground)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .strokeBorder(palette.borderColor, lineWidth: 1)
                        )

                        actionSelectionCard
                    }

                    VStack(alignment: .leading, spacing: 5) {
                        if plan.hasRunningAffectedProfiles {
                            Label("已运行的环境将在下次启动时生效。", systemImage: "info.circle")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Text("代理配置与钥匙串中的密码将被永久删除，此操作无法撤销。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let errorText {
                        Text(errorText)
                            .font(.caption)
                            .foregroundStyle(palette.dangerBadgeText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(20)
            }
            .frame(
                minHeight: plan.hasReferences ? 260 : 88,
                idealHeight: plan.hasReferences ? 420 : 104,
                maxHeight: 540
            )

            Divider()

            HStack(spacing: 10) {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .fixedSize(horizontal: true, vertical: false)
                Button(confirmTitle, role: .destructive) { confirmDelete() }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(!canConfirm)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .frame(width: 500)
        .onAppear { reconcileReplacementSelection() }
        .onChange(of: replacementCandidates.map(\.id)) { reconcileReplacementSelection() }
        .onChange(of: actionMode) { errorText = nil }
        .onChange(of: replacementProxyID) { errorText = nil }
    }

    private func reconcileReplacementSelection() {
        let reconciled = Self.reconciledSelection(
            actionMode: actionMode,
            replacementProxyID: replacementProxyID,
            candidateIDs: replacementCandidates.map(\.id)
        )
        actionMode = reconciled.actionMode
        replacementProxyID = reconciled.replacementProxyID
    }

    private var actionSelectionCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("处理受影响的关联")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            if !replacementCandidates.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Button {
                        actionMode = .replace
                        if replacementProxyID == nil {
                            replacementProxyID = replacementCandidates.first?.id
                        }
                    } label: {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: actionMode == .replace ? "largecircle.fill.circle" : "circle")
                                .foregroundStyle(actionMode == .replace ? palette.accentColor : palette.secondaryText)
                                .padding(.top, 1)
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text("替换为其他代理后再删除")
                                        .font(.callout.weight(.medium))
                                        .foregroundStyle(palette.primaryText)
                                    impactTag("推荐", foreground: palette.positiveBadgeText, background: palette.positiveBadgeBackground)
                                }
                                Text("保留直接环境的「跟随代理语言/时区」设置，避免暴露本机 IP。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(actionMode == .replace ? .isSelected : [])

                    if actionMode == .replace {
                        VStack(alignment: .leading, spacing: 6) {
                            Picker("替代代理", selection: $replacementProxyID) {
                                ForEach(replacementCandidates) { candidate in
                                    Text(candidateLabel(candidate)).tag(UUID?.some(candidate.id))
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: .infinity)

                            if !downstreamProxies.isEmpty, let replacement = selectedReplacement {
                                if replacement.upstream != nil {
                                    Text("所选替代代理本身已配前置，为保持最多两跳，受影响的下游出口代理将移除前置并降为单跳。")
                                        .font(.caption)
                                        .foregroundStyle(palette.warningBadgeText)
                                        .fixedSize(horizontal: false, vertical: true)
                                } else {
                                    Text(L10n.text("下游出口代理的前置将同步替换为「%@」（自环项将移除前置）。", replacement.name))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        .padding(.leading, 24)
                    }
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(actionMode == .replace ? palette.accentSoftBackground : palette.cardSecondaryBackground)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(actionMode == .replace ? palette.accentColor.opacity(0.6) : palette.borderColor, lineWidth: 1)
                )
            }

            Button {
                actionMode = .detach
            } label: {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: actionMode == .detach ? "largecircle.fill.circle" : "circle")
                        .foregroundStyle(actionMode == .detach ? palette.dangerBadgeText : palette.secondaryText)
                        .padding(.top, 1)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(downstreamProxies.isEmpty ? L10n.text("切回直连并删除") : L10n.text("解除引用并删除"))
                            .font(.callout.weight(.medium))
                            .foregroundStyle(palette.primaryText)
                        Text(plan.clearsFollowProxyRegion
                             ? L10n.text("直接环境切回直连且关闭跟随代理语言/时区；下游代理将移除前置连接。")
                             : L10n.text("直接环境将切回本机直连，下游代理将移除前置连接。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(actionMode == .detach ? .isSelected : [])
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(actionMode == .detach ? palette.dangerBadgeFill.opacity(0.6) : palette.cardSecondaryBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(actionMode == .detach ? palette.dangerBadgeStroke : palette.borderColor, lineWidth: 1)
            )
        }
    }

    private func candidateLabel(_ candidate: ProxySettings) -> String {
        let count = model.directProfiles(using: candidate).count
        let suffix = count > 0 ? L10n.text(" · %lld 个环境", count) : ""
        return "\(candidate.name) (\(DisplayText.proxyKind(candidate.kind)) · \(candidate.host):\(candidate.port)\(suffix))"
    }

    private var profileImpactSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(actionMode == .replace ? L10n.text("直接绑定的环境（将同步换绑）") : L10n.text("这些环境将切回直连"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(L10n.text("%lld 个", directProfiles.count))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.primary.opacity(0.07)))
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(directProfiles) { profile in
                        Button {
                            dismiss()
                            model.selection = .profile(profile.id)
                        } label: {
                            HStack(spacing: 8) {
                                ProfileAvatar(profile: profile, size: 20)
                                Text(profile.name)
                                    .font(.callout)
                                    .foregroundStyle(palette.primaryText)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 6)
                                if profile.mode == .ephemeral {
                                    impactTag("临时", foreground: palette.ephemeralPillText, background: palette.ephemeralPillBackground)
                                }
                                if model.runState(profile.id) != .stopped {
                                    impactTag("运行中", foreground: palette.positiveBadgeText, background: palette.positiveBadgeBackground)
                                }
                                if profile.followProxyLanguages || profile.followProxyTimeZone {
                                    impactTag("跟随代理", foreground: palette.secondaryText, background: palette.cardSecondaryBackground)
                                }
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("跳转到该环境")
                    }
                }
            }
            .frame(height: min(max(CGFloat(directProfiles.count) * 30 - 4, 26), 130))

            if plan.clearsFollowProxyRegion && actionMode == .detach {
                Text("跟随代理的语言/时区设置将一并关闭。")
                    .font(.caption)
                    .foregroundStyle(palette.warningBadgeText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
    }

    private var downstreamImpactSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(actionMode == .replace ? L10n.text("将此代理用作前置的出口代理") : L10n.text("这些代理将移除前置连接"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(L10n.text("%lld 个", downstreamProxies.count))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.primary.opacity(0.07)))
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(downstreamProxies) { exit in
                        Button {
                            dismiss()
                            model.selection = .proxy(exit.id)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "network")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 20, height: 20)
                                Text(exit.name)
                                    .font(.callout)
                                    .foregroundStyle(palette.primaryText)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 6)
                                Text(verbatim: "\(exit.host):\(exit.port)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("跳转到该代理")
                    }
                }
            }
            .frame(height: min(max(CGFloat(downstreamProxies.count) * 30 - 4, 26), 100))
        }
        .padding(12)
    }

    private var indirectImpactSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("通过下游出口间接经过的环境")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(L10n.text("%lld 个", indirectProfiles.count))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.primary.opacity(0.07)))
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(indirectProfiles, id: \.profile.id) { item in
                        Button {
                            dismiss()
                            model.selection = .profile(item.profile.id)
                        } label: {
                            HStack(spacing: 8) {
                                ProfileAvatar(profile: item.profile, size: 20)
                                Text(item.profile.name)
                                    .font(.callout)
                                    .foregroundStyle(palette.primaryText)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(L10n.text("经「%@」", item.exit.name))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 6)
                                if model.runState(item.profile.id) != .stopped {
                                    impactTag("运行中", foreground: palette.positiveBadgeText, background: palette.positiveBadgeBackground)
                                }
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("跳转到该环境")
                    }
                }
            }
            .frame(height: min(max(CGFloat(indirectProfiles.count) * 30 - 4, 26), 96))
        }
        .padding(12)
    }

    private func impactTag(_ title: LocalizedStringKey, foreground: Color, background: Color) -> some View {
        Text(title)
            .font(.caption2.weight(.medium))
            .lineLimit(1)
            .foregroundStyle(foreground)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(background))
            .fixedSize()
    }

    private func confirmDelete() {
        do {
            let strategy: ManagerModel.ProxyDeletionStrategy
            if !plan.hasReferences {
                strategy = .forbidIfReferenced
            } else {
                switch actionMode {
                case .replace:
                    guard let replacementID = selectedReplacement?.id else {
                        throw ProxyManagementError.invalidReplacementProxy
                    }
                    strategy = .replaceWithProxy(replacementID)
                case .detach:
                    strategy = .detachToDirect
                }
            }
            try model.deleteProxy(proxy, strategy: strategy)
            dismiss()
        } catch {
            model.reload()
            errorText = DisplayText.describe(error)
        }
    }
}

/// 仅订阅 `probeState` 的前置独立代理延迟行，避免测速期间重绘整个 `ProxyEditorView`。
private struct UpstreamProxyLatencyRow: View {
    let model: ManagerModel
    @ObservedObject var probeState: ManagerProbeState
    let entry: ProxySettings

    var body: some View {
        HStack {
            ProxyLatencyView(state: probeState.proxyTests[entry.id])
            if probeState.proxyTests[entry.id] == .running {
                Button("取消测试") { model.cancelProxyTest(entry.id) }
            } else {
                Button("测试前置延迟") { model.testProxy(entry) }
            }
        }
    }
}

/// 仅订阅 `probeState` 的前置订阅节点延迟行。
private struct UpstreamNodeLatencyRow: View {
    let model: ManagerModel
    @ObservedObject var probeState: ManagerProbeState
    let subscriptionID: UUID
    let node: SubscriptionNode

    var body: some View {
        let state = probeState.nodeTestState(subscriptionID: subscriptionID, node: node)
        HStack {
            ProxyLatencyView(state: state)
            Button("测试前置延迟") { model.testNodes([node], subscriptionID: subscriptionID) }
                .disabled(state == .running || state == .queued)
        }
    }
}

/// 仅订阅 `probeState` 的独立代理连通性分区，避免测速进度更新引发整个详情页刷新。
private struct ProxyConnectivitySection: View {
    let model: ManagerModel
    @ObservedObject var probeState: ManagerProbeState
    let proxy: ProxySettings

    var body: some View {
        Section {
            HStack {
                Text("连通性")
                Spacer()
                if probeState.proxyTests[proxy.id] == .running {
                    ProgressView().controlSize(.small)
                    Button("取消测试") { model.cancelProxyTest(proxy.id) }
                } else {
                    Button("测试连接") { model.testProxy(proxy) }
                }
            }
            switch probeState.proxyTests[proxy.id] {
            case .queued, .running:
                Text(proxy.upstream == nil
                     ? L10n.text("正在通过此代理请求 HTTPS…")
                     : L10n.text("正在通过完整两跳链路请求 HTTPS…")).foregroundStyle(.secondary)
            case .success(let result):
                Label("HTTPS 连接成功", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                LabeledContent("出口 IP", value: result.exitIP)
                LabeledContent("请求耗时", value: L10n.text("%lld ms", Int(result.duration * 1000)))
                LabeledContent("测试时间", value: result.testedAt.formatted(date: .omitted, time: .standard))
            case .failure(let message):
                Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
            case nil:
                Text("尚未测试").foregroundStyle(.secondary)
            }
        } footer: {
            Text(L10n.text("通过所选代理访问 Cloudflare HTTPS，最多等待 %lld 秒，不回退直连。结果仅代表此测试站点，不修改代理配置。", Int(ProxyConnectionTester.timeout)))
        }
    }
}

@MainActor
private final class BatchFilePickerLifecycle {
    var isActive = true
    var generation: UInt64 = 0

    nonisolated init() {}
}

@MainActor
private enum BatchProxyFilePicker {
    private static var isPresenting = false

    static var allowedContentTypes: [UTType] {
        var types: [UTType] = [.plainText, .text, .json]
        for ext in ["yaml", "yml", "conf"] {
            if let type = UTType(filenameExtension: ext) {
                types.append(type)
            }
        }
        return types
    }

    static func present(message: String, onSelect: @escaping @MainActor (URL) -> Void) {
        guard !isPresenting else { return }
        isPresenting = true

        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = allowedContentTypes
        panel.message = message

        let deliver: @MainActor (NSApplication.ModalResponse) -> Void = { response in
            defer { isPresenting = false }
            guard response == .OK, let url = panel.url else { return }
            onSelect(url)
        }

        let targetWindow: NSWindow? = {
            if let key = NSApp.keyWindow, key.attachedSheet == nil {
                return key
            }
            if let main = NSApp.mainWindow, main.attachedSheet == nil {
                return main
            }
            return nil
        }()

        if let targetWindow {
            panel.beginSheetModal(for: targetWindow) { response in
                Task { @MainActor in
                    deliver(response)
                }
            }
        } else {
            panel.begin { response in
                Task { @MainActor in
                    deliver(response)
                }
            }
        }
    }
}
