import Foundation
import os
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

/// One source stream a recording copies; `codecParameters` is borrowed and copied at writer init.
struct RecordingStreamDescriptor {
    let sourceStreamIndex: Int32, timeBaseNum: Int32, timeBaseDen: Int32
    let codecParameters: UnsafeMutablePointer<AVCodecParameters>?, isVideo: Bool
}

/// Non-blocking demux-thread tap contract for live recording.
protocol LiveRecordingSink: AnyObject, Sendable {
    func accept(packetBytes: UnsafeRawBufferPointer, sourceStreamIndex: Int32,
                pts: Int64, dts: Int64, duration: Int64, isKeyframe: Bool)
    func accept(packet: UnsafePointer<AVPacket>)
}

extension LiveRecordingSink {
    func accept(packet: UnsafePointer<AVPacket>) {
        guard let data = packet.pointee.data, packet.pointee.size > 0 else { return }
        accept(packetBytes: UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size)),
               sourceStreamIndex: packet.pointee.stream_index, pts: packet.pointee.pts,
               dts: packet.pointee.dts, duration: packet.pointee.duration,
               isKeyframe: (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0)
    }
}

/// Route-level live recording seam implemented by `HLSSegmentProducer` and `SoftwarePlaybackHost`.
@MainActor protocol LiveRecordingHost: AnyObject {
    func recordingStreamDescriptors() -> [RecordingStreamDescriptor]
    func setRecordingSink(_ sink: LiveRecordingSink?)
}

/// Byte-bounded, non-blocking handoff from the demux thread to the serial recording writer queue.
final class LiveRecordingQueue: @unchecked Sendable {
    struct QueuedPacket: @unchecked Sendable {
        var bytes: Data, sourceStreamIndex: Int32, pts: Int64, dts: Int64, duration: Int64, isKeyframe: Bool
        fileprivate var avBuffer: UnsafeMutablePointer<AVBufferRef>?, avData: UnsafeMutablePointer<UInt8>?
        fileprivate var clonedPacket: UnsafeMutablePointer<AVPacket>?
        fileprivate let byteCount: Int

        init(bytes: Data, sourceStreamIndex: Int32, pts: Int64, dts: Int64, duration: Int64, isKeyframe: Bool) {
            self.init(bytes: bytes, sourceStreamIndex: sourceStreamIndex, pts: pts, dts: dts,
                      duration: duration, isKeyframe: isKeyframe, byteCount: bytes.count)
        }

        fileprivate init(
            bytes: Data = Data(), sourceStreamIndex: Int32, pts: Int64, dts: Int64, duration: Int64, isKeyframe: Bool,
            avBuffer: UnsafeMutablePointer<AVBufferRef>? = nil, avData: UnsafeMutablePointer<UInt8>? = nil,
            clonedPacket: UnsafeMutablePointer<AVPacket>? = nil, byteCount: Int
        ) {
            self.bytes = bytes; self.sourceStreamIndex = sourceStreamIndex
            self.pts = pts; self.dts = dts; self.duration = duration; self.isKeyframe = isKeyframe
            self.avBuffer = avBuffer; self.avData = avData; self.clonedPacket = clonedPacket; self.byteCount = byteCount
        }

        fileprivate mutating func releaseOwnedBuffers() {
            if avBuffer != nil { av_buffer_unref(&avBuffer) }
            if clonedPacket != nil { av_packet_free(&clonedPacket) }
        }
    }

    private struct State {
        var pending: [QueuedPacket] = [], pendingBytes = 0, droppedBytes: Int64 = 0, draining = false, finished = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State()), ceilingBytes: Int, drain: (QueuedPacket) -> Void
    private let queue = DispatchQueue(label: "de.superuser404.aether.recording.write", qos: .utility)
    var droppedBytes: Int64 { state.withLockUnchecked { $0.droppedBytes } }

    init(ceilingBytes: Int, drain: @escaping (QueuedPacket) -> Void) { self.ceilingBytes = ceilingBytes; self.drain = drain }

    deinit {
        var leftovers = state.withLockUnchecked { s -> [QueuedPacket] in var o: [QueuedPacket] = []; swap(&o, &s.pending); return o }
        for i in leftovers.indices { leftovers[i].releaseOwnedBuffers() }
    }

    @discardableResult
    func offer(_ item: QueuedPacket) -> Bool {
        let (accepted, needsPump) = state.withLockUnchecked { s -> (Bool, Bool) in
            if s.finished { return (false, false) }
            if s.pendingBytes + item.byteCount > ceilingBytes { s.droppedBytes += Int64(item.byteCount); return (false, false) }
            s.pending.append(item); s.pendingBytes += item.byteCount
            let wake = !s.draining; if wake { s.draining = true }
            return (true, wake)
        }
        if !accepted { var rejected = item; rejected.releaseOwnedBuffers(); return false }
        if needsPump { queue.async { [weak self] in self?.pump() } }
        return true
    }

    func finish() { state.withLockUnchecked { $0.finished = true }; queue.sync { pump() } }

    /// Audit REC-1: swaps whole backlog batches to avoid O(N^2) removeFirst while decrementing pendingBytes per write.
    private func pump() {
        while true {
            let batch = state.withLockUnchecked { s -> [QueuedPacket] in
                guard !s.pending.isEmpty else { s.draining = false; return [] }
                var o: [QueuedPacket] = []; swap(&o, &s.pending); return o
            }
            guard !batch.isEmpty else { return }
            for item in batch { drain(item); state.withLockUnchecked { $0.pendingBytes -= item.byteCount } }
        }
    }
}

/// Stream-copies live source packets into a crash-safe MPEG-TS file (AE#560).
/// Uses zero-copy `av_buffer_ref`/`av_packet_clone` on `accept(packet:)`, single-copy padded
/// `AVBufferRef` on `accept(packetBytes:)`, and a persistent reusable `AVPacket` on the writer queue.
final class LiveRecordingWriter: LiveRecordingSink, @unchecked Sendable {
    private struct StreamMapping { let out: Int32; let inTb: AVRational; var outTb: AVRational }
    private struct State {
        var ctx: UnsafeMutablePointer<AVFormatContext>?
        var bytesWritten: Int64 = 0, closed = false, sawFirstKeyframe = false
        var reportedFailure = false, teardownScheduled = false, pendingFailure: RecordingFailure? = nil
    }

    private let state: OSAllocatedUnfairLock<State>
    private let mapping: [Int32: StreamMapping], videoSourceStreamIndex: Int32?, teardownGroup = DispatchGroup()
    private var queue: LiveRecordingQueue!
    // Writer-queue-only state (no lock required).
    private var writePacket: UnsafeMutablePointer<AVPacket>?, lastOutDts: [Int32: Int64] = [:]
    private var repairedDtsCount = 0, droppedPacketCount = 0, consecutiveRejections = 0
    private static let maxConsecutiveRejections = 64
    private let url: URL, onFailure: @Sendable (RecordingFailure) -> Void

    var bytesWritten: Int64 { state.withLockUnchecked { $0.bytesWritten } }
    var isClosed: Bool { state.withLockUnchecked { $0.closed } }
    var droppedBytes: Int64 { queue.droppedBytes }
    #if DEBUG
    nonisolated(unsafe) var beforeWriteForTesting: (@Sendable () -> Void)?
    #endif

    init(url: URL, streams: [RecordingStreamDescriptor], ceilingBytes: Int,
         onFailure: @escaping @Sendable (RecordingFailure) -> Void) throws {
        self.url = url; self.onFailure = onFailure
        let copyable = streams.filter { $0.codecParameters != nil }
        guard !copyable.isEmpty else { throw RecordingFailure.noStreamsToCopy }

        var allocated: UnsafeMutablePointer<AVFormatContext>?
        let path = url.path
        func fail(_ m: String) -> RecordingFailure { .cannotCreateFile(m) }
        guard avformat_alloc_output_context2(&allocated, nil, "mpegts", path) >= 0, let context = allocated else {
            throw fail("could not allocate an mpegts output context")
        }
        var builtMapping: [Int32: StreamMapping] = [:], videoIndex: Int32?, reusablePkt: UnsafeMutablePointer<AVPacket>?
        do {
            guard let pkt = av_packet_alloc() else { throw fail("could not allocate a writer packet") }
            reusablePkt = pkt
            for d in copyable {
                guard let outStream = avformat_new_stream(context, nil) else { throw fail("could not allocate an output stream") }
                guard avcodec_parameters_copy(outStream.pointee.codecpar, d.codecParameters) >= 0 else { throw fail("could not copy codec parameters") }
                outStream.pointee.codecpar.pointee.codec_tag = 0
                if d.isVideo { videoIndex = d.sourceStreamIndex }
                builtMapping[d.sourceStreamIndex] = StreamMapping(
                    out: outStream.pointee.index, inTb: AVRational(num: d.timeBaseNum, den: d.timeBaseDen), outTb: outStream.pointee.time_base)
            }
            guard avio_open(&context.pointee.pb, path, AVIO_FLAG_WRITE) >= 0 else { throw fail("could not open \(path) for writing") }
            // #560/#574: `make_zero` rebases from the earliest interleaved packet across streams.
            var options: OpaquePointer?; defer { av_dict_free(&options) }
            av_dict_set(&options, "avoid_negative_ts", "make_zero", 0)
            guard avformat_write_header(context, &options) >= 0 else { avio_closep(&context.pointee.pb); throw fail("could not write the mpegts header") }
        } catch {
            if reusablePkt != nil { av_packet_free(&reusablePkt) }
            avformat_free_context(context); throw error
        }
        for (src, m) in builtMapping {
            if let s = context.pointee.streams[Int(m.out)] { builtMapping[src] = StreamMapping(out: m.out, inTb: m.inTb, outTb: s.pointee.time_base) }
        }
        self.mapping = builtMapping; self.videoSourceStreamIndex = videoIndex; self.writePacket = reusablePkt
        self.state = OSAllocatedUnfairLock(uncheckedState: State(ctx: context))
        self.queue = LiveRecordingQueue(ceilingBytes: ceilingBytes) { [weak self] item in self?.write(item) }
    }

    deinit {
        if writePacket != nil { av_packet_free(&writePacket) }
        state.withLockUnchecked { s in
            if let c = s.ctx { avio_closep(&c.pointee.pb); avformat_free_context(c); s.ctx = nil }
        }
    }

    private func shouldAccept(sourceStreamIndex: Int32, isKeyframe: Bool) -> Bool {
        guard mapping[sourceStreamIndex] != nil else { return false }
        let arms = isKeyframe && (videoSourceStreamIndex == nil || sourceStreamIndex == videoSourceStreamIndex)
        return state.withLockUnchecked { s -> Bool in if arms { s.sawFirstKeyframe = true }; return !s.closed && s.sawFirstKeyframe }
    }

    func accept(packet: UnsafePointer<AVPacket>) {
        let p = packet.pointee, isKey = (p.flags & AV_PKT_FLAG_KEY) != 0, size = Int(p.size)
        guard shouldAccept(sourceStreamIndex: p.stream_index, isKeyframe: isKey), size > 0, let data = p.data else { return }
        if let buf = p.buf {
            if p.side_data_elems == 0, let ref = av_buffer_ref(buf) {
                enqueue(.init(sourceStreamIndex: p.stream_index, pts: p.pts, dts: p.dts, duration: p.duration,
                              isKeyframe: isKey, avBuffer: ref, avData: data, byteCount: size)); return
            }
            if let cloned = av_packet_clone(packet) {
                enqueue(.init(sourceStreamIndex: p.stream_index, pts: p.pts, dts: p.dts, duration: p.duration,
                              isKeyframe: isKey, clonedPacket: cloned, byteCount: size)); return
            }
        }
        enqueueCopied(UnsafeRawBufferPointer(start: data, count: size),
                      sourceStreamIndex: p.stream_index, pts: p.pts, dts: p.dts, duration: p.duration, isKeyframe: isKey)
    }

    func accept(packetBytes: UnsafeRawBufferPointer, sourceStreamIndex: Int32,
                pts: Int64, dts: Int64, duration: Int64, isKeyframe: Bool) {
        guard shouldAccept(sourceStreamIndex: sourceStreamIndex, isKeyframe: isKeyframe), packetBytes.count > 0 else { return }
        enqueueCopied(packetBytes, sourceStreamIndex: sourceStreamIndex, pts: pts, dts: dts, duration: duration, isKeyframe: isKeyframe)
    }

    private func enqueueCopied(_ packetBytes: UnsafeRawBufferPointer, sourceStreamIndex: Int32,
                               pts: Int64, dts: Int64, duration: Int64, isKeyframe: Bool) {
        guard let (ref, dst) = PacketNALPass.allocPaddedBuffer(total: packetBytes.count) else { return }
        if let src = packetBytes.baseAddress { memcpy(dst, src, packetBytes.count) }
        enqueue(.init(sourceStreamIndex: sourceStreamIndex, pts: pts, dts: dts, duration: duration,
                      isKeyframe: isKeyframe, avBuffer: ref, avData: dst, byteCount: packetBytes.count))
    }

    private func enqueue(_ item: LiveRecordingQueue.QueuedPacket) {
        if !queue.offer(item) {
            scheduleTeardown(failure: .writeTooSlow(bytesWritten: bytesWritten, queuedBytesDropped: queue.droppedBytes))
        }
    }

    private func write(_ item: LiveRecordingQueue.QueuedPacket) {
        var owned = item; defer { owned.releaseOwnedBuffers() }
        #if DEBUG
        beforeWriteForTesting?()
        #endif
        guard let map = mapping[owned.sourceStreamIndex], let context = state.withLockUnchecked({ $0.ctx }) else { return }

        let pkt: UnsafeMutablePointer<AVPacket>
        var freeAfterWrite: UnsafeMutablePointer<AVPacket>? = nil
        if let cloned = owned.clonedPacket {
            owned.clonedPacket = nil; freeAfterWrite = cloned; pkt = cloned
        } else {
            guard let reusable = writePacket, let buf = owned.avBuffer, let data = owned.avData else { return }
            owned.avBuffer = nil; pkt = reusable
            pkt.pointee.buf = buf; pkt.pointee.data = data; pkt.pointee.size = Int32(owned.byteCount)
        }
        defer { av_packet_unref(pkt); if freeAfterWrite != nil { av_packet_free(&freeAfterWrite) } }

        pkt.pointee.stream_index = map.out; pkt.pointee.pts = owned.pts; pkt.pointee.dts = owned.dts
        pkt.pointee.duration = owned.duration; pkt.pointee.pos = -1
        if owned.isKeyframe { pkt.pointee.flags |= AV_PKT_FLAG_KEY }
        av_packet_rescale_ts(pkt, map.inTb, map.outTb)
        repairNonMonotonicDts(pkt, outStream: map.out)

        let rc = av_interleaved_write_frame(context, pkt)
        if rc == -EINVAL, consecutiveRejections < Self.maxConsecutiveRejections {
            consecutiveRejections += 1; droppedPacketCount += 1
            if droppedPacketCount == 1 {
                EngineLog.emitLazy("[Recording] muxer rejected a packet (EINVAL), dropped; the recording continues (logged once, url=\(url.lastPathComponent))", category: .session)
            }
            return
        }
        guard rc >= 0 else {
            scheduleTeardown(failure: rc == -ENOSPC ? .diskFull(bytesWritten: bytesWritten) : .writeFailed("av_interleaved_write_frame: \(rc)"))
            return
        }
        consecutiveRejections = 0; state.withLockUnchecked { $0.bytesWritten += Int64(owned.byteCount) }
    }

    private func repairNonMonotonicDts(_ pkt: UnsafeMutablePointer<AVPacket>, outStream: Int32) {
        let dts = pkt.pointee.dts; guard dts != Int64.min else { return }
        if let last = lastOutDts[outStream], dts <= last {
            pkt.pointee.dts = last + 1
            if pkt.pointee.pts != Int64.min, pkt.pointee.pts < pkt.pointee.dts { pkt.pointee.pts = pkt.pointee.dts }
            repairedDtsCount += 1
            if repairedDtsCount == 1 {
                EngineLog.emitLazy("[Recording] non-increasing dts on output stream \(outStream) (\(dts) after \(last)), repaired; later ones are not logged (url=\(url.lastPathComponent))", category: .session)
            }
        }
        lastOutDts[outStream] = pkt.pointee.dts
    }

    @discardableResult
    func finish(reason: RecordingEndReason) -> RecordingFailure? {
        finish(reason: reason, failure: nil); teardownGroup.wait()
        return state.withLockUnchecked { $0.pendingFailure }
    }

    private func scheduleTeardown(failure: RecordingFailure) {
        guard state.withLockUnchecked({ s -> Bool in
            guard !s.closed, !s.teardownScheduled else { return false }
            s.teardownScheduled = true; s.pendingFailure = failure; teardownGroup.enter(); return true
        }) else { return }
        DispatchQueue.global(qos: .utility).async { self.finish(reason: .stoppedByHost, failure: failure); self.teardownGroup.leave() }
    }

    private func finish(reason: RecordingEndReason, failure: RecordingFailure?) {
        guard state.withLockUnchecked({ s -> Bool in guard !s.closed else { return false }; s.closed = true; return true }) else { return }
        queue.finish()
        let (written, shouldReport) = state.withLockUnchecked { s -> (Int64, Bool) in
            if let c = s.ctx { av_write_trailer(c); avio_closep(&c.pointee.pb); avformat_free_context(c); s.ctx = nil }
            let report = failure != nil && !s.reportedFailure; if report { s.reportedFailure = true }
            return (s.bytesWritten, report)
        }
        EngineLog.emitLazy("[Recording] finished reason=\(reason) bytes=\(written) "
            + "dropped=\(queue.droppedBytes) url=\(url.lastPathComponent)", category: .session)
        if shouldReport, let failure { onFailure(failure) }
    }
}
