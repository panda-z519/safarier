import Darwin
import Foundation
import XCTest
import os
@testable import SafarierCore

final class JSONDocumentStoreCacheTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        JSONDocumentSnapshotCache.invalidateAll()
        JSONDocumentSnapshotCache.resetMetrics()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("JSONDocumentStoreCacheTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        JSONDocumentSnapshotCache.invalidateAll()
        JSONDocumentSnapshotCache.resetMetrics()
        if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
        directory = nil
    }

    // MARK: - S1：文件指纹缓存与即时失效

    func testS1_Repeated500NodeSubscriptionLoadsDecodeOnlyOnce() throws {
        let subscriptionURL = directory.appendingPathComponent("subscriptions.json")
        let nodes = (0..<500).map { index in
            SubscriptionNode(
                name: "Node-\(index)",
                type: .vless,
                server: "node-\(index).example.invalid",
                serverPort: 443,
                uuid: UUID().uuidString,
                tls: true
            )
        }
        let subscription = Subscription(
            name: "Benchmark Sub",
            url: URL(string: "https://example.invalid/sub.txt")!,
            nodes: nodes
        )

        try SafarierWorkspace(root: directory).subscriptions.insert(subscription)
        JSONDocumentSnapshotCache.resetMetrics()

        for iteration in 0..<50 {
            // 模拟 SafarierWorkspace 每次访问 .subscriptions 都新建 Repository 与 JSONDocumentStore 实例。
            let loaded = try SafarierWorkspace(root: directory).subscriptions.all()
            XCTAssertEqual(loaded, [subscription], "第 \(iteration) 次读取数据不一致")
        }

        XCTAssertEqual(JSONDocumentSnapshotCache.decodeCount(for: subscriptionURL), 1)
        XCTAssertEqual(JSONDocumentSnapshotCache.cacheHitCount(for: subscriptionURL), 49)
    }

    func testNewStoreInstancesAndSymlinkedPathsShareProcessCache() throws {
        let realDir = directory.appendingPathComponent("real", isDirectory: true)
        let linkDir = directory.appendingPathComponent("alias")
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: realDir)

        let realFile = realDir.appendingPathComponent("profiles.json")
        let aliasFile = linkDir.appendingPathComponent("profiles.json")
        let profile = Profile(name: "Alpha", mode: .persistent, languages: ["en-US"])

        try JSONDocumentStore<Profile>(fileURL: realFile, privateFile: true).save([profile])
        JSONDocumentSnapshotCache.resetMetrics()

        XCTAssertEqual(try JSONDocumentStore<Profile>(fileURL: realFile, privateFile: true).load(), [profile])
        for _ in 0..<5 {
            let loaded = try JSONDocumentStore<Profile>(fileURL: aliasFile, privateFile: true).load()
            XCTAssertEqual(loaded, [profile])
        }

        XCTAssertEqual(JSONDocumentSnapshotCache.decodeCount(for: realFile), 1)
        XCTAssertEqual(JSONDocumentSnapshotCache.decodeCount(for: aliasFile), 1)
        XCTAssertEqual(JSONDocumentSnapshotCache.cacheHitCount(for: realFile), 5)
        XCTAssertEqual(JSONDocumentSnapshotCache.cacheHitCount(for: aliasFile), 5)
    }

    func testExternalAtomicReplaceInPlaceOverwriteAndDeleteInvalidateCache() throws {
        let fileURL = directory.appendingPathComponent("proxies.json")
        let initial = ProxySettings(name: "P1", kind: .httpConnect, host: "198.51.100.10", port: 8080)
        try JSONDocumentStore<ProxySettings>(fileURL: fileURL, privateFile: true).save([initial])
        JSONDocumentSnapshotCache.resetMetrics()

        let store = JSONDocumentStore<ProxySettings>(fileURL: fileURL, privateFile: true)
        XCTAssertEqual(try store.load(), [initial])
        XCTAssertEqual(try store.load(), [initial])
        XCTAssertEqual(JSONDocumentSnapshotCache.decodeCount(for: fileURL), 1)
        XCTAssertEqual(JSONDocumentSnapshotCache.cacheHitCount(for: fileURL), 1)

        // 1. 外部进程原子替换（修改 inode 与内容）
        let replaced = ProxySettings(id: initial.id, name: "P2", kind: .httpConnect, host: "198.51.100.20", port: 8081)
        let replacedData = try JSONDocumentStore<ProxySettings>.encode([replaced])
        let staged = directory.appendingPathComponent("proxies.staged.json")
        try replacedData.write(to: staged)
        _ = try FileManager.default.replaceItemAt(fileURL, withItemAt: staged)

        XCTAssertEqual(try store.load(), [replaced])
        XCTAssertEqual(JSONDocumentSnapshotCache.decodeCount(for: fileURL), 2)

        // 2. 外部进程原地覆写（保留相同 inode，甚至保持完全相同的字节长度）
        var stBefore = Darwin.stat()
        XCTAssertEqual(stat(fileURL.path, &stBefore), 0)

        let overwritten = ProxySettings(id: initial.id, name: "P3", kind: .httpConnect, host: "198.51.100.30", port: 8082)
        let overwrittenData = try JSONDocumentStore<ProxySettings>.encode([overwritten])
        XCTAssertEqual(overwrittenData.count, replacedData.count, "等长原地覆写也必须依赖 mtime/ctime 指纹失效")
        // 避免同纳秒极端巧合，等待 2ms 确保时间戳前进，但保持相同 inode 原地重写
        Thread.sleep(forTimeInterval: 0.002)
        let fd = open(fileURL.path, O_WRONLY | O_TRUNC)
        XCTAssertGreaterThanOrEqual(fd, 0)
        try overwrittenData.withUnsafeBytes { rawBuffer in
            var remaining = rawBuffer.count
            var offset = 0
            while remaining > 0 {
                let written = write(fd, rawBuffer.baseAddress!.advanced(by: offset), remaining)
                if written < 0 {
                    close(fd)
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                remaining -= written
                offset += written
            }
        }
        close(fd)

        var stAfter = Darwin.stat()
        XCTAssertEqual(stat(fileURL.path, &stAfter), 0)
        XCTAssertEqual(stBefore.st_ino, stAfter.st_ino)

        XCTAssertEqual(try store.load(), [overwritten])
        XCTAssertEqual(JSONDocumentSnapshotCache.decodeCount(for: fileURL), 3)

        // 3. 外部删除文件后立即返回空列表
        try FileManager.default.removeItem(at: fileURL)
        XCTAssertEqual(try store.load(), [])
        XCTAssertEqual(JSONDocumentSnapshotCache.decodeCount(for: fileURL), 3)

        // 4. 文件重新出现后可正常解码并继续缓存
        let recreated = ProxySettings(name: "P4", kind: .socks5, host: "198.51.100.40", port: 1080)
        try JSONDocumentStore<ProxySettings>.encode([recreated]).write(to: fileURL, options: .atomic)
        XCTAssertEqual(try store.load(), [recreated])
        XCTAssertEqual(try store.load(), [recreated])
        XCTAssertEqual(JSONDocumentSnapshotCache.decodeCount(for: fileURL), 4)
        XCTAssertEqual(JSONDocumentSnapshotCache.cacheHitCount(for: fileURL), 2)
    }

    func testSaveInvalidatesCacheAndNextLoadDecodesLatest() throws {
        let fileURL = directory.appendingPathComponent("profiles.json")
        let store = JSONDocumentStore<Profile>(fileURL: fileURL, privateFile: true)
        let first = Profile(name: "First", mode: .ephemeral)
        let second = Profile(name: "Second", mode: .persistent)

        try store.save([first])
        XCTAssertEqual(try store.load(), [first])
        XCTAssertEqual(try store.load(), [first])
        XCTAssertEqual(JSONDocumentSnapshotCache.decodeCount(for: fileURL), 1)
        XCTAssertEqual(JSONDocumentSnapshotCache.cacheHitCount(for: fileURL), 1)

        try store.save([second])
        XCTAssertEqual(try store.load(), [second])
        XCTAssertEqual(try store.load(), [second])
        XCTAssertEqual(JSONDocumentSnapshotCache.decodeCount(for: fileURL), 2)
        XCTAssertEqual(JSONDocumentSnapshotCache.cacheHitCount(for: fileURL), 2)
    }

    func testCorruptedFileAndUnsupportedVersionAreNotCached() throws {
        let fileURL = directory.appendingPathComponent("profiles.json")
        let store = JSONDocumentStore<Profile>(fileURL: fileURL, privateFile: true)
        let valid = Profile(name: "Valid", mode: .persistent)

        try store.save([valid])
        XCTAssertEqual(try store.load(), [valid])
        XCTAssertEqual(JSONDocumentSnapshotCache.decodeCount(for: fileURL), 1)

        // 外部写入损坏 JSON，旧快照必须失效且不能把错误态缓存
        try Data("{corrupted json".utf8).write(to: fileURL, options: .atomic)
        XCTAssertThrowsError(try store.load())
        XCTAssertThrowsError(try store.load())
        XCTAssertEqual(JSONDocumentSnapshotCache.decodeCount(for: fileURL), 1)

        // 写入高版本文档，同样抛出不支持版本错误且不缓存
        let futureDoc = try JSONEncoder().encode(JSONDocumentStore<Profile>.Document(version: 99, records: [valid]))
        try futureDoc.write(to: fileURL, options: .atomic)
        XCTAssertThrowsError(try store.load()) { error in
            XCTAssertEqual(error as? JSONDocumentStore<Profile>.StoreError, .unsupportedVersion(99))
        }
        XCTAssertEqual(JSONDocumentSnapshotCache.decodeCount(for: fileURL), 1)

        // 恢复合法文件内容后恢复解码与缓存
        try store.save([valid])
        XCTAssertEqual(try store.load(), [valid])
        XCTAssertEqual(JSONDocumentSnapshotCache.decodeCount(for: fileURL), 2)
    }

    func testNonENOENTStatFailureClearsCacheAndPreservesReadError() throws {
        let restrictedDir = directory.appendingPathComponent("restricted", isDirectory: true)
        try FileManager.default.createDirectory(at: restrictedDir, withIntermediateDirectories: true)
        let fileURL = restrictedDir.appendingPathComponent("profiles.json")
        let store = JSONDocumentStore<Profile>(fileURL: fileURL, privateFile: true)
        let profile = Profile(name: "Guarded", mode: .persistent)

        try store.save([profile])
        XCTAssertEqual(try store.load(), [profile])

        // 将父目录权限收紧为 0o000 触发 stat EACCES（而非 ENOENT）
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: restrictedDir.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: restrictedDir.path)
        }

        XCTAssertThrowsError(try store.load(), "EACCES 不能静默吞掉并返回空数组")
    }

    func testCacheCapacityEvictsOldestAt128Entries() throws {
        let total = 136
        var urls: [URL] = []
        for index in 0..<total {
            let fileURL = directory.appendingPathComponent("group-\(index).json")
            let group = ProfileGroup(name: "Group \(index)")
            try JSONDocumentStore<ProfileGroup>(fileURL: fileURL).save([group])
            urls.append(fileURL)
        }

        JSONDocumentSnapshotCache.resetMetrics()
        for url in urls {
            let store = JSONDocumentStore<ProfileGroup>(fileURL: url)
            XCTAssertEqual(try store.load().count, 1)
        }

        // 最近保留的最后 128 个条目应命中缓存；最先淘汰的几个应重新解码。
        for index in 0..<8 {
            _ = try JSONDocumentStore<ProfileGroup>(fileURL: urls[index]).load()
            XCTAssertEqual(JSONDocumentSnapshotCache.decodeCount(for: urls[index]), 2)
            XCTAssertEqual(JSONDocumentSnapshotCache.cacheHitCount(for: urls[index]), 0)
        }

        for index in (total - 32)..<total {
            _ = try JSONDocumentStore<ProfileGroup>(fileURL: urls[index]).load()
            XCTAssertEqual(JSONDocumentSnapshotCache.decodeCount(for: urls[index]), 1)
            XCTAssertEqual(JSONDocumentSnapshotCache.cacheHitCount(for: urls[index]), 1)
        }
    }

    func testCacheSeparatesDifferentRecordTypesAtSamePath() throws {
        struct TypeA: Codable, Sendable, Equatable {
            let title: String
        }
        struct TypeB: Codable, Sendable, Equatable {
            let title: String
        }

        let fileURL = directory.appendingPathComponent("shared.json")
        let storeA = JSONDocumentStore<TypeA>(fileURL: fileURL)
        let storeB = JSONDocumentStore<TypeB>(fileURL: fileURL)

        try storeA.save([TypeA(title: "Shared")])
        XCTAssertEqual(try storeA.load(), [TypeA(title: "Shared")])
        XCTAssertEqual(try storeB.load(), [TypeB(title: "Shared")])
        XCTAssertEqual(JSONDocumentSnapshotCache.decodeCount(for: fileURL), 2)

        XCTAssertEqual(try storeA.load(), [TypeA(title: "Shared")])
        XCTAssertEqual(try storeB.load(), [TypeB(title: "Shared")])
        XCTAssertEqual(JSONDocumentSnapshotCache.cacheHitCount(for: fileURL), 2)
    }
}

final class CooperativePoolOffloaderTests: XCTestCase {
    // MARK: - CooperativePoolOffloader 并发隔离与即时取消测试

    func testOffloaderBlockingTasksDoNotStarveSwiftConcurrencyPool() async throws {
        let blockedCount = 24
        let gate = DispatchSemaphore(value: 0)
        let startedExpectation = expectation(description: "阻塞任务开始执行")
        startedExpectation.expectedFulfillmentCount = blockedCount

        let offloadedTasks = (0..<blockedCount).map { index in
            Task {
                await CooperativePoolOffloader.run { _ in
                    startedExpectation.fulfill()
                    gate.wait()
                    return index
                }
            }
        }

        // 先确认全部阻塞任务已占用并发 offload 队列
        await fulfillment(of: [startedExpectation], timeout: 3.0)

        // 在 offload 任务仍在阻塞等待时，Swift Concurrency 合作线程池上的任务必须能够迅速完成
        let poolSum = await withTaskGroup(of: Int.self) { group in
            for value in 1...16 {
                group.addTask {
                    await Task.yield()
                    return value
                }
            }
            var sum = 0
            for await value in group {
                sum += value
            }
            return sum
        }
        XCTAssertEqual(poolSum, 136)

        for _ in 0..<blockedCount {
            gate.signal()
        }

        var results: [Int] = []
        for task in offloadedTasks {
            results.append(await task.value)
        }
        XCTAssertEqual(results, Array(0..<blockedCount))
    }

    func testOffloaderCancellationFlagActivatesImmediatelyDuringWork() async {
        let entered = DispatchSemaphore(value: 0)
        let observedCancel = OSAllocatedUnfairLock(initialState: false)

        let throwingTask = Task {
            try await CooperativePoolOffloader.run { isCancelled in
                entered.signal()
                let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
                while !isCancelled() {
                    if DispatchTime.now().uptimeNanoseconds > deadline {
                        break
                    }
                    Thread.sleep(forTimeInterval: 0.002)
                }
                observedCancel.withLock { $0 = isCancelled() }
                if isCancelled() {
                    throw CancellationError()
                }
                return 42
            }
        }

        XCTAssertEqual(entered.wait(timeout: .now() + 2.0), .success)
        throwingTask.cancel()

        do {
            _ = try await throwingTask.value
            XCTFail("取消后应抛出 CancellationError")
        } catch is CancellationError {
            XCTAssertTrue(observedCancel.withLock { $0 })
        } catch {
            XCTFail("预期 CancellationError，实际：\(error)")
        }

        // 同时校验非抛出重载也透传实时取消标志
        let nonThrowingEntered = DispatchSemaphore(value: 0)
        let nonThrowingTask = Task<Bool, Never> {
            await CooperativePoolOffloader.run { isCancelled in
                nonThrowingEntered.signal()
                let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
                while !isCancelled() {
                    if DispatchTime.now().uptimeNanoseconds > deadline {
                        return false
                    }
                    Thread.sleep(forTimeInterval: 0.002)
                }
                return isCancelled()
            }
        }

        XCTAssertEqual(nonThrowingEntered.wait(timeout: .now() + 2.0), .success)
        nonThrowingTask.cancel()
        let sawCancel = await nonThrowingTask.value
        XCTAssertTrue(sawCancel)
    }

    func testOffloaderPreCancellationPreventsQueuedWorkFromStarting() async {
        // 1. 在进入 CooperativePoolOffloader.run 前任务已取消，工作闭包绝不启动
        let (readyStream, readyContinuation) = AsyncStream<Void>.makeStream()
        let (proceedStream, proceedContinuation) = AsyncStream<Void>.makeStream()
        let preCancelledRuns = OSAllocatedUnfairLock(initialState: 0)
        let preCancelledWork: @Sendable (@escaping @Sendable () -> Bool) throws -> Int = { _ in
            preCancelledRuns.withLock { $0 += 1 }
            return 1
        }
        let alreadyCancelled = Task<Int, Error> {
            readyContinuation.yield()
            readyContinuation.finish()
            for await _ in proceedStream {}
            XCTAssertTrue(Task.isCancelled)
            return try await CooperativePoolOffloader.run(preCancelledWork)
        }
        for await _ in readyStream {}
        alreadyCancelled.cancel()
        proceedContinuation.finish()

        do {
            _ = try await alreadyCancelled.value
            XCTFail("已取消任务应抛出 CancellationError")
        } catch is CancellationError {
            XCTAssertEqual(preCancelledRuns.withLock { $0 }, 0)
        } catch {
            XCTFail("预期 CancellationError，实际：\(error)")
        }

        // 2. 在自定义串行队列排队等待期间被取消：排队中的 work 不应开始执行
        let serialQueue = DispatchQueue(label: "test.offloader.serial.\(UUID().uuidString)")
        let blockerEntered = DispatchSemaphore(value: 0)
        let blockerRelease = DispatchSemaphore(value: 0)
        serialQueue.async {
            blockerEntered.signal()
            blockerRelease.wait()
        }
        XCTAssertEqual(blockerEntered.wait(timeout: .now() + 2.0), .success)

        let queuedRuns = OSAllocatedUnfairLock(initialState: 0)
        let queuedWork: @Sendable (@escaping @Sendable () -> Bool) throws -> Int = { _ in
            queuedRuns.withLock { $0 += 1 }
            return 99
        }
        let queuedTask = Task<Int, Error> {
            try await CooperativePoolOffloader.run(on: serialQueue, queuedWork)
        }

        // 让 queuedTask 完成向 serialQueue 的入队后再取消并释放阻塞块
        try? await Task.sleep(nanoseconds: 30_000_000)
        queuedTask.cancel()
        blockerRelease.signal()

        do {
            _ = try await queuedTask.value
            XCTFail("排队期间被取消应抛出 CancellationError")
        } catch is CancellationError {
            XCTAssertEqual(queuedRuns.withLock { $0 }, 0)
        } catch {
            XCTFail("预期 CancellationError，实际：\(error)")
        }
    }

    func testOffloaderPassesThroughValuesAndCustomErrors() async throws {
        enum SampleError: Error, Equatable {
            case failed(Int)
        }

        let nonThrowingValue = await CooperativePoolOffloader.run { isCancelled in
            XCTAssertFalse(isCancelled())
            return "ok"
        }
        XCTAssertEqual(nonThrowingValue, "ok")

        let throwingWork: @Sendable (@escaping @Sendable () -> Bool) throws -> String = { isCancelled in
            XCTAssertFalse(isCancelled())
            return "throwing-ok"
        }
        let throwingValue = try await CooperativePoolOffloader.run(throwingWork)
        XCTAssertEqual(throwingValue, "throwing-ok")

        do {
            _ = try await CooperativePoolOffloader.run { _ -> Int in
                throw SampleError.failed(7)
            }
            XCTFail("应透传自定义错误")
        } catch let error as SampleError {
            XCTAssertEqual(error, .failed(7))
        } catch {
            XCTFail("预期 SampleError，实际：\(error)")
        }
    }
}
