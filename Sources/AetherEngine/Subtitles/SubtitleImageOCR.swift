import CoreGraphics
import Foundation
import Vision
import os

/// On-device Vision recognition of bitmap subtitles (PGS / DVB / DVD) on one persistent serial utility queue.
enum SubtitleImageOCR {
    private static let executor = Executor()
    private nonisolated(unsafe) static let deviceRGB = CGColorSpaceCreateDeviceRGB()
    private nonisolated(unsafe) static let opaqueBlack = CGColor(red: 0, green: 0, blue: 0, alpha: 1)

    struct Observation: Sendable { let text: String, confidence: Float, visionBox: CGRect }

    nonisolated static func recognizedLines(_ observations: [Observation]) -> [SubtitleRecognizedText.Line] {
        let pieces = observations
            .map { Observation(text: $0.text.trimmingCharacters(in: .whitespacesAndNewlines), confidence: $0.confidence, visionBox: $0.visionBox) }
            .filter { !$0.text.isEmpty }.sorted { $0.visionBox.midY > $1.visionBox.midY }
        var groups: [[Observation]] = []
        for piece in pieces {
            if let last = groups.indices.last,
               groups[last].contains(where: { min($0.visionBox.maxY, piece.visionBox.maxY)
                   - max($0.visionBox.minY, piece.visionBox.minY) >= 0.5 * min($0.visionBox.height, piece.visionBox.height) }) {
                groups[last].append(piece)
            } else { groups.append([piece]) }
        }
        return groups.map { group in
            let ordered = group.sorted { $0.visionBox.minX < $1.visionBox.minX }
            let box = ordered.dropFirst().reduce(ordered[0].visionBox) { $0.union($1.visionBox) }
            return SubtitleRecognizedText.Line(
                text: ordered.map(\.text).joined(separator: " "), confidence: ordered.map(\.confidence).min() ?? 0,
                boundingBox: CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height))
        }
    }

    nonisolated static func recognitionLanguage(forTrackLanguage tag: String?) -> String? {
        guard let raw = tag?.trimmingCharacters(in: .whitespaces).lowercased(), !raw.isEmpty else { return nil }
        if let set = AetherEngine.languageSynonyms.first(where: { $0.contains(raw) }),
           let two = set.first(where: { $0.count == 2 }) { return two }
        return Locale.LanguageCode(raw).identifier(.alpha2) ?? raw
    }

    nonisolated static func flattenedOntoBlack(_ image: CGImage) -> CGImage? {
        let w = image.width, h = image.height
        guard w > 0, h > 0, let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                                space: deviceRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.setFillColor(opaqueBlack); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h)); return ctx.makeImage()
    }

    nonisolated static func recognizeText(
        in image: CGImage, language: String?,
        recognition: @escaping @Sendable (CGImage, String?) -> String? = recognizeSynchronously
    ) async -> String? { await executor.run { recognition(image, language) } }

    nonisolated static func recognizeDetailed(
        in image: CGImage, language: String?,
        recognition: @escaping @Sendable (CGImage, String?) -> SubtitleRecognizedText = recognizeDetailedSynchronously
    ) async -> SubtitleRecognizedText? { await executor.run { recognition(image, language) } }

    private nonisolated static func recognizeSynchronously(_ image: CGImage, language: String?) -> String? {
        recognizeDetailedSynchronously(image, language: language).text
    }

    nonisolated static func recognizeDetailedSynchronously(_ image: CGImage, language: String?) -> SubtitleRecognizedText {
        guard let flat = flattenedOntoBlack(image) else {
            return SubtitleRecognizedText(lines: [], language: nil, level: accurateIsUnavailable ? .fast : .accurate)
        }
        if !accurateIsUnavailable, let read = recognize(flat, at: .accurate, language: language) {
            return SubtitleRecognizedText(lines: recognizedLines(read.observations), language: read.pinned, level: .accurate)
        }
        markAccurateUnavailable()
        guard let read = recognize(flat, at: .fast, language: language) else {
            return SubtitleRecognizedText(lines: [], language: nil, level: .fast)
        }
        return SubtitleRecognizedText(lines: recognizedLines(read.observations), language: read.pinned, level: .fast)
    }

    private nonisolated static func supportedLanguages(
        for level: VNRequestTextRecognitionLevel, request: VNRecognizeTextRequest
    ) -> [(raw: String, lower: String)] {
        let isAccurate = (level == .accurate)
        if let cached = state.withLock({ isAccurate ? $0.supportedAccurate : $0.supportedFast }) { return cached }
        guard let list = try? request.supportedRecognitionLanguages() else { return [] }
        let entries = list.map { (raw: $0, lower: $0.lowercased()) }
        state.withLock { if isAccurate { $0.supportedAccurate = entries } else { $0.supportedFast = entries } }
        return entries
    }

    private nonisolated static func recognize(_ image: CGImage, at level: VNRequestTextRecognitionLevel,
                                              language: String?) -> (observations: [Observation], pinned: String?)? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = level; request.usesLanguageCorrection = true
        var pinned: String?
        if let language, let match = supportedLanguages(for: level, request: request).first(where: {
            $0.lower == language || $0.lower.hasPrefix(language + "-")
        }) { request.recognitionLanguages = [match.raw]; pinned = language }
        do { try VNImageRequestHandler(cgImage: image, options: [:]).perform([request]) }
        catch { logFailureOnce("Vision \(level == .accurate ? "accurate" : "fast") perform failed: \(error)"); return nil }
        let obs = (request.results ?? []).compactMap { o -> Observation? in
            o.topCandidates(1).first.map { Observation(text: $0.string, confidence: $0.confidence, visionBox: o.boundingBox) }
        }
        return (obs, pinned)
    }

    nonisolated static func appendRecognized(
        cues: [SubtitleCue], language trackLanguage: String?, to store: NativeSubtitleCueStore,
        recognition: @escaping @Sendable (CGImage, String?) -> String? = recognizeSynchronously
    ) async {
        let language = recognitionLanguage(forTrackLanguage: trackLanguage)
        var out: [SubtitleCue] = []
        for cue in cues {
            if Task.isCancelled { break }
            switch cue.body {
            case .image(let image):
                if let text = await recognizeText(in: image.cgImage, language: language, recognition: recognition) {
                    out.append(cue.with(body: .text(text)))
                }
            case .text, .richText: out.append(cue)
            }
        }
        if !out.isEmpty { store.appendCues(out) }
    }

    /// Serial admission onto one persistent utility `DispatchQueue` (never blocks Swift's cooperative pool).
    actor Executor {
        private struct Waiter { let id: UUID, continuation: CheckedContinuation<Bool, Never> }
        private let queue = DispatchQueue(label: "com.aetherengine.subtitle.ocr", qos: .utility)
        private var busy = false, waiting: [Waiter] = []
        var pendingCount: Int { waiting.count }

        func run<Result: Sendable>(_ recognition: @escaping @Sendable () -> Result?) async -> Result? {
            guard await acquire() else { return nil }
            guard !Task.isCancelled else { release(); return nil }
            let queue = self.queue
            let result = await withCheckedContinuation { continuation in
                queue.async { continuation.resume(returning: autoreleasepool(invoking: recognition)) }
            }
            release(); return result
        }

        private func acquire() async -> Bool {
            let id = UUID()
            return await withTaskCancellationHandler {
                guard !Task.isCancelled else { return false }
                if !busy { busy = true; return true }
                return await withCheckedContinuation { waiting.append(Waiter(id: id, continuation: $0)) }
            } onCancel: { Task { await self.cancel(id) } }
        }

        private func cancel(_ id: UUID) {
            guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
            waiting.remove(at: index).continuation.resume(returning: false)
        }

        private func release() {
            if waiting.isEmpty { busy = false } else { waiting.removeFirst().continuation.resume(returning: true) }
        }
    }

    private struct SharedState: Sendable {
        var loggedFailure = false, accurateFailed = false
        var supportedAccurate: [(raw: String, lower: String)]?, supportedFast: [(raw: String, lower: String)]?
    }

    private static let state = OSAllocatedUnfairLock(initialState: SharedState())
    private nonisolated static var accurateIsUnavailable: Bool { state.withLock { $0.accurateFailed } }
    private nonisolated static func markAccurateUnavailable() { state.withLock { $0.accurateFailed = true } }
    nonisolated static func setAccurateUnavailableForTesting(_ unavailable: Bool) { state.withLock { $0.accurateFailed = unavailable } }

    private nonisolated static func logFailureOnce(_ reason: String) {
        if state.withLock({ let first = !$0.loggedFailure; $0.loggedFailure = true; return first }) {
            EngineLog.emit("[SubtitleOCR] degraded: \(reason)", category: .engine)
        }
    }
}

struct SubtitleOCRPendingState: Sendable {
    static let expiryMarginSeconds: Double = 2.0
    private var pending: [SubtitleCue] = []

    mutating func consume(eventPts: Double, cues: [SubtitleCue], trimAt: Double?) -> [SubtitleCue] {
        let closeAt = trimAt ?? eventPts
        var closed: [SubtitleCue] = [], kept: [SubtitleCue] = []
        for cue in pending {
            if cue.startTime < closeAt { closed.append(cue.with(endTime: min(cue.endTime, closeAt))) } else { kept.append(cue) }
        }
        pending = kept + cues.filter { if case .image = $0.body { true } else { false } }
        return closed
    }

    mutating func expired(asOf playhead: Double) -> [SubtitleCue] {
        var closed: [SubtitleCue] = []
        pending.removeAll { cue in
            guard playhead > cue.endTime + Self.expiryMarginSeconds else { return false }
            closed.append(cue); return true
        }
        return closed
    }
}
