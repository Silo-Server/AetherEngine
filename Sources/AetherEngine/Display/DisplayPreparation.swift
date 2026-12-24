import Foundation
import AetherLibavutil

/// What a host knows about a title's picture before it can call `load()`, for `AetherEngine.prepareDisplay(for:)`.
public struct ExpectedVideoPresentation: Sendable, Equatable {
    public var format: VideoFormat
    public var frameRate: Double
    /// Dolby Vision profile and base layer compatibility id, when the source is Dolby Vision.
    public var dolbyVisionProfile: Int?
    public var dolbyVisionCompatibilityID: Int?

    public init(
        format: VideoFormat, frameRate: Double, dolbyVisionProfile: Int? = nil, dolbyVisionCompatibilityID: Int? = nil
    ) {
        self.format = format; self.frameRate = frameRate
        self.dolbyVisionProfile = dolbyVisionProfile; self.dolbyVisionCompatibilityID = dolbyVisionCompatibilityID
    }

    /// The transfer the base layer carries: it decides what a display without Dolby Vision is asked for.
    var baseTransfer: AVColorTransferCharacteristic {
        switch format {
        case .sdr: return AVCOL_TRC_BT709
        case .hlg: return AVCOL_TRC_ARIB_STD_B67
        case .hdr10, .hdr10Plus: return AVCOL_TRC_SMPTE2084
        case .dolbyVision:
            switch dolbyVisionCompatibilityID {
            case 4: return AVCOL_TRC_ARIB_STD_B67
            case 1, 6: return AVCOL_TRC_SMPTE2084
            case 2: return AVCOL_TRC_BT709
            default: return dolbyVisionProfile == 7 ? AVCOL_TRC_SMPTE2084 : AVCOL_TRC_UNSPECIFIED
            }
        }
    }
}

extension AetherEngine {
    /// Frames the panel's own cadence is sampled over before the write (AE#950).
    nonisolated static let displayPreparationSampleMs = 60

    /// Start the display mode switch for a title before its `load()`, while the host is still resolving the URL.
    ///
    /// The next `load()` waits for this switch instead of starting one. If the source turns out different, that load
    /// writes the right criteria as usual. `stop()` puts the display back when no load follows. Returns false when
    /// nothing was started: the engine does not own the display criteria, another engine is playing, or the rate is unknown.
    @discardableResult
    public func prepareDisplay(for expected: ExpectedVideoPresentation, options: LoadOptions = .init()) -> Bool {
        guard options.engineWritesDisplayCriteria, options.sharedOutputRole == .primary, options.matchContentEnabled,
              !options.audioOnly, let rate = FrameRateSnap.snap(expected.frameRate),
              !SharedOutputCoordinator.shared.othersActive(besides: ObjectIdentifier(self)) else { return false }
        let handling = options.dolbyVisionHandling.resolved(forDolbyVisionProfile: expected.dolbyVisionProfile)
        let baseLayerPresentable = expected.format == .dolbyVision && expected.baseTransfer != AVCOL_TRC_UNSPECIFIED
        let format = Self.rebuildClampedVideoFormat(
            sourceFormat: expected.format, baseTransfer: expected.baseTransfer, dolbyVisionHandling: handling,
            baseLayerPresentable: baseLayerPresentable,
            capabilities: Self.displayCapabilities.assertingDolbyVision(options.panelPresentsDolbyVision))
        let presentsBaseLayer = handling == .baseLayerOnly && baseLayerPresentable
        let codecTag: FourCharCode? = expected.format == .dolbyVision && !presentsBaseLayer ? 0x64766831 : nil
        EngineLog.emitLazy("[DisplayCriteria] preparing \(format) at \(String(format: "%.3f", rate)) ahead of the load", category: .engine)
        // Only a rate-only write is judged by the panel's cadence before it (AE#950).
        startDisplayPreparation(samplesCadence: format == .sdr) { [weak self] cadence in
            guard let self, !SharedOutputCoordinator.shared.othersActive(besides: ObjectIdentifier(self)) else { return .unchanged }
            return self.displayCriteria.apply(
                format: format, frameRate: rate, codecTag: codecTag, omitColorExtensions: options.omitCriteriaColorExtensions,
                cadenceToken: cadence)
        }
        return true
    }

    /// A switch an earlier call started keeps running, and this call may find nothing left to write, so
    /// `displayPreparedAhead` is only ever raised here.
    func startDisplayPreparation(
        samplesCadence: Bool, write: @escaping @MainActor (_ cadenceToken: Int?) -> DisplayCriteriaController.ApplyResult
    ) {
        displayPreparation?.cancel()
        displayPreparation = nil
        guard samplesCadence else {
            // An unchanged write keeps the switch, and the watch on it, that an earlier call started.
            guard write(nil) != .unchanged else { return }
            displayPreparationID &+= 1
            displayPreparedAhead = true
            preparedSwitchWatch?.cancel()
            preparedSwitchWatch = Task { [displayCriteria] in await displayCriteria.watchPreparedSwitch() }
            return
        }
        let cadence = displayCriteria.beginPreWriteCadence()
        displayPreparationID &+= 1
        displayPreparation = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Self.displayPreparationSampleMs))
            guard !Task.isCancelled else { self?.displayCriteria.endPreWriteCadence(token: cadence); return }
            if write(cadence) != .unchanged { self?.displayPreparedAhead = true }
        }
    }

    /// Waits for a write still being made and reports whether the load of `generation` inherits one.
    func consumeDisplayPreparation(generation: UInt64) async -> Bool {
        let awaited = displayPreparationID
        await displayPreparation?.value
        // One prepared meanwhile, and one that a newer load is waiting for, belong to that load, or to `stop()`.
        guard displayPreparationID == awaited, loadGeneration == generation else { return false }
        displayPreparation = nil
        defer { displayPreparedAhead = false }
        return displayPreparedAhead
    }

    func discardDisplayPreparation() {
        displayPreparation?.cancel(); displayPreparation = nil; displayPreparedAhead = false
        preparedSwitchWatch?.cancel(); preparedSwitchWatch = nil
    }

    /// A load that finds its own criteria already written by `prepareDisplay` still owns the switch they started.
    nonisolated static func loadCriteriaOutcome(
        _ applied: DisplayCriteriaController.ApplyResult, preparedAhead: Bool, isHDR: Bool
    ) -> DisplayCriteriaController.ApplyResult {
        guard preparedAhead, applied == .unchanged else { return applied }
        return isHDR ? .willSwitch : .applied
    }
}
