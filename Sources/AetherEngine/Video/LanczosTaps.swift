import Foundation

/// Normalized 6-tap Lanczos-3 table for one upscale axis (centres aligned, optional chroma siting offset).
struct LanczosTaps: Equatable {
    static let count = 6, stride = 8
    let inputCount: Int, outputCount: Int
    let table: [Float]

    init?(inputCount: Int, outputCount: Int, offset: Double = 0) {
        guard inputCount > 0, outputCount >= inputCount else { return nil }
        self.inputCount = inputCount; self.outputCount = outputCount
        let ratio = Double(inputCount) / Double(outputCount)
        var table = [Float](repeating: 0, count: outputCount * Self.stride)
        for o in 0..<outputCount {
            let centre = (Double(o) + 0.5) * ratio - 0.5 + offset * (ratio - 1)
            let first = Int(centre.rounded(.down)) - 2
            let raw = (0..<Self.count).map { Self.kernel(centre - Double(first + $0)) }
            let sum = raw.reduce(0, +)
            table[o * Self.stride] = Float(first)
            for k in 0..<Self.count { table[o * Self.stride + 1 + k] = Float(raw[k] / sum) }
        }
        self.table = table
    }

    func taps(at o: Int) -> (first: Int, weights: [Float]) {
        let base = o * Self.stride
        return (Int(table[base]), Array(table[(base + 1)...(base + Self.count)]))
    }

    static func kernel(_ x: Double) -> Double {
        let a = abs(x)
        guard a < 3 else { return 0 }
        guard a > 1e-9 else { return 1 }
        let px = Double.pi * a
        return 3 * sin(px) * sin(px / 3) / (px * px)
    }

    func apply(_ samples: [Double]) -> [Double] {
        (0..<outputCount).map { o in
            let (first, w) = taps(at: o)
            return (0..<Self.count).reduce(0.0) { $0 + Double(w[$1]) * samples[min(max(first + $1, 0), samples.count - 1)] }
        }
    }
}
