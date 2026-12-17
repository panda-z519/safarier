import Foundation
import Darwin
import SafarierCore

public extension ProxyConnectionTester {
    /// Node tests use a shorter deadline than a saved proxy's full connection diagnostic.
    static let nodeTimeout: TimeInterval = 8
    static let maxParallelCurlRequests = 512
    static let maxConcurrentMieruTests = 8
    typealias NodeTestUpdate = @Sendable (UUID, Result<ProxyConnectionResult, Error>) async -> Void
    typealias NodeBatchTest = @Sendable ([SubscriptionNode], @escaping NodeTestUpdate) async throws -> Void

    static func parallelMaxArgument(forNodeCount count: Int) -> Int {
        min(maxParallelCurlRequests, max(1, count))
    }

    static func check(
        nodes: [SubscriptionNode],
        hostVPNPolicy: HostVPNPolicy = .bypassWhenTunnelActive,
        snapshotProvider: HostNetworkUnderlayResolver.SnapshotProvider? = nil,
        update: @escaping NodeTestUpdate
    ) async throws {
        let decisionProvider: UnderlayDecisionProvider? = snapshotProvider.map { provider in
            { @Sendable policy, targetHosts in
                try HostNetworkUnderlayResolver.resolve(
                    policy: policy,
                    targetHosts: targetHosts,
                    snapshotProvider: provider
                )
            }
        }
        try await check(
            nodes: nodes,
            executableURL: SingboxProcessManager.defaultExecutableURL,
            target: endpoint,
            certificate: nil,
            timeout: nodeTimeout,
            hostVPNPolicy: hostVPNPolicy,
            underlayDecisionProvider: decisionProvider,
            update: update
        )
    }

    /// One sing-box and one parallel curl process serve the whole batch. Results stream as each
    /// request completes; neither slow nodes nor curl's final exit status hide successful peers.
    static func check(
        nodes: [SubscriptionNode],
        executableURL: URL,
        target: URL,
        certificate: URL?,
        timeout: TimeInterval,
        stateDirectory: URL? = nil,
        hostVPNPolicy: HostVPNPolicy = .bypassWhenTunnelActive,
        underlayDecisionProvider: UnderlayDecisionProvider? = nil,
        update: @escaping NodeTestUpdate
    ) async throws {
        var seen = Set<UUID>()
        var valid: [SubscriptionNode] = []
        for node in nodes where seen.insert(node.id).inserted {
            try Task.checkCancellation()
            do { try node.validateForRuntime(); valid.append(node) }
            catch { await update(node.id, .failure(error)) }
        }
        guard !valid.isEmpty else { return }
        // Finder-launched apps can inherit a 256-file soft limit. Parallel sockets and response
        // files need more room; only raise this process's soft limit, preserving the hard limit.
        var limits = rlimit()
        if getrlimit(RLIMIT_NOFILE, &limits) == 0 {
            let desired = min(limits.rlim_max, rlim_t(max(1_024, valid.count * 4 + 64)))
            if limits.rlim_cur < desired {
                limits.rlim_cur = desired
                _ = setrlimit(RLIMIT_NOFILE, &limits)
            }
        }
        let native = valid.filter { $0.type != .mieru }
        let mieruNodes = valid.filter { $0.type == .mieru }
        let nativeUnderlay: SingboxUnderlay?
        if !native.isEmpty {
            let targetHosts = native.map(\.server)
            let resolveDecision = underlayDecisionProvider ?? defaultUnderlayDecision
            // 统一按宿主机网络策略解析物理网卡底座；活跃 TUN 下无可用物理网卡时严格 Fail-Closed 向上抛错。
            nativeUnderlay = try await CooperativePoolOffloader.run { isCancelled in
                if isCancelled() { throw CancellationError() }
                let decision = try resolveDecision(hostVPNPolicy, targetHosts)
                if isCancelled() { throw CancellationError() }
                return decision.underlay
            }
        } else {
            nativeUnderlay = nil
        }

        try await withThrowingTaskGroup(of: Void.self) { group in
            if !native.isEmpty {
                group.addTask {
                    try await checkBatch(
                        nodes: native,
                        executableURL: executableURL,
                        target: target,
                        certificate: certificate,
                        timeout: timeout,
                        stateDirectory: stateDirectory,
                        underlay: nativeUnderlay,
                        update: update
                    )
                }
            }
            // Mieru uses its own executable, so it retains a dedicated bridge per node with bounded concurrency.
            if !mieruNodes.isEmpty {
                group.addTask {
                    try await checkMieruNodes(
                        mieruNodes,
                        maxConcurrent: maxConcurrentMieruTests,
                        using: { node in
                            try await check(node: node, executableURL: executableURL) { proxy, password in
                                try await check(
                                    proxy: proxy,
                                    password: password,
                                    target: target,
                                    certificate: certificate,
                                    timeout: timeout,
                                    hostVPNPolicy: .allowRelay
                                )
                            }
                        },
                        update: update
                    )
                }
            }
            try await group.waitForAll()
        }
    }

    static func checkMieruNodes(
        _ nodes: [SubscriptionNode],
        maxConcurrent: Int = maxConcurrentMieruTests,
        using tester: @escaping NodeTest,
        update: @escaping NodeTestUpdate
    ) async throws {
        guard !nodes.isEmpty else { return }
        let limit = max(1, maxConcurrent)
        try await withThrowingTaskGroup(of: Void.self) { group in
            var iterator = nodes.makeIterator()
            for _ in 0..<min(limit, nodes.count) {
                guard let node = iterator.next() else { break }
                group.addTask {
                    try await runSingleNodeTest(node: node, using: tester, update: update)
                }
            }
            while try await group.next() != nil {
                try Task.checkCancellation()
                if let node = iterator.next() {
                    group.addTask {
                        try await runSingleNodeTest(node: node, using: tester, update: update)
                    }
                }
            }
        }
    }

    /// Also used by injected executors in the manager's concurrency tests.
    static func checkConcurrently(nodes: [SubscriptionNode], using tester: @escaping NodeTest,
                                  update: @escaping NodeTestUpdate) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for node in nodes {
                group.addTask {
                    try await runSingleNodeTest(node: node, using: tester, update: update)
                }
            }
            try await group.waitForAll()
        }
    }

    private static func runSingleNodeTest(
        node: SubscriptionNode,
        using tester: @escaping NodeTest,
        update: @escaping NodeTestUpdate
    ) async throws {
        do {
            await update(node.id, .success(try await tester(node)))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            await update(node.id, .failure(error))
        }
    }

    private static func checkBatch(
        nodes: [SubscriptionNode],
        executableURL: URL,
        target: URL,
        certificate: URL?,
        timeout: TimeInterval,
        stateDirectory: URL?,
        underlay: SingboxUnderlay?,
        update: @escaping NodeTestUpdate
    ) async throws {
        let directory = (stateDirectory ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("safarier-node-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let manager = SingboxProcessManager(executableURL: executableURL, stateDirectory: directory)
        defer {
            manager.stopAll()
            try? FileManager.default.removeItem(at: directory)
        }
        let id = UUID()
        let password = UUID().uuidString
        let port = try await CooperativePoolOffloader.run { isCancelled in
            if isCancelled() { throw CancellationError() }
            let port = try manager.port(for: id)
            let configuration = try nodeTestConfiguration(
                nodes: nodes,
                inboundPort: port,
                password: password,
                underlay: underlay
            )
            try manager.start(profileID: id, configuration: configuration)
            return try manager.waitUntilReady(profileID: id, timeout: 5, isCancelled: isCancelled)
        }
        try Task.checkCancellation()
        try await runParallel(nodes: nodes, port: port, password: password, target: target,
                              certificate: certificate, timeout: timeout, directory: directory, update: update)
    }

    /// A separate authenticated SOCKS user selects each outbound, allowing one listener without
    /// port allocation races. Unmatched traffic is rejected; there is no direct outbound.
    static func nodeTestConfiguration(
        nodes: [SubscriptionNode],
        inboundPort: Int,
        password: String,
        underlay: SingboxUnderlay? = nil
    ) throws -> SingboxConfiguration {
        guard (1...65535).contains(inboundPort) else { throw SingboxConfigError.invalidInboundPort(inboundPort) }
        var outbounds: [[String: SingboxJSONValue]] = []
        var rules: [SingboxJSONValue] = []
        var users: [SingboxJSONValue] = []
        for node in nodes {
            try node.validateForRuntime()
            guard node.type != .mieru else { throw SingboxConfigError.mieruRequiresBridge }
            let key = node.id.uuidString
            var outbound = SingboxConfigBuilder.makeOutbound(node)
            outbound["tag"] = .string(key)
            if let underlay {
                outbound = SingboxConfigBuilder.applyingUnderlay(underlay, to: outbound)
            }
            outbounds.append(outbound)
            users.append(.object(["username": .string(key), "password": .string(password)]))
            rules.append(.object(["auth_user": .array([.string(key)]),
                                  "action": .string("route"), "outbound": .string(key)]))
        }
        rules.append(.object(["action": .string("reject")]))

        let referencedDNSTags = Set(outbounds.compactMap(referencedDNSTag(in:)))
        var dnsServers: [SingboxJSONValue] = []
        if let underlay, referencedDNSTags.contains(SingboxConfigBuilder.underlayDNSTag) {
            dnsServers.append(.object(SingboxConfigBuilder.makeUnderlayDNSServer(underlay)))
        }
        if referencedDNSTags.contains("node-dns") {
            dnsServers.append(.object(["type": .string("local"), "tag": .string("node-dns")]))
        }

        return SingboxConfiguration(
            log: ["level": .string("error")],
            inbounds: [["type": .string("socks"), "tag": .string("node-tests"),
                        "listen": .string("127.0.0.1"), "listen_port": .number(inboundPort), "users": .array(users)]],
            outbounds: outbounds, route: ["rules": .array(rules)],
            dns: dnsServers.isEmpty ? nil : ["servers": .array(dnsServers)]
        )
    }

    private static func referencedDNSTag(in outbound: [String: SingboxJSONValue]) -> String? {
        switch outbound["domain_resolver"] {
        case .string(let tag):
            return tag
        case .object(let object):
            if case .string(let tag) = object["server"] {
                return tag
            }
            return nil
        default:
            return nil
        }
    }

    private static func runParallel(
        nodes: [SubscriptionNode], port: Int, password: String, target: URL, certificate: URL?,
        timeout: TimeInterval, directory: URL, update: @escaping NodeTestUpdate
    ) async throws {
        guard target.scheme == "https" else { throw ProxyConnectionError.invalidResponse }
        try Task.checkCancellation()

        let (stream, continuation) = AsyncThrowingStream<(UUID, Result<ProxyConnectionResult, Error>), Error>.makeStream()
        async let worker: Void = {
            do {
                try await CooperativePoolOffloader.run { isCancelled in
                    try runParallelCurlWorker(
                        nodes: nodes,
                        port: port,
                        password: password,
                        target: target,
                        certificate: certificate,
                        timeout: timeout,
                        directory: directory,
                        isCancelled: isCancelled
                    ) { key, result in
                        continuation.yield((key, result))
                    }
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
                throw error
            }
        }()

        do {
            for try await (key, result) in stream {
                try Task.checkCancellation()
                await update(key, result)
            }
            try await worker
            try Task.checkCancellation()
        } catch {
            // 必须等待 GCD 工作者回收 curl 进程与句柄，防止外层 defer 提前停掉 sing-box 或删除目录。
            _ = try? await worker
            throw error
        }
    }

    private static func runParallelCurlWorker(
        nodes: [SubscriptionNode],
        port: Int,
        password: String,
        target: URL,
        certificate: URL?,
        timeout: TimeInterval,
        directory: URL,
        isCancelled: () -> Bool,
        yield: (UUID, Result<ProxyConnectionResult, Error>) -> Void
    ) throws {
        if isCancelled() { throw CancellationError() }
        let metricsURL = directory.appendingPathComponent("metrics")
        guard FileManager.default.createFile(atPath: metricsURL.path, contents: nil,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let output = try FileHandle(forWritingTo: metricsURL)
        let reader = try FileHandle(forReadingFrom: metricsURL)
        var outputClosed = false
        var readerClosed = false

        var config: [String] = []
        config.reserveCapacity(nodes.count)
        for node in nodes {
            if isCancelled() {
                outputClosed = true; try? output.close()
                readerClosed = true; try? reader.close()
                throw CancellationError()
            }
            let key = node.id.uuidString
            let local = ProxySettings(name: "Node test", kind: .socks5, host: "127.0.0.1", port: port, username: key)
            var entry = ProxyGeoResolver.curlConfig(url: target.absoluteString, proxy: local, password: password)
            entry += "silent\nfail\nproto = \"=https\"\nmax-filesize = 65536\n"
            entry += "max-time = \"\(max(0.1, timeout))\"\nconnect-timeout = \"\(min(5, max(0.1, timeout)))\"\n"
            let bodyURL = directory.appendingPathComponent(key)
            guard FileManager.default.createFile(atPath: bodyURL.path, contents: nil,
                                                 attributes: [.posixPermissions: 0o600]) else {
                outputClosed = true; try? output.close()
                readerClosed = true; try? reader.close()
                throw CocoaError(.fileWriteUnknown)
            }
            entry += "output = \"\(ProxyGeoResolver.curlEscape(bodyURL.path))\"\n"
            // stderr is unbuffered, so a fast node appears before the slowest one finishes.
            entry += "write-out = \"%{stderr}\(key)\\t%{exitcode}\\t%{http_code}\\t%{http_connect}\\t%{time_total}\\n\"\n"
            if let certificate { entry += "cacert = \"\(ProxyGeoResolver.curlEscape(certificate.path))\"\n" }
            config.append(entry)
        }

        let input = Pipe()
        let inputReadHandle = input.fileHandleForReading
        let inputWriteHandle = input.fileHandleForWriting
        var inputReadClosed = false
        var inputWriteClosed = false

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        process.arguments = [
            "-q", "--parallel", "--parallel-immediate",
            "--parallel-max", String(parallelMaxArgument(forNodeCount: nodes.count)),
            "-K", "-",
        ]
        process.environment = ProxyGeoResolver.curlEnvironment
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = output

        var processStarted = false
        defer {
            if processStarted {
                if process.isRunning, process.processIdentifier > 0 {
                    kill(process.processIdentifier, SIGKILL)
                }
                process.waitUntilExit()
            }
            if !inputWriteClosed { try? inputWriteHandle.close() }
            if !inputReadClosed { try? inputReadHandle.close() }
            if !outputClosed { try? output.close() }
            if !readerClosed { try? reader.close() }
        }

        try process.run()
        processStarted = true

        inputReadClosed = true
        try? inputReadHandle.close()
        outputClosed = true
        try? output.close()

        let wroteConfig = ProxyGeoResolver.writeConfig(
            Data(config.joined(separator: "next\n").utf8),
            to: inputWriteHandle
        )
        inputWriteClosed = true
        guard wroteConfig else {
            throw ProxyConnectionError.connection
        }

        var pending = Set(nodes.map(\.id))
        var buffer = Data()
        let deadline = BoundedPipeSubprocessRunner.makeDeadline(timeout: timeout + 2)
        while true {
            if isCancelled() { throw CancellationError() }
            let running = process.isRunning
            buffer.append(try reader.readToEnd() ?? Data())
            while let newline = buffer.firstIndex(of: 10) {
                let line = String(decoding: buffer[..<newline], as: UTF8.self)
                buffer.removeSubrange(...newline)
                let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
                guard fields.count == 5, let key = UUID(uuidString: String(fields[0])),
                      let code = Int32(fields[1]), pending.remove(key) != nil else { continue }
                let result = Result {
                    try readResult(exitCode: code, metrics: fields.dropFirst(2).joined(separator: "\n"),
                                   bodyURL: directory.appendingPathComponent(key.uuidString))
                }
                yield(key, result)
            }
            if !running { break }
            guard BoundedPipeSubprocessRunner.remainingMilliseconds(until: deadline) != nil else {
                throw ProxyConnectionError.timeout
            }
            usleep(25_000)
        }
        if !pending.isEmpty {
            process.waitUntilExit()
            let status = process.terminationStatus
            for key in pending {
                yield(key, .failure(ProxyConnectionError.transfer(status)))
            }
        }
    }
}
