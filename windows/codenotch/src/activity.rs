//! "Is it working?" for the non-Claude providers (Claude's local sessions go through the hooks +
//! transcript-watcher engine, not here).
//!
//! None of these has a state field like Claude Code's, so each is labelled with whatever it
//! can honestly provide (the same trade-off upstream made):
//!   - Cursor: the `composerHeaders` rows (JSON) in the editor's `state.vscdb` — `unfinishedRunAt`
//!     is set for the duration of a run and cleared when it ends; `hasBlockingPendingActions` /
//!     `hasPendingPlan` = waiting on you. This is **real state**. The database is in WAL mode, so
//!     it must be opened as a plain read-only connection (immutable ignores the WAL and shows the
//!     world as of the last checkpoint).
//!   - Codex: the desktop app keeps turn state in `thread_turns` inside
//!     `~/.codex/thread_history_1.sqlite` (status = inProgress with an empty completed_at = running)
//!     — real state. The CLI / VS Code extension fall back to classifying the last entry of the
//!     rollout, with a silence threshold that depends on the entry type.
//!   - Claude cloud sessions: no local transcript, so they are inferred from the desktop app's
//!     network throughput (marked ~).
//!   - Antigravity: transcript.jsonl is appended during a run (each step is written only once it
//!     completes, so status is always DONE and useless); written within the last 45 s = working
//!     (the model can think for a long time between steps, hence the wide window).
//!   - OpenCode: `time_updated` on a non-idle `session_v2` row in opencode.db, touched within the
//!     last 2 minutes = working; the card names the session, its model and its recorded cost.
//!
//! Polled every 2 s while something is working and every 10 s otherwise (a hook event returns it to
//! 2 s at once), broadcast only on change. Cost discipline: database
//! connections stay open, nothing is re-queried unless the file's mtime changed, the rollout tail
//! is re-read only when its mtime changed, PowerShell runs only when the set of claude.exe processes
//! changes and the network process is not known, and the thread runs at lowered priority.

use crate::AppState;
use serde::Serialize;
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tauri::{AppHandle, Emitter, Manager};

const INTERVAL: Duration = Duration::from_secs(2);
const IDLE_INTERVAL: Duration = Duration::from_secs(10);
/// How long after a hook event the probes stay quick, though they have seen nothing yet
const HOOK_FAST: Duration = Duration::from_secs(30);
const PRESENCE_EVERY: Duration = Duration::from_secs(60);

static HOOK_AT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
static THREAD: std::sync::OnceLock<std::thread::Thread> = std::sync::OnceLock::new();

/// A hook event: something is happening, so look now and keep looking often.
pub fn wake() {
    HOOK_AT.store(now_ms(), std::sync::atomic::Ordering::Relaxed);
    if let Some(thread) = THREAD.get() {
        thread.unpark();
    }
}

fn busy(found: bool, now: u64, hook_at: u64) -> bool {
    found || now.saturating_sub(hook_at) < HOOK_FAST.as_millis() as u64
}

/// How long to sleep. A known Claude network process is sampled at the quick pace: reading its byte
/// counters costs next to nothing, and a slower sample would be late seeing a reply stream.
fn pace(busy: bool, claude_known: bool) -> Duration {
    if busy || claude_known {
        INTERVAL
    } else {
        IDLE_INTERVAL
    }
}

/// Whether this tick reads every provider. The half second forgives a sleep that returns early.
fn full_read_due(busy: bool, since_full: Duration) -> bool {
    busy || since_full + Duration::from_millis(500) >= IDLE_INTERVAL
}
const ANTIGRAVITY_STALE_MS: u64 = 45_000;

#[derive(Clone, Serialize, Debug, PartialEq)]
pub struct Activity {
    /// Provider id other than claude: codex / cursor / gemini / opencode
    pub provider: String,
    /// Which account's ring it belongs to (`codex@work`), empty where a provider has one
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub account: String,
    /// busy | waiting
    pub state: String,
    pub name: String,
    pub detail: String,
    /// ms epoch
    pub since: u64,
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn mtime_ms(p: &std::path::Path) -> Option<u64> {
    std::fs::metadata(p)
        .ok()?
        .modified()
        .ok()?
        .duration_since(UNIX_EPOCH)
        .ok()
        .map(|d| d.as_millis() as u64)
}


/// Persistent connection + change gating: the query runs again only when the database file (or its
/// -wal) changed mtime; otherwise the last result is reused. Cursor's state.vscdb is over 2 GB, and
/// reopening it every 2 s for a table scan slowed the whole machine (typing lagged).
struct DbCache {
    path: std::path::PathBuf,
    conn: Option<rusqlite::Connection>,
    sig: (u64, u64),
    last: Vec<Activity>,
    checked_once: bool,
}

impl DbCache {
    fn new(path: std::path::PathBuf) -> Self {
        Self { path, conn: None, sig: (0, 0), last: Vec::new(), checked_once: false }
    }
    fn signature(&self) -> (u64, u64) {
        let wal = {
            let mut o = self.path.as_os_str().to_owned();
            o.push("-wal");
            std::path::PathBuf::from(o)
        };
        (mtime_ms(&self.path).unwrap_or(0), mtime_ms(&wal).unwrap_or(0))
    }
    /// Calls f only when something changed (or on the first run); f returning None means the query failed → drop the connection and reopen next time
    fn refresh<F: FnOnce(&rusqlite::Connection) -> Option<Vec<Activity>>>(&mut self, f: F) -> Vec<Activity> {
        let sig = self.signature();
        if self.checked_once && sig == self.sig {
            return self.last.clone();
        }
        self.sig = sig;
        self.checked_once = true;
        if self.conn.is_none() {
            self.conn = open_ro(&self.path);
        }
        let Some(conn) = self.conn.as_ref() else {
            self.last.clear();
            return Vec::new();
        };
        match f(conn) {
            Some(v) => self.last = v,
            None => {
                self.conn = None;
                self.last.clear();
            }
        }
        self.last.clone()
    }
}

/// Everything the probe thread keeps between ticks
struct Ctx {
    cursor: DbCache,
    codex: Vec<CodexWatch>,
    codex_listed_at: u64,
    opencode: DbCache,
}

impl Ctx {
    fn new() -> Self {
        Self {
            cursor: DbCache::new(crate::cursor::store_url().unwrap_or_default()),
            codex: Vec::new(),
            codex_listed_at: 0,
            opencode: DbCache::new(crate::opencode::db_path().unwrap_or_default()),
        }
    }
}

/// One Codex account's state, read from its own folder.
struct CodexWatch {
    cell: String,
    dir: std::path::PathBuf,
    turns: DbCache,
    names: Option<rusqlite::Connection>,
    rollout_path: Option<std::path::PathBuf>,
    rollout_checked_at: u64,
    rollout_sig: u64,
    rollout_last: Vec<Activity>,
}

impl CodexWatch {
    fn new(cell: String, dir: std::path::PathBuf) -> Self {
        Self { turns: DbCache::new(dir.join("thread_history_1.sqlite")), cell, dir, names: None,
            rollout_path: None, rollout_checked_at: 0, rollout_sig: 0, rollout_last: Vec::new() }
    }
}

// ---------------- Cursor ----------------

fn open_ro(path: &std::path::Path) -> Option<rusqlite::Connection> {
    use rusqlite::OpenFlags;
    if !path.is_file() {
        return None;
    }
    rusqlite::Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX).ok()
}

fn cursor_activity(ctx: &mut Ctx) -> Vec<Activity> {
    ctx.cursor.refresh(|conn| {
        let mut stmt = conn.prepare("SELECT value FROM composerHeaders WHERE isArchived = 0 ORDER BY recency DESC LIMIT 40").ok()?;
        let rows = stmt.query_map([], |r| r.get::<_, String>(0)).ok()?;
        let mut out = Vec::new();
        for json in rows.flatten() {
            let Ok(v) = serde_json::from_str::<serde_json::Value>(&json) else { continue };
            if v.get("composerId").and_then(|x| x.as_str()).is_none() {
                continue;
            }
            let blocked = v.get("hasBlockingPendingActions").and_then(|x| x.as_bool()) == Some(true)
                || v.get("hasPendingPlan").and_then(|x| x.as_bool()) == Some(true);
            let running = v.get("unfinishedRunAt").and_then(|x| x.as_f64());
            let state = if blocked {
                "waiting"
            } else if running.is_some() {
                "busy"
            } else {
                continue; // forty idle past conversations are not forty things happening now
            };
            let since = running
                .or_else(|| v.get("lastUpdatedAt").and_then(|x| x.as_f64()))
                .or_else(|| v.get("createdAt").and_then(|x| x.as_f64()))
                .map(|ms| ms as u64)
                .unwrap_or_else(now_ms);
            out.push(Activity {
                provider: "cursor".into(), account: String::new(),
                state: state.into(),
                name: v.get("name").and_then(|x| x.as_str()).unwrap_or("Untitled chat").to_string(),
                detail: if blocked {
                    "needs your input".into()
                } else {
                    v.get("subtitle").and_then(|x| x.as_str()).unwrap_or("Working").to_string()
                },
                since,
            });
        }
        out.sort_by_key(|a| std::cmp::Reverse(a.since));
        Some(out)
    })
}

// ---------------- Codex ----------------

/// The last meaningful entry at the tail of a rollout says which step Codex is on.
/// Lines look like {"timestamp","type":"response_item"|"turn_context"|"event_msg"|…,"payload":{…}};
/// task_started/task_complete events are not always written, so the decision rests on the entry
/// type plus how long the file has been silent:
///   function call (a tool is running, or waiting for your approval) → busy, for up to 10 minutes;
///   tool output / user message / turn context / reasoning → the model is deciding the next step,
///   busy while silent for < 120 s (long thinking has to be tolerated);
///   assistant message → could be the final answer or narration along the way, busy while silent for < 4 s;
///   turn_aborted → idle. Bookkeeping lines such as token_count are skipped.
#[derive(Clone, Copy, PartialEq, Debug)]
enum CodexStep {
    Tool,
    Thinking,
    AsstMsg,
    Aborted,
}

fn codex_last_step(text: &str) -> Option<(CodexStep, u64)> {
    for line in text.lines().rev().filter(|l| !l.trim().is_empty()) {
        let Ok(v) = serde_json::from_str::<serde_json::Value>(line) else { continue };
        let ts = v
            .get("timestamp")
            .and_then(|x| x.as_str())
            .and_then(|s| chrono::DateTime::parse_from_rfc3339(s).ok())
            .map(|d| d.timestamp_millis().max(0) as u64)
            .unwrap_or(0);
        let kind = v.get("type").and_then(|x| x.as_str()).unwrap_or("");
        let p = v.get("payload").cloned().unwrap_or(serde_json::Value::Null);
        let pt = p.get("type").and_then(|x| x.as_str()).unwrap_or("");
        let step = match kind {
            "turn_context" => Some(CodexStep::Thinking),
            "response_item" => match pt {
                "function_call" | "local_shell_call" | "custom_tool_call" | "web_search_call" => Some(CodexStep::Tool),
                "function_call_output" | "custom_tool_call_output" | "reasoning" => Some(CodexStep::Thinking),
                "message" => match p.get("role").and_then(|x| x.as_str()).unwrap_or("") {
                    "assistant" => Some(CodexStep::AsstMsg),
                    "user" => Some(CodexStep::Thinking),
                    _ => None, // system/developer messages say nothing about state
                },
                _ => None,
            },
            "event_msg" => match pt {
                "turn_aborted" | "task_complete" => Some(CodexStep::Aborted), // newer builds do write task_complete: an explicit end
                "task_started" | "item_started" | "exec_command_begin" => Some(CodexStep::Thinking),
                "user_message" => Some(CodexStep::Thinking),
                "agent_message" => Some(CodexStep::AsstMsg),
                "agent_reasoning" | "agent_reasoning_raw_content" => Some(CodexStep::Thinking),
                _ => None, // token_count and other bookkeeping lines
            },
            _ => None,
        };
        if let Some(st) = step {
            return Some((st, ts));
        }
    }
    None
}

/// The desktop app's real state: table `thread_turns` in `~/.codex/thread_history_1.sqlite`
/// (status = inProgress / completed…, started_at in seconds, empty completed_at = still running).
/// The app maintains this turn table itself, which is far more reliable than a file mtime. Guard
/// against "inProgress forever after a crash": no new item for the thread in the last 10 minutes
/// (`thread_items.created_at_ms`) while the turn started more than 2 minutes ago → treated as stale.
fn codex_turns_in_progress(ctx: &mut CodexWatch) -> Vec<Activity> {
    let now = now_ms();
    if ctx.names.is_none() {
        ctx.names = open_ro(&ctx.dir.join("state_5.sqlite"));
    }
    let names = ctx.names.as_ref();
    ctx.turns.refresh(|conn| {
        let mut stmt = conn
            .prepare("SELECT thread_id, started_at FROM thread_turns WHERE status = 'inProgress' ORDER BY started_at DESC LIMIT 8")
            .ok()?;
        let rows = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, rusqlite::types::Value>(1)?))).ok()?;
        let mut out = Vec::new();
        for (thread_id, started) in rows.flatten() {
            let started_ms = match started {
                rusqlite::types::Value::Integer(i) => (i as u64) * if i > 10_000_000_000 { 1 } else { 1000 },
                rusqlite::types::Value::Real(f) => (f * if f > 10_000_000_000.0 { 1.0 } else { 1000.0 }) as u64,
                _ => 0,
            };
            // The thread's latest item: freshness, and whether it is waiting for approval
            let (last_ms, last_type): (Option<i64>, Option<String>) = conn
                .query_row(
                    "SELECT created_at_ms, item_type FROM thread_items WHERE thread_id = ?1 ORDER BY created_at_ms DESC LIMIT 1",
                    [&thread_id],
                    |r| Ok((r.get::<_, Option<i64>>(0)?, r.get::<_, Option<String>>(1)?)),
                )
                .unwrap_or((None, None));
            let last = last_ms.map(|v| v as u64).unwrap_or(started_ms);
            let fresh = now.saturating_sub(last) <= 10 * 60_000 || now.saturating_sub(started_ms) <= 2 * 60_000;
            if !fresh {
                continue;
            }
            let mut name = String::new();
            if let Some(c) = names {
                if let Ok((title, first, nick)) = c.query_row(
                    "SELECT COALESCE(title,''), COALESCE(first_user_message,''), COALESCE(agent_nickname,'') FROM threads WHERE id = ?1",
                    [&thread_id],
                    |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?, r.get::<_, String>(2)?)),
                ) {
                    name = if !title.trim().is_empty() {
                        title
                    } else if !first.trim().is_empty() {
                        first.chars().take(40).collect()
                    } else if !nick.trim().is_empty() {
                        format!("Agent {nick}")
                    } else {
                        String::new()
                    };
                }
            }
            if name.is_empty() {
                name = "Codex".into();
            }
            let lt = last_type.unwrap_or_default().to_lowercase();
            let waiting = lt.contains("approval") || lt.contains("permission") || lt.contains("request_user");
            out.push(Activity {
                provider: "codex".into(), account: String::new(),
                state: if waiting { "waiting" } else { "busy" }.into(),
                name,
                detail: if waiting { "needs your input".into() } else { "Working".into() },
                since: started_ms,
            });
        }
        Some(out)
    })
}

fn codex_activity(ctx: &mut Ctx) -> Vec<Activity> {
    let now = now_ms();
    if now.saturating_sub(ctx.codex_listed_at) > 30_000 {
        ctx.codex_listed_at = now;
        let accounts = crate::codex_accounts::active(&crate::config::load());
        ctx.codex.retain(|w| accounts.iter().any(|a| a.dir == w.dir));
        for a in accounts {
            if !ctx.codex.iter().any(|w| w.dir == a.dir) {
                ctx.codex.push(CodexWatch::new(a.cell(), a.dir));
            }
        }
    }
    ctx.codex.iter_mut().flat_map(|watch| {
        let cell = watch.cell.clone();
        account_activity(watch).into_iter().map(move |a| Activity { account: cell.clone(), ..a })
    }).collect()
}

fn account_activity(ctx: &mut CodexWatch) -> Vec<Activity> {
    // 1. The desktop app's real state
    let turns = codex_turns_in_progress(ctx);
    if !turns.is_empty() {
        return turns;
    }
    // 2. CLI / extension: locate the rollout every 30 s; skip the 256 KB tail read when its mtime has not changed
    let now = now_ms();
    if now.saturating_sub(ctx.rollout_checked_at) > 30_000 || ctx.rollout_path.is_none() {
        ctx.rollout_checked_at = now;
        ctx.rollout_path = crate::codex::newest_rollout_in(&ctx.dir);
    }
    let Some(p) = ctx.rollout_path.clone() else { return vec![] };
    let mtime = mtime_ms(&p).unwrap_or(0);
    if mtime == ctx.rollout_sig {
        // Content unchanged: only re-evaluate whether the silence has timed out
        return ctx
            .rollout_last
            .iter()
            .filter(|a| now.saturating_sub(a.since) <= 10 * 60_000)
            .cloned()
            .collect();
    }
    ctx.rollout_sig = mtime;
    ctx.rollout_last.clear();
    if let Some(text) = crate::codex::tail_text(&p) {
        if let Some((step, ts)) = codex_last_step(&text) {
            let at = ts.max(mtime);
            let quiet = now.saturating_sub(at);
            let busy = match step {
                CodexStep::Tool => quiet <= 10 * 60_000,
                CodexStep::Thinking => quiet <= 120_000,
                CodexStep::AsstMsg => quiet <= 4_000,
                CodexStep::Aborted => false,
            };
            if busy {
                ctx.rollout_last = vec![Activity { provider: "codex".into(), account: String::new(), state: "busy".into(), name: "Codex".into(), detail: "Working".into(), since: at }];
            }
        }
    }
    ctx.rollout_last.clone()
}

// ---------------- Claude desktop (cloud sessions): network-activity heuristic ----------------

/// Cloud sessions leave no local transcript, so the four-state engine cannot see them. Next best
/// thing: while output is streaming, the Claude desktop app keeps receiving data from the network
/// (Winsock goes through AFD IOCTLs, which land in the Other counter of the process I/O counters).
/// Sampled every 2 s; a rate above the threshold means "streaming". Explicitly marked as inferred
/// (~); the first 60 samples go to run.log so the threshold can be calibrated.
struct IoSample {
    at: u64,
    other: u64,
    read: u64,
}
static CLAUDE_IO: std::sync::Mutex<Option<IoSample>> = std::sync::Mutex::new(None);
static CLAUDE_LAST_ACTIVE: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
const CLAUDE_RATE_BPS: f64 = 2_500.0; // socket traffic of the network service process only; the idle heartbeat is far below this, streaming far above
const CLAUDE_HOLD_MS: u64 = 10_000; // tool calls often leave 2–4 s gaps with zero traffic; holding for 10 s avoids flicker
static CLAUDE_HITS: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);

/// Pid of the Claude desktop app's (Electron) network service child: its command line contains
/// `network.mojom.NetworkService`. All socket traffic goes through it, so the IOCTL noise of the
/// GPU/renderer processes (driver calls count as Other too) stays out. Found once and cached;
/// looked up again when the process disappears or every 5 minutes. The command line comes from
/// PowerShell, so that cost is paid only on a lookup.
/// Asking for the command lines again is worth it only when there are claude.exe processes and they
/// are not the ones already asked about. Both lists are sorted.
#[cfg_attr(not(windows), allow(dead_code))]
fn needs_query(asked: &[u32], running: &[u32]) -> bool {
    !running.is_empty() && asked != running
}

/// Also asked again a minute after a miss: the process may have been too young to tell apart.
#[cfg_attr(not(windows), allow(dead_code))]
fn may_ask(asked: &[u32], running: &[u32], since_asked_ms: u64) -> bool {
    needs_query(asked, running) || (!running.is_empty() && since_asked_ms >= 60_000)
}

/// Two samples closer than this say more about the scheduler than about the network.
fn sample_due(previous_at: u64, now: u64) -> bool {
    now < previous_at || now - previous_at >= 900
}

#[cfg_attr(not(windows), allow(dead_code))]
struct NetProcess {
    asked_at: u64,
    /// 0 while unknown
    pid: u32,
    asked: Vec<u32>,
    looked_at: u64,
}

static CLAUDE_NET: std::sync::Mutex<NetProcess> = std::sync::Mutex::new(NetProcess { pid: 0, asked: Vec::new(), asked_at: 0, looked_at: 0 });

fn claude_net_known() -> bool {
    CLAUDE_NET.lock().unwrap().pid != 0
}

#[cfg(windows)]
fn is_claude_exe(pid: u32) -> bool {
    use windows::core::PWSTR;
    use windows::Win32::Foundation::CloseHandle;
    use windows::Win32::System::Threading::{OpenProcess, QueryFullProcessImageNameW, PROCESS_NAME_FORMAT, PROCESS_QUERY_LIMITED_INFORMATION};
    let mut path = [0u16; 1024];
    let mut size = path.len() as u32;
    unsafe {
        let Ok(process) = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid) else { return false };
        let read = QueryFullProcessImageNameW(process, PROCESS_NAME_FORMAT(0), PWSTR(path.as_mut_ptr()), &mut size).is_ok();
        let _ = CloseHandle(process);
        read && String::from_utf16_lossy(&path[..size as usize]).to_ascii_lowercase().ends_with("\\claude.exe")
    }
}

#[cfg(windows)]
fn claude_net_pid() -> Option<u32> {
    let now = now_ms();
    let mut net = CLAUDE_NET.lock().unwrap();
    if net.pid != 0 && is_claude_exe(net.pid) {
        return Some(net.pid);
    }
    net.pid = 0;
    // A snapshot of every process, so no oftener than the idle pace
    if now.saturating_sub(net.looked_at) + 500 < IDLE_INTERVAL.as_millis() as u64 {
        return None;
    }
    net.looked_at = now;
    let mut running: Vec<u32> = crate::focus::proc_maps().name.into_iter().filter(|(_, n)| n == "claude.exe").map(|(pid, _)| pid).collect();
    running.sort_unstable();
    if !may_ask(&net.asked, &running, now.saturating_sub(net.asked_at)) {
        return None;
    }
    net.asked = running;
    net.asked_at = now;
    let mut cmd = std::process::Command::new("powershell");
    cmd.args([
        "-NoProfile",
        "-NonInteractive",
        "-Command",
        "Get-CimInstance Win32_Process -Filter \"Name='claude.exe'\" | Where-Object { $_.CommandLine -like '*network.mojom.NetworkService*' } | Select-Object -First 1 -ExpandProperty ProcessId",
    ]);
    cmd.stdin(std::process::Stdio::null()).stderr(std::process::Stdio::null());
    use std::os::windows::process::CommandExt;
    cmd.creation_flags(0x0800_0000);
    let pid: u32 = cmd.output().ok().and_then(|o| String::from_utf8_lossy(&o.stdout).trim().parse().ok())?;
    net.pid = pid;
    crate::applog(&format!("claude net pid = {pid}"));
    Some(pid)
}

#[cfg(windows)]
fn claude_io_bytes() -> Option<(u64, u64)> {
    use windows::Win32::Foundation::CloseHandle;
    use windows::Win32::System::Threading::{GetProcessIoCounters, OpenProcess, IO_COUNTERS, PROCESS_QUERY_LIMITED_INFORMATION};
    let pid = claude_net_pid()?;
    unsafe {
        let h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid).ok()?;
        let mut io = IO_COUNTERS::default();
        let read = GetProcessIoCounters(h, &mut io).is_ok();
        let _ = CloseHandle(h);
        read.then_some((io.OtherTransferCount, io.ReadTransferCount))
    }
}
#[cfg(not(windows))]
fn claude_io_bytes() -> Option<(u64, u64)> {
    None
}

fn claude_activity() -> Vec<Activity> {
    let now = now_ms();
    let Some((other, read)) = claude_io_bytes() else { return vec![] };
    let mut guard = CLAUDE_IO.lock().unwrap();
    if guard.as_ref().is_some_and(|prev| !sample_due(prev.at, now)) {
        return claude_busy(now);
    }
    let (rate_other, rate_read) = match guard.as_ref() {
        Some(prev) if now > prev.at && other >= prev.other && read >= prev.read => {
            let dt = (now - prev.at) as f64 / 1000.0;
            ((other - prev.other) as f64 / dt, (read - prev.read) as f64 / dt)
        }
        _ => (0.0, 0.0),
    };
    *guard = Some(IoSample { at: now, other, read });
    drop(guard);
    static SAMPLES: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);
    if SAMPLES.fetch_add(1, std::sync::atomic::Ordering::Relaxed) < 240 {
        crate::applog(&format!("claude io: net {:.0} B/s, disk {:.0} B/s", rate_other, rate_read));
    }
    // Two consecutive samples (≈4 s) above the threshold; a single spike (heartbeat, sync) does not count
    if rate_other >= CLAUDE_RATE_BPS {
        if CLAUDE_HITS.fetch_add(1, std::sync::atomic::Ordering::Relaxed) >= 1 {
            CLAUDE_LAST_ACTIVE.store(now, std::sync::atomic::Ordering::Relaxed);
        }
    } else {
        CLAUDE_HITS.store(0, std::sync::atomic::Ordering::Relaxed);
    }
    claude_busy(now)
}

/// Working if the threshold was passed within the hold.
fn claude_busy(now: u64) -> Vec<Activity> {
    let last = CLAUDE_LAST_ACTIVE.load(std::sync::atomic::Ordering::Relaxed);
    if last > 0 && now.saturating_sub(last) <= CLAUDE_HOLD_MS {
        vec![Activity { provider: "claude".into(), account: String::new(), state: "busy".into(), name: "Claude".into(), detail: "Streaming (network)".into(), since: last }]
    } else {
        vec![]
    }
}

// ---------------- Antigravity ----------------

fn antigravity_activity() -> Vec<Activity> {
    let mut newest: Option<(String, u64)> = None;
    let brains = crate::antigravity::state_roots().into_iter().filter_map(|r| std::fs::read_dir(r.join("brain")).ok());
    for e in brains.flat_map(|rd| rd.flatten()) {
        let t = e.path().join(".system_generated").join("logs").join("transcript.jsonl");
        let Some(m) = mtime_ms(&t) else { continue };
        if newest.as_ref().map(|(_, n)| m > *n).unwrap_or(true) {
            newest = Some((e.file_name().to_string_lossy().to_string(), m));
        }
    }
    let Some((_, at)) = newest else { return vec![] };
    if now_ms().saturating_sub(at) > ANTIGRAVITY_STALE_MS {
        return vec![];
    }
    vec![Activity { provider: "gemini".into(), account: String::new(), state: "busy".into(), name: "Antigravity".into(), detail: "Working".into(), since: at }]
}

// ---------------- OpenCode ----------------

/// A session row touched this recently is a run in progress: OpenCode streams assistant parts,
/// so an active turn keeps `time_updated` moving. Wider than Antigravity's 45 s because an
/// external model can think for minutes between writes.
const OPENCODE_ACTIVE_WINDOW_MS: u64 = 120_000;

/// session_v2 rows the CLI/Desktop wrote recently and has not marked idle: real per-session
/// model usage, taken from the local database, never invented. A "waiting" state is not derived:
/// OpenCode's pending-permission shape is not documented, and guessing a table layout would
/// report sessions that are not waiting.
fn opencode_activity(ctx: &mut Ctx) -> Vec<Activity> {
    if !ctx.opencode.path.is_file() {
        // OpenCode may have been installed after the probe thread started: re-locate the database.
        if let Some(p) = crate::opencode::db_path() {
            ctx.opencode = DbCache::new(p);
        } else {
            return Vec::new();
        }
    }
    // "Working" is a two-minute window, not something the file says: a session that stops without
    // marking itself idle (a crash, a killed terminal) writes nothing more, so the mtime gate would
    // keep serving it as working forever. Once the last update ages out, ask again.
    let now = now_ms();
    if ctx.opencode.last.iter().any(|a| now.saturating_sub(a.since) >= OPENCODE_ACTIVE_WINDOW_MS) {
        ctx.opencode.checked_once = false;
    }
    ctx.opencode.refresh(|conn| {
        let mut stmt = conn
            .prepare(
                "SELECT title, model, cost, time_updated FROM session_v2
                 WHERE time_idle IS NULL AND time_archived IS NULL AND time_updated >= ?1
                 ORDER BY time_updated DESC LIMIT 6",
            )
            .ok()?;
        let floor = now_ms().saturating_sub(OPENCODE_ACTIVE_WINDOW_MS) as i64;
        let rows = stmt
            .query_map([floor], |r| {
                Ok((
                    r.get::<_, Option<String>>(0)?,
                    r.get::<_, Option<String>>(1)?,
                    r.get::<_, Option<f64>>(2)?,
                    r.get::<_, Option<i64>>(3)?,
                ))
            })
            .ok()?;
        let mut out = Vec::new();
        for (title, model, cost, updated) in rows.flatten() {
            let Some(at) = updated.filter(|t| *t >= 0).map(|t| t as u64) else { continue };
            let detail = match (model.as_deref(), cost) {
                (Some(m), Some(c)) => format!("{m} · ${c:.2}"),
                (Some(m), None) => m.to_string(),
                (None, Some(c)) => format!("${c:.2}"),
                (None, None) => "Working".into(),
            };
            out.push(Activity {
                provider: "opencode".into(), account: String::new(),
                state: "busy".into(),
                name: title.unwrap_or_else(|| "Untitled session".into()),
                detail,
                since: at,
            });
        }
        Some(out)
    })
}

// ---------------- Putting it together ----------------

#[derive(Clone, Copy, Default)]
pub struct Presence {
    claude: bool,
    cursor: bool,
    codex: bool,
    gemini: bool,
    opencode: bool,
}

fn presence() -> Presence {
    Presence {
        claude: true,
        cursor: crate::cursor::present(),
        codex: crate::codex::present(),
        gemini: crate::antigravity::present(),
        opencode: crate::opencode::present(),
    }
}

/// A provider switched off has no ring to animate, so it is not probed.
fn shown(slots: &[String], id: &str) -> bool {
    slots.is_empty() || slots.iter().any(|s| s == id)
}

fn read_all(p: Presence, ctx: &mut Ctx) -> Vec<Activity> {
    let mut all = Vec::new();
    if p.claude {
        all.extend(claude_activity());
    }
    if p.cursor {
        all.extend(cursor_activity(ctx));
    }
    if p.codex {
        all.extend(codex_activity(ctx));
    }
    if p.gemini {
        all.extend(antigravity_activity());
    }
    if p.opencode {
        all.extend(opencode_activity(ctx));
    }
    all
}

/// For doctor: the raw material behind the Codex working-state decision
pub fn probe() -> String {
    let now = now_ms();
    let Some(p) = crate::codex::newest_rollout() else { return "Codex activity: no rollout found".into() };
    let age = now.saturating_sub(mtime_ms(&p).unwrap_or(0)) / 1000;
    let step = crate::codex::tail_text(&p).and_then(|t| codex_last_step(&t));
    let tail: Vec<String> = crate::codex::tail_text(&p)
        .map(|t| {
            t.lines()
                .rev()
                .filter(|l| !l.trim().is_empty())
                .take(6)
                .map(|l| {
                    serde_json::from_str::<serde_json::Value>(l)
                        .map(|v| {
                            format!(
                                "{}/{}/{}",
                                v.get("type").and_then(|x| x.as_str()).unwrap_or("?"),
                                v.pointer("/payload/type").and_then(|x| x.as_str()).unwrap_or("-"),
                                v.pointer("/payload/role").and_then(|x| x.as_str()).unwrap_or("-")
                            )
                        })
                        .unwrap_or_else(|_| "(not a JSON line)".into())
                })
                .collect()
        })
        .unwrap_or_default();
    format!(
        "Codex activity: rollout={} modified {age}s ago | last step={:?} | last 6 lines (type/payload.type/role)=[{}]",
        p.display(),
        step.map(|(s, ts)| format!("{s:?} @{}s ago", now.saturating_sub(ts) / 1000)),
        tail.join(", ")
    )
}

#[cfg(windows)]
pub fn lower_thread_priority() {
    use windows::Win32::System::Threading::{GetCurrentThread, SetThreadPriority, THREAD_PRIORITY_BELOW_NORMAL};
    unsafe {
        let _ = SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_BELOW_NORMAL);
    }
}
#[cfg(not(windows))]
pub fn lower_thread_priority() {}

pub fn start(app: AppHandle) {
    std::thread::spawn(move || {
        lower_thread_priority(); // the probe always yields to foreground input
        let _ = THREAD.set(std::thread::current());
        let mut ctx = Ctx::new();
        let mut last: Vec<Activity> = Vec::new();
        let mut present = presence();
        let mut present_at = std::time::Instant::now();
        let mut full_at: Option<std::time::Instant> = None;
        loop {
            let slots: Vec<String> = {
                let st = app.state::<AppState>();
                let cfg = st.cfg.lock().unwrap();
                cfg.notch_slots.iter().map(|s| s.provider.clone()).collect()
            };
            // Presence checks (finding the exe, reading credentials) once a minute are plenty
            if present_at.elapsed() >= PRESENCE_EVERY {
                present = presence();
                present_at = std::time::Instant::now();
            }
            let on = Presence {
                claude: present.claude && shown(&slots, "claude"),
                cursor: present.cursor && shown(&slots, "cursor"),
                codex: present.codex && shown(&slots, "codex"),
                gemini: present.gemini && shown(&slots, "gemini"),
                opencode: present.opencode && shown(&slots, "opencode"),
            };
            let quick = busy(!last.is_empty(), now_ms(), HOOK_AT.load(std::sync::atomic::Ordering::Relaxed));
            // Between full reads only Claude's byte counters are looked at; nothing else was working
            let found = if full_at.is_none_or(|at| full_read_due(quick, at.elapsed())) {
                full_at = Some(std::time::Instant::now());
                read_all(on, &mut ctx)
            } else if on.claude {
                claude_activity()
            } else {
                Vec::new()
            };
            if found != last {
                // Log the first 20 state changes (with the Codex raw material) so thresholds can be calibrated
                static LOGGED: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);
                if LOGGED.fetch_add(1, std::sync::atomic::Ordering::Relaxed) < 20 {
                    crate::applog(&format!("activity: {:?} | {}", found.iter().map(|a| format!("{}:{}", a.provider, a.state)).collect::<Vec<_>>(), probe()));
                }
                last = found.clone();
                {
                    let st = app.state::<AppState>();
                    *st.activity.lock().unwrap() = found.clone();
                }
                let _ = app.emit("activity", &found);
            }
            let quick = busy(!last.is_empty(), now_ms(), HOOK_AT.load(std::sync::atomic::Ordering::Relaxed));
            std::thread::park_timeout(pace(quick, on.claude && claude_net_known()));
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_probes_slow_down_only_when_nothing_is_happening() {
        let now = 1_000_000;
        assert!(busy(true, now, 0));
        assert!(busy(false, now, now - 29_000), "a hook event just now");
        assert!(!busy(false, now, now - 31_000));
        assert_eq!(pace(false, false), IDLE_INTERVAL);
        assert_eq!(pace(true, false), INTERVAL);
        assert_eq!(pace(false, true), INTERVAL, "the byte counters are cheap and must not be late");
        assert!(full_read_due(true, Duration::ZERO));
        assert!(!full_read_due(false, Duration::from_secs(2)));
        assert!(full_read_due(false, Duration::from_millis(9_600)));
    }

    #[test]
    fn the_quick_pace_ends_at_the_stated_edges() {
        let now = 1_000_000;
        assert!(!busy(false, now, now - 30_000));
        assert!(busy(false, now, now - 29_999));
        assert!(busy(false, now, now + 5_000), "a clock set back does not underflow");
        assert!(full_read_due(false, Duration::from_millis(9_500)));
        assert!(!full_read_due(false, Duration::from_millis(9_499)));
    }

    #[test]
    fn command_lines_are_asked_for_only_when_the_claude_processes_change() {
        assert!(!needs_query(&[], &[]));
        assert!(needs_query(&[], &[4, 8]));
        assert!(!needs_query(&[4, 8], &[4, 8]));
        assert!(needs_query(&[4, 8], &[4, 9]));
    }

    #[test]
    fn a_missed_network_process_is_asked_for_again_after_a_minute() {
        assert!(!may_ask(&[4], &[4], 59_999));
        assert!(may_ask(&[4], &[4], 60_000));
        assert!(may_ask(&[4], &[5], 0));
        assert!(!may_ask(&[], &[], 600_000));
        assert!(!sample_due(1_000, 1_500));
        assert!(sample_due(1_000, 2_000));
        assert!(sample_due(5_000, 1_000), "a clock set back");
    }

    #[test]
    fn a_provider_switched_off_is_not_probed() {
        assert!(shown(&[], "codex"));
        assert!(shown(&["codex".into()], "codex"));
        assert!(!shown(&["claude".into()], "codex"));
    }

    fn temp_db(tag: &str, setup: &str) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!("cn-opencode-{}-{tag}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let p = dir.join("opencode.db");
        let _ = std::fs::remove_file(&p);
        let conn = rusqlite::Connection::open(&p).unwrap();
        conn.execute_batch(setup).unwrap();
        drop(conn);
        p
    }

    fn session_table() -> String {
        "CREATE TABLE session_v2(id TEXT, title TEXT, model TEXT, cost REAL, time_updated INTEGER, time_idle INTEGER, time_archived INTEGER);".into()
    }

    #[test]
    fn opencode_working_means_a_fresh_non_idle_session() {
        let now = now_ms() as i64;
        let p = temp_db(
            "fresh",
            &format!(
                "{}
                 INSERT INTO session_v2 VALUES ('a','Fix bug','openrouter/deepseek',0.42,{now},NULL,NULL);
                 INSERT INTO session_v2 VALUES ('b','Idle one','x',0.10,{now},1700000000000,NULL);
                 INSERT INTO session_v2 VALUES ('c','Archived one','x',0.10,{now},NULL,1700000000000);
                 INSERT INTO session_v2 VALUES ('d','Old one','x',0.00,{},NULL,NULL);",
                session_table(),
                now - 600_000
            ),
        );
        let mut ctx = Ctx::new();
        ctx.opencode = DbCache::new(p);
        let acts = opencode_activity(&mut ctx);
        assert_eq!(acts.len(), 1, "only the fresh, non-idle, non-archived row counts");
        let a = &acts[0];
        assert_eq!(a.provider, "opencode");
        assert_eq!(a.state, "busy");
        assert_eq!(a.name, "Fix bug");
        assert!(a.detail.contains("openrouter/deepseek") && a.detail.contains("$0.42"), "{}", a.detail);
    }

    #[test]
    fn an_opencode_session_that_stops_writing_ages_out_without_a_file_change() {
        let now = now_ms() as i64;
        let p = temp_db(
            "ages",
            &format!(
                "{}
                 INSERT INTO session_v2 VALUES ('a','Crashed','x',0.0,{},NULL,NULL);",
                session_table(),
                now - 60_000
            ),
        );
        let mut ctx = Ctx::new();
        ctx.opencode = DbCache::new(p.clone());
        assert_eq!(opencode_activity(&mut ctx).len(), 1, "a minute old: still working");
        // The same file, untouched, read after the row has aged past the window.
        for a in ctx.opencode.last.iter_mut() {
            a.since = a.since.saturating_sub(OPENCODE_ACTIVE_WINDOW_MS);
        }
        let conn = rusqlite::Connection::open(&p).unwrap();
        conn.execute("UPDATE session_v2 SET time_updated = ?1", [now - 600_000]).unwrap();
        drop(conn);
        ctx.opencode.sig = ctx.opencode.signature();
        assert!(opencode_activity(&mut ctx).is_empty(), "no write since, so no longer working");
    }

    #[test]
    fn opencode_without_the_table_is_silence_not_an_error() {
        let p = temp_db("notable", "CREATE TABLE kv(x INTEGER);");
        let mut ctx = Ctx::new();
        ctx.opencode = DbCache::new(p);
        assert!(opencode_activity(&mut ctx).is_empty());
    }
}
