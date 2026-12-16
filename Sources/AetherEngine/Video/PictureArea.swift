import CoreGraphics
import Foundation

/// Normalized picture rect (0...1, origin top-left) inside a raster that may carry baked-in bars.
public struct PictureArea: Sendable, Equatable, Codable {
    public var rect: CGRect
    public var snappedRatio: Double?

    public init(rect: CGRect, snappedRatio: Double? = nil) {
        self.rect = rect
        self.snappedRatio = snappedRatio
    }

    public static let fullFrame = PictureArea(rect: CGRect(x: 0, y: 0, width: 1, height: 1))
    static let fullFrameTolerance: CGFloat = 0.005

    public var isFullFrame: Bool {
        let t = Self.fullFrameTolerance
        return rect.minX <= t && rect.minY <= t && rect.maxX >= 1 - t && rect.maxY >= 1 - t
    }
}

/// Normalized picture area measured from one decoded frame.
public struct PictureAreaReading: Sendable, Equatable {
    public let rect: CGRect
    public init(rect: CGRect) { self.rect = rect }
}

/// Conservative bar detector (Sodalite#118): drops dark frames and combines readings by union so
/// wider passages (e.g. IMAX) only ever shrink zoom.
public enum PictureAreaDetector {
    public static let darkThreshold: Double = 0.08
    public static let pictureShare: Double = 0.02
    public static let minimumPictureLuma: Double = 0.06
    public static let minimumPictureExtent: Double = 0.3
    public static let minimumUsableFrames = 5
    public static let snapTolerance: Double = 0.02
    /// Max inward snap in frame units (~1.4 rows at height 270) so rounding never crops real picture.
    public static let maximumInwardSnap: CGFloat = 0.005
    public static let snapRatios: [Double] = [4.0 / 3.0, 1.66, 1.78, 1.85, 2.00, 2.20, 2.35, 2.39, 2.40]
    public static let analysisWidth = 480

    public static func reading(of image: CGImage) -> PictureAreaReading? {
        guard let luma = GrayFrame(image: image, maxWidth: analysisWidth) else { return nil }
        let w = luma.width, h = luma.height
        let limit = UInt8(min(255, (darkThreshold * 255).rounded()))
        let rowNeed = Int(Double(w) * pictureShare)

        var top = -1, bottom = -1
        for y in 0..<h where luma.countAbove(limit, row: y) > rowNeed {
            if top < 0 { top = y }
            bottom = y
        }
        guard top >= 0 else { return nil }

        let colNeed = Int(Double(bottom - top + 1) * pictureShare)
        var left = -1, right = -1
        for x in 0..<w where luma.countAbove(limit, column: x, rows: top...bottom) > colNeed {
            if left < 0 { left = x }
            right = x
        }
        guard left >= 0 else { return nil }

        let rect = CGRect(x: Double(left) / Double(w), y: Double(top) / Double(h),
                          width: Double(right - left + 1) / Double(w),
                          height: Double(bottom - top + 1) / Double(h))
        guard rect.width >= minimumPictureExtent, rect.height >= minimumPictureExtent,
              luma.mean(columns: left...right, rows: top...bottom) >= minimumPictureLuma else { return nil }
        return PictureAreaReading(rect: rect)
    }

    /// Union of readings snapped to a cinema ratio against the presented `displayAspect`.
    public static func combine(_ readings: [PictureAreaReading], displayAspect: Double) -> PictureArea? {
        guard readings.count >= minimumUsableFrames, displayAspect > 0 else { return nil }
        return combine(rects: readings.map(\.rect), displayAspect: displayAspect)
    }

    static func combine(rects: [CGRect], displayAspect: Double) -> PictureArea? {
        guard let first = rects.first else { return nil }
        let area = PictureArea(rect: rects.dropFirst().reduce(first) { $0.union($1) })
        if area.isFullFrame { return .fullFrame }
        guard displayAspect > 0 else { return area }
        return snapped(area.rect, displayAspect: displayAspect)
    }

    static func snapped(_ rect: CGRect, displayAspect: Double) -> PictureArea {
        let measured = Double(rect.width) * displayAspect / Double(rect.height)
        guard let ratio = snapRatios.min(by: { abs($0 / measured - 1) < abs($1 / measured - 1) }),
              abs(ratio / measured - 1) <= snapTolerance else {
            return PictureArea(rect: rect)
        }
        let tol = PictureArea.fullFrameTolerance
        var out: CGRect
        if rect.height >= 1 - tol, rect.width < 1 - tol {
            let width = CGFloat(ratio) * rect.height / CGFloat(displayAspect)
            out = CGRect(x: rect.midX - width / 2, y: rect.minY, width: width, height: rect.height)
        } else {
            let height = rect.width * CGFloat(displayAspect) / CGFloat(ratio)
            out = CGRect(x: rect.minX, y: rect.midY - height / 2, width: rect.width, height: height)
        }
        out = out.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        if rect.width - out.width > maximumInwardSnap || rect.height - out.height > maximumInwardSnap {
            return PictureArea(rect: rect)
        }
        return PictureArea(rect: out, snappedRatio: ratio)
    }
}

private struct GrayFrame {
    let width: Int
    let height: Int
    private let pixels: [UInt8]

    init?(image: CGImage, maxWidth: Int) {
        guard image.width > 0, image.height > 0 else { return nil }
        let scale = min(1, Double(maxWidth) / Double(image.width))
        let w = max(1, Int((Double(image.width) * scale).rounded()))
        let h = max(1, Int((Double(image.height) * scale).rounded()))
        var buffer = [UInt8](repeating: 0, count: w * h)
        let drawn = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        width = w; height = h; pixels = buffer
    }

    func countAbove(_ limit: UInt8, row y: Int) -> Int {
        var n = 0
        let base = y * width
        for x in 0..<width where pixels[base + x] > limit { n += 1 }
        return n
    }

    func countAbove(_ limit: UInt8, column x: Int, rows: ClosedRange<Int>) -> Int {
        var n = 0
        for y in rows where pixels[y * width + x] > limit { n += 1 }
        return n
    }

    func mean(columns: ClosedRange<Int>, rows: ClosedRange<Int>) -> Double {
        var sum = 0
        for y in rows { for x in columns { sum += Int(pixels[y * width + x]) } }
        return Double(sum) / Double(columns.count * rows.count) / 255
    }
}

/// Learns a title's `PictureArea` from keyframe stills (Sodalite#118), then samples ahead of the
/// playhead on a 30 s grid so wider passages widen the area before reaching the screen.
public actor PictureAreaScanner {
    public static let firstPassSamples = 12
    public static let firstPassSpan: ClosedRange<Double> = 0.1...0.9
    public static let lookAheadSpacing: Double = 30
    public static let lookAheadWindow: Double = 180

    private let source: any StillSource
    private let duration: Double
    private let displayAspect: Double
    private let retryDelay: Duration
    private let seed: PictureArea?
    private var readings: [PictureAreaReading] = []
    private var sampledMillis: Set<Int64> = []
    private var samplesAsked = 0
    public private(set) var current: PictureArea?

    public init(source: any StillSource, duration: Double, displayAspect: Double,
                seed: PictureArea? = nil, retryDelay: Duration = .seconds(2)) {
        self.source = source; self.duration = duration; self.displayAspect = displayAspect
        self.seed = seed; self.retryDelay = retryDelay; self.current = seed
    }

    public func firstPass() async -> PictureArea? {
        if seed != nil { return current }
        guard duration.isFinite, duration > 0 else { return nil }
        let start = Date()
        let n = Self.firstPassSamples, lo = Self.firstPassSpan.lowerBound, hi = Self.firstPassSpan.upperBound
        var pending = (0..<n).map { duration * (lo + (hi - lo) * Double($0) / Double(n - 1)) }
        while !pending.isEmpty {
            if Task.isCancelled { return nil }
            var yielded: [Double] = []
            for t in pending {
                if Task.isCancelled { return nil }
                if await sample(at: t) == .yielded { yielded.append(t) }
            }
            pending = yielded
            if !pending.isEmpty {
                do { try await Task.sleep(for: retryDelay) } catch { return nil }
            }
        }
        current = recompute()
        log("first pass", elapsed: Date().timeIntervalSince(start))
        return current
    }

    public func advance(playhead: Double) async -> PictureArea? {
        guard current?.isFullFrame != true, duration.isFinite, duration > 0, playhead.isFinite else { return nil }
        let end = min(playhead + Self.lookAheadWindow, duration)
        var k = (playhead / Self.lookAheadSpacing).rounded(.down) + 1
        var target: Double? = nil
        while k * Self.lookAheadSpacing <= end {
            let t = k * Self.lookAheadSpacing
            if !sampledMillis.contains(Self.key(t)) { target = t; break }
            k += 1
        }
        guard let target, await sample(at: target) != .yielded,
              let updated = recompute(), Self.differs(updated, current) else { return nil }
        current = updated
        log("look-ahead at \(Int(target))s", elapsed: nil)
        return updated
    }

    private enum SampleResult { case usable, unusable, yielded }

    private func sample(at t: Double) async -> SampleResult {
        samplesAsked += 1
        switch await source.thumbnailOutcome(at: t, maxWidth: PictureAreaDetector.analysisWidth) {
        case .yielded: return .yielded
        case .unavailable:
            sampledMillis.insert(Self.key(t))
            return .unusable
        case .image(let image):
            sampledMillis.insert(Self.key(t))
            guard let reading = PictureAreaDetector.reading(of: image) else { return .unusable }
            readings.append(reading)
            return .usable
        }
    }

    private func recompute() -> PictureArea? {
        guard let seed else { return PictureAreaDetector.combine(readings, displayAspect: displayAspect) }
        guard !readings.isEmpty else { return seed }
        return PictureAreaDetector.combine(rects: [seed.rect] + readings.map(\.rect), displayAspect: displayAspect)
    }

    private static func differs(_ a: PictureArea, _ b: PictureArea?) -> Bool {
        guard let b else { return true }
        let e: CGFloat = 0.001
        return abs(a.rect.minX - b.rect.minX) > e || abs(a.rect.minY - b.rect.minY) > e
            || abs(a.rect.maxX - b.rect.maxX) > e || abs(a.rect.maxY - b.rect.maxY) > e
    }

    private static func key(_ t: Double) -> Int64 { Int64((t * 1000).rounded()) }

    private func log(_ what: String, elapsed: TimeInterval?) {
        let area = current.map { a -> String in
            let r = a.rect
            let ratio = a.snappedRatio.map { String(format: "%.2f", $0) } ?? "measured"
            return String(format: "rect=(%.3f,%.3f,%.3f,%.3f) ratio=", r.minX, r.minY, r.width, r.height)
                + (a.isFullFrame ? "full" : ratio)
        } ?? "none"
        let took = elapsed.map { String(format: " took=%.1fs", $0) } ?? ""
        EngineLog.emitLazy("[PictureArea] \(what): samples=\(samplesAsked) usable=\(readings.count) \(area)\(took)",
                       category: .engine)
    }
}
