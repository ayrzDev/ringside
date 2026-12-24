import Foundation

/// The token statistics and project list of a grouped card, put together from
/// its accounts'. Pure: what is read from disk is passed in.
enum GroupUsage {
    /// The members' usage as one. Each account's own (the server's) is used
    /// where any account has it; otherwise `local`, what was counted from the
    /// transcripts, once per folder. Mixing the two would count the turns of a
    /// shared folder on top of the server's figures for them.
    static func usage(of members: [ProviderSnapshot],
                      local: (String) -> (usage: CodexTokenUsage, folder: String)? = { _ in nil },
                      now: Date = Date(), calendar: Calendar = .current) -> CodexTokenUsage? {
        var all = members.compactMap(\.tokenUsage)
        if all.isEmpty {
            var folders: Set<String> = []
            all = members.compactMap { member in
                guard let found = local(member.id), folders.insert(found.folder).inserted
                else { return nil }
                return found.usage
            }
        }
        return merged(all, now: now, calendar: calendar)
    }

    /// Days are summed, so are lifetimes; the longest chat is the longest of
    /// them. A figure no account reports stays missing rather than zero, and a
    /// sum is of the figures that are there. One account's usage is returned
    /// as it is.
    static func merged(_ usages: [CodexTokenUsage], now: Date = Date(),
                       calendar: Calendar = .current) -> CodexTokenUsage? {
        guard usages.count > 1 else { return usages.first }

        var days: [String: Int] = [:]
        for bucket in usages.flatMap(\.dailyUsageBuckets) {
            days[bucket.startDate, default: 0] += bucket.tokens
        }
        let summaries = usages.compactMap(\.summary)
        let lifetimes = summaries.compactMap(\.lifetimeTokens)
        // A published zero is a day without use, so it breaks a streak.
        let runs = streaks(of: days.filter { $0.value > 0 }.map(\.key), now: now, calendar: calendar)
        // The server's streaks can reach further back than its buckets, so
        // the longest any account reports still stands.
        func streak(_ own: [Int], _ counted: Int) -> Int? {
            let known = days.isEmpty ? own : own + [counted]
            return known.max()
        }

        return CodexTokenUsage(
            summary: CodexTokenUsage.Summary(
                lifetimeTokens: lifetimes.isEmpty ? nil : lifetimes.reduce(0, +),
                peakDailyTokens: (usages.compactMap(\.peakDailyTokens) + Array(days.values)).max(),
                longestRunningTurnSeconds: summaries.compactMap(\.longestRunningTurnSeconds).max(),
                currentStreakDays: streak(summaries.compactMap(\.currentStreakDays), runs.current),
                longestStreakDays: streak(summaries.compactMap(\.longestStreakDays), runs.longest)),
            dailyUsageBuckets: days.sorted { $0.key < $1.key }
                .map { CodexTokenUsage.DailyBucket(startDate: $0.key, tokens: $0.value) })
    }

    /// Runs of consecutive days among `keys`; the current one is the run that
    /// reaches today or yesterday.
    private static func streaks(of keys: [String], now: Date,
                                calendar: Calendar) -> (current: Int, longest: Int) {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        var longest = 0, run = 0
        var previous: String?
        // Noon, so that stepping a day never lands on a skipped midnight.
        func key(before day: String) -> String? {
            let parts = day.split(separator: "-").compactMap { Int($0) }
            guard parts.count == 3,
                  let noon = gregorian.date(from: DateComponents(year: parts[0], month: parts[1],
                                                                 day: parts[2], hour: 12)),
                  let earlier = gregorian.date(byAdding: .day, value: -1, to: noon)
            else { return nil }
            return CodexTokenUsage.dayKey(for: earlier, calendar: calendar)
        }
        for day in keys.sorted() {
            run = previous != nil && key(before: day) == previous ? run + 1 : 1
            longest = max(longest, run)
            previous = day
        }
        let today = CodexTokenUsage.dayKey(for: now, calendar: calendar)
        let current = previous == today || previous == key(before: today) ? run : 0
        return (current, longest)
    }

    /// The projects of several accounts as one list, in the shape a single
    /// card draws.
    ///
    /// A row's percentage is its project's share of the group's weighted
    /// tokens. Percentages of different accounts' allowances cannot be added;
    /// tokens can.
    ///
    /// Accounts that read one transcripts folder saw the same turns, so their
    /// tokens count once: those of the account whose period starts earliest
    /// (the lowest id among equals), whichever account ranks first today. So
    /// does money billed by the token. A plan's money is each account's share
    /// of its own quota, so those are added.
    ///
    /// Money is shown only where everyone who should have a figure for the
    /// project has one: a sum with a share missing would read as the whole.
    static func projects(_ members: [GroupMember]) -> [ProjectCost] {
        var weights: [String: Double] = [:]
        var costs: [String: Double] = [:]
        var unpriced: Set<String> = []
        for sharing in Dictionary(grouping: members.filter { $0.work != nil }, by: \.folder).values {
            let ordered = sharing.sorted { ($0.work!.from, $0.id) < ($1.work!.from, $1.id) }
            let perToken = ordered.first(where: \.billsPerToken)
            // Beside an account whose quota is read, one that has no reading is
            // an idle login of the same folder: it has nothing to add, and its
            // unknown price must not hide what the other one spent.
            let plans = ordered.filter { !$0.billsPerToken }
            let read = plans.filter { $0.work!.readsQuota }
            let payers = (read.isEmpty ? plans : read) + (perToken.map { [$0] } ?? [])
            var figures: [String: Double] = [:]
            var missing: Set<String> = []
            for payer in payers {
                for entry in payer.work!.projects {
                    if let cost = entry.cost {
                        figures[entry.project, default: 0] += cost
                    } else if !payer.work!.knowsPrice {
                        missing.insert(entry.project)
                    }
                }
            }
            for entry in ordered[0].work!.projects where entry.weight > 0 {
                weights[entry.project, default: 0] += entry.weight
                if let cost = figures[entry.project], !missing.contains(entry.project) {
                    costs[entry.project, default: 0] += cost
                } else {
                    unpriced.insert(entry.project)
                }
            }
        }
        let total = weights.values.reduce(0, +)
        guard total > 0 else { return [] }
        let all = weights
            .map { project, weight in
                ProjectCost(project: project, pct: weight / total * 100,
                            isUnexplained: project == CostStore.unexplainedKey,
                            cost: unpriced.contains(project) ? nil : costs[project])
            }
            .sorted { $0.pct != $1.pct ? $0.pct > $1.pct : $0.project < $1.project }
        var rows = all.presentable()
        // "Other" adds up what it has; a part of the money is not the money.
        let listed = Set(rows.map(\.project))
        if all.contains(where: { !listed.contains($0.project) && $0.cost == nil }),
           let other = rows.firstIndex(where: { $0.mergedCount > 0 }) {
            rows[other].cost = nil
        }
        return rows
    }

    /// What the card draws once `selected` has been chosen. The list changes
    /// in one step, when every account has read for that tab: until then the
    /// last complete one stays, under the chosen tab. `overdue` stops waiting
    /// for those that have not.
    static func list(after previous: GroupProjects?, selected: CostRange,
                     members: [GroupMember], overdue: Bool) -> (list: GroupProjects?, waiting: Bool) {
        guard !members.isEmpty else { return (nil, false) }
        let ready = members.filter { $0.work?.range == selected }
        let waiting = ready.count < members.count
        guard !waiting || overdue else {
            var kept = previous
            kept?.range = selected
            return (kept, true)
        }
        return (GroupProjects(rows: projects(ready), range: selected,
                              creditBacked: members.allSatisfy(\.creditBacked)), waiting)
    }
}

/// One project's work in one account over the period a range tab covers.
struct ProjectWork: Equatable, Sendable {
    let project: String
    /// Weighted tokens, the measure the cost store shares work out by.
    let weight: Double
    let cost: Double?
}

/// An account's projects for one tab.
struct PeriodWork: Equatable, Sendable {
    let range: CostRange
    /// When the period began, to the hour.
    let from: Int
    let projects: [ProjectWork]
    /// The account's plan is measured by a quota that has been read.
    var readsQuota = false
    /// That quota also has a price, so a project without a cost is one this
    /// account spent nothing on, not one whose price is unknown.
    var knowsPrice = false
}

/// An account of a group as its project list sees it.
struct GroupMember: Equatable {
    let id: String
    /// Where its transcripts really are.
    let folder: String
    var billsPerToken = false
    var creditBacked = false
    var work: PeriodWork?
}

/// What a grouped card's "what used it" section draws.
struct GroupProjects: Equatable {
    var rows: [ProjectCost]
    var range: CostRange
    var creditBacked = false
}
