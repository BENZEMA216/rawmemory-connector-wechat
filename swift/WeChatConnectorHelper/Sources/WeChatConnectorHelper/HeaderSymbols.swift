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
    // look for multiple solid shades inside one compact mark.
    private static func hasShadedMark(_ pixels: RGBABuffer, columns: Range<Int>) -> Bool {
        guard (18...64).contains(columns.count), pixels.height > 4,
              let background = pixels.canvasLuma else { return false }
        let w = pixels.width
        let neighbors = [-1, 1, w, -w, -w - 1, w + 1, w - 1, 1 - w]
        var tones = [UInt8]()
        for x in columns.dropFirst().dropLast() {
            for y in 2..<(pixels.height - 2) {
                let i = y * w + x
                let value = pixels.bytes[4 * i]
                guard abs(Int(value) - background) >= 15,
                      neighbors.allSatisfy({ abs(Int(pixels.bytes[4 * (i + $0)]) - Int(value)) < 25 }) else { continue }
                tones.append(value)
            }
        }
        guard tones.count >= 8 else { return false }
        tones.sort()
        let trim = min(1, tones.count / 12)
        // A filled pictograph can retain only slight shading at a small size.
        // Thin strokes need a stronger difference to rule out rasterization.
        let spread = tones.count * 5 >= columns.count * columns.count ? 20 : 56
        return Int(tones[tones.count - trim - 1]) - Int(tones[trim]) >= spread
    }

    static func hasUnresolvedHeaderSymbol(_ image: CGImage, ink: [Bool]) -> Bool {
        guard let pixels = RGBABuffer(cgImage: image), pixels.width == ink.count,
              let runs = colorRuns(pixels, ink: ink) else { return true }
        var controls: [ClosedRange<Int>] = []
        for run in runs {
            guard let left = run.first?.x, let right = run.last?.x,
                  let candidate = Icon(run), headerControls.contains(where: { $0.matches(candidate) })
            else { return true }
            controls.append(left...right)
        }
        var x = 0
        while x < ink.count {
            guard ink[x] else { x += 1; continue }
            let left = x
            while x < ink.count && ink[x] { x += 1 }
            if !controls.contains(where: { $0.overlaps(left...(x - 1)) }),
               hasShadedMark(pixels, columns: left..<x) {
                return true
            }
        }
        return false
    }
}
