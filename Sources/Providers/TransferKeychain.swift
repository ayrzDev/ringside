import Foundation

/// The keychain as an account transfer needs it, so tests can stand one in.
protocol TransferKeychain {
    /// Whether any item sits under one of these services. Reads no secret.
    func exists(services: [String]) -> Bool
    func read(services: [String]) throws -> Data
    /// Creates an item and never updates one.
    func add(service: String, account: String, secret: Data) throws
    func delete(service: String, account: String)
}

/// Writes items the way Claude Code writes its own: through `/usr/bin/security`,
/// so Claude Code's later reads and updates of them raise no dialogue. An item
/// added with `SecItemAdd` would admit this app and not the tool.
struct SystemTransferKeychain: TransferKeychain {
    /// Nil for the login keychain. Set only to try the writer on a throwaway one.
    var path: String?

    enum Failure: Error { case tooLong, refused }

    /// Claude Code's own limit for a command on `security -i`'s input. A longer
    /// line is cut, and what is cut off is the end of the command.
    static let maxCommandBytes = 4032
    /// The longest service name an import writes under.
    static let longestService = ClaudeProfile.defaultKeychainService + "-00000000"

    func exists(services: [String]) -> Bool {
        KeychainItem.newest(services: services) != nil
    }

    func read(services: [String]) throws -> Data {
        try ClaudeCredentials.readData(services: services)
    }

    /// The command goes on standard input, never in the arguments, which `ps`
    /// would show to anyone on the Mac. The secret is quoted as it is rather
    /// than as hex, which would halve what fits.
    static func addCommand(service: String, account: String, secret: Data, path: String?) throws -> String {
        // Printable ASCII: nothing else comes back from `security` unchanged,
        // and a newline would start another command.
        guard secret.allSatisfy({ (0x20...0x7E).contains($0) }) else { throw Failure.refused }
        let quoted = String(decoding: secret, as: UTF8.self)
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        var command = "add-generic-password -a \"\(account)\" -s \"\(service)\" -w \"\(quoted)\""
        if let path { command += " \"\(path)\"" }
        command += "\n"
        // Each name is quoted, so one that could close its quote is refused.
        guard [service, account, path ?? ""].allSatisfy({ name in
            !name.contains { $0 == "\"" || $0 == "\\" || $0.isNewline }
        }) else { throw Failure.refused }
        guard command.utf8.count <= maxCommandBytes else { throw Failure.tooLong }
        return command
    }

    /// Whether a read-back that differs from what was sent may be deleted: not
    /// when it is a sign-in somebody else has put there meanwhile.
    static func mayRemove(_ stored: Data) -> Bool {
        guard let root = try? JSONSerialization.jsonObject(with: unhexed(stored) ?? stored) as? [String: Any],
              let oauth = root["claudeAiOauth"] as? [String: Any],
              let access = oauth["accessToken"] as? String, !access.isEmpty,
              let refresh = oauth["refreshToken"] as? String, !refresh.isEmpty
        else { return true }
        return false
    }

    /// `security` prints an item holding anything but printable ASCII as hex.
    private static func unhexed(_ text: Data) -> Data? {
        guard !text.isEmpty, text.count % 2 == 0 else { return nil }
        let bytes = stride(from: text.startIndex, to: text.endIndex, by: 2).map { index in
            UInt8(String(decoding: text[index...(index + 1)], as: UTF8.self), radix: 16)
        }
        return bytes.contains(nil) ? nil : Data(bytes.compactMap { $0 })
    }

    func add(service: String, account: String, secret: Data) throws {
        let command = try Self.addCommand(service: service, account: account, secret: secret, path: path)
        // A failed add may mean the item was already there, so nothing is
        // deleted on that path.
        guard run(["-i"], input: Data(command.utf8)).status == 0 else { throw Failure.refused }
        var stored = run(["find-generic-password", "-a", account, "-s", service, "-w"]
                         + (path.map { [$0] } ?? [])).output
        while stored.last == 0x0A { stored.removeLast() }
        guard stored == secret else {
            if Self.mayRemove(stored) { delete(service: service, account: account) }
            throw Failure.refused
        }
    }

    func delete(service: String, account: String) {
        _ = run(["delete-generic-password", "-a", account, "-s", service] + (path.map { [$0] } ?? []))
    }

    private func run(_ arguments: [String], input: Data? = nil) -> (status: Int32, output: Data) {
        let tool = Process()
        tool.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        tool.arguments = arguments
        let stdin = Pipe(), stdout = Pipe()
        tool.standardInput = stdin
        tool.standardOutput = stdout
        tool.standardError = FileHandle.nullDevice
        do { try tool.run() } catch { return (-1, Data()) }
        if let input { try? stdin.fileHandleForWriting.write(contentsOf: input) }
        try? stdin.fileHandleForWriting.close()
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        tool.waitUntilExit()
        return (tool.terminationStatus, output)
    }
}
