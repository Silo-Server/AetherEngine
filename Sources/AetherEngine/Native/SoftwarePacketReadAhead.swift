import Foundation

struct SoftwarePacketCacheTimingRecord: Sendable { let pts: Int64, duration: Int64, key: Bool, cursor: SoftwarePacketDiskFIFO.Cursor }
struct SoftwarePacketCacheTimingBatch: Sendable {
    let invalid: Bool, records: [SoftwarePacketCacheTimingRecord]
    var oldestUsableChunk: UInt64? = nil, calibrationPressure = false
}
protocol SoftwarePacketCacheTimingSource: AnyObject, Sendable {
    func append(_ packet: SoftwareStoredPacket, cursor: SoftwarePacketDiskFIFO.Cursor, epoch: UInt64)
    func drain(epoch: UInt64) -> SoftwarePacketCacheTimingBatch
    func seconds(position: Int64, epoch: UInt64) -> Double?
    func evict(before chunk: UInt64, epoch: UInt64)
}

/// Compressed VOD/live packet prefetch decoupled from renderer pacing.
/// Cached seeks move only the consumer cursor; producer appends run concurrently with consumer reads.
final class SoftwarePacketReadAhead: @unchecked Sendable {
    struct Stream: Sendable { let index: Int32, numerator: Int32, denominator: Int32; var audioTiming: SoftwareAudioPacketTiming? = nil }
    struct Snapshot: Sendable {
        let packetCount: Int, bytes: Int, residentBytes: Int, frontier: Double?, generation: UInt64
        let seeking: Bool, sourceEnded: Bool, sourceEpoch: UInt64, cacheSeekHits: UInt64, cacheSeekMisses: UInt64
    }
    enum ReadError: Error { case interrupted, closed, corruptFIFO, idle }
    private enum FailureOrigin: Int { case none = 0, sourceRead = 1024, storage = 2048, envelope = 4096 }
    private struct Keyframe { let seconds: Double, cursor: SoftwarePacketDiskFIFO.Cursor }
    static let snappedKeySlackSeconds = 0.0005
    private static let maximumKeyframes = 65_536, audioRestartSpacing = 0.25, audioRestartLeadSeconds = 0.2, audioRestartMaximumLeadSeconds = 5.0

    private let condition = NSCondition(), consumerLock = NSLock(), fifo: any SoftwarePacketStore
    private let readSource: @Sendable (@Sendable () -> Bool) throws -> SoftwareStoredPacket?
    private let beforeConsumerOperation: (@Sendable () -> Void)?
    private let video: Stream, audio: Stream?, byteBudget: Int, forwardSeconds: Double
    private let forwardOnly: Bool, anchorsOnLastKeyframe: Bool, cacheTiming: (any SoftwarePacketCacheTimingSource)?

    private var producerQoS: qos_class_t = QOS_CLASS_USER_INITIATED, reportedProducerQoS: qos_class_t = QOS_CLASS_USER_INITIATED
    private var waitingConsumers = 0, producerParked = false, consumerWaitEvents: UInt64 = 0, consumerBlockedSeconds: Double = 0
    private var lastStarvationLog: DispatchTime?, generation: UInt64 = 0, sourceEpoch: UInt64 = 0, cacheSeekHits: UInt64 = 0, cacheSeekMisses: UInt64 = 0
    private var sourceRepositioning = false, resetPending = false, seeking = false, closed = false, started = false, ended = false
    private var failure: Error?, failureOrigin: FailureOrigin = .none, lastCoverageDiagnosticFlags: Int?
    private var count = 0, bytes = 0, residentBytes = 0, sourceClock: Double, storedVideoSeconds: Double?, consumedVideoSeconds: Double?
    private var videoCoverage: SoftwarePacketCoverage, audioCoverage: SoftwareAudioPacketCoverage, presentationCoverage: SoftwareVideoPacketCoverage?
    private var keyframes: [Keyframe] = [], audioRestartPoints: [Keyframe] = [], pendingVideoSkip: (generation: UInt64, records: Int)?
    private var residency = SoftwarePacketResidency(), timingResidency = SoftwarePacketResidency(), cacheTimingInvalid = false, calibrationPressure = false

    private var retainedPacketsUsableLocked: Bool { failure == nil || failureOrigin == .sourceRead }
    var producerParkedForTesting: Bool { withCondition { producerParked } }
    #if DEBUG
    var consumerWaitStateForTesting: (waiting: Int, completed: UInt64) { withCondition { (waitingConsumers, consumerWaitEvents) } }
    #endif

    init(video: Stream, audio: Stream?, byteBudget: Int, forwardSeconds: Double, initialSourceClock: Double,
         fifo: any SoftwarePacketStore, videoReorderDepth: Int? = nil, cacheTiming: (any SoftwarePacketCacheTimingSource)? = nil,
         coverageRangeCap: Int = 4096, anchorsOnLastKeyframe: Bool = false, forwardOnly: Bool = false,
         beforeConsumerOperation: (@Sendable () -> Void)? = nil,
         readSource: @escaping @Sendable (@Sendable () -> Bool) throws -> SoftwareStoredPacket?) {
        self.cacheTiming = forwardOnly ? nil : cacheTiming; self.forwardOnly = forwardOnly
        self.anchorsOnLastKeyframe = anchorsOnLastKeyframe; self.video = video; self.audio = audio
        self.byteBudget = max(1, byteBudget); self.forwardSeconds = max(1, forwardSeconds); self.sourceClock = initialSourceClock; self.fifo = fifo
        self.videoCoverage = SoftwarePacketCoverage(maximumRangeCount: coverageRangeCap)
        self.audioCoverage = SoftwareAudioPacketCoverage(
            timeBaseNumerator: audio?.numerator ?? 1, timeBaseDenominator: audio?.denominator ?? 1, timing: audio?.audioTiming, maximumRangeCount: coverageRangeCap)
        self.presentationCoverage = (forwardOnly ? nil : videoReorderDepth).map {
            SoftwareVideoPacketCoverage(timeBaseNumerator: video.numerator, timeBaseDenominator: video.denominator, reorderDepth: $0, maximumRangeCount: coverageRangeCap)
        }
        self.beforeConsumerOperation = beforeConsumerOperation; self.readSource = readSource
    }

    func start() {
        guard withCondition({ guard !started, !closed else { return false }; started = true; return true }) else { return }
        let thread = Thread { self.produce() }
        thread.name = "AetherEngine.SoftwarePacketReadAhead.producer"; thread.stackSize = 1 << 20; thread.qualityOfService = .userInitiated; thread.start()
    }

    var queuedPacketCount: Int { withCondition { count } }
    var retainedKeyframeSeconds: [Double] { withCondition { keyframes.map(\.seconds) } }
    var snapshot: Snapshot {
        withCondition {
            applyCacheTimingLocked()
            return Snapshot(packetCount: count, bytes: bytes, residentBytes: residentBytes,
                            frontier: sourceRepositioning || closed ? nil : frontierLocked(bridgesAudioJitter: true),
                            generation: generation, seeking: seeking, sourceEnded: ended, sourceEpoch: sourceEpoch,
                            cacheSeekHits: cacheSeekHits, cacheSeekMisses: cacheSeekMisses)
        }
    }

    var residentRanges: [ClosedRange<Double>] {
        if consumerLock.try() {
            if fifo.evictPurgedHistory() { withCondition { if !closed, !sourceRepositioning, !resetPending { copyDiskStateLocked(fifo.snapshot) } } }
            consumerLock.unlock()
        }
        let (logFlags, meta): (Int?, (SoftwarePacketCoverage, SoftwareVideoPacketCoverage?, SoftwareAudioPacketCoverage, [Keyframe], Double, Double)?) = withCondition {
            applyCacheTimingLocked()
            var flags = failureOrigin.rawValue
            if closed { flags |= 1 }; if sourceRepositioning { flags |= 2 }; if resetPending { flags |= 4 }; if failure != nil { flags |= 8 }
            if !fifo.retainsConsumedPackets { flags |= 16 }; if presentationCoverage?.isInvalidated == true || cacheTimingInvalid { flags |= 32 }
            if ended { flags |= 64 }; if audio != nil && audioCoverage.rangeCount == 0 { flags |= 128 }; if keyframes.isEmpty { flags |= 256 }
            if residency.videoFloor == .infinity || residency.audioFloor == .infinity { flags |= 512 }
            if (presentationCoverage?.rangeCount ?? videoCoverage.rangeCount) == 0 { flags |= 8192 }
            let emit = lastCoverageDiagnosticFlags != flags ? flags : nil; lastCoverageDiagnosticFlags = flags
            guard !closed, !sourceRepositioning, !resetPending, retainedPacketsUsableLocked, fifo.retainsConsumedPackets, !cacheTimingInvalid else { return (emit, nil) }
            return (emit, (videoCoverage, presentationCoverage, audioCoverage, keyframes,
                           cacheTiming == nil ? residency.videoFloor : timingResidency.videoFloor, residency.audioFloor))
        }
        if let logFlags { EngineLog.emitLazy("[SWCacheCoverage] flags=\(logFlags)", category: .swPlayback) }
        guard let (vCov, pCov, aCov, keys, vFloor, aFloor) = meta else { return [] }
        let vRanges = pCov?.rangesSeconds ?? vCov.rangesSeconds(timeBaseNumerator: video.numerator, timeBaseDenominator: video.denominator)
        let ranges = audio.map { SoftwarePacketCoverage.intersection(vRanges, aCov.rangesSeconds(timeBaseNumerator: $0.numerator, timeBaseDenominator: $0.denominator)) } ?? vRanges
        guard let keyframe = keys.lazy.map(\.seconds).filter({ $0 >= vFloor }).min() else { return [] }
        let floor = max(keyframe, audio == nil ? -.infinity : aFloor)
        return ranges.compactMap { let s = max($0.lowerBound, floor); return s < $0.upperBound ? s...$0.upperBound : nil }
    }

    func updatePlayhead(_ seconds: Double) { guard seconds.isFinite else { return }; withCondition { sourceClock = seconds; condition.broadcast() } }
    @discardableResult func beginSeek(to seconds: Double) -> UInt64 {
        withCondition { generation &+= 1; seeking = true; if seconds.isFinite { sourceClock = seconds }; condition.broadcast(); return generation }
    }

    func prepareSeek(_ token: UInt64, to seconds: Double, snapped: Bool = false) throws -> Bool {
        consumerLock.lock(); defer { consumerLock.unlock() }
        let (restore, videoSkip, audioLine) = try withCondition { () throws -> (SoftwarePacketDiskFIFO.Cursor?, Int, String?) in
            guard token == generation, seeking, !closed else { throw ReadError.interrupted }
            applyCacheTimingLocked()
            let covered = !sourceRepositioning && !resetPending && retainedPacketsUsableLocked
                && seconds.isFinite && (frontierLocked(at: seconds).map { $0 > seconds } ?? false)
            // Converting a snapped keyframe back to source seconds can round just below it.
            let latestKey = snapped && anchorsOnLastKeyframe ? seconds + Self.snappedKeySlackSeconds : seconds
            let cands = covered ? keyframes.filter { $0.seconds <= latestKey }.sorted { $0.seconds < $1.seconds } : []
            let anchor = cands.isEmpty ? nil : cands[max(0, cands.count - (anchorsOnLastKeyframe ? 1 : 2))]
            var cursor = anchor?.cursor, skip = 0, line: String?
            if let anchor, audio != nil {
                if let pt = audioRestartPointLocked(for: seconds) {
                    if pt.cursor.recordIndex < anchor.cursor.recordIndex {
                        cursor = pt.cursor; skip = anchor.cursor.recordIndex - pt.cursor.recordIndex
                        line = "[SWCache] seek audio restart target_s=\(String(format: "%.3f", seconds)) audio_s=\(String(format: "%.3f", pt.seconds)) keyframe_s=\(String(format: "%.3f", anchor.seconds)) skipped_records=\(skip)"
                    }
                } else { cursor = nil; line = "[SWCache] seek declined target_s=\(String(format: "%.3f", seconds)) reason=no_audio_restart_point" }
            }
            pendingVideoSkip = nil; return (cursor, skip, line)
        }
        if let audioLine { EngineLog.emitLazy(audioLine, category: .swPlayback) }
        if let restore {
            do {
                try fifo.restore(to: restore)
                return try withCondition {
                    guard token == generation, !closed else { throw ReadError.interrupted }
                    copyDiskStateLocked(fifo.snapshot); sourceClock = seconds; consumedVideoSeconds = seconds; cacheSeekHits &+= 1
                    pendingVideoSkip = videoSkip > 0 ? (token, videoSkip) : nil; condition.broadcast(); return true
                }
            } catch SoftwarePacketDiskFIFO.Failure.invalidCursor {}
        }
        return try withCondition {
            guard token == generation, !closed else { throw ReadError.interrupted }
            sourceEpoch &+= 1; sourceRepositioning = true; resetPending = true
            clearSourceMetadataLocked(); sourceClock = seconds; cacheSeekMisses &+= 1; condition.broadcast(); return false
        }
    }

    func stillRun(atSeconds seconds: Double, maxPackets: Int, maxSpanSeconds: Double, reorderTail: Int, isCancelled: (() -> Bool)? = nil) -> [SoftwareStoredPacket]? {
        guard seconds.isFinite, maxPackets > 0, isCancelled?() != true else { return nil }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(750))
        let anchor: Keyframe? = withCondition {
            applyCacheTimingLocked()
            guard !closed, !sourceRepositioning, !resetPending, retainedPacketsUsableLocked, frontierLocked(at: seconds).map({ $0 > seconds }) ?? false else { return nil }
            return keyframes.filter { $0.seconds <= seconds }.max { $0.seconds < $1.seconds }
        }
        guard let anchor, seconds - anchor.seconds <= maxSpanSeconds else { return nil }
        var run: [SoftwareStoredPacket] = [], reached = false, tail = reorderTail, overflow = false
        do {
            try fifo.readHistory(from: anchor.cursor) { data in
                if isCancelled?() == true || (isCancelled != nil && ContinuousClock.now >= deadline) { overflow = true; return false }
                let p = try SoftwareStoredPacket.decode(data); guard p.streamIndex == video.index else { return true }
                if run.isEmpty, p.flags & 1 == 0 { overflow = true; return false }
                run.append(p); if run.count > maxPackets { overflow = true; return false }
                if reached { tail -= 1; return tail > 0 }
                if let pts = streamSeconds(p.pts, video), pts >= seconds { reached = true; return tail > 0 }
                return true
            }
        } catch { return nil }
        return reached && !overflow && isCancelled?() != true ? run : nil
    }

    func endSeek(_ token: UInt64, sourceClock: Double) {
        withCondition { guard token == generation, !closed else { return }; self.sourceClock = sourceClock; seeking = false; sourceRepositioning = false; condition.broadcast() }
    }
    func close() {
        let needsCleanup = withCondition { () -> Bool in
            guard !closed else { return false }
            closed = true; generation &+= 1; sourceEpoch &+= 1; clearSourceMetadataLocked(); condition.broadcast(); return !started
        }
        if needsCleanup { DispatchQueue.global(qos: .utility).async { try? self.fifo.close() } }
    }

    func read(isCurrent: @Sendable () -> Bool = { true }, maximumWait: TimeInterval? = nil) throws -> SoftwareStoredPacket? {
        var starvationLine: String?
        let waitResult: (token: UInt64, hadPackets: Bool)
        do {
            defer { if let starvationLine { EngineLog.emitLazy(starvationLine, category: .swPlayback) } }
            waitResult = try withCondition { () throws -> (token: UInt64, hadPackets: Bool) in
                let token = generation; var waitStart: DispatchTime?, waitExpired = false
                let deadline = count == 0 ? maximumWait.map { Date(timeIntervalSinceNow: max(0, $0)) } : nil
                while count == 0, !ended, failure == nil, !closed, !seeking, token == generation, isCurrent() {
                    if waitStart == nil { waitStart = .now(); waitingConsumers += 1; condition.broadcast() }
                    if let deadline { if !condition.wait(until: deadline) { waitExpired = true; break } } else { condition.wait() }
                }
                if let waitStart {
                    waitingConsumers -= 1; consumerWaitEvents &+= 1
                    consumerBlockedSeconds += Double(DispatchTime.now().uptimeNanoseconds - waitStart.uptimeNanoseconds) / 1e9
                    if !closed { starvationLine = starvationLineLocked() }
                }
                if closed { throw ReadError.closed }
                if waitExpired, count == 0, !ended, failure == nil, !seeking, token == generation, isCurrent() { throw ReadError.idle }
                return (token, count > 0)
            }
        }
        let token = waitResult.token, hadPackets = waitResult.hadPackets
        if hadPackets { beforeConsumerOperation?() }
        consumerLock.lock(); defer { consumerLock.unlock() }
        let skipStart = try withCondition { () throws -> Int? in
            guard !closed else { throw ReadError.closed }
            guard !seeking, token == generation, isCurrent() else { throw ReadError.interrupted }
            if count == 0 { if let error = failure { throw error }; guard ended else { throw ReadError.interrupted }; return nil }
            return pendingVideoSkip.flatMap { $0.generation == token ? $0.records : nil } ?? 0
        }
        guard var videoSkip = skipStart else { return nil }
        var packet: SoftwareStoredPacket
        repeat {
            guard let popped = try fifo.popPacket() else { throw ReadError.corruptFIFO }
            packet = popped; guard videoSkip > 0 else { break }; videoSkip -= 1
        } while packet.streamIndex == video.index
        try fifo.trimConsumed(toByteBudget: max(0, byteBudget - 1))
        return try withCondition {
            if pendingVideoSkip?.generation == token { pendingVideoSkip = videoSkip > 0 ? (token, videoSkip) : nil }
            guard !closed, !seeking, token == generation, isCurrent() else { throw ReadError.interrupted }
            if !sourceRepositioning, !resetPending { copyDiskStateLocked(fifo.snapshot) }
            applyCacheTimingLocked()
            if packet.streamIndex == video.index {
                if cacheTiming != nil { packet.cacheTimingEpoch = sourceEpoch }
                if let s = cacheTiming?.seconds(position: packet.position, epoch: sourceEpoch) ?? (cacheTiming == nil ? streamSeconds(packet.pts, video) : nil) { consumedVideoSeconds = s }
                else if cacheTiming != nil, !cacheTimingInvalid { consumedVideoSeconds = sourceClock }
            }
            condition.broadcast(); return packet
        }
    }

    private func produce() {
        applyProducerQoS(QOS_CLASS_USER_INITIATED, reservoir: nil, waiting: 0)
        defer { consumerLock.lock(); try? fifo.close(); consumerLock.unlock() }
        while true {
            let step: (token: UInt64, reset: Bool, reservoir: Double?, waiting: Int)? = withCondition {
                while !closed && !resetPending && (sourceRepositioning || ended || failure != nil || shouldParkLocked()) { producerParked = true; condition.wait() }
                producerParked = false
                if closed { return nil }
                return (sourceEpoch, resetPending, reservoirSecondsLocked(), waitingConsumers)
            }
            guard let step else { return }
            retuneProducerQoS(reservoir: step.reservoir, waiting: step.waiting)
            if step.reset {
                consumerLock.lock()
                do { try fifo.reset(); withCondition { if step.token == sourceEpoch { resetPending = false }; condition.broadcast() } }
                catch { recordFailure(error, token: step.token, origin: .storage) }
                consumerLock.unlock(); continue
            }
            autoreleasepool { producePacket(token: step.token) }
        }
    }

    private func producePacket(token: UInt64) {
        var origin: FailureOrigin = .sourceRead
        do {
            let packet = try readSource { [self] in withCondition { token == sourceEpoch && !closed && !sourceRepositioning } }
            guard let packet else {
                withCondition { if token == sourceEpoch, !sourceRepositioning, !closed { presentationCoverage?.finish(); ended = true }; condition.broadcast() }; return
            }
            origin = .envelope
            let recordBytes = packet.encodedByteCount, serialize = cacheTiming != nil
            if serialize { consumerLock.lock() }; defer { if serialize { consumerLock.unlock() } }
            guard withCondition({ token == sourceEpoch && !closed && !sourceRepositioning && !resetPending }) else { return }
            do {
                let reservation = min(byteBudget, recordBytes) + min(8, byteBudget - min(byteBudget, recordBytes))
                try fifo.trimConsumed(toByteBudget: byteBudget - reservation)
                let cursor = try fifo.append(encoding: packet)
                if packet.streamIndex == video.index { cacheTiming?.append(packet, cursor: cursor, epoch: token) }
                withCondition {
                    if token == sourceEpoch, !closed, !sourceRepositioning, !resetPending {
                        copyDiskStateLocked(fifo.snapshot)
                        if forwardOnly { if packet.streamIndex == video.index, let s = streamSeconds(packet.pts, video) { storedVideoSeconds = s } }
                        else { indexPacketLocked(packet, cursor: cursor) }
                    }
                    applyCacheTimingLocked(); condition.broadcast()
                }
            } catch { recordFailure(error, token: token, origin: .storage) }
        } catch { recordFailure(error, token: token, origin: origin) }
    }

    private func indexPacketLocked(_ packet: SoftwareStoredPacket, cursor: SoftwarePacketDiskFIFO.Cursor) {
        if (packet.streamIndex == video.index && cacheTiming == nil) || packet.streamIndex == audio?.index {
            let s = packet.streamIndex == video.index ? video : audio!
            residency.insert(chunkID: cursor.chunkID, pts: packet.pts, duration: packet.duration, numerator: s.numerator, denominator: s.denominator, isVideo: packet.streamIndex == video.index)
        }
        if packet.streamIndex == video.index, cacheTiming == nil {
            recordVideoCoverageLocked(pts: packet.pts, duration: packet.duration, isKey: packet.flags & 1 != 0, cursor: cursor)
        } else if let audio, packet.streamIndex == audio.index {
            if audioCoverage.isFull, let tick = playheadTick(audio) { audioCoverage.prune(before: tick) }
            audioCoverage.insert(pts: packet.pts, duration: packet.duration, byteCount: packet.bytes.count)
            if packet.flags & 1 != 0, let seconds = streamSeconds(packet.pts, audio),
               audioRestartPoints.last.map({ abs(seconds - $0.seconds) >= Self.audioRestartSpacing }) ?? true {
                Self.appendCapped(&audioRestartPoints, Keyframe(seconds: seconds, cursor: cursor))
            }
        }
    }

    private func recordVideoCoverageLocked(pts: Int64, duration: Int64, isKey: Bool, cursor: SoftwarePacketDiskFIFO.Cursor) {
        if presentationCoverage != nil {
            if presentationCoverage?.isFull == true, let tick = playheadTick(video) { presentationCoverage?.prune(before: tick) }
            presentationCoverage?.insert(pts: pts)
        } else {
            if videoCoverage.isFull, let tick = playheadTick(video) { videoCoverage.prune(before: tick) }
            videoCoverage.insert(pts: pts, duration: duration)
        }
        if let seconds = streamSeconds(pts, video) { storedVideoSeconds = seconds; if isKey { Self.appendCapped(&keyframes, Keyframe(seconds: seconds, cursor: cursor)) } }
    }

    private func applyCacheTimingLocked() {
        guard !closed, !sourceRepositioning, !resetPending, let cacheTiming else { return }
        let batch = cacheTiming.drain(epoch: sourceEpoch)
        if calibrationPressure != batch.calibrationPressure { calibrationPressure = batch.calibrationPressure; condition.broadcast() }
        if let floor = batch.oldestUsableChunk { keyframes.removeAll { $0.cursor.chunkID < floor }; timingResidency.evict(before: floor) }
        if batch.invalid {
            cacheTimingInvalid = true; keyframes.removeAll(keepingCapacity: true); videoCoverage.reset(); presentationCoverage?.reset()
            storedVideoSeconds = nil; consumedVideoSeconds = nil; return
        }
        guard !cacheTimingInvalid else { return }
        for r in batch.records {
            timingResidency.insert(chunkID: r.cursor.chunkID, pts: r.pts, duration: r.duration, numerator: video.numerator, denominator: video.denominator, isVideo: true)
            recordVideoCoverageLocked(pts: r.pts, duration: r.duration, isKey: r.key, cursor: r.cursor)
        }
    }

    private func withCondition<T>(_ body: () throws -> T) rethrows -> T { condition.lock(); defer { condition.unlock() }; return try body() }
    private func shouldParkLocked() -> Bool {
        guard count > 0 else { return false }
        if calibrationPressure || residentBytes >= byteBudget { return true }
        if let r = reservoirSecondsLocked(), r >= forwardSeconds { return true }
        return frontierLocked().map { $0 - sourceClock >= forwardSeconds } ?? false
    }
    private func audioRestartPointLocked(for seconds: Double) -> Keyframe? {
        let usable = audioRestartPoints.filter { $0.seconds <= seconds + Self.audioRestartSpacing && seconds - $0.seconds <= Self.audioRestartMaximumLeadSeconds }
        return usable.filter { $0.seconds <= seconds - Self.audioRestartLeadSeconds }.max { $0.seconds < $1.seconds } ?? usable.min { $0.seconds < $1.seconds }
    }
    private func frontierLocked(at seconds: Double? = nil, bridgesAudioJitter: Bool = false) -> Double? {
        guard !cacheTimingInvalid else { return nil }
        let clock = seconds ?? sourceClock
        let vEnd = presentationCoverage?.frontierSeconds(containing: clock, timeBaseNumerator: video.numerator, timeBaseDenominator: video.denominator)
            ?? videoCoverage.frontierSeconds(containing: clock, timeBaseNumerator: video.numerator, timeBaseDenominator: video.denominator)
        let aEnd = audio.flatMap { audioCoverage.frontierSeconds(containing: clock, timeBaseNumerator: $0.numerator, timeBaseDenominator: $0.denominator, bridgesTimestampJitter: bridgesAudioJitter) }
        return SoftwarePacketCoverage.combinedFrontier(video: vEnd, audio: aEnd, requiresAudio: audio != nil)
    }
    private func playheadTick(_ s: Stream) -> Int64? {
        guard s.numerator > 0, s.denominator > 0 else { return nil }
        let t = (sourceClock * Double(s.denominator) / Double(s.numerator)).rounded(.down)
        return t.isFinite && t > -9.0e18 && t < 9.0e18 ? Int64(t) : nil
    }
    private func streamSeconds(_ pts: Int64, _ s: Stream) -> Double? {
        guard pts != Int64.min, s.numerator > 0, s.denominator > 0 else { return nil }
        let v = Double(pts) * Double(s.numerator) / Double(s.denominator); return v.isFinite ? v : nil
    }
    private static func appendCapped(_ list: inout [Keyframe], _ item: Keyframe) { list.append(item); if list.count > maximumKeyframes { list.removeFirst(min(1024, list.count)) } }
    private func clearSourceMetadataLocked() {
        count = 0; bytes = 0; residentBytes = 0; ended = false; failure = nil; failureOrigin = .none
        videoCoverage.reset(); audioCoverage.reset(); presentationCoverage?.reset(); storedVideoSeconds = nil; consumedVideoSeconds = nil
        keyframes.removeAll(keepingCapacity: true); audioRestartPoints.removeAll(keepingCapacity: true); pendingVideoSkip = nil
        residency = SoftwarePacketResidency(); timingResidency = SoftwarePacketResidency(); cacheTimingInvalid = false; calibrationPressure = false
    }
    private func copyDiskStateLocked(_ state: SoftwarePacketDiskFIFO.Snapshot) {
        count = state.count; bytes = state.byteCount; residentBytes = state.residentByteCount
        if let floor = state.oldestRetainedChunkID {
            keyframes.removeAll { $0.cursor.chunkID < floor }; audioRestartPoints.removeAll { $0.cursor.chunkID < floor }
            residency.evict(before: floor); timingResidency.evict(before: floor); cacheTiming?.evict(before: floor, epoch: sourceEpoch)
        } else { keyframes.removeAll(keepingCapacity: true); audioRestartPoints.removeAll(keepingCapacity: true) }
    }
    private func recordFailure(_ error: Error, token: UInt64, origin: FailureOrigin) {
        withCondition { guard token == sourceEpoch, !closed else { return }; failure = error; failureOrigin = origin; resetPending = false; condition.broadcast() }
    }
    private func reservoirSecondsLocked() -> Double? {
        guard let stored = storedVideoSeconds else { return nil }
        let s = stored - (consumedVideoSeconds ?? sourceClock); guard s.isFinite else { return nil }
        return (forwardOnly && abs(s) >= forwardSeconds + LiveTimelineFold.thresholdSeconds) ? nil : max(0, s)
    }

    static func producerMayRelax(currentlyRelaxed: Bool, consumersWaiting: Int, reservoirSeconds: Double?, forwardSeconds: Double) -> Bool {
        guard consumersWaiting == 0, let reservoirSeconds, reservoirSeconds.isFinite else { return false }
        return reservoirSeconds >= (currentlyRelaxed ? boostReservoirSeconds(forwardSeconds: forwardSeconds) : relaxReservoirSeconds(forwardSeconds: forwardSeconds))
    }
    static func relaxReservoirSeconds(forwardSeconds: Double) -> Double { forwardSeconds.isFinite && forwardSeconds > 0 ? max(2, forwardSeconds * 0.5) : .infinity }
    static func boostReservoirSeconds(forwardSeconds: Double) -> Double { forwardSeconds.isFinite && forwardSeconds > 0 ? max(1, forwardSeconds * 0.25) : .infinity }
    private func retuneProducerQoS(reservoir: Double?, waiting: Int) {
        let relax = Self.producerMayRelax(currentlyRelaxed: producerQoS == QOS_CLASS_UTILITY, consumersWaiting: waiting, reservoirSeconds: reservoir, forwardSeconds: forwardSeconds)
        applyProducerQoS(relax ? QOS_CLASS_UTILITY : QOS_CLASS_USER_INITIATED, reservoir: reservoir, waiting: waiting)
    }
    private func applyProducerQoS(_ requested: qos_class_t, reservoir: Double?, waiting: Int) {
        guard requested != producerQoS else { return }
        producerQoS = requested; pthread_set_qos_class_self_np(requested, 0); withCondition { reportedProducerQoS = requested }
        EngineLog.emitLazy(
            "[SWReadAhead] producer qos -> \(QoSClass.name(requested)) (now=\(QoSClass.name(qos_class_self())) "
            + "reservoir=\(reservoir.map { String(format: "%.1f", $0) } ?? "n/a")s "
            + "relax=\(String(format: "%.1f", Self.relaxReservoirSeconds(forwardSeconds: forwardSeconds)))s "
            + "boost=\(String(format: "%.1f", Self.boostReservoirSeconds(forwardSeconds: forwardSeconds)))s waiting=\(waiting))",
            category: .swPlayback)
    }
    private func starvationLineLocked() -> String? {
        let now = DispatchTime.now()
        if let last = lastStarvationLog, now.uptimeNanoseconds - last.uptimeNanoseconds < 1_000_000_000 { return nil }
        lastStarvationLog = now
        return "[SWReadAhead] consumer starved: waits=\(consumerWaitEvents) blocked=\(String(format: "%.2f", consumerBlockedSeconds))s "
            + "reservoir=\(reservoirSecondsLocked().map { String(format: "%.1f", $0) } ?? "n/a")s qos=\(QoSClass.name(reportedProducerQoS))"
    }
}

/// Per-chunk high-water timestamps so evicted reordered packets clip advertised residency conservatively.
struct SoftwarePacketResidency: Sendable {
    private struct Chunk: Sendable { let id: UInt64; var videoEnd = -Double.infinity, audioEnd = -Double.infinity }
    private var chunks: [Chunk] = []
    private(set) var videoFloor = -Double.infinity, audioFloor = -Double.infinity
    private let maximumChunks: Int
    init(maximumChunks: Int = 4096) { self.maximumChunks = max(1, maximumChunks) }
    mutating func insert(chunkID: UInt64, pts: Int64, duration: Int64, numerator: Int32, denominator: Int32, isVideo: Bool) {
        if chunks.last?.id != chunkID { if chunks.count == maximumChunks { discardFirst(1) }; chunks.append(Chunk(id: chunkID)) }
        let (end, ov) = pts.addingReportingOverflow(max(1, duration))
        let seconds: Double = (pts == Int64.min || ov || numerator <= 0 || denominator <= 0
            || Int64(exactly: Double(end)) != end) ? .infinity : Double(end) * Double(numerator) / Double(denominator)
        let i = chunks.count - 1
        if isVideo { chunks[i].videoEnd = max(chunks[i].videoEnd, seconds) } else { chunks[i].audioEnd = max(chunks[i].audioEnd, seconds) }
    }
    mutating func evict(before chunkID: UInt64) { discardFirst(chunks.prefix { $0.id < chunkID }.count) }
    private mutating func discardFirst(_ count: Int) {
        guard count > 0 else { return }
        for c in chunks.prefix(count) { videoFloor = max(videoFloor, c.videoEnd); audioFloor = max(audioFloor, c.audioEnd) }
        chunks.removeFirst(count)
    }
}
