import Foundation

/// 本机可发现扩展的来源分类（仅处理 Safari 原生 Web 扩展）。
public enum LocalExtensionSourceKind: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case safari

    var sortOrder: Int { 0 }
}

/// 本机发现到的可导入 Safari 扩展元数据（纯 Foundation 模型，零 AppKit 依赖）。
public struct DiscoveredLocalExtension: Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let version: String
    public let manifestVersion: Double
    public let description: String
    public let source: LocalExtensionSourceKind
    public let sourceDetail: String
    public let resourceURL: URL
    public let displayPath: String
    public let iconURL: URL?
    public let requiresNativeHost: Bool
    /// 逻辑扩展标识（Safari `.appex` 的 `CFBundleIdentifier`）。
    public let logicalID: String?
    /// 多路径聚合去重后合并进来的其余来源说明列表。
    public let additionalSources: [String]

    /// 是否已有 Safarier 内置原生消息宿主兼容（如 Userscripts），无需提示受限。
    public var hasBuiltInNativeHostSupport: Bool {
        requiresNativeHost && UserscriptsNativeHost.isUserscriptsExtensionName(name)
    }

    public init(
        id: String, name: String, version: String, manifestVersion: Double,
        description: String, source: LocalExtensionSourceKind = .safari, sourceDetail: String,
        resourceURL: URL, displayPath: String, iconURL: URL?, requiresNativeHost: Bool,
        logicalID: String? = nil, additionalSources: [String] = []
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.manifestVersion = manifestVersion
        self.description = description
        self.source = source
        self.sourceDetail = sourceDetail
        self.resourceURL = resourceURL
        self.displayPath = displayPath
        self.iconURL = iconURL
        self.requiresNativeHost = requiresNativeHost
        self.logicalID = logicalID
        self.additionalSources = additionalSources
    }
}

/// 本机 Safari 扩展发现报告。
public struct LocalExtensionDiscoveryReport: Equatable, Sendable {
    public let extensions: [DiscoveredLocalExtension]

    public init(extensions: [DiscoveredLocalExtension]) {
        self.extensions = extensions
    }
}

/// 高性能按需本机 Safari 扩展浅层发现器：仅扫描应用程序目录与系统已注册的 Safari Web 扩展，绝不读取外部浏览器用户数据。
public struct LocalExtensionDiscovery: Sendable {
    public static let `default` = LocalExtensionDiscovery()

    public let applicationDirectories: [URL]
    public let homeDirectory: URL
    private let pluginkitOutputProvider: (@Sendable () -> String?)?

    public init(
        applicationDirectories: [URL] = LocalExtensionDiscovery.defaultApplicationDirectories(),
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        pluginkitOutputProvider: (@Sendable () -> String?)? = nil
    ) {
        self.applicationDirectories = applicationDirectories
        self.homeDirectory = homeDirectory
        self.pluginkitOutputProvider = pluginkitOutputProvider
    }

    public static func defaultApplicationDirectories(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        [URL(fileURLWithPath: "/Applications", isDirectory: true), homeDirectory.appendingPathComponent("Applications", isDirectory: true)]
    }

    public func discoverAll() -> [DiscoveredLocalExtension] {
        discoverAllWithReport().extensions
    }

    public func discoverAllWithReport() -> LocalExtensionDiscoveryReport {
        discoverWithReport(sources: [.safari])
    }

    public func discover(sources: Set<LocalExtensionSourceKind>) -> [DiscoveredLocalExtension] {
        discoverWithReport(sources: sources).extensions
    }

    public func discoverWithReport(sources: Set<LocalExtensionSourceKind>) -> LocalExtensionDiscoveryReport {
        guard !Task.isCancelled, sources.contains(.safari) else {
            return LocalExtensionDiscoveryReport(extensions: [])
        }
        let rawItems = discoverSafariExtensions()
        guard !Task.isCancelled else {
            return LocalExtensionDiscoveryReport(extensions: [])
        }
        return LocalExtensionDiscoveryReport(extensions: Self.aggregateAndDeduplicate(rawItems))
    }

    // MARK: - Safari 来源发现

    private func discoverSafariExtensions() -> [DiscoveredLocalExtension] {
        var candidates: [URL] = []
        if let output = pluginkitOutputProvider != nil ? pluginkitOutputProvider?() : Self.defaultPluginkitOutput() {
            candidates.append(contentsOf: Self.parsePluginkitAppexURLs(from: output))
        }
        for appDirectory in applicationDirectories {
            guard !Task.isCancelled else { return [] }
            candidates.append(contentsOf: scanApplicationDirectoryForAppex(appDirectory))
        }

        var seenStandardized: Set<String> = []
        var seenCanonical: Set<String> = []
        var discovered: [DiscoveredLocalExtension] = []
        for rawURL in candidates {
            guard !Task.isCancelled else { return [] }
            let standardized = rawURL.standardizedFileURL
            let canonicalPath = standardized.resolvingSymlinksInPath().standardizedFileURL.path
            guard !seenStandardized.contains(standardized.path), !seenCanonical.contains(canonicalPath),
                  let item = parseSafariAppex(at: standardized) else { continue }
            seenStandardized.insert(standardized.path)
            seenCanonical.insert(canonicalPath)
            discovered.append(item)
        }
        return discovered
    }

    private func scanApplicationDirectoryForAppex(_ directory: URL) -> [URL] {
        guard Self.isDirectory(directory), let topLevel = try? Self.directoryEntries(at: directory) else { return [] }
        return topLevel.filter { $0.pathExtension.lowercased() == "app" }.flatMap { appURL -> [URL] in
            guard !Task.isCancelled else { return [] }
            let pluginsDir = appURL.appendingPathComponent("Contents/PlugIns", isDirectory: true)
            guard Self.isDirectory(pluginsDir), let plugins = try? Self.directoryEntries(at: pluginsDir) else { return [] }
            return plugins.filter {
                $0.pathExtension.lowercased() == "appex" && FileSystemSecurity.isWithinCanonicalRoot($0, root: appURL)
            }.map(\.standardizedFileURL)
        }
    }

    private func parseSafariAppex(at appexURL: URL) -> DiscoveredLocalExtension? {
        guard Self.isDirectory(appexURL) else { return nil }
        let resourcesDir = appexURL.appendingPathComponent("Contents/Resources", isDirectory: true)
        guard FileSystemSecurity.isWithinCanonicalRoot(resourcesDir, root: appexURL),
              let manifest = try? WebExtensionManifest.load(from: resourcesDir, rejectBuiltInChromiumApps: false) else { return nil }
        let standardized = appexURL.standardizedFileURL
        let appName = Self.enclosingAppName(for: standardized)
        let detail = appName.map { "Safari · \($0)" } ?? "Safari (.appex)"
        return makeDiscoveredExtension(
            manifest: manifest,
            source: .safari,
            sourceDetail: detail,
            resourceURL: standardized,
            logicalID: Self.readAppexBundleIdentifier(in: standardized)
        )
    }

    // MARK: - 公开 / 内部辅助

    static func parsePluginkitAppexURLs(from output: String) -> [URL] {
        output.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).compactMap { rawLine in
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { return nil }
            let tabColumns = line.split(separator: "\t", omittingEmptySubsequences: true)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            if let last = tabColumns.last, last.hasPrefix("/"), last.lowercased().hasSuffix(".appex") {
                return URL(fileURLWithPath: last, isDirectory: true).standardizedFileURL
            }
            guard line.lowercased().hasSuffix(".appex") else { return nil }
            if line.hasPrefix("/") { return URL(fileURLWithPath: line, isDirectory: true).standardizedFileURL }
            if let range = line.range(of: " /") {
                return URL(fileURLWithPath: String(line[line.index(after: range.lowerBound)...]), isDirectory: true).standardizedFileURL
            }
            return nil
        }
    }

    /// 复用共享 `SubprocessRunner` 执行 `/usr/bin/pluginkit -m -v -p com.apple.Safari.web-extension`（带超时强杀与环境隔离）。
    public static func defaultPluginkitOutput(timeoutSeconds: TimeInterval = 2.0) -> String? {
        let executablePath = "/usr/bin/pluginkit"
        guard FileManager.default.isExecutableFile(atPath: executablePath),
              let data = try? SubprocessRunner.run(
                  executablePath: executablePath,
                  arguments: ["-m", "-v", "-p", "com.apple.Safari.web-extension"],
                  captureStdout: true,
                  timeoutSeconds: timeoutSeconds
              ) else {
            return nil
        }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }

    public static func resolveBestIconURL(in resourceRoot: URL) -> URL? { WebExtensionManifest.resolveBestIconURL(in: resourceRoot) }
    static func resolveBestIconURL(in manifest: [String: Any], resourceRoot: URL) -> URL? { WebExtensionManifest.resolveBestIconURL(in: manifest, resourceRoot: resourceRoot) }
    static func compareVersionStrings(_ lhs: String, _ rhs: String) -> ComparisonResult { ExtensionVersion.compare(lhs, rhs) }

    static func formatDisplayPath(_ url: URL, homeDirectory: URL) -> String {
        func replaceHome(_ path: String, home: String) -> String? {
            let trimmed = home.count > 1 && home.hasSuffix("/") ? String(home.dropLast()) : home
            guard !trimmed.isEmpty, trimmed != "/" else { return nil }
            return path == trimmed ? "~" : (path.hasPrefix(trimmed + "/") ? "~" + path.dropFirst(trimmed.count) : nil)
        }
        let stdPath = url.standardizedFileURL.path
        return replaceHome(stdPath, home: homeDirectory.standardizedFileURL.path)
            ?? replaceHome(url.resolvingSymlinksInPath().standardizedFileURL.path,
                           home: homeDirectory.resolvingSymlinksInPath().standardizedFileURL.path)
            ?? stdPath
    }

    // MARK: - 逻辑 ID 聚合去重与私有辅助

    private enum LogicalDedupeKey: Hashable {
        case logicalID(String)
        case fallback(normalizedName: String)
    }

    /// 按逻辑 ID（无逻辑 ID 时按规范化名）聚合去重：保留最高版本为主项，其余来源写入 `additionalSources`。
    private static func aggregateAndDeduplicate(_ items: [DiscoveredLocalExtension]) -> [DiscoveredLocalExtension] {
        var seenIDs: Set<String> = []
        let pathUnique = sortDiscoveredExtensions(items).filter { seenIDs.insert($0.id).inserted }

        var groups: [LogicalDedupeKey: [DiscoveredLocalExtension]] = [:]
        for item in pathUnique {
            let trimmedID = item.logicalID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let key: LogicalDedupeKey = !trimmedID.isEmpty
                ? .logicalID(trimmedID.lowercased())
                : .fallback(normalizedName: item.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            groups[key, default: []].append(item)
        }

        let aggregated: [DiscoveredLocalExtension] = groups.values.compactMap { candidates in
            let ranked = candidates.sorted(by: isPreferredPrimaryCandidate)
            guard let primary = ranked.first else { return nil }
            var extraSources: [String] = []
            var seenDetails: Set<String> = [primary.sourceDetail]
            for other in ranked.dropFirst() {
                for detail in [other.sourceDetail] + other.additionalSources where seenDetails.insert(detail).inserted {
                    extraSources.append(detail)
                }
            }
            guard !extraSources.isEmpty else { return primary }
            return DiscoveredLocalExtension(
                id: primary.id, name: primary.name, version: primary.version, manifestVersion: primary.manifestVersion,
                description: primary.description, source: primary.source, sourceDetail: primary.sourceDetail,
                resourceURL: primary.resourceURL, displayPath: primary.displayPath, iconURL: primary.iconURL,
                requiresNativeHost: primary.requiresNativeHost, logicalID: primary.logicalID,
                additionalSources: primary.additionalSources + extraSources
            )
        }
        return sortDiscoveredExtensions(aggregated)
    }

    private static func compareByDetail(_ lhs: DiscoveredLocalExtension, _ rhs: DiscoveredLocalExtension) -> Bool {
        let detailOrder = lhs.sourceDetail.localizedStandardCompare(rhs.sourceDetail)
        return detailOrder != .orderedSame ? detailOrder == .orderedAscending : lhs.id < rhs.id
    }

    private static func isPreferredPrimaryCandidate(_ lhs: DiscoveredLocalExtension, _ rhs: DiscoveredLocalExtension) -> Bool {
        let versionOrder = ExtensionVersion.compare(lhs.version, rhs.version)
        return versionOrder != .orderedSame ? versionOrder == .orderedDescending : compareByDetail(lhs, rhs)
    }

    private static func sortDiscoveredExtensions(_ items: [DiscoveredLocalExtension]) -> [DiscoveredLocalExtension] {
        items.sorted { lhs, rhs in
            let nameOrder = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            return nameOrder != .orderedSame ? nameOrder == .orderedAscending : compareByDetail(lhs, rhs)
        }
    }

    private func makeDiscoveredExtension(
        manifest: WebExtensionManifest, source: LocalExtensionSourceKind,
        sourceDetail: String, resourceURL: URL, logicalID: String?
    ) -> DiscoveredLocalExtension {
        DiscoveredLocalExtension(
            id: resourceURL.path, name: manifest.name, version: manifest.version, manifestVersion: manifest.manifestVersion,
            description: manifest.description, source: source, sourceDetail: sourceDetail, resourceURL: resourceURL,
            displayPath: Self.formatDisplayPath(resourceURL, homeDirectory: homeDirectory), iconURL: manifest.iconURL,
            requiresNativeHost: manifest.requiresNativeHost, logicalID: logicalID
        )
    }

    private static func enclosingAppName(for appexURL: URL) -> String? {
        var cursor = appexURL.deletingLastPathComponent()
        while cursor.path != "/" && !cursor.path.isEmpty {
            if cursor.pathExtension.lowercased() == "app" {
                return cursor.lastPathComponent
            }
            let parent = cursor.deletingLastPathComponent()
            if parent == cursor { break }
            cursor = parent
        }
        return nil
    }

    private static func readAppexBundleIdentifier(in appexURL: URL) -> String? {
        let infoPlistURL = appexURL.appendingPathComponent("Contents/Info.plist")
        guard FileSystemSecurity.isWithinCanonicalRoot(infoPlistURL, root: appexURL),
              let data = try? Data(contentsOf: infoPlistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let bundleID = (plist["CFBundleIdentifier"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !bundleID.isEmpty else { return nil }
        return bundleID
    }

    private static func directoryEntries(at directory: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }
}
