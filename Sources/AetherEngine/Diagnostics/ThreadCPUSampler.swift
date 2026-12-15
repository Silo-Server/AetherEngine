import Foundation
import Darwin.Mach
import os

/// Consumed CPU time per thread group between two samples (including ended threads), in % of one core.
public final class ThreadCPUSampler: Sendable {
    public struct Group: Sendable, Equatable { public let name: String, threads: Int, percent: Double }

    public struct Report: Sendable {
        public let intervalSeconds: Double, totalPercent: Double, mainPercent: Double, threadCount: Int
        public let groups: [Group]

        public func logFragment(limit: Int = 6) -> String {
            let top = groups.prefix(limit).map { "\($0.name)\($0.threads > 1 ? "[\($0.threads)]" : ""):\(Self.format($0.percent))" }
            return "cpu=\(Self.format(totalPercent))% main=\(Self.format(mainPercent))% threads=\(threadCount) top=\(top.joined(separator: " "))"
        }

        static func format(_ percent: Double) -> String {
            percent >= 10 ? String(format: "%.0f", percent) : String(format: "%.1f", percent)
        }
    }

    struct ThreadTime { let id: UInt64; let name: String; let nanoseconds: UInt64 }
    private struct PreviousSample: Sendable { let uptime: UInt64; let ended: UInt64; let perThread: [UInt64: UInt64] }

    private let previousState = OSAllocatedUnfairLock<PreviousSample?>(initialState: nil)
    private let mainThreadID: UInt64

    @MainActor public init() {
        var id: UInt64 = 0; pthread_threadid_np(nil, &id); mainThreadID = id
    }

    public func sample() -> Report? {
        guard let ended = Self.endedThreadsNanoseconds(), let threads = Self.liveThreads() else { return nil }
        let now = DispatchTime.now().uptimeNanoseconds
        let prior = previousState.withLock { state -> PreviousSample? in
            defer { state = PreviousSample(uptime: now, ended: ended, perThread: threads.reduce(into: [:]) { $0[$1.id] = $1.nanoseconds }) }
            return state
        }
        guard let prior, now > prior.uptime else { return nil }
        return Self.report(threads: threads, ended: ended, now: now,
                           previous: (prior.uptime, prior.ended, prior.perThread), mainThreadID: mainThreadID)
    }

    static func report(threads: [ThreadTime], ended: UInt64, now: UInt64,
                       previous: (uptime: UInt64, ended: UInt64, perThread: [UInt64: UInt64]),
                       mainThreadID: UInt64) -> Report {
        let interval = Double(now - previous.uptime)
        let pct: (UInt64) -> Double = { Double($0) / interval * 100 }
        var liveDelta: UInt64 = 0, mainDelta: UInt64 = 0, liveNow: UInt64 = 0
        var buckets: [String: (threads: Int, ns: UInt64)] = [:]
        for t in threads {
            liveNow += t.nanoseconds
            let before = previous.perThread[t.id] ?? 0
            let delta = t.nanoseconds >= before ? t.nanoseconds - before : 0
            liveDelta += delta
            if t.id == mainThreadID { mainDelta = delta; continue }
            let k = groupName(t.name), b = buckets[k] ?? (0, 0)
            buckets[k] = (b.threads + 1, b.ns + delta)
        }
        let totalNow = liveNow + ended, totalBefore = previous.perThread.values.reduce(0, +) + previous.ended
        let total = totalNow > totalBefore ? totalNow - totalBefore : 0
        if total > liveDelta { buckets["(ended)"] = (0, total - liveDelta) }
        let groups = buckets.map { Group(name: $0.key, threads: $0.value.threads, percent: pct($0.value.ns)) }
            .sorted { $0.percent != $1.percent ? $0.percent > $1.percent : $0.name < $1.name }
        return Report(intervalSeconds: interval / 1e9, totalPercent: pct(total), mainPercent: pct(mainDelta),
                      threadCount: threads.count, groups: groups)
    }

    static func groupName(_ name: String) -> String {
        guard !name.isEmpty else { return "(unnamed)" }
        var trimmed = Substring(name)
        while let last = trimmed.last, last.isNumber { trimmed.removeLast() }
        if trimmed.count < name.count, let last = trimmed.last, last == "." || last == " " || last == "-" { trimmed.removeLast() }
        return trimmed.isEmpty ? name : String(trimmed)
    }

    static func endedThreadsNanoseconds() -> UInt64? {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        return nanoseconds(info.user_time) + nanoseconds(info.system_time)
    }

    static func liveThreads() -> [ThreadTime]? {
        var list: thread_act_array_t?, count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return nil }
        defer {
            for i in 0..<Int(count) { mach_port_deallocate(mach_task_self_, list[i]) }
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: list), vm_size_t(Int(count) * MemoryLayout<thread_t>.stride))
        }
        return (0..<Int(count)).compactMap { threadTime(list[$0]) }
    }

    private static func readThreadInfo<T>(_ port: thread_act_t, _ flavor: Int32, _ info: inout T) -> Bool {
        var count = mach_msg_type_number_t(MemoryLayout<T>.size / MemoryLayout<integer_t>.size)
        return withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { thread_info(port, thread_flavor_t(flavor), $0, &count) }
        } == KERN_SUCCESS
    }

    private static func threadTime(_ port: thread_act_t) -> ThreadTime? {
        var idInfo = thread_identifier_info_data_t(), ext = thread_extended_info_data_t()
        guard readThreadInfo(port, THREAD_IDENTIFIER_INFO, &idInfo), readThreadInfo(port, THREAD_EXTENDED_INFO, &ext) else { return nil }
        let name = withUnsafeBytes(of: ext.pth_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return ThreadTime(id: idInfo.thread_id, name: name, nanoseconds: ext.pth_user_time + ext.pth_system_time)
    }

    private static func nanoseconds(_ t: time_value_t) -> UInt64 {
        UInt64(t.seconds) * 1_000_000_000 + UInt64(t.microseconds) * 1_000
    }
}
