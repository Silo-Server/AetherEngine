import Foundation

/// How TrueHD Atmos or DTS:X object audio is rendered and delivered on OS 26+ when its package trait is enabled.
public enum ObjectAudioRendering: Equatable, Sendable {
    case off
    case render(SpatialSpeakerLayout)
    case apac(SpatialSpeakerLayout)
    case lpcm(SpatialSpeakerLayout)

    static let sampleRate = 48_000

    static var isAvailable: Bool {
        if #available(macOS 26.0, iOS 26.0, tvOS 26.0, visionOS 26.0, *) { return true }
        return false
    }

    var layout: SpatialSpeakerLayout? {
        switch self {
        case .off: nil
        case .render(let l), .apac(let l), .lpcm(let l): l
        }
    }

    func bedFormat(routeFormat: @autoclosure () -> SpatialBedFormat) -> SpatialBedFormat? {
        switch self {
        case .off: return nil
        case .render: return routeFormat()
        case .apac: return .apac
        case .lpcm: return .lpcm
        }
    }
}
