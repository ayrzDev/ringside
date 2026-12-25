//! ChatGPT accounts for Codex: `~/.codex` and every `~/.codex-<slug>`, as the Mac's
//! `CodexProfile.discover`. Each keeps its sign-in and its sessions in its own folder, and the
//! sign-in stays Codex's: this reads who it is, and `codex login` is what writes it.

use crate::claude_accounts::{valid_id, AccountView};
use crate::claude_auth::AuthState;
use crate::config::{CodexProfileConfig, Config};
use crate::AppState;
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Mutex;
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tauri::{AppHandle, Emitter, Manager};

#[derive(Clone, Debug)]
pub struct Profile {
    /// `default`, or the `<slug>` of `~/.codex-<slug>`
    pub id: String,
    pub name: String,
    pub dir: PathBuf,
    pub enabled: bool,
    pub address: Option<String>,
    pub plan: Option<String>,
    /// Hash of who is signed in, to tell two folders holding one account
    pub identity: Option<String>,
}

impl Profile {
    pub fn is_default(&self) -> bool { self.id == "default" }
    /// The id of the ring this account has on its own.
    pub fn cell(&self) -> String { cell_id(&self.id) }
}

pub fn cell_id(id: &str) -> String {
    if id == "default" { "codex".into() } else { format!("codex@{id}") }
}

fn directory(home: &Path, id: &str) -> Option<PathBuf> {
    if id == "default" { Some(home.join(".codex")) }
    else if valid_id(id) { Some(home.join(format!(".codex-{id}"))) }
    else { None }
}

/// What makes a folder a Codex profile, the Mac's list: a signed-out one still has settings or
/// sessions, and keeps its row so it can be signed in again.
fn is_profile_dir(dir: &Path) -> bool {
    ["auth.json", "config.toml", "sessions", "history.jsonl", "state_5.sqlite", "sqlite/codex-dev.db"]
        .iter().any(|name| dir.join(name).exists())
}

/// A one-way mark of who is signed in. Only ever compared; never written anywhere.
pub fn identity(parts: &[&str]) -> String {
    let joined = parts.join("\u{0}");
    let digest = ring::digest::digest(&ring::digest::SHA256, joined.as_bytes());
    digest.as_ref().iter().map(|b| format!("{b:02x}")).collect()
}

#[derive(Clone, Default, PartialEq, Debug)]
struct SignedIn {
    address: Option<String>,
    plan: Option<String>,
    identity: Option<String>,
}

fn parse_sign_in(text: &str) -> SignedIn {
    let Ok(root) = serde_json::from_str::<serde_json::Value>(text) else { return SignedIn::default() };
    let tokens = &root["tokens"];
    let Some(account) = tokens["account_id"].as_str().filter(|a| !a.is_empty()) else { return SignedIn::default() };
    let claims = tokens["id_token"].as_str().and_then(crate::codex::jwt_claims);
    let claim = |pointer: &str| claims.as_ref().and_then(|c| c.pointer(pointer)?.as_str()).filter(|s| !s.is_empty());
    let address = claim("/email").map(String::from);
    SignedIn {
        identity: Some(identity(&[account, address.as_deref().unwrap_or("")])),
        plan: claim("/https:~1~1api.openai.com~1auth/chatgpt_plan_type").map(String::from),
        address,
    }
}

type Stamp = (Option<SystemTime>, u64);

/// The pages and the taskbar ask for the accounts often: a sign-in is parsed only when it changes.
static SIGN_INS: Mutex<BTreeMap<PathBuf, (Stamp, SignedIn)>> = Mutex::new(BTreeMap::new());

fn signed_in(dir: &Path) -> SignedIn {
    let path = dir.join("auth.json");
    let Ok(meta) = std::fs::metadata(&path) else { return SignedIn::default() };
    let stamp = (meta.modified().ok(), meta.len());
    let mut cache = SIGN_INS.lock().unwrap_or_else(|e| e.into_inner());
    if let Some((seen, account)) = cache.get(&path) {
        if *seen == stamp { return account.clone(); }
    }
    // Not remembered when the read fails: the file may be readable again without having changed
    let Ok(text) = std::fs::read_to_string(&path) else { return SignedIn::default() };
    let account = parse_sign_in(&text);
    cache.insert(path, (stamp, account.clone()));
    account
}

/// Who is signed in to `dir`; a stat unless `auth.json` has changed since it was last read.
pub(crate) fn identity_in(dir: &Path) -> Option<String> {
    signed_in(dir).identity
}

/// The default account first, then the others by folder name. A folder added in Settings stays
/// listed after signing out of it; one deleted from disk does not.
pub fn profiles_at(home: &Path, cfg: &Config) -> Vec<Profile> {
    let mut extras: Vec<String> = std::fs::read_dir(home).into_iter().flatten().flatten().filter_map(|e| {
        let id = e.file_name().to_str()?.strip_prefix(".codex-")?.to_string();
        let added = cfg.codex_profiles.iter().any(|p| p.id == id);
        (id != "default" && valid_id(&id) && e.path().is_dir() && (added || is_profile_dir(&e.path()))).then_some(id)
    }).collect();
    extras.sort();
    std::iter::once("default".to_string()).chain(extras).filter_map(|id| {
        let dir = directory(home, &id)?;
        let account = signed_in(&dir);
        let enabled = cfg.codex_profiles.iter().find(|p| p.id == id).map(|p| p.enabled).unwrap_or(true);
        let name = if id == "default" { "Codex".to_string() } else { format!("Codex ({id})") };
        Some(Profile { id, name, dir, enabled, address: account.address, plan: account.plan, identity: account.identity })
    }).collect()
}

pub fn profiles(cfg: &Config) -> Vec<Profile> {
    dirs::home_dir().map(|home| profiles_at(&home, cfg)).unwrap_or_default()
}

/// The accounts to read and to draw: switched on, and the default one only where Codex is there.
pub fn active(cfg: &Config) -> Vec<Profile> {
    profiles(cfg).into_iter().filter(|p| p.enabled && (!p.is_default() || crate::codex::present())).collect()
}

/// The `CODEX_HOME` for a child process that reads an account, or None to leave the inherited one.
///
/// A named account always gets its own folder. So does the default one, unless the user has pointed
/// `CODEX_HOME` somewhere of their own, which is left as it was: an inherited value naming one of
/// the account folders (Ringside started from inside that account's session) would otherwise show
/// that account's figures as the default's.
pub fn child_home(home: &Path, profile_dir: &Path, is_default: bool, inherited: Option<&Path>) -> Option<PathBuf> {
    if is_default {
        if let Some(own) = inherited.filter(|p| p.is_dir()) {
            let name = own.file_name().map(|n| n.to_string_lossy().to_lowercase()).unwrap_or_default();
            let beside_home = own.parent().and_then(|p| p.canonicalize().ok()) == home.canonicalize().ok();
            if !(beside_home && (name == ".codex" || name.starts_with(".codex-"))) {
                return None;
            }
        }
    }
    Some(profile_dir.to_path_buf())
}

// ---------------- Settings ----------------

// Off the UI thread: it reads files
#[tauri::command(async)]
pub fn get_codex_accounts(app: AppHandle) -> Vec<AccountView> {
    let st = app.state::<AppState>();
    let cfg = st.cfg.lock().unwrap().clone();
    let profiles = profiles(&cfg);
    let usage = st.codex.lock().unwrap().clone();
    let mut views: Vec<AccountView> = profiles.into_iter().map(|mut p| {
        let recorded = usage.accounts.iter().find(|s| s.id == p.id).map(|s| &s.identity)
            .or((p.is_default() && usage.accounts.is_empty()).then_some(&usage.identity));
        if recorded.is_some_and(|r| r.as_deref() == Some(crate::codex::ELSEWHERE)) {
            p.address = None;
        }
        let theirs = recorded.is_none_or(|r| crate::codex::same_sign_in(r.as_deref(), p.identity.as_deref()));
        let (status, note, fetched_at, backoff_until) = match usage.accounts.iter().find(|s| s.id == p.id).filter(|_| theirs) {
            Some(s) => (s.status.clone(), s.note.clone(), s.fetched_at, s.backoff_until),
            // A lone default account publishes no account list: the reading is its own.
            None if theirs && p.is_default() && usage.accounts.is_empty() && p.enabled =>
                (usage.status.clone(), usage.note.clone(), usage.fetched_at, usage.backoff_until),
            None => (String::new(), String::new(), 0, 0),
        };
        // Codex may keep the default sign-in outside the folder; a reading says it is there.
        let connected = p.dir.join("auth.json").is_file() || matches!(status.as_str(), "ok" | "stale");
        AccountView { connected, status: if status.is_empty() && !connected { "needsAuth".into() } else { status },
            fetched_at, backoff_until, note, id: p.id, name: p.name, address: p.address, enabled: p.enabled }
    }).collect();
    // An account being added has nothing in its folder yet.
    let auth = auth_state();
    if let Some(id) = auth.profile_id.filter(|id| auth.busy && !views.iter().any(|v| &v.id == id)) {
        views.push(AccountView { name: format!("Codex ({id})"), id, address: None, enabled: true, connected: false,
            status: "needsAuth".into(), fetched_at: 0, backoff_until: 0, note: String::new() });
    }
    views
}

/// A new account's folder, numbered from 2.
fn next_id(home: &Path, cfg: &Config) -> String {
    (2u32..).map(|n| n.to_string())
        .find(|id| !cfg.codex_profiles.iter().any(|p| &p.id == id) && directory(home, id).is_some_and(|dir| dir.symlink_metadata().is_err()))
        .unwrap_or_default()
}

fn set_config(app: &AppHandle, id: &str, enabled: Option<bool>) -> Result<(), String> {
    let st = app.state::<AppState>();
    let mut cfg = st.cfg.lock().unwrap();
    let mut next = cfg.clone();
    next.codex_profiles.retain(|p| p.id != id);
    if let Some(enabled) = enabled {
        next.codex_profiles.push(CodexProfileConfig { id: id.into(), enabled });
    }
    crate::config::save_checked(&next)?;
    *cfg = next;
    Ok(())
}

/// Long enough to sign in through a browser, short enough that an abandoned account goes away.
const NEW_ACCOUNT_SIGN_IN: Duration = Duration::from_secs(5 * 60);
const LOGIN_TIMEOUT: Duration = Duration::from_secs(15 * 60);

/// Makes the next account's folder and opens `codex login` in it. A sign-in that does not finish,
/// in time or at all, takes the folder with it.
#[tauri::command]
pub fn add_codex_account(app: AppHandle) -> Result<String, String> {
    let home = dirs::home_dir().ok_or("Home directory unavailable")?;
    let id = next_id(&home, &app.state::<AppState>().cfg.lock().unwrap());
    let dir = directory(&home, &id).ok_or("Unable to create the account folder")?;
    std::fs::create_dir(&dir).map_err(|_| "Unable to create the account folder")?;
    let handle = app.clone();
    let folder = dir.clone();
    let added = id.clone();
    let started = set_config(&app, &id, Some(true)).and_then(|()| {
        start_login(&dir, &id, NEW_ACCOUNT_SIGN_IN, move || {
            if !folder.join("auth.json").is_file() {
                let _ = std::fs::remove_dir_all(&folder);
                let _ = set_config(&handle, &added, None);
            }
            changed(&handle);
        })
    });
    if let Err(e) = started {
        let _ = std::fs::remove_dir(&dir); // only the newly-created, still-empty directory
        let _ = set_config(&app, &id, None);
        return Err(e);
    }
    changed(&app);
    Ok(id)
}

#[tauri::command]
pub fn set_codex_account_enabled(app: AppHandle, id: String, enabled: bool) -> Result<(), String> {
    let cfg = app.state::<AppState>().cfg.lock().unwrap().clone();
    if !profiles(&cfg).iter().any(|p| p.id == id) {
        return Err("Unknown ChatGPT account".into());
    }
    set_config(&app, &id, Some(enabled))?;
    changed(&app);
    Ok(())
}

/// Signs an account in again.
#[tauri::command]
pub fn connect_codex_account(app: AppHandle, id: String) -> Result<(), String> {
    let cfg = app.state::<AppState>().cfg.lock().unwrap().clone();
    let p = profiles(&cfg).into_iter().find(|p| p.id == id).ok_or("Unknown ChatGPT account")?;
    let handle = app.clone();
    start_login(&p.dir, &p.id, LOGIN_TIMEOUT, move || changed(&handle))
}

fn changed(app: &AppHandle) {
    crate::codex::request_refresh();
    let _ = app.emit("codex_accounts_changed", ());
}

// ---------------- Sign-in ----------------

static BUSY: AtomicBool = AtomicBool::new(false);
static MESSAGE: Mutex<String> = Mutex::new(String::new());
static PROFILE_ID: Mutex<Option<String>> = Mutex::new(None);
static DEADLINE: AtomicU64 = AtomicU64::new(0);

#[tauri::command]
pub fn get_codex_auth() -> AuthState { auth_state() }

fn auth_state() -> AuthState {
    let message = MESSAGE.lock().unwrap_or_else(|e| e.into_inner()).clone();
    let profile_id = PROFILE_ID.lock().unwrap_or_else(|e| e.into_inner()).clone();
    AuthState { busy: BUSY.load(Ordering::Acquire), message, profile_id, deadline: DEADLINE.load(Ordering::Acquire) }
}

// Nothing is interpolated: the CLI and the folder arrive through the environment. A named account
// keeps its sign-in in a file, or Codex may put it in a store the folder has no part in.
#[cfg(windows)]
const LOGIN_SCRIPT: &str = "$Host.UI.RawUI.WindowTitle = 'Ringside - ChatGPT sign-in'; Write-Host 'Complete sign-in in your browser.'; $store = @(); if ($env:CODENOTCH_CODEX_FILE_STORE) { $store = '-c', 'cli_auth_credentials_store=file' }; & $env:CODENOTCH_CODEX_CLI @store login; $loginResult = $LASTEXITCODE; if ($loginResult -eq 0) { Write-Host 'Sign-in complete. Ringside will refresh automatically.'; Start-Sleep -Seconds 2 } else { Write-Host 'Sign-in failed or cancelled. Retry from Ringside.'; Start-Sleep -Seconds 8 }; exit $loginResult";

#[cfg(not(windows))]
const LOGIN_SH: &str = "echo 'Complete sign-in in your browser.'; \"$CODENOTCH_CODEX_CLI\" ${CODENOTCH_CODEX_FILE_STORE:+-c cli_auth_credentials_store=file} login; r=$?; if [ $r -eq 0 ]; then echo 'Sign-in complete. Ringside will refresh automatically.'; sleep 2; else echo 'Sign-in failed or cancelled. Retry from Ringside.'; sleep 8; fi; exit $r";

fn login_command(cli: &Path, profile_dir: &Path) -> Result<Command, String> {
    #[cfg(windows)]
    let mut cmd = {
        let root = std::env::var_os("SystemRoot").ok_or("Windows directory unavailable.")?;
        let mut cmd = Command::new(PathBuf::from(root).join("System32/WindowsPowerShell/v1.0/powershell.exe"));
        cmd.args(["-NoLogo", "-NoProfile", "-Command", LOGIN_SCRIPT]);
        use std::os::windows::process::CommandExt;
        cmd.creation_flags(0x0000_0010); // visible console only after a user's click
        cmd
    };
    #[cfg(not(windows))]
    let mut cmd = {
        let term = crate::claude_auth::terminal_emulator().ok_or("No terminal emulator found. Run `codex login` yourself.")?;
        let mut cmd = Command::new(term);
        cmd.args(["-e", "sh", "-c", LOGIN_SH]);
        cmd
    };
    cmd.env("CODENOTCH_CODEX_CLI", cli).env("CODEX_HOME", profile_dir)
        .current_dir(dirs::home_dir().ok_or("Home directory unavailable.")?);
    // An added account keeps its sign-in in its folder; the default keeps Codex's own choice
    if profile_dir.file_name().is_some_and(|name| name != ".codex") {
        cmd.env("CODENOTCH_CODEX_FILE_STORE", "1");
    }
    Ok(cmd)
}

/// `ended` runs once the sign-in window has closed or been given up on, before another can start.
fn start_login(profile_dir: &Path, profile_id: &str, timeout: Duration, ended: impl FnOnce() + Send + 'static) -> Result<(), String> {
    let cli = crate::codex::login_cli().ok_or("Codex CLI not found. Install it first.")?;
    if BUSY.compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire).is_err() {
        return Err("A ChatGPT sign-in is already running.".into());
    }
    let spawned = login_command(&cli, profile_dir)
        .and_then(|mut cmd| cmd.spawn().map_err(|_| "Unable to open the sign-in window.".to_string()));
    let mut child = match spawned {
        Ok(child) => child,
        Err(e) => {
            BUSY.store(false, Ordering::Release);
            return Err(e);
        }
    };
    *PROFILE_ID.lock().unwrap_or_else(|e| e.into_inner()) = Some(profile_id.to_string());
    *MESSAGE.lock().unwrap_or_else(|e| e.into_inner()) = "Complete sign-in in the browser or terminal window.".into();
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
    DEADLINE.store((now + timeout).as_millis() as u64, Ordering::Release);
    std::thread::spawn(move || {
        let ok = crate::claude_auth::wait_child(&mut child, timeout);
        *MESSAGE.lock().unwrap_or_else(|e| e.into_inner()) = if ok { "Sign-in complete. Refreshing usage..." } else {
            "Sign-in cancelled, failed or timed out. Try again."
        }.into();
        DEADLINE.store(0, Ordering::Release);
        ended();
        BUSY.store(false, Ordering::Release);
    });
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_home(name: &str) -> PathBuf {
        let home = std::env::temp_dir().join(format!("codenotch-codex-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&home);
        std::fs::create_dir_all(&home).unwrap();
        home
    }

    fn jwt(claims: &str) -> String {
        use base64::Engine;
        format!("h.{}.s", base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(claims))
    }

    #[test]
    fn profile_paths_cannot_escape_home() {
        let home = Path::new("/fixture");
        for id in ["../secret", "/tmp/x", "work/other", "work\\other", "", ".", "..", "a\"b", "<x>", "a\nb"] { assert!(directory(home, id).is_none(), "{id}"); }
        assert_eq!(directory(home, "work-2").unwrap(), home.join(".codex-work-2"));
    }

    #[test]
    fn folders_codex_has_used_are_accounts_signed_in_or_not() {
        let home = temp_home("profiles");
        for (folder, file) in [(".codex-work", Some("auth.json")), (".codex-out", Some("config.toml")),
            (".codex-empty", None), (".codex-added", None), (".codex-bad name", Some("auth.json")), (".codexbar", Some("auth.json"))] {
            std::fs::create_dir_all(home.join(folder)).unwrap();
            if let Some(file) = file { std::fs::write(home.join(folder).join(file), "{}").unwrap(); }
        }
        std::fs::write(home.join(".codex-file"), "").unwrap();
        let mut cfg = Config::default();
        cfg.codex_profiles.push(CodexProfileConfig { id: "added".into(), enabled: true });
        cfg.codex_profiles.push(CodexProfileConfig { id: "work".into(), enabled: false });
        cfg.codex_profiles.push(CodexProfileConfig { id: "gone".into(), enabled: true });
        let found = profiles_at(&home, &cfg);
        let _ = std::fs::remove_dir_all(&home);
        assert_eq!(found.iter().map(|p| (p.id.as_str(), p.cell(), p.enabled)).collect::<Vec<_>>(), [
            ("default", "codex".to_string(), true), ("added", "codex@added".to_string(), true),
            ("bad name", "codex@bad name".to_string(), true), ("out", "codex@out".to_string(), true), ("work", "codex@work".to_string(), false)]);
    }

    #[test]
    fn the_sign_in_names_the_account_and_marks_it_without_keeping_who() {
        let claims = r#"{"email":"me@example.com","https://api.openai.com/auth":{"chatgpt_plan_type":"pro"}}"#;
        let auth = |account: &str, claims: &str| serde_json::json!({"tokens": {"account_id": account, "id_token": jwt(claims)}}).to_string();
        let one = parse_sign_in(&auth("acct-1", claims));
        assert_eq!((one.address.as_deref(), one.plan.as_deref()), (Some("me@example.com"), Some("pro")));
        let mark = one.identity.clone().unwrap();
        assert_eq!(mark.len(), 64);
        assert!(!mark.contains("example") && !mark.contains("acct"));
        assert_eq!(parse_sign_in(&auth("acct-1", claims)).identity, one.identity);
        assert_ne!(parse_sign_in(&auth("acct-2", claims)).identity, one.identity);
        // A team workspace is one account id with several people in it.
        assert_ne!(parse_sign_in(&auth("acct-1", r#"{"email":"you@example.com"}"#)).identity, one.identity);
        for signed_out in ["{}", "not json", r#"{"tokens":{"account_id":""}}"#] {
            assert_eq!(parse_sign_in(signed_out), SignedIn::default(), "{signed_out}");
        }
    }

    #[test]
    fn an_inherited_codex_home_cannot_make_one_account_read_another() {
        let home = temp_home("env");
        for folder in [".codex", ".codex-work", "custom"] { std::fs::create_dir_all(home.join(folder)).unwrap(); }
        let (default, work) = (home.join(".codex"), home.join(".codex-work"));
        let at = |dir: &Path, is_default: bool, inherited: Option<&str>|
            child_home(&home, dir, is_default, inherited.map(|p| home.join(p)).as_deref());
        for inherited in [None, Some(".codex"), Some(".codex-work"), Some("missing")] {
            assert_eq!(at(&default, true, inherited), Some(default.clone()), "{inherited:?}");
        }
        assert_eq!(at(&default, true, Some("custom")), None, "a folder of the user's own is left alone");
        for inherited in [None, Some("custom"), Some(".codex")] {
            assert_eq!(at(&work, false, inherited), Some(work.clone()), "{inherited:?}");
        }
        let _ = std::fs::remove_dir_all(&home);
    }

    #[test]
    fn a_new_account_takes_the_next_free_number() {
        let mut cfg = Config::default();
        let home = Path::new("/codenotch-nonexistent-fixture");
        assert_eq!(next_id(home, &cfg), "2");
        cfg.codex_profiles.push(CodexProfileConfig { id: "2".into(), enabled: true });
        assert_eq!(next_id(home, &cfg), "3");
    }

    #[test]
    fn the_folder_reaches_the_sign_in_as_data() {
        let cli = Path::new("/fixture with spaces/O'Brien/codex");
        let profile = Path::new("/home/fixture/.codex-2");
        // Without a terminal there is no command to look at.
        let Ok(cmd) = login_command(cli, profile) else { return };
        assert!(cmd.get_envs().any(|(k, v)| k == "CODEX_HOME" && v == Some(profile.as_os_str())));
        assert!(cmd.get_envs().any(|(k, v)| k == "CODENOTCH_CODEX_CLI" && v == Some(cli.as_os_str())));
        assert!(cmd.get_args().all(|a| !a.to_string_lossy().contains("O'Brien") && !a.to_string_lossy().contains(".codex-2")));
    }

    #[test]
    fn folder_names_become_account_ids_in_a_fixed_order() {
        let home = temp_home("names");
        let long = "a".repeat(64);
        // Names the Mac would list and `valid_id` does not (`_`, `.`, non-ASCII) are left unasserted.
        let folders = [".codex-", ".codexfoo", ".codex-default", ".codex-2", ".codex-10", ".codex-Work", ".codex--x"];
        for folder in folders.iter().map(|f| f.to_string()).chain([format!(".codex-{long}")]) {
            std::fs::create_dir_all(home.join(&folder)).unwrap();
            std::fs::write(home.join(&folder).join("config.toml"), "").unwrap();
        }
        let found: Vec<String> = profiles_at(&home, &Config::default()).into_iter().map(|p| p.id).collect();
        let _ = std::fs::remove_dir_all(&home);
        assert_eq!(found, ["default", "-x", "10", "2", "Work", long.as_str()]);
    }

    #[test]
    fn a_home_that_is_empty_or_missing_still_has_the_default_row() {
        let found = profiles_at(Path::new("/codenotch-nonexistent-fixture"), &Config::default());
        assert_eq!(found.iter().map(|p| (p.id.as_str(), p.identity.is_none())).collect::<Vec<_>>(), [("default", true)]);
    }

    #[test]
    fn a_file_where_an_account_folder_would_be_is_not_one_even_when_settings_name_it() {
        let home = temp_home("filefolder");
        std::fs::write(home.join(".codex-2"), "").unwrap();
        let mut cfg = Config::default();
        cfg.codex_profiles.push(CodexProfileConfig { id: "2".into(), enabled: true });
        assert_eq!(profiles_at(&home, &cfg).len(), 1);
        assert_eq!(next_id(&home, &Config::default()), "3", "the file's name is taken");
        let _ = std::fs::remove_dir_all(&home);
    }

    #[test]
    fn a_broken_sign_in_file_lists_the_account_with_nobody_in_it() {
        let home = temp_home("brokenauth");
        let cases: [(&str, &[u8]); 6] = [("empty", b""), ("garbage", b"{not json"), ("binary", &[0xff, 0xfe, 0x00]),
            ("apikey", br#"{"OPENAI_API_KEY":"sk-fixture","tokens":null}"#), ("array", b"[]"),
            ("number", br#"{"tokens":{"account_id":7}}"#)];
        for (id, bytes) in cases {
            std::fs::create_dir_all(home.join(format!(".codex-{id}"))).unwrap();
            std::fs::write(home.join(format!(".codex-{id}/auth.json")), bytes).unwrap();
        }
        std::fs::create_dir_all(home.join(".codex-folder/auth.json")).unwrap();
        let found = profiles_at(&home, &Config::default());
        let _ = std::fs::remove_dir_all(&home);
        assert_eq!(found.len(), 1 + cases.len() + 1);
        assert!(found.iter().all(|p| p.identity.is_none() && p.address.is_none() && p.plan.is_none()));
    }

    #[test]
    fn two_folders_with_one_sign_in_carry_one_identity_and_a_new_sign_in_is_noticed() {
        let home = temp_home("twins");
        let auth = |account: &str| serde_json::json!({"tokens": {"account_id": account, "id_token": "not-a-jwt"}}).to_string();
        for folder in [".codex", ".codex-copy"] {
            std::fs::create_dir_all(home.join(folder)).unwrap();
            std::fs::write(home.join(folder).join("auth.json"), auth("acct-1")).unwrap();
        }
        let found = profiles_at(&home, &Config::default());
        assert!(found[0].identity.is_some());
        assert_eq!(found[0].identity, found[1].identity);
        std::fs::write(home.join(".codex-copy/auth.json"), auth("another-account-22")).unwrap();
        let after = profiles_at(&home, &Config::default());
        assert_ne!(after[0].identity, after[1].identity);
        std::fs::remove_file(home.join(".codex-copy/auth.json")).unwrap();
        std::fs::write(home.join(".codex-copy/config.toml"), "").unwrap();
        assert_eq!(profiles_at(&home, &Config::default())[1].identity, None);
        let _ = std::fs::remove_dir_all(&home);
    }

    #[cfg(unix)]
    #[test]
    fn a_linked_folder_is_an_account_and_a_dangling_link_is_not() {
        let home = temp_home("links");
        std::fs::create_dir_all(home.join("real")).unwrap();
        std::fs::write(home.join("real/config.toml"), "").unwrap();
        std::os::unix::fs::symlink(home.join("real"), home.join(".codex-linked")).unwrap();
        std::os::unix::fs::symlink(home.join("nowhere"), home.join(".codex-dangling")).unwrap();
        let found: Vec<String> = profiles_at(&home, &Config::default()).into_iter().map(|p| p.id).collect();
        let _ = std::fs::remove_dir_all(&home);
        assert_eq!(found, ["default", "linked"]);
    }

    /// `exists()` follows the link and says no, so the number is offered and `create_dir` then fails
    /// every time: no further account can be added until the link is removed by hand.
    #[cfg(unix)]
    #[test]
    fn a_dangling_link_does_not_hold_up_the_next_account() {
        let home = temp_home("dangling-next");
        std::os::unix::fs::symlink(home.join("nowhere"), home.join(".codex-2")).unwrap();
        let id = next_id(&home, &Config::default());
        let made = std::fs::create_dir(directory(&home, &id).unwrap());
        let _ = std::fs::remove_dir_all(&home);
        assert!(made.is_ok(), "offered {id}: {made:?}");
    }
}
