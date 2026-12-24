import XCTest
@testable import SafarierCore

final class CredentialStoreTests: XCTestCase {
    func testMissingKeyReturnsNil() throws {
        let store = InMemoryCredentialStore()
        XCTAssertNil(try store.password(forKey: "proxy.missing"))
    }

    func testSetThenGetReturnsPassword() throws {
        let store = InMemoryCredentialStore()
        try store.setPassword("secret", forKey: "proxy.a")
        XCTAssertEqual(try store.password(forKey: "proxy.a"), "secret")
    }

    func testSetOverwritesExistingPassword() throws {
        let store = InMemoryCredentialStore()
        try store.setPassword("old", forKey: "proxy.a")
        try store.setPassword("new", forKey: "proxy.a")
        XCTAssertEqual(try store.password(forKey: "proxy.a"), "new")
    }

    func testRemoveDeletesPassword() throws {
        let store = InMemoryCredentialStore()
        try store.setPassword("secret", forKey: "proxy.a")
        try store.removePassword(forKey: "proxy.a")
        XCTAssertNil(try store.password(forKey: "proxy.a"))
    }

    func testRemoveMissingKeyDoesNotThrow() {
        let store = InMemoryCredentialStore()
        XCTAssertNoThrow(try store.removePassword(forKey: "proxy.missing"))
    }

    private func makeTestVaultStore(
        service: String = "app.safarier.test",
        storage: FakeKeychainRawStorage,
        lockURL: URL? = nil
    ) -> (store: KeychainCredentialStore, lockDir: URL) {
        let dir = lockURL?.deletingLastPathComponent()
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("safarier-cred-lock-\(UUID().uuidString)")
        let file = lockURL ?? dir.appendingPathComponent("vault.lock")
        return (KeychainCredentialStore(service: service, storage: storage, lockURL: file), dir)
    }

    func testKeychainVaultStoresMultipleProxiesInSingleAccountAndReadsOnce() throws {
        let raw = FakeKeychainRawStorage()
        let (store, lockDir) = makeTestVaultStore(storage: raw)
        defer { try? FileManager.default.removeItem(at: lockDir) }

        try store.setPassword("pass-a", forKey: "proxy.a")
        try store.setPassword("pass-b", forKey: "proxy.b")
        try store.setPassword("pass-c", forKey: "proxy.c")

        XCTAssertEqual(raw.accounts(forService: "app.safarier.test"), [KeychainCredentialStore.defaultVaultAccount])

        raw.resetCounts()
        let batch = try store.passwords(forKeys: ["proxy.a", "proxy.b", "proxy.c", "proxy.a"])
        XCTAssertEqual(batch, ["proxy.a": "pass-a", "proxy.b": "pass-b", "proxy.c": "pass-c"])
        XCTAssertEqual(raw.readCount, 1, "同一批密钥应只触发一次聚合钥匙串读取")
    }

    func testKeychainVaultMigratesLegacyPerProxyItemsLazilyAndDeletesLegacyAfterWrite() throws {
        let raw = FakeKeychainRawStorage()
        raw.seed(service: "app.safarier.test", account: "proxy.old1", data: Data("legacy-1".utf8))
        raw.seed(service: "app.safarier.test", account: "proxy.old2", data: Data("legacy-2".utf8))
        let (store, lockDir) = makeTestVaultStore(storage: raw)
        defer { try? FileManager.default.removeItem(at: lockDir) }

        XCTAssertEqual(try store.password(forKey: "proxy.old1"), "legacy-1")
        XCTAssertEqual(raw.accounts(forService: "app.safarier.test"), ["proxy.old2", KeychainCredentialStore.defaultVaultAccount])

        raw.resetCounts()
        XCTAssertEqual(try store.password(forKey: "proxy.old1"), "legacy-1")
        XCTAssertEqual(raw.readCount, 1, "已迁移条目应直接命中聚合记录，不再查旧条目")

        XCTAssertEqual(try store.password(forKey: "proxy.old2"), "legacy-2")
        XCTAssertEqual(raw.accounts(forService: "app.safarier.test"), [KeychainCredentialStore.defaultVaultAccount])
    }

    func testKeychainVaultSerializesConcurrentLegacyMigrationsWithoutLosingPasswords() async throws {
        let raw = FakeKeychainRawStorage()
        let keys = (0..<8).map { "proxy.concurrent-\($0)" }
        for (index, key) in keys.enumerated() {
            raw.seed(service: "app.safarier.test", account: key, data: Data("secret-\(index)".utf8))
        }
        let lockDir = FileManager.default.temporaryDirectory.appendingPathComponent("safarier-cred-concurrent-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: lockDir) }
        let lockFile = lockDir.appendingPathComponent("vault.lock")

        try await withThrowingTaskGroup(of: Void.self) { group in
            for (index, key) in keys.enumerated() {
                group.addTask {
                    let store = KeychainCredentialStore(service: "app.safarier.test", storage: raw, lockURL: lockFile)
                    let value = try store.password(forKey: key)
                    XCTAssertEqual(value, "secret-\(index)")
                }
            }
            try await group.waitForAll()
        }

        XCTAssertEqual(raw.accounts(forService: "app.safarier.test"), [KeychainCredentialStore.defaultVaultAccount])
        let verifier = KeychainCredentialStore(service: "app.safarier.test", storage: raw, lockURL: lockFile)
        for (index, key) in keys.enumerated() {
            XCTAssertEqual(try verifier.password(forKey: key), "secret-\(index)")
        }
    }

    func testKeychainVaultKeepsLegacyItemWhenVaultWriteFails() throws {
        let raw = FakeKeychainRawStorage()
        raw.seed(service: "app.safarier.test", account: "proxy.old1", data: Data("legacy-1".utf8))
        raw.failWriteStatus = errSecAuthFailed
        let (store, lockDir) = makeTestVaultStore(storage: raw)
        defer { try? FileManager.default.removeItem(at: lockDir) }

        XCTAssertEqual(try store.password(forKey: "proxy.old1"), "legacy-1")
        XCTAssertEqual(raw.accounts(forService: "app.safarier.test"), ["proxy.old1"], "聚合写入失败时绝不能删除旧条目")
    }

    func testKeychainVaultSetAndRemoveCleanLegacyItemAndDeletesEmptyVault() throws {
        let raw = FakeKeychainRawStorage()
        raw.seed(service: "app.safarier.test", account: "proxy.old1", data: Data("legacy-1".utf8))
        raw.seed(service: "app.safarier.test", account: "proxy.old2", data: Data("legacy-2".utf8))
        let (store, lockDir) = makeTestVaultStore(storage: raw)
        defer { try? FileManager.default.removeItem(at: lockDir) }

        // 删除未迁移旧条目不创建聚合条目。
        try store.removePassword(forKey: "proxy.old2")
        XCTAssertEqual(raw.accounts(forService: "app.safarier.test"), ["proxy.old1"])

        // 覆盖旧条目会写入聚合条目并清理旧条目。
        try store.setPassword("new-1", forKey: "proxy.old1")
        XCTAssertEqual(raw.accounts(forService: "app.safarier.test"), [KeychainCredentialStore.defaultVaultAccount])
        XCTAssertEqual(try store.password(forKey: "proxy.old1"), "new-1")

        // 删除最后一个条目后清空聚合记录。
        try store.removePassword(forKey: "proxy.old1")
        XCTAssertTrue(raw.accounts(forService: "app.safarier.test").isEmpty)
        XCTAssertNil(try store.password(forKey: "proxy.old1"))
    }

    func testKeychainVaultRejectsCorruptedVaultDataWithoutOverwriting() throws {
        let raw = FakeKeychainRawStorage()
        let corrupted = Data("not-valid-json".utf8)
        raw.seed(service: "app.safarier.test", account: KeychainCredentialStore.defaultVaultAccount, data: corrupted)
        let (store, lockDir) = makeTestVaultStore(storage: raw)
        defer { try? FileManager.default.removeItem(at: lockDir) }

        XCTAssertThrowsError(try store.password(forKey: "proxy.a")) { error in
            XCTAssertEqual(error as? CredentialStoreError, .keychain(errSecDecode))
        }
        XCTAssertThrowsError(try store.setPassword("new", forKey: "proxy.a")) { error in
            XCTAssertEqual(error as? CredentialStoreError, .keychain(errSecDecode))
        }
        XCTAssertEqual(raw.rawData(service: "app.safarier.test", account: KeychainCredentialStore.defaultVaultAccount), corrupted)
    }

    func testDefaultBatchPasswordsDeduplicatesMissingKeys() throws {
        final class CountingStore: CredentialStore, @unchecked Sendable {
            private let lock = NSLock()
            private(set) var calls = 0

            func password(forKey key: String) throws -> String? {
                lock.lock(); calls += 1; lock.unlock()
                return nil
            }
            func setPassword(_ password: String, forKey key: String) throws {}
            func removePassword(forKey key: String) throws {}
        }

        let store = CountingStore()
        XCTAssertTrue(try store.passwords(forKeys: ["missing", "missing", "missing"]).isEmpty)
        XCTAssertEqual(store.calls, 1)
    }

    func testInMemoryBatchSetGetRemoveAndEmptyNoOp() throws {
        let store = InMemoryCredentialStore()
        try store.setPasswords([:])
        XCTAssertTrue(try store.passwords(forKeys: []).isEmpty)
        try store.removePasswords(forKeys: [])

        try store.setPasswords([
            "proxy.a": "pass-a",
            "proxy.b": "pass-b",
            "proxy.c": "pass-c",
        ])
        XCTAssertEqual(
            try store.passwords(forKeys: ["proxy.a", "proxy.b", "proxy.missing", "proxy.a"]),
            ["proxy.a": "pass-a", "proxy.b": "pass-b"]
        )

        try store.setPasswords(["proxy.b": "pass-b-new", "proxy.d": "pass-d"])
        XCTAssertEqual(try store.password(forKey: "proxy.b"), "pass-b-new")
        XCTAssertEqual(try store.password(forKey: "proxy.d"), "pass-d")

        try store.removePasswords(forKeys: ["proxy.a", "proxy.c", "proxy.missing", "proxy.a"])
        XCTAssertNil(try store.password(forKey: "proxy.a"))
        XCTAssertNil(try store.password(forKey: "proxy.c"))
        XCTAssertEqual(try store.password(forKey: "proxy.b"), "pass-b-new")
        XCTAssertEqual(try store.password(forKey: "proxy.d"), "pass-d")
    }

    func testKeychainVaultBatchSetWritesSingleVaultOnceAndCleansLegacyItems() throws {
        let raw = FakeKeychainRawStorage()
        raw.seed(service: "app.safarier.test", account: "proxy.old1", data: Data("legacy-1".utf8))
        let (store, lockDir) = makeTestVaultStore(storage: raw)
        defer { try? FileManager.default.removeItem(at: lockDir) }

        raw.resetCounts()
        try store.setPasswords([
            "proxy.old1": "new-1",
            "proxy.b": "pass-b",
            "proxy.c": "pass-c",
        ])

        XCTAssertEqual(raw.readCount, 1, "批量写入应仅触发一次聚合 vault 读取")
        XCTAssertEqual(raw.writeCount, 1, "批量写入应仅触发一次聚合 vault 写入")
        XCTAssertEqual(raw.accounts(forService: "app.safarier.test"), [KeychainCredentialStore.defaultVaultAccount])

        raw.resetCounts()
        let loaded = try store.passwords(forKeys: ["proxy.old1", "proxy.b", "proxy.c"])
        XCTAssertEqual(loaded, ["proxy.old1": "new-1", "proxy.b": "pass-b", "proxy.c": "pass-c"])
        XCTAssertEqual(raw.readCount, 1)
    }

    func testKeychainVaultBatchEmptyInputsNeverTouchKeychain() throws {
        let raw = FakeKeychainRawStorage()
        let (store, lockDir) = makeTestVaultStore(storage: raw)
        defer { try? FileManager.default.removeItem(at: lockDir) }

        try store.setPasswords([:])
        XCTAssertTrue(try store.passwords(forKeys: []).isEmpty)
        try store.removePasswords(forKeys: [])

        XCTAssertEqual(raw.readCount, 0)
        XCTAssertEqual(raw.writeCount, 0)
        XCTAssertEqual(raw.deleteCount, 0)
    }

    func testKeychainVaultBatchSetFailureIsAtomicAndPreservesExistingVaultAndLegacyItems() throws {
        let raw = FakeKeychainRawStorage()
        raw.seed(service: "app.safarier.test", account: "proxy.old1", data: Data("legacy-1".utf8))
        let (store, lockDir) = makeTestVaultStore(storage: raw)
        defer { try? FileManager.default.removeItem(at: lockDir) }

        try store.setPassword("keep-secret", forKey: "proxy.keep")
        raw.failWriteStatus = errSecAuthFailed

        XCTAssertThrowsError(
            try store.setPasswords([
                "proxy.old1": "new-1",
                "proxy.new2": "pass-2",
                "proxy.keep": "overwritten",
            ])
        ) { error in
            XCTAssertEqual(error as? CredentialStoreError, .keychain(errSecAuthFailed))
        }

        raw.failWriteStatus = nil
        XCTAssertEqual(try store.password(forKey: "proxy.keep"), "keep-secret", "写入失败时存量密钥必须保持原值")
        XCTAssertNil(try store.password(forKey: "proxy.new2"), "写入失败时不得残留任何新增密钥")
        XCTAssertEqual(
            raw.accounts(forService: "app.safarier.test"),
            ["proxy.old1", KeychainCredentialStore.defaultVaultAccount],
            "聚合写入失败时绝不能删除旧版分散条目"
        )
        XCTAssertEqual(try store.password(forKey: "proxy.old1"), "legacy-1")
    }

    func testKeychainVaultBatchSetAndRemoveRejectCorruptedVaultWithoutOverwriting() throws {
        let raw = FakeKeychainRawStorage()
        let corrupted = Data("corrupted-vault".utf8)
        raw.seed(service: "app.safarier.test", account: KeychainCredentialStore.defaultVaultAccount, data: corrupted)
        let (store, lockDir) = makeTestVaultStore(storage: raw)
        defer { try? FileManager.default.removeItem(at: lockDir) }

        XCTAssertThrowsError(try store.setPasswords(["proxy.a": "pass-a"])) { error in
            XCTAssertEqual(error as? CredentialStoreError, .keychain(errSecDecode))
        }
        XCTAssertThrowsError(try store.removePasswords(forKeys: ["proxy.a"])) { error in
            XCTAssertEqual(error as? CredentialStoreError, .keychain(errSecDecode))
        }
        XCTAssertEqual(
            raw.rawData(service: "app.safarier.test", account: KeychainCredentialStore.defaultVaultAccount),
            corrupted
        )
    }

    func testKeychainVaultBatchRemoveDeletesMultipleKeysInSingleWriteAndDeletesEmptyVault() throws {
        let raw = FakeKeychainRawStorage()
        let (store, lockDir) = makeTestVaultStore(storage: raw)
        defer { try? FileManager.default.removeItem(at: lockDir) }

        try store.setPasswords([
            "proxy.a": "pass-a",
            "proxy.b": "pass-b",
            "proxy.c": "pass-c",
        ])
        raw.seed(service: "app.safarier.test", account: "proxy.old1", data: Data("legacy-1".utf8))

        raw.resetCounts()
        try store.removePasswords(forKeys: ["proxy.a", "proxy.b", "proxy.a", "proxy.old1"])

        XCTAssertEqual(raw.readCount, 1, "批量删除应仅触发一次聚合 vault 读取")
        XCTAssertEqual(raw.writeCount, 1, "批量删除应仅触发一次聚合 vault 写回")
        XCTAssertEqual(raw.accounts(forService: "app.safarier.test"), [KeychainCredentialStore.defaultVaultAccount])
        XCTAssertNil(try store.password(forKey: "proxy.a"))
        XCTAssertNil(try store.password(forKey: "proxy.b"))
        XCTAssertNil(try store.password(forKey: "proxy.old1"))
        XCTAssertEqual(try store.password(forKey: "proxy.c"), "pass-c")

        raw.resetCounts()
        try store.removePasswords(forKeys: ["proxy.missing1", "proxy.missing2"])
        XCTAssertEqual(raw.readCount, 1)
        XCTAssertEqual(raw.writeCount, 0, "未命中任何 vault 条目时不应触发冗余写回")

        try store.removePasswords(forKeys: ["proxy.c"])
        XCTAssertTrue(raw.accounts(forService: "app.safarier.test").isEmpty, "删除全部键后应清空聚合 vault 条目")
    }

    func testKeychainVaultBatchRemoveFailurePreservesVaultAndReportsLegacyDeleteError() throws {
        let raw = FakeKeychainRawStorage()
        let (store, lockDir) = makeTestVaultStore(storage: raw)
        defer { try? FileManager.default.removeItem(at: lockDir) }

        try store.setPasswords(["proxy.a": "pass-a", "proxy.b": "pass-b"])
        raw.seed(service: "app.safarier.test", account: "proxy.old1", data: Data("legacy-1".utf8))
        raw.seed(service: "app.safarier.test", account: "proxy.old2", data: Data("legacy-2".utf8))

        // 场景 A：vault 写回失败时必须完整保留现有 vault，且不得提前删旧条目。
        raw.failWriteStatus = errSecAuthFailed
        XCTAssertThrowsError(try store.removePasswords(forKeys: ["proxy.a", "proxy.old1"])) { error in
            XCTAssertEqual(error as? CredentialStoreError, .keychain(errSecAuthFailed))
        }
        raw.failWriteStatus = nil
        XCTAssertEqual(try store.password(forKey: "proxy.a"), "pass-a")
        XCTAssertNotNil(raw.rawData(service: "app.safarier.test", account: "proxy.old1"))

        // 场景 B：某条旧条目删除失败时仍应继续删除其余旧条目，并向上抛出清理错误。
        raw.failDeleteStatus = errSecAuthFailed
        raw.failDeleteAccounts = ["proxy.old1"]
        XCTAssertThrowsError(try store.removePasswords(forKeys: ["proxy.a", "proxy.old1", "proxy.old2"])) { error in
            XCTAssertEqual(error as? CredentialStoreError, .keychain(errSecAuthFailed))
        }
        raw.failDeleteStatus = nil
        raw.failDeleteAccounts = []
        XCTAssertNil(try store.password(forKey: "proxy.a"))
        XCTAssertNil(raw.rawData(service: "app.safarier.test", account: "proxy.old2"), "其余旧条目仍应被清理")
        XCTAssertNotNil(raw.rawData(service: "app.safarier.test", account: "proxy.old1"))
    }

    func testKeychainVaultSerializesConcurrentBatchWritesWithoutLosingPasswords() async throws {
        let raw = FakeKeychainRawStorage()
        let lockDir = FileManager.default.temporaryDirectory.appendingPathComponent("safarier-cred-batch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: lockDir) }
        let lockFile = lockDir.appendingPathComponent("vault.lock")

        try await withThrowingTaskGroup(of: Void.self) { group in
            for worker in 0..<8 {
                group.addTask {
                    let store = KeychainCredentialStore(service: "app.safarier.test", storage: raw, lockURL: lockFile)
                    try store.setPasswords([
                        "proxy.w\(worker).1": "secret-\(worker)-1",
                        "proxy.w\(worker).2": "secret-\(worker)-2",
                    ])
                }
            }
            try await group.waitForAll()
        }

        XCTAssertEqual(raw.accounts(forService: "app.safarier.test"), [KeychainCredentialStore.defaultVaultAccount])
        let verifier = KeychainCredentialStore(service: "app.safarier.test", storage: raw, lockURL: lockFile)
        for worker in 0..<8 {
            XCTAssertEqual(try verifier.password(forKey: "proxy.w\(worker).1"), "secret-\(worker)-1")
            XCTAssertEqual(try verifier.password(forKey: "proxy.w\(worker).2"), "secret-\(worker)-2")
        }
    }

    func testDefaultBatchSetRollsBackOnFailureAndDefaultBatchRemoveContinuesOnError() throws {
        final class FlakySingleItemStore: CredentialStore, @unchecked Sendable {
            private let lock = NSLock()
            private var storage: [String: String] = [:]
            var failSetKey: String?
            var failRemoveKey: String?
            private(set) var setCalls = 0
            private(set) var removeCalls = 0

            func password(forKey key: String) throws -> String? {
                lock.lock(); defer { lock.unlock() }
                return storage[key]
            }

            func setPassword(_ password: String, forKey key: String) throws {
                lock.lock(); defer { lock.unlock() }
                setCalls += 1
                if key == failSetKey {
                    // 模拟先写入后再报错的场景，验证默认实现也会清理该键。
                    storage[key] = password
                    throw CredentialStoreError.keychain(errSecIO)
                }
                storage[key] = password
            }

            func removePassword(forKey key: String) throws {
                lock.lock(); defer { lock.unlock() }
                removeCalls += 1
                if key == failRemoveKey {
                    throw CredentialStoreError.keychain(errSecAuthFailed)
                }
                storage.removeValue(forKey: key)
            }
        }

        let store = FlakySingleItemStore()
        try store.setPasswords([:])
        try store.removePasswords(forKeys: [])
        XCTAssertEqual(store.setCalls, 0)
        XCTAssertEqual(store.removeCalls, 0)

        store.failSetKey = "proxy.b"
        XCTAssertThrowsError(try store.setPasswords(["proxy.a": "1", "proxy.b": "2", "proxy.c": "3"])) { error in
            XCTAssertEqual(error as? CredentialStoreError, .keychain(errSecIO))
        }
        XCTAssertNil(try store.password(forKey: "proxy.a"), "默认批量写入失败时应回滚已写入的键")
        XCTAssertNil(try store.password(forKey: "proxy.b"), "默认批量写入失败时应尝试清理触发失败的键")
        XCTAssertNil(try store.password(forKey: "proxy.c"))

        store.failSetKey = nil
        try store.setPasswords(["proxy.a": "1", "proxy.b": "2"])
        store.failRemoveKey = "proxy.a"
        XCTAssertThrowsError(try store.removePasswords(forKeys: ["proxy.a", "proxy.b", "proxy.a"])) { error in
            XCTAssertEqual(error as? CredentialStoreError, .keychain(errSecAuthFailed))
        }
        XCTAssertNil(try store.password(forKey: "proxy.b"), "默认批量删除遇错后仍应继续删除其余键")
    }
}

private final class FakeKeychainRawStorage: KeychainRawStorage, @unchecked Sendable {
    private struct Key: Hashable {
        let service: String
        let account: String
    }

    private let lock = NSLock()
    private var items: [Key: Data] = [:]
    var failWriteStatus: OSStatus?
    var failDeleteStatus: OSStatus?
    var failDeleteAccounts: Set<String> = []
    private(set) var readCount = 0
    private(set) var writeCount = 0
    private(set) var deleteCount = 0

    func seed(service: String, account: String, data: Data) {
        lock.lock()
        defer { lock.unlock() }
        items[Key(service: service, account: account)] = data
    }

    func accounts(forService service: String) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return items.keys.filter { $0.service == service }.map(\.account).sorted()
    }

    func rawData(service: String, account: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return items[Key(service: service, account: account)]
    }

    func resetCounts() {
        lock.lock()
        defer { lock.unlock() }
        readCount = 0
        writeCount = 0
        deleteCount = 0
    }

    func read(service: String, account: String) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        readCount += 1
        return items[Key(service: service, account: account)]
    }

    func write(_ data: Data, service: String, account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        writeCount += 1
        if let failWriteStatus {
            throw CredentialStoreError.keychain(failWriteStatus)
        }
        items[Key(service: service, account: account)] = data
    }

    func delete(service: String, account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        deleteCount += 1
        if let failDeleteStatus, failDeleteAccounts.isEmpty || failDeleteAccounts.contains(account) {
            throw CredentialStoreError.keychain(failDeleteStatus)
        }
        items.removeValue(forKey: Key(service: service, account: account))
    }
}
