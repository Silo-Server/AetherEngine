import Foundation

/// Snaps a probed frame rate to the nearest standard tvOS Match Frame Rate target, or `nil` if out of range.
enum FrameRateSnap {
    static let standard: [Double] = [23.976, 24, 25, 29.97, 30, 48, 50, 59.94, 60]
    static let exact24Tolerance: Double = 0.005 // 1/5 of the 0.024 gap between 23.976 and 24.000

    static func snap(_ raw: Double) -> Double? {
        guard raw > 0, raw.isFinite else { return nil }
        // AE#884: true 24p (exact 24/1 in MKV) needs 24 Hz to avoid repeating a frame every ~42s on 23.976;
        // noisier probes in [23.5, 24.05] snap to 23.976.
        if abs(raw - 24) <= exact24Tolerance { return 24 }
        if raw >= 23.5, raw <= 24.05 { return 23.976 }
        return standard
            .lazy.filter { $0 != 23.976 && abs($0 - raw) <= 0.5 }
            .min(by: { abs($0 - raw) < abs($1 - raw) })
    }
}
