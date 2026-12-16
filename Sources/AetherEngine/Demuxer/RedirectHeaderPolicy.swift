import Foundation

/// Decides which caller headers and cookies may replay across redirects (#126, #954, #1159).
enum RedirectHeaderPolicy {
    private static let credentialHeaders: Set<String> = [
        "authorization", "proxy-authorization", "cookie", "x-emby-token", "x-emby-authorization",
        "x-mediabrowser-token", "x-plex-token", "x-api-key", "api-key", "x-profile-token",
    ]

    static func isCredentialHeader(_ name: String) -> Bool { credentialHeaders.contains(name.lowercased()) }
    static func withoutCredentials(_ headers: [String: String]) -> [String: String] { headers.filter { !isCredentialHeader($0.key) } }
    static func headersToReplay(extraHeaders: [String: String], originalURL: URL?, redirectURL: URL?) -> [String: String] {
        credentialsAllowed(from: originalURL, to: redirectURL) ? extraHeaders : withoutCredentials(extraHeaders)
    }
    static func scoped(_ headers: [String: String], grantedFor anchor: URL?, sentTo target: URL?) -> [String: String] {
        headersToReplay(extraHeaders: headers, originalURL: anchor, redirectURL: target)
    }

    static func redirectRequest(_ request: URLRequest, originalURL: URL?, redirectedBy: URL? = nil,
                                originalRange: String?, extraHeaders: [String: String]) -> URLRequest {
        var updated = request
        if let upgraded = upgradedDowngrade(request.url, from: redirectedBy ?? originalURL) { updated.url = upgraded }
        if let originalRange { updated.setValue(originalRange, forHTTPHeaderField: "Range") }
        if !jarCookiesAllowed(from: originalURL, to: updated.url) { updated.httpShouldHandleCookies = false }
        if !credentialsAllowed(from: originalURL, to: updated.url) {
            for name in (updated.allHTTPHeaderFields ?? [:]).keys where isCredentialHeader(name) { updated.setValue(nil, forHTTPHeaderField: name) }
        }
        for (name, value) in headersToReplay(extraHeaders: extraHeaders, originalURL: originalURL, redirectURL: updated.url) {
            updated.setValue(value, forHTTPHeaderField: name)
        }
        return updated
    }

    static func mergeCookieHeader(callerCookieHeader: String, jarCookies: [HTTPCookie]) -> String {
        var orderedNames: [String] = [], entries: [String: (value: String, hasEquals: Bool)] = [:]
        func put(_ name: String, _ value: String, _ hasEq: Bool) {
            if entries[name] == nil { orderedNames.append(name) }
            entries[name] = (value, hasEq)
        }
        for rawPair in callerCookieHeader.split(separator: ";") {
            let t = rawPair.trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty else { continue }
            if let eq = t.firstIndex(of: "=") {
                let name = String(t[..<eq]).trimmingCharacters(in: .whitespaces)
                if !name.isEmpty { put(name, String(t[t.index(after: eq)...]).trimmingCharacters(in: .whitespaces), true) }
            } else { put(t, "", false) }
        }
        for c in jarCookies { put(c.name, c.value, true) }
        return orderedNames.compactMap { n in
            entries[n].map { $0.value.isEmpty ? ($0.hasEquals ? "\(n)=" : n) : "\(n)=\($0.value)" }
        }.joined(separator: "; ")
    }

    static func upgradedDowngrade(_ target: URL?, from original: URL?) -> URL? {
        upgradedDowngrade(target, from: original, plainHTTPAllowed: appATSRules.allows)
    }

    static func upgradedDowngrade(_ target: URL?, from original: URL?, plainHTTPAllowed: (String) -> Bool) -> URL? {
        guard let original, original.scheme?.lowercased() == "https",
              let target, target.scheme?.lowercased() == "http", let host = target.host?.lowercased(),
              var comps = URLComponents(url: target, resolvingAgainstBaseURL: false) else { return nil }
        comps.scheme = "https"; if comps.port == 80 { comps.port = nil }
        guard let upgraded = comps.url else { return nil }
        let returnsToSource = original.host?.lowercased() == host
            && effectivePort(original, scheme: "https") == effectivePort(upgraded, scheme: "https")
            && !(upgraded.path == original.path && upgraded.query == original.query)
        return (!returnsToSource && (isLocalNetworkHost(host) || plainHTTPAllowed(host))) ? nil : upgraded
    }

    private static func isLocalNetworkHost(_ host: String) -> Bool {
        let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if bare.hasSuffix(".local") || !bare.contains(".") { return true }
        var v4 = in_addr(), v6 = in6_addr()
        return inet_pton(AF_INET, bare, &v4) == 1 || inet_pton(AF_INET6, bare, &v6) == 1
    }

    private static let appATSRules = PlainHTTPRules(Bundle.main.object(forInfoDictionaryKey: "NSAppTransportSecurity") as? [String: Any] ?? [:])
    static func atsAllowsPlainHTTP(to host: String, in ats: [String: Any]) -> Bool { PlainHTTPRules(ats).allows(host) }

    struct PlainHTTPRules: Sendable {
        private struct Exception: Sendable { let includesSubdomains: Bool, allowsInsecureHTTP: Bool }
        private let exceptions: [String: Exception], arbitraryLoads: Bool

        init(_ ats: [String: Any]) {
            var map: [String: Exception] = [:]
            for (domain, value) in ats["NSExceptionDomains"] as? [String: Any] ?? [:] {
                if let e = value as? [String: Any] {
                    map[domain.lowercased()] = Exception(includesSubdomains: e["NSIncludesSubdomains"] as? Bool == true,
                                                         allowsInsecureHTTP: e["NSExceptionAllowsInsecureHTTPLoads"] as? Bool == true)
                }
            }
            exceptions = map
            let overrides = ["NSAllowsLocalNetworking", "NSAllowsArbitraryLoadsForMedia", "NSAllowsArbitraryLoadsInWebContent"]
            arbitraryLoads = !overrides.contains { ats[$0] != nil } && ats["NSAllowsArbitraryLoads"] as? Bool == true
        }

        func allows(_ host: String) -> Bool {
            if let exact = exceptions[host] { return exact.allowsInsecureHTTP }
            return exceptions.filter { $0.value.includesSubdomains && host.hasSuffix("." + $0.key) }
                .max { $0.key.count < $1.key.count }?.value.allowsInsecureHTTP ?? arbitraryLoads
        }
    }

    static func jarCookiesAllowed(from original: URL?, to target: URL?) -> Bool {
        if credentialsAllowed(from: original, to: target) { return true }
        guard let a = original?.host?.lowercased(), let b = target?.host?.lowercased() else { return false }
        return a != b
    }

    static func credentialsAllowed(from original: URL?, to redirect: URL?) -> Bool {
        guard let original, let redirect, let fh = original.host?.lowercased(), let th = redirect.host?.lowercased(), fh == th,
              let fs = original.scheme?.lowercased(), let ts = redirect.scheme?.lowercased() else { return false }
        return fs == ts ? effectivePort(original, scheme: fs) == effectivePort(redirect, scheme: ts) : (fs == "http" && ts == "https")
    }

    private static func effectivePort(_ url: URL, scheme: String) -> Int { url.port ?? (scheme == "https" ? 443 : 80) }
}

/// Scopes host-provided headers so only anchor origins receive credentials (audit NET-109).
struct CredentialScope: Sendable {
    let headers: [String: String], anchors: [URL]
    init(headers: [String: String], anchors: [URL]) { self.headers = headers; self.anchors = anchors }
    init(headers: [String: String], anchor: URL?) { self.init(headers: headers, anchors: anchor.map { [$0] } ?? []) }
    func headers(for target: URL) -> [String: String] {
        anchors.contains(where: { RedirectHeaderPolicy.credentialsAllowed(from: $0, to: target) })
            ? headers : RedirectHeaderPolicy.scoped(headers, grantedFor: nil, sentTo: target)
    }
}
