import Foundation

/// 强类型的浏览器 WebExtension `manifest.json` 解析模型。
/// 统一负责 UTF-8 BOM 剥离、`manifest_version` 非布尔数字校验、`_locales` 安全边界检查与 `__MSG_*__` 本地化、
/// `nativeMessaging` 权限检测以及安全最佳图标选取。
public struct WebExtensionManifest: Equatable, Sendable {
    public let name: String
    public let version: String
    public let manifestVersion: Double
    public let description: String
    public let requiresNativeHost: Bool
    public let iconURL: URL?

    public init(
        name: String,
        version: String,
        manifestVersion: Double,
        description: String = "",
        requiresNativeHost: Bool = false,
        iconURL: URL? = nil
    ) {
        self.name = name
        self.version = version
        self.manifestVersion = manifestVersion
        self.description = description
        self.requiresNativeHost = requiresNativeHost
        self.iconURL = iconURL
    }

    /// 从扩展资源根目录加载并校验 `manifest.json`。
    /// - Parameters:
    ///   - resourceRoot: 包含 `manifest.json` 的扩展根目录。
    ///   - rejectBuiltInChromiumApps: 为 `true` 时过滤旧式 Chrome Packaged App、主题、Kiosk 组件及未解析的 `__MSG_*__` 占位名称。
    public static func load(
        from resourceRoot: URL,
        rejectBuiltInChromiumApps: Bool = false
    ) throws -> WebExtensionManifest {
        let fm = FileManager.default
        let manifestURL = resourceRoot.appendingPathComponent("manifest.json")
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: manifestURL.path, isDirectory: &isDir),
              !isDir.boolValue,
              FileSystemSecurity.isWithinCanonicalRoot(manifestURL, root: resourceRoot) else {
            throw WorkspaceError.invalidExtensionManifest
        }

        let rawData: Data
        do {
            rawData = try Data(contentsOf: manifestURL)
        } catch {
            throw WorkspaceError.invalidExtensionManifest
        }

        let cleanedData = strippingUTF8BOM(rawData)
        guard let manifest = (try? JSONSerialization.jsonObject(with: cleanedData)) as? [String: Any] else {
            throw WorkspaceError.invalidExtensionManifest
        }

        if rejectBuiltInChromiumApps {
            if manifest["theme"] != nil || manifest["app"] != nil {
                throw WorkspaceError.invalidExtensionManifest
            }
            if let kioskOnly = manifest["kiosk_only"] as? Bool, kioskOnly {
                throw WorkspaceError.invalidExtensionManifest
            }
        }

        // 严禁 JSON 布尔值（true/false 在 ObjC 下会桥接为 NSNumber）冒充 manifest_version。
        guard let manifestVersionNumber = manifest["manifest_version"] as? NSNumber,
              CFGetTypeID(manifestVersionNumber) != CFBooleanGetTypeID() else {
            throw WorkspaceError.invalidExtensionManifest
        }
        let manifestVersion = manifestVersionNumber.doubleValue
        guard manifestVersion == 2 || manifestVersion == 3 else {
            throw WorkspaceError.unsupportedExtensionManifestVersion(manifestVersion)
        }

        guard let rawName = manifest["name"] as? String else {
            throw WorkspaceError.invalidExtensionManifest
        }
        let trimmedRawName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRawName.isEmpty else {
            throw WorkspaceError.invalidExtensionManifest
        }

        guard let rawVersion = manifest["version"] as? String else {
            throw WorkspaceError.invalidExtensionManifest
        }
        let version = rawVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !version.isEmpty else {
            throw WorkspaceError.invalidExtensionManifest
        }

        let defaultLocale = manifest["default_locale"] as? String
        let resolvedName = resolveLocalizedMessage(
            trimmedRawName,
            defaultLocale: defaultLocale,
            resourceRoot: resourceRoot
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !resolvedName.isEmpty else {
            throw WorkspaceError.invalidExtensionManifest
        }

        if rejectBuiltInChromiumApps && isUnresolvedMessagePlaceholder(resolvedName) {
            throw WorkspaceError.invalidExtensionManifest
        }

        let resolvedDescription: String
        if let rawDescription = manifest["description"] as? String {
            let trimmedDesc = rawDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedDesc.isEmpty {
                resolvedDescription = ""
            } else {
                let localized = resolveLocalizedMessage(
                    trimmedDesc,
                    defaultLocale: defaultLocale,
                    resourceRoot: resourceRoot
                ).trimmingCharacters(in: .whitespacesAndNewlines)
                resolvedDescription = isUnresolvedMessagePlaceholder(localized) ? "" : localized
            }
        } else {
            resolvedDescription = ""
        }

        return WebExtensionManifest(
            name: resolvedName,
            version: version,
            manifestVersion: manifestVersion,
            description: resolvedDescription,
            requiresNativeHost: declaresNativeMessaging(in: manifest),
            iconURL: resolveBestIconURL(in: manifest, resourceRoot: resourceRoot)
        )
    }

    /// 快速判定目录中是否存在合法的 WebExtension `manifest.json`（MV2 / MV3，非布尔版本且名称与版本有效）。
    public static func isValidManifest(in resourceRoot: URL) -> Bool {
        (try? load(from: resourceRoot, rejectBuiltInChromiumApps: false)) != nil
    }

    /// 读取指定扩展资源目录的 `manifest.json`，安全解析最合适的本地图标文件 URL。
    public static func resolveBestIconURL(in resourceRoot: URL) -> URL? {
        let manifestURL = resourceRoot.appendingPathComponent("manifest.json")
        guard FileSystemSecurity.isWithinCanonicalRoot(manifestURL, root: resourceRoot),
              let rawData = try? Data(contentsOf: manifestURL) else {
            return nil
        }
        let cleaned = strippingUTF8BOM(rawData)
        guard let manifest = (try? JSONSerialization.jsonObject(with: cleaned)) as? [String: Any] else {
            return nil
        }
        return resolveBestIconURL(in: manifest, resourceRoot: resourceRoot)
    }

    /// 去除可选的 UTF-8 BOM，兼容常见的 Windows / Chrome 扩展 JSON 文件。
    public static func strippingUTF8BOM(_ data: Data) -> Data {
        if data.count >= 3,
           data[data.startIndex] == 0xEF,
           data[data.startIndex + 1] == 0xBB,
           data[data.startIndex + 2] == 0xBF {
            return Data(data.dropFirst(3))
        }
        return data
    }

    // MARK: - 内部解析辅助

    /// 从已解析的 manifest 字典中挑选最合适的本地图标，并严格校验文件位于 `resourceRoot` 规范化目录内。
    static func resolveBestIconURL(in manifest: [String: Any], resourceRoot: URL) -> URL? {
        var candidateRelativePaths: [String] = []

        if let icons = manifest["icons"] as? [String: Any] {
            candidateRelativePaths.append(contentsOf: orderedIconPaths(from: icons))
        }

        for actionKey in ["action", "browser_action", "page_action"] {
            guard let action = manifest[actionKey] as? [String: Any],
                  let defaultIcon = action["default_icon"] else {
                continue
            }
            if let path = defaultIcon as? String {
                candidateRelativePaths.append(path)
            } else if let iconDict = defaultIcon as? [String: Any] {
                candidateRelativePaths.append(contentsOf: orderedIconPaths(from: iconDict))
            }
        }

        for rawPath in candidateRelativePaths {
            if let safeURL = validatedIconURL(rawPath, inside: resourceRoot) {
                return safeURL
            }
        }
        return nil
    }

    /// 解析形如 `__MSG_xxx__` 的国际化占位符；对 `_locales`、子目录和 `messages.json` 全程执行符号链接边界校验。
    static func resolveLocalizedMessage(
        _ rawValue: String,
        defaultLocale: String?,
        resourceRoot: URL
    ) -> String {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isUnresolvedMessagePlaceholder(trimmed) else {
            return trimmed
        }

        let keyStart = trimmed.index(trimmed.startIndex, offsetBy: 6)
        let keyEnd = trimmed.index(trimmed.endIndex, offsetBy: -2)
        let messageKey = String(trimmed[keyStart..<keyEnd])
        guard !messageKey.isEmpty else {
            return trimmed
        }

        let fm = FileManager.default
        let localesRoot = resourceRoot.appendingPathComponent("_locales", isDirectory: true)
        var localesIsDir: ObjCBool = false
        guard fm.fileExists(atPath: localesRoot.path, isDirectory: &localesIsDir),
              localesIsDir.boolValue,
              FileSystemSecurity.isWithinCanonicalRoot(localesRoot, root: resourceRoot) else {
            return trimmed
        }

        let candidates = localeCandidates(defaultLocale: defaultLocale)
        let availableDirectories = (try? fm.contentsOfDirectory(
            at: localesRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        )) ?? []

        for locale in candidates {
            // 严禁拼接未经校验的 default_locale 路径，仅允许匹配 _locales 下的合法直接子目录名。
            guard !locale.isEmpty,
                  locale != ".",
                  locale != "..",
                  !locale.contains("/"),
                  !locale.contains("\\"),
                  let localeDir = availableDirectories.first(where: {
                      $0.lastPathComponent.caseInsensitiveCompare(locale) == .orderedSame
                  }),
                  FileSystemSecurity.isWithinCanonicalRoot(localeDir, root: resourceRoot) else {
                continue
            }

            let messagesURL = localeDir.appendingPathComponent("messages.json")
            var messagesIsDir: ObjCBool = false
            guard fm.fileExists(atPath: messagesURL.path, isDirectory: &messagesIsDir),
                  !messagesIsDir.boolValue,
                  FileSystemSecurity.isWithinCanonicalRoot(messagesURL, root: resourceRoot),
                  let message = lookupLocalizedMessage(forKey: messageKey, in: messagesURL) else {
                continue
            }
            let resolved = message.trimmingCharacters(in: .whitespacesAndNewlines)
            if !resolved.isEmpty {
                return resolved
            }
        }

        return trimmed
    }

    /// 检查 manifest 的 `permissions` / `optional_permissions` 是否声明了 `"nativeMessaging"`。
    static func declaresNativeMessaging(in manifest: [String: Any]) -> Bool {
        for key in ["permissions", "optional_permissions"] {
            if let permissions = manifest[key] as? [Any] {
                for entry in permissions {
                    if let name = entry as? String, name == "nativeMessaging" {
                        return true
                    }
                }
            }
        }
        return false
    }

    private static func isUnresolvedMessagePlaceholder(_ value: String) -> Bool {
        value.hasPrefix("__MSG_") && value.hasSuffix("__") && value.count > 8
    }

    private static func localeCandidates(defaultLocale: String?) -> [String] {
        var result: [String] = []
        func appendUnique(_ locale: String) {
            let trimmed = locale.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            if !result.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                result.append(trimmed)
            }
        }

        if let defaultLocale {
            appendUnique(defaultLocale)
            let normalized = defaultLocale.replacingOccurrences(of: "-", with: "_")
            appendUnique(normalized)
            if let base = normalized.split(separator: "_").first, base.count < normalized.count {
                appendUnique(String(base))
            }
        }
        appendUnique("en")
        appendUnique("en_US")
        return result
    }

    private static func lookupLocalizedMessage(forKey key: String, in messagesURL: URL) -> String? {
        guard let rawData = try? Data(contentsOf: messagesURL) else { return nil }
        let cleanedData = strippingUTF8BOM(rawData)
        guard let json = try? JSONSerialization.jsonObject(with: cleanedData) as? [String: Any] else {
            return nil
        }

        if let exact = json[key] as? [String: Any], let message = exact["message"] as? String {
            return message
        }
        for (entryKey, value) in json where entryKey.caseInsensitiveCompare(key) == .orderedSame {
            if let entry = value as? [String: Any], let message = entry["message"] as? String {
                return message
            }
        }
        return nil
    }

    private static func orderedIconPaths(from iconMap: [String: Any]) -> [String] {
        let entries: [(size: Int?, key: String, path: String)] = iconMap.compactMap { key, value in
            guard let path = value as? String else { return nil }
            let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
            return (size: Int(trimmedKey), key: trimmedKey, path: path)
        }

        return entries.sorted { lhs, rhs in
            let leftRank = iconSizeRank(lhs.size)
            let rightRank = iconSizeRank(rhs.size)
            if leftRank != rightRank {
                return leftRank < rightRank
            }
            return lhs.key < rhs.key
        }.map(\.path)
    }

    /// 图标尺寸优先级：最接近 32–64px 槽位（优先 64 / 48 / 32 / 128），其次其余中等尺寸、大图、小图。
    private static func iconSizeRank(_ size: Int?) -> (Int, Int) {
        guard let size, size > 0 else {
            return (5, 0)
        }
        switch size {
        case 64: return (0, 0)
        case 48: return (0, 1)
        case 32: return (0, 2)
        case 128: return (0, 3)
        case 33...63:
            return (1, abs(64 - size))
        case 65...:
            return (2, size)
        default:
            return (3, -size)
        }
    }

    private static func validatedIconURL(_ rawPath: String, inside resourceRoot: URL) -> URL? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("\0"),
              !trimmed.contains("\\") else {
            return nil
        }

        // WebExtension manifest 允许单前导 `/` 表示相对扩展根目录，仍严格限制不得逃逸出根目录。
        let relativePath = trimmed.hasPrefix("/")
            ? String(trimmed.drop(while: { $0 == "/" }))
            : trimmed
        guard !relativePath.isEmpty else { return nil }

        let segments = relativePath.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "/" })
        for segment in segments where segment == ".." {
            return nil
        }

        var candidate = resourceRoot.standardizedFileURL
        for segment in segments where !segment.isEmpty && segment != "." {
            candidate.appendPathComponent(String(segment))
        }
        let standardizedCandidate = candidate.standardizedFileURL

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: standardizedCandidate.path, isDirectory: &isDir),
              !isDir.boolValue,
              FileSystemSecurity.isWithinCanonicalRoot(standardizedCandidate, root: resourceRoot) else {
            return nil
        }
        return standardizedCandidate
    }
}
