import AVFoundation
import Combine
import Testing
@testable import AetherEngine

@MainActor
@Suite(.timeLimit(.minutes(3)))
struct RemoteHLSMasterRejectionTests {
    private func refuse(_ engine: AetherEngine) {
        guard let item = engine.nativeHost?.currentPlayerItem else {
            Issue.record("Missing server HLS item")
            return
        }
        let error = NSError(domain: AVFoundationErrorDomain, code: -11868)
        for _ in 0..<2 {
            NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: item,
                                            userInfo: [AVPlayerItemFailedToPlayToEndTimeErrorKey: error])
        }
        #expect(engine.failureDisposition(of: item, event: .failedToPlayToEnd) == .surfaced)
        #expect(engine.nativeHost?.currentPlayerItem === item)
    }

    enum Reaction: CaseIterable { case none, stop, replace }

    @Test("An unhandled refusal reaches the original deadline, unless the item has gone",
          arguments: Reaction.allCases)
    func refusalBackstop(_ reaction: Reaction) async throws {
        // load returns at mount. AVPlayer can still be opening the file until readiness.
        let next = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
        if reaction == .replace {
            try await BlockingWork.detached { try DASHFixture.nativeVideo.write(to: next) }.value
        }
        defer { if reaction == .replace { try? FileManager.default.removeItem(at: next) } }
        let engine = try AetherEngine()
        let errors = ProbeTestBox<[PlaybackErrorKind]>([])
        let sink = engine.$errorInfo.compactMap { $0 }.sink { info in errors.update { $0.append(info.kind) } }
        defer { sink.cancel(); engine.stop() }
        let host = NativeAVPlayerHost()
        engine.nativeHost = host
        let url = URL(string: "http://127.0.0.1:9/master.m3u8")!
        let options = LoadOptions(nativeRemoteHLS: true, autoplay: false)
        var elapsed = 0.0
        let normalTick = host.waitForReadinessTick
        host.waitForReadinessTick = { [weak engine] seconds in
            elapsed += seconds
            guard elapsed == 45, let engine else { return }
            #expect(errors.value == [.masterPlaylistRejected])
            switch reaction {
            case .none: break
            case .stop: engine.stop()
            case .replace:
                do {
                    // The replacement load cancels the old clock's task.
                    try await Task { @MainActor in
                        _ = try await engine.load(url: next, options: options)
                    }.value
                } catch { Issue.record(error) }
            }
        }
        try await engine.loadRemoteHLS(url: url, options: options)
        let deadline = try #require(host.readinessDeadlineForTesting)
        host.waitForReadinessTick = normalTick
        refuse(engine)
        #expect(errors.value == [.masterPlaylistRejected])
        await deadline.value
        if reaction == .replace {
            try await waitFor { engine.isSessionReady || engine.errorInfo != nil }
            #expect(engine.isSessionReady)
        }
        #expect(elapsed == 45)
        #expect(errors.value == (reaction == .none
            ? [.masterPlaylistRejected, .noPlayableTrackWithinBudget] : [.masterPlaylistRejected]))
    }

    @Test("A refused master is reported once at a paused resume, during or after mount",
          arguments: [true, false], [true, false])
    func rejectedMaster(provisional: Bool, relayed: Bool) async throws {
        let engine = try AetherEngine()
        let errors = ProbeTestBox<[PlaybackErrorInfo]>([])
        let sink = engine.$errorInfo.compactMap { $0 }.sink { info in errors.update { $0.append(info) } }
        defer { sink.cancel(); engine.stop() }
        if provisional {
            engine.nativeAudioSessionActivationEnabled = true
            engine.nativeAudioActivationForTesting = { [weak engine] in
                if let engine { refuse(engine) }
            }
        }
        let auth = HTTPRequestAuthorization { _, _ in ["Authorization": "Bearer fixture"] }
        let options = LoadOptions(httpRequestAuthorization: relayed ? auth : nil, nativeRemoteHLS: true, autoplay: false)
        let url = URL(string: "http://127.0.0.1:9/master.m3u8?signature=fixture")!
        do {
            try await engine.load(url: url, startPosition: 30, options: options)
            #expect(!provisional)
            if !provisional { refuse(engine) }
        } catch {
            #expect(provisional)
            #expect(!(error is CancellationError))
        }
        #expect(errors.value.map(\.kind) == [.masterPlaylistRejected])
        #expect(engine.errorInfo?.underlyingDomain == AVFoundationErrorDomain)
        #expect(engine.errorInfo?.underlyingCode == -11868)
        #expect(engine.nativeHost?.transportIntentIsPlaying == false)
    }
}
