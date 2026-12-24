import Foundation
import SafarierCore

/// 批量代理导入弹窗的会话状态与解析编排，独立于视图层便于单元测试文件读取、上限保护与预览结果。
@MainActor
final class BatchProxyImportSession: ObservableObject {
    /// 预览列表单行视图模型：刻意不保留明文密码，`hasLogin` 仅表示是否含认证。
    struct Row: Identifiable, Equatable {
        enum State: Equatable {
            case ready(name: String, detail: String, hasLogin: Bool)
            case duplicate(ofLine: Int)
            case rejected(ProxyParseFailure)
        }

        let id: Int
        let state: State
    }

    /// 批量预览快照：单遍生成 `rows` 与计数并缓存，避免 SwiftUI `body` 重绘重算全部预览行。
    struct Preview: Equatable {
        let rows: [Row]
        let readyCount: Int
        let rejectedCount: Int
    }

    private struct PreviewCacheKey: Equatable {
        let parseGeneration: Int
        let defaultKind: ProxyKind
        let existingNames: [String]
    }

    typealias Item = (proxy: ProxySettings, password: String?)

    /// 单批导入上限，避免单次大列表拖慢预览渲染或令单条聚合钥匙串过大。
    nonisolated static let maxProxies = 2000
    /// 小文本直接同步解析，避免输入时预览闪烁。
    nonisolated static let maxImmediateBytes = 64 * 1024

    @Published private(set) var text = ""
    @Published private(set) var lines: [BatchProxyParseLine] = []
    @Published private(set) var isLoadingFile = false
    @Published private(set) var isParsing = false
    @Published var report: String?
    @Published var defaultKind: ProxyKind = .socks5

    private let readFile: @Sendable (URL) throws -> String
    private var parseBatch: @Sendable (String) -> [BatchProxyParseLine]
    /// 任何令进行中读取或解析失效的操作都会递增对应代次。
    private var loadGeneration = 0
    private var parseGeneration = 0
    private var needsReparse = false
    private(set) var loadTask: Task<Void, Never>?
    private var readTask: Task<String, Error>?
    private(set) var parseTask: Task<Void, Never>?
    private var parseWorkerTask: Task<[BatchProxyParseLine], Never>?
    private var previewCache: (key: PreviewCacheKey, preview: Preview)?
    /// 单测观测：预览重算次数。
    private(set) var previewComputeCount = 0

    init(readFile: @escaping @Sendable (URL) throws -> String = { try ManagerModel.readImportText(at: $0) }) {
        self.readFile = readFile
        self.parseBatch = { ProxyStringParser.parseBatch($0) }
    }

    static func makeForTesting(
        readFile: @escaping @Sendable (URL) throws -> String = { try ManagerModel.readImportText(at: $0) },
        parseBatch: @escaping @Sendable (String) -> [BatchProxyParseLine]
    ) -> BatchProxyImportSession {
        let session = BatchProxyImportSession(readFile: readFile)
        session.parseBatch = parseBatch
        return session
    }

    /// 键盘输入、剪贴板粘贴与文件加载均统一经由此入口，共享同一体积上限校验。
    func setText(_ newText: String) {
        guard newText != text else { return }
        guard newText.utf8.count <= ManagerModel.maxImportFileBytes else {
            report = L10n.text("文本超过 %lld MB 上限，没有粘贴。", ManagerModel.maxImportFileBytes / (1024 * 1024))
            return
        }
        cancelLoading()
        cancelParsing()
        needsReparse = false
        report = nil
        text = newText
        startParsing(newText)
    }

    /// 切回批量导入页时若此前解析被取消，自动恢复解析当前文本。
    func reparseIfNeeded() {
        guard needsReparse, !isParsing else { return }
        needsReparse = false
        startParsing(text)
    }

    private func startParsing(_ content: String) {
        previewCache = nil
        parseGeneration += 1
        guard content.utf8.count > Self.maxImmediateBytes else {
            isParsing = false
            lines = parseBatch(content)
            return
        }
        lines = []
        isParsing = true
        let expected = parseGeneration
        let parser = parseBatch
        let worker = Task.detached(priority: .userInitiated) { parser(content) }
        parseWorkerTask = worker
        parseTask = Task { [weak self] in
            let parsed = await worker.value
            guard let self, self.parseGeneration == expected, !Task.isCancelled else { return }
            self.parseWorkerTask = nil
            self.parseTask = nil
            self.lines = parsed
            self.previewCache = nil
            self.isParsing = false
        }
    }

    func load(_ url: URL) {
        cancelLoading()
        report = nil
        isLoadingFile = true
        let expected = loadGeneration
        let read = readFile
        let reading = Task.detached(priority: .userInitiated) { try read(url) }
        readTask = reading
        loadTask = Task { [weak self] in
            let result = await reading.result
            guard let self, self.loadGeneration == expected else { return }
            self.isLoadingFile = false
            switch result {
            case .success(let content): self.setText(content)
            case .failure(let error): self.report = DisplayText.describe(error)
            }
        }
    }

    /// 停止进行中的文件读取，保留此前已有文本。
    func cancelLoading() {
        readTask?.cancel()
        readTask = nil
        loadGeneration += 1
        isLoadingFile = false
    }

    /// 停止进行中的后台批量解析，释放 CPU 并丢弃过期解析结果。
    func cancelParsing() {
        if isParsing {
            needsReparse = true
        }
        parseWorkerTask?.cancel()
        parseWorkerTask = nil
        parseTask?.cancel()
        parseTask = nil
        parseGeneration += 1
        isParsing = false
        previewCache = nil
    }

    // MARK: - 预览与导入

    /// 去重后的可导入候选条目。
    var candidates: [(line: Int, item: Item)] {
        var seen: Set<Connection> = []
        return lines.compactMap { line in
            guard let connection = connectionKey(line), seen.insert(connection).inserted, let parsed = line.parsed else { return nil }
            let proxy = ProxySettings(
                name: parsed.defaultDisplayName(fallbackKind: defaultKind),
                kind: parsed.kind ?? defaultKind,
                host: parsed.host,
                port: parsed.port,
                username: parsed.username
            )
            return (line: line.lineNumber, item: (proxy: proxy, password: parsed.password))
        }
    }

    /// 按 `(parseGeneration, defaultKind, existingNames)` 缓存单遍预览行与有效/无效计数。
    func preview(existingNames: [String]) -> Preview {
        let key = PreviewCacheKey(
            parseGeneration: parseGeneration,
            defaultKind: defaultKind,
            existingNames: existingNames
        )
        if let cached = previewCache, cached.key == key {
            return cached.preview
        }
        previewComputeCount += 1

        var allocator = BatchProxyNameAllocator(existingNames: existingNames)
        var firstLine: [Connection: Int] = [:]
        firstLine.reserveCapacity(lines.count)
        var rows: [Row] = []
        rows.reserveCapacity(lines.count)
        var readyCount = 0
        var rejectedCount = 0

        for line in lines {
            guard let connection = connectionKey(line), let parsed = line.parsed else {
                rejectedCount += 1
                rows.append(Row(id: line.id, state: .rejected(line.failure ?? .unrecognized)))
                continue
            }
            if let existingLine = firstLine[connection] {
                rows.append(Row(id: line.id, state: .duplicate(ofLine: existingLine)))
                continue
            }
            firstLine[connection] = line.lineNumber
            let effectiveKind = parsed.kind ?? defaultKind
            let name = allocator.allocate(parsed.defaultDisplayName(fallbackKind: defaultKind))
            readyCount += 1
            rows.append(Row(id: line.id, state: .ready(
                name: name,
                detail: "\(DisplayText.proxyKind(effectiveKind)) · \(parsed.endpoint)",
                hasLogin: parsed.username != nil
            )))
        }

        let result = Preview(rows: rows, readyCount: readyCount, rejectedCount: rejectedCount)
        previewCache = (key, result)
        return result
    }

    func rows(existingNames: [String]) -> [Row] {
        preview(existingNames: existingNames).rows
    }

    private struct Connection: Hashable {
        let identity: ManagerModel.ProxyIdentity
        let password: String?
    }

    private func connectionKey(_ line: BatchProxyParseLine) -> Connection? {
        guard line.failure == nil, let parsed = line.parsed else { return nil }
        let identity = ManagerModel.ProxyIdentity(
            kind: parsed.kind ?? defaultKind,
            host: parsed.host,
            port: parsed.port,
            username: parsed.username
        )
        return Connection(identity: identity, password: parsed.password)
    }

    /// 保存全部有效行；若无需用户继续处理返回 `true`，否则移除已完成行并通过 `report` 汇报详情。
    func importAll(into model: ManagerModel) -> Bool {
        guard !isLoadingFile, !isParsing else { return false }
        let candidates = self.candidates
        guard candidates.count <= Self.maxProxies else {
            report = L10n.text("一次最多导入 %lld 条代理，请分批导入。", Self.maxProxies)
            return false
        }
        let rejectedLines = Set(lines.filter { $0.failure != nil }.map(\.lineNumber))
        let result = model.importProxiesBatch(candidates.map { $0.item })
        if let error = result.transactionError {
            report = L10n.text("导入失败，没有保存任何代理：%@", error)
            return false
        }
        guard !rejectedLines.isEmpty || !result.skipped.isEmpty || result.cleanupError != nil else { return true }

        // 已跳过的重复代理也视作完成，只保留需要用户修正的失败行与注释。
        let done = Set(lines.map(\.lineNumber)).subtracting(rejectedLines)
        setText(Self.removingPhysicalLines(done, from: text))
        var parts = [L10n.text("已导入 %lld 条代理。", result.imported.count)]
        if !result.skipped.isEmpty {
            let details = result.skipped.prefix(3).map { L10n.text("%@：%@", $0.name, $0.reason) }.joined(separator: L10n.text("；"))
            parts.append(L10n.text("跳过 %lld 条（%@）", result.skipped.count, details))
        }
        if !rejectedLines.isEmpty { parts.append(L10n.text("剩下 %lld 行需要修改。", rejectedLines.count)) }
        if let error = result.cleanupError { parts.append(error) }
        report = parts.joined(separator: " ")
        return false
    }

    /// 与 `ProxyStringParser.parseBatch` 保持一致的 1-based 物理行号切分，保留注释与失败行。
    nonisolated static func removingPhysicalLines(_ numbers: Set<Int>, from raw: String) -> String {
        guard !numbers.isEmpty else { return raw }
        return ProxyStringParser.physicalLines(raw).enumerated()
            .filter { !numbers.contains($0.offset + 1) }
            .map { $0.element }
            .joined(separator: "\n")
    }
}
