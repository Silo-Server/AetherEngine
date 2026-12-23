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
}
