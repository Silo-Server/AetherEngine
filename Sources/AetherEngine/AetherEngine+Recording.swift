import AetherLibavcodec
import AetherLibavutil
import Foundation

public extension AetherEngine {

    /// Stream-copy the active live session to MPEG-TS at `url` using the existing connection (no second origin connection).
    func startRecording(to url: URL) async throws {
        let generation = loadGeneration
        let stopSerial = recordingStopSerial
        await recordingFinish?.value
        guard loadGeneration == generation, recordingStopSerial == stopSerial else { throw CancellationError() }
        if case .recording(let progress) = recordingState { throw RecordingFailure.alreadyRecording(progress.url) }
        guard isLive else { throw RecordingFailure.notLive }
        let route = videoRoute
        guard route == .loopback || route == .software, let host = currentRecordingHost() else {
            throw RecordingFailure.unsupportedRoute(route)
        }
        let descriptors = host.recordingStreamDescriptors()
        let writer = try LiveRecordingWriter(
            url: url, streams: descriptors, ceilingBytes: Self.recordingQueueCeilingBytes,
            onFailure: makeRecordingFailureHandler())
        activeRecording = writer
        activeRecordingHost = host
        host.setRecordingSink(writer)
        recordingState = .recording(RecordingProgress(url: url, startedAt: Date(), bytesWritten: 0, durationSeconds: 0))
        startRecordingProgressTimer()
        EngineLog.emitLazy("[Recording] started route=\(route.rawValue) streams=\(descriptors.count) url=\(url.lastPathComponent)", category: .session)
    }

    /// End the active recording and finalize the output file. Idempotent.
    func stopRecording() async {
        recordingStopSerial &+= 1
        endRecordingIfRunning(reason: .stoppedByHost)
        await recordingFinish?.value
    }
}

extension AetherEngine {

    /// Recording handoff queue ceiling (16 MiB; pinned by `LiveRecordingCeilingTests`).
    static let recordingQueueCeilingBytes = 16 * 1024 * 1024
    static let recordingProgressInterval: TimeInterval = 1.0

    func currentRecordingHost() -> LiveRecordingHost? {
        if let producer = nativeVideoSession?.producer { return producer }
        if let software = softwareHost { return software }
        return nil
    }

    func endRecordingIfRunning(reason: RecordingEndReason) {
        guard let writer = activeRecording else { return }
        (activeRecordingHost as? LiveRecordingHost)?.setRecordingSink(nil)
        activeRecordingHost = nil
        activeRecording = nil
        stopRecordingProgressTimer()
        let generation = recordingGeneration
        let previous = recordingFinish
        recordingFinish = Task { [weak self] in
            await previous?.value
            let failure = await BlockingWork.detached(priority: .utility) { writer.finish(reason: reason) }.value
            guard let self, self.recordingGeneration == generation else { return }
            if let failure {
                self.recordingState = .failed(failure)
                EngineLog.emitLazy("[Recording] failed: \(failure)", category: .session)
            } else {
                self.recordingState = .ended(reason)
            }
        }
    }

    func makeRecordingFailureHandler() -> @Sendable (RecordingFailure) -> Void {
        recordingGeneration &+= 1
        let generation = recordingGeneration
        return { [weak self] failure in
            Task { @MainActor in self?.recordingDidFail(failure, generation: generation) }
        }
    }

    func recordingDidFail(_ failure: RecordingFailure, generation: UInt64) {
        guard activeRecording != nil, generation == recordingGeneration else {
            EngineLog.emitLazy("[Recording] failure of an earlier recording ignored: \(failure)", category: .session)
            return
        }
        (activeRecordingHost as? LiveRecordingHost)?.setRecordingSink(nil)
        activeRecordingHost = nil
        activeRecording = nil
        stopRecordingProgressTimer()
        recordingState = .failed(failure)
        EngineLog.emitLazy("[Recording] failed: \(failure)", category: .session)
    }

    func startRecordingProgressTimer() {
        stopRecordingProgressTimer()
        let timer = Timer(timeInterval: Self.recordingProgressInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.publishRecordingProgress() }
        }
        RunLoop.main.add(timer, forMode: .common)
        recordingProgressTimer = timer
    }

    func stopRecordingProgressTimer() {
        recordingProgressTimer?.invalidate()
        recordingProgressTimer = nil
    }

    private func publishRecordingProgress() {
        guard let writer = activeRecording, case .recording(let previous) = recordingState else { return }
        let next = RecordingProgress(url: previous.url, startedAt: previous.startedAt,
                                     bytesWritten: writer.bytesWritten,
                                     durationSeconds: Date().timeIntervalSince(previous.startedAt))
        guard next != previous else { return }
        recordingState = .recording(next)
    }
}

#if DEBUG
extension AetherEngine {
    func _testSetLiveRoute(isLive: Bool, route: VideoRoute) {
        self.isLive = isLive
        self.videoRoute = route
    }

    final class TestRecordingHost: LiveRecordingHost {
        nonisolated(unsafe) private let parameters: UnsafeMutablePointer<AVCodecParameters>
        private(set) var installedSink: LiveRecordingSink?

        init() {
            let p = avcodec_parameters_alloc()!
            p.pointee.codec_type = AVMEDIA_TYPE_VIDEO
            p.pointee.codec_id = AV_CODEC_ID_H264
            p.pointee.width = 640
            p.pointee.height = 360
            parameters = p
        }

        deinit {
            var p: UnsafeMutablePointer<AVCodecParameters>? = parameters
            avcodec_parameters_free(&p)
        }

        func recordingStreamDescriptors() -> [RecordingStreamDescriptor] {
            [RecordingStreamDescriptor(sourceStreamIndex: 0, timeBaseNum: 1, timeBaseDen: 90000,
                                       codecParameters: parameters, isVideo: true)]
        }

        func setRecordingSink(_ sink: LiveRecordingSink?) { installedSink = sink }
    }

    func _testStartRecordingWithStubHost(
        to url: URL, host: TestRecordingHost, ceilingBytes: Int = AetherEngine.recordingQueueCeilingBytes
    ) throws {
        _testSetLiveRoute(isLive: true, route: .loopback)
        let writer = try LiveRecordingWriter(
            url: url, streams: host.recordingStreamDescriptors(),
            ceilingBytes: ceilingBytes, onFailure: makeRecordingFailureHandler())
        activeRecording = writer
        activeRecordingHost = host
        host.setRecordingSink(writer)
        recordingState = .recording(RecordingProgress(url: url, startedAt: Date(), bytesWritten: 0, durationSeconds: 0))
    }
}
#endif
