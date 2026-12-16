import Foundation

// MARK: - Resume Segment Warm (AE#1122)

enum RemoteHLSResumeWarm {
    static let waitSeconds: TimeInterval = 8
    struct Target: Equatable { let index: Int; let url: URL }
    enum Outcome: Equatable { case answered(status: Int, seconds: Double), failed(String, seconds: Double) }

    static func target(startPosition: Double?, playlist: HLSMediaPlaylist, playlistURL: URL, variantCount: Int) -> Target? {
        guard let startPosition, startPosition.isFinite, startPosition > 0,
              playlist.hasEndList, playlist.hasMap, variantCount == 1 else { return nil }
        var segStart = 0.0
        for (index, segment) in playlist.segments.enumerated() {
            let segEnd = segStart + segment.duration
            if startPosition < segEnd {
                guard index > 0, segment.byteRange == nil,
                      let url = HLSPlaylistParser.resolve(uri: segment.uri, against: playlistURL) else { return nil }
                return Target(index: index, url: url)
            }
            segStart = segEnd
        }
        return nil
    }

    static func warm(_ target: Target, headers: [String: String], waitSeconds: TimeInterval = waitSeconds) async -> Outcome {
        let session = RemoteHLSHTTP.makeSession(requestTimeout: waitSeconds, resourceTimeout: waitSeconds)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(engineURL: target.url)
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        let started = Date()
        do {
            let (bytes, response) = try await session.bytes(for: request)
            bytes.task.cancel()
            return .answered(status: (response as? HTTPURLResponse)?.statusCode ?? 0, seconds: Date().timeIntervalSince(started))
        } catch {
            return .failed("\(error.localizedDescription)", seconds: Date().timeIntervalSince(started))
        }
    }

    final class Gate: @unchecked Sendable {
        let target: Target
        private let headers: [String: String], waitSeconds: TimeInterval, startPosition: Double
        private let lock = NSLock(), done = DispatchGroup()
        private var task: Task<Void, Never>? = nil, cancelled = false

        init(target: Target, headers: [String: String], startPosition: Double,
             waitSeconds: TimeInterval = RemoteHLSResumeWarm.waitSeconds) {
            self.target = target; self.headers = headers; self.startPosition = startPosition; self.waitSeconds = waitSeconds
        }

        func passThrough(userAgent: String?) {
            lock.withLock { () -> Void in
                guard task == nil, !cancelled else { return }
                var hdrs = self.headers
                if let userAgent, !userAgent.isEmpty {
                    hdrs = hdrs.filter { $0.key.caseInsensitiveCompare("User-Agent") != .orderedSame }
                    hdrs["User-Agent"] = userAgent
                }
                let resolvedHeaders = hdrs
                let target = self.target, waitSeconds = self.waitSeconds, position = startPosition
                done.enter()
                task = Task { [done] in
                    let outcome = await RemoteHLSResumeWarm.warm(target, headers: resolvedHeaders, waitSeconds: waitSeconds)
                    RemoteHLSResumeWarm.log(outcome, target: target, startPosition: position)
                    done.leave()
                }
            }
            _ = done.wait(timeout: .now() + waitSeconds + 0.5)
        }

        func cancel() {
            let current = lock.withLock { () -> Task<Void, Never>? in cancelled = true; return task }
            current?.cancel()
        }
    }

    static func log(_ outcome: Outcome, target: Target, startPosition: Double) {
        let pos = String(format: "%.1f", startPosition)
        switch outcome {
        case .answered(let status, let seconds):
            EngineLog.emitLazy("[AetherEngine] AE#1122: resume segment \(target.index) (start \(pos) s) answered HTTP \(status) after \(String(format: "%.2f", seconds)) s; the variant goes out now, so the player asks for the init after the job runs at the resume point", category: .engine)
        case .failed(let reason, let seconds):
            EngineLog.emitLazy("[AetherEngine] AE#1122: resume segment \(target.index) (start \(pos) s) did not answer (\(reason), \(String(format: "%.2f", seconds)) s); the variant goes out as before", category: .engine)
        }
    }
}

// MARK: - Subtitle Provider (#316, AE#984, AE#1122)

final class RemoteHLSSubtitleProvider: HLSSegmentProvider, @unchecked Sendable {
    struct Track: Sendable { let externalID: Int; let source: ExternalSubtitleTrack }
    private enum TimestampAnchor { case unprobed, probing, resolved(Double?) }

    static let defaultVTTFillWaitSeconds: TimeInterval = 30

    let tracks: [Track]
    private(set) var staticMasterPlaylistBody: String? = nil, staticVariantPlaylistBody: String? = nil
    private let programDuration: Double, stores: [NativeSubtitleCueStore]
    private let defaultHeaders: [String: String], mediaURL: URL?, vttFillWaitSeconds: TimeInterval
    private let fillQueue = ExternalSubtitleFillQueue(), anchorCond = NSCondition()
    private var timestampAnchor = TimestampAnchor.unprobed, anchorTask: Task<Void, Never>? = nil
    private var heldAnchorProbe: (@Sendable () async -> Double?)?
    private var ready = false, variantServed = false, anchorRequested = false
    private var servedUserAgent: String? = nil, resumeWarm: RemoteHLSResumeWarm.Gate? = nil

    var variantUserAgent: String? { anchorCond.lock(); defer { anchorCond.unlock() }; return servedUserAgent }

    init(tracks: [Track], masterBody: String, programDuration: Double, defaultHeaders: [String: String],
         mediaURL: URL?, vttFillWaitSeconds: TimeInterval = defaultVTTFillWaitSeconds) {
        self.tracks = tracks; self.staticMasterPlaylistBody = masterBody
        self.programDuration = min(max(1, programDuration.isFinite ? programDuration : 1), RemoteHLSSubtitleProxy.maxProgramDurationSeconds)
        self.defaultHeaders = defaultHeaders; self.mediaURL = mediaURL; self.vttFillWaitSeconds = vttFillWaitSeconds
        self.stores = tracks.map { _ in NativeSubtitleCueStore() }
    }

    func setMasterPlaylistBody(_ body: String) { staticMasterPlaylistBody = body }
    func setVariantPlaylistBody(_ body: String) { staticVariantPlaylistBody = body }
    func setResumeWarm(_ gate: RemoteHLSResumeWarm.Gate) { resumeWarm = gate }

    func servedVariantPlaylist(userAgent: String?) -> String? {
        guard let body = staticVariantPlaylistBody else { return nil }
        resumeWarm?.passThrough(userAgent: userAgent)
        anchorCond.lock()
        if let userAgent { servedUserAgent = userAgent }
        variantServed = true; releaseAnchorIfNeededLocked()
        anchorCond.unlock()
        return body
    }

    static func renditions(for tracks: [Track]) -> [RemoteHLSMasterRewrite.Rendition] {
        tracks.enumerated().map { ordinal, track in
            RemoteHLSMasterRewrite.Rendition(
                ordinal: ordinal, name: track.source.makeTrackInfo(id: track.externalID, fallbackNumber: ordinal + 1).name,
                language: track.source.language, isForced: track.source.isForced, isSDH: track.source.isHearingImpaired)
        }
    }

    func startFill(holdingUnpicked: Bool = false) {
        fillQueue.start(Self.fillJobs(tracks: tracks, stores: stores, defaultHeaders: defaultHeaders, mediaURL: mediaURL),
                        holdingUnpicked: holdingUnpicked)
    }

    func cancelFill() {
        fillQueue.cancel(); resumeWarm?.cancel()
        anchorCond.lock()
        let probe = anchorTask
        anchorTask = nil; heldAnchorProbe = nil; timestampAnchor = .unprobed
        anchorCond.broadcast()
        anchorCond.unlock()
        probe?.cancel()
    }

    func startTimestampAnchorProbe(whenReady: Bool = false, _ probe: @escaping @Sendable () async -> Double?) {
        anchorCond.lock(); defer { anchorCond.unlock() }
        timestampAnchor = .probing
        if whenReady && !ready { heldAnchorProbe = probe; releaseAnchorIfNeededLocked() }
        else { launchAnchorProbeLocked(probe) }
    }

    private func releaseAnchorIfNeededLocked() {
        guard ready || (variantServed && anchorRequested), let probe = heldAnchorProbe else { return }
        heldAnchorProbe = nil; launchAnchorProbeLocked(probe)
    }

    private func launchAnchorProbeLocked(_ probe: @escaping @Sendable () async -> Double?) {
        anchorTask = BlockingWork.detached(priority: .utility) { [weak self] in
            let anchor = await probe()
            guard !Task.isCancelled else { return }
            self?.resolveTimestampAnchor(anchor)
        }
    }

    private func resolveTimestampAnchor(_ anchor: Double?) {
        anchorCond.lock(); timestampAnchor = .resolved(anchor); anchorCond.broadcast(); anchorCond.unlock()
    }

    private func currentAnchorTask() -> Task<Void, Never>? {
        anchorCond.lock(); defer { anchorCond.unlock() }
        return anchorTask
    }

    func awaitTimestampAnchor() async {
        await currentAnchorTask()?.value
    }

    private func anchorSnapshotLocked() -> (pending: Bool, held: Bool, seconds: Double?) {
        anchorRequested = true; releaseAnchorIfNeededLocked()
        switch timestampAnchor {
        case .unprobed: return (false, false, nil)
        case .probing: return (true, heldAnchorProbe != nil, nil)
        case .resolved(let seconds): return (false, false, seconds)
        }
    }

    func prioritizeFill(ordinal: Int) { if ordinal >= 0, ordinal < stores.count { fillQueue.prioritize(stores[ordinal]) } }

    func releaseHeldFills() {
        anchorCond.lock(); ready = true; releaseAnchorIfNeededLocked(); anchorCond.broadcast(); anchorCond.unlock()
        fillQueue.releaseHeld()
    }

    func ordinal(forExternalID id: Int) -> Int? { tracks.firstIndex { $0.externalID == id } }
    func renditionWasRefused(ordinal: Int) -> Bool { ordinal >= 0 && ordinal < stores.count ? stores[ordinal].wasRefusedWhilePending : false }

    func renditionServe(ordinal: Int) -> NativeSubtitleCueStore.WholeProgramServe? {
        guard ordinal >= 0, ordinal < stores.count else { return nil }
        let serve = stores[ordinal].wholeProgramServe
        if serve == .complete {
            anchorCond.lock(); let pending = anchorSnapshotLocked().pending; anchorCond.unlock()
            if pending { return .retryLater }
        }
        return serve
    }

    func awaitFill() async { await fillQueue.awaitIdle() }
    var isFillFinished: Bool { stores.allSatisfy(\.isFinished) }
    func allCueStarts() -> [(start: Double, text: String)] { stores.flatMap { $0.allCues().map { (start: $0.start, text: $0.text) } } }

    static func fillJobs(tracks: [Track], stores: [NativeSubtitleCueStore],
                         defaultHeaders: [String: String], mediaURL: URL?) -> [AetherEngine.ExternalSubtitleFillJob] {
        struct Key: Hashable { let url: URL, headers: [String: String], authorizationID: ObjectIdentifier? }
        var authByKey: [Key: HTTPRequestAuthorization] = [:], seqByKey: [Key: Bool] = [:]
        var order: [Key] = [], targetsByKey: [Key: [AetherEngine.ExternalSubtitleFillJob.Target]] = [:], hintByKey: [Key: String] = [:]
        for (ordinal, track) in tracks.enumerated() where ordinal < stores.count {
            stores[ordinal].setExternalTimelineOffsetSeconds(track.source.nativeTimelineOffsetSeconds)
            let key = Key(url: track.source.url,
                          headers: AetherEngine.resolvedSubtitleHeaders(for: track.source.url, explicit: track.source.httpHeaders,
                                                                        mediaURL: mediaURL, mediaHeaders: defaultHeaders),
                          authorizationID: track.source.httpRequestAuthorization.map(ObjectIdentifier.init))
            authByKey[key] = track.source.httpRequestAuthorization
            seqByKey[key] = (seqByKey[key] ?? true) && track.source.readsSequentially
            if targetsByKey[key] == nil { order.append(key) }
            targetsByKey[key, default: []].append(.init(streamIndex: track.source.sourceStreamIndex, store: stores[ordinal], language: track.source.language))
            if hintByKey[key] == nil, let hint = track.source.formatHint { hintByKey[key] = hint }
        }
        return order.map {
            AetherEngine.ExternalSubtitleFillJob(url: $0.url, headers: $0.headers, httpRequestAuthorization: authByKey[$0],
                                                 targets: targetsByKey[$0] ?? [], sequentialSource: seqByKey[$0] ?? false, formatHint: hintByKey[$0])
        }
    }

    // MARK: - HLSSegmentProvider

    func initSegment() -> Data? { nil }
    func mediaSegment(at index: Int) -> Data? { nil }
    var segmentCount: Int { 0 }
    func notePlaylistBuild() -> (visibleCount: Int, firstVisible: Int, refreshCounter: Int, endlistAdded: Bool, discontinuitySequence: Int) { (1, 0, 0, true, 0) }
    func segmentDuration(at index: Int) -> Double { programDuration }
    var playlistType: HLSPlaylistType { .vod }
    var nativeSubtitleWholeProgram: Bool { true }
    var nativeSubtitleRenditions: [(ordinal: Int, language: String?, name: String, isForced: Bool)] { [] }

    func nativeSubtitleVTT(ordinal: Int, segmentIndex: Int) -> NativeSubtitleVTTResponse {
        guard ordinal >= 0, ordinal < stores.count, segmentIndex == 0 else { return .missing }
        let store = stores[ordinal]
        switch store.wholeProgramServe {
        case .retryLater: store.noteRefusedWhilePending(); return .missing
        case .waitForReader: return .pending
        case .failedFill: store.noteServed(); return .ready(WebVTTBuilder.body(cues: []))
        case .complete: break
        }
        let deadline = Date().addingTimeInterval(vttFillWaitSeconds)
        anchorCond.lock()
        var anchor = anchorSnapshotLocked()
        while anchor.pending {
            if anchor.held { anchorCond.unlock(); store.noteRefusedWhilePending(); return .pending }
            if !anchorCond.wait(until: deadline) { anchor = anchorSnapshotLocked(); break }
            anchor = anchorSnapshotLocked()
        }
        anchorCond.unlock()
        store.noteServed()
        if anchor.pending {
            EngineLog.emitLazy("[AetherEngine] #316: subs_\(ordinal) served before the timestamp probe answered, cue time 0 stays at timestamp 0", category: .engine)
        }
        return .ready(WebVTTBuilder.body(cues: store.allCues(), timestampAnchorSeconds: anchor.seconds))
    }
}

// MARK: - Subtitle & Relay Proxy (#316, AE#495, AE#1122, AE#1196)

enum RemoteHLSSubtitleProxy {
    struct Prepared {
        let server: HLSLocalServer, provider: RemoteHLSSubtitleProvider?, masterURL: URL
        var renditionNames: [String] = []
        var servesSubtitleRenditions: Bool { provider != nil }
        func tearDown() { provider?.cancelFill(); server.stop(); server.relay?.stop() }
    }

    enum Refusal: Error, Equatable { case fetchFailed(String), notVOD, unusablePlaylist(String), serverUnavailable(String) }
    struct FetchedPlaylist { let body: String, url: URL, setsCookie: Bool }
    struct Program { let playlist: HLSMediaPlaylist, body: String, url: URL, namedURL: URL, variantCount: Int, setsCookie: Bool }

    static let budgetSeconds: TimeInterval = 5
    static let maxProgramDurationSeconds: Double = MediaDurationCeiling.seconds
    private static let maximumPlaylistBytes = 2 * 1024 * 1024

    static func prepare(originURL: URL, tracks: [RemoteHLSSubtitleProvider.Track], httpHeaders: [String: String],
                        needsRelay: Bool, httpRequestAuthorization: HTTPRequestAuthorization? = nil,
                        timelineOrigin: Double? = nil, resumeAt startPosition: Double? = nil,
                        budgetSeconds: TimeInterval = budgetSeconds,
                        resumeWarmWaitSeconds: TimeInterval = RemoteHLSResumeWarm.waitSeconds, proxied: Bool = false) async -> Prepared? {
        let needsRelay = needsRelay || httpRequestAuthorization != nil
        guard !Task.isCancelled, !tracks.isEmpty || needsRelay else { return nil }
        if !tracks.isEmpty {
            do {
                let prepared = try await build(
                    originURL: originURL, tracks: tracks, httpHeaders: httpHeaders, needsRelay: needsRelay,
                    httpRequestAuthorization: httpRequestAuthorization, timelineOrigin: timelineOrigin,
                    startPosition: startPosition, budgetSeconds: budgetSeconds, resumeWarmWaitSeconds: resumeWarmWaitSeconds)
                EngineLog.emitLazy("[AetherEngine] #316: serving \(tracks.count) external subtitle rendition(s) over a rewritten master at \(prepared.masterURL.absoluteString), media \(needsRelay ? "comes back through the AE#495 relay" : "stays at the origin")", category: .engine)
                return prepared
            } catch {
                EngineLog.emitLazy("[AetherEngine] #316: no subtitle renditions on this remote-HLS source (\(reason(error))), the declared sidecars stay host-overlay only", category: .engine)
            }
        }
        guard needsRelay, !Task.isCancelled else { return nil }
        return relayOnly(originURL: originURL, httpHeaders: httpHeaders,
                         httpRequestAuthorization: httpRequestAuthorization, timelineOrigin: timelineOrigin, proxied: proxied)
    }

    private static func relayOnly(originURL: URL, httpHeaders: [String: String], httpRequestAuthorization: HTTPRequestAuthorization?,
                                  timelineOrigin: Double?, proxied: Bool) -> Prepared? {
        let relay = HLSOriginRelay(authorization: httpRequestAuthorization, timelineOrigin: timelineOrigin)
        relay.grantCredentials(to: originURL, httpHeaders: httpHeaders)
        let server = HLSLocalServer(relay: relay)
        do { try server.start() } catch { EngineLog.emitLazy("[AetherEngine] remote HLS relay did not start (\(error))", category: .engine); relay.stop(); return nil }
        guard let entry = server.relayURL(for: originURL) else { server.stop(); relay.stop(); return nil }
        EngineLog.emitLazy(proxied
            ? "[AetherEngine] AE#1196: routing \(originURL.host ?? "the origin") through the relay so the requests carry the host's proxy configurations"
            : "[AetherEngine] AE#495: routing \(originURL.host ?? "the origin") through the relay so the handshake runs where the evaluator is asked", category: .engine)
        return Prepared(server: server, provider: nil, masterURL: entry)
    }

    private static func reason(_ error: Error) -> String {
        switch error {
        case Refusal.fetchFailed(let detail): return "playlist fetch failed: \(detail)"
        case Refusal.notVOD: return "no EXT-X-ENDLIST, so not a finished program"
        case Refusal.unusablePlaylist(let detail): return "unusable playlist: \(detail)"
        case Refusal.serverUnavailable(let detail): return "loopback origin unavailable: \(detail)"
        case RemoteHLSMasterRewrite.Refusal.notAPlaylist: return "origin did not answer with a playlist"
        case RemoteHLSMasterRewrite.Refusal.masterWithoutVariants: return "master declares no variant URI"
        case RemoteHLSMasterRewrite.Refusal.noRenditions: return "nothing declared to inject"
        default: return "\(error)"
        }
    }

    private static func build(originURL: URL, tracks: [RemoteHLSSubtitleProvider.Track], httpHeaders: [String: String],
                              needsRelay: Bool, httpRequestAuthorization: HTTPRequestAuthorization?, timelineOrigin: Double?,
                              startPosition: Double?, budgetSeconds: TimeInterval, resumeWarmWaitSeconds: TimeInterval) async throws -> Prepared {
        let session = RemoteHLSHTTP.makeSession(requestTimeout: budgetSeconds / 2, resourceTimeout: budgetSeconds)
        defer { session.finishTasksAndInvalidate() }
        let preflightRelay = httpRequestAuthorization.map {
            HLSOriginRelay(authorization: $0, authorizationTimeout: budgetSeconds,
                           resourceTimeout: budgetSeconds, deadline: Date().addingTimeInterval(budgetSeconds))
        }
        defer { preflightRelay?.stop() }
        let credentials = CredentialScope(headers: httpHeaders, anchor: originURL)
        let fetched = try await fetchPlaylist(originURL, session: session, headers: httpHeaders, relay: preflightRelay)
        let (body, finalURL) = (fetched.body, fetched.url)
        let parsed = try parse(body)
        let program = try await resolveProgram(of: parsed, fetched: fetched, session: session, credentials: credentials, relay: preflightRelay)
        let duration = try sumSegmentDurations(program.playlist.segments)
        try Task.checkCancellation()

        let rewriteBase: URL
        if case .media = parsed, !needsRelay { rewriteBase = originURL } else { rewriteBase = finalURL }
        let redirected = rewriteBase != finalURL || program.namedURL != program.url
        let canServeVariant = !needsRelay && !program.setsCookie && !redirected && !program.body.contains("#EXT-X-DEFINE:")
        let servedVariant = canServeVariant ? RemoteHLSMasterRewrite.ServedVariant(originURL: program.namedURL, localURI: RemoteHLSMasterRewrite.servedVariantURI) : nil
        let rewritten = try RemoteHLSMasterRewrite.rewriteDeclaringNames(
            originPlaylist: body, originURL: rewriteBase,
            renditions: RemoteHLSSubtitleProvider.renditions(for: tracks), servedVariant: servedVariant)
        let provider = RemoteHLSSubtitleProvider(tracks: tracks, masterBody: rewritten.master,
                                                 programDuration: duration + (timelineOrigin ?? 0),
                                                 defaultHeaders: httpHeaders, mediaURL: originURL)
        if servedVariant != nil, !rewritten.servesVariant {
            EngineLog.emitLazy("[AetherEngine] AE#1122: no variant line in the master matched the fetched variant, so AVPlayer fetches it from the origin and there is no resume warm", category: .engine)
        }
        if rewritten.servesVariant {
            provider.setVariantPlaylistBody(RemoteHLSMasterRewrite.absolutizedMediaPlaylist(program.body, against: program.url))
            if let target = RemoteHLSResumeWarm.target(startPosition: startPosition, playlist: program.playlist,
                                                       playlistURL: program.url, variantCount: program.variantCount) {
                provider.setResumeWarm(RemoteHLSResumeWarm.Gate(target: target, headers: credentials.headers(for: target.url),
                                                                startPosition: startPosition ?? 0, waitSeconds: resumeWarmWaitSeconds))
            }
        }
        let relay = needsRelay ? HLSOriginRelay(authorization: httpRequestAuthorization, timelineOrigin: timelineOrigin) : nil
        relay?.grantCredentials(to: originURL, httpHeaders: httpHeaders); relay?.allow(finalURL)
        let server = HLSLocalServer(provider: provider, relay: relay)
        do { try server.start() } catch { relay?.stop(); throw Refusal.serverUnavailable("\(error)") }
        guard let masterURL = server.playlistURL else { server.stop(); relay?.stop(); throw Refusal.serverUnavailable("no playlist URL after start") }
        if let relay {
            provider.setMasterPlaylistBody(relay.rewritePlaylist(
                rewritten.master, relativeTo: finalURL, port: server.port, token: server.pathToken, absoluteOnly: true))
        }
        provider.startFill(holdingUnpicked: true)
        if let target = RemoteHLSTimestampAnchor.target(mediaPlaylistBody: program.body, media: program.playlist, at: program.url,
                                                        startPosition: startPosition, timelineOrigin: timelineOrigin) {
            let waitForPlayer = !needsRelay && program.playlist.hasMap
            provider.startTimestampAnchorProbe(whenReady: waitForPlayer) { [weak provider] in
                await RemoteHLSTimestampAnchor.probe(target, credentials: credentials, authorization: httpRequestAuthorization,
                                                     userAgent: waitForPlayer ? provider?.variantUserAgent : nil)
            }
        }
        return Prepared(server: server, provider: provider, masterURL: masterURL, renditionNames: rewritten.renditionNames)
    }

    private static func fetchPlaylist(_ url: URL, session: URLSession, headers: [String: String], relay: HLSOriginRelay?) async throws -> FetchedPlaylist {
        if let relay {
            let (body, finalURL) = try await relay.fetchPlaylist(url, headers: headers, maximumBytes: maximumPlaylistBytes)
            return FetchedPlaylist(body: body, url: finalURL, setsCookie: false)
        }
        var request = URLRequest(engineURL: url)
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        let data: Data, response: URLResponse
        do { (data, response) = try await BoundedPlaylistFetch.data(for: request, session: session, limit: maximumPlaylistBytes) }
        catch { throw Refusal.fetchFailed("\(error)") }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { throw Refusal.fetchFailed("HTTP \(http.statusCode)") }
        guard let body = String(data: data, encoding: .utf8) else { throw Refusal.fetchFailed("body is not UTF-8") }
        return FetchedPlaylist(body: body, url: response.url ?? url,
                               setsCookie: (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Set-Cookie") != nil)
    }

    private static func parse(_ body: String) throws -> HLSPlaylist {
        do { return try HLSPlaylistParser.parse(body) } catch { throw Refusal.unusablePlaylist("\(error)") }
    }

    private static func resolveProgram(of playlist: HLSPlaylist, fetched: FetchedPlaylist, session: URLSession,
                                       credentials: CredentialScope, relay: HLSOriginRelay?) async throws -> Program {
        let url = fetched.url
        switch playlist {
        case .media(let media):
            guard media.hasEndList else { throw Refusal.notVOD }
            return Program(playlist: media, body: fetched.body, url: url, namedURL: url, variantCount: 1, setsCookie: fetched.setsCookie)
        case .master(let master):
            guard let variant = master.variants.first,
                  let variantURL = HLSPlaylistParser.resolve(uri: variant.uri, against: url) else {
                throw Refusal.unusablePlaylist("master declares no resolvable variant")
            }
            let fetchedVariant = try await fetchPlaylist(variantURL, session: session,
                                                         headers: credentials.headers(for: variantURL), relay: relay)
            guard case .media(let media) = try parse(fetchedVariant.body) else { throw Refusal.unusablePlaylist("variant is not a media playlist") }
            guard media.hasEndList else { throw Refusal.notVOD }
            return Program(playlist: media, body: fetchedVariant.body, url: fetchedVariant.url, namedURL: variantURL,
                           variantCount: master.variants.count, setsCookie: fetchedVariant.setsCookie)
        }
    }

    static func sumSegmentDurations(_ segments: [HLSMediaSegment]) throws -> Double {
        var total = 0.0
        for segment in segments {
            guard segment.duration.isFinite, segment.duration >= 0 else { throw Refusal.unusablePlaylist("EXTINF is not a finite, non-negative duration") }
            total += segment.duration
        }
        guard total.isFinite, total <= maxProgramDurationSeconds else { throw Refusal.unusablePlaylist("program duration exceeds \(maxProgramDurationSeconds)s") }
        return total
    }
}
