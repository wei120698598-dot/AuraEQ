import AppKit
import ApplicationServices
import CoreGraphics
import CoreText
import Combine

/// On macOS 15 the menu bar background and app-menu titles live in one WindowServer window
/// (level 24, sublevel 0) while status items sit at level 25. Placing a click-through panel at
/// level 24 / sublevel 1 lets AuraEQ's live wallpaper run to the very top edge of the screen
/// while native menus and status items remain fully interactive.
final class MenuBarFillManager {
    static let shared = MenuBarFillManager()

    private var overlay: MenuBarFillWindow?
    private var screen: NSScreen = NSScreen.main ?? NSScreen.screens[0]
    private let reader = AXMenuTitleReader()
    private var cancellables = Set<AnyCancellable>()
    private var captureTimer: Timer?
    private var trustTimer: Timer?
    private var capturing = false

    private init() {}

    func start() {
        guard overlay == nil else { return }
        // macOS 26+ already renders the desktop wallpaper through a transparent menu bar;
        // the SkyLight sublevel overlay is only needed on macOS 15 and earlier.
        if #available(macOS 26, *) { return }
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)

        let panel = MenuBarFillWindow()
        self.overlay = panel
        layout()

        reader.onChange = { [weak self] in self?.update() }
        reader.attach(to: NSWorkspace.shared.frontmostApplication)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleActivation),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenChange),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in self?.update() }

        ConfigStore.shared.$config
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.update() }
            .store(in: &cancellables)

        trustTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] timer in
            guard let self else { return }
            guard AXIsProcessTrusted() else { return }
            timer.invalidate()
            self.trustTimer = nil
            self.reader.attach(to: NSWorkspace.shared.frontmostApplication)
            self.update()
        }

        captureTimer = Timer(timeInterval: 1.0 / 10.0, repeats: true) { [weak self] _ in
            self?.captureStrip()
        }
        RunLoop.main.add(captureTimer!, forMode: .common)

        update()
    }

    func stop() {
        captureTimer?.invalidate()
        trustTimer?.invalidate()
        reader.detach()
        overlay?.orderOut(nil)
        overlay = nil
    }

    @objc private func handleActivation(_ note: Notification) {
        guard AXIsProcessTrusted() else { return }
        let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        reader.attach(to: app ?? NSWorkspace.shared.frontmostApplication)
        update()
    }

    @objc private func handleScreenChange() {
        layout()
        update()
    }

    private func layout() {
        screen = NSScreen.main ?? NSScreen.screens[0]
        let barHeight = max(22, screen.frame.height - screen.visibleFrame.height)
        let frame = NSRect(
            x: screen.frame.minX,
            y: screen.frame.maxY - barHeight,
            width: screen.frame.width,
            height: barHeight
        )
        overlay?.layout(frame: frame, screenOrigin: CGPoint(x: screen.frame.minX, y: 0))
    }

    private func update() {
        guard let overlay else { return }
        let cfg = ConfigStore.shared.config
        let hasLiveWallpaper = DesktopWallpaperManager.shared.activeShellWindow(for: 0) != nil
        let show = cfg.enabled &&
            cfg.wallpaperPreset != .transparent &&
            SkyLight.isAvailable &&
            AXIsProcessTrusted() &&
            reader.isDrawable &&
            hasLiveWallpaper
        if show {
            overlay.bar.titles = reader.items
            overlay.show()
        } else {
            overlay.orderOut(nil)
        }
    }

    private func captureStrip() {
        guard !capturing, let overlay, overlay.isVisible,
              DesktopWallpaperManager.shared.activeShellWindow(for: 0) != nil else { return }
        capturing = true
        let barHeight = overlay.frame.height
        let scale = screen.backingScaleFactor
        DesktopWallpaperManager.shared.captureTopStrip(barHeight: barHeight, scale: scale) { [weak self] image in
            DispatchQueue.main.async {
                guard let self, let image, self.overlay?.isVisible == true else { return }
                self.overlay?.bar.wallpaper = image
            }
            self?.capturing = false
        }
    }
}

// MARK: - Private SkyLight helpers

private enum SkyLight {
    private typealias MainConn = @convention(c) () -> Int32
    private typealias SetSub = @convention(c) (Int32, UInt32, Int32) -> Int32
    private static let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
    private static let conn: MainConn? = dlsym(handle, "SLSMainConnectionID").map { unsafeBitCast($0, to: MainConn.self) }
    private static let setSub: SetSub? = dlsym(handle, "SLSSetWindowSubLevel").map { unsafeBitCast($0, to: SetSub.self) }

    static var isAvailable: Bool { conn != nil && setSub != nil }

    @discardableResult
    static func setSubLevel(_ windowNumber: Int, _ sub: Int32) -> Bool {
        guard windowNumber > 0, let conn, let setSub else { return false }
        return setSub(conn(), UInt32(windowNumber), sub) == 0
    }
}

// MARK: - Accessibility menu title reader

private struct AXMenuTitle: Equatable {
    enum Kind { case apple, appName, normal }
    let title: String
    let frame: CGRect   // global CG coordinates (top-left origin)
    let kind: Kind
    let selected: Bool
    let enabled: Bool
}

private func axCopy(_ el: AXUIElement, _ attr: String) -> CFTypeRef? {
    var v: CFTypeRef?
    return AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success ? v : nil
}

private func axPoint(_ v: CFTypeRef?) -> CGPoint? {
    guard let v, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
    var p = CGPoint.zero
    return AXValueGetValue(v as! AXValue, .cgPoint, &p) ? p : nil
}

private func axSize(_ v: CFTypeRef?) -> CGSize? {
    guard let v, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
    var s = CGSize.zero
    return AXValueGetValue(v as! AXValue, .cgSize, &s) ? s : nil
}

private let axCallback: AXObserverCallback = { _, _, _, refcon in
    guard let refcon else { return }
    Unmanaged<AXMenuTitleReader>.fromOpaque(refcon).takeUnretainedValue().scheduleRefresh()
}

private final class AXMenuTitleReader {
    var onChange: (() -> Void)?
    private(set) var items: [AXMenuTitle] = []
    private var appElement: AXUIElement?
    private var observer: AXObserver?
    private var pending = false
    private var refreshTimer: Timer?

    var isDrawable: Bool {
        !items.isEmpty && items.dropFirst().allSatisfy { !$0.title.isEmpty }
    }

    func attach(to app: NSRunningApplication?) {
        detach()
        guard let app, app.bundleIdentifier != Bundle.main.bundleIdentifier, AXIsProcessTrusted() else {
            update([])
            return
        }
        let pid = app.processIdentifier
        let el = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(el, 0.25)
        appElement = el

        var obs: AXObserver?
        if AXObserverCreate(pid, axCallback, &obs) == .success, let obs {
            let ref = Unmanaged.passUnretained(self).toOpaque()
            for n in [kAXMenuOpenedNotification, kAXMenuClosedNotification,
                      kAXMenuItemSelectedNotification, kAXTitleChangedNotification,
                      kAXCreatedNotification, kAXUIElementDestroyedNotification] {
                AXObserverAddNotification(obs, el, n as CFString, ref)
            }
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
            observer = obs
        }
        refresh()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
            self?.refresh()
        }
    }

    func detach() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        observer = nil
        appElement = nil
    }

    func scheduleRefresh() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.async { [weak self] in
            self?.pending = false
            self?.refresh()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { self?.refresh() }
        }
    }

    func refresh() {
        guard let el = appElement, AXIsProcessTrusted() else { update([]); return }
        guard let barRef = axCopy(el, kAXMenuBarAttribute), CFGetTypeID(barRef) == AXUIElementGetTypeID() else {
            update([]); return
        }
        let bar = barRef as! AXUIElement
        guard let children = axCopy(bar, kAXChildrenAttribute) as? [AXUIElement] else { update([]); return }

        let attrs = [kAXTitleAttribute, kAXPositionAttribute, kAXSizeAttribute,
                     kAXSelectedAttribute, kAXEnabledAttribute] as CFArray
        var result: [AXMenuTitle] = []
        for (i, child) in children.enumerated() {
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(child, attrs, [], &values) == .success,
                  let arr = values as? [AnyObject], arr.count == 5 else { continue }
            let title = arr[0] as? String ?? ""
            guard let pos = axPoint(arr[1]), let size = axSize(arr[2]), size.width > 1, size.height > 1 else { continue }
            let kind: AXMenuTitle.Kind = i == 0 ? .apple : (i == 1 ? .appName : .normal)
            result.append(AXMenuTitle(title: title, frame: CGRect(origin: pos, size: size), kind: kind,
                                      selected: (arr[3] as? Bool) ?? false, enabled: (arr[4] as? Bool) ?? true))
        }
        update(result)
    }

    private func update(_ new: [AXMenuTitle]) {
        guard new != items else { return }
        items = new
        onChange?()
    }
}

// MARK: - Menu bar overlay window & view

private final class MenuBarFillView: NSView {
    var wallpaper: CGImage? { didSet { if wallpaper !== oldValue { needsDisplay = true } } }
    var titles: [AXMenuTitle] = [] { didSet { if titles != oldValue { needsDisplay = true } } }
    var screenOrigin: CGPoint = .zero { didSet { if screenOrigin != oldValue { needsDisplay = true } } }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }

    private var averageLuminance: CGFloat = 0

    private func measure(_ image: CGImage) {
        guard let ctx = CGContext(data: nil, width: 64, height: 4, bitsPerComponent: 8, bytesPerRow: 64 * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: 64, height: 4))
        var sum: CGFloat = 0
        for i in 0..<(64 * 4) {
            let r = CGFloat(data[i * 4]) / 255
            let g = CGFloat(data[i * 4 + 1]) / 255
            let b = CGFloat(data[i * 4 + 2]) / 255
            sum += 0.2126 * r + 0.7152 * g + 0.0722 * b
        }
        averageLuminance = sum / CGFloat(64 * 4)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        if let wallpaper {
            measure(wallpaper)
            ctx.saveGState()
            ctx.translateBy(x: 0, y: bounds.height)
            ctx.scaleBy(x: 1, y: -1)
            ctx.interpolationQuality = .high
            ctx.draw(wallpaper, in: bounds)
            ctx.restoreGState()
        } else {
            NSColor.windowBackgroundColor.setFill()
            bounds.fill()
        }

        // Match the status items' colour (macOS picks it from the desktop wallpaper tint) and
        // add a faint top-down scrim so menu titles stay legible over bright or busy patches.
        let darkText = averageLuminance > 0.42
        let scrimAlpha: CGFloat = darkText ? 0.14 : 0.10
        let scrimColor = darkText ? NSColor.white : NSColor.black
        NSColor.clear.setFill()
        let grad = NSGradient(starting: scrimColor.withAlphaComponent(scrimAlpha),
                              ending: scrimColor.withAlphaComponent(0))
        grad?.draw(in: bounds, angle: -90)

        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        func px(_ v: CGFloat) -> CGFloat { (v * scale).rounded() / scale }
        let baseFont = NSFont.menuBarFont(ofSize: 0)
        let midY = bounds.height / 2

        for item in titles {
            let f = item.frame.offsetBy(dx: -screenOrigin.x, dy: -screenOrigin.y)
            guard f.intersects(bounds) else { continue }

            if item.selected {
                let inset: CGFloat = bounds.height >= 30 ? 6 : 1
                let hl = NSRect(x: f.minX, y: inset, width: f.width, height: bounds.height - inset * 2)
                (darkText ? NSColor.black.withAlphaComponent(0.12) : NSColor.white.withAlphaComponent(0.26)).setFill()
                NSBezierPath(roundedRect: hl, xRadius: 3, yRadius: 3).fill()
            }

            let alpha: CGFloat = item.enabled ? 1 : 0.35
            let color = darkText
                ? NSColor.black.withAlphaComponent(alpha * 0.85)
                : NSColor.white.withAlphaComponent(alpha)
            let text: String
            let font: NSFont
            switch item.kind {
            case .apple:   text = "\u{F8FF}"; font = NSFont.systemFont(ofSize: bounds.height >= 30 ? 19.8 : 16.5)
            case .appName: text = item.title; font = NSFont.systemFont(ofSize: baseFont.pointSize, weight: .bold)
            case .normal:  text = item.title; font = baseFont
            }
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                .font: font, NSAttributedString.Key(kCTForegroundColorAttributeName as String): color.cgColor,
            ]))

            let x: CGFloat
            let baseline: CGFloat
            if item.kind == .apple {
                let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
                x = px(f.midX - ink.midX)
                baseline = px(midY - (bounds.height >= 30 ? 1 : 0.5) + ink.midY)
            } else {
                let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
                x = px(f.midX - width / 2)
                baseline = px(midY + font.capHeight / 2)
            }

            ctx.saveGState()
            if !darkText {
                ctx.setShadow(offset: CGSize(width: 0, height: -1), blur: 4,
                              color: NSColor.black.withAlphaComponent(0.4 * alpha).cgColor)
            }
            ctx.textMatrix = .identity
            ctx.translateBy(x: x, y: baseline)
            ctx.scaleBy(x: 1, y: -1)
            ctx.textPosition = .zero
            CTLineDraw(line, ctx)
            ctx.restoreGState()
        }
    }
}

private final class MenuBarFillWindow: NSPanel {
    let bar = MenuBarFillView()

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        level = .mainMenu
        ignoresMouseEvents = true
        hasShadow = false
        isOpaque = true
        backgroundColor = .clear
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        animationBehavior = .none
        isExcludedFromWindowsMenu = true
        bar.wantsLayer = true
        contentView = bar
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    private var didApplySubLevel = false

    override func orderOut(_ sender: Any?) {
        super.orderOut(sender)
        didApplySubLevel = false
    }

    func layout(frame: NSRect, screenOrigin: CGPoint) {
        if self.frame != frame { setFrame(frame, display: true) }
        bar.screenOrigin = screenOrigin
        bar.frame = NSRect(origin: .zero, size: frame.size)
    }

    func show() {
        orderFrontRegardless()
        guard !didApplySubLevel else { return }
        SkyLight.setSubLevel(windowNumber, 1)
        orderFrontRegardless()
        didApplySubLevel = true
    }
}
