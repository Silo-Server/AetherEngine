import Foundation

/// `IOReader` accounting wrapper below disc recognition so sparse reads count against `ProbeControl`.
final class ProbeIOReader: IOReader, @unchecked Sendable {
    private let reader: IOReader, control: ProbeControl, closesReader: Bool

    init(reader: IOReader, control: ProbeControl, closesReader: Bool = false) {
        self.reader = reader; self.control = control; self.closesReader = closesReader
        control.interrupt { reader.cancel() }
    }

    var discImageProbeEnabled: Bool { reader.discImageProbeEnabled }
    var discDirectory: DiscDirectoryReader? { reader as? DiscDirectoryReader }
    var wrappedReader: IOReader { reader }
    func counting(_ other: IOReader) -> IOReader { ProbeIOReader(reader: other, control: control) }
    func countingScan(of folder: DiscDirectoryReader) -> ProbeDiscDirectory { ProbeDiscDirectory(folder: folder, control: control) }

    func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
        do {
            let allowed = try control.inputAllowance(size)
            let count = autoreleasepool { reader.read(buffer, size: allowed) }
            try control.consumedInput(count, requested: allowed); return count
        } catch { return -1 }
    }

    func seek(offset: Int64, whence: Int32) -> Int64 {
        guard !control.isStopped else { return -1 }
        let res = autoreleasepool { reader.seek(offset: offset, whence: whence) }
        return control.isStopped ? -1 : res
    }
    func cancel() {}
    func close() { if closesReader { reader.close() } }
}

/// Counts recognition-scan files against `ProbeControl` and stops opening once cancelled (#1033).
final class ProbeDiscDirectory: DiscDirectoryReader, @unchecked Sendable {
    private let folder: DiscDirectoryReader, control: ProbeControl, lock = NSLock()
    private var scanning = true

    init(folder: DiscDirectoryReader, control: ProbeControl) { self.folder = folder; self.control = control }
    var discFiles: [(path: String, size: Int64)] { folder.discFiles }
    var preferredPlaylist: String? { folder.preferredPlaylist }
    func endScan() { lock.withLock { scanning = false } }

    func openDiscFile(_ path: String) -> IOReader? {
        guard lock.withLock({ scanning }) else { return folder.openDiscFile(path) }
        guard !control.isStopped, let file = folder.openDiscFile(path) else { return nil }
        return ProbeIOReader(reader: file, control: control, closesReader: true)
    }
    func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 { -1 }
    func seek(offset: Int64, whence: Int32) -> Int64 { -1 }
    func close() {}
}

/// Non-speculative HTTP `IOReader` for metadata/preview probes (#860, #927).
final class ProbeHTTPReader: IOReader, @unchecked Sendable {
    static let rangeCeiling = 4 * 1024 * 1024
    private let reader: AVIOReader, isDiscImageURL: Bool

    var discImageProbeEnabled: Bool {
        isDiscImageURL || reader.openSuggestsDiscImage || DiscImageMediaType.isDiscImage(contentType: reader.openResponseContentType)
    }

    init(url: URL, headers: [String: String], control: ProbeControl, boundedWindowBytes: Int? = nil) {
        isDiscImageURL = Demuxer.isDiscImageURL(url)
        reader = AVIOReader(
            url: url, extraHeaders: headers, label: "probe", chunkSize: 64 * 1024, prefetchEnabled: false,
            chunkRequestTimeout: 2, chunkMaxRetries: 1, boundedInitialFetch: boundedWindowBytes.map { Int64($0) },
            windowHighWater: boundedWindowBytes, probeControl: control,
            probeRangeCeiling: boundedWindowBytes == nil ? Self.rangeCeiling : nil)
    }

    func open() throws { try reader.open() }
    func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
        guard let buffer else { return -1 }
        let n = reader.read(into: buffer, size: size); return n == FFmpegErr.eof ? 0 : n
    }
    func seek(offset: Int64, whence: Int32) -> Int64 { reader.seek(offset: offset, whence: whence) }
    func cancel() { reader.markClosed() }
    func close() { reader.markClosed(); reader.finishProbeTransfers(); reader.close() }
}
