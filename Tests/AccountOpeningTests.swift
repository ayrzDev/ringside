import XCTest
@testable import Codenotch

/// Opening an account from its block. Nothing here opens a terminal.
final class AccountOpeningTests: XCTestCase {
    private func claude(_ slug: String?, _ path: String) -> ClaudeProfile {
        ClaudeProfile(slug: slug, configDirectory: URL(fileURLWithPath: path))
    }

    private func codex(_ slug: String?, _ path: String) -> CodexProfile {
        CodexProfile(slug: slug, configDirectory: URL(fileURLWithPath: path))
    }

    private func snapshot(_ id: String, _ status: ProviderStatus = .ok, used: Double = 0.1) -> ProviderSnapshot {
        ProviderSnapshot(id: id, displayName: id, glyph: .claude, fidelity: .official, status: status,
                         windows: [LimitWindow(id: "session", label: "5h", usedFraction: used)],
                         headlineID: "session")
    }

    func testCommandsForDefaultNamedAndSpacedProfiles() {
        let commands = AccountOpening.commands(
            claude: [claude(nil, "/Users/x/.claude"), claude("work", "/Users/x/.claude work")],
            codex: [codex(nil, "/Users/x/.codex"), codex("work", "/Users/x/.codex-work")],
            isInstalled: { _ in true }, usesSuffixedItem: { _ in false })
        XCTAssertEqual(commands["claude"], "claude")
        XCTAssertEqual(commands["claude-work"], "CLAUDE_CONFIG_DIR='/Users/x/.claude work' claude")
        XCTAssertEqual(commands["codex"], "codex")
        XCTAssertEqual(commands["codex-work"],
                       "CODEX_HOME=/Users/x/.codex-work codex -c 'cli_auth_credentials_store=\"file\"'")
    }

    func testAnUninstalledCLIAndAHostileDirectoryAreNotOffered() {
        XCTAssertTrue(AccountOpening.commands(claude: [claude(nil, "/Users/x/.claude")], codex: [],
                                              isInstalled: { _ in false }, usesSuffixedItem: { _ in false }).isEmpty)
        XCTAssertTrue(AccountOpening.commands(claude: [claude("a", "/Users/x/.claude-a\nrm -rf ~")],
                                              codex: [], isInstalled: { _ in true }, usesSuffixedItem: { _ in false }).isEmpty)
    }

    func testOnlyTheActiveCodexAuthAccountIsOffered() {
        let account = CodexAuthAccount(accountKey: "k", email: "a@b.c", alias: "one", plan: nil)
        let profile = CodexProfile(slug: "one", configDirectory: URL(fileURLWithPath: "/Users/x/.codex"),
                                   authAccount: account)
        XCTAssertTrue(AccountOpening.commands(claude: [], codex: [profile], isActive: { _ in false },
                                              isInstalled: { _ in true }, usesSuffixedItem: { _ in false }).isEmpty)
        XCTAssertEqual(AccountOpening.commands(claude: [], codex: [profile], isActive: { _ in true },
                                               isInstalled: { _ in true }, usesSuffixedItem: { _ in false })[profile.id], "codex")
    }

    func testWhichSnapshotsAreOffered() {
        let openable: Set<String> = ["claude"]
        XCTAssertTrue(AccountOpening.isOffered(snapshot("claude", used: 1), openable: openable))
        XCTAssertFalse(AccountOpening.isOffered(snapshot("claude", .needsAuth), openable: openable))
        XCTAssertFalse(AccountOpening.isOffered(snapshot("claude", .signedOutByOwner), openable: openable))
        XCTAssertFalse(AccountOpening.isOffered(snapshot("claude", .accessDenied), openable: openable))
        XCTAssertFalse(AccountOpening.isOffered(snapshot("claude-remote"), openable: openable))
        var signedOut = snapshot("claude", .stale(since: Date()))
        signedOut.ownerSignedOut = true
        XCTAssertFalse(AccountOpening.isOffered(signedOut, openable: openable))
    }

    func testTheLineStartsInTheSessionFolderElseHome() {
        let all: (String) -> Bool = { _ in true }
        XCTAssertEqual(AccountOpening.line(command: "claude", folder: "/p/my app", home: "/h", isDirectory: all),
                       "cd '/p/my app' && claude")
        XCTAssertEqual(AccountOpening.line(command: "claude", folder: nil, home: "/h", isDirectory: all),
                       "cd /h && claude")
        XCTAssertEqual(AccountOpening.line(command: "claude", folder: "/gone", home: "/h",
                                           isDirectory: { $0 == "/h" }), "cd /h && claude")
    }

    func testHostileFolderNamesNeverRunAnything() {
        let all: (String) -> Bool = { _ in true }
        for folder in ["/p/a\nrm -rf ~", "/p/a\rx", "/p/a\u{2028}x", "/p/a\u{1b}x", "relative", "-x"] {
            XCTAssertEqual(AccountOpening.line(command: "claude", folder: folder, home: "/h", isDirectory: all),
                           "cd /h && claude", folder)
        }
        XCTAssertEqual(AccountOpening.line(command: "claude", folder: "/p/'; rm -rf ~; '", home: "/h",
                                           isDirectory: all),
                       "cd " + TerminalCommand.shellQuoted("/p/'; rm -rf ~; '") + " && claude")
        XCTAssertNil(AccountOpening.line(command: "claude\nrm", folder: nil, home: "/h", isDirectory: all))
    }

    /// The quoted folder reaches the shell as one word, whatever it holds.
    func testTheShellReadsAHostileFolderAsOneWord() throws {
        let name = "a'; touch pwned; echo '$(touch pwned2) `touch pwned3`"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let line = try XCTUnwrap(AccountOpening.line(command: "pwd", folder: folder.path, home: "/"))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", line]
        process.currentDirectoryURL = root
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        XCTAssertTrue(output.hasSuffix(name + "\n"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [name])
    }

    func testADoubleClickOpensOnce() {
        var launchGuard = LaunchGuard()
        let now = Date()
        XCTAssertTrue(launchGuard.admit("claude", at: now))
        XCTAssertFalse(launchGuard.admit("claude", at: now.addingTimeInterval(0.3)))
        XCTAssertTrue(launchGuard.admit("codex", at: now.addingTimeInterval(0.3)))
        XCTAssertTrue(launchGuard.admit("claude", at: now.addingTimeInterval(2.1)))
    }

    func testTheNewestSessionFolderIsKeptAndRestored() {
        func session(_ folder: String?, _ since: TimeInterval) -> AgentSession {
            AgentSession(id: folder ?? "none", name: "n", detail: "", state: .idle, waitingFor: nil,
                         since: Date(timeIntervalSince1970: since), folder: folder)
        }
        var folders = SessionFolders()
        XCTAssertTrue(folders.observe(providerID: "claude-work", sessions: [session("/a", 10), session("/b", 20)]))
        XCTAssertFalse(folders.observe(providerID: "claude", sessions: [session("/old", 5)]))
        XCTAssertFalse(folders.observe(providerID: "claude", sessions: []))
        XCTAssertEqual(SessionFolders(stored: folders.stored).folder(forProviderID: "claude"), "/b")
        XCTAssertNil(folders.folder(forProviderID: "codex"))
    }

    @MainActor
    func testTheLauncherRunsOneLineForADoubleClick() async {
        let defaults = UserDefaults(suiteName: "AccountOpeningTests.\(UUID().uuidString)")!
        var lines: [String] = []
        let launcher = AccountLauncher(slugs: { ([], []) },
                                       commands: { _, _ in ["claude": "claude"] },
                                       resolve: { "/bin/\($0)" },
                                       run: { lines.append($0) },
                                       defaults: defaults)
        await launcher.refresh()?.value
        XCTAssertEqual(launcher.openable, ["claude"])
        let now = Date()
        let first = launcher.open("claude", now: now)
        XCTAssertNil(launcher.open("claude", now: now.addingTimeInterval(0.2)))
        await first?.value
        await launcher.open("gone", now: now)?.value
        XCTAssertEqual(lines.count, 1)
        XCTAssertTrue(lines.first?.hasSuffix("&& env -u CLAUDE_CONFIG_DIR /bin/claude") == true)
    }

    // MARK: - Hostile names, through a real shell

    /// Names whose quote is one `Character` with what follows it.
    private let hostile = [
        "a'\u{301}; touch pwned; echo '\u{301}",
        "a'\u{FE0F}; touch pwned; echo '\u{FE0F}",
        "a\"\u{301}; touch pwned; echo \"\u{301}",
        "a\\\u{301}'; touch pwned; echo '",
        "a$(touch pwned)", "a`touch pwned`", "-rf", "~x",
    ]

    private func output(_ executable: String, _ arguments: [String], in directory: URL,
                        environment: [String: String] = [:]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func assertNothingRan(under root: URL, file: StaticString = #filePath, line: UInt = #line) {
        let made = FileManager.default.enumerator(atPath: root.path)?.allObjects as? [String] ?? []
        XCTAssertFalse(made.contains { ($0 as NSString).lastPathComponent == "pwned" },
                       file: file, line: line)
    }

    func testAHostileFolderIsOneWordToZsh() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        for name in hostile {
            let folder = root.path + "/" + name
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            let typed = "cd \(TerminalCommand.shellQuoted(folder)) && pwd"
            let printed = try output("/bin/zsh", ["-f", "-c", typed], in: root)
            XCTAssertEqual(Array(printed.utf8.suffix(name.utf8.count + 1)), Array((name + "\n").utf8), name)
            assertNothingRan(under: root)
        }
    }

    func testAFolderThatDressesUpAQuoteFallsBackToHome() {
        for name in hostile.prefix(4) {
            XCTAssertEqual(AccountOpening.line(command: "claude", folder: "/p/" + name, home: "/h",
                                               isDirectory: { _ in true }), "cd /h && claude", name)
        }
    }

    func testAHostileProfileDirectoryReachesTheCLIAsItIs() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let stubs = "claude() { print -rn -- $CLAUDE_CONFIG_DIR }; codex() { print -rn -- $CODEX_HOME }\n"
        for name in hostile {
            let path = root.path + "/" + name
            let claudeProfile = claude("x", path), codexProfile = codex("x", path)
            let expected = claudeProfile.configDirectory.path
            for typed in [claudeProfile.launchCommand, claudeProfile.signInCommand,
                          codexProfile.launchCommand, codexProfile.signInCommand] {
                XCTAssertNotNil(TerminalCommand.program(in: typed), typed)
                let printed = try output("/bin/zsh", ["-f", "-c", stubs + typed], in: root)
                XCTAssertEqual(Array(printed.utf8), Array(expected.utf8), typed)
                assertNothingRan(under: root)
            }
        }
    }

    func testAppleScriptReadsTheEscapedTextBackAsItWas() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        for text in hostile + ["\"\u{301} & (do shell script \"touch pwned\") & \"\u{301}",
                               "\"\u{FE0F} & (do shell script \"touch pwned\") & \"\u{FE0F}",
                               "end\\"] {
            let source = "return \"\(TerminalTabFocus.appleScriptEscaped(text))\""
            let printed = try output("/usr/bin/osascript", ["-e", source], in: root)
            XCTAssertEqual(Array(printed.utf8), Array((text + "\n").utf8), text)
        }
        assertNothingRan(under: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: "/pwned"))
    }

    // MARK: - A variable the shell exports

    func testTheDefaultAccountClearsAnExportedDirectory() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        for (name, variable) in [("claude", "CLAUDE_CONFIG_DIR"), ("codex", "CODEX_HOME")] {
            let stub = root.appendingPathComponent(name)
            try "#!/bin/sh\nprintf %s \"${\(variable)-unset}\"\n".write(to: stub, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
            let exported = [variable: "/elsewhere"]

            let byPath = AccountOpening.clearing(TerminalCommand.shellQuoted(stub.path), of: name)
            XCTAssertEqual(try output("/bin/zsh", ["-f", "-c", byPath], in: root, environment: exported), "unset")
            let byName = "\(name)() { \(stub.path) }\n" + AccountOpening.clearing(name, of: name)
            XCTAssertEqual(try output("/bin/zsh", ["-f", "-c", byName], in: root, environment: exported), "unset")
        }
        XCTAssertEqual(AccountOpening.clearing("x", of: "CLAUDE_CONFIG_DIR=/a claude"), "x")
    }

    func testADefaultLoginFiledUnderTheSuffixKeepsTheVariable() {
        let commands = AccountOpening.commands(claude: [claude(nil, "/Users/x/.claude")], codex: [],
                                               isInstalled: { _ in true }, usesSuffixedItem: { _ in true })
        XCTAssertEqual(commands["claude"], "CLAUDE_CONFIG_DIR=/Users/x/.claude claude")
    }

    func testAnOldNoticeOpensOnlyAnAccountStillWorthOpening() {
        XCTAssertTrue(AccountOpening.isStillGood("claude", in: [snapshot("claude")]))
        XCTAssertFalse(AccountOpening.isStillGood("claude", in: [snapshot("claude", used: 1)]))
        XCTAssertFalse(AccountOpening.isStillGood("claude", in: [snapshot("claude", .needsAuth)]))
        XCTAssertFalse(AccountOpening.isStillGood("claude", in: []))
    }
}
