// Only with the DualLayerDolbyVision trait (off by default).
#if DualLayerDolbyVision
import Foundation
import CoreMedia
import CoreVideo

/// Per-frame check (`AETHER_DM_DIGEST`) that attached display metadata matches the demuxed source RPU.
final class DoviDmPassthroughProbe: @unchecked Sendable {

    static let shared = DoviDmPassthroughProbe()

    struct Frame: Sendable {
        let n: Int, ptsMs: Int64, attachedCrc: UInt32, attachedBytes: Int, sourceCrc: UInt32?
        let line: String, json: String
        let unexpected: [DoviDmDifference], normalised: [DoviDmDifference], all: [DoviDmDifference]
    }

    struct Summary: Sendable {
        var frames = 0, withAttachment = 0, withSource = 0, passing = 0, unreadable = 0, normalisedFrames = 0
        var normalisedFields: [String: Int] = [:], levelFrames: [Int: Int] = [:]
        var unexpectedFields: [String: Int] = [:], changedFields: [String: Int] = [:], cmVersions: [String: Int] = [:]
    }

    enum Mode: Sendable { case off, log, hex }

    let mode: Mode
    private let filePath: String?, lock = NSLock(), sink: (@Sendable (Frame) -> Void)?
    private var sources: [Int64: [UInt8]] = [:], sourceRing: [Int64] = [], ringHead = 0
    private var fileHandle: FileHandle?, counter = 0, summary = Summary()
    private static let sourceCapacity = 4096

    init(environment: [String: String] = ProcessInfo.processInfo.environment, sink: (@Sendable (Frame) -> Void)? = nil) {
        self.sink = sink
        let env = environment["AETHER_DM_DIGEST"]
        mode = (env == nil || env == "" || env == "0") ? .off : (env == "hex" ? .hex : .log)
        filePath = environment["AETHER_DM_DIGEST_FILE"]
    }

    var isOn: Bool { mode != .off || sink != nil }

    func noteSource(key: Int64, rpu: [UInt8]?) {
        guard isOn, let rpu else { return }
        lock.withLock {
            if sources[key] == nil {
                if sourceRing.count < Self.sourceCapacity { sourceRing.append(key) }
                else { sources[sourceRing[ringHead]] = nil; sourceRing[ringHead] = key; ringHead = (ringHead + 1) % Self.sourceCapacity }
            }
            sources[key] = rpu
        }
    }

    @discardableResult
    func observe(buffer: CVPixelBuffer, key: Int64, pts: CMTime) -> Frame? {
        guard isOn else { return nil }
        let attached = (CVBufferCopyAttachment(buffer, DoviDisplayMetadata.rpuDataKey as CFString, nil) as? Data).map { [UInt8]($0) }
        let (source, n): ([UInt8]?, Int) = lock.withLock { counter += 1; return (sources[key], counter) }

        let ptsMs = pts.isNumeric ? Int64((pts.seconds * 1000).rounded()) : -1
        var unexpected: [DoviDmDifference] = [], normalised: [DoviDmDifference] = [], all: [DoviDmDifference] = []
        let out = attached.flatMap(DoviDmDigest.read(rpu:)), src = source.flatMap(DoviDmDigest.read(rpu:))
        if let src, let out {
            all = DoviDmDigest.differences(source: src, output: out)
            for d in all where !DoviDmDigest.isExpectedChange(d.name) {
                if DoviDmDigest.isNormalisedChange(d) { normalised.append(d) } else { unexpected.append(d) }
            }
        }

        let attachedCrc = attached.map(DoviDmDigest.crc32), sourceCrc = source.map(DoviDmDigest.crc32)
        let verdict = attached == nil ? "no-attachment"
            : (out == nil ? "attached-unreadable"
               : (src == nil ? "no-source" : (!unexpected.isEmpty ? "FAIL" : (normalised.isEmpty ? "pass" : "normalised"))))

        var line = "[dm-digest] n=\(n) pts=\(ptsMs) \(verdict) out_crc=\(attachedCrc.map { String(format: "%08x", $0) } ?? "-") out_bytes=\(attached?.count ?? 0)"
        if let sourceCrc { line += " src_crc=\(String(format: "%08x", sourceCrc))" }
        if let out { line += " " + DoviDmDigest.compact(out) }
        line += " " + staticHDR(buffer)
        if !unexpected.isEmpty { line += " UNEXPECTED[" + formatDiffs(unexpected) + "]" }
        if !normalised.isEmpty { line += " NORMALISED[" + formatDiffs(normalised) + "]" }
        if !all.isEmpty { line += " changed=" + all.map(\.name).joined(separator: ",") }
        if mode == .hex {
            if let attached { line += " out_hex=" + hex(attached) }
            if let source { line += " src_hex=" + hex(source) }
        }

        let json = (filePath != nil || sink != nil)
            ? jsonLine(n: n, ptsMs: ptsMs, verdict: verdict, attached: attached, source: source, out: out, src: src,
                       unexpected: unexpected, normalised: normalised, all: all) : ""
        let frame = Frame(n: n, ptsMs: ptsMs, attachedCrc: attachedCrc ?? 0, attachedBytes: attached?.count ?? 0,
                          sourceCrc: sourceCrc, line: line, json: json, unexpected: unexpected, normalised: normalised, all: all)

        let due: Bool = lock.withLock {
            summary.frames += 1
            if attached != nil { summary.withAttachment += 1 }
            if source != nil { summary.withSource += 1 }
            if out == nil && attached != nil { summary.unreadable += 1 }
            if verdict == "pass" || verdict == "normalised" { summary.passing += 1 }
            if verdict == "normalised" { summary.normalisedFrames += 1 }
            if let out {
                for l in out.levels { summary.levelFrames[l, default: 0] += 1 }
                summary.cmVersions[DoviDmDigest.cmVersion(out), default: 0] += 1
            }
            for d in unexpected { summary.unexpectedFields[d.name, default: 0] += 1 }
            for d in normalised { summary.normalisedFields[d.name, default: 0] += 1 }
            for d in all { summary.changedFields[d.name, default: 0] += 1 }
            return summary.frames % 120 == 0
        }

        if mode != .off { EngineLog.emitLazy(line, category: .swPlayback); if due { emitSummary() } }
        if filePath != nil { appendToFile(json) }
        sink?(frame)
        return frame
    }

    func currentSummary() -> Summary { lock.withLock { summary } }

    func emitSummary() {
        let s = currentSummary()
        func fmt<K: Comparable>(_ d: [K: Int], prefix: String = "") -> String {
            d.sorted { $0.key < $1.key }.map { "\(prefix)\($0.key)=\($0.value)" }.joined(separator: ",")
        }
        let un = fmt(s.unexpectedFields), nf = fmt(s.normalisedFields), ch = fmt(s.changedFields)
        EngineLog.emitLazy("[dm-digest] summary frames=\(s.frames) attached=\(s.withAttachment) source=\(s.withSource) pass=\(s.passing) normalised=\(s.normalisedFrames) unreadable=\(s.unreadable) levels{\(fmt(s.levelFrames, prefix: "L"))} cm{\(fmt(s.cmVersions))} unexpected{\(un.isEmpty ? "none" : un)} normalised{\(nf.isEmpty ? "none" : nf)} changed{\(ch.isEmpty ? "none" : ch)}", category: .swPlayback)
    }

    func flush() {
        if mode != .off { emitSummary() }
        lock.withLock {
            try? fileHandle?.close(); fileHandle = nil
            summary = Summary(); counter = 0; sources.removeAll(); sourceRing.removeAll(); ringHead = 0
        }
    }

    private func formatDiffs(_ diffs: [DoviDmDifference]) -> String {
        diffs.map { "\($0.name): \($0.source ?? "-") -> \($0.output ?? "-")" }.joined(separator: "; ")
    }

    private func staticHDR(_ buffer: CVPixelBuffer) -> String {
        func data(_ k: CFString) -> [UInt8]? { (CVBufferCopyAttachment(buffer, k, nil) as? Data).map { [UInt8]($0) } }
        func str(_ k: CFString) -> String { (CVBufferCopyAttachment(buffer, k, nil) as? String) ?? "-" }
        let mdcv = data(kCVImageBufferMasteringDisplayColorVolumeKey).map(hex) ?? "-"
        let cll = data(kCVImageBufferContentLightLevelInfoKey).flatMap { $0.count >= 4 ? "\(Int($0[0]) << 8 | Int($0[1]))/\(Int($0[2]) << 8 | Int($0[3]))" : nil } ?? "-"
        return "hdr10{mdcv=\(mdcv) cll=\(cll) prim=\(str(kCVImageBufferColorPrimariesKey)) tf=\(str(kCVImageBufferTransferFunctionKey)) mtx=\(str(kCVImageBufferYCbCrMatrixKey))}"
    }

    private static let hexDigits = Array("0123456789abcdef".utf8)
    private func hex(_ b: [UInt8]) -> String {
        var out = [UInt8](repeating: 0, count: b.count * 2)
        for (i, byte) in b.enumerated() { out[2 * i] = Self.hexDigits[Int(byte >> 4)]; out[2 * i + 1] = Self.hexDigits[Int(byte & 0x0F)] }
        return String(decoding: out, as: UTF8.self)
    }

    private func appendToFile(_ json: String) {
        guard let filePath else { return }
        lock.withLock {
            if fileHandle == nil {
                if !FileManager.default.fileExists(atPath: filePath) { FileManager.default.createFile(atPath: filePath, contents: nil) }
                fileHandle = FileHandle(forWritingAtPath: filePath); _ = try? fileHandle?.seekToEnd()
            }
            fileHandle?.write(Data((json + "\n").utf8))
        }
    }

    private func jsonLine(n: Int, ptsMs: Int64, verdict: String, attached: [UInt8]?, source: [UInt8]?,
                          out: DoviDmReading?, src: DoviDmReading?, unexpected: [DoviDmDifference],
                          normalised: [DoviDmDifference], all: [DoviDmDifference]) -> String {
        var obj: [String: Any] = ["n": n, "pts_ms": ptsMs, "verdict": verdict,
                                  "unexpected": unexpected.map(\.name), "normalised": normalised.map(\.name), "changed": all.map(\.name)]
        if let attached { obj["out_hex"] = hex(attached) }
        if let source { obj["src_hex"] = hex(source) }
        if let out { obj["out"] = Dictionary(uniqueKeysWithValues: out.fields.map { ($0.name, $0.value) }) }
        if let src { obj["src"] = Dictionary(uniqueKeysWithValues: src.fields.map { ($0.name, $0.value) }) }
        return String(decoding: (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data(), as: UTF8.self)
    }
}

@_spi(Diagnostics)
public struct DmPassthroughReport: Sendable {
    public let frames: Int, withAttachment: Int, withSource: Int, passing: Int, unreadable: Int, normalisedFrames: Int
    public let levelFrames: [Int: Int], cmVersions: [String: Int]
    public let unexpectedFields: [String: Int], normalisedFields: [String: Int], changedFields: [String: Int]
}

extension AetherEngine {
    @_spi(Diagnostics)
    public nonisolated static func dmPassthroughReport() -> DmPassthroughReport {
        let s = DoviDmPassthroughProbe.shared.currentSummary()
        DoviDmPassthroughProbe.shared.flush()
        return DmPassthroughReport(frames: s.frames, withAttachment: s.withAttachment, withSource: s.withSource,
                                   passing: s.passing, unreadable: s.unreadable, normalisedFrames: s.normalisedFrames,
                                   levelFrames: s.levelFrames, cmVersions: s.cmVersions, unexpectedFields: s.unexpectedFields,
                                   normalisedFields: s.normalisedFields, changedFields: s.changedFields)
    }
}
#endif
