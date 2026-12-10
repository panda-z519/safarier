import Darwin
import Foundation

public extension SafarierWorkspace {
    /// 切入测试版前的配置快照根目录（`0700` 私有目录）。
    var preBetaBackupsDirectory: URL {
        root.appendingPathComponent("backups", isDirectory: true)
    }

    /// 首次从正式版升级到测试版前，对工作区根目录现有 `.json` 配置文件做一份轻量快照（跳过缓存、日志、锁和临时 sing-box 凭据）。
    /// 目录名将 UTC 毫秒时间戳前置并在冲突时于末尾追加递增序号，确保字典序严格等同创建时序。
    /// 返回创建的快照目录；若根目录尚无任何 `.json` 配置文件（全新安装）则返回 `nil`。
    @discardableResult
    func createPreBetaConfigBackup(
        fromVersion: String,
        toTag: String,
        now: Date = Date(),
        maxRetained: Int = 5
    ) throws -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return nil }
        let entries = try fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )
        let configFiles = entries.filter { url in
            guard url.pathExtension.lowercased() == "json" else { return false }
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
            return values?.isRegularFile == true
        }
        guard !configFiles.isEmpty else { return nil }

        let safeVersion = Self.sanitizeBackupToken(fromVersion)
        let safeTag = Self.sanitizeBackupToken(toTag)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let stamp = formatter.string(from: now)

        try Self.ensurePrivateDirectory(preBetaBackupsDirectory, fileManager: fm)
        let baseName = "pre-beta-\(stamp)-from-\(safeVersion)-to-\(safeTag)"
        var snapshotDir = preBetaBackupsDirectory.appendingPathComponent(baseName, isDirectory: true)
        var sequence = 1
        while fm.fileExists(atPath: snapshotDir.path) {
            let suffix = String(format: "%02d", sequence)
            snapshotDir = preBetaBackupsDirectory.appendingPathComponent("\(baseName)-\(suffix)", isDirectory: true)
            sequence += 1
        }
        try Self.ensurePrivateDirectory(snapshotDir, fileManager: fm)
        do {
            for source in configFiles {
                let data = try Data(contentsOf: source)
                let dest = snapshotDir.appendingPathComponent(source.lastPathComponent)
                try Self.writePrivateAtomically(data, to: dest, fileManager: fm)
            }
        } catch {
            // 中途 I/O 失败时回滚删除半成品快照目录，避免残留不完整备份。
            try? fm.removeItem(at: snapshotDir)
            throw error
        }

        // 只保留最近 maxRetained 份 pre-beta 快照目录（忽略意外普通文件）。
        if maxRetained > 0,
           let allBackups = try? fm.contentsOfDirectory(
            at: preBetaBackupsDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
           ) {
            let preBetaDirs = allBackups
                .filter { url in
                    guard url.lastPathComponent.hasPrefix("pre-beta-") else { return false }
                    return (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                }
                .sorted { $0.lastPathComponent > $1.lastPathComponent }
            if preBetaDirs.count > maxRetained {
                for stale in preBetaDirs.dropFirst(maxRetained) {
                    try? fm.removeItem(at: stale)
                }
            }
        }

        return snapshotDir
    }

    private static func ensurePrivateDirectory(_ url: URL, fileManager: FileManager) throws {
        var isDir: ObjCBool = false
        if fileManager.fileExists(atPath: url.path, isDirectory: &isDir) {
            guard isDir.boolValue else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTDIR), userInfo: [NSFilePathErrorKey: url.path])
            }
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            return
        }
        try fileManager.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    private static func writePrivateAtomically(_ data: Data, to fileURL: URL, fileManager: FileManager) throws {
        let directory = fileURL.deletingLastPathComponent()
        try ensurePrivateDirectory(directory, fileManager: fileManager)
        let temporary = directory.appendingPathComponent(".\(fileURL.lastPathComponent).\(UUID().uuidString).tmp")
        var moved = false
        defer {
            if !moved { try? fileManager.removeItem(at: temporary) }
        }
        guard fileManager.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: temporary.path])
        }
        guard rename(temporary.path, fileURL.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: fileURL.path])
        }
        moved = true
    }

    private static func sanitizeBackupToken(_ text: String) -> String {
        let cleaned = text.map { ch -> Character in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "." || ch == "-") ? ch : "_"
        }
        let result = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "._-"))
        return result.isEmpty ? "unknown" : result
    }
}
