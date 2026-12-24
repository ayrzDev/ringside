import Foundation

/// "This account is nearly used up, and that one has room."
struct SwitchSuggestion: Equatable {
    let fromID: String
    let fromName: String
    let toID: String
    let toName: String
    let familyTitle: String
    let glyph: ProviderGlyph
    /// Every window that brought this about, so an alert about one of them can
    /// be folded into this message.
    let windowLabels: Set<String>
    let usedPercent: Int
    let otherPercent: Int

    var title: String { L10n.t("\(familyTitle): switch account") }
    var state: String { L10n.t("\(fromName) is at \(usedPercent)%") }
    var room: String { L10n.t("\(toName) has room (\(otherPercent)% used)") }
    var body: String { L10n.t("\(fromName) is at \(usedPercent)%. \(toName) has room (\(otherPercent)% used).") }
}

/// Decides when to suggest another account, and which. Fed every publication of
/// the store; keeps what it has seen, and what it has said, per account and
/// window period.
struct SwitchAdvisor {
    static let full = 0.9
    static let room = 0.8

    private struct Reading {
        var current: [String: Double]
        var previous: [String: Double]
        /// Until a figure differs from the first one seen, it is still the
        /// first reading, however often it is published.
        var changed = false
        var identity: String?
    }

    private var readings: [String: Reading] = [:]
    /// "account|window" to the reset time of the period already announced, or
    /// zero where there is none. The only part that outlives the app.
    private(set) var sent: [String: Double]

    init(sent: [String: Double] = [:]) {
        self.sent = sent
    }

    /// `busy` holds the accounts with a session now; `names`, what the grouped
    /// card calls them.
    mutating func observe(_ snapshots: [ProviderSnapshot], busy: Set<String>,
                          names: [String: String] = [:],
                          enabled: Bool = true,
                          isMuted: (String) -> Bool = { _ in false },
                          now: Date = Date()) -> [SwitchSuggestion] {
        var found: [SwitchSuggestion] = []
        for snapshot in snapshots {
            guard let family = AccountGrouping.family(forProviderID: snapshot.id),
                  snapshot.kind != .localRuntime else { continue }
            // An old reading is neither news nor a baseline.
            guard Self.isCurrent(snapshot) else {
                readings[snapshot.id] = nil
                continue
            }
            let windows = NotchLayout.accountWindows(snapshot)
            let figures = Dictionary(windows.map { ($0.id, $0.usedFraction ?? 0) },
                                     uniquingKeysWith: { first, _ in first })
            guard !figures.isEmpty else { continue }
            guard var reading = readings[snapshot.id], reading.identity == snapshot.accountIdentity else {
                readings[snapshot.id] = Reading(current: figures, previous: figures,
                                                identity: snapshot.accountIdentity)
                continue
            }
            if figures != reading.current {
                reading.previous = reading.current
                reading.current = figures
                reading.changed = true
            }
            readings[snapshot.id] = reading

            for window in windows where window.resetsAt == nil && (window.usedFraction ?? 0) < Self.full {
                sent[key(snapshot, window)] = nil
            }
            let due = windows.filter { window in
                (window.usedFraction ?? 0) >= Self.full
                    && (window.resetsAt.map { $0 > now } ?? true)
                    && !wasSent(snapshot, window, now: now)
            }
            let rose = reading.current.contains { id, value in
                reading.previous[id].map { value > $0 } ?? false
            }
            guard enabled, !due.isEmpty, reading.changed, rose || busy.contains(snapshot.id),
                  !isMuted(snapshot.id),
                  let other = candidate(besides: snapshot, in: family, snapshots, now: now)
            else { continue }

            for window in due { sent[key(snapshot, window)] = window.resetsAt?.timeIntervalSince1970 ?? 0 }
            var from = Self.shortName(names[snapshot.id] ?? snapshot.displayName)
            var to = Self.shortName(names[other.id] ?? other.displayName)
            // Two addresses with one name before the @ cannot be told apart.
            if from == to {
                from = Self.shortName(snapshot.displayName)
                to = Self.shortName(other.displayName)
            }
            found.append(SwitchSuggestion(
                fromID: snapshot.id, fromName: from, toID: other.id, toName: to,
                familyTitle: family.title, glyph: snapshot.glyph,
                windowLabels: Set(due.map(\.label)),
                usedPercent: Self.percent(due.compactMap(\.usedFraction).max() ?? 0),
                otherPercent: Self.percent(Self.fullest(other, now: now))))
        }
        // Long over: the period it names cannot come round again.
        sent = sent.filter { $0.value == 0 || $0.value > now.timeIntervalSince1970 - 8 * 86_400 }
        return found
    }

    private static func isCurrent(_ snapshot: ProviderSnapshot) -> Bool {
        snapshot.status == .ok && !snapshot.ownerSignedOut
    }

    /// The account to use next among those read just now with room in both.
    private func candidate(besides snapshot: ProviderSnapshot, in family: AccountGrouping.Family,
                           _ snapshots: [ProviderSnapshot], now: Date) -> ProviderSnapshot? {
        let others = snapshots.filter {
            $0.id != snapshot.id
                // Another profile on the same account has no room of its own.
                && ($0.accountIdentity == nil || $0.accountIdentity != snapshot.accountIdentity)
                && AccountGrouping.family(forProviderID: $0.id) == family
                && Self.isCurrent($0) && AccountGrouping.isUsable($0, now: now)
                && !NotchLayout.accountWindows($0).isEmpty
                && Self.fullest($0, now: now) < Self.room
        }
        return AccountGrouping.ranked(others, now: now).first
    }

    /// The fuller of an account's two windows; one past its reset is empty.
    private static func fullest(_ snapshot: ProviderSnapshot, now: Date) -> Double {
        NotchLayout.accountWindows(snapshot)
            .map { window in
                window.resetsAt.map { $0 <= now } ?? false ? 0 : window.usedFraction ?? 0
            }
            .max() ?? 0
    }

    private static func percent(_ fraction: Double) -> Int { Int((fraction * 100).rounded()) }

    /// By the login where it is known: two profiles on one account share it.
    private func key(_ snapshot: ProviderSnapshot, _ window: LimitWindow) -> String {
        "\(snapshot.accountIdentity ?? AccountIdentity.hash(snapshot.id))|\(window.id)"
    }

    /// The same period: a reset time that only drifts, as a relative countdown
    /// does, is not a new one. A new period ends at least a window later.
    private func wasSent(_ snapshot: ProviderSnapshot, _ window: LimitWindow, now: Date) -> Bool {
        guard let stored = sent[key(snapshot, window)] else { return false }
        guard stored != 0 else { return true }
        guard let reset = window.resetsAt?.timeIntervalSince1970 else { return stored > now.timeIntervalSince1970 }
        return abs(reset - stored) < max(600, (window.duration ?? 0) / 2)
    }

    /// Never a full address in a notification: the part before the @.
    static func shortName(_ name: String) -> String {
        name.replacingOccurrences(of: "@[^\\s()<>]+", with: "", options: .regularExpression)
    }

    /// One message, not two: the alerts a suggestion already covers.
    static func covers(_ suggestions: [SwitchSuggestion], providerID: String, windowLabel: String) -> Bool {
        suggestions.contains { $0.fromID == providerID && $0.windowLabels.contains(windowLabel) }
    }
}
