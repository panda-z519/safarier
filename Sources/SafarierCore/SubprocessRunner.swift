import Darwin
import Foundation
import os

/// 子进程超时执行错误。
public enum SubprocessRunnerError: Error, Equatable, Sendable {
    /// 外部可执行文件启动失败。
    case launchFailed(String)
    /// 子进程超过限定时间并已触发强杀回收。
    case timedOut(TimeInterval)
    /// 子进程以非零退出码或异常信号终止。
    case nonZeroExit(status: Int32, reason: Process.TerminationReason)
}

/// 共享子进程超时强杀执行器（支持 stdout 捕获、最小环境变量隔离与超时 `SIGTERM -> SIGKILL` 回收）。
public enum SubprocessRunner: Sendable {
    /// 默认隔离环境变量：仅保留标准系统搜索路径与 UTF-8 英文语言环境，避免宿主敏感环境变量泄露或非 ASCII 文件名转义。
    public static let minimalEnvironment: [String: String] = [
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "LANG": "en_US.UTF-8",
        "LC_ALL": "en_US.UTF-8",
    ]

    /// 执行外部可执行文件并等待退出；超时时先发 `SIGTERM`，200ms 仍未退出则校验 `pid > 0` 后发 `SIGKILL`。
    /// - Parameters:
    ///   - executablePath: 可执行文件绝对路径。
    ///   - arguments: 命令行参数列表。
    ///   - captureStdout: 是否捕获标准输出（为 `false` 时重定向到 `/dev/null`）。
    ///   - environment: 可选环境变量字典；默认使用 `minimalEnvironment`，传 `nil` 则继承父进程环境。
    ///   - timeoutSeconds: 超时时间（秒）。
    /// - Returns: 当 `captureStdout == true` 时返回完整标准输出数据，否则返回空 `Data()`。
    public static func run(
        executablePath: String,
        arguments: [String],
        captureStdout: Bool,
        environment: [String: String]? = minimalEnvironment,
        timeoutSeconds: TimeInterval
    ) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        if let environment {
            process.environment = environment
        }
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        let stdoutPipe: Pipe? = captureStdout ? Pipe() : nil
        process.standardOutput = stdoutPipe ?? FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            if let stdoutPipe {
                try? stdoutPipe.fileHandleForReading.close()
                try? stdoutPipe.fileHandleForWriting.close()
            }
            throw SubprocessRunnerError.launchFailed(executablePath)
        }
        try? stdoutPipe?.fileHandleForWriting.close()

        let outputBox = OSAllocatedUnfairLock<Data>(initialState: Data())
        let doneSemaphore = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            if let readHandle = stdoutPipe?.fileHandleForReading {
                if let data = try? readHandle.readToEnd() {
                    outputBox.withLock { $0 = data }
                }
                try? readHandle.close()
            }
            process.waitUntilExit()
            doneSemaphore.signal()
        }

        let effectiveTimeout = max(0, timeoutSeconds)
        if doneSemaphore.wait(timeout: .now() + effectiveTimeout) == .timedOut {
            if process.isRunning {
                process.terminate()
            }
            if doneSemaphore.wait(timeout: .now() + .milliseconds(200)) == .timedOut {
                if process.isRunning {
                    let pid = process.processIdentifier
                    if pid > 0 {
                        kill(pid, SIGKILL)
                    }
                }
                _ = doneSemaphore.wait(timeout: .now() + .milliseconds(500))
            }
            throw SubprocessRunnerError.timedOut(effectiveTimeout)
        }

        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw SubprocessRunnerError.nonZeroExit(
                status: process.terminationStatus,
                reason: process.terminationReason
            )
        }
        return outputBox.withLock { $0 }
    }
}
