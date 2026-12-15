import Foundation

/// Live HTTP request headers shared by all readers of a session so rotated tokens take effect immediately (#792).
final class RequestHeaderStore: @unchecked Sendable {
    struct CredentialRefusal: Equatable, Sendable { let status: Int, revision: UInt64, at: Date }

    private let lock = NSLock()
    private var value: [String: String], revisionValue: UInt64 = 0, refusal: CredentialRefusal?, announcedRevision: UInt64?
    private var onRefusal: (@Sendable (Int) -> Void)?

    var onCredentialRefusal: (@Sendable (Int) -> Void)? {
        get { lock.withLock { onRefusal } }
        set { lock.withLock { onRefusal = newValue } }
    }
    var current: [String: String] { lock.withLock { value } }
    var revision: UInt64 { lock.withLock { revisionValue } }

    init(_ headers: [String: String]) { value = headers }
    func replace(_ headers: [String: String]) { lock.withLock { value = headers; revisionValue &+= 1 } }

    func noteCredentialRefusal(status: Int, revision: UInt64, at instant: Date = Date()) {
        let cb: (@Sendable (Int) -> Void)? = lock.withLock {
            if let kept = refusal, kept.revision > revision { return nil }
            refusal = CredentialRefusal(status: status, revision: revision, at: instant)
            guard announcedRevision != revision else { return nil }
            announcedRevision = revision; return onRefusal
        }
        cb?(status)
    }

    func recentCredentialRefusal(within window: TimeInterval, now: Date = Date()) -> CredentialRefusal? {
        lock.withLock { refusal.flatMap { now.timeIntervalSince($0.at) <= window ? $0 : nil } }
    }
}
