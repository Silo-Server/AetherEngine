import Foundation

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
