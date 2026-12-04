import SwiftUI
import AppKit
import Carbon.HIToolbox

/// Pure part of quick copy: which keys to show for a search. Tested.
enum QuickCopy {
    static let maxResults = 8

    /// Favourites first, then names that *start* with the search, then any other match.
    static func results(_ entries: [APIKeyEntry], query: String) -> [APIKeyEntry] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let matched = KeyFilter().apply(entries, search: q)
        guard !q.isEmpty else { return Array(matched.prefix(maxResults)) }
        let starts = matched.filter { $0.name.lowercased().hasPrefix(q) }
        let rest = matched.filter { !$0.name.lowercased().hasPrefix(q) }
        return Array((starts + rest).prefix(maxResults))
    }
}

/// The search-and-copy list used by both the menu-bar icon and the ⌥⌘K panel.
/// It shows key names only; values are never displayed here.
struct QuickCopyView: View {
    @EnvironmentObject private var store: VaultStore
    var onClose: () -> Void = {}
    var onOpenMain: () -> Void = {}

    @Local private var query = ""
    @Local private var selected = 0
    @Local private var copiedName: String?
    @FocusState private var searchFocused: Bool

    private var results: [APIKeyEntry] { QuickCopy.results(store.entries, query: query) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if store.phase == .unlocked {
                unlockedBody
            } else {
                lockedBody
            }
            Divider()
            HStack {
                Button("Open KeyVault") { onOpenMain(); onClose() }
                Spacer()
                if store.phase == .unlocked {
                    Button("Lock") { store.lock(); onClose() }
                }
            }
            .buttonStyle(.link).font(.callout)
        }
        .padding(12)
        .frame(width: 320)
    }

    private var lockedBody: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("KeyVault is locked", systemImage: "lock.fill").font(.headline)
            Text("Open KeyVault to unlock it, then copy keys from here.")
                .font(.callout).foregroundStyle(.secondary)
            if store.touchIDEnabled && store.touchIDBlockedReason == nil {
                Button {
                    Task { try? await store.unlockWithTouchID() }
                } label: { Label("Unlock with Touch ID", systemImage: "touchid") }
            }
        }
    }

    private var unlockedBody: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("Search keys", text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($searchFocused)
                .onSubmit { copy(at: selected) }
                .onKeyPress(.downArrow) { selected = min(selected + 1, max(results.count - 1, 0)); return .handled }
                .onKeyPress(.upArrow) { selected = max(selected - 1, 0); return .handled }
                .onKeyPress(.escape) { onClose(); return .handled }
                .onChange(of: query) { selected = 0 }
            if let copiedName {
                Label("Copied “\(copiedName)” · clears in \(VaultStore.clipboardClearSeconds)s", systemImage: "checkmark.circle.fill")
                    .font(.caption).foregroundStyle(.green)
            }
            if results.isEmpty {
                Text(store.entries.isEmpty ? "No keys yet." : "No matching keys.")
                    .font(.callout).foregroundStyle(.secondary).padding(.vertical, 6)
            }
            ForEach(Array(results.enumerated()), id: \.element.id) { i, e in
                Button { copy(at: i) } label: {
                    HStack(spacing: 8) {
                        Avatar(name: e.name, size: 22)
                        VStack(alignment: .leading, spacing: 0) {
                            HStack(spacing: 4) {
                                Text(e.name).lineLimit(1)
                                if let env = e.env { EnvironmentChip(env: env) }
                            }
                            if !e.service.isEmpty {
                                Text(e.service).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        Spacer()
                        if i == selected { Image(systemName: "return").font(.caption).foregroundStyle(.secondary) }
                    }
                    .padding(.horizontal, 6).padding(.vertical, 4)
                    .contentShape(Rectangle())
                    .background(i == selected ? Color.accentColor.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
            }
            Text("↑↓ to choose · Return to copy").font(.caption2).foregroundStyle(.tertiary)
        }
        .onAppear { searchFocused = true; query = ""; copiedName = nil; selected = 0 }
    }

    private func copy(at index: Int) {
        guard results.indices.contains(index) else { return }
        let e = results[index]
        store.copyToClipboard(e.secret)
        copiedName = e.name
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { onClose() }
    }
}

/// A small floating window for the global shortcut, like Spotlight. Closes when it loses focus.
@MainActor
final class QuickCopyPanel: NSObject, NSWindowDelegate {
    static let shared = QuickCopyPanel()
    weak var store: VaultStore?
    var openMain: () -> Void = {}
    private var panel: NSPanel?

    func toggle() {
        if let panel, panel.isVisible { close(); return }
        guard let store else { return }
        let p = NSPanel(contentRect: .zero, styleMask: [.titled, .fullSizeContentView],
                        backing: .buffered, defer: false)
        p.titleVisibility = .hidden
        p.titlebarAppearsTransparent = true
        p.isFloatingPanel = true
        p.level = .floating
        p.sharingType = .none            // never in screenshots or recordings
        p.isReleasedWhenClosed = false
        p.delegate = self
        p.contentView = NSHostingView(rootView: QuickCopyView(onClose: { [weak self] in self?.close() },
                                                              onOpenMain: { [weak self] in self?.openMain() })
            .environmentObject(store))
        p.setContentSize(p.contentView!.fittingSize)
        p.center()
        panel = p
        NSApp.activate(ignoringOtherApps: true)
        p.makeKeyAndOrderFront(nil)
    }

    func close() { panel?.orderOut(nil); panel = nil }

    func windowDidResignKey(_ notification: Notification) { close() }
}

/// A system-wide shortcut (⌥⌘K) using Carbon's hot-key API, which needs no Accessibility permission.
@MainActor
final class GlobalHotKey {
    static let shared = GlobalHotKey()
    static let display = "⌥⌘K"
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?
    var action: () -> Void = {}

    func setEnabled(_ on: Bool) {
        on ? register() : unregister()
    }

    private func register() {
        guard ref == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { GlobalHotKey.shared.action() } }
            return noErr
        }, 1, &spec, nil, &handler)
        let id = EventHotKeyID(signature: OSType(0x4B56_4C54), id: 1)   // "KVLT"
        RegisterEventHotKey(UInt32(kVK_ANSI_K), UInt32(optionKey | cmdKey), id, GetApplicationEventTarget(), 0, &ref)
    }

    private func unregister() {
        if let ref { UnregisterEventHotKey(ref) }
        if let handler { RemoveEventHandler(handler) }
        ref = nil; handler = nil
    }
}
