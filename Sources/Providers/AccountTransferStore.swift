import Foundation

/// The Mac's side of an account transfer: what can be taken from this computer,
/// and where what arrives is put. Nothing here logs, and no error carries a
/// value read from a sign-in.
struct AccountTransferStore {
    var home: URL = ClaudeProfile.homeDirectory
    var keychain: TransferKeychain = SystemTransferKeychain()
    var claudeSlugs: Set<String> = []
    var codexSlugs: Set<String> = []
    /// Whether the person told macOS no for this login and has not asked again.
    var isRefused: (ClaudeProfile) -> Bool = { _ in false }
    var now: () -> Date = Date.init

    private var fileManager: FileManager { .default }

    // MARK: - What is here

    struct Candidate: Identifiable {
        let id: String
        let provider: String
        let name: String
        let address: String?
        /// Nil when it cannot be exported, and then `problem` says why.
        let account: AccountTransfer.Account?
        let problem: String?
    }

    func candidates(nicknames: [String: String]) -> [Candidate] {
        claudeCandidates(nicknames) + codexCandidates(nicknames)
    }

    private func claudeProfiles() -> [ClaudeProfile] {
        ClaudeProfile.discover(home: home, configuredSlugs: claudeSlugs,
                               hasCredential: { keychain.exists(services: $0.keychainServices) })
    }

    private func credentialsFile(_ profile: ClaudeProfile) -> URL {
        profile.configDirectory.appendingPathComponent(".credentials.json")
    }

    private func isSignedIn(_ profile: ClaudeProfile) -> Bool {
        keychain.exists(services: profile.keychainServices) || exists(credentialsFile(profile))
    }

    private func accountObject(_ profile: ClaudeProfile) -> [String: Any]? {
        // Claude Code reads the older file in place of `.claude.json` where it exists.
        let legacy = profile.configDirectory.appendingPathComponent(".config.json")
        guard let data = try? Data(contentsOf: exists(legacy) ? legacy : profile.accountFileURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return root["oauthAccount"] as? [String: Any]
    }

    private func claudeCandidates(_ nicknames: [String: String]) -> [Candidate] {
        claudeProfiles().filter(isSignedIn).map { profile in
            let oauthAccount = accountObject(profile)
            func candidate(_ account: AccountTransfer.Account?, _ problem: String?) -> Candidate {
                Candidate(id: profile.id, provider: "claude",
                          name: Self.name(nicknames[profile.id] ?? profile.displayName),
                          address: Self.address(oauthAccount?["emailAddress"] as? String),
                          account: account, problem: problem)
            }
            if isRefused(profile) {
                return candidate(nil, L10n.t("Keychain access was refused. Allow it in Settings first."))
            }
            // Claude Code's own order: the keychain, then its plain file.
            let data = keychain.exists(services: profile.keychainServices)
                ? try? keychain.read(services: profile.keychainServices)
                : try? Data(contentsOf: credentialsFile(profile))
            guard let data else { return candidate(nil, L10n.t("The sign-in could not be read.")) }
            let credentials: Data
            do {
                credentials = try claudeCredentials(from: Self.lenientObject(data))
            } catch {
                return candidate(nil, error.localizedDescription)
            }
            guard let kept = oauthAccount.flatMap(Self.allowedAccount),
                  let profileData = try? AccountTransfer.json(kept)
            else { return candidate(nil, L10n.t("Claude Code has not recorded which account this is. Open it once.")) }
            return candidate(.init(provider: "claude", label: label(nicknames[profile.id]),
                                   slug: Self.portableSlug(profile.slug),
                                   credentials: String(decoding: credentials, as: UTF8.self),
                                   profile: profileData), nil)
        }
    }

    private func codexCandidates(_ nicknames: [String: String]) -> [Candidate] {
        CodexProfile.discover(home: home, configuredSlugs: codexSlugs).compactMap { profile in
            let data = try? Data(contentsOf: profile.authURL)
            guard data != nil || profile.isCodexAuth else { return nil }
            var address = profile.authAccount?.email
            func candidate(_ account: AccountTransfer.Account?, _ problem: String?) -> Candidate {
                Candidate(id: profile.id, provider: "codex",
                          name: Self.name(nicknames[profile.id] ?? profile.displayName),
                          address: Self.address(address), account: account, problem: problem)
            }
            // codex-auth keeps one auth.json: it belongs to the active account only.
            if profile.isCodexAuth, !profile.isCurrentlyActive {
                return candidate(nil, L10n.t("Switch to this account with codex-auth to export it."))
            }
            guard let data else { return candidate(nil, L10n.t("The sign-in could not be read.")) }
            address = CodexCredentials.account(from: profile.authURL)?.label ?? address
            let credentials: Data
            do {
                credentials = try codexCredentials(from: Self.lenientObject(data))
            } catch {
                return candidate(nil, error.localizedDescription)
            }
            return candidate(.init(provider: "codex", label: label(nicknames[profile.id]),
                                   slug: Self.portableSlug(profile.slug),
                                   credentials: String(decoding: credentials, as: UTF8.self),
                                   profile: nil), nil)
        }
    }

    private func label(_ nickname: String?) -> String {
        AccountTransfer.displayable(nickname ?? "", limit: AccountTransfer.maxLabelLength)
    }

    private static func name(_ text: String) -> String {
        AccountTransfer.displayable(text, limit: AccountTransfer.maxLabelLength)
    }

    private static func address(_ text: String?) -> String? {
        text.map { AccountTransfer.displayable($0, limit: AccountTransfer.maxAddressLength) }
    }

    /// This computer's own files, as their tools wrote them.
    private static func lenientObject(_ data: Data) throws -> [String: Any] {
        guard data.count <= AccountTransfer.maxCredentialBytes,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw Problem.malformed }
        return root
    }

    // MARK: - Judging contents

    enum Problem: Error, Equatable, LocalizedError {
        case signedOut, apiKey, noSubscription, expired, malformed, noIdentity, unsupported, unsafeName
        case tooLarge, alreadyPresent, noRoom, writeFailed, leftBehind

        var errorDescription: String? {
            switch self {
            case .signedOut: return L10n.t("Signed out. Sign in again first.")
            case .apiKey: return L10n.t("API key sign-ins are not exported.")
            case .noSubscription: return L10n.t("No subscription sign-in here.")
            case .expired: return L10n.t("This sign-in has expired. Sign in again first.")
            case .malformed: return L10n.t("This sign-in is not in a form Ringside knows.")
            case .noIdentity: return L10n.t("The file does not say which account this is.")
            case .unsupported: return L10n.t("This version of Ringside cannot import this kind of account.")
            case .unsafeName: return L10n.t("The file gives this account an unsafe folder name.")
            case .tooLarge: return L10n.t("This sign-in is too large for the Mac keychain.")
            case .leftBehind:
                return L10n.t("Could not save this account. Claude Code changed its settings meanwhile, so they were left as they are.")
            case .alreadyPresent: return L10n.t("Already signed in on this computer.")
            case .noRoom: return L10n.t("There is no free folder for this account.")
            case .writeFailed: return L10n.t("Could not save this account.")
            }
        }
    }

    /// Only the sign-in, and of it only the fields Claude Code writes: the same
    /// keychain item holds MCP servers' tokens, which stay where they are.
    ///
    /// An aged-out access token is not "expired": it lasts hours and the refresh
    /// token renews it wherever it is.
    func claudeCredentials(from root: [String: Any]) throws -> Data {
        guard let oauth = root["claudeAiOauth"] as? [String: Any] else { throw Problem.noSubscription }
        guard let access = oauth["accessToken"] as? String,
              let refresh = oauth["refreshToken"] as? String else { throw Problem.malformed }
        guard !access.isEmpty, !refresh.isEmpty else { throw Problem.signedOut }
        guard Self.isToken(access, max: 8192), Self.isToken(refresh, max: 8192),
              let expires = StrictJSON.integer(oauth["expiresAt"]), expires >= 0
        else { throw Problem.malformed }
        var kept: [String: Any] = ["accessToken": access, "refreshToken": refresh, "expiresAt": expires]

        /// Absent and null are the same; anything else must be what it says.
        func optional(_ key: String, _ valid: (Any) -> Any?) throws {
            guard let value = oauth[key], !(value is NSNull) else { return }
            guard let checked = valid(value) else { throw Problem.malformed }
            kept[key] = checked
        }
        try optional("refreshTokenExpiresAt") { StrictJSON.integer($0) }
        try optional("scopes") { value in
            (value as? [String]).flatMap { scopes in
                scopes.count <= 50 && scopes.allSatisfy { Self.isToken($0, max: 200) } ? scopes : nil
            }
        }
        for key in ["subscriptionType", "rateLimitTier", "clientId"] {
            try optional(key) { value in
                (value as? String).flatMap { Self.isToken($0, max: 200) ? $0 : nil }
            }
        }
        if let end = kept["refreshTokenExpiresAt"] as? Int, Double(end) <= now().timeIntervalSince1970 * 1000 {
            throw Problem.expired
        }
        return try AccountTransfer.json(["claudeAiOauth": kept])
    }

    /// Printable ASCII: `security` hands anything else back to Claude Code as hex.
    private static func isToken(_ text: String, max: Int) -> Bool {
        !text.isEmpty && text.utf8.count <= max && text.utf8.allSatisfy { (0x20...0x7E).contains($0) }
    }

    /// `auth.json` rebuilt from the ChatGPT sign-in alone, so an API key or
    /// anything this does not know of stays behind.
    func codexCredentials(from root: [String: Any]) throws -> Data {
        let declared = root["auth_mode"].flatMap { $0 is NSNull ? nil : $0 }
        let mode = declared as? String
        guard declared == nil || mode != nil else { throw Problem.malformed }
        if mode == "apikey" { throw Problem.apiKey }
        guard mode == nil || mode == "chatgpt" else { throw Problem.malformed }
        guard let tokens = root["tokens"] as? [String: Any] else {
            throw (root["OPENAI_API_KEY"] as? String)?.isEmpty == false ? Problem.apiKey : Problem.malformed
        }
        var kept: [String: Any] = [:]
        for key in ["id_token", "access_token", "refresh_token", "account_id"] {
            guard let value = tokens[key] as? String else { throw Problem.malformed }
            guard !value.isEmpty else { throw Problem.signedOut }
            guard Self.isToken(value, max: key == "account_id" ? 200 : 16_384) else { throw Problem.malformed }
            kept[key] = value
        }
        // Codex reads the claims as it loads the file.
        guard let identity = kept["id_token"] as? String, identity.split(separator: ".").count == 3,
              CodexCredentials.claims(inJWT: identity) != nil else { throw Problem.malformed }

        var file: [String: Any] = ["auth_mode": "chatgpt", "tokens": kept]
        if let refreshed = root["last_refresh"] as? String, StrictJSON.isTime(refreshed, utcSeconds: false) {
            file["last_refresh"] = refreshed
        }
        return try AccountTransfer.json(file)
    }

    /// Of `oauthAccount`, what names the account and what Claude Code needs to
    /// use it; it fetches the rest of the profile itself. Nil without the
    /// account's id. Anything else that does not fit is left out.
    static func allowedAccount(_ account: [String: Any]) -> [String: Any]? {
        let limits = ["accountUuid": 64, "organizationUuid": 64,
                      "emailAddress": AccountTransfer.maxAddressLength,
                      "displayName": 200, "organizationName": 200,
                      "organizationRole": 64, "workspaceRole": 64,
                      "organizationType": 64, "planDisplayName": 64]
        var kept: [String: Any] = [:]
        for (key, limit) in limits {
            guard let value = account[key] as? String, !value.isEmpty,
                  value.unicodeScalars.count <= limit,
                  AccountTransfer.displayable(value, limit: limit) == value else { continue }
            kept[key] = value
        }
        return kept["accountUuid"] == nil ? nil : kept
    }

    private static func identity(claude account: [String: Any]) -> String? {
        guard let uuid = account["accountUuid"] as? String, !uuid.isEmpty else { return nil }
        return AccountIdentity.make([uuid, account["organizationUuid"] as? String])
    }

    // MARK: - Names

    /// Provider names a folder slug may not begin with: the app strips them.
    /// `escouade-` is the slug of an Escouade account: two profiles with one id
    /// would trap the app.
    static let reservedPrefixes = ["claude-", "codex-", "commandcode-", "antigravity-", "remote-", "escouade-"]

    /// Lowercase ASCII words joined by single hyphens. A slug becomes part of a
    /// path and of a provider id, and arrives from a file.
    static func isSafeSlug(_ slug: String) -> Bool {
        slug.utf8.count <= AccountTransfer.maxSlugLength
            && slug.range(of: #"\A[a-z0-9]+(-[a-z0-9]+)*\z"#, options: .regularExpression) != nil
            && slug != "default"
            && !reservedPrefixes.contains { slug.hasPrefix($0) }
    }

    /// This computer's folder name as the file may carry it, or "" when nothing
    /// of it survives.
    static func portableSlug(_ raw: String?) -> String {
        let folded = (raw ?? "").applyingTransform(StringTransform("Latin-ASCII"), reverse: false) ?? ""
        var slug = folded.lowercased()
            .split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }
            .joined(separator: "-")
        while let prefix = reservedPrefixes.first(where: { slug.hasPrefix($0) }) {
            slug.removeFirst(prefix.count)
        }
        slug = trimmed(slug, to: AccountTransfer.maxSlugLength)
        return isSafeSlug(slug) ? slug : ""
    }

    private static func trimmed(_ slug: String, to length: Int) -> String {
        String(slug.prefix(length)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    // MARK: - What arrives

    struct Incoming: Identifiable {
        let id: Int
        let account: AccountTransfer.Account
        let address: String?
        let problem: Problem?
    }

    func preview(_ accounts: [AccountTransfer.Account]) -> [Incoming] {
        var seen = presentIdentities()
        return accounts.enumerated().map { index, account in
            var problem: Problem?
            var address: String?
            do {
                let parsed = try parse(account)
                address = Self.address(parsed.address)
                if !seen.insert(parsed.identity).inserted { problem = .alreadyPresent }
            } catch let error as Problem {
                problem = error
            } catch {
                problem = .malformed
            }
            return Incoming(id: index, account: account, address: address, problem: problem)
        }
    }

    private struct Parsed {
        let family: ProfileFamily
        let identity: String
        let address: String?
        let secret: Data
        let oauthAccount: [String: Any]?
    }

    private func parse(_ account: AccountTransfer.Account) throws -> Parsed {
        guard let family = ProfileFamily(rawValue: account.provider),
              family == .claude || family == .codex else { throw Problem.unsupported }
        guard account.slug.isEmpty || Self.isSafeSlug(account.slug) else { throw Problem.unsafeName }
        guard let root = StrictJSON.object(Data(account.credentials.utf8)) else { throw Problem.malformed }
        if family == .claude {
            let secret = try claudeCredentials(from: root)
            // Refused here, before anything is on disk.
            guard (try? SystemTransferKeychain.addCommand(service: SystemTransferKeychain.longestService,
                                                          account: Self.keychainAccount(),
                                                          secret: secret, path: nil)) != nil
            else { throw Problem.tooLarge }
            guard let profile = account.profile,
                  let object = StrictJSON.object(profile).flatMap(Self.allowedAccount),
                  let identity = Self.identity(claude: object) else { throw Problem.noIdentity }
            return Parsed(family: family, identity: "claude:" + identity,
                          address: object["emailAddress"] as? String, secret: secret, oauthAccount: object)
        }
        let secret = try codexCredentials(from: root)
        guard let identity = CodexCredentials.identity(of: secret) else { throw Problem.noIdentity }
        let tokens = root["tokens"] as? [String: Any]
        let email = (tokens?["id_token"] as? String).flatMap { CodexCredentials.claims(inJWT: $0)?["email"] as? String }
        return Parsed(family: family, identity: "codex:" + identity, address: email,
                      secret: secret, oauthAccount: nil)
    }

    private func presentIdentities() -> Set<String> {
        var found: Set<String> = []
        for profile in claudeProfiles() where isSignedIn(profile) {
            if let identity = accountObject(profile).flatMap(Self.identity(claude:)) {
                found.insert("claude:" + identity)
            }
        }
        var files = CodexProfile.discover(home: home, configuredSlugs: codexSlugs).map(\.authURL)
        // The accounts codex-auth holds beside the active one.
        let held = CodexProfile.default(home: home).configDirectory.appendingPathComponent("accounts")
        files += ((try? fileManager.contentsOfDirectory(atPath: held.path)) ?? [])
            .filter { $0.hasSuffix(".auth.json") }
            .map(held.appendingPathComponent)
        for file in files {
            if let identity = CodexCredentials.identity(at: file) { found.insert("codex:" + identity) }
        }
        return found
    }

    /// Writes one account and returns its provider id. Throws `Problem`.
    @discardableResult
    func write(_ account: AccountTransfer.Account) throws -> String {
        let parsed = try parse(account)
        removeLeftovers()
        guard !presentIdentities().contains(parsed.identity) else { throw Problem.alreadyPresent }
        do {
            if parsed.family == .claude { return try writeClaude(account, parsed) }
            return try writeCodex(account, parsed)
        } catch let error as Problem {
            throw error
        } catch {
            throw Problem.writeFailed
        }
    }

    private func writeClaude(_ account: AccountTransfer.Account, _ parsed: Parsed) throws -> String {
        var profile = ClaudeProfile.default(home: home)
        if !isFreeDefault(profile) {
            let slug = try freeSlug(account, parsed, taken: Set(claudeProfiles().map(\.id))) { slug in
                let candidate = ClaudeProfile(slug: slug,
                                              configDirectory: ProfileFamily.claude.configDirectory(forSlug: slug, home: home))
                return !claudeSlugs.contains(slug)
                    && !exists(candidate.configDirectory)
                    && !exists(home.appendingPathComponent(".claude_\(slug)"))
                    && !keychain.exists(services: candidate.keychainServices)
            }
            profile = ClaudeProfile(slug: slug,
                                    configDirectory: ProfileFamily.claude.configDirectory(forSlug: slug, home: home))
        }

        // Through a dotfiles link where there is one, so the link survives.
        let file = profile.accountFileURL.resolvingSymlinksInPath()
        // Everything that can be known to fail, before the first write.
        let previous = exists(file) ? try Data(contentsOf: file) : nil
        var object: [String: Any]
        if let previous {
            guard let current = try JSONSerialization.jsonObject(with: previous) as? [String: Any]
            else { throw Problem.writeFailed }
            object = current
        } else {
            // Or a first run would walk through sign-in again.
            object = ["hasCompletedOnboarding": true]
        }
        object["oauthAccount"] = parsed.oauthAccount
        let written = try JSONSerialization.data(withJSONObject: object,
                                                 options: [.prettyPrinted, .withoutEscapingSlashes])
        let service = profile.slug == nil ? ClaudeProfile.defaultKeychainService : profile.keychainService

        let madeDirectory = try makeDirectory(profile.configDirectory)
        var wroteFile = false
        do {
            try Self.writeFile(written, to: file, replacing: previous != nil, unchangedFrom: previous)
            wroteFile = true
            // The keychain last: it is what makes the account count as signed in.
            try keychain.add(service: service, account: Self.keychainAccount(), secret: parsed.secret)
        } catch {
            let undone = !wroteFile || undo(file, written: written, previous: previous)
            // Only an empty folder goes: whatever else is in it is not ours.
            if madeDirectory { rmdir(profile.configDirectory.path) }
            if !undone { throw Problem.leftBehind }
            throw error
        }
        return profile.id
    }

    /// Puts the account file back, unless somebody has written it since.
    private func undo(_ file: URL, written: Data, previous: Data?) -> Bool {
        guard (try? Data(contentsOf: file)) == written else { return false }
        if let previous {
            return (try? Self.writeFile(previous, to: file, replacing: true, unchangedFrom: written)) != nil
        }
        return unlink(file.path) == 0
    }

    /// Claude Code's choice of keychain account for the same user.
    static func keychainAccount(_ user: String = NSUserName()) -> String {
        user.range(of: #"\A[a-zA-Z0-9._-]+\z"#, options: .regularExpression) != nil ? user : "claude-code-user"
    }

    private func isFreeDefault(_ profile: ClaudeProfile) -> Bool {
        // With the older file there, what is written to `.claude.json` is not read.
        guard !isSignedIn(profile),
              !exists(profile.configDirectory.appendingPathComponent(".config.json")),
              // An API key from `/login`, which a subscription sign-in would displace.
              !keychain.exists(services: ["Claude Code"]),
              staysInHome(profile.configDirectory), staysInHome(profile.accountFileURL)
        else { return false }
        guard exists(profile.accountFileURL) else { return true }
        guard let data = try? Data(contentsOf: profile.accountFileURL),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return false }
        return object["primaryApiKey"] == nil
    }

    private func writeCodex(_ account: AccountTransfer.Account, _ parsed: Parsed) throws -> String {
        var profile = CodexProfile.default(home: home)
        if !isFreeDefault(profile) {
            let taken = Set(CodexProfile.discover(home: home, configuredSlugs: codexSlugs).map(\.id))
            let slug = try freeSlug(account, parsed, taken: taken) { slug in
                !codexSlugs.contains(slug)
                    && !exists(ProfileFamily.codex.configDirectory(forSlug: slug, home: home))
            }
            profile = CodexProfile(slug: slug,
                                   configDirectory: ProfileFamily.codex.configDirectory(forSlug: slug, home: home))
        }
        let madeDirectory = try makeDirectory(profile.configDirectory)
        do {
            try Self.writeFile(parsed.secret, to: profile.authURL, replacing: false)
        } catch {
            if madeDirectory { rmdir(profile.configDirectory.path) }
            throw error
        }
        return profile.id
    }

    private func isFreeDefault(_ profile: CodexProfile) -> Bool {
        guard !exists(profile.authURL), !exists(profile.registryURL),
              staysInHome(profile.configDirectory) else { return false }
        // Set to the keyring, Codex has a sign-in this cannot see and would not
        // read the file.
        let config = (try? String(contentsOf: profile.configDirectory.appendingPathComponent("config.toml"),
                                  encoding: .utf8)) ?? ""
        return config.range(of: #"(?m)^\s*cli_auth_credentials_store\s*=\s*["'](keyring|auto|ephemeral)"#,
                            options: .regularExpression) == nil
    }

    /// The file's name for it, else one from the label or address, then `-2`,
    /// `-3`… until nothing on this computer has it.
    private func freeSlug(_ account: AccountTransfer.Account, _ parsed: Parsed, taken: Set<String>,
                          isFree: (String) -> Bool) throws -> String {
        let base = [account.slug, account.label, ClaudeProfile.accountLabel(forAddress: parsed.address)]
            .lazy.map(Self.portableSlug)
            .first { !$0.isEmpty } ?? "imported"
        for number in 1...99 {
            let slug = number == 1 ? base
                : "\(Self.trimmed(base, to: AccountTransfer.maxSlugLength - 3))-\(number)"
            if Self.isSafeSlug(slug),
               !taken.contains(parsed.family.providerID(forSlug: slug)), isFree(slug) { return slug }
        }
        throw Problem.noRoom
    }

    // MARK: - Files

    /// Without following links: a dangling one still occupies the name.
    private func exists(_ url: URL) -> Bool {
        (try? fileManager.attributesOfItem(atPath: url.path)) != nil
    }

    private func staysInHome(_ url: URL) -> Bool {
        guard exists(url) else { return true }
        let resolved = url.resolvingSymlinksInPath()
        return fileManager.fileExists(atPath: resolved.path)
            && resolved.path.hasPrefix(home.resolvingSymlinksInPath().path + "/")
    }

    /// True when this call made it.
    private func makeDirectory(_ url: URL) throws -> Bool {
        if mkdir(url.path, 0o700) == 0 { return true }
        var isDirectory: ObjCBool = false
        guard errno == EEXIST, fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { throw Problem.writeFailed }
        return false
    }

    /// Marks a half-written file as ours.
    static let temporaryMarker = ".ringside-tmp-"

    /// What an import cut off mid-write left behind, which holds a sign-in.
    private func removeLeftovers() {
        let folders = ((try? fileManager.contentsOfDirectory(atPath: home.path)) ?? [])
            .filter { $0.hasPrefix(".claude") || $0.hasPrefix(".codex") }
            .map(home.appendingPathComponent)
        for folder in [home] + folders {
            for name in (try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? []
            where name.range(of: #"\A\..+\.ringside-tmp-[0-9A-F-]{36}\z"#, options: .regularExpression) != nil {
                unlink(folder.appendingPathComponent(name).path)
            }
        }
    }

    /// Mode 0600 from the first byte, then moved into place whole. Without
    /// `replacing`, an existing file makes it fail.
    static func writeFile(_ data: Data, to url: URL, replacing: Bool, unchangedFrom previous: Data? = nil) throws {
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent)\(temporaryMarker)\(UUID().uuidString)")
        let descriptor = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw Problem.writeFailed }
        defer { unlink(temporary.path) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        // Claude Code rewrites its account file as it runs.
        if let previous, (try? Data(contentsOf: url)) != previous { throw Problem.writeFailed }
        let moved = replacing
            ? rename(temporary.path, url.path)
            : renamex_np(temporary.path, url.path, UInt32(RENAME_EXCL))
        guard moved == 0 else { throw Problem.writeFailed }
    }
}
