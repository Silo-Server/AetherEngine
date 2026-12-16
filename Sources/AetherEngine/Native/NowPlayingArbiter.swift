import Foundation

@MainActor
protocol SharedNowPlayingClient: AnyObject {
    func sharedNowPlayingOwnershipChanged(isOwner: Bool)
}

/// Arbitrates the process-wide shared Now-Playing surface across engines (last claimant owns).
@MainActor
final class NowPlayingArbiter {
    static let shared = NowPlayingArbiter()
    private struct Entry { weak var client: (any SharedNowPlayingClient)? }
    private var entries: [Entry] = []

    init() {}

    var owner: (any SharedNowPlayingClient)? {
        entries.removeAll { $0.client == nil }
        return entries.last?.client
    }

    func isOwner(_ client: any SharedNowPlayingClient) -> Bool { owner === client }

    @discardableResult
    func enlist(_ client: any SharedNowPlayingClient) -> Bool {
        entries.removeAll { $0.client == nil }
        if !entries.contains(where: { $0.client === client }) {
            entries.insert(Entry(client: client), at: 0)
        }
        return isOwner(client)
    }

    func claim(_ client: any SharedNowPlayingClient) {
        let previous = owner
        entries.removeAll { $0.client === client }
        entries.append(Entry(client: client))
        guard previous !== client else { return }
        previous?.sharedNowPlayingOwnershipChanged(isOwner: false)
        client.sharedNowPlayingOwnershipChanged(isOwner: true)
    }

    func release(_ client: any SharedNowPlayingClient) {
        let wasOwner = isOwner(client)
        entries.removeAll { $0.client === client }
        guard wasOwner, let next = owner else { return }
        next.sharedNowPlayingOwnershipChanged(isOwner: true)
    }
}
