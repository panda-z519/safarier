import Darwin
import Foundation
import os

/// 统一跨进程 `flock` 与进程内互斥的文件锁工具。
/// - 独立锁文件不随解锁删除（避免原子替换改写 inode 导致跨进程锁失效）；
/// - 写锁（`exclusive == true` 或 `createIfMissing == true`）在目录加固、`open()` 或 `flock()` 失败时显式抛出错误，严禁静默无锁放行；
/// - 纯只读共享锁（`exclusive == false && createIfMissing == false`）在锁文件尚不存在时绝不创建父目录或锁文件。
public final class AdvisoryFileLock: @unchecked Sendable {
    private final class WeakLockBox: @unchecked Sendable {
        weak var lock: NSLock?
        init(_ lock: NSLock) { self.lock = lock }
    }

    /// 进程内按规范化锁文件路径共享同一把 `NSLock`，保证同进程多个句柄/值副本严格串行且自动回收无泄漏。
    private static let lockRegistry = OSAllocatedUnfairLock<[String: WeakLockBox]>(initialState: [:])

    public let lockURL: URL
    private let fileManager: FileManager
    private let inProcessLock: NSLock

    public init(lockURL: URL, fileManager: FileManager = .default) {
        self.lockURL = lockURL.standardizedFileURL
        self.fileManager = fileManager
        let key = Self.registryKey(for: self.lockURL)
        self.inProcessLock = Self.lockRegistry.withLock { table in
            if let existing = table[key]?.lock {
                return existing
            }
            if table.count > 256 {
                table = table.filter { $0.value.lock != nil }
            }
            let created = NSLock()
            table[key] = WeakLockBox(created)
            return created
        }
    }

    /// 在进程内互斥与跨进程 `flock` 双重保护下执行临界区。
    /// - Parameters:
    ///   - exclusive: 为 `true` 时申请独占写锁（`LOCK_EX`），为 `false` 时申请共享读锁（`LOCK_SH`）。
    ///   - createIfMissing: 为 `true` 时确保父目录权限 `0700` 并按 `0600` 创建/加固锁文件；
    ///     为 `false` 且 `exclusive == false` 时，若锁文件尚不存在则仅持进程内锁执行，不创建文件。
    @discardableResult
    public func withLock<T>(
        exclusive: Bool = true,
        createIfMissing: Bool = true,
        _ body: () throws -> T
    ) throws -> T {
        inProcessLock.lock()
        defer { inProcessLock.unlock() }

        let fd = try openLockDescriptor(exclusive: exclusive, createIfMissing: createIfMissing)
        guard fd >= 0 else {
            return try body()
        }
        defer { close(fd) }

        let mode = exclusive ? LOCK_EX : LOCK_SH
        while flock(fd, mode) != 0 {
            let code = errno
            if code == EINTR { continue }
            throw posixError(code)
        }
        defer { _ = flock(fd, LOCK_UN) }

        return try body()
    }

    // MARK: - 内部实现

    private func openLockDescriptor(exclusive: Bool, createIfMissing: Bool) throws -> Int32 {
        if createIfMissing {
            try FileSystemSecurity.ensurePrivateDirectory(
                lockURL.deletingLastPathComponent(),
                fileManager: fileManager
            )
            let fd = open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
            guard fd >= 0 else {
                throw posixError(errno)
            }
            if fchmod(fd, 0o600) != 0 {
                let code = errno
                close(fd)
                throw posixError(code)
            }
            return fd
        }

        let flags = exclusive ? (O_RDWR | O_CLOEXEC) : (O_RDONLY | O_CLOEXEC)
        let fd = open(lockURL.path, flags)
        if fd < 0 {
            let code = errno
            // 纯只读共享锁且锁文件尚未创建时保持零副作用，不创建锁文件也不报错。
            if !exclusive && (code == ENOENT || code == ENOTDIR) {
                return -1
            }
            throw posixError(code)
        }
        return fd
    }

    private func posixError(_ code: Int32) -> NSError {
        NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(code),
            userInfo: [NSFilePathErrorKey: lockURL.path]
        )
    }

    private static func registryKey(for url: URL) -> String {
        let canonicalParent = url.deletingLastPathComponent()
            .resolvingSymlinksInPath()
            .standardizedFileURL
        return canonicalParent.appendingPathComponent(url.lastPathComponent).path
    }
}
