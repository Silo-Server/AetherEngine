import Foundation

/// AC-3 / E-AC-3 sync-frame layout fields (`dac3`/`dec3`) used to detect live channel-layout switches.
struct AC3FrameLayout: Equatable, Sendable {
    struct Substream: Equatable, Sendable {
        let streamType: Int, substreamID: Int, sampleRateCode: Int
        let bitstreamID: Int, audioCodingMode: Int, lfeOn: Bool
    }

    let substreams: [Substream]
    private static let channelsPerCodingMode = [2, 1, 2, 3, 3, 4, 4, 5]

    var channelLayoutLabel: String {
        guard let first = substreams.first else { return "unknown" }
        return "\(Self.channelsPerCodingMode[first.audioCodingMode]).\(first.lfeOn ? 1 : 0)"
            + (substreams.count > 1 ? " +\(substreams.count - 1) substream(s)" : "")
    }

    init?(packet bytes: [UInt8]) {
        guard bytes.count >= 8, bytes[0] == 0x0B, bytes[1] == 0x77 else { return nil }
        let bsid = Int(bytes[5] >> 3)
        if bsid <= 10 {
            guard let sub = Self.parseAC3(bytes) else { return nil }
            substreams = [sub]; return
        }
        guard bsid <= 16 else { return nil }
        var parsed: [Substream] = [], offset = 0
        while offset + 6 <= bytes.count, bytes[offset] == 0x0B, bytes[offset + 1] == 0x77 {
            guard let (sub, frameBytes) = Self.parseEAC3(bytes, at: offset) else { break }
            parsed.append(sub); offset += frameBytes
        }
        guard !parsed.isEmpty else { return nil }
        substreams = parsed
    }

    private static func parseAC3(_ bytes: [UInt8]) -> Substream? {
        BitReader.withBytes(bytes, bitOffset: 32) { r -> Substream? in
            guard let rate = r.u(2), rate != 3, r.skip(6), let bsid = r.u(5), r.skip(3), let acmod = r.u(3) else { return nil }
            if acmod & 1 != 0, acmod != 1, !r.skip(2) { return nil }
            if acmod & 4 != 0, !r.skip(2) { return nil }
            if acmod == 2, !r.skip(2) { return nil }
            guard let lfe = r.u(1) else { return nil }
            return Substream(streamType: 0, substreamID: 0, sampleRateCode: rate, bitstreamID: bsid, audioCodingMode: acmod, lfeOn: lfe == 1)
        }
    }

    private static func parseEAC3(_ bytes: [UInt8], at offset: Int) -> (Substream, Int)? {
        BitReader.withBytes(bytes, bitOffset: (offset + 2) * 8) { r -> (Substream, Int)? in
            guard let st = r.u(2), st != 3, let sid = r.u(3), let words = r.u(11),
                  let fscod = r.u(2), let fscod2 = r.u(2), let acmod = r.u(3), let lfe = r.u(1),
                  let bsid = r.u(5), (11...16).contains(bsid) else { return nil }
            let rate = fscod == 3 ? (3 << 2) | fscod2 : fscod
            return (Substream(streamType: st, substreamID: sid, sampleRateCode: rate, bitstreamID: bsid, audioCodingMode: acmod, lfeOn: lfe == 1),
                    (words + 1) * 2)
        }
    }
}

/// Requires 3 consecutive AC-3 frames (96 ms) before confirming a layout switch (SEG-202).
struct AudioLayoutChangeGate: Sendable {
    static let framesToConfirm = 3
    private var candidate: AC3FrameLayout?
    private var candidateFrames = 0

    mutating func confirmsChange(_ layout: AC3FrameLayout, from current: AC3FrameLayout) -> Bool {
        guard layout != current else { reset(); return false }
        if layout == candidate { candidateFrames += 1 } else { candidate = layout; candidateFrames = 1 }
        guard candidateFrames >= Self.framesToConfirm else { return false }
        reset(); return true
    }

    mutating func reset() { candidate = nil; candidateFrames = 0 }
}
