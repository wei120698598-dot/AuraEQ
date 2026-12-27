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

private struct FerroDroplet {
    var angle: CGFloat
    var dist: CGFloat
    var vDist: CGFloat
    var vAngle: CGFloat
    var radius: CGFloat
    var life: CGFloat
    var colorIdx: Int
}

private struct FlowParticle {
    var x: CGFloat
    var y: CGFloat
    var trail: [CGPoint]
    var age: CGFloat
    var maxAge: CGFloat
    var speed: CGFloat
    var band: Int
    var colorIdx: Int
}

/// Pure native Retina CoreGraphics overlay rendering visualizers + 7 lyric engines at 60fps.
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
    private var terrainHistory: [[CGFloat]] = []
    private var terrainAccum: CGFloat = 0
    private var ferroDroplets: [FerroDroplet] = []
    private var arcSeed: UInt64 = 0x5A17_9C3D
    private var arcTimer: CGFloat = 0
    private var cymaticModeTimer: CGFloat = 0
    private var cymaticN: CGFloat = 5
    private var cymaticM: CGFloat = 3
    private var cymaticTargetN: CGFloat = 5
    private var cymaticTargetM: CGFloat = 3
    private var flowParticles: [FlowParticle] = []
    private var vortexHistory: [[CGFloat]] = []
    private var vortexAccum: CGFloat = 0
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
        // Keep full native Retina sharpness while forcing 8-bit RGBA8Uint (avoids 16-bit RGhA HDR bloat)
        layer?.contentsFormat = .RGBA8Uint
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
            let centered = (cfg.style == .radial || cfg.style == .galaxy || cfg.style == .ferrofluid || cfg.style == .cymatics || cfg.style == .vortex)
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

        // Advance style-specific state
        if cfg.style == .terrain {
            updateTerrainHistory(dt: CGFloat(dt))
        } else if cfg.style == .ferrofluid {
            updateFerroDroplets(dt: CGFloat(dt), snapshot: snapshot, cfg: cfg)
        } else if cfg.style == .arc {
            arcTimer += CGFloat(dt)
            if arcTimer >= 0.036 || snapshot.beatTriggered {
                arcTimer = 0
                arcSeed = arcSeed &* 6364136223846793005 &+ 1442695040888963407
            }
        } else if cfg.style == .cymatics {
            cymaticModeTimer += CGFloat(dt)
            if cymaticModeTimer > 4.2 || (snapshot.beatTriggered && cymaticModeTimer > 1.6) {
                cymaticModeTimer = 0
                let modes: [(CGFloat, CGFloat)] = [(3, 5), (4, 6), (5, 7), (3, 7), (4, 8), (6, 9), (2, 5)]
                let pick = modes[Int.random(in: 0..<modes.count)]
                cymaticTargetM = pick.0
                cymaticTargetN = pick.1
            }
            cymaticM += (cymaticTargetM - cymaticM) * min(1, CGFloat(dt) * 1.4)
            cymaticN += (cymaticTargetN - cymaticN) * min(1, CGFloat(dt) * 1.4)
        } else if cfg.style == .flowfield {
            updateFlowField(dt: CGFloat(dt), w: w, h: h, snapshot: snapshot, cfg: cfg)
        } else if cfg.style == .vortex {
            updateVortexHistory(dt: CGFloat(dt))
        }

        // Smoothly fade lyrics out when built-in player pauses, and back in on resume
        let targetFade: CGFloat = lyricsActive ? 1.0 : 0.0
        lyricFade += (targetFade - lyricFade) * min(1.0, CGFloat(dt) * 6.5)

        let hasVisualizer = (cfg.style != .off && snapshot.activeFade > 0.01)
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

        // Draw visualizer when audio is active and visualizer is not turned off
        if cfg.style != .off && snap.activeFade > 0.01 {
            ctx.saveGState()
            ctx.setAlpha(CGFloat(cfg.opacity) * CGFloat(snap.activeFade))
            drawShockwaves(ctx, glow: CGFloat(cfg.bassGlow))

            switch cfg.style {
            case .bars:
                drawBars(ctx, w: w, h: h, cfg: cfg, pal: pal)
            case .radial:
                drawRadial(ctx, w: w, h: h, cfg: cfg, pal: pal)
            case .djRing:
                drawDJRing(ctx, w: w, h: h, cfg: cfg, pal: pal)
            case .wave:
                drawWave(ctx, w: w, h: h, cfg: cfg, pal: pal)
            case .galaxy:
                drawGalaxy(ctx, w: w, h: h, cfg: cfg, pal: pal)
            case .terrain:
                drawTerrain(ctx, w: w, h: h, cfg: cfg, pal: pal)
            case .ferrofluid:
                drawFerrofluid(ctx, w: w, h: h, cfg: cfg, pal: pal)
            case .arc:
                drawArc(ctx, w: w, h: h, cfg: cfg, pal: pal)
            case .cymatics:
                drawCymatics(ctx, w: w, h: h, cfg: cfg, pal: pal)
            case .flowfield:
                drawFlowField(ctx, w: w, h: h, cfg: cfg, pal: pal)
            case .curtain:
                drawCurtain(ctx, w: w, h: h, cfg: cfg, pal: pal)
            case .vortex:
                drawVortex(ctx, w: w, h: h, cfg: cfg, pal: pal)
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

    private func drawDJRing(_ ctx: CGContext, w: CGFloat, h: CGFloat, cfg: AuraConfig, pal: PaletteColors) {
        let cx = w * 0.5
        let cy = h * 0.5
        let minDim = min(w, h)
        let beat = CGFloat(snap.beat)
        let bass = CGFloat(snap.bass)
        let glowBoost = CGFloat(cfg.bassGlow)
        let pulse = 1.0 + beat * 0.08 * glowBoost + bass * 0.05

        let mainR = minDim * 0.25 * pulse
        coreAngle += lastDt * (0.28 + bass * 0.5)

        ctx.saveGState()

        // 1. Multi-layer neon concentric rings (magenta -> electric blue -> cyan)
        let space = CGColorSpaceCreateDeviceRGB()
        let neonColors: [CGColor] = [
            NSColor(srgbRed: 1.0, green: 0.15, blue: 0.85, alpha: 0.85).cgColor,
            NSColor(srgbRed: 0.35, green: 0.30, blue: 1.0, alpha: 0.78).cgColor,
            NSColor(srgbRed: 0.0, green: 0.92, blue: 1.0, alpha: 0.80).cgColor
        ]
        if let grad = CGGradient(colorsSpace: space, colors: neonColors as CFArray, locations: [0.0, 0.52, 1.0]) {
            let outerR = mainR * 1.62
            ctx.saveGState()
            ctx.addEllipse(in: CGRect(x: cx - outerR, y: cy - outerR, width: outerR * 2, height: outerR * 2))
            ctx.clip()
            ctx.drawLinearGradient(
                grad,
                start: CGPoint(x: cx, y: cy + outerR),
                end: CGPoint(x: cx, y: cy - outerR),
                options: []
            )
            ctx.restoreGState()
        }

        // Dark concentric separator rings for the DJ tunnel look
        let darkRadii: [(scale: CGFloat, lineW: CGFloat)] = [
            (1.48, minDim * 0.055),
            (1.25, minDim * 0.048),
            (1.03, minDim * 0.022)
        ]
        ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.92).cgColor)
        for ring in darkRadii {
            let rr = mainR * ring.scale
            ctx.setLineWidth(ring.lineW)
            ctx.strokeEllipse(in: CGRect(x: cx - rr, y: cy - rr, width: rr * 2, height: rr * 2))
        }

        // Inner dark core disc
        let innerR = mainR * 0.98
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.72).cgColor)
        ctx.fillEllipse(in: CGRect(x: cx - innerR, y: cy - innerR, width: innerR * 2, height: innerR * 2))

        // Crisp magenta/cyan rim outline
        ctx.setStrokeColor(NSColor(srgbRed: 1.0, green: 0.35, blue: 0.95, alpha: 0.9).cgColor)
        ctx.setLineWidth(max(2.0, minDim * 0.004))
        ctx.strokeEllipse(in: CGRect(x: cx - mainR, y: cy - mainR, width: mainR * 2, height: mainR * 2))

        // 2. Inner symmetrical white dot-matrix radial spectrum
        let dotCount = 72
        let half = dotCount / 2
        let maxDots = 7
        let dotR = max(2.2, minDim * 0.0045)
        ctx.setFillColor(NSColor.white.withAlphaComponent(0.95).cgColor)
        for i in 0..<dotCount {
            let angle = CGFloat(i) / CGFloat(dotCount) * .pi * 2 - .pi / 2
            let dist = i < half ? i : dotCount - 1 - i
            let idx = min(barCount - 1, Int(Double(dist) / Double(half) * Double(barCount) * 0.85))
            let val = smooth[idx]
            let steps = max(1, min(maxDots, Int(val * CGFloat(maxDots) + 1.0)))
            for s in 0..<steps {
                let r = innerR - CGFloat(s) * (dotR * 2.55) - dotR * 1.4
                guard r > minDim * 0.05 else { break }
                let x = cx + cos(angle) * r
                let y = cy + sin(angle) * r
                let alpha = max(0.28, 1.0 - CGFloat(s) * 0.11)
                ctx.setFillColor(NSColor.white.withAlphaComponent(alpha).cgColor)
                ctx.fillEllipse(in: CGRect(x: x - dotR, y: y - dotR, width: dotR * 2, height: dotR * 2))
            }
        }

        // 3. Centered horizontal glowing red-orange symmetrical waveform
        let waveW = min(w * 0.82, mainR * 3.1)
        let waveBars = 64
        let stepX = waveW / CGFloat(waveBars)
        let startX = cx - waveW * 0.5
        let maxBarH = minDim * 0.105 * (1.0 + beat * 0.25 * glowBoost)
        let barW = max(2.0, stepX * 0.52)

        for i in 0..<waveBars {
            let norm = abs(CGFloat(i) / CGFloat(waveBars - 1) - 0.5) * 2.0
            let idx = min(barCount - 1, Int(norm * CGFloat(barCount - 1) * 0.9))
            let val = smooth[idx]
            let env = 0.25 + 0.75 * (1.0 - norm * norm * 0.7)
            let barH = max(3.0, val * maxBarH * env)
            let x = startX + CGFloat(i) * stepX + (stepX - barW) * 0.5
            let red = NSColor(srgbRed: 1.0, green: 0.22 + (1.0 - norm) * 0.22, blue: 0.12, alpha: 0.9)
            ctx.setFillColor(red.cgColor)
            let rect = CGRect(x: x, y: cy - barH, width: barW, height: barH * 2)
            let path = CGPath(roundedRect: rect, cornerWidth: barW * 0.5, cornerHeight: barW * 0.5, transform: nil)
            ctx.addPath(path)
            ctx.fillPath()
        }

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

    // MARK: - 5 Bold New Visualizers (Terrain, Ferrofluid, Arc, Cymatics, Kaleido)

    private func updateTerrainHistory(dt: CGFloat) {
        terrainAccum += dt
        guard terrainAccum >= 0.032 || terrainHistory.isEmpty else { return }
        terrainAccum = 0
        let sampleCount = 64
        var row = [CGFloat](repeating: 0, count: sampleCount)
        for i in 0..<sampleCount {
            // Symmetric mountain distribution: bass in the middle peaks, mids/highs along flanks
            let u = CGFloat(i) / CGFloat(sampleCount - 1)
            let distFromCenter = abs(u - 0.5) * 2.0
            let bIdx = min(barCount - 1, Int(distFromCenter * CGFloat(barCount - 1) * 0.85))
            let bPrev = max(0, bIdx - 1)
            let bNext = min(barCount - 1, bIdx + 1)
            let avg = (smooth[bPrev] + smooth[bIdx] * 2.0 + smooth[bNext]) * 0.25
            let env = pow(sin(u * .pi), 1.25)
            // Dual-peak canyon silhouette
            let canyon = 0.55 + 0.45 * sin(u * .pi * 2.0 - .pi * 0.5)
            let ridge = avg * env * (0.65 + 0.35 * (1.0 - canyon * 0.45))
            row[i] = ridge
        }
        terrainHistory.insert(row, at: 0)
        if terrainHistory.count > 28 {
            terrainHistory.removeLast()
        }
    }

    /// 1. 声波山脉 — 3D Perspective Pulsar Ridge (Joy Division × Synthwave Cyber Canyon)
    private func drawTerrain(_ ctx: CGContext, w: CGFloat, h: CGFloat, cfg: AuraConfig, pal: PaletteColors) {
        guard !terrainHistory.isEmpty else { return }
        let rows = terrainHistory.count
        let horizonY = h * 0.38
        let nearY = h * 0.88
        let beat = CGFloat(snap.beat) * CGFloat(cfg.bassGlow)
        let t = CGFloat(currentTime)

        // Draw far-to-near so closer ridges cleanly occlude distant ones
        for rIdx in stride(from: rows - 1, through: 0, by: -1) {
            let row = terrainHistory[rIdx]
            let depth = CGFloat(rIdx) / CGFloat(max(1, rows - 1)) // 0 = front, 1 = horizon
            let persp = pow(1.0 - depth, 1.55)                    // 1 = front, 0 = horizon
            let baseY = horizonY + (nearY - horizonY) * persp
            let rowW = w * (0.42 + 0.56 * persp)
            let startX = (w - rowW) * 0.5
            let maxPeakH = h * (0.045 + 0.19 * persp) * (1.0 + beat * 0.14)
            let count = row.count

            var pts = [CGPoint]()
            pts.reserveCapacity(count)
            var peakPt = CGPoint.zero
            var peakVal: CGFloat = 0

            for i in 0..<count {
                let u = CGFloat(i) / CGFloat(count - 1)
                let x = startX + u * rowW
                let organic = (sin(u * 14.0 + t * 1.4 - CGFloat(rIdx) * 0.35) * 0.5 + 0.5) * 0.08 * pow(sin(u * .pi), 1.5)
                let val = row[i] + organic * CGFloat(snap.activeFade)
                let y = baseY - val * maxPeakH
                let pt = CGPoint(x: x, y: y)
                pts.append(pt)
                if rIdx == 0 && val > peakVal {
                    peakVal = val
                    peakPt = pt
                }
            }

            // Build smooth ridge curve via quadratic midpoints
            let ridgePath = CGMutablePath()
            ridgePath.move(to: pts[0])
            for i in 1..<(count - 1) {
                let mid = CGPoint(x: (pts[i].x + pts[i + 1].x) * 0.5, y: (pts[i].y + pts[i + 1].y) * 0.5)
                ridgePath.addQuadCurve(to: mid, control: pts[i])
            }
            if let last = pts.last { ridgePath.addLine(to: last) }

            // Dark translucent mountain body fill for true 3D occlusion
            let fillPath = ridgePath.mutableCopy()!
            fillPath.addLine(to: CGPoint(x: startX + rowW, y: baseY + h * 0.08))
            fillPath.addLine(to: CGPoint(x: startX, y: baseY + h * 0.08))
            fillPath.closeSubpath()

            ctx.saveGState()
            let occludeAlpha = (0.28 + 0.42 * persp) * (cfg.wallpaperPreset == .transparent ? 0.55 : 0.92)
            ctx.setFillColor(NSColor(red: 0.02, green: 0.03, blue: 0.08, alpha: occludeAlpha).cgColor)
            ctx.addPath(fillPath)
            ctx.fillPath()

            // Glowing ridge crest (additive neon)
            ctx.setBlendMode(.plusLighter)
            let col = paletteColor(pal, min(1, depth * 1.15))
            let lineAlpha = 0.16 + 0.84 * pow(1.0 - depth, 0.8)

            // Outer aura on closer ridges
            if rIdx < 12 {
                let auraFade = 1.0 - CGFloat(rIdx) / 12.0
                ctx.setStrokeColor(col.withAlphaComponent(0.24 * auraFade).cgColor)
                ctx.setLineWidth(4.0 + 3.0 * auraFade)
                ctx.addPath(ridgePath)
                ctx.strokePath()
            }

            // Crisp neon crest
            ctx.setStrokeColor(rIdx == 0 ? NSColor.white.withAlphaComponent(0.95).cgColor : col.withAlphaComponent(lineAlpha).cgColor)
            ctx.setLineWidth(0.9 + 1.45 * persp)
            ctx.addPath(ridgePath)
            ctx.strokePath()
            ctx.restoreGState()

            if rIdx == 0 && snap.beatTriggered && peakVal > 0.35 {
                spawnSpark(x: peakPt.x, y: peakPt.y - 4, color: pal.c1, scale: 1.2)
            }
        }
    }

    private func updateFerroDroplets(dt: CGFloat, snapshot: AudioSnapshot, cfg: AuraConfig) {
        if snapshot.beatTriggered && snapshot.activeFade > 0.15 {
            let burst = Int.random(in: 2...4)
            for _ in 0..<burst {
                guard ferroDroplets.count < 26 else { break }
                ferroDroplets.append(FerroDroplet(
                    angle: CGFloat.random(in: 0..<(CGFloat.pi * 2)),
                    dist: 1.05,
                    vDist: CGFloat.random(in: 0.85...1.95) * (0.7 + CGFloat(snapshot.bass) * 0.8),
                    vAngle: CGFloat.random(in: -0.6...0.6),
                    radius: CGFloat.random(in: 3.5...9.5),
                    life: 1.0,
                    colorIdx: Int.random(in: 0...2)
                ))
            }
        }
        for i in stride(from: ferroDroplets.count - 1, through: 0, by: -1) {
            // Magnetic spring gravity pulls droplets back into the liquid core
            let springPull = (ferroDroplets[i].dist - 0.85) * 4.2
            ferroDroplets[i].vDist -= springPull * dt
            ferroDroplets[i].vDist *= pow(0.32, dt)
            ferroDroplets[i].dist += ferroDroplets[i].vDist * dt
            ferroDroplets[i].angle += ferroDroplets[i].vAngle * dt
            ferroDroplets[i].life -= dt * 0.58
            if ferroDroplets[i].life <= 0 || ferroDroplets[i].dist < 0.78 {
                ferroDroplets.remove(at: i)
            }
        }
    }

    /// 2. 磁流体 — Physical Ferrofluid Liquid-Metal Core with Magnetic Spikes & Tethered Droplets
    private func drawFerrofluid(_ ctx: CGContext, w: CGFloat, h: CGFloat, cfg: AuraConfig, pal: PaletteColors) {
        let cx = w * 0.5
        let cy = h * 0.5
        let minDim = min(w, h)
        let t = CGFloat(currentTime)
        let bass = CGFloat(snap.bass)
        let mid = CGFloat(snap.mid)
        let treble = CGFloat(snap.treble)
        let beat = CGFloat(snap.beat) * CGFloat(cfg.bassGlow)
        let baseR = minDim * 0.145 * (1.0 + beat * 0.13 + bass * 0.08)

        // 1. Background magnetic aura
        ctx.saveGState()
        ctx.setBlendMode(.plusLighter)
        let cs = CGColorSpaceCreateDeviceRGB()
        let auraCols = [
            pal.c1.withAlphaComponent(0.28 + beat * 0.22).cgColor,
            pal.c2.withAlphaComponent(0.12).cgColor,
            NSColor.clear.cgColor,
        ] as CFArray
        if let grad = CGGradient(colorsSpace: cs, colors: auraCols, locations: [0.0, 0.52, 1.0]) {
            ctx.drawRadialGradient(
                grad,
                startCenter: CGPoint(x: cx, y: cy), startRadius: baseR * 0.4,
                endCenter: CGPoint(x: cx, y: cy), endRadius: baseR * 2.55,
                options: []
            )
        }
        ctx.restoreGState()

        // Helper to build organic ferrofluid spike contour
        func buildBlobPath(scale: CGFloat, phaseOff: CGFloat, spikeGain: CGFloat) -> CGMutablePath {
            let segs = 120
            var pts = [CGPoint]()
            pts.reserveCapacity(segs)
            for i in 0..<segs {
                let theta = CGFloat(i) / CGFloat(segs) * .pi * 2
                let sym = i <= segs / 2 ? i : segs - i
                let bIdx = min(barCount - 1, Int(CGFloat(sym) / CGFloat(segs / 2) * CGFloat(barCount - 1) * 0.72))
                let fft = smooth[bIdx]

                // Multi-harmonic standing spikes shaped with power curve for sharp magnetic tips
                let h1 = max(0, sin(theta * 7.0 + t * 2.2 + phaseOff))
                let h2 = max(0, sin(theta * 11.0 - t * 3.1 + phaseOff * 1.4))
                let h3 = max(0, sin(theta * 5.0 + t * 1.3 - phaseOff * 0.7))
                let spikeWave = pow(h1, 2.2) * (0.38 + bass * 0.9)
                    + pow(h2, 2.5) * (0.24 + mid * 0.85)
                    + pow(h3, 1.8) * (0.18 + treble * 0.7)

                let disp = (fft * 0.44 + spikeWave * 0.34) * baseR * spikeGain
                let r = baseR * scale + disp
                pts.append(CGPoint(x: cx + cos(theta) * r, y: cy + sin(theta) * r))
            }
            let path = CGMutablePath()
            let firstMid = CGPoint(x: (pts[segs - 1].x + pts[0].x) * 0.5, y: (pts[segs - 1].y + pts[0].y) * 0.5)
            path.move(to: firstMid)
            for i in 0..<segs {
                let next = pts[(i + 1) % segs]
                let midPt = CGPoint(x: (pts[i].x + next.x) * 0.5, y: (pts[i].y + next.y) * 0.5)
                path.addQuadCurve(to: midPt, control: pts[i])
            }
            path.closeSubpath()
            return path
        }

        let mainPath = buildBlobPath(scale: 1.0, phaseOff: 0, spikeGain: 1.0)
        let rimPath1 = buildBlobPath(scale: 1.035, phaseOff: 0.14, spikeGain: 1.06)
        let rimPath2 = buildBlobPath(scale: 0.975, phaseOff: -0.14, spikeGain: 0.94)

        // 2. Chromatic iridescent outer rims (additive)
        ctx.saveGState()
        ctx.setBlendMode(.plusLighter)
        ctx.setStrokeColor(pal.c3.withAlphaComponent(0.55).cgColor)
        ctx.setLineWidth(5.5)
        ctx.addPath(rimPath1)
        ctx.strokePath()

        ctx.setStrokeColor(pal.c1.withAlphaComponent(0.75).cgColor)
        ctx.setLineWidth(3.0)
        ctx.addPath(rimPath2)
        ctx.strokePath()
        ctx.restoreGState()

        // 3. Obsidian glossy liquid metal core with specular reflection
        ctx.saveGState()
        ctx.addPath(mainPath)
        ctx.clip()

        let coreCols = [
            NSColor(red: 0.16, green: 0.20, blue: 0.34, alpha: 0.96).cgColor,
            NSColor(red: 0.04, green: 0.05, blue: 0.11, alpha: 0.96).cgColor,
            NSColor(red: 0.01, green: 0.01, blue: 0.03, alpha: 0.98).cgColor,
        ] as CFArray
        if let coreGrad = CGGradient(colorsSpace: cs, colors: coreCols, locations: [0.0, 0.45, 1.0]) {
            ctx.drawRadialGradient(
                coreGrad,
                startCenter: CGPoint(x: cx - baseR * 0.32, y: cy - baseR * 0.32),
                startRadius: baseR * 0.04,
                endCenter: CGPoint(x: cx, y: cy),
                endRadius: baseR * 1.45,
                options: [.drawsAfterEndLocation]
            )
        }

        // Inner swirling magnetic ribbon inside the liquid core
        ctx.setBlendMode(.plusLighter)
        let innerPath = buildBlobPath(scale: 0.56, phaseOff: t * 0.9, spikeGain: 0.65)
        ctx.setStrokeColor(pal.c2.withAlphaComponent(0.55 + mid * 0.35).cgColor)
        ctx.setLineWidth(2.2)
        ctx.addPath(innerPath)
        ctx.strokePath()

        // Glossy wet highlight crescent
        ctx.setFillColor(NSColor.white.withAlphaComponent(0.22).cgColor)
        ctx.fillEllipse(in: CGRect(x: cx - baseR * 0.44, y: cy - baseR * 0.46, width: baseR * 0.34, height: baseR * 0.20))
        ctx.restoreGState()

        // 4. Crisp white-tinted rim highlight
        ctx.saveGState()
        ctx.setBlendMode(.plusLighter)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.85).cgColor)
        ctx.setLineWidth(1.4)
        ctx.addPath(mainPath)
        ctx.strokePath()

        // 5. Escaping & magnetically returning ferrofluid droplets with glowing tethers
        let palCols = [pal.c1, pal.c2, pal.c3]
        for d in ferroDroplets {
            let rDist = baseR * d.dist
            let dx = cx + cos(d.angle) * rDist
            let dy = cy + sin(d.angle) * rDist
            let col = palCols[d.colorIdx]
            let alpha = min(1.0, d.life * 1.4)

            // Liquid tether when near the core
            if d.dist < 1.65 {
                let ax = cx + cos(d.angle) * (baseR * 0.98)
                let ay = cy + sin(d.angle) * (baseR * 0.98)
                ctx.setStrokeColor(col.withAlphaComponent(0.45 * alpha).cgColor)
                ctx.setLineWidth(max(1.0, d.radius * 0.36 * (1.7 - d.dist)))
                ctx.beginPath()
                ctx.move(to: CGPoint(x: ax, y: ay))
                ctx.addLine(to: CGPoint(x: dx, y: dy))
                ctx.strokePath()
            }

            let rr = d.radius * (0.65 + 0.35 * alpha)
            ctx.setFillColor(col.withAlphaComponent(0.35 * alpha).cgColor)
            ctx.fillEllipse(in: CGRect(x: dx - rr * 1.8, y: dy - rr * 1.8, width: rr * 3.6, height: rr * 3.6))
            ctx.setFillColor(NSColor.white.withAlphaComponent(0.92 * alpha).cgColor)
            ctx.fillEllipse(in: CGRect(x: dx - rr, y: dy - rr, width: rr * 2, height: rr * 2))
        }
        ctx.restoreGState()
    }

    private func nextArcRand(_ state: inout UInt64) -> CGFloat {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        let v = Double((state >> 33) & 0x7FFF_FFFF) / Double(0x7FFF_FFFF)
        return CGFloat(v * 2.0 - 1.0) // -1 ... +1
    }

    /// 3. 高压电弧 — Tesla Fractal Lightning Bridge Driven by Live FFT Spectrum
    private func drawArc(_ ctx: CGContext, w: CGFloat, h: CGFloat, cfg: AuraConfig, pal: PaletteColors) {
        let leftX = w * 0.09
        let rightX = w * 0.91
        let midY = h * 0.54
        let span = rightX - leftX
        let bass = CGFloat(snap.bass)
        let beat = CGFloat(snap.beat) * CGFloat(cfg.bassGlow)
        let t = CGFloat(currentTime)
        var rng = arcSeed

        ctx.saveGState()
        ctx.setBlendMode(.plusLighter)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        // Draw twin Tesla electrode nodes on left & right
        let nodeR = (14.0 + bass * 16.0 + beat * 12.0)
        for nx in [leftX, rightX] {
            let cs = CGColorSpaceCreateDeviceRGB()
            let cols = [
                NSColor.white.withAlphaComponent(0.95).cgColor,
                pal.c1.withAlphaComponent(0.55).cgColor,
                pal.c2.withAlphaComponent(0.15).cgColor,
                NSColor.clear.cgColor,
            ] as CFArray
            if let g = CGGradient(colorsSpace: cs, colors: cols, locations: [0, 0.25, 0.6, 1]) {
                ctx.drawRadialGradient(
                    g,
                    startCenter: CGPoint(x: nx, y: midY), startRadius: 1,
                    endCenter: CGPoint(x: nx, y: midY), endRadius: nodeR * 2.8,
                    options: []
                )
            }
            ctx.setStrokeColor(pal.c1.withAlphaComponent(0.65).cgColor)
            ctx.setLineWidth(1.4)
            ctx.strokeEllipse(in: CGRect(x: nx - nodeR, y: midY - nodeR, width: nodeR * 2, height: nodeR * 2))
        }

        // 4 layered high-voltage plasma bolts
        let boltConfigs: [(NSColor, CGFloat, CGFloat, CGFloat)] = [
            (pal.c1, 1.00, 1.00, 0.0),
            (pal.c2, 0.78, -0.82, 1.7),
            (pal.c3, 0.62, 0.65, 3.1),
            (.white, 0.45, -0.45, 4.5),
        ]

        let segs = 64
        for (bIdx, (color, ampScale, dirSign, phase)) in boltConfigs.enumerated() {
            var pts = [CGPoint]()
            pts.reserveCapacity(segs + 1)
            var branchOrigins: [(CGPoint, CGFloat)] = []

            for i in 0...segs {
                let u = CGFloat(i) / CGFloat(segs)
                let x = leftX + u * span
                let env = sin(u * .pi)
                let fftIdx = min(barCount - 1, Int(u * CGFloat(barCount - 1)))
                let fft = smooth[fftIdx]

                // Macro envelope shaped by spectrum + high-voltage fractal jaggedness
                let macroY = dirSign * fft * h * 0.20 * ampScale * env
                    + sin(u * 9.0 + t * 5.0 + phase) * h * 0.025 * env
                let jitterAmp = (10.0 + fft * h * 0.13 + beat * 28.0) * env * ampScale
                let jitter = nextArcRand(&rng) * jitterAmp
                let y = midY + macroY + jitter
                let pt = CGPoint(x: x, y: y)
                pts.append(pt)

                if bIdx < 2 && i > 6 && i < segs - 6 && fft > 0.34 && nextArcRand(&rng) > 0.62 {
                    branchOrigins.append((pt, fft))
                }
            }

            let path = CGMutablePath()
            path.move(to: pts[0])
            for i in 1...segs { path.addLine(to: pts[i]) }

            // 3-pass plasma glow: wide halo -> saturated bolt -> incandescent white core
            ctx.setStrokeColor(color.withAlphaComponent(0.16 + beat * 0.14).cgColor)
            ctx.setLineWidth(11.0 * ampScale + beat * 5.0)
            ctx.addPath(path)
            ctx.strokePath()

            ctx.setStrokeColor(color.withAlphaComponent(0.75).cgColor)
            ctx.setLineWidth(3.0 * ampScale + beat * 1.4)
            ctx.addPath(path)
            ctx.strokePath()

            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.92).cgColor)
            ctx.setLineWidth(max(0.9, 1.3 * ampScale))
            ctx.addPath(path)
            ctx.strokePath()

            // Forked secondary lightning branches
            for (origin, energy) in branchOrigins.prefix(5) {
                let bPath = CGMutablePath()
                bPath.move(to: origin)
                var cur = origin
                let upDown: CGFloat = nextArcRand(&rng) >= 0 ? 1 : -1
                let steps = 5
                for s in 0..<steps {
                    let decay = 1.0 - CGFloat(s) / CGFloat(steps)
                    cur.x += nextArcRand(&rng) * 34.0 * decay + (cur.x < w * 0.5 ? 10 : -10)
                    cur.y += upDown * (14.0 + energy * 32.0) * decay + nextArcRand(&rng) * 14.0
                    bPath.addLine(to: cur)
                }
                ctx.setStrokeColor(color.withAlphaComponent(0.32).cgColor)
                ctx.setLineWidth(4.0)
                ctx.addPath(bPath)
                ctx.strokePath()

                ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.82).cgColor)
                ctx.setLineWidth(1.0)
                ctx.addPath(bPath)
                ctx.strokePath()

                if snap.beatTriggered && Double.random(in: 0...1) < 0.35 {
                    spawnSpark(x: cur.x, y: cur.y, color: color, scale: 1.3)
                }
            }
        }
        ctx.restoreGState()
    }

    /// 4. 声学共振 — Chladni Standing-Wave Cymatics Acoustic Resonance Plate
    private func drawCymatics(_ ctx: CGContext, w: CGFloat, h: CGFloat, cfg: AuraConfig, pal: PaletteColors) {
        let cx = w * 0.5
        let cy = h * 0.5
        let maxR = min(w, h) * 0.34
        let t = CGFloat(currentTime)
        let bass = CGFloat(snap.bass)
        let mid = CGFloat(snap.mid)
        let treble = CGFloat(snap.treble)
        let beat = CGFloat(snap.beat) * CGFloat(cfg.bassGlow)
        let m = cymaticM
        let n = cymaticN

        ctx.saveGState()
        ctx.setBlendMode(.plusLighter)

        // Outer resonant plate boundary
        let plateR = maxR * (1.0 + beat * 0.04)
        ctx.setStrokeColor(pal.c1.withAlphaComponent(0.28 + beat * 0.25).cgColor)
        ctx.setLineWidth(1.3)
        ctx.strokeEllipse(in: CGRect(x: cx - plateR, y: cy - plateR, width: plateR * 2, height: plateR * 2))

        // 1. Harmonic standing-wave nodal contour ribbons (7 layered interference modes)
        let layers = 7
        let segs = 144
        for l in 0..<layers {
            let frac = CGFloat(l + 1) / CGFloat(layers)
            let ringR = maxR * (0.20 + frac * 0.78)
            let rot = t * (l % 2 == 0 ? 0.18 : -0.14) + CGFloat(l) * 0.35
            let col = paletteColor(pal, frac)
            let bandIdx = min(barCount - 1, Int(frac * 58))
            let bandAmp = smooth[bandIdx]

            let path = CGMutablePath()
            for i in 0...segs {
                let theta = CGFloat(i) / CGFloat(segs) * .pi * 2
                // Chladni standing wave interference
                let waveA = cos(n * (theta + rot)) * sin(m * frac * .pi)
                let waveB = cos(m * (theta - rot * 0.7)) * sin(n * frac * .pi)
                let nodal = (waveA + waveB * 0.75) * (0.14 + bandAmp * 0.24 + bass * 0.12)
                let fine = cos((n + m) * theta + t * 1.6) * treble * 0.055
                let r = ringR * (1.0 + nodal + fine)
                let pt = CGPoint(x: cx + cos(theta) * r, y: cy + sin(theta) * r)
                if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
            }
            path.closeSubpath()

            // Soft glow + crisp nodal silk line
            ctx.setStrokeColor(col.withAlphaComponent(0.16 + bandAmp * 0.22).cgColor)
            ctx.setLineWidth(4.2)
            ctx.addPath(path)
            ctx.strokePath()

            ctx.setStrokeColor(col.withAlphaComponent(0.55 + bandAmp * 0.4).cgColor)
            ctx.setLineWidth(1.25)
            ctx.addPath(path)
            ctx.strokePath()
        }

        // 2. Resonant Chladni sand particles locked onto nodal contours (288 glowing grains)
        let radialRings = 12
        let angularPts = 24
        for ri in 1...radialRings {
            let rNorm = CGFloat(ri) / CGFloat(radialRings)
            let col = paletteColor(pal, rNorm)
            for ai in 0..<angularPts {
                let baseTheta = CGFloat(ai) / CGFloat(angularPts) * .pi * 2 + t * 0.12 * (ri % 2 == 0 ? 1 : -1)
                let chladni = cos(n * baseTheta) * sin(m * rNorm * .pi) + cos(m * baseTheta) * sin(n * rNorm * .pi)
                // Grains vibrate away from antinodes and settle tightly near nodal lines (chladni ≈ 0)
                let settle = max(0, 1.0 - abs(chladni) * 1.15)
                let displacedR = maxR * (rNorm + chladni * 0.075 * (0.5 + mid))
                let px = cx + cos(baseTheta) * displacedR
                let py = cy + sin(baseTheta) * displacedR
                let dotR = (1.1 + settle * 2.1) * (0.85 + beat * 0.4)
                let alpha = 0.22 + settle * 0.78

                ctx.setFillColor((settle > 0.72 ? NSColor.white : col).withAlphaComponent(alpha).cgColor)
                ctx.fillEllipse(in: CGRect(x: px - dotR, y: py - dotR, width: dotR * 2, height: dotR * 2))
            }
        }
        ctx.restoreGState()
    }

    // MARK: - 4 Pure-Physics Visualizers (FlowField, Curtain, Vortex, Oscilloscope)

    private func makeFlowParticle(w: CGFloat, h: CGFloat, randomAge: Bool) -> FlowParticle {
        let x = CGFloat.random(in: 0...max(1, w))
        let y = CGFloat.random(in: (h * 0.14)...max(h * 0.15, h * 0.90))
        let maxAge = CGFloat.random(in: 2.2...5.2)
        return FlowParticle(
            x: x, y: y,
            trail: [CGPoint(x: x, y: y)],
            age: randomAge ? CGFloat.random(in: 0...maxAge) : 0,
            maxAge: maxAge,
            speed: CGFloat.random(in: 65...155),
            band: Int.random(in: 0..<barCount),
            colorIdx: Int.random(in: 0...2)
        )
    }

    private func updateFlowField(dt: CGFloat, w: CGFloat, h: CGFloat, snapshot: AudioSnapshot, cfg: AuraConfig) {
        guard w > 40, h > 40 else { return }
        let targetCount = 240
        if flowParticles.count < targetCount {
            for _ in flowParticles.count..<targetCount {
                flowParticles.append(makeFlowParticle(w: w, h: h, randomAge: true))
            }
        }
        let t = CGFloat(currentTime)
        let bass = CGFloat(snapshot.bass)
        let mid = CGFloat(snapshot.mid)
        let beat = CGFloat(snapshot.beat) * CGFloat(cfg.bassGlow)
        let speedBoost = 0.72 + mid * 1.45 + beat * 1.35

        for i in 0..<flowParticles.count {
            flowParticles[i].age += dt
            let px = flowParticles[i].x
            let py = flowParticles[i].y
            let nx = (px / w) * 3.2
            let ny = (py / h) * 2.4

            // Smooth curl-like vector field perturbed by bass swirl
            let swirl = 1.0 + bass * 0.85
            let ang = sin(nx * 1.9 + t * 0.42) * cos(ny * 1.7 - t * 0.34) * .pi * 2.0 * swirl
                + cos((nx - ny) * 1.3 + t * 0.28) * .pi * 0.85
            let bandBoost = 0.65 + smooth[flowParticles[i].band] * 1.65
            let spd = flowParticles[i].speed * speedBoost * bandBoost

            let newX = px + cos(ang) * spd * dt
            let newY = py + sin(ang) * spd * dt
            flowParticles[i].x = newX
            flowParticles[i].y = newY
            flowParticles[i].trail.append(CGPoint(x: newX, y: newY))
            if flowParticles[i].trail.count > 12 {
                flowParticles[i].trail.removeFirst()
            }

            if flowParticles[i].age >= flowParticles[i].maxAge ||
                newX < -30 || newX > w + 30 || newY < -30 || newY > h + 30 {
                flowParticles[i] = makeFlowParticle(w: w, h: h, randomAge: false)
            }
        }
    }

    /// 5. 流体场线 — Refik Anadol Curl-Noise Vector Flow Field
    private func drawFlowField(_ ctx: CGContext, w: CGFloat, h: CGFloat, cfg: AuraConfig, pal: PaletteColors) {
        guard !flowParticles.isEmpty else { return }
        let palCols = [pal.c1, pal.c2, pal.c3]
        let treble = CGFloat(snap.treble)

        ctx.saveGState()
        ctx.setBlendMode(.plusLighter)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        for p in flowParticles {
            let cnt = p.trail.count
            guard cnt >= 2 else { continue }
            let lifeFrac = p.age / max(0.01, p.maxAge)
            let fade = sin(min(1, max(0, lifeFrac)) * .pi)
            let energy = smooth[p.band]
            let alpha = fade * (0.28 + energy * 0.62)
            guard alpha > 0.02 else { continue }

            let col = palCols[p.colorIdx]
            let path = CGMutablePath()
            path.move(to: p.trail[0])
            for k in 1..<cnt { path.addLine(to: p.trail[k]) }

            // Soft silk filament glow
            ctx.setStrokeColor(col.withAlphaComponent(alpha * 0.30).cgColor)
            ctx.setLineWidth(3.6 + energy * 2.2)
            ctx.addPath(path)
            ctx.strokePath()

            // Crisp luminous stream core
            ctx.setStrokeColor(col.withAlphaComponent(alpha * 0.92).cgColor)
            ctx.setLineWidth(1.0 + energy * 0.9)
            ctx.addPath(path)
            ctx.strokePath()

            // Subtle bright leading spark on energetic filaments
            if energy > 0.38, let head = p.trail.last {
                let r = 1.2 + energy * 1.4 + treble * 0.8
                ctx.setFillColor(NSColor.white.withAlphaComponent(alpha * 0.9).cgColor)
                ctx.fillEllipse(in: CGRect(x: head.x - r, y: head.y - r, width: r * 2, height: r * 2))
            }
        }
        ctx.restoreGState()
    }

    /// 6. 极光光幕 — Volumetric 3D-Folded Arctic Aurora Borealis Curtains Converging to Magnetic Zenith
    private func drawCurtain(_ ctx: CGContext, w: CGFloat, h: CGFloat, cfg: AuraConfig, pal: PaletteColors) {
        let t = CGFloat(currentTime)
        let bass = CGFloat(snap.bass)
        let mid = CGFloat(snap.mid)
        let treble = CGFloat(snap.treble)
        let beat = CGFloat(snap.beat) * CGFloat(cfg.bassGlow)

        // Magnetic zenith high above screen center: gives monumental wide-angle Arctic sky perspective
        let zenith = CGPoint(x: w * 0.5, y: -h * 1.05)

        // 3 sweeping 3D folded curtains (far -> mid -> near)
        let curtains: [(baseY: CGFloat, rayH: CGFloat, alpha: CGFloat, phase: CGFloat, speed: CGFloat, foldAmp: CGFloat, botCol: NSColor, midCol: NSColor, topCol: NSColor)] = [
            (h * 0.52, h * 0.42, 0.52, 0.4, 0.36, 0.065, pal.c2, pal.c3, pal.c3),
            (h * 0.62, h * 0.46, 0.78, 2.3, 0.48, 0.080, pal.c1, pal.c2, pal.c3),
            (h * 0.72, h * 0.50, 1.00, 4.1, 0.60, 0.055, pal.c1, pal.c1, pal.c2),
        ]

        let segs = 76
        let altBands = 14

        ctx.saveGState()
        ctx.setBlendMode(.plusLighter)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        for c in curtains {
            var basePts = [CGPoint]()
            var dirs = [CGPoint]()
            var heights = [CGFloat]()
            var energies = [CGFloat]()
            basePts.reserveCapacity(segs)
            dirs.reserveCapacity(segs)
            heights.reserveCapacity(segs)
            energies.reserveCapacity(segs)

            for i in 0..<segs {
                let u = CGFloat(i) / CGFloat(segs - 1)
                // Smooth 5-tap averaged FFT so aurora flows like silk instead of jagged spikes
                let centerIdx = Int(u * CGFloat(barCount - 1))
                var fftSum: CGFloat = 0
                var weightSum: CGFloat = 0
                for k in -2...2 {
                    let idx = min(barCount - 1, max(0, centerIdx + k))
                    let wt: CGFloat = (k == 0) ? 3.0 : (abs(k) == 1 ? 2.0 : 1.0)
                    fftSum += smooth[idx] * wt
                    weightSum += wt
                }
                let fft = fftSum / weightSum

                // 3D sweeping S-curve ribbon fold
                let wave1 = sin(u * 5.2 + t * c.speed + c.phase)
                let wave2 = cos(u * 2.7 - t * c.speed * 0.65 + c.phase * 1.4)
                let wave3 = sin(u * 9.5 - t * c.speed * 1.35 + c.phase * 0.7)
                let x = -w * 0.08 + u * (w * 1.16) + wave1 * w * c.foldAmp
                let y = c.baseY
                    + wave1 * h * 0.068
                    + wave2 * h * 0.052
                    + wave3 * h * 0.018
                    - fft * h * 0.095 * (0.75 + bass * 0.45)

                let pt = CGPoint(x: x, y: y)
                let dx = zenith.x - x
                let dy = zenith.y - y
                let len = max(1, hypot(dx, dy))
                let dir = CGPoint(x: dx / len, y: dy / len)

                // Height modulated by FFT + travelling geomagnetic shimmer + edge taper
                let edgeEnv = 0.35 + 0.65 * pow(sin(u * .pi), 0.45)
                let shimmer = 0.65 + 0.35 * sin(u * 17.0 + t * 1.65 + c.phase)
                let localH = c.rayH * edgeEnv * (0.48 + fft * 0.85 + beat * 0.20) * shimmer

                basePts.append(pt)
                dirs.append(dir)
                heights.append(localH)
                energies.append(fft)
            }

            // 1. Continuous Volumetric Silk Ribbon: 14 stacked seamless altitude bands (ZERO vertical seams!)
            for b in 0..<altBands {
                let v0 = pow(CGFloat(b) / CGFloat(altBands), 1.45)
                let v1 = pow(CGFloat(b + 1) / CGFloat(altBands), 1.45)
                let vMid = (v0 + v1) * 0.5

                let poly = CGMutablePath()
                // Bottom edge of this altitude slice
                for i in 0..<segs {
                    let h0 = heights[i] * v0
                    let p = CGPoint(x: basePts[i].x + dirs[i].x * h0, y: basePts[i].y + dirs[i].y * h0)
                    if i == 0 { poly.move(to: p) } else { poly.addLine(to: p) }
                }
                // Top edge of this altitude slice (reversed)
                for i in stride(from: segs - 1, through: 0, by: -1) {
                    let h1 = heights[i] * v1
                    let p = CGPoint(x: basePts[i].x + dirs[i].x * h1, y: basePts[i].y + dirs[i].y * h1)
                    poly.addLine(to: p)
                }
                poly.closeSubpath()

                // Physical altitude emission color: nitrogen pink/accent fringe at very bottom -> bright oxygen body -> ethereal upper mist
                let col: NSColor
                if vMid < 0.08 && bass > 0.25 {
                    col = lerpColor(pal.c3, c.botCol, vMid / 0.08)
                } else if vMid < 0.48 {
                    col = lerpColor(c.botCol, c.midCol, (vMid - 0.08) / 0.40)
                } else {
                    col = lerpColor(c.midCol, c.topCol, (vMid - 0.48) / 0.52)
                }

                // Brightest near the lower ionization edge (v ≈ 0.06..0.20), softly dissolving into the upper sky
                let vertProfile = pow(1.0 - vMid, 1.75) * (0.45 + 0.55 * min(1.0, vMid / 0.09))
                let bandAlpha = (0.055 + mid * 0.045 + beat * 0.035) * vertProfile * c.alpha

                ctx.setFillColor(col.withAlphaComponent(bandAlpha).cgColor)
                ctx.addPath(poly)
                ctx.fillPath()
            }

            // 2. Soft Zenith-Aligned Magnetic Shimmer Pleats (feathered light shafts dancing inside the curtain)
            for i in stride(from: 2, to: segs - 2, by: 2) {
                let u = CGFloat(i) / CGFloat(segs - 1)
                let shimmerWave = sin(u * 26.0 - t * 2.1 + c.phase) * 0.5 + 0.5
                let e = energies[i]
                let strength = shimmerWave * (0.35 + e * 0.95 + treble * 0.35)
                guard strength > 0.32 else { continue }

                let p0 = basePts[i]
                let shaftLen = heights[i] * (0.42 + strength * 0.46)
                let p1 = CGPoint(x: p0.x + dirs[i].x * shaftLen, y: p0.y + dirs[i].y * shaftLen)
                let shaftCol = lerpColor(c.botCol, c.midCol, 0.35)
                let a = (strength - 0.30) * 0.085 * c.alpha

                // Wide feathery atmospheric shaft
                ctx.setStrokeColor(shaftCol.withAlphaComponent(a).cgColor)
                ctx.setLineWidth(26.0 + e * 22.0)
                ctx.beginPath()
                ctx.move(to: p0)
                ctx.addLine(to: p1)
                ctx.strokePath()

                // Softer inner luminous ray
                let pMid = CGPoint(x: p0.x + dirs[i].x * shaftLen * 0.55, y: p0.y + dirs[i].y * shaftLen * 0.55)
                ctx.setStrokeColor(c.botCol.withAlphaComponent(a * 1.35).cgColor)
                ctx.setLineWidth(8.0 + e * 8.0)
                ctx.beginPath()
                ctx.move(to: p0)
                ctx.addLine(to: pMid)
                ctx.strokePath()
            }

            // 3. Soft Diffused Lower Ionization Rim (NO harsh 1px polyline)
            let rimPath = CGMutablePath()
            rimPath.move(to: basePts[0])
            for i in 1..<(segs - 1) {
                let midPt = CGPoint(x: (basePts[i].x + basePts[i + 1].x) * 0.5, y: (basePts[i].y + basePts[i + 1].y) * 0.5)
                rimPath.addQuadCurve(to: midPt, control: basePts[i])
            }
            if let last = basePts.last { rimPath.addLine(to: last) }

            ctx.setStrokeColor(c.botCol.withAlphaComponent((0.10 + beat * 0.08) * c.alpha).cgColor)
            ctx.setLineWidth(22.0)
            ctx.addPath(rimPath)
            ctx.strokePath()

            ctx.setStrokeColor(c.botCol.withAlphaComponent((0.22 + beat * 0.14) * c.alpha).cgColor)
            ctx.setLineWidth(7.5)
            ctx.addPath(rimPath)
            ctx.strokePath()

            ctx.setStrokeColor(NSColor.white.withAlphaComponent((0.18 + treble * 0.22) * c.alpha).cgColor)
            ctx.setLineWidth(2.2)
            ctx.addPath(rimPath)
            ctx.strokePath()
        }

        ctx.restoreGState()
    }

    private func updateVortexHistory(dt: CGFloat) {
        vortexAccum += dt
        guard vortexAccum >= 0.044 || vortexHistory.isEmpty else { return }
        vortexAccum = 0
        let sampleCount = 72
        var ring = [CGFloat](repeating: 0, count: sampleCount)
        for i in 0..<sampleCount {
            let sym = i <= sampleCount / 2 ? i : sampleCount - i
            let bIdx = min(barCount - 1, Int(CGFloat(sym) / CGFloat(sampleCount / 2) * CGFloat(barCount - 1) * 0.8))
            ring[i] = smooth[bIdx]
        }
        vortexHistory.insert(ring, at: 0)
        if vortexHistory.count > 22 {
            vortexHistory.removeLast()
        }
    }

    /// 7. 回声光环 — 3D Depth-Echo Acoustic Vortex Rings Rushing Toward Viewer
    private func drawVortex(_ ctx: CGContext, w: CGFloat, h: CGFloat, cfg: AuraConfig, pal: PaletteColors) {
        guard !vortexHistory.isEmpty else { return }
        let cx = w * 0.5
        let cy = h * 0.5
        let minDim = min(w, h)
        let t = CGFloat(currentTime)
        let beat = CGFloat(snap.beat) * CGFloat(cfg.bassGlow)
        let total = vortexHistory.count

        ctx.saveGState()
        ctx.setBlendMode(.plusLighter)

        // Draw deepest (newest) to closest (oldest) so echoes expand outward in 3D space
        for rIdx in 0..<total {
            let ring = vortexHistory[rIdx]
            let z = CGFloat(rIdx) / CGFloat(max(1, total - 1)) // 0 = deep center, 1 = foreground edge
            let persp = pow(z, 1.55)
            let baseR = minDim * (0.045 + persp * 0.52) * (1.0 + beat * 0.04)
            let rot = t * 0.25 + z * 1.45
            let col = paletteColor(pal, z)

            // Fade in cleanly from the abyss, stay vivid in mid-field, fade out before screen edge
            let edgeFade = z < 0.12 ? (z / 0.12) : (z > 0.80 ? max(0, (1.0 - z) / 0.20) : 1.0)
            let alpha = (0.20 + 0.75 * edgeFade)

            let segs = ring.count
            var pts = [CGPoint]()
            pts.reserveCapacity(segs)
            for i in 0..<segs {
                let theta = CGFloat(i) / CGFloat(segs) * .pi * 2 + rot
                let amp = ring[i] * minDim * (0.018 + persp * 0.095)
                let r = baseR + amp
                pts.append(CGPoint(x: cx + cos(theta) * r, y: cy + sin(theta) * r))
            }

            let path = CGMutablePath()
            let firstMid = CGPoint(x: (pts[segs - 1].x + pts[0].x) * 0.5, y: (pts[segs - 1].y + pts[0].y) * 0.5)
            path.move(to: firstMid)
            for i in 0..<segs {
                let next = pts[(i + 1) % segs]
                let midPt = CGPoint(x: (pts[i].x + next.x) * 0.5, y: (pts[i].y + next.y) * 0.5)
                path.addQuadCurve(to: midPt, control: pts[i])
            }
            path.closeSubpath()

            // Wide depth halo
            ctx.setStrokeColor(col.withAlphaComponent(alpha * 0.24).cgColor)
            ctx.setLineWidth(2.8 + persp * 5.0)
            ctx.addPath(path)
            ctx.strokePath()

            // Crisp luminous echo ring
            ctx.setStrokeColor((rIdx == 0 ? NSColor.white : col).withAlphaComponent(alpha).cgColor)
            ctx.setLineWidth(0.9 + persp * 1.5)
            ctx.addPath(path)
            ctx.strokePath()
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
        let centeredVisual = (cfg.style == .radial || cfg.style == .ferrofluid || cfg.style == .cymatics || cfg.style == .vortex)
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
