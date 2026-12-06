import AppKit
import CoreGraphics
import CoreText

private struct Spark {
    var x: CGFloat
    var y: CGFloat
    var vx: CGFloat
    var vy: CGFloat
    var life: CGFloat
    var maxLife: CGFloat
    var size: CGFloat
    var color: NSColor
}

private struct Shockwave {
    var x: CGFloat
    var y: CGFloat
    var radius: CGFloat
    var maxRadius: CGFloat
    var life: CGFloat
    var color: NSColor
}

private struct GalaxyNode {
    var angle: CGFloat
    var radius: CGFloat
    var speed: CGFloat
    var tilt: CGFloat
    var size: CGFloat
    var band: Int
    var colorIdx: Int
}

private struct LyricParticle {
    var x: CGFloat
    var y: CGFloat
    var vx: CGFloat
    var vy: CGFloat
    var tx: CGFloat
    var ty: CGFloat
    var size: CGFloat
    var colorIdx: Int
    var alpha: CGFloat
    var active: Bool
}

private struct AmbientMote {
    var x: CGFloat
    var y: CGFloat
    var vx: CGFloat
    var vy: CGFloat
    var size: CGFloat
    var age: CGFloat
    var maxAge: CGFloat
    var phase: CGFloat
    var colorIdx: Int
}

private struct ShootingStar {
    var x: CGFloat
    var y: CGFloat
    var vx: CGFloat
    var vy: CGFloat
    var tailLen: CGFloat
    var width: CGFloat
    var life: CGFloat
    var maxLife: CGFloat
    var color: NSColor
}

/// Pure native Retina CoreGraphics overlay rendering all 6 visualizers + 7 lyric engines at 60fps.
final class VisualizerOverlayView: NSView {
    private let barCount = 96
    private var smooth = [CGFloat](repeating: 0, count: 96)
    private var peaks = [CGFloat](repeating: 0, count: 96)
    private var peakVel = [CGFloat](repeating: 0, count: 96)

    private var sparks: [Spark] = []
    private var shockwaves: [Shockwave] = []
    private var galaxy: [GalaxyNode] = []
    private var lyricParticles: [LyricParticle] = []
    private var ambientMotes: [AmbientMote] = []
    private var shootingStars: [ShootingStar] = []
    private var energyAvg: Float = 0.22
    private var lastMeteorAt: CFTimeInterval = 0
    private var nextAmbientMeteorAt: CFTimeInterval = 0

    private var snap = AudioSnapshot()
    private var currentTime: CFTimeInterval = 0
    private var lastDt: CGFloat = 1.0 / 60.0
    private var coreAngle: CGFloat = 0

    // Lyric state
    private var lyricText = ""
    private var lyricPrev = ""
    private var lyricNext = ""
    private var lyricSong = ""
    private var lyricAge: CGFloat = 0
    private var lastParticleText = ""
    private var lastBoundsSize = CGSize.zero
    private var lyricsActive: Bool = true
    private var lyricFade: CGFloat = 1.0

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.isOpaque = false
        for i in 0..<140 {
            galaxy.append(GalaxyNode(
                angle: CGFloat.random(in: 0..<(CGFloat.pi * 2)),
                radius: 0.08 + pow(CGFloat.random(in: 0...1), 0.72) * 0.42,
                speed: CGFloat.random(in: 0.14...0.52) * (Double.random(in: 0...1) < 0.85 ? 1 : -1),
                tilt: CGFloat.random(in: 0.42...0.78),
                size: CGFloat.random(in: 1.4...3.6),
                band: Int.random(in: 0..<64),
                colorIdx: i % 3
            ))
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not implemented")
    }

    func setLyricsActive(_ active: Bool) {
        lyricsActive = active
    }

    func setLyric(text: String, prev: String, next: String, song: String) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        lyricSong = song.trimmingCharacters(in: .whitespacesAndNewlines)
        lyricNext = next.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean != lyricText {
            lyricPrev = prev.isEmpty ? lyricText : prev
            lyricText = clean
            lyricAge = 0
            if ConfigStore.shared.config.lyricStyle == .particle {
                rebuildLyricParticles()
            } else if ConfigStore.shared.config.lyricStyle == .meteor && !clean.isEmpty {
                spawnMeteorBurst()
            }
        }
    }

    func updateFrame(snapshot: AudioSnapshot, dt: Float, time: CFTimeInterval) {
        self.snap = snapshot
        self.lastDt = CGFloat(dt)
        self.currentTime = time
        self.lyricAge += CGFloat(dt)

        let cfg = ConfigStore.shared.config
        if cfg.lyricStyle == .particle && (lyricText != lastParticleText || bounds.size != lastBoundsSize) {
            rebuildLyricParticles()
        }

        // Upsample 64 -> 96 bars with snappy peak physics
        for i in 0..<barCount {
            let fIdx = Double(i) / Double(barCount - 1) * 63.0
            let i0 = Int(floor(fIdx))
            let i1 = min(63, i0 + 1)
            let frac = Float(fIdx - Double(i0))
            let val = CGFloat(snapshot.bands[i0] * (1 - frac) + snapshot.bands[i1] * frac) * CGFloat(snapshot.activeFade)
            smooth[i] = val
            if val >= peaks[i] {
                peaks[i] = val
                peakVel[i] = 0
            } else {
                peakVel[i] += CGFloat(dt) * 1.35
                peaks[i] = max(val, peaks[i] - peakVel[i] * CGFloat(dt))
            }
        }

        let w = bounds.width
        let h = bounds.height
        let pal = PaletteColors.resolve(preset: cfg.wallpaperPreset, theme: cfg.colorTheme)

        if snapshot.beatTriggered && cfg.bassGlow > 0.05 && snapshot.activeFade > 0.1 {
            let centered = (cfg.style == .radial || cfg.style == .galaxy || cfg.style == .orbit)
            shockwaves.append(Shockwave(
                x: w * 0.5,
                y: centered ? h * 0.5 : h * 0.56,
                radius: centered ? min(w, h) * 0.1 : 30,
                maxRadius: min(w, h) * 0.46,
                life: 1.0,
                color: pal.c1
            ))
            if shockwaves.count > 6 { shockwaves.removeFirst() }
        }

        // Smoothly fade lyrics out when built-in player pauses, and back in on resume
        let targetFade: CGFloat = lyricsActive ? 1.0 : 0.0
        lyricFade += (targetFade - lyricFade) * min(1.0, CGFloat(dt) * 6.5)

        // Advance physics
        updateSparks(dt: CGFloat(dt))
        updateShockwaves(dt: CGFloat(dt))
        updateAmbientMotes(dt: CGFloat(dt), w: w, h: h)
        updateShootingStars(dt: CGFloat(dt), w: w, h: h, snapshot: snapshot, cfg: cfg, pal: pal, time: time)
        if cfg.lyricStyle == .particle {
            updateLyricParticles(dt: CGFloat(dt), beat: CGFloat(snapshot.beat), glow: CGFloat(cfg.bassGlow))
        }

        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let cfg = ConfigStore.shared.config
        guard cfg.enabled else { return }

        let w = bounds.width
        let h = bounds.height
        let pal = PaletteColors.resolve(preset: cfg.wallpaperPreset, theme: cfg.colorTheme)

        // Subtle drifting stardust & chorus shooting stars across the whole sky
        if cfg.wallpaperPreset.shaderIndex >= 0 {
            drawAmbientMotes(ctx, pal: pal, treble: CGFloat(snap.treble))
            drawShootingStars(ctx)
        }

        // Draw visualizer when audio is active
        if snap.activeFade > 0.01 {
            ctx.saveGState()
            ctx.setAlpha(CGFloat(cfg.opacity) * CGFloat(snap.activeFade))
            drawShockwaves(ctx, glow: CGFloat(cfg.bassGlow))

            switch cfg.style {
            case .bars:
                drawBars(ctx, w: w, h: h, cfg: cfg, pal: pal)
            case .radial:
                drawRadial(ctx, w: w, h: h, cfg: cfg, pal: pal)
            case .wave:
                drawWave(ctx, w: w, h: h, cfg: cfg, pal: pal)
            case .galaxy:
                drawGalaxy(ctx, w: w, h: h, cfg: cfg, pal: pal)
            case .mirror:
                drawMirror(ctx, w: w, h: h, cfg: cfg, pal: pal)
            case .orbit:
                drawOrbit(ctx, w: w, h: h, cfg: cfg, pal: pal)
            }

            drawSparks(ctx)
            ctx.restoreGState()
        }

        // Draw Lyrics (smoothly hidden when built-in player is paused)
        if cfg.showLyrics && lyricFade > 0.01 && (!lyricText.isEmpty || !lyricParticles.isEmpty) {
            ctx.saveGState()
            ctx.setAlpha(lyricFade)
            drawLyrics(ctx, w: w, h: h, cfg: cfg, pal: pal)
            ctx.restoreGState()
        }
    }

    // MARK: - Particles & Shockwaves
    private func spawnSpark(x: CGFloat, y: CGFloat, color: NSColor, scale: CGFloat = 1) {
        guard sparks.count < 120 else { return }
        sparks.append(Spark(
            x: x, y: y,
            vx: CGFloat.random(in: -35...35) * scale,
            vy: -CGFloat.random(in: 55...180) * scale,
            life: 1.0,
            maxLife: CGFloat.random(in: 0.45...0.95),
            size: CGFloat.random(in: 1.4...3.2),
            color: color
        ))
    }

    private func spawnMeteorBurst() {
        let cx = bounds.width * 0.5
        let cy = bounds.height * 0.22
        for i in 0..<30 {
            let ang = CGFloat.random(in: 0..<(CGFloat.pi * 2))
            let spd = CGFloat.random(in: 50...210)
            sparks.append(Spark(
                x: cx + CGFloat.random(in: -180...180),
                y: cy + CGFloat.random(in: -20...20),
                vx: cos(ang) * spd,
                vy: sin(ang) * spd * 0.45,
                life: 1.0,
                maxLife: 0.75,
                size: CGFloat.random(in: 1.5...3.0),
                color: i % 2 == 0 ? .white : PaletteColors.hex(0x5EF2E6)
            ))
        }
    }

    private func updateSparks(dt: CGFloat) {
        for i in stride(from: sparks.count - 1, through: 0, by: -1) {
            sparks[i].x += sparks[i].vx * dt
            sparks[i].y += sparks[i].vy * dt
            sparks[i].vy += 120 * dt
            sparks[i].life -= dt / sparks[i].maxLife
            if sparks[i].life <= 0 { sparks.remove(at: i) }
        }
    }

    private func updateShockwaves(dt: CGFloat) {
        for i in stride(from: shockwaves.count - 1, through: 0, by: -1) {
            shockwaves[i].life -= dt * 1.45
            if shockwaves[i].life <= 0 { shockwaves.remove(at: i) }
        }
    }

    // MARK: - Random Drifting Stardust & Chorus Shooting Stars
    private func makeAmbientMote(w: CGFloat, h: CGFloat, randomAge: Bool) -> AmbientMote {
        let maxAge = CGFloat.random(in: 5.5...12.0)
        return AmbientMote(
            x: CGFloat.random(in: 0...max(1, w)),
            y: CGFloat.random(in: 0...max(1, h)),
            vx: CGFloat.random(in: -14...14),
            vy: CGFloat.random(in: -12...10),
            size: CGFloat.random(in: 1.0...2.4),
            age: randomAge ? CGFloat.random(in: 0...maxAge) : 0,
            maxAge: maxAge,
            phase: CGFloat.random(in: 0...(CGFloat.pi * 2)),
            colorIdx: Int.random(in: 0...2)
        )
    }

    private func updateAmbientMotes(dt: CGFloat, w: CGFloat, h: CGFloat) {
        guard w > 10, h > 10 else { return }
        let targetCount = 36
        if ambientMotes.count < targetCount {
            for _ in ambientMotes.count..<targetCount {
                ambientMotes.append(makeAmbientMote(w: w, h: h, randomAge: true))
            }
        }
        for i in 0..<ambientMotes.count {
            ambientMotes[i].age += dt
            let driftX = sin(CGFloat(currentTime) * 0.45 + ambientMotes[i].phase) * 6.0
            let driftY = cos(CGFloat(currentTime) * 0.35 + ambientMotes[i].phase) * 5.0
            ambientMotes[i].x += (ambientMotes[i].vx + driftX) * dt
            ambientMotes[i].y += (ambientMotes[i].vy + driftY) * dt

            if ambientMotes[i].age >= ambientMotes[i].maxAge ||
                ambientMotes[i].x < -20 || ambientMotes[i].x > w + 20 ||
                ambientMotes[i].y < -20 || ambientMotes[i].y > h + 20 {
                ambientMotes[i] = makeAmbientMote(w: w, h: h, randomAge: false)
            }
        }
    }

    private func drawAmbientMotes(_ ctx: CGContext, pal: PaletteColors, treble: CGFloat) {
        guard !ambientMotes.isEmpty else { return }
        ctx.saveGState()
        ctx.setBlendMode(.plusLighter)
        let cols: [NSColor] = [.white, pal.c1, pal.c2]
        for m in ambientMotes {
            let t = m.age / m.maxAge
            // Smooth fade-in and fade-out lifecycle
            let env = sin(min(1, max(0, t)) * .pi)
            let twinkle = 0.55 + 0.45 * sin(CGFloat(currentTime) * 2.2 + m.phase)
            let alpha = env * twinkle * (0.28 + treble * 0.25)
            guard alpha > 0.01 else { continue }
            let r = m.size * (0.85 + treble * 0.25)
            ctx.setFillColor(cols[m.colorIdx].withAlphaComponent(alpha).cgColor)
            ctx.fillEllipse(in: CGRect(x: m.x - r, y: m.y - r, width: r * 2, height: r * 2))
        }
        ctx.restoreGState()
    }

    private func spawnShootingStar(w: CGFloat, h: CGFloat, pal: PaletteColors, intense: Bool) {
        guard shootingStars.count < 5, w > 100, h > 100 else { return }
        let fromLeft = Bool.random()
        let startX = fromLeft ? CGFloat.random(in: w * 0.05...w * 0.65) : CGFloat.random(in: w * 0.35...w * 0.95)
        let startY = CGFloat.random(in: h * 0.02...h * 0.36)
        let angleDeg = fromLeft ? CGFloat.random(in: 18...38) : CGFloat.random(in: 142...162)
        let rad = angleDeg * .pi / 180.0
        let speed = CGFloat.random(in: intense ? 780...1180 : 580...880)
        let tint: NSColor = [NSColor.white, pal.c1, pal.c2].randomElement() ?? .white
        shootingStars.append(ShootingStar(
            x: startX,
            y: startY,
            vx: cos(rad) * speed,
            vy: sin(rad) * speed,
            tailLen: CGFloat.random(in: intense ? 140...240 : 100...175),
            width: intense ? CGFloat.random(in: 1.6...2.4) : CGFloat.random(in: 1.2...1.8),
            life: 1.0,
            maxLife: CGFloat.random(in: 0.65...1.1),
            color: tint
        ))
    }

    private func updateShootingStars(dt: CGFloat, w: CGFloat, h: CGFloat, snapshot: AudioSnapshot, cfg: AuraConfig, pal: PaletteColors, time: CFTimeInterval) {
        // Track rolling musical energy to detect chorus / climax peaks
        let energy = snapshot.bass * 0.55 + snapshot.mid * 0.45
        energyAvg = energyAvg * 0.985 + energy * 0.015

        if snapshot.activeFade > 0.25 {
            let isChorusClimax = energy > 0.44 && energy > energyAvg * 1.18 && (snapshot.beatTriggered || snapshot.beat > 0.78)
            if isChorusClimax && (time - lastMeteorAt) > 1.35 {
                lastMeteorAt = time
                spawnShootingStar(w: w, h: h, pal: pal, intense: true)
                if energy > 0.58 && Double.random(in: 0...1) < 0.45 {
                    spawnShootingStar(w: w, h: h, pal: pal, intense: true)
                }
            } else if nextAmbientMeteorAt == 0 {
                nextAmbientMeteorAt = time + Double.random(in: 6.0...12.0)
            } else if time >= nextAmbientMeteorAt {
                nextAmbientMeteorAt = time + Double.random(in: 9.0...16.0)
                if (time - lastMeteorAt) > 3.0 {
                    lastMeteorAt = time
                    spawnShootingStar(w: w, h: h, pal: pal, intense: false)
                }
            }
        }

        for i in stride(from: shootingStars.count - 1, through: 0, by: -1) {
            shootingStars[i].x += shootingStars[i].vx * dt
            shootingStars[i].y += shootingStars[i].vy * dt
            shootingStars[i].life -= dt / shootingStars[i].maxLife
            if shootingStars[i].life <= 0 {
                shootingStars.remove(at: i)
            }
        }
    }

    private func drawShootingStars(_ ctx: CGContext) {
        guard !shootingStars.isEmpty else { return }
        ctx.saveGState()
        ctx.setBlendMode(.plusLighter)
        let cs = CGColorSpaceCreateDeviceRGB()

        for s in shootingStars {
            let env = sin(min(1, max(0, 1 - s.life)) * .pi)
            guard env > 0.01 else { continue }
            let spd = max(1, hypot(s.vx, s.vy))
            let dx = s.vx / spd
            let dy = s.vy / spd
            let len = s.tailLen * (0.45 + 0.55 * env)
            let head = CGPoint(x: s.x, y: s.y)
            let tail = CGPoint(x: s.x - dx * len, y: s.y - dy * len)

            // Tapered luminous meteor streak
            let colors: [CGColor] = [
                NSColor.white.withAlphaComponent(0.92 * env).cgColor,
                s.color.withAlphaComponent(0.45 * env).cgColor,
                s.color.withAlphaComponent(0.0).cgColor
            ]
            if let grad = CGGradient(colorsSpace: cs, colors: colors as CFArray, locations: [0.0, 0.35, 1.0]) {
                ctx.saveGState()
                let perpX = -dy * s.width * 0.5
                let perpY = dx * s.width * 0.5
                ctx.beginPath()
                ctx.move(to: CGPoint(x: head.x + perpX, y: head.y + perpY))
                ctx.addLine(to: CGPoint(x: head.x - perpX, y: head.y - perpY))
                ctx.addLine(to: tail)
                ctx.closePath()
                ctx.clip()
                ctx.drawLinearGradient(grad, start: head, end: tail, options: [])
                ctx.restoreGState()
            }

            // Crisp soft starhead glow
            let hr = s.width * 1.45
            ctx.setFillColor(NSColor.white.withAlphaComponent(0.95 * env).cgColor)
            ctx.fillEllipse(in: CGRect(x: head.x - hr, y: head.y - hr, width: hr * 2, height: hr * 2))
        }
        ctx.restoreGState()
    }

    private func drawSparks(_ ctx: CGContext) {
        guard !sparks.isEmpty else { return }
        ctx.saveGState()
        ctx.setBlendMode(.plusLighter)
        for s in sparks {
            let r = max(0.5, s.size * s.life)
            ctx.setFillColor(s.color.withAlphaComponent(s.life * 0.85).cgColor)
            ctx.fillEllipse(in: CGRect(x: s.x - r, y: s.y - r, width: r * 2, height: r * 2))
        }
        ctx.restoreGState()
    }

    private func drawShockwaves(_ ctx: CGContext, glow: CGFloat) {
        guard !shockwaves.isEmpty else { return }
        ctx.saveGState()
        ctx.setBlendMode(.screen)
        for sw in shockwaves {
            let progress = 1 - sw.life
            let eased = 1 - pow(1 - progress, 3)
            let r = sw.radius + (sw.maxRadius - sw.radius) * eased
            ctx.setStrokeColor(sw.color.withAlphaComponent(sw.life * 0.38 * glow).cgColor)
            ctx.setLineWidth(1.5 + sw.life * 3.0)
            ctx.strokeEllipse(in: CGRect(x: sw.x - r, y: sw.y - r, width: r * 2, height: r * 2))
        }
        ctx.restoreGState()
    }

    // MARK: - 6 Visualizers
    private func lerpColor(_ a: NSColor, _ b: NSColor, _ t: CGFloat) -> NSColor {
        let ca = a.usingColorSpace(.sRGB) ?? a
        let cb = b.usingColorSpace(.sRGB) ?? b
        return NSColor(
            red: ca.redComponent + (cb.redComponent - ca.redComponent) * t,
            green: ca.greenComponent + (cb.greenComponent - ca.greenComponent) * t,
            blue: ca.blueComponent + (cb.blueComponent - ca.blueComponent) * t,
            alpha: 1.0
        )
    }

    private func paletteColor(_ pal: PaletteColors, _ t: CGFloat) -> NSColor {
        if t < 0.5 { return lerpColor(pal.c1, pal.c2, t * 2) }
        return lerpColor(pal.c2, pal.c3, (t - 0.5) * 2)
    }

    private func drawBars(_ ctx: CGContext, w: CGFloat, h: CGFloat, cfg: AuraConfig, pal: PaletteColors) {
        let totalW = min(w * 0.84, 1480)
        let startX = (w - totalW) * 0.5
        let baseY = h * 0.56
        let maxBarH = h * 0.28
        let step = totalW / CGFloat(barCount)
        let barW = max(2.4, step * 0.5)

        // Horizon laser seam
        ctx.saveGState()
        ctx.setFillColor(pal.c1.withAlphaComponent(0.4 + CGFloat(snap.beat) * 0.45 * CGFloat(cfg.bassGlow)).cgColor)
        ctx.fill(CGRect(x: startX, y: baseY - 0.5, width: totalW, height: 1.5))
        ctx.restoreGState()

        for i in 0..<barCount {
            let t = CGFloat(i) / CGFloat(barCount - 1)
            let env = 0.24 + 0.76 * pow(sin(t * .pi), 0.5)
            let val = smooth[i] * env
            let barH = max(3, val * maxBarH)
            let x = startX + CGFloat(i) * step + (step - barW) * 0.5
            let col = paletteColor(pal, t)

            // Main rounded bar
            let barRect = CGRect(x: x, y: baseY - barH, width: barW, height: barH)
            let path = CGPath(roundedRect: barRect, cornerWidth: barW * 0.5, cornerHeight: barW * 0.5, transform: nil)
            ctx.setFillColor(col.cgColor)
            ctx.addPath(path)
            ctx.fillPath()

            // Mirror reflection
            let reflH = max(2, barH * 0.48)
            let reflRect = CGRect(x: x, y: baseY + 4, width: barW, height: reflH)
            let reflPath = CGPath(roundedRect: reflRect, cornerWidth: barW * 0.5, cornerHeight: barW * 0.5, transform: nil)
            ctx.setFillColor(col.withAlphaComponent(0.24).cgColor)
            ctx.addPath(reflPath)
            ctx.fillPath()

            // Floating white peak dot
            let peakH = max(5, peaks[i] * env * maxBarH)
            let dotR = max(1.3, barW * 0.24)
            ctx.setFillColor(NSColor.white.withAlphaComponent(0.92).cgColor)
            ctx.fillEllipse(in: CGRect(x: x + barW * 0.5 - dotR, y: baseY - peakH - 8 - dotR, width: dotR * 2, height: dotR * 2))

            if snap.beatTriggered && val > 0.48 && Double.random(in: 0...1) < 0.22 {
                spawnSpark(x: x + barW * 0.5, y: baseY - barH - 4, color: col)
            }
        }
    }

    private func drawRadial(_ ctx: CGContext, w: CGFloat, h: CGFloat, cfg: AuraConfig, pal: PaletteColors) {
        let cx = w * 0.5
        let cy = h * 0.5
        let minDim = min(w, h)
        let baseR = minDim * 0.115 * (1 + CGFloat(snap.beat) * 0.06 * CGFloat(cfg.bassGlow))
        let maxRay = minDim * 0.21
        coreAngle += lastDt * (0.35 + CGFloat(snap.bass) * 0.65)

        let rays = 96
        ctx.saveGState()
        ctx.setLineCap(.round)
        ctx.setLineWidth(max(2.2, minDim * 0.003))

        for i in 0..<rays {
            let angle = CGFloat(i) / CGFloat(rays) * .pi * 2 - .pi / 2 + coreAngle * 0.12
            let half = rays / 2
            let dist = i < half ? i : rays - 1 - i
            let idx = min(barCount - 1, Int(Double(dist) / Double(half) * Double(barCount) * 0.88))
            let val = smooth[idx]
            let outerLen = 8 + val * maxRay
            let innerLen = 4 + val * maxRay * 0.22
            let col = paletteColor(pal, CGFloat(i) / CGFloat(rays))

            ctx.setStrokeColor(col.cgColor)
            ctx.move(to: CGPoint(x: cx + cos(angle) * (baseR - innerLen), y: cy + sin(angle) * (baseR - innerLen)))
            ctx.addLine(to: CGPoint(x: cx + cos(angle) * (baseR + outerLen), y: cy + sin(angle) * (baseR + outerLen)))
            ctx.strokePath()
        }

        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.6 + CGFloat(snap.beat) * 0.4).cgColor)
        ctx.setLineWidth(1.6)
        ctx.strokeEllipse(in: CGRect(x: cx - baseR, y: cy - baseR, width: baseR * 2, height: baseR * 2))
        ctx.restoreGState()
    }

    private func drawWave(_ ctx: CGContext, w: CGFloat, h: CGFloat, cfg: AuraConfig, pal: PaletteColors) {
        let baseY = h * 0.56
        let maxAmp = h * 0.22
        let t = CGFloat(currentTime)
        let layers: [(NSColor, CGFloat, CGFloat, CGFloat, CGFloat)] = [
            (.white, 0, 1.06, 0, 2.0),
            (pal.c1, 0, 1.0, 0.25, 3.4),
            (pal.c2, 8, 0.78, 1.5, 2.6),
            (pal.c3, -8, 0.62, 2.9, 2.2),
        ]

        ctx.saveGState()
        ctx.setBlendMode(.plusLighter)
        for (color, yOff, amp, phase, width) in layers {
            ctx.setStrokeColor(color.withAlphaComponent(0.82).cgColor)
            ctx.setLineWidth(width)
            ctx.beginPath()
            for i in 0..<barCount {
                let nx = CGFloat(i) / CGFloat(barCount - 1)
                let x = w * 0.04 + nx * w * 0.92
                let env = sin(nx * .pi)
                let energy = smooth[i]
                let osc = sin(nx * 12 + t * 3.4 + phase)
                let y = baseY + yOff - energy * maxAmp * amp * env * (0.55 + 0.45 * osc)
                if i == 0 { ctx.move(to: CGPoint(x: x, y: y)) }
                else { ctx.addLine(to: CGPoint(x: x, y: y)) }
            }
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    private func drawGalaxy(_ ctx: CGContext, w: CGFloat, h: CGFloat, cfg: AuraConfig, pal: PaletteColors) {
        let cx = w * 0.5
        let cy = h * 0.5
        let scale = min(w, h)
        let cols = [pal.c1, pal.c2, pal.c3]
        var pts: [(CGPoint, NSColor, CGFloat, CGFloat)] = []
        pts.reserveCapacity(galaxy.count)

        for i in 0..<galaxy.count {
            let energy = CGFloat(snap.bands[galaxy[i].band])
            galaxy[i].angle += lastDt * galaxy[i].speed * (0.65 + CGFloat(snap.bass) * 2.2 + energy * 1.4)
            let r = scale * galaxy[i].radius * (1 + CGFloat(snap.bass) * 0.32 * CGFloat(cfg.bassGlow) + energy * 0.16)
            let p = CGPoint(x: cx + cos(galaxy[i].angle) * r * 1.25, y: cy + sin(galaxy[i].angle) * r * galaxy[i].tilt)
            let sz = galaxy[i].size * (0.75 + energy * 1.65 + CGFloat(snap.beat) * 0.45)
            pts.append((p, cols[galaxy[i].colorIdx], sz, energy))
        }

        ctx.saveGState()
        ctx.setBlendMode(.plusLighter)
        let maxDistSq = pow(scale * 0.11, 2)
        ctx.setLineWidth(1.0)
        for i in 0..<pts.count {
            let a = pts[i]
            for j in (i + 1)..<min(i + 18, pts.count) {
                let b = pts[j]
                let dx = a.0.x - b.0.x
                let dy = a.0.y - b.0.y
                let dSq = dx * dx + dy * dy
                if dSq < maxDistSq {
                    let alpha = min(0.6, (1 - dSq / maxDistSq) * (0.14 + (a.3 + b.3) * 0.35))
                    ctx.setStrokeColor(a.1.withAlphaComponent(alpha).cgColor)
                    ctx.move(to: a.0)
                    ctx.addLine(to: b.0)
                    ctx.strokePath()
                }
            }
        }
        for p in pts {
            ctx.setFillColor(p.1.withAlphaComponent(min(1, 0.45 + p.3 * 0.7)).cgColor)
            ctx.fillEllipse(in: CGRect(x: p.0.x - p.2, y: p.0.y - p.2, width: p.2 * 2, height: p.2 * 2))
        }
        ctx.restoreGState()
    }

    private func drawMirror(_ ctx: CGContext, w: CGFloat, h: CGFloat, cfg: AuraConfig, pal: PaletteColors) {
        let midY = h * 0.54
        let halfCount = 48
        let totalW = min(w * 0.86, 1520)
        let startX = (w - totalW) * 0.5
        let step = totalW / CGFloat(halfCount * 2)
        let barW = max(2.2, step * 0.52)
        let maxH = h * 0.24

        ctx.saveGState()
        ctx.setBlendMode(.plusLighter)
        for side in [-1.0, 1.0] as [CGFloat] {
            for i in 0..<halfCount {
                let val = smooth[min(barCount - 1, i * 2)]
                let env = 1 - pow(CGFloat(i) / CGFloat(halfCount), 1.45) * 0.75
                let bh = max(3, val * env * maxH)
                let cx = w * 0.5 + side * (CGFloat(i) + 0.5) * step
                let col = paletteColor(pal, CGFloat(i) / CGFloat(halfCount))
                let rect = CGRect(x: cx - barW * 0.5, y: midY - bh, width: barW, height: bh * 2)
                let path = CGPath(roundedRect: rect, cornerWidth: barW * 0.5, cornerHeight: barW * 0.5, transform: nil)
                ctx.setFillColor(col.cgColor)
                ctx.addPath(path)
                ctx.fillPath()
            }
        }
        ctx.setFillColor(NSColor.white.withAlphaComponent(0.85).cgColor)
        ctx.fill(CGRect(x: startX, y: midY - 1, width: totalW, height: 2))
        ctx.restoreGState()
    }

    private func drawOrbit(_ ctx: CGContext, w: CGFloat, h: CGFloat, cfg: AuraConfig, pal: PaletteColors) {
        let cx = w * 0.5
        let cy = h * 0.5
        let minDim = min(w, h)
        let t = CGFloat(currentTime)
        let rings: [(CGFloat, CGFloat, CGFloat, NSColor, Int, CGFloat)] = [
            (minDim * 0.26, 0.62, t * 0.35, pal.c1, 0, 3.0),
            (minDim * 0.21, 0.48, -t * 0.52 + 1.1, pal.c2, 22, 2.5),
            (minDim * 0.16, 0.74, t * 0.74 + 2.3, pal.c3, 46, 2.2),
        ]

        ctx.saveGState()
        ctx.setBlendMode(.plusLighter)
        for (radBase, tiltX, rotZ, color, bandOff, lw) in rings {
            ctx.saveGState()
            ctx.translateBy(x: cx, y: cy)
            ctx.rotate(by: rotZ)
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(lw)
            ctx.beginPath()
            let segs = 96
            for i in 0...segs {
                let theta = CGFloat(i) / CGFloat(segs) * .pi * 2
                let sym = i <= segs / 2 ? i : segs - i
                let bIdx = min(barCount - 1, bandOff + Int(CGFloat(sym) / CGFloat(segs / 2) * 28))
                let disp = smooth[bIdx] * minDim * 0.068
                let r = radBase * (1 + CGFloat(snap.beat) * 0.04 * CGFloat(cfg.bassGlow)) + disp
                let pt = CGPoint(x: cos(theta) * r, y: sin(theta) * r * tiltX)
                if i == 0 { ctx.move(to: pt) } else { ctx.addLine(to: pt) }
            }
            ctx.closePath()
            ctx.strokePath()
            ctx.restoreGState()
        }
        ctx.restoreGState()
    }

    // MARK: - 7 Native Lyric Engines
    private func rebuildLyricParticles() {
        lastParticleText = lyricText
        lastBoundsSize = bounds.size
        let w = bounds.width
        let h = bounds.height
        guard !lyricText.isEmpty, w > 120, h > 120 else {
            for i in 0..<lyricParticles.count { lyricParticles[i].active = false }
            return
        }

        let boxW = min(Int(w * 0.84), 1200)
        let boxH = 136
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var pixels = [UInt8](repeating: 0, count: boxW * boxH * 4)
        guard let offCtx = CGContext(
            data: &pixels, width: boxW, height: boxH, bitsPerComponent: 8,
            bytesPerRow: boxW * 4, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }

        var fontSize = min(64.0, max(32.0, w * 0.04))
        var font = NSFont.systemFont(ofSize: fontSize, weight: .heavy)
        while (lyricText as NSString).size(withAttributes: [.font: font]).width > CGFloat(boxW) * 0.92 && fontSize > 22 {
            fontSize -= 3
            font = NSFont.systemFont(ofSize: fontSize, weight: .heavy)
        }

        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
        let sz = (lyricText as NSString).size(withAttributes: attrs)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: offCtx, flipped: false)
        (lyricText as NSString).draw(
            at: NSPoint(x: (CGFloat(boxW) - sz.width) * 0.5, y: (CGFloat(boxH) - sz.height) * 0.5),
            withAttributes: attrs
        )
        NSGraphicsContext.restoreGraphicsState()

        var targets: [CGPoint] = []
        let step = fontSize > 46 ? 3 : 2
        let ox = (w - CGFloat(boxW)) * 0.5
        let oy = h * 0.22 - CGFloat(boxH) * 0.5

        for y in stride(from: 0, to: boxH, by: step) {
            for x in stride(from: 0, to: boxW, by: step) {
                // CGContext bitmap memory is top-down (row 0 = top of glyph),
                // matching VisualizerOverlayView's isFlipped = true coordinate space.
                let a = pixels[(y * boxW + x) * 4 + 3]
                if a > 120 {
                    targets.append(CGPoint(x: ox + CGFloat(x), y: oy + CGFloat(y)))
                }
            }
        }

        let maxP = 1350
        var sampled = targets
        if targets.count > maxP {
            let skip = Double(targets.count) / Double(maxP)
            sampled = (0..<maxP).map { targets[Int(Double($0) * skip)] }
        }

        for i in 0..<sampled.count {
            let t = sampled[i]
            if i < lyricParticles.count {
                lyricParticles[i].tx = t.x
                lyricParticles[i].ty = t.y
                lyricParticles[i].active = true
                lyricParticles[i].vx += CGFloat.random(in: -140...140)
                lyricParticles[i].vy += CGFloat.random(in: -100...100)
            } else {
                lyricParticles.append(LyricParticle(
                    x: w * 0.5 + CGFloat.random(in: -w * 0.25...w * 0.25),
                    y: oy + CGFloat(boxH) * 0.5 + CGFloat.random(in: -70...70),
                    vx: CGFloat.random(in: -80...80),
                    vy: CGFloat.random(in: -80...80),
                    tx: t.x, ty: t.y,
                    size: CGFloat.random(in: 1.5...2.5),
                    colorIdx: i % 3,
                    alpha: CGFloat.random(in: 0.85...1.0),
                    active: true
                ))
            }
        }
        for i in sampled.count..<lyricParticles.count {
            lyricParticles[i].active = false
            lyricParticles[i].vy -= CGFloat.random(in: 40...120)
        }
    }

    private func updateLyricParticles(dt: CGFloat, beat: CGFloat, glow: CGFloat) {
        let cx = bounds.width * 0.5
        let cy = bounds.height * 0.22
        let kick = beat > 0.72 ? beat * glow : 0
        let damp = pow(0.015, dt)

        for i in stride(from: lyricParticles.count - 1, through: 0, by: -1) {
            if lyricParticles[i].active {
                lyricParticles[i].vx += (lyricParticles[i].tx - lyricParticles[i].x) * 28 * dt
                lyricParticles[i].vy += (lyricParticles[i].ty - lyricParticles[i].y) * 28 * dt
                if kick > 0.1 {
                    let rx = lyricParticles[i].x - cx
                    let ry = lyricParticles[i].y - cy
                    let dist = hypot(rx, ry) + 1
                    let push = kick * 240 * dt
                    lyricParticles[i].vx += (rx / dist) * push
                    lyricParticles[i].vy += (ry / dist) * push
                }
                lyricParticles[i].vx *= damp
                lyricParticles[i].vy *= damp
                lyricParticles[i].x += lyricParticles[i].vx * dt
                lyricParticles[i].y += lyricParticles[i].vy * dt
            } else {
                lyricParticles[i].x += lyricParticles[i].vx * dt
                lyricParticles[i].y += lyricParticles[i].vy * dt
                lyricParticles[i].alpha -= dt * 1.4
                if lyricParticles[i].alpha <= 0.02 { lyricParticles.remove(at: i) }
            }
        }
    }

    private static var brushFontRegistered = false

    private static func registerBundledBrushFontIfNeeded() {
        guard !brushFontRegistered else { return }
        brushFontRegistered = true
        if let url = Bundle.main.url(forResource: "MaShanZheng-Regular", withExtension: "ttf") {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
    }

    private func brushFont(size: CGFloat) -> NSFont {
        Self.registerBundledBrushFontIfNeeded()
        for name in ["MaShanZheng-Regular", "XingkaiSC-Bold", "KaitiSC-Bold", "SongtiSC-Black"] {
            if let f = NSFont(name: name, size: size) {
                return f
            }
        }
        return NSFont.systemFont(ofSize: size, weight: .black)
    }

    private func drawGradientBrushText(
        _ ctx: CGContext,
        text: String,
        center: CGPoint,
        maxWidth: CGFloat,
        baseFontSize: CGFloat,
        pal: PaletteColors,
        reveal: CGFloat
    ) {
        guard !text.isEmpty else { return }
        var fontSize = baseFontSize
        var font = brushFont(size: fontSize)
        var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
        var sz = (text as NSString).size(withAttributes: attrs)
        while sz.width > maxWidth && fontSize > 28 {
            fontSize -= 3
            font = brushFont(size: fontSize)
            attrs[.font] = font
            sz = (text as NSString).size(withAttributes: attrs)
        }

        let pad: CGFloat = 24
        let imgW = max(2, Int(ceil((sz.width + pad * 2) * 2)))
        let imgH = max(2, Int(ceil((sz.height + pad * 2) * 2)))
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let off = CGContext(
            data: nil,
            width: imgW,
            height: imgH,
            bitsPerComponent: 8,
            bytesPerRow: imgW * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }

        // Render white brush glyph mask at 2x Retina scale
        off.scaleBy(x: 2, y: 2)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: off, flipped: false)
        (text as NSString).draw(at: NSPoint(x: pad, y: pad), withAttributes: attrs)
        NSGraphicsContext.restoreGraphicsState()

        guard let maskImg = off.makeImage() else { return }

        let drawW = sz.width + pad * 2
        let drawH = sz.height + pad * 2
        let rect = CGRect(x: center.x - drawW * 0.5, y: center.y - drawH * 0.5, width: drawW, height: drawH)

        ctx.saveGState()
        // Subtle organic tilt & left-to-right brush sweep reveal
        ctx.translateBy(x: center.x, y: center.y)
        ctx.rotate(by: -0.025)
        ctx.translateBy(x: -center.x, y: -center.y)

        let clipRect = CGRect(x: rect.minX, y: rect.minY, width: rect.width * max(0.02, min(1.0, reveal)), height: rect.height)
        ctx.clip(to: clipRect)

        // Flip vertical axis locally so CGImage & clip(to:mask:) render right-side up in isFlipped NSView
        ctx.saveGState()
        ctx.translateBy(x: 0, y: rect.minY + rect.maxY)
        ctx.scaleBy(x: 1, y: -1)

        // Soft atmospheric outer glow behind the brush strokes
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: 22, color: pal.c1.withAlphaComponent(0.65).cgColor)
        ctx.setAlpha(0.45)
        ctx.draw(maskImg, in: rect)
        ctx.restoreGState()

        // Crisp palette-gradient brush fill
        ctx.clip(to: rect, mask: maskImg)

        let topColor = lerpColor(pal.c1, .white, 0.25)
        let midColor = pal.c1
        let botColor = lerpColor(pal.c1, pal.c2, 0.55)
        if let grad = CGGradient(
            colorsSpace: cs,
            colors: [topColor.cgColor, midColor.cgColor, botColor.cgColor] as CFArray,
            locations: [0.0, 0.55, 1.0]
        ) {
            ctx.drawLinearGradient(
                grad,
                start: CGPoint(x: rect.minX, y: rect.maxY),
                end: CGPoint(x: rect.maxX, y: rect.minY),
                options: []
            )
        }
        ctx.restoreGState()
        ctx.restoreGState()
    }

    private func drawCenteredText(_ text: String, at center: CGPoint, font: NSFont, color: NSColor, shadowColor: NSColor? = nil, blur: CGFloat = 12) {
        guard !text.isEmpty else { return }
        let shadow = NSShadow()
        shadow.shadowColor = shadowColor ?? NSColor.black.withAlphaComponent(0.65)
        shadow.shadowBlurRadius = blur
        shadow.shadowOffset = NSSize(width: 0, height: -2)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .shadow: shadow,
        ]
        let sz = (text as NSString).size(withAttributes: attrs)
        (text as NSString).draw(at: NSPoint(x: center.x - sz.width * 0.5, y: center.y - sz.height * 0.5), withAttributes: attrs)
    }

    private func drawLyrics(_ ctx: CGContext, w: CGFloat, h: CGFloat, cfg: AuraConfig, pal: PaletteColors) {
        let baseY = (cfg.style == .radial || cfg.style == .orbit) ? h * 0.80 : h * 0.22
        let beat = CGFloat(snap.beat) * CGFloat(cfg.bassGlow)

        switch cfg.lyricStyle {
        case .particle:
            ctx.saveGState()
            ctx.setBlendMode(.plusLighter)
            let cols: [NSColor] = [.white, pal.c1, pal.c3]
            for p in lyricParticles {
                ctx.setFillColor(cols[p.colorIdx].withAlphaComponent(p.alpha).cgColor)
                ctx.fill(CGRect(x: p.x, y: p.y, width: p.size, height: p.size))
            }
            ctx.restoreGState()
            if !lyricSong.isEmpty && !lyricText.isEmpty {
                drawCenteredText(lyricSong, at: CGPoint(x: w * 0.5, y: baseY - 68), font: .systemFont(ofSize: 13, weight: .medium), color: NSColor.white.withAlphaComponent(0.62))
            }

        case .wavetext:
            let chars = Array(lyricText)
            guard !chars.isEmpty else { return }
            let fontSize = min(48.0, max(24.0, w * 0.032))
            let font = NSFont.systemFont(ofSize: fontSize, weight: .heavy)
            let attrs: [NSAttributedString.Key: Any] = [.font: font]
            let widths = chars.map { (String($0) as NSString).size(withAttributes: attrs).width + 4 }
            let totalW = widths.reduce(0, +)
            var x = (w - totalW) * 0.5
            let t = CGFloat(currentTime)

            for (i, ch) in chars.enumerated() {
                let cx = x + widths[i] * 0.5
                x += widths[i]
                let bIdx = min(63, Int(Double(i) / Double(max(1, chars.count - 1)) * 44) + 2)
                let energy = CGFloat(snap.bands[bIdx])
                let dy = sin(t * 4.2 + CGFloat(i) * 0.55) * (10 + CGFloat(snap.bass) * 18) - energy * 46
                let col = paletteColor(pal, CGFloat(i) / CGFloat(max(1, chars.count - 1)))
                drawCenteredText(String(ch), at: CGPoint(x: cx, y: baseY + dy), font: font, color: .white, shadowColor: col, blur: 16)
            }

        case .meteor:
            let enterT = min(1.0, lyricAge / 0.5)
            let eased = 1 - pow(1 - enterT, 4)
            let x = w * 0.5 + (1 - eased) * w * 0.38
            let y = baseY - (1 - eased) * 45
            let fontSize = min(46.0, max(26.0, w * 0.03))
            drawCenteredText(lyricText, at: CGPoint(x: x, y: y), font: .systemFont(ofSize: fontSize, weight: .heavy), color: .white, shadowColor: pal.c1, blur: 20 + beat * 16)
            if !lyricPrev.isEmpty && lyricAge < 3.0 {
                drawCenteredText(lyricPrev, at: CGPoint(x: w * 0.5 - lyricAge * 14, y: baseY - 46 - lyricAge * 6), font: .systemFont(ofSize: fontSize * 0.52, weight: .medium), color: NSColor.white.withAlphaComponent(max(0, 0.35 * (1 - lyricAge / 3.0))))
            }

        case .neon:
            let fontSize = min(48.0, max(26.0, w * 0.032)) * (1 + beat * 0.05)
            let font = NSFont.systemFont(ofSize: fontSize, weight: .black)
            let split = 3.0 + beat * 7.0
            drawCenteredText(lyricText, at: CGPoint(x: w * 0.5 - split, y: baseY), font: font, color: pal.c1.withAlphaComponent(0.75), shadowColor: pal.c1, blur: 10)
            drawCenteredText(lyricText, at: CGPoint(x: w * 0.5 + split, y: baseY), font: font, color: pal.c3.withAlphaComponent(0.75), shadowColor: pal.c3, blur: 10)
            drawCenteredText(lyricText, at: CGPoint(x: w * 0.5, y: baseY), font: font, color: .white, shadowColor: pal.c2, blur: 18)

        case .vertical:
            let chars = Array(lyricText)
            let fontSize = min(34.0, max(22.0, h * 0.034))
            let font = NSFont.systemFont(ofSize: fontSize, weight: .bold)
            let x = w * 0.92
            var y = h * 0.14
            for ch in chars.prefix(18) {
                drawCenteredText(String(ch), at: CGPoint(x: x, y: y), font: font, color: .white, shadowColor: pal.c1, blur: 16)
                y += fontSize * 1.18
            }

        case .brush:
            let brushY = (cfg.style == .radial || cfg.style == .orbit) ? h * 0.80 : h * 0.24
            let enterT = min(1.0, lyricAge / 0.42)
            let easedReveal = 1.0 - pow(1.0 - enterT, 3)
            let baseSize = min(88.0, max(46.0, w * 0.056)) * (1 + beat * 0.035)
            drawGradientBrushText(
                ctx,
                text: lyricText,
                center: CGPoint(x: w * 0.5, y: brushY),
                maxWidth: w * 0.82,
                baseFontSize: baseSize,
                pal: pal,
                reveal: easedReveal
            )
            // Sleek wide-tracked subtitle (song/singer or next line) right below the brush calligraphy
            let subText = !lyricSong.isEmpty ? lyricSong : lyricNext
            if !subText.isEmpty {
                let subFont = NSFont.systemFont(ofSize: min(22.0, max(14.0, w * 0.015)), weight: .regular)
                let subShadow = NSShadow()
                subShadow.shadowColor = NSColor.black.withAlphaComponent(0.55)
                subShadow.shadowBlurRadius = 10
                subShadow.shadowOffset = NSSize(width: 0, height: -1)
                let subAttrs: [NSAttributedString.Key: Any] = [
                    .font: subFont,
                    .foregroundColor: lerpColor(.white, pal.c2, 0.32).withAlphaComponent(0.78),
                    .kern: 3.5,
                    .shadow: subShadow,
                ]
                let subSz = (subText as NSString).size(withAttributes: subAttrs)
                (subText as NSString).draw(
                    at: NSPoint(x: w * 0.5 - subSz.width * 0.5, y: brushY + baseSize * 0.56),
                    withAttributes: subAttrs
                )
            }

        case .kinetic, .cinema:
            let fontSize = min(46.0, max(26.0, w * 0.03)) * (1 + beat * 0.045)
            let enterOffset = max(0, 1 - lyricAge / 0.35) * 14
            if !lyricSong.isEmpty {
                drawCenteredText(lyricSong, at: CGPoint(x: w * 0.5, y: baseY - 68), font: .systemFont(ofSize: 12.5, weight: .semibold), color: NSColor.white.withAlphaComponent(0.58))
            }
            if !lyricPrev.isEmpty {
                drawCenteredText(lyricPrev, at: CGPoint(x: w * 0.5, y: baseY - 38), font: .systemFont(ofSize: fontSize * 0.5, weight: .medium), color: NSColor.white.withAlphaComponent(0.32))
            }
            drawCenteredText(lyricText, at: CGPoint(x: w * 0.5, y: baseY + enterOffset), font: .systemFont(ofSize: fontSize, weight: .heavy), color: .white, shadowColor: pal.c1, blur: 20)
            if !lyricNext.isEmpty {
                drawCenteredText(lyricNext, at: CGPoint(x: w * 0.5, y: baseY + 42), font: .systemFont(ofSize: fontSize * 0.5, weight: .medium), color: NSColor.white.withAlphaComponent(0.32))
            }
        }
    }
}
