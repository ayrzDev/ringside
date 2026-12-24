import AppKit
import Combine
import SwiftUI

/// Which updates to the usage store's snapshots the cost layer acts on.
///
/// `snapshots` is republished whenever any provider lands, which for a local
/// runtime is once a second, reading or no reading. Acting on each of those
/// wrote a row per window to every account's database and re-ran its queries,
/// for numbers that had not moved. Only a quota can feed the cost layer, so
/// only a change among the usage providers counts as one.
///
/// The heartbeat is there for `CostStore.currentPeriod`, which spreads what it
/// cannot attribute over the turns up to the latest sample, and for anything
/// else that waits on the next pass: a changed price, a new profile. It keeps
/// them at the pace of a usage poll. It is not a timer: the first update after
/// it has elapsed passes, whichever provider that update came from.
struct CostReadingGate {
    static let heartbeat: TimeInterval = 15

    private var last: [ProviderSnapshot]?
    private var passedAt = Date.distantPast

    mutating func admits(_ snapshots: [ProviderSnapshot], at now: Date = Date()) -> Bool {
        let readings = snapshots.filter { $0.kind == .usage }
        guard readings != last || now.timeIntervalSince(passedAt) >= Self.heartbeat else { return false }
        last = readings
        passedAt = now
        return true
    }
}

/// Where the cost layer plugs into the app: the cost models watch the usage
/// store's snapshots, a Claude card borrows the token chart the Codex card
/// has, and the Activity window opens from the menu.
@MainActor
enum Costs {
    private static var subscription: AnyCancellable?
    private static var gate = CostReadingGate()
    private static var activityWindow: NSWindow?

    /// What a Claude login's card gains before the notch draws it: the daily
    /// token chart and summary the Codex server publishes for Codex, built
    /// here from the transcripts Claude Code writes.
    static func decorate(_ snapshot: ProviderSnapshot) -> ProviderSnapshot {
        // The suite compares cells to what it fed in; the machine's own
        // accounts and transcripts must not leak into that.
        guard !Runtime.isUnderTest else { return snapshot }
        // A grouped cell has no cost model of its own: its accounts do. Their
        // snapshots stay as published, so this can be run again when the
        // transcripts have been read further.
        if let group = snapshot.accountGroup {
            var snapshot = snapshot
            snapshot.accountGroup?.usage = GroupUsage.usage(of: group.accounts.map(\.snapshot)) { id in
                guard let model = CostModels.model(for: id), let usage = model.tokenUsage else { return nil }
                return (usage, model.folder)
            }
            return snapshot
        }
        guard snapshot.tokenUsage == nil,
              let usage = CostModels.model(for: snapshot.id)?.tokenUsage else { return snapshot }
        var snapshot = snapshot
        snapshot.tokenUsage = usage
        return snapshot
    }

    /// The chosen tab of the grouped cards' project lists, the same on every
    /// display and apart from the single cards'.
    static var groupRange: CostRange {
        get {
            let saved = CostRange(rawValue: UserDefaults.standard.string(forKey: "groupCostRange") ?? "")
            return saved.flatMap { CostSection.tabs.contains($0) ? $0 : nil } ?? .weekly
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "groupCostRange") }
    }

    /// The accounts of a group with transcripts on this Mac, each asked to read
    /// for `range`. An account without them is never waited for.
    static func groupMembers(_ group: AccountGroup, range: CostRange) -> [GroupMember] {
        group.accounts.compactMap { CostModels.model(for: $0.id) }
            .filter { $0.tokenUsage != nil }
            .map { model in
                model.groupRange = range
                return GroupMember(id: model.account.id, folder: model.folder,
                                   billsPerToken: model.account.billing == .api,
                                   creditBacked: model.creditBacked, work: model.work)
            }
    }

    static func attach(to store: UsageStore) {
        _ = PlanCatalog.shared
        _ = PriceTable.shared
        _ = CostAccountStore.shared
        subscription = store.$snapshots
            .receive(on: RunLoop.main)
            .sink { snapshots in
                guard gate.admits(snapshots) else { return }
                CostAccountStore.shared.rediscover()
                CostModels.all.forEach { $0.observe(snapshots) }
            }
    }

    static func showActivity() {
        if activityWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable],
                             backing: .buffered, defer: false)
            w.title = L10n.t("Activity")
            w.minSize = NSSize(width: 900, height: 560)
            w.contentViewController = NSHostingController(rootView: TimelinePane().frame(minWidth: 900, minHeight: 560))
            w.isReleasedWhenClosed = false
            w.center()
            activityWindow = w
        }
        NSApp.activate(ignoringOtherApps: true)
        activityWindow?.makeKeyAndOrderFront(nil)
    }
}
