import SwiftUI
import SafarierCore
import SafarierNetwork

/// 「直连 → 强制使用本机网络」下的出网网卡选择器、四态语义摘要卡与 Clash TUN WebRTC 提醒条。
/// 全部展示逻辑严格消费 `LocalNetworkInterfaceResolver.evaluate(from:pinned:)` 单一真源。
struct LocalNetworkOutboundView: View {
    @ObservedObject var model: ManagerModel
    @ObservedObject var probeState: ManagerProbeState
    @ObservedObject var editor: ProfileEditorState
    @Environment(\.managerAppearancePalette) private var palette

    private var resolution: LocalDirectResolution {
        LocalNetworkInterfaceResolver.evaluate(
            from: model.localNetworkSnapshot,
            pinned: editor.values.localNetworkInterface
        )
    }

    /// 本机直连模式下可能发生 WebRTC 出口分裂的场景（Clash TUN 或锁定副网卡与主网隔离）。
    enum WebRTCLeakWarningKind: Equatable {
        case clashTUN
        case isolatedSecondaryInterface(primaryName: String)
        case clashTUNAndIsolatedSecondaryInterface(primaryName: String)
    }

    static func webRTCLeakWarning(
        outboundKind: ProfileEditorView.OutboundKind,
        bypassSystemProxy: Bool,
        hasActiveTunnel: Bool,
        resolution: LocalDirectResolution,
        spi: SPIFeatures
    ) -> WebRTCLeakWarningKind? {
        guard outboundKind == .direct,
              bypassSystemProxy,
              !spi.contains(.disableWebRTC),
              resolution.onlineService != nil else {
            return nil
        }
        let isolatedPrimary = resolution.isolatedPrimaryService
        switch (hasActiveTunnel, isolatedPrimary) {
        case (true, let primary?):
            return .clashTUNAndIsolatedSecondaryInterface(primaryName: primary.resolvedDisplayName)
        case (true, nil):
            return .clashTUN
        case (false, let primary?):
            return .isolatedSecondaryInterface(primaryName: primary.resolvedDisplayName)
        case (false, nil):
            return nil
        }
    }

    private var webRTCLeakWarning: WebRTCLeakWarningKind? {
        Self.webRTCLeakWarning(
            outboundKind: editor.values.outboundKind,
            bypassSystemProxy: editor.values.bypassSystemProxy,
            hasActiveTunnel: model.localNetworkSnapshot.hasActiveProxyOrTunnel,
            resolution: resolution,
            spi: editor.values.spi
        )
    }

    var body: some View {
        localInterfacePickerRow
            .onAppear {
                model.ensureLocalNetworkExitIPsLoaded()
            }
        localInterfaceStatusCard
        if let warning = webRTCLeakWarning {
            webRTCLeakHintBanner(warning)
        }
    }

    // MARK: - 网卡下拉与手动刷新

    private var localInterfacePickerRow: some View {
        let snapshot = model.localNetworkSnapshot
        let physicalServices = snapshot.physicalServices
        let primaryOnline = snapshot.primaryOnlinePhysicalService
        let savedPin = editor.values.localNetworkInterface
        let selectedServiceID = savedPin?.trimmedServiceID
        let hasOrphanSavedPin = selectedServiceID.map { id in
            !id.isEmpty && !physicalServices.contains(where: { $0.id == id })
        } ?? false

        let autoTitle: String = {
            if let primaryOnline {
                return L10n.text("自动（当前主网：%@ · %@）", primaryOnline.resolvedDisplayName, primaryOnline.interfaceName)
            }
            return L10n.text("自动（当前主网络）")
        }()

        let selection = Binding<String?>(
            get: {
                guard let id = editor.values.localNetworkInterface?.trimmedServiceID, !id.isEmpty else {
                    return nil
                }
                return id
            },
            set: { newServiceID in
                guard let newServiceID else {
                    editor.values.localNetworkInterface = nil
                    return
                }
                if let matched = physicalServices.first(where: { $0.id == newServiceID }) {
                    editor.values.localNetworkInterface = matched.pin
                }
            }
        )

        return HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("出网网卡")
                Text("默认跟随主网络；可锁定到 Wi-Fi 热点或副网卡")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .layoutPriority(1)

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                Picker("出网网卡", selection: selection) {
                    Text(autoTitle).tag(String?.none)
                    ForEach(physicalServices) { service in
                        Text(Self.interfaceOptionLabel(
                            for: service,
                            isPrimary: snapshot.isPrimaryOnlineService(service),
                            exitIPState: probeState.localNetworkExitIPState(for: service)
                        ))
                            .tag(String?.some(service.id))
                    }
                    if hasOrphanSavedPin, let savedPin {
                        let normalized = savedPin.normalized
                        Text(L10n.text("%@（%@ · 未找到）", normalized.resolvedDisplayName, normalized.trimmedInterfaceName))
                            .tag(String?.some(normalized.trimmedServiceID))
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 230, alignment: .trailing)

                Button {
                    model.refreshLocalNetworks(forceExitIPRefresh: true)
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
                .disabled(probeState.isRefreshingLocalNetworks)
                .help(L10n.text("重新扫描本机物理网卡并刷新公网出口 IP"))
                .accessibilityLabel(L10n.text("重新扫描本机物理网卡并刷新公网出口 IP"))
            }
        }
    }

    static func interfaceOptionLabel(
        for service: NetworkServiceState,
        isPrimary: Bool,
        exitIPState: LocalNetworkExitIPState
    ) -> String {
        guard service.isOnline else {
            return L10n.text("%@（%@ · 未连接）", service.resolvedDisplayName, service.interfaceName)
        }
        switch exitIPState {
        case .resolved(let exitIP):
            if isPrimary {
                return L10n.text("%@（%@ · 出口 %@ · 主网）", service.resolvedDisplayName, service.interfaceName, exitIP)
            }
            return L10n.text("%@（%@ · 出口 %@）", service.resolvedDisplayName, service.interfaceName, exitIP)
        case .loading:
            if isPrimary {
                return L10n.text("%@（%@ · 检测出口 IP… · 主网）", service.resolvedDisplayName, service.interfaceName)
            }
            return L10n.text("%@（%@ · 检测出口 IP…）", service.resolvedDisplayName, service.interfaceName)
        case .failed:
            if isPrimary {
                return L10n.text("%@（%@ · 公网不可达 · 主网）", service.resolvedDisplayName, service.interfaceName)
            }
            return L10n.text("%@（%@ · 公网不可达）", service.resolvedDisplayName, service.interfaceName)
        }
    }

    // MARK: - 四态语义摘要卡

    @ViewBuilder
    private var localInterfaceStatusCard: some View {
        if probeState.isRefreshingLocalNetworks {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在重新读取本机物理网卡状态…")
                    .font(.caption)
                    .foregroundStyle(palette.secondaryText)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 8).fill(palette.cardSecondaryBackground))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.borderColor, lineWidth: 1))
        } else {
            switch resolution {
            case .automaticOnline(let service):
                onlineStatusCard(service: service, isolatedFromPrimary: nil)
            case .pinnedOnline(let service, _):
                onlineStatusCard(service: service, isolatedFromPrimary: resolution.isolatedPrimaryService)
            case .pinnedOffline(let service):
                dangerStatusCard(
                    title: L10n.text("已锁定的 %@（%@）当前未连接", service.resolvedDisplayName, service.interfaceName),
                    detail: L10n.text("启动时将严格拦截，绝不会偷偷切回主网或代理软件。请先连接目标网络后点击右侧刷新按钮。")
                )
            case .pinnedMissing(let pin):
                dangerStatusCard(
                    title: L10n.text("已锁定的 %@（%@）在系统中未找到", pin.resolvedDisplayName, pin.trimmedInterfaceName),
                    detail: L10n.text("启动时将严格拦截，绝不会偷偷切回主网或代理软件。请先连接目标网络后点击右侧刷新按钮。")
                )
            case .pinnedInvalid(let error):
                dangerStatusCard(
                    title: L10n.text("锁定的本机物理网卡配置无效，请重新选择出网网卡。"),
                    detail: error.description
                )
            case .automaticUnavailable:
                dangerStatusCard(
                    title: L10n.text("当前找不到可用的物理网络接口"),
                    detail: L10n.text("请先连接 Wi-Fi 或有线网卡，再点击右侧刷新按钮重试。")
                )
            }
        }
    }

    private var preferOverseasFallbackDNS: Bool {
        let effectiveTimeZone: String? = {
            guard editor.values.timeZoneSource == .custom else { return nil }
            let trimmed = editor.values.timeZone.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }()
        let effectiveLanguages: [String] = {
            if editor.values.languageSource == .custom {
                return editor.values.languages.split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
            }
            if let tz = effectiveTimeZone, let locale = CountryLocaleTable.locale(forTimeZone: tz) {
                return locale.languages
            }
            return []
        }()
        return LocalNetworkInterfaceResolver.shouldPreferOverseasFallbackDNS(
            languages: effectiveLanguages,
            timeZoneIdentifier: effectiveTimeZone
        )
    }

    private func onlineStatusCard(service: NetworkServiceState, isolatedFromPrimary: NetworkServiceState?) -> some View {
        let isIsolated = isolatedFromPrimary != nil
        let exitIPState = probeState.localNetworkExitIPState(for: service)
        let candidates = LocalNetworkInterfaceResolver.candidateDNSServers(
            for: service,
            preferOverseasFallback: preferOverseasFallbackDNS
        )
        let dnsSummary = candidates.prefix(2).joined(separator: " / ")
        let bgColor = isIsolated ? palette.positiveBadgeBackground : palette.cardSecondaryBackground
        let borderColor = isIsolated ? palette.positiveBadgeBorder : palette.borderColor
        let titleColor = isIsolated ? palette.positiveBadgeText : palette.primaryText
        let detailColor = isIsolated ? palette.positiveBadgeText.opacity(0.9) : palette.secondaryText

        var technicalParts: [String] = []
        if let lanIP = service.primaryIPv4 {
            technicalParts.append(L10n.text("内网 %@", lanIP))
        }
        if let router = service.validRouter {
            technicalParts.append(L10n.text("网关 %@", router))
        }
        technicalParts.append(L10n.text("DNS %@（探活兜底）", dnsSummary))
        technicalParts.append(L10n.text("localhost 放行"))

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                Label {
                    switch exitIPState {
                    case .resolved(let exitIP):
                        Text(L10n.text("%@（%@ · 出口 %@）", service.resolvedDisplayName, service.interfaceName, exitIP))
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                            .lineLimit(1)
                    case .loading:
                        HStack(spacing: 6) {
                            Text(L10n.text("%@（%@）", service.resolvedDisplayName, service.interfaceName))
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                            ProgressView().controlSize(.mini)
                            Text("正在检测公网出口 IP…")
                                .font(.caption)
                                .foregroundStyle(detailColor)
                                .lineLimit(1)
                        }
                    case .failed:
                        Text(L10n.text("%@（%@ · 公网出口未获取到）", service.resolvedDisplayName, service.interfaceName))
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                    }
                } icon: {
                    Image(systemName: DisplayText.interfaceSymbol(for: service.kind, isOnline: true))
                        .font(.caption)
                }
                .foregroundStyle(titleColor)

                Spacer(minLength: 8)

                if let primary = isolatedFromPrimary {
                    SemanticStatusBadge(
                        title: L10n.text("已与主网 %@ 隔离", primary.interfaceName),
                        systemImage: "checkmark.shield",
                        tone: .positive
                    )
                } else {
                    SemanticStatusBadge(
                        title: L10n.text("当前主网络"),
                        systemImage: "network",
                        tone: .neutral
                    )
                }
            }

            Text(technicalParts.joined(separator: " · "))
                .font(.caption2)
                .monospacedDigit()
                .foregroundStyle(detailColor)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8).fill(bgColor))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(borderColor, lineWidth: 1))
    }

    private func dangerStatusCard(title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "xmark.circle.fill")
                .font(.callout)
                .foregroundStyle(palette.dangerBadgeText)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.dangerBadgeText)
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(palette.dangerBadgeText.opacity(0.92))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8).fill(palette.dangerBadgeFill))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.dangerBadgeStroke, lineWidth: 1))
    }

    // MARK: - 虚拟隧道 / 副网卡隔离下 WebRTC 出口分裂一键关闭提醒

    private func webRTCLeakWarningMessage(for kind: WebRTCLeakWarningKind) -> String {
        switch kind {
        case .clashTUN:
            return L10n.text("检测到本机运行虚拟隧道（如 Clash TUN）或系统代理，网页 WebRTC 的 UDP 流量默认不走代理；建议关闭 WebRTC 防止出口分裂。")
        case .isolatedSecondaryInterface(let primaryName):
            return L10n.text("已锁定副网卡与主网「%@」隔离，网页 WebRTC 的 UDP 流量仍会走系统默认路由并暴露主网 IP；建议关闭 WebRTC 防止出口分裂。", primaryName)
        case .clashTUNAndIsolatedSecondaryInterface(let primaryName):
            return L10n.text("已锁定副网卡与主网「%@」隔离且检测到虚拟隧道或系统代理，网页 WebRTC 的 UDP 流量默认不走代理；建议关闭 WebRTC 防止出口分裂。", primaryName)
        }
    }

    private func webRTCLeakHintBanner(_ kind: WebRTCLeakWarningKind) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(palette.warningBadgeText)
            Text(webRTCLeakWarningMessage(for: kind))
                .font(.caption)
                .foregroundStyle(palette.warningBadgeText)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 6)
            Button("一键关闭 WebRTC") {
                editor.userToggledWebRTC = true
                editor.values.spi.insert(.disableWebRTC)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8).fill(palette.warningBadgeBackground))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.warningBadgeBorder, lineWidth: 1))
    }
}
