import Foundation

/// Optional labels that help find keys once there are many. Every field is optional, so keys
/// saved before these existed load unchanged and are never rewritten to add them.
enum KeyEnvironment: String, CaseIterable, Identifiable {
    case production, staging, development, test, personal
    var id: String { rawValue }
    var label: String { rawValue.capitalized }
    var short: String {
        switch self {
        case .production: return "prod"
        case .staging: return "staging"
        case .development: return "dev"
        case .test: return "test"
        case .personal: return "personal"
        }
    }
}

extension APIKeyEntry {
    /// Stored as text so an unknown value (from a newer version) can never stop the vault loading.
    var env: KeyEnvironment? {
        get { environment.flatMap(KeyEnvironment.init(rawValue:)) }
        set { environment = newValue?.rawValue }
    }
    var favorite: Bool {
        get { isFavorite ?? false }
        set { isFavorite = newValue ? true : nil }
    }
    var tagList: [String] { tags ?? [] }
}

enum KeyTags {
    static let maxTags = 10
    static let maxLength = 24

    /// "Work, AI,  work, " → ["work", "ai"]: lowercased, trimmed, de-duplicated, bounded.
    static func parse(_ text: String) -> [String] {
        var seen = Set<String>(), out: [String] = []
        for raw in text.split(whereSeparator: { $0 == "," || $0 == "\n" }) {
            let t = String(raw.trimmingCharacters(in: .whitespaces).lowercased().prefix(maxLength))
            if t.isEmpty || seen.contains(t) { continue }
            seen.insert(t); out.append(t)
            if out.count == maxTags { break }
        }
        return out
    }
}

struct KeyFilter: Equatable {
    var environment: KeyEnvironment?
    var tag: String?
    var favoritesOnly = false
    var isActive: Bool { environment != nil || tag != nil || favoritesOnly }

    func apply(_ entries: [APIKeyEntry], search: String) -> [APIKeyEntry] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        return entries.filter { e in
            if favoritesOnly && !e.favorite { return false }
            if let environment, e.env != environment { return false }
            if let tag, !e.tagList.contains(tag) { return false }
            if q.isEmpty { return true }
            return e.name.lowercased().contains(q) || e.service.lowercased().contains(q)
                || e.notes.lowercased().contains(q) || e.tagList.contains { $0.contains(q) }
                || (e.env.map { $0.rawValue.contains(q) || $0.short.contains(q) } ?? false)
        }
        // Favourites first, then by name.
        .sorted { a, b in
            if a.favorite != b.favorite { return a.favorite }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    static func allTags(in entries: [APIKeyEntry]) -> [String] {
        Array(Set(entries.flatMap(\.tagList))).sorted()
    }
}
