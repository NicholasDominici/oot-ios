// The present: the frame drawn into the drawable, cropped (nvn_mtl.m present_pipeline). One fragment function per route (nvn_mtl.m present_route), chosen from the window's format and
// the drawable's:
//   fs           an 8-bit window into an 8-bit drawable: the stored colour bytes, alpha 1 (the SDR present)
//   fs_hdr_itm   an 8-bit window into the RGBA16Float EDR drawable: sRGB decode, then BT.2446 Method A, a target luminance never below SDR's, applied in ICtCp (1.0 = the screen's SDR white)
//   fs_pq_linear a PQ (BT.2100) window into the EDR drawable: PQ decode, divided by the paper white vi reports, so that white is EDR 1.0, BT.2020 to BT.709 (extended: no clip)
//   fs_pq_to_sdr a PQ window into an 8-bit drawable or capture: PQ decode, / paper white, BT.2020 to BT.709, clipped to 1, sRGB encode
// The inverse tone map and the PQ curves are ported from mtld3d (unix/unix/src/metal/present.msl); P_SDR follows BT.2446's formula for 100 nits (mtld3d's 5.4395 is 87 nits)
#include <metal_stdlib>
using namespace metal;
struct V { float4 p [[position]]; float2 uv; };
vertex V vs(uint id [[vertex_id]]) { float2 uv = float2((id << 1) & 2, id & 2); V o; o.p = float4(uv * float2(2, -2) + float2(-1, 1), 0, 1); o.uv = uv; return o; }
// 24 floats (nvn_mtl.m present_uniforms): the crop's rectangle and its clamped edges in texture coordinates; BT.2446's terms for the peak L_HDR in nits (mtld3d hdr_uniforms:
// L_HDR, p_hdr = 1 + 32 (L_HDR / 10000)^(1/2.4), log2 p_hdr, 1 / (p_hdr - 1)); x: the paper white W in nits, which both HDR routes divide by, then spare; brect + fx for save-state load ripple
struct Crop { float4 rect; float4 edge; float4 itm; float4 pq; float4 brect; float4 fx; };
// Minification: texels per pixel the filter widens to at most (smaller pictures alias a little again). A radius-1 tent
// spans at most 2 * 3 = 6 texels an axis (3 bilinear fetches, 9 in 2D; at most 4 in 2D up to 2:1).
constant float MINIFY_SCALE_MAX = 3;
// Non-negative tent (radius 1, in pixels of the picture as shown): exact with hardware bilinear pairing (no negative lobes
// that cross zero within a pair), 4 fetches a pixel up to 2:1 and at most 9 up to 3:1.
static float tent(float x) { return max(1.0 - abs(x), 0.0); }
// One tap along an axis: texels a and a + 1 of the tent around centre p (texel units) for scale s, taken by one bilinear
// fetch at their weighted centroid, clamped to the crop's [lo, hi] texel centres and converted to normalized uv.
static float minify_pair(int a, int last, float p, float s, float lo, float hi, float inv_size, thread float &pos) {
    float wa = tent((float(a) + 0.5 - p) / s);
    float wb = a + 1 <= last ? tent((float(a) + 1.5 - p) / s) : 0.0;
    float w = wa + wb;
    pos = clamp(float(a) + 0.5 + (w > 1e-6 ? wb / w : 0.5), lo, hi) * inv_size;
    return w;
}
// Builds up to 3 bilinear taps (pos in normalized uv, normalized wgt) for one axis in registers (no dynamic array indexing,
// avoiding stack spills on Apple GPUs). A non-minified axis takes one bilinear tap.
static void minify_axis(float step, float p, float lo, float hi, float inv_size, thread float3 &pos, thread float3 &wgt) {
    if (step < 1.001) { pos = float3(clamp(p, lo, hi) * inv_size, 0.0, 0.0); wgt = float3(1.0, 0.0, 0.0); return; }
    float s = min(step, MINIFY_SCALE_MAX);
    int i0 = int(floor(p - 0.5 - s)) + 1, last = min(int(ceil(p - 0.5 + s)) - 1, i0 + 5);
    float p0 = 0.0, p1 = 0.0, p2 = 0.0;
    float w0 = minify_pair(i0, last, p, s, lo, hi, inv_size, p0);
    float w1 = i0 + 2 <= last ? minify_pair(i0 + 2, last, p, s, lo, hi, inv_size, p1) : 0.0;
    float w2 = i0 + 4 <= last ? minify_pair(i0 + 4, last, p, s, lo, hi, inv_size, p2) : 0.0;
    float wsum = w0 + w1 + w2;
    if (wsum <= 1e-6) { pos = float3(clamp(p, lo, hi) * inv_size, 0.0, 0.0); wgt = float3(1.0, 0.0, 0.0); return; }
    pos = float3(p0, p1, p2);
    wgt = float3(w0, w1, w2) / wsum;
}
static float4 sample_row(texture2d<float> t, sampler s, float3 px, float3 wx, float py) {
    float4 r = wx.x * t.sample(s, float2(px.x, py));
    if (wx.y > 0.0) r += wx.y * t.sample(s, float2(px.y, py));
    if (wx.z > 0.0) r += wx.z * t.sample(s, float2(px.z, py));
    return r;
}
// A picture shown at its size or larger takes one bilinear tap. One shown smaller (e.g. a 2560x1440 frame in a 1920x1080
// rectangle or a 1280x720 window) is filtered over each pixel's footprint with a separable tent kernel stretched by the
// scale, two texels an axis per bilinear fetch: one bilinear tap weighs texels unevenly by pixel-centre phase, so edges
// stair-step and crawl as they move (minification aliasing), and past 2:1 texels are skipped entirely. Fetches stay within
// the crop (edge: its first and last texel centres in uv). Output alpha is forced to 1.0: Switch scan-out ignores swapchain
// alpha, and a non-opaque CAMetalLayer (DM_MAC_COMPOSITED / mirrored fullscreen) composites against the window backing.
// Every route samples through it, so the HDR routes filter the window's stored values (sRGB or PQ codes) as fs does
static float4 src_sample(V in, texture2d<float> t, sampler s, constant Crop& c) {
    float2 uv = in.uv * c.rect.zw + c.rect.xy;
    float2 size = float2(t.get_width(), t.get_height());
    float2 step = abs(float2(dfdx(uv.x), dfdy(uv.y))) * size;   // texels per pixel: uv is linear over the triangle, so the derivatives are exact
    if (step.x < 1.001 && step.y < 1.001) return float4(t.sample(s, clamp(uv, c.edge.xy, c.edge.zw)).rgb, 1.0);
    float2 inv_size = 1.0 / size, p = uv * size;
    float2 lo = min(c.edge.xy, c.edge.zw) * size, hi = max(c.edge.xy, c.edge.zw) * size;   // first and last texel centres of the crop, texel units
    float3 px, wx, py, wy;
    minify_axis(step.x, p.x, lo.x, hi.x, inv_size.x, px, wx);
    minify_axis(step.y, p.y, lo.y, hi.y, inv_size.y, py, wy);
    float4 sum = wy.x * sample_row(t, s, px, wx, py.x);
    if (wy.y > 0.0) sum += wy.y * sample_row(t, s, px, wx, py.y);
    if (wy.z > 0.0) sum += wy.z * sample_row(t, s, px, wx, py.z);
    return float4(sum.rgb, 1.0);
}
static float3 siri_palette(float a) {
    float3 c = 0.52 + 0.48 * cos(6.2831853 * (a + float3(0.00, 0.28, 0.58)));
    return pow(clamp(c, 0.0, 1.0), float3(0.85));
}
static float4 ss_ripple_sample(V in, texture2d<float> t, texture2d<float> prevT, sampler s, constant Crop& c) {
    float prog = c.fx.x;
    if (prog <= 0.0001 || prog >= 0.9999) { return src_sample(in, t, s, c); }
    float aspect = max(c.fx.y, 0.5);
    float hasPrev = c.fx.z;
    float2 p = in.uv - float2(0.5, 0.5);
    float2 pa = float2(p.x * aspect, p.y);
    float dist = length(pa);
    float maxR = length(float2(0.5 * aspect, 0.5));
    float2 dir = (dist > 1e-4) ? (pa / dist) : float2(0.0, 0.0);
    float2 dirUV = float2(dir.x / aspect, dir.y);
    float ease = 1.0 - pow(1.0 - prog, 2.35);
    float waveR = ease * (maxR + 0.32);
    float rel = dist - waveR;
    float envFront = exp(-(rel * rel) / 0.016);
    float behindMask = smoothstep(0.04, -0.04, rel) * exp(-max(-rel, 0.0) * 3.4);
    float decay = smoothstep(1.0, 0.10, prog);
    float env = (envFront * 0.95 + behindMask * 0.55) * decay;
    float phase = rel * 38.0;
    float slope = cos(phase) * env;
    float wobble = sin(dist * 26.0 - prog * 24.0) * exp(-dist * 1.4) * (1.0 - prog) * (1.0 - prog) * 0.30;
    float disp = (slope * 0.036 + wobble * 0.014);
    float borderSafe = smoothstep(0.0, 0.06, min(min(in.uv.x, 1.0 - in.uv.x), min(in.uv.y, 1.0 - in.uv.y)));
    float2 offR = dirUV * (disp * 1.32) * borderSafe;
    float2 offG = dirUV * (disp * 1.00) * borderSafe;
    float2 offB = dirUV * (disp * 0.68) * borderSafe;
    float2 uR = clamp((in.uv + offR) * c.rect.zw + c.rect.xy, c.edge.xy, c.edge.zw);
    float2 uG = clamp((in.uv + offG) * c.rect.zw + c.rect.xy, c.edge.xy, c.edge.zw);
    float2 uB = clamp((in.uv + offB) * c.rect.zw + c.rect.xy, c.edge.xy, c.edge.zw);
    float3 afterCol = float3(t.sample(s, uR).r, t.sample(s, uG).g, t.sample(s, uB).b);
    float3 col = afterCol;
    if (hasPrev > 0.5) {
        float2 bmin = min(c.brect.xy, c.brect.xy + c.brect.zw) + float2(0.001);
        float2 bmax = max(c.brect.xy, c.brect.xy + c.brect.zw) - float2(0.001);
        float2 pR = clamp((in.uv + offR * 1.15) * c.brect.zw + c.brect.xy, bmin, bmax);
        float2 pG = clamp((in.uv + offG * 1.15) * c.brect.zw + c.brect.xy, bmin, bmax);
        float2 pB = clamp((in.uv + offB * 1.15) * c.brect.zw + c.brect.xy, bmin, bmax);
        float3 beforeCol = float3(prevT.sample(s, pR).r, prevT.sample(s, pG).g, prevT.sample(s, pB).b);
        float reveal = smoothstep(waveR + 0.085, waveR - 0.065, dist);
        col = mix(beforeCol, afterCol, reveal);
    }
    float ang = atan2(pa.y, pa.x) / 6.2831853;
    float3 siriWave = siri_palette(ang * 1.35 + prog * 1.10 - dist * 0.45);
    float crest = pow(abs(slope), 1.35) * smoothstep(0.0, 0.14, prog);
    col = mix(col, 1.0 - (1.0 - col) * (1.0 - siriWave * 0.72), clamp(crest * 0.62, 0.0, 0.58));
    float2 eDist = min(in.uv, 1.0 - in.uv);
    float edgeProx = min(eDist.x * aspect, eDist.y);
    float edgePulse = sin(prog * 3.14159265) * smoothstep(1.0, 0.18, prog);
    float innerGlow = exp(-edgeProx * 12.5) * 0.52 * edgePulse;
    float rimGlow   = exp(-edgeProx * 38.0) * 0.78 * edgePulse;
    float3 siriEdge = siri_palette(ang * 1.15 - prog * 1.35 + sin(ang * 12.566 + prog * 6.0) * 0.06);
    float glowW = clamp(innerGlow + rimGlow, 0.0, 0.82);
    col = mix(col, 1.0 - (1.0 - col) * (1.0 - siriEdge), glowW * 0.68);
    col += siriEdge * (rimGlow * 0.26);
    return float4(clamp(col, 0.0, 1.0), 1.0);
}
fragment float4 fs(V in [[stage_in]], texture2d<float> t [[texture(0)]], texture2d<float> prevT [[texture(1)]], sampler s [[sampler(0)]], constant Crop& c [[buffer(0)]]) { return ss_ripple_sample(in, t, prevT, s, c); }

// BT.2446-A's SDR white is L_SDR = 100 nits (input 1.0)
constant float P_SDR = 5.6969577f;   // 1 + 32 * (L_SDR / 10000)^(1/2.4)
constant float LOG_P_SDR = 1.7399323f;   // log(P_SDR)
static float3 srgb_eotf(float3 e) { return select(pow((e + 0.055f) / 1.055f, float3(2.4f)), e / 12.92f, e <= float3(0.04045f)); }
static float3 srgb_oetf(float3 l) { return select(1.055f * pow(l, float3(1.0f / 2.4f)) - 0.055f, l * 12.92f, l <= float3(0.0031308f)); }
// BT.709 linear -> LMS (through BT.2020) and LMS-PQ -> ICtCp (BT.2100-2), column-major (each spec row is a column here), and their exact inverses (mtld3d's LMS -> BT.709
// is off by 7e-4, which leaves a pixel kept at its SDR luminance 0.03 % darker)
constant float3x3 M_BT709_TO_LMS = float3x3(float3(0.2958197875977f, 0.1562652587891f, 0.0351760864258f), float3(0.6230921020508f, 0.7272338867188f, 0.1564789062500f),
                                            float3(0.0810847778320f, 0.1164960937500f, 0.8083459472656f));
constant float3x3 M_LMS_TO_BT709 = float3x3(float3(6.1740117436f, -1.3246879448f, -0.0122371492f), float3(-5.3216416751f, 2.5608829838f, -0.2641562583f),
                                            float3(0.1476250327f, -0.2361870399f, 1.2763909094f));
constant float3x3 M_LMS_PQ_TO_ICTCP = float3x3(float3(0.5f, 1.61370003f, 4.37806224f), float3(0.5f, -3.32339620f, -4.24553966f), float3(0.0f, 1.70969617f, -0.13252264f));
constant float3x3 M_ICTCP_TO_LMS_PQ = float3x3(float3(1.0000000067f, 0.9999999933f, 0.9999999808f), float3(0.0086064749f, -0.0086064749f, 0.5600462947f),
                                               float3(0.1110335352f, -0.1110335352f, -0.3206319682f));
// BT.2020 linear -> BT.709 linear (BT.2087), column-major
constant float3x3 M_BT2020_TO_BT709 = float3x3(float3(1.6604910f, -0.1245505f, -0.0181508f), float3(-0.5876411f, 1.1328999f, -0.1005789f), float3(-0.0728499f, -0.0083494f, 1.1187297f));
// SMPTE ST 2084: nits (0..10000) <-> PQ code (0..1)
constant float PQ_M1 = 2610.0f / 16384.0f, PQ_M2 = 2523.0f / 4096.0f * 128.0f, PQ_C1 = 3424.0f / 4096.0f, PQ_C2 = 2413.0f / 4096.0f * 32.0f, PQ_C3 = 2392.0f / 4096.0f * 32.0f;
static float3 pq_oetf(float3 nits) { float3 y = pow(max(nits, 0.0f) / 10000.0f, float3(PQ_M1)); return pow((PQ_C1 + PQ_C2 * y) / (1.0f + PQ_C3 * y), float3(PQ_M2)); }
static float3 pq_eotf(float3 pq) {
    float3 e = pow(max(pq, 0.0f), float3(1.0f / PQ_M2));
    return 10000.0f * pow(max(e - PQ_C1, 0.0f) / max(PQ_C2 - PQ_C3 * e, 1e-20f), float3(1.0f / PQ_M1));
}
// BT.2446 Method A: the luminance of an SDR pixel (1.0 = L_SDR) to HDR nits for the peak u.x = L_HDR (u: L_HDR, p_hdr, log2 p_hdr, 1 / (p_hdr - 1))
static float bt2446_a(float y_sdr, float4 u) {
    float yp_c = log(pow(y_sdr, 1.0f / 2.4f) * (P_SDR - 1.0f) + 1.0f) / LOG_P_SDR;
    float yp_0 = yp_c / 1.0770f, yp_1 = (-2.7811f + sqrt(max(4.83307641f - 4.604f * yp_c, 0.0f))) / -2.302f, yp_2 = (yp_c - 0.5f) / 0.5f;
    float yp_p = yp_0 <= 0.7399f ? yp_0 : yp_2 >= 0.9909f ? yp_2 : yp_1;
    return pow((exp2(yp_p * u.z) - 1.0f) * u.w, 2.4f) * u.x;
}
// The inverse tone map of an 8-bit window: Method A takes the SDR picture as L_SDR = 100 nits, and its output in nits is divided by the paper white W (c.pq.x), so EDR 1.0 is
// the screen's SDR white on both HDR routes. L_HDR (c.itm.x, nvn_mtl.m hdr_itm_lhdr) is the headroom x W within PQ's range (10000 nits), so white shows at the headroom.
// Where Method A is darker than SDR (L_HDR below about 1000), each pixel takes a smooth maximum of both luminances in ln luminance, max(a, b) + k h^2 / 4 with
// h = max(k - |a - b|, 0) / k and width k = min(ITM_SMOOTH, L_HDR / W - 1): never below either curve, its slope continuous where they cross, and the SDR picture itself at a
// headroom of 1. The new luminance scales the pixel's I, Ct and Cp (taken at W nits a unit) by one ratio, PQ(Y_out) / PQ(Y x W), which keeps its ICtCp hue angle; a strong
// primary can leave the gamut and is clipped at 0. The matrices assume BT.709 primaries, which the HDR layer (kCGColorSpaceExtendedLinearSRGB) shows as the SDR layer (kCGColorSpaceSRGB) shows its bytes. Alpha is 1:
// the Switch's scan-out ignores the window's alpha. The numbers behind ITM_SMOOTH and the ranges: docs/reference/rendering.md, HDR output
constant float ITM_SMOOTH = 0.12f;   // ln luminance: under the smallest gap of Method A over SDR at L_HDR 1000 for an 8-bit grey code (0.134 at code 1; wider above 1000)
fragment float4 fs_hdr_itm(V in [[stage_in]], texture2d<float> t [[texture(0)]], texture2d<float> prevT [[texture(1)]], sampler s [[sampler(0)]], constant Crop& c [[buffer(0)]]) {
    float3 lin = srgb_eotf(saturate(ss_ripple_sample(in, t, prevT, s, c).rgb));
    float w = c.pq.x, y = max(dot(lin, float3(0.2126f, 0.7152f, 0.0722f)), 1e-20f), ys = y * w, ya = max(bt2446_a(y, c.itm), 1e-30f);
    float k = clamp(c.itm.x / w - 1.0f, 0.0f, ITM_SMOOTH), a = log(ys), b = log(ya);
    if (b <= a - k) return float4(lin, 1);
    float h = k > 0.0f ? max(k - abs(a - b), 0.0f) / k : 0.0f, yo = exp(max(a, b) + k * h * h * 0.25f);
    float r = pq_oetf(float3(yo)).x / max(pq_oetf(float3(ys)).x, 1e-9f);
    float3 ictcp = M_LMS_PQ_TO_ICTCP * pq_oetf(M_BT709_TO_LMS * (lin * w));
    return float4(max(M_LMS_TO_BT709 * pq_eotf(M_ICTCP_TO_LMS_PQ * (ictcp * r)), 0.0f) / w, 1);
}
// The PQ window in linear BT.709 values, which the HDR layer (kCGColorSpaceExtendedLinearSRGB, as for fs_hdr_itm) shows as the SDR present shows its bytes. A colour
// outside BT.709 keeps its negative values, which the extended colour space shows as the colour the game drew
fragment float4 fs_pq_linear(V in [[stage_in]], texture2d<float> t [[texture(0)]], texture2d<float> prevT [[texture(1)]], sampler s [[sampler(0)]], constant Crop& c [[buffer(0)]]) {
    return float4(M_BT2020_TO_BT709 * (pq_eotf(ss_ripple_sample(in, t, prevT, s, c).rgb) / c.pq.x), 1);
}
fragment float4 fs_pq_to_sdr(V in [[stage_in]], texture2d<float> t [[texture(0)]], texture2d<float> prevT [[texture(1)]], sampler s [[sampler(0)]], constant Crop& c [[buffer(0)]]) {
    return float4(srgb_oetf(saturate(M_BT2020_TO_BT709 * (pq_eotf(ss_ripple_sample(in, t, prevT, s, c).rgb) / c.pq.x))), 1);
}
