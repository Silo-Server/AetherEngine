import CommonCrypto
import Foundation

struct LiveSubtitleRenditionInfo: Equatable, Sendable {
    let name: String, language: String?, isDefault: Bool, isForced: Bool, playlistURL: URL
}

protocol LiveIngestSourceInfo: AnyObject, Sendable {
    var upstreamTargetDuration: Double? { get }
    var closedLiveCadenceSeconds: Double? { get }
    var upstreamSegmentDurationSeconds: Double? { get }
    var joinBacklogSeconds: Double? { get }
    var joinIsSpent: Bool { get }
    var observedLiveCadenceSeconds: Double? { get }
    var companionAudioReader: IOReader? { get }
    var subtitleRenditions: [LiveSubtitleRenditionInfo] { get }
    var credentialOrigin: URL { get }
    var joinWallClock: Date? { get }
    func resolveSegmentFormatHint() -> String?
    var endedAtCarriageSeam: Bool { get }
    func resolveSegmentFormatHint(abortingWhen shouldAbort: () -> Bool) -> String?
    var packedAudioTimestampOffset90k: Int64? { get }
}

enum HLSSegmentDecryptor {
    static func decryptAES128CBC(_ ciphertext: Data, key: Data, iv: Data) -> Data? {
        cbc(ciphertext, key: key, iv: iv, options: CCOptions(kCCOptionPKCS7Padding))
    }
    /// AE#1089: decrypts whole leading 16-byte CBC blocks without stripping padding.
    static func decryptAES128CBCHead(_ ciphertext: Data, key: Data, iv: Data) -> Data? {
        cbc(ciphertext.prefix(ciphertext.count - ciphertext.count % kCCBlockSizeAES128), key: key, iv: iv, options: 0)
    }
    private static func cbc(_ ciphertext: Data, key: Data, iv: Data, options: CCOptions) -> Data? {
        guard key.count == kCCKeySizeAES128, iv.count == kCCBlockSizeAES128,
              !ciphertext.isEmpty, ciphertext.count % kCCBlockSizeAES128 == 0 else { return nil }
        let outCap = ciphertext.count + kCCBlockSizeAES128; var plaintext = Data(count: outCap), decrypted = 0
        let status = plaintext.withUnsafeMutableBytes { outBuf -> CCCryptorStatus in
            ciphertext.withUnsafeBytes { inBuf in
                key.withUnsafeBytes { keyBuf in
                    iv.withUnsafeBytes { ivBuf in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), options,
                                keyBuf.baseAddress, kCCKeySizeAES128, ivBuf.baseAddress,
                                inBuf.baseAddress, ciphertext.count, outBuf.baseAddress, outCap, &decrypted)
                    }
                }
            }
        }
        guard status == CCCryptorStatus(kCCSuccess) else { return nil }
        plaintext.removeSubrange(decrypted..<plaintext.count); return plaintext
    }
}

enum LiveSegmentFormat: Equatable {
    case mpegts, adtsAAC, id3PackedAudio
    static let fragmentedMP4LeadingBoxTypes: Set<String> = ["ftyp", "styp", "moov", "moof", "sidx", "prft", "emsg", "free", "skip"]

    static func classify(_ bytes: Data) -> LiveSegmentFormat? {
        bytes.withUnsafeBytes { raw in
            let b = raw.bindMemory(to: UInt8.self); guard !b.isEmpty else { return nil }
            if b[0] == 0x47 { return .mpegts }
            if b.count >= 2, b[0] == 0xFF, b[1] & 0xF6 == 0xF0 { return .adtsAAC }
            if b.count >= 3, b[0] == 0x49, b[1] == 0x44, b[2] == 0x33 { return .id3PackedAudio }
            return nil
        }
    }
    static func isFragmentedMP4(_ bytes: Data) -> Bool {
        bytes.withUnsafeBytes { raw in
            let b = raw.bindMemory(to: UInt8.self); guard b.count >= 8 else { return false }
            let size = UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3])
            guard size == 0 || size == 1 || size >= 8 else { return false }
            return fragmentedMP4LeadingBoxTypes.contains(String(decoding: UnsafeBufferPointer(rebasing: b[4..<8]), as: UTF8.self))
        }
    }
}

enum PackedAudioID3 {
    static let appleTimestampOwner = "com.apple.streaming.transportStreamTimestamp"

    static func transportStreamTimestamp90k(in segment: Data) -> Int64? {
        segment.withUnsafeBytes { raw in
            let b = raw.bindMemory(to: UInt8.self), count = min(b.count, 4096)
            guard count >= 10, b[0] == 0x49, b[1] == 0x44, b[2] == 0x33 else { return nil }
            let major = b[3], flags = b[5]
            guard (major == 3 || major == 4), flags & 0x80 == 0, let tagSize = syncsafe32(b, count: count, at: 6) else { return nil }
            var pos = 10; let end = min(count, 10 + tagSize)
            if flags & 0x40 != 0 {
                if major == 4 { guard let ext = syncsafe32(b, count: count, at: pos) else { return nil }; pos += max(ext, 6) }
                else { guard pos + 4 <= end else { return nil }; pos += 4 + plain32(b, count: count, at: pos) }
            }
            while pos + 10 <= end {
                if b[pos] == 0 { break }
                let isPriv = b[pos] == 0x50 && b[pos + 1] == 0x52 && b[pos + 2] == 0x49 && b[pos + 3] == 0x56
                let frameSize: Int
                if major == 4 { guard let s = syncsafe32(b, count: count, at: pos + 4) else { return nil }; frameSize = s }
                else { frameSize = plain32(b, count: count, at: pos + 4) }
                let bodyStart = pos + 10; guard frameSize > 0, bodyStart + frameSize <= end else { return nil }
                if isPriv, let ts = appleTimestamp(b, range: bodyStart..<(bodyStart + frameSize)) { return ts }
                pos = bodyStart + frameSize
            }
            return nil
        }
    }
    private static func appleTimestamp(_ b: UnsafeBufferPointer<UInt8>, range: Range<Int>) -> Int64? {
        let slice = UnsafeBufferPointer(rebasing: b[range])
        guard let nul = slice.firstIndex(of: 0), nul + 9 <= slice.count,
              String(decoding: UnsafeBufferPointer(rebasing: slice[..<nul]), as: UTF8.self) == appleTimestampOwner else { return nil }
        var value: UInt64 = 0; for i in (nul + 1)..<(nul + 9) { value = (value << 8) | UInt64(slice[i]) }
        return Int64(value & 0x1_FFFF_FFFF)
    }
    private static func syncsafe32(_ b: UnsafeBufferPointer<UInt8>, count: Int, at i: Int) -> Int? {
        guard i + 4 <= count else { return nil }
        let b0 = b[i], b1 = b[i + 1], b2 = b[i + 2], b3 = b[i + 3]
        guard (b0 | b1 | b2 | b3) & 0x80 == 0 else { return nil }
        return (Int(b0) << 21) | (Int(b1) << 14) | (Int(b2) << 7) | Int(b3)
    }
    private static func plain32(_ b: UnsafeBufferPointer<UInt8>, count: Int, at i: Int) -> Int {
        guard i + 4 <= count else { return 0 }
        return (Int(b[i]) << 24) | (Int(b[i + 1]) << 16) | (Int(b[i + 2]) << 8) | Int(b[i + 3])
    }
}

private enum MPEGTSPMTHeader {
    static let packetSize = 188
    struct Bounds { let streamStart: Int, rawSectionEnd: Int, sectionLength: Int, packetEnd: Int }
    static func parse(_ bytes: UnsafeBufferPointer<UInt8>, packetStart: Int) -> Bounds? {
        guard bytes[packetStart + 1] & 0x40 != 0 else { return nil }
        let adapt = (bytes[packetStart + 3] >> 4) & 0x03; guard adapt == 1 || adapt == 3 else { return nil }
        var payload = packetStart + 4; let packetEnd = packetStart + packetSize
        if adapt == 3 { payload += 1 + Int(bytes[payload]); guard payload < packetEnd else { return nil } }
        payload += 1 + Int(bytes[payload])
        guard payload + 12 <= packetEnd, bytes[payload] == 0x02 else { return nil }
        let sectionLen = (Int(bytes[payload + 1] & 0x0F) << 8) | Int(bytes[payload + 2])
        let progInfoLen = (Int(bytes[payload + 10] & 0x0F) << 8) | Int(bytes[payload + 11])
        return Bounds(streamStart: payload + 12 + progInfoLen, rawSectionEnd: payload + 3 + sectionLen - 4,
                      sectionLength: sectionLen, packetEnd: packetEnd)
    }
}

/// AE#1221: classifies whether a leading MPEG-TS segment's PMT declares any audio stream.
enum TransportStreamAudioPresence {
    enum Verdict: Equatable { case mayCarryAudio, noAudio, inconclusive }
    static let scanLimit = 64 * 1024
    static let nonAudioStreamTypes: Set<UInt8> = [0x01, 0x02, 0x10, 0x15, 0x1B, 0x20, 0x24, 0x42, 0xDB]

    static func classify(_ data: Data) -> Verdict {
        data.withUnsafeBytes { raw -> Verdict in
            let bytes = raw.bindMemory(to: UInt8.self)
            let end = min(bytes.count, scanLimit) / MPEGTSPMTHeader.packetSize * MPEGTSPMTHeader.packetSize
            guard end > 0, bytes[0] == 0x47 else { return .inconclusive }
            var sawSilentPMT = false, packetStart = 0
            while packetStart < end {
                guard bytes[packetStart] == 0x47 else { return .inconclusive }
                if let pmt = MPEGTSPMTHeader.parse(bytes, packetStart: packetStart),
                   pmt.sectionLength >= 13, pmt.rawSectionEnd <= pmt.packetEnd {
                    var stream = pmt.streamStart, sawAny = false, sawPossibleAudio = false
                    while stream + 5 <= pmt.rawSectionEnd {
                        sawAny = true; if !nonAudioStreamTypes.contains(bytes[stream]) { sawPossibleAudio = true }
                        stream += 5 + ((Int(bytes[stream + 3] & 0x0F) << 8) | Int(bytes[stream + 4]))
                    }
                    if stream == pmt.rawSectionEnd { if !sawAny || sawPossibleAudio { return .mayCarryAudio }; sawSilentPMT = true }
                }
                packetStart += MPEGTSPMTHeader.packetSize
            }
            return sawSilentPMT ? .noAudio : .inconclusive
        }
    }
}

/// Zero-copy MPEG-TS PMT probe for HEVC (stream_type 0x24 or 0x06 + registration_descriptor("HEVC"), AE#718).
enum MPEGTransportStreamCodecProbe {
    enum Verdict: Equatable { case hevcInMPEGTS, transportStreamWithoutHEVC, otherCarriage, inconclusive }

    static func classify(_ data: Data) -> Verdict {
        guard !data.isEmpty else { return .inconclusive }
        guard LiveSegmentFormat.classify(data) == .mpegts else { return .otherCarriage }
        return data.withUnsafeBytes { raw -> Verdict in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard bytes.count >= MPEGTSPMTHeader.packetSize else { return .inconclusive }
            var packetStart = 0, sawPMT = false
            while packetStart + MPEGTSPMTHeader.packetSize <= bytes.count {
                guard bytes[packetStart] == 0x47 else { return .otherCarriage }
                if let pmt = MPEGTSPMTHeader.parse(bytes, packetStart: packetStart) {
                    let sectionEnd = min(pmt.packetEnd, pmt.rawSectionEnd); var stream = pmt.streamStart
                    while stream + 5 <= sectionEnd {
                        let type = bytes[stream]; if type == 0x24 { return .hevcInMPEGTS }
                        let descEnd = stream + 5 + ((Int(bytes[stream + 3] & 0x0F) << 8) | Int(bytes[stream + 4]))
                        if type == 0x06, descEnd <= sectionEnd, registersHEVC(bytes, start: stream + 5, end: descEnd) { return .hevcInMPEGTS }
                        stream = descEnd
                    }
                    sawPMT = true
                }
                packetStart += MPEGTSPMTHeader.packetSize
            }
            return sawPMT ? .transportStreamWithoutHEVC : .inconclusive
        }
    }

    private static func registersHEVC(_ b: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Bool {
        var pos = start
        while pos + 2 <= end {
            let len = Int(b[pos + 1]), body = pos + 2; guard body + len <= end else { return false }
            if b[pos] == 0x05, len >= 4, b[body] == 0x48, b[body + 1] == 0x45, b[body + 2] == 0x56, b[body + 3] == 0x43 { return true }
            pos = body + len
        }
        return false
    }
}

enum HLSIngestCore {
    struct BudgetAdmissionTimeoutError: Error { let hasExplicitHostLimit: Bool }
    struct KeyHTTPFailure: Error { let error: HLSIngestError; let retryAfter: TimeInterval? }

    /// Preserves `OriginRequestBudget.QueuePosition` across admission timeout retries and allows
    /// one-step overcommit past learned caps while honoring explicit host concurrency caps.
    struct AdmissionRetry {
        private(set) var position = OriginRequestBudget.QueuePosition(), allowLeafOvercommit = false
        private var startedAt: Date?, attempts = 0
        private let retryBudget: TimeInterval
        init(retryBudget: TimeInterval) { self.retryBudget = retryBudget }

        mutating func waitOrThrow(after admission: BudgetAdmissionTimeoutError, slotWaitOverride: TimeInterval?) async throws {
            if !admission.hasExplicitHostLimit, !allowLeafOvercommit { allowLeafOvercommit = true; return }
            let start = startedAt ?? Date(); startedAt = start; attempts += 1
            let delay = slotWaitOverride.map { min(0.25, max(0.02, $0 * 0.5)) }
                ?? (attempts <= 2 ? 0.25 * Double(attempts) : HLSLiveIngestReader.refusedRefreshRetryInterval)
            guard Date().addingTimeInterval(delay) < start.addingTimeInterval(retryBudget) else { throw URLError(.timedOut) }
            try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
        mutating func reset() { position = OriginRequestBudget.QueuePosition(); startedAt = nil; attempts = 0; allowLeafOvercommit = false }
    }

    /// Unified network + admission retry driver for live playlist refresh, segment, and key loops.
    struct RetryFailure: Error { let error: Error; let status: Int?; let retryAfter: TimeInterval? }
    enum RetryDirective: Error { case retry(RetryFailure), immediate }

    static func retryLoop<T>(
        admissionBudget: TimeInterval, initialNetworkBudget: TimeInterval,
        quickBackoff: Bool, slotWaitOverride: () -> TimeInterval?, afterDelivery: () -> Bool,
        onRetry: ((_ attempts: Int, _ delay: TimeInterval, _ error: Error) -> Void)? = nil,
        attempt: (_ allowLeafOvercommit: Bool, _ position: OriginRequestBudget.QueuePosition, _ attempts: Int, _ elapsed: TimeInterval) async throws -> T
    ) async throws -> T {
        var contention = AdmissionRetry(retryBudget: admissionBudget)
        var netStart: Date?, netBudget = initialNetworkBudget, attempts = 0
        while true {
            try Task.checkCancellation()
            let elapsed = netStart.map { Date().timeIntervalSince($0) } ?? 0
            do {
                return try await attempt(contention.allowLeafOvercommit, contention.position, attempts, elapsed)
            } catch let admission as BudgetAdmissionTimeoutError {
                try await contention.waitOrThrow(after: admission, slotWaitOverride: slotWaitOverride())
            } catch let directive as RetryDirective {
                contention.reset()
                if case .immediate = directive { continue }
                if case .retry(let f) = directive {
                    let start = netStart ?? Date(); netStart = start; attempts += 1
                    let delay = (quickBackoff && attempts <= 2) ? 0.5 * Double(attempts) : HLSLiveIngestReader.retryWait(retryAfter: f.retryAfter)
                    netBudget = max(netBudget, HLSLiveIngestReader.retryBudget(forStatus: f.status, error: f.error, afterDelivery: afterDelivery()))
                    guard Date().addingTimeInterval(delay) < start.addingTimeInterval(netBudget) else { throw f.error }
                    onRetry?(attempts, delay, f.error)
                    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
            }
        }
    }

    static func makeRequest(_ url: URL, headers: [String: String], diagnosticContext: SourceNetworkDiagnostics.Context?) -> URLRequest {
        var req = URLRequest(engineURL: url)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        return SourceNetworkDiagnostics.request(req, context: diagnosticContext)
    }

    static func parsePlaylistResponse(data: Data, response: URLResponse, fallbackURL: URL, nonUTF8Reason: String) throws -> (HLSPlaylist, URL) {
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200..<300).contains(status) else { throw HLSIngestError.playlistUnreachable(status: status) }
        guard let text = String(data: data, encoding: .utf8) else { throw HLSIngestError.playlistInvalid(reason: nonUTF8Reason) }
        return (try HLSPlaylistParser.parse(text), response.url ?? fallbackURL)
    }

    static func fetchPlaylist(
        _ url: URL, headers: [String: String], session: URLSession, limit: Int,
        diagnosticContext: SourceNetworkDiagnostics.Context?, nonUTF8Reason: String = "playlist is not bounded UTF-8"
    ) async throws -> (HLSPlaylist, URL) {
        let (data, response) = try await BoundedPlaylistFetch.data(
            for: makeRequest(url, headers: headers, diagnosticContext: diagnosticContext), session: session, limit: limit)
        return try parsePlaylistResponse(data: data, response: response, fallbackURL: url, nonUTF8Reason: nonUTF8Reason)
    }

    static func fetchKey(_ url: URL, headers: [String: String], session: URLSession, diagnosticContext: SourceNetworkDiagnostics.Context?) async throws -> Data {
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await BoundedFetch.data(
                for: makeRequest(url, headers: headers, diagnosticContext: diagnosticContext),
                session: session, limit: BoundedFetch.keyLimit, role: .hlsKey)
        } catch is BoundedFetch.Exceeded {
            throw HLSIngestError.segmentDecryptFailed(reason: "key exceeds \(BoundedFetch.keyLimit) bytes")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200..<300).contains(status) else { throw HLSIngestError.playlistUnreachable(status: status) }
        guard data.count == kCCKeySizeAES128 else { throw HLSIngestError.segmentDecryptFailed(reason: "key length \(data.count) != 16") }
        return data
    }
}
