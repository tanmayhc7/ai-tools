import Foundation
import UserNotifications

/// Where a key stands against its (optional) expiry date. Pure logic, no UI.
enum ExpiryStatus: Equatable {
    case none                    // no expiry set (every key saved before this feature)
    case valid(daysLeft: Int)    // comfortably in the future
    case soon(daysLeft: Int)     // within the warning window; 0 = expires today
    case expired(daysAgo: Int)

    var needsAttention: Bool {
        switch self { case .soon, .expired: return true; default: return false }
    }

    var label: String {
        switch self {
        case .none: return ""
        case .valid(let d): return d == 1 ? "Expires tomorrow" : "Expires in \(d) days"
        case .soon(let d): return d == 0 ? "Expires today" : d == 1 ? "Expires tomorrow" : "Expires in \(d) days"
        case .expired(let d): return d == 1 ? "Expired yesterday" : "Expired \(d) days ago"
        }
    }
}

extension APIKeyEntry {
    /// A key is valid through the whole calendar day of its expiry date.
    func expiryStatus(now: Date = Date(), warnDays: Int, calendar: Calendar = .current) -> ExpiryStatus {
        guard let expiresAt else { return .none }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now),
                                           to: calendar.startOfDay(for: expiresAt)).day ?? 0
        if days < 0 { return .expired(daysAgo: -days) }
        return days <= warnDays ? .soon(daysLeft: days) : .valid(daysLeft: days)
    }
}

enum ExpiryNotifier {
    static let prefix = "keyvault.expiry."
    static let maxPending = 40   // macOS allows 64 pending notifications per app

    /// What to notify, and when. Pure so it can be tested. Text is deliberately generic:
    /// notifications show on lock screens and in screen shares, so they never name a key.
    static func plan(for entries: [APIKeyEntry], warnDays: Int, now: Date = Date(),
                     calendar: Calendar = .current) -> [(id: String, date: Date, body: String)] {
        var out: [(String, Date, String)] = []
        for e in entries {
            guard let exp = e.expiresAt else { continue }
            let day = calendar.startOfDay(for: exp)
            let events: [(String, Int, String)] = [
                ("warn", -warnDays, "A key in your vault expires soon."),
                ("day", 0, "A key in your vault expires today."),
            ]
            for (tag, offset, text) in events {
                guard let d = calendar.date(byAdding: .day, value: offset, to: day),
                      let at = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: d),
                      at > now else { continue }
                out.append(("\(prefix)\(e.id.uuidString).\(tag)", at, text))
            }
        }
        return Array(out.sorted { $0.1 < $1.1 }.prefix(maxPending))
    }

    private static var available: Bool { Bundle.main.bundleIdentifier != nil }   // false in unbundled tests

    /// Replaces every pending expiry notification with the current plan.
    static func reschedule(entries: [APIKeyEntry], warnDays: Int, enabled: Bool) {
        guard available else { return }
        let center = UNUserNotificationCenter.current()
        center.getPendingNotificationRequests { pending in
            let old = pending.map(\.identifier).filter { $0.hasPrefix(prefix) }
            center.removePendingNotificationRequests(withIdentifiers: old)
            guard enabled else { return }
            let items = plan(for: entries, warnDays: warnDays)
            guard !items.isEmpty else { return }
            center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                guard granted else { return }
                for item in items {
                    let c = UNMutableNotificationContent()
                    c.title = "KeyVault"
                    c.body = item.body
                    let parts = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: item.date)
                    center.add(UNNotificationRequest(identifier: item.id, content: c,
                        trigger: UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)))
                }
            }
        }
    }
}
