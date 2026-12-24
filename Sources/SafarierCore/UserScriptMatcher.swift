import Foundation

/// 预编译的用户脚本页面匹配规则集。
/// `@match` / `@exclude-match` 遵循 WebExtensions 匹配模式规则；`@include` / `@exclude` 遵循 Tampermonkey 规则：
/// 含 `://` 时，协议段和主机段中的 `*` 不会跨段越界到路径或查询串，彻底阻断 `?http://example.com/` 与 `#fragment` 欺骗。
public struct UserScriptRules: @unchecked Sendable {
    fileprivate let allowed: [UserScriptMatchRule]
    fileprivate let excluded: [UserScriptMatchRule]

    public init(
        matches: [String] = [],
        includes: [String] = [],
        excludes: [String] = [],
        excludeMatches: [String] = []
    ) {
        var budget = UserScriptRegexBudget()
        self.excluded = excludeMatches.map { UserScriptMatchRule.match($0, budget: &budget) }
            + excludes.map { UserScriptMatchRule.include($0, budget: &budget) }
        self.allowed = matches.map { UserScriptMatchRule.match($0, budget: &budget) }
            + includes.map { UserScriptMatchRule.include($0, budget: &budget) }
    }

    public init(_ script: ParsedUserscriptFile) {
        self.init(
            matches: script.matches,
            includes: script.includes,
            excludes: script.excludes,
            excludeMatches: script.excludeMatches
        )
    }

    public func matches(_ url: URL) -> Bool {
        guard let page = UserScriptMatchPage(url) else { return false }
        let matchDeadline = Date().addingTimeInterval(UserScriptMatcher.maxRegexTotalDurationPerMatch)
        // 无法在超时内完成判定的排除规则按安全优先视为命中排除；无法判定的允许规则视为不匹配。
        if excluded.contains(where: { $0.matches(page, excluding: true, deadline: matchDeadline) ?? true }) { return false }
        return allowed.contains { $0.matches(page, excluding: false, deadline: matchDeadline) ?? false }
    }
}

/// 线性时间用户脚本 URL 匹配器（修复 `@include` 查询串/片段欺骗、消除通配符与正则 ReDoS，收紧 `<all_urls>` 不放行 `file://` 与 `ftp://`）。
public enum UserScriptMatcher {
    /// 单条 `/regex/` 规则模式体的最大 UTF-8 字节长度。
    public static let maxRegexPatternLength = 1_024
    /// 单个脚本允许编译的 `/regex/` 规则最大条数。
    public static let maxRegexRulesPerScript = 32
    /// 单个脚本所有 `/regex/` 规则模式体的累计最大 UTF-8 字节长度。
    public static let maxRegexTotalPatternLengthPerScript = 8_192
    /// 单次规则集匹配中全部正则累计共享的最大执行时间预算（秒）。
    public static let maxRegexTotalDurationPerMatch: TimeInterval = 0.25
    /// 仅放行当前已在 `NSRegularExpression.Options` 中真实实现的 flags，拒绝未实现或非法 flags。
    public static let supportedRegexFlags: Set<Character> = ["i", "m", "s"]
    private struct RegexCacheKey: Hashable {
        let pattern: String
        let optionsRaw: UInt
    }

    /// 线程安全的有界正则编译缓存，避免每次页面匹配反复编译同一正则表达式。
    private final class RegexCache: @unchecked Sendable {
        private let lock = NSLock()
        private let maxEntries = 512
        private var storage: [RegexCacheKey: NSRegularExpression?] = [:]

        func regex(for pattern: String, options: NSRegularExpression.Options) -> NSRegularExpression? {
            let key = RegexCacheKey(pattern: pattern, optionsRaw: options.rawValue)
            lock.lock()
            if let cached = storage[key] {
                lock.unlock()
                return cached
            }
            lock.unlock()
            let compiled = try? NSRegularExpression(pattern: pattern, options: options)
            lock.lock()
            if storage.count >= maxEntries {
                storage.removeAll(keepingCapacity: true)
            }
            storage[key] = compiled
            lock.unlock()
            return compiled
        }
    }

    private static let regexCache = RegexCache()

    fileprivate static func cachedRegex(for pattern: String, options: NSRegularExpression.Options) -> NSRegularExpression? {
        regexCache.regex(for: pattern, options: options)
    }

    public static func matches(
        url: URL,
        matches: [String] = [],
        includes: [String] = [],
        excludes: [String] = [],
        excludeMatches: [String] = []
    ) -> Bool {
        UserScriptRules(
            matches: matches,
            includes: includes,
            excludes: excludes,
            excludeMatches: excludeMatches
        ).matches(url)
    }

    public static func matches(
        script: ParsedUserscriptFile,
        urlString: String,
        isTopFrame: Bool,
        blacklist: [String]
    ) -> Bool {
        guard !urlString.isEmpty,
              let url = URL(string: urlString),
              !isBlacklisted(urlString: urlString, blacklist: blacklist) else {
            return false
        }
        if script.noframes && !isTopFrame { return false }
        guard !script.matches.isEmpty || !script.includes.isEmpty else { return false }
        return UserScriptRules(script).matches(url)
    }

    public static func isBlacklisted(urlString: String, blacklist: [String]) -> Bool {
        guard !urlString.isEmpty, let url = URL(string: urlString), let page = UserScriptMatchPage(url) else {
            return false
        }
        var budget = UserScriptRegexBudget()
        let deadline = Date().addingTimeInterval(maxRegexTotalDurationPerMatch)
        return blacklist.contains { raw in
            let rule = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rule.isEmpty else { return false }
            // 以 `/` 开头的规则（`/regex/` 或路径通配）仅解析并扣减一次正则预算，避免经 `match` + `include` 双倍消耗预算。
            if rule.hasPrefix("/") {
                return UserScriptMatchRule.include(rule, budget: &budget)
                    .matches(page, excluding: true, deadline: deadline) ?? true
            }
            let matchHit = UserScriptMatchRule.match(rule, budget: &budget).matches(page, excluding: true, deadline: deadline) ?? true
            if matchHit { return true }
            return UserScriptMatchRule.include(rule, budget: &budget).matches(page, excluding: true, deadline: deadline) ?? true
        }
    }

    /// 匹配 WebExtension / Userscript 标准 `@match` / `@exclude-match` 模式。
    public static func matchPattern(_ pattern: String, urlString: String, excluding: Bool = false) -> Bool {
        guard !urlString.isEmpty, let url = URL(string: urlString), let page = UserScriptMatchPage(url) else {
            return false
        }
        var budget = UserScriptRegexBudget()
        let deadline = Date().addingTimeInterval(maxRegexTotalDurationPerMatch)
        return UserScriptMatchRule.match(pattern, budget: &budget).matches(page, excluding: excluding, deadline: deadline) ?? excluding
    }

    /// 匹配 `@include` / `@exclude` 模式（支持 `/regex/flags`、分段通配符与 `.tld` 公共后缀）。
    public static func includeOrExcludePattern(_ pattern: String, urlString: String, excluding: Bool = false) -> Bool {
        guard !urlString.isEmpty, let url = URL(string: urlString), let page = UserScriptMatchPage(url) else {
            return false
        }
        var budget = UserScriptRegexBudget()
        let deadline = Date().addingTimeInterval(maxRegexTotalDurationPerMatch)
        return UserScriptMatchRule.include(pattern, budget: &budget).matches(page, excluding: excluding, deadline: deadline) ?? excluding
    }

    /// 线性时间双指针通配符匹配：`*` 匹配任意字符序列，绝不发生指数级回溯。
    /// 当 `nonTrailingStarsStayInHost` 为 `true` 时，主机段中任意非尾部 `*`（其后仍存在非 `*` 字符）均不得跨过 `/` 进入路径或查询串。
    static func glob(_ pattern: String, _ target: String, nonTrailingStarsStayInHost: Bool = false) -> Bool {
        let p = Array(pattern.utf8)
        let t = Array(target.utf8)
        let star = UInt8(ascii: "*")
        let slash = UInt8(ascii: "/")
        var trailingStarStart = p.count
        if nonTrailingStarsStayInHost {
            while trailingStarStart > 0, p[trailingStarStart - 1] == star {
                trailingStarStart -= 1
            }
        }
        var i = 0
        var j = 0
        var lastStar = -1
        var mark = 0
        while j < t.count {
            if i < p.count, p[i] == star {
                lastStar = i
                i += 1
                mark = j
            } else if i < p.count, p[i] == t[j] {
                i += 1
                j += 1
            } else if lastStar >= 0, !(nonTrailingStarsStayInHost && lastStar < trailingStarStart && t[mark] == slash) {
                mark += 1
                j = mark
                i = lastStar + 1
            } else {
                return false
            }
        }
        while i < p.count, p[i] == star { i += 1 }
        return i == p.count
    }

    /// 国家级域名下常见二级公共后缀，决定 `.tld` 可匹配的合法范围（如 `.com`、`.co.uk`，不含 `.evil.com`）。
    static let secondLevelLabels = ["ac", "co", "com", "edu", "go", "gob", "gov", "ne", "net", "nom", "or", "org"]

    private static func isValidTopLevelLabel(_ label: Substring) -> Bool {
        let bytes = Array(label.utf8)
        guard bytes.count >= 2, bytes.count <= 63 else { return false }
        let isASCIILetter: (UInt8) -> Bool = { ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) }
        let isASCIIDigit: (UInt8) -> Bool = { $0 >= 48 && $0 <= 57 }
        if bytes.allSatisfy(isASCIILetter) {
            return true
        }
        // IDN punycode 顶级域：必须以 `xn--` 开头且仅含合法 LDH 字符，绝不允许 `:` 等端口或路径字符混入。
        let lower = label.lowercased()
        guard lower.hasPrefix("xn--"), lower.utf8.count > 4 else { return false }
        let rest = Array(lower.utf8.dropFirst(4))
        guard rest.first != UInt8(ascii: "-"), rest.last != UInt8(ascii: "-") else { return false }
        return rest.allSatisfy { isASCIILetter($0) || isASCIIDigit($0) || $0 == UInt8(ascii: "-") }
    }

    /// 校验公共后缀：单段仅允许纯 ASCII 字母（≥2）或合法 `xn--` punycode，二段仅允许已知二级前缀 + 两位纯 ASCII 字母国家码。
    static func isPublicSuffix(_ text: String) -> Bool {
        let labels = text.split(separator: ".", omittingEmptySubsequences: false)
        if labels.count == 1 {
            return isValidTopLevelLabel(labels[0])
        }
        guard labels.count == 2,
              secondLevelLabels.contains(labels[0].lowercased()),
              labels[1].utf8.count == 2 else {
            return false
        }
        return labels[1].utf8.allSatisfy { ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) }
    }
}

/// 单脚本正则规则预算计数器，防止脚本通过堆砌海量或超长 `/regex/` 消耗宿主 CPU 与缓存。
private struct UserScriptRegexBudget {
    var remainingRules: Int = UserScriptMatcher.maxRegexRulesPerScript
    var remainingTotalBytes: Int = UserScriptMatcher.maxRegexTotalPatternLengthPerScript

    mutating func consume(patternByteCount: Int) -> Bool {
        guard patternByteCount <= UserScriptMatcher.maxRegexPatternLength else {
            return false
        }
        guard remainingRules > 0, patternByteCount <= remainingTotalBytes else {
            // 累计预算一旦触发溢出即视作耗尽，防止后续较短正则钻剩余零头字节空子绕过总长度限制。
            remainingTotalBytes = 0
            return false
        }
        remainingRules -= 1
        remainingTotalBytes -= patternByteCount
        return true
    }
}

/// 待匹配页面的规范化结构：仅保留协议、主机、端口、路径与查询串，不包含 `#fragment` 与账号凭据。
/// 仅支持 `http`、`https`、`file` 三种页面协议，彻底排除 `ftp`、`data`、`about`、`resource` 等非目标协议。
private struct UserScriptMatchPage {
    let scheme: String
    let host: String
    let hostPort: String
    let port: String
    let path: String

    var address: String { "\(scheme)://\(hostPort)\(path)" }
    var isFile: Bool { scheme == "file" }

    init?(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(), ["http", "https", "file"].contains(scheme) else { return nil }
        var host = (url.host(percentEncoded: false) ?? "").lowercased()
        if host.contains(":") { host = "[\(host)]" }
        // `file://localhost/x` 与 `file:///x` 等价；其他非空主机在 file:// 下视为无效本地地址。
        if scheme == "file" {
            if host == "localhost" {
                host = ""
            } else if !host.isEmpty {
                return nil
            }
        } else if host.isEmpty {
            return nil
        }
        self.scheme = scheme
        self.host = host
        let standard = scheme == "https" ? 443 : 80
        self.port = String(url.port ?? standard)
        self.hostPort = url.port.map { $0 == standard ? host : "\(host):\($0)" } ?? host
        let rawPath = url.path(percentEncoded: true)
        self.path = (rawPath.isEmpty ? "/" : rawPath) + (url.query(percentEncoded: true).map { "?\($0)" } ?? "")
    }
}

private enum UserScriptMatchRule {
    struct Parts {
        var scheme: String
        var host: String
        /// `*.example.com` 同时匹配 `example.com` 与其各级子域。
        var subdomains = false
        /// `.tld` / `.*` 匹配公共后缀。
        var anySuffix = false
        /// 空字符串表示任意端口。
        var port = ""
        /// `@include` 规则将主机与显式端口作为整体比较。
        var comparesPort = false
        var path: String
    }

    case parts(Parts)
    case glob(String)
    /// 含 `scheme://rest` 但不含路径分隔符 `/` 的规则；当 `nonTrailingStarsStayInHost` 为 true 时，遇 `/` 前任意非尾部 `*` 均不得跨过 `/` 进入路径或查询串。
    case schemeGlob(String, String, nonTrailingStarsStayInHost: Bool)
    case regex(NSRegularExpression?, body: String, flags: String)
    case never
    /// 规则因超长、超预算或含未支持正则 flag 而无法安全求值，匹配时返回 `nil`（允许侧拒注，排除侧保守排除）。
    case indeterminate

    // MARK: - 规则解析

    static func match(_ raw: String, budget: inout UserScriptRegexBudget) -> UserScriptMatchRule {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .never }
        if text == "<all_urls>" || text == "*" {
            return .parts(Parts(scheme: "*", host: "*", path: "/*"))
        }
        if let expr = expression(text, budget: &budget) { return expr }
        // 标准 `@match` 不参与 `#fragment` 匹配，含 `#` 的规则永不命中。
        if text.contains("#") { return .never }
        let separator = text.range(of: "://")
        let scheme = separator.map { String(text[..<$0.lowerBound]).lowercased() } ?? "*"
        guard ["*", "http", "https", "http*", "file"].contains(scheme) else { return .never }
        let rest = separator.map { text[$0.upperBound...] } ?? text[...]
        let slash = rest.firstIndex(of: "/") ?? rest.endIndex
        let path = slash < rest.endIndex ? encodingNonASCII(String(rest[slash...])) : "/*"
        var host = String(rest[..<slash]).lowercased()
        if scheme == "file" {
            guard host.isEmpty || host == "localhost" else { return .never }
            return .parts(Parts(scheme: scheme, host: "", path: path))
        }
        var parts = Parts(scheme: scheme, host: "", path: path)
        if let colon = host.lastIndex(of: ":"), !host[colon...].contains("]") {
            let port = String(host[host.index(after: colon)...])
            guard port == "*" || (port.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) && (1...65535).contains(Int(port) ?? 0)) else {
                return .never
            }
            parts.port = port
            host = String(host[..<colon])
        }
        guard !host.isEmpty else { return .never }
        if host.hasPrefix("*.") {
            parts.subdomains = true
            host.removeFirst(2)
        }
        for ending in [".tld", ".*"] where host.hasSuffix(ending) {
            parts.anySuffix = true
            host.removeLast(ending.count)
            break
        }
        guard !host.isEmpty else { return .never }
        // WebExtensions `@match` 仅允许整段 `*`、前缀 `*.` 或后缀 `.*`，严禁主机中间或局部非法 `*`（如 `ex*ample.com`、`*example.com`、`*.*`）。
        if parts.subdomains || parts.anySuffix {
            guard !host.contains("*") else { return .never }
        } else if host != "*", host.contains("*") {
            return .never
        }
        parts.host = asciiHost(host)
        return .parts(parts)
    }

    static func include(_ raw: String, budget: inout UserScriptRegexBudget) -> UserScriptMatchRule {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .never }
        if text == "<all_urls>" {
            return .parts(Parts(scheme: "*", host: "*", path: "/*"))
        }
        if let expr = expression(text, budget: &budget) { return expr }
        if let separator = text.range(of: "://") {
            let scheme = String(text[..<separator.lowerBound]).lowercased()
            let rest = text[separator.upperBound...]
            guard let slash = rest.firstIndex(of: "/") else {
                return .schemeGlob(
                    scheme,
                    encodingNonASCII(String(rest)),
                    nonTrailingStarsStayInHost: rest.contains { $0 != "*" }
                )
            }
            return makeIncludeParts(
                scheme: scheme,
                rawHost: String(rest[..<slash]).lowercased(),
                rawPath: String(rest[slash...])
            )
        }
        // 无 `://` 但含 `/` 且首段非空、无 `?`、非裸协议前缀且具备主机形态（含 `.`、`:` 或等于 `localhost` / `*`）时，
        // 按 `scheme = "*"` 拆分主机与路径走 `.parts`，阻断 `*.example.com/*` 被 `https://evil.test/?a.example.com/` 或 `/a.example.com/` 欺骗绕过；
        // 否则回退 `.glob`，避免把 `@exclude *auth/login*`、`@exclude *oauth/authorize*` 等路径片段误拆成主机规则。
        if let slash = text.firstIndex(of: "/") {
            let hostSlice = text[..<slash]
            let lowerHost = String(hostSlice).lowercased()
            let isBareSchemePrefix = lowerHost.hasSuffix(":")
                && ["http:", "https:", "http*:", "file:"].contains(lowerHost)
            let looksLikeHost = lowerHost.contains(".")
                || lowerHost.contains(":")
                || lowerHost == "localhost"
                || lowerHost == "*"
            if !hostSlice.isEmpty, !hostSlice.contains("?"), !isBareSchemePrefix, looksLikeHost {
                return makeIncludeParts(
                    scheme: "*",
                    rawHost: lowerHost,
                    rawPath: String(text[slash...])
                )
            }
        }
        return .glob(encodingNonASCII(text))
    }

    private static func makeIncludeParts(scheme: String, rawHost: String, rawPath: String) -> UserScriptMatchRule {
        var host = rawHost
        if scheme == "file" {
            // `file://localhost/` 与 `file:///` 归一等价；其他非空主机（非通配 `*`）在 file:// 下无效。
            if host == "localhost" {
                host = ""
            } else if !host.isEmpty && host != "*" {
                return .never
            }
        }
        var parts = Parts(
            scheme: scheme,
            host: host,
            comparesPort: true,
            path: encodingNonASCII(rawPath)
        )
        if parts.host.hasSuffix(".tld") {
            parts.anySuffix = true
            parts.host.removeLast(4)
            guard !parts.host.isEmpty else { return .never }
        }
        parts.host = asciiHost(parts.host)
        return .parts(parts)
    }

    /// 解析 `/body/flags` 正则规则：仅放行已实现 flags（`i`/`m`/`s`），并执行单条长度与每脚本预算上限拦截。
    private static func expression(_ text: String, budget: inout UserScriptRegexBudget) -> UserScriptMatchRule? {
        guard text.hasPrefix("/"), let end = text.lastIndex(of: "/"), end > text.startIndex else { return nil }
        let flags = String(text[text.index(after: end)...])
        // 尾部含非 ASCII 字母字符（如 `/admin/*`）视为普通路径/通配符而非正则；全为 ASCII 字母时按正则 flags 严格校验。
        guard flags.utf8.allSatisfy({ ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) }) else { return nil }
        var seenFlags: Set<Character> = []
        for flag in flags {
            guard UserScriptMatcher.supportedRegexFlags.contains(flag), seenFlags.insert(flag).inserted else {
                return .indeterminate
            }
        }
        let body = String(text[text.index(after: text.startIndex)..<end])
        guard budget.consume(patternByteCount: body.utf8.count) else {
            return .indeterminate
        }
        var options: NSRegularExpression.Options = []
        if flags.contains("i") { options.insert(.caseInsensitive) }
        if flags.contains("m") { options.insert(.anchorsMatchLines) }
        if flags.contains("s") { options.insert(.dotMatchesLineSeparators) }
        return .regex(UserScriptMatcher.cachedRegex(for: body, options: options), body: body, flags: flags)
    }

    /// 判断正则是否显式声明了 `file:` 协议，避免 `/profile:/`、`my_file:` 等词中子串被误判为 `file:` 协议规则。
    private static func regexExplicitlyTargetsFileScheme(_ body: String) -> Bool {
        let lower = body.lowercased()
        var searchStart = lower.startIndex
        while let range = lower.range(of: "file:", range: searchStart..<lower.endIndex) {
            if range.lowerBound == lower.startIndex {
                return true
            }
            let prev = lower[lower.index(before: range.lowerBound)]
            let isIdentifierChar = prev.isASCII && (prev.isLetter || prev.isNumber || prev == "_" || prev == "-")
            if !isIdentifierChar {
                return true
            }
            searchStart = range.upperBound
        }
        return false
    }

    /// 地址比较使用 ASCII 百分号编码，兼容规则中直接书写的非 ASCII 路径字符。
    private static func encodingNonASCII(_ text: String) -> String {
        text.unicodeScalars.map { scalar in
            scalar.isASCII && scalar != " "
                ? String(scalar)
                : String(scalar).utf8.map { String(format: "%%%02X", $0) }.joined()
        }.joined()
    }

    private static func asciiHost(_ host: String) -> String {
        guard !host.unicodeScalars.allSatisfy(\.isASCII) else { return host }
        return URL(string: "http://\(host)/")?.host(percentEncoded: false) ?? host
    }

    // MARK: - 规则匹配

    /// 返回 `nil` 表示正则匹配超时或出现内部错误，交由调用方按安全策略兜底。
    func matches(_ page: UserScriptMatchPage, excluding: Bool, deadline: Date) -> Bool? {
        func schemeMatches(_ pattern: String) -> Bool {
            // `file://` 本地文件页面仅在规则显式声明 `file` 协议（或作为排除规则）时放行，严禁 `<all_urls>` / `*` 隐式命中。
            pattern == page.scheme || ((!page.isFile || excluding) && UserScriptMatcher.glob(pattern, page.scheme))
        }

        switch self {
        case .never:
            return false
        case .indeterminate:
            return nil
        case .parts(let parts):
            guard schemeMatches(parts.scheme), ["", "*", page.port].contains(parts.port) else { return false }
            return Self.hostMatches(parts, parts.comparesPort ? page.hostPort : page.host)
                && UserScriptMatcher.glob(parts.path, page.path)
        case .glob(let pattern):
            guard !page.isFile || excluding || pattern.lowercased().hasPrefix("file:") else { return false }
            return UserScriptMatcher.glob(pattern, page.address)
        case .schemeGlob(let scheme, let rest, let stays):
            return schemeMatches(scheme)
                && UserScriptMatcher.glob(rest, page.hostPort + page.path, nonTrailingStarsStayInHost: stays)
        case .regex(let regex, let body, _):
            guard !page.isFile || excluding || Self.regexExplicitlyTargetsFileScheme(body) else { return false }
            return regex.map { Self.search($0, in: page.address, overallDeadline: deadline) } ?? false
        }
    }

    private static func hostMatches(_ parts: Parts, _ host: String) -> Bool {
        func named(_ text: String) -> Bool {
            UserScriptMatcher.glob(parts.host, text)
                || (parts.subdomains && UserScriptMatcher.glob("*." + parts.host, text))
        }
        guard parts.anySuffix else { return named(host) }
        return host.indices.contains { index in
            host[index] == "."
                && UserScriptMatcher.isPublicSuffix(String(host[host.index(after: index)...]))
                && named(String(host[..<index]))
        }
    }

    /// 正则来自脚本而目标地址来自网页，带单条 100ms 与总预算双层进度超时护栏防止灾难回溯（ReDoS）卡死宿主。
    private static func search(_ regex: NSRegularExpression, in text: String, overallDeadline: Date) -> Bool? {
        let now = Date()
        guard now < overallDeadline else { return nil }
        let deadline = min(now.addingTimeInterval(0.1), overallDeadline)
        var result: Bool? = false
        regex.enumerateMatches(
            in: text,
            options: [.reportProgress, .reportCompletion],
            range: NSRange(text.startIndex..., in: text)
        ) { match, flags, stop in
            if match != nil {
                result = true
                stop.pointee = true
            } else if flags.contains(.internalError) || (flags.contains(.progress) && Date() > deadline) {
                result = nil
                stop.pointee = true
            }
        }
        return result
    }
}
