import AetherLibavformat
import AetherLibavutil
import Foundation

/// Bridges an `IOReader` into `AVIOContext` via `avio_alloc_context` callbacks, mirroring `AVIOReader`.
final class CustomIOReaderBridge: AVIOProvider, @unchecked Sendable {
    private let reader: IOReader, preservesSourcePosition: Bool, declaresForwardOnly: Bool
    private static let bufferSize: Int32 = 256 * 1024
    private var buffer: UnsafeMutablePointer<UInt8>?, isClosed = false, isFullyClosed = false
    private(set) var context: UnsafeMutablePointer<AVIOContext>?, isSeekable = true, readDeadlineFired = false
    private var readDeadline = Date.distantFuture, readByteBudget = ReadByteBudget()

    var timeSeekableReader: TimeSeekableIOReader? { reader as? TimeSeekableIOReader }
    var isDASHSource: Bool { reader is DASHVirtualMP4Reader }
    var dashRandomAccessStartsSeconds: [Double] { (reader as? DASHVirtualMP4Reader)?.randomAccessStartsSeconds ?? [] }
    var dashInterleaveLeadSeconds: Double { (reader as? DASHVirtualMP4Reader)?.interleaveLeadSeconds ?? 0 }
    var dashVideoSubsegmentSeconds: Double { (reader as? DASHVirtualMP4Reader)?.videoSubsegmentSeconds ?? 0 }
    var cumulativeBytesFetched: Int64 { (reader as? SourceTransferCounting)?.sourceBytesFetched ?? 0 }
    var readByteBudgetExhausted: Bool { readByteBudget.exhausted }
    var sourceSurvivesReopen: Bool { true }
    var resolvedByteSize: Int64? { let s = callingHost { reader.seek(offset: 0, whence: 65536) }; return s > 0 ? s : nil }
    var currentSourceOffset: Int64? { let h = callingHost { reader.seek(offset: 0, whence: 1) }; return h >= 0 ? h : nil }

    func beginReadDeadline(secondsFromNow seconds: TimeInterval) { readDeadlineFired = false; readDeadline = Date(timeIntervalSinceNow: seconds) }
    func endReadDeadline() { readDeadline = .distantFuture }
    func beginReadByteBudget(_ bytes: Int64) { readByteBudget.begin(bytes) }
    func endReadByteBudget() { readByteBudget.end() }
    private func callingHost<T>(_ body: () -> T) -> T { autoreleasepool { body() } }

    init(reader: IOReader, preservesSourcePosition: Bool = false, declaresForwardOnly: Bool = false) {
        self.reader = reader; self.preservesSourcePosition = preservesSourcePosition; self.declaresForwardOnly = declaresForwardOnly
    }

    func open() throws {
        guard let buf = av_malloc(Int(Self.bufferSize)) else { throw AVIOReaderError.allocationFailed }
        buffer = buf.assumingMemoryBound(to: UInt8.self)
        let opaque = Unmanaged.passUnretained(self).toOpaque()
        guard let ctx = avio_alloc_context(buffer, Self.bufferSize, 0, opaque, customBridgeReadCallback, nil, customBridgeSeekCallback) else {
            av_free(buf); buffer = nil; throw AVIOReaderError.allocationFailed
        }
        context = ctx
        if timeSeekableReader != nil { isSeekable = true; return }
        let here = preservesSourcePosition ? callingHost { reader.seek(offset: 0, whence: 1) } : -1
        let landed = callingHost { reader.seek(offset: max(0, here), whence: 0) }
        isSeekable = landed >= 0
        if declaresForwardOnly, !isSeekable { ctx.pointee.seekable = 0 }
        if preservesSourcePosition, here > 0, landed >= 0, landed != here {
            EngineLog.emitLazy("[Demuxer] custom source reported byte \(here) and answered SEEK_SET with \(landed) (axis mismatch)", category: .demux)
        }
    }

    func markClosed() { guard !isClosed else { return }; isClosed = true; callingHost { reader.cancel() } }

    func close() {
        guard !isFullyClosed else { return }
        isFullyClosed = true; isClosed = true
        if let ctx = context { av_free(ctx.pointee.buffer); avio_context_free(&context) }
        context = nil; buffer = nil
    }

    func performRead(into buf: UnsafeMutablePointer<UInt8>, size: Int32) -> Int32 {
        guard !isClosed else { return -1 }
        if Date() >= readDeadline { readDeadlineFired = true; return -1 }
        guard let allowed = readByteBudget.allowance(size) else { return -1 }
        let n = callingHost { reader.read(buf, size: allowed) }
        if n == 0 { return FFmpegErr.eof }
        readByteBudget.consumed(n); return n
    }

    func performSeek(offset: Int64, whence: Int32) -> Int64 { isClosed ? -1 : callingHost { reader.seek(offset: offset, whence: whence) } }
}

private func customBridgeReadCallback(opaque: UnsafeMutableRawPointer?, buf: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
    guard let opaque, let buf else { return -1 }
    return Unmanaged<CustomIOReaderBridge>.fromOpaque(opaque).takeUnretainedValue().performRead(into: buf, size: size)
}

private func customBridgeSeekCallback(opaque: UnsafeMutableRawPointer?, offset: Int64, whence: Int32) -> Int64 {
    opaque.map { Unmanaged<CustomIOReaderBridge>.fromOpaque($0).takeUnretainedValue().performSeek(offset: offset, whence: whence) } ?? -1
}
