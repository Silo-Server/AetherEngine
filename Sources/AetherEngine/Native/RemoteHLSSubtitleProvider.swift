import Foundation

/// #316: serves the sidecar renditions the remote-HLS subtitle proxy injects into the origin master.
///
/// It is an `HLSSegmentProvider` that owns no media at all. Every segment, init and key URI points
/// straight at the origin, so AVPlayer never asks this server for media. It fetches `/master.m3u8`
/// (verbatim, via `staticMasterPlaylistBody`), `/subs_{n}.m3u8` and `/subs_{n}_0.vtt`, and with
/// AE#1122 also the origin's variant at `/origin_variant.m3u8` (`servedVariantPlaylist`), whose answer
/// can wait up to `RemoteHLSResumeWarm.waitSeconds` for the resume segment.
/// The single reported segment exists so `buildSubtitleMediaPlaylistText`'s whole-program shape can read
/// the program duration off the usual `segmentDuration(at:)` path (Sodalite#32) without a special case.
final class RemoteHLSSubtitleProvider: HLSSegmentProvider, @unchecked Sendable {

    /// One declared sidecar, tied back to the engine-side external track id it was registered under.
    struct Track: Sendable {
        let externalID: Int
        let source: ExternalSubtitleTrack
    }

    let tracks: [Track]

    /// Settable because the relay can only rewrite this once the server it is mounted on has a
    /// port and a token, which is after the provider exists. Written once during build, before
    /// the server has answered anything.
    private(set) var staticMasterPlaylistBody: String?

    /// AE#1122: the origin variant the proxy already fetched, served at
    /// `RemoteHLSMasterRewrite.servedVariantURI` so AVPlayer does not fetch it again. Nil when the
    /// master still points at the origin's own copy. Written once during build, like the master.
    private(set) var staticVariantPlaylistBody: String?

    /// Total program seconds, summed from the origin's own variant playlist. TARGETDURATION and the
    /// single EXTINF of every subtitle rendition are built from it.
    private let programDuration: Double
    private let stores: [NativeSubtitleCueStore]
    private let defaultHeaders: [String: String]
    private let mediaURL: URL?
    /// AE#984: the sidecar decodes, one at a time, the picked track first.
    private let fillQueue = ExternalSubtitleFillQueue()

    /// Where cue time 0 sits on the origin's media timestamps (`RemoteHLSTimestampAnchor`). Unprobed
    /// and failed probes both serve the plain body; a running probe holds the `.vtt` answer inside the
    /// same wait as an unfinished store, because AVPlayer keeps the first answer for the session.
    private enum TimestampAnchor {
        case unprobed
        case probing
        case resolved(Double?)
    }
    /// Guards `timestampAnchor` and `anchorTask`: resolved on the probe's task, read on the server's
    /// connection thread, cancelled from the engine's teardown.
    private let anchorLock = NSLock()
    private var timestampAnchor = TimestampAnchor.unprobed
    private var anchorTask: Task<Void, Never>?

    private var heldAnchorProbe: (@Sendable () async -> Double?)?
    private var ready = false
    private var variantServed = false
    private var anchorRequested = false
    private var servedUserAgent: String?
    var variantUserAgent: String? { anchorLock.withLock { servedUserAgent } }

    /// An unanswered probe falls back to a plain body after the original VTT wait budget.
    static let defaultVTTFillWaitSeconds: TimeInterval = 30
    private let vttFillWaitSeconds: TimeInterval

    init(tracks: [Track], masterBody: String, programDuration: Double,
         defaultHeaders: [String: String], mediaURL: URL?,
         vttFillWaitSeconds: TimeInterval = defaultVTTFillWaitSeconds) {
        self.tracks = tracks
        self.staticMasterPlaylistBody = masterBody
        // `RemoteHLSSubtitleProxy.sumSegmentDurations` already refuses a non-finite, negative or
        // absurd EXTINF sum before it reaches here; this is the last stop before the value leaves
        // the provider (`segmentDuration(at:)`) for `wholeSecondsCovering`'s `Int(Double)`, which
        // traps on `+inf` (audit NAT-1). Bounded again here so a caller that builds this provider
        // directly, bypassing the proxy, cannot reintroduce the trap.
        let finiteDuration = programDuration.isFinite ? programDuration : 1
        self.programDuration = min(max(1, finiteDuration), RemoteHLSSubtitleProxy.maxProgramDurationSeconds)
        self.defaultHeaders = defaultHeaders
        self.mediaURL = mediaURL
        self.vttFillWaitSeconds = vttFillWaitSeconds
        self.stores = tracks.map { _ in NativeSubtitleCueStore() }
    }

    /// Replaces the served master. Only the relay calls this, to send the origin's variants back
    /// through the engine once the server's address is known.
    func setMasterPlaylistBody(_ body: String) {
        staticMasterPlaylistBody = body
    }

    /// AE#1122: held by the first variant answer on a resume. Written once during build.
    private var resumeWarm: RemoteHLSResumeWarm.Gate?

    func setVariantPlaylistBody(_ body: String) {
        staticVariantPlaylistBody = body
    }

    func setResumeWarm(_ gate: RemoteHLSResumeWarm.Gate) {
        resumeWarm = gate
    }

    /// The served variant, once the resume segment has been asked for with the player's own agent.
    func servedVariantPlaylist(userAgent: String?) -> String? {
        guard let body = staticVariantPlaylistBody else { return nil }
        resumeWarm?.passThrough(userAgent: userAgent)
        anchorLock.withLock {
            if let userAgent { servedUserAgent = userAgent }
            variantServed = true
            releaseAnchorIfNeeded()
        }
        return body
    }

    /// The renditions as the rewriter needs to declare them, in `subs_{ordinal}` order.
    static func renditions(for tracks: [Track]) -> [RemoteHLSMasterRewrite.Rendition] {
        tracks.enumerated().map { ordinal, track in
            RemoteHLSMasterRewrite.Rendition(
                ordinal: ordinal,
                name: track.source.makeTrackInfo(id: track.externalID, fallbackNumber: ordinal + 1).name,
                language: track.source.language,
                isForced: track.source.isForced,
                isSDH: track.source.isHearingImpaired)
        }
    }

    /// Decode every sidecar into its store, off the main actor. Same one-pass-per-container machinery
    /// the loopback path uses (#266), so a container holding several subtitle streams is read once and
    /// a single bad stream index cannot blank its siblings.
    ///
    /// AE#984: with `holdingUnpicked` only a picked rendition fills (`prioritizeFill`) until the engine
    /// lifts the hold (`releaseHeldFills`) at `readyToPlay`, so the other extractions do not compete
    /// with the origin's start.
    func startFill(holdingUnpicked: Bool = false) {
        fillQueue.start(
            Self.fillJobs(tracks: tracks, stores: stores, defaultHeaders: defaultHeaders, mediaURL: mediaURL),
            holdingUnpicked: holdingUnpicked)
    }

    /// Teardown: stops the decode and a timestamp probe still in flight.
    func cancelFill() {
        fillQueue.cancel()
        resumeWarm?.cancel()
        anchorLock.lock()
        let probe = anchorTask
        anchorTask = nil
        heldAnchorProbe = nil
        timestampAnchor = .unprobed
        anchorLock.unlock()
        probe?.cancel()
    }

    /// Give the player the first request for an fMP4 transcode (AE#1122).
    func startTimestampAnchorProbe(whenReady: Bool = false, _ probe: @escaping @Sendable () async -> Double?) {
        anchorLock.lock()
        defer { anchorLock.unlock() }
        timestampAnchor = .probing
        if whenReady && !ready {
            heldAnchorProbe = probe
            releaseAnchorIfNeeded()
        } else {
            launchAnchorProbe(probe)
        }
    }

    /// Called under anchorLock. A selected rendition can be part of the player's readiness
    /// buffer. Once the variant warm has run, that rendition can probe with the player's agent
    /// without waiting for readiness. Unpicked renditions still wait for the player.
    private func releaseAnchorIfNeeded() {
        guard ready || (variantServed && anchorRequested), let probe = heldAnchorProbe else { return }
        heldAnchorProbe = nil
        launchAnchorProbe(probe)
    }

    /// Called under anchorLock so cancellation always sees the task.
    private func launchAnchorProbe(_ probe: @escaping @Sendable () async -> Double?) {
        anchorTask = BlockingWork.detached(priority: .utility) { [weak self] in
            let anchor = await probe()
            guard !Task.isCancelled else { return }
            self?.resolveTimestampAnchor(anchor)
        }
    }

    private func resolveTimestampAnchor(_ anchor: Double?) {
        anchorLock.lock()
        timestampAnchor = .resolved(anchor)
        anchorLock.unlock()
    }

    /// Wait for the started probe, the `awaitFill` of the anchor: for tests, not for the session.
    func awaitTimestampAnchor() async {
        await currentAnchorTask()?.value
    }

    private func currentAnchorTask() -> Task<Void, Never>? {
        anchorLock.lock()
        defer { anchorLock.unlock() }
        return anchorTask
    }

    private func anchorForRendition() -> (pending: Bool, held: Bool, seconds: Double?) {
        anchorLock.lock()
        defer { anchorLock.unlock() }
        anchorRequested = true
        releaseAnchorIfNeeded()
        switch timestampAnchor {
        case .unprobed: return (false, false, nil)
        case .probing: return (true, heldAnchorProbe != nil, nil)
        case .resolved(let seconds): return (false, false, seconds)
        }
    }

    /// AE#984: the host picked `ordinal`; its sidecar fills next (see `ExternalSubtitleFillQueue.prioritize`).
    func prioritizeFill(ordinal: Int) {
        guard ordinal >= 0, ordinal < stores.count else { return }
        fillQueue.prioritize(stores[ordinal])
    }

    /// AE#984: the item is ready to play; the renditions nobody picked may fill now.
    func releaseHeldFills() {
        anchorLock.lock()
        ready = true
        releaseAnchorIfNeeded()
        anchorLock.unlock()
        fillQueue.releaseHeld()
    }

    /// AE#984: the ordinal of the rendition registered under the host's external track id.
    func ordinal(forExternalID id: Int) -> Int? {
        tracks.firstIndex { $0.externalID == id }
    }

    /// AE#984: whether AVPlayer's last request for this rendition was answered "not yet".
    func renditionWasRefused(ordinal: Int) -> Bool {
        guard ordinal >= 0, ordinal < stores.count else { return false }
        return stores[ordinal].wasRefusedWhilePending
    }

    /// AE#984: what a `.vtt` request for this rendition would get right now.
    func renditionServe(ordinal: Int) -> NativeSubtitleCueStore.WholeProgramServe? {
        guard ordinal >= 0, ordinal < stores.count else { return nil }
        let serve = stores[ordinal].wholeProgramServe
        // Keep a host pick off AVPlayer until its first VTT request can be answered. A
        // variant the origin serves directly has no local warm, so readiness releases it.
        if serve == .complete, anchorForRendition().pending { return .retryLater }
        return serve
    }

    /// Wait for every fill that can run to finish. Nothing in the session waits for it, the `.vtt`
    /// handler reads the store's state instead; this exists so a test can assert on a finished store
    /// without racing the wall clock. Fills held for a pick are not waited for.
    func awaitFill() async { await fillQueue.awaitIdle() }

    /// AE#616: every sidecar's decode has finished, so `allCueStarts()` is the whole program.
    var isFillFinished: Bool { stores.allSatisfy(\.isFinished) }

    /// AE#616: cue starts and texts across every injected rendition, on the axis the `.vtt` serves.
    func allCueStarts() -> [(start: Double, text: String)] {
        stores.flatMap { $0.allCues().map { (start: $0.start, text: $0.text) } }
    }

    /// One job per (url, headers, authorization identity) group, in first-appearance order. Mirrors
    /// `AetherEngine.externalSubtitleFillJobs`, which keys off the loopback's rendition table.
    static func fillJobs(tracks: [Track],
                         stores: [NativeSubtitleCueStore],
                         defaultHeaders: [String: String], mediaURL: URL?) -> [AetherEngine.ExternalSubtitleFillJob] {
        struct Key: Hashable {
            let url: URL
            let headers: [String: String]
            let authorizationID: ObjectIdentifier?
        }
        var authorizationsByKey: [Key: HTTPRequestAuthorization] = [:]
        var sequentialByKey: [Key: Bool] = [:]
        var order: [Key] = []
        var targetsByKey: [Key: [AetherEngine.ExternalSubtitleFillJob.Target]] = [:]
        var hintByKey: [Key: String] = [:]
        for (ordinal, track) in tracks.enumerated() where ordinal < stores.count {
            stores[ordinal].setExternalTimelineOffsetSeconds(track.source.nativeTimelineOffsetSeconds)
            let key = Key(url: track.source.url, headers: AetherEngine.resolvedSubtitleHeaders(
                              for: track.source.url, explicit: track.source.httpHeaders, mediaURL: mediaURL,
                              mediaHeaders: defaultHeaders),
                          authorizationID: track.source.httpRequestAuthorization.map(ObjectIdentifier.init))
            authorizationsByKey[key] = track.source.httpRequestAuthorization
            sequentialByKey[key] = (sequentialByKey[key] ?? true) && track.source.readsSequentially
            if targetsByKey[key] == nil { order.append(key) }
            targetsByKey[key, default: []].append(
                .init(streamIndex: track.source.sourceStreamIndex, store: stores[ordinal],
                      language: track.source.language))
            if hintByKey[key] == nil, let hint = track.source.formatHint { hintByKey[key] = hint }
        }
        return order.map {
            AetherEngine.ExternalSubtitleFillJob(url: $0.url, headers: $0.headers,
                                                 httpRequestAuthorization: authorizationsByKey[$0],
                                                 targets: targetsByKey[$0] ?? [],
                                                 sequentialSource: sequentialByKey[$0] ?? false,
                                                 formatHint: hintByKey[$0])
        }
    }

    // MARK: - HLSSegmentProvider

    func initSegment() -> Data? { nil }
    func mediaSegment(at index: Int) -> Data? { nil }

    /// This provider owns no media, and says so: a `/seg{N}.mp4` that reaches this origin is answered 404
    /// rather than "not yet, retry", because it never will exist. The served master's only variants are
    /// the origin's own.
    var segmentCount: Int { 0 }

    /// The subtitle playlist builder derives the whole-program TARGETDURATION and EXTINF from one visible
    /// segment (Sodalite#32). Reporting it here, instead of through `segmentCount`, keeps the duration
    /// math working without also claiming a media segment exists.
    func notePlaylistBuild() -> (visibleCount: Int, firstVisible: Int, refreshCounter: Int,
                                 endlistAdded: Bool, discontinuitySequence: Int) {
        (visibleCount: 1, firstVisible: 0, refreshCounter: 0, endlistAdded: true, discontinuitySequence: 0)
    }

    func segmentDuration(at index: Int) -> Double { programDuration }
    var playlistType: HLSPlaylistType { .vod }
    var nativeSubtitleWholeProgram: Bool { true }

    /// Empty on purpose: `nativeSubtitleRenditions` only feeds the master BUILDER, and this provider
    /// serves a finished master instead. The EXT-X-MEDIA tags were written by `RemoteHLSMasterRewrite`.
    var nativeSubtitleRenditions: [(ordinal: Int, language: String?, name: String, isForced: Bool)] { [] }

    /// Whole-program WebVTT for one sidecar. Cue times are the sidecar's own, moved by the track's
    /// declared `nativeTimelineOffsetSeconds`: this bypass has no loopback producer and therefore no
    /// playlist shift. An `X-TIMESTAMP-MAP` ties cue time 0 to where the origin's media timestamps
    /// put it, so AVPlayer places the cues against the frames. They do NOT line up with item time
    /// where an origin's segments start before their playlist slot; AE#616 measures that gap off them.
    /// A pending sidecar is retried immediately without holding the media connection. Only a
    /// timestamp probe already in flight can delay an otherwise complete response.
    func nativeSubtitleVTT(ordinal: Int, segmentIndex: Int) -> NativeSubtitleVTTResponse {
        guard ordinal >= 0, ordinal < stores.count, segmentIndex == 0 else { return .missing }
        let store = stores[ordinal]
        switch store.wholeProgramServe {
        case .retryLater:
            store.noteRefusedWhilePending()
            return .missing
        case .waitForReader:
            return .pending
        case .failedFill:
            store.noteServed()
            return .ready(WebVTTBuilder.body(cues: []))
        case .complete:
            break
        }
        let deadline = Date().addingTimeInterval(vttFillWaitSeconds)
        var anchor = anchorForRendition()
        while anchor.pending {
            guard !anchor.held else {
                store.noteRefusedWhilePending()
                return .pending
            }
            guard Date() < deadline else { break }
            usleep(100_000)
            anchor = anchorForRendition()
        }
        store.noteServed()
        if anchor.pending {
            EngineLog.emitLazy(
                "[AetherEngine] #316: subs_\(ordinal) served before the timestamp probe answered, "
                + "cue time 0 stays at timestamp 0", category: .engine)
        }
        let cues = store.allCues()
        return .ready(WebVTTBuilder.body(cues: cues, timestampAnchorSeconds: anchor.seconds))
    }
}
