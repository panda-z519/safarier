import Foundation
import Darwin

/// 通过非阻塞 POSIX 管道读取子进程标准输出，强制限制响应最大字节数与单调时钟总超时，
/// 并确保父进程对称关闭无用管道描述符及在异常退出时按 `SIGTERM -> 150ms -> SIGKILL + waitUntilExit()` 回收子进程。
enum BoundedPipeSubprocessRunner {
    static func run(
        executableURL: URL = URL(fileURLWithPath: "/usr/bin/curl"),
        arguments: [String],
        environment: [String: String]? = nil,
        stdinData: Data? = nil,
        maxBytes: Int,
        timeout: TimeInterval,
        isCancelled: () -> Bool = { Task.isCancelled }
    ) -> Data? {
        guard !isCancelled(), maxBytes > 0 else { return nil }

        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        if let environment {
            process.environment = environment
        }
        process.standardError = FileHandle.nullDevice

        let stdoutPipe = Pipe()
        let stdoutReadHandle = stdoutPipe.fileHandleForReading
        let stdoutWriteHandle = stdoutPipe.fileHandleForWriting
        process.standardOutput = stdoutPipe

        var stdoutReadClosed = false
        var stdoutWriteClosed = false

        let stdinPipe = stdinData != nil ? Pipe() : nil
        let stdinReadHandle = stdinPipe?.fileHandleForReading
        let stdinWriteHandle = stdinPipe?.fileHandleForWriting
        var stdinReadClosed = stdinPipe == nil
        var stdinWriteClosed = stdinPipe == nil
        process.standardInput = stdinPipe ?? FileHandle.nullDevice

        func closeOnce(_ handle: FileHandle?, flag: inout Bool) {
            guard !flag, let handle else { return }
            flag = true
            try? handle.close()
        }

        defer {
            closeOnce(stdoutReadHandle, flag: &stdoutReadClosed)
            closeOnce(stdoutWriteHandle, flag: &stdoutWriteClosed)
            closeOnce(stdinReadHandle, flag: &stdinReadClosed)
            closeOnce(stdinWriteHandle, flag: &stdinWriteClosed)
        }

        do {
            try process.run()
        } catch {
            return nil
        }

        // 启动后对称关闭父进程不使用的管道对端，确保子进程关闭写端时读端立刻收到 EOF。
        closeOnce(stdoutWriteHandle, flag: &stdoutWriteClosed)
        closeOnce(stdinReadHandle, flag: &stdinReadClosed)

        if let stdinData, let stdinWriteHandle {
            let wrote = writePipeDataAndClose(stdinData, to: stdinWriteHandle)
            stdinWriteClosed = true
            if !wrote {
                closeOnce(stdoutReadHandle, flag: &stdoutReadClosed)
                terminateAndReap(process, forceTerminate: true)
                return nil
            }
        }

        let readFD = stdoutReadHandle.fileDescriptor
        let fdFlags = fcntl(readFD, F_GETFL, 0)
        if fdFlags >= 0 {
            _ = fcntl(readFD, F_SETFL, fdFlags | O_NONBLOCK)
        }

        let deadline = makeDeadline(timeout: timeout)
        var responseData = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        var terminatedByControl = false
        var exceededLimit = false
        var reachedEOF = false

        while true {
            if isCancelled() || remainingMilliseconds(until: deadline) == nil {
                terminatedByControl = true
                break
            }
            guard let remainingMs = remainingMilliseconds(until: deadline) else {
                terminatedByControl = true
                break
            }
            var pfd = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, min(remainingMs, 20))
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if ready == 0 {
                if !process.isRunning {
                    // 子进程已退出时排空剩余缓冲字节并确认 EOF，避免丢失最后一批数据。
                    let drained = chunk.withUnsafeMutableBytes { ptr in
                        read(readFD, ptr.baseAddress, ptr.count)
                    }
                    if drained > 0 {
                        if drained > maxBytes - responseData.count {
                            exceededLimit = true
                            break
                        }
                        responseData.append(contentsOf: chunk.prefix(drained))
                        continue
                    }
                    if drained == 0 {
                        reachedEOF = true
                        break
                    }
                    if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR {
                        continue
                    }
                    break
                }
                continue
            }
            if (pfd.revents & Int16(POLLNVAL)) != 0 {
                break
            }
            if (pfd.revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                let received = chunk.withUnsafeMutableBytes { ptr in
                    read(readFD, ptr.baseAddress, ptr.count)
                }
                if received > 0 {
                    if received > maxBytes - responseData.count {
                        exceededLimit = true
                        break
                    }
                    responseData.append(contentsOf: chunk.prefix(received))
                    continue
                }
                if received == 0 {
                    reachedEOF = true
                    break
                }
                if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR {
                    continue
                }
                break
            }
        }

        // 先关读端使写端在超限/取消时即刻触发 EPIPE，再执行终止与进程回收避免僵尸与 fd 泄漏。
        closeOnce(stdoutReadHandle, flag: &stdoutReadClosed)
        terminateAndReap(process, forceTerminate: terminatedByControl || exceededLimit || !reachedEOF)

        guard !terminatedByControl,
              !exceededLimit,
              reachedEOF,
              process.terminationReason == .exit,
              process.terminationStatus == 0 else {
            return nil
        }
        return responseData
    }

    /// 写配置并关闭管道写端；先设置 `F_SETNOSIGPIPE`，防止子进程提前退出时触发 SIGPIPE 终止宿主进程。
    static func writePipeDataAndClose(_ data: Data, to handle: FileHandle) -> Bool {
        _ = fcntl(handle.fileDescriptor, F_SETNOSIGPIPE, 1)
        defer { try? handle.close() }
        do {
            try handle.write(contentsOf: data)
            return true
        } catch {
            return false
        }
    }

    static func makeDeadline(timeout: TimeInterval) -> UInt64 {
        let safeTimeout = timeout.isFinite ? max(0, timeout) : 0
        let timeoutMs = UInt64((safeTimeout * 1000.0).rounded(.up))
        let (timeoutNs, nsOverflow) = timeoutMs.multipliedReportingOverflow(by: 1_000_000)
        guard !nsOverflow else { return UInt64.max }
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let (deadline, overflow) = now.addingReportingOverflow(timeoutNs)
        return overflow ? UInt64.max : deadline
    }

    static func remainingMilliseconds(until deadline: UInt64) -> Int32? {
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        guard now < deadline else { return nil }
        return Int32(max(1, min(UInt64(Int32.max), (deadline - now + 999_999) / 1_000_000)))
    }

    private static func terminateAndReap(_ process: Process, forceTerminate: Bool) {
        if forceTerminate, process.isRunning {
            process.terminate()
        }
        if process.isRunning {
            let killDeadline = makeDeadline(timeout: 0.15)
            while process.isRunning, remainingMilliseconds(until: killDeadline) != nil {
                usleep(10_000)
            }
            if process.isRunning, process.processIdentifier > 0 {
                kill(process.processIdentifier, SIGKILL)
            }
        }
        process.waitUntilExit()
    }
}
