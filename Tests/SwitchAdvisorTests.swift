import XCTest
@testable import Codenotch

final class SwitchAdvisorTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func account(_ id: String, _ used: Double, weekly: Double = 0.1,
                         reset: TimeInterval = 3600, status: ProviderStatus = .ok,
                         identity: String? = nil) -> ProviderSnapshot {
        var snapshot = ProviderSnapshot(
            id: id, displayName: id, glyph: .claude, fidelity: .official, status: status,
            windows: [LimitWindow(id: "session", label: "5h", usedFraction: used,
                                  resetsAt: now.addingTimeInterval(reset), duration: 5 * 3600),
                      LimitWindow(id: "weekly_all", label: "Week", usedFraction: weekly,
                                  resetsAt: now.addingTimeInterval(86_400), duration: 7 * 86_400)],
            headlineID: "session", weeklyID: "weekly_all")
        snapshot.accountIdentity = identity
        return snapshot
    }

    /// A first reading at 50%, then `second`.
    private func run(_ second: [ProviderSnapshot], first: Double = 0.5,
                     advisor: inout SwitchAdvisor, busy: Set<String> = [],
                     enabled: Bool = true) -> [SwitchSuggestion] {
        var opening = second
        opening[0] = account(second[0].id, first, identity: second[0].accountIdentity)
        XCTAssertEqual(advisor.observe(opening, busy: busy, now: now), [])
        return advisor.observe(second, busy: busy, enabled: enabled, now: now)
    }

    func testSuggestsTheAccountWithRoomOncePerPeriodAndAcrossRestarts() throws {
        var advisor = SwitchAdvisor()
        let snapshots = [account("claude", 0.9), account("claude-work", 0.37)]
        let found = run(snapshots, advisor: &advisor)
        let suggestion = try XCTUnwrap(found.first)
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(suggestion.toID, "claude-work")
        XCTAssertEqual(suggestion.usedPercent, 90)
        XCTAssertEqual(suggestion.otherPercent, 37)
        XCTAssertEqual(advisor.observe([account("claude", 0.95), snapshots[1]], busy: [], now: now), [])

        var restarted = SwitchAdvisor(sent: advisor.sent)
        XCTAssertEqual(run(snapshots, advisor: &restarted), [])
        // The next period is announced again, a drifting reset time is not.
        XCTAssertEqual(restarted.observe([account("claude", 0.92, reset: 3700), snapshots[1]],
                                         busy: ["claude"], now: now), [])
        XCTAssertEqual(restarted.observe([account("claude", 0.93, reset: 3600 + 5 * 3600), snapshots[1]],
                                         busy: [], now: now).count, 1)
    }

    func testNoAlertWithoutACandidate() {
        for other in [account("claude-work", 0.85), account("claude-work", 0.1, weekly: 0.8),
                      account("claude-work", 0.1, status: .stale(since: now)),
                      account("claude-work", 0.1, status: .needsAuth), account("codex", 0.1)] {
            var advisor = SwitchAdvisor()
            XCTAssertEqual(run([account("claude", 0.95), other], advisor: &advisor), [])
        }
    }

    func testNotOnTheFirstReadingNorFromAStaleOne() {
        var advisor = SwitchAdvisor()
        let other = account("claude-work", 0.1)
        for _ in 0..<3 {
            XCTAssertEqual(advisor.observe([account("claude", 0.95), other], busy: ["claude"], now: now), [])
        }
        XCTAssertEqual(advisor.observe([account("claude", 0.99, status: .stale(since: now)), other],
                                       busy: ["claude"], now: now), [])
        // The stale reading dropped the baseline, so this one only records.
        XCTAssertEqual(advisor.observe([account("claude", 0.99), other], busy: ["claude"], now: now), [])
    }

    func testAnIdleUnchangedAccountIsQuietAndSettingOffIsQuiet() {
        var advisor = SwitchAdvisor()
        XCTAssertEqual(run([account("claude", 0.91), account("claude-work", 0.1)], first: 0.95,
                           advisor: &advisor), [])
        var off = SwitchAdvisor()
        XCTAssertEqual(run([account("claude", 0.95), account("claude-work", 0.1)], advisor: &off,
                           enabled: false), [])
    }

    func testAnotherLoginIsAFirstReadingAndATwinIsNoCandidate() {
        var advisor = SwitchAdvisor()
        let other = account("claude-work", 0.1, identity: "b")
        XCTAssertEqual(advisor.observe([account("claude", 0.6, identity: "a"), other], busy: ["claude"], now: now), [])
        XCTAssertEqual(advisor.observe([account("claude", 0.95, identity: "c"), other], busy: ["claude"], now: now), [])

        var twins = SwitchAdvisor()
        XCTAssertEqual(run([account("claude", 0.95, identity: "a"),
                            account("claude-work", 0.95, identity: "a")], advisor: &twins), [])
    }

    func testAMergedThresholdAlertIsCovered() {
        var advisor = SwitchAdvisor()
        let found = run([account("claude", 0.9), account("claude-work", 0.1)], advisor: &advisor)
        XCTAssertTrue(SwitchAdvisor.covers(found, providerID: "claude", windowLabel: "5h"))
        XCTAssertFalse(SwitchAdvisor.covers(found, providerID: "claude", windowLabel: "Week"))
        XCTAssertFalse(SwitchAdvisor.covers(found, providerID: "claude-work", windowLabel: "5h"))
    }

    func testAnAddressIsShortened() {
        XCTAssertEqual(SwitchAdvisor.shortName("myfrother@example.com"), "myfrother")
        XCTAssertEqual(SwitchAdvisor.shortName("Claude (a.b@example.co.uk)"), "Claude (a.b)")
        XCTAssertEqual(SwitchAdvisor.shortName("work"), "work")
    }
}
