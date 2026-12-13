import Darwin
import Foundation
import os

/// 文件元数据指纹：用于在零文件读取开销下判断磁盘 JSON 文件是否发生变化。
private struct JSONFileFingerprint: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let mtimeSec: Int
    let mtimeNsec: Int
    let ctimeSec: Int
    let ctimeNsec: Int

    init(_ st: Darwin.stat) {
        self.device = st.st_dev
        self.inode = st.st_ino
        self.size = st.st_size
        self.mtimeSec = st.st_mtimespec.tv_sec
        self.mtimeNsec = st.st_mtimespec.tv_nsec
        self.ctimeSec = st.st_ctimespec.tv_sec
        self.ctimeNsec = st.st_ctimespec.tv_nsec
    }
}

/// 进程级 JSON 文档快照缓存：按规范化文件路径与 `Record` 元类型隔离存储，由 `OSAllocatedUnfairLock` 保护。
internal enum JSONDocumentSnapshotCache {
    private struct CacheKey: Hashable, Sendable {
        let path: String
        let recordTypeID: UInt
    }

    private struct CacheEntry: Sendable {
        let fingerprint: JSONFileFingerprint
        let records: any Sendable
        var lastAccessTick: UInt64
    }

    private struct State: Sendable {
        var entries: [CacheKey: CacheEntry] = [:]
        var decodeCounts: [String: Int] = [:]
        var cacheHitCounts: [String: Int] = [:]
        var accessTick: UInt64 = 0
    }

    static let maxEntries = 128
    private static let stateLock = OSAllocatedUnfairLock<State>(initialState: State())

    static func resetMetrics() {
        stateLock.withLock { state in
            state.decodeCounts.removeAll()
            state.cacheHitCounts.removeAll()
        }
    }

    static func invalidateAll() {
        stateLock.withLock { state in
            state.entries.removeAll()
        }
    }

    static func decodeCount(for fileURL: URL) -> Int {
        let path = canonicalPath(for: fileURL)
        return stateLock.withLock { $0.decodeCounts[path, default: 0] }
    }

    static func cacheHitCount(for fileURL: URL) -> Int {
        let path = canonicalPath(for: fileURL)
        return stateLock.withLock { $0.cacheHitCounts[path, default: 0] }
    }

    fileprivate static func typeIdentifier<Record>(_ type: Record.Type) -> UInt {
        UInt(bitPattern: ObjectIdentifier(type))
    }

    /// 规范化文件路径：若文件存在则直接解析符号链接，否则向上解析最近存在的祖先目录再拼回余下路径段，
    /// 确保 `/var` 与 `/private/var` 等 symlink 前缀在文件创建前后与删除后保持完全一致。
    static func canonicalPath(for fileURL: URL) -> String {
        let standardized = fileURL.standardizedFileURL
        var st = Darwin.stat()
        if lstat(standardized.path, &st) == 0 {
            return standardized.resolvingSymlinksInPath().standardizedFileURL.path
        }

        var missingComponents: [String] = []
        var cursor = standardized
        while true {
            let parent = cursor.deletingLastPathComponent()
            if lstat(cursor.path, &st) == 0 || parent.path == cursor.path {
                break
            }
            missingComponents.append(cursor.lastPathComponent)
            cursor = parent
        }

        var resolved = cursor.resolvingSymlinksInPath().standardizedFileURL
        for component in missingComponents.reversed() {
            resolved.appendPathComponent(component)
        }
        return resolved.standardizedFileURL.path
    }

    fileprivate static func lookup<Record: Sendable>(
        path: String,
        recordTypeID: UInt,
        fingerprint: JSONFileFingerprint
    ) -> [Record]? {
        let key = CacheKey(path: path, recordTypeID: recordTypeID)
        return stateLock.withLock { state in
            guard var entry = state.entries[key],
                  entry.fingerprint == fingerprint,
                  let records = entry.records as? [Record] else {
                return nil
            }
            state.accessTick &+= 1
            entry.lastAccessTick = state.accessTick
            state.entries[key] = entry
            state.cacheHitCounts[path, default: 0] += 1
            return records
        }
    }

    fileprivate static func recordDecodeAndMaybeStore<Record: Sendable>(
        path: String,
        recordTypeID: UInt,
        fingerprint: JSONFileFingerprint,
        records: [Record],
        shouldStore: Bool
    ) {
        let key = CacheKey(path: path, recordTypeID: recordTypeID)
        stateLock.withLock { state in
            state.decodeCounts[path, default: 0] += 1
            guard shouldStore else {
                state.entries.removeValue(forKey: key)
                return
            }
            if state.entries[key] == nil, state.entries.count >= maxEntries {
                if let oldestKey = state.entries.min(by: { $0.value.lastAccessTick < $1.value.lastAccessTick })?.key {
                    state.entries.removeValue(forKey: oldestKey)
                }
            }
            state.accessTick &+= 1
            state.entries[key] = CacheEntry(
                fingerprint: fingerprint,
                records: records,
                lastAccessTick: state.accessTick
            )
        }
    }

    fileprivate static func invalidate(for fileURL: URL) {
        invalidate(path: canonicalPath(for: fileURL))
    }

    fileprivate static func invalidate(path: String) {
        stateLock.withLock { state in
            let keysToRemove = state.entries.keys.filter { $0.path == path }
            for key in keysToRemove {
                state.entries.removeValue(forKey: key)
            }
        }
    }

    fileprivate static func invalidate(path: String, recordTypeID: UInt) {
        let key = CacheKey(path: path, recordTypeID: recordTypeID)
        stateLock.withLock { state in
            _ = state.entries.removeValue(forKey: key)
        }
    }
}

/// 通用的本地 JSON 元数据存储：带版本号，原子写入，文件不存在时视为空列表。
/// 含自定义出站等敏感字段的记录使用私有文件写入。
public final class JSONDocumentStore<Record: Codable & Sendable>: @unchecked Sendable {
    public struct Document: Codable {
        public var version: Int
        public var records: [Record]
    }

    // 旧版不认识 upstream，却能把代理解码成单跳；只有代理文档支持版本 2。
    public static var currentVersion: Int { Record.self == ProxySettings.self ? 2 : 1 }

    public let fileURL: URL
    private let privateFile: Bool

    public init(fileURL: URL, privateFile: Bool = false) {
        self.fileURL = fileURL
        self.privateFile = privateFile
    }

    public func load() throws -> [Record] {
        let canonicalPath = JSONDocumentSnapshotCache.canonicalPath(for: fileURL)
        let recordTypeID = JSONDocumentSnapshotCache.typeIdentifier(Record.self)

        var st = Darwin.stat()
        if stat(fileURL.path, &st) != 0 {
            let code = errno
            JSONDocumentSnapshotCache.invalidate(path: canonicalPath)
            if code == ENOENT || code == ENOTDIR {
                return []
            }
            // 其他错误（如权限不足）继续走原读取路径以保留精确错误语义。
            let data = try Data(contentsOf: fileURL)
            return try Self.decode(data)
        }

        let fingerprint = JSONFileFingerprint(st)
        if let cached: [Record] = JSONDocumentSnapshotCache.lookup(
            path: canonicalPath,
            recordTypeID: recordTypeID,
            fingerprint: fingerprint
        ) {
            return cached
        }

        let records: [Record]
        do {
            let data = try Data(contentsOf: fileURL)
            records = try Self.decode(data)
        } catch {
            JSONDocumentSnapshotCache.invalidate(path: canonicalPath, recordTypeID: recordTypeID)
            throw error
        }

        // 若读取与解码期间文件再次被并发修改或替换，避免把可能过期的数据写回缓存。
        var postSt = Darwin.stat()
        let shouldStore = stat(fileURL.path, &postSt) == 0 && JSONFileFingerprint(postSt) == fingerprint
        JSONDocumentSnapshotCache.recordDecodeAndMaybeStore(
            path: canonicalPath,
            recordTypeID: recordTypeID,
            fingerprint: fingerprint,
            records: records,
            shouldStore: shouldStore
        )
        return records
    }

    public func save(_ records: [Record]) throws {
        let data = try Self.encode(records)
        if privateFile {
            // 先确保 0700 父目录与 0600 临时文件再原子替换，避免首次保存时短暂暴露认证信息。
            try FileSystemSecurity.writePrivateAtomically(data, to: fileURL)
        } else {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: fileURL, options: .atomic)
        }
        // 写入成功后立即使当前路径缓存失效，避免写后外部并发替换带来的 stat 竞态。
        JSONDocumentSnapshotCache.invalidate(for: fileURL)
    }

    public static func encode(_ records: [Record]) throws -> Data {
        let encoder = JSONEncoder()
        // 用默认的参考日秒数（Double）：能精确往返。ISO 8601 会丢掉秒以下精度，读回的记录就不再相等。
        encoder.dateEncodingStrategy = .deferredToDate
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        // 含任一前置时，整个文件必须让旧版拒绝读取。无前置的代理仍保留旧版兼容性。
        let hasUpstream = (records as? [ProxySettings])?.contains { $0.upstream != nil } == true
        return try encoder.encode(Document(version: hasUpstream ? 2 : 1, records: records))
    }

    public static func decode(_ data: Data) throws -> [Record] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .deferredToDate
        let document = try decoder.decode(Document.self, from: data)
        guard document.version <= currentVersion else {
            throw StoreError.unsupportedVersion(document.version)
        }
        return document.records
    }

    public enum StoreError: Error, Equatable {
        case unsupportedVersion(Int)
    }
}

public extension FileManager {
    /// `~/Library/Application Support/Safarier/`；设置了 `SAFARIER_HOME` 时改用该目录（测试、冒烟用）。
    static func safarierSupportDirectory() throws -> URL {
        if let override = ProcessInfo.processInfo.environment["SAFARIER_HOME"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        return base.appendingPathComponent("Safarier", isDirectory: true)
    }
}
