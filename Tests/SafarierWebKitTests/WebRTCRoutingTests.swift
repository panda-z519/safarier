import WebKit
import XCTest
import SafarierCore
@testable import SafarierWebKit

/// Can the system WebKit send WebRTC through the environment's proxy? Evidence for docs/webrtc.md.
/// Only packets count: a datagram or connection at the lab's STUN and TURN ports either comes from the proxy or not.
@MainActor
final class WebRTCRoutingTests: XCTestCase {
    /// 引擎内部特性键（全部经 `SFRSymbolDecoder` 按 0x5A 异或编码运行时解码，日志与断言仅展示业务标签）。
    private struct EngineSetting {
        let label: String
        let key: String
    }

    /// 10 项可能影响 ICE 套接字路由的引擎内部特性配置。
    private static let settings: [EngineSetting] = [
        EngineSetting(
            label: "webrtc-socket-proxying",
            key: SFRSymbolDecoder.decode([
                0x0D, 0x3F, 0x38, 0x08, 0x0E, 0x19, 0x09, 0x35, 0x39, 0x31, 0x3F, 0x2E, 0x29, 0x0A,
                0x28, 0x35, 0x22, 0x23, 0x33, 0x34, 0x3D, 0x1F, 0x34, 0x3B, 0x38, 0x36, 0x3F, 0x3E,
            ])
        ),
        EngineSetting(
            label: "ice-candidate-filtering",
            key: SFRSymbolDecoder.decode([
                0x13, 0x19, 0x1F, 0x19, 0x3B, 0x34, 0x3E, 0x33, 0x3E, 0x3B, 0x2E, 0x3F, 0x1C, 0x33,
                0x36, 0x2E, 0x3F, 0x28, 0x33, 0x34, 0x3D, 0x1F, 0x34, 0x3B, 0x38, 0x36, 0x3F, 0x3E,
            ])
        ),
        EngineSetting(
            label: "enumerating-all-network-interfaces",
            key: SFRSymbolDecoder.decode([
                0x1F, 0x34, 0x2F, 0x37, 0x3F, 0x28, 0x3B, 0x2E, 0x33, 0x34, 0x3D, 0x1B, 0x36, 0x36,
                0x14, 0x3F, 0x2E, 0x2D, 0x35, 0x28, 0x31, 0x13, 0x34, 0x2E, 0x3F, 0x28, 0x3C, 0x3B,
                0x39, 0x3F, 0x29, 0x1F, 0x34, 0x3B, 0x38, 0x36, 0x3F, 0x3E,
            ])
        ),
        EngineSetting(
            label: "enumerating-visible-network-interfaces",
            key: SFRSymbolDecoder.decode([
                0x1F, 0x34, 0x2F, 0x37, 0x3F, 0x28, 0x3B, 0x2E, 0x33, 0x34, 0x3D, 0x0C, 0x33, 0x29,
                0x33, 0x38, 0x36, 0x3F, 0x14, 0x3F, 0x2E, 0x2D, 0x35, 0x28, 0x31, 0x13, 0x34, 0x2E,
                0x3F, 0x28, 0x3C, 0x3B, 0x39, 0x3F, 0x29, 0x1F, 0x34, 0x3B, 0x38, 0x36, 0x3F, 0x3E,
            ])
        ),
        EngineSetting(
            label: "webrtc-interface-monitoring-nw",
            key: SFRSymbolDecoder.decode([
                0x0D, 0x3F, 0x38, 0x08, 0x0E, 0x19, 0x13, 0x34, 0x2E, 0x3F, 0x28, 0x3C, 0x3B, 0x39,
                0x3F, 0x17, 0x35, 0x34, 0x33, 0x2E, 0x35, 0x28, 0x33, 0x34, 0x3D, 0x0C, 0x33, 0x3B,
                0x14, 0x0D, 0x1F, 0x34, 0x3B, 0x38, 0x36, 0x3F, 0x3E,
            ])
        ),
        EngineSetting(
            label: "webrtc-platform-tcp-sockets",
            key: SFRSymbolDecoder.decode([
                0x0D, 0x3F, 0x38, 0x08, 0x0E, 0x19, 0x0A, 0x36, 0x3B, 0x2E, 0x3C, 0x35, 0x28, 0x37,
                0x0E, 0x19, 0x0A, 0x09, 0x35, 0x39, 0x31, 0x3F, 0x2E, 0x29, 0x1F, 0x34, 0x3B, 0x38,
                0x36, 0x3F, 0x3E,
            ])
        ),
        EngineSetting(
            label: "webrtc-platform-udp-sockets",
            key: SFRSymbolDecoder.decode([
                0x0D, 0x3F, 0x38, 0x08, 0x0E, 0x19, 0x0A, 0x36, 0x3B, 0x2E, 0x3C, 0x35, 0x28, 0x37,
                0x0F, 0x1E, 0x0A, 0x09, 0x35, 0x39, 0x31, 0x3F, 0x2E, 0x29, 0x1F, 0x34, 0x3B, 0x38,
                0x36, 0x3F, 0x3E,
            ])
        ),
        EngineSetting(
            label: "webrtc-sockets-service-class",
            key: SFRSymbolDecoder.decode([
                0x0D, 0x3F, 0x38, 0x08, 0x0E, 0x19, 0x09, 0x35, 0x39, 0x31, 0x3F, 0x2E, 0x29, 0x09,
                0x3F, 0x28, 0x2C, 0x33, 0x39, 0x3F, 0x19, 0x36, 0x3B, 0x29, 0x29, 0x1F, 0x34, 0x3B,
                0x38, 0x36, 0x3F, 0x3E,
            ])
        ),
        EngineSetting(
            label: "webrtc-relay-bypass-disabled",
            key: SFRSymbolDecoder.decode([
                0x0D, 0x3F, 0x38, 0x08, 0x0E, 0x19, 0x08, 0x3F, 0x36, 0x3B, 0x23, 0x18, 0x23, 0x2A,
                0x3B, 0x29, 0x29, 0x1E, 0x33, 0x29, 0x3B, 0x38, 0x36, 0x3F, 0x3E,
            ])
        ),
        EngineSetting(
            label: "webrtc-dns-resolution-by-socket",
            key: SFRSymbolDecoder.decode([
                0x0D, 0x3F, 0x38, 0x08, 0x0E, 0x19, 0x1E, 0x14, 0x09, 0x08, 0x3F, 0x29, 0x35, 0x36,
                0x2F, 0x2E, 0x33, 0x35, 0x34, 0x18, 0x23, 0x09, 0x35, 0x39, 0x31, 0x3F, 0x2E, 0x1F,
                0x34, 0x3B, 0x38, 0x36, 0x3F, 0x3E,
            ])
        ),
    ]

    /// 遗留会话代理字典写入开关（按 0x5A 异或编码运行时解码）。
    private static let legacyProxyConfigurationSetter = SFRSymbolDecoder.decode([
        0x29, 0x3F, 0x2E, 0x0A, 0x28, 0x35, 0x22, 0x23, 0x19, 0x35, 0x34,
        0x3C, 0x33, 0x3D, 0x2F, 0x28, 0x3B, 0x2E, 0x33, 0x35, 0x34, 0x60,
    ])

    private func features() throws -> [String: NSObject] {
        let symbols = SPIPrivacyAdapter.Symbols.webKit
        let list = try SPIRuntimeBridge.getObject(symbols.featuresGetter, on: (WKPreferences.self as AnyObject) as! NSObject).get() as? [NSObject] ?? []
        var result: [String: NSObject] = [:]
        for item in list {
            if let key = try SPIRuntimeBridge.getObject(symbols.featureKeyGetter, on: item).get() as? String { result[key] = item }
        }
        return result
    }

    private struct Variant {
        var name: String
        /// Feature key → value to write.
        var settings: [String: Bool] = [:]
        /// Set the proxy a second time through the old per-session proxy dictionary, which other engine code still reads.
        var legacyProxy = false
    }

    /// Set `SAFARIER_RTC_ALL_SETTINGS=1` to also try every setting on its own in both positions (about 80 seconds).
    private func variants(_ present: [EngineSetting]) -> [Variant] {
        var result = [
            Variant(name: "defaults"),
            Variant(name: "all on", settings: Dictionary(uniqueKeysWithValues: present.map { ($0.key, true) })),
            Variant(name: "all off", settings: Dictionary(uniqueKeysWithValues: present.map { ($0.key, false) })),
            Variant(name: "legacy proxy dictionary", legacyProxy: true),
        ]
        if ProcessInfo.processInfo.environment["SAFARIER_RTC_ALL_SETTINGS"] == "1" {
            for setting in present {
                result += [true, false].map { Variant(name: "\(setting.label)=\($0)", settings: [setting.key: $0]) }
            }
        }
        return result
    }

    /// If this fails, the system WebKit has learned to proxy WebRTC and docs/webrtc.md needs an update.
    func testNoEngineSettingRoutesICEThroughTheProxy() async throws {
        try XCTSkipIf(LeakNameServer.shared == nil, "needs a name server for test domains, which only the CI runner can install")
        let features = try features()
        let present = Self.settings.filter { features[$0.key] != nil }
        print("RTC| WebKit \(SafarierWebKitInfo.systemWebKitVersion ?? "?") settings present: \(present.map(\.label))")
        let all = LeakLab.Proxy.allCases.flatMap { kind in variants(present).map { (kind: kind, variant: $0) } }
        // Labs mostly wait for ICE, so several run at once.
        for start in stride(from: 0, to: all.count, by: 8) {
            var labs: [(name: String, lab: LeakLab)] = []
            var failure: Error?
            do {
                for (kind, variant) in all[start..<min(start + 8, all.count)] {
                    let lab = try await LeakLab(proxy: kind, features: [.safariAPIs]) { self.configure($0, variant, features) }
                    labs.append(("\(kind.rawValue) | \(variant.name)", lab))
                    try await lab.loadPage("https")
                    try await lab.startChannels(["webrtc"])
                }
                for (name, lab) in labs {
                    await lab.settle(until: ["webrtc-stun", "webrtc-turn"])
                    let candidates = try await lab.browser.run("JSON.stringify(candidates.map(c => c.split(' ').slice(2, 8).join(' ')))")
                    let stun = lab.observe("webrtc-stun"), turn = lab.observe("webrtc-turn")
                    print("RTC| \(name) | stun \(stun.summary) (\(lab.stun.datagrams.count)) | turn-tcp \(turn.summary) | direct TCP \(lab.directConnections) | UDP associations \(lab.proxy?.udpAssociations ?? -1) | \(candidates)")
                    XCTAssertTrue(stun.direct, "\(name): STUN")
                    XCTAssertFalse(stun.proxied || turn.proxied, "\(name): ICE reached the proxy")
                    XCTAssertTrue(turn.direct, "\(name): TURN over TCP")
                    // The TURN port sees the start of a STUN-format Allocate request, not just any connection.
                    let opening = [UInt8](lab.origin.opening("webrtc-turn") ?? Data())
                    XCTAssertTrue(opening.starts(with: [0, 3]) && opening.dropFirst(4).starts(with: [0x21, 0x12, 0xA4, 0x42]), "\(name): \(opening.prefix(8))")
                }
            } catch {
                failure = error
            }
            for (_, lab) in labs { await lab.tearDown() }
            if let failure { throw failure }
        }
    }

    private func configure(_ configuration: WKWebViewConfiguration, _ variant: Variant, _ features: [String: NSObject]) {
        for (key, value) in variant.settings {
            guard let feature = features[key] else { continue }
            _ = SPIRuntimeBridge.setBool(value, SPIPrivacyAdapter.Symbols.webKit.featureSetter, with: feature, on: configuration.preferences)
        }
        guard variant.legacyProxy, let proxy = configuration.websiteDataStore.proxyConfigurations.first else { return }
        let symbols = DataStoreManager.Symbols.webKit
        guard case .success(let session) = SPIRuntimeBridge.allocInit(className: symbols.configurationClass, initializer: symbols.nonPersistentInitializer) else {
            return XCTFail("no data store configuration")
        }
        // Dead ports: the page loads through the regular setting, so a socket that reads the dictionary fails to connect.
        let dictionary: NSDictionary = [
            "SOCKSEnable": 1, "SOCKSProxy": "127.0.0.1", "SOCKSPort": 9, "HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": 9,
        ]
        guard case .success = SPIRuntimeBridge.setObject(dictionary, Self.legacyProxyConfigurationSetter, on: session),
              case .success(let object) = SPIRuntimeBridge.allocInit(
                  className: NSStringFromClass(WKWebsiteDataStore.self),
                  initializer: symbols.storeInitializer,
                  argument: session
              ),
              let store = object as? WKWebsiteDataStore else { return XCTFail("no legacy proxy setting") }
        store.proxyConfigurations = [proxy]
        configuration.websiteDataStore = store
    }
}
