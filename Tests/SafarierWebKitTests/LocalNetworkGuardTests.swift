import Foundation
import WebKit
import XCTest
import SafarierCore
@testable import SafarierWebKit

final class LocalNetworkGuardTests: XCTestCase {
    func testIsLocalCoversLoopbackPrivateLinkLocalCGNATIPv6AndLocalNames() {
        let localURLs = [
            "http://127.0.0.1/",
            "http://127.0.0.1",
            "http://127.0.0.1?probe=1",
            "http://127.0.0.1#top",
            "https://127.255.255.254:8443/path",
            "http://0.0.0.0:3000/",
            "http://10.0.0.1/",
            "http://172.16.0.1/",
            "http://172.24.8.9:8080/a",
            "http://172.31.255.254/",
            "http://192.168.1.1/",
            "http://169.254.169.254/latest/meta-data",
            "http://100.64.0.1/",
            "http://100.100.100.100:8080/",
            "http://100.127.255.254/",
            "http://[::1]/",
            "http://[::1]?probe=1",
            "http://[::1]#x",
            "http://[::1]:5173/",
            "http://[::]/",
            "http://[::ffff:127.0.0.1]/",
            "http://[fe80::1]/",
            "http://[fc00::1]/",
            "http://[fd12:3456::1]:8080/",
            "http://localhost/",
            "http://localhost",
            "http://localhost?a=1",
            "https://localhost.:3000/api",
            "http://app.localhost:8080/",
            "http://printer.local/",
            "http://nas.local./",
            "http://home.arpa/",
            "http://home.arpa?x=1",
            "http://router.home.arpa:8080/",
            "http://router.home.arpa#top",
            "wss://user:pass@127.0.0.1:9222/devtools",
        ]
        for raw in localURLs {
            let url = URL(string: raw)!
            XCTAssertTrue(LocalNetworkGuard.isLocal(url), "应识别为本地/局域网地址：\(raw)")
        }

        let publicURLs = [
            "https://example.com/",
            "https://172.15.255.255/",
            "https://172.32.0.1/",
            "https://100.63.255.255/",
            "https://100.128.0.1/",
            "https://notlocalhost.com/",
            "https://localhost.example.com/",
            "https://my.local.example.com/",
            "https://home.arpa.example.com/",
            "https://[2606:4700:4700::1111]/",
        ]
        for raw in publicURLs {
            let url = URL(string: raw)!
            XCTAssertFalse(LocalNetworkGuard.isLocal(url), "不应误判公网地址：\(raw)")
        }
    }

    func testAllowsTopLevelNavigationAndContinuesRules() {
        let local = URL(string: "http://127.0.0.1:8080/app")!
        let localOtherPort = URL(string: "http://127.0.0.1:9090/")!
        let publicPage = URL(string: "https://example.com/")!
        let fileURL = URL(fileURLWithPath: "/tmp/test.html")

        XCTAssertTrue(LocalNetworkGuard.allowsTopLevelNavigation(to: publicPage, from: publicPage, browserInitiated: false, revisitsHistory: false))
        XCTAssertFalse(LocalNetworkGuard.allowsTopLevelNavigation(to: local, from: publicPage, browserInitiated: false, revisitsHistory: false))
        XCTAssertFalse(LocalNetworkGuard.allowsTopLevelNavigation(to: local, from: nil, browserInitiated: false, revisitsHistory: false))
        XCTAssertTrue(LocalNetworkGuard.allowsTopLevelNavigation(to: local, from: publicPage, browserInitiated: true, revisitsHistory: false))
        XCTAssertTrue(LocalNetworkGuard.allowsTopLevelNavigation(to: local, from: publicPage, browserInitiated: false, revisitsHistory: true))
        XCTAssertTrue(LocalNetworkGuard.allowsTopLevelNavigation(to: localOtherPort, from: local, browserInitiated: false, revisitsHistory: false))
        XCTAssertTrue(LocalNetworkGuard.allowsTopLevelNavigation(to: local, from: fileURL, browserInitiated: false, revisitsHistory: false))

        // 同端点与协议升级校验
        XCTAssertTrue(LocalNetworkGuard.continues(loading: URL(string: "http://192.168.1.1")!, at: URL(string: "http://192.168.1.1/login")!))
        XCTAssertTrue(LocalNetworkGuard.continues(loading: URL(string: "http://192.168.1.1/")!, at: URL(string: "https://192.168.1.1/login")!))
        XCTAssertFalse(LocalNetworkGuard.continues(loading: URL(string: "https://192.168.1.1/")!, at: URL(string: "http://192.168.1.1/")!), "不允许降级")
        XCTAssertFalse(LocalNetworkGuard.continues(loading: URL(string: "http://127.0.0.1:8080/")!, at: URL(string: "http://127.0.0.1:8081/")!), "不允许跨端口")
        XCTAssertFalse(LocalNetworkGuard.continues(loading: URL(string: "http://127.0.0.1:8080/")!, at: URL(string: "https://127.0.0.1:8080/")!), "非默认端口不允许跨协议")
    }

    @MainActor
    func testCompileRuleListAndAttachToMainAndExtensionConfigurations() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("local-net-rules-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let ruleStore = try XCTUnwrap(WKContentRuleListStore(url: tempDir))
        let rules = try await LocalNetworkGuard.load(from: ruleStore)
        XCTAssertEqual(rules.identifier, LocalNetworkGuard.identifier)

        // 二次加载应直接命中已编译缓存
        let cached = try await LocalNetworkGuard.load(from: ruleStore)
        XCTAssertEqual(cached.identifier, rules.identifier)

        let workspaceRoot = FileManager.default.temporaryDirectory.appendingPathComponent("local-net-ws-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workspaceRoot) }
        let workspace = SafarierWorkspace(root: workspaceRoot)

        // 1. 默认关闭 allowsLocalNetworkAccess 且传入规则：主配置激活并写入能力报告
        let guardedProfile = Profile(name: "Guarded", mode: .ephemeral)
        let factoryWithRules = WebViewConfigurationFactory(
            credentials: InMemoryCredentialStore(),
            extensionWorkspace: workspace,
            localNetworkRules: rules
        )
        let guardedOutput = try factoryWithRules.make(profile: guardedProfile, proxy: nil)
        XCTAssertEqual(guardedOutput.report[.localNetworkGuard].name, "active")

        if #available(macOS 15.4, *) {
            let extController = try XCTUnwrap(guardedOutput.configuration.webExtensionController)
            let extWebConfig = try XCTUnwrap(extController.configuration.webViewConfiguration)
            XCTAssertNotIdentical(extWebConfig, guardedOutput.configuration, "本地扩展配置保持独立以防循环引用")
            XCTAssertNotIdentical(extWebConfig.userContentController, guardedOutput.configuration.userContentController)
            // WebKit 不暴露只读的已注册规则列表，验证独立扩展配置已在 attach 时挂载同一份编译规则而不抛出异常。
            extWebConfig.userContentController.remove(rules)
        }

        // 2. 允许访问本地网络：标记为 notRequested
        let allowedProfile = Profile(name: "Allowed", mode: .ephemeral, allowsLocalNetworkAccess: true)
        let allowedOutput = try factoryWithRules.make(profile: allowedProfile, proxy: nil)
        XCTAssertEqual(allowedOutput.report[.localNetworkGuard], .notRequested)

        // 3. 未加载规则且未允许本地网络：标记为 unavailable
        let factoryWithoutRules = WebViewConfigurationFactory(credentials: InMemoryCredentialStore())
        let unavailableOutput = try factoryWithoutRules.make(profile: guardedProfile, proxy: nil)
        XCTAssertEqual(unavailableOutput.report[.localNetworkGuard].name, "unavailable")
    }
}
