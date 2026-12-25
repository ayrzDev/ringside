//! Settings' "Move accounts to another computer" and "Import accounts". The page is given names,
//! addresses, states and the one code to show; sign-ins stay on this side.

use crate::transfer::{self, Account, Failure, Problem};
use crate::transfer_store::{write_export, Store};
use crate::AppState;
use serde::Serialize;
use std::sync::atomic::{AtomicU64, Ordering::SeqCst};
use std::sync::Mutex;
use tauri::{AppHandle, Emitter, Manager, WebviewWindow};

/// What lasts between two clicks. Cleared when the dialog closes.
#[derive(Default)]
struct Session {
    /// The file chosen for import, still sealed
    file: Option<Vec<u8>>,
    /// Its accounts, opened
    accounts: Vec<Account>,
    /// The code of the file just saved
    code: Option<String>,
}

/// Held only for a moment, so closing the dialog never waits.
static SESSION: Mutex<Option<Session>> = Mutex::new(None);
/// How many times the dialog was closed: work begun before a close keeps nothing.
static CLOSED: AtomicU64 = AtomicU64::new(0);
/// Held through an import, so two never write at once.
static IMPORTING: Mutex<()> = Mutex::new(());

fn session<T>(use_it: impl FnOnce(&mut Session) -> T) -> T {
    let mut held = SESSION.lock().unwrap_or_else(|e| e.into_inner());
    use_it(held.get_or_insert_with(Session::default))
}

/// `session` for work begun when the dialog had been closed `since` times: nothing is stored if
/// it was closed meanwhile.
fn keep(since: u64, use_it: impl FnOnce(&mut Session)) {
    session(|s| {
        if CLOSED.load(SeqCst) == since {
            use_it(s)
        }
    })
}

#[derive(Serialize)]
pub struct CandidateView {
    id: String,
    provider: &'static str,
    name: String,
    address: Option<String>,
    problem: Option<Problem>,
}

#[derive(Serialize)]
pub struct Saved {
    status: &'static str,
    code: Option<String>,
}

#[derive(Serialize)]
pub struct ItemView {
    provider: String,
    label: String,
    address: Option<String>,
    problem: Option<Problem>,
}

#[derive(Serialize)]
pub struct Preview {
    status: &'static str,
    items: Vec<ItemView>,
}

/// Only the Settings window moves accounts.
fn settings(window: &WebviewWindow) -> Result<(), String> {
    if window.label() == "settings" { Ok(()) } else { Err("Not available here".into()) }
}

/// Whether the variable that moves Claude Code's sign-ins to Credential Manager is on: as Ringside
/// was started with it, or as set for the user or the computer since.
fn credman_variable() -> bool {
    const NAME: &str = "CLAUDE_CODE_FORCE_WINDOWS_CREDMAN";
    let on = |value: &str| ["1", "true", "yes", "on"].contains(&value.trim().to_lowercase().as_str());
    if std::env::var(NAME).is_ok_and(|value| on(&value)) {
        return true;
    }
    #[cfg(windows)]
    {
        use windows::Win32::System::Registry::{HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE, RRF_RT_REG_SZ};
        for (root, key) in [
            (HKEY_CURRENT_USER, "Environment"),
            (HKEY_LOCAL_MACHINE, r"SYSTEM\CurrentControlSet\Control\Session Manager\Environment"),
        ] {
            let mut data = [0u16; 32];
            let mut size = std::mem::size_of_val(&data) as u32;
            if crate::settings_window::reg_get(root, key, NAME, RRF_RT_REG_SZ, data.as_mut_ptr().cast(), &mut size)
                && on(String::from_utf16_lossy(&data[..size as usize / 2]).trim_end_matches('\0'))
            {
                return true;
            }
        }
    }
    false
}

fn store(app: &AppHandle) -> Result<Store, String> {
    Ok(Store {
        home: dirs::home_dir().ok_or("Home directory unavailable")?,
        config: app.state::<AppState>().cfg.lock().unwrap().clone(),
        credman_env: credman_variable(),
        now_ms: crate::now_ms(),
    })
}

#[cfg(windows)]
fn owner(window: &WebviewWindow) -> Result<isize, String> {
    window.hwnd().map(|h| h.0 as isize).map_err(|_| "The window is gone".into())
}

/// The system's file dialog; None when the person cancels.
fn choose(window: &WebviewWindow, save: bool) -> Result<Option<std::path::PathBuf>, String> {
    #[cfg(windows)]
    return crate::transfer_win::choose_file(owner(window)?, save).map_err(|_| "The file dialog could not be opened".into());
    #[cfg(not(windows))]
    {
        let _ = (window, save);
        Err("Available on Windows".into())
    }
}

#[tauri::command]
pub fn transfer_available() -> bool {
    cfg!(windows)
}

#[tauri::command(async)]
pub fn transfer_candidates(app: AppHandle, window: WebviewWindow) -> Result<Vec<CandidateView>, String> {
    settings(&window)?;
    Ok(store(&app)?.candidates().into_iter().map(|c| CandidateView {
        id: c.id, provider: c.provider, name: c.name, address: c.address, problem: c.account.err(),
    }).collect())
}

#[tauri::command(async)]
pub fn transfer_export(app: AppHandle, window: WebviewWindow, ids: Vec<String>) -> Result<Saved, String> {
    settings(&window)?;
    let since = CLOSED.load(SeqCst);
    let answer = |status| Ok(Saved { status, code: None });
    let Some(path) = choose(&window, true)? else { return answer("cancelled") };
    // Read after the dialog: what goes in the file is what is signed in now
    let chosen: Vec<Account> = store(&app)?.candidates().into_iter()
        .filter(|c| ids.contains(&c.id))
        .filter_map(|c| c.account.ok())
        .collect();
    if chosen.is_empty() || chosen.len() != ids.len() {
        return answer("changed");
    }
    let created = chrono::Utc::now().format("%Y-%m-%dT%H:%M:%SZ").to_string();
    let Ok(code) = transfer::make_code() else { return answer("failed") };
    let Ok(file) = transfer::seal(&chosen, &code, &created) else { return answer("failed") };
    if write_export(&file, &path).is_err() {
        return answer("failed");
    }
    let shown = transfer::display_code(&code);
    keep(since, |s| s.code = Some(shown.clone()));
    Ok(Saved { status: "saved", code: Some(shown) })
}

#[tauri::command(async)]
pub fn transfer_copy_code(window: WebviewWindow) -> Result<(), String> {
    settings(&window)?;
    let code = session(|s| s.code.clone()).ok_or("No code to copy")?;
    #[cfg(windows)]
    return crate::transfer_win::copy_concealed(owner(&window)?, &code).map_err(|_| "Unable to copy".into());
    #[cfg(not(windows))]
    {
        let _ = code;
        Err("Available on Windows".into())
    }
}

/// Opens a file; `opened`, `cancelled`, `tooLarge` or `unreadable`.
#[tauri::command(async)]
pub fn transfer_open(window: WebviewWindow) -> Result<&'static str, String> {
    use std::io::Read;
    settings(&window)?;
    let since = CLOSED.load(SeqCst);
    session(|s| *s = Session::default());
    let Some(path) = choose(&window, false)? else { return Ok("cancelled") };
    let mut bytes = Vec::new();
    // One byte past the limit is enough to know it is over it
    let read = std::fs::File::open(path).and_then(|f| f.take(transfer::MAX_FILE as u64 + 1).read_to_end(&mut bytes));
    if read.is_err() {
        return Ok("unreadable");
    }
    if bytes.len() > transfer::MAX_FILE {
        return Ok("tooLarge");
    }
    keep(since, |s| s.file = Some(bytes));
    Ok("opened")
}

#[tauri::command(async)]
pub fn transfer_preview(app: AppHandle, window: WebviewWindow, code: String) -> Result<Preview, String> {
    settings(&window)?;
    let since = CLOSED.load(SeqCst);
    let file = session(|s| s.file.clone()).ok_or("No file is open")?;
    let failed = |status| Ok(Preview { status, items: Vec::new() });
    let accounts = match transfer::open(&file, &code) {
        Ok(accounts) => accounts,
        Err(Failure::Damaged) => return failed("damaged"),
        Err(Failure::UnknownVersion) => return failed("version"),
        Err(Failure::TooLarge) => return failed("tooLarge"),
    };
    let items = store(&app)?.preview(&accounts).into_iter()
        .map(|i| ItemView { provider: i.provider, label: i.label, address: i.address, problem: i.problem })
        .collect();
    keep(since, |s| s.accounts = accounts);
    Ok(Preview { status: "ok", items })
}

/// Writes the chosen accounts; one answer each, in the order asked, none for one that arrived.
#[tauri::command(async)]
pub fn transfer_import(app: AppHandle, window: WebviewWindow, chosen: Vec<usize>) -> Result<Vec<Option<Problem>>, String> {
    settings(&window)?;
    let importing = IMPORTING.lock().unwrap_or_else(|e| e.into_inner());
    let accounts = session(|s| std::mem::take(&mut s.accounts));
    if accounts.is_empty() {
        return Err("Nothing to import".into());
    }
    let store = store(&app)?;
    let mut arrived = Vec::new();
    let results = chosen.iter().map(|&i| {
        let account = accounts.get(i).ok_or(Problem::Malformed)?;
        let id = store.write(account)?;
        arrived.push((account.provider.clone(), id));
        Ok(())
    }).map(|r: Result<(), Problem>| r.err()).collect();
    session(|s| *s = Session::default());
    drop(importing);
    show(&app, &arrived);
    Ok(results)
}

/// Makes what arrived appear: an id once switched off here is on again, and the providers are read.
fn show(app: &AppHandle, arrived: &[(String, String)]) {
    {
        let st = app.state::<AppState>();
        let mut cfg = st.cfg.lock().unwrap();
        let mut next = cfg.clone();
        next.claude_profiles.retain(|p| !arrived.iter().any(|(provider, id)| provider == "claude" && *id == p.id));
        next.codex_profiles.retain(|p| !arrived.iter().any(|(provider, id)| provider == "codex" && *id == p.id));
        if crate::config::save_checked(&next).is_ok() {
            *cfg = next;
        }
    }
    crate::usage::request_refresh();
    crate::codex::request_refresh();
    let _ = app.emit("claude_accounts_changed", ());
    let _ = app.emit("codex_accounts_changed", ());
}

/// The dialog was closed: nothing of it is kept.
#[tauri::command]
pub fn transfer_close() {
    CLOSED.fetch_add(1, SeqCst);
    *SESSION.lock().unwrap_or_else(|e| e.into_inner()) = None;
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_dialog_closed_during_the_work_keeps_nothing() {
        let since = CLOSED.load(SeqCst);
        keep(since, |s| s.code = Some("shown".into()));
        assert!(session(|s| s.code.is_some()));
        transfer_close();
        keep(since, |s| s.code = Some("late".into()));
        assert!(session(|s| s.code.is_none()));
    }
}
