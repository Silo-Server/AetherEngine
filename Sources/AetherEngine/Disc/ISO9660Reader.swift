import Foundation

struct DiscFile: Equatable, Sendable { let name: String; let startSector: Int; let length: Int }

enum DiscError: Error, Equatable, CustomStringConvertible, LocalizedError {
    case notISO9660, notUDF, directoryNotFound(String), malformed(String)
    var description: String {
        switch self {
        case .notISO9660: "Disc: not an ISO9660 filesystem"
        case .notUDF: "Disc: not a UDF filesystem"
        case .directoryNotFound(let path): "Disc: directory not found (\(path))"
        case .malformed(let reason): "Disc: malformed structure (\(reason))"
        }
    }
    var errorDescription: String? { description }
}

/// Read-only ISO9660 (ECMA-119) reader for the DVD-Video bridge filesystem.
final class ISO9660Reader {
    private let reader: IOReader
    let sectorSize: Int
    private let rootLBA: Int, rootLength: Int
    private static let maxExtentBytes = 8 * 1024 * 1024 // audit NET-5

    init(reader: IOReader) throws {
        self.reader = reader
        let pvd = try Self.readBytes(reader, at: 16 * 2048, count: 2048)
        guard pvd.count >= 190, Array(pvd[1..<6]) == Array("CD001".utf8) else { throw DiscError.notISO9660 }
        let bs = Int(pvd[128]) | (Int(pvd[129]) << 8)
        self.sectorSize = bs > 0 ? bs : 2048
        guard let rootLBA = Self.le32(pvd, 158), let rootLength = Self.le32(pvd, 166) else {
            throw DiscError.malformed("truncated root directory record")
        }
        guard rootLength > 0 else { throw DiscError.malformed("empty root directory") }
        self.rootLBA = rootLBA; self.rootLength = rootLength
    }

    func list(directory: String) throws -> [DiscFile] {
        let root = parseRecords(try readExtent(lba: rootLBA, length: rootLength))
        guard let dir = root.first(where: { $0.isDir && $0.name == directory }) else { throw DiscError.directoryNotFound(directory) }
        return parseRecords(try readExtent(lba: dir.lba, length: dir.length))
            .filter { !$0.isDir }.map { DiscFile(name: $0.name, startSector: $0.lba, length: $0.length) }
    }

    private struct Record { let name: String; let isDir: Bool; let lba: Int; let length: Int }

    private func parseRecords(_ data: [UInt8]) -> [Record] {
        var out: [Record] = [], pos = 0
        while pos < data.count {
            let recLen = Int(data[pos])
            if recLen == 0 {
                let next = ((pos / 2048) + 1) * 2048
                if next >= data.count { break }; pos = next; continue
            }
            guard pos + recLen <= data.count, recLen >= 34 else { break }
            let lenFI = Int(data[pos + 32])
            guard pos + 33 + lenFI <= data.count,
                  let lba = Self.le32(data, pos + 2), let length = Self.le32(data, pos + 10) else { break }
            let isDir = (data[pos + 25] & 0x02) != 0
            let idBytes = Array(data[(pos + 33)..<(pos + 33 + lenFI)])
            pos += recLen
            if lenFI == 1, idBytes[0] <= 1 { continue }
            var name = String(decoding: idBytes, as: UTF8.self)
            if let semi = name.firstIndex(of: ";") { name = String(name[..<semi]) }
            out.append(Record(name: name, isDir: isDir, lba: lba, length: length))
        }
        return out
    }

    private func readExtent(lba: Int, length: Int) throws -> [UInt8] {
        guard length >= 0, length <= Self.maxExtentBytes else {
            throw DiscError.malformed("extent length \(length) exceeds \(Self.maxExtentBytes) bytes")
        }
        return try Self.readBytes(reader, at: lba * sectorSize, count: length)
    }

    private static func readBytes(_ reader: IOReader, at offset: Int, count: Int) throws -> [UInt8] {
        guard reader.seek(offset: Int64(offset), whence: SEEK_SET) >= 0 else { throw DiscError.malformed("seek failed at \(offset)") }
        var buf = [UInt8](repeating: 0, count: count), got = 0
        try buf.withUnsafeMutableBufferPointer { ptr in
            while got < count {
                let n = reader.read(ptr.baseAddress!.advanced(by: got), size: Int32(min(count - got, 1 << 20)))
                if n == 0 { break }; if n < 0 { throw DiscError.malformed("read error at \(offset + got)") }
                got += Int(n)
            }
        }
        if got < count { buf.removeLast(count - got) }
        return buf
    }

    private static func le32(_ b: [UInt8], _ i: Int) -> Int? {
        guard i >= 0, i + 3 < b.count else { return nil }
        return Int(b[i]) | (Int(b[i + 1]) << 8) | (Int(b[i + 2]) << 16) | (Int(b[i + 3]) << 24)
    }
}
