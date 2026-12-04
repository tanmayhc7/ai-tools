import Foundation

/// A key value that was replaced. Kept (encrypted, like everything in the vault) for a while so
/// you can roll back if the new key breaks something.
struct PreviousSecret: Codable, Hashable {
    var secret: String
    var replacedAt: Date
}

enum KeyHistory {
    static let maxVersions = 5
    static let dayChoices = [0, 7, 30, 90]   // 0 = don't keep old keys
}

extension APIKeyEntry {
    var previous: [PreviousSecret] { history ?? [] }

    /// Records `old` as the newest previous version. Same value twice is stored once.
    mutating func recordReplaced(_ old: String, at now: Date, keepDays: Int) {
        guard keepDays > 0, !old.isEmpty, old != secret else { return }
        var list = previous.filter { $0.secret != old && $0.secret != secret }
        list.insert(PreviousSecret(secret: old, replacedAt: now), at: 0)
        history = Array(list.prefix(KeyHistory.maxVersions))
    }

    /// Previous versions still inside the keep window, newest first.
    func liveHistory(now: Date, keepDays: Int) -> [PreviousSecret] {
        guard keepDays > 0 else { return [] }
        let cutoff = now.addingTimeInterval(-Double(keepDays) * 86400)
        return previous.filter { $0.replacedAt > cutoff && $0.replacedAt <= now.addingTimeInterval(300) }
    }

    /// Drops versions past the keep window. Returns true if anything changed.
    mutating func pruneHistory(now: Date, keepDays: Int) -> Bool {
        guard history != nil else { return false }
        let live = liveHistory(now: now, keepDays: keepDays)
        let new: [PreviousSecret]? = live.isEmpty ? nil : live
        if new == history { return false }
        history = new
        return true
    }

    /// Makes a previous version current again; the current one becomes the newest previous version.
    mutating func restorePrevious(_ version: PreviousSecret, at now: Date, keepDays: Int) {
        guard previous.contains(version) else { return }
        let current = secret
        history = previous.filter { $0 != version }
        secret = version.secret
        recordReplaced(current, at: now, keepDays: max(keepDays, 1))
        if history?.isEmpty == true { history = nil }
        updatedAt = now
    }
}
