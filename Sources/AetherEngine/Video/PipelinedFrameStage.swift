import CoreMedia
import CoreVideo
import Foundation
import Metal

/// Encoded, uncommitted GPU work for one frame, holding its `MetalTextureLease` until completion (GPU-201).
struct EncodedGPUWork: @unchecked Sendable {
    let commandBuffer: MTLCommandBuffer, textures: MetalTextureLease?
    let failure: (MTLCommandBufferStatus, Error?) -> Error

    func finish(forcedError: Error? = nil) throws -> Double {
        withExtendedLifetime(textures) {}
        if let forcedError { throw failure(.error, forcedError) }
        guard commandBuffer.status == .completed else { throw failure(commandBuffer.status, commandBuffer.error) }
        return max(0, (commandBuffer.gpuEndTime - commandBuffer.gpuStartTime) * 1000)
    }

    static func isBackgroundRefusal(_ error: Error) -> Bool {
        if let wrapped = error as? GPUStageFailure, let underlying = wrapped.underlying { return isBackgroundRefusal(underlying) }
        let ns = error as NSError
        return ns.domain == MTLCommandBufferErrorDomain && ns.code == Int(MTLCommandBufferError.Code.notPermitted.rawValue)
    }

    func commitAndWait() throws -> Double { commandBuffer.commit(); commandBuffer.waitUntilCompleted(); return try finish() }
}

/// Ordered in-flight GPU stage pipeline (AE#957): keeps up to `depth` frames on the GPU (2 frames halved
/// A12 MetalFX 720p->2160p from 17.7 ms to 9.9 ms), preserves order, and drops stale generations (AE#491).
final class PipelinedFrameStage: @unchecked Sendable {
    enum Begun: @unchecked Sendable {
        case passThrough, drop, ready(CVPixelBuffer)
        case gpu(EncodedGPUWork, complete: @Sendable (_ holdMs: Double) -> CVPixelBuffer?)
        case later(_ start: (_ resume: @escaping @Sendable (Begun) -> Void) -> Void)

        func runSync(start: UInt64 = DispatchTime.now().uptimeNanoseconds) -> CVPixelBuffer? {
            var step = self
            if case let .later(startStep) = step {
                let box = SyncBox<Begun>(); startStep { box.put($0) }; step = box.take()
            }
            switch step {
            case .passThrough, .later, .drop: return nil
            case let .ready(b): return b
            case let .gpu(work, complete):
                work.commandBuffer.commit(); work.commandBuffer.waitUntilCompleted()
                return complete(MetalFrameIO.elapsedMs(since: start))
            }
        }
    }

    static let defaultDepth = 2, settleTimeout = 0.5
    let depth: Int, settleTimeout: Double
    private let deliver: DecodedFrameHandler, begin: (CVPixelBuffer, CMTime, Data?) -> Begun
    private let stamp: @Sendable () -> UInt64, isCurrent: @Sendable (UInt64) -> Bool
    private let slots: DispatchSemaphore, undelivered = DispatchGroup()
    private let deliveryQueue = DispatchQueue(label: "AetherEngine.PipelinedFrameStage.delivery", qos: .userInteractive)
    private let lock = NSLock()
    private var entries: [Entry] = [], delivering = false
    private let inputQueue: DispatchQueue?
    private let resetHistory: (@Sendable () -> Void)?
    private var reorderDepth = SampleBufferRenderer.hardwareDecoderReorderDepth
    private var pendingInput: [Entry] = []

    private final class Entry: @unchecked Sendable {
        let original: CVPixelBuffer, pts: CMTime, hdr10Plus: Data?, generation: UInt64
        var output: CVPixelBuffer?, done = false, dropped = false, released: UInt64?
        init(original: CVPixelBuffer, pts: CMTime, hdr10Plus: Data?, generation: UInt64) {
            self.original = original; self.pts = pts; self.hdr10Plus = hdr10Plus; self.generation = generation
        }
    }

    init(depth: Int = defaultDepth, settleTimeout: Double = PipelinedFrameStage.settleTimeout, ordersInput: Bool = false,
         resetHistory: (@Sendable () -> Void)? = nil,
         stamp: @escaping @Sendable () -> UInt64 = { 0 }, isCurrent: @escaping @Sendable (UInt64) -> Bool = { _ in true },
         deliver: @escaping DecodedFrameHandler, begin: @escaping (CVPixelBuffer, CMTime, Data?) -> Begun) {
        self.depth = max(1, depth); self.settleTimeout = settleTimeout; self.resetHistory = resetHistory
        inputQueue = ordersInput ? DispatchQueue(label: "AetherEngine.PipelinedFrameStage.input", qos: .userInteractive) : nil
        self.deliver = deliver; self.begin = begin; self.stamp = stamp; self.isCurrent = isCurrent
        slots = DispatchSemaphore(value: self.depth)
    }

    var frameHandler: DecodedFrameHandler { { [self] b, p, h in submit(b, pts: p, hdr10Plus: h) } }
    var inFlight: Int { lock.withLock { entries.count } }
    var hasUnsettledWork: Bool { undelivered.wait(timeout: .now()) == .timedOut }

    // Open can fall back to a decoder that already outputs presentation order.
    // Configure this before feeding any packets, while the handler is still idle.
    var ordersInput: Bool { inputQueue?.sync { reorderDepth > 0 } ?? false }
    var usesHistory: Bool { resetHistory != nil }
    func usePresentationOrderInput() { inputQueue?.sync { reorderDepth = 0 } }

    func submit(_ buffer: CVPixelBuffer, pts: CMTime, hdr10Plus: Data?) {
        let generation = stamp()
        guard isCurrent(generation) else { return }
        let entry = Entry(original: buffer, pts: pts, hdr10Plus: hdr10Plus, generation: generation)
        guard let inputQueue else { start(entry); return }
        // A hardware decoder may return B pictures in decode order. Only a temporal
        // stage needs the renderer's bounded reorder window before GPU submission.
        inputQueue.sync {
            guard reorderDepth > 0 else { start(entry); return }
            guard pts.isNumeric, isCurrent(generation) else { return }
            if pendingInput.first?.generation != generation { pendingInput.removeAll(keepingCapacity: true) }
            let i = pendingInput.firstIndex { $0.pts > pts } ?? pendingInput.endIndex
            pendingInput.insert(entry, at: i)
            if pendingInput.count > reorderDepth { start(pendingInput.removeFirst()) }
        }
    }

    private func start(_ entry: Entry, deadline: DispatchTime = .distantFuture) {
        let start = DispatchTime.now().uptimeNanoseconds
        guard slots.wait(timeout: deadline) == .success else { return }
        guard (deadline == .distantFuture || DispatchTime.now() < deadline), isCurrent(entry.generation) else { slots.signal(); return }
        undelivered.enter()
        let alone: Bool = lock.withLock { let a = entries.isEmpty && !delivering; entries.append(entry); return a }
        handle(begin(entry.original, entry.pts, entry.hdr10Plus), entry: entry, start: start, inline: alone, allowLater: true)
    }

    private func handle(_ step: Begun, entry: Entry, start: UInt64, inline: Bool, allowLater: Bool) {
        switch step {
        case .passThrough: finish(entry, output: nil, inline: inline)
        case let .ready(output): finish(entry, output: output, inline: inline)
        case .drop: finish(entry, output: nil, inline: inline, dropped: true)
        case let .gpu(work, complete):
            if allowLater { lock.withLock { entry.released = DispatchTime.now().uptimeNanoseconds } }
            work.commandBuffer.addCompletedHandler { [self] _ in
                let released = lock.withLock { entry.released ?? DispatchTime.now().uptimeNanoseconds }
                finish(entry, output: complete(Double(released - start) / 1_000_000), inline: false)
            }
            work.commandBuffer.commit()
        case let .later(startStep) where allowLater:
            startStep { [self] next in handle(next, entry: entry, start: start, inline: false, allowLater: false) }
            lock.withLock { entry.released = DispatchTime.now().uptimeNanoseconds }
        case .later: finish(entry, output: nil, inline: inline)
        }
    }

    func settle(endOfStream: Bool = false) {
        let deadline = DispatchTime.now() + settleTimeout
        if let inputQueue {
            // Keep backpressure on submitters, but never wait past the deadline for
            // admission or inline delivery. Reserve the tail before waiting on it.
            undelivered.enter()
            inputQueue.async { [self] in
                defer {
                    pendingInput.removeAll(keepingCapacity: true)
                    resetHistory?()
                    undelivered.leave()
                }
                guard endOfStream else { return }
                for entry in pendingInput {
                    guard DispatchTime.now() < deadline else { break }
                    if isCurrent(entry.generation) { start(entry, deadline: deadline) }
                }
            }
        } else { resetHistory?() }
        if undelivered.wait(timeout: deadline) == .timedOut {
            EngineLog.emitLazy("[FramePipeline] settle: \(inFlight) frame(s) still in flight after \(settleTimeout) s", category: .swPlayback)
        }
    }

    private func finish(_ entry: Entry, output: CVPixelBuffer?, inline: Bool, dropped: Bool = false) {
        let runInline: Bool = lock.withLock {
            entry.output = output; entry.dropped = dropped; entry.done = true
            if inline, entries.first === entry, !delivering { entries.removeFirst(); return true }
            return false
        }
        if runInline { hand(entry) } else { deliveryQueue.async { [self] in drain() } }
    }

    private func drain() {
        while let head = lock.withLock({ () -> Entry? in
            guard let first = entries.first, first.done else { delivering = false; return nil }
            entries.removeFirst(); delivering = true; return first
        }) { hand(head) }
    }

    private func hand(_ entry: Entry) {
        if !entry.dropped, isCurrent(entry.generation) { deliver(entry.output ?? entry.original, entry.pts, entry.hdr10Plus) }
        slots.signal(); undelivered.leave()
    }
}

/// Shared rolling PTS frame-interval estimator and deduplicated pass-through / background-refusal logger.
struct FrameStageTracker {
    static let intervalWindow = 8, maxFrameDelta = 0.5
    let configuredInterval: Double
    private(set) var frameInterval: Double
    private var recentPTS: [Double] = [], lastNote: String?
    var backgroundRefusalNoted = false

    init(frameInterval: Double) { configuredInterval = frameInterval; self.frameInterval = frameInterval }

    mutating func observe(pts: CMTime) {
        guard pts.isNumeric else { return }
        recentPTS = Self.recentPTS(recentPTS, adding: pts.seconds)
        frameInterval = Self.liveInterval(deltas: Self.framePeriods(recentPTS), configured: configuredInterval)
    }

    mutating func clearNote() { lastNote = nil }
    mutating func notePassThrough(_ note: String, tag: String) {
        guard note != lastNote else { return }
        lastNote = note; EngineLog.emitLazy("[\(tag)] passing frames through: \(note)", category: .swPlayback)
    }

    mutating func handleBackgroundRefusal(_ error: Error, tag: String) -> Bool {
        guard EncodedGPUWork.isBackgroundRefusal(error) else { return false }
        if !backgroundRefusalNoted {
            backgroundRefusalNoted = true
            EngineLog.emitLazy("[\(tag)] GPU work not permitted in the background, passing frames through", category: .swPlayback)
        }
        return true
    }

    static func recentPTS(_ window: [Double], adding seconds: Double) -> [Double] {
        guard let lo = window.min(), let hi = window.max(), seconds >= lo - maxFrameDelta, seconds <= hi + maxFrameDelta else { return [seconds] }
        return window.contains(seconds) ? window : Array((window + [seconds]).suffix(intervalWindow + 1))
    }
    static func framePeriods(_ window: [Double]) -> [Double] {
        let s = window.sorted()
        return zip(s, s.dropFirst()).map { $1 - $0 }.filter { $0 > 0 && $0 <= maxFrameDelta }
    }
    static func liveInterval(deltas: [Double], configured: Double) -> Double {
        guard deltas.count >= intervalWindow else { return configured }
        let s = deltas.suffix(intervalWindow).sorted(), m = s.count / 2
        return s.count % 2 == 0 ? (s[m - 1] + s[m]) / 2 : s[m]
    }
}

protocol GPUStageFailure: Error { var underlying: Error? { get } }

struct UncheckedSendable<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

final class SyncBox<Value>: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0); private var value: Value?
    func put(_ value: Value) { self.value = value; semaphore.signal() }
    func take() -> Value { semaphore.wait(); return value! }
}
