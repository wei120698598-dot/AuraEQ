import AppKit
import WebKit

/// Transparent 60fps WKWebView hosting the verbatim v9 HTML5 Canvas visualizer,
/// using the exact user-tuned parameters (lobe 0.50, ringThick 0.31, trefoil 0.85, dotAmp 1.60, rotSpeed 0.30, cycle).
final class SubwooferWebView: NSView {
    private let webView: WKWebView
    private var isLoaded = false
    private var lastPushAt: CFTimeInterval = 0
    private var lastStyleActive = false
    private var isLoopPaused = false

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
        let active = cfg.enabled && cfg.style == .subwoofer
        if active != lastStyleActive {
            lastStyleActive = active
            isHidden = !active
            setPaused(!active)
            if !active { return }
        }
        guard active, isLoaded, !isLoopPaused else { return }
        guard (now - lastPushAt) >= (1.0 / 32.0) else { return }
        lastPushAt = now

        let hueMode: String
        switch cfg.colorTheme {
        case .auto: hueMode = "cycle"
        case .emerald: hueMode = "green"
        case .cyber: hueMode = "purple"
        case .sunset: hueMode = "gold"
        case .ice: hueMode = "green"
        }

        let js = String(
            format: "window.__auraUpdate&&window.__auraUpdate(%.3f,%.3f,%.3f,%.3f,%.3f,'%@');",
            snapshot.bass,
            snapshot.mid,
            snapshot.beat,
            snapshot.activeFade,
            cfg.opacity,
            hueMode
        )
        webView.evaluateJavaScript(js, completionHandler: nil)
    }
}

extension SubwooferWebView: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoaded = true
    }
}

private extension SubwooferWebView {
    // Verbatim subwoofer-ring-preview-v9.html canvas + exact screenshot parameters:
    // lobe: 0.50, ringThick: 0.31, trefoil: 0.85, dotAmp: 1.60, rotSpeed: 0.30, hueMode: 'cycle'
    static let htmlSource = """
    <!doctype html>
    <html lang="zh-CN">
    <head>
    <meta charset="utf-8" />
    <style>
      html, body {
        margin: 0;
        padding: 0;
        width: 100%;
        height: 100%;
        overflow: hidden;
        background: #020804;
      }
      canvas {
        display: block;
        width: 100%;
        height: 100%;
      }
    </style>
    </head>
    <body>
    <canvas id="c"></canvas>
    <script>
    (() => {
      const canvas = document.getElementById('c');
      const ctx = canvas.getContext('2d');

      const params = {
        lobe: 0.50,
        ringThick: 0.31,
        trefoil: 0.85,
        dotAmp: 1.60,
        rotSpeed: 0.30
      };

      const live = {
        bass: 0,
        mid: 0,
        beat: 0,
        activeFade: 0,
        opacity: 1.0,
        hueMode: 'cycle'
      };

      window.__auraUpdate = (bass, mid, beat, activeFade, opacity, hueMode) => {
        live.bass = bass;
        live.mid = mid;
        live.beat = beat;
        live.activeFade = activeFade;
        live.opacity = opacity;
        live.hueMode = hueMode;
      };

      let seed = 1337;
      const rand = () => {
        seed = (seed * 1664525 + 1013904223) >>> 0;
        return seed / 4294967296;
      };

      const bokeh = Array.from({ length: 14 }, () => ({
        x: rand(), y: rand(),
        r: 0.05 + rand() * 0.11,
        vx: (rand() - 0.5) * 0.015,
        vy: (rand() - 0.5) * 0.012,
        phase: rand() * Math.PI * 2,
        alpha: 0.12 + rand() * 0.22
      }));

      const stars = Array.from({ length: 38 }, () => ({
        x: rand(), y: rand(),
        s: 4 + rand() * 11,
        phase: rand() * Math.PI * 2,
        spd: 1.4 + rand() * 2.4,
        vx: (rand() - 0.5) * 0.008,
        vy: (rand() - 0.5) * 0.006,
        inside: rand() < 0.28
      }));

      const halfBins = 64;
      const rawBins = new Float32Array(halfBins);
      const smoothBins = new Float32Array(halfBins);
      const echoBins = new Float32Array(halfBins);

      let w = 1, h = 1;
      function resize() {
        const dpr = Math.min(window.devicePixelRatio || 1, 2);
        const nw = Math.max(2, window.innerWidth);
        const nh = Math.max(2, window.innerHeight);
        if (nw !== w || nh !== h || canvas.width !== Math.floor(nw * dpr)) {
          w = nw; h = nh;
          canvas.width = Math.floor(w * dpr);
          canvas.height = Math.floor(h * dpr);
          ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
        }
      }
      window.addEventListener('resize', resize);
      resize();

      function getPalette(t) {
        let leftHue = 148;
        let rightHue = 205;
        if (live.hueMode === 'purple') { leftHue = 285; rightHue = 190; }
        else if (live.hueMode === 'gold') { leftHue = 38; rightHue = 328; }
        else if (live.hueMode === 'cycle') {
          leftHue = (148 + t * 26) % 360;
          rightHue = (leftHue + 62) % 360;
        }
        return {
          bg: `hsl(${leftHue}, 58%, 3%)`,
          bokeh: (a) => `hsla(${(leftHue + 4) % 360}, 92%, 40%, ${a})`,
          left: (a = 1) => `hsla(${leftHue}, 98%, 56%, ${a})`,
          leftBright: (a = 1) => `hsla(${(leftHue + 18) % 360}, 100%, 62%, ${a})`,
          right: (a = 1) => `hsla(${rightHue}, 98%, 56%, ${a})`,
          rightBright: (a = 1) => `hsla(${(rightHue - 18 + 360) % 360}, 100%, 64%, ${a})`
        };
      }

      function drawCrossStar(x, y, size, alpha) {
        ctx.save();
        ctx.translate(x, y);
        ctx.fillStyle = `rgba(255,255,255,${alpha})`;
        const t = Math.max(0.65, size * 0.13);
        ctx.beginPath();
        ctx.moveTo(0, -size); ctx.lineTo(t, -t);
        ctx.lineTo(size, 0); ctx.lineTo(t, t);
        ctx.lineTo(0, size); ctx.lineTo(-t, t);
        ctx.lineTo(-size, 0); ctx.lineTo(-t, -t);
        ctx.closePath();
        ctx.fill();
        ctx.restore();
      }

      function buildLobePath(radiusAt, segs = 180) {
        const p = new Path2D();
        for (let i = 0; i <= segs; i++) {
          const th = (i / segs) * Math.PI * 2;
          const r = radiusAt(th);
          const x = Math.cos(th) * r;
          const y = Math.sin(th) * r;
          if (i === 0) p.moveTo(x, y);
          else p.lineTo(x, y);
        }
        p.closePath();
        return p;
      }

      function buildSmoothClosedPath(pts) {
        const p = new Path2D();
        const n = pts.length;
        p.moveTo((pts[n - 1].x + pts[0].x) * 0.5, (pts[n - 1].y + pts[0].y) * 0.5);
        for (let i = 0; i < n; i++) {
          const next = pts[(i + 1) % n];
          p.quadraticCurveTo(pts[i].x, pts[i].y, (pts[i].x + next.x) * 0.5, (pts[i].y + next.y) * 0.5);
        }
        p.closePath();
        return p;
      }

      function drawLiquidBeads(pts, step, baseR, innerR, maxDepth, alphaScale) {
        let carry = 0;
        const n = pts.length;
        ctx.fillStyle = '#ffffff';
        for (let i = 0; i < n; i++) {
          const p0 = pts[i];
          const p1 = pts[(i + 1) % n];
          const dx = p1.x - p0.x;
          const dy = p1.y - p0.y;
          const len = Math.hypot(dx, dy);
          if (len < 0.001) continue;
          let d = carry;
          while (d <= len) {
            const u = d / len;
            const x = p0.x + dx * u;
            const y = p0.y + dy * u;
            const depth = Math.min(1, Math.max(0, (innerR - Math.hypot(x, y)) / Math.max(1, maxDepth)));
            const r = baseR * (0.58 + Math.pow(depth, 0.72) * 0.68);
            ctx.globalAlpha = (0.20 + Math.pow(depth, 0.65) * 0.80) * alphaScale;
            ctx.beginPath();
            ctx.arc(x, y, r, 0, Math.PI * 2);
            ctx.fill();
            d += step;
          }
          carry = d - len;
        }
        ctx.globalAlpha = 1;
      }

      function waveRadiusAt(th, innerR, outerR, bassVal, shift, time) {
        const a = th - shift;
        const side = Math.abs(Math.sin(a));
        const topBias = 0.45 + 0.55 * Math.sin(a * 2 + time * 1.15);
        const mainEar = Math.pow(side, 1.45) * Math.pow(Math.max(0, topBias), 0.78);
        const aux = Math.pow(Math.max(0, Math.cos(a * 3 - time * 0.9)), 3.2) * 0.24;
        const e = Math.max(0, bassVal - 0.08) * params.lobe;
        const span = (outerR - innerR);
        return innerR + span * (0.04 + (mainEar + aux) * e * 1.88);
      }

      let lastT = performance.now();
      let time = 0;
      let rippleTime = 0;
      let rotAngle = 0;
      let bassSmooth = 0.0;
      let bassAvg = 0.35;
      let energySmooth = 0.0;

      let rafPaused = false;
      let rafId = 0;
      let lastRenderMs = 0;

      window.__auraSetPaused = (p) => {
        const next = !!p;
        if (next === rafPaused) return;
        rafPaused = next;
        if (rafPaused) {
          if (rafId) { cancelAnimationFrame(rafId); rafId = 0; }
        } else if (!rafId) {
          lastRenderMs = 0;
          last = performance.now();
          rafId = requestAnimationFrame(frame);
        }
      };

      function frame(now) {
        rafId = 0;
        if (rafPaused) return;
        if (lastRenderMs && (now - lastRenderMs) < 31.5) {
          rafId = requestAnimationFrame(frame);
          return;
        }
        lastRenderMs = now;
        const dt = Math.min(0.05, (now - lastT) / 1000);
        lastT = now;
        time += dt;

        resize();
        const cx = w * 0.5;
        const cy = h * 0.5;
        const minDim = Math.min(w, h);

        // Pure real-time beat-synced bass (ZERO fake oscillation when quiet/paused!)
        const avgAlpha = 1 - Math.exp(-dt / 0.55);
        bassAvg += (live.bass - bassAvg) * avgAlpha;
        let bass = 0;
        let energy = 0;
        if (live.activeFade > 0.02) {
          const punch = Math.pow(Math.max(0, live.beat), 1.25) * 0.72;
          const surge = Math.max(0, live.bass - bassAvg * 0.88) * 1.85;
          bass = Math.min(0.95, (punch + surge + live.bass * 0.10) * live.activeFade);
          energy = Math.min(1.0, (live.bass * 0.48 + live.mid * 0.36 + live.beat * 0.32) * live.activeFade);
        }
        bassSmooth += (bass - bassSmooth) * Math.min(1, dt * (bass > bassSmooth ? 24 : 8));
        energySmooth += (energy - energySmooth) * Math.min(1, dt * (energy > energySmooth ? 18 : 6));
        rotAngle += dt * params.rotSpeed * (0.20 + bassSmooth * 1.25);
        rippleTime += dt * (0.25 + energySmooth * 1.15);
        const lobePhase = Math.sin(time * params.rotSpeed * 0.55) * 0.45 * Math.min(1, bassSmooth * 1.6);

        // Exact v9 ripple shape (w1/w2/w3/env), with amplitude & phase velocity driven 100% by real audio!
        // Paused -> 0 (still ring); Playing -> exact v9 organic water-ripple motion locked to music energy!
        const beatIdx = Math.floor(rippleTime * 2.04);
        const phrase = beatIdx % 16;
        const focus = (phrase % 8 < 4) ? 0.18 : 0.82;
        for (let i = 0; i < halfBins; i++) {
          if (energySmooth <= 0.01) {
            rawBins[i] = 0;
            continue;
          }
          const u = i / (halfBins - 1);
          const env = 0.18 + 0.82 * Math.exp(-Math.pow((u - focus) / 0.38, 2));
          const w1 = Math.pow(0.5 + 0.5 * Math.sin(u * 20.0 - rippleTime * 5.2), 2.2);
          const w2 = Math.pow(0.5 + 0.5 * Math.sin(u * 11.5 + rippleTime * 3.1 + 1.1), 2.0);
          const w3 = Math.pow(0.5 + 0.5 * Math.cos(u * 31.0 - rippleTime * 7.8), 2.8) * 0.42;
          const flutter = 0.55 + 0.45 * Math.sin(rippleTime * 9.5 + i * 0.9);
          rawBins[i] = (0.03 + (w1 * 0.48 + w2 * 0.36 + w3) * env * flutter) * (0.18 + energySmooth * 0.92);
        }
        for (let i = 0; i < halfBins; i++) {
          const prev = rawBins[Math.max(0, i - 1)];
          const next = rawBins[Math.min(halfBins - 1, i + 1)];
          const target = (prev + rawBins[i] * 2.2 + next) / 4.2;
          const spd = target > smoothBins[i] ? 22 : 9;
          smoothBins[i] += (target - smoothBins[i]) * Math.min(1, dt * spd);
          echoBins[i] += (smoothBins[i] - echoBins[i]) * Math.min(1, dt * 3.6);
        }

        const pal = getPalette(time);
        const pulse = 1 + bassSmooth * 0.042;
        const outerR = minDim * 0.43 * pulse;
        const innerR = outerR * (1 - params.ringThick);
        const capR = innerR * 0.56;

        // 1. EXACT v9 background + drifting bokeh orbs
        ctx.fillStyle = pal.bg;
        ctx.fillRect(0, 0, w, h);

        const bgGrad = ctx.createRadialGradient(cx, cy, innerR * 0.2, cx, cy, Math.max(w, h) * 0.72);
        bgGrad.addColorStop(0, pal.bokeh(0.14 + bassSmooth * 0.16));
        bgGrad.addColorStop(0.55, pal.bokeh(0.05 + bassSmooth * 0.05));
        bgGrad.addColorStop(1, 'rgba(0,0,0,0.68)');
        ctx.fillStyle = bgGrad;
        ctx.fillRect(0, 0, w, h);

        ctx.save();
        ctx.globalCompositeOperation = 'lighter';
        for (const b of bokeh) {
          b.x = (b.x + b.vx * dt + 1) % 1;
          b.y = (b.y + b.vy * dt + 1) % 1;
          const br = b.r * minDim * (0.95 + bassSmooth * 0.18);
          const a = b.alpha * (0.72 + 0.28 * Math.sin(time * 1.1 + b.phase)) * (0.85 + bassSmooth * 0.55);
          const g = ctx.createRadialGradient(b.x * w, b.y * h, 0, b.x * w, b.y * h, br);
          g.addColorStop(0, pal.bokeh(a));
          g.addColorStop(0.5, pal.bokeh(a * 0.35));
          g.addColorStop(1, 'rgba(0,0,0,0)');
          ctx.fillStyle = g;
          ctx.beginPath();
          ctx.arc(b.x * w, b.y * h, br, 0, Math.PI * 2);
          ctx.fill();
        }
        ctx.restore();

        ctx.save();
        ctx.globalAlpha = live.opacity;
        ctx.translate(cx, cy);

        // 2. EXACT v9 outer overflow glow
        const wavePath = buildLobePath((th) => waveRadiusAt(th, innerR, outerR, bassSmooth, lobePhase, time), 180);
        if (bassSmooth > 0.58) {
          ctx.save();
          ctx.shadowColor = pal.left(0.85);
          ctx.shadowBlur = 24 + bassSmooth * 20;
          const outGrad = ctx.createLinearGradient(-outerR * 1.2, 0, outerR * 1.2, 0);
          outGrad.addColorStop(0.0, pal.leftBright(0.96));
          outGrad.addColorStop(0.5, pal.left(0.90));
          outGrad.addColorStop(1.0, pal.rightBright(0.94));
          ctx.fillStyle = outGrad;
          ctx.fill(wavePath);
          ctx.restore();
        }

        // 3. EXACT v9 thick black donut body + embedded crescent wave
        const donutPath = new Path2D();
        donutPath.arc(0, 0, outerR, 0, Math.PI * 2, false);
        donutPath.arc(0, 0, innerR, 0, Math.PI * 2, true);
        ctx.save();
        const donutGrad = ctx.createRadialGradient(0, 0, innerR, 0, 0, outerR);
        donutGrad.addColorStop(0.0, '#010403');
        donutGrad.addColorStop(0.25, '#040a07');
        donutGrad.addColorStop(0.58, '#09110c');
        donutGrad.addColorStop(0.85, '#030806');
        donutGrad.addColorStop(1.0, '#010202');
        ctx.fillStyle = donutGrad;
        ctx.fill(donutPath, 'evenodd');

        ctx.save();
        ctx.clip(donutPath, 'evenodd');
        ctx.globalCompositeOperation = 'lighter';
        const embGrad = ctx.createLinearGradient(-outerR, 0, outerR, 0);
        embGrad.addColorStop(0.0, pal.leftBright(0.92));
        embGrad.addColorStop(0.42, pal.left(0.75));
        embGrad.addColorStop(0.58, pal.right(0.75));
        embGrad.addColorStop(1.0, pal.rightBright(0.92));
        ctx.shadowColor = pal.left(0.7);
        ctx.shadowBlur = 18 + bassSmooth * 18;
        ctx.fillStyle = embGrad;
        ctx.globalAlpha = 0.72 + bassSmooth * 0.28;
        ctx.fill(wavePath);

        ctx.globalCompositeOperation = 'source-over';
        ctx.globalAlpha = 1;
        const rimShade = ctx.createRadialGradient(0, 0, innerR * 0.98, 0, 0, outerR);
        rimShade.addColorStop(0.0, 'rgba(0,0,0,0.0)');
        rimShade.addColorStop(0.55, 'rgba(0,0,0,0.18)');
        rimShade.addColorStop(0.86, 'rgba(0,0,0,0.62)');
        rimShade.addColorStop(1.0, 'rgba(0,0,0,0.90)');
        ctx.fillStyle = rimShade;
        ctx.fillRect(-outerR, -outerR, outerR * 2, outerR * 2);
        ctx.restore();

        ctx.strokeStyle = pal.left(0.10 + bassSmooth * 0.18);
        ctx.lineWidth = Math.max(1.2, minDim * 0.0038);
        ctx.beginPath();
        ctx.arc(0, 0, outerR - 1, 0, Math.PI * 2);
        ctx.stroke();
        ctx.restore();

        // 4. EXACT v9 INNER CONE
        ctx.save();
        ctx.beginPath();
        ctx.arc(0, 0, innerR, 0, Math.PI * 2);
        ctx.clip();

        const coneGrad = ctx.createRadialGradient(0, 0, capR * 0.1, 0, 0, innerR);
        coneGrad.addColorStop(0, pal.bokeh(0.14 + bassSmooth * 0.18));
        coneGrad.addColorStop(0.55, 'rgba(2,8,5,0.70)');
        coneGrad.addColorStop(1, 'rgba(1,4,3,0.92)');
        ctx.fillStyle = coneGrad;
        ctx.fillRect(-innerR, -innerR, innerR * 2, innerR * 2);

        // 4a. EXACT v9 trefoil glass-turbine interference on strong bass drops
        const triAlpha = Math.max(0, (bassSmooth - 0.56) / 0.44) * params.trefoil;
        if (triAlpha > 0.02) {
          ctx.save();
          ctx.globalCompositeOperation = 'lighter';
          ctx.rotate(rotAngle * 0.30);
          for (let k = 0; k < 3; k++) {
            ctx.save();
            ctx.rotate((k * Math.PI * 2) / 3 - Math.PI * 0.5);
            const rPetal = innerR * (0.68 + bassSmooth * 0.28);
            const petal = new Path2D();
            petal.moveTo(0, 0);
            petal.quadraticCurveTo(rPetal * 0.58, -rPetal * 0.42, rPetal * 0.92, -rPetal * 0.18);
            petal.arc(0, 0, rPetal * 0.94, -0.20, 0.20, false);
            petal.quadraticCurveTo(rPetal * 0.58, rPetal * 0.42, 0, 0);
            petal.closePath();

            const pGrad = ctx.createRadialGradient(0, 0, 0, 0, 0, rPetal);
            pGrad.addColorStop(0, pal.left(triAlpha * 0.72));
            pGrad.addColorStop(0.55, pal.right(triAlpha * 0.36));
            pGrad.addColorStop(1, pal.left(triAlpha * 0.06));
            ctx.fillStyle = pGrad;
            ctx.fill(petal);
            ctx.restore();
          }
          ctx.globalCompositeOperation = 'source-over';
          ctx.fillStyle = `rgba(1,6,3,${0.48 * Math.min(1, triAlpha)})`;
          for (let k = 0; k < 3; k++) {
            ctx.save();
            ctx.rotate((k * Math.PI * 2) / 3 + Math.PI / 6);
            ctx.beginPath();
            ctx.arc(innerR * 0.58, 0, innerR * 0.72, 0, Math.PI * 2);
            ctx.fill();
            ctx.restore();
          }
          ctx.restore();
        }

        // 4b. EXACT v9 inner dust-cap circle
        ctx.save();
        const capGrad = ctx.createRadialGradient(0, -capR * 0.15, capR * 0.05, 0, 0, capR);
        capGrad.addColorStop(0, pal.bokeh(0.10 + bassSmooth * 0.12));
        capGrad.addColorStop(0.78, 'rgba(2,8,5,0.48)');
        capGrad.addColorStop(1, 'rgba(0,0,0,0.72)');
        ctx.fillStyle = capGrad;
        ctx.beginPath();
        ctx.arc(0, 0, capR, 0, Math.PI * 2);
        ctx.fill();
        ctx.strokeStyle = pal.left(0.16 + bassSmooth * 0.24);
        ctx.lineWidth = Math.max(1, minDim * 0.0024);
        ctx.stroke();
        ctx.restore();

        // 4c. EXACT v9 DOUBLE-LAYER CONNECTED LIQUID RIPPLE
        const segs = halfBins * 2;
        const maxDepth = innerR * 0.40 * params.dotAmp;
        function buildPts(bins, scale) {
          const out = [];
          for (let i = 0; i < segs; i++) {
            const isRight = i < halfBins;
            const bIdx = isRight ? i : (segs - 1 - i);
            const val = bins[bIdx];
            const ang = Math.PI * 0.5 - (i / segs) * Math.PI * 2;
            const r = Math.max(capR * 0.26, innerR - 2.0 - val * maxDepth * scale);
            out.push({ x: Math.cos(ang) * r, y: Math.sin(ang) * r });
          }
          return out;
        }

        const echoPts = buildPts(echoBins, 1.18);
        const mainPts = buildPts(smoothBins, 1.0);
        const mainCurve = buildSmoothClosedPath(mainPts);
        const echoCurve = buildSmoothClosedPath(echoPts);

        const band = new Path2D();
        band.arc(0, 0, innerR + 1, 0, Math.PI * 2, false);
        const lp = mainPts[mainPts.length - 1];
        band.moveTo((lp.x + mainPts[0].x) * 0.5, (lp.y + mainPts[0].y) * 0.5);
        for (let i = 0; i < mainPts.length; i++) {
          const nxt = mainPts[(i + 1) % mainPts.length];
          band.quadraticCurveTo(mainPts[i].x, mainPts[i].y, (mainPts[i].x + nxt.x) * 0.5, (mainPts[i].y + nxt.y) * 0.5);
        }
        band.closePath();
        ctx.fillStyle = pal.left(0.11 + bassSmooth * 0.08);
        ctx.fill(band, 'evenodd');

        ctx.save();
        ctx.globalCompositeOperation = 'lighter';
        ctx.strokeStyle = pal.right(0.22);
        ctx.lineWidth = Math.max(0.6, minDim * 0.0015);
        ctx.stroke(echoCurve);
        drawLiquidBeads(echoPts, Math.max(2.2, minDim * 0.0052), Math.max(0.55, minDim * 0.0012), innerR, maxDepth, 0.44);

        ctx.strokeStyle = 'rgba(255,255,255,0.36)';
        ctx.lineWidth = Math.max(0.75, minDim * 0.0019);
        ctx.stroke(mainCurve);
        drawLiquidBeads(mainPts, Math.max(1.8, minDim * 0.0040), Math.max(0.65, minDim * 0.0015), innerR, maxDepth, 0.98);
        ctx.restore();

        ctx.globalCompositeOperation = 'lighter';
        for (const s of stars) {
          if (!s.inside) continue;
          const tw = 0.35 + 0.65 * (0.5 + 0.5 * Math.sin(time * s.spd + s.phase));
          drawCrossStar((s.x - 0.5) * innerR * 1.75, (s.y - 0.5) * innerR * 1.75, s.s * 0.75, tw * 0.85);
        }
        ctx.restore(); // end inner cone clip

        // 5. EXACT v9 split-symmetric razor-crisp inner glowing rim
        ctx.save();
        ctx.globalCompositeOperation = 'lighter';
        function drawHalfRim(isRight, colMain, colBright) {
          const startA = isRight ? -Math.PI * 0.5 : Math.PI * 0.5;
          const endA = isRight ? Math.PI * 0.5 : Math.PI * 1.5;

          ctx.strokeStyle = colMain;
          ctx.lineWidth = Math.max(5.5, minDim * 0.022) * (0.85 + bassSmooth * 0.50);
          ctx.globalAlpha = 0.24 + bassSmooth * 0.20;
          ctx.beginPath(); ctx.arc(0, 0, innerR, startA, endA); ctx.stroke();

          ctx.strokeStyle = colBright;
          ctx.globalAlpha = 0.94;
          ctx.lineWidth = Math.max(1.9, minDim * 0.0056);
          ctx.beginPath(); ctx.arc(0, 0, innerR, startA, endA); ctx.stroke();

          ctx.strokeStyle = 'rgba(255,255,255,0.88)';
          ctx.globalAlpha = 0.45 + bassSmooth * 0.3;
          ctx.lineWidth = Math.max(0.8, minDim * 0.0018);
          ctx.beginPath(); ctx.arc(0, 0, innerR, startA, endA); ctx.stroke();
        }
        drawHalfRim(false, pal.left(1), pal.leftBright(1));
        drawHalfRim(true, pal.right(1), pal.rightBright(1));
        ctx.restore();

        ctx.restore(); // end translate(cx, cy)

        // 6. EXACT v9 outer scattered sharp white cross-stars
        ctx.save();
        ctx.globalCompositeOperation = 'lighter';
        for (const s of stars) {
          if (s.inside) continue;
          s.x = (s.x + s.vx * dt + 1) % 1;
          s.y = (s.y + s.vy * dt + 1) % 1;
          const tw = 0.25 + 0.75 * (0.5 + 0.5 * Math.sin(time * s.spd + s.phase));
          drawCrossStar(s.x * w, s.y * h, s.s * (0.85 + bassSmooth * 0.18), tw * 0.85);
        }
        ctx.restore();

        rafId = requestAnimationFrame(frame);
      }

      rafId = requestAnimationFrame(frame);
    })();
    </script>
    </body>
    </html>
    """
}
