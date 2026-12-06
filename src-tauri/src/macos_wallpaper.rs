#[cfg(target_os = "macos")]
use objc2::MainThreadMarker;
#[cfg(target_os = "macos")]
use objc2_app_kit::{
    NSColor, NSEvent, NSScreen, NSWindow, NSWindowCollectionBehavior,
};
#[cfg(target_os = "macos")]
use objc2_foundation::{NSPoint, NSRect, NSSize};
use tauri::WebviewWindow;

/// CoreGraphics `kCGDesktopWindowLevel` (-2147483623).
/// Wallpaper sits directly above system wallpaper and below desktop icons (-2147483603).
#[cfg(target_os = "macos")]
const DESKTOP_WALLPAPER_LEVEL: isize = -2_147_483_622;
#[cfg(target_os = "macos")]
const STATUS_POPOVER_LEVEL: isize = 25; // NSStatusWindowLevel

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ScreenRect {
    pub x: f64,
    pub y: f64,
    pub w: f64,
    pub h: f64,
}

/// Returns all connected macOS screens in AppKit logical point coordinates.
#[cfg(target_os = "macos")]
pub fn get_all_screen_frames() -> Vec<ScreenRect> {
    let Some(mtm) = MainThreadMarker::new() else {
        return vec![];
    };
    let screens = NSScreen::screens(mtm);
    let mut out = Vec::with_capacity(screens.len());
    for i in 0..screens.len() {
        let s = screens.objectAtIndex(i);
        let f = s.frame();
        out.push(ScreenRect {
            x: f.origin.x,
            y: f.origin.y,
            w: f.size.width,
            h: f.size.height,
        });
    }
    out
}

#[cfg(target_os = "macos")]
pub fn configure_wallpaper_window_for_rect(window: &WebviewWindow, rect: ScreenRect) {
    let win_clone = window.clone();
    let _ = window.run_on_main_thread(move || {
        let Ok(raw_ptr) = win_clone.ns_window() else {
            return;
        };
        unsafe {
            let ns_win: &NSWindow = &*(raw_ptr as *const NSWindow);
            ns_win.setLevel(DESKTOP_WALLPAPER_LEVEL);
            ns_win.setIgnoresMouseEvents(true);
            ns_win.setOpaque(false);
            ns_win.setBackgroundColor(Some(&NSColor::clearColor()));
            ns_win.setHasShadow(false);
            ns_win.setCollectionBehavior(
                NSWindowCollectionBehavior::CanJoinAllSpaces
                    | NSWindowCollectionBehavior::Stationary
                    | NSWindowCollectionBehavior::IgnoresCycle,
            );
            let frame = NSRect::new(
                NSPoint::new(rect.x, rect.y),
                NSSize::new(rect.w, rect.h),
            );
            ns_win.setFrame_display(frame, true);
            ns_win.orderBack(None);
        }
    });
}

#[cfg(target_os = "macos")]
pub fn configure_settings_window(window: &WebviewWindow) {
    let win_clone = window.clone();
    let _ = window.run_on_main_thread(move || {
        let Ok(raw_ptr) = win_clone.ns_window() else {
            return;
        };
        unsafe {
            let ns_win: &NSWindow = &*(raw_ptr as *const NSWindow);
            ns_win.setLevel(STATUS_POPOVER_LEVEL);
            ns_win.setOpaque(false);
            ns_win.setBackgroundColor(Some(&NSColor::clearColor()));
            ns_win.setHasShadow(true);
            ns_win.setCollectionBehavior(
                NSWindowCollectionBehavior::CanJoinAllSpaces
                    | NSWindowCollectionBehavior::FullScreenAuxiliary
                    | NSWindowCollectionBehavior::Stationary
                    | NSWindowCollectionBehavior::IgnoresCycle,
            );
        }
    });
}

/// Returns true if the current mouse cursor is outside the given window's frame.
#[cfg(target_os = "macos")]
pub fn is_cursor_outside_window(window: &WebviewWindow) -> bool {
    let Ok(raw_ptr) = window.ns_window() else {
        return true;
    };
    unsafe {
        let ns_win: &NSWindow = &*(raw_ptr as *const NSWindow);
        let frame = ns_win.frame();
        let mouse = NSEvent::mouseLocation();
        let inside_x = mouse.x >= frame.origin.x && mouse.x <= frame.origin.x + frame.size.width;
        let inside_y = mouse.y >= frame.origin.y && mouse.y <= frame.origin.y + frame.size.height;
        !(inside_x && inside_y)
    }
}

#[cfg(not(target_os = "macos"))]
pub fn is_cursor_outside_window(_window: &WebviewWindow) -> bool {
    true
}

/// Positions the settings popover directly under the menu bar on the EXACT monitor
/// where the mouse cursor clicked, without ever switching Spaces.
#[cfg(target_os = "macos")]
pub fn show_settings_on_cursor_screen(window: &WebviewWindow) {
    let win_clone = window.clone();
    let _ = window.run_on_main_thread(move || {
        let Ok(raw_ptr) = win_clone.ns_window() else {
            return;
        };
        unsafe {
            let ns_win: &NSWindow = &*(raw_ptr as *const NSWindow);
            ns_win.setLevel(STATUS_POPOVER_LEVEL);
            ns_win.setCollectionBehavior(
                NSWindowCollectionBehavior::CanJoinAllSpaces
                    | NSWindowCollectionBehavior::FullScreenAuxiliary
                    | NSWindowCollectionBehavior::Stationary
                    | NSWindowCollectionBehavior::IgnoresCycle,
            );
            if let Some(mtm) = MainThreadMarker::new() {
                let mouse = NSEvent::mouseLocation();
                let screens = NSScreen::screens(mtm);
                let mut target_screen = NSScreen::mainScreen(mtm);

                for i in 0..screens.len() {
                    let s = screens.objectAtIndex(i);
                    let f = s.frame();
                    let in_x = mouse.x >= f.origin.x && mouse.x <= f.origin.x + f.size.width;
                    let in_y = mouse.y >= f.origin.y && mouse.y <= f.origin.y + f.size.height;
                    if in_x && in_y {
                        target_screen = Some(s);
                        break;
                    }
                }

                if let Some(screen) = target_screen {
                    let visible = screen.visibleFrame();
                    let full = screen.frame();
                    let mut frame = ns_win.frame();
                    let min_x = full.origin.x + 12.0;
                    let max_x = full.origin.x + full.size.width - frame.size.width - 12.0;
                    frame.origin.x = (mouse.x - frame.size.width * 0.5).clamp(min_x, max_x);
                    frame.origin.y = visible.origin.y + visible.size.height - frame.size.height - 8.0;
                    ns_win.setFrame_display(frame, true);
                }
            }
            ns_win.makeKeyAndOrderFront(None);
        }
    });
}

#[cfg(not(target_os = "macos"))]
pub fn get_all_screen_frames() -> Vec<ScreenRect> {
    vec![]
}

#[cfg(not(target_os = "macos"))]
pub fn configure_wallpaper_window_for_rect(_window: &WebviewWindow, _rect: ScreenRect) {}

#[cfg(not(target_os = "macos"))]
pub fn configure_settings_window(_window: &WebviewWindow) {}

#[cfg(not(target_os = "macos"))]
pub fn show_settings_on_cursor_screen(_window: &WebviewWindow) {}
