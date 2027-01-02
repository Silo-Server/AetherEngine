import Foundation
@testable import AetherEngine

/// A raw live channel the way the Silo server sends it: the HTTP answer ends at every jump of the channel's clock, and the
/// next answer starts with its tables and a keyframe, before any sound. The engine reads the answers as one stream.
///
/// H.264 at 25 fps with a keyframe a second, and two silent AAC tracks. Every packet is one picture or one sound frame. As
/// in a broadcast a picture does not tell its length, so the demuxer hands it out after the sound that follows it.
enum LiveReconnectFixture {
    /// In the order of the program map. The engine plays the first.
    enum Sound: UInt16 { case first = 0x101, second = 0x102 }

    /// One HTTP answer: `span` of a programme whose time 0 reads `clock` seconds. The same programme and span give the
    /// same packets, so an overlapping span is a replay. `soundOrder` is the order behind a picture of the same time.
    static func answer(programme: UInt8, clock: Double, span: Range<Double>, soundOrder: [Sound] = [.first, .second]) -> Data {
        var packets: [(time: Double, order: Int, pid: UInt16, payload: Data)] = []
        let firstPicture = Int((span.lowerBound * 25).rounded(.up)), firstSound = Int((span.lowerBound * 46.875).rounded(.up))
        for index in firstPicture..<Int((span.upperBound * 25).rounded(.up)) {
            packets.append((Double(index) / 25, 0, 0x100, picture(index % 25, programme: programme)))
        }
        for index in firstSound..<Int((span.upperBound * 46.875).rounded(.up)) {
            for (order, sound) in soundOrder.enumerated() { packets.append((Double(index) / 46.875, order + 1, sound.rawValue, silence)) }
        }
        packets.sort { ($0.time, $0.order) < ($1.time, $1.order) }
        var stream = Data(), counters: [UInt16: UInt8] = [:]
        stream.append(transport(0, Data([0]) + programAssociation, &counters, stuffing: true))
        stream.append(transport(0x1000, Data([0]) + programMap, &counters, stuffing: true))
        for packet in packets {
            stream.append(transport(packet.pid, elementary(packet.pid, packet.payload, seconds: clock + packet.time), &counters))
        }
        return stream
    }

    // MARK: - Samples

    private static let pictures: [Data] = {
        let stream = Data(base64Encoded: groupOfPictures, options: .ignoreUnknownCharacters)!, delimiter = Data([0, 0, 0, 1, 9])
        var starts: [Int] = [], from = 0
        while let found = stream.range(of: delimiter, in: from..<stream.count) { starts.append(found.lowerBound); from = found.upperBound }
        return zip(starts, starts.dropFirst() + [stream.count]).map { Data(stream[$0..<$1]) }
    }()

    /// The programme number travels in an SEI message, so that two programmes never send the same picture.
    private static func picture(_ index: Int, programme: UInt8) -> Data {
        let message = Data([0, 0, 0, 1, 6, 5, 17] + [UInt8](repeating: 0x55, count: 16) + [0x80 | programme, 0x80])
        return pictures[index].prefix(6) + message + pictures[index].dropFirst(6) // Behind the access unit delimiter.
    }

    private static let silence = Data([0xFF, 0xF1, 0x4C, 0x40, 0x01, 0x7F, 0xFC, 0x01, 0x18, 0x20, 0x07])

    // MARK: - Transport stream

    private static func elementary(_ pid: UInt16, _ payload: Data, seconds: Double) -> Data {
        let ticks = UInt64((seconds * 90_000).rounded()) & 0x1_FFFF_FFFF, length = pid == 0x100 ? 0 : payload.count + 8
        return Data([0, 0, 1, pid == 0x100 ? 0xE0 : 0xC0, UInt8(length >> 8), UInt8(length & 0xFF), 0x80, 0x80, 5,
                     0x21 | UInt8(ticks >> 30) << 1, UInt8(truncatingIfNeeded: ticks >> 22), 1 | UInt8(truncatingIfNeeded: ticks >> 14),
                     UInt8(truncatingIfNeeded: ticks >> 7), 1 | UInt8(truncatingIfNeeded: ticks << 1)]) + payload
    }

    /// `stuffing`: a table is filled up behind its end, a picture or sound in front of its start.
    private static func transport(_ pid: UInt16, _ content: Data, _ counters: inout [UInt16: UInt8], stuffing: Bool = false) -> Data {
        var out = Data(), rest = content[...]
        while !rest.isEmpty {
            let counter = counters[pid, default: 0], body = rest.prefix(184), gap = 184 - body.count
            counters[pid] = (counter + 1) & 15
            out.append(contentsOf: [0x47, (rest.count == content.count ? 0x40 : 0) | UInt8(pid >> 8), UInt8(pid & 0xFF),
                                    (gap == 0 || stuffing ? 0x10 : 0x30) | counter])
            if gap > 0, !stuffing {
                out.append(UInt8(gap - 1))
                if gap > 1 { out.append(0); out.append(Data(repeating: 0xFF, count: gap - 2)) }
            }
            out.append(body)
            if stuffing { out.append(Data(repeating: 0xFF, count: gap)) }
            rest = rest.dropFirst(body.count)
        }
        return out
    }

    private static let programAssociation = section([0x00, 0xB0, 13, 0, 1, 0xC1, 0, 0, 0, 1, 0xF0, 0])
    private static let programMap = section([0x02, 0xB0, 28, 0, 1, 0xC1, 0, 0, 0xE1, 0, 0xF0, 0, 0x1B, 0xE1, 0, 0xF0, 0,
                                             0x0F, 0xE1, 1, 0xF0, 0, 0x0F, 0xE1, 2, 0xF0, 0])

    private static func section(_ bytes: [UInt8]) -> Data {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            crc ^= UInt32(byte) << 24
            for _ in 0..<8 { crc = crc & 0x8000_0000 != 0 ? crc << 1 ^ 0x04C1_1DB7 : crc << 1 }
        }
        return Data(bytes + [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: crc >> $0) })
    }

    // Synthetic colour only. Generate with:
    // ffmpeg -f lavfi -i color=c=blue:size=64x36:rate=25 -t 1 -c:v libx264 -preset ultrafast -pix_fmt yuv420p -g 25
    //   -keyint_min 25 -sc_threshold 0 -bf 0 -bsf:v filter_units=remove_types=6,h264_metadata=aud=insert -threads 1 -f h264 v.h264
    private static let groupOfPictures = """
    AAAAAQkQAAAAAWdCwAraEf58BEAAAAMAQAAADIPEiagAAAABaM4PyAAAAWWIhDoRigACMXHAAEPKOAAIBcnJyddddddddeAAAAABCTAAAAFBmiA+
    hsAAAAABCTAAAAFBmkAQobAAAAABCTAAAAFBmmAQobAAAAABCTAAAAFBmoAQobAAAAABCTAAAAFBmqARobAAAAABCTAAAAFBmsARobAAAAABCTAA
    AAFBmuARobAAAAABCTAAAAFBmwARobAAAAABCTAAAAFBmyARobAAAAABCTAAAAFBm0ARobAAAAABCTAAAAFBm2ARobAAAAABCTAAAAFBm4ARobAA
    AAABCTAAAAFBm6ARobAAAAABCTAAAAFBm8ARobAAAAABCTAAAAFBm+ARobAAAAABCTAAAAFBmgARobAAAAABCTAAAAFBmiARobAAAAABCTAAAAFB
    mkARobAAAAABCTAAAAFBmmARobAAAAABCTAAAAFBmoARobAAAAABCTAAAAFBmqARobAAAAABCTAAAAFBmsARobAAAAABCTAAAAFBmuARobAAAAAB
    CTAAAAFBmwARobA=
    """
}

/// Serves the answers of `LiveReconnectFixture` one after another. No read spans two of them. Past `limit` bytes it waits for
/// `release`, the way a live connection waits for the broadcast.
final class LiveReconnectReader: IOReader, @unchecked Sendable {
    private let answers: [Data]
    private let condition = NSCondition()
    private var answer = 0, position = 0, served = 0, limit: Int, closed = false

    init(_ answers: [Data], limit: Int = .max) { self.answers = answers; self.limit = limit }

    var discImageProbeEnabled: Bool { false }
    var servedBytes: Int { condition.withLock { served } }
    func release(upTo bytes: Int) { condition.withLock { limit = bytes; condition.broadcast() } }

    func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
        guard let buffer, size > 0 else { return -1 }
        return condition.withLock {
            while !closed {
                guard answer < answers.count else { return 0 }
                let count = min(Int(size), answers[answer].count - position, limit - served)
                if count > 0 {
                    answers[answer].copyBytes(to: buffer, from: position..<(position + count))
                    position += count; served += count
                    if position == answers[answer].count { answer += 1; position = 0 }
                    return Int32(count)
                }
                condition.wait()
            }
            return -1
        }
    }

    func seek(offset: Int64, whence: Int32) -> Int64 { -1 }
    func close() { condition.withLock { closed = true; condition.broadcast() } }
    func cancel() { close() }
}
