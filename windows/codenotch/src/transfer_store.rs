//! This computer's side of an account transfer: what can be taken from it, and where what arrives
//! is put. Nothing signed in is ever replaced. Nothing here logs, and no error carries a value read
//! from a sign-in.

use crate::config::Config;
use crate::transfer::{
    allowed_account, claude_credentials, codex_credentials, codex_who, displayable, is_safe_slug, portable_slug,
    random_name, strict_object, trimmed, Account, Problem, MAX_ADDRESS, MAX_LABEL,
};
use serde_json::value::RawValue;
use serde_json::{Map, Value};
use std::collections::HashSet;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};

/// Marks a half-written file as ours.
const TEMPORARY: &str = ".ringside-tmp-";
/// More than any sign-in file or account file is.
const READ_LIMIT: u64 = 64 * 1024 * 1024;
const CREDENTIAL_NAMES: [&str; 2] = [".credentials.json", "credentials.json"];

pub struct Store {
    pub home: PathBuf,
    pub config: Config,
    /// `CLAUDE_CODE_FORCE_WINDOWS_CREDMAN` is set
    pub credman_env: bool,
    pub now_ms: u64,
}

pub struct Candidate {
    pub id: String,
    pub provider: &'static str,
    pub name: String,
    pub address: Option<String>,
    /// What goes in the file, or why nothing can
    pub account: Result<Account, Problem>,
}

pub struct Incoming {
    pub provider: String,
    pub label: String,
    pub address: Option<String>,
    pub problem: Option<Problem>,
}

struct Parsed {
    claude: bool,
    identity: String,
    address: Option<String>,
    secret: String,
    oauth: Option<Map<String, Value>>,
}

/// A JSON object's members in their own order, each value's text untouched.
struct Members(Vec<(String, Box<RawValue>)>);

impl<'de> serde::Deserialize<'de> for Members {
    fn deserialize<D: serde::Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct Read;
        impl<'de> serde::de::Visitor<'de> for Read {
            type Value = Members;
            fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
                f.write_str("an object")
            }
            fn visit_map<A: serde::de::MapAccess<'de>>(self, mut map: A) -> Result<Members, A::Error> {
                let mut all = Vec::new();
                while let Some(member) = map.next_entry::<String, Box<RawValue>>()? {
                    all.push(member);
                }
                Ok(Members(all))
            }
        }
        d.deserialize_map(Read)
    }
}

impl Members {
    /// The last of equal keys, as Claude Code's own parser takes it.
    fn get(&self, key: &str) -> Option<Value> {
        self.0.iter().rev().find(|(k, _)| k == key).and_then(|(_, raw)| serde_json::from_str(raw.get()).ok())
    }
    fn has(&self, key: &str) -> bool {
        self.0.iter().any(|(k, _)| k == key)
    }
    /// One member per line, the others byte for byte.
    fn text(&self) -> String {
        let lines: Vec<String> = self.0.iter()
            .map(|(k, raw)| format!("  {}: {}", Value::from(k.as_str()), raw.get()))
            .collect();
        format!("{{\n{}\n}}\n", lines.join(",\n"))
    }
}

fn read_bytes(path: &Path) -> Option<Vec<u8>> {
    let mut all = Vec::new();
    std::fs::File::open(path).ok()?.take(READ_LIMIT + 1).read_to_end(&mut all).ok()?;
    (all.len() as u64 <= READ_LIMIT).then_some(all)
}

fn members(path: &Path) -> Option<Members> {
    serde_json::from_slice(&read_bytes(path)?).ok()
}

/// This computer's own files, as their tools wrote them.
fn object(path: &Path) -> Result<Map<String, Value>, Problem> {
    let bytes = read_bytes(path).ok_or(Problem::Unreadable)?;
    serde_json::from_slice(&bytes).map_err(|_| Problem::Malformed)
}

/// Without following links: a dangling one still occupies the name.
fn exists(path: &Path) -> bool {
    !matches!(path.symlink_metadata(), Err(e) if e.kind() == std::io::ErrorKind::NotFound)
}

fn signed_in_claude(dir: &Path) -> bool {
    CREDENTIAL_NAMES.iter().any(|name| dir.join(name).is_file())
}

fn oauth_account(file: &Path) -> Option<Map<String, Value>> {
    members(file)?.get("oauthAccount")?.as_object().cloned()
}

fn claude_identity(account: &Map<String, Value>) -> Option<String> {
    let uuid = account.get("accountUuid")?.as_str().filter(|u| !u.is_empty())?;
    let organization = account.get("organizationUuid").and_then(Value::as_str).unwrap_or("");
    Some(format!("claude:{uuid}\0{organization}"))
}

fn codex_identity(account: &str, email: Option<&str>) -> String {
    format!("codex:{account}\0{}", email.unwrap_or(""))
}

impl Store {
    fn claude_dir(&self, slug: &str) -> PathBuf {
        self.home.join(if slug.is_empty() { ".claude".to_string() } else { format!(".claude-{slug}") })
    }

    fn codex_dir(&self, slug: &str) -> PathBuf {
        self.home.join(if slug.is_empty() { ".codex".to_string() } else { format!(".codex-{slug}") })
    }

    /// The default account file sits beside its folder, a named one inside it.
    fn account_file(&self, slug: &str) -> PathBuf {
        if slug.is_empty() { self.home.join(".claude.json") } else { self.claude_dir(slug).join(".claude.json") }
    }

    /// The account file Claude Code reads for `slug`'s folder: the older `.config.json` where
    /// one exists.
    fn read_account_file(&self, slug: &str) -> PathBuf {
        let older = self.claude_dir(slug).join(".config.json");
        if exists(&older) { older } else { self.account_file(slug) }
    }

    /// Refuses `slug`'s folder where Claude Code keeps its sign-in in Credential Manager (by the
    /// variable, or by the flag in the account file it reads), or where that file cannot say.
    fn outside_credential_manager(&self, slug: &str) -> Result<(), Problem> {
        if self.credman_env {
            return Err(Problem::CredentialManager);
        }
        let file = self.read_account_file(slug);
        if !exists(&file) {
            return Ok(());
        }
        let flag = members(&file).ok_or(Problem::Unreadable)?.get("cachedGrowthBookFeatures")
            .is_some_and(|f| f.get("tengu_windows_credman") == Some(&Value::Bool(true)));
        if flag { Err(Problem::CredentialManager) } else { Ok(()) }
    }

    // ---------------- What is here ----------------

    pub fn candidates(&self) -> Vec<Candidate> {
        let claude = crate::claude_accounts::profiles_at(&self.home, &self.config).into_iter()
            .filter(|p| signed_in_claude(&p.dir))
            .map(|p| {
                let slug = if p.id == "default" { "" } else { p.id.as_str() };
                let oauth = oauth_account(&self.read_account_file(slug));
                let account = self.claude_export(&p.dir, slug, oauth.as_ref());
                let address = oauth.as_ref().and_then(|o| o.get("emailAddress")?.as_str())
                    .map(|a| displayable(a, MAX_ADDRESS));
                Candidate { id: format!("claude:{}", p.id), provider: "claude", name: displayable(&p.name, MAX_LABEL), address, account }
            });
        let codex = crate::codex_accounts::profiles_at(&self.home, &self.config).into_iter()
            .filter(|p| p.dir.join("auth.json").is_file())
            .map(|p| {
                let slug = if p.id == "default" { "" } else { p.id.as_str() };
                let account = object(&p.dir.join("auth.json")).and_then(|root| codex_credentials(&root))
                    .map(|credentials| Account { provider: "codex".into(), label: String::new(), slug: portable_slug(slug), credentials, profile: None });
                Candidate { id: format!("codex:{}", p.id), provider: "codex", name: displayable(&p.name, MAX_LABEL),
                    address: p.address.map(|a| displayable(&a, MAX_ADDRESS)), account }
            });
        claude.chain(codex).collect()
    }

    fn claude_export(&self, dir: &Path, slug: &str, oauth: Option<&Map<String, Value>>) -> Result<Account, Problem> {
        self.outside_credential_manager(slug)?;
        let file = CREDENTIAL_NAMES.iter().map(|n| dir.join(n)).find(|f| f.is_file()).ok_or(Problem::Unreadable)?;
        let credentials = claude_credentials(&object(&file)?, self.now_ms)?;
        let profile = oauth.and_then(allowed_account).ok_or(Problem::NotRecorded)?;
        Ok(Account { provider: "claude".into(), label: String::new(), slug: portable_slug(slug), credentials, profile: Some(profile) })
    }

    // ---------------- What arrives ----------------

    fn parse(&self, account: &Account) -> Result<Parsed, Problem> {
        let claude = match account.provider.as_str() {
            "claude" => true,
            "codex" => false,
            _ => return Err(Problem::Unsupported),
        };
        if !account.slug.is_empty() && !is_safe_slug(&account.slug) {
            return Err(Problem::UnsafeName);
        }
        let root = strict_object(account.credentials.as_bytes()).ok_or(Problem::Malformed)?;
        if claude {
            let secret = claude_credentials(&root, self.now_ms)?;
            let oauth = account.profile.as_ref().and_then(allowed_account).ok_or(Problem::NoIdentity)?;
            let identity = claude_identity(&oauth).ok_or(Problem::NoIdentity)?;
            let address = oauth.get("emailAddress").and_then(Value::as_str).map(String::from);
            return Ok(Parsed { claude, identity, address, secret, oauth: Some(oauth) });
        }
        let secret = codex_credentials(&root)?;
        let (who, email) = codex_who(&root).ok_or(Problem::NoIdentity)?;
        Ok(Parsed { claude, identity: codex_identity(&who, email.as_deref()), address: email, secret, oauth: None })
    }

    /// The folders in the home folder whose names begin with `prefix`.
    fn folders(&self, prefix: &str) -> Vec<PathBuf> {
        std::fs::read_dir(&self.home).into_iter().flatten().flatten()
            .filter(|e| e.file_name().to_string_lossy().to_lowercase().starts_with(prefix) && e.path().is_dir())
            .map(|e| e.path())
            .collect()
    }

    fn present(&self) -> HashSet<String> {
        let mut found = HashSet::new();
        for dir in self.folders(".claude").into_iter().filter(|d| signed_in_claude(d)) {
            let default = dir.file_name().is_some_and(|n| n.eq_ignore_ascii_case(".claude"));
            let older = dir.join(".config.json");
            let file = if exists(&older) { older }
                else if default { self.home.join(".claude.json") } else { dir.join(".claude.json") };
            found.extend(oauth_account(&file).as_ref().and_then(claude_identity));
        }
        let mut files: Vec<PathBuf> = self.folders(".codex").into_iter().map(|d| d.join("auth.json")).collect();
        // The accounts codex-auth holds beside the active one
        files.extend(std::fs::read_dir(self.codex_dir("").join("accounts")).into_iter().flatten().flatten()
            .map(|e| e.path())
            .filter(|p| p.to_string_lossy().ends_with(".auth.json")));
        for file in files {
            if let Some((who, email)) = object(&file).ok().as_ref().and_then(codex_who) {
                found.insert(codex_identity(&who, email.as_deref()));
            }
        }
        found
    }

    pub fn preview(&self, accounts: &[Account]) -> Vec<Incoming> {
        let mut seen = self.present();
        accounts.iter().map(|account| {
            let (address, problem) = match self.parse(account) {
                Err(problem) => (None, Some(problem)),
                Ok(parsed) => {
                    let problem = parsed.claude.then(|| self.outside_credential_manager("").err()).flatten()
                        .or_else(|| (!seen.insert(parsed.identity)).then_some(Problem::AlreadyPresent));
                    (parsed.address.map(|a| displayable(&a, MAX_ADDRESS)), problem)
                }
            };
            Incoming { provider: displayable(&account.provider, 40), label: displayable(&account.label, MAX_LABEL), address, problem }
        }).collect()
    }

    /// Writes one account and returns its id among the provider's accounts.
    pub fn write(&self, account: &Account) -> Result<String, Problem> {
        let parsed = self.parse(account)?;
        self.remove_leftovers();
        if self.present().contains(&parsed.identity) {
            return Err(Problem::AlreadyPresent);
        }
        if parsed.claude { self.write_claude(account, &parsed) } else { self.write_codex(account, &parsed) }
    }

    fn write_claude(&self, account: &Account, parsed: &Parsed) -> Result<String, Problem> {
        self.outside_credential_manager("")?;
        let slug = if self.claude_default_is_free() {
            String::new()
        } else {
            self.free_slug(account, parsed, |slug| {
                !self.config.claude_profiles.iter().any(|p| p.id.eq_ignore_ascii_case(slug))
                    && !exists(&self.claude_dir(slug))
                    && !exists(&self.home.join(format!(".claude_{slug}")))
            })?
        };
        let dir = self.claude_dir(&slug);
        // Through a dotfiles link where there is one, so the link survives
        let file = self.account_file(&slug);
        let file = file.canonicalize().unwrap_or(file);

        // Everything that can be known to fail, before the first write
        let previous = if exists(&file) { Some(read_bytes(&file).ok_or(Problem::WriteFailed)?) } else { None };
        let mut members = match &previous {
            Some(bytes) => serde_json::from_slice::<Members>(bytes).map_err(|_| Problem::WriteFailed)?,
            // Or a first run would walk through sign-in again
            None => Members(vec![("hasCompletedOnboarding".into(), raw("true")?)]),
        };
        let oauth = raw(&Value::Object(parsed.oauth.clone().ok_or(Problem::NoIdentity)?).to_string())?;
        members.0.retain(|(key, _)| key != "oauthAccount");
        members.0.push(("oauthAccount".into(), oauth));
        let written = members.text().into_bytes();

        let made = make_dir(&dir, slug.is_empty())?;
        let result = write_file(&written, &file, previous.is_some(), previous.as_deref())
            .map_err(|_| Problem::WriteFailed)
            .and_then(|()| {
                // The credentials last: they are what makes the account count as signed in
                write_file(parsed.secret.as_bytes(), &dir.join(CREDENTIAL_NAMES[0]), false, None).map_err(|_| {
                    if undo(&file, &written, previous.as_deref()) { Problem::WriteFailed } else { Problem::LeftBehind }
                })
            });
        if let Err(problem) = result {
            // Only an empty folder goes: whatever else is in it is not ours
            if made {
                let _ = std::fs::remove_dir(&dir);
            }
            return Err(problem);
        }
        Ok(if slug.is_empty() { "default".into() } else { slug })
    }

    fn write_codex(&self, account: &Account, parsed: &Parsed) -> Result<String, Problem> {
        let slug = if self.codex_default_is_free() {
            String::new()
        } else {
            self.free_slug(account, parsed, |slug| {
                !self.config.codex_profiles.iter().any(|p| p.id.eq_ignore_ascii_case(slug)) && !exists(&self.codex_dir(slug))
            })?
        };
        let dir = self.codex_dir(&slug);
        let made = make_dir(&dir, slug.is_empty())?;
        if write_file(parsed.secret.as_bytes(), &dir.join("auth.json"), false, None).is_err() {
            if made {
                let _ = std::fs::remove_dir(&dir);
            }
            return Err(Problem::WriteFailed);
        }
        Ok(if slug.is_empty() { "default".into() } else { slug })
    }

    /// False for a link that leads out of the home folder or nowhere.
    fn stays_in_home(&self, path: &Path) -> bool {
        !exists(path) || matches!((path.canonicalize(), self.home.canonicalize()), (Ok(p), Ok(home)) if p.starts_with(&home))
    }

    fn claude_default_is_free(&self) -> bool {
        let dir = self.claude_dir("");
        let file = self.account_file("");
        let taken = CREDENTIAL_NAMES.iter().any(|n| exists(&dir.join(n)))
            // Claude Code reads the older file in place of `.claude.json` where it exists
            || exists(&dir.join(".config.json"))
            || !self.stays_in_home(&dir) || !self.stays_in_home(&file);
        // An API key from `/login` is a sign-in a subscription one would displace
        !taken && (!exists(&file) || members(&file).is_some_and(|m| !m.has("primaryApiKey")))
    }

    fn codex_default_is_free(&self) -> bool {
        let dir = self.codex_dir("");
        if exists(&dir.join("auth.json")) || exists(&dir.join("accounts").join("registry.json")) || !self.stays_in_home(&dir) {
            return false;
        }
        // Set to the keyring, Codex has a sign-in this cannot see and would not read the file
        let config = dir.join("config.toml");
        !exists(&config) || read_bytes(&config).is_some_and(|bytes| !keeps_sign_in_elsewhere(&String::from_utf8_lossy(&bytes)))
    }

    /// The file's name for it, else one from the label or address, then `-2`, `-3`… until nothing
    /// on this computer has it.
    fn free_slug(&self, account: &Account, parsed: &Parsed, is_free: impl Fn(&str) -> bool) -> Result<String, Problem> {
        let domain = parsed.address.as_deref()
            .and_then(|a| a.rsplit_once('@'))
            .and_then(|(_, domain)| domain.split('.').next())
            .unwrap_or("");
        let base = [account.slug.as_str(), account.label.as_str(), domain].into_iter()
            .map(portable_slug)
            .find(|s| !s.is_empty())
            .unwrap_or_else(|| "imported".into());
        (1..100u32)
            .map(|n| if n == 1 { base.clone() } else { format!("{}-{n}", trimmed(&base, 61)) })
            .find(|slug| is_safe_slug(slug) && is_free(slug))
            .ok_or(Problem::NoRoom)
    }

    /// What an import cut off mid-write left behind, which holds a sign-in.
    fn remove_leftovers(&self) {
        let mut folders = vec![self.home.clone()];
        folders.extend(self.folders(".claude"));
        folders.extend(self.folders(".codex"));
        for folder in folders {
            for entry in std::fs::read_dir(folder).into_iter().flatten().flatten() {
                if is_leftover(&entry.file_name().to_string_lossy()) {
                    let _ = std::fs::remove_file(entry.path());
                }
            }
        }
    }
}

fn raw(text: &str) -> Result<Box<RawValue>, Problem> {
    RawValue::from_string(text.to_string()).map_err(|_| Problem::WriteFailed)
}

/// `cli_auth_credentials_store` set to `keyring`, `auto` or `ephemeral`.
fn keeps_sign_in_elsewhere(config: &str) -> bool {
    config.trim_start_matches('\u{FEFF}').lines().any(|line| {
        let value = line.trim_start().strip_prefix("cli_auth_credentials_store")
            .and_then(|rest| rest.trim_start().strip_prefix('='))
            .map(str::trim_start)
            .and_then(|rest| rest.strip_prefix(['"', '\'']));
        value.is_some_and(|v| ["keyring", "auto", "ephemeral"].iter().any(|k| v.starts_with(k)))
    })
}

/// `.<name>.ringside-tmp-<UUID>`
fn is_leftover(name: &str) -> bool {
    name.starts_with('.') && name.rsplit_once(TEMPORARY).is_some_and(|(before, id)| {
        before.len() > 1 && id.len() == 36 && id.bytes().all(|b| matches!(b, b'0'..=b'9' | b'A'..=b'F' | b'-'))
    })
}

/// Puts the account file back, unless somebody has written it since.
fn undo(file: &Path, written: &[u8], previous: Option<&[u8]>) -> bool {
    if read_bytes(file).as_deref() != Some(written) {
        return false;
    }
    match previous {
        Some(previous) => write_file(previous, file, true, Some(written)).is_ok(),
        None => std::fs::remove_file(file).is_ok(),
    }
}

/// True when this call made it. A named account's folder must be a new one.
fn make_dir(path: &Path, may_exist: bool) -> Result<bool, Problem> {
    match os::create_dir(path) {
        Ok(true) => Ok(true),
        Ok(false) if may_exist && path.is_dir() => Ok(false),
        _ => Err(Problem::WriteFailed),
    }
}

/// A sign-in or account file: private from the first byte, then moved into place whole. Without
/// `replace`, an existing file makes it fail.
pub fn write_file(data: &[u8], path: &Path, replace: bool, unchanged_from: Option<&[u8]>) -> std::io::Result<()> {
    write_whole(os::create_file, data, path, replace, unchanged_from)
}

/// The exported file, with the permissions its folder gives any new file: it is encrypted, and a
/// list naming only this user would keep it from being opened on another computer.
pub fn write_export(data: &[u8], path: &Path) -> std::io::Result<()> {
    let plain = |to: &Path| std::fs::OpenOptions::new().write(true).create_new(true).open(to);
    write_whole(plain, data, path, true, None)
}

fn write_whole(create: impl Fn(&Path) -> std::io::Result<std::fs::File>, data: &[u8], path: &Path, replace: bool,
    unchanged_from: Option<&[u8]>) -> std::io::Result<()> {
    let refused = |why: &str| std::io::Error::other(why.to_string());
    let name = path.file_name().ok_or_else(|| refused("no file name"))?.to_string_lossy();
    let mut id = String::new();
    for (i, byte) in random_name().ok_or_else(|| refused("no random numbers"))?.iter().enumerate() {
        if matches!(i, 4 | 6 | 8 | 10) {
            id.push('-');
        }
        id.push_str(&format!("{byte:02X}"));
    }
    let temporary = path.with_file_name(format!(".{name}{TEMPORARY}{id}"));
    let mut file = create(&temporary)?;
    let result = file.write_all(data).and_then(|()| file.sync_all()).and_then(|()| {
        drop(file);
        // Claude Code rewrites its account file as it runs
        if unchanged_from.is_some_and(|previous| read_bytes(path).as_deref() != Some(previous)) {
            return Err(refused("changed meanwhile"));
        }
        os::rename(&temporary, path, replace)
    });
    let _ = std::fs::remove_file(&temporary);
    result
}

#[cfg(windows)]
use crate::transfer_win as os;

#[cfg(not(windows))]
mod os {
    use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
    use std::path::Path;

    pub fn create_file(path: &Path) -> std::io::Result<std::fs::File> {
        std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(path)
    }

    pub fn create_dir(path: &Path) -> std::io::Result<bool> {
        match std::fs::DirBuilder::new().mode(0o700).create(path) {
            Ok(()) => Ok(true),
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => Ok(false),
            Err(e) => Err(e),
        }
    }

    pub fn rename(from: &Path, to: &Path, replace: bool) -> std::io::Result<()> {
        // A hard link fails where a file already is; the caller removes `from`
        if replace { std::fs::rename(from, to) } else { std::fs::hard_link(from, to) }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use base64::Engine;
    use serde_json::json;

    struct Home(PathBuf);
    impl Drop for Home {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    fn home(name: &str) -> Home {
        let dir = std::env::temp_dir().join(format!("codenotch-transfer-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        Home(dir)
    }

    fn store(home: &Home) -> Store {
        Store { home: home.0.clone(), config: Config::default(), credman_env: false, now_ms: 1_790_000_000_000 }
    }

    fn put(home: &Home, path: &str, text: &str) {
        let file = home.0.join(path);
        std::fs::create_dir_all(file.parent().unwrap()).unwrap();
        std::fs::write(file, text).unwrap();
    }

    fn read(home: &Home, path: &str) -> String {
        std::fs::read_to_string(home.0.join(path)).unwrap()
    }

    fn claude(uuid: &str, slug: &str) -> Account {
        let profile = json!({ "accountUuid": uuid, "emailAddress": format!("{uuid}@example.com") });
        Account { provider: "claude".into(), label: String::new(), slug: slug.into(),
            credentials: json!({ "claudeAiOauth": { "accessToken": "fake-access", "refreshToken": "fake-refresh", "expiresAt": 1 } }).to_string(),
            profile: profile.as_object().cloned() }
    }

    fn codex_auth(account: &str) -> String {
        let claims = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(format!("{{\"email\":\"{account}@example.com\"}}"));
        json!({ "tokens": { "id_token": format!("h.{claims}.s"), "access_token": "a", "refresh_token": "r", "account_id": account } }).to_string()
    }

    fn codex(account: &str, label: &str) -> Account {
        Account { provider: "codex".into(), label: label.into(), slug: String::new(), credentials: codex_auth(account), profile: None }
    }

    #[test]
    fn the_account_vectors_get_their_verdicts() {
        let v: Value = serde_json::from_str(include_str!("../../../account-transfer-v1-vectors.json")).unwrap();
        let empty = home("vectors");
        for case in v["accounts"].as_array().unwrap() {
            let a = &case["account"];
            let text = |k: &str| a[k].as_str().unwrap().to_string();
            let account = Account { provider: text("provider"), label: text("label"), slug: text("slug"),
                credentials: text("credentials"), profile: a["profile"].as_object().cloned() };
            // The size limit is the Mac keychain's alone
            if case["platform"] == "mac" {
                continue;
            }
            let verdict = store(&empty).preview(std::slice::from_ref(&account)).pop().unwrap().problem;
            assert_eq!(serde_json::to_value(verdict).unwrap(), case["problem"], "{}", case["name"]);
            if let Some(rebuilt) = case["rebuilt"].as_str() {
                assert_eq!(store(&empty).parse(&account).ok().unwrap().secret, rebuilt, "{}", case["name"]);
            }
        }
    }

    #[test]
    fn an_empty_computer_receives_into_the_default_folders_and_gives_the_same_back() {
        let h = home("empty");
        assert_eq!(store(&h).write(&claude("one", "work")).unwrap(), "default");
        assert_eq!(store(&h).write(&codex("two", "")).unwrap(), "default");
        let account: Value = serde_json::from_str(&read(&h, ".claude.json")).unwrap();
        assert_eq!(account["hasCompletedOnboarding"], true);
        assert_eq!(account["oauthAccount"]["accountUuid"], "one");
        let found = store(&h).candidates();
        assert_eq!(found.iter().map(|c| (c.id.as_str(), c.account.is_ok())).collect::<Vec<_>>(),
            [("claude:default", true), ("codex:default", true)]);
        assert!(crate::claude_accounts::profiles_at(&h.0, &Config::default()).len() == 1);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = |p: &str| std::fs::metadata(h.0.join(p)).unwrap().permissions().mode() & 0o777;
            assert_eq!((mode(".claude"), mode(".claude/.credentials.json"), mode(".codex/auth.json")), (0o700, 0o600, 0o600));
        }
    }

    #[test]
    fn what_is_signed_in_stays_and_the_rest_takes_the_next_free_name() {
        let h = home("occupied");
        put(&h, ".claude/.credentials.json", "mine");
        put(&h, ".claude.json", r#"{"oauthAccount":{"accountUuid":"mine"},"cost":0.1000000000000000055511151231257827,"z":[1,  2]}"#);
        put(&h, ".codex/auth.json", &codex_auth("mine"));
        std::fs::create_dir(h.0.join(".claude-work")).unwrap();
        std::fs::create_dir(h.0.join(".claude_work-2")).unwrap();
        let before = read(&h, ".claude.json");

        assert_eq!(store(&h).write(&claude("new", "work")).unwrap(), "work-3");
        assert_eq!(store(&h).write(&claude("mine", "")), Err(Problem::AlreadyPresent));
        assert_eq!(store(&h).write(&claude("new", "")), Err(Problem::AlreadyPresent));
        assert_eq!(store(&h).write(&codex("other", "İş Yeri")).unwrap(), "is-yeri");
        assert_eq!(store(&h).write(&codex("third", "")).unwrap(), "example");
        assert_eq!(store(&h).write(&codex("mine", "")), Err(Problem::AlreadyPresent));
        assert_eq!((read(&h, ".claude/.credentials.json"), read(&h, ".claude.json")), ("mine".into(), before));
        assert_eq!(read(&h, ".codex/auth.json"), codex_auth("mine"));
        let twice = store(&h).preview(&[codex("x", ""), codex("x", "")]);
        assert_eq!(twice.iter().map(|i| i.problem).collect::<Vec<_>>(), [None, Some(Problem::AlreadyPresent)]);
    }

    #[test]
    fn a_signed_out_default_keeps_the_rest_of_its_account_file_byte_for_byte() {
        let h = home("merge");
        put(&h, ".claude.json", "{\"a\":0.1000000000000000055511151231257827,\"oauthAccount\":{\"accountUuid\":\"old\"},\"b\":{ \"x\" : \"\\ud800\" }}");
        assert_eq!(store(&h).write(&claude("new", "")).unwrap(), "default");
        let text = read(&h, ".claude.json");
        assert!(text.contains("0.1000000000000000055511151231257827") && text.contains("{ \"x\" : \"\\ud800\" }"), "{text}");
        assert!(text.contains("\"new\"") && !text.contains("\"old\""));
    }

    #[test]
    fn an_api_key_keyring_or_older_account_file_keeps_the_default_folder() {
        for (name, path, text) in [
            ("apikey", ".claude.json", r#"{"primaryApiKey":"fake"}"#),
            ("older", ".claude/.config.json", "{}"),
        ] {
            let h = home(name);
            put(&h, path, text);
            assert_eq!(store(&h).write(&claude("new", "")).unwrap(), "example", "{name}");
            assert_eq!(read(&h, path), text);
        }
        for (name, path, text) in [
            ("keyring", ".codex/config.toml", "model = \"x\"\n cli_auth_credentials_store = 'keyring'\n"),
            ("registry", ".codex/accounts/registry.json", "{}"),
        ] {
            let h = home(name);
            put(&h, path, text);
            assert_eq!(store(&h).write(&codex("new", "")).unwrap(), "example", "{name}");
        }
        assert!(!keeps_sign_in_elsewhere("cli_auth_credentials_store = \"file\"\n# cli_auth_credentials_store=\"auto\""));
    }

    #[test]
    fn an_account_recorded_in_the_older_file_is_not_imported_again() {
        let h = home("older");
        put(&h, ".claude/.credentials.json", "mine");
        put(&h, ".claude/.config.json", r#"{"oauthAccount":{"accountUuid":"mine"}}"#);
        assert_eq!(store(&h).write(&claude("mine", "")), Err(Problem::AlreadyPresent));
    }

    #[test]
    fn an_account_file_that_cannot_be_read_refuses_claude() {
        let h = home("unread");
        put(&h, ".claude.json", "{ half");
        assert_eq!(store(&h).write(&claude("new", "")), Err(Problem::Unreadable));
        assert_eq!(store(&h).preview(&[claude("new", ""), codex("two", "")]).iter().map(|i| i.problem).collect::<Vec<_>>(),
            [Some(Problem::Unreadable), None]);
        std::fs::File::create(h.0.join(".claude.json")).unwrap().set_len(READ_LIMIT + 1).unwrap();
        assert_eq!(store(&h).write(&claude("new", "")), Err(Problem::Unreadable));
        assert!(!h.0.join(".claude").exists());
    }

    #[test]
    fn credential_manager_refuses_claude_and_leaves_codex() {
        let h = home("credman");
        put(&h, ".claude.json", r#"{"cachedGrowthBookFeatures":{"tengu_windows_credman":true}}"#);
        let both = [claude("one", ""), codex("two", "")];
        let preview = store(&h).preview(&both);
        assert_eq!(preview.iter().map(|i| i.problem).collect::<Vec<_>>(), [Some(Problem::CredentialManager), None]);
        assert_eq!(store(&h).write(&both[0]), Err(Problem::CredentialManager));
        assert!(!h.0.join(".claude").exists());

        let h = home("credman-env");
        put(&h, ".claude/.credentials.json", &both[0].credentials);
        let forced = Store { credman_env: true, ..store(&h) };
        assert_eq!(forced.write(&claude("new", "")), Err(Problem::CredentialManager));
        assert_eq!(forced.candidates()[0].account.as_ref().err(), Some(&Problem::CredentialManager));
    }

    #[cfg(unix)]
    #[test]
    fn a_failed_credential_write_puts_the_account_file_back() {
        use std::os::unix::fs::PermissionsExt;
        let h = home("rollback");
        put(&h, ".claude.json", "{\"a\":1}");
        std::fs::create_dir(h.0.join(".claude")).unwrap();
        std::fs::set_permissions(h.0.join(".claude"), std::fs::Permissions::from_mode(0o500)).unwrap();
        assert_eq!(store(&h).write(&claude("new", "")), Err(Problem::WriteFailed));
        assert_eq!(read(&h, ".claude.json"), "{\"a\":1}");
        assert!(h.0.join(".claude").exists(), "not ours to remove");
    }

    #[test]
    fn a_change_by_the_cli_is_never_written_over() {
        let h = home("changed");
        put(&h, "file", "theirs");
        let file = h.0.join("file");
        assert!(write_file(b"ours", &file, true, Some(b"what was read")).is_err());
        assert!(write_file(b"ours", &file, false, None).is_err());
        assert!(!undo(&file, b"what we wrote", None));
        assert_eq!(read(&h, "file"), "theirs");
        write_file(b"ours", &file, true, Some(b"theirs")).unwrap();
        assert_eq!(read(&h, "file"), "ours");
        assert_eq!(std::fs::read_dir(&h.0).unwrap().count(), 1, "no temporary file left");
    }

    #[test]
    fn leftovers_of_a_cut_off_import_are_removed() {
        let h = home("leftovers");
        let left = ".codex-x/.auth.json.ringside-tmp-0123ABCD-0123-0123-0123-0123456789AB";
        put(&h, left, "half");
        put(&h, ".codex-x/.auth.json.ringside-tmp-short", "kept");
        store(&h).write(&codex("new", "")).unwrap();
        assert!(!h.0.join(left).exists() && h.0.join(".codex-x/.auth.json.ringside-tmp-short").exists());
    }

    #[cfg(unix)]
    #[test]
    fn links_out_of_home_and_dangling_names_are_not_used() {
        let h = home("links");
        let outside = home("links-outside");
        std::os::unix::fs::symlink(&outside.0, h.0.join(".codex")).unwrap();
        std::os::unix::fs::symlink(h.0.join("nowhere"), h.0.join(".codex-example")).unwrap();
        assert_eq!(store(&h).write(&codex("new", "")).unwrap(), "example-2");
        assert_eq!(std::fs::read_dir(&outside.0).unwrap().count(), 0);
    }
}
