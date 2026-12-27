import AppKit
import CoreGraphics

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

private struct SubwooferStar {
    var x: CGFloat
    var y: CGFloat
    var size: CGFloat
    var phase: CGFloat
    var speed: CGFloat
}

/// Pure native Retina CoreGraphics overlay rendering visualizers + 7 lyric engines at 60fps.
final class VisualizerOverlayView: NSView {
    private let barCount = 96
    private var smooth = [CGFloat](repeating: 0, count: 96)
    private var peaks = [CGFloat](repeating: 0, count: 96)
    private var peakVel = [CGFloat](repeating: 0, count: 96)

    private var sparks: [Spark] = []
    private var shockwaves: [Shockwave] = []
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

    // Subwoofer Ring (exact v9: v3 shell + v6 double-layer liquid ripple; bg lives in Metal shader `bokeh`)
    private let swHalfBins = 64
    private var swRipple = [CGFloat](repeating: 0, count: 64)
    private var swEcho = [CGFloat](repeating: 0, count: 64)
    private var swBassSmooth: CGFloat = 0
    private var swBurst: CGFloat = 0.35
    private var swBurstVel: CGFloat = 0
    private var swElev: CGFloat = 0.38
    private var swTargetElev: CGFloat = 0.38
    private var swBeatIdx: Int = 0
    private var swRotAngle: CGFloat = 0
    private var swInnerStars: [SubwooferStar] = []
    private let swElevChoreo: [CGFloat] = [0.58, 0.0, -0.48, 0.24, -0.18, 0.42, -0.56, 0.06]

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
        // Keep full native Retina sharpness while forcing 8-bit RGBA8Uint (avoids 16-bit RGhA HDR bloat)
        layer?.contentsFormat = .RGBA8Uint
        layer?.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
        initSubwooferAtmosphere()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not implemented")
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        layer?.contentsFormat = .RGBA8Uint
        if let scale = window?.backingScaleFactor {
            layer?.contentsScale = scale
        }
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

        if cfg.style != .off && snapshot.beatTriggered && cfg.bassGlow > 0.05 && snapshot.activeFade > 0.1 {
            let centered = (cfg.style == .radial || cfg.style == .subwoofer)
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

        if cfg.style == .subwoofer {
            updateSubwooferState(dt: CGFloat(dt), snapshot: snapshot, cfg: cfg)
        }

        // Smoothly fade lyrics out when built-in player pauses, and back in on resume
        let targetFade: CGFloat = lyricsActive ? 1.0 : 0.0
        lyricFade += (targetFade - lyricFade) * min(1.0, CGFloat(dt) * 6.5)

        // Subwoofer style is rendered by SubwooferWebView (exact HTML5 Canvas v9); skip CoreGraphics visualizer pass
        let hasVisualizer = (cfg.style != .off && cfg.style != .subwoofer && snapshot.activeFade > 0.01)
        let hasLyrics = (cfg.showLyrics && lyricFade > 0.01 && (!lyricText.isEmpty || !lyricParticles.isEmpty))
        let hasNebulaStars = (cfg.wallpaperPreset == .alpine)

        // When nothing needs 2D CoreGraphics drawing (e.g. visualizer off + no lyrics on MeshTunnel/Blackhole),
        // hide the overlay view completely so CoreAnimation releases its backing store (0% CPU, 0 MB RAM).
        if !hasVisualizer && !hasLyrics && !hasNebulaStars {
            if !isHidden {
                isHidden = true
                layer?.contents = nil
            }
            return
        }
        if isHidden {
            isHidden = false
        }

        // Advance physics only for active subsystems
        if hasVisualizer || !sparks.isEmpty {
            updateSparks(dt: CGFloat(dt))
        }
        if !shockwaves.isEmpty {
            updateShockwaves(dt: CGFloat(dt))
        }
        if hasNebulaStars {
            updateAmbientMotes(dt: CGFloat(dt), w: w, h: h)
            updateShootingStars(dt: CGFloat(dt), w: w, h: h, snapshot: snapshot, cfg: cfg, pal: pal, time: time)
        }
        if hasLyrics && cfg.lyricStyle == .particle {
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

        // Drifting stardust & chorus shooting stars in Nebula shader
        if cfg.wallpaperPreset == .alpine {
            drawAmbientMotes(ctx, pal: pal, treble: CGFloat(snap.treble))
            drawShootingStars(ctx)
        }

        // Draw visualizer when audio is active and visualizer is handled by CoreGraphics
        if cfg.style != .off && cfg.style != .subwoofer && snap.activeFade > 0.01 {
            ctx.saveGState()
            ctx.setAlpha(CGFloat(cfg.opacity) * CGFloat(snap.activeFade))
            drawShockwaves(ctx, glow: CGFloat(cfg.bassGlow))

            switch cfg.style {
            case .bars:
                drawBars(ctx, w: w, h: h, cfg: cfg, pal: pal)
            case .radial:
                drawRadial(ctx, w: w, h: h, cfg: cfg, pal: pal)
            case .subwoofer:
                drawSubwoofer(ctx, w: w, h: h, cfg: cfg, pal: pal)
            case .off:
                break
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
        // Shooting stars belong exclusively to the Nebula night sky
        guard cfg.wallpaperPreset == .alpine else {
            if !shootingStars.isEmpty { shootingStars.removeAll() }
            return
        }

        // Track rolling musical energy to detect true chorus / climax peaks
        let energy = snapshot.bass * 0.55 + snapshot.mid * 0.45
        energyAvg = energyAvg * 0.988 + energy * 0.012

        if snapshot.activeFade > 0.25 {
            let isChorusClimax = energy > 0.56 && energy > energyAvg * 1.28 && snapshot.beatTriggered
            if isChorusClimax && (time - lastMeteorAt) > 14.0 {
                lastMeteorAt = time
                spawnShootingStar(w: w, h: h, pal: pal, intense: true)
            } else if nextAmbientMeteorAt == 0 {
                nextAmbientMeteorAt = time + Double.random(in: 18.0...34.0)
            } else if time >= nextAmbientMeteorAt {
                nextAmbientMeteorAt = time + Double.random(in: 28.0...55.0)
                if (time - lastMeteorAt) > 15.0 {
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
        let ca = a.colorSpace == .sRGB ? a : (a.usingColorSpace(.sRGB) ?? a)
        let cb = b.colorSpace == .sRGB ? b : (b.usingColorSpace(.sRGB) ?? b)
        return NSColor(
            srgbRed: ca.redComponent + (cb.redComponent - ca.redComponent) * t,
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

    // MARK: - 低音音环 (exact v9: v3 外环/黑环/光翼/内环 + v6 双层有机涟漪；背景已拆到 Metal 着色器 `bokeh`)
    private func initSubwooferAtmosphere() {
        var seed: UInt64 = 1337
        func nextUnit() -> CGFloat {
            seed = seed &* 1664525 &+ 1013904223
            return CGFloat((seed >> 16) & 0xFFFF) / 65535.0
        }
        swInnerStars.removeAll(keepingCapacity: true)
        for _ in 0..<12 {
            swInnerStars.append(SubwooferStar(
                x: nextUnit(),
                y: nextUnit(),
                size: 4.5 + nextUnit() * 7.0,
                phase: nextUnit() * .pi * 2,
                speed: 1.4 + nextUnit() * 2.4
            ))
        }
    }

    private func updateSubwooferState(dt: CGFloat, snapshot: AudioSnapshot, cfg: AuraConfig) {
        // Keep bass dynamics restrained like v9 (normal ~0.22..0.44 hugging inside donut, peaks burst out)
        let bassRaw = min(1.0, CGFloat(snapshot.bass * 0.56 + snapshot.beat * 0.24) * CGFloat(snapshot.activeFade))
        let bSpd: CGFloat = bassRaw > swBassSmooth ? 16.0 : 6.0
        swBassSmooth += (bassRaw - swBassSmooth) * min(1.0, dt * bSpd)
        swRotAngle += dt * 0.30 * (0.35 + swBassSmooth * 1.15)

        // Spring-damped wing physics used by `.bounce`
        if snapshot.beatTriggered && snapshot.activeFade > 0.12 {
            swBeatIdx += 1
            swTargetElev = swElevChoreo[swBeatIdx % swElevChoreo.count]
        }
        swElev += (swTargetElev - swElev) * min(1.0, dt * 6.2)
        let burstTarget = 0.22 + pow(swBassSmooth, 1.35) * 1.38
        let stiffness: CGFloat = burstTarget > swBurst ? 115.0 : 52.0
        let damping: CGFloat = 13.0
        swBurstVel += ((burstTarget - swBurst) * stiffness - swBurstVel * damping) * dt
        swBurst = max(0.14, min(1.9, swBurst + swBurstVel * dt))

        // Organic, crisp, dynamic v9/v6 liquid ripple (sqrt-compressed sensitivity so high config never clips flat!)
        var raw = [CGFloat](repeating: 0, count: swHalfBins)
        let t = CGFloat(currentTime)
        let sensScale = max(0.5, min(1.4, sqrt(max(0.1, CGFloat(cfg.sensitivity)))))
        let focus: CGFloat = (swBassSmooth > 0.50) ? 0.80 : 0.18
        for i in 0..<swHalfBins {
            let u = CGFloat(i) / CGFloat(swHalfBins - 1) // 0 = bottom (6 o'clock), 1 = top (12 o'clock)
            let idx = min(barCount - 1, Int(u * CGFloat(barCount - 1) * 0.88))
            let fft = min(1.0, smooth[idx] * sensScale * 0.72)
            let env = 0.18 + 0.82 * exp(-pow((u - focus) / 0.44, 2))
            let w1 = pow(0.5 + 0.5 * sin(u * 20.0 - t * 5.2), 2.2)
            let w2 = pow(0.5 + 0.5 * sin(u * 11.5 + t * 3.1 + 1.1), 2.0)
            let w3 = pow(0.5 + 0.5 * cos(u * 31.0 - t * 7.8), 2.8) * 0.36
            let flutter = 0.58 + 0.42 * sin(t * 9.0 + CGFloat(i) * 0.9)
            let organic = (0.03 + (w1 * 0.48 + w2 * 0.36 + w3) * env * flutter) * (0.28 + swBassSmooth * 0.82)
            raw[i] = min(0.88, max(0.02, fft * env * 0.46 + organic * 0.62))
        }
        for i in 0..<swHalfBins {
            let prev = raw[max(0, i - 1)]
            let next = raw[min(swHalfBins - 1, i + 1)]
            let target = (prev + raw[i] * 2.2 + next) / 4.2
            let spd: CGFloat = target > swRipple[i] ? 22.0 : 9.0
            swRipple[i] += (target - swRipple[i]) * min(1.0, dt * spd)
            swEcho[i] += (swRipple[i] - swEcho[i]) * min(1.0, dt * 3.6)
        }
    }

    private func buildSubwooferWingPath(innerR: CGFloat, outerR: CGFloat, wingMode: SubwooferWingMode, time: CGFloat) -> CGMutablePath {
        let segs = 200
        let span = outerR - innerR
        let path = CGMutablePath()

        if wingMode == .classic {
            // Exact v9 single-layer wing formula (restrained crescent inside ring, smooth gentle lobes on big hits)
            let shift = sin(time * 0.27) * 0.52
            let e = max(0, swBassSmooth - 0.08)
            for i in 0...segs {
                let th = CGFloat(i) / CGFloat(segs) * .pi * 2
                let a = th - shift
                let side = abs(sin(a))
                let topBias = 0.45 + 0.55 * sin(a * 2.0 + time * 1.15)
                let mainEar = pow(side, 1.45) * pow(max(0, topBias), 0.78)
                let aux = pow(max(0, cos(a * 3.0 - time * 0.9)), 3.2) * 0.22
                let r = innerR + span * (0.04 + (mainEar + aux) * e * 1.48)
                let pt = CGPoint(x: cos(th) * r, y: sin(th) * r)
                if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
            }
        } else {
            // v9 single-layer wing + v6 spring-damped harmonic bounce
            let sigma: CGFloat = 0.43
            let phaseJitter = time * 0.9
            for i in 0...segs {
                let th = CGFloat(i) / CGFloat(segs) * .pi * 2
                let folded = atan2(sin(th), abs(cos(th)))
                let d = folded - swElev
                let primary = exp(-(d * d) / (2.0 * sigma * sigma))
                let secD = (folded + swElev * 0.65) / (sigma * 1.25)
                let secondary = exp(-(secD * secD)) * 0.22
                let organic = 1.0 + 0.07 * sin(th * 4.0 + phaseJitter) + 0.04 * cos(th * 6.0 - phaseJitter * 1.3)
                let r = innerR + span * (0.04 + (primary + secondary) * swBurst * 0.76 * organic)
                let pt = CGPoint(x: cos(th) * r, y: sin(th) * r)
                if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
            }
        }
        path.closeSubpath()
        return path
    }

    /// Evaluates the exact quadratic-midpoint spline into dense polyline points so the connecting hairline
    /// AND the uniform-arc-length white pearls lie on the EXACT same mathematical curve (zero double-image blur!).
    private func sampleSmoothClosedLoop(_ pts: [CGPoint], substeps: Int = 4) -> (path: CGMutablePath, samples: [CGPoint]) {
        let p = CGMutablePath()
        let n = pts.count
        var samples: [CGPoint] = []
        guard n >= 3 else { return (p, samples) }
        samples.reserveCapacity(n * substeps)

        let firstMid = CGPoint(x: (pts[n - 1].x + pts[0].x) * 0.5, y: (pts[n - 1].y + pts[0].y) * 0.5)
        p.move(to: firstMid)
        var prev = firstMid
        for i in 0..<n {
            let ctrl = pts[i]
            let next = pts[(i + 1) % n]
            let end = CGPoint(x: (ctrl.x + next.x) * 0.5, y: (ctrl.y + next.y) * 0.5)
            p.addQuadCurve(to: end, control: ctrl)
            for s in 1...substeps {
                let u = CGFloat(s) / CGFloat(substeps)
                let inv = 1.0 - u
                let x = inv * inv * prev.x + 2.0 * inv * u * ctrl.x + u * u * end.x
                let y = inv * inv * prev.y + 2.0 * inv * u * ctrl.y + u * u * end.y
                samples.append(CGPoint(x: x, y: y))
            }
            prev = end
        }
        p.closeSubpath()
        return (p, samples)
    }

    private func drawSubwooferDottedLoop(_ ctx: CGContext, pts: [CGPoint], dotStep: CGFloat, dotR: CGFloat, innerR: CGFloat, alphaScale: CGFloat, color: NSColor = .white) {
        let n = pts.count
        guard n >= 3 else { return }
        var carry: CGFloat = 0
        for i in 0..<n {
            let p0 = pts[i]
            let p1 = pts[(i + 1) % n]
            let dx = p1.x - p0.x
            let dy = p1.y - p0.y
            let segLen = hypot(dx, dy)
            guard segLen > 0.001 else { continue }
            var d = carry
            while d <= segLen {
                let u = d / segLen
                let x = p0.x + dx * u
                let y = p0.y + dy * u
                let rHere = hypot(x, y)
                let depth = min(1.0, max(0.0, (innerR - rHere) / (innerR * 0.28)))
                // Crisp high-contrast pearlescent dots (bright even on shallow curves, gleaming on peaks!)
                let r = dotR * (0.78 + depth * 0.36)
                let a = min(1.0, (0.56 + depth * 0.44) * alphaScale)
                ctx.setFillColor(color.withAlphaComponent(a).cgColor)
                ctx.fillEllipse(in: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
                d += dotStep
            }
            carry = d - segLen
        }
    }

    private func drawSubwoofer(_ ctx: CGContext, w: CGFloat, h: CGFloat, cfg: AuraConfig, pal: PaletteColors) {
        let cx = w * 0.5
        let cy = h * 0.5
        let minDim = min(w, h)
        let t = CGFloat(currentTime)
        let bass = swBassSmooth
        let glowBoost = max(0.35, CGFloat(cfg.bassGlow))
        let wingMode = cfg.subwooferWingMode
        let cs = CGColorSpaceCreateDeviceRGB()

        // Match v9 proportions exactly!
        let pulse = 1.0 + bass * 0.038
        let outerR = minDim * 0.455 * pulse
        let innerR = outerR * 0.69
        let capR = innerR * 0.56

        // Subtle tinted dark tone matching v9's moody obsidian green/theme shadow
        let c1r = pal.c1.usingColorSpace(.sRGB)?.redComponent ?? 0.2
        let c1g = pal.c1.usingColorSpace(.sRGB)?.greenComponent ?? 0.9
        let c1b = pal.c1.usingColorSpace(.sRGB)?.blueComponent ?? 0.6

        ctx.saveGState()
        ctx.translateBy(x: cx, y: cy)

        // 1. Unified single-layer smooth polar wave (EXACT v9: hugs inside donut; overflows softly only on big drops)
        let wavePath = buildSubwooferWingPath(innerR: innerR, outerR: outerR, wingMode: wingMode, time: t)
        let wingActive = wingMode == .classic ? bass : min(1.0, max(0.0, (swBurst - 0.35) / 1.35))

        if wingActive > 0.58 {
            let outAlpha = min(1.0, (wingActive - 0.54) / 0.46)
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: (22.0 + bass * 18.0) * glowBoost, color: pal.c1.withAlphaComponent(0.75 * outAlpha).cgColor)
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
            ctx.addPath(wavePath)
            ctx.clip()
            let ogCols: [CGColor] = [
                pal.c1.withAlphaComponent(0.95 * outAlpha).cgColor,
                pal.c2.withAlphaComponent(0.92 * outAlpha).cgColor
            ]
            if let og = CGGradient(colorsSpace: cs, colors: ogCols as CFArray, locations: [0.0, 1.0]) {
                ctx.drawLinearGradient(og, start: CGPoint(x: -outerR * 1.15, y: 0), end: CGPoint(x: outerR * 1.15, y: 0), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            }
            ctx.endTransparencyLayer()
            ctx.restoreGState()
        }

        // 2. Clean dark translucent subwoofer donut body (EXACT v9 dark sculpted surround!)
        let donutPath = CGMutablePath()
        donutPath.addEllipse(in: CGRect(x: -outerR, y: -outerR, width: outerR * 2, height: outerR * 2))
        donutPath.addEllipse(in: CGRect(x: -innerR, y: -innerR, width: innerR * 2, height: innerR * 2))

        ctx.saveGState()
        ctx.addPath(donutPath)
        ctx.clip(using: .evenOdd)

        let donutCols: [CGColor] = [
            NSColor(srgbRed: c1r * 0.02, green: c1g * 0.025, blue: c1b * 0.02, alpha: 0.94).cgColor,
            NSColor(srgbRed: c1r * 0.04, green: c1g * 0.055, blue: c1b * 0.04, alpha: 0.94).cgColor,
            NSColor(srgbRed: c1r * 0.09, green: c1g * 0.11, blue: c1b * 0.085, alpha: 0.92).cgColor,
            NSColor(srgbRed: c1r * 0.03, green: c1g * 0.04, blue: c1b * 0.03, alpha: 0.95).cgColor,
            NSColor(srgbRed: 0.004, green: 0.008, blue: 0.008, alpha: 0.96).cgColor
        ]
        if let dg = CGGradient(colorsSpace: cs, colors: donutCols as CFArray, locations: [0.0, 0.25, 0.58, 0.85, 1.0]) {
            ctx.drawRadialGradient(dg, startCenter: .zero, startRadius: innerR, endCenter: .zero, endRadius: outerR, options: [])
        }

        // 2b. EXACT v9 embedded crescent glow right along innerR inside the dark donut!
        ctx.saveGState()
        ctx.setBlendMode(.plusLighter)
        ctx.setShadow(offset: .zero, blur: (18.0 + bass * 16.0) * glowBoost, color: pal.c1.withAlphaComponent(0.68).cgColor)
        ctx.setAlpha(0.72 + bass * 0.28)
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        ctx.addPath(wavePath)
        ctx.clip()
        let embCols: [CGColor] = [
            pal.c1.withAlphaComponent(0.92).cgColor,
            pal.c1.withAlphaComponent(0.78).cgColor,
            pal.c2.withAlphaComponent(0.78).cgColor,
            pal.c2.withAlphaComponent(0.92).cgColor
        ]
        if let eg = CGGradient(colorsSpace: cs, colors: embCols as CFArray, locations: [0.0, 0.44, 0.56, 1.0]) {
            ctx.drawLinearGradient(eg, start: CGPoint(x: -outerR, y: 0), end: CGPoint(x: outerR, y: 0), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
        ctx.endTransparencyLayer()
        ctx.restoreGState()

        // Smooth radial dark vignette toward outer edge of the donut
        let shadeCols: [CGColor] = [
            NSColor.clear.cgColor,
            NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.16).cgColor,
            NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.58).cgColor,
            NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.88).cgColor
        ]
        if let sg = CGGradient(colorsSpace: cs, colors: shadeCols as CFArray, locations: [0.0, 0.55, 0.86, 1.0]) {
            ctx.drawRadialGradient(sg, startCenter: .zero, startRadius: innerR * 0.98, endCenter: .zero, endRadius: outerR, options: [])
        }
        ctx.restoreGState()

        // Razor-subtle outer bezel hairline (exact v9)
        ctx.saveGState()
        ctx.setStrokeColor(pal.c1.withAlphaComponent(0.14 + bass * 0.14).cgColor)
        ctx.setLineWidth(max(1.0, minDim * 0.0028))
        ctx.strokeEllipse(in: CGRect(x: -outerR + 0.8, y: -outerR + 0.8, width: (outerR - 0.8) * 2, height: (outerR - 0.8) * 2))
        ctx.restoreGState()

        // 3. EXACT v9 DEEP DARK SPEAKER CONE (clipped inside innerR)
        ctx.saveGState()
        ctx.addEllipse(in: CGRect(x: -innerR, y: -innerR, width: innerR * 2, height: innerR * 2))
        ctx.clip()

        let coneCols: [CGColor] = [
            pal.c1.withAlphaComponent(0.10 + bass * 0.12).cgColor,
            NSColor(srgbRed: 0.008, green: 0.025, blue: 0.018, alpha: 0.78).cgColor,
            NSColor(srgbRed: 0.004, green: 0.012, blue: 0.010, alpha: 0.94).cgColor
        ]
        if let cg = CGGradient(colorsSpace: cs, colors: coneCols as CFArray, locations: [0.0, 0.55, 1.0]) {
            ctx.drawRadialGradient(cg, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: innerR, options: [.drawsBeforeStartLocation])
        }

        // 3b. Inner dust-cap dome (dark moody center with crisp thin outline, exact v9!)
        let capCols: [CGColor] = [
            pal.c1.withAlphaComponent(0.22 + bass * 0.14).cgColor,
            NSColor(srgbRed: 0.006, green: 0.024, blue: 0.016, alpha: 0.65).cgColor,
            NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.82).cgColor
        ]
        if let dg = CGGradient(colorsSpace: cs, colors: capCols as CFArray, locations: [0.0, 0.72, 1.0]) {
            ctx.saveGState()
            ctx.addEllipse(in: CGRect(x: -capR, y: -capR, width: capR * 2, height: capR * 2))
            ctx.clip()
            ctx.drawRadialGradient(dg, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: capR, options: [.drawsBeforeStartLocation])
            ctx.restoreGState()
        }
        ctx.setStrokeColor(pal.c1.withAlphaComponent(0.22 + bass * 0.18).cgColor)
        ctx.setLineWidth(max(0.9, minDim * 0.0020))
        ctx.strokeEllipse(in: CGRect(x: -capR, y: -capR, width: capR * 2, height: capR * 2))

        // 3c. RAZOR-SHARP DOUBLE-LAYER LIQUID RIPPLE (exact quadratic spline sampling — ZERO blur/offset!)
        let segs = swHalfBins * 2
        let maxDepth = innerR * 0.38
        var echoPts: [CGPoint] = []
        var mainPts: [CGPoint] = []
        echoPts.reserveCapacity(segs)
        mainPts.reserveCapacity(segs)
        for i in 0..<segs {
            let isRight = i < swHalfBins
            let bIdx = isRight ? i : (segs - 1 - i)
            let ang = .pi * 0.5 - CGFloat(i) / CGFloat(segs) * .pi * 2
            let rEcho = max(capR * 0.28, innerR - 1.8 - swEcho[bIdx] * maxDepth * 1.16)
            let rMain = max(capR * 0.28, innerR - 1.8 - swRipple[bIdx] * maxDepth)
            echoPts.append(CGPoint(x: cos(ang) * rEcho, y: sin(ang) * rEcho))
            mainPts.append(CGPoint(x: cos(ang) * rMain, y: sin(ang) * rMain))
        }

        let mainSampled = sampleSmoothClosedLoop(mainPts, substeps: 4)
        let echoSampled = sampleSmoothClosedLoop(echoPts, substeps: 3)

        // Subtle tinted water-film meniscus between innerR and main curve
        let bandPath = CGMutablePath()
        bandPath.addEllipse(in: CGRect(x: -(innerR + 1), y: -(innerR + 1), width: (innerR + 1) * 2, height: (innerR + 1) * 2))
        bandPath.addPath(mainSampled.path)
        ctx.setFillColor(pal.c1.withAlphaComponent(0.11 + bass * 0.08).cgColor)
        ctx.addPath(bandPath)
        ctx.fillPath(using: .evenOdd)

        // Delayed fainter cyan/accent echo curve + crisp dots
        ctx.saveGState()
        ctx.setBlendMode(.plusLighter)
        ctx.setStrokeColor(pal.c2.withAlphaComponent(0.32).cgColor)
        ctx.setLineWidth(max(1.0, minDim * 0.0020))
        ctx.addPath(echoSampled.path)
        ctx.strokePath()
        drawSubwooferDottedLoop(ctx, pts: echoSampled.samples, dotStep: max(4.2, minDim * 0.0095), dotR: max(0.95, minDim * 0.0018), innerR: innerR, alphaScale: 0.48, color: pal.c2)
        ctx.restoreGState()

        // Primary razor-sharp hairline + gleaming white pearls traced EXACTLY along the same spline
        ctx.saveGState()
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.56).cgColor)
        ctx.setLineWidth(max(1.1, minDim * 0.0022))
        ctx.addPath(mainSampled.path)
        ctx.strokePath()
        drawSubwooferDottedLoop(ctx, pts: mainSampled.samples, dotStep: max(3.4, minDim * 0.0072), dotR: max(1.15, minDim * 0.0022), innerR: innerR, alphaScale: 1.0, color: .white)
        ctx.restoreGState()

        ctx.saveGState()
        ctx.setBlendMode(.plusLighter)

        // Crisp pure-white 4-point diamond stars inside speaker cone (exact v9!)
        for s in swInnerStars {
            let tw = 0.38 + 0.62 * (0.5 + 0.5 * sin(t * s.speed + s.phase))
            let sx = (s.x - 0.5) * innerR * 1.72
            let sy = (s.y - 0.5) * innerR * 1.72
            let sz = s.size * 0.92
            let twW = max(0.75, sz * 0.14)
            let sp = CGMutablePath()
            sp.move(to: CGPoint(x: sx, y: sy - sz))
            sp.addLine(to: CGPoint(x: sx + twW, y: sy - twW))
            sp.addLine(to: CGPoint(x: sx + sz, y: sy))
            sp.addLine(to: CGPoint(x: sx + twW, y: sy + twW))
            sp.addLine(to: CGPoint(x: sx, y: sy + sz))
            sp.addLine(to: CGPoint(x: sx - twW, y: sy + twW))
            sp.addLine(to: CGPoint(x: sx - sz, y: sy))
            sp.addLine(to: CGPoint(x: sx - twW, y: sy - twW))
            sp.closeSubpath()
            ctx.setFillColor(NSColor.white.withAlphaComponent(tw * 0.92).cgColor)
            ctx.addPath(sp)
            ctx.fillPath()
        }
        ctx.restoreGState()

        ctx.restoreGState() // end inner cone clip

        // 4. EXACT v9 RAZOR-THIN SPLIT-COLOR NEON INNER RIM (left c1, right c2 — sleek, NOT chunky!)
        ctx.saveGState()
        ctx.setBlendMode(.plusLighter)
        for isRight in [false, true] {
            let startA: CGFloat = isRight ? -.pi * 0.5 : .pi * 0.5
            let endA: CGFloat = isRight ? .pi * 0.5 : .pi * 1.5
            let col = isRight ? pal.c2 : pal.c1

            ctx.setStrokeColor(col.withAlphaComponent((0.20 + bass * 0.16) * glowBoost).cgColor)
            ctx.setLineWidth(max(5.0, minDim * 0.018) * (0.85 + bass * 0.35))
            ctx.beginPath()
            ctx.addArc(center: .zero, radius: innerR, startAngle: startA, endAngle: endA, clockwise: false)
            ctx.strokePath()

            ctx.setStrokeColor(col.withAlphaComponent(0.95).cgColor)
            ctx.setLineWidth(max(1.6, minDim * 0.0044))
            ctx.beginPath()
            ctx.addArc(center: .zero, radius: innerR, startAngle: startA, endAngle: endA, clockwise: false)
            ctx.strokePath()

            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.45 + bass * 0.25).cgColor)
            ctx.setLineWidth(max(0.7, minDim * 0.0014))
            ctx.beginPath()
            ctx.addArc(center: .zero, radius: innerR, startAngle: startA, endAngle: endA, clockwise: false)
            ctx.strokePath()
        }
        ctx.restoreGState()
        ctx.restoreGState() // end translate(cx, cy)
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
        let centeredVisual = (cfg.style == .radial || cfg.style == .subwoofer)
        let baseY = centeredVisual ? h * 0.80 : h * 0.22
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
