import CoreGraphics
import Foundation

/// Where a compositor-drawn scrub preview landed (`AetherEngine.showScrubPreview(atSeconds:in:)`).
public struct ScrubPreviewPlacement: Sendable, Equatable {
    public let actualSeconds: Double
    public let validRange: Range<Double>
}

extension AetherEngine {

    nonisolated static let scrubThumbnailExtractorLimit = 6
    nonisolated static let scrubDecoderPixelBudget = 6 * 1920 * 1088
    nonisolated static let localSoftwareStillKey = -1

    public func clearResidentPreviewFrames() {
        for entry in scrubThumbnailExtractors {
            Task { await entry.extractor.clearResidentPreviewCache() }
        }
    }

    /// Close all open scrub-still decoders once scrubbing ends while keeping cached stills (AE#1059, AE#1153).
    public func releaseScrubPreviewDecoders() async {
        let extractors = scrubThumbnailExtractors.map(\.extractor)
        let host = softwareHost
        await withTaskGroup(of: Void.self) { group in
            for extractor in extractors { group.addTask { await extractor.releaseDecoder() } }
            if let host { group.addTask { await host.releaseStillDecoder() } }
        }
        scrubToneMapper.reset()
        if nativeVideoSession?.keepsSegmentsInMemory == true {
            scrubThumbnailExtractors.removeAll { entry in extractors.contains { $0 === entry.extractor } }
            for extractor in extractors { await extractor.shutdown() }
        }
    }

    func enforceScrubDecoderBudget(before incoming: FrameExtractor) async {
        let entries = scrubThumbnailExtractors.map(\.extractor)
        var largest = 0
        var states: [(extractor: FrameExtractor, open: Int)] = []
        for extractor in entries {
            largest = max(largest, await extractor.knownDecoderPixelArea)
            let budgeted = await extractor.budgetedDecoderPixelArea
            let mayBeOpen = await extractor.decoderMayBeOpen
            states.append((extractor, budgeted == 0 && mayBeOpen ? -1 : budgeted))
        }
        let incomingKnown = await incoming.knownDecoderPixelArea
        let released = Self.scrubDecodersToRelease(
            newestLast: states.map { $0.extractor === incoming ? 0 : ($0.open < 0 ? max(largest, 1) : $0.open) },
            incomingArea: incomingKnown > 0 ? incomingKnown : largest)
        guard !released.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for index in released {
                let extractor = states[index].extractor
                group.addTask { await extractor.releaseDecoder() }
            }
        }
    }

    nonisolated static func scrubDecodersToRelease(
        newestLast areas: [Int], incomingArea: Int, budget: Int = scrubDecoderPixelBudget
    ) -> [Int] {
        var used = incomingArea
        var released: [Int] = []
        for index in areas.indices.reversed() where areas[index] > 0 {
            if used + areas[index] > budget { released.append(index) } else { used += areas[index] }
        }
        return released
    }

    /// Timestamped resident scrub preview; never opens a second origin connection or seeks playback.
    public func scrubPreviewFrame(
        atSeconds seconds: Double, refined: Bool, maxWidth: Int = 320,
        isCancelled: @escaping @Sendable () -> Bool
    ) async -> ScrubFrame? {
        guard seconds.isFinite, !Task.isCancelled, !isCancelled() else { return nil }
        let gen = loadGeneration
        guard let session = nativeVideoSession else {
            guard let host = softwareHost else { return nil }
            let result = softwareStillsFromLocalFile
                ? await localSoftwareStill(atSessionSeconds: seconds, refined: refined, maxWidth: maxWidth, isCancelled: isCancelled)
                : await host.scrubPreviewFrame(atSessionSeconds: seconds, refined: refined, maxWidth: maxWidth, isCancelled: isCancelled)
            return gen == loadGeneration && !Task.isCancelled && !isCancelled() ? result : nil
        }
        guard session.yieldsStills else { return nil }
        let origin = sourcePresentationOrigin, live = isLive, liveShift = liveSessionShiftSeconds
        let sourceTarget = PresentationAxis.source(displayTime: seconds, origin: origin)
        let output = live ? seconds - liveShift : sourceTarget - session.firstKeyframeSeconds
        let planOrigin = session.firstKeyframeSeconds - origin
        let source = await BlockingWork.detached(priority: .userInitiated) { [session] in
            session.scrubThumbnailSource(atSeconds: output)
        }.value
        guard gen == loadGeneration, !Task.isCancelled, !isCancelled() else { return nil }
        guard let source else {
            guard !live else { return nil }
            return await ladderPreviewFrame(session: session, outputSeconds: output, planOrigin: planOrigin,
                                            maxWidth: maxWidth, generation: gen, isCancelled: isCancelled)
        }
        guard let carried = source.carriedOffset else { return nil }
        guard let extractor = scrubExtractor(key: source.segmentIndex, identity: source.identity, make: {
            source.makeReader().map {
                FrameExtractor(residentReader: $0, formatHint: "mp4", identity: source.identity, toneMapper: scrubToneMapper)
            }
        }) else { return nil }
        let rawTarget = live ? output : sourceTarget - carried
        guard let frame = await decodeScrubStill(
            on: extractor, generation: gen, stillWanted: { !Task.isCancelled && !isCancelled() }, {
                await extractor.residentPreview(rawTarget: rawTarget, refined: refined, maxWidth: maxWidth, isCancelled: isCancelled)
            }) else { return nil }
        let stillOwned = await BlockingWork.detached(priority: .userInitiated) { [session] in
            guard let current = session.scrubThumbnailSource(atSeconds: output) else { return false }
            return current.identity == source.identity && current.carriedOffset == source.carriedOffset
        }.value
        guard stillOwned, gen == loadGeneration, !Task.isCancelled, !isCancelled() else { return nil }
        guard let actual = live ? Optional(frame.actualSeconds + liveShift)
            : ScrubSegmentTime.displayTime(rawPTS: frame.actualSeconds, carriedOffset: carried, displayOrigin: origin)
        else { return nil }
        let rangeStart = live ? source.startSeconds + liveShift : source.startSeconds + planOrigin
        return ScrubFrame(image: frame.image, actualSeconds: actual, refined: frame.refined,
                          validRange: rangeStart..<(rangeStart + source.durationSeconds))
    }

    private func ladderPreviewFrame(
        session: HLSVideoEngine, outputSeconds: Double, planOrigin: Double,
        maxWidth: Int, generation gen: UInt64, isCancelled: @escaping @Sendable () -> Bool
    ) async -> ScrubFrame? {
        let rung = await BlockingWork.detached(priority: .userInitiated) { [session] in
            session.stillLadderFrame(atSeconds: outputSeconds)
        }.value
        guard let rung, gen == loadGeneration, !Task.isCancelled, !isCancelled() else { return nil }
        guard let extractor = scrubExtractor(key: Self.ladderStillKey(segmentIndex: rung.segmentIndex), make: {
            FrameExtractor(residentReader: rung.makeReader(), formatHint: "mp4",
                           identity: "ladder:\(rung.segmentIndex)", toneMapper: scrubToneMapper)
        }) else { return nil }
        guard let frame = await decodeScrubStill(
            on: extractor, generation: gen, stillWanted: { !Task.isCancelled && !isCancelled() }, {
                await extractor.residentPreview(rawTarget: 0, refined: false, maxWidth: maxWidth, isCancelled: isCancelled)
            }) else { return nil }
        let start = rung.startSeconds + planOrigin
        return ScrubFrame(image: frame.image, actualSeconds: start, refined: false,
                          validRange: start..<(start + rung.durationSeconds))
    }

    nonisolated static func ladderStillKey(segmentIndex: Int) -> Int { -2 - segmentIndex }

    func tickKeyframeStillLadder() {
        guard !isLive, pendingRecoverySeekClockTarget == nil,
              let session = nativeVideoSession, let host = nativeHost else { return }
        let playhead = host.renderedTime
        session.stillLadderTick(playheadPlaylistSeconds: playhead,
                                forwardBufferSeconds: session.contiguousForwardReadAheadSeconds(playlistSeconds: playhead))
    }

    /// Cache-backed scrub still for the active session (live or VOD), without opening a second connection (#106).
    public func scrubThumbnail(atSeconds seconds: Double, maxWidth: Int = 320) async -> CGImage? {
        isLive ? await liveScrubThumbnail(atSessionSeconds: seconds, maxWidth: maxWidth)
               : await vodScrubThumbnail(atSeconds: seconds, maxWidth: maxWidth)
    }

    /// Cache-backed VOD scrub still (native SegmentCache, software packet cache, or local file; AE#605).
    public func vodScrubThumbnail(atSeconds seconds: Double, maxWidth: Int = 320) async -> CGImage? {
        guard !isLive else { return nil }
        if let session = nativeVideoSession {
            return await nativeCachedScrubStill(session: session, lookupSeconds: seconds, decodeAt: 0, maxWidth: maxWidth)
        }
        guard let host = softwareHost else { return nil }
        let gen = loadGeneration
        if softwareStillsFromLocalFile {
            let frame = await localSoftwareStill(atSessionSeconds: seconds, refined: false, maxWidth: maxWidth, isCancelled: { false })
            return loadGeneration == gen ? frame?.image : nil
        }
        let image = await host.vodScrubStill(atSessionSeconds: seconds, maxWidth: maxWidth)
        return loadGeneration == gen ? image : nil
    }

    func nativeCachedScrubStill(session: HLSVideoEngine, lookupSeconds: Double, decodeAt: Double, maxWidth: Int) async -> CGImage? {
        guard session.yieldsStills else { return nil }
        let gen = loadGeneration
        let source = await BlockingWork.detached(priority: .userInitiated) { [session] in
            session.scrubThumbnailSource(atSeconds: lookupSeconds)
        }.value
        guard let source, loadGeneration == gen,
              let extractor = scrubExtractor(key: source.segmentIndex, make: {
                  source.makeReader().map { FrameExtractor(reader: $0, formatHint: "mp4") }
              }) else { return nil }
        return await decodeScrubStill(on: extractor, generation: gen) { await extractor.thumbnail(at: decodeAt, maxWidth: maxWidth) }
    }

    func scrubExtractor(key: Int, identity: String? = nil, make: () -> FrameExtractor?) -> FrameExtractor? {
        if let index = scrubThumbnailExtractors.firstIndex(where: { $0.segmentIndex == key }) {
            let hit = scrubThumbnailExtractors.remove(at: index)
            if identity == nil || hit.extractor.residentIdentity == identity {
                scrubThumbnailExtractors.append(hit)
                return hit.extractor
            }
            Task { await hit.extractor.shutdown() }
        }
        guard let made = make() else { return nil }
        scrubThumbnailExtractors.append((key, made))
        trimScrubThumbnailExtractors()
        return made
    }

    func decodeScrubStill<Still>(
        on extractor: FrameExtractor, generation: UInt64,
        stillWanted: () -> Bool = { true }, _ decode: () async -> Still?
    ) async -> Still? {
        await extractor.reserveDecode()
        await enforceScrubDecoderBudget(before: extractor)
        guard generation == loadGeneration, stillWanted() else {
            await extractor.endDecodeReservation()
            return nil
        }
        let still = await decode()
        await extractor.endDecodeReservation()
        return generation == loadGeneration && stillWanted() ? still : nil
    }

    func trimScrubThumbnailExtractors() {
        // Each one holds its segment. In memory that comes off what can be read ahead.
        let limit = nativeVideoSession?.keepsSegmentsInMemory == true ? 2 : Self.scrubThumbnailExtractorLimit
        while scrubThumbnailExtractors.count > limit {
            let evicted = scrubThumbnailExtractors.removeFirst()
            Task { await evicted.extractor.shutdown() }
        }
    }

    var softwareStillsFromLocalFile: Bool {
        guard let softwareHost, !isLive, !isCustomSource, let url = loadedURL, url.isFileURL,
              !Demuxer.isLocalDASHManifest(url), softwareHost.videoYieldsStills else { return false }
        return !softwareHost.servesPacketCacheStills
    }

    func localSoftwareStill(
        atSessionSeconds seconds: Double, refined: Bool, maxWidth: Int,
        isCancelled: @escaping @Sendable () -> Bool
    ) async -> ScrubFrame? {
        guard let host = softwareHost, softwareStillsFromLocalFile, seconds.isFinite, seconds >= 0 else { return nil }
        let gen = loadGeneration
        guard let extractor = scrubExtractor(key: Self.localSoftwareStillKey, make: { makeFrameExtractor() }) else { return nil }
        let source = host.sourceSeconds(forSession: seconds)
        guard let still = await decodeScrubStill(
            on: extractor, generation: gen, stillWanted: { !Task.isCancelled && !isCancelled() }, {
                await extractor.boundedLocalStill(at: source, refined: refined, maxWidth: maxWidth, isCancelled: isCancelled)
            }) else { return nil }
        let zero = host.sourceSeconds(forSession: 0)
        return ScrubFrame(image: still.image, actualSeconds: still.decodedSeconds.map { max(0, $0 - zero) } ?? seconds, refined: refined)
    }

    /// True when the active session serves cache-backed stills without opening a second connection (#106).
    public var supportsCacheBackedStills: Bool {
        if let session = nativeVideoSession { return session.yieldsStills }
        guard let softwareHost else { return false }
        return isLive || softwareHost.servesPacketCacheStills || softwareStillsFromLocalFile
    }

    // MARK: - Compositor-drawn scrub preview (Profile 5 / 10.0 without still-reshaping trait)

    /// True when scrub previews must render via `showScrubPreview(atSeconds:in:)` in an `AetherScrubPreviewView`.
    public var scrubPreviewDrawsInView: Bool {
        guard !isLive, let session = nativeVideoSession else { return false }
        return session.previewNeedsCompositor
    }

    /// Present the keyframe opening the plan segment at `seconds` inside `view` via the system compositor.
    public func showScrubPreview(atSeconds seconds: Double, in view: AetherScrubPreviewView) async -> ScrubPreviewPlacement? {
        guard seconds.isFinite, scrubPreviewDrawsInView, let session = nativeVideoSession else { return nil }
        let gen = loadGeneration
        let file = await BlockingWork.detached(priority: .userInitiated) { [session] in
            session.compositorPreviewFile(atSeconds: seconds)
        }.value
        guard let file, gen == loadGeneration, !Task.isCancelled else { return nil }
        guard await view.present(file.url), gen == loadGeneration else { return nil }
        return ScrubPreviewPlacement(actualSeconds: file.startSeconds,
                                     validRange: file.startSeconds..<(file.startSeconds + file.durationSeconds))
    }
}
