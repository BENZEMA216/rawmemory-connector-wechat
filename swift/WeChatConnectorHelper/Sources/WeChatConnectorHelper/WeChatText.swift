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

    static func sanitize(_ raw: String, as field: Field) -> String {
        var text = ""
        var keepMarks = false
        for scalar in decodeEntities(raw).unicodeScalars {
            if (field == .title || field == .ocrTitle) && scalar.properties.isWhitespace {
                // Retain line boundaries until the vertical-column check runs on the OCR header.
                text.append(field == .ocrTitle && Character(scalar).isNewline ? "\n" : " ")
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
