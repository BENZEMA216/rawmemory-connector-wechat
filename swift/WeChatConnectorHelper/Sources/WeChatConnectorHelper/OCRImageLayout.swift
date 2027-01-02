import CoreGraphics
import CryptoKit
import Foundation
import Vision

extension NativeWeChatOCRSensor {
    private func estimatePaneLeft(width: Int, hasSidebar: Bool) -> Double {
        guard hasSidebar else { return 0.02 }
        let logicalW = width >= 900 ? Double(width) / 2.0 : Double(width)
        return min(0.54, max(0.08, 310.0 / max(1.0, logicalW)))
    }

    /// Detect when a wide standalone chat window has no sidebar (uniform canvas and full-width header/composer rule).
    private func looksLikeSinglePaneWithoutSidebar(_ image: CGImage) -> Bool {
        let sampleW = 160
        let sampleH = min(196, image.height)
        guard image.width >= 600, image.height >= 400, sampleH >= 150,
              let strip = image.cropping(to: CGRect(x: 0, y: 0, width: image.width, height: sampleH)),
              let ctx = CGContext(
                  data: nil, width: sampleW, height: sampleH, bitsPerComponent: 8,
                  bytesPerRow: sampleW, space: CGColorSpaceCreateDeviceGray(),
                  bitmapInfo: CGImageAlphaInfo.none.rawValue
              ),
              let pixels = ctx.data?.assumingMemoryBound(to: UInt8.self)
        else { return false }
        ctx.interpolationQuality = .medium
        ctx.draw(strip, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))

        // A main window's dark icon rail produces a large luma drop near the far-left edge.
        // Use the median edge color. A close button or toolbar icon can
        // cover a single sample and look like a sidebar in a detached window.
        func edgeLuma(_ column: Int) -> Int {
            let rows = [10, 24, 40, 56, 72, 88, 104]
            return Int(rows.map { pixels[$0 * sampleW + column] }.sorted()[rows.count / 2])
        }
        guard abs(edgeLuma(4) - edgeLuma(sampleW - 8)) <= 12 else { return false }

        let maxRow = min(184, sampleH - 4)
        for row in 72...maxRow {
            var leftHits = 0
            for col in 6..<26 {
                let offset = row * sampleW + col
                if abs(Int(pixels[offset]) - Int(pixels[offset - 3 * sampleW])) >= 3 { leftHits += 1 }
            }
            guard leftHits * 10 >= 20 * 9 else { continue }
            var rightHits = 0
            var lumSum = 0
            var lumSqSum = 0
            for col in 80..<(sampleW - 4) {
                let offset = row * sampleW + col
                let cur = Int(pixels[offset])
                if abs(cur - Int(pixels[offset - 3 * sampleW])) >= 3 { rightHits += 1 }
                lumSum += cur
                lumSqSum += cur * cur
            }
            let rightSpan = (sampleW - 4) - 80
            if rightHits * 10 >= rightSpan * 9 {
                let mean = Double(lumSum) / Double(rightSpan)
                let variance = max(0.0, Double(lumSqSum) / Double(rightSpan) - mean * mean)
                if variance <= 35.0 { return true }
            }
        }
        return false
    }

    /// Verify a subtle vertical edge continues through both top header and bottom composer bands,
    /// separating true WeChat sidebar dividers from tall body cards in detached windows.
    private func subtleDividerSpansHeaderAndComposer(_ image: CGImage, absX: Int) -> Bool {
        let stripX = max(0, absX - 5)
        let stripEnd = min(image.width, absX + 6)
        let stripW = stripEnd - stripX
        let center = absX - stripX
        guard stripW >= 7, center >= 2, center < stripW - 2 else { return false }

        func bandContinues(yStart: Int, yEnd: Int) -> Bool {
            let bandH = yEnd - yStart
            guard bandH >= 24,
                  let strip = image.cropping(to: CGRect(x: stripX, y: yStart, width: stripW, height: bandH))
            else { return false }
            var gray = [UInt8](repeating: 0, count: stripW * bandH)
            guard let ctx = CGContext(
                data: &gray, width: stripW, height: bandH, bitsPerComponent: 8,
                bytesPerRow: stripW, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            ctx.draw(strip, in: CGRect(x: 0, y: 0, width: stripW, height: bandH))

            let minCol = max(2, center - 2)
            let maxCol = min(stripW - 3, center + 2)
            for cx in minCol...maxCol {
                var hits = 0
                var lumSum = 0
                var lumSqSum = 0
                for y in 0..<bandH {
                    let rowOff = y * stripW
                    let c = Int(gray[rowOff + cx])
                    let l = Int(gray[rowOff + cx - 2])
                    let r = Int(gray[rowOff + cx + 2])
                    if abs(c - l) >= 3 || abs(c - r) >= 3 || abs(l - r) >= 3 {
                        hits += 1
                    }
                    lumSum += c
                    lumSqSum += c * c
                }
                if hits * 100 >= bandH * 75 {
                    let mean = Double(lumSum) / Double(bandH)
                    let variance = max(0.0, Double(lumSqSum) / Double(bandH) - mean * mean)
                    if variance <= 36.0 { return true }
                }
            }
            return false
        }

        let topEnd = min(96, image.height / 8)
        let bottomStart = max(image.height * 84 / 100, image.height - 160)
        let bottomEnd = image.height - 8
        return bandContinues(yStart: 8, yEnd: topEnd) && bandContinues(yStart: bottomStart, yEnd: bottomEnd)
    }

    /// Detect the vertical 1px/2px separator column between WeChat's chat-list sidebar and right chat pane in <1ms.
    func detectPaneLeft(cgImage: CGImage, hasSidebar: Bool) -> Double {
        let fallback = estimatePaneLeft(width: cgImage.width, hasSidebar: hasSidebar)
        guard hasSidebar, cgImage.width >= 600, cgImage.height >= 400 else { return fallback }
        // Start past WeChat's ~60pt (120px at 2x) far-left icon rail while still reaching narrow sidebars on 4K/5K/6K displays.
        let cropX = max(Int(Double(cgImage.width) * 0.07), min(Int(Double(cgImage.width) * 0.18), 260))
        let cropMaxX = min(Int(Double(cgImage.width) * 0.56), max(Int(Double(cgImage.width) * 0.30), 1160))
        let cropW = cropMaxX - cropX
        let cropY = Int(Double(cgImage.height) * 0.16)
        let cropH = Int(Double(cgImage.height) * 0.78) - cropY
        guard cropW >= 32, cropH >= 32,
              let band = cgImage.cropping(to: CGRect(x: cropX, y: cropY, width: cropW, height: cropH))
        else { return fallback }

        // Keep horizontal resolution near 1:1 so 1px/2px Retina dividers do not blur away on wide windows.
        let sampleW = min(cropW, 1280)
        let sampleH = min(cropH, 80)
        var gray = [UInt8](repeating: 0, count: sampleW * sampleH)
        let cs = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &gray, width: sampleW, height: sampleH, bitsPerComponent: 8,
            bytesPerRow: sampleW, space: cs, bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return fallback }
        ctx.interpolationQuality = .medium
        ctx.draw(band, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))

        var bestX = -1
        var bestScore = 0.0
        var subtleRuns: [(x: Int, score: Double)] = []
        for x in 2..<(sampleW - 2) {
            var edgeHits = 0
            var immHits = 0
            var subtleHits = 0
            var subtleImmHits = 0
            var lumSum = 0
            var lumSqSum = 0
            for y in 0..<sampleH {
                let rowOff = y * sampleW
                let c = Int(gray[rowOff + x])
                let l = Int(gray[rowOff + x - 2])
                let r = Int(gray[rowOff + x + 2])
                let l1 = Int(gray[rowOff + x - 1])
                let r1 = Int(gray[rowOff + x + 1])
                if abs(c - l) >= 5 || abs(c - r) >= 5 || abs(l - r) >= 6 {
                    edgeHits += 1
                }
                if abs(c - l1) >= 4 || abs(c - r1) >= 4 {
                    immHits += 1
                }
                if abs(c - l) >= 3 || abs(c - r) >= 3 || abs(l - r) >= 3 {
                    subtleHits += 1
                }
                if abs(c - l1) >= 2 || abs(c - r1) >= 2 {
                    subtleImmHits += 1
                }
                lumSum += c
                lumSqSum += c * c
            }
            let edgeRatio = Double(edgeHits) / Double(sampleH)
            let subtleRatio = Double(subtleHits) / Double(sampleH)
            guard edgeRatio >= 0.72 || subtleRatio >= 0.90 else { continue }
            let mean = Double(lumSum) / Double(sampleH)
            let variance = max(0.0, Double(lumSqSum) / Double(sampleH) - mean * mean)
            // True UI dividers have very low vertical luminance variance.
            if edgeRatio >= 0.72 && variance <= 90.0 {
                let immRatio = Double(immHits) / Double(sampleH)
                let score = edgeRatio * 100.0 + immRatio * 8.0 - variance * 0.25
                if score > bestScore || (bestX >= 0 && x == bestX + 1 && score >= bestScore - 0.5) {
                    bestScore = score
                    bestX = x
                }
            } else if subtleRatio >= 0.90 && variance <= 25.0 {
                let immRatio = Double(subtleImmHits) / Double(sampleH)
                let score = subtleRatio * 100.0 + immRatio * 8.0 - variance * 0.5
                if let last = subtleRuns.last, x <= last.x + 2 {
                    if score > last.score || (x == last.x + 1 && score >= last.score - 0.5) {
                        subtleRuns[subtleRuns.count - 1] = (x, score)
                    }
                } else {
                    subtleRuns.append((x, score))
                }
            }
        }
        let chosenX: Int
        if bestX > 0 {
            chosenX = bestX
        } else if let verifiedSubtle = subtleRuns.sorted(by: { $0.score > $1.score }).first(where: { candidate in
            let absX = Int(round(Double(cropX) + (Double(candidate.x) + 0.5) * Double(cropW) / Double(sampleW)))
            return subtleDividerSpansHeaderAndComposer(cgImage, absX: absX)
        }) {
            chosenX = verifiedSubtle.x
        } else {
            return looksLikeSinglePaneWithoutSidebar(cgImage) ? 0.02 : fallback
        }
        let detected = (Double(cropX) + (Double(chosenX) + 0.5) * Double(cropW) / Double(sampleW)) / Double(cgImage.width)
        let inset = max(2.0, min(6.0, Double(cgImage.width) * 0.003)) / Double(cgImage.width)
        return min(0.56, max(0.07, detected + inset))
    }

    /// A resized composer can be much taller than the default, while a tall Retina window can have a shorter relative composer.
    /// Look top-down for a full-width low-variance rule above the composer so drafts are always excluded.
    func inputBoundary(cgImage: CGImage, paneLeft: Double) -> Double {
        let fallback = 0.20
        guard cgImage.height >= 100, cgImage.width >= 100 else { return fallback }
        let tallRetina = cgImage.height > 1200
        let cropX = Int((paneLeft + 0.03) * Double(cgImage.width))
        let cropEndX = Int(0.97 * Double(cgImage.width))
        let cropW = cropEndX - cropX
        let yStart = cgImage.height * 35 / 100
        let yEnd = min(cgImage.height - 2, cgImage.height * (tallRetina ? 92 : 82) / 100)
        let cropH = yEnd - yStart
        guard cropW >= 24, cropH >= 24,
              let band = cgImage.cropping(to: CGRect(x: cropX, y: yStart, width: cropW, height: cropH))
        else { return fallback }

        let sampleW = min(cropW, 128)
        let sampleH = min(cropH, 2200)
        guard let ctx = CGContext(
            data: nil, width: sampleW, height: sampleH, bitsPerComponent: 8, bytesPerRow: sampleW,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ), let pixels = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return fallback }
        ctx.interpolationQuality = .medium
        ctx.draw(band, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))

        for row in 2..<(sampleH - 2) {
            var changes = 0
            var lumSum = 0
            var lumSqSum = 0
            for col in 0..<sampleW {
                let position = row * sampleW + col
                let above = Int(pixels[position - sampleW * 2])
                let below = Int(pixels[position + sampleW * 2])
                let here = Int(pixels[position])
                if abs(here - above) >= 5 || abs(here - below) >= 5 { changes += 1 }
                lumSum += here
                lumSqSum += here * here
            }
            if changes * 10 >= sampleW * 9 {
                let mean = Double(lumSum) / Double(sampleW)
                let variance = max(0.0, Double(lumSqSum) / Double(sampleW) - mean * mean)
                if variance <= 90.0 {
                    let absRow = Double(yStart) + (Double(row) + 0.5) * Double(cropH) / Double(sampleH)
                    let detected = 1.0 - absRow / Double(cgImage.height) + 0.004
                    return tallRetina ? max(0.09, detected) : max(fallback, detected)
                }
            }
        }
        return fallback
    }

    /// Preserve small glyph changes. Never use a failed render as the unchanged-frame sentinel.
    func computeFrameHash(cgImage: CGImage, paneLeft: Double, heightRatio: Double = 0.80) -> String {
        let x = Int(Double(cgImage.width) * paneLeft)
        let w = cgImage.width - x, h = Int(Double(cgImage.height) * heightRatio)
        guard w > 0, h > 0, w <= 16384, h <= 16384,
              let target = cgImage.cropping(to: CGRect(x: x, y: 0, width: w, height: h)),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let bytes = ctx.data else { return "" }
        ctx.draw(target, in: CGRect(x: 0, y: 0, width: w, height: h))
        let digest = withExtendedLifetime(ctx) {
            SHA256.hash(data: UnsafeRawBufferPointer(start: bytes, count: w * h))
        }
        return "\(x):\(w):\(h):" + digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    struct ObsItem {
        var text: String
        var x: Double
        var y: Double
        var w: Double
        var h: Double
        var confidence: Float
        var isGreen: Bool
        /// A faint fragment may corroborate a nickname but may never become body text.
        var labelOnly = false

        static func isMemberCountFragment(_ text: String) -> Bool {
            text.range(of: #"^[（(]\s*\d{1,5}\s*[）)]$"#, options: .regularExpression) != nil
        }

        func cleaned(header: Bool = false) -> ObsItem? {
            cleaned(header: header, minLongConfidence: header ? 0.35 : 0.30)
        }

        func cleaned(header: Bool, minLongConfidence: Float) -> ObsItem? {
            guard confidence >= minLongConfidence else { return nil }
            var item = self
            item.text = WeChatText.sanitize(text, as: header ? .ocrTitle : .ocr)
            // Vision often reads a group's member count as a separate, short, punctuation-heavy fragment.
            let memberCount = header && Self.isMemberCountFragment(item.text)
            guard memberCount || item.text.unicodeScalars.count > 3 || confidence >= 0.50 else { return nil }
            if header {
                guard memberCount || ChatAmbientPolicy.acceptsHeaderText(item.text) else { return nil }
            } else if !OCRQuality.accepts(item.text) {
                return nil
            }
            return item
        }
    }

    struct RGBABuffer {
        enum BackdropKind {
            case green
            case peerBubble
            case canvas
            case unknown
        }

        struct GreenExtent {
            let minX: Double
            let maxX: Double
            let widthPx: Int
            let heightPx: Int
        }

        let width: Int
        let height: Int
        let bytes: [UInt8]
        let area: CGRect
        let canvasLuma: Int?
        let image: CGImage

        init?(cgImage: CGImage, area: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)) {
            let w = cgImage.width
            let h = cgImage.height
            guard w > 0 && h > 0 else { return nil }
            var buf = [UInt8](repeating: 0, count: w * h * 4)
            let cs = CGColorSpaceCreateDeviceRGB()
            let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            guard let ctx = CGContext(
                data: &buf, width: w, height: h, bitsPerComponent: 8,
                bytesPerRow: w * 4, space: cs, bitmapInfo: info
            ) else { return nil }
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            self.width = w
            self.height = h
            self.image = cgImage
            self.bytes = buf
            self.area = area
            self.canvasLuma = Self.estimateCanvasLuma(bytes: buf, width: w, height: h)
        }

        private static func estimateCanvasLuma(bytes: [UInt8], width: Int, height: Int) -> Int? {
            let grid = 20
            var bins = [Int](repeating: 0, count: 128)
            var neutralLumas: [Int] = []
            neutralLumas.reserveCapacity(grid * grid)
            var total = 0
            for gy in 0..<grid {
                let py = max(0, min(height - 1, (height * (gy * 2 + 1)) / (grid * 2)))
                for gx in 0..<grid {
                    let px = max(0, min(width - 1, (width * (gx * 2 + 1)) / (grid * 2)))
                    total += 1
                    let idx = (py * width + px) * 4
                    let r = Int(bytes[idx]), g = Int(bytes[idx + 1]), b = Int(bytes[idx + 2])
                    if max(r, max(g, b)) - min(r, min(g, b)) <= 14 {
                        let luma = (r + g + b) / 3
                        bins[min(127, max(0, luma / 2))] += 1
                        neutralLumas.append(luma)
                    }
                }
            }
            guard total > 0, let bestBin = bins.indices.max(by: { bins[$0] < bins[$1] }),
                  bins[bestBin] * 4 >= total else { return nil }
            let center = bestBin * 2
            var near = neutralLumas.filter { abs($0 - center) <= 3 }
            guard !near.isEmpty else { return center }
            near.sort()
            return near[near.count / 2]
        }

        @inline(__always)
        private static func isGreenPixel(r: Int, g: Int, b: Int) -> Bool {
            g >= 86 && (g - r) >= 20 && (g - b) >= 16 && (2 * g - r - b) >= 44
        }

        @inline(__always)
        private func isGreenAt(px: Int, py: Int) -> Bool {
            guard px >= 0 && px < width && py >= 0 && py < height else { return false }
            let idx = (py * width + px) * 4
            return Self.isGreenPixel(r: Int(bytes[idx]), g: Int(bytes[idx + 1]), b: Int(bytes[idx + 2]))
        }

        private func localRect(fromFull fullBox: CGRect) -> CGRect? {
            guard area.width > 0, area.height > 0 else { return nil }
            return CGRect(
                x: (fullBox.minX - area.minX) / area.width,
                y: (fullBox.minY - area.minY) / area.height,
                width: fullBox.width / area.width,
                height: fullBox.height / area.height
            )
        }

        func greenExtent(localBbox bbox: CGRect) -> GreenExtent? {
            let leftPx = max(0, min(width - 1, Int(bbox.minX * Double(width))))
            let rightPx = max(leftPx, min(width - 1, Int(bbox.maxX * Double(width))))
            let topPx = max(0, min(height - 1, Int((1.0 - bbox.maxY) * Double(height))))
            let botPx = max(topPx, min(height - 1, Int((1.0 - bbox.minY) * Double(height))))
            let midX = (leftPx + rightPx) / 2
            let midY = (topPx + botPx) / 2
            let boxH = max(1, botPx - topPx)
            let nearX = max(2, min(6, boxH / 3))
            let nearY = max(2, min(5, boxH / 4))
            let padX = max(4, min(14, width / 140))
            let padY = max(3, min(10, height / 140))

            var interiorGreen = 0
            var interiorTotal = 0
            let cols = 7
            let rows = 3
            for r in 0..<rows {
                let py = topPx + ((botPx - topPx) * (r * 2 + 1)) / (rows * 2)
                for c in 0..<cols {
                    let px = leftPx + ((rightPx - leftPx) * (c * 2 + 1)) / (cols * 2)
                    interiorTotal += 1
                    if isGreenAt(px: px, py: py) { interiorGreen += 1 }
                }
            }

            let leftHit = isGreenAt(px: leftPx - nearX, py: midY) || isGreenAt(px: leftPx - padX, py: midY)
            let rightHit = isGreenAt(px: rightPx + nearX, py: midY) || isGreenAt(px: rightPx + padX, py: midY)
            let topHit = isGreenAt(px: midX, py: topPx - nearY) || isGreenAt(px: midX, py: topPx - padY)
                || isGreenAt(px: leftPx + 2, py: topPx - nearY) || isGreenAt(px: rightPx - 2, py: topPx - nearY)
            let botHit = isGreenAt(px: midX, py: botPx + nearY) || isGreenAt(px: midX, py: botPx + padY)
                || isGreenAt(px: leftPx + 2, py: botPx + nearY) || isGreenAt(px: rightPx - 2, py: botPx + nearY)
            let surroundSides = (leftHit ? 1 : 0) + (rightHit ? 1 : 0) + (topHit ? 1 : 0) + (botHit ? 1 : 0)

            let hasGreenFill = (interiorGreen * 100 >= interiorTotal * 30 && surroundSides >= 1)
                || (surroundSides >= 2 && interiorGreen * 100 >= interiorTotal * 12)
                || (surroundSides >= 3)
            guard hasGreenFill else { return nil }

            func extendSpan(from start: Int, step: Int, limit: Int, matches: (Int) -> Bool) -> Int {
                var edge = start
                var miss = 0
                var pos = start + step
                while step < 0 ? pos >= limit : pos < limit {
                    if matches(pos) {
                        edge = pos
                        miss = 0
                    } else {
                        miss += 1
                        if miss > 2 { break }
                    }
                    pos += step
                }
                return edge
            }

            let scanRows = [max(0, topPx - nearY), topPx, midY, botPx, min(height - 1, botPx + nearY)]
            let columnHasGreen: (Int) -> Bool = { px in scanRows.contains { isGreenAt(px: px, py: $0) } }
            let spanLeft = extendSpan(from: leftPx, step: -1, limit: 0, matches: columnHasGreen)
            let spanRight = extendSpan(from: rightPx, step: 1, limit: width, matches: columnHasGreen)

            let scanCols = [max(0, leftPx - nearX), leftPx, midX, rightPx, min(width - 1, rightPx + nearX)]
            let rowHasGreen: (Int) -> Bool = { py in scanCols.contains { isGreenAt(px: $0, py: py) } }
            let spanTop = extendSpan(from: topPx, step: -1, limit: 0, matches: rowHasGreen)
            let spanBot = extendSpan(from: botPx, step: 1, limit: height, matches: rowHasGreen)

            return GreenExtent(
                minX: Double(spanLeft) / Double(width),
                maxX: Double(spanRight + 1) / Double(width),
                widthPx: spanRight - spanLeft + 1,
                heightPx: spanBot - spanTop + 1
            )
        }

        func isGreenBubble(bbox: CGRect) -> Bool {
            guard let ext = greenExtent(localBbox: bbox) else { return false }
            // Require right-anchored green bubble geometry so left green avatars or group badges never trigger self.
            return ext.maxX >= 0.65 && ext.minX >= 0.12 && (ext.minX + ext.maxX) * 0.5 >= 0.45
        }

        func isLeftGreenAvatarTile(fullBox: CGRect) -> Bool {
            guard let local = localRect(fromFull: fullBox),
                  let ext = greenExtent(localBbox: local) else { return false }
            return ext.minX < 0.08 && ext.maxX <= 0.18
                && ext.widthPx <= Int(Double(max(1, ext.heightPx)) * 1.65)
        }

        private func peerBubbleFillLuma(bbox: CGRect) -> Int? {
            guard let local = localRect(fromFull: bbox) else { return nil }
            let leftPx = Int(local.minX * Double(width))
            let rightPx = Int(local.maxX * Double(width))
            let topPx = Int((1.0 - local.maxY) * Double(height))
            let botPx = Int((1.0 - local.minY) * Double(height))
            let midX = (leftPx + rightPx) / 2
            let midY = (topPx + botPx) / 2
            let boxH = max(1, botPx - topPx)
            let padX = max(2, min(8, max(boxH / 3, width / 180)))
            let padY = max(2, min(6, max(boxH / 4, height / 200)))
            let probes = [
                (leftPx - padX, midY), (rightPx + padX, midY),
                (midX, topPx - padY), (midX, botPx + padY),
                (leftPx + 2, topPx - padY), (rightPx - 2, topPx - padY),
                (leftPx + 2, botPx + padY), (rightPx - 2, botPx + padY),
            ]
            var lumas: [Int] = []
            for (px, py) in probes {
                guard px >= 0 && px < width && py >= 0 && py < height else { continue }
                let idx = (py * width + px) * 4
                let r = Int(bytes[idx]), g = Int(bytes[idx + 1]), b = Int(bytes[idx + 2])
                if max(r, max(g, b)) - min(r, min(g, b)) <= 14 {
                    lumas.append((r + g + b) / 3)
                }
            }
            if let canvas = canvasLuma {
                let filtered = canvas >= 128
                    ? lumas.filter { $0 >= 165 }
                    : lumas.filter { $0 <= 110 }
                if filtered.count >= 2 {
                    lumas = filtered
                }
            }
            guard !lumas.isEmpty else { return nil }
            lumas.sort()
            return lumas[lumas.count / 2]
        }

        func backdropKind(fullBox: CGRect, isGreen: Bool) -> BackdropKind {
            if isGreen { return .green }
            guard let canvas = canvasLuma, let fill = peerBubbleFillLuma(bbox: fullBox) else { return .unknown }
            if canvas >= 128 {
                if fill - canvas >= 4 { return .peerBubble }
                if abs(fill - canvas) <= 2 { return .canvas }
            } else {
                if fill - canvas >= 6 { return .peerBubble }
                if abs(fill - canvas) <= 3 { return .canvas }
            }
            return .unknown
        }

        func hasHorizontalCanvasGap(leftBox: CGRect, rightBox: CGRect, isGreen: Bool) -> Bool {
            guard let leftLocal = localRect(fromFull: leftBox),
                  let rightLocal = localRect(fromFull: rightBox) else { return false }
            let pxStart = max(0, min(width - 1, Int(leftLocal.maxX * Double(width)) + 1))
            let pxEnd = max(0, min(width - 1, Int(rightLocal.minX * Double(width)) - 1))
            let minGapCols = max(3, width / 250)
            guard pxEnd - pxStart + 1 >= minGapCols else { return false }

            let yTopNorm = min(leftLocal.maxY, rightLocal.maxY)
            let yBotNorm = max(leftLocal.minY, rightLocal.minY)
            let pyTop: Int
            let pyBot: Int
            if yTopNorm > yBotNorm {
                pyTop = max(0, min(height - 1, Int((1.0 - yTopNorm) * Double(height))))
                pyBot = max(pyTop, min(height - 1, Int((1.0 - yBotNorm) * Double(height))))
            } else {
                let midNorm = (leftLocal.midY + rightLocal.midY) * 0.5
                let mid = max(0, min(height - 1, Int((1.0 - midNorm) * Double(height))))
                pyTop = max(0, mid - 4)
                pyBot = min(height - 1, mid + 4)
            }
            let sampleRows = (0..<5).map { i in
                pyTop + (pyBot - pyTop) * i / 4
            }

            if isGreen {
                var consecutive = 0
                for px in pxStart...pxEnd {
                    var anyGreen = false
                    for py in sampleRows where isGreenAt(px: px, py: py) {
                        anyGreen = true
                        break
                    }
                    if !anyGreen {
                        consecutive += 1
                        if consecutive >= minGapCols { return true }
                    } else {
                        consecutive = 0
                    }
                }
                return false
            }

            guard let canvas = canvasLuma else { return false }
            var consecutive = 0
            for px in pxStart...pxEnd {
                var canvasHits = 0
                for py in sampleRows {
                    let idx = (py * width + px) * 4
                    let r = Int(bytes[idx]), g = Int(bytes[idx + 1]), b = Int(bytes[idx + 2])
                    let chroma = max(r, max(g, b)) - min(r, min(g, b))
                    let luma = (r + g + b) / 3
                    if chroma <= 14 && abs(luma - canvas) <= 3 {
                        canvasHits += 1
                    }
                }
                if canvasHits >= 4 {
                    consecutive += 1
                    if consecutive >= minGapCols { return true }
                } else {
                    consecutive = 0
                }
            }
            return false
        }

        /// Check whether chat-canvas background separates two consecutive same-side OCR lines into distinct bubbles.
        /// Coordinates are in full-image Vision bottom-left normalized space.
        func hasBubbleGap(prevBox: CGRect, nextBox: CGRect, isGreen: Bool) -> Bool {
            guard area.width > 0, area.height > 0 else { return false }
            let overlapLo = max(prevBox.minX, nextBox.minX)
            let overlapHi = min(prevBox.maxX, nextBox.maxX)
            // When indented code/JSON inside a single bubble produces disjoint X spans, probe nextBox's span
            // (a genuine inter-bubble gap still runs continuously across the chat background).
            let xLo = overlapHi > overlapLo ? overlapLo : nextBox.minX
            let xHi = overlapHi > overlapLo ? overlapHi : nextBox.maxX
            guard xHi > xLo else { return true }

            let localYTop = (prevBox.minY - area.minY) / area.height
            let localYBot = (nextBox.maxY - area.minY) / area.height
            let rawStart = max(0, min(height - 1, Int((1.0 - localYTop) * Double(height))))
            let rawEnd = max(0, min(height - 1, Int((1.0 - localYBot) * Double(height))))
            let pyStart = rawEnd - rawStart >= 5 ? rawStart + 1 : rawStart
            let pyEnd = rawEnd - rawStart >= 5 ? rawEnd - 1 : rawEnd
            let minBgRows = max(3, height / 250)
            guard pyEnd - pyStart + 1 >= minBgRows else { return false }

            let localXLo = (xLo - area.minX) / area.width
            let localXHi = (xHi - area.minX) / area.width
            let pxLo = max(0, min(width - 1, Int(localXLo * Double(width))))
            let pxHi = max(0, min(width - 1, Int(localXHi * Double(width))))
            guard pxHi > pxLo else { return false }

            let sampleCount = 7
            let span = pxHi - pxLo
            let inset = min(4, span / 8)
            let colStart = pxLo + inset
            let colEnd = max(colStart, pxHi - inset)
            let cols: [Int] = (0..<sampleCount).map { i in
                colStart + (colEnd - colStart) * i / max(1, sampleCount - 1)
            }

            if isGreen {
                var consecutiveBgRows = 0
                for py in pyStart...pyEnd {
                    var greenHits = 0
                    for px in cols {
                        if isGreenAt(px: px, py: py) {
                            greenHits += 1
                        }
                    }
                    if greenHits <= 1 {
                        consecutiveBgRows += 1
                        if consecutiveBgRows >= minBgRows { return true }
                    } else {
                        consecutiveBgRows = 0
                    }
                }
                return false
            }

            guard let fillLuma = peerBubbleFillLuma(bbox: prevBox) else { return false }
            let isLightBubble = fillLuma >= 246
            let isDarkBubble = fillLuma >= 34 && fillLuma <= 95
            guard isLightBubble || isDarkBubble else { return false }

            var consecutiveBgRows = 0
            for py in pyStart...pyEnd {
                var bgHits = 0
                for px in cols {
                    let idx = (py * width + px) * 4
                    let r = Int(bytes[idx]), g = Int(bytes[idx + 1]), b = Int(bytes[idx + 2])
                    let luma = (r + g + b) / 3
                    let chroma = max(r, max(g, b)) - min(r, min(g, b))
                    if isLightBubble {
                        if (chroma <= 14 && luma >= 180 && luma <= fillLuma - 4)
                            || (chroma > 18 && luma >= 100)
                        {
                            bgHits += 1
                        }
                    } else {
                        if (chroma <= 14 && luma <= fillLuma - 6)
                            || (chroma > 18 && luma <= 120)
                        {
                            bgHits += 1
                        }
                    }
                }
                if bgHits >= sampleCount - 1 {
                    consecutiveBgRows += 1
                    if consecutiveBgRows >= minBgRows { return true }
                } else {
                    consecutiveBgRows = 0
                }
            }
            return false
        }
    }

    func runVisionOCR(on cgImage: CGImage, probeGreen: Bool, region: CGRect? = nil) throws -> [ObsItem] {
        try runVisionOCRWithBuffer(on: cgImage, probeGreen: probeGreen, region: region).0
    }

    func runVisionOCRWithBuffer(on cgImage: CGImage, probeGreen: Bool, region: CGRect? = nil) throws -> ([ObsItem], RGBABuffer?) {
        // Crop explicitly so recognition and pixel probes share a well-defined transform across Vision revisions.
        let source: CGImage
        let area: CGRect
        if let region {
            let w = CGFloat(cgImage.width), h = CGFloat(cgImage.height)
            let rect = CGRect(x: ceil(region.minX * w), y: ceil((1 - region.maxY) * h),
                              width: floor(region.maxX * w) - ceil(region.minX * w),
                              height: floor((1 - region.minY) * h) - ceil((1 - region.maxY) * h))
            guard !rect.isEmpty, rect.minX >= 0, rect.minY >= 0, rect.maxX <= w, rect.maxY <= h,
                  let crop = cgImage.cropping(to: rect) else { return ([], nil) }
            source = crop
            area = CGRect(x: rect.minX / w, y: 1 - rect.maxY / h, width: rect.width / w, height: rect.height / h)
        } else {
            source = cgImage
            area = CGRect(x: 0, y: 0, width: 1, height: 1)
        }
        let rgba = probeGreen ? RGBABuffer(cgImage: source, area: area) : nil
        var out: [ObsItem] = []
        var errOut: Error?
        let req = VNRecognizeTextRequest { r, e in
            if let e = e { errOut = e; return }
            guard let results = r.results as? [VNRecognizedTextObservation] else { return }
            for o in results {
                guard let top = o.topCandidates(1).first else { continue }
                let txt = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
                if txt.isEmpty { continue }
                let local = o.boundingBox
                let box = CGRect(x: area.minX + local.minX * area.width, y: area.minY + local.minY * area.height,
                                 width: local.width * area.width, height: local.height * area.height)
                out.append(ObsItem(
                    text: txt,
                    x: Double(box.origin.x),
                    y: Double(box.origin.y),
                    w: Double(box.size.width),
                    h: Double(box.size.height),
                    confidence: top.confidence,
                    isGreen: rgba?.isGreenBubble(bbox: local) ?? false
                ))
            }
        }
        req.recognitionLevel = .accurate
        req.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        req.usesLanguageCorrection = true
        let handler = VNImageRequestHandler(cgImage: source, options: [:])
        try handler.perform([req])
        if let e = errOut { throw e }
        return (out, rgba)
    }
}
