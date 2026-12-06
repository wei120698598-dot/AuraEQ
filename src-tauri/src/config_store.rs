use crate::AuraConfig;
use std::fs;
use std::path::PathBuf;

fn config_file_path() -> Option<PathBuf> {
    let home = std::env::var("HOME").ok()?;
    Some(
        PathBuf::from(home)
            .join("Library")
            .join("Application Support")
            .join("AuraEQ")
            .join("config.json"),
    )
}

pub fn load_config() -> AuraConfig {
    let Some(path) = config_file_path() else {
        return AuraConfig::default();
    };
    let Ok(raw) = fs::read_to_string(&path) else {
        return AuraConfig::default();
    };
    serde_json::from_str::<AuraConfig>(&raw).unwrap_or_default()
}

pub fn save_config(cfg: &AuraConfig) {
    let Some(path) = config_file_path() else {
        return;
    };
    if let Some(parent) = path.parent() {
        let _ = fs::create_dir_all(parent);
    }
    if let Ok(json) = serde_json::to_string_pretty(cfg) {
        let _ = fs::write(&path, json);
    }
}
