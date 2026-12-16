import Foundation
import QuartzCore
import AVFoundation

#if canImport(UIKit)
import UIKit
import SwiftUI
public typealias PlatformBaseView = UIView
#elseif canImport(AppKit)
import AppKit
import SwiftUI
public typealias PlatformBaseView = NSView
#endif

/// Single render surface owned by AetherEngine. Hosts whichever `CALayer` (`AVPlayerLayer` or
/// `AVSampleBufferDisplayLayer`) is active for the current source across path switches.
@MainActor
public final class AetherPlayerView: PlatformBaseView, HeldStillSurface {
    private var hostedLayer: CALayer?, overlayLayer: CALayer?
    private let presenter = HeldStillPresenter()
    private var stillLayer: CALayer? { presenter.layer ?? presenter.playerLayer }
    weak var bindingEngine: AetherEngine?

    private var pictureFit: CGSize?, pictureArea: CGSize?, clipsBeforeFit: Bool?
    private var fillArea: CGRect?, fillScaling: PictureScaling = .cover, fillSoftwareSize: CGSize?
    private var videoRectObservation: NSKeyValueObservation?

    #if canImport(UIKit)
    public override init(frame: CGRect) { super.init(frame: frame); commonInit() }
    public required init?(coder: NSCoder) { super.init(coder: coder); commonInit() }
    public override func layoutSubviews() { super.layoutSubviews(); applyLayerFrame() }
    #elseif canImport(AppKit)
    public override init(frame frameRect: NSRect) { super.init(frame: frameRect); commonInit() }
    public required init?(coder: NSCoder) { super.init(coder: coder); commonInit() }
    public override func layout() { super.layout(); applyLayerFrame() }
    #endif

    private func commonInit() {
        #if canImport(UIKit)
        backgroundColor = .black
        #elseif canImport(AppKit)
        wantsLayer = true; layer?.backgroundColor = CGColor.black
        #endif
    }

    private var hostLayer: CALayer? { layer }
    func setPictureFit(_ size: CGSize?) { guard pictureFit != size else { return }; pictureFit = size; syncPictureLayout() }
    func setPictureArea(_ size: CGSize?) {
        let valid = size.flatMap { $0.width > 0 && $0.height > 0 ? $0 : nil }
        guard pictureArea != valid else { return }; pictureArea = valid; syncPictureLayout()
    }
    private func syncPictureLayout() {
        #if canImport(AppKit)
        hostedLayer?.autoresizingMask = layerAutoresizing
        #endif
        updateClipping(); applyLayerFrame()
    }
    func setFill(area: CGRect?, scaling: PictureScaling, softwarePresentationSize: CGSize?, animated: Bool) {
        fillArea = area; fillScaling = scaling; fillSoftwareSize = softwarePresentationSize
        updateClipping(); applyFillTransform(animated: animated)
    }
    private var fillTransform: CGAffineTransform? {
        guard let area = fillArea, pictureFit == nil, pictureArea == nil else { return .identity }
        let size = bounds.size, plane: CGRect?
        if let player = hostedLayer as? AVPlayerLayer { plane = player.videoRect.isEmpty ? nil : player.videoRect }
        else if let sw = fillSoftwareSize { plane = PictureFillGeometry.fitPlane(presentationSize: sw, bounds: size) }
        else { plane = nil }
        return plane.map { PictureFillGeometry.transform(plane: $0, area: area, bounds: size, scaling: fillScaling) }
    }

    private func applyFillTransform(animated: Bool, following resize: CABasicAnimation? = nil) {
        guard let host = hostLayer, let transform = fillTransform else { return }
        #if canImport(UIKit)
        let yUp = false
        #elseif canImport(AppKit)
        let yUp = !isFlipped
        #endif
        let target = CATransform3DMakeAffineTransform(
            PictureFillGeometry.sublayerTransform(transform, bounds: host.bounds, anchorPoint: host.anchorPoint, yUp: yUp))
        guard !CATransform3DEqualToTransform(host.sublayerTransform, target) else { return }
        CATransaction.begin()
        if animated {
            let a = CABasicAnimation(keyPath: "sublayerTransform")
            a.fromValue = NSValue(caTransform3D: host.presentation()?.sublayerTransform ?? host.sublayerTransform)
            a.toValue = NSValue(caTransform3D: target); a.duration = 0.35
            a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            host.add(a, forKey: "aether.fill")
        } else if let resize {
            let from = host.presentation()?.sublayerTransform ?? host.sublayerTransform
            host.add(ResizeFollow.animation(keyPath: "sublayerTransform", from: NSValue(caTransform3D: from),
                                            to: NSValue(caTransform3D: target), template: resize), forKey: "aether.fill")
        } else { host.removeAnimation(forKey: "aether.fill") }
        CATransaction.setDisableActions(true); host.sublayerTransform = target
        CATransaction.commit()
    }

    private func observeVideoRect(of layer: CALayer) {
        videoRectObservation = nil
        guard let player = layer as? AVPlayerLayer else { return }
        // AE#998: never pass .new/.old to KVO observe.
        videoRectObservation = player.observe(\.videoRect, options: []) { [weak self] _, _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    #if canImport(UIKit)
                    let resize = ResizeFollow.template(on: self.layer).flatMap { ResizeFollow.remainder(of: $0, on: self.layer) }
                    #else
                    let resize: CABasicAnimation? = nil
                    #endif
                    self.applyFillTransform(animated: false, following: resize)
                }
            }
        }
    }

    func refreshHostedLayerFrame() { updateClipping(); applyLayerFrame() }
    #if canImport(AppKit)
    private var layerAutoresizing: CAAutoresizingMask {
        pictureArea != nil ? [] : pictureFit == nil
            ? [.layerWidthSizable, .layerHeightSizable] : [.layerMinXMargin, .layerMaxXMargin, .layerMinYMargin, .layerMaxYMargin]
    }
    #endif
    private var wantsClipping: Bool {
        if fillArea != nil { return true }
        guard let sample = hostedLayer as? AVSampleBufferDisplayLayer else { return false }
        return pictureArea != nil || (pictureFit != nil && sample.videoGravity == .resizeAspectFill)
    }
    private func updateClipping() {
        #if canImport(UIKit)
        let current = clipsToBounds
        #elseif canImport(AppKit)
        let current = layer?.masksToBounds ?? false
        #endif
        var target = current
        if wantsClipping { if clipsBeforeFit == nil { clipsBeforeFit = current }; target = true }
        else if let saved = clipsBeforeFit { clipsBeforeFit = nil; target = saved }
        guard target != current else { return }
        #if canImport(UIKit)
        clipsToBounds = target
        #elseif canImport(AppKit)
        layer?.masksToBounds = target
        #endif
    }
    nonisolated static func hostedFrame(in bounds: CGRect, fitting content: CGSize?, gravity: AVLayerVideoGravity = .resizeAspect) -> CGRect {
        guard let content, content.width > 0, content.height > 0, bounds.width > 0, bounds.height > 0 else { return bounds }
        let rx = bounds.width / content.width, ry = bounds.height / content.height
        let s = gravity == .resizeAspectFill ? max(rx, ry) : min(rx, ry), w = content.width * s, h = content.height * s
        return CGRect(x: bounds.midX - w / 2, y: bounds.midY - h / 2, width: w, height: h)
    }
    nonisolated static func pictureAreaFrame(_ area: CGSize) -> CGRect { CGRect(origin: .zero, size: area) }
    private var hostedFrame: CGRect {
        guard let sample = hostedLayer as? AVSampleBufferDisplayLayer else { return bounds }
        return pictureArea.map(Self.pictureAreaFrame) ?? Self.hostedFrame(in: bounds, fitting: pictureFit, gravity: sample.videoGravity)
    }
    private func applyLayerFrame() {
        guard hostedLayer != nil || stillLayer != nil else { return }
        #if canImport(UIKit)
        let resize = ResizeFollow.template(on: layer)
        let followed: [CALayer] = resize == nil ? [] : [hostedLayer, overlayLayer, presenter.layer, presenter.playerLayer].compactMap { $0 }
        let before = followed.map(\.frame)
        #else
        let resize: CABasicAnimation? = nil
        #endif
        CATransaction.begin(); CATransaction.setDisableActions(true)
        hostedLayer?.frame = hostedFrame; overlayLayer?.frame = bounds; presenter.layout(bounds)
        #if canImport(UIKit)
        if let resize { for (sub, old) in zip(followed, before) { ResizeFollow.follow(sub, from: old, to: sub.frame, template: resize) } }
        #endif
        CATransaction.commit()
        applyFillTransform(animated: false, following: resize)
    }

    private func insertBelowStill(_ sublayer: CALayer) {
        if let still = stillLayer { hostLayer?.insertSublayer(sublayer, below: still) } else { hostLayer?.addSublayer(sublayer) }
    }

    func attach(_ layer: CALayer) {
        if hostedLayer === layer { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if let hosted = hostedLayer, hosted.superlayer === hostLayer { hosted.removeFromSuperlayer() }
        insertBelowStill(layer); hostedLayer = layer
        #if canImport(AppKit)
        layer.autoresizingMask = layerAutoresizing
        #endif
        updateClipping(); layer.frame = hostedFrame
        CATransaction.commit()
        observeVideoRect(of: layer); applyFillTransform(animated: false)
    }

    func attachOverlay(_ layer: CALayer?) {
        if overlayLayer === layer { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if let old = overlayLayer, old.superlayer === hostLayer { old.removeFromSuperlayer() }
        overlayLayer = layer
        if let layer {
            insertBelowStill(layer)
            #if canImport(AppKit)
            layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
            #endif
            layer.frame = bounds
        }
        CATransaction.commit()
    }

    func detach() {
        clearStill(); attachOverlay(nil)
        pictureFit = nil; pictureArea = nil; fillArea = nil; fillScaling = .cover
        fillSoftwareSize = nil; videoRectObservation = nil
        applyFillTransform(animated: false); updateClipping()
        guard let hosted = hostedLayer else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if hosted.superlayer === hostLayer { hosted.removeFromSuperlayer() }
        hostedLayer = nil; updateClipping()
        CATransaction.commit()
    }

    @discardableResult func showStill(_ frame: CVPixelBuffer, gravity: AVLayerVideoGravity, isHDR: Bool) -> Bool {
        presenter.show(frame, gravity: gravity, isHDR: isHDR, mount: .sublayer(of: hostLayer, bounds: bounds))
    }
    func showCompositorStill(file: URL, pastFirstFrameBy offset: Double, gravity: AVLayerVideoGravity,
                             budgetSeconds: Double, deletesFileOnClear: Bool) async -> Bool {
        await presenter.show(file: file, pastFirstFrameBy: offset, gravity: gravity,
                             mount: .sublayer(of: hostLayer, bounds: bounds), budgetSeconds: budgetSeconds, deletesFileOnClear: deletesFileOnClear)
    }
    func clearStill() { presenter.clear() }
    var isHoldingStill: Bool { presenter.isShowing }
}

/// SwiftUI surface for embedding AetherEngine playback.
@preconcurrency @MainActor
public struct AetherPlayerSurface {
    private let engine: AetherEngine
    public init(engine: AetherEngine) { self.engine = engine }
}
#if canImport(UIKit)
extension AetherPlayerSurface: UIViewRepresentable {
    public func makeUIView(context: Context) -> AetherPlayerView { let v = AetherPlayerView(); engine.bind(view: v); return v }
    public func updateUIView(_ uiView: AetherPlayerView, context: Context) { engine.bind(view: uiView) }
    public static func dismantleUIView(_ uiView: AetherPlayerView, coordinator: ()) { MainActor.assumeIsolated { uiView.bindingEngine?.unbind(view: uiView) } }
}
#elseif canImport(AppKit)
extension AetherPlayerSurface: NSViewRepresentable {
    public func makeNSView(context: Context) -> AetherPlayerView { let v = AetherPlayerView(); engine.bind(view: v); return v }
    public func updateNSView(_ nsView: AetherPlayerView, context: Context) { engine.bind(view: nsView) }
    public static func dismantleNSView(_ nsView: AetherPlayerView, coordinator: ()) { MainActor.assumeIsolated { nsView.bindingEngine?.unbind(view: nsView) } }
}
#endif

/// How a detected picture area meets the view: `.cover` fills both axes, `.fit` touches one axis (Sodalite#118, #271).
public enum PictureScaling: String, Sendable, Hashable { case cover, fit }

/// Zoom transforms for Fill/Fit when a picture does not fill its coded raster (Sodalite#118, #271).
public enum PictureFillGeometry {
    public static let noChangeScale: CGFloat = 1.01
    public static func fitPlane(presentationSize: CGSize, bounds: CGSize) -> CGRect? {
        guard presentationSize.width > 0, presentationSize.height > 0, bounds.width > 0, bounds.height > 0 else { return nil }
        let s = min(bounds.width / presentationSize.width, bounds.height / presentationSize.height)
        let w = presentationSize.width * s, h = presentationSize.height * s
        return CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
    }
    public static func coverTransform(presentationSize: CGSize, area: CGRect, bounds: CGSize) -> CGAffineTransform {
        transform(presentationSize: presentationSize, area: area, bounds: bounds, scaling: .cover)
    }
    public static func coverTransform(plane: CGRect, area: CGRect, bounds: CGSize) -> CGAffineTransform {
        transform(plane: plane, area: area, bounds: bounds, scaling: .cover)
    }
    public static func transform(presentationSize: CGSize, area: CGRect, bounds: CGSize, scaling: PictureScaling) -> CGAffineTransform {
        fitPlane(presentationSize: presentationSize, bounds: bounds).map { transform(plane: $0, area: area, bounds: bounds, scaling: scaling) } ?? .identity
    }
    public static func transform(plane: CGRect, area: CGRect, bounds: CGSize, scaling: PictureScaling) -> CGAffineTransform {
        guard plane.width > 0, plane.height > 0, area.width > 0, area.height > 0, bounds.width > 0, bounds.height > 0 else { return .identity }
        let r = CGRect(x: plane.minX + area.minX * plane.width, y: plane.minY + area.minY * plane.height,
                       width: area.width * plane.width, height: area.height * plane.height)
        let s = scaling == .cover ? max(bounds.width / r.width, bounds.height / r.height) : min(bounds.width / r.width, bounds.height / r.height)
        return CGAffineTransform(a: s, b: 0, c: 0, d: s, tx: -s * (r.midX - bounds.width / 2), ty: -s * (r.midY - bounds.height / 2))
    }
    public static func planeRect(presentationSize: CGSize, area: CGRect, bounds: CGSize, scaling: PictureScaling = .cover) -> CGRect {
        guard let p = fitPlane(presentationSize: presentationSize, bounds: bounds) else { return CGRect(origin: .zero, size: bounds) }
        let t = transform(plane: p, area: area, bounds: bounds, scaling: scaling), cx = bounds.width / 2, cy = bounds.height / 2
        return CGRect(x: cx + t.a * (p.minX - cx) + t.tx, y: cy + t.d * (p.minY - cy) + t.ty, width: p.width * t.a, height: p.height * t.d)
    }
    public static func changesPicture(presentationSize: CGSize, area: CGRect, bounds: CGSize, scaling: PictureScaling = .cover) -> Bool {
        let t = transform(presentationSize: presentationSize, area: area, bounds: bounds, scaling: scaling)
        return t.a > noChangeScale || abs(t.tx) > 0.5 || abs(t.ty) > 0.5
    }
    public static func sublayerTransform(_ t: CGAffineTransform, bounds: CGRect, anchorPoint: CGPoint, yUp: Bool) -> CGAffineTransform {
        let s = t.a, dx = bounds.midX - (bounds.minX + anchorPoint.x * bounds.width), dy = bounds.midY - (bounds.minY + anchorPoint.y * bounds.height)
        return CGAffineTransform(a: s, b: 0, c: 0, d: s, tx: dx - s * dx + t.tx, ty: dy - s * dy + (yUp ? -t.ty : t.ty))
    }
}

/// Copies UIKit's backing-layer resize animation onto sublayers so rotations stay in lockstep (AE#1167).
enum ResizeFollow {
    @MainActor private static var serial = 0
    static func template(on layer: CALayer) -> CABasicAnimation? {
        (layer.animationKeys() ?? []).compactMap { layer.animation(forKey: $0) as? CABasicAnimation }
            .last { $0.keyPath == "bounds.size" || $0.keyPath == "bounds" }
    }
    static func animations(from old: CGRect, to new: CGRect, template: CABasicAnimation) -> [CABasicAnimation] {
        var out: [CABasicAnimation] = []
        let sz = CGSize(width: old.width - new.width, height: old.height - new.height)
        if sz != .zero { out.append(copy(template, keyPath: "bounds.size", from: val(sz), to: val(CGSize.zero))) }
        let pos = CGPoint(x: old.midX - new.midX, y: old.midY - new.midY)
        if pos != .zero { out.append(copy(template, keyPath: "position", from: val(pos), to: val(CGPoint.zero))) }
        return out
    }
    static func animation(keyPath: String, from: Any?, to: Any?, template: CABasicAnimation) -> CABasicAnimation {
        let a = copy(template, keyPath: keyPath, from: from, to: to); a.isAdditive = false; return a
    }
    static func remainder(of template: CABasicAnimation, on layer: CALayer) -> CABasicAnimation? {
        if template.beginTime == 0 { return template.copy() as? CABasicAnimation }
        let left = template.beginTime + template.duration - layer.convertTime(CACurrentMediaTime(), from: nil)
        guard left > 0.001 else { return nil }
        let a = template.copy() as! CABasicAnimation
        a.beginTime = 0; a.duration = min(left, template.duration); return a
    }
    @MainActor static func follow(_ layer: CALayer, from old: CGRect, to new: CGRect, template: CABasicAnimation) {
        for a in animations(from: old, to: new, template: template) { serial &+= 1; layer.add(a, forKey: "aether.resize.\(a.keyPath ?? "").\(serial)") }
    }
    #if canImport(UIKit)
    private static func val(_ s: CGSize) -> NSValue { NSValue(cgSize: s) }
    private static func val(_ p: CGPoint) -> NSValue { NSValue(cgPoint: p) }
    #else
    private static func val(_ s: CGSize) -> NSValue { NSValue(size: s) }
    private static func val(_ p: CGPoint) -> NSValue { NSValue(point: p) }
    #endif
    private static func copy(_ template: CABasicAnimation, keyPath: String, from: Any?, to: Any?) -> CABasicAnimation {
        let a = template.copy() as! CABasicAnimation
        a.keyPath = keyPath; a.fromValue = from; a.toValue = to; a.byValue = nil; a.isAdditive = true; return a
    }
}
