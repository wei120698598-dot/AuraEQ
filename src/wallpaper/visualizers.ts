import type { AuraConfig, ColorTheme, WallpaperPreset } from '../shared/types';

interface Spark {
  x: number;
  y: number;
  vx: number;
  vy: number;
  life: number;
  maxLife: number;
  size: number;
  color: string;
}

interface Shockwave {
  x: number;
  y: number;
  radius: number;
  maxRadius: number;
  life: number;
  color: string;
}

interface GalaxyNode {
  angle: number;
  radius: number;
  speed: number;
  tilt: number;
  size: number;
  band: number;
  colorIdx: number;
}

export interface AudioFrameMetrics {
  bass: number;
  mid: number;
  treble: number;
  beat: number;
}

function getPalette(preset: WallpaperPreset, theme: ColorTheme): [string, string, string] {
  if (theme === 'cyber') return ['#36f1ff', '#8b7dff', '#ff4d9e'];
  if (theme === 'sunset') return ['#ffd166', '#ff7b54', '#f72585'];
  if (theme === 'emerald') return ['#34f5c5', '#06b6d4', '#3b82f6'];
  if (theme === 'ice') return ['#f8fafc', '#7dd3fc', '#818cf8'];

  // Auto matches current shader
  switch (preset) {
    case 'blackhole':
      return ['#ffd166', '#ff7b54', '#38bdf8'];
    case 'prism':
      return ['#f472b6', '#38bdf8', '#a78bfa'];
    case 'tunnel':
      return ['#22f5e6', '#a855f7', '#ff3d8b'];
    case 'amber':
      return ['#38f2ff', '#a87dff', '#ff5ea8'];
    case 'aurora':
      return ['#22f5e6', '#56b4ff', '#d946ef'];
    case 'transparent':
      return ['#5ef2e6', '#818cf8', '#f472b6'];
    case 'alpine':
    default:
      return ['#36f1ff', '#8b7dff', '#ff4d9e'];
  }
}

export class EqualizerVisualizer {
  private readonly rawCount = 64;
  private readonly barCount = 96;
  private smooth = new Float32Array(96);
  private peaks = new Float32Array(96);
  private peakVel = new Float32Array(96);

  private sparks: Spark[] = [];
  private shockwaves: Shockwave[] = [];
  private galaxy: GalaxyNode[] = [];
  private bassAvg = 0.08;
  private beatPulse = 0;
  private lastBeatAt = 0;
  private coreAngle = 0;

  constructor() {
    for (let i = 0; i < 150; i++) {
      this.galaxy.push({
        angle: Math.random() * Math.PI * 2,
        radius: 0.08 + Math.pow(Math.random(), 0.72) * 0.42,
        speed: (0.14 + Math.random() * 0.42) * (Math.random() < 0.85 ? 1 : -1),
        tilt: 0.42 + Math.random() * 0.36,
        size: 1.4 + Math.random() * 2.4,
        band: Math.floor(Math.random() * 64),
        colorIdx: i % 3,
      });
    }
  }

  public render(
    ctx: CanvasRenderingContext2D,
    w: number,
    h: number,
    rawBands: Uint8Array,
    config: AuraConfig,
    dt: number,
    timeSec: number,
  ): AudioFrameMetrics {
    ctx.clearRect(0, 0, w, h);

    let bassSum = 0;
    let midSum = 0;
    let trebleSum = 0;

    for (let i = 0; i < this.barCount; i++) {
      const fIdx = (i / (this.barCount - 1)) * (this.rawCount - 1);
      const i0 = Math.floor(fIdx);
      const i1 = Math.min(this.rawCount - 1, i0 + 1);
      const frac = fIdx - i0;
      const rawVal = ((rawBands[i0] ?? 0) * (1 - frac) + (rawBands[i1] ?? 0) * frac) / 255;
      const target = Math.min(1, rawVal * config.sensitivity);

      const prev = this.smooth[i];
      const next = target > prev ? prev + (target - prev) * 0.78 : prev + (target - prev) * 0.24;
      this.smooth[i] = next;

      if (next >= this.peaks[i]) {
        this.peaks[i] = next;
        this.peakVel[i] = 0;
      } else {
        this.peakVel[i] += dt * 1.35;
        this.peaks[i] = Math.max(next, this.peaks[i] - this.peakVel[i] * dt);
      }

      if (i < 16) bassSum += next;
      else if (i < 56) midSum += next;
      else trebleSum += next;
    }

    const bass = bassSum / 16;
    const mid = midSum / 40;
    const treble = trebleSum / 40;

    // Beat Onset Detector
    this.bassAvg = this.bassAvg * 0.92 + bass * 0.08;
    const nowMs = timeSec * 1000;
    let beatTriggered = false;
    if (bass > 0.24 && bass > this.bassAvg * 1.32 && nowMs - this.lastBeatAt > 210) {
      this.lastBeatAt = nowMs;
      this.beatPulse = 1.0;
      beatTriggered = true;
    } else {
      this.beatPulse = Math.max(0, this.beatPulse - dt * 3.8);
    }

    const palette = getPalette(config.wallpaperPreset, config.colorTheme || 'auto');

    if (beatTriggered && config.bassGlow > 0.05) {
      const cx = w * 0.5;
      const isCentered = config.style === 'radial' || config.style === 'galaxy' || config.style === 'orbit';
      const cy = isCentered ? h * 0.5 : h * 0.56;
      this.shockwaves.push({
        x: cx,
        y: cy,
        radius: isCentered ? Math.min(w, h) * 0.1 : 30,
        maxRadius: Math.min(w, h) * 0.46,
        life: 1.0,
        color: palette[0],
      });
      if (this.shockwaves.length > 6) this.shockwaves.shift();
    }

    ctx.save();
    ctx.globalAlpha = config.opacity;

    this.updateAndDrawShockwaves(ctx, dt, config.bassGlow);

    switch (config.style) {
      case 'radial':
        this.renderRadial(ctx, w, h, config, palette, dt, bass, beatTriggered);
        break;
      case 'wave':
        this.renderWave(ctx, w, h, config, palette, timeSec, bass, beatTriggered);
        break;
      case 'galaxy':
        this.renderGalaxy(ctx, w, h, config, palette, dt, bass, beatTriggered);
        break;
      case 'mirror':
        this.renderMirror(ctx, w, h, config, palette, bass, beatTriggered);
        break;
      case 'orbit':
        this.renderOrbit(ctx, w, h, config, palette, timeSec, bass, mid, treble);
        break;
      case 'bars':
      default:
        this.renderBars(ctx, w, h, config, palette, bass, beatTriggered);
        break;
    }

    this.updateAndDrawSparks(ctx, dt);
    ctx.restore();
    return { bass, mid, treble, beat: this.beatPulse };
  }

  private spawnSpark(x: number, y: number, color: string, speedScale = 1) {
    if (this.sparks.length > 140) return;
    this.sparks.push({
      x,
      y,
      vx: (Math.random() - 0.5) * 70 * speedScale,
      vy: -(55 + Math.random() * 145) * speedScale,
      life: 1.0,
      maxLife: 0.45 + Math.random() * 0.55,
      size: 1.3 + Math.random() * 2.1,
      color,
    });
  }

  private updateAndDrawSparks(ctx: CanvasRenderingContext2D, dt: number) {
    if (this.sparks.length === 0) return;
    ctx.save();
    ctx.globalCompositeOperation = 'lighter';
    for (let i = this.sparks.length - 1; i >= 0; i--) {
      const s = this.sparks[i];
      s.x += s.vx * dt;
      s.y += s.vy * dt;
      s.vy += 120 * dt;
      s.life -= dt / s.maxLife;
      if (s.life <= 0) {
        this.sparks.splice(i, 1);
        continue;
      }
      ctx.globalAlpha = Math.max(0, s.life * 0.85);
      ctx.fillStyle = s.color;
      ctx.beginPath();
      ctx.arc(s.x, s.y, s.size * s.life, 0, Math.PI * 2);
      ctx.fill();
    }
    ctx.restore();
  }

  private updateAndDrawShockwaves(ctx: CanvasRenderingContext2D, dt: number, glow: number) {
    if (this.shockwaves.length === 0) return;
    ctx.save();
    ctx.globalCompositeOperation = 'screen';
    for (let i = this.shockwaves.length - 1; i >= 0; i--) {
      const sw = this.shockwaves[i];
      sw.life -= dt * 1.45;
      if (sw.life <= 0) {
        this.shockwaves.splice(i, 1);
        continue;
      }
      const progress = 1 - sw.life;
      const eased = 1 - Math.pow(1 - progress, 3);
      const r = sw.radius + (sw.maxRadius - sw.radius) * eased;
      ctx.strokeStyle = sw.color;
      ctx.lineWidth = 1.5 + sw.life * 3.0;
      ctx.globalAlpha = sw.life * 0.35 * glow;
      ctx.beginPath();
      ctx.arc(sw.x, sw.y, r, 0, Math.PI * 2);
      ctx.stroke();
    }
    ctx.restore();
  }

  private renderBars(
    ctx: CanvasRenderingContext2D,
    w: number,
    h: number,
    config: AuraConfig,
    palette: [string, string, string],
    bass: number,
    beatTriggered: boolean,
  ) {
    const [c1, c2, c3] = palette;
    const totalW = Math.min(w * 0.84, 1480);
    const startX = (w - totalW) * 0.5;
    const baseY = h * 0.56;
    const maxBarH = h * 0.28;
    const step = totalW / this.barCount;
    const barW = Math.max(2.4, step * 0.5);

    const grad = ctx.createLinearGradient(startX, 0, startX + totalW, 0);
    grad.addColorStop(0, c1);
    grad.addColorStop(0.5, c2);
    grad.addColorStop(1, c3);

    // Luminous horizon line
    ctx.save();
    ctx.globalCompositeOperation = 'lighter';
    const lineGrad = ctx.createLinearGradient(startX, 0, startX + totalW, 0);
    lineGrad.addColorStop(0, 'rgba(54, 241, 255, 0)');
    lineGrad.addColorStop(0.2, c1);
    lineGrad.addColorStop(0.5, '#ffffff');
    lineGrad.addColorStop(0.8, c3);
    lineGrad.addColorStop(1, 'rgba(255, 77, 158, 0)');
    ctx.fillStyle = lineGrad;
    ctx.globalAlpha = 0.35 + this.beatPulse * 0.45 * config.bassGlow;
    ctx.fillRect(startX, baseY - 0.5, totalW, 1.5);
    ctx.restore();

    ctx.save();
    ctx.fillStyle = grad;
    if (config.bassGlow > 0.05) {
      ctx.shadowColor = c2;
      ctx.shadowBlur = 12 + (bass + this.beatPulse * 0.6) * config.bassGlow * 24;
    }

    for (let i = 0; i < this.barCount; i++) {
      const edgeNorm = Math.sin((i / (this.barCount - 1)) * Math.PI);
      const env = 0.24 + 0.76 * Math.pow(edgeNorm, 0.5);
      const val = this.smooth[i] * env;
      const barH = Math.max(3, val * maxBarH);
      const x = startX + i * step + (step - barW) * 0.5;
      const y = baseY - barH;

      this.roundRect(ctx, x, y, barW, barH, barW * 0.5);
      ctx.fill();

      if (beatTriggered && val > 0.48 && Math.random() < 0.28) {
        this.spawnSpark(x + barW * 0.5, y - 4, i < this.barCount * 0.5 ? c1 : c3, 1.0);
      }
    }
    ctx.restore();

    // Floating peak-hold dots
    ctx.save();
    ctx.fillStyle = 'rgba(255, 255, 255, 0.95)';
    for (let i = 0; i < this.barCount; i++) {
      const edgeNorm = Math.sin((i / (this.barCount - 1)) * Math.PI);
      const env = 0.24 + 0.76 * Math.pow(edgeNorm, 0.5);
      const peakH = Math.max(5, this.peaks[i] * env * maxBarH);
      const cx = startX + i * step + step * 0.5;
      const cy = baseY - peakH - 8;
      ctx.beginPath();
      ctx.arc(cx, cy, Math.max(1.3, barW * 0.24), 0, Math.PI * 2);
      ctx.fill();
    }
    ctx.restore();

    // Mirror reflection
    ctx.save();
    const reflGrad = ctx.createLinearGradient(0, baseY + 2, 0, baseY + maxBarH * 0.55);
    reflGrad.addColorStop(0, `${c1}55`);
    reflGrad.addColorStop(0.45, `${c2}1c`);
    reflGrad.addColorStop(1, 'rgba(0, 0, 0, 0)');
    ctx.fillStyle = reflGrad;
    for (let i = 0; i < this.barCount; i++) {
      const edgeNorm = Math.sin((i / (this.barCount - 1)) * Math.PI);
      const env = 0.24 + 0.76 * Math.pow(edgeNorm, 0.5);
      const barH = Math.max(2, this.smooth[i] * env * maxBarH * 0.52);
      const x = startX + i * step + (step - barW) * 0.5;
      this.roundRect(ctx, x, baseY + 4, barW, barH, barW * 0.5);
      ctx.fill();
    }
    ctx.restore();
  }

  private renderRadial(
    ctx: CanvasRenderingContext2D,
    w: number,
    h: number,
    config: AuraConfig,
    palette: [string, string, string],
    dt: number,
    bass: number,
    beatTriggered: boolean,
  ) {
    const [c1, c2, c3] = palette;
    const cx = w * 0.5;
    const cy = h * 0.5;
    const minDim = Math.min(w, h);
    const baseR = minDim * 0.115 * (1 + this.beatPulse * 0.06 * config.bassGlow);
    const maxRay = minDim * 0.21;

    this.coreAngle += dt * (0.35 + bass * 0.65);

    const rays = 96;
    ctx.save();
    ctx.translate(cx, cy);
    ctx.lineCap = 'round';
    ctx.lineWidth = Math.max(2.2, minDim * 0.003);
    if (config.bassGlow > 0.05) {
      ctx.shadowColor = c2;
      ctx.shadowBlur = 10 + (bass + this.beatPulse * 0.6) * config.bassGlow * 22;
    }

    for (let i = 0; i < rays; i++) {
      const angle = (i / rays) * Math.PI * 2 - Math.PI / 2 + this.coreAngle * 0.12;
      const half = rays / 2;
      const dist = i < half ? i : rays - 1 - i;
      const idx = Math.min(this.barCount - 1, Math.floor((dist / half) * (this.barCount * 0.88)));
      const val = this.smooth[idx];
      const outerLen = 8 + val * maxRay;
      const innerLen = 4 + val * maxRay * 0.22;

      const t = i / rays;
      ctx.strokeStyle = t < 0.33 ? c1 : t < 0.67 ? c2 : c3;

      const cos = Math.cos(angle);
      const sin = Math.sin(angle);
      ctx.beginPath();
      ctx.moveTo(cos * (baseR - innerLen), sin * (baseR - innerLen));
      ctx.lineTo(cos * (baseR + outerLen), sin * (baseR + outerLen));
      ctx.stroke();

      if (beatTriggered && val > 0.52 && Math.random() < 0.18) {
        this.spawnSpark(
          cx + cos * (baseR + outerLen),
          cy + sin * (baseR + outerLen),
          t < 0.5 ? c1 : c3,
          0.9,
        );
      }
    }
    ctx.restore();

    ctx.save();
    ctx.strokeStyle = '#ffffff';
    ctx.lineWidth = 1.6;
    ctx.globalAlpha = 0.55 + this.beatPulse * 0.45;
    ctx.beginPath();
    ctx.arc(cx, cy, baseR, 0, Math.PI * 2);
    ctx.stroke();

    const discGrad = ctx.createRadialGradient(cx, cy, 2, cx, cy, baseR * 0.82);
    discGrad.addColorStop(0, 'rgba(20, 26, 48, 0.85)');
    discGrad.addColorStop(1, 'rgba(6, 8, 18, 0.92)');
    ctx.fillStyle = discGrad;
    ctx.beginPath();
    ctx.arc(cx, cy, baseR * 0.82, 0, Math.PI * 2);
    ctx.fill();
    ctx.restore();
  }

  private renderWave(
    ctx: CanvasRenderingContext2D,
    w: number,
    h: number,
    config: AuraConfig,
    palette: [string, string, string],
    t: number,
    bass: number,
    beatTriggered: boolean,
  ) {
    const [c1, c2, c3] = palette;
    const layers = [
      { color: '#ffffff', yOff: 0, amp: 1.08, phase: 0, width: 2.2, alpha: 0.9 },
      { color: c1, yOff: 0, amp: 1.0, phase: 0.25, width: 3.6, alpha: 0.88 },
      { color: c2, yOff: 8, amp: 0.78, phase: 1.5, width: 2.8, alpha: 0.68 },
      { color: c3, yOff: -8, amp: 0.62, phase: 2.9, width: 2.4, alpha: 0.55 },
    ];

    const baseY = h * 0.56;
    const maxAmp = h * 0.22;

    ctx.save();
    ctx.globalCompositeOperation = 'lighter';

    for (const layer of layers) {
      ctx.save();
      ctx.strokeStyle = layer.color;
      ctx.lineWidth = layer.width;
      ctx.globalAlpha = config.opacity * layer.alpha;
      if (config.bassGlow > 0.05) {
        ctx.shadowColor = layer.color;
        ctx.shadowBlur = 14 + (bass + this.beatPulse * 0.5) * config.bassGlow * 26;
      }

      ctx.beginPath();
      const pts = this.barCount;
      for (let i = 0; i < pts; i++) {
        const nx = i / (pts - 1);
        const x = w * 0.04 + nx * w * 0.92;
        const env = Math.sin(nx * Math.PI);
        const energy = this.smooth[i];
        const osc = Math.sin(nx * 12 + t * 3.4 + layer.phase);
        const y = baseY + layer.yOff - energy * maxAmp * layer.amp * env * (0.55 + 0.45 * osc);

        if (i === 0) ctx.moveTo(x, y);
        else {
          const prevX = w * 0.04 + ((i - 1) / (pts - 1)) * w * 0.92;
          ctx.quadraticCurveTo(prevX, y, (prevX + x) * 0.5, y);
        }

        if (beatTriggered && layer.width === 3.6 && energy > 0.5 && Math.random() < 0.2) {
          this.spawnSpark(x, y, c1, 0.9);
        }
      }
      ctx.stroke();
      ctx.restore();
    }

    ctx.restore();
  }

  /** NEW: 3D-projected swirling constellation galaxy particles reacting to audio */
  private renderGalaxy(
    ctx: CanvasRenderingContext2D,
    w: number,
    h: number,
    config: AuraConfig,
    palette: [string, string, string],
    dt: number,
    bass: number,
    beatTriggered: boolean,
  ) {
    const cx = w * 0.5;
    const cy = h * 0.5;
    const scale = Math.min(w, h);
    const pts: { x: number; y: number; color: string; r: number; energy: number }[] = [];

    for (const node of this.galaxy) {
      const energy = this.smooth[node.band];
      node.angle += dt * node.speed * (0.65 + bass * 2.2 + energy * 1.4);
      const r = scale * node.radius * (1 + bass * 0.32 * config.bassGlow + energy * 0.16);
      const x = cx + Math.cos(node.angle) * r * 1.25;
      const y = cy + Math.sin(node.angle) * r * node.tilt;
      pts.push({
        x,
        y,
        color: palette[node.colorIdx],
        r: node.size * (0.75 + energy * 1.65 + this.beatPulse * 0.45),
        energy,
      });
    }

    ctx.save();
    ctx.globalCompositeOperation = 'lighter';

    // Constellation energy filaments between nearby bright particles
    const maxDistSq = (scale * 0.115) ** 2;
    ctx.lineWidth = 1.0;
    for (let i = 0; i < pts.length; i++) {
      const a = pts[i];
      for (let j = i + 1; j < Math.min(i + 22, pts.length); j++) {
        const b = pts[j];
        const dx = a.x - b.x;
        const dy = a.y - b.y;
        const dSq = dx * dx + dy * dy;
        if (dSq < maxDistSq) {
          const alpha = (1 - dSq / maxDistSq) * (0.14 + (a.energy + b.energy) * 0.35);
          ctx.strokeStyle = a.color;
          ctx.globalAlpha = Math.min(0.65, alpha);
          ctx.beginPath();
          ctx.moveTo(a.x, a.y);
          ctx.lineTo(b.x, b.y);
          ctx.stroke();
        }
      }
    }

    // Glowing star nodes
    for (const p of pts) {
      ctx.globalAlpha = Math.min(1, 0.45 + p.energy * 0.7);
      ctx.fillStyle = p.color;
      ctx.beginPath();
      ctx.arc(p.x, p.y, p.r, 0, Math.PI * 2);
      ctx.fill();

      if (beatTriggered && p.energy > 0.62 && Math.random() < 0.08) {
        this.spawnSpark(p.x, p.y, '#ffffff', 0.75);
      }
    }

    // Central galaxy luminous core
    const coreR = scale * (0.09 + bass * 0.08 * config.bassGlow);
    const coreGrad = ctx.createRadialGradient(cx, cy, 2, cx, cy, coreR);
    coreGrad.addColorStop(0, '#ffffffcc');
    coreGrad.addColorStop(0.35, `${palette[0]}88`);
    coreGrad.addColorStop(0.7, `${palette[2]}22`);
    coreGrad.addColorStop(1, 'rgba(0,0,0,0)');
    ctx.globalAlpha = 0.75 + this.beatPulse * 0.25;
    ctx.fillStyle = coreGrad;
    ctx.beginPath();
    ctx.arc(cx, cy, coreR, 0, Math.PI * 2);
    ctx.fill();

    ctx.restore();
  }

  /** NEW: Symmetrical center-out neon pulse wings with beat chromatic split */
  private renderMirror(
    ctx: CanvasRenderingContext2D,
    w: number,
    h: number,
    config: AuraConfig,
    palette: [string, string, string],
    bass: number,
    beatTriggered: boolean,
  ) {
    const [c1, c2, c3] = palette;
    const midY = h * 0.54;
    const halfCount = 48;
    const totalW = Math.min(w * 0.86, 1520);
    const startX = (w - totalW) * 0.5;
    const step = totalW / (halfCount * 2);
    const barW = Math.max(2.2, step * 0.52);
    const maxH = h * 0.24;

    const grad = ctx.createLinearGradient(startX, 0, startX + totalW, 0);
    grad.addColorStop(0, c3);
    grad.addColorStop(0.25, c2);
    grad.addColorStop(0.5, c1);
    grad.addColorStop(0.75, c2);
    grad.addColorStop(1, c3);

    ctx.save();
    ctx.globalCompositeOperation = 'lighter';

    // Chromatic ghost echo on beat hits
    const split = this.beatPulse * 4.5 * config.bassGlow;
    if (split > 0.6) {
      ctx.globalAlpha = 0.25 * this.beatPulse;
      ctx.fillStyle = c3;
      for (let side of [-1, 1]) {
        for (let i = 0; i < halfCount; i++) {
          const val = this.smooth[Math.min(this.barCount - 1, i * 2)];
          const env = 1 - Math.pow(i / halfCount, 1.45) * 0.75;
          const bh = Math.max(3, val * env * maxH);
          const cx = w * 0.5 + side * (i + 0.5) * step + split;
          this.roundRect(ctx, cx - barW * 0.5, midY - bh, barW, bh * 2, barW * 0.5);
          ctx.fill();
        }
      }
    }

    // Main symmetrical wings (up & down from center spine)
    ctx.globalAlpha = config.opacity;
    ctx.fillStyle = grad;
    if (config.bassGlow > 0.05) {
      ctx.shadowColor = c1;
      ctx.shadowBlur = 12 + (bass + this.beatPulse * 0.6) * config.bassGlow * 22;
    }

    for (let side of [-1, 1]) {
      for (let i = 0; i < halfCount; i++) {
        const val = this.smooth[Math.min(this.barCount - 1, i * 2)];
        const env = 1 - Math.pow(i / halfCount, 1.45) * 0.75;
        const bh = Math.max(3, val * env * maxH);
        const cx = w * 0.5 + side * (i + 0.5) * step;
        this.roundRect(ctx, cx - barW * 0.5, midY - bh, barW, bh * 2, barW * 0.5);
        ctx.fill();

        if (beatTriggered && val > 0.5 && Math.random() < 0.22) {
          this.spawnSpark(cx, midY - bh - 4, c1, 0.9);
        }
      }
    }

    // Razor-sharp white center laser spine
    ctx.shadowBlur = 10;
    ctx.shadowColor = '#ffffff';
    ctx.fillStyle = 'rgba(255, 255, 255, 0.85)';
    ctx.fillRect(startX, midY - 1, totalW, 2);

    ctx.restore();
  }

  /** NEW: 3D tilted holographic gyroscope audio rings (low/mid/high orbital planes) */
  private renderOrbit(
    ctx: CanvasRenderingContext2D,
    w: number,
    h: number,
    config: AuraConfig,
    palette: [string, string, string],
    t: number,
    bass: number,
    mid: number,
    treble: number,
  ) {
    const cx = w * 0.5;
    const cy = h * 0.5;
    const minDim = Math.min(w, h);

    const rings = [
      { r: minDim * 0.26, tiltX: 0.62, rotZ: t * 0.35, color: palette[0], bandOff: 0, energy: bass, width: 3.0 },
      { r: minDim * 0.21, tiltX: 0.48, rotZ: -t * 0.52 + 1.1, color: palette[1], bandOff: 22, energy: mid, width: 2.5 },
      { r: minDim * 0.16, tiltX: 0.74, rotZ: t * 0.74 + 2.3, color: palette[2], bandOff: 46, energy: treble, width: 2.2 },
    ];

    ctx.save();
    ctx.globalCompositeOperation = 'lighter';

    for (const ring of rings) {
      ctx.save();
      ctx.translate(cx, cy);
      ctx.rotate(ring.rotZ);
      ctx.strokeStyle = ring.color;
      ctx.lineWidth = ring.width;
      if (config.bassGlow > 0.05) {
        ctx.shadowColor = ring.color;
        ctx.shadowBlur = 14 + (ring.energy + this.beatPulse * 0.5) * config.bassGlow * 24;
      }

      const segs = 96;
      ctx.beginPath();
      for (let i = 0; i <= segs; i++) {
        const theta = (i / segs) * Math.PI * 2;
        const sym = i <= segs / 2 ? i : segs - i;
        const bIdx = Math.min(this.barCount - 1, ring.bandOff + Math.floor((sym / (segs / 2)) * 28));
        const disp = this.smooth[bIdx] * minDim * 0.068;
        const rad = ring.r * (1 + this.beatPulse * 0.04 * config.bassGlow) + disp;
        const x = Math.cos(theta) * rad;
        const y = Math.sin(theta) * rad * ring.tiltX;
        if (i === 0) ctx.moveTo(x, y);
        else ctx.lineTo(x, y);
      }
      ctx.closePath();
      ctx.stroke();
      ctx.restore();
    }

    // Glowing holographic core orb
    const orbR = minDim * (0.045 + bass * 0.04 * config.bassGlow);
    const orb = ctx.createRadialGradient(cx, cy, 2, cx, cy, orbR * 2.2);
    orb.addColorStop(0, '#ffffff');
    orb.addColorStop(0.35, `${palette[0]}cc`);
    orb.addColorStop(0.7, `${palette[1]}33`);
    orb.addColorStop(1, 'rgba(0,0,0,0)');
    ctx.fillStyle = orb;
    ctx.beginPath();
    ctx.arc(cx, cy, orbR * 2.2, 0, Math.PI * 2);
    ctx.fill();

    ctx.restore();
  }

  private roundRect(
    ctx: CanvasRenderingContext2D,
    x: number,
    y: number,
    w: number,
    h: number,
    r: number,
  ) {
    const radius = Math.min(r, w * 0.5, h * 0.5);
    ctx.beginPath();
    ctx.moveTo(x + radius, y);
    ctx.lineTo(x + w - radius, y);
    ctx.quadraticCurveTo(x + w, y, x + w, y + radius);
    ctx.lineTo(x + w, y + h - radius);
    ctx.quadraticCurveTo(x + w, y + h, x + w - radius, y + h);
    ctx.lineTo(x + radius, y + h);
    ctx.quadraticCurveTo(x, y + h, x, y + h - radius);
    ctx.lineTo(x, y + radius);
    ctx.quadraticCurveTo(x, y, x + radius, y);
    ctx.closePath();
  }
}
