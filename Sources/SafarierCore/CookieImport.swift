import Foundation

public enum CookieImportFormat: Equatable, Sendable {
    case json
    case netscape
}

public struct CookieImportResult: Equatable, Sendable {
    public let cookies: [HTTPCookie]
    public let skippedCount: Int
    public let format: CookieImportFormat

    public init(cookies: [HTTPCookie], skippedCount: Int, format: CookieImportFormat) {
        self.cookies = cookies
        self.skippedCount = skippedCount
        self.format = format
    }
}

public enum CookieImportError: Error, LocalizedError, Equatable {
    case emptyInput
    case invalidJSON(String)
    case noValidCookies
    case profileUnavailable

    public var errorDescription: String? {
        switch self {
        case .emptyInput:
            return L10n.text("请粘贴 Cookie 内容或选择文件。")
        case .invalidJSON(let detail):
            return L10n.text("Cookie JSON 格式无效：%@", detail)
        case .noValidCookies:
            return L10n.text("未解析到有效的 Cookie，请检查格式（支持 JSON 数组或 Netscape cookies.txt）。")
        case .profileUnavailable:
            return L10n.text("当前环境不可导入 Cookie，请确认是持久环境且已停止运行。")
        }
    }
}

public enum CookieImportFileError: Error, LocalizedError, Equatable {
    case notLocalFile
    case directoryNotAllowed
    case fileTooLarge(maxBytes: Int)
    case invalidUTF8
    case unreadable(String)

    public var errorDescription: String? {
        switch self {
        case .notLocalFile:
            return L10n.text("仅支持读取本机 Cookie 文件，请改用「选择文件…」打开。")
        case .directoryNotAllowed:
            return L10n.text("不支持导入文件夹，请选择或拖入单个 Cookie 文件。")
        case .fileTooLarge:
            return L10n.text("文件过大（上限 5 MB），请确认选择了正确的 Cookie 文件。")
        case .invalidUTF8:
            return L10n.text("文件不是有效的 UTF-8 文本，无法解析 Cookie。")
        case .unreadable(let detail):
            return detail
        }
    }
}

public enum CookieFileLoader {
    public static let defaultMaxBytes = 5 * 1024 * 1024

    /// 安全读取本地 Cookie 文本文件：解析符号链接、拒绝目录与超大文件，并校验 UTF-8 编码。
    public static func load(from url: URL, maxBytes: Int = defaultMaxBytes) throws -> String {
        guard url.isFileURL else {
            throw CookieImportFileError.notLocalFile
        }
        let resolved = url.resolvingSymlinksInPath()
        let values: URLResourceValues
        do {
            values = try resolved.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey])
        } catch {
            throw CookieImportFileError.unreadable(error.localizedDescription)
        }
        if values.isDirectory == true || values.isRegularFile == false {
            throw CookieImportFileError.directoryNotAllowed
        }
        if let fileSize = values.fileSize, fileSize > maxBytes {
            throw CookieImportFileError.fileTooLarge(maxBytes: maxBytes)
        }
        let data: Data
        do {
            data = try Data(contentsOf: resolved, options: .mappedIfSafe)
        } catch {
            throw CookieImportFileError.unreadable(error.localizedDescription)
        }
        guard data.count <= maxBytes else {
            throw CookieImportFileError.fileTooLarge(maxBytes: maxBytes)
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw CookieImportFileError.invalidUTF8
        }
        return text
    }
}

public enum CookieImportParser {
    private static let httpOnlyPropertyKey = HTTPCookiePropertyKey("HttpOnly")

    /// 解析 JSON 数组（EditThisCookie / Cookie-Editor / AdsPower / Playwright）或 Netscape `cookies.txt`。
    public static func parse(_ raw: String) throws -> CookieImportResult {
        let withoutBOM = raw.hasPrefix("\u{FEFF}") ? String(raw.dropFirst()) : raw
        let trimmed = withoutBOM.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw CookieImportError.emptyInput }

        if trimmed.hasPrefix("[") || trimmed.hasPrefix("{") {
            return try parseJSON(trimmed)
        }
        return try parseNetscape(withoutBOM)
    }

    private static func parseJSON(_ raw: String) throws -> CookieImportResult {
        guard let data = raw.data(using: .utf8) else {
            throw CookieImportError.invalidJSON("UTF-8")
        }
        let json: Any
        do {
            json = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw CookieImportError.invalidJSON(error.localizedDescription)
        }

        let rawItems: [Any]
        if let array = json as? [Any] {
            rawItems = array
        } else if let dict = json as? [String: Any], let array = dict["cookies"] as? [Any] {
            rawItems = array
        } else {
            throw CookieImportError.invalidJSON(L10n.text("顶层应为 Cookie 数组或包含 cookies 数组的对象"))
        }

        var cookies: [HTTPCookie] = []
        var skipped = 0
        for rawItem in rawItems {
            if let item = rawItem as? [String: Any], let cookie = makeCookie(from: item) {
                cookies.append(cookie)
            } else {
                skipped += 1
            }
        }
        guard !cookies.isEmpty else { throw CookieImportError.noValidCookies }
        return CookieImportResult(cookies: cookies, skippedCount: skipped, format: .json)
    }

    private static func makeCookie(from item: [String: Any]) -> HTTPCookie? {
        guard let name = (item["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty,
              let value = item["value"] as? String,
              let rawDomain = (item["domain"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawDomain.isEmpty else {
            return nil
        }

        let path = (item["path"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "/"
        let secure = boolValue(item["secure"]) ?? false
        let httpOnly = boolValue(item["httpOnly"]) ?? boolValue(item["httponly"]) ?? false
        let isSession = boolValue(item["session"]) ?? false

        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: name,
            .value: value,
            .domain: rawDomain,
            .path: path,
        ]
        if secure {
            properties[.secure] = "TRUE"
        }
        if httpOnly {
            properties[httpOnlyPropertyKey] = "TRUE"
        }
        if !isSession, let expires = parseTimestamp(item["expirationDate"] ?? item["expires"] ?? item["expiry"]) {
            properties[.expires] = expires
        }
        if let sameSite = parseSameSite(item["sameSite"] as? String) {
            properties[.sameSitePolicy] = sameSite
        }

        return HTTPCookie(properties: properties)
    }

    private static func parseNetscape(_ raw: String) throws -> CookieImportResult {
        var cookies: [HTTPCookie] = []
        var skipped = 0

        for rawLine in raw.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            var httpOnly = false
            // 保留行尾 \t，避免空值 Cookie（最后一段为空）字段数从 7 被裁成 6。
            var content = line
            while content.first == " " { content.removeFirst() }
            if content.hasPrefix("#HttpOnly_") {
                httpOnly = true
                content = String(content.dropFirst("#HttpOnly_".count))
            } else if content.hasPrefix("#") {
                continue
            }

            let fields = content.components(separatedBy: "\t")
            guard fields.count >= 7 else {
                skipped += 1
                continue
            }

            let domain = fields[0].trimmingCharacters(in: .whitespaces)
            let path = fields[2].isEmpty ? "/" : fields[2]
            let secure = fields[3].caseInsensitiveCompare("TRUE") == .orderedSame || fields[3] == "1"
            let expiresRaw = Double(fields[4].trimmingCharacters(in: .whitespaces))
            let name = fields[5]
            let value = fields.dropFirst(6).joined(separator: "\t")

            guard !domain.isEmpty, !name.isEmpty else {
                skipped += 1
                continue
            }

            var properties: [HTTPCookiePropertyKey: Any] = [
                .name: name,
                .value: value,
                .domain: domain,
                .path: path,
            ]
            if secure {
                properties[.secure] = "TRUE"
            }
            if httpOnly {
                properties[httpOnlyPropertyKey] = "TRUE"
            }
            if let expiresRaw, expiresRaw.isFinite, expiresRaw > 0 {
                properties[.expires] = normalizeEpochDate(expiresRaw)
            }

            if let cookie = HTTPCookie(properties: properties) {
                cookies.append(cookie)
            } else {
                skipped += 1
            }
        }

        guard !cookies.isEmpty else { throw CookieImportError.noValidCookies }
        return CookieImportResult(cookies: cookies, skippedCount: skipped, format: .netscape)
    }

    private static func boolValue(_ value: Any?) -> Bool? {
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return number.boolValue
            }
            if number.doubleValue == 1 { return true }
            if number.doubleValue == 0 { return false }
            return nil
        }
        if let bool = value as? Bool { return bool }
        if let string = value as? String {
            switch string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1", "yes": return true
            case "false", "0", "no": return false
            default: return nil
            }
        }
        return nil
    }

    private static func parseTimestamp(_ value: Any?) -> Date? {
        if let number = value as? NSNumber {
            // JSONSerialization 会把 true/false 解为 __NSCFBoolean（属于 NSNumber），绝不能当成 1970 年时间戳。
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            let seconds = number.doubleValue
            return seconds.isFinite && seconds > 0 ? normalizeEpochDate(seconds) : nil
        }
        if let string = value as? String,
           let seconds = Double(string.trimmingCharacters(in: .whitespacesAndNewlines)),
           seconds.isFinite, seconds > 0 {
            return normalizeEpochDate(seconds)
        }
        return nil
    }

    private static func normalizeEpochDate(_ value: Double) -> Date {
        let seconds = value > 100_000_000_000 ? value / 1000.0 : value
        return Date(timeIntervalSince1970: seconds)
    }

    private static func parseSameSite(_ raw: String?) -> HTTPCookieStringPolicy? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return nil }
        switch raw {
        case "lax":
            return .sameSiteLax
        case "strict":
            return .sameSiteStrict
        default:
            return nil
        }
    }
}
