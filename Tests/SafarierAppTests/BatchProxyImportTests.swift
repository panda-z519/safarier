import XCTest
import SafarierCore
@testable import Safarier

@MainActor
final class BatchProxyImportTests: XCTestCase {
    /// 记录单条与批量钥匙串访问，并支持按需注入失败、写后失败或并发副作用。
    private final class ScriptedCredentials: CredentialStore, @unchecked Sendable {
        private(set) var stored: [String: String] = [:]
        private(set) var reads = 0
        private(set) var writes = 0
        private(set) var batchReads = 0
        private(set) var batchWrites = 0
        private(set) var batchRemoves = 0
        var failWrite: Int?
        /// 模拟写入失败前已将条目落入存储的场景。
        var storesBeforeFailing = false
        var failsRemoving = false
        var onWrite: (() throws -> Void)?

        func password(forKey key: String) throws -> String? {
            reads += 1
            return stored[key]
        }

        func passwords(forKeys keys: [String]) throws -> [String: String] {
            guard !keys.isEmpty else { return [:] }
            batchReads += 1
            var result: [String: String] = [:]
            var seen = Set<String>()
            for key in keys where seen.insert(key).inserted {
                reads += 1
                if let value = stored[key] {
                    result[key] = value
                }
            }
            return result
        }

        func setPassword(_ password: String, forKey key: String) throws {
            writes += 1
            if writes == failWrite {
                if storesBeforeFailing { stored[key] = password }
                throw CredentialStoreError.keychain(-25293)
            }
            stored[key] = password
            try onWrite?()
        }

        func setPasswords(_ passwords: [String: String]) throws {
            guard !passwords.isEmpty else { return }
            batchWrites += 1
            for key in passwords.keys.sorted() {
                guard let value = passwords[key] else { continue }
                writes += 1
                if writes == failWrite {
                    if storesBeforeFailing { stored[key] = value }
                    throw CredentialStoreError.keychain(-25293)
                }
                stored[key] = value
            }
            try onWrite?()
        }

        func removePassword(forKey key: String) throws {
            if failsRemoving { throw CredentialStoreError.keychain(-25293) }
            stored[key] = nil
        }

        func removePasswords(forKeys keys: [String]) throws {
            guard !keys.isEmpty else { return }
            batchRemoves += 1
            if failsRemoving { throw CredentialStoreError.keychain(-25293) }
            for key in keys {
                stored[key] = nil
            }
        }
    }

    private var root: URL!
    private var workspace: SafarierWorkspace!
    private var credentials: ScriptedCredentials!
    private var model: ManagerModel!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        workspace = SafarierWorkspace(root: root)
        credentials = ScriptedCredentials()
        model = ManagerModel(workspace: workspace, credentials: credentials)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func item(_ host: String, _ user: String? = nil, _ password: String? = nil, name: String = "New") -> (proxy: ProxySettings, password: String?) {
        (proxy: ProxySettings(name: name, kind: .socks5, host: host, port: 1080, username: user), password: password)
    }

    // MARK: - 原子批量与安全回滚

    func testBatchImportUsesSingleAtomicVaultWriteAndRollback() throws {
        let kept = item("192.0.2.9", "keep", "keep-secret", name: "Kept")
        try model.saveProxy(kept.proxy, password: kept.password, isNew: true)
        let writesBefore = credentials.batchWrites
        let removesBefore = credentials.batchRemoves

        let ok = model.importProxiesBatch([
            item("192.0.2.1", "a", "one", name: "A"),
            item("192.0.2.2", "b", "two", name: "B"),
            item("192.0.2.3", "c", "three", name: "C"),
        ])
        XCTAssertNil(ok.transactionError)
        XCTAssertEqual(ok.imported.count, 3)
        XCTAssertEqual(credentials.batchWrites, writesBefore + 1, "多条有认证代理必须合并为单次原子批量写入")
        XCTAssertEqual(credentials.batchRemoves, removesBefore)

        // 模拟落盘失败：必须只触发单次原子批量回滚，且保留存量密钥。
        let beforeFailure = credentials.stored
        let file = root.appendingPathComponent("proxies.json")
        credentials.onWrite = { try Data("broken".utf8).write(to: file) }
        let failed = model.importProxiesBatch([
            item("192.0.2.4", "d", "four", name: "D"),
            item("192.0.2.5", "e", "five", name: "E"),
        ])
        XCTAssertNotNil(failed.transactionError)
        XCTAssertEqual(credentials.batchWrites, writesBefore + 2)
        XCTAssertEqual(credentials.batchRemoves, removesBefore + 1, "回滚必须走单次原子批量删除")
        XCTAssertEqual(credentials.stored, beforeFailure)
    }

    func testFailedKeychainWriteLeavesNoNewSecretEvenWhenTheItemWasStored() throws {
        let kept = item("192.0.2.9", "keep", "keep-secret", name: "Kept")
        try model.saveProxy(kept.proxy, password: kept.password, isNew: true)
        let before = credentials.stored
        credentials.failWrite = credentials.writes + 2
        credentials.storesBeforeFailing = true

        let result = model.importProxiesBatch([item("192.0.2.1", "a", "one"), item("192.0.2.2", "b", "two"), item("192.0.2.3", "c", "three")])
        XCTAssertNotNil(result.transactionError)
        XCTAssertEqual(credentials.stored, before)
        XCTAssertEqual(try workspace.proxies.all().map(\.name), ["Kept"])
    }

    func testFailedMetadataSaveRemovesNewSecretsOnly() throws {
        let kept = item("192.0.2.9", "keep", "keep-secret", name: "Kept")
        try model.saveProxy(kept.proxy, password: kept.password, isNew: true)
        let before = credentials.stored
        // 凭据写入后再让元数据文件损坏，验证只清除新写入凭据且不覆写损坏文件。
        let file = root.appendingPathComponent("proxies.json")
        credentials.onWrite = { try Data("broken".utf8).write(to: file) }

        let result = model.importProxiesBatch([item("192.0.2.1", "a", "one"), item("192.0.2.2", "b", "two")])
        XCTAssertNotNil(result.transactionError)
        XCTAssertTrue(result.imported.isEmpty)
        XCTAssertEqual(credentials.stored, before)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "broken", "不可读取的元数据文件不得被覆写")
    }

    func testSecretsThatCannotBeRemovedAreReportedSafelyWithoutDeletingVaultGuidance() {
        credentials.failWrite = 2
        credentials.failsRemoving = true
        let result = model.importProxiesBatch([item("192.0.2.1", "a", "hunter2"), item("192.0.2.2", "b", "hunter3")])
        let message = result.transactionError ?? ""
        XCTAssertFalse(message.isEmpty)
        XCTAssertFalse(message.contains("hunter"), "错误提示不得泄露明文密码")
        XCTAssertFalse(message.contains("app.safarier.proxy"), "单条聚合 vault 架构严禁引导用户手动搜索并删除 app.safarier.proxy 钥匙串条目")
        XCTAssertFalse(message.contains("钥匙串访问"), "不得引导用户到钥匙串访问中手动删除聚合条目")
        XCTAssertEqual(credentials.stored.count, 1)
    }

    func testProxySavedByAnotherProcessMeanwhileIsKeptAndRespected() throws {
        let other = SafarierWorkspace(root: root)
        var didInsert = false
        credentials.onWrite = {
            guard !didInsert else { return }
            didInsert = true
            try other.insertProxy(ProxySettings(name: "new", kind: .socks5, host: "192.0.2.2", port: 1080))
        }
        let result = model.importProxiesBatch([item("192.0.2.1", "a", "one"), item("192.0.2.2")])
        XCTAssertEqual(try workspace.proxies.all().map(\.name), ["new", "New (2)"])
        XCTAssertEqual(result.importedIndices, [0])
        XCTAssertEqual(result.skipped.map(\.index), [1], "另一进程已保存的同连接代理应自动跳过")
    }

    func testLoginSavedByAnotherProcessMeanwhileIsNotDoubled() throws {
        for failsRemoving in [false, true] {
            try workspace.proxies.mutateAll { $0.removeAll() }
            credentials = ScriptedCredentials()
            let store = credentials!
            model = ManagerModel(workspace: workspace, credentials: store)
            let other = SafarierWorkspace(root: root)
            let saved = ProxySettings(name: "Other", kind: .socks5, host: "192.0.2.1", port: 1080, username: "a")
            store.onWrite = {
                store.onWrite = nil
                try store.setPassword("hunter2", forKey: saved.credentialKey)
                try other.insertProxy(saved)
                store.failsRemoving = failsRemoving
            }
            let result = model.importProxiesBatch([item("192.0.2.1", "a", "hunter2"), item("192.0.2.1", "a", "different")])
            XCTAssertNil(result.transactionError)
            XCTAssertEqual(result.skipped.map(\.index), [0])
            XCTAssertEqual(result.importedIndices, [1])
            XCTAssertEqual(try workspace.proxies.all().map(\.name), ["Other", "New"])

            let used = Set(try workspace.proxies.all().map(\.credentialKey))
            let unused = store.stored.keys.filter { !used.contains($0) }
            XCTAssertEqual(unused.count, failsRemoving ? 1 : 0)
            XCTAssertEqual(store.stored[saved.credentialKey], "hunter2")
            if failsRemoving {
                let cleanupError = result.cleanupError ?? ""
                XCTAssertFalse(cleanupError.isEmpty)
                XCTAssertFalse(cleanupError.contains("app.safarier.proxy"), "清理提示严禁引导删除聚合钥匙串条目")
                XCTAssertFalse(cleanupError.contains("hunter2"), "清理提示不得泄露密码")
            } else {
                XCTAssertNil(result.cleanupError)
            }
        }
    }

    // MARK: - 命名与去重

    func testNamesDifferingOnlyInCaseOrWidthAreNumbered() {
        XCTAssertEqual(
            ManagerModel.resolveBatchProxyNames(draftNames: ["us-1", "\u{FF35}\u{FF33}\u{FF0D}\u{FF11}", "US-1 (2)", "US-1", ""], existingNames: ["US-1"]),
            ["us-1 (2)", "\u{FF35}\u{FF33}\u{FF0D}\u{FF11} (3)", "US-1 (2) (2)", "US-1 (4)", ""]
        )
        let names = ManagerModel.resolveBatchProxyNames(draftNames: Array(repeating: "Same", count: 20_000), existingNames: [])
        XCTAssertEqual(names.last, "Same (20000)")
    }

    func testRepeatedAndSavedProxiesAreSkipped() {
        let items = [
            item("proxy.example.com", "a", "one"), item("PROXY.example.com", "a", "one"),
            item("proxy.example.com", "a", "other"), item("192.0.2.1"), item("192.0.2.1"),
        ]
        let first = model.importProxiesBatch(items)
        XCTAssertEqual(first.importedIndices, [0, 2, 3], "不同密码应视作不同登录项")
        XCTAssertEqual(first.skipped.map(\.index), [1, 4])

        let second = model.importProxiesBatch(items)
        XCTAssertTrue(second.imported.isEmpty)
        XCTAssertEqual(second.skipped.count, items.count)
        XCTAssertEqual(model.proxies.count, 3)
        XCTAssertEqual(credentials.stored.count, 2)
    }

    /// 仅当除密码外的连接要素完全匹配时才读取存量密码，避免无谓触碰钥匙串。
    func testSavedPasswordsAreReadOnlyForAPossibleDuplicate() {
        _ = model.importProxiesBatch([item("192.0.2.1", "a", "one"), item("192.0.2.2", "b", "two")])
        let reads = credentials.reads
        _ = model.importProxiesBatch([item("192.0.2.1"), item("192.0.2.3", "a", "one"), item("192.0.2.1", "z", "one")])
        XCTAssertEqual(credentials.reads, reads)
        _ = model.importProxiesBatch([item("192.0.2.1", "a", "one"), item("192.0.2.1", "a", "changed")])
        XCTAssertEqual(credentials.reads, reads + 1)
    }

    // MARK: - 文件读取与取消

    func testStoppingALoadStopsTheRead() async {
        final class Flag: @unchecked Sendable { var isStopped = false }
        let flag = Flag()
        let session = BatchProxyImportSession { _ in
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline {
                if Task.isCancelled { flag.isStopped = true; throw CancellationError() }
                usleep(1000)
            }
            return ""
        }
        session.load(root)
        let load = session.loadTask
        session.cancelLoading()
        await load?.value
        XCTAssertTrue(flag.isStopped)
        XCTAssertNil(session.report, "用户主动停止读取不应视作错误")
    }

    func testCancelledReadThrows() async throws {
        let file = root.appendingPathComponent("list.txt")
        try "192.0.2.1:1080".write(to: file, atomically: true, encoding: .utf8)
        let read = Task.detached { () throws -> String in
            while !Task.isCancelled { usleep(1000) }
            return try ManagerModel.readImportText(at: file)
        }
        read.cancel()
        let result = await read.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
    }

    func testFileDecodingAndSpecialFiles() throws {
        let file = root.appendingPathComponent("list.txt")
        try XCTUnwrap("192.0.2.1:1080".data(using: .utf16)).write(to: file)
        XCTAssertEqual(try ManagerModel.readImportText(at: file), "192.0.2.1:1080")
        // 偶数长度 GBK 字节没有 UTF-16 BOM，不应被误解码为乱码 UTF-16。
        try Data([0xC3, 0xC0, 0xB9, 0xFA]).write(to: file)
        XCTAssertThrowsError(try ManagerModel.readImportText(at: file)) { XCTAssertEqual($0 as? ImportFileSizeError, .undecodable) }

        let pipe = root.appendingPathComponent("pipe")
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        XCTAssertThrowsError(try ManagerModel.readImportText(at: pipe)) { XCTAssertEqual($0 as? ImportFileSizeError, .notRegularFile) }
        XCTAssertThrowsError(try ManagerModel.readImportText(at: root)) { XCTAssertEqual($0 as? ImportFileSizeError, .notRegularFile) }
    }

    // MARK: - 会话预览与异步解析

    func testPreviewShowsStateOfEveryLineWithoutPasswords() {
        let session = BatchProxyImportSession()
        session.setText("192.0.2.1:1080:alice:hunter2\n192.0.2.1:1080:alice:hunter2\nhttp://[2001:db8::1]:8080\nalice:hunter2:x")
        let rows = session.rows(existingNames: ["socks5 \u{B7} 192.0.2.1"])
        XCTAssertEqual(rows.map(\.state), [
            .ready(name: "SOCKS5 \u{B7} 192.0.2.1 (2)", detail: "SOCKS5 \u{B7} 192.0.2.1:1080", hasLogin: true),
            .duplicate(ofLine: 1),
            .ready(name: "HTTP \u{B7} 2001:db8::1", detail: "HTTP CONNECT \u{B7} [2001:db8::1]:8080", hasLogin: false),
            .rejected(.invalidPort),
        ])
        XCTAssertFalse(String(describing: rows).contains("hunter2"))
        XCTAssertFalse(DisplayText.proxyParseFailure(.invalidPort).contains("hunter2"))

        session.defaultKind = .httpConnect
        XCTAssertEqual(session.candidates.first?.item.proxy.kind, .httpConnect)
    }

    func testPastedTextHasTheSameSizeLimitAsAFile() {
        let session = BatchProxyImportSession()
        session.setText("192.0.2.1:1080")
        session.setText(String(repeating: "a", count: ManagerModel.maxImportFileBytes + 1))
        XCTAssertEqual(session.text, "192.0.2.1:1080")
        XCTAssertNotNil(session.report)
    }

    func testLongTextIsParsedInTheBackgroundAndOnlyTheLastTextCounts() async {
        let session = BatchProxyImportSession()
        let long = String(repeating: "# comment\n", count: 10_000)
        session.setText(long + "192.0.2.1:1")
        XCTAssertTrue(session.isParsing)
        XCTAssertFalse(session.importAll(into: model), "解析完成前不得导入")
        let first = session.parseTask
        session.setText(long + "192.0.2.1:2")
        await first?.value
        await session.parseTask?.value
        XCTAssertFalse(session.isParsing)
        XCTAssertEqual(session.lines.map(\.parsed?.port), [2])
    }

    func testFileIsReadOffTheMainThreadAndCanBeCancelled() async {
        let gate = DispatchSemaphore(value: 0)
        let session = BatchProxyImportSession { _ in
            XCTAssertFalse(Thread.isMainThread)
            gate.wait()
            return "192.0.2.1:1080"
        }
        session.setText("192.0.2.2:1080")
        session.load(root)
        XCTAssertTrue(session.isLoadingFile)
        XCTAssertFalse(session.importAll(into: model))
        session.cancelLoading()
        XCTAssertFalse(session.isLoadingFile)
        gate.signal()
        await session.loadTask?.value
        XCTAssertEqual(session.text, "192.0.2.2:1080", "取消读取后不得覆盖原有文本")

        session.load(root)
        gate.signal()
        await session.loadTask?.value
        XCTAssertEqual(session.text, "192.0.2.1:1080")
    }

    func testPreviewCacheAvoidsRecomputingAcrossRedrawsAndInvalidatesOnInputChanges() async {
        let session = BatchProxyImportSession()
        let lines = (1...2000).map { "192.0.2.\($0 % 250 + 1):\(10000 + $0)" } + ["not-a-proxy"]
        session.setText(lines.joined(separator: "\n"))
        await session.parseTask?.value
        XCTAssertFalse(session.isParsing)

        let existing = ["SOCKS5 \u{B7} 192.0.2.2"]
        let first = session.preview(existingNames: existing)
        XCTAssertEqual(first.readyCount, 2000)
        XCTAssertEqual(first.rejectedCount, 1)
        XCTAssertEqual(session.previewComputeCount, 1)

        // 模拟 SwiftUI body 多次重绘：相同输入下必须命中缓存，不重算 2000 行。
        for _ in 0..<5 {
            let again = session.preview(existingNames: existing)
            XCTAssertEqual(again, first)
            XCTAssertEqual(session.rows(existingNames: existing).count, 2001)
        }
        XCTAssertEqual(session.previewComputeCount, 1)

        // 变更 defaultKind 应触发失效重算。
        session.defaultKind = .httpConnect
        let afterKindChange = session.preview(existingNames: existing)
        XCTAssertEqual(session.previewComputeCount, 2)
        XCTAssertNotEqual(afterKindChange, first)

        // 变更 existingNames 应触发失效重算。
        _ = session.preview(existingNames: existing + ["HTTP \u{B7} 192.0.2.2"])
        XCTAssertEqual(session.previewComputeCount, 3)

        // 变更文本应触发失效重算。
        session.setText("192.0.2.9:1080")
        let afterTextChange = session.preview(existingNames: existing)
        XCTAssertEqual(afterTextChange.readyCount, 1)
        XCTAssertEqual(afterTextChange.rejectedCount, 0)
        XCTAssertEqual(session.previewComputeCount, 4)
    }

    func testBatchUnauthenticatedDeduplicationIndexesExistingProxies() {
        let initial = (1...300).map { index in
            item("192.0.2.\(index % 250 + 1)", nil, nil, name: "P-\(index)")
        }
        let first = model.importProxiesBatch(initial, selectFirstImported: false)
        XCTAssertNil(first.transactionError)
        XCTAssertEqual(first.imported.count, 250)
        XCTAssertEqual(credentials.reads, 0)
        XCTAssertEqual(credentials.writes, 0)

        let second = model.importProxiesBatch(
            [
                item("192.0.2.1", nil, nil, name: "Dup-1"),
                item("192.0.2.250", nil, nil, name: "Dup-250"),
                item("198.51.100.99", nil, nil, name: "Fresh-1"),
            ],
            selectFirstImported: false
        )
        XCTAssertNil(second.transactionError)
        XCTAssertEqual(second.imported.map(\.name), ["Fresh-1"])
        XCTAssertEqual(second.skipped.map(\.index), [0, 1])
        XCTAssertEqual(credentials.reads, 0)
        XCTAssertEqual(credentials.writes, 0)
    }

    func testCancelParsingStopsBackgroundParseAndReparseRestoresLines() async {
        final class ParseProbe: @unchecked Sendable {
            private let lock = NSLock()
            private var _started = false
            private var _sawCancellation = false
            private var _calls = 0

            func markStarted() { lock.lock(); _started = true; _calls += 1; lock.unlock() }
            func markCancelled() { lock.lock(); _sawCancellation = true; lock.unlock() }
            var started: Bool { lock.lock(); defer { lock.unlock() }; return _started }
            var sawCancellation: Bool { lock.lock(); defer { lock.unlock() }; return _sawCancellation }
            var calls: Int { lock.lock(); defer { lock.unlock() }; return _calls }
        }

        let probe = ParseProbe()
        let session = BatchProxyImportSession.makeForTesting { raw in
            probe.markStarted()
            if probe.calls == 1 {
                let deadline = Date().addingTimeInterval(5)
                while Date() < deadline {
                    if Task.isCancelled {
                        probe.markCancelled()
                        return []
                    }
                    usleep(1000)
                }
            }
            return ProxyStringParser.parseBatch(raw)
        }

        let longText = String(repeating: "# comment\n", count: 8000) + "192.0.2.8:1080"
        session.setText(longText)
        XCTAssertTrue(session.isParsing)
        let firstTask = session.parseTask
        let waitDeadline = Date().addingTimeInterval(2)
        while !probe.started && Date() < waitDeadline {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        session.cancelParsing()
        await firstTask?.value
        XCTAssertFalse(session.isParsing)
        XCTAssertTrue(probe.sawCancellation)
        XCTAssertTrue(session.lines.isEmpty)

        // 切回批量模式触发恢复解析后，结果正常落位。
        session.reparseIfNeeded()
        await session.parseTask?.value
        XCTAssertFalse(session.isParsing)
        XCTAssertEqual(session.lines.map(\.parsed?.port), [1080])
    }
}
