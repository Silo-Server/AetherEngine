import Accelerate
import AVFAudio
import Foundation
import os
#if TrueHDObjectAudio || DTSXObjectAudio
import simd
#endif

// MARK: - ObjectAudioActivity, TrueHDMajorSync, APACSampleEntry, APACConverterInput, PeakLimiter

public struct ObjectAudioActivity: Equatable, Sendable {
    public let layout: SpatialSpeakerLayout
    public let objects: Int
    public let activeObjects: Int
    public let elevatedObjects: Int
    public let heightChannels: Int
    public init(layout: SpatialSpeakerLayout, objects: Int, activeObjects: Int, elevatedObjects: Int, heightChannels: Int) {
        self.layout = layout; self.objects = objects; self.activeObjects = activeObjects
        self.elevatedObjects = elevatedObjects; self.heightChannels = heightChannels
    }
}

enum TrueHDMajorSync {
    static let formatSync: [UInt8] = [0xF8, 0x72, 0x6F, 0xBA], signature: [UInt8] = [0xB7, 0x52]
    static func isAtmos(_ packet: UnsafeRawBufferPointer) -> Bool? {
        var offset = 0
        while offset + 4 <= packet.count {
            let length = (Int(packet[offset] & 0x0F) << 8 | Int(packet[offset + 1])) * 2
            guard length >= 4 else { return nil }
            if offset + 22 <= packet.count,
               packet[offset + 4] == formatSync[0], packet[offset + 5] == formatSync[1],
               packet[offset + 6] == formatSync[2], packet[offset + 7] == formatSync[3],
               packet[offset + 12] == signature[0], packet[offset + 13] == signature[1] {
                return (packet[offset + 20] >> 4) == 4 && (packet[offset + 21] >> 7) == 1
            }
            offset += length
        }
        return nil
    }
}

enum APACSampleEntry {
    static func sampleEntry(magicCookie: Data, sampleRate: Int) -> Data {
        precondition((1...65535).contains(sampleRate), "an AudioSampleEntry v0 holds rates up to 65535 Hz")
        var bytes = [UInt8](repeating: 0, count: 36 + magicCookie.count)
        AudioISOBox.writeU32(&bytes, 0, UInt32(bytes.count)); bytes.replaceSubrange(4..<8, with: "apac".utf8)
        bytes[15] = 1; bytes[25] = 2; bytes[27] = 16; AudioISOBox.writeU32(&bytes, 32, UInt32(sampleRate) << 16)
        if !magicCookie.isEmpty { bytes.withUnsafeMutableBufferPointer { magicCookie.copyBytes(to: $0.baseAddress! + 36, count: magicCookie.count) } }
        return Data(bytes)
    }

    static func codecsString(channelCount: Int) -> String {
        let tiers = [2, 6, 8, 12, 24, 32, 64]
        return String(format: "apac.31.%02d", tiers.firstIndex(where: { channelCount <= $0 }) ?? (tiers.count - 1))
    }

    static func replacingSoundSampleEntry(in initBytes: Data, with entry: Data) -> Data? {
        let walk = InitSegmentBoxes(initBytes); guard let moov = walk.moov else { return nil }
        for (trak, mdia) in walk.soundTracks(in: moov) {
            guard let minf = walk.child(mdia, "minf"), let stbl = walk.child(minf, "stbl"), let stsd = walk.child(stbl, "stsd") else { continue }
            guard let first = walk.boxes(stsd.payload + 8, stsd.end).first else { return nil }
            return walk.splice(first.start..<first.end, with: [UInt8](entry), ancestors: [stsd, stbl, minf, mdia, trak, moov])
        }
        return nil
    }
}

final class APACConverterInput: @unchecked Sendable {
    private let lock: OSAllocatedUnfairLock<AVAudioPCMBuffer?>
    init(_ buffer: AVAudioPCMBuffer?) { lock = OSAllocatedUnfairLock(uncheckedState: buffer) }
    func take() -> AVAudioPCMBuffer? { lock.withLockUnchecked { defer { $0 = nil }; return $0 } }
    func clear() { lock.withLockUnchecked { $0 = nil } }
}

struct PeakLimiter {
    static let threshold: Float = 0.98, releaseSeconds: Double = 0.25
    private let releaseCoefficient: Float
    private var envelope: Float = 0, limitedFrames = 0, deepestGain: Float = 1

    init(sampleRate: Int) { releaseCoefficient = Float(exp(-1 / (Self.releaseSeconds * Double(sampleRate)))) }

    mutating func process(_ planes: [UnsafeMutablePointer<Float>], frameCount: Int) {
        guard !planes.isEmpty, frameCount > 0 else { return }
        if envelope <= Self.threshold {
            var chunkPeak: Float = 0; let len = vDSP_Length(frameCount)
            for plane in planes { var p: Float = 0; vDSP_maxmgv(plane, 1, &p, len); if p > chunkPeak { chunkPeak = p } }
            if chunkPeak <= Self.threshold { envelope = chunkPeak; return }
        }
        for i in 0..<frameCount {
            var peak: Float = 0; for plane in planes { peak = max(peak, abs(plane[i])) }
            envelope = max(peak, envelope * releaseCoefficient)
            guard envelope > Self.threshold else { continue }
            let gain = Self.threshold / envelope; for plane in planes { plane[i] *= gain }
            limitedFrames += 1; deepestGain = min(deepestGain, gain)
        }
    }

    mutating func reset() { envelope = 0 }
    mutating func takeLimitedFrames() -> (frames: Int, deepestDB: Float) { defer { limitedFrames = 0; deepestGain = 1 }; return (limitedFrames, 20 * log10(deepestGain)) }
}

#if TrueHDObjectAudio || DTSXObjectAudio

// MARK: - ObjectAudioDecoding & AllocentricPanner

struct ObjectAudioDecodedBlock {
    var sampleRate: Int, frameCount: Int, inputFrameOffset: Int64, configurationGeneration: Int, isDiscontinuity = false
    var roles: [ObjectAudioRole], planes: [UnsafePointer<Float>], updates: [ObjectAudioMetadataUpdate], bed: ObjectAudioBed? = nil
}
struct ObjectAudioBed { var roles: [ObjectAudioRole], planes: [UnsafePointer<Float>], folds: [ObjectAudioBedFold] = [] }
struct ObjectAudioBedFold: Equatable { var element: Int, plane: Int, gain: Float }

protocol ObjectAudioDecoding: AnyObject {
    func push(_ bytes: UnsafeRawBufferPointer) throws
    func nextBlock() throws -> ObjectAudioDecodedBlock?
    func reset(); func releaseHeldBlocks(); var selfResetCount: Int { get }
}
extension ObjectAudioDecoding { var selfResetCount: Int { 0 }; func releaseHeldBlocks() {} }

struct AllocentricPanner: Sendable {
    let layout: SpatialSpeakerLayout
    private let planes: [Plane], channelCount: Int
    private struct Column: Sendable { let x: Float, channel: Int }
    private struct Row: Sendable { let y: Float, columns: [Column] }
    private struct Plane: Sendable { let z: Float, rows: [Row] }

    init(layout: SpatialSpeakerLayout, excluded: Set<SpatialSpeaker> = []) {
        self.layout = layout; channelCount = layout.channelCount
        let usable = layout.speakers.enumerated().filter { !$0.element.isLFE }, kept = usable.filter { !excluded.contains($0.element) }
        var byZ: [Float: [Float: [(Float, Int)]]] = [:]
        for (ch, s) in (kept.isEmpty ? usable : kept) { byZ[s.position.z, default: [:]][s.position.y, default: []].append((s.position.x, ch)) }
        planes = byZ.keys.sorted().map { z in
            Plane(z: z, rows: byZ[z]!.keys.sorted().map { y in Row(y: y, columns: byZ[z]![y]!.sorted { $0.0 < $1.0 }.map { Column(x: $0.0, channel: $0.1) }) })
        }
    }

    func pointGains(_ p: SIMD3<Float>, into gains: inout [Float]) {
        if gains.count != channelCount { gains = [Float](repeating: 0, count: channelCount) }
        for i in gains.indices { gains[i] = 0 }
        let c = simd_clamp(p, SIMD3(repeating: 0), SIMD3(repeating: 1))
        Self.balance(planes, value: c.z, key: \.z) { plane, pg in
            Self.balance(plane.rows, value: c.y, key: \.y) { row, rg in
                Self.balance(row.columns, value: c.x, key: \.x) { col, cg in gains[col.channel] += pg * rg * cg }
            }
        }
    }

    private static func balance<T>(_ items: [T], value: Float, key: KeyPath<T, Float>, _ body: (T, Float) -> Void) {
        guard let first = items.first, let last = items.last else { return }
        if items.count == 1 || value <= first[keyPath: key] { body(first, 1); return }
        if value >= last[keyPath: key] { body(last, 1); return }
        var u = 1; while items[u][keyPath: key] < value { u += 1 }
        let a = items[u - 1], b = items[u], lo = a[keyPath: key], hi = b[keyPath: key]
        let angle = (hi > lo ? (value - lo) / (hi - lo) : 0) * .pi / 2
        body(a, cos(angle)); body(b, sin(angle))
    }
}

// MARK: - ObjectAudioPlacement & ObjectMetadataHold

enum ObjectAudioRole: Sendable, Equatable { case bed(SpatialSpeaker), fixed(SIMD3<Float>), lfe, object }
struct ObjectAudioElementState: Sendable, Equatable { var position: SIMD3<Float> = SIMD3(0.5, 0.5, 0), gain: Float = 1 }
struct ObjectAudioMetadataUpdate: Sendable { var frameOffset: Int, states: [ObjectAudioElementState?] }

struct ObjectAudioGainSnapshot {
    var layoutGains: [Float] = [], positions: [SIMD3<Float>?] = [], gains: [Float] = []
    mutating func resize(elements: Int, channels: Int) {
        if layoutGains.count != elements * channels { layoutGains = [Float](repeating: 0, count: elements * channels) }
        if positions.count != elements { positions = Array(repeating: nil, count: elements); gains = [Float](repeating: 0, count: elements) }
    }
}

final class ObjectAudioPlacement {
    let layout: SpatialSpeakerLayout
    private(set) var roles: [ObjectAudioRole]
    private let panner: AllocentricPanner
    private var current: [[Float]], objectStates: [ObjectAudioElementState?]

    init(layout: SpatialSpeakerLayout, roles: [ObjectAudioRole]) {
        self.layout = layout; self.roles = roles; panner = AllocentricPanner(layout: layout)
        current = Array(repeating: [Float](repeating: 0, count: layout.channelCount), count: roles.count)
        objectStates = Array(repeating: nil, count: roles.count)
        for (i, r) in roles.enumerated() where r != .object { staticGains(for: r, state: .init(), into: &current[i]) }
    }
    func reset() {
        for i in roles.indices {
            objectStates[i] = nil
            if roles[i] == .object { for c in current[i].indices { current[i][c] = 0 } } else { staticGains(for: roles[i], state: .init(), into: &current[i]) }
        }
    }
    func apply(_ updates: [ObjectAudioMetadataUpdate]) {
        for u in updates {
            for i in 0..<min(u.states.count, roles.count) {
                guard let state = u.states[i] else { continue }
                if roles[i] == .object { objectStates[i] = state; pan(state.position, gain: state.gain, into: &current[i]) }
                else { staticGains(for: roles[i], state: state, into: &current[i]) }
            }
        }
    }
    func snapshot(into snapshot: inout ObjectAudioGainSnapshot) {
        let ch = layout.channelCount; snapshot.resize(elements: roles.count, channels: ch)
        for i in roles.indices {
            let row = i * ch; for c in 0..<ch { snapshot.layoutGains[row + c] = current[i][c] }
            switch roles[i] {
            case .object: snapshot.positions[i] = objectStates[i]?.position; snapshot.gains[i] = objectStates[i]?.gain ?? 0
            case .bed(let s): snapshot.positions[i] = s.position; snapshot.gains[i] = 1
            case .fixed(let p): snapshot.positions[i] = p; snapshot.gains[i] = 1
            case .lfe: snapshot.positions[i] = nil; snapshot.gains[i] = 0
            }
        }
    }
    private func pan(_ pos: SIMD3<Float>, gain: Float, into gains: inout [Float]) {
        panner.pointGains(pos, into: &gains); if gain != 1 { for c in gains.indices { gains[c] *= gain } }
    }
    private func staticGains(for role: ObjectAudioRole, state: ObjectAudioElementState, into gains: inout [Float]) {
        if gains.count != layout.channelCount { gains = [Float](repeating: 0, count: layout.channelCount) }
        switch role {
        case .lfe: for c in gains.indices { gains[c] = 0 }; gains[layout.lfeIndex] = state.gain
        case .bed(let s):
            if let direct = layout.speakers.firstIndex(of: s) ?? Self.downmixTarget(s, in: layout) { for c in gains.indices { gains[c] = 0 }; gains[direct] = state.gain }
            else { pan(s.position, gain: state.gain, into: &gains) }
        case .fixed(let p): pan(p, gain: state.gain, into: &gains)
        case .object: break
        }
    }
    static func downmixTarget(_ speaker: SpatialSpeaker, in layout: SpatialSpeakerLayout) -> Int? {
        let s = layout.speakers
        switch speaker {
        case .sideLeft, .rearLeft: return s.firstIndex(of: .surroundLeft)
        case .sideRight, .rearRight: return s.firstIndex(of: .surroundRight)
        case .surroundLeft: return s.firstIndex(of: .sideLeft)
        case .surroundRight: return s.firstIndex(of: .sideRight)
        default: return nil
        }
    }
}

final class ObjectMetadataHold {
    static let maxHeldFrames = 4_800
    final class Copy {
        private(set) var block: ObjectAudioDecodedBlock
        private let storage: UnsafeMutablePointer<Float>
        init(_ source: ObjectAudioDecodedBlock) {
            let frames = source.frameCount, bedPlanes = source.bed?.planes ?? []
            storage = .allocate(capacity: max(1, (source.planes.count + bedPlanes.count) * frames)); block = source
            block.planes = source.planes.enumerated().map { c, p in let d = storage + c * frames; d.update(from: p, count: frames); return UnsafePointer(d) }
            block.bed?.planes = bedPlanes.enumerated().map { c, p in let d = storage + (source.planes.count + c) * frames; d.update(from: p, count: frames); return UnsafePointer(d) }
        }
        deinit { storage.deallocate() }
        fileprivate func prepend(_ update: ObjectAudioMetadataUpdate) { block.updates.insert(update, at: 0) }
    }

    private var armed = true, generation: Int?, held: [Copy] = [], heldFrames = 0, released: [Copy] = [], releasedHead = 0
    func arm() { armed = true; held = []; heldFrames = 0; released = []; releasedHead = 0 }

    func admit(_ block: ObjectAudioDecodedBlock, firstStates: [ObjectAudioElementState?]?) -> ObjectAudioDecodedBlock? {
        if let generation, generation != block.configurationGeneration { releaseHeld(); armed = true }
        generation = block.configurationGeneration
        guard armed else { if releasedHead == released.count { return block }; released.append(Copy(block)); return nil }
        let hasObjects = block.roles.contains(.object); held.append(Copy(block)); heldFrames += block.frameCount
        if hasObjects, let firstStates { held[0].prepend(ObjectAudioMetadataUpdate(frameOffset: 0, states: firstStates)); armed = false; releaseHeld() }
        else if !hasObjects || heldFrames > Self.maxHeldFrames { armed = false; releaseHeld() }
        return nil
    }

    func releaseAll() { guard !held.isEmpty else { return }; armed = false; releaseHeld() }
    func nextReleased() -> Copy? {
        guard releasedHead < released.count else { return nil }
        let next = released[releasedHead]; releasedHead += 1
        if releasedHead == released.count { released.removeAll(keepingCapacity: true); releasedHead = 0 }
        return next
    }
    private func releaseHeld() { released += held; held = []; heldFrames = 0 }
}

// MARK: - BedLevelMeter

struct BedLevelMeter {
    static let firstWindowSeconds = 5, windowSeconds = 30
    let layout: SpatialSpeakerLayout, sampleRate: Int
    private var sumSquares: [Double], peaks: [Float], frames = 0, windowsClosed = 0, windowStart: Double?, elementStates: [ObjectAudioElementState?] = []
    private var activeObjects = 0, elevatedObjects = 0, configuredObjects = 0, heightBedChannels = 0, maxActiveObjects = 0, maxElevatedObjects = 0
    private var lfeIndices: [Int] = [], lfeInputSquares = 0.0, lfeInputFrames = 0

    init(layout: SpatialSpeakerLayout, sampleRate: Int) {
        self.layout = layout; self.sampleRate = sampleRate
        sumSquares = Array(repeating: 0, count: layout.channelCount); peaks = Array(repeating: 0, count: layout.channelCount)
    }

    mutating func observe(roles: [ObjectAudioRole], updates: [ObjectAudioMetadataUpdate], configurationChanged: Bool = false) {
        if configurationChanged || elementStates.count != roles.count {
            elementStates = Array(repeating: nil, count: roles.count); lfeIndices = roles.indices.filter { roles[$0] == .lfe }
            configuredObjects = roles.filter { $0 == .object }.count
            heightBedChannels = roles.filter { if case .bed(let s) = $0 { return s.isHeight }; return false }.count
            activeObjects = 0; elevatedObjects = 0
        }
        for u in updates {
            for (i, s) in u.states.enumerated() where i < elementStates.count { if let s { elementStates[i] = s } }
            activeObjects = 0; elevatedObjects = 0
            for (i, r) in roles.enumerated() where r == .object {
                guard let s = elementStates[i], s.gain > 0 else { continue }
                activeObjects += 1; if s.position.z > 0 { elevatedObjects += 1 }
            }
            maxActiveObjects = max(maxActiveObjects, activeObjects); maxElevatedObjects = max(maxElevatedObjects, elevatedObjects)
        }
    }

    var activity: ObjectAudioActivity { .init(layout: layout, objects: configuredObjects, activeObjects: activeObjects, elevatedObjects: elevatedObjects, heightChannels: heightBedChannels) }
    mutating func measureInput(roles: [ObjectAudioRole], planes: [UnsafePointer<Float>], frameCount: Int) {
        guard frameCount > 0 else { return }
        var any = false; let n = vDSP_Length(frameCount)
        for i in 0..<min(roles.count, planes.count) where roles[i] == .lfe { var sq: Float = 0; vDSP_svesq(planes[i], 1, &sq, n); lfeInputSquares += Double(sq); any = true }
        if any { lfeInputFrames += frameCount }
    }
    mutating func addLFEInput(_ samples: UnsafePointer<Float>, sampleCount: Int, frames: Int) {
        guard sampleCount > 0, frames > 0 else { return }
        var sq: Float = 0; vDSP_svesq(samples, 1, &sq, vDSP_Length(sampleCount)); lfeInputSquares += Double(sq); lfeInputFrames += frames
    }
    mutating func add(_ planes: [UnsafePointer<Float>], frameCount: Int, startSeconds: Double? = nil) -> String? {
        guard frameCount > 0 else { return nil }
        if frames == 0 { windowStart = startSeconds }
        let n = vDSP_Length(frameCount)
        for c in 0..<min(planes.count, sumSquares.count) {
            var sq: Float = 0, peak: Float = 0; vDSP_svesq(planes[c], 1, &sq, n); sumSquares[c] += Double(sq); vDSP_maxmgv(planes[c], 1, &peak, n); peaks[c] = max(peaks[c], peak)
        }
        frames += frameCount
        return frames >= (windowsClosed == 0 ? Self.firstWindowSeconds : Self.windowSeconds) * sampleRate ? closeWindow() : nil
    }
    mutating func restart() -> String? {
        let line = frames >= sampleRate ? closeWindow() : nil
        elementStates = []; lfeIndices = []; activeObjects = 0; elevatedObjects = 0; clearWindow(); windowsClosed = 0; return line
    }
    private mutating func closeWindow() -> String {
        let ch = layout.speakers.enumerated().map { c, s in "\(AudioRouteDescription.labelName(s.channelLabel)) \(Self.dBFS((sumSquares[c] / Double(max(frames, 1))).squareRoot()))/\(Self.dBFS(Double(peaks[c])))" }
        let at = windowStart.map { String(format: " at %.1f s", $0) } ?? ""
        let line = "bed levels \(layout.rawValue)\(at) over \(String(format: "%.1f", Double(frames) / Double(sampleRate))) s, rms/peak dBFS: "
            + ch.joined(separator: ", ") + "; objects: up to \(maxActiveObjects) active, \(maxElevatedObjects) elevated; " + lfeSummary()
        windowsClosed += 1; clearWindow(); return line
    }
    private func lfeSummary() -> String {
        guard !lfeIndices.isEmpty else { return "no LFE element" }
        let input = Self.dBFS((lfeInputSquares / Double(max(lfeInputFrames, 1))).squareRoot())
        let gains = lfeIndices.compactMap { elementStates.indices.contains($0) ? elementStates[$0]?.gain : nil }
        guard !gains.isEmpty else { return "LFE input \(input) dBFS, no metadata yet" }
        return "LFE input \(input) dBFS, metadata gain " + gains.map { $0 > 0 ? String(format: "%.1f dB", 20 * log10($0)) : "-inf dB" }.joined(separator: "/")
    }
    static func configurationSummary(_ roles: [ObjectAudioRole]) -> String {
        var parts: [String] = []
        let beds = roles.compactMap { role -> String? in if case .bed(let s) = role { return AudioRouteDescription.labelName(s.channelLabel) }; return nil }
        if !beds.isEmpty { parts.append("beds " + beds.joined(separator: " ")) }
        let lfe = roles.filter { $0 == .lfe }.count
        parts.append(lfe == 0 ? "no LFE" : (lfe == 1 ? "LFE" : "\(lfe) LFE"))
        parts.append("\(roles.filter { $0 == .object }.count) objects")
        return parts.joined(separator: " + ")
    }
    private mutating func clearWindow() {
        for c in sumSquares.indices { sumSquares[c] = 0; peaks[c] = 0 }
        lfeInputSquares = 0; lfeInputFrames = 0; frames = 0; windowStart = nil; maxActiveObjects = activeObjects; maxElevatedObjects = elevatedObjects
    }
    static func dBFS(_ amplitude: Double) -> String { amplitude > 0 ? String(format: "%.1f", 20 * log10(amplitude)) : "-inf" }
}
#endif
