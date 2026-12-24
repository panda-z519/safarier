import CryptoKit
import XCTest
@testable import SafarierCore

final class UserScriptMatcherTests: XCTestCase {
    private enum Kind { case match, include }

    /// 规则、应匹配地址、不应匹配地址。
    private let cases: [(Kind, String, [String], [String])] = [
        // WebExtensions 匹配模式，收紧 <all_urls> 与 *://*/* 不放行 file:// 与 ftp://
        (.match, "<all_urls>", ["http://example.org/", "https://a.org/some/path/"], ["resource://a/b/c/", "about:blank", "data:text/html,x", "file:///a/", "ftp://ftp.example.org/"]),
        (.match, "*://*/*", ["http://example.org/", "https://a.org/some/path/", "http://a.org:8080/x?y=1"], ["ftp://ftp.example.org/", "file:///a/", "about:srcdoc"]),
        (.match, "*://*.mozilla.org/*",
         ["http://mozilla.org/", "https://mozilla.org/", "http://a.mozilla.org/", "http://a.b.mozilla.org/", "https://b.mozilla.org/path/"],
         ["ftp://mozilla.org/", "http://mozilla.com/", "http://firefox.org/", "https://notmozilla.org/", "https://mozilla.org.evil.test/", "https://evil.test/?http://a.mozilla.org/"]),
        (.match, "*://mozilla.org/", ["http://mozilla.org/", "https://mozilla.org/", "https://mozilla.org/#top"], ["http://a.mozilla.org/", "http://mozilla.org/a", "https://mozilla.org/?a"]),
        (.match, "https://mozilla.org:8080/", ["https://mozilla.org:8080/"], ["https://a.mozilla.org:8080/", "https://mozilla.org:8081/", "https://mozilla.org/"]),
        (.match, "https://*/path", ["https://mozilla.org/path", "https://a.mozilla.org/path"], ["http://mozilla.org/path", "https://mozilla.org/path/", "https://mozilla.org/", "https://mozilla.org/path?foo=1"]),
        (.match, "https://*/path/", ["https://mozilla.org/path/"], ["https://mozilla.org/path", "https://mozilla.org/path/?foo=1"]),
        (.match, "https://mozilla.org/*", ["https://mozilla.org/", "https://mozilla.org/path/to/doc?foo=1"], ["http://mozilla.org/path", "https://mozilla.com/path"]),
        (.match, "https://mozilla.org/a/b/c/", ["https://mozilla.org/a/b/c/", "https://mozilla.org/a/b/c/#section1"], ["https://mozilla.org/a/b/c"]),
        (.match, "https://mozilla.org/*/b/*/", ["https://mozilla.org/a/b/c/", "https://mozilla.org/d/b/f/", "https://mozilla.org/a/b/c/d/"], ["https://mozilla.org/b/*/", "https://mozilla.org/a/b/", "https://mozilla.org/a/b/c/d/?foo"]),
        (.match, "file:///blah/*", ["file:///blah/", "file:///blah/bleh"], ["file:///bleh/", "https://blah/blah/"]),
        (.match, "https://mozilla.org/#a", [], ["https://mozilla.org/", "https://mozilla.org/#a"]),
        (.match, "resource://path/", [], ["resource://path/", "https://path/"]),
        // 端口、大小写、凭据、IPv6 与国际化地址
        (.match, "http://localhost/*", ["http://localhost/", "http://localhost:3000/x"], ["https://localhost/"]),
        (.match, "https://example.com:443/*", ["https://example.com/"], ["https://example.com:8443/"]),
        (.match, "http://example.com:*/*", ["http://example.com/", "http://example.com:81/"], []),
        (.match, "*://*.example.com:8080/*", ["http://a.example.com:8080/", "http://example.com:8080/"], ["http://a.example.com/"]),
        (.match, "HTTPS://Example.COM/Path", ["https://example.com/Path"], ["https://example.com/path"]),
        (.match, "https://example.com/*", ["https://user:pw@example.com/x"], ["https://example.com@evil.test/", "https://example.com:pw@evil.test/x"]),
        (.match, "http://[::1]:8080/*", ["http://[::1]:8080/x"], ["http://[::1]/x"]),
        (.match, "https://example.com/a?b=*", ["https://example.com/a?b=1"], ["https://example.com/axb=1"]),
        (.match, "https://example.com/日本*", ["https://example.com/%E6%97%A5%E6%9C%AC/x"], ["https://example.com/x"]),
        (.match, "https://bücher.example/*", ["https://xn--bcher-kva.example/x"], ["https://bucher.example/x"]),
        // Tampermonkey @match 与 .tld 公共后缀
        (.match, "http*://example.com/*", ["http://example.com/", "https://example.com/"], ["file:///example.com/"]),
        (.match, "http://*/foo*", ["http://example.com/foo/bar.html", "http://www.google.com/foo"], ["http://example.com/bar", "https://example.com/foo"]),
        (.match, "https://*.tampermonkey.net/foo*bar", ["https://tampermonkey.net/foo/baz/bar", "https://docs.tampermonkey.net/foobar"], ["https://tampermonkey.net/foo", "https://evil.test/foo?tampermonkey.net/foobar"]),
        (.match, "*://www.google.tld/*", ["https://www.google.com/", "https://www.google.co.uk/search", "https://www.google.de/"], ["https://www.google.evil.com/", "https://www.google.com.evil.test/", "https://google.com/"]),
        (.match, "*://*.google.*/*", ["https://google.com/", "https://www.google.com.hk/"], ["https://www.google.evil.com/", "https://evilgoogle.com/"]),
        // Tampermonkey @include 与防 Query/Fragment 欺骗
        (.include, "*://www.google.tld/*", ["https://www.google.com/", "http://www.google.co.jp/x"], ["https://www.google.evil.com/", "https://evil.test/?http://www.google.com/"]),
        (.include, "http://www.tampermonkey.net/*", ["http://www.tampermonkey.net/", "http://www.tampermonkey.net/a?b#c"], ["https://www.tampermonkey.net/", "http://www.tampermonkey.net:8080/"]),
        (.include, "*://tmnk.net/*", ["http://tmnk.net/", "https://tmnk.net/x"], ["https://example.com/?http://tmnk.net/", "https://example.com/#http://tmnk.net/", "https://a.tmnk.net/", "file:///tmnk.net/", "ftp://tmnk.net/"]),
        (.include, "http://*", ["http://example.com/", "http://a.example/b/c?d"], ["https://example.com/"]),
        (.include, "https://*example.com*", ["https://www.example.com/x", "https://example.com/"], ["https://evil.test/?example.com", "https://evil.test/example.com", "https://evil.test/#example.com"]),
        (.include, "/^https:\\/\\/www\\.tampermonkey\\.net\\/.*$/", ["https://www.tampermonkey.net/x"], ["http://www.tampermonkey.net/x", "https://evil.test/?https://www.tampermonkey.net/x"]),
        (.include, "/EXAMPLE\\.com\\/(a|b)$/i", ["https://example.com/a", "https://example.com/b#c"], ["https://example.com/c"]),
        (.include, "/[/", [], ["https://example.com/x"]),
        (.include, "*", ["http://example.com/", "https://example.com/x"], ["file:///etc/hosts", "ftp://example.com/", "about:blank"]),
        (.include, "<all_urls>", ["http://example.com/", "https://example.com/x"], ["file:///etc/hosts", "ftp://example.com/", "data:text/html,hi"]),
        (.include, "*.example.com/*", ["https://www.example.com/x"], ["https://example.com/x"]),
        (.include, "http://localhost:8080/*", ["http://localhost:8080/test"], ["http://localhost/test", "http://localhost:8081/test"]),
        (.include, "file:///Users/*", ["file:///Users/me/a.html"], ["https://example.com/Users/a.html"]),
        (.include, "https://example.com/$a+(b).c", ["https://example.com/$a+(b).c"], ["https://example.com/$a+(b)xc"]),
    ]

    func testMatchAndIncludeTable() throws {
        for (kind, rule, matching, nonMatching) in cases {
            let rules = kind == .match
                ? UserScriptRules(matches: [rule])
                : UserScriptRules(includes: [rule])
            for (addresses, expected) in [(matching, true), (nonMatching, false)] {
                for address in addresses {
                    let url = try XCTUnwrap(URL(string: address), address)
                    XCTAssertEqual(rules.matches(url), expected, "\(kind) rule \(rule) on \(address)")
                }
            }
        }
    }

    func testExcludesAndUserStyleCompatibility() throws {
        let cssContent = """
        /* ==UserStyle==
        @name         Style Rules
        @match        *://*/*
        @match        file:///*
        @exclude      *://*/admin*
        @exclude      /secret/
        @exclude      *private*
        @exclude-match *://*.bank.example/*
        ==/UserStyle== */
        body { color: #111; }
        """
        let cssFile = URL(fileURLWithPath: "/tmp/Style Rules.user.css")
        let parsed = try XCTUnwrap(UserscriptParser.parse(content: cssContent, filename: "Style Rules.user.css", fileURL: cssFile))
        XCTAssertEqual(parsed.type, "css")

        let answers: [(String, Bool)] = [
            ("https://example.com/", true),
            ("https://example.com/admin/x", false),
            ("https://example.com/secret", false),
            ("https://bank.example/", false),
            ("https://www.bank.example/x", false),
            ("file:///Users/me/a.html", true),
            ("file:///Users/me/private.html", false),
            ("ftp://example.com/file", false),
        ]
        for (address, expected) in answers {
            XCTAssertEqual(
                UserscriptMatcher.matches(script: parsed, urlString: address, isTopFrame: true, blacklist: []),
                expected,
                "address: \(address)"
            )
        }
    }

    /// 恶意构造的长地址不得导致通配符或正则表达式灾难回溯（ReDoS）。
    func testHostileAddressesDoNotCauseReDoS() throws {
        let address = "https://example.com/" + String(repeating: "a", count: 20_000)
        let starURL = try XCTUnwrap(URL(string: address))
        let bangURL = try XCTUnwrap(URL(string: address + "!"))

        let stars = UserScriptRules(matches: ["https://example.com/" + String(repeating: "*a", count: 30) + "*b"])
        let nestedInclude = UserScriptRules(includes: ["/^https:\\/\\/example\\.com\\/(a+)+$/"])
        let nestedExclude = UserScriptRules(matches: ["*://*/*"], excludes: ["/^https:\\/\\/example\\.com\\/(a+)+$/"])

        let started = Date()
        XCTAssertFalse(stars.matches(starURL))
        XCTAssertFalse(nestedInclude.matches(bangURL))
        XCTAssertFalse(nestedExclude.matches(bangURL), "超时无法判定的排除规则必须按安全优先视为命中排除")
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }

    // MARK: - SRI 校验和与 Tampermonkey 版本比较

    func testUserScriptIntegrityChecksums() {
        let data = Data("hello".utf8)
        let md5Hex = "5d41402abc4b2a76b9719d911017c592"
        let sha1Hex = Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let sha256Hex = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
        let sha384Hex = SHA384.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let sha512Hex = SHA512.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let address = "https://cdn.example/lib.js"

        for validSuffix in [
            "",
            "#",
            "#section",
            "#sha256=\(sha256Hex)",
            "#sha256=\(sha256Hex.uppercased())",
            "#sha256-LPJNul+wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ=",
            "#sha256=LPJNul-wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ",
            "#sha384=\(sha384Hex)",
            "#sha512=\(sha512Hex)",
            "#sha1=\(sha1Hex)",
            "#md5=\(md5Hex)",
            "#md5=\(md5Hex),sha256=\(sha256Hex)",
            "#md5=\(md5Hex);sha256=\(sha256Hex)",
            "#sha256=\(sha256Hex),sha512=\(sha512Hex)",
        ] {
            XCTAssertTrue(UserScriptIntegrity.accepts(data, for: address + validSuffix), validSuffix)
        }

        for invalidSuffix in [
            "#sha256=",
            "#sha256=\(sha256Hex.dropLast())",
            "#sha256=00",
            "#sha384=deadbeef",
            "#sha512=deadbeef",
            "#md5=0000",
            "#sha256=\(sha256Hex),md5=0000",
            "#md5=0000,sha256=\(sha256Hex)",
            "#md5=0000;sha256=\(sha256Hex)",
            "#sha256=0000,md5=\(md5Hex)",
            "#sha512=deadbeef,md5=\(md5Hex)",
        ] {
            XCTAssertFalse(UserScriptIntegrity.accepts(data, for: address + invalidSuffix), invalidSuffix)
        }
    }

    func testUserScriptIntegrityMultiHashPreventsWeakTrailingDowngrade() {
        let data = Data("trusted-library-body".utf8)
        let md5Hex = Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let sha1Hex = Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let sha256Hex = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let sha384Hex = SHA384.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let sha512Hex = SHA512.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let address = "https://cdn.example/sri.js"

        // 强错 + 弱对必拒（彻底阻断尾随弱算法覆盖强算法的降级绕过）
        XCTAssertFalse(UserScriptIntegrity.accepts(data, for: "\(address)#sha256=0000,md5=\(md5Hex)"))
        XCTAssertFalse(UserScriptIntegrity.accepts(data, for: "\(address)#sha512=deadbeef;md5=\(md5Hex)"))
        XCTAssertFalse(UserScriptIntegrity.accepts(data, for: "\(address)#sha384=deadbeef,sha1=\(sha1Hex)"))
        XCTAssertFalse(UserScriptIntegrity.accepts(data, for: "\(address)#md5=\(md5Hex),sha256=deadbeef"))

        // 强对 + 弱错必拒（全量 AND 校验）
        XCTAssertFalse(UserScriptIntegrity.accepts(data, for: "\(address)#sha256=\(sha256Hex),md5=0000"))
        XCTAssertFalse(UserScriptIntegrity.accepts(data, for: "\(address)#md5=0000,sha256=\(sha256Hex)"))
        XCTAssertFalse(UserScriptIntegrity.accepts(data, for: "\(address)#sha512=\(sha512Hex);sha1=0000"))
        XCTAssertFalse(UserScriptIntegrity.accepts(data, for: "\(address)#sha256=\(sha256Hex),md5="))

        // 多强一错必拒
        XCTAssertFalse(UserScriptIntegrity.accepts(data, for: "\(address)#sha512=\(sha512Hex),sha256=0000"))
        XCTAssertFalse(UserScriptIntegrity.accepts(data, for: "\(address)#sha256=\(sha256Hex),sha256=0000"))

        // 多强同对通过（含混入未知算法时忽略未知、校验全部受支持算法）
        XCTAssertTrue(UserScriptIntegrity.accepts(data, for: "\(address)#sha256=\(sha256Hex),sha512=\(sha512Hex)"))
        XCTAssertTrue(UserScriptIntegrity.accepts(data, for: "\(address)#sha384=\(sha384Hex);sha512=\(sha512Hex)"))
        XCTAssertTrue(UserScriptIntegrity.accepts(data, for: "\(address)#md5=\(md5Hex),sha256=\(sha256Hex),sha512=\(sha512Hex)"))
        XCTAssertTrue(UserScriptIntegrity.accepts(data, for: "\(address)#unknown=ignored,sha256=\(sha256Hex),sha512=\(sha512Hex)"))
    }

    func testIncludeQueryPathSpoofingAndEdgeNormalization() throws {
        // 1. 无 `://` 但含 `/` 且首段无 `?`：按 `scheme = "*"` 拆分走 `.parts`，阻断 Query/Path 欺骗
        let noSchemeCases: [(String, [String], [String])] = [
            (
                "*.example.com/*",
                ["https://www.example.com/a", "http://sub.example.com/path?x=1"],
                [
                    "https://example.com/a",
                    "https://evil.test/?a.example.com/x",
                    "https://evil.test/foo.example.com/x",
                    "https://evil.test/#a.example.com/x",
                ]
            ),
            (
                "www.google.tld/*",
                ["https://www.google.com/search", "http://www.google.co.uk/"],
                [
                    "https://evil.test/?www.google.com/",
                    "https://evil.test/www.google.com/",
                    "https://www.google.com:8443/search",
                ]
            ),
            (
                "example.com/admin/*",
                ["https://example.com/admin/panel"],
                [
                    "https://evil.test/example.com/admin/panel",
                    "https://evil.test/?example.com/admin/panel",
                ]
            ),
        ]
        for (rule, matching, nonMatching) in noSchemeCases {
            let compiled = UserScriptRules(includes: [rule])
            for raw in matching {
                XCTAssertTrue(compiled.matches(try XCTUnwrap(URL(string: raw))), "rule \(rule) should match \(raw)")
            }
            for raw in nonMatching {
                XCTAssertFalse(compiled.matches(try XCTUnwrap(URL(string: raw))), "rule \(rule) must reject \(raw)")
            }
        }

        // 首段含 `?` 的无协议通配符不被误拆为主机
        let queryGlob = UserScriptRules(includes: ["*?next=/home"])
        XCTAssertTrue(queryGlob.matches(try XCTUnwrap(URL(string: "https://example.com/login?next=/home"))))

        // 2. `.schemeGlob` 遇路径 `/` 前，禁止主机段任意非尾部 `*` 跨过 `/`
        let schemeGlobCases: [(String, [String], [String])] = [
            (
                "https://a*example.com*",
                ["https://a.sub.example.com/x", "https://aexample.com/"],
                [
                    "https://a.evil.test/?example.com",
                    "https://a.evil.test/example.com",
                    "https://a.evil.test/path?q=example.com",
                ]
            ),
            (
                "https://**example.com*",
                ["https://www.example.com/x", "https://example.com/"],
                [
                    "https://evil.test/?example.com",
                    "https://evil.test/example.com",
                ]
            ),
            (
                "https://foo*bar*baz*",
                ["https://foo1bar2baz.test/p"],
                [
                    "https://foo1bar.test/baz",
                    "https://foo.test/?bar=baz",
                ]
            ),
        ]
        for (rule, matching, nonMatching) in schemeGlobCases {
            let compiled = UserScriptRules(includes: [rule])
            for raw in matching {
                XCTAssertTrue(compiled.matches(try XCTUnwrap(URL(string: raw))), "schemeGlob \(rule) should match \(raw)")
            }
            for raw in nonMatching {
                XCTAssertFalse(compiled.matches(try XCTUnwrap(URL(string: raw))), "schemeGlob \(rule) must reject \(raw)")
            }
        }

        // 3. `/profile:/` 不得被误判为显式 `file:` 协议规则
        let profileRegex = UserScriptRules(includes: ["/profile:/"])
        XCTAssertTrue(profileRegex.matches(try XCTUnwrap(URL(string: "https://example.com/profile:/edit"))))
        XCTAssertFalse(profileRegex.matches(try XCTUnwrap(URL(string: "file:///Users/me/profile:/edit"))))

        let underscoreFileRegex = UserScriptRules(includes: ["/my_file:/"])
        XCTAssertFalse(underscoreFileRegex.matches(try XCTUnwrap(URL(string: "file:///Users/me/my_file:/x"))))

        let explicitFileRegex = UserScriptRules(includes: ["/^file:\\/\\/\\/Users\\//"])
        XCTAssertTrue(explicitFileRegex.matches(try XCTUnwrap(URL(string: "file:///Users/me/a.html"))))

        // 4. `file://localhost/` 与 `file:///` 双向归一，其他非空 file 主机拒绝
        let includeFileLocalhost = UserScriptRules(includes: ["file://localhost/Users/*"])
        XCTAssertTrue(includeFileLocalhost.matches(try XCTUnwrap(URL(string: "file:///Users/me/a.html"))))
        XCTAssertTrue(includeFileLocalhost.matches(try XCTUnwrap(URL(string: "file://localhost/Users/me/a.html"))))

        let includeFileEmpty = UserScriptRules(includes: ["file:///Users/*"])
        XCTAssertTrue(includeFileEmpty.matches(try XCTUnwrap(URL(string: "file://localhost/Users/me/a.html"))))

        let matchFileLocalhost = UserScriptRules(matches: ["file://localhost/blah/*"])
        XCTAssertTrue(matchFileLocalhost.matches(try XCTUnwrap(URL(string: "file:///blah/doc.html"))))
        XCTAssertTrue(matchFileLocalhost.matches(try XCTUnwrap(URL(string: "file://localhost/blah/doc.html"))))

        let matchFileOtherHost = UserScriptRules(matches: ["file://otherhost/blah/*"])
        XCTAssertFalse(matchFileOtherHost.matches(try XCTUnwrap(URL(string: "file:///blah/doc.html"))))
        let includeFileOtherHost = UserScriptRules(includes: ["file://otherhost/blah/*"])
        XCTAssertFalse(includeFileOtherHost.matches(try XCTUnwrap(URL(string: "file:///blah/doc.html"))))

        // 5. `@match` 主机中间非法 `*` 一律拒绝
        let illegalMatchHosts = [
            "https://ex*ample.com/*",
            "https://*example.com/*",
            "https://a*.example.com/*",
            "https://*.*.example.com/*",
            "https://example.*.com/*",
            "https://*.*/*",
        ]
        for rule in illegalMatchHosts {
            let compiled = UserScriptRules(matches: [rule])
            XCTAssertFalse(
                compiled.matches(try XCTUnwrap(URL(string: "https://example.com/a"))),
                "非法 @match 主机通配符必须拒绝：\(rule)"
            )
            XCTAssertFalse(
                compiled.matches(try XCTUnwrap(URL(string: "https://a.b.example.com/a"))),
                "非法 @match 主机通配符必须拒绝：\(rule)"
            )
        }

        // 6. `javascript:` 伪协议绝不被 `<all_urls>` / `*` 匹配
        let allURLs = UserScriptRules(matches: ["<all_urls>"], includes: ["*"])
        XCTAssertFalse(allURLs.matches(try XCTUnwrap(URL(string: "javascript:alert(1)"))))
    }

    func testPublicSuffixRejectsNonStandardPortAndInvalidLabels() throws {
        for valid in ["com", "org", "uk", "co.uk", "com.cn", "org.au", "xn--fiqs8s", "xn--p1ai"] {
            XCTAssertTrue(UserScriptMatcher.isPublicSuffix(valid), "合法公共后缀应通过：\(valid)")
        }
        for invalid in [
            "a",
            "com:8443",
            "co.uk:8443",
            "com:evil",
            "1234",
            "co.12",
            "xn--",
            "xn---bad",
            "xn--bad-",
            "xn--fiqs8s:8080",
            "com/path",
            "evil.com",
        ] {
            XCTAssertFalse(UserScriptMatcher.isPublicSuffix(invalid), "非法后缀必须拒绝：\(invalid)")
        }

        let includeTLD = UserScriptRules(includes: ["*://www.google.tld/*"])
        XCTAssertTrue(includeTLD.matches(try XCTUnwrap(URL(string: "https://www.google.com/"))))
        XCTAssertTrue(includeTLD.matches(try XCTUnwrap(URL(string: "https://www.google.co.uk/search"))))
        XCTAssertTrue(includeTLD.matches(try XCTUnwrap(URL(string: "https://www.google.xn--fiqs8s/search"))))
        XCTAssertFalse(includeTLD.matches(try XCTUnwrap(URL(string: "https://www.google.com:8443/"))))
        XCTAssertFalse(includeTLD.matches(try XCTUnwrap(URL(string: "https://www.google.co.uk:8443/"))))
        XCTAssertFalse(includeTLD.matches(try XCTUnwrap(URL(string: "http://www.google.com:8080/"))))
    }

    func testRegexLengthLimitBudgetAndSupportedFlagsOnly() throws {
        let targetURL = try XCTUnwrap(URL(string: "https://example.com/item-42"))

        // 1. 仅放行已实现 flags（i / m / s），拒绝未实现或重复 flags
        XCTAssertTrue(UserScriptRules(includes: ["/EXAMPLE\\.com\\/item-42/i"]).matches(targetURL))
        XCTAssertTrue(UserScriptRules(includes: ["/^https:\\/\\/example\\.com\\/item-42$/ims"]).matches(targetURL))
        for unsupportedFlag in ["g", "u", "y", "d", "v", "ig", "iu", "iy", "ii"] {
            let rules = UserScriptRules(includes: ["/example\\.com/\(unsupportedFlag)"])
            XCTAssertFalse(rules.matches(targetURL), "未实现或重复 regex flag 必须拒绝：\(unsupportedFlag)")
        }

        // 2. 单个 `/regex/` 超过 maxRegexPatternLength 必须拒绝
        let overlongPath = String(repeating: "a", count: UserScriptMatcher.maxRegexPatternLength)
        let overlongBody = "example\\.com\\/\(overlongPath)"
        XCTAssertGreaterThan(overlongBody.utf8.count, UserScriptMatcher.maxRegexPatternLength)
        let overlongRule = UserScriptRules(includes: ["/\(overlongBody)/"])
        XCTAssertFalse(overlongRule.matches(try XCTUnwrap(URL(string: "https://example.com/\(overlongPath)"))))

        // 3. 单脚本正则数量超出 maxRegexRulesPerScript 时，超预算规则必须被拒绝
        var manyIncludes: [String] = []
        for idx in 0..<UserScriptMatcher.maxRegexRulesPerScript {
            manyIncludes.append("/never-match-rule-\(idx)/")
        }
        manyIncludes.append("/example\\.com\\/item-42/")
        let countOverflowRules = UserScriptRules(includes: manyIncludes)
        XCTAssertFalse(countOverflowRules.matches(targetURL), "超出单脚本正则数量预算的规则必须被拒绝")

        // 4. 单脚本正则累计长度超出 maxRegexTotalPatternLengthPerScript 时，超预算规则必须被拒绝
        let chunkBody = String(repeating: "z", count: 900)
        var lengthOverflowIncludes: [String] = []
        let fillerCount = (UserScriptMatcher.maxRegexTotalPatternLengthPerScript / chunkBody.utf8.count) + 1
        for _ in 0..<fillerCount {
            lengthOverflowIncludes.append("/\(chunkBody)/")
        }
        lengthOverflowIncludes.append("/example\\.com\\/item-42/")
        let lengthOverflowRules = UserScriptRules(includes: lengthOverflowIncludes)
        XCTAssertFalse(lengthOverflowRules.matches(targetURL), "超出单脚本正则累计长度预算的规则必须被拒绝")
    }

    func testIndeterminateRegexFailClosedOnExcludeAndSingleBudgetInBlacklist() throws {
        let normalURL = try XCTUnwrap(URL(string: "https://example.com/home"))

        // 1. 超长 `@exclude` 正则返回 `.indeterminate`，在排除侧按 Fail-Closed 保守排除。
        let overlongBody = "never-match-" + String(repeating: "a", count: UserScriptMatcher.maxRegexPatternLength)
        XCTAssertGreaterThan(overlongBody.utf8.count, UserScriptMatcher.maxRegexPatternLength)
        let overlongExcludeRules = UserScriptRules(matches: ["*://*/*"], excludes: ["/\(overlongBody)/"])
        XCTAssertFalse(overlongExcludeRules.matches(normalURL), "超长 @exclude 必须保守排除")
        XCTAssertTrue(UserScriptMatcher.includeOrExcludePattern("/\(overlongBody)/", urlString: normalURL.absoluteString, excluding: true))
        XCTAssertFalse(UserScriptMatcher.includeOrExcludePattern("/\(overlongBody)/", urlString: normalURL.absoluteString, excluding: false))

        // 2. 超预算 `@exclude`（条数超限 & 累计字节超限）均按 Fail-Closed 保守排除。
        var countOverflowExcludes: [String] = []
        for idx in 0...UserScriptMatcher.maxRegexRulesPerScript {
            countOverflowExcludes.append("/never-match-exclude-\(idx)/")
        }
        let countOverflowExcludeRules = UserScriptRules(matches: ["*://*/*"], excludes: countOverflowExcludes)
        XCTAssertFalse(countOverflowExcludeRules.matches(normalURL), "超条数预算的 @exclude 必须保守排除")

        let chunkBody = String(repeating: "z", count: 900)
        let fillerCount = (UserScriptMatcher.maxRegexTotalPatternLengthPerScript / chunkBody.utf8.count) + 1
        var bytesOverflowExcludes = Array(repeating: "/\(chunkBody)/", count: fillerCount)
        bytesOverflowExcludes.append("/never-match-tail/")
        let bytesOverflowExcludeRules = UserScriptRules(matches: ["*://*/*"], excludes: bytesOverflowExcludes)
        XCTAssertFalse(bytesOverflowExcludeRules.matches(normalURL), "超累计字节预算的 @exclude 必须保守排除")

        // 3. 含未支持 flag（`u` / `y` / `g`）的 `@exclude` 与 `@exclude-match` 均按 Fail-Closed 保守排除。
        for flag in ["u", "y", "g", "iu"] {
            let excludeRule = "/never-match/\(flag)"
            XCTAssertFalse(
                UserScriptRules(matches: ["*://*/*"], excludes: [excludeRule]).matches(normalURL),
                "含未支持 flag(\(flag)) 的 @exclude 必须保守排除"
            )
            XCTAssertFalse(
                UserScriptRules(matches: ["*://*/*"], excludeMatches: [excludeRule]).matches(normalURL),
                "含未支持 flag(\(flag)) 的 @exclude-match 必须保守排除"
            )
            XCTAssertTrue(
                UserScriptMatcher.isBlacklisted(urlString: normalURL.absoluteString, blacklist: [excludeRule]),
                "含未支持 flag(\(flag)) 的黑名单正则必须保守拦截"
            )
        }

        // 4. `isBlacklisted` 对 `/` 开头正则仅扣减一次预算：恰好 32 条正则不触发误杀，第 32 条正常命中，第 33 条才超预算保守拦截。
        var thirtyTwoRegexBlacklist: [String] = (0..<(UserScriptMatcher.maxRegexRulesPerScript - 1)).map { "/unused-blacklist-\($0)/" }
        thirtyTwoRegexBlacklist.append("/blocked-target/")
        XCTAssertEqual(thirtyTwoRegexBlacklist.count, UserScriptMatcher.maxRegexRulesPerScript)
        XCTAssertFalse(
            UserScriptMatcher.isBlacklisted(urlString: "https://example.com/safe", blacklist: thirtyTwoRegexBlacklist),
            "32 条黑名单正则应仅单次扣减预算，不得对非目标页误杀"
        )
        XCTAssertTrue(
            UserScriptMatcher.isBlacklisted(urlString: "https://example.com/blocked-target", blacklist: thirtyTwoRegexBlacklist),
            "第 32 条黑名单正则应正常命中"
        )
        let thirtyThreeRegexBlacklist = thirtyTwoRegexBlacklist + ["/overflow-blacklist-33/"]
        XCTAssertTrue(
            UserScriptMatcher.isBlacklisted(urlString: "https://example.com/safe", blacklist: thirtyThreeRegexBlacklist),
            "第 33 条黑名单正则超出单次匹配预算时应按 Fail-Closed 保守拦截"
        )
    }

    func testExcludePathFragmentGlobsCoexistWithNoSchemeHostInclude() throws {
        let rules = UserScriptRules(
            includes: ["*.example.com/*"],
            excludes: ["*auth/login*", "*oauth/authorize*"]
        )

        XCTAssertTrue(rules.matches(try XCTUnwrap(URL(string: "https://www.example.com/dashboard"))))
        XCTAssertTrue(rules.matches(try XCTUnwrap(URL(string: "http://sub.example.com/settings"))))
        XCTAssertFalse(rules.matches(try XCTUnwrap(URL(string: "https://www.example.com/auth/login"))))
        XCTAssertFalse(rules.matches(try XCTUnwrap(URL(string: "https://sub.example.com/v2/auth/login?next=/home"))))
        XCTAssertFalse(rules.matches(try XCTUnwrap(URL(string: "https://www.example.com/oauth/authorize?client_id=1"))))
        // 同时保持无 `://` 主机形态 `@include *.example.com/*` 防 Query/Path 欺骗。
        XCTAssertFalse(rules.matches(try XCTUnwrap(URL(string: "https://evil.test/?a.example.com/dashboard"))))
        XCTAssertFalse(rules.matches(try XCTUnwrap(URL(string: "https://evil.test/foo.example.com/dashboard"))))
    }

    func testUserScriptVersionFollowsTampermonkeyOrderAndVPrefix() {
        let ascending = [
            "Alpha-v1", "Alpha-v2", "Alpha-v10", "Beta", "0.5pre3", "0.5prelimiary", "0.6pre4", "0.6pre5",
            "0.7pre4", "0.7pre10", "1.-1", "1", "1.1a", "1.1aa", "1.1ab", "1.1b", "1.1c", "1.1.-1", "1.1",
            "1.1.1.1.1", "1.1.1.1.2", "1.9", "1.10.0-alpha", "1.10", "1.11.0-0.3.7", "1.11.0-alpha",
            "1.11.0-alpha.1", "1.11.0-alpha+1", "1.12+1", "1.12+1.1", "1.12+2", "1.12+2.1", "1.12+3",
            "1.12+4", "1.12", "2.0", "16.4", "2023-08-17.alpha", "2023-08-17", "2023-08-17_14-04",
            "2023-08-17+alpha", "2023-09-11_14-0", "20231223123456789012345",
        ]
        for (index, earlier) in ascending.enumerated() {
            for later in ascending[(index + 1)...] {
                XCTAssertTrue(UserScriptVersion.isNewer(later, than: earlier), "\(later) > \(earlier)")
                XCTAssertFalse(UserScriptVersion.isNewer(earlier, than: later), "\(earlier) < \(later)")
            }
        }
        for equalGroup in [
            ["1", "1.", "1.0", "1.0.0", "v1.0.0", "V1.0"],
            ["1.1", "1.1.0", "1.1.00"],
            ["1.10", "1.10.0"],
            ["1.12+1", "1.12+1.0"],
            ["16.4", "16.04"],
            ["2023-08-17_14-04", "2023-08-17_14-04.0"],
        ] {
            for version in equalGroup {
                XCTAssertEqual(UserScriptVersion.compare(equalGroup[0], version), .orderedSame, "\(equalGroup[0]) == \(version)")
            }
        }
        XCTAssertTrue(UserScriptVersion.isNewer("v2.0", than: "1.0.0"))
        XCTAssertEqual(UserScriptVersion.compare("v1.5", "v2.0"), .orderedAscending)
    }
}
