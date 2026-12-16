import AVFoundation

/// Loops `Resources/silent-atmos.mp4` on all-HDMI tvOS routes (#834) with pause grace (#848) and player release (#1081).
@MainActor
final class AtmosOutputActivator {
    static let silentAtmosStream = Bundle.module.url(forResource: "silent-atmos", withExtension: "mp4")!
    nonisolated static let defaultPauseGrace: Duration = .seconds(60)
    nonisolated static let hdmiPortType = "HDMIOutput"

    private var player: AVQueuePlayer?, looper: AVPlayerLooper?, observations: [NSKeyValueObservation] = []
    private weak var host: AVPlayer?
    private var playsAPAC: @MainActor (AVPlayerItem) -> Bool = { _ in false }, rendererIsPlaying: (@MainActor () -> Bool?)?
    private var selectionObserver: NSObjectProtocol?, routeObserver: NSObjectProtocol?, loggedRouteVerdict: Bool?, pauseAfterGrace: Task<Void, Never>?
    private let outputPortTypes: @MainActor () -> [String], pauseGrace: Duration

    init(outputPortTypes: @escaping @MainActor () -> [String] = AtmosOutputActivator.currentOutputPortTypes,
         pauseGrace: Duration = AtmosOutputActivator.defaultPauseGrace) {
        self.outputPortTypes = outputPortTypes; self.pauseGrace = pauseGrace
    }

    nonisolated static func routeTakesActivator(outputPortTypes: [String]) -> Bool {
        !outputPortTypes.isEmpty && outputPortTypes.allSatisfy { $0 == hdmiPortType }
    }

    static func currentOutputPortTypes() -> [String] {
        #if os(iOS) || os(tvOS)
        AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType.rawValue)
        #else
        []
        #endif
    }

    func attach(to host: AVPlayer, playsAPAC: @escaping @MainActor (AVPlayerItem) -> Bool) {
        detach(); self.host = host; self.playsAPAC = playsAPAC
        // AE#998: never pass .new or .old to KVO observations.
        observations = [
            host.observe(\.currentItem, options: [.initial]) { [weak self] _, _ in Self.onMain { self?.follow(self?.host?.currentItem) } },
            host.observe(\.timeControlStatus) { [weak self] _, _ in Self.onMain { self?.update() } },
        ]
        observeRoute()
    }

    func attachRenderer(isPlaying: @escaping @MainActor () -> Bool?) { detach(); rendererIsPlaying = isPlaying; observeRoute(); update() }
    func refresh() { if rendererIsPlaying != nil { update() } }

    private func observeRoute() {
        #if os(iOS) || os(tvOS)
        routeObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { [weak self] _ in Self.onMain { self?.update() } }
        #endif
    }

    func detach() {
        observations.forEach { $0.invalidate() }; observations = []
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        routeObserver = nil; host = nil; rendererIsPlaying = nil; loggedRouteVerdict = nil; follow(nil)
    }

    private func follow(_ item: AVPlayerItem?) {
        if let selectionObserver { NotificationCenter.default.removeObserver(selectionObserver) }
        selectionObserver = item.map {
            NotificationCenter.default.addObserver(forName: AVPlayerItem.mediaSelectionDidChangeNotification, object: $0, queue: .main) { [weak self] _ in Self.onMain { self?.update() } }
        }
        update()
    }

    private func update() {
        let playing: Bool
        if let rendererIsPlaying {
            guard let state = rendererIsPlaying() else { detach(); return }; playing = state
        } else {
            guard let host, let item = host.currentItem, playsAPAC(item) else { release(); return }; playing = host.timeControlStatus != .paused
        }
        let ports = outputPortTypes(), takes = Self.routeTakesActivator(outputPortTypes: ports)
        if loggedRouteVerdict != takes {
            loggedRouteVerdict = takes
            EngineLog.emitLazy("[AtmosOutputActivator] \(takes ? "active" : "off") on route ports=[\(ports.joined(separator: ", "))]", category: .session)
        }
        guard takes else { release(); return }
        guard playing else { holdThroughPause(); return }
        pauseAfterGrace?.cancel(); pauseAfterGrace = nil; (player ?? makePlayer()).play()
    }

    private func makePlayer() -> AVQueuePlayer {
        let p = AVQueuePlayer(); p.automaticallyWaitsToMinimizeStalling = false
        looper = AVPlayerLooper(player: p, templateItem: AVPlayerItem(url: Self.silentAtmosStream)); player = p; return p
    }

    var isPlayingStream: Bool { (player?.rate ?? 0) != 0 }
    var holdsStreamPlayer: Bool { player != nil }

    private func holdThroughPause() {
        guard isPlayingStream, pauseAfterGrace == nil else { return }
        pauseAfterGrace = Task { [weak self, pauseGrace] in
            try? await Task.sleep(for: pauseGrace)
            guard !Task.isCancelled, let self else { return }
            self.pauseAfterGrace = nil; self.player?.pause()
        }
    }

    private func release() {
        pauseAfterGrace?.cancel(); pauseAfterGrace = nil; guard let player else { return }
        player.pause(); looper?.disableLooping(); looper = nil; player.removeAllItems(); self.player = nil
    }

    private nonisolated static func onMain(_ body: @escaping @MainActor @Sendable () -> Void) {
        if Thread.isMainThread { MainActor.assumeIsolated(body) } else { Task { @MainActor in body() } }
    }
}

extension AetherEngine {
    func followAtmosOutput() {
        #if os(tvOS)
        if let player = currentAVPlayer {
            let activator = atmosOutputActivator ?? AtmosOutputActivator(); atmosOutputActivator = activator
            activator.attach(to: player) { [weak self] _ in guard let s = self?.nativeVideoSession else { return false }; return s.audioIsRenderedBed || s.audioIsWidePCM }
        } else if let host = softwareHost, host.audioRouteTakesAtmosActivator {
            let activator = atmosOutputActivator ?? AtmosOutputActivator(); atmosOutputActivator = activator
            activator.attachRenderer { [weak self, weak host] in
                guard let self, let host, self.softwareHost === host, let playing = Self.softwareAtmosOutputPlaying(self.state) else { return nil }
                return playing && (self.state != .playing || host.isPlaying)
            }
        } else { atmosOutputActivator?.detach() }
        #endif
    }

    nonisolated static func softwareAtmosOutputPlaying(_ state: PlaybackState) -> Bool? {
        switch state {
        case .playing, .seeking, .loading: return true
        case .paused: return false
        case .idle, .ended, .error: return nil
        }
    }

    func dropAtmosOutputActivator() { atmosOutputActivator?.detach(); atmosOutputActivator = nil }
}
