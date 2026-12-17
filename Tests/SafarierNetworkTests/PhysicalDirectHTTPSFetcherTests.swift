import Foundation
import os
import XCTest
@testable import SafarierNetwork

final class PhysicalDirectHTTPSFetcherTests: XCTestCase {
    private static func makePhysicalSnapshot(interfaceName: String = "en0") -> NetworkStateSnapshot {
        let wifi = NetworkServiceState(
            id: "service-wifi",
            interfaceName: interfaceName,
            displayName: "Wi-Fi",
            kind: .wifi,
            ipv4Addresses: ["192.168.1.25"],
            router: "192.168.1.1",
            dnsServers: ["223.5.5.5"]
        )
        return NetworkStateSnapshot(
            primaryInterface: "utun4",
            primaryServiceID: "service-vpn",
            serviceOrder: ["service-wifi"],
            services: [wifi],
            hasActiveTunnel: true,
            hasActiveSystemProxy: false
        )
    }

    func testBuildCurlArgumentsEnforcesPhysicalBindingAndManualRedirects() throws {
        let url = try XCTUnwrap(URL(string: "https://sub.example.com/api/v1/client?token=secret123"))
        let args = try XCTUnwrap(PhysicalDirectHTTPSFetcher.buildCurlArguments(
            url: url,
            host: "sub.example.com",
            port: 443,
            resolvedIP: "93.184.216.34",
            interfaceName: "en0",
            userAgent: "Shadowrocket\r\nX-Injected: 1",
            timeout: 15,
            maxBytes: 1024 * 1024,
            headersFilePath: "/tmp/h.txt",
            bodyFilePath: "/tmp/b.bin"
        ))

        XCTAssertEqual(args.first, "-q", "-q 必须位于首位以忽略 ~/.curlrc")
        XCTAssertTrue(args.contains("--interface"))
        XCTAssertTrue(args.contains("en0"))
        XCTAssertTrue(args.contains("--resolve"))
        XCTAssertTrue(args.contains("sub.example.com:443:93.184.216.34"))
        XCTAssertTrue(args.contains("--noproxy"))
        XCTAssertTrue(args.contains("*"))
        XCTAssertTrue(args.contains("--connect-timeout"))
        XCTAssertTrue(args.contains("--max-time"))
        XCTAssertTrue(args.contains("--max-filesize"))
        XCTAssertTrue(args.contains("1048576"))
        XCTAssertTrue(args.contains("-A"))
        XCTAssertTrue(args.contains("ShadowrocketX-Injected: 1"), "User-Agent 应剔除换行符防止头注入")
        XCTAssertTrue(args.contains("-D"))
        XCTAssertTrue(args.contains("-o"))
        XCTAssertTrue(args.contains("-sS"))
        XCTAssertFalse(args.contains("-L"), "严禁启用 curl 自动重定向")
        XCTAssertFalse(args.contains("--location"), "严禁启用 curl 自动重定向")
        XCTAssertFalse(args.contains("-f"), "不应启用 -f 以免丢失非 2xx 状态码与响应头")
        XCTAssertFalse(args.contains("--fail"))
        XCTAssertEqual(Array(args.suffix(2)), ["-K", "-"], "目标 URL 必须经 -K - 标准输入传递")
        XCTAssertFalse(args.contains(where: { $0.contains("secret123") || $0.contains("https://") }),
                       "订阅 URL 及查询参数 token 严禁出现在 curl 命令行参数中")

        let stdinConfig = try XCTUnwrap(PhysicalDirectHTTPSFetcher.buildCurlStdinConfig(url: url))
        XCTAssertEqual(stdinConfig, "url = \"https://sub.example.com/api/v1/client?token=secret123\"\n")
    }

    func testBuildCurlArgumentsRejectsVirtualInterfaceAndNonPublicIP() throws {
        let url = try XCTUnwrap(URL(string: "https://sub.example.com/feed"))

        XCTAssertNil(PhysicalDirectHTTPSFetcher.buildCurlArguments(
            url: url,
            host: "sub.example.com",
            port: 443,
            resolvedIP: "93.184.216.34",
            interfaceName: "utun4",
            userAgent: "Shadowrocket",
            timeout: 10,
            maxBytes: 1024,
            headersFilePath: "/tmp/h.txt",
            bodyFilePath: "/tmp/b.bin"
        ))

        for forbiddenIP in ["127.0.0.1", "10.0.0.1", "192.168.1.1", "198.18.0.1", "169.254.169.254"] {
            XCTAssertNil(
                PhysicalDirectHTTPSFetcher.buildCurlArguments(
                    url: url,
                    host: "sub.example.com",
                    port: 443,
                    resolvedIP: forbiddenIP,
                    interfaceName: "en0",
                    userAgent: "Shadowrocket",
                    timeout: 10,
                    maxBytes: 1024,
                    headersFilePath: "/tmp/h.txt",
                    bodyFilePath: "/tmp/b.bin"
                ),
                "非公网 IP \(forbiddenIP) 必须被拒绝"
            )
        }
    }

    func testParseHTTPResponseHeadersPreservesSubscriptionUserinfoAndSkips100Continue() throws {
        let rawHeaders = """
        HTTP/1.1 100 Continue\r
        \r
        HTTP/2 200\r
        Content-Type: text/plain; charset=utf-8\r
        Subscription-Userinfo: upload=1024; download=2048; total=1073741824; expire=1893456000\r
        Profile-Update-Interval: 24\r
        \r
        """
        let parsed = try XCTUnwrap(PhysicalDirectHTTPSFetcher.parseHTTPResponseHeaders(Data(rawHeaders.utf8)))
        XCTAssertEqual(parsed.statusCode, 200)
        XCTAssertEqual(
            parsed.headers["subscription-userinfo"],
            "upload=1024; download=2048; total=1073741824; expire=1893456000"
        )
        XCTAssertEqual(parsed.headers["content-type"], "text/plain; charset=utf-8")
        XCTAssertEqual(parsed.headers["profile-update-interval"], "24")
    }

    func testFetchTextFollowsSafeRedirectsAndReturnsHeadersAndBody() async throws {
        let snapshot = Self.makePhysicalSnapshot(interfaceName: "en0")
        let capturedRequests = OSAllocatedUnfairLock<[PhysicalDirectHTTPSFetcher.CurlHopRequest]>(initialState: [])

        let result = try await PhysicalDirectHTTPSFetcher.fetchText(
            from: XCTUnwrap(URL(string: "https://start.example.com/sub?token=secret-abc")),
            userAgent: "Shadowrocket",
            timeout: 10,
            snapshotProvider: { snapshot },
            dnsResolver: { host, _, _, _ in
                let ip = host == "start.example.com" ? "93.184.216.34" : "1.1.1.1"
                return PhysicalDNSLookupResult(interfaceName: "en0", dnsServer: "223.5.5.5", addresses: [ip])
            },
            hopExecutor: { request, _ in
                capturedRequests.withLock { $0.append(request) }
                if request.host == "start.example.com" {
                    return PhysicalDirectHTTPSFetcher.CurlHopResult(
                        statusCode: 302,
                        headers: ["location": "https://cdn.example.com/final.txt"],
                        bodyData: Data()
                    )
                }
                return PhysicalDirectHTTPSFetcher.CurlHopResult(
                    statusCode: 200,
                    headers: [
                        "subscription-userinfo": "upload=1; download=2; total=100; expire=1900000000",
                        "content-type": "text/plain",
                    ],
                    bodyData: Data("socks://proxy.example:1080#DirectNode".utf8)
                )
            }
        )

        XCTAssertEqual(result.statusCode, 200)
        XCTAssertEqual(result.text, "socks://proxy.example:1080#DirectNode")
        XCTAssertEqual(result.headers["subscription-userinfo"], "upload=1; download=2; total=100; expire=1900000000")

        let requests = capturedRequests.withLock { $0 }
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].resolvedIP, "93.184.216.34")
        XCTAssertEqual(requests[1].resolvedIP, "1.1.1.1")
        for req in requests {
            XCTAssertTrue(req.arguments.contains("--interface"))
            XCTAssertTrue(req.arguments.contains("--resolve"))
            XCTAssertTrue(req.arguments.contains("--noproxy"))
            XCTAssertFalse(req.arguments.contains("-L"))
        }
    }

    func testFetchTextRejectsMoreThanFiveRedirects() async throws {
        let snapshot = Self.makePhysicalSnapshot()
        let hopCounter = OSAllocatedUnfairLock<Int>(initialState: 0)

        do {
            _ = try await PhysicalDirectHTTPSFetcher.fetchText(
                from: XCTUnwrap(URL(string: "https://hop0.example.com/sub")),
                userAgent: "Shadowrocket",
                timeout: 10,
                maxRedirects: 5,
                snapshotProvider: { snapshot },
                dnsResolver: { _, _, _, _ in
                    PhysicalDNSLookupResult(interfaceName: "en0", dnsServer: "223.5.5.5", addresses: ["93.184.216.34"])
                },
                hopExecutor: { _, _ in
                    let hop = hopCounter.withLock { count -> Int in
                        count += 1
                        return count
                    }
                    return PhysicalDirectHTTPSFetcher.CurlHopResult(
                        statusCode: 302,
                        headers: ["location": "https://hop\(hop).example.com/sub"],
                        bodyData: Data()
                    )
                }
            )
            XCTFail("超过 5 跳重定向必须拒绝")
        } catch let error as PhysicalDirectHTTPSFetchError {
            XCTAssertEqual(error, .tooManyRedirects(limit: 5))
            XCTAssertEqual(hopCounter.withLock { $0 }, 6, "初始请求 + 5 次跳转后第 6 次仍 302 应立即中止")
        }
    }

    func testFetchTextBlocksRedirectToPrivateLoopbackAndFakeIP() async throws {
        let snapshot = Self.makePhysicalSnapshot()
        let dangerousTargets = [
            "http://127.0.0.1/admin",
            "http://192.168.1.1/router",
            "http://10.0.0.1/internal",
            "http://198.18.0.1/fakeip",
            "http://localhost:8080/secret",
        ]

        for target in dangerousTargets {
            let hopCount = OSAllocatedUnfairLock<Int>(initialState: 0)
            do {
                _ = try await PhysicalDirectHTTPSFetcher.fetchText(
                    from: XCTUnwrap(URL(string: "https://safe.example.com/sub?token=topsecret")),
                    userAgent: "Shadowrocket",
                    timeout: 10,
                    snapshotProvider: { snapshot },
                    dnsResolver: { _, _, _, _ in
                        PhysicalDNSLookupResult(interfaceName: "en0", dnsServer: "223.5.5.5", addresses: ["93.184.216.34"])
                    },
                    hopExecutor: { _, _ in
                        hopCount.withLock { $0 += 1 }
                        return PhysicalDirectHTTPSFetcher.CurlHopResult(
                            statusCode: 302,
                            headers: ["location": target],
                            bodyData: Data()
                        )
                    }
                )
                XCTFail("重定向到危险地址 \(target) 必须被拒绝")
            } catch let error as PhysicalDirectHTTPSFetchError {
                guard case .forbiddenHost = error else {
                    XCTFail("期望 forbiddenHost，实际收到：\(error)")
                    continue
                }
                XCTAssertEqual(hopCount.withLock { $0 }, 1, "拦截重定向目标前绝不发起第二跳连接")
                XCTAssertFalse(error.description.contains("topsecret"), "错误文案绝不能泄露订阅 token")
            }
        }
    }

    func testFetchTextRejectsPrivateOrMixedDNSResolutionSSRF() async throws {
        let snapshot = Self.makePhysicalSnapshot()
        let poisonedRecords: [[String]] = [
            ["127.0.0.1"],
            ["192.168.1.10"],
            ["198.18.0.5"],
            ["93.184.216.34", "10.0.0.8"],
        ]

        for addresses in poisonedRecords {
            let executed = OSAllocatedUnfairLock<Bool>(initialState: false)
            do {
                _ = try await PhysicalDirectHTTPSFetcher.fetchText(
                    from: XCTUnwrap(URL(string: "https://rebind.example.com/sub?token=my-secret-token")),
                    userAgent: "Shadowrocket",
                    timeout: 10,
                    snapshotProvider: { snapshot },
                    dnsResolver: { _, _, _, _ in
                        PhysicalDNSLookupResult(interfaceName: "en0", dnsServer: "223.5.5.5", addresses: addresses)
                    },
                    hopExecutor: { _, _ in
                        executed.withLock { $0 = true }
                        return PhysicalDirectHTTPSFetcher.CurlHopResult(statusCode: 200, headers: [:], bodyData: Data())
                    }
                )
                XCTFail("物理 DNS 返回 \(addresses) 必须按 Fail-Closed 拒绝")
            } catch let error as PhysicalDirectHTTPSFetchError {
                XCTAssertEqual(error, .forbiddenHost("rebind.example.com"))
                XCTAssertFalse(executed.withLock { $0 }, "DNS 校验未通过绝不能调用 curl")
                XCTAssertFalse(error.description.contains("my-secret-token"))
            }
        }
    }

    func testFetchTextAcceptsPublicLiteralIPv4WithoutDNSLookupAndFallsBackLatin1Decoding() async throws {
        let snapshot = Self.makePhysicalSnapshot()
        let dnsCalled = OSAllocatedUnfairLock<Bool>(initialState: false)
        // 包含非 UTF-8 字节（0xE9 = ISO-Latin-1 中的 é）
        let latin1Body = Data([0x73, 0x6F, 0x63, 0x6B, 0x73, 0x3A, 0x2F, 0x2F, 0xE9])

        let result = try await PhysicalDirectHTTPSFetcher.fetchText(
            from: XCTUnwrap(URL(string: "https://1.1.1.1/sub")),
            userAgent: "Shadowrocket",
            timeout: 10,
            snapshotProvider: { snapshot },
            dnsResolver: { _, _, _, _ in
                dnsCalled.withLock { $0 = true }
                return nil
            },
            hopExecutor: { request, _ in
                XCTAssertEqual(request.resolvedIP, "1.1.1.1")
                return PhysicalDirectHTTPSFetcher.CurlHopResult(
                    statusCode: 200,
                    headers: ["content-type": "text/plain"],
                    bodyData: latin1Body
                )
            }
        )

        XCTAssertFalse(dnsCalled.withLock { $0 }, "字面量公网 IPv4 无需发起 UDP DNS 查询")
        XCTAssertEqual(result.statusCode, 200)
        XCTAssertEqual(result.text, "socks://é")
    }

    func testFetchTextRejectsOversizedBodyAndMissingPhysicalInterface() async throws {
        let snapshot = Self.makePhysicalSnapshot()

        do {
            _ = try await PhysicalDirectHTTPSFetcher.fetchText(
                from: XCTUnwrap(URL(string: "https://sub.example.com/big")),
                userAgent: "Shadowrocket",
                timeout: 10,
                maxBytes: 16,
                snapshotProvider: { snapshot },
                dnsResolver: { _, _, _, _ in
                    PhysicalDNSLookupResult(interfaceName: "en0", dnsServer: "223.5.5.5", addresses: ["93.184.216.34"])
                },
                hopExecutor: { _, _ in
                    PhysicalDirectHTTPSFetcher.CurlHopResult(
                        statusCode: 200,
                        headers: [:],
                        bodyData: Data(repeating: 0x41, count: 32)
                    )
                }
            )
            XCTFail("超出 maxBytes 的响应体必须拒绝")
        } catch let error as PhysicalDirectHTTPSFetchError {
            XCTAssertEqual(error, .responseTooLarge(limit: 16))
        }

        let emptySnapshot = NetworkStateSnapshot(hasActiveTunnel: true)
        do {
            _ = try await PhysicalDirectHTTPSFetcher.fetchText(
                from: XCTUnwrap(URL(string: "https://sub.example.com/feed")),
                userAgent: "Shadowrocket",
                timeout: 10,
                snapshotProvider: { emptySnapshot }
            )
            XCTFail("缺少在线物理网卡时必须抛出 noPhysicalInterface")
        } catch let error as PhysicalDirectHTTPSFetchError {
            XCTAssertEqual(error, .noPhysicalInterface)
        }
    }

    func testNewErrorCasesExposeDistinctSanitizedDescriptions() throws {
        let configError = PhysicalDirectHTTPSFetchError.invalidRequestConfiguration
        XCTAssertNotEqual(configError, .invalidInterfaceName("en0"))
        XCTAssertFalse(configError.description.isEmpty)

        let readError = PhysicalDirectHTTPSFetchError.responseBodyReadFailed("Permission denied")
        XCTAssertTrue(readError.description.contains("Permission denied"))

        // 校验 curl 参数构造层纵深防御：合法网卡名但主机名含非法下划线或输出路径为空时应返回 nil
        let validURL = try XCTUnwrap(URL(string: "https://sub.example.com/feed"))
        XCTAssertNil(
            PhysicalDirectHTTPSFetcher.buildCurlArguments(
                url: validURL,
                host: "bad_host.example.com",
                port: 443,
                resolvedIP: "93.184.216.34",
                interfaceName: "en0",
                userAgent: "Shadowrocket",
                timeout: 10,
                maxBytes: 1024,
                headersFilePath: "/tmp/h.txt",
                bodyFilePath: "/tmp/b.bin"
            )
        )
        XCTAssertNil(
            PhysicalDirectHTTPSFetcher.buildCurlArguments(
                url: validURL,
                host: "sub.example.com",
                port: 443,
                resolvedIP: "93.184.216.34",
                interfaceName: "en0",
                userAgent: "Shadowrocket",
                timeout: 10,
                maxBytes: 1024,
                headersFilePath: "",
                bodyFilePath: "/tmp/b.bin"
            )
        )
    }

    func testCreatePrivateEmptyFileThrowsSanitizedLocalizedError() throws {
        let missingParent = FileManager.default.temporaryDirectory
            .appendingPathComponent("safarier-missing-secret-dir-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("body.bin")
        do {
            try PhysicalDirectHTTPSFetcher.createPrivateEmptyFile(at: missingParent)
            XCTFail("父目录不存在时必须抛错")
        } catch let error as PhysicalDirectHTTPSFetchError {
            guard case .curlLaunchFailed(let detail) = error else {
                return XCTFail("预期 curlLaunchFailed，实际为 \(error)")
            }
            XCTAssertTrue(detail.contains("errno=\(ENOENT)"), "错误详情应包含准确 POSIX ENOENT，实际：\(detail)")
            XCTAssertFalse(detail.contains("safarier-missing-secret-dir"), "错误详情不得泄露完整临时路径")
            XCTAssertFalse(detail.contains("body.bin"), "错误详情不得泄露临时文件名")
        }
    }
}
