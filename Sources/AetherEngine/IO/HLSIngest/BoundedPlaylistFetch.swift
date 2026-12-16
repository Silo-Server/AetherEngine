import Foundation

/// Reads a playlist body with its size cap enforced while arriving (audit NET-10).
enum BoundedPlaylistFetch {
    static func data(
        for request: URLRequest, session: URLSession, limit: Int, mergesIsolatedCookieJar: Bool = false
    ) async throws -> (Data, URLResponse) {
        do {
            return try await BoundedFetch.data(for: request, session: session, limit: limit,
                                               role: .hlsPlaylist, mergesIsolatedCookieJar: mergesIsolatedCookieJar)
        } catch let error as BoundedFetch.Exceeded {
            throw HLSIngestError.playlistInvalid(reason: "playlist exceeds \(error.limit) bytes")
        }
    }
}

/// Bounded HTTP body fetch for playlists, AES keys, segments, and WebVTT sidecars (NET-112/113).
enum BoundedFetch {
    struct Exceeded: Error, Equatable { let limit: Int }
    static let keyLimit = 64, webVTTSegmentLimit = 1024 * 1024
    /// 20 MB/s of segment duration clamped to [32 MiB, 256 MiB] for UHD remux HLS segments.
    static func segmentLimit(forDuration seconds: Double) -> Int {
        let floor = 32.0 * 1024 * 1024, ceiling = 256.0 * 1024 * 1024
        return (seconds.isFinite && seconds > 0) ? Int(min(ceiling, max(floor, seconds * 20_000_000))) : Int(floor)
    }
    private static func makeFetch(
        for request: URLRequest, limit: Int, role: SourceNetworkDiagnostics.Role, mergesIsolatedCookieJar: Bool = false
    ) -> BoundedHTTPFetch {
        BoundedHTTPFetch(
            limitPolicy: .reject(limit), role: role, diagnosticContext: SourceNetworkDiagnostics.context(for: request),
            mergesIsolatedCookieJar: mergesIsolatedCookieJar,
            onResponse: { _, r in (200..<300).contains((r as? HTTPURLResponse)?.statusCode ?? -1) ? .allow() : .cancel(markRefused: true) })
    }
    private static func unwrap(_ result: BoundedHTTPFetch.Result?, limit: Int) throws -> (Data, URLResponse) {
        guard let result else { throw URLError(.badServerResponse) }
        if result.exceeded { throw Exceeded(limit: limit) }
        if result.refused { guard let r = result.response else { throw URLError(.badServerResponse) }; return (Data(), r) }
        if let error = result.error { throw error }
        guard let response = result.response else { throw URLError(.badServerResponse) }
        return (result.data, response)
    }
    static func blockingData(
        for request: URLRequest, session: URLSession, limit: Int, role: SourceNetworkDiagnostics.Role = .boundedBody
    ) throws -> (Data, URLResponse) {
        try unwrap(makeFetch(for: request, limit: limit, role: role).runBlocking(request: request, session: session), limit: limit)
    }
    static func data(
        for request: URLRequest, session: URLSession, limit: Int,
        role: SourceNetworkDiagnostics.Role = .boundedBody, mergesIsolatedCookieJar: Bool = false
    ) async throws -> (Data, URLResponse) {
        try unwrap(await makeFetch(for: request, limit: limit, role: role, mergesIsolatedCookieJar: mergesIsolatedCookieJar)
            .run(request: request, session: session), limit: limit)
    }
}
