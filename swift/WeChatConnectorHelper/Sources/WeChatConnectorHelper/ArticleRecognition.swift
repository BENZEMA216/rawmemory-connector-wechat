import Foundation

extension NativeWeChatOCRSensor {
    // MARK: - Two-Phase Built-In Article Parser

    private static let articleDatePattern =
        #"(?:(?:发表于|修改于|发布于)\s*)?(?:20\d{2}\s*[-年/.]\s*\d{1,2}\s*[-月/.]\s*\d{1,2}\s*日?|\d{1,2}\s*月\s*\d{1,2}\s*日|今天|昨天|前天|\d+\s*(?:分钟前|小时前|天前))(?:\s+\d{1,2}:\d{2})?"#

    private static func isArticleChromeLine(_ text: String) -> Bool {
        let t = WeChatText.singleLine(text)
        if Self.articleChromeExact.contains(t) || Self.articleExtraChromeExact.contains(t) {
            return true
        }
        if t.hasPrefix("收录于合集") || t.hasPrefix("修改于 ") || t.hasPrefix("修改于20") {
            return true
        }
        if t.range(of: #"^(?:阅读|赞|在看|分享|收藏|留言|点赞)\s*[\d.,万+kKmM]*$"#, options: .regularExpression) != nil {
            return true
        }
        return false
    }

    private static func isArticleRecommendationCutoff(_ text: String) -> Bool {
        let t = WeChatText.singleLine(text)
        return articleRecommendationCutoffs.contains(where: { t == $0 || t.hasPrefix($0) })
    }

    private static func stripArticleTitleDecorations(_ raw: String) -> String {
        var s = WeChatText.sanitize(raw, as: .title)
        s = s.replacingOccurrences(of: #"\s*[-|–—]\s*(微信|WeChat|公众号|看一看|搜一搜)$"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"^(?:公众号|看一看|搜一搜|网页|微信浏览器)\s*[-|–—·:]\s*"#, with: "", options: .regularExpression)
        return WeChatText.singleLine(s)
    }

    private static func isGenericArticleTitle(_ title: String) -> Bool {
        let lower = title.lowercased()
        let generic: Set<String> = [
            "", "微信", "wechat", "公众号", "看一看", "搜一搜", "网页", "微信浏览器", "文章",
            "top stories", "official accounts", "web page", "wechat browser",
        ]
        return generic.contains(lower)
    }

    private static func parseArticleMetadataRow(items: [ObsItem]) -> (accountName: String, isMetadataRow: Bool) {
        let sorted = items.sorted { $0.x < $1.x }
        let joined = sorted.map { WeChatText.singleLine($0.text) }.joined(separator: " ")
        guard joined.count <= 80,
              joined.range(of: articleDatePattern, options: .regularExpression) != nil else {
            return ("", false)
        }
        var nameTokens: [String] = []
        var sawDate = false
        for ob in sorted {
            let tok = WeChatText.singleLine(ob.text)
            let stripped = tok
                .replacingOccurrences(of: articleDatePattern, with: "", options: .regularExpression)
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "·|-—")))
            if stripped != tok { sawDate = true }
            let parts = stripped.split(whereSeparator: \.isWhitespace).map(String.init)
            for part in parts {
                if part == "原创" || part == "转载" || part == "发表于" || part == "修改于" || part == "发布于" {
                    continue
                }
                if sawDate && articleIPRegionTokens.contains(part) {
                    continue
                }
                if part.count <= 24 {
                    nameTokens.append(part)
                }
            }
        }
        // Strip a trailing IP region token if date was part of a single combined OCR observation.
        if nameTokens.count >= 2, let last = nameTokens.last, articleIPRegionTokens.contains(last) {
            nameTokens.removeLast()
        }
        let account = WeChatText.singleLine(nameTokens.joined(separator: " "))
        return (account.count <= 24 ? account : "", true)
    }

    private static func resolveArticlePrivacyTier(
        articleID: String,
        title: String,
        accountName: String,
        policy: ChatAmbientPolicy
    ) -> String {
        var tier = policy.articlesDefaultShareable ? "shareable" : "local_only"
        guard tier != "local_only", !policy.sessionTiers.isEmpty else { return tier }
        var keys: Set<String> = [articleID, ChatAmbientPolicy.canonicalSessionKey(for: title)]
        if !accountName.isEmpty {
            keys.insert(ChatAmbientPolicy.canonicalSessionKey(for: accountName))
            keys.insert(ChatAmbientPolicy.canonicalSessionID(for: accountName))
        }
        for (name, limit) in policy.sessionTiers where
            keys.contains(name) || keys.contains(ChatAmbientPolicy.canonicalSessionKey(for: name))
        {
            switch limit {
            case "shareable": break
            case "redacted": tier = "redacted"
            default: return "local_only"
            }
        }
        return tier
    }

    private static func extractNovelTail(
        paragraphLines: [String],
        fullText: String,
        fullNorm: String,
        priorPrefixNorm: String
    ) -> String? {
        // First try clean line-boundary prefix stripping (exact match against wrapped OCR lines).
        if paragraphLines.count >= 2 {
            var acc: [String] = []
            for idx in 0..<(paragraphLines.count - 1) {
                acc.append(paragraphLines[idx])
                let prefixJoined = Self.joinWrappedText(acc)
                if EngineManager.normalizeMessageForDedup(prefixJoined) == priorPrefixNorm {
                    let tail = Self.joinWrappedText(Array(paragraphLines[(idx + 1)...]))
                    return tail.isEmpty ? nil : tail
                }
            }
        }
        // Fallback: walk original string until its normalized form reaches `priorPrefixNorm`.
        var cutIdx = fullText.startIndex
        while cutIdx < fullText.endIndex {
            let nextIdx = fullText.index(after: cutIdx)
            let prefixNorm = EngineManager.normalizeMessageForDedup(String(fullText[..<nextIdx]))
            if prefixNorm == priorPrefixNorm {
                let tail = String(fullText[nextIdx...]).trimmingCharacters(in: .whitespacesAndNewlines)
                return tail.isEmpty ? nil : tail
            }
            if prefixNorm.count > priorPrefixNorm.count { break }
            cutIdx = nextIdx
        }
        return nil
    }

    func prepareArticleEvents(
        observations: [ObsItem],
        windowTitle: String,
        paneLeft: Double,
        policy: ChatAmbientPolicy,
        window: UInt32
    ) -> SurfaceCaptureOutcome {
        guard policy.captureArticlesEnabled, !isPaused() else { return .noCandidates }

        let cleanedAll = observations.compactMap { $0.cleaned() }.filter { ob in
            ob.x >= paneLeft && (ob.x + ob.w) <= 0.995
        }
        guard !cleanedAll.isEmpty else { return .noCandidates }

        // Separate pinned browser tab title in top bar (y > 0.935) from scrollable document content.
        let topBarLines = Self.mergeSurfaceRows(
            cleanedAll.filter { $0.y > 0.935 && !Self.isArticleChromeLine($0.text) },
            maxHorizontalGap: 0.08
        )
        let tabBarTitle: String? = topBarLines
            .map { Self.stripArticleTitleDecorations($0.text) }
            .first(where: { $0.count >= 4 && !Self.isGenericArticleTitle($0) && !Self.isArticleChromeLine($0) })

        let bodyObs = cleanedAll.filter { ob in
            ob.y >= 0.015 && ob.y <= 0.945 && !Self.isArticleChromeLine(ob.text)
        }
        let lines = Self.mergeSurfaceRows(bodyObs, maxHorizontalGap: 0.10)
            .filter { !Self.isArticleChromeLine($0.text) }
        guard !lines.isEmpty else { return .noCandidates }

        // Group top body observations by horizontal row (wide gap allowed) to catch spaced "原创  公众号  日期  IP" rows.
        var metaRowY: Double? = nil
        var accountName = ""
        let topWindowObs = bodyObs.sorted { (-($0.y * 1000).rounded(), $0.x) < (-($1.y * 1000).rounded(), $1.x) }
        var wideRows: [(y: Double, items: [ObsItem])] = []
        for ob in topWindowObs {
            if let idx = wideRows.indices.last, abs(wideRows[idx].y - ob.y) <= 0.016 {
                wideRows[idx].items.append(ob)
            } else {
                wideRows.append((ob.y, [ob]))
            }
        }
        for row in wideRows.prefix(8) {
            let parsed = Self.parseArticleMetadataRow(items: row.items)
            if parsed.isMetadataRow {
                metaRowY = row.y
                accountName = parsed.accountName
                break
            }
        }

        // Detect prominent heading block above the metadata row (or at very top of document).
        var headingLines: [ObsItem] = []
        if let first = lines.first, first.y >= 0.65 {
            let isBeforeMeta = metaRowY.map { first.y > $0 + 0.012 } ?? true
            if isBeforeMeta {
                headingLines.append(first)
                if lines.count >= 2 {
                    let second = lines[1]
                    let secondBeforeMeta = metaRowY.map { second.y > $0 + 0.012 } ?? false
                    let gap = first.y - (second.y + second.h)
                    let similarHeight = abs(second.h - first.h) <= max(0.008, first.h * 0.25)
                    let largeHeading = first.h >= 0.028
                    if (secondBeforeMeta || largeHeading) && similarHeight && gap >= -0.005 && gap <= max(0.030, first.h * 1.45) {
                        headingLines.append(second)
                    }
                }
            }
        }
        let detectedHeading = Self.joinWrappedText(headingLines.map(\.text))

        let (activeCtx, existingSeenTextsMap): (ActiveArticleContext?, [String: [String]]) = stateLock.withLock {
            if seenArticleParagraphs.isEmpty {
                activeArticleByWindow.removeAll(keepingCapacity: true)
                seenArticleTexts.removeAll(keepingCapacity: true)
            }
            return (window != 0 ? activeArticleByWindow[window] : nil, seenArticleTexts)
        }

        // Resolve clean article title & preserve scroll continuity for generic-title windows.
        var title = Self.stripArticleTitleDecorations(windowTitle)
        var inheritedFromActive = false
        if Self.isGenericArticleTitle(title) {
            if let tab = tabBarTitle {
                if let active = activeCtx {
                    let tabKey = ChatAmbientPolicy.canonicalSessionKey(for: tab.trimmingCharacters(in: CharacterSet(charactersIn: ".…")))
                    let activeKey = ChatAmbientPolicy.canonicalSessionKey(for: active.title)
                    if !tabKey.isEmpty && (activeKey == tabKey || activeKey.hasPrefix(tabKey)) {
                        title = active.title
                        if accountName.isEmpty { accountName = active.accountName }
                        inheritedFromActive = true
                    } else {
                        title = tab
                    }
                } else {
                    title = tab
                }
            } else if let active = activeCtx {
                let priorTexts = existingSeenTextsMap[active.articleID] ?? []
                let hasOverlapWithActive = lines.contains { ln in
                    let norm = EngineManager.normalizeMessageForDedup(ln.text)
                    guard norm.count >= 6 else { return false }
                    return priorTexts.contains(where: { $0 == norm || $0.contains(norm) || norm.hasPrefix($0) })
                }
                let hasFreshArticleHeader = !headingLines.isEmpty && (metaRowY != nil || (headingLines.first?.h ?? 0) >= 0.028)
                let samePublisher = accountName.isEmpty || accountName == active.accountName
                if samePublisher && (hasOverlapWithActive || (!hasFreshArticleHeader && metaRowY == nil)) {
                    title = active.title
                    if accountName.isEmpty { accountName = active.accountName }
                    inheritedFromActive = true
                }
            }
            if Self.isGenericArticleTitle(title) {
                if detectedHeading.count >= 4 {
                    title = detectedHeading
                } else if let first = lines.first(where: { $0.text.count >= 4 }) {
                    title = first.text
                }
            }
        }
        title = WeChatText.singleLine(title)
        guard title.count >= 2, !Self.isGenericArticleTitle(title) else { return .noCandidates }
        if title.count > 120 { title = String(title.prefix(120)) }

        guard !policy.isTitleExcluded(title),
              accountName.isEmpty || !policy.isTitleExcluded(accountName) else {
            return .noCandidates
        }

        // Determine how many leading lines repeat the resolved title (handles 1- or 2-line wrapped titles).
        var skipPrefixCount = 0
        if !inheritedFromActive {
            let titleKey = ChatAmbientPolicy.canonicalSessionKey(for: title)
            for count in 1...min(3, lines.count) {
                let combined = Self.joinWrappedText(lines.prefix(count).map(\.text))
                let combinedKey = ChatAmbientPolicy.canonicalSessionKey(for: combined)
                if combinedKey == titleKey {
                    skipPrefixCount = count
                    break
                }
            }
        }

        // Group remaining body lines into clean paragraphs while stripping metadata and footer recommendations.
        struct ArticleParagraph {
            let lines: [String]
            let text: String
        }
        var paragraphs: [ArticleParagraph] = []
        var curLines: [String] = []
        var prevBottom = 1.0
        var prevHeight = 0.022

        func flushParagraph() {
            let joined = Self.joinWrappedText(curLines).trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty && OCRQuality.accepts(joined) {
                paragraphs.append(ArticleParagraph(lines: curLines, text: joined))
            }
            curLines.removeAll(keepingCapacity: true)
        }

        for (idx, ln) in lines.enumerated() {
            if idx < skipPrefixCount { continue }
            if let metaY = metaRowY, abs(ln.y - metaY) <= 0.016 { continue }
            let txt = WeChatText.singleLine(ln.text)
            if txt.isEmpty || Self.isArticleChromeLine(txt) { continue }
            if Self.isArticleRecommendationCutoff(txt) {
                break
            }
            let gap = prevBottom - (ln.y + ln.h)
            let heightJump = abs(ln.h - prevHeight) > max(0.008, prevHeight * 0.35)
            if !curLines.isEmpty && (gap > max(0.020, ln.h * 1.35) || heightJump) {
                flushParagraph()
            }
            curLines.append(txt)
            prevBottom = ln.y
            prevHeight = ln.h
        }
        flushParagraph()
        guard !paragraphs.isEmpty else { return .noCandidates }

        let articleID = "wx_art_\(EngineManager.sha256Prefix(ChatAmbientPolicy.canonicalSessionKey(for: title), length: 14))"
        let (seenHashes, seenTexts): (Set<String>, [String]) = stateLock.withLock {
            (seenArticleParagraphs[articleID] ?? [], seenArticleTexts[articleID] ?? [])
        }

        var freshParagraphs: [String] = []
        var pendingHashes: [String] = []
        var pendingTexts: [String] = []
        var hadValidParagraph = false

        for para in paragraphs {
            let norm = EngineManager.normalizeMessageForDedup(para.text)
            guard norm.count >= 4 else { continue }
            hadValidParagraph = true
            let key = EngineManager.sha256Prefix(norm, length: 16)
            if seenHashes.contains(key) || pendingHashes.contains(key) {
                continue
            }
            // Top/bottom clipped fragment already covered by an earlier captured paragraph.
            if norm.count >= 6 && (seenTexts.contains(where: { $0.contains(norm) })
                || pendingTexts.contains(where: { $0.contains(norm) }))
            {
                continue
            }
            // Extended paragraph whose prefix was already emitted while bottom-clipped on the previous scroll frame.
            if let priorPrefix = seenTexts
                .filter({ $0.count >= 6 && norm.hasPrefix($0) && norm.count > $0.count + 2 })
                .max(by: { $0.count < $1.count }),
               let novelTail = Self.extractNovelTail(
                   paragraphLines: para.lines,
                   fullText: para.text,
                   fullNorm: norm,
                   priorPrefixNorm: priorPrefix
               )
            {
                let tailNorm = EngineManager.normalizeMessageForDedup(novelTail)
                if tailNorm.count >= 4 && OCRQuality.accepts(novelTail) {
                    freshParagraphs.append(novelTail)
                    pendingHashes.append(key)
                    pendingHashes.append(EngineManager.sha256Prefix(tailNorm, length: 16))
                    pendingTexts.append(norm)
                    pendingTexts.append(tailNorm)
                }
                continue
            }
            freshParagraphs.append(para.text)
            pendingHashes.append(key)
            pendingTexts.append(norm)
        }

        if freshParagraphs.isEmpty {
            return hadValidParagraph ? .alreadyCaptured : .noCandidates
        }

        let chunkBody = freshParagraphs.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let minChunkLen = Self.cjkCharacterCount(chunkBody) >= 4 ? 6 : 10
        guard chunkBody.count >= minChunkLen, OCRQuality.accepts(chunkBody) else {
            return .noCandidates
        }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        let dayStr = utcDayString()
        let devID = EngineManager.defaultDeviceID()
        let chunkFp = EngineManager.sha256Prefix("\(articleID)|\(dayStr)|\(EngineManager.normalizeMessageForDedup(chunkBody))", length: 20)
        let tier = Self.resolveArticlePrivacyTier(articleID: articleID, title: title, accountName: accountName, policy: policy)
        let epHash = EngineManager.sha256Prefix("wechat:article:\(articleID):\(dayStr)", length: 14)

        var content: [String: Any] = ["title": title, "text": chunkBody]
        if let url = Self.extractFirstURL(from: chunkBody) {
            content["url"] = url
        }
        let resolvedActor = accountName.isEmpty ? "公众号" : accountName
        let ev: [String: Any] = [
            "source": "wechat",
            "kind": "article_read",
            "t_start": nowMs,
            "t_end": nowMs,
            "actor": resolvedActor,
            "device_id": devID,
            "episode_id": "ep_wx_art_\(epHash)",
            "content": content,
            "context": [
                "platform": "wechat",
                "wechat_surface": "articles",
                "session_id": articleID,
                "session_name": title,
                "article_id": articleID,
                "article_title": title,
                "account_name": accountName,
                "evidence_type": "visible_screen",
                "capture_mode": "wechat_appex_ocr",
            ],
            "provenance": [
                "connector": "wechat-vision-ocr",
                "source_id": "wechat:\(articleID):chunk:\(chunkFp)",
                "content_hash": EngineManager.computeContentHash(title: title, text: chunkBody),
                "locator": "wechat://article/\(articleID)#\(chunkFp)",
            ],
            "privacy": [
                "tier": tier,
                "locked": tier != "shareable",
                "pii_tags": tier == "local_only" ? ["wechat_article"] : [],
            ],
        ]

        let capturedActive = ActiveArticleContext(articleID: articleID, title: title, accountName: accountName)
        let commit: () -> Void = { [weak self] in
            guard let self else { return }
            var seen = self.seenArticleParagraphs[articleID] ?? []
            for h in pendingHashes { seen.insert(h) }
            if seen.count > 800 { seen = Set(seen.prefix(400)) }
            if self.seenArticleParagraphs.count > 160 {
                self.seenArticleParagraphs.removeAll(keepingCapacity: true)
                self.seenArticleTexts.removeAll(keepingCapacity: true)
            }
            self.seenArticleParagraphs[articleID] = seen

            var texts = self.seenArticleTexts[articleID] ?? []
            texts.append(contentsOf: pendingTexts)
            if texts.count > 400 { texts.removeFirst(texts.count - 200) }
            self.seenArticleTexts[articleID] = texts

            if window != 0 {
                self.activeArticleByWindow[window] = capturedActive
            }
        }
        return .produced(label: "公众号 · \(title.prefix(18))", events: [ev], commit: CaptureCommit(commit))
    }
}
