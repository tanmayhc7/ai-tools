import SwiftUI
import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// With the menu-bar icon on, closing the window keeps KeyVault running in the menu bar.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !(UserDefaults.standard.object(forKey: "showInMenuBar") as? Bool ?? true)
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // No core dumps: a crash must never write decrypted keys to disk.
        var noCore = rlimit(rlim_cur: 0, rlim_max: 0)
        setrlimit(RLIMIT_CORE, &noCore)
        // Refuse debugger attachment (lldb/gdb) so another process can't read decrypted keys.
        // ptrace isn't exported to Swift, so look it up (RTLD_DEFAULT = -2; PT_DENY_ATTACH = 31).
        typealias Ptrace = @convention(c) (CInt, pid_t, UnsafeMutableRawPointer?, CInt) -> CInt
        if let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "ptrace") {
            _ = unsafeBitCast(sym, to: Ptrace.self)(31, 0, nil, 0)
        }

        if !VaultStore.acquireInstanceLock() {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: "local.keyvault.app")
                .filter { $0 != NSRunningApplication.current }
            if let other = others.first {
                other.activate()
            } else {
                let alert = NSAlert()
                alert.messageText = "KeyVault is already open"
                alert.informativeText = "Only one copy can run at a time, so edits can't overwrite each other."
                alert.runModal()
            }
            exit(0)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Keep vault contents out of screenshots and screen recordings — including sheets
        // and any window created later.
        let hide: @Sendable (Notification) -> Void = { note in
            MainActor.assumeIsolated { (note.object as? NSWindow)?.sharingType = .none }
        }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didBecomeMainNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main, using: hide)
        }
        NSApp.windows.forEach { $0.sharingType = .none }
    }
}

/// The one vault model. Held outside the `App` on purpose: an `App` that observes the store
/// rebuilds every scene and the main menu on each change, and with a menu-bar item that turned
/// into an endless redraw loop (100% CPU, then a crash). Views observe the store themselves.
@MainActor
enum AppModel {
    static let store = VaultStore()
}

@main
struct KeyVaultApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @AppStorage("showInMenuBar") private var showInMenuBar = true
    private var store: VaultStore { AppModel.store }

    var body: some Scene {
        Window("KeyVault", id: "main") {
            RootView()
                .modifier(QuickCopyWiring(store: store))
                .environmentObject(store)
                .environmentObject(store.agent)
                .frame(minWidth: 780, minHeight: 500)
        }
        .defaultSize(width: 920, height: 600)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("Vault") {
                Button("Lock Vault") { AppModel.store.lock() }
                    .keyboardShortcut("l", modifiers: [.command])
            }
        }

        // SwiftUI may write this binding back while it updates the menu bar; ignoring writes that
        // don't change anything stops that from scheduling yet another update.
        MenuBarExtra(isInserted: Binding(get: { showInMenuBar },
                                         set: { if $0 != showInMenuBar { showInMenuBar = $0 } })) {
            MenuBarContent().environmentObject(store)
        } label: {
            MenuBarIcon(store: store)
        }
        .menuBarExtraStyle(.window)
    }
}

/// The menu-bar icon: a filled key while unlocked. It observes the store itself, so a change
/// redraws only this icon, not the whole app.
struct MenuBarIcon: View {
    @ObservedObject var store: VaultStore
    var body: some View {
        Image(systemName: store.phase == .unlocked ? "key.fill" : "key")
            .accessibilityLabel("KeyVault")
    }
}

/// Wires the quick-copy panel and the global shortcut to this app's window and store.
struct MenuBarContent: View {
    @EnvironmentObject private var store: VaultStore
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss

    /// The menu-bar panel's own window. SwiftUI's `dismiss` isn't documented to close a
    /// `.window`-style MenuBarExtra, so it is closed directly as well.
    @Local private var holder = WindowHolder()

    var body: some View {
        QuickCopyView(onClose: close, onOpenMain: openMain)
            .background(WindowReader(holder: holder))
            .onAppear(perform: wire)
    }

    private func close() {
        dismiss()
        if let w = holder.window, w.isVisible { w.close() }
    }

    private func openMain() {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }

    private func wire() {
        QuickCopyPanel.shared.store = store
        QuickCopyPanel.shared.openMain = openMain
    }
}

struct QuickCopyWiring: ViewModifier {
    let store: VaultStore
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content.onAppear {
            QuickCopyPanel.shared.store = store
            QuickCopyPanel.shared.openMain = {
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            }
            GlobalHotKey.shared.action = { QuickCopyPanel.shared.toggle() }
            GlobalHotKey.shared.setEnabled(store.quickCopyShortcut)
        }
    }
}

/// Remembers the window a SwiftUI view is in, without observing anything (no redraws).
final class WindowHolder { weak var window: NSWindow? }

struct WindowReader: NSViewRepresentable {
    let holder: WindowHolder
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async { [weak v] in holder.window = v?.window }
        return v
    }
    func updateNSView(_ v: NSView, context: Context) {
        if holder.window == nil { DispatchQueue.main.async { [weak v] in holder.window = v?.window } }
    }
}
