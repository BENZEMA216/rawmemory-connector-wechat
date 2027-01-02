import Foundation

/// Clean at the input boundary. Decode entities once, before checking for hidden scalars.
enum WeChatText {
    enum Field { case body, title, ocr, ocrTitle }

    private static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        return text.replacing(#/&(amp|lt|gt|quot|apos|nbsp|#[0-9]+|#[xX][0-9a-fA-F]+);/#) { match in
            switch match.1 {
            case "amp": return "&"
            case "lt": return "<"
            case "gt": return ">"
            case "quot": return "\""
            case "apos": return "'"
            case "nbsp": return "\u{A0}"
            default:
                let hex = match.1.hasPrefix("#x") || match.1.hasPrefix("#X")
                guard let value = UInt32(match.1.dropFirst(hex ? 2 : 1), radix: hex ? 16 : 10),
                      let scalar = Unicode.Scalar(value) else { return "" }
                return String(scalar)
            }
        }
    }

    static func singleLine(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Ignore join controls only when matching UI placeholders, never in captured text.
    static func uiMarker(_ text: String) -> String {
        String(text.unicodeScalars.filter { !$0.properties.isJoinControl })
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isDraftMarker(_ marker: String) -> Bool {
        let prefix = marker.prefix(7).lowercased()
        return prefix.hasPrefix("[草稿]") || prefix.hasPrefix("[draft]")
    }

    /// Only a genuine outgoing bubble or an explicit system notice can assert ownership.
    static func incomingActor(_ name: String) -> String {
        let key = uiMarker(name).precomposedStringWithCompatibilityMapping.lowercased()
        return key.isEmpty || key == "self" || key == "我" || key == "peer" ? "peer" : name
    }

    /// Drop actual short login codes without suppressing normal discussion of sign-in.
    static func containsAccessCode(_ raw: String) -> Bool {
        guard raw.unicodeScalars.contains(where: CharacterSet.decimalDigits.contains) else { return false }
        let text = uiMarker(raw).precomposedStringWithCompatibilityMapping.lowercased()
        let label = #"(?:验证码|校验码|动态(?:口令|密码|码)|一次性密码|登录码|安全码|\botp\b|passcode|verification code|login code|one[- ]time (?:password|code))"#
        let digits = #"(?<!\d)\d(?:[ \-]?\d){3,7}(?!\d)"#
        let link = #"[^\d\n]{0,18}"#
        return text.range(of: label + link + digits + "|" + digits + link + label,
                          options: .regularExpression) != nil
    }

    static func sanitize(_ raw: String, as field: Field) -> String {
        var text = ""
        var keepMarks = false
        for scalar in decodeEntities(raw).unicodeScalars {
            if (field == .title || field == .ocrTitle) && scalar.properties.isWhitespace {
                // Retain line boundaries until the vertical-column check runs on the OCR header.
                if field == .ocrTitle && scalar.value == 0x3000 {
                    // Preserve a literal ideographic space for watched room checks.
                    text.unicodeScalars.append(scalar)
                } else {
                    text.append(field == .ocrTitle && Character(scalar).isNewline ? "\n" : " ")
                }
                keepMarks = false
                continue
            }
            switch scalar.value {
            case 0...8, 11...31, 0x7F, 0xFFFD, 0xFEFF, 0x200B, 0x200E, 0x200F, 0x202A...0x202E,
                 0x2066...0x2069, 0xE000...0xF8FF:
                continue
            default: break
            }
            // Keep real accents and emoji presentation. OCR needs to see suspicious marks to reject the read.
            if scalar.properties.generalCategory == .nonspacingMark {
                if (field == .body || field == .title) && !keepMarks && !scalar.properties.isVariationSelector { continue }
            } else {
                keepMarks = scalar.properties.isAlphabetic && !scalar.properties.isIdeographic
            }
            text.unicodeScalars.append(scalar)
        }
        return field == .title ? singleLine(text) : text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Vision reads icons and cropped avatars as plausible, sometimes high-confidence, Unicode.
enum OCRQuality {
    static func accepts(_ text: String, title: Bool = false) -> Bool {
        if text.contains(where: \.isNewline) {
            let lines = text.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            if lines.count >= 4 && lines.filter({ $0.count == 1 }).count * 10 >= lines.count * 7 {
                return false
            }
            guard lines.allSatisfy({ accepts($0, title: title) }) else { return false }
        }

        var hasHan = false
        var hasForeignGlyph = false
        var total = 0
        var symbols = 0
        for scalar in text.unicodeScalars where !scalar.properties.isWhitespace {
            switch scalar.value {
            case 0x3400...0x4DBF, 0x20000...0x2FA1F, 0xF900...0xFAFF: return false
            case 0x4E00...0x9FFF: hasHan = true
            case 0xC0...0x24F, 0x400...0x4FF: hasForeignGlyph = true
            default:
                if scalar.properties.isVariationSelector || scalar.properties.isJoinControl { continue }
                if scalar.properties.generalCategory == .nonspacingMark { hasForeignGlyph = true }
            }
            total += 1
            let emoji = (0x1F300...0x1FAFF).contains(scalar.value) || (scalar.value >= 0x2600 && scalar.properties.isEmoji)
            if !CharacterSet.alphanumerics.contains(scalar) && !emoji {
                symbols += 1
            }
        }
        guard total > 0, !(hasHan && hasForeignGlyph) else { return false }
        if symbols >= 3 && total == symbols {
            let visible = text.unicodeScalars.filter { !$0.properties.isWhitespace }
            if visible.allSatisfy({ $0 == visible.first }) { return false }
        }
        if total >= 4 && symbols * 100 > total * 45 {
            return !title && (text.range(of: #"(?i)https?://[^\s/]+"#, options: .regularExpression) != nil
                || looksLikeCode(text))
        }
        return true
    }

    /// Exempt structured syntax from the punctuation ratio only, never from the Unicode checks.
    static func looksLikeCode(_ text: String) -> Bool {
        if text.hasPrefix("{") || text.hasPrefix("["),
           (try? JSONSerialization.jsonObject(with: Data(text.utf8))) != nil { return true }
        // JSON fields, calls, indexing, assignments, and shell commands with flags or a prompt.
        let syntax = [
            #"^["'][^"']+["']\s*:"#,
            #"^(?:let |var |const |def |func )?[\w.]+\s*(?:\([^)]*\)|\[[^\]]*\]|[!=<>+\-]?=\s*[\w"'\[({])"#,
            #"^(?:\$\s*\w|(?:\./)?[\w./-]+\s+[-|>][-\w]|--?\w+\b)"#,
            #"=>\s*[{(]"#,
        ]
        return syntax.contains { text.range(of: $0, options: .regularExpression) != nil }
    }
}

/// Deterministic context extractors for WeChat recall notices, quoted replies, attachment metadata, and commitment cues.
enum WeChatRichContext {
    struct RecallInfo: Equatable {
        let actor: String
    }

    struct QuotedReply: Equatable {
        let sender: String
        let preview: String
        let previewHash: String
    }

    struct AttachmentMeta: Equatable {
        let name: String
        let ext: String
        let mediaType: String
        let sizeText: String?

        func toDict() -> [String: Any] {
            var d: [String: Any] = [
                "name": name,
                "ext": ext,
                "media_type": mediaType,
            ]
            if let sizeText, !sizeText.isEmpty { d["size_text"] = sizeText }
            return d
        }
    }

    private static let fileExtSet: Set<String> = [
        "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "csv", "txt", "md", "json", "xml",
        "zip", "tar", "gz", "7z", "rar", "png", "jpg", "jpeg", "webp", "heic", "gif", "svg",
        "mp3", "m4a", "wav", "mp4", "mov", "key", "pages", "numbers", "sketch", "fig", "dmg",
    ]

    static func parseRecallNotice(_ raw: String) -> RecallInfo? {
        let clean = WeChatText.singleLine(WeChatText.sanitize(raw, as: .title))
            .replacingOccurrences(of: #"\s*(?:重新编辑|Re-edit)$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 80 else { return nil }
        if clean.range(of: #"^你\s*撤回了一条消息$"#, options: .regularExpression) != nil
            || clean.caseInsensitiveCompare("You recalled a message") == .orderedSame {
            return RecallInfo(actor: "self")
        }
        let zhSuffix = "撤回了一条消息"
        if clean.hasSuffix(zhSuffix) {
            let prefix = clean.dropLast(zhSuffix.count)
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'“”「」")))
            if !prefix.isEmpty && prefix.count <= 40 {
                return RecallInfo(actor: prefix == "你" ? "peer" : WeChatText.incomingActor(prefix))
            }
        }
        let enSuffix = " recalled a message"
        if clean.lowercased().hasSuffix(enSuffix) {
            let prefix = clean.dropLast(enSuffix.count)
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'“”")))
            if !prefix.isEmpty && prefix.count <= 40 {
                return RecallInfo(actor: prefix.caseInsensitiveCompare("you") == .orderedSame
                                  ? "peer" : WeChatText.incomingActor(prefix))
            }
        }
        return nil
    }

    /// Detect quoted reply blocks inside a bubble or multiline message without altering plain messages.
    static func parseQuotedReply(_ body: String) -> QuotedReply? {
        let lines = body.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard lines.count >= 2 else { return nil }

        // Form 1: Bracketed or explicit quote line followed by reply body ("「Alice：周三前给方案」\n好的")
        if let first = lines.first {
            let stripped: String?
            if (first.hasPrefix("「") && first.hasSuffix("」")) || (first.hasPrefix("『") && first.hasSuffix("』")) {
                stripped = String(first.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
            } else if first.hasPrefix("引用 ") || first.hasPrefix("引用:") || first.hasPrefix("引用：") {
                stripped = first.replacingOccurrences(of: #"^引用[:：\s]+"#, with: "", options: .regularExpression)
            } else if first.hasPrefix("回复 ") || first.hasPrefix("回复:") || first.hasPrefix("回复：") {
                stripped = first.replacingOccurrences(of: #"^回复[:：\s]+"#, with: "", options: .regularExpression)
            } else {
                stripped = nil
            }
            if let q = stripped, let parsed = splitQuoteSenderAndPreview(q) {
                return parsed
            }
        }

        // Form 2: Separator line ("---" / "———" / "───") separating quoted header and reply
        for idx in 1..<(lines.count - 1) {
            let sep = lines[idx]
            if sep.count >= 3 && sep.allSatisfy({ $0 == "-" || $0 == "—" || $0 == "─" || $0 == "_" }) {
                let candidate = lines[..<idx].joined(separator: " ")
                if let parsed = splitQuoteSenderAndPreview(candidate) {
                    return parsed
                }
            }
        }
        return nil
    }

    private static func splitQuoteSenderAndPreview(_ raw: String) -> QuotedReply? {
        guard let colon = raw.firstIndex(where: { $0 == ":" || $0 == "：" }) else { return nil }
        let sender = WeChatText.singleLine(String(raw[..<colon]))
        let preview = WeChatText.singleLine(String(raw[raw.index(after: colon)...]))
        guard !sender.isEmpty, sender.count <= 36, !preview.isEmpty,
              !sender.lowercased().hasPrefix("http"), !preview.hasPrefix("//") else { return nil }
        let hash = EngineManager.sha256Prefix(EngineManager.normalizeMessageForDedup(preview), length: 16)
        return QuotedReply(sender: sender, preview: String(preview.prefix(160)), previewHash: hash)
    }

    /// Extract filename / extension / size metadata only (zero binary data or directory paths).
    static func extractAttachmentMetadata(_ body: String) -> [AttachmentMeta] {
        var found: [AttachmentMeta] = []
        var seen: Set<String> = []
        let sizeRegex = try? NSRegularExpression(pattern: #"(?i)\b(\d+(?:\.\d+)?\s*(?:KB|MB|GB|B|K|M|G))\b"#)
        let lines = body.split(whereSeparator: \.isNewline).map { String($0).trimmingCharacters(in: .whitespaces) }

        func sizeNear(_ idx: Int) -> String? {
            guard let re = sizeRegex else { return nil }
            let candidates = [lines[idx]] + (idx + 1 < lines.count ? [lines[idx + 1]] : [])
            for text in candidates {
                let range = NSRange(text.startIndex..<text.endIndex, in: text)
                if let m = re.firstMatch(in: text, range: range), let r = Range(m.range(at: 1), in: text) {
                    return String(text[r]).uppercased()
                }
            }
            return nil
        }

        let fileRegex = try? NSRegularExpression(
            pattern: #"([^\s/\\:*?"<>|\[\]()（）]{1,120}\.([A-Za-z0-9]{2,6}))(?=$|[\s,，。；;)）\]])"#
        )
        for (idx, line) in lines.enumerated() {
            var matchedOnLine = false
            if let re = fileRegex {
                let range = NSRange(line.startIndex..<line.endIndex, in: line)
                for match in re.matches(in: line, range: range) {
                    guard let nr = Range(match.range(at: 1), in: line),
                          let er = Range(match.range(at: 2), in: line) else { continue }
                    let rawName = String(line[nr])
                    let ext = String(line[er]).lowercased()
                    guard fileExtSet.contains(ext), !line.lowercased().contains("http://\(rawName.lowercased())"),
                          !line.lowercased().contains("https://\(rawName.lowercased())") else { continue }
                    let base = (rawName as NSString).lastPathComponent
                    let key = "file:\(base.lowercased())"
                    matchedOnLine = true
                    if seen.insert(key).inserted {
                        found.append(AttachmentMeta(
                            name: String(base.prefix(120)),
                            ext: ext,
                            mediaType: mediaTypeForExt(ext),
                            sizeText: sizeNear(idx)
                        ))
                    }
                }
            }
            if !matchedOnLine && line.hasPrefix("[文件]") {
                let rest = line
                    .replacingOccurrences(of: #"^\[文件\]\s*"#, with: "", options: .regularExpression)
                    .replacingOccurrences(of: #"(?i)\s+\d+(?:\.\d+)?\s*(?:KB|MB|GB|B|K|M|G)\b.*$"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespaces)
                let base = (rest as NSString).lastPathComponent
                if !base.isEmpty {
                    let ext = (base as NSString).pathExtension.lowercased()
                    let key = "file:\(base.lowercased())"
                    if seen.insert(key).inserted {
                        found.append(AttachmentMeta(
                            name: String(base.prefix(120)),
                            ext: ext,
                            mediaType: mediaTypeForExt(ext),
                            sizeText: sizeNear(idx)
                        ))
                    }
                }
            }
        }
        return Array(found.prefix(8))
    }

    private static func mediaTypeForExt(_ ext: String) -> String {
        switch ext {
        case "pdf": return "application/pdf"
        case "doc", "docx": return "application/msword"
        case "xls", "xlsx", "csv": return "text/spreadsheet"
        case "ppt", "pptx", "key": return "application/presentation"
        case "png", "jpg", "jpeg", "webp", "heic", "gif", "svg": return "image/\(ext)"
        case "mp3", "m4a", "wav": return "audio/\(ext)"
        case "mp4", "mov": return "video/\(ext)"
        case "zip", "tar", "gz", "7z", "rar": return "application/archive"
        default: return "application/octet-stream"
        }
    }

    static func extractCommitmentSignals(_ body: String) -> (stage: String?, deadlines: [String]) {
        let lower = body.lowercased()
        var stage: String? = nil
        let rescheduleCues = ["推迟", "改期", "延期", "取消", "先缓一缓", "往后挪", "reschedule", "postpone", "cancel", "delay"]
        let changeCues = ["改一下", "调整一下", "变更", "需求变了", "改成", "换一下", "change the", "update the scope", "revised"]
        let promiseCues = ["我来", "我负责", "好的，我", "没问题，我", "我发你", "我整理", "我确认", "答应", "i will", "i'll", "on it", "will send"]
        let requestCues = ["麻烦", "请帮", "能不能", "帮我", "需要你", "发我一下", "确认下", "please ", "could you", "can you", "need you to"]
        if rescheduleCues.contains(where: { lower.contains($0) }) {
            stage = "reschedule_or_cancel"
        } else if changeCues.contains(where: { lower.contains($0) }) {
            stage = "change"
        } else if promiseCues.contains(where: { lower.contains($0) }) {
            stage = "promise"
        } else if requestCues.contains(where: { lower.contains($0) }) {
            stage = "request"
        }

        var deadlines: [String] = []
        let patterns = [
            #"\b20\d{2}[-/]\d{1,2}[-/]\d{1,2}\b"#,
            #"\d{1,2}月\d{1,2}[日号](?:前|之前)?"#,
            #"(?:今天|明天|后天|本周[一二三四五六日天]|下周[一二三四五六日天]|周[一二三四五六日天]|月底)(?:下班前|前|之前|晚上|上午|下午)?"#,
            #"(?i)\b(?:by\s+(?:monday|tuesday|wednesday|thursday|friday|tomorrow|eod|eow)|deadline[:\s]+\S+|ddl[:\s]+\S+)\b"#,
        ]
        for pat in patterns {
            if let re = try? NSRegularExpression(pattern: pat) {
                let nsRange = NSRange(body.startIndex..<body.endIndex, in: body)
                for m in re.matches(in: body, range: nsRange) {
                    if let r = Range(m.range, in: body) {
                        let s = String(body[r]).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !s.isEmpty && !deadlines.contains(s) {
                            deadlines.append(s)
                        }
                    }
                }
            }
        }
        return (stage, Array(deadlines.prefix(6)))
    }
}
