import Darwin
import Foundation
import SafarierCore

/// 本地导入文件体积与类型上限校验错误。
enum ImportFileSizeError: Error, LocalizedError, Equatable, Sendable {
    case notRegularFile
    case fileTooLarge(maxMegabytes: Int)
    case undecodable

    var errorDescription: String? {
        switch self {
        case .notRegularFile:
            return L10n.text("所选路径不是可读取的文件。")
        case .fileTooLarge(let maxMegabytes):
            return L10n.text("文件大小超过 %lld MB 上限，无法导入。", maxMegabytes)
        case .undecodable:
            return L10n.text("无法将所选文件解析为文本，请使用 UTF-8 编码的文本文件。")
        }
    }
}

/// 批量导入重名编号分配器（忽略大小写与全半角宽度判重），供预览与落盘共享，避免两套逻辑漂移。
struct BatchProxyNameAllocator: Sendable {
    private var used: Set<String>
    private var nextSuffix: [String: Int] = [:]

    init(existingNames: [String]) {
        used = Set(existingNames.map(Self.normalize))
    }

    mutating func allocate(_ raw: String) -> String {
        let base = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else { return "" }
        let key = Self.normalize(base)
        if used.insert(key).inserted { return base }
        var suffix = nextSuffix[key] ?? 2
        while !used.insert(Self.normalize("\(base) (\(suffix))")).inserted { suffix += 1 }
        nextSuffix[key] = suffix + 1
        return "\(base) (\(suffix))"
    }

    private static func normalize(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
    }
}

extension ManagerModel {
    /// 本地导入文件与内联粘贴内容的最大字节上限（4 MiB）。
    nonisolated static let maxImportFileBytes: Int = 4 * 1024 * 1024

    struct BatchProxyImportResult: Equatable {
        let imported: [ProxySettings]
        /// 本次成功落盘代理在提交数组中的下标，顺序与 `imported` 一致。
        let importedIndices: [Int]
        let skipped: [Skipped]
        let transactionError: String?
        /// 导入成功但未能清理已跳过并发重复项的临时凭据时的安全提示。
        var cleanupError: String?

        struct Skipped: Equatable {
            let index: Int
            let name: String
            let reason: String
        }
    }

    /// 判定两条代理是否为同一连接的标识（主机名大小写不敏感且去除 IPv6 方括号）。
    struct ProxyIdentity: Hashable {
        let kind: ProxyKind
        let host: String
        let port: Int
        let username: String?
        let upstream: ProxyUpstream?

        init(kind: ProxyKind, host: String, port: Int, username: String?, upstream: ProxyUpstream? = nil) {
            self.kind = kind
            self.host = host.withoutIPv6Brackets.lowercased()
            self.port = port
            self.username = username
            self.upstream = upstream
        }

        init(_ proxy: ProxySettings) {
            self.init(
                kind: proxy.kind,
                host: proxy.host,
                port: proxy.port,
                username: proxy.username,
                upstream: proxy.upstream
            )
        }
    }

    private struct PreparedBatchProxy {
        let index: Int
        let proxy: ProxySettings
        let displayName: String
        let password: String?
    }

    /// 读取前校验本地文件类型与体积上限，拒绝目录、特殊设备文件与超过 `maxImportFileBytes` 的文件。
    nonisolated static func validateImportFileSize(at url: URL) throws {
        _ = try openImportFile(at: url)
    }

    /// 通过单个文件描述符分块读取代理列表文本（支持协作取消，调用方应在后台线程执行）。
    nonisolated static func readImportText(at url: URL) throws -> String {
        // 读取过程中再次检查体积上限，防止 `fstat` 之后文件持续增长；按块读取以便响应任务取消。
        let handle = try openImportFile(at: url)
        var data = Data()
        while true {
            try Task.checkCancellation()
            guard let piece = try handle.read(upToCount: 64 * 1024), !piece.isEmpty else { break }
            data.append(piece)
            guard data.count <= maxImportFileBytes else { throw fileTooLarge }
        }
        // 仅当存在 UTF-16 BOM 时按 UTF-16 解码，防止 GBK 等偶数长度字节被误解为乱码 UTF-16。
        let encoding: String.Encoding = data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) ? .utf16 : .utf8
        guard let text = String(data: data, encoding: encoding) else { throw ImportFileSizeError.undecodable }
        return text
    }

    nonisolated static var fileTooLarge: ImportFileSizeError { .fileTooLarge(maxMegabytes: maxImportFileBytes / (1024 * 1024)) }

    /// 打开并基于文件描述符校验普通文件与大小（`O_NONBLOCK` 避免命名管道永久阻塞，规避路径 TOCTOU）。
    nonisolated private static func openImportFile(at url: URL) throws -> FileHandle {
        guard url.isFileURL else { throw ImportFileSizeError.notRegularFile }
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: url.path])
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw ImportFileSizeError.notRegularFile }
        guard info.st_size <= off_t(maxImportFileBytes) else { throw fileTooLarge }
        return handle
    }

    /// 批量导入代理的统一重名解析器（忽略大小写与全半角宽度判重，重名依次追加 ` (2)`、` (3)`…），确保预览与落盘 100% 一致。
    nonisolated static func resolveBatchProxyNames(
        draftNames: [String],
        existingNames: [String]
    ) -> [String] {
        var allocator = BatchProxyNameAllocator(existingNames: existingNames)
        return draftNames.map { allocator.allocate($0) }
    }

    /// 批量导入独立代理：无认证代理全程不触碰钥匙串；有认证代理经单锁原子批量接口 `setPasswords(_:)` 写入，
    /// 失败时通过 `removePasswords(forKeys:)` 单锁原子回滚本次新写键，零部分残留且绝不损及存量聚合钥匙串。
    /// 同批重复项与已保存同连接代理会自动跳过，重复导入同一列表不会产生重复条目。
    func importProxiesBatch(
        _ items: [(proxy: ProxySettings, password: String?)],
        selectFirstImported: Bool = true
    ) -> BatchProxyImportResult {
        let prepared = prepareBatchProxyCandidates(items)
        do {
            return try commitPreparedBatchProxies(
                prepared.validated,
                skipped: prepared.skipped,
                selectFirstImported: selectFirstImported
            )
        } catch {
            let reason = DisplayText.describe(error)
            var allSkipped = prepared.skipped
            for candidate in prepared.validated {
                allSkipped.append(.init(index: candidate.index, name: candidate.displayName, reason: reason))
            }
            return BatchProxyImportResult(imported: [], importedIndices: [], skipped: allSkipped, transactionError: reason)
        }
    }

    private func prepareBatchProxyCandidates(
        _ items: [(proxy: ProxySettings, password: String?)]
    ) -> (validated: [PreparedBatchProxy], skipped: [BatchProxyImportResult.Skipped]) {
        struct Connection: Hashable {
            let identity: ProxyIdentity
            let password: String?
        }
        var validated: [PreparedBatchProxy] = []
        var skipped: [BatchProxyImportResult.Skipped] = []
        var seen: Set<Connection> = []

        for (index, item) in items.enumerated() {
            let baseName = item.proxy.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let host = item.proxy.host.trimmingCharacters(in: .whitespacesAndNewlines)
            let username = item.proxy.username?.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = baseName.isEmpty ? "\(DisplayText.proxyKind(item.proxy.kind)) · \(host)" : baseName
            do {
                guard !host.isEmpty else { throw ProxyManagementError.emptyHost }
                guard (1...65535).contains(item.proxy.port) else { throw ProxyManagementError.invalidPort }
                if username?.isEmpty == true { throw ProxyManagementError.emptyUsername }
                if username != nil, item.password?.isEmpty != false {
                    throw ProxyManagementError.missingPassword
                }
                // 为每条新代理预分配独立 UUID，确保与存量代理完全隔离，回滚清理绝不误删存量密钥。
                let candidate = ProxySettings(
                    id: UUID(),
                    name: displayName,
                    kind: item.proxy.kind,
                    host: host,
                    port: item.proxy.port,
                    username: username,
                    upstream: item.proxy.upstream
                )
                try candidate.validate()
                guard seen.insert(Connection(identity: ProxyIdentity(candidate), password: username == nil ? nil : item.password)).inserted else {
                    skipped.append(.init(index: index, name: displayName, reason: L10n.text("与前面的一条重复。")))
                    continue
                }
                validated.append(PreparedBatchProxy(
                    index: index,
                    proxy: candidate,
                    displayName: displayName,
                    password: username != nil ? item.password : nil
                ))
            } catch {
                skipped.append(.init(index: index, name: displayName, reason: DisplayText.describe(error)))
            }
        }
        return (validated, skipped)
    }

    private func commitPreparedBatchProxies(
        _ prepared: [PreparedBatchProxy],
        skipped alreadySkipped: [BatchProxyImportResult.Skipped],
        selectFirstImported: Bool
    ) throws -> BatchProxyImportResult {
        var skipped = alreadySkipped
        func skipSaved(_ candidate: PreparedBatchProxy, as saved: ProxySettings) {
            skipped.append(.init(index: candidate.index, name: candidate.displayName, reason: L10n.text("已保存为「%@」。", saved.name)))
        }

        var knownPasswords: [UUID: String] = [:]
        let validated = try skippingSavedLogins(prepared, in: workspace.proxies.all(), knownPasswords: &knownPasswords, onSkip: skipSaved)
        guard !validated.isEmpty else {
            return BatchProxyImportResult(imported: [], importedIndices: [], skipped: skipped, transactionError: nil)
        }

        let passwordsToWrite: [String: String] = Dictionary(
            uniqueKeysWithValues: validated.compactMap { candidate in
                guard let password = candidate.password else { return nil }
                return (candidate.proxy.credentialKey, password)
            }
        )
        let writtenCredentialKeys = passwordsToWrite.keys.sorted()

        do {
            if !passwordsToWrite.isEmpty {
                // 单锁原子批量写入聚合钥匙串（单条 vault），避免逐条弹窗与部分写入残留。
                try credentials.setPasswords(passwordsToWrite)
            }

            var importedIndices: [Int] = []
            var unusedKeys: [String] = []
            let inserted: [ProxySettings] = try workspace.proxies.mutateAll { records in
                // 写盘期间其他进程可能已保存相同代理；复用 `knownPasswords` 仅对新增的可能冲突项读取钥匙串。
                let unsaved = skippingSavedLogins(validated, in: records, knownPasswords: &knownPasswords) { candidate, saved in
                    if candidate.password != nil {
                        unusedKeys.append(candidate.proxy.credentialKey)
                    }
                    skipSaved(candidate, as: saved)
                }
                // 预建无认证存量代理索引，将查重复杂度从 O(N × M) 降至 O(N + M)。
                var savedUnauthenticatedByIdentity: [ProxyIdentity: ProxySettings] = [:]
                savedUnauthenticatedByIdentity.reserveCapacity(records.count)
                for record in records where record.username == nil {
                    let identity = ProxyIdentity(record)
                    if savedUnauthenticatedByIdentity[identity] == nil {
                        savedUnauthenticatedByIdentity[identity] = record
                    }
                }
                var fresh: [PreparedBatchProxy] = []
                fresh.reserveCapacity(unsaved.count)
                for candidate in unsaved {
                    if candidate.proxy.username == nil,
                       let saved = savedUnauthenticatedByIdentity[ProxyIdentity(candidate.proxy)] {
                        skipSaved(candidate, as: saved)
                    } else {
                        fresh.append(candidate)
                    }
                }
                let resolvedNames = Self.resolveBatchProxyNames(
                    draftNames: fresh.map(\.displayName),
                    existingNames: records.map(\.name)
                )
                var workingRecords = records
                var ready: [ProxySettings] = []
                for (candidate, resolvedName) in zip(fresh, resolvedNames) {
                    var proxy = candidate.proxy
                    proxy.name = resolvedName
                    _ = try workspace.validateProxyChain(proxy, among: workingRecords)
                    workingRecords.append(proxy)
                    ready.append(proxy)
                    importedIndices.append(candidate.index)
                }
                records = workingRecords
                return ready
            }

            var cleanupError: String?
            if !unusedKeys.isEmpty {
                do {
                    try credentials.removePasswords(forKeys: unusedKeys)
                } catch {
                    cleanupError = ProxyManagementError.unusedCredentialsCleanupWarning(count: unusedKeys.count)
                }
            }

            if !inserted.isEmpty {
                reload()
                if selectFirstImported, let first = inserted.first {
                    selection = .proxy(first.id)
                }
            }
            return BatchProxyImportResult(
                imported: inserted,
                importedIndices: importedIndices,
                skipped: skipped,
                transactionError: nil,
                cleanupError: cleanupError
            )
        } catch let transactionError {
            // 事务失败回滚：通过单锁原子批量删除接口仅清理本次新分配 UUID 的键，绝不触碰存量代理密钥，也绝不引导手删聚合钥匙串。
            if !writtenCredentialKeys.isEmpty {
                do {
                    try credentials.removePasswords(forKeys: writtenCredentialKeys)
                } catch {
                    throw ProxyManagementError.credentialCleanupFailed(
                        count: writtenCredentialKeys.count,
                        reason: DisplayText.describe(transactionError)
                    )
                }
            }
            throw transactionError
        }
    }

    /// 跳过已保存且密码完全一致的登录项。仅当协议、主机、端口、用户名、前置全部匹配时才通过 `passwords(forKeys:)`
    /// 批量读取存量密码；读取失败时保守允许继续导入。
    private func skippingSavedLogins(
        _ prepared: [PreparedBatchProxy],
        in records: [ProxySettings],
        knownPasswords passwords: inout [UUID: String],
        onSkip: (PreparedBatchProxy, ProxySettings) -> Void
    ) -> [PreparedBatchProxy] {
        guard prepared.contains(where: { $0.password != nil }) else { return prepared }
        let saved = Dictionary(grouping: records.filter { $0.username != nil }, by: ProxyIdentity.init)

        var recordsToLoad: [ProxySettings] = []
        var seenRecordIDs = Set<UUID>()
        for candidate in prepared where candidate.password != nil {
            for record in saved[ProxyIdentity(candidate.proxy)] ?? [] {
                if passwords[record.id] == nil, seenRecordIDs.insert(record.id).inserted {
                    recordsToLoad.append(record)
                }
            }
        }
        if !recordsToLoad.isEmpty {
            let loaded = (try? credentials.passwords(forKeys: recordsToLoad.map(\.credentialKey))) ?? [:]
            for record in recordsToLoad {
                passwords[record.id] = loaded[record.credentialKey] ?? ""
            }
        }

        return prepared.filter { candidate in
            guard let password = candidate.password else { return true }
            for record in saved[ProxyIdentity(candidate.proxy)] ?? [] {
                if passwords[record.id] == password {
                    onSkip(candidate, record)
                    return false
                }
            }
            return true
        }
    }
}
