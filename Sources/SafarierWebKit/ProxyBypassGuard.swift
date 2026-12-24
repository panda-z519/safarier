import AppKit
import SafarierCore
import WebKit

/// 代理环境下关闭会绕过 `WKWebsiteDataStore.proxyConfigurations` 直连或本机解析的 WebKit 特性。
///
/// 普通页面加载、媒体、Worker 与套接字均走环境代理；以下三类能力可能独立建连或触发本机查询，
/// 因此在所有启用代理的环境（含本地物理网卡直连 sing-box 入口、TUN 防套娃与两跳链）中强制关闭，
/// 不受单独隐私开关影响：
/// - WebTransport：可能直接通过 QUIC 建连，绕过代理或代理故障时的 Fail-Closed 保护。
/// - `<link rel="dns-prefetch">`：可能在本机直接触发 DNS 解析。
/// - Private Click Measurement：点击带归因属性链接时可能绕过代理直连目标站点。
@MainActor
public struct ProxyBypassGuard {
    /// 动态引擎能力与偏好开关符号表，全部经 `SFRSymbolDecoder` 运行时解码。
    public struct Symbols: Sendable {
        public var featuresGetter = SPIPrivacyAdapter.Symbols.webKit.featuresGetter
        public var featureKeyGetter = SPIPrivacyAdapter.Symbols.webKit.featureKeyGetter
        public var featureSetter = SPIPrivacyAdapter.Symbols.webKit.featureSetter
        public var featureGetter = SPIPrivacyAdapter.Symbols.webKit.featureGetter
        /// 按能力键关闭的引擎特性列表及报告展示名；本机引擎不存在对应键时视为无绕过通道。
        public var features: [(key: String, label: String)] = [
            (
                SFRSymbolDecoder.decode([
                    0x0D, 0x3F, 0x38, 0x0E, 0x28, 0x3B, 0x34, 0x29, 0x2A, 0x35,
                    0x28, 0x2E, 0x1F, 0x34, 0x3B, 0x38, 0x36, 0x3F, 0x3E,
                ]),
                "WebTransport"
            ),
            (
                SFRSymbolDecoder.decode([
                    0x16, 0x33, 0x34, 0x31, 0x1E, 0x14, 0x09, 0x0A, 0x28, 0x3F,
                    0x3C, 0x3F, 0x2E, 0x39, 0x32, 0x1F, 0x34, 0x3B, 0x38, 0x36,
                    0x3F, 0x3E,
                ]),
                "DNS prefetch"
            ),
        ]
        /// 私密点击归因偏好开关（macOS 12 起默认开启，需在代理环境下显式关闭并回读确认）。
        public var clickMeasurementGetter = SFRSymbolDecoder.decode([
            0x05, 0x2A, 0x28, 0x33, 0x2C, 0x3B, 0x2E, 0x3F, 0x19, 0x36, 0x33,
            0x39, 0x31, 0x17, 0x3F, 0x3B, 0x29, 0x2F, 0x28, 0x3F, 0x37, 0x3F,
            0x34, 0x2E, 0x1F, 0x34, 0x3B, 0x38, 0x36, 0x3F, 0x3E,
        ])
        public var clickMeasurementSetter = SFRSymbolDecoder.decode([
            0x05, 0x29, 0x3F, 0x2E, 0x0A, 0x28, 0x33, 0x2C, 0x3B, 0x2E, 0x3F,
            0x19, 0x36, 0x33, 0x39, 0x31, 0x17, 0x3F, 0x3B, 0x29, 0x2F, 0x28,
            0x3F, 0x37, 0x3F, 0x34, 0x2E, 0x1F, 0x34, 0x3B, 0x38, 0x36, 0x3F,
            0x3E, 0x60,
        ])

        public init() {}

        public static let webKit = Symbols()
    }

    private enum Outcome {
        /// 写入关闭且回读一致。
        case closed
        /// 本机引擎未暴露该能力，无绕过风险。
        case absent
        /// 未能确认关闭，附原因。
        case open(String)
    }

    let symbols: Symbols
    private let preferences: @MainActor (WKWebViewConfiguration) -> NSObject

    public init(symbols: Symbols = .webKit) {
        self.init(symbols: symbols, preferences: { $0.preferences })
    }

    /// 供单元测试替换目标偏好对象。
    init(symbols: Symbols, preferences: @escaping @MainActor (WKWebViewConfiguration) -> NSObject) {
        self.symbols = symbols
        self.preferences = preferences
    }

    /// 应用于环境主配置、弹窗配置以及扩展后台/弹窗配置，关闭所有可能绕过代理的引擎特性。
    @discardableResult
    public func apply(to configuration: WKWebViewConfiguration) -> CapabilityState {
        let target = preferences(configuration)
        var outcomes: [(label: String, outcome: Outcome)] = [
            ("Private Click Measurement", turnOffClickMeasurement(target))
        ]
        let all = featureList(of: target)
        for feature in symbols.features {
            // 无法读取特性列表时无法确认该特性是否已关，按 Fail-Closed 记为未关闭。
            let outcome = all.map { turnOff(feature.key, in: $0, on: target) }
                ?? .open(L10n.text("特性列表不可用"))
            outcomes.append((feature.label, outcome))
        }

        var closed: [String] = []
        var absent: [String] = []
        var open: [String] = []
        for item in outcomes {
            switch item.outcome {
            case .closed:
                closed.append(item.label)
            case .absent:
                absent.append(item.label)
            case .open(let reason):
                open.append("\(item.label) (\(reason))")
            }
        }

        let separator = L10n.text("、")
        guard open.isEmpty else {
            return .degraded(L10n.text("这些功能会绕过代理，但没能关掉：%@", open.joined(separator: separator)))
        }
        var notes: [String] = []
        if !closed.isEmpty {
            notes.append(L10n.text("已关闭会绕过代理的功能：%@", closed.joined(separator: separator)))
        }
        if !absent.isEmpty {
            notes.append(L10n.text("本机引擎没有：%@", absent.joined(separator: separator)))
        }
        return .active(notes.joined(separator: L10n.text("；")))
    }

    private func featureList(of target: NSObject) -> [NSObject]? {
        guard let cls = (type(of: target) as AnyObject) as? NSObject,
              case .success(let value?) = SPIRuntimeBridge.getObject(symbols.featuresGetter, on: cls),
              let list = value as? [NSObject], !list.isEmpty else {
            return nil
        }
        return list
    }

    private func turnOff(_ key: String, in list: [NSObject], on target: NSObject) -> Outcome {
        let feature = list.first { item in
            guard case .success(let value?) = SPIRuntimeBridge.getObject(symbols.featureKeyGetter, on: item) else {
                return false
            }
            return value as? String == key
        }
        guard let feature else { return .absent }
        if case .failure(let failure) = SPIRuntimeBridge.setBool(false, symbols.featureSetter, with: feature, on: target) {
            return .open(String(describing: failure))
        }
        return Self.outcome(ofReading: SPIRuntimeBridge.getBool(symbols.featureGetter, with: feature, on: target))
    }

    private func turnOffClickMeasurement(_ target: NSObject) -> Outcome {
        if case .failure(let failure) = SPIRuntimeBridge.setBool(false, symbols.clickMeasurementSetter, on: target) {
            return .open(String(describing: failure))
        }
        return Self.outcome(ofReading: SPIRuntimeBridge.getBool(symbols.clickMeasurementGetter, on: target))
    }

    private static func outcome(ofReading result: Result<Bool, SPICallFailure>) -> Outcome {
        switch result {
        case .success(false):
            return .closed
        case .success(true):
            return .open(L10n.text("写入关闭后回读仍为开启"))
        case .failure(let failure):
            return .open(String(describing: failure))
        }
    }

    /// 判断当前 WebView 所在环境是否绑定了代理（含单跳代理、本地物理网卡直连/两跳链 sing-box 入口）。
    public static func isProxied(_ webView: WKWebView) -> Bool {
        !webView.configuration.websiteDataStore.proxyConfigurations.isEmpty
    }

    /// 构造系统分享菜单条目：若当前 WebView 走了代理，返回携带静态标题的预览代理对象，
    /// 避免 macOS 为裸 URL 脱离环境代理后台抓取网页预览导致 IP/DNS 泄漏。
    public static func shareItem(for url: URL, title: String?, in webView: WKWebView) -> Any {
        guard isProxied(webView) else { return url }
        let displayTitle = title.flatMap { $0.isEmpty ? nil : $0 } ?? url.host ?? url.absoluteString
        return NSPreviewRepresentingActivityItem(item: url, title: displayTitle, image: nil, icon: nil)
    }

    /// 将附加配置（如扩展后台/弹窗配置）的 `ProxyBypassGuard` 应用结果合并入环境能力报告的 `.proxyBypassGuard`。
    /// 任一方未达到 `.active` 时保留非放行状态，确保 `reasonNotToStart` 不会掩盖扩展侧的旁路风险。
    public static func merge(
        _ incoming: CapabilityState,
        into report: inout PrivacyCapabilityReport,
        label: String = "extension"
    ) {
        let existing = report[.proxyBypassGuard]
        switch (existing, incoming) {
        case (.notRequested, _):
            report.set(incoming, for: .proxyBypassGuard)
        case (_, .notRequested):
            break
        case (.active(let lhs), .active(let rhs)):
            if lhs == rhs || rhs.isEmpty {
                report.set(.active(lhs), for: .proxyBypassGuard)
            } else {
                report.set(.active("\(lhs); \(label): \(rhs)"), for: .proxyBypassGuard)
            }
        case (.active, .degraded(let reason)):
            report.set(.degraded("\(label): \(reason)"), for: .proxyBypassGuard)
        case (.active, .unavailable(let reason)):
            report.set(.unavailable("\(label): \(reason)"), for: .proxyBypassGuard)
        case (.active, .unverified(let reason)):
            report.set(.unverified("\(label): \(reason)"), for: .proxyBypassGuard)
        case (.degraded, .active), (.unavailable, .active), (.unverified, .active):
            break
        case (.degraded(let lhs), let other):
            report.set(.degraded("\(lhs); \(label): \(other.summary)"), for: .proxyBypassGuard)
        case (.unavailable(let lhs), let other):
            report.set(.unavailable("\(lhs); \(label): \(other.summary)"), for: .proxyBypassGuard)
        case (.unverified(let lhs), let other):
            report.set(.unverified("\(lhs); \(label): \(other.summary)"), for: .proxyBypassGuard)
        }
    }

    /// 判定代理环境是否因存在未关闭的旁路泄漏通道而应 Fail-Closed 拒绝启动。
    /// 代理环境下 `.proxyBypassGuard` 必须显式为 `.active`（拒绝 `.notRequested` 等任何未生效状态误放行）；
    /// WebRTC 仅在环境要求关闭时纳入检查，用户主动保留开启（`.notRequested`）不阻断。
    public static func reasonNotToStart(_ report: PrivacyCapabilityReport) -> String? {
        guard report[.proxy].name == "active" else { return nil }
        switch report[.proxyBypassGuard] {
        case .active:
            break
        case .notRequested, .degraded, .unverified, .unavailable:
            return "\(PrivacyFeature.proxyBypassGuard.rawValue): \(report[.proxyBypassGuard].summary)"
        }
        switch report[.webRTCDisabled] {
        case .active, .notRequested:
            return nil
        case .degraded, .unverified, .unavailable:
            return "\(PrivacyFeature.webRTCDisabled.rawValue): \(report[.webRTCDisabled].summary)"
        }
    }
}
