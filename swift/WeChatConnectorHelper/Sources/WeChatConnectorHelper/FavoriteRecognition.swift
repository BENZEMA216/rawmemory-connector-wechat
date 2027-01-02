import Foundation

extension NativeWeChatOCRSensor {
    // MARK: - Two-Phase Favorites & Subscriptions Parser

    private static let favoriteDatePattern =
        #"(?:20\d{2}\s*[-/.年]\s*\d{1,2}\s*[-/.月]\s*\d{1,2}\s*日?|\d{1,2}\s*月\s*\d{1,2}\s*日|今天|昨天|前天|刚刚|\d+\s*(?:分钟前|小时前|天前)|(?i:today|yesterday|just\s+now|\d+\s*(?:mins?|minutes?|hours?|days?)\s+ago))(?:\s+\d{1,2}:\d{2})?"#

    private static func isFavoriteChromeLine(_ text: String) -> Bool {
        let t = WeChatText.singleLine(text)
        let lower = t.lowercased()
        return Self.chromeExact.contains(t)
            || Self.articleChromeExact.contains(t)
            || Self.favoritesChromeExact.contains(t)
            || Self.favoritesChromeExact.contains(lower)
            || Self.favoritesSidebarLabels.contains(lower)
    }

    private static func parseFavoriteMetaLine(_ text: String) -> (source: String, timeHint: String)? {
        let t = WeChatText.singleLine(text)
        guard t.count <= 64,
              let re = try? NSRegularExpression(pattern: favoriteDatePattern) else { return nil }
        let range = NSRange(t.startIndex..<t.endIndex, in: t)
        guard let match = re.firstMatch(in: t, range: range),
              let dateRange = Range(match.range, in: t) else {
            return nil
        }
        let timeHint = String(t[dateRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        let remainder = t.replacingCharacters(in: dateRange, with: "")
            .replacingOccurrences(of: #"^(?:来自|from)\s*"#, with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "·|-—")))
        // Ensure a normal prose sentence that merely mentions a date isn't mistaken for a short card footer.
        if remainder.count > 24 || remainder.rangeOfCharacter(from: CharacterSet(charactersIn: "。？！?!")) != nil {
            return nil
        }
        return (WeChatText.singleLine(remainder), timeHint)
    }

    private static func isFavoriteDetailTitle(_ title: String) -> Bool {
        let t = WeChatText.singleLine(title)
        let lower = t.lowercased()
        let detailSet: Set<String> = [
            "收藏详情", "收藏笔记", "笔记", "笔记详情", "我的笔记",
            "favorite details", "favorites details", "favorite detail", "favorite note", "notes", "note",
        ]
        return detailSet.contains(t) || detailSet.contains(lower)
            || t.hasPrefix("收藏 - ") || t.hasPrefix("收藏详情 - ") || lower.hasPrefix("favorites - ") || lower.hasPrefix("favorite - ")
    }

    private static func isGenericFavoriteTitle(_ title: String) -> Bool {
        let t = WeChatText.singleLine(title)
        let lower = t.lowercased()
        let generic: Set<String> = [
            "", "微信", "wechat", "收藏", "全部收藏", "微信收藏", "我的收藏", "收藏夹",
            "收藏详情", "收藏笔记", "笔记", "笔记详情", "最近使用", "订阅号消息", "订阅号", "服务号",
            "favorites", "all favorites", "wechat favorites", "favorite details", "favorites details",
            "favorite detail", "favorite note", "notes", "note", "subscriptions", "subscription accounts",
        ]
        return generic.contains(t) || generic.contains(lower)
    }

    func prepareFavoriteEvents(
        observations: [ObsItem],
        windowTitle: String,
        paneLeft: Double,
        policy: ChatAmbientPolicy,
        window: UInt32
    ) -> SurfaceCaptureOutcome {
        guard policy.captureFavoritesEnabled, !isPaused() else { return .noCandidates }

        // Automatically strip a left Favorites category sidebar when present (both main-window tab and standalone Favorites).
        let sidebarRight = Self.detectFavoritesSidebarRight(observations: observations, maxSidebarX: paneLeft > 0.12 ? paneLeft : nil)
        let effectiveLeft = max(paneLeft, sidebarRight ?? paneLeft)

        let filtered = observations.compactMap { $0.cleaned() }.filter { ob in
            ob.x >= effectiveLeft && (ob.x + ob.w) <= 0.99
                && ob.y >= 0.02 && ob.y <= 0.955
                && !Self.isFavoriteChromeLine(ob.text)
        }
        let lines = Self.mergeSurfaceRows(filtered, maxHorizontalGap: 0.10)
            .filter { !Self.isFavoriteChromeLine($0.text) }
        guard !lines.isEmpty else { return .noCandidates }

        let cleanWinTitle = WeChatText.sanitize(windowTitle, as: .title)
        let isSubscriptions = cleanWinTitle.contains("订阅号") || cleanWinTitle.contains("服务号")
            || cleanWinTitle.lowercased().contains("subscription")
        let isDetailView = Self.isFavoriteDetailTitle(cleanWinTitle)

        struct FavoriteCard {
            var contentLines: [String] = []
            var sourceHint: String = ""
            var timeHint: String = ""
        }

        var cards: [FavoriteCard] = []
        if isDetailView {
            var paragraphs: [String] = []
            var cur: [String] = []
            var prevBottom = 1.0
            var sourceHint = ""
            var timeHint = ""
            func flushPara() {
                let joined = Self.joinWrappedText(cur).trimmingCharacters(in: .whitespacesAndNewlines)
                if !joined.isEmpty && OCRQuality.accepts(joined) {
                    paragraphs.append(joined)
                }
                cur.removeAll(keepingCapacity: true)
            }
            for ln in lines {
                let txt = WeChatText.singleLine(ln.text)
                if txt.isEmpty { continue }
                if let meta = Self.parseFavoriteMetaLine(txt), lines.count >= 2 {
                    if sourceHint.isEmpty { sourceHint = meta.source }
                    if timeHint.isEmpty { timeHint = meta.timeHint }
                    continue
                }
                let gap = prevBottom - (ln.y + ln.h)
                if !cur.isEmpty && gap > max(0.022, ln.h * 1.45) {
                    flushPara()
                }
                cur.append(txt)
                prevBottom = ln.y
            }
            flushPara()
            if !paragraphs.isEmpty {
                cards.append(FavoriteCard(contentLines: paragraphs, sourceHint: sourceHint, timeHint: timeHint))
            }
        } else {
            var cur = FavoriteCard()
            var prevBottom = 1.0
            func flushCard() {
                if !cur.contentLines.isEmpty {
                    cards.append(cur)
                }
                cur = FavoriteCard()
            }
            for ln in lines {
                let txt = WeChatText.singleLine(ln.text)
                if txt.isEmpty { continue }
                let gap = prevBottom - (ln.y + ln.h)
                if let meta = Self.parseFavoriteMetaLine(txt) {
                    if isSubscriptions {
                        // In Subscriptions feed, account + time is a card HEADER starting a new card.
                        if !cur.contentLines.isEmpty {
                            flushCard()
                        }
                        cur.sourceHint = meta.source
                        cur.timeHint = meta.timeHint
                    } else {
                        // In Favorites list, source + date is a card FOOTER closing the current card.
                        if !cur.contentLines.isEmpty {
                            cur.sourceHint = meta.source
                            cur.timeHint = meta.timeHint
                            flushCard()
                        }
                    }
                    prevBottom = ln.y
                    continue
                }
                if !cur.contentLines.isEmpty && gap > max(0.048, ln.h * 2.4) {
                    flushCard()
                }
                cur.contentLines.append(txt)
                prevBottom = ln.y
            }
            flushCard()
        }

        guard !cards.isEmpty else { return .noCandidates }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        let dayStr = utcDayString()
        let devID = EngineManager.defaultDeviceID()
        let sid = "wx_surface_favorites"
        let defaultName = "微信收藏 / 订阅号"
        let epHash = EngineManager.sha256Prefix("wechat:favorites:\(dayStr)", length: 14)
        let (tier, proj) = policy.resolvePrivacy(sessionID: sid, sessionName: defaultName)
        let seenFP = stateLock.withLock { seenSurfaceFingerprints }

        var events: [[String: Any]] = []
        var pendingFPs: [String] = []
        var hadValidCard = false

        for (idx, card) in cards.enumerated() {
            guard card.sourceHint.isEmpty || !policy.isTitleExcluded(card.sourceHint) else { continue }
            let rawTitle: String
            if isDetailView && !Self.isGenericFavoriteTitle(cleanWinTitle) {
                rawTitle = cleanWinTitle
            } else {
                rawTitle = WeChatText.singleLine(card.contentLines.first ?? defaultName)
            }
            let title = String(rawTitle.prefix(80))
            guard !policy.isTitleExcluded(title) else { continue }

            var bodyLines: [String]
            if isDetailView && !Self.isGenericFavoriteTitle(cleanWinTitle) && card.contentLines.count >= 2
                && ChatAmbientPolicy.canonicalSessionKey(for: card.contentLines[0]) == ChatAmbientPolicy.canonicalSessionKey(for: title)
            {
                bodyLines = Array(card.contentLines.dropFirst())
            } else {
                bodyLines = card.contentLines
            }
            var noteKeys: [String] = []
            if isDetailView && window != 0 {
                var freshNoteLines: [String] = []
                for para in bodyLines {
                    let pNorm = EngineManager.normalizeMessageForDedup(para)
                    guard !pNorm.isEmpty else { continue }
                    let pKey = "fav_note:\(window):\(dayStr):\(EngineManager.sha256Prefix(pNorm, length: 16))"
                    if seenFP.contains(pKey) || pendingFPs.contains(pKey) || noteKeys.contains(pKey) {
                        hadValidCard = true
                        continue
                    }
                    freshNoteLines.append(para)
                    noteKeys.append(pKey)
                }
                if freshNoteLines.isEmpty {
                    continue
                }
                bodyLines = freshNoteLines
            }
            let effectiveTitle: String
            if isDetailView && Self.isGenericFavoriteTitle(cleanWinTitle), let firstFresh = bodyLines.first {
                effectiveTitle = String(WeChatText.singleLine(firstFresh).prefix(80))
            } else {
                effectiveTitle = title
            }
            let body = bodyLines.joined(separator: isDetailView ? "\n\n" : "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let minLen = Self.cjkCharacterCount(body) >= 4 ? 6 : 8
            guard body.count >= minLen, OCRQuality.accepts(body) else { continue }
            hadValidCard = true

            let normTitle = EngineManager.normalizeMessageForDedup(effectiveTitle)
            let normBody = EngineManager.normalizeMessageForDedup(body)
            let fp = EngineManager.sha256Prefix("favorites|\(dayStr)|\(normTitle)|\(normBody)", length: 20)
            let fpKey = "favorites:\(fp)"
            if seenFP.contains(fpKey) || pendingFPs.contains(fpKey) {
                continue
            }
            pendingFPs.append(contentsOf: noteKeys)
            pendingFPs.append(fpKey)

            let clippedBody = String(body.prefix(4000))
            var content: [String: Any] = ["title": effectiveTitle, "text": clippedBody]
            if let url = Self.extractFirstURL(from: clippedBody) {
                content["url"] = url
            }

            var ctx: [String: Any] = [
                "platform": "wechat",
                "wechat_surface": "favorites",
                "session_id": sid,
                "session_name": defaultName,
                "page_title": effectiveTitle,
                "favorite_category": cleanWinTitle.isEmpty ? "全部收藏" : cleanWinTitle,
                "evidence_type": "visible_screen",
                "capture_mode": "apple_vision_ocr_favorites",
            ]
            if !card.sourceHint.isEmpty { ctx["source_hint"] = card.sourceHint }
            if !card.timeHint.isEmpty { ctx["time_hint"] = card.timeHint }
            let attachments = WeChatRichContext.extractAttachmentMetadata(clippedBody)
            if !attachments.isEmpty {
                ctx["attachments"] = attachments.map { $0.toDict() }
            }

            let tStart = nowMs + Int64(idx + 1)
            let actor = card.sourceHint.isEmpty ? defaultName : card.sourceHint
            var ev: [String: Any] = [
                "source": "wechat",
                "kind": "favorite_item",
                "t_start": tStart,
                "t_end": tStart,
                "actor": actor,
                "device_id": devID,
                "episode_id": "ep_wx_favorites_\(epHash)",
                "content": content,
                "context": ctx,
                "provenance": [
                    "connector": "wechat-vision-ocr",
                    "source_id": "wechat:favorites:ocr:\(fp)",
                    "content_hash": EngineManager.computeContentHash(title: effectiveTitle, text: clippedBody),
                    "locator": "wechat://favorites#\(fp)",
                ],
                "privacy": [
                    "tier": tier,
                    "locked": tier != "shareable",
                    "pii_tags": tier == "local_only" ? ["wechat_favorites"] : [],
                ],
            ]
            if let p = proj { ev["project"] = p }
            events.append(ev)
        }

        if events.isEmpty {
            return hadValidCard ? .alreadyCaptured : .noCandidates
        }
        let commit: () -> Void = { [weak self] in
            guard let self else { return }
            for key in pendingFPs {
                if self.seenSurfaceFingerprints.count > 2000 {
                    self.seenSurfaceFingerprints.removeAll(keepingCapacity: true)
                }
                self.seenSurfaceFingerprints.insert(key)
            }
        }
        return .produced(label: defaultName, events: events, commit: CaptureCommit(commit))
    }

    // MARK: - Channels Video & Mini Program Snapshot Parser

    func prepareGenericSurfaceEvents(
        observations: [ObsItem],
        surface: CapturedWindowSurface,
        windowTitle: String,
        paneLeft: Double,
        policy: ChatAmbientPolicy
    ) -> SurfaceCaptureOutcome {
        guard !isPaused() else { return .noCandidates }
        let surfaceKey: String
        let kind: String
        let defaultName: String
        switch surface {
        case .channelsVideo:
            guard policy.captureChannelsEnabled else { return .noCandidates }
            surfaceKey = "channels"
            kind = "channel_video"
            defaultName = "微信视频号"
        case .miniProgram:
            guard policy.captureMiniProgramEnabled else { return .noCandidates }
            surfaceKey = "miniprogram"
            kind = "miniprogram_view"
            defaultName = "微信小程序"
        default:
            return .noCandidates
        }

        let filtered = observations.compactMap { $0.cleaned() }.filter { ob in
            ob.x >= paneLeft && (ob.x + ob.w) <= 0.98
                && ob.y >= 0.04 && ob.y <= 0.92
                && !Self.chromeExact.contains(ob.text)
                && !Self.articleChromeExact.contains(ob.text)
        }
        let lines = mergeHorizontalLines(filtered)
        guard !lines.isEmpty else { return .noCandidates }

        let cleanWinTitle = WeChatText.sanitize(windowTitle, as: .title)
        let title = (!cleanWinTitle.isEmpty && cleanWinTitle != "微信" && cleanWinTitle != "WeChat")
            ? cleanWinTitle
            : WeChatText.singleLine(lines.first?.text ?? defaultName)
        let body = lines
            .map { $0.text }
            .filter { $0 != title }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard body.count >= 12, OCRQuality.accepts(body) else { return .noCandidates }

        let dayStr = utcDayString()
        let sid = "wx_surface_\(surfaceKey)"
        let fp = EngineManager.sha256Prefix("\(surfaceKey)|\(dayStr)|\(EngineManager.normalizeMessageForDedup(title))|\(EngineManager.normalizeMessageForDedup(body))", length: 20)
        let fpKey = "\(surfaceKey):\(fp)"
        if stateLock.withLock({ seenSurfaceFingerprints.contains(fpKey) }) {
            return .alreadyCaptured
        }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        let devID = EngineManager.defaultDeviceID()
        let epHash = EngineManager.sha256Prefix("wechat:\(surfaceKey):\(dayStr)", length: 14)
        let (tier, proj) = policy.resolvePrivacy(sessionID: sid, sessionName: defaultName)

        var ev: [String: Any] = [
            "source": "wechat",
            "kind": kind,
            "t_start": nowMs,
            "t_end": nowMs,
            "actor": defaultName,
            "device_id": devID,
            "episode_id": "ep_wx_\(surfaceKey)_\(epHash)",
            "content": ["title": title, "text": String(body.prefix(4000))],
            "context": [
                "platform": "wechat",
                "wechat_surface": surfaceKey,
                "session_id": sid,
                "session_name": defaultName,
                "page_title": title,
                "evidence_type": "visible_screen",
                "capture_mode": "apple_vision_ocr_\(surfaceKey)",
            ],
            "provenance": [
                "connector": "wechat-vision-ocr",
                "source_id": "wechat:\(surfaceKey):ocr:\(fp)",
                "content_hash": EngineManager.computeContentHash(title: title, text: String(body.prefix(4000))),
                "locator": "wechat://\(surfaceKey)#\(fp)",
            ],
            "privacy": [
                "tier": tier,
                "locked": tier != "shareable",
                "pii_tags": tier == "local_only" ? ["wechat_\(surfaceKey)"] : [],
            ],
        ]
        if let p = proj { ev["project"] = p }

        let commit: () -> Void = { [weak self] in
            guard let self else { return }
            if self.seenSurfaceFingerprints.count > 2000 {
                self.seenSurfaceFingerprints.removeAll(keepingCapacity: true)
            }
            self.seenSurfaceFingerprints.insert(fpKey)
        }
        return .produced(label: defaultName, events: [ev], commit: CaptureCommit(commit))
    }
}
