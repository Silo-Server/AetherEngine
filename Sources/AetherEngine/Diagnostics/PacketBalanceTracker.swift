import Foundation
import os
import AetherLibavcodec

/// Tracks Swift-initiated av_packet_alloc/free calls; `alive = allocs - frees` in the engine memory probe.
/// Linearly rising alive indicates a packet leak (~75 KB/s per leaked frame-rate packet).
enum PacketBalanceTracker {
    private struct Counts: Sendable { var allocs = 0; var frees = 0 }
    private static let counts = OSAllocatedUnfairLock(initialState: Counts())

    static func recordAlloc() { counts.withLock { $0.allocs &+= 1 } }
    static func recordFree() { counts.withLock { $0.frees &+= 1 } }
    static var alive: Int { counts.withLock { $0.allocs - $0.frees } }
    static var totalAllocs: Int { counts.withLock(\.allocs) }
}

/// Drop-in for av_packet_alloc() that records the alloc in PacketBalanceTracker.
@inline(__always)
func trackedPacketAlloc() -> UnsafeMutablePointer<AVPacket>? {
    let p = av_packet_alloc()
    if p != nil { PacketBalanceTracker.recordAlloc() }
    return p
}

/// Drop-in for av_packet_free() that records non-nil frees in PacketBalanceTracker.
@inline(__always)
func trackedPacketFree(_ pkt: inout UnsafeMutablePointer<AVPacket>?) {
    if pkt != nil { PacketBalanceTracker.recordFree() }
    av_packet_free(&pkt)
}
