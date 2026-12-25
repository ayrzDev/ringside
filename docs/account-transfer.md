# Account transfer (`.ringside`), version 1

Moves Claude and Codex sign-ins between computers. Vectors:
[`account-transfer-v1-vectors.json`](../account-transfer-v1-vectors.json). Every
value in them is made up. Mac code: `Sources/Model/AccountTransfer.swift`,
`StrictJSON.swift`, `Sources/Providers/AccountTransferStore.swift`,
`TransferKeychain.swift`.

Anyone holding both the file and its code can use the accounts.

## Strict JSON

Applies to the file, to the plaintext and, on import, to each `credentials` text:

- UTF-8 without a byte order mark, no NUL bytes; the top level is an object.
- No duplicate key in any object (compared after unescaping, code unit by code
  unit). No trailing commas.
- Nesting at most 32 deep, counting the top-level object as level 1 and every
  object or array inside it as one more: 32 is accepted, 33 refused.
- No number with a fraction or exponent, anywhere. Where an integer is expected,
  `true`, `1.0` and `6e5` are refused, and so is a value outside -2^53 to 2^53
  (compare as an integer: 2^53+1 is not 2^53).
- The literal `-0` is refused, anywhere.
- No unpaired surrogate escape such as `\ud800`.
- Unknown keys are ignored.

"Compact" means no insignificant whitespace, `/` not escaped, non-ASCII written
as UTF-8 (not `\u` escapes). The Mac also sorts keys; readers do not rely on it.

## File

```json
{"format":"ringside-accounts","version":1,
 "kdf":{"name":"PBKDF2-HMAC-SHA256","iterations":600000,"salt":"<b64, 16 bytes>"},
 "cipher":"AES-256-GCM","nonce":"<b64, 12 bytes>",
 "data":"<b64: ciphertext followed by the 16-byte tag>"}
```

- All fields are required. At most 1,048,576 bytes.
- Base64 is canonical: standard alphabet, padded, zero spare bits, no whitespace
  (decoding and encoding again gives the same text).
- AES-256-GCM additional data: the UTF-8 bytes of `ringside-accounts/1`.
- Key: PBKDF2-HMAC-SHA256 over the UTF-8 bytes of the normalised code (20 ASCII
  characters, no hyphens), 32 bytes.
- Salt and nonce are new and random for every file.

## Code

20 characters drawn uniformly, with a cryptographic generator, from
`23456789ABCDEFGHJKLMNPQRSTUVWXYZ` (no `0 O 1 I`). Shown as four groups of five
joined by `-`, not selectable. On entry: uppercase, drop whitespace and hyphens.
It is never written to the file, disk, preferences or logs. A clipboard copy is
marked concealed and transient and stays on this computer (no cloud or Universal
Clipboard).

## Reader order

1. More than 1,048,576 bytes: refuse ("too large"), without reading the rest.
2. Not strict JSON, `format` differs, or `version` is not an integer: "wrong code
   or damaged".
3. `version` other than 1: its own message (update the app).
4. `kdf.name` or `cipher` differ; `iterations` outside 100,000 to 5,000,000;
   salt, nonce, data or code of the wrong length or alphabet; authentication
   fails: all "wrong code or damaged". All but the last happen before the key is
   derived.
5. The plaintext breaks a file rule below: "wrong code or damaged".

## Plaintext

```json
{"created":"2026-12-25T12:00:00Z",
 "accounts":[{"provider":"claude","label":"","slug":"","credentials":"<string>","profile":{}}]}
```

These refuse the **whole file**:

- `created` missing or not a real RFC 3339 UTC time written exactly
  `YYYY-MM-DDTHH:MM:SSZ`: ASCII digits, nothing before or after (a trailing
  newline refuses it), month 1-12, a day that month has, hour 0-23, minute and
  second 0-59.
- `accounts` missing, not an array of objects, or more than 64.
- In any account: `provider`, `label`, `slug` or `credentials` missing or not a
  string; `profile` missing, or neither an object nor `null`.
- `label` over 200 Unicode scalar values.
- `credentials` over 65,536 UTF-8 bytes; `profile` over 65,536 bytes compact.

Everything below refuses **one account** and leaves the others: an unknown
`provider`, a bad `slug`, bad `credentials` or `profile`, a sign-in too large for
the destination.

`label` is the nickname, or empty. Writers cut it to 200 scalars. Before showing
or storing a label or an address (cut to 254), remove control characters (Cc),
U+061C, U+200E, U+200F, U+2028–U+202E, U+2066–U+2069 and U+FEFF. Joiners stay.

## Claude: `credentials`

JSON text `{"claudeAiOauth":{…}}`, rebuilt by writer and reader from these fields
only. "Token" means printable ASCII (U+0020–U+007E), not empty.

| field | required | rule |
|---|---|---|
| `accessToken`, `refreshToken` | yes | token, at most 8192 bytes |
| `expiresAt` | yes | integer ms, not negative |
| `refreshTokenExpiresAt` | no | integer ms |
| `scopes` | no | at most 50 tokens of at most 200 bytes |
| `subscriptionType`, `rateLimitTier`, `clientId` | no | token, at most 200 bytes |

`null` is the same as absent. A wrong type or an over-limit value in any of these
refuses the account. Nothing else from the keychain item (`mcpOAuth` in
particular) leaves the computer.

"Expired" means it can no longer be renewed: `refreshTokenExpiresAt` has passed.
An aged-out access token is still exported. An empty token is "signed out".

## Claude: `profile`

The `oauthAccount` object from `.claude.json`, cut down by writer and reader to
these strings (limits in scalars, no characters from the display list above):

| field | limit |
|---|---|
| `accountUuid` (required) | 64 |
| `organizationUuid` | 64 |
| `emailAddress` | 254 |
| `displayName`, `organizationName` | 200 |
| `organizationRole`, `workspaceRole`, `organizationType`, `planDisplayName` | 64 |

Writers, and the "already signed in" check, take `oauthAccount` from
`<config folder>/.config.json` if that file exists (Claude Code prefers it), else
from `.claude.json`.

A missing or invalid `accountUuid` (or a `null` profile) refuses the account. Any
other field that does not fit is left out. Claude Code fetches the rest of the
profile itself.

## Codex: `credentials`

The text of an `auth.json` **rebuilt** by writer and reader:

```json
{"auth_mode":"chatgpt",
 "tokens":{"id_token":"…","access_token":"…","refresh_token":"…","account_id":"…"},
 "last_refresh":"2026-12-25T00:00:00Z"}
```

- `OPENAI_API_KEY` and every other key are dropped, at both levels.
- `auth_mode` in the source: `apikey` refuses the account ("API key sign-ins are
  not exported"); absent or `chatgpt` is accepted and written as `chatgpt`;
  anything else, a non-string included, is refused. No `tokens` but an API key is also "API key".
- All four tokens are required tokens: `account_id` at most 200 bytes, the others
  16,384. `id_token` is a three-part JWT with a JSON claims object; the address
  and identity come from it.
- `last_refresh` is optional: kept, as written, only if it is a real RFC 3339
  time `YYYY-MM-DDTHH:MM:SS[.1-9 digits](Z|±HH:MM)` with `T` and `Z` in capitals,
  the ranges of `created`, offset hours 0-23 and minutes 0-59. Anything else is
  left out (Codex refuses a whole file over an impossible time).
- `OPENAI_API_KEY` need not be present, even as `null`: `codex-cli 0.169.0`
  answers "Logged in using ChatGPT" to `codex login status` for such a file in a
  fresh `CODEX_HOME` with no `config.toml` (tried with made-up tokens and the
  network blocked).

`profile` is `null`; a reader ignores it if not.

## Slugs

Empty for the default folder. Otherwise `^[a-z0-9]+(-[a-z0-9]+)*$`, at most 64,
not `default`, and not beginning with `claude-`, `codex-`, `commandcode-`,
`antigravity-`, `remote-` or `escouade-`. A reader refuses that account for any other non-empty
slug. A writer folds its folder name: Latin diacritics to ASCII, lowercase, every
run of other characters to one `-`, strip those prefixes, cut to 64, trim `-`;
empty if the result is still not valid.

## Importing

Nothing signed in is replaced. An account already signed in (same
`accountUuid` + `organizationUuid`, or same Codex `account_id` + address) is
skipped. It goes to the default folder if that is free, else to `.claude-<slug>` /
`.codex-<slug>` in the home folder: the file's slug, else one folded from the
label or the address domain, else `imported`; then `-2`, `-3`… until nothing has
that name. Private folders and files, each written whole and never over an
existing one, except `.claude.json`, whose other keys are kept.

Do every check that can be known beforehand (size included) before the first
write. When a later step fails, undo only what this import did: put
`.claude.json` back (or delete it) **only if it still holds exactly the bytes
written**, otherwise leave it and say so; delete only files you created; remove a
folder you created only if empty, never recursively.

Half-written files are named `.<name>.ringside-tmp-<UUID>` (36 characters,
uppercase). An import removes leftovers of that shape from the home folder and
its `.claude*` / `.codex*` folders.

Ask the person to close Claude Code during an import.

## macOS

- **Claude** reads its keychain item first, then `.credentials.json`. The item is
  `Claude Code-credentials` for `~/.claude`, and
  `Claude Code-credentials-<first 8 hex of SHA-256 of the folder's absolute path>`
  for a `CLAUDE_CONFIG_DIR` folder; the account is `$USER`, or `claude-code-user`
  if that has characters outside `a-zA-Z0-9._-`. Ringside writes it with
  `/usr/bin/security -i`, the command on standard input, the secret quoted after
  `-w` with `\` and `"` escaped, and never updates an existing item.
- **Largest Claude credential:** the whole command is at most 4032 bytes. It is
  39 bytes, plus the service name (at most 32), plus the account name, plus the
  compact `claudeAiOauth` JSON counting every `"` and `\` twice. That last part
  may therefore be up to `3961 - (account name length)` bytes. A larger account
  is refused at preview.
- `oauthAccount` goes into `~/.claude.json` (default) or `<folder>/.claude.json`.
- The default folder is not free if it has a keychain item, a
  `.credentials.json`, a `.config.json` (Claude Code reads it in place of
  `.claude.json`), an API key, or links out of home.
- **Codex** reads `<CODEX_HOME>/auth.json`. The default folder is not free if it
  has that file, a `codex-auth` registry, or `cli_auth_credentials_store` set to
  `keyring`, `auto` or `ephemeral`.
- A named account is opened with `CLAUDE_CONFIG_DIR=<folder> claude`, or
  `CODEX_HOME=<folder> codex -c 'cli_auth_credentials_store="file"'`.

## Windows

Not built or tried yet; this is what the reader and writer have to do.

- Home is `%USERPROFILE%`. Claude: `%USERPROFILE%\.claude` with the account file
  beside it at `%USERPROFILE%\.claude.json`; a named account is
  `%USERPROFILE%\.claude-<slug>\` with `.claude.json` inside. Codex:
  `%USERPROFILE%\.codex\auth.json`, or `.codex-<slug>\auth.json`.
- **Claude's store is assumed to be `<folder>\.credentials.json`.** The Claude
  Code installed on the Mac also has a Windows Credential Manager backend, turned
  on by `CLAUDE_CODE_FORCE_WINDOWS_CREDMAN=1` or by
  `cachedGrowthBookFeatures.tengu_windows_credman: true` in the account file
  (`<folder>\.config.json` if it exists, else `.claude.json`). A reader must check
  both, for the default account file too, and refuse Claude accounts when either
  is set: a file written then may never be read.
- **The writer (export) must make the same check.** With the Credential Manager
  store on, `.credentials.json` may be missing or stale: list the Claude account
  as not exportable and say why.
- Permissions, in place of 0700 / 0600: an access list with inheritance off and
  full control for the current user only, set when the file or folder is created.
- Create without replacing: `CreateFileW` with `CREATE_NEW` for the temporary
  file, then `MoveFileExW` without `MOVEFILE_REPLACE_EXISTING`. Only
  `.claude.json` is replaced, after checking it is unchanged.
- The default folder is free only if it has no `.credentials.json` (or
  `auth.json`), no `.config.json`, no `primaryApiKey`, no `codex-auth` registry
  and no `cli_auth_credentials_store` of `keyring`, `auto` or `ephemeral`, and is
  not a reparse point leading out of the profile. A named folder is free only if
  nothing has that name (the file system ignores case; slugs are lowercase).
- Commands to open a named account. Command Prompt only (the quotes keep a space
  before `&&` out of the value):

  ```bat
  set "CLAUDE_CONFIG_DIR=<folder>" && claude
  set "CODEX_HOME=<folder>" && codex -c "cli_auth_credentials_store=\"file\""
  ```

  PowerShell (`<folder>` with any `'` doubled):

  ```powershell
  $env:CLAUDE_CONFIG_DIR='<folder>'; claude
  $env:CODEX_HOME='<folder>'; codex -c 'cli_auth_credentials_store="file"'
  ```

  Windows PowerShell 5.1 drops the inner quotes on the way to a program; Codex
  takes a `-c` value that is not valid TOML as a plain string, so it still reads
  `file`.

The exported file takes the permissions its folder gives any new file: it is
encrypted, and a list naming only the writer would keep it from being opened on
another PC from an NTFS drive. The private list above is for imported sign-ins.

## After a move

Refresh tokens rotate, so one sign-in used on two computers can sign one out.
**Do not sign out on the old computer:** `claude auth logout` and `codex logout`
revoke the refresh token at the server, which ends the moved sign-in too. Once
the account works on the new computer, stop using it on the old one and turn it
off in Ringside, which then neither renews it nor asks for its usage.

To remove the old copy, close Claude Code or Codex and delete it by hand, never
with a logout command. `<folder>` is `~/.claude` / `~/.codex` (on Windows
`%USERPROFILE%\.claude` / `.codex`), or the named one.

- macOS, Claude: `security delete-generic-password -s "<service>"` with the
  service named under macOS above, and `<folder>/.credentials.json` if present.
- Windows, Claude: `<folder>\.credentials.json`.
- Codex, both: `<folder>/auth.json`, and any copy of that account a `codex-auth`
  registry keeps as `<folder>/accounts/*.auth.json`.
