//! Several accounts of one provider behind one ring, as the Mac's `AccountGrouping` has it: which
//! account to use next, how many can be used, and when a spent one opens again. Pure; the pages only
//! draw what they are handed.

use crate::usage::{ClaudeAccountUsage, LimitWindow};
use crate::AppState;
use serde::Serialize;
use std::collections::HashMap;
use tauri::{AppHandle, Manager};

const STALE_AFTER_MS: u64 = 15 * 60 * 1000;

/// One account as its provider last reported it.
#[derive(Clone, Debug, Default, Serialize)]
pub struct Member {
    /// The cell id it has on its own ring: `codex`, `codex@work`.
    pub id: String,
    /// The provider's own name for it (`Codex (work)`), used when the address cannot tell it apart.
    pub name: String,
    /// Shown instead of the name where known. Held in memory only for Codex.
    pub address: Option<String>,
    /// A hash of who is signed in: two folders with the same one are one account.
    #[serde(skip)]
    pub identity: Option<String>,
    pub status: String,
    pub note: String,
    pub fetched_at: u64,
    pub backoff_until: u64,
    pub windows: Vec<LimitWindow>,
}

#[derive(Clone, Debug, Serialize)]
pub struct Row {
    pub window: LimitWindow,
    /// Its reset has passed: the figure describes a window that no longer exists.
    pub lapsed: bool,
}

#[derive(Clone, Debug, Serialize)]
pub struct Ranked {
    #[serde(flatten)]
    pub member: Member,
    /// What the card calls it.
    pub label: String,
    /// The label of the better-ranked folder signed in to the same account.
    pub same_as: Option<String>,
    /// When a spent account opens again; such a one takes a single line on the card.
    pub spent_until: Option<u64>,
    pub signed_out: bool,
    pub usable: bool,
    /// The five-hour (or headline) window and the week.
    pub rows: Vec<Row>,
}

#[derive(Clone, Debug, Serialize)]
pub struct Group {
    pub provider: String,
    pub available: usize,
    /// Accounts, not folders, and without the signed-out ones.
    pub total: usize,
    /// The account to use next first.
    pub accounts: Vec<Ranked>,
}

fn headline<'a>(provider: &str, windows: &'a [LimitWindow]) -> Option<&'a LimitWindow> {
    crate::ring_window(provider, windows, "automatic", "gemini")
}

fn weekly<'a>(provider: &str, windows: &'a [LimitWindow]) -> Option<&'a LimitWindow> {
    let ids: &[&str] = match provider {
        "claude" => &["seven_day", "weekly_all", "weekly"],
        _ => &["secondary"],
    };
    ids.iter().find_map(|id| windows.iter().find(|w| w.id == *id && w.metered()))
}

fn passed(window: &LimitWindow, now: u64) -> bool {
    window.resets_at.is_some_and(|reset| reset <= now)
}

fn spent(window: Option<&LimitWindow>, now: u64) -> bool {
    window.is_some_and(|w| w.metered() && w.used >= 1.0 && !passed(w, now))
}

/// A reading that is current or merely old. Signed out and failed accounts may still hold their last
/// figures, which say nothing about whether they can be used.
fn readable(member: &Member) -> bool {
    matches!(member.status.as_str(), "ok" | "stale") && !member.windows.is_empty()
}

fn stale(member: &Member, now: u64) -> bool {
    member.status == "stale" || (member.fetched_at > 0 && now.saturating_sub(member.fetched_at) > STALE_AFTER_MS)
}

/// Stale readings are judged like current ones: the question is which account to try next.
fn usable(provider: &str, member: &Member, now: u64) -> bool {
    readable(member) && !spent(headline(provider, &member.windows), now) && !spent(weekly(provider, &member.windows), now)
}

/// When a spent account can be used again: the later of its spent windows, since both have to reset.
fn opens_at(provider: &str, member: &Member, now: u64) -> Option<u64> {
    [headline(provider, &member.windows), weekly(provider, &member.windows)]
        .into_iter()
        .filter(|w| spent(*w, now))
        .filter_map(|w| w.and_then(|w| w.resets_at))
        .max()
}

/// (tier, sort key within it: smaller first). Usable accounts with current readings, then usable
/// stale ones, each with the most left first; then the shut ones by how soon they open; then those
/// with nothing to read.
fn rank(provider: &str, member: &Member, now: u64) -> (u8, f64) {
    if usable(provider, member, now) {
        let windows = [headline(provider, &member.windows), weekly(provider, &member.windows)];
        // The smaller of the two limits' room. Unknown, or a window that has since reset, sorts
        // after every known one.
        let left = if windows.iter().flatten().any(|w| passed(w, now)) { None } else {
            windows.iter().flatten().filter(|w| w.metered()).map(|w| 1.0 - w.used).reduce(f64::min)
        };
        return (u8::from(stale(member, now)), left.map_or(1.0, |left| -left));
    }
    if !readable(member) {
        return (3, 0.0);
    }
    (2, opens_at(provider, member, now).map_or(f64::MAX, |at| at as f64))
}

/// Ranked, named and counted. Ties keep the order the accounts arrived in, which is the folders'.
pub fn group(provider: &str, mut members: Vec<Member>, now: u64) -> Group {
    members.sort_by(|a, b| {
        let (a, b) = (rank(provider, a, now), rank(provider, b, now));
        a.0.cmp(&b.0).then(a.1.total_cmp(&b.1))
    });
    let chosen = |m: &Member| m.address.clone().filter(|a| !a.is_empty()).unwrap_or_else(|| m.name.clone());
    let mut uses: HashMap<String, usize> = HashMap::new();
    for m in &members {
        *uses.entry(chosen(m)).or_default() += 1;
    }
    let mut first: HashMap<String, String> = HashMap::new();
    let accounts: Vec<Ranked> = members
        .into_iter()
        .map(|member| {
            // Two rows under one name cannot be told apart, so both fall back to the folder's.
            let name = chosen(&member);
            let label = if uses[&name] > 1 { member.name.clone() } else { name };
            let same_as = member.identity.as_ref().and_then(|identity| {
                let earlier = first.get(identity).cloned();
                // A signed-out folder does not stand for the account: a signed-in twin is still counted
                if earlier.is_none() && member.status != "needsAuth" {
                    first.insert(identity.clone(), label.clone());
                }
                earlier
            });
            let usable = usable(provider, &member, now);
            let spent_until = (same_as.is_none() && readable(&member) && !usable)
                .then(|| opens_at(provider, &member, now))
                .flatten();
            let head = headline(provider, &member.windows);
            let week = weekly(provider, &member.windows).filter(|w| head.is_none_or(|h| h.id != w.id));
            // The figures of a duplicate are the other row's.
            let rows = if same_as.is_some() { Vec::new() } else {
                [head, week].into_iter().flatten().filter(|w| w.metered())
                    .map(|w| Row { window: w.clone(), lapsed: passed(w, now) }).collect()
            };
            Ranked { signed_out: member.status == "needsAuth", member, label, same_as, spent_until, usable, rows }
        })
        .collect();
    let counted = || accounts.iter().filter(|a| a.same_as.is_none() && !a.signed_out);
    Group {
        provider: provider.into(),
        available: counted().filter(|a| a.usable).count(),
        total: counted().count(),
        accounts,
    }
}

/// Which account of each profile the published reading holds.
fn member(cell: String, name: String, address: Option<String>, identity: Option<String>,
    reading: Option<&ClaudeAccountUsage>) -> Member {
    match reading {
        Some(r) => Member { id: cell, name, address, identity, status: r.status.clone(), note: r.note.clone(),
            fetched_at: r.fetched_at, backoff_until: r.backoff_until, windows: r.windows.clone() },
        // Not polled yet: nothing to say, which is not the same as signed out.
        None => Member { id: cell, name, address, identity, ..Default::default() },
    }
}

/// The accounts of each provider that are switched on, ranked. A provider with fewer than two has
/// no group: its ring is what it always was.
pub fn groups(app: &AppHandle) -> Vec<Group> {
    let st = app.state::<AppState>();
    let cfg = st.cfg.lock().unwrap().clone();
    let now = crate::now_ms();
    let claude = crate::claude_accounts::profiles(&cfg);
    let claude: Vec<Member> = {
        let usage = st.usage.lock().unwrap();
        claude.into_iter().filter(|p| p.enabled).map(|p| {
            let cell = if p.id == "default" { "claude".to_string() } else { format!("claude@{}", p.id) };
            let identity = p.address.as_deref().map(|address| crate::codex_accounts::identity(
                &[address, p.organization.as_deref().unwrap_or("")]));
            member(cell, p.name, p.address, identity, usage.accounts.iter().find(|a| a.id == p.id))
        }).collect()
    };
    let codex: Vec<Member> = {
        let profiles = crate::codex_accounts::active(&cfg);
        let usage = st.codex.lock().unwrap();
        profiles.into_iter().map(|p| {
            // A lone default account publishes no account list: the reading is its own.
            let own = (p.id == "default" && usage.accounts.is_empty()).then(|| ClaudeAccountUsage {
                status: usage.status.clone(), note: usage.note.clone(), fetched_at: usage.fetched_at,
                backoff_until: usage.backoff_until, windows: usage.windows.clone(), ..Default::default() });
            let own = own.map(|o| ClaudeAccountUsage { identity: usage.identity.clone(), ..o });
            // Figures recorded under another sign-in are not this one's
            let reading = usage.accounts.iter().find(|a| a.id == p.id).or(own.as_ref())
                .filter(|r| crate::codex::same_sign_in(r.identity.as_deref(), p.identity.as_deref()));
            let elsewhere = reading.is_some_and(|r| r.identity.as_deref() == Some(crate::codex::ELSEWHERE));
            member(p.cell(), p.name, p.address.filter(|_| !elsewhere), p.identity.filter(|_| !elsewhere), reading)
        }).collect()
    };
    [("claude", claude), ("codex", codex)].into_iter()
        .filter(|(_, members)| members.len() > 1)
        .map(|(provider, members)| group(provider, members, now))
        .collect()
}

#[derive(Serialize)]
pub struct Rings {
    /// Whether the groups stand in for their accounts' rings.
    pub grouped: bool,
    pub groups: Vec<Group>,
}

// Off the UI thread: it reads files
#[tauri::command(async)]
pub fn get_account_groups(app: AppHandle) -> Rings {
    let grouped = app.state::<AppState>().cfg.lock().unwrap().one_ring_per_provider;
    Rings { grouped, groups: groups(&app) }
}

/// The group a cell id stands for, when grouping is on.
pub fn group_of(app: &AppHandle, provider: &str) -> Option<Group> {
    // Asked for every provider every few seconds; only these two can have accounts
    if !matches!(provider, "claude" | "codex") || !app.state::<AppState>().cfg.lock().unwrap().one_ring_per_provider {
        return None;
    }
    groups(app).into_iter().find(|g| g.provider == provider)
}

/// The provider a ring's id belongs to: `codex`, `codex@work` and `group:codex` are all `codex`.
pub fn provider_of(cell: &str) -> &str {
    cell.strip_prefix("group:").unwrap_or(cell).split('@').next().unwrap_or(cell)
}

#[cfg(test)]
mod tests {
    use super::*;

    const NOW: u64 = 1_800_000_000_000;
    const HOUR: i64 = 3_600_000;

    fn window(id: &str, used: f64, resets_in: i64) -> LimitWindow {
        LimitWindow { id: id.into(), used, resets_at: Some(NOW.saturating_add_signed(resets_in)), ..Default::default() }
    }

    fn with(id: &str, session: f64, week: f64, session_in: i64, week_in: i64) -> Member {
        Member { id: id.into(), name: id.into(), status: "ok".into(), fetched_at: NOW,
            windows: vec![window("primary", session, session_in), window("secondary", week, week_in)], ..Default::default() }
    }

    fn account(id: &str, session: f64, week: f64) -> Member {
        with(id, session, week, HOUR, 24 * HOUR)
    }

    fn status(mut member: Member, status: &str) -> Member {
        member.status = status.into();
        member
    }

    fn ids(group: &Group) -> Vec<&str> {
        group.accounts.iter().map(|a| a.member.id.as_str()).collect()
    }

    fn codex(members: Vec<Member>) -> Group {
        group("codex", members, NOW)
    }

    #[test]
    fn the_account_with_the_most_left_by_its_tighter_window_leads() {
        let g = codex(vec![account("a", 0.0, 0.9), account("b", 0.5, 0.5), account("c", 0.7, 0.0)]);
        assert_eq!(ids(&g), ["b", "c", "a"]);
        assert_eq!(g.accounts[0].rows.len(), 2);
    }

    #[test]
    fn the_count_is_of_usable_accounts_over_the_signed_in_ones() {
        let g = codex(vec![account("a", 1.0, 0.1), account("b", 0.1, 1.0), status(account("c", 0.1, 0.1), "stale"),
            status(account("e", 0.1, 0.1), "needsAuth"), account("f", 0.1, 0.1)]);
        assert_eq!((g.available, g.total, g.accounts.len()), (2, 4, 5));
        assert!(g.accounts.last().unwrap().signed_out);
    }

    #[test]
    fn with_none_usable_the_soonest_to_open_again_leads() {
        let mut empty = account("d", 0.0, 0.0);
        empty.windows.clear();
        let g = codex(vec![
            with("a", 1.0, 0.1, 2 * HOUR, 24 * HOUR),
            // Both spent: it opens only when the later of the two resets.
            with("b", 1.0, 1.0, 60_000, 25 * HOUR),
            with("c", 0.1, 1.0, HOUR, 600_000),
            empty,
        ]);
        assert_eq!(g.available, 0);
        assert_eq!(ids(&g), ["c", "a", "b", "d"]);
        assert_eq!(g.accounts[2].spent_until, Some(NOW + 25 * HOUR as u64));
        assert_eq!(g.accounts[3].spent_until, None);
    }

    #[test]
    fn accounts_with_nothing_to_read_come_last_and_ties_keep_the_folder_order() {
        let mut empty = account("b", 0.1, 0.1);
        empty.windows.clear();
        let g = codex(vec![status(account("a", 0.1, 0.1), "error"), empty, account("c", 1.0, 0.1),
            account("d", 0.1, 0.1), account("e", 0.1, 0.1)]);
        assert_eq!(ids(&g), ["d", "e", "c", "a", "b"]);
    }

    #[test]
    fn a_limit_past_its_reset_is_open_again_and_is_not_shown_as_current() {
        let g = codex(vec![
            status(with("a", 1.0, 0.1, -60_000, 24 * HOUR), "stale"),
            with("b", 0.1, 1.0, HOUR, -1),
            status(account("c", 1.0, 0.1), "stale"),
        ]);
        assert_eq!(g.available, 2);
        assert_eq!(ids(&g).last(), Some(&"c"), "not yet reset");
        let lapsed = |id: &str| g.accounts.iter().find(|a| a.member.id == id).unwrap().rows.iter().map(|r| r.lapsed).collect::<Vec<_>>();
        assert_eq!((lapsed("a"), lapsed("b")), (vec![true, false], vec![false, true]));
    }

    #[test]
    fn current_readings_lead_stale_ones_and_a_lapsed_stale_one_trails() {
        let mut old = account("b", 0.0, 0.0);
        old.fetched_at = NOW - STALE_AFTER_MS - 1;
        let g = codex(vec![status(with("a", 0.0, 0.1, -60_000, 24 * HOUR), "stale"), old,
            account("c", 0.8, 0.1), status(account("d", 0.9, 0.1), "stale")]);
        assert_eq!(ids(&g), ["c", "b", "d", "a"]);
    }

    #[test]
    fn accounts_take_their_address_and_colliding_ones_fall_back_to_the_folder() {
        let addressed = |id: &str, address: &str| Member { address: Some(address.into()), ..account(id, 0.1, 0.1) };
        let g = codex(vec![addressed("a", "same@example.com"), addressed("b", "same@example.com"),
            addressed("c", "other@example.com"), account("d", 0.1, 0.1)]);
        assert_eq!(g.accounts.iter().map(|a| a.label.as_str()).collect::<Vec<_>>(), ["a", "b", "other@example.com", "d"]);
    }

    #[test]
    fn two_folders_signed_in_to_one_account_count_once() {
        let same = |id: &str, used: f64| Member { identity: Some("one".into()), ..account(id, used, 0.1) };
        let g = codex(vec![same("a", 0.2), same("b", 0.1), account("c", 0.5, 0.1)]);
        assert_eq!((g.available, g.total, g.accounts.len()), (2, 2, 3));
        let copy = g.accounts.iter().find(|a| a.member.id == "a").unwrap();
        assert_eq!((copy.same_as.as_deref(), copy.rows.len(), copy.spent_until), (Some("b"), 0, None));
    }

    #[test]
    fn a_spent_account_takes_one_line_until_it_opens_again() {
        let g = codex(vec![account("a", 0.1, 0.1), account("b", 1.0, 0.1), account("c", 1.0, 1.0),
            status(account("d", 0.1, 0.1), "needsAuth"), status(with("f", 1.0, 0.1, -60_000, 24 * HOUR), "stale")]);
        let until: HashMap<&str, Option<u64>> = g.accounts.iter().map(|a| (a.member.id.as_str(), a.spent_until)).collect();
        assert_eq!(until["b"], Some(NOW + HOUR as u64));
        assert_eq!(until["c"], Some(NOW + 24 * HOUR as u64));
        for id in ["a", "d", "f"] {
            assert_eq!(until[id], None, "{id}");
        }
    }

    #[test]
    fn claude_is_judged_by_its_session_and_week() {
        let claude = |id: &str, session: f64, week: f64| Member { windows: vec![window("session", session, HOUR),
            window("weekly_all", week, 24 * HOUR)], ..account(id, 0.0, 0.0) };
        let g = group("claude", vec![claude("a", 0.1, 1.0), claude("b", 0.6, 0.2)], NOW);
        assert_eq!((ids(&g), g.available), (vec!["b", "a"], 1));
        assert_eq!(g.accounts[0].rows.iter().map(|r| r.window.id.as_str()).collect::<Vec<_>>(), ["session", "weekly_all"]);
    }

    #[test]
    fn a_ring_id_names_its_provider() {
        for id in ["codex", "codex@work", "group:codex"] {
            assert_eq!(provider_of(id), "codex", "{id}");
        }
        assert_eq!(provider_of("gemini"), "gemini");
    }

    #[test]
    fn no_accounts_and_one_account_are_counted_without_tripping() {
        let none = codex(Vec::new());
        assert_eq!((none.available, none.total, none.accounts.len()), (0, 0, 0));
        let one = codex(vec![account("a", 0.1, 0.1)]);
        assert_eq!((one.available, one.total), (1, 1));
    }

    #[test]
    fn eight_spent_accounts_line_up_by_when_they_open() {
        let g = codex((1..=8).rev().map(|n| with(&n.to_string(), 1.0, 0.1, n * HOUR, 24 * HOUR)).collect());
        assert_eq!((g.available, g.total), (0, 8));
        assert_eq!(ids(&g), ["1", "2", "3", "4", "5", "6", "7", "8"]);
        assert!(g.accounts.iter().all(|a| a.spent_until.is_some()));
    }

    #[test]
    fn all_signed_out_is_none_of_none_in_folder_order() {
        let g = codex(["b", "a", "c"].iter().map(|id| status(account(id, 0.1, 0.1), "needsAuth")).collect());
        assert_eq!((g.available, g.total), (0, 0));
        assert_eq!(ids(&g), ["b", "a", "c"]);
        assert!(g.accounts.iter().all(|a| a.signed_out && !a.usable && a.spent_until.is_none()));
    }

    #[test]
    fn equal_accounts_keep_their_order_and_a_reset_due_now_has_passed() {
        let g = codex(vec![account("z", 0.5, 0.5), account("m", 0.5, 0.5), account("a", 0.5, 0.5)]);
        assert_eq!(ids(&g), ["z", "m", "a"]);
        let g = codex(vec![with("a", 1.0, 0.1, 0, 24 * HOUR), with("b", 1.0, 0.1, 1, 24 * HOUR)]);
        assert_eq!(g.accounts.iter().map(|a| (a.member.id.as_str(), a.usable)).collect::<Vec<_>>(),
            [("a", true), ("b", false)]);
    }

    #[test]
    fn who_is_signed_in_never_reaches_the_page() {
        let g = codex(vec![Member { identity: Some("secret-mark".into()), ..account("a", 0.1, 0.1) }]);
        let json = serde_json::to_string(&g).unwrap();
        assert!(!json.contains("secret-mark") && !json.contains("identity"), "{json}");
    }

    /// The default folder's token has expired and its copy could not be read this once. The account is
    /// not known to be signed out, yet the signed-out folder stands for it and it drops off the count.
    #[test]
    fn a_signed_out_folder_does_not_hide_its_twin_from_the_count() {
        let same = |id: &str, state: &str| Member { identity: Some("one".into()), status: state.into(),
            id: id.into(), name: id.into(), ..Default::default() };
        let g = codex(vec![same("codex", "needsAuth"), same("codex@copy", "none")]);
        assert_eq!(g.total, 1);
    }
}
