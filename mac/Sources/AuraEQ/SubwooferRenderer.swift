import AppKit
import Foundation
import Metal
import simd

/// 100% Native Metal Subwoofer Ring (v9) Renderer:
/// - Replaces the 60fps WKWebView (`SubwooferWebView`) with a single analytical fragment shader
///   plus one instanced SDF sprite pass for liquid ripple beads and 8-point cross-stars.
/// - Zero WebKit helper processes, zero JS bridge overhead, crisp 1px analytical anti-aliasing.
/// - Exact v9 parameters: lobe 0.50, ringThick 0.31, trefoil 0.85, dotAmp 1.60, rotSpeed 0.30.
final class SubwooferRenderer {

    struct SubwooferUniforms {
        var resolution: SIMD2<Float>
        var time: Float
        var rotAngle: Float
        var lobePhase: Float
        var bassSmooth: Float
        var opacity: Float
        var innerR: Float
        var outerR: Float
        var capR: Float
        var triAlpha: Float
        var maxDepth: Float
        var minDim: Float
        var dotBaseR: Float
        var echoDotR: Float
        var pad0: Float = 0
        var bgColor: SIMD4<Float>
        var bokehColor: SIMD4<Float>
        var leftColor: SIMD4<Float>
        var leftBright: SIMD4<Float>
        var rightColor: SIMD4<Float>
        var rightBright: SIMD4<Float>
    }

    struct SpriteInstance {
        var pos: SIMD2<Float>     // centered logical coordinates (px, +y down)
        var size: Float           // bead radius or star arm length
        var alpha: Float
        var kind: Float           // 0 = liquid bead (circle), 1 = cross-star
        var clipR: Float          // > 0 clips to innerR
        var pad0: Float = 0
        var pad1: Float = 0
    }

    private struct BokehOrb {
        var x: Float
        var y: Float
        let r: Float
        let vx: Float
        let vy: Float
        let phase: Float
        let alpha: Float
    }

    private struct StarItem {
        var x: Float
        var y: Float
        let s: Float
        let phase: Float
        let spd: Float
        let vx: Float
        let vy: Float
        let inside: Bool
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct SubwooferUniforms {
        float2 resolution;
        float time;
        float rotAngle;
        float lobePhase;
        float bassSmooth;
        float opacity;
        float innerR;
        float outerR;
        float capR;
        float triAlpha;
        float maxDepth;
        float minDim;
        float dotBaseR;
        float echoDotR;
        float pad0;
        float4 bgColor;
        float4 bokehColor;
        float4 leftColor;
        float4 leftBright;
        float4 rightColor;
        float4 rightBright;
    };

    struct SpriteInstance {
        float2 pos;
        float size;
        float alpha;
        float kind;
        float clipR;
        float pad0;
        float pad1;
    };

    struct FullVertOut {
        float4 position [[position]];
        float2 screenP; // centered logical coordinates (+y down)
    };

    struct SpriteVertOut {
        float4 position [[position]];
        float2 localP;
        float2 worldP;
        float size;
        float alpha;
        float kind;
        float clipR;
    };

    inline float ignNoise(float2 pix) {
        return fract(52.9829189 * fract(dot(pix, float2(0.06711056, 0.00583715)))) - 0.5;
    }

    inline float waveRadiusAt(float th, float innerR, float outerR, float bassVal, float shift, float time) {
        const float lobeParam = 0.50;
        float a = th - shift;
        float side = abs(sin(a));
        float topBias = 0.45 + 0.55 * sin(a * 2.0 + time * 1.15);
        float mainEar = pow(side, 1.45) * pow(max(0.0, topBias), 0.78);
        float aux = pow(max(0.0, cos(a * 3.0 - time * 0.9)), 3.2) * 0.24;
        float e = max(0.0, bassVal - 0.08) * lobeParam;
        float span = (outerR - innerR);
        return innerR + span * (0.04 + (mainEar + aux) * e * 1.88);
    }

    inline float mirrorBinIdx(int i) {
        if (i < 0) return float(-i - 1);
        if (i > 63) return float(127 - i);
        return float(i);
    }

    inline float sampleBinLoop(float ang, constant float* bins) {
        const float twoPi = 6.28318530718;
        float u = fract((1.57079632679 - ang) / twoPi);
        float fIdx = u * 128.0;
        float sym = (fIdx < 64.0) ? fIdx : (127.0 - fIdx);
        sym = clamp(sym, 0.0, 63.0);
        int i1 = int(floor(sym));
        float t = sym - float(i1);
        float p0 = bins[int(mirrorBinIdx(i1 - 1))];
        float p1 = bins[i1];
        float p2 = bins[int(mirrorBinIdx(i1 + 1))];
        float p3 = bins[int(mirrorBinIdx(i1 + 2))];
        float t2 = t * t;
        float t3 = t2 * t;
        float v = 0.5 * ((2.0 * p1)
                       + (-p0 + p2) * t
                       + (2.0 * p0 - 5.0 * p1 + 4.0 * p2 - p3) * t2
                       + (-p0 + 3.0 * p1 - 3.0 * p2 + p3) * t3);
        return max(0.0, v);
    }

    inline float3 additiveBlend(float3 dst, float3 srcCol, float srcA) {
        return dst + srcCol * max(0.0, srcA);
    }

    inline float2 rot2(float2 p, float a) {
        float c = cos(a), s = sin(a);
        return float2(p.x * c - p.y * s, p.x * s + p.y * c);
    }

    vertex FullVertOut sw_full_vertex(uint vid [[vertex_id]], constant SubwooferUniforms& u [[buffer(0)]]) {
        const float2 corners[6] = {
            float2(-1, -1), float2(1, -1), float2(-1, 1),
            float2(-1, 1), float2(1, -1), float2(1, 1)
        };
        float2 c = corners[vid];
        FullVertOut out;
        out.position = float4(c, 0.0, 1.0);
        out.screenP = float2(c.x * u.resolution.x * 0.5, -c.y * u.resolution.y * 0.5);
        return out;
    }

    fragment float4 sw_full_fragment(
        FullVertOut in [[stage_in]],
        constant SubwooferUniforms& u [[buffer(0)]],
        constant float4* bokeh [[buffer(1)]],
        constant float* smoothBins [[buffer(2)]],
        constant float* echoBins [[buffer(3)]]
    ) {
        float2 p = in.screenP;
        float r = length(p);
        float ang = atan2(p.y, p.x);
        float px = max(0.5, fwidth(r));

        // 1. Background + central radial gradient (exact Canvas 2D premultiplied RGBA interpolation)
        float3 col = u.bgColor.rgb;
        float bgMaxR = max(u.resolution.x, u.resolution.y) * 0.72;
        float bgT = clamp((r - u.innerR * 0.2) / max(1.0, bgMaxR - u.innerR * 0.2), 0.0, 1.0);
        float4 bg0 = float4(u.bokehColor.rgb * (0.14 + u.bassSmooth * 0.16), 0.14 + u.bassSmooth * 0.16);
        float4 bg1 = float4(u.bokehColor.rgb * (0.05 + u.bassSmooth * 0.05), 0.05 + u.bassSmooth * 0.05);
        float4 bg2 = float4(0.0, 0.0, 0.0, 0.68);
        float4 bgG = (bgT < 0.55) ? mix(bg0, bg1, bgT / 0.55) : mix(bg1, bg2, (bgT - 0.55) / 0.45);
        col = col * (1.0 - bgG.a) + bgG.rgb;

        // 14 drifting bokeh orbs (additive lighter)
        for (int i = 0; i < 14; i++) {
            float4 b = bokeh[i];
            float d = length(p - b.xy);
            if (d < b.z) {
                float t = d / b.z;
                float fall = (t < 0.5) ? mix(1.0, 0.35, t * 2.0) : mix(0.35, 0.0, (t - 0.5) * 2.0);
                col = additiveBlend(col, u.bokehColor.rgb, b.w * fall);
            }
        }

        float3 ringCol = col;
        float rWave = waveRadiusAt(ang, u.innerR, u.outerR, u.bassSmooth, u.lobePhase, u.time);
        float dWave = r - rWave;
        float wavePx = max(0.6, fwidth(dWave));

        // 2. Outer overflow glow when bassSmooth > 0.58
        if (u.bassSmooth > 0.58) {
            float xT = clamp((p.x + u.outerR * 1.2) / max(1.0, u.outerR * 2.4), 0.0, 1.0);
            float3 outC = (xT < 0.5)
                ? mix(u.leftBright.rgb, u.leftColor.rgb, xT * 2.0)
                : mix(u.leftColor.rgb, u.rightBright.rgb, (xT - 0.5) * 2.0);
            float outA = (xT < 0.5) ? mix(0.96, 0.90, xT * 2.0) : mix(0.90, 0.94, (xT - 0.5) * 2.0);
            float fillW = clamp(0.5 - dWave / wavePx, 0.0, 1.0);
            if (fillW > 0.001) {
                ringCol = mix(ringCol, outC, fillW * outA);
            } else if (dWave > 0.0) {
                float blurW = 24.0 + u.bassSmooth * 20.0;
                float glow = exp(-dWave / (blurW * 0.42)) * 0.52 * u.bassSmooth;
                ringCol = additiveBlend(ringCol, u.leftColor.rgb, glow);
            }
        }

        // 3. Thick dark sculpted donut body (innerR..outerR) + embedded crescent wave
        float donutOuterCov = clamp(0.5 - (r - u.outerR) / px, 0.0, 1.0);
        float donutInnerHole = clamp(0.5 + (r - u.innerR) / px, 0.0, 1.0);
        float donutCov = donutOuterCov * donutInnerHole;
        if (donutCov > 0.001) {
            float dt = clamp((r - u.innerR) / max(1.0, u.outerR - u.innerR), 0.0, 1.0);
            float3 c0 = float3(1, 4, 3) / 255.0;
            float3 c1 = float3(4, 10, 7) / 255.0;
            float3 c2 = float3(9, 17, 12) / 255.0;
            float3 c3 = float3(3, 8, 6) / 255.0;
            float3 c4 = float3(1, 2, 2) / 255.0;
            float3 dCol = (dt < 0.25) ? mix(c0, c1, dt / 0.25)
                        : (dt < 0.58) ? mix(c1, c2, (dt - 0.25) / 0.33)
                        : (dt < 0.85) ? mix(c2, c3, (dt - 0.58) / 0.27)
                                      : mix(c3, c4, (dt - 0.85) / 0.15);

            // Embedded glowing crescent wave (additive inside donut)
            float xT = clamp((p.x + u.outerR) / max(1.0, u.outerR * 2.0), 0.0, 1.0);
            float3 embC = (xT < 0.42) ? mix(u.leftBright.rgb, u.leftColor.rgb, xT / 0.42)
                        : (xT < 0.58) ? mix(u.leftColor.rgb, u.rightColor.rgb, (xT - 0.42) / 0.16)
                                      : mix(u.rightColor.rgb, u.rightBright.rgb, (xT - 0.58) / 0.42);
            float embA = (xT < 0.42) ? mix(0.92, 0.75, xT / 0.42)
                       : (xT < 0.58) ? 0.75
                                     : mix(0.75, 0.92, (xT - 0.58) / 0.42);
            float embWaveFill = clamp(0.5 - dWave / wavePx, 0.0, 1.0);
            float embAlphaScale = 0.72 + u.bassSmooth * 0.28;
            if (embWaveFill > 0.001) {
                dCol = additiveBlend(dCol, embC, embWaveFill * embA * embAlphaScale);
            }
            if (dWave > -1.0) {
                float blurW = 18.0 + u.bassSmooth * 18.0;
                float halo = exp(-max(0.0, dWave) / (blurW * 0.40)) * 0.42 * embAlphaScale;
                dCol = additiveBlend(dCol, u.leftColor.rgb, halo);
            }

            // Outer rim shade over embedded wave (soft sculpted depth without crushing to pure black)
            float rimShade = (dt < 0.55) ? mix(0.0, 0.12, dt / 0.55)
                           : (dt < 0.86) ? mix(0.12, 0.36, (dt - 0.55) / 0.31)
                                         : mix(0.36, 0.55, (dt - 0.86) / 0.14);
            dCol *= (1.0 - rimShade);

            // Subtle smoked-glass theme tint so the surround blends harmoniously with the active hue
            dCol += u.bokehColor.rgb * (0.045 + 0.045 * (1.0 - dt));

            ringCol = mix(ringCol, dCol, donutCov * 0.88);
        }

        // Crisp subtle outer stroke
        float outerStrokeW = max(1.2, u.minDim * 0.0038) * 0.5;
        float outerStrokeCov = clamp((outerStrokeW + 0.5 * px - abs(r - (u.outerR - 1.0))) / px, 0.0, 1.0);
        if (outerStrokeCov > 0.001) {
            ringCol = mix(ringCol, u.leftColor.rgb, outerStrokeCov * (0.10 + u.bassSmooth * 0.18));
        }

        // 4. Inner cone (r <= innerR) with exact premultiplied Canvas 2D radial gradients
        float coneCov = clamp(0.5 - (r - u.innerR) / px, 0.0, 1.0);
        if (coneCov > 0.001) {
            float ct = clamp((r - u.capR * 0.1) / max(1.0, u.innerR - u.capR * 0.1), 0.0, 1.0);
            float4 cg0 = float4(u.bokehColor.rgb * (0.14 + u.bassSmooth * 0.18), 0.14 + u.bassSmooth * 0.18);
            float4 cg1 = float4((float3(2, 8, 5) / 255.0) * 0.70, 0.70);
            float4 cg2 = float4((float3(1, 4, 3) / 255.0) * 0.92, 0.92);
            float4 cg = (ct < 0.55) ? mix(cg0, cg1, ct / 0.55) : mix(cg1, cg2, (ct - 0.55) / 0.45);
            float3 coneCol = ringCol * (1.0 - cg.a) + cg.rgb;

            // 4a. Trefoil glass-turbine interference on strong bass drops (smooth 3-fold symmetry, no atan2 seam!)
            if (u.triAlpha > 0.02) {
                float rPetal = u.innerR * (0.68 + u.bassSmooth * 0.28);
                if (r < rPetal * 1.02) {
                    float2 rp = rot2(p, -u.rotAngle * 0.30);
                    float pa = atan2(rp.y, rp.x) + 1.57079632679;
                    float pt = clamp(r / max(1.0, rPetal), 0.0, 1.0);
                    float3 pCol = (pt < 0.55)
                        ? mix(u.leftColor.rgb, u.rightColor.rgb, pt / 0.55)
                        : mix(u.rightColor.rgb, u.leftColor.rgb, (pt - 0.55) / 0.45);
                    float pA = (pt < 0.55)
                        ? mix(u.triAlpha * 0.72, u.triAlpha * 0.36, pt / 0.55)
                        : mix(u.triAlpha * 0.36, u.triAlpha * 0.06, (pt - 0.55) / 0.45);
                    // cos(3 * pa) is 2pi/3 periodic and continuous across atan2 wrap;
                    // smooth the angular modulation near r = 0 so there is zero center pinch.
                    float angLobe = pow(max(0.0, 0.5 + 0.5 * cos(pa * 3.0)), 2.2);
                    float hubFade = smoothstep(0.0, max(1.0, u.capR * 0.30), r);
                    float lobe = mix(0.45, angLobe, hubFade);
                    float radFade = smoothstep(rPetal * 0.96, rPetal * 0.65, r);
                    coneCol = additiveBlend(coneCol, pCol, lobe * radFade * pA * 1.15);
                }
            }

            // 4b. Inner dust-cap circle (exact premultiplied RGBA gradient)
            float capCov = clamp(0.5 - (r - u.capR) / px, 0.0, 1.0);
            if (capCov > 0.001) {
                float2 capOff = p - float2(0.0, -u.capR * 0.15);
                float capT = clamp((length(capOff) - u.capR * 0.05) / max(1.0, u.capR * 0.95), 0.0, 1.0);
                float4 kg0 = float4(u.bokehColor.rgb * (0.10 + u.bassSmooth * 0.12), 0.10 + u.bassSmooth * 0.12);
                float4 kg1 = float4((float3(2, 8, 5) / 255.0) * 0.48, 0.48);
                float4 kg2 = float4(0.0, 0.0, 0.0, 0.72);
                float4 kg = (capT < 0.78) ? mix(kg0, kg1, capT / 0.78) : mix(kg1, kg2, (capT - 0.78) / 0.22);
                float3 capPremul = coneCol * (1.0 - kg.a) + kg.rgb;
                coneCol = mix(coneCol, capPremul, capCov);
            }
            float capStrokeW = max(1.0, u.minDim * 0.0024) * 0.5;
            float capStrokeCov = clamp((capStrokeW + 0.5 * px - abs(r - u.capR)) / px, 0.0, 1.0);
            if (capStrokeCov > 0.001) {
                coneCol = mix(coneCol, u.leftColor.rgb, capStrokeCov * (0.16 + u.bassSmooth * 0.24));
            }

            // 4c. Double-layer liquid ripple band + echo & main curves
            float valMain = sampleBinLoop(ang, smoothBins);
            float valEcho = sampleBinLoop(ang, echoBins);
            float rMain = max(u.capR * 0.26, u.innerR - 2.0 - valMain * u.maxDepth);
            float rEcho = max(u.capR * 0.26, u.innerR - 2.0 - valEcho * u.maxDepth * 1.18);

            float dMain = r - rMain;
            float dEcho = r - rEcho;
            float mainPx = max(0.5, fwidth(dMain));
            float echoPx = max(0.5, fwidth(dEcho));

            // Translucent fill band between mainCurve and innerR
            float bandCov = clamp(0.5 + dMain / mainPx, 0.0, 1.0);
            if (bandCov > 0.001) {
                coneCol = mix(coneCol, u.leftColor.rgb, bandCov * (0.11 + u.bassSmooth * 0.08));
            }

            // Echo curve stroke (additive right color)
            float echoSW = max(0.7, u.minDim * 0.0017) * 0.5;
            float echoSCov = clamp((echoSW + 0.5 * echoPx - abs(dEcho)) / echoPx, 0.0, 1.0);
            if (echoSCov > 0.001) {
                coneCol = additiveBlend(coneCol, u.rightColor.rgb, echoSCov * 0.28);
            }

            // Main curve stroke (additive crisp silky white thread)
            float mainSW = max(0.9, u.minDim * 0.0022) * 0.5;
            float mainSCov = clamp((mainSW + 0.5 * mainPx - abs(dMain)) / mainPx, 0.0, 1.0);
            if (mainSCov > 0.001) {
                coneCol = additiveBlend(coneCol, float3(1.0), mainSCov * 0.48);
            }

            ringCol = mix(ringCol, coneCol, coneCov);
        }

        // 5. Split-symmetric razor-crisp glowing inner rim (soft seamless blend across vertical center)
        float dRim = abs(r - u.innerR);
        float rimGlowMax = max(5.5, u.minDim * 0.022) * (0.85 + u.bassSmooth * 0.50);
        if (dRim < rimGlowMax * 1.4) {
            float haloMix = smoothstep(-28.0, 28.0, p.x);
            float coreMix = smoothstep(-8.0, 8.0, p.x);
            float3 rimMain = mix(u.leftColor.rgb, u.rightColor.rgb, haloMix);
            float3 rimBright = mix(u.leftBright.rgb, u.rightBright.rgb, coreMix);

            float w1 = rimGlowMax * 0.5;
            float c1 = clamp((w1 + 0.5 * px - dRim) / px, 0.0, 1.0);
            float softHalo = exp(-(dRim * dRim) / (2.0 * max(2.0, w1 * 0.55) * max(2.0, w1 * 0.55)));
            ringCol = additiveBlend(ringCol, rimMain, (0.24 + u.bassSmooth * 0.20) * (c1 * 0.45 + softHalo * 0.55));

            float w2 = max(1.9, u.minDim * 0.0056) * 0.5;
            float c2 = clamp((w2 + 0.5 * px - dRim) / px, 0.0, 1.0);
            ringCol = additiveBlend(ringCol, rimBright, c2 * 0.94);

            float w3 = max(0.8, u.minDim * 0.0018) * 0.5;
            float c3 = clamp((w3 + 0.5 * px - dRim) / px, 0.0, 1.0);
            ringCol = additiveBlend(ringCol, float3(1.0), c3 * (0.45 + u.bassSmooth * 0.30));
        }

        // Apply opacity over bg + gentle dithering
        float3 finalCol = mix(col, ringCol, u.opacity) + ignNoise(in.position.xy) / 255.0;
        return float4(clamp(finalCol, 0.0, 1.0), 1.0);
    }

    vertex SpriteVertOut sw_sprite_vertex(
        uint vid [[vertex_id]],
        uint iid [[instance_id]],
        constant SubwooferUniforms& u [[buffer(0)]],
        const device SpriteInstance* instances [[buffer(1)]]
    ) {
        const float2 quad[6] = {
            float2(-1, -1), float2(1, -1), float2(-1, 1),
            float2(-1, 1), float2(1, -1), float2(1, 1)
        };
        SpriteInstance inst = instances[iid];
        float extent = (inst.kind < 0.5) ? (inst.size + 1.5) : (inst.size * 2.2 + 4.0);
        float2 q = quad[vid];
        float2 localP = q * extent;
        float2 worldP = inst.pos + localP;
        float2 ndc = float2(
            worldP.x / (u.resolution.x * 0.5),
            -(worldP.y / (u.resolution.y * 0.5))
        );

        SpriteVertOut out;
        out.position = float4(ndc, 0.0, 1.0);
        out.localP = localP;
        out.worldP = worldP;
        out.size = inst.size;
        out.alpha = inst.alpha;
        out.kind = inst.kind;
        out.clipR = inst.clipR;
        return out;
    }

    fragment float4 sw_sprite_fragment(SpriteVertOut in [[stage_in]]) {
        if (in.clipR > 0.0) {
            if (length(in.worldP) > in.clipR) discard_fragment();
        }
        float d;
        if (in.kind < 0.5) {
            // Liquid ripple bead (circle SDF)
            d = length(in.localP) - in.size;
        } else {
            // Exact 8-point cross-star SDF folded into 1/8th octant
            float t = max(0.65, in.size * 0.13);
            float2 q = abs(in.localP);
            if (q.y > q.x) q = q.yx;
            float2 a = float2(in.size, 0.0);
            float2 b = float2(t, t);
            float2 ab = b - a;
            float h = clamp(dot(q - a, ab) / dot(ab, ab), 0.0, 1.0);
            float dist = length(q - (a + ab * h));
            float side = ab.x * (q.y - a.y) - ab.y * (q.x - a.x);
            d = (side >= 0.0) ? -dist : dist;
        }
        float px = max(0.35, fwidth(d));
        float cov = clamp(0.5 - d / px, 0.0, 1.0);
        if (in.kind < 0.5) {
            if (cov <= 0.001) discard_fragment();
            float a = cov * in.alpha;
            return float4(float3(a), a); // additive white bead premultiplied
        } else {
            // Crisp 8-point star core + tight sparkling core bloom + delicate ray halo
            float r = length(in.localP);
            float coreSig = max(1.0, in.size * 0.16);
            float coreBloom = exp(-(r * r) / (2.0 * coreSig * coreSig)) * 0.72;
            float rayHalo = exp(-max(0.0, d) / max(0.9, in.size * 0.14)) * 0.24;
            float starAlpha = clamp(cov * 1.15 + coreBloom + rayHalo, 0.0, 1.45) * in.alpha;
            if (starAlpha <= 0.002) discard_fragment();
            return float4(float3(starAlpha), starAlpha); // additive white premultiplied
        }
    }
    """

    private let device: MTLDevice
    private var fullPipeline: MTLRenderPipelineState?
    private var spritePipeline: MTLRenderPipelineState?

    private var spriteBuffers: [MTLBuffer] = []
    private var spriteBufferCapacity: Int = 0
    private var bufferRingIdx: Int = 0
    private var sprites: [SpriteInstance] = []

    // Exact v9 parameters
    private let ringThick: Float = 0.31
    private let trefoilParam: Float = 0.85
    private let dotAmp: Float = 1.60
    private let rotSpeed: Float = 0.30
    private let halfBins = 64

    private var bokeh: [BokehOrb] = []
    private var stars: [StarItem] = []
    private var bokehUniforms: [SIMD4<Float>] = Array(repeating: .zero, count: 14)

    private var rawBins = [Float](repeating: 0, count: 64)
    private var tmpBins = [Float](repeating: 0, count: 64)
    private var smoothBins = [Float](repeating: 0, count: 64)
    private var echoBins = [Float](repeating: 0, count: 64)
    private var mainPts = [SIMD2<Float>](repeating: .zero, count: 256)
    private var echoPts = [SIMD2<Float>](repeating: .zero, count: 256)

    private var simTime: Float = 0
    private var rippleTime: Float = 0
    private var rotAngle: Float = 0
    private var bassSmooth: Float = 0
    private var bassAvg: Float = 0.35
    private var energySmooth: Float = 0

    init?(device: MTLDevice, pixelFormat: MTLPixelFormat) {
        self.device = device
        initAtmosphere()
        do {
            let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
            guard let fullV = library.makeFunction(name: "sw_full_vertex"),
                  let fullF = library.makeFunction(name: "sw_full_fragment"),
                  let sprV = library.makeFunction(name: "sw_sprite_vertex"),
                  let sprF = library.makeFunction(name: "sw_sprite_fragment") else {
                return nil
            }

            let fullDesc = MTLRenderPipelineDescriptor()
            fullDesc.vertexFunction = fullV
            fullDesc.fragmentFunction = fullF
            fullDesc.colorAttachments[0].pixelFormat = pixelFormat
            fullDesc.colorAttachments[0].isBlendingEnabled = false
            self.fullPipeline = try device.makeRenderPipelineState(descriptor: fullDesc)

            let sprDesc = MTLRenderPipelineDescriptor()
            sprDesc.vertexFunction = sprV
            sprDesc.fragmentFunction = sprF
            sprDesc.colorAttachments[0].pixelFormat = pixelFormat
            sprDesc.colorAttachments[0].isBlendingEnabled = true
            sprDesc.colorAttachments[0].sourceRGBBlendFactor = .one
            sprDesc.colorAttachments[0].destinationRGBBlendFactor = .one
            sprDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
            sprDesc.colorAttachments[0].destinationAlphaBlendFactor = .one
            self.spritePipeline = try device.makeRenderPipelineState(descriptor: sprDesc)
        } catch {
            NSLog("AuraEQ Subwoofer Metal pipeline error: \(error)")
            return nil
        }
    }

    private func initAtmosphere() {
        var seed: UInt32 = 1337
        func rand() -> Float {
            seed = seed &* 1664525 &+ 1013904223
            return Float(seed) / 4294967296.0
        }
        bokeh = (0..<14).map { _ in
            BokehOrb(
                x: rand(), y: rand(),
                r: 0.05 + rand() * 0.11,
                vx: (rand() - 0.5) * 0.015,
                vy: (rand() - 0.5) * 0.012,
                phase: rand() * Float.pi * 2.0,
                alpha: 0.12 + rand() * 0.22
            )
        }
        stars = (0..<20).map { _ in
            StarItem(
                x: rand(), y: rand(),
                s: 4.0 + rand() * 11.0,
                phase: rand() * Float.pi * 2.0,
                spd: 1.4 + rand() * 2.4,
                vx: (rand() - 0.5) * 0.008,
                vy: (rand() - 0.5) * 0.006,
                inside: rand() < 0.28
            )
        }
    }

    private func hslToRGB(hDeg: Float, sPct: Float, lPct: Float) -> SIMD3<Float> {
        let h = fmod(fmod(hDeg, 360.0) + 360.0, 360.0) / 60.0
        let s = sPct / 100.0
        let l = lPct / 100.0
        let c = (1.0 - abs(2.0 * l - 1.0)) * s
        let x = c * (1.0 - abs(fmod(h, 2.0) - 1.0))
        let m = l - c * 0.5
        let rgb: SIMD3<Float>
        if h < 1 { rgb = SIMD3(c, x, 0) }
        else if h < 2 { rgb = SIMD3(x, c, 0) }
        else if h < 3 { rgb = SIMD3(0, c, x) }
        else if h < 4 { rgb = SIMD3(0, x, c) }
        else if h < 5 { rgb = SIMD3(x, 0, c) }
        else { rgb = SIMD3(c, 0, x) }
        return rgb + SIMD3(repeating: m)
    }

    private func ensureSpriteBuffer(bytesNeeded: Int) -> MTLBuffer? {
        if spriteBuffers.count < 2 || spriteBufferCapacity < bytesNeeded {
            let cap = max(bytesNeeded, 32 * 1024)
            guard let b0 = device.makeBuffer(length: cap, options: .storageModeShared),
                  let b1 = device.makeBuffer(length: cap, options: .storageModeShared) else {
                return nil
            }
            spriteBuffers = [b0, b1]
            spriteBufferCapacity = cap
        }
        let buf = spriteBuffers[bufferRingIdx]
        bufferRingIdx = (bufferRingIdx + 1) % spriteBuffers.count
        return buf
    }

    private func appendBeads(pts: [SIMD2<Float>], step: Float, baseR: Float, innerR: Float, maxDepth: Float, alphaScale: Float, opacity: Float) {
        var carry: Float = 0
        let n = pts.count
        let safeMaxD = max(1.0, maxDepth)
        for i in 0..<n {
            let p0 = pts[i]
            let p1 = pts[(i + 1) % n]
            let dx = p1.x - p0.x
            let dy = p1.y - p0.y
            let len = hypot(dx, dy)
            if len < 0.001 { continue }
            var d = carry
            while d <= len {
                let u = d / len
                let x = p0.x + dx * u
                let y = p0.y + dy * u
                let depth = min(1.0, max(0.0, (innerR - hypot(x, y)) / safeMaxD))
                let r = baseR * (0.58 + pow(depth, 0.72) * 0.68)
                let a = (0.20 + pow(depth, 0.65) * 0.80) * alphaScale * opacity
                sprites.append(SpriteInstance(pos: SIMD2(x, y), size: r, alpha: a, kind: 0, clipR: innerR))
                d += step
            }
            carry = d - len
        }
    }

    func encode(
        into encoder: MTLRenderCommandEncoder,
        drawableSize: SIMD2<Float>,
        backingScale: Float,
        dt: Float,
        snapshot: AudioSnapshot,
        cfg: AuraConfig
    ) {
        guard let fullPipeline, let spritePipeline else { return }

        let logicalW = max(2.0, drawableSize.x / max(1.0, backingScale))
        let logicalH = max(2.0, drawableSize.y / max(1.0, backingScale))
        let minDim = min(logicalW, logicalH)
        let opacity = Float(cfg.opacity)

        if dt > 0 {
            simTime += dt
            let avgAlpha = 1.0 - exp(-dt / 0.55)
            bassAvg += (snapshot.bass - bassAvg) * avgAlpha

            var bass: Float = 0
            var energy: Float = 0
            if snapshot.activeFade > 0.02 {
                let punch = pow(max(0.0, snapshot.beat), 1.25) * 0.72
                let surge = max(0.0, snapshot.bass - bassAvg * 0.88) * 1.85
                bass = min(0.95, (punch + surge + snapshot.bass * 0.10) * snapshot.activeFade)
                energy = min(1.0, (snapshot.bass * 0.48 + snapshot.mid * 0.36 + snapshot.beat * 0.32) * snapshot.activeFade)
            }
            bassSmooth += (bass - bassSmooth) * min(1.0, dt * (bass > bassSmooth ? 24.0 : 8.0))
            energySmooth += (energy - energySmooth) * min(1.0, dt * (energy > energySmooth ? 18.0 : 6.0))
            rotAngle += dt * rotSpeed * (0.20 + bassSmooth * 1.25)
            rippleTime += dt * (0.25 + energySmooth * 1.15)

            let beatIdx = Int(floor(rippleTime * 2.04))
            let phrase = beatIdx % 16
            let focus: Float = (phrase % 8 < 4) ? 0.18 : 0.82
            for i in 0..<halfBins {
                if energySmooth <= 0.01 {
                    rawBins[i] = 0
                    continue
                }
                let u = Float(i) / Float(halfBins - 1)
                let env = 0.18 + 0.82 * exp(-pow((u - focus) / 0.38, 2.0))
                let w1 = pow(0.5 + 0.5 * sin(u * 20.0 - rippleTime * 5.2), 2.2)
                let w2 = pow(0.5 + 0.5 * sin(u * 11.5 + rippleTime * 3.1 + 1.1), 2.0)
                let w3 = pow(0.5 + 0.5 * cos(u * 31.0 - rippleTime * 7.8), 2.8) * 0.42
                let flutter = 0.55 + 0.45 * sin(rippleTime * 9.5 + Float(i) * 0.9)
                rawBins[i] = (0.03 + (w1 * 0.48 + w2 * 0.36 + w3) * env * flutter) * (0.18 + energySmooth * 0.92)
            }
            for i in 0..<halfBins {
                let prev = rawBins[max(0, i - 1)]
                let next = rawBins[min(halfBins - 1, i + 1)]
                tmpBins[i] = (prev + rawBins[i] * 2.2 + next) / 4.2
            }
            // Second gentle pass turns angular gear-tooth peaks into silky organic liquid waves
            for i in 0..<halfBins {
                let prev = tmpBins[max(0, i - 1)]
                let next = tmpBins[min(halfBins - 1, i + 1)]
                let target = (prev + tmpBins[i] * 2.0 + next) / 4.0
                let spd: Float = target > smoothBins[i] ? 22.0 : 9.0
                smoothBins[i] += (target - smoothBins[i]) * min(1.0, dt * spd)
                echoBins[i] += (smoothBins[i] - echoBins[i]) * min(1.0, dt * 3.6)
            }

            for i in 0..<bokeh.count {
                bokeh[i].x = fmod(bokeh[i].x + bokeh[i].vx * dt + 1.0, 1.0)
                bokeh[i].y = fmod(bokeh[i].y + bokeh[i].vy * dt + 1.0, 1.0)
            }
            for i in 0..<stars.count where !stars[i].inside {
                stars[i].x = fmod(stars[i].x + stars[i].vx * dt + 1.0, 1.0)
                stars[i].y = fmod(stars[i].y + stars[i].vy * dt + 1.0, 1.0)
            }
        }

        let lobePhase = sin(simTime * rotSpeed * 0.55) * 0.45 * min(1.0, bassSmooth * 1.6)
        let pulse = 1.0 + bassSmooth * 0.042
        let outerR = minDim * 0.43 * pulse
        let innerR = outerR * (1.0 - ringThick)
        let capR = innerR * 0.56
        let triAlpha = max(0.0, (bassSmooth - 0.56) / 0.44) * trefoilParam
        let maxDepth = innerR * 0.40 * dotAmp

        let leftHue: Float
        let rightHue: Float
        switch cfg.colorTheme {
        case .auto:
            leftHue = fmod(148.0 + simTime * 26.0, 360.0)
            rightHue = fmod(leftHue + 62.0, 360.0)
        case .cyber:
            leftHue = 285.0
            rightHue = 190.0
        case .sunset:
            leftHue = 38.0
            rightHue = 328.0
        case .emerald, .ice:
            leftHue = 148.0
            rightHue = 205.0
        }

        let bgRGB = hslToRGB(hDeg: leftHue, sPct: 58.0, lPct: 3.0)
        let bokehRGB = hslToRGB(hDeg: leftHue + 4.0, sPct: 92.0, lPct: 40.0)
        let leftRGB = hslToRGB(hDeg: leftHue, sPct: 98.0, lPct: 56.0)
        let leftBrightRGB = hslToRGB(hDeg: leftHue + 18.0, sPct: 100.0, lPct: 62.0)
        let rightRGB = hslToRGB(hDeg: rightHue, sPct: 98.0, lPct: 56.0)
        let rightBrightRGB = hslToRGB(hDeg: rightHue - 18.0, sPct: 100.0, lPct: 64.0)

        for i in 0..<bokeh.count {
            let b = bokeh[i]
            let br = b.r * minDim * (0.95 + bassSmooth * 0.18)
            let a = b.alpha * (0.72 + 0.28 * sin(simTime * 1.1 + b.phase)) * (0.85 + bassSmooth * 0.55)
            bokehUniforms[i] = SIMD4((b.x - 0.5) * logicalW, (b.y - 0.5) * logicalH, br, a)
        }

        var uniforms = SubwooferUniforms(
            resolution: SIMD2(logicalW, logicalH),
            time: simTime,
            rotAngle: rotAngle,
            lobePhase: lobePhase,
            bassSmooth: bassSmooth,
            opacity: opacity,
            innerR: innerR,
            outerR: outerR,
            capR: capR,
            triAlpha: triAlpha,
            maxDepth: maxDepth,
            minDim: minDim,
            dotBaseR: max(0.65, minDim * 0.0015),
            echoDotR: max(0.55, minDim * 0.0012),
            bgColor: SIMD4(bgRGB, 1),
            bokehColor: SIMD4(bokehRGB, 1),
            leftColor: SIMD4(leftRGB, 1),
            leftBright: SIMD4(leftBrightRGB, 1),
            rightColor: SIMD4(rightRGB, 1),
            rightBright: SIMD4(rightBrightRGB, 1)
        )

        // Pass 1: Full-screen analytical Subwoofer Ring shader
        encoder.setRenderPipelineState(fullPipeline)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<SubwooferUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<SubwooferUniforms>.stride, index: 0)
        bokehUniforms.withUnsafeBytes { if let base = $0.baseAddress { encoder.setFragmentBytes(base, length: $0.count, index: 1) } }
        smoothBins.withUnsafeBytes { if let base = $0.baseAddress { encoder.setFragmentBytes(base, length: $0.count, index: 2) } }
        echoBins.withUnsafeBytes { if let base = $0.baseAddress { encoder.setFragmentBytes(base, length: $0.count, index: 3) } }
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)

        // Pass 2: Instanced SDF liquid ripple beads + cross-stars (256-sample mirrored Catmull-Rom)
        let segs = 256
        func mirrorIdx(_ i: Int) -> Int {
            if i < 0 { return -i - 1 }
            if i > 63 { return 127 - i }
            return i
        }
        func catmullSample(_ bins: [Float], sym: Float) -> Float {
            let s = max(0, min(63, sym))
            let i1 = Int(floor(s))
            let t = s - Float(i1)
            let p0 = bins[mirrorIdx(i1 - 1)]
            let p1 = bins[i1]
            let p2 = bins[mirrorIdx(i1 + 1)]
            let p3 = bins[mirrorIdx(i1 + 2)]
            let t2 = t * t
            let t3 = t2 * t
            let v = 0.5 * ((2.0 * p1)
                         + (-p0 + p2) * t
                         + (2.0 * p0 - 5.0 * p1 + 4.0 * p2 - p3) * t2
                         + (-p0 + 3.0 * p1 - 3.0 * p2 + p3) * t3)
            return max(0, v)
        }
        for i in 0..<segs {
            let fIdx = (Float(i) / Float(segs)) * 128.0
            let sym = (fIdx < 64.0) ? fIdx : (127.0 - fIdx)
            let ang = Float.pi * 0.5 - (Float(i) / Float(segs)) * Float.pi * 2.0
            let c = cos(ang), s = sin(ang)
            let rMain = max(capR * 0.26, innerR - 2.0 - catmullSample(smoothBins, sym: sym) * maxDepth)
            let rEcho = max(capR * 0.26, innerR - 2.0 - catmullSample(echoBins, sym: sym) * maxDepth * 1.18)
            mainPts[i] = SIMD2(c * rMain, s * rMain)
            echoPts[i] = SIMD2(c * rEcho, s * rEcho)
        }

        sprites.removeAll(keepingCapacity: true)
        appendBeads(pts: echoPts, step: max(1.8, minDim * 0.0038), baseR: uniforms.echoDotR, innerR: innerR, maxDepth: maxDepth, alphaScale: 0.44, opacity: opacity)
        appendBeads(pts: mainPts, step: max(1.4, minDim * 0.0028), baseR: uniforms.dotBaseR, innerR: innerR, maxDepth: maxDepth, alphaScale: 0.98, opacity: opacity)

        for s in stars {
            if s.inside {
                let tw = 0.35 + 0.65 * (0.5 + 0.5 * sin(simTime * s.spd + s.phase))
                let sx = (s.x - 0.5) * innerR * 1.75
                let sy = (s.y - 0.5) * innerR * 1.75
                sprites.append(SpriteInstance(pos: SIMD2(sx, sy), size: s.s * 0.75, alpha: tw * 0.85 * opacity, kind: 1, clipR: innerR))
            } else {
                let tw = 0.25 + 0.75 * (0.5 + 0.5 * sin(simTime * s.spd + s.phase))
                let sx = (s.x - 0.5) * logicalW
                let sy = (s.y - 0.5) * logicalH
                sprites.append(SpriteInstance(pos: SIMD2(sx, sy), size: s.s * (0.85 + bassSmooth * 0.18), alpha: tw * 0.85, kind: 1, clipR: 0))
            }
        }

        let spriteBytes = sprites.count * MemoryLayout<SpriteInstance>.stride
        guard spriteBytes > 0, let sprBuf = ensureSpriteBuffer(bytesNeeded: spriteBytes) else { return }
        sprites.withUnsafeBytes { if let base = $0.baseAddress { memcpy(sprBuf.contents(), base, spriteBytes) } }

        encoder.setRenderPipelineState(spritePipeline)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<SubwooferUniforms>.stride, index: 0)
        encoder.setVertexBuffer(sprBuf, offset: 0, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: sprites.count)
    }
}
