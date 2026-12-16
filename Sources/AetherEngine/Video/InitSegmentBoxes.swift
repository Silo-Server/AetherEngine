import Foundation
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

/// Read-only walk over an `ftyp`+`moov` init segment for post-movenc rewrites (`APACSampleEntry`,
/// `AACPrimingEditList`). Delegates ISO-BMFF parsing and splicing to shared `MP4BoxReader`.
struct InitSegmentBoxes {
    struct Box {
        let start: Int
        let type: String
        let payload: Int
        let end: Int
    }

    let bytes: [UInt8]

    init(_ data: Data) { bytes = [UInt8](data) }

    func u32(_ o: Int) -> UInt32? { MP4BoxReader.checkedU32(bytes, at: o) }

    func fourcc(_ o: Int) -> String? {
        guard o >= 0, o + 4 <= bytes.count else { return nil }
        return String(bytes: bytes[o..<(o + 4)], encoding: .ascii)
    }

    func boxes(_ start: Int, _ end: Int) -> [Box] {
        guard start >= 0, start <= end, end <= bytes.count else { return [] }
        return MP4BoxReader.children(in: bytes, range: start..<end, allowLargeSize: false).compactMap { box -> Box? in
            guard fourcc(box.start + 4) != nil else { return nil }
            return Box(start: box.start, type: box.type, payload: box.bodyStart, end: box.end)
        }
    }

    func child(_ parent: Box, _ type: String) -> Box? {
        boxes(parent.payload, parent.end).first { $0.type == type }
    }

    var moov: Box? { boxes(0, bytes.count).first { $0.type == "moov" } }

    /// Every `soun` track in file order, with its `mdia`.
    func soundTracks(in moov: Box) -> [(trak: Box, mdia: Box)] {
        boxes(moov.payload, moov.end).compactMap { trak -> (trak: Box, mdia: Box)? in
            guard trak.type == "trak",
                  let mdia = child(trak, "mdia"),
                  let hdlr = child(mdia, "hdlr"),
                  fourcc(hdlr.payload + 8) == "soun"
            else { return nil }
            return (trak, mdia)
        }
    }

    func splice(_ range: Range<Int>, with insert: [UInt8], ancestors: [Box]) -> Data {
        MP4BoxReader.splice(bytes, replacing: range, with: insert, ancestorStarts: ancestors.map(\.start))
    }

    static func bigEndian(_ v: UInt32) -> [UInt8] { MP4BoxReader.be32(v) }
}

/// Sodalite#267: installs an explicit "trim nothing" `edts`/`elst` on a fragmented init's AAC track
/// when the source states priming (folded into packet timestamps by FFmpeg, avoiding CoreMedia's
/// 2112-sample default guess).
enum AACPrimingEditList {
    static let editBox: [UInt8] = {
        var payload = MP4BoxReader.be32(1)   // entry_count
        payload += MP4BoxReader.be32(0)      // segment_duration (whole track)
        payload += MP4BoxReader.be32(0)      // media_time
        payload += [0, 1, 0, 0]              // media_rate 1.0
        return MP4BoxReader.box("edts", MP4BoxReader.fullBox("elst", version: 0, flags: 0, payload: payload))
    }()

    static func installing(in initBytes: Data) -> Data? {
        let walk = InitSegmentBoxes(initBytes)
        guard let moov = walk.moov, let trak = walk.soundTracks(in: moov).first?.trak,
              walk.child(trak, "edts") == nil, let tkhd = walk.child(trak, "tkhd")
        else { return nil }
        return walk.splice(tkhd.end..<tkhd.end, with: editBox, ancestors: [trak, moov])
    }

    static func sourceStatesPriming(_ stream: UnsafePointer<AVStream>, containerFormatName: String?) -> Bool {
        let par = stream.pointee.codecpar.pointee
        guard par.codec_id == AV_CODEC_ID_AAC else { return false }
        return statesPriming(
            initialPadding: par.initial_padding,
            containerFormatName: containerFormatName,
            frames: stream.pointee.nb_frames,
            frameSize: par.frame_size,
            sampleRate: par.sample_rate,
            duration: stream.pointee.duration,
            timeBase: stream.pointee.time_base
        )
    }

    static func statesPriming(
        initialPadding: Int32, containerFormatName: String?, frames: Int64,
        frameSize: Int32, sampleRate: Int32, duration: Int64, timeBase: AVRational
    ) -> Bool {
        if initialPadding > 0 { return true }
        guard let name = containerFormatName, name.contains("mp4") || name.contains("mov"),
              frames > 0, frameSize > 0, sampleRate > 0, duration > 0, timeBase.num > 0, timeBase.den > 0
        else { return false }
        let perSample = AVRational(num: 1, den: sampleRate)
        let coded = av_rescale_q(frames * Int64(frameSize), perSample, timeBase)
        return coded - duration >= av_rescale_q(64, perSample, timeBase)
    }
}

/// Streaming ISO-BMFF splitter routing `ftyp`+`moov` to `onHeaderComplete` and fragment boxes
/// (`moof`/`mdat`/`styp`/`sidx`) to `onFragmentBytes`, discarding `mfra`/unknown boxes.
final class FragmentSplitter {
    let onHeaderComplete: (Data) -> Void
    let onFragmentBytes: (UnsafePointer<UInt8>, Int) -> Void

    private enum Phase {
        case awaitingHeader(largeSize: Bool)
        case insideHeader(boxType: String, remaining: Int)
        case insideFragment(remaining: Int)
        case insideDiscard(remaining: Int)
    }

    private var phase: Phase = .awaitingHeader(largeSize: false)
    private var pendingHeader: [UInt8] = []
    private var headerBuffer = Data()

    init(onHeaderComplete: @escaping (Data) -> Void,
         onFragmentBytes: @escaping (UnsafePointer<UInt8>, Int) -> Void) {
        self.onHeaderComplete = onHeaderComplete
        self.onFragmentBytes = onFragmentBytes
        self.pendingHeader.reserveCapacity(16)
    }

    func feed(_ bytes: UnsafePointer<UInt8>, count: Int) {
        var offset = 0
        while offset < count {
            switch phase {
            case .awaitingHeader(let largeSize):
                let target = largeSize ? 16 : 8
                let take = min(target - pendingHeader.count, count - offset)
                pendingHeader.append(contentsOf: UnsafeBufferPointer(start: bytes + offset, count: take))
                offset += take
                switch MP4BoxReader.parseStreamingHeader(pendingHeader) {
                case .needMore:
                    return
                case .needLargeSize:
                    phase = .awaitingHeader(largeSize: true)
                case .box(let type, _, let bodySize):
                    let headerBytes = pendingHeader
                    pendingHeader.removeAll(keepingCapacity: true)
                    startBox(type: type, headerBytes: headerBytes, bodySize: bodySize)
                }

            case .insideHeader(let boxType, let remaining):
                let take = min(remaining, count - offset)
                headerBuffer.append(bytes + offset, count: take)
                offset += take
                let left = remaining - take
                if left == 0 {
                    if boxType == "moov" {
                        onHeaderComplete(headerBuffer)
                        headerBuffer = Data()
                    }
                    phase = .awaitingHeader(largeSize: false)
                } else {
                    phase = .insideHeader(boxType: boxType, remaining: left)
                }

            case .insideFragment(let remaining):
                let take = min(remaining, count - offset)
                onFragmentBytes(bytes + offset, take)
                offset += take
                phase = remaining == take ? .awaitingHeader(largeSize: false) : .insideFragment(remaining: remaining - take)

            case .insideDiscard(let remaining):
                let take = min(remaining, count - offset)
                offset += take
                phase = remaining == take ? .awaitingHeader(largeSize: false) : .insideDiscard(remaining: remaining - take)
            }
        }
    }

    private func startBox(type: String, headerBytes: [UInt8], bodySize: Int) {
        switch type {
        case "ftyp", "moov":
            headerBuffer.append(contentsOf: headerBytes)
            if bodySize == 0 {
                if type == "moov" {
                    onHeaderComplete(headerBuffer)
                    headerBuffer = Data()
                }
                phase = .awaitingHeader(largeSize: false)
            } else {
                phase = .insideHeader(boxType: type, remaining: bodySize)
            }
        case "moof", "mdat", "styp", "sidx":
            headerBytes.withUnsafeBufferPointer { buf in
                if let base = buf.baseAddress { onFragmentBytes(base, buf.count) }
            }
            phase = bodySize == 0 ? .awaitingHeader(largeSize: false) : .insideFragment(remaining: bodySize)
        default:
            phase = bodySize == 0 ? .awaitingHeader(largeSize: false) : .insideDiscard(remaining: bodySize)
        }
    }
}

/// Final-stage fMP4 muxer input guard enforcing strictly increasing DTS and PTS >= DTS per stream.
/// Rescues SSAI ad seams where independently muxed audio arrives with `pts < dts`; `Int64.min` passes through.
struct OutputTimestampSanitizer {
    private var lastDtsByStream: [Int32: Int64] = [:]

    /// Returns nil when DTS already sits at `Int64.max` (audit SEG-101); caller drops the packet.
    mutating func sanitize(streamIndex: Int32, pts: Int64, dts: Int64) -> (pts: Int64, dts: Int64)? {
        guard dts != Int64.min else { return (pts, dts) }
        var outDts = dts
        if let last = lastDtsByStream[streamIndex], outDts <= last {
            let (bumped, overflow) = last.addingReportingOverflow(1)
            guard !overflow else { return nil }
            outDts = bumped
        }
        let outPts = pts == Int64.min ? outDts : max(pts, outDts)
        lastDtsByStream[streamIndex] = outDts
        return (outPts, outDts)
    }
}
