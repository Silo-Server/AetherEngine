import AVFoundation
import Foundation

/// Lifecycle of `DualLayerOutputRoute` (`LoadOptions.dualLayerRoute == .avPlayerOutput`).
extension AetherEngine {

    var dualLayerOutputLayer: CALayer? {
        #if DualLayerDolbyVision
        return dualLayerOutputRoute?.displayLayer
        #else
        return nil
        #endif
    }

    func prepareDualLayerOutputRoute(session: HLSVideoEngine) {
        #if DualLayerDolbyVision
        stopDualLayerOutputRoute()
        guard let frameRate = outputRouteFrameRate else { return }
        guard DualLayerRouteDecision.outputRouteMayStart(
            frameRate: frameRate, externalPlaybackHoldsThePicture: airPlayActive || externalPlaybackHoldsThePicture
        ) else {
            EngineLog.emitLazy("[DualLayerOutputRoute] another screen holds the picture (AirPlay or an external display); AVPlayer shows the 8.1 base layer and the enhancement layer is not composed", category: .engine)
            return
        }
        let inPlace = ProcessInfo.processInfo.environment["AETHER_FEL_OUTPUT_INPLACE"] != "0"
        guard let route = DualLayerOutputRoute(frameRate: frameRate, composeInPlace: inPlace) else {
            EngineLog.emitLazy("[AetherEngine] DV P7 dual-layer: the AVPlayer-output route could not start (no Metal composer); the session plays the 8.1 base layer", category: .engine)
            return
        }
        dualLayerOutputRoute = route
        route.setVideoGravity(effectiveVideoGravity)
        session.setVideoPacketTap(route.tap)
        EngineLog.emitLazy("[AetherEngine] DV P7 dual-layer: AVPlayer-output route (AVPlayer plays the base layer and audio, the enhancement layer is composed onto its frames\(inPlace ? ", in place" : ""))", category: .engine)
        #endif
    }

    func forwardBufferSegmentsForSession(_ requested: Int?) -> Int? {
        #if DualLayerDolbyVision
        let capped = DualLayerRouteDecision.forwardBufferSegments(
            requested: requested, usesOutputRoute: outputRouteFrameRate != nil)
        if capped != requested, let requested, let capped {
            EngineLog.emitLazy("[DualLayerOutputRoute] forwardBufferSegments \(requested) capped to \(capped): the enhancement-layer ring holds the newest packets, so a longer lead would leave the playhead without them", category: .engine)
        }
        return capped
        #else
        return requested
        #endif
    }

    func startDualLayerOutputRoute(player: AVPlayer) {
        #if DualLayerDolbyVision
        guard let route = dualLayerOutputRoute else { return }
        route.start(player: player)
        presentCurrentLayer()
        #endif
    }

    var dualLayerOutputRouteObject: AnyObject? {
        #if DualLayerDolbyVision
        return dualLayerOutputRoute
        #else
        return nil
        #endif
    }

    func stopDualLayerOutputRoute(ifStill route: AnyObject?) {
        guard let route, route === dualLayerOutputRouteObject else { return }
        stopDualLayerOutputRoute()
    }

    func stopDualLayerOutputRoute() {
        #if DualLayerDolbyVision
        guard let route = dualLayerOutputRoute else { return }
        dualLayerOutputRoute = nil
        boundView?.attachOverlay(nil)
        nativeVideoSession?.setVideoPacketTap(nil)
        route.stop()
        #endif
    }

    @discardableResult
    func handDualLayerOutputRouteToPlayer() -> Bool {
        #if DualLayerDolbyVision
        guard dualLayerOutputRoute != nil else { return false }
        stopDualLayerOutputRoute()
        EngineLog.emitLazy("[DualLayerOutputRoute] another screen took the picture (AirPlay or an external display); the route stopped and AVPlayer shows the 8.1 base layer, without the enhancement layer, until the session is rebuilt", category: .engine)
        return true
        #else
        return false
        #endif
    }
}
