import AppKit
import WebKit
import XCTest
import SafarierCore
@testable import SafarierWebKit

@MainActor
final class ProxyBypassGuardTests: XCTestCase {
    /// 模拟引擎特性列表中的单个条目。
    private final class Feature: NSObject {
        @objc(safarierMockFeatureKey) let key: String
        init(_ key: String) { self.key = key }
    }

    private final class Preferences: NSObject {
        nonisolated(unsafe) static let list = [Feature("unrelated"), Feature("transport"), Feature("prefetch")]
        var on: Set<String> = ["unrelated", "transport", "prefetch", "measurement"]
        var ignored: Set<String> = []

        private func set(_ key: String, _ enabled: Bool) {
            guard !ignored.contains(key) else { return }
            if enabled { on.insert(key) } else { on.remove(key) }
        }

        @objc(safarierMockFeatureList) static func features() -> NSArray { list as NSArray }
        @objc(safarierMockFeatureEnabled:) func isEnabled(_ feature: NSObject) -> Bool {
            on.contains((feature as? Feature)?.key ?? "")
        }
        @objc(setSafarierMockEnabled:feature:) func setEnabled(_ enabled: Bool, feature: NSObject) {
            set((feature as? Feature)?.key ?? "", enabled)
        }
        @objc(safarierMockMeasurement) func isMeasuring() -> Bool { on.contains("measurement") }
        @objc(setSafarierMockMeasurement:) func setMeasuring(_ enabled: Bool) { set("measurement", enabled) }
    }

    private var symbols: ProxyBypassGuard.Symbols {
        var symbols = ProxyBypassGuard.Symbols.webKit
        symbols.featuresGetter = "safarierMockFeatureList"
        symbols.featureKeyGetter = "safarierMockFeatureKey"
        symbols.featureGetter = "safarierMockFeatureEnabled:"
        symbols.featureSetter = "setSafarierMockEnabled:feature:"
        symbols.features = [("transport", "WebTransport"), ("prefetch", "DNS prefetch")]
        symbols.clickMeasurementGetter = "safarierMockMeasurement"
        symbols.clickMeasurementSetter = "setSafarierMockMeasurement:"
        return symbols
    }

    private func apply(_ preferences: NSObject, symbols: ProxyBypassGuard.Symbols? = nil) -> CapabilityState {
        ProxyBypassGuard(symbols: symbols ?? self.symbols, preferences: { _ in preferences }).apply(to: WKWebViewConfiguration())
    }

    func testTurnsOffOnlyTheBypassingFeatures() {
        let preferences = Preferences()
        let state = apply(preferences)
        guard case .active = state else { return XCTFail(state.summary) }
        XCTAssertEqual(preferences.on, ["unrelated"])
    }

    func testIgnoredWriteIsReportedAsOpen() {
        for (key, label) in [
            ("transport", "WebTransport"),
            ("prefetch", "DNS prefetch"),
            ("measurement", "Private Click Measurement"),
        ] {
            let preferences = Preferences()
            preferences.ignored = [key]
            guard case .degraded(let text) = apply(preferences) else {
                XCTFail("\(label)：忽略写入后回读仍开启时必须降级报错")
                continue
            }
            XCTAssertTrue(text.contains(label), text)
        }
    }

    /// 本机缺少某特性时无绕过通道，视为可放行；但若特性列表本身不可读则按 Fail-Closed 降级。
    func testMissingFeatureIsFineButMissingListIsNot() {
        var absent = symbols
        absent.features = [("not-in-the-list", "WebTransport")]
        guard case .active(let text) = apply(Preferences(), symbols: absent) else { return XCTFail() }
        XCTAssertTrue(text.contains("WebTransport"), text)

        var unreadable = symbols
        unreadable.featuresGetter = "safarierNoSuchFeatureList"
        guard case .degraded = apply(Preferences(), symbols: unreadable) else { return XCTFail() }

        var unmeasured = symbols
        unmeasured.clickMeasurementSetter = "safarierNoSuchSetter:"
        guard case .degraded = apply(Preferences(), symbols: unmeasured) else { return XCTFail() }
    }

    func testRealEngineIsClosedInProxiedEnvironmentsAndExtensionsOnly() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("proxy-bypass-guard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let workspace = SafarierWorkspace(root: root)
        let proxy = ProxySettings(name: "x", kind: .socks5, host: "127.0.0.1", port: 20001)
        let factory = WebViewConfigurationFactory(
            credentials: InMemoryCredentialStore(),
            safariApplicationName: nil,
            extensionWorkspace: workspace
        )
        let measurement = ProxyBypassGuard.Symbols.webKit.clickMeasurementGetter

        let proxied = try factory.make(
            profile: Profile(name: "p", mode: .ephemeral, proxyID: proxy.id),
            proxy: proxy,
            processLanguages: []
        )
        guard case .active = proxied.report[.proxyBypassGuard] else {
            return XCTFail(proxied.report[.proxyBypassGuard].summary)
        }
        XCTAssertFalse(try SPIRuntimeBridge.getBool(measurement, on: proxied.configuration.preferences).get())

        let popup = WKWebViewConfiguration()
        guard case .active = proxied.preparePopup(popup)[.proxyBypassGuard] else {
            return XCTFail("弹窗配置同样必须关闭绕过代理的特性")
        }
        XCTAssertFalse(try SPIRuntimeBridge.getBool(measurement, on: popup.preferences).get())

        if #available(macOS 15.4, *) {
            let extConfig = try XCTUnwrap(proxied.configuration.webExtensionController?.configuration.webViewConfiguration)
            XCTAssertFalse(
                try SPIRuntimeBridge.getBool(measurement, on: extConfig.preferences).get(),
                "扩展后台与弹窗的 WebView 配置同样必须应用 ProxyBypassGuard"
            )
        }

        let direct = try factory.make(
            profile: Profile(name: "d", mode: .ephemeral),
            proxy: nil,
            processLanguages: []
        )
        XCTAssertEqual(direct.report[.proxyBypassGuard], .notRequested)
        XCTAssertTrue(try SPIRuntimeBridge.getBool(measurement, on: direct.configuration.preferences).get())
    }

    func testShareItemWrapsURLInProxiedWebViewOnly() throws {
        let proxy = ProxySettings(name: "socks", kind: .socks5, host: "127.0.0.1", port: 20002)
        let factory = WebViewConfigurationFactory(credentials: InMemoryCredentialStore(), safariApplicationName: nil)
        let url = try XCTUnwrap(URL(string: "https://example.com/article"))

        let proxiedOutput = try factory.make(
            profile: Profile(name: "proxied-share", mode: .ephemeral, proxyID: proxy.id),
            proxy: proxy,
            processLanguages: []
        )
        let proxiedWebView = WKWebView(frame: .zero, configuration: proxiedOutput.configuration)
        XCTAssertTrue(ProxyBypassGuard.isProxied(proxiedWebView))
        let proxiedItem = ProxyBypassGuard.shareItem(for: url, title: "Example Article", in: proxiedWebView)
        XCTAssertTrue(proxiedItem is NSPreviewRepresentingActivityItem)

        let fallbackTitleItem = ProxyBypassGuard.shareItem(for: url, title: "", in: proxiedWebView)
        XCTAssertTrue(fallbackTitleItem is NSPreviewRepresentingActivityItem)

        let directOutput = try factory.make(
            profile: Profile(name: "direct-share", mode: .ephemeral),
            proxy: nil,
            processLanguages: []
        )
        let directWebView = WKWebView(frame: .zero, configuration: directOutput.configuration)
        XCTAssertFalse(ProxyBypassGuard.isProxied(directWebView))
        let directItem = ProxyBypassGuard.shareItem(for: url, title: "Example Article", in: directWebView)
        XCTAssertEqual(directItem as? URL, url)
    }

    // MARK: - Fail closed

    func testProxiedEnvironmentDoesNotStartWithAnOpenBypass() {
        var report = PrivacyCapabilityReport()
        report.set(.active("socks5 127.0.0.1:1"), for: .proxy)
        report.set(.active("closed"), for: .proxyBypassGuard)
        report.set(.active("off"), for: .webRTCDisabled)
        XCTAssertNil(ProxyBypassGuard.reasonNotToStart(report))

        for state in [CapabilityState.degraded("x"), .unavailable("x"), .unverified("x")] {
            for feature in [PrivacyFeature.proxyBypassGuard, .webRTCDisabled] {
                var open = report
                open.set(state, for: feature)
                XCTAssertNotNil(ProxyBypassGuard.reasonNotToStart(open), "\(feature) \(state)")
            }
        }

        // 代理环境下 .proxyBypassGuard 为 .notRequested（例如某配置路径遗漏应用旁路防护）必须 Fail-Closed 拦截。
        var unguarded = report
        unguarded.set(.notRequested, for: .proxyBypassGuard)
        XCTAssertNotNil(
            ProxyBypassGuard.reasonNotToStart(unguarded),
            "代理环境下 proxyBypassGuard 为 .notRequested 时严禁误放行"
        )

        var chosen = report
        chosen.set(.notRequested, for: .webRTCDisabled)
        XCTAssertNil(ProxyBypassGuard.reasonNotToStart(chosen), "用户主动保留 WebRTC 时不应阻断启动")

        var direct = PrivacyCapabilityReport()
        direct.set(.notRequested, for: .proxy)
        direct.set(.unavailable("x"), for: .webRTCDisabled)
        XCTAssertNil(ProxyBypassGuard.reasonNotToStart(direct), "直连无代理环境无需阻断")
    }

    func testMergeCombinesExtensionBypassGuardOutcomeIntoReport() {
        var report = PrivacyCapabilityReport()
        report.set(.active("socks5 127.0.0.1:1"), for: .proxy)
        report.set(.active("main closed"), for: .proxyBypassGuard)
        report.set(.active("off"), for: .webRTCDisabled)

        // 主配置与扩展配置均为 .active 时合并后仍放行
        ProxyBypassGuard.merge(.active("ext closed"), into: &report)
        guard case .active(let activeSummary) = report[.proxyBypassGuard] else {
            return XCTFail("双方均为 active 时应保持 active，实际：\(report[.proxyBypassGuard])")
        }
        XCTAssertTrue(activeSummary.contains("main closed"))
        XCTAssertTrue(activeSummary.contains("ext closed"))
        XCTAssertNil(ProxyBypassGuard.reasonNotToStart(report))

        // 扩展配置旁路防护降级时，合并结果必须覆盖为 .degraded 并被 reasonNotToStart 阻断
        ProxyBypassGuard.merge(.degraded("ext bypass open"), into: &report)
        guard case .degraded(let degradedSummary) = report[.proxyBypassGuard] else {
            return XCTFail("扩展侧失败时必须降级 report[.proxyBypassGuard]，实际：\(report[.proxyBypassGuard])")
        }
        XCTAssertTrue(degradedSummary.contains("ext bypass open"))
        XCTAssertNotNil(ProxyBypassGuard.reasonNotToStart(report))

        // 已有失败态后即使再合并 .active 也不得掩盖已有失败
        ProxyBypassGuard.merge(.active("later ok"), into: &report)
        XCTAssertEqual(report[.proxyBypassGuard].name, "degraded")

        // 初始 .notRequested 合并失败态时应采用新失败态
        var fresh = PrivacyCapabilityReport()
        fresh.set(.active("socks5 127.0.0.1:1"), for: .proxy)
        ProxyBypassGuard.merge(.unavailable("ext guard unavailable"), into: &fresh)
        XCTAssertEqual(fresh[.proxyBypassGuard].name, "unavailable")
        XCTAssertNotNil(ProxyBypassGuard.reasonNotToStart(fresh))
    }
}
