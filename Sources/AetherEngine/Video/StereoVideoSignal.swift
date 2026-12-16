import Foundation
import AetherLibavcodec
import AetherLibavutil

/// How a stereoscopic (3D) source is presented (`LoadOptions.stereoPresentation`).
public enum StereoPresentation: Sendable, Equatable {
    case automatic
    case mono
    case sideBySide
    case overUnder
}

/// The 3D layout declared by the source video (`AetherEngine.sourceVideoStereoLayout`).
public enum VideoStereoLayout: Sendable, Equatable {
    case mono
    case multiview
    case sideBySide(rightViewFirst: Bool)
    case overUnder(rightViewFirst: Bool)
    case frameSequence(rightViewFirst: Bool)
    case other
}

extension VideoStereoLayout {
    static func resolve(
        multilayer: Bool,
        containerStereo: (type: AVStereo3DType, inverted: Bool)?
    ) -> VideoStereoLayout? {
        if multilayer { return .multiview }
        guard let containerStereo else { return nil }
        switch containerStereo.type {
        case AV_STEREO3D_2D: return .mono
        case AV_STEREO3D_SIDEBYSIDE: return .sideBySide(rightViewFirst: containerStereo.inverted)
        case AV_STEREO3D_TOPBOTTOM: return .overUnder(rightViewFirst: containerStereo.inverted)
        case AV_STEREO3D_FRAMESEQUENCE: return .frameSequence(rightViewFirst: containerStereo.inverted)
        default: return .other
        }
    }
}

/// Stereo signalling applied to fMP4 init + HLS master (HEVC only; measured on visionOS/macOS 27:
/// H.264 with `vexu` is refused with -12927/-11848 over HLS, and `REQ-VIDEO-LAYOUT` requires EXT-X-VERSION 12).
enum StereoVideoSignal: Equatable, Sendable {
    typealias Resolution = (signal: StereoVideoSignal?, reason: String)
    case multiview
    case framePacked(FramePacking)

    struct FramePacking: Equatable, Sendable {
        enum Kind: Equatable, Sendable { case sideBySide, overUnder }
        let kind: Kind
        let reversed: Bool
    }

    static let videoLayout = "CH-STEREO"

    static var systemPresentsStereo: Bool {
        #if os(visionOS)
        return true
        #else
        return false
        #endif
    }

    static func resolve(
        presentation: StereoPresentation,
        codecID: AVCodecID,
        multilayer: Bool,
        containerStereo: (type: AVStereo3DType, inverted: Bool)?,
        systemPresentsStereo: Bool = Self.systemPresentsStereo
    ) -> (signal: StereoVideoSignal?, reason: String) {
        guard systemPresentsStereo else { return (nil, "2D: this system presents video in 2D") }
        let packing: FramePacking
        switch presentation {
        case .mono:
            return (nil, "2D: the host asked for 2D")
        case .sideBySide:
            packing = FramePacking(kind: .sideBySide, reversed: false)
        case .overUnder:
            packing = FramePacking(kind: .overUnder, reversed: false)
        case .automatic:
            switch VideoStereoLayout.resolve(multilayer: multilayer, containerStereo: containerStereo) {
            case .multiview?:
                guard codecID == AV_CODEC_ID_HEVC else { return (nil, "2D: a multilayer stream that is not HEVC") }
                return (.multiview, "MV-HEVC: second view kept (lhvC, CH-STEREO)")
            case .sideBySide(let rightViewFirst)?:
                packing = FramePacking(kind: .sideBySide, reversed: rightViewFirst)
            case .overUnder(let rightViewFirst)?:
                packing = FramePacking(kind: .overUnder, reversed: rightViewFirst)
            default:
                return (nil, "2D: the source declares no stereo")
            }
        }
        guard codecID == AV_CODEC_ID_HEVC else {
            return (nil, "2D: frame-packed stereo is only signalled on HEVC (AVPlayer refuses it on H.264 over HLS)")
        }
        let name = packing.kind == .sideBySide ? "side by side" : "over-under"
        return (.framePacked(packing), "frame-packed \(name)\(packing.reversed ? ", right view first" : "") (vexu, CH-STEREO)")
    }

    static func containerStereo(_ codecpar: UnsafePointer<AVCodecParameters>) -> (type: AVStereo3DType, inverted: Bool)? {
        let nb = Int(codecpar.pointee.nb_coded_side_data)
        guard nb > 0, let sideData = codecpar.pointee.coded_side_data else { return nil }
        for i in 0..<nb {
            let item = sideData[i]
            guard item.type == AV_PKT_DATA_STEREO3D, let raw = item.data,
                  item.size >= MemoryLayout<AVStereo3D>.size else { continue }
            let stereo = raw.withMemoryRebound(to: AVStereo3D.self, capacity: 1) { $0.pointee }
            return (stereo.type, (stereo.flags & AV_STEREO3D_FLAG_INVERT) != 0)
        }
        return nil
    }

    static func viewPackingBox(_ packing: FramePacking) -> [UInt8] {
        let stri = MP4BoxReader.box("stri", [0, 0, 0, 0, UInt8(packing.reversed ? 0x08 : 0) | 0x03])
        let pkin = MP4BoxReader.box("pkin", [0, 0, 0, 0] + Array((packing.kind == .sideBySide ? "side" : "over").utf8))
        return MP4BoxReader.box("vexu", MP4BoxReader.box("eyes", stri) + MP4BoxReader.box("pack", pkin))
    }

    /// Appends `viewPackingBox(packing)` to the video track's VisualSampleEntry (replacing any `vexu`/`st3d`).
    static func installingViewPacking(_ packing: FramePacking, in initBytes: Data) -> Data? {
        let b = [UInt8](initBytes)
        guard let moov = MP4BoxReader.firstChild("moov", in: b, allowLargeSize: false) else { return nil }
        for trak in MP4BoxReader.children(in: b, range: moov.payload, allowLargeSize: false) where trak.type == "trak" {
            guard let mdia = MP4BoxReader.firstChild("mdia", in: b, range: trak.payload, allowLargeSize: false),
                  let hdlr = MP4BoxReader.firstChild("hdlr", in: b, range: mdia.payload, allowLargeSize: false),
                  MP4BoxReader.fourCC(b, at: hdlr.bodyStart + 8) == "vide",
                  let minf = MP4BoxReader.firstChild("minf", in: b, range: mdia.payload, allowLargeSize: false),
                  let stbl = MP4BoxReader.firstChild("stbl", in: b, range: minf.payload, allowLargeSize: false),
                  let stsd = MP4BoxReader.firstChild("stsd", in: b, range: stbl.payload, allowLargeSize: false),
                  stsd.bodyStart + 8 <= stsd.end,
                  let entry = MP4BoxReader.children(in: b, range: (stsd.bodyStart + 8)..<stsd.end, allowLargeSize: false).first,
                  entry.bodyStart + 78 <= entry.end
            else { continue }
            var children: [UInt8] = []
            for box in MP4BoxReader.children(in: b, range: (entry.bodyStart + 78)..<entry.end, allowLargeSize: false)
            where box.type != "vexu" && box.type != "st3d" {
                children += b[box.start..<box.end]
            }
            children += viewPackingBox(packing)
            let newEntry = MP4BoxReader.be32(UInt32(86 + children.count))
                + Array(b[(entry.start + 4)..<(entry.bodyStart + 78)]) + children
            return MP4BoxReader.splice(b, replacing: entry.start..<entry.end, with: newEntry,
                                       ancestorStarts: [stsd.start, stbl.start, minf.start, mdia.start, trak.start, moov.start])
        }
        return nil
    }
}
