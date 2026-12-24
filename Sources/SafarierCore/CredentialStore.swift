import Foundation
import Security

/// 凭据（代理密码等）存储抽象。绝不把密码写进元数据文件。
public protocol CredentialStore: Sendable {
    func password(forKey key: String) throws -> String?
    /// 批量读取多个键对应的密码；默认逐个读取，单条聚合钥匙串实现可一次读出减少系统授权交互。
    func passwords(forKeys keys: [String]) throws -> [String: String]
    func setPassword(_ password: String, forKey key: String) throws
    /// 批量写入多个键值对；单条聚合钥匙串实现在单把文件锁内一次读出、合并并原子写回，避免逐条弹窗与部分残留。
    func setPasswords(_ passwords: [String: String]) throws
    /// key 不存在时不报错。
    func removePassword(forKey key: String) throws
    /// 批量删除多个键；key 不存在时不报错。单条聚合钥匙串实现在单把文件锁内一次读出并原子写回。
    func removePasswords(forKeys keys: [String]) throws
}

public extension CredentialStore {
    func passwords(forKeys keys: [String]) throws -> [String: String] {
        var result: [String: String] = [:]
        var seen = Set<String>()
        for key in keys where seen.insert(key).inserted {
            if let value = try password(forKey: key) {
                result[key] = value
            }
        }
        return result
    }

    func setPasswords(_ passwords: [String: String]) throws {
        guard !passwords.isEmpty else { return }
        var attemptedKeys: [String] = []
        attemptedKeys.reserveCapacity(passwords.count)
        do {
            for key in passwords.keys.sorted() {
                guard let value = passwords[key] else { continue }
                attemptedKeys.append(key)
                try setPassword(value, forKey: key)
            }
        } catch {
            for key in attemptedKeys.reversed() {
                try? removePassword(forKey: key)
            }
            throw error
        }
    }

    func removePasswords(forKeys keys: [String]) throws {
        var seen = Set<String>()
        var firstError: Error?
        for key in keys where seen.insert(key).inserted {
            do {
                try removePassword(forKey: key)
            } catch {
                firstError = firstError ?? error
            }
        }
        if let firstError {
            throw firstError
        }
    }
}

/// 仅用于测试：内存字典，不接触系统 Keychain。
public final class InMemoryCredentialStore: CredentialStore, @unchecked Sendable {
    private var storage: [String: String] = [:]
    private let lock = NSLock()

    public init() {}

    public func password(forKey key: String) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storage[key]
    }

    public func passwords(forKeys keys: [String]) throws -> [String: String] {
        guard !keys.isEmpty else { return [:] }
        lock.lock()
        defer { lock.unlock() }
        var result: [String: String] = [:]
        for key in keys {
            if let value = storage[key] {
                result[key] = value
            }
        }
        return result
    }

    public func setPassword(_ password: String, forKey key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        storage[key] = password
    }

    public func setPasswords(_ passwords: [String: String]) throws {
        guard !passwords.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        for (key, password) in passwords {
            storage[key] = password
        }
    }

    public func removePassword(forKey key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        storage[key] = nil
    }

    public func removePasswords(forKeys keys: [String]) throws {
        guard !keys.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        for key in keys {
            storage[key] = nil
        }
    }
}

/// 底层单条目 Keychain 读写原语，便于在不碰真机钥匙串的情况下完整测试聚合与迁移逻辑。
protocol KeychainRawStorage: Sendable {
    func read(service: String, account: String) throws -> Data?
    func write(_ data: Data, service: String, account: String) throws
    func delete(service: String, account: String) throws
}

private struct SystemKeychainRawStorage: KeychainRawStorage {
    func read(service: String, account: String) throws -> Data? {
        var query = baseQuery(service: service, account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw CredentialStoreError.keychain(status)
        }
        guard let data = item as? Data else {
            throw CredentialStoreError.keychain(errSecDecode)
        }
        return data
    }

    func write(_ data: Data, service: String, account: String) throws {
        let query = baseQuery(service: service, account: account)
        let updateStatus = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            if addStatus == errSecDuplicateItem {
                let retryStatus = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
                guard retryStatus == errSecSuccess else {
                    throw CredentialStoreError.keychain(retryStatus)
                }
                return
            }
            guard addStatus == errSecSuccess else {
                throw CredentialStoreError.keychain(addStatus)
            }
            return
        }
        guard updateStatus == errSecSuccess else {
            throw CredentialStoreError.keychain(updateStatus)
        }
    }

    func delete(service: String, account: String) throws {
        let status = SecItemDelete(baseQuery(service: service, account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CredentialStoreError.keychain(status)
        }
    }

    private func baseQuery(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}

/// 基于 macOS Keychain 的单条聚合 generic password 实现。
///
/// 所有独立代理密码合并保存在同一条 `vault` 记录中，避免 ad-hoc 签名版本更新后
/// 系统按单个钥匙串条目逐个弹窗要求授权；通过跨进程 `AdvisoryFileLock` 串行化
/// 读-迁-写-删流程，防止多进程并发迁移或更新导致覆盖丢密，并兼容旧版按 `proxy.<UUID>` 分散存储的条目。
public struct KeychainCredentialStore: CredentialStore {
    public static let defaultVaultAccount = "vault"

    private let service: String
    private let vaultAccount: String
    private let storage: any KeychainRawStorage
    private let fileLock: AdvisoryFileLock

    public init(service: String = "app.safarier.proxy") {
        self.init(
            service: service,
            vaultAccount: Self.defaultVaultAccount,
            storage: SystemKeychainRawStorage(),
            lockURL: Self.defaultLockURL(service: service, vaultAccount: Self.defaultVaultAccount)
        )
    }

    init(
        service: String = "app.safarier.proxy",
        vaultAccount: String = KeychainCredentialStore.defaultVaultAccount,
        storage: any KeychainRawStorage,
        lockURL: URL? = nil
    ) {
        self.service = service
        self.vaultAccount = vaultAccount
        self.storage = storage
        self.fileLock = AdvisoryFileLock(
            lockURL: lockURL ?? Self.defaultLockURL(service: service, vaultAccount: vaultAccount)
        )
    }

    private static func defaultLockURL(service: String, vaultAccount: String) -> URL {
        let baseDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        let sanitize: (String) -> String = { raw in
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
            return String(raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        }
        return baseDirectory
            .appendingPathComponent("Safarier/locks", isDirectory: true)
            .appendingPathComponent("keychain-\(sanitize(service))-\(sanitize(vaultAccount)).lock")
    }

    public func password(forKey key: String) throws -> String? {
        try passwords(forKeys: [key])[key]
    }

    public func passwords(forKeys keys: [String]) throws -> [String: String] {
        var uniqueKeys: [String] = []
        var seen = Set<String>()
        for key in keys where seen.insert(key).inserted {
            uniqueKeys.append(key)
        }
        guard !uniqueKeys.isEmpty else { return [:] }

        return try fileLock.withLock(exclusive: true, createIfMissing: true) {
            let vault = try readVault()
            var result: [String: String] = [:]
            var missing: [String] = []
            for key in uniqueKeys {
                if let value = vault?[key] {
                    result[key] = value
                } else {
                    missing.append(key)
                }
            }
            guard !missing.isEmpty else { return result }

            var migrated: [String: String] = [:]
            for key in missing where key != vaultAccount {
                guard let legacyData = try storage.read(service: service, account: key) else {
                    continue
                }
                guard let legacyPassword = String(data: legacyData, encoding: .utf8) else {
                    throw CredentialStoreError.keychain(errSecDecode)
                }
                result[key] = legacyPassword
                migrated[key] = legacyPassword
            }

            if !migrated.isEmpty {
                var updated = vault ?? [:]
                for (key, value) in migrated {
                    updated[key] = value
                }
                // 仅在聚合条目写入成功后才删旧条目，防止迁移中途失败导致密码丢失。
                if (try? writeVault(updated)) != nil {
                    for key in migrated.keys {
                        try? storage.delete(service: service, account: key)
                    }
                }
            }
            return result
        }
    }

    public func setPassword(_ password: String, forKey key: String) throws {
        try setPasswords([key: password])
    }

    public func setPasswords(_ passwords: [String: String]) throws {
        guard !passwords.isEmpty else { return }
        try fileLock.withLock(exclusive: true, createIfMissing: true) {
            var vault = try readVault() ?? [:]
            for (key, password) in passwords {
                vault[key] = password
            }
            try writeVault(vault)
            for key in passwords.keys where key != vaultAccount {
                try? storage.delete(service: service, account: key)
            }
        }
    }

    public func removePassword(forKey key: String) throws {
        try removePasswords(forKeys: [key])
    }

    public func removePasswords(forKeys keys: [String]) throws {
        var uniqueKeys: [String] = []
        var seen = Set<String>()
        for key in keys where seen.insert(key).inserted {
            uniqueKeys.append(key)
        }
        guard !uniqueKeys.isEmpty else { return }

        try fileLock.withLock(exclusive: true, createIfMissing: true) {
            if var vault = try readVault() {
                var removedAny = false
                for key in uniqueKeys where vault.removeValue(forKey: key) != nil {
                    removedAny = true
                }
                if removedAny {
                    try writeVault(vault)
                }
            }
            var firstLegacyDeleteError: Error?
            for key in uniqueKeys where key != vaultAccount {
                do {
                    try storage.delete(service: service, account: key)
                } catch {
                    firstLegacyDeleteError = firstLegacyDeleteError ?? error
                }
            }
            if let firstLegacyDeleteError {
                throw firstLegacyDeleteError
            }
        }
    }

    private func readVault() throws -> [String: String]? {
        guard let data = try storage.read(service: service, account: vaultAccount) else {
            return nil
        }
        guard let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
            throw CredentialStoreError.keychain(errSecDecode)
        }
        return decoded
    }

    private func writeVault(_ map: [String: String]) throws {
        if map.isEmpty {
            try storage.delete(service: service, account: vaultAccount)
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(map) else {
            throw CredentialStoreError.keychain(errSecDecode)
        }
        try storage.write(data, service: service, account: vaultAccount)
    }
}

public enum CredentialStoreError: Error, Equatable {
    case keychain(OSStatus)
}
