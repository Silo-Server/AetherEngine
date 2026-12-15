import Foundation

/// Ordered startup checkpoints recorded as real load work finishes (#361).
public enum StartupCheckpoint: Int, CaseIterable, Sendable, Comparable {
    case dispatched = 0
    case sourceOpened
    case containerOpened
    case streamsProbed
    case displayPrepared
    case routed
    case sessionConstructed
    case ready
    case presenting

    public static func < (lhs: StartupCheckpoint, rhs: StartupCheckpoint) -> Bool { lhs.rawValue < rhs.rawValue }
    static var total: Int { StartupCheckpoint.allCases.count - 1 }

    init(openStage: DemuxerOpenStage) {
        switch openStage {
        case .sourceOpened:    self = .sourceOpened
        case .containerOpened: self = .containerOpened
        case .streamsProbed:   self = .streamsProbed
        }
    }
}

/// Work currently in flight between the last completed checkpoint and the next one (#361).
public enum StartupStage: String, Sendable, Equatable {
    case connecting, openingContainer, analyzingStreams, preparingDisplay, selectingRoute
    case buildingSession, preparingPlayback, awaitingFirstFrame, presenting
}

/// Snapshot of one load's startup progress, scoped to its user-visible startup generation (#361).
public struct StartupProgress: Sendable, Equatable {
    public let generation: UInt64
    public let checkpoint: StartupCheckpoint

    public init(generation: UInt64, checkpoint: StartupCheckpoint) {
        self.generation = generation
        self.checkpoint = checkpoint
    }

    public var completed: Int { checkpoint.rawValue }
    public var total: Int { StartupCheckpoint.total }
    public var fraction: Double { Double(completed) / Double(total) }

    public var stage: StartupStage {
        switch checkpoint {
        case .dispatched:         return .connecting
        case .sourceOpened:       return .openingContainer
        case .containerOpened:    return .analyzingStreams
        case .streamsProbed:      return .preparingDisplay
        case .displayPrepared:    return .selectingRoute
        case .routed:             return .buildingSession
        case .sessionConstructed: return .preparingPlayback
        case .ready:              return .awaitingFirstFrame
        case .presenting:         return .presenting
        }
    }

    public var isComplete: Bool { checkpoint == .presenting }

    static func advanced(from current: StartupProgress?, to checkpoint: StartupCheckpoint, generation: UInt64) -> StartupProgress? {
        guard let current, current.generation == generation, checkpoint > current.checkpoint else { return nil }
        return StartupProgress(generation: generation, checkpoint: checkpoint)
    }
}
