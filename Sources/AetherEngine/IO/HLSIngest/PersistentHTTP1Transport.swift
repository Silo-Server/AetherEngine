import Foundation

/// AE#732: pooled persistent HTTP/1.1 transport for HLS VOD ingest under `LoadOptions.heldSourceConnection`.
final class PersistentHTTP1Transport: @unchecked Sendable {
    static let maxRedirects = 3, maxDrainBytes: Int64 = 2 * 1024 * 1024, drainDeadline: TimeInterval = 3
    private static let maxIdleOrigins = 2
    struct Response { let body: Data, response: HTTPURLResponse }
    private struct Claim { var connection: PersistentHTTP1Connection?; var waiters: [CheckedContinuation<Void, Never>] = [] }
    private final class OpenHop { var url: URL; var status: Int?; init(url: URL) { self.url = url } }
    struct Origin: Hashable, CustomStringConvertible {
        let secure: Bool, host: String, port: Int
        init?(_ url: URL) {
            guard let host = url.host?.lowercased(), !host.isEmpty,
                  let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
            secure = scheme == "https"; self.host = host; port = url.port ?? (secure ? 443 : 80)
        }
        var description: String { "\(secure ? "https" : "http")://\(host):\(port)" }
    }
    let label: String
    private let readTimeout: TimeInterval, lock = NSLock()
    private var idle: [Origin: PersistentHTTP1Connection] = [:], claims: [Origin: Claim] = [:]
    private var closed = false, nextConnectionID = 0
    init(label: String, readTimeout: TimeInterval = PersistentHTTP1Connection.defaultReadTimeout) {
        self.label = label; self.readTimeout = readTimeout
    }
    func get(
        _ url: URL, headers: [String: String], limit: Int,
        diagnosticContext: SourceNetworkDiagnostics.Context? = nil, role: SourceNetworkDiagnostics.Role = .boundedBody
    ) async throws -> Response {
        let body = try await open(url, headers: headers, limit: limit, diagnosticContext: diagnosticContext, role: role)
        var data = Data()
        while let chunk = try await body.next() { data.append(chunk) }
        return Response(body: data, response: body.response)
    }
    func open(
        _ url: URL, headers: [String: String], limit: Int,
        diagnosticContext: SourceNetworkDiagnostics.Context? = nil, role: SourceNetworkDiagnostics.Role = .boundedBody
    ) async throws -> Body {
        let trace = SourceNetworkDiagnostics.Trace(role: role, context: diagnosticContext), hop = OpenHop(url: url)
        do { return try await openLoop(url, headers: headers, limit: limit, trace: trace, hop: hop) } catch {
            trace.record(error is BoundedFetch.Exceeded ? .bodyLimitExceeded : .completed,
                         originalURL: url, url: hop.url, status: hop.status, error: error)
            throw error
        }
    }
    private func openLoop(
        _ url: URL, headers: [String: String], limit: Int, trace: SourceNetworkDiagnostics.Trace, hop: OpenHop
    ) async throws -> Body {
        var target = url, hops = 0
        while true {
            hop.url = target; hop.status = nil
            let hopHeaders = RedirectHeaderPolicy.headersToReplay(extraHeaders: headers, originalURL: url, redirectURL: target)
            let (connection, head, reused) = try await request(target, headers: hopHeaders)
            hop.status = head.status
            trace.record(.response, originalURL: url, url: target, status: head.status)
            let location = HeldSourceConnection.redirectLocation(head)
            guard let response = HeldSourceConnection.makeResponse(head, url: target) else {
                release(connection, refusal: "status \(head.status)")
                throw PersistentHTTP1Connection.ConnectionError.malformed("status \(head.status)")
            }
            if !(200..<300).contains(head.status) || location != nil {
                let refusal: String?
                do { refusal = try await connection.discardBody(head) } catch {
                    release(connection, refusal: Task.isCancelled ? "cancelled" : EngineLog.summary(of: error)); throw error
                }
                release(connection, refusal: refusal)
                if let location {
                    guard hops < Self.maxRedirects else { throw PersistentHTTP1Connection.ConnectionError.tooManyRedirects }
                    guard let next = HeldSourceConnection.resolveRedirect(location: location, from: target) else {
                        throw PersistentHTTP1Connection.ConnectionError.malformed("unresolvable Location: \(location)")
                    }
                    trace.record(.redirect, originalURL: url, url: next, status: head.status)
                    hops += 1; target = next; continue
                }
                trace.record(.completed, originalURL: url, url: target, status: head.status)
                return Body(finished: response)
            }
            let framing = HeldSourceConnection.framing(for: head)
            if case .identity(let length) = framing, length > Int64(limit) {
                release(connection, refusal: "body of \(length) bytes over the \(limit) byte limit")
                throw BoundedFetch.Exceeded(limit: limit)
            }
            return Body(transport: self, connection: connection, head: head, response: response,
                        framing: framing, limit: limit, reused: reused, trace: trace, originalURL: url)
        }
    }
    func close() {
        let (connections, waiters): ([PersistentHTTP1Connection], [CheckedContinuation<Void, Never>]) = lock.withLock {
            closed = true
            let conns = Array(idle.values) + claims.values.compactMap(\.connection), w = claims.values.flatMap(\.waiters)
            idle.removeAll(); claims.removeAll(); return (conns, w)
        }
        for c in connections { c.retire(reason: "transport closed") }
        for w in waiters { w.resume() }
    }
    private func request(_ target: URL, headers: [String: String]) async throws -> (PersistentHTTP1Connection, HeldSourceConnection.ResponseHead, Bool) {
        guard let origin = Origin(target) else { throw PersistentHTTP1Connection.ConnectionError.unsupportedURL(target) }
        var connection = try await checkOut(origin)
        do {
            return (connection, try await connection.sendRequest(target: target, headers: headers), connection.requestCount > 1)
        } catch PersistentHTTP1Connection.ConnectionError.staleKeepAlive where connection.requestCount > 1 {
            connection.retire(reason: "stale keep-alive")
            do {
                try Task.checkCancellation()
                connection = try lock.withLock {
                    if closed { throw CancellationError() }
                    let fresh = makeConnectionLocked(origin); claims[origin]?.connection = fresh; return fresh
                }
                return (connection, try await connection.sendRequest(target: target, headers: headers), false)
            } catch {
                release(connection, refusal: Task.isCancelled ? "cancelled" : EngineLog.summary(of: error)); throw error
            }
        } catch {
            release(connection, refusal: Task.isCancelled ? "cancelled" : EngineLog.summary(of: error)); throw error
        }
    }
    private func checkOut(_ origin: Origin) async throws -> PersistentHTTP1Connection {
        while true {
            try Task.checkCancellation()
            if let conn = try lock.withLock({ () -> PersistentHTTP1Connection? in
                if closed { throw CancellationError() }
                guard claims[origin] == nil else { return nil }
                let c = idle.removeValue(forKey: origin) ?? makeConnectionLocked(origin)
                claims[origin] = Claim(connection: c); return c
            }) { return conn }
            await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
                let parked: Bool = lock.withLock {
                    guard !closed, claims[origin] != nil else { return false }
                    claims[origin]?.waiters.append(waiter); return true
                }
                if !parked { waiter.resume() }
            }
        }
    }
    private func makeConnectionLocked(_ origin: Origin) -> PersistentHTTP1Connection {
        nextConnectionID += 1
        return PersistentHTTP1Connection(origin: origin, label: "\(label)#\(nextConnectionID)", readTimeout: readTimeout)
    }
    fileprivate func release(_ connection: PersistentHTTP1Connection, refusal inRefusal: String?) {
        let refusal = inRefusal ?? (connection.hasUnreadBytes ? "bytes left after the response" : nil)
        let (pooled, evicted, waiters): (Bool, [PersistentHTTP1Connection], [CheckedContinuation<Void, Never>]) = lock.withLock {
            var w: [CheckedContinuation<Void, Never>] = [], ev: [PersistentHTTP1Connection] = [], ok = false
            if let claim = claims[connection.origin], claim.connection === connection {
                claims.removeValue(forKey: connection.origin); w = claim.waiters
            }
            if refusal == nil, !closed, !connection.isRetired {
                if let prev = idle[connection.origin], prev !== connection { ev.append(prev) }
                idle[connection.origin] = connection; ok = true
                if idle.count > Self.maxIdleOrigins,
                   let oldest = idle.filter({ $0.key != connection.origin }).min(by: { $0.value.lastUsed < $1.value.lastUsed }) {
                    idle.removeValue(forKey: oldest.key); ev.append(oldest.value)
                }
            }
            return (ok, ev, w)
        }
        if !pooled { connection.retire(reason: refusal ?? "transport closed") }
        for stale in evicted { stale.retire(reason: "origin change") }
        for waiter in waiters { waiter.resume() }
    }
    final class Body: @unchecked Sendable {
        let response: HTTPURLResponse, expectedLength: Int64?
        private let transport: PersistentHTTP1Transport?, connection: PersistentHTTP1Connection?
        private let head: HeldSourceConnection.ResponseHead?, limit: Int, reused: Bool
        private let trace: SourceNetworkDiagnostics.Trace?, originalURL: URL?
        private let started = Date(), lock = NSLock()
        private var framing: HTTP1BodyFraming, received: Int64 = 0, reading = false, abandoned = false, released = false
        fileprivate init(finished response: HTTPURLResponse) {
            self.response = response; expectedLength = 0; transport = nil; connection = nil; head = nil
            limit = 0; reused = false; trace = nil; originalURL = nil; framing = .empty; released = true
        }
        fileprivate init(
            transport: PersistentHTTP1Transport, connection: PersistentHTTP1Connection,
            head: HeldSourceConnection.ResponseHead, response: HTTPURLResponse,
            framing: HTTP1BodyFraming, limit: Int, reused: Bool, trace: SourceNetworkDiagnostics.Trace, originalURL: URL
        ) {
            self.transport = transport; self.connection = connection; self.head = head; self.response = response
            self.framing = framing; self.limit = limit; self.reused = reused; self.trace = trace; self.originalURL = originalURL
            if case .identity(let length) = framing { expectedLength = length } else { expectedLength = nil }
        }
        deinit { finish(refusal: "body dropped mid-read", phase: .abandoned) }
        func next() async throws -> Data? {
            guard let connection else { return nil }
            if Task.isCancelled { abandon(); throw CancellationError() }
            let current: HTTP1BodyFraming? = lock.withLock { guard !released, !abandoned else { return nil }; reading = true; return framing }
            guard let current else { if lock.withLock({ abandoned }) { throw CancellationError() }; return nil }
            let chunk: Data?, advanced: HTTP1BodyFraming
            do {
                (chunk, advanced) = try await withTaskCancellationHandler {
                    try await connection.readChunk(current, progress: progress)
                } onCancel: { self.abandon() }
            } catch {
                let wasAbandoned: Bool = lock.withLock { reading = false; return abandoned }
                finish(refusal: (wasAbandoned ? "drain failed: " : "") + EngineLog.summary(of: error), error: error)
                if wasAbandoned { throw CancellationError() }
                throw error
            }
            enum Step { case deliver, end, overLimit, drain }
            let step: Step = lock.withLock {
                reading = false; framing = advanced
                if let chunk { received += Int64(chunk.count) }
                if abandoned { return .drain }
                if chunk == nil { return .end }
                return received > Int64(limit) ? .overLimit : .deliver
            }
            switch step {
            case .deliver: return chunk
            case .end:
                let refusal = head.flatMap { PersistentHTTP1Connection.reuseRefusal($0, advanced) }
                EngineLog.emitLazy("[HLSVODIngest] AE#732 connection \(connection.label) request \(connection.requestCount) status=\(response.statusCode) \(progress()) \(reused ? "reused" : "fresh")\(refusal.map { ", not reusable: \($0)" } ?? "")", category: .engine, level: .verbose)
                finish(refusal: refusal); return nil
            case .overLimit:
                finish(refusal: "body over the \(limit) byte limit", phase: .bodyLimitExceeded)
                throw BoundedFetch.Exceeded(limit: limit)
            case .drain:
                if chunk == nil { finish(refusal: head.flatMap { PersistentHTTP1Connection.reuseRefusal($0, advanced) }, drained: true) }
                else { Task { await self.drain() } }
                throw CancellationError()
            }
        }
        func abandon() {
            guard let connection else { return }
            let decision: (inFlight: Bool, drainable: Bool)? = lock.withLock {
                guard !released, !abandoned else { return nil }
                abandoned = true
                switch framing {
                case .identity(let rem): return (reading, rem <= PersistentHTTP1Transport.maxDrainBytes && drainsInTimeLocked(rem))
                case .chunked, .empty: return (reading, true)
                case .untilClose: return (reading, false)
                }
            }
            guard let decision else { return }
            guard decision.drainable else { finish(refusal: "abandoned mid-body, \(progress())"); return }
            EngineLog.emitLazy("[HLSVODIngest] AE#732 connection \(connection.label) draining abandoned body, \(progress())", category: .engine)
            Task {
                try? await Task.sleep(nanoseconds: UInt64(PersistentHTTP1Transport.drainDeadline * 1_000_000_000))
                self.finish(refusal: "drain not done within \(Int(PersistentHTTP1Transport.drainDeadline)) s, \(self.progress())")
            }
            if !decision.inFlight { Task { await self.drain() } }
        }
        private func drainsInTimeLocked(_ remaining: Int64) -> Bool {
            let elapsed = Date().timeIntervalSince(started)
            guard remaining > 0, received > 0, elapsed >= 0.25 else { return true }
            return Double(remaining) / (Double(received) / elapsed) <= PersistentHTTP1Transport.drainDeadline
        }
        private func drain() async {
            guard let connection else { return }
            var drained: Int64 = 0
            while let current = lock.withLock({ released ? nil : framing }) {
                do {
                    let (chunk, advanced) = try await connection.readChunk(current, progress: progress)
                    lock.withLock { framing = advanced }
                    guard let chunk else {
                        finish(refusal: head.flatMap { PersistentHTTP1Connection.reuseRefusal($0, advanced) }, drained: true); return
                    }
                    drained += Int64(chunk.count)
                    if drained > PersistentHTTP1Transport.maxDrainBytes {
                        finish(refusal: "drain over \(PersistentHTTP1Transport.maxDrainBytes) bytes"); return
                    }
                } catch { finish(refusal: "drain failed: \(EngineLog.summary(of: error))", error: error); return }
            }
        }
        private func finish(refusal: String?, drained: Bool = false, phase: SourceNetworkDiagnostics.Phase = .completed, error: Error? = nil) {
            guard let connection else { return }
            let outcome: (bytes: Int64, abandoned: Bool)? = lock.withLock { guard !released else { return nil }; released = true; return (received, abandoned) }
            guard let outcome else { return }
            if drained, refusal == nil {
                EngineLog.emitLazy("[HLSVODIngest] AE#732 connection \(connection.label) drained, kept for the next request", category: .engine)
            }
            if let transport { transport.release(connection, refusal: refusal) } else { connection.retire(reason: refusal ?? "transport gone") }
            if let trace, let originalURL {
                trace.record(outcome.abandoned ? .abandoned : phase, originalURL: originalURL,
                             url: response.url ?? originalURL, status: response.statusCode, bytes: outcome.bytes, error: error)
            }
        }
        private func progress() -> String {
            let (count, expected) = lock.withLock { (received, expectedLength) }
            return "\(count)/\(expected.map(String.init) ?? "?") bytes in \(String(format: "%.1f", Date().timeIntervalSince(started))) s"
        }
    }
}

/// One keep-alive HTTP/1.1 connection backed by `URLSessionStreamTask` and `WireByteBuffer`.
final class PersistentHTTP1Connection: @unchecked Sendable {
    typealias Framing = HTTP1BodyFraming
    static let defaultReadTimeout: TimeInterval = 30, headDeadline: TimeInterval = 45, lateHeadReadTimeout: TimeInterval = 0.5
    private static let writeTimeout: TimeInterval = 20, maxReadBytes = 1 * 1024 * 1024, maxDiscardedBodyBytes = 64 * 1024
    enum ConnectionError: LocalizedError {
        case malformed(String), tooManyRedirects, unsupportedURL(URL), staleKeepAlive
        case headDeadlineExceeded, stalled(seconds: TimeInterval, progress: String)
        var errorDescription: String? {
            switch self {
            case .malformed(let detail): return "malformed HTTP response: \(detail)"
            case .tooManyRedirects: return "too many redirects"
            case .unsupportedURL(let url): return "unsupported URL for a persistent connection: \(url)"
            case .staleKeepAlive: return "keep-alive connection closed by the origin"
            case .headDeadlineExceeded: return "no response head within \(Int(PersistentHTTP1Connection.headDeadline)) s"
            case .stalled(let seconds, let progress):
                return "body stalled, no bytes for \(String(format: "%g", seconds)) s after \(progress)"
            }
        }
    }
    let origin: PersistentHTTP1Transport.Origin, label: String
    private let readTimeout: TimeInterval, stateLock = NSLock()
    private var session: URLSession?, task: URLSessionStreamTask?, retired = false, pending = WireByteBuffer()
    private var _requestCount = 0, _lastUsed = Date.distantPast
    init(origin: PersistentHTTP1Transport.Origin, label: String, readTimeout: TimeInterval = defaultReadTimeout) {
        self.origin = origin; self.label = label; self.readTimeout = readTimeout
    }
    var requestCount: Int { stateLock.withLock { _requestCount } }
    var isRetired: Bool { stateLock.withLock { retired } }
    var lastUsed: Date { stateLock.withLock { _lastUsed } }
    var hasUnreadBytes: Bool { stateLock.withLock { !pending.isEmpty } }
    func sendRequest(target: URL, headers: [String: String]) async throws -> HeldSourceConnection.ResponseHead {
        let task = try connectIfNeeded()
        let reused: Bool = stateLock.withLock { _requestCount += 1; _lastUsed = Date(); return _requestCount > 1 }
        let deadline = Date().addingTimeInterval(Self.headDeadline)
        return try await withTaskCancellationHandler {
            let request = try HeldSourceConnection.requestBytes(
                target: target, host: origin.host, port: origin.port, secure: origin.secure,
                offset: nil, extraHeaders: headers, userAgent: nil)
            do { try await task.write(request, timeout: Self.writeTimeout) } catch {
                if reused, !Task.isCancelled { throw ConnectionError.staleKeepAlive }; throw error
            }
            do { return try await readHead(task, reused: reused, deadline: deadline) }
            catch let error as ConnectionError { throw error }
            catch { if reused, !Task.isCancelled { throw ConnectionError.staleKeepAlive }; throw error }
        } onCancel: { self.retire(reason: "cancelled") }
    }
    func readChunk(_ framing: Framing, progress: () -> String, isolation: isolated (any Actor)? = #isolation) async throws -> (Data?, Framing) {
        guard let task = stateLock.withLock({ retired ? nil : task }) else { throw CancellationError() }
        var framing = framing
        while true {
            switch try framing.poll(upTo: Self.maxReadBytes) {
            case .emit(let out): return (out, framing)
            case .eof: return (nil, framing)
            case .needBytes(let want):
                guard let data = try await nextBytes(task, upTo: want, progress: progress) else {
                    if case .identity(let rem) = framing { throw ConnectionError.malformed("connection closed \(rem) bytes before the end of the body") }
                    if case .chunked = framing { throw ConnectionError.malformed("connection closed inside a chunked body") }
                    return (nil, framing)
                }
                if let out = framing.feed(data) { return (out, framing) }
            }
        }
    }
    func discardBody(_ head: HeldSourceConnection.ResponseHead) async throws -> String? {
        var framing = Self.framing(for: head)
        if case .identity(let length) = framing, length > Int64(Self.maxDiscardedBodyBytes) { return "status \(head.status) body not drained" }
        var discarded = 0
        let started = Date()
        while true {
            if Date().timeIntervalSince(started) > Self.headDeadline { return "status \(head.status) body too slow to drain" }
            let (chunk, advanced) = try await readChunk(framing, progress: { "\(discarded) discarded bytes" })
            framing = advanced
            guard let chunk else { break }
            discarded += chunk.count
            if discarded > Self.maxDiscardedBodyBytes { return "status \(head.status) body not drained" }
        }
        return Self.reuseRefusal(head, framing)
    }
    func retire(reason: String) {
        let (task, session, count): (URLSessionStreamTask?, URLSession?, Int) = stateLock.withLock {
            if retired { return (nil, nil, 0) }
            retired = true; let result = (self.task, self.session, _requestCount)
            self.task = nil; self.session = nil; pending.removeAll(); return result
        }
        HeldSourceConnection.closeStream(task, session)
        guard task != nil else { return }
        EngineLog.emitLazy("[HLSVODIngest] AE#732 connection \(label) \(origin) closed after \(count) request\(count == 1 ? "" : "s") reason=\(reason)", category: .engine)
    }
    static func reuseRefusal(_ head: HeldSourceConnection.ResponseHead, _ framing: Framing) -> String? {
        if case .untilClose = framing { return "body framed by close" }
        let conn = head.headers["connection"]?.lowercased() ?? ""
        if conn.split(separator: ",").contains(where: { $0.trimmingCharacters(in: .whitespaces) == "close" }) { return "server close" }
        return head.statusLine.hasPrefix("HTTP/1.1") ? nil : "not HTTP/1.1 (\(head.statusLine.prefix(8)))"
    }
    static func framing(for head: HeldSourceConnection.ResponseHead) -> Framing { HeldSourceConnection.framing(for: head) }
    static func headReadTimeout(left: TimeInterval, readTimeout: TimeInterval, lateReadSpent: Bool) -> TimeInterval? {
        left > 0 ? min(readTimeout, left) : (lateReadSpent ? nil : lateHeadReadTimeout)
    }
    private func connectIfNeeded() throws -> URLSessionStreamTask {
        let (task, opened): (URLSessionStreamTask, Bool) = try stateLock.withLock {
            if retired { throw CancellationError() }
            if let task { return (task, false) }
            let (session, task) = HeldSourceConnection.openStream(
                host: origin.host, port: origin.port, secure: origin.secure,
                readTimeout: readTimeout, delegateQueue: nil, startNow: false)
            self.session = session; self.task = task; return (task, true)
        }
        if opened {
            task.resume(); if origin.secure { task.startSecureConnection() }
            EngineLog.emitLazy("[HLSVODIngest] AE#732 connection \(label) open \(origin) protocol=http/1.1", category: .engine)
        }
        return task
    }
    private func readHead(_ task: URLSessionStreamTask, reused: Bool, deadline: Date) async throws -> HeldSourceConnection.ResponseHead {
        var lateReadSpent = false
        while true {
            do {
                if let parsed = try stateLock.withLock({ try pending.popNonInterimHead() }) { return parsed }
            } catch HeldSourceConnection.ConnectionError.malformedResponse(let detail) {
                throw ConnectionError.malformed(detail)
            }
            try Task.checkCancellation()
            let left = deadline.timeIntervalSinceNow
            guard let timeout = Self.headReadTimeout(left: left, readTimeout: readTimeout, lateReadSpent: lateReadSpent) else {
                throw ConnectionError.headDeadlineExceeded
            }
            if left <= 0 { lateReadSpent = true }
            let (chunk, eof): (Data, Bool)
            do {
                let (data, isEOF) = try await task.readData(ofMinLength: 1, maxLength: 64 * 1024, timeout: timeout)
                (chunk, eof) = (data ?? Data(), isEOF)
            } catch where HeldSourceConnection.isTimeoutError(error) {
                if left < readTimeout { throw ConnectionError.headDeadlineExceeded }
                throw error
            }
            if chunk.isEmpty && eof {
                if reused, stateLock.withLock({ pending.isEmpty }) { throw ConnectionError.staleKeepAlive }
                throw ConnectionError.malformed("connection closed before a response head")
            }
            stateLock.withLock { pending.append(chunk) }
        }
    }
    private func nextBytes(
        _ task: URLSessionStreamTask, upTo limit: Int, progress: () -> String, isolation: isolated (any Actor)? = #isolation
    ) async throws -> Data? {
        let buffered = stateLock.withLock { pending.take(upTo: limit) }
        if !buffered.isEmpty { return buffered }
        do {
            let (data, eof) = try await task.readData(ofMinLength: 1, maxLength: max(1, limit), timeout: readTimeout)
            let bytes = data ?? Data()
            return (bytes.isEmpty && eof) ? nil : bytes
        } catch where HeldSourceConnection.isTimeoutError(error) {
            throw ConnectionError.stalled(seconds: readTimeout, progress: progress())
        }
    }
}
