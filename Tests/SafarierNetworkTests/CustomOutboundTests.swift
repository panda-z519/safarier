import XCTest
import SafarierCore
@testable import SafarierNetwork

final class CustomOutboundTests: XCTestCase {
    func testCustomProxyPreservesCredentialsAndUsesManagedRouting() throws {
        for kind in ProxyKind.allCases {
            let password = "quote\"\\\nsecret"
            let json = try CustomOutbound.encoded([
                "type": .string(kind == .socks5 ? "socks" : "http"), "server": .string("127.0.0.1"),
                "server_port": .number(8080), "username": .string("user"), "password": .string(password),
            ])
            let config = try CustomOutbound.configuration(json: json, inboundPort: 23456)
            XCTAssertEqual(config.outbounds[0]["type"], .string(kind == .socks5 ? "socks" : "http"))
            XCTAssertEqual(config.outbounds[0]["password"], .string(password))
            XCTAssertEqual(config.outbounds[0]["tag"], .string("proxy"))
            XCTAssertEqual(config.inbounds[0]["listen"], .string("127.0.0.1"))
            XCTAssertEqual(config.inbounds[0]["listen_port"], .number(23456))
            XCTAssertEqual(config.route, ["final": .string("proxy")])
        }
    }

    func testAdvancedFieldsRoundTripWithoutLosingPrecision() throws {
        let json = #"{"type":"http","tag":"user-tag","server":"proxy.example","server_port":443,"tls":{"enabled":true,"server_name":"proxy.example"},"custom_numeric_option":1.25}"#
        let object = try CustomOutbound.parse(json)
        XCTAssertEqual(object["tag"], .string("proxy"))
        XCTAssertEqual(object["custom_numeric_option"], .decimal(1.25))
        XCTAssertEqual(try CustomOutbound.parse(CustomOutbound.encoded(object)), object)
    }

    func testRejectsFullConfigurationDirectGroupsAndDetours() {
        for json in ["", "[]", #"{"outbounds":[]}"#,
                     #"{"type":"direct","server":"x","server_port":1}"#,
                     #"{"type":"selector","server":"x","server_port":1}"#,
                     #"{"type":"socks","server":"x","server_port":1,"detour":"direct"}"#,
                     #"{"type":"socks","server":"x","server_port":0}"#,
                     #"{"type":"socks","server":"","server_port":1080}"#] {
            XCTAssertThrowsError(try CustomOutbound.parse(json), json)
        }
    }

    func testRealSingboxChecksAndStartsBothCustomProtocols() throws {
        guard let executable = SingboxProcessManager.locateExecutable() else { throw XCTSkip("本机没有 sing-box") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = SingboxProcessManager(executableURL: executable, stateDirectory: root)
        defer { manager.stopAll() }
        for kind in ProxyKind.allCases {
            let json = try CustomOutbound.encoded([
                "type": .string(kind == .socks5 ? "socks" : "http"),
                "server": .string("192.0.2.1"), "server_port": .number(8080),
            ])
            let normalized = try CustomOutbound.checked(json, executableURL: executable)
            let id = UUID()
            try manager.start(profileID: id, outboundJSON: normalized)
            XCTAssertGreaterThan(try manager.waitUntilReady(profileID: id), 0)
            try manager.stop(profileID: id)
            XCTAssertFalse(manager.isRunning(profileID: id))
        }
        let bad = #"{"type":"http","server":"192.0.2.1","server_port":8080,"invalid_option":true}"#
        XCTAssertThrowsError(try CustomOutbound.checked(bad, executableURL: executable))
    }

    func testCustomOutboundUnderlayInjectionPreservesExplicitBindInterfaceAndExemptsLoopback() throws {
        let underlay = SingboxUnderlay(interfaceName: "en0", dnsServer: "192.0.2.53")

        // 默认公网域名自定义出站：注入 bind_interface 与 underlay-dns，并保留已有 domain_resolver 的 strategy。
        let publicJSON = #"{"type":"socks","server":"proxy.example.com","server_port":1080,"version":"5","domain_resolver":{"server":"legacy","strategy":"prefer_ipv4"}}"#
        let publicConfig = try CustomOutbound.configuration(json: publicJSON, inboundPort: 23_456, underlay: underlay)
        XCTAssertEqual(publicConfig.outbounds[0]["bind_interface"], .string("en0"))
        XCTAssertEqual(publicConfig.outbounds[0]["domain_resolver"], .object([
            "server": .string(SingboxConfigBuilder.underlayDNSTag),
            "strategy": .string("prefer_ipv4"),
        ]))
        XCTAssertEqual(publicConfig.dns, ["servers": .array([.object(SingboxConfigBuilder.makeUnderlayDNSServer(underlay))])])

        // 用户显式指定 bind_interface 时保持原值不被覆盖。
        let explicitJSON = #"{"type":"socks","server":"proxy.example.com","server_port":1080,"version":"5","bind_interface":"en1"}"#
        let explicitConfig = try CustomOutbound.configuration(json: explicitJSON, inboundPort: 23_457, underlay: underlay)
        XCTAssertEqual(explicitConfig.outbounds[0]["bind_interface"], .string("en1"))
        XCTAssertNil(explicitConfig.outbounds[0]["domain_resolver"])
        XCTAssertNil(explicitConfig.dns)

        // 回环/私网目标自动豁免。
        let loopbackJSON = #"{"type":"socks","server":"127.0.0.1","server_port":1080,"version":"5"}"#
        let loopbackConfig = try CustomOutbound.configuration(json: loopbackJSON, inboundPort: 23_458, underlay: underlay)
        XCTAssertNil(loopbackConfig.outbounds[0]["bind_interface"])
        XCTAssertNil(loopbackConfig.outbounds[0]["domain_resolver"])
        XCTAssertNil(loopbackConfig.dns)

        // 若本机安装真实 sing-box，校验两种带 underlay 配置均可通过 check。
        if let executable = SingboxProcessManager.locateExecutable() {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("custom-underlay-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            for (name, config) in [("public", publicConfig), ("explicit", explicitConfig)] {
                let fileURL = root.appendingPathComponent("\(name).json")
                try config.encoded().write(to: fileURL)
                let process = Process()
                process.executableURL = executable
                process.arguments = ["check", "-c", fileURL.path]
                let output = Pipe()
                process.standardOutput = output
                process.standardError = output
                try process.run()
                process.waitUntilExit()
                let message = String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                XCTAssertEqual(process.terminationStatus, 0, "\(name): \(message)")
            }
        }
    }
}
