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

static float3 renderNebula(float2 uv, constant Uniforms& u, constant float4* trail) {
    float aspect = u.resolution.x / max(1.0, u.resolution.y);
    float2 p = (uv - 0.5) * float2(aspect, 1.0);

    // Hydrodynamic "blade slicing through water" wake along the cursor ribbon trail
    float2 wakeDisp = float2(0.0);
    float cutCore = 0.0;
    float crestGlow = 0.0;
    float wakeTurb = 0.0;

    for (int i = 0; i < 15; i++) {
        float4 a = trail[i];
        float4 b = trail[i + 1];
        float segEnergy = max(a.z, b.z);
        if (segEnergy < 0.005) continue;

        float2 ap = (a.xy - 0.5) * float2(aspect, 1.0);
        float2 bp = (b.xy - 0.5) * float2(aspect, 1.0);
        float2 ba = bp - ap;
        float segLen = length(ba);
        if (segLen < 0.0004) continue;

        float2 pa = p - ap;
        float h = clamp(dot(pa, ba) / (segLen * segLen), 0.0, 1.0);
        float2 closest = ap + ba * h;
        float2 diff = p - closest;
        float d = length(diff);

        // Energy & age along this point of the ribbon (tip = crisp, tail = spreading wake)
        float e = mix(a.z, b.z, h);
        float age = 1.0 - e;
        float2 dir = ba / segLen;
        float2 perp = float2(-dir.y, dir.x);
        float signedSide = dot(diff, perp);
        float sideSign = signedSide >= 0.0 ? 1.0 : -1.0;

        // Wake spreads wider like water ripples as it ages
        float wakeWidth = 0.016 + age * 0.055;
        float falloff = exp(-(d * d) / max(0.00015, wakeWidth * wakeWidth));

        // Part the cosmic fluid outward perpendicular to the blade + subtle drag along the cut
        float partProfile = (d / max(0.004, wakeWidth)) * exp(-d / wakeWidth);
        wakeDisp += perp * sideSign * partProfile * e * 0.14 - dir * falloff * e * 0.035;
        wakeTurb = max(wakeTurb, falloff * e);

        // Razor-sharp silver-cyan filament at the fresh cut center
        float bladeLine = exp(-d * (145.0 - age * 75.0)) * e * e;
        cutCore = max(cutCore, bladeLine);

        // Twin spreading water-crest ripples flanking the cut (V-wake ridges)
        float ridgeDist = 0.008 + age * 0.048;
        float ridge = exp(-abs(d - ridgeDist) * (72.0 - age * 30.0)) * e * (1.0 - age * 0.45);
        crestGlow = max(crestGlow, ridge);
    }

    float2 wp = p - wakeDisp;
    float t = u.time * 0.14;
    float r = length(p);

    float2 q = float2(
        fbm(wp * 1.6 + float2(t, -t * 0.6)),
        fbm(wp * 1.6 + float2(-t * 0.7, t * 0.9) + 4.2)
    );
    float f = fbm(wp * 2.1 + q * (1.8 + u.bass * 0.65 * u.glow + wakeTurb * 0.55) + float2(t * 0.3));

    float3 cDeep = float3(0.015, 0.025, 0.065);
    float3 cCyan = float3(0.08, 0.68, 0.86);
    float3 cViolet = float3(0.48, 0.18, 0.88);
    float3 cMagenta = float3(0.92, 0.25, 0.58);

    float3 col = mix(cDeep, cViolet, smoothstep(0.18, 0.72, f));
    col = mix(col, cCyan, smoothstep(0.35, 0.85, q.x) * 0.75);
    col = mix(col, cMagenta, smoothstep(0.45, 0.92, q.y) * (0.35 + u.mid * 0.45));

    // Luminous water-slice edge + twin refracted wake crests
    float3 sliceCol = mix(float3(0.72, 0.96, 1.0), float3(1.0, 0.98, 1.0), cutCore);
    col += sliceCol * cutCore * 0.85;
    col += mix(cCyan, cMagenta, q.y) * crestGlow * (0.55 + f * 0.65);

    float core = exp(-r * (2.6 - u.bass * 0.8 * u.glow));
    col += (cCyan * 0.45 + cViolet * 0.55) * core * (0.28 + (u.bass * 0.65 + u.beat * 0.55) * u.glow);

    // Stars gently part along the wake and shimmer at the crests
    float2 starUv = uv - wakeDisp * float2(1.0 / aspect, 1.0) * 0.18;
    float2 starGrid = floor(starUv * float2(220.0, 140.0));
    float starRnd = hash21(starGrid);
    if (starRnd > 0.991) {
        float2 cellUv = fract(starUv * float2(220.0, 140.0)) - 0.5;
        float d = length(cellUv);
        float twinkle = 0.55 + 0.45 * sin(u.time * (2.0 + starRnd * 5.0) + starRnd * 40.0);
        float nearBoost = 1.0 + (crestGlow + cutCore) * 1.6;
        col += float3(0.85, 0.94, 1.0) * smoothstep(0.24, 0.0, d) * twinkle * (0.7 + u.treble * 0.6) * nearBoost;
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

        // Cursor smoothly parts and ripples the silk ribbons
        float mPush = exp(-md * md * 9.0) * (p.y - mp.y) * (0.45 + u.mouseEnergy * 0.9);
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
    col += float3(0.28, 0.78, 0.98) * exp(-md * 5.2) * (0.08 + u.mouseEnergy * 0.28);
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
    // Subtle gravitational lensing shift toward cursor
    float2 lp = p - (p - mp) * exp(-md * md * 9.0) * (0.06 + u.mouseEnergy * 0.12);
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
    col += mix(gold, blueRim, 0.5) * exp(-md * 5.5) * (0.08 + u.mouseEnergy * 0.32);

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

    float2 wp = p + (p - mp) * exp(-md * md * 7.0) * (0.12 + u.mouseEnergy * 0.24);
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
    float3 prismCol = 0.5 + 0.5 * cos(float3(0.0, 2.0, 4.0) + v * 3.2 + t * 0.6 + wp.x * 1.4 + u.treble * 1.2 + exp(-md * 4.0) * 1.5);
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

fragment float4 aura_fragment(VertexOut in [[stage_in]],
                              constant Uniforms& u [[buffer(0)]],
                              constant float4* trail [[buffer(1)]]) {
    if (u.mode < 0) {
        return float4(0.0, 0.0, 0.0, 0.0);
    }
    float3 color;
    if (u.mode == 0) color = renderNebula(in.uv, u, trail);
    else if (u.mode == 1) color = renderLiquid(in.uv, u);
    else if (u.mode == 2) color = renderHorizon(in.uv, u);
    else if (u.mode == 3) color = renderBlackhole(in.uv, u);
    else if (u.mode == 4) color = renderPrism(in.uv, u);
    else color = renderTunnel(in.uv, u);

    color = color / (1.0 + color * 0.35);
    return float4(color, 1.0);
}
"""

final class MetalWallpaperView: MTKView, MTKViewDelegate {
    private var commandQueue: MTLCommandQueue?
    private var pipelineState: MTLRenderPipelineState?
    private let startTime = CACurrentMediaTime()
    private var lastDrawAt = CACurrentMediaTime()

    private var smoothMouse = SIMD2<Float>(0.5, 0.5)
    private var mouseVel = SIMD2<Float>(0, 0)
    private var mouseEnergy: Float = 0
    // 16-point ribbon trail for hydrodynamic water-slice wake (xy = uv, z = energy, w = speed)
    private var mouseTrail = [SIMD4<Float>](repeating: SIMD4<Float>(0.5, 0.5, 0, 0), count: 16)
    private var lastTrailPos = SIMD2<Float>(0.5, 0.5)
    private var hasTrailSeed = false

    var currentSnapshot = AudioSnapshot()

    init(frame: CGRect) {
        let dev = MTLCreateSystemDefaultDevice()
        super.init(frame: frame, device: dev)
        self.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        self.colorPixelFormat = .bgra8Unorm
        self.layer?.isOpaque = false
        self.preferredFramesPerSecond = 60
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
        do {
            let library = try device.makeLibrary(source: metalShaderSource, options: nil)
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = library.makeFunction(name: "aura_vertex")
            desc.fragmentFunction = library.makeFunction(name: "aura_fragment")
            desc.colorAttachments[0].pixelFormat = colorPixelFormat
            desc.colorAttachments[0].isBlendingEnabled = true
            desc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            self.pipelineState = try device.makeRenderPipelineState(descriptor: desc)
        } catch {
            NSLog("AuraEQ Metal pipeline error: \(error)")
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
              let cmdBuf = queue.makeCommandBuffer(),
              let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: rpd) else { return }

        let now = CACurrentMediaTime()
        let dt = Float(min(0.05, max(0.001, now - lastDrawAt)))
        lastDrawAt = now

        // Decay all trail ribbon points smoothly like water ripples healing
        for i in 0..<mouseTrail.count {
            mouseTrail[i].z = max(0, mouseTrail[i].z - dt * 1.15)
        }

        // Track global cursor relative to this display's window frame (zero permissions needed)
        if let winFrame = window?.frame, winFrame.width > 1, winFrame.height > 1 {
            let loc = NSEvent.mouseLocation
            if winFrame.contains(loc) {
                let target = SIMD2<Float>(
                    Float((loc.x - winFrame.minX) / winFrame.width),
                    Float((loc.y - winFrame.minY) / winFrame.height)
                )
                let prev = smoothMouse
                let lerpRate = min(1.0, dt * 13.0)
                smoothMouse += (target - smoothMouse) * lerpRate
                let instantVel = (smoothMouse - prev) / max(0.008, dt)
                let clampedVel = SIMD2<Float>(
                    max(-1.6, min(1.6, instantVel.x)),
                    max(-1.6, min(1.6, instantVel.y))
                )
                mouseVel += (clampedVel - mouseVel) * min(1.0, dt * 9.0)
                let speed = hypot(clampedVel.x, clampedVel.y)
                let targetEnergy = min(1.0, speed * 1.15)
                if targetEnergy > mouseEnergy {
                    mouseEnergy += (targetEnergy - mouseEnergy) * min(1.0, dt * 10.0)
                } else {
                    mouseEnergy = max(0, mouseEnergy - dt * 0.95)
                }

                // Append to ribbon trail when cursor slices across screen
                if !hasTrailSeed {
                    lastTrailPos = target
                    hasTrailSeed = true
                } else {
                    let stepDist = hypot(target.x - lastTrailPos.x, target.y - lastTrailPos.y)
                    if stepDist > 0.004 {
                        // Shift ribbon back and insert fresh blade-tip point
                        for i in stride(from: mouseTrail.count - 1, through: 1, by: -1) {
                            mouseTrail[i] = mouseTrail[i - 1]
                        }
                        let energy = min(1.0, 0.35 + speed * 0.85)
                        mouseTrail[0] = SIMD4<Float>(target.x, target.y, energy, speed)
                        lastTrailPos = target
                    }
                }
            } else {
                hasTrailSeed = false
                mouseVel *= max(0, 1.0 - dt * 5.0)
                mouseEnergy = max(0, mouseEnergy - dt * 1.4)
            }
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
            mode: cfg.wallpaperPreset.shaderIndex
        )

        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<ShaderUniforms>.stride, index: 0)
        mouseTrail.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                encoder.setFragmentBytes(base, length: MemoryLayout<SIMD4<Float>>.stride * mouseTrail.count, index: 1)
            }
        }
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        encoder.endEncoding()
        cmdBuf.present(drawable)
        cmdBuf.commit()
    }
}
