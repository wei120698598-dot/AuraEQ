mod config_store;
mod launch_agent;
mod macos_wallpaper;
mod qq_api;
mod system_audio;

use serde::{Deserialize, Serialize};
use std::sync::Mutex;
use system_audio::SystemAudioManager;
use tauri::image::Image;
use tauri::menu::{Menu, MenuItem};
use tauri::tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent};
use tauri::{AppHandle, Emitter, Manager, State, WebviewUrl, WebviewWindowBuilder, WindowEvent};

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AuraConfig {
    pub enabled: bool,
    pub style: String,            // "bars" | "radial" | "wave" | "galaxy" | "mirror" | "orbit"
    pub wallpaper_preset: String, // "alpine" | "amber" | "aurora" | "blackhole" | "prism" | "tunnel" | "transparent" | "custom"
    #[serde(default = "default_color_theme")]
    pub color_theme: String,      // "auto" | "cyber" | "sunset" | "emerald" | "ice"
    #[serde(default = "default_lyric_style")]
    pub lyric_style: String,      // "particle" | "wavetext" | "meteor" | "kinetic" | "cinema" | "neon" | "vertical"
    pub opacity: f32,
    pub sensitivity: f32,
    pub bass_glow: f32,
    pub show_lyrics: bool,
    #[serde(default)]
    pub qq_cookie: String,
}

fn default_color_theme() -> String {
    "auto".to_string()
}

fn default_lyric_style() -> String {
    "particle".to_string()
}

impl Default for AuraConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            style: "bars".to_string(),
            wallpaper_preset: "alpine".to_string(),
            color_theme: "auto".to_string(),
            lyric_style: "particle".to_string(),
            opacity: 0.92,
            sensitivity: 1.35,
            bass_glow: 0.80,
            show_lyrics: true,
            qq_cookie: String::new(),
        }
    }
}

struct AppState {
    config: Mutex<AuraConfig>,
    sys_audio: SystemAudioManager,
}

fn sync_wallpaper_windows(app: &AppHandle, show: bool) {
    let screens = macos_wallpaper::get_all_screen_frames();
    for (idx, rect) in screens.iter().enumerate() {
        let label = if idx == 0 {
            "wallpaper".to_string()
        } else {
            format!("wallpaper-{idx}")
        };

        let win = if let Some(existing) = app.get_webview_window(&label) {
            existing
        } else {
            match WebviewWindowBuilder::new(app, &label, WebviewUrl::App("wallpaper.html".into()))
                .title("AuraEQ Wallpaper")
                .inner_size(rect.w, rect.h)
                .decorations(false)
                .transparent(true)
                .shadow(false)
                .resizable(false)
                .skip_taskbar(true)
                .focused(false)
                .visible(show)
                .build()
            {
                Ok(w) => w,
                Err(_) => continue,
            }
        };

        macos_wallpaper::configure_wallpaper_window_for_rect(&win, *rect);
        if show {
            let _ = win.show();
            let _ = app.emit_to(&label, "aura-screen-resized", ());
        } else {
            let _ = win.hide();
        }
    }

    let active_count = screens.len().max(1);
    for (label, win) in app.webview_windows() {
        if let Some(suffix) = label.strip_prefix("wallpaper-") {
            if let Ok(idx) = suffix.parse::<usize>() {
                if idx >= active_count {
                    let _ = win.hide();
                }
            }
        }
    }
}

#[tauri::command]
fn get_config(state: State<'_, AppState>) -> AuraConfig {
    state.config.lock().map(|g| g.clone()).unwrap_or_default()
}

#[tauri::command]
fn update_config(
    app: AppHandle,
    state: State<'_, AppState>,
    config: AuraConfig,
) -> Result<(), String> {
    let was_enabled = state.config.lock().map(|g| g.enabled).unwrap_or(true);

    if let Ok(mut guard) = state.config.lock() {
        *guard = config.clone();
    }
    config_store::save_config(&config);

    if config.enabled != was_enabled {
        sync_wallpaper_windows(&app, config.enabled);
    }

    if config.enabled && !was_enabled {
        if let Err(err) = state.sys_audio.start(app.clone()) {
            let _ = app.emit("aura-system-audio-status", format!("err:{err}"));
        }
    } else if !config.enabled {
        state.sys_audio.stop();
    }

    let _ = app.emit("aura-config-changed", &config);
    Ok(())
}

#[tauri::command]
fn set_custom_wallpaper(app: AppHandle, kind: String, data_url: String) {
    let payload = serde_json::json!({ "kind": kind, "dataUrl": data_url });
    for (label, _) in app.webview_windows() {
        if label == "wallpaper" || label.starts_with("wallpaper-") {
            let _ = app.emit_to(&label, "aura-custom-wallpaper", &payload);
        }
    }
}

#[tauri::command]
async fn qq_get_playlists(state: State<'_, AppState>) -> Result<Vec<qq_api::QqPlaylist>, String> {
    let cookie = state
        .config
        .lock()
        .map(|c| c.qq_cookie.clone())
        .unwrap_or_default();
    tauri::async_runtime::spawn_blocking(move || qq_api::get_user_playlists(&cookie))
        .await
        .map_err(|e| format!("task join error: {e}"))?
}

#[tauri::command]
async fn qq_get_playlist_songs(
    state: State<'_, AppState>,
    disstid: String,
    offset: Option<u32>,
    limit: Option<u32>,
) -> Result<qq_api::QqSongPage, String> {
    let cookie = state
        .config
        .lock()
        .map(|c| c.qq_cookie.clone())
        .unwrap_or_default();
    let off = offset.unwrap_or(0);
    let lim = limit.unwrap_or(50);
    tauri::async_runtime::spawn_blocking(move || {
        let opt = if cookie.trim().is_empty() {
            None
        } else {
            Some(cookie.as_str())
        };
        qq_api::get_playlist_songs(&disstid, off, lim, opt)
    })
    .await
    .map_err(|e| format!("task join error: {e}"))?
}

#[tauri::command]
fn qq_login_status(state: State<'_, AppState>) -> serde_json::Value {
    let cookie = state
        .config
        .lock()
        .map(|c| c.qq_cookie.clone())
        .unwrap_or_default();
    let logged_in = qq_api::has_auth_cookie(&cookie);
    let uin = if logged_in {
        qq_api::extract_uin(&cookie)
    } else {
        String::new()
    };
    serde_json::json!({ "loggedIn": logged_in, "uin": uin })
}

#[tauri::command]
fn qq_logout(app: AppHandle, state: State<'_, AppState>) {
    if let Ok(mut guard) = state.config.lock() {
        guard.qq_cookie.clear();
        config_store::save_config(&guard);
    }
    let _ = app.emit("aura-qq-login-changed", serde_json::json!({ "loggedIn": false, "uin": "" }));
}

const COOKIE_TITLE_PREFIX: &str = "__AURA_COOKIE__";

const QQ_LOGIN_BRIDGE_JS: &str = r#"
(function() {
  if (window.__auraLoginBridge) return;
  window.__auraLoginBridge = true;
  setInterval(function() {
    var ck = document.cookie || '';
    var low = ck.toLowerCase();
    if (low.indexOf('qm_keyst=') !== -1 || low.indexOf('qqmusic_key=') !== -1 || low.indexOf('wxuin=') !== -1) {
      document.title = '__AURA_COOKIE__' + ck;
    }
  }, 800);
})();
"#;

fn save_captured_cookie(app: &AppHandle, cookie_str: String) -> bool {
    if !qq_api::has_auth_cookie(&cookie_str) {
        return false;
    }
    let uin = qq_api::extract_uin(&cookie_str);
    if let Some(st) = app.try_state::<AppState>() {
        if let Ok(mut guard) = st.config.lock() {
            guard.qq_cookie = cookie_str;
            config_store::save_config(&guard);
        }
    }
    let _ = app.emit(
        "aura-qq-login-changed",
        serde_json::json!({ "loggedIn": true, "uin": uin }),
    );
    if let Some(w) = app.get_webview_window("qqlogin") {
        let _ = w.close();
    }
    true
}

#[tauri::command]
fn open_qq_login(app: AppHandle) {
    if let Some(existing) = app.get_webview_window("qqlogin") {
        let _ = existing.show();
        let _ = existing.set_focus();
        return;
    }

    let Ok(url) = "https://y.qq.com/n/ryqq/profile".parse::<tauri::Url>() else {
        return;
    };

    let app_for_title = app.clone();
    let Ok(_win) = WebviewWindowBuilder::new(&app, "qqlogin", WebviewUrl::External(url))
        .title("登录 QQ 音乐 — 登录成功后自动关闭")
        .inner_size(940.0, 680.0)
        .center()
        .resizable(true)
        .initialization_script(QQ_LOGIN_BRIDGE_JS)
        .on_document_title_changed(move |_w, title| {
            if let Some(ck) = title.strip_prefix(COOKIE_TITLE_PREFIX) {
                save_captured_cookie(&app_for_title, ck.to_string());
            }
        })
        .build()
    else {
        return;
    };

    // Background fallback: read all qq.com cookies (including HttpOnly) OFF the main thread
    let app_poll = app.clone();
    std::thread::spawn(move || {
        for _ in 0..180 {
            std::thread::sleep(std::time::Duration::from_millis(1200));
            let Some(w) = app_poll.get_webview_window("qqlogin") else {
                return;
            };
            if let Ok(all_cookies) = w.cookies() {
                let qq_cookie = all_cookies
                    .into_iter()
                    .filter(|c| c.domain().map(|d| d.contains("qq.com")).unwrap_or(false))
                    .map(|c| format!("{}={}", c.name(), c.value()))
                    .collect::<Vec<_>>()
                    .join("; ");
                if save_captured_cookie(&app_poll, qq_cookie) {
                    return;
                }
            }
        }
    });
}

#[tauri::command]
async fn qq_search_songs(
    state: State<'_, AppState>,
    query: String,
    page: Option<u32>,
) -> Result<qq_api::QqSongPage, String> {
    let cookie = state
        .config
        .lock()
        .map(|c| c.qq_cookie.clone())
        .unwrap_or_default();
    let p = page.unwrap_or(1);
    tauri::async_runtime::spawn_blocking(move || {
        let opt = if cookie.trim().is_empty() {
            None
        } else {
            Some(cookie.as_str())
        };
        qq_api::search_songs(&query, p, opt)
    })
    .await
    .map_err(|e| format!("task join error: {e}"))?
}

#[tauri::command]
async fn qq_get_lyric(songmid: String) -> Result<String, String> {
    tauri::async_runtime::spawn_blocking(move || qq_api::get_lyric(&songmid))
        .await
        .map_err(|e| format!("task join error: {e}"))?
}

#[tauri::command]
async fn qq_get_play_url(state: State<'_, AppState>, songmid: String) -> Result<String, String> {
    let cookie = state
        .config
        .lock()
        .map(|c| c.qq_cookie.clone())
        .unwrap_or_default();
    tauri::async_runtime::spawn_blocking(move || {
        let cookie_opt = if cookie.trim().is_empty() {
            None
        } else {
            Some(cookie.as_str())
        };
        qq_api::get_play_url(&songmid, cookie_opt)
    })
    .await
    .map_err(|e| format!("task join error: {e}"))?
}

#[tauri::command]
fn push_lyric_frame(
    app: AppHandle,
    text: String,
    prev: String,
    next: String,
    song: String,
) {
    let payload = serde_json::json!({
        "text": text,
        "prev": prev,
        "next": next,
        "song": song,
        "source": "QQ Music API"
    });
    for (label, _) in app.webview_windows() {
        if label == "wallpaper" || label.starts_with("wallpaper-") {
            let _ = app.emit_to(&label, "aura-lyric", &payload);
        }
    }
}

#[tauri::command]
fn hide_settings(app: AppHandle) {
    if let Some(win) = app.get_webview_window("settings") {
        let _ = win.hide();
    }
}

#[tauri::command]
fn get_autostart() -> bool {
    launch_agent::is_enabled()
}

#[tauri::command]
fn set_autostart(enabled: bool) -> Result<bool, String> {
    launch_agent::set_enabled(enabled)
}

#[tauri::command]
fn quit_app(app: AppHandle, state: State<'_, AppState>) {
    state.sys_audio.stop();
    app.exit(0);
}

fn toggle_settings_popover(app: &AppHandle) {
    if let Some(win) = app.get_webview_window("settings") {
        let visible = win.is_visible().unwrap_or(false);
        if visible {
            let _ = win.hide();
        } else {
            let _ = win.show();
            macos_wallpaper::show_settings_on_cursor_screen(&win);
        }
    }
}

pub fn run() {
    let initial_cfg = config_store::load_config();
    let initial_enabled = initial_cfg.enabled;
    let state = AppState {
        config: Mutex::new(initial_cfg),
        sys_audio: SystemAudioManager::new(),
    };

    tauri::Builder::default()
        .manage(state)
        .invoke_handler(tauri::generate_handler![
            get_config,
            update_config,
            set_custom_wallpaper,
            qq_get_playlists,
            qq_get_playlist_songs,
            qq_login_status,
            qq_logout,
            open_qq_login,
            qq_search_songs,
            qq_get_lyric,
            qq_get_play_url,
            push_lyric_frame,
            hide_settings,
            get_autostart,
            set_autostart,
            quit_app,
        ])
        .setup(move |app| {
            #[cfg(target_os = "macos")]
            app.set_activation_policy(tauri::ActivationPolicy::Accessory);

            sync_wallpaper_windows(app.handle(), initial_enabled);

            // Auto-watch display plug/unplug, resolution, and arrangement changes
            let app_watch = app.handle().clone();
            std::thread::spawn(move || {
                let mut last_screens: Vec<macos_wallpaper::ScreenRect> = Vec::new();
                loop {
                    std::thread::sleep(std::time::Duration::from_millis(1200));
                    let (tx, rx) = std::sync::mpsc::channel();
                    let _ = app_watch.run_on_main_thread(move || {
                        let _ = tx.send(macos_wallpaper::get_all_screen_frames());
                    });
                    if let Ok(current) = rx.recv() {
                        if !current.is_empty() && current != last_screens {
                            last_screens = current;
                            let enabled = app_watch
                                .try_state::<AppState>()
                                .and_then(|s| s.config.lock().ok().map(|c| c.enabled))
                                .unwrap_or(true);
                            let app_sync = app_watch.clone();
                            let _ = app_watch.run_on_main_thread(move || {
                                sync_wallpaper_windows(&app_sync, enabled);
                            });
                        }
                    }
                }
            });

            if let Some(settings) = app.get_webview_window("settings") {
                macos_wallpaper::configure_settings_window(&settings);
                let settings_clone = settings.clone();
                settings.on_window_event(move |event| {
                    if let WindowEvent::Focused(false) = event {
                        // Hide cleanly when clicking anywhere outside the popover
                        if macos_wallpaper::is_cursor_outside_window(&settings_clone) {
                            let _ = settings_clone.hide();
                        }
                    }
                });
            }

            if initial_enabled {
                if let Some(st) = app.try_state::<AppState>() {
                    if let Err(err) = st.sys_audio.start(app.handle().clone()) {
                        let _ = app.emit("aura-system-audio-status", format!("err:{err}"));
                    }
                }
            }

            let toggle_item =
                MenuItem::with_id(app, "toggle", "显示/隐藏控制面板", true, None::<&str>)?;
            let resync_item =
                MenuItem::with_id(app, "resync", "重新适配多显示器", true, None::<&str>)?;
            let quit_item = MenuItem::with_id(app, "quit", "退出 AuraEQ", true, None::<&str>)?;
            let menu = Menu::with_items(app, &[&toggle_item, &resync_item, &quit_item])?;

            let tray_bytes = include_bytes!("../icons/tray.png");
            let tray_img = Image::from_bytes(tray_bytes)?;

            TrayIconBuilder::with_id("aura-tray")
                .icon_templated(tray_img)
                .tooltip("AuraEQ — 桌面均衡器")
                .menu(&menu)
                .show_menu_on_left_click(false)
                .on_menu_event(|app, event| match event.id.as_ref() {
                    "toggle" => toggle_settings_popover(app),
                    "resync" => {
                        let enabled = app
                            .try_state::<AppState>()
                            .and_then(|s| s.config.lock().ok().map(|c| c.enabled))
                            .unwrap_or(true);
                        sync_wallpaper_windows(app, enabled);
                    }
                    "quit" => {
                        if let Some(st) = app.try_state::<AppState>() {
                            st.sys_audio.stop();
                        }
                        app.exit(0);
                    }
                    _ => {}
                })
                .on_tray_icon_event(|tray, event| {
                    if let TrayIconEvent::Click {
                        button: MouseButton::Left,
                        button_state: MouseButtonState::Up,
                        ..
                    } = event
                    {
                        toggle_settings_popover(tray.app_handle());
                    }
                })
                .build(app)?;

            Ok(())
        })
        .run(tauri::generate_context!())
        .expect("error while running AuraEQ");
}
