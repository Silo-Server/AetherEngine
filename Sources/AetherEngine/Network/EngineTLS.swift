import Foundation
import os

/// Host-app TLS trust policy for outbound HTTP connections.
public enum EngineTLS {
    /// Decides whether to accept a server certificate that failed system trust evaluation.
    /// `nil` (default) keeps system trust everywhere. Called off MainActor; must be thread-safe.
    public static var serverTrustEvaluator: (@Sendable (URLProtectionSpace) -> Bool)? {
        get { state.withLockUnchecked { $0.evaluator } }
        set { state.withLockUnchecked { $0.evaluator = newValue; $0.generation &+= 1 } }
    }
    private struct State { var evaluator: (@Sendable (URLProtectionSpace) -> Bool)? = nil; var generation: UInt64 = 0 }
    private static let state = OSAllocatedUnfairLock(uncheckedState: State())
    static var evaluatorGeneration: UInt64 { state.withLockUnchecked { $0.generation } }
    static let sessionDelegate = SessionTrustDelegate(), redirectDelegate = RedirectScrubbingDelegate()

    static func resolve(
        _ challenge: URLAuthenticationChallenge,
        evaluator: (@Sendable (URLProtectionSpace) -> Bool)? = EngineTLS.serverTrustEvaluator,
        completionHandler: (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let evaluator, evaluator(challenge.protectionSpace),
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil); return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    /// Audit NET-108: scrubs credentials across cross-origin redirects and optionally merges an isolated cookie jar.
    class RedirectScrubbingDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let mergesIsolatedCookieJar: Bool
        init(mergesIsolatedCookieJar: Bool = false) { self.mergesIsolatedCookieJar = mergesIsolatedCookieJar; super.init() }
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
        ) {
            let original = task.originalRequest
            var authHeaders: [String: String] = [:]
            if let v = original?.value(forHTTPHeaderField: "Authorization") { authHeaders["Authorization"] = v }
            if let v = original?.value(forHTTPHeaderField: "Proxy-Authorization") { authHeaders["Proxy-Authorization"] = v }
            var redirected = RedirectHeaderPolicy.redirectRequest(
                request, originalURL: original?.url, redirectedBy: response.url,
                originalRange: original?.value(forHTTPHeaderField: "Range"), extraHeaders: authHeaders)
            if mergesIsolatedCookieJar, session.configuration.httpShouldSetCookies,
               session.configuration.httpCookieAcceptPolicy != .never,
               let jar = session.configuration.httpCookieStorage, jar !== HTTPCookieStorage.shared {
                if let respURL = response.url, let fields = response.allHeaderFields as? [String: String] {
                    let cookies = HTTPCookie.cookies(withResponseHeaderFields: fields, for: respURL)
                    if !cookies.isEmpty { jar.setCookies(cookies, for: respURL, mainDocumentURL: nil) }
                }
                if RedirectHeaderPolicy.credentialsAllowed(from: original?.url, to: redirected.url),
                   let callerCookie = redirected.value(forHTTPHeaderField: "Cookie"),
                   let targetURL = redirected.url, let jarCookies = jar.cookies(for: targetURL), !jarCookies.isEmpty {
                    redirected.setValue(
                        RedirectHeaderPolicy.mergeCookieHeader(callerCookieHeader: callerCookie, jarCookies: jarCookies),
                        forHTTPHeaderField: "Cookie")
                }
            }
            completionHandler(redirected)
        }
    }

    final class SessionTrustDelegate: RedirectScrubbingDelegate, @unchecked Sendable {
        override init(mergesIsolatedCookieJar: Bool = false) { super.init(mergesIsolatedCookieJar: mergesIsolatedCookieJar) }
        func urlSession(
            _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
            completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) { EngineTLS.resolve(challenge, completionHandler: completionHandler) }
    }
}

/// AE#495: classifies system TLS handshake refusals along `NSUnderlyingErrorKey` chains.
enum TransportSecurityFailure {
    static let codes: Set<Int> = [
        NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate,
        NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot,
        NSURLErrorServerCertificateNotYetValid, NSURLErrorClientCertificateRejected,
        NSURLErrorClientCertificateRequired,
    ]
    static func code(in error: Error?) -> Int? {
        var current = error as NSError?
        for _ in 0..<8 {
            guard let ns = current else { return nil }
            if ns.domain == NSURLErrorDomain, codes.contains(ns.code) { return ns.code }
            current = ns.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return nil
    }
    static func isTrustFailure(_ error: Error?) -> Bool { code(in: error) != nil }
    static func sentence(for code: Int) -> String {
        switch code {
        case NSURLErrorClientCertificateRejected: "The origin rejected the client certificate offered for this connection"
        case NSURLErrorClientCertificateRequired: "The origin requires a client certificate this process cannot present"
        case NSURLErrorServerCertificateHasBadDate: "The origin's certificate has expired or is dated in the future"
        case NSURLErrorServerCertificateNotYetValid: "The origin's certificate is not valid yet"
        case NSURLErrorServerCertificateHasUnknownRoot: "The origin's certificate is signed by a root the system does not trust"
        case NSURLErrorServerCertificateUntrusted: "The system does not trust the origin's certificate (self-signed, or a private CA)"
        default: "The secure connection to the origin could not be established"
        }
    }
}
