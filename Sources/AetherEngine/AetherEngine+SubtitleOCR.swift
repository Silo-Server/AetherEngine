import AVFoundation
import CoreGraphics
import Foundation

// Phase D + AE#1114: native-rendition bitmap OCR worker and overlay bitmap text recognition.
extension AetherEngine {
    func startSubtitleOCRWorker(ordinal: Int, streamIndex: Int32) {
        cancelSubtitleOCRWorker()
        guard let store = nativeStore(atOrdinal: ordinal) else { return }
        subtitleOCRArmedOrdinal = ordinal; subtitleOCRArmedStore = store; store.fillStarted()
        let language = ordinal < nativeSubtitleTrackTable.count ? nativeSubtitleTrackTable[ordinal].language : nil
        let session = nativeVideoSession
        EngineLog.emitLazy("[SubtitleOCR] worker armed: ordinal=\(ordinal) stream=\(streamIndex)", category: .engine)
        subtitleOCRWorkerTask = BlockingWork.detached(priority: .utility) { [weak self, weak session] in
            while !Task.isCancelled {
                guard self != nil else { return }
                let planned = await MainActor.run { [weak self] () -> SubtitleOCRTickPlan? in
                    guard !Task.isCancelled, let self else { return nil }; return self.subtitleOCRPlanTick(ordinal: ordinal, streamIndex: streamIndex)
                }
                let decoded = planned?.decodeHandoff.decode().first ?? []
                let batch = await MainActor.run { [weak self] () -> [SubtitleCue] in
                    guard !Task.isCancelled, let self, let planned else { return [] }
                    let batch = self.subtitleOCRFinishTick(planned, events: decoded); self.subtitleOCRBatchInFlight = !batch.isEmpty; return batch
                }
                if !batch.isEmpty {
                    await SubtitleImageOCR.appendRecognized(cues: batch, language: language, to: store)
                    session?.notifySubtitleUpdate()
                    await MainActor.run { [weak self] in if !Task.isCancelled { self?.subtitleOCRBatchInFlight = false } }
                }
                try? await Task.sleep(nanoseconds: AetherEngine.subtitleDrainTickNanoseconds)
            }
        }
    }

    func cancelSubtitleOCRWorker() {
        if subtitleOCRBatchInFlight, let ordinal = subtitleOCRArmedOrdinal {
            subtitleOCRCursors.removeValue(forKey: ordinal); subtitleOCRPendingStates.removeValue(forKey: ordinal)
        }
        subtitleOCRBatchInFlight = false; subtitleOCRArmedStore?.fillEnded()
        subtitleOCRArmedStore = nil; subtitleOCRArmedOrdinal = nil
        subtitleOCRWorkerTask?.cancel(); subtitleOCRWorkerTask = nil
        subtitleOCRSidecarFillTask?.cancel(); subtitleOCRSidecarFillTask = nil
        subtitleOCRDecoder = nil; subtitleOCRLastTickUptime = nil
    }

    func syncSubtitleOCRWithNativeSelection(ordinal: Int?) {
        let wanted = ordinal.flatMap { o -> (ordinal: Int, stream: Int32)? in
            guard o < nativeSubtitleTrackTable.count, nativeSubtitleTrackTable[o].needsOCR,
                  let src = nativeSubtitleTrackTable[o].sourceStreamIndex, Int32(src) == activeEmbeddedSubtitleStreamIndex else { return nil }
            return (o, Int32(src))
        }
        if let wanted { if subtitleOCRArmedOrdinal != wanted.ordinal { startSubtitleOCRWorker(ordinal: wanted.ordinal, streamIndex: wanted.stream); startSubtitleForwardPrefetcher() } }
        else if subtitleOCRArmedOrdinal != nil { cancelSubtitleOCRWorker(); startSubtitleForwardPrefetcher() }
    }

    func subtitleOCRCoversNativeWindow(ordinal: Int) -> Bool {
        guard subtitleOCRArmedOrdinal == ordinal, !subtitleOCRBatchInFlight, ordinal < nativeSubtitleTrackTable.count,
              let src = nativeSubtitleTrackTable[ordinal].sourceStreamIndex, let packets = activeSubtitlePacketStore,
              let cursor = subtitleOCRCursors[ordinal] else { return false }
        let from = sourceTime, through = duration > 0 ? min(from + Self.subtitleOCRLeadSeconds, duration) : from + Self.subtitleOCRLeadSeconds
        return Self.subtitleOCRWindowCovered(harvestRead: packets.hasReadSpan(from: from, through: through),
                                             undecodedPackets: packets.entryCount(streamIndex: Int32(src), from: cursor.lastDecodedPts.nextUp, through: through))
    }

    func subtitleOCRCoverageState(ordinal: Int) -> String {
        let from = sourceTime, through = duration > 0 ? min(from + Self.subtitleOCRLeadSeconds, duration) : from + Self.subtitleOCRLeadSeconds
        let cursor = subtitleOCRCursors[ordinal].map { String(format: "%.2f", $0.lastDecodedPts) } ?? "nil"
        var read = "?", undecoded = "?"
        if ordinal < nativeSubtitleTrackTable.count, let src = nativeSubtitleTrackTable[ordinal].sourceStreamIndex, let packets = activeSubtitlePacketStore {
            read = "\(packets.hasReadSpan(from: from, through: through))"
            if let c = subtitleOCRCursors[ordinal] { undecoded = "\(packets.entryCount(streamIndex: Int32(src), from: c.lastDecodedPts.nextUp, through: through))" }
        }
        return "armed=\(subtitleOCRArmedOrdinal.map(String.init) ?? "nil") inFlight=\(subtitleOCRBatchInFlight) window=\(String(format: "%.1f", from))-\(String(format: "%.1f", through)) read=\(read) cursor=\(cursor) undecoded=\(undecoded)"
    }

    nonisolated static func subtitleOCRWindowCovered(harvestRead: Bool, undecodedPackets: Int) -> Bool { harvestRead && undecodedPackets == 0 }

    func awaitSubtitleOCRCoverage(ordinal: Int, store: NativeSubtitleCueStore, item: AVPlayerItem, generation: UInt64) async -> String {
        let reportAt = Date().addingTimeInterval(Self.subtitleOCRPrefillReportSeconds); var reported = false
        while true {
            if store.isFinished { return "finished" }
            if subtitleOCRCoversNativeWindow(ordinal: ordinal) { return "covered" }
            guard nativeSubtitleSelectGeneration == generation, currentAVPlayer?.currentItem === item else { return "superseded" }
            if !reported, Date() >= reportAt {
                reported = true
                EngineLog.emitLazy("[AetherEngine] native subtitle OCR pre-fill still waiting after \(Int(Self.subtitleOCRPrefillReportSeconds))s: " + subtitleOCRCoverageState(ordinal: ordinal), category: .engine)
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    func resetSubtitleOCRState() { cancelSubtitleOCRWorker(); subtitleOCRCursors.removeAll(); subtitleOCRPendingStates.removeAll() }

    fileprivate func subtitleOCRPlanTick(ordinal: Int, streamIndex: Int32) -> SubtitleOCRTickPlan? {
        guard let packetStore = activeSubtitlePacketStore else { return nil }
        let playhead = sourceTime, tickUptime = Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
        let elapsed = subtitleOCRLastTickUptime.map { tickUptime - $0 } ?? 0; subtitleOCRLastTickUptime = tickUptime
        let plan = SubtitleOverlayDrainer.drainPlan(cursor: subtitleOCRCursors[ordinal], playhead: playhead, lead: Self.subtitleOCRLeadSeconds,
                                                    backscan: Self.subtitleDrainBackscanSeconds, jumpThreshold: Self.subtitleDrainJumpThresholdSeconds,
                                                    elapsedSinceLastPlan: elapsed)
        let window: (from: Double, through: Double)
        switch plan {
        case .idle:
            subtitleOCRCursors[ordinal]?.lastPlayhead = playhead
            return .init(ordinal: ordinal, playhead: playhead, plan: plan, window: (playhead, playhead), decoder: nil, batch: [])
        case .decode(let from, let through): window = (from, through)
        case .resetAndDecode(let from, let through): subtitleOCRDecoder = nil; window = (from, through)
        }
        if subtitleOCRDecoder == nil { subtitleOCRDecoder = makeSubtitleDrainDecoder(streamIndex: streamIndex, channel: .primary) }
        guard let decoder = subtitleOCRDecoder else {
            return .init(ordinal: ordinal, playhead: playhead, plan: .idle, window: window, decoder: nil, batch: [])
        }
        let sliced = packetStore.sliceDrainWindow(streamIndex: streamIndex, from: window.from, through: window.through) { slice, _, _, _ -> (decodeCount: Int, meta: Void) in
            let base = slice.startIndex
            return (SubtitleOverlayDrainer.batchEnd(count: slice.count, cap: Self.subtitleOCRMaxPacketsPerTick, ptsAt: { slice[base + $0].ptsSeconds }), ())
        }
        return .init(ordinal: ordinal, playhead: playhead, plan: plan, window: window, decoder: decoder, batch: sliced.entries)
    }

    fileprivate func subtitleOCRFinishTick(_ tick: SubtitleOCRTickPlan, events: [EmbeddedSubtitleDecoder.SubtitleEvent?]) -> [SubtitleCue] {
        let ordinal = tick.ordinal
        var pending = subtitleOCRPendingStates[ordinal] ?? SubtitleOCRPendingState(), closed: [SubtitleCue] = []
        defer { closed.append(contentsOf: pending.expired(asOf: tick.playhead)); subtitleOCRPendingStates[ordinal] = pending }
        guard let decoder = tick.decoder, subtitleOCRArmedOrdinal == ordinal, subtitleOCRDecoder === decoder else { return closed }
        if case .resetAndDecode = tick.plan { pending = SubtitleOCRPendingState() }
        var lastDecoded = subtitleOCRCursors[ordinal]?.lastDecodedPts
        for (entry, decoded) in zip(tick.batch, events) {
            if let event = decoded { closed.append(contentsOf: pending.consume(eventPts: entry.ptsSeconds, cues: event.cues, trimAt: event.pgsTrimAt)) }
            lastDecoded = entry.ptsSeconds
        }
        if case .resetAndDecode = tick.plan, tick.batch.isEmpty { lastDecoded = tick.window.from }
        subtitleOCRCursors[ordinal] = SubtitleDrainCursor(lastDecodedPts: lastDecoded ?? tick.window.from, lastPlayhead: tick.playhead)
        return closed
    }

    func startSidecarOCRFillIfNeeded(externalTrackID: Int?, source: SidecarBitmapSource) {
        guard let id = externalTrackID, let ordinal = Self.nativeSubtitleOrdinal(forActiveTrack: id, in: nativeSubtitleTrackTable),
              nativeSubtitleTrackTable[ordinal].needsOCR, let store = nativeStore(atOrdinal: ordinal), !store.isFinished else { return }
        let language = nativeSubtitleTrackTable[ordinal].language
        let session = nativeVideoSession
        subtitleOCRSidecarFillTask?.cancel()
        EngineLog.emitLazy("[SubtitleOCR] sidecar fill starting: track=\(id) packets=\(source.packetCount)", category: .engine)
        store.fillStarted()
        subtitleOCRSidecarFillTask = BlockingWork.detached(priority: .utility) { [weak session] in
            defer { store.fillEnded() }
            await source.forEachDecodedBatch(isCancelled: { Task.isCancelled }) { [weak session] cues in
                await SubtitleImageOCR.appendRecognized(cues: cues, language: language, to: store)
                session?.notifySubtitleUpdate()
            }
            if !Task.isCancelled { store.markFinished(); session?.notifySubtitleUpdate() }
        }
    }

    // MARK: - Overlay bitmap subtitle text recognition (AE#1114)

    struct BitmapTextSource: Equatable { let trackID: Int?, drainTarget: Int32?, sidecarEpoch: UInt64 }

    struct BitmapTextJob {
        let channel: SubtitleChannel, cueID: Int, startTime: Double, image: SubtitleImage, language: String?
        let source: BitmapTextSource, recognition: @Sendable (CGImage, String?) -> SubtitleRecognizedText

        func covers(_ cue: SubtitleCue, image other: SubtitleImage, on channel: SubtitleChannel) -> Bool {
            channel == self.channel && (cue.id == cueID || (cue.startTime == startTime && other.isSameComposition(as: image)))
        }
    }

    nonisolated static let bitmapTextFlushInterval: TimeInterval = 0.25, bitmapTextUrgentLeadSeconds: Double = 1

    func scheduleBitmapTextRecognition() {
        guard loadedOptions.recognizesBitmapSubtitleText, bitmapTextRecognitionTask == nil, nextBitmapTextJob(pending: []) != nil else { return }
        let generation = bitmapTextRecognitionGeneration
        bitmapTextRecognitionTask = Task { [weak self] in
            var pending: [(job: BitmapTextJob, read: SubtitleRecognizedText)] = [], lastFlush = Date()
            var next = self?.nextBitmapTextJob(generation: generation, pending: [])
            while let job = next {
                let started = Date()
                let read = await SubtitleImageOCR.recognizeDetailed(in: job.image.cgImage, language: job.language, recognition: job.recognition)
                guard let self, !Task.isCancelled, generation == self.bitmapTextRecognitionGeneration else { return }
                guard let read else { break }
                self.noteFirstBitmapTextRead(read, after: Date().timeIntervalSince(started))
                pending.append((job, read))
                next = self.nextBitmapTextJob(generation: generation, pending: pending.map(\.job))
                if next == nil || job.startTime <= self.sourceTime + Self.bitmapTextUrgentLeadSeconds || Date().timeIntervalSince(lastFlush) >= Self.bitmapTextFlushInterval {
                    self.applyBitmapTexts(pending); pending.removeAll(); lastFlush = Date()
                    next = self.nextBitmapTextJob(generation: generation, pending: [])
                }
            }
            guard let self, generation == self.bitmapTextRecognitionGeneration else { return }
            if !pending.isEmpty { self.applyBitmapTexts(pending) }
            self.bitmapTextRecognitionTask = nil
        }
    }

    func resetBitmapTextRecognition() {
        bitmapTextRecognitionGeneration &+= 1; bitmapTextRecognitionTask?.cancel(); bitmapTextRecognitionTask = nil; bitmapTextFirstReadLogged = false
    }

    private func nextBitmapTextJob(generation: UInt64, pending: [BitmapTextJob]) -> BitmapTextJob? {
        (!Task.isCancelled && generation == bitmapTextRecognitionGeneration) ? nextBitmapTextJob(pending: pending) : nil
    }

    private func noteFirstBitmapTextRead(_ read: SubtitleRecognizedText, after seconds: TimeInterval) {
        guard !bitmapTextFirstReadLogged else { return }
        bitmapTextFirstReadLogged = true
        EngineLog.emitLazy("[SubtitleOCR] overlay text: first cue read in \(String(format: "%.2f", seconds))s, lines=\(read.lines.count) level=\(read.level) language=\(read.language ?? "unpinned")", category: .engine)
    }

    func nextBitmapTextJob(pending: [BitmapTextJob], playhead: Double? = nil) -> BitmapTextJob? {
        let playhead = playhead ?? sourceTime, floor = playhead - maximumSubtitleDelaySeconds
        var ahead: (channel: SubtitleChannel, cue: SubtitleCue, image: SubtitleImage)?
        var behind: (channel: SubtitleChannel, cue: SubtitleCue, image: SubtitleImage)?
        for channel in [SubtitleChannel.primary, .secondary] {
            for cue in retainedSubtitleCues(for: channel) {
                if let ahead, cue.startTime >= ahead.cue.startTime { break }
                guard cue.endTime > floor, case .image(let image) = cue.body, image.recognizedText == nil,
                      !pending.contains(where: { $0.covers(cue, image: image, on: channel) }) else { continue }
                if cue.endTime > playhead { ahead = (channel, cue, image); break }
                if behind.map({ cue.startTime > $0.cue.startTime }) ?? true { behind = (channel, cue, image) }
            }
        }
        guard let pick = ahead ?? behind else { return nil }
        return BitmapTextJob(channel: pick.channel, cueID: pick.cue.id, startTime: pick.cue.startTime, image: pick.image,
                             language: bitmapTextLanguage(for: pick.channel), source: bitmapTextSource(for: pick.channel), recognition: bitmapTextRecognizer)
    }

    private var bitmapTextRecognizer: @Sendable (CGImage, String?) -> SubtitleRecognizedText {
        #if DEBUG
        if let recognizer = bitmapTextRecognizerForTesting { return recognizer }
        #endif
        return SubtitleImageOCR.recognizeDetailedSynchronously
    }

    func bitmapTextSource(for channel: SubtitleChannel) -> BitmapTextSource {
        BitmapTextSource(trackID: channel == .primary ? activeSubtitleTrackIndex : activeSecondarySubtitleTrackIndex,
                         drainTarget: subtitleDrainTargets[channel], sidecarEpoch: sidecarBitmapSourceEpochs[channel, default: 0])
    }

    func bitmapTextLanguage(for channel: SubtitleChannel) -> String? {
        guard let id = channel == .primary ? activeSubtitleTrackIndex : activeSecondarySubtitleTrackIndex else { return nil }
        return SubtitleImageOCR.recognitionLanguage(forTrackLanguage: subtitleTracks.first(where: { $0.id == id })?.language ?? externalSubtitleRegistry[id]?.language)
    }

    func applyBitmapTexts(_ readings: [(job: BitmapTextJob, read: SubtitleRecognizedText)]) {
        for channel in [SubtitleChannel.primary, .secondary] {
            let source = bitmapTextSource(for: channel), mine = readings.filter { $0.job.channel == channel && $0.job.source == source }
            guard !mine.isEmpty else { continue }
            var cues = retainedSubtitleCues(for: channel), changed = false
            for (job, read) in mine {
                let index = cues.firstIndex(where: { $0.id == job.cueID }) ?? cues.firstIndex(where: {
                    if case .image(let img) = $0.body { job.covers($0, image: img, on: channel) } else { false }
                })
                guard let index, case .image(let image) = cues[index].body, image.recognizedText == nil else { continue }
                cues[index] = cues[index].with(body: .image(image.with(recognizedText: read))); changed = true
            }
            if changed { publishRetainedSubtitleCues(cues, for: channel) }
        }
    }
}

fileprivate struct SubtitleOCRTickPlan: @unchecked Sendable {
    let ordinal: Int, playhead: Double, plan: SubtitleDrainPlan, window: (from: Double, through: Double)
    let decoder: EmbeddedSubtitleDecoder?, batch: [StoredSubtitlePacket]
    var decodeHandoff: SubtitleDrainDecodeHandoff { .init(jobs: decoder.map { [($0, batch[...])] } ?? []) }
}
