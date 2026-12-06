import type { WallpaperPreset } from '../shared/types';

interface Star {
  x: number;
  y: number;
  r: number;
  phase: number;
  speed: number;
}

interface DustParticle {
  x: number;
  y: number;
  r: number;
  vx: number;
  vy: number;
  alpha: number;
}

/**
 * Renders subtle, Retina-crisp bass-reactive atmospheric effects
 * (horizon bloom, twinkling stars, floating golden bokeh) on top of the HD wallpaper image.
 */
export class WallpaperBackground {
  private stars: Star[] = [];
  private dust: DustParticle[] = [];

  constructor() {
    for (let i = 0; i < 65; i++) {
      this.stars.push({
        x: Math.random(),
        y: Math.random() * 0.48,
        r: 0.5 + Math.random() * 1.2,
        phase: Math.random() * Math.PI * 2,
        speed: 0.7 + Math.random() * 1.6,
      });
    }
    for (let i = 0; i < 55; i++) {
      this.dust.push({
        x: Math.random(),
        y: Math.random(),
        r: 0.9 + Math.random() * 2.2,
        vx: (Math.random() - 0.5) * 0.00016,
        vy: -0.00014 - Math.random() * 0.0003,
        alpha: 0.14 + Math.random() * 0.45,
      });
    }
  }

  public render(
    ctx: CanvasRenderingContext2D,
    w: number,
    h: number,
    preset: WallpaperPreset,
    timeSec: number,
    bass: number,
    bassGlow: number,
  ) {
    ctx.clearRect(0, 0, w, h);
    if (preset === 'transparent' || preset === 'custom') {
      return;
    }

    if (preset === 'alpine') {
      // Subtle bass-reactive violet-cyan horizon glow + gentle star twinkle
      if (bassGlow > 0.02 && bass > 0.01) {
        const horizonY = h * 0.57;
        const pulse = 1 + bass * bassGlow * 0.35;
        const bloom = ctx.createRadialGradient(
          w * 0.5,
          horizonY,
          10,
          w * 0.5,
          horizonY,
          w * 0.4 * pulse,
        );
        bloom.addColorStop(0, `rgba(142, 168, 255, ${(bass * bassGlow * 0.24).toFixed(3)})`);
        bloom.addColorStop(1, 'rgba(10, 18, 42, 0)');
        ctx.fillStyle = bloom;
        ctx.fillRect(0, 0, w, h);
      }
      for (const s of this.stars) {
        const a = 0.14 + 0.42 * (0.5 + 0.5 * Math.sin(timeSec * s.speed + s.phase));
        ctx.fillStyle = `rgba(228, 238, 255, ${a.toFixed(3)})`;
        ctx.beginPath();
        ctx.arc(s.x * w, s.y * h, s.r, 0, Math.PI * 2);
        ctx.fill();
      }
    } else if (preset === 'amber') {
      // Floating golden dust bokeh particles reacting to bass
      const speedBoost = 1 + bass * bassGlow * 2.2;
      for (const p of this.dust) {
        p.x = (p.x + p.vx * speedBoost + 1) % 1;
        p.y = (p.y + p.vy * speedBoost + 1) % 1;
        const shimmer = 0.65 + 0.35 * Math.sin(timeSec * 1.8 + p.x * 20);
        ctx.fillStyle = `rgba(255, 212, 142, ${(p.alpha * shimmer).toFixed(3)})`;
        ctx.beginPath();
        ctx.arc(p.x * w, p.y * h, p.r * (1 + bass * bassGlow * 0.35), 0, Math.PI * 2);
        ctx.fill();
      }
    } else if (preset === 'aurora') {
      // Subtle emerald-cyan bass shimmer across upper sky
      if (bassGlow > 0.02 && bass > 0.01) {
        const glow = ctx.createRadialGradient(w * 0.5, h * 0.32, 20, w * 0.5, h * 0.32, w * 0.5);
        glow.addColorStop(0, `rgba(52, 245, 197, ${(bass * bassGlow * 0.18).toFixed(3)})`);
        glow.addColorStop(1, 'rgba(0, 0, 0, 0)');
        ctx.fillStyle = glow;
        ctx.fillRect(0, 0, w, h * 0.75);
      }
    }
  }
}
