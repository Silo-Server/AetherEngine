import Foundation

/// Which process-wide outputs a load may drive (Sodalite#175).
public enum SharedOutputRole: String, Sendable, Equatable {
    /// Drives display criteria and may own Now Playing (default).
    case primary
    /// Never writes display criteria or owns Now Playing (e.g. multiview tile).
    case secondary
}

/// Coordinates process-wide audio session, channel preference, and display criteria across engines (Sodalite#175).
@MainActor
final class SharedOutputCoordinator {
    static let shared = SharedOutputCoordinator()

    struct Member {
        var role: SharedOutputRole
        var tag: String?
        var sourceChannels: Int?
        weak var owner: AnyObject?
        let tracksOwner: Bool
    }

    enum LeaveOutcome: Equatable, Sendable {
        case notMember
        case othersRemain(Int)
        case lastOut(releaseSession: Bool)
    }

    private var members: [ObjectIdentifier: Member] = [:]
    private var releaseOwed = false
    private var deferredCriteriaResets: [ObjectIdentifier: @MainActor () -> Void] = [:]
    private var lastTransition: Task<Void, Never>?
    private var categoryConfiguration: Task<Bool, Never>?
    private var categoryConfigured = false
    private var channelPreferenceHolders: Set<ObjectIdentifier> = []
    private var channelPreferenceHandBackOwed = false

    init() {}

    var isEmpty: Bool { pruneReleasedOwners(); return members.isEmpty }
    var preferredSourceChannels: Int? { pruneReleasedOwners(); return members.values.compactMap(\.sourceChannels).max() }

    private func pruneReleasedOwners() {
        for (id, member) in members where member.tracksOwner && member.owner == nil {
            members[id] = nil
            deferredCriteriaResets[id] = nil
            if channelPreferenceHolders.remove(id) != nil, channelPreferenceHolders.isEmpty {
                channelPreferenceHandBackOwed = true
            }
            EngineLog.emitLazy("[SharedOutput] \(member.tag ?? "engine-\(UInt(bitPattern: id.hashValue) % 10_000)") was released without stop(), dropped", category: .engine)
        }
    }

    func join(_ id: ObjectIdentifier, role: SharedOutputRole, tag: String?, owner: AnyObject? = nil) {
        let channels = members[id]?.sourceChannels
        members[id] = Member(role: role, tag: tag, sourceChannels: channels, owner: owner, tracksOwner: owner != nil)
        if role == .primary { deferredCriteriaResets[id] = nil }
    }

    func noteSourceChannels(_ channels: Int?, for id: ObjectIdentifier) {
        guard members[id] != nil else { return }
        members[id]?.sourceChannels = channels
    }

    func leave(_ id: ObjectIdentifier, releasesSession: Bool) -> LeaveOutcome {
        pruneReleasedOwners()
        guard members.removeValue(forKey: id) != nil else { return .notMember }
        if releasesSession { releaseOwed = true }
        guard members.isEmpty else { return .othersRemain(members.count) }
        let release = releaseOwed
        releaseOwed = false
        let resets = deferredCriteriaResets.values
        deferredCriteriaResets.removeAll()
        resets.forEach { $0() }
        return .lastOut(releaseSession: release)
    }

    func holdChannelPreference(_ id: ObjectIdentifier) {
        channelPreferenceHolders.insert(id)
        channelPreferenceHandBackOwed = false
    }

    func releaseChannelPreference(_ id: ObjectIdentifier) -> Bool {
        pruneReleasedOwners()
        let held = channelPreferenceHolders.remove(id) != nil
        guard channelPreferenceHolders.isEmpty, held || channelPreferenceHandBackOwed else { return false }
        channelPreferenceHandBackOwed = false
        return true
    }

    func othersActive(besides id: ObjectIdentifier) -> Bool {
        pruneReleasedOwners()
        return members.keys.contains { $0 != id }
    }

    func deferCriteriaReset(for id: ObjectIdentifier, _ body: @escaping @MainActor () -> Void) {
        guard othersActive(besides: id) else { body(); return }
        deferredCriteriaResets[id] = body
    }

    func enqueueTransition(_ body: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        let previous = lastTransition
        let transition = BlockingWork.detached(priority: .userInitiated) {
            await previous?.value
            await body()
        }
        lastTransition = transition
        return transition
    }

    func configureAudioSessionCategory(_ body: @escaping @Sendable () async -> Bool) async {
        if categoryConfigured { return }
        if let categoryConfiguration { _ = await categoryConfiguration.value; return }
        let previous = lastTransition
        let configuration = BlockingWork.detached(priority: .userInitiated) { () async -> Bool in
            await previous?.value
            return await body()
        }
        lastTransition = BlockingWork.detached(priority: .userInitiated) { _ = await configuration.value }
        categoryConfiguration = configuration
        let succeeded = await configuration.value
        if succeeded { categoryConfigured = true }
        categoryConfiguration = nil
    }

    func label(for id: ObjectIdentifier) -> String {
        members[id]?.tag ?? "engine-\(UInt(bitPattern: id.hashValue) % 10_000)"
    }
}
