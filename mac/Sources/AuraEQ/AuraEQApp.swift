import AppKit
import SwiftUI

/// Borderless panel that can accept keyboard focus (for the search TextField) without activating the whole app or switching Spaces.
private final class KeyablePanel: NSPanel {
    var onEscape: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }
}

/// Invisible full-screen click-catcher placed directly behind the control panel.
/// First click outside dismisses the panel AND swallows the click so Desktop/Finder is NOT selected
/// and macOS "Click wallpaper to reveal desktop" never flings the panel away.
private final class DismissBackdropPanel: NSPanel {
    var onOutsideClick: (() -> Void)?
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func mouseDown(with event: NSEvent) {
        onOutsideClick?()
    }

    override func rightMouseDown(with event: NSEvent) {
        onOutsideClick?()
    }
}

final class PopoverAnchorState: ObservableObject {
    @Published var arrowX: CGFloat = 184
}

@main
final class AuraEQApp: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var controlPanel: KeyablePanel?
    private var backdropPanels: [DismissBackdropPanel] = []
    private var isPanelOpen = false
    private let anchorState = PopoverAnchorState()

    static func main() {
        let app = NSApplication.shared
        let delegate = AuraEQApp()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let idx = CommandLine.arguments.firstIndex(of: "--demo-showcase") {
            let outDir = idx + 1 < CommandLine.arguments.count
                ? CommandLine.arguments[idx + 1]
                : "/tmp/auraeq_demo"
            runDemoShowcase(outputDir: outDir)
            return
        }
        setupStatusBarAndPopover()
        DesktopWallpaperManager.shared.start()
        if ConfigStore.shared.config.enabled {
            AudioTapEngine.shared.start()
        }
    }

    private func runDemoShowcase(outputDir outDir: String) {
        try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        let w: CGFloat = 1280
        let h: CGFloat = 720
        let screenFrame = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = NSPoint(
            x: screenFrame.origin.x + (screenFrame.width - w) * 0.5,
            y: screenFrame.origin.y + (screenFrame.height - h) * 0.5
        )
        let rect = NSRect(origin: origin, size: NSSize(width: w, height: h))
        let win = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        win.level = .floating
        win.isOpaque = true
        win.backgroundColor = .black
        win.hasShadow = true

        let container = NSView(frame: NSRect(origin: .zero, size: rect.size))
        container.wantsLayer = true
        let metalView = MetalWallpaperView(frame: container.bounds)
        let overlayView = VisualizerOverlayView(frame: container.bounds)
        container.addSubview(metalView)
        container.addSubview(overlayView)
        win.contentView = container
        win.makeKeyAndOrderFront(nil)

        // Save original config so demo never mutates user settings
        let savedCfg = ConfigStore.shared.config
        let start = CACurrentMediaTime()
        var lastT = start
        var lastPhase = -1

        // Convert AppKit bottom-left rect to screencapture top-left screen coordinates
        let scX = Int(rect.origin.x)
        let scY = Int(screenFrame.height - (rect.origin.y + rect.height))
        let movPath = "\(outDir)/demo.mov"
        let scProc = Process()
        scProc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        scProc.arguments = ["-x", "-V", "9", "-R", "\(scX),\(scY),\(Int(w)),\(Int(h))", movPath]
        try? scProc.run()

        let scenes: [(WallpaperPreset, VisualizerStyle, ColorTheme, LyricStyle, String, String, String)] = [
            (.alpine, .bars, .cyber, .particle, "星海随节拍倾泻在桌面之上", "AuraEQ · Native Metal 5K", "preview-nebula.png"),
            (.blackhole, .orbit, .sunset, .neon, "引力光环与重低音同频共振", "AuraEQ · Blackhole × Orbit", "preview-blackhole.png"),
            (.tunnel, .galaxy, .cyber, .wavetext, "穿越超光速声波星系隧道", "AuraEQ · Tunnel × Galaxy", "preview-tunnel.png"),
        ]
        var captured = Set<Int>()

        Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { timer in
            let now = CACurrentMediaTime()
            let elapsed = now - start
            let dt = Float(min(0.05, max(0.001, now - lastT)))
            lastT = now

            if elapsed >= 9.4 {
                timer.invalidate()
                scProc.waitUntilExit()
                ConfigStore.shared.config = savedCfg
                NSApp.terminate(nil)
                return
            }

            let phase = min(2, Int(elapsed / 3.0))
            if phase != lastPhase {
                lastPhase = phase
                let s = scenes[phase]
                ConfigStore.shared.config.enabled = true
                ConfigStore.shared.config.wallpaperPreset = s.0
                ConfigStore.shared.config.style = s.1
                ConfigStore.shared.config.colorTheme = s.2
                ConfigStore.shared.config.lyricStyle = s.3
                ConfigStore.shared.config.showLyrics = true
                ConfigStore.shared.config.bassGlow = 0.9
                ConfigStore.shared.config.opacity = 0.96
                overlayView.setLyric(text: s.4, prev: "", next: "", song: s.5)
            }

            // Synthesize lively 124 BPM musical spectrum + punchy beats for visual showcase
            let beatPhase = fmod(elapsed * (124.0 / 60.0), 1.0)
            let kick = Float(pow(max(0.0, 1.0 - beatPhase * 3.8), 2.2))
            let beatTriggered = beatPhase < 0.035
            var snap = AudioSnapshot()
            for i in 0..<64 {
                let nf = Float(i) / 63.0
                let low = exp(-nf * 4.2) * (0.45 + kick * 0.55)
                let mid = exp(-pow((nf - 0.38) * 4.5, 2)) * Float(0.38 + 0.32 * sin(elapsed * 5.2 + Double(i) * 0.45))
                let hi = exp(-pow((nf - 0.74) * 5.0, 2)) * Float(0.26 + 0.25 * cos(elapsed * 8.4 + Double(i) * 0.7))
                snap.bands[i] = min(1.0, max(0.04, low + mid + hi))
            }
            snap.bass = 0.42 + kick * 0.55
            snap.mid = Float(0.45 + 0.2 * sin(elapsed * 3.5))
            snap.treble = Float(0.35 + 0.2 * cos(elapsed * 6.0))
            snap.beat = kick
            snap.beatTriggered = beatTriggered
            snap.activeFade = 1.0

            metalView.currentSnapshot = snap
            overlayView.updateFrame(snapshot: snap, dt: dt, time: now)

            // Capture a crisp still PNG 1.6s into each scene
            let sceneLocal = elapsed - Double(phase) * 3.0
            if sceneLocal > 1.6 && !captured.contains(phase) {
                captured.insert(phase)
                let pngPath = "\(outDir)/\(scenes[phase].6)"
                let shot = Process()
                shot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                shot.arguments = ["-x", "-R", "\(scX),\(scY),\(Int(w)),\(Int(h))", pngPath]
                try? shot.run()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            QQMusicService.shared.savePlaybackState()
        }
        AudioTapEngine.shared.stop()
    }

    private func setupStatusBarAndPopover() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = item.button {
            let img = NSImage(systemSymbolName: "waveform", accessibilityDescription: "AuraEQ")
            img?.isTemplate = true
            btn.image = img
            btn.action = #selector(togglePopover(_:))
            btn.target = self
            btn.sendAction(on: [.leftMouseDown])
        }
        self.statusItem = item

        let panelSize = NSSize(width: 368, height: 600)
        let panel = KeyablePanel(
            contentRect: NSRect(origin: .zero, size: panelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.onEscape = { [weak self] in self?.closePopover() }

        let hosting = NSHostingController(
            rootView: MenuBarPopoverView(
                anchor: anchorState,
                onClose: { [weak self] in self?.closePopover() },
                onQuit: {
                    MainActor.assumeIsolated {
                        QQMusicService.shared.savePlaybackState()
                    }
                    AudioTapEngine.shared.stop()
                    NSApp.terminate(nil)
                }
            )
        )
        hosting.view.wantsLayer = true
        hosting.view.layer?.backgroundColor = NSColor.clear.cgColor
        panel.contentViewController = hosting
        self.controlPanel = panel
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        if isPanelOpen {
            closePopover()
        } else {
            openPopover()
        }
    }

    private func openPopover() {
        guard let panel = controlPanel, let btn = statusItem?.button, let btnWin = btn.window else { return }

        // Position cleanly right below the menu bar icon, clamped within the active screen
        let btnRect = btnWin.convertToScreen(btn.convert(btn.bounds, to: nil))
        let screen = NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: btnRect.midX, y: btnRect.midY)) }) ?? NSScreen.main
        let vis = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let pw = panel.frame.width
        let ph = panel.frame.height
        let x = max(vis.minX + 8, min(vis.maxX - pw - 8, btnRect.midX - pw * 0.5))
        let y = min(btnRect.minY - ph - 2, vis.maxY - ph - 2)
        anchorState.arrowX = max(28, min(pw - 28, btnRect.midX - x))
        panel.setFrameOrigin(NSPoint(x: x, y: y))

        // Show invisible click-swallowing backdrops across all screens right below the panel (and below the menu bar)
        clearBackdrops()
        let backdropLevel = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue - 1)
        for scr in NSScreen.screens {
            let bd = DismissBackdropPanel(
                contentRect: scr.frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            bd.level = backdropLevel
            bd.isOpaque = false
            // Tiny non-zero alpha guarantees WindowServer routes clicks to this backdrop instead of passing through to Desktop
            bd.backgroundColor = NSColor.black.withAlphaComponent(0.001)
            bd.hasShadow = false
            bd.ignoresMouseEvents = false
            bd.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            bd.onOutsideClick = { [weak self] in self?.closePopover() }
            bd.orderFrontRegardless()
            backdropPanels.append(bd)
        }

        panel.alphaValue = 1.0
        panel.orderFrontRegardless()
        panel.makeKey()
        isPanelOpen = true
    }

    private func closePopover() {
        clearBackdrops()
        controlPanel?.orderOut(nil)
        isPanelOpen = false
    }

    private func clearBackdrops() {
        for bd in backdropPanels {
            bd.orderOut(nil)
        }
        backdropPanels.removeAll()
    }
}
