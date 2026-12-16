/// Who writes `AVDisplayManager.preferredDisplayCriteria` for a load (AE#842). See `LoadOptions.displayCriteriaOwner`.
public enum DisplayCriteriaOwner: String, Sendable, Equatable {
    /// Engine writes range and rate before load and waits for the switch (default).
    case engine
    /// AVKit writes criteria from `AVPlayerItem` during load (`suppressDisplayCriteria = true` is the legacy spelling).
    case avKit
    /// Host manages criteria before `load()`; engine never writes, still reads the panel and waits out active switches.
    case host
}

extension LoadOptions {
    /// Explicit `displayCriteriaOwner != .engine` wins; otherwise `suppressDisplayCriteria` maps to `.avKit`.
    var effectiveDisplayCriteriaOwner: DisplayCriteriaOwner {
        displayCriteriaOwner != .engine ? displayCriteriaOwner : (suppressDisplayCriteria ? .avKit : .engine)
    }

    var engineWritesDisplayCriteria: Bool { effectiveDisplayCriteriaOwner == .engine }
    var awaitsInboundCriteriaWrite: Bool { effectiveDisplayCriteriaOwner == .avKit }
    var creditsElapsedLoadTimeAgainstBriefPlayGate: Bool { engineWritesDisplayCriteria && !awaitsInboundCriteriaWrite }
}
