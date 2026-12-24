import Foundation

enum LockFile {
    enum Holder {
        case none
        /// 共享锁：仅在窥探锁状态的进程（旧版图形管理器或浏览器会在检查瞬间加共享锁）。
        case observer
        /// 排他锁：真正持有该锁的进程。
        case owner
        /// 所在卷无法通过 `F_GETLK` 回答锁状态（部分网络卷）。
        case unknown
    }

    /// 直接向内核查询锁状态，不尝试抢锁：若检查时临时持锁，恰好在此时启动的新进程会误判已有实例在运行而退出。
    /// 在 macOS 上，`fcntl(F_GETLK)` 同样会报告由 `flock` 持有的锁。
    static func holder(of fd: Int32) -> Holder {
        var query = flock()
        query.l_type = Int16(F_WRLCK)
        query.l_whence = Int16(SEEK_SET)
        guard fcntl(fd, F_GETLK, &query) == 0 else { return .unknown }
        switch Int32(query.l_type) {
        case F_UNLCK: return .none
        case F_RDLCK: return .observer
        default: return .owner
        }
    }

    /// 是否有进程持有排他锁。仅靠比对锁文件里的 PID 不够可靠，因为崩溃后会残留且 PID 可能被系统复用。
    static func isHeld(at url: URL) -> Bool {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        switch holder(of: fd) {
        case .none, .observer: return false
        case .owner: return true
        case .unknown:
            if flock(fd, LOCK_SH | LOCK_NB) == 0 {
                flock(fd, LOCK_UN)
                return false
            }
            return errno == EWOULDBLOCK
        }
    }

    /// 针对短暂持锁者（旧版窥探者、清理锁、尚未写完标记的新持锁者）的等待上限，而非用于按耗时区分持锁类型。
    static let patience: TimeInterval = 15

    /// `F_GETLK` 无法识别锁状态或持续返回 `.none`（部分网络卷上 `flock` 与 `F_GETLK` 语义不一致）时的短超时上限。
    static let uncertainPatience: TimeInterval = 0.5

    /// 确保锁目录存在且权限收紧为仅当前用户可访问（`0700`），同时覆盖新建目录与旧版存量目录。
    static func ensurePrivateDirectory(at directory: URL) throws {
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        _ = chmod(directory.path, 0o700)
    }

    /// 尝试获取排他锁：成功返回 0，失败返回对应错误码（被其它进程持有时返回 `EWOULDBLOCK`）。
    ///
    /// 是否等待由“谁持有锁”决定，而非按耗时猜测：在负载高的 Mac 上，一个瞬时共享锁也可能持续一秒左右。
    /// - Parameters:
    ///   - isPassing: 排他锁持有者是否即将释放（如清理锁），或尚未在文件中写明自身身份。
    ///   - whileWaiting: 每次休眠前回调，供测试确定性地推进状态。
    static func lock(
        _ fd: Int32,
        isPassing: () -> Bool,
        whileWaiting: () -> Void,
        tryAcquire: (Int32) -> Int32 = { flock($0, LOCK_EX | LOCK_NB) == 0 ? 0 : errno },
        inspectHolder: (Int32) -> Holder = { holder(of: $0) },
        now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        sleepIntervalMicros: useconds_t = 10_000
    ) -> Int32 {
        let start = now()
        var noneSince: TimeInterval?
        while true {
            let code = tryAcquire(fd)
            if code == 0 { return 0 }
            guard code == EWOULDBLOCK else { return code }
            let current = now()
            let waited = current - start
            switch inspectHolder(fd) {
            case .none:
                if waited > patience { return code }
                let since = noneSince ?? current
                noneSince = since
                if current - since > uncertainPatience { return code }
            case .observer:
                noneSince = nil
                if waited > patience { return code }
            case .owner:
                noneSince = nil
                if !isPassing() || waited > patience { return code }
            case .unknown:
                noneSince = nil
                if waited > uncertainPatience { return code }
            }
            whileWaiting()
            if sleepIntervalMicros > 0 { usleep(sleepIntervalMicros) }
        }
    }
}
