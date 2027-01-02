import CoreMedia
import Testing
@testable import AetherEngine

@Suite("Paused software seek position", .timeLimit(.minutes(3)))
struct PausedSeekPositionTests {
    @Test("AE#1474 a second pause and play keep a seek despite a stale renderer reading",
          arguments: [20, 120])
    func pausedSeek(target: Int) async throws {
        let output = AudioOutput()
        defer { output.stop() }
        let position = CMTime(value: Int64(target), timescale: 1)
        output.seekClock(to: position, rate: 0)
        let stale = CMTime(value: 60, timescale: 1)
        output.synchronizer.setRate(0, time: stale)
        try await waitFor { output.synchronizer.currentTime() == stale }
        output.pause()
        output.setRate(1)
        output.setRate(1)
        output.pause()
        #expect(abs(output.currentTimeSeconds - Double(target)) < 0.1)
    }

    @Test("AE#1474 running clocks accept an early AAC packet and settled readings")
    func runningClock() {
        let anchor = CMTime(value: 10, timescale: 1)
        func resume(_ seconds: Double, after elapsed: Double) -> Double {
            let read = CMTime(seconds: seconds, preferredTimescale: 90_000)
            return AudioOutput.resumeTime(read: read, anchor: anchor, rate: 2, elapsed: elapsed).seconds
        }
        let early = CMTime(value: 480_000 - 1024, timescale: 48_000)
        #expect(AudioOutput.resumeTime(read: early, anchor: anchor, rate: 1, elapsed: 0) == early)
        #expect(resume(10.4, after: 0.2) == 10.4)
        #expect(resume(9, after: 0.2) == 10)
        #expect(resume(11, after: 0.2) == 10)
        #expect(resume(9, after: 1) == 9)
    }
}
