import CryptoKit
import Foundation

/// Headers and seek indexes of Matroska files the host named (`LoadOptions.sourceIdentity`), kept in Caches across
/// sessions and launches. An open that finds its file here reads neither from the origin.
final class SourceIndexCache: @unchecked Sendable {
    static let shared = SourceIndexCache(directory: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
        .first?.appendingPathComponent("AetherSourceIndex", isDirectory: true))
    /// Enough for the header, the tracks and the first cluster the open reads.
    static let headBytes = 1024 * 1024
    static let totalByteCap = 96 * 1024 * 1024

    private struct Header: Codable { let contentLength: Int64, headCount: Int, tailStart: Int64, contentType: String? }

    private let directory: URL?, totalByteCap: Int
    private let queue = DispatchQueue(label: "aether.source-index-cache", qos: .utility)

    init(directory: URL?, totalByteCap: Int = SourceIndexCache.totalByteCap) {
        self.directory = directory; self.totalByteCap = totalByteCap
    }

    /// What an open leaves worth keeping: a Matroska header and the whole trailing index, nil when either is missing.
    /// `trailingStart` comes from the file, so a damaged one can point anywhere.
    static func entry(head: Data, tail: ResidentSpan?, contentLength: Int64, contentType: String?) -> PrewarmedSource? {
        guard contentLength > 0, SourcePrewarmPlan.isMatroska(head), let tail, tail.end == contentLength,
              let trailingStart = SourcePrewarmPlan.firstTrailingObject(head: head, headEnd: Int64(head.count)),
              tail.start <= trailingStart, trailingStart < contentLength else { return nil }
        let index = Data(tail.data.suffix(Int(contentLength - trailingStart)))
        return PrewarmedSource(
            head: ResidentSpan(start: 0, data: Data(head.prefix(headBytes))),
            tail: ResidentSpan(start: trailingStart, data: index),
            contentLength: contentLength, requestHeaders: [:], resolvedURL: nil, contentType: contentType)
    }

    /// Runs behind every write and removal asked for before it, so a discarded entry is never served.
    func source(for identity: String, requestHeaders: [String: String]) -> PrewarmedSource? {
        queue.sync { read(identity, requestHeaders: requestHeaders) }
    }

    private func read(_ identity: String, requestHeaders: [String: String]) -> PrewarmedSource? {
        guard let file = file(for: identity), let data = try? Data(contentsOf: file, options: .mappedIfSafe),
              let newline = data.firstIndex(of: 0x0A),
              let header = try? JSONDecoder().decode(Header.self, from: data[data.startIndex..<newline]) else { return nil }
        let body = data[(newline + 1)...]
        guard header.headCount > 0, body.count > header.headCount,
              header.tailStart + Int64(body.count - header.headCount) == header.contentLength else {
            remove(identity); return nil
        }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
        return PrewarmedSource(
            head: ResidentSpan(start: 0, data: Data(body.prefix(header.headCount))),
            tail: ResidentSpan(start: header.tailStart, data: Data(body.dropFirst(header.headCount))),
            contentLength: header.contentLength, requestHeaders: requestHeaders, resolvedURL: nil,
            contentType: header.contentType)
    }

    func store(_ source: PrewarmedSource, for identity: String) {
        guard let file = file(for: identity), let directory, let tail = source.tail, source.byteCount <= totalByteCap,
              let header = try? JSONEncoder().encode(Header(
                contentLength: source.contentLength, headCount: source.head.data.count, tailStart: tail.start,
                contentType: source.contentType)) else { return }
        queue.async {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            guard (try? (header + Data([0x0A]) + source.head.data + tail.data).write(to: file, options: .atomic)) != nil else { return }
            EngineLog.emitLazy("[SourceIndexCache] kept head=\(source.head.data.count)B index=\(tail.data.count)B of \(source.contentLength)B", category: .demux)
            self.trim(in: directory)
        }
    }

    func remove(_ identity: String) {
        guard let file = file(for: identity) else { return }
        queue.async { try? FileManager.default.removeItem(at: file) }
    }

    func removeAll() {
        guard let directory else { return }
        queue.async { try? FileManager.default.removeItem(at: directory) }
    }

    func waitUntilIdleForTesting() { queue.sync {} }

    /// The identity can name a user's file, so only its hash reaches the disk.
    private func file(for identity: String) -> URL? {
        let name = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory?.appendingPathComponent(name)
    }

    private func trim(in directory: URL) {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        let files = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? [])
            .compactMap { url -> (url: URL, used: Date, bytes: Int)? in
                guard let values = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
                return (url, values.contentModificationDate ?? .distantPast, values.fileSize ?? 0)
            }.sorted { $0.used > $1.used }
        var total = 0
        for file in files {
            total += file.bytes
            if total > totalByteCap { try? FileManager.default.removeItem(at: file.url) }
        }
    }
}
