import Darwin
import Foundation
import os
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

/// Long-lived fragmented-MP4 muxer for one playback session using a single `AVFormatContext` with
/// `+empty_moov+default_base_moof+frag_custom+delay_moov+frag_discont`.
/// `FragmentSplitter` routes `ftyp`+`moov` to `onInitCaptured` and fragment boxes (`moof`+`mdat`) to
/// a coalesced staging file writer whose growth notifications fire once per fragment flush.
final class MP4SegmentMuxer {

    // MARK: - Types

    struct ColorOverride {
        let primaries: AVColorPrimaries; let trc: AVColorTransferCharacteristic
        let space: AVColorSpace; let range: AVColorRange
    }

    enum DoviConfigPolicy: Sendable, Equatable { case keep, strip, rewriteToProfile81, rewriteToProfile5 }

    struct VideoConfig {
        let codecpar: UnsafePointer<AVCodecParameters>; let timeBase: AVRational; let codecTagOverride: String?
        let doviConfig: DoviConfigPolicy; let colorOverride: ColorOverride?; let extradataOverride: [UInt8]?
        let convertsAnnexBSamples: Bool; let nalFramingLatch: NALFramingLatch?
        let stereo: StereoVideoSignal?; let clearsUHDPaddingCrop: Bool

        init(codecpar: UnsafePointer<AVCodecParameters>, timeBase: AVRational, codecTagOverride: String?,
             doviConfig: DoviConfigPolicy = .keep, colorOverride: ColorOverride? = nil,
             extradataOverride: [UInt8]? = nil, convertsAnnexBSamples: Bool = false,
             nalFramingLatch: NALFramingLatch? = nil, stereo: StereoVideoSignal? = nil,
             clearsUHDPaddingCrop: Bool = VideoConfig.clearsUHDPaddingCropByDefault) {
            self.codecpar = codecpar; self.timeBase = timeBase; self.codecTagOverride = codecTagOverride
            self.doviConfig = doviConfig; self.colorOverride = colorOverride; self.extradataOverride = extradataOverride
            self.convertsAnnexBSamples = convertsAnnexBSamples; self.nalFramingLatch = nalFramingLatch
            self.stereo = stereo; self.clearsUHDPaddingCrop = clearsUHDPaddingCrop
        }
        #if os(tvOS)
        static let clearsUHDPaddingCropByDefault =
            HEVCConformanceCrop.modelNeedsCropFreeSPS(HEVCConformanceCrop.hardwareModel())
        #else
        static let clearsUHDPaddingCropByDefault = false
        #endif
    }

    struct AudioConfig {
        let codecpar: UnsafePointer<AVCodecParameters>; let timeBase: AVRational
        let soundSampleEntryOverride: Data?; let language: String?; let statesAACPriming: Bool

        init(codecpar: UnsafePointer<AVCodecParameters>, timeBase: AVRational, soundSampleEntryOverride: Data? = nil,
             language: String? = nil, statesAACPriming: Bool = false) {
            self.codecpar = codecpar; self.timeBase = timeBase
            self.soundSampleEntryOverride = soundSampleEntryOverride
            self.language = language; self.statesAACPriming = statesAACPriming
        }
    }

    static func installingSoundSampleEntry(_ entry: Data?, in initBytes: Data) -> Data {
        guard let entry else { return initBytes }
        if let replaced = APACSampleEntry.replacingSoundSampleEntry(in: initBytes, with: entry) { return replaced }
        EngineLog.emitLazy("[MP4SegmentMuxer] ERROR: audio sample entry override could not be installed (no sound track in the \(initBytes.count) B init); AVPlayer will read the stand-in", category: .session)
        return initBytes
    }

    enum CutOutcome: Equatable { case completed(path: URL, bytesWritten: Int), deferredAwaitingAudioSampleEntry, failed }

    enum MuxerError: Error, CustomStringConvertible, LocalizedError {
        case allocFailed(code: Int32), streamCreationFailed, copyParametersFailed(code: Int32)
        case avioAllocFailed, writeHeaderFailed(code: Int32), openStagingFileFailed(errno: Int32)
        var description: String {
            switch self {
            case .allocFailed(let c): return "MP4SegmentMuxer: avformat_alloc_output_context2 failed (\(c))"
            case .streamCreationFailed: return "MP4SegmentMuxer: avformat_new_stream failed"
            case .copyParametersFailed(let c): return "MP4SegmentMuxer: avcodec_parameters_copy failed (\(c))"
            case .avioAllocFailed: return "MP4SegmentMuxer: avio_alloc_context failed"
            case .writeHeaderFailed(let c): return "MP4SegmentMuxer: avformat_write_header failed (\(c))"
            case .openStagingFileFailed(let e): return "MP4SegmentMuxer: open() staging file failed errno=\(e)"
            }
        }
        var errorDescription: String? { description }
    }

    struct WrittenTimestamps {
        let pts: Int64; let dts: Int64
        static let none = WrittenTimestamps(pts: Int64.min, dts: Int64.min)
    }

    // MARK: - State

    private(set) var currentSegmentIndex: Int
    private let sessionDir: URL
    private var currentStagingPath: URL
    var stagingURL: URL { currentStagingPath }
    private var fd: Int32 = -1
    private let memory: SegmentMemoryStore?
    private var hasStaging: Bool { fd >= 0 || byteCounter.buffer != nil }
    private let bypassesFileCache: Bool
    private(set) var uncachedStagingFiles = 0
    private var formatContext: UnsafeMutablePointer<AVFormatContext>?
    private var pb: UnsafeMutablePointer<AVIOContext>?
    private var headerWritten = false, moovFlushed = false, audioPacketWritten = false
    private var timestampSanitizer = OutputTimestampSanitizer()
    private let audioNeedsParsedPacketForMoov: Bool, isHEVCVideo: Bool
    private let convertsAnnexBVideoSamples: Bool, removesUHDPaddingCrop: Bool
    private let videoNALLengthPrefixSize: Int?
    private var shortHEVCHeadersRemoved = 0
    static let nalChainSanitizerDisabled = ProcessInfo.processInfo.environment["AETHER_DISABLE_NAL_SANITIZER"] != nil
    private(set) var truncatedVideoSamples = 0
    private let videoNALFraming: NALFramingLatch

    /// Shared inspection descriptor so `HLSSegmentProducer` can run a single `PacketNALPass` and
    /// hand the summary to `writePacket(_:nalSummary:)` without re-walking the packet.
    var videoNALInspectionSpec: (lengthPrefixSize: Int, isHEVC: Bool, framingConfirmed: Bool)? {
        guard !convertsAnnexBVideoSamples, let width = videoNALLengthPrefixSize else { return nil }
        return (width, isHEVCVideo, videoNALFraming.isConfirmed)
    }

    static func audioNeedsParsedPacketForMoov(_ codecID: AVCodecID) -> Bool {
        codecID == AV_CODEC_ID_AC3 || codecID == AV_CODEC_ID_EAC3 || codecID == AV_CODEC_ID_TRUEHD
    }

    private(set) var isWedged = false
    private(set) var muxerVideoTimeBase = AVRational(num: 1, den: 1)
    private(set) var muxerAudioTimeBase = AVRational(num: 1, den: 1)
    private let haveAudio: Bool; private let audioDelaySeconds: Double
    private var audioDelayTicks: Int64 = 0, maxBufferedFragmentTicks: Int64 = 0
    private var fragmentWindowFirstVideoDts: Int64 = Int64.min
    private var segmentSoundFirstPts: Int64 = Int64.min, segmentSoundLastPts: Int64 = Int64.min

    func takeSegmentSoundSpan() -> (first: Int64, last: Int64)? {
        defer { segmentSoundFirstPts = Int64.min; segmentSoundLastPts = Int64.min }
        return segmentSoundFirstPts != Int64.min ? (segmentSoundFirstPts, segmentSoundLastPts) : nil
    }

    private(set) var writtenVideoEndPts: Int64 = Int64.min
    private(set) var writtenAudioEndPts: Int64 = Int64.min
    private(set) var recentVideoGaps: [(start: Int64, end: Int64)] = []
    static let videoGapSeconds = 0.25, recentVideoGapLimit = 32
    private(set) var segmentVideoStartPts: Int64 = Int64.min
    private var segmentAudioStartPts: Int64 = Int64.min, lastVideoDts: Int64 = Int64.min
    private(set) var lastCutAudioLeadInSeconds: Double = 0
    private(set) var writtenVideoEndDts: Int64 = Int64.min
    private var lastVideoHoldDeclared = false
    var nextVideoSampleDeclaresHold = false
    private(set) var writtenVideoLatestStartPts: Int64 = Int64.min
    let videoOutputStreamIndex: Int32 = 0, audioOutputStreamIndex: Int32 = 1
    private let splitter: FragmentSplitter
    private let byteCounter: ByteCounter

    static func audioLeadInSeconds(
        videoStartPts: Int64, videoTimeBase: AVRational, audioStartPts: Int64, audioTimeBase: AVRational
    ) -> Double {
        guard videoStartPts != Int64.min, audioStartPts != Int64.min,
              videoTimeBase.den > 0, audioTimeBase.den > 0 else { return 0 }
        let leadIn = Double(audioStartPts) * av_q2d(audioTimeBase)
            - Double(videoStartPts) * av_q2d(videoTimeBase)
        return leadIn.isFinite ? max(0, leadIn) : 0
    }

    private func noteSegmentAudioLeadInAndReset() {
        lastCutAudioLeadInSeconds = Self.audioLeadInSeconds(
            videoStartPts: segmentVideoStartPts, videoTimeBase: muxerVideoTimeBase,
            audioStartPts: segmentAudioStartPts, audioTimeBase: muxerAudioTimeBase
        )
        segmentAudioStartPts = Int64.min
    }

    private func noteVideoGap(pts: Int64, dts: Int64, declared: Bool) {
        defer { lastVideoDts = dts; lastVideoHoldDeclared = declared }
        guard !lastVideoHoldDeclared,
              let gap = Self.videoGap(previousDts: lastVideoDts, dts: dts, timeBase: muxerVideoTimeBase)
        else { return }
        let reorder = pts != Int64.min ? pts &- dts : 0
        recentVideoGaps.append((gap.start &+ reorder, gap.end &+ reorder))
        if recentVideoGaps.count > Self.recentVideoGapLimit { recentVideoGaps.removeFirst() }
    }

    static func videoGap(previousDts: Int64, dts: Int64, timeBase: AVRational) -> (start: Int64, end: Int64)? {
        guard previousDts != Int64.min, dts != Int64.min, timeBase.num > 0, timeBase.den > 0,
              Double(dts &- previousDts) * av_q2d(timeBase) > videoGapSeconds else { return nil }
        return (previousDts, dts)
    }

    // MARK: - Init

    init(initialSegmentIndex: Int, sessionDir: URL, video: VideoConfig, audio: AudioConfig?,
         maxBufferedFragmentSeconds: Double = 8.0, audioMoovPrimeFrame: [UInt8]? = nil,
         audioDelaySeconds: Double = 0, onStorageExhausted: (@Sendable () -> Void)? = nil,
         admitStagingBytes: (@Sendable (URL, Int) -> SegmentWriteAdmission)? = nil,
         discardStaging: (@Sendable (URL) -> Void)? = nil,
         onStagingBytesWritten: (@Sendable () -> Void)? = nil,
         onFileBytesWritten: (@Sendable (Int) -> Void)? = nil, memory: SegmentMemoryStore? = nil,
         isOneShot: Bool = false, bypassesFileCache: Bool = SegmentFileCaching.isActive,
         onInitCaptured: @escaping (Data) -> Void) throws {
        // A one-shot file is read back at once and deleted.
        self.bypassesFileCache = bypassesFileCache && !isOneShot
        self.currentSegmentIndex = initialSegmentIndex; self.sessionDir = sessionDir; self.memory = memory
        self.haveAudio = audio != nil; self.audioDelaySeconds = audioDelaySeconds
        self.audioNeedsParsedPacketForMoov = audio.map { Self.audioNeedsParsedPacketForMoov($0.codecpar.pointee.codec_id) } ?? false
        self.videoNALFraming = video.nalFramingLatch ?? NALFramingLatch()
        self.convertsAnnexBVideoSamples = video.convertsAnnexBSamples
        self.isHEVCVideo = video.codecpar.pointee.codec_id == AV_CODEC_ID_HEVC
        removesUHDPaddingCrop = Self.cropFreeConfiguration(for: video) != nil
        if removesUHDPaddingCrop {
            EngineLog.emitLazy("[MP4SegmentMuxer] 3840x2176 HEVC cropped to 2160: conformance window cleared in init and in-band SPS, clap crops to 2160",
                           category: .session, level: isOneShot ? .verbose : .info)
        } else if Self.dropsSourceCleanAperture(for: video) {
            EngineLog.emitLazy("[MP4SegmentMuxer] HDR source crop left out of init segment (AVFoundation squeezes PQ/DV into clap)",
                           category: .session, level: isOneShot ? .verbose : .info)
        }
        if let override = video.extradataOverride {
            self.videoNALLengthPrefixSize = override.withUnsafeBufferPointer {
                NALUnitChain.lengthPrefixSize(codecID: video.codecpar.pointee.codec_id, extradata: $0.baseAddress, extradataSize: $0.count)
            }
        } else {
            self.videoNALLengthPrefixSize = NALUnitChain.lengthPrefixSize(
                codecID: video.codecpar.pointee.codec_id, extradata: UnsafePointer(video.codecpar.pointee.extradata),
                extradataSize: Int(video.codecpar.pointee.extradata_size))
        }

        let firstPath = Self.stagingPath(forSegmentIndex: initialSegmentIndex, in: sessionDir)
        self.currentStagingPath = firstPath
        let firstFd: Int32, firstBuffer: SegmentBuffer?
        do { (firstFd, firstBuffer) = try Self.openStaging(firstPath, memory: memory) } catch {
            if Self.isOutOfSpace(error) { onStorageExhausted?() }
            throw error
        }
        if SegmentFileCaching.bypass(firstFd, when: self.bypassesFileCache) { uncachedStagingFiles += 1 }
        self.fd = firstFd

        let counter = ByteCounter()
        counter.fd = firstFd; counter.buffer = firstBuffer; counter.currentPath = firstPath; counter.ownedPaths.insert(firstPath)
        counter.admitStagingBytes = admitStagingBytes; counter.discardStaging = discardStaging
        counter.onStorageExhausted = onStorageExhausted; counter.onBytesWritten = onStagingBytesWritten
        counter.onFileBytesWritten = onFileBytesWritten
        self.byteCounter = counter

        let sampleEntryOverride = audio?.soundSampleEntryOverride
        let stereo = video.stereo
        let marksAACUnprimed = sampleEntryOverride == nil && (audio.map { $0.statesAACPriming && $0.codecpar.pointee.codec_id == AV_CODEC_ID_AAC } ?? false)
        self.splitter = FragmentSplitter(
            onHeaderComplete: { initBytes in
                var initBytes = Self.installingSoundSampleEntry(sampleEntryOverride, in: initBytes)
                if marksAACUnprimed {
                    if let edited = AACPrimingEditList.installing(in: initBytes) { initBytes = edited }
                    else { EngineLog.emitLazy("[MP4SegmentMuxer] Sodalite#267: AAC edit list not installed (\(initBytes.count) B init)", category: .session) }
                }
                if case .framePacked(let packing)? = stereo {
                    if let packed = StereoVideoSignal.installingViewPacking(packing, in: initBytes) { initBytes = packed }
                    else { EngineLog.emitLazy("[MP4SegmentMuxer] ERROR: no video sample entry in \(initBytes.count) B init for frame packing; plays 2D", category: .session) }
                }
                let clean = HLSVideoEngine.stripEmptyVideoSampleDependencyBox(fromInit: [UInt8](initBytes)).map { Data($0) } ?? initBytes
                onInitCaptured(clean)
            },
            onFragmentBytes: { ptr, count in counter.appendFragmentBytes(ptr, count: count) })

        var ctxOut: UnsafeMutablePointer<AVFormatContext>?
        let allocRet = avformat_alloc_output_context2(&ctxOut, nil, "mp4", "segment.m4s")
        guard allocRet == 0, let ctx = ctxOut else {
            closeStaging(); removeStaging(firstPath)
            throw MuxerError.allocFailed(code: allocRet)
        }
        self.formatContext = ctx
        guard let pb = Self.allocAVIOContext(muxer: self) else {
            avformat_free_context(ctx); self.formatContext = nil
            closeStaging(); removeStaging(firstPath)
            throw MuxerError.avioAllocFailed
        }
        self.pb = pb; ctx.pointee.pb = pb
        do { try Self.configureStreamsAndWriteHeader(ctx: ctx, video: video, audio: audio) } catch { cleanup(); throw error }
        self.headerWritten = true

        muxerVideoTimeBase = ctx.pointee.streams.advanced(by: 0).pointee!.pointee.time_base
        if haveAudio {
            muxerAudioTimeBase = ctx.pointee.streams.advanced(by: 1).pointee!.pointee.time_base
            audioDelayTicks = Self.audioDelayTicks(seconds: audioDelaySeconds, audioTimeBase: muxerAudioTimeBase)
            if audioDelayTicks != 0 {
                EngineLog.emitLazy("[MP4SegmentMuxer] AE#464 cutting seg\(initialSegmentIndex)+ with audio delay "
                    + String(format: "%+.0f ms", audioDelaySeconds * 1000)
                    + " (\(audioDelayTicks) ticks @ \(muxerAudioTimeBase.den)/\(muxerAudioTimeBase.num))", category: .session)
            }
        }
        maxBufferedFragmentTicks = Self.bufferedFragmentTicks(seconds: maxBufferedFragmentSeconds, timeBase: muxerVideoTimeBase)
        if let prime = audioMoovPrimeFrame, audio != nil, audioNeedsParsedPacketForMoov { primeMoovWithAudioFrame(prime) }
    }

    // MARK: - Pure timing & diagnostics

    static func audioDelayTicks(seconds: Double, audioTimeBase: AVRational) -> Int64 {
        guard seconds != 0, seconds.isFinite, audioTimeBase.num > 0, audioTimeBase.den > 0 else { return 0 }
        let ticks = seconds * Double(audioTimeBase.den) / Double(audioTimeBase.num)
        guard ticks.isFinite, abs(ticks) < Double(Int64.max) else { return 0 }
        return Int64(ticks.rounded())
    }

    static func bufferedFragmentTicks(seconds: Double, timeBase: AVRational) -> Int64 {
        guard seconds > 0, timeBase.num > 0, timeBase.den > 0 else { return 0 }
        return Int64(seconds * Double(timeBase.den) / Double(timeBase.num))
    }

    static func bufferedTicksExceedsBound(firstDts: Int64, currentDts: Int64, boundTicks: Int64) -> Bool {
        guard boundTicks > 0, firstDts != Int64.min, currentDts >= firstDts else { return false }
        let (span, overflow) = currentDts.subtractingReportingOverflow(firstDts)
        return overflow || span >= boundTicks
    }

    var lifetimeFragmentBytesEmitted: Int { byteCounter.lifetimeFragmentBytes }
    var fragmentCutCount: Int { byteCounter.fragmentCuts }
    var stagedSegmentByteCount: Int { byteCounter.stagedByteCount }
    var ownedStagingPathCount: Int { byteCounter.ownedPaths.count }

    // MARK: - Eager header probe & stream setup

    static func probeWriteHeader(video: VideoConfig, audio: AudioConfig?) -> Int32 {
        var ctxOut: UnsafeMutablePointer<AVFormatContext>?
        let allocRet = avformat_alloc_output_context2(&ctxOut, nil, "mp4", "probe.m4s")
        guard allocRet == 0, let ctx = ctxOut else { return allocRet }
        defer { avformat_free_context(ctx) }

        var pb: UnsafeMutablePointer<AVIOContext>?
        let avioRet = avio_open_dyn_buf(&pb)
        guard avioRet >= 0, let pbCtx = pb else { return avioRet }
        ctx.pointee.pb = pbCtx
        defer {
            var bufPtr: UnsafeMutablePointer<UInt8>?
            _ = avio_close_dyn_buf(pbCtx, &bufPtr)
            if bufPtr != nil { av_free(bufPtr) }
        }

        do {
            try Self.configureStreamsAndWriteHeader(ctx: ctx, video: video, audio: audio)
            return 0
        } catch MuxerError.copyParametersFailed(let code) { return code }
        catch MuxerError.writeHeaderFailed(let code) { return code }
        catch { return -1 }
    }

    private static func configureStreamsAndWriteHeader(
        ctx: UnsafeMutablePointer<AVFormatContext>, video: VideoConfig, audio: AudioConfig?
    ) throws {
        ctx.pointee.strict_std_compliance = -2

        guard let videoStream = avformat_new_stream(ctx, nil) else { throw MuxerError.streamCreationFailed }
        let vCopy = avcodec_parameters_copy(videoStream.pointee.codecpar, video.codecpar)
        guard vCopy >= 0 else { throw MuxerError.copyParametersFailed(code: vCopy) }
        videoStream.pointee.time_base = video.timeBase
        let vPar = videoStream.pointee.codecpar!
        if let override = video.codecTagOverride, let tag = Self.mkTag(fromFourCC: override) {
            vPar.pointee.codec_tag = tag
        }
        switch video.doviConfig {
        case .keep: break
        case .strip: Self.stripDolbyVisionSideData(vPar)
        case .rewriteToProfile81: Self.rewriteDoviConfig(vPar, profile: 8, blCompatibilityID: 1)
        case .rewriteToProfile5: Self.rewriteDoviConfig(vPar, profile: 5, blCompatibilityID: 0)
        }
        if let co = video.colorOverride {
            vPar.pointee.color_primaries = co.primaries; vPar.pointee.color_trc = co.trc
            vPar.pointee.color_space = co.space; vPar.pointee.color_range = co.range
        }
        if let extradata = video.extradataOverride { Self.replaceExtradata(vPar, with: extradata) }
        if let cropFree = Self.cropFreeConfiguration(for: video) {
            Self.replaceExtradata(vPar, with: cropFree)
            vPar.pointee.height = 2160 + Int32(HEVCConformanceCrop.paddingLines)
            Self.setTVOSPaddingClap(vPar, lines: HEVCConformanceCrop.paddingLines)
        } else if Self.dropsSourceCleanAperture(for: video) {
            av_packet_side_data_remove(vPar.pointee.coded_side_data, &vPar.pointee.nb_coded_side_data, AV_PKT_DATA_FRAME_CROPPING)
        }
        if video.stereo == .multiview {
            videoStream.pointee.disposition |= AV_DISPOSITION_MULTILAYER
        } else if vPar.pointee.nb_coded_side_data > 0, vPar.pointee.coded_side_data != nil {
            av_packet_side_data_remove(vPar.pointee.coded_side_data, &vPar.pointee.nb_coded_side_data, AV_PKT_DATA_STEREO3D)
        }
        if let audio {
            guard let audioStream = avformat_new_stream(ctx, nil) else { throw MuxerError.streamCreationFailed }
            let aCopy = avcodec_parameters_copy(audioStream.pointee.codecpar, audio.codecpar)
            guard aCopy >= 0 else { throw MuxerError.copyParametersFailed(code: aCopy) }
            audioStream.pointee.time_base = audio.timeBase
            if let language = audio.language { av_dict_set(&audioStream.pointee.metadata, "language", language, 0) }
            Self.dropForeignAudioCodecTag(ctx: ctx, codecpar: audioStream.pointee.codecpar)
            if let streamInfo = Self.sanitizedFLACExtradata(UnsafePointer(audioStream.pointee.codecpar)) {
                Self.replaceExtradata(audioStream.pointee.codecpar, with: streamInfo)
            }
        }
        var opts: OpaquePointer?; defer { av_dict_free(&opts) }
        av_dict_set(&opts, "movflags", "+empty_moov+default_base_moof+frag_custom+delay_moov+frag_discont", 0)
        av_dict_set(&opts, "use_editlist", "0", 0); av_dict_set(&opts, "avoid_negative_ts", "disabled", 0)
        let ret = avformat_write_header(ctx, &opts)
        guard ret >= 0 else { throw MuxerError.writeHeaderFailed(code: ret) }
    }

    // MARK: - Packet write & fragment flushing

    @discardableResult
    func writePacket(
        _ packet: UnsafeMutablePointer<AVPacket>,
        nalSummary precomputedNAL: PacketNALPass.Summary? = nil
    ) -> (rc: Int32, written: WrittenTimestamps) {
        var declaresHold = false
        if packet.pointee.stream_index == videoOutputStreamIndex {
            declaresHold = nextVideoSampleDeclaresHold
            nextVideoSampleDeclaresHold = false
        }
        guard let ctx = formatContext else { return (-1, .none) }

        if audioDelayTicks != 0, packet.pointee.stream_index == audioOutputStreamIndex {
            if packet.pointee.pts != Int64.min { packet.pointee.pts &+= audioDelayTicks }
            if packet.pointee.dts != Int64.min { packet.pointee.dts &+= audioDelayTicks }
        }

        guard let clean = timestampSanitizer.sanitize(
            streamIndex: packet.pointee.stream_index, pts: packet.pointee.pts, dts: packet.pointee.dts
        ) else {
            av_packet_unref(packet)
            return (0, .none)
        }
        packet.pointee.pts = clean.pts
        packet.pointee.dts = clean.dts

        let streamIndex = packet.pointee.stream_index
        if streamIndex == videoOutputStreamIndex {
            if let dropRC = prepareVideoPacket(packet, precomputedNAL: precomputedNAL) {
                return (dropRC, .none)
            }
        }

        let writtenDuration = max(packet.pointee.duration, 0)
        let rc = av_interleaved_write_frame(ctx, packet)

        if rc >= 0, clean.pts != Int64.min {
            if streamIndex == videoOutputStreamIndex {
                noteVideoGap(pts: clean.pts, dts: clean.dts, declared: declaresHold)
                let (end, overflow) = clean.dts.addingReportingOverflow(writtenDuration)
                writtenVideoEndDts = clean.dts == Int64.min || overflow ? Int64.min : end
                writtenVideoLatestStartPts = max(writtenVideoLatestStartPts, clean.pts)
                writtenVideoEndPts = max(writtenVideoEndPts, clean.pts &+ writtenDuration)
                segmentVideoStartPts = segmentVideoStartPts == Int64.min ? clean.pts : min(segmentVideoStartPts, clean.pts)
            } else if streamIndex == audioOutputStreamIndex {
                writtenAudioEndPts = max(writtenAudioEndPts, clean.pts &- audioDelayTicks &+ writtenDuration)
            }
        }

        if streamIndex == audioOutputStreamIndex {
            audioPacketWritten = true
            if rc >= 0, clean.pts != Int64.min {
                if segmentSoundFirstPts == Int64.min { segmentSoundFirstPts = clean.pts }
                segmentAudioStartPts = segmentAudioStartPts == Int64.min ? clean.pts : min(segmentAudioStartPts, clean.pts)
                segmentSoundLastPts = clean.pts
            }
            if audioNeedsParsedPacketForMoov, !moovFlushed, fragmentWindowFirstVideoDts != Int64.min {
                flushPendingFragment()
            }
        }

        if byteCounter.hasPendingNotify {
            byteCounter.flushStagingToDisk(notify: true)
        }
        return (rc, WrittenTimestamps(pts: clean.pts, dts: clean.dts))
    }

    /// Single-pass NAL preparation: Annex-B conversion, UHD padding crop removal, #64 interim flush,
    /// AE#561 truncation guard, and #960 short HEVC header removal. Returns a non-nil `rc` if the
    /// packet was dropped or errored before muxing.
    private func prepareVideoPacket(
        _ packet: UnsafeMutablePointer<AVPacket>,
        precomputedNAL: PacketNALPass.Summary?
    ) -> Int32? {
        var convertedFromAnnexB = false
        var summary = precomputedNAL
        if convertsAnnexBVideoSamples {
            convertedFromAnnexB = AnnexBSampleConverter.convertToLengthPrefixed(
                packet, removeUHDPaddingCrop: removesUHDPaddingCrop
            )
            if convertedFromAnnexB { summary = nil }
        }

        if !convertedFromAnnexB, removesUHDPaddingCrop,
           let width = videoNALLengthPrefixSize, let data = packet.pointee.data, packet.pointee.size > 0 {
            let bytes = UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size))
            let confirmed = videoNALFraming.isConfirmed
            let inspected = summary ?? PacketNALPass.inspectLengthPrefixed(
                bytes, lengthPrefixSize: width, isHEVC: isHEVCVideo, framingConfirmed: confirmed
            )
            summary = inspected
            if (inspected.hasSPS || !confirmed),
               let cropFree = HEVCConformanceCrop.removingUHDPaddingCrop(fromLengthPrefixed: bytes, prefixSize: width) {
                _ = AnnexBSampleConverter.replacePayload(packet, with: cropFree)
                summary = nil
            }
        }

        if packet.pointee.dts != Int64.min {
            let dts = packet.pointee.dts
            if fragmentWindowFirstVideoDts == Int64.min {
                fragmentWindowFirstVideoDts = dts
            } else if Self.bufferedTicksExceedsBound(
                firstDts: fragmentWindowFirstVideoDts, currentDts: dts, boundTicks: maxBufferedFragmentTicks
            ) {
                flushPendingFragment()
                fragmentWindowFirstVideoDts = dts
            }
        }

        guard !Self.nalChainSanitizerDisabled,
              let width = videoNALLengthPrefixSize,
              let data = packet.pointee.data, packet.pointee.size > 0 else { return nil }

        let bytes = UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size))
        let confirmed = videoNALFraming.isConfirmed
        var inspected = summary ?? PacketNALPass.inspectLengthPrefixed(
            bytes, lengthPrefixSize: width, isHEVC: isHEVCVideo, framingConfirmed: confirmed
        )
        if inspected.truncatedAt == nil, !confirmed, NALUnitChain.walksExactly(bytes, lengthPrefixSize: width) {
            videoNALFraming.confirm()
        }
        if let complete = inspected.truncatedAt {
            truncatedVideoSamples += 1
            if truncatedVideoSamples <= 5 || truncatedVideoSamples % 100 == 0 {
                EngineLog.emitLazy("[MP4SegmentMuxer] #561 video sample at dts=\(packet.pointee.dts) incomplete NAL chain: \(packet.pointee.size) B, \(complete) complete (#\(truncatedVideoSamples))", category: .session)
            }
            if complete == 0 { av_packet_unref(packet); return 0 }
            av_shrink_packet(packet, Int32(complete))
            if isHEVCVideo, let shrunkData = packet.pointee.data {
                inspected = PacketNALPass.inspectLengthPrefixed(
                    UnsafeRawBufferPointer(start: shrunkData, count: complete),
                    lengthPrefixSize: width, isHEVC: true, framingConfirmed: convertsAnnexBVideoSamples || videoNALFraming.isConfirmed)
            }
        }
        if isHEVCVideo {
            let ranges = (!confirmed && (convertsAnnexBVideoSamples || videoNALFraming.isConfirmed))
                ? (packet.pointee.data.flatMap { packet.pointee.size > 0 ? PacketNALPass.inspectLengthPrefixed(
                    UnsafeRawBufferPointer(start: $0, count: Int(packet.pointee.size)),
                    lengthPrefixSize: width, isHEVC: true, framingConfirmed: true).shortHEVCHeaderRanges : nil } ?? [])
                : inspected.shortHEVCHeaderRanges
            if !ranges.isEmpty {
                let result = av_packet_make_writable(packet)
                guard result >= 0, let writable = packet.pointee.data else { return result }
                let count = Int(packet.pointee.size)
                var readPos = 0, writePos = 0
                for range in ranges {
                    let kept = range.lowerBound - readPos
                    if kept > 0 { memmove(writable + writePos, writable + readPos, kept); writePos += kept }
                    readPos = range.upperBound
                }
                if readPos < count { memmove(writable + writePos, writable + readPos, count - readPos); writePos += count - readPos }
                shortHEVCHeadersRemoved += ranges.count
                if shortHEVCHeadersRemoved <= 5 || shortHEVCHeadersRemoved % 100 == 0 {
                    EngineLog.emitLazy("[MP4SegmentMuxer] removed \(ranges.count) incomplete HEVC NAL header(s) at dts=\(packet.pointee.dts), preserving \(writePos) B", category: .session)
                }
                av_shrink_packet(packet, Int32(writePos))
                if writePos == 0 { av_packet_unref(packet); return 0 }
            }
        }
        return nil
    }

    private func flushPendingFragment() {
        guard let ctx = formatContext, headerWritten, hasStaging else { return }
        if audioNeedsParsedPacketForMoov, !audioPacketWritten, !moovFlushed { return }
        _ = av_interleaved_write_frame(ctx, nil); _ = av_write_frame(ctx, nil)
        if !moovFlushed { moovFlushed = true; _ = av_write_frame(ctx, nil) }
        byteCounter.flushStagingToDisk(notify: true)
    }

    private func primeMoovWithAudioFrame(_ frame: [UInt8]) {
        guard let ctx = formatContext, headerWritten, hasStaging, !frame.isEmpty, !moovFlushed else { return }
        guard let priv = ctx.pointee.priv_data, av_opt_set(priv, "movflags", "+frag_discont", 0) >= 0 else {
            EngineLog.emitLazy("[MP4SegmentMuxer] AE#222 cannot re-arm +frag_discont; skipping moov prime", category: .session)
            return
        }
        var pktOpt: UnsafeMutablePointer<AVPacket>? = av_packet_alloc()
        guard let pkt = pktOpt else { return }
        defer { av_packet_free(&pktOpt) }
        guard av_new_packet(pkt, Int32(frame.count)) == 0, let dst = pkt.pointee.data else { return }
        frame.withUnsafeBytes { if let base = $0.baseAddress { memcpy(dst, base, frame.count) } }
        pkt.pointee.stream_index = audioOutputStreamIndex; pkt.pointee.pts = 0; pkt.pointee.dts = 0
        pkt.pointee.duration = 0; pkt.pointee.flags |= AV_PKT_FLAG_KEY
        let rc = av_interleaved_write_frame(ctx, pkt)
        guard rc >= 0 else { EngineLog.emitLazy("[MP4SegmentMuxer] AE#222 moov prime write failed (\(rc))", category: .session); return }
        _ = av_interleaved_write_frame(ctx, nil); _ = av_write_frame(ctx, nil)
        moovFlushed = true; _ = av_write_frame(ctx, nil); audioPacketWritten = true
        _ = av_opt_set(ctx.pointee.priv_data, "movflags", "+frag_discont", 0)
        discardStagedFragmentBytes()
        EngineLog.emitLazy("[MP4SegmentMuxer] AE#222 moov primed from \(frame.count) B audio frame; primed fragment discarded", category: .session)
    }

    private func discardStagedFragmentBytes() {
        guard hasStaging else { return }
        byteCounter.resetCurrentSegmentBuffers()
        if let buffer = byteCounter.buffer { buffer.reset(); return }
        guard ftruncate(fd, 0) == 0, lseek(fd, 0, SEEK_SET) == 0 else {
            EngineLog.emitLazy("[MP4SegmentMuxer] AE#222 could not discard primed fragment (errno=\(errno)); wedging", category: .session)
            isWedged = true; return
        }
        byteCounter.discardStaging?(currentStagingPath)
    }

    func cutFragmentForNextSegment(_ nextIdx: Int) -> CutOutcome {
        guard let ctx = formatContext, headerWritten, hasStaging else { return .failed }
        if audioNeedsParsedPacketForMoov, !audioPacketWritten, !moovFlushed { return .deferredAwaitingAudioSampleEntry }
        _ = av_interleaved_write_frame(ctx, nil); _ = av_write_frame(ctx, nil)
        if !moovFlushed { moovFlushed = true; _ = av_write_frame(ctx, nil) }
        byteCounter.flushStagingToDisk(notify: false)
        fragmentWindowFirstVideoDts = Int64.min; noteSegmentAudioLeadInAndReset(); segmentVideoStartPts = Int64.min
        let completedPath = currentStagingPath, completedBytes = byteCounter.bytesWrittenCurrentSegment
        let completedFailed = byteCounter.writeFailed
        closeStaging(); byteCounter.resetCurrentSegmentBuffers()
        if completedFailed || completedBytes == 0 { removeStaging(completedPath); return .failed }
        byteCounter.noteFragmentCut(); byteCounter.ownedPaths.remove(completedPath)
        let nextPath = Self.stagingPath(forSegmentIndex: nextIdx, in: sessionDir)
        do {
            let (nextFd, nextBuffer) = try Self.openStaging(nextPath, memory: memory)
            if SegmentFileCaching.bypass(nextFd, when: bypassesFileCache) { uncachedStagingFiles += 1 }
            self.fd = nextFd; self.currentStagingPath = nextPath; self.currentSegmentIndex = nextIdx
            byteCounter.fd = nextFd; byteCounter.buffer = nextBuffer; byteCounter.currentPath = nextPath; byteCounter.ownedPaths.insert(nextPath)
        } catch {
            if Self.isOutOfSpace(error) { byteCounter.onStorageExhausted?() }
            EngineLog.emitLazy("[MP4SegmentMuxer] open next staging file seg-\(nextIdx) FAILED: \(error)", category: .session)
            isWedged = true
        }
        return .completed(path: completedPath, bytesWritten: completedBytes)
    }

    func finalize() -> (path: URL, bytesWritten: Int)? {
        defer { cleanup() }
        guard let ctx = formatContext, headerWritten,
              !(audioNeedsParsedPacketForMoov && !audioPacketWritten && !moovFlushed) else {
            closeStaging(); removeStaging(currentStagingPath)
            return nil
        }
        _ = av_interleaved_write_frame(ctx, nil); _ = av_write_frame(ctx, nil); _ = av_write_trailer(ctx)
        byteCounter.flushStagingToDisk(notify: false); noteSegmentAudioLeadInAndReset()
        let finalPath = currentStagingPath, finalBytes = byteCounter.bytesWrittenCurrentSegment
        let finalFailed = byteCounter.writeFailed
        closeStaging()
        byteCounter.resetCurrentSegmentBuffers()
        if finalFailed || finalBytes == 0 { removeStaging(finalPath); return nil }
        byteCounter.ownedPaths.remove(finalPath)
        return (path: finalPath, bytesWritten: finalBytes)
    }

    // MARK: - Paths, cleanup & AVIO

    private static func stagingPath(forSegmentIndex idx: Int, in sessionDir: URL) -> URL {
        sessionDir.appendingPathComponent("staging-seg-\(idx)-\(UUID().uuidString.prefix(8)).tmp")
    }

    private static func openStaging(_ path: URL, memory: SegmentMemoryStore?) throws -> (fd: Int32, buffer: SegmentBuffer?) {
        guard let memory else { return (try openPosix(path: path), nil) }
        guard let buffer = memory.create(path) else { throw MuxerError.openStagingFileFailed(errno: ENOMEM) }
        return (-1, buffer)
    }

    private func closeStaging() {
        if fd >= 0 { close(fd) }
        fd = -1; byteCounter.fd = -1
        byteCounter.buffer?.seal(); byteCounter.buffer = nil
    }

    private func removeStaging(_ path: URL) {
        if let memory { memory.remove(path) } else { try? FileManager.default.removeItem(at: path) }
    }

    private static func openPosix(path: URL) throws -> Int32 {
        let fd = path.withUnsafeFileSystemRepresentation { ptr -> Int32 in
            guard let ptr else { errno = EINVAL; return -1 }
            return creat(ptr, 0o644)
        }
        guard fd >= 0 else { throw MuxerError.openStagingFileFailed(errno: errno) }
        return fd
    }

    private static func isOutOfSpace(_ error: Error) -> Bool {
        if case MuxerError.openStagingFileFailed(let code) = error { return code == ENOSPC }
        return false
    }

    private func cleanup() {
        if let ctx = formatContext {
            if let pb = ctx.pointee.pb {
                avio_flush(pb)
                if pb.pointee.buffer != nil {
                    withUnsafeMutablePointer(to: &pb.pointee.buffer) { bufRef in
                        bufRef.withMemoryRebound(to: Optional<UnsafeMutableRawPointer>.self, capacity: 1) {
                            av_freep(UnsafeMutableRawPointer($0))
                        }
                    }
                }
                var pbVar: UnsafeMutablePointer<AVIOContext>? = pb
                avio_context_free(&pbVar)
                ctx.pointee.pb = nil
            }
            avformat_free_context(ctx)
            formatContext = nil
        }
    }

    deinit {
        byteCounter.writeFailed = true
        byteCounter.resetCurrentSegmentBuffers()
        cleanup()
        closeStaging()
        for path in byteCounter.ownedPaths {
            removeStaging(path)
            byteCounter.discardStaging?(path)
        }
    }

    fileprivate static func allocAVIOContext(muxer: MP4SegmentMuxer) -> UnsafeMutablePointer<AVIOContext>? {
        let bufSize: Int32 = 65536
        guard let raw = av_malloc(Int(bufSize)) else { return nil }
        let buf = raw.assumingMemoryBound(to: UInt8.self)
        let opaque = Unmanaged.passUnretained(muxer).toOpaque()
        guard let pb = avio_alloc_context(buf, bufSize, 1, opaque, nil, mp4SegmentMuxerSinkWrite, nil) else {
            av_free(raw)
            return nil
        }
        pb.pointee.seekable = 0
        return pb
    }

    fileprivate func receive(_ buf: UnsafePointer<UInt8>, count: Int) {
        splitter.feed(buf, count: count)
    }

    // MARK: - Codec & box metadata helpers

    private static func mkTag(fromFourCC fourCC: String) -> UInt32? {
        let bytes = Array(fourCC.utf8)
        guard bytes.count == 4, bytes.allSatisfy({ $0 < 0x80 }) else { return nil }
        return UInt32(bytes[0]) | (UInt32(bytes[1]) << 8) | (UInt32(bytes[2]) << 16) | (UInt32(bytes[3]) << 24)
    }

    static func mp4AcceptsAudioCodecTag(
        tags: UnsafePointer<OpaquePointer?>?, codecID: AVCodecID, tag: UInt32
    ) -> Bool {
        guard tag != 0, let tags else { return true }
        if av_codec_get_id(tags, tag) == codecID { return true }
        var canonical: UInt32 = 0
        return av_codec_get_tag2(tags, codecID, &canonical) == 0
    }

    private static func dropForeignAudioCodecTag(
        ctx: UnsafeMutablePointer<AVFormatContext>, codecpar: UnsafeMutablePointer<AVCodecParameters>
    ) {
        let tag = codecpar.pointee.codec_tag, codecID = codecpar.pointee.codec_id
        guard !mp4AcceptsAudioCodecTag(tags: ctx.pointee.oformat?.pointee.codec_tag, codecID: codecID, tag: tag)
        else { return }
        codecpar.pointee.codec_tag = 0
        EngineLog.emitLazy(
            "[MP4SegmentMuxer] cleared rejected audio codec_tag \(Self.fourCCDescription(tag)) for "
            + "\(avcodec_get_name(codecID).map { String(cString: $0) } ?? "?")",
            category: .session
        )
    }

    static func fourCCDescription(_ tag: UInt32) -> String {
        let bytes = [UInt8(tag & 0xFF), UInt8((tag >> 8) & 0xFF), UInt8((tag >> 16) & 0xFF), UInt8((tag >> 24) & 0xFF)]
        if bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) {
            return "'" + String(decoding: bytes, as: UTF8.self) + "'"
        }
        return String(format: "0x%08x", tag)
    }

    static func rewriteDoviConfig(
        _ codecpar: UnsafeMutablePointer<AVCodecParameters>, profile: UInt8, blCompatibilityID: UInt8
    ) {
        let count = Int(codecpar.pointee.nb_coded_side_data)
        guard count > 0, let sideData = codecpar.pointee.coded_side_data else { return }
        for i in 0..<count {
            let item = sideData.advanced(by: i)
            guard item.pointee.type == AV_PKT_DATA_DOVI_CONF else { continue }
            guard let raw = item.pointee.data,
                  item.pointee.size >= MemoryLayout<AVDOVIDecoderConfigurationRecord>.size else { return }
            raw.withMemoryRebound(to: AVDOVIDecoderConfigurationRecord.self, capacity: 1) { rec in
                rec.pointee.dv_profile = profile
                rec.pointee.dv_bl_signal_compatibility_id = blCompatibilityID
                rec.pointee.el_present_flag = 0
                rec.pointee.dv_version_major = 1
                rec.pointee.dv_version_minor = 0
            }
            return
        }
    }

    static func dropsSourceCleanAperture(for video: VideoConfig) -> Bool {
        let source = video.codecpar
        let sideData = source.pointee.coded_side_data, count = source.pointee.nb_coded_side_data
        guard let crop = av_packet_side_data_get(sideData, count, AV_PKT_DATA_FRAME_CROPPING),
              crop.pointee.size >= 16, let raw = crop.pointee.data else { return false }
        let edges = (0..<4).map { idx in
            (0..<4).reduce(UInt64(0)) { $0 | UInt64(raw[idx * 4 + $1]) << (8 * $1) }
        }
        guard edges[0] + edges[1] > 16 || edges[2] + edges[3] > 16 else { return false }
        switch video.colorOverride?.trc ?? source.pointee.color_trc {
        case AVCOL_TRC_SMPTE2084, AVCOL_TRC_ARIB_STD_B67:
            return true
        default:
            return av_packet_side_data_get(sideData, count, AV_PKT_DATA_DOVI_CONF) != nil
        }
    }

    static func stripDolbyVisionSideData(_ codecpar: UnsafeMutablePointer<AVCodecParameters>) {
        guard codecpar.pointee.nb_coded_side_data > 0, codecpar.pointee.coded_side_data != nil else { return }
        av_packet_side_data_remove(codecpar.pointee.coded_side_data, &codecpar.pointee.nb_coded_side_data, AV_PKT_DATA_DOVI_CONF)
    }

    static func sanitizedFLACExtradata(_ codecpar: UnsafePointer<AVCodecParameters>) -> [UInt8]? {
        guard let (minBlockSize, maxBlockSize) = FLACStreamInfo.blockSizes(codecpar),
              let repaired = FLACStreamInfo.repairedMinBlockSize(min: minBlockSize, max: maxBlockSize),
              let extradata = codecpar.pointee.extradata else { return nil }
        var bytes = [UInt8](UnsafeBufferPointer(start: extradata, count: Int(codecpar.pointee.extradata_size)))
        bytes[0] = UInt8(repaired >> 8)
        bytes[1] = UInt8(repaired & 0xFF)
        EngineLog.emitLazy(
            "[MP4SegmentMuxer] FLAC STREAMINFO min_blocksize=\(minBlockSize) clamped to max_blocksize=\(maxBlockSize)",
            category: .session
        )
        return bytes
    }

    static func cropFreeConfiguration(for video: VideoConfig) -> [UInt8]? {
        guard video.clearsUHDPaddingCrop, video.codecpar.pointee.codec_id == AV_CODEC_ID_HEVC else { return nil }
        if let override = video.extradataOverride {
            return HEVCConformanceCrop.removingUHDPaddingCrop(fromConfiguration: override)
        }
        guard let extradata = video.codecpar.pointee.extradata, video.codecpar.pointee.extradata_size > 0 else { return nil }
        let bytes = [UInt8](UnsafeBufferPointer(start: extradata, count: Int(video.codecpar.pointee.extradata_size)))
        return HEVCConformanceCrop.removingUHDPaddingCrop(fromConfiguration: bytes)
    }

    /// Replaces any crop side data with tvOS's inverted-sign top crop to hide bottom padding lines (AE#1094).
    private static func setTVOSPaddingClap(_ codecpar: UnsafeMutablePointer<AVCodecParameters>, lines: Int) {
        av_packet_side_data_remove(codecpar.pointee.coded_side_data, &codecpar.pointee.nb_coded_side_data, AV_PKT_DATA_FRAME_CROPPING)
        guard let item = av_packet_side_data_new(
            &codecpar.pointee.coded_side_data, &codecpar.pointee.nb_coded_side_data, AV_PKT_DATA_FRAME_CROPPING, 16, 0
        ), let raw = item.pointee.data else { return }
        memset(raw, 0, 16)
        raw[0] = UInt8(lines)
    }

    private static func replaceExtradata(_ codecpar: UnsafeMutablePointer<AVCodecParameters>, with bytes: [UInt8]) {
        if codecpar.pointee.extradata != nil { av_freep(&codecpar.pointee.extradata) }
        codecpar.pointee.extradata_size = 0
        let pad = Int(AV_INPUT_BUFFER_PADDING_SIZE)
        guard let buf = av_malloc(bytes.count + pad)?.assumingMemoryBound(to: UInt8.self) else { return }
        bytes.withUnsafeBufferPointer { if let base = $0.baseAddress { memcpy(buf, base, bytes.count) } }
        memset(buf + bytes.count, 0, pad)
        codecpar.pointee.extradata = buf
        codecpar.pointee.extradata_size = Int32(bytes.count)
    }
}

/// Coalesced staging writer shared between `FragmentSplitter` closures and `MP4SegmentMuxer`.
/// Buffers small headers/chunks into a reusable 64 KiB scratch buffer and batches lifetime byte
/// accounting + `SegmentCache.noteStagingGrew()` notifications to fire once per fragment flush (~2 Hz
/// instead of ~160 Hz per 64 KiB AVIO callback).
private final class ByteCounter {
    private static let bufferCapacity = 65536
    private let writeBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: ByteCounter.bufferCapacity)
    private var bufferedCount = 0
    private var pendingFragmentBytes = 0

    var currentPath: URL?
    var ownedPaths: Set<URL> = []
    var admitStagingBytes: (@Sendable (URL, Int) -> SegmentWriteAdmission)?
    var discardStaging: (@Sendable (URL) -> Void)?
    var fd: Int32 = -1
    /// Takes the bytes instead of `fd` where the session keeps its segments in memory.
    var buffer: SegmentBuffer?
    var onFileBytesWritten: (@Sendable (Int) -> Void)?
    private var isOpen: Bool { fd >= 0 || buffer != nil }
    var bytesWrittenCurrentSegment = 0
    var writeFailed = false
    var onStorageExhausted: (@Sendable () -> Void)?
    var onBytesWritten: (@Sendable () -> Void)?

    private struct Stats: Sendable { var lifetimeFragmentBytes = 0; var fragmentCuts = 0 }
    private let stats = OSAllocatedUnfairLock(initialState: Stats())

    var lifetimeFragmentBytes: Int { stats.withLock { $0.lifetimeFragmentBytes } }
    var fragmentCuts: Int { stats.withLock { $0.fragmentCuts } }
    var stagedByteCount: Int { bytesWrittenCurrentSegment + bufferedCount }
    var hasPendingNotify: Bool { bufferedCount > 0 || pendingFragmentBytes > 0 }

    deinit { writeBuffer.deallocate() }

    func noteFragmentCut() { stats.withLock { $0.fragmentCuts += 1 } }

    func resetCurrentSegmentBuffers() {
        bufferedCount = 0
        pendingFragmentBytes = 0
        bytesWrittenCurrentSegment = 0
    }

    func appendFragmentBytes(_ ptr: UnsafePointer<UInt8>, count: Int) {
        guard !writeFailed, isOpen, count > 0 else { return }
        if bufferedCount + count <= Self.bufferCapacity {
            memcpy(writeBuffer + bufferedCount, ptr, count)
            bufferedCount += count
            return
        }
        if bufferedCount > 0 {
            let flushed = bufferedCount
            bufferedCount = 0
            writeDirect(UnsafePointer(writeBuffer), count: flushed)
            guard !writeFailed else { return }
        }
        if count >= Self.bufferCapacity {
            writeDirect(ptr, count: count)
        } else {
            memcpy(writeBuffer, ptr, count)
            bufferedCount = count
        }
    }

    func flushStagingToDisk(notify: Bool) {
        if bufferedCount > 0, !writeFailed, isOpen {
            let flushed = bufferedCount
            bufferedCount = 0
            writeDirect(UnsafePointer(writeBuffer), count: flushed)
        }
        let delta = pendingFragmentBytes
        if delta > 0 {
            pendingFragmentBytes = 0
            stats.withLock { $0.lifetimeFragmentBytes += delta }
            if notify { onBytesWritten?() }
        }
    }

    private func writeDirect(_ ptr: UnsafePointer<UInt8>, count: Int) {
        if let path = currentPath, let admit = admitStagingBytes {
            let admission = admit(path, count)
            guard admission == .admitted else {
                if admission == .storageExhausted { onStorageExhausted?() }
                writeFailed = true
                return
            }
        }
        if let buffer {
            guard buffer.append(ptr, count: count) else { writeFailed = true; return }
            bytesWrittenCurrentSegment += count
            pendingFragmentBytes += count
            return
        }
        var written = 0
        while written < count {
            let n = write(fd, ptr.advanced(by: written), count - written)
            if n < 0 {
                let err = errno
                if err == EINTR { continue }
                if err == ENOSPC { onStorageExhausted?() }
                writeFailed = true
                return
            }
            if n == 0 { writeFailed = true; return }
            written += n
        }
        onFileBytesWritten?(count)
        bytesWrittenCurrentSegment += count
        pendingFragmentBytes += count
    }
}

// MARK: - C callback bridge

private func mp4SegmentMuxerSinkWrite(
    opaque: UnsafeMutableRawPointer?, buf: UnsafePointer<UInt8>?, size: Int32
) -> Int32 {
    guard let opaque, let buf, size > 0 else { return -1 }
    Unmanaged<MP4SegmentMuxer>.fromOpaque(opaque).takeUnretainedValue().receive(buf, count: Int(size))
    return size
}
