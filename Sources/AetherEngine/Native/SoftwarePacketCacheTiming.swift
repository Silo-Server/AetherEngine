import Foundation
import os
import AetherLibavcodec
import AetherLibavutil

/// Qualifies a presentation axis for AVI MPEG-4 streams whose decode-order repair withholds packet PTS.
final class SoftwarePacketCacheTiming: SoftwarePacketCacheTimingSource, @unchecked Sendable {
    private struct Entry: Sendable {
        let position: Int64, size: Int, duration: Int64, key: Bool, cursor: SoftwarePacketDiskFIFO.Cursor
        var codecTick: Int64?, decodedTick: Int64?, paired = false
    }
    private struct State: Sendable {
        var epoch: UInt64?, entries: [Int64: Entry] = [:], positions: [Int64: Int64] = [:], order: [Int64] = []
        var published = 0, metadataFloor: UInt64?, discardedOffsetLimit: Int64 = 0, invalid = false
        var candidateOffset: Int64?, calibrated = false, pairs = 0, keyPictures = 0, sawKey = false

        mutating func reset(epoch token: UInt64, invalid isInvalid: Bool) {
            epoch = token; entries.removeAll(keepingCapacity: true); positions.removeAll(keepingCapacity: true)
            order.removeAll(keepingCapacity: true); published = 0; metadataFloor = nil; discardedOffsetLimit = 0
            invalid = isInvalid; candidateOffset = nil; calibrated = false; pairs = 0; keyPictures = 0; sawKey = false
        }
        mutating func pair(_ offset: Int64) -> (delta: Int64, pairs: Int)? {
            guard var entry = entries[offset], !entry.paired, let codec = entry.codecTick, let decoded = entry.decodedTick else { return nil }
            entry.paired = true; entries[offset] = entry
            let (delta, ov) = decoded.subtractingReportingOverflow(codec)
            guard !ov, candidateOffset == nil || candidateOffset == delta else { invalid = true; return nil }
            candidateOffset = delta; if entry.key { keyPictures += 1; sawKey = true }; if sawKey { pairs += 1 }
            if !calibrated, entry.key, keyPictures >= 2, pairs >= 16 { calibrated = true; return (delta, pairs) }
            return nil
        }
        mutating func removePrefix(_ count: Int) {
            guard count > 0 else { return }
            for offset in order.prefix(count) {
                guard let e = entries.removeValue(forKey: offset) else { continue }
                discardedOffsetLimit = max(discardedOffsetLimit, offset + Int64(e.size)); positions.removeValue(forKey: e.position)
            }
            order.removeFirst(count); published = max(0, published - count)
        }
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: State())
    private let numerator: Int32, denominator: Int32, extradata: Data, maximumEntries: Int
    private var parserEpoch: UInt64?, parser: UnsafeMutablePointer<AVCodecParserContext>?
    private var context: UnsafeMutablePointer<AVCodecContext>?, byteOffset: Int64 = 0, parseBuffer = Data()

    init(numerator: Int32, denominator: Int32, extradata: Data = Data(), maximumEntries: Int = 65_536) {
        self.numerator = numerator; self.denominator = denominator; self.extradata = extradata; self.maximumEntries = max(16, maximumEntries)
    }
    deinit { releaseParser() }

    private func releaseParser() {
        if let parser { av_parser_close(parser) }; parser = nil; avcodec_free_context(&context); parseBuffer.removeAll(keepingCapacity: false)
    }
    private func resetProducer(_ token: UInt64) {
        releaseParser(); byteOffset = 0; parserEpoch = token; parser = parserInit(AV_CODEC_ID_MPEG4); context = avcodec_alloc_context3(nil)
        if let parser, let context {
            parser.pointee.flags |= PARSER_FLAG_USE_CODEC_TS
            if !extradata.isEmpty, extradata.count < Int(Int32.max) - 64, let raw = av_mallocz(extradata.count + 64) {
                context.pointee.extradata = raw.assumingMemoryBound(to: UInt8.self); context.pointee.extradata_size = Int32(extradata.count)
                extradata.copyBytes(to: context.pointee.extradata, count: extradata.count)
            }
        }
        let isInvalid = parser == nil || context == nil || numerator <= 0 || denominator <= 0
        stateLock.withLockUnchecked { $0.reset(epoch: token, invalid: isInvalid) }
    }

    func append(_ packet: SoftwareStoredPacket, cursor: SoftwarePacketDiskFIFO.Cursor, epoch token: UInt64) {
        if parserEpoch != token { resetProducer(token) }
        guard let parser, let context else { return }
        let start = byteOffset, (end, overflow) = start.addingReportingOverflow(Int64(packet.bytes.count))
        let allowed = stateLock.withLockUnchecked { s -> Bool in
            if s.entries.count >= maximumEntries {
                if s.calibrated, s.published > 0 { s.removePrefix(min(s.published, 1024)) } else { s.invalid = true }
            }
            if overflow || packet.position < 0 || packet.bytes.isEmpty || packet.bytes.count > Int(Int32.max) - 64 || s.positions[packet.position] != nil { s.invalid = true }
            guard !s.invalid else { return false }
            if cursor.chunkID >= (s.metadataFloor ?? 0) {
                s.entries[start] = Entry(position: packet.position, size: packet.bytes.count, duration: packet.duration, key: packet.flags & 1 != 0, cursor: cursor)
                s.positions[packet.position] = start; s.order.append(start)
            } else { s.discardedOffsetLimit = max(s.discardedOffsetLimit, end) }
            return true
        }
        guard allowed else { return }
        byteOffset = end

        parseBuffer.removeAll(keepingCapacity: true); parseBuffer.reserveCapacity(packet.bytes.count + 64)
        parseBuffer.append(packet.bytes); parseBuffer.append(contentsOf: repeatElement(UInt8(0), count: 64))
        var outputs: [(Int64, Int64, Int)] = [], failed = false
        parseBuffer.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var consumed = 0, attempts = 0
            while consumed < packet.bytes.count {
                attempts += 1; if attempts > 16 { failed = true; break }
                var output: UnsafeMutablePointer<UInt8>?, size: Int32 = 0
                let count = av_parser_parse2(parser, context, &output, &size, base.advanced(by: consumed),
                    Int32(packet.bytes.count - consumed), Int64.min, Int64.min, start + Int64(consumed))
                guard count >= 0, count <= packet.bytes.count - consumed, count > 0 || size > 0 else { failed = true; break }
                if size > 0 { outputs.append((parser.pointee.frame_offset, parser.pointee.pts, Int(size))) }
                consumed += Int(count)
            }
        }
        if parseBuffer.count > 1 << 20 { parseBuffer.removeAll(keepingCapacity: false) }

        emitCalibrated(stateLock.withLockUnchecked { s -> (delta: Int64, pairs: Int)? in
            guard s.epoch == token else { return nil }
            if failed { s.invalid = true }
            var log: (delta: Int64, pairs: Int)?
            for (offset, pts, size) in outputs where offset >= s.discardedOffsetLimit {
                guard var entry = s.entries[offset], entry.size == size, entry.codecTick == nil,
                      pts != Int64.min, let ticks = codecTicks(pts) else { s.invalid = true; continue }
                entry.codecTick = ticks; s.entries[offset] = entry
                if let hit = s.pair(offset) { log = hit }
            }
            return log
        })
    }

    func observe(epoch token: UInt64, position: Int64, pts: Int64) {
        emitCalibrated(stateLock.withLockUnchecked { s -> (delta: Int64, pairs: Int)? in
            guard s.epoch == token, !s.invalid, pts != Int64.min, let offset = s.positions[position], var entry = s.entries[offset] else { return nil }
            if entry.decodedTick != nil { if entry.decodedTick != pts { s.invalid = true }; return nil }
            entry.decodedTick = pts; s.entries[offset] = entry; return s.pair(offset)
        })
    }

    func drain(epoch token: UInt64) -> SoftwarePacketCacheTimingBatch {
        stateLock.withLockUnchecked { s in
            guard s.epoch == token else { return .init(invalid: false, records: []) }
            guard !s.invalid, s.calibrated, let delta = s.candidateOffset else {
                return .init(invalid: s.invalid, records: [], oldestUsableChunk: s.metadataFloor,
                             calibrationPressure: !s.invalid && s.entries.count >= min(4096, maximumEntries / 2))
            }
            var result: [SoftwarePacketCacheTimingRecord] = []
            while s.published < s.order.count, result.count < 512 {
                guard let entry = s.entries[s.order[s.published]] else { s.published += 1; continue }
                guard let ticks = entry.codecTick else { break }
                let (pts, ov) = ticks.addingReportingOverflow(delta)
                guard !ov, pts != Int64.min else { s.invalid = true; break }
                result.append(.init(pts: pts, duration: entry.duration, key: entry.key, cursor: entry.cursor)); s.published += 1
            }
            return .init(invalid: s.invalid, records: result, oldestUsableChunk: s.metadataFloor)
        }
    }

    func seconds(position: Int64, epoch token: UInt64) -> Double? {
        stateLock.withLockUnchecked { s in
            guard s.epoch == token, !s.invalid, s.calibrated, let delta = s.candidateOffset,
                  let offset = s.positions[position], let tick = s.entries[offset]?.codecTick else { return nil }
            let (pts, ov) = tick.addingReportingOverflow(delta)
            return ov ? nil : Double(pts) * Double(numerator) / Double(denominator)
        }
    }

    func evict(before chunk: UInt64, epoch token: UInt64) {
        stateLock.withLockUnchecked { s in
            guard s.epoch == token else { return }
            s.metadataFloor = max(s.metadataFloor ?? 0, chunk)
            var count = 0
            for offset in s.order { guard let e = s.entries[offset], e.cursor.chunkID < chunk else { break }; count += 1 }
            s.removePrefix(count)
        }
    }

    private func codecTicks(_ pts: Int64) -> Int64? {
        guard numerator > 0, denominator > 0 else { return nil }
        let value = (Double(pts) * Double(denominator) / (1_200_000 * Double(numerator))).rounded()
        return value.isFinite && abs(value) < 9e18 ? Int64(value) : nil
    }
    private func emitCalibrated(_ log: (delta: Int64, pairs: Int)?) {
        guard let log else { return }
        EngineLog.emitLazy("[SWCacheClock] calibrated=1 offsetTicks=\(log.delta) pairs=\(log.pairs)", category: .swPlayback)
    }
}
