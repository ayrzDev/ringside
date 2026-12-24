import Foundation

/// Every account of one provider, behind the one ring that stands for them.
struct AccountGroup: Equatable {
    struct Account: Equatable, Identifiable {
        /// As the store published it, before any derivation swapped its
        /// headline for another window: the card lists the account's own two
        /// limits, and the ranking judges those.
        let snapshot: ProviderSnapshot
        /// What the card calls it.
        let name: String
        /// When a spent account opens again; nil while it can be used. Such an
        /// account takes one line on the card. Decided here and not by the
        /// card, so its height and its drawing cannot disagree as time passes.
        var spentUntil: Date?

        var id: String { snapshot.id }
    }

    /// The provider's name.
    let title: String
    /// The account to use next first, then the rest by the same ranking.
    let accounts: [Account]
    let available: Int
    /// Token statistics of all of them together. See `GroupUsage`.
    var usage: CodexTokenUsage?

    var total: Int { accounts.count }
    /// Accounts, not profiles: two signed in to one login are one.
    var distinct: Int { accounts.filter { $0.snapshot.sameAccountAs == nil }.count }

    func contains(_ id: String) -> Bool { accounts.contains { $0.id == id } }
}

/// Collapses the accounts of one provider into one cell.
///
/// Laid over the notch's list alone, on the way out, like `WeeklyHeadline`:
/// the store, the menu bar, the alerts and the phone keep every account.
enum AccountGrouping {
    /// A provider that can hold several accounts side by side.
    enum Family: Equatable, Hashable {
        case profile(ProfileFamily)
        case kiro

        var title: String {
            switch self {
            case .profile(let family): return family.title
            case .kiro:                return "Kiro"
            }
        }

        /// The cell's id. It names the provider and not the account on show,
        /// so the ring is not replaced when a different account takes over.
        var cellID: String {
            switch self {
            case .profile(let family): return "group:\(family.rawValue)"
            case .kiro:                return "group:kiro"
            }
        }
    }

    /// Nil for everything that keeps a ring of its own: remote hosts, custom
    /// endpoints, local models and every provider with one login.
    static func family(forProviderID id: String) -> Family? {
        if let family = ProfileFamily.family(forProviderID: id) { return .profile(family) }
        if id == KiroProfile.defaultID || KiroProfile.slug(fromProviderID: id) != nil { return .kiro }
        return nil
    }

    /// `drawn` with each family of two or more accounts replaced by one cell,
    /// where the family's first account stood.
    ///
    /// The cell is the drawn snapshot of the account to use next, under the
    /// group's id. `judging` holds the same accounts before the derivations:
    /// the daily pace ring is advisory, not a spending gate, so it may not
    /// decide which account is usable.
    ///
    /// `hideDepleted` is applied here rather than before, so a group leaves
    /// only when every account in it is spent and still lists them all until
    /// then.
    static func collapse(_ drawn: [ProviderSnapshot], judging: [ProviderSnapshot],
                         names: [String: String] = [:],
                         hideDepleted: Bool = false,
                         now: Date = Date()) -> [ProviderSnapshot] {
        let raw = Dictionary(judging.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let shown = Dictionary(drawn.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var members: [Family: [ProviderSnapshot]] = [:]
        for snapshot in drawn {
            guard let family = family(of: snapshot) else { continue }
            members[family, default: []].append(raw[snapshot.id] ?? snapshot)
        }

        var placed: Set<Family> = []
        return drawn.compactMap { snapshot in
            guard let family = family(of: snapshot),
                  let accounts = members[family], accounts.count > 1
            else {
                return hideDepleted && (raw[snapshot.id] ?? snapshot).isDepleted ? nil : snapshot
            }
            guard placed.insert(family).inserted,
                  !(hideDepleted && accounts.allSatisfy(\.isDepleted))
            else { return nil }

            let ranked = ranked(accounts, now: now)
            // Two rows under one name cannot be told apart, so both fall
            // back to the provider's own.
            let chosen = ranked.map { names[$0.id] ?? $0.displayName }
            let uses = Dictionary(chosen.map { ($0, 1) }, uniquingKeysWith: +)
            let names = zip(ranked, chosen).map { account, name in
                uses[name, default: 0] > 1 ? account.displayName : name
            }
            // The best-ranked profile of a login speaks for it.
            var first: [String: String] = [:]
            let listed = zip(ranked, names).map { account, name in
                var account = account
                if let identity = account.accountIdentity {
                    if let earlier = first[identity] {
                        account.sameAccountAs = earlier
                    } else {
                        first[identity] = name
                    }
                }
                return account
            }
            var cell = shown[ranked[0].id] ?? ranked[0]
            cell.id = family.cellID
            cell.displayName = family.title
            // The group keeps its own figures (`AccountGroup.usage`). Left in
            // place these, one account's, would still be budgeted for.
            cell.plan = nil
            cell.tokenUsage = nil
            cell.resetCredits = nil
            cell.usageDetail = nil
            cell.customUsageHistory = nil
            cell.accountGroup = AccountGroup(
                title: family.title,
                accounts: zip(listed, names).map {
                    AccountGroup.Account(snapshot: $0, name: $1, spentUntil: spentUntil($0, now: now))
                },
                available: listed.filter { $0.sameAccountAs == nil && isUsable($0, now: now) }.count,
                usage: GroupUsage.usage(of: ranked, now: now))
            return cell
        }
    }

    private static func family(of snapshot: ProviderSnapshot) -> Family? {
        guard snapshot.kind != .localRuntime, snapshot.localModel == nil else { return nil }
        return family(forProviderID: snapshot.id)
    }

    /// A reading that is current or merely old. Signed out, refused and failed
    /// accounts may still hold their last figures, which say nothing about
    /// whether they can be used.
    private static func isReadable(_ snapshot: ProviderSnapshot) -> Bool {
        guard !snapshot.ownerSignedOut else { return false }
        switch snapshot.status {
        case .ok, .stale: return snapshot.hasReading
        default:          return false
        }
    }

    /// A limit whose reset has passed is open again, whatever the last
    /// reading said: the figures describe a window that no longer exists.
    private static func hasPassed(_ reset: Date?, now: Date) -> Bool {
        reset.map { $0 <= now } ?? false
    }

    private static func isBlocked(_ snapshot: ProviderSnapshot, now: Date) -> Bool {
        snapshot.block.map { !hasPassed($0.resetsAt, now: now) } ?? false
    }

    private static func isHeadlineSpent(_ snapshot: ProviderSnapshot, now: Date) -> Bool {
        snapshot.headlineIsSpent && !hasPassed(snapshot.headline?.resetsAt, now: now)
    }

    private static func isWeekSpent(_ snapshot: ProviderSnapshot, now: Date) -> Bool {
        (snapshot.weeklyLimitWindow?.usedFraction ?? 0) >= 1
            && !hasPassed(snapshot.weeklyLimitWindow?.resetsAt, now: now)
    }

    /// Stale readings are judged like current ones here, unlike `isDepleted`:
    /// the question is which account to try next, not which to take away.
    static func isUsable(_ snapshot: ProviderSnapshot, now: Date = Date()) -> Bool {
        isReadable(snapshot) && !isBlocked(snapshot, now: now)
            && !isHeadlineSpent(snapshot, now: now) && !isWeekSpent(snapshot, now: now)
    }

    /// Usable accounts first — current readings, then stale ones, each with
    /// the most left first — then the shut ones by how soon they open again,
    /// then those with nothing to read. Ties keep the order they arrived in,
    /// which is the user's.
    static func ranked(_ snapshots: [ProviderSnapshot], now: Date = Date()) -> [ProviderSnapshot] {
        snapshots.enumerated()
            .sorted {
                let a = rank($0.element, now: now), b = rank($1.element, now: now)
                if a.tier != b.tier { return a.tier < b.tier }
                if a.key != b.key { return a.key < b.key }
                return $0.offset < $1.offset
            }
            .map(\.element)
    }

    /// (tier, sort key within it — smaller first).
    private static func rank(_ snapshot: ProviderSnapshot, now: Date) -> (tier: Int, key: Double) {
        if isUsable(snapshot, now: now) {
            // The smaller of the two limits' room. Unknown — no denominator,
            // or a window that has since reset — sorts after every known one.
            let windows = [snapshot.headline, snapshot.weeklyLimitWindow]
            let lapsed = windows.contains { hasPassed($0?.resetsAt, now: now) }
            let left = lapsed ? nil : windows.compactMap { $0?.usedFraction.map { 1 - $0 } }.min()
            return (snapshot.status.isStale ? 1 : 0, left.map { -$0 } ?? 1)
        }
        guard isReadable(snapshot) else { return (3, 0) }
        return (2, opensAt(snapshot, now: now)?.timeIntervalSinceReferenceDate
                    ?? .greatestFiniteMagnitude)
    }

    /// When a shut account can be used again: the block's own time, otherwise
    /// the later of its spent windows, since both have to reset.
    private static func opensAt(_ snapshot: ProviderSnapshot, now: Date) -> Date? {
        if isBlocked(snapshot, now: now) { return snapshot.block?.resetsAt }
        let headline = isHeadlineSpent(snapshot, now: now) ? snapshot.headline?.resetsAt : nil
        let weekly = isWeekSpent(snapshot, now: now) ? snapshot.weeklyLimitWindow?.resetsAt : nil
        return [headline, weekly].compactMap { $0 }.max()
    }

    /// Nil too for a block that names no time: its reason is then all there is
    /// to say, and one line would drop it.
    private static func spentUntil(_ snapshot: ProviderSnapshot, now: Date) -> Date? {
        guard snapshot.sameAccountAs == nil, isReadable(snapshot),
              !isUsable(snapshot, now: now) else { return nil }
        return opensAt(snapshot, now: now)
    }

    /// What a grouped card calls each account: the chosen nickname, else an
    /// address already to hand, else — by being absent here — the provider's
    /// own name. Resolved only where there is a group to show it in.
    ///
    /// A `codex-auth` account is named from the registry alone: its profiles
    /// all share `~/.codex/auth.json`, which holds whichever one is active.
    static func names(for snapshots: [ProviderSnapshot],
                      nickname: (String) -> String?,
                      claudeAddress: (String) -> String?,
                      codexProfiles: [CodexProfile],
                      codexEmail: (CodexProfile) -> String?) -> [String: String] {
        var members: [Family: [String]] = [:]
        for snapshot in snapshots {
            guard let family = family(of: snapshot) else { continue }
            members[family, default: []].append(snapshot.id)
        }
        var names: [String: String] = [:]
        for id in members.values.filter({ $0.count > 1 }).joined() {
            if let chosen = nickname(id) {
                names[id] = chosen
            } else if let address = claudeAddress(id) {
                names[id] = address
            } else if let codex = codexProfiles.first(where: { $0.id == id }) {
                let found = codex.authAccount.map { $0.alias.nonEmpty ?? $0.email.nonEmpty }
                    ?? codexEmail(codex).nonEmpty
                if let found { names[id] = found }
            }
        }
        return names
    }
}

private extension Optional where Wrapped == String {
    var nonEmpty: String? { flatMap { $0.isEmpty ? nil : $0 } }
}

/// What was last read out of a file, read again only once the file changes.
struct FileReadCache {
    private var entries: [URL: (modified: Date, value: String?)] = [:]

    mutating func value(for url: URL, read: () -> String?) -> String? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        guard let modified = attributes?[.modificationDate] as? Date else {
            entries[url] = nil
            return nil
        }
        if let entry = entries[url], entry.modified == modified { return entry.value }
        let value = read()
        entries[url] = (modified, value)
        return value
    }
}
