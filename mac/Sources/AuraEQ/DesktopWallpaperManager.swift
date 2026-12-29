import AppKit
import Combine

/// Manages desktop-layer live wallpapers across all connected displays and macOS Spaces
/// using a "1 shared live renderer + lightweight per-Space shells" architecture:
/// - Only ONE MetalWallpaperView + VisualizerOverlayView exists per physical display.
/// - Each visited Desktop Space gets a lightweight Space-bound NSWindow (no `.canJoinAllSpaces`)
///   so macOS natively slides wallpapers with their Spaces instead of flashing the bare desktop.
/// - Inactive Space shells share a single half-resolution CGImage (~4-6 MB) on their backing CALayer.
/// - The live renderer seamlessly reparents into whichever Space shell is currently active,
///   and automatically pauses while inside Fullscreen App Spaces.
final class DesktopWallpaperManager {
    static let shared = DesktopWallpaperManager()

    private final class DisplayRig {
        let liveContainer: NSView
        let metalView: MetalWallpaperView
        var hexDeskWebView: HexDeskWebView?
        var subwooferWebView: SubwooferWebView?
        let topFadeView: TopEdgeFadeView
        let overlayView: VisualizerOverlayView
        var shells: [NSWindow] = []
        weak var activeShell: NSWindow?
        var sharedSnapshot: CGImage?
        var lastSnapshotAt: CFTimeInterval = 0
        var isLiveActive: Bool = false

        init(frame: NSRect) {
            let size = frame.size
            let container = NSView(frame: NSRect(origin: .zero, size: size))
            container.wantsLayer = true
            container.autoresizingMask = [.width, .height]

            let metal = MetalWallpaperView(frame: container.bounds)
            metal.autoresizingMask = [.width, .height]

            let fade = TopEdgeFadeView(frame: container.bounds)
            fade.autoresizingMask = [.width, .height]
            fade.isHidden = (ConfigStore.shared.config.wallpaperPreset == .transparent)

            let overlay = VisualizerOverlayView(frame: container.bounds)
            overlay.autoresizingMask = [.width, .height]

            container.addSubview(metal)
            container.addSubview(fade)
            container.addSubview(overlay)

            self.liveContainer = container
            self.metalView = metal
            self.topFadeView = fade
            self.overlayView = overlay

            let cfg = ConfigStore.shared.config
            syncWebViews(enabled: cfg.enabled, preset: cfg.wallpaperPreset, style: cfg.style)
        }

        func syncWebViews(enabled: Bool, preset: WallpaperPreset, style: VisualizerStyle) {
            let needHex = enabled && preset == .hexDesk
            if needHex {
                if hexDeskWebView == nil {
                    let hexWeb = HexDeskWebView(frame: liveContainer.bounds)
                    hexWeb.autoresizingMask = [.width, .height]
                    liveContainer.addSubview(hexWeb, positioned: .above, relativeTo: metalView)
                    hexDeskWebView = hexWeb
                }
                hexDeskWebView?.isHidden = false
                hexDeskWebView?.setPaused(!isLiveActive)
            } else if let hex = hexDeskWebView {
                hex.setPaused(true)
                hex.removeFromSuperview()
                hexDeskWebView = nil
            }

            let needSub = enabled && style == .subwoofer
            if needSub {
                if subwooferWebView == nil {
                    let subWeb = SubwooferWebView(frame: liveContainer.bounds)
                    subWeb.autoresizingMask = [.width, .height]
                    liveContainer.addSubview(subWeb, positioned: .below, relativeTo: topFadeView)
                    subwooferWebView = subWeb
                }
                subwooferWebView?.isHidden = false
                subwooferWebView?.setPaused(!isLiveActive)
            } else if let sub = subwooferWebView {
                sub.setPaused(true)
                sub.removeFromSuperview()
                subwooferWebView = nil
            }
        }

        func setLiveActive(_ active: Bool, cfg: AuraConfig) {
            isLiveActive = active
            metalView.isPaused = !active || (cfg.wallpaperPreset == .hexDesk)
            hexDeskWebView?.setPaused(!active)
            subwooferWebView?.setPaused(!active)
        }
    }

    private var rigs: [DisplayRig] = []
    private var frameTimer: Timer?
    private var lastFrameAt: CFTimeInterval = CACurrentMediaTime()
    private var cancellables = Set<AnyCancellable>()
    private var lastLyricText = ""
    private var lastLyricPrev = ""
    private var lastLyricNext = ""
    private var lastLyricSong = ""
    private var lastLyricsActive = true
    private var lastSnapshotPreset: WallpaperPreset?
    private var snapshotWork: DispatchWorkItem?
    private var spaceConfirmWork: DispatchWorkItem?
    private var mouseMonitors: [Any] = []
    private var lastPointerScreen: Int?
    private var cachedOnScreenWindows: [[String: Any]] = []
    private var lastWindowScanAt: CFTimeInterval = 0
    private var snapshotRetryCount = 0

    // One-time cleanup keys from the legacy WallpaperMirror approach (restores user's system wallpaper cleanly)
    private let legacyMirrorDir: URL = {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("AuraEQ/WallpaperMirror", isDirectory: true)
    }()
    private let legacyOriginalsKey = "AuraEQ.originalDesktopImages"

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
                self?.applyConfig(cfg)
            }
            .store(in: &cancellables)

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleSpaceChange()
        }
    }

    func start() {
        restoreLegacyMirroredWallpapersIfNeeded()
        rebuildRigs()
        ensureActiveSpaceShells()
        scheduleSnapshotRefresh(after: 0.5, force: true)
        startRenderLoop()
        startPointerMonitor()
    }

    // MARK: - Pointer-Follow Highlight

    private func startPointerMonitor() {
        guard mouseMonitors.isEmpty else { return }
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged]
        let handler: (NSEvent) -> Void = { [weak self] event in
            self?.handleGlobalMouseMove(event)
        }
        if let monitor = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: handler) {
            mouseMonitors.append(monitor)
        }
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { event in
            handler(event)
            return event
        }) {
            mouseMonitors.append(monitor)
        }
    }

    private func handleGlobalMouseMove(_ event: NSEvent) {
        guard ConfigStore.shared.config.enabled,
              ConfigStore.shared.config.wallpaperPreset == .hexDesk else { return }
        let screens = NSScreen.screens
        let point = event.locationInWindow
        let screenIndex = screens.firstIndex { $0.frame.contains(point) }

        if screenIndex != lastPointerScreen {
            if let prev = lastPointerScreen, prev < rigs.count {
                rigs[prev].hexDeskWebView?.updatePointer(nil)
            }
            lastPointerScreen = screenIndex
        }
        guard let idx = screenIndex, idx < rigs.count else { return }
        let origin = screens[idx].frame.origin
        rigs[idx].hexDeskWebView?.updatePointer(
            NSPoint(x: point.x - origin.x, y: point.y - origin.y)
        )
    }

    @objc private func handleScreenChange() {
        rebuildRigs()
        ensureActiveSpaceShells()
        scheduleSnapshotRefresh(after: 0.4, force: true)
    }

    private func handleSpaceChange() {
        restoreLegacyMirroredWallpapersIfNeeded()
        guard ConfigStore.shared.config.enabled else { return }
        ensureActiveSpaceShells(forceScan: true)
        // Re-verify briefly after the Space transition animation settles (reuses cached window list)
        spaceConfirmWork?.cancel()
        let confirm = DispatchWorkItem { [weak self] in
            guard let self, ConfigStore.shared.config.enabled else { return }
            self.ensureActiveSpaceShells(forceScan: false)
            self.scheduleSnapshotRefresh(after: 0.25, force: false)
        }
        spaceConfirmWork = confirm
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22, execute: confirm)
    }

    // MARK: - Display Rig & Per-Space Shell Management

    /// Active desktop shell for a screen index (nil when disabled or on a fullscreen App Space).
    func activeShellWindow(for screenIndex: Int) -> NSWindow? {
        guard screenIndex < rigs.count else { return nil }
        let rig = rigs[screenIndex]
        return rig.isLiveActive ? rig.activeShell : nil
    }

    private func desktopLevel() -> NSWindow.Level {
        NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) + 1)
    }

    /// Maintains exactly ONE live renderer (DisplayRig) per physical NSScreen.
    private func rebuildRigs() {
        let screens = NSScreen.screens
        let cfg = ConfigStore.shared.config
        let opaqueBg = (cfg.wallpaperPreset != .transparent)

        // 1. Resize existing rigs & their Space shells to match current screen frames
        let reuseCount = min(rigs.count, screens.count)
        for i in 0..<reuseCount {
            let frame = screens[i].frame
            let rig = rigs[i]
            for shell in rig.shells {
                if shell.frame != frame {
                    shell.setFrame(frame, display: true)
                }
                shell.isOpaque = opaqueBg
                shell.backgroundColor = opaqueBg ? TopEdgeFadeView.solidColor(isLight: cfg.hexLightMode) : .clear
            }
            if let root = rig.activeShell?.contentView {
                rig.liveContainer.frame = root.bounds
            }
        }

        // 2. Tear down extra rigs if an external display was unplugged
        if rigs.count > screens.count {
            for i in screens.count..<rigs.count {
                let rig = rigs[i]
                rig.setLiveActive(false, cfg: cfg)
                rig.liveContainer.removeFromSuperview()
                for shell in rig.shells {
                    shell.orderOut(nil)
                }
                rig.shells.removeAll()
                rig.sharedSnapshot = nil
            }
            rigs.removeLast(rigs.count - screens.count)
        }

        // 3. Create new rigs only for newly attached displays (instant via SharedMetalPipelines)
        if screens.count > rigs.count {
            for i in rigs.count..<screens.count {
                let rig = DisplayRig(frame: screens[i].frame)
                rig.overlayView.setLyricsActive(lastLyricsActive)
                if !lastLyricText.isEmpty {
                    rig.overlayView.setLyric(
                        text: lastLyricText,
                        prev: lastLyricPrev,
                        next: lastLyricNext,
                        song: lastLyricSong
                    )
                }
                rig.setLiveActive(cfg.enabled, cfg: cfg)
                rigs.append(rig)
            }
        }
    }

    private func makeSpaceShell(frame: NSRect, rig: DisplayRig, cfg: AuraConfig) -> NSWindow {
        let opaqueBg = (cfg.wallpaperPreset != .transparent)
        let win = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.level = desktopLevel()
        win.colorSpace = .sRGB
        win.isOpaque = opaqueBg
        win.backgroundColor = opaqueBg ? TopEdgeFadeView.solidColor(isLight: cfg.hexLightMode) : .clear
        win.hasShadow = false
        win.ignoresMouseEvents = true
        // Space-bound (no .canJoinAllSpaces): macOS slides each shell smoothly with its own Space!
        win.collectionBehavior = [.stationary, .ignoresCycle]
        win.setFrame(frame, display: false)

        let root = NSView(frame: NSRect(origin: .zero, size: frame.size))
        root.wantsLayer = true
        root.autoresizingMask = [.width, .height]
        root.layer?.contentsGravity = .resizeAspectFill
        root.layer?.contents = opaqueBg ? rig.sharedSnapshot : nil
        win.contentView = root
        return win
    }

    private func attachLiveRenderer(of rig: DisplayRig, to shell: NSWindow) {
        guard let root = shell.contentView else { return }
        if rig.liveContainer.superview !== root {
            rig.liveContainer.removeFromSuperview()
            rig.liveContainer.frame = root.bounds
            root.addSubview(rig.liveContainer)
        }
        rig.activeShell = shell
    }

    /// Detects whether `screen` is currently displaying a native macOS Fullscreen App Space.
    /// Uses ONLY owner + layer + bounds (never `kCGWindowName`, which is redacted without Screen Recording permission):
    /// macOS WindowManager spawns its "Fullscreen Backdrop" at `kCGDesktopWindowLevel + 1` (-2147483622)
    /// exclusively on Fullscreen App Spaces, whereas normal Desktop Spaces only have Wallpaper at -2147483624.
    private func isFullscreenSpace(on screen: NSScreen, windows: [[String: Any]], primaryMaxY: CGFloat) -> Bool {
        let cgFrame = CGRect(
            x: screen.frame.origin.x,
            y: primaryMaxY - screen.frame.maxY,
            width: screen.frame.width,
            height: screen.frame.height
        )
        let desktopBaseLevel = Int(CGWindowLevelForKey(.desktopWindow))
        let hidesMenuBar = abs(screen.visibleFrame.height - screen.frame.height) <= 2

        for info in windows {
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary else { continue }
            var rect = CGRect.zero
            guard CGRectMakeWithDictionaryRepresentation(boundsDict, &rect) else { continue }

            let matchesScreen =
                abs(rect.origin.x - cgFrame.origin.x) <= 4 &&
                abs(rect.origin.y - cgFrame.origin.y) <= 4 &&
                abs(rect.width - cgFrame.width) <= 4 &&
                abs(rect.height - cgFrame.height) <= 4
            guard matchesScreen else { continue }

            let owner = info[kCGWindowOwnerName as String] as? String ?? ""
            let layer = info[kCGWindowLayer as String] as? Int ?? 0

            // WindowManager's Fullscreen Backdrop sits at kCGDesktopWindowLevel + 1 (-2147483622)
            if owner == "WindowManager" && layer >= desktopBaseLevel && layer < 0 {
                return true
            }
            // Fallback: a normal-layer app window covering 100% of screen.frame with menu bar hidden
            if hidesMenuBar && layer == 0 && owner != "AuraEQ" && owner != "Dock" && owner != "Window Server" {
                return true
            }
        }
        return false
    }

    /// Ensures each normal Desktop Space hosts the display's shared live renderer,
    /// while completely ignoring Fullscreen App Spaces (no shell window, Metal & overlay paused).
    private func ensureActiveSpaceShells(forceScan: Bool = true) {
        let cfg = ConfigStore.shared.config
        guard cfg.enabled else { return }
        let screens = NSScreen.screens
        let count = min(rigs.count, screens.count)
        let primaryMaxY = screens.first?.frame.maxY ?? 0
        let now = CACurrentMediaTime()
        if forceScan || now - lastWindowScanAt > 0.15 {
            cachedOnScreenWindows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
            lastWindowScanAt = now
        }
        let onScreenWindows = cachedOnScreenWindows

        for i in 0..<count {
            let rig = rigs[i]
            let screen = screens[i]
            let frame = screen.frame

            // Completely skip displays currently showing a Fullscreen App Space
            if isFullscreenSpace(on: screen, windows: onScreenWindows, primaryMaxY: primaryMaxY) {
                rig.setLiveActive(false, cfg: cfg)
                rig.overlayView.isHidden = true
                rig.overlayView.layer?.contents = nil
                // Clean up any stray shell that might have landed on this fullscreen Space
                let stray = rig.shells.filter { $0.isOnActiveSpace }
                for shell in stray {
                    if rig.activeShell === shell {
                        rig.liveContainer.removeFromSuperview()
                        rig.activeShell = nil
                    }
                    shell.orderOut(nil)
                    rig.shells.removeAll { $0 === shell }
                }
                continue
            }

            // Find any existing shells currently on this normal Desktop Space
            let onActive = rig.shells.filter { $0.isOnActiveSpace }

            if let target = onActive.first {
                // If user deleted a Space in Mission Control, macOS merges its shell here — deduplicate cleanly
                if onActive.count > 1 {
                    for extra in onActive.dropFirst() {
                        extra.orderOut(nil)
                        rig.shells.removeAll { $0 === extra }
                    }
                }
                if target.frame != frame {
                    target.setFrame(frame, display: true)
                }
                attachLiveRenderer(of: rig, to: target)
                rig.setLiveActive(true, cfg: cfg)
                target.orderBack(nil)
            } else {
                // First time visiting this normal Desktop Space: create a lightweight Space-bound shell
                let newShell = makeSpaceShell(frame: frame, rig: rig, cfg: cfg)
                newShell.orderBack(nil)

                if newShell.isOnActiveSpace {
                    rig.shells.append(newShell)
                    attachLiveRenderer(of: rig, to: newShell)
                    rig.setLiveActive(true, cfg: cfg)
                    if !rig.metalView.isPaused { rig.metalView.draw() }
                    newShell.orderBack(nil)
                } else {
                    newShell.orderOut(nil)
                    rig.setLiveActive(false, cfg: cfg)
                }
            }
        }
    }

    private func applyConfig(_ cfg: AuraConfig) {
        let opaqueBg = (cfg.wallpaperPreset != .transparent)
        let presetChanged = (cfg.wallpaperPreset != lastSnapshotPreset)
        lastSnapshotPreset = cfg.wallpaperPreset

        if cfg.enabled {
            AudioTapEngine.shared.start()
            for rig in rigs {
                rig.syncWebViews(enabled: true, preset: cfg.wallpaperPreset, style: cfg.style)
                rig.setLiveActive(rig.isLiveActive, cfg: cfg)
                rig.topFadeView.isHidden = !opaqueBg
                rig.topFadeView.isLight = cfg.hexLightMode
                if !opaqueBg {
                    rig.sharedSnapshot = nil
                }
                for shell in rig.shells {
                    shell.isOpaque = opaqueBg
                    shell.backgroundColor = opaqueBg ? TopEdgeFadeView.solidColor(isLight: cfg.hexLightMode) : .clear
                    shell.contentView?.layer?.contents = opaqueBg ? rig.sharedSnapshot : nil
                    shell.orderBack(nil)
                }
            }
            ensureActiveSpaceShells()
            if opaqueBg && presetChanged {
                scheduleSnapshotRefresh(after: 0.35, force: true)
            }
        } else {
            AudioTapEngine.shared.stop()
            for rig in rigs {
                rig.setLiveActive(false, cfg: cfg)
                rig.syncWebViews(enabled: false, preset: cfg.wallpaperPreset, style: cfg.style)
                for shell in rig.shells {
                    shell.orderOut(nil)
                }
            }
        }
    }

    // MARK: - Shared Half-Resolution Snapshot (Zero-Flash Slide Backdrop)

    private func scheduleSnapshotRefresh(after delay: TimeInterval, force: Bool) {
        snapshotWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.refreshSharedSnapshots(force: force)
        }
        snapshotWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func refreshSharedSnapshots(force: Bool) {
        let cfg = ConfigStore.shared.config
        guard cfg.enabled, cfg.wallpaperPreset != .transparent else { return }
        let now = CACurrentMediaTime()
        let preset = cfg.wallpaperPreset

        for rig in rigs {
            guard rig.isLiveActive else { continue }
            if !force && rig.sharedSnapshot != nil && (now - rig.lastSnapshotAt) < 5.0 {
                continue
            }
            let apply: (CGImage?) -> Void = { [weak rig] image in
                DispatchQueue.main.async {
                    guard let rig, ConfigStore.shared.config.wallpaperPreset != .transparent, let image else { return }
                    rig.lastSnapshotAt = CACurrentMediaTime()
                    rig.sharedSnapshot = image
                    for shell in rig.shells {
                        shell.contentView?.layer?.contents = image
                    }
                }
            }
            if preset == .hexDesk, let hexWeb = rig.hexDeskWebView {
                hexWeb.captureFullFrame(maxWidth: 800) { image in
                    if let image {
                        apply(image)
                    } else if force, ConfigStore.shared.config.enabled, self.snapshotRetryCount < 6 {
                        // WKWebView may not have finished loading on the very first attempt.
                        self.snapshotRetryCount += 1
                        self.scheduleSnapshotRefresh(after: 0.4, force: true)
                    }
                }
            } else {
                rig.lastSnapshotAt = now
                rig.metalView.captureNextFrame(maxWidth: 800) { image in apply(image) }
            }
        }
    }

    // MARK: - One-Time Cleanup of Legacy System Wallpaper Mirror

    private func restoreLegacyMirroredWallpapersIfNeeded() {
        let originals = UserDefaults.standard.dictionary(forKey: legacyOriginalsKey) as? [String: String] ?? [:]
        guard !originals.isEmpty || FileManager.default.fileExists(atPath: legacyMirrorDir.path) else { return }
        let mirrorPrefix = legacyMirrorDir.standardizedFileURL.path

        for screen in NSScreen.screens {
            guard let cur = NSWorkspace.shared.desktopImageURL(for: screen),
                  cur.standardizedFileURL.path.hasPrefix(mirrorPrefix) else { continue }
            let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            let key = "screen-\(num?.intValue ?? 0)"
            let fallbackPath = "/System/Library/CoreServices/DefaultDesktop.heic"
            let targetPath = originals[key].flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil } ?? fallbackPath
            try? NSWorkspace.shared.setDesktopImageURL(URL(fileURLWithPath: targetPath), for: screen, options: [:])
        }
    }

    // MARK: - Lyrics & 60fps Audio Loop

    func updateLyric(text: String, prev: String, next: String, song: String) {
        DispatchQueue.main.async {
            self.lastLyricText = text
            self.lastLyricPrev = prev
            self.lastLyricNext = next
            self.lastLyricSong = song
            for rig in self.rigs {
                rig.overlayView.setLyric(text: text, prev: prev, next: next, song: song)
            }
        }
    }

    func setLyricsActive(_ active: Bool) {
        DispatchQueue.main.async {
            self.lastLyricsActive = active
            for rig in self.rigs {
                rig.overlayView.setLyricsActive(active)
            }
        }
    }

    private func startRenderLoop() {
        frameTimer?.invalidate()
        lastFrameAt = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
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

        let effSensitivity: Float = (cfg.wallpaperPreset == .hexDesk) ? 1.0 : Float(cfg.sensitivity)
        let snap = AudioTapEngine.shared.sampleFrame(sensitivity: effSensitivity, dt: dt)
        for rig in rigs where rig.isLiveActive {
            if !rig.metalView.isPaused {
                rig.metalView.currentSnapshot = snap
            }
            rig.hexDeskWebView?.update(snapshot: snap, cfg: cfg, now: now)
            rig.subwooferWebView?.update(snapshot: snap, cfg: cfg, now: now)
            rig.overlayView.updateFrame(snapshot: snap, dt: dt, time: now)
        }
    }
}

/// Static top-edge dissolve: the live wallpaper fades into a solid colour across the menu bar
/// height, so the menu bar panel can paint that same solid colour with ZERO frame capture.
final class TopEdgeFadeView: NSView {
    var isLight: Bool = false { didSet { if isLight != oldValue { needsDisplay = true } } }

    static func solidColor(isLight: Bool) -> NSColor {
        isLight
            ? NSColor(srgbRed: 158.0 / 255.0, green: 168.0 / 255.0, blue: 184.0 / 255.0, alpha: 1)
            : NSColor(srgbRed: 7.0 / 255.0, green: 8.0 / 255.0, blue: 12.0 / 255.0, alpha: 1)
    }

    override var isOpaque: Bool { false }
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let c = Self.solidColor(isLight: isLight).cgColor
        let fadeHeight = min(bounds.height, 150)
        let colors = [
            c.copy(alpha: 1)!,
            c.copy(alpha: 1)!,
            c.copy(alpha: 0.55)!,
            c.copy(alpha: 0)!
        ] as CFArray
        let locations: [CGFloat] = [0, 0.17, 0.48, 1.0]
        guard let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                    colors: colors, locations: locations) else { return }
        // CGContext origin is bottom-left: y = bounds.height is the top edge of the screen.
        let h = bounds.height
        ctx.drawLinearGradient(grad,
                               start: CGPoint(x: 0, y: h),
                               end: CGPoint(x: 0, y: h - fadeHeight),
                               options: [])
    }
}
