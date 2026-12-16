import Foundation
import QuartzCore
import AVFoundation

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Surface the engine holds a picture on across an in-place item swap (AE#711 follow-up).
@MainActor
protocol HeldStillSurface: AnyObject {
    func showStill(_ frame: CVPixelBuffer, gravity: AVLayerVideoGravity, isHDR: Bool) -> Bool
    func showCompositorStill(file: URL, pastFirstFrameBy offset: Double, gravity: AVLayerVideoGravity,
                             budgetSeconds: Double, deletesFileOnClear: Bool) async -> Bool
    func clearStill()
    var isHoldingStill: Bool { get }
}

/// Presents a single held frame via `AVSampleBufferDisplayLayer` (preserving HDR attachments) or
/// a muted `AVPlayerLayer` for compositor-coloured DV P5/P10.0 stills.
@MainActor
final class HeldStillPresenter {
    enum Mount { case sublayer(of: CALayer?, bounds: CGRect), subview(of: PlatformBaseView) }

    private(set) var layer: AVSampleBufferDisplayLayer?, playerLayer: AVPlayerLayer?
    private var player: AVPlayer?, mountedView: PlatformBaseView?, ownedFile: URL?
    var isShowing: Bool { layer != nil || playerLayer != nil }
    var mountedStillView: PlatformBaseView? { mountedView }

    static func makeMutedPlayer() -> AVPlayer {
        let p = AVPlayer(); p.isMuted = true; p.actionAtItemEnd = .pause
        #if os(iOS) || os(tvOS)
        p.allowsExternalPlayback = false; p.preventsDisplaySleepDuringVideoPlayback = false
        #endif
        return p
    }

    func show(file: URL, pastFirstFrameBy offset: Double, gravity: AVLayerVideoGravity,
              mount: Mount, budgetSeconds: Double, deletesFileOnClear: Bool = false) async -> Bool {
        clear()
        if deletesFileOnClear { ownedFile = file }
        let player = Self.makeMutedPlayer(), item = AVPlayerItem(url: file)
        player.replaceCurrentItem(with: item)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        guard let still: AVPlayerLayer = mountLayer(mount, make: AVPlayerLayer.init) else { CATransaction.commit(); clear(); return false }
        still.player = player; still.videoGravity = gravity; setVisible(false, still)
        CATransaction.commit()
        self.player = player; playerLayer = still

        let deadline = ContinuousClock.now + .seconds(budgetSeconds)
        func waitFor(_ condition: () -> Bool) async -> Bool {
            while !condition() {
                guard item.status != .failed, ContinuousClock.now < deadline,
                      await DisplayCriteriaController.gateTick(milliseconds: 4, isCurrent: { playerLayer === still }) else { return false }
            }
            return playerLayer === still
        }
        guard await waitFor({ item.status == .readyToPlay }) else { abandon(still); return false }
        let track = try? await item.asset.loadTracks(withMediaType: .video).first
        let first = (try? await track?.load(.timeRange))?.start ?? .zero
        guard playerLayer === still else { return false }
        let target = CMTimeAdd(first.isNumeric ? first : .zero, CMTime(seconds: max(0, offset), preferredTimescale: 90_000))
        guard await player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero),
              await waitFor({ still.isReadyForDisplay }) else { abandon(still); return false }
        CATransaction.begin(); CATransaction.setDisableActions(true); setVisible(true, still); CATransaction.commit()
        return true
    }

    private func abandon(_ still: AVPlayerLayer) { if playerLayer === still { clear() } }
    func show(_ frame: CVPixelBuffer, gravity: AVLayerVideoGravity, isHDR: Bool, mount: Mount) -> Bool {
        clear(); guard let sample = Self.sample(frame) else { return false }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        guard let still: AVSampleBufferDisplayLayer = mountLayer(mount, make: AVSampleBufferDisplayLayer.init) else { CATransaction.commit(); return false }
        still.videoGravity = gravity
        if #available(tvOS 26.0, iOS 26.0, macOS 26.0, visionOS 26.0, *) { still.preferredDynamicRange = isHDR ? .high : .standard }
        else {
            #if os(iOS) || os(macOS)
            still.wantsExtendedDynamicRangeContent = isHDR
            #endif
        }
        still.sampleBufferRenderer.enqueue(sample); layer = still; CATransaction.commit(); return true
    }
    func clear() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if let view = mountedView { view.removeFromSuperview(); mountedView = nil }
        else { playerLayer?.removeFromSuperlayer(); layer?.removeFromSuperlayer() }
        CATransaction.commit()
        if playerLayer != nil { player?.replaceCurrentItem(with: nil); player = nil; playerLayer = nil }
        layer?.sampleBufferRenderer.flush(); layer = nil
        if let file = ownedFile { ownedFile = nil; try? FileManager.default.removeItem(at: file) }
    }
    private func setVisible(_ visible: Bool, _ still: CALayer) {
        guard let view = mountedView else { still.opacity = visible ? 1 : 0; return }
        #if canImport(UIKit)
        view.alpha = visible ? 1 : 0
        #else
        view.alphaValue = visible ? 1 : 0
        #endif
    }
    func layout(_ bounds: CGRect) { guard mountedView == nil else { return }; layer?.frame = bounds; playerLayer?.frame = bounds }
    private func mountLayer<L: CALayer>(_ mount: Mount, make: () -> L) -> L? {
        switch mount {
        case .sublayer(let host, let bounds):
            guard let host else { return nil }
            let still = make(); host.addSublayer(still); still.frame = bounds; return still
        case .subview(let parent):
            #if canImport(UIKit)
            let view: UIView = L.self == AVPlayerLayer.self ? PlayerStillView(frame: parent.bounds) : SampleStillView(frame: parent.bounds)
            guard let still = view.layer as? L else { return nil }
            view.isUserInteractionEnabled = false; view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            #else
            let still = make(), view = LayerBackedStillView(frame: parent.bounds, backing: still)
            view.autoresizingMask = [.width, .height]
            #endif
            parent.addSubview(view); mountedView = view; return still
        }
    }

    private static func sample(_ frame: CVPixelBuffer) -> CMSampleBuffer? {
        var desc: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: frame, formatDescriptionOut: &desc) == noErr, let desc else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: frame, formatDescription: desc,
                                                       sampleTiming: &timing, sampleBufferOut: &sample) == noErr, let sample else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }
}

#if canImport(UIKit)
private final class SampleStillView: UIView { override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self } }
private final class PlayerStillView: UIView { override class var layerClass: AnyClass { AVPlayerLayer.self } }
#elseif canImport(AppKit)
private final class LayerBackedStillView: NSView {
    private let backing: CALayer
    init(frame: NSRect, backing: CALayer) { self.backing = backing; super.init(frame: frame); wantsLayer = true }
    required init?(coder: NSCoder) { return nil }
    override func makeBackingLayer() -> CALayer { backing }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
#endif

/// Transparent surface for holding a picture across AVKit item swaps (`bindStillView(_:)`) or
/// episode handoffs (`holdOutgoingPicture(on:)`, AE#1113).
@MainActor
public final class AetherStillView: PlatformBaseView, HeldStillSurface {
    public var videoGravity: AVLayerVideoGravity = .resizeAspect
    private let presenter = HeldStillPresenter()

    #if canImport(UIKit)
    public override init(frame: CGRect) { super.init(frame: frame); backgroundColor = .clear; isUserInteractionEnabled = false }
    public required init?(coder: NSCoder) { super.init(coder: coder); backgroundColor = .clear; isUserInteractionEnabled = false }
    #elseif canImport(AppKit)
    public override init(frame frameRect: NSRect) { super.init(frame: frameRect); wantsLayer = true }
    public required init?(coder: NSCoder) { super.init(coder: coder); wantsLayer = true }
    #endif

    func showStill(_ frame: CVPixelBuffer, gravity: AVLayerVideoGravity, isHDR: Bool) -> Bool {
        presenter.show(frame, gravity: videoGravity, isHDR: isHDR, mount: .subview(of: self))
    }
    func showCompositorStill(file: URL, pastFirstFrameBy offset: Double, gravity: AVLayerVideoGravity,
                             budgetSeconds: Double, deletesFileOnClear: Bool) async -> Bool {
        await presenter.show(file: file, pastFirstFrameBy: offset, gravity: videoGravity,
                             mount: .subview(of: self), budgetSeconds: budgetSeconds, deletesFileOnClear: deletesFileOnClear)
    }
    func clearStill() { presenter.clear() }
    var isHoldingStill: Bool { presenter.isShowing }
    var heldStillMountView: PlatformBaseView? { presenter.mountedStillView }
}

/// Compositor-backed scrub preview surface for DV Profile 5 and AV1 Profile 10.0.
@MainActor
public final class AetherScrubPreviewView: PlatformBaseView {
    public var videoGravity: AVLayerVideoGravity = .resizeAspect {
        didSet { for layer in playerLayers { layer.videoGravity = videoGravity } }
    }
    private let players = [HeldStillPresenter.makeMutedPlayer(), HeldStillPresenter.makeMutedPlayer()]
    private lazy var playerLayers: [AVPlayerLayer] = players.map { AVPlayerLayer(player: $0) }
    private var front = 0, request = 0, shownURL: URL?

    #if canImport(UIKit)
    public override init(frame: CGRect) { super.init(frame: frame); setUp() }
    public required init?(coder: NSCoder) { super.init(coder: coder); setUp() }
    public override func layoutSubviews() { super.layoutSubviews(); layoutPlayerLayers() }
    #elseif canImport(AppKit)
    public override init(frame frameRect: NSRect) { super.init(frame: frameRect); wantsLayer = true; setUp() }
    public required init?(coder: NSCoder) { super.init(coder: coder); wantsLayer = true; setUp() }
    public override func layout() { super.layout(); layoutPlayerLayers() }
    #endif

    private func setUp() {
        #if canImport(UIKit)
        backgroundColor = .clear; isUserInteractionEnabled = false
        #endif
        let host: CALayer? = layer
        for layer in playerLayers { layer.videoGravity = videoGravity; layer.opacity = 0; host?.addSublayer(layer) }
    }
    private func layoutPlayerLayers() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for layer in playerLayers { layer.frame = bounds }; CATransaction.commit()
    }
    public func clear() {
        request &+= 1; shownURL = nil
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for (p, l) in zip(players, playerLayers) { p.replaceCurrentItem(with: nil); l.opacity = 0 }
        CATransaction.commit()
    }
    func present(_ url: URL, budget: Duration = .seconds(2)) async -> Bool {
        if url == shownURL { return true }
        request &+= 1
        let mine = request, back = 1 - front, item = AVPlayerItem(url: url)
        players[back].replaceCurrentItem(with: item)
        let deadline = ContinuousClock.now + budget
        while !(item.status == .readyToPlay && playerLayers[back].isReadyForDisplay) {
            guard item.status != .failed, ContinuousClock.now < deadline,
                  await DisplayCriteriaController.gateTick(milliseconds: 4, isCurrent: { true }) else {
                if mine == request { players[back].replaceCurrentItem(with: nil) }; return false
            }
            guard mine == request else { return false }
        }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        playerLayers[back].opacity = 1; playerLayers[front].opacity = 0
        CATransaction.commit()
        players[front].replaceCurrentItem(with: nil); front = back; shownURL = url
        return true
    }
}
