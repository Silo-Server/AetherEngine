#if TrueHDObjectAudio || DTSXObjectAudio
import Foundation
#endif
#if TrueHDObjectAudio
import TrueHD
#endif
#if DTSXObjectAudio
import Accelerate
import AetherLibavcodec
import AetherLibavutil
#endif

// MARK: - TrueHDObjectAudioDecoder

#if TrueHDObjectAudio
/// TrueHD Atmos object + bed companion decoder over LibTrueHD with post-reset metadata hold.
final class TrueHDObjectAudioDecoder: ObjectAudioDecoding {
    struct DecoderError: Error, CustomStringConvertible {
        let status: Int32, message: String
        var description: String { "TrueHDObjectAudioDecoder: status \(status) \(message)" }
    }

    private let handle: OpaquePointer, hold = ObjectMetadataHold()
    private var roles: [ObjectAudioRole] = [], rolesSerial: UInt32?, planes: [UnsafePointer<Float>] = []
    private var bedRoles: [ObjectAudioRole] = [], bedRolesSerial: UInt32?, bedPlanes: [UnsafePointer<Float>] = []
    private var lent: ObjectMetadataHold.Copy?
    private(set) var selfResetCount = 0

    init() throws {
        guard let handle = truehd_atmos_decoder_create(TRUEHD_ATMOS_PRESENTATION_HIGHEST) else {
            throw DecoderError(status: TRUEHD_ATMOS_ERR_INVALID_ARGUMENT, message: "create failed")
        }
        self.handle = handle
        _ = truehd_atmos_decoder_set_bed_companion(handle, true)
        _ = truehd_atmos_decoder_set_ignore_interpolation(handle, true)
    }

    deinit { truehd_atmos_decoder_destroy(handle) }
    func push(_ bytes: UnsafeRawBufferPointer) throws {
        guard let base = bytes.baseAddress, bytes.count > 0 else { return }
        let status = truehd_atmos_decoder_push(handle, base.assumingMemoryBound(to: UInt8.self), bytes.count, Int64.min)
        if status == TRUEHD_ATMOS_ERR_PANIC { let f = error(status); reset(); selfResetCount += 1; throw f }
        guard status == TRUEHD_ATMOS_OK else { throw error(status) }
    }
    func nextBlock() throws -> ObjectAudioDecodedBlock? {
        lent = nil
        while true {
            if let released = hold.nextReleased() { lent = released; return released.block }
            guard let (block, firstStates) = try pull() else { return nil }
            if let block = hold.admit(block, firstStates: firstStates) { return block }
        }
    }

    private func pull() throws -> (ObjectAudioDecodedBlock, [ObjectAudioElementState?]?)? {
        var block = TrueHDAtmosBlock()
        let status = truehd_atmos_decoder_pull(handle, &block)
        if status == TRUEHD_ATMOS_NEED_MORE_DATA { return nil }
        if status == TRUEHD_ATMOS_ERR_PANIC { let f = error(status); reset(); selfResetCount += 1; throw f }
        guard status == TRUEHD_ATMOS_OK else { throw error(status) }

        let channels = Int(block.channel_count)
        if rolesSerial != block.layout_serial { rolesSerial = block.layout_serial; roles = (0..<channels).map { Self.role(forSpeaker: block.speakers[$0]) } }
        planes.removeAll(keepingCapacity: true); for c in 0..<channels { planes.append(UnsafePointer(block.channels[c]!)) }

        var bed: ObjectAudioBed?
        let bedChannels = Int(block.bed_channel_count)
        if bedChannels > 0, let chs = block.bed_channels, let spks = block.bed_speakers {
            if bedRolesSerial != block.layout_serial || bedRoles.count != bedChannels {
                bedRolesSerial = block.layout_serial; bedRoles = (0..<bedChannels).map { Self.role(forSpeaker: spks[$0]) }
            }
            bedPlanes.removeAll(keepingCapacity: true); for c in 0..<bedChannels { bedPlanes.append(UnsafePointer(chs[c]!)) }
            bed = ObjectAudioBed(roles: bedRoles, planes: bedPlanes)
        }

        var updates: [ObjectAudioMetadataUpdate] = [], firstStates: [ObjectAudioElementState?]?
        if block.flags & TRUEHD_ATMOS_BLOCK_METADATA_UPDATED != 0, let mdPtr = block.metadata {
            let md = mdPtr.pointee, count = min(Int(md.element_count), channels)
            for u in 0..<Int(md.update_count) {
                let upd = md.updates[u]
                if u == 0 { firstStates = (0..<count).map { Self.pointSource(for: upd.elements[$0]) } }
                let states = (0..<count).map { e -> ObjectAudioElementState? in
                    let el = upd.elements[e]; return el.flags & TRUEHD_ATMOS_ELEMENT_CHANGED != 0 ? Self.pointSource(for: el) : nil
                }
                updates.append(ObjectAudioMetadataUpdate(frameOffset: Int(upd.frame_offset), states: states))
            }
        }
        return (ObjectAudioDecodedBlock(
            sampleRate: Int(block.sample_rate), frameCount: Int(block.frame_count),
            inputFrameOffset: Int64(block.input_frame_offset), configurationGeneration: Int(block.layout_serial),
            isDiscontinuity: block.flags & TRUEHD_ATMOS_BLOCK_DISCONTINUITY != 0,
            roles: roles, planes: planes, updates: updates, bed: bed), firstStates)
    }

    func reset() { _ = truehd_atmos_decoder_reset(handle); hold.arm(); lent = nil }
    func releaseHeldBlocks() { hold.releaseAll() }
    private func error(_ status: Int32) -> DecoderError { DecoderError(status: status, message: truehd_atmos_decoder_last_error(handle).map { String(cString: $0) } ?? "") }

    private static let speakerRoles: [UInt8: ObjectAudioRole] = [
        TRUEHD_ATMOS_SPEAKER_LFE: .lfe, TRUEHD_ATMOS_SPEAKER_LFE2: .lfe,
        TRUEHD_ATMOS_SPEAKER_L: .bed(.left), TRUEHD_ATMOS_SPEAKER_R: .bed(.right), TRUEHD_ATMOS_SPEAKER_C: .bed(.center),
        TRUEHD_ATMOS_SPEAKER_LS: .bed(.sideLeft), TRUEHD_ATMOS_SPEAKER_RS: .bed(.sideRight),
        TRUEHD_ATMOS_SPEAKER_LB: .bed(.rearLeft), TRUEHD_ATMOS_SPEAKER_RB: .bed(.rearRight),
        TRUEHD_ATMOS_SPEAKER_LW: .bed(.wideLeft), TRUEHD_ATMOS_SPEAKER_RW: .bed(.wideRight),
        TRUEHD_ATMOS_SPEAKER_TFL: .bed(.topFrontLeft), TRUEHD_ATMOS_SPEAKER_TFR: .bed(.topFrontRight),
        TRUEHD_ATMOS_SPEAKER_TSL: .bed(.topMiddleLeft), TRUEHD_ATMOS_SPEAKER_TSR: .bed(.topMiddleRight),
        TRUEHD_ATMOS_SPEAKER_TBL: .bed(.topRearLeft), TRUEHD_ATMOS_SPEAKER_TBR: .bed(.topRearRight),
        TRUEHD_ATMOS_SPEAKER_LSC: .fixed(SIMD3(0.25, 0, 0)), TRUEHD_ATMOS_SPEAKER_RSC: .fixed(SIMD3(0.75, 0, 0)),
        TRUEHD_ATMOS_SPEAKER_CB: .fixed(SIMD3(0.5, 1, 0)),
        TRUEHD_ATMOS_SPEAKER_LSD: .fixed(SpatialSpeaker.sideLeft.position), TRUEHD_ATMOS_SPEAKER_RSD: .fixed(SpatialSpeaker.sideRight.position),
        TRUEHD_ATMOS_SPEAKER_TC: .fixed(SIMD3(0.5, 0.5, 1)), TRUEHD_ATMOS_SPEAKER_TFC: .fixed(SIMD3(0.5, 0.25, 1)),
    ]

    static func role(forSpeaker code: UInt8) -> ObjectAudioRole { speakerRoles[code] ?? .object }
    static func pointSource(for element: TrueHDAtmosElement) -> ObjectAudioElementState {
        let active = element.flags & TRUEHD_ATMOS_ELEMENT_ACTIVE != 0
        let p = element.kind == TRUEHD_ATMOS_ELEMENT_ISF ? (Float(0.5), Float(0.5), Float(0.5)) : element.position
        return ObjectAudioElementState(position: SIMD3(p.0, p.1, max(0, p.2)), gain: active ? element.gain : 0)
    }
}
#endif

// MARK: - DTSXObjectAudioDecoder

#if DTSXObjectAudio
/// DTS:X decoder over FFmpeg `dca` (`x_heights=1`) with reusable ring buffer and Accelerate `vDSP` PCM conversion.
final class DTSXObjectAudioDecoder: ObjectAudioDecoding {
    struct DecoderError: Error, CustomStringConvertible { let message: String; var description: String { "DTSXObjectAudioDecoder: \(message)" } }
    enum Verdict: Equatable { case renders(String), refused(String) }

    static let channels: [(AVChannel, ObjectAudioRole)] = [
        (AV_CHAN_FRONT_CENTER, .bed(.center)), (AV_CHAN_FRONT_LEFT, .bed(.left)), (AV_CHAN_FRONT_RIGHT, .bed(.right)),
        (AV_CHAN_SIDE_LEFT, .bed(.sideLeft)), (AV_CHAN_SIDE_RIGHT, .bed(.sideRight)), (AV_CHAN_LOW_FREQUENCY, .lfe),
        (AV_CHAN_BACK_LEFT, .bed(.rearLeft)), (AV_CHAN_BACK_RIGHT, .bed(.rearRight)),
        (AV_CHAN_TOP_FRONT_LEFT, .bed(.topFrontLeft)), (AV_CHAN_TOP_FRONT_RIGHT, .bed(.topFrontRight)),
        (AV_CHAN_TOP_BACK_LEFT, .bed(.topRearLeft)), (AV_CHAN_TOP_BACK_RIGHT, .bed(.topRearRight)),
    ]
    static let bedCount = 8, primingFrames = 2, verdictFrames = 8, standardFoldGain: Float = 23170 / 32768
    static let bedRoles = channels.prefix(bedCount).map(\.1), roles = channels.dropFirst(bedCount).map(\.1)
    static let folds = folds(gain: standardFoldGain), unityFolds = folds(gain: 1)
    private static let slotByChannel: [AVChannel.RawValue: Int] = Dictionary(uniqueKeysWithValues: channels.enumerated().map { ($0.element.0.rawValue, $0.offset) })
    private static let discontinuityUpdates = [ObjectAudioMetadataUpdate(frameOffset: 0, states: roles.map(state(for:)))]

    static func folds(gain: Float) -> [ObjectAudioBedFold] {
        [(SpatialSpeaker.topFrontLeft, SpatialSpeaker.left), (.topFrontRight, .right),
         (.topRearLeft, .rearLeft), (.topRearRight, .rearRight)].map {
            ObjectAudioBedFold(element: roles.firstIndex(of: .bed($0))!, plane: bedRoles.firstIndex(of: .bed($1))!, gain: gain)
        }
    }

    static func foldGain(presentation: Int64) -> Float? {
        switch presentation { case 1, 0xd1, 0xd3: return standardFoldGain; case 0xd0: return 1; default: return nil }
    }

    private struct Slot {
        var samples: UnsafeMutablePointer<Float>?, capacity = 0, frameCount = 0, inputFrameOffset: Int64 = 0
        var isDiscontinuity = false, foldGain: Float = DTSXObjectAudioDecoder.standardFoldGain
        mutating func buffer(for needed: Int) -> UnsafeMutablePointer<Float> {
            if needed > capacity || samples == nil { samples?.deallocate(); samples = .allocate(capacity: needed); capacity = needed }
            return samples!
        }
        mutating func free() { samples?.deallocate(); samples = nil; capacity = 0 }
    }

    private let context: UnsafeMutablePointer<AVCodecContext>, packet: UnsafeMutablePointer<AVPacket>, frame: UnsafeMutablePointer<AVFrame>
    private var parser: UnsafeMutablePointer<AVCodecParserContext>
    private var ring: [Slot] = Array(repeating: Slot(), count: 4), ringHead = 0, ringCount = 0, lentSlot = Slot()
    private var planes: [UnsafePointer<Float>] = [], bedPlanes: [UnsafePointer<Float>] = []
    private var inputFrames: Int64 = 0, priming = primingFrames, discontinuity = true, nominalFrames = 512, framesWithoutHeights = 0

    init() throws {
        guard let codec = avcodec_find_decoder(AV_CODEC_ID_DTS), let ctx = avcodec_alloc_context3(codec) else {
            throw DecoderError(message: "no dca decoder in this FFmpeg")
        }
        var options: OpaquePointer?; av_dict_set(&options, "x_heights", "1", 0)
        let opened = avcodec_open2(ctx, codec, &options), unknown = av_dict_get(options, "x_heights", nil, 0) != nil
        av_dict_free(&options)
        let parser = parserInit(AV_CODEC_ID_DTS)
        var packet = av_packet_alloc(), frame = av_frame_alloc()
        guard opened >= 0, !unknown, let parser, let packet, let frame else {
            if let parser { av_parser_close(parser) }
            av_packet_free(&packet); av_frame_free(&frame)
            var c: UnsafeMutablePointer<AVCodecContext>? = ctx; avcodec_free_context(&c)
            throw DecoderError(message: unknown ? "this FFmpegBuild cannot decode DTS:X heights (no x_heights option)"
                                                : "dca decoder did not open (\(FFmpegErr.text(for: opened)))")
        }
        context = ctx; self.parser = parser; self.packet = packet; self.frame = frame
    }

    deinit {
        for i in ring.indices { ring[i].free() }; lentSlot.free(); av_parser_close(parser)
        var p: UnsafeMutablePointer<AVPacket>? = packet; av_packet_free(&p)
        var f: UnsafeMutablePointer<AVFrame>? = frame; av_frame_free(&f)
        var c: UnsafeMutablePointer<AVCodecContext>? = context; avcodec_free_context(&c)
    }

    func verdict(feeding bytes: UnsafeRawBufferPointer) -> Verdict? {
        var verdict: Verdict?
        do {
            try parse(bytes) { [self] in
                guard verdict == nil else { return }
                guard frame.pointee.sample_rate == Int32(ObjectAudioRendering.sampleRate) else { verdict = .refused("\(frame.pointee.sample_rate) Hz"); return }
                if (8..<12).allSatisfy({ carries(Self.channels[$0].0) }) {
                    let pres = self.presentation
                    verdict = Self.foldGain(presentation: pres) != nil ? .renders("7.1.4")
                        : .refused("DTS:X in alternate presentation 0x\(String(pres, radix: 16)), whose height fold is not known, which plays as its 7.1 bed")
                } else {
                    framesWithoutHeights += 1
                    if framesWithoutHeights >= Self.verdictFrames { verdict = .refused(presentationText) }
                }
            }
        } catch { return .refused("\(error)") }
        return verdict
    }

    func push(_ bytes: UnsafeRawBufferPointer) throws { try parse(bytes) { [self] in try takeFrame() } }
    func nextBlock() throws -> ObjectAudioDecodedBlock? {
        guard ringCount > 0 else { return nil }
        let idx = ringHead; ringHead = (ringHead + 1) % ring.count; ringCount -= 1
        swap(&lentSlot, &ring[idx])
        guard let base = lentSlot.samples else { return nil }
        planes.removeAll(keepingCapacity: true); bedPlanes.removeAll(keepingCapacity: true)
        for c in 0..<Self.channels.count {
            let p = UnsafePointer(base + c * lentSlot.frameCount)
            if c < Self.bedCount { bedPlanes.append(p) } else { planes.append(p) }
        }
        return ObjectAudioDecodedBlock(
            sampleRate: ObjectAudioRendering.sampleRate, frameCount: lentSlot.frameCount, inputFrameOffset: lentSlot.inputFrameOffset,
            configurationGeneration: 1, isDiscontinuity: lentSlot.isDiscontinuity, roles: Self.roles, planes: planes,
            updates: lentSlot.isDiscontinuity ? Self.discontinuityUpdates : [],
            bed: ObjectAudioBed(roles: Self.bedRoles, planes: bedPlanes, folds: lentSlot.foldGain == 1 ? Self.unityFolds : Self.folds))
    }
    func reset() {
        ringHead = 0; ringCount = 0
        if ring.count > 8 { for i in 4..<ring.count { ring[i].free() }; ring.removeLast(ring.count - 4) }
        avcodec_flush_buffers(context); av_parser_close(parser); parser = parserInit(AV_CODEC_ID_DTS)!
        inputFrames = 0; priming = Self.primingFrames; discontinuity = true; framesWithoutHeights = 0
    }
    func releaseHeldBlocks() {
        try? parse(nil) { [self] in try takeFrame() }
        av_parser_close(parser); parser = parserInit(AV_CODEC_ID_DTS)!
    }
    private func parse(_ bytes: UnsafeRawBufferPointer?, onFrame: () throws -> Void) throws {
        var data = bytes?.baseAddress?.assumingMemoryBound(to: UInt8.self), remaining = Int32(bytes?.count ?? 0)
        repeat {
            var out: UnsafeMutablePointer<UInt8>?, outSize: Int32 = 0
            let used = av_parser_parse2(parser, context, &out, &outSize, data, remaining, Int64.min, Int64.min, 0)
            guard used >= 0 else { throw DecoderError(message: "parser: \(FFmpegErr.text(for: used))") }
            data = data.map { $0 + Int(used) }; remaining -= used
            if let out, outSize > 0 { try decode(out, outSize, onFrame: onFrame) } else if used == 0 { break }
        } while remaining > 0
    }
    private func decode(_ data: UnsafeMutablePointer<UInt8>, _ size: Int32, onFrame: () throws -> Void) throws {
        packet.pointee.data = data; packet.pointee.size = size
        defer { packet.pointee.data = nil; packet.pointee.size = 0 }
        let parsedFrames = parser.pointee.duration > 0 ? Int(parser.pointee.duration) : nominalFrames
        guard avcodec_send_packet(context, packet) >= 0 else { inputFrames += Int64(parsedFrames); discontinuity = true; return }
        var decodedAny = false
        while avcodec_receive_frame(context, frame) >= 0 {
            defer { av_frame_unref(frame) }
            decodedAny = true; nominalFrames = Int(frame.pointee.nb_samples); try onFrame()
        }
        if !decodedAny { inputFrames += Int64(parsedFrames); discontinuity = true }
    }

    private func takeFrame() throws {
        let frames = Int(frame.pointee.nb_samples), offset = inputFrames
        inputFrames += Int64(frames)
        guard frames > 0 else { return }
        if priming > 0 { priming -= 1; return }
        guard frame.pointee.sample_rate == Int32(ObjectAudioRendering.sampleRate) else { throw DecoderError(message: "\(frame.pointee.sample_rate) Hz frame") }
        if ringCount == ring.count {
            var next = Array(repeating: Slot(), count: ring.count * 2)
            for i in 0..<ringCount { next[i] = ring[(ringHead + i) % ring.count] }
            ring = next; ringHead = 0
        }
        let tail = (ringHead + ringCount) % ring.count, samples = ring[tail].buffer(for: frames * Self.channels.count)
        let len = vDSP_Length(frames), fmt = AVSampleFormat(rawValue: frame.pointee.format)
        var layout = frame.pointee.ch_layout, writtenMask: UInt16 = 0
        for index in 0..<Int(layout.nb_channels) {
            let channel = av_channel_layout_channel_from_index(&layout, UInt32(index))
            guard let slot = Self.slotByChannel[channel.rawValue] else { throw DecoderError(message: "channel \(channel.rawValue) outside DTS:X's 7.1.4") }
            guard let source = frame.pointee.extended_data[index] else { continue }
            let target = samples + slot * frames
            switch fmt {
            case AV_SAMPLE_FMT_S32P:
                var scale: Float = 1.0 / 2_147_483_648.0
                vDSP_vflt32(UnsafeRawPointer(source).assumingMemoryBound(to: Int32.self), 1, target, 1, len); vDSP_vsmul(target, 1, &scale, target, 1, len)
            case AV_SAMPLE_FMT_S16P:
                var scale: Float = 1.0 / 32_768.0
                vDSP_vflt16(UnsafeRawPointer(source).assumingMemoryBound(to: Int16.self), 1, target, 1, len); vDSP_vsmul(target, 1, &scale, target, 1, len)
            case AV_SAMPLE_FMT_FLTP:
                target.update(from: UnsafeRawPointer(source).assumingMemoryBound(to: Float.self), count: frames)
            default: throw DecoderError(message: "sample format \(frame.pointee.format)")
            }
            writtenMask |= 1 << slot
        }
        if writtenMask != (1 << Self.channels.count) - 1 {
            for slot in 0..<Self.channels.count where (writtenMask & (1 << slot)) == 0 { vDSP_vclr(samples + slot * frames, 1, len) }
        }
        ring[tail].frameCount = frames; ring[tail].inputFrameOffset = offset; ring[tail].isDiscontinuity = discontinuity
        ring[tail].foldGain = Self.foldGain(presentation: presentation) ?? Self.standardFoldGain
        ringCount += 1; discontinuity = false
    }

    private func carries(_ channel: AVChannel) -> Bool { var l = frame.pointee.ch_layout; return av_channel_layout_index_from_channel(&l, channel) >= 0 }
    private var presentation: Int64 { var v: Int64 = 1; return av_opt_get_int(context.pointee.priv_data, "x_presentation", 0, &v) >= 0 ? v : 1 }
    private var presentationText: String {
        switch context.pointee.profile {
        case AV_PROFILE_DTS_HD_MA_X_IMAX: return "DTS:X in an alternate presentation without heights, which plays as its 7.1 bed"
        case AV_PROFILE_DTS_HD_MA_X: return "DTS:X whose heights did not decode"
        default: return "no DTS:X extension in the standard presentation, \(frame.pointee.ch_layout.nb_channels) channels"
        }
    }
    static func state(for role: ObjectAudioRole) -> ObjectAudioElementState {
        if case .bed(let s) = role { return ObjectAudioElementState(position: s.position, gain: 1) }
        return ObjectAudioElementState(gain: 1)
    }
}
#endif
