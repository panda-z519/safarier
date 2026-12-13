import Foundation
import os

/// 跨并发队列安全共享的原子取消标志，用于在脱离 Swift Concurrency `Task` 的 GCD 线程上响应任务取消。
public final class AtomicCancellationFlag: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<Bool>(initialState: false)

    public init() {}

    public func cancel() {
        lock.withLock { $0 = true }
    }

    public var isCancelled: Bool {
        lock.withLock { $0 }
    }
}

/// 将同步阻塞操作（子进程等待、`poll`/`flock`/BSD socket、文件枚举等）调度至独立并发 `DispatchQueue`，
/// 避免占满 Swift Concurrency 合作线程池引发调度饥饿。
public enum CooperativePoolOffloader: Sendable {
    public static let userInitiatedQueue = DispatchQueue(
        label: "com.safarier.cooperative-offload.user-initiated",
        qos: .userInitiated,
        attributes: .concurrent
    )

    public static let utilityQueue = DispatchQueue(
        label: "com.safarier.cooperative-offload.utility",
        qos: .utility,
        attributes: .concurrent
    )

    /// 在独立并发队列执行可抛出异常的同步阻塞任务，并透传实时取消状态检查闭包。
    public static func run<T: Sendable>(
        on queue: DispatchQueue = userInitiatedQueue,
        _ work: @escaping @Sendable (_ isCancelled: @escaping @Sendable () -> Bool) throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let flag = AtomicCancellationFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    if flag.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    do {
                        let result = try work { flag.isCancelled }
                        if flag.isCancelled {
                            continuation.resume(throwing: CancellationError())
                        } else {
                            continuation.resume(returning: result)
                        }
                    } catch {
                        if flag.isCancelled && !(error is CancellationError) {
                            continuation.resume(throwing: CancellationError())
                        } else {
                            continuation.resume(throwing: error)
                        }
                    }
                }
            }
        } onCancel: {
            flag.cancel()
        }
    }

    /// 在独立并发队列执行不抛出异常的同步阻塞任务，并透传实时取消状态检查闭包。
    public static func run<T: Sendable>(
        on queue: DispatchQueue = utilityQueue,
        _ work: @escaping @Sendable (_ isCancelled: @escaping @Sendable () -> Bool) -> T
    ) async -> T {
        let flag = AtomicCancellationFlag()
        if Task.isCancelled {
            flag.cancel()
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queue.async {
                    continuation.resume(returning: work { flag.isCancelled })
                }
            }
        } onCancel: {
            flag.cancel()
        }
    }
}
