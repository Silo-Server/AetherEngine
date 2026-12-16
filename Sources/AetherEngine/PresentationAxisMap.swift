import Foundation
import os

/// Piecewise-constant map between the native path's source PTS axis and muxed item axis (`source = item + shift`, #260).
public struct PresentationAxisMap: Sendable, Equatable {

    public struct Seam: Sendable, Equatable {
        public let itemSeconds: Double
        public let shiftSeconds: Double

        public init(itemSeconds: Double, shiftSeconds: Double) {
            self.itemSeconds = itemSeconds
            self.shiftSeconds = shiftSeconds
        }
    }

    public private(set) var seams: [Seam]
    public static let maxSeams = 64

    public init(seams: [Seam] = []) { self.seams = seams }
    public var isEmpty: Bool { seams.isEmpty }

    public func shiftSeconds(atItemSeconds seconds: Double) -> Double? {
        seams.last(where: { seconds >= $0.itemSeconds })?.shiftSeconds
    }

    public func sourceSeconds(forItemSeconds seconds: Double) -> Double? {
        shiftSeconds(atItemSeconds: seconds).map { seconds + $0 }
    }

    public func itemSeconds(forSourceSeconds seconds: Double) -> Double? {
        seams.last(where: { seconds - $0.shiftSeconds >= $0.itemSeconds }).map { seconds - $0.shiftSeconds }
    }

    public static func anchored(shiftSeconds: Double) -> PresentationAxisMap {
        PresentationAxisMap(seams: [Seam(itemSeconds: -.infinity, shiftSeconds: shiftSeconds)])
    }

    public mutating func appendSeam(shiftSeconds: Double, activatingAtItemSeconds itemSeconds: Double) {
        seams.removeAll(where: { $0.itemSeconds >= itemSeconds })
        seams.append(Seam(itemSeconds: seams.isEmpty ? -.infinity : itemSeconds, shiftSeconds: shiftSeconds))
        if seams.count > Self.maxSeams {
            seams.removeFirst(seams.count - Self.maxSeams)
            seams[0] = Seam(itemSeconds: -.infinity, shiftSeconds: seams[0].shiftSeconds)
        }
    }
}

/// Thread-safe mirror allowing off-main consumers to read the engine's current `PresentationAxisMap`.
final class AtomicPresentationAxisMap: Sendable {
    private let state: OSAllocatedUnfairLock<PresentationAxisMap>
    init(_ initial: PresentationAxisMap = PresentationAxisMap()) { state = OSAllocatedUnfairLock(initialState: initial) }
    func get() -> PresentationAxisMap { state.withLock { $0 } }
    func set(_ newValue: PresentationAxisMap) { state.withLock { $0 = newValue } }
}

/// Conversions between source-PTS and 0-based display time axes (AE#105).
enum PresentationAxis {
    static func display(sourcePTS: Double, origin: Double) -> Double { sourcePTS - origin }
    static func source(displayTime: Double, origin: Double) -> Double { displayTime + origin }

    static func containerChapterOrigin(
        backend: PlaybackBackend, formatStartSeconds: Double, sourceStartOrigin: Double,
        softwareClockZero: Double? = nil, isLive: Bool
    ) -> Double {
        if isLive, backend == .native || backend == .software { return 0 }
        switch backend {
        case .native: return Swift.max(0, formatStartSeconds)
        case .software: return softwareClockZero ?? SWClockAnchorPolicy.resumeSessionZero(sourceOriginSeconds: sourceStartOrigin)
        default: return 0
        }
    }

    static func discChapterSeekTarget(
        chapterStart: Double, backend: PlaybackBackend, sourceStartSeconds: Double,
        playlistShiftSeconds: Double, softwareClockZero: Double?
    ) -> Double {
        let base: Double
        switch backend {
        case .software:
            base = sourceStartSeconds - (softwareClockZero ?? SWClockAnchorPolicy.resumeSessionZero(sourceOriginSeconds: sourceStartSeconds))
        case .native: base = 0
        default: base = playlistShiftSeconds
        }
        return Swift.max(0, chapterStart + base)
    }
}

/// Determines which source PTS maps to display-0 across producer shift publications (AE#105, AE#270).
enum PresentationOriginPolicy {
    static func origin(latched: Double?, publishedShift: Double, isLive: Bool, isDisc: Bool) -> Double {
        if isLive { return 0 }
        if isDisc { return publishedShift }
        return latched ?? publishedShift
    }
}
