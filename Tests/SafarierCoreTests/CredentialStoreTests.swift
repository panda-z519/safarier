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
}

private final class FakeKeychainRawStorage: KeychainRawStorage, @unchecked Sendable {
    private struct Key: Hashable {
        let service: String
        let account: String
    }

    private let lock = NSLock()
    private var items: [Key: Data] = [:]
    var failWriteStatus: OSStatus?
    private(set) var readCount = 0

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
        if let failWriteStatus {
            throw CredentialStoreError.keychain(failWriteStatus)
        }
        items[Key(service: service, account: account)] = data
    }

    func delete(service: String, account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        items.removeValue(forKey: Key(service: service, account: account))
    }
}
