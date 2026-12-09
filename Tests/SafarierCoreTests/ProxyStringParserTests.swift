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
        XCTAssertNotNil(ProxyStringParser.parseForAutoFill(oldValue: "1.2.3.4:8080:u:", newValue: "1.2.3.4:8080:u:p"))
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
}
