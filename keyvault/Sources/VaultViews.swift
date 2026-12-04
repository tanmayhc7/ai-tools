import SwiftUI
import AppKit
import UniformTypeIdentifiers

enum EditorTarget: Identifiable {
    case new
    case edit(APIKeyEntry)
    var id: String {
        switch self { case .new: return "new"; case .edit(let e): return e.id.uuidString }
    }
}

struct VaultView: View {
    @EnvironmentObject private var store: VaultStore
    @EnvironmentObject private var agent: AgentAccess
    @Local private var showingAgents = false
    @Local private var selection: APIKeyEntry.ID?
    @Local private var search = ""
    @Local private var editing: EditorTarget?
    @Local private var changingPassword = false
    @Local private var errorMessage: String?
    @Local private var envImport: EnvImportRequest?
    @AppStorage("showInMenuBar") private var showInMenuBar = true

    @Local private var filter = KeyFilter()

    private var filtered: [APIKeyEntry] { filter.apply(store.entries, search: search) }

    var body: some View {
        NavigationSplitView {
            List(filtered, selection: $selection) { entry in
                EntryRow(entry: entry, warnDays: store.expiryWarnDays).tag(entry.id)
                    .contextMenu {
                        Button(entry.favorite ? "Remove from Favourites" : "Add to Favourites") {
                            run { try store.setFavorite(entry.id, !entry.favorite) }
                        }
                    }
            }
            .safeAreaInset(edge: .top) {
                let n = store.expiringEntries.count
                if n > 0 {
                    Button { selection = store.expiringEntries.first?.id } label: {
                        Label("\(n) key\(n == 1 ? "" : "s") expired or expiring soon", systemImage: "exclamationmark.triangle.fill")
                            .font(.callout).foregroundStyle(.orange)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12).padding(.vertical, 8)
                    }
                    .buttonStyle(.plain)
                    .background(.orange.opacity(0.12))
                }
            }
            .searchable(text: $search, placement: .sidebar, prompt: "Search keys")
            .overlay {
                if store.entries.isEmpty {
                    ContentUnavailableView("No keys yet", systemImage: "key",
                                           description: Text("Click + to add your first API key."))
                } else if filtered.isEmpty && search.isEmpty {
                    ContentUnavailableView("No keys match this filter", systemImage: "line.3.horizontal.decrease.circle",
                                           description: Text("Change or clear the filter above the list."))
                } else if filtered.isEmpty {
                    ContentUnavailableView.search(text: search)
                }
            }
            .safeAreaInset(edge: .bottom) { FilterBar(filter: $filter, tags: KeyFilter.allTags(in: store.entries)) }
            .navigationSplitViewColumnWidth(min: 220, ideal: 260)
        } detail: {
            if let id = selection, let entry = store.entries.first(where: { $0.id == id }) {
                EntryDetailView(entry: entry,
                                onEdit: { editing = .edit(entry) },
                                onFavorite: { run { try store.setFavorite(entry.id, !entry.favorite) } },
                                onDelete: { run { try store.delete(id: entry.id); selection = nil } })
                    .id(entry.id)
            } else {
                ContentUnavailableView("Select a key", systemImage: "key.horizontal",
                                       description: Text("\(store.entries.count) key\(store.entries.count == 1 ? "" : "s") stored · encrypted with AES-256-GCM"))
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button { editing = .new } label: { Label("Add Key", systemImage: "plus") }
                    .keyboardShortcut("n", modifiers: .command)
                    .help("Add an API key (⌘N)")
                Menu {
                    Button("Change Master Password…") { changingPassword = true }
                    Picker("Auto-lock After", selection: $store.autoLockMinutes) {
                        Text("1 minute").tag(1)
                        Text("5 minutes").tag(5)
                        Text("15 minutes").tag(15)
                        Text("30 minutes").tag(30)
                        Text("Never").tag(0)
                    }
                    Picker("Warn Before Expiry", selection: $store.expiryWarnDays) {
                        Text("3 days").tag(3)
                        Text("7 days").tag(7)
                        Text("14 days").tag(14)
                        Text("30 days").tag(30)
                    }
                    Toggle("Expiry Notifications", isOn: $store.expiryNotifications)
                    Toggle("Show in Menu Bar", isOn: $showInMenuBar)
                    Toggle("Quick Copy Shortcut (\(GlobalHotKey.display))", isOn: $store.quickCopyShortcut)
                    Picker("Keep Replaced Keys For", selection: $store.keyHistoryDays) {
                        Text("7 days").tag(7)
                        Text("30 days").tag(30)
                        Text("90 days").tag(90)
                        Text("Don't keep").tag(0)
                    }
                    if TouchIDUnlock.hardwareAvailable {
                        Toggle("Unlock with Touch ID", isOn: Binding(get: { store.touchIDEnabled },
                                                                     set: { on in run { try store.setTouchID(on) } }))
                    }
                    Button(agent.grants.isEmpty ? "Agent Access…" : "Agent Access (\(agent.grants.count) active)…") {
                        showingAgents = true
                    }
                    Divider()
                    Button("Import from .env File…") { importEnv() }
                    Button("Export Encrypted Backup…") { exportBackup() }
                    Button("Show Vault File in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([VaultStore.vaultURL])
                    }
                } label: { Label("Settings", systemImage: "gearshape") }
                Button { store.lock() } label: { Label("Lock", systemImage: "lock.fill") }
                    .help("Lock vault (⌘L)")
            }
        }
        .sheet(item: $editing) { target in
            EntryEditor(target: target) { entry in
                run {
                    switch target {
                    case .new: try store.add(entry); selection = entry.id
                    case .edit: try store.update(entry)
                    }
                }
            }
        }
        .sheet(isPresented: $changingPassword) { ChangePasswordView() }
        .sheet(isPresented: $showingAgents) { AgentAccessView() }
        .sheet(item: $envImport) { req in EnvImportView(request: req) }
        .alert("Something went wrong", isPresented: Binding(get: { errorMessage != nil },
                                                             set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(errorMessage ?? "") }
    }

    private func importEnv() {
        let panel = NSOpenPanel()
        panel.title = "Import from .env File"
        panel.message = "Choose a .env file. You'll pick which lines to import before anything is saved."
        panel.showsHiddenFiles = true          // .env files are hidden in Finder
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        run {
            let lines = EnvFile.parse(try EnvFile.read(url))
            guard !lines.isEmpty else { throw EnvImportError.empty }
            envImport = EnvImportRequest(url: url, lines: lines)
        }
    }

    private func exportBackup() {
        let panel = NSSavePanel()
        panel.title = "Export Encrypted Backup"
        panel.message = "The file stays encrypted. You'll need your current master password to open it."
        panel.nameFieldStringValue = "KeyVault-backup-\(Date().formatted(.iso8601.year().month().day())).json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        run { try store.export(to: url) }
    }

    private func run(_ action: () throws -> Void) {
        do { try action() } catch { errorMessage = error.localizedDescription }
    }
}

struct Avatar: View {
    let name: String
    var size: CGFloat = 30

    private var color: Color {
        let palette: [Color] = [.blue, .purple, .pink, .orange, .teal, .indigo, .green, .red]
        let sum = name.unicodeScalars.reduce(0) { $0 &+ Int($1.value) }
        return palette[sum % palette.count]
    }

    var body: some View {
        Text(String(name.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased())
            .font(.system(size: size * 0.45, weight: .semibold, design: .rounded))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(color.gradient, in: RoundedRectangle(cornerRadius: size * 0.28, style: .continuous))
    }
}

struct PreviousKeyRow: View {
    let version: PreviousSecret
    let keepDays: Int
    let onRestore: () -> Void
    let onForget: () -> Void
    @EnvironmentObject private var store: VaultStore
    @Local private var revealed = false

    private var masked: String {
        String(repeating: "•", count: 12) + (version.secret.count > 12 ? String(version.secret.suffix(4)) : "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(revealed ? version.secret : masked)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .lineLimit(revealed ? nil : 1)
            HStack(spacing: 10) {
                Text("Replaced \(version.replacedAt.formatted(.relative(presentation: .named)))")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(revealed ? "Hide" : "Reveal") { revealed.toggle() }
                Button("Copy") { store.copyToClipboard(version.secret) }
                Button("Use This Key", action: onRestore)
                Button(role: .destructive, action: onForget) { Image(systemName: "trash") }
                    .help("Forget this old key now")
            }
            .buttonStyle(.link).font(.caption)
        }
        .padding(10)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct FilterBar: View {
    @Binding var filter: KeyFilter
    let tags: [String]

    var body: some View {
        HStack(spacing: 6) {
            Menu {
                Toggle("Favourites Only", isOn: $filter.favoritesOnly)
                Picker("Environment", selection: $filter.environment) {
                    Text("Any").tag(KeyEnvironment?.none)
                    ForEach(KeyEnvironment.allCases) { Text($0.label).tag(Optional($0)) }
                }
                if !tags.isEmpty {
                    Picker("Tag", selection: $filter.tag) {
                        Text("Any").tag(String?.none)
                        ForEach(tags, id: \.self) { Text($0).tag(Optional($0)) }
                    }
                }
                if filter.isActive {
                    Divider()
                    Button("Clear Filter") { filter = KeyFilter() }
                }
            } label: {
                Label(summary, systemImage: filter.isActive ? "line.3.horizontal.decrease.circle.fill"
                                                            : "line.3.horizontal.decrease.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            Spacer()
        }
        .font(.callout)
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(.bar)
    }

    private var summary: String {
        var parts: [String] = []
        if filter.favoritesOnly { parts.append("Favourites") }
        if let e = filter.environment { parts.append(e.label) }
        if let t = filter.tag { parts.append("#\(t)") }
        return parts.isEmpty ? "Filter" : parts.joined(separator: " · ")
    }
}

struct EnvironmentChip: View {
    let env: KeyEnvironment
    var body: some View {
        Text(env.short)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 5).padding(.vertical, 1)
            .foregroundStyle(color)
            .background(color.opacity(0.15), in: Capsule())
    }
    private var color: Color {
        switch env {
        case .production: return .red
        case .staging: return .orange
        case .development: return .blue
        case .test: return .gray
        case .personal: return .purple
        }
    }
}

enum ExpiryStyle {
    static func color(_ s: ExpiryStatus) -> Color {
        if case .expired = s { return .red }
        return s.needsAttention ? .orange : .secondary
    }
}

struct EntryRow: View {
    let entry: APIKeyEntry
    var warnDays = 14
    var body: some View {
        HStack(spacing: 10) {
            Avatar(name: entry.name)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(entry.name).lineLimit(1)
                    if let env = entry.env { EnvironmentChip(env: env) }
                    Spacer(minLength: 0)
                    if entry.favorite {
                        Image(systemName: "star.fill").font(.caption2).foregroundStyle(.yellow)
                            .accessibilityLabel("Favourite")
                    }
                }
                if !entry.service.isEmpty {
                    Text(entry.service).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                if case let st = entry.expiryStatus(warnDays: warnDays), st.needsAttention {
                    Text(st.label).font(.caption2.weight(.semibold))
                        .foregroundStyle(ExpiryStyle.color(st))
                }
            }
        }
        .padding(.vertical, 3)
    }
}

struct EntryDetailView: View {
    let entry: APIKeyEntry
    let onEdit: () -> Void
    var onFavorite: () -> Void = {}
    let onDelete: () -> Void

    @EnvironmentObject private var store: VaultStore
    @Local private var revealed = false
    @Local private var copiedAt: Date?
    @Local private var confirmDelete = false
    @Local private var restoring: PreviousSecret?

    private var masked: String {
        let tail = entry.secret.count > 12 ? String(entry.secret.suffix(4)) : ""
        return String(repeating: "•", count: 20) + tail
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 14) {
                    Avatar(name: entry.name, size: 52)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.name).font(.title.weight(.semibold)).textSelection(.enabled)
                        if !entry.service.isEmpty {
                            Text(entry.service).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                        if entry.env != nil || !entry.tagList.isEmpty {
                            HStack(spacing: 5) {
                                if let env = entry.env { EnvironmentChip(env: env) }
                                ForEach(entry.tagList, id: \.self) { t in
                                    Text("#\(t)").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .padding(.top, 2)
                        }
                    }
                    Spacer()
                    Button(action: onFavorite) {
                        Image(systemName: entry.favorite ? "star.fill" : "star")
                            .foregroundStyle(entry.favorite ? .yellow : .secondary)
                            .font(.title3)
                    }
                    .buttonStyle(.borderless)
                    .help(entry.favorite ? "Remove from Favourites" : "Add to Favourites")
                }

                section("API Key") {
                    Text(revealed ? entry.secret : masked)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
                    HStack(spacing: 8) {
                        Button { revealed.toggle() } label: {
                            Label(revealed ? "Hide" : "Reveal", systemImage: revealed ? "eye.slash" : "eye")
                        }
                        Button {
                            store.copyToClipboard(entry.secret)
                            copiedAt = Date()
                        } label: {
                            Label(copiedAt == nil ? "Copy" : "Copied", systemImage: copiedAt == nil ? "doc.on.doc" : "checkmark")
                        }
                        .keyboardShortcut("c", modifiers: [.command, .shift])
                        if copiedAt != nil {
                            Text("Clipboard clears in \(VaultStore.clipboardClearSeconds)s")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }

                let older = entry.liveHistory(now: Date(), keepDays: store.keyHistoryDays)
                if !older.isEmpty {
                    section("Previous keys") {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(older, id: \.self) { v in
                                PreviousKeyRow(version: v, keepDays: store.keyHistoryDays,
                                               onRestore: { restoring = v },
                                               onForget: { try? store.forgetPrevious(entry.id, v) })
                            }
                            Text("Kept for \(store.keyHistoryDays) days after being replaced, encrypted like everything else. Scripts and agents only ever get the current key.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }

                if !entry.notes.isEmpty {
                    section("Notes") {
                        Text(entry.notes).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }

                section("Details") {
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                        GridRow {
                            Text("Created").foregroundStyle(.secondary)
                            Text(entry.createdAt.formatted(date: .abbreviated, time: .shortened))
                        }
                        GridRow {
                            Text("Modified").foregroundStyle(.secondary)
                            Text(entry.updatedAt.formatted(date: .abbreviated, time: .shortened))
                        }
                        if entry.agentNever {
                            GridRow {
                                Text("Scripts and agents").foregroundStyle(.secondary)
                                Label("Never", systemImage: "hand.raised.fill").foregroundStyle(.orange)
                            }
                        }
                        if let exp = entry.expiresAt {
                            let st = entry.expiryStatus(warnDays: store.expiryWarnDays)
                            GridRow {
                                Text("Expires").foregroundStyle(.secondary)
                                HStack(spacing: 6) {
                                    Text(ExpiryDate.localStart(of: exp).formatted(date: .abbreviated, time: .omitted))
                                    Text("· \(st.label)").foregroundStyle(ExpiryStyle.color(st))
                                }
                            }
                        }
                    }
                    .font(.callout)
                }

                HStack {
                    Button("Edit", action: onEdit)
                    Button("Delete", role: .destructive) { confirmDelete = true }
                }
            }
            .padding(28)
            .frame(maxWidth: 640, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: copiedAt) {
            guard copiedAt != nil else { return }
            try? await Task.sleep(for: .seconds(VaultStore.clipboardClearSeconds))
            copiedAt = nil
        }
        .confirmationDialog("Go back to the previous key?",
                            isPresented: Binding(get: { restoring != nil }, set: { if !$0 { restoring = nil } })) {
            Button("Use Previous Key") {
                if let v = restoring { try? store.restorePrevious(entry.id, v) }
                restoring = nil
            }
        } message: {
            Text("The current key moves to Previous keys, so you can switch back.")
        }
        .confirmationDialog("Delete “\(entry.name)”?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive, action: onDelete)
        } message: {
            Text("This permanently removes the key from your vault.")
        }
    }

    @ViewBuilder
    private func section<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased())
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            content()
        }
    }
}

struct EntryEditor: View {
    let target: EditorTarget
    let onSave: (APIKeyEntry) -> Void
    @EnvironmentObject private var store: VaultStore
    @Local private var suggestion: KeyDetector.Suggestion?

    @Environment(\.dismiss) private var dismiss
    @Local private var name: String
    @Local private var service: String
    @Local private var secret: String
    @Local private var notes: String
    @Local private var showSecret = false
    @Local private var agentNever: Bool
    @Local private var environment: KeyEnvironment?
    @Local private var tagText: String
    @Local private var hasExpiry: Bool
    @Local private var expiry: Date
    private let offersExpiry: Bool

    init(target: EditorTarget, onSave: @escaping (APIKeyEntry) -> Void) {
        self.target = target
        self.onSave = onSave
        var existing: APIKeyEntry?
        if case .edit(let e) = target { existing = e }
        _name = Local(wrappedValue: existing?.name ?? "")
        _service = Local(wrappedValue: existing?.service ?? "")
        _secret = Local(wrappedValue: existing?.secret ?? "")
        _notes = Local(wrappedValue: existing?.notes ?? "")
        _agentNever = Local(wrappedValue: existing?.agentNever ?? false)
        _environment = Local(wrappedValue: existing?.env)
        _tagText = Local(wrappedValue: existing?.tagList.joined(separator: ", ") ?? "")
        _hasExpiry = Local(wrappedValue: existing?.expiresAt != nil)
        _expiry = Local(wrappedValue: existing?.expiresAt.map { ExpiryDate.localStart(of: $0) }
                        ?? (Calendar.current.date(byAdding: .day, value: 90, to: Date()) ?? Date()))
        // Keys saved before this feature are left alone: the field only appears for new keys,
        // or for a key that already has an expiry.
        offersExpiry = existing == nil || existing?.expiresAt != nil
    }

    private var isNew: Bool { if case .new = target { return true }; return false }
    private var editingID: APIKeyEntry.ID? { if case .edit(let e) = target { return e.id }; return nil }

    /// Another key with the name being typed. Only blocks saving if the name was changed onto it
    /// (keys that already share a name from an older version can still be edited and renamed).
    private var nameClash: APIKeyEntry? {
        guard !trimmedName.isEmpty, let other = store.entry(named: trimmedName, excluding: editingID) else { return nil }
        return other
    }
    private var nameChangedOntoClash: Bool {
        guard nameClash != nil else { return false }
        if case .edit(let e) = target { return !AgentProtocol.names(e.name, match: trimmedName) }
        return true
    }

    private func article(_ word: String) -> String {
        ["a", "e", "i", "o", "u"].contains(word.prefix(1).lowercased()) ? "an" : "a"
    }

    /// Cleans up what was pasted and fills in empty fields. Never overwrites what you typed.
    private func applyPaste() {
        if let (varName, value) = KeyDetector.splitAssignment(secret) {
            secret = value                        // triggers onChange again with the bare key
            if name.trimmingCharacters(in: .whitespaces).isEmpty { name = varName }
            return
        }
        suggestion = KeyDetector.detect(secret)
        guard let s = suggestion else { return }
        if name.trimmingCharacters(in: .whitespaces).isEmpty { name = s.name }
        if service.trimmingCharacters(in: .whitespaces).isEmpty { service = s.service }
        if environment == nil, let env = s.environment { environment = env }
    }
    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedSecret: String { secret.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(isNew ? "Add API Key" : "Edit API Key")
                .font(.title3.weight(.semibold))
                .padding([.horizontal, .top], 20)
            Form {
                TextField("Name", text: $name, prompt: Text("e.g. OpenAI – production"))
                TextField("Service", text: $service, prompt: Text("e.g. api.openai.com"))
                HStack {
                    Group {
                        if showSecret {
                            TextField("API key", text: $secret, prompt: Text("Paste key"))
                        } else {
                            SecureField("API key", text: $secret, prompt: Text("Paste key"))
                        }
                    }
                    .font(.system(.body, design: .monospaced))
                    .autocorrectionDisabled()
                    .onChange(of: secret) { applyPaste() }
                    Button { showSecret.toggle() } label: {
                        Image(systemName: showSecret ? "eye.slash" : "eye")
                    }
                    .buttonStyle(.borderless)
                    .help(showSecret ? "Hide key" : "Show key")
                }
                if let suggestion {
                    Label(suggestion.certain ? "Looks like \(article(suggestion.kind)) \(suggestion.kind)"
                                             : "Possibly \(article(suggestion.kind)) \(suggestion.kind)",
                          systemImage: "sparkles")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let clash = nameClash {
                    Label("Another key is already called “\(clash.name)”. Scripts and agents couldn't tell them apart.",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.orange)
                }
                if let dup = store.entry(withSecret: trimmedSecret, excluding: editingID) {
                    Label("This key is already saved as “\(dup.name)”.", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.orange)
                }
                Picker("Environment", selection: $environment) {
                    Text("None").tag(KeyEnvironment?.none)
                    ForEach(KeyEnvironment.allCases) { Text($0.label).tag(Optional($0)) }
                }
                TextField("Tags", text: $tagText, prompt: Text("Optional, e.g. work, ai"))
                if offersExpiry {
                    Toggle("Key expires", isOn: $hasExpiry)
                    if hasExpiry {
                        DatePicker("Expiry date", selection: $expiry, in: Date()..., displayedComponents: .date)
                        HStack {
                            Text("Quick set").foregroundStyle(.secondary)
                            ForEach([30, 90, 365], id: \.self) { d in
                                Button(d == 365 ? "1 year" : "\(d) days") {
                                    expiry = Calendar.current.date(byAdding: .day, value: d, to: Date()) ?? expiry
                                }.buttonStyle(.link)
                            }
                        }.font(.callout)
                    }
                }
                Picker("Scripts and agents", selection: $agentNever) {
                    Text("Ask each time").tag(false)
                    Text("Never").tag(true)
                }
                TextField("Notes", text: $notes, prompt: Text("Optional"), axis: .vertical)
                    .lineLimit(3...6)
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save", action: save)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(trimmedName.isEmpty || trimmedSecret.isEmpty || nameChangedOntoClash)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 480)
    }

    private func save() {
        var entry: APIKeyEntry
        if case .edit(let e) = target { entry = e } else {
            entry = APIKeyEntry(name: "", service: "", secret: "", notes: "")
        }
        entry.name = trimmedName
        entry.service = service.trimmingCharacters(in: .whitespacesAndNewlines)
        entry.secret = trimmedSecret
        entry.notes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        // Only set the new fields when they hold something, so an untouched old key stays byte-identical.
        if environment != entry.env { entry.env = environment }
        if agentNever != entry.agentNever { entry.agentNever = agentNever }
        let parsed = KeyTags.parse(tagText)
        if parsed != entry.tagList { entry.tags = parsed.isEmpty ? nil : parsed }
        if offersExpiry { entry.expiresAt = hasExpiry ? ExpiryDate.stored(fromPicked: expiry) : nil }
        onSave(entry)
        dismiss()
    }
}

struct ChangePasswordView: View {
    @EnvironmentObject private var store: VaultStore
    @Environment(\.dismiss) private var dismiss
    @Local private var current = ""
    @Local private var new = ""
    @Local private var confirm = ""
    @Local private var busy = false
    @Local private var error: String?

    private var valid: Bool { !current.isEmpty && PasswordPolicy.problem(new) == nil && new == confirm }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Change Master Password").font(.title3.weight(.semibold))
            Text("Your vault is re-encrypted with a key derived from the new password and a fresh salt.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            SecureField("Current password", text: $current)
            SecureField("New password (12+ characters)", text: $new)
            SecureField("Confirm new password", text: $confirm)
            StrengthMeter(password: new)
            if !new.isEmpty, let p = PasswordPolicy.problem(new) {
                Text(p).font(.caption).foregroundStyle(.secondary)
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(action: change) {
                    if busy { ProgressView().controlSize(.small) } else { Text("Change Password") }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!valid || busy)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(22)
        .frame(width: 400)
    }

    private func change() {
        busy = true; error = nil
        Task {
            do {
                try await store.changePassword(current: current, new: new)
                dismiss()
            } catch VaultError.wrongPassword {
                error = "Current password is incorrect."
            } catch {
                self.error = error.localizedDescription
            }
            busy = false
        }
    }
}
