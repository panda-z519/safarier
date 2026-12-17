import Foundation
import Darwin
import XCTest
import SafarierCore
@testable import SafarierNetwork

final class ProxyRemoteTextFetcherTests: XCTestCase {
    // MARK: - URL 协议与 SSRF 校验

    func testValidateRemoteURLAllowsPublicHTTPAndHTTPS() throws {
        let allowedURLs = [
            "https://greasyfork.org/scripts/12345.user.js",
            "http://example.com/path/script.js?v=1",
            "https://8.8.8.8/script.user.js",
            "https://1.1.1.1/script.user.js",
            "https://[2606:4700:4700::1111]/script.user.js",
            "http://172.15.255.255/boundary-low.js",
            "http://172.32.0.1/boundary-high.js",
            "http://100.63.255.255/cgnat-boundary-low.js",
            "http://100.128.0.1/cgnat-boundary-high.js",
            "http://198.17.255.255/bench-boundary-low.js",
            "http://198.20.0.1/bench-boundary-high.js",
            "http://192.169.0.1/public.js",
            "https://[64:ff9b::8.8.8.8]/nat64-public.js",
            "https://example.local.com/script.js",
            "https://notlocalhost.example/script.js",
        ]
        for raw in allowedURLs {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertNoThrow(try ProxyRemoteTextFetcher.validateRemoteURL(url), "合法公网地址不应被拦截：\(raw)")
        }
    }

    func testValidateRemoteURLRejectsNonHTTPSchemes() throws {
        let rejectedSchemes = [
            "file:///etc/passwd",
            "ftp://example.com/script.js",
            "gopher://example.com/1",
            "data:text/plain;base64,SGVsbG8=",
            "javascript:alert(1)",
            "safari-extension://abc/script.js",
        ]
        for raw in rejectedSchemes {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertThrowsError(try ProxyRemoteTextFetcher.validateRemoteURL(url), "非法协议必须被拦截：\(raw)") { error in
                guard case ProxyRemoteTextFetchError.invalidURLScheme = error else {
                    return XCTFail("期望 invalidURLScheme，实际：\(error)")
                }
            }
        }
    }

    func testValidateRemoteURLRejectsSSRFHostsAndPrivateIPRanges() throws {
        let forbiddenURLs = [
            // localhost 与 .local
            "http://localhost/secret",
            "https://LOCALHOST./secret",
            "http://sub.localhost/secret",
            "http://my-mac.local/secret",
            "https://printer.local./secret",
            "http://localhost.localdomain/secret",
            // 0.0.0.0 与 IPv4 回环（含简写/十六进制/十进制/八进制绕过形式）
            "http://0.0.0.0/",
            "http://127.0.0.1/admin",
            "http://127.255.255.254/admin",
            "http://127.1/admin",
            "http://0x7f000001/admin",
            "http://2130706433/admin",
            "http://0177.0.0.1/admin",
            // IPv4 私网、CGNAT、Fake-IP、组播与保留段
            "http://10.0.0.1/",
            "http://10.255.255.255/",
            "http://100.64.0.1/",
            "http://100.127.255.254/",
            "http://172.16.0.1/",
            "http://172.31.255.255/",
            "http://192.168.0.1/",
            "http://192.168.255.255/",
            "http://198.18.0.1/",
            "http://198.19.255.254/",
            "http://169.254.169.254/latest/meta-data/",
            "http://224.0.0.1/",
            "http://239.255.255.255/",
            "http://240.0.0.1/",
            "http://255.255.255.255/",
            // IPv6 未指定、回环、ULA、链路本地、组播、IPv4 映射与 NAT64
            "http://[::]/",
            "http://[::1]/",
            "http://[fc00::1]/",
            "http://[fd12:3456:789a::1]/",
            "http://[fe80::1]/",
            "http://[febf::1]/",
            "http://[fe80::1%25en0]/",
            "http://[ff02::1]/",
            "http://[ff00::1]/",
            "http://[::ffff:127.0.0.1]/",
            "http://[::ffff:10.0.0.1]/",
            "http://[::ffff:100.64.0.1]/",
            "http://[::ffff:172.16.0.5]/",
            "http://[::ffff:192.168.1.1]/",
            "http://[::ffff:198.18.0.1]/",
            "http://[::ffff:169.254.169.254]/",
            "http://[::ffff:224.0.0.1]/",
            "http://[::ffff:255.255.255.255]/",
            "http://[64:ff9b::127.0.0.1]/",
            "http://[64:ff9b::10.0.0.1]/",
            "http://[64:ff9b::100.64.0.1]/",
            "http://[64:ff9b::169.254.169.254]/",
            "http://[64:ff9b::198.18.0.1]/",
            "http://[64:ff9b:1::1]/",
        ]
        for raw in forbiddenURLs {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertThrowsError(try ProxyRemoteTextFetcher.validateRemoteURL(url), "SSRF 目标必须被拦截：\(raw)") { error in
                guard case ProxyRemoteTextFetchError.forbiddenHost = error else {
                    return XCTFail("期望 forbiddenHost（\(raw)），实际：\(error)")
                }
            }
        }
    }

    // MARK: - Fail-Closed 策略

    func testFailClosedWhenProxyMissingAndBypassSystemProxyIsTrue() async throws {
        let url = try XCTUnwrap(URL(string: "https://example.invalid/script.user.js"))
        do {
            _ = try await ProxyRemoteTextFetcher.fetchText(
                from: url,
                proxy: nil,
                password: nil,
                bypassSystemProxy: true
            )
            XCTFail("bypassSystemProxy == true 且无代理时必须 Fail-Closed 拒绝")
        } catch let error as ProxyRemoteTextFetchError {
            XCTAssertEqual(error, .proxyRequiredFailClosed)
        }
    }

    // MARK: - curl 参数与 stdin 配置安全

    func testCurlArgumentsAndConfigIsolateCredentialsAndRestrictRedirectProtocols() throws {
        let args = ProxyRemoteTextFetcher.curlArguments(maxBytes: 2048, timeout: 15)
        XCTAssertEqual(args.first, "-q", "-q 必须在第一位以跳过 ~/.curlrc")
        XCTAssertFalse(args.contains("-L"), "严禁传入 -L 让 curl 自动重定向绕过 SSRF 校验")
        XCTAssertFalse(args.contains("--location"))
        XCTAssertFalse(args.contains("--max-redirs"))
        XCTAssertTrue(args.contains("-K"))
        XCTAssertTrue(args.contains("-"))
        XCTAssertTrue(args.contains("--proto"))
        XCTAssertTrue(args.contains("--proto-redir"))
        XCTAssertTrue(args.contains("=http,https"))
        XCTAssertTrue(args.contains("--max-filesize"))
        XCTAssertTrue(args.contains("2048"))
        XCTAssertFalse(args.contains { $0.contains("proxy") || $0.contains("@") || $0.contains("secret") })

        let argsWithMeta = ProxyRemoteTextFetcher.curlArguments(
            maxBytes: 2048,
            timeout: 15,
            metaFilePath: "/tmp/safarier-meta.tmp"
        )
        XCTAssertEqual(argsWithMeta.first, "-q")
        XCTAssertTrue(argsWithMeta.contains("--write-out"))
        XCTAssertTrue(argsWithMeta.contains { $0.contains("/tmp/safarier-meta.tmp") && $0.contains("%{http_code}") && $0.contains("%{redirect_url}") })
        XCTAssertFalse(argsWithMeta.contains("-L"))
        XCTAssertFalse(argsWithMeta.contains("-D"))

        let url = try XCTUnwrap(URL(string: "https://example.invalid/userscript.js"))
        let proxy = ProxySettings(
            name: "p",
            kind: .socks5,
            host: "2001:db8::1",
            port: 1080,
            username: "al\"ice\nurl = \"http://evil.invalid/\""
        )
        let config = ProxyGeoResolver.curlConfig(
            url: url.absoluteString,
            proxy: proxy,
            password: "pw\r\nproxy = \"http://evil.invalid:1\""
        )
        let lines = config.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        XCTAssertEqual(lines.count, 5, "转义后的配置必须严格固定为 4 条指令 + 末尾换行：\(config)")
        XCTAssertEqual(lines[0], #"url = "https://example.invalid/userscript.js""#)
        XCTAssertEqual(lines[1], #"proxy = "socks5h://[2001:db8::1]:1080""#)
        XCTAssertEqual(lines[2], #"noproxy = """#)
        XCTAssertEqual(lines[3], #"proxy-user = "al\"ice\nurl = \"http://evil.invalid/\":pw\r\nproxy = \"http://evil.invalid:1\"""#)
        XCTAssertEqual(lines[4], "")
    }

    // MARK: - 代理路径端到端测试（本机可控 Mock HTTP 代理）

    func testProxiedFetchRoutesThroughProxyWithLiteralCredentialsAndIgnoresEnvProxy() async throws {
        let expectedBody = "// ==UserScript==\nok();\n"
        let server = try ProgrammableHTTPProxy { _ in
            "HTTP/1.1 200 OK\r\nContent-Type: text/javascript; charset=utf-8\r\nContent-Length: \(expectedBody.utf8.count)\r\nConnection: close\r\n\r\n\(expectedBody)"
        }
        defer { server.stop() }

        let saved = ["NO_PROXY", "no_proxy", "http_proxy", "ALL_PROXY"].map { ($0, ProcessInfo.processInfo.environment[$0]) }
        setenv("NO_PROXY", "*", 1)
        setenv("no_proxy", "*", 1)
        setenv("http_proxy", "http://127.0.0.1:9", 1)
        setenv("ALL_PROXY", "socks5h://127.0.0.1:9", 1)
        defer {
            for (key, value) in saved {
                if let value { setenv(key, value, 1) } else { unsetenv(key) }
            }
        }

        let password = "pa\"ss\\\nurl = \"http://evil.invalid/\"\r!"
        let proxy = ProxySettings(name: "local-proxy", kind: .httpConnect, host: "127.0.0.1", port: Int(server.port), username: "alice")
        let url = try XCTUnwrap(URL(string: "http://example.invalid/script.user.js"))

        let text = try await ProxyRemoteTextFetcher.fetchText(
            from: url,
            proxy: proxy,
            password: password,
            bypassSystemProxy: true,
            maxBytes: 4096,
            timeout: 5
        )
        XCTAssertEqual(text, "// ==UserScript==\nok();\n")

        let requests = server.requests
        XCTAssertEqual(requests.count, 1)
        let lines = requests.first?.components(separatedBy: "\r\n") ?? []
        XCTAssertEqual(lines.first, "GET http://example.invalid/script.user.js HTTP/1.1")
        let expectedAuth = "Proxy-Authorization: Basic " + Data("alice:\(password)".utf8).base64EncodedString()
        XCTAssertTrue(lines.contains(expectedAuth), "代理凭据必须经 stdin 原样送达：\(lines)")
    }

    func testProxiedFetchEnforcesStreamingMaxBytesWithoutContentLength() async throws {
        // 不返回 Content-Length，直接流式输出远超 maxBytes 的内容，验证流式截断与强杀。
        let oversizedBody = String(repeating: "A", count: 64 * 1024)
        let server = try ProgrammableHTTPProxy { _ in
            "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nConnection: close\r\n\r\n\(oversizedBody)"
        }
        defer { server.stop() }

        let proxy = ProxySettings(name: "local-proxy", kind: .httpConnect, host: "127.0.0.1", port: Int(server.port))
        let url = try XCTUnwrap(URL(string: "http://example.invalid/large-stream.js"))

        do {
            _ = try await ProxyRemoteTextFetcher.fetchText(
                from: url,
                proxy: proxy,
                password: nil,
                bypassSystemProxy: true,
                maxBytes: 1024,
                timeout: 5
            )
            XCTFail("超过 maxBytes 的无 Content-Length 流式响应必须被中止")
        } catch let error as ProxyRemoteTextFetchError {
            XCTAssertEqual(error, .responseTooLarge(limit: 1024))
        }
    }

    func testProxiedFetchEnforcesMaxFilesizeWithContentLength() async throws {
        let oversizedBody = String(repeating: "B", count: 8192)
        let server = try ProgrammableHTTPProxy { _ in
            "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: \(oversizedBody.utf8.count)\r\nConnection: close\r\n\r\n\(oversizedBody)"
        }
        defer { server.stop() }

        let proxy = ProxySettings(name: "local-proxy", kind: .httpConnect, host: "127.0.0.1", port: Int(server.port))
        let url = try XCTUnwrap(URL(string: "http://example.invalid/large-fixed.js"))

        do {
            _ = try await ProxyRemoteTextFetcher.fetchText(
                from: url,
                proxy: proxy,
                password: nil,
                bypassSystemProxy: true,
                maxBytes: 512,
                timeout: 5
            )
            XCTFail("超过 maxBytes 的响应必须被 --max-filesize 或流式上限拒绝")
        } catch let error as ProxyRemoteTextFetchError {
            XCTAssertEqual(error, .responseTooLarge(limit: 512))
        }
    }

    func testProxiedFetchBlocksNonHTTPRedirectProtocolAndDoesNotLeakPassword() async throws {
        let secretPassword = "ultra-secret-password-do-not-log"
        let server = try ProgrammableHTTPProxy { _ in
            "HTTP/1.1 302 Found\r\nLocation: file:///etc/passwd\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        }
        defer { server.stop() }

        let proxy = ProxySettings(name: "local-proxy", kind: .httpConnect, host: "127.0.0.1", port: Int(server.port), username: "bob")
        let url = try XCTUnwrap(URL(string: "http://example.invalid/redirect-to-file"))

        do {
            _ = try await ProxyRemoteTextFetcher.fetchText(
                from: url,
                proxy: proxy,
                password: secretPassword,
                bypassSystemProxy: true,
                maxBytes: 4096,
                timeout: 5
            )
            XCTFail("重定向到 file:// 必须被 Swift 侧 SSRF 复检拦截")
        } catch let error as ProxyRemoteTextFetchError {
            guard case .redirectBlocked = error else {
                return XCTFail("期望 redirectBlocked，实际：\(error)")
            }
            let description = error.localizedDescription
            XCTAssertFalse(description.contains(secretPassword), "错误日志绝不能泄露代理密码")
            XCTAssertFalse(description.contains("bob"), "错误日志绝不能泄露代理账号")
        }
        XCTAssertEqual(server.requests.count, 1, "拦截非法协议重定向后绝不得继续发起后续请求")
    }

    func testProxiedFetchBlocksSSRFRedirectsToLoopbackAndMetadataAndAllowsPublicRedirects() async throws {
        // 准备一个本机陷阱 HTTP 服务，验证重定向到 127.0.0.1 时绝不会被真实访问。
        let loopbackTrap = try ProgrammableHTTPProxy { _ in
            "HTTP/1.1 200 OK\r\nContent-Length: 10\r\nConnection: close\r\n\r\nINTERNAL!!"
        }
        defer { loopbackTrap.stop() }

        let trapPort = loopbackTrap.port
        let secretPassword = "proxy-secret-do-not-leak"
        let proxyServer = try ProgrammableHTTPProxy { rawRequest in
            let firstLine = rawRequest.components(separatedBy: "\r\n").first ?? ""
            if firstLine.contains("/redir-loopback") {
                return "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:\(trapPort)/secret\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            }
            if firstLine.contains("/redir-metadata") {
                return "HTTP/1.1 302 Found\r\nLocation: http://169.254.169.254/latest/meta-data/\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            }
            if firstLine.contains("/redir-private-relative-scheme") {
                return "HTTP/1.1 307 Temporary Redirect\r\nLocation: //10.0.0.1/admin\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            }
            if firstLine.contains("/redir-cgnat") {
                return "HTTP/1.1 302 Found\r\nLocation: http://100.64.0.1/internal\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            }
            if firstLine.contains("/redir-fakeip") {
                return "HTTP/1.1 302 Found\r\nLocation: http://198.18.0.1/tun\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            }
            if firstLine.contains("/public-hop-1") {
                return "HTTP/1.1 301 Moved Permanently\r\nLocation: /public-hop-2\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            }
            if firstLine.contains("/public-hop-2") {
                return "HTTP/1.1 302 Found\r\nLocation: http://cdn.example.invalid/final.user.js\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            }
            if firstLine.contains("http://cdn.example.invalid/final.user.js") {
                let body = "// redirected via proxy ok\n"
                return "HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            }
            if firstLine.contains("/loop-") {
                return "HTTP/1.1 302 Found\r\nLocation: http://example.invalid/loop-next\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            }
            return "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        }
        defer { proxyServer.stop() }

        let proxy = ProxySettings(
            name: "ssrf-guard-proxy",
            kind: .httpConnect,
            host: "127.0.0.1",
            port: Int(proxyServer.port),
            username: "carol"
        )

        // 1. 重定向至 127.0.0.1、169.254.169.254、协议相对内网 IP、CGNAT、Fake-IP 必须全部拒绝且不发第二跳请求
        for path in ["/redir-loopback", "/redir-metadata", "/redir-private-relative-scheme", "/redir-cgnat", "/redir-fakeip"] {
            let countBefore = proxyServer.requests.count
            let url = try XCTUnwrap(URL(string: "http://example.invalid\(path)"))
            do {
                _ = try await ProxyRemoteTextFetcher.fetchText(
                    from: url,
                    proxy: proxy,
                    password: secretPassword,
                    bypassSystemProxy: true,
                    maxBytes: 4096,
                    timeout: 5
                )
                XCTFail("代理路径 SSRF 重定向必须被严格拒绝：\(path)")
            } catch let error as ProxyRemoteTextFetchError {
                guard case .redirectBlocked = error else {
                    return XCTFail("期望 redirectBlocked（\(path)），实际：\(error)")
                }
                XCTAssertFalse(error.localizedDescription.contains(secretPassword))
                XCTAssertFalse(error.localizedDescription.contains("carol"))
            }
            XCTAssertEqual(proxyServer.requests.count, countBefore + 1, "SSRF 重定向绝不能触发第二跳请求：\(path)")
        }
        XCTAssertTrue(loopbackTrap.requests.isEmpty, "内网回环陷阱地址绝不能收到任何访问")

        // 2. 合法相对路径 + 公网绝对路径多跳重定向应逐跳经代理完成并返回最终正文
        let countBeforePublic = proxyServer.requests.count
        let publicURL = try XCTUnwrap(URL(string: "http://example.invalid/public-hop-1"))
        let redirectedBody = try await ProxyRemoteTextFetcher.fetchText(
            from: publicURL,
            proxy: proxy,
            password: secretPassword,
            bypassSystemProxy: true,
            maxBytes: 4096,
            timeout: 5
        )
        XCTAssertEqual(redirectedBody, "// redirected via proxy ok\n")
        XCTAssertEqual(proxyServer.requests.count, countBeforePublic + 3)

        // 3. 超过最大重定向跳数（5 跳）必须明确拒绝
        let countBeforeLoop = proxyServer.requests.count
        let loopURL = try XCTUnwrap(URL(string: "http://example.invalid/loop-0"))
        do {
            _ = try await ProxyRemoteTextFetcher.fetchText(
                from: loopURL,
                proxy: proxy,
                password: secretPassword,
                bypassSystemProxy: true,
                maxBytes: 4096,
                timeout: 5
            )
            XCTFail("超出最大重定向跳数必须抛错")
        } catch let error as ProxyRemoteTextFetchError {
            guard case .redirectBlocked(let reason) = error else {
                return XCTFail("期望 redirectBlocked，实际：\(error)")
            }
            XCTAssertTrue(reason.contains("5"), "错误信息应说明重定向次数上限：\(reason)")
        }
        XCTAssertEqual(proxyServer.requests.count, countBeforeLoop + 6, "1 次初始请求 + 5 次合法跟进后在第 6 次 302 处熔断")
    }

    func testParseCurlWriteOutExtractsStatusAndRedirectURL() {
        let redirect = ProxyRemoteTextFetcher.parseCurlWriteOut(from: "302\nhttp://169.254.169.254/latest/meta-data/\n")
        XCTAssertEqual(redirect, .init(statusCode: 302, redirectURL: "http://169.254.169.254/latest/meta-data/"))

        let ok = ProxyRemoteTextFetcher.parseCurlWriteOut(from: "200\n\n")
        XCTAssertEqual(ok, .init(statusCode: 200, redirectURL: nil))

        let notFound = ProxyRemoteTextFetcher.parseCurlWriteOut(from: "404\n\n")
        XCTAssertEqual(notFound, .init(statusCode: 404, redirectURL: nil))

        XCTAssertNil(ProxyRemoteTextFetcher.parseCurlWriteOut(from: "000\n\n"))
        XCTAssertNil(ProxyRemoteTextFetcher.parseCurlWriteOut(from: ""))
    }

    func testProxiedFetchMapsHTTP404ViaWriteOut() async throws {
        let server = try ProgrammableHTTPProxy { _ in
            "HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\nConnection: close\r\n\r\nnot found"
        }
        defer { server.stop() }
        let proxy = ProxySettings(name: "local-proxy", kind: .httpConnect, host: "127.0.0.1", port: Int(server.port))
        let url = try XCTUnwrap(URL(string: "http://example.invalid/missing.js"))
        do {
            _ = try await ProxyRemoteTextFetcher.fetchText(
                from: url,
                proxy: proxy,
                password: nil,
                bypassSystemProxy: true,
                maxBytes: 4096,
                timeout: 5
            )
            XCTFail("代理路径 HTTP 404 必须映射为 httpError(statusCode: 404)")
        } catch let error as ProxyRemoteTextFetchError {
            XCTAssertEqual(error, .httpError(statusCode: 404))
        }
    }

    func testCurlProcessControllerPreStartCancellationDoesNotSpawnAndPostStartTerminationWorks() async throws {
        // 1. 启动前取消：绝不拉起子进程，也不提前把 killed 锁死
        let markerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("safarier-prestart-cancel-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: markerURL) }

        let unlaunchedProcess = Process()
        unlaunchedProcess.executableURL = URL(fileURLWithPath: "/bin/sh")
        unlaunchedProcess.arguments = ["-c", "touch \"\(markerURL.path)\"; echo spawned"]
        let inputPipe = Pipe()
        let outputPipe = Pipe()
        unlaunchedProcess.standardInput = inputPipe
        unlaunchedProcess.standardOutput = outputPipe
        unlaunchedProcess.standardError = FileHandle.nullDevice

        let preCancelController = ProxyRemoteTextFetcher.CurlProcessController(process: unlaunchedProcess)
        preCancelController.requestStop(.cancelled)
        XCTAssertEqual(preCancelController.stopReason, .cancelled)
        XCTAssertFalse(preCancelController.didStart, "启动前取消不得标记 hasStarted")
        XCTAssertFalse(preCancelController.didKill, "启动前取消不得把 killed 提前锁死")

        let preCancelResult = ProxyRemoteTextFetcher.runCurlProcess(
            process: unlaunchedProcess,
            controller: preCancelController,
            inputPipe: inputPipe,
            outputPipe: outputPipe,
            configData: Data(),
            metaFileURL: nil,
            maxBytes: 1024,
            timeout: 5
        )
        switch preCancelResult {
        case .success:
            XCTFail("启动前已取消的任务绝不能成功执行子进程")
        case .failure(let error):
            XCTAssertTrue(error is CancellationError, "期望 CancellationError，实际：\(error)")
        }
        XCTAssertFalse(preCancelController.didStart)
        XCTAssertFalse(unlaunchedProcess.isRunning)
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerURL.path), "启动前取消绝不能拉起子进程写入标记文件")

        // 2. 启动后取消：真实经代理慢响应时取消 Task，应迅速强杀子进程并抛出 CancellationError
        let slowServer = try ProgrammableHTTPProxy(stallSeconds: 10) { _ in "" }
        defer { slowServer.stop() }
        let proxy = ProxySettings(name: "cancel-proxy", kind: .httpConnect, host: "127.0.0.1", port: Int(slowServer.port))
        let targetURL = try XCTUnwrap(URL(string: "http://example.invalid/cancel-after-start.js"))

        let fetchTask = Task {
            try await ProxyRemoteTextFetcher.fetchText(
                from: targetURL,
                proxy: proxy,
                password: nil,
                bypassSystemProxy: true,
                maxBytes: 4096,
                timeout: 10
            )
        }

        // 等待代理确实收到连接，确保 curl 子进程已启动后再取消
        let waitDeadline = Date().addingTimeInterval(3.0)
        while slowServer.requests.isEmpty && Date() < waitDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(slowServer.requests.count, 1, "应确认子进程已启动并连上本机代理")

        let cancelStarted = Date()
        fetchTask.cancel()
        do {
            _ = try await fetchTask.value
            XCTFail("取消后的代理请求必须抛出 CancellationError")
        } catch is CancellationError {
            XCTAssertLessThan(Date().timeIntervalSince(cancelStarted), 3.0, "启动后取消应立即终止子进程")
        } catch {
            XCTFail("期望 CancellationError，实际：\(error)")
        }

        // 3. 启动后超限强杀：正常启动子进程后 requestStop(.exceededLimit) 必须有效终止进程
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["10"]
        sleeper.standardOutput = FileHandle.nullDevice
        sleeper.standardError = FileHandle.nullDevice

        let killController = ProxyRemoteTextFetcher.CurlProcessController(process: sleeper)
        guard case .started = killController.startProcessIfAllowed() else {
            return XCTFail("未取消状态下应成功启动子进程")
        }
        XCTAssertTrue(killController.didStart)
        let killStarted = Date()
        killController.requestStop(.exceededLimit)
        sleeper.waitUntilExit()
        XCTAssertEqual(killController.stopReason, .exceededLimit)
        XCTAssertTrue(killController.didKill)
        XCTAssertFalse(sleeper.isRunning)
        XCTAssertLessThan(Date().timeIntervalSince(killStarted), 3.0)
    }

    func testProxiedFetchTimesOutAndKillsSubprocess() async throws {
        let server = try ProgrammableHTTPProxy(stallSeconds: 10) { _ in "" }
        defer { server.stop() }

        let proxy = ProxySettings(name: "slow-proxy", kind: .httpConnect, host: "127.0.0.1", port: Int(server.port))
        let url = try XCTUnwrap(URL(string: "http://example.invalid/slow.js"))

        let started = Date()
        do {
            _ = try await ProxyRemoteTextFetcher.fetchText(
                from: url,
                proxy: proxy,
                password: "hidden-password",
                bypassSystemProxy: true,
                maxBytes: 4096,
                timeout: 0.4
            )
            XCTFail("超时请求必须失败并终止子进程")
        } catch let error as ProxyRemoteTextFetchError {
            XCTAssertEqual(error, .curlTimedOut)
            XCTAssertLessThan(Date().timeIntervalSince(started), 4.0)
            XCTAssertFalse(error.localizedDescription.contains("hidden-password"))
        }
    }

    // MARK: - 直连路径端到端测试（URLSession.bytes 流式限流 + 重定向 SSRF / DNS Rebinding 复检）

    func testValidateResolvedHostForDirectConnectionBlocksDNSRebinding() async throws {
        let rebindURL = try XCTUnwrap(URL(string: "https://127.0.0.1.nip.io/script.user.js"))
        let mixedURL = try XCTUnwrap(URL(string: "https://dual-stack.example/script.user.js"))
        let publicURL = try XCTUnwrap(URL(string: "https://public.example/script.user.js"))
        let literalIPURL = try XCTUnwrap(URL(string: "https://8.8.8.8/script.user.js"))

        // 1. 域名解析到回环/私网/CGNAT/Fake-IP/组播/IPv6 回环时必须拒绝
        for badAddresses in [
            ["127.0.0.1"],
            ["93.184.216.34", "10.0.0.1"],
            ["93.184.216.34", "100.64.0.1"],
            ["198.18.0.1"],
            ["224.0.0.1"],
            ["2606:4700:4700::1111", "::1"],
            ["fc00::1"],
            ["ff02::1"],
            ["64:ff9b::127.0.0.1"],
        ] {
            do {
                try await RemoteURLSafety.validateResolvedHostForDirectConnection(
                    rebindURL,
                    resolver: { _ in badAddresses },
                    fakeIPVerifier: { _ in false }
                )
                XCTFail("DNS 解析到禁止地址必须被拦截：\(badAddresses)")
            } catch let error as ProxyRemoteTextFetchError {
                guard case .forbiddenHost("127.0.0.1.nip.io") = error else {
                    return XCTFail("期望 forbiddenHost，实际：\(error)")
                }
            }
        }

        // 2. 全部解析为公网 IPv4 / IPv6 时应放行
        try await RemoteURLSafety.validateResolvedHostForDirectConnection(publicURL, resolver: { _ in
            ["93.184.216.34", "2606:4700:4700::1111"]
        })

        // 3. 混合公网 + 无法识别文本按 Fail-Closed 拒绝
        do {
            try await RemoteURLSafety.validateResolvedHostForDirectConnection(mixedURL, resolver: { _ in
                ["93.184.216.34", "not-an-ip"]
            })
            XCTFail("非法解析结果必须按 Fail-Closed 拒绝")
        } catch let error as ProxyRemoteTextFetchError {
            guard case .forbiddenHost = error else {
                return XCTFail("期望 forbiddenHost，实际：\(error)")
            }
        }

        // 4. 字面量公网 IP 不应触发 DNS 解析
        try await RemoteURLSafety.validateResolvedHostForDirectConnection(literalIPURL, resolver: { _ in
            XCTFail("字面量 IP 不应触发 DNS 解析")
            return []
        })
    }

    func testDirectFetchStreamsWithinLimitAndRejectsOversizedStream() async throws {
        let config = makeStubbedEphemeralConfiguration()
        let publicResolver: RemoteURLSafety.HostResolver = { _ in ["93.184.216.34"] }
        let okURL = try XCTUnwrap(URL(string: "https://example.invalid/direct-ok.js"))
        let bigURL = try XCTUnwrap(URL(string: "https://example.invalid/direct-big.js"))

        StubRemoteURLProtocol.register(url: okURL) {
            .stream(statusCode: 200, chunks: [Data("// chunk1\n".utf8), Data("console.log(1);\n".utf8)])
        }
        StubRemoteURLProtocol.register(url: bigURL) {
            .stream(statusCode: 200, chunks: [
                Data(repeating: 0x61, count: 400),
                Data(repeating: 0x62, count: 400),
                Data(repeating: 0x63, count: 400),
            ])
        }
        defer {
            StubRemoteURLProtocol.unregister(url: okURL)
            StubRemoteURLProtocol.unregister(url: bigURL)
        }

        let body = try await ProxyRemoteTextFetcher.fetchTextDirect(
            from: okURL,
            maxBytes: 1024,
            timeout: 5,
            configuration: config,
            hostResolver: publicResolver
        )
        XCTAssertEqual(body, "// chunk1\nconsole.log(1);\n")

        do {
            _ = try await ProxyRemoteTextFetcher.fetchTextDirect(
                from: bigURL,
                maxBytes: 1000,
                timeout: 5,
                configuration: config,
                hostResolver: publicResolver
            )
            XCTFail("流式字节总数超过 maxBytes 时必须中止拉取")
        } catch let error as ProxyRemoteTextFetchError {
            XCTAssertEqual(error, .responseTooLarge(limit: 1000))
        }
    }

    func testDirectFetchAllowsPublicRedirectAndBlocksSSRFAndDNSRebindingRedirects() async throws {
        let config = makeStubbedEphemeralConfiguration()
        let resolver: RemoteURLSafety.HostResolver = { host in
            if host == "rebind.example.invalid" {
                return ["127.0.0.1"]
            }
            return ["93.184.216.34"]
        }
        let publicStart = try XCTUnwrap(URL(string: "https://example.invalid/redir-public"))
        let publicTarget = try XCTUnwrap(URL(string: "https://cdn.example.invalid/final.user.js"))
        let loopbackStart = try XCTUnwrap(URL(string: "https://example.invalid/redir-loopback"))
        let metadataStart = try XCTUnwrap(URL(string: "https://example.invalid/redir-metadata"))
        let fileStart = try XCTUnwrap(URL(string: "https://example.invalid/redir-file"))
        let rebindStart = try XCTUnwrap(URL(string: "https://example.invalid/redir-rebind"))
        let rebindDirect = try XCTUnwrap(URL(string: "https://rebind.example.invalid/direct.js"))
        let loopStart = try XCTUnwrap(URL(string: "https://example.invalid/redir-loop"))
        let notFoundURL = try XCTUnwrap(URL(string: "https://example.invalid/missing.js"))

        StubRemoteURLProtocol.register(url: publicStart) { .redirect(to: publicTarget) }
        StubRemoteURLProtocol.register(url: publicTarget) { .stream(statusCode: 200, chunks: [Data("redirected-ok".utf8)]) }
        StubRemoteURLProtocol.register(url: loopbackStart) { .redirect(to: URL(string: "http://127.0.0.1/secret")!) }
        StubRemoteURLProtocol.register(url: metadataStart) { .redirect(to: URL(string: "http://169.254.169.254/latest/meta-data/")!) }
        StubRemoteURLProtocol.register(url: fileStart) { .redirect(to: URL(string: "file:///etc/passwd")!) }
        StubRemoteURLProtocol.register(url: rebindStart) { .redirect(to: rebindDirect) }
        StubRemoteURLProtocol.register(url: rebindDirect) { .stream(statusCode: 200, chunks: [Data("LEAKED".utf8)]) }
        StubRemoteURLProtocol.register(url: loopStart) { .redirect(to: loopStart) }
        StubRemoteURLProtocol.register(url: notFoundURL) { .stream(statusCode: 404, chunks: [Data("not found".utf8)]) }
        defer {
            for url in [publicStart, publicTarget, loopbackStart, metadataStart, fileStart, rebindStart, rebindDirect, loopStart, notFoundURL] {
                StubRemoteURLProtocol.unregister(url: url)
            }
        }

        // 1. 合法公网重定向应成功
        let redirected = try await ProxyRemoteTextFetcher.fetchTextDirect(
            from: publicStart,
            maxBytes: 1024,
            timeout: 5,
            configuration: config,
            hostResolver: resolver
        )
        XCTAssertEqual(redirected, "redirected-ok")

        // 2. 初始请求指向解析到回环地址的域名必须直接拒绝
        do {
            _ = try await ProxyRemoteTextFetcher.fetchTextDirect(
                from: rebindDirect,
                maxBytes: 1024,
                timeout: 5,
                configuration: config,
                hostResolver: resolver
            )
            XCTFail("直连解析到回环地址的域名必须被拦截")
        } catch let error as ProxyRemoteTextFetchError {
            XCTAssertEqual(error, .forbiddenHost("rebind.example.invalid"))
        }

        // 3. 重定向到回环、云元数据私网、file://、DNS Rebinding 域名以及超 5 跳循环均必须拦截
        for blockedStart in [loopbackStart, metadataStart, fileStart, rebindStart, loopStart] {
            do {
                _ = try await ProxyRemoteTextFetcher.fetchTextDirect(
                    from: blockedStart,
                    maxBytes: 1024,
                    timeout: 5,
                    configuration: config,
                    hostResolver: resolver
                )
                XCTFail("非法重定向必须被拦截：\(blockedStart)")
            } catch let error as ProxyRemoteTextFetchError {
                guard case .redirectBlocked = error else {
                    return XCTFail("期望 redirectBlocked（\(blockedStart)），实际：\(error)")
                }
            }
        }

        // 4. 非 2xx 状态码应抛出 httpError
        do {
            _ = try await ProxyRemoteTextFetcher.fetchTextDirect(
                from: notFoundURL,
                maxBytes: 1024,
                timeout: 5,
                configuration: config,
                hostResolver: resolver
            )
            XCTFail("HTTP 404 应抛出 httpError")
        } catch let error as ProxyRemoteTextFetchError {
            XCTAssertEqual(error, .httpError(statusCode: 404))
        }
    }

    func testDirectFetchAllowsVerifiedFakeIPDomainAndBlocksFakeIPRedirectsAndRebinding() async throws {
        let config = makeStubbedEphemeralConfiguration()
        let fakeIPResolver: RemoteURLSafety.HostResolver = { _ in ["198.18.0.12"] }
        let verifier: RemoteURLSafety.FakeIPDomainVerifier = { host in
            host == "greasyfork.example.invalid" || host == "cdn.greasyfork.example.invalid"
        }

        let startURL = try XCTUnwrap(URL(string: "https://greasyfork.example.invalid/scripts/1.user.js"))
        let cdnURL = try XCTUnwrap(URL(string: "https://cdn.greasyfork.example.invalid/scripts/1.user.js"))
        let literalFakeIPRedirectStart = try XCTUnwrap(URL(string: "https://greasyfork.example.invalid/redir-literal-fakeip"))
        let rebindRedirectStart = try XCTUnwrap(URL(string: "https://greasyfork.example.invalid/redir-rebind"))
        let rebindTarget = try XCTUnwrap(URL(string: "https://rebind.evil.invalid/a.user.js"))

        StubRemoteURLProtocol.register(url: startURL) { .redirect(to: cdnURL) }
        StubRemoteURLProtocol.register(url: cdnURL) { .stream(statusCode: 200, chunks: [Data("// ==UserScript==\nfakeip-ok();\n".utf8)]) }
        StubRemoteURLProtocol.register(url: literalFakeIPRedirectStart) { .redirect(to: URL(string: "http://198.18.0.1/a.user.js")!) }
        StubRemoteURLProtocol.register(url: rebindRedirectStart) { .redirect(to: rebindTarget) }
        StubRemoteURLProtocol.register(url: rebindTarget) { .stream(statusCode: 200, chunks: [Data("LEAKED".utf8)]) }
        defer {
            for url in [startURL, cdnURL, literalFakeIPRedirectStart, rebindRedirectStart, rebindTarget] {
                StubRemoteURLProtocol.unregister(url: url)
            }
        }

        // 1. 初始请求与重定向目标均命中 Fake-IP 但物理复核确认公网归属时应成功拉取
        let body = try await ProxyRemoteTextFetcher.fetchTextDirect(
            from: startURL,
            maxBytes: 1024,
            timeout: 5,
            configuration: config,
            hostResolver: fakeIPResolver,
            fakeIPVerifier: verifier
        )
        XCTAssertEqual(body, "// ==UserScript==\nfakeip-ok();\n")

        // 2. 重定向到字面量 Fake-IP 或复核失败的 DNS Rebinding 域名必须严格拦截
        for blockedStart in [literalFakeIPRedirectStart, rebindRedirectStart] {
            do {
                _ = try await ProxyRemoteTextFetcher.fetchTextDirect(
                    from: blockedStart,
                    maxBytes: 1024,
                    timeout: 5,
                    configuration: config,
                    hostResolver: fakeIPResolver,
                    fakeIPVerifier: verifier
                )
                XCTFail("重定向到字面量 Fake-IP 或未通过复核的域名必须被拦截：\(blockedStart)")
            } catch let error as ProxyRemoteTextFetchError {
                guard case .redirectBlocked = error else {
                    return XCTFail("期望 redirectBlocked（\(blockedStart)），实际：\(error)")
                }
            }
        }
    }

    /// S7：块流式拉取 4.9MB 快速通过、恰好 5MB 通过，而 5MB + 1 字节在越限块到达时立即中止并抛出 responseTooLarge；同时保持取消契约。
    func testS7DirectFetchStreamsFiveMegabytesBoundaryAndCancelsPromptly() async throws {
        let config = makeStubbedEphemeralConfiguration()
        let publicResolver: RemoteURLSafety.HostResolver = { _ in ["93.184.216.34"] }
        let limit = 5 * 1024 * 1024 // 5MB
        let nearLimitURL = try XCTUnwrap(URL(string: "https://example.invalid/s7-4_9mb.js"))
        let exactLimitURL = try XCTUnwrap(URL(string: "https://example.invalid/s7-5mb-exact.js"))
        let overLimitURL = try XCTUnwrap(URL(string: "https://example.invalid/s7-5mb-plus-1.js"))
        let hangingURL = try XCTUnwrap(URL(string: "https://example.invalid/s7-hanging.js"))

        let chunk64K = Data(repeating: 0x41, count: 64 * 1024)
        let nearLimitBytes = 4_900_000
        let nearChunks = Self.splitIntoChunks(totalBytes: nearLimitBytes, chunkSize: 64 * 1024, byte: 0x41)
        let exactChunks = Array(repeating: chunk64K, count: limit / (64 * 1024))
        let overChunks = exactChunks + [Data([0x42]), Data(repeating: 0x43, count: 64 * 1024)]

        StubRemoteURLProtocol.register(url: nearLimitURL) { .stream(statusCode: 200, chunks: nearChunks) }
        StubRemoteURLProtocol.register(url: exactLimitURL) { .stream(statusCode: 200, chunks: exactChunks) }
        StubRemoteURLProtocol.register(url: overLimitURL) { .stream(statusCode: 200, chunks: overChunks) }
        StubRemoteURLProtocol.register(url: hangingURL) { .waitUntilCancelled }
        defer {
            for url in [nearLimitURL, exactLimitURL, overLimitURL, hangingURL] {
                StubRemoteURLProtocol.unregister(url: url)
            }
        }

        // 1. 4.9MB 分块流式拉取快速通过
        let nearStarted = Date()
        let nearText = try await ProxyRemoteTextFetcher.fetchTextDirect(
            from: nearLimitURL,
            maxBytes: limit,
            timeout: 5,
            configuration: config,
            hostResolver: publicResolver
        )
        XCTAssertEqual(nearText.utf8.count, nearLimitBytes)
        XCTAssertLessThan(Date().timeIntervalSince(nearStarted), 2.0)

        // 2. 恰好 5MB 整好通过
        let exactText = try await ProxyRemoteTextFetcher.fetchTextDirect(
            from: exactLimitURL,
            maxBytes: limit,
            timeout: 5,
            configuration: config,
            hostResolver: publicResolver
        )
        XCTAssertEqual(exactText.utf8.count, limit)

        // 3. 5MB + 1 字节越限块到达时立即中止并抛出 responseTooLarge(limit: 5 * 1024 * 1024)
        do {
            _ = try await ProxyRemoteTextFetcher.fetchTextDirect(
                from: overLimitURL,
                maxBytes: limit,
                timeout: 5,
                configuration: config,
                hostResolver: publicResolver
            )
            XCTFail("5MB + 1 字节必须在流式块越限时立即拦截")
        } catch let error as ProxyRemoteTextFetchError {
            XCTAssertEqual(error, .responseTooLarge(limit: limit))
        }

        // 4. 挂起中的直连请求被 Task.cancel() 后立即抛出 CancellationError
        let cancelTask = Task {
            try await ProxyRemoteTextFetcher.fetchTextDirect(
                from: hangingURL,
                maxBytes: limit,
                timeout: 10,
                configuration: config,
                hostResolver: publicResolver
            )
        }
        try await Task.sleep(for: .milliseconds(50))
        let cancelStarted = Date()
        cancelTask.cancel()
        do {
            _ = try await cancelTask.value
            XCTFail("取消后的直连任务必须抛出 CancellationError")
        } catch is CancellationError {
            XCTAssertLessThan(Date().timeIntervalSince(cancelStarted), 1.0)
        } catch {
            XCTFail("预期 CancellationError，实际：\(error)")
        }
    }

    private static func splitIntoChunks(totalBytes: Int, chunkSize: Int, byte: UInt8) -> [Data] {
        var chunks: [Data] = []
        var remaining = totalBytes
        let fullChunk = Data(repeating: byte, count: chunkSize)
        while remaining > 0 {
            let count = min(remaining, chunkSize)
            chunks.append(count == chunkSize ? fullChunk : Data(repeating: byte, count: count))
            remaining -= count
        }
        return chunks
    }

    func testLocalizedErrorDescriptionsContainFormattedValuesWithoutRawPlaceholders() {
        let errors: [ProxyRemoteTextFetchError] = [
            .invalidURLScheme("ftp"),
            .missingHost,
            .forbiddenHost("127.0.0.1"),
            .proxyRequiredFailClosed,
            .invalidMaxBytes(0),
            .responseTooLarge(limit: 1024),
            .httpError(statusCode: 503),
            .invalidTextEncoding,
            .curlExecutionFailed(exitCode: 7),
            .curlTimedOut,
            .curlLaunchFailed("permission denied"),
            .redirectBlocked("loop"),
        ]
        for error in errors {
            let desc = error.errorDescription ?? ""
            XCTAssertFalse(desc.isEmpty, "错误描述不应为空：\(error)")
            XCTAssertFalse(desc.contains("%@") || desc.contains("%lld") || desc.contains("%d"), "错误描述不应残留未替换占位符：\(desc)")
        }
    }

    private func makeStubbedEphemeralConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubRemoteURLProtocol.self]
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        return config
    }
}

/// 可编程本机测试 HTTP 代理：监听 127.0.0.1 随机端口，按回调返回自定义 HTTP 响应或模拟慢连接。
private final class ProgrammableHTTPProxy: @unchecked Sendable {
    let port: UInt16
    private let listener: Int32
    private let lock = NSLock()
    private var recorded: [String] = []
    private let stallSeconds: TimeInterval
    private let handler: @Sendable (String) -> String

    var requests: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    init(stallSeconds: TimeInterval = 0, handler: @escaping @Sendable (String) -> String) throws {
        self.stallSeconds = stallSeconds
        self.handler = handler
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EMFILE) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 8) == 0 else {
            close(fd)
            throw POSIXError(.EADDRINUSE)
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        self.listener = fd
        self.port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread { [self] in serve() }
    }

    private func serve() {
        while true {
            let client = accept(listener, nil, nil)
            guard client >= 0 else { return }
            _ = fcntl(client, F_SETNOSIGPIPE, 1)
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while !(String(data: data, encoding: .utf8) ?? "").contains("\r\n\r\n") {
                let count = read(client, &buffer, buffer.count)
                guard count > 0 else { break }
                data.append(buffer, count: count)
            }
            let rawRequest = String(data: data, encoding: .utf8) ?? ""
            lock.lock()
            recorded.append(rawRequest)
            lock.unlock()

            if stallSeconds > 0 {
                Thread.sleep(forTimeInterval: stallSeconds)
                close(client)
                continue
            }

            let response = handler(rawRequest)
            let responseBytes = Array(response.utf8)
            responseBytes.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var offset = 0
                while offset < rawBuf.count {
                    let written = write(client, base.advanced(by: offset), rawBuf.count - offset)
                    if written <= 0 { break }
                    offset += written
                }
            }
            close(client)
        }
    }

    func stop() {
        shutdown(listener, SHUT_RDWR)
        close(listener)
    }
}

/// 测试专用进程内 URLProtocol，用于验证直连路径的流式字节上限与重定向 SSRF 复检。
private final class StubRemoteURLProtocol: URLProtocol, @unchecked Sendable {
    enum StubResponse: Sendable {
        case stream(statusCode: Int, chunks: [Data])
        case redirect(to: URL)
        case waitUntilCancelled
    }

    private static let lock = NSLock()
    private static var handlers: [URL: @Sendable () -> StubResponse] = [:]
    private let cancelSemaphore = DispatchSemaphore(value: 0)

    static func register(url: URL, handler: @escaping @Sendable () -> StubResponse) {
        lock.lock()
        handlers[url] = handler
        lock.unlock()
    }

    static func unregister(url: URL) {
        lock.lock()
        handlers.removeValue(forKey: url)
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        Self.lock.lock()
        let handler = Self.handlers[url]
        Self.lock.unlock()

        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }

        switch handler() {
        case .redirect(let target):
            let response = HTTPURLResponse(
                url: url,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": target.absoluteString]
            )!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
        case .stream(let statusCode, let chunks):
            let response = HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/plain; charset=utf-8"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for chunk in chunks {
                client?.urlProtocol(self, didLoad: chunk)
            }
            client?.urlProtocolDidFinishLoading(self)
        case .waitUntilCancelled:
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/plain; charset=utf-8"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            DispatchQueue.global(qos: .utility).async { [self] in
                _ = cancelSemaphore.wait(timeout: .now() + 10)
                client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
            }
        }
    }

    override func stopLoading() {
        cancelSemaphore.signal()
    }
}
