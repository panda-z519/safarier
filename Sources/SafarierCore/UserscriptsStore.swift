import CryptoKit
import Darwin
import Foundation

/// Userscripts 存储层安全限流错误。
internal enum UserscriptsStoreError: Error, LocalizedError, Equatable {
    case scriptSizeLimitExceeded(actualBytes: Int, limitBytes: Int)
    case dependencySizeLimitExceeded(actualBytes: Int, limitBytes: Int)
    case scriptCountLimitExceeded(actualCount: Int, limitCount: Int)
    case totalScriptsSizeLimitExceeded(actualBytes: Int, limitBytes: Int)

    var errorDescription: String? {
        switch self {
        case let .scriptSizeLimitExceeded(actualBytes, limitBytes):
            return "Userscript size (\(actualBytes) bytes) exceeds the limit (\(limitBytes) bytes)"
        case let .dependencySizeLimitExceeded(actualBytes, limitBytes):
            return "Dependency size (\(actualBytes) bytes) exceeds the limit (\(limitBytes) bytes)"
        case let .scriptCountLimitExceeded(actualCount, limitCount):
            return "Userscript count (\(actualCount)) exceeds the limit (\(limitCount))"
        case let .totalScriptsSizeLimitExceeded(actualBytes, limitBytes):
            return "Total userscripts directory size (\(actualBytes) bytes) exceeds the limit (\(limitBytes) bytes)"
        }
    }
}

/// Userscripts 存储与缓存层：管理配置原子持久化、只读目录探测、mtime 脚本列表缓存、安全写删与远程 `@require` 本地缓存。
/// 配置值类型与状态机见同模块 `UserscriptsSettings.swift`。
internal final class UserscriptsStore: @unchecked Sendable {
    private struct FileFingerprint: Equatable { let filename: String; let modificationDate: Date?; let fileSize: Int? }
    private struct ScriptsCacheEntry {
        let canonicalDirectoryPath: String
        let directoryModDate: Date?
        let fingerprints: [FileFingerprint]
        let parsedByFilename: [String: (fingerprint: FileFingerprint, script: ParsedUserscriptFile)]
        let scripts: [ParsedUserscriptFile]
    }

    let workspaceRoot, settingsURL, lockURL, defaultScriptsDirectory, requireCacheDirectory, homeDirectory: URL
    let fileManager: FileManager
    var maxScriptBytes: Int { didSet { scriptsCache = nil } }
    var maxDependencyBytes: Int
    var maxRequireCacheEntryBytes: Int
    var maxRequireCacheTotalBytes: Int
    var maxScriptCount: Int { didSet { scriptsCache = nil } }
    var maxTotalScriptsBytes: Int { didSet { scriptsCache = nil } }

    private struct NativeStateCacheEntry {
        let sourcePath: String
        let modificationDate: Date?
        let fileSize: Int?
        let state: NativeSafariUserscriptsState
    }

    private let fileLock: AdvisoryFileLock
    private var scriptsCache: ScriptsCacheEntry?
    private var nativeStateCache: NativeStateCacheEntry?
    private var lastKnownGoodSettings: UserscriptsHostSettings?
    private(set) var scriptsCacheHitCount: Int = 0

    init(
        workspaceRoot: URL,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileManager: FileManager = .default,
        maxScriptBytes: Int = 5 * 1024 * 1024,
        maxDependencyBytes: Int = 2 * 1024 * 1024,
        maxRequireCacheEntryBytes: Int = 2 * 1024 * 1024,
        maxRequireCacheTotalBytes: Int = 20 * 1024 * 1024,
        maxScriptCount: Int = 500,
        maxTotalScriptsBytes: Int = 100 * 1024 * 1024
    ) {
        self.workspaceRoot = workspaceRoot
        self.settingsURL = workspaceRoot.appendingPathComponent("userscripts-host.json", isDirectory: false)
        self.lockURL = workspaceRoot.appendingPathComponent("userscripts.lock", isDirectory: false)
        self.defaultScriptsDirectory = workspaceRoot.appendingPathComponent("userscripts", isDirectory: true)
        self.requireCacheDirectory = workspaceRoot.appendingPathComponent("userscripts-require-cache", isDirectory: true)
        self.homeDirectory = homeDirectory
        self.fileManager = fileManager
        self.fileLock = AdvisoryFileLock(lockURL: self.lockURL, fileManager: fileManager)
        self.maxScriptBytes = max(1, maxScriptBytes)
        self.maxDependencyBytes = max(1, maxDependencyBytes)
        self.maxRequireCacheEntryBytes = max(1, maxRequireCacheEntryBytes)
        self.maxRequireCacheTotalBytes = max(1, maxRequireCacheTotalBytes)
        self.maxScriptCount = max(1, maxScriptCount)
        self.maxTotalScriptsBytes = max(1, maxTotalScriptsBytes)
    }

    /// 进程内互斥与跨进程独占 `flock`（`userscripts.lock`，权限 `0600`）双层保护；加锁失败显式抛错，严禁无锁放行。
    func withLock<T>(_ body: () throws -> T) throws -> T {
        try fileLock.withLock(exclusive: true, createIfMissing: true, body)
    }

    /// 纯只读共享锁：在已有 `userscripts.lock` 时获取共享文件锁，锁文件尚不存在时绝不创建目录或锁文件。
    func withReadOnlyLock<T>(_ body: () throws -> T) throws -> T {
        try fileLock.withLock(exclusive: false, createIfMissing: false, body)
    }

    /// 解码 UTF-8 脚本或依赖文本，自动剥离可选 UTF-8 BOM。
    static func decodeUTF8StrippingBOM(_ data: Data) -> String? {
        let cleaned = WebExtensionManifest.strippingUTF8BOM(data)
        return String(data: cleaned, encoding: .utf8)
    }

    // MARK: - 配置读写（区分不存在与读取/解码异常，绝不以空默认覆盖损坏配置）

    func loadSettingsBestEffort() -> UserscriptsHostSettings {
        (try? withReadOnlyLock {
            do {
                return try loadSettingsStrictUnlocked()
            } catch {
                return lastKnownGoodSettings ?? UserscriptsHostSettings()
            }
        }) ?? UserscriptsHostSettings()
    }

    func loadSettingsStrictUnlocked() throws -> UserscriptsHostSettings {
        do {
            let decoded = try JSONDecoder().decode(UserscriptsHostSettings.self, from: try Data(contentsOf: settingsURL))
            lastKnownGoodSettings = decoded
            return decoded
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return UserscriptsHostSettings()
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            return UserscriptsHostSettings()
        }
    }

    func saveSettingsUnlocked(_ settings: UserscriptsHostSettings) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileSystemSecurity.writePrivateAtomically(try encoder.encode(settings), to: settingsURL, fileManager: fileManager)
        lastKnownGoodSettings = settings
    }

    @discardableResult
    func mutateSettings(_ transform: (inout UserscriptsHostSettings) throws -> Void) throws -> UserscriptsHostSettings {
        try withLock {
            var settings = try loadSettingsStrictUnlocked()
            try transform(&settings)
            try saveSettingsUnlocked(settings)
            return settings
        }
    }

    /// 脚本重命名或删除时，同步更新全局禁用列表与全部单环境配置中的脚本文件名引用。
    func updateScriptFilenameReferencesUnlocked(removing oldName: String, replacingWith newName: String? = nil) {
        guard var settings = try? loadSettingsStrictUnlocked() else { return }
        var changed = false

        if let policy = settings.globalScriptPolicies.removeValue(forKey: oldName) {
            if let newName {
                settings.globalScriptPolicies[newName] = policy
            }
            changed = true
        }
        var disabled = Set(settings.disabledFilenames)
        if disabled.remove(oldName) != nil {
            if let newName { disabled.insert(newName) }
            settings.disabledFilenames = disabled.sorted()
            changed = true
        }

        for (pid, var config) in settings.profileConfigs {
            var configChanged = false
            var profEnabled = Set(config.enabledFilenames)
            if profEnabled.remove(oldName) != nil {
                if let newName { profEnabled.insert(newName) }
                config.enabledFilenames = profEnabled.sorted()
                configChanged = true
            }
            var profDisabled = Set(config.disabledFilenames)
            if profDisabled.remove(oldName) != nil {
                if let newName { profDisabled.insert(newName) }
                config.disabledFilenames = profDisabled.sorted()
                configChanged = true
            }
            if configChanged {
                settings.profileConfigs[pid] = config
                changed = true
            }
        }

        if changed {
            try? saveSettingsUnlocked(settings)
        }
    }

    /// 重装脚本时仅清理全局禁用策略中的旧记录，不触碰任何白名单模式环境的启用集合。
    func clearGlobalDisabledFilenameUnlocked(_ filename: String) {
        guard var settings = try? loadSettingsStrictUnlocked() else { return }
        guard settings.globalPolicy(for: filename) == .forceDisabled else { return }
        settings.globalScriptPolicies.removeValue(forKey: filename)
        settings.disabledFilenames = settings.disabledFilenames.filter { $0 != filename }
        try? saveSettingsUnlocked(settings)
    }

    // MARK: - 目录解析与纯只读状态查询

    func currentScriptsDirectory() throws -> URL {
        try withLock { try currentScriptsDirectoryUnlocked() }
    }

    /// 明确初始化/加载时在锁内解析目录：按需自动挂接原生可读脚本目录或创建 `0700` 默认目录。
    func currentScriptsDirectoryUnlocked() throws -> URL {
        try resolveScriptsDirectoryUnlocked(allowSideEffects: true)
    }

    /// 纯只读查询目录状态：严禁创建目录或改写 `userscripts-host.json`，并明确区分「目录为空」与「受系统隐私保护拒绝读取」。
    func directoryStatus() -> UserscriptsDirectoryStatus {
        let fallback = UserscriptsDirectoryStatus(
            directoryURL: defaultScriptsDirectory,
            scriptCount: 0,
            isCustomDirectory: false,
            isDirectoryAccessDenied: false,
            detectedRestrictedNativeContainer: false,
            suggestedNativeContainerURL: nil,
            nativeAppURL: detectInstalledNativeUserscriptsApp()
        )
        return (try? withReadOnlyLock {
            let currentDir = (try? resolveScriptsDirectoryUnlocked(allowSideEffects: false)) ?? defaultScriptsDirectory
            let isCustom = currentDir.resolvingSymlinksInPath().standardizedFileURL.path
                != defaultScriptsDirectory.resolvingSymlinksInPath().standardizedFileURL.path
            let (scriptCount, accessDenied) = inspectScriptsDirectoryLightly(in: currentDir)
            let nativeProbe: (Bool, URL?) = {
                if accessDenied {
                    return (true, currentDir)
                }
                if isCustom || scriptCount > 0 {
                    return (false, nil)
                }
                return probeNativeContainerAccess()
            }()
            return UserscriptsDirectoryStatus(
                directoryURL: currentDir,
                scriptCount: scriptCount,
                isCustomDirectory: isCustom,
                isDirectoryAccessDenied: accessDenied,
                detectedRestrictedNativeContainer: nativeProbe.0,
                suggestedNativeContainerURL: nativeProbe.1,
                nativeAppURL: detectInstalledNativeUserscriptsApp()
            )
        }) ?? fallback
    }

    private func resolveScriptsDirectoryUnlocked(allowSideEffects: Bool) throws -> URL {
        var settings = allowSideEffects
            ? try loadSettingsStrictUnlocked()
            : ((try? loadSettingsStrictUnlocked()) ?? lastKnownGoodSettings ?? UserscriptsHostSettings())
        if let customPath = settings.saveLocationPath?.trimmingCharacters(in: .whitespacesAndNewlines), !customPath.isEmpty {
            let customURL = URL(fileURLWithPath: customPath, isDirectory: true)
            var isDir: ObjCBool = false
            if fileManager.fileExists(atPath: customURL.path, isDirectory: &isDir), isDir.boolValue { return customURL }
            var st = stat()
            if stat(customURL.path, &st) != 0 && (errno == EPERM || errno == EACCES) {
                if allowSideEffects { throw CocoaError(.fileReadNoPermission) }
                return customURL
            }
            if allowSideEffects { throw CocoaError(.fileReadNoSuchFile) }
            return defaultScriptsDirectory
        }
        if countScriptsLightly(in: defaultScriptsDirectory) == 0,
           let detected = detectReadableNativeScriptsDirectoryUnlocked() {
            if allowSideEffects { settings.saveLocationPath = detected.path; try? saveSettingsUnlocked(settings) }
            return detected
        }
        if allowSideEffects { try FileSystemSecurity.ensurePrivateDirectory(defaultScriptsDirectory, fileManager: fileManager) }
        return defaultScriptsDirectory
    }

    func setSaveLocation(_ directoryURL: URL) throws {
        var isDir: ObjCBool = false
        var standardized = directoryURL.standardizedFileURL
        guard fileManager.fileExists(atPath: standardized.path, isDirectory: &isDir), isDir.boolValue else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        // 原版 Userscripts 容器常把 manifest.json 放在 Data/Documents，而脚本文件放在其 scripts/ 子目录；
        // 用户在弹窗中直接确认 Data/Documents 时，若顶层无脚本且 scripts/ 子目录存在，自动下钻对齐真实脚本目录。
        if countScriptsLightly(in: standardized) == 0 {
            let nestedScripts = standardized.appendingPathComponent("scripts", isDirectory: true)
            var nestedIsDir: ObjCBool = false
            if fileManager.fileExists(atPath: nestedScripts.path, isDirectory: &nestedIsDir), nestedIsDir.boolValue {
                let hasNestedScripts = countScriptsLightly(in: nestedScripts) > 0
                let hasManifestSibling = fileManager.fileExists(atPath: standardized.appendingPathComponent("manifest.json").path)
                let looksLikeNativeDocs = standardized.path.hasSuffix("/Data/Documents")
                    && Self.nativeContainerIdentifiers.contains { standardized.path.contains("/Containers/\($0)/") }
                if hasNestedScripts || hasManifestSibling || looksLikeNativeDocs {
                    standardized = nestedScripts.standardizedFileURL
                }
            }
        }
        try withLock {
            var settings = try loadSettingsStrictUnlocked()
            settings.saveLocationPath = standardized.path
            try saveSettingsUnlocked(settings)
            scriptsCache = nil
            nativeStateCache = nil
        }
    }

    @discardableResult
    func setNativeStateDirectory(_ directoryURL: URL) throws -> (UserscriptsHostSettings, NativeSafariUserscriptsState) {
        var isDir: ObjCBool = false
        let standardized = directoryURL.standardizedFileURL
        guard fileManager.fileExists(atPath: standardized.path, isDirectory: &isDir), isDir.boolValue else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        return try withLock {
            var settings = try loadSettingsStrictUnlocked()
            settings.nativeStateDirectoryPath = standardized.path
            try saveSettingsUnlocked(settings)
            nativeStateCache = nil
            let nativeState = readNativeSafariScriptStateUnlocked(settings: settings)
            return (settings, nativeState)
        }
    }

    // MARK: - 原生 Safari Userscripts 单脚本状态只读探测（带 mtime 缓存）

    func readNativeSafariScriptState() -> NativeSafariUserscriptsState {
        (try? withReadOnlyLock {
            readNativeSafariScriptStateUnlocked()
        }) ?? .notAvailable
    }

    func readNativeSafariScriptStateUnlocked(settings overrideSettings: UserscriptsHostSettings? = nil) -> NativeSafariUserscriptsState {
        let settings = overrideSettings ?? ((try? loadSettingsStrictUnlocked()) ?? lastKnownGoodSettings ?? UserscriptsHostSettings())
        let scriptsDir = (try? resolveScriptsDirectoryUnlocked(allowSideEffects: false)) ?? defaultScriptsDirectory
        let lib = homeDirectory.appendingPathComponent("Library", isDirectory: true)
        let containerDocsDirs = Self.nativeContainerIdentifiers.map {
            lib.appendingPathComponent("Containers/\($0)/Data/Documents", isDirectory: true)
        }
        let defaultGroupPrefs = lib.appendingPathComponent(
            "Group Containers/J74Q8V8V8N.com.userscripts.macos/Library/Preferences/J74Q8V8V8N.com.userscripts.macos.plist",
            isDirectory: false
        )

        var candidateFiles: [(url: URL, label: String)] = []
        if let customPath = settings.nativeStateDirectoryPath?.trimmingCharacters(in: .whitespacesAndNewlines), !customPath.isEmpty {
            let customURL = URL(fileURLWithPath: customPath, isDirectory: true)
            candidateFiles.append((customURL.appendingPathComponent("manifest.json"), "已授权原生目录"))
            candidateFiles.append((customURL.appendingPathComponent("scripts/manifest.json"), "已授权原生目录"))
            candidateFiles.append((customURL.appendingPathComponent("Data/Documents/manifest.json"), "已授权原生容器"))
            candidateFiles.append((customURL.appendingPathComponent("Data/Documents/scripts/manifest.json"), "已授权原生容器"))
            candidateFiles.append((customURL.appendingPathComponent("Documents/manifest.json"), "已授权原生容器"))
            candidateFiles.append((customURL.appendingPathComponent("Documents/scripts/manifest.json"), "已授权原生容器"))
            candidateFiles.append((customURL.appendingPathComponent("Library/Preferences/J74Q8V8V8N.com.userscripts.macos.plist"), "已授权原生偏好"))
            candidateFiles.append((customURL.appendingPathComponent("J74Q8V8V8N.com.userscripts.macos.plist"), "已授权原生偏好"))
        }
        candidateFiles.append((scriptsDir.appendingPathComponent("manifest.json"), "脚本目录 manifest.json"))
        candidateFiles.append((scriptsDir.deletingLastPathComponent().appendingPathComponent("manifest.json"), "脚本上级 manifest.json"))
        for docsDir in containerDocsDirs {
            candidateFiles.append((docsDir.appendingPathComponent("manifest.json"), "原生 Userscripts 容器"))
            candidateFiles.append((docsDir.appendingPathComponent("scripts/manifest.json"), "原生 Userscripts 容器"))
        }
        candidateFiles.append((defaultGroupPrefs, "原生 Userscripts 偏好"))

        var sawPermissionDenied = false
        for candidate in candidateFiles {
            let result = inspectNativeStateFile(candidate.url, label: candidate.label)
            switch result {
            case .synced(let state):
                return state
            case .permissionDenied:
                sawPermissionDenied = true
            case .notFound:
                continue
            }
        }

        if !sawPermissionDenied {
            let probe = probeNativeContainerAccess()
            if probe.0 {
                sawPermissionDenied = true
            }
        }

        if sawPermissionDenied {
            let existingDocs = containerDocsDirs.first { fileManager.fileExists(atPath: $0.path) }
            let existingRoot = Self.nativeContainerIdentifiers
                .map { lib.appendingPathComponent("Containers/\($0)", isDirectory: true) }
                .first { fileManager.fileExists(atPath: $0.path) }
            let suggested = existingDocs
                ?? existingRoot
                ?? lib.appendingPathComponent("Containers/com.userscripts.macos.Userscripts-Extension", isDirectory: true)
            return NativeSafariUserscriptsState(
                status: .permissionRequired,
                disabledFilenames: [],
                sourceDescription: nil,
                suggestedAuthorizationDirectory: suggested
            )
        }
        return .notAvailable
    }

    private enum NativeFileProbeResult {
        case synced(NativeSafariUserscriptsState)
        case permissionDenied
        case notFound
    }

    private func inspectNativeStateFile(_ url: URL, label: String) -> NativeFileProbeResult {
        let std = url.standardizedFileURL
        do {
            let values = try std.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey])
            guard values.isRegularFile == true else { return .notFound }
            if let cached = nativeStateCache,
               cached.sourcePath == std.path,
               cached.modificationDate == values.contentModificationDate,
               cached.fileSize == values.fileSize {
                return .synced(cached.state)
            }
            let data = try Data(contentsOf: std)
            guard let disabled = Self.parseNativeDisabledFilenames(from: data, fileExtension: std.pathExtension.lowercased()) else {
                return .notFound
            }
            let state = NativeSafariUserscriptsState(
                status: .synced,
                disabledFilenames: disabled,
                sourceDescription: label,
                suggestedAuthorizationDirectory: nil
            )
            nativeStateCache = NativeStateCacheEntry(
                sourcePath: std.path,
                modificationDate: values.contentModificationDate,
                fileSize: values.fileSize,
                state: state
            )
            return .synced(state)
        } catch {
            if FileSystemSecurity.isPermissionDeniedError(error) {
                return .permissionDenied
            }
            return .notFound
        }
    }

    /// 兼容解析原版 Safari Userscripts 的 `manifest.json`（含 `disabled: [...]`）与偏好 `.plist` 中的禁用脚本列表。
    static func parseNativeDisabledFilenames(from data: Data, fileExtension: String) -> Set<String>? {
        if fileExtension == "json" {
            let cleaned = WebExtensionManifest.strippingUTF8BOM(data)
            guard let object = try? JSONSerialization.jsonObject(with: cleaned) as? [String: Any] else { return nil }
            if let disabled = object["disabled"] as? [String] {
                return Set(disabled.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
            }
            // 原版 manifest.json 含 settings / blacklist / declarativeNetRequest 之一但 disabled 缺省时视为 0 个禁用。
            if object["settings"] != nil || object["blacklist"] != nil {
                return []
            }
            return nil
        }

        if fileExtension == "plist" {
            guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
            for key in ["disabled", "disabledScripts", "US_DISABLED_SCRIPTS", "disabledFilenames"] {
                if let list = plist[key] as? [String] {
                    return Set(list.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
                }
            }
            if let manifestDict = plist["manifest"] as? [String: Any],
               let list = manifestDict["disabled"] as? [String] {
                return Set(list.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
            }
            return nil
        }
        return nil
    }

    // MARK: - 统一脚本加载与 mtime 内存缓存

    func loadAllScripts() throws -> [ParsedUserscriptFile] {
        try withLock { try loadAllScriptsUnlocked() }
    }

    func loadAllScriptsUnlocked() throws -> [ParsedUserscriptFile] {
        let dir = try currentScriptsDirectoryUnlocked()
        let canonicalDir = dir.resolvingSymlinksInPath().standardizedFileURL
        let dirModDate = try? canonicalDir.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        let candidates = try scanScriptCandidatesUnlocked(in: dir, canonicalRoot: canonicalDir)
        let fingerprints = candidates.map(\.fp)

        if let cached = scriptsCache,
           cached.canonicalDirectoryPath == canonicalDir.path,
           cached.directoryModDate == dirModDate,
           cached.fingerprints == fingerprints {
            scriptsCacheHitCount += 1
            return cached.scripts
        }

        let reusable = (scriptsCache?.canonicalDirectoryPath == canonicalDir.path)
            ? (scriptsCache?.parsedByFilename ?? [:])
            : [:]

        var result: [ParsedUserscriptFile] = []
        var nextParsedByFilename: [String: (fingerprint: FileFingerprint, script: ParsedUserscriptFile)] = [:]
        var loadedTotalBytes = 0
        result.reserveCapacity(min(candidates.count, maxScriptCount))
        nextParsedByFilename.reserveCapacity(min(candidates.count, maxScriptCount))
        for item in candidates {
            if result.count >= maxScriptCount {
                break
            }
            if let prev = reusable[item.fp.filename], prev.fingerprint == item.fp {
                let estimatedBytes = max(0, item.fp.fileSize ?? prev.script.content.utf8.count)
                guard estimatedBytes <= maxScriptBytes,
                      loadedTotalBytes + estimatedBytes <= maxTotalScriptsBytes else {
                    continue
                }
                loadedTotalBytes += estimatedBytes
                result.append(prev.script)
                nextParsedByFilename[item.fp.filename] = prev
                continue
            }
            if let fileSize = item.fp.fileSize,
               fileSize > maxScriptBytes || loadedTotalBytes + max(0, fileSize) > maxTotalScriptsBytes {
                continue
            }
            guard let data = try? Data(contentsOf: item.url),
                  data.count <= maxScriptBytes,
                  loadedTotalBytes + data.count <= maxTotalScriptsBytes,
                  let text = Self.decodeUTF8StrippingBOM(data),
                  let parsed = UserscriptParser.parse(content: text, filename: item.fp.filename, fileURL: item.url, lastModified: item.fp.modificationDate ?? Date()) else {
                continue
            }
            loadedTotalBytes += data.count
            result.append(parsed)
            nextParsedByFilename[item.fp.filename] = (item.fp, parsed)
        }
        scriptsCache = ScriptsCacheEntry(
            canonicalDirectoryPath: canonicalDir.path,
            directoryModDate: dirModDate,
            fingerprints: fingerprints,
            parsedByFilename: nextParsedByFilename,
            scripts: result
        )
        return result
    }

    private func scanScriptCandidatesUnlocked(in dir: URL, canonicalRoot: URL) throws -> [(url: URL, fp: FileFingerprint)] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey]
        let entries = try fileManager.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
        var candidates: [(url: URL, fp: FileFingerprint)] = []
        candidates.reserveCapacity(entries.count)
        for url in entries {
            let filename = url.lastPathComponent
            // 统一口径：仅认可 .user.js 与 .user.css，避免误将 @require 依赖库计为正式用户脚本。
            guard UserscriptParser.isUserscriptFilename(filename),
                  let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true || values.isSymbolicLink == true,
                  isSafeFileWithinDirectory(url, root: canonicalRoot) else { continue }
            let meta: URLResourceValues
            if values.isSymbolicLink == true {
                guard let resolved = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]),
                      resolved.isRegularFile == true else { continue }
                meta = resolved
            } else {
                meta = values
            }
            candidates.append((url, FileFingerprint(filename: filename, modificationDate: meta.contentModificationDate, fileSize: meta.fileSize)))
        }
        return candidates.sorted { $0.fp.filename.localizedStandardCompare($1.fp.filename) == .orderedAscending }
    }

    func findScriptUnlocked(identity: UserscriptIdentity) throws -> ParsedUserscriptFile? {
        try loadAllScriptsUnlocked().first { $0.identityKey == identity }
    }

    func allocateFilenameUnlocked(name: String, namespace: String?, type: String, in directory: URL) throws -> String {
        let preferred = UserscriptParser.sanitizedFilename(name: name, type: type)
        if !fileManager.fileExists(atPath: (try validatedChildURL(filename: preferred, in: directory)).path) { return preferred }
        for attempt in 0..<10_000 {
            let candidate = UserscriptParser.disambiguatedFilename(name: name, namespace: namespace, type: type, collisionIndex: attempt)
            if !fileManager.fileExists(atPath: (try validatedChildURL(filename: candidate, in: directory)).path) { return candidate }
        }
        throw CocoaError(.fileWriteFileExists)
    }

    // MARK: - 安全路径校验、原子写盘、重命名与删除

    func validatedChildURL(filename: String, in directory: URL) throws -> URL {
        guard !filename.isEmpty, !filename.contains("/"), !filename.contains("\\"),
              !filename.contains("\0"), filename != ".", filename != ".." else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let canonicalDir = directory.resolvingSymlinksInPath().standardizedFileURL
        let candidate = directory.appendingPathComponent(filename, isDirectory: false).standardizedFileURL
        guard FileSystemSecurity.isWithinCanonicalRoot(candidate.deletingLastPathComponent(), root: canonicalDir) else {
            throw CocoaError(.fileReadNoPermission)
        }
        if fileManager.fileExists(atPath: candidate.path) || (try? fileManager.destinationOfSymbolicLink(atPath: candidate.path)) != nil {
            guard isSafeFileWithinDirectory(candidate, root: canonicalDir) else { throw CocoaError(.fileReadNoPermission) }
        }
        return candidate
    }

    /// 原子安全写盘：校验单脚本写盘体积上限以及目录脚本总数/总大小上限后，
    /// 默认私有目录走 `FileSystemSecurity.writePrivateAtomically`；自定义目录走同目录 `0600` 临时文件 + `rename`。
    func writeScriptAtomicallyUnlocked(_ content: String, to targetURL: URL, in directory: URL) throws {
        let canonicalDir = directory.resolvingSymlinksInPath().standardizedFileURL
        guard isSafeFileWithinDirectory(targetURL, root: canonicalDir) else { throw CocoaError(.fileWriteNoPermission) }
        let data = Data(content.utf8)
        guard data.count <= maxScriptBytes else {
            throw UserscriptsStoreError.scriptSizeLimitExceeded(actualBytes: data.count, limitBytes: maxScriptBytes)
        }
        try validateDirectoryQuotaForWriteUnlocked(
            incomingBytes: data.count,
            targetURL: targetURL,
            in: directory,
            canonicalDir: canonicalDir
        )
        if canonicalDir.path == defaultScriptsDirectory.resolvingSymlinksInPath().standardizedFileURL.path {
            try FileSystemSecurity.writePrivateAtomically(data, to: targetURL, fileManager: fileManager)
        } else {
            let temp = directory.appendingPathComponent(".\(targetURL.lastPathComponent).\(UUID().uuidString).tmp")
            var moved = false
            defer { if !moved { try? fileManager.removeItem(at: temp) } }
            guard fileManager.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: temp.path])
            }
            guard rename(temp.path, targetURL.path) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: targetURL.path])
            }
            moved = true
        }
        scriptsCache = nil
    }

    private func validateDirectoryQuotaForWriteUnlocked(
        incomingBytes: Int,
        targetURL: URL,
        in directory: URL,
        canonicalDir: URL
    ) throws {
        let candidates = (try? scanScriptCandidatesUnlocked(in: directory, canonicalRoot: canonicalDir)) ?? []
        let targetFilename = targetURL.lastPathComponent
        let targetCanonicalPath = targetURL.resolvingSymlinksInPath().standardizedFileURL.path
        var isUpdatingExisting = false
        var existingTargetBytes = 0
        var totalExistingBytes = 0
        for item in candidates {
            let itemSize = max(0, item.fp.fileSize ?? 0)
            totalExistingBytes += itemSize
            if item.fp.filename == targetFilename
                || item.url.resolvingSymlinksInPath().standardizedFileURL.path == targetCanonicalPath {
                isUpdatingExisting = true
                existingTargetBytes = itemSize
            }
        }
        if !isUpdatingExisting {
            let projectedCount = candidates.count + 1
            guard projectedCount <= maxScriptCount else {
                throw UserscriptsStoreError.scriptCountLimitExceeded(actualCount: projectedCount, limitCount: maxScriptCount)
            }
        }
        let projectedTotalBytes = max(0, totalExistingBytes - existingTargetBytes) + incomingBytes
        guard projectedTotalBytes <= maxTotalScriptsBytes else {
            throw UserscriptsStoreError.totalScriptsSizeLimitExceeded(
                actualBytes: projectedTotalBytes,
                limitBytes: maxTotalScriptsBytes
            )
        }
    }

    /// 兼容 APFS 大小写不敏感的重命名并原子写入；写入失败自动回滚文件名。
    func renameAndWriteScriptUnlocked(
        content: String, oldFilename: String?, targetFilename: String, isTemp: Bool, in dir: URL
    ) throws -> (targetURL: URL, renamedFrom: String?) {
        let targetURL = try validatedChildURL(filename: targetFilename, in: dir)
        let existsErr = CocoaError(.fileWriteFileExists, userInfo: [NSLocalizedDescriptionKey: "A file named \(targetFilename) already exists"])
        var renamedOldURL: URL?
        var renamedCaseOnly = false
        if !isTemp, let oldFilename, !oldFilename.isEmpty, oldFilename != targetFilename {
            let oldURL = try validatedChildURL(filename: oldFilename, in: dir)
            let isCaseOnly = oldFilename.lowercased() == targetFilename.lowercased()
            if fileManager.fileExists(atPath: oldURL.path) {
                if !isCaseOnly, fileManager.fileExists(atPath: targetURL.path) { throw existsErr }
                try moveItemHandlingCaseOnlyRename(from: oldURL, to: targetURL, isCaseOnly: isCaseOnly, in: dir)
                renamedOldURL = oldURL
                renamedCaseOnly = isCaseOnly
            } else if fileManager.fileExists(atPath: targetURL.path) { throw existsErr }
        } else if isTemp, fileManager.fileExists(atPath: targetURL.path) { throw existsErr }

        do { try writeScriptAtomicallyUnlocked(content, to: targetURL, in: dir) } catch {
            if let oldURL = renamedOldURL {
                try? moveItemHandlingCaseOnlyRename(from: targetURL, to: oldURL, isCaseOnly: renamedCaseOnly, in: dir)
            }
            throw error
        }
        return (targetURL, renamedOldURL != nil ? oldFilename : nil)
    }

    private func moveItemHandlingCaseOnlyRename(from sourceURL: URL, to destinationURL: URL, isCaseOnly: Bool, in dir: URL) throws {
        if isCaseOnly {
            let tempURL = dir.appendingPathComponent(".\(UUID().uuidString).rename.tmp")
            try fileManager.moveItem(at: sourceURL, to: tempURL)
            do { try fileManager.moveItem(at: tempURL, to: destinationURL) } catch {
                try? fileManager.moveItem(at: tempURL, to: sourceURL)
                throw error
            }
        } else {
            try fileManager.moveItem(at: sourceURL, to: destinationURL)
        }
    }

    func trashScriptUnlocked(filename: String) throws -> String? {
        let dir = try currentScriptsDirectoryUnlocked()
        let fileURL = try validatedChildURL(filename: filename, in: dir)
        guard fileManager.fileExists(atPath: fileURL.path) else { return "File not found: \(filename)" }
        do { try fileManager.trashItem(at: fileURL, resultingItemURL: nil) } catch { try fileManager.removeItem(at: fileURL) }
        scriptsCache = nil
        updateScriptFilenameReferencesUnlocked(removing: filename)
        return nil
    }

    // MARK: - 远程 @require 本地目录缓存（受体积上限、SRI 完整性核验与 LRU 淘汰保护）

    func readCachedRemoteRequire(for url: URL) -> String? {
        (try? withLock { () -> String? in
            let cacheFile = requireCacheFileURL(for: url)
            let entryLimit = min(maxRequireCacheEntryBytes, maxDependencyBytes)
            guard fileManager.fileExists(atPath: cacheFile.path),
                  isSafeFileWithinDirectory(cacheFile, root: requireCacheDirectory),
                  let v = try? cacheFile.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  v.isRegularFile == true, v.isSymbolicLink != true, (v.fileSize ?? 0) <= entryLimit,
                  let data = try? Data(contentsOf: cacheFile),
                  data.count <= entryLimit else { return nil }
            guard UserScriptIntegrity.accepts(data, for: url.absoluteString) else {
                // 磁盘缓存被篡改或不再匹配 SRI 校验和时立刻失效删除，触发重新拉取与校验。
                try? fileManager.removeItem(at: cacheFile)
                return nil
            }
            guard let text = Self.decodeUTF8StrippingBOM(data) else { return nil }
            try? fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: cacheFile.path)
            return text
        }) ?? nil
    }

    func writeCachedRemoteRequire(_ text: String, for url: URL) {
        let data = Data(text.utf8)
        guard data.count <= min(maxRequireCacheEntryBytes, min(maxRequireCacheTotalBytes, maxDependencyBytes)),
              UserScriptIntegrity.accepts(data, for: url.absoluteString) else { return }
        _ = try? withLock {
            let cacheFile = requireCacheFileURL(for: url)
            guard (try? FileSystemSecurity.writePrivateAtomically(data, to: cacheFile, fileManager: fileManager)) != nil else { return }
            pruneRequireCacheUnlocked(preserving: cacheFile.lastPathComponent)
        }
    }

    private func requireCacheFileURL(for url: URL) -> URL {
        let hex = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        return requireCacheDirectory.appendingPathComponent("\(hex).cache", isDirectory: false)
    }

    private func pruneRequireCacheUnlocked(preserving keepFilename: String) {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
        guard let items = try? fileManager.contentsOfDirectory(at: requireCacheDirectory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) else { return }
        var entries: [(url: URL, modDate: Date, size: Int)] = []
        var totalBytes = 0
        for item in items where item.pathExtension == "cache" {
            guard let v = try? item.resourceValues(forKeys: keys), v.isRegularFile == true else { continue }
            let size = v.fileSize ?? 0
            totalBytes += size
            entries.append((item, v.contentModificationDate ?? .distantPast, size))
        }
        guard totalBytes > maxRequireCacheTotalBytes else { return }
        for entry in entries.sorted(by: { $0.modDate < $1.modDate }) where totalBytes > maxRequireCacheTotalBytes {
            if entry.url.lastPathComponent == keepFilename { continue }
            if (try? fileManager.removeItem(at: entry.url)) != nil { totalBytes -= entry.size }
        }
    }

    // MARK: - 内部边界校验与原生 Userscripts 容器探测

    private func isSafeFileWithinDirectory(_ candidate: URL, root: URL) -> Bool {
        let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL
        guard FileSystemSecurity.isWithinCanonicalRoot(candidate, root: canonicalRoot) else { return false }
        if let dest = try? fileManager.destinationOfSymbolicLink(atPath: candidate.path) {
            guard !dest.isEmpty, !dest.contains("\0") else { return false }
            let target = dest.hasPrefix("/")
                ? URL(fileURLWithPath: dest).standardizedFileURL
                : candidate.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.appendingPathComponent(dest).standardizedFileURL
            guard FileSystemSecurity.isWithinCanonicalRoot(target, root: canonicalRoot) else { return false }
        }
        return true
    }

    /// 兼容 App Store 版（`com.userscripts.macos.Userscripts-Extension`）与直装版（`com.userscripts.macos`）容器路径。
    private static let nativeContainerIdentifiers = [
        "com.userscripts.macos.Userscripts-Extension",
        "com.userscripts.macos",
    ]

    private func inspectScriptsDirectoryLightly(in directory: URL) -> (count: Int, permissionDenied: Bool) {
        do {
            let count = try scanScriptCandidatesUnlocked(
                in: directory,
                canonicalRoot: directory.resolvingSymlinksInPath().standardizedFileURL
            ).count
            return (count, false)
        } catch {
            return (0, FileSystemSecurity.isPermissionDeniedError(error))
        }
    }

    private func countScriptsLightly(in directory: URL) -> Int {
        inspectScriptsDirectoryLightly(in: directory).count
    }

    private func detectInstalledNativeUserscriptsApp() -> URL? {
        [URL(fileURLWithPath: "/Applications/Userscripts.app", isDirectory: true),
         homeDirectory.appendingPathComponent("Applications/Userscripts.app", isDirectory: true)]
            .first { fileManager.fileExists(atPath: $0.path) }
    }

    private func detectReadableNativeScriptsDirectoryUnlocked() -> URL? {
        let groupPrefs = homeDirectory.appendingPathComponent(
            "Library/Group Containers/J74Q8V8V8N.com.userscripts.macos/Library/Preferences/J74Q8V8V8N.com.userscripts.macos.plist", isDirectory: false
        )
        if let data = try? Data(contentsOf: groupPrefs),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
            for key in ["saveLocation", "US_SAVE_LOCATION", "saveLocationBookmark", "bookmark"] {
                if let candidate = resolvedPlistDirectory(plist[key]),
                   isReadableDirectory(candidate), countScriptsLightly(in: candidate) > 0 { return candidate }
            }
        }
        let lib = homeDirectory.appendingPathComponent("Library", isDirectory: true)
        var candidates: [URL] = []
        for containerID in Self.nativeContainerIdentifiers {
            candidates.append(lib.appendingPathComponent("Containers/\(containerID)/Data/Documents/scripts", isDirectory: true))
            candidates.append(lib.appendingPathComponent("Containers/\(containerID)/Data/Documents", isDirectory: true))
        }
        candidates.append(contentsOf: [
            lib.appendingPathComponent("Mobile Documents/iCloud~com~userscripts~macos/Documents", isDirectory: true),
            lib.appendingPathComponent("Mobile Documents/com~apple~CloudDocs/Userscripts", isDirectory: true),
            homeDirectory.appendingPathComponent("Documents/Userscripts", isDirectory: true),
            homeDirectory.appendingPathComponent("Userscripts", isDirectory: true),
        ])
        return candidates.first { countScriptsLightly(in: $0) > 0 }?.standardizedFileURL
    }

    private func resolvedPlistDirectory(_ value: Any?) -> URL? {
        if let raw = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) {
            if raw.hasPrefix("file://"), let url = URL(string: raw), url.isFileURL { return url.standardizedFileURL }
            if raw.hasPrefix("/") { return URL(fileURLWithPath: raw, isDirectory: true).standardizedFileURL }
        } else if let bookmarkData = value as? Data {
            var isStale = false
            return try? URL(resolvingBookmarkData: bookmarkData, options: [.withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &isStale).standardizedFileURL
        }
        return nil
    }

    private func probeNativeContainerAccess() -> (Bool, URL?) {
        let lib = homeDirectory.appendingPathComponent("Library", isDirectory: true)
        var scriptCandidates: [URL] = []
        var docsCandidates: [URL] = []
        var containerRoots: [URL] = []
        for containerID in Self.nativeContainerIdentifiers {
            let root = lib.appendingPathComponent("Containers/\(containerID)", isDirectory: true)
            let docs = root.appendingPathComponent("Data/Documents", isDirectory: true)
            let scripts = docs.appendingPathComponent("scripts", isDirectory: true)
            scriptCandidates.append(scripts)
            docsCandidates.append(docs)
            containerRoots.append(root)
        }
        let group = lib.appendingPathComponent("Group Containers/J74Q8V8V8N.com.userscripts.macos", isDirectory: true)
        var restricted = false
        var suggested: URL?
        for probe in scriptCandidates + docsCandidates + containerRoots + [group] {
            var st = stat()
            if stat(probe.path, &st) != 0 {
                if errno == EPERM || errno == EACCES {
                    restricted = true
                    if suggested == nil && probe != group {
                        suggested = probe
                    }
                }
                continue
            }
            do {
                _ = try fileManager.contentsOfDirectory(at: probe, includingPropertiesForKeys: nil, options: [])
            } catch {
                if FileSystemSecurity.isPermissionDeniedError(error) {
                    restricted = true
                    if suggested == nil && probe != group {
                        suggested = probe
                    }
                }
            }
        }
        let fallbackDir = scriptCandidates.first { fileManager.fileExists(atPath: $0.path) }
            ?? docsCandidates.first { fileManager.fileExists(atPath: $0.path) }
            ?? homeDirectory.appendingPathComponent("Documents", isDirectory: true)
        return (restricted, suggested ?? fallbackDir)
    }

    private func isReadableDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { return false }
        return (try? fileManager.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) != nil
    }
}
