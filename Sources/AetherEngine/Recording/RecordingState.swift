import Foundation

/// Live recording lifecycle published by `AetherEngine.recordingState` (pinned in `PublicAPIDocumentationTests`).
public enum RecordingState: Sendable, Equatable {
    case idle, recording(RecordingProgress), ended(RecordingEndReason), failed(RecordingFailure)
}

/// Progress of a running recording (republished at 1 Hz).
public struct RecordingProgress: Sendable, Equatable {
    public let url: URL
    public let startedAt: Date
    public let bytesWritten: Int64
    public let durationSeconds: Double

    public init(url: URL, startedAt: Date, bytesWritten: Int64, durationSeconds: Double) {
        self.url = url; self.startedAt = startedAt; self.bytesWritten = bytesWritten; self.durationSeconds = durationSeconds
    }
}

/// Why a recording stopped without failing (file closed and playable).
public enum RecordingEndReason: Sendable, Equatable { case stoppedByHost, sourceReset, sessionEnded }

/// Why a recording could not start or continue.
public enum RecordingFailure: Sendable, Equatable, Error {
    case unsupportedRoute(VideoRoute), notLive, alreadyRecording(URL), cannotCreateFile(String)
    case diskFull(bytesWritten: Int64), writeFailed(String)
    case writeTooSlow(bytesWritten: Int64, queuedBytesDropped: Int64), noStreamsToCopy
}
