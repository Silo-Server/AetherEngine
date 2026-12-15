import Foundation
import os

/// Observes real source requests. Hosts must redact URLs before persistence;
/// no headers, response bodies or localized error messages are included.
public enum SourceNetworkDiagnostics {
    public struct Context: Sendable, Equatable {
        public let playbackID: UUID, attemptID: UUID
        public init(playbackID: UUID, attemptID: UUID) { self.playbackID = playbackID; self.attemptID = attemptID }
    }

    @TaskLocal public static var context: Context?
    private static let requestContextKey = "AetherEngine.SourceNetworkDiagnostics.context"

    static func request(_ request: URLRequest, context: Context?) -> URLRequest {
        if context == nil, URLProtocol.property(forKey: requestContextKey, in: request) == nil { return request }
        let copy = (request as NSURLRequest).mutableCopy() as! NSMutableURLRequest
        if let context {
            URLProtocol.setProperty([context.playbackID.uuidString, context.attemptID.uuidString], forKey: requestContextKey, in: copy)
        } else {
            URLProtocol.removeProperty(forKey: requestContextKey, in: copy)
        }
        return copy as URLRequest
    }

    static func context(for request: URLRequest) -> Context? {
        guard let values = URLProtocol.property(forKey: requestContextKey, in: request) as? [String],
              values.count == 2, let p = UUID(uuidString: values[0]), let a = UUID(uuidString: values[1]) else { return nil }
        return Context(playbackID: p, attemptID: a)
    }

    public struct Role: RawRepresentable, Sendable, Equatable, Hashable, Codable {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public static let persistentRead = Role(rawValue: "PersistentRead"), chunkFetch = Role(rawValue: "ChunkFetch")
        public static let streaming = Role(rawValue: "Streaming"), probe = Role(rawValue: "Probe")
        public static let tailPrefetch = Role(rawValue: "TailPrefetch"), hlsPlaylist = Role(rawValue: "HLSPlaylist")
        public static let hlsSegment = Role(rawValue: "HLSSegment"), hlsKey = Role(rawValue: "HLSKey")
        public static let boundedBody = Role(rawValue: "BoundedBody")
    }

    public struct Phase: RawRepresentable, Sendable, Equatable, Hashable, Codable {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public static let response = Phase(rawValue: "response"), redirect = Phase(rawValue: "redirect")
        public static let completed = Phase(rawValue: "completed"), metrics = Phase(rawValue: "metrics")
        public static let bodyLimitExceeded = Phase(rawValue: "body_limit_exceeded"), abandoned = Phase(rawValue: "abandoned")
    }

    public struct Event: Sendable {
        public let requestID: UUID, role: Role, phase: Phase
        public let originalURL: URL?, url: URL?, status: Int?, urlErrorCode: Int?
        public let bytes: Int64, elapsedMilliseconds: Int
        public let dnsMilliseconds: Int?, connectMilliseconds: Int?, tlsMilliseconds: Int?, responseMilliseconds: Int?
        public let reusedConnection: Bool?, context: Context?

        init(requestID: UUID, role: Role, phase: Phase, originalURL: URL?, url: URL?,
             status: Int?, urlErrorCode: Int?, bytes: Int64, elapsedMilliseconds: Int,
             dnsMilliseconds: Int? = nil, connectMilliseconds: Int? = nil, tlsMilliseconds: Int? = nil,
             responseMilliseconds: Int? = nil, reusedConnection: Bool? = nil, context: Context? = nil) {
            self.requestID = requestID; self.role = role; self.phase = phase
            self.originalURL = originalURL; self.url = url; self.status = status
            self.urlErrorCode = urlErrorCode; self.bytes = bytes; self.elapsedMilliseconds = elapsedMilliseconds
            self.dnsMilliseconds = dnsMilliseconds; self.connectMilliseconds = connectMilliseconds
            self.tlsMilliseconds = tlsMilliseconds; self.responseMilliseconds = responseMilliseconds
            self.reusedConnection = reusedConnection; self.context = context
        }
    }

    private static let observer = OSAllocatedUnfairLock<(@Sendable (Event) -> Void)?>(initialState: nil)
    public static var handler: (@Sendable (Event) -> Void)? {
        get { observer.withLock { $0 } }
        set { observer.withLock { $0 = newValue } }
    }
    /// Fast gate so disabled paths skip UUID, uptime, and @TaskLocal allocations.
    static var hasHandler: Bool { observer.withLock { $0 != nil } }

    static func urlErrorCode(_ error: Error?) -> Int? {
        var next = error as NSError?
        for _ in 0..<8 {
            guard let cur = next else { return nil }
            if cur.domain == NSURLErrorDomain { return cur.code }
            next = cur.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return nil
    }

    final class Trace: Sendable {
        private struct Armed: Sendable { let id: UUID; let start: TimeInterval }
        private let role: Role, context: Context?, armed: Armed?
        private let lateArmed = OSAllocatedUnfairLock<Armed?>(initialState: nil)

        init(role: Role) {
            self.role = role
            if SourceNetworkDiagnostics.hasHandler {
                self.context = SourceNetworkDiagnostics.context
                self.armed = Armed(id: UUID(), start: ProcessInfo.processInfo.systemUptime)
            } else {
                self.context = nil; self.armed = nil
            }
        }

        init(role: Role, context: Context?) {
            self.role = role; self.context = context
            self.armed = SourceNetworkDiagnostics.hasHandler ? Armed(id: UUID(), start: ProcessInfo.processInfo.systemUptime) : nil
        }

        private func identity() -> Armed {
            if let armed { return armed }
            return lateArmed.withLock { s in
                if let s { return s }
                let c = Armed(id: UUID(), start: ProcessInfo.processInfo.systemUptime); s = c; return c
            }
        }

        func record(_ phase: Phase, originalURL: URL, url: URL, status: Int? = nil, bytes: Int64 = 0, error: Error? = nil) {
            guard let receive = SourceNetworkDiagnostics.handler else { return }
            let id = identity()
            receive(Event(requestID: id.id, role: role, phase: phase, originalURL: originalURL, url: url,
                          status: status, urlErrorCode: urlErrorCode(error), bytes: bytes,
                          elapsedMilliseconds: Int(max(0, ProcessInfo.processInfo.systemUptime - id.start) * 1_000),
                          context: context))
        }

        private func event(_ phase: Phase, task: URLSessionTask, url: URL? = nil, status: Int? = nil,
                           error: Error? = nil, tx: URLSessionTaskTransactionMetrics? = nil) -> Event {
            let ms: (Date?, Date?) -> Int? = { a, b in a.flatMap { s in b.map { Int(max(0, $0.timeIntervalSince(s)) * 1_000) } } }
            let id = identity()
            return Event(requestID: id.id, role: role, phase: phase, originalURL: task.originalRequest?.url,
                         url: url ?? task.currentRequest?.url, status: status ?? (task.response as? HTTPURLResponse)?.statusCode,
                         urlErrorCode: urlErrorCode(error), bytes: task.countOfBytesReceived,
                         elapsedMilliseconds: Int(max(0, ProcessInfo.processInfo.systemUptime - id.start) * 1_000),
                         dnsMilliseconds: ms(tx?.domainLookupStartDate, tx?.domainLookupEndDate),
                         connectMilliseconds: ms(tx?.connectStartDate, tx?.connectEndDate),
                         tlsMilliseconds: ms(tx?.secureConnectionStartDate, tx?.secureConnectionEndDate),
                         responseMilliseconds: ms(tx?.requestStartDate, tx?.responseStartDate),
                         reusedConnection: tx?.isReusedConnection, context: context)
        }

        func response(task: URLSessionTask, response: URLResponse) {
            guard let r = SourceNetworkDiagnostics.handler else { return }
            r(event(.response, task: task, url: response.url, status: (response as? HTTPURLResponse)?.statusCode))
        }
        func redirect(task: URLSessionTask, response: HTTPURLResponse, request: URLRequest) {
            guard let r = SourceNetworkDiagnostics.handler else { return }
            r(event(.redirect, task: task, url: request.url, status: response.statusCode))
        }
        func completed(task: URLSessionTask, error: Error?, phase: Phase = .completed) {
            guard let r = SourceNetworkDiagnostics.handler else { return }
            r(event(phase, task: task, error: error))
        }
        func metrics(task: URLSessionTask, metrics: URLSessionTaskMetrics) {
            guard let r = SourceNetworkDiagnostics.handler else { return }
            for tx in metrics.transactionMetrics {
                r(event(.metrics, task: task, url: tx.request.url, status: (tx.response as? HTTPURLResponse)?.statusCode, tx: tx))
            }
        }
    }
}
