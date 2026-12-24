//! Merges codenotch-hook.exe into ~/.claude/settings.json without overwriting the user's own hooks.
//! Identification: the command contains "codenotch-hook". A backup is written first.

use serde_json::{json, Value};
use std::path::PathBuf;

/// (Claude Code event name, whether it needs a matcher, the internal event reported to Codenotch)
const WIRING: &[(&str, bool, &str)] = &[
    ("SessionStart", false, "session_start"),
    ("UserPromptSubmit", false, "running"),
    ("PreToolUse", true, "running"),
    ("PostToolUse", true, "running"),
    ("Notification", false, "attention"),
    ("Stop", false, "done"),
    ("SessionEnd", false, "session_end"),
];

fn settings_path() -> Option<PathBuf> {
    dirs::home_dir().map(|h| h.join(".claude").join("settings.json"))
}

fn is_ours(entry: &Value) -> bool {
    entry["hooks"]
        .as_array()
        .map(|hs| {
            hs.iter().any(|h| {
                h["command"]
                    .as_str()
                    .map(|c| c.contains("codenotch-hook") || c.contains("eatbean-hook") || c.contains("pacman-hook"))
                    .unwrap_or(false)
            })
        })
        .unwrap_or(false)
}

fn load(path: &PathBuf) -> Value {
    std::fs::read_to_string(path)
        .ok()
        .and_then(|t| serde_json::from_str(&t).ok())
        .unwrap_or_else(|| json!({}))
}

fn backup_and_write(path: &PathBuf, root: &Value) -> Result<(), String> {
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    }
    if path.exists() {
        let ts = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);
        let _ = std::fs::copy(path, path.with_extension(format!("json.codenotch-bak-{ts}")));
    }
    let txt = serde_json::to_string_pretty(root).map_err(|e| e.to_string())?;
    std::fs::write(path, txt).map_err(|e| e.to_string())
}

/// The hook beside this program, where the installer puts it.
fn hook_path() -> Result<PathBuf, String> {
    Ok(std::env::current_exe()
        .map_err(|e| e.to_string())?
        .parent()
        .ok_or("cannot locate the program directory")?
        .join("codenotch-hook.exe"))
}

/// On only when Claude Code has hooks of ours and every one runs this install's helper, which is
/// there. One left from another install, or from before the app was renamed or moved, reads as off,
/// so turning the switch on rewrites it.
fn points_here(settings: &Value, hook: &str, exists: bool) -> bool {
    // Windows paths compare without regard to case.
    let ours = format!("\"{hook}\" ").to_lowercase();
    let commands: Vec<String> = settings["hooks"].as_object().into_iter().flatten()
        .filter_map(|(_, entries)| entries.as_array()).flatten()
        .filter(|entry| is_ours(entry))
        .flat_map(|entry| entry["hooks"].as_array().into_iter().flatten())
        .filter_map(|h| h["command"].as_str())
        .filter(|c| c.contains("codenotch-hook") || c.contains("eatbean-hook") || c.contains("pacman-hook"))
        .map(str::to_lowercase)
        .collect();
    exists && !commands.is_empty() && commands.iter().all(|c| c.starts_with(&ours))
}

pub fn is_installed() -> bool {
    let (Some(path), Ok(hook)) = (settings_path(), hook_path()) else { return false };
    points_here(&load(&path), &hook.display().to_string(), hook.is_file())
}

pub fn install() -> Result<String, String> {
    let path = settings_path().ok_or("cannot find the user directory")?;
    let hook_exe = hook_path()?;
    if !hook_exe.exists() {
        return Err(format!("missing {}", hook_exe.display()));
    }

    let mut root = load(&path);
    if !root.is_object() {
        root = json!({});
    }
    if !root["hooks"].is_object() {
        root["hooks"] = json!({});
    }

    for (event, need_matcher, internal) in WIRING {
        let arr = root["hooks"][*event].as_array().cloned().unwrap_or_default();
        // Remove our own older entries first
        let mut arr: Vec<Value> = arr.into_iter().filter(|e| !is_ours(e)).collect();
        let cmd = format!("\"{}\" {}", hook_exe.display(), internal);
        let mut entry = json!({
            "hooks": [{ "type": "command", "command": cmd, "timeout": 5 }]
        });
        if *need_matcher {
            entry["matcher"] = json!("*");
        }
        arr.push(entry);
        root["hooks"][*event] = json!(arr);
    }

    backup_and_write(&path, &root)?;
    Ok(format!("wrote {} ({} events)", path.display(), WIRING.len()))
}

pub fn uninstall() -> Result<String, String> {
    let path = settings_path().ok_or("cannot find the user directory")?;
    if !path.exists() {
        return Ok("settings.json does not exist, nothing to uninstall".into());
    }
    let mut root = load(&path);
    let Some(hooks) = root["hooks"].as_object_mut() else {
        return Ok("no hooks configuration found".into());
    };
    let mut removed = 0;
    for (_, v) in hooks.iter_mut() {
        if let Some(arr) = v.as_array() {
            let filtered: Vec<Value> = arr.iter().filter(|e| !is_ours(e)).cloned().collect();
            removed += arr.len() - filtered.len();
            *v = json!(filtered);
        }
    }
    backup_and_write(&path, &root)?;
    Ok(format!("removed {removed} Ringside hook(s)"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hooks_read_as_installed_only_when_they_run_this_installs_helper() {
        let here = r"C:\Users\u\AppData\Local\Ringside\codenotch-hook.exe";
        let settings = |commands: &[&str]| json!({"hooks": {"Stop": commands.iter()
            .map(|c| json!({"hooks": [{"type": "command", "command": c}]})).collect::<Vec<_>>()}});
        let ours = format!("\"{here}\" done");
        assert!(points_here(&settings(&[&ours, "my-own-hook"]), here, true));
        assert!(points_here(&settings(&[&ours.replace("Users", "users").replace("Ringside", "ringside")]), here, true), "paths ignore case");
        assert!(!points_here(&settings(&[&ours]), here, false), "the helper is gone");
        let old = r#""C:\Users\u\AppData\Local\Codenotch\codenotch-hook.exe" done"#;
        assert!(!points_here(&settings(&[old]), here, true), "another install's");
        assert!(!points_here(&settings(&[&ours, old]), here, true), "one stale entry is enough");
        assert!(!points_here(&settings(&[r#""C:\x\eatbean-hook.exe" done"#]), here, true));
        for empty in [settings(&["my-own-hook"]), json!({}), json!({"hooks": "nonsense"})] {
            assert!(!points_here(&empty, here, true), "{empty}");
        }
    }
}
