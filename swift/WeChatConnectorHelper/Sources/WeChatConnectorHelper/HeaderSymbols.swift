import CoreGraphics
import CoreText
import Foundation

extension NativeWeChatOCRSensor {
    // Vision may omit a whole color glyph. A room with that glyph and a
    // different room consisting of the remaining letters must stay distinct.
    // Keep only small color summaries in memory for the duration of the read.
    private struct ColorMark {
        let x: Int
        let y: Int
        let rgb: SIMD3<Float>
    }

    private struct Icon {
        let aspect: Float
        let cells: [SIMD3<Float>]

        init?(_ marks: [ColorMark]) {
            guard let left = marks.first?.x, let right = marks.last?.x,
                  let top = marks.map(\.y).min(), let bottom = marks.map(\.y).max() else { return nil }
            let w = right - left + 1, h = bottom - top + 1
            aspect = Float(w) / Float(h)
            // Distribute a sample across the nearest normalized grid points
            // so a one-pixel change in the bounds does not flip entire cells.
            var grid = [SIMD3<Float>](repeating: .zero, count: 64)
            for p in marks {
                let x = (Float(p.x - left) + 0.5) * 7 / Float(w)
                let y = (Float(p.y - top) + 0.5) * 7 / Float(h)
                let base = 8 * Int(y) + Int(x)
                let dx = x - floor(x), dy = y - floor(y)
                grid[base] += p.rgb * ((1 - dx) * (1 - dy))
                grid[base + 1] += p.rgb * (dx * (1 - dy))
                grid[base + 8] += p.rgb * ((1 - dx) * dy)
                grid[base + 9] += p.rgb * (dx * dy)
            }
            let scale = 1 / Float(w * h)
            cells = grid.map { $0 * scale }
        }

        func matches(_ other: Icon) -> Bool {
            guard abs(aspect - other.aspect) < 0.14 else { return false }
            var difference: Float = 0, total: Float = 0
            for (a, b) in zip(cells, other.cells) {
                let d = a - b
                difference += abs(d.x) + abs(d.y) + abs(d.z)
                total += (a + b).sum()
            }
            return difference < 0.14 * total
        }
    }

    private static func colorRuns(_ pixels: RGBABuffer, ink: [Bool]? = nil) -> [[ColorMark]]? {
        var groups: [[ColorMark]] = []
        var marks: [ColorMark] = []
        for x in 0..<pixels.width where ink?[x] ?? true {
            for y in 0..<pixels.height {
                let i = 4 * (y * pixels.width + x)
                let r = Int(pixels.bytes[i]), g = Int(pixels.bytes[i + 1]), b = Int(pixels.bytes[i + 2])
                guard max(r, g, b) - min(r, g, b) >= 48 else { continue }
                if let last = marks.last, x - last.x > 5 {
                    if marks.count >= 54 { groups.append(marks) }
                    marks = []
                }
                guard groups.count < 5, marks.count < 4096 else { return nil }
                marks.append(ColorMark(x: x, y: y, rgb: SIMD3(Float(r), Float(g), Float(b)) / 255))
            }
        }
        if marks.count >= 54 { groups.append(marks) }
        return groups
    }

    // Render the few supported controls with the local system font. Neither
    // a similar hue nor a missing OCR token alone can identify a control.
    private static let headerControls = [32, 40].flatMap { size in
        ["🔔", "🔕", "📌"].compactMap { controlIcon($0, size: CGFloat(size)) }
    }

    private static func controlIcon(_ text: String, size: CGFloat) -> Icon? {
        guard let ctx = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        let font = CTFontCreateWithName("AppleColorEmoji" as CFString, size, nil)
        let attrs = [NSAttributedString.Key(kCTFontAttributeName as String): font]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        ctx.textPosition = CGPoint(x: 12, y: 20)
        CTLineDraw(line, ctx)
        guard let image = ctx.makeImage(), let pixels = RGBABuffer(cgImage: image),
              let run = colorRuns(pixels)?.first else { return nil }
        return Icon(run)
    }

    // A monochrome pictograph can also disappear between two words. Text
    // strokes have a uniform interior tone. Ignore antialiased edges and
    // inter-stroke valleys, and look for multiple solid shades inside one compact mark.
    private static func hasShadedMark(_ pixels: RGBABuffer, columns: Range<Int>) -> Bool {
        guard (18...64).contains(columns.count), pixels.height > 4,
              let background = pixels.canvasLuma else { return false }
        let w = pixels.width, h = pixels.height
        @inline(__always)
        func luma(_ index: Int) -> Int {
            let offset = 4 * index
            return (Int(pixels.bytes[offset]) + Int(pixels.bytes[offset + 1]) + Int(pixels.bytes[offset + 2])) / 3
        }
        var peak = 0
        var top = h
        var bottom = -1
        var maxChroma = 0
        var chroma32 = 0
        var chroma48 = 0
        for x in columns {
            for y in 2..<(h - 2) {
                let offset = 4 * (y * w + x)
                let r = Int(pixels.bytes[offset]), g = Int(pixels.bytes[offset + 1]), b = Int(pixels.bytes[offset + 2])
                let contrast = abs((r + g + b) / 3 - background)
                let chroma = max(r, max(g, b)) - min(r, min(g, b))
                if chroma > maxChroma { maxChroma = chroma }
                if chroma >= 32 { chroma32 += 1 }
                if chroma >= 48 { chroma48 += 1 }
                if contrast >= 14 || chroma >= 24 {
                    if contrast > peak { peak = contrast }
                    if y < top { top = y }
                    if y > bottom { bottom = y }
                }
            }
        }
        guard peak >= 15, bottom >= top else { return false }
        // Localized chroma inside a non-control run cannot come from neutral or
        // slightly off-white text even when split across gaps smaller than colorRuns.
        if maxChroma >= 48 && (chroma32 >= 18 || chroma48 >= 10) {
            return true
        }
        let runWidth = columns.count
        let boxHeight = bottom - top + 1
        let oppThresh = max(12, peak / 9)
        let neutralMinContrast = max(15, peak / 2)
        // Scale local flatness to foreground contrast so low/medium-contrast neutral
        // grey antialiasing does not flood the interior sample set.
        let flatTol = min(25, max(4, peak / 6))
        let strictTol = min(19, max(4, peak / 9))
        let neighbors = [-1, 1, w, -w, -w - 1, w + 1, w - 1, 1 - w]
        var aboveBg = 0
        var belowBg = 0
        var neutralStrong = 0
        var strictSquare = 0
        var strictRow = [Int](repeating: 0, count: runWidth + 1)
        var tones = [Int]()
        var strictTones = [Int]()

        func isStrokeValley(x: Int, y: Int, index: Int, contrast: Int) -> Bool {
            // 1-to-2px background gaps pinched between parallel CJK strokes blur to
            // intermediate luma under font smoothing or display scaling.
            if y >= 3 && y + 3 < h {
                let u1 = abs(luma(index - w) - background), d1 = abs(luma(index + w) - background)
                let u2 = abs(luma(index - 2 * w) - background), d2 = abs(luma(index + 2 * w) - background)
                let u3 = abs(luma(index - 3 * w) - background), d3 = abs(luma(index + 3 * w) - background)
                if (u1 > contrast || u2 > contrast) && (d1 > contrast || d2 > contrast) &&
                    min(max(u2, u3), max(d2, d3)) >= contrast + flatTol {
                    return true
                }
            }
            if x >= columns.lowerBound + 3 && x + 3 < columns.upperBound {
                let l1 = abs(luma(index - 1) - background), r1 = abs(luma(index + 1) - background)
                let l2 = abs(luma(index - 2) - background), r2 = abs(luma(index + 2) - background)
                let l3 = abs(luma(index - 3) - background), r3 = abs(luma(index + 3) - background)
                if (l1 > contrast || l2 > contrast) && (r1 > contrast || r2 > contrast) &&
                    min(max(l2, l3), max(r2, r3)) >= contrast + flatTol {
                    return true
                }
            }
            return false
        }

        for y in max(2, top)...min(h - 3, bottom) {
            var prevStrict = 0
            for xi in 0..<runWidth {
                let x = columns.lowerBound + xi
                let i = y * w + x
                let offset = 4 * i
                let r = Int(pixels.bytes[offset]), g = Int(pixels.bytes[offset + 1]), b = Int(pixels.bytes[offset + 2])
                let value = (r + g + b) / 3
                let signedContrast = value - background
                let contrast = abs(signedContrast)
                if signedContrast >= oppThresh { aboveBg += 1 }
                else if signedContrast <= -oppThresh { belowBg += 1 }
                if contrast >= neutralMinContrast && (max(r, max(g, b)) - min(r, min(g, b))) <= 12 {
                    neutralStrong += 1
                }
                var isStrictFlat = false
                if contrast >= 15 && x > columns.lowerBound && x + 1 < columns.upperBound {
                    var maxDiff = 0
                    for offset in neighbors {
                        let diff = abs(luma(i + offset) - value)
                        if diff > maxDiff { maxDiff = diff }
                    }
                    if maxDiff < flatTol && !isStrokeValley(x: x, y: y, index: i, contrast: contrast) {
                        tones.append(value)
                        if maxDiff < strictTol {
                            strictTones.append(value)
                            isStrictFlat = true
                        }
                    }
                }
                let aboveStrict = strictRow[xi + 1]
                if isStrictFlat {
                    let side = min(prevStrict, min(strictRow[xi], aboveStrict)) + 1
                    strictRow[xi + 1] = side
                    if side > strictSquare { strictSquare = side }
                } else {
                    strictRow[xi + 1] = 0
                }
                prevStrict = aboveStrict
            }
        }
        // Chromatic heterogeneity (both neutral core and localized color accent)
        // rules out uniformly tinted monochrome text while catching tinted monochrome emojis.
        if maxChroma >= 36 && chroma32 >= 6 && neutralStrong >= 24 {
            return true
        }
        // Monochrome text on a flat header stays on one side of canvas background luma;
        // peak/9 with >= 7 opposing pixels stays well above bicubic resampling ringing.
        if min(aboveBg, belowBg) >= 7 {
            return true
        }
        // A solid filled geometric interior (e.g. square, circle, heart pictograph)
        // cannot be produced by stroked header text glyphs.
        let minDim = min(runWidth, boxHeight)
        if strictSquare >= 11 && strictSquare * 5 >= minDim * 2 && strictTones.count * 4 >= runWidth * boxHeight {
            return true
        }
        // A filled pictograph can retain only slight shading at a small size,
        // but must show real interior variation rather than flat-stroke AA tails.
        if strictTones.count >= 8 {
            strictTones.sort()
            let count = strictTones.count
            let qTrim = max(1, count / 10)
            let lo = strictTones[1], hi = strictTones[count - 2]
            let median = strictTones[count / 2]
            let qDiff = strictTones[count - qTrim - 1] - strictTones[qTrim]
            let medGap = min(hi - median, median - lo)
            if count * 5 >= runWidth * runWidth,
               hi - lo >= 20 && (qDiff >= 20 || (qDiff >= 10 && medGap >= 2)) {
                return true
            }
            if count >= 40 && count * 14 >= runWidth * boxHeight {
                let q20Trim = max(1, count / 5)
                let q20Diff = strictTones[count - q20Trim - 1] - strictTones[q20Trim]
                if hi - lo >= 24 && qDiff >= 20 && qDiff * 5 >= peak && q20Diff >= 8 && medGap >= 8 {
                    return true
                }
            }
        }
        // Thin strokes need a stronger difference and a genuinely distinct shade
        // to rule out rasterization and display resampling attenuation.
        guard tones.count >= 8 else { return false }
        tones.sort()
        let trim = tones.count / 20
        let lo = tones[trim], hi = tones[tones.count - trim - 1]
        let diff = hi - lo
        guard diff >= 56 else { return false }
        let minContrast = min(abs(lo - background), abs(hi - background))
        return diff * 5 >= peak * 2 || minContrast * 5 <= peak * 2 || (diff >= 64 && minContrast * 9 <= peak * 5)
    }

    static func hasUnresolvedHeaderSymbol(_ image: CGImage, ink: [Bool]) -> Bool {
        verifiedHeaderControlColumns(image, ink: ink) == nil
    }

    /// Give later checks the exact same control ranges. Nil means an
    /// unrecognized symbol, an empty list means ordinary text only.
    static func verifiedHeaderControlColumns(_ image: CGImage, ink: [Bool]) -> [ClosedRange<Int>]? {
        guard let pixels = RGBABuffer(cgImage: image), pixels.width == ink.count,
              let runs = colorRuns(pixels, ink: ink) else { return nil }
        var controls: [ClosedRange<Int>] = []
        for run in runs {
            guard let left = run.first?.x, let right = run.last?.x,
                  let candidate = Icon(run), headerControls.contains(where: { $0.matches(candidate) })
            else { return nil }
            controls.append(left...right)
        }
        var x = 0
        while x < ink.count {
            guard ink[x] else { x += 1; continue }
            let left = x
            while x < ink.count && ink[x] { x += 1 }
            if !controls.contains(where: { $0.overlaps(left...(x - 1)) }),
               hasShadedMark(pixels, columns: left..<x) {
                return nil
            }
        }
        return controls
    }
}
