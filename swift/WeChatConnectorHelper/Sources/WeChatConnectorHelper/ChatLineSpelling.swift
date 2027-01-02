import AppKit

extension NativeWeChatOCRSensor {
    /// Resolve a small set of ambiguous strokes and spaces by comparing
    /// complete lines against local font renderings. No images leave the frame.
    struct ChatLineSpelling {
        private static func nicknameVariants(_ raw: String) -> Set<String> {
            guard (2...18).contains(raw.count) else { return [] }
            let chars = Array(raw)
            func han(_ c: Character) -> Bool {
                c.unicodeScalars.count == 1 && c.unicodeScalars.first?.properties.isIdeographic == true
            }
            // At most one stroke and two possible word boundaries. Never
            // add/remove a letter. One variant can change at most one space.
            let dashes: [Character] = ["一", "—", "–", "-"]
            let positions = (1..<(chars.count - 1)).filter {
                dashes.contains(chars[$0]) && han(chars[$0 - 1]) && han(chars[$0 + 1])
            }
            guard positions.count <= 1 else { return [] }
            var forms = [chars]
            if let i = positions.first {
                forms = dashes.map { dash in
                    var variant = chars
                    variant[i] = dash
                    return variant
                }
            }
            let boundaries = (1..<chars.count).filter { i in
                guard chars[i].isASCII && chars[i].isNumber else { return false }
                return han(chars[i - 1]) || (i > 1 && chars[i - 1] == " " && han(chars[i - 2]))
            }
            guard boundaries.count <= 2, !positions.isEmpty || !boundaries.isEmpty else { return [] }
            var result = Set<String>()
            for form in forms {
                result.insert(String(form))
                for index in boundaries {
                    var other = form
                    if chars[index - 1] == " " { other.remove(at: index - 1) } else { other.insert(" ", at: index) }
                    result.insert(String(other))
                }
            }
            return result
        }

        private struct Ink {
            let width: Int
            let height: Int
            let bytes: [UInt8]
            let foreground: Int

            init?(_ pixels: RGBABuffer, background: Int, left: Int, top: Int, right: Int, bottom: Int) {
                guard left >= 0, top >= 0, right < pixels.width, bottom < pixels.height,
                      right > left, bottom > top, right - left <= 720, bottom - top <= 112 else { return nil }
                var x0 = right, x1 = left, y0 = bottom, y1 = top, fg = background
                for y in top...bottom {
                    for x in left...right {
                        let i = 4 * (y * pixels.width + x)
                        let value = Int(pixels.bytes[i + 1])
                        guard abs(value - background) > 5 else { continue }
                        guard abs(Int(pixels.bytes[i]) - value) < 16, abs(Int(pixels.bytes[i + 2]) - value) < 16 else { return nil }
                        x0 = min(x, x0)
                        x1 = max(x, x1)
                        y0 = min(y, y0)
                        y1 = max(y, y1)
                        if abs(value - background) > abs(fg - background) { fg = value }
                    }
                }
                guard x0 > left, x1 < right, y0 > top, y1 < bottom, x0 < x1, abs(fg - background) >= 22,
                      (12...52).contains(y1 - y0 + 1) else { return nil }
                width = x1 - x0 + 1
                height = y1 - y0 + 1
                foreground = fg
                var data = [UInt8]()
                data.reserveCapacity(width * height)
                for y in y0...y1 {
                    for x in x0...x1 { data.append(pixels.bytes[4 * (y * pixels.width + x) + 1]) }
                }
                bytes = data
            }
        }

        // Per frame, separate from the budget for additional Vision requests.
        private var remaining = 10
        // A dense seven-badge frame can require 20 Vision reads. Reserve
        // eight only for badge verification so plain-label costs stay bounded.
        private var badgeReads = 8

        mutating func takeBadgeRead() -> Bool {
            guard badgeReads > 0 else { return false }
            badgeReads -= 1
            return true
        }

        mutating func confirmNickname(_ observed: String, at box: CGRect, in pixels: RGBABuffer) -> String {
            guard remaining > 0, let bg = pixels.canvasLuma else { return observed }
            let forms = Self.nicknameVariants(observed)
            guard forms.count > 1, NativeWeChatOCRSensor.normalizeGroupSenderLabel(observed) == observed
            else { return observed }
            return resolve(observed, among: forms, at: box, in: pixels, background: bg, nickname: true)
        }

        // Vision sometimes joins two words on just one of several identical
        // replies. Other rows may suggest a space, never supply a character.
        // Check each bubble against its own pixels, including the original form.
        static func replyKey(_ line: String) -> String? {
            guard (6...48).contains(line.utf8.count),
                  line.utf8.allSatisfy({ $0 == 32 || (65...90).contains($0) || (97...122).contains($0) })
            else { return nil }
            let key = line.filter { $0 != " " }
            return key.count >= 5 ? key : nil
        }

        mutating func confirmReply(_ observed: String, forms: Set<String>, at box: CGRect,
                                   in pixels: RGBABuffer, fill: Int) -> String {
            guard forms.count == 2, forms.contains(observed), let key = Self.replyKey(observed),
                  forms.allSatisfy({ Self.replyKey($0) == key }) else { return observed }
            return resolve(observed, among: forms, at: box, in: pixels, background: fill)
        }

        private mutating func resolve(_ observed: String, among forms: Set<String>, at box: CGRect,
                                      in pixels: RGBABuffer, background bg: Int, nickname: Bool = false) -> String {
            guard remaining > 0, pixels.area.contains(box), !box.isEmpty, !Task.isCancelled,
                  let b = NativeWeChatOCRSensor.localPixelBounds(for: box, in: pixels)
            else { return observed }
            remaining -= 1
            func scaledLabel() -> String {
                guard nickname else { return observed }
                return SenderSpacing.checked(observed, at: box, in: pixels) ?? observed
            }
            guard let ink = Ink(pixels, background: bg, left: b.left - 6, top: b.top - 5,
                                right: b.right + 6, bottom: b.bottom + 5)
            else { return scaledLabel() }
            func gray(_ luma: Int) -> NSColor {
                let v = CGFloat(luma) / 255
                return NSColor(deviceRed: v, green: v, blue: v, alpha: 1)
            }
            let w = ink.width + 32, h = ink.height + 40
            guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            else { return observed }
            let fg = gray(ink.foreground), canvas = gray(bg)
            func matches(_ text: String, size: Int, scale: CGFloat, weight: NSFont.Weight) -> Bool {
                let line = NSAttributedString(string: text, attributes: [
                    .font: NSFont.systemFont(ofSize: CGFloat(size) / scale, weight: weight), .foregroundColor: fg])
                guard abs(line.size().width * scale - CGFloat(ink.width)) <= 7 else { return false }
                ctx.setFillColor(canvas.cgColor)
                ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
                ctx.saveGState()
                ctx.scaleBy(x: scale, y: scale)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
                line.draw(at: CGPoint(x: 12 / scale, y: 12 / scale))
                NSGraphicsContext.restoreGraphicsState()
                ctx.restoreGState()
                // Compare the checked monochrome channel in the temporary
                // surface directly. Never allocate a second image for a candidate.
                guard ctx.bytesPerRow == w * 4, let base = ctx.data?.assumingMemoryBound(to: UInt8.self)
                else { return false }
                let pixels = UnsafeBufferPointer(start: base, count: w * h * 4)
                defer { withExtendedLifetime(ctx) {} }
                var x0 = w, x1 = 0, y0 = h, y1 = 0
                for y in 0..<h {
                    for x in 0..<w where abs(Int(pixels[4 * (y * w + x) + 1]) - bg) > 5 {
                        x0 = min(x0, x)
                        x1 = max(x1, x)
                        y0 = min(y0, y)
                        y1 = max(y1, y)
                    }
                    if y1 - y0 >= ink.height || x1 - x0 >= ink.width { return false }
                }
                guard x1 - x0 + 1 == ink.width, y1 - y0 + 1 == ink.height else { return false }
                for y in 0..<ink.height {
                    let row = (y0 + y) * w + x0
                    for x in 0..<ink.width {
                        if abs(Int(ink.bytes[y * ink.width + x]) - Int(pixels[4 * (row + x) + 1])) > 2 {
                            return false
                        }
                    }
                }
                return true
            }

            // The height of a Latin reply varies with ascenders and
            // descenders. Estimate its size from advance width in that case.
            let latin = observed.utf8.allSatisfy { $0 < 128 }
            let heightEstimate = Double(ink.height) / 0.92
            var confirmed: String?
            for name in [observed] + forms.subtracting([observed]).sorted() {
                if Task.isCancelled { return observed }
                var estimate = Int(round(heightEstimate))
                if latin {
                    let width = (name as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 32)]).width
                    guard width > 0, width.isFinite else { return observed }
                    estimate = Int(round(32 * CGFloat(ink.width + 3) / width))
                    guard (10...72).contains(estimate) else { return observed }
                }
                let sizes = [estimate, estimate + 1, estimate - 1, estimate + 2, estimate - 2]
                if sizes.contains(where: { size in
                    [NSFont.Weight.regular, .medium].contains { weight in
                        matches(name, size: size, scale: 1, weight: weight) ||
                            matches(name, size: size, scale: 2, weight: weight)
                    }
                }) {
                    guard name != observed && confirmed == nil else { return observed }
                    confirmed = name
                }
            }
            return confirmed ?? scaledLabel()
        }
    }
}
