import CoreGraphics
import Foundation

extension NativeWeChatOCRSensor {
    /// The desktop group toolbar is an outlined speech bubble, a chevron, a
    /// call button and three dots. The title crop can cut through that row.
    /// Recognize the entire strip on the full pane, before any text is read.
    private struct ChatToolbar {
        let pixels: RGBABuffer
        let background: Int
        let width: Int
        let height: Int

        init?(_ image: CGImage) {
            guard (54...190).contains(image.height), image.width >= image.height * 3,
                  image.width <= 8192, let pixels = RGBABuffer(cgImage: image),
                  let background = pixels.canvasLuma else { return nil }
            self.pixels = pixels
            self.background = background
            width = image.width
            height = image.height
        }

        private func strength(_ x: Int, _ y: Int) -> Int {
            let i = (y * width + x) * 4
            let r = Int(pixels.bytes[i]), g = Int(pixels.bytes[i + 1]), b = Int(pixels.bytes[i + 2])
            return max(abs(r - background), abs(g - background), abs(b - background))
        }

        private struct Mark {
            let x: Range<Int>
            let y: Range<Int>
            let peak: Int
            let count: Int
            let neutral: Bool
            var midX: Double { Double(x.lowerBound + x.upperBound) * 0.5 }
            var midY: Double { Double(y.lowerBound + y.upperBound) * 0.5 }
            var fill: Double { Double(count) / Double(x.count * y.count) }
        }

        private func marks() -> [Mark] {
            let left = width - height * 5 / 2
            var pieces = [Mark]()
            var start = -1, top = height, bottom = 0, count = 0, peak = 0
            var neutral = true
            for x in left..<width {
                let prior = count
                for y in (height / 7)..<(height - height / 7) {
                    let value = strength(x, y)
                    guard value >= 12 else { continue }
                    let i = 4 * (width * y + x)
                    let r = Int(pixels.bytes[i]), g = Int(pixels.bytes[i + 1]), b = Int(pixels.bytes[i + 2])
                    if max(r, g, b) - min(r, g, b) > 14 { neutral = false }
                    count += 1
                    peak = max(peak, value)
                    top = min(top, y)
                    bottom = max(bottom, y)
                    if start < 0 { start = x }
                }
                if start >= 0 && (prior == count || x == width - 1) {
                    let end = prior == count ? x : x + 1
                    pieces.append(Mark(x: start..<end, y: top..<(bottom + 1), peak: peak, count: count, neutral: neutral))
                    start = -1
                    top = height
                    bottom = 0
                    count = 0
                    peak = 0
                    neutral = true
                }
            }
            return pieces
        }

        private func hasSpeechDots(_ bubble: Mark) -> Bool {
            for y in bubble.y where abs(Double(y) - bubble.midY) <= Double(bubble.y.count) * 0.14 {
                var inside = false, runs = 0
                for x in bubble.x {
                    let on = strength(x, y) >= max(15, bubble.peak / 2)
                    if on && !inside { runs += 1 }
                    inside = on
                }
                if runs == 5 { return true }
            }
            return false
        }

        private func hasChevron(_ arrow: Mark) -> Bool {
            let gap = max(1, arrow.y.count / 4)
            let centre = Int(arrow.midX)
            let span = arrow.x.count / 4
            guard span > 0 else { return false }
            func firstInk(_ column: Int) -> Int {
                arrow.y.first(where: { strength(column, $0) >= max(15, arrow.peak / 3) }) ?? height
            }
            let middle = firstInk(centre)
            return middle < height && firstInk(centre - span) + gap <= middle + 1 &&
                firstInk(centre + span) + gap <= middle + 1
        }

        // Window shadows persist for the full height of the text band.
        // Never erase a shorter mark connected to the edge of the image.
        func rightInset() -> Int {
            let band = (height / 7)..<(height - height / 7)
            for inset in 0...(height / 10) {
                let column = width - 1 - inset
                let misses = band.reduce(0) { $0 + (strength(column, $1) < 12 ? 1 : 0) }
                if misses <= (inset == 0 ? 2 : 0) { continue }
                // At the very top the rounded frame can be one column
                // wider. Require a solid rail underneath that corner.
                let corner = inset >= 2 && inset < height / 10 && misses < band.count &&
                    band.allSatisfy { $0 < height / 5 || strength(column, $0) < 12 }
                return corner ? inset + 1 : inset
            }
            return 0
        }

        // A focused window can have an antialiased arc at the outermost
        // column. Only consider it with a full top rim and a solid frame
        // beneath the arc. Never erase this edge without the entire toolbar.
        private func roundedToolbarEdge(_ mark: Mark) -> Bool {
            let band = (height / 7)..<(height - height / 7)
            guard mark.neutral, mark.x.upperBound == width,
                  mark.x.count >= 5, mark.x.count <= height / 10, mark.y == band else { return false }
            let gaps = band.filter { strength(width - 1, $0) < 12 }
            guard (3...4).contains(gaps.count), gaps.allSatisfy({ $0 < height / 5 }) else { return false }
            // The innermost column may be just the tip of the curve.
            let inner = mark.x.lowerBound
            guard band.allSatisfy({ strength(inner, $0) >= 12 }) ||
                  band.allSatisfy({ $0 < height / 5 || strength(inner, $0) < 12 }) else { return false }
            return ((inner + 1)..<(width - 1)).allSatisfy { x in
                band.allSatisfy { strength(x, $0) >= 12 }
            }
        }

        func leftEdge(inset: Int, rail originalRail: Int) -> Int? {
            var runs = marks()
            var rail = originalRail
            if rail == 0, inset >= 3, runs.count >= 7, let edge = runs.last, roundedToolbarEdge(edge) {
                rail = edge.x.count
            }
            if rail > 0, runs.last?.x == (width - rail)..<width {
                runs.removeLast()
            }
            guard runs.count >= 6 else { return nil }
            let strip = Array(runs.suffix(6))
            let h = Double(height)
            let positions = [2.00, 1.67, 1.15, 0.65, 0.545, 0.435]
            let sizes = [0.305, 0.12, 0.31, 0.058, 0.058, 0.058]
            let peak = strip[0].peak
            guard peak >= 30 else { return nil }
            for (i, mark) in strip.enumerated() {
                let centre = (Double(width) - mark.midX) / h
                let relW = Double(mark.x.count) / h
                guard mark.neutral, abs(mark.peak - peak) <= max(16, peak / 5),
                      abs(centre - positions[i]) <= (i < 3 ? 0.085 : 0.05),
                      abs(mark.midY / h - 0.53) <= 0.05,
                      abs(relW - sizes[i]) <= (i < 3 ? 0.046 : 0.025)
                else { return nil }
            }
            let start = strip[0].x.lowerBound
            guard (runs.dropLast(6).last?.x.upperBound ?? 0) <= start - max(10, height / 6),
                  (0.24...0.33).contains(Double(strip[0].y.count) / h),
                  (0.24...0.33).contains(Double(strip[2].y.count) / h),
                  (0.2...0.65).contains(strip[0].fill), (0.22...0.67).contains(strip[2].fill),
                  (0.045...0.095).contains(Double(strip[1].y.count) / h),
                  hasSpeechDots(strip[0]), hasChevron(strip[1]) else { return nil }
            for dot in strip.suffix(3) {
                guard abs(dot.x.count - dot.y.count) <= 2, dot.fill >= 0.6,
                      abs(dot.midY - strip[4].midY) <= 1.5 else { return nil }
            }
            guard abs(strip[3].midX + strip[5].midX - 2 * strip[4].midX) <= 2 else { return nil }
            // Do not erase unaccounted marks above or below the controls.
            // The rounded frame and the divider occupy the outside pixels.
            for x in start..<(width - rail) {
                let rounded = inset > 0 && rail > 0 && x >= width - height / 6
                let upper = rounded ? height / 7 : inset
                for y in upper..<(height / 7) where strength(x, y) >= 12 { return nil }
                for y in (height - height / 7)..<(height - 1) where strength(x, y) >= 12 { return nil }
            }
            return start
        }

        /// The rounded window's top highlight may extend into the OCR strip
        /// after resampling. Require a full-width rim followed by blank rows.
        func topInset() -> Int {
            let span = 2..<(width - height / 9)
            func hits(_ y: Int) -> Int { span.reduce(0) { $0 + (strength($1, y) >= 12 ? 1 : 0) } }
            // ScreenCaptureKit can leave one translucent row above the rim.
            // Accept the offset only with three consecutive full-width rows.
            func spansPane(_ y: Int) -> Bool { hits(y) * 10 >= span.count * 9 }
            guard spansPane(0) || (1...3).allSatisfy(spansPane) else { return 0 }
            for y in 1...max(3, height / 10) where hits(y) < 4 {
                if hits(y + 1) < 4 { return y }
            }
            return 0
        }
    }

    static func hasCompactToolbar(_ pane: CGImage) -> Bool {
        guard let bar = ChatToolbar(pane) else { return false }
        return bar.leftEdge(inset: bar.topInset(), rail: bar.rightInset()) != nil
    }

    static func excludingGroupToolbar(_ pane: CGImage) -> CGImage {
        guard let bar = ChatToolbar(pane) else { return pane }
        let inset = bar.topInset(), rail = bar.rightInset()
        let left = bar.leftEdge(inset: inset, rail: rail) ?? (pane.width - rail)
        guard inset > 0 || left < pane.width else { return pane }
        guard let ctx = CGContext(data: nil, width: pane.width, height: pane.height, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return pane }
        ctx.draw(pane, in: CGRect(x: 0, y: 0, width: pane.width, height: pane.height))
        let v = CGFloat(bar.background) / 255
        ctx.setFillColor(red: v, green: v, blue: v, alpha: 1)
        ctx.fill(CGRect(x: left, y: 0, width: pane.width - left, height: pane.height))
        if inset > 0 {
            ctx.fill(CGRect(x: 0, y: pane.height - inset, width: pane.width, height: inset))
            if rail > 0 {
                let w = pane.height / 6, h = pane.height / 7
                ctx.fill(CGRect(x: pane.width - w, y: pane.height - h, width: w, height: h))
            }
        }
        return ctx.makeImage() ?? pane
    }
}
