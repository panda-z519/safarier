import Darwin
import Foundation
import SafarierCore
import SafarierNetwork

/// 订阅来源编辑与校验模式（供视图层与模型层共用，确保远程链接、本地文件与内联文本严格隔离）。
enum SubscriptionSourceInputMode: Equatable, Sendable {
    case remoteURL
    case localFile
    case inlineContent
}

/// 本地导入文件体积与类型上限校验错误。
enum ImportFileSizeError: Error, LocalizedError, Equatable, Sendable {
    case notRegularFile
    case fileTooLarge(maxMegabytes: Int)

    var errorDescription: String? {
        switch self {
        case .notRegularFile:
            return L10n.text("所选路径不是可读取的文件。")
        case .fileTooLarge(let maxMegabytes):
            return L10n.text("文件大小超过 %lld MB 上限，无法导入。", maxMegabytes)
        }
    }
}

/// 订阅来源输入校验失败（文案已脱敏，不含敏感凭据或完整令牌链接）。
struct SubscriptionSourceValidationError: Error, LocalizedError, Equatable, Sendable {
    let message: String

    var errorDescription: String? { message }
}

extension ManagerModel {
    /// 本地导入文件与内联粘贴内容的最大字节上限（4 MiB）。
    nonisolated static let maxImportFileBytes: Int = 4 * 1024 * 1024

    /// 读取前校验本地文件类型与体积上限，拒绝目录、特殊设备文件与超过 `maxImportFileBytes` 的文件。
    nonisolated static func validateImportFileSize(at url: URL) throws {
        guard url.isFileURL else {
            throw ImportFileSizeError.notRegularFile
        }
        let resolvedPath = canonicalLocalFilePath(for: url)
        let attributes = try FileManager.default.attributesOfItem(atPath: resolvedPath)
        guard (attributes[.type] as? FileAttributeType) == .typeRegular else {
            throw ImportFileSizeError.notRegularFile
        }
        let fileSize = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        if fileSize > Int64(maxImportFileBytes) {
            throw ImportFileSizeError.fileTooLarge(maxMegabytes: maxImportFileBytes / (1024 * 1024))
        }
    }

    /// 批量导入代理的统一重名解析器（大小写不敏感判重，重名依次追加 ` (2)`、` (3)`…），确保预览与落盘 100% 一致。
    nonisolated static func resolveBatchProxyNames(
        draftNames: [String],
        existingNames: [String]
    ) -> [String] {
        var usedNormalized = Set(
            existingNames
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
        var resolved: [String] = []
        resolved.reserveCapacity(draftNames.count)

        for raw in draftNames {
            let base = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if base.isEmpty {
                resolved.append("")
                continue
            }
            let lowerBase = base.lowercased()
            if usedNormalized.insert(lowerBase).inserted {
                resolved.append(base)
                continue
            }
            var suffix = 2
            while true {
                let candidate = "\(base) (\(suffix))"
                if usedNormalized.insert(candidate.lowercased()).inserted {
                    resolved.append(candidate)
                    break
                }
                suffix += 1
            }
        }
        return resolved
    }

    /// 按模式严格校验订阅来源输入；失败返回脱敏中文提示，通过返回 `nil`。
    nonisolated static func validateSubscriptionSourceInput(
        _ raw: String,
        mode: SubscriptionSourceInputMode,
        subscriptionID: UUID,
        inlineDirectory: URL
    ) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        switch mode {
        case .remoteURL:
            guard !trimmed.isEmpty,
                  !trimmed.contains(where: \.isNewline),
                  let url = URL(string: trimmed),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = url.host,
                  !host.isEmpty else {
                return L10n.text("请输入以 http:// 或 https:// 开头的有效远程订阅链接。")
            }
            return nil

        case .localFile:
            if let remote = InlineSubscription.subscriptionURL(from: trimmed),
               let scheme = remote.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                return L10n.text("检测到远程链接，本地文件模式仅支持选择本机订阅文件。")
            }
            guard let fileURL = resolveLocalFileURL(from: trimmed) else {
                return L10n.text("请输入或选择有效的本地订阅文件路径。")
            }
            if isForbiddenInlineFile(fileURL, subscriptionID: subscriptionID, inlineDirectory: inlineDirectory) {
                return L10n.text("禁止引用应用内部其他订阅的缓存文件，请选择外部本地文件。")
            }
            let resolvedPath = canonicalLocalFilePath(for: fileURL)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: resolvedPath, isDirectory: &isDirectory),
                  !isDirectory.boolValue else {
                return L10n.text("本地订阅文件不存在或无法读取，请重新选择。")
            }
            guard FileManager.default.isReadableFile(atPath: resolvedPath) else {
                return L10n.text("本地订阅文件无读取权限，请检查文件权限后重试。")
            }
            do {
                try validateImportFileSize(at: fileURL)
            } catch {
                return DisplayText.describe(error)
            }
            return nil

        case .inlineContent:
            guard !trimmed.isEmpty else {
                return L10n.text("节点或配置内容不能为空。")
            }
            if trimmed.utf8.count > maxImportFileBytes {
                return L10n.text("粘贴内容超过 %lld MB 上限，请精简后重试。", maxImportFileBytes / (1024 * 1024))
            }
            if let url = InlineSubscription.subscriptionURL(from: trimmed) {
                if url.isFileURL {
                    return L10n.text("检测到本地文件路径，请改用本地文件模式导入。")
                }
                return L10n.text("检测到远程订阅链接，请改用远程订阅链接模式导入。")
            }
            return nil
        }
    }

    /// 解析 `file://` 或标准本地文件路径（支持 `/`、`~/`、`./`、`../`），排除含换行或非 `file` scheme 的输入。
    nonisolated private static func resolveLocalFileURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isNewline) else { return nil }
        if let parsed = URL(string: trimmed), let scheme = parsed.scheme?.lowercased() {
            guard scheme == "file", parsed.isFileURL, !parsed.path.isEmpty else { return nil }
            return parsed
        }
        guard trimmed.hasPrefix("/") || trimmed.hasPrefix("~/") || trimmed.hasPrefix("./") || trimmed.hasPrefix("../") else {
            return nil
        }
        let expanded = (trimmed as NSString).expandingTildeInPath
        guard !expanded.isEmpty else { return nil }
        return URL(fileURLWithPath: expanded)
    }

    /// 使用 POSIX `realpath` 获取真实路径，并在存在时读取卷记录的规范大小写路径。
    nonisolated private static func realPathWithCanonicalCase(_ path: String) -> String? {
        guard let resolvedCString = Darwin.realpath(path, nil) else { return nil }
        defer { Darwin.free(resolvedCString) }
        let resolved = String(cString: resolvedCString)
        if let canonical = try? URL(fileURLWithPath: resolved)
            .resourceValues(forKeys: [.canonicalPathKey])
            .canonicalPath,
           !canonical.isEmpty {
            return trimmingTrailingSlashes(canonical)
        }
        return trimmingTrailingSlashes(resolved)
    }

    nonisolated private static func trimmingTrailingSlashes(_ path: String) -> String {
        var result = path
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    /// 规范化本地文件路径：按 POSIX 规则先解引用符号链接再处理 `..`，严禁在解引用前词法折叠。
    /// 当末级路径段尚不存在或含悬空符号链接时，逐分量推进并在回退到真实祖先目录时再次执行 `realpath`。
    nonisolated private static func canonicalLocalFilePath(for fileURL: URL) -> String {
        let rawPath = fileURL.path
        if let direct = realPathWithCanonicalCase(rawPath) {
            return direct
        }

        let absoluteRawPath: String
        if rawPath.hasPrefix("/") {
            absoluteRawPath = rawPath
        } else {
            absoluteRawPath = (FileManager.default.currentDirectoryPath as NSString).appendingPathComponent(rawPath)
        }

        var stack = Array(
            absoluteRawPath
                .split(separator: "/", omittingEmptySubsequences: true)
                .map(String.init)
                .reversed()
        )
        var resolvedBase = realPathWithCanonicalCase("/") ?? "/"
        var pendingMissing: [String] = []
        var symlinkDepth = 0
        let maxSymlinkDepth = 40

        while let component = stack.popLast() {
            if component.isEmpty || component == "." {
                continue
            }
            if component == ".." {
                if !pendingMissing.isEmpty {
                    pendingMissing.removeLast()
                } else {
                    let parent = (resolvedBase as NSString).deletingLastPathComponent
                    resolvedBase = realPathWithCanonicalCase(parent) ?? trimmingTrailingSlashes(parent)
                }
                continue
            }

            if !pendingMissing.isEmpty {
                pendingMissing.append(component)
                continue
            }

            let candidate = (resolvedBase as NSString).appendingPathComponent(component)
            if let real = realPathWithCanonicalCase(candidate) {
                resolvedBase = real
                continue
            }

            var st = Darwin.stat()
            if lstat(candidate, &st) == 0,
               (st.st_mode & S_IFMT) == S_IFLNK,
               symlinkDepth < maxSymlinkDepth,
               let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: candidate) {
                symlinkDepth += 1
                if destination.hasPrefix("/") {
                    resolvedBase = realPathWithCanonicalCase("/") ?? "/"
                }
                let targetComponents = destination
                    .split(separator: "/", omittingEmptySubsequences: true)
                    .map(String.init)
                stack.append(contentsOf: targetComponents.reversed())
                continue
            }

            pendingMissing.append(component)
        }

        var finalPath = resolvedBase
        for component in pendingMissing {
            finalPath = (finalPath as NSString).appendingPathComponent(component)
        }
        return trimmingTrailingSlashes(finalPath)
    }

    /// 检查路径所在卷是否区分大小写；无法确认时在 macOS 上保守按大小写不敏感处理。
    nonisolated private static func isVolumeCaseSensitive(for path: String) -> Bool {
        var cursor = trimmingTrailingSlashes(path)
        while !cursor.isEmpty {
            var st = Darwin.stat()
            if lstat(cursor, &st) == 0 {
                if let sensitive = try? URL(fileURLWithPath: cursor)
                    .resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
                    .volumeSupportsCaseSensitiveNames {
                    return sensitive
                }
                return false
            }
            let parent = (cursor as NSString).deletingLastPathComponent
            if parent == cursor { break }
            cursor = parent
        }
        return false
    }

    nonisolated private static func isPath(_ path: String, equalTo other: String, caseSensitive: Bool) -> Bool {
        let lhs = trimmingTrailingSlashes(path)
        let rhs = trimmingTrailingSlashes(other)
        if caseSensitive {
            return lhs == rhs
        }
        return lhs.compare(rhs, options: [.caseInsensitive]) == .orderedSame
    }

    nonisolated private static func isPath(_ path: String, insideDirectory directory: String, caseSensitive: Bool) -> Bool {
        let target = trimmingTrailingSlashes(path)
        let dir = trimmingTrailingSlashes(directory)
        let dirPrefix = dir == "/" ? "/" : dir + "/"
        if caseSensitive {
            return target == dir || target.hasPrefix(dirPrefix)
        }
        return target.compare(dir, options: [.caseInsensitive]) == .orderedSame
            || target.range(of: dirPrefix, options: [.caseInsensitive, .anchored]) != nil
    }

    nonisolated private static func fileResourceIdentifier(atPath path: String) -> (any NSObjectProtocol)? {
        try? URL(fileURLWithPath: path)
            .resourceValues(forKeys: [.fileResourceIdentifierKey])
            .fileResourceIdentifier
    }

    /// 判断两个本地文件 URL 是否指向同一底层文件（兼容符号链接、硬链接、APFS 大小写与规范化别名）。
    nonisolated private static func isSameLocalFile(_ lhs: URL, _ rhs: URL) -> Bool {
        guard lhs.isFileURL, rhs.isFileURL else { return false }
        let lhsPath = canonicalLocalFilePath(for: lhs)
        let rhsPath = canonicalLocalFilePath(for: rhs)
        if let lhsID = fileResourceIdentifier(atPath: lhsPath),
           let rhsID = fileResourceIdentifier(atPath: rhsPath) {
            return lhsID.isEqual(rhsID)
        }
        let caseSensitive = isVolumeCaseSensitive(for: lhsPath) && isVolumeCaseSensitive(for: rhsPath)
        return isPath(lhsPath, equalTo: rhsPath, caseSensitive: caseSensitive)
    }

    /// 判断目标本地文件是否指向 `inlineDirectory` 下除当前订阅 `<subscriptionID>.txt` 以外的任何位置。
    nonisolated private static func isForbiddenInlineFile(
        _ fileURL: URL,
        subscriptionID: UUID,
        inlineDirectory: URL
    ) -> Bool {
        let canonicalInlineDir = canonicalLocalFilePath(for: inlineDirectory)
        let canonicalTarget = canonicalLocalFilePath(for: fileURL)
        let expectedOwnURL = inlineDirectory.appendingPathComponent("\(subscriptionID.uuidString).txt")
        let caseSensitive = isVolumeCaseSensitive(for: canonicalInlineDir) && isVolumeCaseSensitive(for: canonicalTarget)

        if isPath(canonicalTarget, insideDirectory: canonicalInlineDir, caseSensitive: caseSensitive) {
            return !isSameLocalFile(fileURL, expectedOwnURL)
        }

        // 防御外部硬链接指向其他订阅的内联缓存文件（同 inode 不同路径）。
        var targetStat = Darwin.stat()
        guard stat(canonicalTarget, &targetStat) == 0,
              targetStat.st_nlink > 1,
              let targetID = fileResourceIdentifier(atPath: canonicalTarget) else {
            return false
        }
        let inlineDirURL = URL(fileURLWithPath: canonicalInlineDir, isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(
            at: inlineDirURL,
            includingPropertiesForKeys: [.fileResourceIdentifierKey],
            options: []
        ) else {
            return false
        }
        while let entryURL = enumerator.nextObject() as? URL {
            if let entryID = try? entryURL.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier,
               targetID.isEqual(entryID),
               !isSameLocalFile(entryURL, expectedOwnURL) {
                return true
            }
        }
        return false
    }

    /// 确保父目录 `0700`、在同目录创建 `0600` 临时文件并用 `replaceItemAt` 原子替换目标文件，失败自动清理临时文件。
    nonisolated private static func writeInlineFileAtomically(_ data: Data, to fileURL: URL) throws {
        let fileManager = FileManager.default
        let directory = fileURL.deletingLastPathComponent()
        try FileSystemSecurity.ensurePrivateDirectory(directory, fileManager: fileManager)

        let temporaryURL = directory.appendingPathComponent(".\(fileURL.lastPathComponent).\(UUID().uuidString).tmp")
        var committed = false
        defer {
            if !committed {
                try? fileManager.removeItem(at: temporaryURL)
            }
        }

        guard fileManager.createFile(
            atPath: temporaryURL.path,
            contents: data,
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: temporaryURL.path])
        }
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporaryURL.path)

        if fileManager.fileExists(atPath: fileURL.path) {
            _ = try fileManager.replaceItemAt(fileURL, withItemAt: temporaryURL)
        } else {
            try fileManager.moveItem(at: temporaryURL, to: fileURL)
        }
        committed = true
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }

    /// 解析内联节点/Clash 文本（纯内存验证，不写盘），语义与 `InlineSubscription.store` 一致。
    nonisolated private static func parseInlineSubscriptionText(_ trimmed: String) throws -> SubscriptionParseResult {
        let result: SubscriptionParseResult
        do {
            result = try SubscriptionParser.parseResult(trimmed)
        } catch {
            if error as? SubscriptionParseError != .invalidClash, !trimmed.contains("://") {
                throw InlineSubscriptionError.unrecognized
            }
            throw error
        }
        guard !result.nodes.isEmpty else {
            throw InlineSubscriptionError.noNodes
        }
        return result
    }
    // MARK: - 宿主机 VPN / TUN 工作区策略

    var hostVPNBannerPresentation: HostVPNBannerPresentation {
        let primary = localNetworkSnapshot.primaryOnlinePhysicalService
        return HostVPNBannerPresentation.resolve(
            policy: hostVPNPolicy,
            hasActiveTunnel: localNetworkSnapshot.hasActiveTunnel,
            primaryPhysicalDisplayName: primary?.resolvedDisplayName,
            primaryPhysicalInterfaceName: primary?.interfaceName
        )
    }

    func setHostVPNPolicy(_ policy: HostVPNPolicy) {
        let previousPolicy = hostVPNPolicy
        let previousDiskPolicy = workspace.hostVPNPolicy
        do {
            let saved = try workspace.networkSettings.setHostVPNPolicy(policy)
            HostNetworkUnderlayResolver.resetCache()
            invalidatePendingBackgroundReload()
            if previousPolicy != saved.hostVPNPolicy || previousDiskPolicy != saved.hostVPNPolicy {
                hostVPNPolicy = saved.hostVPNPolicy
                invalidateTestsAfterHostVPNPolicyChange()
            }
        } catch {
            report(L10n.text("保存宿主机 VPN 策略失败"), error)
        }
    }

    /// 宿主机 VPN 策略变化后，取消旧策略下运行中/排队中的测速并清空过期的延迟结果，避免旧策略结果污染界面或误触发逃生条。
    func invalidateTestsAfterHostVPNPolicyChange() {
        for task in proxyTestTasks.values {
            task.cancel()
        }
        proxyTestTasks.removeAll()
        if !proxyTests.isEmpty {
            proxyTests = [:]
        }

        nodeTestQueue.removeAll()
        nodeTestRuns.removeAll()
        for task in nodeTestFlushTasks.values {
            task.cancel()
        }
        nodeTestFlushTasks.removeAll()
        nodeTestPendingBuffers.removeAll()
        // 保留 `nodeTestTasks` 条目直到旧批次收尾清理完，防止连续取消堆积后台辅助进程。
        for task in nodeTestTasks.values {
            task.cancel()
        }
        if !probeState.nodeTests.isEmpty {
            probeState.nodeTests = [:]
        }
    }

    /// 绕过本机 VPN 测速全部失败时的一键逃生闭环：切至允许经本机 VPN 中转并立即复测当前订阅全部节点。
    func switchToHostVPNRelayAndRetest(subscription: Subscription) {
        setHostVPNPolicy(.allowRelay)
        guard hostVPNPolicy == .allowRelay else { return }
        let latest = (try? workspace.subscriptions.record(id: subscription.id)) ?? subscription
        guard !latest.nodes.isEmpty else { return }
        if isTestingNodes(subscriptionID: latest.id) {
            cancelNodeTests(subscriptionID: latest.id)
        }
        testNodes(latest.nodes, subscriptionID: latest.id)
    }

    // MARK: - 代理管理与连通性测试

    func proxies(using subscription: Subscription) -> [ProxySettings] {
        proxies.filter { $0.upstream?.subscriptionID == subscription.id }
    }

    func upstreamName(_ upstream: ProxyUpstream) -> String {
        switch upstream {
        case .proxy(let id): return proxy(id)?.name ?? L10n.text("前置代理已删除")
        case .node(let id, let name):
            guard let subscription = subscription(id) else { return L10n.text("前置订阅已删除") }
            return subscription.nodes.contains(where: { $0.name == name }) ? name : L10n.text("前置节点已失效：%@", name)
        case .custom: return L10n.text("自定义前置")
        }
    }

    func connectionPath(_ proxy: ProxySettings) -> String {
        proxy.upstream.map { L10n.text("%@ → %@ → 网站", upstreamName($0), proxy.name) }
            ?? L10n.text("%@ → 网站", proxy.name)
    }

    func testProxy(_ proxy: ProxySettings) {
        guard proxyTestTasks[proxy.id] == nil else { return }
        do {
            let records = try workspace.proxies.all()
            guard let current = records.first(where: { $0.id == proxy.id }) else { throw RepositoryError.notFound(proxy.id) }
            let chain = try ProxyChainBuilder.resolve(current, in: workspace, credentials: credentials)
            let password: String?
            if chain == nil, current.username?.isEmpty == false {
                password = try credentials.password(forKey: current.credentialKey)
                if password == nil { throw ProxyConnectionError.missingPassword }
            } else {
                password = nil
            }
            let tester = proxyTester
            let currentPolicy = workspace.hostVPNPolicy
            let snapshotProvider = localNetworkSnapshotProvider
            proxyTests[current.id] = .running
            proxyTestTasks[current.id] = Task { @MainActor [weak self] in
                let outcome: ProxyTestState?
                do {
                    if let chain {
                        let plan = try await CooperativePoolOffloader.run { _ in
                            try HostVPNUnderlayPlanner.plan(
                                forChain: chain,
                                policy: currentPolicy,
                                snapshotProvider: snapshotProvider
                            )
                        }
                        outcome = .success(try await ProxyConnectionTester.check(
                            chain: chain,
                            underlay: plan.underlay,
                            using: tester
                        ))
                    } else {
                        outcome = .success(try await tester(current, password))
                    }
                } catch is CancellationError {
                    outcome = nil
                } catch {
                    outcome = .failure(DisplayText.describe(error))
                }
                guard !Task.isCancelled, let self else { return }
                // 仅当前未取消的任务负责收尾；旧任务不能清掉后来启动的测试。
                defer { self.proxyTestTasks[current.id] = nil }
                // CLI 或其它窗口在测试中修改了出口或前置代理时，丢弃旧快照的结果。只读一次代理文件；
                // 前置直接与生成链路时捕获的快照比较，避免解析过程中刷新订阅后误用新节点作比较依据。
                // 不重新解析链路或读取钥匙串。
                let latest = try? self.workspace.proxies.all()
                guard self.workspace.hostVPNPolicy == currentPolicy,
                      latest?.first(where: { $0.id == current.id }) == current else {
                    self.proxyTests[current.id] = nil
                    return
                }
                if case .proxy(let entry) = chain?.upstream,
                   latest?.first(where: { $0.id == entry.id }) != entry {
                    self.proxyTests[current.id] = nil
                    return
                }
                if case .node(let subscriptionNode) = chain?.upstream, let id = current.upstream?.subscriptionID {
                    let latestNode = try? self.workspace.subscriptions.record(id: id)?.nodes.first {
                        $0.name == current.upstream?.nodeName
                    }
                    guard latestNode == subscriptionNode else {
                        self.proxyTests[current.id] = nil
                        return
                    }
                }
                self.proxyTests[current.id] = outcome
            }
        } catch {
            proxyTests[proxy.id] = .failure(DisplayText.describe(error))
        }
    }

    func cancelProxyTest(_ id: UUID) {
        proxyTestTasks.removeValue(forKey: id)?.cancel()
        proxyTests[id] = nil
    }

    func nodeTestState(subscriptionID: UUID, node: SubscriptionNode) -> ProxyTestState? {
        probeState.nodeTestState(subscriptionID: subscriptionID, node: node)
    }

    func isTestingNodes(subscriptionID: UUID) -> Bool {
        probeState.isTestingNodes(subscriptionID: subscriptionID)
    }

    /// 一次启动整批请求，完成一个就显示一个；打开节点选择器不会自动拨测。
    func testNodes(_ nodes: [SubscriptionNode], subscriptionID: UUID) {
        guard let current = try? workspace.subscriptions.record(id: subscriptionID) else { return }
        let currentByID = Dictionary(current.nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let willStartImmediately = (nodeTestTasks[subscriptionID] == nil)
        var queuedNodes: [SubscriptionNode] = []
        var queuedIDs = Set<UUID>()
        var updatedNodeTests = probeState.nodeTests
        var changed = false

        for node in nodes where currentByID[node.id] == node {
            let key = NodeTestKey(subscriptionID: subscriptionID, nodeID: node.id)
            guard updatedNodeTests[key] != .running,
                  updatedNodeTests[key] != .queued,
                  queuedIDs.insert(node.id).inserted else { continue }
            queuedNodes.append(node)
            if !willStartImmediately {
                updatedNodeTests[key] = .queued
                changed = true
            }
        }
        if !queuedNodes.isEmpty {
            nodeTestQueue[subscriptionID, default: []].append(contentsOf: queuedNodes)
        }
        if changed {
            probeState.nodeTests = updatedNodeTests
        }
        startQueuedNodeTests()
    }

    func cancelNodeTests(subscriptionID: UUID) {
        nodeTestQueue[subscriptionID] = nil
        nodeTestRuns[subscriptionID] = nil
        nodeTestFlushTasks.removeValue(forKey: subscriptionID)?.cancel()
        nodeTestPendingBuffers[subscriptionID] = nil
        // 等旧批次清理完再启动重试，避免连续取消累积后台辅助进程。
        nodeTestTasks[subscriptionID]?.cancel()
        let filtered = probeState.nodeTests.filter {
            $0.key.subscriptionID != subscriptionID || ($0.value != .running && $0.value != .queued)
        }
        if filtered != probeState.nodeTests {
            probeState.nodeTests = filtered
        }
        startQueuedNodeTests()
    }

    private func startQueuedNodeTests() {
        var startedBatches: [(subscriptionID: UUID, run: UUID, nodes: [SubscriptionNode], nodesByID: [UUID: SubscriptionNode])] = []
        var updatedNodeTests = probeState.nodeTests
        var changed = false

        for subscriptionID in Array(nodeTestQueue.keys) where nodeTestTasks[subscriptionID] == nil {
            guard let nodes = nodeTestQueue.removeValue(forKey: subscriptionID), !nodes.isEmpty else { continue }
            let run = UUID()
            let nodesByID = Dictionary(nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            nodeTestRuns[subscriptionID] = run
            for node in nodes {
                let key = NodeTestKey(subscriptionID: subscriptionID, nodeID: node.id)
                if updatedNodeTests[key] != .running {
                    updatedNodeTests[key] = .running
                    changed = true
                }
            }
            startedBatches.append((subscriptionID, run, nodes, nodesByID))
        }

        if changed {
            probeState.nodeTests = updatedNodeTests
        }

        let tester = nodeBatchTester
        let batchPolicy = workspace.hostVPNPolicy
        for batch in startedBatches {
            let subscriptionID = batch.subscriptionID
            let run = batch.run
            let nodes = batch.nodes
            let nodesByID = batch.nodesByID
            nodeTestTasks[subscriptionID] = Task { @MainActor [weak self] in
                var failure: ProxyTestState?
                do {
                    try await tester(nodes) { [weak self] id, result in
                        await self?.receiveNodeTest(result, nodeID: id, nodesByID: nodesByID,
                                                    subscriptionID: subscriptionID, run: run,
                                                    batchPolicy: batchPolicy)
                    }
                } catch is CancellationError { }
                catch { failure = .failure(DisplayText.describe(error)) }
                guard let self else { return }
                self.nodeTestTasks[subscriptionID] = nil
                if self.nodeTestRuns[subscriptionID] == run {
                    self.nodeTestFlushTasks.removeValue(forKey: subscriptionID)?.cancel()
                    self.flushPendingNodeTests(for: subscriptionID, expectedRun: run, expectedPolicy: batchPolicy)
                    self.nodeTestRuns[subscriptionID] = nil
                    let currentNodeTests = self.probeState.nodeTests
                    let hasRemainingRunning = nodes.contains {
                        currentNodeTests[NodeTestKey(subscriptionID: subscriptionID, nodeID: $0.id)] == .running
                    }
                    if hasRemainingRunning {
                        let policyUnchanged = (self.workspace.hostVPNPolicy == batchPolicy)
                        let latest = policyUnchanged ? (try? self.workspace.subscriptions.record(id: subscriptionID)) : nil
                        let latestByID = latest.map {
                            Dictionary($0.nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                        } ?? [:]
                        var finalNodeTests = currentNodeTests
                        var finalChanged = false
                        for node in nodes {
                            let key = NodeTestKey(subscriptionID: subscriptionID, nodeID: node.id)
                            if finalNodeTests[key] == .running {
                                let nextState: ProxyTestState? = (policyUnchanged && latestByID[node.id] == node) ? failure : nil
                                if finalNodeTests[key] != nextState {
                                    finalNodeTests[key] = nextState
                                    finalChanged = true
                                }
                            }
                        }
                        if finalChanged {
                            self.probeState.nodeTests = finalNodeTests
                        }
                    }
                }
                self.startQueuedNodeTests()
            }
        }
    }

    private func receiveNodeTest(
        _ result: Result<ProxyConnectionResult, Error>,
        nodeID: UUID,
        nodesByID: [UUID: SubscriptionNode],
        subscriptionID: UUID,
        run: UUID,
        batchPolicy: HostVPNPolicy
    ) {
        guard nodeTestRuns[subscriptionID] == run, nodesByID[nodeID] != nil else { return }
        let key = NodeTestKey(subscriptionID: subscriptionID, nodeID: nodeID)
        guard probeState.nodeTests[key] == .running else { return }

        var buffer = nodeTestPendingBuffers[subscriptionID] ?? PendingNodeTestBuffer(
            run: run,
            policy: batchPolicy,
            nodesByID: nodesByID,
            results: [:]
        )
        guard buffer.run == run, buffer.policy == batchPolicy else { return }
        buffer.results[nodeID] = result
        nodeTestPendingBuffers[subscriptionID] = buffer

        if nodeTestFlushTasks[subscriptionID] == nil {
            nodeTestFlushTasks[subscriptionID] = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(80))
                guard !Task.isCancelled, let self else { return }
                self.nodeTestFlushTasks[subscriptionID] = nil
                self.flushPendingNodeTests(for: subscriptionID, expectedRun: run, expectedPolicy: batchPolicy)
            }
        }
    }

    private func flushPendingNodeTests(for subscriptionID: UUID, expectedRun: UUID, expectedPolicy: HostVPNPolicy) {
        guard nodeTestRuns[subscriptionID] == expectedRun,
              let buffer = nodeTestPendingBuffers.removeValue(forKey: subscriptionID),
              buffer.run == expectedRun,
              buffer.policy == expectedPolicy,
              !buffer.results.isEmpty else {
            return
        }
        let policyUnchanged = (workspace.hostVPNPolicy == expectedPolicy)
        let latest = policyUnchanged ? (try? workspace.subscriptions.record(id: subscriptionID)) : nil
        let latestByID = latest.map {
            Dictionary($0.nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        } ?? [:]

        var updated = probeState.nodeTests
        var changed = false
        for (nodeID, result) in buffer.results {
            guard let node = buffer.nodesByID[nodeID] else { continue }
            let key = NodeTestKey(subscriptionID: subscriptionID, nodeID: nodeID)
            guard updated[key] == .running else { continue }
            // 刷新、删除、外部 CLI 修改节点或切换宿主机 VPN 策略后，旧批次延迟不能覆盖新状态。
            let nextState: ProxyTestState?
            if policyUnchanged && latestByID[nodeID] == node {
                switch result {
                case .success(let value): nextState = .success(value)
                case .failure(let error): nextState = .failure(DisplayText.describe(error))
                }
            } else {
                nextState = nil
            }
            if updated[key] != nextState {
                updated[key] = nextState
                changed = true
            }
        }
        if changed {
            probeState.nodeTests = updated
        }
    }

    struct BatchProxyImportResult: Equatable {
        let imported: [ProxySettings]
        let skipped: [(name: String, reason: String)]
        let transactionError: String?

        init(
            imported: [ProxySettings],
            skipped: [(name: String, reason: String)],
            transactionError: String? = nil
        ) {
            self.imported = imported
            self.skipped = skipped
            self.transactionError = transactionError
        }

        static func == (lhs: BatchProxyImportResult, rhs: BatchProxyImportResult) -> Bool {
            lhs.imported == rhs.imported
                && lhs.transactionError == rhs.transactionError
                && lhs.skipped.count == rhs.skipped.count
                && zip(lhs.skipped, rhs.skipped).allSatisfy { $0.name == $1.name && $0.reason == $1.reason }
        }
    }

    /// 保存前在内存中测试代理草稿的连通性与出口 IP，不落盘也不改写钥匙串。
    func testDraftProxy(
        _ draft: ProxySettings,
        password: String?,
        isNew: Bool,
        allowExistingPassword: Bool = true
    ) async throws -> ProxyConnectionResult {
        var proxy = draft
        proxy.name = proxy.name.trimmingCharacters(in: .whitespacesAndNewlines)
        proxy.host = proxy.host.trimmingCharacters(in: .whitespacesAndNewlines)
        proxy.username = proxy.username?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !proxy.host.isEmpty else { throw ProxyManagementError.emptyHost }
        if proxy.username?.isEmpty == true { throw ProxyManagementError.emptyUsername }
        try workspace.validateProxyChain(proxy)

        if case .custom(let json) = proxy.upstream {
            let normalized = try await Task.detached { try CustomOutbound.checked(json) }.value
            try Task.checkCancellation()
            proxy.upstream = .custom(normalized)
        }

        try Task.checkCancellation()
        let resolvedPassword: String?
        if proxy.username == nil {
            resolvedPassword = nil
        } else if let password, !password.isEmpty {
            resolvedPassword = password
        } else if !isNew && allowExistingPassword {
            resolvedPassword = try credentials.password(forKey: proxy.credentialKey)
        } else {
            resolvedPassword = nil
        }
        if proxy.username != nil, resolvedPassword?.isEmpty != false {
            throw ProxyManagementError.missingPassword
        }

        let tester = proxyTester
        if proxy.upstream != nil {
            // 构造内存态凭据覆盖，避免写盘或污染钥匙串即可测试两跳草稿。
            let overrideStore = DraftCredentialStore(
                base: credentials,
                overrideKey: proxy.credentialKey,
                overridePassword: resolvedPassword
            )
            let chain = try ProxyChainBuilder.resolve(proxy, in: workspace, credentials: overrideStore)
            guard let chain else {
                return try await tester(proxy, resolvedPassword)
            }
            let currentPolicy = workspace.hostVPNPolicy
            let snapshotProvider = localNetworkSnapshotProvider
            let plan = try await CooperativePoolOffloader.run { isCancelled in
                if isCancelled() { throw CancellationError() }
                let resolved = try HostVPNUnderlayPlanner.plan(
                    forChain: chain,
                    policy: currentPolicy,
                    snapshotProvider: snapshotProvider
                )
                if isCancelled() { throw CancellationError() }
                return resolved
            }
            try Task.checkCancellation()
            return try await ProxyConnectionTester.check(
                chain: chain,
                underlay: plan.underlay,
                using: tester
            )
        } else {
            return try await tester(proxy, resolvedPassword)
        }
    }

    private struct PreparedBatchProxy {
        let proxy: ProxySettings
        let displayName: String
        let password: String?
    }

    private func prepareBatchProxyCandidates(
        _ items: [(proxy: ProxySettings, password: String?)]
    ) -> (validated: [PreparedBatchProxy], skipped: [(name: String, reason: String)]) {
        var validated: [PreparedBatchProxy] = []
        var skipped: [(name: String, reason: String)] = []

        for item in items {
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
                validated.append(PreparedBatchProxy(
                    proxy: candidate,
                    displayName: displayName,
                    password: username != nil ? item.password : nil
                ))
            } catch {
                skipped.append((name: displayName, reason: DisplayText.describe(error)))
            }
        }
        return (validated, skipped)
    }

    /// 批量导入独立代理（事务级失败向上抛错）：
    /// - 内存预校验全部候选并预分配独立 UUID；
    /// - 无认证代理全程不触碰钥匙串；有认证代理先写密码并追踪已写 ID；
    /// - 在单把排他文件锁（`mutateAll`）内基于最新磁盘记录解析重名、复核链路并一次性原子落盘；
    /// - 任一密码写入或落盘失败时立即清理本次写入的全部密钥，零部分残留，重试绝不产生重复代理。
    func importProxiesBatchAtomically(
        _ items: [(proxy: ProxySettings, password: String?)],
        selectFirstImported: Bool = true
    ) throws -> BatchProxyImportResult {
        let prepared = prepareBatchProxyCandidates(items)
        return try commitPreparedBatchProxies(
            prepared.validated,
            skipped: prepared.skipped,
            selectFirstImported: selectFirstImported
        )
    }

    private func commitPreparedBatchProxies(
        _ validated: [PreparedBatchProxy],
        skipped: [(name: String, reason: String)],
        selectFirstImported: Bool
    ) throws -> BatchProxyImportResult {
        guard !validated.isEmpty else {
            return BatchProxyImportResult(imported: [], skipped: skipped)
        }

        var writtenCredentialIDs: [UUID] = []
        do {
            for candidate in validated {
                if candidate.proxy.username != nil, let password = candidate.password, !password.isEmpty {
                    try credentials.setPassword(password, forKey: candidate.proxy.credentialKey)
                    writtenCredentialIDs.append(candidate.proxy.id)
                }
            }

            let inserted: [ProxySettings] = try workspace.proxies.mutateAll { records in
                let resolvedNames = Self.resolveBatchProxyNames(
                    draftNames: validated.map(\.displayName),
                    existingNames: records.map(\.name)
                )
                var workingRecords = records
                var ready: [ProxySettings] = []
                ready.reserveCapacity(validated.count)

                for (candidate, resolvedName) in zip(validated, resolvedNames) {
                    var proxy = candidate.proxy
                    proxy.name = resolvedName
                    _ = try workspace.validateProxyChain(proxy, among: workingRecords)
                    workingRecords.append(proxy)
                    ready.append(proxy)
                }
                records = workingRecords
                return ready
            }

            if !inserted.isEmpty {
                reload()
                if selectFirstImported, let first = inserted.first {
                    selection = .proxy(first.id)
                }
            }
            return BatchProxyImportResult(imported: inserted, skipped: skipped)
        } catch {
            // 事务失败回滚：仅删除本次新分配 UUID 写入的密钥，绝不触碰任何存量代理密钥。
            for id in writtenCredentialIDs {
                try? credentials.removePassword(forKey: "proxy." + id.uuidString)
            }
            throw error
        }
    }

    /// 批量导入独立代理：无认证代理全程不触碰钥匙串，单把排他锁原子落盘并与预览重名规则 100% 一致；
    /// 单条格式不合法会跳过并汇总，若底层钥匙串或落盘事务失败则完整回滚，零部分残留。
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
                allSkipped.append((name: candidate.displayName, reason: reason))
            }
            return BatchProxyImportResult(imported: [], skipped: allSkipped, transactionError: reason)
        }
    }

    /// `allowExistingPassword` 为 `true` 时，空密码表示保留已有钥匙串密码；
    /// 编辑态若通过粘贴覆盖了认证账号但未提供新密码，调用方须传 `false` 以防新账号静默沿用旧密码。
    func saveProxyValidated(
        _ draft: ProxySettings,
        password: String?,
        isNew: Bool,
        allowExistingPassword: Bool = true,
        selectSavedProxy: Bool = true
    ) async throws {
        var checked = draft
        if case .custom(let json) = draft.upstream {
            let normalized = try await Task.detached { try CustomOutbound.checked(json) }.value
            checked.upstream = .custom(normalized)
        }
        try saveProxy(
            checked,
            password: password,
            isNew: isNew,
            allowExistingPassword: allowExistingPassword,
            selectSavedProxy: selectSavedProxy
        )
    }

    func saveProxy(
        _ draft: ProxySettings,
        password: String?,
        isNew: Bool,
        allowExistingPassword: Bool = true,
        selectSavedProxy: Bool = true
    ) throws {
        var proxy = draft
        proxy.name = proxy.name.trimmingCharacters(in: .whitespacesAndNewlines)
        proxy.host = proxy.host.trimmingCharacters(in: .whitespacesAndNewlines)
        proxy.username = proxy.username?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !proxy.name.isEmpty else { throw ProxyManagementError.emptyName }
        guard !proxy.host.isEmpty else { throw ProxyManagementError.emptyHost }
        if proxy.username?.isEmpty == true { throw ProxyManagementError.emptyUsername }
        try workspace.validateProxyChain(proxy)
        if case .custom(let json) = proxy.upstream {
            proxy.upstream = .custom(try CustomOutbound.encoded(CustomOutbound.parse(json)))
        }
        // 仅在编辑已有且开启了认证的代理时读取旧密码，避免无认证代理触碰钥匙串。
        let existing = isNew ? nil : try workspace.proxies.record(id: proxy.id)
        let previous: String? = existing?.username?.isEmpty == false
            ? try credentials.password(forKey: proxy.credentialKey)
            : nil
        let next: String?
        if proxy.username == nil {
            next = nil
        } else if let password {
            next = password
        } else {
            next = allowExistingPassword ? previous : nil
        }
        if proxy.username != nil, next?.isEmpty != false { throw ProxyManagementError.missingPassword }
        try withProxyPassword(next, previous: previous, key: proxy.credentialKey) {
            if isNew { try workspace.insertProxy(proxy) }
            else { try workspace.updateProxy(proxy) }
        }
        cancelProxyTest(proxy.id)
        // 只改密码时记录不变，reload 看不出来；以它为前置的出口要在这里取消。
        for exit in proxies where exit.upstream?.proxyID == proxy.id { cancelProxyTest(exit.id) }
        reload()
        if selectSavedProxy {
            selection = .proxy(proxy.id)
        }
    }

    func deleteProxy(_ proxy: ProxySettings, detachReferences: Bool = false) throws {
        try deleteProxy(proxy, strategy: detachReferences ? .detachToDirect : .forbidIfReferenced)
    }

    func deleteProxy(_ proxy: ProxySettings, strategy: ProxyDeletionStrategy) throws {
        var clearedUpstreamIDs: [UUID] = []
        let removed: ProxySettings
        switch strategy {
        case .forbidIfReferenced:
            // 使用最新磁盘记录，避免侧边栏尚未刷新时删除仍被环境引用的代理。
            let users = try workspace.profiles.all().filter { $0.proxyID == proxy.id }
            guard users.isEmpty else { throw ProxyManagementError.inUse(users.map(\.name)) }
            try beforeDeleteProxyLock?()
            // 在删除的同一把文件锁内原子核验下游前置引用并删除，避免锁外预检与锁内删除之间的窗口。
            removed = try workspace.proxies.delete(id: proxy.id) { records in
                let exits = records.filter { $0.upstream?.proxyID == proxy.id }
                guard exits.isEmpty else { throw ProxyManagementError.usedAsUpstream(exits.map(\.name)) }
            }

        case .detachToDirect:
            var detachedProfiles: [UUID: Profile] = [:]
            if try workspace.profiles.all().contains(where: { $0.proxyID == proxy.id }) {
                try workspace.profiles.mutateAll { records in
                    for index in records.indices where records[index].proxyID == proxy.id {
                        detachedProfiles[records[index].id] = records[index]
                        records[index].setOutbound(.direct(bypassSystemProxy: false))
                        records[index].followProxyLanguages = false
                        records[index].followProxyTimeZone = false
                    }
                }
            }
            do {
                let (deletedProxy, affected) = try workspace.proxies.mutateAll { records -> (ProxySettings, [UUID]) in
                    guard let index = records.firstIndex(where: { $0.id == proxy.id }) else {
                        throw RepositoryError.notFound(proxy.id)
                    }
                    var affected: [UUID] = []
                    for i in records.indices where records[i].upstream?.proxyID == proxy.id {
                        records[i].upstream = nil
                        affected.append(records[i].id)
                    }
                    let target = records.remove(at: index)
                    return (target, affected)
                }
                removed = deletedProxy
                clearedUpstreamIDs = affected
            } catch {
                // 若代理已被外部进程删除，不再把环境回滚指向不存在的代理；其他失败仅定点恢复出站与区域跟随字段。
                if !detachedProfiles.isEmpty, (error as? RepositoryError) != .notFound(proxy.id) {
                    try? workspace.profiles.mutateAll { records in
                        for index in records.indices {
                            guard let original = detachedProfiles[records[index].id],
                                  records[index].outbound == .direct(bypassSystemProxy: false) else {
                                continue
                            }
                            records[index].setOutbound(original.outbound)
                            records[index].followProxyLanguages = original.followProxyLanguages
                            records[index].followProxyTimeZone = original.followProxyTimeZone
                        }
                    }
                }
                throw error
            }

        case .replaceWithProxy(let replacementID):
            guard replacementID != proxy.id,
                  try workspace.proxies.record(id: replacementID) != nil else {
                throw ProxyManagementError.invalidReplacementProxy
            }
            var migratedProfiles: [UUID: Profile] = [:]
            if try workspace.profiles.all().contains(where: { $0.proxyID == proxy.id }) {
                try workspace.profiles.mutateAll { records in
                    for index in records.indices where records[index].proxyID == proxy.id {
                        migratedProfiles[records[index].id] = records[index]
                        // 替换到其他代理时保留「跟随代理」语言与时区设置，避免暴露真实地区。
                        records[index].setOutbound(.proxy(replacementID))
                    }
                }
            }
            do {
                let (deletedProxy, affected) = try workspace.proxies.mutateAll { records -> (ProxySettings, [UUID]) in
                    guard let index = records.firstIndex(where: { $0.id == proxy.id }) else {
                        throw RepositoryError.notFound(proxy.id)
                    }
                    guard let replacement = records.first(where: { $0.id == replacementID }) else {
                        throw ProxyManagementError.invalidReplacementProxy
                    }
                    // 仅当替代代理本身无前置时，才可继续作为下游出口的前置（最多两跳且禁止自环）。
                    let canServeAsUpstream = (replacement.upstream == nil)
                    var affected: [UUID] = []
                    for i in records.indices where records[i].upstream?.proxyID == proxy.id {
                        if canServeAsUpstream && records[i].id != replacementID {
                            records[i].upstream = .proxy(replacementID)
                        } else {
                            records[i].upstream = nil
                        }
                        affected.append(records[i].id)
                    }
                    let target = records.remove(at: index)
                    return (target, affected)
                }
                removed = deletedProxy
                clearedUpstreamIDs = affected
            } catch {
                if !migratedProfiles.isEmpty, (error as? RepositoryError) != .notFound(proxy.id) {
                    try? workspace.profiles.mutateAll { records in
                        for index in records.indices {
                            guard let original = migratedProfiles[records[index].id],
                                  records[index].proxyID == replacementID else {
                                continue
                            }
                            records[index].setOutbound(original.outbound)
                        }
                    }
                }
                throw error
            }
        }
        // 仅在被删代理实际启用过认证时清理钥匙串密码，避免无认证代理触发聚合 vault 读取弹窗或因拒签阻断删除。
        if removed.username?.isEmpty == false {
            try? credentials.removePassword(forKey: removed.credentialKey)
        }
        cancelProxyTest(proxy.id)
        for id in clearedUpstreamIDs { cancelProxyTest(id) }
        reload()
    }

    /// 元数据保存失败时恢复原凭据，不能留下“旧配置 + 新密码”。
    private func withProxyPassword(_ password: String?, previous: String?, key: String, write: () throws -> Void) throws {
        func set(_ value: String?) throws {
            if let value { try credentials.setPassword(value, forKey: key) }
            else { try credentials.removePassword(forKey: key) }
        }
        if password != previous { try set(password) }
        do {
            try write()
        } catch {
            let writeError = error
            if password != previous {
                do { try set(previous) }
                catch { throw ProxyManagementError.credentialRollbackFailed }
            }
            throw writeError
        }
    }

    // MARK: - 订阅

    /// 与命令行 `sub add` 一致：订阅网址先拉取成功再保存；直接粘贴的节点链接先解析成功，原文原子存成 `0600` 本机文件，订阅地址指向它。
    /// 混着不支持的协议时导入其余节点，并提示跳过了哪些。支持任务取消，取消后不写盘也不切换主选中。
    @discardableResult
    func addSubscription(name: String, input: String, selectSavedSubscription: Bool = true) async throws -> Subscription {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedInput = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = UUID()
        let inlineDirectory = InlineSubscription.directory(in: workspace.root)
        let url: URL
        let result: SubscriptionParseResult
        if let remote = InlineSubscription.subscriptionURL(from: trimmedInput) {
            if remote.isFileURL {
                if Self.isForbiddenInlineFile(remote, subscriptionID: id, inlineDirectory: inlineDirectory) {
                    throw SubscriptionSourceValidationError(
                        message: L10n.text("禁止引用应用内部其他订阅的缓存文件，请选择外部本地文件。")
                    )
                }
                try Self.validateImportFileSize(at: remote)
            }
            url = remote
            result = try await SubscriptionFetcher().fetchResult(from: remote)
            try Task.checkCancellation()
        } else {
            if trimmedInput.utf8.count > Self.maxImportFileBytes {
                throw ImportFileSizeError.fileTooLarge(maxMegabytes: Self.maxImportFileBytes / (1024 * 1024))
            }
            let parsed = try Self.parseInlineSubscriptionText(trimmedInput)
            try Task.checkCancellation()
            let inlineURL = InlineSubscription.fileURL(for: id, in: workspace.root)
            try Self.writeInlineFileAtomically(Data((trimmedInput + "\n").utf8), to: inlineURL)
            if Task.isCancelled {
                InlineSubscription.remove(inlineURL, in: workspace.root)
                throw CancellationError()
            }
            url = inlineURL
            result = parsed
        }
        let subscription = Subscription(id: id, name: trimmedName, url: url, updatedAt: Date(), nodes: result.nodes)
        do {
            try Task.checkCancellation()
            try workspace.subscriptions.insert(subscription)
        } catch {
            InlineSubscription.remove(url, in: workspace.root)
            throw error
        }
        reload()
        if selectSavedSubscription {
            selection = .subscription(subscription.id)
        }
        if result.skippedCount > 0 {
            message = Message(title: L10n.text("已添加「%@」", trimmedName), detail: DisplayText.importSummary(result))
        }
        return subscription
    }

    /// 读取本机粘贴订阅的原文内容（非本机粘贴订阅返回空串）。
    func inlineSubscriptionRawText(for subscription: Subscription) -> String {
        guard isInline(subscription) else { return "" }
        return (try? String(contentsOf: subscription.url, encoding: .utf8)) ?? ""
    }

    /// 原位更新订阅来源（链接、本地文件或本机粘贴原文）：
    /// - 与 `refresh` 严格单飞互斥（共用 `refreshing` 集合）；
    /// - 严格执行模式隔离与 `subscriptions-inline/` 归属保护，外部本地文件读取前校验大小上限；
    /// - 内联文件全程使用 `0700` 目录 + `0600` 临时文件 + `replaceItemAt` 原子替换；
    /// - 中途取消或写库失败时，先核验订阅是否已被并发删除（防复活孤儿文件），仍存在则原子恢复旧内容与 `0600` 权限。
    func updateSubscriptionSource(
        _ subscription: Subscription,
        input: String,
        mode: SubscriptionSourceInputMode? = nil,
        fetcher: (@Sendable (URL) async throws -> SubscriptionParseResult)? = nil,
        beforeCommit: (@Sendable () async throws -> Void)? = nil
    ) async throws {
        guard !refreshing.contains(subscription.id) else {
            throw ProxyManagementError.subscriptionRefreshing
        }
        refreshing.insert(subscription.id)
        defer { refreshing.remove(subscription.id) }

        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let inlineDirectory = InlineSubscription.directory(in: workspace.root)
        let wasInline = isInline(subscription)

        if let mode {
            if let validationMessage = Self.validateSubscriptionSourceInput(
                input,
                mode: mode,
                subscriptionID: subscription.id,
                inlineDirectory: inlineDirectory
            ) {
                throw SubscriptionSourceValidationError(message: validationMessage)
            }
        } else if let candidateLocal = Self.resolveLocalFileURL(from: trimmed),
                  Self.isForbiddenInlineFile(candidateLocal, subscriptionID: subscription.id, inlineDirectory: inlineDirectory) {
            throw SubscriptionSourceValidationError(
                message: L10n.text("禁止引用应用内部其他订阅的缓存文件，请选择外部本地文件。")
            )
        }

        let effectiveMode: SubscriptionSourceInputMode
        if let mode {
            effectiveMode = mode
        } else if wasInline {
            effectiveMode = .inlineContent
        } else if Self.resolveLocalFileURL(from: trimmed) != nil {
            effectiveMode = .localFile
        } else {
            effectiveMode = .remoteURL
        }

        let inlineURL = InlineSubscription.fileURL(for: subscription.id, in: workspace.root)
        let result: SubscriptionParseResult
        let nextURL: URL
        var previouslyExisted = false
        var previousInlineData: Data?
        var wroteInlineFile = false

        switch effectiveMode {
        case .inlineContent:
            if mode == nil {
                if trimmed.isEmpty {
                    throw InlineSubscriptionError.noNodes
                }
                if trimmed.utf8.count > Self.maxImportFileBytes {
                    throw ImportFileSizeError.fileTooLarge(maxMegabytes: Self.maxImportFileBytes / (1024 * 1024))
                }
            }
            try Task.checkCancellation()
            let parsed = try Self.parseInlineSubscriptionText(trimmed)
            try Task.checkCancellation()
            previouslyExisted = FileManager.default.fileExists(atPath: inlineURL.path)
            if previouslyExisted {
                previousInlineData = try Data(contentsOf: inlineURL)
            }
            try Self.writeInlineFileAtomically(Data((trimmed + "\n").utf8), to: inlineURL)
            wroteInlineFile = true
            nextURL = inlineURL
            result = parsed

        case .localFile:
            guard let fileURL = Self.resolveLocalFileURL(from: trimmed) else {
                throw SubscriptionValidationError.invalidURL(trimmed)
            }
            if Self.isForbiddenInlineFile(fileURL, subscriptionID: subscription.id, inlineDirectory: inlineDirectory) {
                throw SubscriptionSourceValidationError(
                    message: L10n.text("禁止引用应用内部其他订阅的缓存文件，请选择外部本地文件。")
                )
            }
            try Self.validateImportFileSize(at: fileURL)
            let loadResult: SubscriptionParseResult
            if let fetcher {
                loadResult = try await fetcher(fileURL)
            } else {
                loadResult = try await SubscriptionFetcher().fetchResult(from: fileURL)
            }
            try Task.checkCancellation()
            guard !loadResult.nodes.isEmpty else {
                throw InlineSubscriptionError.noNodes
            }
            nextURL = fileURL
            result = loadResult

        case .remoteURL:
            guard let remote = InlineSubscription.subscriptionURL(from: trimmed),
                  let scheme = remote.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = remote.host,
                  !host.isEmpty else {
                throw SubscriptionValidationError.invalidURL(trimmed)
            }
            let loadResult: SubscriptionParseResult
            if let fetcher {
                loadResult = try await fetcher(remote)
            } else {
                loadResult = try await SubscriptionFetcher().fetchResult(from: remote)
            }
            try Task.checkCancellation()
            guard !loadResult.nodes.isEmpty else {
                throw InlineSubscriptionError.noNodes
            }
            nextURL = remote
            result = loadResult
        }

        do {
            if let beforeCommit {
                try await beforeCommit()
            }
            try Task.checkCancellation()
            try workspace.subscriptions.mutate(id: subscription.id) { record in
                record.url = nextURL
                record.nodes = result.nodes
                record.updatedAt = Date()
            }
        } catch {
            if wroteInlineFile {
                let confirmedDeleted: Bool
                if (error as? RepositoryError) == .notFound(subscription.id) {
                    confirmedDeleted = true
                } else {
                    do {
                        confirmedDeleted = (try workspace.subscriptions.record(id: subscription.id)) == nil
                    } catch {
                        // 瞬态 I/O 或文件锁读取异常时无法确认已被并发删除：保守假定订阅仍存在，绝不误删历史内联数据。
                        confirmedDeleted = false
                    }
                }
                if confirmedDeleted {
                    // 期间订阅已被并发删除：清理可能残留的文件，绝不复活孤儿文件。
                    try? FileManager.default.removeItem(at: inlineURL)
                } else if let previousInlineData {
                    try? Self.writeInlineFileAtomically(previousInlineData, to: inlineURL)
                } else if !previouslyExisted {
                    try? FileManager.default.removeItem(at: inlineURL)
                }
            }
            throw error
        }

        // 若原内联订阅成功切换为远程或指向其他文件的外部本地路径，清理已不再使用的旧内联缓存文件。
        if wasInline, !Self.isSameLocalFile(subscription.url, nextURL) {
            InlineSubscription.remove(subscription.url, in: workspace.root)
        }
        cancelNodeTests(subscriptionID: subscription.id)
        reload()
        if result.skippedCount > 0 {
            message = Message(title: L10n.text("已更新「%@」", subscription.name), detail: DisplayText.importSummary(result))
        }
    }

    /// 只改显示名称：订阅来源、已缓存的节点和环境绑定（按订阅 ID 引用）都不动，刷新订阅也只替换节点，所以新名称会一直保留。
    @discardableResult
    func renameSubscription(_ subscription: Subscription, to newName: String) throws -> String {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        try workspace.subscriptions.mutate(id: subscription.id) { $0.name = trimmed }
        reload()
        return trimmed
    }

    /// 订阅是不是直接粘贴的节点链接（保存在本机）。
    func isInline(_ subscription: Subscription) -> Bool {
        InlineSubscription.isInline(subscription.url, in: workspace.root)
    }

    func refresh(_ subscription: Subscription) {
        guard !refreshing.contains(subscription.id) else { return }
        refreshing.insert(subscription.id)
        Task {
            defer { refreshing.remove(subscription.id) }
            do {
                if subscription.url.isFileURL {
                    try Self.validateImportFileSize(at: subscription.url)
                }
                let result = try await SubscriptionFetcher().fetchResult(from: subscription.url)
                let nodes = result.nodes
                // 拉取期间记录可能在别处被改动或删除：以文件里的最新记录为准，只换节点。
                guard var latest = try workspace.subscriptions.record(id: subscription.id) else { return }
                // 订阅这次返回的内容里没有节点（服务器偶尔返回空内容）：不拿空列表覆盖已有节点，否则绑定它们的环境全部失效。
                if nodes.isEmpty, !latest.nodes.isEmpty {
                    message = Message(title: L10n.text("刷新「%@」没有拿到节点", subscription.name),
                                      detail: L10n.text("订阅这次返回的内容里没有可用节点，保留原来的 %lld 个节点。", latest.nodes.count))
                    return
                }
                latest.nodes = nodes
                latest.updatedAt = Date()
                try workspace.subscriptions.update(latest)
                reload()
                if result.skippedCount > 0 {
                    message = Message(title: L10n.text("已更新「%@」", latest.name), detail: DisplayText.importSummary(result))
                }
            } catch {
                report(L10n.text("刷新「%@」失败", subscription.name), error)
            }
        }
    }

    func refreshAllSubscriptions() {
        subscriptions.forEach(refresh)
    }

    func delete(_ subscription: Subscription) {
        do {
            try deleteSubscription(subscription, strategy: .forbidIfReferenced)
        } catch let error as SubscriptionDeletionBlockedError {
            message = Message(
                title: L10n.text("订阅「%@」还在使用", subscription.name),
                detail: L10n.text("以下环境或代理仍引用此订阅：%@。请先更换出站或前置连接。",
                                  error.referencerNames.joined(separator: L10n.text("、")))
            )
        } catch {
            report(L10n.text("删除订阅「%@」失败", subscription.name), error)
        }
    }

    func deleteSubscription(_ subscription: Subscription, strategy: SubscriptionDeletionStrategy) throws {
        guard !refreshing.contains(subscription.id) else {
            throw ProxyManagementError.subscriptionRefreshing
        }
        var affectedProxyIDs: [UUID] = []
        let removed: Subscription
        switch strategy {
        case .forbidIfReferenced:
            let users = try workspace.profiles.all().filter { $0.subscriptionID == subscription.id }
            let exits = try workspace.proxies(usingSubscriptionID: subscription.id)
            guard users.isEmpty, exits.isEmpty else {
                throw SubscriptionDeletionBlockedError(referencerNames: users.map(\.name) + exits.map(\.name))
            }
            removed = try workspace.subscriptions.delete(id: subscription.id)

        case .detachToDirect:
            var originalProfiles: [UUID: Profile] = [:]
            if try workspace.profiles.all().contains(where: { $0.subscriptionID == subscription.id }) {
                try workspace.profiles.mutateAll { records in
                    for index in records.indices where records[index].subscriptionID == subscription.id {
                        originalProfiles[records[index].id] = records[index]
                        records[index].setOutbound(.direct(bypassSystemProxy: false))
                        records[index].followProxyLanguages = false
                        records[index].followProxyTimeZone = false
                    }
                }
            }
            var originalProxies: [UUID: ProxySettings] = [:]
            do {
                if try workspace.proxies(usingSubscriptionID: subscription.id).isEmpty == false {
                    try workspace.proxies.mutateAll { records in
                        for index in records.indices where records[index].upstream?.subscriptionID == subscription.id {
                            originalProxies[records[index].id] = records[index]
                            records[index].upstream = nil
                            affectedProxyIDs.append(records[index].id)
                        }
                    }
                }
                removed = try workspace.subscriptions.delete(id: subscription.id)
            } catch {
                rollbackSubscriptionDeletion(
                    subscriptionID: subscription.id,
                    error: error,
                    originalProfiles: originalProfiles,
                    originalProxies: originalProxies
                )
                throw error
            }

        case .migrateToSubscription(let targetSubscriptionID):
            guard targetSubscriptionID != subscription.id,
                  let target = try workspace.subscriptions.record(id: targetSubscriptionID) else {
                throw ProxyManagementError.invalidMigrationTarget
            }
            let runnableNodes = target.nodes.filter { (try? $0.validateForRuntime()) != nil }
            guard let fallbackNode = runnableNodes.first else {
                throw ProxyManagementError.invalidMigrationTarget
            }
            let runnableNames = Set(runnableNodes.map(\.name))
            func resolvedNodeName(preferring previousName: String?) -> String {
                if let previousName, runnableNames.contains(previousName) {
                    return previousName
                }
                return fallbackNode.name
            }

            var migratedNodeNames = Set<String>()
            var originalProfiles: [UUID: Profile] = [:]
            if try workspace.profiles.all().contains(where: { $0.subscriptionID == subscription.id }) {
                try workspace.profiles.mutateAll { records in
                    for index in records.indices where records[index].subscriptionID == subscription.id {
                        originalProfiles[records[index].id] = records[index]
                        let nextNode = resolvedNodeName(preferring: records[index].nodeName)
                        migratedNodeNames.insert(nextNode)
                        records[index].setOutbound(.subscriptionNode(subscriptionID: targetSubscriptionID, nodeName: nextNode))
                    }
                }
            }
            var originalProxies: [UUID: ProxySettings] = [:]
            do {
                if try workspace.proxies(usingSubscriptionID: subscription.id).isEmpty == false {
                    try workspace.proxies.mutateAll { records in
                        for index in records.indices where records[index].upstream?.subscriptionID == subscription.id {
                            originalProxies[records[index].id] = records[index]
                            let nextNode = resolvedNodeName(preferring: records[index].upstream?.nodeName)
                            migratedNodeNames.insert(nextNode)
                            records[index].upstream = .node(subscriptionID: targetSubscriptionID, name: nextNode)
                            affectedProxyIDs.append(records[index].id)
                        }
                    }
                }
                // 在同一把订阅文件锁内复核目标订阅与本次迁入节点仍有效，避免并发删除/刷新留下悬空引用。
                removed = try workspace.subscriptions.delete(id: subscription.id) { records in
                    guard let latestTarget = records.first(where: { $0.id == targetSubscriptionID }) else {
                        throw ProxyManagementError.invalidMigrationTarget
                    }
                    let latestRunnableNames = Set(
                        latestTarget.nodes
                            .filter { (try? $0.validateForRuntime()) != nil }
                            .map(\.name)
                    )
                    guard !latestRunnableNames.isEmpty,
                          migratedNodeNames.isSubset(of: latestRunnableNames) else {
                        throw ProxyManagementError.invalidMigrationTarget
                    }
                }
            } catch {
                rollbackSubscriptionDeletion(
                    subscriptionID: subscription.id,
                    error: error,
                    originalProfiles: originalProfiles,
                    originalProxies: originalProxies
                )
                throw error
            }

        case .migrateToProxy(let targetProxyID):
            guard try workspace.proxies.record(id: targetProxyID) != nil else {
                throw ProxyManagementError.invalidMigrationTarget
            }
            var originalProfiles: [UUID: Profile] = [:]
            if try workspace.profiles.all().contains(where: { $0.subscriptionID == subscription.id }) {
                try workspace.profiles.mutateAll { records in
                    for index in records.indices where records[index].subscriptionID == subscription.id {
                        originalProfiles[records[index].id] = records[index]
                        records[index].setOutbound(.proxy(targetProxyID))
                    }
                }
            }
            var originalProxies: [UUID: ProxySettings] = [:]
            do {
                // 在同一把代理文件锁内复核目标代理存在性与最新前置状态，避免并发修改造成无效引用或三跳链。
                var missingTarget = false
                try workspace.proxies.mutateAll { records in
                    guard let latestTarget = records.first(where: { $0.id == targetProxyID }) else {
                        missingTarget = true
                        return
                    }
                    let canServeAsUpstream = (latestTarget.upstream == nil)
                    for index in records.indices where records[index].upstream?.subscriptionID == subscription.id {
                        originalProxies[records[index].id] = records[index]
                        if canServeAsUpstream && records[index].id != targetProxyID {
                            records[index].upstream = .proxy(targetProxyID)
                        } else {
                            records[index].upstream = nil
                        }
                        affectedProxyIDs.append(records[index].id)
                    }
                }
                if missingTarget {
                    throw ProxyManagementError.invalidMigrationTarget
                }
                removed = try workspace.subscriptions.delete(id: subscription.id)
            } catch {
                rollbackSubscriptionDeletion(
                    subscriptionID: subscription.id,
                    error: error,
                    originalProfiles: originalProfiles,
                    originalProxies: originalProxies
                )
                throw error
            }
        }

        InlineSubscription.remove(removed.url, in: workspace.root)
        cancelNodeTests(subscriptionID: subscription.id)
        for proxyID in affectedProxyIDs { cancelProxyTest(proxyID) }
        reload()
    }

    private func rollbackSubscriptionDeletion(
        subscriptionID: UUID,
        error: Error,
        originalProfiles: [UUID: Profile],
        originalProxies: [UUID: ProxySettings]
    ) {
        guard (error as? RepositoryError) != .notFound(subscriptionID) else { return }
        if !originalProxies.isEmpty {
            try? workspace.proxies.mutateAll { records in
                for index in records.indices {
                    if let original = originalProxies[records[index].id] {
                        records[index].upstream = original.upstream
                    }
                }
            }
        }
        if !originalProfiles.isEmpty {
            try? workspace.profiles.mutateAll { records in
                for index in records.indices {
                    if let original = originalProfiles[records[index].id] {
                        records[index].setOutbound(original.outbound)
                        records[index].followProxyLanguages = original.followProxyLanguages
                        records[index].followProxyTimeZone = original.followProxyTimeZone
                    }
                }
            }
        }
    }
}

/// 仅供保存前草稿测速使用的只读内存凭据覆盖，避免测试未保存草稿时写入钥匙串。
private struct DraftCredentialStore: CredentialStore {
    let base: any CredentialStore
    let overrideKey: String
    let overridePassword: String?

    func password(forKey key: String) throws -> String? {
        if key == overrideKey {
            return overridePassword
        }
        return try base.password(forKey: key)
    }

    func setPassword(_ password: String, forKey key: String) throws {}
    func removePassword(forKey key: String) throws {}
}
