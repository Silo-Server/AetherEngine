// Only with the DualLayerDolbyVision trait (off by default).
#if DualLayerDolbyVision
import Foundation

/// Runtime-compiled Metal source for the Dolby Vision FEL composer.
enum DoviShaderSource {

    static let preamble = """
    #include <metal_stdlib>
    using namespace metal;
    typedef uint dovi_u32;
    typedef int  dovi_i32;
    """

    static let sharedStructs = """
    #define DOVI_TARGET_MODE_PROFILE_8_1    0
    #define DOVI_TARGET_MODE_PROFILE_5      1
    #define DOVI_DITHER_NONE                0
    #define DOVI_DITHER_BAYER_8X8           1
    #define DOVI_DEBUG_RAW_VDR              2
    #define DOVI_DITHER_FULL_PRECISION      3
    #define DOVI_NLQ_METHOD_LINEAR          0
    #define DOVI_NLQ_METHOD_NONE            0xFFFFFFFFu
    #define DOVI_MAPPING_POLYNOMIAL         0
    #define DOVI_MAPPING_MMR                1
    #define DOVI_MMR_TABLE_PIECE_STRIDE     22
    #define DOVI_MMR_TABLE_COMPONENT_STRIDE (8 * DOVI_MMR_TABLE_PIECE_STRIDE)
    #define DOVI_FLAG_DISABLE_RESIDUAL      0x1u
    #define DOVI_FLAG_LUMA_MMR              0x2u

    struct DoviPolynomialParams {
        dovi_u32 num_pivots, pivots[9], method[8], order[8];
        dovi_i32 coef[8][3];
        dovi_u32 coef_shift[8];
    };
    struct DoviMmrParams {
        dovi_i32 mmr_constant[8], coef[8][21];
        dovi_u32 coef_shift;
    };
    struct DoviNlqParams {
        dovi_u32 nlq_method;
        dovi_i32 nlq_offset, nlq_scale, nlq_threshold, vdr_in_max;
        dovi_u32 nlq_shift, nlq_pivots[2];
    };
    struct DoviMetalParams {
        dovi_u32 bl_width, bl_height, el_width, el_height, target_mode, dither_mode, frame_index, flags;
        struct DoviPolynomialParams poly_y;  struct DoviMmrParams mmr_y;  struct DoviNlqParams nlq_y;
        struct DoviPolynomialParams poly_cb; struct DoviMmrParams mmr_cb; struct DoviNlqParams nlq_cb;
        struct DoviPolynomialParams poly_cr; struct DoviMmrParams mmr_cr; struct DoviNlqParams nlq_cr;
        dovi_u32 min_pq, max_pq, avg_pq, bl_max, vdr_max, vdr_scale;
    };
    """

    /// Core playback kernels (4:2:0 luma + chroma) and shared math helpers.
    static let coreKernels = """
    constant float dovi_bayer_8x8[64] = {
         0.0f/64.0f, 32.0f/64.0f,  8.0f/64.0f, 40.0f/64.0f,  2.0f/64.0f, 34.0f/64.0f, 10.0f/64.0f, 42.0f/64.0f,
        48.0f/64.0f, 16.0f/64.0f, 56.0f/64.0f, 24.0f/64.0f, 50.0f/64.0f, 18.0f/64.0f, 58.0f/64.0f, 26.0f/64.0f,
        12.0f/64.0f, 44.0f/64.0f,  4.0f/64.0f, 36.0f/64.0f, 14.0f/64.0f, 46.0f/64.0f,  6.0f/64.0f, 38.0f/64.0f,
        60.0f/64.0f, 28.0f/64.0f, 52.0f/64.0f, 20.0f/64.0f, 62.0f/64.0f, 30.0f/64.0f, 54.0f/64.0f, 22.0f/64.0f,
         3.0f/64.0f, 35.0f/64.0f, 11.0f/64.0f, 43.0f/64.0f,  1.0f/64.0f, 33.0f/64.0f,  9.0f/64.0f, 41.0f/64.0f,
        51.0f/64.0f, 19.0f/64.0f, 59.0f/64.0f, 27.0f/64.0f, 49.0f/64.0f, 17.0f/64.0f, 57.0f/64.0f, 25.0f/64.0f,
        15.0f/64.0f, 47.0f/64.0f,  7.0f/64.0f, 39.0f/64.0f, 13.0f/64.0f, 45.0f/64.0f,  5.0f/64.0f, 37.0f/64.0f,
        63.0f/64.0f, 31.0f/64.0f, 55.0f/64.0f, 23.0f/64.0f, 61.0f/64.0f, 29.0f/64.0f, 53.0f/64.0f, 21.0f/64.0f
    };

    static inline float dovi_dither(uint2 gid, uint fi, uint2 phase) {
        float d = dovi_bayer_8x8[((gid.y + phase.y) & 7u) * 8u + ((gid.x + phase.x) & 7u)];
        if (fi & 1u) { d = (63.0f / 64.0f) - d; }
        return d + (0.5f / 64.0f);
    }

    static inline uint dovi_last_pivot(constant struct DoviPolynomialParams &curve) {
        return clamp(curve.num_pivots, 1u, 9u) - 1u;
    }

    static inline int dovi_select_piece(constant struct DoviPolynomialParams &curve, int bl_val) {
        int last_piece = int(min(curve.num_pivots, 9u)) - 2, piece = 0;
        for (int i = 0; i <= last_piece; ++i) { if (bl_val >= int(curve.pivots[i])) { piece = i; } }
        return clamp(piece, 0, max(last_piece, 0));
    }

    static inline float dovi_eval_poly(constant struct DoviPolynomialParams &curve, int p, int bl_val, uint bl_max) {
        float x = float(clamp(bl_val, int(curve.pivots[0]), int(curve.pivots[dovi_last_pivot(curve)]))) / float(bl_max);
        float inv = ldexp(1.0f, -int(curve.coef_shift[p])), pred = float(curve.coef[p][0]) * inv;
        uint order = curve.order[p];
        if (order >= 1u) { pred = fma(float(curve.coef[p][1]) * inv, x, pred); }
        if (order >= 2u) { pred = fma(float(curve.coef[p][2]) * inv, x * x, pred); }
        return pred;
    }

    static inline float dovi_clamp_mmr_input(constant struct DoviPolynomialParams &curve, float norm, float sc) {
        return curve.num_pivots < 2u ? norm : clamp(norm, float(curve.pivots[0]) / sc, float(curve.pivots[dovi_last_pivot(curve)]) / sc);
    }

    static inline float dovi_eval_mmr(constant struct DoviPolynomialParams &curve, device const float* k,
                                      int piece, float y, float u, float v) {
        device const float* c = k + piece * DOVI_MMR_TABLE_PIECE_STRIDE;
        float s = c[0], base[7] = { y, u, v, y * u, y * v, u * v, y * u * v }, t[7];
        for (int i = 0; i < 7; ++i) { t[i] = base[i]; }
        uint order = min(curve.order[piece], 3u);
        for (uint o = 0u; o < order; ++o) {
            for (int i = 0; i < 7; ++i) { s = fma(c[1u + o * 7u + uint(i)], t[i], s); }
            if (o + 1u < order) { for (int i = 0; i < 7; ++i) { t[i] *= base[i]; } }
        }
        return s;
    }

    static inline float dovi_eval_curve(constant struct DoviPolynomialParams &curve, device const float* mmr,
                                        constant struct DoviPolynomialParams &py, constant struct DoviPolynomialParams &pcb,
                                        constant struct DoviPolynomialParams &pcr, int bl_val,
                                        float yn, float un, float vn, uint bl_max) {
        if (curve.num_pivots < 2u) { return float(bl_val) / float(bl_max); }
        int piece = dovi_select_piece(curve, bl_val);
        if (curve.method[piece] == DOVI_MAPPING_MMR) {
            float sc = float(bl_max);
            return dovi_eval_mmr(curve, mmr, piece, dovi_clamp_mmr_input(py, yn, sc),
                                 dovi_clamp_mmr_input(pcb, un, sc), dovi_clamp_mmr_input(pcr, vn, sc));
        }
        return dovi_eval_poly(curve, piece, bl_val, bl_max);
    }

    static inline int dovi_denormalize(float pred, uint bl_max, uint vdr_scale, uint vdr_max) {
        return int(rint(clamp(pred * float(bl_max) * float(vdr_scale), 0.0f, float(vdr_max))));
    }
    static inline int dovi_inv_nlq(device const int* nlq_lut, uint comp, int el_code) {
        return nlq_lut[comp * 1024u + uint(clamp(el_code, 0, 1023))];
    }
    static inline int dovi_full_precision(int v, uint sc, int lo, int hi) {
        return clamp((v * 64 + int(sc >> 1)) / int(sc), lo << 6, hi << 6);
    }
    static inline int dovi_quantize(int v, uint sc, uint mode, float dither, int lo, int hi) {
        return clamp(int(floor(float(v) / float(sc) + (mode == DOVI_DITHER_NONE ? 0.5f : dither))), lo, hi);
    }
    static inline int dovi_el_axis(uint n, float ratio, float centre, thread float &frac) {
        float u = (float(n) + centre) * ratio - centre, i = floor(u);
        frac = u - i; return int(i);
    }

    static inline float dovi_upsample_el(texture2d<ushort, access::sample> tex, uint2 site, uint2 bl_sz, uint2 el_sz) {
        constexpr sampler s(coord::pixel, filter::nearest, address::clamp_to_edge);
        float fx, fy;
        int x0 = dovi_el_axis(site.x, float(el_sz.x) / float(bl_sz.x), 0.5f, fx);
        int y0 = dovi_el_axis(site.y, float(el_sz.y) / float(bl_sz.y), 0.5f, fy);
        float4 c = float4(tex.gather(s, float2(float(x0 + 1), float(y0 + 1))) >> 6);
        return (c.w * (1.0f - fx) + c.z * fx) * (1.0f - fy) + (c.x * (1.0f - fx) + c.y * fx) * fy;
    }

    static inline float2 dovi_upsample_el_uv(texture2d<ushort, access::read> tex, uint2 site, uint2 bl_sz, uint2 el_sz) {
        float fx, fy;
        int x0 = dovi_el_axis(site.x, float(el_sz.x) / float(bl_sz.x), 0.0f, fx);
        int y0 = dovi_el_axis(site.y, float(el_sz.y) / float(bl_sz.y), 0.0f, fy);
        int xm = int(el_sz.x) - 1, ym = int(el_sz.y) - 1;
        uint xa = uint(clamp(x0, 0, xm)), xb = uint(clamp(x0 + 1, 0, xm));
        uint ya = uint(clamp(y0, 0, ym)), yb = uint(clamp(y0 + 1, 0, ym));
        float2 top = float2(tex.read(uint2(xa, ya)).rg >> 6) * (1.0f - fx) + float2(tex.read(uint2(xb, ya)).rg >> 6) * fx;
        float2 bot = float2(tex.read(uint2(xa, yb)).rg >> 6) * (1.0f - fx) + float2(tex.read(uint2(xb, yb)).rg >> 6) * fx;
        return top * (1.0f - fy) + bot * fy;
    }

    static inline int dovi_el_code(float v) { return int(floor(v + 0.5f)); }
    template <access A> static inline int dovi_el_code_1(texture2d<ushort, A> t, int2 p, int2 sz) {
        return int(t.read(uint2(clamp(p, int2(0), sz - 1))).r >> 6);
    }
    template <access A> static inline int2 dovi_el_code_2(texture2d<ushort, A> t, int2 p, int2 sz) {
        return int2(t.read(uint2(clamp(p, int2(0), sz - 1))).rg >> 6);
    }
    static inline bool dovi_el_is_half(uint bl, uint el) { return el > 0u && (bl == 2u * el || bl + 1u == 2u * el); }

    constant int dovi_annexb_h_taps[8] = { 22, 94, -524, 2456, 2456, -524, 94, 22 };

    template <typename Tex> static inline int2 dovi_annexb_v_chroma(Tex tex, int cx, int y, int2 sz) {
        int n = y >> 1; bool odd = (y & 1) != 0;
        int2 a = dovi_el_code_2(tex, int2(cx, odd ? n : n - 1), sz), b = dovi_el_code_2(tex, int2(cx, odd ? n + 1 : n), sz);
        return clamp(((odd ? (192 * a + 64 * b) : (64 * a + 192 * b)) + 128) >> 8, int2(0), int2(65535));
    }
    template <typename Tex> static inline int2 dovi_annexb_chroma(Tex tex, uint2 site, int2 sz) {
        int m = int(site.x >> 1), y = int(site.y);
        if ((site.x & 1u) == 0u) { return dovi_annexb_v_chroma(tex, m, y, sz); }
        int2 acc = int2(2048);
        for (int k = 0; k < 8; ++k) { acc += dovi_annexb_h_taps[k] * dovi_annexb_v_chroma(tex, m + k - 3, y, sz); }
        return clamp(acc >> 12, int2(0), int2(65535));
    }

    #ifdef DOVI_DEBUG_EL_VARIANTS
    #define DOVI_FLAG_DEBUG_COSITED_EL_CHROMA 0x4u
    #define DOVI_FLAG_DEBUG_ANNEXB_EL_LUMA    0x8u
    template <typename Tex> static inline int dovi_annexb_v_luma(Tex tex, int cx, int y, int2 sz) {
        int n = y >> 1;
        int v = (y & 1) == 0
            ? (-3 * dovi_el_code_1(tex, int2(cx, n - 2), sz) + 29 * dovi_el_code_1(tex, int2(cx, n - 1), sz)
               + 111 * dovi_el_code_1(tex, int2(cx, n), sz) - 9 * dovi_el_code_1(tex, int2(cx, n + 1), sz))
            : (-9 * dovi_el_code_1(tex, int2(cx, n - 1), sz) + 111 * dovi_el_code_1(tex, int2(cx, n), sz)
               + 29 * dovi_el_code_1(tex, int2(cx, n + 1), sz) - 3 * dovi_el_code_1(tex, int2(cx, n + 2), sz));
        return clamp((v + 64) >> 7, 0, 65535);
    }
    template <typename Tex> static inline int dovi_annexb_luma(Tex tex, uint2 gid, int2 sz) {
        int m = int(gid.x >> 1), y = int(gid.y);
        if ((gid.x & 1u) == 0u) { return dovi_annexb_v_luma(tex, m, y, sz); }
        int acc = 2048;
        for (int k = 0; k < 8; ++k) { acc += dovi_annexb_h_taps[k] * dovi_annexb_v_luma(tex, m + k - 3, y, sz); }
        return clamp(acc >> 12, 0, 65535);
    }
    #endif

    template <typename YOut>
    static inline void dovi_finish_luma(YOut out_y_tex, float pred, texture2d<ushort, access::sample> el_y_tex,
                                        constant struct DoviMetalParams& p, device const int* nlq_lut, uint2 gid) {
        int vdr_y = dovi_denormalize(pred, p.bl_max + 1u, p.vdr_scale, p.vdr_max);
        if ((p.flags & DOVI_FLAG_DISABLE_RESIDUAL) == 0u && p.nlq_y.nlq_method == DOVI_NLQ_METHOD_LINEAR && p.nlq_y.nlq_scale != 0) {
            int el_code;
    #ifdef DOVI_DEBUG_EL_VARIANTS
            if ((p.flags & DOVI_FLAG_DEBUG_ANNEXB_EL_LUMA) != 0u &&
                dovi_el_is_half(p.bl_width, p.el_width) && dovi_el_is_half(p.bl_height, p.el_height)) {
                el_code = dovi_annexb_luma(el_y_tex, gid, int2(p.el_width, p.el_height));
            } else
    #endif
            {
                el_code = dovi_el_code(dovi_upsample_el(el_y_tex, gid, uint2(p.bl_width, p.bl_height), uint2(p.el_width, p.el_height)));
            }
            vdr_y += dovi_inv_nlq(nlq_lut, 0u, el_code);
        }
        vdr_y = clamp(vdr_y, 0, int(p.vdr_max));
        ushort out_word = p.dither_mode == DOVI_DEBUG_RAW_VDR ? ushort(vdr_y << 4)
            : (p.dither_mode == DOVI_DITHER_FULL_PRECISION ? ushort(dovi_full_precision(vdr_y, p.vdr_scale, 64, 940))
               : ushort(dovi_quantize(vdr_y, p.vdr_scale, p.dither_mode, dovi_dither(gid, p.frame_index, uint2(0u, 0u)), 64, 940) << 6));
        out_y_tex.write(ushort4(out_word, 0, 0, 0), gid);
    }

    kernel void dovi_compose_luma(
        texture2d<ushort, access::read> bl_y_tex [[texture(0)]], texture2d<ushort, access::read> bl_uv_tex [[texture(1)]],
        texture2d<ushort, access::sample> el_y_tex [[texture(2)]], texture2d<ushort, access::write> out_y_tex [[texture(3)]],
        constant struct DoviMetalParams& p [[buffer(0)]], constant float* luma_lut [[buffer(1)]],
        device const int* nlq_lut [[buffer(2)]], device const float* mmr_table [[buffer(3)]], uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= p.bl_width || gid.y >= p.bl_height) { return; }
        int bl_y = int(bl_y_tex.read(gid).r >> 6);
        float pred;
        if ((p.flags & DOVI_FLAG_LUMA_MMR) == 0u) { pred = luma_lut[bl_y]; }
        else {
            float sc = float(p.bl_max + 1u);
            ushort4 uv = bl_uv_tex.read(uint2(gid.x >> 1, gid.y >> 1));
            pred = dovi_eval_curve(p.poly_y, mmr_table, p.poly_y, p.poly_cb, p.poly_cr, bl_y,
                                   float(bl_y) / sc, float(int(uv.r >> 6)) / sc, float(int(uv.g >> 6)) / sc, p.bl_max + 1u);
        }
        dovi_finish_luma(out_y_tex, pred, el_y_tex, p, nlq_lut, gid);
    }

    struct DoviChromaSite { int cb; int cr; };
    template <typename Tex> struct dovi_uv_plane;
    template <> struct dovi_uv_plane<texture2d<ushort, access::read> > {
        static ushort4 load(texture2d<ushort, access::read> t, uint2 p) { return t.read(p); }
    };
    template <> struct dovi_uv_plane<texture2d<ushort, access::write> > {
        static void store(texture2d<ushort, access::write> t, ushort4 v, uint2 p) { t.write(v, p); }
    };

    template <typename UVIn>
    static inline DoviChromaSite dovi_chroma_site(
        uint2 site, texture2d<ushort, access::read> bl_y_tex, UVIn bl_uv_tex, texture2d<ushort, access::read> el_uv_tex,
        constant struct DoviMetalParams &p, device const int* nlq_lut, device const float* mmr_table) {
        uint uv_w = (p.bl_width + 1u) / 2u, uv_h = (p.bl_height + 1u) / 2u;
        uint lx = min(site.x * 2u, p.bl_width - 1u), lxl = lx > 0u ? lx - 1u : 0u, lxr = min(lx + 1u, p.bl_width - 1u);
        int bl_y = 0;
        for (uint r = 0u; r < 2u; ++r) {
            uint ly = min(site.y * 2u + r, p.bl_height - 1u);
            int row = int(bl_y_tex.read(uint2(lxl, ly)).r >> 6) + 2 * int(bl_y_tex.read(uint2(lx, ly)).r >> 6)
                    + int(bl_y_tex.read(uint2(lxr, ly)).r >> 6);
            bl_y += (row + 2) >> 2;
        }
        bl_y = (bl_y + 1) >> 1;
        ushort4 bl_uv = dovi_uv_plane<UVIn>::load(bl_uv_tex, site);
        int bl_cb = int(bl_uv.r >> 6), bl_cr = int(bl_uv.g >> 6);
        float sc = float(p.bl_max + 1u), yn = float(bl_y) / sc, un = float(bl_cb) / sc, vn = float(bl_cr) / sc;
        int vdr_cb = dovi_denormalize(dovi_eval_curve(p.poly_cb, mmr_table + DOVI_MMR_TABLE_COMPONENT_STRIDE,
                                                      p.poly_y, p.poly_cb, p.poly_cr, bl_cb, yn, un, vn, p.bl_max + 1u),
                                      p.bl_max + 1u, p.vdr_scale, p.vdr_max);
        int vdr_cr = dovi_denormalize(dovi_eval_curve(p.poly_cr, mmr_table + 2 * DOVI_MMR_TABLE_COMPONENT_STRIDE,
                                                      p.poly_y, p.poly_cb, p.poly_cr, bl_cr, yn, un, vn, p.bl_max + 1u),
                                      p.bl_max + 1u, p.vdr_scale, p.vdr_max);
        if ((p.flags & DOVI_FLAG_DISABLE_RESIDUAL) == 0u) {
            bool cb_on = p.nlq_cb.nlq_method == DOVI_NLQ_METHOD_LINEAR && p.nlq_cb.nlq_scale != 0;
            bool cr_on = p.nlq_cr.nlq_method == DOVI_NLQ_METHOD_LINEAR && p.nlq_cr.nlq_scale != 0;
            if (cb_on || cr_on) {
                int2 el_uv_sz = int2(int((p.el_width + 1u) / 2u), int((p.el_height + 1u) / 2u));
                bool annexb = dovi_el_is_half(uv_w, uint(el_uv_sz.x)) && dovi_el_is_half(uv_h, uint(el_uv_sz.y));
    #ifdef DOVI_DEBUG_EL_VARIANTS
                if ((p.flags & DOVI_FLAG_DEBUG_COSITED_EL_CHROMA) != 0u) { annexb = false; }
    #endif
                int2 el_code;
                if (annexb) { el_code = dovi_annexb_chroma(el_uv_tex, site, el_uv_sz); }
                else {
                    float2 el = dovi_upsample_el_uv(el_uv_tex, site, uint2(uv_w, uv_h), uint2(el_uv_sz));
                    el_code = int2(dovi_el_code(el.x), dovi_el_code(el.y));
                }
                if (cb_on) { vdr_cb += dovi_inv_nlq(nlq_lut, 1u, el_code.x); }
                if (cr_on) { vdr_cr += dovi_inv_nlq(nlq_lut, 2u, el_code.y); }
            }
        }
        return DoviChromaSite{ clamp(vdr_cb, 0, int(p.vdr_max)), clamp(vdr_cr, 0, int(p.vdr_max)) };
    }

    template <typename UVOut>
    static inline void dovi_write_chroma(UVOut out_uv_tex, uint2 gid, int vdr_cb, int vdr_cr, constant struct DoviMetalParams &p) {
        ushort cb_w, cr_w;
        if (p.dither_mode == DOVI_DEBUG_RAW_VDR) { cb_w = ushort(vdr_cb << 4); cr_w = ushort(vdr_cr << 4); }
        else if (p.dither_mode == DOVI_DITHER_FULL_PRECISION) {
            cb_w = ushort(dovi_full_precision(vdr_cb, p.vdr_scale, 64, 960));
            cr_w = ushort(dovi_full_precision(vdr_cr, p.vdr_scale, 64, 960));
        } else {
            cb_w = ushort(dovi_quantize(vdr_cb, p.vdr_scale, p.dither_mode, dovi_dither(gid, p.frame_index, uint2(1u, 0u)), 64, 960) << 6);
            cr_w = ushort(dovi_quantize(vdr_cr, p.vdr_scale, p.dither_mode, dovi_dither(gid, p.frame_index, uint2(1u, 1u)), 64, 960) << 6);
        }
        dovi_uv_plane<UVOut>::store(out_uv_tex, ushort4(cb_w, cr_w, 0, 0), gid);
    }

    template <typename UVIn, typename UVOut>
    static inline void dovi_compose_chroma_plane(
        texture2d<ushort, access::read> bl_y_tex, UVIn bl_uv_tex, texture2d<ushort, access::read> el_uv_tex,
        UVOut out_uv_tex, constant struct DoviMetalParams& p, device const int* nlq_lut, device const float* mmr_table, uint2 gid) {
        if (gid.x >= (p.bl_width + 1u) / 2u || gid.y >= (p.bl_height + 1u) / 2u) { return; }
        DoviChromaSite s = dovi_chroma_site(gid, bl_y_tex, bl_uv_tex, el_uv_tex, p, nlq_lut, mmr_table);
        dovi_write_chroma(out_uv_tex, gid, s.cb, s.cr, p);
    }

    kernel void dovi_compose_chroma(
        texture2d<ushort, access::read> bl_y_tex [[texture(0)]], texture2d<ushort, access::read> bl_uv_tex [[texture(1)]],
        texture2d<ushort, access::read> el_uv_tex [[texture(2)]], texture2d<ushort, access::write> out_uv_tex [[texture(3)]],
        constant struct DoviMetalParams& p [[buffer(0)]], device const int* nlq_lut [[buffer(2)]],
        device const float* mmr_table [[buffer(3)]], uint2 gid [[thread_position_in_grid]]) {
        dovi_compose_chroma_plane(bl_y_tex, bl_uv_tex, el_uv_tex, out_uv_tex, p, nlq_lut, mmr_table, gid);
    }
    """

    /// Experimental 4:2:2 / 4:4:4 step-up kernels and the unit-test ABI layout probe (compiled lazily on demand).
    static let extraKernels = """
    static inline DoviChromaSite dovi_output_site(
        uint2 site, texture2d<ushort, access::read> bl_y_tex, texture2d<ushort, access::read> bl_uv_tex,
        texture2d<ushort, access::read> el_uv_tex, constant struct DoviMetalParams &p,
        device const int* nlq_lut, device const float* mmr_table) {
        DoviChromaSite s = dovi_chroma_site(site, bl_y_tex, bl_uv_tex, el_uv_tex, p, nlq_lut, mmr_table);
        int lo = int(64u * p.vdr_scale), hi = int(960u * p.vdr_scale);
        s.cb = clamp(s.cb, lo, hi); s.cr = clamp(s.cr, lo, hi);
        return s;
    }

    kernel void dovi_compose_chroma_422(
        texture2d<ushort, access::read> bl_y_tex [[texture(0)]], texture2d<ushort, access::read> bl_uv_tex [[texture(1)]],
        texture2d<ushort, access::read> el_uv_tex [[texture(2)]], texture2d<ushort, access::write> out_uv_tex [[texture(3)]],
        constant struct DoviMetalParams& p [[buffer(0)]], device const int* nlq_lut [[buffer(2)]],
        device const float* mmr_table [[buffer(3)]], uint2 gid [[thread_position_in_grid]]) {
        uint uv_w = (p.bl_width + 1u) / 2u, uv_h = (p.bl_height + 1u) / 2u;
        if (gid.x >= uv_w || gid.y >= p.bl_height) { return; }
        uint sy = gid.y / 2u, oy = (gid.y & 1u) != 0u ? min(sy + 1u, uv_h - 1u) : sy;
        DoviChromaSite a = dovi_output_site(uint2(gid.x, sy), bl_y_tex, bl_uv_tex, el_uv_tex, p, nlq_lut, mmr_table);
        DoviChromaSite b = dovi_output_site(uint2(gid.x, oy), bl_y_tex, bl_uv_tex, el_uv_tex, p, nlq_lut, mmr_table);
        dovi_write_chroma(out_uv_tex, gid, (a.cb + b.cb + 1) >> 1, (a.cr + b.cr + 1) >> 1, p);
    }

    #define DOVI_444_TILE  16u
    #define DOVI_444_SITES ((DOVI_444_TILE / 2u) + 1u)

    [[max_total_threads_per_threadgroup(256)]]
    kernel void dovi_compose_chroma_444(
        texture2d<ushort, access::read> bl_y_tex [[texture(0)]], texture2d<ushort, access::read> bl_uv_tex [[texture(1)]],
        texture2d<ushort, access::read> el_uv_tex [[texture(2)]], texture2d<ushort, access::write> out_uv_tex [[texture(3)]],
        constant struct DoviMetalParams& p [[buffer(0)]], device const int* nlq_lut [[buffer(2)]],
        device const float* mmr_table [[buffer(3)]], uint2 gid [[thread_position_in_grid]], uint2 tid [[thread_position_in_threadgroup]],
        uint2 tgid [[threadgroup_position_in_grid]], uint2 tg_dim [[threads_per_threadgroup]]) {
        uint uv_w = (p.bl_width + 1u) / 2u, uv_h = (p.bl_height + 1u) / 2u;
        threadgroup int tile_cb[DOVI_444_SITES * DOVI_444_SITES], tile_cr[DOVI_444_SITES * DOVI_444_SITES];
        uint sx0 = tgid.x * (DOVI_444_TILE / 2u), sy0 = tgid.y * (DOVI_444_TILE / 2u);
        uint lane = tid.y * tg_dim.x + tid.x, lanes = tg_dim.x * tg_dim.y;
        for (uint i = lane; i < DOVI_444_SITES * DOVI_444_SITES; i += lanes) {
            uint2 site = uint2(min(sx0 + i % DOVI_444_SITES, uv_w - 1u), min(sy0 + i / DOVI_444_SITES, uv_h - 1u));
            DoviChromaSite s = dovi_output_site(site, bl_y_tex, bl_uv_tex, el_uv_tex, p, nlq_lut, mmr_table);
            tile_cb[i] = s.cb; tile_cr[i] = s.cr;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (gid.x >= p.bl_width || gid.y >= p.bl_height) { return; }
        uint sx = tid.x / 2u, sy = tid.y / 2u, ox = (tid.x & 1u) != 0u ? sx + 1u : sx, oy = (tid.y & 1u) != 0u ? sy + 1u : sy;
        uint ia = sy * DOVI_444_SITES + sx, ib = sy * DOVI_444_SITES + ox, ic = oy * DOVI_444_SITES + sx, id = oy * DOVI_444_SITES + ox;
        dovi_write_chroma(out_uv_tex, gid, (tile_cb[ia] + tile_cb[ib] + tile_cb[ic] + tile_cb[id] + 2) >> 2,
                          (tile_cr[ia] + tile_cr[ib] + tile_cr[ic] + tile_cr[id] + 2) >> 2, p);
    }

    static inline void dovi_probe_component(device uint* out, uint b, constant struct DoviPolynomialParams& poly,
                                            constant struct DoviMmrParams& mmr, constant struct DoviNlqParams& nlq) {
        out[b+0] = poly.pivots[0]; out[b+1] = poly.pivots[1]; out[b+2] = poly.method[0]; out[b+3] = poly.order[0];
        out[b+4] = uint(poly.coef[0][0]); out[b+5] = uint(poly.coef[0][1]); out[b+6] = uint(poly.coef[1][0]); out[b+7] = poly.coef_shift[0];
        out[b+8] = uint(mmr.mmr_constant[0]); out[b+9] = uint(mmr.coef[0][0]); out[b+10] = uint(mmr.coef[0][1]); out[b+11] = uint(mmr.coef[1][0]);
        out[b+12] = nlq.nlq_method; out[b+13] = uint(nlq.nlq_offset); out[b+14] = uint(nlq.nlq_scale); out[b+15] = uint(nlq.nlq_threshold);
        out[b+16] = nlq.nlq_shift; out[b+17] = uint(nlq.vdr_in_max); out[b+18] = nlq.nlq_pivots[0]; out[b+19] = nlq.nlq_pivots[1];
    }

    kernel void dovi_layout_probe(constant struct DoviMetalParams& p [[buffer(0)]],
                                  device uint* out [[buffer(1)]], uint tid [[thread_position_in_grid]]) {
        if (tid != 0u) { return; }
        out[0] = uint(sizeof(struct DoviMetalParams));
        out[1] = p.bl_width; out[2] = p.bl_height; out[3] = p.el_width; out[4] = p.el_height;
        out[5] = p.target_mode; out[6] = p.dither_mode; out[7] = p.frame_index; out[8] = p.flags;
        out[9] = p.poly_y.num_pivots; out[10] = p.poly_y.pivots[8]; out[11] = p.poly_y.method[7]; out[12] = p.poly_y.order[7];
        out[13] = uint(p.poly_y.coef[7][2]); out[14] = p.poly_y.coef_shift[7]; out[15] = uint(p.mmr_y.mmr_constant[7]);
        out[16] = uint(p.mmr_y.coef[7][20]); out[17] = p.mmr_y.coef_shift; out[18] = uint(p.nlq_y.vdr_in_max); out[19] = p.nlq_y.nlq_pivots[1];
        out[20] = p.poly_cb.num_pivots; out[21] = p.poly_cb.coef_shift[7]; out[22] = uint(p.mmr_cb.coef[7][20]);
        out[23] = p.mmr_cb.coef_shift; out[24] = p.nlq_cb.nlq_pivots[1];
        out[25] = p.poly_cr.num_pivots; out[26] = p.poly_cr.coef_shift[7]; out[27] = uint(p.mmr_cr.coef[7][20]);
        out[28] = p.mmr_cr.coef_shift; out[29] = p.nlq_cr.nlq_pivots[1];
        out[30] = p.min_pq; out[31] = p.max_pq; out[32] = p.avg_pq; out[33] = p.bl_max; out[34] = p.vdr_max; out[35] = p.vdr_scale;
        dovi_probe_component(out, 36u, p.poly_y, p.mmr_y, p.nlq_y);
        dovi_probe_component(out, 56u, p.poly_cb, p.mmr_cb, p.nlq_cb);
        dovi_probe_component(out, 76u, p.poly_cr, p.mmr_cr, p.nlq_cr);
    }
    """

    static var kernels: String { coreKernels + "\n" + extraKernels }

    /// Tier 2 read_write in-place kernels. Luma in-place omits bl_uv_tex and mmr_table (luma MMR is refused in-place).
    static let inPlaceKernels = """
    template <> struct dovi_uv_plane<texture2d<uint, access::read_write> > {
        static ushort4 load(texture2d<uint, access::read_write> t, uint2 p) {
            uint pair = t.read(p).r; return ushort4(ushort(pair & 0xFFFFu), ushort(pair >> 16), 0, 0);
        }
        static void store(texture2d<uint, access::read_write> t, ushort4 v, uint2 p) {
            t.write(uint4(uint(v.r) | (uint(v.g) << 16), 0u, 0u, 0u), p);
        }
    };

    kernel void dovi_compose_luma_in_place(
        texture2d<ushort, access::read_write> y_tex [[texture(0)]], texture2d<ushort, access::sample> el_y_tex [[texture(1)]],
        constant struct DoviMetalParams& p [[buffer(0)]], constant float* luma_lut [[buffer(1)]],
        device const int* nlq_lut [[buffer(2)]], uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= p.bl_width || gid.y >= p.bl_height) { return; }
        dovi_finish_luma(y_tex, luma_lut[int(y_tex.read(gid).r >> 6)], el_y_tex, p, nlq_lut, gid);
    }

    kernel void dovi_compose_chroma_in_place(
        texture2d<ushort, access::read> bl_y_tex [[texture(0)]], texture2d<uint, access::read_write> uv_tex [[texture(1)]],
        texture2d<ushort, access::read> el_uv_tex [[texture(2)]], constant struct DoviMetalParams& p [[buffer(0)]],
        device const int* nlq_lut [[buffer(2)]], device const float* mmr_table [[buffer(3)]], uint2 gid [[thread_position_in_grid]]) {
        dovi_compose_chroma_plane(bl_y_tex, uv_tex, el_uv_tex, uv_tex, p, nlq_lut, mmr_table, gid);
    }
    """

    private static var header: String {
        #if DEBUG
        preamble + "\n#define DOVI_DEBUG_EL_VARIANTS 1\n" + sharedStructs + "\n"
        #else
        preamble + "\n" + sharedStructs + "\n"
        #endif
    }

    static var poolSource: String { header + kernels + "\n" }
    static var source: String { poolSource + inPlaceKernels + "\n" }
    static func source(includingInPlace: Bool) -> String { includingInPlace ? source : poolSource }
    static func coreSource(includingInPlace: Bool) -> String {
        header + coreKernels + "\n" + (includingInPlace ? inPlaceKernels + "\n" : "")
    }
}
#endif
