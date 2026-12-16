// AE#886: a constant-rate track on Matroska's 1 ms time base is muxed on its exact frame grid.
import Foundation
import Testing
import AetherLibavutil
@testable import AetherEngine

@Suite("CFRFrameGrid (AE#886)", .timeLimit(.minutes(3)))
struct CFRFrameGridTests {
    private let ms = AVRational(num: 1, den: 1000)

    /// What mkvmerge writes for frame `n` of a track starting at `origin` ms.
    private func matroskaPts(_ n: Int64, rate: Double, origin: Int64 = 0) -> Int64 {
        origin + Int64((Double(n) * 1000 / rate).rounded())
    }

    @Test("23.976 on 1 ms gets 1/24000 with 1001 ticks a frame")
    func grid23976() throws {
        let grid = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0))
        #expect(grid.outputTimeBase.num == 1 && grid.outputTimeBase.den == 24000)
        #expect(grid.frameTicks == 1001)
    }

    @Test("24, 29.97, 30, 59.94 and 60 get a grid; 25 and 50 fit 1 ms and do not")
    func whichRatesGetAGrid() {
        func frame(_ num: Int32, _ den: Int32) -> Int64? {
            CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: num, den: den), startPts: 0)?.frameTicks
        }
        #expect(frame(24, 1) == 1000)
        #expect(frame(30000, 1001) == 1001)
        #expect(frame(30, 1) == 1000)
        #expect(frame(60000, 1001) == 1001)
        #expect(frame(60, 1) == 1000)
        #expect(frame(25, 1) == nil)
        #expect(frame(50, 1) == nil)
    }

    @Test("A fine time base, an odd rate or a missing rate gets no grid")
    func noGrid() {
        let rate = AVRational(num: 24000, den: 1001)
        #expect(CFRFrameGrid.make(sourceTimeBase: AVRational(num: 1, den: 90000), frameRate: rate, startPts: 0) == nil)
        #expect(CFRFrameGrid.make(sourceTimeBase: AVRational(num: 1, den: 16000), frameRate: rate, startPts: 0) == nil)
        #expect(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 2397, den: 100), startPts: 0) == nil)
        #expect(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 0, den: 1), startPts: 0) == nil)
    }

    @Test("24.000 and 23.976 are never confused")
    func ratesStayApart() throws {
        let grid24 = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24, den: 1), startPts: 0))
        let grid23 = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0))
        #expect(grid24.frameTicks == 1000)
        #expect(grid23.frameTicks == 1001)
    }

    @Test("Millisecond-rounded 23.976 frames land on exact 1001-tick steps across two hours")
    func snapsRoundedFrames() throws {
        let rate = 24000.0 / 1001.0
        let grid = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0))
        for n in stride(from: Int64(0), to: 172_800, by: 7) {
            #expect(grid.snap(matroskaPts(n, rate: rate)) == n * 1001)
        }
    }

    @Test("The origin is the stream's start time")
    func originFromStartTime() throws {
        let rate = 24000.0 / 1001.0
        let grid = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 1400))
        for n: Int64 in [0, 1, 2, 3, 1000, 50_001] {
            #expect(grid.snap(matroskaPts(n, rate: rate, origin: 1400)) == 1400 * 24 + n * 1001)
        }
    }

    @Test("A timestamp more than one source tick off the grid keeps its own time")
    func offGridPassesThrough() throws {
        let grid = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0))
        // Frame 1 is 41.708 ms; one source tick is 24 output ticks.
        #expect(grid.snap(41) == 1001)
        #expect(grid.snap(42) == 1001)
        #expect(grid.snap(43) == nil)
        #expect(grid.snap(20) == nil)
        #expect(grid.snap(Int64.min) == nil)
    }

    @Test("A packet keeps reorder order, its DTS never passes its PTS, and the shift moves both")
    func placePacket() throws {
        let grid = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0))
        let b = try #require(grid.place(pts: 125, dts: 83, duration: 42, shift: 0))
        #expect(b.pts == 3003 && b.dts == 2002 && b.duration == 1001)
        // DTS repaired off the grid (lastValidDts + 1) stays where the rescale puts it.
        let head = try #require(grid.place(pts: 42, dts: 2, duration: 41, shift: 0))
        #expect(head.pts == 1001 && head.dts == 48)
        // A DTS that rounds onto the PTS slot or past it is held at the PTS.
        let flat = try #require(grid.place(pts: 42, dts: 43, duration: 42, shift: 0))
        #expect(flat.dts <= flat.pts)
        // Item axis = source - shift; the grid is decided on the source axis.
        let shifted = try #require(grid.place(pts: 125 - 1400, dts: 83 - 1400, duration: 42, shift: 1400))
        #expect(shifted.pts == 3003 - 1400 * 24 && shifted.dts == 2002 - 1400 * 24)
        #expect(grid.place(pts: 20, dts: 20, duration: 42, shift: 0) == nil)
    }

    /// What the producer writes for each packet of a stream in decode order: the old duration (the
    /// source-TB telescope through `place` or the plain rescale) and the new one (`writeTiming`).
    private func written(
        _ grid: CFRFrameGrid, _ packets: [(pts: Int64, dts: Int64)]
    ) -> [(dts: Int64, oldDuration: Int64, newDuration: Int64)] {
        let placements = packets.map {
            grid.placePacket(pts: $0.pts, dts: $0.dts, shift: 0, segment: 0, retimer: nil)
        }
        var previousEnd = Int64.min
        return packets.indices.map { i in
            let placed = placements[i]
            let hasNext = i + 1 < packets.count
            let sourceDuration = hasNext ? packets[i + 1].dts - packets[i].dts : 42
            let old = placed.pts == nil ? grid.rescale(sourceDuration) : grid.placedDuration(sourceDuration)
            let timing = grid.writeTiming(dts: placed.dts, duration: old, previousEndDts: previousEnd,
                                          nextWrittenDts: hasNext ? placements[i + 1].dts : nil, capTicks: 10_000)
            previousEnd = timing.dts + timing.duration
            return (timing.dts, old, timing.duration)
        }
    }

    /// Overshoots past the next written DTS, in output ticks. movenc logs each one that falls on a
    /// fragment boundary as `Packet duration: -N` and drops that keyframe's PTS.
    private func overshoots(_ rows: [(dts: Int64, oldDuration: Int64, newDuration: Int64)],
                            useNew: Bool) -> [Int64] {
        zip(rows, rows.dropFirst()).compactMap { cur, next in
            let end = cur.dts + (useNew ? cur.newDuration : cur.oldDuration)
            return end > next.dts ? end - next.dts : nil
        }
    }

    @Test("AE#886: a held packet's duration ends on the next packet's written DTS")
    func durationEndsOnNextWrittenDts() throws {
        let grid = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0))
        // On the grid (DTS slot 2002), then an off-grid keyframe whose DTS rescales to 2496.
        let rows = written(grid, [(pts: 125, dts: 83), (pts: 147, dts: 104)])
        #expect(rows[1].dts == 2496)
        #expect(rows[0].dts + rows[0].oldDuration > rows[1].dts)   // what the device logged
        #expect(rows[0].newDuration == 2496 - 2002)
        // No successor, or one that does not move forward: nil, the caller keeps its duration.
        #expect(grid.durationToNext(writtenDts: 2002, nextWrittenDts: 2002, capTicks: 10_000) == nil)
        #expect(grid.durationToNext(writtenDts: Int64.min, nextWrittenDts: 2496, capTicks: 10_000) == nil)
        // A gap past the cap (a wrap, a discontinuity) is not a duration either.
        #expect(grid.durationToNext(writtenDts: 0, nextWrittenDts: grid.rescale(50_000), capTicks: 10_000) == nil)
    }

    @Test("The last sample ends on the next segment's drift band, just as after a restart")
    func durationAcrossTrackedSegmentCut() throws {
        let base = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0))
        let grid = base.trackingCopy()
        _ = grid.placePacket(pts: 0, dts: 0, shift: 0, segment: 0, retimer: nil)
        _ = grid.placePacket(pts: 42, dts: 42, shift: 0, segment: 0, retimer: nil)
        let last = grid.placePacket(pts: 83, dts: 83, shift: 0, segment: 0, retimer: nil)
        // 131 ms is outside segment 0's band. As the next segment's opener it sets a new one.
        let first = grid.placePacket(pts: 131, dts: 131, shift: 0, segment: 1, retimer: nil)
        let restarted = base.trackingCopy().placePacket(pts: 131, dts: 131, shift: 0, segment: 1, retimer: nil)
        let duration = try #require(grid.durationToNext(writtenDts: last.dts, nextWrittenDts: first.dts, capTicks: 10_000))
        #expect(last.dts + duration == restarted.dts)
        #expect(duration == 1001)
        let second = grid.placePacket(pts: 173, dts: 173, shift: 0, segment: 1, retimer: nil)
        #expect(second.pts == 4004)
    }

    @Test("Adjacent fragments sharing a grid slot leave room for both samples")
    func openerSharesPreviousSlot() throws {
        let grid = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24, den: 1), startPts: 0)).trackingCopy()
        let last = grid.placePacket(pts: 4000, dts: 4000, shift: 0, segment: 0, retimer: nil)
        let first = grid.placePacket(pts: 4012, dts: 4012, shift: 0, segment: 1, retimer: nil)
        let second = grid.placePacket(pts: 4054, dts: 4054, shift: 0, segment: 1, retimer: nil)
        #expect(last.dts == 96_000 && first.dts == last.dts)
        let tail = grid.writeTiming(dts: last.dts, duration: grid.rescale(12), previousEndDts: Int64.min,
                                    nextWrittenDts: first.dts, capTicks: 10_000)
        let opener = grid.writeTiming(dts: first.dts, duration: grid.frameTicks, previousEndDts: tail.dts + tail.duration,
                                      nextWrittenDts: second.dts, capTicks: 10_000)
        #expect(tail.duration == 1)
        #expect(opener.dts == 96_001)
        #expect(opener.dts + opener.duration == second.dts)
    }

    @Test("A fragment cut by audio leaves the next video sample at the end already written")
    func audioCutsBeforeVideoOpener() throws {
        let grid = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24, den: 1), startPts: 0)).trackingCopy()
        for pts: Int64 in [0, 42, 83] {
            _ = grid.placePacket(pts: pts, dts: pts, shift: 0, segment: 0, retimer: nil)
        }
        let last = grid.placePacket(pts: 3968, dts: 3968, shift: 0, segment: 0, retimer: nil)
        #expect(last.pts == nil)
        let tail = grid.writeTiming(dts: last.dts, duration: grid.rescale(42), previousEndDts: Int64.min,
                                    nextWrittenDts: nil, capTicks: 10_000)
        let first = grid.placePacket(pts: 4010, dts: 4010, shift: 0, segment: 1, retimer: nil)
        let second = grid.placePacket(pts: 4052, dts: 4052, shift: 0, segment: 1, retimer: nil)
        #expect(first.dts == 96_000 && second.dts == 97_000)
        let opener = grid.writeTiming(dts: first.dts, duration: grid.frameTicks, previousEndDts: tail.dts + tail.duration,
                                      nextWrittenDts: second.dts, capTicks: 10_000)
        #expect(opener.dts == 96_240 && opener.duration == 760)
    }

    @Test("Missing times, clock resets and long holds keep their fallback timing")
    func boundedGridCorrection() throws {
        let grid = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24, den: 1), startPts: 0))
        let cases: [(Int64, Int64, Int64)] = [
            (.min, 1, 2), (0, .min, .min), (42, 96_000, .min), (96_000, 96_000, 42),
            (-2, .max, .max), (.max, .min, .max), (0, .min, 250_000)
        ]
        for (dts, previous, next) in cases {
            let timing = grid.writeTiming(dts: dts, duration: 48_000, previousEndDts: previous,
                                          nextWrittenDts: next, capTicks: 10_000)
            #expect(timing.dts == dts && timing.duration == 48_000)
        }
    }

    @Test("After a retimer passes through an off-grid packet, the next frame can rejoin the grid")
    func resumeGridAfterPassThrough() throws {
        let rate = AVRational(num: 24000, den: 1001)
        let grid = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: rate, startPts: 0)).trackingCopy()
        let retimer = try #require(PulldownCadenceRetimer(grid: grid))
        let stamps: [Int64] = [0, 42, 90, 125, 167, 209]
        let placed = stamps.map {
            grid.placePacket(pts: $0, dts: $0, shift: 0, segment: 0, retimer: retimer).pts
        }
        #expect(placed == [0, 1001, nil, 3003, 4004, 5005])
    }

    @Test("The duration follows the pulldown retimer's actual decode time")
    func durationUnderPulldown() throws {
        let grid = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0)).trackingCopy()
        let latch = PulldownCadenceLatch()
        latch.confirm()
        let retimer = try #require(PulldownCadenceRetimer(grid: grid, latch: latch))
        let first = grid.placePacket(pts: 0, dts: 0, shift: 0, segment: 0, retimer: retimer)
        let second = grid.placePacket(pts: 50, dts: 50, shift: 0, segment: 0, retimer: retimer)
        #expect(first.retimed && second.retimed)
        #expect(grid.durationToNext(writtenDts: first.dts, nextWrittenDts: second.dts, capTicks: 10_000) == 1001)
    }

    @Test("AE#886: a stream that leaves and rejoins the grid never overshoots a written DTS")
    func mixedGridStreamNeverOvershoots() throws {
        let rate = 24000.0 / 1001.0
        let grid = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0))
        // Frames 0..<400 on the grid, then an edit moves the next 400 by 2 ms (off the grid by more
        // than one source tick), then the grid again. Decode order with one B-frame per pair
        // (I P B P B ...), DTS one frame behind PTS as mkvmerge and the demuxer's repair produce.
        var packets: [(pts: Int64, dts: Int64)] = []
        func pts(_ n: Int64) -> Int64 { matroskaPts(n, rate: rate) + ((400..<800).contains(n) ? 2 : 0) }
        for n in Int64(0)..<1200 {
            let display: Int64 = n == 0 ? 0 : (n % 2 == 1 ? n + 1 : n - 1)
            packets.append((pts: pts(display) + matroskaPts(1, rate: rate), dts: pts(n)))
        }
        let rows = written(grid, packets)
        #expect(!overshoots(rows, useNew: false).isEmpty)
        #expect(overshoots(rows, useNew: true).isEmpty)
        // On-grid stretches keep exact one-frame durations.
        #expect(rows[10].newDuration == 1001)
        #expect(rows[1000].newDuration == 1001)
    }

    @Test("A duration that is not one frame is rescaled, not replaced")
    func durationKeptWhenNotAFrame() throws {
        let grid = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0))
        #expect(grid.place(pts: 42, dts: 42, duration: 84, shift: 0)?.duration == Int64(84 * 24))
        #expect(grid.place(pts: 42, dts: 42, duration: 0, shift: 0)?.duration == 0)
    }

    // A track whose frames are a hair longer than 1001/24000 s (41.70839 ms rather than 41.70833: measured on a
    // real Blu-ray remux) drifts off a grid anchored at the stream's start: about 1.3 ms after 12 minutes and
    // 6 ms after an hour. Anchored, most of its frames are then more than one source tick from every slot and are
    // passed through unsnapped, between neighbours that did snap.
    private func driftingPts(_ n: Int64) -> Int64 {
        Int64((Double(n) * 41.70839).rounded())
    }

    @Test("An anchored grid loses a slowly drifting track")
    func anchoredGridLosesADriftingTrack() throws {
        let grid = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0))
        let from: Int64 = 18_000   // 12.5 minutes in
        let missed = (from..<from + 1200).filter { grid.snap(driftingPts($0)) == nil }.count
        #expect(missed > 300)
    }

    /// Frames per segment in these tests: six seconds at 23.976.
    private let segmentFrames: Int64 = 144

    /// What a producer writes for frames `range`, in decode order `range`, opening a segment every
    /// `segmentFrames` frames the way the producer does at each cut.
    private func produce(_ grid: CFRFrameGrid, _ range: Range<Int64>, pts: (Int64) -> Int64) -> [Int64?] {
        range.map { n in
            grid.beginSegment(Int(n / segmentFrames))
            return grid.snap(pts(n))
        }
    }

    @Test("A tracking grid follows the drift: every frame lands on an exact 1001-tick step")
    func trackingGridFollowsDrift() throws {
        let anchored = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0))
        // A producer that starts 12.5 minutes in (a resume or a seek), then plays for an hour.
        let from: Int64 = 18_000
        let placed = produce(anchored.trackingCopy(), from..<from + 86_400, pts: driftingPts)
        for (i, slot) in placed.enumerated() {
            let n = from + Int64(i)
            // The slot is the frame's own: tracking never renumbers frames inside the limit.
            #expect(slot == n * 1001, "frame \(n)")
        }
    }

    @Test("A tracking grid still passes a real irregularity through")
    func trackingGridKeepsIrregularFramesOffGrid() throws {
        let grid = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0)).trackingCopy()
        for n: Int64 in 0..<200 { _ = grid.snap(driftingPts(n)) }
        // Half a frame late: an edit or a variable-rate stretch, not rounding.
        let irregular = grid.snap(driftingPts(200) + 20)
        #expect(irregular == nil)
        // Two ticks off the band is irregular too, and does not widen it.
        #expect(grid.snap(driftingPts(201) + 2) == nil)
        // And the frames after it are still found.
        let next = grid.snap(driftingPts(202))
        #expect(next == Int64(202 * 1001))
    }

    @Test("Frames arrive in decode order: a B-frame's earlier time does not disturb the tracking")
    func trackingGridTakesDecodeOrder() throws {
        let grid = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0)).trackingCopy()
        let from: Int64 = 60_000
        // P b b P b b ...: each anchor is decoded before the two frames shown ahead of it.
        for group in stride(from: from, to: from + 3000, by: 3) {
            grid.beginSegment(Int(group / segmentFrames))
            for n in [group + 2, group, group + 1] {
                #expect(grid.snap(driftingPts(n)) == n * 1001, "frame \(n)")
            }
        }
    }

    @Test("An untracked grid behaves exactly as before")
    func anchoredGridIsUnchanged() throws {
        let grid = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0))
        #expect(grid.snap(41) == 1001)
        #expect(grid.snap(43) == nil)
        grid.beginSegment(1)
        #expect(grid.snap(43) == nil)
    }

    // A producer that has played from the start and one that restarts at a segment must write that segment
    // the same way, frame for frame, however far the track has drifted: a restarted segment has to match its
    // continuous twin. That includes the frames neither of them snaps.
    @Test("A continuous producer and a restarted one write every segment alike, far past the tracking limit")
    func continuousAndRestartedProducersAgree() throws {
        let anchored = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0))
        // A fast drift, 2e-3 ms a frame: the limit (15.6 ms) is reached near frame 7,800, half a slot
        // (20.85 ms) near frame 10,400, and the next slot's limit is back in reach near frame 13,000.
        func fastDrift(_ n: Int64) -> Int64 { Int64((Double(n) * (1001.0 / 24.0 + 0.002)).rounded()) }
        let total: Int64 = 30_000
        let continuous = produce(anchored.trackingCopy(), 0..<total, pts: fastDrift)
        for start in stride(from: Int64(0), to: total, by: Int(segmentFrames)) {
            let restarted = produce(anchored.trackingCopy(), start..<min(start + segmentFrames, total), pts: fastDrift)
            for (i, slot) in restarted.enumerated() {
                let n = start + Int64(i)
                #expect(slot == continuous[Int(n)], "frame \(n)")
            }
        }
        // Inside the limit every frame is placed, on its own slot.
        for n: Int64 in 0..<7_000 { #expect(continuous[Int(n)] == n * 1001, "frame \(n)") }
        // Past the limit the track keeps its own time.
        #expect(continuous[9_000] == nil)
        // Back in reach of the next slot, frames snap again, one slot on. The track is then 3/8 of a frame
        // ahead of its slot at most, as it was 3/8 behind it before the limit.
        #expect(continuous[20_000] == Int64(20_001 * 1001))
    }

    // An edit (or a joined file) shifts the track against the grid. The band of the segment the shift lands in
    // no longer fits, but the next segment opens its own, so the track is back on the grid a segment later, for
    // a continuous producer as much as for one that started after the edit.
    @Test("A shift in the track's phase is caught at the next segment")
    func phaseShiftIsCaughtAtTheNextSegment() throws {
        let anchored = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0))
        let edit: Int64 = 5_000
        func shifted(_ n: Int64) -> Int64 { matroskaPts(n, rate: 24000.0 / 1001.0) + (n >= edit ? 10 : 0) }
        let placed = produce(anchored.trackingCopy(), 0..<10_000, pts: shifted)
        let firstFullSegment = (edit / segmentFrames + 1) * segmentFrames
        for n in firstFullSegment..<10_000 { #expect(placed[Int(n)] == n * 1001, "frame \(n)") }
        // Frames before the edit stayed on the grid too.
        for n in 0..<edit { #expect(placed[Int(n)] == n * 1001, "frame \(n)") }
    }

    // A segment's first frame is its keyframe, and one keyframe can sit off the grid (an edit point, a muxer
    // quirk) while the rest of the segment is regular. The band then opens once more on the next frame instead
    // of leaving the whole segment off the grid.
    @Test("An irregular keyframe does not take its segment off the grid")
    func irregularOpenerReopensTheBand() throws {
        let grid = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0)).trackingCopy()
        let rate = 24000.0 / 1001.0
        grid.beginSegment(7)
        // 6 ms late: inside the opening limit, far outside the rounding.
        #expect(grid.snap(matroskaPts(1_008, rate: rate) + 6) == Int64(1_008 * 1001))
        for n: Int64 in 1_009..<1_152 {
            #expect(grid.snap(matroskaPts(n, rate: rate)) == n * 1001, "frame \(n)")
        }
        // It reopens once per segment: a second irregular frame is just passed through.
        #expect(grid.snap(matroskaPts(1_152, rate: rate) + 6) == nil)
    }

    // A band can move a frame by more than a third of a frame (15 ms here). In a variable-rate stretch inside a
    // track declared 23.976, with frames 8 ms apart, that is enough to land a frame on or past its neighbour, so a
    // frame only snaps where it stays in order with the segment's recent frames.
    @Test("A tracked grid never puts two frames out of order or on one time")
    func trackedGridKeepsPresentationOrder() throws {
        let grid = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0)).trackingCopy()
        grid.beginSegment(0)
        // Opens the band 15 ms late, then a 119.88 run.
        let times = [Int64(15)] + (1..<240).map { 15 + Int64((Double($0) * 1001.0 / 120.0).rounded()) }
        let placed = times.map { grid.snap($0) ?? grid.rescale($0) }
        for i in 1..<placed.count {
            #expect(placed[i] > placed[i - 1], "frame \(i): \(placed[i - 1]) then \(placed[i])")
        }
        #expect(placed.contains { $0 != grid.rescale(times[placed.firstIndex(of: $0)!]) }, "the band snapped nothing at all")
    }

    @Test("The tracking limit is under half a slot, whatever the rate")
    func trackingLimitIsUnderHalfASlot() throws {
        for (num, den) in [(24000, 1001), (24, 1), (30000, 1001), (60000, 1001)] as [(Int32, Int32)] {
            let grid = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: num, den: den), startPts: 0))
            #expect(grid.maximumPhase * 2 < grid.slotSpan)
            #expect(grid.maximumPhase > 0)
        }
    }

    @Test("A decode time does not widen the band")
    func decodeTimesDoNotMoveThePhase() throws {
        let grid = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0)).trackingCopy()
        // Every DTS sits a constant 1 ms early, as a sanitized Matroska DTS can; the PTS axis is exact.
        for n: Int64 in 0..<2_000 {
            let pts = matroskaPts(n + 2, rate: 24000.0 / 1001.0)
            let dts = matroskaPts(n, rate: 24000.0 / 1001.0) - 1
            let placed = try #require(grid.place(pts: pts, dts: dts, duration: 42, shift: 0), "frame \(n)")
            #expect(placed.pts == (n + 2) * 1001, "frame \(n)")
        }
        let phase = try #require(grid.phase)
        #expect(phase.low >= -grid.scale / 2 && phase.high <= grid.scale / 2)
    }
}
