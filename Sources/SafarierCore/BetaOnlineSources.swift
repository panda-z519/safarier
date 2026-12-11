import Foundation

// MARK: - 开放扩展库（Mozilla AMO v5）在线实时搜索与静态 Safari 权限预检

public enum BetaAMOExtensionClient {
    /// 获取当前生效应用语言代码（优先 `-AppleLanguages` / 应用本地化，回退系统首选语言）。
    public static var currentAppLanguageCode: String {
        if let appLang = UserDefaults.standard.stringArray(forKey: "AppleLanguages")?.first, !appLang.isEmpty {
            return appLang
        }
        if let bundleLang = Bundle.main.preferredLocalizations.first, !bundleLang.isEmpty {
            return bundleLang
        }
        return Locale.preferredLanguages.first ?? "zh-Hans"
    }

    /// 构造 AMO v5 公开检索接口（无需鉴权、按当前语言自适应返回多语种信息、直接返回图标与权限清单）。
    public static func searchURL(
        query: String,
        page: Int = 1,
        pageSize: Int = 24,
        languageCode: String? = nil
    ) -> URL? {
        var components = URLComponents(string: "https://addons.mozilla.org/api/v5/addons/search/")
        let effectiveLang = amoLanguageQueryValue(for: languageCode ?? currentAppLanguageCode)
        var items: [URLQueryItem] = [
            URLQueryItem(name: "type", value: "extension"),
            URLQueryItem(name: "lang", value: effectiveLang),
            URLQueryItem(name: "sort", value: query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "users" : "relevance"),
            URLQueryItem(name: "page", value: String(max(1, page))),
            URLQueryItem(name: "page_size", value: String(min(max(1, pageSize), 30))),
        ]
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            items.append(URLQueryItem(name: "q", value: trimmed))
        }
        components?.queryItems = items
        return components?.url
    }

    /// 解析 AMO v5 检索 JSON，并基于其返回的 `permissions` / `optional_permissions` 在下载前完成静态 Safari 兼容预检。
    public static func parseSearchResponse(
        from data: Data,
        osSupportsWebExtensions: Bool = BetaExtensionCompatibilityGate.currentOSSupportsWebExtensions,
        languageCode: String? = nil
    ) throws -> [BetaMarketExtensionItem] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = root["results"] as? [[String: Any]] else {
            throw WorkspaceError.invalidExtensionManifest
        }

        let effectiveLanguage = languageCode ?? currentAppLanguageCode
        let paletteHexes = ["#2563EB", "#4F46E5", "#0F766E", "#D97706", "#DC2626", "#7C3AED", "#0284C7", "#15803D"]
        var parsed: [BetaMarketExtensionItem] = []
        parsed.reserveCapacity(results.count)

        for (index, entry) in results.enumerated() {
            guard let idNum = entry["id"] as? Int,
                  let slug = entry["slug"] as? String, !slug.isEmpty else { continue }
            let name = pickLocalizedString(entry["name"], languageCode: effectiveLanguage) ?? slug
            let summary = pickLocalizedString(entry["summary"], languageCode: effectiveLanguage) ?? ""
            let pageURL = sanitizeSafeHTTPSURL(entry["url"] as? String)
            let iconURL = sanitizeAllowedIconURL(entry["icon_url"] as? String)

            let currentVersion = entry["current_version"] as? [String: Any]
            let version = (currentVersion?["version"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "1.0"
            let fileObj = currentVersion?["file"] as? [String: Any]
            let rawDownloadURL = sanitizeSafeHTTPSURL(fileObj?["url"] as? String)
            let safeDownloadURL: String? = {
                guard let raw = rawDownloadURL,
                      let url = URL(string: raw),
                      let host = url.host,
                      BetaMarketURLResolver.isAllowedDownloadHost(host),
                      !url.path.contains("..") else {
                    return nil
                }
                return raw
            }()

            let permissions = fileObj?["permissions"] as? [String] ?? []
            let optionalPermissions = fileObj?["optional_permissions"] as? [String] ?? []

            let eval = evaluateRemotePermissions(
                requiredPermissions: permissions,
                optionalPermissions: optionalPermissions,
                extensionName: name,
                osSupportsWebExtensions: osSupportsWebExtensions
            )

            let ratings = entry["ratings"] as? [String: Any]
            let avgRating = (ratings?["average"] as? Double) ?? 0
            let ratingText = avgRating > 0 ? String(format: "%.1f", avgRating) : nil
            let users = (entry["average_daily_users"] as? Int) ?? 0
            let usersText = formatCompactUsers(users, languageCode: effectiveLanguage)
            let category = inferCategory(name: name, description: summary)
            let tintHex = paletteHexes[index % paletteHexes.count]

            let summaryPerms: [String] = Array(
                permissions
                    .filter { !$0.contains("://") && !$0.contains("<all_urls>") }
                    .prefix(3)
            )

            parsed.append(
                BetaMarketExtensionItem(
                    id: "amo:\(idNum)",
                    logicalID: "amo:\(slug)",
                    canonicalKey: slug.lowercased(),
                    name: name,
                    version: version,
                    origin: .amo,
                    category: category,
                    sourceLabel: L10n.text("AMO 开放库"),
                    descriptionText: summary.isEmpty ? L10n.text("来自开放 WebExtension 扩展目录的社区扩展") : summary,
                    iconSymbol: String(name.prefix(2)).uppercased(),
                    iconTintHex: tintHex,
                    iconImageURL: iconURL,
                    ratingText: ratingText,
                    usersCountText: usersText,
                    storePageURL: pageURL,
                    downloadURL: eval.verdict == .incompatible ? nil : safeDownloadURL,
                    localPath: nil,
                    permissionsSummary: summaryPerms,
                    evaluation: eval
                )
            )
        }
        return parsed
    }

    /// 复用 `WebExtensionUnsupportedAPI` 单一权威规则表，对远程接口返回的权限清单执行下载前静态预检。
    /// 与 `WebExtensionManifest` 统一 `nativeMessaging` 判定口径：内置 Userscripts 宿主放行，必选外部宿主阻塞，可选外部宿主标记降级。
    public static func evaluateRemotePermissions(
        requiredPermissions: [String],
        optionalPermissions: [String],
        extensionName: String = "",
        osSupportsWebExtensions: Bool = BetaExtensionCompatibilityGate.currentOSSupportsWebExtensions
    ) -> BetaCompatibilityEvaluation {
        guard osSupportsWebExtensions else {
            let reason = L10n.text("当前 macOS 版本低于原生 Safari 扩展运行要求（需 macOS 15.4 及以上），暂不允许加载。")
            return BetaCompatibilityEvaluation(
                verdict: .incompatible,
                blockReason: reason,
                alternativeHint: L10n.text("请升级至 macOS 15.4 及以上版本后再试。"),
                layers: [
                    BetaCompatibilityLayerStep(title: L10n.text("1. 环境与结构准入"), status: .failed, detail: reason),
                    BetaCompatibilityLayerStep(title: L10n.text("2. 核心能力与冲突检测"), status: .skipped, detail: L10n.text("系统版本未达门槛")),
                    BetaCompatibilityLayerStep(title: L10n.text("3. 辅助能力降级评估"), status: .skipped, detail: L10n.text("已中止")),
                    BetaCompatibilityLayerStep(title: L10n.text("4. Safari 引擎装载预检"), status: .skipped, detail: L10n.text("已拦截")),
                ]
            )
        }

        let requiredSet = Set(requiredPermissions)
        let optionalSet = Set(optionalPermissions)
        var blockingReasons: [String] = []
        var degradedReasons: [String] = []
        let declaresRequiredNative = requiredSet.contains("nativeMessaging")
        let declaresOptionalNative = optionalSet.contains("nativeMessaging")
        let requiresNativeHost = declaresRequiredNative || declaresOptionalNative
        let hasBuiltInNativeHost = requiresNativeHost && UserscriptsNativeHost.isUserscriptsExtensionName(extensionName)

        if declaresRequiredNative && !hasBuiltInNativeHost {
            blockingReasons.append(L10n.text("强依赖外部桌面伴侣程序（nativeMessaging），独立沙盒无法直接通信"))
        } else if declaresOptionalNative && !hasBuiltInNativeHost {
            degradedReasons.append(L10n.text("声明了可选原生宿主通信（nativeMessaging），缺少外部原生宿主时对应辅助能力可能受限"))
        }

        for descriptor in WebExtensionUnsupportedAPI.descriptors {
            if requiredSet.contains(descriptor.name) {
                if descriptor.blockingWhenRequired {
                    blockingReasons.append(descriptor.warning)
                } else {
                    degradedReasons.append(descriptor.warning)
                }
            } else if optionalSet.contains(descriptor.name) {
                degradedReasons.append(L10n.text("可选权限：%@", descriptor.warning))
            }
        }

        let layer1 = BetaCompatibilityLayerStep(
            title: L10n.text("1. 环境与结构准入"),
            status: .passed,
            detail: L10n.text("来自开放 WebExtension 标准目录，下载时将校验归档安全上限与清单结构")
        )

        if let firstBlock = blockingReasons.first {
            return BetaCompatibilityEvaluation(
                verdict: .incompatible,
                coreCapabilities: [],
                degradedCapabilities: degradedReasons,
                blockReason: firstBlock,
                alternativeHint: L10n.text("建议改用同类兼容扩展，或在「油猴脚本」分页检索原生用户脚本替代。"),
                requiresNativeHost: requiresNativeHost,
                layers: [
                    layer1,
                    BetaCompatibilityLayerStep(title: L10n.text("2. 核心能力与冲突检测"), status: .failed, detail: firstBlock),
                    BetaCompatibilityLayerStep(title: L10n.text("3. 辅助能力降级评估"), status: .skipped, detail: L10n.text("核心不满足要求，已中止")),
                    BetaCompatibilityLayerStep(title: L10n.text("4. Safari 引擎装载预检"), status: .skipped, detail: L10n.text("已置灰拦截，禁止入库")),
                ]
            )
        }

        let coreCaps = [
            L10n.text("标准 WebExtension 工具栏弹窗与网页增强"),
            L10n.text("支持下载后自动执行第 4 层 Safari 引擎装载预演"),
        ]

        if !degradedReasons.isEmpty {
            return BetaCompatibilityEvaluation(
                verdict: .partial,
                coreCapabilities: coreCaps,
                degradedCapabilities: degradedReasons,
                requiresNativeHost: requiresNativeHost,
                layers: [
                    layer1,
                    BetaCompatibilityLayerStep(title: L10n.text("2. 核心能力与冲突检测"), status: .passed, detail: L10n.text("核心权限满足 Safari 使用要求")),
                    BetaCompatibilityLayerStep(title: L10n.text("3. 辅助能力降级评估"), status: .warning, detail: degradedReasons.joined(separator: L10n.text("；"))),
                    BetaCompatibilityLayerStep(title: L10n.text("4. Safari 引擎装载预检"), status: .pending, detail: L10n.text("知情确认后将下载并执行引擎预演")),
                ]
            )
        }

        return BetaCompatibilityEvaluation(
            verdict: .compatible,
            coreCapabilities: coreCaps,
            requiresNativeHost: requiresNativeHost,
            layers: [
                layer1,
                BetaCompatibilityLayerStep(title: L10n.text("2. 核心能力与冲突检测"), status: .passed, detail: L10n.text("未发现浏览器专属冲突权限或强阻塞依赖")),
                BetaCompatibilityLayerStep(title: L10n.text("3. 辅助能力降级评估"), status: .passed, detail: L10n.text("全部声明能力均在当前 Safari 内核支持范围内")),
                BetaCompatibilityLayerStep(title: L10n.text("4. Safari 引擎装载预检"), status: .pending, detail: L10n.text("安装前将自动执行本机实时装载预演确保零报错")),
            ]
        )
    }

    /// 按语言习惯精确格式化大额用户数（中文万/亿，俄文 тыс./млн，英文及其他语言 K/M），彻底避免 10 倍量纲错位。
    public static func formatCompactUsers(_ count: Int, languageCode: String? = nil) -> String? {
        formatCompactCount(count, languageCode: languageCode ?? currentAppLanguageCode, suffixPlusBelowThreshold: true)
    }

    internal static func formatCompactCount(
        _ count: Int,
        languageCode: String,
        suffixPlusBelowThreshold: Bool
    ) -> String? {
        guard count > 0 else { return nil }
        let normalized = languageCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if normalized.hasPrefix("zh") {
            if count >= 100_000_000 {
                let yi = Double(count) / 100_000_000.0
                return "\(formatCompactDecimal(yi))亿+"
            }
            if count >= 10_000 {
                let wan = Double(count) / 10_000.0
                return "\(formatCompactDecimal(wan))万+"
            }
            return suffixPlusBelowThreshold ? "\(count)+" : "\(count)"
        }

        if normalized.hasPrefix("ru") {
            if count >= 1_000_000 {
                let millions = Double(count) / 1_000_000.0
                return "\(formatCompactDecimal(millions)) млн+"
            }
            if count >= 1_000 {
                let thousands = Double(count) / 1_000.0
                return "\(formatCompactDecimal(thousands)) тыс.+"
            }
            return suffixPlusBelowThreshold ? "\(count)+" : "\(count)"
        }

        if count >= 1_000_000 {
            let millions = Double(count) / 1_000_000.0
            return "\(formatCompactDecimal(millions))M+"
        }
        if count >= 1_000 {
            let thousands = Double(count) / 1_000.0
            return "\(formatCompactDecimal(thousands))K+"
        }
        return suffixPlusBelowThreshold ? "\(count)+" : "\(count)"
    }

    private static func formatCompactDecimal(_ value: Double) -> String {
        if value >= 100 {
            return String(Int(value))
        }
        let formatted = String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), value)
        if formatted.hasSuffix(".0") {
            return String(formatted.dropLast(2))
        }
        return formatted
    }

    private static func amoLanguageQueryValue(for languageCode: String) -> String {
        let lower = languageCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("zh-hant") || lower.hasPrefix("zh-tw") || lower.hasPrefix("zh-hk") {
            return "zh-TW"
        }
        if lower.hasPrefix("zh") {
            return "zh-CN"
        }
        if lower.hasPrefix("ru") {
            return "ru"
        }
        if lower.hasPrefix("ja") {
            return "ja"
        }
        if lower.hasPrefix("ko") {
            return "ko"
        }
        return "en-US"
    }

    private static func pickLocalizedString(_ raw: Any?, languageCode: String) -> String? {
        if let str = raw as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        guard let dict = raw as? [String: String] else { return nil }
        let lower = languageCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let preferredKeys: [String]
        if lower.hasPrefix("zh-hant") || lower.hasPrefix("zh-tw") || lower.hasPrefix("zh-hk") {
            preferredKeys = ["zh-TW", "zh-HK", "zh-CN", "en-US", "en-GB"]
        } else if lower.hasPrefix("zh") {
            preferredKeys = ["zh-CN", "zh-Hans", "zh-TW", "en-US", "en-GB"]
        } else if lower.hasPrefix("ru") {
            preferredKeys = ["ru", "ru-RU", "en-US", "en-GB", "zh-CN"]
        } else {
            preferredKeys = ["en-US", "en-GB", "en", "zh-CN"]
        }
        for key in preferredKeys {
            if let value = dict[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                return value
            }
        }
        return dict.values.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
    }

    private static func sanitizeSafeHTTPSURL(_ raw: String?) -> String? {
        guard let raw,
              let url = URL(string: raw),
              BetaMarketURLResolver.isSafeHTTPSURL(url) else {
            return nil
        }
        return raw
    }

    private static func sanitizeAllowedIconURL(_ raw: String?) -> String? {
        guard let raw,
              let url = URL(string: raw),
              BetaMarketURLResolver.isSafeHTTPSURL(url),
              let host = url.host,
              BetaMarketURLResolver.isAllowedIconHost(host) else {
            return nil
        }
        return raw
    }

    private static func inferCategory(name: String, description: String) -> BetaMarketCategory {
        let text = "\(name) \(description)".lowercased()
        if text.contains("adblock") || text.contains("ublock") || text.contains("privacy") || text.contains("tracker") || text.contains("cookie") || text.contains("密码") || text.contains("password") || text.contains("隐私") || text.contains("拦截") {
            return .privacy
        }
        if text.contains("amazon") || text.contains("price") || text.contains("shop") || text.contains("电商") || text.contains("汇率") || text.contains("运营") {
            return .ops
        }
        if text.contains("json") || text.contains("dev") || text.contains("react") || text.contains("vue") || text.contains("github") || text.contains("css") || text.contains("font") || text.contains("开发") {
            return .dev
        }
        if text.contains("dark") || text.contains("theme") || text.contains("reader") || text.contains("深色") || text.contains("阅读") {
            return .appearance
        }
        if text.contains("ai") || text.contains("gpt") || text.contains("claude") || text.contains("llm") {
            return .ai
        }
        if text.contains("video") || text.contains("youtube") || text.contains("bilibili") || text.contains("audio") || text.contains("media") || text.contains("视频") || text.contains("图片") {
            return .media
        }
        return .efficiency
    }
}

// MARK: - 油猴脚本与用户样式平台（ScriptCat v2 / Greasy Fork 实时接口 + 全站点直链解析 + 精选脚本）

/// 油猴脚本与网页样式在线检索来源。
public enum BetaUserscriptSource: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    case all
    case scriptCat
    case greasyFork
    case greasyForkCSS
    case userStylesWorld

    public var title: String {
        switch self {
        case .all: return L10n.text("全部来源")
        case .scriptCat: return L10n.text("ScriptCat 脚本猫")
        case .greasyFork: return "Greasy Fork"
        case .greasyForkCSS: return L10n.text("Greasy Fork 样式")
        case .userStylesWorld: return "UserStyles.world"
        }
    }
}

public enum BetaUserscriptScene: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    case general
    case video
    case reading
    case dev
    case commerce

    public var title: String {
        switch self {
        case .general: return L10n.text("通用增强")
        case .video: return L10n.text("B站 / 视频")
        case .reading: return L10n.text("阅读 / 社区")
        case .dev: return L10n.text("GitHub / 开发")
        case .commerce: return L10n.text("电商 / 运营")
        }
    }
}

public enum BetaUserscriptSort: String, Codable, Equatable, CaseIterable, Sendable {
    case todayDownload = "today_download"
    case totalDownload = "total_download"
    case score = "score"

    public var title: String {
        switch self {
        case .todayDownload: return L10n.text("今日热门")
        case .totalDownload: return L10n.text("总安装量")
        case .score: return L10n.text("社区高分")
        }
    }
}

public struct BetaUserscriptMarketItem: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let version: String
    public let author: String
    public let sourceLabel: String
    public let scene: BetaUserscriptScene
    public let descriptionText: String
    public let iconSymbol: String
    public let iconTintHex: String
    public let iconImageURL: String?
    public let ratingText: String?
    public let installCountText: String?
    public let todayInstallText: String?
    public let matches: [String]
    public let grants: [String]
    public let scriptCodeURL: String
    public let detailPageURL: String?

    public init(
        id: String,
        name: String,
        version: String,
        author: String,
        sourceLabel: String,
        scene: BetaUserscriptScene,
        descriptionText: String,
        iconSymbol: String,
        iconTintHex: String,
        iconImageURL: String? = nil,
        ratingText: String? = nil,
        installCountText: String? = nil,
        todayInstallText: String? = nil,
        matches: [String] = [],
        grants: [String] = [],
        scriptCodeURL: String,
        detailPageURL: String? = nil
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.author = author
        self.sourceLabel = sourceLabel
        self.scene = scene
        self.descriptionText = descriptionText
        self.iconSymbol = iconSymbol
        self.iconTintHex = iconTintHex
        self.iconImageURL = iconImageURL
        self.ratingText = ratingText
        self.installCountText = installCountText
        self.todayInstallText = todayInstallText
        self.matches = matches
        self.grants = grants
        self.scriptCodeURL = scriptCodeURL
        self.detailPageURL = detailPageURL
    }
}

public enum BetaUserscriptURLResolver {
    /// 判断路径或文件名是否具有受支持的用户脚本或用户样式后缀（`.user.js` / `.user.css`）。
    public static func isSupportedScriptFileExtension(_ pathOrFilename: String) -> Bool {
        let lower = pathOrFilename.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.hasSuffix(".user.js") || lower.hasSuffix(".user.css")
    }

    public static func isAllowedUserscriptHost(_ host: String) -> Bool {
        var lower = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while lower.hasSuffix(".") {
            lower.removeLast()
        }
        guard !BetaMarketURLResolver.isDisallowedLocalOrPrivateHost(lower) else { return false }
        return lower == "scriptcat.org"
            || lower == "www.scriptcat.org"
            || lower == "greasyfork.org"
            || lower == "www.greasyfork.org"
            || lower == "api.greasyfork.org"
            || lower == "update.greasyfork.org"
            || lower == "sleazyfork.org"
            || lower == "www.sleazyfork.org"
            || lower == "update.sleazyfork.org"
            || lower == "openuserjs.org"
            || lower == "raw.githubusercontent.com"
            || lower == "gist.githubusercontent.com"
            || lower == "github.com"
            || lower == "gist.github.com"
            || lower == "gitlab.com"
            || lower == "codeberg.org"
            || lower == "userstyles.world"
            || lower == "www.userstyles.world"
    }

    /// 将用户粘贴的油猴脚本 / UserCSS 详情页或源码直链解析为可安全下载的 HTTPS `.user.js` / `.user.css` 地址。
    public static func resolveScriptDownloadURL(_ rawInput: String) -> URL? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              BetaMarketURLResolver.isSafeHTTPSURL(url),
              let rawHost = url.host else {
            return nil
        }
        var host = rawHost.lowercased()
        while host.hasSuffix(".") {
            host.removeLast()
        }
        guard isAllowedUserscriptHost(host),
              !url.path.contains("..") else {
            return nil
        }

        let encodedPath = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? url.path
        guard !encodedPath.contains("..") else { return nil }

        // 1. ScriptCat 详情页：https://scriptcat.org/zh-CN/script-show-page/522 -> /scripts/code/522/script.user.js
        if host == "scriptcat.org" || host == "www.scriptcat.org" {
            let segments = url.path.split(separator: "/").map(String.init)
            if let showIdx = segments.firstIndex(of: "script-show-page"),
               showIdx + 1 < segments.count,
               let scriptID = Int(segments[showIdx + 1]), scriptID > 0 {
                return URL(string: "https://scriptcat.org/scripts/code/\(scriptID)/script.user.js")
            }
            if isSupportedScriptFileExtension(url.path) {
                return url
            }
            return nil
        }

        // 2. Greasy Fork / Sleazy Fork 详情页及主站 /scripts/<id>/code/... 直链：
        // 统一改写至官方直出更新域 update.greasyfork.org / update.sleazyfork.org，避免主站 Cloudflare 403 拦截。
        if host == "greasyfork.org" || host == "www.greasyfork.org"
            || host == "sleazyfork.org" || host == "www.sleazyfork.org" {
            let updateHost = (host == "sleazyfork.org" || host == "www.sleazyfork.org")
                ? "update.sleazyfork.org"
                : "update.greasyfork.org"
            let fileSuffix = url.path.lowercased().hasSuffix(".user.css") ? "script.user.css" : "script.user.js"
            let segments = url.path.split(separator: "/").map(String.init)
            if let idx = segments.firstIndex(of: "scripts"), idx + 1 < segments.count {
                let rawID = segments[idx + 1].split(separator: "-").first.map(String.init) ?? ""
                if let scriptID = Int(rawID), scriptID > 0 {
                    return URL(string: "https://\(updateHost)/scripts/\(scriptID)/\(fileSuffix)")
                }
            }
            if isSupportedScriptFileExtension(url.path) { return url }
            return nil
        }

        // 3. OpenUserJS 详情页：https://openuserjs.org/scripts/<author>/<name> -> /install/<author>/<name>.user.js
        if host == "openuserjs.org" {
            if isSupportedScriptFileExtension(url.path) { return url }
            let segments = encodedPath.split(separator: "/").map(String.init)
            if segments.count >= 3 && segments[0] == "scripts" && !segments[1].isEmpty && !segments[2].isEmpty {
                let scriptSlug = segments[2].lowercased().hasSuffix(".user.js") ? segments[2] : "\(segments[2]).user.js"
                var installComponents = URLComponents()
                installComponents.scheme = "https"
                installComponents.host = "openuserjs.org"
                installComponents.percentEncodedPath = "/install/\(segments[1])/\(scriptSlug)"
                return installComponents.url
            }
            return nil
        }

        // 4. GitHub 网页版链接：基于未解码 percentEncodedPath 保留 %23 / %3F / %2F 等编码字符，
        // 自动将 /blob/ 或 /raw/ 转为 raw.githubusercontent.com 直链，放行 /releases/download/ 与 /releases/latest/download/ 直链（同时支持 .user.js 与 .user.css）。
        if host == "github.com" {
            guard isSupportedScriptFileExtension(url.path) else {
                return nil
            }
            let segments = encodedPath.split(separator: "/").map(String.init)
            if segments.count >= 5 && (segments[2] == "blob" || segments[2] == "raw") {
                var rawComponents = URLComponents()
                rawComponents.scheme = "https"
                rawComponents.host = "raw.githubusercontent.com"
                rawComponents.percentEncodedPath = "/" + ([segments[0], segments[1]] + segments.dropFirst(3)).joined(separator: "/")
                return rawComponents.url
            }
            if segments.count >= 6 && segments[2] == "releases" && segments[3] == "download" {
                return url
            }
            if segments.count >= 6 && segments[2] == "releases" && segments[3] == "latest" && segments[4] == "download" {
                return url
            }
            return nil
        }

        // 5. GitHub Gist：https://gist.github.com/<user>/<gistID>/raw/.../*.user.{js,css} -> gist.githubusercontent.com
        if host == "gist.github.com" {
            guard isSupportedScriptFileExtension(url.path) else { return nil }
            let segments = encodedPath.split(separator: "/").map(String.init)
            if segments.count >= 4 && segments[2] == "raw" {
                var rawComponents = URLComponents()
                rawComponents.scheme = "https"
                rawComponents.host = "gist.githubusercontent.com"
                rawComponents.percentEncodedPath = encodedPath
                return rawComponents.url
            }
            return nil
        }

        // 6. GitLab：支持 /-/blob/ 自动转换为 /-/raw/，并直接放行 /-/raw/ 直链（.user.js 与 .user.css）
        if host == "gitlab.com" {
            guard isSupportedScriptFileExtension(url.path) else { return nil }
            if let blobRange = encodedPath.range(of: "/-/blob/") {
                var rawComponents = URLComponents()
                rawComponents.scheme = "https"
                rawComponents.host = "gitlab.com"
                rawComponents.percentEncodedPath = encodedPath.replacingCharacters(in: blobRange, with: "/-/raw/")
                return rawComponents.url
            }
            if encodedPath.contains("/-/raw/") || encodedPath.contains("/raw/") {
                return url
            }
            return nil
        }

        // 7. Codeberg：支持 /src/branch/ 自动转换为 /raw/branch/，并放行 /raw/branch/ 与 /releases/download/ 直链
        if host == "codeberg.org" {
            guard isSupportedScriptFileExtension(url.path) else { return nil }
            if let srcRange = encodedPath.range(of: "/src/branch/") {
                var rawComponents = URLComponents()
                rawComponents.scheme = "https"
                rawComponents.host = "codeberg.org"
                rawComponents.percentEncodedPath = encodedPath.replacingCharacters(in: srcRange, with: "/raw/branch/")
                return rawComponents.url
            }
            if encodedPath.contains("/raw/branch/") || encodedPath.contains("/releases/download/") {
                return url
            }
            return nil
        }

        // 8. UserStyles.world：详情页 /style/<id>(/...) -> /api/style/<id>.user.css，同时放行 /api/style/<id>.user.css 直链
        if host == "userstyles.world" || host == "www.userstyles.world" {
            if url.path.lowercased().hasSuffix(".user.css") {
                return url
            }
            let segments = url.path.split(separator: "/").map(String.init)
            if segments.count >= 2 && segments[0] == "style",
               let styleID = Int(segments[1]), styleID > 0 {
                return URL(string: "https://userstyles.world/api/style/\(styleID).user.css")
            }
            return nil
        }

        // 9. 通用白名单直链（以 .user.js 或 .user.css 结尾）
        if isSupportedScriptFileExtension(url.path) {
            return url
        }

        return nil
    }
}

public enum BetaScriptCatClient {
    public static func searchURL(
        query: String,
        sort: BetaUserscriptSort = .todayDownload,
        page: Int = 1,
        size: Int = 24
    ) -> URL? {
        var components = URLComponents(string: "https://scriptcat.org/api/v2/scripts")
        var items: [URLQueryItem] = [
            URLQueryItem(name: "page", value: String(max(1, page))),
            URLQueryItem(name: "size", value: String(min(max(1, size), 30))),
            URLQueryItem(name: "sort", value: sort.rawValue),
        ]
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            items.append(URLQueryItem(name: "keyword", value: trimmed))
        }
        components?.queryItems = items
        return components?.url
    }

    public static func parseListResponse(from data: Data, languageCode: String? = nil) throws -> [BetaUserscriptMarketItem] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataDict = root["data"] as? [String: Any],
              let list = dataDict["list"] as? [[String: Any]] else {
            throw WorkspaceError.invalidExtensionManifest
        }

        let effectiveLanguage = languageCode ?? BetaAMOExtensionClient.currentAppLanguageCode
        let paletteHexes = ["#E11D48", "#4F46E5", "#0284C7", "#0F766E", "#D97706", "#7C3AED", "#15803D", "#334155"]
        var result: [BetaUserscriptMarketItem] = []
        result.reserveCapacity(list.count)

        for (idx, item) in list.enumerated() {
            guard let scriptID = item["id"] as? Int, scriptID > 0,
                  let name = item["name"] as? String, !name.isEmpty else { continue }
            let desc = (item["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rawAuthor = (item["username"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let author = rawAuthor.isEmpty ? L10n.text("社区作者") : rawAuthor
            let scriptObj = item["script"] as? [String: Any]
            let version = (scriptObj?["version"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "1.0"
            let metaJSON = scriptObj?["meta_json"] as? [String: Any]
            let rawIcon = (metaJSON?["icon"] as? [String])?.first
            let iconURL = normalizeScriptCatIconURL(rawIcon)
            let matches = (metaJSON?["match"] as? [String]) ?? (metaJSON?["include"] as? [String]) ?? []
            let grants = (metaJSON?["grant"] as? [String]) ?? []

            let totalInstall = (item["total_install"] as? Int) ?? 0
            let todayInstall = (item["today_install"] as? Int) ?? 0
            let score = (item["score"] as? Int) ?? 0
            let scoreNum = (item["score_num"] as? Int) ?? 0
            let ratingText: String? = scoreNum > 0
                ? String(format: "%.1f", min(5.0, Double(score) / Double(scoreNum) / 10.0))
                : nil

            let tags = (item["tags"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
            let scene = inferScene(name: name, description: desc, tags: tags, matches: matches)

            result.append(
                BetaUserscriptMarketItem(
                    id: "scriptcat:\(scriptID)",
                    name: name,
                    version: version,
                    author: author,
                    sourceLabel: L10n.text("ScriptCat 脚本猫"),
                    scene: scene,
                    descriptionText: desc.isEmpty ? L10n.text("来自 ScriptCat 脚本猫社区的油猴用户脚本") : desc,
                    iconSymbol: String(name.prefix(2)).uppercased(),
                    iconTintHex: paletteHexes[idx % paletteHexes.count],
                    iconImageURL: iconURL,
                    ratingText: ratingText,
                    installCountText: formatInstallCount(totalInstall, languageCode: effectiveLanguage),
                    todayInstallText: todayInstall > 0 ? "+\(todayInstall)" : nil,
                    matches: Array(matches.prefix(4)),
                    grants: Array(grants.prefix(6)),
                    scriptCodeURL: "https://scriptcat.org/scripts/code/\(scriptID)/script.user.js",
                    detailPageURL: "https://scriptcat.org/zh-CN/script-show-page/\(scriptID)"
                )
            )
        }
        return result
    }

    /// 内置高频精选油猴脚本（离线即时可见，联网加载后与 ScriptCat 实时列表融合去重）。
    public static func builtInFeaturedScripts(languageCode: String? = nil) -> [BetaUserscriptMarketItem] {
        let effectiveLanguage = languageCode ?? BetaAMOExtensionClient.currentAppLanguageCode
        return [
            BetaUserscriptMarketItem(
                id: "scriptcat:522",
                name: "Bilibili Evolved",
                version: "2.9.6",
                author: "the1812",
                sourceLabel: L10n.text("ScriptCat 脚本猫"),
                scene: .video,
                descriptionText: L10n.text("强大的哔哩哔哩模块化增强脚本：自定义播放器布局、夜间模式、清爽首页、封面提取与评论过滤。"),
                iconSymbol: "B+",
                iconTintHex: "#E11D48",
                ratingText: "4.9",
                installCountText: formatInstallCount(1_800_000, languageCode: effectiveLanguage),
                todayInstallText: "+3,200",
                matches: ["*://*.bilibili.com/*"],
                grants: ["GM_xmlhttpRequest", "GM_setValue", "GM_addStyle"],
                scriptCodeURL: "https://scriptcat.org/scripts/code/522/script.user.js",
                detailPageURL: "https://scriptcat.org/zh-CN/script-show-page/522"
            ),
            BetaUserscriptMarketItem(
                id: "scriptcat:321",
                name: L10n.text("东方永页机（自动无缝翻页）"),
                version: "2.18",
                author: "Hoimp",
                sourceLabel: L10n.text("ScriptCat 脚本猫"),
                scene: .general,
                descriptionText: L10n.text("覆盖数千个搜索、论坛、文档与电商站点的自动无缝拼接下一页脚本，告别反复手动点击翻页。"),
                iconSymbol: "∞",
                iconTintHex: "#4F46E5",
                ratingText: "4.9",
                installCountText: formatInstallCount(2_400_000, languageCode: effectiveLanguage),
                todayInstallText: "+5,100",
                matches: ["*://*/*"],
                grants: ["GM_xmlhttpRequest", "GM_registerMenuCommand", "GM_setValue"],
                scriptCodeURL: "https://scriptcat.org/scripts/code/321/script.user.js",
                detailPageURL: "https://scriptcat.org/zh-CN/script-show-page/321"
            ),
            BetaUserscriptMarketItem(
                id: "scriptcat:55",
                name: L10n.text("GitHub 中文化插件"),
                version: "1.9.3",
                author: "maboloshi",
                sourceLabel: L10n.text("ScriptCat 脚本猫"),
                scene: .dev,
                descriptionText: L10n.text("轻量词库驱动的 GitHub 界面汉化与仓库信息翻译辅助，纯用户脚本零扩展权限冲突。"),
                iconSymbol: L10n.text("汉"),
                iconTintHex: "#334155",
                ratingText: "4.8",
                installCountText: formatInstallCount(980_000, languageCode: effectiveLanguage),
                todayInstallText: "+2,100",
                matches: ["https://github.com/*"],
                grants: ["GM_getValue", "GM_setValue", "GM_registerMenuCommand"],
                scriptCodeURL: "https://scriptcat.org/scripts/code/55/script.user.js",
                detailPageURL: "https://scriptcat.org/zh-CN/script-show-page/55"
            ),
            BetaUserscriptMarketItem(
                id: "scriptcat:108",
                name: L10n.text("知乎增强 · 沉浸阅读净化"),
                version: "3.6",
                author: "XIU2",
                sourceLabel: L10n.text("ScriptCat 脚本猫"),
                scene: .reading,
                descriptionText: L10n.text("移除登录弹窗、隐藏推荐广告与盐选卡片、直达外链并支持宽屏阅读与长回答快捷折叠。"),
                iconSymbol: L10n.text("知"),
                iconTintHex: "#0284C7",
                ratingText: "4.8",
                installCountText: formatInstallCount(1_600_000, languageCode: effectiveLanguage),
                todayInstallText: "+2,800",
                matches: ["*://*.zhihu.com/*"],
                grants: ["GM_addStyle", "GM_getValue", "GM_setValue"],
                scriptCodeURL: "https://scriptcat.org/scripts/code/108/script.user.js",
                detailPageURL: "https://scriptcat.org/zh-CN/script-show-page/108"
            ),
            BetaUserscriptMarketItem(
                id: "scriptcat:144",
                name: L10n.text("网页限制解除（允许复制与右键）"),
                version: "3.0",
                author: "Cat73",
                sourceLabel: L10n.text("ScriptCat 脚本猫"),
                scene: .general,
                descriptionText: L10n.text("一键解除各类文库、博客与资料站的禁止选中、禁止复制与屏蔽右键菜单限制。"),
                iconSymbol: "C",
                iconTintHex: "#15803D",
                ratingText: "4.9",
                installCountText: formatInstallCount(3_100_000, languageCode: effectiveLanguage),
                todayInstallText: "+6,000",
                matches: ["*://*/*"],
                grants: ["GM_registerMenuCommand"],
                scriptCodeURL: "https://scriptcat.org/scripts/code/144/script.user.js",
                detailPageURL: "https://scriptcat.org/zh-CN/script-show-page/144"
            ),
            BetaUserscriptMarketItem(
                id: "scriptcat:39",
                name: L10n.text("外链直达（跳过中转拦截页）"),
                version: "2.5",
                author: "CleanLink",
                sourceLabel: L10n.text("ScriptCat 脚本猫"),
                scene: .reading,
                descriptionText: L10n.text("自动跳过知乎、掘金、简书、CSDN 与微博等平台的外链安全确认中转页，点击直达目标站点。"),
                iconSymbol: "↗",
                iconTintHex: "#7C3AED",
                ratingText: "4.8",
                installCountText: formatInstallCount(1_340_000, languageCode: effectiveLanguage),
                todayInstallText: "+2,300",
                matches: ["*://link.zhihu.com/*", "*://link.juejin.cn/*"],
                grants: ["none"],
                scriptCodeURL: "https://scriptcat.org/scripts/code/39/script.user.js",
                detailPageURL: "https://scriptcat.org/zh-CN/script-show-page/39"
            ),
        ]
    }

    /// 仅放行官方可信图标 CDN（或 ScriptCat 站内安全相对路径），拒绝任意第三方/内网图标地址以防无交互真实 IP 泄露与 SSRF。
    private static func normalizeScriptCatIconURL(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("/") && !trimmed.hasPrefix("//") && !trimmed.contains("..") {
            let candidate = "https://scriptcat.org\(trimmed)"
            guard let url = URL(string: candidate), BetaMarketURLResolver.isSafeHTTPSURL(url) else {
                return nil
            }
            return candidate
        }
        guard let url = URL(string: trimmed),
              BetaMarketURLResolver.isSafeHTTPSURL(url),
              let host = url.host,
              BetaMarketURLResolver.isAllowedIconHost(host) else {
            return nil
        }
        return trimmed
    }

    public static func formatInstallCount(_ count: Int, languageCode: String? = nil) -> String? {
        BetaAMOExtensionClient.formatCompactCount(
            count,
            languageCode: languageCode ?? BetaAMOExtensionClient.currentAppLanguageCode,
            suffixPlusBelowThreshold: false
        )
    }

    internal static func inferScene(name: String, description: String, tags: [String], matches: [String]) -> BetaUserscriptScene {
        let text = "\(name) \(description) \(tags.joined(separator: " ")) \(matches.joined(separator: " "))".lowercased()
        if text.contains("bilibili") || text.contains("youtube") || text.contains("视频") || text.contains("弹幕") || text.contains("douyin") || text.contains("vip") {
            return .video
        }
        if text.contains("github") || text.contains("gitlab") || text.contains("stackoverflow") || text.contains("代码") || text.contains("开发") {
            return .dev
        }
        if text.contains("amazon") || text.contains("taobao") || text.contains("jd.com") || text.contains("拼多多") || text.contains("电商") || text.contains("比价") || text.contains("跨境") {
            return .commerce
        }
        if text.contains("zhihu") || text.contains("知乎") || text.contains("掘金") || text.contains("csdn") || text.contains("阅读") || text.contains("外链") || text.contains("百度") {
            return .reading
        }
        return .general
    }
}

// MARK: - Greasy Fork 公开 JSON 检索与按站点反查客户端

public enum BetaGreasyForkClient {
    /// 从用户输入中识别目标网站域名（支持 `site:youtube.com`、`bilibili.com`、`https://www.github.com/...`），
    /// 自动剥离前导 `www.` 并拒绝本机/私网与纯数字版本号误判。
    public static func extractSiteDomainQuery(from rawQuery: String) -> String? {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let candidate: String
        if trimmed.lowercased().hasPrefix("site:") {
            candidate = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            candidate = trimmed
        }
        guard !candidate.isEmpty,
              !candidate.contains(where: \.isWhitespace) else {
            return nil
        }

        var rawHost: String
        if candidate.contains("://"), let parsed = URL(string: candidate), let host = parsed.host {
            rawHost = host
        } else {
            let beforeSlash = candidate.split(separator: "/", maxSplits: 1).first.map(String.init) ?? candidate
            let beforeQuery = beforeSlash.split(separator: "?", maxSplits: 1).first.map(String.init) ?? beforeSlash
            let beforeFragment = beforeQuery.split(separator: "#", maxSplits: 1).first.map(String.init) ?? beforeQuery
            if let colonIdx = beforeFragment.firstIndex(of: ":") {
                rawHost = String(beforeFragment[..<colonIdx])
            } else {
                rawHost = beforeFragment
            }
        }

        rawHost = rawHost.lowercased()
        while rawHost.hasSuffix(".") {
            rawHost.removeLast()
        }
        if rawHost.hasPrefix("www.") {
            let stripped = String(rawHost.dropFirst(4))
            if stripped.contains(".") {
                rawHost = stripped
            }
        }

        guard !rawHost.isEmpty,
              rawHost.contains("."),
              !rawHost.contains(".."),
              !BetaMarketURLResolver.isDisallowedLocalOrPrivateHost(rawHost) else {
            return nil
        }

        let labels = rawHost.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return nil }
        for label in labels {
            guard !label.isEmpty,
                  label.count <= 63,
                  label.first != "-",
                  label.last != "-",
                  label.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else {
                return nil
            }
        }
        // 顶级域名须为长度 ≥ 2 的纯字母，防止把版本号（如 `1.5.22`）误判为网站域名。
        guard let tld = labels.last,
              tld.count >= 2,
              tld.allSatisfy({ $0.isASCII && $0.isLetter }) else {
            return nil
        }

        return rawHost
    }

    /// 构造 Greasy Fork 公开 JSON 列表与搜索接口地址（支持按语言路径、排序、关键词、`language=css` 样式筛选及目标站点 `site=` 反查）。
    public static func searchURL(
        query: String,
        sort: BetaUserscriptSort = .todayDownload,
        page: Int = 1,
        site: String? = nil,
        language: String? = nil,
        languageCode: String? = nil
    ) -> URL? {
        let langSegment = greasyForkLanguageSegment(for: languageCode ?? BetaAMOExtensionClient.currentAppLanguageCode)
        var components = URLComponents(string: "https://api.greasyfork.org/\(langSegment)/scripts.json")
        let sortValue: String
        switch sort {
        case .todayDownload: sortValue = "daily_installs"
        case .totalDownload: sortValue = "total_installs"
        case .score: sortValue = "ratings"
        }

        var items: [URLQueryItem] = [
            URLQueryItem(name: "page", value: String(max(1, page))),
            URLQueryItem(name: "filter_locale", value: "0"),
            URLQueryItem(name: "sort", value: sortValue),
        ]

        if let rawLang = language?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !rawLang.isEmpty {
            items.append(URLQueryItem(name: "language", value: rawLang))
        }

        let resolvedSite: String? = {
            if let explicit = site, let normalized = extractSiteDomainQuery(from: explicit) {
                return normalized
            }
            return extractSiteDomainQuery(from: query)
        }()

        if let resolvedSite {
            items.append(URLQueryItem(name: "site", value: resolvedSite))
        } else {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                items.append(URLQueryItem(name: "q", value: trimmed))
            }
        }
        components?.queryItems = items
        return components?.url
    }

    /// 解析 Greasy Fork 返回的 JSON 脚本/样式数组，强校验 `code_url` 白名单并采用安全缩写徽章（不请求第三方图标外链）。
    public static func parseListResponse(
        from data: Data,
        isCSS: Bool = false,
        languageCode: String? = nil
    ) throws -> [BetaUserscriptMarketItem] {
        guard let list = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw WorkspaceError.invalidExtensionManifest
        }

        let effectiveLanguage = languageCode ?? BetaAMOExtensionClient.currentAppLanguageCode
        let paletteHexes = ["#0F766E", "#2563EB", "#D97706", "#7C3AED", "#E11D48", "#0284C7", "#15803D", "#4F46E5"]
        var result: [BetaUserscriptMarketItem] = []
        result.reserveCapacity(list.count)

        for (idx, item) in list.enumerated() {
            guard let scriptID = item["id"] as? Int, scriptID > 0,
                  let rawName = item["name"] as? String else {
                continue
            }
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty,
                  let rawCodeURL = item["code_url"] as? String,
                  let codeURL = URL(string: rawCodeURL),
                  BetaMarketURLResolver.isSafeHTTPSURL(codeURL),
                  let codeHost = codeURL.host,
                  BetaUserscriptURLResolver.isAllowedUserscriptHost(codeHost),
                  !codeURL.path.contains("..") else {
                continue
            }

            let desc = (item["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let version = (item["version"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let safeVersion = (version?.isEmpty == false ? version! : "1.0")

            let users = item["users"] as? [[String: Any]]
            let rawAuthor = (users?.first?["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let author = rawAuthor.isEmpty ? L10n.text("社区作者") : rawAuthor

            let detailPageURL: String? = {
                guard let raw = item["url"] as? String,
                      let url = URL(string: raw),
                      BetaMarketURLResolver.isSafeHTTPSURL(url),
                      let detailHost = url.host?.lowercased(),
                      detailHost == "greasyfork.org" || detailHost == "www.greasyfork.org" else {
                    return nil
                }
                return raw
            }()

            let totalInstalls = (item["total_installs"] as? Int) ?? 0
            let dailyInstalls = (item["daily_installs"] as? Int) ?? 0
            let goodRatings = (item["good_ratings"] as? Int) ?? 0
            let okRatings = (item["ok_ratings"] as? Int) ?? 0
            let badRatings = (item["bad_ratings"] as? Int) ?? 0
            let ratingText = formatRating(good: goodRatings, ok: okRatings, bad: badRatings, fanScoreRaw: item["fan_score"])

            let matches = (item["applies_to"] as? [String]) ?? []
            let inferredScene = BetaScriptCatClient.inferScene(name: name, description: desc, tags: [], matches: matches)
            let scene: BetaUserscriptScene = (isCSS && inferredScene == .general) ? .reading : inferredScene

            let fallbackDescription = isCSS
                ? L10n.text("来自 Greasy Fork 社区的网页样式（.user.css）")
                : L10n.text("来自 Greasy Fork 社区的油猴用户脚本")

            result.append(
                BetaUserscriptMarketItem(
                    id: isCSS ? "greasyfork-css:\(scriptID)" : "greasyfork:\(scriptID)",
                    name: name,
                    version: safeVersion,
                    author: author,
                    sourceLabel: isCSS ? L10n.text("Greasy Fork 样式") : "Greasy Fork",
                    scene: scene,
                    descriptionText: desc.isEmpty ? fallbackDescription : desc,
                    iconSymbol: isCSS ? "CSS" : String(name.prefix(2)).uppercased(),
                    iconTintHex: paletteHexes[idx % paletteHexes.count],
                    iconImageURL: nil,
                    ratingText: ratingText,
                    installCountText: BetaScriptCatClient.formatInstallCount(totalInstalls, languageCode: effectiveLanguage),
                    todayInstallText: dailyInstalls > 0 ? "+\(dailyInstalls)" : nil,
                    matches: Array(matches.prefix(4)),
                    grants: [],
                    scriptCodeURL: rawCodeURL,
                    detailPageURL: detailPageURL
                )
            )
        }
        return result
    }

    private static func greasyForkLanguageSegment(for languageCode: String) -> String {
        let lower = languageCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("zh") { return "zh-CN" }
        if lower.hasPrefix("ru") { return "ru" }
        return "en"
    }

    private static func formatRating(good: Int, ok: Int, bad: Int, fanScoreRaw: Any?) -> String? {
        let total = good + ok + bad
        if total > 0 {
            let weighted = (Double(good) * 5.0 + Double(ok) * 3.0 + Double(bad) * 1.0) / Double(total)
            return String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), min(5.0, max(1.0, weighted)))
        }
        let parsedFanScore: Double? = {
            if let num = fanScoreRaw as? Double { return num }
            if let num = fanScoreRaw as? Int { return Double(num) }
            if let str = fanScoreRaw as? String { return Double(str.trimmingCharacters(in: .whitespacesAndNewlines)) }
            return nil
        }()
        if let fan = parsedFanScore, fan > 0, fan <= 5.0 {
            return String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), fan)
        }
        return nil
    }
}

// MARK: - UserStyles.world 网页样式在线探索与解析客户端

public enum BetaUserStylesWorldClient {
    private static let maxResultCount = 24

    /// 构造 UserStyles.world 探索与关键词检索地址（`https://userstyles.world/explore`）。
    public static func searchURL(query: String, page: Int = 1) -> URL? {
        var components = URLComponents(string: "https://userstyles.world/explore")
        var items: [URLQueryItem] = []
        if page > 1 {
            items.append(URLQueryItem(name: "page", value: String(page)))
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            items.append(URLQueryItem(name: "search", value: trimmed))
        }
        if !items.isEmpty {
            components?.queryItems = items
        }
        return components?.url
    }

    /// 解析 `userstyles.world/explore` 返回的卡片 HTML，按 ID 去重并最多返回前 24 条安全 `.user.css` 条目。
    /// 仅空数据或非 UTF-8 响应抛错；不含合法卡片的有效 HTML 返回空数组。
    public static func parseExploreHTML(from data: Data, languageCode: String? = nil) throws -> [BetaUserscriptMarketItem] {
        guard !data.isEmpty, let html = String(data: data, encoding: .utf8) else {
            throw WorkspaceError.invalidExtensionManifest
        }

        let effectiveLanguage = languageCode ?? BetaAMOExtensionClient.currentAppLanguageCode
        let paletteHexes = ["#7C3AED", "#4F46E5", "#0F766E", "#0284C7", "#D97706", "#E11D48", "#15803D", "#334155"]
        let cardChunks = html.components(separatedBy: "<div class=\"card")
        guard cardChunks.count > 1 else {
            return []
        }

        var seenIDs = Set<Int>()
        var result: [BetaUserscriptMarketItem] = []
        result.reserveCapacity(min(cardChunks.count - 1, maxResultCount))

        for chunk in cardChunks.dropFirst() {
            if result.count >= maxResultCount { break }
            guard let matched = extractNameLink(in: chunk),
                  seenIDs.insert(matched.id).inserted else {
                continue
            }

            let decodedName = decodeHTMLEntities(matched.rawTitle).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !decodedName.isEmpty else { continue }

            let codeURLString = "https://userstyles.world/api/style/\(matched.id).user.css"
            guard let codeURL = URL(string: codeURLString),
                  BetaMarketURLResolver.isSafeHTTPSURL(codeURL),
                  let codeHost = codeURL.host,
                  BetaUserscriptURLResolver.isAllowedUserscriptHost(codeHost) else {
                continue
            }

            let detailPageURL: String? = {
                guard let slug = matched.slug, isSafeSlug(slug) else {
                    return "https://userstyles.world/style/\(matched.id)"
                }
                let candidate = "https://userstyles.world/style/\(matched.id)/\(slug)"
                guard let url = URL(string: candidate),
                      BetaMarketURLResolver.isSafeHTTPSURL(url),
                      !url.path.contains("..") else {
                    return nil
                }
                return candidate
            }()

            let author: String = {
                if let rawAuthor = extractFirstGroup(pattern: #"href="/user/[^"]+">([^<]+)</a>"#, in: chunk) {
                    let decoded = decodeHTMLEntities(rawAuthor).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !decoded.isEmpty { return decoded }
                }
                return L10n.text("社区作者")
            }()

            let viewsCount: Int = {
                guard let rawViews = extractFirstGroup(pattern: #"data-tooltip="([\d,]+)\s+total views""#, in: chunk) else {
                    return 0
                }
                return Int(rawViews.replacingOccurrences(of: ",", with: "")) ?? 0
            }()

            let scene = BetaScriptCatClient.inferScene(name: decodedName, description: "", tags: [], matches: [])

            result.append(
                BetaUserscriptMarketItem(
                    id: "userstylesworld:\(matched.id)",
                    name: decodedName,
                    version: "latest",
                    author: author,
                    sourceLabel: "UserStyles.world",
                    scene: scene,
                    descriptionText: L10n.text("来自 UserStyles.world 社区的网页主题样式（.user.css）"),
                    iconSymbol: "CSS",
                    iconTintHex: paletteHexes[result.count % paletteHexes.count],
                    iconImageURL: nil,
                    ratingText: nil,
                    installCountText: BetaScriptCatClient.formatInstallCount(viewsCount, languageCode: effectiveLanguage),
                    todayInstallText: nil,
                    matches: [],
                    grants: [],
                    scriptCodeURL: codeURLString,
                    detailPageURL: detailPageURL
                )
            )
        }
        return result
    }

    private static let classBeforeHrefRegex = try? NSRegularExpression(
        pattern: #"<a\b[^>]*\bclass="[^"]*\bname\b[^"]*"[^>]*\bhref="/style/(\d+)(?:/([^"?#<>]+))?"[^>]*>([^<]+)</a>"#,
        options: [.caseInsensitive]
    )

    private static let hrefBeforeClassRegex = try? NSRegularExpression(
        pattern: #"<a\b[^>]*\bhref="/style/(\d+)(?:/([^"?#<>]+))?"[^>]*\bclass="[^"]*\bname\b[^"]*"[^>]*>([^<]+)</a>"#,
        options: [.caseInsensitive]
    )

    private static func extractNameLink(in htmlChunk: String) -> (id: Int, slug: String?, rawTitle: String)? {
        let nsRange = NSRange(htmlChunk.startIndex..., in: htmlChunk)
        for regex in [classBeforeHrefRegex, hrefBeforeClassRegex] {
            guard let regex,
                  let match = regex.firstMatch(in: htmlChunk, options: [], range: nsRange),
                  match.numberOfRanges >= 4,
                  let idRange = Range(match.range(at: 1), in: htmlChunk),
                  let titleRange = Range(match.range(at: 3), in: htmlChunk),
                  let styleID = Int(htmlChunk[idRange]), styleID > 0 else {
                continue
            }
            let slug: String?
            if match.range(at: 2).location != NSNotFound,
               let slugRange = Range(match.range(at: 2), in: htmlChunk) {
                slug = String(htmlChunk[slugRange])
            } else {
                slug = nil
            }
            return (styleID, slug, String(htmlChunk[titleRange]))
        }
        return nil
    }

    private static func extractFirstGroup(pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let nsRange = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: nsRange),
              match.numberOfRanges >= 2,
              let groupRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[groupRange])
    }

    private static func isSafeSlug(_ slug: String) -> Bool {
        guard !slug.isEmpty,
              !slug.contains(".."),
              !slug.contains("/"),
              !slug.contains("\\"),
              !slug.contains(where: \.isWhitespace) else {
            return false
        }
        let lowered = slug.lowercased()
        return !lowered.contains("%2e%2e") && !lowered.contains("%2f") && !lowered.contains("%5c")
    }

    private static func decodeHTMLEntities(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&#x27;", with: "'")
            .replacingOccurrences(of: "&#X27;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")
    }
}
