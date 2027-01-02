import Foundation
import Accelerate
import AudioToolbox
import AVFoundation
import os

// MARK: - AtmosDecoderPrimer

/// Registers the system's Atmos decoders in this process once by holding a silent Atmos `AVPlayer`
/// for `holdSeconds`, notifying observers as soon as its `AVPlayerItem` settles or the window ends.
@MainActor
final class AtmosDecoderPrimer {
    static let shared = AtmosDecoderPrimer()
    nonisolated static let holdSeconds: Double = 1
    nonisolated static let registrationWindowSeconds: Double = 0.35

    enum PrimerStatus: Sendable, Equatable {
        case idle, priming(startedUptimeNs: UInt64), itemSettled(ready: Bool, startedUptimeNs: UInt64), finished
    }

    private struct SharedState { var status: PrimerStatus = .idle, observers: [UUID: @Sendable () -> Void] = [:] }
    private nonisolated static let sharedState = OSAllocatedUnfairLock(initialState: SharedState())

    private var player: AVPlayer?, statusObservation: NSKeyValueObservation?, started: ContinuousClock.Instant?, finished = false

    nonisolated static var isRegistered: Bool { sharedState.withLock { $0.status == .finished } }
    nonisolated static var isSettled: Bool {
        switch currentStatus() {
        case .itemSettled, .finished: true
        case .idle, .priming: false
        }
    }
    nonisolated static func currentStatus() -> PrimerStatus { sharedState.withLock { $0.status } }
    nonisolated static func observe(_ handler: @escaping @Sendable () -> Void) -> (id: UUID, status: PrimerStatus) {
        let id = UUID()
        let status: PrimerStatus = sharedState.withLock { s in
            if s.status != .finished { s.observers[id] = handler }
            return s.status
        }
        return (id, status)
    }
    nonisolated static func removeObserver(_ id: UUID) { _ = sharedState.withLock { $0.observers.removeValue(forKey: id) } }

    private nonisolated static func transition(to next: PrimerStatus, notify: Bool = true) {
        let cbs: [@Sendable () -> Void] = sharedState.withLock { s in
            if s.status == .finished || s.status == next { return [] }
            s.status = next; let list = notify ? Array(s.observers.values) : []
            if next == .finished { s.observers.removeAll() }
            return list
        }
        for cb in cbs { cb() }
    }

    func begin() {
        guard started == nil, !finished else { return }
        started = ContinuousClock().now
        let startNs = DispatchTime.now().uptimeNanoseconds
        Self.transition(to: .priming(startedUptimeNs: startNs), notify: false)
        let item = AVPlayerItem(url: AtmosOutputActivator.silentAtmosStream)
        statusObservation = item.observe(\.status, options: [.initial]) { item, _ in
            if item.status == .readyToPlay { Self.transition(to: .itemSettled(ready: true, startedUptimeNs: startNs)) }
            else if item.status == .failed { Self.transition(to: .itemSettled(ready: false, startedUptimeNs: startNs)) }
        }
        player = AVPlayer(playerItem: item)
        EngineLog.emitLazy("[AtmosPrimer] creating the registration player", category: .swPlayback)
    }

    func ensurePrimed() async {
        guard !finished else { return }
        begin()
        if let started {
            let remaining = Duration.seconds(Self.holdSeconds) - (ContinuousClock().now - started)
            if remaining > .zero { do { try await Task.sleep(for: remaining) } catch { return } }
        }
        if !finished {
            finished = true; statusObservation?.invalidate(); statusObservation = nil; player = nil
            Self.transition(to: .finished)
            EngineLog.emitLazy("[AtmosPrimer] Atmos decoder registration window over", category: .swPlayback)
        }
    }
}

// MARK: - EAC3JOCObjectsProbe

/// Event-driven E-AC-3 JOC object-audio probe: opens `ec+3` first (lazily opening `ec-3` core only
/// when objects peak at 0), coalesces retries onto `AtmosDecoderPrimer` lifecycle (eliminating the
/// 1,388-retry `'fmt?'` hot spin), and wakes `servedInit` immediately once `ec+3` open is exhausted.
final class EAC3JOCObjectsProbe: @unchecked Sendable {
    enum Decision: Equatable, Sendable { case pending, objectsAudible, objectsSilent, undecided(String) }

    struct Verdict: Equatable {
        static let audibleFloor: Float = 0.001, requiredAudibleFrames = 48, frameBudget = 625
        private(set) var decision: Decision = .pending, framesSeen = 0, audibleCoreFrames = 0

        mutating func note(corePeak: Float, objectsPeak: Float) {
            guard decision == .pending else { return }
            framesSeen += 1
            if objectsPeak != 0 { decision = .objectsAudible; return }
            if corePeak >= Self.audibleFloor { audibleCoreFrames += 1 }
            if audibleCoreFrames >= Self.requiredAudibleFrames { decision = .objectsSilent }
            else if framesSeen >= Self.frameBudget { decision = .undecided("core audible in \(audibleCoreFrames) of \(framesSeen) frames") }
        }
        mutating func giveUp(_ reason: String) { if decision == .pending { decision = .undecided(reason) } }
    }

    static let initWaitSeconds: Double = 1.5, initWaitSecondsWithoutDecoder: Double = 0.3, decodeErrorBudget = 8
    private static let decoderMissingLock = OSAllocatedUnfairLock(initialState: false)
    static var decoderMissing: Bool { get { decoderMissingLock.withLock { $0 } } set { decoderMissingLock.withLock { $0 = newValue } } }

    private enum OpenState { case untried, waitingForPrimer, open, exhausted }

    private let queue = DispatchQueue(label: "aether.joc-objects-probe", qos: .userInitiated), condition = NSCondition()
    private var verdict = Verdict(), servedForm: Decision?, openExhausted = false, loggedLateVerdict = false
    private var backlog: [[UInt8]] = [], decoders: Decoders?, openState: OpenState = .untried, primerWaitCompleted = false
    private var primerObserverID: UUID?, retryWorkItem: DispatchWorkItem?, openFailures = 0, lastOpenError: OSStatus = noErr, decodeErrors = 0

    var decision: Decision { condition.withLock { verdict.decision } }
    var onServesCoreOnly: (@Sendable () -> Void)?
    var servesCoreOnly: Bool { condition.withLock { servedForm == .objectsSilent } }

    init() { Task { @MainActor in await AtmosDecoderPrimer.shared.ensurePrimed() } }
    deinit { if let id = primerObserverID { AtmosDecoderPrimer.removeObserver(id) }; retryWorkItem?.cancel() }

    func feed(_ frame: [UInt8]) {
        guard isPending else { return }
        queue.async { [self] in
            guard isPending else { release(); return }
            if backlog.count < Verdict.frameBudget { backlog.append(frame) }
            drain()
        }
    }

    func servedInit(_ data: Data) -> Data { resolveServedForm() == .objectsSilent ? (EAC3SampleEntry.removingJOCExtension(from: data) ?? data) : data }
    private var isPending: Bool { condition.withLock { verdict.decision == .pending } }
    private func resolveServedForm() -> Decision {
        if let served = condition.withLock({ servedForm }) { return served }
        let decided = awaitDecision(timeout: Self.decoderMissing ? Self.initWaitSecondsWithoutDecoder : Self.initWaitSeconds)
        condition.lock()
        if let servedForm { condition.unlock(); return servedForm }
        let form: Decision = decided == .pending ? .undecided("still pending") : decided
        servedForm = form; let seen = verdict.framesSeen, audible = verdict.audibleCoreFrames
        condition.unlock()
        if decided == .pending {
            queue.async { [self] in
                guard decoders == nil else { return }
                if openFailures > 0, AtmosDecoderPrimer.isSettled { Self.decoderMissing = true }
                finish { $0.giveUp("no ec+3 decoder by the time the init went out") }; release()
            }
        }
        if form == .objectsSilent { onServesCoreOnly?() }
        EngineLog.emitLazy("[JOCProbe] servedInit form=\(form) seen=\(seen) audibleCore=\(audible)", category: .session)
        return form
    }

    func awaitDecision(timeout: Double) -> Decision {
        let deadline = Date().addingTimeInterval(timeout)
        queue.async { [self] in drain() }
        condition.lock(); defer { condition.unlock() }
        while verdict.decision == .pending && !openExhausted && Date() < deadline { _ = condition.wait(until: deadline) }
        return verdict.decision
    }

    func nudgeForTesting() {
        queue.async { [self] in
            if openState == .exhausted { openState = .untried; primerWaitCompleted = false; condition.withLock { openExhausted = false } }
            drain()
        }
    }
    func noteForTesting(corePeak: Float, objectsPeak: Float) { finish { $0.note(corePeak: corePeak, objectsPeak: objectsPeak) } }
    private func clearRetryHooks() {
        retryWorkItem?.cancel(); retryWorkItem = nil
        if let id = primerObserverID { AtmosDecoderPrimer.removeObserver(id); primerObserverID = nil }
    }
    private func release() { decoders = nil; backlog.removeAll(); clearRetryHooks() }
    private func markOpenExhausted(latchMissing: Bool = true) {
        openState = .exhausted; if latchMissing { Self.decoderMissing = true }; clearRetryHooks()
        condition.lock(); openExhausted = true; condition.broadcast(); condition.unlock()
    }

    private func scheduleRetry(after delay: Double, finalAttempt: Bool) {
        openState = .waitingForPrimer; retryWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.retryWorkItem = nil
            guard self.isPending, self.decoders == nil else { return }
            if finalAttempt { self.primerWaitCompleted = true }
            self.openState = .untried; self.drain()
        }
        retryWorkItem = item; queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func observePrimerStatus() -> AtmosDecoderPrimer.PrimerStatus {
        if primerObserverID != nil { return AtmosDecoderPrimer.currentStatus() }
        let (id, status) = AtmosDecoderPrimer.observe { [weak self] in
            self?.queue.async { [weak self] in
                guard let self, self.isPending, self.decoders == nil, self.openState == .waitingForPrimer else { return }
                self.openState = .untried; self.drain()
            }
        }
        if status != .finished { primerObserverID = id }
        return status
    }

    private func drain() {
        guard isPending else { release(); return }
        guard !backlog.isEmpty else { return }
        if decoders == nil {
            guard openState == .untried else { return }
            do { decoders = try Decoders(); openState = .open; Self.decoderMissing = false; clearRetryHooks() }
            catch let error as Decoders.OpenError { openFailures += 1; lastOpenError = error.status; handleOpenFailure(); return }
            catch { markOpenExhausted(); return }
        }
        guard let decoders else { return }
        let frames = backlog; backlog.removeAll()
        for frame in frames {
            guard let peaks = decoders.decode(frame) else {
                decodeErrors += 1
                if decodeErrors >= Self.decodeErrorBudget { finish { $0.giveUp("\(decodeErrors) frames failed to decode") }; break }
                continue
            }
            var done = false
            finish { v in v.note(corePeak: peaks.core, objectsPeak: peaks.objects); done = v.decision != .pending }
            if done { break }
        }
        if !isPending { release() }
    }

    private func handleOpenFailure() {
        switch observePrimerStatus() {
        case .finished, .itemSettled(ready: false, _):
            markOpenExhausted(latchMissing: true)
        case .itemSettled(ready: true, let startedNs):
            let remaining = AtmosDecoderPrimer.registrationWindowSeconds - Double(DispatchTime.now().uptimeNanoseconds &- startedNs) / 1e9
            if primerWaitCompleted || remaining <= 0.01 { markOpenExhausted(latchMissing: true) }
            else if remaining > 0.12 && openFailures <= 2 { scheduleRetry(after: 0.10, finalAttempt: false) }
            else { scheduleRetry(after: remaining, finalAttempt: true) }
        case .priming(let startedNs):
            let remaining = AtmosDecoderPrimer.holdSeconds - Double(DispatchTime.now().uptimeNanoseconds &- startedNs) / 1e9
            if remaining <= 0.05 { markOpenExhausted(latchMissing: false) }
            else { scheduleRetry(after: min(0.25, remaining), finalAttempt: false) }
        case .idle:
            scheduleRetry(after: 0.15, finalAttempt: false)
        }
    }

    private func finish(_ update: (inout Verdict) -> Void) {
        condition.lock(); update(&verdict)
        let late = servedForm != nil && servedForm != .objectsSilent && verdict.decision == .objectsSilent && !loggedLateVerdict
        if late { loggedLateVerdict = true }
        condition.broadcast(); condition.unlock()
        if late { EngineLog.emitLazy("[JOCProbe] WARNING: JOC objects decode silent after init went out with JOC extension", category: .session) }
    }

    private final class Decoders {
        struct OpenError: Error { let status: OSStatus }
        static let objectFormatID = AudioFormatID(0x6563_2B33)
        /// 7.1: a stereo decode can leave out the centre, and 5.1 still loses some objects.
        static let outputChannels = 8

        private let objects: AudioConverterRef, input = AudioConverterPacketInput()
        private var core: AudioConverterRef?, output = [Float](repeating: 0, count: 4096 * outputChannels)

        init() throws { objects = try Self.make(formatID: Self.objectFormatID, channels: 16) }
        deinit { if let core { AudioConverterDispose(core) }; AudioConverterDispose(objects) }

        func decode(_ frame: [UInt8]) -> (core: Float, objects: Float)? {
            guard let o = peak(objects, frame) else { return nil }
            if o != 0 { return (0, o) }
            let coreConv: AudioConverterRef
            if let existing = core { coreConv = existing } else {
                guard let opened = try? Self.make(formatID: kAudioFormatEnhancedAC3, channels: 6) else { return nil }
                core = opened; coreConv = opened
            }
            return peak(coreConv, frame).map { ($0, o) }
        }

        private static func make(formatID: AudioFormatID, channels: UInt32) throws -> AudioConverterRef {
            var inDesc = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: formatID, mFormatFlags: 0, mBytesPerPacket: 0,
                                                     mFramesPerPacket: 1536, mBytesPerFrame: 0, mChannelsPerFrame: channels, mBitsPerChannel: 0, mReserved: 0)
            var outDesc = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
                                                      mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                                      mBytesPerPacket: UInt32(4 * outputChannels), mFramesPerPacket: 1, mBytesPerFrame: UInt32(4 * outputChannels),
                                                      mChannelsPerFrame: UInt32(outputChannels), mBitsPerChannel: 32, mReserved: 0)
            var made: AudioConverterRef?
            let status = AudioConverterNew(&inDesc, &outDesc, &made)
            guard status == noErr, let made else { throw OpenError(status: status) }
            var layout = AudioChannelLayout(); layout.mChannelLayoutTag = kAudioChannelLayoutTag_MPEG_7_1_C
            let layoutStatus = AudioConverterSetProperty(made, kAudioConverterOutputChannelLayout, UInt32(MemoryLayout<AudioChannelLayout>.size), &layout)
            guard layoutStatus == noErr else { AudioConverterDispose(made); throw OpenError(status: layoutStatus) }
            return made
        }

        private func peak(_ converter: AudioConverterRef, _ frame: [UInt8]) -> Float? {
            var peak: Float = 0, failed = false
            frame.withUnsafeBytes { raw in
                input.arm(bytes: UnsafeMutableRawPointer(mutating: raw.baseAddress), count: raw.count)
                defer { input.bytes = nil }
                while true {
                    var frames = UInt32(output.count / Self.outputChannels)
                    let status: OSStatus = output.withUnsafeMutableBytes { out in
                        var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: UInt32(Self.outputChannels), mDataByteSize: UInt32(out.count), mData: out.baseAddress))
                        return AudioConverterFillComplexBuffer(converter, AudioConverterPacketInput.supplyInput, Unmanaged.passUnretained(input).toOpaque(), &frames, &list, nil)
                    }
                    if frames > 0 { var bp: Float = 0; vDSP_maxmgv(output, 1, &bp, vDSP_Length(Int(frames) * Self.outputChannels)); if bp > peak { peak = bp } }
                    if status == AudioConverterPacketInput.needMoreInput || (status == noErr && frames == 0) { break }
                    if status != noErr { failed = true; break }
                    if input.consumed && frames < UInt32(output.count / Self.outputChannels) { break }
                }
            }
            return failed ? nil : peak
        }
    }
}

enum EAC3SampleEntry {
    static func removingJOCExtension(from data: Data) -> Data? {
        var bytes = [UInt8](data)
        guard !AudioISOBox.topLevelTypes(bytes).contains("mdat"), let hit = AudioISOBox.findDEC3(bytes),
              let keep = bytesBeforeExtension(Array(bytes[(hit.offset + 8)..<(hit.offset + hit.size)])) else { return nil }
        let cut = hit.size - 8 - keep; guard cut > 0 else { return nil }
        bytes.removeSubrange((hit.offset + 8 + keep)..<(hit.offset + hit.size))
        for offset in hit.ancestors + [hit.offset] { AudioISOBox.writeU32(&bytes, offset, AudioISOBox.readU32(bytes, offset) - UInt32(cut)) }
        return Data(bytes)
    }

    static func bytesBeforeExtension(_ payload: [UInt8]) -> Int? {
        guard payload.count >= 2 else { return nil }
        var offset = 2
        for _ in 0..<(Int(payload[1] & 0x07) + 1) {
            guard payload.count >= offset + 3 else { return nil }
            offset += ((payload[offset + 2] >> 1) & 0x0F) > 0 ? 4 : 3
        }
        return payload.count > offset && payload[offset] & 0x01 == 1 ? offset : nil
    }
}
