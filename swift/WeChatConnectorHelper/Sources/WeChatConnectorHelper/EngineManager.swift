import CryptoKit
import Foundation

struct ChatAmbientPolicy {
    var allowSessions: Set<String> = []
    var ambientOcrEnabled: Bool = true
    var ocrCaptureAllLocalOnly: Bool = true
    var ambientNotifEnabled: Bool = true
    var notifCaptureAllLocalOnly: Bool = true
    var captureMomentsEnabled: Bool = true
    var captureArticlesEnabled: Bool = true
    var articlesDefaultShareable: Bool = true
    var captureFavoritesEnabled: Bool = true
    var captureChannelsEnabled: Bool = false
    var captureMiniProgramEnabled: Bool = false
    var ambientWatchTitles: Set<String> = []
    var ambientExcludeTitles: Set<String> = []
    var rawWatchTitles: [String] = []
    var rawExcludeTitles: [String] = []
    var selfNames: [String] = []
    var watchDirs: [String] = []
    var defaultAllowedTier: String = "shareable"
    var projectMap: [String: String] = [:]
    var sessionTiers: [String: String] = [:]
    var sessionAliases: [String: String] = [:]
    var sessionDisplayNames: [String: String] = [:]

    private static let nonChatTitles: Set<String> = [
        "微信", "wechat", "搜索", "search", "聊天", "通讯录", "收藏", "朋友圈", "视频号",
        "看一看", "搜一搜", "小程序", "图片查看", "图片与视频", "文件预览", "设置", "偏好设置",
        "更多", "置顶", "折叠置顶聊天", "聊天记录", "订阅号消息", "服务通知", "微信团队",
        "腾讯新闻", "微信运动", "公众号", "微信当前窗口", "登录", "微信登录", "语音通话", "视频通话",
        "详情", "群聊的聊天记录", "合并转发的聊天记录", "收藏详情", "消息详情", "资料设置",
        "朋友权限", "发现", "文件", "图片", "视频", "链接", "音乐", "新建群聊", "选择联系人",
        "moments", "channels", "mini program", "settings", "preferences", "favorites",
    ]
    private static let iconArtifactGlyphs = CharacterSet(charactersIn: "□▢◯⊕⊗✕×≡⋮⋯▸▾◂▴⊞⊡🔔🔕📌···…")
    private static let singleBoxGlyphs: Set<Character> = ["回", "口", "囗", "十", "一", "二", "三", "丨", "日", "目", "田"]

    static func normalizeTitle(_ raw: String) -> String {
        var s = raw.precomposedStringWithCompatibilityMapping
        s = s.unicodeScalars.filter { !iconArtifactGlyphs.contains($0) }.map(String.init).joined()
        s = s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        if let range = s.range(of: #"\s*[（(]\d+[）)]$"#, options: .regularExpression) {
            s.removeSubrange(range)
        }
        s = s.replacingOccurrences(of: #"([\p{Han}])\s+([A-Za-z0-9])"#, with: "$1$2", options: .regularExpression)
        s = s.replacingOccurrences(of: #"([A-Za-z0-9])\s+([\p{Han}])"#, with: "$1$2", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func canonicalSessionKey(for title: String) -> String {
        let norm = normalizeTitle(title)
        let compact = norm.split(whereSeparator: { $0.isWhitespace }).joined().lowercased()
        return compact.isEmpty ? norm.lowercased() : compact
    }

    static func canonicalSessionID(for title: String) -> String {
        let key = canonicalSessionKey(for: title)
        let digest = Insecure.SHA1.hash(data: Data(key.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "wx_amb_\(hex.prefix(12))"
    }

    static func isPlausibleChatTitle(_ raw: String) -> Bool {
        let norm = normalizeTitle(raw)
        if norm.isEmpty { return false }
        let lower = norm.lowercased()
        if nonChatTitles.contains(lower) || norm.hasSuffix("的聊天记录") { return false }
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") { return false }
        if norm.range(of: #"^(?:昨天|今天|前天|星期[一二三四五六日天]|周[一二三四五六日天]|\d{1,2}月\d{1,2}日|\d{4}[/-]\d{1,2}[/-]\d{1,2})?\s*(?:上午|下午|晚上|凌晨|中午)?\s*\d{1,2}:\d{2}$"#, options: .regularExpression) != nil {
            return false
        }
        let alphaNumOrCJK = norm.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || ($0.value >= 0x4E00 && $0.value <= 0x9FFF)
        }
        if alphaNumOrCJK.isEmpty { return false }
        if norm.count == 1 {
            guard let ch = norm.first else { return false }
            let isCJK = ch.unicodeScalars.allSatisfy { $0.value >= 0x4E00 && $0.value <= 0x9FFF }
            return isCJK && !singleBoxGlyphs.contains(ch)
        }
        if norm.count <= 4 {
            let boxChars = norm.filter { $0 == "回" || $0 == "口" || $0 == "囗" }
            if !boxChars.isEmpty {
                let realCJK = norm.unicodeScalars.filter {
                    ($0.value >= 0x4E00 && $0.value <= 0x9FFF) && $0.value != 0x56DE && $0.value != 0x53E3 && $0.value != 0x56D7
                }
                if realCJK.isEmpty { return false }
            }
        }
        return true
    }

    static func levenshtein(_ a: String, _ b: String) -> Int {
        if a == b { return 0 }
        let ca = Array(a), cb = Array(b)
        if ca.isEmpty { return cb.count }
        if cb.isEmpty { return ca.count }
        var prev = Array(0...cb.count)
        for (i, chA) in ca.enumerated() {
            var curr = [Int](repeating: 0, count: cb.count + 1)
            curr[0] = i + 1
            for (j, chB) in cb.enumerated() {
                curr[j + 1] = min(prev[j + 1] + 1, curr[j] + 1, prev[j] + (chA == chB ? 0 : 1))
            }
            prev = curr
        }
        return prev[cb.count]
    }

    private static func asciiDigitRuns(_ s: String) -> [String] {
        var runs: [String] = []
        var cur = ""
        for ch in s {
            if ch.isASCII && ch.isNumber { cur.append(ch) }
            else if !cur.isEmpty { runs.append(cur); cur = "" }
        }
        if !cur.isEmpty { runs.append(cur) }
        return runs
    }

    static func titlesFuzzyMatch(_ a: String, _ b: String) -> Bool {
        let ka = canonicalSessionKey(for: a), kb = canonicalSessionKey(for: b)
        if ka.isEmpty || kb.isEmpty { return false }
        if ka == kb { return true }
        let minLen = min(ka.count, kb.count), maxLen = max(ka.count, kb.count)
        if minLen < 5 || (maxLen - minLen) > 2 { return false }
        if asciiDigitRuns(ka) != asciiDigitRuns(kb) { return false }
        let maxDist = minLen >= 10 ? 2 : 1
        let d = levenshtein(ka, kb)
        return d <= maxDist && (1.0 - Double(d) / Double(maxLen)) >= 0.82
    }

    func resolveSession(for rawTitle: String, knownSessions: [(sid: String, name: String)]) -> (sid: String, name: String) {
        let norm = Self.normalizeTitle(rawTitle)
        let key = Self.canonicalSessionKey(for: norm)
        let defaultSID = Self.canonicalSessionID(for: norm)

        if let target = sessionAliases[defaultSID] ?? sessionAliases[key] ?? sessionAliases[norm] {
            let finalSID = sessionAliases[target] ?? target
            let disp = sessionDisplayNames[finalSID] ?? knownSessions.first(where: { $0.sid == finalSID })?.name ?? norm
            return (finalSID, disp)
        }
        for (aliasKey, target) in sessionAliases {
            if !aliasKey.hasPrefix("wx_"), Self.titlesFuzzyMatch(norm, aliasKey) {
                let finalSID = sessionAliases[target] ?? target
                let disp = sessionDisplayNames[finalSID] ?? knownSessions.first(where: { $0.sid == finalSID })?.name ?? norm
                return (finalSID, disp)
            }
        }
        for item in knownSessions {
            if item.sid == defaultSID {
                return (item.sid, sessionDisplayNames[item.sid] ?? (item.name.isEmpty ? norm : item.name))
            }
            if !item.name.isEmpty && Self.titlesFuzzyMatch(norm, item.name) {
                let finalSID = sessionAliases[item.sid] ?? item.sid
                return (finalSID, sessionDisplayNames[finalSID] ?? item.name)
            }
        }
        return (defaultSID, sessionDisplayNames[defaultSID] ?? norm)
    }

    func resolvePrivacy(sessionID: String, sessionName: String) -> (tier: String, project: String?) {
        let key = Self.canonicalSessionKey(for: sessionName)
        let allowed = allowSessions.contains(sessionID)
            || allowSessions.contains(sessionName)
            || allowSessions.contains(where: { Self.canonicalSessionKey(for: $0) == key })
        let project = projectMap[sessionID] ?? projectMap[sessionName]
        guard allowed else { return ("local_only", project) }
        let tier = sessionTiers[sessionID] ?? sessionTiers[sessionName] ?? defaultAllowedTier
        return (tier == "redacted" ? "redacted" : "shareable", project)
    }

    func isTitleExcluded(_ title: String) -> Bool {
        let key = Self.canonicalSessionKey(for: title)
        return ambientExcludeTitles.contains(key)
            || ambientExcludeTitles.contains(Self.normalizeTitle(title).lowercased())
            || ambientExcludeTitles.contains(title.lowercased())
    }

    func isTitleAllowedForOCR(_ title: String) -> Bool {
        guard Self.isPlausibleChatTitle(title) else { return false }
        if isTitleExcluded(title) { return false }
        if ocrCaptureAllLocalOnly { return true }
        let key = Self.canonicalSessionKey(for: title)
        return ambientWatchTitles.contains(key)
            || ambientWatchTitles.contains(where: { Self.canonicalSessionKey(for: $0) == key })
            || allowSessions.contains(where: { Self.canonicalSessionKey(for: $0) == key })
    }

    func isTitleAllowedForNotif(_ title: String) -> Bool {
        guard Self.isPlausibleChatTitle(title) else { return false }
        if isTitleExcluded(title) { return false }
        if notifCaptureAllLocalOnly { return true }
        let key = Self.canonicalSessionKey(for: title)
        return ambientWatchTitles.contains(key)
            || ambientWatchTitles.contains(where: { Self.canonicalSessionKey(for: $0) == key })
            || allowSessions.contains(where: { Self.canonicalSessionKey(for: $0) == key })
    }

    static func load(from dataDir: URL) -> ChatAmbientPolicy {
        let url = dataDir.appendingPathComponent("inbox/chat/chat_allowlist.json")
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return ChatAmbientPolicy() }
        var p = ChatAmbientPolicy()
        p.ambientOcrEnabled = (obj["ambient_ocr_enabled"] as? Bool) ?? true
        p.ocrCaptureAllLocalOnly = (obj["ocr_capture_all_local_only"] as? Bool) ?? true
        p.ambientNotifEnabled = (obj["ambient_notif_enabled"] as? Bool) ?? true
        p.notifCaptureAllLocalOnly = (obj["notif_capture_all_local_only"] as? Bool) ?? true
        p.captureMomentsEnabled = (obj["capture_moments_enabled"] as? Bool) ?? true
        p.captureArticlesEnabled = (obj["capture_articles_enabled"] as? Bool) ?? true
        p.articlesDefaultShareable = (obj["articles_default_shareable"] as? Bool) ?? true
        p.captureFavoritesEnabled = (obj["capture_favorites_enabled"] as? Bool) ?? true
        p.captureChannelsEnabled = (obj["capture_channels_enabled"] as? Bool) ?? false
        p.captureMiniProgramEnabled = (obj["capture_miniprogram_enabled"] as? Bool) ?? false
        p.defaultAllowedTier = (obj["default_allowed_tier"] as? String) ?? "shareable"
        if let arr = obj["allow_sessions"] as? [String] {
            p.allowSessions = Set(arr.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        }
        if let arr = obj["ambient_watch_titles"] as? [String] {
            p.rawWatchTitles = arr
            p.ambientWatchTitles = Set(arr.map { canonicalSessionKey(for: $0) }.filter { !$0.isEmpty })
        }
        if let arr = obj["ambient_exclude_titles"] as? [String] {
            p.rawExcludeTitles = arr
            p.ambientExcludeTitles = Set(arr.map { canonicalSessionKey(for: $0) }.filter { !$0.isEmpty })
        }
        if let arr = obj["self_names"] as? [String] { p.selfNames = arr }
        if let arr = obj["watch_dirs"] as? [String] { p.watchDirs = arr }
        if let dict = obj["project_map"] as? [String: String] { p.projectMap = dict }
        if let dict = obj["session_tiers"] as? [String: String] { p.sessionTiers = dict }
        if let dict = obj["session_aliases"] as? [String: String] { p.sessionAliases = dict }
        if let dict = obj["session_display_names"] as? [String: String] { p.sessionDisplayNames = dict }
        return p
    }
}

/// Lightweight HTTP client pushing connector RawEvents to Raw Memory's open local bus (`/api/v2/events/batch`).
final class EngineManager: @unchecked Sendable {
    let dataDir: URL
    let baseURL: URL
    private let session: URLSession
    private let knownLock = NSLock()
    private var knownSessionsCache: [(sid: String, name: String)] = []
    private let dedupLock = NSLock()
    private var recentMessages: [(sid: String, norm: String, kind: String, ts: TimeInterval)] = []

    init(dataDir: URL, baseURL: URL) {
        self.dataDir = dataDir
        self.baseURL = baseURL
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10.0
        cfg.timeoutIntervalForResource = 15.0
        self.session = URLSession(configuration: cfg)
    }

    static func normalizeMessageForDedup(_ raw: String) -> String {
        var s = raw.precomposedStringWithCompatibilityMapping
        s = s.replacingOccurrences(
            of: #"^\[(?:\d+条|有人@我|草稿)\]\s*"#,
            with: "",
            options: .regularExpression
        )
        s = s.replacingOccurrences(of: #"[\u200B-\u200D\uFEFF]"#, with: "", options: .regularExpression)
        s = s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Cross-channel sliding-window deduplication (Notif ↔ Vision OCR & un-dismissed banner redraws).
    func shouldSkipAsDuplicate(
        sid: String,
        text: String,
        incomingKind: String,
        windowSeconds: TimeInterval = 3600.0
    ) -> Bool {
        let norm = Self.normalizeMessageForDedup(text)
        guard !sid.isEmpty && !norm.isEmpty else { return false }
        let now = Date().timeIntervalSince1970
        let cleanNorm = norm.trimmingCharacters(in: CharacterSet(charactersIn: ".…"))

        return dedupLock.withLock {
            recentMessages.removeAll { (now - $0.ts) > windowSeconds }
            for item in recentMessages where item.sid == sid {
                if item.norm == norm {
                    return true
                }
                // If an earlier notification was truncated with '...' and a full OCR bubble arrives, allow the richer OCR bubble.
                // Conversely, if full OCR already captured it, skip a truncated notification prefix.
                let itemClean = item.norm.trimmingCharacters(in: CharacterSet(charactersIn: ".…"))
                if min(cleanNorm.count, itemClean.count) >= 12 {
                    if incomingKind == "notification_message" && itemClean.hasPrefix(cleanNorm) {
                        return true
                    }
                    if incomingKind == "visible_message" && item.kind == "notification_message"
                        && itemClean == cleanNorm
                    {
                        return true
                    }
                }
            }
            return false
        }
    }

    func recordCapturedMessage(sid: String, text: String, kind: String) {
        let norm = Self.normalizeMessageForDedup(text)
        guard !sid.isEmpty && !norm.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        dedupLock.withLock {
            recentMessages.append((sid: sid, norm: norm, kind: kind, ts: now))
            if recentMessages.count > 2500 {
                recentMessages.removeFirst(recentMessages.count - 2000)
            }
        }
    }

    func replaceKnownSessions(_ items: [(sid: String, name: String)]) {
        knownLock.withLock { knownSessionsCache = items }
    }

    func snapshotKnownSessions() -> [(sid: String, name: String)] {
        knownLock.withLock { knownSessionsCache }
    }

    func rememberKnownSession(sid: String, name: String) {
        guard !sid.isEmpty && !name.isEmpty else { return }
        knownLock.withLock {
            if !knownSessionsCache.contains(where: { $0.sid == sid }) {
                knownSessionsCache.append((sid: sid, name: name))
            }
        }
    }

    func refreshKnownSessions() async {
        // Prefer fast 5ms endpoint on Core v0.4.1+; fall back to /api/channels/status on older servers
        let candidates = [
            baseURL.appendingPathComponent("api/channels/chat/sessions/known"),
            baseURL.appendingPathComponent("api/channels/status"),
        ]
        for url in candidates {
            do {
                let (data, resp) = try await session.data(from: url)
                guard (resp as? HTTPURLResponse)?.statusCode == 200,
                      let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let imSessions = (obj["sessions"] as? [[String: Any]]) ?? (obj["im_sessions"] as? [[String: Any]])
                else { continue }
                let sorted = imSessions.sorted {
                    ($0["message_count"] as? Int ?? 0) > ($1["message_count"] as? Int ?? 0)
                }
                let mapped: [(sid: String, name: String)] = sorted.compactMap { s in
                    guard let sid = s["session_id"] as? String, !sid.isEmpty,
                          let name = s["session_name"] as? String, !name.isEmpty
                    else { return nil }
                    return (sid: sid, name: name)
                }
                replaceKnownSessions(mapped)
                return
            } catch {
                continue
            }
        }
    }

    @discardableResult
    func ingestBatch(_ events: [[String: Any]]) async -> Int {
        guard !events.isEmpty else { return 0 }
        let url = baseURL.appendingPathComponent("api/v2/events/batch")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard let body = try? JSONSerialization.data(withJSONObject: ["events": events]) else { return 0 }
        req.httpBody = body
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return 0 }
            return obj["created"] as? Int ?? 0
        } catch {
            return 0
        }
    }

    static func sha256Prefix(_ text: String, length: Int = 20) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(length))
    }

    static func defaultDeviceID() -> String {
        Host.current().localizedName ?? ProcessInfo.processInfo.hostName.split(separator: ".").first.map(String.init) ?? "mac-local"
    }
}
