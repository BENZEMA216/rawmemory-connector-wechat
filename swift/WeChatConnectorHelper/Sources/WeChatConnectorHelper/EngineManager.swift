import CryptoKit
import Darwin
import Foundation

struct ChatAmbientPolicy: Equatable {
    var allowSessions: Set<String> = []
    var ambientOcrEnabled: Bool = true
    var ocrCaptureAllLocalOnly: Bool = false
    var ambientNotifEnabled: Bool = true
    var notifCaptureAllLocalOnly: Bool = false
    var sidebarPreviewsEnabled: Bool = false
    var notificationCatchupEnabled: Bool = false
    var groupRecallEnabled: Bool = false

    // New Workbench versions expose explicitly watched titles. Broad capture
    // remains a separate legacy setting, never implied by enabling review.
    private var reviewWatchTitles: Set<String> {
        Set(rawWatchTitles.filter(Self.reviewWatchTitle))
    }

    private static func reviewWatchTitle(_ raw: String) -> Bool {
        let parsed = chatTitle(raw)
        guard !parsed.display.isEmpty, !parsed.hasCount, raw.unicodeScalars.count <= 256,
              raw.range(of: #"\s{2}|^[\s·…]|[\s·…]$|\.{3}$"#, options: .regularExpression) == nil
        else { return false }
        guard parsed.display.range(of: #"[\p{L}\p{N}\p{P}\p{S}]"#, options: .regularExpression) != nil
        else { return false }
        if raw.unicodeScalars.contains("\u{200D}") {
            // Only allow a join control between emoji components.
            let symbols = Array(raw.unicodeScalars.filter { $0.value != 0xFE0E && $0.value != 0xFE0F })
            func canJoin(_ scalar: Unicode.Scalar) -> Bool {
                let category = scalar.properties.generalCategory
                return category == .otherSymbol || category == .modifierSymbol
            }
            for i in symbols.indices where symbols[i].value == 0x200D {
                guard i > 0, i + 1 < symbols.count,
                      canJoin(symbols[i - 1]), canJoin(symbols[i + 1]) else { return false }
            }
        }
        for scalar in raw.unicodeScalars where scalar.value != 0x200D {
            if iconArtifactGlyphs.contains(scalar), scalar != "×", scalar != "…" { return false }
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned:
                return false
            case .spaceSeparator where scalar.value != 32 && scalar.value != 0x3000: return false
            default: break
            }
        }
        return true
    }

    private static func literalHeader(_ observed: String) -> String {
        observed.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "🔔🔕📌")))
            .replacingOccurrences(of: #"\s*[（(]\s*[0-9０-９]+\s*[）)]$"#, with: "", options: .regularExpression)
    }

    // Keep the observed spelling all the way through scope checks. The
    // alternate header can veto a match but cannot authorize a spelling.
    func headersAgree(_ first: String, _ second: String) -> Bool {
        let key = Self.canonicalSessionKey(for: first)
        guard key == Self.canonicalSessionKey(for: second) else { return false }
        guard groupRecallEnabled, !ocrCaptureAllLocalOnly, ambientWatchTitles.contains(key) else { return true }
        return Self.literalHeader(first) == Self.literalHeader(second)
    }

    // Applies before a notification or screen row is emitted, including DMs
    // whose original spelling must remain available as a negative witness.
    func reviewedRoom(_ name: String, id: String, observed: String,
                      tier: String) -> (name: String, tier: String)? {
        guard groupRecallEnabled, !ocrCaptureAllLocalOnly else { return (name, tier) }
        let literal = Self.literalHeader(observed)
        let watched = reviewWatchTitles
        let key = Self.canonicalSessionKey(for: literal)
        guard watched.contains(literal) else {
            return watched.contains(name) || ambientWatchTitles.contains(key) ? nil : (name, tier)
        }
        // Never take a cached display label as proof that normalization was
        // lossless. An explicit link to a different identity is a conflict.
        let display = Self.displayTitle(literal)
        guard id == Self.canonicalSessionID(for: literal),
              sessionDisplayNames[id].map({ $0 == literal }) ?? true,
              Self.canonicalSessionKey(for: name) == key,
              name == literal || name == display || name == WeChatText.sanitize(literal, as: .title)
        else { return nil }
        let exactGrant = allowSessions.contains(id) || allowSessions.contains(literal)
        let local = literal != display || name != literal || !exactGrant
        return (literal, local && tier == "shareable" ? "local_only" : tier)
    }

    var allowGroupRecall: Bool {
        groupRecallEnabled && ambientOcrEnabled && defaultAllowedTier != "redacted" &&
            (ocrCaptureAllLocalOnly || !reviewWatchTitles.isEmpty)
    }

    func allowsGroupRecall(id: String, title: String, observed: String? = nil) -> Bool {
        guard allowGroupRecall, !isTitleExcluded(id), !isTitleExcluded(title) else { return false }
        if ocrCaptureAllLocalOnly { return true }
        if let observed, Self.literalHeader(observed) != title { return false }
        return reviewWatchTitles.contains(title) && id == Self.canonicalSessionID(for: title)
    }

    var allowSidebar: Bool {
        sidebarPreviewsEnabled && ambientOcrEnabled && ocrCaptureAllLocalOnly && defaultAllowedTier != "redacted"
    }
    var allowCatchup: Bool {
        notificationCatchupEnabled && ambientNotifEnabled && notifCaptureAllLocalOnly && defaultAllowedTier != "redacted"
    }
    var captureMomentsEnabled: Bool = true
    var captureArticlesEnabled: Bool = true
    var articlesDefaultShareable: Bool = false
    var captureFavoritesEnabled: Bool = true
    var captureChannelsEnabled: Bool = false
    var captureMiniProgramEnabled: Bool = false
    var ambientWatchTitles: Set<String> = []
    var ambientExcludeTitles: Set<String> = []
    var workbenchExclusions: Set<String> = []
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
    private static let iconArtifactGlyphs = Set("□▢◯⊕⊗✕×≡⋮⋯▸▾◂▴⊞⊡🔔🔕📌…".unicodeScalars)
    private static let edgeControls = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "·"))
    private static let singleBoxGlyphs: Set<Character> = ["回", "口", "囗", "十", "一", "二", "三", "丨", "日", "目", "田"]

    // Window captions, Vision and notification titles must agree about muted groups.
    // Strip the count and return its presence from the same cleaned string.
    static func chatTitle(_ raw: String) -> (display: String, hasCount: Bool) {
        var s = raw.precomposedStringWithCompatibilityMapping
        s = s.unicodeScalars.filter { !iconArtifactGlyphs.contains($0) }.map(String.init).joined()
        if s.contains("·") {
            s = s.replacingOccurrences(of: #"·(?:\s*·)+"#, with: " ", options: .regularExpression)
        }
        s = WeChatText.singleLine(s).trimmingCharacters(in: edgeControls)
        if let range = s.range(of: #"\s*[（(]\s*\d+\s*[）)]$"#, options: .regularExpression) {
            s.removeSubrange(range)
            return (s.trimmingCharacters(in: edgeControls), true)
        }
        return (s, false)
    }

    static func displayTitle(_ raw: String) -> String { chatTitle(raw).display }

    static func normalizeTitle(_ raw: String) -> String {
        // Keep historical matching keys stable without removing spaces from the displayed title.
        var s = displayTitle(raw)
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

    /// A short room name and its member count sometimes arrive in one Vision box.
    /// Score the original name before normalization, exactly as for separate boxes.
    static func acceptsHeaderText(_ raw: String) -> Bool {
        if OCRQuality.accepts(raw, title: true) { return true }
        // U+00D7 is in the Latin-1 range rejected by general OCR alongside Han.
        // Score only an embedded sign as punctuation. Resolution still requires
        // a literal opt-in and never grants sharing via the plain room's key.
        if raw.contains("×"), raw.range(of: #"\p{Han}×\p{Han}"#, options: .regularExpression) != nil,
           raw.filter({ $0 == "×" }).count == 1,
           OCRQuality.accepts(raw.replacingOccurrences(of: "×", with: "·"), title: true) { return true }
        guard !raw.contains(where: \.isNewline),
              let badge = raw.range(of: #"(?:\([ \t]*[0-9]{1,5}[ \t]*\)|（[ \t]*[0-9]{1,5}[ \t]*）)$"#,
                                    options: .regularExpression) else { return false }
        let name = raw[..<badge.lowerBound].trimmingCharacters(in: .whitespaces)
        return !name.isEmpty && OCRQuality.accepts(name, title: true)
    }

    static func isPlausibleChatTitle(_ raw: String, fromOCR: Bool = true) -> Bool {
        // Compatibility normalization can silently turn a hallucinated glyph into a common name.
        if fromOCR && !acceptsHeaderText(raw) { return false }
        let norm = normalizeTitle(raw)
        if norm.isEmpty || (fromOCR && norm != raw && !OCRQuality.accepts(norm, title: true)) { return false }
        let lower = norm.lowercased()
        if nonChatTitles.contains(lower) || norm.hasSuffix("的聊天记录") { return false }
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") { return false }
        if norm.range(of: #"^(?:昨天|今天|前天|星期[一二三四五六日天]|周[一二三四五六日天]|\d{1,2}月\d{1,2}日|\d{4}[/-]\d{1,2}[/-]\d{1,2})?\s*(?:上午|下午|晚上|凌晨|中午)?\s*\d{1,2}:\d{2}$"#, options: .regularExpression) != nil {
            return false
        }
        let alphaNumOrCJK = norm.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || ($0.value >= 0x4E00 && $0.value <= 0x9FFF)
        }
        if alphaNumOrCJK.isEmpty {
            return !fromOCR && norm.count == 1 && norm.unicodeScalars.contains {
                $0.value >= 0x1F000 && $0.properties.isEmoji
            }
        }
        if norm.count == 1 {
            guard let ch = norm.first else { return false }
            // A native banner can name a one-letter contact. OCR has no such guarantee.
            if !fromOCR, ch.isASCII, ch.isLetter { return true }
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

    /// A similar name can guide manual review, but may not inherit a different chat's data or grant.
    func resolveSession(for rawTitle: String, knownSessions: [(sid: String, name: String)],
                        fromOCR: Bool = true) -> (sid: String, name: String, policyName: String)? {
        guard Self.isPlausibleChatTitle(rawTitle, fromOCR: fromOCR) else { return nil }
        if fromOCR, rawTitle.contains("×"), rawTitle.range(of: #"\p{Han}"#, options: .regularExpression) != nil {
            guard allowGroupRecall, !ocrCaptureAllLocalOnly,
                  reviewWatchTitles.contains(Self.literalHeader(rawTitle)) else { return nil }
        }
        let norm = Self.normalizeTitle(rawTitle)
        guard !isTitleExcluded(norm) else { return nil }
        let key = Self.canonicalSessionKey(for: norm)
        let defaultSID = Self.canonicalSessionID(for: norm)
        let matching = knownSessions.filter { Self.canonicalSessionKey(for: $0.name) == key }
        let identities = Set(matching.map { sessionAliases[$0.sid] ?? $0.sid })
        guard identities.count <= 1 else { return nil }
        let target = sessionAliases[defaultSID] ?? sessionAliases[key] ?? sessionAliases[norm]
        // Only an explicit user link may connect an ambient header with an imported identity.
        let sid = target.map { sessionAliases[$0] ?? $0 } ?? defaultSID
        guard !isTitleExcluded(sid), !isTitleExcluded(defaultSID),
              target.map({ !isTitleExcluded($0) }) ?? true else { return nil }
        guard identities.isEmpty || identities.contains(sid) else { return nil }
        // Keep the original policy key for per-name privacy overrides even if an old cached label is dirty.
        let name = sessionDisplayNames[sid] ?? knownSessions.first(where: { $0.sid == sid })?.name ?? norm
        let display = name == norm ? Self.displayTitle(rawTitle) : WeChatText.sanitize(name, as: .title)
        guard !sid.isEmpty, !display.isEmpty, !isTitleExcluded(name), !isTitleExcluded(display) else { return nil }
        return (sid, display, name)
    }

    func resolvePrivacy(sessionID: String, sessionName: String,
                        observedTitle: String? = nil) -> (tier: String, project: String?) {
        let key = Self.canonicalSessionKey(for: sessionName)
        let allowed = allowSessions.contains(sessionID)
            || allowSessions.contains(sessionName)
            || allowSessions.contains(where: { Self.canonicalSessionKey(for: $0) == key })
        let project = projectMap[sessionID] ?? projectMap[sessionName]
        guard allowed, !isTitleExcluded(sessionName), !isTitleExcluded(observedTitle ?? sessionName) else {
            return ("local_only", project)
        }
        // A link, display-name edit or OCR spacing change cannot cancel a
        // tighter restriction. Alternate keys can narrow but never grant.
        var tier = sessionTiers[sessionID] ?? sessionTiers[sessionName] ?? defaultAllowedTier
        guard ["shareable", "redacted"].contains(tier) else { return ("local_only", project) }
        if !sessionTiers.isEmpty {
            let observed = observedTitle ?? sessionName
            let originalID = Self.canonicalSessionID(for: observed)
            let titles = restrictionKeys(for: sessionName).union(restrictionKeys(for: observed))
            for (name, limit) in sessionTiers where
                name == sessionID || name == originalID ||
                    Self.matchesRestriction(Self.canonicalSessionKey(for: name), against: titles) {
                switch limit {
                case "shareable": break
                case "redacted": tier = "redacted"
                default: return ("local_only", project)
                }
            }
        }
        return (tier, project)
    }

    func isTitleExcluded(_ title: String) -> Bool {
        guard !workbenchExclusions.isEmpty || !ambientExcludeTitles.isEmpty else { return false }
        let keys = restrictionKeys(for: title)
        return workbenchExclusions.contains { Self.matchesRestriction($0, against: keys) }
            || ambientExcludeTitles.contains { Self.matchesRestriction($0, against: keys) }
            || ambientExcludeTitles.contains(Self.normalizeTitle(title).lowercased())
            || ambientExcludeTitles.contains(title.lowercased())
    }

    func isTitleAllowedForOCR(_ title: String, sid: String? = nil) -> Bool {
        guard Self.isPlausibleChatTitle(title) else { return false }
        if isTitleExcluded(title) { return false }
        guard ambientOcrEnabled else { return false }
        if ocrCaptureAllLocalOnly || sid.map(allowSessions.contains) == true { return true }
        let key = Self.canonicalSessionKey(for: title)
        return ambientWatchTitles.contains(key)
            || ambientWatchTitles.contains(where: { Self.canonicalSessionKey(for: $0) == key })
            || allowSessions.contains(where: { Self.canonicalSessionKey(for: $0) == key })
    }

    func isTitleAllowedForNotif(_ title: String, sid: String? = nil) -> Bool {
        guard Self.isPlausibleChatTitle(title, fromOCR: false) else { return false }
        if isTitleExcluded(title) { return false }
        guard ambientNotifEnabled else { return false }
        if notifCaptureAllLocalOnly || sid.map(allowSessions.contains) == true { return true }
        let key = Self.canonicalSessionKey(for: title)
        return ambientWatchTitles.contains(key)
            || ambientWatchTitles.contains(where: { Self.canonicalSessionKey(for: $0) == key })
            || allowSessions.contains(where: { Self.canonicalSessionKey(for: $0) == key })
    }

    static let canonicalConfigRelativePath = "plugin_configs/rawmemory-connector-wechat.json"
    static let legacyConfigRelativePath = "inbox/chat/chat_allowlist.json"
    private static let canonicalConfigComponents = ["plugin_configs", "rawmemory-connector-wechat.json"]
    private static let legacyConfigComponents = ["inbox", "chat", "chat_allowlist.json"]
    private static let maxConfigBytes = 4 * 1024 * 1024

    static func canonicalConfigURL(in dataDir: URL) -> URL {
        dataDir.appendingPathComponent(canonicalConfigRelativePath)
    }

    static func legacyConfigURL(in dataDir: URL) -> URL {
        dataDir.appendingPathComponent(legacyConfigRelativePath)
    }

    static func failClosed() -> ChatAmbientPolicy {
        var disabled = ChatAmbientPolicy()
        disabled.ambientOcrEnabled = false
        disabled.ocrCaptureAllLocalOnly = false
        disabled.ambientNotifEnabled = false
        disabled.notifCaptureAllLocalOnly = false
        disabled.captureMomentsEnabled = false
        disabled.captureArticlesEnabled = false
        disabled.articlesDefaultShareable = false
        disabled.captureFavoritesEnabled = false
        disabled.captureChannelsEnabled = false
        disabled.captureMiniProgramEnabled = false
        disabled.defaultAllowedTier = "local_only"
        return disabled
    }

    private enum ConfigPathStatus {
        case missing
        case regularFile(URL)
        case unsafe
    }

    private enum MigrationOutcome {
        case migrated
        case alreadyExists
        case unsafe
        case skipped
    }

    private static func inspectRelativeFile(in dataDir: URL, components: [String]) -> ConfigPathStatus {
        var cur = dataDir
        for (index, part) in components.enumerated() {
            cur = cur.appendingPathComponent(part)
            var st = stat()
            if lstat(cur.path, &st) != 0 {
                return errno == ENOENT ? .missing : .unsafe
            }
            let fileType = st.st_mode & S_IFMT
            if fileType == S_IFLNK {
                return .unsafe
            }
            if index < components.count - 1 {
                if fileType != S_IFDIR {
                    return .unsafe
                }
            } else {
                if fileType != S_IFREG || st.st_size < 0 || st.st_size > maxConfigBytes {
                    return .unsafe
                }
                return .regularFile(cur)
            }
        }
        return .unsafe
    }

    static func readRegularFileSafely(at url: URL) -> Data? {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= 0,
              st.st_size <= maxConfigBytes
        else { return nil }
        var data = Data()
        data.reserveCapacity(min(Int(st.st_size), maxConfigBytes))
        var buf = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0 {
                if data.count + n > maxConfigBytes { return nil }
                data.append(buf, count: n)
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                return nil
            }
        }
        return data
    }

    private static func parseValidatedPolicy(from data: Data) -> ChatAmbientPolicy? {
        guard let decoded = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let boolKeys = [
            "ambient_ocr_enabled", "ambient_notif_enabled", "ocr_capture_all_local_only",
            "ocr_capture_all", "notif_capture_all", "sidebar_previews_enabled", "notification_catchup_enabled",
            "notif_capture_all_local_only", "enable_clipboard_bridge", "capture_moments_enabled",
            "capture_articles_enabled", "capture_favorites_enabled", "capture_channels_enabled",
            "capture_miniprogram_enabled", "articles_default_shareable", "group_recall_enabled",
        ]
        for key in boolKeys where decoded[key] != nil {
            guard let flag = decoded[key] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else {
                return nil
            }
        }
        let listKeys = ["allow_sessions", "ambient_watch_titles", "ambient_exclude_titles", "self_names",
                        "watch_dirs", "exclude_sessions", "local_archive_dirs"]
        for key in listKeys where decoded[key] != nil {
            guard decoded[key] is [String] else { return nil }
        }
        let dictKeys = ["session_tiers", "session_aliases", "session_display_names", "project_map"]
        for key in dictKeys where decoded[key] != nil {
            guard decoded[key] is [String: String] else { return nil }
        }
        let tiers = ["shareable", "local_only", "redacted"]
        if let value = decoded["default_allowed_tier"], !tiers.contains(value as? String ?? "") {
            return nil
        }
        if let custom = decoded["session_tiers"] as? [String: String], !custom.values.allSatisfy(tiers.contains) {
            return nil
        }
        var p = ChatAmbientPolicy()
        p.ambientOcrEnabled = (decoded["ambient_ocr_enabled"] as? Bool) ?? true
        p.ocrCaptureAllLocalOnly = (decoded["ocr_capture_all_local_only"] ?? decoded["ocr_capture_all"]) as? Bool ?? false
        p.ambientNotifEnabled = (decoded["ambient_notif_enabled"] as? Bool) ?? true
        p.notifCaptureAllLocalOnly = (decoded["notif_capture_all_local_only"] ?? decoded["notif_capture_all"]) as? Bool ?? false
        p.groupRecallEnabled = decoded["group_recall_enabled"] as? Bool ?? false
        p.sidebarPreviewsEnabled = decoded["sidebar_previews_enabled"] as? Bool ?? false
        p.notificationCatchupEnabled = decoded["notification_catchup_enabled"] as? Bool ?? false
        p.captureMomentsEnabled = (decoded["capture_moments_enabled"] as? Bool) ?? true
        p.captureArticlesEnabled = (decoded["capture_articles_enabled"] as? Bool) ?? true
        p.articlesDefaultShareable = (decoded["articles_default_shareable"] as? Bool) ?? false
        p.captureFavoritesEnabled = (decoded["capture_favorites_enabled"] as? Bool) ?? true
        p.captureChannelsEnabled = (decoded["capture_channels_enabled"] as? Bool) ?? false
        p.captureMiniProgramEnabled = (decoded["capture_miniprogram_enabled"] as? Bool) ?? false
        p.defaultAllowedTier = (decoded["default_allowed_tier"] as? String) ?? "shareable"
        if let arr = decoded["allow_sessions"] as? [String] {
            p.allowSessions = Set(arr.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        }
        if let arr = decoded["ambient_watch_titles"] as? [String] {
            p.rawWatchTitles = arr
            p.ambientWatchTitles = Set(arr.map { canonicalSessionKey(for: $0) }.filter { !$0.isEmpty })
        }
        if let arr = decoded["ambient_exclude_titles"] as? [String] {
            p.rawExcludeTitles = arr
            p.ambientExcludeTitles = Set(arr.map { canonicalSessionKey(for: $0) }.filter { !$0.isEmpty })
        }
        if let arr = decoded["self_names"] as? [String] { p.selfNames = arr }
        if let arr = decoded["exclude_sessions"] as? [String] {
            p.workbenchExclusions = Set(arr.map { canonicalSessionKey(for: $0) }.filter { !$0.isEmpty })
        }
        if let arr = decoded["watch_dirs"] as? [String] { p.watchDirs = arr }
        if let dict = decoded["project_map"] as? [String: String] { p.projectMap = dict }
        if let dict = decoded["session_tiers"] as? [String: String] { p.sessionTiers = dict }
        if let dict = decoded["session_aliases"] as? [String: String] { p.sessionAliases = dict }
        if let dict = decoded["session_display_names"] as? [String: String] { p.sessionDisplayNames = dict }
        return p
    }

    private static func atomicMigrateIfAbsent(data: Data, in dataDir: URL) -> MigrationOutcome {
        let configDir = dataDir.appendingPathComponent("plugin_configs")
        var st = stat()
        if lstat(configDir.path, &st) != 0 {
            if errno != ENOENT { return .unsafe }
            if Darwin.mkdir(configDir.path, mode_t(0o700)) != 0 && errno != EEXIST {
                return .skipped
            }
            if lstat(configDir.path, &st) != 0 { return .unsafe }
        }
        let dirType = st.st_mode & S_IFMT
        if dirType == S_IFLNK || dirType != S_IFDIR {
            return .unsafe
        }
        let canonical = canonicalConfigURL(in: dataDir)
        let tmpURL = configDir.appendingPathComponent(".\(canonical.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = Darwin.open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { return .skipped }
        defer { _ = Darwin.unlink(tmpURL.path) }
        var writeOk = true
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var written = 0
            while written < rawBuf.count {
                let n = Darwin.write(fd, base.advanced(by: written), rawBuf.count - written)
                if n > 0 {
                    written += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    writeOk = false
                    break
                }
            }
        }
        _ = Darwin.fchmod(fd, mode_t(0o600))
        let synced = writeOk && (Darwin.fsync(fd) == 0)
        let closed = Darwin.close(fd) == 0
        guard synced && closed else { return .skipped }
        if Darwin.link(tmpURL.path, canonical.path) == 0 {
            return .migrated
        }
        if errno == EEXIST {
            return .alreadyExists
        }
        return .skipped
    }

    static func load(from dataDir: URL, migrateLegacy: Bool = true) -> ChatAmbientPolicy {
        switch inspectRelativeFile(in: dataDir, components: canonicalConfigComponents) {
        case .unsafe:
            return failClosed()
        case .regularFile(let canonicalURL):
            guard let data = readRegularFileSafely(at: canonicalURL),
                  var policy = parseValidatedPolicy(from: data)
            else { return failClosed() }
            // Workbench keeps updating the shared exclusion list after the plugin config migrates.
            switch inspectRelativeFile(in: dataDir, components: legacyConfigComponents) {
            case .missing: break
            case .unsafe: return failClosed()
            case .regularFile(let current):
                guard let bytes = readRegularFileSafely(at: current),
                      let live = parseValidatedPolicy(from: bytes) else { return failClosed() }
                policy.workbenchExclusions = live.workbenchExclusions
                if live.defaultAllowedTier == "redacted" {
                    policy.groupRecallEnabled = false
                    policy.sidebarPreviewsEnabled = false
                    policy.notificationCatchupEnabled = false
                }
            }
            return policy
        case .missing:
            break
        }

        switch inspectRelativeFile(in: dataDir, components: legacyConfigComponents) {
        case .missing:
            return ChatAmbientPolicy()
        case .unsafe:
            return failClosed()
        case .regularFile(let legacyURL):
            guard let data = readRegularFileSafely(at: legacyURL),
                  var policy = parseValidatedPolicy(from: data)
            else { return failClosed() }
            // Local supplements require explicit canonical plugin configuration, never legacy-only opt-in.
            policy.groupRecallEnabled = false
            policy.sidebarPreviewsEnabled = false
            policy.notificationCatchupEnabled = false
            if migrateLegacy {
                // Preserve old settings verbatim unless the shared file tries
                // to opt in to a plugin-only source. Subsequent reads must use
                // the exact same scope as this first load.
                let localFields = ["group_recall_enabled", "sidebar_previews_enabled", "notification_catchup_enabled", "local_archive_dirs"]
                guard var legacy = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                else { return failClosed() }
                var migration = data
                if localFields.contains(where: { legacy[$0] != nil }) {
                    localFields.forEach { legacy.removeValue(forKey: $0) }
                    guard let cleaned = try? JSONSerialization.data(withJSONObject: legacy)
                    else { return failClosed() }
                    migration = cleaned
                }
                switch atomicMigrateIfAbsent(data: migration, in: dataDir) {
                case .migrated, .skipped:
                    return policy
                case .alreadyExists:
                    return load(from: dataDir, migrateLegacy: false)
                case .unsafe:
                    return failClosed()
                }
            }
            return policy
        }
    }
}

/// Lightweight HTTP client pushing connector RawEvents to Raw Memory's open local bus (`/api/v2/events/batch`).
final class EngineManager: @unchecked Sendable {
    let dataDir: URL
    let baseURL: URL
    let health: DaemonHealthTracker?
    private let session: URLSession
    private let knownLock = NSLock()
    private var knownSessionsCache: [(sid: String, name: String)] = []
    private let delivery = DeliveryGate()
    private var revisions: SenderRevisions
    private let dedupLock = NSLock()
    private var recentMessages: [(sid: String, norm: String, kind: String, ts: TimeInterval)] = []

    init(dataDir: URL, baseURL: URL, health: DaemonHealthTracker? = nil, stateDir: URL? = nil) {
        self.dataDir = dataDir
        self.revisions = SenderRevisions(stateDir: stateDir ?? dataDir.appendingPathComponent("plugin_state/rawmemory-connector-wechat"))
        self.baseURL = baseURL
        self.health = health
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10.0
        cfg.timeoutIntervalForResource = 15.0
        cfg.connectionProxyDictionary = [:]
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        cfg.urlCredentialStorage = nil
        self.session = URLSession(configuration: cfg, delegate: LocalHub.NoRedirects(), delegateQueue: nil)
    }

    static func normalizeMessageForDedup(_ raw: String) -> String {
        var s = raw.precomposedStringWithCompatibilityMapping
        s = s.replacingOccurrences(
            of: #"^\[(?:\d+条|有人@我|草稿)\]\s*"#,
            with: "",
            options: .regularExpression
        )
        s = s.replacingOccurrences(of: #"[\u200B\uFEFF]"#, with: "", options: .regularExpression)
        s = s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        s = s.replacingOccurrences(of: #"([\p{Han}])\s+([A-Za-z0-9])"#, with: "$1$2", options: .regularExpression)
        s = s.replacingOccurrences(of: #"([A-Za-z0-9])\s+([\p{Han}])"#, with: "$1$2", options: .regularExpression)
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
        guard LocalHub.endpoint(baseURL.absoluteString) != nil, !CaptureBoundary.paused(in: dataDir) else { return }
        // Prefer fast 5ms endpoint on Core v0.4.1+; fall back to /api/channels/status on older servers
        let candidates = [
            baseURL.appendingPathComponent("api/channels/chat/sessions/known")
                .appending(queryItems: [URLQueryItem(name: "source", value: "wechat")]),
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
                    guard (s["source"] == nil || s["source"] as? String == "wechat"),
                          let sid = s["session_id"] as? String, !sid.isEmpty,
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

    /// Serialize OCR and notification requests. An error must not poison either dedup cache.
    func ingestBatch(_ events: [[String: Any]], learning: GroupLearning? = nil, while permitted: () -> Bool) async -> Int? {
        await delivery.acquire()
        let result = await deliver(events, learning: learning, while: permitted)
        await delivery.release()
        return result
    }

    private func deliver(_ candidates: [[String: Any]], learning: GroupLearning?, while permitted: () -> Bool) async -> Int? {
        guard LocalHub.endpoint(baseURL.absoluteString) != nil,
              !CaptureBoundary.paused(in: dataDir), permitted() else { return nil }
        let fresh = candidates.filter { event in
            // An edit addresses an exact prior receipt. A matching banner
            // or a different bubble with the same phrase cannot veto it.
            if (event["context"] as? [String: Any])?["sender_evidence"] as? String == "later_label" { return true }
            guard let message = MessageSignature(event) else { return true }
            let duplicate = shouldSkipAsDuplicate(sid: message.key, text: message.text, incomingKind: message.kind)
            if duplicate { health?.recordDuplicate(message.kind == "visible_message" ? .ocr : .notification) }
            return !duplicate
        }
        let controls = ChatControlStamp(in: dataDir)
        let plan = revisions.prepare(fresh, controls: controls)
        var created = 0
        if !plan.ordinary.isEmpty {
            guard let count = await post(plan.ordinary, while: permitted, plan: plan, controls: controls) else { return nil }
            created = count
            learning?.record(plan.ordinary, created: count, in: dataDir, health: health, while: permitted)
        }
        if !plan.changes.isEmpty {
            guard !Task.isCancelled, permitted(), controls == ChatControlStamp(in: dataDir) else { return nil }
            guard revisions.reserveChanges(plan) else {
                health?.recordDeliveryFailure(code: "sender_revision_unavailable")
                return nil
            }
            guard let count = await post(plan.changes, while: permitted, plan: plan, controls: controls,
                                         revisionsOnly: true) else { return nil }
            created += count
        }
        guard !plan.unavailable else {
            health?.recordDeliveryFailure(code: "sender_revision_unavailable")
            return nil
        }
        return created
    }

    private func post(_ events: [[String: Any]], while permitted: () -> Bool,
                      plan: SenderRevisions.Plan, controls: ChatControlStamp?,
                      revisionsOnly: Bool = false, retry: Bool = true) async -> Int? {
        func unsent() -> Int? {
            // A previous attempt might already have reached the Hub.
            if retry { revisions.releaseUnsent(plan, changes: revisionsOnly) }
            return nil
        }
        guard !Task.isCancelled, !CaptureBoundary.paused(in: dataDir), permitted(),
              controls == ChatControlStamp(in: dataDir) else { return unsent() }
        let url = baseURL.appendingPathComponent("api/v2/events/batch")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard let body = try? JSONSerialization.data(withJSONObject: ["events": events]) else { return unsent() }
        req.httpBody = body
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else {
                health?.recordDeliveryFailure(code: "invalid_response")
                return nil
            }
            guard (200...299).contains(http.statusCode) else {
                // Busy responses at either step can otherwise break the
                // sequence. Retry identical IDs once, rechecking controls.
                if retry && http.statusCode == 503 && plan.hasSenderWork {
                    return await post(events, while: permitted, plan: plan, controls: controls,
                                      revisionsOnly: revisionsOnly, retry: false)
                }
                health?.recordDeliveryFailure(code: "http_\(http.statusCode)")
                return nil
            }
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                health?.recordDeliveryFailure(code: "invalid_json")
                return nil
            }
            guard let count = Self.acknowledged(obj, expected: events.count) else {
                health?.recordDeliveryFailure(code: "short_ack")
                return nil
            }
            health?.recordDeliveryOk()
            revisions.acknowledged(events, newCount: count)
            if revisionsOnly { health?.recordSenderUpdates(obj["updated"] as? Int ?? 0) }
            for event in events {
                guard let message = MessageSignature(event) else { continue }
                recordCapturedMessage(sid: message.key, text: message.text, kind: message.kind)
            }
            return count
        } catch {
            health?.recordDeliveryFailure(code: "network_error")
            if let failure = error as? URLError,
               [.badURL, .unsupportedURL, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
                .notConnectedToInternet].contains(failure.code) { return unsent() }
            // A timed-out request or a lost response might have committed.
            return nil
        }
    }

    static func computeContentHash(title: String, text: String, extra: [String: String] = [:]) -> String {
        var parts = [
            "t=" + title.trimmingCharacters(in: .whitespacesAndNewlines),
            "b=" + text.trimmingCharacters(in: .whitespacesAndNewlines),
        ]
        for k in extra.keys.sorted() {
            parts.append("\(k)=\(extra[k] ?? "")")
        }
        return sha256Prefix(parts.joined(separator: "\u{1F}"), length: 16)
    }

    static func acknowledged(_ reply: [String: Any], expected: Int) -> Int? {
        // NSNumber bridges true, 1.0 and 1 to Int. Only a JSON integer is a count.
        func count(_ value: Any?) -> Int? {
            guard let raw = value as? NSNumber, CFGetTypeID(raw) != CFBooleanGetTypeID(),
                  !CFNumberIsFloatType(raw), let n = raw as? Int, n >= 0 else { return nil }
            return n
        }
        guard expected >= 0 else { return nil }
        if let raw = reply["ok"] {
            guard let flag = raw as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID(),
                  flag.boolValue else { return nil }
        }
        if let status = reply["status"] {
            guard let value = status as? String, ["ok", "success"].contains(value) else { return nil }
        }
        if let err = reply["error"], !(err is NSNull), (err as? String) != "" { return nil }
        if let errors = reply["errors"], !(errors is NSNull),
           (errors as? [Any])?.isEmpty != true { return nil }
        for field in ["failed", "rejected", "dropped", "spooled"] where reply[field] != nil {
            guard count(reply[field]) == 0 else { return nil }
        }
        for field in ["submitted", "accepted"] where reply[field] != nil {
            guard count(reply[field]) == expected else { return nil }
        }
        var total = 0
        for field in ["created", "updated", "existing", "deleted_skipped"] where reply[field] != nil {
            guard let n = count(reply[field]), n <= expected - total else { return nil }
            total += n
        }
        guard total == expected else { return nil }
        return count(reply["created"]) ?? 0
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
private actor DeliveryGate {
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    func acquire() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiting.append($0) }
    }
    func release() {
        if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
    }
}

private struct MessageSignature {
    let key: String
    let text: String
    let kind: String
    init?(_ event: [String: Any]) {
        guard let kind = event["kind"] as? String, ["visible_message", "notification_message"].contains(kind),
              let context = event["context"] as? [String: Any],
              let sid = context["session_id"] as? String,
              let content = event["content"] as? [String: Any],
              let text = content["text"] as? String else { return nil }
        let actor = event["actor"] as? String ?? "peer"
        let side = context["bubble_side"] as? String
        let role = side == "self" ? "self" : (context["is_group"] as? Bool == true ? "sender:" + actor : "peer")
        let occurrence = context["visible_occurrence"] as? Int ?? 0
        self.key = "\(sid)|\(role)|\(occurrence)"
        self.text = text
        self.kind = kind
    }
}
