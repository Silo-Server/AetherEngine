import CoreMedia
import Darwin
import Foundation
import os
import AetherLibavcodec
import AetherLibavutil

/// What a video packet carries besides the picture, as the source holds it: the Dolby Vision RPU and the
/// HDR10+ (SMPTE ST 2094-40) payload. The native path's segment producer reads them as the packet arrives in its
/// pump, before the Profile 7 to 8.1 conversion, the RPU gap fill and `LoadOptions.hdr10PlusHandling`. So a host
/// sees the file's metadata whatever is presented. A Profile 7 RPU reads as Profile 7, and a frame the file gives
/// no RPU reads nil. Under the FEL curve fold, which converts packets before they reach the pump, the RPU is
/// kept on the packet as read and reported from there. Both fields are read from H.264 / HEVC only (the RPU from
/// HEVC). An AV1 source, Dolby Vision Profile 10 included, reports nil in both.
public struct VideoPacketMetadata: Sendable, Equatable {
    /// Presentation time on the source axis, in seconds (the axis `seek(to:)` and subtitle cues use).
    public let sourceSeconds: Double
    public let isKeyframe: Bool
    /// The Dolby Vision RPU NAL unit (HEVC type 62), including its two-byte NAL header, still escaped.
    /// nil when the packet has none in the source, even where the engine carries the previous RPU onto the frame.
    /// Always nil for a codec other than HEVC.
    public let doviRPU: Data?
    /// The HDR10+ ITU-T T.35 payload, starting at the country code (0xB5). nil when the packet has none, and
    /// always nil for AV1.
    public let hdr10Plus: Data?
    /// The producer generation (as in `NativeVideoFrameTime.epoch`). A producer restarted by a seek reports a
    /// range it reads again under a newer epoch.
    public let epoch: UInt64

    public init(sourceSeconds: Double, isKeyframe: Bool, doviRPU: Data?, hdr10Plus: Data?, epoch: UInt64) {
        self.sourceSeconds = sourceSeconds
        self.isKeyframe = isKeyframe
        self.doviRPU = doviRPU
        self.hdr10Plus = hdr10Plus
        self.epoch = epoch
    }
}

/// Called on the producer's pump thread, in decode order, for every video packet it muxes. Must not block.
public typealias VideoPacketMetadataObserver = @Sendable (VideoPacketMetadata) -> Void

enum VideoPacketMetadataExtract {
    nonisolated(unsafe) private static let sourceRPUTag = UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1)
    nonisolated(unsafe) private static let foldedUnreadTag = UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1)

    enum SourceRPU: Equatable {
        case untouched
        case foldedUnread
        case kept(Data?)
    }

    static func tagSourceRPU(_ packet: UnsafeMutablePointer<AVPacket>, codecID: AVCodecID, framing: VideoNALFraming) {
        let rpu = doviRPU(packet, codecID: codecID, framing: framing)
        let count = 1 + (rpu?.count ?? 0)
        guard let buffer = av_buffer_alloc(count), let bytes = buffer.pointee.data else {
            markFoldedUnread(packet)
            return
        }
        bytes[0] = rpu == nil ? 0 : 1
        rpu?.copyBytes(to: bytes + 1, count: count - 1)
        av_buffer_unref(&packet.pointee.opaque_ref)
        packet.pointee.opaque_ref = buffer
        packet.pointee.opaque = sourceRPUTag
    }

    static func markFoldedUnread(_ packet: UnsafeMutablePointer<AVPacket>) {
        av_buffer_unref(&packet.pointee.opaque_ref)
        packet.pointee.opaque = foldedUnreadTag
    }

    static func takeSourceRPU(_ packet: UnsafeMutablePointer<AVPacket>) -> SourceRPU {
        if packet.pointee.opaque == foldedUnreadTag {
            packet.pointee.opaque = nil
            return .foldedUnread
        }
        guard packet.pointee.opaque == sourceRPUTag, let buffer = packet.pointee.opaque_ref,
              let bytes = buffer.pointee.data, buffer.pointee.size >= 1 else { return .untouched }
        let rpu: Data? = bytes[0] == 1 ? Data(bytes: bytes + 1, count: Int(buffer.pointee.size) - 1) : nil
        av_buffer_unref(&packet.pointee.opaque_ref)
        packet.pointee.opaque = nil
        return .kept(rpu)
    }

    static func doviRPU(_ packet: UnsafePointer<AVPacket>, codecID: AVCodecID, framing: VideoNALFraming) -> Data? {
        guard codecID == AV_CODEC_ID_HEVC, let data = packet.pointee.data, packet.pointee.size > 2 else { return nil }
        var found: Data?
        VideoNALUnits.forEach(UnsafeBufferPointer(start: data, count: Int(packet.pointee.size)), framing: framing) { _, payload in
            if payload.count >= 2, (data[payload.lowerBound] >> 1) & 0x3F == 62 {
                found = Data(bytes: data + payload.lowerBound, count: payload.count)
                return false
            }
            return true
        }
        return found
    }
}

// MARK: - Video Packet Tap

struct TappedVideoPacket {
    let packet: UnsafeMutablePointer<AVPacket>
    let item: CMTime
    let decode: CMTime
    let epoch: UInt64
    let isKeyframe: Bool
}

protocol VideoPacketTapReceiver: AnyObject, Sendable {
    func tapDidStart(codecpar: UnsafePointer<AVCodecParameters>, timeBase: AVRational, epoch: UInt64)
    func tapDidReceive(_ unit: TappedVideoPacket)
}

final class VideoPacketTap: @unchecked Sendable {
    static let maximumPendingPackets = 32

    private struct State {
        var pending: [Int64: UnsafeMutablePointer<AVPacket>] = [:]
        var order: [Int64] = []
        var copiedCount = 0
        var handedCount = 0
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private weak var receiver: VideoPacketTapReceiver?

    init(receiver: VideoPacketTapReceiver) { self.receiver = receiver }
    deinit { discardPending() }

    var counts: (copied: Int, handed: Int) {
        state.withLockUnchecked { ($0.copiedCount, $0.handedCount) }
    }

    func begin(codecpar: UnsafePointer<AVCodecParameters>, timeBase: AVRational, epoch: UInt64) {
        discardPending()
        receiver?.tapDidStart(codecpar: codecpar, timeBase: timeBase, epoch: epoch)
    }

    func stash(sourceKey: Int64, packet: UnsafePointer<AVPacket>) {
        guard sourceKey != Int64.min, let data = packet.pointee.data, packet.pointee.size > 0 else { return }
        guard let copy = trackedPacketAlloc() else { return }
        guard av_new_packet(copy, packet.pointee.size) >= 0, let target = copy.pointee.data else {
            var failed: UnsafeMutablePointer<AVPacket>? = copy
            trackedPacketFree(&failed)
            return
        }
        memcpy(target, data, Int(packet.pointee.size))
        copy.pointee.pts = packet.pointee.pts
        copy.pointee.dts = packet.pointee.dts
        copy.pointee.duration = packet.pointee.duration
        copy.pointee.flags = packet.pointee.flags
        let evicted: [UnsafeMutablePointer<AVPacket>] = state.withLockUnchecked { s -> [UnsafeMutablePointer<AVPacket>] in
            var dropped: [UnsafeMutablePointer<AVPacket>] = []
            if let old = s.pending.removeValue(forKey: sourceKey) {
                dropped.append(old)
                s.order.removeAll { $0 == sourceKey }
            }
            s.pending[sourceKey] = copy
            s.order.append(sourceKey)
            while s.order.count > Self.maximumPendingPackets {
                let key = s.order.removeFirst()
                if let old = s.pending.removeValue(forKey: key) { dropped.append(old) }
            }
            s.copiedCount += 1
            return dropped
        }
        for old in evicted {
            var o: UnsafeMutablePointer<AVPacket>? = old
            trackedPacketFree(&o)
        }
    }

    func commit(sourceKey: Int64, item: CMTime, decode: CMTime, epoch: UInt64, isKeyframe: Bool) {
        let copy: UnsafeMutablePointer<AVPacket>? = state.withLockUnchecked { s -> UnsafeMutablePointer<AVPacket>? in
            guard let found = s.pending.removeValue(forKey: sourceKey) else { return nil }
            s.order.removeAll { $0 == sourceKey }
            s.handedCount += 1
            return found
        }
        guard let copy else { return }
        guard let receiver else {
            var o: UnsafeMutablePointer<AVPacket>? = copy
            trackedPacketFree(&o)
            return
        }
        receiver.tapDidReceive(TappedVideoPacket(packet: copy, item: item, decode: decode, epoch: epoch, isKeyframe: isKeyframe))
    }

    func discardPending() {
        let all: [UnsafeMutablePointer<AVPacket>] = state.withLockUnchecked { s -> [UnsafeMutablePointer<AVPacket>] in
            let held = Array(s.pending.values)
            s.pending.removeAll()
            s.order.removeAll()
            return held
        }
        for packet in all {
            var o: UnsafeMutablePointer<AVPacket>? = packet
            trackedPacketFree(&o)
        }
    }
}

// MARK: - On-Disk Packet History Ring

final class VideoPacketHistory: @unchecked Sendable {

    struct Entry: Equatable {
        let seq: UInt64
        let item: Double
        let decode: Double
        let epoch: UInt64
        let isKeyframe: Bool
        fileprivate let offset: Int
        fileprivate let length: Int
    }

    static let defaultCapacityBytes = 1 << 30

    private let lock = NSLock()
    private let fd: Int32
    private let capacity: Int
    private var head = 0
    private var entries: [Entry] = []
    private var firstSeq: UInt64 = 0
    private var nextSeq: UInt64 = 0
    private var writeFailures = 0
    private var wrapped = false

    init?(capacityBytes: Int = VideoPacketHistory.defaultCapacityBytes) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("aether-fel-history", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent(UUID().uuidString).path
        let descriptor = open(path, O_RDWR | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else { return nil }
        unlink(path)
        fd = descriptor
        capacity = max(capacityBytes, 1 << 20)
    }

    deinit { close(fd) }

    var count: Int { lock.lock(); defer { lock.unlock() }; return entries.count }
    var failedWrites: Int { lock.lock(); defer { lock.unlock() }; return writeFailures }

    @discardableResult
    func append(_ bytes: UnsafeRawBufferPointer, item: CMTime, decode: CMTime, epoch: UInt64, isKeyframe: Bool) -> UInt64? {
        let length = bytes.count
        guard length > 0, length <= capacity, let base = bytes.baseAddress, item.isNumeric else { return nil }
        lock.lock()
        defer { lock.unlock() }
        if head + length > capacity { head = 0; wrapped = true }
        var written = 0
        while written < length {
            let n = pwrite(fd, base + written, length - written, off_t(head + written))
            if n <= 0 { writeFailures += 1; return nil }
            written += n
        }
        var lastOverlap = -1
        if wrapped {
            for (index, held) in entries.enumerated() where held.offset < head + length && head < held.offset + held.length {
                lastOverlap = index
            }
        }
        if lastOverlap >= 0 {
            entries.removeFirst(lastOverlap + 1)
            firstSeq += UInt64(lastOverlap + 1)
        }
        let itemSec = CMTimeGetSeconds(item)
        let entry = Entry(seq: nextSeq, item: itemSec,
                          decode: decode.isNumeric ? CMTimeGetSeconds(decode) : itemSec,
                          epoch: epoch, isKeyframe: isKeyframe, offset: head, length: length)
        if entries.isEmpty { firstSeq = entry.seq }
        entries.append(entry)
        nextSeq += 1
        head += length
        return entry.seq
    }

    func entry(seq: UInt64) -> Entry? {
        lock.lock(); defer { lock.unlock() }
        guard seq >= firstSeq, seq < nextSeq, !entries.isEmpty else { return nil }
        return entries[Int(seq - firstSeq)]
    }

    var newestSeq: UInt64? {
        lock.lock(); defer { lock.unlock() }
        return entries.isEmpty ? nil : nextSeq - 1
    }

    func read(_ entry: Entry) -> Data? {
        lock.lock()
        let stillHeld = entry.seq >= firstSeq && entry.seq < nextSeq
        lock.unlock()
        guard stillHeld else { return nil }
        var data = Data(count: entry.length)
        let ok = data.withUnsafeMutableBytes { buffer -> Bool in
            guard let base = buffer.baseAddress else { return false }
            var done = 0
            while done < entry.length {
                let n = pread(fd, base + done, entry.length - done, off_t(entry.offset + done))
                if n <= 0 { return false }
                done += n
            }
            return true
        }
        lock.lock()
        let intact = entry.seq >= firstSeq
        lock.unlock()
        return ok && intact ? data : nil
    }

    func restartPoint(atOrBefore seconds: Double, maximumLookBack: Double = 12, notBefore floor: UInt64 = 0) -> Entry? {
        lock.lock(); defer { lock.unlock() }
        var best: Entry?
        for entry in entries where entry.isKeyframe && entry.seq >= floor && entry.item <= seconds + 0.0005 {
            if let current = best {
                if entry.item > current.item || (entry.item == current.item && entry.seq > current.seq) { best = entry }
            } else {
                best = entry
            }
        }
        guard let best, seconds - best.item <= maximumLookBack else { return nil }
        return best
    }

    var coveredSeconds: ClosedRange<Double>? {
        lock.lock(); defer { lock.unlock() }
        guard let first = entries.first else { return nil }
        var lo = first.item
        var hi = first.item
        for entry in entries.dropFirst() {
            if entry.item < lo { lo = entry.item }
            if entry.item > hi { hi = entry.item }
        }
        return lo...hi
    }
}
