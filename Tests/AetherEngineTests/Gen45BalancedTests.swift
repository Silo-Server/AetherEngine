import CoreGraphics
import Testing
@testable import AetherEngine

@Suite("Gen 4.5 Balanced routing", .timeLimit(.minutes(3)))
struct Gen45BalancedRouteTests {
    private func route(_ width: Int = 640, _ height: Int = 480, sar: Int = 1, rate: Double? = 24,
                       interlaced: Bool = false, sdr: Bool = true, eightBit: Bool = true, displayHeight: Int = 2160,
                       metalFX: Bool = true, preference: Bool = true, scaler: UpscaleScaler = .gen45Balanced) -> UpscaleRouteDecision {
        UpscaleRouteDecision.decide(
            preference: preference, osSupportsStage: true, metalFXSupported: metalFX,
            source: SourceGeometry(width: width, height: height, sarNum: sar, sarDen: 1),
            isSDR: sdr, isDolbyVision: false, isEightBit420: eightBit, display: CGSize(width: 3840, height: displayHeight),
            wirelessAirPlayRoute: false, demuxedAudioLive: false, mlScaleFactors: { _, _ in [1.5, 2] },
            scaler: scaler, isTenBit420: !eightBit, frameRate: rate, isInterlaced: interlaced)
    }

    @Test func automaticStartsFirstAndTheModelKeepsTheEntireFourByThreePicture() throws {
        let startup = try #require(route().plan)
        #expect(startup.scaler == .automatic && startup.mlScale == 2)
        let balanced = try #require(startup.gen45BalancedPlan)
        #expect(balanced.scaler == .gen45Balanced && balanced.mlScale == nil)
        #expect(balanced.mlOutputWidth == 1280 && balanced.mlOutputHeight == 960)
        #expect(balanced.targetWidth == 2880 && balanced.targetHeight == 2160 && balanced.needsMetalFX)
        #expect(route(rate: 30, displayHeight: 960).plan?.gen45BalancedPlan?.needsMetalFX == false)
        #expect(UpscaleSizePolicy(lowResolution: true, requested: .gen45Balanced, fullHD: false).covers(startup))
        #expect(route(scaler: .automatic).plan?.gen45BalancedPlan == nil)
        #expect(route(preference: false) == .notTaken(.preferenceOff))
    }

    @Test func unsupportedInputsKeepTheUsualRoutes() {
        #expect(route(720, 480) == route(720, 480, scaler: .automatic))
        #expect(route(sar: 2) == route(sar: 2, scaler: .automatic))
        #expect(route(displayHeight: 720) == route(displayHeight: 720, scaler: .automatic))
        #expect(route(metalFX: false) == route(metalFX: false, scaler: .automatic))
        #expect(route(rate: 60) == route(scaler: .automatic))
        #expect(route(rate: nil) == route(scaler: .automatic))
        #expect(route(interlaced: true) == route(scaler: .automatic))
        #expect(route(sdr: false) == .notTaken(.hdrOrDolbyVision))
        #expect(route(eightBit: false) == .notTaken(.notEightBit420))
        #expect(route(1280, 720, eightBit: false).plan?.scaler == .lanczos)
        #expect(route(1920, 1080) == .notTaken(.notBelow1080p))
    }
}
