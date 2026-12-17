import Foundation
import os
import XCTest
@testable import SafarierNetwork

final class RemoteURLSafetyTests: XCTestCase {
    private func makeSnapshot(hasActiveTunnel: Bool) -> NetworkStateSnapshot {
        NetworkStateSnapshot(
            primaryInterface: hasActiveTunnel ? "utun4" : "en0",
            primaryServiceID: hasActiveTunnel ? "svc-tun" : "svc-wifi",
            serviceOrder: ["svc-wifi"],
            services: [
                NetworkServiceState(
                    id: "svc-wifi",
                    interfaceName: "en0",
                    displayName: "Wi-Fi",
                    kind: .wifi,
                    ipv4Addresses: ["192.168.1.25"],
                    router: "192.168.1.1",
                    dnsServers: ["223.5.5.5"]
                )
            ],
            hasActiveTunnel: hasActiveTunnel,
            hasActiveSystemProxy: false
        )
    }

    // MARK: - 场景 1：字面量 Fake-IP / 私网 / 回环即使 fakeIPVerifier 返回 true 仍 100% 拦截

    func testLiteralFakeIPAndPrivateIPAlwaysRejectedEvenWhenFakeIPVerifierReturnsTrue() async throws {
        let forbiddenLiteralURLs = [
            "https://198.18.0.1/a.user.js",
            "http://198.19.255.254/a.user.js",
            "http://[::ffff:198.18.0.1]/a.user.js",
            "http://127.0.0.1/a.user.js",
            "http://10.0.0.1/a.user.js",
            "http://home.arpa/a.user.js",
            "https://router.home.arpa/a.user.js",
        ]

        for raw in forbiddenLiteralURLs {
            let url = try XCTUnwrap(URL(string: raw))
            let resolverCalled = OSAllocatedUnfairLock(initialState: false)
            let verifierCalled = OSAllocatedUnfairLock(initialState: false)

            do {
                try await RemoteURLSafety.validateResolvedHostForDirectConnection(
                    url,
                    resolver: { _ in
                        resolverCalled.withLock { $0 = true }
                        return ["104.18.2.1"]
                    },
                    fakeIPVerifier: { _ in
                        verifierCalled.withLock { $0 = true }
                        return true
                    }
                )
                XCTFail("字面量禁止地址必须始终被拒绝：\(raw)")
            } catch let error as ProxyRemoteTextFetchError {
                guard case .forbiddenHost = error else {
                    return XCTFail("期望 forbiddenHost（\(raw)），实际：\(error)")
                }
            }

            XCTAssertFalse(resolverCalled.withLock { $0 }, "字面量禁止地址不应触发系统解析：\(raw)")
            XCTAssertFalse(verifierCalled.withLock { $0 }, "字面量禁止地址绝不应进入 fakeIPVerifier：\(raw)")
        }
    }

    // MARK: - 场景 2：公网域名命中 Fake-IP + 活跃 TUN + 物理 DNS 复核为公网 IP → 放行

    func testFakeIPResolvedDomainPassesWhenActiveTunnelAndPhysicalDNSReturnsPublicIPs() async throws {
        let url = try XCTUnwrap(URL(string: "https://GreasyFork.ORG./scripts/1.user.js"))
        let snapshot = makeSnapshot(hasActiveTunnel: true)
        let verifiedHosts = OSAllocatedUnfairLock(initialState: [String]())

        let verifier: RemoteURLSafety.FakeIPDomainVerifier = { host in
            verifiedHosts.withLock { $0.append(host) }
            return RemoteURLSafety.verifyFakeIPDomain(
                host,
                snapshotProvider: { snapshot },
                physicalResolver: { queriedHost, _ in
                    XCTAssertEqual(queriedHost, "greasyfork.org")
                    return PhysicalDNSLookupResult(
                        interfaceName: "en0",
                        dnsServer: "223.5.5.5",
                        addresses: ["104.18.2.1", "104.18.3.1"]
                    )
                }
            )
        }

        try await RemoteURLSafety.validateResolvedHostForDirectConnection(
            url,
            resolver: { _ in ["198.18.0.12", "198.19.0.5"] },
            fakeIPVerifier: verifier
        )

        XCTAssertEqual(verifiedHosts.withLock { $0 }, ["greasyfork.org"])
    }

    // MARK: - 场景 3：公网域名命中 Fake-IP 但未开启活跃 TUN → 严格拦截

    func testFakeIPResolvedDomainRejectedWhenNoActiveTunnel() async throws {
        let url = try XCTUnwrap(URL(string: "https://greasyfork.org/scripts/1.user.js"))
        let snapshot = makeSnapshot(hasActiveTunnel: false)
        let physicalResolverCalled = OSAllocatedUnfairLock(initialState: false)

        let verifier: RemoteURLSafety.FakeIPDomainVerifier = { host in
            RemoteURLSafety.verifyFakeIPDomain(
                host,
                snapshotProvider: { snapshot },
                physicalResolver: { _, _ in
                    physicalResolverCalled.withLock { $0 = true }
                    return PhysicalDNSLookupResult(interfaceName: "en0", dnsServer: "223.5.5.5", addresses: ["104.18.2.1"])
                }
            )
        }

        do {
            try await RemoteURLSafety.validateResolvedHostForDirectConnection(
                url,
                resolver: { _ in ["198.18.0.12"] },
                fakeIPVerifier: verifier
            )
            XCTFail("未开启活跃 TUN 时命中 198.18.0.0/15 必须严格拒绝")
        } catch let error as ProxyRemoteTextFetchError {
            XCTAssertEqual(error, .forbiddenHost("greasyfork.org"))
        }

        XCTAssertFalse(physicalResolverCalled.withLock { $0 }, "无活跃 TUN 时不应发起物理网卡 DNS 查询")
    }

    // MARK: - 场景 4：活跃 TUN 下物理 DNS 复核返回私网/回环/Fake-IP（真 DNS Rebinding）→ 严格拦截

    func testFakeIPResolvedDomainRejectedWhenPhysicalDNSReturnsForbiddenAddresses() async throws {
        let url = try XCTUnwrap(URL(string: "https://rebind.evil.example/a.user.js"))
        let snapshot = makeSnapshot(hasActiveTunnel: true)

        let maliciousPhysicalResults: [[String]] = [
            ["127.0.0.1"],
            ["192.168.1.1"],
            ["104.18.2.1", "10.0.0.1"],
            ["104.18.2.1", "100.64.0.1"],
            ["169.254.169.254"],
            ["198.18.0.12"],
            ["not-an-ip"],
        ]

        for physicalAddresses in maliciousPhysicalResults {
            let verifier: RemoteURLSafety.FakeIPDomainVerifier = { host in
                RemoteURLSafety.verifyFakeIPDomain(
                    host,
                    snapshotProvider: { snapshot },
                    physicalResolver: { _, _ in
                        PhysicalDNSLookupResult(
                            interfaceName: "en0",
                            dnsServer: "223.5.5.5",
                            addresses: physicalAddresses
                        )
                    }
                )
            }

            do {
                try await RemoteURLSafety.validateResolvedHostForDirectConnection(
                    url,
                    resolver: { _ in ["198.18.0.12"] },
                    fakeIPVerifier: verifier
                )
                XCTFail("物理 DNS 返回禁止地址时必须严格拦截：\(physicalAddresses)")
            } catch let error as ProxyRemoteTextFetchError {
                XCTAssertEqual(error, .forbiddenHost("rebind.evil.example"))
            }
        }
    }

    // MARK: - 场景 5：系统解析结果混合 Fake-IP 与私网/回环/公网/非法文本 → 严格拦截且不调用 fakeIPVerifier

    func testMixedFakeIPAndOtherAddressesRejectedWithoutCallingFakeIPVerifier() async throws {
        let url = try XCTUnwrap(URL(string: "https://mixed.example/a.user.js"))
        let mixedCases: [[String]] = [
            ["198.18.0.12", "10.0.0.1"],
            ["198.18.0.12", "127.0.0.1"],
            ["198.18.0.12", "104.18.2.1"],
            ["198.18.0.12", "not-an-ip"],
        ]

        for resolved in mixedCases {
            let verifierCalled = OSAllocatedUnfairLock(initialState: false)
            do {
                try await RemoteURLSafety.validateResolvedHostForDirectConnection(
                    url,
                    resolver: { _ in resolved },
                    fakeIPVerifier: { _ in
                        verifierCalled.withLock { $0 = true }
                        return true
                    }
                )
                XCTFail("混合解析结果必须严格拦截：\(resolved)")
            } catch let error as ProxyRemoteTextFetchError {
                XCTAssertEqual(error, .forbiddenHost("mixed.example"))
            }

            XCTAssertFalse(verifierCalled.withLock { $0 }, "混合结果不应进入 fakeIPVerifier：\(resolved)")
        }
    }

    // MARK: - 场景 6：活跃 TUN 下物理 DNS 复核失败或返回空列表 → 严格 Fail-Closed 拦截

    func testFakeIPResolvedDomainFailsClosedWhenPhysicalDNSReturnsNilOrEmpty() async throws {
        let url = try XCTUnwrap(URL(string: "https://unresolved.example/a.user.js"))
        let snapshot = makeSnapshot(hasActiveTunnel: true)

        let emptyResults: [PhysicalDNSLookupResult?] = [
            nil,
            PhysicalDNSLookupResult(interfaceName: "en0", dnsServer: "223.5.5.5", addresses: []),
        ]

        for lookupResult in emptyResults {
            let verifier: RemoteURLSafety.FakeIPDomainVerifier = { host in
                RemoteURLSafety.verifyFakeIPDomain(
                    host,
                    snapshotProvider: { snapshot },
                    physicalResolver: { _, _ in lookupResult }
                )
            }

            do {
                try await RemoteURLSafety.validateResolvedHostForDirectConnection(
                    url,
                    resolver: { _ in ["198.18.0.12"] },
                    fakeIPVerifier: verifier
                )
                XCTFail("物理 DNS 无法确认公网归属时必须 Fail-Closed 拦截")
            } catch let error as ProxyRemoteTextFetchError {
                XCTAssertEqual(error, .forbiddenHost("unresolved.example"))
            }
        }
    }

    // MARK: - 防御性校验：verifyFakeIPDomain 自身拒绝字面量 IP 与禁止主机名

    func testVerifyFakeIPDomainDirectlyRejectsLiteralIPAndForbiddenHostnames() {
        let snapshot = makeSnapshot(hasActiveTunnel: true)
        let resolverCalled = OSAllocatedUnfairLock(initialState: false)

        for host in ["198.18.0.1", "127.0.0.1", "localhost", "printer.local", ""] {
            let result = RemoteURLSafety.verifyFakeIPDomain(
                host,
                snapshotProvider: { snapshot },
                physicalResolver: { _, _ in
                    resolverCalled.withLock { $0 = true }
                    return PhysicalDNSLookupResult(interfaceName: "en0", dnsServer: "223.5.5.5", addresses: ["104.18.2.1"])
                }
            )
            XCTAssertFalse(result, "verifyFakeIPDomain 必须拒绝：\(host)")
        }

        XCTAssertFalse(resolverCalled.withLock { $0 })
    }
}
