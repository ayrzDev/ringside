import XCTest
@testable import Codenotch

/// Every account, token and keychain here is made up: temp homes and a
/// dictionary standing in for the keychain.
final class AccountTransferTests: XCTestCase {
    private var homes: [URL] = []

    override func tearDown() {
        homes.forEach { try? FileManager.default.removeItem(at: $0) }
        homes = []
        super.tearDown()
    }

    // MARK: - Format, against the shared vectors

    private struct Vectors: Decodable {
        struct File: Codable {
            struct KDF: Codable { let name: String; let iterations: Int; let salt: String }
            let format: String
            let version: Int
            let kdf: KDF
            let cipher: String
            let nonce: String
            let data: String
        }
        struct Negative: Decodable { let name, code, error, fileText: String }
        struct Accepted: Decodable { let name, code, fileText: String }
        struct Case: Decodable {
            struct Body: Decodable {
                let provider, label, slug, credentials: String
                let profile: [String: String]?
            }
            let name: String
            let account: Body
            let problem, rebuilt: String?
        }
        struct Fold: Decodable { let raw, slug: String }
        struct Shown: Decodable { let raw, shown: String }
        let code, codeAsShown, codeAsTyped, salt, nonce, key, additionalData, plaintext: String
        let iterations: Int
        let file: File
        let accepted: [Accepted]
        let negative: [Negative]
        let accounts: [Case]
        let hostileSlugs, safeSlugs: [String]
        let foldedSlugs: [Fold]
        let displayed: [Shown]
    }

    private func vectors() throws -> Vectors {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("../account-transfer-v1-vectors.json")
            .standardizedFileURL
        return try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: url))
    }

    private func bytes(_ file: Vectors.File) throws -> Data { try JSONEncoder().encode(file) }

    func testTheVectorOpensAndSealsToTheSameBytes() throws {
        let v = try vectors()
        XCTAssertEqual(v.additionalData, String(decoding: AccountTransfer.additionalData, as: UTF8.self))
        XCTAssertEqual(v.iterations, AccountTransfer.iterations)
        XCTAssertEqual(AccountTransfer.displayCode(v.code), v.codeAsShown)
        XCTAssertEqual(AccountTransfer.normalizeCode(v.codeAsTyped), v.code)
        let salt = try XCTUnwrap(Data(base64Encoded: v.salt))
        let key = try AccountTransfer.deriveKey(code: v.code, salt: salt, iterations: v.iterations)
        XCTAssertEqual(key.withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }, v.key)

        let plaintext = try AccountTransfer.decrypt(bytes(v.file), code: v.codeAsTyped)
        XCTAssertEqual(String(decoding: plaintext, as: UTF8.self), v.plaintext)
        let sealed = try AccountTransfer.encrypt(plaintext, code: v.code, salt: salt,
                                                 nonce: try XCTUnwrap(Data(base64Encoded: v.nonce)))
        let again = try JSONDecoder().decode(Vectors.File.self, from: sealed)
        XCTAssertEqual(again.data, v.file.data)
        XCTAssertEqual(again.kdf.salt, v.file.kdf.salt)

        let accounts = try AccountTransfer.accounts(in: plaintext)
        XCTAssertEqual(accounts.map(\.provider), ["claude", "codex"])
        XCTAssertEqual(accounts[0].label, "İş — çalışma 👩‍💻")
        XCTAssertNil(accounts[1].profile)
    }

    func testTheNegativeVectorsAreRefused() throws {
        let v = try vectors()
        for negative in v.negative {
            let expected: AccountTransfer.Failure = negative.error == "unknownVersion"
                ? .unknownVersion : .wrongCodeOrDamaged
            XCTAssertThrowsError(try AccountTransfer.open(Data(negative.fileText.utf8), code: negative.code),
                                 negative.name) {
                XCTAssertEqual($0 as? AccountTransfer.Failure, expected, negative.name)
            }
        }
        for accepted in v.accepted {
            XCTAssertNoThrow(try AccountTransfer.open(Data(accepted.fileText.utf8), code: accepted.code),
                             accepted.name)
        }
        XCTAssertThrowsError(try AccountTransfer.open(Data(count: AccountTransfer.maxFileBytes + 1), code: v.code)) {
            XCTAssertEqual($0 as? AccountTransfer.Failure, .tooLarge)
        }
        XCTAssertThrowsError(try AccountTransfer.open(Data("junk".utf8), code: v.code)) {
            XCTAssertEqual($0 as? AccountTransfer.Failure, .wrongCodeOrDamaged)
        }
    }

    func testTheAccountVectorsGetTheirVerdicts() throws {
        for c in try vectors().accounts {
            let home = try home()
            let keychain = FakeKeychain()
            let store = AccountTransferStore(home: home, keychain: keychain)
            let account = AccountTransfer.Account(
                provider: c.account.provider, label: c.account.label, slug: c.account.slug,
                credentials: c.account.credentials,
                profile: try c.account.profile.map { try AccountTransfer.json($0) })
            let problem = store.preview([account])[0].problem
            XCTAssertEqual(problem.map { "\($0)" }, c.problem, c.name)
            guard problem == nil else {
                XCTAssertThrowsError(try store.write(account), c.name)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.path), [], c.name)
                continue
            }
            try store.write(account)
            if let rebuilt = c.rebuilt {
                let written = c.account.provider == "claude"
                    ? keychain.items["Claude Code-credentials"]?.secret
                    : try Data(contentsOf: home.appendingPathComponent(".codex/auth.json"))
                XCTAssertEqual(written.map { String(decoding: $0, as: UTF8.self) }, rebuilt, c.name)
            }
        }
    }

    func testTheSlugAndDisplayVectors() throws {
        let v = try vectors()
        for slug in v.hostileSlugs { XCTAssertFalse(AccountTransferStore.isSafeSlug(slug), slug) }
        for slug in v.safeSlugs { XCTAssertTrue(AccountTransferStore.isSafeSlug(slug), slug) }
        for fold in v.foldedSlugs {
            XCTAssertEqual(AccountTransferStore.portableSlug(fold.raw), fold.slug, fold.raw)
        }
        XCTAssertEqual(AccountTransferStore.portableSlug(nil), "")
        for text in v.displayed {
            XCTAssertEqual(AccountTransfer.displayable(text.raw, limit: 200), text.shown)
        }
    }

    func testIntegersAreComparedExactly() {
        XCTAssertEqual(StrictJSON.integer(NSNumber(value: Int64(1) << 53)), 1 << 53)
        XCTAssertNil(StrictJSON.integer(NSNumber(value: (Int64(1) << 53) + 1)))
        XCTAssertNil(StrictJSON.integer(NSNumber(value: Int64.min)))
        XCTAssertNil(StrictJSON.integer(NSNumber(value: UInt64.max)))
        XCTAssertNil(StrictJSON.integer(NSNumber(value: 1.5)))
        XCTAssertNil(StrictJSON.integer(NSNumber(value: true)))
    }

    func testAFileFullOfKeysIsReadQuickly() {
        var text = "{" + (0..<100_000).map { "\"\($0)\":0" }.joined(separator: ",")
        text += "}"
        XCTAssertLessThan(text.utf8.count, AccountTransfer.maxFileBytes)
        let start = Date()
        XCTAssertEqual(StrictJSON.object(Data(text.utf8))?.count, 100_000)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    func testTheOlderAccountFileNamesTheAccountWhereItExists() throws {
        let store = try sourceMac()
        try put(#"{"oauthAccount":\#(oauthAccount("legacy"))}"#, at: ".claude/.config.json", in: store.home)
        XCTAssertEqual(store.candidates(nicknames: [:])[0].address, "legacy@example.com")
        XCTAssertEqual(store.preview([claudeAccount("legacy"), claudeAccount("me")]).map(\.problem),
                       [.alreadyPresent, nil])
    }

    func testAnEmojiLabelIsCutInScalarsAndStillOpens() throws {
        let source = try sourceMac()
        let found = source.candidates(nicknames: ["claude": "\u{202E}" + String(repeating: "👩‍💻", count: 100)])
        let account = try XCTUnwrap(found[0].account)
        XCTAssertEqual(account.label.unicodeScalars.count, 200)
        XCTAssertTrue(account.label.hasPrefix("👩‍💻"))
        let code = AccountTransfer.makeCode()
        XCTAssertEqual(try AccountTransfer.open(AccountTransfer.seal([account], code: code), code: code), [account])
    }

    func testAnApiKeyAndUnknownKeysStayOnThisMac() throws {
        let home = try home()
        let secret = codexSecret("me").dropLast() + #","OPENAI_API_KEY":"fake-api-key","later":"fake-later"}"#
        try put(String(secret), at: ".codex/auth.json", in: home)
        let store = AccountTransferStore(home: home, keychain: FakeKeychain())
        let sent = try XCTUnwrap(store.candidates(nicknames: [:])[0].account).credentials
        XCTAssertEqual(sent, try canonical(codexSecret("me")))
        XCTAssertFalse(sent.contains("fake-api-key"))
        XCTAssertFalse(sent.contains("later"))
    }

    func testOnlyTheNamingFieldsOfTheAccountTravel() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../account-transfer-v1-vectors.json").standardizedFileURL
        let root = try object(url)
        let cases = try XCTUnwrap(root["profiles"] as? [[String: Any]])
        XCTAssertFalse(cases.isEmpty)
        for c in cases {
            let raw = try XCTUnwrap(c["raw"] as? [String: Any])
            XCTAssertEqual(AccountTransferStore.allowedAccount(raw) as? [String: String],
                           c["kept"] as? [String: String], c["name"] as? String ?? "")
        }
    }

    func testAChangeByTheCliDuringRollbackIsKept() throws {
        for before in [#"{"theme":"dark"}"#, nil] {
            let home = try home()
            let file = home.appendingPathComponent(".claude.json")
            if let before { try put(before, at: ".claude.json", in: home) }
            let keychain = FakeKeychain()
            keychain.failsToAdd = true
            keychain.whileAdding = {
                try? Data(#"{"by":"cli"}"#.utf8).write(to: file)
                try? Data("x".utf8).write(to: home.appendingPathComponent(".claude/history.jsonl"))
            }
            let store = AccountTransferStore(home: home, keychain: keychain)
            XCTAssertThrowsError(try store.write(claudeAccount("new"))) {
                XCTAssertEqual($0 as? AccountTransferStore.Problem, .leftBehind)
            }
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), #"{"by":"cli"}"#)
            // The folder is not emptied of what somebody else put in it.
            XCTAssertTrue(FileManager.default.fileExists(atPath: home.appendingPathComponent(".claude/history.jsonl").path))
        }
    }

    func testAnOversizedCredentialIsRefusedBeforeAnythingIsWritten() throws {
        let home = try home()
        let store = AccountTransferStore(home: home, keychain: FakeKeychain())
        var account = claudeAccount("a")
        let scopes = Array(repeating: "\"\(String(repeating: "s", count: 200))\"", count: 30).joined(separator: ",")
        account.credentials = account.credentials.replacingOccurrences(of: #""user:inference""#, with: scopes)
        XCTAssertEqual(store.preview([account])[0].problem, .tooLarge)
        XCTAssertThrowsError(try store.write(account)) {
            XCTAssertEqual($0 as? AccountTransferStore.Problem, .tooLarge)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.path), [])
    }

    func testTheLegacyAccountFileKeepsTheDefaultFolderAndLeftoversGo() throws {
        let home = try home()
        try put("{}", at: ".claude/.config.json", in: home)
        let leftover = ".codex/.auth.json.ringside-tmp-\(UUID().uuidString)"
        try put("fake", at: leftover, in: home)
        try put("keep", at: ".codex/.auth.json.backup", in: home)
        let store = AccountTransferStore(home: home, keychain: FakeKeychain())
        XCTAssertEqual(try store.write(claudeAccount("new")), "claude-example")
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(leftover).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: home.appendingPathComponent(".codex/.auth.json.backup").path))
    }

    func testGeneratedCodesAreUnambiguousAndRoundTrip() throws {
        let code = AccountTransfer.makeCode()
        XCTAssertEqual(code.count, 20)
        XCTAssertTrue(code.allSatisfy(AccountTransfer.codeAlphabet.contains))
        XCTAssertFalse(AccountTransfer.codeAlphabet.contains { "01OI".contains($0) })
        XCTAssertEqual(AccountTransfer.codeAlphabet.count, 32)
        XCTAssertNotEqual(code, AccountTransfer.makeCode())

        let account = AccountTransfer.Account(provider: "codex", label: "a", slug: "",
                                              credentials: "very-secret", profile: nil)
        let file = try AccountTransfer.seal([account], code: code)
        let text = String(decoding: file, as: UTF8.self)
        XCTAssertFalse(text.contains(code))
        XCTAssertFalse(text.contains("very-secret"))
        XCTAssertEqual(try AccountTransfer.open(file, code: AccountTransfer.displayCode(code).lowercased()), [account])
    }

    // MARK: - The Mac side

    /// A switched-off account may be in use on another computer by now, and
    /// renewing it here would end the sign-in there.
    @MainActor
    func testAnAccountThatIsOffIsNotRenewed() async {
        var on = false
        var launches = 0
        let refresher = ClaudeTokenRefresher(
            expiry: { Date().addingTimeInterval(60) },
            reload: { nil },
            isEnabled: { on },
            cli: URL(fileURLWithPath: "/usr/bin/false"),
            launcher: { _, _ in launches += 1; return (1, { 0 }) })
        await refresher.considerRenewing()
        XCTAssertEqual(launches, 0)
        on = true
        await refresher.considerRenewing()
        XCTAssertEqual(launches, 1)
    }

    private final class FakeKeychain: TransferKeychain {
        var items: [String: (account: String, secret: Data)] = [:]
        var failsToAdd = false
        var whileAdding: () -> Void = {}

        func exists(services: [String]) -> Bool { services.contains { items[$0] != nil } }
        func read(services: [String]) throws -> Data {
            guard let item = services.compactMap({ items[$0] }).first else { throw CocoaError(.fileNoSuchFile) }
            return item.secret
        }
        func add(service: String, account: String, secret: Data) throws {
            whileAdding()
            guard !failsToAdd, items[service] == nil else { throw CocoaError(.fileWriteUnknown) }
            items[service] = (account, secret)
        }
        func delete(service: String, account: String) { items[service] = nil }
    }

    private func home() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("transfer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        homes.append(url)
        return url
    }

    private func put(_ text: String, at path: String, in home: URL) throws {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func object(_ url: URL) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    private func mode(_ url: URL) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
    }

    private func claudeSecret(_ name: String, extra: String = "") -> String {
        #"{"claudeAiOauth":{"accessToken":"fake-\#(name)","refreshToken":"fake-r-\#(name)","expiresAt":1,"scopes":["user:inference"],"surprise":"x"\#(extra)},"mcpOAuth":{"server":{"token":"fake-mcp"}}}"#
    }

    private func oauthAccount(_ name: String) -> String {
        #"{"accountUuid":"uuid-\#(name)","organizationUuid":"org-\#(name)","emailAddress":"\#(name)@example.com"}"#
    }

    private func codexSecret(_ name: String) -> String {
        let claims = Data(#"{"email":"\#(name)@example.com"}"#.utf8).base64EncodedString()
        return #"{"tokens":{"id_token":"a.\#(claims).c","access_token":"fake","refresh_token":"fake-r","account_id":"acct-\#(name)"}}"#
    }

    private func canonical(_ json: String) throws -> String {
        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        object["auth_mode"] = "chatgpt"
        return String(decoding: try AccountTransfer.json(object), as: UTF8.self)
    }

    private func claudeAccount(_ name: String, slug: String = "", label: String = "") -> AccountTransfer.Account {
        .init(provider: "claude", label: label, slug: slug, credentials: claudeSecret(name),
              profile: Data(oauthAccount(name).utf8))
    }

    private func codexAccount(_ name: String, slug: String = "") -> AccountTransfer.Account {
        .init(provider: "codex", label: "", slug: slug, credentials: codexSecret(name), profile: nil)
    }

    /// A Mac with a default and a `work` Claude login and one Codex login.
    private func sourceMac() throws -> AccountTransferStore {
        let home = try home()
        let keychain = FakeKeychain()
        try put(#"{"oauthAccount":\#(oauthAccount("me")),"projects":{}}"#, at: ".claude.json", in: home)
        try put("{}", at: ".claude/settings.json", in: home)
        keychain.items["Claude Code-credentials"] = ("u", Data(claudeSecret("me").utf8))
        try put(#"{"oauthAccount":\#(oauthAccount("job"))}"#, at: ".claude-work/.claude.json", in: home)
        let work = ClaudeProfile(slug: "work", configDirectory: home.appendingPathComponent(".claude-work"))
        keychain.items[work.keychainService] = ("u", Data(claudeSecret("job").utf8))
        try put(codexSecret("me"), at: ".codex/auth.json", in: home)
        return AccountTransferStore(home: home, keychain: keychain)
    }

    func testExportTakesTheSignInAndNothingElseFromTheKeychainItem() throws {
        let found = try sourceMac().candidates(nicknames: ["claude-work": "Job"])
        XCTAssertEqual(found.map(\.id), ["claude", "claude-work", "codex"])
        XCTAssertEqual(found.compactMap(\.problem), [])
        XCTAssertEqual(found.map(\.address), ["me@example.com", "job@example.com", "me@example.com"])
        let work = try XCTUnwrap(found[1].account)
        XCTAssertEqual(work.slug, "work")
        XCTAssertEqual(work.label, "Job")
        XCTAssertFalse(work.credentials.contains("mcp"))
        XCTAssertFalse(work.credentials.contains("surprise"))
        XCTAssertTrue(work.credentials.contains("fake-r-job"))
        XCTAssertEqual(found[2].account?.credentials, try canonical(codexSecret("me")))
        XCTAssertNil(found[2].account?.profile)
    }

    func testExportSaysWhyAnAccountCannotGo() throws {
        let home = try home()
        let keychain = FakeKeychain()
        try put(#"{"oauthAccount":\#(oauthAccount("me"))}"#, at: ".claude.json", in: home)
        keychain.items["Claude Code-credentials"] =
            ("u", Data(claudeSecret("me", extra: #","refreshTokenExpiresAt":1000"#).utf8))
        try put(#"{"OPENAI_API_KEY":"fake-key"}"#, at: ".codex/auth.json", in: home)
        var store = AccountTransferStore(home: home, keychain: keychain)
        var found = store.candidates(nicknames: [:])
        XCTAssertEqual(found.map { $0.account == nil }, [true, true])
        XCTAssertEqual(found.map(\.problem), [AccountTransferStore.Problem.expired.errorDescription,
                                              AccountTransferStore.Problem.apiKey.errorDescription])

        store.isRefused = { _ in true }
        keychain.items["Claude Code-credentials"] = ("u", Data(claudeSecret("me").utf8))
        found = store.candidates(nicknames: [:])
        XCTAssertNil(found[0].account)
    }

    func testOnlyTheActiveCodexAuthAccountIsExportable() throws {
        let home = try home()
        try put(codexSecret("one"), at: ".codex/auth.json", in: home)
        try put(#"{"schema_version":1,"active_account_key":"k1","accounts":[{"account_key":"k1","email":"one@example.com"},{"account_key":"k2","email":"two@example.com"}]}"#,
                at: ".codex/accounts/registry.json", in: home)
        let found = AccountTransferStore(home: home, keychain: FakeKeychain()).candidates(nicknames: [:])
        XCTAssertEqual(found.map(\.id), ["codex-one", "codex-two"])
        XCTAssertNotNil(found[0].account)
        XCTAssertNil(found[1].account)
    }

    func testAnEmptyMacReceivesIntoTheDefaultFoldersAndTheAppFindsThem() throws {
        let source = try sourceMac()
        let accounts = source.candidates(nicknames: [:]).compactMap(\.account)
        let code = AccountTransfer.makeCode()
        let file = try AccountTransfer.seal(accounts, code: code)

        let home = try home()
        let keychain = FakeKeychain()
        let store = AccountTransferStore(home: home, keychain: keychain)
        let incoming = store.preview(try AccountTransfer.open(file, code: code))
        XCTAssertEqual(incoming.compactMap(\.problem), [])
        XCTAssertEqual(try incoming.map { try store.write($0.account) }, ["claude", "claude-work", "codex"])

        let claude = try object(home.appendingPathComponent(".claude.json"))
        XCTAssertEqual(claude["hasCompletedOnboarding"] as? Bool, true)
        XCTAssertEqual((claude["oauthAccount"] as? [String: Any])?["accountUuid"] as? String, "uuid-me")
        XCTAssertNotNil(keychain.items["Claude Code-credentials"])
        let work = ClaudeProfile(slug: "work", configDirectory: home.appendingPathComponent(".claude-work"))
        XCTAssertNotNil(keychain.items[work.keychainService])
        XCTAssertEqual(try mode(home.appendingPathComponent(".claude")), 0o700)
        XCTAssertEqual(try mode(work.configDirectory), 0o700)
        XCTAssertEqual(try mode(work.accountFileURL), 0o600)
        XCTAssertEqual(try mode(home.appendingPathComponent(".codex/auth.json")), 0o600)
        XCTAssertEqual(try String(contentsOf: home.appendingPathComponent(".codex/auth.json"), encoding: .utf8),
                       try canonical(codexSecret("me")))

        let found = ClaudeProfile.discover(home: home) { keychain.exists(services: $0.keychainServices) }
        XCTAssertEqual(found.map(\.id), ["claude", "claude-work"])
        XCTAssertNotNil(CodexCredentials.identity(at: CodexProfile.discover(home: home)[0].authURL))

        // The same file again changes nothing.
        XCTAssertEqual(store.preview(accounts).map(\.problem), [.alreadyPresent, .alreadyPresent, .alreadyPresent])
        XCTAssertThrowsError(try store.write(accounts[0])) {
            XCTAssertEqual($0 as? AccountTransferStore.Problem, .alreadyPresent)
        }
    }

    func testAnOccupiedMacKeepsItsSignInsAndTakesTheNextFreeName() throws {
        let store = try sourceMac()
        let keychain = try XCTUnwrap(store.keychain as? FakeKeychain)
        let mine = keychain.items["Claude Code-credentials"]?.secret
        let codexFile = store.home.appendingPathComponent(".codex/auth.json")

        XCTAssertEqual(try store.write(claudeAccount("new", slug: "work")), "claude-work-2")
        XCTAssertEqual(try store.write(claudeAccount("other", label: "Acme Ltd")), "claude-acme-ltd")
        XCTAssertEqual(try store.write(claudeAccount("third")), "claude-example")
        XCTAssertEqual(try store.write(codexAccount("new")), "codex-example")
        XCTAssertEqual(try store.write(codexAccount("other", slug: "example")), "codex-example-2")

        XCTAssertEqual(keychain.items["Claude Code-credentials"]?.secret, mine)
        XCTAssertEqual(try String(contentsOf: codexFile, encoding: .utf8), codexSecret("me"))
    }

    func testASignedOutDefaultKeepsTheRestOfItsAccountFile() throws {
        let home = try home()
        try put(#"{"theme":"dark","oauthAccount":\#(oauthAccount("old"))}"#, at: ".claude.json", in: home)
        let store = AccountTransferStore(home: home, keychain: FakeKeychain())
        XCTAssertEqual(try store.write(claudeAccount("new")), "claude")
        let file = try object(home.appendingPathComponent(".claude.json"))
        XCTAssertEqual(file["theme"] as? String, "dark")
        XCTAssertNil(file["hasCompletedOnboarding"])
    }

    func testAnApiKeyOrKeyringSetUpIsLeftAlone() throws {
        let home = try home()
        try put(#"{"primaryApiKey":"fake"}"#, at: ".claude.json", in: home)
        try put("cli_auth_credentials_store = \"keyring\"\n", at: ".codex/config.toml", in: home)
        let store = AccountTransferStore(home: home, keychain: FakeKeychain())
        XCTAssertEqual(try store.write(claudeAccount("new")), "claude-example")
        XCTAssertEqual(try store.write(codexAccount("new")), "codex-example")
    }

    func testAFailedKeychainWriteLeavesNothingBehind() throws {
        let home = try home()
        let keychain = FakeKeychain()
        keychain.failsToAdd = true
        let before = #"{"theme":"dark"}"#
        try put(before, at: ".claude.json", in: home)
        let store = AccountTransferStore(home: home, keychain: keychain)
        XCTAssertThrowsError(try store.write(claudeAccount("new"))) {
            XCTAssertEqual($0 as? AccountTransferStore.Problem, .writeFailed)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.path), [".claude.json"])
        XCTAssertEqual(try String(contentsOf: home.appendingPathComponent(".claude.json"), encoding: .utf8), before)
    }

    func testLinksOutOfHomeAreNotFollowed() throws {
        let mine = try self.home(), outside = try self.home()
        let home = mine
        for name in [".claude", ".codex"] {
            try FileManager.default.createSymbolicLink(at: home.appendingPathComponent(name),
                                                       withDestinationURL: outside)
        }
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent(".claude-work"),
                                                   withDestinationURL: outside)
        let store = AccountTransferStore(home: home, keychain: FakeKeychain())
        XCTAssertEqual(try store.write(claudeAccount("new", slug: "work")), "claude-work-2")
        XCTAssertEqual(try store.write(codexAccount("new", slug: "work")), "codex-work")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), [])
    }

    func testBadAccountsAreRefusedOneByOne() throws {
        let home = try home()
        let store = AccountTransferStore(home: home, keychain: FakeKeychain())
        var noProfile = claudeAccount("a")
        noProfile.profile = nil
        var mcpOnly = claudeAccount("b")
        mcpOnly.credentials = #"{"mcpOAuth":{}}"#
        var control = claudeAccount("c")
        control.credentials = #"{"claudeAiOauth":{"accessToken":"a\nb","refreshToken":"r","expiresAt":1}}"#
        var other = codexAccount("d")
        other.provider = "gemini"
        let bad = [noProfile, mcpOnly, control, other, claudeAccount("e", slug: "../x")]
        XCTAssertEqual(store.preview(bad).map(\.problem),
                       [.noIdentity, .noSubscription, .malformed, .unsupported, .unsafeName])
        for account in bad { XCTAssertThrowsError(try store.write(account)) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.path), [])
    }

    func testWritingNeverReplacesUnlessAsked() throws {
        let url = try home().appendingPathComponent("f")
        try AccountTransferStore.writeFile(Data("a".utf8), to: url, replacing: false)
        XCTAssertEqual(try mode(url), 0o600)
        XCTAssertThrowsError(try AccountTransferStore.writeFile(Data("b".utf8), to: url, replacing: false))
        XCTAssertThrowsError(try AccountTransferStore.writeFile(Data("b".utf8), to: url, replacing: true,
                                                                unchangedFrom: Data("x".utf8)))
        XCTAssertEqual(try Data(contentsOf: url), Data("a".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path), ["f"])
    }

    // MARK: - The command given to `security`

    func testTheKeychainCommandQuotesTheSecretAndRefusesWhatCouldBreakOutOfIt() throws {
        let command = try SystemTransferKeychain.addCommand(service: "Claude Code-credentials", account: "me",
                                                            secret: Data(#"a"b\c"#.utf8), path: nil)
        XCTAssertEqual(command,
                       #"add-generic-password -a "me" -s "Claude Code-credentials" -w "a\"b\\c""# + "\n")
        for account in ["a\"b", "a\nb", "a\\"] {
            XCTAssertThrowsError(try SystemTransferKeychain.addCommand(service: "s", account: account,
                                                                       secret: Data(), path: nil))
        }
        for secret in [Data("a\nb".utf8), Data("é".utf8), Data(count: 1), Data(repeating: 0x61, count: 4032)] {
            XCTAssertThrowsError(try SystemTransferKeychain.addCommand(service: "s", account: "a",
                                                                       secret: secret, path: nil))
        }
        XCTAssertTrue(SystemTransferKeychain.mayRemove(Data(#"{"claudeAiOauth":{"accessT"#.utf8)))
        XCTAssertFalse(SystemTransferKeychain.mayRemove(Data(claudeSecret("other").utf8)))
        let hex = claudeSecret("é").utf8.map { String(format: "%02x", $0) }.joined()
        XCTAssertFalse(SystemTransferKeychain.mayRemove(Data(hex.utf8)))
        XCTAssertEqual(AccountTransferStore.keychainAccount("jo.e-1_"), "jo.e-1_")
        XCTAssertEqual(AccountTransferStore.keychainAccount("jo e"), "claude-code-user")
    }
}
