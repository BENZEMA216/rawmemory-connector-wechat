import AppKit
import CoreText
import Vision

extension NativeWeChatOCRSensor {
    /// Only examine the title strip, never the message pane. A small mark
    /// between tall glyphs can vanish entirely in Vision's Chinese model.
    struct HeaderPunctuation {
        private let gray: [UInt8]
        private let bg: Int
        private let width: Int
        private let rows: Range<Int>
        private let runs: [CGRect]

        init(gray: [UInt8], background: UInt8, width: Int) {
            self.gray = gray
            self.width = width
            bg = Int(background)
            rows = 8..<max(8, gray.count / width - 4)
            // Projecting onto x joins a dot to the arms of a letter like
            // 'x'. Four-connected ink keeps the two actual glyphs apart.
            var ink = [Bool](repeating: false, count: gray.count)
            for row in rows {
                for i in (row * width + 1)..<((row + 1) * width - 1) {
                    ink[i] = abs(Int(gray[i]) - bg) >= 95
                }
            }
            var boxes: [CGRect] = [], stack: [Int] = []
            let steps = [-width, -1, 1, width]
            for index in ink.indices where ink[index] {
                var left = width, right = 0, top = rows.upperBound, bottom = 0
                stack.append(index)
                ink[index] = false
                while let i = stack.popLast() {
                    let col = i % width, row = i / width
                    left = min(col, left)
                    right = max(col, right)
                    top = min(row, top)
                    bottom = max(row, bottom)
                    for step in steps where ink[i + step] {
                        stack.append(i + step)
                        ink[i + step] = false
                    }
                }
                if bottom > top && right > left {
                    boxes.append(CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1))
                }
            }
            runs = boxes.sorted { $0.midX < $1.midX }
        }

        private var textBox: CGRect? {
            // Include detached horizontal strokes even if no individual
            // component is tall, e.g. the last character in a two-Han name.
            let text = runs.filter { $0.height <= 64 && $0.width >= 2 }
            guard let first = text.first else { return nil }
            var box = first
            for part in text.dropFirst() {
                if part.minX - box.maxX > box.height * 5 { break }
                box = box.union(part)
            }
            return box
        }

        // A detached stroke of a Chinese character can be as small as a
        // dot. A separator is solid in the centre, with clear space above
        // and below it along the text line.
        private func isolated(_ dot: CGRect, line: CGRect) -> Bool {
            let x = Int(dot.midX)
            var fill = 0
            for y in Int(line.minY)..<Int(line.maxY) {
                if y >= Int(dot.minY), y < Int(dot.maxY) {
                    for i in Int(dot.minX)..<Int(dot.maxX) where abs(Int(gray[y * width + i]) - bg) >= 95 {
                        fill += 1
                    }
                } else if abs(Int(gray[y * width + x]) - bg) >= 95 { return false }
            }
            return fill * 5 >= Int(dot.width * dot.height) * 3
        }

        func checkingDots(in title: String) -> String? {
            guard let line = textBox else { return title }
            var dots: [(x: CGFloat, diameter: CGFloat, gap: CGFloat)] = []
            for dot in runs where (3...12).contains(dot.height) && (3...12).contains(dot.width) {
                guard abs(dot.height - dot.width) <= 1, dot.height <= 0.42 * line.height,
                      abs(dot.midY - line.midY) <= 0.17 * line.height,
                      dot.minX > line.minX, dot.maxX < line.maxX, isolated(dot, line: line),
                      let left = runs.last(where: { $0.height >= 12 && $0.midX < dot.minX }),
                      let right = runs.first(where: { $0.height >= 12 && $0.midX > dot.maxX }),
                      left.maxX <= dot.minX + 1, right.minX >= dot.maxX - 1,
                      dot.minX - left.maxX <= 28, right.minX - dot.maxX <= 28 else { continue }
                let diameter = (dot.width + dot.height) / 2
                dots.append(((dot.midX - line.minX) / line.width, diameter, right.minX - left.maxX))
            }
            if dots.isEmpty { return title }
            guard dots.count == 1, title.count <= 160 else {
                return title.filter(ChatAmbientPolicy.middleDots.contains).count == dots.count ? title : nil
            }
            let dot = dots[0]
            // Measure the existing text once. Only change a separator or
            // insert at a glyph boundary. Never replace a letter or digit.
            let attributed = NSAttributedString(string: title, attributes: [.font: NSFont.systemFont(ofSize: 32, weight: .medium)])
            let text = CTLineCreateWithAttributedString(attributed)
            let width = CTLineGetTypographicBounds(text, nil, nil, nil)
            guard width > 0 else { return nil }
            let target = width * dot.x
            // Use advances instead of the tallest character. Parentheses
            // and descenders can add a quarter to the line's ink height.
            let em = 32 * line.width / width
            let mark: Character = dot.gap >= 0.8 * em ? "・" : (dot.diameter < 0.195 * em ? "·" : "•")
            var best: (range: Range<String.Index>, distance: CGFloat)?
            for index in title.indices.dropFirst() {
                let ch = title[index]
                let separator = ChatAmbientPolicy.middleDots.contains(ch) || ch == "." || ch == "-" || ch == " "
                guard separator || ch.isLetter || ch.isNumber else { continue }
                let end = separator ? title.index(after: index) : index
                let a = CTLineGetOffsetForStringIndex(text, index.utf16Offset(in: title), nil)
                let b = CTLineGetOffsetForStringIndex(text, end.utf16Offset(in: title), nil)
                let distance = abs(target - (a + b) / 2)
                if distance < (best?.distance ?? 10) { best = (index..<end, distance) }
            }
            guard let best, best.range.upperBound < title.endIndex else { return nil }
            let revised = title.replacingCharacters(in: best.range, with: String(mark))
            guard revised.filter(ChatAmbientPolicy.middleDots.contains).count == dots.count else { return nil }
            return revised
        }

        /// The stroke can overlap its neighbours in x, so track the isolated
        /// ink across successive rows instead of splitting at blank columns.
        var hasBackslash: Bool {
            guard let first = runs.first, let last = runs.last else { return false }
            let start = max(1, Int(first.minX) + 6)
            let end = min(Int(last.maxX) - 6, start + 420)
            guard start < end else { return false }
            func ink(_ x: Int, _ y: Int) -> Bool {
                abs(Int(gray[y * width + x]) - bg) >= 78
            }
            for y in rows where y + 19 <= rows.upperBound {
                for x in start..<end where ink(x, y) && !ink(x - 1, y) {
                    var left = x, height = 0, stroke = 0
                    for row in y..<min(rows.upperBound, y + 55) {
                        if !ink(left, row) { left += 1 }
                        guard left + 8 < width, ink(left, row), !ink(left - 1, row) else { break }
                        var n = 1
                        while n < 8 && ink(left + n, row) { n += 1 }
                        if height == 0 { stroke = n }
                        guard (2...7).contains(n), abs(stroke - n) <= 1,
                              abs(Double(left - x) - 0.24 * Double(height)) <= 1.7 else { break }
                        height += 1
                    }
                    if height >= 19, left - x >= 4 { return true }
                }
            }
            return false
        }

        func tightCrop(_ image: CGImage) -> CGImage? {
            guard let box = textBox else { return nil }
            let padding = floor(box.height * 0.5)
            return image.cropping(to: box.insetBy(dx: -padding, dy: -padding))
        }

        /// Permit a bounded retry only for two full glyphs separated by
        /// one visible dot. Any other ink (including a suffix) cancels it.
        var shortPairSeparator: String? {
            guard let line = textBox, line.minX >= 4, line.minX <= CGFloat(width) * 0.30,
                  line.maxX < CGFloat(width) * 0.96, (18...48).contains(line.height),
                  (1.9...3.5).contains(line.width / line.height),
                  runs.allSatisfy({ line.contains($0) }) else { return nil }
            let marks = runs.filter {
                (3...12).contains($0.height) && abs($0.height - $0.width) <= 1 &&
                    abs($0.midX - line.midX) <= line.width * 0.08 &&
                    abs($0.midY - line.midY) <= line.height * 0.16 && isolated($0, line: line)
            }
            guard marks.count == 1, let dot = marks.first else { return nil }
            let left = runs.filter { $0.maxX <= dot.minX }.reduce(CGRect.null) { $0.union($1) }
            let right = runs.filter { $0.minX >= dot.maxX }.reduce(CGRect.null) { $0.union($1) }
            guard [left, right].allSatisfy({ !$0.isNull && $0.height >= 0.70 * line.height &&
                (0.65...1.28).contains($0.width / line.height) }),
                runs.allSatisfy({ $0 == dot || left.contains($0) || right.contains($0) }) else { return nil }
            if right.minX - left.maxX > line.height * 0.9 { return "・" }
            return dot.width + dot.height < line.height * 0.43 ? "·" : "•"
        }
    }

    func readShortDottedPair(_ image: CGImage, readings: [ObsItem], background: UInt8,
                             marks: HeaderPunctuation) throws -> String? {
        guard let mark = marks.shortPairSeparator, let clip = marks.tightCrop(image),
              let scaled = upscaleAndPadTile(clip, bgGray: background, padX: 40, padY: 24) else { return nil }
        var agreed: String?
        var count = 0
        func record(_ item: ObsItem) -> Bool {
            let text = item.text.filter { !$0.isWhitespace }
            guard item.confidence >= 0.30, text.count == 2 || text.count == 3,
                  let a = text.first, let b = text.last,
                  [a, b].allSatisfy({ $0.unicodeScalars.count == 1 && $0.unicodeScalars.first?.properties.isIdeographic == true })
            else { return false }
            if text.count == 3, let separator = text.dropFirst().first,
               !"-.".contains(separator), !ChatAmbientPolicy.middleDots.contains(separator) { return false }
            let candidate = String(a) + mark + String(b)
            guard agreed == nil || agreed == candidate else { return false }
            agreed = candidate
            count += 1
            return true
        }
        guard readings.allSatisfy(record) else { return nil }
        for crop in [scaled, clip] {
            guard !isPaused(), !Task.isCancelled else { return nil }
            let items = try runVisionOCR(on: crop, probeGreen: false)
            if items.isEmpty { continue }
            guard items.count == 1, let item = items.first, record(item) else { return nil }
            if item.confidence >= 0.5 || count >= 2 { return agreed }
        }
        return nil
    }

    /// A second script-specific read may correct a single diagonal, never
    /// rewrite any neighbour, Chinese suffix, or the trailing member count.
    func checkingPunctuation(_ title: String, image: CGImage, marks: HeaderPunctuation) throws -> String? {
        guard let title = marks.checkingDots(in: title) else { return nil }
        func latinPrefix(_ input: String) -> String {
            String(input.prefix { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "\\" || $0 == "|") })
        }
        let original = latinPrefix(title)
        guard original.count >= 3, marks.hasBackslash else { return title }
        guard !isPaused(), !Task.isCancelled, let clip = marks.tightCrop(image) else { return nil }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["en-US", "zh-Hans"]
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: clip, options: [:]).perform([request])
        guard !isPaused(), !Task.isCancelled,
              let first = request.results?.min(by: { $0.boundingBox.minX < $1.boundingBox.minX }),
              let recognized = first.topCandidates(1).first else { return nil }
        let latin = latinPrefix(recognized.string)
        if latin == original, latin.contains("\\") { return title }
        let parts = latin.split(separator: "\\", omittingEmptySubsequences: false)
        guard parts.count == 2, let left = parts.first, let right = parts.last,
              !left.isEmpty, right.count >= 2, original.hasPrefix(left), original.hasSuffix(right),
              original.count >= left.count + right.count else { return nil }
        let middle = original.dropFirst(left.count).dropLast(right.count)
        guard middle.count <= 1 || middle == "\\|" || middle == "|\\" else { return nil }
        return latin + title.dropFirst(original.count)
    }
}
