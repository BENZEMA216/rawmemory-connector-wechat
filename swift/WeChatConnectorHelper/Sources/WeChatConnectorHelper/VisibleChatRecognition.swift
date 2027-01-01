import CoreGraphics
import Foundation

extension NativeWeChatOCRSensor {
    func recognizeChat(_ image: CGImage, paneLeft: Double, inputFloor: Double, window: UInt32,
                       windowTitle: String?, policy: ChatAmbientPolicy,
                       header: ChatHeader? = nil) throws -> (String, [[String: Any]])? {
        guard policy.ambientOcrEnabled, !isPaused(),
              let header = try header ?? readChatHeader(image, paneLeft: paneLeft),
              header.bodyTop > inputFloor else { return nil }
        let rawTitle = header.label
        guard !Self.chromeExact.contains(rawTitle),
              ChatAmbientPolicy.isPlausibleChatTitle(rawTitle) else { return nil }
        let title = WeChatText.singleLine(WeChatText.sanitize(rawTitle, as: .ocrTitle))
        let cleanWindowTitle = windowTitle.map { WeChatText.sanitize($0, as: .title) }
        guard cleanWindowTitle.map({ ChatAmbientPolicy.canonicalSessionKey(for: $0) ==
                  ChatAmbientPolicy.canonicalSessionKey(for: title) }) ?? true,
              let resolved = policy.resolveSession(for: title, knownSessions: engine.snapshotKnownSessions()),
              policy.isTitleAllowedForOCR(title, sid: resolved.sid)
        else { return nil }
        let groupHint = cleanWindowTitle.map { Self.hasGroupCountSuffix($0) } ?? false
        // Vision uses bottom-left coordinates. Discard sidebar and draft input before recognizing chat text.
        let area = CGRect(x: paneLeft, y: inputFloor, width: 1 - paneLeft, height: header.bodyTop - inputFloor)
        let (obs, rgba) = try runVisionOCRWithBuffer(on: image, probeGreen: true, region: area)
        return buildEvents(observations: obs, paneLeft: paneLeft, overrideTitle: rawTitle, policy: policy,
                           window: window, inputFloor: inputFloor, headerBottom: header.bodyTop,
                           rgba: rgba, groupHint: groupHint)
    }

    private static func hasGroupCountSuffix(_ title: String) -> Bool {
        let stripped = title.trimmingCharacters(in: CharacterSet(charactersIn: " □▢◯⊕⊗✕×≡⋮⋯▸▾◂▴⊞⊡🔔🔕📌···…"))
        return stripped.range(of: #"[（(]\d+[）)]$"#, options: .regularExpression) != nil
    }

    private static func isPlausibleGroupSenderLabel(
        _ txt: String,
        relLeft: Double,
        relWidth: Double,
        puncChars: CharacterSet
    ) -> Bool {
        guard relLeft <= 0.26, relWidth <= 0.50, !txt.isEmpty, txt.count <= 32 else { return false }
        guard txt.rangeOfCharacter(from: puncChars) == nil, !txt.contains("http") else { return false }
        let trimmed = txt.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("「") || trimmed.hasPrefix("『") || trimmed.hasPrefix("@所有人") {
            return false
        }
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
            return false
        }
        return true
    }

    private static func normalizeGroupSenderName(_ raw: String) -> String {
        let clean = WeChatText.singleLine(raw)
        for prefix in ["群主 ", "管理员 "] where clean.hasPrefix(prefix) {
            let rest = clean.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
            if !rest.isEmpty { return rest }
        }
        return clean
    }

    func buildEvents(
        observations: [ObsItem],
        paneLeft: Double,
        overrideTitle: String?,
        policy: ChatAmbientPolicy,
        window: UInt32,
        inputFloor: Double = 0.20,
        headerBottom: Double = 0.875,
        rgba: RGBABuffer? = nil,
        groupHint: Bool = false
    ) -> (String, [[String: Any]])? {
        let paneWidth = max(0.2, 1.0 - paneLeft)
        var headerObs: [ObsItem] = []
        var chatObs: [ObsItem] = []
        for raw in observations {
            if raw.x < paneLeft - 1e-6 || raw.x + raw.w > 1.0 + 1e-6 { continue }
            if raw.y < inputFloor - 1e-6 { continue }
            if raw.y >= headerBottom {
                headerObs.append(raw)
            } else if raw.y + raw.h <= headerBottom + 1e-6, let cleaned = raw.cleaned() {
                chatObs.append(cleaned)
            }
        }

        let selected: String?
        if let overrideTitle {
            // If visible header observations exist in the same frame, a stale override title must not win.
            if !headerObs.isEmpty {
                guard let visibleHeader = Self.leftHeaderGroup(
                    from: headerObs, paneLeft: paneLeft, paneWidth: paneWidth, maxStartRelX: 0.24
                ),
                ChatAmbientPolicy.canonicalSessionKey(for: WeChatText.sanitize(visibleHeader, as: .ocrTitle)) ==
                    ChatAmbientPolicy.canonicalSessionKey(for: WeChatText.sanitize(overrideTitle, as: .ocrTitle))
                else { return nil }
            }
            selected = overrideTitle
        } else {
            selected = Self.leftHeaderGroup(
                from: headerObs, paneLeft: paneLeft, paneWidth: paneWidth, maxStartRelX: 0.24
            )
        }
        // NEVER fall back to "微信当前窗口" — skip non-chat / blank frames cleanly!
        guard !isPaused(), let selected, !Self.chromeExact.contains(selected),
              ChatAmbientPolicy.isPlausibleChatTitle(selected) else { return nil }
        let rawTitle = WeChatText.sanitize(selected, as: .ocrTitle)
        guard let resolved = policy.resolveSession(for: rawTitle, knownSessions: engine.snapshotKnownSessions()),
              policy.isTitleAllowedForOCR(rawTitle, sid: resolved.sid) else { return nil }
        let normName = resolved.name
        let sid = resolved.sid
        engine.rememberKnownSession(sid: sid, name: resolved.policyName)
        let isGroup = groupHint || Self.hasGroupCountSuffix(rawTitle)
        let (tier, proj) = policy.resolvePrivacy(sessionID: sid, sessionName: resolved.policyName,
                                                 observedTitle: rawTitle)

        // Filter text read inside left peer avatars or right self avatars before horizontal line merging.
        if let rgba {
            var filtered: [ObsItem] = []
            filtered.reserveCapacity(chatObs.count)
            for (idx, ob) in chatObs.enumerated() {
                let obBox = CGRect(x: ob.x, y: ob.y, width: ob.w, height: ob.h)
                if rgba.isLeftGreenAvatarTile(fullBox: obBox) { continue }
                let relLeft = (ob.x - paneLeft) / paneWidth
                let relRight = (ob.x + ob.w - paneLeft) / paneWidth
                let relWidth = ob.w / paneWidth
                let midY = ob.y + ob.h * 0.5
                var isAvatarNoise = false

                if relLeft < 0.09 && relRight <= 0.16 && relWidth <= 0.09 {
                    for (j, other) in chatObs.enumerated() where j != idx {
                        let oLeft = (other.x - paneLeft) / paneWidth
                        let oMidY = other.y + other.h * 0.5
                        guard oLeft > relRight, (oLeft - relRight) <= 0.12,
                              abs(midY - oMidY) <= max(ob.h, other.h) * 1.5 else { continue }
                        let oBox = CGRect(x: other.x, y: other.y, width: other.w, height: other.h)
                        if rgba.backdropKind(fullBox: oBox, isGreen: other.isGreen) == .peerBubble,
                           rgba.hasHorizontalCanvasGap(leftBox: obBox, rightBox: oBox, isGreen: ob.isGreen && other.isGreen)
                        {
                            isAvatarNoise = true
                            break
                        }
                    }
                } else if relLeft >= 0.86 && relRight >= 0.92 && relWidth <= 0.10 {
                    for (j, other) in chatObs.enumerated() where j != idx {
                        let oRight = (other.x + other.w - paneLeft) / paneWidth
                        let oMidY = other.y + other.h * 0.5
                        guard relLeft > oRight, (relLeft - oRight) <= 0.12,
                              abs(midY - oMidY) <= max(ob.h, other.h) * 1.5 else { continue }
                        let oBox = CGRect(x: other.x, y: other.y, width: other.w, height: other.h)
                        if rgba.hasHorizontalCanvasGap(leftBox: oBox, rightBox: obBox, isGreen: other.isGreen) {
                            isAvatarNoise = true
                            break
                        }
                    }
                }
                if !isAvatarNoise {
                    filtered.append(ob)
                }
            }
            chatObs = filtered
        }

        // Cluster observations into visual rows using height-scaled vertical tolerance so tall Retina windows
        // never horizontally smash stacked lines or sender labels into message lines.
        let sortedObs = chatObs.sorted { a, b in
            let ay = a.y + a.h * 0.5
            let by = b.y + b.h * 0.5
            if abs(ay - by) > 1e-6 { return ay > by }
            return a.x < b.x
        }
        var rows: [[ObsItem]] = []
        for ob in sortedObs {
            let obMidY = ob.y + ob.h * 0.5
            if var lastRow = rows.last, let anchor = lastRow.first {
                let rowMidY = anchor.y + anchor.h * 0.5
                let rowTol = min(0.012, max(0.003, min(anchor.h, ob.h) * 0.55))
                if abs(rowMidY - obMidY) <= rowTol {
                    lastRow.append(ob)
                    rows[rows.count - 1] = lastRow
                    continue
                }
            }
            rows.append([ob])
        }

        var lines: [ObsItem] = []
        for row in rows {
            let ordered = row.sorted { $0.x < $1.x }
            var rowLines: [ObsItem] = []
            for ob in ordered {
                if var prev = rowLines.last,
                   ob.x >= prev.x + prev.w - min(prev.h, ob.h) * 0.6,
                   (ob.x - (prev.x + prev.w)) <= 0.08,
                   prev.isGreen == ob.isGreen
                {
                    let separatedGreen = prev.isGreen && (rgba?.hasHorizontalCanvasGap(
                        leftBox: CGRect(x: prev.x, y: prev.y, width: prev.w, height: prev.h),
                        rightBox: CGRect(x: ob.x, y: ob.y, width: ob.w, height: ob.h),
                        isGreen: true
                    ) ?? false)
                    if !separatedGreen {
                        prev.text = "\(prev.text) \(ob.text)".trimmingCharacters(in: .whitespaces)
                        prev.w = max(prev.w, (ob.x + ob.w) - prev.x)
                        let newMinY = min(prev.y, ob.y)
                        let newMaxY = max(prev.y + prev.h, ob.y + ob.h)
                        prev.y = newMinY
                        prev.h = newMaxY - newMinY
                        rowLines[rowLines.count - 1] = prev
                        continue
                    }
                }
                rowLines.append(ob)
            }
            lines.append(contentsOf: rowLines)
        }

        let timeRe = #"^(?:昨天|今天|前天|星期[一二三四五六日天]|周[一二三四五六日天]|\d{1,2}月\d{1,2}日)?\s*(?:上午|下午|晚上|凌晨|中午)?\s*\d{1,2}:\d{2}$"#
        let puncChars = CharacterSet(charactersIn: "。？！?!，,")

        enum EntryKind {
            case timeDivider
            case recall(actor: String, side: String)
            case content(side: String, isGreen: Bool, backdrop: RGBABuffer.BackdropKind)
        }
        struct LineEntry {
            let item: ObsItem
            let box: CGRect
            let relLeft: Double
            let relRight: Double
            let relWidth: Double
            let kind: EntryKind
        }

        var entries: [LineEntry] = []
        entries.reserveCapacity(lines.count)
        for ln in lines {
            let txt = ln.text
            guard OCRQuality.accepts(txt) else { continue }
            let marker = WeChatText.uiMarker(txt)
            if marker.hasPrefix("[草稿]") { continue }
            if Self.chromeExact.contains(marker) || Self.noiseExact.contains(marker) { continue }
            let relLeft = (ln.x - paneLeft) / paneWidth
            let relRight = (ln.x + ln.w - paneLeft) / paneWidth
            let relCenter = (relLeft + relRight) / 2.0
            let relWidth = ln.w / paneWidth
            let box = CGRect(x: ln.x, y: ln.y, width: ln.w, height: ln.h)

            if relCenter >= 0.30 && relCenter <= 0.72 && relWidth <= 0.40,
               txt.range(of: timeRe, options: .regularExpression) != nil
            {
                entries.append(LineEntry(item: ln, box: box, relLeft: relLeft, relRight: relRight,
                                         relWidth: relWidth, kind: .timeDivider))
                continue
            }
            if !ln.isGreen && relCenter >= 0.25 && relCenter <= 0.75,
               let recall = WeChatRichContext.parseRecallNotice(txt)
            {
                let recallSide = recall.actor == "self" ? "self" : "peer"
                entries.append(LineEntry(item: ln, box: box, relLeft: relLeft, relRight: relRight,
                                         relWidth: relWidth, kind: .recall(actor: recall.actor, side: recallSide)))
                continue
            }
            let isSelfGreen = ln.isGreen && (rgba != nil || relRight > 0.25)
            let backdrop = rgba?.backdropKind(fullBox: box, isGreen: isSelfGreen) ?? (isSelfGreen ? .green : .unknown)
            let rightAligned = backdrop != .canvas && relRight >= 0.76 && relLeft >= 0.24 && relLeft > (1.0 - relRight) + 0.08
            let side = (isSelfGreen || rightAligned) ? "self" : "peer"
            entries.append(LineEntry(item: ln, box: box, relLeft: relLeft, relRight: relRight,
                                     relWidth: relWidth, kind: .content(side: side, isGreen: isSelfGreen, backdrop: backdrop)))
        }

        let hasDistinctPeerBubbles = rgba != nil && entries.contains {
            if case .content(let side, _, let backdrop) = $0.kind {
                return side == "peer" && backdrop == .peerBubble
            }
            return false
        }

        struct Bubble {
            var side: String
            var senderLabel: String?
            var lines: [String]
            var yBottom: Double
            var lastBox: CGRect
            var firstRelLeft: Double
            var isGreen: Bool
            var maxRelWidth: Double
            var recalled: Bool = false
            var recallActor: String? = nil
        }
        var bubbles: [Bubble] = []
        var attachedSender: String? = nil
        var sawTimeDivider = false

        for i in 0..<entries.count {
            let entry = entries[i]
            let ln = entry.item
            switch entry.kind {
            case .timeDivider:
                sawTimeDivider = true
                attachedSender = nil
                continue

            case .recall(let actor, let recallSide):
                attachedSender = nil
                bubbles.append(Bubble(
                    side: recallSide,
                    senderLabel: actor == "self" ? nil : actor,
                    lines: [ln.text],
                    yBottom: ln.y,
                    lastBox: entry.box,
                    firstRelLeft: entry.relLeft,
                    isGreen: false,
                    maxRelWidth: entry.relWidth,
                    recalled: true,
                    recallActor: actor
                ))
                continue

            case .content(let rawSide, let isSelfGreen, let backdrop):
                let yTop = ln.y + ln.h

                // Group sender attribution with 1-step lookahead so sender labels never dangle across self bubbles or media.
                if isGroup && rawSide == "peer" {
                    let plausibleLabel = Self.isPlausibleGroupSenderLabel(
                        ln.text, relLeft: entry.relLeft, relWidth: entry.relWidth, puncChars: puncChars
                    )
                    if hasDistinctPeerBubbles {
                        if backdrop == .canvas && plausibleLabel {
                            if i + 1 < entries.count,
                               case .content(let nextSide, _, let nextBackdrop) = entries[i + 1].kind,
                               nextSide == "peer", nextBackdrop == .peerBubble
                            {
                                let next = entries[i + 1]
                                let gapBelow = ln.y - (next.item.y + next.item.h)
                                let maxLabelGap = min(0.08, max(0.025, max(ln.h, next.item.h) * 3.0))
                                if gapBelow >= -0.004 && gapBelow <= maxLabelGap
                                    && abs(entry.relLeft - next.relLeft) <= 0.10
                                {
                                    attachedSender = Self.normalizeGroupSenderName(ln.text)
                                    continue
                                }
                            }
                            // Orphaned on-canvas sender label (e.g. above a photo/sticker): drop cleanly.
                            attachedSender = nil
                            continue
                        }
                    } else if attachedSender == nil && plausibleLabel && i + 1 < entries.count,
                              case .content(let nextSide, _, _) = entries[i + 1].kind,
                              nextSide == "peer"
                    {
                        let next = entries[i + 1]
                        let gapBelow = ln.y - (next.item.y + next.item.h)
                        let maxLabelGap = min(0.06, max(0.022, max(ln.h, next.item.h) * 2.8))
                        if gapBelow >= -0.004 && gapBelow <= maxLabelGap
                            && abs(entry.relLeft - next.relLeft) <= 0.08
                        {
                            let gapAbove = bubbles.last.map { $0.yBottom - yTop } ?? Double.infinity
                            let separatedFromPrev = bubbles.isEmpty
                                || bubbles.last!.side != "peer"
                                || gapAbove > max(0.022, ln.h * 1.7)
                                || (gapAbove > gapBelow * 1.35 && ln.h < next.item.h * 0.95)
                                || (ln.h < next.item.h * 0.88 && gapAbove > max(0.012, ln.h * 1.1))
                            let looksLikeUnlabelledPeerSequence = bubbles.last?.side == "peer"
                                && bubbles.last?.senderLabel == nil
                                && gapAbove <= gapBelow * 1.2
                                && ln.h >= next.item.h * 0.92
                            if separatedFromPrev && !looksLikeUnlabelledPeerSequence {
                                attachedSender = Self.normalizeGroupSenderName(ln.text)
                                continue
                            }
                        }
                    }
                }

                let maxGap = max(0.026, ln.h * 1.65)
                var effectiveSide = rawSide
                // Preserve a short left-aligned trailing line inside a non-green multi-line self bubble when rgba is absent.
                if effectiveSide == "peer", attachedSender == nil,
                   let prev = bubbles.last, !prev.recalled, prev.side == "self",
                   prev.isGreen == isSelfGreen, prev.firstRelLeft >= 0.22,
                   abs(entry.relLeft - prev.firstRelLeft) <= 0.035,
                   (prev.yBottom - yTop) >= 0.0, (prev.yBottom - yTop) <= maxGap,
                   !(rgba?.hasBubbleGap(prevBox: prev.lastBox, nextBox: entry.box, isGreen: isSelfGreen) ?? false)
                {
                    effectiveSide = "self"
                }

                if var prev = bubbles.last, !prev.recalled, prev.side == effectiveSide, prev.isGreen == isSelfGreen,
                   attachedSender == nil, (prev.yBottom - yTop) >= 0.0, (prev.yBottom - yTop) <= maxGap,
                   !(rgba?.hasBubbleGap(prevBox: prev.lastBox, nextBox: entry.box, isGreen: isSelfGreen) ?? false)
                {
                    prev.lines.append(ln.text)
                    prev.yBottom = min(prev.yBottom, ln.y)
                    prev.lastBox = entry.box
                    prev.maxRelWidth = max(prev.maxRelWidth, entry.relWidth)
                    bubbles[bubbles.count - 1] = prev
                } else {
                    let senderLbl = effectiveSide == "peer" ? attachedSender : nil
                    attachedSender = nil
                    bubbles.append(Bubble(
                        side: effectiveSide,
                        senderLabel: senderLbl,
                        lines: [ln.text],
                        yBottom: ln.y,
                        lastBox: entry.box,
                        firstRelLeft: entry.relLeft,
                        isGreen: isSelfGreen,
                        maxRelWidth: entry.relWidth
                    ))
                }
            }
        }

        // Chat-pane sanity guard: skip obvious full-width non-chat pages (articles/settings) with 0 green bubbles & 0 time dividers
        if bubbles.isEmpty { return nil }
        let greenCount = bubbles.filter { $0.isGreen }.count
        let selfCount = bubbles.filter { $0.side == "self" }.count
        if greenCount == 0 && !sawTimeDivider && selfCount == 0 && bubbles.count >= 4 {
            let avgRelW = bubbles.reduce(0.0) { $0 + $1.maxRelWidth } / Double(bubbles.count)
            if avgRelW > 0.65 {
                return nil
            }
        }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd"
        df.timeZone = TimeZone(secondsFromGMT: 0)
        let dayStr = df.string(from: Date())
        let sample = stateLock.withLock {
            continuity.token(window: window, sid: sid, now: ProcessInfo.processInfo.systemUptime)
        }
        let epHash = EngineManager.sha256Prefix("wechat:\(sid):\(dayStr):\(sample)", length: 14)
        let threadID = "wx_thr_\(sid)_\(dayStr)"
        var occurrences: [String: Int] = [:]
        let devID = EngineManager.defaultDeviceID()

        var events: [[String: Any]] = []
        var prevSourceID: String? = nil
        for (idx, b) in bubbles.enumerated() {
            let body = b.lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !Self.noiseExact.contains(body), OCRQuality.accepts(body),
                  !WeChatText.containsAccessCode(body) else { continue }
            let actor = b.recalled
                ? (b.recallActor ?? (b.side == "self" ? "self" : normName))
                : (b.side == "self" ? "self" : (b.senderLabel ?? (isGroup ? "peer" : normName)))
            let sender = isGroup && b.side != "self" ? "|\(actor)" : ""
            let key = "wx_vis|\(sid)|\(dayStr)|\(b.side)|\(EngineManager.normalizeMessageForDedup(body))\(sender)"
            let occurrence = occurrences[key, default: 0]
            occurrences[key] = occurrence + 1
            let fp = EngineManager.sha256Prefix(occurrence == 0 ? key : "\(key)|#\(occurrence)", length: 20)
            let sourceID = "wechat:\(sid):ocr:\(fp)"
            let tStart = nowMs + Int64(idx + 1)
            let evTitle = "\(normName) · \(actor)"
            var content: [String: Any] = ["title": evTitle, "text": body]
            if let r = body.range(of: #"https?://[^\s<>\"'`()\[\]{}\u4e00-\u9fff]+"#, options: .regularExpression) {
                content["url"] = String(body[r]).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?)'\"`"))
            }

            var ctx: [String: Any] = [
                "platform": "wechat",
                "session_id": sid,
                "session_name": normName,
                "thread_id": threadID,
                "message_seq": idx,
                "is_group": isGroup,
                "bubble_side": b.side,
                "visible_occurrence": occurrence,
                "green_bubble_detected": b.isGreen,
                "recalled": b.recalled,
                "message_state": b.recalled ? "recalled" : "active",
                "evidence_type": "visible_screen",
                "capture_mode": "apple_vision_ocr_native_app",
            ]
            if let prevSourceID { ctx["previous_source_id"] = prevSourceID }
            if let recallActor = b.recallActor { ctx["recall_actor"] = recallActor }

            var hashExtra: [String: String] = [
                "sid": sid,
                "actor": actor,
                "recalled": b.recalled ? "1" : "0",
            ]
            if !b.recalled {
                if let quote = WeChatRichContext.parseQuotedReply(body) {
                    ctx["is_reply"] = true
                    ctx["reply_to_sender"] = quote.sender
                    ctx["reply_to_preview"] = quote.preview
                    ctx["reply_to_hash"] = quote.previewHash
                    hashExtra["reply_hash"] = quote.previewHash
                }
                let attachments = WeChatRichContext.extractAttachmentMetadata(body)
                if !attachments.isEmpty {
                    ctx["attachments"] = attachments.map { $0.toDict() }
                    hashExtra["attachments"] = attachments.map { $0.name }.joined(separator: ",")
                }
                let (stage, deadlines) = WeChatRichContext.extractCommitmentSignals(body)
                if let stage { ctx["commitment_stage"] = stage }
                if !deadlines.isEmpty { ctx["deadline_hints"] = deadlines }
            }

            let contentHash = EngineManager.computeContentHash(title: evTitle, text: body, extra: hashExtra)
            var ev: [String: Any] = [
                "source": "wechat",
                "kind": "visible_message",
                "t_start": tStart,
                "t_end": tStart,
                "actor": actor,
                "device_id": devID,
                "episode_id": "ep_chat_\(epHash)",
                "content": content,
                "context": ctx,
                "provenance": [
                    "connector": "wechat-vision-ocr",
                    "source_id": sourceID,
                    "content_hash": contentHash,
                    "locator": "wechat://vision-ocr/\(sid)#\(fp)",
                ],
                "privacy": [
                    "tier": tier,
                    "locked": tier != "shareable",
                    "pii_tags": tier == "local_only" ? ["unlisted_im_chat"] : [],
                ],
            ]
            if let p = proj { ev["project"] = p }
            events.append(ev)
            prevSourceID = sourceID
        }
        return events.isEmpty ? nil : (normName, events)
    }

    // MARK: - Dedicated Non-Chat Surface Parsers (Moments / Official Account Articles / Favorites / Channels / MiniProgram)

    func mergeHorizontalLines(_ rawObs: [ObsItem]) -> [ObsItem] {
        let sorted = rawObs.sorted { (-($0.y * 1000).rounded(), $0.x) < (-($1.y * 1000).rounded(), $1.x) }
        var lines: [ObsItem] = []
        for ob in sorted {
            if var prev = lines.last,
               abs(prev.y - ob.y) <= 0.012,
               ob.x >= prev.x,
               (ob.x - (prev.x + prev.w)) <= 0.09
            {
                prev.text = "\(prev.text) \(ob.text)".trimmingCharacters(in: .whitespaces)
                prev.w = max(prev.w, (ob.x + ob.w) - prev.x)
                prev.h = max(prev.h, ob.h)
                lines[lines.count - 1] = prev
            } else {
                lines.append(ob)
            }
        }
        return lines.filter { OCRQuality.accepts($0.text) }
    }
}
