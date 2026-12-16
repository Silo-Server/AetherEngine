#if !targetEnvironment(simulator)
import Foundation
import Metal

/// Parameterized threadgroup-tiled Anime4K Upscale CNN x2 (S) and Restore CNN (S) kernels (AE#1039).
/// Weights are exact IEEE 754 float16 bit patterns from Anime4K 7684e9586f8dcc738af08a1cdceb024cc184f426.
///
/// MIT License
///
/// Copyright (c) 2019-2021 bloc97
/// All rights reserved.
///
/// Permission is hereby granted, free of charge, to any person obtaining a copy
/// of this software and associated documentation files (the "Software"), to deal
/// in the Software without restriction, including without limitation the rights
/// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
/// copies of the Software, and to permit persons to whom the Software is
/// furnished to do so, subject to the following conditions:
///
/// The above copyright notice and this permission notice shall be included in all
/// copies or substantial portions of the Software.
///
/// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
/// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
/// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
/// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
/// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
/// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
/// SOFTWARE.
enum LineArtShaderSource {
    static let layerStride = 768, layerCount = 8
    static let tileThreadgroup = MTLSize(width: 16, height: 16, depth: 1)

    static func makeWeightsBuffer(device: MTLDevice) -> MTLBuffer? {
        guard let compact = Data(base64Encoded: weightsBase64, options: .ignoreUnknownCharacters), compact.count == 4096 else { return nil }
        var unpacked = Data(count: layerCount * layerStride)
        unpacked.withUnsafeMutableBytes { dst in
            compact.withUnsafeBytes { src in
                var s = 0
                for layer in 0..<layerCount {
                    let d = layer * layerStride
                    dst.baseAddress!.advanced(by: d).copyMemory(from: src.baseAddress!.advanced(by: s), byteCount: 288); s += 288
                    if layer % 4 != 0 { dst.baseAddress!.advanced(by: d + 288).copyMemory(from: src.baseAddress!.advanced(by: s), byteCount: 288); s += 288 }
                    dst.baseAddress!.advanced(by: d + 576).copyMemory(from: src.baseAddress!.advanced(by: s), byteCount: 8); s += 8
                }
            }
        }
        return unpacked.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) }
    }

    static let source = #"""
    #include <metal_stdlib>
    using namespace metal;
    constant bool kCReLU [[function_constant(0)]];
    constant bool kAddMain [[function_constant(1)]];
    struct LineArtLayer { half4x4 w0[9]; half4x4 w1[9]; half4 bias; };
    kernel void lineArtConvTiled(texture2d<half, access::read> src [[texture(0)]], texture2d<half, access::write> dst [[texture(1)]],
                                 texture2d<half, access::read> residual [[texture(2)]], constant LineArtLayer &layer [[buffer(1)]],
                                 uint2 tid [[thread_position_in_threadgroup]], uint2 tgid [[threadgroup_position_in_grid]], uint2 gid [[thread_position_in_grid]]) {
        threadgroup half4 tile[18][18];
        const int2 lim = int2(int(dst.get_width()) - 1, int(dst.get_height()) - 1), base = int2(tgid) * 16 - 1;
        tile[tid.y + 1][tid.x + 1] = src.read(uint2(clamp(int2(gid), int2(0), lim)));
        const uint flat = tid.y * 16 + tid.x;
        if (flat < 68) {
            int tx = flat < 36 ? int(flat % 18) : (flat < 52 ? 0 : 17);
            int ty = flat < 18 ? 0 : (flat < 36 ? 17 : int(flat < 52 ? flat - 35 : flat - 51));
            tile[ty][tx] = src.read(uint2(clamp(base + int2(tx, ty), int2(0), lim)));
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
        half4 acc = layer.bias;
        #pragma unroll
        for (int dx = 0; dx < 3; dx++) {
            #pragma unroll
            for (int dy = 0; dy < 3; dy++) {
                const int k = dx * 3 + dy; const half4 v = tile[tid.y + dy][tid.x + dx];
                acc += kCReLU ? (layer.w0[k] * max(v, half4(0.0h)) + layer.w1[k] * max(-v, half4(0.0h))) : (layer.w0[k] * v);
            }
        }
        if (kAddMain) { acc += residual.read(gid); }
        dst.write(acc, gid);
    }
    kernel void lineArtDepthToSpace(texture2d<half, access::sample> MAIN [[texture(0)]], texture2d<half, access::read> conv2d_last_tf [[texture(1)]],
                                    texture2d<half, access::write> out [[texture(2)]], uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
        constexpr sampler bilinear(coord::normalized, address::clamp_to_edge, filter::linear);
        const half c = conv2d_last_tf.read(gid / 2)[(gid.y & 1) * 2 + (gid.x & 1)];
        out.write(half4(c) + MAIN.sample(bilinear, (float2(gid) + 0.5) / float2(out.get_width(), out.get_height())), gid);
    }
    """#

    private static let weightsBase64 = """
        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
        """
}
#endif
