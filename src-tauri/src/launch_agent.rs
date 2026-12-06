use std::fs;
use std::path::PathBuf;
use std::process::Command;

const AGENT_LABEL: &str = "com.auraeq.desktop";

fn plist_path() -> Option<PathBuf> {
    let home = std::env::var("HOME").ok()?;
    Some(
        PathBuf::from(home)
            .join("Library")
            .join("LaunchAgents")
            .join(format!("{AGENT_LABEL}.plist")),
    )
}

fn current_uid() -> String {
    Command::new("id")
        .arg("-u")
        .output()
        .ok()
        .and_then(|o| String::from_utf8(o.stdout).ok())
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "501".to_string())
}

fn target_executable() -> String {
    let installed = PathBuf::from("/Applications/AuraEQ.app/Contents/MacOS/AuraEQ");
    if installed.exists() {
        return installed.to_string_lossy().into_owned();
    }
    std::env::current_exe()
        .map(|p| p.to_string_lossy().into_owned())
        .unwrap_or_else(|_| "/Applications/AuraEQ.app/Contents/MacOS/AuraEQ".to_string())
}

pub fn is_enabled() -> bool {
    plist_path().map(|p| p.exists()).unwrap_or(false)
}

pub fn set_enabled(enable: bool) -> Result<bool, String> {
    let path = plist_path().ok_or_else(|| "Unable to resolve HOME directory".to_string())?;
    let uid = current_uid();
    let domain = format!("gui/{uid}");
    let service = format!("{domain}/{AGENT_LABEL}");

    if !enable {
        let _ = Command::new("launchctl")
            .args(["bootout", &service])
            .output();
        if path.exists() {
            let _ = fs::remove_file(&path);
        }
        return Ok(false);
    }

    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| format!("Failed to create LaunchAgents dir: {e}"))?;
    }

    let exe = target_executable();
    let plist = format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>{AGENT_LABEL}</string>
    <key>ProgramArguments</key>
    <array>
        <string>{exe}</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <dict>
        <key>SuccessfulExit</key>
        <false/>
    </dict>
    <key>ThrottleInterval</key>
    <integer>3</integer>
    <key>ProcessType</key>
    <string>Interactive</string>
</dict>
</plist>
"#
    );

    fs::write(&path, plist).map_err(|e| format!("Failed to write LaunchAgent plist: {e}"))?;

    // Reload cleanly with launchctl
    let _ = Command::new("launchctl")
        .args(["bootout", &service])
        .output();
    let _ = Command::new("launchctl")
        .args(["bootstrap", &domain, &path.to_string_lossy()])
        .output();

    Ok(true)
}
