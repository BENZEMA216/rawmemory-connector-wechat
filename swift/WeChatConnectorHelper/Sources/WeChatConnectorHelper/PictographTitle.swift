import AppKit

extension NativeWeChatOCRSensor {
    /// Vision often omits an emoji but reads the rest of a group name.
    /// Text narrows the candidates. Only the entire rendered line, including
    /// the emoji, any punctuation and member count, can identify the room.
    struct PictographTitle {
        private let raster: RGBABuffer
        private let box: CGRect
        private let background: NSColor
        private let foreground: NSColor

        init?(_ header: CGImage, dividerWidth: Int = 0) {
            guard (0...3).contains(dividerWidth), (54...8192).contains(header.width), (18...196).contains(header.height),
                  let pixels = RGBABuffer(cgImage: header), let bg = pixels.canvasLuma else { return nil }
            var left = pixels.width, top = pixels.height, right = 0, bottom = 0, color = 0
            var tones = [Int: Int]()
            for y in 2..<(pixels.height - 2) {
                for x in dividerWidth..<pixels.width {
                    let i = (y * pixels.width + x) * 4
                    let r = Int(pixels.bytes[i]), g = Int(pixels.bytes[i + 1]), b = Int(pixels.bytes[i + 2])
                    let hi = max(r, g, b), lo = min(r, g, b)
                    guard max(hi - bg, bg - lo) >= 14 else { continue }
                    left = min(x, left)
                    right = max(x, right)
                    top = min(y, top)
                    bottom = max(y, bottom)
                    if hi - lo >= 48 { color += 1 }
                    if hi - lo <= 10 && abs(g - bg) >= 60 {
                        tones[(r << 16) | (g << 8) | b, default: 0] += 1
                    }
                }
            }
            guard color >= 54, left >= 5, left <= min(180, pixels.width * 3 / 10),
                  right < pixels.width - 16, top >= 5, bottom < pixels.height - 5,
                  (18...64).contains(bottom - top + 1), (32...1050).contains(right - left + 1),
                  let tone = tones.max(by: { ($0.value, $0.key) < ($1.value, $1.key) }), tone.value >= 24 else { return nil }
            let i = (pixels.width * (pixels.height / 2) + dividerWidth + 1) * 4
            func rgb(_ r: Int, _ g: Int, _ b: Int) -> NSColor {
                NSColor(deviceRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
            }
            background = rgb(Int(pixels.bytes[i]), Int(pixels.bytes[i + 1]), Int(pixels.bytes[i + 2]))
            foreground = rgb(tone.key >> 16, (tone.key >> 8) & 255, tone.key & 255)
            raster = pixels
            box = CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
        }

        private func matches(_ text: String, font: NSFont, scale: CGFloat, smooth: Bool) -> Bool {
            let line = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: foreground])
            // Emoji at the edges have larger side bearings at Retina sizes.
            // This is only a prefilter. The final ink bounds must match exactly.
            guard abs(line.size().width * scale - box.width) <= max(14, font.pointSize * scale * 0.6)
            else { return false }
            let w = Int(box.width) + 64, h = 110
            guard let cg = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            if !smooth {
                cg.setAllowsFontSmoothing(false)
                cg.setShouldSmoothFonts(false)
            }
            cg.setFillColor(background.cgColor)
            cg.fill(CGRect(x: 0, y: 0, width: w, height: h))
            // A 19 pt title on a Retina display can have different glyph shapes
            // and kerning from a 38 pt title at 1x. Check native rasterizations.
            cg.scaleBy(x: scale, y: scale)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: false)
            line.draw(at: CGPoint(x: 20 / scale, y: 20 / scale))
            NSGraphicsContext.restoreGraphicsState()
            guard let img = cg.makeImage(), let sample = Self(img), sample.box.size == box.size else { return false }
            let bytes = sample.raster.bytes
            for dy in 0..<Int(box.height) {
                let a = 4 * ((Int(box.minY) + dy) * raster.width + Int(box.minX))
                let b = 4 * ((Int(sample.box.minY) + dy) * w + Int(sample.box.minX))
                for i in 0..<(4 * Int(box.width)) {
                    if abs(Int(raster.bytes[a + i]) - Int(bytes[b + i])) > 2 { return false }
                }
            }
            return true
        }

        private static func letters(_ value: String) -> String {
            // Foundation includes variation selectors in alphanumerics. Vision
            // can omit them with the emoji; preserve them on the actual label.
            String(value.unicodeScalars.filter {
                !$0.properties.isDefaultIgnorableCodePoint && CharacterSet.alphanumerics.contains($0)
            }).lowercased()
        }

        // Digit and punctuation characters in ordinary names can have the
        // Unicode Emoji property as well. Count only actual pictographs.
        private static func pictograph(_ scalar: Unicode.Scalar) -> Bool {
            !scalar.isASCII && scalar.properties.isEmoji
        }

        /// Vision can read a heart as "V" or a watch as two characters.
        /// Shortlist a name only when the extra letters coincide with its
        /// symbol. Matching the entire original image is still mandatory.
        private static func agreesWithText(_ name: String, read: String) -> Bool {
            let literal = letters(name)
            guard literal.count >= 2 else { return false }
            if literal == read { return true }
            let extra = read.count - literal.count
            guard (1...2).contains(extra) else { return false }
            for i in name.indices where name[i].unicodeScalars.contains(where: pictograph) {
                let offset = letters(String(name[..<i])).count
                guard offset + extra <= read.count else { continue }
                let start = read.index(read.startIndex, offsetBy: offset)
                let end = read.index(start, offsetBy: extra)
                if read[start..<end].allSatisfy({ $0.isLetter || $0.isNumber }),
                   read[..<start] + read[end...] == literal { return true }
            }
            return false
        }

        /// A saved rule may contain only a session ID, with no name to compare.
        /// Enumerate presentation variants for vetoes only. Keep the original
        /// session key for every lookup that can grant access.
        static func alternateIDs(for key: String, forReview: Bool = false) -> Set<String>? {
            var spellings = [""]
            for scalar in key.unicodeScalars {
                if scalar.value == 0xFE0E || scalar.value == 0xFE0F { continue }
                for i in spellings.indices { spellings[i].unicodeScalars.append(scalar) }
                let extra = forReview && !scalar.isASCII &&
                    [.otherSymbol, .modifierSymbol].contains(scalar.properties.generalCategory)
                if pictograph(scalar) || extra {
                    // Three choices per symbol. Keep the OCR limit of 81.
                    // A scoped denial lookup allows two extra symbols.
                    guard spellings.count <= (forReview ? 243 : 27) else { return nil }
                    spellings += spellings.flatMap { [$0 + "\u{FE0E}", $0 + "\u{FE0F}"] }
                }
            }
            return Set(spellings.filter { $0 != key }.map { ChatAmbientPolicy.canonicalSessionID(for: $0) })
        }

        private static func ambiguous(_ label: String, names: Set<String>, knownIDs: Set<String>,
                                      policy: ChatAmbientPolicy) -> Bool {
            let chosen = ChatAmbientPolicy.canonicalSessionKey(for: label)
            guard let alternates = alternateIDs(for: chosen), alternates.isDisjoint(with: knownIDs)
            else { return true }
            func visible(_ key: String) -> String {
                String(key.unicodeScalars.filter { !$0.properties.isDefaultIgnorableCodePoint })
            }
            let rendered = visible(chosen)
            func conflicts(_ name: String) -> Bool {
                if alternates.contains(name) { return true }
                guard name.unicodeScalars.contains(where: pictograph) else { return false }
                let other = ChatAmbientPolicy.canonicalSessionKey(for: name)
                return other != chosen && visible(other) == rendered
            }
            return names.contains(where: conflicts) ||
                policy.workbenchExclusions.contains(where: conflicts) ||
                policy.ambientExcludeTitles.contains(where: conflicts) ||
                policy.rawExcludeTitles.contains(where: conflicts) ||
                policy.ambientWatchTitles.contains(where: conflicts) ||
                policy.sessionTiers.keys.contains(where: conflicts) ||
                policy.sessionAliases.keys.contains(where: conflicts) ||
                policy.sessionAliases.values.contains(where: conflicts) ||
                policy.sessionDisplayNames.keys.contains(where: conflicts) ||
                policy.sessionDisplayNames.values.contains(where: conflicts)
        }

        func verified(_ names: Set<String>, knownIDs: Set<String>, policy: ChatAmbientPolicy,
                      readings: [ObsItem], cancelled: () -> Bool) -> String? {
            let read = readings.sorted { $0.x < $1.x }.map(\.text).joined()
            let expected = Self.letters(ChatAmbientPolicy.displayTitle(read))
            guard (2...48).contains(expected.count) else { return nil }
            var endings = [""]
            if let range = read.range(of: #"[（(]\s*[0-9]{1,5}\s*[）)]\s*$"#, options: .regularExpression) {
                let digits = read[range].filter(\.isNumber)
                endings = [" (\(digits))", "(\(digits))"]
            }
            let candidates = names.filter { name in
                name.utf8.count <= 192 && name.unicodeScalars.contains(where: Self.pictograph)
                    && name == ChatAmbientPolicy.displayTitle(name) && name == WeChatText.sanitize(name, as: .ocrTitle)
                    && Self.agreesWithText(name, read: expected) && ChatAmbientPolicy.isPlausibleChatTitle(name)
            }
            guard (1...6).contains(candidates.count) else { return nil }
            var verified: String?
            for name in candidates {
                for suffix in endings {
                    let label = name + suffix
                    for size: CGFloat in [38, 36, 32, 34, 40, 30, 28] {
                        guard !cancelled() else { return nil }
                        if [CGFloat(2), 1].contains(where: { scale in
                            [NSFont.Weight.medium, .semibold, .regular].contains { weight in
                                let font = NSFont.systemFont(ofSize: size / scale, weight: weight)
                                return matches(label, font: font, scale: scale, smooth: true)
                                    || matches(label, font: font, scale: scale, smooth: false)
                            }
                        }) {
                            guard verified == nil else { return nil }
                            verified = label
                            break
                        }
                    }
                }
            }
            guard let verified, !cancelled(),
                  !Self.ambiguous(verified, names: names, knownIDs: knownIDs, policy: policy) else { return nil }
            return verified
        }
    }
}
