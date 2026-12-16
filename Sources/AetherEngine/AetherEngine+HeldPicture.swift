import AVFoundation
import Combine
import Foundation

extension AetherEngine {

    static let heldPictureTimeoutSeconds: Double = 8
    static let heldPictureDolbyVisionBudgetSeconds: Double = 3
    static let heldPictureReshapedSize = CGSize(width: 960, height: 540)
    static let defaultHeldPictureFrameWaitSeconds: Double = 0.5
    static let heldPictureProbeAfterMissSeconds: Double = 0.15
    static let outgoingPictureCapSecondsDefault: Double = 60

    static func heldPictureFrameWait(seconds: Double, afterMiss: Bool = false) -> Duration {
        guard seconds.isFinite, seconds > 0 else { return .zero }
        var capped = min(seconds, heldPictureDolbyVisionBudgetSeconds)
        if afterMiss { capped = min(capped, heldPictureProbeAfterMissSeconds) }
        return .milliseconds(Int64((capped * 1000).rounded()))
    }

    private func recordHeldSkip(_ reason: String, logLabel: String, message: String? = nil) {
        heldPictureLastSkip = reason
        EngineLog.emitLazy("[AetherEngine] \(logLabel): \(message ?? "skipped (\(reason))")", category: .engine)
    }

    /// Hold the outgoing video frame across an in-place item swap or software rebuild (AE#711).
    func holdPictureAcrossItemSwap() async {
        releaseHeldPicture(reason: nil)
        guard let view: any HeldStillSurface = boundStillView ?? boundView else {
            recordHeldSkip("no surface bound", logLabel: "held picture"); return
        }
        guard view !== outgoingPictureView else {
            recordHeldSkip("surface holds the host's outgoing picture", logLabel: "held picture"); return
        }
        guard let shown = await showOutgoingPicture(
            on: view, logLabel: "held picture",
            isCurrent: { [weak self] in (self?.boundStillView ?? self?.boundView) === view }
        ) else { return }
        armHeldPicture(on: view, route: shown.route, nativeSource: shown.nativeSource)
    }

    private func showOutgoingPicture(
        on view: any HeldStillSurface, logLabel: String, pausesFirst: Bool = false,
        outlivesSession: Bool = false, isCurrent: @escaping () -> Bool
    ) async -> (route: String, nativeSource: NativeAVPlayerHost?)? {
        let nativeSource = nativeHost
        let softwareSource = nativeSource == nil ? softwareHost : nil
        if let skip = (nativeSource == nil && softwareSource == nil) ? "no video host"
            : Self.heldPictureSkipReason(pictureInPictureActive: pictureInPictureActive,
                                         externalPlaybackActive: Self.externalPlaybackActive(nativeSource)) {
            recordHeldSkip(skip, logLabel: logLabel); return nil
        }
        heldPictureLastSkip = nil
        if pausesFirst { pause() }
        let generation = loadGeneration
        let started = ContinuousClock.now

        if let host = nativeSource,
           Self.heldPictureNeedsReshaping(videoFormat: videoFormat, dolbyVisionProfile: sourceDVProfile),
           !OptionalComponent.dolbyVisionStillReshaping.isBuiltIn {
            let shown = await holdThroughCompositor(host: host, view: view, generation: generation, started: started,
                                                    logLabel: logLabel, outlivesSession: outlivesSession, isCurrent: isCurrent)
            return shown ? ("Dolby Vision compositor", host) : nil
        }

        let held: (frame: CVPixelBuffer, isHDR: Bool, route: String)?
        if let host = nativeSource {
            if Self.heldPictureNeedsReshaping(videoFormat: videoFormat, dolbyVisionProfile: sourceDVProfile) {
                held = await reshapedDolbyVisionStill(itemSeconds: host.avPlayer.currentTime().seconds)
                    .map { ($0, false, "Dolby Vision reshaped") }
            } else {
                let wait = Self.heldPictureFrameWait(seconds: heldPictureFrameWaitSeconds, afterMiss: heldPictureNativeReadMissed)
                let frame = wait > .zero ? await host.captureDisplayedFrame(timeout: wait) : nil
                if frame != nil {
                    heldPictureNativeReadMissed = false
                } else if wait > .zero, ContinuousClock.now - started >= wait, nativeHost === host {
                    heldPictureNativeReadMissed = true
                }
                held = frame.map { ($0, Self.heldPictureIsHDR(videoFormat), "native output") }
            }
        } else if let host = softwareSource {
            held = host.displayedFrame().map { ($0, Self.heldPictureIsHDR(videoFormat), "software renderer") }
        } else {
            held = nil
        }
        guard let held else {
            recordHeldSkip("no frame from the outgoing picture", logLabel: logLabel, message: "no frame from the outgoing picture"); return nil
        }
        guard loadGeneration == generation, nativeHost === nativeSource, softwareHost === softwareSource, isCurrent() else {
            recordHeldSkip("superseded while the frame was read", logLabel: logLabel, message: "superseded while the frame was read"); return nil
        }
        guard view.showStill(held.frame, gravity: effectiveVideoGravity, isHDR: held.isHDR) else {
            recordHeldSkip("frame could not be wrapped for display", logLabel: logLabel, message: "frame could not be wrapped for display"); return nil
        }
        EngineLog.emitLazy("[AetherEngine] \(logLabel): up after \(Self.milliseconds(ContinuousClock.now - started))ms (\(held.route), \(CVPixelBufferGetWidth(held.frame))x\(CVPixelBufferGetHeight(held.frame)), hdr=\(held.isHDR))", category: .engine)
        return (held.route, nativeSource)
    }

    private func holdThroughCompositor(
        host: NativeAVPlayerHost, view: any HeldStillSurface, generation: UInt64, started: ContinuousClock.Instant,
        logLabel: String, outlivesSession: Bool, isCurrent: () -> Bool
    ) async -> Bool {
        let itemSeconds = host.avPlayer.currentTime().seconds
        guard let session = nativeVideoSession else { return false }
        let built = await BlockingWork.detached(priority: .userInitiated) { [session] in
            session.compositorHoldFile(atSeconds: itemSeconds)
        }.value
        guard let built else {
            recordHeldSkip("no frame from the outgoing picture", logLabel: logLabel, message: "no resident segment for the compositor hold"); return false
        }
        var hold = built
        var ownedFile: URL?
        if outlivesSession {
            let moved = FileManager.default.temporaryDirectory.appendingPathComponent("aether-outgoing-hold-\(UUID().uuidString).mp4")
            guard (try? FileManager.default.moveItem(at: built.url, to: moved)) != nil else {
                recordHeldSkip("no frame from the outgoing picture", logLabel: logLabel, message: "the compositor hold file could not be kept"); return false
            }
            hold = (moved, built.offsetSeconds); ownedFile = moved
        }
        let elapsed = ContinuousClock.now - started
        let spent = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        let shown = await view.showCompositorStill(
            file: hold.url, pastFirstFrameBy: hold.offsetSeconds, gravity: effectiveVideoGravity,
            budgetSeconds: max(0.2, Self.heldPictureDolbyVisionBudgetSeconds - spent), deletesFileOnClear: ownedFile != nil)
        guard shown else {
            recordHeldSkip("no frame from the outgoing picture", logLabel: logLabel, message: "the compositor hold did not become displayable"); return false
        }
        guard loadGeneration == generation, nativeHost === host, isCurrent() else {
            view.clearStill()
            recordHeldSkip("superseded while the frame was read", logLabel: logLabel, message: "superseded while the frame was read"); return false
        }
        EngineLog.emitLazy("[AetherEngine] \(logLabel): up after \(Self.milliseconds(ContinuousClock.now - started))ms (Dolby Vision compositor, item \(String(format: "%.3f", itemSeconds))s)", category: .engine)
        return true
    }

    /// Hold the outgoing frame on a host-owned `AetherStillView` across the host's next `load()` (AE#1113).
    @discardableResult
    public func holdOutgoingPicture(on view: AetherStillView) async -> Bool {
        releaseOutgoingPicture(reason: nil)
        if heldPictureView === view { releaseHeldPicture(reason: "the host holds its outgoing picture here") }
        let token = outgoingPictureToken
        guard let shown = await showOutgoingPicture(
            on: view, logLabel: "outgoing picture", pausesFirst: true, outlivesSession: true,
            isCurrent: { [weak self] in self?.outgoingPictureToken == token }
        ) else { return false }
        armOutgoingPicture(on: view, token: token, route: shown.route)
        return true
    }

    /// Dismiss the picture shown by `holdOutgoingPicture(on:)`. Idempotent.
    public func releaseOutgoingPicture() { releaseOutgoingPicture(reason: "released by the host") }

    func releaseOutgoingPicture(reason: String?) {
        outgoingPictureToken &+= 1
        outgoingPictureWatches.removeAll()
        outgoingPictureTimers.forEach { $0.cancel() }
        outgoingPictureTimers.removeAll()
        outgoingPictureSawNextFrame = false
        guard let view = outgoingPictureView else { return }
        view.clearStill()
        outgoingPictureView = nil
        outgoingPictureLastRelease = reason
        if let reason, let shownAt = outgoingPictureShownAt {
            EngineLog.emitLazy("[AetherEngine] outgoing picture: released after \(Self.milliseconds(ContinuousClock.now - shownAt))ms (\(reason))", category: .engine)
        }
        outgoingPictureShownAt = nil
    }

    private func armOutgoingPicture(on view: AetherStillView, token: Int, route: String) {
        outgoingPictureView = view
        outgoingPictureShownAt = .now
        outgoingPictureLastRoute = route
        outgoingPictureLastRelease = nil
        let heldGeneration = loadGeneration
        $hasFirstFrameReadyForDisplay
            .sink { [weak self] ready in
                MainActor.assumeIsolated {
                    guard let self, ready, self.loadGeneration != heldGeneration,
                          self.outgoingPictureToken == token, !self.outgoingPictureSawNextFrame else { return }
                    self.outgoingPictureSawNextFrame = true
                    if let shownAt = self.outgoingPictureShownAt {
                        EngineLog.emitLazy("[AetherEngine] outgoing picture: next item's first frame after \(Self.milliseconds(ContinuousClock.now - shownAt))ms, left to the host", category: .engine)
                    }
                    self.scheduleOutgoingPictureRelease(token: token, after: self.outgoingPictureGraceSeconds,
                                                        reason: "timeout after the next first frame")
                }
            }
            .store(in: &outgoingPictureWatches)
        $state
            .sink { [weak self] state in
                let reason: String
                switch state {
                case .error: reason = "next load failed"
                case .idle: reason = "next load ended without a picture"
                default: return
                }
                MainActor.assumeIsolated {
                    guard let self, self.loadGeneration != heldGeneration, self.outgoingPictureToken == token else { return }
                    self.releaseOutgoingPicture(reason: reason)
                }
            }
            .store(in: &outgoingPictureWatches)
        scheduleOutgoingPictureRelease(token: token, after: outgoingPictureCapSeconds, reason: "no next picture", onlyBeforeNextFrame: true)
    }

    private func scheduleOutgoingPictureRelease(token: Int, after seconds: Double, reason: String, onlyBeforeNextFrame: Bool = false) {
        outgoingPictureTimers.append(Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard let self, self.outgoingPictureToken == token, self.outgoingPictureView != nil,
                  !(onlyBeforeNextFrame && self.outgoingPictureSawNextFrame) else { return }
            self.releaseOutgoingPicture(reason: reason)
        })
    }

    private func armHeldPicture(on view: any HeldStillSurface, route: String, nativeSource: NativeAVPlayerHost?) {
        heldPictureView = view
        heldPictureLastRoute = route
        heldPictureShownAt = .now
        heldPictureToken &+= 1
        let token = heldPictureToken
        if let host = nativeSource {
            let heldSession = host.sessionID
            heldPictureRelease = host.$isVideoReadyForDisplay
                .filter { [weak host] ready in ready && (host?.sessionID ?? heldSession) != heldSession }
                .first()
                .sink { [weak self] _ in
                    MainActor.assumeIsolated { self?.releaseHeldPicture(reason: "first frame of the next item") }
                }
        } else {
            heldPictureAwaitsSoftwareHost = true
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.heldPictureTimeoutSeconds))
            guard let self, self.heldPictureToken == token, self.heldPictureView != nil else { return }
            self.releaseHeldPicture(reason: "timeout")
        }
    }

    private static func externalPlaybackActive(_ host: NativeAVPlayerHost?) -> Bool {
        #if os(visionOS)
        return false
        #else
        return host?.avPlayer.isExternalPlaybackActive ?? false
        #endif
    }

    func armHeldPictureRelease(onSoftwareHost host: SoftwarePlaybackHost) {
        guard heldPictureAwaitsSoftwareHost, heldPictureView != nil else { return }
        heldPictureAwaitsSoftwareHost = false
        heldPictureRelease = host.$isVideoReadyForDisplay
            .first(where: { $0 })
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.releaseHeldPicture(reason: "first frame of the next host") }
            }
    }

    private func reshapedDolbyVisionStill(itemSeconds: Double) async -> CVPixelBuffer? {
        guard !isLive, itemSeconds.isFinite, let session = nativeVideoSession,
              let source = session.scrubThumbnailSource(atSeconds: itemSeconds),
              let reader = source.makeReader() else { return nil }
        let extractor = FrameExtractor(reader: reader, formatHint: "mp4")
        let offset = max(0, itemSeconds - source.startSeconds)
        let image = await withTaskGroup(of: CGImage?.self) { group -> CGImage? in
            group.addTask { await extractor.snapshot(afterFirstFrameBy: offset, maxSize: Self.heldPictureReshapedSize) }
            group.addTask { try? await Task.sleep(for: .seconds(Self.heldPictureDolbyVisionBudgetSeconds)); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        Task { await extractor.shutdown() }
        return image.flatMap(Self.pixelBuffer(from:))
    }

    nonisolated static func pixelBuffer(from image: CGImage) -> CVPixelBuffer? {
        let attributes: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: String](),
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        ]
        var buffer: CVPixelBuffer?
        guard CVPixelBufferCreate(kCFAllocatorDefault, image.width, image.height, kCVPixelFormatType_32BGRA,
                                  attributes as CFDictionary, &buffer) == kCVReturnSuccess,
              let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
        return buffer
    }

    nonisolated static func heldPictureNeedsReshaping(videoFormat: VideoFormat, dolbyVisionProfile: Int?) -> Bool {
        videoFormat == .dolbyVision
            && (VideoRoutingPolicy.hevcDolbyVisionHasIPTBase(dolbyVisionProfile) || dolbyVisionProfile == 10)
    }

    nonisolated static func heldPictureIsHDR(_ format: VideoFormat) -> Bool { format != .sdr }

    func releaseHeldPicture(reason: String?) {
        heldPictureRelease?.cancel()
        heldPictureRelease = nil
        heldPictureAwaitsSoftwareHost = false
        guard let view = heldPictureView else { return }
        view.clearStill()
        heldPictureView = nil
        heldPictureLastRelease = reason
        if let reason, let shownAt = heldPictureShownAt {
            EngineLog.emitLazy("[AetherEngine] held picture: released after \(Self.milliseconds(ContinuousClock.now - shownAt))ms (\(reason))", category: .engine)
        }
        heldPictureShownAt = nil
    }

    nonisolated static func heldPictureSkipReason(pictureInPictureActive: Bool, externalPlaybackActive: Bool) -> String? {
        if pictureInPictureActive { return "picture in picture" }
        if externalPlaybackActive { return "external playback" }
        return nil
    }

    private nonisolated static func milliseconds(_ duration: Duration) -> Int {
        Int(duration.components.seconds * 1000 + duration.components.attoseconds / 1_000_000_000_000_000)
    }
}
