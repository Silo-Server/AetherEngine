import AudioToolbox
import Foundation
import AetherLibavutil

/// Speaker bed layout object audio is rendered into, in CoreAudio `kAudioChannelLayoutTag_Atmos_*` channel order.
public enum SpatialSpeakerLayout: String, Sendable, CaseIterable, Codable {
    case l512 = "5.1.2"
    case l514 = "5.1.4"
    case l712 = "7.1.2"
    case l714 = "7.1.4"
    case l916 = "9.1.6"

    public var speakers: [SpatialSpeaker] {
        switch self {
        case .l512: [.left, .right, .center, .lfe, .surroundLeft, .surroundRight, .topMiddleLeft, .topMiddleRight]
        case .l514: [.left, .right, .center, .lfe, .surroundLeft, .surroundRight, .topFrontLeft, .topFrontRight, .topRearLeft, .topRearRight]
        case .l712: [.left, .right, .center, .lfe, .sideLeft, .sideRight, .rearLeft, .rearRight, .topMiddleLeft, .topMiddleRight]
        case .l714: [.left, .right, .center, .lfe, .sideLeft, .sideRight, .rearLeft, .rearRight, .topFrontLeft, .topFrontRight, .topRearLeft, .topRearRight]
        case .l916: [.left, .right, .center, .lfe, .sideLeft, .sideRight, .rearLeft, .rearRight, .wideLeft, .wideRight,
                     .topFrontLeft, .topFrontRight, .topMiddleLeft, .topMiddleRight, .topRearLeft, .topRearRight]
        }
    }

    public var channelCount: Int { speakers.count }
    var carriesDTSXOneToOne: Bool { self == .l714 || self == .l916 }
    var dtsxBed: SpatialSpeakerLayout { carriesDTSXOneToOne ? self : .l714 }

    public var channelLayoutTag: AudioChannelLayoutTag {
        switch self {
        case .l512: kAudioChannelLayoutTag_Atmos_5_1_2
        case .l514: kAudioChannelLayoutTag_Atmos_5_1_4
        case .l712: kAudioChannelLayoutTag_Atmos_7_1_2
        case .l714: kAudioChannelLayoutTag_Atmos_7_1_4
        case .l916: kAudioChannelLayoutTag_Atmos_9_1_6
        }
    }

    public var lfeIndex: Int { speakers.firstIndex(of: .lfe)! }
}

/// Loudspeaker position in the allocentric unit room cube (TS 103 448).
public enum SpatialSpeaker: String, Sendable, CaseIterable {
    case left, right, center, lfe
    case surroundLeft, surroundRight, sideLeft, sideRight, rearLeft, rearRight, wideLeft, wideRight
    case topFrontLeft, topFrontRight, topMiddleLeft, topMiddleRight, topRearLeft, topRearRight

    private var spec: (SIMD3<Float>, AudioChannelLabel, AVChannel) {
        switch self {
        case .left:           (SIMD3(0, 0, 0),       kAudioChannelLabel_Left,                 AV_CHAN_FRONT_LEFT)
        case .right:          (SIMD3(1, 0, 0),       kAudioChannelLabel_Right,                AV_CHAN_FRONT_RIGHT)
        case .center:         (SIMD3(0.5, 0, 0),     kAudioChannelLabel_Center,               AV_CHAN_FRONT_CENTER)
        case .lfe:            (SIMD3(0.5, 0, 0),     kAudioChannelLabel_LFEScreen,            AV_CHAN_LOW_FREQUENCY)
        case .surroundLeft, .sideLeft:   (SIMD3(0, 0.5, 0),   kAudioChannelLabel_LeftSurround,  AV_CHAN_SIDE_LEFT)
        case .surroundRight, .sideRight: (SIMD3(1, 0.5, 0),   kAudioChannelLabel_RightSurround, AV_CHAN_SIDE_RIGHT)
        case .rearLeft:       (SIMD3(0, 1, 0),       kAudioChannelLabel_RearSurroundLeft,     AV_CHAN_BACK_LEFT)
        case .rearRight:      (SIMD3(1, 1, 0),       kAudioChannelLabel_RearSurroundRight,    AV_CHAN_BACK_RIGHT)
        case .wideLeft:       (SIMD3(0, 0.25, 0),    kAudioChannelLabel_LeftWide,             AV_CHAN_WIDE_LEFT)
        case .wideRight:      (SIMD3(1, 0.25, 0),    kAudioChannelLabel_RightWide,            AV_CHAN_WIDE_RIGHT)
        case .topFrontLeft:   (SIMD3(0.25, 0.25, 1), kAudioChannelLabel_VerticalHeightLeft,   AV_CHAN_TOP_FRONT_LEFT)
        case .topFrontRight:  (SIMD3(0.75, 0.25, 1), kAudioChannelLabel_VerticalHeightRight,  AV_CHAN_TOP_FRONT_RIGHT)
        case .topMiddleLeft:  (SIMD3(0.25, 0.5, 1),  kAudioChannelLabel_LeftTopMiddle,        AV_CHAN_TOP_SIDE_LEFT)
        case .topMiddleRight: (SIMD3(0.75, 0.5, 1),  kAudioChannelLabel_RightTopMiddle,       AV_CHAN_TOP_SIDE_RIGHT)
        case .topRearLeft:    (SIMD3(0.25, 0.75, 1), kAudioChannelLabel_LeftTopRear,          AV_CHAN_TOP_BACK_LEFT)
        case .topRearRight:   (SIMD3(0.75, 0.75, 1), kAudioChannelLabel_RightTopRear,         AV_CHAN_TOP_BACK_RIGHT)
        }
    }

    var position: SIMD3<Float> { spec.0 }
    var isLFE: Bool { self == .lfe }
    var isHeight: Bool { spec.0.z > 0 }
    var channelLabel: AudioChannelLabel { spec.1 }
    var avChannel: AVChannel { spec.2 }
}
