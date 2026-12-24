import XCTest
@testable import Codenotch

@MainActor
final class GroupUsageTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Istanbul")!
        return calendar
    }()
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// The key of the day `ago` days before `now`.
    private func day(_ ago: Int) -> String {
        CodexTokenUsage.dayKey(for: calendar.date(byAdding: .day, value: -ago, to: now)!,
                               calendar: calendar)
    }

    private func usage(_ days: [Int: Int], lifetime: Int? = nil, peak: Int? = nil,
                       chat: Double? = nil, current: Int? = nil, longest: Int? = nil) -> CodexTokenUsage {
        CodexTokenUsage(
            summary: .init(lifetimeTokens: lifetime, peakDailyTokens: peak,
                           longestRunningTurnSeconds: chat, currentStreakDays: current,
                           longestStreakDays: longest),
            dailyUsageBuckets: days.map { .init(startDate: day($0.key), tokens: $0.value) })
    }

    private func merged(_ usages: CodexTokenUsage...) -> CodexTokenUsage? {
        GroupUsage.merged(usages, now: now, calendar: calendar)
    }

    private func member(_ id: String, usage: CodexTokenUsage? = nil) -> ProviderSnapshot {
        var snapshot = ProviderSnapshot(id: id, displayName: id, glyph: .claude, fidelity: .official,
                                        status: .ok, windows: [
            LimitWindow(id: "primary", label: "5h", usedFraction: 0.2,
                        resetsAt: now.addingTimeInterval(3600), duration: 5 * 3600)
        ], headlineID: "primary")
        snapshot.tokenUsage = usage
        return snapshot
    }

    func testTwoAccountsAreAddedUp() throws {
        let both = try XCTUnwrap(merged(
            usage([0: 10, 1: 50], lifetime: 1000, peak: 90, chat: 30),
            usage([1: 60, 2: 5], lifetime: 500, peak: 70, chat: 80)))
        XCTAssertEqual(both.dailyUsageBuckets.map(\.tokens), [5, 110, 10])
        XCTAssertEqual(both.summary?.lifetimeTokens, 1500)
        XCTAssertEqual(both.summary?.longestRunningTurnSeconds, 80)
        // The summed day beats either account's own peak.
        XCTAssertEqual(both.summary?.peakDailyTokens, 110)
        XCTAssertEqual(both.usageToday(now: now, calendar: calendar), 10)
        XCTAssertEqual(merged(usage([0: 1], peak: 900), usage([0: 1]))?.summary?.peakDailyTokens, 900)
    }

    func testOneAccountsUsageComesBackAsItIs() {
        let one = usage([0: 10, 3: 4], lifetime: 9, current: 7)
        XCTAssertEqual(merged(one), one)
        XCTAssertNil(merged())
        XCTAssertEqual(GroupUsage.usage(of: [member("a", usage: one), member("b")],
                                        now: now, calendar: calendar), one)
    }

    func testWhatNoAccountReportsStaysMissing() throws {
        let both = try XCTUnwrap(merged(usage([1: 10], lifetime: 100), usage([2: 5])))
        XCTAssertEqual(both.summary?.lifetimeTokens, 100)
        XCTAssertNil(both.summary?.longestRunningTurnSeconds)
        XCTAssertNil(both.usageToday(now: now, calendar: calendar))

        let none = try XCTUnwrap(merged(CodexTokenUsage(), CodexTokenUsage()))
        XCTAssertNil(none.summary?.lifetimeTokens)
        XCTAssertNil(none.summary?.peakDailyTokens)
        XCTAssertNil(none.summary?.currentStreakDays)
        XCTAssertNil(none.summary?.longestStreakDays)
    }

    func testTodayIsPendingOnlyIfEveryAccountIs() throws {
        let one = try XCTUnwrap(merged(usage([0: 0]), usage([1: 5])))
        XCTAssertEqual(one.usageToday(now: now, calendar: calendar), 0)
    }

    func testStreaksRunThroughTheDaysAnyAccountWorked() throws {
        // Alternating days: neither alone has a streak, together they do.
        let both = try XCTUnwrap(merged(
            usage([0: 1, 2: 1, 4: 1], current: 1, longest: 1),
            usage([1: 1, 3: 1, 5: 0, 8: 1, 9: 1], current: 0, longest: 2)))
        XCTAssertEqual(both.summary?.currentStreakDays, 5)
        XCTAssertEqual(both.summary?.longestStreakDays, 5)
    }

    func testALongerStreakThanTheDaysCoverStands() throws {
        let both = try XCTUnwrap(merged(usage([0: 1], current: 40, longest: 90),
                                        usage([1: 1], current: 2, longest: 3)))
        XCTAssertEqual(both.summary?.currentStreakDays, 40)
        XCTAssertEqual(both.summary?.longestStreakDays, 90)
    }

    func testARunThatEndedBeforeYesterdayIsNotCurrent() throws {
        let both = try XCTUnwrap(merged(usage([2: 1]), usage([3: 1])))
        XCTAssertEqual(both.summary?.currentStreakDays, 0)
        XCTAssertEqual(both.summary?.longestStreakDays, 2)
    }

    func testASharedTranscriptsFolderIsCountedOnce() {
        let shared = usage([0: 10], lifetime: 10)
        let own = usage([0: 1], lifetime: 1)
        let counted = GroupUsage.usage(of: [member("a"), member("b"), member("c")], local: { id in
            id == "c" ? (own, "/other") : (shared, "/shared")
        }, now: now, calendar: calendar)
        XCTAssertEqual(counted?.summary?.lifetimeTokens, 11)
    }

    func testTranscriptsAreNotAddedToTheServersFigures() {
        let server = usage([0: 10], lifetime: 10)
        let counted = GroupUsage.usage(of: [member("codex", usage: server), member("codex-b")],
                                       local: { _ in (server, "/shared") },
                                       now: now, calendar: calendar)
        XCTAssertEqual(counted, server)
    }

    func testCollapsingKeepsEachAccountsUsageAndAddsThemUp() throws {
        let members = [member("codex", usage: usage([0: 10], lifetime: 10)),
                       member("codex-b", usage: usage([0: 5], lifetime: 5))]
        let cell = try XCTUnwrap(AccountGrouping.collapse(members, judging: members, now: now).first)
        XCTAssertNil(cell.tokenUsage)
        XCTAssertEqual(cell.accountGroup?.usage?.summary?.lifetimeTokens, 15)
        XCTAssertEqual(cell.accountGroup?.accounts.compactMap(\.snapshot.tokenUsage?.summary?.lifetimeTokens).sorted(),
                       [5, 10])
    }

    // MARK: Projects

    private func work(_ project: String, _ weight: Double, _ cost: Double?) -> ProjectWork {
        ProjectWork(project: project, weight: weight, cost: cost)
    }

    private func member(_ id: String, folder: String? = nil, perToken: Bool = false,
                        from: Int = 0, range: CostRange = .weekly,
                        readsQuota: Bool = false, knowsPrice: Bool = false,
                        _ projects: [ProjectWork]?) -> GroupMember {
        GroupMember(id: id, folder: folder ?? "/" + id, billsPerToken: perToken,
                    work: projects.map { PeriodWork(range: range, from: from, projects: $0,
                                                    readsQuota: readsQuota, knowsPrice: knowsPrice) })
    }

    func testProjectsAreSharesOfTheGroupsTokens() {
        let rows = GroupUsage.projects([
            member("a", [work("x", 30, 3), work("y", 10, 1)]),
            member("b", [work("x", 20, 2), work("z", 40, 4)])
        ])
        XCTAssertEqual(rows.map(\.project), ["x", "z", "y"])
        XCTAssertEqual(rows.map(\.pct), [50, 40, 10])
        XCTAssertEqual(rows.map(\.cost), [5, 4, 1])
    }

    func testAProjectHasNoPriceUnlessEveryFolderOnItDoes() {
        let rows = GroupUsage.projects([
            member("a", [work("x", 1, 3), work("y", 1, 1)]),
            member("b", [work("x", 1, nil)])
        ])
        XCTAssertNil(rows.first { $0.project == "x" }?.cost)
        XCTAssertEqual(rows.first { $0.project == "y" }?.cost, 1)
    }

    func testOtherHasNoPriceWhenOneOfItsProjectsHasNone() {
        let projects = (0..<7).map { work("p\($0)", Double(10 - $0), $0 == 6 ? nil : 1) }
        let rows = GroupUsage.projects([member("a", projects)])
        XCTAssertEqual(rows.count, CostSection.maxRows)
        XCTAssertEqual(rows.last?.mergedCount, 3)
        XCTAssertNil(rows.last?.cost)
        XCTAssertEqual(rows.reduce(0) { $0 + $1.pct }, 100, accuracy: 0.001)
    }

    func testASharedFolderCountsItsTokensOnceAndEachAccountsPlanMoney() {
        let rows = GroupUsage.projects([
            member("a", folder: "/shared", [work("x", 1, 3), work("y", 1, 1)]),
            member("b", folder: "/shared", [work("x", 1, 4), work("y", 1, nil)]),
            member("c", [work("z", 2, 1)])
        ])
        XCTAssertEqual(rows.map(\.project), ["z", "x", "y"])
        XCTAssertEqual(rows.map(\.pct), [50, 25, 25])
        XCTAssertEqual(rows.map(\.cost), [1, 7, nil])
    }

    func testAnIdleAccountDoesNotHideWhatTheOtherSpentInTheirFolder() {
        let busy = member("a", folder: "/shared", readsQuota: true, knowsPrice: true,
                          [work("x", 1, 3), work("y", 1, nil)])
        // Spent nothing: its quota has a price, and none of it went here.
        let idle = member("b", folder: "/shared", readsQuota: true, knowsPrice: true,
                          [work("x", 1, nil), work("y", 1, nil)])
        XCTAssertEqual(GroupUsage.projects([busy, idle]).map(\.cost), [3, nil])
        // Never read, so nothing is known of it.
        let unread = member("b", folder: "/shared", [work("x", 1, nil), work("y", 1, nil)])
        XCTAssertEqual(GroupUsage.projects([busy, unread]).map(\.cost), [3, nil])
        // Read, but on a plan with no known price: the sum would be a part.
        let unknown = member("b", folder: "/shared", readsQuota: true,
                             [work("x", 1, nil), work("y", 1, nil)])
        XCTAssertEqual(GroupUsage.projects([busy, unknown]).map(\.cost), [nil, nil])
    }

    func testMoneyBilledByTheTokenCountsOncePerFolder() {
        let rows = GroupUsage.projects([
            member("a", folder: "/shared", perToken: true, [work("x", 1, 10)]),
            member("b", folder: "/shared", perToken: true, [work("x", 1, 10)]),
            member("c", folder: "/shared", [work("x", 1, 2)])
        ])
        XCTAssertEqual(rows.map(\.cost), [12])
    }

    func testTheSharedWindowIsTheEarliestWhateverTheOrder() {
        let early = member("b", folder: "/shared", from: 100, [work("x", 3, 1), work("y", 1, 1)])
        let late = member("a", folder: "/shared", from: 200, [work("x", 1, 1)])
        XCTAssertEqual(GroupUsage.projects([early, late]), GroupUsage.projects([late, early]))
        XCTAssertEqual(GroupUsage.projects([late, early]).map(\.pct), [75, 25])
    }

    // MARK: Changing tabs

    func testTheListIsSwappedOnceWhenEveryAccountHasReadForTheTab() throws {
        let old = GroupProjects(rows: [ProjectCost(project: "old", pct: 100)], range: .weekly)
        let slow = member("b", range: .weekly, [work("w", 1, 1)])
        let first = GroupUsage.list(after: old, selected: .month, members: [
            member("a", range: .month, [work("x", 1, 1)]), slow], overdue: false)
        XCTAssertTrue(first.waiting)
        XCTAssertEqual(first.list?.rows, old.rows)
        XCTAssertEqual(first.list?.range, .month)

        let second = GroupUsage.list(after: first.list, selected: .month, members: [
            member("a", range: .month, [work("x", 1, 1)]),
            member("b", range: .month, [work("y", 1, 1)])], overdue: false)
        XCTAssertFalse(second.waiting)
        XCTAssertEqual(second.list?.rows.map(\.project), ["x", "y"])
    }

    func testNothingIsListedBeforeEveryAccountHasAnswered() {
        let half = [member("a", [work("x", 1, 1)]), member("b", nil)]
        XCTAssertNil(GroupUsage.list(after: nil, selected: .weekly, members: half, overdue: false).list)
        XCTAssertEqual(GroupUsage.list(after: nil, selected: .weekly, members: half, overdue: true)
            .list?.rows.map(\.project), ["x"])
    }

    func testAnAccountThatNeverAnswersIsNotWaitedForForever() throws {
        let model = NotchViewModel()
        var members = [member("codex", [work("x", 1, 1)]), member("codex-b", nil)]
        var tab = CostRange.weekly
        model.groupRangeSource = { tab }
        model.storeGroupRange = { tab = $0 }
        model.groupMemberSource = { _, _ in members }
        let snapshots = [self.member("codex"), self.member("codex-b")]
        model.updateSnapshots(AccountGrouping.collapse(snapshots, judging: snapshots, now: now))
        let cell = try XCTUnwrap(model.snapshots.first)
        XCTAssertNil(model.groupProjects(for: cell))

        model.refreshGroupProjects(at: Date().addingTimeInterval(model.groupAnswerTimeout + 1))
        XCTAssertEqual(model.groupProjects(for: cell)?.rows.map(\.project), ["x"])

        members = [member("codex", range: .month, [work("m", 1, 1)]),
                   member("codex-b", range: .weekly, [work("w", 1, 1)])]
        model.selectGroupRange(.month)
        XCTAssertEqual(model.groupProjects(for: cell)?.range, .month)
        XCTAssertEqual(model.groupProjects(for: cell)?.rows.map(\.project), ["x"])
    }

    // MARK: Reloads

    func testAReloadThatFinishesLateIsDropped() {
        var gate = ReloadGate()
        let first = gate.issue(), second = gate.issue()
        XCTAssertTrue(gate.accept(second))
        XCTAssertFalse(gate.accept(first))

        // Read for a tab since left, even though it arrives before its successor.
        let before = gate.issue()
        gate.supersede()
        let after = gate.issue()
        XCTAssertFalse(gate.accept(before))
        XCTAssertTrue(gate.accept(after))

        // A reload merely overtaken is still shown, so indexing cannot starve it.
        let earlier = gate.issue()
        _ = gate.issue()
        XCTAssertTrue(gate.accept(earlier))
    }

    func testAnUnchangedReloadAnnouncesNothing() async throws {
        let model = CostModel(account: CostAccount(
            id: "claude-unchanged-\(UUID().uuidString)", provider: "claude", name: "Test",
            configDirectory: FileManager.default.temporaryDirectory))
        func read(_ count: Int) async throws {
            for _ in 0..<500 where model.gate.accepted < count {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertEqual(model.gate.accepted, count)
        }
        model.groupRange = .month
        try await read(1)
        var events = 0
        let watching = model.objectWillChange.sink { events += 1 }
        model.reload()
        try await read(2)
        XCTAssertEqual(events, 0)
        watching.cancel()
    }

    func testABurstOfChangesIsOneEvent() async throws {
        // Lets whatever earlier tests left pending go by.
        try await Task.sleep(nanoseconds: 300_000_000)
        var events = 0
        let watching = CostModels.anyChange.sink { events += 1 }
        for _ in 0..<5 { CostModels.changed.send() }
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(events, 1)
        watching.cancel()
    }

    // MARK: Height

    private func group(_ count: Int, usage: CodexTokenUsage?) throws -> AccountGroup {
        let members = (0..<count).map { member($0 == 0 ? "codex" : "codex-\($0)",
                                               usage: $0 == 0 ? usage : nil) }
        return try XCTUnwrap(AccountGrouping.collapse(members, judging: members, now: now)
            .first?.accountGroup)
    }

    private func height(_ group: AccountGroup, _ plan: NotchLayout.GroupCardPlan) -> CGFloat {
        NotchLayout.groupCardHeight(group, plan: plan, sessionCount: 0, sessionCap: 3)
    }

    func testEachSectionAddsWhatTheSingleCardAddsForIt() throws {
        let group = try group(2, usage: usage([0: 1]))
        let bare = height(group, .init(accounts: 2))
        func single(tokens: Bool, rows: Int) -> CGFloat {
            NotchLayout.cardHeight(windowCount: 0, hasTokenUsage: tokens, costRows: rows)
        }
        let base = single(tokens: false, rows: 0)
        XCTAssertEqual(height(group, .init(accounts: 2, showsTokens: true)) - bare,
                       single(tokens: true, rows: 0) - base, accuracy: 0.01)
        XCTAssertEqual(height(group, .init(accounts: 2, projectRows: 3)) - bare,
                       single(tokens: false, rows: 3) - base, accuracy: 0.01)
    }

    func testAShortScreenLosesProjectsThenTokensThenAccounts() throws {
        let group = try group(8, usage: usage([0: 1]))
        let whole = height(group, .init(accounts: 8, showsTokens: true, projectRows: CostSection.maxRows))
        let tokens = height(group, .init(accounts: 8, showsTokens: true))
        let bare = height(group, .init(accounts: 8))
        func plan(_ budget: CGFloat) -> NotchLayout.GroupCardPlan {
            NotchLayout.groupCardPlan(group, cardBudget: budget, sessionCount: 0, sessionCap: 3,
                                      projectRows: 2)
        }
        XCTAssertEqual(plan(whole), .init(accounts: 8, showsTokens: true, projectRows: 2))
        XCTAssertEqual(plan(whole - 1), .init(accounts: 8, showsTokens: true))
        XCTAssertEqual(plan(tokens - 1), .init(accounts: 8))
        let cut = plan(bare - 1)
        XCTAssertLessThan(cut.accounts, 8)
        XCTAssertFalse(cut.showsTokens)
        XCTAssertNil(cut.projectRows)
        XCTAssertLessThanOrEqual(height(group, cut), bare - 1)
    }

    func testElsewhereCannotMakeTheListLongerThanTheRoomForIt() throws {
        let projects = (0..<5).map { work("p\($0)", 1, 1) } + [work(CostStore.unexplainedKey, 1, nil)]
        let rows = GroupUsage.projects([member("a", projects)])
        XCTAssertGreaterThan(rows.count, CostSection.maxRows)
        let model = NotchViewModel()
        let members = [member("codex"), member("codex-b")]
        model.groupRangeSource = { .weekly }
        model.groupMemberSource = { [self] _, _ in [member("a", projects)] }
        model.updateSnapshots(AccountGrouping.collapse(members, judging: members, now: now))
        let cell = try XCTUnwrap(model.snapshots.first)
        XCTAssertGreaterThan(rows.count, CostSection.maxRows)
        XCTAssertEqual(model.groupCardPlan(for: cell).projectRows, CostSection.maxRows)
    }

    func testTheViewModelMeasuresTheProjectsItIsGiven() throws {
        let model = NotchViewModel()
        model.isExpanded = true
        let members = [member("codex"), member("codex-b")]
        model.updateSnapshots(AccountGrouping.collapse(members, judging: members, now: now))
        let cell = try XCTUnwrap(model.snapshots.first)
        let without = model.groupCardHeight(for: cell)
        var projects = [work("x", 9, 1)]
        model.groupRangeSource = { .weekly }
        model.groupMemberSource = { [self] _, _ in [member("a", projects)] }
        model.refreshGroupProjects()
        let one = model.groupCardHeight(for: cell)
        XCTAssertGreaterThan(one, without)
        XCTAssertGreaterThan(model.maxCardHeight(cellCount: 1), one)
        projects.append(work("y", 1, 1))
        model.refreshGroupProjects()
        XCTAssertGreaterThan(model.groupCardHeight(for: cell), one)
        // Nothing on a tab still leaves the tabs.
        projects = []
        model.refreshGroupProjects()
        XCTAssertGreaterThan(model.groupCardHeight(for: cell), without)
    }
}
