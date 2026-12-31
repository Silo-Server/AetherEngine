import AetherEngine
import Darwin
import Foundation

final class UncheckedBox<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}

func fmt(_ format: String, _ args: CVarArg...) -> String { String(format: format, arguments: args) }
func printFmt(_ format: String, _ args: CVarArg...) { print(String(format: format, arguments: args)) }

// MARK: - RunLoop, async, signal, and subprocess bridges

/// Drives a `@MainActor` async session on the main run loop so `AetherEngine` executors and Combine stay live.
func runMainActor(_ body: @escaping @MainActor () async -> Int32) -> Int32 {
    let box = UncheckedBox<Int32?>(nil)
    Task { @MainActor in
        box.value = await body()
        CFRunLoopStop(CFRunLoopGetMain())
    }
    CFRunLoopRun()
    return box.value ?? 1
}

/// Runs a Sendable async task off the main actor (`Task.detached` avoids deadlocking top-level `main.swift`).
func runBlocking<T: Sendable>(_ work: @escaping @Sendable () async -> T) -> T {
    let sem = DispatchSemaphore(value: 0), box = UncheckedBox<T?>(nil)
    Task.detached { () async -> Void in box.value = await work(); sem.signal() }
    sem.wait()
    return box.value!
}

func parkUntilSIGINT(_ onStop: @escaping @Sendable () -> Void) -> Never {
    signal(SIGINT, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    source.setEventHandler { onStop(); exit(0) }
    source.resume()
    withExtendedLifetime(source) { RunLoop.main.run() }
    exit(0)
}

func runSubprocess(executable: String, arguments: [String]) -> Result<(status: Int32, output: Data), Error> {
    let proc = Process(), pipe = Pipe()
    proc.executableURL = URL(fileURLWithPath: executable)
    proc.arguments = arguments
    proc.standardOutput = pipe; proc.standardError = pipe
    do { try proc.run() } catch { return .failure(error) }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    proc.waitUntilExit()
    return .success((proc.terminationStatus, data))
}

// MARK: - EngineLog helpers (nonisolated so closures never inherit @MainActor)

func installPrintLogHandler() { EngineLog.handler = { @Sendable line in print(line) } }

func installTimestampedLogHandler() {
    EngineLog.handler = { @Sendable line in
        let ts = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withTime, .withFractionalSeconds])
        print("[\(ts)] \(line)")
    }
}

func installRelativeLogHandler(since epoch: Date = Date()) {
    EngineLog.handler = { @Sendable line in
        print(String(format: "[+%6.2fs] ", Date().timeIntervalSince(epoch)) + line)
    }
}

func chainEngineLogHandler(_ tap: @escaping @Sendable (String) -> Void) -> () -> Void {
    let prior = EngineLog.handler
    EngineLog.handler = { line in tap(line); prior?(line) }
    return { EngineLog.handler = prior }
}

// MARK: - Shared AetherEngine session lifecycle & telemetry

@MainActor
func makeEngine(failurePrefix: String = "engine init failed") -> AetherEngine? {
    do { return try AetherEngine() } catch { print("\(failurePrefix): \(error.localizedDescription)"); return nil }
}

@MainActor
func loadLiveSession(
    url: URL, dvrWindow: Double?, label: String, startPosition: Double? = nil,
    configure: (inout LoadOptions) -> Void = { _ in }
) async -> AetherEngine? {
    guard let engine = makeEngine(failurePrefix: "VERDICT: \(label) FAIL: engine init error") else { return nil }
    var options = LoadOptions(isLive: true)
    options.suppressDisplayCriteria = true; options.dvrWindowSeconds = dvrWindow
    configure(&options)
    do { try await engine.load(url: url, startPosition: startPosition, options: options); return engine } catch {
        print("VERDICT: \(label) FAIL: load error: \(error.localizedDescription)")
        engine.stop(); return nil
    }
}

@MainActor
func waitForPlaying(_ engine: AetherEngine, timeout: Double = 15.0, requireDuration: Bool = false) async -> Bool {
    var waited = 0.0
    while (engine.state != .playing || (requireDuration && engine.duration <= 0)), waited < timeout {
        try? await Task.sleep(nanoseconds: 100_000_000); waited += 0.1
    }
    return engine.state == .playing && (!requireDuration || engine.duration > 0)
}

@MainActor
func runTickLoop(ticks: Int, intervalNanoseconds: UInt64 = 1_000_000_000, _ body: @MainActor (Int) async -> Bool) async {
    for tick in 1...max(1, ticks) {
        try? await Task.sleep(nanoseconds: intervalNanoseconds)
        if !(await body(tick)) { break }
    }
}

func formatRange(_ range: ClosedRange<Double>?, decimals: Int = 2) -> String {
    guard let range else { return "nil" }
    return String(format: "%.\(decimals)f...%.\(decimals)f", range.lowerBound, range.upperBound)
}

@MainActor
func networkTelemetryFragment(_ telemetry: LiveTelemetry?) -> String {
    guard let telemetry else { return "" }
    var out = ""
    if let v = telemetry.instantBitrateMbps { out += fmt(" inst=%.2fMbps", v) }
    if let v = telemetry.averageBitrateMbps { out += fmt(" avg=%.2fMbps", v) }
    if let v = telemetry.networkThroughputMbps { out += fmt(" net=%.2fMbps", v) }
    if let v = telemetry.networkTransferredBytes { out += fmt(" rx=%.1fMB", Double(v) / 1_048_576) }
    out += fmt(" origin=%.1fMB", Double(telemetry.demuxerBytesFetched) / 1_048_576)
    if telemetry.segmentFileBytesWritten > 0 || telemetry.segmentMemoryBytes != nil { out += fmt(" files=%.1fMB", Double(telemetry.segmentFileBytesWritten) / 1_048_576) }
    if let v = telemetry.segmentMemoryBytes { out += fmt(" mem=%.1fMB", Double(v) / 1_048_576) }
    if let v = telemetry.bufferFullWaitSeconds { out += fmt(" full=%.1fs", v) }
    if let v = telemetry.readerWindowAheadBytes { out += fmt(" ahead=%.1fMB", Double(v) / 1_048_576) }
    if let v = telemetry.displayCushionSeconds { out += fmt(" cushion=%.2fs", v) }
    if let v = telemetry.forwardBufferSeconds { out += fmt(" fwd=%.1fs", v) }
    if let obj = telemetry.objectAudio {
        out += " obj=\(obj.activeObjects)/\(obj.objects) up=\(obj.elevatedObjects) bed=\(obj.layout.rawValue)"
        if obj.heightChannels > 0 { out += " hch=\(obj.heightChannels)" }
    }
    if let v = telemetry.droppedFrameCount { out += " drop=\(v)" }
    if let v = telemetry.accumulatedFrameDelaySeconds { out += fmt(" delay=%.2fs", v) }
    return out
}
