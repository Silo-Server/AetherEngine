import Foundation
import CoreMedia
import os
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
import AetherLibswresample

/// Funnels FFmpeg av_log into `EngineLog` under `.ffmpeg` with repeat collapsing.
enum FFmpegLogBridge {
    private struct State: Sendable { var lastLine: String?; var repeatCount = 0; var printPrefixState: Int32 = 1 }
    private static let state = OSAllocatedUnfairLock(initialState: State())

    static func install(level: Int32 = AV_LOG_WARNING) {
        av_log_set_level(level)
        av_log_set_flags(AV_LOG_PRINT_LEVEL | AV_LOG_SKIP_REPEATED)
        av_log_set_callback { avcl, level, fmt, vl in
            FFmpegLogBridge.handleLogLine(avcl: avcl, level: level, fmt: fmt, vl: vl)
        }
    }

    private static func handleLogLine(avcl: UnsafeMutableRawPointer?, level: Int32, fmt: UnsafePointer<CChar>?, vl: CVaListPointer?) {
        guard level <= av_log_get_level(), let fmt, let vl else { return }
        let formatted: String = withUnsafeTemporaryAllocation(of: CChar.self, capacity: 1024) { buf in
            buf.initialize(repeating: 0)
            state.withLockUnchecked { _ = av_log_format_line2(avcl, level, fmt, vl, buf.baseAddress, Int32(buf.count), &$0.printPrefixState) }
            return buf.withMemoryRebound(to: UInt8.self) { bytes in
                var len = 0
                while len < bytes.count, bytes[len] != 0 { len += 1 }
                if len > 0, bytes[len - 1] == 0x0A { len -= 1 }
                return len > 0 ? String(decoding: bytes[0..<len], as: UTF8.self) : ""
            }
        }
        guard !formatted.isEmpty else { return }
        let action: (emit: Bool, count: Int, previous: String?) = state.withLock { s in
            if formatted == s.lastLine { s.repeatCount &+= 1; return (false, 0, nil) }
            let out = (true, s.repeatCount, s.lastLine)
            s.lastLine = formatted; s.repeatCount = 0
            return out
        }
        guard action.emit else { return }
        if action.count > 0, let prev = action.previous {
            EngineLog.emitLazy("Last message repeated \(action.count) times: \(prev)", category: .ffmpeg)
        }
        EngineLog.emitLazy(formatted, category: .ffmpeg)
    }
}

/// Witnesses which FFmpeg binary answers at runtime against the compiled headers (AE#396).
enum FFmpegRuntimeCheck {
    struct Library: Sendable, Equatable {
        let name: String, compiledMajor: UInt32, loadedVersion: UInt32
        var loadedMajor: UInt32 { loadedVersion >> 16 }
        var loadedVersionString: String { "\(loadedMajor).\((loadedVersion >> 8) & 0xFF).\(loadedVersion & 0xFF)" }
        var matches: Bool { loadedMajor == compiledMajor }
    }

    static var loadedLibraries: [Library] {
        [
            Library(name: "libavcodec", compiledMajor: UInt32(LIBAVCODEC_VERSION_MAJOR), loadedVersion: avcodec_version()),
            Library(name: "libavformat", compiledMajor: UInt32(LIBAVFORMAT_VERSION_MAJOR), loadedVersion: avformat_version()),
            Library(name: "libavutil", compiledMajor: UInt32(LIBAVUTIL_VERSION_MAJOR), loadedVersion: avutil_version()),
            Library(name: "libswresample", compiledMajor: UInt32(LIBSWRESAMPLE_VERSION_MAJOR), loadedVersion: swresample_version()),
        ]
    }

    static var loadedConfiguration: String? { avcodec_configuration().flatMap { String(validatingCString: $0) } }

    static func identity(of library: Library) -> String {
        library.matches ? "\(library.name) \(library.loadedVersionString)"
            : "\(library.name) \(library.loadedVersionString), NOT the \(library.compiledMajor).x this engine was built against"
    }

    static var avcodecIdentity: String {
        loadedLibraries.first { $0.name == "libavcodec" }.map(identity(of:)) ?? "libavcodec (version unavailable)"
    }

    static func mismatchReport(for libraries: [Library], configuration: String?) -> String? {
        let mismatched = libraries.filter { !$0.matches }
        guard !mismatched.isEmpty else { return nil }
        let list = mismatched.map { "\($0.name) compiled against \($0.compiledMajor).x, loaded \($0.loadedVersionString)" }.joined(separator: "; ")
        var text = "ERROR: AetherEngine is executing against a different FFmpeg than it was built against: \(list). "
            + "A second FFmpeg sorts ahead of AetherEngine's frameworks in this executable's link "
            + "(a static archive force-loaded into the binary, or another dependency exporting the same symbols, libVLC among them). "
            + "`nm -m <executable> | grep _avcodec_find_encoder` names the binary that wins and `otool -L <executable>` shows the order; "
            + "link AetherEngine's frameworks first, or remove the second copy. Decoding, encoding and struct layouts are undefined past this point, "
            + "and any message about what this FFmpeg build contains describes that one, not ours."
        if let configuration { text += " Loaded libavcodec configuration: \(configuration)" }
        return text
    }

    static var verdictLine: String {
        let libs = loadedLibraries
        return mismatchReport(for: libs, configuration: loadedConfiguration)
            ?? libs.map { "\($0.name) \($0.loadedVersionString)" }.joined(separator: ", ")
    }

    static func logOnce() { _ = hasLogged }
    private static let hasLogged: Bool = { EngineLog.emitLazy("[FFmpeg] \(verdictLine)", category: .engine); return true }()
}

/// Render a FourCC ('hvc1', 'dvh1', 'mp4a', ...) as printable ASCII; non-printable bytes become '.'.
func fourccString(_ code: FourCharCode) -> String {
    func p(_ b: UInt8) -> UInt8 { (b >= 0x20 && b < 0x7F) ? b : UInt8(ascii: ".") }
    let bytes = (p(UInt8((code >> 24) & 0xFF)), p(UInt8((code >> 16) & 0xFF)), p(UInt8((code >> 8) & 0xFF)), p(UInt8(code & 0xFF)))
    return withUnsafeBytes(of: bytes) { String(decoding: $0, as: UTF8.self) }
}
