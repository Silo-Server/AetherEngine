import Foundation

/// Pump-local evidence that an active AVC IDR slice references an SPS whose core decoder signature
/// differs from the native init's `avcC` (#785). Zero-alloc on non-SPS/PPS/IDR packets.
struct H264ConfigurationTracker {
    struct Mismatch: Sendable, Equatable {
        let width: Int, height: Int, spsID: Int, ppsID: Int
        var summary: String { "H264 active SPS/PPS differs from native init: \(width)x\(height), SPS=\(spsID), PPS=\(ppsID)" }
    }

    private let baselineSignatures: Set<[UInt8]>
    private var sps: [Int: [UInt8]], pps: [Int: [UInt8]]

    init?(avcC: [UInt8]) {
        guard avcC.count >= 7, avcC[0] == 1, [0, 1, 3].contains(avcC[4] & 3) else { return nil }
        var cursor = 6, sequences: [Int: [UInt8]] = [:], pictures: [Int: [UInt8]] = [:]
        func readSet() -> [UInt8]? {
            guard cursor + 2 <= avcC.count else { return nil }
            let size = (Int(avcC[cursor]) << 8) | Int(avcC[cursor + 1]); cursor += 2
            guard size > 0, size <= avcC.count - cursor else { return nil }
            defer { cursor += size }; return Array(avcC[cursor..<(cursor + size)])
        }
        for _ in 0..<Int(avcC[5] & 31) {
            guard let nal = readSet(), let id = Self.sequenceID(nal),
                  H264SPS.dimensions(fromNAL: nal) != nil, sequences[id] == nil else { return nil }
            sequences[id] = nal
        }
        guard cursor < avcC.count else { return nil }
        let ppsCount = Int(avcC[cursor]); cursor += 1
        for _ in 0..<ppsCount {
            guard let nal = readSet(), let ids = Self.pictureIDs(nal),
                  sequences[ids.sps] != nil, pictures[ids.pps] == nil else { return nil }
            pictures[ids.pps] = nal
        }
        guard !sequences.isEmpty, !pictures.isEmpty else { return nil }
        baselineSignatures = Set(sequences.values.compactMap(H264SPS.decoderSignature(fromNAL:)))
        sps = sequences; pps = pictures
    }

    private static func walkNALs(_ bytes: UnsafeBufferPointer<UInt8>, lengthSize: Int,
                                 _ visit: (_ offset: Int, _ size: Int) -> Bool) -> Bool {
        var cursor = 0, count = 0
        while cursor < bytes.count {
            guard bytes.count - cursor >= lengthSize, count < 4096 else { return false }
            var size = 0; for i in 0..<lengthSize { size = (size << 8) | Int(bytes[cursor + i]) }
            cursor += lengthSize
            guard size > 0, size <= bytes.count - cursor, bytes[cursor] & 0x80 == 0 else { return false }
            guard visit(cursor, size) else { return false }
            count += 1; cursor += size
        }
        return true
    }

    mutating func observe(_ bytes: UnsafeBufferPointer<UInt8>, lengthSize: Int) -> Mismatch? {
        guard [1, 2, 4].contains(lengthSize), let base = bytes.baseAddress else { return nil }
        var hasRelevant = false
        guard Self.walkNALs(bytes, lengthSize: lengthSize, { offset, _ -> Bool in
            let t = bytes[offset] & 31
            if t == 5 || t == 7 || t == 8 { hasRelevant = true }
            return true
        }), hasRelevant else { return nil }

        var sequences = sps, pictures = pps, mismatch: Mismatch? = nil
        let baseline = baselineSignatures
        let valid = Self.walkNALs(bytes, lengthSize: lengthSize) { offset, size -> Bool in
            switch bytes[offset] & 31 {
            case 7:
                guard size <= 65535 else { return false }
                let nal = Array(bytes[offset..<(offset + size)])
                guard let id = Self.sequenceID(nal), H264SPS.dimensions(fromNAL: nal) != nil else { return false }
                sequences[id] = nal; return true
            case 8:
                guard size <= 65535 else { return false }
                let nal = Array(bytes[offset..<(offset + size)])
                guard let ids = Self.pictureIDs(nal) else { return false }
                pictures[ids.pps] = nal; return true
            case 5:
                guard let id = Self.slicePPS(base + offset, count: min(size, 33)),
                      let pic = pictures[id], let ids = Self.pictureIDs(pic),
                      let seq = sequences[ids.sps], let dim = H264SPS.dimensions(fromNAL: seq),
                      let sig = H264SPS.decoderSignature(fromNAL: seq) else { return true }
                if !baseline.contains(sig) { mismatch = Mismatch(width: dim.width, height: dim.height, spsID: ids.sps, ppsID: id) }
                return true
            default: return true
            }
        }
        guard valid else { return nil }
        sps = sequences; pps = pictures
        return mismatch
    }

    private static func parseRBSP<T>(_ ptr: UnsafePointer<UInt8>, count: Int, _ body: (inout BitReader) -> T?) -> T? {
        RBSP.withUnescaped(ptr + 1, count: count - 1) { rbsp -> T? in var r = BitReader(rbsp); return body(&r) } ?? nil
    }
    private static func sequenceID(_ nal: [UInt8]) -> Int? {
        guard nal.count >= 5, nal[0] & 0x9F == 7 else { return nil }
        return nal.withUnsafeBufferPointer { b -> Int? in parseRBSP(b.baseAddress!, count: b.count) { r -> Int? in
            guard r.skip(24), let id = r.ue(), id < 32 else { return nil }; return id
        } }
    }
    private static func pictureIDs(_ nal: [UInt8]) -> (pps: Int, sps: Int)? {
        guard nal.count >= 2, nal[0] & 0x9F == 8 else { return nil }
        return nal.withUnsafeBufferPointer { b -> (pps: Int, sps: Int)? in parseRBSP(b.baseAddress!, count: b.count) { r -> (pps: Int, sps: Int)? in
            guard let p = r.ue(), p < 256, let s = r.ue(), s < 32 else { return nil }; return (p, s)
        } }
    }
    private static func slicePPS(_ ptr: UnsafePointer<UInt8>, count: Int) -> Int? {
        guard count >= 2, ptr[0] & 0x9F == 5, ptr[0] & 0x60 != 0 else { return nil }
        return parseRBSP(ptr, count: count) { r -> Int? in
            guard r.ue() != nil, let t = r.ue(), t <= 9, t % 5 == 2, let p = r.ue(), p < 256 else { return nil }; return p
        }
    }
}
