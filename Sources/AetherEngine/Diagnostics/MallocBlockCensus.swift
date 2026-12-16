import Foundation
import Darwin
import Darwin.Mach
import os

/// Opt-in live malloc large-block census (>= 1 MB), jump trigger, and VM region growth census (#220, AE#445).
enum MallocBlockCensus {
    nonisolated(unsafe) static var isEnabled = false
    static let minimumTrackedBytes = 1 << 20, bucketCount = 41, topExactCount = 6, defaultTriggerCaptureCap = 12
    nonisolated(unsafe) private(set) static var triggerCaptureCap = defaultTriggerCaptureCap
    static let growthFamilies: [(name: String, factor: Double)] = [("Data", 1.25), ("dyn_buf", 1.5), ("Array", 2.0), ("av_fast_realloc", 1.0625)]
    static let growthTolerance = 0.004
    struct Result { var count: Int; var bytes: Int; var buckets: [(bytes: Int, count: Int)]; var largest: [Int] }

    final class GrowthTracker: Sendable {
        private let previousLargest = OSAllocatedUnfairLock(initialState: 0)
        func fragment(largest: Int) -> String {
            let prev = previousLargest.withLock { p in defer { p = largest }; return p }
            guard let step = MallocBlockCensus.growthFamily(previousBytes: prev, currentBytes: largest) else { return "bigGrowth=flat " }
            return String(format: "bigGrowth=%.4fx(%@) ", step.ratio, step.family ?? "?")
        }
    }
    static let memprobeGrowth = GrowthTracker(), triggerGrowth = GrowthTracker()

    static func census() -> Result? {
        guard isEnabled else { return nil }
        var zones: UnsafeMutablePointer<vm_address_t>?, zoneCount: UInt32 = 0
        guard malloc_get_all_zones(mach_task_self_, aeCensusReadLocal, &zones, &zoneCount) == KERN_SUCCESS, let zones, zoneCount > 0 else { return nil }
        let slots = UnsafeMutablePointer<Int>.allocate(capacity: bucketCount * 2 + topExactCount)
        slots.initialize(repeating: 0, count: bucketCount * 2 + topExactCount); defer { slots.deallocate() }
        for i in 0..<Int(zoneCount) {
            let addr = zones[i]
            guard let raw = UnsafeMutableRawPointer(bitPattern: UInt(addr)) else { continue }
            let zone = raw.assumingMemoryBound(to: malloc_zone_t.self)
            guard let intro = zone.pointee.introspect?.pointee, let enumerator = intro.enumerator else { continue }
            intro.force_lock?(zone)
            _ = enumerator(mach_task_self_, slots, UInt32(MALLOC_PTR_IN_USE_RANGE_TYPE), addr, aeCensusReadLocal, aeCensusRecord)
            intro.force_unlock?(zone)
        }
        var total = 0, totalBytes = 0, buckets: [(bytes: Int, count: Int)] = [], largest: [Int] = []
        for b in stride(from: bucketCount - 1, through: 0, by: -1) where slots[b] > 0 {
            total += slots[b]; totalBytes += slots[bucketCount + b]; buckets.append((1 << b, slots[b]))
        }
        for i in 0..<topExactCount where slots[bucketCount * 2 + i] > 0 { largest.append(slots[bucketCount * 2 + i]) }
        return Result(count: total, bytes: totalBytes, buckets: buckets, largest: largest)
    }

    static func growthFamily(previousBytes: Int, currentBytes: Int) -> (ratio: Double, family: String?)? {
        guard previousBytes > 0, currentBytes > previousBytes else { return nil }
        let ratio = Double(currentBytes) / Double(previousBytes)
        for rungs in 1...4 {
            for f in growthFamilies { let step = pow(f.factor, Double(rungs)); if abs(ratio - step) <= growthTolerance * step { return (ratio, f.name) } }
        }
        return (ratio, nil)
    }

    private static func format(_ r: Result, topBuckets: Int, growth: GrowthTracker) -> String {
        let top = r.buckets.prefix(topBuckets).map { "\($0.bytes >> 20)MBx\($0.count)" }.joined(separator: ",")
        let exact = r.largest.map(String.init).joined(separator: ",")
        return "bigBlocks=\(r.count) bigMB=\(r.bytes >> 20) bigTop=\(top.isEmpty ? "none" : top) bigExact=\(exact.isEmpty ? "none" : exact) "
            + growth.fragment(largest: r.largest.first ?? 0)
    }
    static func probeFragment(topBuckets: Int = 4) -> String { census().map { format($0, topBuckets: topBuckets, growth: memprobeGrowth) } ?? "" }

    nonisolated(unsafe) private static var watchQueue: DispatchQueue?, watchTimer: DispatchSourceTimer?
    nonisolated(unsafe) private static var highWater = 0, triggerCaptures = 0, thresholdBytes = 64 << 20
    private static func mallocStats() -> malloc_statistics_t { var s = malloc_statistics_t(); malloc_zone_statistics(nil, &s); return s }
    static func sizeInUse() -> Int { Int(mallocStats().size_in_use) }
    static func blocksInUse() -> Int { Int(mallocStats().blocks_in_use) }
    static var peakSizeInUseMB: Int { highWater >> 20 }

    static func startTriggerWatch(thresholdMB: Int, pollHz: Double, captureCap: Int = defaultTriggerCaptureCap) {
        stopTriggerWatch()
        guard isEnabled, thresholdMB > 0, pollHz > 0 else { return }
        thresholdBytes = thresholdMB << 20; triggerCaptureCap = max(0, captureCap); highWater = sizeInUse(); triggerCaptures = 0
        let queue = DispatchQueue(label: "com.aetherengine.malloc.census.trigger", qos: .utility); watchQueue = queue
        let timer = DispatchSource.makeTimerSource(queue: queue), interval = 1.0 / pollHz
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(10))
        timer.setEventHandler { poll() }; watchTimer = timer; timer.resume()
        EngineLog.emitLazy("[AetherEngine] census trigger armed: threshold=\(thresholdMB)MB/poll poll=\(String(format: "%.1f", pollHz))Hz baseline=\(highWater >> 20)MB cap=\(triggerCaptureCap == 0 ? "none" : String(triggerCaptureCap))", category: .engine)
    }
    static func stopTriggerWatch() { watchTimer?.cancel(); watchTimer = nil; watchQueue = nil }

    private static func poll() {
        let now = sizeInUse(), prev = highWater
        defer { if now > highWater { highWater = now } }
        guard now >= prev + thresholdBytes, triggerCaptureCap == 0 || triggerCaptures < triggerCaptureCap else { return }
        triggerCaptures += 1
        let detail = census().map { format($0, topBuckets: 4, growth: triggerGrowth) } ?? "census=unavailable"
        EngineLog.emitLazy("[AetherEngine] census trigger #\(triggerCaptures) jump=+\((now - prev) >> 20)MB sizeInUse=\(now >> 20)MB peak=\(max(now, highWater) >> 20)MB mallocBlocks=\(blocksInUse()) " + detail, category: .engine)
        if triggerCaptureCap > 0, triggerCaptures == triggerCaptureCap {
            EngineLog.emitLazy("[AetherEngine] census trigger cap reached (\(triggerCaptureCap)); further jumps are not captured, peak keeps updating", category: .engine)
        }
    }
}

private func aeCensusReadLocal(_ task: task_t, _ address: vm_address_t, _ size: vm_size_t, _ local: UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> kern_return_t {
    local?.pointee = UnsafeMutableRawPointer(bitPattern: UInt(address)); return KERN_SUCCESS
}

/// Runs under malloc zone lock: must never allocate (while-loop avoids debug Range iterator witness alloc).
private func aeCensusRecord(_ task: task_t, _ context: UnsafeMutableRawPointer?, _ type: UInt32, _ ranges: UnsafeMutablePointer<vm_range_t>?, _ count: UInt32) {
    guard type & UInt32(MALLOC_PTR_IN_USE_RANGE_TYPE) != 0, let ranges, let context else { return }
    let slots = context.assumingMemoryBound(to: Int.self), n = Int(count), tail = MallocBlockCensus.bucketCount * 2
    var i = 0
    while i < n {
        let size = Int(ranges[i].size); i += 1
        if size < MallocBlockCensus.minimumTrackedBytes { continue }
        var b = 0, p = size; while p > 1 { p >>= 1; b += 1 }
        if b >= MallocBlockCensus.bucketCount { b = MallocBlockCensus.bucketCount - 1 }
        slots[b] += 1; slots[MallocBlockCensus.bucketCount + b] += size
        var slot = 0; while slot < MallocBlockCensus.topExactCount, slots[tail + slot] >= size { slot += 1 }
        if slot < MallocBlockCensus.topExactCount {
            var s = MallocBlockCensus.topExactCount - 1; while s > slot { slots[tail + s] = slots[tail + s - 1]; s -= 1 }
            slots[tail + slot] = size
        }
    }
}

/// AE#445: tallies anonymous dirty + swapped pages per `user_tag` via `vm_region_recurse_64`.
enum VMRegionCensus {
    nonisolated(unsafe) static var isEnabled = false
    private static let baselineLock = OSAllocatedUnfairLock<[Int: Int]?>(initialState: nil)
    private static let pageSizeBytes = Int(sysconf(_SC_PAGESIZE))
    struct Tally: Sendable { let tag: Int; let footprintBytes: Int; let deltaBytes: Int; var name: String { VMRegionCensus.tagName(tag) } }
    struct Result: Sendable { var totalFootprintBytes: Int; var regionCount: Int; var tallies: [Tally] }

    static func markBaseline() { guard isEnabled, let snap = walk()?.tags else { return }; baselineLock.withLock { $0 = snap } }
    static func clearBaseline() { baselineLock.withLock { $0 = nil } }

    static func census() -> Result? {
        guard isEnabled, let walked = walk() else { return nil }
        let base = baselineLock.withLock { $0 }
        var total = 0, tallies: [Tally] = []; tallies.reserveCapacity(walked.tags.count)
        for (tag, bytes) in walked.tags {
            total += bytes; tallies.append(Tally(tag: tag, footprintBytes: bytes, deltaBytes: base.map { bytes - ($0[tag] ?? 0) } ?? 0))
        }
        tallies.sort { $0.footprintBytes > $1.footprintBytes }
        return Result(totalFootprintBytes: total, regionCount: walked.regions, tallies: tallies)
    }

    static func probeFragment(top: Int = 3) -> String {
        guard let r = census() else { return "" }
        baselineLock.withLock { if $0 == nil { $0 = r.tallies.reduce(into: [:]) { $0[$1.tag] = $1.footprintBytes } } }
        let listed = r.tallies.sorted { $0.deltaBytes > $1.deltaBytes }.prefix(top).filter { $0.footprintBytes >= 1 << 20 }
            .map { "\($0.name):\($0.deltaBytes >= 0 ? "+" : "")\($0.deltaBytes >> 20)MB(\($0.footprintBytes >> 20))" }.joined(separator: ",")
        return "vmGrewMB=\(r.tallies.reduce(0) { $0 + max(0, $1.deltaBytes) } >> 20) vmRegions=\(r.regionCount) vmTagTop=\(listed.isEmpty ? "none" : listed) "
    }

    private static func walk() -> (tags: [Int: Int], regions: Int)? {
        var tags: [Int: Int] = [:], address: vm_address_t = 0, depth: UInt32 = 0, regions = 0
        while true {
            var size: vm_size_t = 0, info = vm_region_submap_info_data_64_t()
            var count = mach_msg_type_number_t(MemoryLayout<vm_region_submap_info_data_64_t>.size / MemoryLayout<Int32>.size)
            let kr = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: Int32.self, capacity: Int(count)) { vm_region_recurse_64(mach_task_self_, &address, &size, &depth, $0, &count) }
            }
            guard kr == KERN_SUCCESS else { break }
            if info.is_submap != 0 { depth += 1; continue }
            regions += 1
            if info.external_pager == 0 {
                let fp = (Int(info.pages_dirtied) + Int(info.pages_swapped_out)) * pageSizeBytes
                if fp > 0 { tags[Int(info.user_tag), default: 0] += fp }
            }
            let next = address.addingReportingOverflow(vm_address_t(size))
            if next.overflow || size == 0 { break }
            address = next.partialValue
        }
        return regions > 0 ? (tags, regions) : nil
    }

    private static let names: [Int: String] = [
        0: "UNTAGGED", 1: "MALLOC", 2: "MALLOC_SMALL", 3: "MALLOC_LARGE", 4: "MALLOC_HUGE", 5: "SBRK", 6: "REALLOC",
        7: "MALLOC_TINY", 8: "MALLOC_LARGE_REUSABLE", 9: "MALLOC_LARGE_REUSED", 10: "ANALYSIS_TOOL", 11: "MALLOC_NANO",
        12: "MALLOC_MEDIUM", 20: "MACH_MSG", 21: "IOKIT", 30: "STACK", 31: "GUARD", 32: "SHARED_PMAP", 33: "DYLIB",
        34: "OBJC_DISPATCHERS", 35: "UNSHARED_PMAP", 40: "APPKIT", 41: "FOUNDATION", 42: "COREGRAPHICS", 43: "CORESERVICES",
        45: "COREDATA", 50: "ATS", 51: "LAYERKIT", 52: "CGIMAGE", 53: "TCMALLOC", 54: "COREGRAPHICS_DATA",
        55: "COREGRAPHICS_SHARED", 56: "COREGRAPHICS_FRAMEBUFFERS", 57: "COREGRAPHICS_BACKINGSTORES", 60: "DYLD",
        61: "DYLD_MALLOC", 62: "SQLITE", 63: "JAVASCRIPT_CORE", 66: "GLSL", 67: "OPENCL", 69: "COREIMAGE", 71: "IMAGEIO",
        73: "ASSETSD", 74: "OS_ALLOC_ONCE", 75: "LIBDISPATCH", 76: "ACCELERATE", 77: "COREUI", 79: "GENEALOGY",
        82: "SWIFT_RUNTIME", 83: "SWIFT_METADATA", 84: "DHMM", 86: "SCENEKIT", 87: "SKYWALK", 88: "IOSURFACE_ALT",
        91: "IOSURFACE", 92: "LIBNETWORK", 93: "AUDIO", 94: "VIDEOBITSTREAM", 95: "CM_XPC", 96: "CM_RPC",
        97: "CM_MEMORYPOOL", 98: "CM_READCACHE", 99: "CM_CRABS", 100: "QUICKLOOK"
    ]
    static func tagName(_ tag: Int) -> String { names[tag] ?? "tag\(tag)" }
}
