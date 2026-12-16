import Foundation
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

/// Bounds (and optional track override) for `AetherEngine.probeDetectingAtmos`'s bounded E-AC-3 JOC decode pass.
public struct AtmosDetectionOptions: Sendable, Equatable {
    /// Explicit AVStream index (`TrackInfo.id`) to test, or `nil` for the demuxer's default audio stream.
    public var targetTrackID: Int?
    /// Maximum packets offered to the decoder. Default 64.
    public var maxPackets: Int
    /// Maximum cumulative packet bytes offered to the decoder. Default 8 MiB.
    public var maxBytes: Int64
    /// Soft wall-clock budget checked between packet reads. Default 2 seconds.
    public var timeBudget: TimeInterval

    public init(targetTrackID: Int? = nil, maxPackets: Int = 64, maxBytes: Int64 = 8 * 1024 * 1024, timeBudget: TimeInterval = 2.0) {
        self.targetTrackID = targetTrackID; self.maxPackets = maxPackets; self.maxBytes = maxBytes; self.timeBudget = timeBudget
    }
}

struct AtmosDetectionOutcome: Sendable, Equatable {
    enum StopReason: Sendable, Equatable { case noAudioTrack, notEAC3, decoderOpenFailed, frameDecoded, packetCap, byteCap, timeCap, demuxEOF, demuxError }
    let stopReason: StopReason, packetsRead: Int, bytesRead: Int64, decodedProfile: Int32?
    var confirmedAtmos: Bool { stopReason == .frameDecoded && decodedProfile == Self.eac3JOCProfile }
    static let eac3JOCProfile: Int32 = 30
}

struct TrueHDAtmosDetectionOutcome: Sendable, Equatable {
    let verdict: TrueHDAtmosVerdict, stopReason: AtmosDetectionOutcome.StopReason, packetsRead: Int, bytesRead: Int64
}

extension AetherEngine {
    nonisolated static let foreignPacketFuseMultiplier = 8
    nonisolated static let atmosProbeFlushSeekTimeout: TimeInterval = 5
    nonisolated static let probeRewindSeekTimeout: TimeInterval = 5

    nonisolated static func atmosDecodeCapReached(packetsRead: Int, bytesRead: Int64, elapsed: TimeInterval,
                                                  options: AtmosDetectionOptions) -> AtmosDetectionOutcome.StopReason? {
        packetsRead >= options.maxPackets ? .packetCap : bytesRead >= options.maxBytes ? .byteCap : elapsed >= options.timeBudget ? .timeCap : nil
    }

    nonisolated static func atmosDecodeTargetIndex(options: AtmosDetectionOptions, defaultAudioStreamIndex: Int32) -> Int32 {
        options.targetTrackID.map { Int32(exactly: $0) ?? -1 } ?? defaultAudioStreamIndex
    }

    nonisolated static func atmosInputByteBudget(maxBytes: Int64) -> Int64 {
        let (p, ov) = max(0, maxBytes).multipliedReportingOverflow(by: 16)
        return ov ? .max : max(p, 64 * 1024 * 1024)
    }

    nonisolated static func atmosForeignPacketFuse(maxPackets: Int) -> Int {
        let (p, ov) = maxPackets.multipliedReportingOverflow(by: foreignPacketFuseMultiplier)
        return ov ? .max : p
    }

    private nonisolated static func scanBoundedAudioPackets(
        demuxer: Demuxer, targetIndex: Int32, options: AtmosDetectionOptions, checkTimeAfterRead: Bool, requiresPayload: Bool = false,
        handle: (UnsafeMutablePointer<AVPacket>) -> Bool
    ) -> (stopReason: AtmosDetectionOutcome.StopReason, packetsRead: Int, bytesRead: Int64) {
        let start = DispatchTime.now(), fuse = Self.atmosForeignPacketFuse(maxPackets: options.maxPackets)
        func elapsed() -> TimeInterval { Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e9 }
        var packetsRead = 0, bytesRead: Int64 = 0, packetsSeen = 0

        demuxer.discardAllStreamsExcept([targetIndex])
        demuxer.beginInputByteBudget(Self.atmosInputByteBudget(maxBytes: options.maxBytes))
        defer { demuxer.endInputByteBudget() }

        while true {
            if let cap = Self.atmosDecodeCapReached(packetsRead: packetsRead, bytesRead: bytesRead, elapsed: elapsed(), options: options) {
                return (cap, packetsRead, bytesRead)
            }
            let packet: UnsafeMutablePointer<AVPacket>?
            do { packet = try demuxer.readPacket() } catch { return (demuxer.inputByteBudgetExhausted ? .byteCap : .demuxError, packetsRead, bytesRead) }
            guard let pkt = packet else { return (demuxer.inputByteBudgetExhausted ? .byteCap : .demuxEOF, packetsRead, bytesRead) }
            defer { av_packet_unref(pkt); av_packet_free_safe(pkt) }
            if checkTimeAfterRead, elapsed() >= options.timeBudget { return (.timeCap, packetsRead, bytesRead) }
            packetsSeen += 1
            if pkt.pointee.stream_index == targetIndex,
               !requiresPayload || (pkt.pointee.data != nil && pkt.pointee.size > 0) {
                guard Int64(pkt.pointee.size) <= options.maxBytes - bytesRead else { return (.byteCap, packetsRead, bytesRead) }
                packetsRead += 1; bytesRead += Int64(pkt.pointee.size)
                if handle(pkt) { return (.frameDecoded, packetsRead, bytesRead) }
            }
            if packetsSeen >= fuse { return (.packetCap, packetsRead, bytesRead) }
        }
    }

    nonisolated static func detectAtmos(demuxer: Demuxer, targetIndex: Int32, options: AtmosDetectionOptions) -> AtmosDetectionOutcome {
        guard targetIndex >= 0, let par = demuxer.stream(at: targetIndex)?.pointee.codecpar, par.pointee.codec_type == AVMEDIA_TYPE_AUDIO else {
            return AtmosDetectionOutcome(stopReason: .noAudioTrack, packetsRead: 0, bytesRead: 0, decodedProfile: nil)
        }
        guard par.pointee.codec_id == AV_CODEC_ID_EAC3 else {
            return AtmosDetectionOutcome(stopReason: .notEAC3, packetsRead: 0, bytesRead: 0, decodedProfile: nil)
        }
        let session = AudioCodecSession(); defer { session.close() }
        guard let ctx = try? session.open(codecpar: par, useAudioOptions: false) else {
            return AtmosDetectionOutcome(stopReason: .decoderOpenFailed, packetsRead: 0, bytesRead: 0, decodedProfile: nil)
        }
        var framesDecoded = 0, lastProfile: Int32?
        let scan = scanBoundedAudioPackets(demuxer: demuxer, targetIndex: targetIndex, options: options, checkTimeAfterRead: true) { pkt in
            var confirmed = false
            if session.sendPacket(pkt) >= 0 {
                session.receiveFrames { _ in
                    framesDecoded += 1
                    if !confirmed { lastProfile = ctx.pointee.profile; if lastProfile == AtmosDetectionOutcome.eac3JOCProfile { confirmed = true } }
                }
            }
            return confirmed
        }
        return framesDecoded > 0
            ? AtmosDetectionOutcome(stopReason: .frameDecoded, packetsRead: scan.packetsRead, bytesRead: scan.bytesRead, decodedProfile: lastProfile)
            : AtmosDetectionOutcome(stopReason: scan.stopReason, packetsRead: scan.packetsRead, bytesRead: scan.bytesRead, decodedProfile: nil)
    }

    nonisolated static func detectTrueHDAtmos(demuxer: Demuxer, targetIndex: Int32, options: AtmosDetectionOptions) -> TrueHDAtmosDetectionOutcome {
        guard targetIndex >= 0, let par = demuxer.stream(at: targetIndex)?.pointee.codecpar, par.pointee.codec_type == AVMEDIA_TYPE_AUDIO else {
            return TrueHDAtmosDetectionOutcome(verdict: .unsettled, stopReason: .noAudioTrack, packetsRead: 0, bytesRead: 0)
        }
        guard par.pointee.codec_id == AV_CODEC_ID_TRUEHD else {
            return TrueHDAtmosDetectionOutcome(verdict: .unsettled, stopReason: .notEAC3, packetsRead: 0, bytesRead: 0)
        }
        var verdict: TrueHDAtmosVerdict = .unsettled
        let scan = scanBoundedAudioPackets(demuxer: demuxer, targetIndex: targetIndex, options: options, checkTimeAfterRead: false, requiresPayload: true) { pkt in
            guard let data = pkt.pointee.data, pkt.pointee.size > 0,
                  let isAtmos = TrueHDMajorSync.isAtmos(UnsafeRawBufferPointer(start: data, count: Int(pkt.pointee.size))) else { return false }
            verdict = isAtmos ? .atmos : .noAtmos; return true
        }
        return TrueHDAtmosDetectionOutcome(verdict: verdict, stopReason: scan.stopReason, packetsRead: scan.packetsRead, bytesRead: scan.bytesRead)
    }

    nonisolated static func enrichTrueHDAtmos(base: SourceProbe, trackID: Int, verdict: TrueHDAtmosVerdict) -> SourceProbe {
        var probe = base
        probe.audioTracks = base.audioTracks.map { t in
            guard t.id == trackID else { return t }
            var s = t; s.trueHDAtmos = verdict; if verdict == .atmos { s.profile = trueHDAtmosProfileName }; return s
        }
        return probe
    }

    // MARK: - Background Atmos Confirmation Worker (#214)

    nonisolated static func atmosConfirmationCandidates(in tracks: [TrackInfo]) -> [Int32] {
        tracks.compactMap { t in
            guard t.codec.lowercased() == "eac3", !t.isAtmos, !t.isExternal, let idx = Int32(exactly: t.id), idx >= 0 else { return nil }
            return idx
        }
    }

    func applyConfirmedAtmos() {
        let confirmed = atmosLedger.confirmed(source: trackLedgerSource, title: ledgerDiscTitleID)
        if !confirmed.isEmpty { audioTracks = Self.applyingConfirmedAtmos(to: audioTracks, confirmed: confirmed) }
    }

    nonisolated static func applyingConfirmedAtmos(to tracks: [TrackInfo], confirmed: Set<Int32>) -> [TrackInfo] {
        guard !confirmed.isEmpty else { return tracks }
        return tracks.map { t in
            guard let idx = Int32(exactly: t.id), confirmed.contains(idx), !t.isAtmos else { return t }
            var f = t; f.isAtmos = true; return f
        }
    }

    func startAtmosConfirmation() {
        cancelAtmosConfirmation()
        guard loadedOptions.confirmAtmos, !isLive, let url = loadedURL, let source = trackLedgerSource else { return }
        if let reason = Self.atmosConfirmationDeclineReason(
            originSerial: !isCustomSource && OriginRequestBudget.shared.requiresSerialRequests(url),
            sequentialOrigin: loadedOptions.sequentialOrigin, heldSourceConnection: loadedOptions.heldSourceConnection
        ) { EngineLog.emitLazy("[AtmosConfirmation] skipped: \(reason); isAtmos stays the pre-decode guess", category: .engine); return }
        atmosLedger.adopt(source: source); applyConfirmedTrackFlags()
        let candidates = Self.atmosConfirmationCandidates(in: audioTracks)
        guard !candidates.isEmpty, (!isCustomSource || Self.canForkCustomReader(customReader)) else { return }

        let headers = loadedOptions.httpHeaders, hint = customFormatHint, ps = loadedOptions.probesize
        let mad = loadedOptions.maxAnalyzeDuration, dec = loadedOptions.decryption
        let budgetURL = isCustomSource ? nil : url, titleID = ledgerDiscTitleID
        atmosConfirmationTask = BlockingWork.detached(priority: .utility) { [weak self] in
            await self?.runAtmosConfirmation(url: url, budgetURL: budgetURL, source: source, selectTitleID: titleID, formatHint: hint,
                                             headers: headers, callerProbesize: ps, callerMaxAnalyzeDuration: mad, decryption: dec, candidates: candidates)
        }
    }

    nonisolated static func atmosConfirmationDeclineReason(originSerial: Bool, sequentialOrigin: Bool, heldSourceConnection: Bool) -> String? {
        originSerial ? "the origin is limited to one request at a time (#377)" : sequentialOrigin ? "sequentialOrigin" : heldSourceConnection ? "heldSourceConnection" : nil
    }

    nonisolated static func canForkCustomReader(_ reader: IOReader?) -> Bool {
        guard let probe = reader?.makeIndependentReader() else { return false }
        probe.close(); return true
    }

    func cancelAtmosConfirmation() {
        atmosConfirmationTask?.cancel(); atmosConfirmationTask = nil
        atmosConfirmationDemuxer?.markClosed(); atmosConfirmationDemuxer = nil
    }

    nonisolated static func atmosConfirmationSummary(scanned: Int, of total: Int, confirmed: [Int32], stopReason: String?) -> String {
        let joc = confirmed.isEmpty ? "none" : confirmed.map(String.init).joined(separator: ", ")
        return stopReason.map { "[AtmosConfirmation] stopped (\($0)) after \(scanned) of \(total) E-AC-3 track(s), confirmed JOC on \(joc)" }
            ?? "[AtmosConfirmation] scanned \(total) E-AC-3 track(s), confirmed JOC on \(joc)"
    }

    nonisolated private func runAtmosConfirmation(
        url: URL, budgetURL: URL?, source: String, selectTitleID: Int?, formatHint: String?, headers: [String: String],
        callerProbesize: Int64?, callerMaxAnalyzeDuration: Int64?, decryption: ClearKeyDecryption?, candidates: [Int32]
    ) async {
        var confirmed: [Int32] = [], scanned = 0, stopReason: String?
        for index in candidates {
            if Task.isCancelled { stopReason = "cancelled"; break }
            if let budgetURL, OriginRequestBudget.shared.requiresSerialRequests(budgetURL) { stopReason = "the origin dropped to one request at a time"; break }
            if await confirmAtmosForOneTrack(url: url, selectTitleID: selectTitleID, formatHint: formatHint, headers: headers,
                                             callerProbesize: callerProbesize, callerMaxAnalyzeDuration: callerMaxAnalyzeDuration,
                                             decryption: decryption, targetIndex: index) {
                confirmed.append(index)
                await MainActor.run { [weak self] in
                    guard let self, self.trackLedgerSource == source, self.ledgerDiscTitleID == selectTitleID else { return }
                    self.atmosLedger.insert(index, source: source, title: selectTitleID); self.applyConfirmedTrackFlags()
                }
            }
            scanned += 1
        }
        if stopReason == nil, Task.isCancelled { stopReason = "cancelled" }
        EngineLog.emitLazy(Self.atmosConfirmationSummary(scanned: scanned, of: candidates.count, confirmed: confirmed, stopReason: stopReason), category: .engine)
    }

    nonisolated private func confirmAtmosForOneTrack(
        url: URL, selectTitleID: Int?, formatHint: String?, headers: [String: String],
        callerProbesize: Int64?, callerMaxAnalyzeDuration: Int64?, decryption: ClearKeyDecryption?, targetIndex: Int32
    ) async -> Bool {
        let reader: IOReader? = await MainActor.run { [weak self] in self?.isCustomSource == true ? self?.customReader?.makeIndependentReader() : nil }
        let demuxer = Demuxer()
        guard await MainActor.run(body: { [weak self] in guard !Task.isCancelled, let self else { return false }; self.atmosConfirmationDemuxer = demuxer; return true }) else {
            reader?.close(); return false
        }
        defer {
            demuxer.close(); reader?.close()
            Task { @MainActor [weak self, weak demuxer] in if let self, let demuxer, self.atmosConfirmationDemuxer === demuxer { self.atmosConfirmationDemuxer = nil } }
        }
        guard Self.openAtmosConfirmationDemuxer(demuxer, url: url, reader: reader, formatHint: formatHint, headers: headers,
                                                callerProbesize: callerProbesize, callerMaxAnalyzeDuration: callerMaxAnalyzeDuration,
                                                selectTitleID: selectTitleID, decryption: decryption), !Task.isCancelled else { return false }
        return Self.detectAtmos(demuxer: demuxer, targetIndex: targetIndex, options: AtmosDetectionOptions()).confirmedAtmos
    }

    nonisolated static func openAtmosConfirmationDemuxer(
        _ demuxer: Demuxer, url: URL, reader: IOReader?, formatHint: String?, headers: [String: String],
        callerProbesize: Int64?, callerMaxAnalyzeDuration: Int64?, selectTitleID: Int? = nil, decryption: ClearKeyDecryption? = nil
    ) -> Bool {
        let profile = DemuxerOpenProfile.atmosConfirmationDemuxer(callerProbesize: callerProbesize, callerMaxAnalyzeDuration: callerMaxAnalyzeDuration).withDecryption(decryption)
        do {
            if let reader { try demuxer.open(reader: reader, formatHint: formatHint, profile: profile, selectTitleID: selectTitleID) }
            else { try demuxer.open(url: url, extraHeaders: headers, profile: profile, selectTitleID: selectTitleID) }
            return true
        } catch { return false }
    }
}
