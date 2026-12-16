import Foundation

/// Supplies application headers for engine-owned HTTP requests (native HLS relay, sidecars, and
/// bounded auxiliary fetches via `data(from:maximumBytes:)`). Equality compares provider identity.
public final class HTTPRequestAuthorization: Sendable, Equatable {
    public typealias Resolver = @Sendable (URL, _ rejectedHeaders: [String: String]?) async throws -> [String: String]
    let resolver: Resolver
    static let resourceTransferTimeout: TimeInterval = 20

    public init(resolver: @escaping Resolver) { self.resolver = resolver }

    /// Fetch raw HTTP(S) bytes under the relay's authorization, redirect, retry, and TLS policy.
    public func data(from url: URL, maximumBytes: Int) async throws -> Data {
        let relay = HLSOriginRelay(
            authorization: self, resourceTimeout: Self.resourceTransferTimeout,
            deadline: Date().addingTimeInterval(Self.resourceTransferTimeout))
        defer { relay.stop() }
        return try await relay.fetchData(url, maximumBytes: maximumBytes)
    }

    public static func == (lhs: HTTPRequestAuthorization, rhs: HTTPRequestAuthorization) -> Bool { lhs === rhs }
}

/// Synchronous wait bridge for the relay's socket worker (never MainActor or a delegate queue).
final class HTTPAuthorizationWait: @unchecked Sendable {
    private let condition = NSCondition()
    private var result: Result<[String: String], Error>?, task: Task<Void, Never>?

    func resolve(
        _ authorization: HTTPRequestAuthorization, url: URL,
        rejectedHeaders: [String: String]?, timeout: TimeInterval
    ) throws -> [String: String] {
        condition.lock()
        if result == nil {
            task = BlockingWork.detached { [self] in
                do { complete(.success(try await authorization.resolver(url, rejectedHeaders))) }
                catch { complete(.failure(error)) }
            }
        }
        let deadline = Date().addingTimeInterval(timeout)
        while result == nil {
            if !condition.wait(until: deadline), result == nil { result = .failure(URLError(.timedOut)) }
        }
        let answer = result!, running = task; task = nil; condition.unlock(); running?.cancel()
        return try answer.get()
    }

    func cancel() { complete(.failure(CancellationError())) }

    private func complete(_ answer: Result<[String: String], Error>) {
        condition.lock()
        if result == nil { result = answer }
        let running = task; task = nil; condition.broadcast(); condition.unlock(); running?.cancel()
    }
}
