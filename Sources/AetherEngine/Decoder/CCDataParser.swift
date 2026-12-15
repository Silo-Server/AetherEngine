import Foundation
import AetherLibavcodec

/// Parses bare CEA-608/708 `cc_data` triplet streams (`(cc_valid|cc_type, cc_data_1, cc_data_2)`).
/// Compiled standalone by `Scripts/test-h264-partial-composition-runtime.sh`. (#77, #131)
enum CCDataParser {
    struct CCTriplet: Equatable { let type: UInt8, data0: UInt8, data1: UInt8 }

    static func parseCCDataTriplets(packet: UnsafePointer<AVPacket>) -> [CCTriplet] {
        packet.pointee.data.map { parseCCDataTriplets(bytes: $0, count: Int(packet.pointee.size)) } ?? []
    }

    static func parseCCDataTriplets(bytes: UnsafePointer<UInt8>, count: Int) -> [CCTriplet] {
        var triplets: [CCTriplet] = []
        appendTriplets(bytes: bytes, count: count, into: &triplets)
        return triplets
    }

    static func appendTriplets(bytes: UnsafePointer<UInt8>, count: Int, into out: inout [CCTriplet]) {
        var i = 0
        while i + 3 <= count {
            let a = bytes[i]
            if (a & 0x04) != 0 { out.append(CCTriplet(type: a & 0x03, data0: bytes[i + 1], data1: bytes[i + 2])) }
            i += 3
        }
    }
}
