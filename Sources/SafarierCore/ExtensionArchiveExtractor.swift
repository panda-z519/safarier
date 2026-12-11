import Foundation

/// Safari 扩展包归档（`.zip`）与宿主应用包的安全解析与解压工具。
/// 负责处理解包目录、`.app`、`.appex` 与 `.zip` 归档的隔离暂存、解压与目录定位；
/// 二进制 ZIP/CRX 头部与 `zipinfo` 校验逻辑拆分为同模块 `ExtensionArchiveZIPValidator.swift`。
enum ExtensionArchiveExtractor {
    /// 准备好的扩展资源根目录；若来源于临时解压目录，则附带待清理的临时目录路径。
    struct PreparedResource {
        let resourceRoot: URL
        let cleanupDirectory: URL?
    }

    /// 归档安全硬上限：防止超大包与 Zip Bomb 耗尽磁盘或内存。
    static let maxArchiveFileBytes: UInt64 = 150 * 1024 * 1024
    static let maxArchiveEntryCount: Int = 10_000
    static let maxUncompressedBytes: UInt64 = 400 * 1024 * 1024
    static let maxCompressionRatio: Double = 100.0
    static let compressionRatioEntryThresholdBytes: UInt64 = 1 * 1024 * 1024
    static let compressionRatioTotalThresholdBytes: UInt64 = 10 * 1024 * 1024
    static let defaultSubprocessTimeoutSeconds: TimeInterval = 30.0

    /// 顶层允许与唯一扩展目录共存的常见说明文件名前缀（仅限普通文件，不含子目录）。
    private static let ignorableTopLevelDocPrefixes: [String] = [
        "readme", "license", "licence", "copying", "changelog", "changes", "notice", "authors",
    ]

    /// 识别扩展来源类型并准备可直接读取 `manifest.json` 的资源目录。
    /// 调用方必须在使用完 `resourceRoot` 后清理 `cleanupDirectory`（当非 `nil` 时）。
    /// - Parameter allowCrossBrowserArchives: 默认 `false`（正式版仅接受 `.zip` / `.app` / `.appex` / 目录）；仅测试版外接市场显式传 `true` 时额外受理 `.crx` / `.xpi` 归档。
    static func prepareResource(
        from source: URL,
        allowCrossBrowserArchives: Bool = false
    ) throws -> PreparedResource {
        let standardized = source.standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: standardized.path, isDirectory: &isDirectory) else {
            throw WorkspaceError.extensionSourceNotFound(standardized.path)
        }

        if isDirectory.boolValue {
            let ext = standardized.pathExtension.lowercased()
            let root: URL
            if ext == "app" {
                root = try locateWebExtensionResourceRoot(inAppBundle: standardized)
            } else if ext == "appex" {
                root = standardized.appendingPathComponent("Contents/Resources", isDirectory: true)
                let manifestURL = root.appendingPathComponent("manifest.json")
                guard hasManifestFile(in: root),
                      FileSystemSecurity.isWithinCanonicalRoot(root, root: standardized),
                      FileSystemSecurity.isWithinCanonicalRoot(manifestURL, root: standardized) else {
                    throw WorkspaceError.invalidExtensionManifest
                }
                try validateExtractedTree(at: root)
            } else {
                root = standardized
                let manifestURL = root.appendingPathComponent("manifest.json")
                guard hasManifestFile(in: root),
                      FileSystemSecurity.isWithinCanonicalRoot(manifestURL, root: root) else {
                    throw WorkspaceError.invalidExtensionManifest
                }
                // 普通解包目录同样执行整树防符号链接逃逸校验。
                try validateExtractedTree(at: root)
            }
            return PreparedResource(resourceRoot: root, cleanupDirectory: nil)
        }

        let ext = standardized.pathExtension.lowercased()
        let allowedArchive = ext == "zip" || (allowCrossBrowserArchives && (ext == "crx" || ext == "xpi"))
        guard allowedArchive else {
            throw WorkspaceError.invalidExtensionManifest
        }

        // 先校验源文件体积上限，避免超大归档导致内存溢出。
        let attributes = try? FileManager.default.attributesOfItem(atPath: standardized.path)
        if let fileSize = (attributes?[.size] as? NSNumber)?.uint64Value, fileSize > maxArchiveFileBytes {
            throw WorkspaceError.invalidExtensionManifest
        }

        return try extractArchiveInPrivateStaging(from: standardized, fileExtension: ext)
    }

    // MARK: - 兼容转发至 ExtensionArchiveZIPValidator

    static func extractZIPPayload(fromCRXData data: Data) throws -> Data {
        try ExtensionArchiveZIPValidator.extractZIPPayload(fromCRXData: data)
    }

    static func isSafeArchiveEntryPath(_ path: String) -> Bool {
        ExtensionArchiveZIPValidator.isSafeArchiveEntryPath(path)
    }

    static func isSafeRelativeSymlinkTarget(entryPath: String, target: String) -> Bool {
        ExtensionArchiveZIPValidator.isSafeRelativeSymlinkTarget(entryPath: entryPath, target: target)
    }

    static func validateZIPArchiveSafety(
        _ zipData: Data,
        archiveURL: URL,
        maxEntryCount: Int = maxArchiveEntryCount,
        maxUncompressedBytes: UInt64 = maxUncompressedBytes,
        maxCompressionRatio: Double = maxCompressionRatio,
        timeoutSeconds: TimeInterval = defaultSubprocessTimeoutSeconds
    ) throws {
        try ExtensionArchiveZIPValidator.validateZIPArchiveSafety(
            zipData,
            archiveURL: archiveURL,
            maxEntryCount: maxEntryCount,
            maxUncompressedBytes: maxUncompressedBytes,
            maxCompressionRatio: maxCompressionRatio,
            timeoutSeconds: timeoutSeconds
        )
    }

    static func validateArchiveEntriesWithZipInfo(
        _ archiveURL: URL,
        maxEntryCount: Int = maxArchiveEntryCount,
        maxUncompressedBytes: UInt64 = maxUncompressedBytes,
        maxCompressionRatio: Double = maxCompressionRatio,
        timeoutSeconds: TimeInterval = defaultSubprocessTimeoutSeconds
    ) throws {
        try ExtensionArchiveZIPValidator.validateArchiveEntriesWithZipInfo(
            archiveURL,
            maxEntryCount: maxEntryCount,
            maxUncompressedBytes: maxUncompressedBytes,
            maxCompressionRatio: maxCompressionRatio,
            timeoutSeconds: timeoutSeconds
        )
    }

    /// 委托给 `FileSystemSecurity` 执行整树防逃逸符号链接检查，并将安全异常映射为 `WorkspaceError.invalidExtensionManifest`。
    static func validateExtractedTree(at root: URL) throws {
        do {
            try FileSystemSecurity.validateDirectoryTreeNoEscapingSymlinks(at: root)
        } catch {
            throw WorkspaceError.invalidExtensionManifest
        }
    }

    /// 定位解压目录中包含 `manifest.json` 的扩展根目录；忽略 `__MACOSX`、`.DS_Store` 以及顶层常见说明文件（如 `README*`、`LICENSE*`、`CHANGELOG*`）。
    static func locateExtractedResourceRoot(in extractRoot: URL) throws -> URL {
        if hasManifestFile(in: extractRoot) {
            return extractRoot
        }

        let fm = FileManager.default
        let rawChildren = try fm.contentsOfDirectory(
            at: extractRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        ).filter { url in
            let name = url.lastPathComponent
            return name != "__MACOSX" && name != ".DS_Store" && name != "Thumbs.db"
        }

        let meaningfulChildren = rawChildren.filter { url in
            var isDir: ObjCBool = false
            let exists = fm.fileExists(atPath: url.path, isDirectory: &isDir)
            if exists && !isDir.boolValue && isIgnorableTopLevelDocFilename(url.lastPathComponent) {
                return false
            }
            return true
        }

        guard meaningfulChildren.count == 1 else {
            throw WorkspaceError.invalidExtensionManifest
        }

        let soleChild = meaningfulChildren[0]
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: soleChild.path, isDirectory: &isDirectory),
              isDirectory.boolValue,
              FileSystemSecurity.isWithinCanonicalRoot(soleChild, root: extractRoot) else {
            throw WorkspaceError.invalidExtensionManifest
        }

        if hasManifestFile(in: soleChild) {
            return soleChild
        }
        if soleChild.pathExtension.lowercased() == "app" {
            return try locateWebExtensionResourceRoot(inAppBundle: soleChild)
        }
        if soleChild.pathExtension.lowercased() == "appex" {
            let appexResources = soleChild.appendingPathComponent("Contents/Resources", isDirectory: true)
            if hasManifestFile(in: appexResources) {
                return appexResources
            }
        }

        throw WorkspaceError.invalidExtensionManifest
    }

    /// 在 `.app` 应用包的 `Contents/PlugIns/` 目录下按稳定字典序查找首个合法 WebExtension `.appex` 资源目录。
    static func locateWebExtensionResourceRoot(inAppBundle appURL: URL) throws -> URL {
        let fm = FileManager.default
        let plugInsURL = appURL.appendingPathComponent("Contents/PlugIns", isDirectory: true)
        var isPlugInsDir: ObjCBool = false
        guard fm.fileExists(atPath: plugInsURL.path, isDirectory: &isPlugInsDir),
              isPlugInsDir.boolValue,
              let children = try? fm.contentsOfDirectory(
                  at: plugInsURL,
                  includingPropertiesForKeys: [.isDirectoryKey],
                  options: []
              ) else {
            throw WorkspaceError.invalidExtensionManifest
        }

        let appexBundles = children
            .filter { url in
                guard url.pathExtension.lowercased() == "appex" else { return false }
                var isDir: ObjCBool = false
                return fm.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        for appexURL in appexBundles {
            let resourcesURL = appexURL.appendingPathComponent("Contents/Resources", isDirectory: true)
            guard hasManifestFile(in: resourcesURL) else { continue }
            let manifestURL = resourcesURL.appendingPathComponent("manifest.json")
            guard FileSystemSecurity.isWithinCanonicalRoot(resourcesURL, root: appURL),
                  FileSystemSecurity.isWithinCanonicalRoot(manifestURL, root: appURL) else {
                throw WorkspaceError.invalidExtensionManifest
            }
            let resolvedResources = resourcesURL.resolvingSymlinksInPath().standardizedFileURL
            // 跳过仅含非 WebExtension manifest.json 的插件，继续检查后续 .appex。
            guard WebExtensionManifest.isValidManifest(in: resolvedResources) else { continue }
            try validateExtractedTree(at: resolvedResources)
            return resourcesURL
        }

        throw WorkspaceError.invalidExtensionManifest
    }

    /// 复用共享 `SubprocessRunner` 执行外部归档工具，并将任意子进程失败/超时统一映射为 `WorkspaceError.invalidExtensionManifest`。
    static func runSubprocessWithTimeout(
        executablePath: String,
        arguments: [String],
        captureStdout: Bool,
        timeoutSeconds: TimeInterval = defaultSubprocessTimeoutSeconds
    ) throws -> Data {
        do {
            return try SubprocessRunner.run(
                executablePath: executablePath,
                arguments: arguments,
                captureStdout: captureStdout,
                timeoutSeconds: timeoutSeconds
            )
        } catch {
            throw WorkspaceError.invalidExtensionManifest
        }
    }

    // MARK: - 内部私有暂存解压与辅助

    private static func isIgnorableTopLevelDocFilename(_ filename: String) -> Bool {
        let lower = filename.lowercased()
        return ignorableTopLevelDocPrefixes.contains { prefix in
            lower == prefix
                || lower.hasPrefix(prefix + ".")
                || lower.hasPrefix(prefix + "-")
                || lower.hasPrefix(prefix + "_")
        }
    }

    /// 所有 `.zip` 归档先复制到 `0700` 临时目录的 `0600` 私有文件后再校验与解压，彻底消除 TOCTOU。
    private static func extractArchiveInPrivateStaging(from sourceURL: URL, fileExtension: String) throws -> PreparedResource {
        let fm = FileManager.default
        let stagingRoot = fm.temporaryDirectory
            .appendingPathComponent("safarier-extension-import-\(UUID().uuidString)", isDirectory: true)
        var succeeded = false
        defer {
            if !succeeded {
                try? fm.removeItem(at: stagingRoot)
            }
        }

        try FileSystemSecurity.ensurePrivateDirectory(stagingRoot, fileManager: fm)

        // 先将原始归档快照到 0700 临时目录内（0600 权限），后续所有校验与 unzip 仅操作该隔离副本。
        let stagedSourceURL = stagingRoot.appendingPathComponent("source.\(fileExtension)", isDirectory: false)
        let stagedByteCount: UInt64
        do {
            stagedByteCount = try copyRegularFileBounded(from: sourceURL, to: stagedSourceURL, maxBytes: maxArchiveFileBytes)
        } catch {
            throw WorkspaceError.invalidExtensionManifest
        }

        let zipArchiveURL: URL
        if fileExtension == "crx" {
            // 流式剥离 CRX 头部并按 256 KB 分块写入 payload.zip，避免整包读入 + Data 切片导致 2x 峰值内存。
            zipArchiveURL = stagingRoot.appendingPathComponent("payload.zip", isDirectory: false)
            try extractCRXPayloadStreaming(
                from: stagedSourceURL,
                totalBytes: stagedByteCount,
                to: zipArchiveURL,
                maxBytes: maxArchiveFileBytes
            )
            try? fm.removeItem(at: stagedSourceURL)
        } else {
            zipArchiveURL = stagedSourceURL
        }

        let zipData: Data
        do {
            zipData = try Data(contentsOf: zipArchiveURL)
        } catch {
            throw WorkspaceError.invalidExtensionManifest
        }
        guard UInt64(zipData.count) <= maxArchiveFileBytes else {
            throw WorkspaceError.invalidExtensionManifest
        }

        try ExtensionArchiveZIPValidator.validateZIPArchiveSafety(zipData, archiveURL: zipArchiveURL)

        let extractRoot = stagingRoot.appendingPathComponent("extracted", isDirectory: true)
        try FileSystemSecurity.ensurePrivateDirectory(extractRoot, fileManager: fm)
        try runUnzip(archiveURL: zipArchiveURL, destinationURL: extractRoot)
        try? fm.removeItem(at: zipArchiveURL)

        try validateExtractedTree(at: extractRoot)
        let resourceRoot = try locateExtractedResourceRoot(in: extractRoot)
        succeeded = true
        return PreparedResource(resourceRoot: resourceRoot, cleanupDirectory: stagingRoot)
    }

    /// 按字节上限流式复制源文件到私有临时文件（`0600`），避免超大文件或并发替换引发内存飙升或 TOCTOU。
    @discardableResult
    private static func copyRegularFileBounded(from sourceURL: URL, to destinationURL: URL, maxBytes: UInt64) throws -> UInt64 {
        let reader = try FileHandle(forReadingFrom: sourceURL)
        defer { try? reader.close() }

        guard FileManager.default.createFile(atPath: destinationURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw WorkspaceError.invalidExtensionManifest
        }
        let writer = try FileHandle(forWritingTo: destinationURL)
        defer { try? writer.close() }

        var copied: UInt64 = 0
        let chunkSize = 256 * 1024
        while true {
            guard let chunk = try reader.read(upToCount: chunkSize), !chunk.isEmpty else {
                break
            }
            copied += UInt64(chunk.count)
            guard copied <= maxBytes else {
                throw WorkspaceError.invalidExtensionManifest
            }
            try writer.write(contentsOf: chunk)
        }
        return copied
    }

    /// 仅读取 CRX2/CRX3 头部前 16 字节解析偏移，再按 256 KB 分块流式拷贝内嵌 ZIP 负载至 `0600` 目标文件。
    private static func extractCRXPayloadStreaming(
        from crxURL: URL,
        totalBytes: UInt64,
        to destinationURL: URL,
        maxBytes: UInt64
    ) throws {
        let reader = try FileHandle(forReadingFrom: crxURL)
        defer { try? reader.close() }

        guard let headerPrefix = try reader.read(upToCount: 16), !headerPrefix.isEmpty else {
            throw WorkspaceError.invalidExtensionManifest
        }
        let payloadOffset = try ExtensionArchiveZIPValidator.crxZIPPayloadOffset(
            fromHeaderPrefix: headerPrefix,
            totalFileBytes: totalBytes
        )
        try reader.seek(toOffset: payloadOffset)

        guard let magic = try reader.read(upToCount: 2),
              magic.count == 2,
              magic[magic.startIndex] == 0x50,
              magic[magic.startIndex + 1] == 0x4B else {
            throw WorkspaceError.invalidExtensionManifest
        }

        guard FileManager.default.createFile(atPath: destinationURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw WorkspaceError.invalidExtensionManifest
        }
        let writer = try FileHandle(forWritingTo: destinationURL)
        defer { try? writer.close() }

        try writer.write(contentsOf: magic)
        var written: UInt64 = UInt64(magic.count)
        let chunkSize = 256 * 1024
        while true {
            guard let chunk = try reader.read(upToCount: chunkSize), !chunk.isEmpty else {
                break
            }
            written += UInt64(chunk.count)
            guard written <= maxBytes else {
                throw WorkspaceError.invalidExtensionManifest
            }
            try writer.write(contentsOf: chunk)
        }
    }

    private static func runUnzip(
        archiveURL: URL,
        destinationURL: URL,
        timeoutSeconds: TimeInterval = defaultSubprocessTimeoutSeconds
    ) throws {
        // 使用空密码参数与空标准输入，避免遇到加密归档时交互等待挂起。
        _ = try runSubprocessWithTimeout(
            executablePath: "/usr/bin/unzip",
            arguments: ["-qq", "-o", "-P", "", archiveURL.standardizedFileURL.path, "-d", destinationURL.standardizedFileURL.path],
            captureStdout: false,
            timeoutSeconds: timeoutSeconds
        )
    }

    private static func hasManifestFile(in directory: URL) -> Bool {
        let manifestURL = directory.appendingPathComponent("manifest.json")
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: manifestURL.path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }
}
