import Foundation
import os
import Testing
@testable import AetherEngine

@Suite("Software VOD source outages", .timeLimit(.minutes(3)))
struct SoftwareOutageTests {
    // Leave the Matroska cues readable while the middle of the film is unavailable.
    private final class Reader: IOReader, @unchecked Sendable {
        let data = TwoAudioTrackFixture.data
        let gate = NSCondition()
        var armed = false, released = false, position = 0

        var finished: Bool { gate.withLock { position == data.count } }
        func arm() { gate.withLock { armed = true } }

        func release() { gate.withLock { released = true; gate.broadcast() } }
        func close() { release() }
        func cancel() { release() }

        func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
            gate.lock()
            defer { gate.unlock() }
            let start = data.count * 6 / 10
            while armed, !released, (start ..< data.count - 1000).contains(position) { gate.wait() }
            guard let buffer, position < data.count else { return 0 }
            let end = min(position + Int(size), !released && position < start ? start : data.count)
            data.copyBytes(to: buffer, from: position..<end)
            defer { position = end }
            return Int32(end - position)
        }

        func seek(offset: Int64, whence: Int32) -> Int64 {
            gate.withLock {
                switch whence {
                case SEEK_SET: position = Int(offset)
                case SEEK_CUR: position += Int(offset)
                case SEEK_END: position = data.count + Int(offset)
                default: return Int64(data.count)
                }
                return Int64(position)
            }
        }
    }

    @MainActor
    private func start(_ host: SoftwarePlaybackHost, reader: Reader) async throws {
        let dem = Demuxer()
        // Finish probing before the withheld part of this six-second clip.
        try dem.open(reader: reader, formatHint: "matroska", profile: .stillExtraction)
        reader.arm()
        try await host.load(demuxer: dem, startPosition: nil, audioSourceStreamIndex: nil)
        host.play()
        try await waitFor { host.currentTime > 0.4 || host.failure != nil }
        try #require(host.failure == nil)
    }

    @Test("AE#1401 a speed change during a dry read still stops near the last sound")
    @MainActor func fasterDuringWait() async throws {
        let host = SoftwarePlaybackHost(), reader = Reader()
        defer { reader.release(); host.stop() }
        // Parked pictures already force short reads. Give the layer room for the whole clip.
        host.videoRendererForTesting.readyForMoreMediaDataForTesting = { true }
        try await start(host, reader: reader)
        try await waitFor {
            host.audioFedUntilForTesting > 3 && host.vodPacketCacheSnapshot?.packetCount == 0
                && host.parkedVideoCountForTesting == 0
        }
        host.setRate(2)
        try await waitFor { host.isRebuffering || host.currentTime > 5.5 }
        let stopped = host.currentTime
        #expect(host.isRebuffering)
        #expect(stopped < 4)
    }

    @Test("AE#1401 a dry skip holds until data returns and respects Pause", arguments: [false, true])
    @MainActor func drySkip(pauseDuringHold: Bool) async throws {
        // Model a landed seek just beyond the gate, with the next packets still in flight.
        let host = SoftwarePlaybackHost(reposition: { _, _, _, _, _ in .landed })
        let reader = Reader()
        defer { reader.release(); host.stop() }
        try await start(host, reader: reader)
        let outcome = await host.seek(to: 3.5)
        try #require(outcome == .landed)
        try await waitFor { host.isRebuffering || host.currentTime > 5.25 }
        let held = host.isRebuffering, stopped = host.currentTime
        try #require(held)
        #expect(stopped >= 3.5 && stopped < 5)
        if pauseDuringHold { host.pause() }
        reader.release()
        if pauseDuringHold {
            try await waitFor { reader.finished }
            #expect(!host.isPlaying)
            #expect(host.clockRateForTesting == 0)
            #expect(abs(host.currentTime - stopped) < 0.4)
            host.play()
        }
        try await waitFor { !host.isRebuffering || host.failure != nil }
        #expect(host.failure == nil)
        try await waitFor { host.currentTime > stopped + 0.5 || (host.didReachEnd && host.rate == 0) }
        #expect(host.currentTime > stopped + 0.5)
    }

    @Test("AE#1401 Play during a hold cancels the pending video start before it times out")
    @MainActor func outage() async throws {
        let host = SoftwarePlaybackHost(), reader = Reader()
        defer { reader.release(); host.stop() }
        try await start(host, reader: reader)
        try await waitFor { host.isRebuffering || host.currentTime > 5 || host.failure != nil }
        let held = host.isRebuffering
        try #require(held)
        host.pause()
        let stopped = host.currentTime
        #expect(stopped > 1 && stopped < 5)
        // A full layer starts immediately, so there would be no pending preroll to cancel.
        try await waitFor { host.clockRateForTesting == 0 }
        host.videoRendererForTesting.readyForMoreMediaDataForTesting = { true }
        let events = OSAllocatedUnfairLock<[ClockHoldEvent]>(initialState: [])
        host.onClockHoldTransition = { transition in events.withLock { $0.append(transition.event) } }
        host.play()
        host.setRate(1.25)
        let first = events.withLock { $0.first }
        try #require(first == .began)
        try await waitFor { events.withLock { $0.count >= 2 } }
        let release = events.withLock { $0[1] }
        #expect(release == .released(.cancelled))
        #expect(host.clockRateForTesting == 0)
        #expect(host.isRebuffering)
        host.videoRendererForTesting.readyForMoreMediaDataForTesting = nil
        reader.release()
        try await waitFor { !host.isRebuffering || host.failure != nil }
        #expect(host.failure == nil)
        try await waitFor { host.currentTime > stopped + 0.75 || (host.didReachEnd && host.rate == 0) }
        #expect(host.currentTime > stopped + 0.75)
    }

    @Test("AE#1401 an outage pause cannot stop a newer seek", arguments: [false, true])
    @MainActor func seekDuringPause(reassert: Bool) async throws {
        let host = SoftwarePlaybackHost(reposition: { _, _, _, _, _ in .landed })
        let reader = Reader(), pause = ProbeTestGate()
        defer { pause.open(); reader.release(); host.stop() }
        let events = OSAllocatedUnfairLock<[ClockHoldEvent]>(initialState: [])
        host.onClockHoldTransition = { transition in events.withLock { $0.append(transition.event) } }
        host.beforeVODRebufferPauseForTesting = { repeated in
            if repeated == reassert { pause.wait() }
        }
        try await start(host, reader: reader)
        if reassert {
            try await waitFor { host.isRebuffering }
            host.pause()
            host.play()
        }
        try await waitFor { pause.entered }
        let outcome = await host.seek(to: 3.5)
        try #require(outcome == .landed)
        // Only releases after the landing belong to the new clock.
        events.withLock { $0.removeAll() }
        pause.open()
        reader.release()
        try await waitFor {
            host.currentTime > 4 || host.failure != nil || events.withLock { $0.contains(.released(.cancelled)) }
        }
        #expect(host.failure == nil)
        #expect(host.currentTime > 4)
    }
}
