import AppKit
import Foundation
import Metal
import simd

/// 100% Native Metal 3D Hexagonal Desk Renderer:
/// - Analytical Euclidean SDF (`sdHexPointy`) with exact 1-physical-pixel box-filtered stroke
///   coverage and premultiplied Porter-Duff Source-Over compositing (zero texture atlas, zero WebKit).
/// - Double-buffered `.storageModeShared` `MTLBuffer` for instance data (strictly compliant with
///   Metal's 4 KB `setVertexBytes` limit and zero per-frame inline command buffer copies).
/// - Direct `MTLClearColor` background clear when opaque (skips full-screen Pass 0 draw call).
final class HexDeskRenderer {

    struct HexUniforms {
        var resolution: SIMD2<Float>     // logical point resolution
        var rotCos: Float
        var rotSin: Float
        var hexRadius: Float
        var seamGap: Float
        var opacity: Float
        var isLight: Float
        var glowColor: SIMD4<Float>      // sRGB 0..1
        var coreColor: SIMD4<Float>      // sRGB 0..1
        var tileTop: SIMD4<Float>        // sRGB 0..1
        var tileBottom: SIMD4<Float>     // sRGB 0..1
        var bgBase: SIMD4<Float>         // sRGB 0..1
        var lightDir: SIMD4<Float>       // xyz normalized
        var passMode: Int32              // 0 = bg, 1 = seam glow, 2 = shadow, 3 = static tiles, 4 = popped tiles
        var pad0: Int32 = 0
        var pad1: Int32 = 0
        var pad2: Int32 = 0
    }

    struct HexInstance {
        var center: SIMD2<Float>
        var baseCenter: SIMD2<Float>
        var scale: Float
        var baseRadius: Float
        var energy: Float
        var bounce: Float
        var popNorm: Float
        var slopeShade: Float
        var tone: Float
        var pad: Float = 0
    }

    private struct TileState {
        let col: Int
        let row: Int
        let cx: Float
        let cy: Float
        let tone: Float
        let phase: Float
        let bandIndex: Int
        let gateOffset: Float
        let popGain: Float
        var bounce: Float = 0
    }

    private struct DrumZone {
        let isCenter: Bool
        let binStart: Int
        let binEnd: Int
        let baseAngle: Float
        let distRatio: Float
        let radiusRatio: Float
        let strength: Float
        var level: Float = 0
        var x: Float = 0
        var y: Float = 0
        var r: Float = 260
        var r2: Float = 67600
        var lastWaveAt: Float = -10
    }

    private struct Shockwave {
        var x: Float = 0
        var y: Float = 0
        var radius: Float = 0
        var alpha: Float = 0
    }

    private struct ThemePalette {
        let isLight: Bool
        let glow: SIMD3<Float>
        let core: SIMD3<Float>
        let bg: SIMD3<Float>
        let top: SIMD3<Float>
        let bottom: SIMD3<Float>
    }

    private static let darkThemes: [String: ThemePalette] = [
        "cyan":    ThemePalette(isLight: false, glow: SIMD3(86, 214, 255) / 255,  core: SIMD3(208, 248, 255) / 255, bg: SIMD3(4, 7, 12) / 255,   top: SIMD3(22, 27, 36) / 255, bottom: SIMD3(12, 16, 23) / 255),
        "amber":   ThemePalette(isLight: false, glow: SIMD3(255, 168, 68) / 255,  core: SIMD3(255, 236, 195) / 255, bg: SIMD3(9, 7, 5) / 255,    top: SIMD3(28, 25, 22) / 255, bottom: SIMD3(16, 14, 12) / 255),
        "emerald": ThemePalette(isLight: false, glow: SIMD3(62, 240, 168) / 255,  core: SIMD3(205, 255, 234) / 255, bg: SIMD3(4, 10, 7) / 255,   top: SIMD3(20, 29, 26) / 255, bottom: SIMD3(11, 17, 15) / 255),
        "violet":  ThemePalette(isLight: false, glow: SIMD3(175, 128, 255) / 255, core: SIMD3(236, 222, 255) / 255, bg: SIMD3(7, 6, 12) / 255,   top: SIMD3(25, 23, 34) / 255, bottom: SIMD3(14, 13, 21) / 255),
    ]

    private static let lightThemes: [String: ThemePalette] = [
        "cyan":    ThemePalette(isLight: true, glow: SIMD3(14, 165, 233) / 255, core: SIMD3(235, 250, 255) / 255, bg: SIMD3(154, 168, 188) / 255, top: SIMD3(240, 244, 249) / 255, bottom: SIMD3(216, 224, 235) / 255),
        "amber":   ThemePalette(isLight: true, glow: SIMD3(245, 158, 11) / 255, core: SIMD3(255, 249, 225) / 255, bg: SIMD3(168, 162, 158) / 255, top: SIMD3(246, 243, 238) / 255, bottom: SIMD3(224, 218, 210) / 255),
        "emerald": ThemePalette(isLight: true, glow: SIMD3(16, 185, 129) / 255, core: SIMD3(232, 255, 246) / 255, bg: SIMD3(152, 171, 166) / 255, top: SIMD3(238, 245, 243) / 255, bottom: SIMD3(214, 226, 222) / 255),
        "violet":  ThemePalette(isLight: true, glow: SIMD3(139, 92, 246) / 255, core: SIMD3(245, 238, 255) / 255, bg: SIMD3(162, 158, 179) / 255, top: SIMD3(243, 241, 248) / 255, bottom: SIMD3(220, 217, 232) / 255),
    ]

    private static let cycleKeys = ["cyan", "emerald", "violet", "amber"]

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct HexUniforms {
        float2 resolution;
        float rotCos;
        float rotSin;
        float hexRadius;
        float seamGap;
        float opacity;
        float isLight;
        float4 glowColor;
        float4 coreColor;
        float4 tileTop;
        float4 tileBottom;
        float4 bgBase;
        float4 lightDir;
        int passMode;
        int pad0;
        int pad1;
        int pad2;
    };

    struct HexInstance {
        float2 center;
        float2 baseCenter;
        float scale;
        float baseRadius;
        float energy;
        float bounce;
        float popNorm;
        float slopeShade;
        float tone;
        float pad;
    };

    struct BgVertOut {
        float4 position [[position]];
    };

    struct TileVertOut {
        float4 position [[position]];
        float2 localP;
        float rTile;
        float energy;
        float bounce;
        float popNorm;
        float slopeShade;
        float tone;
    };

    inline float sdHexPointy(float2 p, float R) {
        const float r = R * 0.866025404; // inradius (apothem)
        float2 q = abs(float2(p.y, p.x));
        const float3 k = float3(-0.866025404, 0.5, 0.577350269);
        q -= 2.0 * min(dot(k.xy, q), 0.0) * k.xy;
        q -= float2(clamp(q.x, -k.z * r, k.z * r), r);
        return length(q) * sign(q.y);
    }

    inline float hexEdgeBevelDot(float2 p, float2 lightXY) {
        // 3 axes exploiting 6-fold center symmetry (opposite normals negate)
        const float2 n0 = float2( 1.0,  0.0);
        const float2 n1 = float2( 0.5,  0.866025404);
        const float2 n2 = float2(-0.5,  0.866025404);
        float d0 = dot(p, n0), a0 = abs(d0);
        float d1 = dot(p, n1), a1 = abs(d1);
        float d2 = dot(p, n2), a2 = abs(d2);
        float2 bestN = (a0 >= a1 && a0 >= a2) ? (d0 >= 0.0 ? n0 : -n0)
                     : (a1 >= a2)             ? (d1 >= 0.0 ? n1 : -n1)
                                              : (d2 >= 0.0 ? n2 : -n2);
        return dot(bestN, lightXY);
    }

    inline float boxStrokeCoverage(float d, float halfW, float px) {
        float d0 = max(-halfW, d - 0.5 * px);
        float d1 = min( halfW, d + 0.5 * px);
        return max(0.0, (d1 - d0) / px);
    }

    inline float ignNoise(float2 pix) {
        return fract(52.9829189 * fract(dot(pix, float2(0.06711056, 0.00583715)))) - 0.5;
    }

    vertex BgVertOut hex_bg_vertex(uint vid [[vertex_id]]) {
        const float2 corners[6] = {
            float2(-1, -1), float2(1, -1), float2(-1, 1),
            float2(-1, 1), float2(1, -1), float2(1, 1)
        };
        BgVertOut out;
        out.position = float4(corners[vid], 0.0, 1.0);
        return out;
    }

    fragment float4 hex_bg_fragment(constant HexUniforms& u [[buffer(0)]]) {
        return float4(u.bgBase.rgb, u.opacity);
    }

    vertex TileVertOut hex_tile_vertex(
        uint vid [[vertex_id]],
        uint iid [[instance_id]],
        constant HexUniforms& u [[buffer(0)]],
        const device HexInstance* instances [[buffer(1)]]
    ) {
        const float2 quad[6] = {
            float2(-1, -1), float2(1, -1), float2(-1, 1),
            float2(-1, 1), float2(1, -1), float2(1, 1)
        };
        HexInstance inst = instances[iid];
        float rTile = (u.passMode == 2) ? (inst.baseRadius * 0.96) : (inst.baseRadius * inst.scale);
        float extent = (u.passMode == 1) ? (rTile + u.seamGap + 9.0 + inst.bounce * 10.0)
                     : (u.passMode == 2) ? (rTile + 8.0)
                     : (u.passMode == 3) ? (rTile + 2.5)
                     : (rTile + 3.0);

        float2 q = quad[vid];
        float2 localP = q * extent;
        float2 shadowShift = -u.lightDir.xy * (inst.popNorm * 3.0);
        float2 c = (u.passMode == 2) ? (mix(inst.baseCenter, inst.center, 0.45) + shadowShift) : inst.center;
        float2 gridP = c + localP;

        float2 screenP = float2(
            gridP.x * u.rotCos - gridP.y * u.rotSin,
            gridP.x * u.rotSin + gridP.y * u.rotCos
        );
        float2 ndc = float2(
            screenP.x / (u.resolution.x * 0.5),
            -(screenP.y / (u.resolution.y * 0.5))
        );

        TileVertOut out;
        out.position = float4(ndc, 0.0, 1.0);
        out.localP = localP;
        out.rTile = rTile;
        out.energy = inst.energy;
        out.bounce = inst.bounce;
        out.popNorm = inst.popNorm;
        out.slopeShade = inst.slopeShade;
        out.tone = inst.tone;
        return out;
    }

    fragment float4 hex_tile_fragment(
        TileVertOut in [[stage_in]],
        constant HexUniforms& u [[buffer(0)]]
    ) {
        float d = sdHexPointy(in.localP, in.rTile);
        float px = max(0.35, fwidth(d));

        // Pass 1: Airy, velvety additive seam halo behind tiles (soft glow, no hard fattened core line)
        if (u.passMode == 1) {
            if (in.energy <= 0.05) discard_fragment();
            float seamOffset = u.seamGap * 0.36;
            float dSeam = abs(d - seamOffset);
            float haloReach = 5.2 + in.popNorm * 2.6 + in.bounce * 3.2;
            float outerHalo = exp(-dSeam / haloReach) * min(0.72, in.energy * 0.44);
            float innerBloom = exp(-dSeam / 2.6) * min(0.32, in.energy * 0.22);
            float3 col = u.glowColor.rgb * outerHalo + u.coreColor.rgb * innerBloom;
            float alpha = clamp(outerHalo + innerBloom, 0.0, 1.0) * u.opacity;
            return float4(col * alpha, alpha);
        }

        // Pass 2: Soft drop shadow under popped tile (premultiplied)
        if (u.passMode == 2) {
            float softW = max(2.2, px * 4.5);
            float aa = smoothstep(softW, -softW, d);
            if (aa <= 0.001) discard_fragment();
            float a = (u.isLight > 0.5 ? (0.07 + in.popNorm * 0.11) : (0.20 + in.popNorm * 0.20)) * aa * u.opacity;
            float3 sc = (u.isLight > 0.5) ? float3(30.0, 41.0, 59.0) / 255.0 : float3(0.0);
            return float4(sc * a, a);
        }

        // Pass 3 (static) & Pass 4 (popped/highlighted): 100% analytical SDF fill + bevel + constant hairline stroke
        bool isPopped = (u.passMode == 4);
        float hi = isPopped ? in.bounce : 0.0;
        const float lineWidth = 0.95;
        const float halfW = lineWidth * 0.5;
        float fillCov = clamp(0.5 - d / px, 0.0, 1.0);
        float strokeCov = boxStrokeCoverage(d, halfW, px);
        if (fillCov <= 0.001 && strokeCov <= 0.001) discard_fragment();

        // Analytical radial gradient matching Canvas 2D drawTile
        float2 lightXY = u.lightDir.xy;
        float2 gradCenter = lightXY * (in.rTile * 0.35);
        float g = clamp((length(in.localP - gradCenter) - in.rTile * 0.05) / (in.rTile * 1.25), 0.0, 1.0);

        float sheenBoost = (u.isLight > 0.5 ? 6.0 : 5.0) / 255.0;
        float toneLift = in.tone / 255.0;
        float3 topBase = u.tileTop.rgb + toneLift + sheenBoost;
        float3 botBase = u.tileBottom.rgb + toneLift * 0.72;

        if (isPopped) {
            float popLift = pow(clamp(in.popNorm, 0.0, 1.25), 1.4) * 14.0;
            float lift = (in.slopeShade + popLift) / 255.0;
            float tint = hi * (u.isLight > 0.5 ? 0.50 : 0.68) + max(0.0, in.slopeShade) * 0.004;
            float3 hiTopTarget = (u.isLight > 0.5) ? u.glowColor.rgb : u.coreColor.rgb;
            topBase = clamp(topBase + lift + (hiTopTarget - u.tileTop.rgb) * tint, 0.0, 1.0);
            botBase = clamp(botBase + lift * 0.72 + (u.glowColor.rgb - u.tileBottom.rgb) * tint * 0.85, 0.0, 1.0);
        } else {
            topBase = clamp(topBase, 0.0, 1.0);
            botBase = clamp(botBase, 0.0, 1.0);
        }

        float dither = ignNoise(in.position.xy) / 255.0;
        float3 fillCol = clamp(mix(topBase, botBase, g) + dither, 0.0, 1.0);

        // Porter-Duff Source-Over in premultiplied alpha: Fill base
        float3 outPremul = fillCol * fillCov;
        float outA = fillCov;

        // Subtle CNC directional bevel on resting tiles; fades cleanly away on high-bounce tiles
        // so all 6 edges of a highlighted hexagon share 100% uniform brightness.
        float bevelFade = 1.0 - smoothstep(0.08, 0.55, hi);
        float bevelCov = boxStrokeCoverage(d + 0.35, 0.45, px);
        if (bevelCov > 0.001 && bevelFade > 0.01) {
            float bDot = hexEdgeBevelDot(in.localP, lightXY);
            float bAlpha = 0.0;
            float3 bCol = float3(0.0);
            if (bDot > 0.08) {
                bCol = float3(1.0);
                bAlpha = (u.isLight > 0.5 ? 0.48 : 0.075) * bevelFade;
            } else if (bDot < -0.10) {
                bCol = (u.isLight > 0.5) ? float3(15.0, 23.0, 42.0) / 255.0 : float3(0.0);
                bAlpha = (u.isLight > 0.5 ? 0.12 : 0.36) * bevelFade;
            }
            if (bAlpha > 0.001) {
                float ba = bevelCov * bAlpha;
                outPremul = bCol * ba + outPremul * (1.0 - ba);
                outA = ba + outA * (1.0 - ba);
            }
        }

        // Uniform continuous glowing seam stroke centered exactly on d = 0 (always on top of bevel)
        float edgeGlowAlpha = isPopped
            ? min(0.95, 0.03 + in.energy * 0.30 + hi * 0.82)
            : min(0.95, 0.02 + in.energy * 0.30);
        if (edgeGlowAlpha > 0.005) {
            float3 strokeCol = (isPopped && hi > 0.15) ? u.coreColor.rgb : u.glowColor.rgb;
            float sa = strokeCov * edgeGlowAlpha;
            outPremul = strokeCol * sa + outPremul * (1.0 - sa);
            outA = sa + outA * (1.0 - sa);
        }

        return float4(outPremul * u.opacity, outA * u.opacity);
    }
    """

    private let device: MTLDevice
    private var bgPipeline: MTLRenderPipelineState?
    private var glowPipeline: MTLRenderPipelineState?
    private var solidPipeline: MTLRenderPipelineState?

    private var instanceBuffers: [MTLBuffer] = []
    private var instanceBufferCapacity: Int = 0
    private var bufferRingIdx: Int = 0

    private var tiles: [TileState] = []
    private var gridWidth: Float = 0
    private var gridHeight: Float = 0

    private var zones: [DrumZone] = [
        DrumZone(isCenter: true,  binStart: 0,  binEnd: 4,  baseAngle: 0,                  distRatio: 0.00, radiusRatio: 0.44, strength: 1.00),
        DrumZone(isCenter: false, binStart: 4,  binEnd: 8,  baseAngle: 0,                  distRatio: 0.52, radiusRatio: 0.32, strength: 0.85),
        DrumZone(isCenter: false, binStart: 8,  binEnd: 13, baseAngle: .pi / 3,            distRatio: 0.56, radiusRatio: 0.30, strength: 0.80),
        DrumZone(isCenter: false, binStart: 13, binEnd: 19, baseAngle: 2 * .pi / 3,        distRatio: 0.50, radiusRatio: 0.30, strength: 0.78),
        DrumZone(isCenter: false, binStart: 19, binEnd: 26, baseAngle: .pi,                distRatio: 0.54, radiusRatio: 0.32, strength: 0.78),
        DrumZone(isCenter: false, binStart: 26, binEnd: 34, baseAngle: 4 * .pi / 3,        distRatio: 0.55, radiusRatio: 0.29, strength: 0.75),
        DrumZone(isCenter: false, binStart: 34, binEnd: 44, baseAngle: 5 * .pi / 3,        distRatio: 0.50, radiusRatio: 0.28, strength: 0.72),
    ]

    private var bands24 = [Float](repeating: 0, count: 24)
    private var shockwaves = [Shockwave](repeating: Shockwave(), count: 4)
    private var nextShockIdx = 0
    private var idleMix: Float = 1.0
    private var glowBreath: Float = 0.0
    private var bassEnv: Float = 0.0

    private var pointerScreen = SIMD2<Float>(0, 0)
    private var pointerActive = false
    private var pointerFade: Float = 0
    private var lastPointerMoveAt: CFTimeInterval = -10

    private var glowInstances: [HexInstance] = []
    private var atlasInstances: [HexInstance] = []
    private var poppedInstances: [HexInstance] = []
    private var shadowInstances: [HexInstance] = []

    init?(device: MTLDevice, pixelFormat: MTLPixelFormat) {
        self.device = device
        do {
            let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
            guard let bgV = library.makeFunction(name: "hex_bg_vertex"),
                  let bgF = library.makeFunction(name: "hex_bg_fragment"),
                  let tV = library.makeFunction(name: "hex_tile_vertex"),
                  let tF = library.makeFunction(name: "hex_tile_fragment") else {
                return nil
            }

            let bgDesc = MTLRenderPipelineDescriptor()
            bgDesc.vertexFunction = bgV
            bgDesc.fragmentFunction = bgF
            bgDesc.colorAttachments[0].pixelFormat = pixelFormat
            bgDesc.colorAttachments[0].isBlendingEnabled = true
            bgDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            bgDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            self.bgPipeline = try device.makeRenderPipelineState(descriptor: bgDesc)

            let glowDesc = MTLRenderPipelineDescriptor()
            glowDesc.vertexFunction = tV
            glowDesc.fragmentFunction = tF
            glowDesc.colorAttachments[0].pixelFormat = pixelFormat
            glowDesc.colorAttachments[0].isBlendingEnabled = true
            glowDesc.colorAttachments[0].sourceRGBBlendFactor = .one
            glowDesc.colorAttachments[0].destinationRGBBlendFactor = .one
            glowDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
            glowDesc.colorAttachments[0].destinationAlphaBlendFactor = .one
            self.glowPipeline = try device.makeRenderPipelineState(descriptor: glowDesc)

            let solidDesc = MTLRenderPipelineDescriptor()
            solidDesc.vertexFunction = tV
            solidDesc.fragmentFunction = tF
            solidDesc.colorAttachments[0].pixelFormat = pixelFormat
            solidDesc.colorAttachments[0].isBlendingEnabled = true
            solidDesc.colorAttachments[0].sourceRGBBlendFactor = .one
            solidDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            solidDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
            solidDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            self.solidPipeline = try device.makeRenderPipelineState(descriptor: solidDesc)
        } catch {
            NSLog("AuraEQ HexDesk Metal pipeline error: \(error)")
            return nil
        }
    }

    func bgClearColor(time: Float, cfg: AuraConfig) -> MTLClearColor {
        let pal = activeTheme(time: time, cfg: cfg)
        return MTLClearColor(red: Double(pal.bg.x), green: Double(pal.bg.y), blue: Double(pal.bg.z), alpha: 1.0)
    }

    private func ensureInstanceBuffer(bytesNeeded: Int) -> MTLBuffer? {
        if instanceBuffers.count < 2 || instanceBufferCapacity < bytesNeeded {
            let cap = max(bytesNeeded, 64 * 1024)
            guard let b0 = device.makeBuffer(length: cap, options: .storageModeShared),
                  let b1 = device.makeBuffer(length: cap, options: .storageModeShared) else {
                return nil
            }
            instanceBuffers = [b0, b1]
            instanceBufferCapacity = cap
        }
        let buf = instanceBuffers[bufferRingIdx]
        bufferRingIdx = (bufferRingIdx + 1) % instanceBuffers.count
        return buf
    }

    func updatePointer(_ point: NSPoint?, viewHeight: CGFloat) {
        if let point {
            pointerScreen = SIMD2<Float>(Float(point.x), Float(viewHeight - point.y))
            pointerActive = true
            lastPointerMoveAt = CACurrentMediaTime()
        } else {
            pointerActive = false
        }
    }

    private func hash2D(_ q: Float, _ r: Float) -> Float {
        let n = sin(q * 127.1 + r * 311.7) * 43758.5453123
        return n - floor(n)
    }

    private func followExp(_ cur: Float, _ target: Float, _ tauUp: Float, _ tauDown: Float, _ dt: Float) -> Float {
        let k = 1.0 - exp(-dt / (target > cur ? tauUp : tauDown))
        return cur + (target - cur) * k
    }

    private func rebuildGrid(width: Float, height: Float) {
        gridWidth = width
        gridHeight = height
        let r: Float = 54.0
        let horiz: Float = 1.7320508 * r
        let vert: Float = 1.5 * r
        let halfSpan = hypot(width, height) * 0.5 + r * 2.5

        let minCol = Int(floor(-halfSpan / horiz)) - 1
        let maxCol = Int(ceil(halfSpan / horiz)) + 1
        let minRow = Int(floor(-halfSpan / vert)) - 1
        let maxRow = Int(ceil(halfSpan / vert)) + 1

        var list = [TileState]()
        list.reserveCapacity((maxRow - minRow + 1) * (maxCol - minCol + 1))
        for row in minRow...maxRow {
            let cy = Float(row) * vert
            let offsetX: Float = (row & 1) != 0 ? horiz * 0.5 : 0
            for col in minCol...maxCol {
                let cx = Float(col) * horiz + offsetX
                if cx * cx + cy * cy > (halfSpan + r) * (halfSpan + r) { continue }
                let rnd = hash2D(Float(col), Float(row))
                let rnd2 = hash2D(Float(col) + 19, Float(row) - 7)
                let rnd3 = hash2D(Float(col) - 31, Float(row) + 13)
                list.append(TileState(
                    col: col, row: row, cx: cx, cy: cy,
                    tone: (rnd - 0.5) * 6.0,
                    phase: rnd2 * Float.pi * 2.0,
                    bandIndex: Int(floor(rnd3 * 24.0)) % 24,
                    gateOffset: (rnd - 0.5) * 0.30,
                    popGain: 0.55 + rnd2 * 0.70
                ))
            }
        }
        tiles = list
    }

    private func activeTheme(time: Float, cfg: AuraConfig) -> ThemePalette {
        let bank = cfg.hexLightMode ? Self.lightThemes : Self.darkThemes
        let key: String
        switch cfg.colorTheme {
        case .auto: key = "auto"
        case .cyber: key = "violet"
        case .sunset: key = "amber"
        case .emerald: key = "emerald"
        case .ice: key = "cyan"
        }
        if key != "auto", let pal = bank[key] { return pal }

        let span: Float = 15.0
        let idxF = fmod(time / span, Float(Self.cycleKeys.count))
        let idx0 = Int(idxF)
        let idx1 = (idx0 + 1) % Self.cycleKeys.count
        let frac = idxF - Float(idx0)
        let blend: Float = frac > 0.8 ? (frac - 0.8) / 0.2 : 0.0
        let s = blend * blend * (3.0 - 2.0 * blend)
        let t0 = bank[Self.cycleKeys[idx0]]!
        let t1 = bank[Self.cycleKeys[idx1]]!
        return ThemePalette(
            isLight: t0.isLight,
            glow: simd_mix(t0.glow, t1.glow, SIMD3(repeating: s)),
            core: simd_mix(t0.core, t1.core, SIMD3(repeating: s)),
            bg: simd_mix(t0.bg, t1.bg, SIMD3(repeating: s)),
            top: simd_mix(t0.top, t1.top, SIMD3(repeating: s)),
            bottom: simd_mix(t0.bottom, t1.bottom, SIMD3(repeating: s))
        )
    }

    private static func align256(_ n: Int) -> Int {
        (n + 255) & ~255
    }

    func encode(
        into encoder: MTLRenderCommandEncoder,
        drawableSize: SIMD2<Float>,
        backingScale: Float,
        time: Float,
        dt: Float,
        snapshot: AudioSnapshot,
        cfg: AuraConfig,
        skipBgClear: Bool = false
    ) {
        guard let bgPipeline, let glowPipeline, let solidPipeline else { return }

        let logicalW = max(1.0, drawableSize.x / max(1.0, backingScale))
        let logicalH = max(1.0, drawableSize.y / max(1.0, backingScale))
        if abs(logicalW - gridWidth) > 1.0 || abs(logicalH - gridHeight) > 1.0 {
            rebuildGrid(width: logicalW, height: logicalH)
        }

        let hexRadius: Float = 54.0
        let seamGap: Float = 1.2
        let baseTileR = max(8.0, hexRadius - seamGap * 0.55)
        let glowIntensity = Float(AuraConfig.mapOffset(cfg.adjustments(for: .hexDesk).bassGlow, min: 0.35, mid: 1.05, max: 1.45))
        let pulseContrast: Float = 1.00
        let sensitivity = Float(cfg.sensitivity)
        let drumStrength = Float(cfg.bassGlow)
        let bounceGate: Float = 0.42
        let rotRad = 15.0 * Float.pi / 180.0
        let cosR = cos(rotRad), sinR = sin(rotRad)

        let activeFade = snapshot.activeFade
        idleMix = followExp(idleMix, max(0, min(1, 1 - activeFade)), 0.18, 0.18, dt)

        let halfSpan = min(logicalW, logicalH) * 0.55
        let maxSpan = hypot(logicalW, logicalH) * 0.5

        for z in 0..<zones.count {
            if zones[z].isCenter {
                zones[z].x = sin(time * 0.55) * halfSpan * 0.12
                zones[z].y = cos(time * 0.43) * halfSpan * 0.10
            } else {
                let orbitAngle = zones[z].baseAngle + time * 0.18 + sin(time * 0.4 + Float(z)) * 0.25
                let dist = halfSpan * (zones[z].distRatio + sin(time * 0.65 + Float(z) * 1.3) * 0.12)
                zones[z].x = cos(orbitAngle) * dist
                zones[z].y = sin(orbitAngle) * dist
            }
            zones[z].r = maxSpan * zones[z].radiusRatio
            zones[z].r2 = zones[z].r * zones[z].r
        }

        if activeFade < 0.02 {
            let decay = exp(-dt / 0.10)
            for i in 0..<24 { bands24[i] *= decay }
            for z in 0..<zones.count { zones[z].level *= decay }
            glowBreath *= decay
            bassEnv *= decay
        } else {
            let targetBreath = min(1.0, (snapshot.bass * 0.65 + snapshot.mid * 0.45) * activeFade * sensitivity)
            glowBreath = followExp(glowBreath, targetBreath, 0.04, 0.15, dt)

            for z in 0..<zones.count {
                let bStart = zones[z].binStart
                let bEnd = min(snapshot.bands.count, zones[z].binEnd)
                var sum: Float = 0
                if bEnd > bStart {
                    for b in bStart..<bEnd { sum += snapshot.bands[b] }
                    sum /= Float(bEnd - bStart)
                }
                let raw = sum * sensitivity
                let boosted = pow(min(1.0, raw * (zones[z].isCenter ? 1.2 : 1.4)), 1.35) * activeFade
                zones[z].level = followExp(zones[z].level, boosted, 0.015, 0.10, dt)
                if boosted > 0.72 && (time - zones[z].lastWaveAt) > 0.34 {
                    zones[z].lastWaveAt = time
                    shockwaves[nextShockIdx] = Shockwave(x: zones[z].x, y: zones[z].y, radius: 0, alpha: boosted * 0.85)
                    nextShockIdx = (nextShockIdx + 1) % shockwaves.count
                }
            }
            bassEnv = followExp(bassEnv, zones[0].level, 0.02, 0.12, dt)

            for i in 0..<24 {
                let bA = snapshot.bands[min(63, i * 2)]
                let bB = snapshot.bands[min(63, i * 2 + 1)]
                let raw = max(bA, bB) * sensitivity
                let boosted = pow(max(0.0, raw - 0.10) / 0.90, 1.35) * activeFade
                bands24[i] = followExp(bands24[i], boosted, 0.012, 0.07, dt)
            }
        }

        for i in 0..<shockwaves.count {
            if shockwaves[i].alpha > 0.02 {
                shockwaves[i].radius += 440.0 * dt
                shockwaves[i].alpha *= exp(-dt / 0.25)
            } else {
                shockwaves[i].alpha = 0
            }
        }

        let span: Float = 15.0
        let idxF = fmod(time / span, 3.0)
        let idx0 = Int(idxF)
        let idx1 = (idx0 + 1) % 3
        let frac = idxF - Float(idx0)
        let blend = frac > 0.85 ? (frac - 0.85) / 0.15 : 0.0
        let w1 = blend * blend * (3.0 - 2.0 * blend)
        var idleW = SIMD3<Float>(0, 0, 0)
        idleW[idx0] += 1.0 - w1
        idleW[idx1] += w1

        let activeAudio = activeFade > 0.02
        var sparkleSpot: (x: Float, y: Float, env: Float)? = nil
        if !activeAudio && idleW.z > 0.01 {
            let period: Float = 2.6
            let slot = floor(time / period)
            let sFrac = (time / period) - slot
            let env = sin(sFrac * Float.pi) * idleW.z
            let sx = (hash2D(slot * 3.1, 7.7) - 0.5) * 2.0 * logicalW * 0.34
            let sy = (hash2D(11.3, slot * 5.7) - 0.5) * 2.0 * logicalH * 0.34
            sparkleSpot = (sx, sy, env)
        }

        let nowWall = CACurrentMediaTime()
        let moving = pointerActive && (nowWall - lastPointerMoveAt) < 0.06
        pointerFade = followExp(pointerFade, moving ? 1.0 : 0.0, 0.02, 0.09, dt)
        if pointerFade > 0.005 {
            let pdx = pointerScreen.x - logicalW * 0.5
            let pdy = pointerScreen.y - logicalH * 0.5
            sparkleSpot = (pdx * cosR + pdy * sinR, -pdx * sinR + pdy * cosR, pointerFade)
        }

        let visX = logicalW * 0.5 * abs(cosR) + logicalH * 0.5 * abs(sinR) + hexRadius * 1.8 + 40
        let visY = logicalW * 0.5 * abs(sinR) + logicalH * 0.5 * abs(cosR) + hexRadius * 1.8 + 40
        let popAmp: Float = 96.0 * max(0.20, min(1.50, drumStrength))
        let camZ: Float = 720.0
        let lAngle = -rotRad - Float.pi * 0.72
        let lightDir = SIMD4<Float>(cos(lAngle) * 0.72, sin(lAngle) * 0.72, 0.69, 0)

        let pal = activeTheme(time: time, cfg: cfg)

        glowInstances.removeAll(keepingCapacity: true)
        atlasInstances.removeAll(keepingCapacity: true)
        poppedInstances.removeAll(keepingCapacity: true)
        shadowInstances.removeAll(keepingCapacity: true)

        let c = pulseContrast
        let baseFloor: Float = 0.34 - c * 0.32
        let pulseGain: Float = 0.35 + c * 1.10
        let sharpness: Float = 1.0 + c * 1.4

        for i in 0..<tiles.count {
            let cx = tiles[i].cx
            let cy = tiles[i].cy
            if abs(cx) > visX || abs(cy) > visY { continue }

            let gate = max(0.08, min(0.92, bounceGate + tiles[i].gateOffset))
            var targetBounce: Float = 0
            if activeAudio {
                let bandVal = bands24[tiles[i].bandIndex]
                if bandVal > gate {
                    targetBounce = min(1.0, (bandVal - gate) / (1.0 - gate) * 1.15)
                }
                var zoneHit: Float = 0
                for z in 0..<zones.count {
                    let lvl = zones[z].level * zones[z].strength
                    if lvl < 0.04 { continue }
                    let dx = cx - zones[z].x, dy = cy - zones[z].y
                    let d2 = dx * dx + dy * dy
                    let reach = zones[z].r2 * 0.85
                    if d2 > reach { continue }
                    let hit = lvl * (1.0 - d2 / reach) * (zones[z].isCenter ? 1.25 : 1.05)
                    if hit > zoneHit { zoneHit = hit }
                }
                let zoneGate = gate + (1.2 - tiles[i].popGain) * 0.22
                if zoneHit > zoneGate {
                    let pop = min(1.0, (zoneHit - zoneGate) / (1.0 - zoneGate) * 1.35)
                    if pop > targetBounce { targetBounce = pop }
                }
            }
            let b = followExp(tiles[i].bounce, targetBounce, 0.010, 0.024, dt)
            tiles[i].bounce = b

            let hTile = b * popAmp
            let denom = max(220.0, camZ - hTile)
            let pScale = camZ / denom
            let px = cx * pScale
            let py = cy * pScale
            let popNorm = min(1.25, hTile / 96.0)

            let gx = cx * 0.00018 * b
            let gy = cy * 0.00018 * b
            let nx = -gx, ny = -gy, nz: Float = 1.0
            let invLen = 1.0 / sqrt(nx * nx + ny * ny + nz * nz)
            let slopeShade = ((nx * lightDir.x + ny * lightDir.y + nz * lightDir.z) * invLen - lightDir.z) * 58.0

            var dynWave: Float = 0
            if idleMix > 0.005 {
                var wPulse: Float = 0
                if idleW.x > 0.001 {
                    let p1 = cx * 0.0055 + cy * 0.0038 - time * 2.55
                    let b1 = pow(max(0.0, sin(p1)), 3.2 * sharpness)
                    let p2 = -cx * 0.0032 + cy * 0.0052 - time * 1.75 + 1.4
                    let b2 = pow(max(0.0, sin(p2)), 4.5 * sharpness) * 0.65
                    let baseB = (sin(time * 1.1 + tiles[i].phase) * 0.5 + 0.5) * 0.12
                    wPulse = b1 + b2 + baseB
                }
                var wBreathe: Float = 0
                if idleW.y > 0.001 {
                    let gP = pow(sin(time * 1.45) * 0.5 + 0.5, 1.3 * sharpness)
                    let w = pow(sin(cx * 0.0042 + cy * 0.0034 - time * 1.15) * 0.5 + 0.5, 1.4 * sharpness)
                    let loc = sin(time * 1.7 + tiles[i].phase) * 0.5 + 0.5
                    wBreathe = gP * 0.42 + w * 0.44 + loc * 0.14
                }
                dynWave = (wPulse * idleW.x + wBreathe * idleW.y) * idleMix
            }

            var energy = baseFloor + dynWave * pulseGain
            if glowBreath > 0.005 || popNorm > 0.01 {
                energy += glowBreath * 0.06 + pow(popNorm, 1.8) * 0.85
            }
            let swBand = hexRadius * 1.6
            for sIdx in 0..<shockwaves.count {
                let sw = shockwaves[sIdx]
                if sw.alpha < 0.02 { continue }
                let d = hypot(cx - sw.x, cy - sw.y)
                let diff = abs(d - sw.radius)
                if diff < swBand {
                    let f = 1.0 - diff / swBand
                    energy += f * f * sw.alpha * 0.85
                }
            }
            if b > 0.01 { energy += b * 1.45 }
            if let sp = sparkleSpot, sp.env > 0.005 {
                let dx = cx - sp.x, dy = cy - sp.y
                let d2 = dx * dx + dy * dy
                let infR = hexRadius * 3.4
                if d2 < infR * infR {
                    let t = 1.0 - sqrt(d2) / infR
                    energy += t * t * 1.10 * sp.env
                }
            }
            energy = min(energy * glowIntensity * 1.3, 1.95)

            let inst = HexInstance(
                center: SIMD2(px, py),
                baseCenter: SIMD2(cx, cy),
                scale: pScale,
                baseRadius: baseTileR,
                energy: energy,
                bounce: b,
                popNorm: popNorm,
                slopeShade: slopeShade,
                tone: tiles[i].tone
            )
            let isPopped = (popNorm > 0.01 || b > 0.01)
            if isPopped {
                poppedInstances.append(inst)
                if popNorm > 0.04 { shadowInstances.append(inst) }
            } else {
                atlasInstances.append(inst)
                if energy > 0.08 { glowInstances.append(inst) }
            }
        }

        if poppedInstances.count > 1 {
            poppedInstances.sort { $0.scale < $1.scale }
        }

        // Pack all slices into a single 256-byte-aligned reusable MTLBuffer
        let stride = MemoryLayout<HexInstance>.stride
        let glowBytes = glowInstances.count * stride
        let atlasBytes = atlasInstances.count * stride
        let shadowBytes = shadowInstances.count * stride
        let poppedBytes = poppedInstances.count * stride

        let glowOff = 0
        let atlasOff = Self.align256(glowOff + glowBytes)
        let shadowOff = Self.align256(atlasOff + atlasBytes)
        let poppedOff = Self.align256(shadowOff + shadowBytes)
        let totalBytes = poppedOff + poppedBytes

        var uniforms = HexUniforms(
            resolution: SIMD2(logicalW, logicalH),
            rotCos: cosR,
            rotSin: sinR,
            hexRadius: hexRadius,
            seamGap: seamGap,
            opacity: Float(cfg.opacity),
            isLight: pal.isLight ? 1.0 : 0.0,
            glowColor: SIMD4(pal.glow, 1),
            coreColor: SIMD4(pal.core, 1),
            tileTop: SIMD4(pal.top, 1),
            tileBottom: SIMD4(pal.bottom, 1),
            bgBase: SIMD4(pal.bg, 1),
            lightDir: lightDir,
            passMode: 0
        )

        // Pass 0: Background clear (skipped when opaque MTLClearColor already cleared it)
        if !skipBgClear {
            encoder.setRenderPipelineState(bgPipeline)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<HexUniforms>.stride, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        }

        guard totalBytes > 0, let instBuf = ensureInstanceBuffer(bytesNeeded: totalBytes) else { return }
        let rawPtr = instBuf.contents()
        if glowBytes > 0 {
            glowInstances.withUnsafeBytes { if let base = $0.baseAddress { memcpy(rawPtr.advanced(by: glowOff), base, glowBytes) } }
        }
        if atlasBytes > 0 {
            atlasInstances.withUnsafeBytes { if let base = $0.baseAddress { memcpy(rawPtr.advanced(by: atlasOff), base, atlasBytes) } }
        }
        if shadowBytes > 0 {
            shadowInstances.withUnsafeBytes { if let base = $0.baseAddress { memcpy(rawPtr.advanced(by: shadowOff), base, shadowBytes) } }
        }
        if poppedBytes > 0 {
            poppedInstances.withUnsafeBytes { if let base = $0.baseAddress { memcpy(rawPtr.advanced(by: poppedOff), base, poppedBytes) } }
        }

        // Pass 1: Soft seam glow for resting tiles (behind static tiles)
        if !glowInstances.isEmpty {
            uniforms.passMode = 1
            encoder.setRenderPipelineState(glowPipeline)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<HexUniforms>.stride, index: 0)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<HexUniforms>.stride, index: 0)
            encoder.setVertexBuffer(instBuf, offset: glowOff, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: glowInstances.count)
        }

        // Pass 3: Analytical SDF static tiles
        if !atlasInstances.isEmpty {
            uniforms.passMode = 3
            encoder.setRenderPipelineState(solidPipeline)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<HexUniforms>.stride, index: 0)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<HexUniforms>.stride, index: 0)
            encoder.setVertexBuffer(instBuf, offset: atlasOff, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: atlasInstances.count)
        }

        // Pass 2: Soft drop shadows under popped tiles
        if !shadowInstances.isEmpty {
            uniforms.passMode = 2
            encoder.setRenderPipelineState(solidPipeline)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<HexUniforms>.stride, index: 0)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<HexUniforms>.stride, index: 0)
            encoder.setVertexBuffer(instBuf, offset: shadowOff, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: shadowInstances.count)
        }

        // Pass 1b + Pass 4: Popped tile soft seam glow + analytical popped tile face
        if !poppedInstances.isEmpty {
            uniforms.passMode = 1
            encoder.setRenderPipelineState(glowPipeline)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<HexUniforms>.stride, index: 0)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<HexUniforms>.stride, index: 0)
            encoder.setVertexBuffer(instBuf, offset: poppedOff, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: poppedInstances.count)

            uniforms.passMode = 4
            encoder.setRenderPipelineState(solidPipeline)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<HexUniforms>.stride, index: 0)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<HexUniforms>.stride, index: 0)
            encoder.setVertexBuffer(instBuf, offset: poppedOff, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: poppedInstances.count)
        }
    }
}
