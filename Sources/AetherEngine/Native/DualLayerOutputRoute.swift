// Only with the DualLayerDolbyVision trait (off by default).
#if DualLayerDolbyVision
import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import AetherLibavcodec
import AetherLibavutil

// MARK: - Seams

protocol OutputRouteDecoder: AnyObject {
    var feedEpoch: UInt64 { get }
    func decode(packet: UnsafeMutablePointer<AVPacket>, epoch: UInt64?)
    func submitBaseLayerFrame(_ buffer: CVPixelBuffer, pts: CMTime, hdr10Data: Data?, epoch: UInt64?)
    func flush()
    func close()
}
extension DualLayerVideoDecoder: OutputRouteDecoder {}

protocol OutputRouteSink: AnyObject {
    func enqueue(pixelBuffer: CVPixelBuffer, pts: CMTime, hdr10PlusData: Data?)
    func flushOutput(removingDisplayedImage: Bool)
}
extension SampleBufferRenderer: OutputRouteSink {
    func flushOutput(removingDisplayedImage: Bool) { flush(removingDisplayedImage: removingDisplayedImage) }
}

protocol OutputRouteFrameSource: AnyObject {
    func hasNewFrame(at time: CMTime) -> Bool
    func copyFrame(at time: CMTime) -> (buffer: CVPixelBuffer, display: CMTime)?
}

final class VideoOutputFrameSource: OutputRouteFrameSource, @unchecked Sendable {
    let output: AVPlayerItemVideoOutput
    init(_ output: AVPlayerItemVideoOutput) { self.output = output }
    func hasNewFrame(at time: CMTime) -> Bool { output.hasNewPixelBuffer(forItemTime: time) }
    func copyFrame(at time: CMTime) -> (buffer: CVPixelBuffer, display: CMTime)? {
        var display = CMTime.invalid
        guard let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: &display),
              display.isNumeric else { return nil }
        return (buffer, display)
    }
}

struct OutputRouteClockSample { var seconds: Double; var rate: Double }

// MARK: - Route

/// Profile 7 FEL route (`LoadOptions.dualLayerRoute == .avPlayerOutput`): pairs AVPlayer's decoded
/// base-layer frames with enhancement-layer packets via KVO + frame-interval scheduling (0 Hz when idle/paused).
final class DualLayerOutputRoute: VideoPacketTapReceiver, @unchecked Sendable {
    static let pullAheadSeconds = 0.15
    static let feedLeadFrames = 6.0
    static let jumpSeconds = 1.5
    static let lateFrameSeconds = 0.1
    static let idleAfterSeconds = 3.0
    static let defaultStopWaitSeconds = 2.0

    private enum FeedState { case needsRestart, following, uncovered }
    private enum Coverage { case pending, covered, uncovered }
    private enum PullExit { case windowFull(Double), waitingForFeed, waitingForFrame, batchCap }

    private struct SharedState {
        var player: AVPlayer? = nil, item: AVPlayerItem? = nil, frameSource: OutputRouteFrameSource? = nil, output: AVPlayerItemVideoOutput? = nil
        var timebaseSource: CMTimebase? = nil, childTimebase: CMTimebase? = nil, jumpObserver: NSObjectProtocol? = nil
        var feedTimer: DispatchSourceTimer? = nil, pullTimer: DispatchSourceTimer? = nil
        var opened = false, stopped = false, feedNeedsData = true, pullWaitingForFeed = false
        var generation: UInt64 = 0, jumpMark: UInt64 = 0, feedWakeSeq: UInt64 = 0, pullWakeSeq: UInt64 = 0
        var lastActivity: Double = ProcessInfo.processInfo.systemUptime
        var coverage: Coverage = .pending, fedItems: [Double] = []
        var fedCount = 0, resyncCount = 0, pulledCount = 0, composedSubmitted = 0, fallbackCount = 0, staleDropped = 0
        var failedWritesLogged = 0
    }

    private struct FeedCursor {
        var state: FeedState = .needsRestart, handledJumpMark: UInt64 = 0, restartFloor: UInt64 = 0
        var nextSeq: UInt64? = nil, lastFedItem: Double? = nil, lastLookupNewest: UInt64? = nil, lastLookupClock: Double? = nil
        var uncoveredLogged = false
    }

    private struct PullCursor { var generation: UInt64 = 0, cursor: Double? = nil, waitingSince: Double? = nil, degraded = false }

    private let sink: OutputRouteSink, renderer: SampleBufferRenderer?
    private let decoder: OutputRouteDecoder, concreteDecoder: DualLayerVideoDecoder?
    let history: VideoPacketHistory
    private(set) var tap: VideoPacketTap!
    private let frameInterval: Double, composeInPlace: Bool
    private let clockOverride: (@Sendable () -> OutputRouteClockSample?)?

    private let lock = NSLock()
    private let deliverLock = NSLock()
    private var shared = SharedState(), feedState = FeedCursor(), pullState = PullCursor()
    private var itemObservation: NSKeyValueObservation? = nil, timeControlObservation: NSKeyValueObservation? = nil
    private var rateObservation: NSKeyValueObservation? = nil, itemStatusObservation: NSKeyValueObservation? = nil
    private var timebaseRetryTask: Task<Void, Never>?

    private let feedQueue = DispatchQueue(label: "com.aetherengine.fel-output.feed", qos: .userInteractive)
    private let pullQueue = DispatchQueue(label: "com.aetherengine.fel-output.pull", qos: .userInteractive)
    private static let teardownQueue = DispatchQueue(label: "com.aetherengine.fel-output.teardown", qos: .userInitiated)
    var stopWaitSeconds = defaultStopWaitSeconds

    init(decoder: OutputRouteDecoder, sink: OutputRouteSink, history: VideoPacketHistory, frameRate: Double,
         composeInPlace: Bool = false, clock: (@Sendable () -> OutputRouteClockSample?)? = nil) {
        self.decoder = decoder; self.concreteDecoder = decoder as? DualLayerVideoDecoder
        self.sink = sink; self.renderer = sink as? SampleBufferRenderer
        self.history = history; self.frameInterval = 1 / frameRate
        self.composeInPlace = composeInPlace; self.clockOverride = clock
        self.shared.opened = concreteDecoder == nil
        self.tap = VideoPacketTap(receiver: self)
    }

    @MainActor
    convenience init?(frameRate: Double, composeInPlace: Bool = false,
                      historyCapacityBytes: Int = VideoPacketHistory.defaultCapacityBytes) {
        guard frameRate > 0, frameRate.isFinite,
              let composer = DoviFelComposer(), let history = VideoPacketHistory(capacityBytes: historyCapacityBytes)
        else { return nil }
        let renderer = SampleBufferRenderer()
        renderer.setReorderDepth(SampleBufferRenderer.presentationOrderReorderDepth)
        renderer.setHDROutput(true)
        self.init(decoder: DualLayerVideoDecoder(composer: composer), sink: renderer, history: history,
                  frameRate: frameRate, composeInPlace: composeInPlace)
    }

    var displayLayer: AVSampleBufferDisplayLayer? { renderer?.displayLayer }

    func attachFrameSource(_ source: OutputRouteFrameSource?) {
        lock.withLock { shared.frameSource = source; if source != nil { wakeLocked(pull: true) } }
    }

    // MARK: - Lifecycle

    @MainActor
    func start(player: AVPlayer) {
        lock.withLock { shared.player = player; shared.lastActivity = ProcessInfo.processInfo.systemUptime }
        concreteDecoder?.setRenderClock({ [weak self] () -> DualLayerVideoDecoder.RenderClockSample? in
            guard let self, let sample = self.readClock() else { return nil }
            return DualLayerVideoDecoder.RenderClockSample(
                seconds: sample.seconds, running: sample.rate > 0, prerolling: false,
                rate: sample.rate > 0 ? sample.rate : 1)
        }, frameRate: 1 / frameInterval)
        attachOnMain()
        // AE#998: never pass .new or .old in KVO options; always read properties on the observed object.
        itemObservation = player.observe(\.currentItem, options: [.initial]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.attachOnMain() }
        }
        timeControlObservation = player.observe(\.timeControlStatus, options: [.initial]) { [weak self] _, _ in
            self?.notePlayerActivity()
        }
        rateObservation = player.observe(\.rate, options: []) { [weak self] _, _ in
            self?.notePlayerActivity()
        }
        startSchedulers()
    }

    private func startSchedulers() {
        lock.withLock { () -> Void in
            guard !shared.stopped else { return }
            let feed = DispatchSource.makeTimerSource(queue: feedQueue)
            feed.setEventHandler { [weak self] in self?.feedTick() }
            let pull = DispatchSource.makeTimerSource(queue: pullQueue)
            pull.setEventHandler { [weak self] in self?.pullTick() }
            shared.feedTimer = feed; shared.pullTimer = pull
            wakeLocked(feed: true, pull: true)
            feed.resume(); pull.resume()
        }
    }

    @MainActor
    func stop(completion: (@MainActor () -> Void)? = nil) {
        timebaseRetryTask?.cancel(); timebaseRetryTask = nil
        [itemObservation, timeControlObservation, rateObservation, itemStatusObservation].forEach { $0?.invalidate() }
        itemObservation = nil; timeControlObservation = nil; rateObservation = nil; itemStatusObservation = nil
        let (item, output, observer, feed, pull) = lock.withLock {
            () -> (AVPlayerItem?, AVPlayerItemVideoOutput?, NSObjectProtocol?, DispatchSourceTimer?, DispatchSourceTimer?) in
            shared.stopped = true
            let out = (shared.item, shared.output, shared.jumpObserver, shared.feedTimer, shared.pullTimer)
            shared.item = nil; shared.output = nil; shared.frameSource = nil; shared.player = nil
            shared.jumpObserver = nil; shared.feedTimer = nil; shared.pullTimer = nil
            return out
        }
        feed?.cancel(); pull?.cancel()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        if let item, let output { item.remove(output) }
        tap.discardPending()
        EngineLog.emitLazy("[DualLayerOutputRoute] \(summary)", category: .engine)
        Self.teardownQueue.async { [self] in
            decoder.close()
            waitForTicksToEnd()
            DispatchQueue.main.async { [self] in
                MainActor.assumeIsolated {
                    if let renderer {
                        Task { @MainActor in
                            let detail = (await renderer.loadRenderMetrics()).map {
                                "total=\($0.total) dropped=\($0.dropped) corrupted=\($0.corrupted) "
                                    + "delaySeconds=\(String(format: "%.3f", $0.accumulatedDelay))"
                            } ?? "unavailable"
                            EngineLog.emitLazy("[DualLayerOutputRoute] presented: \(detail)", category: .engine)
                        }
                    }
                    sink.flushOutput(removingDisplayedImage: true)
                    if let layer = renderer?.displayLayer { layer.controlTimebase = nil }
                    completion?()
                }
            }
        }
    }

    private func waitForTicksToEnd() {
        let ended = DispatchGroup()
        for queue in [feedQueue, pullQueue] { queue.async(group: ended) {} }
        if ended.wait(timeout: .now() + stopWaitSeconds) == .timedOut {
            EngineLog.emitLazy(
                "[DualLayerOutputRoute] a tick was still running \(String(format: "%.1f", stopWaitSeconds)) s after the "
                + "decoder closed (waiting for a GPU slot?); stopping without it", category: .engine)
        }
    }

    var summary: String {
        lock.withLock {
            "summary: fed=\(shared.fedCount) pulled=\(shared.pulledCount) composed=\(shared.composedSubmitted) "
                + "baseLayerOnly=\(shared.fallbackCount) resyncs=\(shared.resyncCount) stale=\(shared.staleDropped) "
                + "history=\(history.count) failedWrites=\(history.failedWrites)"
        }
    }

    var counters: (fed: Int, pulled: Int, composed: Int, fallback: Int, resyncs: Int, stale: Int) {
        lock.withLock {
            (shared.fedCount, shared.pulledCount, shared.composedSubmitted,
             shared.fallbackCount, shared.resyncCount, shared.staleDropped)
        }
    }

    func setVideoGravity(_ gravity: AVLayerVideoGravity) {
        guard let layer = renderer?.displayLayer else { return }
        DispatchQueue.main.async { layer.videoGravity = gravity }
    }

    // MARK: - Clock, events & scheduling

    private func readClock() -> OutputRouteClockSample? {
        if let clockOverride { return clockOverride() }
        guard let tb: CMTimebase = lock.withLock({ shared.stopped ? nil : shared.timebaseSource }) else { return nil }
        let time = CMTimebaseGetTime(tb)
        return time.isNumeric ? .init(seconds: time.seconds, rate: CMTimebaseGetEffectiveRate(tb)) : nil
    }

    func clockDidJump() { noteActivity(bumpJump: true) }
    private func notePlayerActivity() { noteActivity(bumpJump: false) }

    private func noteActivity(bumpJump: Bool) {
        let needsTimebase = lock.withLock { () -> Bool in
            if bumpJump { shared.jumpMark &+= 1 }
            guard !shared.stopped else { return false }
            shared.lastActivity = ProcessInfo.processInfo.systemUptime
            wakeLocked(feed: true, pull: true)
            return shared.childTimebase == nil
        }
        if needsTimebase { Task { @MainActor [weak self] in self?.bindTimebaseOnMain() } }
    }

    private func wakeLocked(feed: Bool = false, pull: Bool = false) {
        guard !shared.stopped else { return }
        if feed, let t = shared.feedTimer {
            shared.feedWakeSeq &+= 1; t.schedule(deadline: .now(), repeating: .never, leeway: .milliseconds(1))
        }
        if pull, let t = shared.pullTimer {
            shared.pullWakeSeq &+= 1; t.schedule(deadline: .now(), repeating: .never, leeway: .milliseconds(1))
        }
    }

    private func scheduleNext(feed: Bool, after delay: TimeInterval?, ifSeq seq: UInt64) {
        guard let delay else { return }
        lock.withLock { () -> Void in
            guard !shared.stopped else { return }
            let timer = feed ? shared.feedTimer : shared.pullTimer
            let currentSeq = feed ? shared.feedWakeSeq : shared.pullWakeSeq
            guard let timer, currentSeq == seq else { return }
            let ms = max(1, Int((delay * 1000).rounded()))
            timer.schedule(deadline: .now() + .milliseconds(ms), repeating: .never,
                           leeway: .milliseconds(min(max(1, ms / 4), 10)))
        }
    }

    private func wantsPausedSettle() -> Bool {
        lock.withLock { ProcessInfo.processInfo.systemUptime - shared.lastActivity < Self.idleAfterSeconds }
    }

    // MARK: - AVPlayer binding (main thread)

    @MainActor
    private func attachOnMain() {
        let (isStopped, player, attached) = lock.withLock { (shared.stopped, shared.player, shared.item) }
        guard !isStopped, let player, let current = player.currentItem else {
            timebaseRetryTask?.cancel(); timebaseRetryTask = nil
            return
        }
        if attached !== current {
            timebaseRetryTask?.cancel(); timebaseRetryTask = nil
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: String](),
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ])
            output.suppressesPlayerRendering = true
            current.add(output)
            let (oldOutput, oldObserver) = lock.withLock { (shared.output, shared.jumpObserver) }
            itemStatusObservation?.invalidate()
            if let attached, let oldOutput { attached.remove(oldOutput) }
            if let oldObserver { NotificationCenter.default.removeObserver(oldObserver) }
            let observer = NotificationCenter.default.addObserver(
                forName: AVPlayerItem.timeJumpedNotification, object: current, queue: nil
            ) { [weak self] _ in self?.clockDidJump() }
            itemStatusObservation = current.observe(\.status, options: [.initial]) { [weak self] _, _ in
                self?.notePlayerActivity()
            }
            lock.withLock {
                shared.item = current; shared.output = output; shared.frameSource = VideoOutputFrameSource(output)
                shared.childTimebase = nil; shared.timebaseSource = nil; shared.jumpObserver = observer
            }
            if attached != nil { clockDidJump() }
        }
        bindTimebaseOnMain()
    }

    @MainActor
    private func bindTimebaseOnMain() {
        let (isStopped, current, needs) = lock.withLock { (shared.stopped, shared.item, shared.childTimebase == nil) }
        guard !isStopped, needs, let current, current.status != .failed else {
            timebaseRetryTask?.cancel(); timebaseRetryTask = nil
            return
        }
        guard let source = current.timebase else {
            if timebaseRetryTask == nil {
                let targetID = ObjectIdentifier(current)
                timebaseRetryTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(50))
                    guard let self, !Task.isCancelled else { return }
                    self.timebaseRetryTask = nil
                    let stillPending = self.lock.withLock { () -> Bool in
                        !self.shared.stopped && self.shared.childTimebase == nil
                            && self.shared.item.map(ObjectIdentifier.init) == targetID
                    }
                    if stillPending { self.bindTimebaseOnMain() }
                }
            }
            return
        }
        timebaseRetryTask?.cancel(); timebaseRetryTask = nil
        var child: CMTimebase?
        guard CMTimebaseCreateWithSourceTimebase(
            allocator: kCFAllocatorDefault, sourceTimebase: source, timebaseOut: &child
        ) == noErr, let child else { return }
        let now = CMTimebaseGetTime(source)
        CMTimebaseSetAnchorTime(child, timebaseTime: now, immediateSourceTime: now)
        CMTimebaseSetRate(child, rate: 1)
        lock.withLock {
            shared.childTimebase = child; shared.timebaseSource = source
            shared.lastActivity = ProcessInfo.processInfo.systemUptime
            wakeLocked(feed: true, pull: true)
        }
        renderer?.displayLayer.controlTimebase = child
    }

    // MARK: - VideoPacketTapReceiver

    func tapDidStart(codecpar: UnsafePointer<AVCodecParameters>, timeBase: AVRational, epoch: UInt64) {
        let alreadyOpen = lock.withLock { () -> Bool in let was = shared.opened; shared.opened = true; return was }
        guard !alreadyOpen else { return }
        defer { lock.withLock { wakeLocked(feed: true) } }
        guard let concreteDecoder else { return }
        do {
            try concreteDecoder.openExternalBaseLayer(
                codecpar: codecpar, timeBase: AVRational(num: 1, den: 90000), frameRate: 1 / frameInterval,
                composeInPlace: composeInPlace,
                onFrame: { [weak self] buffer, pts, extra in
                    self?.sink.enqueue(pixelBuffer: buffer, pts: pts, hdr10PlusData: extra)
                })
        } catch {
            EngineLog.emitLazy("[DualLayerOutputRoute] could not open the composer: \(error)", category: .swPlayback)
        }
    }

    func tapDidReceive(_ unit: TappedVideoPacket) {
        var packet: UnsafeMutablePointer<AVPacket>? = unit.packet
        defer { trackedPacketFree(&packet) }
        guard let data = unit.packet.pointee.data else { return }
        store(UnsafeRawBufferPointer(start: data, count: Int(unit.packet.pointee.size)),
              item: unit.item, decode: unit.decode, epoch: unit.epoch, isKeyframe: unit.isKeyframe)
    }

    func store(_ bytes: UnsafeRawBufferPointer, item: CMTime, decode: CMTime, epoch: UInt64, isKeyframe: Bool) {
        if history.append(bytes, item: item, decode: decode, epoch: epoch, isKeyframe: isKeyframe) != nil {
            lock.withLock { if shared.feedNeedsData { wakeLocked(feed: true) } }
            return
        }
        let failed = history.failedWrites
        let first = lock.withLock { () -> Bool in
            let isFirst = shared.failedWritesLogged == 0 && failed > 0
            shared.failedWritesLogged = failed
            return isFirst
        }
        if first {
            EngineLog.emitLazy("[DualLayerOutputRoute] the packet history could not store a packet (disk full?); "
                           + "frames without their enhancement layer play as the base layer", category: .swPlayback)
        }
    }

    // MARK: - Feed (enhancement layer)

    private var feedLead: Double { Self.pullAheadSeconds + Self.feedLeadFrames * frameInterval }

    func feedTick() {
        let (isStopped, seq, isOpen, mark) = lock.withLock {
            (shared.stopped, shared.feedWakeSeq, shared.opened, shared.jumpMark)
        }
        guard !isStopped, let sample = readClock() else { return }
        let clock = sample.seconds
        guard isOpen else {
            scheduleNext(feed: true, after: sample.rate > 0 ? frameInterval : nil, ifSeq: seq)
            return
        }
        if mark != feedState.handledJumpMark {
            feedState.handledJumpMark = mark; beginResync(flushing: true, floor: 0)
        } else if feedState.state == .following, clockIsFarFromFeed(clock) {
            beginResync(flushing: true, floor: 0)
        }
        if feedState.state != .following { tryRestart(clock: clock) }
        let fedAny = feedState.state == .following ? feedPackets(clock: clock) : false
        let nextEntry = feedState.state == .following ? feedState.nextSeq.flatMap { history.entry(seq: $0) } : nil
        let caughtUp = feedState.state == .following && (nextEntry.map { $0.item > clock + feedLead } ?? false)
        lock.withLock {
            shared.feedNeedsData = !caughtUp
            if sample.rate > 0 { shared.lastActivity = ProcessInfo.processInfo.systemUptime }
            if fedAny && shared.pullWaitingForFeed { wakeLocked(pull: true) }
        }
        let delay: TimeInterval? = sample.rate > 0
            ? (nextEntry.map { min(max(($0.item - feedLead - clock) / sample.rate, min(frameInterval * 0.5, 0.012)), frameInterval) }
                ?? min(max(frameInterval / max(sample.rate, 0.25), 0.012), 0.05))
            : (caughtUp || !wantsPausedSettle() ? nil : max(frameInterval, 0.05))
        scheduleNext(feed: true, after: delay, ifSeq: seq)
    }

    private func clockIsFarFromFeed(_ clock: Double) -> Bool {
        guard let seq = feedState.nextSeq, let last = feedState.lastFedItem else { return false }
        if clock < last - feedLead - Self.jumpSeconds { return true }
        return clock > last + Self.jumpSeconds && (history.entry(seq: seq).map { $0.item <= clock + feedLead } ?? false)
    }

    private func beginResync(flushing: Bool, floor: UInt64) {
        feedState.restartFloor = floor
        if flushing {
            decoder.flush()
            deliverLock.withLock {
                lock.withLock { shared.generation &+= 1; shared.coverage = .pending }
                sink.flushOutput(removingDisplayedImage: false)
            }
        }
        lock.withLock { shared.resyncCount += 1; shared.fedItems.removeAll() }
        feedState.state = .needsRestart; feedState.nextSeq = nil; feedState.lastFedItem = nil
        feedState.lastLookupNewest = nil; feedState.lastLookupClock = nil
    }

    private func tryRestart(clock: Double) {
        let newest = history.newestSeq
        if feedState.state == .uncovered, newest == feedState.lastLookupNewest,
           let last = feedState.lastLookupClock, abs(clock - last) < 0.25 { return }
        feedState.lastLookupNewest = newest; feedState.lastLookupClock = clock
        let point = history.restartPoint(atOrBefore: clock, notBefore: feedState.restartFloor)
            ?? history.restartPoint(atOrBefore: clock + 0.5, notBefore: feedState.restartFloor).flatMap { $0.item - clock <= 0.5 ? $0 : nil }
        guard let point else {
            guard newest != nil else { feedState.state = .needsRestart; return }
            feedState.state = .uncovered
            lock.withLock { shared.coverage = .uncovered }
            if !feedState.uncoveredLogged {
                feedState.uncoveredLogged = true
                EngineLog.emitLazy(
                    "[DualLayerOutputRoute] no held keyframe for \(String(format: "%.2f", clock))s "
                    + "(history \(history.coveredSeconds.map { "\(Int($0.lowerBound))-\(Int($0.upperBound))s" } ?? "empty")); "
                    + "base layer only until the playhead reaches packets the history holds", category: .swPlayback)
            }
            return
        }
        feedState.uncoveredLogged = false; feedState.state = .following
        feedState.nextSeq = point.seq; feedState.lastFedItem = nil
        lock.withLock { shared.coverage = .covered }
    }

    private func feedPackets(clock: Double) -> Bool {
        guard var seq = feedState.nextSeq else { return false }
        var fedAny = false
        for _ in 0..<64 {
            guard let entry = history.entry(seq: seq), entry.item <= clock + feedLead else { break }
            if let last = feedState.lastFedItem, abs(entry.item - last) > Self.jumpSeconds {
                beginResync(flushing: true, floor: entry.seq); return fedAny
            }
            guard let data = history.read(entry) else { beginResync(flushing: true, floor: 0); return fedAny }
            feed(entry: entry, data: data)
            fedAny = true; seq += 1; feedState.nextSeq = seq; feedState.lastFedItem = entry.item
        }
        return fedAny
    }

    private func feed(entry: VideoPacketHistory.Entry, data: Data) {
        guard let packet = trackedPacketAlloc() else { return }
        var owned: UnsafeMutablePointer<AVPacket>? = packet
        defer { trackedPacketFree(&owned) }
        guard av_new_packet(packet, Int32(data.count)) >= 0, let target = packet.pointee.data else { return }
        _ = data.withUnsafeBytes { memcpy(target, $0.baseAddress!, data.count) }
        packet.pointee.pts = Int64((entry.item * 90000).rounded())
        packet.pointee.dts = Int64((entry.decode * 90000).rounded())
        packet.pointee.flags = entry.isKeyframe ? AV_PKT_FLAG_KEY : 0
        decoder.decode(packet: packet, epoch: nil)
        lock.withLock {
            shared.fedCount += 1; shared.fedItems.append(entry.item)
            if shared.fedItems.count > 160 { shared.fedItems.removeFirst(shared.fedItems.count - 160) }
        }
    }

    // MARK: - Pull (base layer)

    func pullTick() {
        let (isStopped, seq, source, gen, currentCoverage) = lock.withLock {
            (shared.stopped, shared.pullWakeSeq, shared.frameSource, shared.generation, shared.coverage)
        }
        guard !isStopped, let sample = readClock(), let source else { return }
        if gen != pullState.generation { pullState = PullCursor(generation: gen) }
        let clock = sample.seconds, limit = clock + Self.pullAheadSeconds
        var exit: PullExit = .batchCap
        for _ in 0..<8 {
            let probe = max(pullState.cursor.map { $0 + frameInterval * 1.2 } ?? clock, clock)
            if probe > limit { exit = .windowFull(probe); break }
            let time = CMTime(seconds: probe, preferredTimescale: 90000)
            let composes: Bool = lock.withLock { shared.fedItems.contains { abs($0 - probe) <= frameInterval * 0.7 } }
            if composes {
                pullState.waitingSince = nil; pullState.degraded = false
            } else if currentCoverage != .uncovered && !pullState.degraded {
                let since = pullState.waitingSince ?? clock
                pullState.waitingSince = since
                if clock - since <= Self.lateFrameSeconds { exit = .waitingForFeed; break }
                pullState.degraded = true
            }
            guard source.hasNewFrame(at: time) else { exit = .waitingForFrame; break }
            let epoch = decoder.feedEpoch
            guard let (buffer, display) = source.copyFrame(at: time) else { exit = .waitingForFrame; break }
            let seconds = display.seconds
            if let cursor = pullState.cursor, seconds <= cursor { continue }
            if seconds < clock - 0.75 || seconds > clock + 1.5 {
                lock.withLock { shared.staleDropped += 1 }; continue
            }
            pullState.cursor = seconds
            if composes {
                lock.withLock { shared.pulledCount += 1; shared.composedSubmitted += 1 }
                decoder.submitBaseLayerFrame(buffer, pts: display, hdr10Data: nil, epoch: epoch)
            } else {
                deliverBaseLayer(buffer, display: display, generation: gen)
            }
        }
        lock.withLock {
            if case .waitingForFeed = exit { shared.pullWaitingForFeed = true } else { shared.pullWaitingForFeed = false }
            if sample.rate > 0 { shared.lastActivity = ProcessInfo.processInfo.systemUptime }
        }
        scheduleNext(feed: false, after: pullDelay(exit: exit, rate: sample.rate, limit: limit), ifSeq: seq)
    }

    private func pullDelay(exit: PullExit, rate: Double, limit: Double) -> TimeInterval? {
        if rate > 0 {
            switch exit {
            case .batchCap: return 0.004
            case .windowFull(let nextProbe): return min(max((nextProbe - limit) / rate, 0.008), frameInterval)
            case .waitingForFeed, .waitingForFrame: return min(max(frameInterval * 0.5, 0.010), 0.025)
            }
        }
        switch exit {
        case .windowFull: return nil
        case .batchCap: return 0.008
        case .waitingForFeed, .waitingForFrame: return wantsPausedSettle() ? max(frameInterval, 0.04) : nil
        }
    }

    private func deliverBaseLayer(_ buffer: CVPixelBuffer, display: CMTime, generation gen: UInt64) {
        deliverLock.withLock {
            let current = lock.withLock { () -> Bool in
                let ok = shared.generation == gen && !shared.stopped
                if ok { shared.pulledCount += 1; shared.fallbackCount += 1 }
                return ok
            }
            if current { sink.enqueue(pixelBuffer: buffer, pts: display, hdr10PlusData: nil) }
        }
    }
}
#endif
