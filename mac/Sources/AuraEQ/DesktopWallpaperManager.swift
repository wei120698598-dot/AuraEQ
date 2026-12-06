import AppKit
import Combine

/// Manages one native borderless desktop-layer NSWindow per connected NSScreen.
/// Automatically re-centers and adapts instantly via NSApplication.didChangeScreenParametersNotification.
final class DesktopWallpaperManager {
    static let shared = DesktopWallpaperManager()

    private struct ScreenSurface {
        let window: NSWindow
        let metalView: MetalWallpaperView
        let overlayView: VisualizerOverlayView
    }

    private var surfaces: [ScreenSurface] = []
    private var frameTimer: Timer?
    private var lastFrameAt: CFTimeInterval = CACurrentMediaTime()
    private var cancellables = Set<AnyCancellable>()

    private init() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenChange),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        ConfigStore.shared.$config
            .receive(on: RunLoop.main)
            .sink { [weak self] cfg in
                self?.applyConfigVisibility(cfg)
            }
            .store(in: &cancellables)
    }

    func start() {
        rebuildWindows()
        startRenderLoop()
    }

    @objc private func handleScreenChange() {
        rebuildWindows()
    }

    func rebuildWindows() {
        for s in surfaces {
            s.window.orderOut(nil)
        }
        surfaces.removeAll()

        let cfg = ConfigStore.shared.config
        let level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) + 1)

        for screen in NSScreen.screens {
            let frame = screen.frame
            let win = NSWindow(
                contentRect: frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            win.level = level
            win.isOpaque = false
            win.backgroundColor = .clear
            win.hasShadow = false
            win.ignoresMouseEvents = true
            win.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
            win.setFrame(frame, display: true)

            let container = NSView(frame: NSRect(origin: .zero, size: frame.size))
            container.wantsLayer = true
            container.autoresizingMask = [.width, .height]

            let metalView = MetalWallpaperView(frame: container.bounds)
            metalView.autoresizingMask = [.width, .height]

            let overlayView = VisualizerOverlayView(frame: container.bounds)
            overlayView.autoresizingMask = [.width, .height]

            container.addSubview(metalView)
            container.addSubview(overlayView)
            win.contentView = container

            if cfg.enabled {
                win.orderBack(nil)
            }

            surfaces.append(ScreenSurface(window: win, metalView: metalView, overlayView: overlayView))
        }
    }

    private func applyConfigVisibility(_ cfg: AuraConfig) {
        if cfg.enabled {
            AudioTapEngine.shared.start()
            for s in surfaces {
                s.metalView.isPaused = false
                s.window.orderBack(nil)
            }
        } else {
            AudioTapEngine.shared.stop()
            for s in surfaces {
                s.metalView.isPaused = true
                s.window.orderOut(nil)
            }
        }
    }

    func updateLyric(text: String, prev: String, next: String, song: String) {
        DispatchQueue.main.async {
            for s in self.surfaces {
                s.overlayView.setLyric(text: text, prev: prev, next: next, song: song)
            }
        }
    }

    func setLyricsActive(_ active: Bool) {
        DispatchQueue.main.async {
            for s in self.surfaces {
                s.overlayView.setLyricsActive(active)
            }
        }
    }

    private func startRenderLoop() {
        frameTimer?.invalidate()
        lastFrameAt = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.frameTimer = timer
    }

    private func tick() {
        let cfg = ConfigStore.shared.config
        guard cfg.enabled else { return }

        let now = CACurrentMediaTime()
        let dt = Float(min(0.05, max(0.001, now - lastFrameAt)))
        lastFrameAt = now

        let snap = AudioTapEngine.shared.sampleFrame(sensitivity: Float(cfg.sensitivity), dt: dt)
        for s in surfaces {
            s.metalView.currentSnapshot = snap
            s.overlayView.updateFrame(snapshot: snap, dt: dt, time: now)
        }
    }
}
