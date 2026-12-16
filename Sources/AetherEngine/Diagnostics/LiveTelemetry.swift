import Foundation

/// 1 Hz live playback telemetry snapshot. Path-asymmetric fields stay nil where the active pipeline
/// does not measure them (`observedFps` on native; `avSyncGapMs`/`forwardBufferSeconds` on SW).
public struct LiveTelemetry: Equatable, Sendable {
    public let instantBitrateMbps: Double?, averageBitrateMbps: Double?, audioBridgeBitrateMbps: Double?
    public let objectAudio: ObjectAudioActivity?
    public let observedFps: Double?, droppedFrameCount: Int?, forwardBufferSeconds: Double?
    public let displayCushionSeconds: Double?, readerWindowAheadBytes: Int?, accumulatedFrameDelaySeconds: Double?
    public let cachedBytes: Int64?, softwareCacheSeekHits: UInt64?, softwareCacheSeekMisses: UInt64?, softwareCacheSourceEpoch: UInt64?
    public let networkThroughputMbps: Double?, networkTransferredBytes: Int64?, avSyncGapMs: Double?
    public let producerRestartCount: Int, muxedBytesLifetime: Int64, serverBytesSentLifetime: Int64, serverRequestCount: Int
    public let demuxerBytesFetched: Int64
    public let relayMediaReceivedBytes: Int64?, relayMediaReceivingMs: Int64?
    public let relayMediaSegmentBytes: Int64?, relayMediaSegmentReceivingMs: Int64?, relayMediaSegmentCount: Int64?
    public let audioBridgeLiveBytes: Int, rssMb: Int

    public init(
        instantBitrateMbps: Double?, averageBitrateMbps: Double?, audioBridgeBitrateMbps: Double?,
        objectAudio: ObjectAudioActivity? = nil, observedFps: Double?, droppedFrameCount: Int?,
        forwardBufferSeconds: Double?, displayCushionSeconds: Double? = nil,
        readerWindowAheadBytes: Int? = nil, accumulatedFrameDelaySeconds: Double? = nil,
        cachedBytes: Int64?, softwareCacheSeekHits: UInt64? = nil,
        softwareCacheSeekMisses: UInt64? = nil, softwareCacheSourceEpoch: UInt64? = nil,
        networkThroughputMbps: Double?, networkTransferredBytes: Int64?, avSyncGapMs: Double?,
        producerRestartCount: Int, muxedBytesLifetime: Int64, serverBytesSentLifetime: Int64,
        serverRequestCount: Int, demuxerBytesFetched: Int64,
        relayMediaReceivedBytes: Int64? = nil, relayMediaReceivingMs: Int64? = nil,
        relayMediaSegmentBytes: Int64? = nil, relayMediaSegmentReceivingMs: Int64? = nil,
        relayMediaSegmentCount: Int64? = nil, audioBridgeLiveBytes: Int, rssMb: Int
    ) {
        self.instantBitrateMbps = instantBitrateMbps; self.averageBitrateMbps = averageBitrateMbps
        self.audioBridgeBitrateMbps = audioBridgeBitrateMbps; self.objectAudio = objectAudio
        self.observedFps = observedFps; self.droppedFrameCount = droppedFrameCount
        self.forwardBufferSeconds = forwardBufferSeconds; self.displayCushionSeconds = displayCushionSeconds
        self.readerWindowAheadBytes = readerWindowAheadBytes; self.accumulatedFrameDelaySeconds = accumulatedFrameDelaySeconds
        self.cachedBytes = cachedBytes; self.softwareCacheSeekHits = softwareCacheSeekHits
        self.softwareCacheSeekMisses = softwareCacheSeekMisses; self.softwareCacheSourceEpoch = softwareCacheSourceEpoch
        self.networkThroughputMbps = networkThroughputMbps; self.networkTransferredBytes = networkTransferredBytes
        self.avSyncGapMs = avSyncGapMs; self.producerRestartCount = producerRestartCount
        self.muxedBytesLifetime = muxedBytesLifetime; self.serverBytesSentLifetime = serverBytesSentLifetime
        self.serverRequestCount = serverRequestCount; self.demuxerBytesFetched = demuxerBytesFetched
        self.relayMediaReceivedBytes = relayMediaReceivedBytes; self.relayMediaReceivingMs = relayMediaReceivingMs
        self.relayMediaSegmentBytes = relayMediaSegmentBytes; self.relayMediaSegmentReceivingMs = relayMediaSegmentReceivingMs
        self.relayMediaSegmentCount = relayMediaSegmentCount; self.audioBridgeLiveBytes = audioBridgeLiveBytes
        self.rssMb = rssMb
    }
}
