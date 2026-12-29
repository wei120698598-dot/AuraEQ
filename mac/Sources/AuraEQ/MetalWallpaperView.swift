import AppKit
import Foundation
import Metal
import MetalKit
import simd

struct ShaderUniforms {
    var resolution: SIMD2<Float>
    var mouse: SIMD2<Float>
    var mouseVel: SIMD2<Float>
    var time: Float
    var mouseEnergy: Float
    var bass: Float
    var mid: Float
    var treble: Float
    var beat: Float
    var glow: Float
    var mode: Int32
    var pad: SIMD2<Float> = .zero
}

struct WaterSimUniforms {
    var prevMouse: SIMD2<Float>
    var currMouse: SIMD2<Float>
    var aspect: Float
    var speed: Float
    var moving: Float
    var damping: Float
}

struct MeshTunnelUniforms {
    var aspect: Float
    var time: Float
    var travel: Float
    var bass: Float
    var beat: Float
    var activeFade: Float
    var steerX: Float
    var steerY: Float
}

private let metalShaderSource = """
#include <metal_stdlib>
using namespace metal;

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

struct Uniforms {
    float2 resolution;
    float2 mouse;
    float2 mouseVel;
    float time;
    float mouseEnergy;
    float bass;
    float mid;
    float treble;
    float beat;
    float glow;
    int mode;
    float2 pad;
};

struct WaterSimUniforms {
    float2 prevMouse;
    float2 currMouse;
    float aspect;
    float speed;
    float moving;
    float damping;
};

// Real 2D Smoke Velocity & Density Advection GPU Compute Kernel (256x144 RGBA16F ping-pong)
// RG = fluid velocity (vx, vy), B = cleared/thinned smoke channel, A = displaced edge wisp
kernel void smoke_sim_kernel(
    texture2d<float, access::sample> prevTex [[texture(0)]],
    texture2d<float, access::write> nextTex [[texture(1)]],
    constant WaterSimUniforms& w [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    uint width = nextTex.get_width();
    uint height = nextTex.get_height();
    if (gid.x >= width || gid.y >= height) return;

    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 invRes = float2(1.0 / float(width), 1.0 / float(height));
    float2 uv = (float2(gid) + 0.5) * invRes;

    // 1. Sample local state & gentle 4-neighbor viscous diffusion (keeps smoke soft & wispy)
    float4 c = prevTex.sample(s, uv);
    float4 l = prevTex.sample(s, uv - float2(invRes.x, 0.0));
    float4 r = prevTex.sample(s, uv + float2(invRes.x, 0.0));
    float4 d = prevTex.sample(s, uv - float2(0.0, invRes.y));
    float4 u = prevTex.sample(s, uv + float2(0.0, invRes.y));
    float4 diffused = c * 0.68 + (l + r + d + u) * 0.08;

    // 2. Semi-Lagrangian advection: smoke drifts & curls lazily along its own velocity field
    float2 backUv = uv - diffused.xy * float2(1.0 / max(0.5, w.aspect), 1.0) * 0.011;
    float4 adv = prevTex.sample(s, backUv);
    // Blend slightly with diffused state for velvety smoke viscosity
    float4 state = mix(adv, diffused, 0.22);

    // Subtle curl / vorticity confinement so the wake curls like lazy smoke ribbons
    float curl = (r.y - l.y) - (u.x - d.x);
    float2 vortForce = float2(u.y - d.y, -(r.x - l.x)) * curl * 0.35;
    state.xy = (state.xy + vortForce) * 0.976; // velocity inertia (~2.5-3s)
    state.z *= 0.984;                          // cleared channel heals slowly back (~3s)
    state.w *= 0.980;                          // displaced wisps dissolve softly

    // 3. Hand sweeping through smoke: gently push smoke forward & part it softly to both sides
    if (w.moving > 0.5) {
        float2 p = uv * float2(w.aspect, 1.0);
        float2 a = w.prevMouse * float2(w.aspect, 1.0);
        float2 b = w.currMouse * float2(w.aspect, 1.0);
        float2 ba = b - a;
        float segLen = length(ba);
        if (segLen > 1e-5) {
            float2 dir = ba / segLen;
            float2 perp = float2(-dir.y, dir.x);
            float h = clamp(dot(p - a, ba) / (segLen * segLen), 0.0, 1.0);
            float2 diff = p - (a + ba * h);
            float dist = length(diff);
            float side = dot(diff, perp);

            // Soft hand-sized Gaussian brush (radius ~0.048 in screen height)
            float brush = exp(-(dist * dist) / 0.0024);
            float strength = min(0.85, 0.20 + w.speed * 0.55);

            // Forward drag + gentle outward parting + subtle opposite-side curl
            float2 pushVel = dir * brush * strength * 0.55
                           + perp * (side / max(0.018, dist + 0.018)) * brush * strength * 0.22;
            state.xy += pushVel;

            // Center of sweep thins out slightly (revealing deeper space behind smoke)
            state.z = min(1.0, state.z + brush * strength * 0.28);

            // Soft ring of displaced smoke gathers gently at the edges of the sweep
            float edgeRing = exp(-pow((dist - 0.055) / 0.032, 2.0));
            state.w = min(1.0, state.w + edgeRing * strength * 0.20);
        }
    }

    state.xy = clamp(state.xy, float2(-1.4), float2(1.4));
    nextTex.write(state, gid);
}

vertex VertexOut aura_vertex(uint vid [[vertex_id]]) {
    float2 pos[6] = {
        float2(-1.0, -1.0), float2( 1.0, -1.0), float2(-1.0,  1.0),
        float2(-1.0,  1.0), float2( 1.0, -1.0), float2( 1.0,  1.0)
    };
    VertexOut out;
    out.position = float4(pos[vid], 0.0, 1.0);
    out.uv = pos[vid] * 0.5 + 0.5;
    return out;
}

static float hash21(float2 p) {
    p = fract(p * float2(123.34, 456.21));
    p += dot(p, p + 45.32);
    return fract(p.x * p.y);
}

static float noise2d(float2 p) {
    float2 i = floor(p);
    float2 f = fract(p);
    float2 u = f * f * (3.0 - 2.0 * f);
    return mix(
        mix(hash21(i + float2(0.0, 0.0)), hash21(i + float2(1.0, 0.0)), u.x),
        mix(hash21(i + float2(0.0, 1.0)), hash21(i + float2(1.0, 1.0)), u.x),
        u.y
    );
}

static float fbm(float2 p) {
    float v = 0.0;
    float a = 0.5;
    float2x2 rot = float2x2(0.8, 0.6, -0.6, 0.8);
    for (int i = 0; i < 5; i++) {
        v += a * noise2d(p);
        p = rot * p * 2.04 + float2(1.7, 9.2);
        a *= 0.5;
    }
    return v;
}

static float3 renderNebula(float2 uv, constant Uniforms& u, texture2d<float> smokeTex) {
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    float4 sm = smokeTex.sample(s, uv);
    float2 smokeVel = sm.xy;
    float clearing = sm.z; // 0..1: softly thinned smoke channel
    float wisp = sm.w;     // 0..1: subtly gathered smoke edge

    float aspect = u.resolution.x / max(1.0, u.resolution.y);
    float2 p = (uv - 0.5) * float2(aspect, 1.0);
    // Gently advect the nebula clouds along the lazy smoke velocity field
    float2 wp = p - smokeVel * 0.16;
    float t = u.time * 0.14;
    float r = length(p);

    float2 q = float2(
        fbm(wp * 1.6 + float2(t, -t * 0.6)),
        fbm(wp * 1.6 + float2(-t * 0.7, t * 0.9) + 4.2)
    );
    float f = fbm(wp * 2.1 + q * (1.8 + u.bass * 0.65 * u.glow) + float2(t * 0.3));

    // Hand sweeping through smoke gently thins the cloud density in the wake & puffs wisps at edges
    float density = clamp(f * (1.0 - clearing * 0.32) + wisp * 0.10, 0.0, 1.0);

    float3 cDeep = float3(0.015, 0.025, 0.065);
    float3 cCyan = float3(0.08, 0.68, 0.86);
    float3 cViolet = float3(0.48, 0.18, 0.88);
    float3 cMagenta = float3(0.92, 0.25, 0.58);

    float3 col = mix(cDeep, cViolet, smoothstep(0.18, 0.72, density));
    col = mix(col, cCyan, smoothstep(0.35, 0.85, q.x) * (0.75 - clearing * 0.20));
    col = mix(col, cMagenta, smoothstep(0.45, 0.92, q.y) * (0.35 + u.mid * 0.45) * (1.0 - clearing * 0.18));

    // Faintest wisp catchlight where smoke curls softly at the edges (no water glare)
    col += mix(cViolet, cCyan, q.x) * wisp * f * 0.12;

    float core = exp(-r * (2.6 - u.bass * 0.8 * u.glow));
    col += (cCyan * 0.45 + cViolet * 0.55) * core * (0.28 + (u.bass * 0.65 + u.beat * 0.55) * u.glow);

    // Background stars remain steady in deep space, becoming subtly clearer where smoke parts
    float2 starGrid = floor(uv * float2(220.0, 140.0));
    float starRnd = hash21(starGrid);
    if (starRnd > 0.991) {
        float2 cellUv = fract(uv * float2(220.0, 140.0)) - 0.5;
        float d = length(cellUv);
        float twinkle = 0.55 + 0.45 * sin(u.time * (2.0 + starRnd * 5.0) + starRnd * 40.0);
        col += float3(0.85, 0.94, 1.0) * smoothstep(0.24, 0.0, d) * twinkle * (0.7 + u.treble * 0.6) * (1.0 + clearing * 0.45);
    }

    col *= 1.0 - smoothstep(0.55, 1.35, r) * 0.45;
    return col;
}

static float3 renderLiquid(float2 uv, constant Uniforms& u) {
    float aspect = u.resolution.x / max(1.0, u.resolution.y);
    float2 p = (uv - 0.5) * float2(aspect, 1.0);
    float2 mp = (u.mouse - 0.5) * float2(aspect, 1.0);
    float md = length(p - mp);
    float t = u.time * 0.35;

    float3 col = mix(float3(0.02, 0.025, 0.055), float3(0.05, 0.03, 0.11), uv.y);

    for (int i = 0; i < 5; i++) {
        float fi = float(i);
        float speed = 0.55 + fi * 0.18;
        float freq = 1.8 + fi * 0.55;
        float amp = (0.14 + 0.04 * fi) * (1.0 + (u.bass * 0.55 + u.beat * 0.35) * u.glow);
        float yOff = -0.18 + fi * 0.095;

        // Cursor smoothly parts and ripples the silk ribbons (returns to rest when idle)
        float mPush = exp(-md * md * 9.0) * (p.y - mp.y) * (u.mouseEnergy * 1.15);
        float wave = sin(p.x * freq + t * speed + fi * 1.3) * amp
                   + cos(p.x * freq * 1.7 - t * speed * 0.8) * amp * 0.45
                   + mPush;
        float dist = abs(p.y - yOff - wave);
        float glowBand = 0.018 / (dist + 0.016);
        float sharpCore = smoothstep(0.025, 0.0, dist);

        float3 ribbonCol = 0.5 + 0.5 * cos(float3(0.0, 1.8, 3.6) + fi * 0.85 + p.x * 0.9 + t * 0.4);
        col += ribbonCol * (glowBand * 0.13 + sharpCore * 0.28) * (0.72 + u.mid * 0.5 + u.beat * 0.35 * u.glow + exp(-md * 4.5) * u.mouseEnergy * 0.45);
    }

    float bloom = exp(-length(p * float2(0.8, 1.4)) * 1.9);
    col += float3(0.18, 0.45, 0.85) * bloom * (0.14 + u.bass * 0.25 * u.glow);
    col += float3(0.28, 0.78, 0.98) * exp(-md * 5.2) * (u.mouseEnergy * 0.32);
    return col;
}

static float3 renderHorizon(float2 uv, constant Uniforms& u) {
    float horizon = 0.44 + (u.mouse.y - 0.5) * 0.03;
    float camShift = (u.mouse.x - 0.5) * 0.14;
    float3 col = float3(0.012, 0.016, 0.04);

    if (uv.y >= horizon) {
        float sy = (uv.y - horizon) / max(0.001, 1.0 - horizon);
        float3 skyTop = float3(0.015, 0.02, 0.065);
        float3 skyMid = float3(0.09, 0.06, 0.24);
        float3 skyLow = float3(0.28, 0.14, 0.42);
        col = mix(skyLow, skyMid, smoothstep(0.0, 0.38, sy));
        col = mix(col, skyTop, smoothstep(0.32, 1.0, sy));

        float2 sunPos = float2(0.5 + camShift * 0.45, horizon + 0.07);
        float2 dp = (uv - sunPos) * float2(u.resolution.x / max(1.0, u.resolution.y), 1.0);
        float sd = length(dp);
        float sunGlow = exp(-sd * (3.6 - u.bass * 0.9 * u.glow));
        col += float3(0.32, 0.82, 0.98) * sunGlow * (0.36 + (u.bass * 0.5 + u.beat * 0.45) * u.glow);
        col += float3(0.95, 0.38, 0.72) * exp(-sd * 7.5) * (0.32 + u.beat * 0.4 * u.glow);

        float c = fbm(float2(uv.x * 3.5 + u.time * 0.03 + camShift, sy * 4.0));
        col += float3(0.18, 0.22, 0.45) * smoothstep(0.45, 0.82, c) * (1.0 - sy) * 0.32;
    } else {
        float depth = max(0.008, horizon - uv.y);
        float z = 0.26 / depth;
        float x = (uv.x - 0.5 - camShift * 0.5) * (u.resolution.x / max(1.0, u.resolution.y)) * z;

        float zScroll = z + u.time * 1.45;
        float2 coord = float2(x * 1.25, zScroll * 0.85);
        float2 grid = abs(fract(coord - 0.5) - 0.5) / max(float2(0.001), fwidth(coord));
        float line = 1.0 - min(min(grid.x, grid.y), 1.0);
        float fade = exp(-depth * 4.2) * smoothstep(0.008, 0.06, depth);

        float3 floorBase = mix(float3(0.08, 0.04, 0.18), float3(0.01, 0.015, 0.035), smoothstep(0.0, 0.35, depth));
        float3 gridCol = mix(float3(0.18, 0.92, 0.96), float3(0.75, 0.32, 0.98), clamp(abs(x) * 0.22, 0.0, 1.0));
        col = floorBase + gridCol * line * fade * (0.62 + (u.bass * 0.65 + u.beat * 0.5) * u.glow);

        float refl = exp(-abs(uv.x - (0.5 + camShift * 0.45)) * 4.5) * exp(-depth * 7.0);
        col += float3(0.35, 0.78, 1.0) * refl * (0.32 + u.bass * 0.4 * u.glow);
    }

    float seam = exp(-abs(uv.y - horizon) * 140.0);
    col += float3(0.55, 0.92, 1.0) * seam * (0.55 + u.beat * 0.65 * u.glow);
    return col;
}

static float3 renderBlackhole(float2 uv, constant Uniforms& u) {
    float aspect = u.resolution.x / max(1.0, u.resolution.y);
    float2 p = (uv - 0.5) * float2(aspect, 1.0);
    float2 mp = (u.mouse - 0.5) * float2(aspect, 1.0);
    float md = length(p - mp);
    // Subtle gravitational lensing shift toward cursor (returns to rest when idle)
    float2 lp = p - (p - mp) * exp(-md * md * 9.0) * (u.mouseEnergy * 0.16);
    float r = length(lp);
    float ang = atan2(lp.y, lp.x);
    float t = u.time * 0.45;

    float swirl = ang + 1.8 / (r + 0.12) - t;
    float plasma = fbm(float2(r * 6.5 - t * 0.6, swirl * 2.2));
    float ringRadius = 0.22 + u.bass * 0.03 * u.glow;

    float halo = exp(-abs(r - ringRadius) * 13.0) * (0.85 + plasma * 1.15);
    float outerDisk = exp(-abs(lp.y * 4.2 + sin(lp.x * 3.0) * 0.05) * 5.0) * exp(-r * 2.2) * (0.6 + plasma);

    float3 col = float3(0.008, 0.01, 0.022);
    float3 gold = float3(1.0, 0.62, 0.22);
    float3 ember = float3(0.95, 0.26, 0.18);
    float3 blueRim = float3(0.35, 0.72, 1.0);

    col += mix(ember, gold, plasma) * halo * (0.95 + (u.bass * 0.8 + u.beat * 0.7) * u.glow);
    col += mix(gold, float3(1.0, 0.92, 0.78), 0.4) * outerDisk * (0.65 + u.mid * 0.5);
    col += blueRim * exp(-abs(r - ringRadius * 0.92) * 32.0) * (0.55 + u.beat * 0.8 * u.glow);
    col += mix(gold, blueRim, 0.5) * exp(-md * 5.5) * (u.mouseEnergy * 0.32);

    float shadow = smoothstep(ringRadius * 0.72, ringRadius * 0.88, r);
    col *= shadow;

    float2 sg = floor(uv * float2(200.0, 120.0));
    float sr = hash21(sg);
    if (sr > 0.992 && r > ringRadius * 1.25) {
        float2 cu = fract(uv * float2(200.0, 120.0)) - 0.5;
        col += float3(0.85, 0.92, 1.0) * smoothstep(0.22, 0.0, length(cu)) * (0.7 + exp(-md * 5.0) * u.mouseEnergy * 0.9);
    }
    return col;
}

static float3 renderPrism(float2 uv, constant Uniforms& u) {
    float aspect = u.resolution.x / max(1.0, u.resolution.y);
    float2 p = (uv - 0.5) * float2(aspect, 1.0);
    float2 mp = (u.mouse - 0.5) * float2(aspect, 1.0);
    float md = length(p - mp);
    float t = u.time * 0.28;

    float2 wp = p + (p - mp) * exp(-md * md * 7.0) * (u.mouseEnergy * 0.30);
    float2 z = wp * 2.4;
    float v = 0.0;
    for (int i = 0; i < 4; i++) {
        z = float2(
            sin(z.y * 1.4 + t + float(i) * 1.1),
            cos(z.x * 1.4 - t * 0.85 + float(i) * 0.9)
        ) + wp * (1.1 + u.bass * 0.25 * u.glow);
        v += exp(-abs(z.x * z.y) * 5.0);
    }
    v *= 0.28;

    float3 base = float3(0.015, 0.018, 0.036);
    float3 prismCol = 0.5 + 0.5 * cos(float3(0.0, 2.0, 4.0) + v * 3.2 + t * 0.6 + wp.x * 1.4 + u.treble * 1.2 + exp(-md * 4.0) * u.mouseEnergy * 1.5);
    float3 col = base + prismCol * pow(v, 1.45) * (0.85 + (u.mid * 0.55 + u.beat * 0.55) * u.glow + exp(-md * 4.5) * u.mouseEnergy * 0.55);
    col *= 1.0 - smoothstep(0.55, 1.35, length(p)) * 0.42;
    return col;
}

static float3 renderTunnel(float2 uv, constant Uniforms& u) {
    float aspect = u.resolution.x / max(1.0, u.resolution.y);
    // Smoothly steer the warp tunnel vanishing point toward cursor
    float2 steer = (u.mouse - 0.5) * float2(aspect, 1.0) * 0.22;
    float2 p = (uv - 0.5) * float2(aspect, 1.0) - steer;
    float r = max(0.03, length(p));
    float ang = atan2(p.y, p.x);
    float t = u.time * (1.25 + u.bass * 0.45 * u.glow);

    float depth = 0.55 / r + t;
    float rings = smoothstep(0.92, 1.0, sin(depth * 5.2));
    float spokes = smoothstep(0.95, 1.0, cos(ang * 12.0 + depth * 0.4));
    float grid = max(rings, spokes * 0.75);

    float plasma = fbm(float2(ang * 2.5, depth * 0.45));
    float3 c1 = float3(0.08, 0.88, 0.98);
    float3 c2 = float3(0.62, 0.24, 0.98);
    float3 c3 = float3(0.98, 0.25, 0.62);

    float3 wallCol = mix(c1, c2, plasma);
    wallCol = mix(wallCol, c3, smoothstep(0.5, 1.0, sin(depth * 0.5) * 0.5 + 0.5) * 0.45);

    float depthFade = smoothstep(0.03, 0.45, r);
    float3 col = float3(0.01, 0.014, 0.032) + wallCol * (0.14 + grid * 0.95) * depthFade * (0.78 + (u.bass * 0.6 + u.beat * 0.5) * u.glow);
    col += float3(0.65, 0.92, 1.0) * exp(-r * 8.5) * (0.55 + u.beat * 0.7 * u.glow);
    return col;
}

static float3 renderMeshTunnelBg(float2 uv, constant Uniforms& u) {
    float aspect = u.resolution.x / max(1.0, u.resolution.y);
    float2 steer = (u.mouse - 0.5) * float2(aspect, 1.0) * 0.12;
    float2 p = (uv - 0.5) * float2(aspect, 1.0) - steer;
    float r = length(p);
    // Crisp pitch-black abyss with a tight electric-cyan glow strictly hugging the inner tunnel throat
    float throat = exp(-pow((r - 0.21) / 0.075, 2.0)) * smoothstep(0.13, 0.19, r);
    float3 base = float3(0.001, 0.002, 0.006);
    float3 glowCol = float3(0.00, 0.22, 0.36) * throat * (0.75 + (u.bass * 0.55 + u.beat * 0.45) * u.glow);
    return base + glowCol;
}

struct MeshTunnelUniforms {
    float aspect;
    float time;
    float travel;
    float bass;
    float beat;
    float activeFade;
    float steerX;
    float steerY;
};

struct MeshVertexOut {
    float4 position [[position]];
    float4 color;
};

static float2 meshTunnelCenter(float wz) {
    return float2(
        sin(wz * 0.16) * 0.32 + cos(wz * 0.09) * 0.16,
        cos(wz * 0.14) * 0.24 + sin(wz * 0.08) * 0.14
    );
}

// 100% GPU procedural 3D displaced triangulated wireframe tunnel (0 CPU trig, 0 vertex buffer!)
vertex MeshVertexOut mesh_vertex(
    constant MeshTunnelUniforms& m [[buffer(0)]],
    const device float* bands [[buffer(1)]],
    uint vid [[vertex_id]])
{
    constexpr int ringCount = 48;
    constexpr int segs = 54;
    constexpr float dz = 0.35;
    constexpr float zNear = 0.46;
    constexpr float baseRadius = 2.65;
    constexpr float focalY = 1.56;

    int lineIdx = int(vid >> 1);
    int endBit = int(vid & 1);
    int cellIdx = lineIdx / 3;
    int edgeType = lineIdx % 3;
    int r0 = cellIdx / segs;
    int s0 = cellIdx % segs;

    MeshVertexOut out;
    if (r0 >= ringCount || (edgeType > 0 && r0 + 1 >= ringCount)) {
        out.position = float4(2.0, 2.0, 0.0, 1.0);
        out.color = float4(0.0);
        return out;
    }

    int r = r0;
    int s = s0;
    if (endBit == 1) {
        if (edgeType == 0) {
            s = (s0 + 1) % segs;
        } else if (edgeType == 1) {
            r = r0 + 1;
        } else {
            r = r0 + 1;
            s = (s0 + 1) % segs;
        }
    }

    int baseIdx = int(floor(m.travel / dz));
    float fracZ = m.travel - float(baseIdx) * dz;
    float2 camCenter = meshTunnelCenter(m.travel);

    int worldIdx = baseIdx + r;
    float worldZ = float(worldIdx) * dz;
    float relZ = max(0.24, zNear + float(r) * dz - fracZ);
    float depthT = float(r) / float(ringCount - 1);
    float2 tc = meshTunnelCenter(worldZ);
    float bend = 1.0 - exp(-relZ * 0.24);
    float offX = (tc.x - camCenter.x) * bend + m.steerX * depthT;
    float offY = (tc.y - camCenter.y) * bend + m.steerY * depthT;

    int ringBand = min(63, int((1.0 - depthT) * 40.0));
    float ringAudio = bands[ringBand] * m.activeFade * 0.24;
    float wzF = float(worldIdx);

    float ang = float(s) / float(segs) * 6.28318530718 + m.time * 0.075;
    int sym = s <= (segs / 2) ? s : (segs - s);
    int bIdx = min(63, int(float(sym) / float(segs / 2) * 46.0));
    float fft = bands[bIdx] * m.activeFade;

    float n1 = sin(ang * 3.0 + wzF * 0.36) * 0.25;
    float n2 = cos(ang * 5.0 - wzF * 0.60) * 0.17;
    float n3 = sin(ang * 8.0 + wzF * 1.10) * 0.11;
    float n4 = cos(ang * 13.0 - wzF * 1.52) * 0.06;
    float radial = baseRadius + n1 + n2 + n3 + n4 + (fft * 0.26 + ringAudio + m.beat * 0.12) * (0.45 + 0.55 * (1.0 - depthT));

    float vx = cos(ang) * radial + offX;
    float vy = sin(ang) * radial + offY;
    float focalX = focalY / max(0.5, m.aspect);
    out.position = float4((vx / relZ) * focalX, (vy / relZ) * focalY, 0.0, 1.0);

    // Iconic electric-cyan throat + deep cobalt-blue wireframe
    float colorDepthT = float(r0) / float(ringCount - 1);
    float throatGlow = pow(colorDepthT, 1.35);
    float farFade = (r0 == ringCount - 1) ? 0.55 : 1.0;
    float3 cThroat = float3(0.08, 0.96, 1.00);
    float3 cOuter  = float3(0.10, 0.34, 0.98);

    if (edgeType == 0) {
        float rMix = 0.25 + throatGlow * 0.75;
        float3 rgb = mix(cOuter, cThroat, rMix);
        float a = min(1.0, (0.34 + throatGlow * 0.62 + m.beat * 0.14) * farFade);
        out.color = float4(rgb, a);
    } else {
        float sMix = throatGlow * 0.42;
        float3 rgb = mix(cOuter, cThroat, sMix);
        float a = min(1.0, (0.18 + throatGlow * 0.42 + m.bass * 0.08) * farFade);
        out.color = float4(rgb, a);
    }
    return out;
}

fragment float4 mesh_fragment(MeshVertexOut in [[stage_in]]) {
    return in.color;
}

static float swHash(float n) {
    return fract(sin(n) * 43758.5453123);
}

// Helper: HSL -> RGB in [0,1]
static float3 swHsl2Rgb(float hDeg, float s, float l) {
    float h = fract(hDeg / 360.0);
    float c = (1.0 - abs(2.0 * l - 1.0)) * s;
    float x = c * (1.0 - abs(fmod(h * 6.0, 2.0) - 1.0));
    float m = l - c * 0.5;
    float3 rgb;
    float h6 = h * 6.0;
    if (h6 < 1.0) rgb = float3(c, x, 0.0);
    else if (h6 < 2.0) rgb = float3(x, c, 0.0);
    else if (h6 < 3.0) rgb = float3(0.0, c, x);
    else if (h6 < 4.0) rgb = float3(0.0, x, c);
    else if (h6 < 5.0) rgb = float3(x, 0.0, c);
    else rgb = float3(c, 0.0, x);
    return rgb + m;
}

// Mode 7: 星芒散焦 — Deep atmospheric obsidian + tri-tone drifting bokeh orbs + halo diamond cross-stars
float3 renderBokeh(float2 uv, constant Uniforms& u) {
    float aspect = u.resolution.x / max(1.0, u.resolution.y);
    float2 p = float2((uv.x - 0.5) * aspect, uv.y - 0.5);
    float t = u.time;
    float bass = clamp(u.bass, 0.0, 1.5);
    float g = max(0.3, u.glow);

    // Subtle parallax from cursor
    float2 mOff = (u.mouse - 0.5) * float2(aspect, 1.0) * 0.06;
    float2 pc = p - mOff * 0.4;

    // 1. Theme-matched atmospheric obsidian radial vignette (auto = smooth cycle matching v9!)
    int themeId = int(u.pad.x + 0.5);
    float cycHue = fmod(148.0 + t * 26.0, 360.0);
    float3 cA = swHsl2Rgb(cycHue, 0.96, 0.56);
    float3 cB = swHsl2Rgb(fmod(cycHue + 62.0, 360.0), 0.96, 0.56);
    float3 cC = swHsl2Rgb(fmod(cycHue + 28.0, 360.0), 0.90, 0.46);
    float3 bgBase = swHsl2Rgb(cycHue, 0.58, 0.03);
    if (themeId == 1) { // cyber
        cA = float3(0.21, 0.95, 1.00);
        cB = float3(0.55, 0.49, 1.00);
        cC = float3(1.00, 0.30, 0.62);
        bgBase = float3(0.012, 0.012, 0.032);
    } else if (themeId == 2) { // sunset
        cA = float3(1.00, 0.82, 0.40);
        cB = float3(1.00, 0.48, 0.33);
        cC = float3(0.97, 0.15, 0.52);
        bgBase = float3(0.028, 0.012, 0.016);
    } else if (themeId == 3) { // emerald
        cA = float3(0.20, 0.96, 0.77);
        cB = float3(0.02, 0.71, 0.83);
        cC = float3(0.23, 0.51, 0.96);
        bgBase = float3(0.008, 0.026, 0.022);
    } else if (themeId == 4) { // ice
        cA = float3(0.94, 0.98, 1.00);
        cB = float3(0.49, 0.83, 0.99);
        cC = float3(0.51, 0.55, 0.97);
        bgBase = float3(0.014, 0.020, 0.034);
    }
    float dist = length(pc);
    float3 col = bgBase;
    col += cA * exp(-dist * dist * 2.2) * (0.14 + bass * 0.16) * g;
    col += cB * exp(-dist * dist * 1.1) * (0.07 + bass * 0.08) * g;
    col *= smoothstep(1.35, 0.18, dist * 0.95);

    // 2. 16 drifting tri-tone soft Gaussian bokeh orbs
    for (int i = 0; i < 16; i++) {
        float fi = float(i);
        float rx = swHash(fi * 17.13 + 1.1);
        float ry = swHash(fi * 29.37 + 2.3);
        float rr = 0.055 + swHash(fi * 43.91 + 3.7) * 0.13;
        float vx = (swHash(fi * 11.73 + 4.9) - 0.5) * 0.022;
        float vy = (swHash(fi * 19.29 + 5.1) - 0.5) * 0.018;
        float ph = swHash(fi * 31.17 + 6.3) * 6.28318;
        float al = 0.09 + swHash(fi * 53.41 + 7.7) * 0.16;

        float2 bPos = fract(float2(rx + vx * t, ry + vy * t));
        float2 bp = float2((bPos.x - 0.5) * aspect, bPos.y - 0.5) - mOff * (0.35 + 0.15 * float(i % 3));
        float br = rr * (0.94 + bass * 0.22);
        float d = length(p - bp) / max(0.001, br);
        float falloff = exp(-d * d * 2.8) * (1.0 - smoothstep(0.9, 1.35, d));
        float pulse = 0.72 + 0.28 * sin(t * 0.95 + ph);
        int slot = i % 3;
        float3 bCol = (slot == 0) ? cA : ((slot == 1) ? cB : cC);
        col += bCol * falloff * al * pulse * (0.82 + bass * 0.52) * g;
    }

    // 3. 48 drifting twinkling diamond flare stars + ambient pinpoint motes
    for (int i = 0; i < 48; i++) {
        float fi = float(i) + 100.0;
        float sx = swHash(fi * 13.31 + 1.7);
        float sy = swHash(fi * 23.77 + 2.9);
        float vx = (swHash(fi * 7.19 + 4.1) - 0.5) * 0.008;
        float vy = (swHash(fi * 9.83 + 5.3) - 0.5) * 0.006;
        float ph = swHash(fi * 37.13 + 6.7) * 6.28318;
        float spd = 1.2 + swHash(fi * 41.29 + 7.1) * 2.4;
        bool isCross = swHash(fi * 61.73 + 8.3) < 0.34;

        float2 sPos = fract(float2(sx + vx * t, sy + vy * t));
        float2 sp = float2((sPos.x - 0.5) * aspect, sPos.y - 0.5) - mOff * 0.65;
        float2 delta = p - sp;
        float tw = 0.26 + 0.74 * (0.5 + 0.5 * sin(t * spd + ph));

        if (isCross) {
            float sz = (0.011 + swHash(fi * 27.41 + 9.2) * 0.017) * (0.86 + bass * 0.16);
            float d = length(delta);
            // Soft radial twinkle halo
            float3 tint = (i % 2 == 0) ? cA : cB;
            float halo = exp(-d * d / max(1e-6, (sz * 0.55) * (sz * 0.55))) * 0.52;
            col += (float3(1.0) * halo * 0.65 + tint * halo * 0.45) * tw * g;
            // Delicate 4-point diamond flare spikes
            float ax = abs(delta.x);
            float ay = abs(delta.y);
            float spikeH = exp(-ay / max(1e-5, sz * 0.065)) * max(0.0, 1.0 - ax / sz);
            float spikeV = exp(-ax / max(1e-5, sz * 0.065)) * max(0.0, 1.0 - ay / sz);
            float flare = pow(max(spikeH, spikeV), 1.4) * 0.92;
            col += float3(1.0) * flare * tw * g;
        } else {
            float r = 0.0022 + swHash(fi * 19.67 + 9.9) * 0.0028;
            float d = length(delta) / r;
            col += float3(0.92, 0.98, 1.0) * exp(-d * d * 2.2) * 0.58 * tw * g;
        }
    }
    return col;
}

fragment float4 aura_fragment(VertexOut in [[stage_in]],
                              constant Uniforms& u [[buffer(0)]],
                              texture2d<float> waterTex [[texture(0)]]) {
    if (u.mode < 0) {
        return float4(0.0, 0.0, 0.0, 0.0);
    }
    if (u.mode == 8) {
        return float4(0.016, 0.027, 0.047, 1.0);
    }
    float3 color;
    if (u.mode == 0) color = renderNebula(in.uv, u, waterTex);
    else if (u.mode == 1) color = renderLiquid(in.uv, u);
    else if (u.mode == 2) color = renderHorizon(in.uv, u);
    else if (u.mode == 3) color = renderBlackhole(in.uv, u);
    else if (u.mode == 4) color = renderPrism(in.uv, u);
    else if (u.mode == 5) color = renderTunnel(in.uv, u);
    else if (u.mode == 6) color = renderMeshTunnelBg(in.uv, u);
    else color = renderBokeh(in.uv, u);

    color = color / (1.0 + color * 0.35);
    return float4(color, 1.0);
}
"""

/// Process-wide cache for compiled Metal shader pipelines so multi-screen and display switches
/// never recompile the 5K shader library on the main thread (eliminates 200-500ms hitch).
private final class SharedMetalPipelines {
    static var cached: SharedMetalPipelines?
    static var cachedDeviceID: ObjectIdentifier?

    let pipelineState: MTLRenderPipelineState
    let meshPipelineState: MTLRenderPipelineState?
    let smokeSimPipeline: MTLComputePipelineState?

    private init?(device: MTLDevice, pixelFormat: MTLPixelFormat) {
        do {
            let library = try device.makeLibrary(source: metalShaderSource, options: nil)
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = library.makeFunction(name: "aura_vertex")
            desc.fragmentFunction = library.makeFunction(name: "aura_fragment")
            desc.colorAttachments[0].pixelFormat = pixelFormat
            desc.colorAttachments[0].isBlendingEnabled = true
            desc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            self.pipelineState = try device.makeRenderPipelineState(descriptor: desc)

            if let mv = library.makeFunction(name: "mesh_vertex"),
               let mf = library.makeFunction(name: "mesh_fragment") {
                let mDesc = MTLRenderPipelineDescriptor()
                mDesc.vertexFunction = mv
                mDesc.fragmentFunction = mf
                mDesc.colorAttachments[0].pixelFormat = pixelFormat
                mDesc.colorAttachments[0].isBlendingEnabled = true
                mDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
                mDesc.colorAttachments[0].destinationRGBBlendFactor = .one
                mDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
                mDesc.colorAttachments[0].destinationAlphaBlendFactor = .one
                self.meshPipelineState = try device.makeRenderPipelineState(descriptor: mDesc)
            } else {
                self.meshPipelineState = nil
            }

            if let smokeFn = library.makeFunction(name: "smoke_sim_kernel") {
                self.smokeSimPipeline = try device.makeComputePipelineState(function: smokeFn)
            } else {
                self.smokeSimPipeline = nil
            }
        } catch {
            NSLog("AuraEQ Metal pipeline error: \(error)")
            return nil
        }
    }

    static func resolve(device: MTLDevice, pixelFormat: MTLPixelFormat) -> SharedMetalPipelines? {
        let devID = ObjectIdentifier(device)
        if let existing = cached, cachedDeviceID == devID {
            return existing
        }
        let created = SharedMetalPipelines(device: device, pixelFormat: pixelFormat)
        cached = created
        cachedDeviceID = devID
        return created
    }
}

final class MetalWallpaperView: MTKView, MTKViewDelegate {
    private var commandQueue: MTLCommandQueue?
    private var pipelineState: MTLRenderPipelineState?
    private var meshPipelineState: MTLRenderPipelineState?
    var hexDeskRenderer: HexDeskRenderer?
    var subwooferRenderer: SubwooferRenderer?
    private let meshVertCount = 48 * 54 * 6
    private var meshTravel: Float = 0

    // 2D Smoke Velocity & Density Advection Engine for Nebula (lazily allocated only when Nebula is active)
    private var smokeSimPipeline: MTLComputePipelineState?
    private var smokeTextures: [MTLTexture] = []
    private var smokeIdx = 0
    private let smokeW = 256
    private let smokeH = 144

    private let startTime = CACurrentMediaTime()
    private var lastDrawAt = CACurrentMediaTime()

    private var smoothMouse = SIMD2<Float>(0.5, 0.5)
    private var mouseVel = SIMD2<Float>(0, 0)
    private var mouseEnergy: Float = 0
    private var lastRawMouse = SIMD2<Float>(0.5, 0.5)
    private var hasMouseSeed = false
    private var lastMouseMoveAt: CFTimeInterval = 0

    var currentSnapshot = AudioSnapshot()

    /// One-shot request: next rendered frame is copied back and downsampled off the main thread
    /// into a lightweight shared CGImage (~4-6 MB) for inactive Space shells.
    private var frameCaptureHandler: ((CGImage) -> Void)?
    private var frameCaptureMaxWidth: Int = 1440

    func captureNextFrame(maxWidth: Int = 1440, _ handler: @escaping (CGImage) -> Void) {
        frameCaptureMaxWidth = maxWidth
        frameCaptureHandler = handler
    }

    init(frame: CGRect) {
        let dev = MTLCreateSystemDefaultDevice()
        super.init(frame: frame, device: dev)
        self.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        self.colorPixelFormat = .bgra8Unorm
        self.layer?.isOpaque = false
        // Full native Retina resolution for razor-sharp 5K/4K shaders & wireframe lines,
        // double-buffered (maximumDrawableCount = 2) + sRGB + 30fps to stay lean.
        self.autoResizeDrawable = true
        if let metalLayer = self.layer as? CAMetalLayer {
            metalLayer.maximumDrawableCount = 2
            metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        }
        self.preferredFramesPerSecond = 30
        self.enableSetNeedsDisplay = false
        self.isPaused = false
        self.delegate = self

        if let device = dev {
            self.commandQueue = device.makeCommandQueue()
            setupPipeline(device: device)
        }
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) not implemented")
    }

    private func setupPipeline(device: MTLDevice) {
        if let shared = SharedMetalPipelines.resolve(device: device, pixelFormat: colorPixelFormat) {
            self.pipelineState = shared.pipelineState
            self.meshPipelineState = shared.meshPipelineState
            self.smokeSimPipeline = shared.smokeSimPipeline
        }
        self.hexDeskRenderer = HexDeskRenderer(device: device, pixelFormat: colorPixelFormat)
        self.subwooferRenderer = SubwooferRenderer(device: device, pixelFormat: colorPixelFormat)
    }

    private func ensureSmokeTextures(device: MTLDevice) {
        guard smokeTextures.isEmpty else { return }
        let smokeDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: smokeW,
            height: smokeH,
            mipmapped: false
        )
        smokeDesc.usage = [.shaderRead, .shaderWrite]
        smokeDesc.storageMode = .shared
        let zeroSmoke = [UInt16](repeating: 0, count: smokeW * smokeH * 4)
        smokeTextures = (0..<2).compactMap { _ in
            guard let tex = device.makeTexture(descriptor: smokeDesc) else { return nil }
            zeroSmoke.withUnsafeBytes { ptr in
                if let base = ptr.baseAddress {
                    tex.replace(
                        region: MTLRegionMake2D(0, 0, smokeW, smokeH),
                        mipmapLevel: 0,
                        withBytes: base,
                        bytesPerRow: smokeW * MemoryLayout<UInt16>.stride * 4
                    )
                }
            }
            return tex
        }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        let cfg = ConfigStore.shared.config
        guard cfg.enabled,
              let queue = commandQueue,
              let pipeline = pipelineState,
              let rpd = currentRenderPassDescriptor,
              let drawable = currentDrawable,
              let cmdBuf = queue.makeCommandBuffer() else { return }

        let now = CACurrentMediaTime()
        let dt = Float(min(0.05, max(0.001, now - lastDrawAt)))
        lastDrawAt = now

        var rawPrev = lastRawMouse
        var rawCurr = lastRawMouse
        var cursorSpeed: Float = 0
        var cursorMoving: Float = 0

        // Track global cursor relative to this display's window frame (zero permissions needed)
        // Uses relative delta from resting origin (0.5, 0.5) so waking from idle NEVER jumps to cursor position!
        var isIdle = true
        if let winFrame = window?.frame, winFrame.width > 1, winFrame.height > 1 {
            let loc = NSEvent.mouseLocation
            if winFrame.contains(loc) {
                let target = SIMD2<Float>(
                    Float((loc.x - winFrame.minX) / winFrame.width),
                    Float((loc.y - winFrame.minY) / winFrame.height)
                )
                if !hasMouseSeed {
                    lastRawMouse = target
                    rawPrev = target
                    rawCurr = target
                    hasMouseSeed = true
                } else {
                    rawPrev = lastRawMouse
                    rawCurr = target
                    let delta = rawCurr - rawPrev
                    let moveDist = hypot(delta.x, delta.y)
                    if moveDist > 0.0008 {
                        cursorMoving = 1.0
                        cursorSpeed = min(2.0, moveDist / max(0.008, dt))
                        lastRawMouse = target
                        lastMouseMoveAt = now
                        isIdle = false

                        // Integrate relative motion directly from current (origin) position — zero jump
                        smoothMouse = SIMD2<Float>(
                            max(0.12, min(0.88, smoothMouse.x + delta.x * 0.85)),
                            max(0.12, min(0.88, smoothMouse.y + delta.y * 0.85))
                        )
                        let instantVel = delta / max(0.008, dt)
                        let clampedVel = SIMD2<Float>(
                            max(-1.6, min(1.6, instantVel.x)),
                            max(-1.6, min(1.6, instantVel.y))
                        )
                        mouseVel += (clampedVel - mouseVel) * min(1.0, dt * 10.0)
                        let targetEnergy = min(1.0, hypot(clampedVel.x, clampedVel.y) * 1.15)
                        mouseEnergy += (targetEnergy - mouseEnergy) * min(1.0, dt * 10.0)
                    }
                }
            } else {
                hasMouseSeed = false
            }
        }

        if isIdle {
            // Gently hold briefly then ease back to resting origin (0.5, 0.5)
            if now - lastMouseMoveAt > 0.45 {
                let center = SIMD2<Float>(0.5, 0.5)
                smoothMouse += (center - smoothMouse) * min(1.0, dt * 2.4)
            }
            mouseVel *= max(0, 1.0 - dt * 5.0)
            mouseEnergy = max(0, mouseEnergy - dt * 1.3)
        }

        // Step 1: Run 2D Smoke Velocity & Density Advection compute kernel only when Nebula is active
        if cfg.wallpaperPreset.shaderIndex == 0, let dev = device {
            ensureSmokeTextures(device: dev)
            if let simPipe = smokeSimPipeline,
               smokeTextures.count == 2,
               let compEnc = cmdBuf.makeComputeCommandEncoder() {
                let srcTex = smokeTextures[smokeIdx]
                let dstTex = smokeTextures[(smokeIdx + 1) % 2]

                var simU = WaterSimUniforms(
                    prevMouse: rawPrev,
                    currMouse: rawCurr,
                    aspect: Float(drawableSize.width / max(1.0, drawableSize.height)),
                    speed: cursorSpeed,
                    moving: cursorMoving,
                    damping: 0.978
                )

                compEnc.setComputePipelineState(simPipe)
                compEnc.setTexture(srcTex, index: 0)
                compEnc.setTexture(dstTex, index: 1)
                compEnc.setBytes(&simU, length: MemoryLayout<WaterSimUniforms>.stride, index: 0)
                let tg = MTLSize(width: 16, height: 16, depth: 1)
                let grid = MTLSize(width: (smokeW + 15) / 16, height: (smokeH + 15) / 16, depth: 1)
                compEnc.dispatchThreadgroups(grid, threadsPerThreadgroup: tg)
                compEnc.endEncoding()

                smokeIdx = (smokeIdx + 1) % 2
            }
        } else if !smokeTextures.isEmpty {
            // Release smoke compute textures when switching away from Nebula
            smokeTextures.removeAll()
        }

        // Dynamic opacity: let macOS bypass WindowServer alpha compositing for opaque wallpapers
        let wantOpaque = ((cfg.style == .subwoofer || cfg.wallpaperPreset != .transparent) && cfg.opacity >= 0.999)
        if let metalLayer = self.layer as? CAMetalLayer, metalLayer.isOpaque != wantOpaque {
            metalLayer.isOpaque = wantOpaque
        }
        let hexTime = Float(now - startTime)
        let useHexClear = (cfg.style != .subwoofer && cfg.wallpaperPreset == .hexDesk && wantOpaque && hexDeskRenderer != nil)
        if useHexClear, let hexDeskRenderer {
            rpd.colorAttachments[0].loadAction = .clear
            rpd.colorAttachments[0].clearColor = hexDeskRenderer.bgClearColor(time: hexTime, cfg: cfg)
        }

        // Step 2: Render full-resolution 5K Metal wallpaper
        guard let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: rpd) else { return }

        let themeId: Float
        switch cfg.colorTheme {
        case .cyber: themeId = 1
        case .sunset: themeId = 2
        case .emerald: themeId = 3
        case .ice: themeId = 4
        case .auto: themeId = 0
        }

        var uniforms = ShaderUniforms(
            resolution: SIMD2<Float>(Float(drawableSize.width), Float(drawableSize.height)),
            mouse: smoothMouse,
            mouseVel: mouseVel,
            time: Float(now - startTime),
            mouseEnergy: mouseEnergy,
            bass: currentSnapshot.bass,
            mid: currentSnapshot.mid,
            treble: currentSnapshot.treble,
            beat: currentSnapshot.beat,
            glow: Float(cfg.bassGlow),
            mode: cfg.wallpaperPreset.shaderIndex,
            pad: SIMD2<Float>(themeId, 0)
        )

        if cfg.style == .subwoofer, let subwooferRenderer {
            let scale = Float(window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
            subwooferRenderer.encode(
                into: encoder,
                drawableSize: uniforms.resolution,
                backingScale: scale,
                dt: dt,
                snapshot: currentSnapshot,
                cfg: cfg
            )
        } else if cfg.wallpaperPreset == .hexDesk, let hexDeskRenderer {
            let scale = Float(window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
            hexDeskRenderer.encode(
                into: encoder,
                drawableSize: uniforms.resolution,
                backingScale: scale,
                time: uniforms.time,
                dt: dt,
                snapshot: currentSnapshot,
                cfg: cfg,
                skipBgClear: useHexClear
            )
        } else {
            encoder.setRenderPipelineState(pipeline)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<ShaderUniforms>.stride, index: 0)
            if smokeTextures.count == 2 {
                encoder.setFragmentTexture(smokeTextures[smokeIdx], index: 0)
            }
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        }

        // Step 3: 100% GPU-computed 3D Displaced Triangulated Wireframe Tunnel (0 CPU trig, 0 vertex buffer!)
        var meshU = MeshTunnelUniforms(
            aspect: Float(drawableSize.width / max(1.0, drawableSize.height)),
            time: Float(now - startTime),
            travel: meshTravel,
            bass: currentSnapshot.bass,
            beat: currentSnapshot.beat * Float(cfg.bassGlow),
            activeFade: currentSnapshot.activeFade,
            steerX: (smoothMouse.x - 0.5) * 0.35,
            steerY: (smoothMouse.y - 0.5) * 0.35
        )
        let bands64 = currentSnapshot.bands
        if cfg.wallpaperPreset == .meshTunnel, let meshPipe = meshPipelineState {
            let speed: Float = 1.85 + currentSnapshot.bass * 1.6 + meshU.beat * 0.95
            meshTravel += dt * speed
            meshU.travel = meshTravel
            encoder.setRenderPipelineState(meshPipe)
            encoder.setVertexBytes(&meshU, length: MemoryLayout<MeshTunnelUniforms>.stride, index: 0)
            bands64.withUnsafeBytes { ptr in
                if let base = ptr.baseAddress {
                    encoder.setVertexBytes(base, length: 64 * MemoryLayout<Float>.stride, index: 1)
                }
            }
            encoder.drawPrimitives(type: .line, vertexStart: 0, vertexCount: meshVertCount)
        }

        encoder.endEncoding()

        // Optional low-res offscreen snapshot pass (keeps swapchain framebufferOnly = true, saving ~60-80 MB RAM)
        if let handler = frameCaptureHandler, let dev = device {
            frameCaptureHandler = nil
            let fullW = max(1, Int(drawableSize.width))
            let fullH = max(1, Int(drawableSize.height))
            let capW = min(frameCaptureMaxWidth, fullW)
            let capH = max(1, Int(Double(fullH) * Double(capW) / Double(fullW)))

            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: colorPixelFormat, width: capW, height: capH, mipmapped: false
            )
            desc.storageMode = .shared
            desc.usage = [.renderTarget, .shaderRead]

            if let capTex = dev.makeTexture(descriptor: desc) {
                let capRPD = MTLRenderPassDescriptor()
                capRPD.colorAttachments[0].texture = capTex
                capRPD.colorAttachments[0].loadAction = .clear
                capRPD.colorAttachments[0].clearColor = useHexClear
                    ? (hexDeskRenderer?.bgClearColor(time: hexTime, cfg: cfg) ?? MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0))
                    : MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
                capRPD.colorAttachments[0].storeAction = .store

                if let capEnc = cmdBuf.makeRenderCommandEncoder(descriptor: capRPD) {
                    var capUniforms = uniforms
                    capUniforms.resolution = SIMD2<Float>(Float(capW), Float(capH))
                    if cfg.style == .subwoofer, let subwooferRenderer {
                        let scale = Float(window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
                        subwooferRenderer.encode(
                            into: capEnc,
                            drawableSize: capUniforms.resolution,
                            backingScale: scale * Float(capW) / Float(max(1, fullW)),
                            dt: 0,
                            snapshot: currentSnapshot,
                            cfg: cfg
                        )
                    } else if cfg.wallpaperPreset == .hexDesk, let hexDeskRenderer {
                        let scale = Float(window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
                        hexDeskRenderer.encode(
                            into: capEnc,
                            drawableSize: capUniforms.resolution,
                            backingScale: scale * Float(capW) / Float(max(1, fullW)),
                            time: capUniforms.time,
                            dt: 0,
                            snapshot: currentSnapshot,
                            cfg: cfg,
                            skipBgClear: useHexClear
                        )
                    } else {
                        capEnc.setRenderPipelineState(pipeline)
                        capEnc.setFragmentBytes(&capUniforms, length: MemoryLayout<ShaderUniforms>.stride, index: 0)
                        if smokeTextures.count == 2 {
                            capEnc.setFragmentTexture(smokeTextures[smokeIdx], index: 0)
                        }
                        capEnc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
                    }

                    if cfg.wallpaperPreset == .meshTunnel, let meshPipe = meshPipelineState {
                        capEnc.setRenderPipelineState(meshPipe)
                        capEnc.setVertexBytes(&meshU, length: MemoryLayout<MeshTunnelUniforms>.stride, index: 0)
                        bands64.withUnsafeBytes { ptr in
                            if let base = ptr.baseAddress {
                                capEnc.setVertexBytes(base, length: 64 * MemoryLayout<Float>.stride, index: 1)
                            }
                        }
                        capEnc.drawPrimitives(type: .line, vertexStart: 0, vertexCount: meshVertCount)
                    }
                    capEnc.endEncoding()

                    cmdBuf.addCompletedHandler { _ in
                        DispatchQueue.global(qos: .utility).async {
                            let bpr = capW * 4
                            var bytes = [UInt8](repeating: 0, count: bpr * capH)
                            capTex.getBytes(&bytes, bytesPerRow: bpr, from: MTLRegionMake2D(0, 0, capW, capH), mipmapLevel: 0)
                            let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
                            let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
                            guard let provider = CGDataProvider(data: Data(bytes) as CFData),
                                  let img = CGImage(
                                    width: capW, height: capH, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bpr,
                                    space: srgb, bitmapInfo: info,
                                    provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
                                  ) else { return }
                            handler(img)
                        }
                    }
                }
            }
        }

        cmdBuf.present(drawable)
        cmdBuf.commit()
    }
}
