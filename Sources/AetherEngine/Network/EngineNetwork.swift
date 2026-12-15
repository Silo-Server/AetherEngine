import Foundation
import Network
import os

/// Host-app network routing for outbound HTTP connections (AE#1196).
public enum EngineNetwork {
    /// Proxy configurations applied to every engine-built `URLSession`. Empty (default) uses system
    /// routing. Non-empty routes native remote HLS loads through `HLSOriginRelay`, throwing
    /// `AetherEngineError.proxiedOriginRelayUnavailable` if the relay cannot start. Thread-safe.
    public static var proxyConfigurations: [ProxyConfiguration] {
        get { state.withLockUnchecked { $0.configurations } }
        set {
            state.withLockUnchecked { s in
                if !(s.configurations.isEmpty && newValue.isEmpty) { s.generation &+= 1 }
                s.configurations = newValue
            }
        }
    }
    private struct State { var configurations: [ProxyConfiguration] = [], generation: UInt64 = 0 }
    private static let state = OSAllocatedUnfairLock(uncheckedState: State())
    static var generation: UInt64 { state.withLockUnchecked { $0.generation } }

    @discardableResult
    static func configure(_ configuration: URLSessionConfiguration) -> URLSessionConfiguration {
        let cfgs = proxyConfigurations; if !cfgs.isEmpty { configuration.proxyConfigurations = cfgs }
        return configuration
    }
    static func keepsFromAVPlayer(_ url: URL) -> Bool {
        guard let s = url.scheme?.lowercased(), s == "http" || s == "https",
              let host = url.host, !proxyConfigurations.isEmpty else { return false }
        let name = normalized(host); return !name.isEmpty && !isLoopback(name)
    }
    static func proxies(_ url: URL) -> Bool {
        guard let s = url.scheme?.lowercased(), s == "http" || s == "https", let host = url.host else { return false }
        return proxies(host: host, configurations: proxyConfigurations)
    }
    /// Mirrors system `ProxyConfiguration` routing (AE#1196); omits broken macOS 27.2 `excludedDomains`.
    static func proxies(host: String, configurations: [ProxyConfiguration]) -> Bool {
        guard !configurations.isEmpty else { return false }
        let name = normalized(host); guard !name.isEmpty, !isLoopback(name) else { return false }
        return configurations.contains { let m = $0.matchDomains; return m.isEmpty || m.contains { covers($0, name) } }
    }
    private static func normalized(_ host: String) -> String {
        var n = host.lowercased()
        if n.hasPrefix("["), n.hasSuffix("]") { n = String(n.dropFirst().dropLast()) }
        while n.hasSuffix(".") { n.removeLast() }
        return n
    }
    private static func covers(_ entry: String, _ name: String) -> Bool {
        var d = normalized(entry)
        if d.hasPrefix("*.") { d.removeFirst(2) }
        while d.hasPrefix(".") { d.removeFirst() }
        return !d.isEmpty && (name == d || name.hasSuffix("." + d))
    }
    private static func isLoopback(_ name: String) -> Bool {
        if name == "localhost" || name.hasSuffix(".localhost") || name == "::1" { return true }
        let octets = name.split(separator: ".", omittingEmptySubsequences: false)
        return octets.count == 4 && octets.first == "127" && octets.allSatisfy { UInt8($0) != nil }
    }

    /// Process-wide `URLSession` rebuilt lazily when `proxyConfigurations` changes.
    final class SharedSession: @unchecked Sendable {
        private let make: @Sendable () -> URLSession
        private let state = OSAllocatedUnfairLock<Lease?>(uncheckedState: nil)
        init(_ make: @escaping @Sendable () -> URLSession) { self.make = make }
        func lease() -> Lease {
            state.withLockUnchecked { current in
                let gen = EngineNetwork.generation
                if let current, current.generation >= gen { return current }
                let next = Lease(session: make(), generation: gen); current = next; return next
            }
        }
        func session(or injected: URLSession?) -> (session: URLSession, lease: Lease?) {
            if let injected { return (injected, nil) }
            let l = lease(); return (l.session, l)
        }
    }
    final class Lease: @unchecked Sendable {
        let session: URLSession, generation: UInt64
        init(session: URLSession, generation: UInt64) { self.session = session; self.generation = generation }
        deinit { session.finishTasksAndInvalidate() }
    }
}

extension URLRequest {
    /// AE#986: disables CFNetwork content sniffing so short untyped responses deliver headers immediately.
    init(engineURL url: URL, timeoutInterval: TimeInterval = 60) {
        let req = NSMutableURLRequest(url: url, cachePolicy: .useProtocolCachePolicy, timeoutInterval: timeoutInterval)
        URLProtocol.setProperty(false, forKey: Self.contentSniffingPropertyKey, in: req)
        self = req as URLRequest
    }
    static let contentSniffingPropertyKey = "_kCFURLConnectionPropertyShouldSniff"
    var sniffsContent: Bool { (URLProtocol.property(forKey: Self.contentSniffingPropertyKey, in: self) as? Bool) ?? true }
}
