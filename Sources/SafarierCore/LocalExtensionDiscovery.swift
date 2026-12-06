import Foundation

/// 本机可发现扩展的来源浏览器分类。
public enum LocalExtensionSourceKind: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case safari, chrome, edge, arc, brave, vivaldi, opera

    /// 供发现结果稳定排序与同版本择优使用的来源优先级。
    var sortOrder: Int {
        switch self {
        case .safari: return 0
        case .chrome: return 1
        case .edge: return 2
        case .arc: return 3
        case .brave: return 4
        case .vivaldi: return 5
        case .opera: return 6
        }
    }
}

/// Chromium 系浏览器的用户数据目录配置，用于固定浅层路径发现及测试依赖注入。
public struct ChromiumBrowserRoot: Equatable, Sendable {
    public let source: LocalExtensionSourceKind
    public let displayName: String
    public let userDataDirectory: URL

    public init(source: LocalExtensionSourceKind, displayName: String, userDataDirectory: URL) {
        self.source = source; self.displayName = displayName; self.userDataDirectory = userDataDirectory
    }
}

/// 本机发现到的可导入扩展元数据（纯 Foundation 模型，零 AppKit 依赖）。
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
    /// 逻辑扩展标识（Chromium 32 位目录 ID 或 Safari `.appex` 的 `CFBundleIdentifier`）。
    public let logicalID: String?
    /// 多浏览器 / 多 Profile 聚合去重后合并进来的其余来源说明列表。
    public let additionalSources: [String]

    /// 是否已有 Safarier 内置原生消息宿主兼容（如 Userscripts），无需提示受限。
    public var hasBuiltInNativeHostSupport: Bool {
        requiresNativeHost && UserscriptsNativeHost.isUserscriptsExtensionName(name)
    }

    public init(
        id: String, name: String, version: String, manifestVersion: Double,
        description: String, source: LocalExtensionSourceKind, sourceDetail: String,
        resourceURL: URL, displayPath: String, iconURL: URL?, requiresNativeHost: Bool,
        logicalID: String? = nil, additionalSources: [String] = []
    ) {
        self.id = id; self.name = name; self.version = version; self.manifestVersion = manifestVersion
        self.description = description; self.source = source; self.sourceDetail = sourceDetail
        self.resourceURL = resourceURL; self.displayPath = displayPath; self.iconURL = iconURL
        self.requiresNativeHost = requiresNativeHost; self.logicalID = logicalID
        self.additionalSources = additionalSources
    }
}

/// 本机存在但因 macOS 隐私保护（TCC）无法直接自动读取的浏览器目录信息。
public struct RestrictedLocalExtensionSource: Equatable, Identifiable, Sendable {
    public var id: String { directoryURL.path }
    public let source: LocalExtensionSourceKind
    public let displayName: String
    public let directoryURL: URL

    public init(source: LocalExtensionSourceKind, displayName: String, directoryURL: URL) {
        self.source = source; self.displayName = displayName; self.directoryURL = directoryURL
    }
}

/// 本机扩展发现报告：除可导入扩展外，还记录因系统隐私保护未能自动读取的浏览器目录。
public struct LocalExtensionDiscoveryReport: Equatable, Sendable {
    public let extensions: [DiscoveredLocalExtension]
    public let restrictedSources: [RestrictedLocalExtensionSource]

    public init(extensions: [DiscoveredLocalExtension], restrictedSources: [RestrictedLocalExtensionSource] = []) {
        self.extensions = extensions; self.restrictedSources = restrictedSources
    }
}

/// 高性能按需本机扩展浅层发现器：仅扫描固定应用目录与标准浏览器扩展目录，绝不读取 Cookie/历史/凭据。
public struct LocalExtensionDiscovery: Sendable {
    public static let `default` = LocalExtensionDiscovery()

    /// 常见 Chromium 浏览器内部系统组件 ID，不作为用户可导入扩展展示。
    private static let builtInChromiumComponentIDs: Set<String> = [
        "nmmhkkegccagdldgiimedpiccmgmieda", "pkedcjkdefgpdelpbcmbmeomcjbeemfm",
        "mfehgcgbbipciphmccgaenjidiccnmng", "pjkljhegncpnkpknbcohdijeoejaedia",
        "aapocclcgogkmnckokdopfmhonfmgoek", "felcaaldnbdncclmgdcncolpebgiejap",
        "aohghmighlieiainnegkcijnfilokake", "blpcfgokakmgnkcojhhkbfbldkacnbeo",
    ]

    public let applicationDirectories: [URL]
    public let chromiumRoots: [ChromiumBrowserRoot]
    public let homeDirectory: URL
    private let pluginkitOutputProvider: (@Sendable () -> String?)?

    public init(
        applicationDirectories: [URL] = LocalExtensionDiscovery.defaultApplicationDirectories(),
        chromiumRoots: [ChromiumBrowserRoot] = LocalExtensionDiscovery.defaultChromiumRoots(),
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        pluginkitOutputProvider: (@Sendable () -> String?)? = nil
    ) {
        self.applicationDirectories = applicationDirectories; self.chromiumRoots = chromiumRoots
        self.homeDirectory = homeDirectory; self.pluginkitOutputProvider = pluginkitOutputProvider
    }

    public static func defaultApplicationDirectories(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        [URL(fileURLWithPath: "/Applications", isDirectory: true), homeDirectory.appendingPathComponent("Applications", isDirectory: true)]
    }

    public static func defaultChromiumRoots(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> [ChromiumBrowserRoot] {
        let appSupport = homeDirectory.appendingPathComponent("Library/Application Support", isDirectory: true)
        return [
            ChromiumBrowserRoot(source: .chrome, displayName: "Google Chrome", userDataDirectory: appSupport.appendingPathComponent("Google/Chrome", isDirectory: true)),
            ChromiumBrowserRoot(source: .chrome, displayName: "Google Chrome Beta", userDataDirectory: appSupport.appendingPathComponent("Google/Chrome Beta", isDirectory: true)),
            ChromiumBrowserRoot(source: .chrome, displayName: "Google Chrome Canary", userDataDirectory: appSupport.appendingPathComponent("Google/Chrome Canary", isDirectory: true)),
            ChromiumBrowserRoot(source: .edge, displayName: "Microsoft Edge", userDataDirectory: appSupport.appendingPathComponent("Microsoft Edge", isDirectory: true)),
            ChromiumBrowserRoot(source: .arc, displayName: "Arc", userDataDirectory: appSupport.appendingPathComponent("Arc/User Data", isDirectory: true)),
            ChromiumBrowserRoot(source: .brave, displayName: "Brave", userDataDirectory: appSupport.appendingPathComponent("BraveSoftware/Brave-Browser", isDirectory: true)),
            ChromiumBrowserRoot(source: .vivaldi, displayName: "Vivaldi", userDataDirectory: appSupport.appendingPathComponent("Vivaldi", isDirectory: true)),
            ChromiumBrowserRoot(source: .opera, displayName: "Opera", userDataDirectory: appSupport.appendingPathComponent("com.operasoftware.Opera", isDirectory: true)),
        ]
    }

    public func discoverAll() -> [DiscoveredLocalExtension] { discoverAllWithReport().extensions }
    public func discoverAllWithReport(additionalDirectories: [URL] = []) -> LocalExtensionDiscoveryReport {
        discoverWithReport(sources: Set(LocalExtensionSourceKind.allCases), additionalDirectories: additionalDirectories)
    }
    public func discover(sources: Set<LocalExtensionSourceKind>) -> [DiscoveredLocalExtension] {
        discoverWithReport(sources: sources).extensions
    }

    public func discoverWithReport(
        sources: Set<LocalExtensionSourceKind>,
        additionalDirectories: [URL] = []
    ) -> LocalExtensionDiscoveryReport {
        guard !Task.isCancelled else { return LocalExtensionDiscoveryReport(extensions: []) }
        var rawItems: [DiscoveredLocalExtension] = sources.contains(.safari) ? discoverSafariExtensions() : []
        guard !Task.isCancelled else { return LocalExtensionDiscoveryReport(extensions: []) }

        let chromiumSources = sources.subtracting([.safari])
        var restricted: [RestrictedLocalExtensionSource] = []
        if !chromiumSources.isEmpty {
            let outcome = discoverChromiumExtensions(matching: chromiumSources, additionalDirectories: additionalDirectories)
            rawItems.append(contentsOf: outcome.extensions)
            restricted = outcome.restrictedSources
        }
        guard !Task.isCancelled else { return LocalExtensionDiscoveryReport(extensions: []) }

        let discoveredSources = Set(rawItems.map(\.source))
        return LocalExtensionDiscoveryReport(
            extensions: Self.aggregateAndDeduplicate(rawItems),
            restrictedSources: restricted.filter { !discoveredSources.contains($0.source) }
        )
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
            seenStandardized.insert(standardized.path); seenCanonical.insert(canonicalPath); discovered.append(item)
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
        return makeDiscoveredExtension(manifest: manifest, source: .safari, sourceDetail: "Safari (.appex)",
                                       resourceURL: standardized, logicalID: Self.readAppexBundleIdentifier(in: standardized))
    }

    // MARK: - Chromium 系来源发现

    private func discoverChromiumExtensions(
        matching sources: Set<LocalExtensionSourceKind>,
        additionalDirectories: [URL] = []
    ) -> LocalExtensionDiscoveryReport {
        var seenPaths: Set<String> = []
        var discovered: [DiscoveredLocalExtension] = []
        var restricted: [RestrictedLocalExtensionSource] = []

        for root in chromiumRoots where sources.contains(root.source) {
            guard !Task.isCancelled else { return LocalExtensionDiscoveryReport(extensions: []) }
            guard Self.isDirectory(root.userDataDirectory) else { continue }

            let profileEntries: [URL]
            do {
                profileEntries = try Self.directoryEntries(at: root.userDataDirectory)
            } catch {
                if FileSystemSecurity.isPermissionDeniedError(error) {
                    restricted.append(RestrictedLocalExtensionSource(source: root.source, displayName: root.displayName, directoryURL: root.userDataDirectory))
                }
                continue
            }

            var sawDenied = false
            // 兼容 Opera 等将 Extensions 目录直接置于用户数据根目录下的布局。
            let directExtensionsDir = root.userDataDirectory.appendingPathComponent("Extensions", isDirectory: true)
            if Self.isDirectory(directExtensionsDir),
               FileSystemSecurity.isWithinCanonicalRoot(directExtensionsDir, root: root.userDataDirectory) {
                let directOutcome = scanChromiumExtensionsDirectory(
                    directExtensionsDir,
                    source: root.source,
                    sourceDetail: root.displayName,
                    seenPaths: &seenPaths,
                    boundaryRoot: root.userDataDirectory
                )
                discovered.append(contentsOf: directOutcome.items)
                if directOutcome.permissionDenied { sawDenied = true }
            }

            for profileDir in Self.sortedChromiumProfileDirectories(in: profileEntries, root: root.userDataDirectory) {
                guard !Task.isCancelled else { return LocalExtensionDiscoveryReport(extensions: []) }
                let outcome = scanChromiumExtensionsDirectory(
                    profileDir.appendingPathComponent("Extensions", isDirectory: true),
                    source: root.source, sourceDetail: "\(root.displayName) · \(profileDir.lastPathComponent)", seenPaths: &seenPaths
                )
                discovered.append(contentsOf: outcome.items)
                if outcome.permissionDenied { sawDenied = true }
            }
            if sawDenied && discovered.allSatisfy({ $0.source != root.source }) {
                restricted.append(RestrictedLocalExtensionSource(source: root.source, displayName: root.displayName, directoryURL: root.userDataDirectory))
            }
        }

        var authorizedReadable: Set<LocalExtensionSourceKind> = []
        for rawDir in additionalDirectories {
            guard !Task.isCancelled else { return LocalExtensionDiscoveryReport(extensions: []) }
            let dir = rawDir.standardizedFileURL
            let inferred = inferChromiumSource(for: dir)
            guard sources.contains(inferred.source), Self.isDirectory(dir) else { continue }
            if (try? Self.directoryEntries(at: dir)) != nil { authorizedReadable.insert(inferred.source) }
            discovered.append(contentsOf: scanAuthorizedChromiumDirectory(dir, source: inferred.source, displayName: inferred.displayName, seenPaths: &seenPaths))
        }
        return LocalExtensionDiscoveryReport(
            extensions: discovered,
            restrictedSources: restricted.filter { !authorizedReadable.contains($0.source) }
        )
    }

    private func scanAuthorizedChromiumDirectory(
        _ directory: URL, source: LocalExtensionSourceKind, displayName: String, seenPaths: inout Set<String>
    ) -> [DiscoveredLocalExtension] {
        guard Self.isDirectory(directory) else { return [] }

        // A：直接选中含 manifest.json 的扩展目录
        if let manifest = try? WebExtensionManifest.load(from: directory, rejectBuiltInChromiumApps: true) {
            let key = directory.resolvingSymlinksInPath().standardizedFileURL.path
            guard seenPaths.insert(key).inserted else { return [] }
            let parentID = Self.normalizedChromiumLogicalID(directory.deletingLastPathComponent().lastPathComponent)
            return [makeDiscoveredExtension(manifest: manifest, source: source, sourceDetail: displayName, resourceURL: directory, logicalID: parentID)]
        }

        // B：直接选中 Extensions 目录
        if directory.lastPathComponent.caseInsensitiveCompare("Extensions") == .orderedSame {
            let profileName = directory.deletingLastPathComponent().lastPathComponent
            return scanChromiumExtensionsDirectory(directory, source: source, sourceDetail: "\(displayName) · \(profileName)", seenPaths: &seenPaths, boundaryRoot: directory).items
        }

        // C：直接选中 Profile 目录（含 Extensions 子目录）
        let directExtDir = directory.appendingPathComponent("Extensions", isDirectory: true)
        if Self.isDirectory(directExtDir), FileSystemSecurity.isWithinCanonicalRoot(directExtDir, root: directory) {
            return scanChromiumExtensionsDirectory(directExtDir, source: source, sourceDetail: "\(displayName) · \(directory.lastPathComponent)", seenPaths: &seenPaths, boundaryRoot: directory).items
        }

        // D：选中浏览器用户数据根目录（与默认扫描统一使用 Default 优先的 Profile 排序）
        guard let entries = try? Self.directoryEntries(at: directory) else { return [] }
        return Self.sortedChromiumProfileDirectories(in: entries, root: directory).flatMap { profileDir -> [DiscoveredLocalExtension] in
            let extDir = profileDir.appendingPathComponent("Extensions", isDirectory: true)
            guard FileSystemSecurity.isWithinCanonicalRoot(extDir, root: directory) else { return [] }
            return scanChromiumExtensionsDirectory(extDir, source: source, sourceDetail: "\(displayName) · \(profileDir.lastPathComponent)", seenPaths: &seenPaths, boundaryRoot: directory).items
        }
    }

    private func scanChromiumExtensionsDirectory(
        _ extensionsDir: URL, source: LocalExtensionSourceKind, sourceDetail: String,
        seenPaths: inout Set<String>, boundaryRoot: URL? = nil
    ) -> (items: [DiscoveredLocalExtension], permissionDenied: Bool) {
        let effectiveRoot = boundaryRoot ?? extensionsDir
        guard Self.isDirectory(extensionsDir), FileSystemSecurity.isWithinCanonicalRoot(extensionsDir, root: effectiveRoot) else { return ([], false) }

        let extensionIDDirs: [URL]
        do {
            extensionIDDirs = try Self.directoryEntries(at: extensionsDir)
        } catch {
            return ([], FileSystemSecurity.isPermissionDeniedError(error))
        }

        var items: [DiscoveredLocalExtension] = []
        for extIDDir in extensionIDDirs {
            guard !Task.isCancelled else { return (items, false) }
            guard Self.isDirectory(extIDDir), FileSystemSecurity.isWithinCanonicalRoot(extIDDir, root: effectiveRoot) else { continue }
            let extensionID = extIDDir.lastPathComponent
            guard extensionID.caseInsensitiveCompare("Temp") != .orderedSame,
                  !Self.builtInChromiumComponentIDs.contains(extensionID.lowercased()) else { continue }

            // 按版本号从高到低依次尝试：若最高版本目录损坏或缺少合法 manifest，则自动回退到次高有效版本目录。
            for versionDir in Self.sortedVersionDirectoriesDescending(in: extIDDir) {
                guard FileSystemSecurity.isWithinCanonicalRoot(versionDir, root: effectiveRoot) else { continue }
                let standardized = versionDir.standardizedFileURL
                let dedupeKey = standardized.resolvingSymlinksInPath().standardizedFileURL.path
                guard !seenPaths.contains(dedupeKey) else { break }
                guard let manifest = try? WebExtensionManifest.load(from: standardized, rejectBuiltInChromiumApps: true) else { continue }
                seenPaths.insert(dedupeKey)
                items.append(makeDiscoveredExtension(
                    manifest: manifest, source: source, sourceDetail: sourceDetail,
                    resourceURL: standardized, logicalID: Self.normalizedChromiumLogicalID(extensionID)
                ))
                break
            }
        }
        return (items, false)
    }

    // MARK: - 公开 / 内部辅助与兼容转发

    static func parsePluginkitAppexURLs(from output: String) -> [URL] {
        output.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).compactMap { rawLine in
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { return nil }
            let tabColumns = line.split(separator: "\t", omittingEmptySubsequences: true).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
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

    static func sortedVersionDirectoriesDescending(in extensionDirectory: URL) -> [URL] {
        guard let entries = try? directoryEntries(at: extensionDirectory) else { return [] }
        return entries.filter(isDirectory).sorted { lhs, rhs in
            let order = ExtensionVersion.compare(lhs.lastPathComponent, rhs.lastPathComponent)
            if order != .orderedSame {
                return order == .orderedDescending
            }
            return lhs.lastPathComponent > rhs.lastPathComponent
        }
    }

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
        case fallback(source: LocalExtensionSourceKind, normalizedName: String)
    }

    /// 按逻辑 ID（无逻辑 ID 时按同源规范化名）聚合去重：保留最高版本为主项，同版本按来源优先级择优，其余来源写入 `additionalSources`。
    private static func aggregateAndDeduplicate(_ items: [DiscoveredLocalExtension]) -> [DiscoveredLocalExtension] {
        var seenIDs: Set<String> = []
        let pathUnique = sortDiscoveredExtensions(items).filter { seenIDs.insert($0.id).inserted }

        var groups: [LogicalDedupeKey: [DiscoveredLocalExtension]] = [:]
        for item in pathUnique {
            let trimmedID = item.logicalID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let key: LogicalDedupeKey = !trimmedID.isEmpty
                ? .logicalID(trimmedID.lowercased())
                : .fallback(source: item.source, normalizedName: item.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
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

    private static func compareBySourceAndDetail(_ lhs: DiscoveredLocalExtension, _ rhs: DiscoveredLocalExtension) -> Bool {
        if lhs.source.sortOrder != rhs.source.sortOrder { return lhs.source.sortOrder < rhs.source.sortOrder }
        let detailOrder = lhs.sourceDetail.localizedStandardCompare(rhs.sourceDetail)
        return detailOrder != .orderedSame ? detailOrder == .orderedAscending : lhs.id < rhs.id
    }

    private static func isPreferredPrimaryCandidate(_ lhs: DiscoveredLocalExtension, _ rhs: DiscoveredLocalExtension) -> Bool {
        let versionOrder = ExtensionVersion.compare(lhs.version, rhs.version)
        return versionOrder != .orderedSame ? versionOrder == .orderedDescending : compareBySourceAndDetail(lhs, rhs)
    }

    private static func sortDiscoveredExtensions(_ items: [DiscoveredLocalExtension]) -> [DiscoveredLocalExtension] {
        items.sorted { lhs, rhs in
            if lhs.source.sortOrder != rhs.source.sortOrder { return lhs.source.sortOrder < rhs.source.sortOrder }
            let nameOrder = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            return nameOrder != .orderedSame ? nameOrder == .orderedAscending : compareBySourceAndDetail(lhs, rhs)
        }
    }

    private static func sortedChromiumProfileDirectories(in entries: [URL], root: URL? = nil) -> [URL] {
        entries.filter { url in
            guard isDirectory(url) else { return false }
            if let root, !FileSystemSecurity.isWithinCanonicalRoot(url, root: root) {
                return false
            }
            let name = url.lastPathComponent
            if name == "Default" || name.hasPrefix("Profile ") {
                return true
            }
            if name.caseInsensitiveCompare("Extensions") == .orderedSame {
                return false
            }
            // 支持自定义名称的 Chromium Profile 目录（必须包含合法的 Extensions 子目录）。
            let extensionsChild = url.appendingPathComponent("Extensions", isDirectory: true)
            guard isDirectory(extensionsChild) else { return false }
            return root.map { FileSystemSecurity.isWithinCanonicalRoot(extensionsChild, root: $0) } ?? true
        }.sorted { lhs, rhs in
            let l = lhs.lastPathComponent, r = rhs.lastPathComponent
            if l == "Default" && r != "Default" { return true }
            if r == "Default" && l != "Default" { return false }
            return l.localizedStandardCompare(r) == .orderedAscending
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

    private static func normalizedChromiumLogicalID(_ directoryName: String) -> String? {
        let lowered = directoryName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard lowered.count == 32,
              lowered.unicodeScalars.allSatisfy({ ($0 >= "a" && $0 <= "z") || ($0 >= "0" && $0 <= "9") }) else { return nil }
        return lowered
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

    /// 依据浏览器数据相对路径推断 Chromium 来源：先剥离用户主目录（及 `/Users/<username>` 前缀），
    /// 防止用户名恰好包含 `arc` / `edge` / `brave` 等词导致来源误判。
    internal func inferChromiumSource(for url: URL) -> (source: LocalExtensionSourceKind, displayName: String) {
        let components = browserRelativePathComponents(for: url)
        let componentSet = Set(components)

        // 1. 优先识别带厂商/完整目录特征的路径。
        if componentSet.contains("microsoft edge") { return (.edge, "Microsoft Edge") }
        if componentSet.contains("brave-browser") || componentSet.contains("bravesoftware") { return (.brave, "Brave") }
        if componentSet.contains("vivaldi") { return (.vivaldi, "Vivaldi") }
        if componentSet.contains("com.operasoftware.opera") || componentSet.contains("opera") { return (.opera, "Opera") }
        if componentSet.contains("chrome canary") { return (.chrome, "Google Chrome Canary") }
        if componentSet.contains("chrome beta") { return (.chrome, "Google Chrome Beta") }
        if componentSet.contains("google") || componentSet.contains("chrome") { return (.chrome, "Google Chrome") }

        // 2. 再识别较短目录名（此时已剥离用户主目录段，避免用户名误触发）。
        if componentSet.contains("arc") { return (.arc, "Arc") }
        if componentSet.contains("edge") { return (.edge, "Microsoft Edge") }
        if componentSet.contains("brave") { return (.brave, "Brave") }
        return (.chrome, "Google Chrome")
    }

    private func browserRelativePathComponents(for url: URL) -> [String] {
        let stdPath = url.standardizedFileURL.path
        let homePath = homeDirectory.standardizedFileURL.path
        let trimmedHome = homePath.count > 1 && homePath.hasSuffix("/") ? String(homePath.dropLast()) : homePath

        let relativePath: String
        if !trimmedHome.isEmpty, trimmedHome != "/", stdPath.hasPrefix(trimmedHome + "/") {
            relativePath = String(stdPath.dropFirst(trimmedHome.count + 1))
        } else {
            let resolvedPath = url.resolvingSymlinksInPath().standardizedFileURL.path
            let resolvedHome = homeDirectory.resolvingSymlinksInPath().standardizedFileURL.path
            let trimmedResolvedHome = resolvedHome.count > 1 && resolvedHome.hasSuffix("/") ? String(resolvedHome.dropLast()) : resolvedHome
            if !trimmedResolvedHome.isEmpty, trimmedResolvedHome != "/", resolvedPath.hasPrefix(trimmedResolvedHome + "/") {
                relativePath = String(resolvedPath.dropFirst(trimmedResolvedHome.count + 1))
            } else {
                relativePath = stdPath
            }
        }

        var parts = relativePath
            .split(separator: "/", omittingEmptySubsequences: true)
            .map { $0.lowercased() }

        // 若路径仍含 /Users/<username>/...（例如外部挂载卷或其他家目录），剥离前两段避免将用户名误判为浏览器名。
        if parts.count >= 2 && parts[0] == "users" {
            parts.removeFirst(2)
        }
        return parts
    }

    private static func directoryEntries(at directory: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false; return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }
}
