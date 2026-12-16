import Foundation

/// Preserves Range and policy-filtered extra headers across redirects (#126) and books redirect
/// chains with `OriginRequestBudget` (#388) after any https upgrade (#954).
func redirectPreservingHeaders(
    task: URLSessionTask, response: HTTPURLResponse, newRequest request: URLRequest, extraHeaders: [String: String]
) -> URLRequest {
    let next = RedirectHeaderPolicy.redirectRequest(
        request, originalURL: task.originalRequest?.url, redirectedBy: response.url,
        originalRange: task.originalRequest?.value(forHTTPHeaderField: "Range"), extraHeaders: extraHeaders)
    if let from = task.originalRequest?.url, let to = next.url { OriginRequestBudget.shared.noteRedirect(from: from, to: to) }
    return next
}

/// Active media stream transfer: pushed (`URLSessionDataTask` via `StreamingHTTPTransfer`) or
/// pull-driven (`HeldSourceConnection`, #377).
protocol PersistentTransfer: AnyObject {
    func startTransfer()
    func cancelTransfer()
    func releaseOriginTicket()
    var isDemandDriven: Bool { get }
}

extension URLSessionDataTask: PersistentTransfer {
    func startTransfer() { resume() }
    func cancelTransfer() { cancel() }
    func releaseOriginTicket() { (delegate as? StreamingHTTPTransfer)?.releaseOriginTicket() }
    var isDemandDriven: Bool { false }
}

/// Shared TLS trust, redirect header scrubbing, and task-metrics plumbing for HTTP delegates.
class EngineHTTPDelegate: EngineTLS.RedirectScrubbingDelegate, @unchecked Sendable {
    let trace: SourceNetworkDiagnostics.Trace?
    let extraHeaders: [String: String]?
    let useEngineTLS: Bool
    init(
        role: SourceNetworkDiagnostics.Role? = nil, diagnosticContext: SourceNetworkDiagnostics.Context? = nil,
        extraHeaders: [String: String]? = nil, useEngineTLS: Bool = true, mergesIsolatedCookieJar: Bool = false
    ) {
        self.trace = role.map { SourceNetworkDiagnostics.Trace(role: $0, context: diagnosticContext) }
        self.extraHeaders = extraHeaders; self.useEngineTLS = useEngineTLS
        super.init(mergesIsolatedCookieJar: mergesIsolatedCookieJar)
    }
    func customRedirect(for task: URLSessionTask, response: HTTPURLResponse, request: URLRequest) -> URLRequest?? { nil }
    func handleMetrics(_ task: URLSessionTask, _ metrics: URLSessionTaskMetrics) {}
    func urlSession(
        _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if useEngineTLS { EngineTLS.resolve(challenge, completionHandler: completionHandler) }
        else { completionHandler(.performDefaultHandling, nil) }
    }
    override func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        trace?.redirect(task: task, response: response, request: request)
        if let custom = customRedirect(for: task, response: response, request: request) { completionHandler(custom) }
        else if let extraHeaders {
            completionHandler(redirectPreservingHeaders(task: task, response: response, newRequest: request, extraHeaders: extraHeaders))
        } else {
            super.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: request, completionHandler: completionHandler)
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        trace?.metrics(task: task, metrics: metrics); handleMetrics(task, metrics)
    }
}

/// Reusable single-request `URLSessionDataDelegate` for bounded, clamped, and header-only fetches.
final class BoundedHTTPFetch: EngineHTTPDelegate, URLSessionDataDelegate, @unchecked Sendable {
    enum LimitPolicy: Sendable { case reject(Int), clamp(Int, cancelOnOvershoot: Bool), headerOnly, unbounded }
    enum ResponseAction: Sendable {
        case allow(reserve: Int = 0, limit: Int? = nil, cancelAtLimit: Bool = false)
        case cancel(markRefused: Bool = false)
    }
    struct Result: @unchecked Sendable {
        let data: Data, response: URLResponse?, error: Error?
        let truncated: Bool, exceeded: Bool, refused: Bool
        var httpResponse: HTTPURLResponse? { response as? HTTPURLResponse }
    }
    private let limitPolicy: LimitPolicy, forceCopyChunks: Bool
    private let onResponse: ((URLSessionDataTask, URLResponse) -> ResponseAction)?
    private let stopAtPrefix: ((Data) -> Bool)?
    private let onMetrics: ((URLSessionTask, URLSessionTaskMetrics) -> Void)?
    private var buffer = Data(), response: URLResponse?, activeClampLimit: Int?, cancelAtClampLimit = false
    private var truncated = false, exceeded = false, refused = false, cancelledInResponse = false
    private let handoff = NSLock()
    private var onComplete: (@Sendable (Result) -> Void)?, landed: Result?
    init(
        limitPolicy: LimitPolicy, role: SourceNetworkDiagnostics.Role? = nil,
        diagnosticContext: SourceNetworkDiagnostics.Context? = nil, extraHeaders: [String: String]? = nil,
        forceCopyChunks: Bool = false, useEngineTLS: Bool = true, mergesIsolatedCookieJar: Bool = false,
        onResponse: ((URLSessionDataTask, URLResponse) -> ResponseAction)? = nil,
        stopAtPrefix: ((Data) -> Bool)? = nil,
        onMetrics: ((URLSessionTask, URLSessionTaskMetrics) -> Void)? = nil
    ) {
        self.limitPolicy = limitPolicy; self.forceCopyChunks = forceCopyChunks
        self.stopAtPrefix = stopAtPrefix
        self.onResponse = onResponse; self.onMetrics = onMetrics
        super.init(role: role, diagnosticContext: diagnosticContext, extraHeaders: extraHeaders,
                   useEngineTLS: useEngineTLS, mergesIsolatedCookieJar: mergesIsolatedCookieJar)
    }
    override func handleMetrics(_ task: URLSessionTask, _ metrics: URLSessionTaskMetrics) { onMetrics?(task, metrics) }
    func installCompletion(_ handler: @escaping @Sendable (Result) -> Void) {
        let ready: Result? = handoff.withLock {
            if let landed { self.landed = nil; return landed }
            onComplete = handler; return nil
        }
        if let ready { handler(ready) }
    }
    private func deliver(_ result: Result) {
        let handler: (@Sendable (Result) -> Void)? = handoff.withLock {
            guard let cb = onComplete else { landed = result; return nil }
            onComplete = nil; return cb
        }
        handler?(result)
    }
    func attach(request: URLRequest, session: URLSession, onComplete: @escaping @Sendable (Result) -> Void) -> URLSessionDataTask {
        let task = session.dataTask(with: request)
        task.delegate = self; installCompletion(onComplete); return task
    }
    @discardableResult
    func start(request: URLRequest, session: URLSession, onComplete: @escaping @Sendable (Result) -> Void) -> URLSessionDataTask {
        let task = attach(request: request, session: session, onComplete: onComplete)
        task.resume(); return task
    }
    func run(request: URLRequest, session: URLSession) async -> Result {
        defer { withExtendedLifetime(self) {} }
        let task = session.dataTask(with: request)
        task.delegate = self
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in installCompletion { cont.resume(returning: $0) }; task.resume() }
        } onCancel: { task.cancel() }
    }
    func runBlocking(
        request: URLRequest, session: URLSession, timeout: TimeInterval? = nil,
        shouldAbort: (() -> Bool)? = nil, onResult: (@Sendable (Result) -> Void)? = nil,
        onCancelDrain: ((DispatchSemaphore) -> Void)? = nil
    ) -> Result? {
        final class Box: @unchecked Sendable { var result: Result? }
        let sem = DispatchSemaphore(value: 0), box = Box()
        let task = start(request: request, session: session) { r in box.result = r; onResult?(r); sem.signal() }
        if let timeout {
            let ok = shouldAbort.map { AVIOReader.awaitSignal(sem, budget: timeout, shouldAbort: $0) == .signaled }
                ?? (sem.wait(timeout: .now() + timeout) == .success)
            if !ok { task.cancel(); onCancelDrain?(sem); return nil }
        } else {
            sem.wait()
        }
        return box.result
    }
    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        self.response = response; trace?.response(task: dataTask, response: response)
        switch onResponse?(dataTask, response) ?? .allow() {
        case .cancel(let markRefused):
            cancelledInResponse = true; refused = markRefused; completionHandler(.cancel)
        case .allow(let requestedReserve, let overrideLimit, let cancelAtLimit):
            switch limitPolicy {
            case .headerOnly: cancelledInResponse = true; completionHandler(.cancel); return
            case .reject(let limit):
                let declared = response.expectedContentLength
                guard declared <= Int64(limit) else { exceeded = true; completionHandler(.cancel); return }
                let reserve = requestedReserve > 0 ? requestedReserve : (declared > 0 ? Int(min(declared, 8 * 1024 * 1024)) : 0)
                if reserve > 0 { buffer.reserveCapacity(reserve) }
            case .clamp(let limit, _):
                activeClampLimit = overrideLimit.map { min($0, limit) } ?? limit; cancelAtClampLimit = cancelAtLimit
                if requestedReserve > 0 { buffer.reserveCapacity(requestedReserve) }
            case .unbounded:
                if requestedReserve > 0 { buffer.reserveCapacity(requestedReserve) }
            }
            completionHandler(.allow)
        }
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !truncated, !exceeded, !refused, !cancelledInResponse else { return }
        switch limitPolicy {
        case .headerOnly: return
        case .reject(let limit):
            guard buffer.count + data.count <= limit else { exceeded = true; buffer = Data(); dataTask.cancel(); return }
            appendChunk(data, count: data.count)
        case .clamp(let limit, let cancelOnOvershoot):
            let eff = activeClampLimit ?? limit, room = eff - buffer.count, overshoot = data.count > room
            let take = overshoot ? max(0, room) : data.count
            if take > 0 { appendChunk(data, count: take) }
            if stopAtPrefix?(buffer) == true || (overshoot && cancelOnOvershoot) || (cancelAtClampLimit && buffer.count >= eff) {
                truncated = true; dataTask.cancel()
            }
        case .unbounded: appendChunk(data, count: data.count)
        }
    }
    private func appendChunk(_ data: Data, count: Int) {
        guard count > 0 else { return }
        if forceCopyChunks {
            // Force-copy so source dispatch_data releases on return instead of lingering via CoW.
            let base = buffer.count; buffer.count = base + count
            buffer.withUnsafeMutableBytes { dst in
                data.withUnsafeBytes { src in
                    if let d = dst.baseAddress, let s = src.baseAddress { (d + base).copyMemory(from: s, byteCount: count) }
                }
            }
        } else {
            buffer.append(count == data.count ? data : data.prefix(count))
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        trace?.completed(task: task, error: (exceeded || refused) ? nil : error,
                         phase: exceeded ? .bodyLimitExceeded : .completed)
        deliver(Result(data: buffer, response: response, error: error, truncated: truncated, exceeded: exceeded, refused: refused))
    }
}

/// Reusable streaming `URLSessionDataDelegate` (`PersistentTransfer`) for chunk-by-chunk transfers
/// (`AVIOReader`, `ProgressiveRangeStream`, and Wave 2 `HLSOriginRelay`).
final class StreamingHTTPTransfer: EngineHTTPDelegate, URLSessionDataDelegate, PersistentTransfer, @unchecked Sendable {
    private let stateLock = NSLock()
    private var ticket: OriginRequestBudget.Ticket?, task: URLSessionDataTask?
    private var onRedirect: ((URLSessionTask, HTTPURLResponse, URLRequest) -> URLRequest?)?
    private var onResponse: ((URLSessionDataTask, URLResponse) -> URLSession.ResponseDisposition)?
    private var onData: ((URLSessionDataTask, Data) -> Void)?
    private var onComplete: ((URLSessionTask, Error?) -> Void)?
    private var onMetrics: ((URLSessionTask, URLSessionTaskMetrics) -> Void)?
    var isDemandDriven: Bool { false }
    init(
        role: SourceNetworkDiagnostics.Role? = nil, diagnosticContext: SourceNetworkDiagnostics.Context? = nil,
        extraHeaders: [String: String]? = nil, ticket: OriginRequestBudget.Ticket? = nil,
        useEngineTLS: Bool = true, mergesIsolatedCookieJar: Bool = false,
        onRedirect: ((URLSessionTask, HTTPURLResponse, URLRequest) -> URLRequest?)? = nil,
        onResponse: ((URLSessionDataTask, URLResponse) -> URLSession.ResponseDisposition)? = nil,
        onData: ((URLSessionDataTask, Data) -> Void)? = nil,
        onComplete: ((URLSessionTask, Error?) -> Void)? = nil,
        onMetrics: ((URLSessionTask, URLSessionTaskMetrics) -> Void)? = nil
    ) {
        self.ticket = ticket; self.onRedirect = onRedirect; self.onResponse = onResponse
        self.onData = onData; self.onComplete = onComplete; self.onMetrics = onMetrics
        super.init(role: role, diagnosticContext: diagnosticContext, extraHeaders: extraHeaders,
                   useEngineTLS: useEngineTLS, mergesIsolatedCookieJar: mergesIsolatedCookieJar)
    }
    deinit { releaseOriginTicket() }
    @discardableResult
    func attach(to task: URLSessionDataTask) -> URLSessionDataTask {
        stateLock.withLock { self.task = task }; task.delegate = self; return task
    }
    func startTransfer() { stateLock.withLock { task }?.resume() }
    func cancelTransfer() { stateLock.withLock { task }?.cancel() }
    func releaseOriginTicket() {
        let held: OriginRequestBudget.Ticket? = stateLock.withLock { defer { ticket = nil }; return ticket }
        OriginRequestBudget.shared.release(held)
    }
    override func customRedirect(for task: URLSessionTask, response: HTTPURLResponse, request: URLRequest) -> URLRequest?? {
        stateLock.withLock({ onRedirect }).map { $0(task, response, request) }
    }
    override func handleMetrics(_ task: URLSessionTask, _ metrics: URLSessionTaskMetrics) { stateLock.withLock { onMetrics }?(task, metrics) }
    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        trace?.response(task: dataTask, response: response)
        completionHandler(stateLock.withLock { onResponse }?(dataTask, response) ?? .allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) { stateLock.withLock { onData }?(dataTask, data) }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        trace?.completed(task: task, error: error); releaseOriginTicket()
        let cb: ((URLSessionTask, Error?) -> Void)? = stateLock.withLock {
            let fn = onComplete; onComplete = nil; onResponse = nil; onData = nil; onRedirect = nil; self.task = nil; return fn
        }
        cb?(task, error)
    }
}
