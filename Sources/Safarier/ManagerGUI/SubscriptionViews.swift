import SwiftUI
import AppKit
import SafarierCore

/// 选中订阅时的详情：链接、更新时间、节点表。节点表不显示 UUID / 密码。
struct SubscriptionDetailView: View {
    @ObservedObject var model: ManagerModel
    let subscription: Subscription

    var body: some View {
        let refreshing = model.refreshing.contains(subscription.id)
        let usage = Dictionary(grouping: model.profiles.filter { $0.subscriptionID == subscription.id }, by: { $0.nodeName ?? "" })
        let upstreamUsage = Dictionary(grouping: model.proxies(using: subscription), by: { $0.upstream?.nodeName ?? "" })
        VStack(alignment: .leading, spacing: 0) {
            header(refreshing)
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
            SubscriptionHostVPNNoticesView(
                model: model,
                probeState: model.probeState,
                subscription: subscription
            )
            Divider()
            if subscription.nodes.isEmpty {
                ContentUnavailableView(
                    "没有节点",
                    systemImage: "point.3.connected.trianglepath.dotted",
                    description: Text("订阅里没有可识别的节点，点「刷新订阅」重新拉取。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                SubscriptionNodesTableView(
                    model: model,
                    probeState: model.probeState,
                    subscription: subscription,
                    usage: usage,
                    upstreamUsage: upstreamUsage,
                    hostVPNPolicy: model.hostVPNPolicy,
                    hasActiveTunnel: model.localNetworkSnapshot.hasActiveTunnel
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func header(_ refreshing: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 14) {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 50, height: 50)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Color.indigo.gradient))
                VStack(alignment: .leading, spacing: 4) {
                    Text(subscription.name)
                        .font(.title3.weight(.semibold))
                        .lineLimit(1)
                    Text(model.isInline(subscription) ? L10n.text("直接粘贴的节点链接（保存在本机）") : subscription.url.absoluteString)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    HStack(spacing: 6) {
                        ForEach(protocolCounts, id: \.type) { item in
                            HStack(spacing: 3) {
                                ProtocolBadge(type: item.type)
                                Text(verbatim: "\(item.count)")
                                    .font(.caption)
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Text(updatedText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 16)
                Button { model.refresh(subscription) } label: {
                    HStack(spacing: 6) {
                        if refreshing {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                        Text(refreshing ? L10n.text("正在刷新…") : L10n.text("刷新订阅"))
                            .lineLimit(1)
                    }
                    .frame(minWidth: 96)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(refreshing)
            }

            Divider()

            HStack(spacing: 8) {
                SubscriptionLatencyActionButton(
                    model: model,
                    probeState: model.probeState,
                    subscription: subscription,
                    refreshing: refreshing
                )
                Button { model.sheet = .renameSubscription(subscription) } label: {
                    Label("重命名…", systemImage: "pencil")
                        .lineLimit(1)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                Spacer(minLength: 12)
                Button(role: .destructive) { model.confirmation = .deleteSubscription(subscription) } label: {
                    Label("删除…", systemImage: "trash")
                        .lineLimit(1)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(refreshing)
            }
        }
    }

    static func protocolCounts(for nodes: [SubscriptionNode]) -> [(type: SubscriptionNodeType, count: Int)] {
        var counts: [SubscriptionNodeType: Int] = [:]
        for node in nodes {
            counts[node.type, default: 0] += 1
        }
        return SubscriptionNodeType.allCases.compactMap { type in
            guard let count = counts[type], count > 0 else { return nil }
            return (type, count)
        }
    }

    private var protocolCounts: [(type: SubscriptionNodeType, count: Int)] {
        Self.protocolCounts(for: subscription.nodes)
    }

    private var updatedText: String {
        guard let updatedAt = subscription.updatedAt else { return L10n.text("从未更新") }
        return L10n.text("· 更新于 %@", updatedAt.formatted(.relative(presentation: .named)))
    }
}

/// 仅观察 `probeState` 的宿主机 VPN 测速全败逃生条与 Mieru 隧道边界提示，避免测速进度更新拖慢订阅头部重绘。
private struct SubscriptionHostVPNNoticesView: View {
    @ObservedObject var model: ManagerModel
    @ObservedObject var probeState: ManagerProbeState
    let subscription: Subscription

    private var testedStats: (tested: Int, succeeded: Int) {
        var tested = 0
        var succeeded = 0
        for node in subscription.nodes {
            switch probeState.nodeTestState(subscriptionID: subscription.id, node: node) {
            case .success:
                tested += 1
                succeeded += 1
            case .failure:
                tested += 1
            case .queued, .running, nil:
                break
            }
        }
        return (tested, succeeded)
    }

    var body: some View {
        let stats = testedStats
        let escapePresentation = SubscriptionAllTimeoutEscapePresentation.resolve(
            policy: model.hostVPNPolicy,
            hasActiveTunnel: model.localNetworkSnapshot.hasActiveTunnel,
            testedNodeCount: stats.tested,
            succeededNodeCount: stats.succeeded,
            isTesting: probeState.isTestingNodes(subscriptionID: subscription.id)
        )
        let mieruPresentation = MieruTunnelNoticePresentation.resolve(
            policy: model.hostVPNPolicy,
            hasActiveTunnel: model.localNetworkSnapshot.hasActiveTunnel,
            nodes: subscription.nodes
        )
        if escapePresentation.isVisible || mieruPresentation.isVisible {
            VStack(alignment: .leading, spacing: 8) {
                if escapePresentation.isVisible {
                    SubscriptionAllTimeoutEscapeBannerView(presentation: escapePresentation) {
                        model.switchToHostVPNRelayAndRetest(subscription: subscription)
                    }
                }
                if mieruPresentation.isVisible {
                    MieruTunnelLimitationBadgeView(
                        presentation: mieruPresentation,
                        style: .inlineBanner
                    )
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 12)
        }
    }
}

/// 仅观察 `probeState` 的订阅全量测速 / 取消按钮，避免测速进度更新触发头部及父视图重绘。
private struct SubscriptionLatencyActionButton: View {
    let model: ManagerModel
    @ObservedObject var probeState: ManagerProbeState
    let subscription: Subscription
    let refreshing: Bool

    var body: some View {
        if probeState.isTestingNodes(subscriptionID: subscription.id) {
            Button { model.cancelNodeTests(subscriptionID: subscription.id) } label: {
                Label("取消测试", systemImage: "xmark.circle")
                    .lineLimit(1)
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
        } else {
            Button { model.testNodes(subscription.nodes, subscriptionID: subscription.id) } label: {
                Label("测试全部延迟", systemImage: "bolt")
                    .lineLimit(1)
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .disabled(subscription.nodes.isEmpty || refreshing)
        }
    }
}

/// 仅观察 `probeState` 的订阅节点延迟表，单帧合帧刷新只重绘此表区域。
private struct SubscriptionNodesTableView: View {
    let model: ManagerModel
    @ObservedObject var probeState: ManagerProbeState
    let subscription: Subscription
    let usage: [String: [Profile]]
    let upstreamUsage: [String: [ProxySettings]]
    let hostVPNPolicy: HostVPNPolicy
    let hasActiveTunnel: Bool
    @State private var sortOrder = [SubscriptionLatencyComparator()]

    private var rows: [SubscriptionNodeTableRow] {
        SubscriptionNodeTableRow.makeRows(subscription.nodes) { node in
            probeState.nodeTestState(subscriptionID: subscription.id, node: node)
        }.sorted(using: sortOrder.isEmpty ? [SubscriptionLatencyComparator()] : sortOrder)
    }

    var body: some View {
        Table(rows, sortOrder: $sortOrder) {
            TableColumn("名称") { row in Text(row.node.name) }
                .width(min: 110, ideal: 150)
            TableColumn("协议") { row in
                HStack(spacing: 4) {
                    ProtocolBadge(type: row.node.type)
                    if row.node.type == .mieru {
                        MieruTunnelLimitationBadgeView(
                            policy: hostVPNPolicy,
                            hasActiveTunnel: hasActiveTunnel,
                            nodeType: row.node.type,
                            style: .compactBadge
                        )
                    }
                }
            }
                .width(min: 64, ideal: 162, max: 220)
            TableColumn("服务器") { row in
                let node = row.node
                let endpoint = "\(node.server):\(node.serverPort)"
                Text(verbatim: endpoint)
                    .monospaced()
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(endpoint)
            }
            .width(min: 145, ideal: 185)
            TableColumn("传输") { row in Text(row.node.transport ?? "tcp") }
                .width(min: 50, ideal: 60, max: 90)
            TableColumn("TLS") { row in
                let node = row.node
                if node.tls {
                    Image(systemName: "lock.fill").foregroundStyle(.green).help(node.serverName ?? "TLS")
                } else {
                    Text("—").foregroundStyle(.secondary)
                }
            }
            .width(min: 36, ideal: 40, max: 60)
            TableColumn("HTTPS 延迟", sortUsing: SubscriptionLatencyComparator()) { row in
                HStack {
                    ProxyLatencyView(state: row.testState)
                    Spacer(minLength: 4)
                    Button { model.testNodes([row.node], subscriptionID: subscription.id) } label: {
                        Image(systemName: "speedometer")
                    }
                    .buttonStyle(.borderless)
                    .help("测试延迟")
                    .disabled(row.testState == .running || row.testState == .queued)
                }
            }
            .width(min: 110, ideal: 130, max: 180)
            TableColumn("绑定环境") { row in
                let node = row.node
                Text(usage[node.name]?.map(\.name).joined(separator: L10n.text("、")) ?? "")
                    .foregroundStyle(.secondary)
            }
            .width(min: 60, ideal: 110)
            TableColumn("用作前置") { row in
                let node = row.node
                Text(upstreamUsage[node.name]?.map(\.name).joined(separator: L10n.text("、")) ?? "")
                    .foregroundStyle(.secondary)
            }
            .width(min: 60, ideal: 110)
        }
    }
}

/// 添加订阅：与命令行 `sub add` 一样，先拉取（或解析粘贴的节点链接）成功再保存。
struct SubscriptionEditorView: View {
    @ObservedObject var model: ManagerModel

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var url = ""
    @State private var busy = false
    @State private var errorText: String?

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("名称", text: $name, prompt: Text("例如：机场 A"))
                    TextField("订阅链接", text: $url, prompt: Text("https://… 或直接粘贴 ss:// vless:// 等节点链接"), axis: .vertical)
                        .autocorrectionDisabled()
                        .lineLimit(1...6)
                    Button("选择 Clash YAML 文件…") { chooseFile() }
                } header: {
                    Text("添加订阅")
                } footer: {
                    Text("可填写订阅网址、粘贴节点链接或 Clash YAML，也可选择本地文件。Clash 支持 HTTP / HTTPS、SOCKS5、Shadowsocks / SS2022、VMess、Trojan、AnyTLS、VLESS / Reality、Mieru 和 Hysteria2；只导入节点，不应用文件中的路由或 DNS 设置。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .disabled(busy)

            Divider()
            HStack(spacing: 10) {
                if busy {
                    ProgressView().controlSize(.small)
                    Text("正在拉取节点…").foregroundStyle(.secondary)
                } else if let errorText {
                    Label(errorText, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
                Button("取消", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("添加") { submit() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy || name.trimmingCharacters(in: .whitespaces).isEmpty || url.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(16)
        }
        .frame(width: 560, height: 380)
        .interactiveDismissDisabled(busy)
        .outsideClickDismissDisabled(busy)
        .onChange(of: [name, url]) { errorText = nil }
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let file = panel.url {
            url = file.absoluteString
            if name.isEmpty { name = file.deletingPathExtension().lastPathComponent }
        }
    }

    private func submit() {
        let raw = url.trimmingCharacters(in: .whitespacesAndNewlines)
        errorText = nil
        busy = true
        Task {
            defer { busy = false }
            do {
                try await model.addSubscription(name: name.trimmingCharacters(in: .whitespacesAndNewlines), input: raw)
                dismiss()
            } catch {
                errorText = DisplayText.describe(error)
            }
        }
    }
}

/// 重命名已添加的订阅：只改显示名称，不动订阅来源、节点和环境绑定。
struct SubscriptionRenameView: View {
    @ObservedObject var model: ManagerModel
    let subscription: Subscription

    @Environment(\.dismiss) private var dismiss
    @Environment(\.managerAppearancePalette) private var palette
    @FocusState private var isNameFocused: Bool
    @State private var name: String
    @State private var errorText: String?

    private static let maxNameLength = Subscription.maxNameLength

    init(model: ManagerModel, subscription: Subscription) {
        self.model = model
        self.subscription = subscription
        _name = State(initialValue: subscription.name)
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isTooLong: Bool { trimmedName.count > Self.maxNameLength }
    private var canSave: Bool { !trimmedName.isEmpty && trimmedName != subscription.name && !isTooLong }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "pencil.line")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(palette.accentColor)
                        .frame(width: 36, height: 36)
                        .background(RoundedRectangle(cornerRadius: 10).fill(palette.accentSoftBackground))
                    VStack(alignment: .leading, spacing: 3) {
                        Text("重命名订阅")
                            .font(.headline)
                        Text(L10n.text("仅更新显示名称；原链接、已导入的 %lld 个节点与环境绑定均保持不变。", subscription.nodes.count))
                            .font(.caption)
                            .foregroundStyle(palette.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("订阅名称")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(palette.secondaryText)
                        Spacer()
                        Text(verbatim: "\(trimmedName.count) / \(Self.maxNameLength)")
                            .font(.caption2)
                            .monospacedDigit()
                            .foregroundStyle(isTooLong ? palette.dangerBadgeText : palette.tertiaryText)
                    }

                    HStack(spacing: 6) {
                        TextField("输入新的订阅名称", text: $name)
                            .textFieldStyle(.plain)
                            .focused($isNameFocused)
                            .onSubmit {
                                if canSave { save() }
                            }
                        if !name.isEmpty {
                            Button {
                                name = ""
                                isNameFocused = true
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(palette.tertiaryText)
                            }
                            .buttonStyle(.plain)
                            .help("清空")
                            .accessibilityLabel(Text("清空"))
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(palette.cardBackground))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(
                                isTooLong ? palette.dangerBadgeStroke : (isNameFocused ? palette.accentColor : palette.strongBorderColor),
                                lineWidth: isNameFocused ? 1.5 : 1
                            )
                    )

                    if let errorText {
                        Label(errorText, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(palette.dangerBadgeText)
                            .lineLimit(2)
                    } else if isTooLong {
                        Label("订阅名称不能超过 128 个字符。", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(palette.dangerBadgeText)
                    }
                }
            }
            .padding(20)

            Divider()

            HStack(spacing: 10) {
                Spacer(minLength: 0)
                Button("取消", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("保存名称") { save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSave)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(palette.cardSecondaryBackground)
        }
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: name) { errorText = nil }
        .task {
            await Task.yield()
            isNameFocused = true
        }
    }

    private func save() {
        guard canSave else { return }
        do {
            try model.renameSubscription(subscription, to: trimmedName)
            dismiss()
        } catch {
            errorText = DisplayText.describe(error)
        }
    }
}
