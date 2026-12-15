import Foundation

/// Runs blocking engine I/O off the Swift cooperative pool on GCD global queues (iOS/tvOS 18+, macOS 15+, visionOS 2+).
enum BlockingWork {
    @discardableResult
    static func detached<Success: Sendable>(
        priority: TaskPriority? = nil,
        operation: sending @escaping @isolated(any) () async -> Success
    ) -> Task<Success, Never> {
        if #available(iOS 18, tvOS 18, macOS 15, visionOS 2, *) {
            return Task.detached(executorPreference: BlockingExecutor.shared, priority: priority, operation: operation)
        }
        return Task.detached(priority: priority, operation: operation)
    }

    @discardableResult
    static func detached<Success: Sendable>(
        priority: TaskPriority? = nil,
        operation: sending @escaping @isolated(any) () async throws -> Success
    ) -> Task<Success, any Error> {
        if #available(iOS 18, tvOS 18, macOS 15, visionOS 2, *) {
            return Task.detached(executorPreference: BlockingExecutor.shared, priority: priority, operation: operation)
        }
        return Task.detached(priority: priority, operation: operation)
    }
}

@available(iOS 18, tvOS 18, macOS 15, visionOS 2, *)
final class BlockingExecutor: TaskExecutor {
    static let shared = BlockingExecutor()

    func enqueue(_ job: consuming ExecutorJob) {
        let qos = Self.qos(for: job.priority)
        let job = UnownedJob(job)
        let executor = asUnownedTaskExecutor()
        DispatchQueue.global(qos: qos).async { job.runSynchronously(on: executor) }
    }

    static func qos(for priority: JobPriority) -> DispatchQoS.QoSClass {
        switch TaskPriority(rawValue: priority.rawValue) {
        case .high: return .userInitiated
        case .medium: return .default
        case .low: return .utility
        case .background: return .background
        default: return priority.rawValue > TaskPriority.high.rawValue ? .userInteractive : .default
        }
    }
}
