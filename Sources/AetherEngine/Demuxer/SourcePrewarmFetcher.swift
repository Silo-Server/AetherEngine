import Foundation

/// #551: what a prewarm retained, or why it declined.
public struct SourcePrewarmReport: Sendable, Equatable {
    /// Bytes retained for this source; zero when declined.
    public let retainedBytes: Int
    /// Total source size once reported by the origin.
    public let contentLength: Int64?
    /// Reason prewarm was declined, or nil when retained.
    public let declined: String?
    /// True when opening this URL can serve from the retained prewarm.
    public var isWarm: Bool { retainedBytes > 0 }
}

/// #551: speculatively fetches the opening head range (and trailing object if predicted) without
/// queueing for an origin budget slot.
enum SourcePrewarmFetcher {
    /// Explicit tail range size (avoids suffix ranges that some origins ignore, #281).
    static let tailBytes = 64 * 1024, defaultByteBudget = 8 * 1024 * 1024
    private static let session = EngineNetwork.SharedSession {
        URLSession(configuration: AVIOReader.makeSessionConfig(), delegate: EngineTLS.sessionDelegate,
                   delegateQueue: AVIOReader.makePlaybackDelegateQueue())
    }
    private static let queue = WarmQueue()
    static func warm(
        url: URL, extraHeaders: [String: String], byteBudget: Int, into store: SourcePrewarmStore = .shared
    ) async -> SourcePrewarmReport {
        let budget = max(0, byteBudget)
        guard budget > 0 else { return decline(url, "byte budget is zero") }
        guard !OriginRequestBudget.shared.requiresSerialRequests(url) else {
            return decline(url, "this origin is down to one request at a time (#377)")
        }
        await queue.acquire()
        defer { Task { await queue.release() } }
        let lease = Self.session.lease()
        defer { withExtendedLifetime(lease) {} }
        let head: RangeFetch.Result
        do {
            head = try await RangeFetch.run(url: url, extraHeaders: extraHeaders, requestedStart: 0,
                                            requestedLength: budget, label: "prewarm head", session: lease.session)
        } catch let error as PrewarmDecline { return decline(url, error.reason) }
        catch { return decline(url, "cancelled") }
        guard head.range.start == 0 else { return decline(url, "the origin answered from \(head.range.start) instead of byte zero") }
        if Task.isCancelled { return decline(url, "cancelled") }
        let tailURL = head.respondedURL ?? url
        let tailHeaders = RedirectHeaderPolicy.headersToReplay(extraHeaders: extraHeaders, originalURL: url, redirectURL: tailURL)
        var tail: ResidentSpan?
        switch SourcePrewarmPlan.trailing(head: head.body, total: head.total) {
        case .suffix where head.total > Int64(head.body.count) + Int64(tailBytes):
            tail = await fetchTail(url: tailURL, extraHeaders: tailHeaders, source: url,
                                   start: head.total - Int64(tailBytes), length: tailBytes, session: lease.session)
        case .range(let start) where Int(clamping: head.total - start) > 0:
            tail = await fetchTail(url: tailURL, extraHeaders: tailHeaders, source: url,
                                   start: start, length: Int(clamping: head.total - start), session: lease.session)
        default: break
        }
        if Task.isCancelled { return decline(url, "cancelled") }
        let warmed = PrewarmedSource(head: ResidentSpan(start: 0, data: head.body), tail: tail, contentLength: head.total,
                                     requestHeaders: extraHeaders, resolvedURL: head.respondedURL, contentType: head.contentType)
        guard store.store(warmed, for: url) else { return decline(url, "\(warmed.byteCount) bytes exceed the prewarm store's cap") }
        EngineLog.emitLazy("[SourcePrewarm] warmed \(url.lastPathComponent): head=\(head.body.count)B tail=\(tail?.data.count ?? 0)B at \(tail.map { String($0.start) } ?? "-") of \(head.total)B\(warmed.resolvedURL.map { ", resolved to host=\($0.host ?? "?")" } ?? "") (#551)", category: .demux)
        return SourcePrewarmReport(retainedBytes: warmed.byteCount, contentLength: head.total, declined: nil)
    }
    private static func fetchTail(
        url: URL, extraHeaders: [String: String], source: URL, start: Int64, length: Int, session: URLSession
    ) async -> ResidentSpan? {
        if let f = try? await RangeFetch.run(url: url, extraHeaders: extraHeaders, requestedStart: start,
                                             requestedLength: length, label: "prewarm tail", session: session),
           f.range.start == start { return ResidentSpan(start: start, data: f.body) }
        EngineLog.emitLazy("[SourcePrewarm] trailing object not retained for \(source.lastPathComponent); the head alone is warm", category: .demux)
        return nil
    }
    private static func decline(_ url: URL, _ reason: String) -> SourcePrewarmReport {
        EngineLog.emitLazy("[SourcePrewarm] \(url.lastPathComponent) not warmed: \(reason) (#551)", category: .demux)
        return SourcePrewarmReport(retainedBytes: 0, contentLength: nil, declined: reason)
    }
}

struct PrewarmDecline: Error { let reason: String }

/// Ranged GET that validates 206 + `Content-Range` at the header and clamps via `BoundedHTTPFetch`.
enum RangeFetch {
    struct Result {
        let body: Data, range: (start: Int64, end: Int64), total: Int64, respondedURL: URL?
        var contentType: String? = nil
    }
    private final class HeaderState: @unchecked Sendable {
        var contentRange: (start: Int64, end: Int64, total: Int64)?
        var rejection: String?, respondedURL: URL?, contentType: String?
    }
    static func run(
        url: URL, extraHeaders: [String: String], requestedStart: Int64,
        requestedLength: Int, label: String, session: URLSession
    ) async throws -> Result {
        guard let ticket = OriginRequestBudget.shared.tryAcquire(for: url, label: label) else {
            throw PrewarmDecline(reason: "no origin request slot free (#377)")
        }
        defer { OriginRequestBudget.shared.release(ticket) }
        var request = URLRequest(engineURL: url)
        request.setValue("bytes=\(requestedStart)-\(requestedStart + Int64(requestedLength) - 1)", forHTTPHeaderField: "Range")
        for (k, v) in extraHeaders { request.setValue(v, forHTTPHeaderField: k) }
        let state = HeaderState()
        let fetch = BoundedHTTPFetch(
            limitPolicy: .clamp(requestedLength, cancelOnOvershoot: false), extraHeaders: extraHeaders,
            onResponse: { dataTask, response in
                guard let http = response as? HTTPURLResponse else { state.rejection = "no HTTP response"; return .cancel() }
                guard http.statusCode == 206 else {
                    state.rejection = http.statusCode == 200
                        ? "status=200: this origin ignores Range and would have sent the whole source" : "status=\(http.statusCode)"
                    if [429, 503, 509].contains(http.statusCode) {
                        OriginRequestBudget.shared.noteRefusal(for: http.url ?? dataTask.originalRequest?.url ?? url, status: http.statusCode)
                    }
                    return .cancel()
                }
                guard let value = http.value(forHTTPHeaderField: "Content-Range"),
                      let parsed = ContentRange(value), let total = parsed.total else {
                    state.rejection = "Content-Range: \(http.value(forHTTPHeaderField: "Content-Range") ?? "absent")"; return .cancel()
                }
                let servedLength = parsed.end - parsed.start + 1
                guard parsed.start == requestedStart, servedLength <= Int64(requestedLength) else {
                    state.rejection = "Content-Range: \(value) is not the bytes=\(requestedStart)-\(requestedStart + Int64(requestedLength) - 1) that was asked for"
                    return .cancel()
                }
                state.contentRange = (parsed.start, parsed.end, total)
                state.respondedURL = http.url; state.contentType = http.value(forHTTPHeaderField: "Content-Type")
                return .allow(limit: Int(servedLength))
            })
        let outcome = await fetch.run(request: request, session: session)
        if let rejection = state.rejection { throw PrewarmDecline(reason: rejection) }
        if let error = outcome.error { throw PrewarmDecline(reason: "transport: \(error.localizedDescription)") }
        guard let range = state.contentRange else { throw PrewarmDecline(reason: "no usable response header") }
        let expected = Int(range.end - range.start + 1)
        guard outcome.data.count == expected else { throw PrewarmDecline(reason: "short body: \(outcome.data.count)B of \(expected)B") }
        return Result(body: outcome.data, range: (range.start, range.end), total: range.total,
                      respondedURL: state.respondedURL, contentType: state.contentType)
    }
}

/// Serialises prewarms asynchronously without blocking caller threads (#551).
actor WarmQueue {
    private var busy = false, waiting: [CheckedContinuation<Void, Never>] = []
    func acquire() async { guard busy else { busy = true; return }; await withCheckedContinuation { waiting.append($0) } }
    func release() { guard !waiting.isEmpty else { busy = false; return }; waiting.removeFirst().resume() }
}
