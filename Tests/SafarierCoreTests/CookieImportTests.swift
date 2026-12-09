import XCTest
@testable import SafarierCore

final class CookieImportTests: XCTestCase {
    func testParsesJSONArrayAndObject() throws {
        let json = """
        [
          {
            "name": "session_id",
            "value": "abc123",
            "domain": ".example.com",
            "path": "/",
            "secure": true,
            "httpOnly": true,
            "expirationDate": 1893456000,
            "sameSite": "lax"
          },
          {
            "name": "",
            "value": "ignored",
            "domain": "example.com"
          }
        ]
        """
        let result = try CookieImportParser.parse(json)
        XCTAssertEqual(result.format, .json)
        XCTAssertEqual(result.cookies.count, 1)
        XCTAssertEqual(result.skippedCount, 1)

        let cookie = try XCTUnwrap(result.cookies.first)
        XCTAssertEqual(cookie.name, "session_id")
        XCTAssertEqual(cookie.value, "abc123")
        XCTAssertEqual(cookie.domain, ".example.com")
        XCTAssertTrue(cookie.isSecure)
        XCTAssertTrue(cookie.isHTTPOnly)
        XCTAssertEqual(cookie.sameSitePolicy, .sameSiteLax)

        let wrapped = #"{"cookies":[{"name":"a","value":"1","domain":"example.org","expires":1893456000000}]}"#
        let wrappedResult = try CookieImportParser.parse(wrapped)
        XCTAssertEqual(wrappedResult.cookies.count, 1)
        XCTAssertNotNil(wrappedResult.cookies.first?.expiresDate)
    }

    func testParsesNetscapeFormat() throws {
        let netscape = """
        # Netscape HTTP Cookie File
        .example.com\tTRUE\t/\tTRUE\t1893456000\tsid\tval=1\t2
        #HttpOnly_app.example.com\tFALSE\t/app\tFALSE\t0\ttoken\txyz
        malformed_line
        """
        let result = try CookieImportParser.parse(netscape)
        XCTAssertEqual(result.format, .netscape)
        XCTAssertEqual(result.cookies.count, 2)
        XCTAssertEqual(result.skippedCount, 1)
        XCTAssertEqual(result.cookies[0].value, "val=1\t2")
        XCTAssertTrue(result.cookies[0].isSecure)
        XCTAssertTrue(result.cookies[1].isHTTPOnly)
        XCTAssertNil(result.cookies[1].expiresDate)
    }

    func testErrorsOnEmptyOrInvalidInput() {
        XCTAssertThrowsError(try CookieImportParser.parse("   ")) { error in
            XCTAssertEqual(error as? CookieImportError, .emptyInput)
        }
        XCTAssertThrowsError(try CookieImportParser.parse("[invalid"))
        XCTAssertThrowsError(try CookieImportParser.parse("# only comments")) { error in
            XCTAssertEqual(error as? CookieImportError, .noValidCookies)
        }
    }

    func testParsesUTF8BOMJSONAndNetscapeEmptyValueCookie() throws {
        let bomJSON = "\u{FEFF}[{\"name\":\"sid\",\"value\":\"abc\",\"domain\":\".example.com\"}]"
        let jsonResult = try CookieImportParser.parse(bomJSON)
        XCTAssertEqual(jsonResult.format, .json)
        XCTAssertEqual(jsonResult.cookies.count, 1)
        XCTAssertEqual(jsonResult.cookies[0].name, "sid")

        // 末尾空值 Cookie 以 \t 结尾，绝不能被裁剪导致字段数从 7 掉到 6
        let netscapeEmptyVal = ".example.com\tTRUE\t/\tFALSE\t0\tflag\t"
        let netscapeResult = try CookieImportParser.parse(netscapeEmptyVal)
        XCTAssertEqual(netscapeResult.format, .netscape)
        XCTAssertEqual(netscapeResult.cookies.count, 1)
        XCTAssertEqual(netscapeResult.skippedCount, 0)
        XCTAssertEqual(netscapeResult.cookies[0].name, "flag")
        XCTAssertEqual(netscapeResult.cookies[0].value, "")
    }

    func testIgnoresBooleanAndNonFiniteTimestampsAndSkipsNonObjectArrayItems() throws {
        let json = """
        [
          null,
          "bad-entry",
          {
            "name": "bool_exp",
            "value": "v1",
            "domain": ".example.com",
            "expirationDate": true
          },
          {
            "name": "inf_exp",
            "value": "v2",
            "domain": ".example.com",
            "expires": "inf"
          }
        ]
        """
        let result = try CookieImportParser.parse(json)
        XCTAssertEqual(result.cookies.count, 2)
        XCTAssertEqual(result.skippedCount, 2)
        // JSON true 不能被 NSNumber 误判为 1970-01-01 已过期时间，"inf" 也不能生成非法日期
        XCTAssertNil(result.cookies[0].expiresDate)
        XCTAssertNil(result.cookies[1].expiresDate)

        let netscapeNonFinite = ".example.com\tTRUE\t/\tFALSE\tinf\tsid\tval"
        let netscapeResult = try CookieImportParser.parse(netscapeNonFinite)
        XCTAssertEqual(netscapeResult.cookies.count, 1)
        XCTAssertNil(netscapeResult.cookies[0].expiresDate)
    }

    func testCookieFileLoaderValidatesSymlinkDirectorySizeAndEncoding() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cookie-loader-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let validFile = dir.appendingPathComponent("cookies.json")
        try #"[{"name":"a","value":"1","domain":".example.com"}]"#.write(to: validFile, atomically: true, encoding: .utf8)

        let symlink = dir.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: validFile)
        XCTAssertEqual(try CookieFileLoader.load(from: symlink), #"[{"name":"a","value":"1","domain":".example.com"}]"#)

        XCTAssertThrowsError(try CookieFileLoader.load(from: dir)) { error in
            XCTAssertEqual(error as? CookieImportFileError, .directoryNotAllowed)
        }
        XCTAssertThrowsError(try CookieFileLoader.load(from: URL(string: "https://example.com/cookies.json")!)) { error in
            XCTAssertEqual(error as? CookieImportFileError, .notLocalFile)
        }
        XCTAssertThrowsError(try CookieFileLoader.load(from: validFile, maxBytes: 8)) { error in
            XCTAssertEqual(error as? CookieImportFileError, .fileTooLarge(maxBytes: 8))
        }

        let invalidUTF8 = dir.appendingPathComponent("bad.bin")
        try Data([0xFF, 0xFE, 0x80]).write(to: invalidUTF8)
        XCTAssertThrowsError(try CookieFileLoader.load(from: invalidUTF8)) { error in
            XCTAssertEqual(error as? CookieImportFileError, .invalidUTF8)
        }
    }
}
