import XCTest
@testable import SafarierCore

final class ProxyStringParserTests: XCTestCase {
    func testParsesHostPortUserPassWithHalfAndFullWidthColons() throws {
        let half = try XCTUnwrap(ProxyStringParser.parse("192.168.1.10:8080:alice:s3cr3t"))
        XCTAssertNil(half.kind)
        XCTAssertEqual(half.host, "192.168.1.10")
        XCTAssertEqual(half.port, 8080)
        XCTAssertEqual(half.username, "alice")
        XCTAssertEqual(half.password, "s3cr3t")

        let full = try XCTUnwrap(ProxyStringParser.parse("proxy.example.com:1080：bob：pa:ss"))
        XCTAssertEqual(full.host, "proxy.example.com")
        XCTAssertEqual(full.port, 1080)
        XCTAssertEqual(full.username, "bob")
        XCTAssertEqual(full.password, "pa:ss")
    }

    func testParsesURLAndAtSeparatedFormats() throws {
        let socks = try XCTUnwrap(ProxyStringParser.parse("socks5://user%401:p%3Ass@127.0.0.1:1080/"))
        XCTAssertEqual(socks.kind, .socks5)
        XCTAssertEqual(socks.host, "127.0.0.1")
        XCTAssertEqual(socks.port, 1080)
        XCTAssertEqual(socks.username, "user@1")
        XCTAssertEqual(socks.password, "p:ss")

        let http = try XCTUnwrap(ProxyStringParser.parse("http://u1:p1@10.0.0.2:3128"))
        XCTAssertEqual(http.kind, .httpConnect)
        XCTAssertEqual(http.host, "10.0.0.2")
        XCTAssertEqual(http.port, 3128)
        XCTAssertEqual(http.username, "u1")
        XCTAssertEqual(http.password, "p1")

        let atOnly = try XCTUnwrap(ProxyStringParser.parse("u2:p2@example.org:8888"))
        XCTAssertNil(atOnly.kind)
        XCTAssertEqual(atOnly.host, "example.org")
        XCTAssertEqual(atOnly.port, 8888)
        XCTAssertEqual(atOnly.username, "u2")
        XCTAssertEqual(atOnly.password, "p2")
    }

    func testHandlesIPv6AndInvalidInputs() throws {
        let bracketed = try XCTUnwrap(ProxyStringParser.parse("[::1]:1080:user:pass"))
        XCTAssertEqual(bracketed.host, "::1")
        XCTAssertEqual(bracketed.port, 1080)
        XCTAssertEqual(bracketed.username, "user")
        XCTAssertEqual(bracketed.password, "pass")

        XCTAssertNil(ProxyStringParser.parse("2001:db8::1"))
        XCTAssertNil(ProxyStringParser.parse("example.com"))
        XCTAssertNil(ProxyStringParser.parse("1.2.3.4:70000:u:p"))
        XCTAssertNil(ProxyStringParser.parse(""))
    }

    func testAutoFillSkipsSingleCharHostPortTypingButTriggersOnPaste() {
        XCTAssertNil(ProxyStringParser.parseForAutoFill(oldValue: "1.2.3.4:80", newValue: "1.2.3.4:808"))
        XCTAssertNotNil(ProxyStringParser.parseForAutoFill(oldValue: "", newValue: "1.2.3.4:8080"))
        // 逐字输入哪怕已经拼出可解析前缀也不触发自动填充，防止把后续密码输入打进主机栏。
        XCTAssertNil(ProxyStringParser.parseForAutoFill(oldValue: "1.2.3.4:8080:u:", newValue: "1.2.3.4:8080:u:p"))
        XCTAssertNotNil(ProxyStringParser.parseForAutoFill(oldValue: "127.0.0.1", newValue: "1.2.3.4:8080:u:p"))
    }

    func testParsesFourPartColonProxyContainingAtSignInCredentials() throws {
        let atInPass = try XCTUnwrap(ProxyStringParser.parse("192.0.2.10:8080:alice:p@ss123"))
        XCTAssertEqual(atInPass.host, "192.0.2.10")
        XCTAssertEqual(atInPass.port, 8080)
        XCTAssertEqual(atInPass.username, "alice")
        XCTAssertEqual(atInPass.password, "p@ss123")

        let emailUserNumericPass = try XCTUnwrap(ProxyStringParser.parse("192.0.2.10:8080:alice@example.com:1234"))
        XCTAssertEqual(emailUserNumericPass.host, "192.0.2.10")
        XCTAssertEqual(emailUserNumericPass.port, 8080)
        XCTAssertEqual(emailUserNumericPass.username, "alice@example.com")
        XCTAssertEqual(emailUserNumericPass.password, "1234")
    }

    func testParsesURLQueryFragmentColonPasswordAndRejectsInvalidHosts() throws {
        let withFragment = try XCTUnwrap(ProxyStringParser.parse("socks5://user:pass@1.2.3.4:1080#US-1"))
        XCTAssertEqual(withFragment.kind, .socks5)
        XCTAssertEqual(withFragment.host, "1.2.3.4")
        XCTAssertEqual(withFragment.port, 1080)
        XCTAssertEqual(withFragment.username, "user")
        XCTAssertEqual(withFragment.password, "pass")

        let withQuery = try XCTUnwrap(ProxyStringParser.parse("http://1.2.3.4:8080?tag=1"))
        XCTAssertEqual(withQuery.kind, .httpConnect)
        XCTAssertEqual(withQuery.host, "1.2.3.4")
        XCTAssertEqual(withQuery.port, 8080)

        let colonInPass = try XCTUnwrap(ProxyStringParser.parse("alice:1234:abc@proxy.example.com:8080"))
        XCTAssertEqual(colonInPass.host, "proxy.example.com")
        XCTAssertEqual(colonInPass.port, 8080)
        XCTAssertEqual(colonInPass.username, "alice")
        XCTAssertEqual(colonInPass.password, "1234:abc")

        let ipv6FourPartWithAt = try XCTUnwrap(ProxyStringParser.parse("[2001:db8::1]:1080:alice@example.com:1234"))
        XCTAssertEqual(ipv6FourPartWithAt.host, "2001:db8::1")
        XCTAssertEqual(ipv6FourPartWithAt.port, 1080)
        XCTAssertEqual(ipv6FourPartWithAt.username, "alice@example.com")
        XCTAssertEqual(ipv6FourPartWithAt.password, "1234")

        // 非法主机名（空格、中文、伪 IPv6）不得误触发自动填充
        XCTAssertNil(ProxyStringParser.parse("hello world:8080"))
        XCTAssertNil(ProxyStringParser.parse("[not-ipv6]:8080"))
        XCTAssertNil(ProxyStringParser.parse("错误代码:404:详情"))
    }

    func testExtractsSuggestedNameAndParsesBatchLines() throws {
        let withEncodedTag = try XCTUnwrap(ProxyStringParser.parse("socks5://user:pass@1.2.3.4:1080#%E7%BE%8E%E5%9B%BD-%E4%BD%8F%E5%AE%85"))
        XCTAssertEqual(withEncodedTag.suggestedName, "美国-住宅")
        XCTAssertEqual(withEncodedTag.defaultDisplayName(fallbackKind: .httpConnect), "美国-住宅")

        let noTag = try XCTUnwrap(ProxyStringParser.parse("192.168.1.9:8080:u:p"))
        XCTAssertNil(noTag.suggestedName)
        XCTAssertEqual(noTag.defaultDisplayName(fallbackKind: .httpConnect), "HTTP · 192.168.1.9")

        let rawBatch = """
        socks5://u1:p1@1.1.1.1:1080#US-1

        invalid-line-without-port
        http://2.2.2.2:8080
        """
        let lines = ProxyStringParser.parseBatch(rawBatch)
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(lines[0].lineNumber, 1)
        XCTAssertEqual(lines[0].parsed?.suggestedName, "US-1")
        XCTAssertEqual(lines[1].lineNumber, 3)
        XCTAssertNil(lines[1].parsed)
        XCTAssertEqual(lines[2].lineNumber, 4)
        XCTAssertEqual(lines[2].parsed?.kind, .httpConnect)
    }

    func testPasswordWithUnescapedHashNeverLeaksIntoSuggestedName() throws {
        // 1. 密码含 `#` 且带真实 `#HK-01` 备注
        let withRemark = try XCTUnwrap(
            ProxyStringParser.parse("socks5://user:p#ss@proxy.example.com:1080#HK-01")
        )
        XCTAssertEqual(withRemark.kind, .socks5)
        XCTAssertEqual(withRemark.host, "proxy.example.com")
        XCTAssertEqual(withRemark.port, 1080)
        XCTAssertEqual(withRemark.username, "user")
        XCTAssertEqual(withRemark.password, "p#ss")
        XCTAssertEqual(withRemark.suggestedName, "HK-01")
        XCTAssertFalse(withRemark.suggestedName?.contains("ss") ?? false)

        // 2. 密码含 `#` 且无备注：suggestedName 必须为 nil，绝不泄露密码后半段或主机
        let withoutRemark = try XCTUnwrap(
            ProxyStringParser.parse("socks5://user:p#ss@proxy.example.com:1080")
        )
        XCTAssertEqual(withoutRemark.kind, .socks5)
        XCTAssertEqual(withoutRemark.host, "proxy.example.com")
        XCTAssertEqual(withoutRemark.port, 1080)
        XCTAssertEqual(withoutRemark.username, "user")
        XCTAssertEqual(withoutRemark.password, "p#ss")
        XCTAssertNil(withoutRemark.suggestedName)

        // 3. 密码形如 `1080#secretpass`（数字段紧跟 `#`）且同时含 `@`：不得误拆成 host=user, port=1080
        let numericPrefixHashPass = try XCTUnwrap(
            ProxyStringParser.parse("socks5://user:1080#secret@pass@198.51.100.20:1080#JP-02")
        )
        XCTAssertEqual(numericPrefixHashPass.host, "198.51.100.20")
        XCTAssertEqual(numericPrefixHashPass.port, 1080)
        XCTAssertEqual(numericPrefixHashPass.username, "user")
        XCTAssertEqual(numericPrefixHashPass.password, "1080#secret@pass")
        XCTAssertEqual(numericPrefixHashPass.suggestedName, "JP-02")

        // 4. 损坏的认证 URI（密码含 `#` 且 `@` 后缺少端口）必须直接拒绝，绝不把密码切进 suggestedName
        XCTAssertNil(ProxyStringParser.parse("socks5://user:1080#secretpass@broken.invalid"))
    }

    func testSuggestedNameFallsBackToHostPortOnPasswordLeakOrDecodeFailure() throws {
        // 备注与密码完全相同 -> 回退为安全的 host:port
        let sameAsPassword = try XCTUnwrap(
            ProxyStringParser.parse("socks5://alice:s3cr3t@proxy.example.com:1080#s3cr3t")
        )
        XCTAssertEqual(sameAsPassword.password, "s3cr3t")
        XCTAssertEqual(sameAsPassword.suggestedName, "proxy.example.com:1080")

        // 备注包含长度 >= 3 的密码原文 -> 回退为安全的 host:port
        let containsPassword = try XCTUnwrap(
            ProxyStringParser.parse("http://alice:p#ss99@203.0.113.10:8080#Node-p%23ss99")
        )
        XCTAssertEqual(containsPassword.password, "p#ss99")
        XCTAssertEqual(containsPassword.suggestedName, "203.0.113.10:8080")

        // 备注百分号解码失败 -> 回退为安全的 host:port
        let badPercentRemark = try XCTUnwrap(
            ProxyStringParser.parse("socks5://alice:pass123@198.51.100.30:1080#%E7%BE")
        )
        XCTAssertEqual(badPercentRemark.password, "pass123")
        XCTAssertEqual(badPercentRemark.suggestedName, "198.51.100.30:1080")
    }

    func testParsesAtSeparatedPasswordWithMultipleColonsAndPreservesFourPartDisambiguation() throws {
        let multiColon = try XCTUnwrap(
            ProxyStringParser.parse("alice:p:a:s:s@198.51.100.10:1080")
        )
        XCTAssertNil(multiColon.kind)
        XCTAssertEqual(multiColon.host, "198.51.100.10")
        XCTAssertEqual(multiColon.port, 1080)
        XCTAssertEqual(multiColon.username, "alice")
        XCTAssertEqual(multiColon.password, "p:a:s:s")

        let dottedUserNumericColonPass = try XCTUnwrap(
            ProxyStringParser.parse("alice.bob:1234:s:s@198.51.100.10:1080")
        )
        XCTAssertEqual(dottedUserNumericColonPass.host, "198.51.100.10")
        XCTAssertEqual(dottedUserNumericColonPass.port, 1080)
        XCTAssertEqual(dottedUserNumericColonPass.username, "alice.bob")
        XCTAssertEqual(dottedUserNumericColonPass.password, "1234:s:s")

        // 四段式 `host:port:user@domain:pass` 仍保持准确区分
        let fourPartEmailUser = try XCTUnwrap(
            ProxyStringParser.parse("203.0.113.15:8080:alice@example.com:9999")
        )
        XCTAssertEqual(fourPartEmailUser.host, "203.0.113.15")
        XCTAssertEqual(fourPartEmailUser.port, 8080)
        XCTAssertEqual(fourPartEmailUser.username, "alice@example.com")
        XCTAssertEqual(fourPartEmailUser.password, "9999")
    }

    func testBatchParsingHandlesUTF8BOMCRLFLineNumbersAndHashComments() throws {
        // 单行带 UTF-8 BOM 也能正确解析
        let singleWithBOM = try XCTUnwrap(
            ProxyStringParser.parse("\u{FEFF}socks5://alice:p#ss@192.0.2.50:1080#Node-1")
        )
        XCTAssertEqual(singleWithBOM.host, "192.0.2.50")
        XCTAssertEqual(singleWithBOM.port, 1080)
        XCTAssertEqual(singleWithBOM.password, "p#ss")
        XCTAssertEqual(singleWithBOM.suggestedName, "Node-1")

        // 第 1 行：带 BOM 的整行 `#` 注释（忽略）
        // 第 2 行：有效代理带 `#HK-01` 备注（不得误当注释）
        // 第 3 行：无效行（CRLF 换行下必须严格报 lineNumber == 3，而非 5）
        // 第 4 行：纯空白行（忽略）
        // 第 5 行：缩进 `#` 整行注释（忽略）
        // 第 6 行：多冒号密码的无 scheme 代理
        let crlfBatch = [
            "\u{FEFF}# 批量代理清单",
            "socks5://u1:p#1@198.51.100.1:1080#HK-01",
            "not-a-valid-proxy.invalid",
            "   \t  ",
            "   # 备用节点",
            "alice:p:a:s:s@203.0.113.2:8080"
        ].joined(separator: "\r\n")

        let lines = ProxyStringParser.parseBatch(crlfBatch)
        XCTAssertEqual(lines.count, 3)

        XCTAssertEqual(lines[0].lineNumber, 2)
        XCTAssertEqual(lines[0].parsed?.host, "198.51.100.1")
        XCTAssertEqual(lines[0].parsed?.password, "p#1")
        XCTAssertEqual(lines[0].parsed?.suggestedName, "HK-01")

        XCTAssertEqual(lines[1].lineNumber, 3)
        XCTAssertNil(lines[1].parsed)

        XCTAssertEqual(lines[2].lineNumber, 6)
        XCTAssertEqual(lines[2].parsed?.host, "203.0.113.2")
        XCTAssertEqual(lines[2].parsed?.port, 8080)
        XCTAssertEqual(lines[2].parsed?.username, "alice")
        XCTAssertEqual(lines[2].parsed?.password, "p:a:s:s")

        // 单独 `\r` 换行也保持精确物理行号
        let crBatch = "http://192.0.2.1:8080\r# comment\rbad.invalid"
        let crLines = ProxyStringParser.parseBatch(crBatch)
        XCTAssertEqual(crLines.count, 2)
        XCTAssertEqual(crLines[0].lineNumber, 1)
        XCTAssertEqual(crLines[0].parsed?.host, "192.0.2.1")
        XCTAssertEqual(crLines[1].lineNumber, 3)
        XCTAssertNil(crLines[1].parsed)
    }

    func testURLFragmentAtHostPortNeverHijacksAuthorityWhilePreservingSpecialPasswordChars() throws {
        // 1. 认证 URL 的 fragment 含 `@word:digits` 时，不得劫持真实主机
        let authWithAtFragment = try XCTUnwrap(
            ProxyStringParser.parse("socks5://alice:secret@198.51.100.2:1080#HK@v1:2")
        )
        XCTAssertEqual(authWithAtFragment.kind, .socks5)
        XCTAssertEqual(authWithAtFragment.host, "198.51.100.2")
        XCTAssertEqual(authWithAtFragment.port, 1080)
        XCTAssertEqual(authWithAtFragment.username, "alice")
        XCTAssertEqual(authWithAtFragment.password, "secret")
        XCTAssertEqual(authWithAtFragment.suggestedName, "HK@v1:2")

        // 2. 无认证 URL 的 fragment 含 `@word:digits` 时，直接按无认证主机返回
        let plainWithAtFragment = try XCTUnwrap(
            ProxyStringParser.parse("socks5://198.51.100.2:1080#HK@node:1")
        )
        XCTAssertEqual(plainWithAtFragment.kind, .socks5)
        XCTAssertEqual(plainWithAtFragment.host, "198.51.100.2")
        XCTAssertEqual(plainWithAtFragment.port, 1080)
        XCTAssertNil(plainWithAtFragment.username)
        XCTAssertNil(plainWithAtFragment.password)
        XCTAssertEqual(plainWithAtFragment.suggestedName, "HK@node:1")

        // 3. 密码含未转义 `#`、`?`、`/` 且/或 fragment 含 `@v1:2` 时仍兼容解析
        let hashPassword = try XCTUnwrap(
            ProxyStringParser.parse("socks5://alice:p#ss@198.51.100.2:1080")
        )
        XCTAssertEqual(hashPassword.kind, .socks5)
        XCTAssertEqual(hashPassword.host, "198.51.100.2")
        XCTAssertEqual(hashPassword.port, 1080)
        XCTAssertEqual(hashPassword.username, "alice")
        XCTAssertEqual(hashPassword.password, "p#ss")
        XCTAssertNil(hashPassword.suggestedName)

        let hashPasswordWithAtFragment = try XCTUnwrap(
            ProxyStringParser.parse("socks5://alice:p#ss@198.51.100.2:1080#HK@v1:2")
        )
        XCTAssertEqual(hashPasswordWithAtFragment.host, "198.51.100.2")
        XCTAssertEqual(hashPasswordWithAtFragment.port, 1080)
        XCTAssertEqual(hashPasswordWithAtFragment.username, "alice")
        XCTAssertEqual(hashPasswordWithAtFragment.password, "p#ss")
        XCTAssertEqual(hashPasswordWithAtFragment.suggestedName, "HK@v1:2")

        let querySlashPassword = try XCTUnwrap(
            ProxyStringParser.parse("http://alice:p?ss/1@proxy.example.com:8080")
        )
        XCTAssertEqual(querySlashPassword.kind, .httpConnect)
        XCTAssertEqual(querySlashPassword.host, "proxy.example.com")
        XCTAssertEqual(querySlashPassword.port, 8080)
        XCTAssertEqual(querySlashPassword.username, "alice")
        XCTAssertEqual(querySlashPassword.password, "p?ss/1")
        XCTAssertNil(querySlashPassword.suggestedName)
    }

    func testFourPartColonPasswordWithAtAndDigitsDoesNotFallbackToBogusHost() throws {
        let fourPartAtDigits = try XCTUnwrap(
            ProxyStringParser.parse("192.0.2.10:8080:alice:p@ss:1234")
        )
        XCTAssertNil(fourPartAtDigits.kind)
        XCTAssertEqual(fourPartAtDigits.host, "192.0.2.10")
        XCTAssertEqual(fourPartAtDigits.port, 8080)
        XCTAssertEqual(fourPartAtDigits.username, "alice")
        XCTAssertEqual(fourPartAtDigits.password, "p@ss:1234")

        // 普通 `user:pass@host:port`（含点域名样式用户名）仍正确解析，不得回归
        let dottedUserAtHost = try XCTUnwrap(
            ProxyStringParser.parse("alice.corp:secret@proxy.example.com:8080")
        )
        XCTAssertNil(dottedUserAtHost.kind)
        XCTAssertEqual(dottedUserAtHost.host, "proxy.example.com")
        XCTAssertEqual(dottedUserAtHost.port, 8080)
        XCTAssertEqual(dottedUserAtHost.username, "alice.corp")
        XCTAssertEqual(dottedUserAtHost.password, "secret")
    }

    func testSchemePrefixedFourPartColonFormatRemainsSupported() throws {
        let ipv4 = try XCTUnwrap(ProxyStringParser.parse("socks5://192.0.2.10:1080:alice:secret"))
        XCTAssertEqual(ipv4.kind, .socks5)
        XCTAssertEqual(ipv4.host, "192.0.2.10")
        XCTAssertEqual(ipv4.port, 1080)
        XCTAssertEqual(ipv4.username, "alice")
        XCTAssertEqual(ipv4.password, "secret")

        let ipv6WithFragment = try XCTUnwrap(ProxyStringParser.parse("http://[2001:db8::1]:8080:alice:secret#HK"))
        XCTAssertEqual(ipv6WithFragment.kind, .httpConnect)
        XCTAssertEqual(ipv6WithFragment.host, "2001:db8::1")
        XCTAssertEqual(ipv6WithFragment.port, 8080)
        XCTAssertEqual(ipv6WithFragment.username, "alice")
        XCTAssertEqual(ipv6WithFragment.password, "secret")
        XCTAssertEqual(ipv6WithFragment.suggestedName, "HK")

        // 含 `@` 的损坏 URI 仍被拒绝，不得误解析
        XCTAssertNil(ProxyStringParser.parse("socks5://user:1080#secretpass@broken.invalid"))
    }

    func testLaterReadingStaysLinearOnHostileAtSignLines() throws {
        let hostileAtOnly = "#" + String(repeating: "@", count: 3800)
        let hostileRepeatedEndpoints = "?a" + String(repeating: "@1.1.1.1:80#", count: 300)
        let validLongPasswordWithManyAts = "socks5://alice:p#" + String(repeating: "@", count: 3500) + "@192.0.2.1:1080#OK"

        let start = Date()
        for _ in 0..<20 {
            XCTAssertNil(ProxyStringParser.parse(hostileAtOnly))
            XCTAssertNil(ProxyStringParser.parse(hostileRepeatedEndpoints))
            let parsed = try XCTUnwrap(ProxyStringParser.parse(validLongPasswordWithManyAts))
            XCTAssertEqual(parsed.host, "192.0.2.1")
            XCTAssertEqual(parsed.port, 1080)
            XCTAssertEqual(parsed.username, "alice")
            XCTAssertEqual(parsed.suggestedName, "OK")
        }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 2.0, "含大量 `@` 的近 4KB 行解析应保持线性时间，实际耗时 \(elapsed)s")
    }
}
