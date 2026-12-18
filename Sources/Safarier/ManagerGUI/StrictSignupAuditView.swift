import SwiftUI
import SafarierCore
import SafarierNetwork
import SafarierWebKit

/// 按需实测得到的出口地理快照（仅保存在当前体检弹窗内存，不落盘、不写日志）。
struct LiveExitGeoSnapshot: Equatable, Sendable {
    let exitIP: String?
    let countryCode: String
    let languages: [String]
    let timeZoneIdentifier: String
    let sourceLabel: String
}

/// 启动前强风控注册一致性体检纯逻辑引擎（离线可测，零网络副作用）。
enum StrictSignupPreflightAuditor {
    enum Severity: Int, Equatable, Comparable, Sendable {
        case pass = 0
        case warning = 1
        case critical = 2

        static func < (lhs: Severity, rhs: Severity) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    enum CheckKind: String, CaseIterable, Identifiable, Sendable {
        case storageMode
        case trackingAndFingerprinting
        case webRTCLeak
        case localNetworkGuard
        case popupsAndExtensions
        case regionConsistency
        case engineBaseline

        var id: String { rawValue }
    }

    struct CheckItem: Identifiable, Equatable, Sendable {
        let id: CheckKind
        let severity: Severity
        let title: String
        let detail: String
        let canAutoFix: Bool
    }

    struct AuditInput: Sendable {
        let values: ProfileEditorValues
        let isNew: Bool
        let profileID: UUID?
        let localNetworkSnapshot: NetworkStateSnapshot
        let installedExtensions: [SafarierExtensionRecord]
        let engineBaseline: EngineBaselineDiagnostic
        let liveGeo: LiveExitGeoSnapshot?
        let systemRegionCode: String?
        let systemTimeZoneIdentifier: String

        init(
            values: ProfileEditorValues,
            isNew: Bool,
            profileID: UUID? = nil,
            localNetworkSnapshot: NetworkStateSnapshot,
            installedExtensions: [SafarierExtensionRecord],
            engineBaseline: EngineBaselineDiagnostic,
            liveGeo: LiveExitGeoSnapshot? = nil,
            systemRegionCode: String? = Locale.current.region?.identifier,
            systemTimeZoneIdentifier: String = TimeZone.current.identifier
        ) {
            self.values = values
            self.isNew = isNew
            self.profileID = profileID
            self.localNetworkSnapshot = localNetworkSnapshot
            self.installedExtensions = installedExtensions
            self.engineBaseline = engineBaseline
            self.liveGeo = liveGeo
            self.systemRegionCode = systemRegionCode
            self.systemTimeZoneIdentifier = systemTimeZoneIdentifier
        }
    }

    struct AuditReport: Equatable, Sendable {
        let items: [CheckItem]

        var overallSeverity: Severity {
            items.map(\.severity).max() ?? .pass
        }

        var criticalCount: Int {
            items.filter { $0.severity == .critical }.count
        }

        var warningCount: Int {
            items.filter { $0.severity == .warning }.count
        }

        var passCount: Int {
            items.filter { $0.severity == .pass }.count
        }

        var hasAutoFixableIssues: Bool {
            items.contains { $0.severity != .pass && $0.canAutoFix }
        }
    }

    private static let highRiskExtensionKeywords = [
        "adblock", "ublock", "adguard", "privacy", "ghostery", "disconnect",
        "tampermonkey", "violentmonkey", "userscript", "noscript", "duckduckgo",
        "广告", "拦截", "去广告", "油猴", "脚本",
    ]

    static func audit(_ input: AuditInput) -> AuditReport {
        let items: [CheckItem] = [
            auditStorageMode(input),
            auditTrackingAndFingerprinting(input),
            auditWebRTC(input),
            auditLocalNetworkGuard(input),
            auditPopupsAndExtensions(input),
            auditRegionConsistency(input),
            auditEngineBaseline(input),
        ]
        return AuditReport(items: items)
    }

    /// 一键修复所有可自动修复的红/黄项，返回是否对草稿产生了实际修改。
    @discardableResult
    static func applyAutoFixes(
        to values: inout ProfileEditorValues,
        input: AuditInput
    ) -> Bool {
        let before = values
        let report = audit(input)

        for item in report.items where item.severity != .pass && item.canAutoFix {
            switch item.id {
            case .storageMode:
                if input.isNew && values.mode == .ephemeral {
                    values.mode = .persistent
                    values.cleanDisposable = true
                }
            case .trackingAndFingerprinting:
                values.spi.remove(.fingerprintingProtections)
                values.disableTrackingPrevention = true
            case .webRTCLeak:
                values.spi.insert(.disableWebRTC)
            case .localNetworkGuard:
                values.allowsLocalNetworkAccess = false
            case .popupsAndExtensions:
                values.allowAutomaticPopups = true
                values.ignoreGlobalExtensions = true
            case .regionConsistency:
                // 若只是自定义时区漏开引擎层同步（且无跨国冲突或 .system 待切换），仅补开 .engineTimeZone，不抹掉用户自定义地区。
                let needsOnlyEngineTZSync: Bool = {
                    if let liveGeo = input.liveGeo {
                        let effectiveTZ = effectiveTimeZoneCountry(values: values, systemTimeZoneIdentifier: input.systemTimeZoneIdentifier, liveGeo: liveGeo)
                        let effectiveLang = effectiveLanguageCountry(values: values, systemRegionCode: input.systemRegionCode, effectiveTZCountry: effectiveTZ, liveGeo: liveGeo)
                        let mismatch = (effectiveTZ != nil && effectiveTZ != liveGeo.countryCode)
                            || (effectiveLang != nil && effectiveLang != liveGeo.countryCode)
                        return !mismatch && values.timeZoneSource == .custom && !values.spi.contains(.engineTimeZone)
                    }
                    let tzCountry = countryCode(forTimeZone: values.timeZone)
                    let langCountry = primaryCountryCode(fromLanguagesString: values.languages)
                    let customConflict = values.timeZoneSource == .custom && values.languageSource == .custom
                        && tzCountry != nil && langCountry != nil && tzCountry != langCountry
                    let hasSystemSource = values.languageSource == .system || values.timeZoneSource == .system
                    return !customConflict && !hasSystemSource && values.timeZoneSource == .custom && !values.spi.contains(.engineTimeZone)
                }()

                if needsOnlyEngineTZSync {
                    values.spi.insert(.engineTimeZone)
                } else {
                    if values.languageSource != .proxy {
                        values.languageSource = .proxy
                    }
                    if values.timeZoneSource != .proxy {
                        values.timeZoneSource = .proxy
                    }
                    values.spi.insert(.engineTimeZone)
                }
            case .engineBaseline:
                break
            }
        }

        return values != before
    }

    // MARK: - 7 项单项体检

    private static func auditStorageMode(_ input: AuditInput) -> CheckItem {
        let title = L10n.text("沙盒存储与无痕风险")
        if input.values.mode == .ephemeral {
            let detail = input.isNew
                ? L10n.text("当前为临时（无痕）模式，强风控注册页容易通过存储配额与持久化特征识别无痕环境。可一键切换为「持久 + 洁净注册试用」。")
                : L10n.text("当前环境已固定为临时（无痕）模式且创建后不可更改。若注册或绑卡被拦截，建议新建「持久 + 洁净注册试用」环境。")
            return CheckItem(id: .storageMode, severity: .critical, title: title, detail: detail, canAutoFix: input.isNew)
        }
        if input.values.cleanDisposable {
            return CheckItem(
                id: .storageMode,
                severity: .pass,
                title: title,
                detail: L10n.text("已启用洁净持久试用：底层使用真实磁盘存储避开无痕检测，关闭窗口时可一键转正或彻底销毁数据。"),
                canAutoFix: false
            )
        }
        return CheckItem(
            id: .storageMode,
            severity: .pass,
            title: title,
            detail: L10n.text("当前为标准持久存储，不会触发无痕模式检测；若是重试注册，请确保已清理旧网站数据。"),
            canAutoFix: false
        )
    }

    private static func auditTrackingAndFingerprinting(_ input: AuditInput) -> CheckItem {
        let title = L10n.text("防指纹加噪与智能防跟踪（ITP）")
        let hasAFP = input.values.spi.contains(.fingerprintingProtections)
        let missingITPDisable = !input.values.disableTrackingPrevention
        if hasAFP || missingITPDisable {
            var reasons: [String] = []
            if hasAFP {
                reasons.append(L10n.text("高级隐私保护会对 Canvas / WebGL / Audio 采样加噪"))
            }
            if missingITPDisable {
                reasons.append(L10n.text("未关闭智能防跟踪（ITP），第三方支付与 3DS 验证 iframe 容易丢失 Cookie"))
            }
            return CheckItem(
                id: .trackingAndFingerprinting,
                severity: .critical,
                title: title,
                detail: reasons.joined(separator: L10n.text("；")) + L10n.text("。"),
                canAutoFix: true
            )
        }
        return CheckItem(
            id: .trackingAndFingerprinting,
            severity: .pass,
            title: title,
            detail: L10n.text("已关闭高级隐私保护与智能防跟踪（ITP），第三方验证帧与风控采样保持原生一致。"),
            canAutoFix: false
        )
    }

    private static func auditWebRTC(_ input: AuditInput) -> CheckItem {
        let title = L10n.text("WebRTC 与出口链路一致性")
        let values = input.values
        let disabledWebRTC = values.spi.contains(.disableWebRTC)
        let resolution = LocalNetworkInterfaceResolver.evaluate(
            from: input.localNetworkSnapshot,
            pinned: values.localNetworkInterface
        )
        let mustDisable = values.outboundKind != .direct
            || (values.bypassSystemProxy && (resolution.isIsolatedFromPrimary || (input.localNetworkSnapshot.hasActiveProxyOrTunnel && resolution.onlineService != nil)))

        if mustDisable && !disabledWebRTC {
            return CheckItem(
                id: .webRTCLeak,
                severity: .critical,
                title: title,
                detail: L10n.text("当前使用代理、副网卡隔离或本机存在虚拟隧道 / 系统代理，未关闭 WebRTC 时 UDP 流量可能绕过目标出口造成 IP 分裂。"),
                canAutoFix: true
            )
        }
        if values.outboundKind == .direct && !values.bypassSystemProxy && input.localNetworkSnapshot.hasActiveProxyOrTunnel && !disabledWebRTC {
            return CheckItem(
                id: .webRTCLeak,
                severity: .warning,
                title: title,
                detail: L10n.text("检测到本机运行虚拟隧道（如 Clash TUN）或系统代理，建议关闭 WebRTC 防止真实出口与代理出口同时暴露。"),
                canAutoFix: true
            )
        }
        return CheckItem(
            id: .webRTCLeak,
            severity: .pass,
            title: title,
            detail: disabledWebRTC
                ? L10n.text("已关闭 WebRTC，避免 UDP 直连泄露真实出口或局域网地址。")
                : L10n.text("当前为普通直连且未检测到活跃虚拟隧道或系统代理，WebRTC 出口与网页出口一致。"),
            canAutoFix: false
        )
    }

    private static func auditLocalNetworkGuard(_ input: AuditInput) -> CheckItem {
        let title = L10n.text("本地网络端口防探测")
        if input.values.allowsLocalNetworkAccess {
            return CheckItem(
                id: .localNetworkGuard,
                severity: .warning,
                title: title,
                detail: L10n.text("当前允许公网网页和扩展访问本机与局域网地址，站点可通过端口耗时探测本机服务并关联同一台 Mac 上的其他环境；如无本机 OAuth 回调需求建议关闭放行。"),
                canAutoFix: true
            )
        }
        return CheckItem(
            id: .localNetworkGuard,
            severity: .pass,
            title: title,
            detail: L10n.text("已默认开启本地网络拦截，阻止公网网页与扩展探测本机和局域网端口。"),
            canAutoFix: false
        )
    }

    private static func auditPopupsAndExtensions(_ input: AuditInput) -> CheckItem {
        let title = L10n.text("自动弹窗与全局扩展干扰")
        let values = input.values
        let inheritedGlobals: [SafarierExtensionRecord] = values.ignoreGlobalExtensions ? [] : input.installedExtensions.filter { record in
            guard record.isEnabledGlobally else { return false }
            if let profileID = input.profileID, record.disabledProfileIDs.contains(profileID) {
                return false
            }
            return true
        }
        let riskyGlobals = inheritedGlobals.filter { isHighRiskExtension($0) }

        if !riskyGlobals.isEmpty {
            let names = riskyGlobals.prefix(3).map(\.name).joined(separator: L10n.text("、"))
            return CheckItem(
                id: .popupsAndExtensions,
                severity: .critical,
                title: title,
                detail: L10n.text("本环境将继承全局高风险扩展（%@），极易拦截风控脚本或支付校验，建议开启「忽略全局启用的扩展」。", names),
                canAutoFix: true
            )
        }
        if !values.allowAutomaticPopups || !inheritedGlobals.isEmpty {
            var issues: [String] = []
            if !values.allowAutomaticPopups {
                issues.append(L10n.text("尚未允许网页自动弹窗，可能拦截银行 3DS 验证窗口"))
            }
            if !inheritedGlobals.isEmpty {
                issues.append(L10n.text("将继承 %lld 个全局扩展，建议开启「忽略全局启用的扩展」保持注册环境纯净", inheritedGlobals.count))
            }
            return CheckItem(
                id: .popupsAndExtensions,
                severity: .warning,
                title: title,
                detail: issues.joined(separator: L10n.text("；")) + L10n.text("。"),
                canAutoFix: true
            )
        }
        return CheckItem(
            id: .popupsAndExtensions,
            severity: .pass,
            title: title,
            detail: L10n.text("已允许异步弹窗且不会继承全局扩展，避免支付验证被拦截或脚本注入干扰。"),
            canAutoFix: false
        )
    }

    private static func auditRegionConsistency(_ input: AuditInput) -> CheckItem {
        let title = L10n.text("出口地理与语言 / 时区一致性")
        let values = input.values

        if let liveGeo = input.liveGeo {
            let effectiveTZCountry = effectiveTimeZoneCountry(values: values, systemTimeZoneIdentifier: input.systemTimeZoneIdentifier, liveGeo: liveGeo)
            let effectiveLangCountry = effectiveLanguageCountry(values: values, systemRegionCode: input.systemRegionCode, effectiveTZCountry: effectiveTZCountry, liveGeo: liveGeo)
            let tzMismatch = effectiveTZCountry != nil && effectiveTZCountry != liveGeo.countryCode
            let langMismatch = effectiveLangCountry != nil && effectiveLangCountry != liveGeo.countryCode

            if tzMismatch || langMismatch {
                return CheckItem(
                    id: .regionConsistency,
                    severity: .critical,
                    title: title,
                    detail: L10n.text("实测出口国家为 %@（推荐时区 %@），与当前配置的语言或时区跨国不一致，极易触发地区风控。可一键对齐。", liveGeo.countryCode, liveGeo.timeZoneIdentifier),
                    canAutoFix: true
                )
            }
            if values.timeZoneSource == .custom && !values.spi.contains(.engineTimeZone) {
                return CheckItem(
                    id: .regionConsistency,
                    severity: .warning,
                    title: title,
                    detail: L10n.text("出口地区已一致，但未开启「引擎层时区同步」，网页 JavaScript 可能仍读到系统时区。"),
                    canAutoFix: true
                )
            }
            return CheckItem(
                id: .regionConsistency,
                severity: .pass,
                title: title,
                detail: L10n.text("已通过出口实测（%@ / %@），语言、时区与出口地理保持一致。", liveGeo.countryCode, liveGeo.timeZoneIdentifier),
                canAutoFix: false
            )
        }

        if values.timeZoneSource == .custom && !values.spi.contains(.engineTimeZone) {
            return CheckItem(
                id: .regionConsistency,
                severity: .warning,
                title: title,
                detail: L10n.text("已设置自定义时区，但未开启「引擎层时区同步」，建议开启以确保网页与 Worker 时区一致。"),
                canAutoFix: true
            )
        }
        if values.timeZoneSource == .custom && values.languageSource == .custom {
            let tzCountry = countryCode(forTimeZone: values.timeZone)
            let langCountry = primaryCountryCode(fromLanguagesString: values.languages)
            if let tzCountry, let langCountry, tzCountry != langCountry {
                return CheckItem(
                    id: .regionConsistency,
                    severity: .warning,
                    title: title,
                    detail: L10n.text("自定义语言地区（%@）与自定义时区所属国家（%@）不一致，建议统一到出口所在国家。", langCountry, tzCountry),
                    canAutoFix: true
                )
            }
        }
        let recommendsFollowExitWithoutProbe = values.outboundKind != .direct || values.bypassSystemProxy
        if recommendsFollowExitWithoutProbe && (values.languageSource != .proxy || values.timeZoneSource != .proxy) {
            if values.languageSource == .system || values.timeZoneSource == .system {
                return CheckItem(
                    id: .regionConsistency,
                    severity: .warning,
                    title: title,
                    detail: L10n.text("当前出站支持按出口 IP 自动对齐地区，建议将语言与时区设为「跟随出口」，启动时自动同步国家与时区。"),
                    canAutoFix: true
                )
            }
        }
        return CheckItem(
            id: .regionConsistency,
            severity: .pass,
            title: title,
            detail: values.languageSource == .proxy && values.timeZoneSource == .proxy
                ? L10n.text("已设为启动时按出口 IP 自动匹配语言与时区；可点击上方「实测出口地理」提前核验当前出口国家。")
                : L10n.text("当前区域与时区配置未发现明显冲突；建议在注册前点击「实测出口地理」确认与实际 IP 一致。"),
            canAutoFix: false
        )
    }

    private static func auditEngineBaseline(_ input: AuditInput) -> CheckItem {
        let title = L10n.text("WebKit 引擎同源基线")
        let baseline = input.engineBaseline
        if baseline.hasStagedEngineMismatch {
            return CheckItem(
                id: .engineBaseline,
                severity: .warning,
                title: title,
                detail: L10n.text("当前系统安装的 Safari 使用了独立 Cryptex 新版 WebKit，Safarier 已自动将 User-Agent 对齐到本机实际加载的内核版本（Safari %@）以避免版本错位。", baseline.selectedSafariVersion ?? "—"),
                canAutoFix: false
            )
        }
        let hasStagedWebKit = !(baseline.safariStagedWebKit?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let mappedVersion = baseline.mappedSafariVersion?.trimmingCharacters(in: .whitespacesAndNewlines)
        let installedVersion = baseline.installedSafari?.trimmingCharacters(in: .whitespacesAndNewlines)
        // 无独立 Cryptex 覆盖时，若当前加载的系统 WebKit 映射到的发布系列与本机已装 Safari（含三段补丁号）一致，视为同源一致。
        let isNativeAlignedWithoutCryptex: Bool = {
            guard !hasStagedWebKit,
                  baseline.matchesEngine,
                  let mapped = mappedVersion, !mapped.isEmpty,
                  let installed = installedVersion, !installed.isEmpty
            else {
                return false
            }
            return matchesReleaseFamily(mapped: mapped, installed: installed)
        }()
        if !baseline.matchesEngine || (baseline.relationship == .unverified && !isNativeAlignedWithoutCryptex) {
            return CheckItem(
                id: .engineBaseline,
                severity: .warning,
                title: title,
                detail: L10n.text("未能完全核验本机 Safari 与当前 WebKit 构建号是否同源，如遇风控建议更新 macOS 至最新小版本。"),
                canAutoFix: false
            )
        }
        let displayVersion = [baseline.selectedSafariVersion, installedVersion]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? "—"
        return CheckItem(
            id: .engineBaseline,
            severity: .pass,
            title: title,
            detail: L10n.text("当前加载的 WebKit 内核与本机 Safari %@ 完全同源一致。", displayVersion),
            canAutoFix: false
        )
    }

    private static func matchesReleaseFamily(mapped: String, installed: String) -> Bool {
        if installed == mapped { return true }
        let prefix = mapped + "."
        guard installed.hasPrefix(prefix) else { return false }
        let suffix = installed.dropFirst(prefix.count)
        let segments = suffix.split(separator: ".", omittingEmptySubsequences: false)
        return !segments.isEmpty && segments.allSatisfy { !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }
    }

    // MARK: - 辅助判定

    private static func isHighRiskExtension(_ record: SafarierExtensionRecord) -> Bool {
        let haystack = [record.name, record.logicalID ?? "", record.descriptionText ?? ""]
            .joined(separator: " ")
            .lowercased()
        return highRiskExtensionKeywords.contains { haystack.contains($0) }
    }

    private static func effectiveTimeZoneCountry(
        values: ProfileEditorValues,
        systemTimeZoneIdentifier: String,
        liveGeo: LiveExitGeoSnapshot
    ) -> String? {
        switch values.timeZoneSource {
        case .proxy:
            return liveGeo.countryCode
        case .system:
            return countryCode(forTimeZone: systemTimeZoneIdentifier)
        case .custom:
            return countryCode(forTimeZone: values.timeZone)
        }
    }

    private static func effectiveLanguageCountry(
        values: ProfileEditorValues,
        systemRegionCode: String?,
        effectiveTZCountry: String?,
        liveGeo: LiveExitGeoSnapshot
    ) -> String? {
        switch values.languageSource {
        case .proxy:
            return liveGeo.countryCode
        case .system:
            // 自动语言在配置了时区时会跟随时区，否则跟随系统地区。
            return effectiveTZCountry ?? systemRegionCode?.uppercased()
        case .custom:
            return primaryCountryCode(fromLanguagesString: values.languages)
        }
    }

    private static func countryCode(forTimeZone raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let locale = CountryLocaleTable.locale(forTimeZone: trimmed) else { return nil }
        return CountryLocaleTable.entries.first(where: { $0.value.timeZoneIdentifier == locale.timeZoneIdentifier })?.key
            ?? primaryCountryCode(fromLanguagesString: locale.languages.joined(separator: ","))
    }

    private static func primaryCountryCode(fromLanguagesString raw: String) -> String? {
        guard let first = raw.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }).first(where: { !$0.isEmpty }) else {
            return nil
        }
        let normalized = first.replacingOccurrences(of: "_", with: "-")
        let parts = normalized.split(separator: "-")
        for part in parts.dropFirst() {
            if part.count == 2 && part.allSatisfy(\.isLetter) {
                return part.uppercased()
            }
        }
        return nil
    }
}

/// 强风控注册体检弹窗：展示 7 项红黄绿明细、按需实测出口地理与一键修复。
struct StrictSignupAuditSheet: View {
    @ObservedObject var model: ManagerModel
    @ObservedObject var editor: ProfileEditorState
    let isNew: Bool

    @Environment(\.dismiss) private var dismiss
    @Environment(\.managerAppearancePalette) private var palette

    @State private var liveGeo: LiveExitGeoSnapshot?
    @State private var isProbingGeo = false
    @State private var probeMessage: String?
    @State private var probeTask: Task<Void, Never>?
    @State private var fixNotice: String?

    private var auditInput: StrictSignupPreflightAuditor.AuditInput {
        StrictSignupPreflightAuditor.AuditInput(
            values: editor.values,
            isNew: isNew,
            profileID: editor.original?.id,
            localNetworkSnapshot: model.localNetworkSnapshot,
            installedExtensions: model.extensions,
            engineBaseline: SafarierWebKitInfo.engineBaseline(),
            liveGeo: liveGeo
        )
    }

    private var report: StrictSignupPreflightAuditor.AuditReport {
        StrictSignupPreflightAuditor.audit(auditInput)
    }

    private var selectedSubscriptionNode: SubscriptionNode? {
        guard let subID = editor.values.subscriptionID,
              let name = editor.values.nodeName,
              let sub = model.subscription(subID) else { return nil }
        return sub.nodes.first { $0.name == name }
    }

    private var canProbeLiveGeo: Bool {
        switch editor.values.outboundKind {
        case .direct:
            guard editor.values.bypassSystemProxy else { return true }
            return LocalNetworkInterfaceResolver.evaluate(
                from: model.localNetworkSnapshot,
                pinned: editor.values.localNetworkInterface
            ).onlineService != nil
        case .proxy:
            return editor.values.proxyID.flatMap(model.proxy) != nil
        case .node:
            guard let node = selectedSubscriptionNode else { return false }
            return (try? node.validateForRuntime()) != nil
        case .custom:
            return false
        }
    }

    private var probeCapabilityHint: String? {
        switch editor.values.outboundKind {
        case .direct:
            guard editor.values.bypassSystemProxy else { return nil }
            if LocalNetworkInterfaceResolver.evaluate(
                from: model.localNetworkSnapshot,
                pinned: editor.values.localNetworkInterface
            ).onlineService == nil {
                return L10n.text("当前所选物理网卡未联网，暂时无法实测出口地理。")
            }
            return nil
        case .proxy:
            guard editor.values.proxyID.flatMap(model.proxy) != nil else {
                return L10n.text("请先选择一个独立代理后再实测出口地理。")
            }
            return nil
        case .node:
            guard let node = selectedSubscriptionNode else {
                return L10n.text("请先选择一个订阅节点后再实测出口地理。")
            }
            do {
                try node.validateForRuntime()
                return nil
            } catch {
                return DisplayText.describe(error)
            }
        case .custom:
            return L10n.text("高级 JSON 出站暂不支持体检内直测；建议将语言和时区设为「跟随出口」，启动时会自动探测对齐。")
        }
    }

    var body: some View {
        let currentReport = report
        VStack(spacing: 0) {
            headerSection(report: currentReport)
            Divider()
            geoProbeCard
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let fixNotice {
                        HStack(alignment: .center, spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(palette.positiveBadgeText)
                            Text(fixNotice)
                                .font(.caption)
                                .foregroundStyle(palette.positiveBadgeText)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 8).fill(palette.positiveBadgeBackground))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.positiveBadgeBorder, lineWidth: 1))
                    }
                    ForEach(currentReport.items) { item in
                        auditItemRow(item)
                    }
                }
                .padding(16)
            }
            Divider()
            footerSection(report: currentReport)
        }
        .frame(width: 560, height: 590)
        .onDisappear {
            probeTask?.cancel()
            probeTask = nil
        }
    }

    private func headerSection(report: StrictSignupPreflightAuditor.AuditReport) -> some View {
        let summaryStyle = badgeStyle(for: report.overallSeverity)
        return HStack(alignment: .center, spacing: 12) {
            Image(systemName: summarySymbol(for: report.overallSeverity))
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(summaryStyle.text)
                .frame(width: 38, height: 38)
                .background(RoundedRectangle(cornerRadius: 10).fill(summaryStyle.background))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(summaryStyle.border, lineWidth: 1))

            VStack(alignment: .leading, spacing: 3) {
                Text("强风控注册一致性体检")
                    .font(.headline)
                Text(summarySubtitle(for: report))
                    .font(.caption)
                    .foregroundStyle(palette.secondaryText)
            }
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                if report.criticalCount > 0 {
                    SemanticStatusBadge(title: L10n.text("%lld 项阻断", report.criticalCount), systemImage: "xmark.octagon.fill", tone: .danger)
                }
                if report.warningCount > 0 {
                    SemanticStatusBadge(title: L10n.text("%lld 项提醒", report.warningCount), systemImage: "exclamationmark.triangle.fill", tone: .warning)
                }
                if report.criticalCount == 0 && report.warningCount == 0 {
                    SemanticStatusBadge(title: L10n.text("全部通过"), systemImage: "checkmark.shield.fill", tone: .positive)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(palette.cardSecondaryBackground)
    }

    private var geoProbeCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("出口地理核验")
                        .font(.subheadline.weight(.semibold))
                    if let liveGeo {
                        let ipPart = liveGeo.exitIP.map { " · \($0)" } ?? ""
                        Text(L10n.text("实测国家：%@%@ · 推荐时区：%@ · 语言：%@", liveGeo.countryCode, ipPart, liveGeo.timeZoneIdentifier, liveGeo.languages.joined(separator: ", ")))
                            .font(.caption)
                            .foregroundStyle(palette.positiveBadgeText)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if let probeMessage {
                        Text(probeMessage)
                            .font(.caption)
                            .foregroundStyle(palette.warningBadgeText)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if let hint = probeCapabilityHint {
                        Text(hint)
                            .font(.caption)
                            .foregroundStyle(palette.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text("按需通过当前物理网卡、独立代理（含两跳）或订阅节点实测真实出口国家与时区，验证是否与浏览器语言、时区一致。")
                            .font(.caption)
                            .foregroundStyle(palette.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                Button {
                    startLiveGeoProbe()
                } label: {
                    HStack(spacing: 5) {
                        if isProbingGeo {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "globe.badge.chevron.backward")
                        }
                        Text(isProbingGeo ? L10n.text("探测中…") : L10n.text("实测出口地理"))
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isProbingGeo || !canProbeLiveGeo)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(palette.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(palette.borderColor, lineWidth: 1))
    }

    private func auditItemRow(_ item: StrictSignupPreflightAuditor.CheckItem) -> some View {
        let style = badgeStyle(for: item.severity)
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: itemSymbol(for: item.severity))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(style.text)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(item.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.primaryText)
                    Spacer(minLength: 4)
                    Text(severityLabel(for: item.severity))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(style.text)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(style.background))
                        .overlay(Capsule().strokeBorder(style.border, lineWidth: 1))
                }
                Text(item.detail)
                    .font(.caption)
                    .foregroundStyle(palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(palette.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(item.severity == .critical ? palette.dangerBadgeStroke : palette.borderColor, lineWidth: 1))
    }

    private func footerSection(report: StrictSignupPreflightAuditor.AuditReport) -> some View {
        HStack(spacing: 10) {
            if report.hasAutoFixableIssues {
                Button {
                    let changed = StrictSignupPreflightAuditor.applyAutoFixes(to: &editor.values, input: auditInput)
                    if editor.values.spi.contains(.disableWebRTC) {
                        editor.userToggledWebRTC = true
                    }
                    if changed {
                        fixNotice = L10n.text("已自动修复全部可自动调整的配置项，关闭本弹窗后点击创建或保存即可生效。")
                    }
                } label: {
                    Label("一键修复可修项", systemImage: "wand.and.stars")
                }
                .buttonStyle(.borderedProminent)
            }
            Spacer(minLength: 0)
            Button("完成") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(14)
        .background(palette.cardSecondaryBackground)
    }

    private func startLiveGeoProbe() {
        probeTask?.cancel()
        liveGeo = nil
        probeMessage = nil
        fixNotice = nil
        isProbingGeo = true

        let values = editor.values
        let snapshot = model.localNetworkSnapshot

        if values.outboundKind == .direct && values.bypassSystemProxy {
            guard let service = LocalNetworkInterfaceResolver.evaluate(
                from: snapshot,
                pinned: values.localNetworkInterface
            ).onlineService else {
                isProbingGeo = false
                probeMessage = L10n.text("当前未找到在线物理网卡，无法实测出口地理。")
                return
            }
            let preferOverseas = LocalNetworkInterfaceResolver.shouldPreferOverseasFallbackDNS(
                languages: values.languageSource == .custom
                    ? values.languages.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    : [],
                timeZoneIdentifier: values.timeZoneSource == .custom ? values.timeZone : nil
            )
            probeTask = Task {
                let result = await CooperativePoolOffloader.run(
                    on: CooperativePoolOffloader.userInitiatedQueue
                ) { isCancelled in
                    LocalNetworkExitIPProber.probeGeo(
                        for: service,
                        preferOverseasFallback: preferOverseas,
                        isCancelled: isCancelled
                    )
                }
                guard !Task.isCancelled else { return }
                isProbingGeo = false
                if let result {
                    liveGeo = LiveExitGeoSnapshot(
                        exitIP: result.exitIP,
                        countryCode: result.countryCode,
                        languages: result.languages,
                        timeZoneIdentifier: result.timeZoneIdentifier,
                        sourceLabel: result.sourceHost
                    )
                } else {
                    probeMessage = L10n.text("经网卡 %@ 探测出口地理失败，请确认网络畅通后重试。", service.interfaceName)
                }
            }
            return
        }

        if values.outboundKind == .direct && !values.bypassSystemProxy {
            probeTask = Task {
                let result = await CooperativePoolOffloader.run(
                    on: CooperativePoolOffloader.userInitiatedQueue
                ) { isCancelled -> ProxyGeoResult? in
                    guard !isCancelled() else { return nil }
                    return ProxyGeoResolver.resolveSystemDirect(timeout: 5, isCancelled: isCancelled)
                }
                guard !Task.isCancelled else { return }
                isProbingGeo = false
                if let result {
                    liveGeo = LiveExitGeoSnapshot(
                        exitIP: nil,
                        countryCode: result.countryCode,
                        languages: result.languages,
                        timeZoneIdentifier: result.timeZoneIdentifier,
                        sourceLabel: L10n.text("直连")
                    )
                } else {
                    probeMessage = L10n.text("经网卡 %@ 探测出口地理失败，请确认网络畅通后重试。", L10n.text("直连"))
                }
            }
            return
        }

        if values.outboundKind == .proxy, let proxy = values.proxyID.flatMap(model.proxy) {
            if proxy.upstream == nil {
                // 单跳独立代理：遵循宿主机 VPN 策略；需绕过活跃 TUN 时走临时沙盒 sing-box 绑定物理网卡，无物理网卡时 Fail-Closed。
                let credentials = model.credentials
                let policy = model.hostVPNPolicy
                let snapshotProvider = model.localNetworkSnapshotProvider
                probeTask = Task {
                    let outcome: Result<ProxyGeoResult?, Error> = await CooperativePoolOffloader.run(
                        on: CooperativePoolOffloader.userInitiatedQueue
                    ) { isCancelled in
                        do {
                            guard !isCancelled() else { return .success(nil) }
                            let plan = try HostVPNUnderlayPlanner.plan(
                                forSingleHopProxy: proxy,
                                policy: policy,
                                snapshotProvider: snapshotProvider
                            )
                            guard !isCancelled() else { return .success(nil) }
                            // 无认证代理绝不触碰 macOS 钥匙串，避免 ad-hoc 构建弹窗。
                            let password: String?
                            if proxy.username?.isEmpty == false {
                                password = try credentials.password(forKey: proxy.credentialKey)
                                if password == nil { throw ProxyConnectionError.missingPassword }
                            } else {
                                password = nil
                            }
                            guard !isCancelled() else { return .success(nil) }
                            if let underlay = plan.underlay {
                                let dir = FileManager.default.temporaryDirectory
                                    .appendingPathComponent("safarier-audit-single-geo-\(UUID().uuidString)", isDirectory: true)
                                try FileManager.default.createDirectory(
                                    at: dir,
                                    withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700]
                                )
                                let manager = SingboxProcessManager(stateDirectory: dir)
                                let probeID = UUID()
                                defer {
                                    try? manager.stop(profileID: probeID)
                                    manager.stopAll()
                                    try? FileManager.default.removeItem(at: dir)
                                }
                                guard !isCancelled() else { return .success(nil) }
                                try manager.start(profileID: probeID, proxy: proxy, password: password, underlay: underlay)
                                let localPort = try manager.waitUntilReady(profileID: probeID, isCancelled: isCancelled)
                                let localProxy = ProxySettings(name: proxy.name, kind: .socks5, host: "127.0.0.1", port: localPort)
                                return .success(ProxyGeoResolver.resolve(
                                    proxy: localProxy,
                                    password: nil,
                                    nodeHint: nil,
                                    timeout: 6,
                                    isCancelled: isCancelled
                                ))
                            } else {
                                return .success(ProxyGeoResolver.resolve(
                                    proxy: proxy,
                                    password: password,
                                    nodeHint: nil,
                                    timeout: 5,
                                    isCancelled: isCancelled
                                ))
                            }
                        } catch {
                            return .failure(error)
                        }
                    }
                    guard !Task.isCancelled else { return }
                    isProbingGeo = false
                    switch outcome {
                    case .success(let result?):
                        // 仅采信真实经代理联网查到的 .lookup 结果，绝不把离线代理回退的 .nameHint 名称猜测当成实测通过。
                        if case .lookup = result.source {
                            liveGeo = LiveExitGeoSnapshot(
                                exitIP: nil,
                                countryCode: result.countryCode,
                                languages: result.languages,
                                timeZoneIdentifier: result.timeZoneIdentifier,
                                sourceLabel: proxy.name
                            )
                        } else {
                            probeMessage = L10n.text("经代理「%@」探测出口地理失败，请先确认代理连通性。", proxy.name)
                        }
                    case .success(nil):
                        probeMessage = L10n.text("经代理「%@」探测出口地理失败，请先确认代理连通性。", proxy.name)
                    case .failure(let error):
                        probeMessage = DisplayText.describe(error)
                    }
                }
                return
            }

            // 两跳独立代理：经临时沙盒 sing-box 实测真实出口国家与时区，结束后立即销毁。
            let workspace = model.workspace
            let credentials = model.credentials
            let policy = model.hostVPNPolicy
            let snapshotProvider = model.localNetworkSnapshotProvider
            probeTask = Task {
                let outcome: Result<ProxyGeoResult?, Error> = await CooperativePoolOffloader.run(
                    on: CooperativePoolOffloader.userInitiatedQueue
                ) { isCancelled in
                    do {
                        guard !isCancelled(),
                              let chain = try ProxyChainBuilder.resolve(proxy, in: workspace, credentials: credentials) else {
                            return .success(nil)
                        }
                        let plan = try HostVPNUnderlayPlanner.plan(
                            forChain: chain,
                            policy: policy,
                            snapshotProvider: snapshotProvider
                        )
                        let dir = FileManager.default.temporaryDirectory
                            .appendingPathComponent("safarier-audit-geo-\(UUID().uuidString)", isDirectory: true)
                        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                        let manager = SingboxProcessManager(stateDirectory: dir)
                        let probeID = UUID()
                        defer {
                            try? manager.stop(profileID: probeID)
                            manager.stopAll()
                            try? FileManager.default.removeItem(at: dir)
                        }
                        guard !isCancelled() else { return .success(nil) }
                        try manager.start(
                            profileID: probeID,
                            chain: chain,
                            underlay: plan.underlay,
                            isCancelled: isCancelled
                        )
                        let localPort = try manager.waitUntilReady(profileID: probeID, isCancelled: isCancelled)
                        let localProxy = ProxySettings(name: proxy.name, kind: .socks5, host: "127.0.0.1", port: localPort)
                        return .success(ProxyGeoResolver.resolve(
                            proxy: localProxy,
                            password: nil,
                            nodeHint: nil,
                            timeout: 6,
                            isCancelled: isCancelled
                        ))
                    } catch {
                        return .failure(error)
                    }
                }
                guard !Task.isCancelled else { return }
                isProbingGeo = false
                switch outcome {
                case .success(let result?):
                    if case .lookup = result.source {
                        liveGeo = LiveExitGeoSnapshot(
                            exitIP: nil,
                            countryCode: result.countryCode,
                            languages: result.languages,
                            timeZoneIdentifier: result.timeZoneIdentifier,
                            sourceLabel: proxy.name
                        )
                    } else {
                        probeMessage = L10n.text("经两跳代理「%@」探测出口地理失败，请先确认链路连通性。", proxy.name)
                    }
                case .success(nil):
                    probeMessage = L10n.text("经两跳代理「%@」探测出口地理失败，请先确认链路连通性。", proxy.name)
                case .failure(let error):
                    probeMessage = DisplayText.describe(error)
                }
            }
            return
        }

        if values.outboundKind == .node, let node = selectedSubscriptionNode {
            let policy = model.hostVPNPolicy
            let snapshotProvider = model.localNetworkSnapshotProvider
            probeTask = Task {
                let outcome: Result<ProxyGeoResult?, Error> = await CooperativePoolOffloader.run(
                    on: CooperativePoolOffloader.userInitiatedQueue
                ) { isCancelled in
                    do {
                        guard !isCancelled() else { return .success(nil) }
                        try node.validateForRuntime()
                        let plan = try HostVPNUnderlayPlanner.plan(
                            forNode: node,
                            policy: policy,
                            snapshotProvider: snapshotProvider
                        )
                        let dir = FileManager.default.temporaryDirectory
                            .appendingPathComponent("safarier-audit-node-geo-\(UUID().uuidString)", isDirectory: true)
                        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                        let manager = SingboxProcessManager(stateDirectory: dir)
                        let probeID = UUID()
                        defer {
                            try? manager.stop(profileID: probeID)
                            manager.stopAll()
                            try? FileManager.default.removeItem(at: dir)
                        }
                        guard !isCancelled() else { return .success(nil) }
                        try manager.start(profileID: probeID, node: node, underlay: plan.underlay)
                        let localPort = try manager.waitUntilReady(profileID: probeID, isCancelled: isCancelled)
                        let localProxy = ProxySettings(name: node.name, kind: .socks5, host: "127.0.0.1", port: localPort)
                        return .success(ProxyGeoResolver.resolve(
                            proxy: localProxy,
                            password: nil,
                            nodeHint: nil,
                            timeout: 6,
                            isCancelled: isCancelled
                        ))
                    } catch {
                        return .failure(error)
                    }
                }
                guard !Task.isCancelled else { return }
                isProbingGeo = false
                switch outcome {
                case .success(let result?):
                    if case .lookup = result.source {
                        liveGeo = LiveExitGeoSnapshot(
                            exitIP: nil,
                            countryCode: result.countryCode,
                            languages: result.languages,
                            timeZoneIdentifier: result.timeZoneIdentifier,
                            sourceLabel: node.name
                        )
                    } else {
                        probeMessage = L10n.text("经节点「%@」探测出口地理失败，请先确认节点连通性。", node.name)
                    }
                case .success(nil):
                    probeMessage = L10n.text("经节点「%@」探测出口地理失败，请先确认节点连通性。", node.name)
                case .failure(let error):
                    probeMessage = DisplayText.describe(error)
                }
            }
            return
        }

        isProbingGeo = false
    }

    private func badgeStyle(for severity: StrictSignupPreflightAuditor.Severity) -> (text: Color, background: Color, border: Color) {
        switch severity {
        case .pass:
            return (palette.positiveBadgeText, palette.positiveBadgeBackground, palette.positiveBadgeBorder)
        case .warning:
            return (palette.warningBadgeText, palette.warningBadgeBackground, palette.warningBadgeBorder)
        case .critical:
            return (palette.dangerBadgeText, palette.dangerBadgeFill, palette.dangerBadgeStroke)
        }
    }

    private func summarySymbol(for severity: StrictSignupPreflightAuditor.Severity) -> String {
        switch severity {
        case .pass: return "checkmark.shield.fill"
        case .warning: return "exclamationmark.shield.fill"
        case .critical: return "xmark.shield.fill"
        }
    }

    private func itemSymbol(for severity: StrictSignupPreflightAuditor.Severity) -> String {
        switch severity {
        case .pass: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .critical: return "xmark.octagon.fill"
        }
    }

    private func severityLabel(for severity: StrictSignupPreflightAuditor.Severity) -> String {
        switch severity {
        case .pass: return L10n.text("通过")
        case .warning: return L10n.text("提醒")
        case .critical: return L10n.text("风险")
        }
    }

    private func summarySubtitle(for report: StrictSignupPreflightAuditor.AuditReport) -> String {
        if report.criticalCount > 0 {
            return L10n.text("发现 %lld 项高风险冲突，注册或绑卡前建议先修复。", report.criticalCount)
        }
        if report.warningCount > 0 {
            return L10n.text("核心风控项已通过，另有 %lld 项可进一步优化。", report.warningCount)
        }
        return L10n.text("已满足甲骨文云注册与 3DS 支付强风控基线。")
    }
}
