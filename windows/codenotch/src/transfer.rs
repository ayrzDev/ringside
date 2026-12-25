//! The `.ringside` file: sign-ins moved from one computer to another, sealed with a code that is
//! shown once and kept nowhere. `docs/account-transfer.md` describes the bytes and
//! `account-transfer-v1-vectors.json` pins them; the Mac reads and writes the same ones.
//! Nothing here logs, and no error carries a value read from a sign-in.

use base64::Engine;
use ring::rand::{SecureRandom, SystemRandom};
use ring::{aead, pbkdf2};
use serde::de::{DeserializeSeed, Error, MapAccess, SeqAccess, Visitor};
use serde_json::{json, Map, Value};

const FORMAT: &str = "ringside-accounts";
const VERSION: i64 = 1;
const KDF: &str = "PBKDF2-HMAC-SHA256";
const CIPHER: &str = "AES-256-GCM";
const ADDITIONAL: &[u8] = b"ringside-accounts/1";
const ITERATIONS: u32 = 600_000;
const ITERATION_RANGE: std::ops::RangeInclusive<i64> = 100_000..=5_000_000;
pub const MAX_FILE: usize = 1_048_576;
const MAX_ACCOUNTS: usize = 64;
pub const MAX_LABEL: usize = 200;
pub const MAX_ADDRESS: usize = 254;
const MAX_SLUG: usize = 64;
pub const MAX_CREDENTIAL: usize = 65_536;
const MAX_DEPTH: usize = 32;
const MAX_INTEGER: i64 = 1 << 53;

#[derive(Clone, PartialEq)]
pub struct Account {
    pub provider: String,
    pub label: String,
    pub slug: String,
    /// A JSON document as text, in whatever shape the provider's tool keeps.
    pub credentials: String,
    pub profile: Option<Map<String, Value>>,
}

#[derive(Debug, PartialEq, Eq, Clone, Copy)]
pub enum Failure {
    /// One answer for both, so the file cannot be used to test codes.
    Damaged,
    UnknownVersion,
    TooLarge,
}

/// Why one account cannot be exported or imported.
#[derive(Debug, PartialEq, Eq, Clone, Copy, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Problem {
    Unreadable,
    NotRecorded,
    SignedOut,
    ApiKey,
    NoSubscription,
    Expired,
    Malformed,
    NoIdentity,
    Unsupported,
    UnsafeName,
    CredentialManager,
    AlreadyPresent,
    NoRoom,
    WriteFailed,
    LeftBehind,
}

// ---------------- Strict JSON ----------------

/// Numbers are judged by their spelling: a fraction, an exponent and `-0` are refused. One that is
/// only large is allowed here, as on the Mac; `integer` holds the limit where one is expected.
fn spelled_as_integers(bytes: &[u8]) -> bool {
    let (mut at, mut quoted) = (0, false);
    while let Some(&byte) = bytes.get(at) {
        if quoted {
            match byte {
                b'\\' => at += 1,
                b'"' => quoted = false,
                _ => {}
            }
        } else if byte == b'"' {
            quoted = true;
        } else if byte == b'-' || byte.is_ascii_digit() {
            let length = bytes[at..].iter().take_while(|&c| c.is_ascii_digit() || b"+-.eE".contains(c)).count();
            let number = &bytes[at..at + length];
            if number == b"-0" || number.iter().any(|c| b".eE".contains(c)) {
                return false;
            }
            at += length;
            continue;
        }
        at += 1;
    }
    true
}

/// Builds the value while refusing what a plain parse lets through: a second equal key and nesting
/// past 32.
struct Strict {
    depth: usize,
}

impl<'de> DeserializeSeed<'de> for Strict {
    type Value = Value;
    fn deserialize<D: serde::Deserializer<'de>>(self, d: D) -> Result<Value, D::Error> {
        d.deserialize_any(self)
    }
}

impl Strict {
    fn inside<E: Error>(&self) -> Result<usize, E> {
        if self.depth < MAX_DEPTH { Ok(self.depth + 1) } else { Err(E::custom("too deep")) }
    }
}

impl<'de> Visitor<'de> for Strict {
    type Value = Value;
    fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        f.write_str("strict JSON")
    }
    fn visit_bool<E>(self, v: bool) -> Result<Value, E> {
        Ok(Value::Bool(v))
    }
    fn visit_i64<E>(self, v: i64) -> Result<Value, E> {
        Ok(v.into())
    }
    fn visit_u64<E>(self, v: u64) -> Result<Value, E> {
        Ok(v.into())
    }
    // Only an integer too long for 64 bits gets here: `spelled_as_integers` refused the rest
    fn visit_f64<E>(self, v: f64) -> Result<Value, E> {
        Ok(v.into())
    }
    fn visit_str<E>(self, v: &str) -> Result<Value, E> {
        Ok(v.into())
    }
    fn visit_unit<E>(self) -> Result<Value, E> {
        Ok(Value::Null)
    }
    fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Value, A::Error> {
        let depth = self.inside()?;
        let mut all = Vec::new();
        while let Some(v) = seq.next_element_seed(Strict { depth })? {
            all.push(v);
        }
        Ok(Value::Array(all))
    }
    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Value, A::Error> {
        let depth = self.inside()?;
        let mut all = Map::new();
        while let Some(key) = map.next_key::<String>()? {
            if all.contains_key(&key) {
                return Err(A::Error::custom("duplicate key"));
            }
            let value = map.next_value_seed(Strict { depth })?;
            all.insert(key, value);
        }
        Ok(Value::Object(all))
    }
}

/// The top-level object of `bytes`, read the same way on every platform.
pub fn strict_object(bytes: &[u8]) -> Option<Map<String, Value>> {
    if bytes.starts_with(&[0xEF, 0xBB, 0xBF]) || bytes.contains(&0) || !spelled_as_integers(bytes) {
        return None;
    }
    let mut de = serde_json::Deserializer::from_str(std::str::from_utf8(bytes).ok()?);
    let value = Strict { depth: 0 }.deserialize(&mut de).ok()?;
    de.end().ok()?;
    match value {
        Value::Object(map) => Some(map),
        _ => None,
    }
}

/// An integer, also where a tool of this computer wrote `1.0`; a strict read holds no such number.
fn integer(value: Option<&Value>) -> Option<i64> {
    let v = value?;
    let n = v.as_i64().or_else(|| v.as_f64().filter(|f| f.fract() == 0.0 && f.abs() <= MAX_INTEGER as f64).map(|f| f as i64))?;
    (-MAX_INTEGER..=MAX_INTEGER).contains(&n).then_some(n)
}

// ---------------- Text ----------------

/// For names and addresses that are shown: no control characters, and none of the bidirectional
/// marks that can reorder what is read. Joiners stay, so emoji survive.
pub fn displayable(text: &str, limit: usize) -> String {
    text.chars()
        .filter(|&c| !c.is_control() && !matches!(c, '\u{061C}' | '\u{200E}' | '\u{200F}' | '\u{2028}'..='\u{202E}' | '\u{2066}'..='\u{2069}' | '\u{FEFF}'))
        .take(limit)
        .collect()
}

const RESERVED: [&str; 6] = ["claude-", "codex-", "commandcode-", "antigravity-", "remote-", "escouade-"];

/// Lowercase ASCII words joined by single hyphens. A slug becomes part of a path, and arrives from
/// a file.
pub fn is_safe_slug(slug: &str) -> bool {
    slug.len() <= MAX_SLUG
        && slug.split('-').all(|word| !word.is_empty() && word.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit()))
        && slug != "default"
        && !RESERVED.iter().any(|p| slug.starts_with(p))
}

/// The plain letters of a lowercase Latin one with a mark.
fn latin(c: char) -> Option<&'static str> {
    const TABLE: [(&str, &str); 26] = [
        ("àáâãäåāăą", "a"), ("çćĉċč", "c"), ("ďđð", "d"), ("èéêëēĕėęě", "e"), ("ĝğġģ", "g"), ("ĥħ", "h"),
        ("ìíîïĩīĭįı", "i"), ("ĵ", "j"), ("ķ", "k"), ("ĺļľŀł", "l"), ("ñńņňŋ", "n"), ("òóôõöøōŏő", "o"),
        ("ŕŗř", "r"), ("śŝşšș", "s"), ("ţťŧț", "t"), ("ùúûüũūŭůűų", "u"), ("ŵ", "w"), ("ýÿŷ", "y"), ("źżž", "z"),
        ("æ", "ae"), ("œ", "oe"), ("ß", "ss"), ("þ", "th"), ("ĳ", "ij"), ("ƒ", "f"), ("ſ", "s"),
    ];
    TABLE.iter().find(|(from, _)| from.contains(c)).map(|(_, to)| *to)
}

/// A folder name as the file may carry it, or "" when nothing of it survives.
pub fn portable_slug(raw: &str) -> String {
    let mut folded = String::new();
    // Lowercased first: `İ` becomes `i` and a combining dot, which goes with the other marks
    for c in raw.chars().flat_map(char::to_lowercase).filter(|c| !matches!(c, '\u{0300}'..='\u{036F}')) {
        match latin(c) {
            Some(plain) => folded.push_str(plain),
            None => folded.push(c),
        }
    }
    let mut slug = folded.split(|c: char| !c.is_ascii_alphanumeric()).filter(|w| !w.is_empty()).collect::<Vec<_>>().join("-");
    while let Some(prefix) = RESERVED.iter().find(|p| slug.starts_with(*p)) {
        slug.drain(..prefix.len());
    }
    let slug = trimmed(&slug, MAX_SLUG);
    if is_safe_slug(&slug) { slug } else { String::new() }
}

/// `slug` cut to `length` with no hyphen left at either end. ASCII only.
pub fn trimmed(slug: &str, length: usize) -> String {
    slug[..slug.len().min(length)].trim_matches('-').to_string()
}

// ---------------- Code ----------------

/// 32 characters, none of 0 O 1 I: 100 bits over 20 of them.
const ALPHABET: &[u8; 32] = b"23456789ABCDEFGHJKLMNPQRSTUVWXYZ";
const CODE_LENGTH: usize = 20;

fn random<const N: usize>() -> Result<[u8; N], Failure> {
    let mut bytes = [0u8; N];
    SystemRandom::new().fill(&mut bytes).map_err(|_| Failure::Damaged)?;
    Ok(bytes)
}

/// 16 random bytes, for a temporary file's name.
pub fn random_name() -> Option<[u8; 16]> {
    random().ok()
}

pub fn make_code() -> Result<String, Failure> {
    // 256 divides by 32, so the mask leaves every character equally likely
    Ok(random::<CODE_LENGTH>()?.iter().map(|b| ALPHABET[(b & 31) as usize] as char).collect())
}

pub fn display_code(code: &str) -> String {
    code.as_bytes().chunks(5).map(|c| String::from_utf8_lossy(c)).collect::<Vec<_>>().join("-")
}

pub fn normalize_code(typed: &str) -> String {
    typed.to_uppercase().chars().filter(|c| !c.is_whitespace() && *c != '-').collect()
}

fn is_complete_code(typed: &str) -> bool {
    let code = normalize_code(typed);
    code.len() == CODE_LENGTH && code.bytes().all(|b| ALPHABET.contains(&b))
}

// ---------------- Seal and open ----------------

fn b64() -> base64::engine::general_purpose::GeneralPurpose {
    base64::engine::general_purpose::STANDARD
}

/// Canonical and padded only: one spelling for one run of bytes.
fn decode(value: Option<&Value>) -> Option<Vec<u8>> {
    let text = value?.as_str()?;
    let bytes = b64().decode(text).ok()?;
    (b64().encode(&bytes) == text).then_some(bytes)
}

fn key(code: &str, salt: &[u8], iterations: u32) -> Result<aead::LessSafeKey, Failure> {
    let mut key = [0u8; 32];
    let rounds = std::num::NonZeroU32::new(iterations).ok_or(Failure::Damaged)?;
    pbkdf2::derive(pbkdf2::PBKDF2_HMAC_SHA256, rounds, salt, normalize_code(code).as_bytes(), &mut key);
    aead::UnboundKey::new(&aead::AES_256_GCM, &key).map(aead::LessSafeKey::new).map_err(|_| Failure::Damaged)
}

fn encrypt(mut data: Vec<u8>, code: &str, salt: [u8; 16], nonce: [u8; 12], iterations: u32) -> Result<Vec<u8>, Failure> {
    key(code, &salt, iterations)?
        .seal_in_place_append_tag(aead::Nonce::assume_unique_for_key(nonce), aead::Aad::from(ADDITIONAL), &mut data)
        .map_err(|_| Failure::Damaged)?;
    Ok(json!({
        "format": FORMAT, "version": VERSION,
        "kdf": { "name": KDF, "iterations": iterations, "salt": b64().encode(salt) },
        "cipher": CIPHER, "nonce": b64().encode(nonce), "data": b64().encode(data),
    }).to_string().into_bytes())
}

fn plaintext(accounts: &[Account], created: &str) -> Vec<u8> {
    let list: Vec<Value> = accounts.iter().map(|a| json!({
        "provider": a.provider, "label": a.label, "slug": a.slug, "credentials": a.credentials, "profile": a.profile,
    })).collect();
    json!({ "created": created, "accounts": list }).to_string().into_bytes()
}

pub fn seal(accounts: &[Account], code: &str, created: &str) -> Result<Vec<u8>, Failure> {
    if accounts.len() > MAX_ACCOUNTS {
        return Err(Failure::TooLarge);
    }
    let file = encrypt(plaintext(accounts, created), code, random()?, random()?, ITERATIONS)?;
    if file.len() > MAX_FILE { Err(Failure::TooLarge) } else { Ok(file) }
}

/// Rounds, salt, nonce and sealed bytes.
type Parts = (u32, Vec<u8>, [u8; 12], Vec<u8>);

/// Everything that can be refused without the code is refused before the key is derived.
fn decrypt(file: &[u8], code: &str) -> Result<Vec<u8>, Failure> {
    if file.len() > MAX_FILE {
        return Err(Failure::TooLarge);
    }
    let root = strict_object(file).ok_or(Failure::Damaged)?;
    let declared = integer(root.get("version"));
    if root.get("format").and_then(Value::as_str) != Some(FORMAT) || declared.is_none() {
        return Err(Failure::Damaged);
    }
    if declared != Some(VERSION) {
        return Err(Failure::UnknownVersion);
    }
    let parts = || -> Option<Parts> {
        let kdf = root.get("kdf")?.as_object()?;
        let count = integer(kdf.get("iterations")).filter(|n| ITERATION_RANGE.contains(n))?;
        let salt = decode(kdf.get("salt")).filter(|s| s.len() == 16)?;
        let nonce = decode(root.get("nonce"))?.try_into().ok()?;
        let sealed = decode(root.get("data")).filter(|d| d.len() >= 16)?;
        let named = kdf.get("name")?.as_str()? == KDF && root.get("cipher")?.as_str()? == CIPHER;
        (named && is_complete_code(code)).then_some((count as u32, salt, nonce, sealed))
    };
    let (count, salt, nonce, mut sealed) = parts().ok_or(Failure::Damaged)?;
    let length = key(code, &salt, count)?
        .open_in_place(aead::Nonce::assume_unique_for_key(nonce), aead::Aad::from(ADDITIONAL), &mut sealed)
        .map_err(|_| Failure::Damaged)?
        .len();
    sealed.truncate(length);
    Ok(sealed)
}

/// A real time written `YYYY-MM-DDTHH:MM:SSZ`.
fn is_utc_time(text: &str) -> bool {
    text.len() == 20 && text.ends_with('Z') && is_rfc3339(text)
}

/// `YYYY-MM-DDTHH:MM:SS`, an optional fraction of at most nine digits, `Z` or `±HH:MM`, and a date
/// and time that exist.
fn is_rfc3339(text: &str) -> bool {
    let b = text.as_bytes();
    let shaped = |from: usize, shape: &[u8]| b.len() >= from + shape.len()
        && shape.iter().zip(&b[from..]).all(|(&s, &c)| if s == b'0' { c.is_ascii_digit() } else { c == s });
    if !shaped(0, b"0000-00-00T00:00:00") {
        return false;
    }
    let mut at = 19;
    if b.get(at) == Some(&b'.') {
        let digits = b[at + 1..].iter().take_while(|c| c.is_ascii_digit()).count();
        if !(1..=9).contains(&digits) {
            return false;
        }
        at += 1 + digits;
    }
    let zone = match &b[at..] {
        b"Z" => true,
        [b'+' | b'-', ..] => b.len() == at + 6 && shaped(at + 1, b"00:00"),
        _ => false,
    };
    // Seconds stop at 59: the parser alone would take a leap second
    zone && b[17] < b'6' && chrono::DateTime::parse_from_rfc3339(text).is_ok()
}

/// The shape only. Whether each account's contents can be used here is the importer's to judge.
fn accounts_in(plaintext: &[u8]) -> Option<Vec<Account>> {
    let root = strict_object(plaintext)?;
    root.get("created")?.as_str().filter(|t| is_utc_time(t))?;
    let list = root.get("accounts")?.as_array().filter(|l| l.len() <= MAX_ACCOUNTS)?;
    list.iter().map(|entry| {
        let text = |key: &str| entry.get(key)?.as_str().map(String::from);
        let profile = match entry.get("profile")? {
            Value::Null => None,
            Value::Object(o) => {
                if Value::Object(o.clone()).to_string().len() > MAX_CREDENTIAL {
                    return None;
                }
                Some(o.clone())
            }
            _ => return None,
        };
        Some(Account {
            provider: text("provider")?,
            label: text("label").filter(|l| l.chars().count() <= MAX_LABEL)?,
            slug: text("slug")?,
            credentials: text("credentials").filter(|c| c.len() <= MAX_CREDENTIAL)?,
            profile,
        })
    }).collect()
}

pub fn open(file: &[u8], code: &str) -> Result<Vec<Account>, Failure> {
    accounts_in(&decrypt(file, code)?).ok_or(Failure::Damaged)
}

// ---------------- Judging contents ----------------

/// Printable ASCII, not empty.
fn is_token(text: &str, max: usize) -> bool {
    !text.is_empty() && text.len() <= max && text.bytes().all(|b| (0x20..=0x7E).contains(&b))
}

/// Only the sign-in, and of it only the fields Claude Code writes: the same file can hold MCP
/// servers' tokens, which stay where they are. An aged-out access token is not "expired".
pub fn claude_credentials(root: &Map<String, Value>, now_ms: u64) -> Result<String, Problem> {
    let oauth = root.get("claudeAiOauth").and_then(Value::as_object).ok_or(Problem::NoSubscription)?;
    let text = |key: &str| oauth.get(key).and_then(Value::as_str).ok_or(Problem::Malformed);
    let (access, refresh) = (text("accessToken")?, text("refreshToken")?);
    if access.is_empty() || refresh.is_empty() {
        return Err(Problem::SignedOut);
    }
    let expires = integer(oauth.get("expiresAt")).filter(|&n| n >= 0).ok_or(Problem::Malformed)?;
    if !is_token(access, 8192) || !is_token(refresh, 8192) {
        return Err(Problem::Malformed);
    }
    let mut kept = json!({ "accessToken": access, "refreshToken": refresh, "expiresAt": expires });
    let given = |key: &str| oauth.get(key).filter(|v| !v.is_null());
    let mut ends = None;
    if let Some(v) = given("refreshTokenExpiresAt") {
        ends = Some(integer(Some(v)).ok_or(Problem::Malformed)?);
        kept["refreshTokenExpiresAt"] = ends.into();
    }
    if let Some(v) = given("scopes") {
        let scopes = v.as_array()
            .filter(|s| s.len() <= 50 && s.iter().all(|s| s.as_str().is_some_and(|s| is_token(s, 200))))
            .ok_or(Problem::Malformed)?;
        kept["scopes"] = scopes.clone().into();
    }
    for key in ["subscriptionType", "rateLimitTier", "clientId"] {
        if let Some(v) = given(key) {
            kept[key] = v.as_str().filter(|s| is_token(s, 200)).ok_or(Problem::Malformed)?.into();
        }
    }
    if ends.is_some_and(|end| end <= now_ms as i64) {
        return Err(Problem::Expired);
    }
    Ok(json!({ "claudeAiOauth": kept }).to_string())
}

/// The claims of a three-part JWT whose middle is a JSON object.
fn claims(token: &str) -> Option<Map<String, Value>> {
    let parts: Vec<&str> = token.split('.').collect();
    if parts.len() != 3 || parts.iter().any(|p| p.is_empty()) {
        return None;
    }
    let payload = parts[1].trim_end_matches('=').replace('+', "-").replace('/', "_");
    let bytes = base64::engine::general_purpose::URL_SAFE_NO_PAD.decode(payload).ok()?;
    serde_json::from_slice(&bytes).ok()
}

/// The ChatGPT account and address an `auth.json` is signed in to.
pub fn codex_who(root: &Map<String, Value>) -> Option<(String, Option<String>)> {
    let tokens = root.get("tokens")?;
    let account = tokens.get("account_id")?.as_str().filter(|a| !a.is_empty())?;
    let email = tokens.get("id_token").and_then(Value::as_str).and_then(claims)
        .and_then(|c| c.get("email")?.as_str().map(String::from)).filter(|e| !e.is_empty());
    Some((account.to_string(), email))
}

/// `auth.json` rebuilt from the ChatGPT sign-in alone, so an API key or anything unknown stays
/// behind.
pub fn codex_credentials(root: &Map<String, Value>) -> Result<String, Problem> {
    let mode = match root.get("auth_mode") {
        None | Some(Value::Null) => None,
        Some(Value::String(mode)) => Some(mode.as_str()),
        Some(_) => return Err(Problem::Malformed),
    };
    match mode {
        Some("apikey") => return Err(Problem::ApiKey),
        None | Some("chatgpt") => {}
        Some(_) => return Err(Problem::Malformed),
    }
    let Some(tokens) = root.get("tokens").and_then(Value::as_object) else {
        let key = root.get("OPENAI_API_KEY").and_then(Value::as_str).is_some_and(|k| !k.is_empty());
        return Err(if key { Problem::ApiKey } else { Problem::Malformed });
    };
    let mut kept = Map::new();
    for key in ["id_token", "access_token", "refresh_token", "account_id"] {
        let value = tokens.get(key).and_then(Value::as_str).ok_or(Problem::Malformed)?;
        if value.is_empty() {
            return Err(Problem::SignedOut);
        }
        if !is_token(value, if key == "account_id" { 200 } else { 16_384 }) {
            return Err(Problem::Malformed);
        }
        kept.insert(key.into(), value.into());
    }
    // Codex reads the claims as it loads the file
    if kept["id_token"].as_str().and_then(claims).is_none() {
        return Err(Problem::Malformed);
    }
    let mut file = json!({ "auth_mode": "chatgpt", "tokens": kept });
    if let Some(when) = root.get("last_refresh").and_then(Value::as_str).filter(|t| is_rfc3339(t)) {
        file["last_refresh"] = when.into();
    }
    Ok(file.to_string())
}

/// Of `oauthAccount`, what names the account and what Claude Code needs to use it. None without
/// the account's id. Anything else that does not fit is left out.
pub fn allowed_account(account: &Map<String, Value>) -> Option<Map<String, Value>> {
    const LIMITS: [(&str, usize); 9] = [
        ("accountUuid", 64), ("organizationUuid", 64), ("emailAddress", MAX_ADDRESS), ("displayName", 200),
        ("organizationName", 200), ("organizationRole", 64), ("workspaceRole", 64), ("organizationType", 64),
        ("planDisplayName", 64),
    ];
    let kept: Map<String, Value> = LIMITS.iter().filter_map(|&(key, limit)| {
        let value = account.get(key)?.as_str()?;
        (!value.is_empty() && displayable(value, limit) == value).then(|| (key.to_string(), value.into()))
    }).collect();
    kept.contains_key("accountUuid").then_some(kept)
}

#[cfg(test)]
mod tests {
    use super::*;

    pub(crate) fn vectors() -> Value {
        serde_json::from_str(include_str!("../../../account-transfer-v1-vectors.json")).unwrap()
    }

    fn text<'a>(v: &'a Value, key: &str) -> &'a str {
        v[key].as_str().unwrap_or_else(|| panic!("{key}"))
    }

    #[test]
    fn the_vector_opens_and_seals_to_the_same_bytes() {
        let v = vectors();
        let code = text(&v, "code");
        for typed in [code, text(&v, "codeAsShown"), text(&v, "codeAsTyped")] {
            assert_eq!(normalize_code(typed), code);
        }
        assert_eq!(display_code(code), text(&v, "codeAsShown"));
        let salt: [u8; 16] = decode(Some(&v["salt"])).unwrap().try_into().unwrap();
        let nonce: [u8; 12] = decode(Some(&v["nonce"])).unwrap().try_into().unwrap();
        let mut derived = [0u8; 32];
        pbkdf2::derive(pbkdf2::PBKDF2_HMAC_SHA256, std::num::NonZeroU32::new(600_000).unwrap(), &salt, code.as_bytes(), &mut derived);
        assert_eq!(derived.iter().map(|b| format!("{b:02x}")).collect::<String>(), text(&v, "key"));

        let file = v["file"].to_string();
        let accounts = open(file.as_bytes(), text(&v, "codeAsTyped")).unwrap();
        assert_eq!(decrypt(file.as_bytes(), code).unwrap(), text(&v, "plaintext").as_bytes());
        let created = strict_object(text(&v, "plaintext").as_bytes()).unwrap()["created"].clone();
        let again = plaintext(&accounts, created.as_str().unwrap());
        assert_eq!(String::from_utf8(again.clone()).unwrap(), text(&v, "plaintext"));
        let sealed = encrypt(again, code, salt, nonce, 600_000).unwrap();
        assert_eq!(serde_json::from_slice::<Value>(&sealed).unwrap(), v["file"]);
        assert!(!String::from_utf8(sealed).unwrap().contains("\\/"));
    }

    #[test]
    fn the_negative_and_accepted_vectors_get_their_answers() {
        let v = vectors();
        for case in v["negative"].as_array().unwrap() {
            let expected = match text(case, "error") {
                "wrongCodeOrDamaged" => Failure::Damaged,
                "unknownVersion" => Failure::UnknownVersion,
                "tooLarge" => Failure::TooLarge,
                other => panic!("{other}"),
            };
            assert_eq!(open(text(case, "fileText").as_bytes(), text(case, "code")).err(), Some(expected), "{}", case["name"]);
        }
        for case in v["accepted"].as_array().unwrap() {
            assert!(open(text(case, "fileText").as_bytes(), text(case, "code")).is_ok(), "{}", case["name"]);
        }
        assert_eq!(open(&vec![b' '; MAX_FILE + 1], "x").err(), Some(Failure::TooLarge));
    }

    #[test]
    fn the_slug_profile_and_display_vectors() {
        let v = vectors();
        for slug in v["hostileSlugs"].as_array().unwrap() {
            assert!(!is_safe_slug(slug.as_str().unwrap()), "{slug}");
        }
        for slug in v["safeSlugs"].as_array().unwrap() {
            assert!(is_safe_slug(slug.as_str().unwrap()), "{slug}");
        }
        for case in v["foldedSlugs"].as_array().unwrap() {
            assert_eq!(portable_slug(text(case, "raw")), text(case, "slug"), "{}", case["raw"]);
        }
        for case in v["displayed"].as_array().unwrap() {
            assert_eq!(displayable(text(case, "raw"), 200), text(case, "shown"));
        }
        for case in v["profiles"].as_array().unwrap() {
            let raw = case["raw"].as_object().cloned()
                .unwrap_or_else(|| serde_json::from_str(text(case, "raw")).unwrap());
            assert_eq!(allowed_account(&raw), case["kept"].as_object().cloned(), "{}", case["name"]);
        }
    }

    #[test]
    fn strict_reading_refuses_what_a_plain_parse_takes() {
        let deep = |n: usize| format!("{{\"a\":{}{}}}", "[".repeat(n - 1), "]".repeat(n - 1));
        assert!(strict_object(deep(32).as_bytes()).is_some());
        assert!(strict_object(deep(33).as_bytes()).is_none());
        assert!(strict_object(deep(100_000).as_bytes()).is_none());
        for bad in [r#"{"a":-0}"#, r#"{"a":1.0}"#, r#"{"a":1e3}"#, r#"{"a":1E3}"#, r#"{"a":[-0]}"#,
                    r#"{"a":1,"a":2}"#, r#"{"a":1,}"#, r#"{"a":"\ud800"}"#, r#"{"a":"\udc00"}"#, r#"{"\ud800":1}"#, r#"[]"#, r#"{}x"#,
                    "{\"a\":\"\u{0}\"}"] {
            assert!(strict_object(bad.as_bytes()).is_none(), "{bad}");
        }
        assert!(strict_object(br#"{"a":9007199254740992,"b":-9007199254740992,"c":"\ud83d\ude00"}"#).is_some());
        // Only where an integer is expected is its size limited
        let large = strict_object(br#"{"a":9007199254740993,"b":-9223372036854775809,"c":184467440737095516160,"d":"1.5 -0 \" 2e3"}"#).unwrap();
        assert_eq!((integer(large.get("a")), integer(large.get("b")), integer(large.get("c"))), (None, None, None));
        assert!(strict_object(b"{\"a\":\"\xff\"}").is_none());
    }

    #[test]
    fn times_are_real_ones() {
        assert!(is_utc_time("2026-12-25T12:00:00Z"));
        for bad in ["2026-02-30T12:00:00Z", "2026-13-01T00:00:00Z", "2026-12-25T24:00:00Z", "2026-12-25T12:00:00+00:00",
                    "2026-12-25 12:00:00Z", "2026-12-25T12:00:00.5Z",
                    "2026-12-31T23:59:60Z", "2026-12-25T12:00:00Z\n"] {
            assert!(!is_utc_time(bad), "{bad}");
        }
        assert!(is_rfc3339("2026-12-25T12:00:00.123456789+03:00"));
        for bad in ["2026-12-25T12:00:00.Z", "2026-12-25T12:00:00.1234567890Z", "2026-12-25T12:00:00+0300", "2026-02-29T00:00:00Z", "2026-12-25T12:00:00+24:00", "2026-12-25T12:00:00+03:60", "2026-12-25t12:00:00z"] {
            assert!(!is_rfc3339(bad), "{bad}");
        }
    }

    #[test]
    fn codes_come_from_the_alphabet_and_round_trip() {
        let a = make_code().unwrap();
        assert!(is_complete_code(&a) && is_complete_code(&display_code(&a).to_lowercase()));
        assert_ne!(a, make_code().unwrap());
        let account = Account { provider: "codex".into(), label: "İş".into(), slug: "work".into(), credentials: "{}".into(), profile: None };
        let file = seal(std::slice::from_ref(&account), &a, "2026-12-25T12:00:00Z").unwrap();
        assert!(open(&file, &display_code(&a)).unwrap() == vec![account.clone()]);
        assert_ne!(file, seal(&[account], &a, "2026-12-25T12:00:00Z").unwrap(), "new salt and nonce");
    }

    /// Any bytes at all get an answer, not a panic.
    #[test]
    fn mutated_files_are_only_ever_refused() {
        let v = vectors();
        let plain = text(&v, "plaintext").as_bytes().to_vec();
        let file = v["file"].to_string().into_bytes();
        let mut seed = 0x9E37_79B9_7F4A_7C15u64;
        let mut next = move |n: usize| {
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            (seed % n.max(1) as u64) as usize
        };
        for round in 0..20_000 {
            let mut bytes = if round % 2 == 0 { plain.clone() } else { file.clone() };
            for _ in 0..=next(6) {
                if bytes.is_empty() {
                    break;
                }
                let at = next(bytes.len());
                match next(5) {
                    0 => bytes[at] = next(256) as u8,
                    1 => bytes.insert(at, b"{}[]\",:.-e\\u0"[next(13)]),
                    2 => { bytes.remove(at); }
                    3 => bytes.truncate(at.max(1)),
                    _ => { let copy = bytes[at..(at + next(40)).min(bytes.len())].to_vec(); bytes.splice(at..at, copy); }
                }
            }
            let _ = accounts_in(&bytes);
            if let Some(object) = strict_object(&bytes) {
                let _ = (claude_credentials(&object, 0), codex_credentials(&object), allowed_account(&object));
            }
            // A wrong-length code stops before the slow derivation, after all the parsing
            let _ = open(&bytes, "short");
        }
    }
}
