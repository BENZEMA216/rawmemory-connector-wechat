import CoreGraphics
import Foundation

extension NativeWeChatOCRSensor {
    func recognizeChat(_ image: CGImage, paneLeft: Double, inputFloor: Double, window: UInt32,
                       windowTitle: String?, policy: ChatAmbientPolicy,
                       header: ChatHeader? = nil) throws -> (String, [[String: Any]])? {
        try readChat(image, paneLeft: paneLeft, inputFloor: inputFloor, window: window,
                     windowTitle: windowTitle, policy: policy, header: header)?.batch
    }

    func readChat(_ image: CGImage, paneLeft: Double, inputFloor: Double, window: UInt32,
                  windowTitle: String?, policy: ChatAmbientPolicy, header: ChatHeader?,
                  pendingEpisode: String? = nil) throws -> VisibleChat? {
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
        let groupHint = cleanWindowTitle.map { ChatAmbientPolicy.chatTitle($0).hasCount } ?? false
        // Vision uses bottom-left coordinates. Discard sidebar and draft input before recognizing chat text.
        let area = CGRect(x: paneLeft, y: inputFloor, width: 1 - paneLeft, height: header.bodyTop - inputFloor)
        let (original, rgba) = try runVisionOCRWithBuffer(on: image, probeGreen: true, region: area)
        var obs = original
        if obs.isEmpty, let rgba { obs = try retryWideBody(rgba) }
        return visibleChat(observations: obs, paneLeft: paneLeft, overrideTitle: rawTitle, policy: policy,
                           window: window, inputFloor: inputFloor, headerBottom: header.bodyTop,
                           rgba: rgba, groupHint: groupHint,
                           unconfirmedSeparator: header.inferredSeparator && cleanWindowTitle == nil,
                           pendingEpisode: pendingEpisode)
    }

    /// Vision can downsample 5K/6K windows until even a sharp label vanishes. On
    /// an empty first pass, retry only the already-approved body in two tiles.
    /// Keep complete lines, assign the overlap by midpoint, and sample color on
    /// the full body so a green avatar in a tile can never become a self bubble.
    private func retryWideBody(_ body: RGBABuffer) throws -> [ObsItem] {
        // Even a 900-point message pane can downsample small text out of
        // Vision's first pass. Only split an otherwise empty observation.
        guard body.width >= 1800 else { return [] }
        let margin = 160 / Double(body.width)
        var result: [ObsItem] = []
        for left in [true, false] {
            guard !isPaused(), !Task.isCancelled else { return [] }
            let tile = CGRect(x: left ? 0 : 0.5 - margin, y: 0, width: 0.5 + margin, height: 1)
            for var line in try runVisionOCR(on: body.image, probeGreen: false, region: tile) {
                let box = CGRect(x: line.x, y: line.y, width: line.w, height: line.h)
                guard (box.midX < 0.5) == left,
                      left ? box.maxX < 0.5 + margin / 2 : box.minX > 0.5 - margin / 2
                else { continue }
                line.isGreen = body.isGreenBubble(bbox: box)
                line.x = body.area.minX + box.minX * body.area.width
                line.y = body.area.minY + box.minY * body.area.height
                line.w *= body.area.width
                line.h *= body.area.height
                result.append(line)
            }
        }
        return result
    }

    private static let groupRoleBadges: Set<String> = ["群主", "管理员"]

    private static func looksLikeQuotedLine(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("「") || trimmed.hasPrefix("『") { return true }
        if trimmed.range(of: #"^(?:引用|回复|回覆)[:：\s]+"#, options: .regularExpression) != nil { return true }
        if trimmed.range(of: #"(?i)^reply(?:ing)?\s+to\b"#, options: .regularExpression) != nil { return true }
        if let colon = trimmed.firstIndex(where: { $0 == ":" || $0 == "：" }) {
            let head = trimmed[..<colon].trimmingCharacters(in: .whitespaces)
            let tail = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !head.isEmpty && !tail.isEmpty && !head.lowercased().hasPrefix("http") && !tail.hasPrefix("//") {
                return true
            }
        }
        return false
    }

    private static func isGroupSystemNotice(_ raw: String) -> Bool {
        let clean = WeChatText.singleLine(raw)
        guard !clean.isEmpty, clean.count <= 96 else { return false }
        let zhCues = [
            "加入了群聊", "移出了群聊", "退出群聊", "修改群名为", "成为了新群主",
            "开启了群聊邀请确认", "关闭了群聊邀请确认", "以上为历史消息", "以上是打招呼的内容",
        ]
        if zhCues.contains(where: { clean.contains($0) }) { return true }
        if clean.contains("拍了拍") && (clean.hasPrefix("你拍了拍") || clean.contains("拍了拍\"") || clean.contains("拍了拍“") || clean.hasSuffix("拍了拍你")) {
            return true
        }
        let lower = clean.lowercased()
        if lower.contains("to the group chat") || lower.contains("joined the group chat")
            || lower.contains("changed the group name to") || lower.hasPrefix("you tickled ")
        {
            return true
        }
        return false
    }

    private static func isPlausibleGroupSenderLabel(
        _ txt: String,
        relLeft: Double,
        relWidth: Double,
        onCanvas: Bool,
        puncChars: CharacterSet
    ) -> Bool {
        let maxRelLeft = onCanvas ? 0.36 : 0.26
        let maxRelWidth = onCanvas ? 0.80 : 0.50
        let maxChars = onCanvas ? 64 : 32
        let trimmed = txt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard relLeft <= maxRelLeft, relWidth <= maxRelWidth, !trimmed.isEmpty, trimmed.count <= maxChars else {
            return false
        }
        guard !trimmed.lowercased().contains("http"), !trimmed.hasPrefix("@所有人") else { return false }
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") { return false }
        if looksLikeQuotedLine(trimmed) || isGroupSystemNotice(trimmed) { return false }
        if !onCanvas && trimmed.rangeOfCharacter(from: puncChars) != nil { return false }
        let hasReadableToken = trimmed.unicodeScalars.contains {
            CharacterSet.alphanumerics.contains($0)
                || ($0.value >= 0x4E00 && $0.value <= 0x9FFF)
                || (0x1F300...0x1FAFF).contains($0.value)
        }
        return hasReadableToken
    }

    /// Strip leading/trailing distinct-space group role badges ("群主" / "管理员") stably and
    /// return `nil` when the resulting identity is empty or a reserved sentinel ("self" / "peer").
    private static func normalizeGroupSenderLabel(_ raw: String) -> String? {
        var clean = WeChatText.singleLine(raw)
        var changed = true
        while changed {
            changed = false
            for badge in ["群主", "管理员"] {
                let prefix = badge + " "
                if clean.hasPrefix(prefix) {
                    let rest = String(clean.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                    if !rest.isEmpty {
                        clean = rest
                        changed = true
                    }
                }
                let suffix = " " + badge
                if clean.hasSuffix(suffix) {
                    let rest = String(clean.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
                    if !rest.isEmpty {
                        clean = rest
                        changed = true
                    }
                }
            }
        }
        guard !groupRoleBadges.contains(clean), WeChatText.incomingActor(clean) != "peer" else { return nil }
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
        groupHint: Bool = false,
        unconfirmedSeparator: Bool = false
    ) -> (String, [[String: Any]])? {
        visibleChat(observations: observations, paneLeft: paneLeft, overrideTitle: overrideTitle,
                    policy: policy, window: window, inputFloor: inputFloor, headerBottom: headerBottom,
                    rgba: rgba, groupHint: groupHint, unconfirmedSeparator: unconfirmedSeparator,
                    pendingEpisode: nil)?.batch
    }

    private func visibleChat(
        observations: [ObsItem], paneLeft: Double, overrideTitle: String?, policy: ChatAmbientPolicy,
        window: UInt32, inputFloor: Double, headerBottom: Double, rgba: RGBABuffer?,
        groupHint: Bool, unconfirmedSeparator: Bool, pendingEpisode: String?
    ) -> VisibleChat? {
        let paneWidth = max(0.2, 1.0 - paneLeft)
        var headerObs: [ObsItem] = []
        var rawBodyObs: [ObsItem] = []
        for raw in observations {
            if raw.x < paneLeft - 1e-6 || raw.x + raw.w > 1.0 + 1e-6 { continue }
            if raw.y < inputFloor - 1e-6 { continue }
            if raw.y >= headerBottom {
                headerObs.append(raw)
            } else if raw.y + raw.h <= headerBottom + 1e-6 {
                rawBodyObs.append(raw)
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
        if pendingEpisode == nil { engine.rememberKnownSession(sid: sid, name: resolved.policyName) }
        let groupFromTitle = groupHint || ChatAmbientPolicy.chatTitle(rawTitle).hasCount
        let (requested, proj) = policy.resolvePrivacy(sessionID: sid, sessionName: resolved.policyName,
                                                      observedTitle: rawTitle)
        // A generic caption cannot disambiguate visually similar dots.
        // Preserve any existing redaction. Do not infer a grant from pixels.
        let tier = unconfirmedSeparator && requested == "shareable" ? "local_only" : requested

        var chatObs: [ObsItem] = []
        chatObs.reserveCapacity(rawBodyObs.count)
        for raw in rawBodyObs {
            // A word printed vertically inside a photo can look like a
            // separate incoming message. Use pixel dimensions, not the
            // normalized aspect of a wide or tall window. Keep short replies.
            if let rgba, raw.text.count >= 3, !raw.text.contains(where: \.isNewline) {
                let width = raw.w * Double(rgba.width) / rgba.area.width
                let height = raw.h * Double(rgba.height) / rgba.area.height
                if width < height * 0.55 { continue }
            }
            if let cleaned = raw.cleaned() {
                chatObs.append(cleaned)
            } else if groupFromTitle, let rgba, !raw.isGreen, raw.confidence >= 0.30 {
                // Vision often quantizes small faint 1-3 char gray group labels to 0.30 confidence.
                // Retain only when pixel-verified on canvas and never allow emission as message text.
                let sanitized = WeChatText.sanitize(raw.text, as: .ocr)
                let hasNameChar = sanitized.unicodeScalars.contains {
                    CharacterSet.letters.contains($0) || ($0.value >= 0x4E00 && $0.value <= 0x9FFF)
                }
                guard !sanitized.isEmpty, hasNameChar, OCRQuality.accepts(sanitized) else { continue }
                let box = CGRect(x: raw.x, y: raw.y, width: raw.w, height: raw.h)
                guard Self.classifyLineSurface(box: box, isGreen: false, rgba: rgba) == .canvas else { continue }
                var candidate = raw
                candidate.text = sanitized
                candidate.labelOnly = true
                chatObs.append(candidate)
            }
        }

        var avatars: [AvatarSample] = []
        // Filter text read inside left peer avatars or right self avatars before horizontal line merging.
        if let rgba {
            let obsSurfaces: [LineSurface] = chatObs.map { ob in
                Self.classifyLineSurface(box: CGRect(x: ob.x, y: ob.y, width: ob.w, height: ob.h), isGreen: ob.isGreen, rgba: rgba)
            }
            // A tile can look like a large one-letter nickname on a light canvas.
            // Verify the actual tile before letting OCR fragments join the label.
            let possibleCaptions = obsSurfaces.lazy.filter { $0 == .canvas }.prefix(2).count
            if (groupFromTitle || possibleCaptions == 2) && tier != "redacted" && !unconfirmedSeparator {
                for i in chatObs.indices.lazy.filter({ obsSurfaces[$0].isPeerBubble }).prefix(24) {
                    let ob = chatObs[i]
                    let box = CGRect(x: ob.x, y: ob.y, width: ob.w, height: ob.h)
                    if let sample = Self.peerAvatarSample(in: rgba, paneLeft: paneLeft, firstLine: box) {
                        avatars.append(sample)
                    }
                }
            }
            var labelRetries = 3
            var filtered: [ObsItem] = []
            filtered.reserveCapacity(chatObs.count)
            for (idx, ob) in chatObs.enumerated() {
                let obBox = CGRect(x: ob.x, y: ob.y, width: ob.w, height: ob.h)
                if let sample = avatars.first(where: {
                    let overlap = $0.bounds.intersection(obBox)
                    return !overlap.isEmpty && overlap.height >= 0.5 * ob.h
                        && overlap.width >= 0.5 * min($0.bounds.width, ob.w)
                }) {
                    // Vision can return one long line joining avatar art and
                    // the name. Never split the string by guessing its prefix.
                    if !ob.isGreen, let name = readBesideAvatar(obBox, sample, rgba, &labelRetries) {
                        filtered.append(name)
                    }
                    continue
                }
                if rgba.isLeftGreenAvatarTile(fullBox: obBox) { continue }
                let relLeft = (ob.x - paneLeft) / paneWidth
                let relRight = (ob.x + ob.w - paneLeft) / paneWidth
                let relWidth = ob.w / paneWidth
                let midY = ob.y + ob.h * 0.5
                var isAvatarNoise = false

                if relLeft < 0.12 && relRight <= 0.21 && relWidth <= 0.11 {
                    let obSurface = obsSurfaces[idx]
                    let hasAlignedPeerBubbleBelow = chatObs.enumerated().contains { j, other in
                        guard j != idx, obsSurfaces[j].isPeerBubble else { return false }
                        let oLeft = (other.x - paneLeft) / paneWidth
                        let oRight = (other.x + other.w - paneLeft) / paneWidth
                        let gapBelow = ob.y - (other.y + other.h)
                        return gapBelow >= -0.004 && gapBelow <= max(0.05, max(ob.h, other.h) * 3.2)
                            && oLeft <= relRight + 0.01 && oRight >= relLeft
                    }
                    if obSurface != .canvas && !hasAlignedPeerBubbleBelow {
                        for (j, other) in chatObs.enumerated() where j != idx {
                            let oLeft = (other.x - paneLeft) / paneWidth
                            let oMidY = other.y + other.h * 0.5
                            guard oLeft > relRight, (oLeft - relRight) <= 0.15 else { continue }
                            if groupFromTitle && Self.groupRoleBadges.contains(other.text) { continue }
                            let oBox = CGRect(x: other.x, y: other.y, width: other.w, height: other.h)
                            let oSurface = obsSurfaces[j]
                            let matchesPeerBubble = oSurface.isPeerBubble
                                && abs(midY - oMidY) <= max(ob.h, other.h) * 2.0
                            let matchesGroupLabel = groupFromTitle
                                && oSurface == .canvas && abs(midY - oMidY) <= max(ob.h, other.h) * 1.5
                            if (matchesPeerBubble || matchesGroupLabel),
                               rgba.hasHorizontalCanvasGap(leftBox: obBox, rightBox: oBox, isGreen: ob.isGreen && other.isGreen)
                            {
                                isAvatarNoise = true
                                break
                            }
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
                let baseTol = min(0.012, max(0.003, min(anchor.h, ob.h) * 0.55))
                let isAdjacentRoleBadge = groupFromTitle
                    && !ob.isGreen && !anchor.isGreen
                    && (Self.groupRoleBadges.contains(ob.text) || Self.groupRoleBadges.contains(anchor.text))
                    && (ob.x >= anchor.x + anchor.w - 0.01 || anchor.x >= ob.x + ob.w - 0.01)
                    && max(ob.x - (anchor.x + anchor.w), anchor.x - (ob.x + ob.w)) <= 0.08
                let rowTol = isAdjacentRoleBadge ? min(0.015, max(baseTol, max(anchor.h, ob.h) * 1.15)) : baseTol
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
                        prev.confidence = min(prev.confidence, ob.confidence)
                        prev.labelOnly = prev.labelOnly || ob.labelOnly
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
            case systemNotice
            case recall(actor: String, side: String)
            case content(side: String, isGreen: Bool, surface: LineSurface, labelOnly: Bool)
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
            if WeChatText.isDraftMarker(marker) { continue }
            if Self.chromeExact.contains(marker) || Self.noiseExact.contains(marker) { continue }
            let relLeft = (ln.x - paneLeft) / paneWidth
            let relRight = (ln.x + ln.w - paneLeft) / paneWidth
            let relCenter = (relLeft + relRight) / 2.0
            let relWidth = ln.w / paneWidth
            let box = CGRect(x: ln.x, y: ln.y, width: ln.w, height: ln.h)

            let isSelfGreen = ln.isGreen && (rgba != nil || relRight > 0.25)
            let surface: LineSurface = rgba.map { Self.classifyLineSurface(box: box, isGreen: isSelfGreen, rgba: $0) }
                ?? (isSelfGreen ? .greenSelf : .unknown)
            // A bubble can quote system text. Only the canvas carries real notices.
            let canBeSystem = !ln.isGreen && (rgba == nil || surface == .canvas)
            if canBeSystem, relCenter >= 0.30 && relCenter <= 0.72 && relWidth <= 0.40,
               txt.range(of: timeRe, options: .regularExpression) != nil
            {
                entries.append(LineEntry(item: ln, box: box, relLeft: relLeft, relRight: relRight,
                                         relWidth: relWidth, kind: .timeDivider))
                continue
            }
            if canBeSystem, relCenter >= 0.25 && relCenter <= 0.75,
               let recall = WeChatRichContext.parseRecallNotice(txt)
            {
                let recallSide = recall.actor == "self" ? "self" : "peer"
                entries.append(LineEntry(item: ln, box: box, relLeft: relLeft, relRight: relRight,
                                         relWidth: relWidth, kind: .recall(actor: recall.actor, side: recallSide)))
                continue
            }
            if groupFromTitle && !isSelfGreen && relCenter >= 0.25 && relCenter <= 0.75
                && (rgba == nil ? relLeft >= 0.15 : surface == .canvas)
                && Self.isGroupSystemNotice(txt)
            {
                entries.append(LineEntry(item: ln, box: box, relLeft: relLeft, relRight: relRight,
                                         relWidth: relWidth, kind: .systemNotice))
                continue
            }
            let minRightAlignedLeft = rgba != nil ? 0.36 : 0.24
            let rightAligned = surface != .canvas
                && relRight >= 0.76
                && relLeft >= minRightAlignedLeft
                && relLeft > (1.0 - relRight) + 0.08
            let side = (isSelfGreen || rightAligned) ? "self" : "peer"
            entries.append(LineEntry(item: ln, box: box, relLeft: relLeft, relRight: relRight,
                                     relWidth: relWidth, kind: .content(side: side, isGreen: isSelfGreen, surface: surface, labelOnly: ln.labelOnly)))
        }

        let hasDistinctPeerBubbles = rgba != nil && entries.contains {
            if case .content(let side, _, let surface, let labelOnly) = $0.kind {
                return side == "peer" && surface.isPeerBubble && !labelOnly
            }
            return false
        }

        // An on-canvas label belongs only to the next incoming bubble in this frame.
        // Use the same proximity and media checks for attribution and missing counts.
        func followingBubble(at index: Int) -> LineEntry? {
            guard let rgba, index + 1 < entries.count else { return nil }
            let label = entries[index], next = entries[index + 1]
            guard case .content("peer", _, .peerBubble(let fill), false) = next.kind else { return nil }
            let gap = label.box.minY - next.box.maxY
            let gapLimit = min(0.085, max(0.015, max(label.item.h, next.item.h) * 3.2))
            guard gap >= -0.004, gap <= gapLimit, abs(label.relLeft - next.relLeft) <= 0.12,
                  !Self.hasInterveningNonCanvasObject(
                    labelBox: label.box, bubbleBox: next.box, bubbleFillLuma: fill, rgba: rgba
                  ) else { return nil }
            return next
        }

        func standaloneBadge(at index: Int, surface: LineSurface) -> Bool {
            let line = entries[index]
            guard Self.groupRoleBadges.contains(line.item.text), let next = followingBubble(at: index),
                  case .content(_, _, .peerBubble(let messageFill), _) = next.kind else { return false }
            switch surface {
            case .canvas, .unknown:
                return true
            case .peerBubble(let fill), .quotePill(let fill):
                // A neutral badge can look like a dark message. It must be a
                // smaller caption with a different backing from the text below.
                return abs(fill - messageFill) >= 8 && line.item.h < next.item.h
                    && line.box.minY - next.box.maxY <= next.item.h * 1.5
            case .greenSelf:
                return false
            }
        }

        // When Vision drops the member count, require two different, smaller names
        // above separate peer bubbles. A lone caption or a short message cannot
        // change chat type. Never use a previous window or alter the session key.
        func hasVisibleGroup() -> Bool {
            guard hasDistinctPeerBubbles, entries.count >= 4 else { return false }
            var firstName: String?
            for (i, line) in entries.enumerated() {
                guard case .content("peer", false, .canvas, false) = line.kind,
                      line.item.confidence >= 0.50, line.relLeft < 0.23,
                      let next = followingBubble(at: i),
                      line.item.h < next.item.h * 0.94,
                      abs(line.relLeft - next.relLeft) < 0.055,
                      line.item.text.range(of: timeRe, options: .regularExpression) == nil,
                      Self.isPlausibleGroupSenderLabel(
                        line.item.text, relLeft: line.relLeft, relWidth: line.relWidth,
                        onCanvas: true, puncChars: puncChars
                      ), let name = Self.normalizeGroupSenderLabel(line.item.text) else { continue }
                let key = WeChatText.uiMarker(name).precomposedStringWithCompatibilityMapping
                    .lowercased().filter { $0.isLetter || $0.isNumber }
                guard !key.isEmpty else { continue }
                // OCR can duplicate a stroke or substitute a glyph in a repeated
                // caption. Do not use this difference to infer a second person.
                if let firstName {
                    if key.difference(from: firstName).count > 2 { return true }
                } else {
                    firstName = key
                }
            }
            return false
        }
        let isGroup = groupFromTitle || hasVisibleGroup()

        enum PendingSender: Equatable {
            case none
            case anonymousPeer
            case named(String)
        }

        struct Bubble {
            var side: String
            var senderLabel: String?
            var lines: [String]
            let firstBox: CGRect
            let mayTrack: Bool
            var yBottom: Double
            var lastBox: CGRect
            var firstRelLeft: Double
            var lastRelRight: Double
            var isGreen: Bool
            var surface: LineSurface
            var quoteSurface: LineSurface?
            var hasQuotePill: Bool { quoteSurface != nil }
            var maxRelWidth: Double
            var recalled: Bool = false
            var recallActor: String? = nil
        }
        var bubbles: [Bubble] = []
        var pendingSender: PendingSender = .none
        var sawTimeDivider = false
        var senderCheckBudget = 6

        for i in 0..<entries.count {
            let entry = entries[i]
            let ln = entry.item
            switch entry.kind {
            case .timeDivider:
                sawTimeDivider = true
                pendingSender = .none
                continue

            case .systemNotice:
                pendingSender = .none
                continue

            case .recall(let actor, let recallSide):
                pendingSender = .none
                bubbles.append(Bubble(
                    side: recallSide,
                    senderLabel: actor == "self" ? nil : actor,
                    lines: [ln.text],
                    firstBox: entry.box,
                    mayTrack: false,
                    yBottom: ln.y,
                    lastBox: entry.box,
                    firstRelLeft: entry.relLeft,
                    lastRelRight: entry.relRight,
                    isGreen: false,
                    surface: .canvas,
                    maxRelWidth: entry.relWidth,
                    recalled: true,
                    recallActor: actor
                ))
                continue

            case .content(let rawSide, let isSelfGreen, let surface, let labelOnly):
                let yTop = ln.y + ln.h

                // Group sender attribution with 1-step lookahead so sender labels never dangle across self bubbles or media.
                if isGroup && rawSide == "peer" {
                    let onCanvas = hasDistinctPeerBubbles && surface == .canvas
                    let plausibleLabel = Self.isPlausibleGroupSenderLabel(
                        ln.text, relLeft: entry.relLeft, relWidth: entry.relWidth,
                        onCanvas: onCanvas, puncChars: puncChars
                    )
                    if hasDistinctPeerBubbles {
                        if standaloneBadge(at: i, surface: surface) {
                            pendingSender = .anonymousPeer
                            continue
                        }
                        if surface == .canvas && plausibleLabel {
                            if followingBubble(at: i) != nil {
                                if let rgba, let label = checkSenderLabel(ln, in: rgba, budget: &senderCheckBudget),
                                   let cleanedName = Self.normalizeGroupSenderLabel(label) {
                                    pendingSender = .named(cleanedName)
                                } else {
                                    pendingSender = .anonymousPeer
                                }
                                continue
                            }
                            // Orphaned on-canvas sender label (e.g. above a photo/sticker): drop cleanly.
                            pendingSender = .none
                            continue
                        }
                    } else if pendingSender == .none && !labelOnly && plausibleLabel && i + 1 < entries.count,
                              case .content(let nextSide, _, _, let nextLabelOnly) = entries[i + 1].kind,
                              nextSide == "peer", !nextLabelOnly
                    {
                        let next = entries[i + 1]
                        let gapBelow = ln.y - (next.item.y + next.item.h)
                        let maxLabelGap = min(0.06, max(0.022, max(ln.h, next.item.h) * 2.8))
                        if gapBelow >= -0.004 && gapBelow <= maxLabelGap
                            && abs(entry.relLeft - next.relLeft) <= 0.08
                        {
                            let smallerFont = ln.h < next.item.h * 0.92
                            let gapAbove = bubbles.last.map { $0.yBottom - yTop } ?? Double.infinity
                            let nextNextGap: Double? = {
                                guard i + 2 < entries.count,
                                      case .content(let nnSide, _, _, _) = entries[i + 2].kind,
                                      nnSide == "peer" else { return nil }
                                return next.item.y - (entries[i + 2].item.y + entries[i + 2].item.h)
                            }()
                            let separatedFromPrev = bubbles.isEmpty
                                || bubbles.last!.side != "peer"
                                || gapAbove > max(0.022, ln.h * 1.7)
                                || (gapAbove > gapBelow * 1.25 && ln.h < next.item.h * 0.95)
                                || (ln.h < next.item.h * 0.85 && gapAbove >= max(0.005, ln.h * 0.65) && gapAbove > gapBelow)
                            let looksLikeUnlabelledPeerSequence = !smallerFont && (
                                (bubbles.last?.side == "peer" && bubbles.last?.senderLabel == nil && gapAbove <= gapBelow * 1.2)
                                || (gapBelow > ln.h * 1.4 && (nextNextGap.map { abs($0 - gapBelow) <= max(0.012, gapBelow * 0.35) } ?? true))
                            )
                            if separatedFromPrev && !looksLikeUnlabelledPeerSequence {
                                if let cleanedName = Self.normalizeGroupSenderLabel(ln.text) {
                                    pendingSender = .named(cleanedName)
                                } else {
                                    pendingSender = .anonymousPeer
                                }
                                continue
                            }
                        }
                    }
                }

                // Never emit a sub-0.50 short label-only candidate as message text.
                if labelOnly { continue }

                let maxGap = max(0.026, ln.h * 1.65)
                let minOverlap = -min(0.006, ln.h * 0.35)
                var effectiveSide = rawSide
                // Preserve a short left-aligned trailing line inside a non-green multi-line self bubble when rgba is absent.
                if effectiveSide == "peer", pendingSender == .none,
                   let prev = bubbles.last, !prev.recalled, prev.side == "self",
                   prev.isGreen == isSelfGreen, prev.firstRelLeft >= 0.22,
                   abs(entry.relLeft - prev.firstRelLeft) <= 0.035,
                   (prev.yBottom - yTop) >= minOverlap, (prev.yBottom - yTop) <= maxGap,
                   !(rgba.map { Self.hasVerticalCanvasSeparator(prevBox: prev.lastBox, nextBox: entry.box, isGreen: isSelfGreen, prevSurface: prev.surface, rgba: $0) } ?? false)
                {
                    effectiveSide = "self"
                }

                // Keep a WeChat separate muted quote pill attached to the reply bubble directly above it
                // so it neither creates a spurious unknown-sender event nor merges forward into the next bubble.
                if var prev = bubbles.last, !prev.recalled, pendingSender == .none {
                    let quoteGap = prev.yBottom - yTop
                    let maxQuoteGap = max(0.032, max(prev.lastBox.height, ln.h) * 2.5)
                    let isLightQuotePill: Bool = {
                        if case .quotePill = surface { return true }
                        return false
                    }()
                    let isDarkQuotePill: Bool = {
                        guard (rgba?.canvasLuma ?? 255) < 128,
                              surface != .canvas, surface != .greenSelf
                        else { return false }
                        if case .peerBubble(let prevLuma) = prev.surface {
                            if case .peerBubble(let curLuma) = surface {
                                return prevLuma - curLuma >= 6 && ln.h < prev.lastBox.height * 0.95
                            }
                            return surface == .unknown && ln.h < prev.lastBox.height * 0.95
                        }
                        if prev.surface == .greenSelf {
                            return (surface.isPeerBubble || surface == .unknown) && ln.h < prev.lastBox.height * 0.95
                        }
                        return false
                    }()
                    let alignedWithPrev = (prev.side == "peer" && effectiveSide == "peer" && abs(entry.relLeft - prev.firstRelLeft) <= 0.06)
                        || (prev.side == "self" && abs(entry.relRight - prev.lastRelRight) <= 0.08 && entry.relRight >= 0.70)
                    // A wrapped quote may end well left of the author bubble's
                    // right edge. Follow its own text column and backing pixels.
                    let continuesQuote: Bool = {
                        guard let previous = prev.quoteSurface, let rgba,
                              abs(entry.box.minX - prev.lastBox.minX) <= 0.02 * paneWidth,
                              quoteGap <= max(prev.lastBox.height, ln.h) else { return false }
                        switch (previous, surface) {
                        case let (.quotePill(a), .quotePill(b)), let (.peerBubble(a), .peerBubble(b)):
                            guard abs(a - b) <= 5 else { return false }
                        default: return false
                        }
                        return !Self.hasVerticalCanvasSeparator(prevBox: prev.lastBox, nextBox: entry.box,
                            isGreen: false, prevSurface: previous, rgba: rgba)
                    }()
                    let startsQuote = !prev.hasQuotePill && (isLightQuotePill || isDarkQuotePill)
                        && alignedWithPrev && Self.looksLikeQuotedLine(ln.text)
                    if quoteGap >= minOverlap && quoteGap <= maxQuoteGap && (startsQuote || continuesQuote) {
                        prev.lines.append(ln.text)
                        prev.yBottom = min(prev.yBottom, ln.y)
                        prev.lastBox = entry.box
                        prev.lastRelRight = max(prev.lastRelRight, entry.relRight)
                        prev.maxRelWidth = max(prev.maxRelWidth, entry.relWidth)
                        prev.quoteSurface = surface
                        bubbles[bubbles.count - 1] = prev
                        continue
                    }
                }

                let compatibleSurfaces: Bool = {
                    guard let prev = bubbles.last else { return false }
                    if prev.hasQuotePill { return false }
                    if hasDistinctPeerBubbles && prev.side == "peer" && effectiveSide == "peer" {
                        return prev.surface.isPeerBubble && surface.isPeerBubble
                    }
                    return true
                }()

                if var prev = bubbles.last, !prev.recalled, prev.side == effectiveSide, prev.isGreen == isSelfGreen,
                   pendingSender == .none, compatibleSurfaces,
                   (prev.yBottom - yTop) >= minOverlap, (prev.yBottom - yTop) <= maxGap,
                   !(rgba.map { Self.hasVerticalCanvasSeparator(prevBox: prev.lastBox, nextBox: entry.box, isGreen: isSelfGreen, prevSurface: prev.surface, rgba: $0) } ?? false)
                {
                    prev.lines.append(ln.text)
                    prev.yBottom = min(prev.yBottom, ln.y)
                    prev.lastBox = entry.box
                    prev.lastRelRight = max(prev.lastRelRight, entry.relRight)
                    prev.maxRelWidth = max(prev.maxRelWidth, entry.relWidth)
                    bubbles[bubbles.count - 1] = prev
                } else {
                    let senderLbl: String?
                    if effectiveSide == "peer", case .named(let name) = pendingSender {
                        senderLbl = name
                    } else {
                        senderLbl = nil
                    }
                    let mayTrack = pendingSender != .anonymousPeer && (surface.isPeerBubble || isSelfGreen)
                    pendingSender = .none
                    bubbles.append(Bubble(
                        side: effectiveSide,
                        senderLabel: senderLbl,
                        lines: [ln.text],
                        firstBox: entry.box,
                        mayTrack: mayTrack,
                        yBottom: ln.y,
                        lastBox: entry.box,
                        firstRelLeft: entry.relLeft,
                        lastRelRight: entry.relRight,
                        isGreen: isSelfGreen,
                        surface: surface,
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
        let dayStr = utcDayString()
        // A missing title may not create a session, an episode, or a delivery.
        let episodeID = pendingEpisode ?? stateLock.withLock {
            let sample = continuity.token(window: window, sid: sid, now: ProcessInfo.processInfo.systemUptime)
            return "ep_chat_" + EngineManager.sha256Prefix("wechat:\(sid):\(dayStr):\(sample)", length: 14)
        }
        let threadID = "wx_thr_\(sid)_\(dayStr)"
        var occurrences: [String: Int] = [:]
        let devID = EngineManager.defaultDeviceID()

        var messages: [VisibleChat.Row] = []
        var prevSourceID: String? = nil
        // Bound the second pass by actual bubbles instead of Vision lines.
        var avatarBudget = 24
        for (idx, b) in bubbles.enumerated() {
            let body = b.lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !Self.noiseExact.contains(body), OCRQuality.accepts(body),
                  !WeChatText.containsAccessCode(body) else { continue }
            let actor = b.side == "self" ? "self"
                : WeChatText.incomingActor(b.recallActor ?? b.senderLabel ?? (isGroup ? "peer" : normName))
            let key = VisibleChat.seed(sid: sid, day: dayStr, side: b.side, body: body,
                                       sender: isGroup && b.side != "self" ? actor : nil)
            let occurrence = occurrences[key, default: 0]
            occurrences[key] = occurrence + 1
            let fp = VisibleChat.fingerprint(key, ordinal: occurrence)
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
                "episode_id": episodeID,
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
            // A clearly visible ordinary bubble can be retained locally even
            // when its speaker label cannot be trusted.
            let plain = (b.surface.isPeerBubble || b.isGreen) && !b.hasQuotePill && content["url"] == nil &&
                ctx["is_reply"] == nil && ctx["attachments"] == nil && !b.recalled
            var avatar: PeerAvatar?
            if isGroup, tier != "redacted", !unconfirmedSeparator, plain, b.mayTrack, b.side == "peer", let rgba {
                // The first line may have become wider after horizontal
                // merging, or only the captions may have proved a group.
                avatar = avatars.first { $0.line == b.firstBox }?.value
                if avatar == nil && avatarBudget > 0 {
                    avatarBudget -= 1
                    avatar = Self.peerAvatar(in: rgba, paneLeft: paneLeft, firstLine: b.firstBox)
                }
            }
            let bounds = b.firstBox.union(b.lastBox)
            let atEdge = headerBottom - bounds.maxY < 0.55 * b.firstBox.height ||
                bounds.minY - inputFloor < 0.55 * b.lastBox.height
            messages.append(VisibleChat.Row(event: ev, firstBox: b.firstBox, plain: plain, avatar: avatar,
                                            fullBox: bounds, touchesBoundary: atEdge))
            prevSourceID = sourceID
        }
        return messages.isEmpty ? nil : VisibleChat(name: normName, sid: sid, episode: episodeID,
            isGroup: isGroup, tier: tier, messages: messages)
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
