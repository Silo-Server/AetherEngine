import AetherEngine
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import Network
import UniformTypeIdentifiers

let maxRunSeconds: Double = 7 * 24 * 3600

func cliFail(_ message: String, usage: String? = nil, code: Int32 = 64) -> Never {
    print(message)
    if let usage { print("Usage: \(usage)") }
    exit(code)
}

/// Mutable flag parser over a subcommand's arguments; callers pass explicit literal flag names.
struct CLIArgs {
    var rest: [String]
    init(_ args: ArraySlice<String>) { self.rest = Array(args) }
    init(_ args: [String]) { self.rest = args }

    mutating func flag(_ name: String) -> Bool {
        guard let idx = rest.firstIndex(of: name) else { return false }
        rest.remove(at: idx)
        return true
    }

    mutating func string(_ name: String) -> String? {
        guard let idx = rest.firstIndex(of: name), idx + 1 < rest.count else { return nil }
        let value = rest[idx + 1]
        rest.removeSubrange(idx...(idx + 1))
        return value
    }

    mutating func allStrings(_ name: String) -> [String] {
        var values: [String] = []
        while let value = string(name) { values.append(value) }
        return values
    }

    mutating func int(_ name: String, in range: ClosedRange<Int>? = nil) -> Int? {
        guard let idx = rest.firstIndex(of: name) else { return nil }
        guard idx + 1 < rest.count, let v = Int(rest[idx + 1]) else {
            cliFail("ERROR: \(name) expects an integer value, got \(idx + 1 < rest.count ? "'\(rest[idx + 1])'" : "nothing")")
        }
        rest.removeSubrange(idx...(idx + 1))
        if let range, !range.contains(v) { cliFail("ERROR: \(name) expects an integer in \(range.lowerBound)...\(range.upperBound), got \(v)") }
        return v
    }

    mutating func double(_ name: String, in range: ClosedRange<Double>? = nil) -> Double? {
        guard let idx = rest.firstIndex(of: name) else { return nil }
        guard idx + 1 < rest.count, let v = Double(rest[idx + 1]), v.isFinite else {
            cliFail("ERROR: \(name) expects a finite numeric value, got \(idx + 1 < rest.count ? "'\(rest[idx + 1])'" : "nothing")")
        }
        rest.removeSubrange(idx...(idx + 1))
        if let range, !range.contains(v) { cliFail("ERROR: \(name) expects a value in \(range.lowerBound)...\(range.upperBound), got \(v)") }
        return v
    }

    mutating func rawValue<T: RawRepresentable>(_ name: String, choices: String, as _: T.Type = T.self) -> T? where T.RawValue == String {
        guard let raw = string(name) else { return nil }
        guard let parsed = T(rawValue: raw) else { cliFail("ERROR: \(name) takes \(choices), got '\(raw)'") }
        return parsed
    }

    mutating func rawValue<T: RawRepresentable & CaseIterable>(_ name: String, as _: T.Type = T.self) -> T? where T.RawValue == String {
        rawValue(name, choices: T.allCases.map(\.rawValue).joined(separator: "|"), as: T.self)
    }

    func rejectStrayFlags(subcommand: String) {
        if let stray = rest.first(where: { $0.hasPrefix("--") }) {
            print("ERROR: unknown flag '\(stray)' for subcommand '\(subcommand)'\n")
            printUsage(); exit(64)
        }
    }

    mutating func takePositional(subcommand: String, label: String = "<url>", usage: String? = nil) -> String {
        guard let idx = rest.firstIndex(where: { !$0.hasPrefix("--") }) else {
            print("ERROR: \(subcommand) requires a \(label) argument")
            if let usage { print("Usage: \(usage)") } else { print(""); printUsage() }
            exit(64)
        }
        return rest.remove(at: idx)
    }

    mutating func requireURL(subcommand: String, label: String = "<url>", usage: String? = nil) -> URL {
        rejectStrayFlags(subcommand: subcommand)
        return parseSourceURL(takePositional(subcommand: subcommand, label: label, usage: usage))
    }
}

// MARK: - Value parsers

func parseSourceURL(_ raw: String) -> URL {
    if let parsed = URL(string: raw), parsed.scheme != nil { return parsed }
    return URL(fileURLWithPath: raw)
}

func sleepNanoseconds(milliseconds: Int) -> UInt64 {
    let (ns, overflow) = UInt64(max(0, milliseconds)).multipliedReportingOverflow(by: 1_000_000)
    return overflow ? .max : ns
}

/// `AHEAD[,PLAYED[,SECONDS]]`, MiB and `minimumAheadSeconds`, for `LoadOptions.segmentMemoryLimits`. Without PLAYED, half as much.
func parseSegmentMemory(_ spec: String?) -> SegmentMemoryLimits? {
    guard let spec else { return nil }
    let parts = spec.split(separator: ",").compactMap { Int($0) }
    guard let ahead = parts.first, ahead > 0, parts.count == spec.split(separator: ",").count, parts.count <= 3 else {
        cliFail("ERROR: --segment-memory-mb takes AHEAD[,PLAYED[,SECONDS]], in MiB, got '\(spec)'")
    }
    return SegmentMemoryLimits(aheadBytes: ahead << 20, playedBytes: (parts.count > 1 ? parts[1] : ahead / 2) << 20,
                               minimumAheadSeconds: parts.count > 2 ? Double(parts[2]) : 0)
}

func parseTimedSpec(_ spec: String, defaultMs: Int) -> (head: String, delayMs: Int) {
    let parts = spec.split(separator: "@", maxSplits: 1).map(String.init)
    return (parts[0], parts.count == 2 ? (Int(parts[1]) ?? defaultMs) : defaultMs)
}

func socks5ProxyConfiguration(_ argument: String) -> ProxyConfiguration? {
    guard let colon = argument.lastIndex(of: ":"),
          let port = UInt16(argument[argument.index(after: colon)...]),
          let endpointPort = NWEndpoint.Port(rawValue: port) else { return nil }
    let host = String(argument[..<colon]).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    guard !host.isEmpty else { return nil }
    return ProxyConfiguration(socksv5Proxy: .hostPort(host: NWEndpoint.Host(host), port: endpointPort))
}

func objectAudioRendering(_ flag: String?, format: String? = nil) -> ObjectAudioRendering {
    guard let flag else { return .off }
    guard let layout = SpatialSpeakerLayout(rawValue: flag) else {
        cliFail("ERROR: --atmos-bed expects one of \(SpatialSpeakerLayout.allCases.map(\.rawValue)), got '\(flag)'")
    }
    #if !(TrueHDObjectAudio || DTSXObjectAudio)
    print("[aetherctl] note: --atmos-bed renders nothing without the TrueHDObjectAudio / DTSXObjectAudio traits")
    #endif
    switch format {
    case nil, "apac": return .apac(layout)
    case "lpcm": return .lpcm(layout)
    case "auto": return .render(layout)
    default: cliFail("ERROR: --bed-format expects apac, lpcm or auto, got '\(format!)'")
    }
}

func parseUntaggedColor(_ spec: String?, flagName: String = "--untagged-color") -> UntaggedVideoColor {
    switch spec {
    case nil, "standard": return .standard
    case "hdr10": return .hdr10
    case "hlg": return .hlg
    case let other?: cliFail("ERROR: \(flagName) takes standard|hdr10|hlg, got '\(other)'")
    }
}

func hexData(_ text: Substring) -> Data? {
    guard text.count.isMultiple(of: 2) else { return nil }
    var bytes = Data(), index = text.startIndex
    while index < text.endIndex {
        let next = text.index(index, offsetBy: 2)
        guard let byte = UInt8(text[index..<next], radix: 16) else { return nil }
        bytes.append(byte); index = next
    }
    return bytes
}

func parseHeaderSpec(_ spec: String, flagName: String) -> (name: String, value: String) {
    guard let colon = spec.firstIndex(of: ":") else { cliFail("ERROR: \(flagName) expects \"Name: Value\", got '\(spec)'") }
    return (String(spec[..<colon]).trimmingCharacters(in: .whitespaces), String(spec[spec.index(after: colon)...]).trimmingCharacters(in: .whitespaces))
}

func parseAudioShapingSpec(_ spec: String) -> AudioShaping? {
    var shaping = AudioShaping()
    guard spec != "off" else { return shaping }
    for token in spec.split(separator: ",").map(String.init) {
        let kv = token.split(separator: "=", maxSplits: 1).map(String.init)
        switch (kv[0], kv.count == 2 ? kv[1] : nil) {
        case ("ch", let v?): guard let n = Int(v) else { return nil }; shaping.maxChannels = n
        case ("dialogue", let v?): guard let db = Double(v) else { return nil }; shaping.dialogueGainDB = db
        case ("night", nil): shaping.compressor = .night
        case ("gain", let v?): guard let db = Double(v) else { return nil }; shaping.compressor = .init(thresholdDB: 0, ratio: 1, makeupGainDB: db)
        case ("loudness", let v?): guard let lufs = Double(v) else { return nil }; shaping.loudnessTargetLUFS = lufs
        case ("lfe", let v?): guard let db = Double(v) else { return nil }; shaping.lfeMixDB = db
        case ("binaural", nil): shaping.binaural = true
        default: return nil
        }
    }
    return shaping
}

extension EWALanczosSettings {
    init?(aetherctlSpec spec: String) {
        let parts = spec.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let name = parts.first,
              let filter = Filter.allCases.first(where: { $0.libplaceboName == name }) else { return nil }
        self.init(filter: filter)
        for part in parts.dropFirst() {
            if part == "sigmoid" { sigmoid = true }
            else if part.hasPrefix("antiring="), let v = Float(part.dropFirst(9)), (0...1).contains(v) { antiringing = v }
            else { return nil }
        }
    }
}

// MARK: - Debug output, PNG, stdin, memory

/// Private per-user temp dir (mode 0700, lstat-verified; audits OPS-3, OPS-107).
let debugOutputDirectory: String = {
    let temp = FileManager.default.temporaryDirectory
    let stable = temp.appendingPathComponent("aetherctl-\(getuid())").path
    if privateOwnedDirectory(stable) { return stable }
    var buffer = Array(temp.appendingPathComponent("aetherctl-XXXXXX").path.utf8CString)
    if let made = mkdtemp(&buffer) { return String(cString: made) }
    let fallback = temp.appendingPathComponent("aetherctl-\(UUID().uuidString)").path
    try? FileManager.default.createDirectory(atPath: fallback, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    return fallback
}()

private func privateOwnedDirectory(_ path: String) -> Bool {
    if mkdir(path, 0o700) != 0, errno != EEXIST { return false }
    var info = stat()
    guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid() else { return false }
    if info.st_mode & 0o077 != 0, chmod(path, 0o700) != 0 { return false }
    return true
}

func debugOutputPath(_ name: String) -> String { (debugOutputDirectory as NSString).appendingPathComponent(name) }

func writePNG(_ image: CGImage, to path: String) -> Bool {
    guard let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil) else { return false }
    CGImageDestinationAddImage(dest, image, nil)
    return CGImageDestinationFinalize(dest)
}

func readStdinLabelURLs() -> [(label: String, url: URL)] {
    var rows: [(label: String, url: URL)] = []
    while let line = readLine() {
        let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { continue }
        if let url = parts[1].contains("://") ? URL(string: parts[1]) : URL(fileURLWithPath: parts[1]) {
            rows.append((parts[0], url))
        }
    }
    return rows
}

private func readTaskInfo<T>(_ flavor: Int32, _ initial: T, count: mach_msg_type_number_t) -> T? {
    var info = initial, c = count
    let kr = withUnsafeMutablePointer(to: &info) { ptr -> kern_return_t in
        ptr.withMemoryRebound(to: integer_t.self, capacity: Int(c)) { task_info(mach_task_self_, task_flavor_t(flavor), $0, &c) }
    }
    return kr == KERN_SUCCESS ? info : nil
}

func physFootprintBytes() -> Int64 {
    readTaskInfo(TASK_VM_INFO, task_vm_info_data_t(),
                 count: mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size))
        .map { Int64($0.phys_footprint) } ?? -1
}

func residentBytes() -> Int64 {
    readTaskInfo(MACH_TASK_BASIC_INFO, mach_task_basic_info(),
                 count: mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4)
        .map { Int64($0.resident_size) } ?? -1
}
