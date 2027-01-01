import AppKit

extension NativeWeChatOCRSensor {
    /// Vision can flip a tiny pair of descending letters upside down, or
    /// prefer the spelling of an English word to a group name. Test only
    /// the ambiguous glyphs and their neighbours. There is no fuzzy score,
    /// session dictionary or cache of title pixels.
    struct HeaderGlyphMatch {
        let prefix: String
        let originalLength: Int
        let hasDot: Bool

        static func read(_ title: String, boxes: [CGRect], gray: [UInt8],
                         stride: Int, background: Int, threshold: Int) -> Self? {
            guard boxes.count >= 3, let start = title.first, start.isASCII && start.isLetter else { return nil }
            let token = title.prefix { ($0.isASCII && $0.isLetter) || $0 == "." || ChatAmbientPolicy.middleDots.contains($0) }
            let dotted = boxes[1].height <= 10
            var candidates = Set<String>()
            let originalLength: Int
            if dotted {
                guard (2...3).contains(token.count), let end = token.last, end.isASCII && end.isLetter,
                      boxes[1].width <= 10, abs(boxes[1].height - boxes[1].width) <= 1 else { return nil }
                originalLength = token.count
                let rotated: [Character: Character] = ["b":"q", "q":"b", "d":"p", "p":"d"]
                for mark in [".", "·", "•", "・"] {
                    candidates.insert(String(start) + mark + String(end))
                    if let a = rotated[end], let b = rotated[start] {
                        candidates.insert(String(a) + mark + String(b))
                    }
                }
            } else {
                // One isolated stem, bounded on both sides by full letters.
                guard let i = token.prefix(5).firstIndex(where: { $0 == "l" || $0 == "I" }) else { return nil }
                let index = token.distance(from: token.startIndex, to: i)
                guard index > 0, index + 1 < token.count, index + 1 < boxes.count,
                      boxes[index].width < boxes[index].height * 0.25 else { return nil }
                originalLength = index + 2
                let leading = String(token[..<i]), trailing = String(token[token.index(after: i)])
                candidates = [leading + "l" + trailing, leading + "I" + trailing]
            }
            let count = dotted ? 3 : originalLength
            let box = boxes.prefix(count).reduce(CGRect.null) { $0.union($1) }
            guard (16...34).contains(box.height), box.width < 230, box.minX > 3, box.maxX < CGFloat(stride - 4),
                  boxes.dropFirst(count).first.map({ $0.minX >= box.maxX }) ?? true else { return nil }
            let size = Int(round(box.height / 0.72))
            var match: String?
            for text in candidates {
                for points in (size - 2)...(size + 2) {
                    guard matches(text, size: points, box: box, gray: gray, stride: stride,
                                  background: background, threshold: threshold) else { continue }
                    guard match == nil else { return nil }
                    match = text
                    break
                }
            }
            return match.map { Self(prefix: $0, originalLength: originalLength, hasDot: dotted) }
        }

        private static func matches(_ text: String, size: Int, box: CGRect, gray: [UInt8],
                                    stride: Int, background: Int, threshold: Int) -> Bool {
            let w = Int(box.width) + 32, h = Int(box.height) + 32
            guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            let rect = CGRect(x: 0, y: 0, width: w, height: h)
            context.setFillColor(gray: CGFloat(background) / 255, alpha: 1)
            context.fill(rect)
            let font = NSFont.systemFont(ofSize: CGFloat(size), weight: .medium)
            let fg: NSColor = background < 128 ? .white : .black
            let line = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: fg])
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            line.draw(at: CGPoint(x: 8, y: 8))
            NSGraphicsContext.restoreGraphicsState()
            guard let raster = context.makeImage(),
                  let mask = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
                  let pixels = mask.data?.assumingMemoryBound(to: UInt8.self) else { return false }
            mask.draw(raster, in: rect)
            defer { withExtendedLifetime(mask) {} }
            var left = w, top = h, right = 0, bottom = 0
            for row in 0..<h {
                for x in 0..<w where abs(Int(pixels[row * w + x]) - background) >= threshold {
                    left = min(left, x)
                    right = max(right, x)
                    top = min(top, row)
                    bottom = max(bottom, row)
                }
            }
            guard right - left + 1 == Int(box.width), bottom - top + 1 == Int(box.height) else { return false }
            for y in 0..<Int(box.height) {
                let offset = (Int(box.minY) + y) * stride + Int(box.minX)
                for x in 0..<Int(box.width) where pixels[(top + y) * w + left + x] != gray[offset + x] {
                    return false
                }
            }
            return true
        }
    }
}
