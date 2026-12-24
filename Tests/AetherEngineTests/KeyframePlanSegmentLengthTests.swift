import AetherLibavutil
import Testing
@testable import AetherEngine

@Suite("Segment length on a keyframe index")
struct KeyframePlanSegmentLengthTests {
    @Test("A plan with shorter segments keeps its windows as long in seconds")
    func windowScale() throws {
        let timeBase = AVRational(num: 1, den: 1000)
        let everyTwoSeconds = (0..<100).map { Int64($0) * 2002 }
        let short = HLSVideoEngine.buildKeyframeSegmentPlan(
            keyframes: everyTwoSeconds, videoTimeBase: timeBase, sourceDurationSeconds: 200.2, target: 2)
        #expect(short.count == 100)
        #expect(HLSVideoEngine.plannedSegments(covering: 10, plan: short, durationSeconds: 200.2) == 20)
        let everyTenSeconds = (0..<20).map { Int64($0) * 10_010 }
        let long = HLSVideoEngine.buildKeyframeSegmentPlan(
            keyframes: everyTenSeconds, videoTimeBase: timeBase, sourceDurationSeconds: 200.2, target: 2)
        #expect(long.count == 20)
        #expect(HLSVideoEngine.plannedSegments(covering: 10, plan: long, durationSeconds: 200.2) == 10)
        let everyThreeSeconds = (0..<40).map { Int64($0) * 3000 }
        let odd = HLSVideoEngine.buildKeyframeSegmentPlan(
            keyframes: everyThreeSeconds, videoTimeBase: timeBase, sourceDurationSeconds: 120, target: 2)
        #expect(HLSVideoEngine.plannedSegments(covering: 10, plan: odd, durationSeconds: 120) == 14)
    }
}
