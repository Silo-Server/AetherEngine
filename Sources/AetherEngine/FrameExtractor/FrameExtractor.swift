import Foundation
import CoreGraphics
import os

/// A resident still's measured timestamp on the caller's timeline.
public struct ScrubFrame: @unchecked Sendable {
    public let image: CGImage, actualSeconds: Double, refined: Bool, validRange: Range<Double>?
    public init(image: CGImage, actualSeconds: Double, refined: Bool, validRange: Range<Double>? = nil) {
        self.image = image; self.actualSeconds = actualSeconds; self.refined = refined; self.validRange = validRange
    }
}

enum ScrubSegmentTime {
    static func displayTime(rawPTS: Double, carriedOffset: Double, displayOrigin: Double) -> Double? {
        guard rawPTS.isFinite, carriedOffset.isFinite, displayOrigin.isFinite else { return nil }
        return rawPTS + carriedOffset - displayOrigin
    }
}

/// Extraction mode: `thumbnail` (keyframe, downscaled), `preview` (frame-accurate, downscaled),
/// `snapshot` (frame-accurate, full/maxSize).
public enum FrameMode: Sendable, Hashable {
    case thumbnail, preview, snapshot
    var isFrameAccurate: Bool { self != .thumbnail }
    var usesTargetWidth: Bool { self != .snapshot }
    var isElective: Bool { self != .snapshot }
    func accepts(framePTS: Int64, targetPTS: Int64) -> Bool { !isFrameAccurate || framePTS == Int64.min || framePTS >= targetPTS }
}

/// A bounded one-shot still; nil `actualSeconds` means the source supplied no timestamp.
public struct BoundedStillFrame: @unchecked Sendable {
    public let image: CGImage, actualSeconds: Double?
    public init(image: CGImage, actualSeconds: Double?) { self.image = image; self.actualSeconds = actualSeconds }
}

/// What a still request produced: `.image`, `.yielded` (retryable), or `.unavailable`.
public enum StillOutcome: @unchecked Sendable {
    case image(CGImage), yielded, unavailable
    public var image: CGImage? { if case .image(let image) = self { image } else { nil } }
}

/// Anything that hands out keyframe stills by time (enables fake injection in tests).
public protocol StillSource: Sendable {
    func thumbnailOutcome(at seconds: Double, maxWidth: Int) async -> StillOutcome
}

/// Count-bounded per-mode LRU cache owned exclusively by `FrameExtractor`.
final class FrameCache {
    private struct Key: Hashable { let position: Double; let width: CGFloat, height: CGFloat }
    private struct Bucket {
        let limit: Int
        var order: [Key] = [], store: [Key: CGImage] = [:]
        mutating func get(_ key: Key) -> CGImage? { guard let img = store[key] else { return nil }; touch(key); return img }
        mutating func set(_ image: CGImage, for key: Key) {
            store[key] = image; touch(key)
            while store.count > limit, let lru = order.popLast() { store[lru] = nil }
        }
        mutating func clear() { order.removeAll(); store.removeAll() }
        private mutating func touch(_ key: Key) { if let i = order.firstIndex(of: key) { order.remove(at: i) }; order.insert(key, at: 0) }
    }

    private let thumbnailBucketSeconds: Double
    private var buckets: [FrameMode: Bucket]

    init(thumbnailLimit: Int, snapshotLimit: Int, thumbnailBucketSeconds: Double, previewLimit: Int = 2) {
        precondition(previewLimit >= 0, "previewLimit must not be negative")
        precondition(thumbnailBucketSeconds > 0, "thumbnailBucketSeconds must be positive")
        self.thumbnailBucketSeconds = thumbnailBucketSeconds
        buckets = [.thumbnail: Bucket(limit: thumbnailLimit), .preview: Bucket(limit: previewLimit), .snapshot: Bucket(limit: snapshotLimit)]
    }

    private func key(seconds: Double, mode: FrameMode, targetWidth: Int, maxSize: CGSize?) -> Key {
        switch mode {
        case .thumbnail: return Key(position: min((max(0, seconds) / thumbnailBucketSeconds).rounded(.down), 0x1p62), width: CGFloat(targetWidth), height: 0)
        case .preview:   return Key(position: max(0, seconds), width: CGFloat(targetWidth), height: 0)
        case .snapshot:
            let s = maxSize.flatMap { $0.width > 0 && $0.height > 0 ? $0 : nil }
            return Key(position: max(0, seconds), width: s?.width ?? 0, height: s?.height ?? 0)
        }
    }

    func get(mode: FrameMode, seconds: Double, targetWidth: Int = 0, maxSize: CGSize? = nil) -> CGImage? {
        buckets[mode]?.get(key(seconds: seconds, mode: mode, targetWidth: targetWidth, maxSize: maxSize))
    }
    func set(_ image: CGImage, mode: FrameMode, seconds: Double, targetWidth: Int = 0, maxSize: CGSize? = nil) {
        buckets[mode]?.set(image, for: key(seconds: seconds, mode: mode, targetWidth: targetWidth, maxSize: maxSize))
    }
    func clear() { for mode in buckets.keys { buckets[mode]?.clear() } }
}

/// Produces still images from a media URL or `IOReader` via an isolated FFmpeg decode context.
public actor FrameExtractor: StillSource {
    private let context: FrameDecodeContext, cache: FrameCache, decodeQueue: DispatchQueue
    private let yieldWhile: (@Sendable () -> Bool)?
    private final class CancelToken: @unchecked Sendable {
        private let flag = OSAllocatedUnfairLock(initialState: false)
        var isCancelled: Bool { flag.withLockUnchecked { $0 } }
        func cancel() { flag.withLockUnchecked { $0 = true } }
    }
    private final class QueueStamp: @unchecked Sendable { var value = 0 }

    private var currentToken: CancelToken?, boundedCancellation: ProbeCancellation?, isShutDown = false
    private var idleInterval: Duration, idleTask: Task<Void, Never>?
    private var residentApproximation: (width: Int, frame: ScrubFrame)?
    private(set) var openDecoderPixelArea = 0, knownDecoderPixelArea = 0, queueJobsInFlight = 0
    private let queueStamp = QueueStamp()
    private var lastReportedStamp = 0
    nonisolated let residentIdentity: String?
    nonisolated static let residentIdleInterval: Duration = .seconds(3)

    var budgetedDecoderPixelArea: Int { queueJobsInFlight > 0 ? max(openDecoderPixelArea, knownDecoderPixelArea) : openDecoderPixelArea }
    var decoderMayBeOpen: Bool { openDecoderPixelArea > 0 || queueJobsInFlight > 0 }
    func reserveDecode() { queueJobsInFlight += 1 }
    func endDecodeReservation() { queueJobsInFlight -= 1 }
    func clearResidentPreviewCache() { currentToken?.cancel(); residentApproximation = nil }
    func releaseDecoder() async {
        guard !isShutDown, decoderMayBeOpen else { return }
        idleTask?.cancel(); idleTask = nil; let ctx = context; await runOnQueue { ctx.close() }
    }
    func residentPreview(rawTarget: Double, refined: Bool, maxWidth: Int,
                         isCancelled: @escaping @Sendable () -> Bool) async -> ScrubFrame? {
        guard !isShutDown, rawTarget.isFinite, !Task.isCancelled, !isCancelled(), maxWidth > 0 else { return nil }
        currentToken?.cancel(); boundedCancellation?.cancel()
        let token = CancelToken(); currentToken = token
        defer { if !isShutDown, currentToken === token { scheduleIdleClose() } }
        if !refined, let cached = residentApproximation, cached.width == maxWidth { return cached.frame }
        let ctx = context
        let result: ScrubFrame? = await withTaskCancellationHandler {
            await runOnQueue {
                guard !token.isCancelled, !isCancelled() else { return nil }
                do { try ctx.ensureOpen() } catch { return nil }
                var actual: Double?, didRefine = false
                let image = ctx.decodeFrame(
                    at: 0, mode: refined ? .snapshot : .thumbnail, targetWidth: maxWidth,
                    maxSize: CGSize(width: CGFloat(maxWidth), height: CGFloat(maxWidth)),
                    isCancelled: { token.isCancelled || isCancelled() }, residentTarget: rawTarget,
                    reportResidentTime: { actual = $0; didRefine = $1 })
                guard let image, let actual, !token.isCancelled, !isCancelled() else { return nil }
                return ScrubFrame(image: image, actualSeconds: actual, refined: didRefine)
            }
        } onCancel: { token.cancel() }
        guard !Task.isCancelled, !isCancelled(), !token.isCancelled else { return nil }
        if !refined, let result, result.image.bytesPerRow * result.image.height <= 512 * 1_024 { residentApproximation = (maxWidth, result) }
        return result
    }

    private init(context: FrameDecodeContext, yieldWhile: (@Sendable () -> Bool)?,
                 residentIdentity: String? = nil, idleInterval: Duration = .seconds(10)) {
        self.context = context; self.idleInterval = idleInterval; self.residentIdentity = residentIdentity; self.yieldWhile = yieldWhile
        cache = FrameCache(thumbnailLimit: 24, snapshotLimit: 2, thumbnailBucketSeconds: 1.0)
        decodeQueue = DispatchQueue(label: "com.aetherengine.frameextractor", qos: .utility)
    }

    public init(url: URL, httpHeaders: [String: String] = [:], selectTitleID: Int? = nil, yieldWhile: (@Sendable () -> Bool)? = nil) {
        self.init(context: FrameDecodeContext(url: url, httpHeaders: httpHeaders, selectTitleID: selectTitleID), yieldWhile: yieldWhile)
    }
    init(url: URL, requestHeaderStore: RequestHeaderStore, selectTitleID: Int?, decryption: ClearKeyDecryption?, yieldWhile: (@Sendable () -> Bool)?) {
        self.init(context: FrameDecodeContext(url: url, httpHeaders: requestHeaderStore.current, selectTitleID: selectTitleID,
                                              requestHeaderStore: requestHeaderStore, decryption: decryption), yieldWhile: yieldWhile)
    }
    init(reader: IOReader, formatHint: String?, selectTitleID: Int?, decryption: ClearKeyDecryption?, yieldWhile: (@Sendable () -> Bool)?) {
        self.init(context: FrameDecodeContext(reader: reader, formatHint: formatHint, selectTitleID: selectTitleID, decryption: decryption), yieldWhile: yieldWhile)
    }
    public init(reader: IOReader, formatHint: String? = nil, selectTitleID: Int? = nil, yieldWhile: (@Sendable () -> Bool)? = nil) {
        self.init(context: FrameDecodeContext(reader: reader, formatHint: formatHint, selectTitleID: selectTitleID), yieldWhile: yieldWhile)
    }
    init(residentReader: IOReader, formatHint: String, identity: String, residentBudget: Duration = .milliseconds(750), toneMapper: HDRToneMapper? = nil) {
        self.init(context: FrameDecodeContext(reader: residentReader, formatHint: formatHint, residentBudget: residentBudget, toneMapper: toneMapper),
                  yieldWhile: nil, residentIdentity: identity, idleInterval: Self.residentIdleInterval)
    }

    public nonisolated static let yieldMinForwardBufferSeconds: Double = 3.0
    public nonisolated static let yieldHealthyTicksRequired = 3
    public nonisolated static func shouldYield(restartInFlight: Bool, consecutiveHealthyTicks: Int) -> Bool {
        restartInFlight || consecutiveHealthyTicks < yieldHealthyTicksRequired
    }

    public func thumbnail(at seconds: Double, maxWidth: Int = 320) async -> CGImage? {
        await produce(at: seconds, mode: .thumbnail, targetWidth: maxWidth, maxSize: nil).image
    }
    public func thumbnailOutcome(at seconds: Double, maxWidth: Int) async -> StillOutcome {
        await produce(at: seconds, mode: .thumbnail, targetWidth: maxWidth, maxSize: nil)
    }
    public func preview(at seconds: Double, maxWidth: Int = 320) async -> CGImage? {
        await produce(at: seconds, mode: .preview, targetWidth: maxWidth, maxSize: nil).image
    }
    public func snapshot(at seconds: Double, maxSize: CGSize? = nil) async -> CGImage? {
        await produce(at: seconds, mode: .snapshot, targetWidth: 0, maxSize: maxSize).image
    }

    func snapshot(afterFirstFrameBy offset: Double, maxSize: CGSize? = nil) async -> CGImage? {
        guard !isShutDown, offset.isFinite else { return nil }
        let ctx = context
        let image = await runOnQueue { () -> FrameResult in
            do { try ctx.ensureOpen() } catch { FrameDecodeContext.logOpenFailure(error); return FrameResult(image: nil) }
            return FrameResult(image: ctx.decodeFrame(at: 0, mode: .snapshot, targetWidth: 0, maxSize: maxSize, afterFirstFrame: offset, isCancelled: { false }))
        }.image
        scheduleIdleClose()
        return image
    }

    func boundedLocalStill(at seconds: Double, refined: Bool, maxWidth: Int,
                           isCancelled: @escaping @Sendable () -> Bool) async -> (image: CGImage, decodedSeconds: Double?)? {
        guard !isShutDown, seconds.isFinite, seconds >= 0 else { return nil }
        currentToken?.cancel()
        let token = CancelToken(); currentToken = token
        let ctx = context, mode: FrameMode = refined ? .snapshot : .thumbnail, size = CGSize(width: maxWidth, height: maxWidth)
        let result = await runOnQueue { () -> LocalStillResult? in
            guard !token.isCancelled, !isCancelled() else { return nil }
            do { try ctx.ensureOpen() } catch { FrameDecodeContext.logOpenFailure(error); return nil }
            var decoded: Double?
            guard let image = ctx.decodeFrame(at: seconds, mode: mode, targetWidth: maxWidth, maxSize: refined ? size : nil,
                                              isCancelled: { token.isCancelled || isCancelled() }, reportDecodedTime: { decoded = $0 }, bounded: true),
                  !token.isCancelled, !isCancelled() else { return nil }
            return LocalStillResult(image: image, decodedSeconds: decoded)
        }
        scheduleIdleClose()
        return result.map { ($0.image, $0.decodedSeconds) }
    }

    public func boundedSnapshot(at seconds: Double, maxSize: CGSize, limits: ProbeLimits, cancellation: ProbeCancellation) async -> BoundedStillFrame? {
        guard !isShutDown, seconds.isFinite, !Task.isCancelled, !cancellation.isCancelled,
              let control = try? ProbeControl(limits: limits, cancellation: cancellation) else { return nil }
        currentToken?.cancel(); boundedCancellation?.cancel(); boundedCancellation = cancellation
        let token = CancelToken(); currentToken = token
        let ctx = context
        let result = await withTaskCancellationHandler {
            await runOnQueue { () -> BoundedStillFrame? in
                guard !ctx.isOpen else { control.finish(); return nil }
                defer { ctx.close(); control.finish() }
                guard !token.isCancelled, !cancellation.isCancelled else { return nil }
                do { try ctx.ensureOpen(control: control) } catch { return nil }
                var actual: Double?
                guard let image = ctx.decodeFrame(at: seconds, mode: .snapshot, targetWidth: 0, maxSize: maxSize,
                                                  isCancelled: { token.isCancelled || cancellation.isCancelled || control.isStopped },
                                                  reportDecodedTime: { actual = $0 }),
                      !token.isCancelled, !cancellation.isCancelled else { return nil }
                do { try control.complete() } catch { return nil }
                return BoundedStillFrame(image: image, actualSeconds: actual)
            }
        } onCancel: { token.cancel(); cancellation.cancel() }
        if boundedCancellation === cancellation { boundedCancellation = nil }
        return !Task.isCancelled && !cancellation.isCancelled && !token.isCancelled ? result : nil
    }

    public func prewarm() async {
        guard !isShutDown else { return }; let ctx = context; await runOnQueue { try? ctx.ensureOpen() }; scheduleIdleClose()
    }
    public func shutdown() async {
        idleTask?.cancel(); isShutDown = true; currentToken?.cancel(); boundedCancellation?.cancel(); boundedCancellation = nil
        cache.clear(); residentApproximation = nil; let ctx = context; await runOnQueue { ctx.close() }
    }
    private func produce(at seconds: Double, mode: FrameMode, targetWidth: Int, maxSize: CGSize?) async -> StillOutcome {
        guard !isShutDown, seconds.isFinite, seconds >= 0 else { return .unavailable }
        guard !Task.isCancelled else { return .yielded }
        currentToken?.cancel(); boundedCancellation?.cancel()
        let token = CancelToken(); currentToken = token
        defer { if !isShutDown, currentToken === token { scheduleIdleClose() } }
        if let hit = cache.get(mode: mode, seconds: seconds, targetWidth: targetWidth, maxSize: maxSize) { return .image(hit) }
        if mode.isElective, yieldWhile?() == true {
            EngineLog.emitLazy("[FrameExtractor] \(mode) yielded: playback pipeline starved", category: .swPlayback, level: .verbose)
            return .yielded
        }
        let ctx = context
        let result = await withTaskCancellationHandler {
            await runOnQueue { () -> FrameResult in
                if token.isCancelled { return FrameResult(image: nil) }
                let start = DispatchTime.now(), wasOpen = ctx.isOpen, bytesBefore = ctx.bytesFetched
                do { try ctx.ensureOpen() } catch { FrameDecodeContext.logOpenFailure(error); return FrameResult(image: nil) }
                let image = ctx.decodeFrame(at: seconds, mode: mode, targetWidth: targetWidth, maxSize: maxSize, isCancelled: { token.isCancelled })
                let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
                EngineLog.emitLazy("[FrameExtractor] miss mode=\(mode) t=\(String(format: "%.2f", seconds))s took=\(String(format: "%.0f", ms))ms bytes=\(ctx.bytesFetched - bytesBefore) reopened=\(wasOpen ? "n" : "y") image=\(image == nil ? "nil" : "ok") cancelled=\(token.isCancelled ? "y" : "n")",
                               category: .swPlayback, level: .verbose)
                return FrameResult(image: image)
            }
        } onCancel: { token.cancel() }
        guard !isShutDown else { return .unavailable }
        guard !Task.isCancelled, !token.isCancelled else { return .yielded }
        guard let image = result.image else { return .unavailable }
        cache.set(image, mode: mode, seconds: seconds, targetWidth: targetWidth, maxSize: maxSize)
        return .image(image)
    }

    private func runOnQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        let ctx = context, stamp = queueStamp
        queueJobsInFlight += 1
        let (result, area, order) = await withCheckedContinuation { (cont: CheckedContinuation<(T, Int, Int), Never>) in
            decodeQueue.async { let r = work(); stamp.value += 1; cont.resume(returning: (r, ctx.openDecoderPixelArea, stamp.value)) }
        }
        queueJobsInFlight -= 1
        if area > 0 { knownDecoderPixelArea = area }
        if order > lastReportedStamp { lastReportedStamp = order; openDecoderPixelArea = area }
        return result
    }

    func setIdleIntervalForTesting(_ interval: Duration) { idleInterval = interval }
    func setReadDeadlineForTesting(_ seconds: TimeInterval) async { let ctx = context; await runOnQueue { ctx.readDeadlineSeconds = seconds } }
    private func scheduleIdleClose() {
        idleTask?.cancel()
        idleTask = Task { [weak self, idleInterval] in do { try await Task.sleep(for: idleInterval); await self?.idleClose() } catch {} }
    }
    private func idleClose() {
        cache.clear(); residentApproximation = nil; openDecoderPixelArea = 0
        let ctx = context, stamp = queueStamp; decodeQueue.async { ctx.close(); stamp.value += 1 }
    }
}

private struct FrameResult: @unchecked Sendable { let image: CGImage? }
private struct LocalStillResult: @unchecked Sendable { let image: CGImage; let decodedSeconds: Double? }
