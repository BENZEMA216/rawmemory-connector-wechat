import CoreFoundation
import Foundation

/// Extra local permission boundary for linking observations and owner review.
/// Normal chat capture does not depend on this opt-in.
enum GroupConsent {
    private static let controls = [
        "personal_mode.json", "plugins/plugins_state.json", "builtin_modules_config.json"
    ]

    static func stamp(_ root: URL, review: Bool = false) -> ChatControlStamp? {
        let links = "plugin_state/rawmemory-connector-wechat/sender_links.json"
        // The optional ledger is never an authorization file. Python rejects
        // untrusted links and still permits reviewing direct observations.
        let dirs = review ? ["plugin_state", "plugin_state/rawmemory-connector-wechat"] : []
        if review, let stamp = ChatControlStamp(in: root, additional: controls + [links], directories: dirs) {
            return stamp
        }
        return ChatControlStamp(in: root, additional: controls, directories: dirs)
    }


    // Verify the same pause journal shape used for delayed imports. A broken
    // archive must not authorize learning during a prior private interval.
    private static func validJournal(_ obj: [String: Any], archive: Bool, now: Int64) -> Bool {
        func timestamp(_ raw: Any?) -> Int64? {
            guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                  !CFNumberIsFloatType(n), n.int64Value >= 0 else { return nil }
            return n.int64Value
        }
        guard let intervals = obj["intervals"] else {
            return !archive && obj["archived_intervals"] == nil
        }
        guard let windows = intervals as? [[Any]], let until = timestamp(obj["paused_until_ms"]),
              until <= now else { return false }
        if let marker = obj["archived_intervals"] {
            guard let n = marker as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID(),
                  !archive || !n.boolValue else { return false }
        }
        if archive && (until != 0 || windows.isEmpty) { return false }
        var last: Int64 = 0
        for interval in windows {
            guard interval.count == 2, let start = timestamp(interval[0]), let end = timestamp(interval[1]),
                  last <= start, start < end, !(start <= now && now < end) else { return false }
            last = end
        }
        return true
    }

    // Apply both sets of denials without ever using a former alias as a
    // positive room match. An old alias may point to a newer redaction.
    private static func roomAllowed(_ room: (id: String, title: String), rules: [[String: Any]]) -> Bool {
        var opaque = Set<String>()
        func keys(_ raw: String) -> Set<String> {
            let plain = raw.replacingOccurrences(of: "\u{FE0F}", with: "").replacingOccurrences(of: "\u{FE0E}", with: "")
            let key = ChatAmbientPolicy.canonicalSessionKey(for: plain)
            if key.hasPrefix("wx_amb_"), key.count == 19, key.suffix(12).allSatisfy({ $0.isHexDigit }) {
                opaque.insert(key)
            }
            var keys = ChatAmbientPolicy().restrictionKeys(for: plain)
            keys.insert(ChatAmbientPolicy.canonicalSessionID(for: raw))
            keys.insert(ChatAmbientPolicy.canonicalSessionID(for: plain))
            keys.remove("")
            return keys
        }
        var denied = Set<String>(), edges = [String: Set<String>]()
        for config in rules {
            for field in ["ambient_exclude_titles", "exclude_sessions"] {
                for title in config[field] as? [String] ?? [] { denied.formUnion(keys(title)) }
            }
            for (title, tier) in config["session_tiers"] as? [String: String] ?? [:] where tier == "redacted" {
                denied.formUnion(keys(title))
            }
        }
        if denied.isEmpty { return true }
        for config in rules {
            for field in ["session_aliases", "session_display_names"] {
                for (a, b) in config[field] as? [String: String] ?? [:] where !a.isEmpty && !b.isEmpty {
                    let group = keys(a).union(keys(b))
                    guard let first = group.first else { continue }
                    edges[first, default: []].formUnion(group)
                    for key in group { edges[key, default: []].insert(first) }
                }
            }
        }
        var pending = Array(denied)
        while let next = pending.popLast() {
            guard let connected = edges[next] else { continue }
            for label in connected where denied.insert(label).inserted { pending.append(label) }
        }
        let restrictedIDs = opaque.intersection(denied)
        guard denied.isDisjoint(with: keys(room.id).union(keys(room.title))) else { return false }
        if restrictedIDs.isEmpty { return true }
        // A presentation selector may alter the stored ID without changing
        // what the owner sees. It can veto a link, never establish one.
        let original = ChatAmbientPolicy.canonicalSessionKey(for: room.title)
        let old = String(original.filter { !ChatAmbientPolicy.middleDots.contains($0) })
        for key in Set([original, old]) {
            guard let alternates = NativeWeChatOCRSensor.PictographTitle.alternateIDs(for: key, forReview: true),
                  restrictedIDs.isDisjoint(with: alternates) else { return false }
        }
        return true
    }

    static func approved(_ root: URL, room: (id: String, title: String)? = nil) -> Bool {
        guard let before = stamp(root), LocalSupplement.canonicalApproved(in: root) else { return false }
        let policy = ChatAmbientPolicy.load(from: root, migrateLegacy: false)
        guard policy.allowGroupRecall else { return false }
        if let room, !policy.allowsGroupRecall(id: room.id, title: room.title) { return false }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        var archived = false
        var configurations = [[String: Any]]()
        let names = controls + ["plugin_configs/rawmemory-connector-wechat.json",
                                "inbox/chat/chat_allowlist.json", "privacy_pause.json", "privacy_pause_history.json"]
        for name in names {
            if name == "privacy_pause_history.json" && !archived { continue }
            let path = root.appendingPathComponent(name)
            var info = stat()
            guard lstat(path.path, &info) == 0 else {
                guard errno == ENOENT, name == "builtin_modules_config.json" ||
                        name == "privacy_pause.json" || name == "inbox/chat/chat_allowlist.json" else { return false }
                continue
            }
            guard info.st_uid == getuid(), info.st_nlink == 1, (info.st_mode & S_IFMT) == S_IFREG,
                  path.resolvingSymlinksInPath().path == path.path,
                  let data = ChatAmbientPolicy.readRegularFileSafely(at: path),
                  let object = unambiguous(data) else { return false }
            if name == "privacy_pause.json" {
                guard validJournal(object, archive: false, now: now) else { return false }
                archived = object["archived_intervals"] as? Bool ?? false
            }
            if name == "privacy_pause_history.json" {
                guard validJournal(object, archive: true, now: now) else { return false }
            }
            if name.hasPrefix("plugin_configs/") || name.hasPrefix("inbox/") {
                if let error = object["config_error"] {
                    guard let flag = error as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID(),
                          !flag.boolValue else { return false }
                }
                configurations.append(object)
            }
            if name == "builtin_modules_config.json" {
                guard let modules = object["modules"] as? [String: Any] else { return false }
                if let entry = modules["chat"] {
                    guard let chat = entry as? [String: Any] else { return false }
                    if let raw = chat["enabled"] {
                        guard let enabled = raw as? NSNumber, CFGetTypeID(enabled) == CFBooleanGetTypeID(),
                              enabled.boolValue else { return false }
                    }
                    if let tier = chat["privacy_tier"] {
                        guard let value = tier as? String, ["local_only", "shareable"].contains(value) else { return false }
                    }
                }
            }
        }
        if let room, !roomAllowed(room, rules: configurations) { return false }
        return LocalSupplement.canonicalApproved(in: root) &&
            policy == ChatAmbientPolicy.load(from: root, migrateLegacy: false) && before == stamp(root)
    }

    /// Foundation may coalesce duplicate keys before decoding. Count member
    /// separators outside strings and compare with all the decoded members,
    /// including nested maps and escaped versions of the same key.
    static func unambiguous(_ data: Data) -> [String: Any]? {
        guard String(data: data, encoding: .utf8) != nil, !data.contains(0),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var quoted = false, escaped = false
        var total = 0
        var last: UInt8 = 0
        for b in data {
            if escaped { escaped = false; continue }
            if quoted && b == 92 { escaped = true; continue }
            if b == 34 { quoted.toggle() }
            if quoted || b == 32 || b == 9 || b == 13 || b == 10 { continue }
            if b == 58 { total += 1 }
            if last == 44 && (b == 93 || b == 125) { return nil }
            last = b
        }
        var work: [Any] = [root]
        while let node = work.popLast() {
            if let map = node as? [String: Any] {
                total -= map.count
                work.append(contentsOf: map.values)
            } else if let list = node as? [Any] {
                work.append(contentsOf: list)
            }
        }
        return total == 0 && !quoted ? root : nil
    }
}
