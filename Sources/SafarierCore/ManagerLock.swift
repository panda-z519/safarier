import Foundation

/// 图形管理器单实例锁：同一个工作目录同时只允许一个图形管理器进程运行，避免双开互相覆盖配置文件。
/// 与 `ProfileLock` 一样用 `flock` 实现，进程退出（含崩溃）时由内核自动释放。
public final class ManagerLock {
    public static let fileName = "manager.lock"

    public let fileURL: URL
    private var descriptor: Int32

    private init(fileURL: URL, descriptor: Int32) {
        self.fileURL = fileURL
        self.descriptor = descriptor
    }

    deinit {
        release()
    }

    public static func lockURL(in directory: URL) -> URL {
        directory.appendingPathComponent(fileName)
    }

    /// 已被其它图形管理器进程持有时抛 `ManagerLockError.alreadyRunning`。
    /// 遇到仅持共享锁查看状态的旧版本进程时会等待其释放。
    public static func acquire(in directory: URL) throws -> ManagerLock {
        try acquire(in: directory, whileWaiting: {})
    }

    static func acquire(in directory: URL, whileWaiting: () -> Void) throws -> ManagerLock {
        try LockFile.ensurePrivateDirectory(at: directory)
        let url = lockURL(in: directory)
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ManagerLockError.cannotOpen(url.path, errno) }
        let code = LockFile.lock(fd, isPassing: { false }, whileWaiting: whileWaiting)
        guard code == 0 else {
            close(fd)
            if code == EWOULDBLOCK {
                throw ManagerLockError.alreadyRunning(pid: readPID(at: url))
            }
            throw ManagerLockError.cannotLock(url.path, code)
        }
        // 清理前任管理器遗留的就绪标记，避免进程号被复用时误判已就绪。
        try? FileManager.default.removeItem(at: readyURL(in: directory))
        let pid = "\(getpid())\n"
        _ = ftruncate(fd, 0)
        _ = pid.withCString { write(fd, $0, strlen($0)) }
        return ManagerLock(fileURL: url, descriptor: fd)
    }

    /// 只检查不加锁，供浏览器进程或测试判断图形管理器是否在运行。
    public static func isHeld(in directory: URL) -> Bool {
        LockFile.isHeld(at: lockURL(in: directory))
    }

    /// 持有者写进锁文件的 pid；没被持有（或持有者还没写完）时返回 nil。
    public static func holderPID(in directory: URL) -> Int32? {
        guard isHeld(in: directory) else { return nil }
        return readPID(at: lockURL(in: directory))
    }

    /// 最近一次拿到该锁的进程 PID（无论当前是否仍持有），不触碰文件锁本身。
    public static func lastOwnerPID(in directory: URL) -> Int32? {
        readPID(at: lockURL(in: directory))
    }

    private static func readyURL(in directory: URL) -> URL {
        directory.appendingPathComponent("manager.ready")
    }

    /// 声明当前图形管理器已完成启动：界面已就绪且开始监听跨进程请求。
    /// 拿锁发生在启动最早期，不代表已就绪；使用独立标记文件以保持与旧版本读锁文件的兼容性。
    public func markReady() {
        guard descriptor >= 0 else { return }
        let directory = fileURL.deletingLastPathComponent()
        let target = Self.readyURL(in: directory)
        let temporary = directory.appendingPathComponent(".manager.ready.\(getpid()).\(UUID().uuidString).tmp")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        let payload = "\(getpid())\n"
        let written = payload.withCString { pointer -> Bool in
            let length = strlen(pointer)
            return write(fd, pointer, length) == length
        }
        _ = fchmod(fd, 0o600)
        close(fd)
        guard written, rename(temporary.path, target.path) == 0 else {
            unlink(temporary.path)
            return
        }
    }

    /// 当前持锁记录对应的、且已调用 `markReady()` 的管理器进程 PID（此后该进程可能已退出；过程不触碰文件锁）。
    public static func readyPID(in directory: URL) -> Int32? {
        guard let pid = readPID(at: readyURL(in: directory)), pid == lastOwnerPID(in: directory) else { return nil }
        return pid
    }

    public func release() {
        guard descriptor >= 0 else { return }
        flock(descriptor, LOCK_UN)
        close(descriptor)
        descriptor = -1
    }

    private static func readPID(at url: URL) -> Int32? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

public enum ManagerLockError: Error, Equatable {
    case alreadyRunning(pid: Int32?)
    case cannotOpen(String, Int32)
    case cannotLock(String, Int32)
}

/// 跨进程唤醒管理窗口的本机通知标识。
/// 通知 `object` 绑定规范化的工作目录路径，使 `SAFARIER_HOME` 隔离环境与单元测试不会误唤醒正式管理器。
public enum ManagerWakeup: Sendable {
    public static let notificationName = Notification.Name("sh.safarier.manager.reopen")
    /// 请求管理器弹出快速切换面板而非激活主窗口。
    public static let quickSwitcherNotificationName = Notification.Name("sh.safarier.manager.quick-switcher")
    /// 快速切换面板关闭（如按 Esc）时用于把焦点交回的发起进程 PID 键名。
    public static let requesterKey = "requester"

    public static func workspaceScope(for root: URL) -> String {
        root.resolvingSymlinksInPath().standardizedFileURL.path
    }
}
