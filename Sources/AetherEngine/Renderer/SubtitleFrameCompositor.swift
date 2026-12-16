import CoreGraphics
import CoreImage
import CoreText
import CoreVideo
import Foundation
import os
#if !targetEnvironment(simulator)
import Metal
#endif

/// SW-PiP Phase C: composites active subtitle cues into decoded software-path frames while PiP is
/// active. Fast zero-copy passthrough when disabled; single-pass Metal blend on device with CoreImage fallback.
final class SubtitleFrameCompositor: @unchecked Sendable {
    struct TextLayout: Equatable { let fontSize: CGFloat, bottomMargin: CGFloat, maxTextWidth: CGFloat }
    /// Audit GPU-205: keys on cue content, placement, frame size, and style.
    struct OverlayKey: Equatable {
        struct Cue: Equatable {
            let id: Int, placement: SubtitleTextPlacement?, content: Content
            enum Content: Equatable {
                case text(String), richText([SubtitleTextRun]), image(CGImage, position: CGRect, canvas: CGSize)
                static func == (a: Content, b: Content) -> Bool {
                    switch (a, b) {
                    case let (.text(x), .text(y)): x == y
                    case let (.richText(x), .richText(y)): x == y
                    case let (.image(x, xp, xc), .image(y, yp, yc)): x === y && xp == yp && xc == yc
                    default: false
                    }
                }
            }
            init(_ cue: SubtitleCue) {
                id = cue.id; placement = cue.placement
                switch cue.body {
                case let .text(t): content = .text(t)
                case let .richText(r): content = .richText(r)
                case let .image(img): content = .image(img.cgImage, position: img.position, canvas: img.canvasSize)
                }
            }
        }
        let cues: [Cue], width: Int, height: Int, style: SubtitleCaptionStyle
    }

    private struct State: @unchecked Sendable {
        var cues: [SubtitleCue] = [], enabled = false, delaySeconds: Double = 0
        var cachedKey: OverlayKey? = nil, cachedCG: CGImage? = nil, cachedCI: CIImage? = nil
        #if !targetEnvironment(simulator)
        var cachedTexture: MTLTexture? = nil
        #endif
        var overlaysRendered = 0, loggedFailure = false
        var style: SubtitleCaptionStyle = .standard, styleLoaded = false, styleObservation: SubtitleCaptionStyle.Observation? = nil
        var pool: CVPixelBufferPool? = nil, poolFormat: (width: Int, height: Int, pixelFormat: OSType)? = nil

        mutating func clearOverlayCache() {
            cachedKey = nil; cachedCG = nil; cachedCI = nil
            #if !targetEnvironment(simulator)
            cachedTexture = nil
            #endif
        }
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let styleProvider: @Sendable () -> SubtitleCaptionStyle, observesSystemStyle: Bool
    private lazy var ciContext = CIContext(options: [.cacheIntermediates: false])
    #if !targetEnvironment(simulator)
    private lazy var metalBackend: MetalSubtitleOverlay? = MetalSubtitleOverlay()
    #endif

    var isEnabled: Bool { state.withLockUnchecked { $0.enabled } }
    var overlaysRendered: Int { state.withLockUnchecked { $0.overlaysRendered } }
    init(styleProvider: @escaping @Sendable () -> SubtitleCaptionStyle = SubtitleCaptionStyle.current, observesSystemStyle: Bool = true) {
        self.styleProvider = styleProvider; self.observesSystemStyle = observesSystemStyle
    }
    nonisolated static func activeCues(in cues: [SubtitleCue], at seconds: Double, delaySeconds: Double = 0) -> [SubtitleCue] {
        let t = seconds - delaySeconds
        guard seconds.isFinite, delaySeconds.isFinite, t.isFinite else { return [] }
        return cues.filter { $0.startTime <= t && t < $0.endTime }
    }
    nonisolated static func textLayout(frameWidth: CGFloat, frameHeight: CGFloat, sizeScale: Double = 1) -> TextLayout {
        TextLayout(fontSize: frameHeight * 0.05 * CGFloat(sizeScale), bottomMargin: frameHeight * 0.06, maxTextWidth: frameWidth * 0.9)
    }
    nonisolated static func imageRect(position: CGRect, canvasSize: CGSize, frameWidth: CGFloat, frameHeight: CGFloat) -> CGRect {
        guard canvasSize != .zero, canvasSize.width > 0 else {
            return CGRect(x: position.minX * frameWidth, y: position.minY * frameHeight,
                          width: position.width * frameWidth, height: position.height * frameHeight)
        }
        let s = frameWidth / canvasSize.width
        return CGRect(x: position.minX * canvasSize.width * s,
                      y: frameHeight / 2 + (position.minY * canvasSize.height - canvasSize.height / 2) * s,
                      width: position.width * canvasSize.width * s, height: position.height * canvasSize.height * s)
    }
    func update(cues: [SubtitleCue], enabled: Bool, delaySeconds: Double) {
        let needsStyle = state.withLockUnchecked { s -> Bool in
            s.cues = cues; s.enabled = enabled
            if delaySeconds.isFinite { s.delaySeconds = delaySeconds }
            return enabled && !s.styleLoaded
        }
        if needsStyle { loadStyle() }
    }
    private func loadStyle() {
        let initial = styleProvider()
        let obs = observesSystemStyle ? SubtitleCaptionStyle.observeChanges(startingFrom: initial) { [weak self] in self?.setStyle($0) } : nil
        state.withLockUnchecked { s in
            if !s.styleLoaded { s.style = initial; s.styleLoaded = true }
            if s.styleObservation == nil { s.styleObservation = obs }
        }
    }
    func setStyle(_ new: SubtitleCaptionStyle) {
        state.withLockUnchecked { s in s.styleLoaded = true; if new != s.style { s.style = new; s.clearOverlayCache() } }
    }

    func composite(_ buffer: CVPixelBuffer, ptsSeconds: Double) -> CVPixelBuffer {
        let snap: ([SubtitleCue], Double, SubtitleCaptionStyle)? = state.withLockUnchecked { s in
            guard s.enabled else { return nil }
            guard !s.cues.isEmpty else { s.clearOverlayCache(); return nil }
            return (s.cues, s.delaySeconds, s.style)
        }
        guard let (cues, delay, style) = snap else { return buffer }
        let active = Self.activeCues(in: cues, at: ptsSeconds, delaySeconds: delay)
        guard !active.isEmpty else { state.withLockUnchecked { $0.clearOverlayCache() }; return buffer }

        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer), fmt = CVPixelBufferGetPixelFormatType(buffer)
        let key = OverlayKey(cues: active.map(OverlayKey.Cue.init), width: width, height: height, style: style)
        let cgImage: CGImage
        if let hit = state.withLockUnchecked({ $0.cachedKey == key ? $0.cachedCG : nil }) { cgImage = hit } else {
            guard let rendered = Self.renderOverlay(for: active, frameWidth: CGFloat(width), frameHeight: CGFloat(height), style: style) else {
                logFailureOnce("overlay render failed"); return buffer
            }
            cgImage = rendered
            state.withLockUnchecked { s in s.clearOverlayCache(); s.cachedKey = key; s.cachedCG = rendered; s.overlaysRendered += 1 }
        }
        guard let output = dequeueBuffer(width: width, height: height, pixelFormat: fmt) else { logFailureOnce("pool exhausted"); return buffer }

        #if !targetEnvironment(simulator)
        if let metal = metalBackend, MetalFrameIO.supported420Formats.contains(fmt) {
            let tex: MTLTexture?
            if let hit = state.withLockUnchecked({ $0.cachedKey == key ? $0.cachedTexture : nil }) { tex = hit }
            else if let uploaded = metal.uploadOverlay(cgImage) {
                state.withLockUnchecked { if $0.cachedKey == key { $0.cachedTexture = uploaded } }; tex = uploaded
            } else { tex = nil }
            if let tex, metal.composite(source: buffer, overlay: tex, into: output) {
                Self.carryAttachments(from: buffer, to: output); return output
            }
        }
        #endif

        // Simulator / non-420 fallback (CoreImage reads destination matrix before render and may rewrite tags after).
        let overlay: CIImage
        if let hit = state.withLockUnchecked({ $0.cachedKey == key ? $0.cachedCI : nil }) { overlay = hit } else {
            let img = CIImage(cgImage: cgImage)
            state.withLockUnchecked { if $0.cachedKey == key { $0.cachedCI = img } }; overlay = img
        }
        Self.carryAttachments(from: buffer, to: output)
        ciContext.render(overlay.composited(over: CIImage(cvPixelBuffer: buffer)), to: output,
                         bounds: CGRect(x: 0, y: 0, width: width, height: height), colorSpace: Self.renderColorSpace(for: buffer))
        Self.carryAttachments(from: buffer, to: output)
        return output
    }
    nonisolated static func renderColorSpace(for buffer: CVPixelBuffer) -> CGColorSpace {
        if let a = CVBufferCopyAttachments(buffer, .shouldPropagate),
           let s = CVImageBufferCreateColorSpaceFromAttachments(a)?.takeRetainedValue() { return s }
        return CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpaceCreateDeviceRGB()
    }
    nonisolated static func carryAttachments(from source: CVPixelBuffer, to output: CVPixelBuffer) {
        CVBufferRemoveAllAttachments(output); CVBufferPropagateAttachments(source, output)
    }
    nonisolated static func renderOverlay(for cues: [SubtitleCue], frameWidth: CGFloat, frameHeight: CGFloat,
                                          style: SubtitleCaptionStyle = .standard) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: Int(frameWidth), height: Int(frameHeight), bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let layout = textLayout(frameWidth: frameWidth, frameHeight: frameHeight, sizeScale: style.sizeScale)
        var baseline = layout.bottomMargin
        for cue in cues {
            switch cue.body {
            case .image(let img):
                let r = imageRect(position: img.position, canvasSize: img.canvasSize, frameWidth: frameWidth, frameHeight: frameHeight)
                ctx.draw(img.cgImage, in: CGRect(x: r.minX, y: frameHeight - r.maxY, width: r.width, height: r.height))
            case .text(let t):
                drawTextBlock([SubtitleTextRun(text: t, color: nil)], placement: cue.placement, in: ctx,
                              layout: layout, style: style, frameWidth: frameWidth, frameHeight: frameHeight, baselineFromBottom: &baseline)
            case .richText(let r):
                drawTextBlock(r, placement: cue.placement, in: ctx, layout: layout, style: style,
                              frameWidth: frameWidth, frameHeight: frameHeight, baselineFromBottom: &baseline)
            }
        }
        return ctx.makeImage()
    }

    nonisolated static func lines(from runs: [SubtitleTextRun]) -> [[SubtitleTextRun]] {
        var out: [[SubtitleTextRun]] = [[]]
        for run in runs {
            for (i, part) in run.text.components(separatedBy: "\n").enumerated() {
                if i > 0 { out.append([]) }; if !part.isEmpty { out[out.count - 1].append(run.withText(part)) }
            }
        }
        return out.filter { !$0.isEmpty }
    }
    nonisolated static func font(for run: SubtitleTextRun, baseSize: CGFloat, style: SubtitleCaptionStyle = .standard) -> CTFont {
        let size = run.fontSize.map { baseSize * CGFloat($0) / 16.0 } ?? baseSize
        let base = CTFontCreateWithName((style.resolvedFontName(cueFont: run.fontName) ?? "HelveticaNeue-Medium") as CFString, size, nil)
        var traits: CTFontSymbolicTraits = []
        if run.isBold { traits.insert(.traitBold) }; if run.isItalic { traits.insert(.traitItalic) }
        return traits.isEmpty ? base : (CTFontCreateCopyWithSymbolicTraits(base, size, nil, traits, traits) ?? base)
    }
    nonisolated static func blockOrigin(placement: SubtitleTextPlacement, blockSize: CGSize,
                                        frameWidth: CGFloat, frameHeight: CGFloat, margin: CGFloat) -> CGPoint {
        let an = placement.alignment ?? 2, col = (an - 1) % 3, row = (an - 1) / 3
        guard let p = placement.position else {
            return CGPoint(x: col == 0 ? margin : col == 1 ? (frameWidth - blockSize.width) / 2 : frameWidth - blockSize.width - margin,
                           y: row == 0 ? margin : row == 1 ? (frameHeight - blockSize.height) / 2 : frameHeight - blockSize.height - margin)
        }
        let ax = p.x * frameWidth, ay = frameHeight - p.y * frameHeight
        return CGPoint(x: col == 0 ? ax : col == 1 ? ax - blockSize.width / 2 : ax - blockSize.width,
                       y: row == 0 ? ay : row == 1 ? ay - blockSize.height / 2 : ay - blockSize.height)
    }
    private nonisolated static func drawTextBlock(_ runs: [SubtitleTextRun], placement: SubtitleTextPlacement?, in ctx: CGContext,
                                                  layout: TextLayout, style: SubtitleCaptionStyle, frameWidth: CGFloat,
                                                  frameHeight: CGFloat, baselineFromBottom: inout CGFloat) {
        let split = lines(from: runs); guard !split.isEmpty else { return }
        let pad = layout.fontSize * 0.4
        let built: [(line: CTLine, runs: [SubtitleTextRun], bounds: CGRect)] = split.compactMap {
            guard let attr = attributedLine($0, layout: layout, style: style) else { return nil }
            let l = CTLineCreateWithAttributedString(attr)
            return (l, $0, CTLineGetBoundsWithOptions(l, .useOpticalBounds))
        }
        guard !built.isEmpty else { return }
        let boxW = min((built.map(\.bounds.width).max() ?? 0) + pad * 2, layout.maxTextWidth)
        let heights = built.map { $0.bounds.height + pad }
        let blockH = heights.reduce(0, +) + layout.fontSize * 0.2 * CGFloat(built.count - 1)
        var originX = (frameWidth - boxW) / 2, cursorY = baselineFromBottom
        if let placement {
            let o = blockOrigin(placement: placement, blockSize: CGSize(width: boxW, height: blockH),
                                frameWidth: frameWidth, frameHeight: frameHeight, margin: layout.bottomMargin)
            originX = o.x; cursorY = o.y
        }
        if let window = style.resolvedWindow {
            ctx.setFillColor(window)
            ctx.fill(CGRect(x: originX, y: cursorY - pad / 2, width: boxW, height: blockH).insetBy(dx: -layout.fontSize * 0.3, dy: -layout.fontSize * 0.3))
        }
        for (i, entry) in built.enumerated().reversed() {
            let boxH = heights[i]
            if let bg = style.resolvedBackground {
                ctx.setFillColor(bg); ctx.fill(CGRect(x: originX, y: cursorY - pad / 2, width: boxW, height: boxH).insetBy(dx: -2, dy: -2))
            }
            let textX = originX + pad, baseline = cursorY + pad / 2 - entry.bounds.minY, edge = style.edgeStyle?.value
            ctx.saveGState()
            if edge == .uniform {
                ctx.beginTransparencyLayer(auxiliaryInfo: nil)
                ctx.saveGState(); applyEdge(edge, in: ctx, fontSize: layout.fontSize)
                ctx.textPosition = CGPoint(x: textX, y: baseline); CTLineDraw(entry.line, ctx)
                ctx.restoreGState(); ctx.setBlendMode(.copy)
            } else { applyEdge(edge, in: ctx, fontSize: layout.fontSize) }
            ctx.setTextDrawingMode(.fill); ctx.textPosition = CGPoint(x: textX, y: baseline); CTLineDraw(entry.line, ctx)
            if edge == .uniform { ctx.endTransparencyLayer() }
            ctx.restoreGState()
            drawStrikethrough(entry.runs, on: entry.line, in: ctx, at: CGPoint(x: textX, y: baseline), layout: layout, style: style)
            cursorY += boxH + layout.fontSize * 0.2
        }
        if placement == nil { baselineFromBottom = cursorY }
    }

    nonisolated static func applyEdge(_ edge: SubtitleCaptionStyle.EdgeStyle?, in ctx: CGContext, fontSize: CGFloat) {
        let black = CGColor(red: 0, green: 0, blue: 0, alpha: 1), step = max(1, fontSize * 0.06)
        switch edge {
        case .uniform:    ctx.setTextDrawingMode(.stroke); ctx.setStrokeColor(black); ctx.setLineWidth(step * 3); ctx.setLineJoin(.round)
        case .dropShadow: ctx.setShadow(offset: CGSize(width: step, height: -step), blur: step * 1.5, color: black)
        case .raised:     ctx.setShadow(offset: CGSize(width: 0, height: -step), blur: 0, color: black)
        case .depressed:  ctx.setShadow(offset: CGSize(width: 0, height: step), blur: 0, color: black)
        case .none?, nil: break
        }
    }

    private nonisolated static func attributedLine(_ runs: [SubtitleTextRun], layout: TextLayout, style: SubtitleCaptionStyle) -> CFAttributedString? {
        guard let attr = CFAttributedStringCreateMutable(kCFAllocatorDefault, 0) else { return nil }
        CFAttributedStringBeginEditing(attr)
        for run in runs {
            var a: [CFString: Any] = [kCTFontAttributeName: font(for: run, baseSize: layout.fontSize, style: style),
                                      kCTForegroundColorAttributeName: style.resolvedTextColor(cueColor: run.color)]
            if run.isUnderlined { a[kCTUnderlineStyleAttributeName] = CTUnderlineStyle.single.rawValue }
            guard let p = CFAttributedStringCreate(kCFAllocatorDefault, run.text as CFString, a as CFDictionary) else { continue }
            CFAttributedStringReplaceAttributedString(attr, CFRange(location: CFAttributedStringGetLength(attr), length: 0), p)
        }
        CFAttributedStringEndEditing(attr)
        return CFAttributedStringGetLength(attr) > 0 ? attr : nil
    }

    private nonisolated static func drawStrikethrough(_ runs: [SubtitleTextRun], on line: CTLine, in ctx: CGContext,
                                                      at origin: CGPoint, layout: TextLayout, style: SubtitleCaptionStyle) {
        var idx = 0
        for run in runs {
            let len = run.text.utf16.count; defer { idx += len }
            guard run.isStruckThrough, len > 0 else { continue }
            let x0 = CTLineGetOffsetForStringIndex(line, idx, nil), x1 = CTLineGetOffsetForStringIndex(line, idx + len, nil)
            let size = CTFontGetSize(font(for: run, baseSize: layout.fontSize, style: style)), y = origin.y + size * 0.28
            ctx.setStrokeColor(style.resolvedTextColor(cueColor: run.color)); ctx.setLineWidth(max(1, size * 0.06))
            ctx.move(to: CGPoint(x: origin.x + x0, y: y)); ctx.addLine(to: CGPoint(x: origin.x + x1, y: y)); ctx.strokePath()
        }
    }

    private func dequeueBuffer(width: Int, height: Int, pixelFormat: OSType) -> CVPixelBuffer? {
        state.withLockUnchecked { s in
            if s.poolFormat?.width != width || s.poolFormat?.height != height || s.poolFormat?.pixelFormat != pixelFormat {
                let attrs: [CFString: Any] = [kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
                                              kCVPixelBufferPixelFormatTypeKey: pixelFormat, kCVPixelBufferMetalCompatibilityKey: true,
                                              kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
                var newPool: CVPixelBufferPool?
                CVPixelBufferPoolCreate(kCFAllocatorDefault, [kCVPixelBufferPoolMinimumBufferCountKey: 3] as CFDictionary, attrs as CFDictionary, &newPool)
                s.pool = newPool; s.poolFormat = (width, height, pixelFormat)
            }
            guard let pool = s.pool else { return nil }
            var out: CVPixelBuffer?; CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &out); return out
        }
    }
    private func logFailureOnce(_ reason: String) {
        if state.withLockUnchecked({ s -> Bool in let f = !s.loggedFailure; s.loggedFailure = true; return f }) {
            EngineLog.emitLazy("[SubtitleCompositor] degraded to passthrough: \(reason)", category: .swPlayback)
        }
    }
    func reset() {
        state.withLockUnchecked { s in
            s.cues = []; s.enabled = false; s.clearOverlayCache(); s.pool = nil; s.poolFormat = nil; s.loggedFailure = false
        }
    }
}

#if !targetEnvironment(simulator)
/// Single-pass Metal compute overlay for 4:2:0 SDR/PQ/HLG frames; untouched 2x2 blocks copy directly.
private final class MetalSubtitleOverlay: @unchecked Sendable {
    private struct Params {
        var codeScale: Float, maxCode: Float, yOffset: Float, yRange: Float, cOffset: Float, cRange: Float
        var kr: Float, kb: Float, transferMode: UInt32, isBT2020: UInt32
    }
    private static let pipelineCache = MetalPipelineCache<MTLComputePipelineState>()
    private let io: MetalFrameIO, queue: MTLCommandQueue, pipeline: MTLComputePipelineState
    init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let io = MetalFrameIO(device: device), let queue = device.makeCommandQueue(),
              let pso = try? Self.pipelineCache.resolve(device: device, compile: {
                  let lib = try device.makeLibrary(source: Self.shaderSource, options: nil)
                  guard let fn = lib.makeFunction(name: "subOverlayComposite") else { throw MetalStageError("subOverlayComposite missing") }
                  return try device.makeComputePipelineState(function: fn)
              }) else { return nil }
        self.io = io; self.queue = queue; self.pipeline = pso
    }
    func uploadOverlay(_ image: CGImage) -> MTLTexture? {
        let w = image.width, h = image.height
        guard w > 0, h > 0, image.bitsPerPixel == 32, let data = image.dataProvider?.data, let ptr = CFDataGetBytePtr(data),
              image.bytesPerRow >= w * 4, CFDataGetLength(data) >= image.bytesPerRow * h else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
        desc.usage = .shaderRead; guard let tex = io.device.makeTexture(descriptor: desc) else { return nil }
        tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: ptr, bytesPerRow: image.bytesPerRow); return tex
    }
    func composite(source: CVPixelBuffer, overlay: MTLTexture, into output: CVPixelBuffer) -> Bool {
        let fmt = CVPixelBufferGetPixelFormatType(source), w = CVPixelBufferGetWidth(source), h = CVPixelBufferGetHeight(source)
        guard w > 0, h > 0, overlay.width == w, overlay.height == h else { return false }
        io.flush()
        let lease = io.lease(), tenBit = MetalFrameIO.isTenBit(fmt), videoRange = MetalFrameIO.isVideoRange(fmt)
        guard let (inY, inC) = try? io.twoPlanes(source, tenBit: tenBit, in: lease),
              let (outY, outC) = try? io.twoPlanes(output, tenBit: tenBit, in: lease),
              let cb = queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { return false }
        let s: Float = tenBit ? 4 : 1, maxCode: Float = tenBit ? 1023 : 255
        let mRaw = CVBufferCopyAttachment(source, kCVImageBufferYCbCrMatrixKey, nil)
        let (kr, kb): (Float, Float) = Self.eq(mRaw, kCVImageBufferYCbCrMatrix_ITU_R_601_4) ? (0.299, 0.114)
            : Self.eq(mRaw, kCVImageBufferYCbCrMatrix_ITU_R_2020) ? (0.2627, 0.0593) : (0.2126, 0.0722)
        let tRaw = CVBufferCopyAttachment(source, kCVImageBufferTransferFunctionKey, nil)
        let tMode: UInt32 = Self.eq(tRaw, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ) ? 1
            : Self.eq(tRaw, kCVImageBufferTransferFunction_ITU_R_2100_HLG) ? 2 : 0
        let bt2020: UInt32 = Self.eq(CVBufferCopyAttachment(source, kCVImageBufferColorPrimariesKey, nil), kCVImageBufferColorPrimaries_ITU_R_2020) ? 1 : 0
        var params = Params(codeScale: tenBit ? 65535.0 / 64.0 : 255, maxCode: maxCode, yOffset: videoRange ? 16 * s : 0,
                            yRange: videoRange ? 219 * s : maxCode, cOffset: 128 * s, cRange: videoRange ? 224 * s : maxCode,
                            kr: kr, kb: kb, transferMode: tMode, isBT2020: bt2020)
        enc.setBytes(&params, length: MemoryLayout<Params>.size, index: 0)
        io.dispatch(enc, pipeline, textures: [inY, inC, overlay, outY, outC], grid: ((w + 1) / 2, (h + 1) / 2), maxHeight: 16)
        enc.endEncoding()
        withExtendedLifetime(lease) { cb.commit(); cb.waitUntilCompleted() }
        return cb.status == .completed
    }

    @inline(__always) private static func eq(_ raw: CFTypeRef?, _ expected: CFString) -> Bool {
        guard let raw else { return false }; return raw === expected || CFEqual(raw, expected)
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;
    \(UpscaleShaderSource.ycbcrMath)
    struct SubOverlayParams { float codeScale, maxCode, yOffset, yRange, cOffset, cRange, kr, kb; uint transferMode, isBT2020; };
    inline float quant(float v, float o, float r, constant SubOverlayParams &p) { return clamp(rint(v * r + o), 0.0, p.maxCode) / p.codeScale; }
    inline float3 pqToLin(float3 e) {
        constexpr float m1 = 0.1593017578125, m2 = 78.84375, c1 = 0.8359375, c2 = 18.8515625, c3 = 18.6875;
        float3 p = pow(saturate(e), float3(1.0 / m2));
        return pow(max(p - float3(c1), float3(0.0)) / max(float3(c2) - float3(c3) * p, float3(1e-6)), float3(1.0 / m1));
    }
    inline float3 linToPQ(float3 l) {
        constexpr float m1 = 0.1593017578125, m2 = 78.84375, c1 = 0.8359375, c2 = 18.8515625, c3 = 18.6875;
        float3 y = pow(saturate(l), float3(m1));
        return pow((float3(c1) + float3(c2) * y) / (float3(1.0) + float3(c3) * y), float3(m2));
    }
    inline float3 hlgToLin(float3 e) {
        constexpr float a = 0.17883277, b = 0.28466892, c = 0.55991073; float3 v = saturate(e);
        return select((exp((v - float3(c)) / float3(a)) + float3(b)) / 12.0, v * v / 3.0, v <= float3(0.5));
    }
    inline float3 linToHLG(float3 l) {
        constexpr float a = 0.17883277, b = 0.28466892, c = 0.55991073; float3 v = saturate(l);
        return select(float3(a) * log(max(12.0 * v - float3(b), float3(1e-6))) + float3(c), sqrt(3.0 * v), v <= float3(1.0 / 12.0));
    }
    inline float3 blendSub(float3 bg, float4 ov, constant SubOverlayParams &p) {
        if (p.transferMode == 0) { return ov.rgb + bg * (1.0 - ov.a); }
        float3 s = saturate(ov.rgb / max(ov.a, 1e-5)), lin = select(s / 12.92, pow((s + float3(0.055)) / 1.055, float3(2.4)), s > float3(0.04045));
        if (p.isBT2020 != 0) {
            lin = float3(0.627404 * lin.r + 0.329283 * lin.g + 0.043313 * lin.b,
                         0.069097 * lin.r + 0.919540 * lin.g + 0.011362 * lin.b,
                         0.016391 * lin.r + 0.088013 * lin.g + 0.895595 * lin.b);
        }
        return p.transferMode == 1 ? linToPQ(lin * 0.0203 * ov.a + pqToLin(bg) * (1.0 - ov.a))
                                   : linToHLG(lin * 0.26496256 * ov.a + hlgToLin(bg) * (1.0 - ov.a));
    }
    kernel void subOverlayComposite(constant SubOverlayParams &p [[buffer(0)]],
                                    texture2d<float, access::read> inY [[texture(0)]], texture2d<float, access::read> inC [[texture(1)]],
                                    texture2d<float, access::read> ovTex [[texture(2)]], texture2d<float, access::write> outY [[texture(3)]],
                                    texture2d<float, access::write> outC [[texture(4)]], uint2 gid [[thread_position_in_grid]]) {
        uint w = inY.get_width(), h = inY.get_height(); uint2 base = gid * 2;
        if (base.x >= w || base.y >= h) { return; }
        float4 ov[4]; float maxA = 0.0;
        for (uint k = 0; k < 4; k++) { uint2 pos = base + uint2(k & 1, k >> 1); ov[k] = (pos.x < w && pos.y < h) ? ovTex.read(pos) : float4(0.0); maxA = max(maxA, ov[k].a); }
        if (maxA <= 0.001) {
            for (uint k = 0; k < 4; k++) { uint2 pos = base + uint2(k & 1, k >> 1); if (pos.x < w && pos.y < h) { outY.write(inY.read(pos), pos); } }
            if (gid.x < outC.get_width() && gid.y < outC.get_height()) { outC.write(inC.read(gid), gid); }
            return;
        }
        uint2 cPos = min(gid, uint2(inC.get_width() - 1, inC.get_height() - 1));
        float2 cn = (inC.read(cPos).rg * p.codeScale - p.cOffset) / p.cRange, cSum = float2(0.0); float cCount = 0.0;
        for (uint k = 0; k < 4; k++) {
            uint2 pos = base + uint2(k & 1, k >> 1); if (pos.x >= w || pos.y >= h) { continue; }
            float yRaw = inY.read(pos).r;
            if (ov[k].a > 0.001) {
                float3 ycc = rgbToYCbCr(saturate(blendSub(saturate(ycbcrToRGB((yRaw * p.codeScale - p.yOffset) / p.yRange, cn, p.kr, p.kb)), ov[k], p)), p.kr, p.kb);
                outY.write(float4(quant(ycc.x, p.yOffset, p.yRange, p), 0.0, 0.0, 1.0), pos); cSum += ycc.yz;
            } else { outY.write(float4(yRaw, 0.0, 0.0, 1.0), pos); cSum += cn; }
            cCount += 1.0;
        }
        if (gid.x < outC.get_width() && gid.y < outC.get_height()) {
            float2 cOut = cSum / max(cCount, 1.0);
            outC.write(float4(quant(cOut.x, p.cOffset, p.cRange, p), quant(cOut.y, p.cOffset, p.cRange, p), 0.0, 1.0), gid);
        }
    }
    """
}
#endif
