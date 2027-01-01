import Foundation

extension ChatAmbientPolicy {
    static let middleDots = Set("·•・‧∙⋅")

    // Old helpers discarded the middle dot. Vision may also substitute
    // a bullet, period or short dash. These alternatives only veto access.
    // They must never route a message or add a watch/allowlist match.
    private static func dotVariants(_ key: String) -> Set<String> {
        guard key.contains(where: middleDots.contains) else { return [key] }
        let parts = key.split(omittingEmptySubsequences: false, whereSeparator: middleDots.contains)
        var variants: Set<String> = [key]
        for mark in middleDots.map(String.init) + ["", "-", "."] {
            variants.insert(parts.joined(separator: mark))
        }
        variants.remove("")
        return variants
    }

    func restrictionKeys(for title: String) -> Set<String> {
        let key = Self.canonicalSessionKey(for: title)
        var keys = Self.dotVariants(key)
        guard keys.count > 1 else { return keys }

        let display = Self.normalizeTitle(title)
        let legacy = WeChatText.singleLine(String(display.filter { !Self.middleDots.contains($0) }))
        var candidates = keys.union([display, legacy, Self.normalizeTitle(legacy)])
        for variant in keys { candidates.insert(Self.canonicalSessionID(for: variant)) }
        for candidate in candidates where !candidate.isEmpty {
            keys.insert(Self.canonicalSessionKey(for: candidate))
            // Follow the same two explicit links as resolveSession, without
            // ever adopting the old account or its display name.
            if let first = sessionAliases[candidate] {
                for target in [first, sessionAliases[first] ?? first] {
                    keys.insert(Self.canonicalSessionKey(for: target))
                    if let name = sessionDisplayNames[target] { keys.insert(Self.canonicalSessionKey(for: name)) }
                }
            }
        }
        return keys
    }

    static func matchesRestriction(_ key: String, against keys: Set<String>) -> Bool {
        if keys.contains(key) { return true }
        guard key.contains(where: middleDots.contains) else { return false }
        return !dotVariants(key).isDisjoint(with: keys)
    }
}
