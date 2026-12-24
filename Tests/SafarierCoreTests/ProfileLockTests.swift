import XCTest
@testable import SafarierCore

final class ProfileLockTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("safarier-lock-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testSecondAcquireFailsUntilReleased() throws {
        let id = UUID()
        XCTAssertFalse(ProfileLock.isHeld(profileID: id, in: directory))

        let lock = try ProfileLock.acquire(profileID: id, in: directory)
        XCTAssertTrue(ProfileLock.isHeld(profileID: id, in: directory))
        XCTAssertThrowsError(try ProfileLock.acquire(profileID: id, in: directory)) {
            XCTAssertEqual($0 as? ProfileLockError, .alreadyRunning(id))
        }

        lock.release()
        XCTAssertFalse(ProfileLock.isHeld(profileID: id, in: directory))
        XCTAssertNoThrow(try ProfileLock.acquire(profileID: id, in: directory))
    }

    /// 图形管理器会频繁轮询全部环境与管理器锁；无论查多少次，非阻塞检锁绝不能短暂占用锁文件。
    func testLookingAtLocksNeverTakesThem() throws {
        let workspace = SafarierWorkspace(root: directory)
        let locks = workspace.locksDirectory
        let id = UUID()
        try ProfileLock.acquire(profileID: id, in: locks).release()
        try ManagerLock.acquire(in: locks).release()
        let watching = DispatchGroup()
        let deadline = Date().addingTimeInterval(0.5)
        for _ in 0..<3 {
            DispatchQueue.global().async(group: watching) {
                while Date() < deadline { _ = (workspace.isRunning(id), workspace.runnerPID(id), workspace.managerPID()) }
            }
        }
        // 直接用非阻塞 flock 测试，不经过 acquire 的等待逻辑，确保不存在瞬时碰撞。
        var refused = 0
        for url in [locks.appendingPathComponent("\(id.uuidString).lock"), ManagerLock.lockURL(in: locks)] {
            let fd = open(url.path, O_RDWR)
            XCTAssertGreaterThanOrEqual(fd, 0)
            defer { close(fd) }
            for _ in 0..<50_000 {
                if flock(fd, LOCK_EX | LOCK_NB) == 0 { flock(fd, LOCK_UN) } else { refused += 1 }
            }
        }
        watching.wait()
        XCTAssertEqual(refused, 0)
    }

    /// 旧版本管理器检查锁时会加共享锁；持续时间受机器负载影响，启动流程应识别出共享锁并等待其释放。
    func testStartWaitsForProcessThatOnlyLooks() throws {
        let id = UUID()
        let url = try ProfileLock.acquire(profileID: id, in: directory).fileURL
        let probe = open(url.path, O_RDONLY)
        XCTAssertEqual(flock(probe, LOCK_SH | LOCK_NB), 0)
        XCTAssertFalse(ProfileLock.isHeld(profileID: id, in: directory), "仅持共享锁查看不代表环境在运行")
        var attempts = 0
        let lock = try ProfileLock.acquire(profileID: id, in: directory, purpose: .runner) {
            attempts += 1
            if attempts == 10 { close(probe) }
        }
        lock.release()
        XCTAssertEqual(attempts, 10)
    }

    func testSecondRealStartIsRefusedAtOnce() throws {
        let id = UUID()
        let lock = try ProfileLock.acquire(profileID: id, in: directory)
        defer { lock.release() }
        XCTAssertThrowsError(try ProfileLock.acquire(profileID: id, in: directory, purpose: .runner) { XCTFail("真实运行中的环境不应等待") }) {
            XCTAssertEqual($0 as? ProfileLockError, .alreadyRunning(id))
        }
        XCTAssertTrue(ProfileLock.isHeldByRunner(profileID: id, in: directory))
    }

    /// 持锁进程在拿锁后、写入自身身份前，既可能是 Runner 也可能是清理任务，新启动应短暂等待。
    func testStartWaitsUntilOwnerSaysWhatItIs() throws {
        let id = UUID()
        let url = try ProfileLock.acquire(profileID: id, in: directory).fileURL
        let owner = open(url.path, O_RDWR)
        defer { close(owner) }
        XCTAssertEqual(flock(owner, LOCK_EX | LOCK_NB), 0)
        for leftover in ["", "999999\n"] { // 无效或已退出的旧进程号。
            try leftover.write(to: url, atomically: false, encoding: .utf8)
            var attempts = 0
            XCTAssertThrowsError(try ProfileLock.acquire(profileID: id, in: directory, purpose: .runner) {
                attempts += 1
                if attempts == 3 { try? "\(getpid())\n".write(to: url, atomically: false, encoding: .utf8) }
            }) {
                XCTAssertEqual($0 as? ProfileLockError, .alreadyRunning(id))
            }
            XCTAssertEqual(attempts, 3)
        }
    }

    func testStartWaitsForCleanupInsteadOfFailing() throws {
        let workspace = SafarierWorkspace(root: directory)
        let locks = workspace.locksDirectory
        let id = UUID()
        let cleanup = try ProfileLock.acquire(profileID: id, in: locks, purpose: .cleanup)
        XCTAssertFalse(workspace.isRunning(id), "清理期间不算运行中，不应拒绝启动")
        XCTAssertNil(workspace.runnerPID(id))
        XCTAssertTrue(ProfileLock.isHeldForCleanup(profileID: id, in: locks))
        var attempts = 0
        let runner = try ProfileLock.acquire(profileID: id, in: locks, purpose: .runner) {
            attempts += 1
            if attempts == 10 { cleanup.release() }
        }
        defer { runner.release() }
        XCTAssertEqual(attempts, 10)
        XCTAssertTrue(workspace.isRunning(id))
        XCTAssertFalse(ProfileLock.isHeldForCleanup(profileID: id, in: locks))
        XCTAssertEqual(workspace.runnerPID(id), getpid())
        XCTAssertThrowsError(try ProfileLock.acquire(profileID: id, in: locks, purpose: .cleanup) { XCTFail("清理任务不应等待正在运行的环境") },
                             "清理任务不应等待正在运行的环境")
    }

    func testDifferentProfilesDoNotBlockEachOther() throws {
        let a = try ProfileLock.acquire(profileID: UUID(), in: directory)
        let b = try ProfileLock.acquire(profileID: UUID(), in: directory)
        a.release()
        b.release()
    }

    func testManagerLockAcquireMutexPIDAndRelease() throws {
        let workspace = SafarierWorkspace(root: directory)
        XCTAssertFalse(workspace.isManagerRunning())
        XCTAssertNil(workspace.managerPID())

        let lock = try ManagerLock.acquire(in: workspace.locksDirectory)
        XCTAssertTrue(workspace.isManagerRunning())
        XCTAssertEqual(workspace.managerPID(), getpid())

        let attrs = try FileManager.default.attributesOfItem(atPath: lock.fileURL.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        XCTAssertThrowsError(try ManagerLock.acquire(in: workspace.locksDirectory)) {
            XCTAssertEqual($0 as? ManagerLockError, .alreadyRunning(pid: getpid()))
        }

        lock.release()
        XCTAssertFalse(workspace.isManagerRunning())
        XCTAssertNil(workspace.managerPID())

        let reacquired = try ManagerLock.acquire(in: workspace.locksDirectory)
        reacquired.release()
    }

    /// 旧版本浏览器查看管理器锁时会短暂加共享锁；新启动的管理器应等待共享锁释放，但遇到真实管理器时立即失败。
    func testManagerLockSurvivesAnotherProcessLookingAtIt() throws {
        let workspace = SafarierWorkspace(root: directory)
        try ManagerLock.acquire(in: workspace.locksDirectory).release()
        let probe = open(ManagerLock.lockURL(in: workspace.locksDirectory).path, O_RDONLY)
        XCTAssertGreaterThanOrEqual(probe, 0)
        XCTAssertEqual(flock(probe, LOCK_SH | LOCK_NB), 0)
        var attempts = 0
        let lock = try ManagerLock.acquire(in: workspace.locksDirectory) {
            attempts += 1
            if attempts == 10 { close(probe) }
        }
        defer { lock.release() }
        XCTAssertEqual(attempts, 10)
        XCTAssertThrowsError(try ManagerLock.acquire(in: workspace.locksDirectory) { XCTFail("遇到真实管理器不应等待") })
    }

    func testManagerIsReadyOnlyAfterItSaysSo() throws {
        let locks = SafarierWorkspace(root: directory).locksDirectory
        let first = try ManagerLock.acquire(in: locks)
        XCTAssertNil(ManagerLock.readyPID(in: locks), "刚拿锁时尚未完成界面初始化")
        first.markReady()
        XCTAssertEqual(ManagerLock.readyPID(in: locks), getpid())
        first.release()

        let second = try ManagerLock.acquire(in: locks)
        defer { second.release() }
        XCTAssertNil(ManagerLock.readyPID(in: locks), "即使进程号相同，重新拿锁后也必须重置就绪状态")
        second.markReady()
        try "4242\n".write(to: ManagerLock.lockURL(in: locks), atomically: false, encoding: .utf8)
        XCTAssertNil(ManagerLock.readyPID(in: locks), "锁文件记录已切换为其它进程时不再视为就绪")
    }

    /// 切换语言重启时旧管理器需要观察新实例是否已接管锁，因此释放后仍须可读且全程不能触碰锁。
    func testManagerLockLastOwnerIsReadWithoutTouchingLock() throws {
        let workspace = SafarierWorkspace(root: directory)
        XCTAssertNil(ManagerLock.lastOwnerPID(in: workspace.locksDirectory))

        let lock = try ManagerLock.acquire(in: workspace.locksDirectory)
        XCTAssertEqual(ManagerLock.lastOwnerPID(in: workspace.locksDirectory), getpid())
        lock.release()
        XCTAssertEqual(ManagerLock.lastOwnerPID(in: workspace.locksDirectory), getpid())

        try "4242\n".write(to: ManagerLock.lockURL(in: workspace.locksDirectory), atomically: false, encoding: .utf8)
        XCTAssertEqual(ManagerLock.lastOwnerPID(in: workspace.locksDirectory), 4242)
        try "".write(to: ManagerLock.lockURL(in: workspace.locksDirectory), atomically: false, encoding: .utf8)
        XCTAssertNil(ManagerLock.lastOwnerPID(in: workspace.locksDirectory), "新持锁者尚未写完 PID 时应返回 nil")
    }

    func testManagerLockDoesNotInterfereWithProfileLockOrCleanup() throws {
        let workspace = SafarierWorkspace(root: directory)
        let profileID = UUID()
        let managerLock = try ManagerLock.acquire(in: workspace.locksDirectory)
        defer { managerLock.release() }

        let profileLock = try ProfileLock.acquire(profileID: profileID, in: workspace.locksDirectory)
        XCTAssertTrue(workspace.isManagerRunning())
        XCTAssertTrue(workspace.isRunning(profileID))
        profileLock.release()

        workspace.removeRunnerArtifacts(for: profileID)
        XCTAssertTrue(workspace.isManagerRunning(), "清理环境残留文件不能误删管理器锁")
        XCTAssertTrue(FileManager.default.fileExists(atPath: managerLock.fileURL.path))
    }

    func testManagerWakeupScopeIsolatesDifferentWorkspaces() throws {
        let dirA = directory.appendingPathComponent("ws-a", isDirectory: true)
        let dirB = directory.appendingPathComponent("ws-b", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)

        let linkToA = directory.appendingPathComponent("ws-a-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkToA, withDestinationURL: dirA)

        let scopeA = ManagerWakeup.workspaceScope(for: dirA)
        let scopeB = ManagerWakeup.workspaceScope(for: dirB)
        let scopeLink = ManagerWakeup.workspaceScope(for: linkToA)

        XCTAssertNotEqual(scopeA, scopeB, "不同工作目录的唤醒隔离键必须互不相等")
        XCTAssertEqual(scopeA, scopeLink, "指向同一工作目录的符号链接应归一化到同一个隔离键")

        // 快速切换通知与配置变更同步通知独立于主唤醒通知，且复用同样的工作目录隔离规则。
        XCTAssertNotEqual(ManagerWakeup.quickSwitcherNotificationName, ManagerWakeup.notificationName)
        XCTAssertFalse(ManagerWakeup.requesterKey.isEmpty)
        XCTAssertNotEqual(ProfilesSyncNotification.notificationName, ManagerWakeup.notificationName)
        XCTAssertEqual(ProfilesSyncNotification.workspaceScope(for: dirA), scopeA)
        XCTAssertNotEqual(
            ProfilesSyncNotification.workspaceScope(for: dirA),
            ProfilesSyncNotification.workspaceScope(for: dirB)
        )
    }

    // MARK: - 回归：网络卷 .none 超时守卫、锁目录 0700、manager.ready 0600 与关闭后 markReady 防御

    /// 部分网络卷上 flock 返回 EWOULDBLOCK 但 F_GETLK 持续返回 .none，必须在短超时后退出而不是死循环。
    func testLockFileNoneHolderDoesNotSpinForever() {
        var fakeNow: TimeInterval = 100
        var waitCount = 0
        let code = LockFile.lock(
            -1,
            isPassing: { false },
            whileWaiting: {
                waitCount += 1
                fakeNow += 0.1
            },
            tryAcquire: { _ in EWOULDBLOCK },
            inspectHolder: { _ in .none },
            now: { fakeNow },
            sleepIntervalMicros: 0
        )
        XCTAssertEqual(code, EWOULDBLOCK)
        XCTAssertGreaterThan(waitCount, 0)
        XCTAssertLessThanOrEqual(waitCount, 10, "连续 .none 达到 0.5s 短超时即应退出，不得无限自旋")

        // 即使 .none 与 .observer 交替导致连续 .none 被重置，也必须受总 patience 上限保护而退出。
        var alternatingNow: TimeInterval = 200
        var alternatingWaits = 0
        let alternatingCode = LockFile.lock(
            -1,
            isPassing: { false },
            whileWaiting: {
                alternatingWaits += 1
                alternatingNow += 1.0
            },
            tryAcquire: { _ in EWOULDBLOCK },
            inspectHolder: { _ in alternatingWaits.isMultiple(of: 2) ? .none : .observer },
            now: { alternatingNow },
            sleepIntervalMicros: 0
        )
        XCTAssertEqual(alternatingCode, EWOULDBLOCK)
        XCTAssertLessThanOrEqual(alternatingWaits, 20)

        // 瞬时 .none（竞争窗口内释放）仍允许重试并成功拿到锁。
        var transientAttempts = 0
        let transientCode = LockFile.lock(
            -1,
            isPassing: { false },
            whileWaiting: {},
            tryAcquire: { _ in
                transientAttempts += 1
                return transientAttempts >= 3 ? 0 : EWOULDBLOCK
            },
            inspectHolder: { _ in .none },
            now: { 300 },
            sleepIntervalMicros: 0
        )
        XCTAssertEqual(transientCode, 0)
        XCTAssertEqual(transientAttempts, 3)
    }

    func testLocksDirectoryAndManagerReadyPermissionsAndPostReleaseMarkReadyGuard() throws {
        // 1. 新建 locks/ 目录权限为 0700，manager.ready 文件权限为 0600。
        let workspace = SafarierWorkspace(root: directory)
        let locksDir = workspace.locksDirectory
        let managerLock = try ManagerLock.acquire(in: locksDir)

        let dirPerms = (try FileManager.default.attributesOfItem(atPath: locksDir.path)[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(dirPerms, 0o700, "locks/ 目录权限必须收紧为 0700")

        managerLock.markReady()
        let readyURL = locksDir.appendingPathComponent("manager.ready")
        let readyPerms = (try FileManager.default.attributesOfItem(atPath: readyURL.path)[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(readyPerms, 0o600, "manager.ready 文件权限必须收紧为 0600")
        XCTAssertEqual(ManagerLock.readyPID(in: locksDir), getpid())

        // 2. 释放锁后 descriptor == -1，再次调用 markReady() 必须直接忽略，不得重新写入就绪标记。
        managerLock.release()
        try FileManager.default.removeItem(at: readyURL)
        managerLock.markReady()
        XCTAssertFalse(FileManager.default.fileExists(atPath: readyURL.path), "已释放的 ManagerLock 不得再写入 manager.ready")
        XCTAssertNil(ManagerLock.readyPID(in: locksDir))

        // 3. 存量宽松权限（0755）目录在 ProfileLock / ManagerLock 拿锁时同样会被收紧为 0700。
        let legacyLocksDir = directory.appendingPathComponent("legacy-locks", isDirectory: true)
        try FileManager.default.createDirectory(at: legacyLocksDir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: legacyLocksDir.path)

        let profileLock = try ProfileLock.acquire(profileID: UUID(), in: legacyLocksDir)
        defer { profileLock.release() }
        let tightenedPerms = (try FileManager.default.attributesOfItem(atPath: legacyLocksDir.path)[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(tightenedPerms, 0o700, "ProfileLock 应将既有 locks/ 目录权限收紧为 0700")
    }
}
