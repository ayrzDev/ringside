import Foundation

/// Opening an account's command-line tool from its block on the grouped card:
/// who may be opened and what is typed. Pure; `AccountLauncher` runs it.
enum AccountOpening {
    /// The command for each account that can be opened on this Mac, by
    /// provider id. Remote hosts and providers without a known command have no
    /// profile here, so they are never in it.
    static func commands(claude: [ClaudeProfile], codex: [CodexProfile],
                         isActive: (CodexProfile) -> Bool = { $0.isCurrentlyActive },
                         isInstalled: (String) -> Bool = TerminalCommand.isInstalled(command:),
                         usesSuffixedItem: (ClaudeProfile) -> Bool = AccountOpening.usesSuffixedItem)
    -> [String: String] {
        var commands: [String: String] = [:]
        for profile in claude where isSafe(profile.configDirectory.path) {
            // A shell exporting `CLAUDE_CONFIG_DIR=~/.claude` files the
            // default login under the suffixed name; without the variable
            // Claude Code would read another item than the ring shows.
            commands[profile.id] = profile.slug == nil && usesSuffixedItem(profile)
                ? "CLAUDE_CONFIG_DIR=\(TerminalCommand.shellQuoted(profile.configDirectory.path)) claude"
                : profile.launchCommand
        }
        // `codex-auth` accounts share one login, so only the active one would
        // open as itself.
        for profile in codex where isSafe(profile.configDirectory.path) {
            if profile.isCodexAuth && !isActive(profile) { continue }
            commands[profile.id] = profile.launchCommand
        }
        return commands.filter { isInstalled($0.value) }
    }

    /// Whether the login read for this profile is the one filed under its
    /// directory's suffix. Attributes only, so no prompt.
    static func usesSuffixedItem(_ profile: ClaudeProfile) -> Bool {
        KeychainItem.newest(services: profile.keychainServices)?.service == profile.keychainService
    }

    /// The default account's command with the directory variable cleared, so
    /// one exported by the user's shell cannot open another account. Takes the
    /// command after its program was resolved; `original` says what it is.
    static func clearing(_ resolved: String, of original: String) -> String {
        let variable: String
        switch original {
        case "claude": variable = "CLAUDE_CONFIG_DIR"
        case "codex":  variable = "CODEX_HOME"
        default:       return resolved
        }
        // `env` runs a file; a bare name may be the shell's own function.
        return resolved.hasPrefix("/") || resolved.hasPrefix("'")
            ? "env -u \(variable) \(resolved)" : "unset \(variable) && \(resolved)"
    }

    /// A spent limit does not stop an account being opened; no login does.
    static func isOffered(_ snapshot: ProviderSnapshot, openable: Set<String>) -> Bool {
        guard openable.contains(snapshot.id), !snapshot.ownerSignedOut else { return false }
        switch snapshot.status {
        case .needsAuth, .signedOutByOwner, .accessDenied: return false
        case .ok, .stale, .unsupported, .error:            return true
        }
    }

    /// Nothing that could end the line being typed and start another.
    static func isSafe(_ text: String) -> Bool {
        !text.unicodeScalars.contains {
            switch $0.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: return true
            default: return false
            }
        }
    }

    /// A quote or backslash dressed up by what follows it. Escaped correctly,
    /// and still not a folder to take a chance on.
    static func hidesAQuote(_ text: String) -> Bool {
        let scalars = text.unicodeScalars
        return zip(scalars, scalars.dropFirst()).contains { first, next in
            guard first == "'" || first == "\"" || first == "\\" else { return false }
            switch next.properties.generalCategory {
            case .nonspacingMark, .spacingMark, .enclosingMark: return true
            default: return next.properties.isVariationSelector
            }
        }
    }

    /// The line for the terminal: into the folder last worked in, or home, then
    /// the command. `command` has already had its program resolved, which reads
    /// the first word. Nil when the command itself is unsafe to type.
    static func line(command: String, folder: String?, home: String,
                     isDirectory: (String) -> Bool = AccountOpening.isDirectory) -> String? {
        guard isSafe(command) else { return nil }
        let start = [folder, home].compactMap { $0 }
            .first { $0.hasPrefix("/") && isSafe($0) && !hidesAQuote($0) && isDirectory($0) }
        return start.map { "cd \(TerminalCommand.shellQuoted($0)) && \(command)" } ?? command
    }

    static func isDirectory(_ path: String) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
    }
}

extension AccountOpening {
    /// Asked again when an old "switch account" notice is clicked: the account
    /// it named may have been signed out or used up since.
    static func isStillGood(_ id: String, in snapshots: [ProviderSnapshot], now: Date = Date()) -> Bool {
        guard let snapshot = snapshots.first(where: { $0.id == id }) else { return false }
        return isOffered(snapshot, openable: [id]) && AccountGrouping.isUsable(snapshot, now: now)
    }
}

/// A double click must not open two windows.
struct LaunchGuard {
    static let interval: TimeInterval = 2
    private var last: [String: Date] = [:]

    mutating func admit(_ id: String, at now: Date) -> Bool {
        if let previous = last[id], now.timeIntervalSince(previous) < Self.interval { return false }
        last[id] = now
        return true
    }
}

/// Where each provider was last seen working, kept past the session's end.
struct SessionFolders {
    private(set) var entries: [String: (folder: String, since: Date)] = [:]

    init(stored: [String: [String: Any]] = [:]) {
        for (key, value) in stored {
            if let folder = value["folder"] as? String, let since = value["since"] as? Double {
                entries[key] = (folder, Date(timeIntervalSince1970: since))
            }
        }
    }

    var stored: [String: [String: Any]] {
        entries.mapValues { ["folder": $0.folder, "since": $0.since.timeIntervalSince1970] }
    }

    /// True when the remembered folder changed.
    mutating func observe(providerID: String, sessions: [AgentSession]) -> Bool {
        guard let family = AccountGrouping.family(forProviderID: providerID),
              let newest = sessions.filter({ $0.folder != nil }).max(by: { $0.since < $1.since }),
              let folder = newest.folder,
              entries[family.cellID].map({ newest.since > $0.since }) ?? true
        else { return false }
        let changed = entries[family.cellID]?.folder != folder
        entries[family.cellID] = (folder, newest.since)
        return changed
    }

    func folder(forProviderID id: String) -> String? {
        AccountGrouping.family(forProviderID: id).flatMap { entries[$0.cellID]?.folder }
    }
}
