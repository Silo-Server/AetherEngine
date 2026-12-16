import Foundation
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil

/// Video config record (`hvcC` / `avcC`), in-band parameter set rebuild, and framing inspection (#19, #365, #938).
enum VideoConfigRecord {
    struct HVCCArray {
        let header: Range<Int>
        let type: UInt8
        let nals: [Range<Int>]
    }

    static func hvccArrays(_ record: UnsafeBufferPointer<UInt8>) -> (arrays: [HVCCArray], isComplete: Bool, end: Int) {
        guard record.count > 23 else { return ([], false, 0) }
        var arrays: [HVCCArray] = []
        var cursor = 23
        for _ in 0..<Int(record[22]) {
            guard cursor + 3 <= record.count else { return (arrays, false, cursor) }
            let header = cursor..<(cursor + 3), type = record[cursor] & 0x3F
            let count = Int(record[cursor + 1]) << 8 | Int(record[cursor + 2])
            cursor += 3
            var nals: [Range<Int>] = []
            for _ in 0..<count {
                guard cursor + 2 <= record.count else {
                    arrays.append(HVCCArray(header: header, type: type, nals: nals))
                    return (arrays, false, cursor)
                }
                let length = Int(record[cursor]) << 8 | Int(record[cursor + 1])
                cursor += 2
                guard length > 0, cursor + length <= record.count else {
                    arrays.append(HVCCArray(header: header, type: type, nals: nals))
                    return (arrays, false, cursor)
                }
                nals.append(cursor..<(cursor + length))
                cursor += length
            }
            arrays.append(HVCCArray(header: header, type: type, nals: nals))
        }
        return (arrays, true, cursor)
    }

    /// Mirrors movenc's decision on whether it will run its Annex-B converter over video samples.
    static func muxerWillReformatPackets(codecID: AVCodecID, extradata: UnsafePointer<UInt8>?, size: Int) -> Bool {
        guard let data = extradata, size > 0 else { return false }
        switch codecID {
        case AV_CODEC_ID_H264: return data[0] != 1
        case AV_CODEC_ID_HEVC: return isAnnexB(data, size: size)
        default: return false
        }
    }

    static func isAnnexB(_ data: UnsafePointer<UInt8>, size: Int) -> Bool {
        guard size > 6 else { return false }
        return startsWithStartCode(data, size: size)
    }

    static func isAnnexB(_ bytes: [UInt8]) -> Bool {
        bytes.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return false }
            return isAnnexB(base, size: buf.count)
        }
    }

    /// Converts Annex-B parameter sets to an `hvcC`/`avcC` via a throwaway in-memory movenc header.
    static func fromAnnexB(_ extradata: [UInt8], codecID: AVCodecID, width: Int32, height: Int32) -> [UInt8]? {
        guard isAnnexB(extradata) else { return nil }
        let isHEVC = codecID == AV_CODEC_ID_HEVC
        guard isHEVC || codecID == AV_CODEC_ID_H264 else { return nil }
        let boxFourCC: [UInt8] = isHEVC ? [0x68, 0x76, 0x63, 0x43] : [0x61, 0x76, 0x63, 0x43]
        let sampleEntryTag: UInt32 = isHEVC ? 0x31637668 : 0x31637661   // "hvc1" / "avc1" (little-endian)

        var ctxOut: UnsafeMutablePointer<AVFormatContext>? = nil
        guard avformat_alloc_output_context2(&ctxOut, nil, "mp4", "config-probe.mp4") == 0,
              let ctx = ctxOut else { return nil }
        defer { avformat_free_context(ctx) }
        ctx.pointee.strict_std_compliance = -2

        var pb: UnsafeMutablePointer<AVIOContext>? = nil
        guard avio_open_dyn_buf(&pb) >= 0, let pbCtx = pb else { return nil }
        ctx.pointee.pb = pbCtx

        func discardDynBuf() {
            var tmp: UnsafeMutablePointer<UInt8>? = nil
            _ = avio_close_dyn_buf(pbCtx, &tmp)
            ctx.pointee.pb = nil
            if tmp != nil { av_free(tmp) }
        }

        guard let stream = avformat_new_stream(ctx, nil), let par = stream.pointee.codecpar else {
            discardDynBuf(); return nil
        }
        stream.pointee.time_base = AVRational(num: 1, den: 90_000)
        par.pointee.codec_type = AVMEDIA_TYPE_VIDEO; par.pointee.codec_id = codecID
        par.pointee.codec_tag = sampleEntryTag
        par.pointee.width = width > 0 ? width : 1920; par.pointee.height = height > 0 ? height : 1080
        guard installExtradata(par, extradata) else { discardDynBuf(); return nil }

        var opts: OpaquePointer? = nil
        defer { av_dict_free(&opts) }
        av_dict_set(&opts, "movflags", "+frag_keyframe+empty_moov", 0)
        guard avformat_write_header(ctx, &opts) >= 0 else { discardDynBuf(); return nil }

        var bufPtr: UnsafeMutablePointer<UInt8>? = nil
        let written = avio_close_dyn_buf(pbCtx, &bufPtr)
        ctx.pointee.pb = nil
        defer { if let b = bufPtr { av_free(b) } }
        guard written > 8, let bytes = bufPtr else { return nil }
        return extractBox(fourCC: boxFourCC, from: bytes, count: Int(written))
    }

    /// Keeps only VPS/SPS/PPS in an Annex-B HEVC config record so movenc does not emit SEI arrays (AE#187).
    static func canonicalizeAnnexBHEVCConfigRecord(_ extradata: [UInt8]) -> [UInt8]? {
        guard isAnnexB(extradata) else { return nil }
        let nals = splitAnnexBNALs(extradata)
        guard !nals.isEmpty else { return nil }
        let kept = nals.filter { let t = hevcNALType($0); return t == 32 || t == 33 || t == 34 }
        guard kept.count < nals.count, kept.contains(where: { hevcNALType($0) == 33 }) else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(kept.reduce(0) { $0 + $1.count + 3 })
        for nal in kept { out += [0x00, 0x00, 0x01]; out += nal }
        return out
    }

    static func annexBNALSummary(_ extradata: [UInt8]) -> String {
        var order: [Int] = [], counts: [Int: (count: Int, bytes: Int)] = [:]
        for nal in splitAnnexBNALs(extradata) {
            let type = hevcNALType(nal)
            if counts[type] == nil { order.append(type) }
            let existing = counts[type] ?? (0, 0)
            counts[type] = (existing.count + 1, existing.bytes + nal.count)
        }
        return order.map { type in
            let entry = counts[type]!
            return "\(hevcNALTypeName(type))×\(entry.count) (\(entry.bytes) B)"
        }.joined(separator: ", ")
    }

    private static func hevcNALTypeName(_ type: Int) -> String {
        switch type {
        case 32: return "VPS"
        case 33: return "SPS"
        case 34: return "PPS"
        case 39: return "SEI_PREFIX"
        case 40: return "SEI_SUFFIX"
        default: return "NAL\(type)"
        }
    }

    private static func hevcNALType(_ nal: [UInt8]) -> Int { nal.isEmpty ? -1 : (Int(nal[0]) >> 1) & 0x3F }

    static func splitAnnexBNALs(_ bytes: [UInt8]) -> [[UInt8]] {
        AnnexB.nalRanges(bytes).map { Array(bytes[$0]) }
    }

    private static func extractBox(fourCC: [UInt8], from bytes: UnsafePointer<UInt8>, count: Int) -> [UInt8]? {
        guard count > 8 else { return nil }
        var i = 4
        while i + 4 <= count {
            if bytes[i] == fourCC[0], bytes[i + 1] == fourCC[1],
               bytes[i + 2] == fourCC[2], bytes[i + 3] == fourCC[3] {
                let sizeOffset = i - 4
                let size = (Int(bytes[sizeOffset]) << 24) | (Int(bytes[sizeOffset + 1]) << 16)
                    | (Int(bytes[sizeOffset + 2]) << 8) | Int(bytes[sizeOffset + 3])
                guard size > 8, sizeOffset + size <= count else { return nil }
                return [UInt8](UnsafeBufferPointer(start: bytes + i + 4, count: size - 8))
            }
            i += 1
        }
        return nil
    }

    static func installExtradata(_ par: UnsafeMutablePointer<AVCodecParameters>, _ bytes: [UInt8]) -> Bool {
        let pad = Int(AV_INPUT_BUFFER_PADDING_SIZE)
        guard let buf = av_malloc(bytes.count + pad)?.assumingMemoryBound(to: UInt8.self) else { return false }
        bytes.withUnsafeBufferPointer { src in
            if let base = src.baseAddress { memcpy(buf, base, bytes.count) }
        }
        memset(buf + bytes.count, 0, pad)
        if par.pointee.extradata != nil { av_freep(&par.pointee.extradata) }
        par.pointee.extradata = buf
        par.pointee.extradata_size = Int32(bytes.count)
        return true
    }

    // MARK: - Packet framing & in-band parameter set rebuild

    private static func forEachLengthPrefixedNAL(
        _ data: UnsafePointer<UInt8>, size: Int, naluLengthSize: Int, _ body: (Int, Int) -> Void
    ) {
        var offset = 0
        while offset + naluLengthSize <= size {
            var nalLen = 0
            for i in 0..<naluLengthSize { nalLen = (nalLen << 8) | Int(data[offset + i]) }
            offset += naluLengthSize
            if nalLen == 0 || offset + nalLen > size { break }
            body(offset, nalLen)
            offset += nalLen
        }
    }

    static func walksAsLengthPrefixed(_ data: UnsafePointer<UInt8>, size: Int, lengthSize: Int = 4) -> Bool {
        guard size > lengthSize, (1...4).contains(lengthSize) else { return false }
        var offset = 0, nalCount = 0
        while offset + lengthSize <= size {
            var len = 0
            for i in 0..<lengthSize { len = (len << 8) | Int(data[offset + i]) }
            guard len > 0, offset + lengthSize + len <= size else { return false }
            offset += lengthSize + len; nalCount += 1
        }
        return offset == size && nalCount > 0
    }

    static func startsWithStartCode(_ data: UnsafePointer<UInt8>, size: Int) -> Bool {
        guard size >= 4 else { return false }
        let rb24 = (UInt32(data[0]) << 16) | (UInt32(data[1]) << 8) | UInt32(data[2])
        return rb24 == 1 || ((rb24 << 8) | UInt32(data[3])) == 1
    }

    struct HEVCParameterSets {
        var vps: [UInt8]? = nil, sps: [UInt8]? = nil, pps: [UInt8]? = nil
        var isComplete: Bool { vps != nil && sps != nil && pps != nil }

        mutating func collect(from data: UnsafePointer<UInt8>, size: Int, naluLengthSize: Int = 4) {
            VideoConfigRecord.forEachLengthPrefixedNAL(data, size: size, naluLengthSize: naluLengthSize) { offset, len in
                switch (Int(data[offset]) >> 1) & 0x3F {
                case 32 where vps == nil: vps = Array(UnsafeBufferPointer(start: data + offset, count: len))
                case 33 where sps == nil: sps = Array(UnsafeBufferPointer(start: data + offset, count: len))
                case 34 where pps == nil: pps = Array(UnsafeBufferPointer(start: data + offset, count: len))
                default: break
                }
            }
        }
    }

    static func hevcRecord(header: UnsafePointer<UInt8>, vps: [UInt8], sps: [UInt8], pps: [UInt8]) -> [UInt8] {
        var hvcC = [UInt8](UnsafeBufferPointer(start: header, count: 22))
        hvcC.reserveCapacity(38 + vps.count + sps.count + pps.count)
        hvcC.append(3)
        for (nalType, nal) in [(UInt8(32), vps), (UInt8(33), sps), (UInt8(34), pps)] {
            let nl = UInt16(nal.count)
            hvcC += [0x80 | (nalType & 0x3F), 0, 1, UInt8(nl >> 8), UInt8(nl & 0xFF)]
            hvcC.append(contentsOf: nal)
        }
        return hvcC
    }

    struct H264ParameterSets {
        var sps: [UInt8]? = nil, pps: [UInt8]? = nil
        var isComplete: Bool { sps != nil && pps != nil }

        mutating func collect(from data: UnsafePointer<UInt8>, size: Int, naluLengthSize: Int) {
            VideoConfigRecord.forEachLengthPrefixedNAL(data, size: size, naluLengthSize: naluLengthSize) { offset, len in
                switch Int(data[offset]) & 0x1F {
                case 7 where sps == nil: sps = Array(UnsafeBufferPointer(start: data + offset, count: len))
                case 8 where pps == nil: pps = Array(UnsafeBufferPointer(start: data + offset, count: len))
                default: break
                }
            }
        }
    }

    static func avcRecordNeedsInBandRebuild(_ record: [UInt8]) -> Bool {
        guard record.count >= 6, record[0] == 1 else { return false }
        let spsCount = Int(record[5] & 0x1F)
        if spsCount == 0 { return true }
        var cursor = 6
        for _ in 0..<spsCount {
            guard cursor + 2 <= record.count else { return true }
            cursor += 2 + (Int(record[cursor]) << 8 | Int(record[cursor + 1]))
        }
        return cursor >= record.count || record[cursor] == 0
    }

    static func avcNALULengthSize(_ record: [UInt8]) -> Int? {
        guard record.count >= 5, record[0] == 1 else { return nil }
        let size = Int(record[4] & 0x03) + 1
        return size == 3 ? nil : size
    }

    static func avcRecord(sps: [UInt8], pps: [UInt8], naluLengthSize: Int, width: Int32, height: Int32) -> [UInt8]? {
        guard var record = fromAnnexB(
            H264SPS.annexBExtradata(sps: sps, pps: pps), codecID: AV_CODEC_ID_H264, width: width, height: height
        ), record.count > 6, record[0] == 1 else { return nil }
        record[4] = (record[4] & 0xFC) | UInt8(naluLengthSize - 1)
        return record
    }

    static let inBandScanByteBudget = 16 * 1024 * 1024

    static func scanMayContinue(packetsRead: Int, videoPackets: Int, bytesRead: Int,
                                packetBudget: Int, readBudget: Int, byteBudget: Int) -> Bool {
        packetsRead < readBudget && videoPackets < packetBudget && bytesRead < byteBudget
    }

    @discardableResult
    static func completeHEVCRecordFromInBandParameterSets(
        demuxer: Demuxer, streamIndex: Int32, byteBudget: Int = inBandScanByteBudget
    ) -> Bool {
        let needsRebuild = demuxer.withStream(at: streamIndex) { stream -> Bool in
            guard let par = stream.pointee.codecpar, par.pointee.codec_id == AV_CODEC_ID_HEVC,
                  let extradata = par.pointee.extradata else { return false }
            return HLSVideoEngine.configRecordNeedsInBandRebuild(extradata, size: Int(par.pointee.extradata_size))
        } ?? false
        guard needsRebuild, demuxer.isSourceSeekable else { return false }

        var sets = HEVCParameterSets()
        var videoPackets = 0, packetsRead = 0, bytesRead = 0
        demuxer.seek(to: 0)
        demuxer.beginInputByteBudget(Int64(byteBudget))
        do {
            defer { demuxer.endInputByteBudget() }
            while scanMayContinue(packetsRead: packetsRead, videoPackets: videoPackets, bytesRead: bytesRead,
                                  packetBudget: 16, readBudget: 512, byteBudget: byteBudget), !sets.isComplete {
                guard let pkt = try? demuxer.readPacket() else { break }
                var toFree: UnsafeMutablePointer<AVPacket>? = pkt
                defer { trackedPacketFree(&toFree) }
                packetsRead += 1; bytesRead += Int(max(pkt.pointee.size, 0))
                guard pkt.pointee.stream_index == streamIndex else { continue }
                videoPackets += 1
                if let data = pkt.pointee.data { sets.collect(from: data, size: Int(pkt.pointee.size)) }
            }
        }
        demuxer.seek(to: 0)

        guard let vps = sets.vps, let sps = sets.sps, let pps = sets.pps else {
            EngineLog.emitLazy("[VideoConfigRecord] in-band parameter-set scan found none: packets=\(videoPackets) bytes=\(bytesRead) vps=\(sets.vps != nil) sps=\(sets.sps != nil) pps=\(sets.pps != nil)", category: .engine)
            return false
        }
        let installed = demuxer.withStream(at: streamIndex) { stream -> (Int32, Int)? in
            guard let par = stream.pointee.codecpar, let extradata = par.pointee.extradata,
                  HLSVideoEngine.configRecordNeedsInBandRebuild(extradata, size: Int(par.pointee.extradata_size))
            else { return nil }
            let oldSize = par.pointee.extradata_size
            let record = hevcRecord(header: extradata, vps: vps, sps: sps, pps: pps)
            return installExtradata(par, record) ? (oldSize, record.count) : nil
        } ?? nil
        guard let (oldSize, newSize) = installed else { return false }
        EngineLog.emitLazy("[VideoConfigRecord] completed hvcC from in-band parameter sets: \(oldSize) B → \(newSize) B", category: .engine)
        return true
    }
}

func parseHVCCParameterSets(_ ed: UnsafePointer<UInt8>, _ size: Int) -> [[UInt8]] {
    let walk = VideoConfigRecord.hvccArrays(UnsafeBufferPointer(start: ed, count: max(0, size)))
    return walk.arrays.flatMap { $0.nals.map { [UInt8](UnsafeBufferPointer(start: ed + $0.lowerBound, count: $0.count)) } }
}

/// Checks a non-standard declared frame rate against head video packet PTS via least-squares slope (Sodalite#236).
enum SourceFrameRateMeasurement {
    static let minimumFrames = 48
    static let targetFrames = 120
    static let packetBudget = 600
    static let byteBudget = 24 << 20
    static let matchTolerance = 0.005

    static func isStandard(_ rate: AVRational) -> Bool {
        standardRate(near: rate.num > 0 && rate.den > 0 ? Double(rate.num) / Double(rate.den) : 0,
                     tolerance: CFRFrameGrid.rateTolerance) != nil
    }

    static func measuredRate(declared: AVRational, videoPts: [Int64], timeBase: AVRational) -> AVRational? {
        guard !isStandard(declared), timeBase.num > 0, timeBase.den > 0 else { return nil }
        let sorted = videoPts.filter { $0 != Int64.min }.sorted()
        guard sorted.count >= minimumFrames else { return nil }
        let scale = Double(timeBase.num) / Double(timeBase.den)
        let seconds = sorted.map { Double($0 - sorted[0]) * scale }
        let n = Double(seconds.count), meanRank = (n - 1) / 2, meanTime = seconds.reduce(0, +) / n
        var covariance = 0.0, variance = 0.0
        for (rank, time) in seconds.enumerated() {
            let r = Double(rank) - meanRank
            covariance += r * (time - meanTime); variance += r * r
        }
        guard variance > 0, covariance > 0 else { return nil }
        return standardRate(near: variance / covariance, tolerance: matchTolerance)
    }

    static func measure(demuxer: Demuxer, videoStreamIndex: Int32, declared: AVRational,
                        timeBase: AVRational) -> AVRational? {
        var pts: [Int64] = [], bytes = 0
        try? demuxer.peekPackets(maxPackets: packetBudget) { packet in
            bytes += Int(packet.pointee.size)
            if packet.pointee.stream_index == videoStreamIndex { pts.append(packet.pointee.pts) }
            return pts.count >= targetFrames || bytes >= byteBudget
        }
        return measuredRate(declared: declared, videoPts: pts, timeBase: timeBase)
    }

    private static func standardRate(near measured: Double, tolerance: Double) -> AVRational? {
        guard measured > 0 else { return nil }
        return CFRFrameGrid.standardRates
            .map { (rate: $0, error: abs(measured - Double($0.num) / Double($0.den)) / (Double($0.num) / Double($0.den))) }
            .filter { $0.error <= tolerance }
            .min { $0.error < $1.error }?.rate
    }
}
