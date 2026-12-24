import Foundation

/// Keeps track of which accounts can be opened, and opens them.
///
/// Whether a CLI is installed can take a login shell to answer, so it is never
/// asked while drawing or following the pointer: it is found off the main
/// thread and kept.
@MainActor
final class AccountLauncher {
    typealias Slugs = (claude: Set<String>, codex: Set<String>)

    private(set) var openable: Set<String> = [] {
        didSet { if openable != oldValue { onChange(openable) } }
    }
    var onChange: (Set<String>) -> Void = { _ in }

    private let slugs: () -> Slugs
    private let commands: @Sendable (Set<String>, Set<String>) -> [String: String]
    private let resolve: @Sendable (String) -> String
    private let run: @MainActor (String) -> Void
    private let defaults: UserDefaults
    private var folders: SessionFolders
    private var launchGuard = LaunchGuard()
    private var refreshedAt = Date.distantPast
    private var refreshing = false

    private static let foldersKey = "lastSessionFolders"
    /// Long, because a CLI that is missing costs a login shell to find out,
    /// and a click asks again anyway.
    private static let lifetime: TimeInterval = 5 * 60

    init(slugs: @escaping () -> Slugs,
         commands: @escaping @Sendable (Set<String>, Set<String>) -> [String: String] = AccountLauncher.installedCommands,
         resolve: @escaping @Sendable (String) -> String = { TerminalCommand.resolved(command: $0) },
         run: @escaping @MainActor (String) -> Void = { TerminalCommand.run($0) },
         defaults: UserDefaults = .standard) {
        self.slugs = slugs
        self.commands = commands
        self.resolve = resolve
        self.run = run
        self.defaults = defaults
        folders = SessionFolders(stored: defaults.dictionary(forKey: Self.foldersKey)
            as? [String: [String: Any]] ?? [:])
    }

    nonisolated static let installedCommands: @Sendable (Set<String>, Set<String>) -> [String: String] = { claude, codex in
        AccountOpening.commands(claude: ClaudeProfile.discover(configuredSlugs: claude),
                                codex: CodexProfile.discover(configuredSlugs: codex))
    }

    /// Looks again when what is known is older than `lifetime`: a CLI gets
    /// installed, `codex-auth` changes account.
    @discardableResult
    func refresh(now: Date = Date()) -> Task<Void, Never>? {
        guard !refreshing, now.timeIntervalSince(refreshedAt) >= Self.lifetime else { return nil }
        refreshing = true
        refreshedAt = now
        let slugs = self.slugs()
        let commands = self.commands
        return Task {
            let found = await Task.detached(priority: .utility) { commands(slugs.claude, slugs.codex) }.value
            refreshing = false
            openable = Set(found.keys)
        }
    }

    func observe(providerID: String, sessions: [AgentSession]) {
        if folders.observe(providerID: providerID, sessions: sessions) {
            defaults.set(folders.stored, forKey: Self.foldersKey)
        }
    }

    /// Opens the account in a new terminal window. Asked again here whether it
    /// may be: the answer kept for drawing can be half a minute old.
    @discardableResult
    func open(_ id: String, now: Date = Date()) -> Task<Void, Never>? {
        guard launchGuard.admit(id, at: now) else { return nil }
        let slugs = self.slugs()
        let commands = self.commands
        let resolve = self.resolve
        let folder = folders.folder(forProviderID: id)
        return Task {
            let line = await Task.detached(priority: .userInitiated) { () -> String? in
                guard let command = commands(slugs.claude, slugs.codex)[id] else { return nil }
                return AccountOpening.line(command: AccountOpening.clearing(resolve(command), of: command),
                                           folder: folder,
                                           home: NSHomeDirectory())
            }.value
            if let line { run(line) }
        }
    }
}
