import Darwin
import Foundation
import os

/// Synthetic endless MPEG-TS HTTP source for `aetherctl live` and `dvr`.
final class LiveFixture: @unchecked Sendable {
    enum LiveFixtureError: Error, CustomStringConvertible, LocalizedError {
        case seedMissing(path: String), seedNotTS(path: String, size: Int)
        var description: String {
            switch self {
            case .seedMissing(let p): return "LiveFixture: seed fixture missing at \(p). Expected an H.264 MPEG-TS sample. Pass --seed <path> to override."
            case .seedNotTS(let p, let size): return "LiveFixture: seed at \(p) is \(size) bytes, not a whole number of 188-byte TS packets. Not a raw MPEG-TS file."
            }
        }
        var errorDescription: String? { description }
    }

    private struct FaultState: Sendable {
        var didFireDrop = false, frozen = false, didFireFreeze = false
        var discontinuityArmed = false, didFireDiscontinuity = false, highWaterLoopIndex: Int64 = -1
    }

    private static let tsPacketSize = 188, syncByte: UInt8 = 0x47, pcrExtModulus: Int64 = 300
    private let seedPackets: [Data], loopPeriodTicks: Int64, fixtureStart = Date()
    private let server = FixtureHTTPServer(tag: "LiveFixture", queuePrefix: "com.aetherengine.livefixture")
    private let faultState = OSAllocatedUnfairLock(initialState: FaultState())

    var port: UInt16 { server.port }
    var dropAfterSeconds: Double? = nil, freezeAfterSeconds: Double? = nil, unfreezeAfterSeconds: Double? = nil
    var discontinuityAfterSeconds: Double? = nil, discontinuityJumpTicks: Int64 = 1000 * 90_000
    var paced = false, pacingLeadSeconds = 2.0, pacingPrerollSeconds = 30.0, pacingRateMultiple = 1.0

    init(seedPath: String) throws {
        guard FileManager.default.fileExists(atPath: seedPath) else { throw LiveFixtureError.seedMissing(path: seedPath) }
        let raw = try Data(contentsOf: URL(fileURLWithPath: seedPath))
        guard raw.count > 0, raw.count % Self.tsPacketSize == 0, raw[raw.startIndex] == Self.syncByte else {
            throw LiveFixtureError.seedNotTS(path: seedPath, size: raw.count)
        }
        var packets: [Data] = [], idx = raw.startIndex
        packets.reserveCapacity(raw.count / Self.tsPacketSize)
        while idx < raw.endIndex {
            let end = raw.index(idx, offsetBy: Self.tsPacketSize)
            packets.append(raw.subdata(in: idx..<end)); idx = end
        }
        self.seedPackets = packets
        let span = Self.measureTimestampSpan(packets: packets)
        let rawPeriod = (span.maxPTS - span.minPTS) + (span.frameInterval > 0 ? span.frameInterval : 3750)
        self.loopPeriodTicks = rawPeriod > 0 ? rawPeriod : 450_000
    }

    func start() throws -> URL {
        let assigned = try server.start(preferredPort: 0) { [weak self] fd in self?.serve(fd) }
        guard let url = URL(string: "http://127.0.0.1:\(assigned)/live.ts") else {
            throw FixtureServerError.getsockname(tag: "LiveFixture", errno: 0)
        }
        return url
    }

    func stop() { server.stop() }

    private func serve(_ fd: Int32) {
        guard FixtureHTTPServer.readRequest(fd) != nil else { return }
        let header = "HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\nCache-Control: no-cache, no-store\r\nConnection: close\r\n\r\n"
        guard FixtureHTTPServer.writeAll(fd: fd, bytes: Array(header.utf8)) else { return }
        armFaultTimers(for: fd)

        var ccByPID: [Int: UInt8] = [:], discontinuityOffset: Int64 = 0
        let wallDerived: Int64 = loopPeriodTicks > 0 ? Int64((Date().timeIntervalSince(fixtureStart) * 90_000.0) / Double(loopPeriodTicks)) : 0
        let startLoopIndex = faultState.withLock { max(wallDerived, $0.highWaterLoopIndex + 1) }
        var loopIndex = startLoopIndex
        if startLoopIndex > 0, loopPeriodTicks > 0 {
            print("[LiveFixture] serving from loop \(startLoopIndex) of a \(fmt("%.2f", Double(loopPeriodTicks) / 90_000.0))s seed; reconnect mid-loop skips remainder")
        }

        let discontinuityJump = discontinuityJumpTicks, loopPeriodSeconds = Double(loopPeriodTicks) / 90_000.0
        let packetsPerLoop = max(1, seedPackets.count)
        var scratch = [UInt8](repeating: 0, count: Self.tsPacketSize), pacingClockStart: Date? = nil

        while !server.isStopping {
            for (packetIndex, packet) in seedPackets.enumerated() {
                while faultState.withLock({ $0.frozen }) { if server.isStopping { return }; usleep(100_000) }
                if paced {
                    let emittedMedia = Double(loopIndex - startLoopIndex) * loopPeriodSeconds
                        + (Double(packetIndex) / Double(packetsPerLoop)) * loopPeriodSeconds
                    if emittedMedia > pacingPrerollSeconds {
                        if pacingClockStart == nil { pacingClockStart = Date() }
                        let mediaPastPreroll = emittedMedia - pacingPrerollSeconds
                        while paced {
                            if server.isStopping { return }
                            let lead = mediaPastPreroll / max(0.01, pacingRateMultiple) - Date().timeIntervalSince(pacingClockStart!)
                            if lead <= pacingLeadSeconds { break }
                            usleep(useconds_t(max(0.005, min(lead - pacingLeadSeconds, 0.25)) * 1_000_000))
                        }
                    }
                }
                if discontinuityOffset == 0, faultState.withLock({ $0.discontinuityArmed }) {
                    discontinuityOffset = discontinuityJump
                    print("[LiveFixture] Injecting one-shot PTS/PCR discontinuity (+\(discontinuityJump / 90_000)s jump, fd=\(fd))")
                }
                packet.copyBytes(to: &scratch, count: Self.tsPacketSize)
                rewritePacket(&scratch, tsOffset: loopIndex * loopPeriodTicks &+ discontinuityOffset, ccByPID: &ccByPID)
                if !FixtureHTTPServer.writeAll(fd: fd, bytes: scratch) { return }
            }
            loopIndex &+= 1
            let nextLoop = loopIndex
            faultState.withLock { s -> Void in if nextLoop > s.highWaterLoopIndex { s.highWaterLoopIndex = nextLoop } }
        }
    }

    private func armFaultTimers(for fd: Int32) {
        if let dropDelay = dropAfterSeconds, !faultState.withLock({ $0.didFireDrop }) {
            server.workQueue.asyncAfter(deadline: .now() + dropDelay) { [weak self] in
                guard let self else { return }
                let claimed = self.faultState.withLock { s -> Bool in
                    guard !s.didFireDrop else { return false }
                    s.didFireDrop = true; return true
                }
                guard claimed else { return }
                guard self.server.claimAndClose(fd, sendRST: true) else {
                    self.faultState.withLock { s -> Void in s.didFireDrop = false }
                    return
                }
                print("[LiveFixture] Injecting mid-stream drop after ~\(Int(dropDelay))s (fd=\(fd))")
            }
        }
        if let after = discontinuityAfterSeconds, !faultState.withLock({ $0.didFireDiscontinuity }) {
            let jump = discontinuityJumpTicks
            server.workQueue.asyncAfter(deadline: .now() + after) { [weak self] in
                guard let self else { return }
                let armed = self.faultState.withLock { s -> Bool in
                    guard !s.didFireDiscontinuity else { return false }
                    s.didFireDiscontinuity = true; s.discontinuityArmed = true; return true
                }
                if armed { print("[LiveFixture] Arming one-shot PTS/PCR discontinuity after ~\(Int(after))s (+\(jump / 90_000)s jump)") }
            }
        }
        if let after = freezeAfterSeconds, !faultState.withLock({ $0.didFireFreeze }) {
            let thawDelay = unfreezeAfterSeconds
            server.workQueue.asyncAfter(deadline: .now() + after) { [weak self] in
                guard let self else { return }
                let fired = self.faultState.withLock { s -> Bool in
                    guard !s.didFireFreeze else { return false }
                    s.didFireFreeze = true; s.frozen = true; return true
                }
                if fired { print("[LiveFixture] Freezing upstream after ~\(Int(after))s (connection stays open, no further bytes, fd=\(fd))") }
                guard fired, let thaw = thawDelay else { return }
                self.server.workQueue.asyncAfter(deadline: .now() + thaw) { [weak self] in
                    self?.faultState.withLock { $0.frozen = false }
                    print("[LiveFixture] Upstream delivering again after ~\(Int(thaw))s of freeze")
                }
            }
        }
    }

    private func rewritePacket(_ p: inout [UInt8], tsOffset: Int64, ccByPID: inout [Int: UInt8]) {
        guard p[0] == Self.syncByte else { return }
        let pid = (Int(p[1] & 0x1F) << 8) | Int(p[2]), afc = (p[3] >> 4) & 0x3
        let hasAF = (afc & 0x2) != 0, hasPayload = (afc & 0x1) != 0, pusi = (p[1] >> 6) & 0x1
        if pid != 0x1FFF {
            if hasPayload {
                let next = ccByPID[pid].map { ($0 &+ 1) & 0x0F } ?? (p[3] & 0x0F)
                ccByPID[pid] = next; p[3] = (p[3] & 0xF0) | next
            } else if let last = ccByPID[pid] { p[3] = (p[3] & 0xF0) | last }
        }
        if tsOffset == 0 { return }
        var payloadOffset = 4
        if hasAF {
            let afLen = Int(p[4])
            if afLen > 0, ((p[5] >> 4) & 0x1) != 0 {
                let base = (Int64(p[6]) << 25) | (Int64(p[7]) << 17) | (Int64(p[8]) << 9) | (Int64(p[9]) << 1) | (Int64(p[10]) >> 7)
                let ext = ((Int64(p[10]) & 0x1) << 8) | Int64(p[11])
                let full = (base * Self.pcrExtModulus + ext) &+ (tsOffset * Self.pcrExtModulus)
                let newBase = (full / Self.pcrExtModulus) & 0x1_FFFF_FFFF, newExt = full % Self.pcrExtModulus
                p[6] = UInt8((newBase >> 25) & 0xFF); p[7] = UInt8((newBase >> 17) & 0xFF)
                p[8] = UInt8((newBase >> 9) & 0xFF); p[9] = UInt8((newBase >> 1) & 0xFF)
                p[10] = UInt8((((newBase & 0x1) << 7) | (0x3F << 1) | ((newExt >> 8) & 0x1)) & 0xFF)
                p[11] = UInt8(newExt & 0xFF)
            }
            payloadOffset = 5 + afLen
        }
        guard hasPayload, pusi != 0, payloadOffset <= 184, payloadOffset + 9 <= Self.tsPacketSize,
              p[payloadOffset] == 0x00, p[payloadOffset + 1] == 0x00, p[payloadOffset + 2] == 0x01 else { return }
        let ptsDtsFlags = (p[payloadOffset + 7] >> 6) & 0x3
        guard ptsDtsFlags & 0x2 != 0 else { return }
        if payloadOffset + 14 <= Self.tsPacketSize {
            rewriteTimestampField(&p, at: payloadOffset + 9, offset: tsOffset, marker: ptsDtsFlags == 0x3 ? 0x3 : 0x2)
        }
        if ptsDtsFlags == 0x3, payloadOffset + 19 <= Self.tsPacketSize {
            rewriteTimestampField(&p, at: payloadOffset + 14, offset: tsOffset, marker: 0x1)
        }
    }

    private static func decode33BitTS(_ p: [UInt8], at i: Int) -> Int64 {
        (((Int64(p[i]) >> 1) & 0x7) << 30) | (Int64(p[i + 1]) << 22)
            | (((Int64(p[i + 2]) >> 1) & 0x7F) << 15) | (Int64(p[i + 3]) << 7) | (Int64(p[i + 4]) >> 1)
    }

    private func rewriteTimestampField(_ p: inout [UInt8], at i: Int, offset: Int64, marker: UInt8) {
        let nv = (Self.decode33BitTS(p, at: i) &+ offset) & 0x1_FFFF_FFFF
        p[i] = UInt8((marker << 4) | UInt8(((nv >> 30) & 0x7) << 1) | 0x1)
        p[i + 1] = UInt8((nv >> 22) & 0xFF)
        p[i + 2] = UInt8(UInt8(((nv >> 15) & 0x7F) << 1) | 0x1)
        p[i + 3] = UInt8((nv >> 7) & 0xFF)
        p[i + 4] = UInt8(UInt8((nv & 0x7F) << 1) | 0x1)
    }

    private static func measureTimestampSpan(packets: [Data]) -> (minPTS: Int64, maxPTS: Int64, frameInterval: Int64) {
        var ptsValues: [Int64] = []
        for packet in packets {
            let p = [UInt8](packet)
            guard p.count == tsPacketSize, p[0] == syncByte else { continue }
            let afc = (p[3] >> 4) & 0x3, payloadOffset = (afc & 0x2) != 0 ? (5 + Int(p[4])) : 4
            guard (afc & 0x1) != 0, ((p[1] >> 6) & 0x1) != 0, payloadOffset <= 184, payloadOffset + 14 <= tsPacketSize,
                  p[payloadOffset] == 0x00, p[payloadOffset + 1] == 0x00, p[payloadOffset + 2] == 0x01,
                  (((p[payloadOffset + 7] >> 6) & 0x3) & 0x2) != 0 else { continue }
            ptsValues.append(decode33BitTS(p, at: payloadOffset + 9))
        }
        guard !ptsValues.isEmpty else { return (0, 0, 0) }
        let sorted = ptsValues.sorted()
        var deltaCounts: [Int64: Int] = [:]
        for i in 1..<sorted.count { let d = sorted[i] - sorted[i - 1]; if d > 0 { deltaCounts[d, default: 0] += 1 } }
        return (sorted.first!, sorted.last!, deltaCounts.max(by: { $0.value < $1.value })?.key ?? 0)
    }
}
