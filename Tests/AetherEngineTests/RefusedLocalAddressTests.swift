import Foundation
import Testing
@testable import AetherEngine

/// A content blocker's URL filter can refuse one segment's address. It refuses the same one on every retry.
@Suite("Refused local address")
struct RefusedLocalAddressTests {
    private func makeServer(isLive: Bool) throws -> (HLSLocalServer, SegmentCache, VideoSegmentProvider) {
        let cache = SegmentCache(forwardWindow: 32, backwardWindow: 32)
        let provider = VideoSegmentProvider(cache: cache, segments: isLive ? [] : (0..<4).map { .init(startPts: Int64($0) * 2, endPts: Int64($0 + 1) * 2, startSeconds: Double($0) * 2, durationSeconds: 2) },
            codecsString: "avc1.64002A", supplementalCodecs: nil, resolution: (1920, 1080), videoRange: .sdr,
            frameRate: 25, hdcpLevel: nil, sourceBitrate: 4_000_000, isLive: isLive)
        for index in 0..<4 { _ = cache.store(index: index, data: Data("segment \(index)".utf8)) }
        let server = HLSLocalServer(provider: provider)
        try server.start()
        return (server, cache, provider)
    }

    @Test("Every address of a film changes and still serves the same bytes", .timeLimit(.minutes(1)))
    func freshAddressServesTheFilm() async throws {
        let (server, cache, provider) = try makeServer(isLive: false)
        defer { withExtendedLifetime(provider) { server.stop(); cache.close() } }
        let first = try #require(server.playlistURL)
        let second = try #require(server.freshAddress(for: first))
        let third = try #require(server.freshAddress(for: second))
        #expect(Set([first, second, third]).count == 3)
        let client = URLSession(configuration: .ephemeral)
        defer { client.invalidateAndCancel() }
        for playlist in [first, second, third] {
            let segment = playlist.deletingLastPathComponent().appendingPathComponent("seg2.mp4")
            let (_, answer) = try await client.data(from: playlist)
            #expect((answer as? HTTPURLResponse)?.statusCode == 200)
            let (body, _) = try await client.data(from: segment)
            #expect(String(decoding: body, as: UTF8.self) == "segment 2")
        }
    }

    @Test("Live and foreign addresses stay as they are")
    func onlyItsOwnFilms() throws {
        let (live, liveCache, liveProvider) = try makeServer(isLive: true)
        defer { withExtendedLifetime(liveProvider) { live.stop(); liveCache.close() } }
        #expect(live.freshAddress(for: try #require(live.playlistURL)) == nil)
        let (film, filmCache, filmProvider) = try makeServer(isLive: false)
        defer { withExtendedLifetime(filmProvider) { film.stop(); filmCache.close() } }
        #expect(film.freshAddress(for: try #require(URL(string: "https://example.com/master.m3u8"))) == nil)
    }

    /// The engine still knows the last position of the film before this one.
    @Test("A film refused before its first frame is asked for at its own start")
    @MainActor func startsWhereItWasAskedTo() throws {
        let host = NativeAVPlayerHost()
        defer { host.tearDown() }
        host.load(url: try #require(URL(string: "http://127.0.0.1:1/master.m3u8")), startPosition: 1_200, inPlaceSwap: true, contract: .init())
        #expect(host.pendingMountPosition == 1_200)
        #expect(AetherEngine.recoveryAnchorPosition(frozenPosition: 3_000, pendingSeekTarget: host.pendingMountPosition, currentRendered: 3_000) == 1_200)
    }

    @Test("Only a refusal counts, not a server that is away")
    func tellsARefusalFromOtherErrors() {
        #expect(NativeAVPlayerHost.isRefusedAddress(code: -1008, domain: NSURLErrorDomain))
        #expect(!NativeAVPlayerHost.isRefusedAddress(code: -1004, domain: NSURLErrorDomain))
        #expect(!NativeAVPlayerHost.isRefusedAddress(code: -1008, domain: "CoreMediaErrorDomain"))
    }
}
