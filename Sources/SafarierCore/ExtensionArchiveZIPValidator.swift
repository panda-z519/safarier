import Foundation

/// 扩展归档（ZIP / XPI / CRX2 / CRX3 / ZIP64）二进制头部解析与安全校验器。
/// 负责在解压前执行严格防 Zip Bomb、路径穿越（Zip Slip）、头名不一致与符号链接逃逸检查；
/// ZIP64 回退路径采用 Fail-Closed 策略，任何格式异常或未知文件类型均立即拒绝。
enum ExtensionArchiveZIPValidator {
    private static let crxMagic: [UInt8] = [0x43, 0x72, 0x32, 0x34] // "Cr24"
    private static let zipMagicPrefix: [UInt8] = [0x50, 0x4B] // "PK"
    private static let eocdSignature: UInt32 = 0x06054b50
    private static let centralDirectorySignature: UInt32 = 0x02014b50
    private static let localFileHeaderSignature: UInt32 = 0x04034b50
    private static let unixHostOS: UInt16 = 3
    private static let darwinHostOS: UInt16 = 19
    private static let unixFileTypeMask: UInt32 = 0o170000
    private static let unixRegularFileType: UInt32 = 0o100000
    private static let unixDirectoryType: UInt32 = 0o040000
    private static let unixSymlinkType: UInt32 = 0o120000

    /// 仅基于 CRX2 / CRX3 头部前 16 字节计算内嵌 ZIP 负载的字节偏移，供流式剥头避免整包读入内存。
    static func crxZIPPayloadOffset(fromHeaderPrefix prefix: Data, totalFileBytes: UInt64) throws -> UInt64 {
        guard prefix.count >= 12,
              prefix[prefix.startIndex] == crxMagic[0],
              prefix[prefix.startIndex + 1] == crxMagic[1],
              prefix[prefix.startIndex + 2] == crxMagic[2],
              prefix[prefix.startIndex + 3] == crxMagic[3],
              let version = readUInt32LE(prefix, at: 4) else {
            throw WorkspaceError.invalidExtensionManifest
        }

        let payloadOffset: UInt64
        switch version {
        case 2:
            guard prefix.count >= 16,
                  let publicKeyLength = readUInt32LE(prefix, at: 8),
                  let signatureLength = readUInt32LE(prefix, at: 12) else {
                throw WorkspaceError.invalidExtensionManifest
            }
            payloadOffset = 16 + UInt64(publicKeyLength) + UInt64(signatureLength)
        case 3:
            guard let headerSize = readUInt32LE(prefix, at: 8) else {
                throw WorkspaceError.invalidExtensionManifest
            }
            payloadOffset = 12 + UInt64(headerSize)
        default:
            throw WorkspaceError.invalidExtensionManifest
        }

        guard payloadOffset + 2 <= totalFileBytes else {
            throw WorkspaceError.invalidExtensionManifest
        }
        return payloadOffset
    }

    /// 纯 Swift 解析 Chrome CRX2 / CRX3 归档头部，返回内嵌的 ZIP 负载数据。
    static func extractZIPPayload(fromCRXData data: Data) throws -> Data {
        let payloadOffset = try crxZIPPayloadOffset(fromHeaderPrefix: data, totalFileBytes: UInt64(data.count))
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

    /// 在调用解压程序之前，解析 ZIP 中央目录与本地文件头，拦截 Zip Bomb、路径穿越、头名不一致及逃逸符号链接。
    static func validateZIPArchiveSafety(
        _ zipData: Data,
        archiveURL: URL,
        maxEntryCount: Int = ExtensionArchiveExtractor.maxArchiveEntryCount,
        maxUncompressedBytes: UInt64 = ExtensionArchiveExtractor.maxUncompressedBytes,
        maxCompressionRatio: Double = ExtensionArchiveExtractor.maxCompressionRatio,
        timeoutSeconds: TimeInterval = ExtensionArchiveExtractor.defaultSubprocessTimeoutSeconds
    ) throws {
        guard UInt64(zipData.count) <= ExtensionArchiveExtractor.maxArchiveFileBytes,
              zipData.count >= 22,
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

        // ZIP64 归档回退到系统 zipinfo 严格校验：Fail-Closed 拒绝任何格式异常、符号链接或未知文件类型条目。
        if totalEntries == 0xFFFF || cdSize == 0xFFFFFFFF || cdOffset == 0xFFFFFFFF {
            try validateArchiveEntriesWithZipInfo(
                archiveURL,
                maxEntryCount: maxEntryCount,
                maxUncompressedBytes: maxUncompressedBytes,
                maxCompressionRatio: maxCompressionRatio,
                timeoutSeconds: timeoutSeconds
            )
            return
        }

        guard Int(totalEntries) <= maxEntryCount else {
            throw WorkspaceError.invalidExtensionManifest
        }

        let cdStart = UInt64(cdOffset)
        let cdEnd = cdStart + UInt64(cdSize)
        guard cdEnd <= UInt64(eocdOffset) else {
            throw WorkspaceError.invalidExtensionManifest
        }

        var cursor = Int(cdStart)
        let end = Int(cdEnd)
        var parsedEntries = 0
        var totalUncompressed: UInt64 = 0
        var totalCompressed: UInt64 = 0

        while cursor < end {
            guard parsedEntries < maxEntryCount else {
                throw WorkspaceError.invalidExtensionManifest
            }
            guard cursor + 46 <= end,
                  readUInt32LE(zipData, at: cursor) == centralDirectorySignature,
                  let versionMadeBy = readUInt16LE(zipData, at: cursor + 4),
                  let generalPurposeFlags = readUInt16LE(zipData, at: cursor + 8),
                  let compressedSize = readUInt32LE(zipData, at: cursor + 20),
                  let uncompressedSize = readUInt32LE(zipData, at: cursor + 24),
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
                  let localCompressedSize = readUInt32LE(zipData, at: lh + 18),
                  let localUncompressedSize = readUInt32LE(zipData, at: lh + 22),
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

            // 防 Zip Bomb：校验单条目与累计解压体积及异常高压缩比。
            let usesDataDescriptor = (generalPurposeFlags & 0x0008) != 0
            let entryUncompressed = usesDataDescriptor
                ? UInt64(uncompressedSize)
                : max(UInt64(uncompressedSize), UInt64(localUncompressedSize))
            let entryCompressed = usesDataDescriptor
                ? UInt64(compressedSize)
                : max(UInt64(compressedSize), UInt64(localCompressedSize))

            try accumulateAndValidateEntrySizes(
                uncompressed: entryUncompressed,
                compressed: entryCompressed,
                totalUncompressed: &totalUncompressed,
                totalCompressed: &totalCompressed,
                maxUncompressedBytes: maxUncompressedBytes,
                maxCompressionRatio: maxCompressionRatio
            )

            // 与 ZIP64 策略严格对齐（Fail-Closed）：全面拒绝归档内的符号链接、FIFO、字符/块设备与 Socket，
            // 仅放行普通文件、目录或未携带 Unix 文件类型位的标准归档条目，彻底封堵链式符号链接 Zip Slip。
            let hostOS = versionMadeBy >> 8
            let unixFileType = (externalAttrs >> 16) & unixFileTypeMask
            if hostOS == unixHostOS || hostOS == darwinHostOS {
                if unixFileType != 0 && unixFileType != unixRegularFileType && unixFileType != unixDirectoryType {
                    throw WorkspaceError.invalidExtensionManifest
                }
            } else if unixFileType != 0 && unixFileType != unixRegularFileType && unixFileType != unixDirectoryType {
                throw WorkspaceError.invalidExtensionManifest
            }

            cursor = nextCursor
            parsedEntries += 1
        }

        guard parsedEntries == Int(totalEntries) else {
            throw WorkspaceError.invalidExtensionManifest
        }
        try validateTotalCompressionRatio(
            totalUncompressed: totalUncompressed,
            totalCompressed: totalCompressed,
            maxCompressionRatio: maxCompressionRatio
        )
    }

    /// ZIP64 回退路径校验：严格校验全部条目路径安全、防 Zip Bomb 上限，并 Fail-Closed 拒绝任何格式异常、符号链接或未知文件类型条目。
    static func validateArchiveEntriesWithZipInfo(
        _ archiveURL: URL,
        maxEntryCount: Int = ExtensionArchiveExtractor.maxArchiveEntryCount,
        maxUncompressedBytes: UInt64 = ExtensionArchiveExtractor.maxUncompressedBytes,
        maxCompressionRatio: Double = ExtensionArchiveExtractor.maxCompressionRatio,
        timeoutSeconds: TimeInterval = ExtensionArchiveExtractor.defaultSubprocessTimeoutSeconds
    ) throws {
        let namesOutput = try runZipInfo(arguments: ["-1", archiveURL.standardizedFileURL.path], timeoutSeconds: timeoutSeconds)
        let entryNames = namesOutput
            .split(whereSeparator: { $0 == "\n" || $0 == "\r" })
            .map(String.init)
        let listingOutput = try runZipInfo(arguments: ["-l", archiveURL.standardizedFileURL.path], timeoutSeconds: timeoutSeconds)
        try validateZipInfoOutput(
            entryNames: entryNames,
            listingOutput: listingOutput,
            maxEntryCount: maxEntryCount,
            maxUncompressedBytes: maxUncompressedBytes,
            maxCompressionRatio: maxCompressionRatio
        )
    }

    /// 校验 `zipinfo -1` 与 `zipinfo -l` 的输出（独立纯函数以便单元测试直接覆盖异常格式与危险模式字）。
    static func validateZipInfoOutput(
        entryNames: [String],
        listingOutput: String,
        maxEntryCount: Int = ExtensionArchiveExtractor.maxArchiveEntryCount,
        maxUncompressedBytes: UInt64 = ExtensionArchiveExtractor.maxUncompressedBytes,
        maxCompressionRatio: Double = ExtensionArchiveExtractor.maxCompressionRatio
    ) throws {
        guard !entryNames.isEmpty, entryNames.count <= maxEntryCount else {
            throw WorkspaceError.invalidExtensionManifest
        }
        for entry in entryNames {
            guard isSafeArchiveEntryPath(entry) else {
                throw WorkspaceError.invalidExtensionManifest
            }
        }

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

        var totalUncompressed: UInt64 = 0
        var totalCompressed: UInt64 = 0
        for line in entryLines {
            // 严格仅放行普通文件（'-'）与目录（'d'），拒绝符号链接（'l'）、未知类型（'?'）及任何特殊设备/管道条目。
            guard let modeChar = line.first,
                  modeChar == "-" || modeChar == "d" else {
                throw WorkspaceError.invalidExtensionManifest
            }
            let columns = line.split(maxSplits: 9, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
            // Fail-Closed：任意一行列数不足或体积字段无法解析时立即拒绝归档，杜绝静默跳过压缩比检查。
            guard columns.count >= 6,
                  let uncompressed = UInt64(columns[3]),
                  let compressed = UInt64(columns[5]) else {
                throw WorkspaceError.invalidExtensionManifest
            }
            try accumulateAndValidateEntrySizes(
                uncompressed: uncompressed,
                compressed: compressed,
                totalUncompressed: &totalUncompressed,
                totalCompressed: &totalCompressed,
                maxUncompressedBytes: maxUncompressedBytes,
                maxCompressionRatio: maxCompressionRatio
            )
        }

        try validateTotalCompressionRatio(
            totalUncompressed: totalUncompressed,
            totalCompressed: totalCompressed,
            maxCompressionRatio: maxCompressionRatio
        )
    }

    // MARK: - 内部二进制与体积检查辅助

    private static func accumulateAndValidateEntrySizes(
        uncompressed: UInt64,
        compressed: UInt64,
        totalUncompressed: inout UInt64,
        totalCompressed: inout UInt64,
        maxUncompressedBytes: UInt64,
        maxCompressionRatio: Double
    ) throws {
        guard uncompressed <= maxUncompressedBytes else {
            throw WorkspaceError.invalidExtensionManifest
        }
        if uncompressed > 0 {
            guard compressed > 0 else {
                throw WorkspaceError.invalidExtensionManifest
            }
            if uncompressed >= ExtensionArchiveExtractor.compressionRatioEntryThresholdBytes,
               Double(uncompressed) / Double(compressed) > maxCompressionRatio {
                throw WorkspaceError.invalidExtensionManifest
            }
        }
        let (nextUncompressed, uOverflow) = totalUncompressed.addingReportingOverflow(uncompressed)
        guard !uOverflow, nextUncompressed <= maxUncompressedBytes else {
            throw WorkspaceError.invalidExtensionManifest
        }
        totalUncompressed = nextUncompressed
        let (nextCompressed, cOverflow) = totalCompressed.addingReportingOverflow(compressed)
        totalCompressed = cOverflow ? UInt64.max : nextCompressed
    }

    private static func validateTotalCompressionRatio(
        totalUncompressed: UInt64,
        totalCompressed: UInt64,
        maxCompressionRatio: Double
    ) throws {
        if totalUncompressed >= ExtensionArchiveExtractor.compressionRatioTotalThresholdBytes {
            guard totalCompressed > 0,
                  Double(totalUncompressed) / Double(totalCompressed) <= maxCompressionRatio else {
                throw WorkspaceError.invalidExtensionManifest
            }
        }
    }

    private static func runZipInfo(
        arguments: [String],
        timeoutSeconds: TimeInterval
    ) throws -> String {
        let data = try ExtensionArchiveExtractor.runSubprocessWithTimeout(
            executablePath: "/usr/bin/zipinfo",
            arguments: arguments,
            captureStdout: true,
            timeoutSeconds: timeoutSeconds
        )
        guard let output = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw WorkspaceError.invalidExtensionManifest
        }
        return output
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
