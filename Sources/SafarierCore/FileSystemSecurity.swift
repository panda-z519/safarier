import Foundation
import Darwin

/// 文件系统安全校验与私有原子写入错误。
public enum FileSystemSecurityError: Error, Equatable, Sendable {
    case notADirectory(String)
    case directoryEnumerationFailed(String)
    case symlinkEscape(String)
}

/// 全仓库统一的文件系统边界安全校验、权限识别与私有原子 I/O 工具。
public enum FileSystemSecurity: Sendable {
    /// 校验候选路径解析符号链接并标准化后，是否严格位于 `root` 的规范化根目录之内（含根目录自身）。
    public static func isWithinCanonicalRoot(_ candidate: URL, root: URL) -> Bool {
        let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
        let canonicalCandidate = candidate.resolvingSymlinksInPath().standardizedFileURL.path
        return canonicalCandidate == canonicalRoot || canonicalCandidate.hasPrefix(rootPrefix)
    }

    /// 递归遍历目录树，拦截任何逃逸到 `root` 之外的文件路径或符号链接（含绝对链接、相对 `..` 链接及悬空链接）。
    public static func validateDirectoryTreeNoEscapingSymlinks(
        at root: URL,
        fileManager: FileManager = .default
    ) throws {
        var isRootDir: ObjCBool = false
        guard fileManager.fileExists(atPath: root.path, isDirectory: &isRootDir), isRootDir.boolValue else {
            throw FileSystemSecurityError.notADirectory(root.path)
        }

        let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL
        let rootPath = canonicalRoot.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"

        guard let enumerator = fileManager.enumerator(
            at: canonicalRoot,
            includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey],
            options: []
        ) else {
            throw FileSystemSecurityError.directoryEnumerationFailed(canonicalRoot.path)
        }

        for case let itemURL as URL in enumerator {
            let resourceValues = try itemURL.resourceValues(forKeys: [.isSymbolicLinkKey])
            guard isWithinCanonicalRoot(itemURL, root: canonicalRoot) else {
                throw FileSystemSecurityError.symlinkEscape(itemURL.path)
            }

            if resourceValues.isSymbolicLink == true {
                let destination = try fileManager.destinationOfSymbolicLink(atPath: itemURL.path)
                guard !destination.isEmpty, !destination.contains("\0") else {
                    throw FileSystemSecurityError.symlinkEscape(itemURL.path)
                }

                if destination.hasPrefix("/") {
                    let lexicalTarget = URL(fileURLWithPath: destination).standardizedFileURL
                    guard lexicalTarget.path == rootPath || lexicalTarget.path.hasPrefix(rootPrefix),
                          isWithinCanonicalRoot(lexicalTarget, root: canonicalRoot) else {
                        throw FileSystemSecurityError.symlinkEscape(itemURL.path)
                    }
                } else {
                    let parentCanonical = itemURL.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
                    let combinedLexical = parentCanonical.appendingPathComponent(destination).standardizedFileURL
                    guard combinedLexical.path == rootPath || combinedLexical.path.hasPrefix(rootPrefix),
                          isWithinCanonicalRoot(combinedLexical, root: canonicalRoot) else {
                        throw FileSystemSecurityError.symlinkEscape(itemURL.path)
                    }
                }
            }
        }
    }

    /// 判断错误（含底层 `NSUnderlyingErrorKey` 链）是否为文件读取/访问权限被拒绝（TCC / EPERM / EACCES）。
    public static func isPermissionDeniedError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain,
           nsError.code == CocoaError.fileReadNoPermission.rawValue
            || nsError.code == CocoaError.fileWriteNoPermission.rawValue {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain,
           nsError.code == Int(EPERM) || nsError.code == Int(EACCES) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isPermissionDeniedError(underlying)
        }
        return false
    }

    /// 确保目标路径存在且为目录，同时将其权限收紧为 `0700`。
    public static func ensurePrivateDirectory(
        _ url: URL,
        fileManager: FileManager = .default
    ) throws {
        var isDir: ObjCBool = false
        if fileManager.fileExists(atPath: url.path, isDirectory: &isDir) {
            guard isDir.boolValue else {
                throw FileSystemSecurityError.notADirectory(url.path)
            }
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            return
        }
        try fileManager.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        // 显式加固末级目录权限，防止进程 umask 或已存在中间目录导致权限偏宽。
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    /// 以 `0700` 父目录 + `0600` 同目录临时文件 + `rename` 原子写入敏感文件，避免写入瞬间泄露权限或留下半截文件。
    public static func writePrivateAtomically(
        _ data: Data,
        to fileURL: URL,
        fileManager: FileManager = .default
    ) throws {
        let directory = fileURL.deletingLastPathComponent()
        try ensurePrivateDirectory(directory, fileManager: fileManager)

        let temporary = directory.appendingPathComponent(".\(fileURL.lastPathComponent).\(UUID().uuidString).tmp")
        var moved = false
        defer {
            if !moved {
                try? fileManager.removeItem(at: temporary)
            }
        }

        guard fileManager.createFile(
            atPath: temporary.path,
            contents: data,
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: temporary.path])
        }

        guard rename(temporary.path, fileURL.path) == 0 else {
            let code = errno
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(code),
                userInfo: [NSFilePathErrorKey: fileURL.path]
            )
        }
        moved = true
    }
}
