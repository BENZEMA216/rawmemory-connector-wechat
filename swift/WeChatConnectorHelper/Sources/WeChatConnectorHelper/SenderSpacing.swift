import AppKit

extension NativeWeChatOCRSensor {
    /// Once a long mixed-script label has been read, check spaces against that
    /// same label's pixels. The order and spelling of its characters are fixed.
    /// A scaled capture will almost never match a font bitmap byte for byte.
    enum SenderSpacing {
        private struct Strip {
            let width: Int
            let contrast: [UInt8]
            let peak: Int
            let ink: [Bool]

            init?(_ buffer: RGBABuffer, box: CGRect) {
                guard !box.isEmpty, buffer.area.contains(box),
                      let canvas = buffer.canvasLuma,
                      let bounds = localPixelBounds(for: box, in: buffer) else { return nil }
                let x0 = bounds.left - 5, y0 = bounds.top - 5
                let x1 = bounds.right + 5, y1 = bounds.bottom + 5
                guard x0 >= 0, y0 >= 0, x1 < buffer.width, y1 < buffer.height,
                      x1 - x0 < 1300, y1 - y0 < 126 else { return nil }
                width = x1 - x0 + 1
                var values = [UInt8]()
                values.reserveCapacity(width * (y1 - y0 + 1))
                var highest = 0
                for y in y0...y1 {
                    for x in x0...x1 {
                        let i = 4 * (y * buffer.width + x)
                        let g = Int(buffer.bytes[i + 1])
                        let delta = abs(g - canvas)
                        if delta > 12 {
                            guard abs(Int(buffer.bytes[i]) - g) < 16,
                                  abs(Int(buffer.bytes[i + 2]) - g) < 16 else { return nil }
                        }
                        highest = max(highest, delta)
                        values.append(UInt8(delta))
                    }
                }
                guard highest > 28 else { return nil }
                var columns = [Bool](repeating: false, count: width)
                for i in values.indices where Int(values[i]) * 4 > highest { columns[i % width] = true }
                peak = highest
                contrast = values
                ink = columns
            }

            func bounds(_ columns: Range<Int>) -> CGRect? {
                guard columns.lowerBound >= 0, columns.upperBound <= width,
                      let left = columns.first(where: { ink[$0] }),
                      let right = columns.last(where: { ink[$0] }) else { return nil }
                let height = contrast.count / width
                var top = height, bottom = 0
                for y in 0..<height {
                    if (left...right).contains(where: { Int(contrast[y * width + $0]) * 4 > peak }) {
                        top = min(top, y)
                        bottom = y
                    }
                }
                guard left > 0, right < width - 1, top > 0, bottom < height - 1, bottom >= top else { return nil }
                return CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
            }

            // Pool each glyph into an 8 x 8 grid. Spread each sample between
            // its neighbouring cells to avoid a jump during fractional zoom.
            func shape(_ box: CGRect) -> [Float] {
                let side = 8
                var cells = [Float](repeating: 0, count: side * side)
                let w = Int(box.width), h = Int(box.height)
                for y in 0..<h {
                    let row = (y + Int(box.minY)) * width + Int(box.minX)
                    let v = Float((2 * y + 1) * side) / Float(2 * h) - 0.5
                    let y0 = Int(floor(v)), dy = v - Float(y0)
                    for x in 0..<w {
                        let sample = Float(contrast[row + x])
                        let u = Float((2 * x + 1) * side) / Float(2 * w) - 0.5
                        let x0 = Int(floor(u)), dx = u - Float(x0)
                        for yy in 0...1 {
                            for xx in 0...1 {
                                let r = min(side - 1, max(0, y0 + yy))
                                let c = min(side - 1, max(0, x0 + xx))
                                cells[r * side + c] += sample * (xx == 1 ? dx : 1 - dx) * (yy == 1 ? dy : 1 - dy)
                            }
                        }
                    }
                }
                let factor = Float(side * side) / Float(w * h * peak)
                return cells.map { min(1, $0 * factor) }
            }
        }

        /// One rendering, one cell per scalar. The expected width includes
        /// the font's side bearings. There is no list of names or image cache.
        private static func render(_ letters: [Character]) -> (Strip, [CGFloat])? {
            let width = 84 * letters.count + 40, height = 104
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            let font = NSFont.systemFont(ofSize: 48)
            var advances = [CGFloat]()
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            for (i, letter) in letters.enumerated() {
                let sample = NSAttributedString(string: String(letter),
                                                attributes: [.font: font, .foregroundColor: NSColor.white])
                advances.append(sample.size().width)
                sample.draw(at: CGPoint(x: 20 + i * 84, y: 16))
            }
            NSGraphicsContext.restoreGraphicsState()
            let box = CGRect(x: 10 / CGFloat(width), y: 0.09, width: 1 - 19 / CGFloat(width), height: 0.82)
            guard let image = context.makeImage(), let buffer = RGBABuffer(cgImage: image),
                  let reference = Strip(buffer, box: box) else { return nil }
            return (reference, advances)
        }

        static func checked(_ name: String, at box: CGRect, in pixels: RGBABuffer) -> String? {
            guard !Task.isCancelled, (2...18).contains(name.count), !name.contains("  ") else { return nil }
            let letters = Array(name.filter { $0 != " " })
            let short = (2...3).contains(letters.count) && letters.last?.isASCII == true &&
                letters.dropLast().allSatisfy { !$0.isASCII }
            guard short || (6...14).contains(letters.count),
                  letters.contains(where: { $0.isASCII && $0.isNumber }),
                  short || letters.filter({ !$0.isASCII }).count >= 3,
                  !letters[0].isASCII || letters[0].isUppercase,
                  letters.enumerated().allSatisfy({ i, ch in
                      ch.isASCII ? ch.isNumber || (!short && i == 0 && ch.isUppercase) :
                          ch.unicodeScalars.count == 1 && ch.unicodeScalars.first?.properties.isIdeographic == true
                  }),
                  let scan = Strip(pixels, box: box), let area = scan.bounds(0..<scan.width),
                  (16...72).contains(area.height), let (reference, advances) = render(letters),
                  let refArea = reference.bounds(0..<reference.width) else { return nil }

            let scale = area.height / refArea.height
            let em = 48 * scale
            let ends = scan.ink.indices.filter { $0 + 1 < scan.width && scan.ink[$0] && !scan.ink[$0 + 1] }
            var start = Int(area.minX)
            var origins = [(x: CGFloat, offset: CGFloat)]()
            var observed: CGFloat = 0, model: CGFloat = 0
            var totalError: Float = 0
            for i in letters.indices {
                // Prefer the first column break that fits this glyph, not
                // the first white column between radicals of a Han character.
                let origin = 15 + 84 * i
                guard !Task.isCancelled,
                      let sample = reference.bounds(origin..<(origin + 76)) else { return nil }
                let expectedEnd = CGFloat(start - 1) + sample.width * scale
                guard let end = ends.filter({ $0 >= start }).min(by: {
                    abs(CGFloat($0) - expectedEnd) < abs(CGFloat($1) - expectedEnd)
                }), let actual = scan.bounds(start..<(end + 1)),
                    abs(sample.width * scale - actual.width) < max(2.2, em * 0.14),
                    abs(sample.height * scale - actual.height) < max(2.2, em * 0.14),
                    abs((sample.midY - refArea.minY) / refArea.height - (actual.midY - area.minY) / area.height) < 0.09
                else { return nil }
                // A single horizontal stroke may be just one pixel high.
                // Its size, centre and baseline are more stable than its grid.
                if !(sample.height < refArea.height * 0.16 && actual.height < area.height * 0.16) {
                    let error = zip(scan.shape(actual), reference.shape(sample)).reduce(Float(0)) {
                        $0 + ($1.0 - $1.1) * ($1.0 - $1.1)
                    } / 64
                    guard error <= 0.035 else { return nil }
                    totalError += error
                }
                if !letters[i].isASCII {
                    if sample.height > 32 {
                        observed += actual.height
                        model += sample.height
                    }
                    if sample.width > 32 {
                        observed += actual.width
                        model += sample.width
                    }
                }
                origins.append((actual.midX, sample.midX - CGFloat(origin)))
                start = scan.ink[(end + 1)...].firstIndex(of: true) ?? scan.width
            }
            guard start == scan.width, totalError <= 0.022 * Float(letters.count) else { return nil }
            guard model > 0, observed > 0 else { return nil }
            // Pool width and height over full-size Han strokes. A single
            // pixel of resampling error otherwise looks like tracking.
            let measured = observed / model
            let gaps = (1..<letters.count).map { i -> CGFloat in
                let distance = (origins[i].x - origins[i - 1].x) / measured
                let expected = advances[i - 1] - origins[i - 1].offset + origins[i].offset
                return (distance - expected) / 48
            }
            return insertingSpaces(letters, gaps: gaps)
        }

        private static func insertingSpaces(_ letters: [Character], gaps: [CGFloat]) -> String? {
            // CJK fonts can add a little tracking around digits. Compare
            // those gaps with the other script changes in this label. In
            // the overlap between tracking and word space, keep the OCR.
            let trailing = gaps.indices.filter {
                letters[$0].isASCII && letters[$0].isNumber && !letters[$0 + 1].isASCII
            }
            let compact = trailing.count >= 2 && trailing.allSatisfy { gaps[$0] < 0.09 }
            // With only one Han glyph there are fewer measurements of
            // the font size. Widen the uncertain interval in that case.
            let close = letters.count == 3 || compact ? 0.17 : 0.15
            var value = String(letters[0])
            for (i, gap) in gaps.enumerated() {
                guard gap > -0.105, gap <= 0.40 else { return nil }
                if letters[i].isASCII != letters[i + 1].isASCII {
                    if gap > 0.19 {
                        guard !letters[i].isASCII || !letters[i].isNumber || gap >= 0.3 else { return nil }
                        value.append(" ")
                    } else if gap > close {
                        return nil
                    }
                } else if letters[i].isASCII {
                    guard gap < 0.09 else { return nil }
                } else if gap >= 0.14 {
                    value.append(" ")
                } else if gap > 0.09 {
                    return nil
                }
                value.append(letters[i + 1])
            }
            return value
        }
    }
}
