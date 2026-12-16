import AVFoundation
import Foundation
import MediaPlayer
import ImageIO
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// A remote command the system forwards to the engine, decoded from MediaPlayer event types.
/// Public so a host can inspect it in `AetherEngine.nowPlayingCommandInterceptor`.
public enum NowPlayingRemoteCommand: Equatable, Sendable {
    case play, pause, togglePlayPause
    /// Signed: negative skips back.
    case skip(seconds: Double)
    case changePosition(to: Double)
    case nextTrack, previousTrack
}

struct NowPlayingTrackAvailability: Equatable {
    var next = false, previous = false
    var any: Bool { next || previous }
}

@MainActor
protocol SoftwareNowPlayingTransport: AnyObject {
    var state: PlaybackState { get }
    var currentTime: Double { get }
    var duration: Double { get }
    var isLive: Bool { get }
    func play()
    func pause()
    func togglePlayPause()
    func seek(to seconds: Double) async
    func seekFromRemoteCommand(to seconds: Double, departure: Double) async
    func playFromRemote()
    func togglePlayPauseFromRemote()
    func performTrackCommand(next: Bool)
    func interceptRemoteCommand(_ command: NowPlayingRemoteCommand) -> Bool
}

extension SoftwareNowPlayingTransport {
    func interceptRemoteCommand(_ command: NowPlayingRemoteCommand) -> Bool { false }
    func seekFromRemoteCommand(to seconds: Double, departure: Double) async { await seek(to: seconds) }
    func playFromRemote() { play() }
    func togglePlayPauseFromRemote() { togglePlayPause() }
    func performTrackCommand(next: Bool) {}
}

extension AetherEngine: SoftwareNowPlayingTransport {}

@MainActor
protocol SoftwareNowPlayingSink: AnyObject {
    func activate(skipInterval: Double, handler: @escaping @MainActor (NowPlayingRemoteCommand) -> Void)
    func setSeekingEnabled(_ enabled: Bool)
    func setTrackCommands(_ tracks: NowPlayingTrackAvailability)
    func publish(info: [String: Any]?, playbackState: MPNowPlayingPlaybackState)
    func deactivate(clearCard: Bool)
    func clearCard()
}

/// Pure mapping from engine state to Now-Playing card fields and from remote commands to transport calls.
enum SoftwareNowPlayingPolicy {
    static let stallThreshold: TimeInterval = 0.5
    static let driftTolerance: Double = 2

    static func playbackRate(state: PlaybackState, isBuffering: Bool, requestedRate: Float) -> Double {
        state == .playing && !isBuffering ? Double(requestedRate > 0 ? requestedRate : 1) : 0
    }

    static func playbackState(state: PlaybackState, intendedPlaying: Bool) -> MPNowPlayingPlaybackState {
        switch state {
        case .playing: return .playing
        case .paused, .ended: return .paused
        case .loading, .seeking: return intendedPlaying ? .playing : .paused
        case .idle, .error: return .stopped
        }
    }

    static func showsCard(state: PlaybackState) -> Bool {
        switch state {
        case .idle, .error: return false
        case .loading, .playing, .paused, .seeking, .ended: return true
        }
    }

    static func info(state: PlaybackState, elapsed: Double, duration: Double, isLive: Bool,
                     isBuffering: Bool, requestedRate: Float, identity: [String: Any]) -> [String: Any]? {
        guard showsCard(state: state) else { return nil }
        var info = identity
        let finite = elapsed.isFinite ? max(0, elapsed) : 0, known = duration.isFinite && duration > 0
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = (state == .ended && known) ? duration : finite
        info[MPNowPlayingInfoPropertyPlaybackRate] = playbackRate(state: state, isBuffering: isBuffering, requestedRate: requestedRate)
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = 1.0
        info[MPNowPlayingInfoPropertyIsLiveStream] = isLive
        if known && !isLive { info[MPMediaItemPropertyPlaybackDuration] = duration }
        else { info.removeValue(forKey: MPMediaItemPropertyPlaybackDuration) }
        return info
    }

    static func needsRepublish(publishedElapsed: Double, publishedRate: Double, secondsSincePublish: Double,
                               currentElapsed: Double) -> Bool {
        abs(currentElapsed - (publishedElapsed + publishedRate * max(0, secondsSincePublish))) > driftTolerance
    }

    static func seekingEnabled(isLive: Bool) -> Bool { !isLive }

    @MainActor
    static func perform(_ command: NowPlayingRemoteCommand, on transport: any SoftwareNowPlayingTransport) {
        if transport.interceptRemoteCommand(command) { return }
        switch command {
        case .play: transport.playFromRemote()
        case .pause: transport.pause()
        case .togglePlayPause: transport.togglePlayPauseFromRemote()
        case .nextTrack: transport.performTrackCommand(next: true)
        case .previousTrack: transport.performTrackCommand(next: false)
        case .skip(let seconds):
            let departure = transport.currentTime, target = skipTarget(current: departure, delta: seconds, duration: transport.duration)
            Task { @MainActor in await transport.seekFromRemoteCommand(to: target, departure: departure) }
        case .changePosition(let position):
            let departure = transport.currentTime, target = skipTarget(current: position, delta: 0, duration: transport.duration)
            Task { @MainActor in await transport.seekFromRemoteCommand(to: target, departure: departure) }
        }
    }

    static func skipTarget(current: Double, delta: Double, duration: Double) -> Double {
        let raw = (current.isFinite ? current : 0) + delta
        return min(max(0, raw), (duration.isFinite && duration > 0) ? duration : raw)
    }
}

@MainActor
final class SoftwareNowPlayingController {
    let sink: SoftwareNowPlayingSink
    private weak var transport: (any SoftwareNowPlayingTransport)?
    private var identity: [String: Any] = [:], intendedPlaying = false, tracks = NowPlayingTrackAvailability()
    private var published: (elapsed: Double, rate: Double, at: TimeInterval)?
    private let uptime: () -> TimeInterval
    private(set) var isActive = false
    private var identitySeq = 0, lastRequestedRate: Float = 1, engineBuffering = false, stalled = false
    private var lastTickElapsed: Double = 0, lastAdvanceAt: TimeInterval = 0

    init(sink: SoftwareNowPlayingSink, transport: any SoftwareNowPlayingTransport,
         uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.sink = sink; self.transport = transport; self.uptime = uptime
    }

    func start(skipInterval: Double = 10) {
        sink.activate(skipInterval: skipInterval) { [weak self] command in
            guard let transport = self?.transport else { return }
            EngineLog.emitLazy("[NowPlaying] remote command \(command)", category: .engine)
            SoftwareNowPlayingPolicy.perform(command, on: transport)
        }
        isActive = true; sink.setTrackCommands(tracks)
    }

    func stop(clearCard: Bool = true) {
        guard isActive else { return }
        isActive = false; sink.deactivate(clearCard: clearCard); published = nil
    }

    func setTracks(_ tracks: NowPlayingTrackAvailability) {
        self.tracks = tracks; if isActive { sink.setTrackCommands(tracks) }
    }

    func beginIdentityUpdate() -> Int { identitySeq += 1; return identitySeq }

    func setIdentity(_ info: [String: Any], ticket: Int? = nil) {
        if let ticket, ticket != identitySeq { return }
        identity = info; refresh(requestedRate: nil, isBuffering: engineBuffering)
    }

    func refresh(requestedRate: Float?, isBuffering: Bool, elapsed: Double? = nil) {
        guard isActive, let transport else { return }
        let state = transport.state
        if state == .playing { intendedPlaying = true } else if state == .paused { intendedPlaying = false }
        if state != .playing { stalled = false }
        let rate = requestedRate ?? lastRequestedRate
        lastRequestedRate = rate; engineBuffering = isBuffering
        let position = elapsed ?? transport.currentTime
        lastTickElapsed = position; lastAdvanceAt = uptime()
        let info = SoftwareNowPlayingPolicy.info(
            state: state, elapsed: position, duration: transport.duration,
            isLive: transport.isLive, isBuffering: isBuffering || stalled, requestedRate: rate, identity: identity)
        sink.setSeekingEnabled(SoftwareNowPlayingPolicy.seekingEnabled(isLive: transport.isLive))
        sink.publish(info: info, playbackState: SoftwareNowPlayingPolicy.playbackState(state: state, intendedPlaying: intendedPlaying))
        published = info.map {
            ($0[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double ?? 0,
             $0[MPNowPlayingInfoPropertyPlaybackRate] as? Double ?? 0, uptime())
        }
    }

    func clockTick(_ elapsed: Double) {
        guard isActive, let published, let transport else { return }
        let now = uptime()
        if transport.state == .playing {
            if abs(elapsed - lastTickElapsed) > 0.001 {
                lastTickElapsed = elapsed; lastAdvanceAt = now
                if stalled { stalled = false; refresh(requestedRate: nil, isBuffering: engineBuffering, elapsed: elapsed); return }
            } else if !stalled, now - lastAdvanceAt >= SoftwareNowPlayingPolicy.stallThreshold {
                stalled = true; refresh(requestedRate: nil, isBuffering: engineBuffering, elapsed: elapsed); return
            }
        }
        if SoftwareNowPlayingPolicy.needsRepublish(
            publishedElapsed: published.elapsed, publishedRate: published.rate,
            secondsSincePublish: now - published.at, currentElapsed: elapsed) {
            refresh(requestedRate: nil, isBuffering: engineBuffering, elapsed: elapsed)
        }
    }
}

enum SoftwareNowPlayingIdentity {
    @MainActor
    static func make(from items: [AVMetadataItem]) async -> [String: Any] {
        var info: [String: Any] = [:]
        for item in items {
            switch item.identifier {
            case .commonIdentifierTitle: if let v = try? await item.load(.stringValue) { info[MPMediaItemPropertyTitle] = v }
            case .commonIdentifierArtist: if let v = try? await item.load(.stringValue) { info[MPMediaItemPropertyArtist] = v }
            case .commonIdentifierAlbumName: if let v = try? await item.load(.stringValue) { info[MPMediaItemPropertyAlbumTitle] = v }
            case .commonIdentifierArtwork:
                if let data = try? await item.load(.dataValue),
                   let art = await BlockingWork.detached(operation: { ArtworkBox(artwork: artwork(from: data)) }).value.artwork {
                    info[MPMediaItemPropertyArtwork] = art
                }
            default: break
            }
        }
        return info
    }

    static func artwork(from data: Data) -> MPMediaItemArtwork? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(
                  source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { return nil }
        let box = UncheckedImage(image: image)
        return MPMediaItemArtwork(boundsSize: CGSize(width: image.width, height: image.height)) { _ in box.platformImage }
    }

    private struct ArtworkBox: @unchecked Sendable { let artwork: MPMediaItemArtwork? }
    private struct UncheckedImage: @unchecked Sendable {
        let image: CGImage
        #if canImport(UIKit)
        var platformImage: UIImage { UIImage(cgImage: image) }
        #else
        var platformImage: NSImage { NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height)) }
        #endif
    }
}

protocol NowPlayingInfoStore: AnyObject {
    var nowPlayingInfo: [String: Any]? { get set }
    var playbackState: MPNowPlayingPlaybackState { get set }
}
extension MPNowPlayingInfoCenter: NowPlayingInfoStore {}

protocol RemoteCommandHandle: AnyObject {
    var isEnabled: Bool { get set }
    func addTarget(handler: @escaping (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus) -> Any
    func removeTarget(_ target: Any?)
}
extension MPRemoteCommand: RemoteCommandHandle {}

protocol RemoteCommandSurface: AnyObject {
    var play: any RemoteCommandHandle { get }
    var pause: any RemoteCommandHandle { get }
    var togglePlayPause: any RemoteCommandHandle { get }
    var skipForward: any RemoteCommandHandle { get }
    var skipBackward: any RemoteCommandHandle { get }
    var changePosition: any RemoteCommandHandle { get }
    var nextTrack: any RemoteCommandHandle { get }
    var previousTrack: any RemoteCommandHandle { get }
    func setSkipInterval(_ seconds: Double)
}

final class SharedRemoteCommandSurface: RemoteCommandSurface {
    private let resolve: () -> MPRemoteCommandCenter
    init(center: MPRemoteCommandCenter? = nil) { resolve = center.map { c in { c } } ?? { .shared() } }
    private var center: MPRemoteCommandCenter { resolve() }
    var nextTrack: any RemoteCommandHandle { center.nextTrackCommand }
    var previousTrack: any RemoteCommandHandle { center.previousTrackCommand }
    var play: any RemoteCommandHandle { center.playCommand }
    var pause: any RemoteCommandHandle { center.pauseCommand }
    var togglePlayPause: any RemoteCommandHandle { center.togglePlayPauseCommand }
    var skipForward: any RemoteCommandHandle { center.skipForwardCommand }
    var skipBackward: any RemoteCommandHandle { center.skipBackwardCommand }
    var changePosition: any RemoteCommandHandle { center.changePlaybackPositionCommand }
    func setSkipInterval(_ seconds: Double) {
        let intervals = [NSNumber(value: seconds)]
        center.skipForwardCommand.preferredIntervals = intervals; center.skipBackwardCommand.preferredIntervals = intervals
    }
}

@MainActor
final class SystemNowPlayingSink: SoftwareNowPlayingSink {
    private let infoCenter: (any NowPlayingInfoStore)?, commands: (any RemoteCommandSurface)?
    private var tokens: [(any RemoteCommandHandle, Any)] = [], trackTokens: [(any RemoteCommandHandle, Any)] = []
    private var priorEnabled: [ObjectIdentifier: (command: any RemoteCommandHandle, enabled: Bool)] = [:]
    private var written: [ObjectIdentifier: Bool] = [:], lastPublished: [String: Any]? = nil
    private var handler: (@MainActor (NowPlayingRemoteCommand) -> Void)?
    private var seekingEnabled = true, tracks = NowPlayingTrackAvailability()

    private final class HandlerBox: @unchecked Sendable {
        weak var sink: SystemNowPlayingSink?
        init(sink: SystemNowPlayingSink) { self.sink = sink }
    }

    init(infoCenter: (any NowPlayingInfoStore)? = MPNowPlayingInfoCenter.default(),
         commands: (any RemoteCommandSurface)? = SharedRemoteCommandSurface()) {
        self.infoCenter = infoCenter; self.commands = commands
    }

    func activate(skipInterval: Double, handler: @escaping @MainActor (NowPlayingRemoteCommand) -> Void) {
        self.handler = handler
        guard let commands else { return }
        commands.setSkipInterval(skipInterval)
        add(commands.play) { _ in .play }; add(commands.pause) { _ in .pause }
        add(commands.togglePlayPause) { _ in .togglePlayPause }
        add(commands.skipForward) { ($0 as? MPSkipIntervalCommandEvent).map { .skip(seconds: $0.interval) } }
        add(commands.skipBackward) { ($0 as? MPSkipIntervalCommandEvent).map { .skip(seconds: -$0.interval) } }
        add(commands.changePosition) { ($0 as? MPChangePlaybackPositionCommandEvent).map { .changePosition(to: $0.positionTime) } }
        applySeekingAndTracks()
    }

    private func add(_ command: any RemoteCommandHandle, toTracks: Bool = false,
                     _ make: @escaping @Sendable (MPRemoteCommandEvent) -> NowPlayingRemoteCommand?) {
        let id = ObjectIdentifier(command)
        if priorEnabled[id] == nil { priorEnabled[id] = (command, command.isEnabled) }
        setEnabled(command, true)
        let box = HandlerBox(sink: self)
        let token = command.addTarget { @Sendable event in
            guard let decoded = make(event) else { return .commandFailed }
            Task { @MainActor in box.sink?.handler?(decoded) }
            return .success
        }
        if toTracks { trackTokens.append((command, token)) } else { tokens.append((command, token)) }
    }

    func setSeekingEnabled(_ enabled: Bool) { seekingEnabled = enabled; applySeekingAndTracks() }

    func setTrackCommands(_ tracks: NowPlayingTrackAvailability) {
        self.tracks = tracks
        guard let commands, handler != nil else { return }
        if tracks.any, trackTokens.isEmpty {
            add(commands.nextTrack, toTracks: true) { _ in .nextTrack }
            add(commands.previousTrack, toTracks: true) { _ in .previousTrack }
        } else if !tracks.any, !trackTokens.isEmpty { release(&trackTokens) }
        applySeekingAndTracks()
    }

    private func applySeekingAndTracks() {
        guard let commands, handler != nil else { return }
        let skip = seekingEnabled && !tracks.any
        setEnabled(commands.skipForward, skip); setEnabled(commands.skipBackward, skip)
        setEnabled(commands.changePosition, seekingEnabled)
        if !trackTokens.isEmpty { setEnabled(commands.nextTrack, tracks.next); setEnabled(commands.previousTrack, tracks.previous) }
    }

    private func setEnabled(_ command: any RemoteCommandHandle, _ enabled: Bool) {
        command.isEnabled = enabled; written[ObjectIdentifier(command)] = enabled
    }

    private func release(_ list: inout [(any RemoteCommandHandle, Any)]) {
        for (command, token) in list {
            command.removeTarget(token)
            let id = ObjectIdentifier(command)
            if let prior = priorEnabled.removeValue(forKey: id), written[id] == command.isEnabled { command.isEnabled = prior.enabled }
            written.removeValue(forKey: id)
        }
        list.removeAll()
    }

    func publish(info: [String: Any]?, playbackState: MPNowPlayingPlaybackState) {
        guard let infoCenter else { return }
        lastPublished = info; infoCenter.nowPlayingInfo = info; infoCenter.playbackState = playbackState
    }

    func deactivate(clearCard: Bool) {
        release(&tokens); release(&trackTokens); handler = nil; if clearCard { self.clearCard() }
    }

    func clearCard() {
        if let infoCenter, let last = lastPublished, Self.sameCard(infoCenter.nowPlayingInfo, last) {
            infoCenter.nowPlayingInfo = nil; infoCenter.playbackState = .stopped
        }
        lastPublished = nil
    }

    static func sameCard(_ held: [String: Any]?, _ ours: [String: Any]) -> Bool {
        guard let held,
              let heldElapsed = held[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double,
              let ourElapsed = ours[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double
        else { return false }
        return heldElapsed == ourElapsed
            && held[MPNowPlayingInfoPropertyPlaybackRate] as? Double == ours[MPNowPlayingInfoPropertyPlaybackRate] as? Double
            && held[MPMediaItemPropertyTitle] as? String == ours[MPMediaItemPropertyTitle] as? String
            && held[MPMediaItemPropertyPlaybackDuration] as? Double == ours[MPMediaItemPropertyPlaybackDuration] as? Double
    }
}
