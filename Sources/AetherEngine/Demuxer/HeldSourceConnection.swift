import Foundation

/// #377: pull-driven HTTP/1.1 connection (`LoadOptions.heldSourceConnection`) over `URLSessionStreamTask`.
protocol HeldSourceConnectionDelegate: AnyObject {
    func heldConnection(_ connection: HeldSourceConnection, didReceive response: HTTPURLResponse, from url: URL) -> Bool
    func heldConnection(_ connection: HeldSourceConnection, didReceive data: Data)
    func heldConnectionPullBudget(_ connection: HeldSourceConnection) -> Int
    func heldConnection(_ connection: HeldSourceConnection, didEndWith error: Error?)
}

/// Head-offset byte buffer replacing `Data.removeFirst` (monotonic backing-buffer leak) with O(1)
/// head advancement, immediate release on drain, and bounded 2x compaction.
struct WireByteBuffer {
    private var storage = Data(), head = 0
    private static let compactThreshold = 64 * 1024
    var count: Int { storage.count - head }
    var isEmpty: Bool { head >= storage.count }
    mutating func append(_ data: Data) {
        guard !data.isEmpty else { return }
        if isEmpty { storage = data; head = 0 } else { storage.append(data) }
    }
    mutating func take(upTo limit: Int) -> Data {
        let n = min(max(0, limit), count)
        guard n > 0 else { return Data() }
        if head == 0 && n == storage.count { let out = storage; removeAll(); return out }
        let start = storage.startIndex + head, out = Data(storage[start..<(start + n)])
        advance(by: n); return out
    }
    mutating func takeLine(upTo maxSearch: Int, separator: Data) -> (line: Data, consumed: Int)? {
        let start = storage.startIndex + head, searchEnd = min(storage.endIndex, start + maxSearch)
        guard let range = storage.range(of: separator, in: start..<searchEnd) else { return nil }
        let line = Data(storage[start..<range.lowerBound]), consumed = storage.distance(from: start, to: range.upperBound)
        advance(by: consumed); return (line, consumed)
    }
    /// Pops and parses non-interim HTTP/1.1 response heads directly from the buffer, skipping 1xx.
    mutating func popNonInterimHead() throws -> HeldSourceConnection.ResponseHead? {
        while let (rawHead, _) = takeLine(upTo: HeldSourceConnection.maxHeadBytes + 4, separator: HeldSourceConnection.headerTerminator) {
            let parsed = try HeldSourceConnection.ResponseHead(rawHead: rawHead)
            if !HeldSourceConnection.isInterim(parsed) { return parsed }
        }
        if count > HeldSourceConnection.maxHeadBytes {
            throw HeldSourceConnection.ConnectionError.malformedResponse("no head terminator in \(HeldSourceConnection.maxHeadBytes) bytes")
        }
        return nil
    }
    mutating func advance(by n: Int) {
        head += min(max(0, n), count)
        if head >= storage.count { removeAll() }
        else if head >= Self.compactThreshold, head * 2 >= storage.count { storage = Data(storage[(storage.startIndex + head)...]); head = 0 }
    }
    mutating func removeAll() { storage = Data(); head = 0 }
}

/// Shared HTTP/1.1 body framing state machine for `HeldSourceConnection` and `PersistentHTTP1Connection`.
enum HTTP1BodyFraming {
    case empty, identity(remaining: Int64), chunked(ChunkedBodyDecoder), untilClose
    enum Step { case emit(Data), eof, needBytes(Int) }
    mutating func poll(upTo limit: Int) throws -> Step {
        switch self {
        case .empty: return .eof
        case .identity(let rem): return rem <= 0 ? .eof : .needBytes(Int(min(Int64(limit), rem)))
        case .chunked(let dec):
            if let out = try dec.take(upTo: limit) { return .emit(out) }
            return dec.isComplete ? .eof : .needBytes(limit)
        case .untilClose: return .needBytes(limit)
        }
    }
    mutating func feed(_ data: Data) -> Data? {
        switch self {
        case .identity(let rem): self = .identity(remaining: rem - Int64(data.count)); return data
        case .chunked(let dec): dec.feed(data); return nil
        case .untilClose: return data
        case .empty: return nil
        }
    }
}

final class HeldSourceConnection: @unchecked Sendable {
    private static let maxReadBytes = 1 * 1024 * 1024, maxRedirects = 3
    private static let readTimeout: TimeInterval = 30, writeTimeout: TimeInterval = 20
    static let maxHeadBytes = 128 * 1024, headerTerminator = Data("\r\n\r\n".utf8)
    enum ConnectionError: LocalizedError {
        case malformedResponse(String), tooManyRedirects, unsupportedURL(URL), invalidHeaderField(String)
        var errorDescription: String? {
            switch self {
            case .invalidHeaderField(let name): return "a line break in the request field \(name)"
            case .malformedResponse(let detail): return "malformed HTTP response: \(detail)"
            case .tooManyRedirects: return "too many redirects"
            case .unsupportedURL(let url): return "unsupported URL for a held connection: \(url)"
            }
        }
    }
    private weak var delegate: HeldSourceConnectionDelegate?
    private let extraHeaders: [String: String], offset: Int64, userAgent: String?, queue: DispatchQueue
    let generation: Int
    private var ticket: OriginRequestBudget.Ticket?
    private let stateLock = NSLock()
    private var _cancelled = false, session: URLSession?, task: URLSessionStreamTask?, pending = WireByteBuffer()
    private(set) var respondedBy: URL
    init(
        url: URL, offset: Int64, extraHeaders: [String: String], userAgent: String?, label: String,
        generation: Int = 0, ticket: OriginRequestBudget.Ticket? = nil, delegate: HeldSourceConnectionDelegate
    ) {
        self.respondedBy = url; self.offset = offset; self.extraHeaders = extraHeaders; self.userAgent = userAgent
        self.generation = generation; self.ticket = ticket; self.delegate = delegate
        self.queue = DispatchQueue(label: "aether.avio.held.\(label)", qos: .userInitiated)
    }
    var isCancelled: Bool { stateLock.withLock { _cancelled } }
    func start() { queue.async { [weak self] in self?.run() } }
    func releaseOriginTicket() {
        let held: OriginRequestBudget.Ticket? = stateLock.withLock { defer { ticket = nil }; return ticket }
        OriginRequestBudget.shared.release(held)
    }
    func cancel() {
        let pair: (URLSessionStreamTask?, URLSession?) = stateLock.withLock {
            if _cancelled { return (nil, nil) }
            _cancelled = true; return detachSocketLocked()
        }
        Self.closeStream(pair.0, pair.1)
    }
    private func detachSocketLocked() -> (URLSessionStreamTask?, URLSession?) {
        let pair = (task, session); task = nil; session = nil; pending.removeAll(); return pair
    }
    private func run() {
        var failure: Error?
        do { try openAndPump() } catch { failure = isCancelled ? nil : error }
        cancel()
        delegate?.heldConnection(self, didEndWith: failure)
    }
    private func openAndPump() throws {
        let source = respondedBy
        var target = respondedBy, hops = 0
        while !isCancelled {
            let head = try open(target, headers: RedirectHeaderPolicy.headersToReplay(
                extraHeaders: extraHeaders, originalURL: source, redirectURL: target))
            if let location = Self.redirectLocation(head) {
                guard hops < Self.maxRedirects else { throw ConnectionError.tooManyRedirects }
                guard let next = Self.resolveRedirect(location: location, from: target) else {
                    throw ConnectionError.malformedResponse("unresolvable Location: \(location)")
                }
                hops += 1
                let pair = stateLock.withLock { detachSocketLocked() }
                Self.closeStream(pair.0, pair.1)
                OriginRequestBudget.shared.noteRedirect(from: source, to: next)
                target = next; continue
            }
            respondedBy = target
            guard let response = Self.makeResponse(head, url: target) else { throw ConnectionError.malformedResponse("status \(head.status)") }
            guard delegate?.heldConnection(self, didReceive: response, from: target) == true else { return }
            try pump(framing: Self.framing(for: head))
            return
        }
    }
    private func open(_ target: URL, headers: [String: String]) throws -> ResponseHead {
        guard let host = target.host, let scheme = target.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw ConnectionError.unsupportedURL(target)
        }
        let secure = scheme == "https", port = target.port ?? (secure ? 443 : 80)
        let (session, task) = Self.openStream(host: host, port: port, secure: secure, readTimeout: Self.readTimeout,
                                              delegateQueue: AVIOReader.makePlaybackDelegateQueue(), startNow: false)
        let aborted: Bool = stateLock.withLock {
            if _cancelled { return true }
            self.session = session; self.task = task; pending.removeAll(); return false
        }
        if aborted { session.invalidateAndCancel(); throw CancellationError() }
        task.resume(); if secure { task.startSecureConnection() }
        try write(Self.requestBytes(target: target, host: host, port: port, secure: secure,
                                    offset: offset, extraHeaders: headers, userAgent: userAgent))
        while true {
            if let head = try stateLock.withLock({ try pending.popNonInterimHead() }) { return head }
            let (chunk, eof) = try readFromSocket(maxLength: 64 * 1024)
            if chunk.isEmpty && eof { throw ConnectionError.malformedResponse("connection closed before a response head") }
            stateLock.withLock { pending.append(chunk) }
        }
    }
    private func pump(framing: HTTP1BodyFraming) throws {
        var framing = framing
        while !isCancelled, let delegate {
            let budget = delegate.heldConnectionPullBudget(self)
            if budget <= 0 || isCancelled { return }
            guard let wire = try nextWireBytes(upTo: min(budget, Self.maxReadBytes), framing: &framing) else { return }
            if !wire.isEmpty { delegate.heldConnection(self, didReceive: wire) }
        }
    }
    private func nextWireBytes(upTo limit: Int, framing: inout HTTP1BodyFraming) throws -> Data? {
        while true {
            switch try framing.poll(upTo: limit) {
            case .emit(let out): return out
            case .eof: return nil
            case .needBytes(let want):
                guard let data = try readBody(upTo: want) else {
                    if case .chunked = framing { throw ConnectionError.malformedResponse("connection closed inside a chunked body") }
                    return nil
                }
                if let out = framing.feed(data) { return out }
            }
        }
    }
    private final class CallbackOutcome: @unchecked Sendable { var data = Data(); var atEOF = false; var error: Error? }
    private func write(_ data: Data) throws {
        guard let task = stateLock.withLock({ _cancelled ? nil : task }) else { throw CancellationError() }
        let out = CallbackOutcome(), done = DispatchSemaphore(value: 0)
        task.write(data, timeout: Self.writeTimeout) { out.error = $0; done.signal() }
        done.wait()
        if let error = out.error { throw error }
    }
    private func readBody(upTo limit: Int) throws -> Data? {
        let buffered = stateLock.withLock { pending.take(upTo: limit) }
        if !buffered.isEmpty { return buffered }
        let (data, eof) = try readFromSocket(maxLength: limit)
        return (data.isEmpty && eof) ? nil : data
    }
    private func readFromSocket(maxLength: Int) throws -> (Data, Bool) {
        guard let task = stateLock.withLock({ _cancelled ? nil : task }) else { throw CancellationError() }
        let out = CallbackOutcome(), done = DispatchSemaphore(value: 0)
        task.readData(ofMinLength: 1, maxLength: max(1, maxLength), timeout: Self.readTimeout) { data, eof, error in
            out.data = data ?? Data(); out.atEOF = eof; out.error = error; done.signal()
        }
        done.wait()
        if let error = out.error { throw error }
        return (out.data, out.atEOF)
    }
}

extension HeldSourceConnection {
    struct ResponseHead {
        let status: Int, headers: [String: String], statusLine: String
        init(rawHead: Data) throws {
            var lines = String(decoding: rawHead, as: UTF8.self).components(separatedBy: "\r\n")
            statusLine = lines.isEmpty ? "" : lines.removeFirst()
            let parts = statusLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count >= 2, let code = Int(parts[1]) else { throw ConnectionError.malformedResponse("status line: \(statusLine)") }
            status = code
            var h: [String: String] = [:]
            for line in lines where !line.isEmpty {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let k = String(line[..<colon].lowercased()), v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                h[k] = h[k].map { $0 + ", " + v } ?? v
            }
            self.headers = h
        }
    }
    enum BodyFramingKind: Equatable { case empty, chunked, identity(Int64), untilClose }
    static func openStream(
        host: String, port: Int, secure: Bool, readTimeout: TimeInterval, delegateQueue: OperationQueue?, startNow: Bool = true
    ) -> (URLSession, URLSessionStreamTask) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = readTimeout; config.timeoutIntervalForResource = .greatestFiniteMagnitude
        // AE#1196: stream tasks inherit EngineNetwork.proxyConfigurations.
        let session = URLSession(configuration: EngineNetwork.configure(config), delegate: EngineTLS.sessionDelegate, delegateQueue: delegateQueue)
        let task = session.streamTask(withHostName: host, port: port)
        if startNow { task.resume(); if secure { task.startSecureConnection() } }
        return (session, task)
    }
    static func closeStream(_ task: URLSessionStreamTask?, _ session: URLSession?) { task?.closeRead(); task?.closeWrite(); session?.invalidateAndCancel() }
    static func isTimeoutError(_ error: Error) -> Bool {
        let e = error as NSError
        return (e.domain == NSPOSIXErrorDomain && e.code == Int(ETIMEDOUT)) || (e.domain == NSURLErrorDomain && e.code == NSURLErrorTimedOut)
    }
    static func resolveRedirect(location: String, from target: URL) -> URL? {
        guard let resolved = URL(string: location, relativeTo: target)?.absoluteURL else { return nil }
        return RedirectHeaderPolicy.upgradedDowngrade(resolved, from: target) ?? resolved
    }
    static func isInterim(_ head: ResponseHead) -> Bool { (100..<200).contains(head.status) && head.status != 101 }
    static func bodyFramingKind(for head: ResponseHead) -> BodyFramingKind {
        if (100..<200).contains(head.status) || head.status == 204 || head.status == 304 { return .empty }
        if head.headers["transfer-encoding"]?.lowercased().contains("chunked") == true { return .chunked }
        if let raw = head.headers["content-length"], let length = Int64(raw), length >= 0 { return .identity(length) }
        return .untilClose
    }
    static func framing(for head: ResponseHead) -> HTTP1BodyFraming {
        switch bodyFramingKind(for: head) {
        case .empty: return .empty
        case .chunked: return .chunked(ChunkedBodyDecoder())
        case .identity(let length): return .identity(remaining: length)
        case .untilClose: return .untilClose
        }
    }
    static func redirectLocation(_ head: ResponseHead) -> String? {
        ((301...308).contains(head.status) && head.status != 304 && head.status != 305) ? head.headers["location"] : nil
    }
    static func makeResponse(_ head: ResponseHead, url: URL) -> HTTPURLResponse? {
        HTTPURLResponse(url: url, statusCode: head.status, httpVersion: "HTTP/1.1", headerFields: head.headers)
    }
    static func requestBytes(
        target: URL, host: String, port: Int, secure: Bool, offset: Int64?, extraHeaders: [String: String], userAgent: String?
    ) throws -> Data {
        let components = URLComponents(url: target, resolvingAgainstBaseURL: true)
        let encodedPath = components?.percentEncodedPath ?? ""
        var path = encodedPath.isEmpty ? "/" : encodedPath
        if let query = components?.percentEncodedQuery, !query.isEmpty { path += "?" + query }
        let hostName = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        let hostHeader = (secure && port == 443) || (!secure && port == 80) ? hostName : "\(hostName):\(port)"
        var lines = ["GET \(path) HTTP/1.1", "Host: \(hostHeader)"]
        if let offset { lines.append("Range: bytes=\(offset)-") }
        lines += ["Accept: */*", "Accept-Encoding: identity", "Connection: keep-alive"]
        if let userAgent { lines.append("User-Agent: \(userAgent)") }
        let reserved = Set(["host", "connection", "accept-encoding"] + (offset == nil ? [] : ["range"]))
        for (name, value) in extraHeaders where !reserved.contains(name.lowercased()) {
            lines.removeAll { $0.lowercased().hasPrefix(name.lowercased() + ":") }
            lines.append("\(name): \(value)")
        }
        if let bad = lines.first(where: { $0.contains(where: \.isNewline) }) {
            throw ConnectionError.invalidHeaderField(String(bad.prefix(while: { $0 != ":" && $0 != " " })))
        }
        return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    }
}

/// `Transfer-Encoding: chunked` decoder backed by `WireByteBuffer` (audit DMX-111).
final class ChunkedBodyDecoder {
    private enum State { case size, data(remaining: Int), dataTerminator, trailer, done }
    static let maxLineBytes = 4096, maxFramingBytes = 64 * 1024
    private static let crlf = Data("\r\n".utf8)
    private var buffer = WireByteBuffer(), state: State = .size, framingBytes = 0
    var isComplete: Bool { if case .done = state { return true }; return false }
    func feed(_ data: Data) { buffer.append(data) }
    func take(upTo limit: Int) throws -> Data? {
        var out = Data()
        loop: while out.count < limit {
            switch state {
            case .done: break loop
            case .size:
                guard let line = try takeLine() else { break loop }
                if line.isEmpty { continue }
                let field = line.split(separator: ";", maxSplits: 1).first.map(String.init) ?? line
                guard let size = Int(field.trimmingCharacters(in: .whitespaces), radix: 16), size >= 0 else { throw ChunkedError.badChunkSize(line) }
                state = size == 0 ? .trailer : .data(remaining: size)
            case .data(let remaining):
                let want = min(remaining, min(limit - out.count, buffer.count))
                if want == 0 { break loop }
                out.append(buffer.take(upTo: want)); framingBytes = 0
                state = remaining - want == 0 ? .dataTerminator : .data(remaining: remaining - want)
            case .dataTerminator:
                guard let line = try takeLine() else { break loop }
                guard line.isEmpty else { throw ChunkedError.expectedChunkTerminator(line) }
                state = .size
            case .trailer:
                guard let line = try takeLine() else { break loop }
                if line.isEmpty { state = .done }
            }
        }
        return out.isEmpty ? nil : out
    }
    private func takeLine() throws -> String? {
        guard let (lineBytes, consumed) = buffer.takeLine(upTo: Self.maxLineBytes + 2, separator: Self.crlf) else {
            if buffer.count >= Self.maxLineBytes + 2 { throw ChunkedError.lineTooLong }
            return nil
        }
        framingBytes += consumed
        if framingBytes > Self.maxFramingBytes { throw ChunkedError.framingTooLong }
        return String(decoding: lineBytes, as: UTF8.self)
    }
    enum ChunkedError: LocalizedError, Equatable {
        case badChunkSize(String), expectedChunkTerminator(String), lineTooLong, framingTooLong
        var errorDescription: String? {
            switch self {
            case .badChunkSize(let line): return "bad chunk size line: \(line)"
            case .expectedChunkTerminator(let line): return "expected a chunk terminator, got: \(line)"
            case .lineTooLong: return "a chunked size or trailer line passed \(ChunkedBodyDecoder.maxLineBytes) bytes"
            case .framingTooLong: return "chunked framing passed \(ChunkedBodyDecoder.maxFramingBytes) bytes without a body byte"
            }
        }
    }
}

extension HeldSourceConnection: PersistentTransfer {
    func startTransfer() { start() }
    func cancelTransfer() { cancel() }
    var isDemandDriven: Bool { true }
}
