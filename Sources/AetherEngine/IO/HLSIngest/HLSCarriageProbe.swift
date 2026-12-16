import Foundation

/// AE#293/296: two-stage live HLS video carriage probe (playlists first, optional segment head PMT second).
enum HLSCarriageProbe {
    static let maximumPlaylistBytes = 2 * 1024 * 1024, maximumSegmentHeadBytes = 128 * 1024, segmentHeadChunkBytes = 188 * 32

    private static let sharedSession = EngineNetwork.SharedSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10; config.timeoutIntervalForResource = 30
        return URLSession(configuration: EngineNetwork.configure(config), delegate: EngineTLS.sessionDelegate, delegateQueue: nil)
    }

    enum PlaylistEvidence: Equatable {
        case settled(MPEGTransportStreamCodecProbe.Verdict)
        case needsSegmentHead(URL, key: SegmentKey?)
    }
    struct SegmentKey: Equatable { let url: URL, iv: Data }

    static func classifyFromPlaylists(
        playlistURL: URL, httpHeaders: [String: String], advertisesFragmentedMP4OnlyVideo: Bool, session: URLSession? = nil
    ) async -> PlaylistEvidence {
        let (session, lease) = sharedSession.session(or: session); defer { withExtendedLifetime(lease) {} }
        do {
            return try await resolveFirstSegment(
                playlistURL: playlistURL, httpHeaders: httpHeaders,
                advertisesFragmentedMP4OnlyVideo: advertisesFragmentedMP4OnlyVideo, session: session)
        } catch {
            EngineLog.emitLazy("[HLSCarriageProbe] carriage probe inconclusive: \(EngineLog.summary(of: error))", category: .engine)
            return .settled(.inconclusive)
        }
    }

    static func classifyDeferredSegmentHead(
        url: URL, key: SegmentKey? = nil, httpHeaders: [String: String], credentialOrigin: URL, session: URLSession? = nil
    ) async -> MPEGTransportStreamCodecProbe.Verdict {
        let (session, lease) = sharedSession.session(or: session); defer { withExtendedLifetime(lease) {} }
        do {
            var decryption: (key: Data, iv: Data)?
            if let key {
                let keyHeaders = RedirectHeaderPolicy.scoped(httpHeaders, grantedFor: credentialOrigin, sentTo: key.url)
                decryption = (try await HLSIngestCore.fetchKey(key.url, headers: keyHeaders, session: session, diagnosticContext: SourceNetworkDiagnostics.context), key.iv)
            }
            return try await classifySegmentHead(
                url: url, httpHeaders: RedirectHeaderPolicy.scoped(httpHeaders, grantedFor: credentialOrigin, sentTo: url),
                session: session, decryption: decryption)
        } catch {
            EngineLog.emitLazy("[HLSCarriageProbe] carriage probe inconclusive: \(EngineLog.summary(of: error))", category: .engine)
            return .inconclusive
        }
    }

    static func classifyLiveCarriage(
        playlistURL: URL, httpHeaders: [String: String], advertisesFragmentedMP4OnlyVideo: Bool = false, session: URLSession? = nil
    ) async -> MPEGTransportStreamCodecProbe.Verdict {
        switch await classifyFromPlaylists(
            playlistURL: playlistURL, httpHeaders: httpHeaders,
            advertisesFragmentedMP4OnlyVideo: advertisesFragmentedMP4OnlyVideo, session: session) {
        case .settled(let verdict): return verdict
        case .needsSegmentHead(let url, let key):
            return await classifyDeferredSegmentHead(url: url, key: key, httpHeaders: httpHeaders, credentialOrigin: playlistURL, session: session)
        }
    }

    /// Inspect every 32 TS packets so a slow or broken tail cannot hide a definitive PMT.
    static func classifySegmentHead(
        url: URL, httpHeaders: [String: String], session: URLSession, decryption: (key: Data, iv: Data)? = nil,
        diagnosticContext: SourceNetworkDiagnostics.Context? = SourceNetworkDiagnostics.context
    ) async throws -> MPEGTransportStreamCodecProbe.Verdict {
        func classify(_ data: Data) -> MPEGTransportStreamCodecProbe.Verdict {
            guard let decryption else { return MPEGTransportStreamCodecProbe.classify(data) }
            let plain = HLSSegmentDecryptor.decryptAES128CBCHead(data, key: decryption.key, iv: decryption.iv)
            return MPEGTransportStreamCodecProbe.classify(plain ?? Data())
        }
        var nextCheck = segmentHeadChunkBytes
        var settled: MPEGTransportStreamCodecProbe.Verdict?
        var request = HLSIngestCore.makeRequest(url, headers: httpHeaders, diagnosticContext: diagnosticContext)
        request.setValue("bytes=0-\(maximumSegmentHeadBytes - 1)", forHTTPHeaderField: "Range")
        let fetch = BoundedHTTPFetch(
            limitPolicy: .clamp(maximumSegmentHeadBytes, cancelOnOvershoot: true), role: .hlsSegment,
            diagnosticContext: SourceNetworkDiagnostics.context(for: request),
            onResponse: { _, r in
                let s = (r as? HTTPURLResponse)?.statusCode ?? -1
                return (s == 200 || s == 206)
                    ? .allow(reserve: segmentHeadChunkBytes, limit: maximumSegmentHeadBytes, cancelAtLimit: true)
                    : .cancel(markRefused: true)
            },
            stopAtPrefix: { data in
                while data.count >= nextCheck {
                    let verdict = classify(data.prefix(nextCheck))
                    if verdict != .inconclusive {
                        settled = verdict
                        return true
                    }
                    nextCheck += segmentHeadChunkBytes
                }
                return false
            })
        let result = await fetch.run(request: request, session: session)
        if result.refused { throw HLSIngestError.playlistUnreachable(status: result.httpResponse?.statusCode ?? -1) }
        if let settled { return settled }
        if !result.truncated, let error = result.error { throw error }
        guard !result.data.isEmpty else { throw HLSIngestError.unsupportedSegmentFormat }
        return classify(result.data)
    }

    private static func resolveFirstSegment(
        playlistURL: URL, httpHeaders: [String: String], advertisesFragmentedMP4OnlyVideo: Bool, session: URLSession
    ) async throws -> PlaylistEvidence {
        func fetch(_ url: URL) async throws -> (HLSPlaylist, URL) {
            try await HLSIngestCore.fetchPlaylist(
                url, headers: RedirectHeaderPolicy.scoped(httpHeaders, grantedFor: playlistURL, sentTo: url),
                session: session, limit: maximumPlaylistBytes, diagnosticContext: SourceNetworkDiagnostics.context)
        }
        let (root, rootURL) = try await fetch(playlistURL)
        let media: HLSMediaPlaylist, mediaURL: URL
        switch root {
        case .media(let value): (media, mediaURL) = (value, rootURL)
        case .master(let master):
            guard let best = master.variants.max(by: { $0.bandwidth < $1.bandwidth }),
                  let variantURL = HLSPlaylistParser.resolve(uri: best.uri, against: rootURL) else { return .settled(.inconclusive) }
            let (selected, selectedURL) = try await fetch(variantURL)
            guard case .media(let value) = selected else { return .settled(.inconclusive) }
            (media, mediaURL) = (value, selectedURL)
        }
        guard !media.hasMap else { return .settled(.otherCarriage) }
        if advertisesFragmentedMP4OnlyVideo, !media.hasUnsupportedEncryption, !media.segments.isEmpty { return .settled(.hevcInMPEGTS) }
        guard let first = media.segments.first, !media.hasUnsupportedEncryption,
              let segmentURL = HLSPlaylistParser.resolve(uri: first.uri, against: mediaURL) else { return .settled(.inconclusive) }
        guard let crypt = first.crypt else { return .needsSegmentHead(segmentURL, key: nil) }
        guard first.byteRange == nil, let keyURL = HLSPlaylistParser.resolve(uri: crypt.keyURI, against: mediaURL) else { return .settled(.inconclusive) }
        return .needsSegmentHead(segmentURL, key: SegmentKey(url: keyURL, iv: crypt.iv))
    }
}
