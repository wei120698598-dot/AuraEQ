import AppKit
import SwiftUI

@main
final class AuraEQApp: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?

    static func main() {
        let app = NSApplication.shared
        let delegate = AuraEQApp()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupStatusBarAndPopover()
        DesktopWallpaperManager.shared.start()
        if ConfigStore.shared.config.enabled {
            AudioTapEngine.shared.start()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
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
        }
        self.statusItem = item

        let pop = NSPopover()
        // Native macOS transient popover: auto-dismisses on outside click and NEVER switches Spaces!
        pop.behavior = .transient
        pop.animates = true
        pop.contentSize = NSSize(width: 360, height: 560)
        pop.contentViewController = NSHostingController(
            rootView: MenuBarPopoverView(
                onClose: { [weak self] in self?.popover?.performClose(nil) },
                onQuit: {
                    AudioTapEngine.shared.stop()
                    NSApp.terminate(nil)
                }
            )
        )
        self.popover = pop
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        guard let pop = popover, let btn = statusItem?.button else { return }
        if pop.isShown {
            pop.performClose(sender)
        } else {
            pop.show(relativeTo: btn.bounds, of: btn, preferredEdge: .minY)
        }
    }
}
