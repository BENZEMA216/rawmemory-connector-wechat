import AppKit

extension NativeWeChatOCRSensor {
    /// Compare a single isolated mark with a locally rendered system control.
    /// A text suffix that happens to look like the OCR of a pin is still text.
    private struct HeaderMark {
        let aspect: Float
        let cells: [Float]
        let contrast: Int

        init?(_ pixels: RGBABuffer, columns: Range<Int>, background: Int?) {
            var raw = [(x: Int, y: Int, strength: Int)]()
            var peak = 0
            let minRead = background == nil ? 12 : 6
            for x in columns {
                for y in 0..<pixels.height {
                    let i = (y * pixels.width + x) * 4
                    let strength: Int
                    if let background {
                        let r = Int(pixels.bytes[i]), g = Int(pixels.bytes[i + 1]), b = Int(pixels.bytes[i + 2])
                        guard max(r, g, b) - min(r, g, b) < 16 else { return nil }
                        strength = abs((r + g + b) / 3 - background)
                    } else {
                        strength = Int(pixels.bytes[i + 3])
                    }
                    guard strength >= minRead else { continue }
                    raw.append((x, y, strength))
                    peak = max(peak, strength)
                }
            }
            guard peak >= (background == nil ? 42 : 22) else { return nil }
            let floorStrength = background == nil ? 12 : min(12, max(6, peak / 4))
            var samples = [(x: Int, y: Int, strength: Int)]()
            samples.reserveCapacity(raw.count)
            var top = pixels.height, bottom = 0, totalStrength = 0
            for item in raw where item.strength >= floorStrength {
                samples.append(item)
                totalStrength += item.strength
                top = min(top, item.y)
                bottom = max(bottom, item.y)
            }
            guard totalStrength > 0, let first = samples.first, let last = samples.last else { return nil }
            let w = last.x - first.x + 1, h = bottom - top + 1
            guard w >= 12, h >= 10 else { return nil }
            contrast = peak
            aspect = Float(w) / Float(h)
            var grid = [Float](repeating: 0, count: 16 * 16)
            let denom = Float(totalStrength)
            for (x, y, strength) in samples {
                let u = (Float(x - first.x) + 0.5) * 15 / Float(w)
                let v = (Float(y - top) + 0.5) * 15 / Float(h)
                let index = Int(v) * 16 + Int(u)
                let dx = u - floor(u), dy = v - floor(v)
                let value = Float(strength) / denom
                grid[index] += value * (1 - dx) * (1 - dy)
                grid[index + 1] += value * dx * (1 - dy)
                grid[index + 16] += value * (1 - dx) * dy
                grid[index + 17] += value * dx * dy
            }
            cells = grid
        }

        func matches(_ other: Self, tolerance: Float = 0.17) -> Bool {
            guard abs(aspect - other.aspect) < 0.12 else { return false }
            var difference: Float = 0, mass: Float = 0
            for (a, b) in zip(cells, other.cells) {
                difference += abs(a - b)
                mass += a + b
            }
            return difference < tolerance * mass
        }

        // A stroked bell can have a different outline from the system font,
        // but its diagonal slash must still run through the entire icon.
        var hasSlash: Bool {
            let maxCell = cells.max() ?? 0
            return (1...14).allSatisfy { i in
                let index = i * 17
                return max(cells[index - 1], cells[index], cells[index + 1]) >= 0.25 * maxCell
            }
        }

        static func templates(_ names: [String]) -> [Self] {
            let weights: [NSFont.Weight] = [.light, .regular, .medium, .semibold]
            return names.flatMap { name in
                weights.flatMap { weight in
                    [24, 32].compactMap { control(name, size: CGFloat($0), weight: weight) }
                }
            }
        }

        private static func control(_ name: String, size: CGFloat, weight: NSFont.Weight) -> Self? {
            let config = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
            guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config),
                  let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
                  let pixels = RGBABuffer(cgImage: cg) else { return nil }
            return Self(pixels, columns: 0..<pixels.width, background: nil)
        }
    }

    private static let mute = HeaderMark.templates(["bell.slash"])
    private static let indicators = HeaderMark.templates(["bell.slash.fill", "speaker.slash", "speaker.slash.fill",
                                                         "pin", "pin.fill"])
    private static let toolbar = HeaderMark.templates(["phone", "phone.fill", "video", "video.fill", "magnifyingglass",
                                                      "person.2", "person.2.fill"])

    /// Classify from the right edge, never inside a word. Use the complete
    /// pane so the usual right margin cannot slice a toolbar button in half.
    static func excludingHeaderControls(_ pane: CGImage, cropWidth: Int) -> CGImage? {
        let rect = CGRect(x: 0, y: 0, width: cropWidth, height: pane.height)
        guard cropWidth > 0, cropWidth <= pane.width, pane.height > 4,
              let original = pane.cropping(to: rect), let pixels = RGBABuffer(cgImage: pane),
              let bg = pixels.canvasLuma else { return nil }
        var ink = [Bool](repeating: false, count: pane.width)
        for x in ink.indices {
            for y in 2..<(pane.height - 2) {
                let i = 4 * (y * pane.width + x)
                if abs(Int(pixels.bytes[i + 1]) - bg) >= 12 || abs(Int(pixels.bytes[i]) - bg) >= 12 ||
                    abs(Int(pixels.bytes[i + 2]) - bg) >= 12 {
                    ink[x] = true
                    break
                }
            }
        }
        var limit = cropWidth
        var controls = [Range<Int>]()
        // Up to two call buttons and two status icons. Stop at the first
        // unrecognized run, even if Vision failed to give it a text box.
        for _ in 0..<4 {
            guard let last = ink[..<limit].lastIndex(of: true) else { break }
            // Bridge 1-2px internal blank gaps inside split icons (e.g. `video.fill`)
            // while still enforcing >= 7px separation from the preceding title run.
            var end = ink[last...].firstIndex(of: false) ?? pane.width
            while let next = ink[end...].firstIndex(of: true), next - end <= 2 {
                end = ink[next...].firstIndex(of: false) ?? pane.width
            }
            var start = (ink[..<last].lastIndex(of: false) ?? -1) + 1
            while let prev = ink[..<start].lastIndex(of: true), start - prev - 1 <= 2 {
                start = (ink[..<prev].lastIndex(of: false) ?? -1) + 1
            }
            guard (13...54).contains(end - start),
                  let before = ink[..<start].lastIndex(of: true), start - before >= 7,
                  let mark = HeaderMark(pixels, columns: start..<end, background: bg)
            else { break }
            let inToolbar = start > pane.width * 3 / 5 && start > pane.width - 290 && start - before >= 18
            let softSlash = mark.contrast * 5 < max(bg, 255 - bg) * 4 && mark.hasSlash
            guard (inToolbar && toolbar.contains { mark.matches($0) }) ||
                indicators.contains(where: { mark.matches($0) }) ||
                mute.contains(where: { mark.matches($0, tolerance: softSlash ? 0.255 : 0.17) })
            else { break }
            controls.append(start..<end)
            limit = start
        }
        guard limit < cropWidth else { return original }
        guard let ctx = CGContext(data: nil, width: cropWidth, height: pane.height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.draw(original, in: rect)
        ctx.setFillColor(gray: CGFloat(bg) / 255, alpha: 1)
        for columns in controls {
            ctx.fill(CGRect(x: columns.lowerBound, y: 0, width: columns.count, height: pane.height))
        }
        return ctx.makeImage()
    }
}
