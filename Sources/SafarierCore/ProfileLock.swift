import Foundation

/// 同一个 profile 同时只允许一个 Runner 进程：两个进程打开同一个持久 DataStore 会互相踩数据。
/// 用 `flock` 实现，进程退出（包括崩溃）时内核自动释放。
public final class ProfileLock {
    public enum Purpose: Sendable {
        /// 正常运行环境，直到 Runner 进程退出。
        case runner
        /// 清理崩溃 Runner 遗留的辅助进程（最多持续数秒）。
        case cleanup
    }

    public let fileURL: URL
    private var descriptor: Int32
    private let purpose: Purpose

    private init(fileURL: URL, descriptor: Int32, purpose: Purpose) {
        self.fileURL = fileURL
        self.descriptor = descriptor
        self.purpose = purpose
    }

    deinit {
        release()
    }

    /// 已被其它进程持有时抛 `ProfileLockError.alreadyRunning`。
    /// Runner 启动遇到清理锁时会等待其完成而不是直接失败；任何调用方遇到旧版仅持共享锁窥探状态的进程时也会等待。
    public static func acquire(profileID: UUID, in directory: URL, purpose: Purpose = .runner) throws -> ProfileLock {
        try acquire(profileID: profileID, in: directory, purpose: purpose, whileWaiting: {})
    }

    static func acquire(profileID: UUID, in directory: URL, purpose: Purpose, whileWaiting: () -> Void) throws -> ProfileLock {
        try LockFile.ensurePrivateDirectory(at: directory)
        let url = lockURL(for: profileID, in: directory)
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ProfileLockError.cannotOpen(url.path, errno) }
        let code = LockFile.lock(fd, isPassing: { purpose == .runner && !isRunnerRecorded(at: url) }, whileWaiting: whileWaiting)
        guard code == 0 else {
            close(fd)
            if code == EWOULDBLOCK { throw ProfileLockError.alreadyRunning(profileID) }
            throw ProfileLockError.cannotLock(url.path, code)
        }
        let pid = "\(getpid())" + (purpose == .cleanup ? cleanupMark : "") + "\n"
        _ = ftruncate(fd, 0)
        _ = pid.withCString { write(fd, $0, strlen($0)) }
        return ProfileLock(fileURL: url, descriptor: fd, purpose: purpose)
    }

    /// 只检查不加锁，判断锁是否被任意用途的排他持有者占用。
    public static func isHeld(profileID: UUID, in directory: URL) -> Bool {
        LockFile.isHeld(at: lockURL(for: profileID, in: directory))
    }

    /// 是否由 Runner 持锁。清理锁不计入运行中：环境仍允许被启动，只是会在拿锁时短暂等待清理完成。
    public static func isHeldByRunner(profileID: UUID, in directory: URL) -> Bool {
        isHeld(profileID: profileID, in: directory) && !isCleanupRecorded(at: lockURL(for: profileID, in: directory))
    }

    /// 是否正处于遗留进程清理持锁状态。
    public static func isHeldForCleanup(profileID: UUID, in directory: URL) -> Bool {
        isHeld(profileID: profileID, in: directory) && isCleanupRecorded(at: lockURL(for: profileID, in: directory))
    }

    private static let cleanupMark = " cleanup"

    /// 清理锁返回 false；若排他锁持有者刚拿到锁还没写明身份（文件为空或残留着已退出旧进程的 PID），同样返回 false。
    private static func isRunnerRecorded(at url: URL) -> Bool {
        guard let text = try? String(contentsOf: url, encoding: .utf8),
              let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 else { return false }
        return kill(pid, 0) == 0 || errno == EPERM
    }

    private static func isCleanupRecorded(at url: URL) -> Bool {
        (try? String(contentsOf: url, encoding: .utf8))?.contains(cleanupMark) == true
    }

    private static func lockURL(for profileID: UUID, in directory: URL) -> URL {
        directory.appendingPathComponent("\(profileID.uuidString).lock")
    }

    /// 持有者写进锁文件的 pid；没被持有（或为清理锁/持有者还没写完）时返回 nil。
    public static func holderPID(profileID: UUID, in directory: URL) -> Int32? {
        guard isHeld(profileID: profileID, in: directory) else { return nil }
        let url = lockURL(for: profileID, in: directory)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    public func release() {
        guard descriptor >= 0 else { return }
        // 清理锁释放前清空标记，避免下一任持锁者在写入自身 PID 前被误认为仍是清理状态。
        if purpose == .cleanup { _ = ftruncate(descriptor, 0) }
        flock(descriptor, LOCK_UN)
        close(descriptor)
        descriptor = -1
    }
}

public enum ProfileLockError: Error, Equatable {
    case alreadyRunning(UUID)
    case cannotOpen(String, Int32)
    case cannotLock(String, Int32)
}
