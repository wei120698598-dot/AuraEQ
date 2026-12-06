import type { AuraConfig, LyricStyle } from '../shared/types';
import type { AudioFrameMetrics } from './visualizers';

interface TextParticle {
  x: number;
  y: number;
  vx: number;
  vy: number;
  tx: number;
  ty: number;
  size: number;
  colorIdx: number;
  alpha: number;
  active: boolean;
}

interface MeteorSpark {
  x: number;
  y: number;
  vx: number;
  vy: number;
  life: number;
  size: number;
  color: string;
}

/**
 * High-impact Canvas 2D Creative Lyric FX Engine:
 * - `particle`: Samples lyric glyph pixels into ~1400 glowing neon particles that swarm
 *               from the previous sentence into the new sentence and burst on bass beats!
 * - `wavetext`: Every character rides directly on top of the live FFT spectrum wave with
 *               glowing neon trails!
 * - `meteor`:   Lyrics streak across the desktop sky like luminous comets with starlight tails!
 */
export class CreativeLyricEngine {
  private particles: TextParticle[] = [];
  private meteorSparks: MeteorSpark[] = [];
  private offscreen: HTMLCanvasElement;
  private offCtx: CanvasRenderingContext2D;

  private currentText = '';
  private prevText = '';
  private songTitle = '';
  private lineAge = 0;
  private lastW = 0;
  private lastH = 0;

  constructor() {
    this.offscreen = document.createElement('canvas');
    this.offCtx = this.offscreen.getContext('2d', { willReadFrequently: true })!;
  }

  public isCanvasMode(style: LyricStyle | string): boolean {
    return style === 'particle' || style === 'wavetext' || style === 'meteor';
  }

  public setLyric(text: string, prev: string, song: string, w: number, h: number, style: LyricStyle) {
    const clean = text.trim();
    this.songTitle = song.trim();
    if (clean === this.currentText && w === this.lastW && h === this.lastH) return;

    if (clean !== this.currentText) {
      if (this.currentText) this.prevText = this.currentText;
      this.currentText = clean;
      this.lineAge = 0;
    } else if (prev) {
      this.prevText = prev;
    }

    this.lastW = w;
    this.lastH = h;

    if (style === 'particle') {
      this.rebuildParticleTargets(clean, w, h);
    } else if (style === 'meteor' && clean.length > 0) {
      this.spawnMeteorBurst(w * 0.5, h * 0.24);
    }
  }

  public onResize(w: number, h: number, style: LyricStyle) {
    if (w === this.lastW && h === this.lastH) return;
    this.lastW = w;
    this.lastH = h;
    if (style === 'particle' && this.currentText) {
      this.rebuildParticleTargets(this.currentText, w, h);
    }
  }

  private rebuildParticleTargets(text: string, w: number, h: number) {
    if (!text || w < 100 || h < 100) {
      for (const p of this.particles) p.active = false;
      return;
    }

    const boxW = Math.min(Math.floor(w * 0.84), 1280);
    const boxH = 140;
    this.offscreen.width = boxW;
    this.offscreen.height = boxH;
    const octx = this.offCtx;
    octx.clearRect(0, 0, boxW, boxH);

    // Auto-fit font size so long Chinese/English lines always fit cleanly
    let fontSize = Math.min(68, Math.max(34, Math.floor(w * 0.042)));
    octx.font = `800 ${fontSize}px -apple-system, BlinkMacSystemFont, "SF Pro Display", "PingFang SC", sans-serif`;
    while (octx.measureText(text).width > boxW * 0.92 && fontSize > 24) {
      fontSize -= 3;
      octx.font = `800 ${fontSize}px -apple-system, BlinkMacSystemFont, "SF Pro Display", "PingFang SC", sans-serif`;
    }

    octx.fillStyle = '#ffffff';
    octx.textAlign = 'center';
    octx.textBaseline = 'middle';
    octx.fillText(text, boxW * 0.5, boxH * 0.5);

    const img = octx.getImageData(0, 0, boxW, boxH).data;
    const targets: { x: number; y: number }[] = [];

    // Adaptive pixel stride to target ~900..1450 crisp particles
    const step = fontSize > 48 ? 3 : 2;
    const originX = (w - boxW) * 0.5;
    const originY = h * 0.22 - boxH * 0.5;

    for (let y = 0; y < boxH; y += step) {
      for (let x = 0; x < boxW; x += step) {
        const a = img[(y * boxW + x) * 4 + 3];
        if (a > 125) {
          targets.push({ x: originX + x, y: originY + y });
        }
      }
    }

    // Cap at 1500 particles for silky 60fps
    const maxP = 1500;
    let sampled = targets;
    if (targets.length > maxP) {
      const skip = targets.length / maxP;
      sampled = [];
      for (let i = 0; i < maxP; i++) {
        sampled.push(targets[Math.floor(i * skip)]);
      }
    }

    // Reuse existing particles so they magnetically morph from the previous lyric!
    for (let i = 0; i < sampled.length; i++) {
      const t = sampled[i];
      if (i < this.particles.length) {
        const p = this.particles[i];
        p.tx = t.x;
        p.ty = t.y;
        p.active = true;
        // Give a little swirl impulse on morph
        p.vx += (Math.random() - 0.5) * 260;
        p.vy += (Math.random() - 0.5) * 180;
      } else {
        this.particles.push({
          x: w * 0.5 + (Math.random() - 0.5) * w * 0.5,
          y: originY + boxH * 0.5 + (Math.random() - 0.5) * 140,
          vx: (Math.random() - 0.5) * 160,
          vy: (Math.random() - 0.5) * 160,
          tx: t.x,
          ty: t.y,
          size: 1.5 + Math.random() * 1.1,
          colorIdx: i % 3,
          alpha: 0.85 + Math.random() * 0.15,
          active: true,
        });
      }
    }

    for (let i = sampled.length; i < this.particles.length; i++) {
      this.particles[i].active = false;
      this.particles[i].vx += (Math.random() - 0.5) * 180;
      this.particles[i].vy -= 40 + Math.random() * 120;
    }
  }

  private spawnMeteorBurst(cx: number, cy: number) {
    for (let i = 0; i < 38; i++) {
      const ang = Math.random() * Math.PI * 2;
      const spd = 45 + Math.random() * 220;
      this.meteorSparks.push({
        x: cx + (Math.random() - 0.5) * 240,
        y: cy + (Math.random() - 0.5) * 30,
        vx: Math.cos(ang) * spd,
        vy: Math.sin(ang) * spd * 0.5,
        life: 1.0,
        size: 1.4 + Math.random() * 2.2,
        color: i % 2 === 0 ? '#ffffff' : '#5ef2e6',
      });
    }
  }

  public render(
    ctx: CanvasRenderingContext2D,
    w: number,
    h: number,
    bands: Uint8Array,
    config: AuraConfig,
    palette: [string, string, string],
    metrics: AudioFrameMetrics,
    dt: number,
    timeSec: number,
  ) {
    if (!config.showLyrics || !config.enabled) return;
    const style = config.lyricStyle;
    if (!this.isCanvasMode(style)) return;

    this.lineAge += dt;

    if (style === 'particle') {
      this.renderParticleLyrics(ctx, w, h, palette, metrics, config.bassGlow, dt);
    } else if (style === 'wavetext') {
      this.renderWaveTextLyrics(ctx, w, h, bands, palette, metrics, config.bassGlow, timeSec);
    } else if (style === 'meteor') {
      this.renderMeteorLyrics(ctx, w, h, palette, metrics, config.bassGlow, dt);
    }
  }

  private renderParticleLyrics(
    ctx: CanvasRenderingContext2D,
    w: number,
    h: number,
    palette: [string, string, string],
    metrics: AudioFrameMetrics,
    glow: number,
    dt: number,
  ) {
    const cx = w * 0.5;
    const cy = h * 0.22;
    const beatKick = metrics.beat > 0.72 ? metrics.beat * glow : 0;

    ctx.save();
    ctx.globalCompositeOperation = 'lighter';

    for (let i = this.particles.length - 1; i >= 0; i--) {
      const p = this.particles[i];
      if (p.active) {
        // Spring force pulling particle cleanly into its glyph pixel
        const dx = p.tx - p.x;
        const dy = p.ty - p.y;
        p.vx += dx * 28.0 * dt;
        p.vy += dy * 28.0 * dt;

        // Beat explosion shockwave ripple!
        if (beatKick > 0.1) {
          const rx = p.x - cx;
          const ry = p.y - cy;
          const dist = Math.hypot(rx, ry) + 1;
          const push = beatKick * 240 * dt;
          p.vx += (rx / dist) * push + (Math.random() - 0.5) * push * 0.6;
          p.vy += (ry / dist) * push + (Math.random() - 0.5) * push * 0.6;
        }

        // Crisp damping
        const damp = Math.pow(0.015, dt);
        p.vx *= damp;
        p.vy *= damp;
        p.x += p.vx * dt;
        p.y += p.vy * dt;

        ctx.fillStyle = p.colorIdx === 0 ? '#ffffff' : palette[p.colorIdx];
        ctx.globalAlpha = p.alpha * (0.85 + metrics.beat * 0.15);
        ctx.fillRect(p.x, p.y, p.size, p.size);
      } else {
        // Inactive particles drift away as dissolving stardust
        p.x += p.vx * dt;
        p.y += p.vy * dt;
        p.alpha -= dt * 1.4;
        if (p.alpha <= 0.02) {
          this.particles.splice(i, 1);
          continue;
        }
        ctx.fillStyle = palette[p.colorIdx];
        ctx.globalAlpha = p.alpha * 0.6;
        ctx.fillRect(p.x, p.y, p.size, p.size);
      }
    }

    // Subtle song badge above particles
    if (this.songTitle && this.currentText) {
      ctx.globalCompositeOperation = 'source-over';
      ctx.font = '600 13px -apple-system, BlinkMacSystemFont, "SF Pro Display", sans-serif';
      ctx.fillStyle = 'rgba(220, 236, 255, 0.68)';
      ctx.textAlign = 'center';
      ctx.fillText(`✦  ${this.songTitle}  ✦`, cx, cy - 68);
    }

    ctx.restore();
  }

  private renderWaveTextLyrics(
    ctx: CanvasRenderingContext2D,
    w: number,
    h: number,
    bands: Uint8Array,
    palette: [string, string, string],
    metrics: AudioFrameMetrics,
    glow: number,
    t: number,
  ) {
    if (!this.currentText) return;
    const chars = Array.from(this.currentText);
    if (chars.length === 0) return;

    const baseY = h * 0.25;
    let fontSize = Math.min(54, Math.max(26, Math.floor(w * 0.036)));
    ctx.save();
    ctx.font = `800 ${fontSize}px -apple-system, BlinkMacSystemFont, "SF Pro Display", "PingFang SC", sans-serif`;

    // Fit width gracefully
    const maxLineW = w * 0.84;
    let totalW = ctx.measureText(this.currentText).width + chars.length * 4;
    while (totalW > maxLineW && fontSize > 20) {
      fontSize -= 2;
      ctx.font = `800 ${fontSize}px -apple-system, BlinkMacSystemFont, "SF Pro Display", "PingFang SC", sans-serif`;
      totalW = ctx.measureText(this.currentText).width + chars.length * 4;
    }

    let cursorX = (w - totalW) * 0.5;
    ctx.textAlign = 'center';
    ctx.textBaseline = 'middle';

    // Draw connecting neon wave ribbon beneath the surfing characters
    ctx.save();
    ctx.globalCompositeOperation = 'lighter';
    const grad = ctx.createLinearGradient(cursorX, 0, cursorX + totalW, 0);
    grad.addColorStop(0, palette[0]);
    grad.addColorStop(0.5, palette[1]);
    grad.addColorStop(1, palette[2]);
    ctx.strokeStyle = grad;
    ctx.lineWidth = 2.5;
    ctx.shadowColor = palette[0];
    ctx.shadowBlur = 14;
    ctx.beginPath();

    const charPositions: { ch: string; x: number; y: number; rot: number; scale: number; col: string }[] = [];

    for (let i = 0; i < chars.length; i++) {
      const ch = chars[i];
      const cw = ctx.measureText(ch).width + 4;
      const cx = cursorX + cw * 0.5;
      cursorX += cw;

      const bandIdx = Math.min(63, Math.floor((i / Math.max(1, chars.length - 1)) * 44) + 2);
      const energy = (bands[bandIdx] ?? 0) / 255;
      const waveY =
        Math.sin(t * 4.2 + i * 0.55) * (10 + metrics.bass * 18 * glow) -
        energy * (42 + glow * 26);
      const y = baseY + waveY;
      const rot = Math.cos(t * 4.2 + i * 0.55) * 0.14 * (0.5 + energy);
      const scale = 1 + energy * 0.28 + metrics.beat * 0.08;
      const ratio = i / Math.max(1, chars.length - 1);
      const col = ratio < 0.35 ? palette[0] : ratio < 0.7 ? '#ffffff' : palette[2];

      charPositions.push({ ch, x: cx, y, rot, scale, col });
      if (i === 0) ctx.moveTo(cx, y + fontSize * 0.62);
      else ctx.lineTo(cx, y + fontSize * 0.62);
    }
    ctx.stroke();
    ctx.restore();

    // Render each surfing character
    for (const item of charPositions) {
      ctx.save();
      ctx.translate(item.x, item.y);
      ctx.rotate(item.rot);
      ctx.scale(item.scale, item.scale);
      ctx.shadowColor = item.col;
      ctx.shadowBlur = 16 + metrics.beat * 16 * glow;
      ctx.fillStyle = '#ffffff';
      ctx.fillText(item.ch, 0, 0);
      ctx.restore();
    }

    ctx.restore();
  }

  private renderMeteorLyrics(
    ctx: CanvasRenderingContext2D,
    w: number,
    h: number,
    palette: [string, string, string],
    metrics: AudioFrameMetrics,
    glow: number,
    dt: number,
  ) {
    // Update meteor sparks
    ctx.save();
    ctx.globalCompositeOperation = 'lighter';
    for (let i = this.meteorSparks.length - 1; i >= 0; i--) {
      const s = this.meteorSparks[i];
      s.x += s.vx * dt;
      s.y += s.vy * dt;
      s.life -= dt * 1.35;
      if (s.life <= 0) {
        this.meteorSparks.splice(i, 1);
        continue;
      }
      ctx.globalAlpha = s.life * 0.9;
      ctx.fillStyle = s.color;
      ctx.beginPath();
      ctx.arc(s.x, s.y, s.size * s.life, 0, Math.PI * 2);
      ctx.fill();
    }
    ctx.restore();

    if (!this.currentText) return;

    // Fast comet entry (0..0.55s) decelerating smoothly to center
    const enterT = Math.min(1, this.lineAge / 0.55);
    const eased = 1 - Math.pow(1 - enterT, 4);
    const x = w * 0.5 + (1 - eased) * w * 0.42;
    const y = h * 0.24 - (1 - eased) * 55;

    ctx.save();
    const fontSize = Math.min(48, Math.max(26, Math.floor(w * 0.032)));
    ctx.font = `800 ${fontSize}px -apple-system, BlinkMacSystemFont, "SF Pro Display", "PingFang SC", sans-serif`;
    ctx.textAlign = 'center';
    ctx.textBaseline = 'middle';

    // Luminous comet light trail stretching behind the lyric
    const trailLen = 220 + (1 - eased) * 480 + metrics.bass * 180 * glow;
    const trailGrad = ctx.createLinearGradient(x - 60, y, x + trailLen, y - (1 - eased) * 30);
    trailGrad.addColorStop(0, `${palette[0]}aa`);
    trailGrad.addColorStop(0.35, `${palette[2]}44`);
    trailGrad.addColorStop(1, 'rgba(0,0,0,0)');
    ctx.globalCompositeOperation = 'lighter';
    ctx.fillStyle = trailGrad;
    ctx.beginPath();
    ctx.moveTo(x - 120, y - 3);
    ctx.lineTo(x + trailLen, y - 18);
    ctx.lineTo(x + trailLen, y + 18);
    ctx.lineTo(x - 120, y + 3);
    ctx.closePath();
    ctx.fill();

    // Main glowing meteor lyric
    ctx.globalCompositeOperation = 'source-over';
    ctx.translate(x, y);
    const beatScale = 1 + metrics.beat * 0.055 * glow;
    ctx.scale(beatScale, beatScale);
    ctx.shadowColor = palette[0];
    ctx.shadowBlur = 22 + metrics.beat * 20 * glow;
    ctx.fillStyle = '#ffffff';
    ctx.fillText(this.currentText, 0, 0);

    // Faint previous line drifting upward like fading stardust
    if (this.prevText && this.lineAge < 3.5) {
      ctx.shadowBlur = 6;
      ctx.font = `500 ${Math.floor(fontSize * 0.52)}px -apple-system, BlinkMacSystemFont, "PingFang SC", sans-serif`;
      ctx.fillStyle = `rgba(215, 232, 255, ${Math.max(0, 0.36 * (1 - this.lineAge / 3.5)).toFixed(3)})`;
      ctx.fillText(this.prevText, -this.lineAge * 14, -fontSize * 1.15 - this.lineAge * 6);
    }

    ctx.restore();
  }
}
