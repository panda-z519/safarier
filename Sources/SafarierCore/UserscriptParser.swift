import Foundation

/// 单个 `.user.js` / `.user.css` 脚本解析结果。
public struct ParsedUserscriptFile: Equatable, Sendable {
    public let filename: String
    public let fileURL: URL
    public let type: String // "js" | "css"
    public let content: String
    public let scriptMetaStr: String
    public let name: String
    public let namespace: String?
    public let description: String
    public let version: String
    public let runAt: String
    public let injectInto: String
    public let weight: String
    public let noframes: Bool
    public let matches: [String]
    public let includes: [String]
    public let excludes: [String]
    public let excludeMatches: [String]
    public let grants: [String]
    public let requires: [String]
    public let resources: [String: String]
    public let updateURL: String?
    public let downloadURL: String?
    public let isRequestRule: Bool
    public let lastModifiedMs: Int64
    public let rawMetadata: [String: [String]]

    public var canUpdate: Bool {
        let hasVersion = !version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasRemote = (updateURL?.isEmpty == false) || (downloadURL?.isEmpty == false)
        return hasVersion && hasRemote
    }

    /// 规范化脚本身份键（由脚本类型 + `@namespace` + `@name` 组成，避免同名或清理后文件名碰撞）。
    internal var identityKey: UserscriptIdentity {
        UserscriptIdentity(type: type, namespace: namespace, name: name)
    }
}

/// 由类型、`@namespace` 与 `@name` 共同构成的用户脚本唯一身份标识。
internal struct UserscriptIdentity: Equatable, Hashable, Sendable {
    let type: String
    let namespace: String
    let name: String

    init(type: String, namespace: String?, name: String) {
        self.type = type.lowercased()
        self.namespace = (namespace ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - 原生消息轻量 Encodable 响应载荷

internal struct UserscriptEditorItemPayload: Encodable {
    let name, filename, description, type: String
    let disabled, canUpdate, noframes, request: Bool
    let lastModified: Int64
    let content: String?
    let subframe: Bool?

    init(_ script: ParsedUserscriptFile, disabled: Bool, includeContent: Bool, subframe: Bool? = nil) {
        self.name = script.name
        self.filename = script.filename
        self.description = script.description
        self.type = script.type
        self.disabled = disabled
        self.canUpdate = script.canUpdate
        self.lastModified = script.lastModifiedMs
        self.noframes = script.noframes
        self.request = script.isRequestRule
        self.content = includeContent ? script.content : nil
        self.subframe = subframe
    }
}

internal struct UserscriptInjectableJSPayload: Encodable {
    struct ScriptObject: Encodable {
        let name: String
        let namespace: String?
        let filename, description, version, runAt, injectInto, weight: String
        let grant, matches, includes, excludes, excludeMatches, requires: [String]
        let noframes: Bool
        let resources: [String: String]

        enum CodingKeys: String, CodingKey {
            case name, namespace, filename, description, version, grant, noframes, weight, matches, includes, excludes, requires, resources
            case runAt = "run-at", injectInto = "inject-into", excludeMatches = "exclude-matches"
        }
    }
    let code, scriptMetaStr: String
    let scriptObject: ScriptObject

    init(script: ParsedUserscriptFile, combinedCode: String, loadedResources: [String: String]) {
        self.code = combinedCode
        self.scriptMetaStr = script.scriptMetaStr
        self.scriptObject = ScriptObject(
            name: script.name, namespace: script.namespace, filename: script.filename,
            description: script.description, version: script.version, runAt: script.runAt,
            injectInto: script.injectInto, weight: script.weight, grant: script.grants,
            matches: script.matches, includes: script.includes, excludes: script.excludes,
            excludeMatches: script.excludeMatches, requires: script.requires,
            noframes: script.noframes, resources: loadedResources
        )
    }
}

internal struct UserscriptInjectableCSSPayload: Encodable {
    let name, filename, code, weight: String
}

internal struct UserscriptUpdateEntryPayload: Encodable {
    let filename, name, url: String
    let version: String?
}

/// 解析 `==UserScript==` / `==UserStyle==` 元数据块并生成安全文件名。
public enum UserscriptParser {
    private static let validRunAt: Set<String> = ["document-start", "document-end", "document-idle", "context-menu"]
    private static let validInjectInto: Set<String> = ["auto", "page", "content"]

    /// 统一脚本识别口径：仅认可 `.user.js` 与 `.user.css`，不把同目录普通 `@require` 依赖库误当正式用户脚本。
    public static func isUserscriptFilename(_ filename: String) -> Bool {
        let lower = filename.lowercased()
        return lower.hasSuffix(".user.js") || lower.hasSuffix(".user.css")
    }

    public static func parse(
        content: String,
        filename: String,
        fileURL: URL,
        lastModified: Date = Date()
    ) -> ParsedUserscriptFile? {
        let lower = filename.lowercased()
        let isCSS = lower.hasSuffix(".user.css")
        let isJS = lower.hasSuffix(".user.js")
        guard isJS || isCSS else { return nil }

        let normalizedContent = strippingLeadingBOM(content)
        let extracted = extractMetadataBlock(from: normalizedContent, isCSS: isCSS)
        let metadata = extracted.metadata
        let name = firstValue("name", in: metadata) ?? fallbackDisplayName(for: filename)
        let rawRunAt = firstValue("run-at", in: metadata)?.lowercased() ?? "document-end"
        let rawInjectInto = firstValue("inject-into", in: metadata)?.lowercased() ?? "auto"
        let rawWeight = firstValue("weight", in: metadata) ?? "1"

        var resources: [String: String] = [:]
        for entry in metadata["resource"] ?? [] {
            let parts = entry.split(maxSplits: 1, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
            if parts.count == 2 {
                resources[String(parts[0])] = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        return ParsedUserscriptFile(
            filename: filename, fileURL: fileURL, type: isCSS ? "css" : "js",
            content: normalizedContent, scriptMetaStr: extracted.metaString,
            name: name, namespace: firstValue("namespace", in: metadata),
            description: firstValue("description", in: metadata) ?? "",
            version: firstValue("version", in: metadata) ?? "",
            runAt: validRunAt.contains(rawRunAt) ? rawRunAt : "document-end",
            injectInto: validInjectInto.contains(rawInjectInto) ? rawInjectInto : "auto",
            weight: Double(rawWeight) != nil ? rawWeight : "1",
            noframes: metadata["noframes"] != nil,
            matches: metadata["match"] ?? [], includes: metadata["include"] ?? [],
            excludes: metadata["exclude"] ?? [], excludeMatches: metadata["exclude-match"] ?? [],
            grants: metadata["grant"] ?? [], requires: metadata["require"] ?? [],
            resources: resources,
            updateURL: firstValue("updateURL", in: metadata) ?? firstValue("updateurl", in: metadata),
            downloadURL: firstValue("downloadURL", in: metadata) ?? firstValue("downloadurl", in: metadata),
            isRequestRule: firstValue("type", in: metadata)?.lowercased() == "request",
            lastModifiedMs: Int64((lastModified.timeIntervalSince1970 * 1000.0).rounded()),
            rawMetadata: metadata
        )
    }

    /// 剥离文本开头可能存在的 UTF-8 BOM（`\u{FEFF}`）。
    internal static func strippingLeadingBOM(_ text: String) -> String {
        text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
    }

    /// 提取闭合的元数据块；缺少结束标记时视为无效元数据，防止吞噬后续 JSDoc `@param` 等正文注释。
    public static func extractMetadataBlock(
        from content: String,
        isCSS: Bool = false
    ) -> (metaString: String, metadata: [String: [String]]) {
        let startMarker = isCSS ? "==UserStyle==" : "==UserScript=="
        let endMarker = isCSS ? "==/UserStyle==" : "==/UserScript=="
        var capturing = false
        var foundEndMarker = false
        var capturedLines: [String] = []
        var metadata: [String: [String]] = [:]

        for rawLine in content.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if !capturing {
                if trimmed.contains(startMarker) { capturing = true; capturedLines.append(rawLine) }
                continue
            }
            capturedLines.append(rawLine)
            if trimmed.contains(endMarker) { foundEndMarker = true; break }

            let cleaned = stripCommentPrefix(trimmed, isCSS: isCSS)
            guard cleaned.hasPrefix("@") else { continue }
            let withoutAt = cleaned.dropFirst()
            if let spaceIndex = withoutAt.firstIndex(where: \.isWhitespace) {
                let key = String(withoutAt[..<spaceIndex]).trimmingCharacters(in: .whitespaces)
                let value = String(withoutAt[spaceIndex...]).trimmingCharacters(in: .whitespaces)
                if !key.isEmpty { metadata[key, default: []].append(value) }
            } else {
                let key = String(withoutAt).trimmingCharacters(in: .whitespaces)
                if !key.isEmpty { metadata[key, default: []].append("") }
            }
        }
        guard capturing && foundEndMarker else { return ("", [:]) }
        return (capturedLines.joined(separator: "\n"), metadata)
    }

    internal static func firstValue(_ key: String, in metadata: [String: [String]]) -> String? {
        guard let value = metadata[key]?.first?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        return value
    }

    internal static func validatedRemoteHTTPURL(_ raw: String?) -> URL? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty,
              let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"), let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    internal static func detectIsCSS(_ content: String) -> Bool {
        content.contains("==UserStyle==") && !content.contains("==UserScript==")
    }

    internal static func parseMetadataSummary(from content: String, isCSS: Bool) -> (
        metadata: [String: [String]], name: String?, namespace: String?, version: String, remoteURL: String?
    ) {
        let meta = extractMetadataBlock(from: content, isCSS: isCSS).metadata
        let remoteURL = firstValue("downloadURL", in: meta) ?? firstValue("downloadurl", in: meta)
            ?? firstValue("updateURL", in: meta) ?? firstValue("updateurl", in: meta)
        return (meta, firstValue("name", in: meta), firstValue("namespace", in: meta), firstValue("version", in: meta) ?? "", remoteURL)
    }

    internal static func encodeJSON<T: Encodable>(_ value: T) -> Any {
        guard let data = try? JSONEncoder().encode(value),
              let object = try? JSONSerialization.jsonObject(with: data, options: []) else {
            return ["error": "Failed to encode native response"]
        }
        return object
    }

    private static func stripCommentPrefix(_ line: String, isCSS: Bool) -> String {
        var text = line
        if text.hasPrefix("//") {
            text = String(text.dropFirst(2))
        } else if isCSS {
            if text.hasPrefix("/*") { text = String(text.dropFirst(2)) }
            if text.hasPrefix("*") { text = String(text.dropFirst()) }
            if text.hasSuffix("*/") { text = String(text.dropLast(2)) }
        }
        return text.trimmingCharacters(in: .whitespaces)
    }

    private static func fallbackDisplayName(for filename: String) -> String {
        for suffix in [".user.js", ".user.css", ".js", ".css"] where filename.lowercased().hasSuffix(suffix) {
            let stripped = String(filename.dropLast(suffix.count))
            return stripped.isEmpty ? filename : stripped
        }
        return filename
    }

    /// 根据脚本名与类型生成安全的单层文件名，阻止路径穿越与非法字符。
    public static func sanitizedFilename(name: String, type: String) -> String {
        sanitizedBaseName(name: name, type: type) + (type == "css" ? ".user.css" : ".user.js")
    }

    /// 当默认文件名已被不同 `@namespace` 或不同原始 `@name` 占用时，生成带稳定短摘要的防碰撞文件名。
    internal static func disambiguatedFilename(name: String, namespace: String?, type: String, collisionIndex: Int = 0) -> String {
        let suffix = type == "css" ? ".user.css" : ".user.js"
        let base = sanitizedBaseName(name: name, type: type)
        let seed = "\(type.lowercased())\0\((namespace ?? "").trimmingCharacters(in: .whitespacesAndNewlines))\0\(name.trimmingCharacters(in: .whitespacesAndNewlines))"
        let hashHex = shortStableHash(seed)
        return collisionIndex <= 0 ? "\(base)-\(hashHex)\(suffix)" : "\(base)-\(hashHex)-\(collisionIndex)\(suffix)"
    }

    private static func sanitizedBaseName(name: String, type: String) -> String {
        let suffix = type == "css" ? ".user.css" : ".user.js"
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped: String
        if trimmed.lowercased().hasSuffix(suffix) { stripped = String(trimmed.dropLast(suffix.count)) }
        else if trimmed.lowercased().hasSuffix(".js") && type == "js" { stripped = String(trimmed.dropLast(3)) }
        else if trimmed.lowercased().hasSuffix(".css") && type == "css" { stripped = String(trimmed.dropLast(4)) }
        else { stripped = trimmed }
        let cleaned = stripped.components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|\0"))
            .joined(separator: "_").trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return cleaned.isEmpty ? "userscript" : cleaned
    }

    private static func shortStableHash(_ text: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in text.utf8 { hash ^= UInt64(byte); hash &*= 1_099_511_628_211 }
        return String(format: "%08llx", hash & 0xffff_ffff)
    }
}

/// 标准 Userscript URL 匹配器（支持 `@match`、`@include`、`@exclude`、`@exclude-match`、黑名单与正则缓存）。
public enum UserscriptMatcher {
    private struct RegexCacheKey: Hashable { let pattern: String; let optionsRaw: UInt }

    /// 线程安全的有界正则编译缓存，避免每次网页加载反复编译相同规则。
    private final class RegexCache: @unchecked Sendable {
        private let lock = NSLock()
        private let maxEntries = 512
        private var storage: [RegexCacheKey: NSRegularExpression?] = [:]

        func regex(for pattern: String, options: NSRegularExpression.Options) -> NSRegularExpression? {
            let key = RegexCacheKey(pattern: pattern, optionsRaw: options.rawValue)
            lock.lock()
            if let cached = storage[key] { lock.unlock(); return cached }
            lock.unlock()
            let compiled = try? NSRegularExpression(pattern: pattern, options: options)
            lock.lock()
            if storage.count >= maxEntries { storage.removeAll(keepingCapacity: true) }
            storage[key] = compiled
            lock.unlock()
            return compiled
        }
    }

    private static let regexCache = RegexCache()

    public static func matches(script: ParsedUserscriptFile, urlString: String, isTopFrame: Bool, blacklist: [String]) -> Bool {
        guard !urlString.isEmpty, !isBlacklisted(urlString: urlString, blacklist: blacklist) else { return false }
        if script.noframes && !isTopFrame { return false }
        guard !script.matches.isEmpty || !script.includes.isEmpty else { return false }
        let matched = script.matches.contains { matchPattern($0, urlString: urlString) }
            || script.includes.contains { includeOrExcludePattern($0, urlString: urlString) }
        guard matched else { return false }
        if script.excludeMatches.contains(where: { matchPattern($0, urlString: urlString) }) { return false }
        if script.excludes.contains(where: { includeOrExcludePattern($0, urlString: urlString) }) { return false }
        return true
    }

    public static func isBlacklisted(urlString: String, blacklist: [String]) -> Bool {
        blacklist.contains { raw in
            let rule = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return !rule.isEmpty && (matchPattern(rule, urlString: urlString) || includeOrExcludePattern(rule, urlString: urlString))
        }
    }

    /// 匹配 WebExtension / Userscript 标准 `@match` / `@exclude-match` 模式。
    public static func matchPattern(_ pattern: String, urlString: String) -> Bool {
        let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: urlString), let scheme = url.scheme?.lowercased() else { return false }
        if trimmed == "<all_urls>" { return ["http", "https", "file", "ftp"].contains(scheme) }
        guard let sep = trimmed.range(of: "://") else { return false }
        let patternScheme = String(trimmed[..<sep.lowerBound]).lowercased()
        let remainder = trimmed[sep.upperBound...]
        guard let pathStart = remainder.firstIndex(of: "/") else { return false }
        let patternHost = String(remainder[..<pathStart]).lowercased()
        let patternPath = String(remainder[pathStart...])

        if patternScheme == "*" { guard scheme == "http" || scheme == "https" else { return false } }
        else if patternScheme != scheme { return false }

        let urlHost = (url.host ?? "").lowercased()
        if patternScheme == "file" {
            if !patternHost.isEmpty && patternHost != "*" && patternHost != urlHost { return false }
        } else if patternHost == "*" {
            guard !urlHost.isEmpty else { return false }
        } else if patternHost.hasPrefix("*.") {
            let suffix = String(patternHost.dropFirst(2))
            guard urlHost == suffix || urlHost.hasSuffix("." + suffix) else { return false }
        } else {
            guard urlHost == patternHost else { return false }
        }

        // 按标准 WebExtension / Userscript 规范，@match 仅匹配路径与查询串，不包含 #fragment。
        var fullPath = url.path.isEmpty ? "/" : url.path
        if let query = url.query { fullPath += "?" + query }
        return wildcardMatch(pattern: patternPath, text: fullPath)
    }

    /// 匹配 `@include` / `@exclude` 模式（支持 `/regex/flags` 和 `*` 通配符）。
    public static func includeOrExcludePattern(_ pattern: String, urlString: String) -> Bool {
        let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed == "*" || trimmed == "<all_urls>" { return true }
        if trimmed.hasPrefix("/"), let lastSlash = trimmed.lastIndex(of: "/"), lastSlash > trimmed.startIndex {
            let body = String(trimmed[trimmed.index(after: trimmed.startIndex)..<lastSlash])
            let flags = String(trimmed[trimmed.index(after: lastSlash)...])
            let options: NSRegularExpression.Options = flags.contains("i") ? [.caseInsensitive] : []
            guard let regex = regexCache.regex(for: body, options: options) else { return false }
            return regex.firstMatch(in: urlString, options: [], range: NSRange(urlString.startIndex..., in: urlString)) != nil
        }
        return wildcardMatch(pattern: trimmed, text: urlString)
    }

    private static func wildcardMatch(pattern: String, text: String) -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: pattern).replacingOccurrences(of: "\\*", with: ".*")
        guard let regex = regexCache.regex(for: "^\(escaped)$", options: []) else { return false }
        return regex.firstMatch(in: text, options: [], range: NSRange(text.startIndex..., in: text)) != nil
    }
}
