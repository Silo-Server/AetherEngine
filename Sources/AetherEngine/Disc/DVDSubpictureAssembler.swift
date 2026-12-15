import Foundation

/// #651: reassembles multi-pack DVD subpicture PES fragments into complete SPU units (`dvdsub_parser` rules).
struct DVDSubpictureAssembler {
    struct Timing: Equatable { let pts: Int64, dts: Int64, pos: Int64, duration: Int64 }
    struct Unit: Equatable { let data: [UInt8], timing: Timing }

    private var buffer: [UInt8] = [], expected = 0, timing: Timing?
    var isAssembling: Bool { timing != nil }
    var reservedCapacity: Int { buffer.capacity }

    static let maxUnitBytes = 1 << 20 // audit NET-104
    static let initialReservationBytes = 64 * 1024

    mutating func ingest(_ fragment: UnsafeRawBufferPointer, timing fragmentTiming: Timing) -> Unit? {
        if timing == nil {
            let b = fragment.bindMemory(to: UInt8.self)
            guard b.count >= 2 else { return nil }
            var size = Int(b[0]) << 8 | Int(b[1])
            if size == 0 {
                guard b.count >= 6 else { return nil }
                size = Int(b[2]) << 24 | Int(b[3]) << 16 | Int(b[4]) << 8 | Int(b[5])
            } else if b.count < 6 { return nil }
            guard size > 0, size <= Self.maxUnitBytes else { return nil }
            expected = size; timing = fragmentTiming
            buffer.removeAll(keepingCapacity: true)
            buffer.reserveCapacity(min(size, Self.initialReservationBytes))
        }
        guard buffer.count + fragment.count <= expected, let unitTiming = timing else { reset(); return nil }
        buffer.append(contentsOf: fragment.bindMemory(to: UInt8.self))
        guard buffer.count >= expected else { return nil }
        let unit = Unit(data: buffer, timing: unitTiming)
        reset(); return unit
    }

    mutating func reset() { buffer.removeAll(keepingCapacity: true); expected = 0; timing = nil }
}
