import Foundation
import CoreMedia
import CoreVideo
import VideoToolbox
import os
import AetherLibavcodec
import AetherLibavutil

/// The codec the transcode route encodes to.
public enum VideoTranscodeCodec: String, Sendable, Equatable { case hevc, h264 }

/// What the transcode route is encoding, published while such a session plays.
public struct VideoTranscodeStatus: Sendable, Equatable {
    public let codec: VideoTranscodeCodec
    public let width: Int
    public let height: Int
    public let isTenBit: Bool
    public let bitRate: Int
}

enum VideoTranscoderError: Error, CustomStringConvertible {
    case sessionCreationFailed(status: OSStatus), notHardwareAccelerated, primingFailed(reason: String)
    case encodeFailed(status: OSStatus), cancelled, sourceStreamMissing

    var description: String {
        switch self {
        case .sessionCreationFailed(let s): "VideoTranscoder: VTCompressionSessionCreate failed (\(s))"
        case .notHardwareAccelerated: "VideoTranscoder: no hardware encoder for this format"
        case .primingFailed(let r): "VideoTranscoder: priming the encoder failed (\(r))"
        case .encodeFailed(let s): "VideoTranscoder: encode failed (\(s))"
        case .sourceStreamMissing: "VideoTranscoder: the source has no video stream to decode"
        case .cancelled: "VideoTranscoder: cancelled"
        }
    }
}

/// Hardware VTCompressionSession encoder for AirPlay transcoding (`dts == pts`, no reordering).
/// Reuses the primed session cached by `hardwareEncoderAccepts` to halve transcode TTFF.
final class VideoTranscoder: @unchecked Sendable {
    struct Configuration: Equatable, Sendable {
        var codec: VideoTranscodeCodec, width: Int32, height: Int32, isTenBit: Bool, frameRate: Double
        var colorPrimaries: AVColorPrimaries, colorTransfer: AVColorTransferCharacteristic, colorMatrix: AVColorSpace
        var fullRange: Bool, masteringDisplay: Data? = nil, contentLightLevel: Data? = nil
        var isHDR: Bool { colorTransfer == AVCOL_TRC_SMPTE2084 || colorTransfer == AVCOL_TRC_ARIB_STD_B67 }
        var bitRate: Int {
            VideoTranscoder.targetBitRate(codec: codec, width: Int(width), height: Int(height), frameRate: frameRate, isTenBit: isTenBit)
        }
    }

    /// One encoded picture owning a directly populated `AVPacket` (zero intermediate `[UInt8]` copy).
    final class EncodedFrame: @unchecked Sendable {
        let ptsTicks: Int64, durationTicks: Int64, isKeyframe: Bool, byteCount: Int
        private var packet: UnsafeMutablePointer<AVPacket>?

        init(packet: UnsafeMutablePointer<AVPacket>, ptsTicks: Int64, durationTicks: Int64, isKeyframe: Bool, byteCount: Int) {
            self.packet = packet; self.ptsTicks = ptsTicks; self.durationTicks = durationTicks
            self.isKeyframe = isKeyframe; self.byteCount = byteCount
        }
        deinit { if packet != nil { av_packet_free(&packet) } }

        func takePacket(streamIndex: Int32) -> UnsafeMutablePointer<AVPacket>? {
            guard let pkt = packet else { return nil }
            packet = nil
            pkt.pointee.stream_index = streamIndex; pkt.pointee.pts = ptsTicks; pkt.pointee.dts = ptsTicks
            pkt.pointee.duration = durationTicks; pkt.pointee.pos = -1
            if isKeyframe { pkt.pointee.flags |= AV_PKT_FLAG_KEY }
            return pkt
        }
    }

    static let maxFramesInFlight = 6

    static func targetBitRate(codec: VideoTranscodeCodec, width: Int, height: Int, frameRate: Double, isTenBit: Bool) -> Int {
        let rate = frameRate.isFinite && frameRate > 0 ? min(frameRate, 60) : 30
        var bits = Double(max(1, width)) * Double(max(1, height)) * rate * (codec == .hevc ? 0.13 : 0.19)
        if isTenBit { bits *= 1.25 }
        return Int(min(max(bits, 1_500_000), 45_000_000))
    }

    let configuration: Configuration
    let outputParameters: UnsafeMutablePointer<AVCodecParameters>
    var deinterlace = DeinterlaceConfig()
    var status: VideoTranscodeStatus {
        VideoTranscodeStatus(codec: configuration.codec, width: Int(configuration.width), height: Int(configuration.height),
                             isTenBit: configuration.isTenBit, bitRate: configuration.bitRate)
    }

    private let lock = NSCondition()
    private let record: [UInt8]
    private var session: VTCompressionSession
    private var sessionRebuilds = 0, run: UInt64 = 0, output: [EncodedFrame] = [], framesInFlight = 0
    private var failure: OSStatus?, invalidated = false, forceNextKeyframe = true, sessionReportedInvalid = false
    private var encodedFrameCount = 0, encodedByteCount = 0

    @inline(__always) private func sync<T>(_ body: () throws -> T) rethrows -> T { lock.lock(); defer { lock.unlock() }; return try body() }

    init(configuration: Configuration) throws {
        self.configuration = configuration
        let (session, record): (VTCompressionSession, [UInt8])
        if let reused = Self.takePrimedSession(for: configuration) {
            (session, record) = reused
        } else {
            let fresh = try Self.makeSession(configuration)
            do { (session, record) = (fresh, try Self.primedConfigurationRecord(session: fresh, configuration: configuration)) }
            catch { VTCompressionSessionInvalidate(fresh); throw error }
        }
        do { outputParameters = try Self.makeOutputParameters(configuration: configuration, record: record) }
        catch { VTCompressionSessionInvalidate(session); throw error }
        self.record = record; self.session = session
        EngineLog.emitLazy("[Transcode] hardware \(configuration.codec.rawValue) encoder ready: \(configuration.width)x\(configuration.height) \(configuration.isTenBit ? "10" : "8")-bit @\(String(format: "%.2f", configuration.frameRate)) fps, \(configuration.bitRate / 1000) kb/s, record \(outputParameters.pointee.extradata_size) B", category: .session)
    }

    deinit {
        invalidate()
        var params: UnsafeMutablePointer<AVCodecParameters>? = outputParameters
        avcodec_parameters_free(&params)
    }

    func beginRun() -> UInt64 {
        VTCompressionSessionCompleteFrames(currentSession, untilPresentationTimeStamp: .invalid)
        return sync {
            run &+= 1; output.removeAll(keepingCapacity: true); forceNextKeyframe = true; lock.broadcast(); return run
        }
    }

    func encode(_ pixelBuffer: CVPixelBuffer, ptsTicks: Int64, durationTicks: Int64, timeBase: AVRational,
                forceKeyframe: Bool, run frameRun: UInt64, isCancelled: () -> Bool) throws {
        guard let prep = try sync({ () -> (VTCompressionSession, Bool, Bool)? in
            while framesInFlight >= Self.maxFramesInFlight, !invalidated, failure == nil, frameRun == run {
                if isCancelled() { throw VideoTranscoderError.cancelled }
                _ = lock.wait(until: Date().addingTimeInterval(0.05))
            }
            if let failure { throw VideoTranscoderError.encodeFailed(status: failure) }
            guard !invalidated, frameRun == run else { return nil }
            if isCancelled() { throw VideoTranscoderError.cancelled }
            let kf = forceKeyframe || forceNextKeyframe
            forceNextKeyframe = false; framesInFlight += 1
            let repInvalid = sessionReportedInvalid; sessionReportedInvalid = false
            return (self.session, kf, repInvalid)
        }) else { return }

        var (session, keyframe, reportedInvalid) = prep
        if reportedInvalid {
            guard let rebuilt = rebuildSession(replacing: session) else {
                sync { framesInFlight -= 1; failure = kVTInvalidSessionErr; lock.broadcast() }
                throw VideoTranscoderError.encodeFailed(status: kVTInvalidSessionErr)
            }
            session = rebuilt; keyframe = true
        }

        let pts = CMTime(value: ptsTicks &* Int64(timeBase.num), timescale: timeBase.den)
        let dur = durationTicks > 0 ? CMTime(value: durationTicks &* Int64(timeBase.num), timescale: timeBase.den) : .invalid
        let refusedInline = InlineRefusal()
        func submit(to session: VTCompressionSession, keyframe: Bool) -> OSStatus {
            refusedInline.begin()
            let st = VTCompressionSessionEncodeFrame(
                session, imageBuffer: pixelBuffer, presentationTimeStamp: pts, duration: dur,
                frameProperties: keyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary : nil,
                infoFlagsOut: nil
            ) { [weak self] status, infoFlags, sampleBuffer in
                if infoFlags.contains(.frameDropped) { self?.noteDroppedFrame(ptsTicks: ptsTicks) }
                if status == kVTInvalidSessionErr, refusedInline.noteIfInline() { return }
                self?.receive(status: status, sampleBuffer: sampleBuffer, ptsTicks: ptsTicks, durationTicks: durationTicks, run: frameRun)
            }
            return refusedInline.end() ? kVTInvalidSessionErr : st
        }
        var status = submit(to: session, keyframe: keyframe)
        if status == kVTInvalidSessionErr, let rebuilt = rebuildSession(replacing: session) { status = submit(to: rebuilt, keyframe: true) }
        if status != noErr {
            sync { framesInFlight -= 1; failure = status; lock.broadcast() }
            throw VideoTranscoderError.encodeFailed(status: status)
        }
    }

    private func rebuildSession(replacing dead: VTCompressionSession) -> VTCompressionSession? {
        if let existing = sync({ () -> VTCompressionSession?? in
            if invalidated { return .some(nil) }
            if session !== dead { return .some(session) }
            return nil
        }) { return existing }
        guard let fresh = try? Self.makeSession(configuration) else { return nil }
        guard let freshRecord = try? Self.primedConfigurationRecord(session: fresh, configuration: configuration),
              freshRecord == record else {
            VTCompressionSessionInvalidate(fresh)
            EngineLog.emitLazy("[Transcode] the encoder was invalidated and its replacement writes another configuration record; the session cannot go on", category: .session)
            return nil
        }
        let (installed, result, rebuilds) = sync { () -> (Bool, VTCompressionSession?, Int) in
            guard !invalidated, session === dead else { return (false, invalidated ? nil : session, 0) }
            session = fresh; sessionRebuilds += 1; return (true, fresh, sessionRebuilds)
        }
        if installed {
            VTCompressionSessionInvalidate(dead)
            EngineLog.emitLazy("[Transcode] the system invalidated the encoder; rebuilt it with the same record (rebuild \(rebuilds)), the stream goes on from a keyframe", category: .session)
        } else {
            VTCompressionSessionInvalidate(fresh)
        }
        return result
    }

    private var currentSession: VTCompressionSession { sync { session } }
    func invalidateSessionForTesting() { VTCompressionSessionInvalidate(currentSession) }
    func completeFrames() { VTCompressionSessionCompleteFrames(currentSession, untilPresentationTimeStamp: .invalid) }
    var hasFramesInFlight: Bool { sync { framesInFlight > 0 } }
    var totals: (frames: Int, bytes: Int) { sync { (encodedFrameCount, encodedByteCount) } }

    func takeOutput(run frameRun: UInt64) throws -> [EncodedFrame] {
        try sync {
            if let failure { throw VideoTranscoderError.encodeFailed(status: failure) }
            guard frameRun == run, !output.isEmpty else { return [] }
            let frames = output; output.removeAll(keepingCapacity: true); return frames
        }
    }

    func invalidate() {
        let first = sync { let f = !invalidated; invalidated = true; lock.broadcast(); return f }
        if first { VTCompressionSessionInvalidate(currentSession) }
    }

    private func noteDroppedFrame(ptsTicks: Int64) {
        sync { forceNextKeyframe = true }
        EngineLog.emitLazy("[Transcode] the encoder dropped the frame at tick \(ptsTicks); the next one is a keyframe", category: .session)
    }

    private func receive(status: OSStatus, sampleBuffer: CMSampleBuffer?, ptsTicks: Int64, durationTicks: Int64, run frameRun: UInt64) {
        let frame = status == noErr ? sampleBuffer.flatMap { Self.encodedFrame(from: $0, ptsTicks: ptsTicks, durationTicks: durationTicks) } : nil
        sync {
            framesInFlight -= 1
            if status == kVTInvalidSessionErr { sessionReportedInvalid = true }
            else if status != noErr { if failure == nil { failure = status } }
            else if let frame, frameRun == run, !invalidated {
                output.append(frame); encodedFrameCount += 1; encodedByteCount += frame.byteCount
            }
            lock.broadcast()
        }
    }

    private static func encodedFrame(from sampleBuffer: CMSampleBuffer, ptsTicks: Int64, durationTicks: Int64) -> EncodedFrame? {
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }
        let length = CMBlockBufferGetDataLength(block)
        guard length > 0, length <= Int(Int32.max), let packet = av_packet_alloc() else { return nil }
        guard av_new_packet(packet, Int32(length)) >= 0, let dst = packet.pointee.data,
              CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: dst) == kCMBlockBufferNoErr else {
            var owned: UnsafeMutablePointer<AVPacket>? = packet; av_packet_free(&owned); return nil
        }
        var isKeyframe = true
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false),
           CFArrayGetCount(arr) > 0, let rawDict = CFArrayGetValueAtIndex(arr, 0) {
            let dict = Unmanaged<CFDictionary>.fromOpaque(rawDict).takeUnretainedValue() as NSDictionary
            if let notSync = dict.object(forKey: kCMSampleAttachmentKey_NotSync) as? Bool { isKeyframe = !notSync }
        }
        return EncodedFrame(packet: packet, ptsTicks: ptsTicks, durationTicks: durationTicks, isKeyframe: isKeyframe, byteCount: length)
    }

    // MARK: - Session Creation, Priming & Reuse

    private static func pixelFormat(isTenBit: Bool, fullRange: Bool) -> OSType {
        switch (isTenBit, fullRange) {
        case (true, true): kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        case (true, false): kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        case (false, true): kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        case (false, false): kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        }
    }

    private static func makeSession(_ configuration: Configuration) throws -> VTCompressionSession {
        guard #available(visionOS 1.1, *) else { throw VideoTranscoderError.notHardwareAccelerated }
        let spec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
        ]
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: pixelFormat(isTenBit: configuration.isTenBit, fullRange: configuration.fullRange),
            kCVPixelBufferWidthKey: Int(configuration.width), kCVPixelBufferHeightKey: Int(configuration.height),
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: configuration.width, height: configuration.height,
            codecType: configuration.codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
            encoderSpecification: spec as CFDictionary, imageBufferAttributes: attrs as CFDictionary,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        guard status == noErr, let session = created else { throw VideoTranscoderError.sessionCreationFailed(status: status) }
        func set(_ key: CFString, _ value: CFTypeRef) {
            let r = VTSessionSetProperty(session, key: key, value: value)
            if r != noErr { EngineLog.emitLazy("[Transcode] encoder property \(key) not set (\(r))", category: .session, level: .verbose) }
        }
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_MaximizePowerEfficiency, kCFBooleanTrue)
        let profile: CFString = switch (configuration.codec, configuration.isTenBit) {
        case (.hevc, true): kVTProfileLevel_HEVC_Main10_AutoLevel
        case (.hevc, false): kVTProfileLevel_HEVC_Main_AutoLevel
        case (.h264, _): kVTProfileLevel_H264_High_AutoLevel
        }
        set(kVTCompressionPropertyKey_ProfileLevel, profile)
        let bitRate = configuration.bitRate
        set(kVTCompressionPropertyKey_AverageBitRate, bitRate as CFNumber)
        set(kVTCompressionPropertyKey_DataRateLimits, [bitRate * 3 / 2 / 8, 1] as CFArray)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, configuration.frameRate as CFNumber)
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 20 as CFNumber)
        if let p = CVColorPrimariesGetStringForIntegerCodePoint(Int32(configuration.colorPrimaries.rawValue)) { set(kVTCompressionPropertyKey_ColorPrimaries, p.takeUnretainedValue()) }
        if let t = CVTransferFunctionGetStringForIntegerCodePoint(Int32(configuration.colorTransfer.rawValue)) { set(kVTCompressionPropertyKey_TransferFunction, t.takeUnretainedValue()) }
        if let m = CVYCbCrMatrixGetStringForIntegerCodePoint(Int32(configuration.colorMatrix.rawValue)) { set(kVTCompressionPropertyKey_YCbCrMatrix, m.takeUnretainedValue()) }
        if configuration.codec == .hevc, configuration.isHDR {
            if let md = configuration.masteringDisplay { set(kVTCompressionPropertyKey_MasteringDisplayColorVolume, md as CFData) }
            if let cll = configuration.contentLightLevel { set(kVTCompressionPropertyKey_ContentLightLevelInfo, cll as CFData) }
        }
        var hardware: CFTypeRef?
        let read = withUnsafeMutablePointer(to: &hardware) {
            VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder, allocator: nil, valueOut: $0)
        }
        if read == noErr, let hardware, CFGetTypeID(hardware) == CFBooleanGetTypeID(), !CFBooleanGetValue((hardware as! CFBoolean)) {
            VTCompressionSessionInvalidate(session); throw VideoTranscoderError.notHardwareAccelerated
        }
        VTCompressionSessionPrepareToEncodeFrames(session)
        return session
    }

    private static func primedConfigurationRecord(session: VTCompressionSession, configuration: Configuration) throws -> [UInt8] {
        var buffer: CVPixelBuffer?
        let made = CVPixelBufferCreate(nil, Int(configuration.width), Int(configuration.height),
                                       pixelFormat(isTenBit: configuration.isTenBit, fullRange: configuration.fullRange),
                                       [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &buffer)
        guard made == kCVReturnSuccess, let buffer else { throw VideoTranscoderError.primingFailed(reason: "pixel buffer \(made)") }
        fillBlack(buffer, isTenBit: configuration.isTenBit, fullRange: configuration.fullRange)
        if let p = CVColorPrimariesGetStringForIntegerCodePoint(Int32(configuration.colorPrimaries.rawValue)) { CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, p.takeUnretainedValue(), .shouldPropagate) }
        if let t = CVTransferFunctionGetStringForIntegerCodePoint(Int32(configuration.colorTransfer.rawValue)) { CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, t.takeUnretainedValue(), .shouldPropagate) }
        if let m = CVYCbCrMatrixGetStringForIntegerCodePoint(Int32(configuration.colorMatrix.rawValue)) { CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, m.takeUnretainedValue(), .shouldPropagate) }

        let box = OSAllocatedUnfairLock(initialState: PrimingBox())
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: buffer, presentationTimeStamp: CMTime(value: 0, timescale: 90_000), duration: .invalid,
            frameProperties: [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary, infoFlagsOut: nil
        ) { status, _, sampleBuffer in
            let desc = sampleBuffer.flatMap(CMSampleBufferGetFormatDescription)
            box.withLockUnchecked { $0.status = status; $0.description = desc }
        }
        guard status == noErr else { throw VideoTranscoderError.primingFailed(reason: "encode \(status)") }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        let (encodeStatus, description) = box.withLockUnchecked { ($0.status, $0.description) }
        guard encodeStatus == noErr, let description else { throw VideoTranscoderError.primingFailed(reason: "output \(encodeStatus)") }
        guard let annexB = annexBParameterSets(description, codec: configuration.codec) else {
            throw VideoTranscoderError.primingFailed(reason: "no parameter sets in the format description")
        }
        let codecID = configuration.codec == .hevc ? AV_CODEC_ID_HEVC : AV_CODEC_ID_H264
        guard let record = VideoConfigRecord.fromAnnexB(annexB, codecID: codecID, width: configuration.width, height: configuration.height) else {
            throw VideoTranscoderError.primingFailed(reason: "no configuration record from the parameter sets")
        }
        return record
    }

    private static func fillBlack(_ buffer: CVPixelBuffer, isTenBit: Bool, fullRange: Bool) {
        CVPixelBufferLockBaseAddress(buffer, []); defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        for plane in 0..<CVPixelBufferGetPlaneCount(buffer) {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { continue }
            let size = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane)
            if isTenBit {
                let v: UInt16 = plane == 0 ? (fullRange ? 0 : 64 << 6) : 512 << 6
                var pattern: UInt32 = (UInt32(v) << 16) | UInt32(v)
                memset_pattern4(base, &pattern, size)
            } else {
                memset(base, plane == 0 ? (fullRange ? 0 : 16) : 128, size)
            }
        }
    }

    static func annexBParameterSets(_ description: CMFormatDescription, codec: VideoTranscodeCodec) -> [UInt8]? {
        var count = 0
        func parameterSet(at index: Int) -> (UnsafePointer<UInt8>, Int)? {
            var ptr: UnsafePointer<UInt8>?, size = 0
            let status = codec == .hevc
                ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(description, parameterSetIndex: index, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
                : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(description, parameterSetIndex: index, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            guard status == noErr, let ptr, size > 0 else { return nil }
            return (ptr, size)
        }
        guard let first = parameterSet(at: 0), count > 0 else { return nil }
        var out: [UInt8] = []
        for i in 0..<count {
            guard let (ptr, size) = i == 0 ? first : parameterSet(at: i) else { return nil }
            out += [0, 0, 0, 1]; out += UnsafeBufferPointer(start: ptr, count: size)
        }
        return out
    }

    private static func makeOutputParameters(configuration: Configuration, record: [UInt8]) throws -> UnsafeMutablePointer<AVCodecParameters> {
        guard let params = avcodec_parameters_alloc() else { throw VideoTranscoderError.primingFailed(reason: "codec parameters allocation") }
        guard let extradata = av_mallocz(record.count + Int(AV_INPUT_BUFFER_PADDING_SIZE))?.assumingMemoryBound(to: UInt8.self) else {
            var p: UnsafeMutablePointer<AVCodecParameters>? = params; avcodec_parameters_free(&p)
            throw VideoTranscoderError.primingFailed(reason: "extradata allocation")
        }
        record.withUnsafeBufferPointer { extradata.update(from: $0.baseAddress!, count: record.count) }
        params.pointee.codec_type = AVMEDIA_TYPE_VIDEO
        params.pointee.codec_id = configuration.codec == .hevc ? AV_CODEC_ID_HEVC : AV_CODEC_ID_H264
        params.pointee.width = configuration.width; params.pointee.height = configuration.height
        params.pointee.format = (configuration.isTenBit ? AV_PIX_FMT_YUV420P10LE : AV_PIX_FMT_YUV420P).rawValue
        params.pointee.extradata = extradata; params.pointee.extradata_size = Int32(record.count)
        params.pointee.color_primaries = configuration.colorPrimaries
        params.pointee.color_trc = configuration.colorTransfer; params.pointee.color_space = configuration.colorMatrix
        params.pointee.color_range = configuration.fullRange ? AVCOL_RANGE_JPEG : AVCOL_RANGE_MPEG
        params.pointee.field_order = AV_FIELD_PROGRESSIVE; params.pointee.video_delay = 0
        params.pointee.bit_rate = Int64(configuration.bitRate)
        switch configuration.codec {
        case .hevc where record.count > 12: params.pointee.profile = Int32(record[1] & 0x1F); params.pointee.level = Int32(record[12])
        case .h264 where record.count > 3: params.pointee.profile = Int32(record[1]); params.pointee.level = Int32(record[3])
        default: break
        }
        return params
    }

    private struct PrimingBox: @unchecked Sendable { var status: OSStatus = -1, description: CMFormatDescription? }
    private struct PrimedSession: @unchecked Sendable {
        let id = UUID()
        let configuration: Configuration, session: VTCompressionSession, record: [UInt8], createdAt: TimeInterval
    }
    private struct CapabilityState: @unchecked Sendable { var cache: [String: Bool] = [:], primed: PrimedSession? }
    private static let capabilityState = OSAllocatedUnfairLock(initialState: CapabilityState())
    private static let primedSessionLifetime: TimeInterval = 30

    private static func takePrimedSession(for configuration: Configuration) -> (VTCompressionSession, [UInt8])? {
        let now = ProcessInfo.processInfo.systemUptime
        let (matched, expired): (PrimedSession?, VTCompressionSession?) = capabilityState.withLockUnchecked { s in
            guard let existing = s.primed else { return (nil, nil) }
            if now - existing.createdAt >= primedSessionLifetime { s.primed = nil; return (nil, existing.session) }
            guard existing.configuration == configuration else { return (nil, nil) }
            s.primed = nil; return (existing, nil)
        }
        if let expired { VTCompressionSessionInvalidate(expired) }
        return matched.map { ($0.session, $0.record) }
    }

    static func hardwareEncoderAccepts(_ configuration: Configuration) -> Bool {
        let key = String(describing: configuration)
        if let cached = capabilityState.withLockUnchecked({ $0.cache[key] }) { return cached }
        var accepted = false, primed: PrimedSession?
        if let session = try? makeSession(configuration) {
            if let record = try? primedConfigurationRecord(session: session, configuration: configuration) {
                accepted = true
                primed = PrimedSession(configuration: configuration, session: session, record: record, createdAt: ProcessInfo.processInfo.systemUptime)
            } else { VTCompressionSessionInvalidate(session) }
        }
        let displaced: VTCompressionSession? = capabilityState.withLockUnchecked { s in
            s.cache[key] = accepted
            guard let primed else { return nil }
            let old = s.primed?.session; s.primed = primed; return old
        }
        if let displaced { VTCompressionSessionInvalidate(displaced) }
        if let id = primed?.id {
            // Capture only the ID. A claimed or replaced encoder belongs to its new owner.
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + primedSessionLifetime) {
                let unused = capabilityState.withLockUnchecked { state -> VTCompressionSession? in
                    guard state.primed?.id == id else { return nil }
                    defer { state.primed = nil }
                    return state.primed?.session
                }
                if let unused { VTCompressionSessionInvalidate(unused) }
            }
        }
        return accepted
    }

    static func hardwareEncoderAvailable(codec: VideoTranscodeCodec, width: Int32, height: Int32, isTenBit: Bool) -> Bool {
        let key = "\(codec.rawValue)-\(width)x\(height)-\(isTenBit)"
        if let cached = capabilityState.withLockUnchecked({ $0.cache[key] }) { return cached }
        let probe = Configuration(codec: codec, width: width, height: height, isTenBit: isTenBit, frameRate: 30,
                                  colorPrimaries: AVCOL_PRI_BT709, colorTransfer: AVCOL_TRC_BT709, colorMatrix: AVCOL_SPC_BT709,
                                  fullRange: false, masteringDisplay: nil, contentLightLevel: nil)
        var available = false
        if let session = try? makeSession(probe) { available = true; VTCompressionSessionInvalidate(session) }
        capabilityState.withLockUnchecked { $0.cache[key] = available }
        return available
    }
}

extension VideoTranscoder.Configuration {
    init(codec: VideoTranscodeCodec, source: UnsafePointer<AVCodecParameters>, frameRate: Double?, deinterlace: DeinterlaceConfig = DeinterlaceConfig()) {
        let par = source.pointee
        let depth = av_pix_fmt_desc_get(AVPixelFormat(rawValue: par.format)).map { Int($0.pointee.comp.0.depth) } ?? 8
        let hd = par.height >= 720 || par.width >= 1280
        let transfer = par.color_trc == AVCOL_TRC_UNSPECIFIED ? AVCOL_TRC_BT709 : par.color_trc
        let hdr = transfer == AVCOL_TRC_SMPTE2084 || transfer == AVCOL_TRC_ARIB_STD_B67
        let primaries: AVColorPrimaries = par.color_primaries != AVCOL_PRI_UNSPECIFIED ? par.color_primaries
            : hdr ? AVCOL_PRI_BT2020 : hd ? AVCOL_PRI_BT709 : par.height == 576 ? AVCOL_PRI_BT470BG : AVCOL_PRI_SMPTE170M
        let matrix: AVColorSpace = par.color_space != AVCOL_SPC_UNSPECIFIED && par.color_space != AVCOL_SPC_RGB ? par.color_space
            : hdr ? AVCOL_SPC_BT2020_NCL : hd ? AVCOL_SPC_BT709 : par.height == 576 ? AVCOL_SPC_BT470BG : AVCOL_SPC_SMPTE170M
        let hdr10 = HDR10StaticMetadataSEI.declared(by: source).values
        let rate = frameRate.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 30
        self.init(codec: codec, width: par.width, height: par.height, isTenBit: codec == .hevc && (depth > 8 || hdr),
                  frameRate: Self.declaresInterlace(source) && Self.deinterlaceMayDoubleRate(deinterlace) ? rate * 2 : rate,
                  colorPrimaries: primaries, colorTransfer: transfer, colorMatrix: matrix, fullRange: par.color_range == AVCOL_RANGE_JPEG,
                  masteringDisplay: hdr10.masteringDisplay, contentLightLevel: hdr10.contentLightLevel)
    }

    static func deinterlaceMayDoubleRate(_ deinterlace: DeinterlaceConfig) -> Bool { deinterlace.mode == .auto && deinterlace.fieldRate == .field }
    static func declaresInterlace(_ source: UnsafePointer<AVCodecParameters>) -> Bool {
        switch source.pointee.field_order { case AV_FIELD_TT, AV_FIELD_BB, AV_FIELD_TB, AV_FIELD_BT: return true; default: return false }
    }
}

private final class InlineRefusal: @unchecked Sendable {
    private struct State: Sendable { var open = false, refused = false }
    private let state = OSAllocatedUnfairLock(initialState: State())
    func begin() { state.withLock { $0 = State(open: true, refused: false) } }
    func noteIfInline() -> Bool { state.withLock { if $0.open { $0.refused = true }; return $0.open } }
    func end() -> Bool { state.withLock { $0.open = false; return $0.refused } }
}
