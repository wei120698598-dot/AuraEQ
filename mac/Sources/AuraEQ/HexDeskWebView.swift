import AppKit
import WebKit

/// WKWebView hosting the exact v9 Hexagonal Desk Canvas 2D engine,
/// with Dark/Light appearance switching, 5 color themes (auto 15s cycle + 4 fixed),
/// 15s idle pulse rotation (pulse -> breathe -> local patch),
/// bass-driven per-hexagon pop-up, pointer-follow highlight, and clean CNC double-bevel tiles.
final class HexDeskWebView: NSView {
    private let webView: WKWebView
    private var isLoaded = false
    private var lastPushAt: CFTimeInterval = 0
    private var lastPointerAt: CFTimeInterval = 0
    private var lastActive = false
    private var isLoopPaused = false
    private var lastSentIdleKey = ""

    override init(frame frameRect: NSRect) {
        let cfg = WKWebViewConfiguration()
        cfg.suppressesIncrementalRendering = true
        let wv = WKWebView(frame: NSRect(origin: .zero, size: frameRect.size), configuration: cfg)
        wv.autoresizingMask = [.width, .height]
        wv.setValue(false, forKey: "drawsBackground")
        wv.underPageBackgroundColor = .clear
        wv.wantsLayer = true
        wv.layer?.isOpaque = false
        self.webView = wv

        super.init(frame: frameRect)
        wantsLayer = true
        layer?.isOpaque = false
        addSubview(wv)
        wv.navigationDelegate = self
        wv.loadHTMLString(Self.htmlSource, baseURL: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not implemented")
    }

    func setPaused(_ paused: Bool) {
        guard paused != isLoopPaused else { return }
        isLoopPaused = paused
        guard isLoaded else { return }
        webView.evaluateJavaScript("window.__auraSetPaused&&window.__auraSetPaused(\(paused ? "true" : "false"));", completionHandler: nil)
    }

    func update(snapshot: AudioSnapshot, cfg: AuraConfig, now: CFTimeInterval) {
        let active = cfg.enabled && cfg.wallpaperPreset == .hexDesk
        if active != lastActive {
            lastActive = active
            isHidden = !active
            setPaused(!active)
            if !active { return }
        }
        guard active, isLoaded, !isLoopPaused else { return }
        guard (now - lastPushAt) >= (1.0 / 32.0) else { return }
        lastPushAt = now

        let themeKey: String
        switch cfg.colorTheme {
        case .auto: themeKey = "auto"
        case .cyber: themeKey = "violet"
        case .sunset: themeKey = "amber"
        case .emerald: themeKey = "emerald"
        case .ice: themeKey = "cyan"
        }

        let adj = cfg.adjustments(for: .hexDesk)
        let effGlow = Float(AuraConfig.mapOffset(adj.bassGlow, min: 0.35, mid: 1.05, max: 1.45))

        // When silent/idle and settings haven't changed, skip Swift -> JS bridge calls completely
        if snapshot.activeFade < 0.01 {
            let idleKey = String(
                format: "%@_%d_%.3f_%.3f_%.3f_%.3f",
                themeKey, cfg.hexLightMode ? 1 : 0,
                Float(cfg.sensitivity), Float(cfg.bassGlow), effGlow, Float(cfg.opacity)
            )
            if idleKey == lastSentIdleKey { return }
            lastSentIdleKey = idleKey
            let js = String(
                format: "window.__auraUpdate&&window.__auraUpdate(0,0,0,0,'%@',%d,%.3f,%.3f,%.3f,%.3f,[]);",
                themeKey, cfg.hexLightMode ? 1 : 0,
                Float(cfg.sensitivity), Float(cfg.bassGlow), effGlow, Float(cfg.opacity)
            )
            webView.evaluateJavaScript(js, completionHandler: nil)
            return
        }
        lastSentIdleKey = ""

        var bandParts = [String]()
        bandParts.reserveCapacity(48)
        for i in 0..<48 {
            bandParts.append(String(format: "%.2f", snapshot.bands[i]))
        }
        let bandsJS = "[\(bandParts.joined(separator: ","))]"

        let js = String(
            format: "window.__auraUpdate&&window.__auraUpdate(%.3f,%.3f,%.3f,%.3f,'%@',%d,%.3f,%.3f,%.3f,%.3f,%@);",
            snapshot.bass,
            snapshot.mid,
            snapshot.treble,
            snapshot.activeFade,
            themeKey,
            cfg.hexLightMode ? 1 : 0,
            Float(cfg.sensitivity),
            Float(cfg.bassGlow),
            effGlow,
            Float(cfg.opacity),
            bandsJS
        )
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    /// Updates the pointer-follow highlight. `point` is in this view's bounds
    /// (AppKit bottom-left origin); nil fades the highlight out.
    func updatePointer(_ point: NSPoint?) {
        guard isLoaded, ConfigStore.shared.config.wallpaperPreset == .hexDesk else { return }
        let now = CACurrentMediaTime()
        guard now - lastPointerAt >= 1.0 / 60.0 else { return }
        lastPointerAt = now
        let js: String
        if let point {
            let x = point.x
            let y = bounds.height - point.y
            js = String(format: "window.__auraPointer&&window.__auraPointer(%.1f,%.1f,1);", x, y)
        } else {
            js = "window.__auraPointer&&window.__auraPointer(0,0,0);"
        }
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    /// Exports a downscaled full-canvas snapshot for inactive Space shells (low-frequency only).
    func captureFullFrame(maxWidth: Int, _ completion: @escaping (CGImage?) -> Void) {
        guard isLoaded else { completion(nil); return }
        let js = """
        (() => {
          const c = document.getElementById('desk-canvas');
          if (!c || !c.width || !c.height) return '';
          const scale = Math.min(1, \(maxWidth) / c.width);
          const w = Math.max(1, Math.round(c.width * scale));
          const h = Math.max(1, Math.round(c.height * scale));
          const out = document.createElement('canvas');
          out.width = w; out.height = h;
          out.getContext('2d').drawImage(c, 0, 0, c.width, c.height, 0, 0, w, h);
          return out.toDataURL('image/jpeg', 0.82);
        })()
        """
        webView.evaluateJavaScript(js) { result, _ in
            guard let s = result as? String, let comma = s.firstIndex(of: ","),
                  let data = Data(base64Encoded: String(s[s.index(after: comma)...])),
                  let src = CGImageSourceCreateWithData(data as CFData, nil),
                  let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
                completion(nil)
                return
            }
            completion(img)
        }
    }
}

extension HexDeskWebView: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoaded = true
    }
}

private extension HexDeskWebView {
    static let htmlSource = """
    <!DOCTYPE html>
    <html lang="zh-CN">
    <head>
      <meta charset="UTF-8" />
      <style>
        * { box-sizing: border-box; margin: 0; padding: 0; }
        html, body {
          width: 100%;
          height: 100%;
          overflow: hidden;
          background: #04070c;
        }
        #desk-canvas {
          display: block;
          width: 100vw;
          height: 100vh;
        }
      </style>
    </head>
    <body>
      <canvas id="desk-canvas"></canvas>
      <script>
        const canvas = document.getElementById('desk-canvas');
        const ctx = canvas.getContext('2d', { alpha: false });

        const DARK_THEMES = {
          cyan:    { isLight: false, glowRGB: [86, 214, 255],  coreRGB: [208, 248, 255], bgBase: '#04070c', tileTop: [22, 27, 36],   tileBottom: [12, 16, 23] },
          amber:   { isLight: false, glowRGB: [255, 168, 68],  coreRGB: [255, 236, 195], bgBase: '#090705', tileTop: [28, 25, 22],   tileBottom: [16, 14, 12] },
          emerald: { isLight: false, glowRGB: [62, 240, 168],  coreRGB: [205, 255, 234], bgBase: '#040a07', tileTop: [20, 29, 26],   tileBottom: [11, 17, 15] },
          violet:  { isLight: false, glowRGB: [175, 128, 255], coreRGB: [236, 222, 255], bgBase: '#07060c', tileTop: [25, 23, 34],   tileBottom: [14, 13, 21] }
        };

        const LIGHT_THEMES = {
          cyan:    { isLight: true, glowRGB: [14, 165, 233], coreRGB: [235, 250, 255], bgBase: '#9aa8bc', tileTop: [240, 244, 249], tileBottom: [216, 224, 235] },
          amber:   { isLight: true, glowRGB: [245, 158, 11], coreRGB: [255, 249, 225], bgBase: '#a8a29e', tileTop: [246, 243, 238], tileBottom: [224, 218, 210] },
          emerald: { isLight: true, glowRGB: [16, 185, 129], coreRGB: [232, 255, 246], bgBase: '#98aba6', tileTop: [238, 245, 243], tileBottom: [214, 226, 222] },
          violet:  { isLight: true, glowRGB: [139, 92, 246], coreRGB: [245, 238, 255], bgBase: '#a29eb3', tileTop: [243, 241, 248], tileBottom: [220, 217, 232] }
        };

        const CYCLE_KEYS = ['cyan', 'emerald', 'violet', 'amber'];

        function lerpRGB(a, b, t) {
          return [
            a[0] + (b[0] - a[0]) * t,
            a[1] + (b[1] - a[1]) * t,
            a[2] + (b[2] - a[2]) * t
          ];
        }

        function getActiveTheme(time) {
          const bank = state.appearance === 'light' ? LIGHT_THEMES : DARK_THEMES;
          if (state.theme !== 'auto' && bank[state.theme]) {
            return bank[state.theme];
          }
          const span = 15.0;
          const idxF = (time / span) % CYCLE_KEYS.length;
          const idx0 = Math.floor(idxF);
          const idx1 = (idx0 + 1) % CYCLE_KEYS.length;
          const frac = idxF - idx0;
          const blend = frac > 0.8 ? (frac - 0.8) / 0.2 : 0;
          const smooth = blend * blend * (3 - 2 * blend);
          const t0 = bank[CYCLE_KEYS[idx0]];
          const t1 = bank[CYCLE_KEYS[idx1]];
          return {
            isLight: t0.isLight,
            glowRGB: lerpRGB(t0.glowRGB, t1.glowRGB, smooth),
            coreRGB: lerpRGB(t0.coreRGB, t1.coreRGB, smooth),
            bgBase: t0.bgBase,
            tileTop: lerpRGB(t0.tileTop, t1.tileTop, smooth),
            tileBottom: lerpRGB(t0.tileBottom, t1.tileBottom, smooth)
          };
        }

        const drumZones = [
          { id: 0, isCenter: true,  binStart: 0,  binEnd: 4,  baseAngle: 0,                  distRatio: 0.00, radiusRatio: 0.44, strength: 1.00, level: 0, x: 0, y: 0, r: 300, r2: 90000 },
          { id: 1, isCenter: false, binStart: 4,  binEnd: 8,  baseAngle: 0,                  distRatio: 0.52, radiusRatio: 0.32, strength: 0.85, level: 0, x: 0, y: 0, r: 220, r2: 48400 },
          { id: 2, isCenter: false, binStart: 8,  binEnd: 13, baseAngle: Math.PI / 3,        distRatio: 0.56, radiusRatio: 0.30, strength: 0.80, level: 0, x: 0, y: 0, r: 220, r2: 48400 },
          { id: 3, isCenter: false, binStart: 13, binEnd: 19, baseAngle: (Math.PI * 2) / 3,  distRatio: 0.50, radiusRatio: 0.30, strength: 0.78, level: 0, x: 0, y: 0, r: 210, r2: 44100 },
          { id: 4, isCenter: false, binStart: 19, binEnd: 26, baseAngle: Math.PI,            distRatio: 0.54, radiusRatio: 0.32, strength: 0.78, level: 0, x: 0, y: 0, r: 210, r2: 44100 },
          { id: 5, isCenter: false, binStart: 26, binEnd: 34, baseAngle: (Math.PI * 4) / 3,  distRatio: 0.55, radiusRatio: 0.29, strength: 0.75, level: 0, x: 0, y: 0, r: 200, r2: 40000 },
          { id: 6, isCenter: false, binStart: 34, binEnd: 44, baseAngle: (Math.PI * 5) / 3,  distRatio: 0.50, radiusRatio: 0.28, strength: 0.72, level: 0, x: 0, y: 0, r: 200, r2: 40000 }
        ];

        const state = {
          appearance: 'dark',
          theme: 'auto',
          rotationDeg: 15,
          hexRadius: 54,
          seamGap: 1.2,
          glowIntensity: 1.05,
          pulseContrast: 1.00,
          sensitivity: 0.55,
          drumStrength: 0.80,
          bounceGate: 0.42,
          opacity: 1.0,
          idleMix: 1.0,
          dpr: Math.min(window.devicePixelRatio || 1, 2),
          width: 0,
          height: 0,
          tiles: [],
          live: {
            bass: 0,
            mid: 0,
            treble: 0,
            activeFade: 0,
            bands48: new Float32Array(48)
          },
          audio: {
            bass: 0,
            glowBreath: 0,
            shockwaves: [],
            bands: new Float32Array(24)
          },
          pointer: { x: 0, y: 0, active: 0, fade: 0, lastMove: -10 }
        };

        window.__auraPointer = function(x, y, active) {
          state.pointer.x = x;
          state.pointer.y = y;
          state.pointer.active = active ? 1 : 0;
          state.pointer.lastMove = performance.now() * 0.001;
        };

        window.__auraUpdate = function(bass, mid, treble, activeFade, themeKey, isLight, sens, drumStr, glowInt, opacity, bands) {
          state.live.bass = bass;
          state.live.mid = mid;
          state.live.treble = treble;
          state.live.activeFade = activeFade;
          if (themeKey) state.theme = themeKey;
          state.appearance = isLight ? 'light' : 'dark';
          if (typeof sens === 'number') state.sensitivity = sens;
          if (typeof drumStr === 'number') state.drumStrength = drumStr;
          if (typeof glowInt === 'number') state.glowIntensity = glowInt;
          if (typeof opacity === 'number') state.opacity = opacity;
          if (bands && bands.length) {
            for (let i = 0; i < 48 && i < bands.length; i++) {
              state.live.bands48[i] = bands[i];
            }
          }
        };

        function followExp(current, target, tauUp, tauDown, dt) {
          const k = 1 - Math.exp(-dt / (target > current ? tauUp : tauDown));
          return current + (target - current) * k;
        }

        function updateAudioEnvelope(time, dt) {
          const activeFade = state.live.activeFade;
          const targetIdleMix = Math.max(0, Math.min(1, 1 - activeFade));
          state.idleMix = followExp(state.idleMix, targetIdleMix, 0.18, 0.18, dt);

          const bands = state.audio.bands;
          const halfSpan = Math.min(state.width, state.height) * 0.55;
          const maxSpan = Math.hypot(state.width, state.height) * 0.5;

          for (let z = 0; z < drumZones.length; z++) {
            const zone = drumZones[z];
            if (zone.isCenter) {
              zone.x = Math.sin(time * 0.55) * halfSpan * 0.12;
              zone.y = Math.cos(time * 0.43) * halfSpan * 0.10;
            } else {
              const orbitAngle = zone.baseAngle + time * 0.18 + Math.sin(time * 0.4 + z) * 0.25;
              const dist = halfSpan * (zone.distRatio + Math.sin(time * 0.65 + z * 1.3) * 0.12);
              zone.x = Math.cos(orbitAngle) * dist;
              zone.y = Math.sin(orbitAngle) * dist;
            }
            zone.r = maxSpan * zone.radiusRatio;
            zone.r2 = zone.r * zone.r;
          }

          if (activeFade < 0.02) {
            const decay = Math.exp(-dt / 0.10);
            for (let i = 0; i < bands.length; i++) bands[i] *= decay;
            for (let z = 0; z < drumZones.length; z++) drumZones[z].level *= decay;
          } else {
            const b48 = state.live.bands48;
            const s = state.sensitivity;
            const targetBreath = Math.min(1, (state.live.bass * 0.65 + state.live.mid * 0.45) * activeFade * s);
            state.audio.glowBreath = followExp(state.audio.glowBreath, targetBreath, 0.035, 0.10, dt);

            for (let z = 0; z < drumZones.length; z++) {
              const zone = drumZones[z];
              let sum = 0;
              const count = zone.binEnd - zone.binStart;
              for (let b = zone.binStart; b < zone.binEnd; b++) sum += b48[b] || 0;
              const raw = (sum / count) * s;
              const boosted = Math.pow(Math.min(1, raw * (zone.isCenter ? 1.2 : 1.4)), 1.35) * activeFade;
              zone.level = followExp(zone.level, boosted, 0.010, 0.022, dt);

              if (boosted > 0.72 && (!zone._lastWave || time - zone._lastWave > 0.34)) {
                zone._lastWave = time;
                state.audio.shockwaves.push({ x: zone.x, y: zone.y, radius: 0, alpha: boosted * 0.85 });
              }
            }
            const targetBass = drumZones[0].level;
            state.audio.bass = followExp(state.audio.bass, targetBass, 0.016, 0.035, dt);

            for (let i = 0; i < bands.length; i++) {
              const binA = b48[i * 2] || 0;
              const binB = b48[i * 2 + 1] || 0;
              const raw = Math.max(binA, binB) * s;
              const boosted = Math.pow(Math.max(0, raw - 0.10) / 0.90, 1.35) * activeFade;
              bands[i] = followExp(bands[i], boosted, 0.008, 0.018, dt);
            }
          }

          for (let i = state.audio.shockwaves.length - 1; i >= 0; i--) {
            const sw = state.audio.shockwaves[i];
            sw.radius += 440 * dt;
            sw.alpha *= Math.exp(-dt / 0.25);
            if (sw.alpha < 0.02) state.audio.shockwaves.splice(i, 1);
          }
        }

        function hash2D(q, r) {
          const n = Math.sin(q * 127.1 + r * 311.7) * 43758.5453123;
          return n - Math.floor(n);
        }

        function buildGrid() {
          const R = state.hexRadius;
          const horiz = Math.sqrt(3) * R;
          const vert = 1.5 * R;
          const halfSpan = Math.hypot(state.width, state.height) * 0.5 + R * 0.6;
          const minCol = Math.floor(-halfSpan / horiz) - 1;
          const maxCol = Math.ceil(halfSpan / horiz) + 1;
          const minRow = Math.floor(-halfSpan / vert) - 1;
          const maxRow = Math.ceil(halfSpan / vert) + 1;

          const rLocal = Math.max(8, R - state.seamGap * 0.55);
          const verts = [];
          for (let i = 0; i < 6; i++) {
            const a = (Math.PI / 180) * (60 * i - 30);
            verts.push({ x: Math.cos(a) * rLocal, y: Math.sin(a) * rLocal });
          }

          const tiles = [];
          for (let row = minRow; row <= maxRow; row++) {
            const cy = row * vert;
            const offsetX = (row & 1) ? horiz * 0.5 : 0;
            for (let col = minCol; col <= maxCol; col++) {
              const cx = col * horiz + offsetX;
              if (cx * cx + cy * cy > (halfSpan + R) * (halfSpan + R)) continue;
              const rnd = hash2D(col, row);
              const rnd2 = hash2D(col + 19, row - 7);
              const rnd3 = hash2D(col - 31, row + 13);
              const basePts = new Float32Array(12);
              for (let k = 0; k < 6; k++) {
                basePts[k * 2] = cx + verts[k].x;
                basePts[k * 2 + 1] = cy + verts[k].y;
              }
              tiles.push({
                col, row, cx, cy,
                tone: (rnd - 0.5) * 6,
                toneIdx: rnd < 0.33 ? 0 : (rnd < 0.67 ? 1 : 2),
                phase: rnd2 * Math.PI * 2,
                bandIndex: Math.floor(rnd3 * 24),
                gateOffset: (rnd - 0.5) * 0.30,
                popGain: 0.55 + rnd2 * 0.70,
                bounce: 0,
                basePts,
                pts: new Float32Array(24)
              });
            }
          }
          state.tiles = tiles;
        }

        function resize() {
          state.dpr = Math.min(window.devicePixelRatio || 1, 2);
          state.width = window.innerWidth;
          state.height = window.innerHeight;
          canvas.width = Math.floor(state.width * state.dpr);
          canvas.height = Math.floor(state.height * state.dpr);
          ctx.setTransform(state.dpr, 0, 0, state.dpr, 0, 0);
          buildGrid();
        }

        const MAX_TILE_POP = 96;
        const CAM_Z = 720;

        function getPopAmplitude() {
          return MAX_TILE_POP * Math.max(0.20, Math.min(1.50, state.drumStrength));
        }

        function projectPoint(x, y, h) {
          const denom = Math.max(220, CAM_Z - h);
          const scale = CAM_Z / denom;
          return { x: x * scale, y: y * scale };
        }

        // 离屏整屏静态底图缓存：仅在尺寸/主题渐变变化时重绘一次，每帧 1 次 drawImage 代替全屏几百次绘制
        const bgCache = {
          canvas: document.createElement('canvas'),
          ctx: null,
          key: ''
        };
        bgCache.ctx = bgCache.canvas.getContext('2d', { alpha: false });

        function ensureBaseDeskCache(theme, rotRad, baseTileR) {
          const [tr, tg, tb] = theme.tileTop;
          const [br, bg, bb] = theme.tileBottom;
          const key = `${state.width}x${state.height}_${state.dpr}_${theme.isLight?1:0}_${tr|0}_${tg|0}_${tb|0}_${br|0}_${bg|0}_${bb|0}_${baseTileR.toFixed(1)}`;
          if (bgCache.key === key) return;
          bgCache.key = key;

          bgCache.canvas.width = canvas.width;
          bgCache.canvas.height = canvas.height;
          const bctx = bgCache.ctx;
          bctx.setTransform(state.dpr, 0, 0, state.dpr, 0, 0);
          bctx.fillStyle = theme.bgBase;
          bctx.fillRect(0, 0, state.width, state.height);

          bctx.save();
          bctx.translate(state.width * 0.5, state.height * 0.5);
          bctx.rotate(rotRad);

          const cosR = Math.cos(rotRad), sinR = Math.sin(rotRad);
          const R = state.hexRadius;
          const visX = state.width * 0.5 * Math.abs(cosR) + state.height * 0.5 * Math.abs(sinR) + R * 1.8 + 40;
          const visY = state.width * 0.5 * Math.abs(sinR) + state.height * 0.5 * Math.abs(cosR) + R * 1.8 + 40;

          const sw = atlas.slotW * atlas.dpr;
          const sh = atlas.slotW * atlas.dpr;
          for (let i = 0; i < state.tiles.length; i++) {
            const tile = state.tiles[i];
            if (Math.abs(tile.cx) > visX || Math.abs(tile.cy) > visY) continue;
            const sx = tile.toneIdx * atlas.slotW * atlas.dpr;
            bctx.drawImage(
              atlas.canvas,
              sx, 0, sw, sh,
              tile.cx - atlas.halfW, tile.cy - atlas.halfW, atlas.slotW, atlas.slotW
            );
          }
          bctx.restore();
        }

        function traceCurvedHex(pts) {
          ctx.beginPath();
          ctx.moveTo(pts[0], pts[1]);
          for (let i = 2; i < 24; i += 2) ctx.lineTo(pts[i], pts[i + 1]);
          ctx.closePath();
        }

        function traceHex6(pts) {
          ctx.beginPath();
          ctx.moveTo(pts[0], pts[1]);
          ctx.lineTo(pts[2], pts[3]);
          ctx.lineTo(pts[4], pts[5]);
          ctx.lineTo(pts[6], pts[7]);
          ctx.lineTo(pts[8], pts[9]);
          ctx.lineTo(pts[10], pts[11]);
          ctx.closePath();
        }

        const HEX_VERTS = [];
        for (let i = 0; i < 6; i++) {
          const a = (Math.PI / 180) * (60 * i - 30);
          HEX_VERTS.push({ cos: Math.cos(a), sin: Math.sin(a) });
        }
        const HEX_MIDS = [];
        for (let i = 0; i < 6; i++) {
          const v1 = HEX_VERTS[i], v2 = HEX_VERTS[(i + 1) % 6];
          HEX_MIDS.push({ x: (v1.cos + v2.cos) * 0.5, y: (v1.sin + v2.sin) * 0.5 });
        }

        // 离屏 3 档色调缓存图集：静态/未鼓起砖块直接 drawImage，零 gradient 分配、画质 100% 一致
        const atlas = {
          canvas: document.createElement('canvas'),
          ctx: null,
          key: '',
          slotW: 0,
          halfW: 0,
          dpr: 1
        };
        atlas.ctx = atlas.canvas.getContext('2d');

        function ensureTileAtlas(theme, baseTileR, lightDirX, lightDirY) {
          const [tr, tg, tb] = theme.tileTop;
          const [br, bg, bb] = theme.tileBottom;
          const key = `${theme.isLight?1:0}_${tr|0}_${tg|0}_${tb|0}_${br|0}_${bg|0}_${bb|0}_${baseTileR.toFixed(1)}_${state.dpr}`;
          if (atlas.key === key) return;
          atlas.key = key;

          const slotW = Math.ceil(baseTileR * 2 + 6);
          const halfW = slotW * 0.5;
          atlas.slotW = slotW;
          atlas.halfW = halfW;
          atlas.dpr = state.dpr;

          atlas.canvas.width = Math.ceil(slotW * 3 * state.dpr);
          atlas.canvas.height = Math.ceil(slotW * state.dpr);
          const actx = atlas.ctx;
          actx.setTransform(state.dpr, 0, 0, state.dpr, 0, 0);
          actx.clearRect(0, 0, slotW * 3, slotW);

          const tones = [-2.0, 0.0, 2.0];
          const sheenBoost = theme.isLight ? 6 : 5;
          for (let tIdx = 0; tIdx < 3; tIdx++) {
            const cx = tIdx * slotW + halfW;
            const cy = halfW;
            const lift = tones[tIdx];

            const grad = actx.createRadialGradient(
              cx + lightDirX * baseTileR * 0.35, cy + lightDirY * baseTileR * 0.35, baseTileR * 0.05,
              cx - lightDirX * baseTileR * 0.25, cy - lightDirY * baseTileR * 0.25, baseTileR * 1.35
            );
            const topR = Math.max(0, Math.min(255, tr + lift + sheenBoost));
            const topG = Math.max(0, Math.min(255, tg + lift + sheenBoost));
            const topB = Math.max(0, Math.min(255, tb + lift + sheenBoost + 1));
            const botR = Math.max(0, Math.min(255, br + lift * 0.72));
            const botG = Math.max(0, Math.min(255, bg + lift * 0.72));
            const botB = Math.max(0, Math.min(255, bb + lift * 0.72));
            grad.addColorStop(0, `rgb(${topR|0},${topG|0},${topB|0})`);
            grad.addColorStop(1, `rgb(${botR|0},${botG|0},${botB|0})`);

            actx.beginPath();
            for (let k = 0; k < 6; k++) {
              const vx = cx + HEX_VERTS[k].cos * baseTileR;
              const vy = cy + HEX_VERTS[k].sin * baseTileR;
              if (k === 0) actx.moveTo(vx, vy);
              else actx.lineTo(vx, vy);
            }
            actx.closePath();
            actx.fillStyle = grad;
            actx.fill();

            actx.beginPath();
            for (let k = 0; k < 6; k++) {
              if (HEX_MIDS[k].x * lightDirX + HEX_MIDS[k].y * lightDirY > 0.08) {
                const k2 = (k + 1) % 6;
                actx.moveTo(cx + HEX_VERTS[k].cos * baseTileR, cy + HEX_VERTS[k].sin * baseTileR);
                actx.lineTo(cx + HEX_VERTS[k2].cos * baseTileR, cy + HEX_VERTS[k2].sin * baseTileR);
              }
            }
            actx.strokeStyle = `rgba(255,255,255,${theme.isLight ? '0.580' : '0.075'})`;
            actx.lineWidth = 0.9;
            actx.stroke();

            actx.beginPath();
            for (let k = 0; k < 6; k++) {
              if (HEX_MIDS[k].x * lightDirX + HEX_MIDS[k].y * lightDirY < -0.10) {
                const k2 = (k + 1) % 6;
                actx.moveTo(cx + HEX_VERTS[k].cos * baseTileR, cy + HEX_VERTS[k].sin * baseTileR);
                actx.lineTo(cx + HEX_VERTS[k2].cos * baseTileR, cy + HEX_VERTS[k2].sin * baseTileR);
              }
            }
            actx.strokeStyle = theme.isLight ? 'rgba(15,23,42,0.14)' : 'rgba(0,0,0,0.42)';
            actx.lineWidth = 0.9;
            actx.stroke();
          }
        }

        function getIdleWeights(time) {
          const span = 15.0;
          const idxF = (time / span) % 3;
          const idx0 = Math.floor(idxF);
          const idx1 = (idx0 + 1) % 3;
          const frac = idxF - idx0;
          const blend = frac > 0.85 ? (frac - 0.85) / 0.15 : 0;
          const w1 = blend * blend * (3 - 2 * blend);
          const w0 = 1 - w1;
          const w = [0, 0, 0];
          w[idx0] += w0; w[idx1] += w1;
          return { pulse: w[0], breathe: w[1], sparkle: w[2] };
        }

        function getGlowAt(lx, ly, time, tilePhase, popNorm, bounce, idleW, sparkleSpot) {
          const c = state.pulseContrast;
          const baseFloor = 0.34 - c * 0.32;
          const pulseGain = 0.35 + c * 1.10;
          const sharpness = 1.0 + c * 1.4;

          let dynamicWave = 0;
          if (state.idleMix > 0.005) {
            let wavePulse = 0;
            if (idleW.pulse > 0.001) {
              const phase1 = lx * 0.0055 + ly * 0.0038 - time * 2.55;
              const beam1 = Math.pow(Math.max(0, Math.sin(phase1)), 3.2 * sharpness);
              const phase2 = -lx * 0.0032 + ly * 0.0052 - time * 1.75 + 1.4;
              const beam2 = Math.pow(Math.max(0, Math.sin(phase2)), 4.5 * sharpness) * 0.65;
              const baseBreath = (Math.sin(time * 1.1 + tilePhase) * 0.5 + 0.5) * 0.12;
              wavePulse = beam1 + beam2 + baseBreath;
            }
            let waveBreathe = 0;
            if (idleW.breathe > 0.001) {
              const globalPulse = Math.pow(Math.sin(time * 1.45) * 0.5 + 0.5, 1.3 * sharpness);
              const wave = Math.pow(Math.sin(lx * 0.0042 + ly * 0.0034 - time * 1.15) * 0.5 + 0.5, 1.4 * sharpness);
              const localBeat = Math.sin(time * 1.7 + tilePhase) * 0.5 + 0.5;
              waveBreathe = globalPulse * 0.42 + wave * 0.44 + localBeat * 0.14;
            }
            dynamicWave = (wavePulse * idleW.pulse + waveBreathe * idleW.breathe) * state.idleMix;
          }

          let energy = baseFloor + dynamicWave * pulseGain;

          if (state.audio.glowBreath > 0.005 || popNorm > 0.01) {
            energy += state.audio.glowBreath * 0.06 + Math.pow(popNorm, 1.8) * 0.85;
          }

          if (state.audio.shockwaves.length > 0) {
            const band = state.hexRadius * 1.6;
            for (let i = 0; i < state.audio.shockwaves.length; i++) {
              const sw = state.audio.shockwaves[i];
              const d = Math.hypot(lx - sw.x, ly - sw.y);
              const diff = Math.abs(d - sw.radius);
              if (diff < band) {
                const f = 1 - diff / band;
                energy += f * f * sw.alpha * 0.85;
              }
            }
          }

          if (bounce > 0.01) energy += bounce * 1.45;

          if (sparkleSpot && sparkleSpot.env > 0.005) {
            const dx = lx - sparkleSpot.x, dy = ly - sparkleSpot.y;
            const distSq = dx * dx + dy * dy;
            const infR = state.hexRadius * 3.4;
            if (distSq < infR * infR) {
              const t = 1 - Math.sqrt(distSq) / infR;
              energy += t * t * 1.10 * sparkleSpot.env;
            }
          }

          return Math.min(energy * state.glowIntensity * 1.3, 1.95);
        }

        function drawTileShadow(tile, theme) {
          const b = tile.basePts, p = tile.pts;
          ctx.beginPath();
          ctx.moveTo(b[0], b[1]);
          for (let k = 2; k < 12; k += 2) ctx.lineTo(b[k], b[k + 1]);
          ctx.closePath();
          ctx.moveTo(p[0], p[1]);
          for (let k = 2; k < 24; k += 2) ctx.lineTo(p[k], p[k + 1]);
          ctx.closePath();
          ctx.fillStyle = theme.isLight
            ? `rgba(30, 41, 59, ${(0.08 + tile._popNorm * 0.12).toFixed(3)})`
            : `rgba(0, 0, 0, ${(0.22 + tile._popNorm * 0.22).toFixed(3)})`;
          ctx.fill();
        }

        function drawTile(tile, theme, lightDirX, lightDirY, lightDirZ) {
          const [gr, gg, gb] = theme.glowRGB;
          const [cr, cg, cb] = theme.coreRGB;
          const energy = tile._energy;
          const hi = tile.bounce;

          // 快速路径：未鼓起且未高亮的静态砖块直接从离屏图集 drawImage，零 gradient 创建
          if (tile._popNorm <= 0.01 && hi <= 0.01) {
            const sx = tile.toneIdx * atlas.slotW * atlas.dpr;
            const sw = atlas.slotW * atlas.dpr;
            const sh = atlas.slotW * atlas.dpr;
            ctx.drawImage(
              atlas.canvas,
              sx, 0, sw, sh,
              tile._px - atlas.halfW, tile._py - atlas.halfW, atlas.slotW, atlas.slotW
            );
            const edgeGlowAlpha = 0.02 + energy * 0.30;
            if (edgeGlowAlpha > 0.045) {
              traceHex6(tile.basePts);
              ctx.strokeStyle = `rgba(${gr|0}, ${gg|0}, ${gb|0}, ${Math.min(0.95, edgeGlowAlpha).toFixed(3)})`;
              ctx.lineWidth = 0.95;
              ctx.stroke();
            }
            return;
          }

          const [tr, tg, tb] = theme.tileTop;
          const [br, bg, bb] = theme.tileBottom;
          const pts = tile.pts;

          const nx = -tile._gx, ny = -tile._gy, nz = 1.0;
          const invLen = 1 / Math.hypot(nx, ny, nz);
          const slopeShade = ((nx * lightDirX + ny * lightDirY + nz * lightDirZ) * invLen - lightDirZ) * 58;

          const popLift = Math.pow(Math.min(1.25, tile._popNorm), 1.4) * 14;
          const lift = tile.tone + slopeShade + popLift;

          const rApprox = state.hexRadius;
          const grad = ctx.createRadialGradient(
            tile._px + lightDirX * rApprox * 0.35,
            tile._py + lightDirY * rApprox * 0.35,
            rApprox * 0.05,
            tile._px - lightDirX * rApprox * 0.25,
            tile._py - lightDirY * rApprox * 0.25,
            rApprox * 1.35
          );

          const tint = hi * (theme.isLight ? 0.50 : 0.68) + Math.max(0, slopeShade) * 0.004;
          const sheenBoost = theme.isLight ? 6 : 5;
          const topR = Math.max(0, Math.min(255, tr + lift + sheenBoost + ((theme.isLight ? gr : cr) - tr) * tint));
          const topG = Math.max(0, Math.min(255, tg + lift + sheenBoost + ((theme.isLight ? gg : cg) - tg) * tint));
          const topB = Math.max(0, Math.min(255, tb + lift + sheenBoost + 1 + ((theme.isLight ? gb : cb) - tb) * tint));

          const botR = Math.max(0, Math.min(255, br + lift * 0.72 + (gr - br) * tint * 0.85));
          const botG = Math.max(0, Math.min(255, bg + lift * 0.72 + (gg - bg) * tint * 0.85));
          const botB = Math.max(0, Math.min(255, bb + lift * 0.72 + (gb - bb) * tint * 0.85));

          grad.addColorStop(0, `rgb(${topR | 0}, ${topG | 0}, ${topB | 0})`);
          grad.addColorStop(1, `rgb(${botR | 0}, ${botG | 0}, ${botB | 0})`);

          traceCurvedHex(pts);
          ctx.fillStyle = grad;
          ctx.fill();

          const edgeGlowAlpha = Math.min(0.95, 0.02 + energy * 0.30 + hi * 0.82);
          ctx.strokeStyle = hi > 0.15
            ? `rgba(${cr}, ${cg}, ${cb}, ${edgeGlowAlpha.toFixed(3)})`
            : `rgba(${gr}, ${gg}, ${gb}, ${edgeGlowAlpha.toFixed(3)})`;
          ctx.lineWidth = 0.95 + hi * 1.05;
          ctx.stroke();

          ctx.beginPath();
          for (let k = 0; k < 6; k++) {
            const idx1 = k * 4, idxMid = k * 4 + 2, idx2 = ((k + 1) % 6) * 4;
            if (HEX_MIDS[k].x * lightDirX + HEX_MIDS[k].y * lightDirY > 0.08) {
              ctx.moveTo(pts[idx1], pts[idx1 + 1]);
              ctx.lineTo(pts[idxMid], pts[idxMid + 1]);
              ctx.lineTo(pts[idx2], pts[idx2 + 1]);
            }
          }
          const rimAlpha = (theme.isLight ? 0.58 : 0.075) + Math.max(0, slopeShade) * 0.004 + hi * 0.22;
          ctx.strokeStyle = `rgba(255, 255, 255, ${Math.min(0.88, rimAlpha).toFixed(3)})`;
          ctx.lineWidth = 0.9;
          ctx.stroke();

          ctx.beginPath();
          for (let k = 0; k < 6; k++) {
            const idx1 = k * 4, idxMid = k * 4 + 2, idx2 = ((k + 1) % 6) * 4;
            if (HEX_MIDS[k].x * lightDirX + HEX_MIDS[k].y * lightDirY < -0.10) {
              ctx.moveTo(pts[idx1], pts[idx1 + 1]);
              ctx.lineTo(pts[idxMid], pts[idxMid + 1]);
              ctx.lineTo(pts[idx2], pts[idx2 + 1]);
            }
          }
          ctx.strokeStyle = theme.isLight ? 'rgba(15, 23, 42, 0.14)' : 'rgba(0, 0, 0, 0.42)';
          ctx.lineWidth = 0.9;
          ctx.stroke();
        }

        let lastRenderTime = 0;
        let rafPaused = false;
        let rafId = 0;
        let lastRenderMs = 0;
        let lastAppliedOpacity = -1;

        window.__auraSetPaused = function(p) {
          const next = !!p;
          if (next === rafPaused) return;
          rafPaused = next;
          if (rafPaused) {
            if (rafId) { cancelAnimationFrame(rafId); rafId = 0; }
          } else if (!rafId) {
            lastRenderMs = 0;
            rafId = requestAnimationFrame(render);
          }
        };

        function render(now) {
          rafId = 0;
          if (rafPaused) return;
          if (lastRenderMs && (now - lastRenderMs) < 31.5) {
            rafId = requestAnimationFrame(render);
            return;
          }
          lastRenderMs = now;
          const time = now * 0.001;
          const dt = lastRenderTime ? Math.min(0.05, Math.max(0.001, time - lastRenderTime)) : 0.016;
          lastRenderTime = time;
          const theme = getActiveTheme(time);
          const idleW = getIdleWeights(time);

          updateAudioEnvelope(time, dt);

          const [gr, gg, gb] = theme.glowRGB;
          const [cr, cg, cb] = theme.coreRGB;

          const R = state.hexRadius;
          const baseTileR = Math.max(8, R - state.seamGap * 0.55);
          const rotRad = (state.rotationDeg * Math.PI) / 180;

          const lAngle = -rotRad - Math.PI * 0.72;
          const lightDirX = Math.cos(lAngle) * 0.72;
          const lightDirY = Math.sin(lAngle) * 0.72;
          const lightDirZ = 0.69;

          ensureTileAtlas(theme, baseTileR, lightDirX, lightDirY);
          ensureBaseDeskCache(theme, rotRad, baseTileR);
          ctx.drawImage(bgCache.canvas, 0, 0, state.width, state.height);

          ctx.save();
          ctx.translate(state.width * 0.5, state.height * 0.5);
          ctx.rotate(rotRad);

          const sortedTiles = [];
          const activeAudio = state.live.activeFade > 0.02;

          let sparkleSpot = null;
          if (!activeAudio && idleW.sparkle > 0.01) {
            const period = 2.6;
            const slot = Math.floor(time / period);
            const frac = (time / period) - slot;
            const env = Math.sin(frac * Math.PI) * idleW.sparkle;
            const spanX = state.width * 0.34;
            const spanY = state.height * 0.34;
            sparkleSpot = {
              x: (hash2D(slot * 3.1, 7.7) - 0.5) * 2 * spanX,
              y: (hash2D(11.3, slot * 5.7) - 0.5) * 2 * spanY,
              env
            };
          }

          // Pointer movement reuses the exact idle sparkle spot: a brief seam disturbance,
          // no tile-face highlight, and it fades out on its own once the pointer stops.
          const ptr = state.pointer;
          const moving = ptr.active && (time - ptr.lastMove) < 0.06;
          ptr.fade = followExp(ptr.fade, moving ? 1 : 0, 0.02, 0.09, dt);
          if (ptr.fade > 0.005) {
            const pdx = ptr.x - state.width * 0.5, pdy = ptr.y - state.height * 0.5;
            const cosR = Math.cos(rotRad), sinR = Math.sin(rotRad);
            sparkleSpot = {
              x: pdx * cosR + pdy * sinR,
              y: -pdx * sinR + pdy * cosR,
              env: ptr.fade
            };
          }

          // Cull tiles outside the rotated viewport (perspective only pushes them further out).
          const cosR = Math.cos(rotRad), sinR = Math.sin(rotRad);
          const visX = state.width * 0.5 * Math.abs(cosR) + state.height * 0.5 * Math.abs(sinR) + R * 1.8 + 40;
          const visY = state.width * 0.5 * Math.abs(sinR) + state.height * 0.5 * Math.abs(cosR) + R * 1.8 + 40;

          const popAmp = getPopAmplitude();
          let anyPop = false;
          for (let i = 0; i < state.tiles.length; i++) {
            const tile = state.tiles[i];
            const gate = Math.max(0.08, Math.min(0.92, state.bounceGate + tile.gateOffset));

            let targetBounce = 0;
            if (activeAudio) {
              const bandVal = state.audio.bands[tile.bandIndex];
              if (bandVal > gate) {
                targetBounce = Math.min(1, (bandVal - gate) / (1 - gate) * 1.15);
              }

              // Bass / drum zones lift individual hexagons with staggered gates,
              // replacing the old continuous drumhead dome.
              let zoneHit = 0;
              for (let z = 0; z < drumZones.length; z++) {
                const zone = drumZones[z];
                const lvl = zone.level * zone.strength;
                if (lvl < 0.04) continue;
                const dx = tile.cx - zone.x, dy = tile.cy - zone.y;
                const d2 = dx * dx + dy * dy;
                const reach = zone.r2 * 0.85;
                if (d2 > reach) continue;
                const hit = lvl * (1 - d2 / reach) * (zone.isCenter ? 1.25 : 1.05);
                if (hit > zoneHit) zoneHit = hit;
              }
              const zoneGate = gate + (1.2 - tile.popGain) * 0.22;
              if (zoneHit > zoneGate) {
                const pop = Math.min(1, (zoneHit - zoneGate) / (1 - zoneGate) * 1.35);
                if (pop > targetBounce) targetBounce = pop;
              }
            }
            tile.bounce = followExp(tile.bounce, targetBounce, 0.010, 0.024, dt);
            if (tile.bounce > 0.005) anyPop = true;
          }

          for (let i = 0; i < state.tiles.length; i++) {
            const tile = state.tiles[i];
            if (Math.abs(tile.cx) > visX || Math.abs(tile.cy) > visY) continue;
            const hTile = tile.bounce * popAmp;

            // Rigid flat hex lifted toward the camera; no per-vertex deformation.
            const projC = projectPoint(tile.cx, tile.cy, hTile);
            tile._px = projC.x; tile._py = projC.y;
            tile._hTotal = hTile;
            tile._gx = tile.cx * 0.00018 * tile.bounce;
            tile._gy = tile.cy * 0.00018 * tile.bounce;
            tile._popNorm = Math.min(1.25, hTile / MAX_TILE_POP);

            const pts = tile.pts;
            const rLocal = baseTileR;
            if (hTile > 0.01) {
              for (let k = 0; k < 6; k++) {
                const v1 = HEX_VERTS[k], v2 = HEX_VERTS[(k + 1) % 6];
                const pv = projectPoint(tile.cx + v1.cos * rLocal, tile.cy + v1.sin * rLocal, hTile);
                pts[k * 4] = pv.x; pts[k * 4 + 1] = pv.y;

                const pm = projectPoint(
                  tile.cx + (v1.cos + v2.cos) * 0.5 * rLocal,
                  tile.cy + (v1.sin + v2.sin) * 0.5 * rLocal,
                  hTile
                );
                pts[k * 4 + 2] = pm.x; pts[k * 4 + 3] = pm.y;
              }
            }

            tile._energy = getGlowAt(tile.cx, tile.cy, time, tile.phase, tile._popNorm, tile.bounce, idleW, sparkleSpot);
            if (tile._energy > 0.08 || tile._popNorm > 0.01 || tile.bounce > 0.01) {
              sortedTiles.push(tile);
            }
          }

          ctx.save();
          ctx.lineJoin = 'round';
          ctx.lineCap = 'round';
          for (let i = 0; i < sortedTiles.length; i++) {
            const tile = sortedTiles[i];
            const energy = tile._energy;
            if (energy <= 0.02) continue;

            if (tile._popNorm > 0.01) traceCurvedHex(tile.pts);
            else traceHex6(tile.basePts);
            ctx.strokeStyle = `rgba(${gr|0}, ${gg|0}, ${gb|0}, ${Math.min(0.68, energy * 0.44).toFixed(3)})`;
            ctx.lineWidth = state.seamGap + 5.0 + tile._popNorm * 3.5 + tile.bounce * 4;
            ctx.stroke();

            ctx.strokeStyle = `rgba(${cr|0}, ${cg|0}, ${cb|0}, ${Math.min(0.98, energy * 0.72).toFixed(3)})`;
            ctx.lineWidth = Math.max(1, state.seamGap * 0.78);
            ctx.stroke();
          }
          ctx.restore();

          if (anyPop) {
            sortedTiles.sort((a, b) => a._hTotal - b._hTotal);
            for (let i = 0; i < sortedTiles.length; i++) {
              if (sortedTiles[i]._popNorm > 0.04) drawTileShadow(sortedTiles[i], theme);
            }
          }

          for (let i = 0; i < sortedTiles.length; i++) {
            drawTile(sortedTiles[i], theme, lightDirX, lightDirY, lightDirZ);
          }

          ctx.restore();

          const vignette = ctx.createRadialGradient(
            state.width * 0.5, state.height * 0.5, Math.min(state.width, state.height) * 0.25,
            state.width * 0.5, state.height * 0.5, Math.max(state.width, state.height) * 0.82
          );
          vignette.addColorStop(0, 'rgba(0, 0, 0, 0)');
          vignette.addColorStop(1, theme.isLight ? 'rgba(30, 41, 59, 0.16)' : 'rgba(0, 0, 0, 0.44)');
          ctx.fillStyle = vignette;
          ctx.fillRect(0, 0, state.width, state.height);

          if (state.opacity !== lastAppliedOpacity) {
            lastAppliedOpacity = state.opacity;
            canvas.style.opacity = state.opacity;
          }
          rafId = requestAnimationFrame(render);
        }

        window.addEventListener('resize', resize);
        resize();
        rafId = requestAnimationFrame(render);
      </script>
    </body>
    </html>
    """
}
