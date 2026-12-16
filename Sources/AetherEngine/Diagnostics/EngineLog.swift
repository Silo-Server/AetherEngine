import Foundation
import os

/// Central log sink: os.Logger per category plus optional host handlers (`handler`, `structuredHandler`).
public enum EngineLog {

    public enum Category: String, Sendable, CaseIterable {
        case engine, ffmpeg, session, muxer, demux, scrub
        case hlsServer = "hls.server", audioBridge = "audio.bridge", swPlayback = "sw.playback"
    }

    /// Info reaches the host handlers. Verbose goes only to the system debug log.
    public enum Level: Sendable { case info, verbose }

    private struct Handlers: @unchecked Sendable {
        var handler: ((String) -> Void)?
        var structured: ((String, Category, Level) -> Void)?
    }

    private static let handlers = OSAllocatedUnfairLock(initialState: Handlers())

    /// Runs on the emitting thread. Keep work short and synchronize shared state.
    public static var handler: ((String) -> Void)? {
        get { handlers.withLockUnchecked { $0.handler } }
        set { handlers.withLockUnchecked { $0.handler = newValue } }
    }

    public static var structuredHandler: ((String, Category, Level) -> Void)? {
        get { handlers.withLockUnchecked { $0.structured } }
        set { handlers.withLockUnchecked { $0.structured = newValue } }
    }

    static var hasHostHandler: Bool { handlers.withLock { $0.handler != nil || $0.structured != nil } }

    static func isEnabled(category: Category, level: Level = .info) -> Bool {
        switch level {
        case .info: return hasHostHandler || (osLogs[category]?.isEnabled(type: .default) ?? false)
        case .verbose: return osLogs[category]?.isEnabled(type: .debug) ?? false
        }
    }

    @discardableResult
    public static func registerSecret(_ value: String) -> Bool { LogRedaction.register(value) }
    public static func unregisterSecret(_ value: String) { LogRedaction.unregister(value) }
    public static func redacted(_ line: String) -> String { LogRedaction.redact(line) }

    public static let subsystem: String = "de.superuser404.AetherEngine"
    private static let loggers: [Category: Logger] = Dictionary(
        uniqueKeysWithValues: Category.allCases.map { ($0, Logger(subsystem: subsystem, category: $0.rawValue)) })
    private static let osLogs: [Category: OSLog] = Dictionary(
        uniqueKeysWithValues: Category.allCases.map { ($0, OSLog(subsystem: subsystem, category: $0.rawValue)) })

    // Hosts can pass these functions as callbacks with a String parameter.
    public static func emit(_ line: String) {
        deliver({ line }, category: .engine, level: .info)
    }

    public static func emit(_ line: String, category: Category) {
        deliver({ line }, category: category, level: .info)
    }

    public static func emit(_ line: String, category: Category, level: Level) {
        deliver({ line }, category: category, level: level)
    }

    // A distinct name avoids overload resolution for large interpolated messages.
    static func emitLazy(_ line: @autoclosure () -> String, category: Category = .engine, level: Level = .info) {
        deliver(line, category: category, level: level)
    }

    private static func deliver(_ line: () -> String, category: Category, level: Level) {
        switch level {
        case .info:
            let snapshot = handlers.withLock { $0 }
            let osEnabled = osLogs[category]?.isEnabled(type: .default) ?? false
            guard osEnabled || snapshot.handler != nil || snapshot.structured != nil else { return }
            let redacted = LogRedaction.redact(line())
            if osEnabled { loggers[category]?.log("\(redacted, privacy: .public)") }
            snapshot.handler?(redacted)
            snapshot.structured?(redacted, category, level)
        case .verbose:
            guard let osLog = osLogs[category], osLog.isEnabled(type: .debug) else { return }
            let redacted = LogRedaction.redact(line())
            loggers[category]?.debug("\(redacted, privacy: .public)")
        }
    }
}

extension EngineLog {
    /// Audit NET-114: summarize `URLError` as code + host so failing query credentials are never logged.
    static func summary(of error: Error) -> String {
        let bridged = error as NSError
        guard bridged.domain == NSURLErrorDomain else { return "\(error)" }
        let failing = (bridged.userInfo[NSURLErrorFailingURLErrorKey] as? URL)
            ?? (bridged.userInfo[NSURLErrorFailingURLStringErrorKey] as? String).flatMap(URL.init(string:))
        return "NSURLError \(bridged.code)" + (failing?.host.map { " from \($0)" } ?? "")
    }
}
