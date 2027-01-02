import Foundation

extension NativeWeChatOCRSensor {
    private static let momentTimePrefixPattern =
        #"^(刚刚|\d+\s*(?:分钟前|小时前|天前|周前|个月前)|(?:昨天|今天|前天)(?:\s+\d{1,2}:\d{2})?|(?:20\d{2}年)?\d{1,2}月\d{1,2}日(?:\s+\d{1,2}:\d{2})?|20\d{2}[-/.]\d{1,2}[-/.]\d{1,2}(?:\s+\d{1,2}:\d{2})?|(?i:just\s+now|\d+\s*(?:min|mins|minute|minutes|hr|hrs|hour|hours|day|days)\s+ago|(?:yesterday|today)(?:\s+\d{1,2}:\d{2})?|(?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*\s+\d{1,2}(?:,?\s*20\d{2})?(?:\s+\d{1,2}:\d{2})?))(?:\s+(?:删除|Delete|仅自己可见|部分可见|赞|评论|来自\s*.+|from\s+.+|[•·.]{2,}))*$"#

    private static func extractMomentTimeHint(_ text: String) -> String? {
        let trimmed = WeChatText.singleLine(text)
        guard let re = try? NSRegularExpression(pattern: momentTimePrefixPattern) else { return nil }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        guard let match = re.firstMatch(in: trimmed, range: range),
              let timeRange = Range(match.range(at: 1), in: trimmed) else {
            return nil
        }
        return String(trimmed[timeRange]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isMomentNotificationPill(_ text: String) -> Bool {
        text.range(of: #"^(?i)\d+\s*(?:条新消息|条消息|new\s+messages?)$"#, options: .regularExpression) != nil
    }

    private static func isMomentChrome(_ text: String) -> Bool {
        let t = WeChatText.singleLine(text)
        return Self.momentsChromeExact.contains(t)
            || Self.momentsExtraChromeExact.contains(t)
            || Self.momentsExtraChromeExact.contains(t.lowercased())
            || isMomentNotificationPill(t)
    }

    private static func isMomentLikeLine(_ text: String) -> Bool {
        let t = WeChatText.singleLine(text)
        if t.hasPrefix("♡") || t.hasPrefix("♥") || t.hasPrefix("❤") || t.hasPrefix("点赞") {
            return true
        }
        if t.range(of: #"^[^:：。？！?!]{1,18}(?:[,，、]\s*[^:：。？！?!]{1,18}){1,12}$"#, options: .regularExpression) != nil {
            return true
        }
        return false
    }

    private static func isMomentCommentLine(_ text: String) -> Bool {
        let t = WeChatText.singleLine(text)
        guard !t.lowercased().hasPrefix("http://"), !t.lowercased().hasPrefix("https://") else { return false }
        return t.range(
            of: #"^[^:：\s][^:：]{0,22}(?:\s*(?:回复|replied\s+to)\s*[^:：]{1,22})?\s*[:：]\s*\S+"#,
            options: .regularExpression
        ) != nil
    }

    private static func isPlausibleMomentAuthor(_ item: ObsItem) -> Bool {
        let puncChars = CharacterSet(charactersIn: "。？！?!，,：:；;")
        let txt = WeChatText.singleLine(item.text)
        return txt.count >= 1 && txt.count <= 22
            && txt.rangeOfCharacter(from: puncChars) == nil
            && !txt.lowercased().contains("http")
            && item.w <= 0.48
    }

    func prepareMomentEvents(
        observations: [ObsItem],
        policy: ChatAmbientPolicy
    ) -> SurfaceCaptureOutcome {
        guard policy.captureMomentsEnabled, !isPaused() else { return .noCandidates }

        let cleaned = observations.compactMap { $0.cleaned() }.filter { ob in
            ob.x >= 0.02 && (ob.x + ob.w) <= 0.99
                && ob.y >= 0.02 && ob.y <= 0.955
                && !Self.isMomentChrome(ob.text)
        }
        guard !cleaned.isEmpty else { return .noCandidates }

        // Exclude top-right cover photo owner nickname/signature sitting above all left-column feed posts.
        let topFeedY = cleaned.filter { $0.x < 0.45 }.map(\.y).max()
        let feedObs = cleaned.filter { ob in
            if ob.x >= 0.48 {
                guard let topY = topFeedY else { return false }
                if ob.y > topY + 0.015 { return false }
            }
            return true
        }
        let lines = Self.mergeSurfaceRows(feedObs, maxHorizontalGap: 0.10)
            .filter { !Self.isMomentChrome($0.text) }
        guard !lines.isEmpty else { return .noCandidates }

        struct MomentPost {
            var items: [ObsItem] = []
            var timeHint: String = ""
            var location: String = ""
            var comments: [String] = []
            var footerSeen: Bool = false
            var lastBottom: Double = 1.0
        }

        var posts: [MomentPost] = []
        var cur = MomentPost()

        func flushCurrent() {
            if !cur.items.isEmpty {
                posts.append(cur)
            }
            cur = MomentPost()
        }

        for idx in lines.indices {
            let ln = lines[idx]
            let txt = WeChatText.singleLine(ln.text)
            if txt.isEmpty || Self.isMomentChrome(txt) { continue }

            if let timeHint = Self.extractMomentTimeHint(txt) {
                if !cur.items.isEmpty {
                    // If the line immediately above the timestamp is a short location tag (after author + body), separate it cleanly.
                    if cur.items.count >= 3,
                       let last = cur.items.last,
                       let prev = cur.items.dropLast().last
                    {
                        let lastTxt = WeChatText.singleLine(last.text)
                        let gapAboveLast = prev.y - (last.y + last.h)
                        let locPunc = CharacterSet(charactersIn: "。？！?!，,：:；;")
                        let looksLikeLocation = lastTxt.count <= 24
                            && lastTxt.rangeOfCharacter(from: locPunc) == nil
                            && !lastTxt.lowercased().contains("http")
                            && (lastTxt.contains("·") || gapAboveLast > 0.08)
                        if looksLikeLocation {
                            cur.location = lastTxt
                            cur.items.removeLast()
                        }
                    }
                    cur.timeHint = timeHint
                    cur.footerSeen = true
                    cur.lastBottom = ln.y
                }
                continue
            }

            if cur.footerSeen {
                if cur.comments.isEmpty && Self.isMomentLikeLine(txt) {
                    cur.lastBottom = ln.y
                    continue
                }
                if Self.isMomentCommentLine(txt) {
                    cur.comments.append(txt)
                    cur.lastBottom = ln.y
                    continue
                }
                if !cur.comments.isEmpty {
                    let gap = cur.lastBottom - (ln.y + ln.h)
                    let nextIsTime = (idx + 1 < lines.count) && (Self.extractMomentTimeHint(lines[idx + 1].text) != nil)
                    if gap >= -0.005 && gap <= max(0.022, ln.h * 1.45) && !Self.isPlausibleMomentAuthor(ln) && !nextIsTime {
                        cur.comments[cur.comments.count - 1] = Self.joinWrappedText([cur.comments[cur.comments.count - 1], txt])
                        cur.lastBottom = ln.y
                        continue
                    }
                }
                flushCurrent()
                cur.items.append(ln)
                cur.lastBottom = ln.y
                continue
            }

            // Before seeing a timestamp: only split across a large gap when OCR appears to have missed a faint timestamp
            // between two complete posts (NOT across a photo gap leading to this post's own location/card/timestamp).
            let gap = cur.lastBottom - (ln.y + ln.h)
            if cur.items.count >= 2 && gap > 0.085 && Self.isPlausibleMomentAuthor(ln) {
                let firstX = cur.items[0].x
                let alignedWithAuthor = abs(ln.x - firstX) <= 0.06
                let hasImmediateBody = (idx + 1 < lines.count)
                    && Self.extractMomentTimeHint(lines[idx + 1].text) == nil
                    && (ln.y - (lines[idx + 1].y + lines[idx + 1].h)) <= max(0.048, ln.h * 2.4)
                if alignedWithAuthor && hasImmediateBody {
                    flushCurrent()
                }
            }

            cur.items.append(ln)
            cur.lastBottom = ln.y
        }
        flushCurrent()
        guard !posts.isEmpty else { return .noCandidates }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        let dayStr = utcDayString()
        let devID = EngineManager.defaultDeviceID()
        let epHash = EngineManager.sha256Prefix("wechat:moments:\(dayStr)", length: 14)
        let (tier, proj) = policy.resolvePrivacy(sessionID: "wx_surface_moments", sessionName: "朋友圈")

        let (seenFP, seenBodies): (Set<String>, [String]) = stateLock.withLock {
            if seenSurfaceFingerprints.isEmpty {
                seenMomentNormalizedBodies.removeAll(keepingCapacity: true)
            }
            return (seenSurfaceFingerprints, seenMomentNormalizedBodies)
        }

        var events: [[String: Any]] = []
        var pendingFPs: [String] = []
        var pendingBodies: [String] = []
        var hadValidCandidate = false

        for (idx, post) in posts.enumerated() {
            // Skip a lone bottom-clipped stub without timestamp when other complete posts are visible.
            if post.items.count == 1 && post.timeHint.isEmpty && post.items[0].y <= 0.09 && posts.count > 1 {
                continue
            }

            let fullJoined = post.items.map { WeChatText.singleLine($0.text) }.joined(separator: "\n")
            let fullNorm = EngineManager.normalizeMessageForDedup(fullJoined)
            let isAtTopEdge = (post.items.first?.y ?? 0) >= 0.84

            var author = "朋友圈好友"
            var bodyItems = post.items
            if let first = post.items.first,
               post.items.count >= 2,
               Self.isPlausibleMomentAuthor(first)
            {
                let restNorm = EngineManager.normalizeMessageForDedup(
                    post.items.dropFirst().map { WeChatText.singleLine($0.text) }.joined(separator: "\n")
                )
                // Guard against stealing the first body line of a top-clipped already-seen post as a fake author.
                let alreadySeenClipped = isAtTopEdge && (
                    seenBodies.contains(where: { $0 == fullNorm || (fullNorm.count >= 8 && $0.contains(fullNorm)) })
                        || (restNorm.count >= 8 && seenBodies.contains(where: { $0.contains(restNorm) }))
                )
                if alreadySeenClipped {
                    hadValidCandidate = true
                    continue
                }
                author = WeChatText.singleLine(first.text)
                bodyItems = Array(post.items.dropFirst())
            } else if isAtTopEdge && fullNorm.count >= 8
                && seenBodies.contains(where: { $0 == fullNorm || $0.contains(fullNorm) })
            {
                hadValidCandidate = true
                continue
            }

            guard !policy.isTitleExcluded(author) else { continue }

            let body = bodyItems.map { WeChatText.singleLine($0.text) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)

            let minChars = (author != "朋友圈好友" && !post.timeHint.isEmpty) ? 2 : 4
            guard body.count >= minChars, OCRQuality.accepts(body) else { continue }
            hadValidCandidate = true

            let normAuthor = ChatAmbientPolicy.canonicalSessionKey(for: author)
            let normBody = EngineManager.normalizeMessageForDedup(body)
            guard !normBody.isEmpty else { continue }

            let fp = EngineManager.sha256Prefix("wx_mom|\(dayStr)|\(normAuthor)|\(normBody)", length: 20)
            let fpKey = "mom:\(fp)"
            let bodyDuplicate = (author == "朋友圈好友" && normBody.count >= 8
                && (seenBodies.contains(where: { $0 == normBody || $0.contains(normBody) })
                    || pendingBodies.contains(where: { $0 == normBody || $0.contains(normBody) })))
            if seenFP.contains(fpKey) || pendingFPs.contains(fpKey) || bodyDuplicate {
                continue
            }

            pendingFPs.append(fpKey)
            pendingBodies.append(normBody)

            let tStart = nowMs + Int64(idx + 1)
            var content: [String: Any] = ["title": "\(author) 的朋友圈", "text": body]
            if let url = Self.extractFirstURL(from: body) {
                content["url"] = url
            }
            var ctx: [String: Any] = [
                "platform": "wechat",
                "wechat_surface": "moments",
                "session_id": "wx_surface_moments",
                "session_name": "朋友圈",
                "author": author,
                "time_hint": post.timeHint,
                "evidence_type": "visible_screen",
                "capture_mode": "apple_vision_ocr_moments",
            ]
            if !post.location.isEmpty { ctx["location"] = post.location }
            if !post.comments.isEmpty { ctx["comments"] = post.comments }

            var ev: [String: Any] = [
                "source": "wechat",
                "kind": "moment_post",
                "t_start": tStart,
                "t_end": tStart,
                "actor": author,
                "device_id": devID,
                "episode_id": "ep_wx_mom_\(epHash)",
                "content": content,
                "context": ctx,
                "provenance": [
                    "connector": "wechat-vision-ocr",
                    "source_id": "wechat:moments:ocr:\(fp)",
                    "content_hash": EngineManager.computeContentHash(title: "\(author) 的朋友圈", text: body),
                    "locator": "wechat://moments#\(fp)",
                ],
                "privacy": [
                    "tier": tier,
                    "locked": tier != "shareable",
                    "pii_tags": tier == "local_only" ? ["wechat_moments"] : [],
                ],
            ]
            if let p = proj { ev["project"] = p }
            events.append(ev)
        }

        if events.isEmpty {
            return hadValidCandidate ? .alreadyCaptured : .noCandidates
        }
        let commit: () -> Void = { [weak self] in
            guard let self else { return }
            for key in pendingFPs {
                if self.seenSurfaceFingerprints.count > 2000 {
                    self.seenSurfaceFingerprints.removeAll(keepingCapacity: true)
                }
                self.seenSurfaceFingerprints.insert(key)
            }
            self.seenMomentNormalizedBodies.append(contentsOf: pendingBodies)
            if self.seenMomentNormalizedBodies.count > 400 {
                self.seenMomentNormalizedBodies.removeFirst(self.seenMomentNormalizedBodies.count - 200)
            }
        }
        return .produced(label: "朋友圈", events: events, commit: CaptureCommit(commit))
    }
}
