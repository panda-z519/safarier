import Foundation

/// 扩展包归档（`.zip` / `.crx`）与宿主应用包的安全解析与解压工具。
/// 负责处理解包目录、`.app`、`.appex`、`.zip` 以及 Chrome CRX2 / CRX3 归档，
/// 并在解压前后执行严格的路径穿越（Zip Slip）与符号链接逃逸校验。
enum ExtensionArchiveExtractor {
    /// 准备好的扩展资源根目录；若来源于临时解压目录，则附带待清理的临时目录路径。
    struct PreparedResource {
        let resourceRoot: URL
        let cleanupDirectory: URL?
    }

    private static let crxMagic: [UInt8] = [0x43, 0x72, 0x32, 0x34] // "Cr24"
    private static let zipMagicPrefix: [UInt8] = [0x50, 0x4B] // "PK"
    private static let eocdSignature: UInt32 = 0x06054b50
    private static let centralDirectorySignature: UInt32 = 0x02014b50
    private static let localFileHeaderSignature: UInt32 = 0x04034b50
    private static let unixHostOS: UInt16 = 3
    private static let unixFileTypeMask: UInt32 = 0o170000
    private static let unixSymlinkType: UInt32 = 0o120000

    /// 识别扩展来源类型并准备可直接读取 `manifest.json` 的资源目录。
    /// 调用方必须在使用完 `resourceRoot` 后清理 `cleanupDirectory`（当非 `nil` 时）。
    static func prepareResource(from source: URL) throws -> PreparedResource {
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
        let rawData: Data
        do {
            rawData = try Data(contentsOf: standardized)
        } catch {
            throw WorkspaceError.invalidExtensionManifest
        }

        switch ext {
        case "zip":
            return try extractZIPArchive(zipData: rawData, existingArchiveURL: standardized)
        case "crx":
            let zipPayload = try extractZIPPayload(fromCRXData: rawData)
            return try extractZIPArchive(zipData: zipPayload, existingArchiveURL: nil)
        default:
            throw WorkspaceError.invalidExtensionManifest
        }
    }

    /// 纯 Swift 解析 Chrome CRX2 / CRX3 归档头部，返回内嵌的 ZIP 负载数据。
    static func extractZIPPayload(fromCRXData data: Data) throws -> Data {
        guard data.count >= 12,
              data[data.startIndex] == crxMagic[0],
              data[data.startIndex + 1] == crxMagic[1],
              data[data.startIndex + 2] == crxMagic[2],
              data[data.startIndex + 3] == crxMagic[3],
              let version = readUInt32LE(data, at: 4) else {
            throw WorkspaceError.invalidExtensionManifest
        }

        let payloadOffset: UInt64
        switch version {
        case 2:
            guard data.count >= 16,
                  let publicKeyLength = readUInt32LE(data, at: 8),
                  let signatureLength = readUInt32LE(data, at: 12) else {
                throw WorkspaceError.invalidExtensionManifest
            }
            payloadOffset = 16 + UInt64(publicKeyLength) + UInt64(signatureLength)
        case 3:
            guard let headerSize = readUInt32LE(data, at: 8) else {
                throw WorkspaceError.invalidExtensionManifest
            }
            payloadOffset = 12 + UInt64(headerSize)
        default:
            throw WorkspaceError.invalidExtensionManifest
        }

        guard payloadOffset < UInt64(data.count) else {
            throw WorkspaceError.invalidExtensionManifest
        }
        let start = data.startIndex + Int(payloadOffset)
        let payload = Data(data[start..<data.endIndex])
        guard payload.count >= 2,
              payload[payload.startIndex] == zipMagicPrefix[0],
              payload[payload.startIndex + 1] == zipMagicPrefix[1] else {
            throw WorkspaceError.invalidExtensionManifest
        }
        return payload
    }

    /// 校验归档内的单个条目路径是否安全（禁止空路径、NUL 字节、绝对路径、Windows 盘符前缀及 `..` 段）。
    static func isSafeArchiveEntryPath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.contains("\0") else { return false }
        if path.hasPrefix("/") || path.hasPrefix("\\") {
            return false
        }
        if path.count >= 2 {
            let secondIndex = path.index(after: path.startIndex)
            if path[secondIndex] == ":" {
                return false
            }
        }
        let segments = path.split(omittingEmptySubsequences: false) { $0 == "/" || $0 == "\\" }
        return !segments.contains("..")
    }

    /// 校验归档内的符号链接目标是否严格停留在解压根目录之内。
    static func isSafeRelativeSymlinkTarget(entryPath: String, target: String) -> Bool {
        guard !target.isEmpty, !target.contains("\0") else { return false }
        if target.hasPrefix("/") || target.hasPrefix("\\") {
            return false
        }
        if target.count >= 2 {
            let secondIndex = target.index(after: target.startIndex)
            if target[secondIndex] == ":" {
                return false
            }
        }

        var parentComponents = entryPath
            .split { $0 == "/" || $0 == "\\" }
            .map(String.init)
            .filter { !$0.isEmpty && $0 != "." }
        if !entryPath.hasSuffix("/") && !entryPath.hasSuffix("\\") && !parentComponents.isEmpty {
            parentComponents.removeLast()
        }

        for segment in target.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "/" || $0 == "\\" }) {
            if segment.isEmpty || segment == "." { continue }
            if segment == ".." {
                guard !parentComponents.isEmpty else { return false }
                parentComponents.removeLast()
            } else {
                parentComponents.append(String(segment))
            }
        }
        return true
    }

    /// 在调用解压程序之前，解析 ZIP 中央目录与本地文件头，拦截路径穿越、头名不一致及逃逸符号链接。
    static func validateZIPArchiveSafety(_ zipData: Data, archiveURL: URL) throws {
        guard zipData.count >= 22,
              zipData[zipData.startIndex] == zipMagicPrefix[0],
              zipData[zipData.startIndex + 1] == zipMagicPrefix[1] else {
            throw WorkspaceError.invalidExtensionManifest
        }

        guard let eocdOffset = findEOCDOffset(in: zipData),
              let totalEntries = readUInt16LE(zipData, at: eocdOffset + 10),
              let cdSize = readUInt32LE(zipData, at: eocdOffset + 12),
              let cdOffset = readUInt32LE(zipData, at: eocdOffset + 16) else {
            throw WorkspaceError.invalidExtensionManifest
        }

        // ZIP64 归档回退到系统 zipinfo 校验：既校验所有条目路径，也拒绝任何符号链接或特殊文件条目。
        if totalEntries == 0xFFFF || cdSize == 0xFFFFFFFF || cdOffset == 0xFFFFFFFF {
            try validateArchiveEntriesWithZipInfo(archiveURL)
            return
        }

        let cdStart = UInt64(cdOffset)
        let cdEnd = cdStart + UInt64(cdSize)
        guard cdEnd <= UInt64(eocdOffset) else {
            throw WorkspaceError.invalidExtensionManifest
        }

        var cursor = Int(cdStart)
        let end = Int(cdEnd)
        var parsedEntries = 0

        while cursor < end {
            guard cursor + 46 <= end,
                  readUInt32LE(zipData, at: cursor) == centralDirectorySignature,
                  let versionMadeBy = readUInt16LE(zipData, at: cursor + 4),
                  let compressionMethod = readUInt16LE(zipData, at: cursor + 10),
                  let compressedSize = readUInt32LE(zipData, at: cursor + 20),
                  let nameLength = readUInt16LE(zipData, at: cursor + 28),
                  let extraLength = readUInt16LE(zipData, at: cursor + 30),
                  let commentLength = readUInt16LE(zipData, at: cursor + 32),
                  let externalAttrs = readUInt32LE(zipData, at: cursor + 38),
                  let localHeaderOffset = readUInt32LE(zipData, at: cursor + 42) else {
                throw WorkspaceError.invalidExtensionManifest
            }

            let nameStart = cursor + 46
            let nameEnd = nameStart + Int(nameLength)
            let nextCursor = nameEnd + Int(extraLength) + Int(commentLength)
            guard nextCursor <= end else {
                throw WorkspaceError.invalidExtensionManifest
            }

            let entryName = try decodeAndValidateEntryName(zipData, start: nameStart, end: nameEnd)

            // 严格比对本地文件头文件名与中央目录文件名一致，拦截歧义 ZIP 畸形包。
            let localOffset = UInt64(localHeaderOffset)
            guard localOffset + 30 <= UInt64(zipData.count) else {
                throw WorkspaceError.invalidExtensionManifest
            }
            let lh = Int(localOffset)
            guard readUInt32LE(zipData, at: lh) == localFileHeaderSignature,
                  let localNameLength = readUInt16LE(zipData, at: lh + 26),
                  let localExtraLength = readUInt16LE(zipData, at: lh + 28) else {
                throw WorkspaceError.invalidExtensionManifest
            }
            let localNameStart = lh + 30
            let localNameEnd = localNameStart + Int(localNameLength)
            let localPayloadStart = UInt64(localNameEnd + Int(localExtraLength))
            guard localPayloadStart <= UInt64(zipData.count) else {
                throw WorkspaceError.invalidExtensionManifest
            }
            let localEntryName = try decodeAndValidateEntryName(zipData, start: localNameStart, end: localNameEnd)
            guard localEntryName == entryName else {
                throw WorkspaceError.invalidExtensionManifest
            }

            // 拦截归档内试图逃逸目标目录的符号链接。
            let hostOS = versionMadeBy >> 8
            let unixFileType = (externalAttrs >> 16) & unixFileTypeMask
            if hostOS == unixHostOS && unixFileType == unixSymlinkType {
                guard compressionMethod == 0 else {
                    throw WorkspaceError.invalidExtensionManifest
                }
                let payloadEnd = localPayloadStart + UInt64(compressedSize)
                guard payloadEnd <= UInt64(zipData.count) else {
                    throw WorkspaceError.invalidExtensionManifest
                }
                let targetSlice = zipData[(zipData.startIndex + Int(localPayloadStart))..<(zipData.startIndex + Int(payloadEnd))]
                guard !targetSlice.contains(0),
                      let target = String(data: targetSlice, encoding: .utf8) ?? String(data: targetSlice, encoding: .isoLatin1),
                      isSafeRelativeSymlinkTarget(entryPath: entryName, target: target) else {
                    throw WorkspaceError.invalidExtensionManifest
                }
            }

            cursor = nextCursor
            parsedEntries += 1
        }

        guard parsedEntries == Int(totalEntries) else {
            throw WorkspaceError.invalidExtensionManifest
        }
    }

    /// 委托给 `FileSystemSecurity` 执行整树防逃逸符号链接检查，并将安全异常映射为 `WorkspaceError.invalidExtensionManifest`。
    static func validateExtractedTree(at root: URL) throws {
        do {
            try FileSystemSecurity.validateDirectoryTreeNoEscapingSymlinks(at: root)
        } catch {
            throw WorkspaceError.invalidExtensionManifest
        }
    }

    /// 定位解压目录中包含 `manifest.json` 的扩展根目录；忽略 `__MACOSX` 与 `.DS_Store`。
    static func locateExtractedResourceRoot(in extractRoot: URL) throws -> URL {
        if hasManifestFile(in: extractRoot) {
            return extractRoot
        }

        let children = try FileManager.default.contentsOfDirectory(
            at: extractRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        ).filter { url in
            let name = url.lastPathComponent
            return name != "__MACOSX" && name != ".DS_Store"
        }

        guard children.count == 1 else {
            throw WorkspaceError.invalidExtensionManifest
        }

        let soleChild = children[0]
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: soleChild.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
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

    /// ZIP64 回退路径校验：同时验证全部条目路径安全，并拒绝任何包含符号链接或特殊文件的归档。
    static func validateArchiveEntriesWithZipInfo(_ archiveURL: URL) throws {
        let namesOutput = try runZipInfo(arguments: ["-1", archiveURL.standardizedFileURL.path])
        let entryNames = namesOutput
            .split(whereSeparator: { $0 == "\n" || $0 == "\r" })
            .map(String.init)
        guard !entryNames.isEmpty else {
            throw WorkspaceError.invalidExtensionManifest
        }
        for entry in entryNames {
            guard isSafeArchiveEntryPath(entry) else {
                throw WorkspaceError.invalidExtensionManifest
            }
        }

        // 再通过 `-s` 检查每个条目的 Unix 权限首字符，拒绝 `l`（符号链接）及其他非常规文件类型。
        let listingOutput = try runZipInfo(arguments: ["-s", archiveURL.standardizedFileURL.path])
        let rawLines = listingOutput
            .split(whereSeparator: { $0 == "\n" || $0 == "\r" })
            .map(String.init)
        let entryLines = rawLines.filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty,
                  !trimmed.hasPrefix("Archive:"),
                  !trimmed.hasPrefix("Zip file size:") else {
                return false
            }
            // 跳过尾部统计行（如 "2 files, 12 bytes uncompressed..." 或 "1 file, ..."）。
            if let firstSpace = trimmed.firstIndex(of: " "),
               UInt64(trimmed[..<firstSpace]) != nil,
               trimmed.contains(" file") {
                return false
            }
            return true
        }

        guard entryLines.count == entryNames.count else {
            throw WorkspaceError.invalidExtensionManifest
        }
        for line in entryLines {
            guard let modeChar = line.first,
                  modeChar == "-" || modeChar == "d" || modeChar == "?" else {
                throw WorkspaceError.invalidExtensionManifest
            }
        }
    }

    // MARK: - 内部解压与二进制读取

    /// 合并 `.zip` 与 `.crx` 解压路径：统一在临时目录内校验、解压、做整树安全复查并定位资源根目录。
    private static func extractZIPArchive(zipData: Data, existingArchiveURL: URL?) throws -> PreparedResource {
        let stagingRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("safarier-extension-import-\(UUID().uuidString)", isDirectory: true)
        var succeeded = false
        defer {
            if !succeeded {
                try? FileManager.default.removeItem(at: stagingRoot)
            }
        }

        let archiveURL: URL
        if let existingArchiveURL {
            try validateZIPArchiveSafety(zipData, archiveURL: existingArchiveURL)
            archiveURL = existingArchiveURL
        } else {
            try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
            let tempZIPURL = stagingRoot.appendingPathComponent("payload.zip")
            try zipData.write(to: tempZIPURL, options: .atomic)
            try validateZIPArchiveSafety(zipData, archiveURL: tempZIPURL)
            archiveURL = tempZIPURL
        }

        let extractRoot = stagingRoot.appendingPathComponent("extracted", isDirectory: true)
        try FileManager.default.createDirectory(at: extractRoot, withIntermediateDirectories: true)
        try runUnzip(archiveURL: archiveURL, destinationURL: extractRoot)
        if existingArchiveURL == nil {
            try? FileManager.default.removeItem(at: archiveURL)
        }

        try validateExtractedTree(at: extractRoot)
        let resourceRoot = try locateExtractedResourceRoot(in: extractRoot)
        succeeded = true
        return PreparedResource(resourceRoot: resourceRoot, cleanupDirectory: stagingRoot)
    }

    private static func runUnzip(archiveURL: URL, destinationURL: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        // 使用空密码参数与空标准输入，避免遇到加密归档时交互等待挂起。
        process.arguments = ["-qq", "-o", "-P", "", archiveURL.standardizedFileURL.path, "-d", destinationURL.standardizedFileURL.path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            throw WorkspaceError.invalidExtensionManifest
        }
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw WorkspaceError.invalidExtensionManifest
        }
    }

    private static func runZipInfo(arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zipinfo")
        process.arguments = arguments
        let stdout = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            throw WorkspaceError.invalidExtensionManifest
        }
        let outputData = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationReason == .exit,
              process.terminationStatus == 0,
              let output = String(data: outputData, encoding: .utf8) ?? String(data: outputData, encoding: .isoLatin1) else {
            throw WorkspaceError.invalidExtensionManifest
        }
        return output
    }

    private static func hasManifestFile(in directory: URL) -> Bool {
        let manifestURL = directory.appendingPathComponent("manifest.json")
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: manifestURL.path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }

    private static func findEOCDOffset(in data: Data) -> Int? {
        let minOffset = max(0, data.count - 22 - 65535)
        let maxOffset = data.count - 22
        guard maxOffset >= minOffset else { return nil }

        for offset in stride(from: maxOffset, through: minOffset, by: -1) {
            if readUInt32LE(data, at: offset) == eocdSignature,
               let commentLength = readUInt16LE(data, at: offset + 20),
               offset + 22 + Int(commentLength) == data.count {
                return offset
            }
        }
        return nil
    }

    private static func decodeAndValidateEntryName(_ data: Data, start: Int, end: Int) throws -> String {
        let slice = data[(data.startIndex + start)..<(data.startIndex + end)]
        guard !slice.contains(0),
              let name = String(data: slice, encoding: .utf8) ?? String(data: slice, encoding: .isoLatin1),
              isSafeArchiveEntryPath(name) else {
            throw WorkspaceError.invalidExtensionManifest
        }
        return name
    }

    private static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16? {
        guard offset >= 0, offset + 2 <= data.count else { return nil }
        let base = data.startIndex + offset
        return UInt16(data[base]) | (UInt16(data[base + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= data.count else { return nil }
        let base = data.startIndex + offset
        return UInt32(data[base])
            | (UInt32(data[base + 1]) << 8)
            | (UInt32(data[base + 2]) << 16)
            | (UInt32(data[base + 3]) << 24)
    }
}
