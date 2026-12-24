import SQLite3
import XCTest
@testable import Codenotch

/// A profile signing in to another account, and a signed-out one.
@MainActor
final class AccountSwitchTests: XCTestCase {
    private final class Source: UsageProvider, @unchecked Sendable {
        let id = "claude"
        let displayName = "Claude"
        let glyph = ProviderGlyph.claude
        var identity: String? = "a"
        var stamp: Date?
        var used = 0.6
        var failure: Error?
        private(set) var calls = 0
        private(set) var changes = 0

        func fetchSnapshot() async throws -> ProviderSnapshot {
            calls += 1
            if let failure { throw failure }
            return ProviderSnapshot(id: id, displayName: displayName, glyph: glyph, fidelity: .official,
                                    status: .ok,
                                    windows: [LimitWindow(id: "session", label: "5h", usedFraction: used)],
                                    headlineID: "session")
        }
        func signOut() async {}
        func accountIdentity() -> String? { identity }
        func accountChanged() async { changes += 1 }
        func credentialStamp() -> Date? { stamp }
    }

    private var defaults: UserDefaults!
    private var clock = Date()

    override func setUp() {
        defaults = UserDefaults(suiteName: "AccountSwitchTests.\(UUID().uuidString)")!
    }

    private func store(_ source: Source) -> UsageStore {
        UsageStore(providers: [source], archive: UsageArchive(defaults: defaults),
                   pollingNow: { [unowned self] in clock })
    }

    func testAnotherAccountDoesNotInheritTheReading() async {
        let source = Source()
        let store = store(source)
        await store.refresh(freshness: .live)
        source.identity = "b"
        source.failure = UsageProviderError.credentialExpired
        await store.refresh(freshness: .live)
        XCTAssertEqual(source.changes, 1)
        XCTAssertEqual(store.snapshots.first?.hasReading, false)
        XCTAssertNil(UsageArchive(defaults: defaults).load()["claude"])
    }

    func testARefreshOfTheSameAccountKeepsTheReading() async {
        let source = Source()
        let store = store(source)
        await store.refresh(freshness: .live)
        source.stamp = Date()
        source.failure = UsageProviderError.credentialExpired
        await store.refresh(freshness: .live)
        XCTAssertEqual(source.changes, 0)
        XCTAssertEqual(store.snapshots.first?.windows.first?.usedFraction, 0.6)
    }

    func testAnAccountSwitchedWhileClosedIsNotRestored() async {
        let source = Source()
        await store(source).refresh(freshness: .live)
        source.identity = "b"
        XCTAssertEqual(store(source).snapshots.first?.hasReading, false)
    }

    func testASignedOutAccountKeepsItsFiguresAndIsSaidToBeSignedOut() async throws {
        let source = Source()
        let store = store(source)
        await store.refresh(freshness: .live)
        source.failure = UsageProviderError.signedOutByOwner
        await store.refresh(freshness: .live)
        source.failure = UsageProviderError.credentialExpired
        await store.refresh(providerID: "claude")?.value
        let snapshot = try XCTUnwrap(store.snapshots.first)
        XCTAssertTrue(snapshot.ownerSignedOut)
        XCTAssertEqual(snapshot.windows.first?.usedFraction, 0.6)
        XCTAssertFalse(AccountGrouping.isUsable(snapshot))
        XCTAssertNotNil(snapshot.signedOutNote)
        XCTAssertNotNil(NotchLayout.accountNote(snapshot))

        source.failure = nil
        await store.refresh(providerID: "claude")?.value
        XCTAssertEqual(store.snapshots.first?.ownerSignedOut, false)
    }

    func testASignedOutAccountRestsUntilDueClickedOrRewritten() async {
        let source = Source()
        let store = store(source)
        source.failure = UsageProviderError.signedOutByOwner
        await store.refresh(freshness: .live)
        XCTAssertEqual(source.calls, 1)

        clock.addTimeInterval(30)
        await store.refresh(freshness: .live, unprompted: true)
        XCTAssertEqual(source.calls, 1)
        await store.refresh(providerID: "claude")?.value
        XCTAssertEqual(source.calls, 2)
        source.stamp = Date()
        await store.refresh(freshness: .live, unprompted: true)
        XCTAssertEqual(source.calls, 3)
        clock.addTimeInterval(UsageStore.signedOutInterval + 1)
        await store.refresh(freshness: .live, unprompted: true)
        XCTAssertEqual(source.calls, 4)
    }

    func testAWindowPastItsResetLapsesOnlyOnAnOldReading() {
        let now = Date()
        XCTAssertFalse(ResetCopy.hasLapsed(now.addingTimeInterval(-60), outOfDate: true, now: now))
        XCTAssertTrue(ResetCopy.hasLapsed(now.addingTimeInterval(-180), outOfDate: true, now: now))
        XCTAssertFalse(ResetCopy.hasLapsed(now.addingTimeInterval(-180), outOfDate: false, now: now))
        XCTAssertFalse(ResetCopy.hasLapsed(nil, outOfDate: true, now: now))
    }

    func testTheSameAccountInTwoProfilesCountsOnce() throws {
        func account(_ id: String, _ identity: String) -> ProviderSnapshot {
            var snapshot = ProviderSnapshot(id: id, displayName: id, glyph: .claude, fidelity: .official,
                                            status: .ok,
                                            windows: [LimitWindow(id: "session", label: "5h", usedFraction: 0.2)],
                                            headlineID: "session")
            snapshot.accountIdentity = identity
            return snapshot
        }
        let members = [account("claude", "a"), account("claude-work", "a"), account("claude-b", "b")]
        let group = try XCTUnwrap(AccountGrouping.collapse(members, judging: members).first?.accountGroup)
        XCTAssertEqual(group.total, 3)
        XCTAssertEqual(group.distinct, 2)
        XCTAssertEqual(group.available, 2)
        let twin = try XCTUnwrap(group.accounts.first { $0.id == "claude-work" })
        XCTAssertEqual(twin.snapshot.sameAccountAs, "claude")
        XCTAssertNotNil(NotchLayout.accountNote(twin.snapshot))
        XCTAssertTrue(NotchLayout.accountWindows(twin.snapshot).isEmpty)
    }

    /// Signing in elsewhere rewrites the keychain item while the old token is
    /// still good; the held one must not outlive it.
    func testARewrittenKeychainItemIsReadAgain() async throws {
        final class Item: @unchecked Sendable {
            var stamp = Date(timeIntervalSince1970: 1)
            var reads = 0
        }
        let item = Item()
        let provider = ClaudeOAuthProvider(
            profile: ClaudeProfile(slug: "switch-test",
                                   configDirectory: URL(fileURLWithPath: "/nonexistent/.claude-switch-test")),
            session: FailingEndpoint.session(),
            archive: UsageArchive(defaults: defaults),
            loadCredentials: {
                item.reads += 1
                return ClaudeCredentials(accessToken: "t\(item.reads)", expiresAt: .distantFuture,
                                         subscriptionType: nil)
            },
            itemModifiedAt: { item.stamp },
            cli: nil, desktopCache: nil)
        _ = try? await provider.fetchSnapshot()
        _ = try? await provider.fetchSnapshot()
        XCTAssertEqual(item.reads, 1)
        item.stamp = Date(timeIntervalSince1970: 2)
        _ = try? await provider.fetchSnapshot()
        XCTAssertEqual(item.reads, 2)
        await provider.accountChanged()
        _ = try? await provider.fetchSnapshot()
        XCTAssertEqual(item.reads, 3)
    }

    func testAKeychainDateThatCouldNotBeReadKeepsTheToken() async {
        final class Item: @unchecked Sendable {
            var stamp: Date? = Date(timeIntervalSince1970: 1)
            var reads = 0
        }
        let item = Item()
        let provider = ClaudeOAuthProvider(
            profile: ClaudeProfile(slug: "switch-test",
                                   configDirectory: URL(fileURLWithPath: "/nonexistent/.claude-switch-test")),
            session: FailingEndpoint.session(),
            archive: UsageArchive(defaults: defaults),
            loadCredentials: {
                item.reads += 1
                return ClaudeCredentials(accessToken: "t", expiresAt: .distantFuture, subscriptionType: nil)
            },
            itemModifiedAt: { item.stamp },
            cli: nil, desktopCache: nil)
        for stamp in [Date(timeIntervalSince1970: 1), nil, Date(timeIntervalSince1970: 1)] {
            item.stamp = stamp
            _ = try? await provider.fetchSnapshot()
        }
        XCTAssertEqual(item.reads, 1)
    }

    func testAHalfReadIdentityIsNotAnotherAccount() async {
        let source = Source()
        source.identity = AccountIdentity.make(["user", "org"])
        let store = store(source)
        await store.refresh(freshness: .live)
        for torn in [AccountIdentity.make(["user", nil]), AccountIdentity.make(["other", nil]), nil] {
            source.identity = torn
            await store.refresh(freshness: .live)
            XCTAssertEqual(source.changes, 0)
            XCTAssertEqual(store.snapshots.first?.accountIdentity, AccountIdentity.make(["user", "org"]))
        }
        source.identity = AccountIdentity.make(["other", "org"])
        await store.refresh(freshness: .live)
        XCTAssertEqual(source.changes, 1)
    }

    func testAnIdentityHoldsNoAddressAndComesFromOneReading() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let claude = ClaudeProfile(slug: "x", configDirectory: directory)
        XCTAssertNil(claude.accountIdentity())
        try #"{"oauthAccount":{"accountUuid":"u","organizationUuid":"o"}}"#
            .write(to: claude.accountFileURL, atomically: true, encoding: .utf8)
        XCTAssertEqual(claude.accountIdentity(), AccountIdentity.make(["u", "o"]))

        let token = "h." + Data(#"{"email":"a@example.com"}"#.utf8).base64EncodedString() + ".s"
        let auth = directory.appendingPathComponent("auth.json")
        try #"{"tokens":{"account_id":"acct","id_token":"\#(token)"}}"#
            .write(to: auth, atomically: true, encoding: .utf8)
        let identity = try XCTUnwrap(CodexCredentials.identity(at: auth))
        XCTAssertEqual(identity, AccountIdentity.make(["acct", "a@example.com"]))
        XCTAssertFalse(identity.contains("example"))
        XCTAssertFalse(identity.contains("acct"))
    }

    func testAnUnchangedFileIsParsedOnce() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try "one".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        let cache = FileParseCache<String>()
        var parses = 0
        let read = { cache.value(at: file) { parses += 1; return try? String(contentsOf: $0, encoding: .utf8) } }
        XCTAssertEqual(read(), "one")
        XCTAssertEqual(read(), "one")
        XCTAssertEqual(parses, 1)
        try "three".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(read(), "three")
    }

    func testAnotherAccountsFirstSampleIsNobodysWork() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let costs = try XCTUnwrap(CostStore(url: dir.appendingPathComponent("costs.sqlite")))
        let start = Date(timeIntervalSince1970: 4_000_000_000)
        costs.recordSample(window: .weekly, pct: 8, at: start)
        costs.recordSample(window: .weekly, pct: 60, at: start.addingTimeInterval(60), restart: true)
        // The rise is fenced off: a boundary stands where the new account starts.
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_open_v2(dir.appendingPathComponent("costs.sqlite").path, &db,
                                       SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT ts FROM period_boundary", -1, &statement, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int64(statement, 0), 4_000_000_060)
    }

    func testAnotherAccountsFiguresRaiseNoThreshold() {
        var alerts = 0
        let notifier = ThresholdNotifier(warningThreshold: { 80 }, deliver: { _ in alerts += 1 })
        func reading(_ used: Double, _ identity: String) -> ProviderSnapshot {
            var snapshot = ProviderSnapshot(id: "claude", displayName: "Claude", glyph: .claude,
                                            fidelity: .official, status: .ok,
                                            windows: [LimitWindow(id: "session", label: "5h", usedFraction: used)],
                                            headlineID: "session")
            snapshot.accountIdentity = identity
            return snapshot
        }
        notifier.observe([reading(0.1, "a")])
        notifier.observe([reading(0.95, "b")])
        XCTAssertEqual(alerts, 0)
    }
}

/// Every request fails: these tests count keychain reads, not readings.
private final class FailingEndpoint: URLProtocol {
    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FailingEndpoint.self]
        return URLSession(configuration: configuration)
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override func stopLoading() {}
}
