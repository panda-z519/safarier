import Foundation
import Darwin
import SafarierCore

/// 经代理或直连拉取远端文本资源时的错误类型（所有错误描述均不包含代理账号或密码）。
public enum ProxyRemoteTextFetchError: Error, Equatable, LocalizedError, Sendable {
    case invalidURLScheme(String), missingHost, forbiddenHost(String)
    case proxyRequiredFailClosed, invalidMaxBytes(Int), responseTooLarge(limit: Int)
    case httpError(statusCode: Int), invalidTextEncoding
    case curlExecutionFailed(exitCode: Int32), curlTimedOut, curlLaunchFailed(String)
    case redirectBlocked(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURLScheme(let s): return L10n.text("不支持的远端协议：%@（仅允许 http / https）", s.isEmpty ? "<empty>" : s)
        case .missingHost: return L10n.text("远端地址缺少主机名")
        case .forbiddenHost(let host): return L10n.text("出于 SSRF 防护，已拒绝访问本地或私网地址：%@", host)
        case .proxyRequiredFailClosed: return L10n.text("当前环境要求严格走代理且禁止回退直连或系统代理，但未提供可用代理配置")
        case .invalidMaxBytes(let limit): return L10n.text("最大响应字节数配置无效：%lld", limit)
        case .responseTooLarge(let limit): return L10n.text("远端响应体积超过上限（%lld 字节）", limit)
        case .httpError(let code): return L10n.text("远端服务器返回异常 HTTP 状态码：%lld", code)
        case .invalidTextEncoding: return L10n.text("远端响应正文不是有效的文本编码")
        case .curlExecutionFailed(let code): return L10n.text("经代理拉取远端文本失败（退出码 %d）", code)
        case .curlTimedOut: return L10n.text("经代理拉取远端文本超时")
        case .curlLaunchFailed(let detail): return L10n.text("无法启动代理拉取进程：%@", detail)
        case .redirectBlocked(let reason): return L10n.text("重定向目标已被安全策略拦截：%@", reason)
        }
    }
}

/// 支持严格 Fail-Closed 代理隔离与 SSRF / DNS Rebinding 防护的远端文本安全拉取器。
///
/// - 有 `proxy` 时：经 `/usr/bin/curl -K -` 与 `ProxyGeoResolver` 纯净环境拉取，由 `--write-out` 回传状态码
///   与重定向目标并由 Swift 侧逐跳复检 SSRF（绝不做本地 DNS 解析）。
/// - 无 `proxy` 且 `bypassSystemProxy == true` 时：严格 Fail-Closed 拒绝，绝不回退直连或系统代理。
/// - 无 `proxy` 且 `bypassSystemProxy == false` 时：先做直连 DNS 预解析，再经 `URLSessionDataDelegate` 按块流式限流拉取。
public enum ProxyRemoteTextFetcher {
    private static let maxRedirectCount = 5
    private static let readChunkSize = 16 * 1024
    private static let redirectStatusCodes: Set<Int> = [301, 302, 303, 307, 308]

    /// 校验远端 URL 协议与主机名，拦截非 http/https 协议以及本地、回环、私网与保留网段地址（SSRF 防护）。
    public static func validateRemoteURL(_ url: URL) throws { try RemoteURLSafety.validateRemoteURL(url) }

    /// 按当前环境代理策略拉取远端文本内容。
    public static func fetchText(
        from url: URL, proxy: ProxySettings?, password: String?, bypassSystemProxy: Bool,
        maxBytes: Int = 5 * 1024 * 1024, timeout: TimeInterval = 20
    ) async throws -> String {
        try validateRemoteURL(url)
        guard maxBytes > 0 else { throw ProxyRemoteTextFetchError.invalidMaxBytes(maxBytes) }
        if let proxy {
            try proxy.validate()
            return try await fetchTextViaCurl(from: url, proxy: proxy, password: password, maxBytes: maxBytes, timeout: timeout)
        }
        if bypassSystemProxy { throw ProxyRemoteTextFetchError.proxyRequiredFailClosed }

        let config = URLSessionConfiguration.ephemeral
        let clamped = max(0.1, timeout)
        (config.timeoutIntervalForRequest, config.timeoutIntervalForResource) = (clamped, clamped)
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        (config.urlCache, config.httpCookieStorage, config.httpShouldSetCookies) = (nil, nil, false)
        return try await fetchTextDirect(from: url, maxBytes: maxBytes, timeout: timeout, configuration: config)
    }

    // MARK: - 代理路径（/usr/bin/curl -K -，原生 --write-out 逐跳 SSRF 校验）

    struct CurlWriteOutMeta: Equatable, Sendable { let statusCode: Int; let redirectURL: String? }
    struct CurlHopResult: Sendable { let meta: CurlWriteOutMeta?; let body: Data }

    /// `-q` 必须位于首位以禁用 `~/.curlrc`；严禁传入 `-L`，改由 `--write-out` 回传状态码与重定向目标供 Swift 侧复检。
    static func curlArguments(maxBytes: Int, timeout: TimeInterval, metaFilePath: String? = nil) -> [String] {
        let clamped = max(0.05, timeout)
        let timeoutStr = clamped >= 1 && clamped.rounded() == clamped
            ? String(Int(clamped)) : String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), clamped)
        var args = ["-q", "-fsS", "--proto", "=http,https", "--proto-redir", "=http,https",
                    "--max-filesize", String(maxBytes), "--max-time", timeoutStr]
        if let metaFilePath, !metaFilePath.isEmpty {
            args += ["--write-out", "%output{\(metaFilePath)}%{http_code}\\n%{redirect_url}\\n"]
        }
        return args + ["-K", "-"]
    }

    /// 解析 curl `--write-out "%{http_code}\n%{redirect_url}\n"` 输出的指标文本。
    static func parseCurlWriteOut(from raw: String) -> CurlWriteOutMeta? {
        let lines = raw.split(separator: "\n", omittingEmptySubsequences: false)
        guard let first = lines.first,
              let code = Int(first.trimmingCharacters(in: .whitespacesAndNewlines)),
              (100...599).contains(code) else { return nil }
        let redirect = lines.count >= 2 ? lines[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
        return CurlWriteOutMeta(statusCode: code, redirectURL: redirect.isEmpty ? nil : redirect)
    }

    private static func createPrivateTempMetaFile() throws -> URL {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("safarier-curl-meta-\(UUID().uuidString).tmp")
        let fd = Darwin.open(path.path, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else {
            throw ProxyRemoteTextFetchError.curlLaunchFailed(L10n.text("无法创建临时指标文件：%@", String(cString: strerror(errno))))
        }
        _ = Darwin.fchmod(fd, mode_t(0o600))
        Darwin.close(fd)
        return path
    }

    final class CurlProcessController: @unchecked Sendable {
        enum StopReason: Equatable, Sendable { case timedOut, exceededLimit, cancelled }
        enum StartOutcome { case started, terminatedBeforeStart, launchFailed(Error) }

        private let lock = NSLock(), process: Process
        private var hasStarted = false, killed = false, _stopReason: StopReason?

        init(process: Process) { self.process = process }
        var didStart: Bool { lock.withLock { hasStarted } }
        var didKill: Bool { lock.withLock { killed } }
        var stopReason: StopReason? { lock.withLock { _stopReason } }

        func stopError(maxBytes: Int) -> Error? {
            switch stopReason {
            case .exceededLimit: return ProxyRemoteTextFetchError.responseTooLarge(limit: maxBytes)
            case .timedOut: return ProxyRemoteTextFetchError.curlTimedOut
            case .cancelled: return CancellationError()
            case nil: return nil
            }
        }

        /// 持锁检查是否已收到终止请求：若已请求终止则绝不拉起子进程；否则原子启动并标记 `hasStarted`。
        func startProcessIfAllowed() -> StartOutcome {
            lock.withLock {
                if _stopReason != nil { return .terminatedBeforeStart }
                do { try process.run() } catch { return .launchFailed(error) }
                hasStarted = true
                return .started
            }
        }

        /// 记录首个终止原因；若子进程已启动则立即触发 SIGTERM -> SIGKILL 强杀。
        func requestStop(_ reason: StopReason) {
            if lock.withLock({ if _stopReason == nil { _stopReason = reason }; return hasStarted }) { forceKill() }
        }

        func forceKill() {
            // 尚未启动子进程时绝不提前置位 killed，确保进程启动后仍可正常强杀。
            let pid: Int32? = lock.withLock {
                guard hasStarted, !killed else { return nil }
                killed = true
                return process.isRunning ? process.processIdentifier : 0
            }
            guard let pid else { return }
            if process.isRunning { process.terminate() }
            if pid > 0 {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.15) {
                    if self.process.isRunning && self.process.processIdentifier == pid { _ = Darwin.kill(pid, SIGKILL) }
                }
            }
        }
    }

    private static func fetchTextViaCurl(
        from url: URL, proxy: ProxySettings, password: String?, maxBytes: Int, timeout: TimeInterval
    ) async throws -> String {
        let deadline = ProcessInfo.processInfo.systemUptime + max(0.1, timeout)
        var currentURL = url, redirectCount = 0

        while true {
            try Task.checkCancellation()
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw ProxyRemoteTextFetchError.curlTimedOut }

            let hop = try await executeSingleCurlHop(
                url: currentURL, proxy: proxy, password: password, maxBytes: maxBytes, timeout: remaining
            )
            guard let code = hop.meta?.statusCode else { throw ProxyRemoteTextFetchError.httpError(statusCode: 0) }
            if redirectStatusCodes.contains(code) {
                redirectCount += 1
                guard redirectCount <= maxRedirectCount else { throw ProxyRemoteTextFetchError.redirectBlocked(L10n.text("重定向次数超过上限（%lld）", maxRedirectCount)) }
                guard let location = hop.meta?.redirectURL, !location.isEmpty else { throw ProxyRemoteTextFetchError.redirectBlocked(L10n.text("重定向响应缺少有效的 Location 头")) }
                guard let nextURL = URL(string: location, relativeTo: currentURL)?.absoluteURL else { throw ProxyRemoteTextFetchError.redirectBlocked(L10n.text("重定向目标地址无效")) }
                do { try validateRemoteURL(nextURL) } catch { throw ProxyRemoteTextFetchError.redirectBlocked(error.localizedDescription) }
                currentURL = nextURL
                continue
            }
            guard (200...299).contains(code) else { throw ProxyRemoteTextFetchError.httpError(statusCode: code) }
            return try decodeText(from: hop.body)
        }
    }

    private static func executeSingleCurlHop(
        url: URL, proxy: ProxySettings, password: String?, maxBytes: Int, timeout: TimeInterval
    ) async throws -> CurlHopResult {
        let metaFileURL = try createPrivateTempMetaFile()
        defer { try? FileManager.default.removeItem(at: metaFileURL) }

        let process = Process(), inputPipe = Pipe(), outputPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        process.arguments = curlArguments(maxBytes: maxBytes, timeout: timeout, metaFilePath: metaFileURL.path)
        process.environment = ProxyGeoResolver.curlEnvironment
        (process.standardInput, process.standardOutput, process.standardError) = (inputPipe, outputPipe, FileHandle.nullDevice)

        let configData = Data(ProxyGeoResolver.curlConfig(url: url.absoluteString, proxy: proxy, password: password).utf8)
        let controller = CurlProcessController(process: process)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                DispatchQueue.global(qos: .userInitiated).async {
                    cont.resume(with: runCurlProcess(
                        process: process, controller: controller, inputPipe: inputPipe, outputPipe: outputPipe,
                        configData: configData, metaFileURL: metaFileURL, maxBytes: maxBytes, timeout: timeout
                    ))
                }
            }
        } onCancel: { controller.requestStop(.cancelled) }
    }

    static func runCurlProcess(
        process: Process, controller: CurlProcessController, inputPipe: Pipe, outputPipe: Pipe,
        configData: Data, metaFileURL: URL?, maxBytes: Int, timeout: TimeInterval
    ) -> Result<CurlHopResult, Error> {
        let outcome = controller.startProcessIfAllowed()
        guard case .started = outcome else {
            [inputPipe.fileHandleForWriting, inputPipe.fileHandleForReading,
             outputPipe.fileHandleForWriting, outputPipe.fileHandleForReading].forEach { try? $0.close() }
            if case .launchFailed(let error) = outcome { return .failure(ProxyRemoteTextFetchError.curlLaunchFailed(error.localizedDescription)) }
            return .failure(controller.stopError(maxBytes: maxBytes) ?? CancellationError())
        }
        // 子进程启动后对称关闭父进程不再持有的对端管道句柄。
        try? inputPipe.fileHandleForReading.close()
        try? outputPipe.fileHandleForWriting.close()

        // 经 stdin 写入配置并关闭写端（writeConfig 内部已设 F_SETNOSIGPIPE 并在 defer 关闭写端）。
        guard ProxyGeoResolver.writeConfig(configData, to: inputPipe.fileHandleForWriting) else {
            try? outputPipe.fileHandleForReading.close()
            controller.forceKill()
            process.waitUntilExit()
            return .failure(controller.stopError(maxBytes: maxBytes)
                ?? ProxyRemoteTextFetchError.curlExecutionFailed(exitCode: process.terminationStatus))
        }

        let watchdog = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        watchdog.schedule(deadline: .now() + max(0.2, timeout) + 0.5)
        watchdog.setEventHandler { controller.requestStop(.timedOut) }
        watchdog.resume()
        defer { watchdog.cancel() }

        let readHandle = outputPipe.fileHandleForReading
        var collected = Data(), buffer = [UInt8](repeating: 0, count: readChunkSize)
        while true {
            let n = Darwin.read(readHandle.fileDescriptor, &buffer, buffer.count)
            if n > 0 {
                if collected.count + n > maxBytes { controller.requestStop(.exceededLimit); break }
                collected.append(buffer, count: n)
            } else if n == 0 || errno != EINTR { break }
        }
        try? readHandle.close()
        process.waitUntilExit()

        if let stopError = controller.stopError(maxBytes: maxBytes) { return .failure(stopError) }
        let meta = metaFileURL.flatMap { (try? String(contentsOf: $0, encoding: .utf8)).flatMap(parseCurlWriteOut) }
        switch process.terminationStatus {
        case 0: return .success(CurlHopResult(meta: meta, body: collected))
        case 63: return .failure(ProxyRemoteTextFetchError.responseTooLarge(limit: maxBytes))
        case 28: return .failure(ProxyRemoteTextFetchError.curlTimedOut)
        case 22 where (meta?.statusCode ?? 0) >= 400:
            return .failure(ProxyRemoteTextFetchError.httpError(statusCode: meta!.statusCode))
        case let status:
            return .failure(ProxyRemoteTextFetchError.curlExecutionFailed(exitCode: status))
        }
    }

    // MARK: - 直连路径（URLSessionDataDelegate 块流式限流 + 逐跳 SSRF 与 DNS Rebinding 防护）

    private final class DirectFetchDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private let maxBytes: Int
        private let hostResolver: RemoteURLSafety.HostResolver
        private let fakeIPVerifier: RemoteURLSafety.FakeIPDomainVerifier?
        private var validatedURLs: Set<URL>
        private var redirectCount = 0
        private var _blockedError: ProxyRemoteTextFetchError?
        private var _customError: Error?
        private var _cancelled = false
        private var collected = Data()
        private var continuation: CheckedContinuation<Data, Error>?
        private var finished = false

        init(
            initialURL: URL,
            maxBytes: Int,
            hostResolver: @escaping RemoteURLSafety.HostResolver,
            fakeIPVerifier: RemoteURLSafety.FakeIPDomainVerifier?
        ) {
            self.maxBytes = maxBytes
            self.hostResolver = hostResolver
            self.fakeIPVerifier = fakeIPVerifier
            self.validatedURLs = [initialURL]
        }

        func start(task: URLSessionDataTask, continuation: CheckedContinuation<Data, Error>) {
            let shouldResume: Bool = lock.withLock {
                if _cancelled || Task.isCancelled {
                    _cancelled = true
                    finished = true
                    return false
                }
                self.continuation = continuation
                return true
            }
            if shouldResume {
                task.resume()
            } else {
                task.cancel()
                continuation.resume(throwing: CancellationError())
            }
        }

        func cancelFromCaller(task: URLSessionTask) {
            lock.withLock {
                _cancelled = true
            }
            task.cancel()
        }

        private func block(_ error: ProxyRemoteTextFetchError, task: URLSessionTask) -> URLRequest? {
            lock.withLock {
                if _blockedError == nil { _blockedError = error }
            }
            task.cancel()
            return nil
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest
        ) async -> URLRequest? {
            let count = lock.withLock { () -> Int in
                redirectCount += 1
                return redirectCount
            }
            guard count <= ProxyRemoteTextFetcher.maxRedirectCount else {
                return block(.redirectBlocked(L10n.text("重定向次数超过上限（%lld）", ProxyRemoteTextFetcher.maxRedirectCount)), task: task)
            }
            guard let targetURL = request.url else {
                return block(.redirectBlocked(L10n.text("重定向目标缺少 URL")), task: task)
            }
            do {
                try await RemoteURLSafety.validateResolvedHostForDirectConnection(
                    targetURL,
                    resolver: hostResolver,
                    fakeIPVerifier: fakeIPVerifier
                )
                lock.withLock {
                    _ = validatedURLs.insert(targetURL)
                }
                return request
            } catch {
                return block(.redirectBlocked(error.localizedDescription), task: task)
            }
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            let statusCode = (response as? HTTPURLResponse)?.statusCode
            let expectedLength = response.expectedContentLength
            let responseURL = response.url

            let urlToValidate: URL? = lock.withLock {
                if _blockedError != nil || _customError != nil || _cancelled || finished {
                    return nil
                }
                if let responseURL, !validatedURLs.contains(responseURL) {
                    return responseURL
                }
                return nil
            }

            let validateAndDecide: @Sendable () -> Void = { [self] in
                let disposition: URLSession.ResponseDisposition = lock.withLock {
                    if _blockedError != nil || _customError != nil || _cancelled || finished {
                        return .cancel
                    }
                    if let statusCode, !(200...299).contains(statusCode) {
                        _customError = ProxyRemoteTextFetchError.httpError(statusCode: statusCode)
                        return .cancel
                    }
                    if expectedLength > Int64(maxBytes) {
                        _customError = ProxyRemoteTextFetchError.responseTooLarge(limit: maxBytes)
                        return .cancel
                    }
                    if expectedLength > 0 {
                        collected.reserveCapacity(min(maxBytes, Int(expectedLength)))
                    }
                    return .allow
                }
                completionHandler(disposition)
            }

            guard let urlToValidate else {
                validateAndDecide()
                return
            }

            Task { [self] in
                do {
                    try await RemoteURLSafety.validateResolvedHostForDirectConnection(
                        urlToValidate,
                        resolver: hostResolver,
                        fakeIPVerifier: fakeIPVerifier
                    )
                    lock.withLock {
                        _ = validatedURLs.insert(urlToValidate)
                    }
                    validateAndDecide()
                } catch {
                    lock.withLock {
                        if _blockedError == nil {
                            _blockedError = .redirectBlocked(error.localizedDescription)
                        }
                    }
                    completionHandler(.cancel)
                }
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let shouldCancel = lock.withLock { () -> Bool in
                if _blockedError != nil || _customError != nil || _cancelled || finished {
                    return false
                }
                if data.count > maxBytes - collected.count {
                    _customError = ProxyRemoteTextFetchError.responseTooLarge(limit: maxBytes)
                    return true
                }
                collected.append(data)
                return false
            }
            if shouldCancel {
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let resolution: (CheckedContinuation<Data, Error>, Result<Data, Error>)? = lock.withLock {
                guard !finished else { return nil }
                finished = true
                guard let cont = continuation else { return nil }
                continuation = nil

                let outcome: Result<Data, Error>
                if let blocked = _blockedError {
                    outcome = .failure(blocked)
                } else if let custom = _customError {
                    outcome = .failure(custom)
                } else if _cancelled || Task.isCancelled {
                    outcome = .failure(CancellationError())
                } else if let error {
                    if let urlError = error as? URLError, urlError.code == .cancelled {
                        outcome = .failure(CancellationError())
                    } else if error is CancellationError {
                        outcome = .failure(CancellationError())
                    } else {
                        outcome = .failure(error)
                    }
                } else {
                    outcome = .success(collected)
                }
                return (cont, outcome)
            }
            if let (cont, outcome) = resolution {
                cont.resume(with: outcome)
            }
        }
    }

    /// 直连拉取内部入口（支持单测注入自定义 `URLSessionConfiguration`、主机解析器与 Fake-IP 域名复核器）。
    static func fetchTextDirect(
        from url: URL, maxBytes: Int, timeout: TimeInterval, configuration: URLSessionConfiguration,
        hostResolver: @escaping RemoteURLSafety.HostResolver = RemoteURLSafety.systemHostResolver,
        fakeIPVerifier: RemoteURLSafety.FakeIPDomainVerifier? = nil
    ) async throws -> String {
        guard maxBytes > 0 else { throw ProxyRemoteTextFetchError.invalidMaxBytes(maxBytes) }
        try Task.checkCancellation()
        try await RemoteURLSafety.validateResolvedHostForDirectConnection(
            url,
            resolver: hostResolver,
            fakeIPVerifier: fakeIPVerifier
        )

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: max(0.1, timeout))
        request.httpMethod = "GET"
        let delegate = DirectFetchDelegate(
            initialURL: url,
            maxBytes: maxBytes,
            hostResolver: hostResolver,
            fakeIPVerifier: fakeIPVerifier
        )
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let task = session.dataTask(with: request)
        let data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.start(task: task, continuation: continuation)
            }
        } onCancel: {
            delegate.cancelFromCaller(task: task)
        }
        return try decodeText(from: data)
    }

    private static func decodeText(from data: Data) throws -> String {
        if let utf8 = String(data: data, encoding: .utf8) { return utf8 }
        if data.count >= 2, (data[0] == 0xFE && data[1] == 0xFF) || (data[0] == 0xFF && data[1] == 0xFE),
           let utf16 = String(data: data, encoding: .utf16) { return utf16 }
        throw ProxyRemoteTextFetchError.invalidTextEncoding
    }
}
