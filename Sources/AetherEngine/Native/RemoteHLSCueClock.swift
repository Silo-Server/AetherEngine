import AVFoundation
import Foundation

/// AE#616: measures item-time vs presented-frame offset on `nativeRemoteHLS` using injected WebVTT cues.
struct RemoteHLSCueClock {
    static let plausibleOffsets: ClosedRange<Double> = -2.0...30.0
    private(set) var offset: Double?
    private(set) var isMeasuredSinceJump = false
    private var startsByText: [String: [Double]] = [:]
    private var presented: Set<String> = []
    private var skipNextDelivery = true

    var hasCues: Bool { !startsByText.isEmpty }

    mutating func setCues(_ cues: [(start: Double, text: String)]) {
        var index: [String: [Double]] = [:]
        for cue in cues {
            let key = Self.normalize(cue.text)
            guard !key.isEmpty else { continue }
            index[key, default: []].append(cue.start)
        }
        startsByText = index
    }

    mutating func noteTimeJump() {
        presented = []; skipNextDelivery = true; isMeasuredSinceJump = false
    }

    mutating func observe(strings: [String], itemTime: Double) -> Double? {
        let now = Set(strings.map(Self.normalize).filter { !$0.isEmpty })
        let appeared = now.subtracting(presented)
        presented = now
        if skipNextDelivery { skipNextDelivery = false; return nil }
        guard !appeared.isEmpty else { return nil }
        var unique: Double? = nil, ambiguous: [Double] = []
        for text in appeared {
            let candidates = (startsByText[text] ?? []).map { itemTime - $0 }.filter { Self.plausibleOffsets.contains($0) }
            if candidates.count == 1 { unique = candidates[0]; break }
            ambiguous.append(contentsOf: candidates)
        }
        let reference = offset ?? 0
        guard let measured = unique ?? ambiguous.min(by: { abs($0 - reference) < abs($1 - reference) }) else { return nil }
        offset = measured; isMeasuredSinceJump = true
        return measured
    }

    static func normalize(_ text: String) -> String {
        let sanitized = MovTextSampleBuilder.sanitize(text)
        var s = "", rest = sanitized[...]
        while let open = rest.firstIndex(of: "<"), let close = rest[open...].firstIndex(of: ">") {
            s.append(contentsOf: rest[..<open])
            rest = rest[rest.index(after: close)...]
        }
        s.append(contentsOf: rest)
        s = s.replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
        return s.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    }
}

/// Feeds `RemoteHLSCueClock` from a non-suppressing `AVPlayerItemLegibleOutput`.
@MainActor
final class RemoteHLSCueClockObserver: NSObject, AVPlayerItemLegibleOutputPushDelegate {
    private let output = AVPlayerItemLegibleOutput()
    private weak var item: AVPlayerItem?
    private let provider: RemoteHLSSubtitleProvider
    private var clock = RemoteHLSCueClock()
    private var jumpObserver: NSObjectProtocol?
    private let onOffset: @MainActor (Double) -> Void
    private let onTimeJump: @MainActor () -> Void

    init(item: AVPlayerItem, provider: RemoteHLSSubtitleProvider,
         onOffset: @escaping @MainActor (Double) -> Void,
         onTimeJump: @escaping @MainActor () -> Void) {
        self.item = item; self.provider = provider
        self.onOffset = onOffset; self.onTimeJump = onTimeJump
        super.init()
        output.suppressesPlayerRendering = false
        output.advanceIntervalForDelegateInvocation = 0
        output.setDelegate(self, queue: .main)
        item.add(output)
        jumpObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.timeJumpedNotification, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.clock.noteTimeJump(); self.onTimeJump()
            }
        }
    }

    func detach() {
        if let jumpObserver { NotificationCenter.default.removeObserver(jumpObserver) }
        jumpObserver = nil
        output.setDelegate(nil, queue: nil)
        item?.remove(output); item = nil
    }

    nonisolated func legibleOutput(_ output: AVPlayerItemLegibleOutput,
                                   didOutputAttributedStrings strings: [NSAttributedString],
                                   nativeSampleBuffers nativeSamples: [Any],
                                   forItemTime itemTime: CMTime) {
        let texts = strings.map(\.string), seconds = itemTime.seconds
        guard seconds.isFinite else { return }
        MainActor.assumeIsolated { self.deliver(texts: texts, itemTime: seconds) }
    }

    private func deliver(texts: [String], itemTime: Double) {
        if !clock.hasCues, provider.isFillFinished { clock.setCues(provider.allCueStarts()) }
        guard clock.hasCues else { return }
        let previous = clock.offset
        guard let offset = clock.observe(strings: texts, itemTime: itemTime) else { return }
        if previous == nil || abs(offset - (previous ?? 0)) >= 0.05 {
            EngineLog.emitLazy(
                "[AetherEngine] AE#616: item time leads the presented frame by \(String(format: "%.3f", offset))s "
                + "(was \(previous.map { String(format: "%.3f", $0) } ?? "unmeasured")), "
                + "measured at item \(String(format: "%.3f", itemTime))s", category: .engine)
        }
        onOffset(offset)
    }
}
