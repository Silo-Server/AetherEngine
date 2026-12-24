import Foundation
import Testing
@testable import AetherEngine

@Suite("Seek index kept across sessions")
struct SourceIndexCacheTests {
    private func makeCache(cap: Int = 1 << 20) -> (SourceIndexCache, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        return (SourceIndexCache(directory: directory, totalByteCap: cap), directory)
    }

    private func source(length: Int64 = 10_000, indexBytes: Int = 300, fill: UInt8 = 7) -> PrewarmedSource {
        PrewarmedSource(
            head: ResidentSpan(start: 0, data: Data(repeating: 1, count: 100)),
            tail: ResidentSpan(start: length - Int64(indexBytes), data: Data(repeating: fill, count: indexBytes)),
            contentLength: length, requestHeaders: ["Authorization": "secret"], resolvedURL: nil, contentType: "video/x-matroska")
    }

    @Test("A second open gets the same bytes back, with its own headers")
    func roundTrip() throws {
        let (cache, directory) = makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }
        cache.store(source(), for: "server/42/10000")
        cache.waitUntilIdleForTesting()
        let found = try #require(cache.source(for: "server/42/10000", requestHeaders: ["X": "new"]))
        #expect(found.head == source().head)
        #expect(found.tail == source().tail)
        #expect(found.contentLength == 10_000)
        #expect(found.contentType == "video/x-matroska")
        #expect(found.requestHeaders == ["X": "new"])
        #expect(cache.source(for: "server/43/10000", requestHeaders: [:]) == nil)
    }

    @Test("Neither the identity nor the request headers reach the disk")
    func keepsNamesOffDisk() throws {
        let (cache, directory) = makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }
        cache.store(source(), for: "server/42/10000")
        cache.waitUntilIdleForTesting()
        let file = try #require(try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        #expect(!file.lastPathComponent.contains("42"))
        #expect(try Data(contentsOf: file).range(of: Data("secret".utf8)) == nil)
    }

    @Test("A truncated entry is dropped, not served")
    func dropsTruncatedEntry() throws {
        let (cache, directory) = makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }
        cache.store(source(), for: "a")
        cache.waitUntilIdleForTesting()
        let file = try #require(try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        try Data(contentsOf: file).dropLast(10).write(to: file)
        #expect(cache.source(for: "a", requestHeaders: [:]) == nil)
        cache.waitUntilIdleForTesting()
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test("The least recently used entries make room")
    func trimsOldest() throws {
        let (cache, directory) = makeCache(cap: 1_200)
        defer { try? FileManager.default.removeItem(at: directory) }
        for (age, name) in [(300.0, "old"), (200.0, "middle")] {
            cache.store(source(), for: name)
            cache.waitUntilIdleForTesting()
            for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                let date = try #require(try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                if date > Date(timeIntervalSinceNow: -100) {
                    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: file.path)
                }
            }
        }
        cache.store(source(), for: "new")
        cache.waitUntilIdleForTesting()
        #expect(cache.source(for: "old", requestHeaders: [:]) == nil)
        #expect(cache.source(for: "new", requestHeaders: [:]) != nil)
    }

    @Test("An entry asked for right after it was discarded is gone")
    func discardIsImmediate() {
        let (cache, directory) = makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }
        cache.store(source(), for: "a")
        #expect(cache.source(for: "a", requestHeaders: [:]) != nil)
        cache.removeAll()
        #expect(cache.source(for: "a", requestHeaders: [:]) == nil)
    }

    /// EBML header, an unknown-size Segment, and a SeekHead with one entry at `position` from the segment's data.
    private func matroskaHead(seekPosition: UInt32) -> Data {
        var head = Data([0x1A, 0x45, 0xDF, 0xA3, 0x80])
        head += [0x18, 0x53, 0x80, 0x67, 0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]
        let position = withUnsafeBytes(of: seekPosition.bigEndian) { Array($0) }
        let entry: [UInt8] = [0x53, 0xAB, 0x84, 0x1C, 0x53, 0xBB, 0x6B, 0x53, 0xAC, 0x84] + position
        head += [0x11, 0x4D, 0x9B, 0x74, UInt8(0x80 + entry.count + 3), 0x4D, 0xBB, UInt8(0x80 + entry.count)] + entry
        return head
    }

    @Test("A header that points past the end of the file is not kept, and does not crash", arguments: [
        (UInt32(8_000), true), (9_983, false), (50_000, false), (.max, false),
    ])
    func boundsTheIndexPosition(position: UInt32, kept: Bool) {
        let tail = ResidentSpan(start: 7_000, data: Data(repeating: 9, count: 3_000))
        let entry = SourceIndexCache.entry(
            head: matroskaHead(seekPosition: position), tail: tail, contentLength: 10_000, contentType: nil)
        #expect((entry != nil) == kept)
        if let entry { #expect(entry.tail?.start == 17 + Int64(position)); #expect(entry.tail?.end == 10_000) }
    }

    @Test("An index the open fetched only part of is not kept")
    func partialIndex() {
        let tail = ResidentSpan(start: 9_000, data: Data(repeating: 9, count: 1_000))
        #expect(SourceIndexCache.entry(
            head: matroskaHead(seekPosition: 8_000), tail: tail, contentLength: 10_000, contentType: nil) == nil)
    }
}
