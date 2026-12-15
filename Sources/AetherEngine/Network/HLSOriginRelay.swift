import CryptoKit
import Foundation
import os

/// AE#495: relays a remote origin through `HLSLocalServer` so the engine's `URLSession` owns TLS
/// trust, proxy routing, and refreshable authorization while rewriting playlists back to localhost.
final class HLSOriginRelay: @unchecked Sendable {
    static let route = "/aether-origin-relay", maximumHeldPlaylistBytes = 16 * 1024 * 1024
    static let maximumHeldBodyBytes = 64 * 1024 * 1024, maximumPendingBytes = 32 * 1024 * 1024
    private static let referenceQueryKey = "ref", refusalStatuses: Set<Int> = [429, 503, 509], slotWaitSeconds: TimeInterval = 2.5
    private static let transportHeaders: Set<String> = ["range", "host", "content-length", "transfer-encoding", "connection", "trailer", "te", "upgrade"]
    struct Response { let status: Int; let body: Data; let contentType: String; let contentRange: String? }
    struct Sink {
        let head: @Sendable (_ status: Int, _ contentType: String, _ contentRange: String?, _ contentLength: Int) -> Bool
        let body: @Sendable (Data) -> Bool
        var connected: @Sendable () -> Bool = { true }
    }
    enum Outcome { case answer(Response), streamed(ok: Bool) }
    private struct Fetched { let url: URL, status: Int, body: Data, contentType: String?, contentRange: String? }
    private enum Upstream { case streamed(ok: Bool), truncated, held(Fetched), failed }
    private enum Transfer { case complete(Upstream), redirect(URL), challenge(HTTPURLResponse, [String: String]) }
    private let sealingKey = SymmetricKey(size: .bits256), nonceKey = SymmetricKey(size: .bits256)
    private let stateLock = NSLock(), session: URLSession, authorization: HTTPRequestAuthorization?
    private let authorizationTimeout: TimeInterval, rawResources: Bool, onRequestFailure: (@Sendable () -> Void)?
    private let deadline: Date?, heldBodyLimit: Int, pendingLimit: Int, transferMeter = RelayTransferMeter()
    let timelineOrigin: Double?
    private var allowedOrigins = Set<String>(), credentials = CredentialScope(headers: [:], anchors: [])
    private var _upstreamTrustRefusalCode: Int?, stopped = false, reportedRequestFailure = false
    private var deadlineWorkItem: DispatchWorkItem?, authorizationWaits: [UUID: HTTPAuthorizationWait] = [:]
    private var pumps: [UUID: UpstreamPump] = [:], _cappedFetchCount = 0
    var upstreamTrustRefusalCode: Int? { stateLock.withLock { _upstreamTrustRefusalCode } }
    var mediaTransferTotals: RelayTransferMeter.Totals { transferMeter.totals }
    var cappedFetchCount: Int { stateLock.withLock { _cappedFetchCount } }
    var credentialAnchors: [URL] { stateLock.withLock { credentials.anchors } }
    func upstreamHeaders(for target: URL) -> [String: String] { stateLock.withLock { credentials.headers(for: target) } }
    /// Two-generation bounded seal cache (audit NET-1) avoiding repeated HMAC/AES-GCM on DVR refresh.
    private struct SealCache: Sendable { var current: [String: String] = [:], previous: [String: String] = [:]; static let maxGenSize = 2048 }
    private let sealCache = OSAllocatedUnfairLock(initialState: SealCache())
    init(
        authorization: HTTPRequestAuthorization? = nil, authorizationTimeout: TimeInterval = 10,
        resourceTimeout: TimeInterval? = 120, idleTimeout: TimeInterval? = nil, deadline: Date? = nil,
        rawResources: Bool = false, onRequestFailure: (@Sendable () -> Void)? = nil,
        maximumHeldBodyBytes: Int = HLSOriginRelay.maximumHeldBodyBytes,
        maximumPendingBytes: Int = HLSOriginRelay.maximumPendingBytes, timelineOrigin: Double? = nil
    ) {
        self.rawResources = rawResources; self.onRequestFailure = onRequestFailure
        self.authorization = authorization; self.authorizationTimeout = authorizationTimeout
        self.deadline = deadline; self.timelineOrigin = timelineOrigin
        heldBodyLimit = maximumHeldBodyBytes; pendingLimit = maximumPendingBytes
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData; config.urlCache = nil
        if authorization != nil { config.httpShouldSetCookies = false; config.httpCookieStorage = nil; config.urlCredentialStorage = nil }
        config.timeoutIntervalForRequest = idleTimeout ?? min(30, (resourceTimeout ?? 60) / 2)
        if let resourceTimeout { config.timeoutIntervalForResource = resourceTimeout }
        session = URLSession(configuration: EngineNetwork.configure(config), delegate: EngineTLS.sessionDelegate, delegateQueue: nil)
        if let deadline {
            let expiry = DispatchWorkItem { [weak self] in self?.stop() }
            deadlineWorkItem = expiry
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + max(0, deadline.timeIntervalSinceNow), execute: expiry)
        }
    }
    func stop() {
        let (expiry, waits, active): (DispatchWorkItem?, [HTTPAuthorizationWait], [UpstreamPump]) = stateLock.withLock {
            stopped = true; let exp = deadlineWorkItem; deadlineWorkItem = nil
            return (exp, Array(authorizationWaits.values), Array(pumps.values))
        }
        expiry?.cancel(); waits.forEach { $0.cancel() }; active.forEach { $0.abandon() }
        session.invalidateAndCancel()
    }
    private func reportRequestFailure() {
        if stateLock.withLock({ guard !reportedRequestFailure else { return false }; reportedRequestFailure = true; return true }) {
            onRequestFailure?()
        }
    }

    // MARK: - Cached System Trust Probe
    private struct TrustProbeEntry: Sendable { let refused: Bool, expiresAt: Double }
    private struct TrustProbeCache: Sendable { var tlsGen: UInt64 = 0, proxyGen: UInt64 = 0, entries: [String: TrustProbeEntry] = [:] }
    private static let trustProbeCache = OSAllocatedUnfairLock(initialState: TrustProbeCache())
    private static let trustProbeTTLSeconds: Double = 300, trustProbeSeconds: TimeInterval = 4
    /// Probes whether system TLS trust alone refuses `origin`, cached per `scheme://host:port` and
    /// invalidated whenever `EngineTLS.serverTrustEvaluator` or `EngineNetwork.proxyConfigurations` changes.
    static func systemTrustRefuses(_ origin: URL, headers: [String: String] = [:]) async -> Bool {
        let cacheKey = originKey(for: origin), tlsGen = EngineTLS.evaluatorGeneration, proxyGen = EngineNetwork.generation
        let now = Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
        if let cacheKey, let cached: Bool = trustProbeCache.withLockUnchecked({ c in
            if c.tlsGen != tlsGen || c.proxyGen != proxyGen {
                c.entries.removeAll(keepingCapacity: true); c.tlsGen = tlsGen; c.proxyGen = proxyGen; return nil
            }
            guard let e = c.entries[cacheKey], e.expiresAt > now else { return nil }; return e.refused
        }) { return cached }
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData; config.urlCache = nil
        config.timeoutIntervalForRequest = trustProbeSeconds; config.timeoutIntervalForResource = trustProbeSeconds
        let probeSession = URLSession(configuration: EngineNetwork.configure(config), delegate: EngineTLS.redirectDelegate, delegateQueue: nil)
        defer { probeSession.invalidateAndCancel() }
        var request = URLRequest(engineURL: origin)
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        let result = await BoundedHTTPFetch(
            limitPolicy: .clamp(1, cancelOnOvershoot: true), useEngineTLS: false,
            onResponse: { _, _ in .allow(cancelAtLimit: true) }
        ).run(request: request, session: probeSession)
        let refused: Bool, cacheable: Bool
        if result.error == nil || result.truncated {
            (refused, cacheable) = (false, true)
        } else if let code = TransportSecurityFailure.code(in: result.error) {
            EngineLog.emit("[HLSOriginRelay] \(origin.host ?? "origin") is not trusted by the system (NSURLError \(code)); the relay makes the handshake so the evaluator is asked", category: .hlsServer)
            (refused, cacheable) = (true, true)
        } else {
            (refused, cacheable) = (false, false)
        }
        if cacheable, let cacheKey {
            let expiry = Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000 + trustProbeTTLSeconds
            trustProbeCache.withLockUnchecked { c in
                guard EngineTLS.evaluatorGeneration == tlsGen, EngineNetwork.generation == proxyGen,
                      c.tlsGen == tlsGen, c.proxyGen == proxyGen else { return }
                if c.entries.count >= 64 { c.entries.removeAll(keepingCapacity: true) }
                c.entries[cacheKey] = TrustProbeEntry(refused: refused, expiresAt: expiry)
            }
        }
        return refused
    }

    // MARK: - Admission & Addressing
    @discardableResult
    func allow(_ origin: URL) -> String? {
        guard let key = Self.originKey(for: origin) else { return nil }
        stateLock.withLock { _ = allowedOrigins.insert(key) }; return key
    }
    @discardableResult
    func grantCredentials(to origin: URL, httpHeaders: [String: String] = [:]) -> String? {
        guard let key = Self.originKey(for: origin) else { return nil }
        stateLock.withLock {
            allowedOrigins.insert(key)
            let anchors = credentials.anchors.contains(origin) ? credentials.anchors : credentials.anchors + [origin]
            credentials = CredentialScope(headers: httpHeaders.isEmpty ? credentials.headers : httpHeaders, anchors: anchors)
        }
        return key
    }
    static func originKey(for url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased() else { return nil }
        return url.port.map { "\(scheme)://\(host):\($0)" } ?? "\(scheme)://\(host)"
    }
    func localURL(for origin: URL, host: String = "127.0.0.1", port: UInt16, token: String) -> URL? {
        seal(origin.absoluteString).flatMap { URL(string: "http://\(host):\(port)/\(token)\(Self.route)?\(Self.referenceQueryKey)=\($0)") }
    }
    func originURL(fromQuery query: String) -> URL? {
        var origin: URL?, carried: [Substring] = []
        for field in query.split(separator: "&") {
            let pair = field.split(separator: "=", maxSplits: 1)
            guard pair.count == 2, pair[0] == Self.referenceQueryKey else { carried.append(field); continue }
            guard let opened = open(String(pair[1])) else { return nil }; origin = opened
        }
        guard let origin else { return nil }
        guard !carried.isEmpty, var comps = URLComponents(url: origin, resolvingAgainstBaseURL: false) else { return origin }
        var fields = (comps.percentEncodedQuery.flatMap { $0.isEmpty ? nil : [$0] }) ?? []
        fields.append(contentsOf: carried.map(String.init))
        comps.percentEncodedQuery = fields.joined(separator: "&")
        return comps.url ?? origin
    }
    private func seal(_ originString: String) -> String? {
        if let hit: String = sealCache.withLockUnchecked({ c in
            if let v = c.current[originString] { return v }
            if let v = c.previous[originString] {
                if c.current.count >= SealCache.maxGenSize { c.previous = c.current; c.current.removeAll(keepingCapacity: true) }
                c.current[originString] = v; return v
            }
            return nil
        }) { return hit }
        let plaintext = Data(originString.utf8)
        let derived = HMAC<SHA256>.authenticationCode(for: plaintext, using: nonceKey)
        guard let nonce = try? AES.GCM.Nonce(data: Data(derived).prefix(12)),
              let combined = (try? AES.GCM.seal(plaintext, using: sealingKey, nonce: nonce))?.combined else { return nil }
        var bytes = Array(combined.base64EncodedData())
        while bytes.last == UInt8(ascii: "=") { bytes.removeLast() }
        for i in bytes.indices {
            if bytes[i] == UInt8(ascii: "+") { bytes[i] = UInt8(ascii: "-") }
            else if bytes[i] == UInt8(ascii: "/") { bytes[i] = UInt8(ascii: "_") }
        }
        let encoded = String(decoding: bytes, as: UTF8.self)
        sealCache.withLockUnchecked { c in
            if c.current.count >= SealCache.maxGenSize { c.previous = c.current; c.current.removeAll(keepingCapacity: true) }
            c.current[originString] = encoded
        }
        return encoded
    }
    private func open(_ reference: String) -> URL? {
        var b64 = reference.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        b64 += String(repeating: "=", count: (4 - b64.count % 4) % 4)
        guard let combined = Data(base64Encoded: b64), let box = try? AES.GCM.SealedBox(combined: combined),
              let plaintext = try? AES.GCM.open(box, using: sealingKey),
              let string = String(data: plaintext, encoding: .utf8), !string.isEmpty else { return nil }
        return URL(string: string)
    }
    static func rewriteAuthority(host header: String?) -> String {
        guard let header, !header.isEmpty else { return "127.0.0.1" }
        if header.hasPrefix("[") { return header.firstIndex(of: "]").map { String(header[...$0]) } ?? "127.0.0.1" }
        let addr = header.split(separator: ":", maxSplits: 1).first.map(String.init) ?? header
        return addr.isEmpty ? "127.0.0.1" : addr
    }
    static func looksLikePlaylist(url: URL, contentType: String?) -> Bool {
        if let t = contentType?.lowercased(), t.contains("mpegurl") || t.contains("m3u") { return true }
        let path = url.path.lowercased(); return path.hasSuffix(".m3u8") || path.hasSuffix(".m3u")
    }

    // MARK: - Serving & Upstream
    func respond(query: String, host: String?, range: String?, port: UInt16, token: String, sink: Sink) -> Outcome? {
        guard let origin = originURL(fromQuery: query), let key = Self.originKey(for: origin) else { return nil }
        let (permitted, headers): (Bool, [String: String]) = stateLock.withLock { (allowedOrigins.contains(key), credentials.headers(for: origin)) }
        guard permitted else {
            EngineLog.emit("[HLSOriginRelay] -> 403 origin was never advertised: \(key)", category: .hlsServer)
            return .answer(Response(status: 403, body: Data(), contentType: "text/plain", contentRange: nil))
        }
        switch fetch(origin: origin, headers: headers, range: range, sink: sink) {
        case .failed: return .answer(Response(status: 502, body: Data(), contentType: "text/plain", contentRange: nil))
        case .streamed(let ok): return .streamed(ok: ok)
        case .truncated: return .streamed(ok: false)
        case .held(let f):
            guard !rawResources, (200..<300).contains(f.status), Self.looksLikePlaylist(url: f.url, contentType: f.contentType) else {
                return .answer(Response(status: f.status, body: f.body, contentType: f.contentType ?? "application/octet-stream", contentRange: f.contentRange))
            }
            var rewritten = rewritePlaylist(String(decoding: f.body, as: UTF8.self), relativeTo: f.url,
                                            authority: Self.rewriteAuthority(host: host), port: port, token: token)
            if let timelineOrigin {
                do { rewritten = try RemoteHLSTimelineGap.prefixed(rewritten, origin: timelineOrigin) }
                catch { return .answer(Response(status: 502, body: Data(), contentType: "text/plain", contentRange: nil)) }
            }
            return .answer(Response(status: 200, body: Data(rewritten.utf8), contentType: "application/vnd.apple.mpegurl", contentRange: nil))
        }
    }
    private func fetch(origin: URL, headers: [String: String], range: String?, sink: Sink,
                       forceHold: Bool = false, maximumBytes: Int? = nil) -> Upstream {
        var url = origin, staticHeaders = headers, retryHeaders: [String: String]?
        var challenged = false, redirects = 0, reachedTLS = Self.isTLS(origin)
        func downgradeSafe(_ h: [String: String], to dest: URL) -> [String: String] {
            reachedTLS && !Self.isTLS(dest) ? RedirectHeaderPolicy.withoutCredentials(h) : h
        }
        while true {
            let resolved: [String: String]
            do { resolved = retryHeaders ?? downgradeSafe(try authorize(url, rejectedHeaders: nil, fallback: staticHeaders), to: url) }
            catch { reportRequestFailure(); return .failed }
            retryHeaders = nil
            var request = URLRequest(engineURL: url)
            for (k, v) in resolved where authorization == nil || !Self.transportHeaders.contains(k.lowercased()) {
                request.setValue(v, forHTTPHeaderField: k)
            }
            if let range { request.setValue(range, forHTTPHeaderField: "Range") }
            switch transfer(request, sink: sink, forceHold: forceHold, maximumBytes: maximumBytes,
                            interceptChallenge: authorization != nil && !challenged) {
            case .complete(let result):
                switch result {
                case .failed, .truncated: reportRequestFailure()
                case .held(let r) where !(200..<300).contains(r.status) && (r.status != 416 || range?.hasPrefix("bytes=-") != true):
                    reportRequestFailure()
                default: break
                }
                return result
            case .redirect(let location):
                let dest = RedirectHeaderPolicy.upgradedDowngrade(location, from: url) ?? location
                redirects += 1
                guard redirects <= 10, Self.originKey(for: dest) != nil else { reportRequestFailure(); return .failed }
                OriginRequestBudget.shared.noteRedirect(from: url, to: dest)
                staticHeaders = RedirectHeaderPolicy.headersToReplay(extraHeaders: staticHeaders, originalURL: url, redirectURL: dest)
                url = dest; reachedTLS = reachedTLS || Self.isTLS(dest)
            case .challenge(let response, let sent):
                challenged = true
                let respondingURL = response.url ?? url
                let fresh = (try? authorize(respondingURL, rejectedHeaders: sent, fallback: [:])).map { downgradeSafe($0, to: respondingURL) }
                guard let fresh, Self.authorizationValue(fresh) != Self.authorizationValue(sent) else {
                    reportRequestFailure()
                    return .held(Fetched(url: respondingURL, status: 401, body: Data(), contentType: nil, contentRange: nil))
                }
                url = respondingURL; retryHeaders = fresh
            }
        }
    }
    private static func isTLS(_ url: URL) -> Bool { url.scheme?.lowercased() == "https" }
    private static func authorizationValue(_ h: [String: String]) -> String? {
        h.first { $0.key.caseInsensitiveCompare("Authorization") == .orderedSame }?.value
    }
    private func remainingBudget(upTo maxVal: TimeInterval) -> TimeInterval { deadline.map { max(0, min(maxVal, $0.timeIntervalSinceNow)) } ?? maxVal }
    private func authorize(_ url: URL, rejectedHeaders: [String: String]?, fallback: [String: String]) throws -> [String: String] {
        let timeout = remainingBudget(upTo: authorizationTimeout); guard timeout > 0 else { throw URLError(.timedOut) }
        let id = UUID()
        let wait: HTTPAuthorizationWait? = try stateLock.withLock {
            guard !stopped else { throw CancellationError() }
            guard authorization != nil else { return nil }
            let w = HTTPAuthorizationWait(); authorizationWaits[id] = w; return w
        }
        guard let wait, let authorization else { return fallback }
        defer { stateLock.withLock { _ = authorizationWaits.removeValue(forKey: id) } }
        return try wait.resolve(authorization, url: url, rejectedHeaders: rejectedHeaders, timeout: timeout)
    }
    func fetchPlaylist(_ url: URL, headers: [String: String], maximumBytes: Int? = nil) async throws -> (String, URL) {
        let f = try await fetchWhole(url, headers: headers, maximumBytes: maximumBytes)
        guard let body = String(data: f.body, encoding: .utf8) else { throw URLError(.cannotDecodeContentData) }
        return (body, f.url)
    }
    func fetchData(_ url: URL, maximumBytes: Int) async throws -> Data {
        guard Self.originKey(for: url) != nil else { throw URLError(.unsupportedURL) }
        guard maximumBytes >= 0 else { throw URLError(.dataLengthExceedsMaximum) }
        let body = try await fetchWhole(url, headers: [:], maximumBytes: maximumBytes).body
        try Task.checkCancellation(); return body
    }
    func fetchHead(_ url: URL, headers: [String: String], maximumBytes: Int) async throws -> Data {
        guard Self.originKey(for: url) != nil else { throw URLError(.unsupportedURL) }
        guard maximumBytes > 0 else { throw URLError(.dataLengthExceedsMaximum) }
        let body = try await fetchWhole(url, headers: headers, maximumBytes: maximumBytes, range: "bytes=0-\(maximumBytes - 1)").body
        try Task.checkCancellation(); return body
    }
    private func fetchWhole(_ url: URL, headers: [String: String], maximumBytes: Int? = nil, range: String? = nil) async throws -> Fetched {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { cont in
                DispatchQueue.global(qos: .userInitiated).async { [self] in
                    let sink = Sink(head: { _, _, _, _ in false }, body: { _ in false })
                    switch fetch(origin: url, headers: headers, range: range, sink: sink, forceHold: true, maximumBytes: maximumBytes) {
                    case .held(let fetched) where (200..<300).contains(fetched.status): cont.resume(returning: fetched)
                    default: cont.resume(throwing: URLError(.badServerResponse))
                    }
                }
            }
        } onCancel: { self.stop() }
    }
    private func transfer(_ request: URLRequest, sink: Sink, forceHold: Bool, maximumBytes: Int?, interceptChallenge: Bool) -> Transfer {
        guard let origin = request.url else { return .complete(.failed) }
        let slotWait = remainingBudget(upTo: Self.slotWaitSeconds); guard slotWait > 0 else { return .complete(.failed) }
        let ticket = OriginRequestBudget.shared.acquire(for: origin, label: "relay", timeout: slotWait)
        defer { OriginRequestBudget.shared.release(ticket) }
        let pump = UpstreamPump(hardCapBytes: pendingLimit, transferMeter: (rawResources || forceHold) ? nil : transferMeter) { [weak self] in
            self?.stateLock.withLock { self?._cappedFetchCount += 1 }
        }
        let id = UUID()
        let task: URLSessionDataTask? = stateLock.withLock {
            guard !stopped, remainingBudget(upTo: 1) > 0 else { return nil }
            let t = session.dataTask(with: request); pump.attach(to: t); pumps[id] = pump; t.resume(); return t
        }
        guard let task else { return .complete(.failed) }
        defer { pump.abandon(); task.cancel(); stateLock.withLock { _ = pumps.removeValue(forKey: id) } }
        guard let http = pump.awaitHead() else { note(failure: pump.awaitFailure(), origin: origin); return .complete(.failed) }
        let responseURL = http.url ?? origin
        if [301, 302, 303, 307, 308].contains(http.statusCode), let loc = http.value(forHTTPHeaderField: "Location"),
           let dest = URL(string: loc, relativeTo: responseURL)?.absoluteURL { return .redirect(dest) }
        if interceptChallenge && http.statusCode == 401 {
            return .challenge(http, task.currentRequest?.allHTTPHeaderFields ?? request.allHTTPHeaderFields ?? [:])
        }
        if Self.refusalStatuses.contains(http.statusCode) {
            OriginRequestBudget.shared.noteRefusal(
                for: responseURL, status: http.statusCode,
                retryAfter: http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init))
        }
        let isSuccess = (200..<300).contains(http.statusCode)
        if (rawResources || maximumBytes != nil) && !isSuccess {
            return .complete(.held(Fetched(url: responseURL, status: http.statusCode, body: Data(), contentType: nil, contentRange: nil)))
        }
        let cType = http.value(forHTTPHeaderField: "Content-Type"), cRange = http.value(forHTTPHeaderField: "Content-Range")
        let declaredLength = http.expectedContentLength, isPlaylist = !rawResources && Self.looksLikePlaylist(url: responseURL, contentType: cType)
        if forceHold || !isSuccess || isPlaylist || (!rawResources && declaredLength < 0) {
            let limit = maximumBytes ?? (isPlaylist ? min(Self.maximumHeldPlaylistBytes, heldBodyLimit) : heldBodyLimit)
            guard let body = pump.awaitWholeBody(limit: limit) else {
                EngineLog.emit("[HLSOriginRelay] \(origin.host ?? "origin") answered \(http.statusCode) with a body over \(limit) bytes; not holding it", category: .hlsServer)
                return isSuccess ? .complete(.failed) : .complete(.held(Fetched(url: responseURL, status: http.statusCode, body: Data(), contentType: cType, contentRange: cRange)))
            }
            if let error = pump.awaitFailure() { note(failure: error, origin: origin); return .complete(.failed) }
            return .complete(.held(Fetched(url: responseURL, status: http.statusCode, body: body, contentType: cType, contentRange: cRange)))
        }
        guard sink.head(http.statusCode, cType ?? "application/octet-stream", cRange, Int(declaredLength)) else { return .complete(.streamed(ok: false)) }
        let written = pump.drain(into: sink.body)
        if let error = pump.awaitFailure() {
            note(failure: error, origin: origin)
            return .complete(written && pump.originEndedTransfer && sink.connected() ? .truncated : .streamed(ok: false))
        }
        return .complete(.streamed(ok: written))
    }
    private func note(failure: Error?, origin: URL) {
        guard let failure else { return }
        if let code = TransportSecurityFailure.code(in: failure) {
            stateLock.withLock { _upstreamTrustRefusalCode = code }
            EngineLog.emit("[HLSOriginRelay] upstream TLS refused for \(origin.host ?? "origin") (NSURLError \(code)): \(TransportSecurityFailure.sentence(for: code))", category: .hlsServer)
        } else {
            EngineLog.emit("[HLSOriginRelay] upstream failed for \(origin.host ?? "origin"): \(failure.localizedDescription)", category: .hlsServer)
        }
    }
    func rewritePlaylist(_ playlist: String, relativeTo origin: URL, authority: String = "127.0.0.1",
                         port: UInt16, token: String, absoluteOnly: Bool = false) -> String {
        let localPrefix = "http://\(authority):\(port)/\(token)\(Self.route)?\(Self.referenceQueryKey)="
        let prefixValid = URL(string: localPrefix + "A") != nil
        var discovered = Set<String>()
        func rewriteOne(_ raw: Substring) -> String {
            let rawStr = String(raw)
            if absoluteOnly, URL(string: rawStr)?.host == nil { return rawStr }
            guard prefixValid, let resolved = URL(string: rawStr, relativeTo: origin)?.absoluteURL,
                  let ref = seal(resolved.absoluteString) else { return rawStr }
            if let key = Self.originKey(for: resolved) { discovered.insert(key) }
            return localPrefix + ref
        }
        var output = ""; output.reserveCapacity(playlist.utf8.count * 2); var first = true
        for rawScalars in playlist.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false) {
            if !first { output.append("\n") }; first = false
            let line = Substring(rawScalars.last == "\r" ? rawScalars.dropLast() : rawScalars)
            let trimmed = line.drop(while: \.isWhitespace)
            if trimmed.isEmpty { output.append(contentsOf: line) }
            else if trimmed.first == "#" { output.append(Self.rewriteURIAttribute(in: line, using: rewriteOne)) }
            else {
                var end = trimmed.endIndex
                while end > trimmed.startIndex, trimmed[trimmed.index(before: end)].isWhitespace { end = trimmed.index(before: end) }
                output.append(rewriteOne(trimmed[..<end]))
            }
        }
        if !discovered.isEmpty { stateLock.withLock { allowedOrigins.formUnion(discovered) } }
        return output
    }
    private static func rewriteURIAttribute(in line: Substring, using rewrite: (Substring) -> String) -> String {
        guard let attr = line.range(of: "URI=\""), let closing = line[attr.upperBound...].firstIndex(of: "\"") else { return String(line) }
        let value = line[attr.upperBound..<closing]
        return value.isEmpty ? String(line) : String(line[..<attr.upperBound]) + rewrite(value) + String(line[closing...])
    }
}

/// Zero-copy `[Data]` chunk-queue pump backed by Wave 1's `StreamingHTTPTransfer` (audit NET-107).
private final class UpstreamPump: @unchecked Sendable {
    private let hardCapBytes: Int, onCapped: @Sendable () -> Void, transferMeter: RelayTransferMeter?
    private var timedTransfer: RelayTransferMeter.Transfer?, transfer: StreamingHTTPTransfer?
    private let condition = NSCondition()
    private var head: HTTPURLResponse?, pendingChunks: [Data] = [], pendingBytes = 0
    private var finished = false, failure: Error?, consumerGaveUp = false, capped = false
    init(hardCapBytes: Int, transferMeter: RelayTransferMeter? = nil, onCapped: @escaping @Sendable () -> Void) {
        self.hardCapBytes = hardCapBytes; self.transferMeter = transferMeter; self.onCapped = onCapped
    }
    func attach(to task: URLSessionDataTask) {
        let delegate = StreamingHTTPTransfer(
            useEngineTLS: true, onRedirect: { _, _, _ in nil },
            onResponse: { [weak self] _, r in self?.handleResponse(r) ?? .cancel },
            onData: { [weak self] t, d in self?.handleData(d, task: t) },
            onComplete: { [weak self] _, e in self?.handleComplete(e) })
        transfer = delegate; delegate.attach(to: task)
    }
    func awaitHead() -> HTTPURLResponse? {
        condition.lock(); defer { condition.unlock() }; while head == nil && !finished { condition.wait() }; return head
    }
    func awaitWholeBody(limit: Int) -> Data? {
        if let head = awaitHead(), head.expectedContentLength > Int64(limit) { abandon(); return nil }
        var body = Data()
        return drain { chunk in guard body.count + chunk.count <= limit else { return false }; body.append(chunk); return true } ? body : nil
    }
    func drain(into write: (Data) -> Bool) -> Bool {
        while true {
            var batch: [Data] = []
            condition.lock()
            while pendingChunks.isEmpty && !finished { condition.wait() }
            swap(&batch, &pendingChunks); pendingBytes = 0; let ended = finished
            condition.broadcast(); condition.unlock()
            for chunk in batch where !chunk.isEmpty { if !write(chunk) { abandon(); return false } }
            if ended { return true }
        }
    }
    func abandon() {
        condition.lock(); consumerGaveUp = true
        if !finished { failure = CancellationError(); finished = true }
        pendingChunks.removeAll(keepingCapacity: false); pendingBytes = 0
        condition.broadcast(); condition.unlock()
    }
    var originEndedTransfer: Bool { condition.lock(); defer { condition.unlock() }; return failure != nil && !consumerGaveUp && !capped }
    func awaitFailure() -> Error? { condition.lock(); defer { condition.unlock() }; while !finished { condition.wait() }; return failure }
    private func handleResponse(_ response: URLResponse) -> URLSession.ResponseDisposition {
        guard let http = response as? HTTPURLResponse else { return .cancel }
        if let transferMeter, let url = http.url,
           RelayTransferMeter.timesBody(url: url, status: http.statusCode, contentType: http.value(forHTTPHeaderField: "Content-Type")) {
            timedTransfer = transferMeter.begin()
        }
        condition.lock(); let active = !consumerGaveUp; if active { head = http }; condition.broadcast(); condition.unlock()
        return active ? .allow : .cancel
    }
    private func handleData(_ data: Data, task: URLSessionDataTask) {
        if let timedTransfer { transferMeter?.received(data.count, on: timedTransfer) }
        var stop = false, newlyCapped = false
        condition.lock(); stop = consumerGaveUp || capped
        if !stop {
            if pendingBytes + data.count > hardCapBytes { capped = true; newlyCapped = true; stop = true }
            else { pendingChunks.append(data); pendingBytes += data.count; condition.broadcast() }
        }
        condition.unlock()
        if newlyCapped {
            EngineLog.emit("[HLSOriginRelay] the consumer fell more than \(hardCapBytes >> 20) MiB behind one fetch; cancelling it so the player asks again", category: .hlsServer)
            onCapped()
        }
        if stop { task.cancel() }
    }
    private func handleComplete(_ error: Error?) {
        if let timedTransfer { transferMeter?.finish(timedTransfer, error: error) }
        condition.lock(); if failure == nil { failure = error }; finished = true; condition.broadcast(); condition.unlock()
    }
}

/// Times media bodies arriving on the relay's `URLSession` from first byte to last, deduplicating overlap (`LiveTelemetry`).
final class RelayTransferMeter: @unchecked Sendable {
    struct Totals: Equatable, Sendable { var bytes: Int64 = 0, receivingMs: Int64 = 0, segmentBytes: Int64 = 0, segmentReceivingMs: Int64 = 0, segmentCount: Int64 = 0 }
    static let minimumReceivingMs: Int64 = 1_000, minimumSegmentBytes: Int64 = 262_144, minimumSegmentReceivingMs: Int64 = 10
    final class Transfer { fileprivate var firstMs: Int64?, lastMs: Int64 = 0, totalBytes: Int64 = 0, bytes: Int64 = 0, countedThroughMs: Int64?, countedBytes: Int64 = 0 }
    private let clock: @Sendable () -> Int64, lock = NSLock()
    private var counted = Totals(), covered: [(start: Int64, end: Int64)] = [], segmentCovered: [(start: Int64, end: Int64)] = []
    private static let coverageMemoryMs: Int64 = 600_000, subtitleSuffixes = [".vtt", ".webvtt", ".srt", ".ttml"]
    init(clock: @escaping @Sendable () -> Int64 = RelayTransferMeter.uptimeMs) { self.clock = clock }
    static func uptimeMs() -> Int64 { Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000) }
    func begin() -> Transfer { Transfer() }
    var totals: Totals { lock.withLock { counted } }
    static func timesBody(url: URL, status: Int, contentType: String?) -> Bool {
        guard (200..<300).contains(status), !HLSOriginRelay.looksLikePlaylist(url: url, contentType: contentType) else { return false }
        let path = url.path.lowercased(); if subtitleSuffixes.contains(where: { path.hasSuffix($0) }) { return false }
        let type = (contentType ?? "application/octet-stream").split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        return type.hasPrefix("video/") || type.hasPrefix("audio/") || type == "application/mp4" || type == "application/octet-stream"
    }
    func received(_ bytes: Int, on transfer: Transfer) {
        guard bytes > 0 else { return }
        let now = clock()
        lock.withLock {
            transfer.totalBytes += Int64(bytes)
            guard let first = transfer.firstMs else { transfer.firstMs = now; transfer.lastMs = now; return }
            transfer.bytes += Int64(bytes); transfer.lastMs = max(transfer.lastMs, now)
            guard transfer.lastMs - first >= Self.minimumReceivingMs else { return }
            counted.receivingMs += Self.cover(from: transfer.countedThroughMs ?? first, to: transfer.lastMs, into: &covered)
            counted.bytes += transfer.bytes - transfer.countedBytes
            transfer.countedThroughMs = transfer.lastMs; transfer.countedBytes = transfer.bytes
        }
    }
    func finish(_ transfer: Transfer, error: Error?) {
        guard error == nil else { return }
        lock.withLock {
            guard let first = transfer.firstMs, transfer.totalBytes >= Self.minimumSegmentBytes,
                  transfer.lastMs - first >= Self.minimumSegmentReceivingMs else { return }
            counted.segmentReceivingMs += Self.cover(from: first, to: transfer.lastMs, into: &segmentCovered)
            counted.segmentBytes += transfer.bytes; counted.segmentCount += 1
        }
    }
    private static func cover(from start: Int64, to end: Int64, into covered: inout [(start: Int64, end: Int64)]) -> Int64 {
        guard end > start else { return 0 }
        var added = end - start, merged = (start: start, end: end), kept: [(start: Int64, end: Int64)] = []
        kept.reserveCapacity(covered.count + 1)
        for span in covered {
            if span.end < merged.start || span.start > merged.end { kept.append(span); continue }
            added -= min(span.end, end) - max(span.start, start)
            merged = (min(merged.start, span.start), max(merged.end, span.end))
        }
        kept.append(merged); kept.sort { $0.start < $1.start }
        let horizon = (kept.last?.end ?? end) - Self.coverageMemoryMs
        covered = kept.filter { $0.end >= horizon }
        return max(0, added)
    }
}
