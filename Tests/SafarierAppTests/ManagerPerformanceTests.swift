import XCTest
import Combine
import Darwin
@testable import SafarierCore
@testable import SafarierNetwork
@testable import Safarier

@MainActor
final class ManagerPerformanceTests: XCTestCase {
    func testOrphanCleanupKeepsMainActorResponsiveAndDoesNotAppearAsRunner() async throws {
        try await checkQueuedLaunch(editDuringCleanup: false)
    }

    func testQueuedLaunchRejectsDraftCreatedDuringCleanup() async throws {
        try await checkQueuedLaunch(editDuringCleanup: true)
    }

    private func checkQueuedLaunch(editDuringCleanup: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("manager-perf-\(UUID())")
        let workspace = SafarierWorkspace(root: root)
        let profile = Profile(name: "orphan", mode: .ephemeral)
        try workspace.profiles.insert(profile)
        defer { try? FileManager.default.removeItem(at: root) }

        // exec 保留被忽略的 SIGTERM；使用本次测试创建的进程，不依赖 sing-box。
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "trap '' TERM; exec /bin/sleep 30"]
        try process.run()
        defer {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
        }
        let readyDeadline = Date().addingTimeInterval(5)
        while SingboxProcessManager.processIdentity(of: process.processIdentifier)?.executablePath.hasSuffix("/sleep") != true,
              Date() < readyDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let identity = try XCTUnwrap(SingboxProcessManager.processIdentity(of: process.processIdentifier))
        XCTAssertTrue(identity.executablePath.hasSuffix("/sleep"))
        let directory = workspace.singboxDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let config = SingboxProcessManager.configurationFileURL(for: profile.id, in: directory)
        let pidFile = SingboxProcessManager.pidFileURL(for: profile.id, in: directory)
        let record = SingboxProcessManager.ProcessRecord(pid: process.processIdentifier, identity: identity,
                                                        configurationPath: config.standardizedFileURL.path)
        try Data().write(to: config)
        try JSONEncoder().encode(record).write(to: pidFile)

        let started = Date()
        let model = ManagerModel(workspace: workspace)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1, "初始化不等待两秒清理")
        let lockDeadline = Date().addingTimeInterval(1)
        func isCleaningUp() -> Bool { ProfileLock.isHeldForCleanup(profileID: profile.id, in: workspace.locksDirectory) }
        while !isCleaningUp(), Date() < lockDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(isCleaningUp(), "清理仍在后台持锁等待进程退出")
        XCTAssertFalse(workspace.isRunning(profile.id))
        XCTAssertNil(workspace.runnerPID(profile.id))
        XCTAssertTrue(process.isRunning)
        for _ in 0..<3 { model.refreshRunningState() }
        XCTAssertFalse(model.running.contains(profile.id), "清理锁不能误认成 Runner")
        XCTAssertLessThan(Date().timeIntervalSince(started), 1, "清理期间主线程还能刷新状态")
        XCTAssertTrue(isCleaningUp(), "清理仍在后台持锁期间主线程保持响应")

        model.launch(profile)
        XCTAssertEqual(model.runState(profile.id), .starting, "清理期间启动只排队，不争抢锁")
        XCTAssertNil(model.message)
        // 等待期间新建草稿或外部删除环境，都不应再拉起 Runner。
        if editDuringCleanup {
            model.editor(for: profile).values.name = "Unsaved draft"
        } else {
            try workspace.profiles.delete(id: profile.id)
            model.reload()
        }

        let finishedDeadline = Date().addingTimeInterval(5)
        while FileManager.default.fileExists(atPath: pidFile.path), Date() < finishedDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        process.waitUntilExit()
        XCTAssertEqual(process.terminationReason, .uncaughtSignal)
        XCTAssertEqual(process.terminationStatus, SIGKILL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pidFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: config.path))
        XCTAssertFalse(workspace.isRunning(profile.id), "清理完成后释放锁")
        let launchDeadline = Date().addingTimeInterval(1)
        while model.starting.contains(profile.id), Date() < launchDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(model.starting.contains(profile.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.runnerLogURL(for: profile.id).path))
        if editDuringCleanup {
            XCTAssertNotNil(model.message)
            XCTAssertTrue(model.editor(for: profile).hasChanges)
            XCTAssertEqual(try workspace.profiles.record(id: profile.id), profile)
        } else {
            XCTAssertNil(model.message)
        }
    }

    func testLogTailIsBoundedAndRespectsLaunchOffset() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("log-tail-\(UUID())")
        defer { try? FileManager.default.removeItem(at: url) }
        let previous = Data("上次运行的日志\n".utf8)
        let current = "第一行\n第二行\n第三行\n"
        try (previous + Data(current.utf8)).write(to: url)
        XCTAssertEqual(ManagerModel.logTail(url, from: UInt64(previous.count), maxLines: 2), "第二行\n第三行")
        XCTAssertNil(ManagerModel.logTail(url, from: UInt64(previous.count + current.utf8.count)))
        XCTAssertNil(ManagerModel.logTail(url, from: UInt64.max))
        XCTAssertNil(ManagerModel.logTail(url, from: 0, maxLines: 0))

        let hugeLine = String(repeating: "中", count: 100_000)
        try Data((hugeLine + "\n最后错误\n").utf8).write(to: url)
        XCTAssertEqual(ManagerModel.logTail(url, from: 0), "最后错误", "截断的首行不混入诊断")
        try Data(hugeLine.utf8).write(to: url)
        let tail = try XCTUnwrap(ManagerModel.logTail(url, from: 0))
        XCTAssertLessThanOrEqual(tail.utf8.count, 64 * 1024 + 3, "没有换行的日志也受字节预算限制")
        XCTAssertTrue(tail.hasSuffix("中"), "截到 UTF-8 字符中间仍保留后续文本")
    }

    func testBackgroundRefreshAndReloadFor100ProfilesSkipRedundantDecodesAndStayNonBlocking() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("manager-s6-perf-\(UUID())")
        let workspace = SafarierWorkspace(root: root)
        defer { try? FileManager.default.removeItem(at: root) }

        let group = ProfileGroup(name: "Batch", color: .blue)
        try workspace.profileGroups.insert(group)
        let proxy = ProxySettings(name: "Proxy", kind: .socks5, host: "127.0.0.1", port: 1080)
        try workspace.proxies.insert(proxy)
        let subscription = Subscription(
            name: "Sub",
            url: URL(string: "https://example.com/sub")!,
            nodes: [SubscriptionNode(name: "N1", type: .vless, server: "198.51.100.1", serverPort: 443, uuid: UUID().uuidString)]
        )
        try workspace.subscriptions.insert(subscription)

        var createdProfiles: [Profile] = []
        createdProfiles.reserveCapacity(100)
        for index in 0..<100 {
            createdProfiles.append(Profile(name: "Env-\(index)", mode: .persistent, groupID: group.id))
        }
        try workspace.profiles.mutateAll { $0 = createdProfiles }

        let model = ManagerModel(workspace: workspace, syncInitialLocalNetworkSnapshot: true)
        XCTAssertEqual(model.profiles.count, 100)

        var modelChangeCount = 0
        let cancellable = model.objectWillChange.sink { _ in
            modelChangeCount += 1
        }
        defer { cancellable.cancel() }

        JSONDocumentSnapshotCache.resetMetrics()

        // 连续触发多轮后台刷新与锁扫描：发起瞬间在主线程非阻塞完成，且未改盘不触发多余解码和广播。
        let start = Date()
        var refreshTasks: [Task<Void, Never>] = []
        var reloadTasks: [Task<Void, Never>] = []
        for _ in 0..<3 {
            if let task = model.refreshRunningStateInBackground() {
                refreshTasks.append(task)
            }
            reloadTasks.append(model.reloadInBackground())
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.25, "发起后台刷新不应阻塞主线程")

        for task in refreshTasks { await task.value }
        for task in reloadTasks { await task.value }

        XCTAssertEqual(modelChangeCount, 0, "磁盘文件与运行状态未变化时，后台刷新不应触发多余 objectWillChange")
        XCTAssertEqual(JSONDocumentSnapshotCache.decodeCount(for: root.appendingPathComponent("profiles.json")), 0)
        XCTAssertEqual(JSONDocumentSnapshotCache.decodeCount(for: root.appendingPathComponent("profile-groups.json")), 0)
        XCTAssertEqual(JSONDocumentSnapshotCache.decodeCount(for: root.appendingPathComponent("proxies.json")), 0)
        XCTAssertEqual(JSONDocumentSnapshotCache.decodeCount(for: root.appendingPathComponent("subscriptions.json")), 0)

        // 外部进程写入新环境后，仅变动文件重新解码 1 次，其余未变文件仍命中缓存。
        let added = Profile(name: "Env-100", mode: .ephemeral, groupID: group.id)
        try workspace.profiles.insert(added)
        await model.reloadInBackground().value

        XCTAssertEqual(model.profiles.count, 101)
        XCTAssertEqual(model.profiles.last?.id, added.id)
        XCTAssertEqual(modelChangeCount, 1)
        XCTAssertEqual(JSONDocumentSnapshotCache.decodeCount(for: root.appendingPathComponent("profiles.json")), 1)
        XCTAssertEqual(JSONDocumentSnapshotCache.decodeCount(for: root.appendingPathComponent("profile-groups.json")), 0)
        XCTAssertEqual(JSONDocumentSnapshotCache.decodeCount(for: root.appendingPathComponent("proxies.json")), 0)
        XCTAssertEqual(JSONDocumentSnapshotCache.decodeCount(for: root.appendingPathComponent("subscriptions.json")), 0)
    }

    func testBackgroundReloadStaleSnapshotDoesNotOverwriteNewSave() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("manager-s6-stale-\(UUID())")
        let workspace = SafarierWorkspace(root: root)
        defer { try? FileManager.default.removeItem(at: root) }

        var target = Profile(name: "Initial Name", mode: .persistent)
        var initialProfiles = [target]
        for index in 1..<100 {
            initialProfiles.append(Profile(name: "Env-\(index)", mode: .persistent))
        }
        try workspace.profiles.mutateAll { $0 = initialProfiles }

        let model = ManagerModel(workspace: workspace, syncInitialLocalNetworkSnapshot: true)
        XCTAssertEqual(model.profile(target.id)?.name, "Initial Name")

        // 先发起后台重载读取旧盘面，紧接着用户执行本地保存新配置；旧后台快照即使稍后完成也必须因代次过期被丢弃。
        let staleReloads = (0..<4).map { _ in model.reloadInBackground() }
        target.name = "Edited After Reload"
        try model.save(target, isNew: false)

        for task in staleReloads {
            await task.value
        }

        XCTAssertEqual(model.profile(target.id)?.name, "Edited After Reload")
        XCTAssertEqual(try workspace.profiles.record(id: target.id)?.name, "Edited After Reload")
    }
}
