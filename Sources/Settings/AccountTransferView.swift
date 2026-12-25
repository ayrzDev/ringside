import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// "Another computer" in Settings > Accounts: the two buttons and their sheets.
struct AccountTransferSection: View {
    @ObservedObject var preferences: Preferences
    /// The provider ids that arrived, once they are on disk.
    let imported: ([String]) -> Void

    @State private var exporting = false
    @State private var opened: OpenedFile?
    @State private var failure: String?

    private struct OpenedFile: Identifiable {
        let id = UUID()
        let data: Data
    }

    var body: some View {
        Section(L10n.t("Another Computer")) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Button(L10n.t("Move accounts to another computer…")) { exporting = true }
                    Button(L10n.t("Import accounts…")) { chooseFile() }
                }
                Text(L10n.t("Carry your Claude and Codex sign-ins to a Mac or Windows PC in one protected file."))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                if let failure {
                    Text(failure).font(.caption).foregroundStyle(.red)
                }
            }
            .sheet(isPresented: $exporting) {
                ExportAccountsSheet(store: store(), nicknames: preferences.accountNicknames)
            }
            .sheet(item: $opened) { file in
                ImportAccountsSheet(store: store(), file: file.data) { written in
                    for (id, label) in written where !label.isEmpty {
                        preferences.setNickname(label, for: id)
                    }
                    imported(written.map(\.id))
                }
            }
        }
    }

    private func store() -> AccountTransferStore {
        AccountTransferStore(claudeSlugs: preferences.configuredSlugs(for: .claude),
                             codexSlugs: preferences.configuredSlugs(for: .codex),
                             isRefused: { ClaudeKeychain(profile: $0).isRefused })
    }

    private func chooseFile() {
        failure = nil
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType(filenameExtension: AccountTransfer.fileExtension) ?? .data]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        // One byte past the limit is enough to know it is over it.
        guard let handle = try? FileHandle(forReadingFrom: url),
              let data = try? handle.read(upToCount: AccountTransfer.maxFileBytes + 1) else {
            failure = L10n.t("Could not read that file.")
            return
        }
        guard data.count <= AccountTransfer.maxFileBytes else {
            failure = AccountTransfer.Failure.tooLarge.localizedDescription
            return
        }
        opened = OpenedFile(data: data)
    }
}

struct ExportAccountsSheet: View {
    let store: AccountTransferStore
    let nicknames: [String: String]

    @Environment(\.dismiss) private var dismiss
    @State var candidates: [AccountTransferStore.Candidate]?
    @State var selected: Set<String> = []
    @State var code: String?
    @State private var busy = false
    @State private var failure: String?

    var body: some View {
        TransferSheet(title: L10n.t("Move accounts to another computer")) {
            if let code {
                saved(code)
            } else {
                chooser
            }
        }
        .task {
            guard candidates == nil, code == nil else { return }
            let found = await read()
            candidates = found
            selected = Set(found.filter { $0.account != nil }.map(\.id))
        }
    }

    @ViewBuilder private var chooser: some View {
        if let candidates {
            if candidates.isEmpty {
                Text(L10n.t("No Claude or Codex account is signed in on this computer."))
            } else {
                TransferList {
                    ForEach(candidates) { candidate in
                        TransferRow(title: candidate.name, detail: candidate.address,
                                    note: candidate.problem,
                                    isOn: candidate.account == nil ? nil : binding($selected, candidate.id))
                    }
                }
            }
        } else {
            ProgressView().controlSize(.small)
        }

        TransferNote(L10n.t("The file contains these sign-ins. Anyone who has both the file and its code can use the accounts."))
        TransferNote(L10n.t("Do not sign out here: that can end the moved sign-in too. Once it works on the other computer, stop using the account here and turn it off in Ringside."))
        if let failure {
            Text(failure).font(.caption).foregroundStyle(.red)
        }

        HStack {
            if busy { ProgressView().controlSize(.small) }
            Spacer()
            Button(L10n.t("Cancel")) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button(L10n.t("Save File…")) { save() }
                .buttonStyle(SettingsButtonStyle(kind: .prominent))
                .disabled(selected.isEmpty || busy)
        }
    }

    @ViewBuilder private func saved(_ code: String) -> some View {
        Text(L10n.t("File saved. Type this code on the other computer:"))
        Text(AccountTransfer.displayCode(code))
            .font(.system(size: 22, weight: .semibold, design: .monospaced))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        TransferNote(L10n.t("Do not send the code together with the file."))
        TransferNote(L10n.t("The code is shown only now. If you lose it, save a new file."))
        HStack {
            Spacer()
            Button(L10n.t("Copy")) { Self.copy(AccountTransfer.displayCode(code)) }
            Button(L10n.t("Done")) { dismiss() }
                .buttonStyle(SettingsButtonStyle(kind: .prominent))
                .keyboardShortcut(.defaultAction)
        }
    }

    /// Off the main thread: it may run `security`.
    private func read() async -> [AccountTransferStore.Candidate] {
        let store = store, nicknames = nicknames
        return await Task.detached { store.candidates(nicknames: nicknames) }.value
    }

    private func save() {
        failure = nil
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: AccountTransfer.fileExtension) ?? .data]
        panel.nameFieldStringValue = "Ringside.\(AccountTransfer.fileExtension)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        busy = true
        Task {
            defer { busy = false }
            // Read again: what goes in the file is what is signed in now.
            let fresh = await read()
            let chosen = fresh.filter { selected.contains($0.id) }.compactMap(\.account)
            guard chosen.count == selected.count else {
                candidates = fresh
                selected.formIntersection(fresh.filter { $0.account != nil }.map(\.id))
                failure = L10n.t("An account could no longer be read. Check the list and save again.")
                return
            }
            let newCode = AccountTransfer.makeCode()
            do {
                try await Task.detached {
                    let file = try AccountTransfer.seal(chosen, code: newCode)
                    try AccountTransferStore.writeFile(file, to: url, replacing: true)
                }.value
                code = newCode
            } catch {
                failure = L10n.t("Could not save the file.")
            }
        }
    }

    /// Marked so clipboard histories leave it out.
    private static func copy(_ text: String) {
        let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
        let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setData(Data(), forType: concealed)
        item.setData(Data(), forType: transient)
        // This Mac only: not to the phone or another Mac.
        let pasteboard = NSPasteboard.general
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        pasteboard.writeObjects([item])
    }
}

struct ImportAccountsSheet: View {
    let store: AccountTransferStore
    let file: Data
    /// Provider id and the nickname that came with it.
    let finished: ([(id: String, label: String)]) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var typed = ""
    @State var incoming: [AccountTransferStore.Incoming]?
    @State var selected: Set<Int> = []
    @State private var results: [Int: String] = [:]
    @State private var done = false
    @State private var busy = false
    @State private var failure: String?
    @State private var opening: Task<[AccountTransferStore.Incoming], Error>?

    var body: some View {
        TransferSheet(title: L10n.t("Import accounts")) {
            if let incoming {
                preview(incoming)
            } else {
                codeEntry
            }
        }
        .onDisappear { opening?.cancel() }
    }

    @ViewBuilder private var codeEntry: some View {
        Text(L10n.t("Type the code that was shown when the file was saved."))
        TextField("", text: $typed, prompt: Text(verbatim: "XXXXX-XXXXX-XXXXX-XXXXX"))
            .textFieldStyle(.roundedBorder)
            .labelsHidden()
            .autocorrectionDisabled()
            .font(.system(size: 15, design: .monospaced))
            .onSubmit { open() }
        if let failure {
            Text(failure).font(.caption).foregroundStyle(.red)
        }
        HStack {
            if busy { ProgressView().controlSize(.small) }
            Spacer()
            Button(L10n.t("Cancel")) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button(L10n.t("Continue")) { open() }
                .buttonStyle(SettingsButtonStyle(kind: .prominent))
                .disabled(!AccountTransfer.isCompleteCode(typed) || busy)
        }
    }

    @ViewBuilder private func preview(_ incoming: [AccountTransferStore.Incoming]) -> some View {
        TransferList {
            ForEach(incoming) { item in
                TransferRow(title: title(item), detail: item.address,
                            note: results[item.id] ?? item.problem?.localizedDescription,
                            isOn: item.problem != nil || done ? nil : binding($selected, item.id))
            }
        }
        TransferNote(L10n.t("Nothing already signed in on this computer is replaced."))
        TransferNote(L10n.t("Close Claude Code on this computer before importing."))
        HStack {
            if busy { ProgressView().controlSize(.small) }
            Spacer()
            if done {
                Button(L10n.t("Done")) { dismiss() }
                    .buttonStyle(SettingsButtonStyle(kind: .prominent))
                    .keyboardShortcut(.defaultAction)
            } else {
                Button(L10n.t("Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(L10n.t("Import")) { write(incoming) }
                    .buttonStyle(SettingsButtonStyle(kind: .prominent))
                    .disabled(selected.isEmpty || busy)
            }
        }
    }

    private func title(_ item: AccountTransferStore.Incoming) -> String {
        let provider = ProfileFamily(rawValue: item.account.provider)?.title
            ?? AccountTransfer.displayable(item.account.provider, limit: 40)
        let label = AccountTransfer.displayable(item.account.label, limit: AccountTransfer.maxLabelLength)
        return label.isEmpty ? provider : "\(provider) · \(label)"
    }

    private func open() {
        guard AccountTransfer.isCompleteCode(typed), !busy else { return }
        busy = true
        failure = nil
        let store = store, file = file, code = typed
        let work = Task.detached {
            let accounts = try AccountTransfer.open(file, code: code)
            // Closed meanwhile: the sign-ins need not be looked through.
            try Task.checkCancellation()
            return store.preview(accounts)
        }
        opening = work
        Task {
            defer { busy = false }
            do {
                let found = try await work.value
                typed = ""
                selected = Set(found.filter { $0.problem == nil }.map(\.id))
                incoming = found
            } catch {
                failure = error.localizedDescription
            }
        }
    }

    private func write(_ incoming: [AccountTransferStore.Incoming]) {
        busy = true
        let store = store
        let chosen = incoming.filter { selected.contains($0.id) }
        Task {
            let outcome = await Task.detached {
                chosen.map { item in
                    (item: item, result: Result { try store.write(item.account) })
                }
            }.value
            var written: [(id: String, label: String)] = []
            for (item, result) in outcome {
                switch result {
                case .success(let id):
                    written.append((id, AccountTransfer.displayable(item.account.label,
                                                                   limit: AccountTransfer.maxLabelLength)))
                    results[item.id] = L10n.t("Imported.")
                case .failure(let error):
                    results[item.id] = error.localizedDescription
                }
            }
            busy = false
            done = true
            finished(written)
        }
    }
}

private func binding<ID: Hashable>(_ set: Binding<Set<ID>>, _ id: ID) -> Binding<Bool> {
    Binding(get: { set.wrappedValue.contains(id) },
            set: { if $0 { set.wrappedValue.insert(id) } else { set.wrappedValue.remove(id) } })
}

private struct TransferSheet<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.system(size: 15, weight: .semibold))
            content
        }
        .padding(20)
        .frame(width: 440, alignment: .leading)
        .background(SettingsPalette.window)
        .buttonStyle(SettingsButtonStyle())
        .environment(\.colorScheme, .dark)
    }
}

/// As tall as its rows, and scrolling only past a handful of them.
private struct TransferList<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        ViewThatFits(in: .vertical) {
            rows
            ScrollView { rows }
        }
        .frame(maxHeight: 260)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 8) { content }
    }
}

private struct TransferRow: View {
    let title: String
    let detail: String?
    let note: String?
    /// Nil when there is nothing to choose.
    let isOn: Binding<Bool>?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Toggle("", isOn: isOn ?? .constant(false))
                .toggleStyle(.checkbox)
                .labelsHidden()
                .disabled(isOn == nil)
                .accessibilityLabel(title)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                if let detail {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
                if let note {
                    Text(note).font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

private struct TransferNote: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
