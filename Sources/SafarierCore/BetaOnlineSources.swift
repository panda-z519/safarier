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

// MARK: - 油猴脚本平台（ScriptCat v2 实时接口 + 直链识别 + 精选脚本）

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
    public static func isAllowedUserscriptHost(_ host: String) -> Bool {
        let lower = host.lowercased()
        return lower == "scriptcat.org"
            || lower == "www.scriptcat.org"
            || lower == "greasyfork.org"
            || lower == "update.greasyfork.org"
            || lower == "sleazyfork.org"
            || lower == "openuserjs.org"
            || lower == "raw.githubusercontent.com"
            || lower == "gist.githubusercontent.com"
            || lower == "github.com"
            || lower == "gitlab.com"
            || lower == "codeberg.org"
    }

    /// 将用户粘贴的油猴脚本详情页或源码直链解析为可安全下载的 HTTPS `.user.js` 地址。
    public static func resolveScriptDownloadURL(_ rawInput: String) -> URL? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              BetaMarketURLResolver.isSafeHTTPSURL(url),
              let host = url.host?.lowercased(),
              isAllowedUserscriptHost(host),
              !url.path.contains("..") else {
            return nil
        }

        // 1. ScriptCat 详情页：https://scriptcat.org/zh-CN/script-show-page/522 -> /scripts/code/522/script.user.js
        if host == "scriptcat.org" || host == "www.scriptcat.org" {
            let segments = url.path.split(separator: "/").map(String.init)
            if let showIdx = segments.firstIndex(of: "script-show-page"),
               showIdx + 1 < segments.count,
               let scriptID = Int(segments[showIdx + 1]), scriptID > 0 {
                return URL(string: "https://scriptcat.org/scripts/code/\(scriptID)/script.user.js")
            }
            if url.path.hasSuffix(".user.js") {
                return url
            }
            return nil
        }

        // 2. Greasy Fork 详情页：https://greasyfork.org/zh-CN/scripts/12345-name -> /scripts/12345/code/script.user.js
        if host == "greasyfork.org" || host == "sleazyfork.org" {
            if url.path.hasSuffix(".user.js") { return url }
            let segments = url.path.split(separator: "/").map(String.init)
            if let idx = segments.firstIndex(of: "scripts"), idx + 1 < segments.count {
                let rawID = segments[idx + 1].split(separator: "-").first.map(String.init) ?? ""
                if let scriptID = Int(rawID), scriptID > 0 {
                    return URL(string: "https://\(host)/scripts/\(scriptID)/code/script.user.js")
                }
            }
            return nil
        }

        // 3. GitHub 网页版链接处理：基于未解码的 percentEncodedPath 保留 %23 / %3F / %2F 等编码字符，
        // 自动将 /blob/ 或 /raw/ 转为 raw.githubusercontent.com 直链，放行 /releases/download/ 与 /releases/latest/download/ 直链。
        if host == "github.com" {
            guard url.path.lowercased().hasSuffix(".user.js"),
                  let encodedPath = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath else {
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

        // 4. 通用白名单直链（以 .user.js 结尾）
        if url.path.lowercased().hasSuffix(".user.js") {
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

    private static func inferScene(name: String, description: String, tags: [String], matches: [String]) -> BetaUserscriptScene {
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
