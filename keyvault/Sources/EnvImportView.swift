import SwiftUI
import AppKit

enum EnvImportError: LocalizedError {
    case empty
    var errorDescription: String? { "No NAME=value lines were found in that file." }
}

struct EnvImportRequest: Identifiable {
    let id = UUID()
    let url: URL
    let lines: [EnvFile.Line]
}

/// Lets you choose which lines of a `.env` file become vault keys. Nothing is saved until
/// you press Import, and the file itself is only touched if you ask for it to go to the Trash.
struct EnvImportView: View {
    let request: EnvImportRequest
    @EnvironmentObject private var store: VaultStore
    @Environment(\.dismiss) private var dismiss

    private struct Row: Identifiable {
        let id = UUID()
        var include: Bool
        var name: String
        let value: String
        let suggestion: KeyDetector.Suggestion?
        let duplicateOf: String?
    }

    @Local private var rows: [Row] = []
    @Local private var imported: Int?
    @Local private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Import from \(request.url.lastPathComponent)").font(.title3.weight(.semibold))
            if let imported {
                doneBody(imported)
            } else {
                chooseBody
            }
        }
        .padding(20)
        .frame(width: 560)
        .onAppear(perform: build)
    }

    private var chooseBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Values that look like keys are ticked. Values are hidden; names can be changed. A ticked line whose name is already saved replaces that key's value (the old value is kept in key history).")
                .font(.callout).foregroundStyle(.secondary)
            ScrollView {
                VStack(spacing: 6) {
                    ForEach($rows) { $row in
                        HStack(spacing: 10) {
                            Toggle("", isOn: $row.include).labelsHidden()
                            VStack(alignment: .leading, spacing: 2) {
                                TextField("Name", text: $row.name).textFieldStyle(.roundedBorder)
                                Text(detail(row)).font(.caption)
                                    .foregroundStyle(row.duplicateOf != nil || replaces(row) != nil ? .orange : .secondary)
                            }
                            Text(SecretRules.mask(row.value))
                                .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                                .frame(width: 130, alignment: .trailing)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            .frame(maxHeight: 320)
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Import \(selectedCount) Key\(selectedCount == 1 ? "" : "s")", action: importSelected)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(selectedCount == 0)
            }
        }
    }

    private func doneBody(_ n: Int) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Imported \(n) key\(n == 1 ? "" : "s").", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            Text("\(request.url.lastPathComponent) still holds these keys in plain text. If your project doesn't need it anymore, you can move it to the Trash (you can still restore it from there).")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Keep File") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Move File to Trash") {
                    do { try FileManager.default.trashItem(at: request.url, resultingItemURL: nil); dismiss() }
                    catch { self.error = error.localizedDescription }
                }
            }
        }
    }

    private var selectedCount: Int { rows.filter { $0.include && !$0.name.trimmingCharacters(in: .whitespaces).isEmpty }.count }

    /// The saved key a row would replace: one with the same name (agent matching rules).
    private func replaces(_ row: Row) -> APIKeyEntry? {
        let name = row.name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return nil }
        return store.entry(named: name)
    }

    private func detail(_ row: Row) -> String {
        if let d = row.duplicateOf { return "Already saved as “\(d)”" }
        if let r = replaces(row) {
            return "Replaces the saved “\(r.name)” (old value kept in history). Rename to keep both."
        }
        if let s = row.suggestion { return (s.certain ? "" : "Possibly ") + s.kind }
        return "Unrecognised value"
    }

    private func build() {
        guard rows.isEmpty else { return }
        rows = request.lines.map { l in
            let dup = store.entry(withSecret: l.value)?.name
            return Row(include: dup == nil && EnvFile.looksSecret(l), name: l.name, value: l.value,
                       suggestion: KeyDetector.detect(l.value), duplicateOf: dup)
        }
    }

    private func importSelected() {
        let source = request.url.lastPathComponent
        var replacing: [(id: APIKeyEntry.ID, secret: String)] = []
        let new: [APIKeyEntry] = rows.filter { $0.include }.compactMap { r in
            let name = r.name.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return nil }
            if let existing = replaces(r) {
                if replacing.contains(where: { $0.id == existing.id }) {
                    // Two lines for one saved key: keep the later one, as dotenv does.
                    replacing.removeAll { $0.id == existing.id }
                }
                replacing.append((existing.id, r.value))
                return nil
            }
            var e = APIKeyEntry(name: name, service: r.suggestion?.service ?? "", secret: r.value,
                                notes: "Imported from \(source)")
            if let env = r.suggestion?.environment { e.env = env }
            return e
        }
        do {
            try store.importKeys(adding: new, replacing: replacing)
            imported = new.count + replacing.count; error = nil
        }
        catch { self.error = error.localizedDescription }
    }
}
