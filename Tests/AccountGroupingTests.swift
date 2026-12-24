import SwiftUI
import XCTest
@testable import Codenotch

@MainActor
final class AccountGroupingTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func account(_ id: String, session: Double = 0.1, week: Double = 0.1,
                         status: ProviderStatus = .ok, sessionResets: TimeInterval = 3600,
                         weekResets: TimeInterval = 86_400, empty: Bool = false) -> ProviderSnapshot {
        ProviderSnapshot(
            id: id, displayName: id, glyph: .openai, fidelity: .official, status: status,
            windows: empty ? [] : [
                LimitWindow(id: "primary", label: "5h", usedFraction: session,
                            resetsAt: now.addingTimeInterval(sessionResets), duration: 5 * 3600),
                LimitWindow(id: "secondary", label: "Week", usedFraction: week,
                            resetsAt: now.addingTimeInterval(weekResets), duration: 7 * 86_400)
            ],
            headlineID: "primary", weeklyID: "secondary")
    }

    private func collapse(_ snapshots: [ProviderSnapshot], hideDepleted: Bool = false,
                          names: [String: String] = [:]) -> [ProviderSnapshot] {
        AccountGrouping.collapse(snapshots, judging: snapshots, names: names,
                                 hideDepleted: hideDepleted, now: now)
    }

    func testASingleAccountIsLeftExactlyAsItWas() {
        let snapshots = [account("codex"), account("claude"), account("cursor")]
        XCTAssertEqual(collapse(snapshots), snapshots)
    }

    func testTheRingShowsTheAccountWithTheMostLeftByItsTighterWindow() throws {
        let cell = try XCTUnwrap(collapse([
            account("codex", session: 0.0, week: 0.9),
            account("codex-b", session: 0.5, week: 0.5),
            account("codex-c", session: 0.7, week: 0.0)
        ]).first)
        XCTAssertEqual(cell.id, "group:codex")
        XCTAssertEqual(cell.displayName, "Codex")
        XCTAssertEqual(cell.headline?.usedFraction, 0.5)
        XCTAssertEqual(cell.accountGroup?.accounts.map(\.id), ["codex-b", "codex-c", "codex"])
    }

    func testTheCountIsOfUsableAccountsOverAllOfThem() throws {
        var blocked = account("codex-d")
        blocked.block = UsageBlock(reason: "Paused", resetsAt: nil)
        let group = try XCTUnwrap(collapse([
            account("codex", session: 1),
            account("codex-b", week: 1),
            account("codex-c", status: .stale(since: now)),
            blocked,
            account("codex-e", status: .needsAuth),
            account("codex-f")
        ]).first?.accountGroup)
        XCTAssertEqual(group.available, 2)
        XCTAssertEqual(group.total, 6)
    }

    func testWithNoneUsableTheSoonestToOpenAgainLeads() throws {
        let group = try XCTUnwrap(collapse([
            account("codex", session: 1, sessionResets: 7200),
            // Both spent: it opens only when the later of the two resets.
            account("codex-b", session: 1, week: 1, sessionResets: 60, weekResets: 90_000),
            account("codex-c", week: 1, weekResets: 600),
            account("codex-d", empty: true)
        ]).first?.accountGroup)
        XCTAssertEqual(group.available, 0)
        XCTAssertEqual(group.accounts.map(\.id), ["codex-c", "codex", "codex-b", "codex-d"])
    }

    func testAccountsWithNothingToReadComeLastAndTiesKeepTheUsersOrder() throws {
        let group = try XCTUnwrap(collapse([
            account("codex", status: .error("offline")),
            account("codex-b", empty: true),
            account("codex-c", session: 1),
            account("codex-d"),
            account("codex-e")
        ]).first?.accountGroup)
        XCTAssertEqual(group.accounts.map(\.id),
                       ["codex-d", "codex-e", "codex-c", "codex", "codex-b"])
    }

    func testAGroupStandsWhereItsFirstAccountDidAndOthersPassThrough() {
        let remote = RemoteHostKind.codex.providerPrefix + "x"
        let cells = collapse([
            account("cursor"), account("codex"), account(remote), account("claude"),
            account("codex-b"), account("claude-work"), account("custom-endpoint-1"),
            account("kiro"), account("kiro-work")
        ])
        XCTAssertEqual(cells.map(\.id), ["cursor", "group:codex", remote, "group:claude",
                                         "custom-endpoint-1", "group:kiro"])
        XCTAssertEqual(cells[1].accountGroup?.total, 2)
    }

    func testTheCellKeepsItsIdWhenAnotherAccountTakesOver() {
        let first = collapse([account("codex", session: 0.1), account("codex-b", session: 0.5)])
        let later = collapse([account("codex", session: 0.9), account("codex-b", session: 0.5)])
        XCTAssertEqual(first.map(\.id), later.map(\.id))
        XCTAssertNotEqual(first.first?.usedFraction, later.first?.usedFraction)
    }

    func testAGroupHidesOnlyWhenEveryAccountIsSpentAndListsThemAll() {
        let some = collapse([account("codex", session: 1), account("codex-b")],
                            hideDepleted: true)
        XCTAssertEqual(some.first?.accountGroup?.total, 2)
        XCTAssertEqual(collapse([account("codex", session: 1), account("codex-b", week: 1),
                                 account("cursor", session: 1)],
                                hideDepleted: true).map(\.id), [])
    }

    /// The daily pace ring is drawn over the headline; it must not decide
    /// which account can be used.
    func testRankingJudgesTheReadingsBeforeTheyAreDrawn() throws {
        let raw = [account("codex", session: 0.2), account("codex-b", session: 0.3)]
        var drawn = raw
        drawn[0].windows[0] = LimitWindow(id: "primary", label: "Today", usedFraction: 1)
        let cell = try XCTUnwrap(AccountGrouping.collapse(drawn, judging: raw).first)
        XCTAssertEqual(cell.accountGroup?.available, 2)
        XCTAssertEqual(cell.accountGroup?.accounts.first?.id, "codex")
        XCTAssertEqual(cell.headline?.label, "Today", "the ring is still the drawn reading")
    }

    func testAccountsTakeTheNamesGiven() {
        let group = collapse([account("codex"), account("codex-b")],
                             names: ["codex-b": "work@example.com"]).first?.accountGroup
        XCTAssertEqual(group?.accounts.map(\.name), ["codex", "work@example.com"])
    }

    func testALimitPastItsResetIsOpenAgain() throws {
        var blocked = account("codex-b", week: 1, weekResets: -1)
        blocked.block = UsageBlock(reason: "Weekly", resetsAt: now.addingTimeInterval(-1))
        let group = try XCTUnwrap(collapse([
            account("codex", session: 1, status: .stale(since: now), sessionResets: -60),
            blocked,
            account("codex-c", session: 1, status: .stale(since: now))
        ]).first?.accountGroup)
        XCTAssertEqual(group.available, 2)
        XCTAssertEqual(group.accounts.last?.id, "codex-c", "not yet reset")
    }

    func testCurrentReadingsLeadStaleOnesAndALapsedStaleOneTrails() throws {
        let group = try XCTUnwrap(collapse([
            account("codex", session: 0.0, status: .stale(since: now), sessionResets: -60),
            account("codex-b", session: 0.0, week: 0.0, status: .stale(since: now)),
            account("codex-c", session: 0.8),
            account("codex-d", session: 0.9, status: .stale(since: now))
        ]).first?.accountGroup)
        XCTAssertEqual(group.accounts.map(\.id), ["codex-c", "codex-b", "codex-d", "codex"])
    }

    // MARK: - Names

    private func authProfile(_ slug: String, email: String?, alias: String? = nil) -> CodexProfile {
        CodexProfile(slug: slug, configDirectory: URL(fileURLWithPath: "/nonexistent/.codex"),
                     authAccount: CodexAuthAccount(accountKey: slug, email: email, alias: alias,
                                                   active: false))
    }

    func testACodexAuthAccountIsNeverNamedFromTheSharedAuthFile() {
        var read: [String] = []
        let names = AccountGrouping.names(
            for: [account("codex-a"), account("codex-b"), account("codex-c"), account("claude")],
            nickname: { _ in nil }, claudeAddress: { XCTAssertNotEqual($0, "claude", "lone account"); return nil },
            codexProfiles: [authProfile("a", email: "a@example.com", alias: "work"),
                            authProfile("b", email: "b@example.com"),
                            authProfile("c", email: nil)],
            codexEmail: { read.append($0.id); return "active@example.com" })
        XCTAssertEqual(names, ["codex-a": "work", "codex-b": "b@example.com"])
        XCTAssertEqual(read, [])
    }

    func testNamesAreNotResolvedForALoneAccount() {
        let names = AccountGrouping.names(
            for: [account("codex"), account("cursor")],
            nickname: { _ in XCTFail("lone account"); return nil },
            claudeAddress: { _ in nil }, codexProfiles: [], codexEmail: { _ in nil })
        XCTAssertEqual(names, [:])
    }

    func testCollidingNamesFallBackToTheProvidersOwn() {
        let group = collapse([account("codex"), account("codex-b"), account("codex-c")],
                             names: ["codex": "same@example.com", "codex-b": "same@example.com",
                                     "codex-c": "other@example.com"]).first?.accountGroup
        XCTAssertEqual(group?.accounts.map(\.name), ["codex", "codex-b", "other@example.com"])
    }

    func testAFileIsReadAgainOnlyWhenItChanges() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("AccountGrouping-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        var cache = FileReadCache()
        var reads = 0
        let read = { () -> String? in reads += 1; return "x" }
        XCTAssertNil(cache.value(for: url, read: read))
        try Data().write(to: url)
        _ = cache.value(for: url, read: read)
        _ = cache.value(for: url, read: read)
        XCTAssertEqual(reads, 1)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: url.path)
        _ = cache.value(for: url, read: read)
        XCTAssertEqual(reads, 2)
    }

    // MARK: - Preference

    func testGroupingIsOnUntilTurnedOffAndStaysOff() throws {
        let suite = "AccountGroupingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        XCTAssertTrue(preferences.groupsAccountsByProvider)
        preferences.groupsAccountsByProvider = false
        XCTAssertFalse(Preferences(defaults: defaults).groupsAccountsByProvider)
    }

    // MARK: - The notch

    private func model(accounts: Int, screen: CGSize = .zero) -> NotchViewModel {
        let model = NotchViewModel()
        model.screenSize = screen
        model.isExpanded = true
        model.updateSnapshots(collapse((0..<accounts).map {
            account($0 == 0 ? "codex" : "codex-\($0)")
        }))
        return model
    }

    private func session(_ id: String) -> AgentSession {
        AgentSession(id: id, name: id, detail: "", state: .busy, waitingFor: nil, since: now)
    }

    func testTheRingSpeaksForEveryAccountsSessionsAndFetches() throws {
        let model = model(accounts: 3)
        let cell = try XCTUnwrap(model.snapshots.first)
        XCTAssertEqual(model.activity(for: cell)?.sessions.count ?? 0, 0)
        XCTAssertFalse(model.isRefreshing(cell))
        model.sessions = ["codex": [session("a")], "codex-2": [session("b")],
                          "claude": [session("c")]]
        model.refreshing = ["codex-2"]
        XCTAssertEqual(model.activity(for: cell)?.sessions.map(\.id), ["a", "b"])
        XCTAssertTrue(model.isRefreshing(cell))
        XCTAssertEqual(model.refreshTargets(for: cell).map(\.providerID),
                       ["codex", "codex-1", "codex-2"])
    }

    func testAResetForAnyMemberPointsAtTheGroupsRing() {
        let model = NotchViewModel()
        model.updateSnapshots(collapse([account("cursor"), account("codex"), account("codex-b")]))
        let event = UsageResetEvent(providerID: "codex-b", providerName: "Codex",
                                    windowLabel: "Week", glyph: .openai,
                                    previousFraction: 1, currentFraction: 0, resetsAt: nil)
        XCTAssertEqual(model.resetAlertIndex(for: event), 1)
    }

    func testTheGroupCardHeightCountsItsBlocksForTwoAndTwelveAccounts() throws {
        let line = NotchLayout.cardBodyLineHeight
        let block = line + 2 * (line + NotchLayout.barHeight + 2 * NotchLayout.accountRowGap)
        for count in [2, 12] {
            let group = try XCTUnwrap(model(accounts: count).snapshots.first?.accountGroup)
            let header = 2 * NotchLayout.cardPadding
                + max(NotchLayout.glyphSize, NotchLayout.cardTitleLineHeight) + line
            let all = NotchLayout.groupCardHeight(group, plan: .init(accounts: count), sessionCount: 0,
                                                  sessionCap: 3)
            XCTAssertEqual(all, header + NotchLayout.headerToBlock + CGFloat(count) * block
                + CGFloat(count - 1) * (2 * NotchLayout.blockSpacing + NotchLayout.hairline), accuracy: 0.01)
        }
    }

    func testASpentAccountTakesOneLineUntilItOpensAgain() throws {
        var paused = account("codex-e")
        paused.block = UsageBlock(reason: "Paused", resetsAt: nil)
        let group = try XCTUnwrap(collapse([
            account("codex"),
            account("codex-b", session: 1),
            account("codex-c", session: 1, week: 1),
            account("codex-d", status: .needsAuth),
            paused,
            account("codex-f", session: 1, status: .stale(since: now), sessionResets: -60)
        ]).first?.accountGroup)
        let until = Dictionary(uniqueKeysWithValues: group.accounts.map { ($0.id, $0.spentUntil) })
        XCTAssertEqual(until["codex-b"], now.addingTimeInterval(3600))
        // Both have to reset, so it opens with the later one.
        XCTAssertEqual(until["codex-c"], now.addingTimeInterval(86_400))
        // Usable, signed out, blocked without a time, already reset: in full.
        for id in ["codex", "codex-d", "codex-e", "codex-f"] {
            XCTAssertEqual(until[id], .some(nil), id)
        }
        for account in group.accounts {
            let height = NotchLayout.accountBlockHeight(account)
            if account.spentUntil != nil {
                XCTAssertEqual(height, NotchLayout.cardBodyLineHeight, account.id)
            } else {
                XCTAssertGreaterThan(height, NotchLayout.cardBodyLineHeight, account.id)
            }
        }
    }

    func testTwelveAccountsAreCutToWhatTheScreenHolds() throws {
        let model = model(accounts: 12, screen: CGSize(width: 1440, height: 900))
        let cell = try XCTUnwrap(model.snapshots.first)
        let group = try XCTUnwrap(cell.accountGroup)
        for edge in NotchEdge.allCases {
            model.edge = edge
            let shown = model.groupCardPlan(for: cell).accounts
            XCTAssertGreaterThan(shown, 1, "\(edge)")
            XCTAssertLessThan(shown, 12, "\(edge)")
            let height = model.groupCardHeight(for: cell)
            XCTAssertLessThanOrEqual(height, 900, "\(edge)")
            XCTAssertLessThanOrEqual(height, model.maxCardHeight(cellCount: 1), "\(edge)")
            XCTAssertEqual(height, NotchLayout.groupCardHeight(group, plan: .init(accounts: shown),
                                                               sessionCount: 0, sessionCap: 3))
        }
        model.screenSize = CGSize(width: 3000, height: 3000)
        model.edge = .right
        XCTAssertEqual(model.groupCardPlan(for: cell).accounts, 12)
    }

    func testASignedOutAccountSaysSoEvenWithItsLastFiguresKept() {
        XCTAssertNil(NotchLayout.accountNote(account("codex")))
        XCTAssertNil(NotchLayout.accountNote(account("codex", status: .stale(since: now))))
        for status: ProviderStatus in [.needsAuth, .signedOutByOwner, .accessDenied, .error("x")] {
            XCTAssertNotNil(NotchLayout.accountNote(account("codex", status: status)), "\(status)")
        }
    }

    func testALongSessionListTakesRoomFromTheAccountsNotFromTheCard() throws {
        let model = model(accounts: 12, screen: CGSize(width: 1440, height: 900))
        let cell = try XCTUnwrap(model.snapshots.first)
        let without = model.groupCardPlan(for: cell).accounts
        model.sessions = ["codex": (0..<6).map { session("s\($0)") }]
        XCTAssertLessThan(model.groupCardPlan(for: cell).accounts, without)
        XCTAssertLessThanOrEqual(model.groupCardHeight(for: cell), model.maxCardHeight(cellCount: 1))
    }

    func testTokenDurationsAreTranslatedAndEnglishIsUnchanged() {
        defer { L10n.testLocale = nil }
        L10n.testLocale = Locale(identifier: "en")
        XCTAssertEqual([22_200, 21_600, 2_700].map { UsageFormat.duration(seconds: $0) },
                       ["6h 10m", "6h", "45m"])
        XCTAssertEqual(UsageFormat.duration(seconds: 21_900), "6h 5m")
        XCTAssertEqual(UsageFormat.days(4), "4d")
        L10n.testLocale = Locale(identifier: "tr")
        XCTAssertEqual([22_200, 21_600, 2_700].map { UsageFormat.duration(seconds: $0) },
                       ["6 sa 10 dk", "6 sa", "45 dk"])
        XCTAssertEqual(UsageFormat.days(4), "4 gün")
    }

    func testAClickSkipsAccountsThatJustAnswered() throws {
        let model = model(accounts: 3)
        let cell = try XCTUnwrap(model.snapshots.first)
        let ids = { (ages: [String: TimeInterval]) in
            model.refreshTargets(for: cell,
                                 lastFetched: { ages[$0].map { self.now.addingTimeInterval(-$0) } },
                                 now: self.now).map(\.id)
        }
        XCTAssertEqual(ids(["codex": 5, "codex-1": 25]), ["codex-1", "codex-2"])
        XCTAssertEqual(ids(["codex": 5, "codex-1": 1, "codex-2": 19]), ["codex"])
    }

    func testTheShortNotesFitThreeLinesAtLargerText() {
        defer { L10n.testLocale = nil }
        for language in ["en", "tr"] {
            L10n.testLocale = Locale(identifier: language)
            for status: ProviderStatus in [.needsAuth, .accessDenied] {
                let note = NotchLayout.accountNote(account("codex", status: status))!
                XCTAssertLessThanOrEqual(
                    NotchLayout.bodyTextHeight(note, scale: 1.5),
                    3 * NotchLayout.cardBodyLineHeight(scale: 1.5), "\(language): \(note)")
            }
        }
        XCTAssertEqual(NotchLayout.accountNote(account("codex", status: .needsAuth)),
                       "Çıkış yapılmış — Ayarlar'dan yeniden giriş yapın")
    }

    func testALongMessageIsGivenAllTheLinesItNeeds() {
        let failed = account("codex", status: .error(String(repeating: "long reason ", count: 20)))
        XCTAssertGreaterThan(NotchLayout.accountNoteHeight(failed),
                             4 * NotchLayout.cardBodyLineHeight)
    }

    func testAHoveredGroupFallingToOneAccountStaysHovered() {
        let model = NotchViewModel()
        model.updateSnapshots(collapse([account("cursor"), account("codex"), account("codex-b")]))
        model.hoveredIndex = 1
        model.updateSnapshots(collapse([account("cursor"), account("codex-b")]))
        XCTAssertEqual(model.hoveredSnapshot?.id, "codex-b")
        XCTAssertNil(model.hoveredSnapshot?.accountGroup)
        model.updateSnapshots(collapse([account("cursor"), account("codex"), account("codex-b")]))
        XCTAssertEqual(model.hoveredSnapshot?.id, "group:codex")
    }

    func testATextSizeChangeRelaysThePanel() {
        let controller = NotchWindowController()
        defer { controller.retire() }
        controller.model.updateSnapshots(collapse([account("codex"), account("codex-b")]))
        controller.apply(typographyScale: 1)
        XCTAssertEqual(controller.model.screenSize, .zero)
        controller.apply(typographyScale: 1.5)
        XCTAssertNotEqual(controller.model.screenSize, .zero, "relocate reads the screen")
    }

    func testTheCountDoesNotChangeTheCellsSize() throws {
        let cell = try XCTUnwrap(model(accounts: 2).snapshots.first)
        let size = { (snapshot: ProviderSnapshot) in
            NSHostingView(rootView: ProviderCell(snapshot: snapshot)).fittingSize
        }
        var plain = cell
        plain.accountGroup = nil
        XCTAssertEqual(size(cell), size(plain))
        XCTAssertTrue(ProviderCell(snapshot: cell).accessibilityText.hasSuffix("2 of 2 available"))
    }
}
