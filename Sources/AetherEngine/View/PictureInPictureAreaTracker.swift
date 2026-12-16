#if os(macOS)
import AppKit
import os

/// Follows the macOS system PiP panel's content size during software PiP (AE#810) using public
/// AppKit only, bounded by `searchBudget`.
@MainActor
final class PictureInPictureAreaTracker {
    private let onChange: (CGSize?) -> Void, windows: () -> [NSWindow], isVisible: (NSWindow) -> Bool, now: () -> TimeInterval
    private var known = NSHashTable<NSWindow>.weakObjects(), aspect: CGFloat?, searchDeadline: TimeInterval = 0
    private var isTracking = false, searchExpired = false, adoptionUnchecked = false
    private weak var hostWindow: NSWindow?
    private let registrations = Registrations()

    static let aspectTolerance: CGFloat = 0.02, searchBudget: TimeInterval = 5

    init(windows: @escaping () -> [NSWindow] = { NSApp?.windows ?? [] },
         isVisible: @escaping (NSWindow) -> Bool = { $0.isVisible },
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         onChange: @escaping (CGSize?) -> Void) {
        self.windows = windows; self.isVisible = isVisible; self.now = now; self.onChange = onChange
    }

    func start(known: NSHashTable<NSWindow>, host: NSWindow?, aspect: CGFloat?) {
        guard !isTracking else { return }
        isTracking = true; self.known = known; hostWindow = host; self.aspect = aspect
        beginSearch(); refresh()
    }

    func updateAspect(_ newAspect: CGFloat) {
        guard isTracking, newAspect > 0 else { return }
        if let aspect, aspect > 0, abs(newAspect / aspect - 1) <= Self.aspectTolerance { return }
        aspect = newAspect
        if adoptionUnchecked {
            adoptionUnchecked = false
            if let view = registrations.view, !aspectMatches(view.bounds.size) { registrations.release(); onChange(nil) }
        }
        if registrations.view == nil { beginSearch(); refresh() }
    }

    func stop() {
        guard isTracking else { return }
        isTracking = false; registrations.teardown()
        known = .weakObjects(); hostWindow = nil; aspect = nil; searchExpired = false; adoptionUnchecked = false
        onChange(nil)
    }

    func refresh() {
        guard isTracking else { return }
        if registrations.view == nil {
            if registrations.dropFrameObserver() { beginSearch() }
            if !searchExpired { adoptWindow() }
        }
        if let view = registrations.view, view.bounds.size.width > 0, view.bounds.size.height > 0 { onChange(view.bounds.size) }
    }

    private func adoptWindow() {
        let matches = windows().filter { w in
            !known.contains(w) && w !== hostWindow && w is NSPanel && isVisible(w)
                && w.contentView.map { aspectMatches($0.bounds.size) } == true
        }
        guard matches.count == 1, let view = matches[0].contentView else {
            if now() >= searchDeadline { searchExpired = true; registrations.dropUpdateObserver() } else { watchWindowUpdates() }
            return
        }
        registrations.dropUpdateObserver(); adoptionUnchecked = aspect == nil
        registrations.adopt(view, frameObserver: NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification, object: view, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } })
    }

    private func beginSearch() { searchDeadline = now() + Self.searchBudget; searchExpired = false }

    private func watchWindowUpdates() {
        guard !registrations.isWatchingUpdates else { return }
        registrations.watchUpdates(NotificationCenter.default.addObserver(
            forName: NSWindow.didUpdateNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } })
    }

    private func aspectMatches(_ size: CGSize) -> Bool {
        guard size.width > 0, size.height > 0 else { return false }
        guard let aspect, aspect > 0 else { return true }
        return abs(size.width / size.height / aspect - 1) <= Self.aspectTolerance
    }

    private final class Registrations: @unchecked Sendable {
        private struct State: @unchecked Sendable {
            var updateObserver: NSObjectProtocol? = nil, frameObserver: NSObjectProtocol? = nil, postedBefore = false
            weak var adopted: NSView?
        }
        private let state = OSAllocatedUnfairLock(initialState: State())
        var view: NSView? { state.withLockUnchecked { $0.adopted } }
        var isWatchingUpdates: Bool { state.withLockUnchecked { $0.updateObserver != nil } }
        func watchUpdates(_ token: NSObjectProtocol) { state.withLockUnchecked { $0.updateObserver = token } }
        func dropUpdateObserver() {
            if let t = state.withLockUnchecked({ s -> NSObjectProtocol? in defer { s.updateObserver = nil }; return s.updateObserver }) {
                NotificationCenter.default.removeObserver(t)
            }
        }
        @discardableResult func dropFrameObserver() -> Bool {
            guard let t = state.withLockUnchecked({ s -> NSObjectProtocol? in defer { s.frameObserver = nil }; return s.frameObserver }) else { return false }
            NotificationCenter.default.removeObserver(t); return true
        }
        @MainActor func adopt(_ view: NSView, frameObserver token: NSObjectProtocol) {
            state.withLockUnchecked { s in s.adopted = view; s.postedBefore = view.postsFrameChangedNotifications; s.frameObserver = token }
            view.postsFrameChangedNotifications = true
        }
        func teardown() { dropUpdateObserver(); release() }
        func release() {
            dropFrameObserver()
            let (view, before) = state.withLockUnchecked { s -> (NSView?, Bool) in defer { s.adopted = nil }; return (s.adopted, s.postedBefore) }
            guard let view else { return }
            if Thread.isMainThread { MainActor.assumeIsolated { view.postsFrameChangedNotifications = before } }
            else {
                let u = UncheckedSendable(view)
                DispatchQueue.main.async { MainActor.assumeIsolated { u.value.postsFrameChangedNotifications = before } }
            }
        }
        deinit { teardown() }
    }
}
#endif
