import Foundation
import AVFoundation
import AudioToolbox
import CoreAudioTypes
import CoreMedia
import os
import AetherLibavcodec
import AetherLibavutil

// MARK: - AACAudioSpecificConfig & AudioClockAnchor

enum AACAudioSpecificConfig {
    static func channelConfiguration(_ codecpar: UnsafePointer<AVCodecParameters>) -> Int? {
        guard codecpar.pointee.codec_id == AV_CODEC_ID_AAC, let ext = codecpar.pointee.extradata,
              codecpar.pointee.extradata_size > 0 else { return nil }
        return channelConfiguration(UnsafeBufferPointer(start: ext, count: Int(codecpar.pointee.extradata_size)))
    }

    static func channelConfiguration<C: Collection>(_ bytes: C) -> Int? where C.Element == UInt8 {
        let b = Array(bytes.prefix(8)); var pos = 0
        func read(_ n: Int) -> Int? {
            guard pos + n <= b.count * 8 else { return nil }
            var v = 0
            for _ in 0..<n { v = (v << 1) | Int((b[pos >> 3] >> (7 - UInt8(pos & 7))) & 1); pos += 1 }
            return v
        }
        guard let obj = read(5) else { return nil }
        if obj == 31, read(6) == nil { return nil }
        guard let freq = read(4) else { return nil }
        if freq == 15, read(24) == nil { return nil }
        return read(4)
    }

    static func coreMediaRejects(_ codecpar: UnsafePointer<AVCodecParameters>) -> Bool { channelConfiguration(codecpar) == 0 }
}

struct AudioClockAnchor {
    static let discontinuityThresholdSeconds = 0.10
    private var anchorPTS: CMTime = .invalid, emittedSamplesSinceAnchor: Int64 = 0

    mutating func reset() { anchorPTS = .invalid; emittedSamplesSinceAnchor = 0 }

    func resolve(startPTS: CMTime, sampleRate: Int32) -> (pts: CMTime, reanchor: Bool) {
        guard anchorPTS.isValid else { return (startPTS, true) }
        let predicted = CMTimeAdd(anchorPTS, CMTime(value: emittedSamplesSinceAnchor, timescale: sampleRate))
        guard startPTS.isValid else { return (predicted, false) }
        return abs(CMTimeGetSeconds(CMTimeSubtract(startPTS, predicted))) > Self.discontinuityThresholdSeconds ? (startPTS, true) : (predicted, false)
    }

    mutating func commit(pts: CMTime, reanchor: Bool, sampleCount: Int) {
        if reanchor { anchorPTS = pts; emittedSamplesSinceAnchor = Int64(sampleCount) } else { emittedSamplesSinceAnchor += Int64(sampleCount) }
    }
}

// MARK: - AudioDelayPolicy & AudioRatePolicy

enum AudioDelayPolicy {
    static let maxAbsSeconds: Double = 2.0
    enum Application: Equatable { case sampleTimestamps, segmentTimestamps, unavailable }
    static func clamp(_ seconds: Double) -> Double { seconds.isFinite ? min(max(seconds, -maxAbsSeconds), maxAbsSeconds) : 0 }
    static func isOutOfRange(_ seconds: Double) -> Bool { !seconds.isFinite || abs(seconds) > maxAbsSeconds }
    static func isChange(from current: Double, to new: Double) -> Bool { current != new }
    static func application(for route: VideoRoute) -> Application { route == .software ? .sampleTimestamps : route == .loopback ? .segmentTimestamps : .unavailable }
}

enum AudioRatePolicy {
    static let pitchAlgorithm: AVAudioTimePitchAlgorithm = .timeDomain
    static func apply(to renderer: AVSampleBufferAudioRenderer) { renderer.audioTimePitchAlgorithm = pitchAlgorithm }
    static func apply(to item: AVPlayerItem) { item.audioTimePitchAlgorithm = pitchAlgorithm }
}

// MARK: - AudioRouteDescription

enum AudioRouteDescription {
    static func current() -> String? {
        #if os(iOS) || os(tvOS)
        let s = AVAudioSession.sharedInstance()
        let ports = s.currentRoute.outputs.map(portDescription).joined(separator: ", ")
        return "output=\(s.outputNumberOfChannels) preferred=\(s.preferredOutputNumberOfChannels) "
            + "max=\(s.maximumOutputNumberOfChannels) rendering=\(renderingModeName(s.renderingMode)) "
            + "multichannelContent=\(s.supportsMultichannelContent) ports=[\(ports)] "
            + "latency=\(String(format: "%.0f", s.outputLatency * 1000))ms io=\(String(format: "%.1f", s.ioBufferDuration * 1000))ms"
        #else
        return nil
        #endif
    }

    #if os(iOS) || os(tvOS)
    private static func portDescription(_ port: AVAudioSessionPortDescription) -> String {
        var fields = ["ch=\(port.channels?.count ?? -1)"]
        if let labels = port.channels?.map(\.channelLabel), !labels.isEmpty {
            fields += ["labels=\(channelLabelSummary(labels))", "heights=\(heightChannelCount(labels))"]
        }
        if port.isSpatialAudioEnabled { fields.append("spatial") }
        return "\(port.portType.rawValue)[\(fields.joined(separator: ", "))]"
    }

    static func renderingModeName(_ mode: AVAudioSession.RenderingMode) -> String {
        switch mode {
        case .notApplicable: "notApplicable"
        case .monoStereo: "monoStereo"
        case .surround: "surround"
        case .spatialAudio: "spatialAudio"
        case .dolbyAudio: "dolbyAudio"
        case .dolbyAtmos: "dolbyAtmos"
        @unknown default: "raw\(mode.rawValue)"
        }
    }

    static let changeLogger: Void = {
        let session = AVAudioSession.sharedInstance(), nc = NotificationCenter.default
        _ = nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: nil) { note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).map(String.init) ?? "?"
            if let route = current() { EngineLog.emitLazy("[AetherEngine] audioRoute changed reason=\(reason) \(route)", category: .engine) }
        }
        for (name, what) in [(AVAudioSession.renderingModeChangeNotification, "rendering mode"),
                             (AVAudioSession.renderingCapabilitiesChangeNotification, "rendering capabilities"),
                             (AVAudioSession.spatialPlaybackCapabilitiesChangedNotification, "spatial playback")] {
            _ = nc.addObserver(forName: name, object: session, queue: nil) { _ in
                if let route = current() { EngineLog.emitLazy("[AetherEngine] audioRoute \(what) changed \(route)", category: .engine) }
            }
        }
    }()
    #endif

    private static let heightLabels: Set<AudioChannelLabel> = [
        kAudioChannelLabel_TopCenterSurround, kAudioChannelLabel_VerticalHeightLeft, kAudioChannelLabel_VerticalHeightCenter,
        kAudioChannelLabel_VerticalHeightRight, kAudioChannelLabel_TopBackLeft, kAudioChannelLabel_TopBackCenter,
        kAudioChannelLabel_TopBackRight, kAudioChannelLabel_LeftTopMiddle, kAudioChannelLabel_RightTopMiddle,
        kAudioChannelLabel_LeftTopRear, kAudioChannelLabel_CenterTopRear, kAudioChannelLabel_RightTopRear,
        kAudioChannelLabel_LeftTopSurround, kAudioChannelLabel_RightTopSurround,
    ]

    private static let labelNames: [AudioChannelLabel: String] = [
        kAudioChannelLabel_Left: "L", kAudioChannelLabel_Right: "R", kAudioChannelLabel_Center: "C", kAudioChannelLabel_LFEScreen: "LFE",
        kAudioChannelLabel_LFE2: "LFE2", kAudioChannelLabel_LFE3: "LFE3", kAudioChannelLabel_LeftSurround: "Ls", kAudioChannelLabel_RightSurround: "Rs",
        kAudioChannelLabel_LeftCenter: "Lc", kAudioChannelLabel_RightCenter: "Rc", kAudioChannelLabel_CenterSurround: "Cs", kAudioChannelLabel_LeftSurroundDirect: "Lsd",
        kAudioChannelLabel_RightSurroundDirect: "Rsd", kAudioChannelLabel_RearSurroundLeft: "Rls", kAudioChannelLabel_RearSurroundRight: "Rrs", kAudioChannelLabel_LeftWide: "Lw",
        kAudioChannelLabel_RightWide: "Rw", kAudioChannelLabel_TopCenterSurround: "Ts", kAudioChannelLabel_VerticalHeightLeft: "Vhl", kAudioChannelLabel_VerticalHeightCenter: "Vhc",
        kAudioChannelLabel_VerticalHeightRight: "Vhr", kAudioChannelLabel_TopBackLeft: "Tbl", kAudioChannelLabel_TopBackCenter: "Tbc", kAudioChannelLabel_TopBackRight: "Tbr",
        kAudioChannelLabel_LeftTopMiddle: "Ltm", kAudioChannelLabel_RightTopMiddle: "Rtm", kAudioChannelLabel_LeftTopRear: "Ltr", kAudioChannelLabel_CenterTopRear: "Ctr",
        kAudioChannelLabel_RightTopRear: "Rtr", kAudioChannelLabel_LeftSideSurround: "Lss", kAudioChannelLabel_RightSideSurround: "Rss", kAudioChannelLabel_LeftBottom: "Lb",
        kAudioChannelLabel_RightBottom: "Rb", kAudioChannelLabel_CenterBottom: "Cb", kAudioChannelLabel_LeftTopSurround: "Lts", kAudioChannelLabel_RightTopSurround: "Rts",
        kAudioChannelLabel_LeftBackSurround: "Lbs", kAudioChannelLabel_RightBackSurround: "Rbs", kAudioChannelLabel_LeftEdgeOfScreen: "Les", kAudioChannelLabel_RightEdgeOfScreen: "Res",
        kAudioChannelLabel_Mono: "M", kAudioChannelLabel_HeadphonesLeft: "HpL", kAudioChannelLabel_HeadphonesRight: "HpR", kAudioChannelLabel_Unused: "-", kAudioChannelLabel_Unknown: "?",
    ]
    static func heightChannelCount(_ labels: [AudioChannelLabel]) -> Int { labels.reduce(0) { $0 + (heightLabels.contains($1) ? 1 : 0) } }

    static func channelLabelSummary(_ labels: [AudioChannelLabel]) -> String {
        var tokens: [String] = [], i = 0
        while i < labels.count {
            let label = labels[i]; var end = i + 1
            if let d = discreteIndex(label) {
                while end < labels.count, discreteIndex(labels[end]) == d + UInt32(end - i) { end += 1 }
                let run = end - i; tokens.append(run > 1 ? "D\(d)-\(d + UInt32(run - 1))" : "D\(d)")
            } else {
                while end < labels.count, labels[end] == label { end += 1 }
                let run = end - i, name = labelName(label); tokens.append(run > 1 ? "\(name)x\(run)" : name)
            }
            i = end
        }
        return tokens.joined(separator: " ")
    }

    static func labelName(_ label: AudioChannelLabel) -> String {
        labelNames[label] ?? discreteIndex(label).map { "D\($0)" } ?? (label >> 16 == 2 ? "A\(label & 0xFFFF)" : "#\(label)")
    }
    private static func discreteIndex(_ label: AudioChannelLabel) -> UInt32? { label >> 16 == 1 ? label & 0xFFFF : nil }
}

// MARK: - DTSXConfirmation & ConfirmedTrackLedger

extension AetherEngine {
    func applyConfirmedTrackFlags() {
        applyConfirmedAtmos()
        let confirmed = dtsxLedger.confirmed(source: trackLedgerSource, title: ledgerDiscTitleID)
        guard !confirmed.isEmpty else { return }
        let flagged = Self.applyingConfirmedDTSX(to: audioTracks, confirmed: confirmed)
        if flagged != audioTracks { audioTracks = flagged }
    }

    func recordConfirmedDTSX(streamIndex: Int32) {
        guard let source = trackLedgerSource, dtsxLedger.insert(streamIndex, source: source, title: ledgerDiscTitleID) else { return }
        EngineLog.emitLazy("[AetherEngine] #744: stream \(streamIndex) confirmed DTS:X by its first decoded frame", category: .engine)
        applyConfirmedTrackFlags()
    }

    nonisolated static func applyingConfirmedDTSX(to tracks: [TrackInfo], confirmed: Set<Int32>) -> [TrackInfo] {
        guard !confirmed.isEmpty else { return tracks }
        return tracks.map { t in
            guard let idx = Int32(exactly: t.id), confirmed.contains(idx), !t.isDTSX else { return t }
            var f = t; f.isDTSX = true; return f
        }
    }
}

struct ConfirmedTrackLedger: Equatable {
    private(set) var source: String?
    private var byTitle: [Int: Set<Int32>] = [:]
    private static let noTitle = -1

    mutating func adopt(source: String) { if self.source != source { self.source = source; byTitle = [:] } }
    @discardableResult mutating func insert(_ index: Int32, source: String, title: Int?) -> Bool {
        adopt(source: source); return byTitle[title ?? Self.noTitle, default: []].insert(index).inserted
    }
    func confirmed(source: String?, title: Int?) -> Set<Int32> {
        guard let source, source == self.source else { return [] }
        return byTitle[title ?? Self.noTitle] ?? []
    }
}

// MARK: - FLACChannelLabels & FLACStreamInfo

enum FLACChannelLabels {
    private static let standardLayouts: [[AVChannel]] = [
        [AV_CHAN_FRONT_CENTER],
        [AV_CHAN_FRONT_LEFT, AV_CHAN_FRONT_RIGHT],
        [AV_CHAN_FRONT_LEFT, AV_CHAN_FRONT_RIGHT, AV_CHAN_FRONT_CENTER],
        [AV_CHAN_FRONT_LEFT, AV_CHAN_FRONT_RIGHT, AV_CHAN_BACK_LEFT, AV_CHAN_BACK_RIGHT],
        [AV_CHAN_FRONT_LEFT, AV_CHAN_FRONT_RIGHT, AV_CHAN_FRONT_CENTER, AV_CHAN_SIDE_LEFT, AV_CHAN_SIDE_RIGHT],
        [AV_CHAN_FRONT_LEFT, AV_CHAN_FRONT_RIGHT, AV_CHAN_FRONT_CENTER, AV_CHAN_LOW_FREQUENCY, AV_CHAN_SIDE_LEFT, AV_CHAN_SIDE_RIGHT],
        [AV_CHAN_FRONT_LEFT, AV_CHAN_FRONT_RIGHT, AV_CHAN_FRONT_CENTER, AV_CHAN_LOW_FREQUENCY, AV_CHAN_BACK_CENTER, AV_CHAN_SIDE_LEFT, AV_CHAN_SIDE_RIGHT],
        [AV_CHAN_FRONT_LEFT, AV_CHAN_FRONT_RIGHT, AV_CHAN_FRONT_CENTER, AV_CHAN_LOW_FREQUENCY, AV_CHAN_BACK_LEFT, AV_CHAN_BACK_RIGHT, AV_CHAN_SIDE_LEFT, AV_CHAN_SIDE_RIGHT],
    ]

    static func assumedLayout(channels: Int) -> [AVChannel]? { (1...8).contains(channels) ? standardLayouts[channels - 1] : nil }

    static func carries(_ layout: UnsafePointer<AVChannelLayout>) -> Bool {
        let count = Int(layout.pointee.nb_channels)
        guard count > 2, layout.pointee.order == AV_CHANNEL_ORDER_NATIVE || layout.pointee.order == AV_CHANNEL_ORDER_CUSTOM,
              let assumed = assumedLayout(channels: count) else { return true }
        let source = (0..<count).map { av_channel_layout_channel_from_index(layout, UInt32($0)) }
        guard source.allSatisfy(chnlPositions.contains) else { return true }
        return foldingLoneBackPair(source) == foldingLoneBackPair(assumed)
    }

    static let chnlPositions: Set<AVChannel> = [
        AV_CHAN_FRONT_LEFT, AV_CHAN_FRONT_RIGHT, AV_CHAN_FRONT_CENTER, AV_CHAN_LOW_FREQUENCY,
        AV_CHAN_SIDE_LEFT, AV_CHAN_SIDE_RIGHT, AV_CHAN_FRONT_LEFT_OF_CENTER, AV_CHAN_FRONT_RIGHT_OF_CENTER,
        AV_CHAN_BACK_LEFT, AV_CHAN_BACK_RIGHT, AV_CHAN_BACK_CENTER, AV_CHAN_SURROUND_DIRECT_LEFT, AV_CHAN_SURROUND_DIRECT_RIGHT,
        AV_CHAN_SIDE_SURROUND_LEFT, AV_CHAN_SIDE_SURROUND_RIGHT, AV_CHAN_WIDE_LEFT, AV_CHAN_WIDE_RIGHT,
        AV_CHAN_TOP_FRONT_LEFT, AV_CHAN_TOP_FRONT_RIGHT, AV_CHAN_TOP_FRONT_CENTER, AV_CHAN_TOP_BACK_LEFT,
        AV_CHAN_TOP_BACK_RIGHT, AV_CHAN_TOP_BACK_CENTER, AV_CHAN_TOP_SIDE_LEFT, AV_CHAN_TOP_SIDE_RIGHT,
        AV_CHAN_TOP_CENTER, AV_CHAN_LOW_FREQUENCY_2, AV_CHAN_BOTTOM_FRONT_LEFT, AV_CHAN_BOTTOM_FRONT_RIGHT, AV_CHAN_BOTTOM_FRONT_CENTER,
    ]

    static func foldingLoneBackPair(_ channels: [AVChannel]) -> [AVChannel] {
        guard channels.contains(AV_CHAN_BACK_LEFT), channels.contains(AV_CHAN_BACK_RIGHT),
              !channels.contains(AV_CHAN_SIDE_LEFT), !channels.contains(AV_CHAN_SIDE_RIGHT) else { return channels }
        return channels.map { $0 == AV_CHAN_BACK_LEFT ? AV_CHAN_SIDE_LEFT : $0 == AV_CHAN_BACK_RIGHT ? AV_CHAN_SIDE_RIGHT : $0 }
    }
}

enum FLACStreamInfo {
    static let coreMediaMinimumBlockSize: UInt16 = 192, specMinimumBlockSize: UInt16 = 16, size = 34

    static func blockSizes(_ codecpar: UnsafePointer<AVCodecParameters>) -> (min: UInt16, max: UInt16)? {
        guard codecpar.pointee.codec_id == AV_CODEC_ID_FLAC, let ext = codecpar.pointee.extradata,
              codecpar.pointee.extradata_size >= Int32(size) else { return nil }
        return blockSizes(UnsafeBufferPointer(start: ext, count: 4))
    }
    static func blockSizes<C: Collection>(_ bytes: C) -> (min: UInt16, max: UInt16)? where C.Element == UInt8 {
        let b = Array(bytes.prefix(4)); guard b.count == 4 else { return nil }
        return (UInt16(b[0]) << 8 | UInt16(b[1]), UInt16(b[2]) << 8 | UInt16(b[3]))
    }
    static func repairedMinBlockSize(min: UInt16, max: UInt16) -> UInt16? { min < specMinimumBlockSize && max >= specMinimumBlockSize ? max : nil }
    static func coreMediaRejectsSource(_ codecpar: UnsafePointer<AVCodecParameters>) -> Bool { blockSizes(codecpar).map { $0.min < coreMediaMinimumBlockSize } ?? false }
    static func coreMediaRejectsStreamCopy(_ codecpar: UnsafePointer<AVCodecParameters>) -> Bool {
        blockSizes(codecpar).map { (repairedMinBlockSize(min: $0.min, max: $0.max) ?? $0.min) < coreMediaMinimumBlockSize } ?? false
    }

    static func fixedStrategyFrameBlockSize<C: Collection>(_ frame: C) -> UInt16? where C.Element == UInt8 {
        let b = Array(frame.prefix(12))
        guard b.count >= 5, b[0] == 0xFF, b[1] == 0xF8 else { return nil }
        let code = b[2] >> 4
        if code == 1 { return 192 }
        if (2...5).contains(code) { return 576 << UInt16(code - 2) }
        if (8...15).contains(code) { return 256 << UInt16(code - 8) }
        guard code == 6 || code == 7 else { return nil }
        let b4 = b[4]
        let numLen = b4 < 0x80 ? 1 : b4 < 0xC0 ? 0 : b4 < 0xE0 ? 2 : b4 < 0xF0 ? 3 : b4 < 0xF8 ? 4 : b4 < 0xFC ? 5 : b4 < 0xFE ? 6 : 0
        guard numLen > 0 else { return nil }
        let at = 4 + numLen
        if code == 6 { return b.count > at ? UInt16(b[at]) + 1 : nil }
        guard b.count > at + 1 else { return nil }
        let minusOne = UInt16(b[at]) << 8 | UInt16(b[at + 1])
        return minusOne == .max ? nil : minusOne + 1
    }

    static func coreMediaMistimesFrames(_ codecpar: UnsafePointer<AVCodecParameters>, frameBlockSize: UInt16) -> Bool {
        blockSizes(codecpar).map { $0.max >= specMinimumBlockSize && frameBlockSize < $0.max } ?? false
    }
    static func fixedBlockSize(_ codecpar: UnsafePointer<AVCodecParameters>) -> Int64? {
        blockSizes(codecpar).flatMap { $0.min == $0.max && $0.max >= specMinimumBlockSize ? Int64($0.max) : nil }
    }
}

// MARK: - RendererChannelPreference, RendererClockResume, RendererTimeline

nonisolated func channelPreferenceLadder(wanted: Int) -> [Int] { wanted > 6 ? [wanted, 6] : [wanted] }
struct LandedChannelPreference: Equatable, Sendable { let wanted: Int, maxOutput: Int, route: String, landed: Int }

nonisolated final class ChannelPreferenceLedger: Sendable {
    static let shared = ChannelPreferenceLedger()
    private struct State { var baseline: Int?, landed: LandedChannelPreference? }
    private let state = OSAllocatedUnfairLock(initialState: State())
    init() {}
    func noteBeforeWrite(preferredNow: Int) { state.withLock { if $0.baseline == nil { $0.baseline = preferredNow } } }
    func noteLanded(_ landed: LandedChannelPreference) { state.withLock { $0.landed = landed } }
    var landed: LandedChannelPreference? { state.withLock { $0.landed } }
    func takeBaseline() -> Int? { state.withLock { s in defer { s = State() }; return s.baseline } }
}

extension AetherEngine {
    func holdRendererChannelPreference() { SharedOutputCoordinator.shared.holdChannelPreference(ObjectIdentifier(self)) }

    func releaseRendererChannelPreference(reason: String) {
        guard SharedOutputCoordinator.shared.releaseChannelPreference(ObjectIdentifier(self)) else { return }
        #if os(iOS) || os(tvOS)
        _ = enqueueAudioSessionTransition { AetherEngine.restoreChannelPreferenceBaseline(reason: reason) }
        #endif
    }

    #if os(iOS) || os(tvOS)
    nonisolated static func channelPreferenceRouteIdentity(_ session: AVAudioSession) -> String {
        session.currentRoute.outputs.map { "\($0.portType.rawValue)|\($0.uid)|\($0.portName)" }.joined(separator: ",")
    }

    @discardableResult
    nonisolated static func writeRendererChannelPreference(wanted: Int, maxOutput: Int, reason: String) -> Int? {
        let session = AVAudioSession.sharedInstance(), ledger = ChannelPreferenceLedger.shared
        ledger.noteBeforeWrite(preferredNow: session.preferredOutputNumberOfChannels)
        let ladder = channelPreferenceLadder(wanted: wanted)
        for (i, rung) in ladder.enumerated() {
            do { try session.setPreferredOutputNumberOfChannels(rung) } catch {
                let next = i + 1 < ladder.count ? ", trying \(ladder[i + 1])" : ""
                EngineLog.emitLazy("[AetherEngine] \(reason): channel preference \(rung) refused (\(error))\(next)", category: .engine)
                continue
            }
            ledger.noteLanded(LandedChannelPreference(wanted: wanted, maxOutput: maxOutput,
                                                      route: channelPreferenceRouteIdentity(session), landed: rung))
            return rung
        }
        return nil
    }

    nonisolated static func restoreChannelPreferenceBaseline(reason: String) {
        let ledger = ChannelPreferenceLedger.shared
        guard let baseline = ledger.takeBaseline() else { return }
        let session = AVAudioSession.sharedInstance(), before = session.preferredOutputNumberOfChannels
        guard before != baseline else { return }
        do {
            try session.setPreferredOutputNumberOfChannels(baseline)
            EngineLog.emitLazy("[AetherEngine] \(reason): channel preference handed back \(before) -> \(baseline) (output=\(session.outputNumberOfChannels))", category: .engine)
        } catch {
            ledger.noteBeforeWrite(preferredNow: baseline)
            EngineLog.emitLazy("[AetherEngine] \(reason): channel preference hand-back to \(baseline) failed: \(error)", category: .engine)
        }
    }
    #endif
}

enum RendererClockResume {
    enum Action: Equatable { case resumeHostPause, restartStalledClock, none }
    static func onPlay(hostPaused: Bool, clockArmed: Bool, synchronizerRate: Float,
                       rebuffering: Bool, parkedAtEndOfMedia: Bool) -> Action {
        hostPaused ? .resumeHostPause : (clockArmed && !rebuffering && !parkedAtEndOfMedia && synchronizerRate == 0 ? .restartStalledClock : .none)
    }
}

final class RendererTimeline: @unchecked Sendable {
    private let state = OSAllocatedUnfairLock<Double?>(initialState: nil)
    var origin: Double? { state.withLock { $0 } }

    func rendererTime(forSource time: CMTime) -> CMTime {
        guard time.isNumeric else { return time }
        let offset = latchedOffset(firstSourceSeconds: CMTimeGetSeconds(time))
        return offset == .zero ? time : CMTimeSubtract(time, offset)
    }
    func sourceTime(forRenderer time: CMTime) -> CMTime { time.isNumeric ? (origin.flatMap { $0 != 0 ? CMTimeAdd(time, Self.cmTime($0)) : nil } ?? time) : time }
    func sourceSeconds(forRenderer seconds: Double) -> Double { seconds + (origin ?? 0) }
    func offset(latchingFrom sampleBuffer: CMSampleBuffer) -> CMTime {
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        return pts.isNumeric ? latchedOffset(firstSourceSeconds: CMTimeGetSeconds(pts)) : (origin.map(Self.cmTime) ?? .zero)
    }
    private func latchedOffset(firstSourceSeconds seconds: Double) -> CMTime {
        let (origin, latchedNow): (Double, Bool) = state.withLock { stored in
            if let existing = stored { return (existing, false) }
            let computed = RendererTimelinePolicy.origin(firstSourceSeconds: seconds); stored = computed; return (computed, true)
        }
        if latchedNow, origin != 0 {
            EngineLog.emitLazy("[AudioOutput] AE#395 renderer timeline origin \(String(format: "%.3f", origin))s (first stamp \(String(format: "%.3f", seconds))s)", category: .swPlayback)
        }
        return origin == 0 ? .zero : Self.cmTime(origin)
    }
    static func cmTime(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 90_000) }
}

enum RendererTimelinePolicy {
    static let headroomSeconds: Double = 3 * 3600
    static func origin(firstSourceSeconds seconds: Double) -> Double {
        seconds.isFinite && seconds > headroomSeconds ? (seconds - headroomSeconds).rounded(.down) : 0
    }
}

// MARK: - SoftwareAtmosRoute & WidePCMLayout

enum SoftwareAtmosRoute: Equatable, Sendable {
    case pcm, compressedEAC3JOC, decodedEAC3JOC(SpatialSpeakerLayout), apac(SpatialSpeakerLayout)
    case pcmBed(SpatialSpeakerLayout), binauralBed(SpatialSpeakerLayout)

    static let jocPeekPacketBudget = 512, jocPeekByteBudget = 24 << 20, jocBoxAttempts = 4

    static func route(
        codecID: AVCodecID, profile: Int32, sampleRate: Int32, channels: Int32, framesPerPacket: Int32,
        isLive: Bool, rendering: ObjectAudioRendering, confirmedJOC: Bool, shapesBed: Bool = false,
        osSupportsAPAC: Bool = ObjectAudioRendering.isAvailable,
        decodesJOC: Bool = SoftwareAtmosRoute.decodesJOCOnThisPlatform,
        routeFormat: @autoclosure () -> SpatialBedFormat = SpatialBedFormat.forCurrentRoute()
    ) -> SoftwareAtmosRoute {
        guard let layout = rendering.layout, !isLive else { return .pcm }
        if codecID == AV_CODEC_ID_EAC3 {
            guard confirmedJOC, channels == 6, sampleRate == 48_000, framesPerPacket == 0 || framesPerPacket == 1536 else { return .pcm }
            return (decodesJOC || shapesBed) && rendering.bedFormat(routeFormat: routeFormat()) == .lpcm ? .decodedEAC3JOC(layout) : .compressedEAC3JOC
        }
        guard osSupportsAPAC,
              let bed = HLSVideoEngine.spatialRenderingLayout(rendering: .apac(layout), codecID: codecID,
                                                              profile: profile, sampleRate: sampleRate) else { return .pcm }
        return rendering.bedFormat(routeFormat: routeFormat()) == .lpcm ? .pcmBed(bed) : .apac(bed)
    }

    static func apacRefusal(codecID: AVCodecID, profile: Int32, sampleRate: Int32, rendering: ObjectAudioRendering,
                            osSupportsAPAC: Bool = ObjectAudioRendering.isAvailable) -> String? {
        guard rendering.layout != nil, codecID == AV_CODEC_ID_TRUEHD || codecID == AV_CODEC_ID_DTS else { return nil }
        guard let source = HLSVideoEngine.objectAudioSource(codecID: codecID, profile: profile) else {
            return codecID == AV_CODEC_ID_TRUEHD ? "TrueHD not marked Atmos (profile=\(profile))" : "DTS is not DTS-HD Master Audio (profile=\(profile))"
        }
        if !source.isBuiltIn { return "\(source.name) not built in (\(source.traitName) trait off)" }
        if !osSupportsAPAC { return "no APAC encoder on this OS" }
        if sampleRate != 0, sampleRate != Int32(ObjectAudioRendering.sampleRate) { return "\(source.name) at \(sampleRate) Hz, rendered at 48 kHz only" }
        return nil
    }

    static var decodesJOCOnThisPlatform: Bool {
        #if os(tvOS)
        true
        #else
        false
        #endif
    }

    var needsAtmosDecoder: Bool {
        switch self {
        case .compressedEAC3JOC, .decodedEAC3JOC: true
        default: false
        }
    }
    var takesAtmosOutputActivator: Bool {
        switch self {
        case .pcm, .binauralBed: false
        default: true
        }
    }
    func takesAtmosOutputActivator(decodesWidePCM: Bool) -> Bool { takesAtmosOutputActivator || (self == .pcm && decodesWidePCM) }
    func carriesShaping(_ shaping: AudioShaping) -> Bool {
        switch self {
        case .pcm, .binauralBed: true
        case .decodedEAC3JOC, .apac, .pcmBed: shaping.shapesBedInPlace
        case .compressedEAC3JOC: false
        }
    }
}

enum WidePCMLayout {
    static let beds: [SpatialSpeakerLayout] = [.l714, .l916]
    static let maxChannels: Int32 = 16, sampleRate = Int32(ObjectAudioRendering.sampleRate)
    static let linearPCMCodecs: [AVCodecID] = [
        AV_CODEC_ID_PCM_S16LE, AV_CODEC_ID_PCM_S16BE, AV_CODEC_ID_PCM_S24LE, AV_CODEC_ID_PCM_S24BE,
        AV_CODEC_ID_PCM_S32LE, AV_CODEC_ID_PCM_S32BE, AV_CODEC_ID_PCM_F32LE, AV_CODEC_ID_PCM_F32BE,
        AV_CODEC_ID_PCM_F64LE, AV_CODEC_ID_PCM_F64BE,
    ]
    enum Verdict: Equatable { case notWide, carried(SpatialSpeakerLayout), refused(String) }

    static func verdict(codecID: AVCodecID, layout: UnsafePointer<AVChannelLayout>, mode: AudioBridgeMode) -> Verdict {
        let count = layout.pointee.nb_channels
        guard count > 8 else { return .notWide }
        let name = avcodec_get_name(codecID).map { String(cString: $0) } ?? "codec \(codecID.rawValue)"
        guard linearPCMCodecs.contains(codecID) else { return .refused("\(name) is not linear PCM") }
        guard layout.pointee.order == AV_CHANNEL_ORDER_NATIVE || layout.pointee.order == AV_CHANNEL_ORDER_CUSTOM else {
            return .refused("the container names no speakers (channel order \(layout.pointee.order.rawValue); Matroska PCM never does, MP4 or MOV with a chnl box does)")
        }
        guard let bed = matchingBed(layout) else {
            return .refused("its \(count) speakers (\(Demuxer.channelLayoutDescription(layout) ?? "?")) are not a 7.1.4 or a 9.1.6 bed with wides")
        }
        guard mode == .lossless else {
            return .refused("a \(bed.rawValue) PCM bed keeps its width only with audioBridgeMode lossless (this load is \(mode.rawValue))")
        }
        return .carried(bed)
    }

    static func bed(codecID: AVCodecID, layout: UnsafePointer<AVChannelLayout>, mode: AudioBridgeMode) -> SpatialSpeakerLayout? {
        if case .carried(let bed) = verdict(codecID: codecID, layout: layout, mode: mode) { return bed }; return nil
    }
    static func carries(codecID: AVCodecID, layout: UnsafePointer<AVChannelLayout>, mode: AudioBridgeMode) -> Bool { bed(codecID: codecID, layout: layout, mode: mode) != nil }
    static func decodesWide(_ codecpar: UnsafeMutablePointer<AVCodecParameters>, shaping: AudioShaping, mode: AudioBridgeMode) -> Bool {
        keepsWidth(under: shaping, sourceChannels: codecpar.pointee.ch_layout.nb_channels) && carries(codecID: codecpar.pointee.codec_id, layout: &codecpar.pointee.ch_layout, mode: mode)
    }
    static func keepsWidth(under shaping: AudioShaping, sourceChannels: Int32) -> Bool { !shaping.isActive || shaping.outputChannels(forSource: sourceChannels) == sourceChannels }
    static func matchingBed(_ layout: UnsafePointer<AVChannelLayout>) -> SpatialSpeakerLayout? {
        let count = Int(layout.pointee.nb_channels), channels = Set(channelsInOrder(layout).map(\.rawValue))
        guard channels.count == count else { return nil }
        return beds.first { $0.channelCount == count && Set($0.speakers.map(\.avChannel.rawValue)) == channels }
    }
    static func outputLayout(for bed: SpatialSpeakerLayout, into layout: inout AVChannelLayout) {
        av_channel_layout_uninit(&layout)
        guard av_channel_layout_custom_init(&layout, Int32(bed.channelCount)) >= 0 else { return }
        for (i, speaker) in bed.speakers.enumerated() { layout.u.map[i].id = speaker.avChannel }
    }
    static func sameSpeakers(_ a: UnsafePointer<AVChannelLayout>, _ b: UnsafePointer<AVChannelLayout>) -> Bool {
        a.pointee.nb_channels == b.pointee.nb_channels && a.pointee.order != AV_CHANNEL_ORDER_UNSPEC
            && b.pointee.order != AV_CHANNEL_ORDER_UNSPEC && Set(channelsInOrder(a).map(\.rawValue)) == Set(channelsInOrder(b).map(\.rawValue))
    }
    static func channelsInOrder(_ layout: UnsafePointer<AVChannelLayout>) -> [AVChannel] {
        (0..<Int(layout.pointee.nb_channels)).map { av_channel_layout_channel_from_index(layout, UInt32($0)) }
    }
}
