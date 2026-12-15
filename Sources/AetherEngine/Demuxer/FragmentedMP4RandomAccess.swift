import AetherLibavformat
import Foundation
import os

/// Video random-access points declared by a fragmented MP4's `mfra`, probed with single-read
/// 64 KiB `moof` windows and bounded parallel prefetch so `lazy_frag_index` can be enabled safely.
struct FragmentedMP4RandomAccess: Equatable, Sendable {
    let trackID: UInt32, timescale: UInt32, times: [Int64], moofOffsets: [Int64]

    var startsSeconds: [Double] {
        guard let first = times.first, timescale > 0 else { return [] }
        return times.map { Double($0 - first) / Double(timescale) }
    }

    enum Probe: Equatable, Sendable { case notFragmented, unusable(String), usable(FragmentedMP4RandomAccess) }

    static let maximumMoovBytes = 4 << 20
    static let maximumMfraBytes = 16 << 20
    static let maximumMoofBytes = 4 << 20
    static let checkedEntries = 4
    static let moofProbeReadBytes = 64 * 1024

    static func probe(_ pb: UnsafeMutablePointer<AVIOContext>, prefetch: (([Int64], Int64) -> [Int64: Data])? = nil) -> Probe {
        defer { _ = avio_seek(pb, 0, SEEK_SET) }
        let size = avio_size(pb)
        guard size > 32 else { return .notFragmented }
        func read(_ offset: Int64, _ count: Int) -> Data? {
            guard count > 0, offset >= 0, Int64(count) <= size - offset, avio_seek(pb, offset, SEEK_SET) == offset else { return nil }
            var data = Data(count: count)
            let n = data.withUnsafeMutableBytes { raw -> Int32 in
                raw.baseAddress.map { avio_read(pb, $0.assumingMemoryBound(to: UInt8.self), Int32(count)) } ?? -1
            }
            return n == Int32(count) ? data : nil
        }

        var offset: Int64 = 0, moov: (offset: Int64, size: Int64, header: Int)?
        for i in 0..<32 where offset <= size - 8 {
            guard let head = read(offset, Int(min(16, size - offset))), let box = MP4BoxReader.header(in: head, at: 0) else { return .notFragmented }
            if (i == 0 && box.type != "ftyp") || box.type == "mdat" || box.type == "moof" { return .notFragmented }
            if box.type == "moov" {
                let moovSize = box.size == 0 ? size - offset : box.size
                guard moovSize >= Int64(box.headerSize), moovSize <= size - offset else { return .notFragmented }
                moov = (offset, moovSize, box.headerSize); break
            }
            guard box.size > 0, box.size <= size - offset else { return .notFragmented }
            offset += box.size
        }
        guard let moov else { return .notFragmented }

        var child = moov.offset + Int64(moov.header), fragmented = false
        let moovEnd = moov.offset + moov.size
        for _ in 0..<512 where child <= moovEnd - 8 {
            guard let head = read(child, 8), let box = MP4BoxReader.header(in: head, at: 0),
                  box.size >= 8, box.size <= moovEnd - child else { break }
            if box.type == "mvex" { fragmented = true; break }
            child += box.size
        }
        guard fragmented else { return .notFragmented }
        guard moov.size <= Int64(maximumMoovBytes), let moovBytes = read(moov.offset, Int(moov.size)) else {
            return .unusable("the moov is larger than \(maximumMoovBytes >> 20) MB")
        }
        let videos = videoTracks(moov: moovBytes)
        guard videos.count == 1, let video = videos.first else { return .unusable(videos.isEmpty ? "no video track" : "\(videos.count) video tracks") }
        guard let mfro = read(size - 16, 16), let mfraSize = mfraSize(mfro: mfro) else { return .unusable("no mfra at the end of the file") }
        guard mfraSize <= Int64(maximumMfraBytes), mfraSize <= size, let mfra = read(size - mfraSize, Int(mfraSize)) else {
            return .unusable("the mfra (\(mfraSize) B) is out of bounds")
        }
        guard let entries = tfraEntries(mfra: mfra, trackID: video.trackID) else { return .unusable("the mfra has no tfra for the video track") }
        guard entries.count >= 2 else { return .unusable("the video tfra lists \(entries.count) entry") }

        let trexFlags = defaultSampleFlags(moov: moovBytes, trackID: video.trackID), indices = sampleIndices(count: entries.count)
        let prefetched = prefetch?(indices.map { entries[$0].moofOffset }, size) ?? [:]
        for i in indices {
            let entry = entries[i]
            guard entry.moofOffset >= 0, entry.moofOffset < size else { return .unusable("tfra entry \(i) does not point at a moof") }
            let want = Int(min(Int64(moofProbeReadBytes), size - entry.moofOffset))
            guard want >= 16, let initial = prefetched[entry.moofOffset] ?? read(entry.moofOffset, want), initial.count >= 8,
                  let box = MP4BoxReader.header(in: initial, at: 0),
                  box.type == "moof", box.size >= 16, box.size <= Int64(maximumMoofBytes), box.size <= size - entry.moofOffset else {
                return .unusable("tfra entry \(i) does not point at a moof")
            }
            let moof: Data
            if Int64(initial.count) >= box.size {
                moof = initial.count == Int(box.size) ? initial : Data(initial.prefix(Int(box.size)))
            } else {
                guard let tail = read(entry.moofOffset + Int64(initial.count), Int(box.size) - initial.count) else {
                    return .unusable("tfra entry \(i) does not point at a moof")
                }
                var full = Data(capacity: Int(box.size)); full.append(initial); full.append(tail); moof = full
            }
            switch sampleIsSync(moof: moof, trackID: video.trackID, trunNumber: entry.trun, sampleNumber: entry.sample, defaultFlags: trexFlags) {
            case true?: continue
            case false?: return .unusable("tfra entry \(i) (moof at \(entry.moofOffset)) names a sample that is not a sync sample")
            case nil: return .unusable("tfra entry \(i) names a sample its moof does not have")
            }
        }
        return .usable(Self(trackID: video.trackID, timescale: video.timescale, times: entries.map(\.time), moofOffsets: entries.map(\.moofOffset)))
    }

    static func prefetchMoofs(
        url: URL, headers: [String: String], fileSize: Int64, offsets: [Int64],
        timeout: TimeInterval = 10, shouldAbort: (@Sendable () -> Bool)? = nil, onBytes: (@Sendable (Int) -> Void)? = nil
    ) -> [Int64: Data] {
        guard offsets.count > 1, !OriginRequestBudget.shared.requiresSerialRequests(url) else { return [:] }
        var seen = Set<Int64>()
        let unique = offsets.filter { $0 >= 0 && $0 < fileSize && seen.insert($0).inserted }
        guard unique.count > 1 else { return [:] }
        let config = AVIOReader.makeSessionConfig(); config.httpMaximumConnectionsPerHost = max(checkedEntries, unique.count)
        let session = URLSession(configuration: config, delegate: EngineTLS.sessionDelegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let results = OSAllocatedUnfairLock<[Int64: Data]>(initialState: [:])
        DispatchQueue.concurrentPerform(iterations: unique.count) { idx in
            guard shouldAbort?() != true else { return }
            let offset = unique[idx], want = Int(min(Int64(moofProbeReadBytes), fileSize - offset))
            guard want >= 16, let ticket = OriginRequestBudget.shared.tryAcquire(for: url, label: "fmp4-probe") else { return }
            defer { OriginRequestBudget.shared.release(ticket) }
            var req = URLRequest(engineURL: url, timeoutInterval: timeout)
            req.httpMethod = "GET"; req.setValue("bytes=\(offset)-\(offset + Int64(want) - 1)", forHTTPHeaderField: "Range")
            for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
            let fetch = BoundedHTTPFetch(limitPolicy: .clamp(want, cancelOnOvershoot: true), extraHeaders: headers, onResponse: { _, resp in
                guard let http = resp as? HTTPURLResponse else { return .cancel() }
                let ans = AVIOReader.rangeAnswer(http, requestedStart: offset, requestedEnd: offset + Int64(want) - 1)
                return (ans == .honoured || ans == .overWide) ? .allow(reserve: want, cancelAtLimit: ans == .overWide) : .cancel()
            })
            guard let res = fetch.runBlocking(request: req, session: session, timeout: timeout, shouldAbort: shouldAbort),
                  let http = res.httpResponse else { return }
            if !res.data.isEmpty { onBytes?(res.data.count) }
            if [429, 503, 509].contains(http.statusCode) { OriginRequestBudget.shared.noteRefusal(for: url, status: http.statusCode); return }
            guard http.statusCode == 206, res.data.count >= 16,
                  let cr = http.value(forHTTPHeaderField: "Content-Range"), ContentRange(cr)?.start == offset else { return }
            let clipped = res.data.count > want ? Data(res.data.prefix(want)) : res.data
            results.withLock { $0[offset] = clipped }
        }
        return results.withLock { $0 }
    }

    static func shiftOntoIndex(times: [Int64], indexedKeyframes indexed: [Int64]) -> Int64? {
        guard let first = times.first, let firstIndexed = indexed.min() else { return nil }
        let shift = firstIndexed - first, keyframes = Set(indexed), sorted = indexed.sorted()
        for (i, raw) in times.enumerated() {
            let time = raw + shift, next = i + 1 < times.count ? times[i + 1] + shift : Int64.max
            var lo = 0, hi = sorted.count
            while lo < hi { let mid = (lo + hi) / 2; if sorted[mid] < time { lo = mid + 1 } else { hi = mid } }
            if lo < sorted.count, sorted[lo] < next, !keyframes.contains(time) { return nil }
        }
        return shift
    }

    typealias BoxHeader = MP4BoxReader.Header
    static func boxHeader(_ data: Data, at: Int, available: Int64) -> BoxHeader? { MP4BoxReader.header(in: data, at: at) }
    static func children(_ data: Data, from start: Int, to end: Int) -> [(type: String, payload: Range<Int>)] {
        MP4BoxReader.children(in: data, range: start..<end).map { ($0.type, $0.payload) }
    }

    static func videoTracks(moov: Data) -> [(trackID: UInt32, timescale: UInt32)] {
        guard let hdr = MP4BoxReader.header(in: moov, at: 0), hdr.type == "moov" else { return [] }
        return MP4BoxReader.children(in: moov, range: hdr.headerSize..<moov.count).compactMap { trak -> (UInt32, UInt32)? in
            guard trak.type == "trak" else { return nil }
            var trackID: UInt32?, timescale: UInt32?, handler: String?
            for box in MP4BoxReader.children(in: moov, range: trak.payload) {
                if box.type == "tkhd", !box.payload.isEmpty {
                    let at = box.payload.lowerBound + (moov[moov.startIndex + box.payload.lowerBound] == 1 ? 20 : 12)
                    if at + 4 <= box.payload.upperBound { trackID = MP4BoxReader.u32(moov, at: at) }
                } else if box.type == "mdia" {
                    for m in MP4BoxReader.children(in: moov, range: box.payload) {
                        if m.type == "mdhd", !m.payload.isEmpty {
                            let at = m.payload.lowerBound + (moov[moov.startIndex + m.payload.lowerBound] == 1 ? 20 : 12)
                            if at + 4 <= m.payload.upperBound { timescale = MP4BoxReader.u32(moov, at: at) }
                        } else if m.type == "hdlr", m.payload.count >= 12 { handler = MP4BoxReader.fourCC(moov, at: m.payload.lowerBound + 8) }
                    }
                }
            }
            guard handler == "vide", let trackID, let timescale, timescale > 0 else { return nil }
            return (trackID, timescale)
        }
    }

    static func mfraSize(mfro: Data) -> Int64? {
        guard mfro.count == 16, MP4BoxReader.u32(mfro, at: 0) == 16, MP4BoxReader.fourCC(mfro, at: 4) == "mfro" else { return nil }
        let size = Int64(MP4BoxReader.u32(mfro, at: 12))
        return size > 16 ? size : nil
    }

    static func tfraEntries(mfra: Data, trackID: UInt32) -> [(time: Int64, moofOffset: Int64, trun: Int, sample: Int)]? {
        guard let hdr = MP4BoxReader.header(in: mfra, at: 0), hdr.type == "mfra" else { return nil }
        for box in MP4BoxReader.children(in: mfra, range: hdr.headerSize..<mfra.count) where box.type == "tfra" {
            let p = box.payload.lowerBound, end = box.payload.upperBound
            guard p + 16 <= end, MP4BoxReader.u32(mfra, at: p + 4) == trackID else { continue }
            let version = mfra[mfra.startIndex + p], lengths = MP4BoxReader.u32(mfra, at: p + 8)
            let trafB = Int((lengths >> 4) & 3) + 1, trunB = Int((lengths >> 2) & 3) + 1, sampleB = Int(lengths & 3) + 1
            let count = Int(MP4BoxReader.u32(mfra, at: p + 12)), entryBytes = (version == 1 ? 16 : 8) + trafB + trunB + sampleB
            guard count >= 0, count <= (end - p - 16) / max(entryBytes, 1) else { return nil }
            var entries: [(time: Int64, moofOffset: Int64, trun: Int, sample: Int)] = [], at = p + 16
            entries.reserveCapacity(count)
            for _ in 0..<count {
                let time = version == 1 ? Int64(bitPattern: MP4BoxReader.u64(mfra, at: at)) : Int64(MP4BoxReader.u32(mfra, at: at))
                let moof = version == 1 ? Int64(bitPattern: MP4BoxReader.u64(mfra, at: at + 8)) : Int64(MP4BoxReader.u32(mfra, at: at + 4))
                let nums = at + (version == 1 ? 16 : 8) + trafB
                let trun = Int(MP4BoxReader.uInt(mfra, at: nums, count: trunB)), sample = Int(MP4BoxReader.uInt(mfra, at: nums + trunB, count: sampleB))
                at += entryBytes
                if let last = entries.last { guard time >= last.time else { return nil }; if time == last.time { continue } }
                entries.append((time, moof, trun, sample))
            }
            return entries
        }
        return nil
    }

    static func sampleIndices(count: Int) -> [Int] {
        guard count >= 2 else { return [] }
        let n = min(checkedEntries, count - 1)
        return Array(Set((1...n).map { 1 + ($0 * (count - 2)) / n })).sorted()
    }

    static func defaultSampleFlags(moov: Data, trackID: UInt32) -> UInt32? {
        guard let hdr = MP4BoxReader.header(in: moov, at: 0), hdr.type == "moov" else { return nil }
        for mvex in MP4BoxReader.children(in: moov, range: hdr.headerSize..<moov.count) where mvex.type == "mvex" {
            for trex in MP4BoxReader.children(in: moov, range: mvex.payload) where trex.type == "trex" {
                let p = trex.payload.lowerBound
                if p + 24 <= trex.payload.upperBound, MP4BoxReader.u32(moov, at: p + 4) == trackID { return MP4BoxReader.u32(moov, at: p + 20) }
            }
        }
        return nil
    }

    static func sampleIsSync(moof: Data, trackID: UInt32, trunNumber: Int, sampleNumber: Int, defaultFlags: UInt32?) -> Bool? {
        guard trunNumber >= 1, sampleNumber >= 1, let hdr = MP4BoxReader.header(in: moof, at: 0), hdr.type == "moof" else { return nil }
        for traf in MP4BoxReader.children(in: moof, range: hdr.headerSize..<moof.count) where traf.type == "traf" {
            let boxes = MP4BoxReader.children(in: moof, range: traf.payload)
            guard let tfhd = boxes.first(where: { $0.type == "tfhd" }), tfhd.payload.count >= 8,
                  MP4BoxReader.u32(moof, at: tfhd.payload.lowerBound + 4) == trackID else { continue }
            let tfhdFlags = MP4BoxReader.u32(moof, at: tfhd.payload.lowerBound) & 0xFFFFFF
            var trafFlags = defaultFlags
            if tfhdFlags & 0x20 != 0 {
                let at = tfhd.payload.lowerBound + 8 + (tfhdFlags & 0x01 != 0 ? 8 : 0) + (tfhdFlags & 0x02 != 0 ? 4 : 0)
                    + (tfhdFlags & 0x08 != 0 ? 4 : 0) + (tfhdFlags & 0x10 != 0 ? 4 : 0)
                guard at + 4 <= tfhd.payload.upperBound else { return nil }
                trafFlags = MP4BoxReader.u32(moof, at: at)
            }
            let runs = boxes.filter { $0.type == "trun" }
            guard trunNumber <= runs.count else { return nil }
            let trun = runs[trunNumber - 1], p = trun.payload.lowerBound
            guard p + 8 <= trun.payload.upperBound else { return nil }
            let flags = MP4BoxReader.u32(moof, at: p) & 0xFFFFFF
            guard sampleNumber <= Int(MP4BoxReader.u32(moof, at: p + 4)) else { return nil }
            var at = p + 8 + (flags & 0x001 != 0 ? 4 : 0), firstFlags: UInt32?
            if flags & 0x004 != 0 { guard at + 4 <= trun.payload.upperBound else { return nil }; firstFlags = MP4BoxReader.u32(moof, at: at); at += 4 }
            let sampleFlags: UInt32?
            if sampleNumber == 1, let firstFlags { sampleFlags = firstFlags }
            else if flags & 0x400 != 0 {
                let off = (flags & 0x100 != 0 ? 4 : 0) + (flags & 0x200 != 0 ? 4 : 0)
                let flagsAt = at + (sampleNumber - 1) * (off + 4 + (flags & 0x800 != 0 ? 4 : 0)) + off
                guard flagsAt + 4 <= trun.payload.upperBound else { return nil }
                sampleFlags = MP4BoxReader.u32(moof, at: flagsAt)
            } else { sampleFlags = trafFlags }
            return sampleFlags.map { $0 & 0x0001_0000 == 0 }
        }
        return nil
    }
}
