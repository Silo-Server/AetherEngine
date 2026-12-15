import AetherLibavcodec
import Foundation

/// Optional input, packet, and wall-clock limits for a static metadata probe.
public struct ProbeLimits: Sendable, Equatable {
    public var maxInputBytes: Int64
    public var maxPackets: Int
    public var maxPacketBytes: Int
    public var timeBudget: TimeInterval

    public init(
        maxInputBytes: Int64 = 8 * 1024 * 1024, maxPackets: Int = 128,
        maxPacketBytes: Int = 2 * 1024 * 1024, timeBudget: TimeInterval = 5
    ) {
        self.maxInputBytes = maxInputBytes
        self.maxPackets = maxPackets
        self.maxPacketBytes = maxPacketBytes
        self.timeBudget = timeBudget
    }
}

/// Typed stop reasons thrown by a controlled probe.
public enum ProbeError: Error, Sendable, Equatable, LocalizedError {
    case invalidLimits, inputLimit, packetLimit, packetSizeLimit, timedOut, invalidReaderResult, unsupportedURL, sourceBusy

    public var errorDescription: String? {
        switch self {
        case .invalidLimits: "Probe limits must be nonnegative, with a finite time budget."
        case .inputLimit: "Probe input byte limit reached."
        case .packetLimit: "Probe packet limit reached."
        case .packetSizeLimit: "Probe packet exceeds the inspection size limit."
        case .timedOut: "Probe deadline reached."
        case .invalidReaderResult: "Probe reader returned more bytes than requested."
        case .unsupportedURL: "Controlled probes support file, HTTP and HTTPS URLs, or a custom IOReader."
        case .sourceBusy: "No HTTP origin request slot is available for this probe."
        }
    }
}

/// One-shot thread-safe cancellation token for synchronous probes.
public final class ProbeCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var handlers: [UUID: ProbeInterruption] = [:]

    public init() {}
    public var isCancelled: Bool { lock.withLock { cancelled } }

    public func cancel() {
        let pending = lock.withLock { cancelled = true; return Array(handlers.values) }
        for handler in pending { handler.fire() }
    }

    fileprivate func register(_ handler: ProbeInterruption) -> UUID {
        let id = UUID()
        let fire = lock.withLock { handlers[id] = handler; return cancelled }
        if fire { handler.fire() }
        return id
    }

    fileprivate func remove(_ id: UUID) {
        lock.withLock { handlers.removeValue(forKey: id) }?.invalidate()
    }

    fileprivate func completing<T>(_ body: () throws -> T) throws -> T {
        try lock.withLock {
            if cancelled { throw CancellationError() }
            return try body()
        }
    }
}

private final class ProbeInterruption: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var action: (@Sendable () -> Void)?

    init(_ action: @escaping @Sendable () -> Void) { self.action = action }

    func fire() {
        lock.lock(); defer { lock.unlock() }
        let action = self.action; self.action = nil
        action?()
    }

    func invalidate() { lock.lock(); action = nil; lock.unlock() }
}

final class ProbeControl: @unchecked Sendable {
    let limits: ProbeLimits?
    private let cancellation: ProbeCancellation?
    private let now: @Sendable () -> TimeInterval
    private let deadline: TimeInterval?
    private let lock = NSLock()
    private var failure: (any Error)?
    private var completed = false
    private var inputBytes: Int64 = 0
    private var packets = 0
    private var interruption: ProbeInterruption?
    private var cancellationID: UUID?
    private var timer: DispatchSourceTimer?

    init(
        limits: ProbeLimits?, cancellation: ProbeCancellation?,
        now: @escaping @Sendable () -> TimeInterval = { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000 },
        scheduleDeadline: Bool = true
    ) throws {
        if let limits {
            guard limits.maxInputBytes >= 0, limits.maxPackets >= 0, limits.maxPacketBytes >= 0,
                  limits.timeBudget.isFinite, limits.timeBudget >= 0 else { throw ProbeError.invalidLimits }
        }
        self.limits = limits
        self.cancellation = cancellation
        self.now = now
        deadline = limits.map { now() + $0.timeBudget }
        if let cancellation {
            cancellationID = cancellation.register(ProbeInterruption { [weak self] in self?.stop(CancellationError()) })
        }
        if scheduleDeadline, let limits {
            let timer = DispatchSource.makeTimerSource()
            timer.setEventHandler { [weak self] in self?.stop(ProbeError.timedOut) }
            let dispatchLimit = Double(Int.max / 1_000_000_000)
            timer.schedule(deadline: limits.timeBudget >= dispatchLimit ? .distantFuture : .now() + limits.timeBudget)
            self.timer = timer
            timer.resume()
        }
    }

    func interrupt(using action: @escaping @Sendable () -> Void) {
        let handler = ProbeInterruption(action)
        let stopped = lock.withLock { interruption = handler; return failure != nil }
        if stopped { handler.fire() }
    }

    func stop(_ error: any Error) {
        let handler: ProbeInterruption? = lock.withLock {
            guard !completed else { return nil }
            if failure == nil { failure = error }
            return interruption
        }
        handler?.fire()
    }

    func check() throws {
        if cancellation?.isCancelled == true { stop(CancellationError()) }
        if let deadline, now() >= deadline { stop(ProbeError.timedOut) }
        if let error = lock.withLock({ failure }) { throw error }
    }

    var isStopped: Bool { (try? check()) == nil }
    var remainingTime: TimeInterval? { deadline.map { max(0, $0 - now()) } }
    var remainingInputBytes: Int64? { limits.map { l in lock.withLock { max(0, l.maxInputBytes - inputBytes) } } }

    func inputAllowance(_ requested: Int32) throws -> Int32 {
        try check()
        guard let limits else { return requested }
        let remaining = lock.withLock { limits.maxInputBytes - inputBytes }
        guard remaining > 0 else { stop(ProbeError.inputLimit); throw ProbeError.inputLimit }
        return Int32(min(Int64(requested), remaining))
    }

    func consumedInput(_ count: Int32, requested: Int32) throws {
        guard count <= requested else { stop(ProbeError.invalidReaderResult); throw ProbeError.invalidReaderResult }
        if count > 0 { lock.withLock { inputBytes += Int64(count) } }
        try check()
    }

    func willReadPacket() throws {
        try check()
        if let limits, lock.withLock({ packets >= limits.maxPackets }) {
            stop(ProbeError.packetLimit); throw ProbeError.packetLimit
        }
    }

    func receivedPacket(_ packet: UnsafePointer<AVPacket>) throws {
        try check()
        if let limits, Int(packet.pointee.size) > limits.maxPacketBytes {
            stop(ProbeError.packetSizeLimit); throw ProbeError.packetSizeLimit
        }
        lock.withLock { packets += 1 }
    }

    func complete() throws {
        func commit() throws {
            try lock.withLock {
                if let deadline, now() >= deadline, failure == nil { failure = ProbeError.timedOut }
                if let failure { throw failure }
                completed = true
            }
        }
        if let cancellation { try cancellation.completing(commit) } else { try commit() }
    }

    func finish() {
        timer?.cancel(); timer = nil
        if let cancellationID { cancellation?.remove(cancellationID); self.cancellationID = nil }
        let handler = lock.withLock {
            completed = true
            let handler = interruption; interruption = nil
            return handler
        }
        handler?.invalidate()
    }
}
