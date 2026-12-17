import Foundation
import os
import XCTest
@testable import SafarierNetwork

final class SubscriptionFetcherTests: XCTestCase {
    func testFetchParsesClashResponseDespiteURIClientUserAgent() async throws {
        let (fetcher, url) = makeFetcher(format: "clash")
        let result = try await fetcher.fetchResult(from: url)
        XCTAssertEqual(result.nodes.count, 1)
        XCTAssertEqual(result.nodes.first?.type.rawValue, "hysteria2")
        XCTAssertEqual(result.nodes.first?.parameters["server_ports"], "20000:30000,443:443")
        XCTAssertEqual(requests(for: url).map(\.route), ["system"])
    }

    func testFetchSendsClientUserAgentAndParsesSubscription() async throws {
        let (fetcher, url) = makeFetcher()
        let result = try await fetcher.fetchResult(from: url)

        XCTAssertEqual(result.nodes.count, 1)
        XCTAssertEqual(result.nodes.first?.server, "proxy.example")
        XCTAssertEqual(result.nodes.first?.serverPort, 1080)
        XCTAssertEqual(requests(for: url).map(\.route), ["system"])
        XCTAssertEqual(requests(for: url).first?.request.value(forHTTPHeaderField: "User-Agent"), "Shadowrocket")
    }

    func testForbiddenResponseAutomaticallyRetriesDirectWithSameRequest() async throws {
        let (fetcher, url) = makeFetcher(system: "403", timeout: 12)
        let result = try await fetcher.fetchResult(from: url)

        XCTAssertEqual(result.nodes.count, 1)
        XCTAssertEqual(result.nodes.first?.server, "proxy.example")
        let attempts = requests(for: url)
        XCTAssertEqual(attempts.map(\.route), ["system", "direct"])
        for attempt in attempts {
            XCTAssertEqual(attempt.request.url, url, "直连重试保留原始订阅地址和认证参数")
            XCTAssertEqual(attempt.request.value(forHTTPHeaderField: "User-Agent"), "Shadowrocket")
            XCTAssertEqual(attempt.request.timeoutInterval, 12)
        }
    }

    func testDirectRetryParsesClashSubscription() async throws {
        let (fetcher, url) = makeFetcher(system: "403", format: "clash")
        let result = try await fetcher.fetchResult(from: url)

        XCTAssertEqual(result.nodes.count, 1)
        XCTAssertEqual(result.nodes.first?.type.rawValue, "hysteria2")
        XCTAssertEqual(result.nodes.first?.parameters["server_ports"], "20000:30000,443:443")
        XCTAssertEqual(requests(for: url).map(\.route), ["system", "direct"])
    }

    func testDirectRetryParsesSubscriptionWithShadowrocketStatusHeader() async throws {
        let (fetcher, url) = makeFetcher(system: "403", format: "shadowrocket")
        let result = try await fetcher.fetchResult(from: url)

        XCTAssertEqual(result.nodes.count, 1)
        XCTAssertEqual(result.nodes.first?.server, "proxy.example")
        XCTAssertEqual(requests(for: url).map(\.route), ["system", "direct"])
    }

    func testSkippedHysteriaNodesAutomaticallyRequestCompleteClashFormat() async throws {
        let (fetcher, url) = makeFetcher(format: "mixed-hysteria")
        let result = try await fetcher.fetchResult(from: url)

        XCTAssertEqual(result.nodes.map(\.name), ["Example", "Hysteria"])
        XCTAssertEqual(result.nodes.map(\.type.rawValue), ["socks", "hysteria2"])
        XCTAssertTrue(result.skippedSchemes.isEmpty)
        let hysteria = try XCTUnwrap(result.nodes.last)
        XCTAssertEqual(hysteria.parameters["server_ports"], "20000:30000")
        XCTAssertEqual(hysteria.parameters["obfs-password"], "sample-obfs")
        XCTAssertEqual(hysteria.parameters["insecure"], "0")
        XCTAssertEqual(requests(for: url).map(\.route), ["system", "system"])
        XCTAssertEqual(requests(for: url).map { $0.request.value(forHTTPHeaderField: "User-Agent") }, ["Shadowrocket", "ClashMeta"])
    }

    func testFormatNegotiationReusesSuccessfulDirectRouteAndOriginalURL() async throws {
        let (fetcher, url) = makeFetcher(system: "403", format: "mixed-hysteria", timeout: 12)
        let result = try await fetcher.fetchResult(from: url)

        XCTAssertEqual(result.nodes.count, 2)
        XCTAssertTrue(result.skippedSchemes.isEmpty)
        let attempts = requests(for: url)
        XCTAssertEqual(attempts.map(\.route), ["system", "direct", "direct"])
        XCTAssertEqual(attempts.map { $0.request.value(forHTTPHeaderField: "User-Agent") }, ["Shadowrocket", "Shadowrocket", "ClashMeta"])
        for attempt in attempts {
            XCTAssertEqual(attempt.request.url, url)
            XCTAssertEqual(attempt.request.timeoutInterval, 12)
        }
    }

    func testHysteriaOnlyFeedAutomaticallyRequestsClashFormat() async throws {
        let (fetcher, url) = makeFetcher(format: "all-hysteria")
        let result = try await fetcher.fetchResult(from: url)

        XCTAssertEqual(result.nodes.map(\.type.rawValue), ["hysteria2"])
        XCTAssertTrue(result.skippedSchemes.isEmpty)
        XCTAssertEqual(requests(for: url).count, 2)
    }

    func testIncompleteOrDifferentClashFeedKeepsOriginalNodesAndSkipCounts() async throws {
        for alternative in ["incomplete", "drops-original", "renames-original", "changes-credentials", "legacy"] {
            let (fetcher, url) = makeFetcher(format: "mixed-hysteria", alternative: alternative)
            let result = try await fetcher.fetchResult(from: url)

            XCTAssertEqual(result.nodes.map(\.name), ["Example"], alternative)
            XCTAssertEqual(result.skippedSchemes, ["hysteria2": 1], alternative)
            XCTAssertEqual(requests(for: url).count, 2, "格式协商只请求一次")
        }
    }

    func testUnavailableClashFormatKeepsSuccessfullyFetchedNodes() async throws {
        for outcome in ["500", "timeout"] {
            let (fetcher, url) = makeFetcher(format: "mixed-hysteria", clash: outcome)
            let result = try await fetcher.fetchResult(from: url)

            XCTAssertEqual(result.nodes.map(\.name), ["Example"])
            XCTAssertEqual(result.skippedSchemes, ["hysteria2": 1])
            XCTAssertEqual(requests(for: url).count, 2)
        }
    }

    func testCancellationDuringFormatNegotiationIsNotReportedAsPartialSuccess() async throws {
        let (fetcher, url) = makeFetcher(format: "mixed-hysteria", clash: "cancelled")
        do {
            _ = try await fetcher.fetchResult(from: url)
            XCTFail("取消格式协商时不应返回部分成功")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .cancelled)
        }
        XCTAssertEqual(requests(for: url).count, 2)
    }

    func testUnsupportedTypesWithoutClashSupportDoNotTriggerFormatNegotiation() async throws {
        let (fetcher, url) = makeFetcher(format: "mixed-tuic")
        let result = try await fetcher.fetchResult(from: url)

        XCTAssertEqual(result.nodes.count, 1)
        XCTAssertEqual(result.skippedSchemes, ["tuic": 1])
        XCTAssertEqual(requests(for: url).map(\.route), ["system"])
    }

    func testOtherHTTPFailuresDoNotRetryDirect() async throws {
        for status in [401, 404, 429, 500] {
            let (fetcher, url) = makeFetcher(system: String(status))
            do {
                _ = try await fetcher.fetchResult(from: url)
                XCTFail("HTTP \(status) 应保留错误")
            } catch {
                XCTAssertEqual(error as? SubscriptionFetchError, .invalidHTTPStatus(status))
            }
            XCTAssertEqual(requests(for: url).map(\.route), ["system"])
        }
    }

    func testFailedDirectResponseStopsAfterOneRetry() async throws {
        for status in [401, 403, 500] {
            let (fetcher, url) = makeFetcher(system: "403", direct: String(status))
            do {
                _ = try await fetcher.fetchResult(from: url)
                XCTFail("直连失败时不应继续重试")
            } catch {
                XCTAssertEqual(error as? SubscriptionFetchError, .invalidHTTPStatus(status))
            }
            XCTAssertEqual(requests(for: url).map(\.route), ["system", "direct"])
        }
    }

    func testTransportErrorsIncludingCancellationDoNotRetryDirect() async throws {
        for (outcome, code) in [("cancelled", URLError.cancelled), ("timeout", URLError.timedOut)] {
            let (fetcher, url) = makeFetcher(system: outcome)
            do {
                _ = try await fetcher.fetchResult(from: url)
                XCTFail("网络错误应原样返回")
            } catch {
                XCTAssertEqual((error as? URLError)?.code, code)
            }
            XCTAssertEqual(requests(for: url).map(\.route), ["system"])
        }
    }

    func testDirectTransportFailureDoesNotStartAnotherRequest() async throws {
        let (fetcher, url) = makeFetcher(system: "403", direct: "timeout")
        do {
            _ = try await fetcher.fetchResult(from: url)
            XCTFail("直连超时应返回错误")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .timedOut)
        }
        XCTAssertEqual(requests(for: url).map(\.route), ["system", "direct"])
    }

    func testCancelledTaskDoesNotStartSubscriptionRequest() async throws {
        let (fetcher, url) = makeFetcher(system: "403")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await fetcher.fetchResult(from: url)
        }
        do {
            _ = try await task.value
            XCTFail("已取消的操作不应拉取订阅")
        } catch is CancellationError {
            XCTAssertTrue(requests(for: url).isEmpty)
        }
    }

    // MARK: - 双通道 3 秒错峰竞速测试（S4 / S8）

    func testNoProxyAndNoTunnelUsesPrimaryOnlyWithoutPhysicalBackup() async throws {
        let primaryCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let backupCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let url = try XCTUnwrap(URL(string: "https://sub.example.com/feed?token=secret"))

        let fetcher = SubscriptionFetcher(
            timeout: 10,
            staggerDelay: 0.05,
            snapshotProvider: { NetworkStateSnapshot(hasActiveTunnel: false, hasActiveSystemProxy: false) },
            systemFetcher: { _, _, _ in
                primaryCalls.withLock { $0 += 1 }
                return (text: "socks://primary.example:1080#PrimaryNode", statusCode: 200, headers: [:])
            },
            physicalDirectFetcher: { _, _, _ in
                backupCalls.withLock { $0 += 1 }
                return (text: "socks://backup.example:1080#BackupNode", statusCode: 200, headers: [:])
            }
        )

        let result = try await fetcher.fetchResult(from: url)
        XCTAssertEqual(result.nodes.map(\.name), ["PrimaryNode"])
        XCTAssertEqual(primaryCalls.withLock { $0 }, 1)
        XCTAssertEqual(backupCalls.withLock { $0 }, 0, "无系统代理与无 TUN 时绝不应触发物理直连备路")
    }

    func testActiveTunnelFastPrimarySuccessNeverTriggersPhysicalBackup() async throws {
        let primaryCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let backupCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let url = try XCTUnwrap(URL(string: "https://sub.example.com/feed"))

        let fetcher = SubscriptionFetcher(
            timeout: 10,
            staggerDelay: 0.2,
            snapshotProvider: { NetworkStateSnapshot(hasActiveTunnel: true) },
            systemFetcher: { _, _, _ in
                primaryCalls.withLock { $0 += 1 }
                return (text: "socks://fast.example:1080#FastPrimary", statusCode: 200, headers: [:])
            },
            physicalDirectFetcher: { _, _, _ in
                backupCalls.withLock { $0 += 1 }
                return (text: "socks://backup.example:1080#BackupNode", statusCode: 200, headers: [:])
            }
        )

        let result = try await fetcher.fetchResult(from: url)
        XCTAssertEqual(result.nodes.map(\.name), ["FastPrimary"])
        XCTAssertEqual(primaryCalls.withLock { $0 }, 1)
        XCTAssertEqual(backupCalls.withLock { $0 }, 0, "主路快速返回有效节点时备路绝不应被触发")
    }

    func testPrimary403OrNetworkErrorImmediatelyTriggersPhysicalBackupWithoutWaitingFullStagger() async throws {
        let url = try XCTUnwrap(URL(string: "https://sub.example.com/feed"))

        for mode in ["403", "networkError"] {
            let backupCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
            let fetcher = SubscriptionFetcher(
                timeout: 10,
                staggerDelay: 2.0,
                snapshotProvider: { NetworkStateSnapshot(hasActiveSystemProxy: true) },
                systemFetcher: { _, _, _ in
                    if mode == "403" {
                        return (text: "Forbidden", statusCode: 403, headers: [:])
                    }
                    throw URLError(.cannotConnectToHost)
                },
                physicalDirectFetcher: { _, _, _ in
                    backupCalls.withLock { $0 += 1 }
                    return (text: "socks://physical.example:1080#PhysicalDirect", statusCode: 200, headers: [:])
                }
            )

            let start = ProcessInfo.processInfo.systemUptime
            let result = try await fetcher.fetchResult(from: url)
            let elapsed = ProcessInfo.processInfo.systemUptime - start

            XCTAssertEqual(result.nodes.map(\.name), ["PhysicalDirect"], mode)
            XCTAssertEqual(backupCalls.withLock { $0 }, 1, mode)
            XCTAssertLessThan(elapsed, 1.0, "\(mode) 失败时必须不等满 staggerDelay 立刻切换物理直连备路")
        }
    }

    func testHangingPrimaryStartsBackupAfterStaggerAndCancelsPrimaryWhenBackupWins() async throws {
        let primaryCancelled = OSAllocatedUnfairLock<Bool>(initialState: false)
        let backupCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let url = try XCTUnwrap(URL(string: "https://sub.example.com/slow"))

        let fetcher = SubscriptionFetcher(
            timeout: 10,
            staggerDelay: 0.05,
            snapshotProvider: { NetworkStateSnapshot(hasActiveTunnel: true) },
            systemFetcher: { _, _, _ in
                do {
                    try await Task.sleep(nanoseconds: 10_000_000_000)
                } catch {
                    primaryCancelled.withLock { $0 = true }
                    throw error
                }
                return (text: "socks://late.example:1080#LatePrimary", statusCode: 200, headers: [:])
            },
            physicalDirectFetcher: { _, _, _ in
                backupCalls.withLock { $0 += 1 }
                return (text: "socks://physical.example:1080#PhysicalWinner", statusCode: 200, headers: [:])
            }
        )

        let start = ProcessInfo.processInfo.systemUptime
        let result = try await fetcher.fetchResult(from: url)
        let elapsed = ProcessInfo.processInfo.systemUptime - start

        XCTAssertEqual(result.nodes.map(\.name), ["PhysicalWinner"])
        XCTAssertEqual(backupCalls.withLock { $0 }, 1)
        XCTAssertTrue(primaryCancelled.withLock { $0 }, "备路率先胜出时必须立即取消挂起的主路任务")
        XCTAssertLessThan(elapsed, 1.5)
    }

    func testPrimaryHTTP200CloudflareChallengeOrEmptyFeedFallsBackToPhysicalBackup() async throws {
        let url = try XCTUnwrap(URL(string: "https://sub.example.com/cf"))
        let invalidBodies = [
            "<!DOCTYPE html><html><head><title>Just a moment...</title></head><body>Cloudflare</body></html>",
            "# empty comment only\n   ",
        ]

        for body in invalidBodies {
            let backupCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
            let fetcher = SubscriptionFetcher(
                timeout: 10,
                staggerDelay: 2.0,
                snapshotProvider: { NetworkStateSnapshot(hasActiveTunnel: true) },
                systemFetcher: { _, _, _ in
                    (text: body, statusCode: 200, headers: ["content-type": "text/html"])
                },
                physicalDirectFetcher: { _, _, _ in
                    backupCalls.withLock { $0 += 1 }
                    return (text: "socks://physical.example:1080#RealNode", statusCode: 200, headers: [:])
                }
            )

            let start = ProcessInfo.processInfo.systemUptime
            let result = try await fetcher.fetchResult(from: url)
            let elapsed = ProcessInfo.processInfo.systemUptime - start

            XCTAssertEqual(result.nodes.map(\.name), ["RealNode"])
            XCTAssertEqual(backupCalls.withLock { $0 }, 1)
            XCTAssertLessThan(elapsed, 1.0, "主路返回 HTTP 200 拦截页/空订阅解析出 0 节点后应立刻切备路")
        }
    }

    func testBlockedPhysicalBackupAllowsSlowerVPNPrimaryToWin() async throws {
        let backupCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let url = try XCTUnwrap(URL(string: "https://overseas.example.com/sub"))

        let fetcher = SubscriptionFetcher(
            timeout: 10,
            staggerDelay: 0.05,
            snapshotProvider: { NetworkStateSnapshot(hasActiveTunnel: true) },
            systemFetcher: { _, _, _ in
                try await Task.sleep(nanoseconds: 150_000_000)
                return (text: "socks://vpn.example:1080#VPNWinner", statusCode: 200, headers: [:])
            },
            physicalDirectFetcher: { _, _, _ in
                backupCalls.withLock { $0 += 1 }
                throw PhysicalDirectHTTPSFetchError.curlTimedOut
            }
        )

        let result = try await fetcher.fetchResult(from: url)
        XCTAssertEqual(result.nodes.map(\.name), ["VPNWinner"])
        XCTAssertEqual(backupCalls.withLock { $0 }, 1, "备路被墙失败不应中断仍在经 VPN 拉取的主路")
    }

    func testPhysicalBackupNegotiatesClashMetaWhenHysteriaOnly() async throws {
        let backupUserAgents = OSAllocatedUnfairLock<[String]>(initialState: [])
        let url = try XCTUnwrap(URL(string: "https://sub.example.com/hy2"))

        let fetcher = SubscriptionFetcher(
            timeout: 10,
            staggerDelay: 2.0,
            snapshotProvider: { NetworkStateSnapshot(hasActiveTunnel: true) },
            systemFetcher: { _, _, _ in
                (text: "Forbidden", statusCode: 403, headers: [:])
            },
            physicalDirectFetcher: { _, userAgent, _ in
                backupUserAgents.withLock { $0.append(userAgent) }
                if userAgent == "ClashMeta" {
                    let yaml = """
                    proxies:
                      - {name: PhysicalHy2, type: hysteria2, server: h.example, port: 443, password: pw, sni: h.example}
                    """
                    return (text: yaml, statusCode: 200, headers: [:])
                }
                return (text: "hysteria2://pw@h.example:443#PhysicalHy2", statusCode: 200, headers: [:])
            }
        )

        let result = try await fetcher.fetchResult(from: url)
        XCTAssertEqual(result.nodes.map(\.name), ["PhysicalHy2"])
        XCTAssertEqual(backupUserAgents.withLock { $0 }, ["Shadowrocket", "ClashMeta"])
    }

    func testBothRoutesFailureThrowsSanitizedErrorWithoutLeakingSubscriptionToken() async throws {
        let secretURL = try XCTUnwrap(URL(string: "https://sub.example.com/api/v1/subscribe?token=super-secret-token-999&flag=1"))
        let urlErrorWithSecret = URLError(
            .timedOut,
            userInfo: [
                NSURLErrorFailingURLStringErrorKey: secretURL.absoluteString,
                NSLocalizedDescriptionKey: "The request to \(secretURL.absoluteString) timed out.",
            ]
        )

        let fetcher = SubscriptionFetcher(
            timeout: 10,
            staggerDelay: 0.05,
            snapshotProvider: { NetworkStateSnapshot(hasActiveTunnel: true) },
            systemFetcher: { _, _, _ in
                throw urlErrorWithSecret
            },
            physicalDirectFetcher: { _, _, _ in
                (text: "<html>Just a moment...</html>", statusCode: 200, headers: [:])
            }
        )

        do {
            _ = try await fetcher.fetchResult(from: secretURL)
            XCTFail("双路均失败或解析出 0 节点时必须抛出聚合错误")
        } catch let error as SubscriptionDualRouteFetchError {
            let text = error.description + " " + (error.errorDescription ?? "")
            XCTAssertFalse(text.contains("super-secret-token-999"), "错误文案严禁泄露订阅 token 参数")
            XCTAssertFalse(text.contains("token="), "错误文案严禁泄露查询参数")
            XCTAssertFalse(error.systemReason.isEmpty)
            XCTAssertFalse(error.physicalDirectReason.isEmpty)
        }
    }

    func testExternalTaskCancellationCancelsBothRoutesAndThrowsCancellationError() async throws {
        let primaryStarted = OSAllocatedUnfairLock<Bool>(initialState: false)
        let backupStarted = OSAllocatedUnfairLock<Bool>(initialState: false)
        let primaryCancelled = OSAllocatedUnfairLock<Bool>(initialState: false)
        let backupCancelled = OSAllocatedUnfairLock<Bool>(initialState: false)
        let url = try XCTUnwrap(URL(string: "https://sub.example.com/cancel-race"))

        let fetcher = SubscriptionFetcher(
            timeout: 10,
            staggerDelay: 0.03,
            snapshotProvider: { NetworkStateSnapshot(hasActiveTunnel: true) },
            systemFetcher: { _, _, _ in
                primaryStarted.withLock { $0 = true }
                do {
                    try await Task.sleep(nanoseconds: 10_000_000_000)
                } catch {
                    primaryCancelled.withLock { $0 = true }
                    throw error
                }
                return (text: "socks://a.example:1080#A", statusCode: 200, headers: [:])
            },
            physicalDirectFetcher: { _, _, _ in
                backupStarted.withLock { $0 = true }
                do {
                    try await Task.sleep(nanoseconds: 10_000_000_000)
                } catch {
                    backupCancelled.withLock { $0 = true }
                    throw error
                }
                return (text: "socks://b.example:1080#B", statusCode: 200, headers: [:])
            }
        )

        let task = Task {
            try await fetcher.fetchResult(from: url)
        }

        // 等待两路均已拉起后再从外部取消整个 Task。
        let waitDeadline = ProcessInfo.processInfo.systemUptime + 2.0
        while ProcessInfo.processInfo.systemUptime < waitDeadline {
            if primaryStarted.withLock({ $0 }) && backupStarted.withLock({ $0 }) {
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(primaryStarted.withLock { $0 }, "主路应已启动")
        XCTAssertTrue(backupStarted.withLock { $0 }, "错峰时间后备路应已启动")

        task.cancel()

        do {
            _ = try await task.value
            XCTFail("外部取消后应抛出 CancellationError")
        } catch is CancellationError {
            XCTAssertTrue(primaryCancelled.withLock { $0 }, "外部取消时主路必须被取消")
            XCTAssertTrue(backupCancelled.withLock { $0 }, "外部取消时备路必须被取消")
        }
    }

    private func requests(for url: URL) -> [SubscriptionRequestRecorder.Attempt] {
        SubscriptionResponseProtocol.recorder.requests(for: url)
    }

    private func makeFetcher(system: String = "200", direct: String = "200", format: String = "base64",
                             timeout: TimeInterval = 30, clash: String = "200", alternative: String = "complete") -> (SubscriptionFetcher, URL) {
        var components = URLComponents(string: "https://subscription-fetch.invalid/\(format)")!
        components.queryItems = [
            URLQueryItem(name: "token", value: "test-token"),
            URLQueryItem(name: "id", value: UUID().uuidString),
            URLQueryItem(name: "system", value: system),
            URLQueryItem(name: "direct", value: direct),
            URLQueryItem(name: "clash", value: clash),
            URLQueryItem(name: "alternative", value: alternative),
        ]
        let url = components.url!
        let systemConfiguration = URLSessionConfiguration.ephemeral
        systemConfiguration.protocolClasses = [SubscriptionResponseProtocol.self]
        let directConfiguration = URLSessionConfiguration.ephemeral
        directConfiguration.protocolClasses = [DirectSubscriptionResponseProtocol.self]
        let systemSession = URLSession(configuration: systemConfiguration)
        let directSession = URLSession(configuration: directConfiguration)
        addTeardownBlock {
            systemSession.invalidateAndCancel()
            directSession.invalidateAndCancel()
            SubscriptionResponseProtocol.recorder.remove(url)
        }
        return (SubscriptionFetcher(timeout: timeout, session: systemSession, directSession: directSession), url)
    }
}

/// 使用独立会话模拟两条网络路径，避免依赖系统代理或全局注册 URLProtocol。
private class SubscriptionResponseProtocol: URLProtocol {
    static let recorder = SubscriptionRequestRecorder()
    class var route: String { "system" }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "subscription-fetch.invalid"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let route = type(of: self).route
        Self.recorder.append(request, route: route)
        let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let agent = request.value(forHTTPHeaderField: "User-Agent")
        let outcome = query.first { $0.name == (agent == "ClashMeta" ? "clash" : route) }?.value ?? "200"
        if let code = ["cancelled": URLError.cancelled, "timeout": URLError.timedOut][outcome] {
            client?.urlProtocol(self, didFailWithError: URLError(code))
            return
        }
        let status = Int(outcome) ?? 200
        let recognized = agent == "Shadowrocket"
        let hysteria = "hysteria2://pw@h.example:443#Hysteria"
        var links = "socks://proxy.example:1080#Example"
        if request.url?.path == "/all-hysteria" { links = hysteria }
        if request.url?.path == "/mixed-hysteria" { links += "\n" + hysteria }
        if request.url?.path == "/mixed-tuic" { links += "\ntuic://uuid:pw@t.example:443#TUIC" }
        let text: String
        if status != 200 {
            text = " "
        } else if agent == "ClashMeta" {
            let original = "  - {name: Example, type: socks5, server: proxy.example, port: 1080}\n"
            let alternative = query.first { $0.name == "alternative" }?.value ?? "complete"
            var yaml = "proxies:\n" + (request.url?.path == "/all-hysteria" ? "" : original) +
                "  - {name: Hysteria, type: hysteria2, server: h.example, ports: '20000-30000', password: pw, sni: h.example, skip-cert-verify: false, obfs: salamander, obfs-password: sample-obfs}\n"
            switch alternative {
            case "incomplete": yaml = "proxies:\n" + original
            case "drops-original": yaml = yaml.replacingOccurrences(of: "server: proxy.example", with: "server: other.example")
            case "renames-original": yaml = yaml.replacingOccurrences(of: "name: Example", with: "name: Renamed")
            case "changes-credentials": yaml = yaml.replacingOccurrences(of: "port: 1080", with: "port: 1080, username: other")
            case "legacy": yaml = Data(links.utf8).base64EncodedString()
            default: break
            }
            text = yaml
        } else if request.url?.path == "/clash" {
            text = ClashSubscriptionParserTests.subscription
        } else if recognized {
            let header = request.url?.path == "/shadowrocket" ? "STATUS=🚀↑:1GB,↓:2GB,TOT:100GB\n" : ""
            text = Data((header + links).utf8).base64EncodedString()
        } else {
            text = "请先下载安装客户端，通过客户端订阅这个网址。"
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status,
                                       httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(text.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class DirectSubscriptionResponseProtocol: SubscriptionResponseProtocol {
    override class var route: String { "direct" }
}

private final class SubscriptionRequestRecorder: @unchecked Sendable {
    struct Attempt {
        let route: String
        let request: URLRequest
    }

    private let lock = NSLock()
    private var attempts: [URL: [Attempt]] = [:]

    func append(_ request: URLRequest, route: String) {
        lock.lock()
        defer { lock.unlock() }
        attempts[request.url!, default: []].append(Attempt(route: route, request: request))
    }

    func requests(for url: URL) -> [Attempt] {
        lock.lock()
        defer { lock.unlock() }
        return attempts[url] ?? []
    }

    func remove(_ url: URL) {
        lock.lock()
        defer { lock.unlock() }
        attempts[url] = nil
    }
}
