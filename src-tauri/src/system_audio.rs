use std::io::{BufRead, BufReader};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::{Arc, Mutex};
use tauri::{AppHandle, Emitter, Manager};

/// Manages the native macOS CoreAudio Process Tap helper (`auraeq-tap`)
/// that streams 64-band log-scaled FFT frames at 60fps (`aura-spectrum`).
pub struct SystemAudioManager {
    child: Arc<Mutex<Option<Child>>>,
}

impl SystemAudioManager {
    pub fn new() -> Self {
        Self {
            child: Arc::new(Mutex::new(None)),
        }
    }

    pub fn stop(&self) {
        if let Ok(mut guard) = self.child.lock() {
            if let Some(mut c) = guard.take() {
                let _ = c.kill();
                let _ = c.wait();
            }
        }
    }

    pub fn start(&self, app: AppHandle) -> Result<(), String> {
        self.stop();

        let helper_path = resolve_helper_binary(&app)
            .ok_or_else(|| "System audio helper binary not found".to_string())?;

        let mut child = Command::new(&helper_path)
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|e| format!("Failed to launch audio tap helper: {e}"))?;

        let stdout = child.stdout.take();
        let stderr = child.stderr.take();

        if let Ok(mut guard) = self.child.lock() {
            *guard = Some(child);
        }

        if let Some(out) = stdout {
            let app_out = app.clone();
            std::thread::spawn(move || {
                let reader = BufReader::new(out);
                for line in reader.lines().map_while(Result::ok) {
                    if let Some(rest) = line.strip_prefix("EQ:") {
                        let bands: Vec<u8> = rest
                            .split(',')
                            .filter_map(|v| v.parse::<u8>().ok())
                            .collect();
                        if !bands.is_empty() {
                            // Broadcast 60fps spectrum to every connected monitor's wallpaper window
                            for (label, _) in app_out.webview_windows() {
                                if label == "wallpaper" || label.starts_with("wallpaper-") {
                                    let _ = app_out.emit_to(&label, "aura-spectrum", &bands);
                                }
                            }
                        }
                    } else if let Some(json_str) = line.strip_prefix("LYRIC:") {
                        if let Ok(val) = serde_json::from_str::<serde_json::Value>(json_str) {
                            for (label, _) in app_out.webview_windows() {
                                if label == "wallpaper" || label.starts_with("wallpaper-") {
                                    let _ = app_out.emit_to(&label, "aura-lyric", &val);
                                }
                            }
                        }
                    } else if let Some(lstatus) = line.strip_prefix("LYRIC_STATUS:") {
                        let _ = app_out.emit("aura-lyric-status", lstatus);
                    } else if let Some(status) = line.strip_prefix("STATUS:") {
                        let _ = app_out.emit("aura-system-audio-status", status);
                    }
                }
            });
        }

        if let Some(err) = stderr {
            let app_err = app.clone();
            std::thread::spawn(move || {
                let reader = BufReader::new(err);
                for line in reader.lines().map_while(Result::ok) {
                    let _ = app_err.emit("aura-system-audio-status", format!("err:{line}"));
                }
            });
        }

        Ok(())
    }
}

fn resolve_helper_binary(_app: &AppHandle) -> Option<PathBuf> {
    if let Ok(exe) = std::env::current_exe() {
        if let Some(dir) = exe.parent() {
            let sibling = dir.join("auraeq-tap");
            if sibling.exists() {
                return Some(sibling);
            }
            let resources = dir.join("../Resources/auraeq-tap");
            if resources.exists() {
                return Some(resources);
            }
        }
    }
    let dev_path = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("bin/auraeq-tap");
    if dev_path.exists() {
        return Some(dev_path);
    }
    None
}
