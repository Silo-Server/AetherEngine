import Foundation

struct UDFEntry: Equatable {
    let name: String, isDir: Bool, icbBlock: Int, icbPartRef: Int
}

/// Read-only UDF 2.50 reader for Blu-ray BDMV (sector size 2048, tag-id validated).
final class UDFReader {
    nonisolated(unsafe) static var diagnostics = false
    private func dbg(_ line: @autoclosure () -> String) {
        if UDFReader.diagnostics { EngineLog.emitLazy("[udf] \(line())", category: .demux) }
    }

    private let reader: IOReader
    private let ss = 2048
    private var physPartStart: [Int: Int] = [:]
    private struct PartMap { let isMetadata: Bool; let physicalPartNumber: Int; let metadataFileBlock: Int }
    private var partMaps: [PartMap] = []
    private var metaExtents: [(start: Int, blocks: Int)] = []
    private var fsdBlock = 0, fsdPartRef = 0, rootBlock = 0, rootPartRef = 0

    init(reader: IOReader) throws {
        self.reader = reader
        try parseVolumeStructure()
    }

    func list(path: [String]) throws -> [UDFEntry] {
        var (block, partRef) = (rootBlock, rootPartRef)
        for name in path {
            let entries = try readDirectory(block: block, partRef: partRef)
            guard let next = entries.first(where: { $0.isDir && $0.name == name }) else { throw DiscError.directoryNotFound(name) }
            (block, partRef) = (next.icbBlock, next.icbPartRef)
        }
        return try readDirectory(block: block, partRef: partRef)
    }

    func extents(of entry: UDFEntry) throws -> [(offset: Int64, length: Int64)] {
        let fe = try readFileEntry(block: entry.icbBlock, partRef: entry.icbPartRef)
        return try fe.allocationExtents.map { ext in
            let sector = try resolve(block: ext.block, partRef: ext.longPartRef ?? fe.partRef)
            return (offset: Int64(sector) * Int64(ss), length: Int64(ext.length))
        }
    }

    private func readSector(_ s: Int) throws -> [UInt8] {
        guard reader.seek(offset: Int64(s) * Int64(ss), whence: SEEK_SET) >= 0 else { throw DiscError.malformed("seek \(s)") }
        var buf = [UInt8](repeating: 0, count: ss), got = 0
        try buf.withUnsafeMutableBufferPointer { p in
            while got < ss {
                let n = reader.read(p.baseAddress!.advanced(by: got), size: Int32(ss - got))
                if n == 0 { break }; if n < 0 { throw DiscError.malformed("read \(s)") }
                got += Int(n)
            }
        }
        guard got == ss else { throw DiscError.malformed("short read at sector \(s)") }
        return buf
    }

    private func tagID(_ b: [UInt8], at off: Int = 0) -> Int { off + 2 <= b.count ? Int(b[off]) | (Int(b[off + 1]) << 8) : -1 }
    private func u16(_ b: [UInt8], _ i: Int) -> Int { Int(b[i]) | (Int(b[i + 1]) << 8) }
    private func u32(_ b: [UInt8], _ i: Int) -> Int { Int(b[i]) | (Int(b[i + 1]) << 8) | (Int(b[i + 2]) << 16) | (Int(b[i + 3]) << 24) }

    private func parseVolumeStructure() throws {
        let avdp = try readSector(256)
        guard tagID(avdp) == 2 else { throw DiscError.notUDF }
        let vdsLen = u32(avdp, 16), vdsLoc = u32(avdp, 20)
        let vdsSectors = min(max(1, vdsLen / ss), 256) // audit NET-11
        var lvd: [UInt8]?
        vds: for i in 0..<vdsSectors {
            let d = try readSector(vdsLoc + i)
            switch tagID(d) {
            case 5: physPartStart[u16(d, 22)] = u32(d, 188)
            case 6: lvd = d
            case 8: break vds
            default: break
            }
        }
        guard let lvd else { throw DiscError.malformed("no LVD") }
        fsdBlock = u32(lvd, 252); fsdPartRef = u16(lvd, 256)
        var off = 440
        for _ in 0..<min(u32(lvd, 268), 64) {
            guard off + 2 <= lvd.count else { break }
            let type = Int(lvd[off]), len = Int(lvd[off + 1])
            guard len > 0, off + len <= lvd.count else { break }
            if type == 1, len >= 6 { // audit NET-4
                partMaps.append(PartMap(isMetadata: false, physicalPartNumber: u16(lvd, off + 4), metadataFileBlock: 0))
            } else if type == 2, len >= 44 {
                partMaps.append(PartMap(isMetadata: true, physicalPartNumber: u16(lvd, off + 38), metadataFileBlock: u32(lvd, off + 40)))
            } else {
                partMaps.append(PartMap(isMetadata: false, physicalPartNumber: 0, metadataFileBlock: 0))
            }
            off += len
        }
        for pm in partMaps where pm.isMetadata {
            guard let physStart = physPartStart[pm.physicalPartNumber] else { continue }
            let metaFE = try readFileEntryRaw(sector: physStart + pm.metadataFileBlock)
            metaExtents = metaFE.allocationExtents.map { (start: physStart + $0.block, blocks: $0.length / ss) }
        }
        dbg("vds loc=\(vdsLoc) len=\(vdsLen) sectors=\(vdsSectors) phys=\(physPartStart) metaExtents=\(metaExtents)")
        let fsdSector = try resolve(block: fsdBlock, partRef: fsdPartRef)
        let fsd = try readSector(fsdSector)
        dbg("fsd sector=\(fsdSector) tag=\(tagID(fsd))")
        guard tagID(fsd) == 256 else { throw DiscError.malformed("no FSD") }
        rootBlock = u32(fsd, 404); rootPartRef = u16(fsd, 408)
    }

    private func resolve(block: Int, partRef: Int) throws -> Int {
        guard partRef < partMaps.count else { throw DiscError.malformed("partRef \(partRef)") }
        let pm = partMaps[partRef]
        if !pm.isMetadata {
            guard let start = physPartStart[pm.physicalPartNumber] else { throw DiscError.malformed("phys part") }
            return start + block
        }
        var remaining = block
        for ext in metaExtents {
            if remaining < ext.blocks { return ext.start + remaining }
            remaining -= ext.blocks
        }
        throw DiscError.malformed("metadata block \(block) out of range")
    }

    private struct AllocExt { let block: Int, length: Int, longPartRef: Int? }
    private struct FE { let partRef: Int, allocationExtents: [AllocExt] }

    private func readFileEntry(block: Int, partRef: Int) throws -> FE {
        let sector = try resolve(block: block, partRef: partRef)
        let raw = try readFileEntryRaw(sector: sector, recordingPartRef: partRef)
        return FE(partRef: partRef, allocationExtents: raw.allocationExtents)
    }

    private func readFileEntryRaw(sector: Int, recordingPartRef: Int? = nil) throws -> FE {
        let d = try readSector(sector), tid = tagID(d)
        guard tid == 261 || tid == 266 else { throw DiscError.malformed("not a file entry @\(sector): tag \(tid)") }
        let adType = u16(d, 34) & 0x07
        let (lEAOff, lADOff, adBase) = tid == 266 ? (208, 212, 216) : (168, 172, 176)
        let lEA = u32(d, lEAOff), lAD = u32(d, lADOff)
        var exts: [AllocExt] = []
        try parseAllocDescriptors(d, start: adBase + lEA, length: lAD, adType: adType,
                                  recordingPartRef: recordingPartRef, into: &exts)
        dbg("FE @\(sector): tag=\(tid) adType=\(adType) lEA=\(lEA) lAD=\(lAD) exts=\(exts.count)")
        return FE(partRef: 0, allocationExtents: exts)
    }

    private func parseAllocDescriptors(_ buf: [UInt8], start: Int, length: Int, adType: Int,
                                       recordingPartRef: Int?, into exts: inout [AllocExt], depth: Int = 0) throws {
        let stride = adType == 1 ? 16 : 8, end = min(start + length, buf.count)
        var p = start
        while p + stride <= end {
            let lenField = u32(buf, p), extType = (lenField >> 30) & 0x3, len = lenField & 0x3fff_ffff
            let blk = u32(buf, p + 4), longRef: Int? = adType == 1 ? u16(buf, p + 8) : nil
            if extType == 3 {
                guard depth < 16, len > 0, let pref = longRef ?? recordingPartRef,
                      let contSector = try? resolve(block: blk, partRef: pref) else { break }
                let aed = try readSector(contSector)
                guard tagID(aed) == 258 else { break }
                try parseAllocDescriptors(aed, start: 24, length: u32(aed, 20), adType: adType,
                                          recordingPartRef: recordingPartRef, into: &exts, depth: depth + 1)
                break
            }
            if len == 0 { break }
            exts.append(AllocExt(block: blk, length: len, longPartRef: longRef))
            p += stride
        }
    }

    private func readDirectory(block: Int, partRef: Int) throws -> [UDFEntry] {
        let fe = try readFileEntry(block: block, partRef: partRef), maxDirBytes = 8 * 1024 * 1024
        var data: [UInt8] = []
        for ext in fe.allocationExtents {
            var remaining = ext.length, s = try resolve(block: ext.block, partRef: ext.longPartRef ?? fe.partRef)
            while remaining > 0 {
                guard data.count < maxDirBytes else { throw DiscError.malformed("directory too large") }
                let chunk = try readSector(s), take = min(remaining, ss)
                data += chunk.prefix(take); remaining -= take; s += 1
            }
        }
        var out: [UDFEntry] = [], p = 0
        while p + 38 <= data.count {
            guard tagID(data, at: p) == 257 else { break }
            let chars = Int(data[p + 18]), lfi = Int(data[p + 19]), liu = u16(data, p + 36)
            let nameOff = p + 38 + liu
            if (chars & 0x08) == 0, lfi > 0, nameOff + lfi <= data.count {
                let comp = data[nameOff], bytes = Array(data[(nameOff + 1)..<(nameOff + lfi)])
                let name = comp == 16
                    ? String(decoding: stride(from: 0, to: bytes.count - 1, by: 2).map { UInt16(bytes[$0]) << 8 | UInt16(bytes[$0 + 1]) }, as: UTF16.self)
                    : String(decoding: bytes, as: UTF8.self)
                out.append(UDFEntry(name: name, isDir: (chars & 0x02) != 0,
                                    icbBlock: u32(data, p + 24), icbPartRef: u16(data, p + 28)))
            }
            var fidLen = 38 + liu + lfi
            if fidLen % 4 != 0 { fidLen += 4 - (fidLen % 4) }
            guard fidLen > 0 else { break }
            p += fidLen
        }
        return out
    }
}
