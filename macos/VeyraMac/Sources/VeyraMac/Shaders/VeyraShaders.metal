// SPDX-License-Identifier: GPL-3.0-only
// Veyra-NRVideo macOS 27.x Metal Shader Pipeline
// Ports of Veyra HLSL kernels to Apple Silicon Metal Shading Language, fused for bandwidth
// (fanless MacBook Air: every full-frame RGBA16F round trip costs ~33 MB at 1080p/1440p):
//  1. frontEnd     : NV12/BGRA/linear ingest + Bilateral VideoDenoise + ColorGrade/3D LUT/EDR
//                    (+ optional original copy for split compare, + FXAA luma in alpha) — ONE pass
//  2. colorDetail  : Texture / Clarity / Dark-Channel Dehaze (skipped when neutral)
//  3. fxaaResolve  : FXAA 3.11 presets 3/4/5, luma read from alpha (no separate luma pass)
//  4. MetalFX Spatial (Swift side)
//  5. postProcess  : RCAS sharpen + HUD protection composite for FG midframes — ONE pass
//  6. present      : aspect-fit + split compare + EDR output
// Compiled with MTLMathMode.relaxed so isnan/isinf guards are honoured.

#include <metal_stdlib>
using namespace metal;

// -----------------------------------------------------------------------------
// Shared math & color helpers
// -----------------------------------------------------------------------------

constant float3 kLuma709 = float3(0.2126, 0.7152, 0.0722);
constant float kColorMidGrey = 0.18;
constant float kColorLogStops = 10.0;

inline float3 srgbToLinear(float3 c) {
    float3 s = max(c, 0.0);
    float3 low = s / 12.92;
    float3 high = pow((s + 0.055) / 1.055, 2.4);
    return select(high, low, s <= 0.04045);
}

inline float3 linearToSrgb(float3 c) {
    float3 s = max(c, 0.0);
    float3 low = s * 12.92;
    float3 high = 1.055 * pow(max(s, 1e-6), 1.0 / 2.4) - 0.055;
    return select(high, low, s <= 0.0031308);
}

inline float3 encodeLog(float3 lin) {
    return log2(max(lin, 1e-5) / kColorMidGrey) / kColorLogStops + 0.5;
}

inline float3 decodeLog(float3 enc) {
    return kColorMidGrey * exp2((enc - 0.5) * kColorLogStops);
}

inline float perceptualLuma(float3 lin) {
    float y = max(dot(max(lin, 0.0), kLuma709), 1e-8);
    // Perceptual gamma 2.2 encoding for edge detection (matches AntiAlias.hlsli)
    return pow(y, 1.0 / 2.2);
}

inline float3 sanitize(float3 c) {
    c = select(c, float3(0.0), isnan(c));
    return clamp(c, 0.0, 64.0);
}

inline int2 clampCoord(int2 p, uint w, uint h) {
    return clamp(p, int2(0), int2(int(w) - 1, int(h) - 1));
}

// -----------------------------------------------------------------------------
// Colour grade (ColorGrade.hlsli port) — used inside the fused front end
// -----------------------------------------------------------------------------

struct ColorGradeParams {
    uint width;
    uint height;
    float exposure;       // -2..2 EV
    float contrast;       // 0.5..2.0 (1.0 neutral)
    float saturation;     // 0.0..2.0 (1.0 neutral)
    float vibrance;       // -1.0..1.0 (0.0 neutral)
    float temperature;    // -1.0..1.0 (cool..warm)
    float tint;           // -1.0..1.0 (green..magenta)
    float shadows;        // -1.0..1.0
    float highlights;     // -1.0..1.0
    float edrBoost;       // 0.0..1.0 (Auto-HDR highlight expansion for Retina EDR)
    float edrHeadroom;    // smoothed display EDR factor (>= 1.0)
    float lutStrength;    // 0.0..1.0
    uint  lutEnabled;     // 0 or 1
    uint  lutSize;        // 2..64
    float _pad0;
    float4 lutDomainMin;  // xyz
    float4 lutDomainMax;  // xyz
};

inline float3 sampleLutTetrahedral(texture3d<float, access::read> lut, float3 uvw, uint size) {
    float3 dims = float3(float(size));
    float3 coord = saturate(uvw) * (dims - 1.0);
    int3 base = int3(min(floor(coord), dims - 2.0));
    float3 f = coord - float3(base);

    float3 c000 = lut.read(uint3(base + int3(0, 0, 0))).rgb;
    float3 c100 = lut.read(uint3(base + int3(1, 0, 0))).rgb;
    float3 c010 = lut.read(uint3(base + int3(0, 1, 0))).rgb;
    float3 c001 = lut.read(uint3(base + int3(0, 0, 1))).rgb;
    float3 c110 = lut.read(uint3(base + int3(1, 1, 0))).rgb;
    float3 c101 = lut.read(uint3(base + int3(1, 0, 1))).rgb;
    float3 c011 = lut.read(uint3(base + int3(0, 1, 1))).rgb;
    float3 c111 = lut.read(uint3(base + int3(1, 1, 1))).rgb;

    if (f.x >= f.y) {
        if (f.y >= f.z) return c000 + f.x * (c100 - c000) + f.y * (c110 - c100) + f.z * (c111 - c110);
        if (f.x >= f.z) return c000 + f.x * (c100 - c000) + f.z * (c101 - c100) + f.y * (c111 - c101);
        return c000 + f.z * (c001 - c000) + f.x * (c101 - c001) + f.y * (c111 - c101);
    }
    if (f.y >= f.z) {
        if (f.x >= f.z) return c000 + f.y * (c010 - c000) + f.x * (c110 - c010) + f.z * (c111 - c110);
        return c000 + f.y * (c010 - c000) + f.z * (c011 - c010) + f.x * (c111 - c011);
    }
    return c000 + f.z * (c001 - c000) + f.y * (c011 - c001) + f.x * (c111 - c011);
}

inline float3 applyGrade(float3 rgbIn, constant ColorGradeParams& p, texture3d<float, access::read> lutTex) {
    float3 rgb = max(rgbIn, 0.0);

    // 1. White balance (Temperature + Tint) in linear light
    float3 wb = float3(
        1.0 + p.temperature * 0.18 + p.tint * 0.08,
        1.0 - p.tint * 0.12,
        1.0 - p.temperature * 0.18 + p.tint * 0.08
    );
    rgb *= max(wb, 0.25);

    // 2. Exposure in linear stops
    rgb *= exp2(p.exposure);

    // 3. Contrast & Shadows/Highlights in Cineon-style log domain
    float3 logC = encodeLog(rgb);
    float3 contrasted = (logC - 0.5) * p.contrast + 0.5;
    float lumLog = saturate(dot(contrasted, kLuma709));
    float shadowMask = (1.0 - lumLog) * (1.0 - lumLog);
    float highMask = lumLog * lumLog;
    contrasted += p.shadows * 0.14 * shadowMask + p.highlights * 0.14 * highMask;
    rgb = max(decodeLog(clamp(contrasted, -0.5, 1.5)), 0.0);

    // 4. Saturation & skin-preserving Vibrance
    float luma = dot(rgb, kLuma709);
    float maxc = max(rgb.r, max(rgb.g, rgb.b));
    float minc = min(rgb.r, min(rgb.g, rgb.b));
    float currentSat = saturate((maxc - minc) / max(maxc, 1e-5));
    float satScale = max(p.saturation + p.vibrance * (1.0 - currentSat), 0.0);
    rgb = max(mix(float3(luma), rgb, satScale), 0.0);

    // 5. Optional 3D .cube LUT with tetrahedral interpolation
    if (p.lutEnabled != 0 && p.lutStrength > 0.001 && p.lutSize >= 2) {
        float3 srgbIn = linearToSrgb(min(rgb, 1.0));
        float3 domRange = max(p.lutDomainMax.xyz - p.lutDomainMin.xyz, float3(1e-5));
        float3 uvw = saturate((srgbIn - p.lutDomainMin.xyz) / domRange);
        float3 lutLin = srgbToLinear(sampleLutTetrahedral(lutTex, uvw, p.lutSize));
        float3 excess = max(rgb - 1.0, 0.0);
        rgb = mix(rgb, lutLin + excess, saturate(p.lutStrength));
    }

    // Note: Auto-HDR / EDR highlight expansion is applied AFTER MetalFX in `postProcess` so the
    // spatial scaler stays in .perceptual / .linear mode (~32.6–32.9 dB PSNR vs 29.0 dB in .hdr).
    return rgb;
}

// -----------------------------------------------------------------------------
// Stage 1: Fused front end — ingest + bilateral denoise + colour grade
// -----------------------------------------------------------------------------

struct FrontEndParams {
    uint width;
    uint height;
    uint sourceMode;      // 0 = NV12 (Y + CbCr planes), 1 = BGRA8 sRGB, 2 = linear RGBA16F
    uint fullRange;       // NV12 only: 0 = video/limited, 1 = full
    uint colorSpace;      // 0 = Rec.709, 1 = Rec.601, 2 = Rec.2020
    uint denoiseEnabled;
    uint gradeEnabled;
    uint writeOriginal;   // also write the un-enhanced linear source (split compare)
    uint writeLumaAlpha;  // store FXAA perceptual luma in alpha
    float lumaStrength;
    float chromaStrength;
    uint outputGamma;     // 1 = write sRGB-gamma encoded RGB (MetalFX perceptual path), 0 = linear
};

inline float3 yuvToGamma(float yRaw, float2 cbcrRaw, constant FrontEndParams& p) {
    float y, cb, cr;
    if (p.fullRange == 0) {
        y  = (yRaw - 16.0 / 255.0) * (255.0 / 219.0);
        cb = (cbcrRaw.x - 128.0 / 255.0) * (255.0 / 224.0);
        cr = (cbcrRaw.y - 128.0 / 255.0) * (255.0 / 224.0);
    } else {
        y  = yRaw;
        cb = cbcrRaw.x - 0.5;
        cr = cbcrRaw.y - 0.5;
    }
    float3 rgb;
    if (p.colorSpace == 1) {
        rgb = float3(y + 1.402 * cr, y - 0.344136 * cb - 0.714136 * cr, y + 1.772 * cb);
    } else if (p.colorSpace == 2) {
        rgb = float3(y + 1.4746 * cr, y - 0.16455 * cb - 0.57135 * cr, y + 1.8814 * cb);
    } else {
        rgb = float3(y + 1.5748 * cr, y - 0.187324 * cb - 0.468124 * cr, y + 1.8556 * cb);
    }
    return saturate(rgb);
}

/// Source pixel as display-referred (sRGB/BT.709 gamma) RGB in 0..1.
inline float3 loadGamma(int2 at,
                        texture2d<float, access::sample> src,
                        texture2d<float, access::sample> uvTex,
                        constant FrontEndParams& p) {
    constexpr sampler linSamp(coord::normalized, address::clamp_to_edge, filter::linear);
    if (p.sourceMode == 0) {
        float yRaw = src.read(uint2(at)).r;
        float2 uv = (float2(at) + 0.5) / float2(p.width, p.height);
        return yuvToGamma(yRaw, uvTex.sample(linSamp, uv).rg, p);
    } else if (p.sourceMode == 1) {
        return saturate(src.read(uint2(at)).rgb);
    }
    return linearToSrgb(saturate(src.read(uint2(at)).rgb));
}

constant float kSpatial5[5] = { 0.13533528, 0.60653066, 1.0, 0.60653066, 0.13533528 };

kernel void frontEnd(
    texture2d<float, access::sample> srcTex  [[texture(0)]],
    texture2d<float, access::sample> uvTex   [[texture(1)]],
    texture3d<float, access::read>   lutTex  [[texture(2)]],
    texture2d<float, access::write>  outTex  [[texture(3)]],
    texture2d<float, access::write>  origTex [[texture(4)]],
    constant FrontEndParams& p [[buffer(0)]],
    constant ColorGradeParams& g [[buffer(1)]],
    uint2 groupId [[threadgroup_position_in_grid]],
    uint2 localId [[thread_position_in_threadgroup]],
    uint localIndex [[thread_index_in_threadgroup]])
{
    constexpr uint Block = 16;
    constexpr int Radius = 2;
    constexpr uint Tile = Block + 2 * Radius; // 20
    threadgroup float4 pixels[Tile][Tile];

    const int2 origin = int2(groupId * Block);
    const uint2 at = uint2(origin) + localId;
    const bool inside = at.x < p.width && at.y < p.height;

    float3 source;
    float3 rgb;
    if (p.denoiseEnabled != 0) {
        const int2 maxCoord = int2(int(p.width) - 1, int(p.height) - 1);
        for (uint i = localIndex; i < Tile * Tile; i += Block * Block) {
            int2 c = clamp(origin + int2(int(i % Tile), int(i / Tile)) - Radius, int2(0), maxCoord);
            float3 v = srgbToLinear(loadGamma(c, srcTex, uvTex, p));
            pixels[i / Tile][i % Tile] = float4(v, dot(v, kLuma709));
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (!inside) return;

        const float4 center = pixels[localId.y + Radius][localId.x + Radius];
        source = center.rgb;
        const float light = fabs(center.w);
        const float lumaScale = 1.0 / (0.006 + 0.030 * light);
        const float chromaScale = 1.0 / (0.015 + 0.044 * light);

        float3 sum = float3(0.0);
        float weights = 0.0;
        for (uint y = 0; y < 5; ++y) {
            for (uint x = 0; x < 5; ++x) {
                float4 delta = pixels[localId.y + y][localId.x + x] - center;
                float dy = delta.w * lumaScale;
                float3 dc = (delta.rgb - delta.w) * chromaScale;
                float w = kSpatial5[y] * kSpatial5[x] * exp2(-0.7213475 * (dy * dy + dot(dc, dc)));
                sum += w * delta.rgb;
                weights += w;
            }
        }
        float3 change = sum / max(weights, 1e-6);
        float dyOut = dot(change, kLuma709);
        rgb = max(source + p.chromaStrength * (change - dyOut) + p.lumaStrength * dyOut, 0.0);
    } else {
        if (!inside) return;
        float3 gam = loadGamma(int2(at), srcTex, uvTex, p);
        if (p.outputGamma != 0 && p.gradeEnabled == 0 && p.writeOriginal == 0) {
            // Pure upscaler fast path: NV12 -> gamma RGB, one read, one write.
            outTex.write(float4(gam, 1.0), at);
            return;
        }
        source = srgbToLinear(gam);
        rgb = source;
    }

    if (p.writeOriginal != 0) {
        origTex.write(float4(source, 1.0), at);
    }
    if (p.gradeEnabled != 0) {
        rgb = applyGrade(rgb, g, lutTex);
    }
    rgb = sanitize(rgb);
    if (p.outputGamma != 0) {
        outTex.write(float4(linearToSrgb(saturate(rgb)), 1.0), at);
    } else {
        outTex.write(float4(rgb, p.writeLumaAlpha != 0 ? perceptualLuma(rgb) : 1.0), at);
    }
}

// -----------------------------------------------------------------------------
// Stage 2: Veyra ColorDetail (Texture, Clarity, Dark-Channel Dehaze)
// -----------------------------------------------------------------------------

struct DetailParams {
    uint width;
    uint height;
    float textureAmount;  // -1..1
    float clarityAmount;  // -1..1
    float dehazeAmount;   // -1..1
    float ringRadius;     // 2..4 px
    uint writeLumaAlpha;
    float _pad1;
};

inline float logLumaSafe(float3 c) {
    return log2(max(dot(max(c, 0.0), kLuma709), 1e-4));
}

kernel void colorDetail(
    texture2d<float, access::sample> inputTex [[texture(0)]],
    texture2d<float, access::write> outputTex [[texture(1)]],
    constant DetailParams& p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= p.width || gid.y >= p.height) return;

    constexpr sampler linSamp(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 invSize = 1.0 / float2(p.width, p.height);
    float2 uv = (float2(gid) + 0.5) * invSize;
    float3 c = max(inputTex.read(gid).rgb, 0.0);
    float lum = logLumaSafe(c);
    float delta = 0.0;

    if (fabs(p.textureAmount) >= 0.001) {
        float r = max(p.ringRadius, 1.5);
        float2 offsets[8] = {
            float2(-r, 0), float2(r, 0), float2(0, -r), float2(0, r),
            float2(-r, -r), float2(r, r), float2(-r, r), float2(r, -r)
        };
        float ring = 0.0;
        for (int k = 0; k < 8; ++k) {
            ring += logLumaSafe(inputTex.sample(linSamp, uv + offsets[k] * invSize).rgb);
        }
        delta += p.textureAmount * 0.85 * (lum - ring * 0.125);
    }

    float wideLogLum = lum;
    float darkChannel = min(c.r, min(c.g, c.b));
    if (fabs(p.clarityAmount) >= 0.001 || p.dehazeAmount > 0.001) {
        float R = 10.0;
        float2 wideOffsets[8] = {
            float2(-R, 0), float2(R, 0), float2(0, -R), float2(0, R),
            float2(-R * 0.7, -R * 0.7), float2(R * 0.7, R * 0.7),
            float2(-R * 0.7, R * 0.7), float2(R * 0.7, -R * 0.7)
        };
        float sumL = 0.0;
        float sumDark = 0.0;
        for (int k = 0; k < 8; ++k) {
            float3 s = max(inputTex.sample(linSamp, uv + wideOffsets[k] * invSize).rgb, 0.0);
            sumL += logLumaSafe(s);
            sumDark += min(s.r, min(s.g, s.b));
        }
        wideLogLum = sumL * 0.125;
        darkChannel = min(darkChannel, sumDark * 0.125);
    }

    if (fabs(p.clarityAmount) >= 0.001) {
        float m = saturate((lum + 8.0) / 9.0);
        float midtone = saturate(1.0 - (2.0 * m - 1.0) * (2.0 * m - 1.0));
        delta += p.clarityAmount * 0.65 * (lum - wideLogLum) * midtone;
    }

    c *= exp2(clamp(delta, -1.5, 1.5));

    if (p.dehazeAmount > 0.001) {
        float own = min(c.r, min(c.g, c.b));
        float v = p.dehazeAmount * min(0.85 * saturate(darkChannel) + 0.025, 0.5 * max(own, 0.0));
        float3 clipped = min(c, 1.0);
        c = (clipped - v) / max(1.0 - v, 0.1) + (c - clipped);
    } else if (p.dehazeAmount < -0.001) {
        float t = 1.0 + 0.3 * p.dehazeAmount;
        c = c * t + 0.2 * (1.0 - t);
    }

    c = sanitize(c);
    outputTex.write(float4(c, p.writeLumaAlpha != 0 ? perceptualLuma(c) : 1.0), gid);
}

// -----------------------------------------------------------------------------
// Stage 3: Veyra FXAA 3.11 (Presets 3/4/5, ported from shaders/AaFxaa.hlsl)
// Luma comes from the alpha channel written by the previous pass.
// -----------------------------------------------------------------------------

struct FxaaParams {
    uint width;
    uint height;
    float invWidth;
    float invHeight;
    uint preset; // 0 = off, 3 = Medium, 4 = High, 5 = Ultra
    uint _pad0;
    uint _pad1;
    uint _pad2;
};

kernel void fxaaResolve(
    texture2d<float, access::sample> source [[texture(0)]],
    texture2d<float, access::write> target [[texture(1)]],
    constant FxaaParams& p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= p.width || gid.y >= p.height) return;

    constexpr sampler linSamp(coord::normalized, address::clamp_to_edge, filter::linear);
    constexpr float kFxaaLumaScale = 2.963210702;

    const int2 coord = int2(gid);
    const float2 inputPt = float2(p.invWidth, p.invHeight);
    const float2 pos = (float2(gid) + 0.5) * inputPt;
    const float4 center = source.read(gid);

    if (p.preset == 0) {
        target.write(float4(center.rgb, 1.0), gid);
        return;
    }

    const float edgeThreshold = 1.0 / 8.0;
    const float edgeThresholdMin = (p.preset == 3) ? (1.0 / 16.0) : (1.0 / 24.0);
    const int searchSteps = (p.preset == 3) ? 16 : ((p.preset == 4) ? 24 : 32);
    constexpr float searchThreshold = 0.25;
    constexpr float subpixCap = 0.75;
    constexpr float subpixTrim = 0.25;
    constexpr float subpixTrimScale = 1.0 / (1.0 - subpixTrim);

    auto lumaAt = [&](int2 q) -> float {
        return source.read(uint2(clampCoord(q, p.width, p.height))).a * kFxaaLumaScale;
    };
    auto colorAt = [&](int2 q) -> float3 {
        return source.read(uint2(clampCoord(q, p.width, p.height))).rgb;
    };

    float lumaN = lumaAt(coord + int2(0, -1));
    float lumaW = lumaAt(coord + int2(-1, 0));
    const float lumaM = center.a * kFxaaLumaScale;
    float lumaE = lumaAt(coord + int2(1, 0));
    float lumaS = lumaAt(coord + int2(0, 1));

    const float rangeMin = min(lumaM, min(min(lumaN, lumaW), min(lumaS, lumaE)));
    const float rangeMax = max(lumaM, max(max(lumaN, lumaW), max(lumaS, lumaE)));
    const float range = rangeMax - rangeMin;

    if (range < max(edgeThresholdMin, rangeMax * edgeThreshold)) {
        target.write(float4(center.rgb, 1.0), gid);
        return;
    }

    float3 rgbL = colorAt(coord + int2(0, -1)) + colorAt(coord + int2(-1, 0)) + center.rgb +
                  colorAt(coord + int2(1, 0)) + colorAt(coord + int2(0, 1));

    const float lumaL = (lumaN + lumaW + lumaE + lumaS) * 0.25;
    const float rangeL = fabs(lumaL - lumaM);
    float blendL = max(0.0, (rangeL / max(range, 1e-6)) - subpixTrim) * subpixTrimScale;
    blendL = min(subpixCap, blendL);

    rgbL += colorAt(coord + int2(-1, -1)) + colorAt(coord + int2(1, -1)) +
            colorAt(coord + int2(-1, 1)) + colorAt(coord + int2(1, 1));
    rgbL *= (1.0 / 9.0);

    const float lumaNW = lumaAt(coord + int2(-1, -1));
    const float lumaNE = lumaAt(coord + int2(1, -1));
    const float lumaSW = lumaAt(coord + int2(-1, 1));
    const float lumaSE = lumaAt(coord + int2(1, 1));

    const float edgeVert =
        fabs(0.25 * lumaNW - 0.5 * lumaN + 0.25 * lumaNE) +
        fabs(0.50 * lumaW  - 1.0 * lumaM + 0.50 * lumaE) +
        fabs(0.25 * lumaSW - 0.5 * lumaS + 0.25 * lumaSE);
    const float edgeHorz =
        fabs(0.25 * lumaNW - 0.5 * lumaW + 0.25 * lumaSW) +
        fabs(0.50 * lumaN  - 1.0 * lumaM + 0.50 * lumaS) +
        fabs(0.25 * lumaNE - 0.5 * lumaE + 0.25 * lumaSE);

    const bool horzSpan = edgeHorz >= edgeVert;
    float lengthSign = horzSpan ? -inputPt.y : -inputPt.x;
    if (!horzSpan) {
        lumaN = lumaW;
        lumaS = lumaE;
    }

    float gradientN = fabs(lumaN - lumaM);
    const float gradientS = fabs(lumaS - lumaM);
    lumaN = (lumaN + lumaM) * 0.5;
    lumaS = (lumaS + lumaM) * 0.5;

    if (gradientN < gradientS) {
        lumaN = lumaS;
        gradientN = gradientS;
        lengthSign *= -1.0;
    }

    float2 posN;
    posN.x = pos.x + (horzSpan ? 0.0 : lengthSign * 0.5);
    posN.y = pos.y + (horzSpan ? lengthSign * 0.5 : 0.0);

    gradientN *= searchThreshold;

    float2 posP = posN;
    const float2 offNP = horzSpan ? float2(inputPt.x, 0.0) : float2(0.0, inputPt.y);
    float lumaEndN = lumaN;
    float lumaEndP = lumaN;
    bool doneN = false;
    bool doneP = false;
    posN -= offNP;
    posP += offNP;

    for (int i = 0; i < searchSteps; ++i) {
        if (!doneN) lumaEndN = source.sample(linSamp, posN).a * kFxaaLumaScale;
        if (!doneP) lumaEndP = source.sample(linSamp, posP).a * kFxaaLumaScale;
        doneN = doneN || (fabs(lumaEndN - lumaN) >= gradientN);
        doneP = doneP || (fabs(lumaEndP - lumaN) >= gradientN);
        if (doneN && doneP) break;
        if (!doneN) posN -= offNP;
        if (!doneP) posP += offNP;
    }

    float dstN = horzSpan ? (pos.x - posN.x) : (pos.y - posN.y);
    const float dstP = horzSpan ? (posP.x - pos.x) : (posP.y - pos.y);
    const bool directionN = dstN < dstP;
    lumaEndN = directionN ? lumaEndN : lumaEndP;

    if (((lumaM - lumaN) < 0.0) == ((lumaEndN - lumaN) < 0.0)) {
        lengthSign = 0.0;
    }

    const float spanLength = max(dstP + dstN, 1e-6);
    dstN = directionN ? dstN : dstP;
    const float subPixelOffset = (0.5 + (dstN * (-1.0 / spanLength))) * lengthSign;
    const float3 rgbF = source.sample(linSamp, float2(
        pos.x + (horzSpan ? 0.0 : subPixelOffset),
        pos.y + (horzSpan ? subPixelOffset : 0.0)
    )).rgb;

    float3 finalRgb = sanitize((rgbL - rgbF) * blendL + rgbF);
    target.write(float4(finalRgb, 1.0), gid);
}

// -----------------------------------------------------------------------------
// Stage 5: Post — RCAS sharpen + HUD protection composite (one pass)
// -----------------------------------------------------------------------------

struct PostParams {
    uint width;
    uint height;
    float sharpness;          // 0..1 (0 = off)
    uint hudEnabled;          // midframe with a matching real-frame reference
    uint protectBottomLeft;   // GTA minimap / health / armor
    uint protectTopRight;     // GTA wanted stars / ammo / cash
    uint protectBottomRight;  // subtitles / speedometer / prompts
    uint protectTopLeft;      // notifications / tips
    float feather;            // normalized edge feather
    float edrBoost;           // 0..1 (Auto-HDR highlight expansion applied post-MetalFX)
    float edrHeadroom;        // smoothed display EDR factor (>= 1.0)
    uint inputGamma;          // 1 = input texture is sRGB-gamma (perceptual path) -> decode to linear
};

inline float rectMask(float2 uv, float2 rMin, float2 rMax, float feather) {
    float2 d1 = smoothstep(rMin - feather, rMin + feather, uv);
    float2 d2 = 1.0 - smoothstep(rMax - feather, rMax + feather, uv);
    return d1.x * d1.y * d2.x * d2.y;
}

kernel void postProcess(
    texture2d<float, access::read> inputTex [[texture(0)]],
    texture2d<float, access::read> hudRefTex [[texture(1)]],
    texture2d<float, access::write> outputTex [[texture(2)]],
    constant PostParams& p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= p.width || gid.y >= p.height) return;

    float3 m = inputTex.read(gid).rgb;
    float3 rgb = m;
    if (p.sharpness > 0.001) {
        int2 c = int2(gid);
        float3 n = inputTex.read(uint2(clampCoord(c + int2(0, -1), p.width, p.height))).rgb;
        float3 s = inputTex.read(uint2(clampCoord(c + int2(0,  1), p.width, p.height))).rgb;
        float3 w = inputTex.read(uint2(clampCoord(c + int2(-1, 0), p.width, p.height))).rgb;
        float3 e = inputTex.read(uint2(clampCoord(c + int2( 1, 0), p.width, p.height))).rgb;

        // RCAS-style adaptive negative lobe weight: prevents ringing/halos on high-contrast HUD edges
        float3 mn = min(m, min(min(n, s), min(w, e)));
        float3 mx = max(m, max(max(n, s), max(w, e)));
        float3 amp = sqrt(clamp(min(mn, 2.0 - mx) / max(mx, 1e-4), 0.0, 1.0));
        float peak = -1.0 / mix(8.0, 5.0, saturate(p.sharpness));
        float3 weight = amp * peak;
        rgb = ((n + s + w + e) * weight + m) / (1.0 + 4.0 * weight);
    }

    if (p.hudEnabled != 0) {
        float2 uv = (float2(gid) + 0.5) / float2(p.width, p.height);
        float f = max(p.feather, 0.005);
        float mask = 0.0;
        if (p.protectBottomLeft != 0)  mask = max(mask, rectMask(uv, float2(0.0, 0.72), float2(0.24, 1.0), f));
        if (p.protectTopRight != 0)    mask = max(mask, rectMask(uv, float2(0.76, 0.0), float2(1.0, 0.22), f));
        if (p.protectBottomRight != 0) mask = max(mask, rectMask(uv, float2(0.72, 0.78), float2(1.0, 1.0), f));
        if (p.protectTopLeft != 0)     mask = max(mask, rectMask(uv, float2(0.0, 0.0), float2(0.28, 0.24), f));
        if (mask > 0.0) {
            rgb = mix(rgb, hudRefTex.read(gid).rgb, mask);
        }
    }

    // Post-MetalFX Auto-HDR / EDR highlight expansion. Applying this after upscaling preserves
    // MetalFX's full perceptual/linear PSNR while keeping continuous, pump-free Retina EDR boost.
    if (p.edrBoost > 0.001) {
        if (p.inputGamma != 0) {
            rgb = srgbToLinear(saturate(rgb));
        }
        float targetMax = clamp(p.edrHeadroom, 1.0, 2.5);
        float y = dot(max(rgb, 0.0), kLuma709);
        float highlight = smoothstep(0.55, 1.0, y);
        rgb *= 1.0 + p.edrBoost * highlight * (targetMax - 1.0) * 0.75;
    }
    outputTex.write(float4(sanitize(rgb), 1.0), gid);
}

// -----------------------------------------------------------------------------
// Built-in 30fps Motion Test Pattern (verifies Denoise, FXAA, MetalFX, FG, Color)
// -----------------------------------------------------------------------------

struct TestPatternParams {
    uint width;
    uint height;
    float timeSec;
    float noiseAmount;
};

inline float hash21(float2 p) {
    p = fract(p * float2(123.34, 456.21));
    p += dot(p, p + 45.32);
    return fract(p.x * p.y);
}

kernel void generateTestPattern(
    texture2d<float, access::write> outTex [[texture(0)]],
    constant TestPatternParams& p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= p.width || gid.y >= p.height) return;

    float2 uv = (float2(gid) + 0.5) / float2(p.width, p.height);
    float t = p.timeSec;

    float3 skyTop = float3(0.06, 0.04, 0.22);
    float3 skyMid = float3(0.65, 0.16, 0.42);
    float3 skyHor = float3(0.98, 0.55, 0.18);
    float3 col = mix(skyTop, skyMid, smoothstep(0.0, 0.55, uv.y));
    col = mix(col, skyHor, smoothstep(0.45, 0.72, uv.y));

    float2 sunPos = float2(0.5 + 0.12 * sin(t * 0.7), 0.42);
    float dSun = length((uv - sunPos) * float2(float(p.width) / float(p.height), 1.0));
    col += float3(1.1, 0.75, 0.35) * smoothstep(0.16, 0.04, dSun);

    if (uv.y > 0.62) {
        float depth = (uv.y - 0.62) / 0.38;
        float roadX = (uv.x - 0.5) / max(depth, 0.04);
        float stripe = step(0.5, fract(depth * 10.0 - t * 2.5));
        float grid = step(0.92, fract(roadX * 2.5 + sin(t * 1.4) * 0.5));
        col = float3(0.04, 0.04, 0.08) + float3(0.0, 0.75, 0.95) * grid * depth;
        if (fabs(roadX) < 0.06 && stripe > 0.5) col = float3(0.95, 0.85, 0.2);
    }

    float barX = fract(t * 0.35);
    float2 rel = uv - float2(barX, 0.52);
    float diag = rel.x * 0.85 + rel.y * 0.52;
    if (fabs(rel.y) < 0.09 && fabs(diag) < 0.06) {
        col = float3(0.95, 0.15, 0.55);
    }

    if (p.noiseAmount > 0.001) {
        float n = (hash21(float2(gid) + fract(t * 17.0) * 100.0) - 0.5) * p.noiseAmount;
        col = max(col + n, 0.0);
    }

    if (uv.x > 0.025 && uv.x < 0.19 && uv.y > 0.76 && uv.y < 0.95) {
        bool border = (uv.x < 0.03 || uv.x > 0.185 || uv.y < 0.768 || uv.y > 0.942);
        col = border ? float3(0.9, 0.9, 0.9) : float3(0.08, 0.16, 0.14);
        if (fabs(uv.x - 0.107) < 0.004 || fabs(uv.y - 0.855) < 0.006) col = float3(0.45, 0.55, 0.50);
    }

    outTex.write(float4(srgbToLinear(saturate(col)), 1.0), gid);
}

// -----------------------------------------------------------------------------
// Stage 6: Fullscreen Presentation Blit (Split-Screen Before/After + EDR)
// -----------------------------------------------------------------------------

struct PresentParams {
    float splitPos;       // 0..1 (only used when splitEnabled != 0)
    uint  splitEnabled;   // 0 = full enhanced, 1 = left original / right enhanced
    uint  showOriginal;   // 1 = bypass to original
    uint  edrOutput;      // 1 = linear RGBA16Float EDR surface, 0 = sRGB encode
    float2 uvScale;       // aspect-fit/fill scale
    float2 uvOffset;      // aspect-fit/fill offset
    uint  enhancedGamma;  // 1 = enhanced texture is sRGB-gamma encoded (perceptual path)
    uint  resampleMode;   // 0 = exact bilinear (1:1), 1 = Catmull-Rom (upscale/warp), 2 = Lanczos-2 AA (downscale)
    float panoWarp;       // non-linear center-preserving warp (>0 warps X for 16:9->16:10, <0 warps Y)
    uint  _pad1;
};

// Lanczos-2 AA downscale filter (ported from upstream Veyra v2.2.2) to keep fine edges crisp when
// downscaling (e.g. 1440p/4K output shown inside a smaller window).
inline float lanczos2Weight(float x) {
    float ax = fabs(x);
    if (ax < 1e-4) return 1.0;
    if (ax >= 2.0) return 0.0;
    constexpr float kPi = 3.14159265359;
    float px = kPi * ax;
    return (sin(px) / px) * (sin(px * 0.5) / (px * 0.5));
}

inline float3 sampleLanczos2Downscale(texture2d<float, access::sample> tex, float2 uv, float2 scaleRatio) {
    constexpr sampler linSamp(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 texSize = float2(tex.get_width(), tex.get_height());
    // Widen filter support by the reciprocal downscale factor (anti-aliasing).
    float2 radiusScale = clamp(1.0 / max(scaleRatio, float2(0.1)), float2(1.0), float2(3.0));
    float2 samplePos = uv * texSize - 0.5;
    float2 base = floor(samplePos);
    float3 acc = 0.0;
    float wSum = 0.0;
    for (int j = -2; j <= 3; ++j) {
        float dy = (base.y + float(j) - samplePos.y) / radiusScale.y;
        float wy = lanczos2Weight(dy);
        if (wy == 0.0) continue;
        float ty = (base.y + float(j) + 0.5) / texSize.y;
        for (int i = -2; i <= 3; ++i) {
            float dx = (base.x + float(i) - samplePos.x) / radiusScale.x;
            float wx = lanczos2Weight(dx);
            float w = wx * wy;
            if (w == 0.0) continue;
            float tx = (base.x + float(i) + 0.5) / texSize.x;
            acc += tex.sample(linSamp, float2(tx, ty)).rgb * w;
            wSum += w;
        }
    }
    return max(acc / max(wSum, 1e-5), 0.0);
}

// 9-tap Catmull-Rom bicubic using bilinear taps (sharp window scaling without bilinear blur).
inline float3 sampleCatmullRom(texture2d<float, access::sample> tex, float2 uv) {
    constexpr sampler linSamp(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 texSize = float2(tex.get_width(), tex.get_height());
    float2 samplePos = uv * texSize;
    float2 texPos1 = floor(samplePos - 0.5) + 0.5;
    float2 f = samplePos - texPos1;
    float2 w0 = f * (-0.5 + f * (1.0 - 0.5 * f));
    float2 w1 = 1.0 + f * f * (-2.5 + 1.5 * f);
    float2 w2 = f * (0.5 + f * (2.0 - 1.5 * f));
    float2 w3 = f * f * (-0.5 + 0.5 * f);
    float2 w12 = w1 + w2;
    float2 offset12 = w2 / w12;
    float2 t0 = (texPos1 - 1.0) / texSize;
    float2 t3 = (texPos1 + 2.0) / texSize;
    float2 t12 = (texPos1 + offset12) / texSize;
    float3 r = 0.0;
    r += tex.sample(linSamp, float2(t0.x,  t0.y)).rgb  * w0.x  * w0.y;
    r += tex.sample(linSamp, float2(t12.x, t0.y)).rgb  * w12.x * w0.y;
    r += tex.sample(linSamp, float2(t3.x,  t0.y)).rgb  * w3.x  * w0.y;
    r += tex.sample(linSamp, float2(t0.x,  t12.y)).rgb * w0.x  * w12.y;
    r += tex.sample(linSamp, float2(t12.x, t12.y)).rgb * w12.x * w12.y;
    r += tex.sample(linSamp, float2(t3.x,  t12.y)).rgb * w3.x  * w12.y;
    r += tex.sample(linSamp, float2(t0.x,  t3.y)).rgb  * w0.x  * w3.y;
    r += tex.sample(linSamp, float2(t12.x, t3.y)).rgb  * w12.x * w3.y;
    r += tex.sample(linSamp, float2(t3.x,  t3.y)).rgb  * w3.x  * w3.y;
    return max(r, 0.0);
}

struct PresentVertOut {
    float4 pos [[position]];
    float2 uv;
};

vertex PresentVertOut presentVertex(uint vid [[vertex_id]]) {
    float2 positions[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
    float2 uvs[3] = { float2(0.0, 1.0), float2(2.0, 1.0), float2(0.0, -1.0) };
    PresentVertOut out;
    out.pos = float4(positions[vid], 0.0, 1.0);
    out.uv = uvs[vid];
    return out;
}

fragment float4 presentFragment(
    PresentVertOut in [[stage_in]],
    texture2d<float, access::sample> enhancedTex [[texture(0)]],
    texture2d<float, access::sample> originalTex [[texture(1)]],
    constant PresentParams& p [[buffer(0)]])
{
    constexpr sampler linSamp(coord::normalized, address::clamp_to_edge, filter::linear);

    float2 uv = (in.uv - p.uvOffset) / max(p.uvScale, float2(1e-5));
    if (p.panoWarp > 0.0001) {
        // Center-preserving cubic warp: du/dx = (1 - panoWarp) = dstAspect/srcAspect at center (1:1 undistorted!),
        // curving smoothly to ±1 at screen edges so 0% of the HUD is cropped.
        float x = uv.x * 2.0 - 1.0;
        float wx = (1.0 - p.panoWarp) * x + p.panoWarp * x * x * x;
        uv.x = wx * 0.5 + 0.5;
    } else if (p.panoWarp < -0.0001) {
        float w = -p.panoWarp;
        float y = uv.y * 2.0 - 1.0;
        float wy = (1.0 - w) * y + w * y * y * y;
        uv.y = wy * 0.5 + 0.5;
    }
    if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0) {
        return float4(0.0, 0.0, 0.0, 1.0);
    }
    // Compute derivatives in uniform control flow for Lanczos-2 AA downscaling.
    float2 uvDeriv = max(fwidth(uv), float2(1e-6));

    float3 rgb;
    if (p.showOriginal != 0 || (p.splitEnabled != 0 && in.uv.x < p.splitPos)) {
        if (p.splitEnabled != 0 && fabs(in.uv.x - p.splitPos) < 0.0018) {
            return float4(1.0, 0.85, 0.25, 1.0);
        }
        rgb = originalTex.sample(linSamp, uv).rgb;  // original is always linear
    } else {
        if (p.splitEnabled != 0 && fabs(in.uv.x - p.splitPos) < 0.0018) {
            return float4(1.0, 0.85, 0.25, 1.0);
        }
        if (p.resampleMode == 2) {
            float2 srcDims = float2(float(enhancedTex.get_width()), float(enhancedTex.get_height()));
            float2 scaleRatio = 1.0 / max(uvDeriv * srcDims, float2(1e-4));
            rgb = sampleLanczos2Downscale(enhancedTex, uv, scaleRatio);
        } else if (p.resampleMode == 1) {
            rgb = sampleCatmullRom(enhancedTex, uv);
        } else {
            rgb = enhancedTex.sample(linSamp, uv).rgb;
        }
        if (p.enhancedGamma != 0) {
            rgb = srgbToLinear(rgb);
        }
    }

    rgb = sanitize(rgb);
    if (p.edrOutput == 0) {
        rgb = linearToSrgb(saturate(rgb));
    }
    return float4(rgb, 1.0);
}
