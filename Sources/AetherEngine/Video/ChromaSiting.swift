import CoreVideo

/// 4:2:0 chroma sample offset from its 2x2 block's top-left luma sample; untagged defaults to `.left`.
struct ChromaSiting: Hashable, Sendable {
    let x: Float, y: Float
    static let left = ChromaSiting(x: 0, y: 0.5), center = ChromaSiting(x: 0.5, y: 0.5)
    static let topLeft = ChromaSiting(x: 0, y: 0), top = ChromaSiting(x: 0.5, y: 0)
    static let bottomLeft = ChromaSiting(x: 0, y: 1), bottom = ChromaSiting(x: 0.5, y: 1)

    private static let tags: [(String, ChromaSiting)] = [
        (kCVImageBufferChromaLocation_Left as String, .left), (kCVImageBufferChromaLocation_Center as String, .center),
        (kCVImageBufferChromaLocation_TopLeft as String, .topLeft), (kCVImageBufferChromaLocation_Top as String, .top),
        (kCVImageBufferChromaLocation_BottomLeft as String, .bottomLeft), (kCVImageBufferChromaLocation_Bottom as String, .bottom),
    ]

    static func of(_ buffer: CVPixelBuffer) -> ChromaSiting {
        let tag = CVBufferCopyAttachment(buffer, kCVImageBufferChromaLocationTopFieldKey, nil) as? String
            ?? CVBufferCopyAttachment(buffer, kCVImageBufferChromaLocationBottomFieldKey, nil) as? String
        return tag.flatMap { t in tags.first { $0.0 == t }?.1 } ?? .left
    }

    var chromaOffset: (x: Double, y: Double) { ((Double(x) - 0.5) / 2, (Double(y) - 0.5) / 2) }

    static func isFourTwoZero(_ buffer: CVPixelBuffer) -> Bool {
        CVPixelBufferGetPlaneCount(buffer) >= 2 && CVPixelBufferGetWidthOfPlane(buffer, 1) < CVPixelBufferGetWidthOfPlane(buffer, 0)
            && CVPixelBufferGetHeightOfPlane(buffer, 1) < CVPixelBufferGetHeightOfPlane(buffer, 0)
    }

    static let shaderSource = """
    inline float2 chromaSitingSamplePos(float2 luma, float2 siting) { return (luma - siting) * 0.5 + 0.5; }
    inline float chromaSitingWeight(float2 siting, uint k) { return ((k & 1) ? siting.x : 1.0 - siting.x) * ((k >> 1) ? siting.y : 1.0 - siting.y); }
    """
}
