import Foundation
import CoreMedia
import CoreVideo
import IOSurface
import VideoToolbox
import os
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

/// Tells a picture that does not come back from one that a key frame will heal.
struct DecodeFailureRun {
    /// Failures in a row, with this many key frames among them.
    static let limit = 300, keyFrames = 2
    /// Without the key frames: a stream that never sends one. 20 s at 60 frames a second.
    static let limitWithoutKeyFrames = 1200
    private var failures = 0, keyFramesTried = 0, told = false

    mutating func noteDecoded() { failures = 0; keyFramesTried = 0 }
    mutating func noteKeyFrame() { keyFramesTried += 1 }
    /// A seek or a new session. Pictures that were only held back for a key frame say nothing about the ones after it.
    mutating func noteRestart() { if keyFramesTried == 0 { failures = 0 } }
    /// True once, when the run has become too long.
    mutating func noteFailure() -> Bool {
        failures += 1
        guard !told, failures >= (keyFramesTried >= Self.keyFrames ? Self.limit : Self.limitWithoutKeyFrames) else { return false }
        told = true
        return true
    }
    /// For a stream this decoder can never show. True once.
    mutating func giveUp() -> Bool { defer { told = true }; return !told }
}

/// VTDecompressionSession-backed HEVC / H.264 (raw live streams) / VP9 / AV1-DV hardware decoder for `SoftwarePlaybackHost`.
final class HardwareVideoDecoder: VideoDecodingPipeline, @unchecked Sendable {
    private struct HDR10PlusKey: Hashable, Sendable {
        let value: CMTimeValue, timescale: CMTimeScale
        init(_ time: CMTime) { value = time.value; timescale = time.timescale }
    }

    private struct SkipState: Sendable {
        var onFrame: DecodedFrameHandler?
        var skipUntilPTS: CMTime?
        var framesDecoded: UInt64 = 0
        var onSessionLost: (@Sendable () -> Void)?
        var onKeyframeWhileLost: (@Sendable () -> Void)?
        var callbackFailures = 0
        var failures = DecodeFailureRun()
        var onDecodeStuck: (@Sendable () -> Void)?
        var annexBRefusal: (@Sendable () -> Void)?
        var callbackFailureSession: UInt64 = 0
    }

    private struct StaticHDR10State: Sendable {
        var values = HDR10StaticMetadataSEI.Values.none
        var keyFramesLeft = 0
    }

    private static let hdr10PlusPendingLimit = 64
    static let callbackFailureLogInterval = 100
    static var canDecodeAV1InHardware: Bool { VTCapabilityProbe.av1HardwareUsable }

    static func decodesAV1DolbyVision(stream: UnsafeMutablePointer<AVStream>) -> Bool {
        canDecodeAV1InHardware && !AV1DolbyVisionRPU.softwareDecodeForced
            && AV1DolbyVisionRPU.carriesProfile10_1(stream: stream)
    }

    // Separate leaf locks: `close()` holds `lock` across VT waits that invoke output callbacks.
    private let lock = NSLock()
    private let skipState = OSAllocatedUnfairLock(initialState: SkipState())
    private let epochState = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    private let hdr10PlusState = OSAllocatedUnfairLock<[HDR10PlusKey: Data]>(initialState: [:])
    private let staticHDR10State = OSAllocatedUnfairLock(initialState: StaticHDR10State())
    @inline(__always) private func sync<T>(_ body: () throws -> T) rethrows -> T { lock.lock(); defer { lock.unlock() }; return try body() }

    var onFrame: DecodedFrameHandler? { get { skipState.withLock { $0.onFrame } } set { skipState.withLock { $0.onFrame = newValue } } }
    var skipUntilPTS: CMTime? { get { skipState.withLock { $0.skipUntilPTS } } set { skipState.withLock { $0.skipUntilPTS = newValue } } }
    var framesDecoded: UInt64 { skipState.withLock { $0.framesDecoded } }
    var onSessionLost: (@Sendable () -> Void)? { get { skipState.withLock { $0.onSessionLost } } set { skipState.withLock { $0.onSessionLost = newValue } } }
    var onKeyframeWhileLost: (@Sendable () -> Void)? { get { skipState.withLock { $0.onKeyframeWhileLost } } set { skipState.withLock { $0.onKeyframeWhileLost = newValue } } }
    /// Told once when the picture does not come back. See `DecodeFailureRun`.
    var onDecodeStuck: (@Sendable () -> Void)? { get { skipState.withLock { $0.onDecodeStuck } } set { skipState.withLock { $0.onDecodeStuck = newValue } } }
    private func noteFailure() { if skipState.withLock({ $0.failures.noteFailure() }) { tellStuck() } }
    /// For a packet, on the decode thread. One from before a seek says nothing about the place that the stream is at now.
    private func noteFailure(of epoch: UInt64?, _ note: (inout DecodeFailureRun) -> Bool = { $0.noteFailure() }) {
        if sync({ (epoch == nil || epoch == feedEpoch) && skipState.withLockUnchecked { note(&$0.failures) } }) { tellStuck() }
    }
    private func tellStuck() {
        let (refusal, told) = skipState.withLock { ($0.annexBRefusal, $0.onDecodeStuck) }
        refusal?(); told?()
    }
    var callbackFailureCount: Int { skipState.withLock { $0.callbackFailures } }
    var feedEpoch: UInt64 { epochState.withLock { $0 } }
    func adoptFeedEpoch(_ epoch: UInt64) { epochState.withLock { $0 = epoch } }
    var isSessionLost: Bool { sync { sessionLost } }

    var onFirstHDR10PlusDetected: (@Sendable () -> Void)?
    var onA53Captions: (@Sendable ([CCDataParser.CCTriplet], Double) -> Void)?
    var onDecodedFormat: (@Sendable (DecodedVideoFormat) -> Void)?

    /// Zero-copy `av_buffer_ref` CMBlockBuffer wrapping (falls back to copy when `packet.buf == nil`).
    var useCustomBlockSource = true
    var allowsInPlaceOutputMetadata = false
    var appliesOutputMetadata = true
    var logsOpen = true

    func outputIsModifiable(_ infoFlags: VTDecodeInfoFlags) -> Bool {
        allowsInPlaceOutputMetadata || infoFlags.contains(.imageBufferModifiable)
    }

    #if DEBUG
    var onSubmittedToVideoToolboxForTesting: (() -> Void)?
    var onBlockBufferAllocatedForTesting: ((CMBlockBuffer) -> Void)?
    var pretendsToHaveSessionForTesting = false
    var callbackFailureSessionForTesting: UInt64 { skipState.withLock { $0.callbackFailureSession } }
    func markSessionLostForTesting() { sync { sessionLost = true } }
    func invalidateSessionForTesting() { sync { if let session { VTDecompressionSessionInvalidate(session) } } }
    #endif

    private var scansHDR10Plus = false, seenHDR10Plus = false, attachesAV1DolbyVisionRPU = false
    private var hdr10PlusFraming = VideoNALFraming.lengthPrefixed(size: 4)
    private var streamColor = ColorDescription.unspecified, streamCodecID = AV_CODEC_ID_NONE, streamProfile = AV_PROFILE_UNKNOWN
    private var reportedPixelBufferType: OSType = 0
    private let rpuFrameCopier = FrameCopier()
    private let rpuTable = AV1DolbyVisionRPUTable(logPrefix: "[HardwareVideoDecoder]")

    private var session: VTDecompressionSession?, formatDescription: CMVideoFormatDescription?
    private var timeBase = AVRational(num: 1, den: 90000), width: Int32 = 0, height: Int32 = 0
    private var codecName = "HEVC", formatCodecType = kCMVideoCodecType_HEVC, formatExtensions: NSDictionary?
    private let outputMetadataNormalizer = VideoToolboxOutputMetadataNormalizer()
    private var colorPrimaries: CFString?, colorTransfer: CFString?, colorMatrix: CFString?, pixelAspectRatio: AVRational?
    private var describedHDR10 = HDR10StaticMetadataSEI.Values.none
    private var sessionLost = false, awaitingKeyframe = false, droppedAwaitingKeyframe = 0
    private var decoderSpecification: NSDictionary?, pixelBufferAttributes: NSDictionary?
    /// Set before `open` for a stream with start codes. Only the decode thread and `open` touch `annexB`; a flush asks for a restart.
    var annexBSource: (feed: any AnnexBFeed, record: [UInt8])?
    private var annexB: (any AnnexBFeed)?
    /// The colour the host had assumed for a stream that names none (`untaggedVideoColor`).
    private var assumedHDR: ColorDescription?
    private let annexBRestarts = OSAllocatedUnfairLock(initialState: false)
    private var propagatesHDRDisplayMetadata = true, refConBox: Unmanaged<RefConBox>?

    fileprivate final class RefConBox {
        weak var decoder: HardwareVideoDecoder?
        init(_ decoder: HardwareVideoDecoder) { self.decoder = decoder }
    }

    final class CustomBlockSource {
        var avBuf: UnsafeMutablePointer<AVBufferRef>?
        let dataPtr: UnsafeMutableRawPointer
        var freeBlockRan = false

        init?(buf: UnsafeMutablePointer<AVBufferRef>, data: UnsafeMutablePointer<UInt8>? = nil) {
            guard let data = data ?? buf.pointee.data, let ref = av_buffer_ref(buf) else { return nil }
            avBuf = ref; dataPtr = UnsafeMutableRawPointer(data)
        }
        func releaseBuffer() { if avBuf != nil { av_buffer_unref(&avBuf) } }
        deinit { releaseBuffer() }
    }

    static func makeBlockBuffer(wrapping blockSource: CustomBlockSource, size: Int, dataLength: Int? = nil) -> (buffer: CMBlockBuffer?, status: OSStatus) {
        var source = CMBlockBufferCustomBlockSource(
            version: kCMBlockBufferCustomBlockSourceVersion,
            AllocateBlock: { refCon, _ in refCon.map { Unmanaged<CustomBlockSource>.fromOpaque($0).takeUnretainedValue().dataPtr } },
            FreeBlock: { refCon, _, _ in
                guard let refCon else { return }
                let holder = Unmanaged<CustomBlockSource>.fromOpaque(refCon).takeRetainedValue()
                holder.freeBlockRan = true; holder.releaseBuffer()
            },
            refCon: Unmanaged.passRetained(blockSource).toOpaque())
        var bb: CMBlockBuffer?
        let status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: size, blockAllocator: kCFAllocatorNull,
            customBlockSource: &source, offsetToData: 0, dataLength: dataLength ?? size,
            flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &bb)
        if status != kCMBlockBufferNoErr, !blockSource.freeBlockRan, let refCon = source.refCon {
            Unmanaged<CustomBlockSource>.fromOpaque(refCon).takeRetainedValue().releaseBuffer()
        }
        return (bb, status)
    }

    // MARK: - Open & Session Management

    func open(stream: UnsafeMutablePointer<AVStream>, onFrame: @escaping DecodedFrameHandler) throws {
        self.onFrame = onFrame
        guard let codecpar = stream.pointee.codecpar else { throw VideoDecoderError.noCodecParameters }
        timeBase = stream.pointee.time_base; width = codecpar.pointee.width; height = codecpar.pointee.height

        pixelAspectRatio = Self.resolvePixelAspectRatio(
            bitstream: codecpar.pointee.sample_aspect_ratio, container: stream.pointee.sample_aspect_ratio, width: width, height: height)
        if let sar = pixelAspectRatio, logsOpen {
            EngineLog.emitLazy("[HWDecoder] SAR \(sar.num):\(sar.den) on \(width)x\(height) (bitstream=\(codecpar.pointee.sample_aspect_ratio.num):\(codecpar.pointee.sample_aspect_ratio.den) container=\(stream.pointee.sample_aspect_ratio.num):\(stream.pointee.sample_aspect_ratio.den))", category: .swPlayback)
        }
        if codecpar.pointee.codec_id == AV_CODEC_ID_AV1, !Self.canDecodeAV1InHardware {
            throw VideoDecoderError.unsupportedCodec(id: codecpar.pointee.codec_id.rawValue)
        }
        let config = try VideoToolboxVideoFormat.make(stream: stream, record: annexBSource?.record)
        annexB = annexBSource?.feed; keepRefusal()
        assumedHDR = nil
        if annexB is AnnexBHEVCFeed, ColorAttachments.isHDRTransfer(codecpar.pointee.color_trc), let ed = codecpar.pointee.extradata,
           !AnnexBHEVCFeed.namesColor(extradata: Array(UnsafeBufferPointer(start: ed, count: Int(codecpar.pointee.extradata_size)))) {
            assumedHDR = ColorDescription(codecpar: codecpar)
        }
        codecName = config.codecName; formatCodecType = config.codecType
        resolveStaticHDR10(codecpar: codecpar)
        describedHDR10 = staticHDR10State.withLock { $0.values }
        let extensions = Self.extensions(config.extensions, carrying: describedHDR10)
        formatExtensions = extensions

        if codecpar.pointee.codec_id == AV_CODEC_ID_VP9 {
            #if os(macOS) || compiler(>=6.2.3)
            if #available(macOS 11.0, iOS 26.2, tvOS 26.2, visionOS 26.2, *) {
                VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9)
            }
            #endif
            guard VTIsHardwareDecodeSupported(kCMVideoCodecType_VP9) else {
                throw VideoDecoderError.hardwareDecoderUnavailable(codec: "VP9")
            }
        }

        var fd: CMVideoFormatDescription?
        let fdStatus = CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: config.codecType,
                                                      width: width, height: height, extensions: extensions, formatDescriptionOut: &fd)
        guard fdStatus == noErr, let formatDesc = fd else { throw VideoDecoderError.formatDescriptionFailed(status: fdStatus) }
        formatDescription = formatDesc

        let use10Bit = config.bitDepth > 8
        streamCodecID = codecpar.pointee.codec_id; streamProfile = codecpar.pointee.profile
        adoptColor(codecpar)
        hdr10PlusFraming = .lengthPrefixed(size: NALUnitChain.lengthPrefixSize(
            codecID: streamCodecID, extradata: codecpar.pointee.extradata, extradataSize: Int(codecpar.pointee.extradata_size)) ?? 4)
        decoderSpecification = [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true]
        pixelBufferAttributes = Self.outputAttributes(tenBit: use10Bit)

        let unmanaged = Unmanaged.passRetained(RefConBox(self))
        let createdStatus: OSStatus = sync {
            let created = makeSession(formatDescription: formatDesc, refCon: unmanaged)
            guard let createdSession = created.session else { return created.status }
            session = createdSession; beginSessionLocked(); refConBox = unmanaged
            return noErr
        }
        guard createdStatus == noErr else { unmanaged.release(); throw VideoDecoderError.sessionCreationFailed(status: createdStatus) }
        attachesAV1DolbyVisionRPU = Self.decodesAV1DolbyVision(stream: stream)
        if logsOpen {
            EngineLog.emitLazy("[HardwareVideoDecoder] opened \(codecName) \(width)x\(height) "
                           + (attachesAV1DolbyVisionRPU ? "Dolby Vision 10.1 (RPU attached per frame) " : "")
                           + "\(use10Bit ? "10-bit" : "8-bit") transfer=\(codecpar.pointee.color_trc.rawValue)", category: .swPlayback)
        }
    }

    private static func outputAttributes(tenBit: Bool) -> NSDictionary {
        [
            kCVPixelBufferPixelFormatTypeKey: tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: NSDictionary(), kCVPixelBufferMetalCompatibilityKey: true,
        ]
    }

    private func adoptColor(_ codecpar: UnsafeMutablePointer<AVCodecParameters>) {
        streamColor = ColorDescription(codecpar: codecpar)
        scansHDR10Plus = appliesOutputMetadata && codecpar.pointee.color_trc == AVCOL_TRC_SMPTE2084
        colorPrimaries = ColorAttachments.primaries(codecpar.pointee.color_primaries)
        colorTransfer = ColorAttachments.transfer(codecpar.pointee.color_trc)
        colorMatrix = ColorAttachments.matrix(codecpar.pointee.color_space)
    }

    func open(parameterSets: [[UInt8]], timeBase: AVRational, onFrame: @escaping DecodedFrameHandler) throws {
        self.onFrame = onFrame; self.timeBase = timeBase
        staticHDR10State.withLock { $0 = StaticHDR10State() }
        guard parameterSets.count >= 3 else { throw VideoDecoderError.noExtradata }

        var ptrs: [UnsafePointer<UInt8>] = [], sizes: [Int] = [], allocs: [UnsafeMutablePointer<UInt8>] = []
        defer { for a in allocs { a.deallocate() } }
        for ps in parameterSets {
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: ps.count)
            ps.withUnsafeBufferPointer { if let b = $0.baseAddress { p.initialize(from: b, count: ps.count) } }
            allocs.append(p); ptrs.append(UnsafePointer(p)); sizes.append(ps.count)
        }

        var fd: CMVideoFormatDescription?
        let fdStatus = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
            allocator: kCFAllocatorDefault, parameterSetCount: parameterSets.count, parameterSetPointers: ptrs,
            parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &fd)
        guard fdStatus == noErr, let formatDesc = fd else { throw VideoDecoderError.formatDescriptionFailed(status: fdStatus) }
        let dims = CMVideoFormatDescriptionGetDimensions(formatDesc)
        width = dims.width; height = dims.height
        colorPrimaries = kCVImageBufferColorPrimaries_ITU_R_2020
        colorTransfer = kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
        colorMatrix = kCVImageBufferYCbCrMatrix_ITU_R_2020

        let unmanaged = Unmanaged.passRetained(RefConBox(self))
        let createdStatus: OSStatus = sync {
            propagatesHDRDisplayMetadata = false
            decoderSpecification = [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true]
            pixelBufferAttributes = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                kCVPixelBufferIOSurfacePropertiesKey: NSDictionary(), kCVPixelBufferMetalCompatibilityKey: true,
            ]
            let created = makeSession(formatDescription: formatDesc, refCon: unmanaged)
            guard let s = created.session else { return created.status }
            formatDescription = formatDesc; session = s; beginSessionLocked(); refConBox = unmanaged
            return noErr
        }
        guard createdStatus == noErr else { unmanaged.release(); throw VideoDecoderError.sessionCreationFailed(status: createdStatus) }
        if logsOpen { EngineLog.emitLazy("[HardwareVideoDecoder] opened secondary HEVC \(width)x\(height) 10-bit from parameter sets", category: .swPlayback) }
    }

    private func makeSession(formatDescription: CMVideoFormatDescription, refCon: Unmanaged<RefConBox>) -> (session: VTDecompressionSession?, status: OSStatus) {
        var cb = VTDecompressionOutputCallbackRecord(decompressionOutputCallback: hwDecoderOutputCallback, decompressionOutputRefCon: refCon.toOpaque())
        var out: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: formatDescription, decoderSpecification: decoderSpecification,
            imageBufferAttributes: pixelBufferAttributes, outputCallback: &cb, decompressionSessionOut: &out)
        guard status == noErr, let created = out else { return (nil, status) }
        if propagatesHDRDisplayMetadata {
            VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_PropagatePerFrameHDRDisplayMetadata, value: kCFBooleanTrue)
        }
        return (created, noErr)
    }

    @discardableResult
    func rebuildSession() -> Bool {
        sync {
            guard let formatDescription, let refConBox else { return false }
            if let old = session { VTDecompressionSessionInvalidate(old); session = nil }
            epochState.withLock { $0 &+= 1 }
            let created = makeSession(formatDescription: formatDescription, refCon: refConBox)
            guard let fresh = created.session else {
                sessionLost = true
                EngineLog.emitLazy("[HardwareVideoDecoder] AE#739 session rebuild refused (status \(created.status))", category: .swPlayback)
                return false
            }
            session = fresh; beginSessionLocked(); sessionLost = false; awaitingKeyframe = true; droppedAwaitingKeyframe = 0
            annexBRestarts.withLock { $0 = true }
            skipState.withLock { $0.failures.noteRestart() }
            EngineLog.emitLazy("[HardwareVideoDecoder] AE#739 session rebuilt", category: .swPlayback)
            return true
        }
    }

    private func beginSessionLocked() { skipState.withLock { $0.callbackFailureSession &+= 1; $0.callbackFailures = 0 } }

    private func replaceSessionLocked(
        old: VTDecompressionSession, refCon: Unmanaged<RefConBox>, width newW: Int32, height newH: Int32,
        extensions: NSDictionary?, descriptionFailed: (OSStatus) -> Void, sessionRefused: (OSStatus) -> Void
    ) -> Bool {
        var fd: CMVideoFormatDescription?
        let fdStatus = CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: formatCodecType,
                                                      width: newW, height: newH, extensions: extensions, formatDescriptionOut: &fd)
        guard fdStatus == noErr, let formatDesc = fd else { descriptionFailed(fdStatus); return false }
        VTDecompressionSessionWaitForAsynchronousFrames(old)
        let created = makeSession(formatDescription: formatDesc, refCon: refCon)
        guard let fresh = created.session else { sessionRefused(created.status); return false }
        VTDecompressionSessionInvalidate(old)
        session = fresh; formatDescription = formatDesc; width = newW; height = newH; formatExtensions = extensions
        beginSessionLocked(); return true
    }

    private func adoptVP9FrameSize(_ size: (width: Int32, height: Int32), epoch: UInt64?) {
        sync {
            if let epoch, epoch != feedEpoch { return }
            guard size.width != width || size.height != height, let old = session, !sessionLost, let refConBox else { return }
            let oldW = width, oldH = height
            if replaceSessionLocked(
                old: old, refCon: refConBox, width: size.width, height: size.height, extensions: formatExtensions,
                descriptionFailed: { EngineLog.emitLazy("[HardwareVideoDecoder] VP9 resize to \(size.width)x\(size.height): format description failed (\($0))", category: .swPlayback) },
                sessionRefused: { EngineLog.emitLazy("[HardwareVideoDecoder] VP9 resize to \(size.width)x\(size.height): session refused (\($0)), keeping \(oldW)x\(oldH)", category: .swPlayback) }
            ) { EngineLog.emitLazy("[HardwareVideoDecoder] VP9 key frame resizes \(oldW)x\(oldH) -> \(size.width)x\(size.height), session rebuilt", category: .swPlayback) }
        }
    }

    // MARK: - Decode, Flush & Close

    func decode(packet: UnsafeMutablePointer<AVPacket>, epoch: UInt64? = nil) {
        guard annexB != nil else { return decodeSample(packet: packet, epoch: epoch) }
        guard let data = packet.pointee.data, packet.pointee.size > 0 else { return }
        // A packet from before a flush must not use up the restart that the flush asked for.
        guard let restarts = sync({ () -> Bool? in
            if let epoch, epoch != feedEpoch { return nil }
            return annexBRestarts.withLock { let restarts = $0; $0 = false; return restarts }
        }) else { return }
        if restarts { annexB?.restart() }
        let step = annexB?.take(UnsafeBufferPointer(start: data, count: Int(packet.pointee.size)), pts: packet.pointee.pts)
        if case .unsupported? = step {
            noteFailure(of: epoch) { $0.giveUp() }
            return
        }
        guard case .sample(let bytes, let format)? = step else {
            // Pictures held back for a key frame are not shown either.
            if annexB?.waitsForKeyFrame == true, !isSessionLost { noteFailure(of: epoch) }
            return
        }
        if let format {
            let adoption = adoptFormat(format, epoch: epoch)
            if adoption != .adopted { annexB?.formatWasRefused() }
            switch adoption {
            case .adopted: keepRefusal()
            case .stale: return
            // The rebuild is tried again at a key frame, and this is one that does not reach the check below.
            case .sessionLost: onKeyframeWhileLost?(); return
            case .refused: skipState.withLock { $0.failures.noteKeyFrame() }; noteFailure(of: epoch); return
            }
        }
        // Not those of a picture that was left out.
        if onA53Captions != nil {
            let found = A53SEIParser.triplets(in: data, size: Int(packet.pointee.size), codec: streamCodecID == AV_CODEC_ID_H264 ? .h264 : .hevc, framing: .annexB)
            for group in annexB?.captionOrder.take(found, pts: packet.pointee.pts) ?? [] { emitCaptions(group) }
        }
        // The packet may be kept for rewind, so its own bytes stay as they are.
        var converted = av_packet_clone(packet)
        defer { av_packet_free(&converted) }
        guard let converted, AnnexBSampleConverter.replacePayload(converted, with: bytes) else { return }
        decodeSample(packet: converted, epoch: epoch)
    }

    /// The captions of the last pictures. On the decode thread.
    func drainForEndOfStream() {
        for group in annexB?.captionOrder.drain() ?? [] { emitCaptions(group) }
    }
    private func emitCaptions(_ group: CaptionOrder.Group) {
        onA53Captions?(group.triplets, Double(group.pts) * Double(timeBase.num) / Double(timeBase.den))
    }

    /// For sets that name no colour, as the demuxer does when a stream opens. HDR that the host assumes is for 10 bits only.
    static func resolveUntaggedColor(_ codecpar: UnsafeMutablePointer<AVCodecParameters>, tenBit: Bool, assumedHDR: ColorDescription?) {
        let named = ColorDescription(codecpar: codecpar)
        guard !named.isNamed, let color = (tenBit ? assumedHDR : nil)
                ?? ColorDescription.standardDefinitionGuess(for: named, width: codecpar.pointee.width, height: codecpar.pointee.height) else { return }
        codecpar.pointee.color_primaries = color.primaries; codecpar.pointee.color_trc = color.transfer
        codecpar.pointee.color_space = color.matrix
        if named.range == AVCOL_RANGE_UNSPECIFIED { codecpar.pointee.color_range = color.range }
    }

    private func keepRefusal() { let refusal = annexB?.refusal; skipState.withLock { $0.annexBRefusal = refusal } }

    private enum FormatAdoption { case adopted, stale, sessionLost, refused }

    /// The stream goes on with other parameter sets, as at a cut to another encoder. The new picture can differ in all that
    /// `open` took from the old one: size, depth, colour and pixel aspect.
    private func adoptFormat(_ format: AnnexBFormat, epoch: UInt64?) -> FormatAdoption {
        guard let parameters = format.parameters else { return adoptPictureSets(record: format.record, epoch: epoch) }
        return parameters.withCodecpar { adoptFormat(record: format.record, codecpar: $0, epoch: epoch) }
    }
    /// H.264 only: the same pictures with other picture parameter sets, which can come at any picture. The session keeps
    /// its reference pictures. If it does not take them, the feed waits for a key frame and offers all of the sets again.
    private func adoptPictureSets(record: [UInt8], epoch: UInt64?) -> FormatAdoption {
        sync {
            if let epoch, epoch != feedEpoch { return .stale }
            guard !sessionLost else { return .sessionLost }
            guard let session else { return .stale }
            let extensions = NSMutableDictionary(dictionary: formatExtensions ?? [:])
            extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = ["avcC": Data(record)] as NSDictionary
            var description: CMVideoFormatDescription?
            guard CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: formatCodecType, width: width, height: height,
                                                 extensions: extensions, formatDescriptionOut: &description) == noErr, let description,
                  VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: description) else { return .refused }
            formatDescription = description; formatExtensions = extensions
            return .adopted
        }
    }
    private func adoptFormat(record: [UInt8], codecpar: UnsafeMutablePointer<AVCodecParameters>, epoch: UInt64?) -> FormatAdoption {
        let newW = codecpar.pointee.width, newH = codecpar.pointee.height
        let isHEVC = streamCodecID == AV_CODEC_ID_HEVC
        Self.resolveUntaggedColor(codecpar, tenBit: isHEVC && record.count > 17 && record[17] & 7 > 0, assumedHDR: assumedHDR)
        let config = isHEVC ? VideoToolboxVideoFormat.hevc(record: record, codecpar: codecpar) : VideoToolboxVideoFormat.h264(record: record, codecpar: codecpar)
        return sync {
            if let epoch, epoch != feedEpoch { return .stale }
            guard !sessionLost else { return .sessionLost }
            guard let old = session, let refConBox else { return .stale }
            let oldAttributes = pixelBufferAttributes
            pixelBufferAttributes = Self.outputAttributes(tenBit: config.bitDepth > 8)
            // The HDR10 values were the old picture's. The key frame that brought the sets may bring its own.
            guard replaceSessionLocked(
                old: old, refCon: refConBox, width: newW, height: newH, extensions: config.extensions,
                descriptionFailed: { EngineLog.emitLazy("[HardwareVideoDecoder] new \(config.codecName) parameter sets: format description failed (\($0))", category: .swPlayback) },
                sessionRefused: { EngineLog.emitLazy("[HardwareVideoDecoder] new \(config.codecName) parameter sets: session refused (\($0))", category: .swPlayback) }
            ) else { pixelBufferAttributes = oldAttributes; return .refused }
            // The old session has given its last frame, so no callback reads these now.
            adoptColor(codecpar); streamProfile = codecpar.pointee.profile; reportedPixelBufferType = 0
            pixelAspectRatio = Self.resolvePixelAspectRatio(
                bitstream: codecpar.pointee.sample_aspect_ratio, container: AVRational(num: 0, den: 1), width: newW, height: newH)
            describedHDR10 = .none
            staticHDR10State.withLock { $0 = StaticHDR10State(keyFramesLeft: scansHDR10Plus ? HDR10StaticMetadataSEI.keyFramesToScan : 0) }
            EngineLog.emitLazy("[HardwareVideoDecoder] new \(config.codecName) parameter sets, \(newW)x\(newH) \(config.bitDepth)-bit transfer=\(codecpar.pointee.color_trc.rawValue), session rebuilt", category: .swPlayback)
            return .adopted
        }
    }

    private func decodeSample(packet: UnsafeMutablePointer<AVPacket>, epoch: UInt64?) {
        let isKey = (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0
        if isKey, let data = packet.pointee.data, packet.pointee.size > 0 {
            if streamCodecID == AV_CODEC_ID_VP9,
               let size = VideoToolboxVideoFormat.vp9KeyFrameSize(UnsafeBufferPointer(start: data, count: Int(packet.pointee.size))) {
                adoptVP9FrameSize(size, epoch: epoch)
            }
            if let found = scanStaticHDR10(UnsafePointer(data), size: Int(packet.pointee.size)) { describeStaticHDR10(found, epoch: epoch) }
        }
        let (formatDesc, lostOnEntry) = sync { () -> (CMVideoFormatDescription?, Bool) in
            if let epoch, epoch != feedEpoch { return (nil, false) }
            guard session != nil, !sessionLost else { return (nil, sessionLost) }
            return (formatDescription, false)
        }
        guard let formatDesc else { if lostOnEntry, isKey { onKeyframeWhileLost?() }; return }
        guard let data = packet.pointee.data, packet.pointee.size > 0 else { return }
        let size = Int(packet.pointee.size)

        var bb: CMBlockBuffer?, blockStatus: OSStatus = noErr, copied: UnsafeMutableRawPointer?
        if useCustomBlockSource, let buf = packet.pointee.buf, let bs = CustomBlockSource(buf: buf, data: data) {
            (bb, blockStatus) = Self.makeBlockBuffer(wrapping: bs, size: size)
            #if DEBUG
            if let bb { onBlockBufferAllocatedForTesting?(bb) }
            #endif
        } else {
            copied = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 1)
            copied?.copyMemory(from: data, byteCount: size)
            blockStatus = CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault, memoryBlock: copied, blockLength: size, blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil, offsetToData: 0, dataLength: size, flags: 0, blockBufferOut: &bb)
        }
        guard blockStatus == kCMBlockBufferNoErr, let blockBuffer = bb else { copied?.deallocate(); return }

        let pts = SourceTimestampBounds.cmTime(ticks: packet.pointee.pts, timeBase: timeBase)
        let dts = SourceTimestampBounds.cmTime(ticks: packet.pointee.dts, timeBase: timeBase)
        let dur = packet.pointee.duration > 0 ? SourceTimestampBounds.cmTime(ticks: packet.pointee.duration, timeBase: timeBase) : .invalid
        var timing = CMSampleTimingInfo(duration: dur, presentationTimeStamp: pts, decodeTimeStamp: dts), sampleSize = size
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreate(
            allocator: kCFAllocatorDefault, dataBuffer: blockBuffer, dataReady: true, makeDataReadyCallback: nil, refcon: nil,
            formatDescription: formatDesc, sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize, sampleBufferOut: &sampleBuffer) == noErr,
            let sb = sampleBuffer else { return }

        let hdr10Plus = scansHDR10Plus ? HDR10PlusMetadataScan.coreMediaPayload(packet, codecID: streamCodecID, framing: hdr10PlusFraming) : nil
        if hdr10Plus != nil, !seenHDR10Plus { seenHDR10Plus = true; onFirstHDR10PlusDetected?() }
        if attachesAV1DolbyVisionRPU { rpuTable.store(temporalUnit: UnsafePointer(data), size: size, pts: pts) }

        if !isKey, let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true), CFArrayGetCount(arr) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DependsOnOthers).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }

        guard let (decodeStatus, lostNow, recovered) = sync({ () -> (OSStatus, Bool, Int?)? in
            if let epoch, epoch != feedEpoch { return nil }
            guard let session = self.session, !sessionLost else { return nil }
            var rec: Int?
            if awaitingKeyframe {
                guard isKey else { droppedAwaitingKeyframe += 1; return nil }
                awaitingKeyframe = false; rec = droppedAwaitingKeyframe
            }
            if isKey { skipState.withLock { $0.failures.noteKeyFrame() } }
            if let hdr10Plus {
                hdr10PlusState.withLock {
                    if $0.count >= Self.hdr10PlusPendingLimit { $0.removeAll() }
                    $0[HDR10PlusKey(pts)] = hdr10Plus
                }
            }
            var infoFlags = VTDecodeInfoFlags()
            let st = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sb, flags: [._EnableAsynchronousDecompression, ._EnableTemporalProcessing],
                                                       frameRefcon: nil, infoFlagsOut: &infoFlags)
            if st != noErr {
                if hdr10Plus != nil { hdr10PlusState.withLock { _ = $0.removeValue(forKey: HDR10PlusKey(pts)) } }
                if attachesAV1DolbyVisionRPU { rpuTable.discard(for: pts) }
            }
            let lost = st == kVTInvalidSessionErr && !sessionLost
            if lost { sessionLost = true }
            return (st, lost, rec)
        }) else { return }

        #if DEBUG
        onSubmittedToVideoToolboxForTesting?()
        #endif
        if let recovered { EngineLog.emitLazy("[HardwareVideoDecoder] AE#739 recovered at keyframe pts=\(packet.pointee.pts) after dropping \(recovered) packet(s)", category: .swPlayback) }
        if lostNow {
            EngineLog.emitLazy("[HardwareVideoDecoder] AE#739 session invalidated by the system (\(decodeStatus)) at pts=\(packet.pointee.pts); dropping video until it is rebuilt", category: .swPlayback)
            onSessionLost?()
        } else if decodeStatus != noErr {
            noteFailure()
            EngineLog.emitLazy("[HardwareVideoDecoder] decode error \(decodeStatus) at pts=\(packet.pointee.pts)", category: .swPlayback)
        }
    }

    func flush() { flush(bumpingEpoch: true) }
    func flushKeepingEpoch() { flush(bumpingEpoch: false) }

    private func flush(bumpingEpoch: Bool) {
        let session = sync { () -> VTDecompressionSession? in
            if bumpingEpoch { epochState.withLock { $0 &+= 1 } }
            annexBRestarts.withLock { $0 = true }
            skipState.withLock { $0.failures.noteRestart() }
            return self.session
        }
        guard let session else { return }
        VTDecompressionSessionWaitForAsynchronousFrames(session)
        VTDecompressionSessionFinishDelayedFrames(session)
        hdr10PlusState.withLock { $0.removeAll() }
        rpuTable.removeAll()
    }

    func close() {
        let retiredBox: Unmanaged<RefConBox>? = sync {
            if let s = session { VTDecompressionSessionWaitForAsynchronousFrames(s); VTDecompressionSessionInvalidate(s); session = nil }
            formatDescription = nil; describedHDR10 = .none
            let box = refConBox; refConBox = nil; return box
        }
        retiredBox?.release()
        let o = outputMetadataNormalizer.takeOutcomes()
        if o.total > 0 {
            EngineLog.emitLazy("[HardwareVideoDecoder] output metadata over \(o.total) frames: \(o.asDecoded) as decoded, \(o.inPlace) in place, \(o.copied) copied, \(o.copyFailed) copy failed", category: .swPlayback)
        }
        outputMetadataNormalizer.reset()
        staticHDR10State.withLock { $0 = StaticHDR10State() }
        onFrame = nil
    }

    deinit { close() }

    // MARK: - HDR10 Static Metadata, SAR & Callbacks

    private func resolveStaticHDR10(codecpar: UnsafeMutablePointer<AVCodecParameters>) {
        var values = HDR10StaticMetadataSEI.Values.none, keyFrames = 0
        if codecpar.pointee.color_trc == AVCOL_TRC_SMPTE2084 {
            let (declared, source) = HDR10StaticMetadataSEI.declared(by: codecpar)
            values = declared
            let scansInBand = codecpar.pointee.codec_id == AV_CODEC_ID_HEVC || codecpar.pointee.codec_id == AV_CODEC_ID_AV1
            keyFrames = values.isComplete || !scansInBand || !appliesOutputMetadata ? 0 : HDR10StaticMetadataSEI.keyFramesToScan
            if logsOpen {
                EngineLog.emitLazy("[HardwareVideoDecoder] HDR10 static metadata: \(source) \(Self.describe(values))"
                               + (keyFrames > 0 ? ", scanning the first \(keyFrames) key frames" : ""), category: .swPlayback)
            }
        }
        staticHDR10State.withLockUnchecked { $0 = StaticHDR10State(values: values, keyFramesLeft: keyFrames) }
    }

    static func extensions(_ base: NSDictionary?, carrying values: HDR10StaticMetadataSEI.Values) -> NSDictionary? {
        guard !values.isEmpty else { return base }
        let ext = NSMutableDictionary(dictionary: base ?? [:])
        if let md = values.masteringDisplay { ext[kCMFormatDescriptionExtension_MasteringDisplayColorVolume] = md as NSData }
        if let cll = values.contentLightLevel { ext[kCMFormatDescriptionExtension_ContentLightLevelInfo] = cll as NSData }
        return ext
    }

    @discardableResult
    private func scanStaticHDR10(_ data: UnsafePointer<UInt8>, size: Int) -> HDR10StaticMetadataSEI.Values? {
        guard staticHDR10State.withLock({ $0.keyFramesLeft > 0 }) else { return nil }
        let found = streamCodecID == AV_CODEC_ID_AV1
            ? HDR10StaticMetadataSEI.scanAV1(data, size: size)
            : HDR10StaticMetadataSEI.scan(data, size: size, codec: .hevc, framing: hdr10PlusFraming)
        let values: HDR10StaticMetadataSEI.Values? = staticHDR10State.withLock { s in
            s.values = s.values.filling(from: found)
            s.keyFramesLeft = s.values.isComplete ? 0 : max(s.keyFramesLeft - 1, 0)
            return s.keyFramesLeft == 0 ? s.values : nil
        }
        guard let values else { return nil }
        EngineLog.emitLazy("[HardwareVideoDecoder] HDR10 static metadata from the stream's key frames: \(Self.describe(values))", category: .swPlayback)
        return values
    }

    static func needsNewDescription(found: HDR10StaticMetadataSEI.Values, described: HDR10StaticMetadataSEI.Values) -> Bool {
        !found.isEmpty && found != described
    }

    private func describeStaticHDR10(_ values: HDR10StaticMetadataSEI.Values, epoch: UInt64?) {
        sync {
            if let epoch, epoch != feedEpoch { return }
            guard Self.needsNewDescription(found: values, described: describedHDR10), let old = session, !sessionLost, let refConBox else { return }
            guard replaceSessionLocked(
                old: old, refCon: refConBox, width: width, height: height, extensions: Self.extensions(formatExtensions, carrying: values),
                descriptionFailed: { EngineLog.emitLazy("[HardwareVideoDecoder] HDR10 values found in a key frame: format description failed (\($0)), frames keep the copy", category: .swPlayback) },
                sessionRefused: { EngineLog.emitLazy("[HardwareVideoDecoder] HDR10 values found in a key frame: session refused (\($0)), frames keep the copy", category: .swPlayback) }
            ) else { return }
            describedHDR10 = values
            EngineLog.emitLazy("[HardwareVideoDecoder] HDR10 values found in a key frame go into the format description, session rebuilt", category: .swPlayback)
        }
    }

    static func describe(_ values: HDR10StaticMetadataSEI.Values) -> String {
        "mastering " + (HDR10StaticMetadata.describe(masteringDisplayColorVolume: values.masteringDisplay) ?? "-")
            + ", MaxCLL/MaxFALL " + (HDR10StaticMetadata.describe(contentLightLevel: values.contentLightLevel) ?? "-")
    }

    static func resolvePixelAspectRatio(bitstream: AVRational, container: AVRational, width: Int32, height: Int32) -> AVRational? {
        PixelAspectPolicy.declaredPixelAspect(bitstream: bitstream, container: container, width: width, height: height)
    }

    fileprivate func handleDecodedFrame(imageBuffer: CVImageBuffer, pts: CMTime, infoFlags: VTDecodeInfoFlags) {
        let (threshold, handler) = skipState.withLock { s -> (CMTime?, DecodedFrameHandler?) in
            s.framesDecoded &+= 1; s.failures.noteDecoded(); return (s.skipUntilPTS, s.onFrame)
        }
        let hdr10Plus = scansHDR10Plus ? hdr10PlusState.withLock { $0.removeValue(forKey: HDR10PlusKey(pts)) } : nil
        let rpu = attachesAV1DolbyVisionRPU ? rpuTable.take(for: pts) : nil
        if let threshold {
            if CMTimeCompare(pts, threshold) < 0 { return }
            skipState.withLock { if let c = $0.skipUntilPTS, CMTimeCompare(c, threshold) == 0 { $0.skipUntilPTS = nil } }
        }
        var out = !appliesOutputMetadata ? imageBuffer : outputMetadataNormalizer.applyingOutputMetadata(
            to: imageBuffer, isModifiable: outputIsModifiable(infoFlags),
            colorPrimaries: colorPrimaries, transferFunction: colorTransfer, yCbCrMatrix: colorMatrix,
            pixelAspectRatio: pixelAspectRatio, hdr10: staticHDR10State.withLock { $0.values })
        if attachesAV1DolbyVisionRPU {
            out = AV1DolbyVisionRPUTable.attachingToOwnedOutput(
                AV1DolbyVisionRPU.attachEnabled ? rpu : nil, normalized: out, original: imageBuffer, copyOriginal: rpuFrameCopier.copy)
        }
        reportDecodedFormat(out)
        handler?(out, pts, hdr10Plus)
    }

    func handleCallbackFailure(status: OSStatus, pts: CMTime, infoFlags: VTDecodeInfoFlags) {
        noteFailure()
        let (count, session) = skipState.withLock { s -> (Int, UInt64) in
            s.callbackFailures += 1; return (s.callbackFailures, s.callbackFailureSession)
        }
        if count == 1 || count % Self.callbackFailureLogInterval == 0 {
            EngineLog.emitLazy("[HardwareVideoDecoder] decode callback error \(status) at pts=\(pts.isValid ? String(format: "%.3f", pts.seconds) : "invalid") (dropped=\(infoFlags.contains(.frameDropped)), \(count) this session)", category: .swPlayback)
        }
        if pts.isValid {
            hdr10PlusState.withLock { _ = $0.removeValue(forKey: HDR10PlusKey(pts)) }
            if attachesAV1DolbyVisionRPU { rpuTable.discard(for: pts) }
        }
        guard Self.isSessionFatal(status) else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in self?.markSessionLostFromCallback(session: session, status: status) }
    }

    static func isSessionFatal(_ status: OSStatus) -> Bool { status == kVTInvalidSessionErr || status == kVTVideoDecoderMalfunctionErr }

    func markSessionLostFromCallback(session failedSession: UInt64, status: OSStatus) {
        let lostNow: Bool = sync {
            let current = skipState.withLock { $0.callbackFailureSession == failedSession }
            var hasSession = session != nil
            #if DEBUG
            if pretendsToHaveSessionForTesting { hasSession = true }
            #endif
            guard current, hasSession, !sessionLost else { return false }
            sessionLost = true; return true
        }
        guard lostNow else { return }
        EngineLog.emitLazy("[HardwareVideoDecoder] AE#739 session failed in the decode callback (\(status)); dropping video until it is rebuilt", category: .swPlayback)
        onSessionLost?()
    }

    private func reportDecodedFormat(_ buffer: CVImageBuffer) {
        guard let onDecodedFormat else { return }
        let type = CVPixelBufferGetPixelFormatType(buffer)
        guard type != reportedPixelBufferType else { return }
        reportedPixelBufferType = type
        onDecodedFormat(DecodedVideoFormat(
            frame: VideoStreamFormat(pixelFormat: DecodedVideoFormat.libavPixelFormat(forPixelBufferType: type),
                                     declaredBitDepth: 0, color: streamColor, codecID: streamCodecID, profile: streamProfile),
            pixelBufferFormat: DecodedVideoFormat.fourCC(type)))
    }
}

private func hwDecoderOutputCallback(
    decompressionOutputRefCon: UnsafeMutableRawPointer?, sourceFrameRefCon: UnsafeMutableRawPointer?,
    status: OSStatus, infoFlags: VTDecodeInfoFlags, imageBuffer: CVImageBuffer?,
    presentationTimeStamp: CMTime, presentationDuration: CMTime
) {
    guard let refCon = decompressionOutputRefCon else { return }
    let box = Unmanaged<HardwareVideoDecoder.RefConBox>.fromOpaque(refCon).takeUnretainedValue()
    guard status == noErr, let imageBuffer else {
        box.decoder?.handleCallbackFailure(status: status, pts: presentationTimeStamp, infoFlags: infoFlags); return
    }
    box.decoder?.handleDecodedFrame(imageBuffer: imageBuffer, pts: presentationTimeStamp, infoFlags: infoFlags)
}

protocol VideoSessionRebuilding: AnyObject {
    var onSessionLost: (@Sendable () -> Void)? { get set }
    @discardableResult func rebuildSession() -> Bool
}

protocol VideoSessionKeyframeReporting: VideoSessionRebuilding {
    var onKeyframeWhileLost: (@Sendable () -> Void)? { get set }
}

extension HardwareVideoDecoder: VideoSessionKeyframeReporting {}
