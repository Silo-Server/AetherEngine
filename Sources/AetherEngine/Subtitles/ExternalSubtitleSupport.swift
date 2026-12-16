import Foundation
import os

// MARK: - External Subtitle Fill Queue

/// AE#984: serializes whole-file decodes of load-declared sidecars into their native stores.
final class ExternalSubtitleFillQueue: @unchecked Sendable {
    typealias Job = AetherEngine.ExternalSubtitleFillJob
    typealias Completion = @Sendable (AetherEngine.ExternalSubtitleFillOutcome) async -> Void

    private struct State: Sendable {
        var allJobs: [Job] = [], queued: [Job] = [], running: (job: Job, task: Task<Void, Never>, id: UInt64)?
        var nextRunID: UInt64 = 0, pickedStore: NativeSubtitleCueStore?, holdsUnpicked = false, cancelled = true, onFilled: Completion?
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func start(_ jobs: [Job], holdingUnpicked: Bool, onFilled: Completion? = nil) {
        let refilled = Set(jobs.flatMap(\.targets).map { ObjectIdentifier($0.store) })
        cancel(keepingPending: refilled)
        guard !jobs.isEmpty else { return }
        jobs.forEach { $0.markPending() }
        for target in jobs.flatMap(\.targets) {
            target.store.onRequestWhilePending = { [weak self, weak store = target.store] in
                if let self, let store { self.prioritizeRequested(store) }
            }
        }
        lock.withLock {
            $0.cancelled = false; $0.onFilled = onFilled; $0.allJobs = jobs; $0.queued = jobs
            $0.pickedStore = nil; $0.holdsUnpicked = holdingUnpicked
        }
        runNext()
    }

    func cancel() { cancel(keepingPending: []) }

    private func cancel(keepingPending kept: Set<ObjectIdentifier>) {
        let (wasRunning, stranded, task) = lock.withLock { s -> (Bool, [Job], Task<Void, Never>?) in
            let was = !s.cancelled, jobs = s.allJobs, t = s.running?.task
            s.cancelled = true; s.onFilled = nil; s.allJobs = []; s.queued = []; s.running = nil
            return (was, jobs, t)
        }
        task?.cancel()
        guard wasRunning else { return }
        for target in stranded.flatMap(\.targets) where !kept.contains(ObjectIdentifier(target.store)) { target.store.markExternalFillFailed() }
    }

    func prioritize(_ store: NativeSubtitleCueStore) {
        let preempted = lock.withLock { s -> Task<Void, Never>? in
            guard !s.cancelled else { return nil }
            s.pickedStore = store
            if let index = s.queued.firstIndex(where: { Self.job($0, serves: store) }) {
                s.queued.insert(s.queued.remove(at: index), at: 0)
            } else if store.externalFillState == .failed,
                      s.running.map({ !Self.job($0.job, serves: store) }) ?? true,
                      let retry = Self.retryJob(for: store, in: s.allJobs) {
                retry.markPending(); s.queued.insert(retry, at: 0)
                EngineLog.emitLazy("[AetherEngine] AE#984: a sidecar was picked after its fill failed; fetching it once more", category: .engine)
            }
            if let current = s.running, !Self.job(current.job, serves: store),
               s.queued.first.map({ Self.job($0, serves: store) }) == true {
                let rest = current.job.targets.filter { !$0.store.isFinished }
                if !rest.isEmpty { s.queued.insert(Self.restrict(current.job, to: rest), at: 1) }
                s.running = nil; return current.task
            }
            return nil
        }
        preempted?.cancel(); runNext()
    }

    private func prioritizeRequested(_ store: NativeSubtitleCueStore) {
        let hostPickPending = lock.withLock { $0.pickedStore.map { $0 !== store && !$0.isFinished && $0.externalFillState == .pending } ?? false }
        if !hostPickPending { prioritize(store) }
    }

    func releaseHeld() {
        if lock.withLock({ let w = $0.holdsUnpicked; $0.holdsUnpicked = false; return w }) { runNext() }
    }

    func awaitIdle() async { while let task = lock.withLock({ $0.running?.task }) { await task.value } }

    private static func job(_ job: Job, serves store: NativeSubtitleCueStore) -> Bool { job.targets.contains { $0.store === store } }

    private static func retryJob(for store: NativeSubtitleCueStore, in allJobs: [Job]) -> Job? {
        guard let owner = allJobs.first(where: { job($0, serves: store) }) else { return nil }
        let failed = owner.targets.filter { $0.store.externalFillState == .failed }
        return failed.isEmpty ? nil : restrict(owner, to: failed)
    }

    private static func restrict(_ owner: Job, to targets: [Job.Target]) -> Job {
        Job(url: owner.url, headers: owner.headers, httpRequestAuthorization: owner.httpRequestAuthorization,
            targets: targets, preserveASSMarkup: owner.preserveASSMarkup, sequentialSource: owner.sequentialSource, formatHint: owner.formatHint)
    }

    private func runNext() {
        lock.withLock { s in
            guard !s.cancelled, s.running == nil else { return }
            s.queued.removeAll { $0.targets.allSatisfy { $0.store.isFinished } }
            let index = s.pickedStore.flatMap { store in s.queued.firstIndex { Self.job($0, serves: store) } }
                ?? (s.holdsUnpicked || s.queued.isEmpty ? nil : 0)
            guard let index else { return }
            let job = s.queued.remove(at: index); s.nextRunID &+= 1; let id = s.nextRunID, onFilled = s.onFilled
            let task = BlockingWork.detached(priority: .utility) { [weak self] in
                await AetherEngine.runExternalSubtitleFill(job: job, onFilled: onFilled); self?.ended(id: id)
            }
            s.running = (job, task, id)
        }
    }

    private func ended(id: UInt64) { lock.withLock { if $0.running?.id == id { $0.running = nil } }; runNext() }
}

// MARK: - Opt-in Prepared External Subtitle

public struct ExternalSubtitlePreparationPolicy: Sendable, Equatable {
    public var maximumFileBytes: Int
    public var maximumCueCount: Int
    public var maximumCueBytes: Int
    public var maximumTextBytes: Int

    public init(maximumFileBytes: Int = 4 * 1024 * 1024, maximumCueCount: Int = 50_000,
                maximumCueBytes: Int = 8192, maximumTextBytes: Int = 8 * 1024 * 1024) {
        self.maximumFileBytes = maximumFileBytes; self.maximumCueCount = maximumCueCount
        self.maximumCueBytes = maximumCueBytes; self.maximumTextBytes = maximumTextBytes
    }

    func validateFile(_ url: URL) throws {
        guard url.isFileURL else { throw ExternalSubtitlePreparationError.unsupportedFormat }
        guard maximumFileBytes > 0, maximumCueCount > 0, maximumCueBytes > 0, maximumTextBytes > 0 else {
            throw ExternalSubtitlePreparationError.resourceLimit
        }
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size > 0, size <= maximumFileBytes else { throw ExternalSubtitlePreparationError.resourceLimit }
    }
}

public enum ExternalSubtitlePreparationError: Error, Sendable, Equatable {
    case unsupportedFormat, empty, resourceLimit, decodeFailed, cancelled, stale
}

@MainActor
public final class PreparedExternalSubtitle {
    fileprivate weak var owner: AetherEngine?
    fileprivate let generation: UInt64, intent: UInt64, track: ExternalSubtitleTrack, policy: ExternalSubtitlePreparationPolicy
    fileprivate var registeredID: Int?, result: SidecarDecodeResult?
    public let cueCount: Int

    fileprivate init(owner: AetherEngine, generation: UInt64, track: ExternalSubtitleTrack,
                     result: SidecarDecodeResult, policy: ExternalSubtitlePreparationPolicy) {
        self.owner = owner; self.generation = generation; intent = owner.externalSubtitleIntentGeneration
        self.track = track; self.policy = policy; self.result = result; cueCount = result.cues.count
    }

    public func discard() { result = nil }
}

extension AetherEngine {
    private var isPreparableSessionState: Bool { state == .playing || state == .paused || state == .seeking }

    public func prepareExternalSubtitle(_ track: ExternalSubtitleTrack,
                                        policy: ExternalSubtitlePreparationPolicy = .init()) async throws -> PreparedExternalSubtitle {
        let generation = loadGeneration, intent = externalSubtitleIntentGeneration
        guard isPreparableSessionState else { throw ExternalSubtitlePreparationError.stale }
        guard track.url.isFileURL, track.sourceStreamIndex == nil,
              ["srt", "vtt", "ass", "ssa"].contains(track.url.pathExtension.lowercased()) else {
            throw ExternalSubtitlePreparationError.unsupportedFormat
        }
        do {
            try Task.checkCancellation()
            let decoded = try await SubtitleDecoder.decodeFile(
                url: track.url, httpHeaders: [:], preserveASSMarkup: loadedOptions.preserveASSMarkup,
                preparationPolicy: policy, language: track.language)
            try Task.checkCancellation()
            guard generation == loadGeneration, intent == externalSubtitleIntentGeneration, isPreparableSessionState else {
                throw ExternalSubtitlePreparationError.stale
            }
            guard !decoded.cues.isEmpty else { throw ExternalSubtitlePreparationError.empty }
            return PreparedExternalSubtitle(owner: self, generation: generation, track: track, result: decoded, policy: policy)
        } catch let error as ExternalSubtitlePreparationError { throw error }
        catch is CancellationError { throw ExternalSubtitlePreparationError.cancelled }
        catch SubtitleDecoderError.unsupportedTextCodec { throw ExternalSubtitlePreparationError.unsupportedFormat }
        catch SubtitleDecoderError.textLimitExceeded { throw ExternalSubtitlePreparationError.resourceLimit }
        catch { throw ExternalSubtitlePreparationError.decodeFailed }
    }

    public func prepareExternalSubtitle(id: Int, policy: ExternalSubtitlePreparationPolicy? = nil) async throws -> PreparedExternalSubtitle {
        guard let track = externalSubtitleRegistry[id] else { throw ExternalSubtitlePreparationError.stale }
        let prepared = try await prepareExternalSubtitle(track, policy: policy ?? track.preparationPolicy ?? .init())
        guard externalSubtitleRegistry[id] == track else { throw ExternalSubtitlePreparationError.stale }
        prepared.registeredID = id; return prepared
    }

    @discardableResult
    public func commitExternalSubtitle(_ prepared: PreparedExternalSubtitle, secondary: Bool = false) throws -> TrackInfo {
        guard !Task.isCancelled else { throw ExternalSubtitlePreparationError.cancelled }
        guard prepared.owner === self, prepared.generation == loadGeneration,
              prepared.intent == externalSubtitleIntentGeneration, isPreparableSessionState,
              let decoded = prepared.result else { throw ExternalSubtitlePreparationError.stale }
        let existingID = prepared.registeredID
        if let existingID, externalSubtitleRegistry[existingID] != prepared.track { throw ExternalSubtitlePreparationError.stale }
        prepared.result = nil; hostExplicitSubtitleAction = true; externalSubtitleIntentGeneration &+= 1
        var admitted = prepared.track; admitted.preparationPolicy = prepared.policy
        let info: TrackInfo
        if let existingID, let existing = subtitleTracks.first(where: { $0.id == existingID }) {
            info = existing; externalSubtitleRegistry[existingID] = admitted
        } else { info = registerExternalSubtitleTrack(admitted) }
        if secondary {
            clearSecondarySubtitleContent()
            loadedSecondarySidecarURL = prepared.track.url; isSecondarySubtitleActive = true
            secondarySubtitleCues = Self.styledSecondarySidecarCues(from: decoded)
            secondarySidecarASSHeader = nil; isLoadingSecondarySubtitles = false
            setSecondarySubtitleIdentity(external: info.id)
        } else {
            cancelSubtitleOCRWorker(); cancelSidecarTask()
            clearSubtitleDrainTarget(channel: .primary, reason: .sidecarSelected)
            activeEmbeddedSubtitleStreamIndex = -1; pgsStaleArrivalGates[.primary]?.reset()
            liveSubtitleFetchTask?.cancel(); liveSubtitleFetchTask = nil
            activeSubtitleTrackIndex = info.id; loadedSidecarURL = prepared.track.url
            isSubtitleActive = true; subtitleCues = decoded.cues
            sidecarASSHeader = decoded.assHeader; isLoadingSubtitles = false
        }
        EngineLog.emitLazy("[AetherEngine] overlay fed by prepared sidecar: id=\(info.id) channel=\(secondary ? "secondary" : "primary") (\(decoded.cues.count) cues)", category: .engine)
        if !secondary && nativeSubtitleRenderingRequested { setNativeSubtitleRendering(true) }
        return info
    }
}
