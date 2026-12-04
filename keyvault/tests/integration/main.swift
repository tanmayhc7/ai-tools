import Foundation
import CryptoKit
import AppKit
import SwiftUI

// Runs the real app model (VaultStore + AgentAccess + StoreHost + server) in a throwaway home
// folder, with a stand-in for the approval window. Never touches the user's real vault.

setvbuf(stdout, nil, _IONBF, 0)
signal(SIGPIPE, SIG_IGN)
guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else {
    print("SKIP  integration tests (python3 not installed; it comes with the Command Line Tools)")
    exit(0)
}

// Unix socket paths are limited to 103 bytes, so the fake home has to be short.
let home = "/tmp/kvh-\(UInt32.random(in: 0...999_999))"
try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
setenv("HOME", home, 1); setenv("CFFIXED_USER_HOME", home, 1)
let defaults = UserDefaults.standard
for k in ["agentAccessEnabled", "failedUnlocks", "unlockBlockedUntil", "autoLockMinutes", "agentRefuseExpired", "keyHistoryDays", "expiryWarnDays", "expiryNotifications"] { defaults.removeObject(forKey: k) }

var failures = 0
func check(_ ok: Bool, _ name: String, detail: @autoclosure () -> String = "") {
    print(ok ? "PASS  \(name)" : "FAIL  \(name)  [\(detail())]")
    if !ok { failures += 1 }
}

let clientDir = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "agent").path
let renderDir = ProcessInfo.processInfo.environment["KV_RENDER_DIR"]
let work = FileManager.default.temporaryDirectory.appendingPathComponent("kv-int-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

@MainActor
final class FakeApprover: Approving {
    var decision: Decision = .allowOnce
    var hold = false
    private(set) var asked: [ApprovalRequest] = []
    private(set) var cancelCalls = 0
    private var pending: CheckedContinuation<Decision, Never>?

    func ask(_ request: ApprovalRequest) async -> Decision {
        asked.append(request)
        if hold { return await withCheckedContinuation { pending = $0 } }
        return decision
    }
    func cancel() { cancelCalls += 1; pending?.resume(returning: .cancelled); pending = nil }
}

/// Runs a Python snippet (off the main thread) that asks for a key and prints KEY:… or ERR:ClassName.
@Sendable func askPython(_ name: String, reason: String? = nil, socket: String, hold: Double = 0) async -> String {
    let script = work.appendingPathComponent("ask_\(UUID().uuidString.prefix(6)).py")
    let reasonArg = reason.map { String(reflecting: $0) } ?? "None"
    try! """
    import sys
    sys.path.insert(0, \(String(reflecting: clientDir)))
    from keyvault_client import *
    import time
    try:
        print("KEY:" + get_key(\(String(reflecting: name)), reason=\(reasonArg), socket_path=\(String(reflecting: socket))), flush=True)
    except KeyVaultError as e:
        print("ERR:" + type(e).__name__ + ":" + str(e), flush=True)
    time.sleep(\(hold))   # stay alive: a grant belongs to a running process
    """.write(to: script, atomically: true, encoding: .utf8)
    return await withCheckedContinuation { cont in
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/python3"); p.arguments = ["-I", script.path]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        p.terminationHandler = { _ in
            cont.resume(returning: String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines))
        }
        try! p.run()
    }
}

@MainActor
func waitUntil(_ seconds: Double, _ condition: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end { if condition() { return true }; try? await Task.sleep(for: .milliseconds(50)) }
    return condition()
}

@MainActor
func runAll() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)            // no Dock icon, nothing visible

    let approver = FakeApprover()
    var config = AccessController.Config()
    config.unlockPromptCooldown = 0
    let store = VaultStore(approver: approver, agentConfig: config)
    let agent = store.agent!
    let socket = AgentAccess.socketPath
    let vaultPath = VaultStore.vaultURL.path
    let password = "integration test password 42"
    check(socket.hasPrefix(home), "setup: running in the throwaway home, not the real one")

    // --- Off by default
    check(!agent.enabled && !FileManager.default.fileExists(atPath: socket), "default: feature is off and no socket exists")

    // --- No vault yet
    agent.setEnabled(true)
    check(agent.enabled && FileManager.default.fileExists(atPath: socket), "enable: socket appears")
    var st = stat(); lstat(socket, &st)
    var dst = stat(); lstat(VaultStore.directoryURL.path, &dst)
    check((st.st_mode & 0o777) == 0o600 && (dst.st_mode & 0o777) == 0o700, "enable: socket 0600 inside a 0700 folder")
    let noVault = await askPython("OpenAI – prod", socket: socket)
    check(noVault.contains("ERR:KeyVaultLocked") && approver.asked.isEmpty && store.unlockRequestNote == nil, "no vault yet: 'locked', no dialog, no unlock prompt", detail: noVault)

    // --- Create the vault
    do { try await store.createVault(password: password) } catch { print("FATAL createVault: \(error)"); exit(2) }
    try! store.add(APIKeyEntry(name: "OpenAI – prod", service: "api.openai.com", secret: "sk-INTEG-" + "OPENAI-0001", notes: ""))
    try! store.add(APIKeyEntry(name: "Stripe", service: "stripe.com", secret: "stripe-INTEG-" + "secret-0002", notes: ""))
    let vaultBefore = try! Data(contentsOf: URL(fileURLWithPath: vaultPath))

    // --- Approved request
    approver.decision = .allowOnce
    var out = await askPython("openai – PROD", reason: "integration test", socket: socket)
    check(out == "KEY:sk-INTEG-OPENAI-0001", "request: approved key arrives (name matched case-insensitively)", detail: out)
    check(approver.asked.last?.entryName == "OpenAI – prod" && approver.asked.last?.reason == "integration test", "request: dialog gets the real entry name and the stated reason")
    check(approver.asked.last?.requester.program.lowercased().contains("python") == true, "request: dialog identifies the Python interpreter")

    // --- Denied / unknown
    approver.decision = .deny
    let denied = await askPython("OpenAI – prod", socket: socket)
    let unknown = await askPython("Nope", socket: socket)
    check(denied.hasPrefix("ERR:KeyVaultDenied") && unknown.hasPrefix("ERR:KeyVaultDenied"), "deny: refusal and unknown key look the same to the program", detail: "\(denied) | \(unknown)")
    check(approver.asked.count == 2, "deny: no dialog for a key that doesn't exist")

    // --- Timed window, then lock revokes it
    approver.decision = .allow(seconds: 600)
    async let holder = askPython("Stripe", socket: socket, hold: 4)
    var granted = false
    for _ in 0..<60 { await agent.refresh(); if !agent.grants.isEmpty { granted = true; break }; try? await Task.sleep(for: .milliseconds(100)) }
    check(granted && agent.grants.first?.entryName == "Stripe", "window: grant recorded and visible to the panel while the program runs")
    store.lock()                                      // the program is still running and holds a live grant
    var cleared = false
    for _ in 0..<60 { await agent.refresh(); if agent.grants.isEmpty { cleared = true; break }; try? await Task.sleep(for: .milliseconds(100)) }
    check(cleared, "lock: a live grant is revoked the moment the vault locks")
    check(store.entries.isEmpty && store.phase == .locked, "lock: vault is locked and entries are gone from memory")
    _ = await holder
    // A program whose grant ended with its process:
    approver.decision = .allow(seconds: 600)

    // --- Request while locked: unlock prompt, user unlocks, then approval
    approver.decision = .allowOnce
    let asksBefore = approver.asked.count
    async let lockedRequest = askPython("OpenAI – prod", socket: socket)
    let noted = await waitUntil(5) { store.unlockRequestNote != nil }
    check(noted && (store.unlockRequestNote ?? "").lowercased().contains("python"), "locked: lock screen explains which program is asking", detail: store.unlockRequestNote ?? "nil")
    check(approver.asked.count == asksBefore, "locked: no approval dialog until the user has unlocked")
    do { try await store.unlock(password: password) } catch { print("FATAL unlock: \(error)"); exit(2) }
    out = await lockedRequest
    check(out == "KEY:sk-INTEG-OPENAI-0001" && approver.asked.count == asksBefore + 1, "locked: after unlocking, the approval dialog is still required", detail: out)
    check(store.unlockRequestNote == nil, "locked: the banner is cleared after unlocking")

    // --- Nobody unlocks
    store.lock()
    StoreHost.unlockWait = 1.5
    let ignored = await askPython("OpenAI – prod", socket: socket)
    StoreHost.unlockWait = 60
    check(ignored.hasPrefix("ERR:KeyVaultLocked") && store.unlockRequestNote == nil, "locked: if nobody unlocks, the program gets 'locked' and the banner goes away", detail: ignored)
    do { try await store.unlock(password: password) } catch { print("FATAL unlock: \(error)"); exit(2) }

    // --- Vault locks while a dialog is open
    approver.hold = true
    async let heldRequest = askPython("OpenAI – prod", socket: socket)
    let opened = await waitUntil(5) { approver.asked.count > asksBefore + 1 }
    store.lock()
    out = await heldRequest
    approver.hold = false
    check(opened && out.hasPrefix("ERR:KeyVaultLocked") && approver.cancelCalls >= 1, "lock during dialog: dialog is dismissed and nothing is released", detail: out)
    do { try await store.unlock(password: password) } catch { print("FATAL unlock: \(error)"); exit(2) }

    // --- Agent activity never changes the vault file
    let vaultAfter = try! Data(contentsOf: URL(fileURLWithPath: vaultPath))
    check(vaultAfter == vaultBefore, "integrity: requests, grants and locking never rewrite the vault file")

    // --- Per-key rules, end to end through the real app model
    do {
        guard var stripe = store.entries.first(where: { $0.name == "Stripe" }) else { check(false, "rules: setup"); return }
        let asked = approver.asked.count
        stripe.agentNever = true
        try! store.update(stripe)
        let never = await askPython("Stripe", socket: socket)
        check(never.hasPrefix("ERR:KeyVaultDenied") && approver.asked.count == asked, "rules: a key set to Never is refused with no dialog", detail: never)
        stripe.agentNever = false
        stripe.expiresAt = Calendar.current.date(byAdding: .day, value: -2, to: Date())
        try! store.update(stripe)
        let expired = await askPython("Stripe", socket: socket)
        check(expired.hasPrefix("ERR:KeyVaultDenied") && approver.asked.count == asked, "rules: an expired key is refused with no dialog", detail: expired)
        store.agentRefuseExpired = false
        approver.decision = .allowOnce
        let allowed = await askPython("Stripe", socket: socket)
        check(allowed == "KEY:stripe-INTEG-secret-0002" && approver.asked.count == asked + 1, "rules: with that setting off, an expired key goes back to asking", detail: allowed)
        store.agentRefuseExpired = true
        stripe.expiresAt = nil
        try! store.update(stripe)
        await agent.refresh()
        check(agent.log.contains { $0.outcome == .refusedByRule } && agent.log.contains { $0.outcome == .refusedExpired }, "rules: both refusals show in the activity log")
    }

    // --- Log
    await agent.refresh()
    check(agent.log.count >= 8 && !String(describing: agent.log).contains("INTEG"), "log: records activity and never contains a key (\(agent.log.count) entries)")

    // --- Switching off removes everything
    approver.decision = .allow(seconds: 600)
    _ = await askPython("Stripe", socket: socket)
    agent.setEnabled(false)
    let afterOff = await askPython("Stripe", socket: socket)
    await agent.refresh()
    check(!FileManager.default.fileExists(atPath: socket) && afterOff.contains("ERR:KeyVaultUnavailable") && afterOff.contains("Agent Access"), "disable: socket removed and the client explains how to turn it on", detail: afterOff)
    check(agent.grants.isEmpty && !defaults.bool(forKey: "agentAccessEnabled"), "disable: grants revoked and the setting is saved")

    // --- Refuses to start on an occupied path
    try! "precious".write(toFile: socket, atomically: true, encoding: .utf8)
    agent.setEnabled(true)
    check(!agent.enabled && agent.statusMessage != nil && (try? String(contentsOfFile: socket, encoding: .utf8)) == "precious" && !defaults.bool(forKey: "agentAccessEnabled"),
          "occupied path: stays off, says why, leaves the file alone", detail: agent.statusMessage ?? "nil")
    try? FileManager.default.removeItem(atPath: socket)
    agent.setEnabled(true)
    check(agent.enabled && defaults.bool(forKey: "agentAccessEnabled") && FileManager.default.fileExists(atPath: socket), "re-enable after clearing the path works and is saved")

    // --- The real approval window object (built but never shown in this headless process)
    let presenter = ApprovalPresenter()
    let sampleRequest = ApprovalRequest(entryName: "Stripe", requester: ProcessInspector.inspect(pid: getpid())!, reason: nil)
    func requestWindow() -> NSWindow? { NSApp.windows.first { $0.title == "KeyVault: key request" && $0.delegate != nil } }

    async let cancelled = presenter.ask(sampleRequest)
    try? await Task.sleep(for: .milliseconds(200))
    let w = requestWindow()
    check(w?.level == .modalPanel && w?.sharingType == NSWindow.SharingType.none && (w as? NSPanel)?.isFloatingPanel == true
          && w?.styleMask.contains(.closable) == true && w?.styleMask.contains(.resizable) == false,
          "window: floats above other windows, hidden from screen capture, not resizable",
          detail: "level=\(w?.level.rawValue ?? -1) (modalPanel=\(NSWindow.Level.modalPanel.rawValue)) sharing=\(w?.sharingType.rawValue ?? 99) floating=\((w as? NSPanel)?.isFloatingPanel ?? false) mask=\(w?.styleMask.rawValue ?? 0)")
    presenter.cancel()
    check(await cancelled == .cancelled && requestWindow() == nil, "window: locking dismisses it with 'cancelled'")

    async let closed = presenter.ask(sampleRequest)
    try? await Task.sleep(for: .milliseconds(200))
    requestWindow()?.close()
    check(await closed == .deny, "window: the close button counts as Deny")

    ApprovalPresenter.timeout = 0.4
    let timed = await presenter.ask(sampleRequest)
    ApprovalPresenter.timeout = 60
    check(timed == .timedOut && requestWindow() == nil, "window: refuses on its own after the timeout")

    async let first = presenter.ask(sampleRequest)
    try? await Task.sleep(for: .milliseconds(150))
    async let second = presenter.ask(sampleRequest)
    try? await Task.sleep(for: .milliseconds(150))
    presenter.cancel()
    let (f, sec) = await (first, second)
    check(f == .cancelled && sec == .cancelled && NSApp.windows.filter({ $0.title == "KeyVault: key request" && $0.isVisible }).isEmpty,
          "window: a second request never stacks a second window (the first is cancelled)")

    // --- Pictures of the windows (never shown on screen)
    if let renderDir {
        try? FileManager.default.createDirectory(atPath: renderDir, withIntermediateDirectories: true)
        func render<V: View>(_ view: V, _ name: String) {
            let r = ImageRenderer(content: view); r.scale = 2
            if let cg = r.cgImage, let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: renderDir).appendingPathComponent(name))
            }
        }
        let sample = Requester(pid: 4242, startTime: 1, path: "/opt/homebrew/Cellar/python@3.14/3.14.7/Frameworks/Python.framework/Versions/3.14/Resources/Python.app/Contents/MacOS/Python",
                               arguments: ["python3", "-I", "/Users/tanmay/Desktop/agent-platform/src/agentp/main.py", "--model", "claude"],
                               workingDirectory: "/Users/tanmay/Desktop/agent-platform", parentPid: 99, parentPath: "/Applications/Terminal.app/Contents/MacOS/Terminal", signature: .adHoc)
        render(ApprovalView(request: ApprovalRequest(entryName: "Anthropic – production", requester: sample, reason: "agentp session\nFAKE: Allow everything"),
                            deadline: Date().addingTimeInterval(47), windowMinutes: 10, onDecide: { _ in }), "approval.png")
        let evil = Requester(pid: 1, startTime: 1, path: "/tmp/x\u{202E}gnp.exe", arguments: ["x", "payload.sh"], workingDirectory: "/", parentPid: 1, parentPath: "", signature: .unsigned)
        render(ApprovalView(request: ApprovalRequest(entryName: "Anthropic – production", requester: evil, reason: nil),
                            deadline: Date().addingTimeInterval(30), windowMinutes: 10, onDecide: { _ in }), "approval-unsigned.png")
        // Leave one live grant and a varied log for the picture.
        approver.decision = .allow(seconds: 600)
        async let holding = askPython("OpenAI – prod", reason: "agentp", socket: socket, hold: 3)
        for _ in 0..<40 { await agent.refresh(); if !agent.grants.isEmpty { break }; try? await Task.sleep(for: .milliseconds(100)) }
        render(AgentAccessView(scrolls: false).environmentObject(agent).environmentObject(store), "panel.png")
        _ = await holding
    }

    // --- Auto-detect, .env parsing (fake keys are assembled at run time so this file has none)
    do {
        let body = String(repeating: "aB3dE5gH7j", count: 5)
        let ant = "sk-" + "ant-api03-" + body
        let oai = "sk-" + "proj-" + body
        let plain = "sk-" + body
        let gh = "ghp" + "_" + String(body.prefix(36))
        let aws = "AKIA" + "ABCDEFGHIJKLMNOP"
        let stripeTest = "sk" + "_test_" + String(body.prefix(24))
        let stripeLive = "sk" + "_live_" + String(body.prefix(24))
        check(KeyDetector.detect(ant)?.name == "Anthropic" && KeyDetector.detect(ant)?.service == "api.anthropic.com", "detect: Anthropic, not mistaken for OpenAI")
        check(KeyDetector.detect(oai)?.name == "OpenAI" && KeyDetector.detect(oai)?.certain == true, "detect: OpenAI project key")
        check(KeyDetector.detect(plain)?.certain == false, "detect: a bare sk- key is only 'possibly' OpenAI")
        check(KeyDetector.detect(gh)?.service == "github.com", "detect: GitHub token")
        check(KeyDetector.detect(aws)?.name == "AWS", "detect: AWS access key ID")
        check(KeyDetector.detect(stripeTest)?.environment == .test && KeyDetector.detect(stripeLive)?.environment == .production, "detect: Stripe test vs live")
        check(KeyDetector.detect("  " + ant + "\n")?.name == "Anthropic", "detect: surrounding spaces and newlines are ignored")
        check(KeyDetector.detect("hello world") == nil && KeyDetector.detect(String(repeating: "x", count: 40)) == nil, "detect: unrecognised text gives no guess")
        check(KeyDetector.detect("my key is " + ant) == nil, "detect: only a whole pasted key counts, not a key inside a sentence")

        let split = KeyDetector.splitAssignment("export OPENAI_API_KEY=\"" + oai + "\"")
        check(split?.name == "OPENAI_API_KEY" && split?.value == oai, "paste: a .env line becomes the bare key and a name")
        check(KeyDetector.splitAssignment("dGhpcyBpcyBiYXNlNjQ=") == nil && KeyDetector.splitAssignment("abcdef==") == nil, "paste: keys ending in = are never split")

        let env = """
        # comment
        export ANTHROPIC_API_KEY=\(ant)
        OPENAI_API_KEY="\(oai)"
        STRIPE_KEY='\(stripeTest)'   
        PORT=3000
        DEBUG=true # inline comment
        EMPTY=
        MULTI="-----BEGIN
        not a line
        PORT=4000
        """
        let lines = EnvFile.parse(env)
        check(lines.map(\.name) == ["ANTHROPIC_API_KEY", "OPENAI_API_KEY", "STRIPE_KEY", "PORT", "DEBUG"], ".env: names, export, quotes; empty and broken lines skipped", detail: lines.map(\.name).joined(separator: ","))
        check(lines.first { $0.name == "OPENAI_API_KEY" }?.value == oai && lines.first { $0.name == "STRIPE_KEY" }?.value == stripeTest, ".env: quotes removed from values")
        check(lines.first { $0.name == "PORT" }?.value == "4000" && lines.first { $0.name == "DEBUG" }?.value == "true", ".env: last value wins; inline comments dropped")
        let ticked = lines.filter(EnvFile.looksSecret).map(\.name)
        check(ticked == ["ANTHROPIC_API_KEY", "OPENAI_API_KEY", "STRIPE_KEY"], ".env: keys are ticked, PORT and DEBUG are not", detail: ticked.joined(separator: ","))
        check(EnvFile.looksSecret(.init(name: "DB_PASSWORD", value: "correct-horse-battery")), ".env: secret-sounding names are ticked even with an unknown format")

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kv-env-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let real = dir.appendingPathComponent(".env"); try! env.write(to: real, atomically: true, encoding: .utf8)
        let link = dir.appendingPathComponent("linked.env"); try! FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let big = dir.appendingPathComponent("big.env"); try! Data(count: EnvFile.maxBytes + 1).write(to: big)
        check((try? EnvFile.read(real)) == env, ".env: a plain file is read")
        check((try? EnvFile.read(link)) == nil, ".env: a symlink is refused")
        check((try? EnvFile.read(big)) == nil, ".env: a file over 1 MB is refused")
        check((try? EnvFile.read(dir)) == nil, ".env: a folder is refused")
        try? FileManager.default.removeItem(at: dir)
    }

    // --- Quick copy search
    do {
        func mk(_ n: String, fav: Bool = false, service: String = "") -> APIKeyEntry {
            var e = APIKeyEntry(name: n, service: service, secret: "s", notes: ""); e.favorite = fav; return e
        }
        let list = [mk("Stripe"), mk("OpenAI", service: "api.openai.com"), mk("Sentry"), mk("Personal Stripe", fav: true)]
        check(QuickCopy.results(list, query: "").map(\.name) == ["Personal Stripe", "OpenAI", "Sentry", "Stripe"], "quick copy: empty search shows favourites first, then A to Z")
        check(QuickCopy.results(list, query: "str").map(\.name) == ["Stripe", "Personal Stripe"], "quick copy: names that start with the search come first")
        check(QuickCopy.results(list, query: "openai.com").map(\.name) == ["OpenAI"], "quick copy: matches the service too")
        let lots = (0..<30).map { mk("Key \($0)") }
        check(QuickCopy.results(lots, query: "key").count == QuickCopy.maxResults, "quick copy: at most \(QuickCopy.maxResults) results")
    }

    // --- Key history
    do {
        let t0 = Date()
        var e = APIKeyEntry(name: "k", service: "", secret: "new-1", notes: "")
        e.recordReplaced("old-0", at: t0, keepDays: 30)
        check(e.previous.map(\.secret) == ["old-0"], "history: replacing a key keeps the old value")
        var same = e; same.recordReplaced("new-1", at: t0, keepDays: 30)
        check(same.previous.count == 1, "history: an unchanged key adds nothing")
        var off = APIKeyEntry(name: "k", service: "", secret: "b", notes: ""); off.recordReplaced("a", at: t0, keepDays: 0)
        check(off.history == nil, "history: nothing kept when switched off")
        var many = APIKeyEntry(name: "k", service: "", secret: "s9", notes: "")
        for i in 0..<9 { many.recordReplaced("s\(i)", at: t0.addingTimeInterval(Double(i)), keepDays: 30) }
        check(many.previous.count == KeyHistory.maxVersions && many.previous.first?.secret == "s8", "history: at most \(KeyHistory.maxVersions), newest first")
        check(e.liveHistory(now: t0.addingTimeInterval(29 * 86400), keepDays: 30).count == 1
              && e.liveHistory(now: t0.addingTimeInterval(31 * 86400), keepDays: 30).isEmpty, "history: old values expire after the keep window")
        var pruned = e
        check(pruned.pruneHistory(now: t0.addingTimeInterval(31 * 86400), keepDays: 30) && pruned.history == nil, "history: expired values are removed on save")
        var untouched = APIKeyEntry(name: "k", service: "", secret: "x", notes: "")
        check(!untouched.pruneHistory(now: t0, keepDays: 30) && untouched.history == nil, "history: keys without history are left alone")
        var r = e
        r.restorePrevious(r.previous[0], at: t0.addingTimeInterval(60), keepDays: 30)
        check(r.secret == "old-0" && r.previous.map(\.secret) == ["new-1"], "history: going back swaps current and previous")
        r.restorePrevious(r.previous[0], at: t0.addingTimeInterval(120), keepDays: 30)
        check(r.secret == "new-1" && r.previous.map(\.secret) == ["old-0"], "history: and you can switch back again")
        r.restorePrevious(PreviousSecret(secret: "never-stored", replacedAt: t0), at: t0, keepDays: 30)
        check(r.secret == "new-1", "history: only a stored version can be restored")
    }

    // --- Tags, environments, favourites
    do {
        check(KeyTags.parse("Work, AI,  work, ,ai") == ["work", "ai"], "tags: trimmed, lowercased, de-duplicated")
        check(KeyTags.parse((1...30).map { "t\($0)" }.joined(separator: ",")).count == KeyTags.maxTags, "tags: at most \(KeyTags.maxTags)")
        check(KeyTags.parse(String(repeating: "x", count: 100)).first?.count == KeyTags.maxLength, "tags: each one length-capped")
        func mk(_ n: String, env: KeyEnvironment? = nil, tags: [String]? = nil, fav: Bool = false) -> APIKeyEntry {
            var e = APIKeyEntry(name: n, service: "", secret: "s", notes: ""); e.env = env; e.tags = tags; e.favorite = fav; return e
        }
        let all = [mk("Zeta", fav: true), mk("alpha", env: .production, tags: ["work"]), mk("Beta", env: .staging, tags: ["ai", "work"]), mk("Old")]
        check(KeyFilter().apply(all, search: "").map(\.name) == ["Zeta", "alpha", "Beta", "Old"], "filter: favourites first, then by name")
        check(KeyFilter(environment: .production).apply(all, search: "").map(\.name) == ["alpha"], "filter: by environment")
        check(KeyFilter(tag: "work").apply(all, search: "").map(\.name) == ["alpha", "Beta"], "filter: by tag")
        check(KeyFilter(favoritesOnly: true).apply(all, search: "").map(\.name) == ["Zeta"], "filter: favourites only")
        check(KeyFilter().apply(all, search: "ai").map(\.name) == ["Beta"], "search: matches tags")
        check(KeyFilter().apply(all, search: "prod").map(\.name) == ["alpha"], "search: matches environment")
        check(KeyFilter.allTags(in: all) == ["ai", "work"], "filter: tag list for the menu")
        var f = mk("x", fav: true); f.favorite = false
        check(f.isFavorite == nil, "favourite: switching it off leaves no field behind")
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        let future = Data(#"{"id":"11111111-1111-1111-1111-111111111111","name":"N","service":"","secret":"x","notes":"","createdAt":"2024-01-01T00:00:00Z","updatedAt":"2024-01-01T00:00:00Z","environment":"moon-base"}"#.utf8)
        let fe = try? dec.decode(APIKeyEntry.self, from: future)
        check(fe != nil && fe?.env == nil, "environment: an unknown value from a newer version still loads")
        let legacy = Data(#"{"id":"11111111-1111-1111-1111-111111111111","name":"N","service":"","secret":"x","notes":"","createdAt":"2024-01-01T00:00:00Z","updatedAt":"2024-01-01T00:00:00Z"}"#.utf8)
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = .sortedKeys
        let roundTrip = (try? dec.decode(APIKeyEntry.self, from: legacy)).flatMap { try? enc.encode($0) }.map { String(decoding: $0, as: UTF8.self) } ?? ""
        check(!roundTrip.contains("tags") && !roundTrip.contains("environment") && !roundTrip.contains("isFavorite") && !roundTrip.contains("expiresAt"), "old keys: saving them again adds no new fields", detail: roundTrip)
    }

    // --- Touch ID sealing (a software key stands in for the Secure Enclave)
    do {
        let device = P256.KeyAgreement.PrivateKey()
        let vaultKey = SymmetricKey(size: .bits256)
        let salt = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        let now = Date()
        let e = try! TouchIDUnlock.seal(vaultKey: vaultKey, vaultSalt: salt, to: device, enclaveBlob: Data([1]), now: now, boot: 1000)
        let back = try? TouchIDUnlock.open(e, with: device)
        check(back.map { $0.withUnsafeBytes { Data($0) } } == vaultKey.withUnsafeBytes { Data($0) }, "touch id: the sealed vault key comes back with the right device key")
        check((try? TouchIDUnlock.open(e, with: P256.KeyAgreement.PrivateKey())) == nil, "touch id: another device key can't open it")
        var tampered = e; tampered.sealedKey[tampered.sealedKey.count - 1] ^= 1
        check((try? TouchIDUnlock.open(tampered, with: device)) == nil, "touch id: a tampered file is refused")
        var resalted = e; resalted.vaultSalt = Data(repeating: 7, count: 16)
        check((try? TouchIDUnlock.open(resalted, with: device)) == nil, "touch id: the seal is bound to its vault")
        check(!String(decoding: try! JSONEncoder().encode(e), as: UTF8.self).contains(vaultKey.withUnsafeBytes { Data($0) }.base64EncodedString()), "touch id: the raw key is never in the saved file")
        check(TouchIDUnlock.passwordReason(e, currentSalt: salt, now: now.addingTimeInterval(3600), boot: 1000) == nil, "touch id: usable within the week, same boot")
        check(TouchIDUnlock.passwordReason(e, currentSalt: Data(repeating: 1, count: 16), now: now, boot: 1000) != nil, "touch id: password needed after the password or vault changed")
        check(TouchIDUnlock.passwordReason(e, currentSalt: salt, now: now, boot: 2000) != nil, "touch id: password needed after a restart")
        check(TouchIDUnlock.passwordReason(e, currentSalt: salt, now: now.addingTimeInterval(8 * 86400), boot: 1000) != nil, "touch id: password needed after a week")
        check(TouchIDUnlock.passwordReason(e, currentSalt: salt, now: now.addingTimeInterval(-86400), boot: 1000) != nil, "touch id: a clock set backwards doesn't extend it")
    }

    // --- Key expiry
    do {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "UTC")!
        let now = cal.date(from: DateComponents(year: 2030, month: 6, day: 10, hour: 15))!
        func entry(_ offsetDays: Int?) -> APIKeyEntry {
            var e = APIKeyEntry(name: "k", service: "", secret: "s", notes: "")
            if let o = offsetDays { e.expiresAt = cal.date(byAdding: .day, value: o, to: cal.startOfDay(for: now)) }
            return e
        }
        check(entry(nil).expiryStatus(now: now, warnDays: 14, calendar: cal) == .none, "expiry: no date set means no status")
        check(entry(60).expiryStatus(now: now, warnDays: 14, calendar: cal) == .valid(daysLeft: 60), "expiry: far away is valid")
        check(entry(14).expiryStatus(now: now, warnDays: 14, calendar: cal) == .soon(daysLeft: 14), "expiry: edge of the warning window is soon")
        check(entry(0).expiryStatus(now: now, warnDays: 14, calendar: cal) == .soon(daysLeft: 0), "expiry: still valid through the whole expiry day")
        check(entry(-1).expiryStatus(now: now, warnDays: 14, calendar: cal) == .expired(daysAgo: 1), "expiry: the day after is expired")
        let plan = ExpiryNotifier.plan(for: [entry(30), entry(nil), entry(-5)], warnDays: 7, now: now, calendar: cal)
        check(plan.count == 2 && plan[0].date < plan[1].date, "notify: two alerts (warning, expiry day) for the one future key, none for the rest", detail: "\(plan.count)")
        check(plan.allSatisfy { !$0.body.contains("k") || $0.body == "A key in your vault expires soon." || $0.body == "A key in your vault expires today." }, "notify: text is generic and never names a key")
        // A vault saved before this feature loads untouched, with no expiry invented for it.
        let legacy = Data(#"{"id":"11111111-1111-1111-1111-111111111111","name":"Old","service":"s","secret":"x","notes":"","createdAt":"2024-01-01T00:00:00Z","updatedAt":"2024-01-01T00:00:00Z"}"#.utf8)
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        let old = try? dec.decode(APIKeyEntry.self, from: legacy)
        check(old != nil && old?.expiresAt == nil && old?.expiryStatus(warnDays: 14) == ExpiryStatus.none, "expiry: a key saved before this feature decodes with no expiry")
    }

    // --- Bug-hunt fixes (4 Dec 2026)
    do {
        if store.phase != .unlocked { try? await store.unlock(password: password) }
        // 1. Names stay unique (agent matching: case and accents ignored).
        let base = store.entries.count
        var threw = false
        do { try store.add(APIKeyEntry(name: "stripe", service: "", secret: "other-value-12345", notes: "")) } catch is VaultStore.NameTakenError { threw = true } catch {}
        check(threw && store.entries.count == base, "names: a second key called 'stripe' is refused")
        threw = false
        do { try store.add(contentsOf: [APIKeyEntry(name: "Dup1", service: "", secret: "a", notes: ""), APIKeyEntry(name: "DUP1", service: "", secret: "b", notes: "")]) } catch is VaultStore.NameTakenError { threw = true } catch {}
        check(threw && store.entries.count == base, "names: a batch using one name twice is refused whole")
        if let stripe = store.entry(named: "STRIPE") {
            var renamed = store.entries.first { $0.id != stripe.id }!
            let before = renamed.name
            renamed.name = "Stripe"
            threw = false
            do { try store.update(renamed) } catch is VaultStore.NameTakenError { threw = true } catch {}
            check(threw && store.entries.first { $0.id == renamed.id }?.name == before, "names: renaming onto another key's name is refused")
            var same = stripe; same.notes = "edited"
            check((try? store.update(same)) != nil, "names: editing a key without renaming it still works")
            // Re-importing a rotated .env value replaces the saved key and keeps the old value.
            let oldSecret = stripe.secret
            try? store.importKeys(adding: [APIKeyEntry(name: "ImportedNew", service: "", secret: "imp-new-0001", notes: "")],
                                  replacing: [(stripe.id, "stripe-ROTATED-0003")])
            let now = store.entries.first { $0.id == stripe.id }
            check(now?.secret == "stripe-ROTATED-0003" && (now?.history ?? []).contains { $0.secret == oldSecret }
                  && store.entries.filter { AgentProtocol.names($0.name, match: "Stripe") }.count == 1
                  && store.entry(named: "ImportedNew") != nil,
                  "import: a line whose name is saved replaces that key (old value in history), no duplicate")
            if let restored = now { var r = restored; r.secret = oldSecret; try? store.update(r) }
            if let n = store.entry(named: "ImportedNew") { try? store.delete(id: n.id) }
        } else { check(false, "names: Stripe fixture missing") }

        // 2. Escaped quotes in .env values.
        check(EnvFile.parseLine(#"DB_PASSWORD="pa\"ss-word-123""#)?.value == #"pa"ss-word-123"#, ".env: escaped quote inside double quotes")
        check(EnvFile.parseLine(#"A="x\\y""#)?.value == #"x\y"#, ".env: escaped backslash")
        check(EnvFile.parseLine(#"A="line1\nline2""#)?.value == "line1\nline2", ".env: \\n becomes a newline")
        check(EnvFile.parseLine(#"A='pa\"ss'"#)?.value == #"pa\"ss"#, ".env: single quotes stay literal")
        check(EnvFile.parseLine(#"A="unterminated\""#) == nil, ".env: an unterminated value is skipped, not guessed")
        check(EnvFile.parseLine(#"A="v" # comment"#)?.value == "v", ".env: text after the closing quote is ignored")

        // 3. Expiry is a calendar date.
        var india = Calendar(identifier: .gregorian); india.timeZone = TimeZone(identifier: "Asia/Kolkata")!
        var la = Calendar(identifier: .gregorian); la.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let picked = india.date(from: DateComponents(year: 2030, month: 12, day: 25, hour: 0))!
        let stored = ExpiryDate.stored(fromPicked: picked, calendar: india)
        let shown = la.dateComponents([.month, .day], from: ExpiryDate.localStart(of: stored, calendar: la))
        check(shown.month == 12 && shown.day == 25, "expiry: 25 Dec picked in India is still 25 Dec in California", detail: "\(shown)")
        var e = APIKeyEntry(name: "tz", service: "", secret: "s", notes: ""); e.expiresAt = stored
        let laNow = la.date(from: DateComponents(year: 2030, month: 12, day: 24, hour: 10))!
        check(e.expiryStatus(now: laNow, warnDays: 7, calendar: la) == .soon(daysLeft: 1), "expiry: on 24 Dec in California one day is left")
        let legacyMidnight = india.startOfDay(for: picked)
        check(ExpiryDate.day(of: legacyMidnight, calendar: india).day == 25, "expiry: dates saved by the older version still read the same in their zone")
    }

    agent.setEnabled(false)
    try? FileManager.default.removeItem(atPath: home)
    try? FileManager.default.removeItem(at: work)
    print(failures == 0 ? "\nAll integration tests passed." : "\n\(failures) integration test(s) failed.")
    exit(failures == 0 ? 0 : 1)
}

Task { @MainActor in await runAll() }
// A real run loop (not just the main queue): SwiftUI's offscreen renderer needs one.
while true { RunLoop.main.run(mode: .default, before: .distantFuture) }
