import CoreGraphics
import CoreText
import Foundation
import Vision

struct SidebarReading: Equatable, Sendable {
    let title: String
    let summary: String
    let timeLabel: String
    let unread: Int?
    let truncated: Bool
}

extension NativeWeChatOCRSensor {
    /// Use one pixel boundary for the change detector and the OCR region. At
    /// 1x the whole navigation rail and list can be just 359 pixels wide.
    static func sidebarCrop(_ image: CGImage, paneLeft: Double) -> CGImage? {
        guard paneLeft.isFinite, (0.07...0.65).contains(paneLeft),
              (300...16_384).contains(image.width), (200...16_384).contains(image.height) else { return nil }
        let width = Int(floor(paneLeft * Double(image.width)))
        guard (200...4_096).contains(width), width * image.height <= 16_777_216,
              let part = image.cropping(to: CGRect(x: 0, y: 0, width: width, height: image.height)),
              part.width == width, part.height == image.height else { return nil }
        return part
    }

    /// Extract inactive, visible, complete chat rows from a WeChat 4.x main window sidebar.
    /// Operates purely in memory on a strictly bounded crop left of `paneLeft`, never OCRing
    /// the conversation body or persisting any text, image, or diagnostic output.
    static func sidebarReadings(in image: CGImage, paneLeft: Double) throws -> [SidebarReading] {
        try SidebarExtractor.extract(in: image, paneLeft: paneLeft)
    }
}

private enum SidebarExtractor {
    private static let maxRows = 40
    private static let maxChunkRows = 14

    private struct PixelRect: Equatable {
        let minX: Int
        let minY: Int
        let maxX: Int
        let maxY: Int

        var width: Int { max(0, maxX - minX) }
        var height: Int { max(0, maxY - minY) }
        var midX: Double { Double(minX + maxX) * 0.5 }
        var midY: Double { Double(minY + maxY) * 0.5 }
        var area: Int { width * height }

        func intersectionArea(with other: PixelRect) -> Int {
            let ix = max(0, min(maxX, other.maxX) - max(minX, other.minX))
            let iy = max(0, min(maxY, other.maxY) - max(minY, other.minY))
            return ix * iy
        }
    }

    private struct RGB: Equatable {
        let r: Int
        let g: Int
        let b: Int

        var luma: Int { (r + g + b) / 3 }
        var chroma: Int { max(r, max(g, b)) - min(r, min(g, b)) }

        func maxDiff(_ other: RGB) -> Int {
            max(abs(r - other.r), max(abs(g - other.g), abs(b - other.b)))
        }

        var isSelectedGreen: Bool {
            g >= 42 && (g - r) >= 12 && (g - b) >= 6 && (2 * g - r - b) >= 22
        }

        var isUnreadRed: Bool {
            r >= 175 && (r - g) >= 65 && (r - b) >= 65
        }
    }

    private struct SidebarFrame {
        let image: CGImage
        let pixels: NativeWeChatOCRSensor.RGBABuffer
        let listLeft: Int
        let listRight: Int
        let listTop: Int
        let hasHeaderDivider: Bool
        let scale: Double
        let canvasRGB: RGB
        let headerCanvasRGB: RGB?

        var width: Int { pixels.width }
        var height: Int { pixels.height }
        var listWidth: Int { listRight - listLeft }

        @inline(__always)
        func rgb(x: Int, y: Int) -> RGB {
            let cx = max(0, min(pixels.width - 1, x))
            let cy = max(0, min(pixels.height - 1, y))
            let idx = (cy * pixels.width + cx) * 4
            return RGB(
                r: Int(pixels.bytes[idx]),
                g: Int(pixels.bytes[idx + 1]),
                b: Int(pixels.bytes[idx + 2])
            )
        }
    }

    private struct AvatarCandidate {
        let rect: PixelRect

        var side: Double { Double(rect.width + rect.height) * 0.5 }
    }

    private struct SidebarRowSlot {
        let rowTop: Int
        let rowBottom: Int
        let avatar: PixelRect
        let textLeft: Int
        let textRight: Int
        let bgRGB: RGB
        let unreadBadge: PixelRect?

        var rowHeight: Int { rowBottom - rowTop }
    }

    private struct SidebarObservation {
        let text: String
        let rect: PixelRect
        let confidence: Float
    }

    // MARK: - Entry Point

    static func extract(in image: CGImage, paneLeft: Double) throws -> [SidebarReading] {
        guard let frame = locateFrame(in: image, paneLeft: paneLeft) else { return [] }
        let rows = detectInactiveRows(in: frame)
        guard !rows.isEmpty else { return [] }

        let observations = try recognizeRows(in: frame, rows: rows)
        var parsed: [(slotIndex: Int, slot: SidebarRowSlot, reading: SidebarReading, titleObs: [SidebarObservation])] = []
        parsed.reserveCapacity(rows.count)

        for (index, row) in rows.enumerated() {
            if let hit = try parseRow(row, in: frame, observations: observations) {
                parsed.append((index, row, hit.reading, hit.titleObs))
            }
        }

        // Guard S3: when the search header has no hairline divider (flat header), a scrolled compact first row
        // can leave its avatar completely unclipped while slicing the top half of its title text.
        if !frame.hasHeaderDivider,
           let first = parsed.first,
           first.slotIndex == 0,
           first.slot.rowTop <= Int((90.0 * frame.scale).rounded()),
           isFlatHeaderTopClippedFirstRow(
               first: (first.slot, first.reading, first.titleObs),
               siblings: parsed.dropFirst().map { ($0.slot, $0.reading, $0.titleObs) },
               in: frame
           )
        {
            parsed.removeFirst()
        }

        return parsed.map(\.reading)
    }

    // MARK: - Stage 1: Bounded Sidebar Crop & Frame Geometry

    private static func locateFrame(in image: CGImage, paneLeft: Double) -> SidebarFrame? {
        guard let cropped = NativeWeChatOCRSensor.sidebarCrop(image, paneLeft: paneLeft),
              let pixels = NativeWeChatOCRSensor.RGBABuffer(cgImage: cropped) else { return nil }
        let fullW = image.width, fullH = image.height, panePx = cropped.width

        @inline(__always)
        func pixel(_ x: Int, _ y: Int) -> RGB {
            let idx = (y * pixels.width + x) * 4
            return RGB(r: Int(pixels.bytes[idx]), g: Int(pixels.bytes[idx + 1]), b: Int(pixels.bytes[idx + 2]))
        }

        // 1. Trim vertical pane divider if detectPaneLeft's right inset included it.
        let listRight = locateListRight(pixels: pixels, panePx: panePx, pixel: pixel)
        guard listRight >= 190 else { return nil }

        // 2. Locate navigation rail right edge (WeChat 4.x main window signature).
        let (listLeft, initialScale) = locateNavigationRail(
            pixels: pixels,
            fullWidth: fullW,
            listRight: listRight,
            pixel: pixel
        )
        guard listLeft >= 40, listRight - listLeft >= max(140, Int(140.0 * initialScale)) else { return nil }

        // 3. Estimate neutral inactive sidebar canvas background.
        guard let canvasRGB = estimateSidebarCanvasRGB(
            pixels: pixels,
            listLeft: listLeft,
            listRight: listRight,
            pixel: pixel
        ) else { return nil }

        // 4. Locate bottom of top search bar.
        let (listTop, hasHeaderDivider) = locateListTop(
            pixels: pixels,
            listLeft: listLeft,
            listRight: listRight,
            scale: initialScale,
            pixel: pixel
        )
        guard listTop < fullH - max(60, Int(60.0 * initialScale)) else { return nil }

        // 5. Estimate neutral header canvas color around the search bar (recovers unpinned canvas luma when all rows are pinned).
        let headerCanvasRGB = estimateHeaderCanvasRGB(
            pixels: pixels,
            listLeft: listLeft,
            listRight: listRight,
            listTop: listTop,
            scale: initialScale,
            pixel: pixel
        )

        return SidebarFrame(
            image: cropped,
            pixels: pixels,
            listLeft: listLeft,
            listRight: listRight,
            listTop: listTop,
            hasHeaderDivider: hasHeaderDivider,
            scale: initialScale,
            canvasRGB: canvasRGB,
            headerCanvasRGB: headerCanvasRGB
        )
    }

    private static func locateListRight(
        pixels: NativeWeChatOCRSensor.RGBABuffer,
        panePx: Int,
        pixel: (Int, Int) -> RGB
    ) -> Int {
        let h = pixels.height
        let yStart = h * 15 / 100
        let yEnd = h * 85 / 100
        let sampleCount = 64
        let stepY = max(1, (yEnd - yStart) / sampleCount)
        let minX = max(150, panePx - 18)

        var bestDivX: Int?
        var bestScore = 0.0

        for x in stride(from: panePx - 1, through: minX + 2, by: -1) {
            var edgeHits = 0
            var total = 0
            var lumSum = 0
            var lumSqSum = 0
            var y = yStart
            while y < yEnd {
                let c = pixel(x, y)
                let l2 = pixel(x - 2, y)
                let l1 = pixel(x - 1, y)
                let diffL = max(c.maxDiff(l2), c.maxDiff(l1))
                let diffR = x + 2 < panePx ? c.maxDiff(pixel(x + 2, y)) : 0
                if diffL >= 4 || diffR >= 4 { edgeHits += 1 }
                let lum = c.luma
                lumSum += lum
                lumSqSum += lum * lum
                total += 1
                y += stepY
            }
            guard total > 0 else { continue }
            let ratio = Double(edgeHits) / Double(total)
            guard ratio >= 0.78 else { continue }
            let mean = Double(lumSum) / Double(total)
            let variance = max(0.0, Double(lumSqSum) / Double(total) - mean * mean)
            guard variance <= 110.0 else { continue }
            let score = ratio * 100.0 - variance * 0.25
            if score > bestScore {
                bestScore = score
                bestDivX = x
            }
        }

        if let divX = bestDivX {
            // Step left across a 2px Retina divider line if present.
            var leftEdge = divX
            if leftEdge - 1 >= minX {
                let midY = h / 2
                if pixel(leftEdge - 1, midY).maxDiff(pixel(leftEdge, midY)) <= 3
                    && pixel(leftEdge - 1, midY).maxDiff(pixel(leftEdge - 3, midY)) >= 4
                {
                    leftEdge -= 1
                }
            }
            return max(150, leftEdge - 1)
        }
        return max(150, panePx - 2)
    }

    private static func locateNavigationRail(
        pixels: NativeWeChatOCRSensor.RGBABuffer,
        fullWidth: Int,
        listRight: Int,
        pixel: (Int, Int) -> RGB
    ) -> (listLeft: Int, scale: Double) {
        let h = pixels.height
        let yStart = h * 10 / 100
        let yEnd = h * 90 / 100
        let sampleCount = 72
        let stepY = max(1, (yEnd - yStart) / sampleCount)
        let searchMinX = 44
        let searchMaxX = min(176, listRight - 140)

        var bestX: Int?
        var bestScore = 0.0

        if searchMinX <= searchMaxX {
            for x in searchMinX...searchMaxX {
                guard x >= 6, x + 6 < listRight else { continue }
                var stepHits = 0
                var lineHits = 0
                var immSum = 0
                var total = 0
                var lumSum = 0
                var lumSqSum = 0

                var y = yStart
                while y < yEnd {
                    let c = pixel(x, y)
                    let l5 = pixel(x - 5, y)
                    let r5 = pixel(x + 5, y)
                    let l2 = pixel(x - 2, y)
                    let r2 = pixel(x + 2, y)
                    if l5.maxDiff(r5) >= 6 { stepHits += 1 }
                    if c.maxDiff(l2) >= 4 || c.maxDiff(r2) >= 4 { lineHits += 1 }
                    immSum += pixel(x - 1, y).maxDiff(c)
                    let lum = c.luma
                    lumSum += lum
                    lumSqSum += lum * lum
                    total += 1
                    y += stepY
                }
                guard total > 0 else { continue }
                let stepRatio = Double(stepHits) / Double(total)
                let lineRatio = Double(lineHits) / Double(total)
                let mean = Double(lumSum) / Double(total)
                let variance = max(0.0, Double(lumSqSum) / Double(total) - mean * mean)
                let immAvg = Double(immSum) / Double(total)

                let validStep = stepRatio >= 0.80 && immAvg >= 4.0
                let validLine = lineRatio >= 0.80 && variance <= 110.0
                guard validStep || validLine else { continue }

                let score = max(stepRatio, lineRatio) * 100.0 + min(30.0, immAvg * 1.5) - min(30.0, variance * 0.15)
                if score > bestScore {
                    bestScore = score
                    bestX = x
                }
            }
        }

        if let railX = bestX {
            // Advance past a 1-2px hairline divider onto the first sidebar column.
            var edge = railX
            let probeYs = [h / 4, h / 2, (h * 3) / 4]
            let probeY = probeYs.first { !pixel(min(listRight - 1, edge + 4), $0).isSelectedGreen } ?? (h / 2)
            if edge + 3 < listRight && pixel(edge, probeY).maxDiff(pixel(edge + 1, probeY)) <= 3
                && pixel(edge, probeY).maxDiff(pixel(edge + 3, probeY)) >= 4
            {
                edge += 2
            } else if edge + 2 < listRight && pixel(edge, probeY).maxDiff(pixel(edge + 2, probeY)) >= 4
                && pixel(edge + 1, probeY).maxDiff(pixel(edge + 2, probeY)) <= 3
            {
                edge += 1
            }
            let scale = min(2.8, max(0.75, Double(edge) / 60.0))
            return (edge, scale)
        }

        // Fallback 1: infer rail edge from a green selected row starting inside the sidebar.
        if let greenLeft = detectGreenRowLeftEdge(pixels: pixels, listRight: listRight, pixel: pixel) {
            let scale = min(2.8, max(0.75, Double(greenLeft) / 60.0))
            return (greenLeft, scale)
        }

        // Fallback 2: scale estimate when rail and sidebar share an identical seamless fill.
        if fullWidth >= 1550 && listRight >= 420 {
            return (120, 2.0)
        }
        return (60, 1.0)
    }

    private static func detectGreenRowLeftEdge(
        pixels: NativeWeChatOCRSensor.RGBABuffer,
        listRight: Int,
        pixel: (Int, Int) -> RGB
    ) -> Int? {
        let h = pixels.height
        let probeX = listRight - 14
        guard probeX > 160 else { return nil }
        var runStart: Int?
        for y in 0...h {
            let isG = y < h && pixel(probeX, y).isSelectedGreen
            if isG {
                if runStart == nil { runStart = y }
            } else if let start = runStart {
                let runLen = y - start
                runStart = nil
                if runLen >= 48 && runLen <= 260 {
                    let midY = (start + y) / 2
                    for x in 44..<min(190, listRight - 100) {
                        if pixel(x, midY).isSelectedGreen && pixel(x + 6, midY).isSelectedGreen {
                            return x
                        }
                    }
                }
            }
        }
        return nil
    }

    private static func estimateSidebarCanvasRGB(
        pixels: NativeWeChatOCRSensor.RGBABuffer,
        listLeft: Int,
        listRight: Int,
        pixel: (Int, Int) -> RGB
    ) -> RGB? {
        let h = pixels.height
        let x0 = listLeft + 6
        let x1 = listRight - 6
        let y0 = h * 12 / 100
        let y1 = h * 94 / 100
        guard x1 > x0 + 20, y1 > y0 + 20 else { return nil }

        let gxCount = 16
        let gyCount = 24
        var bins = [Int](repeating: 0, count: 64)
        var samples: [RGB] = []
        samples.reserveCapacity(gxCount * gyCount)

        for gy in 0..<gyCount {
            let y = y0 + ((y1 - y0) * (gy * 2 + 1)) / (gyCount * 2)
            for gx in 0..<gxCount {
                let x = x0 + ((x1 - x0) * (gx * 2 + 1)) / (gxCount * 2)
                let c = pixel(x, y)
                if c.isSelectedGreen || c.isUnreadRed || c.chroma > 18 { continue }
                let bin = min(63, max(0, c.luma / 4))
                bins[bin] += 1
                samples.append(c)
            }
        }
        guard samples.count * 100 >= (gxCount * gyCount) * 15,
              let bestBin = bins.indices.max(by: { bins[$0] < bins[$1] }),
              bins[bestBin] >= 6 else { return nil }

        let center = bestBin * 4 + 2
        let near = samples.filter { abs($0.luma - center) <= 6 }
        guard !near.isEmpty else { return nil }
        let rs = near.map(\.r).sorted()
        let gs = near.map(\.g).sorted()
        let bs = near.map(\.b).sorted()
        let m = near.count / 2
        return RGB(r: rs[m], g: gs[m], b: bs[m])
    }

    private static func estimateHeaderCanvasRGB(
        pixels: NativeWeChatOCRSensor.RGBABuffer,
        listLeft: Int,
        listRight: Int,
        listTop: Int,
        scale: Double,
        pixel: (Int, Int) -> RGB
    ) -> RGB? {
        let h = pixels.height
        let topLimit = min(h - 2, listTop - max(3, Int((3.0 * scale).rounded())))
        let x0 = listLeft + max(2, Int((2.0 * scale).rounded()))
        let x1 = listRight - max(2, Int((2.0 * scale).rounded()))
        guard topLimit >= max(10, Int((12.0 * scale).rounded())), x1 > x0 + 20 else { return nil }

        var bins = [Int](repeating: 0, count: 64)
        var samples: [RGB] = []
        samples.reserveCapacity(192)

        func collect(xStart: Int, xEnd: Int, yStart: Int, yEnd: Int, nx: Int, ny: Int) {
            guard xEnd > xStart, yEnd > yStart, nx > 0, ny > 0 else { return }
            for gy in 0..<ny {
                let y = yStart + ((yEnd - yStart) * (gy * 2 + 1)) / (ny * 2)
                for gx in 0..<nx {
                    let x = xStart + ((xEnd - xStart) * (gx * 2 + 1)) / (nx * 2)
                    let c = pixel(x, y)
                    if c.isSelectedGreen || c.isUnreadRed || c.chroma > 14 { continue }
                    let bin = min(63, max(0, c.luma / 4))
                    bins[bin] += 1
                    samples.append(c)
                }
            }
        }

        let stripInsetX = max(8, Int((10.0 * scale).rounded()))
        let topBandY0 = max(2, Int((3.0 * scale).rounded()))
        let topBandY1 = min(topLimit, max(topBandY0 + 2, Int((11.0 * scale).rounded())))
        collect(xStart: x0 + stripInsetX, xEnd: x1 - stripInsetX, yStart: topBandY0, yEnd: topBandY1, nx: 12, ny: 3)

        let botBandY0 = max(topBandY1, topLimit - max(4, Int((8.0 * scale).rounded())))
        collect(xStart: x0 + stripInsetX, xEnd: x1 - stripInsetX, yStart: botBandY0, yEnd: topLimit, nx: 12, ny: 3)

        let marginW = max(3, Int((7.0 * scale).rounded()))
        collect(xStart: x0, xEnd: min(x1, x0 + marginW), yStart: topBandY0, yEnd: topLimit, nx: 2, ny: 8)
        collect(xStart: max(x0, x1 - marginW), xEnd: x1, yStart: topBandY0, yEnd: topLimit, nx: 2, ny: 8)

        guard samples.count >= 16,
              let bestBin = bins.indices.max(by: { bins[$0] < bins[$1] }),
              bins[bestBin] >= 8 else { return nil }

        let center = bestBin * 4 + 2
        let near = samples.filter { abs($0.luma - center) <= 6 }
        guard !near.isEmpty else { return nil }
        let rs = near.map(\.r).sorted()
        let gs = near.map(\.g).sorted()
        let bs = near.map(\.b).sorted()
        let m = near.count / 2
        return RGB(r: rs[m], g: gs[m], b: bs[m])
    }

    private static func locateListTop(
        pixels: NativeWeChatOCRSensor.RGBABuffer,
        listLeft: Int,
        listRight: Int,
        scale: Double,
        pixel: (Int, Int) -> RGB
    ) -> (listTop: Int, hasDivider: Bool) {
        let h = pixels.height
        let minY = max(24, Int((42.0 * scale).rounded()))
        let maxY = min(h - 60, Int((86.0 * scale).rounded()))
        let x0 = listLeft + 4
        let x1 = listRight - 4
        let span = x1 - x0
        guard minY <= maxY, span >= 80 else { return (min(h, max(48, Int((54.0 * scale).rounded()))), false) }

        // Require coverage all the way to both sidebar edges so the inset rounded search pill never triggers.
        let edgeSpan = max(3, Int((4.0 * scale).rounded()))
        var subtleHit: Int?

        for y in minY...maxY {
            guard y >= 3, y + 3 < h else { continue }
            var strongHits = 0
            var subtleHits = 0
            var leftEdgeHits = 0
            var rightEdgeHits = 0
            var lumSum = 0
            var lumSqSum = 0

            for x in x0..<x1 {
                let c = pixel(x, y)
                let diff = max(c.maxDiff(pixel(x, y - 3)), c.maxDiff(pixel(x, y + 3)))
                if diff >= 5 { strongHits += 1 }
                if diff >= 3 { subtleHits += 1 }
                if x < x0 + edgeSpan && diff >= 4 { leftEdgeHits += 1 }
                if x >= x1 - edgeSpan && diff >= 4 { rightEdgeHits += 1 }
                let lum = c.luma
                lumSum += lum
                lumSqSum += lum * lum
            }

            let edgesHit = leftEdgeHits * 2 >= edgeSpan && rightEdgeHits * 2 >= edgeSpan
            guard edgesHit else { continue }

            let mean = Double(lumSum) / Double(span)
            let variance = max(0.0, Double(lumSqSum) / Double(span) - mean * mean)
            if strongHits * 100 >= span * 92 && variance <= 45.0 {
                // Step past a 1-2px horizontal divider hairline.
                var bottom = y + 1
                while bottom < min(h, y + 4) && pixel(x0 + span / 2, bottom).maxDiff(pixel(x0 + span / 2, y)) <= 2 {
                    bottom += 1
                }
                return (bottom, true)
            }
            if subtleHit == nil && subtleHits * 100 >= span * 94 && variance <= 25.0 {
                subtleHit = y + 1
            }
        }

        if let hit = subtleHit { return (hit, true) }
        return (max(48, Int((52.0 * scale).rounded())), false)
    }

    // MARK: - Stage 2: Avatar-Anchored Row Detection & Popup / Selection / Clipping Filters

    private static func detectInactiveRows(in frame: SidebarFrame) -> [SidebarRowSlot] {
        let h = frame.height
        let scale = frame.scale
        let listLeft = frame.listLeft
        let listRight = frame.listRight

        // Estimate per-scanline background from left & right margins of the chat list.
        var scanBg = [RGB](repeating: frame.canvasRGB, count: h)
        let leftProbeX = min(listRight - 1, listLeft + max(2, Int((3.0 * scale).rounded())))
        let rightProbeX = max(listLeft, listRight - max(3, Int((4.0 * scale).rounded())))
        for y in frame.listTop..<h {
            let l = frame.rgb(x: leftProbeX, y: y)
            let r = frame.rgb(x: rightProbeX, y: y)
            if l.isSelectedGreen || r.isSelectedGreen {
                scanBg[y] = l.isSelectedGreen ? l : r
            } else if l.maxDiff(r) <= 12 {
                scanBg[y] = RGB(r: (l.r + r.r) / 2, g: (l.g + r.g) / 2, b: (l.b + r.b) / 2)
            } else if l.maxDiff(frame.canvasRGB) <= r.maxDiff(frame.canvasRGB) {
                scanBg[y] = l
            } else {
                scanBg[y] = r
            }
        }

        // Scan avatar x-band for square avatar candidates.
        let bandLeft = listLeft + max(3, Int((5.0 * scale).rounded()))
        let bandRight = min(listRight - max(60, Int((70.0 * scale).rounded())),
                            listLeft + Int((76.0 * scale).rounded()))
        guard bandRight > bandLeft + 24 else { return [] }

        let activeThreshold = max(10, Int((14.0 * scale).rounded()))
        let coreScanRight = min(bandRight, listLeft + Int((66.0 * scale).rounded()))
        var activeRow = [Bool](repeating: false, count: h)
        for y in frame.listTop..<h {
            let bg = scanBg[y]
            var count = 0
            for x in bandLeft..<coreScanRight {
                let c = frame.rgb(x: x, y: y)
                if c.maxDiff(bg) >= 10 { count += 1 }
            }
            if count >= activeThreshold { activeRow[y] = true }
        }

        // Bridge small vertical gaps inside 9-grid group avatars without merging distinct rows.
        let maxGapBridge = max(3, Int((3.5 * scale).rounded()))
        var rawRuns: [Range<Int>] = []
        var y = frame.listTop
        while y < h {
            guard activeRow[y] else { y += 1; continue }
            let start = y
            var end = y + 1
            var gap = 0
            y += 1
            while y < h {
                if activeRow[y] {
                    end = y + 1
                    gap = 0
                } else {
                    gap += 1
                    if gap > maxGapBridge { break }
                }
                y += 1
            }
            rawRuns.append(start..<end)
        }

        let minAvatarSide = max(28, Int((30.0 * scale).rounded()))
        let maxAvatarSide = Int((64.0 * scale).rounded())
        let minGutterCols = max(3, Int((3.0 * scale).rounded()))

        var candidates: [AvatarCandidate] = []
        for run in rawRuns {
            guard run.count >= minAvatarSide, run.count <= Int(Double(maxAvatarSide) * 1.45) else { continue }

            // Measure horizontal bounds on the lower 60% of the run so top-right unread badges cannot distort width.
            let lowerStart = run.lowerBound + (run.count * 40) / 100
            let lowerEnd = run.upperBound
            let lowerHeight = max(1, lowerEnd - lowerStart)
            var colActive = [Bool](repeating: false, count: bandRight - bandLeft)
            for x in bandLeft..<bandRight {
                var hits = 0
                for py in lowerStart..<lowerEnd {
                    if frame.rgb(x: x, y: py).maxDiff(scanBg[py]) >= 10 { hits += 1 }
                }
                if hits * 4 >= lowerHeight { colActive[x - bandLeft] = true }
            }

            guard let firstRel = colActive.firstIndex(of: true) else { continue }
            var endRel = firstRel
            var emptyStreak = 0
            for idx in firstRel..<colActive.count {
                if colActive[idx] {
                    endRel = idx + 1
                    emptyStreak = 0
                } else {
                    emptyStreak += 1
                    if emptyStreak >= minGutterCols { break }
                }
            }
            let ax0 = bandLeft + firstRel
            let ax1 = bandLeft + endRel
            let avatarW = ax1 - ax0
            guard avatarW >= minAvatarSide, avatarW <= maxAvatarSide else { continue }
            guard ax0 >= listLeft + max(3, Int((5.0 * scale).rounded())),
                  ax0 <= listLeft + Int((28.0 * scale).rounded()) else { continue }

            // Verify a clean vertical background gutter immediately to the right of the avatar (rejects search pills/banners).
            let gutterEnd = min(listRight, ax1 + max(4, Int((12.0 * scale).rounded())))
            var cleanGutterCols = 0
            for gx in ax1..<gutterEnd {
                var bgHits = 0
                for py in lowerStart..<lowerEnd {
                    if frame.rgb(x: gx, y: py).maxDiff(scanBg[py]) < 10 { bgHits += 1 }
                }
                if bgHits * 10 >= lowerHeight * 8 {
                    cleanGutterCols += 1
                } else if cleanGutterCols < minGutterCols {
                    cleanGutterCols = 0
                }
            }
            guard cleanGutterCols >= minGutterCols else { continue }

            // Measure vertical bounds on the left 60% of the avatar so top-right unread badges cannot distort height.
            let leftCoreEnd = ax0 + max(1, (avatarW * 60) / 100)
            let leftCoreW = max(1, leftCoreEnd - ax0)
            var ay0: Int?
            var ay1 = run.lowerBound
            for py in run {
                var hits = 0
                for px in ax0..<leftCoreEnd {
                    if frame.rgb(x: px, y: py).maxDiff(scanBg[py]) >= 10 { hits += 1 }
                }
                if hits * 4 >= leftCoreW {
                    if ay0 == nil { ay0 = py }
                    ay1 = py + 1
                }
            }
            guard let topY = ay0 else { continue }
            let avatarH = ay1 - topY
            guard avatarH >= minAvatarSide, avatarH <= maxAvatarSide else { continue }

            let aspect = Double(avatarW) / Double(avatarH)
            guard aspect >= 0.80 && aspect <= 1.25 else { continue }

            // Clipped avatars touching listTop or window bottom cannot belong to a complete row.
            let edgePad = max(2, Int((2.0 * scale).rounded()))
            guard topY >= frame.listTop + edgePad, ay1 <= h - edgePad else { continue }

            // Interior fill density check: solid/photo/grid avatars are dense; sparse text or outline icons are not.
            let inX0 = ax0 + avatarW / 8
            let inX1 = ax1 - avatarW / 8
            let inY0 = topY + avatarH / 8
            let inY1 = ay1 - avatarH / 8
            guard inX1 > inX0, inY1 > inY0 else { continue }
            var filled = 0
            var total = 0
            let stridePx = max(1, Int(scale.rounded()))
            var py = inY0
            while py < inY1 {
                let bg = scanBg[py]
                var px = inX0
                while px < inX1 {
                    if frame.rgb(x: px, y: py).maxDiff(bg) >= 10 { filled += 1 }
                    total += 1
                    px += stridePx
                }
                py += stridePx
            }
            guard total > 0, filled * 100 >= total * 40 else { continue }

            let rect = PixelRect(minX: ax0, minY: topY, maxX: ax1, maxY: ay1)
            candidates.append(AvatarCandidate(rect: rect))
        }

        guard !candidates.isEmpty else { return [] }

        // Keep only avatars aligned to a single consistent chat-list column.
        let aligned: [AvatarCandidate]
        let medianSide: Double
        if candidates.count >= 2 {
            let sortedX = candidates.map(\.rect.minX).sorted()
            let medX = sortedX[sortedX.count / 2]
            let sortedSides = candidates.map(\.side).sorted()
            medianSide = sortedSides[sortedSides.count / 2]
            let tolX = max(6, Int((6.0 * scale).rounded()))
            aligned = candidates.filter {
                abs($0.rect.minX - medX) <= tolX && abs($0.side - medianSide) <= max(8.0, medianSide * 0.22)
            }
        } else {
            medianSide = candidates[0].side
            aligned = candidates
        }
        guard !aligned.isEmpty else { return [] }

        // Infer row pitch from consecutive aligned avatar centers.
        let minPitch = medianSide * 1.25
        let maxPitch = medianSide * 2.25
        var pitches: [Double] = []
        if aligned.count >= 2 {
            for i in 0..<(aligned.count - 1) {
                let dy = aligned[i + 1].rect.midY - aligned[i].rect.midY
                if dy >= minPitch && dy <= maxPitch {
                    pitches.append(dy)
                }
            }
        }
        let rowHeight: Int
        if !pitches.isEmpty {
            pitches.sort()
            rowHeight = Int(pitches[pitches.count / 2].rounded())
        } else {
            rowHeight = Int((medianSide * 1.60).rounded())
        }
        guard rowHeight >= Int((medianSide * 1.20).rounded()) else { return [] }

        let refinedScale = min(2.8, max(0.75, medianSide / 50.0))

        var slots: [SidebarRowSlot] = []
        slots.reserveCapacity(min(maxRows, aligned.count))
        let topClipZoneMaxY = Int((90.0 * refinedScale).rounded())
        let siblingAvatarHeights = aligned.count >= 2 ? aligned.dropFirst().map(\.rect.height).sorted() : []

        for (candidateIndex, candidate) in aligned.enumerated() {
            guard slots.count < maxRows else { break }
            let a = candidate.rect

            // Guard top-clipped first row even when the search header has no horizontal divider hairline:
            // any scroll-clip that reaches the title first slices the top of the square avatar.
            if candidateIndex == 0 && a.minY <= topClipZoneMaxY {
                let expectedH: Double = siblingAvatarHeights.isEmpty
                    ? Double(a.width)
                    : Double(siblingAvatarHeights[siblingAvatarHeights.count / 2])
                let shortfall = max(Double(a.width), expectedH) - Double(a.height)
                if shortfall >= max(2.0, 2.0 * refinedScale) {
                    continue
                }
                let bottomAnchoredTop = a.maxY + (rowHeight - Int(expectedH.rounded())) / 2 - rowHeight
                let clipTol = max(2, Int((2.0 * refinedScale).rounded()))
                guard bottomAnchoredTop >= frame.listTop - clipTol else { continue }
            }

            let rawTop = Int((a.midY - Double(rowHeight) * 0.5).rounded())
            let rawBottom = rawTop + rowHeight

            // Completeness check: skip rows partially clipped against header or window bottom.
            let clipTol = max(2, Int((2.0 * refinedScale).rounded()))
            guard rawTop >= frame.listTop - clipTol, rawBottom <= h + clipTol else { continue }
            let rowTop = max(frame.listTop, rawTop)
            let rowBottom = min(h, rawBottom)
            guard Double(rowBottom - rowTop) >= Double(rowHeight) * 0.94 else { continue }

            // Check green selected row (both full-bleed and rounded inset green cards).
            guard !isGreenSelectedRow(
                frame: frame,
                rowTop: rowTop,
                rowBottom: rowBottom,
                avatar: a,
                scale: refinedScale
            ) else { continue }

            // Estimate row neutral background & verify no popup / popover occludes this row.
            guard let rowBg = verifyUnoccludedRowBackdrop(
                frame: frame,
                rowTop: rowTop,
                rowBottom: rowBottom,
                avatar: a,
                scale: refinedScale
            ) else { continue }

            let unreadBadge = detectUnreadBadge(
                frame: frame,
                rowTop: rowTop,
                rowBottom: rowBottom,
                avatar: a,
                scale: refinedScale
            )

            let textLeft = a.maxX + max(4, Int((4.0 * refinedScale).rounded()))
            let textRight = frame.listRight - 2
            guard textRight - textLeft >= max(80, Int((80.0 * refinedScale).rounded())) else { continue }

            slots.append(SidebarRowSlot(
                rowTop: rowTop,
                rowBottom: rowBottom,
                avatar: a,
                textLeft: textLeft,
                textRight: textRight,
                bgRGB: rowBg,
                unreadBadge: unreadBadge
            ))
        }

        // Guard unfocused/gray selected rows even when all or most visible rows are pinned (shifting canvasRGB
        // toward pinned luma). Anchor baseLuma to neutral header canvas when close (<= 12 luma) in the unpinned
        // direction, and never drop a neutral luma level shared by >= 2 rows (at most one row can be selected).
        if slots.count >= 2 {
            let isLight = frame.canvasRGB.luma >= 128
            let slotLumas = slots.map(\.bgRGB.luma)
            if isLight, var baseLuma = slotLumas.max() {
                if let hdr = frame.headerCanvasRGB, hdr.chroma <= 12,
                   hdr.luma > baseLuma, hdr.luma - frame.canvasRGB.luma <= 12
                {
                    baseLuma = hdr.luma
                }
                slots.removeAll { slot in
                    guard baseLuma - slot.bgRGB.luma >= 19 else { return false }
                    return slotLumas.filter { abs($0 - slot.bgRGB.luma) <= 2 }.count == 1
                }
            } else if !isLight, var baseLuma = slotLumas.min() {
                if let hdr = frame.headerCanvasRGB, hdr.chroma <= 12,
                   hdr.luma < baseLuma, frame.canvasRGB.luma - hdr.luma <= 12
                {
                    baseLuma = hdr.luma
                }
                slots.removeAll { slot in
                    guard slot.bgRGB.luma - baseLuma >= 19 else { return false }
                    return slotLumas.filter { abs($0 - slot.bgRGB.luma) <= 2 }.count == 1
                }
            }
        }

        return slots
    }

    private static func isGreenSelectedRow(
        frame: SidebarFrame,
        rowTop: Int,
        rowBottom: Int,
        avatar: PixelRect,
        scale: Double
    ) -> Bool {
        let insetY = max(4, Int((5.0 * scale).rounded()))
        let topY = min(rowBottom - 1, rowTop + insetY)
        let botY = max(rowTop, rowBottom - insetY - 1)
        let midY = (rowTop + rowBottom) / 2

        let stripStart = min(frame.listRight - 1, avatar.maxX + max(8, Int((12.0 * scale).rounded())))
        let stripEnd = max(stripStart + 1, frame.listRight - max(6, Int((10.0 * scale).rounded())))

        var greenHits = 0
        var total = 0

        let steps = 12
        for i in 0..<steps {
            let x = stripStart + ((stripEnd - stripStart) * i) / max(1, steps - 1)
            for y in [topY, botY] {
                if frame.rgb(x: x, y: y).isSelectedGreen { greenHits += 1 }
                total += 1
            }
        }

        // Probe left margin (outside avatar) and right margin (avoiding rounded corner inset).
        let leftProbeX = frame.listLeft + max(4, Int((8.0 * scale).rounded()))
        if leftProbeX < avatar.minX - 2 {
            for y in [topY + insetY, midY, botY - insetY] {
                if frame.rgb(x: leftProbeX, y: y).isSelectedGreen { greenHits += 1 }
                total += 1
            }
        }
        let rightProbeX = frame.listRight - max(6, Int((10.0 * scale).rounded()))
        for y in [topY + insetY, midY, botY - insetY] {
            if frame.rgb(x: rightProbeX, y: y).isSelectedGreen { greenHits += 1 }
            total += 1
        }

        // Probe gutter between avatar and text.
        let gutterX = min(frame.listRight - 1, avatar.maxX + max(3, Int((4.0 * scale).rounded())))
        for y in [midY, botY] {
            if frame.rgb(x: gutterX, y: y).isSelectedGreen { greenHits += 1 }
            total += 1
        }

        return total > 0 && greenHits * 100 >= total * 30
    }

    private static func verifyUnoccludedRowBackdrop(
        frame: SidebarFrame,
        rowTop: Int,
        rowBottom: Int,
        avatar: PixelRect,
        scale: Double
    ) -> RGB? {
        let midY = (rowTop + rowBottom) / 2
        let marginPad = max(3, Int((4.0 * scale).rounded()))
        let topStripY = min(rowBottom - 1, rowTop + marginPad)
        let botStripY = max(rowTop, rowBottom - marginPad - 1)

        // Sample row's neutral background from outer left margin, gutter below avatar midline, and outer right margin.
        var probes: [RGB] = []
        probes.reserveCapacity(12)
        let leftX = frame.listLeft + max(2, Int((3.0 * scale).rounded()))
        if leftX < avatar.minX - 2 {
            for y in [rowTop + marginPad * 2, midY, rowBottom - marginPad * 2] {
                probes.append(frame.rgb(x: leftX, y: y))
            }
        }
        let rightX = frame.listRight - max(3, Int((4.0 * scale).rounded()))
        for y in [rowTop + marginPad * 2, midY, rowBottom - marginPad * 2] {
            probes.append(frame.rgb(x: rightX, y: y))
        }
        let gutterX = min(frame.listRight - 1, avatar.maxX + max(2, Int((3.0 * scale).rounded())))
        for y in [midY, rowBottom - marginPad * 2] {
            probes.append(frame.rgb(x: gutterX, y: y))
        }

        guard !probes.isEmpty else { return nil }
        let rs = probes.map(\.r).sorted()
        let gs = probes.map(\.g).sorted()
        let bs = probes.map(\.b).sorted()
        let m = probes.count / 2
        let bg = RGB(r: rs[m], g: gs[m], b: bs[m])

        // Row backdrop must be neutral and close to the sidebar canvas (allows normal and pinned rows
        // with Δluma ≈ 9–15, while rejecting colored highlights and unfocused gray selection rows Δluma ≥ 19).
        guard bg.chroma <= 16, !bg.isSelectedGreen,
              abs(bg.luma - frame.canvasRGB.luma) <= 18 else { return nil }

        // Left and right margins of an unoccluded row must agree with the row backdrop.
        if leftX < avatar.minX - 2 {
            let leftMid = frame.rgb(x: leftX, y: midY)
            let rightMid = frame.rgb(x: rightX, y: midY)
            guard leftMid.maxDiff(bg) <= 12, rightMid.maxDiff(bg) <= 12 else { return nil }
        }

        // Check horizontal uniformity on clean top and bottom margin strips (past any top-right unread badge).
        let stripX0 = min(frame.listRight - 6, avatar.maxX + max(10, Int((16.0 * scale).rounded())))
        let stripX1 = frame.listRight - max(4, Int((6.0 * scale).rounded()))
        guard stripX1 > stripX0 + 20 else { return nil }
        let stripSpan = stripX1 - stripX0

        for stripY in [topStripY, botStripY] {
            var fillDeviations = 0
            var sharpEdgeHits = 0
            for x in stripX0..<stripX1 {
                let c = frame.rgb(x: x, y: stripY)
                let diff = c.maxDiff(bg)
                if diff >= 6 { fillDeviations += 1 }
                if diff >= 14 { sharpEdgeHits += 1 }
            }
            if fillDeviations * 100 >= stripSpan * 12 { return nil }
            if sharpEdgeHits >= max(3, Int((4.0 * scale).rounded())) { return nil }
        }

        // Check for a continuous vertical popup/popover border cutting through the row's text area.
        let vStart = rowTop + max(4, Int((5.0 * scale).rounded()))
        let vEnd = rowBottom - max(4, Int((5.0 * scale).rounded()))
        let vSpan = max(1, vEnd - vStart)
        let vStride = max(1, Int(scale.rounded()))
        let sampleRows = max(1, (vSpan + vStride - 1) / vStride)
        for x in stride(from: stripX0, to: stripX1, by: max(1, Int(scale.rounded()))) {
            var edgeCount = 0
            var y = vStart
            while y < vEnd {
                let c = frame.rgb(x: x, y: y)
                let prev = frame.rgb(x: x - 1, y: y)
                if c.maxDiff(prev) >= 12 || c.maxDiff(bg) >= 14 {
                    edgeCount += 1
                }
                y += vStride
            }
            if edgeCount * 100 >= sampleRows * 55 {
                return nil
            }
        }

        return bg
    }

    private static func detectUnreadBadge(
        frame: SidebarFrame,
        rowTop: Int,
        rowBottom: Int,
        avatar: PixelRect,
        scale: Double
    ) -> PixelRect? {
        let bx0 = max(frame.listLeft, avatar.maxX - Int((26.0 * scale).rounded()))
        let bx1 = min(frame.listRight, avatar.maxX + Int((24.0 * scale).rounded()))
        let by0 = max(rowTop, avatar.minY - Int((18.0 * scale).rounded()))
        let by1 = min(rowBottom, avatar.minY + Int((26.0 * scale).rounded()))
        guard bx1 > bx0 + 6, by1 > by0 + 6 else { return nil }

        var rx0 = bx1
        var rx1 = bx0
        var ry0 = by1
        var ry1 = by0
        var redCount = 0
        var outsideRedCount = 0
        var extTopMinX = bx1
        var extTopMaxX = bx0
        var extRightMinY = by1
        var extRightMaxY = by0

        for y in by0..<by1 {
            for x in bx0..<bx1 {
                if frame.rgb(x: x, y: y).isUnreadRed {
                    rx0 = min(rx0, x)
                    rx1 = max(rx1, x + 1)
                    ry0 = min(ry0, y)
                    ry1 = max(ry1, y + 1)
                    redCount += 1
                    if y < avatar.minY || x >= avatar.maxX {
                        outsideRedCount += 1
                        if y < avatar.minY {
                            extTopMinX = min(extTopMinX, x)
                            extTopMaxX = max(extTopMaxX, x + 1)
                        }
                        if x >= avatar.maxX {
                            extRightMinY = min(extRightMinY, y)
                            extRightMaxY = max(extRightMaxY, y + 1)
                        }
                    }
                }
            }
        }
        guard redCount > 0, rx1 > rx0, ry1 > ry0 else { return nil }

        // A real unread badge protrudes outside the avatar top or right edge into the row margin/gutter,
        // and its protruding cap itself must be numbered-badge-sized (rejecting 8-10pt mute dots even when
        // adjacent to a red 9-grid corner tile inside the avatar).
        let minProtrude = max(2, Int((2.5 * scale).rounded()))
        let minOutsideRed = max(6, Int((6.0 * scale * scale).rounded()))
        let protrudesTop = ry0 <= avatar.minY - minProtrude
        let protrudesRight = rx1 >= avatar.maxX + minProtrude
        let extTopW = max(0, extTopMaxX - extTopMinX)
        let extRightH = max(0, extRightMaxY - extRightMinY)
        let minExteriorCapSpan = max(11, Int((11.5 * scale).rounded()))
        guard (protrudesTop || protrudesRight),
              outsideRedCount >= minOutsideRed,
              max(extTopW, extRightH) >= minExteriorCapSpan else { return nil }

        let rw = rx1 - rx0
        let rh = ry1 - ry0

        // Small red mute dot (~8-10pt) carries no numeric count -> unread == nil.
        let minNumberedSize = max(11, Int((12.0 * scale).rounded()))
        let maxBadgeH = Int((28.0 * scale).rounded())
        let maxBadgeW = Int((48.0 * scale).rounded())
        guard rw >= minNumberedSize, rh >= minNumberedSize,
              rh <= maxBadgeH, rw <= maxBadgeW,
              Double(rw) >= Double(rh) * 0.78 else { return nil }

        // Verify convex circular/pill 4-quadrant fill symmetry so an L-shaped merge of a protruding red
        // mute dot and an interior red avatar corner tile (empty TL/BR quadrants) is rejected.
        let midX = rx0 + rw / 2
        let midY = ry0 + rh / 2
        let quadrants = [
            (rx0, midX, ry0, midY),
            (midX, rx1, ry0, midY),
            (rx0, midX, midY, ry1),
            (midX, rx1, midY, ry1),
        ]
        for (qx0, qx1, qy0, qy1) in quadrants {
            let qArea = (qx1 - qx0) * (qy1 - qy0)
            guard qArea > 0 else { return nil }
            var qFill = 0
            for y in qy0..<qy1 {
                for x in qx0..<qx1 {
                    let c = frame.rgb(x: x, y: y)
                    if c.isUnreadRed || (c.g >= 155 && c.b >= 155 && c.r >= 175) {
                        qFill += 1
                    }
                }
            }
            guard qFill * 100 >= qArea * 48 else { return nil }
        }

        // Require bright white digit pixels inside the red badge interior.
        let inX0 = rx0 + max(1, rw / 8)
        let inX1 = rx1 - max(1, rw / 8)
        let inY0 = ry0 + max(1, rh / 8)
        let inY1 = ry1 - max(1, rh / 8)
        guard inX1 > inX0, inY1 > inY0 else { return nil }

        var whiteCount = 0
        var interiorRed = 0
        for y in inY0..<inY1 {
            for x in inX0..<inX1 {
                let c = frame.rgb(x: x, y: y)
                if c.g >= 155 && c.b >= 155 && c.r >= 175 {
                    whiteCount += 1
                } else if c.isUnreadRed {
                    interiorRed += 1
                }
            }
        }
        let minWhite = max(4, Int((4.0 * scale * scale).rounded()))
        guard whiteCount >= minWhite, redCount * 100 >= (rw * rh) * 30, interiorRed >= minWhite else {
            return nil
        }

        return PixelRect(minX: rx0, minY: ry0, maxX: rx1, maxY: ry1)
    }

    // MARK: - Stage 3: Bounded Vision OCR

    private static func recognizeRows(
        in frame: SidebarFrame,
        rows: [SidebarRowSlot]
    ) throws -> [SidebarObservation] {
        guard !rows.isEmpty else { return [] }

        // Group contiguous validated rows so skipped green selected rows and popup-occluded rows are never passed to Vision.
        var groups: [[SidebarRowSlot]] = []
        for row in rows {
            if var lastGroup = groups.last, let prev = lastGroup.last,
               row.rowTop - prev.rowBottom <= max(8, prev.rowHeight / 4),
               lastGroup.count < maxChunkRows
            {
                lastGroup.append(row)
                groups[groups.count - 1] = lastGroup
            } else {
                groups.append([row])
            }
        }

        let upscale = frame.scale < 1.5
        var allObservations: [SidebarObservation] = []

        for group in groups {
            guard let first = group.first, let last = group.last else { continue }
            let cropX0 = max(frame.listLeft, (group.map(\.textLeft).min() ?? first.textLeft) - max(2, Int((2.0 * frame.scale).rounded())))
            let cropX1 = min(frame.listRight, group.map(\.textRight).max() ?? first.textRight)
            let cropY0 = first.rowTop
            let cropY1 = last.rowBottom
            let cropW = cropX1 - cropX0
            let cropH = cropY1 - cropY0
            guard cropW >= 40, cropH >= 30,
                  let tile = frame.image.cropping(to: CGRect(x: cropX0, y: cropY0, width: cropW, height: cropH))
            else { continue }

            let input: CGImage
            let scaleFactor: Double
            let padX: Int
            let padY: Int
            if upscale {
                scaleFactor = 2.0
                padX = 24
                padY = 24
                guard let padded = upscaleAndPad(tile, scale: 2, bg: frame.canvasRGB, padX: padX, padY: padY) else {
                    continue
                }
                input = padded
            } else {
                scaleFactor = 1.0
                padX = 0
                padY = 0
                input = tile
            }

            let rawObs = try performVisionOCR(
                on: input,
                languages: ["zh-Hans", "zh-Hant", "en-US"],
                languageCorrection: true
            )
            let inputW = Double(input.width)
            let inputH = Double(input.height)

            for obs in rawObs {
                // Convert Vision bottom-left normalized rect to frame top-left pixel coordinates.
                let pxInInputX0 = obs.box.minX * inputW
                let pxInInputX1 = obs.box.maxX * inputW
                let pxInInputY0 = (1.0 - obs.box.maxY) * inputH
                let pxInInputY1 = (1.0 - obs.box.minY) * inputH

                let localX0 = (pxInInputX0 - Double(padX)) / scaleFactor
                let localX1 = (pxInInputX1 - Double(padX)) / scaleFactor
                let localY0 = (pxInInputY0 - Double(padY)) / scaleFactor
                let localY1 = (pxInInputY1 - Double(padY)) / scaleFactor

                let minX = max(cropX0, min(cropX1, cropX0 + Int(floor(localX0))))
                let maxX = max(minX + 1, min(cropX1, cropX0 + Int(ceil(localX1))))
                let minY = max(cropY0, min(cropY1, cropY0 + Int(floor(localY0))))
                let maxY = max(minY + 1, min(cropY1, cropY0 + Int(ceil(localY1))))

                let rect = PixelRect(minX: minX, minY: minY, maxX: maxX, maxY: maxY)
                allObservations.append(SidebarObservation(text: obs.text, rect: rect, confidence: obs.confidence))
            }
        }

        return allObservations
    }

    private static func upscaleAndPad(
        _ image: CGImage,
        scale: Int,
        bg: RGB,
        padX: Int,
        padY: Int
    ) -> CGImage? {
        let sw = image.width * scale
        let sh = image.height * scale
        let nw = sw + padX * 2
        let nh = sh + padY * 2
        guard nw > 0, nh > 0, nw <= 4_096, nh <= 4_096,
              let ctx = CGContext(
                  data: nil,
                  width: nw,
                  height: nh,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.setFillColor(
            red: CGFloat(bg.r) / 255.0,
            green: CGFloat(bg.g) / 255.0,
            blue: CGFloat(bg.b) / 255.0,
            alpha: 1
        )
        ctx.fill(CGRect(x: 0, y: 0, width: nw, height: nh))
        ctx.draw(image, in: CGRect(x: padX, y: padY, width: sw, height: sh))
        return ctx.makeImage()
    }

    private static func performVisionOCR(
        on image: CGImage,
        languages: [String],
        languageCorrection: Bool,
        minimumTextHeight: Float? = nil
    ) throws -> [(text: String, box: CGRect, confidence: Float)] {
        var out: [(text: String, box: CGRect, confidence: Float)] = []
        var errOut: Error?
        let request = VNRecognizeTextRequest { req, err in
            if let err { errOut = err; return }
            guard let results = req.results as? [VNRecognizedTextObservation] else { return }
            for item in results {
                guard let top = item.topCandidates(1).first else { continue }
                let trimmed = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { continue }
                out.append((trimmed, item.boundingBox, top.confidence))
            }
        }
        request.recognitionLevel = .accurate
        request.recognitionLanguages = languages
        request.usesLanguageCorrection = languageCorrection
        if let minimumTextHeight {
            request.minimumTextHeight = minimumTextHeight
        }
        let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
        try handler.perform([request])
        if let errOut { throw errOut }
        return out
    }

    private static func readUnreadCount(in frame: SidebarFrame, badge: PixelRect) throws -> Int? {
        let w = badge.width
        let h = badge.height
        guard w >= 8, h >= 8, w <= 160, h <= 100 else { return nil }

        // Estimate red background's green/blue channel level so white antialiased digits isolate cleanly.
        var redGBs: [Int] = []
        redGBs.reserveCapacity(w * h)
        var rowRedMinX = [Int](repeating: w, count: h)
        var rowRedMaxX = [Int](repeating: -1, count: h)
        var colRedMinY = [Int](repeating: h, count: w)
        var colRedMaxY = [Int](repeating: -1, count: w)

        for dy in 0..<h {
            for dx in 0..<w {
                let c = frame.rgb(x: badge.minX + dx, y: badge.minY + dy)
                if c.isUnreadRed {
                    redGBs.append(min(c.g, c.b))
                    if dx < rowRedMinX[dy] { rowRedMinX[dy] = dx }
                    if dx > rowRedMaxX[dy] { rowRedMaxX[dy] = dx }
                    if dy < colRedMinY[dx] { colRedMinY[dx] = dy }
                    if dy > colRedMaxY[dx] { colRedMaxY[dx] = dy }
                }
            }
        }
        guard !redGBs.isEmpty else { return nil }
        redGBs.sort()
        let bgGB = redGBs[redGBs.count / 2]
        let denom = max(20, 255 - bgGB)

        // Include only interior pixels strictly enclosed on all 4 sides by red badge pixels so light
        // sidebar background outside the rounded circle/pill can never leak into the digit mask.
        let rimInset = h >= 28 ? 2 : 1
        var gray = [UInt8](repeating: 255, count: w * h)

        for dy in 0..<h {
            guard rowRedMaxX[dy] - rowRedMinX[dy] >= rimInset * 2 else { continue }
            for dx in (rowRedMinX[dy] + rimInset)...(rowRedMaxX[dy] - rimInset) {
                guard colRedMaxY[dx] - colRedMinY[dx] >= rimInset * 2,
                      dy >= colRedMinY[dx] + rimInset,
                      dy <= colRedMaxY[dx] - rimInset else { continue }
                let c = frame.rgb(x: badge.minX + dx, y: badge.minY + dy)
                let gb = min(c.g, c.b)
                if c.r >= 150 && gb > bgGB + 18 {
                    let strength = min(255, max(0, ((gb - bgGB) * 255) / denom))
                    gray[dy * w + dx] = UInt8(255 - strength)
                }
            }
        }

        var minX = w
        var maxX = 0
        var minY = h
        var maxY = 0
        for dy in 0..<h {
            for dx in 0..<w where gray[dy * w + dx] < 220 {
                if dx < minX { minX = dx }
                if dx + 1 > maxX { maxX = dx + 1 }
                if dy < minY { minY = dy }
                if dy + 1 > maxY { maxY = dy + 1 }
            }
        }
        guard maxX > minX, maxY > minY else { return nil }

        let cs = CGColorSpaceCreateDeviceGray()
        guard let maskCtx = CGContext(
            data: &gray,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ), let maskImg = maskCtx.makeImage(),
              let tight = maskImg.cropping(to: CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY))
        else { return nil }

        // Anchor the extracted badge glyph onto a synthetic upright text baseline ("Count ") so
        // Vision's text-line detector and orientation classifier never drop lone digits or flip 6/9.
        let targetCapH: CGFloat = 44.0
        let fontSize = targetCapH / 0.72
        let font = CTFontCreateUIFontForLanguage(.system, fontSize, nil)
            ?? CTFontCreateWithName("HelveticaNeue" as CFString, fontSize, nil)
        let capH = max(24.0, CTFontGetCapHeight(font))
        let descent = CTFontGetDescent(font)
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: CGColor(gray: 0.0, alpha: 1.0),
        ]
        guard let attrStr = CFAttributedStringCreate(kCFAllocatorDefault, "Count " as CFString, attrs as CFDictionary) else {
            return nil
        }
        let line = CTLineCreateWithAttributedString(attrStr)
        let prefixW = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let scaleUp = capH / CGFloat(tight.height)
        let glyphW = CGFloat(tight.width) * scaleUp
        let pad: CGFloat = 32.0
        let outW = min(512, Int(ceil(pad * 2 + prefixW + glyphW + 16)))
        let outH = min(220, Int(ceil(pad * 2 + capH + descent + 16)))
        guard outW > 0, outH > 0,
              let outCtx = CGContext(
                  data: nil,
                  width: outW,
                  height: outH,
                  bitsPerComponent: 8,
                  bytesPerRow: outW,
                  space: cs,
                  bitmapInfo: CGImageAlphaInfo.none.rawValue
              ) else { return nil }
        outCtx.interpolationQuality = .high
        outCtx.setFillColor(gray: 1.0, alpha: 1.0)
        outCtx.fill(CGRect(x: 0, y: 0, width: outW, height: outH))

        let baseY = pad + ceil(descent)
        outCtx.textMatrix = .identity
        outCtx.textPosition = CGPoint(x: pad, y: baseY)
        CTLineDraw(line, outCtx)
        outCtx.draw(tight, in: CGRect(x: pad + prefixW, y: baseY, width: glyphW, height: capH))
        guard let ready = outCtx.makeImage() else { return nil }

        let obs = try performVisionOCR(
            on: ready,
            languages: ["en-US"],
            languageCorrection: false
        )
        let joined = obs.sorted { $0.box.minX < $1.box.minX }
            .map(\.text)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = joined.range(of: #"(?i)^count\s+"#, options: .regularExpression) else { return nil }
        return parseUnreadDigits(String(joined[range.upperBound...]))
    }

    private static func parseUnreadDigits(_ raw: String) -> Int? {
        let compact = raw.filter { !$0.isWhitespace }
        guard !compact.isEmpty, compact.count <= 4 else { return nil }
        let stem = compact.hasSuffix("+") ? String(compact.dropLast()) : compact
        guard !stem.isEmpty else { return nil }
        var normalized = ""
        for ch in stem {
            switch ch {
            case "0"..."9": normalized.append(ch)
            case "I", "l", "|": normalized.append("1")
            case "O", "o": normalized.append("0")
            case "S", "s": normalized.append("5")
            default: return nil
            }
        }
        guard let value = Int(normalized), (1...999).contains(value) else { return nil }
        return value
    }

    // MARK: - Stage 4: Row Parsing, Timestamp Split, Title Truncation Rejection, Summary Flagging

    private static func parseRow(
        _ row: SidebarRowSlot,
        in frame: SidebarFrame,
        observations: [SidebarObservation]
    ) throws -> (reading: SidebarReading, titleObs: [SidebarObservation])? {
        let rowH = Double(row.rowHeight)
        let splitY = Double(row.rowTop) + rowH * 0.53
        let minMidY = Double(row.rowTop) + rowH * 0.08
        let maxMidY = Double(row.rowBottom) - rowH * 0.08

        let rowObs = observations.filter { obs in
            guard obs.rect.midY >= minMidY && obs.rect.midY <= maxMidY else { return false }
            guard Double(obs.rect.height) <= rowH * 0.44 else { return false }
            // Ignore any observation overlapping a protruding unread badge over the avatar corner.
            if let badge = row.unreadBadge, obs.rect.area > 0,
               obs.rect.intersectionArea(with: badge) * 2 >= obs.rect.area
            {
                return false
            }
            return obs.rect.maxX > row.textLeft
        }

        let upper = rowObs.filter { $0.rect.midY < splitY }.sorted { $0.rect.minX < $1.rect.minX }
        let lower = rowObs.filter { $0.rect.midY >= splitY }.sorted { $0.rect.minX < $1.rect.minX }
        guard !upper.isEmpty, !lower.isEmpty else { return nil }

        // 1. Parse upper band into (title, timeLabel, titleObs) with conservative truncation rejection.
        guard let (title, timeLabel, titleObs) = parseUpperBand(upper, row: row, frame: frame) else { return nil }

        // 2. Parse lower band into (summary, truncated), excluding optional muted bell icon on the right.
        guard let (summary, truncated) = parseLowerBand(lower, row: row, frame: frame) else { return nil }

        // 3. Read unread badge count if a numbered red badge sits over the avatar corner.
        let unread: Int?
        if let badge = row.unreadBadge {
            unread = try readUnreadCount(in: frame, badge: badge)
        } else {
            unread = nil
        }

        let reading = SidebarReading(
            title: title,
            summary: summary,
            timeLabel: timeLabel,
            unread: unread,
            truncated: truncated
        )
        return (reading, titleObs)
    }

    private struct TitleInkMetrics {
        let minY: Int
        let maxY: Int
        let topOffset: Int
        let botOffset: Int
        let height: Int
        let hasRazorFlatTop: Bool
    }

    private static func measureTitleInkMetrics(
        slot: SidebarRowSlot,
        titleObs: [SidebarObservation],
        in frame: SidebarFrame
    ) -> TitleInkMetrics? {
        guard let first = titleObs.first else { return nil }
        let padY = max(4, Int((4.0 * frame.scale).rounded()))
        let x0 = max(slot.textLeft, first.rect.minX - max(2, Int((2.0 * frame.scale).rounded())))
        let x1 = min(slot.textRight, (titleObs.map(\.rect.maxX).max() ?? first.rect.maxX) + max(2, Int((2.0 * frame.scale).rounded())))
        let y0 = max(slot.rowTop, (titleObs.map(\.rect.minY).min() ?? slot.rowTop) - padY)
        let y1 = min(slot.rowTop + (slot.rowHeight * 58) / 100, (titleObs.map(\.rect.maxY).max() ?? (slot.rowTop + slot.rowHeight / 2)) + padY)
        guard x1 > x0 + 6, y1 > y0 + 4 else { return nil }

        var maxOverall = 0
        for y in y0..<y1 {
            for x in x0..<x1 {
                let d = frame.rgb(x: x, y: y).maxDiff(slot.bgRGB)
                if d > maxOverall { maxOverall = d }
            }
        }
        let inkThresh = max(18, min(28, maxOverall / 5))
        guard maxOverall >= inkThresh * 2 else { return nil }

        var minY = y1
        var maxY = y0
        for y in y0..<y1 {
            var hit = false
            for x in x0..<x1 {
                if frame.rgb(x: x, y: y).maxDiff(slot.bgRGB) >= inkThresh {
                    hit = true
                    break
                }
            }
            if hit {
                if y < minY { minY = y }
                maxY = y + 1
            }
        }
        guard maxY > minY else { return nil }

        // Detect a razor-sharp horizontal scroll-clip across the topmost ink scanline:
        // zero ink immediately above minY, while >= 3 distinct horizontal stroke runs hit strong
        // full-contrast ink (>= 65% of maxOverall) right on minY.
        let strongThresh = max(inkThresh, (maxOverall * 65) / 100)
        var aboveHasInk = false
        if minY > 0 {
            let checkAboveY = minY - 1
            for x in x0..<x1 {
                if frame.rgb(x: x, y: checkAboveY).maxDiff(slot.bgRGB) >= inkThresh {
                    aboveHasInk = true
                    break
                }
            }
        }
        var strongRunsOnTop = 0
        var inRun = false
        for x in x0..<x1 {
            let isStrong = frame.rgb(x: x, y: minY).maxDiff(slot.bgRGB) >= strongThresh
            if isStrong {
                if !inRun {
                    strongRunsOnTop += 1
                    inRun = true
                }
            } else {
                inRun = false
            }
        }
        let hasRazorFlatTop = !aboveHasInk && strongRunsOnTop >= 3

        return TitleInkMetrics(
            minY: minY,
            maxY: maxY,
            topOffset: minY - slot.rowTop,
            botOffset: maxY - slot.rowTop,
            height: maxY - minY,
            hasRazorFlatTop: hasRazorFlatTop
        )
    }

    private static func hasTallTitleGlyphs(_ title: String) -> Bool {
        title.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)
                || (scalar.value >= 0x41 && scalar.value <= 0x5A)
                || (scalar.value >= 0x30 && scalar.value <= 0x39)
        }
    }

    private static func isFlatHeaderTopClippedFirstRow(
        first: (slot: SidebarRowSlot, reading: SidebarReading, titleObs: [SidebarObservation]),
        siblings: [(slot: SidebarRowSlot, reading: SidebarReading, titleObs: [SidebarObservation])],
        in frame: SidebarFrame
    ) -> Bool {
        guard let m0 = measureTitleInkMetrics(slot: first.slot, titleObs: first.titleObs, in: frame) else {
            return false
        }
        let scale = frame.scale
        let tall0 = hasTallTitleGlyphs(first.reading.title)

        // Compare against complete sibling rows with tall glyphs so layout template variations
        // (compact 64pt vs standard 80pt) never trigger generic drops on unclipped first rows.
        let sibMetrics = siblings.compactMap { sib -> TitleInkMetrics? in
            guard hasTallTitleGlyphs(sib.reading.title) else { return nil }
            return measureTitleInkMetrics(slot: sib.slot, titleObs: sib.titleObs, in: frame)
        }
        if tall0 && !sibMetrics.isEmpty {
            let sortedTop = sibMetrics.map(\.topOffset).sorted()
            let sortedBot = sibMetrics.map(\.botOffset).sorted()
            let sortedH = sibMetrics.map(\.height).sorted()
            let mid = sibMetrics.count / 2
            let sibTop = sortedTop[mid]
            let sibBot = sortedBot[mid]
            let sibH = sortedH[mid]

            let clipTol = max(3, Int((2.5 * scale).rounded()))
            let botTol = max(4, Int((3.5 * scale).rounded()))
            let topShift = m0.topOffset - sibTop
            let heightLoss = sibH - m0.height
            let botDelta = abs(m0.botOffset - sibBot)
            return topShift >= clipTol && heightLoss >= clipTol && botDelta <= botTol
        }

        // Single-row (or no tall-glyph siblings) fallback: severely shortened title height with a
        // razor-flat multi-stroke clip aligned at or below the avatar top.
        let minExpectedTallH = max(10, Int((10.5 * scale).rounded()))
        if tall0 && sibMetrics.isEmpty && m0.height < minExpectedTallH && m0.hasRazorFlatTop
            && m0.minY >= first.slot.avatar.minY - max(2, Int((2.0 * scale).rounded()))
        {
            return true
        }
        return false
    }

    private static func tightInkMinX(in rect: PixelRect, frame: SidebarFrame, bgRGB: RGB) -> Int {
        guard rect.width >= 2, rect.height >= 2 else { return rect.minX }
        for x in rect.minX..<rect.maxX {
            for y in rect.minY..<rect.maxY {
                if frame.rgb(x: x, y: y).maxDiff(bgRGB) >= 18 {
                    return x
                }
            }
        }
        return rect.minX
    }

    private static func parseUpperBand(
        _ upper: [SidebarObservation],
        row: SidebarRowSlot,
        frame: SidebarFrame
    ) -> (title: String, timeLabel: String, titleObs: [SidebarObservation])? {
        let textW = Double(row.textRight - row.textLeft)
        var titleObs = upper
        var timeLabel = ""
        var timestampMinX: Int?

        // Try two right-aligned tokens forming one timestamp (e.g. "上午" + "10:20", "10:20" + "AM").
        if titleObs.count >= 2 {
            let last = titleObs[titleObs.count - 1]
            let prev = titleObs[titleObs.count - 2]
            let combined = "\(prev.text) \(last.text)"
            let prevInkMinX = tightInkMinX(in: prev.rect, frame: frame, bgRGB: row.bgRGB)
            let smallGap = Double(last.rect.minX - prev.rect.maxX) <= Double(max(last.rect.height, prev.rect.height)) * 1.0
            let rightAligned = Double(last.rect.maxX) >= Double(row.textRight) - textW * 0.24
                && Double(prevInkMinX) >= Double(row.textLeft) + textW * 0.42
            if smallGap && rightAligned && isSidebarTimestamp(combined) {
                timeLabel = cleanTimeLabel(combined)
                timestampMinX = prevInkMinX
                titleObs.removeLast(2)
            }
        }

        // Otherwise try the single rightmost observation as a timestamp.
        var mergedWithoutGap = false
        if timeLabel.isEmpty, let last = titleObs.last {
            let lastInkMinX = tightInkMinX(in: last.rect, frame: frame, bgRGB: row.bgRGB)
            let rightAligned = Double(last.rect.maxX) >= Double(row.textRight) - textW * 0.24
                && Double(lastInkMinX) >= Double(row.textLeft) + textW * 0.42
            let reachesRightZone = Double(last.rect.maxX) >= Double(row.textRight) - textW * 0.24
            if titleObs.count >= 2 && rightAligned && isSidebarTimestamp(last.text) {
                timeLabel = cleanTimeLabel(last.text)
                timestampMinX = lastInkMinX
                titleObs.removeLast()
            } else if reachesRightZone,
                      let split = splitMergedTitleAndTimestamp(last.text)
            {
                // Vision merged a long title and right-aligned timestamp into one observation.
                timeLabel = cleanTimeLabel(split.time)
                let est = estimateMergedTimestampMinX(
                    obs: last,
                    titlePart: split.title,
                    timePart: split.time,
                    row: row,
                    frame: frame
                )
                timestampMinX = est.minX
                if !est.foundCleanGap {
                    mergedWithoutGap = true
                }
                let adjustedMaxX = max(last.rect.minX + 1, (timestampMinX ?? last.rect.maxX) - 2)
                titleObs[titleObs.count - 1] = SidebarObservation(
                    text: split.title,
                    rect: PixelRect(minX: last.rect.minX, minY: last.rect.minY, maxX: adjustedMaxX, maxY: last.rect.maxY),
                    confidence: last.confidence
                )
            }
        }
        guard !mergedWithoutGap else { return nil }

        // If a far-right garbage fragment sits in the timestamp slot after a large gap, exclude it from title.
        if timestampMinX == nil && titleObs.count >= 2, let last = titleObs.last {
            let prev = titleObs[titleObs.count - 2]
            let gap = Double(last.rect.minX - prev.rect.maxX)
            let farRight = Double(last.rect.minX) >= Double(row.textLeft) + textW * 0.64
                && Double(last.rect.maxX) >= Double(row.textRight) - textW * 0.16
            if farRight && gap >= max(Double(prev.rect.height) * 2.2, textW * 0.16) {
                timestampMinX = last.rect.minX
                titleObs.removeLast()
            }
        }

        guard !titleObs.isEmpty else { return nil }

        // Title must be left-aligned at the row's text start.
        let firstTitle = titleObs[0]
        guard Double(firstTitle.rect.minX - row.textLeft) <= textW * 0.22 else { return nil }

        // Reject low-confidence title fragments.
        for piece in titleObs {
            let cleaned = WeChatText.singleLine(WeChatText.sanitize(piece.text, as: .ocrTitle))
            guard !cleaned.isEmpty else { return nil }
            let minConf: Float = cleaned.unicodeScalars.count <= 3 ? 0.45 : 0.30
            guard piece.confidence >= minConf else { return nil }
        }

        let joinedTitle = joinPieces(titleObs.map { WeChatText.singleLine(WeChatText.sanitize($0.text, as: .ocrTitle)) })
        guard isValidSidebarTitle(joinedTitle) else { return nil }

        // Conservative title truncation check 1: explicit ellipsis / truncation punctuation in text.
        guard !hasTitleTruncationText(joinedTitle) else { return nil }

        // Conservative title truncation checks 2-4: pixel-level ellipsis, unexplained trailing ink, right-edge crowding.
        let titleHeight = Double(titleObs.map(\.rect.height).max() ?? max(14, Int((15.0 * frame.scale).rounded())))
        let stripTop = max(row.rowTop + 2, (titleObs.map(\.rect.minY).min() ?? (row.rowTop + 6)) - max(3, Int((3.0 * frame.scale).rounded())))
        let stripBottom = min(
            Int((Double(row.rowTop) + Double(row.rowHeight) * 0.54).rounded()),
            (titleObs.map(\.rect.maxY).max() ?? (row.rowTop + row.rowHeight / 2)) + max(3, Int((3.0 * frame.scale).rounded()))
        )
        let stripLeft = max(row.textLeft, firstTitle.rect.minX - max(2, Int((2.0 * frame.scale).rounded())))
        let stripRight = min(
            row.textRight,
            timestampMinX.map { max(stripLeft + 1, $0 - max(2, Int((2.0 * frame.scale).rounded()))) } ?? row.textRight
        )
        guard stripRight > stripLeft + 8, stripBottom > stripTop + 4 else { return nil }

        let titleStrip = PixelRect(minX: stripLeft, minY: stripTop, maxX: stripRight, maxY: stripBottom)
        let inkProfile = scanStripInk(in: frame, rect: titleStrip, bgRGB: row.bgRGB)

        // Check 2: pixel ellipsis (catches Vision omitting "..." or "…").
        if hasPixelEllipsis(profile: inkProfile, expectedTextHeight: titleHeight, trailingOnly: false) {
            return nil
        }

        // Check 3: unexplained ink strictly to the right of Vision's title bounding box.
        let ocrTitleMaxX = titleObs.map(\.rect.maxX).max() ?? stripLeft
        let unexplainedTol = max(6, Int((titleHeight * 0.32).rounded()))
        if let lastInkX = inkProfile.lastInkX, lastInkX > ocrTitleMaxX + unexplainedTol {
            return nil
        }

        // Check 4: title ink crowded / hard-clipped right against timestamp or sidebar right margin.
        if let lastInkX = inkProfile.lastInkX {
            if let tMinX = timestampMinX {
                let gapToTime = tMinX - lastInkX
                let minSafeGap = max(5, Int((titleHeight * 0.28).rounded()))
                if gapToTime <= minSafeGap { return nil }
            } else {
                let minRightZone = max(Int((24.0 * frame.scale).rounded()), Int((textW * 0.16).rounded()))
                if lastInkX >= row.textRight - minRightZone { return nil }
            }
        }

        return (joinedTitle, timeLabel, titleObs)
    }

    private static func parseLowerBand(
        _ lower: [SidebarObservation],
        row: SidebarRowSlot,
        frame: SidebarFrame
    ) -> (summary: String, truncated: Bool)? {
        let splitY = Int((Double(row.rowTop) + Double(row.rowHeight) * 0.52).rounded())
        let textW = Double(row.textRight - row.textLeft)

        // Detect optional muted indicator icon on the right of the lower band.
        let mutedIconMinX = detectMutedIndicatorMinX(in: frame, row: row, splitY: splitY)

        // Filter out any Vision observation that sits exclusively on the far-right muted indicator icon.
        var summaryObs: [SidebarObservation] = []
        for (idx, obs) in lower.enumerated() {
            let clean = WeChatText.singleLine(WeChatText.sanitize(obs.text, as: .ocr))
            guard !clean.isEmpty else { continue }
            if isMutedIconArtifact(obs, cleanText: clean, index: idx, all: lower, row: row, mutedIconMinX: mutedIconMinX, scale: frame.scale) {
                continue
            }
            summaryObs.append(obs)
        }
        guard !summaryObs.isEmpty else { return nil }

        // Summary must begin near the left text edge (not floating at far right).
        guard Double(summaryObs[0].rect.minX - row.textLeft) <= textW * 0.26 else { return nil }

        let cleanedPieces = summaryObs.map { WeChatText.singleLine(WeChatText.sanitize($0.text, as: .ocr)) }
            .filter { !$0.isEmpty }
        let summary = joinPieces(cleanedPieces)
        guard isValidSidebarSummary(summary) else { return nil }

        let previewRightLimit = min(
            row.textRight,
            mutedIconMinX.map { max(row.textLeft + 20, $0 - max(3, Int((3.0 * frame.scale).rounded()))) } ?? row.textRight
        )

        var truncated = hasSummaryTruncationText(summary)

        if !truncated {
            let summaryHeight = Double(summaryObs.map(\.rect.height).max() ?? max(12, Int((13.0 * frame.scale).rounded())))
            let stripTop = max(splitY, (summaryObs.map(\.rect.minY).min() ?? splitY) - max(3, Int((3.0 * frame.scale).rounded())))
            let stripBottom = min(row.rowBottom - 2, (summaryObs.map(\.rect.maxY).max() ?? (row.rowBottom - 4)) + max(3, Int((3.0 * frame.scale).rounded())))
            let stripLeft = max(row.textLeft, summaryObs[0].rect.minX - max(2, Int((2.0 * frame.scale).rounded())))
            if previewRightLimit > stripLeft + 8 && stripBottom > stripTop + 4 {
                let strip = PixelRect(minX: stripLeft, minY: stripTop, maxX: previewRightLimit, maxY: stripBottom)
                let profile = scanStripInk(in: frame, rect: strip, bgRGB: row.bgRGB)

                if hasPixelEllipsis(profile: profile, expectedTextHeight: summaryHeight, trailingOnly: true) {
                    truncated = true
                } else if let lastInkX = profile.lastInkX {
                    let ocrMaxX = summaryObs.map(\.rect.maxX).max() ?? stripLeft
                    let unexplainedTol = max(6, Int((summaryHeight * 0.35).rounded()))
                    if lastInkX > ocrMaxX + unexplainedTol {
                        truncated = true
                    } else {
                        let availableW = max(1, previewRightLimit - row.textLeft)
                        let nearRightEdge = lastInkX >= previewRightLimit - max(8, Int((summaryHeight * 0.65).rounded()))
                        let fillsLine = (lastInkX - row.textLeft) * 100 >= availableW * 86
                        if nearRightEdge && fillsLine {
                            truncated = true
                        }
                    }
                }
            }
        }

        return (summary, truncated)
    }

    private static func detectMutedIndicatorMinX(
        in frame: SidebarFrame,
        row: SidebarRowSlot,
        splitY: Int
    ) -> Int? {
        let s = frame.scale
        let zoneLeft = max(row.textLeft + Int((40.0 * s).rounded()), row.textRight - Int((36.0 * s).rounded()))
        let zoneRight = row.textRight
        let zoneTop = splitY + max(2, Int((2.0 * s).rounded()))
        let zoneBottom = row.rowBottom - max(4, Int((4.0 * s).rounded()))
        guard zoneRight > zoneLeft + 8, zoneBottom > zoneTop + 8 else { return nil }

        var colHasInk = [Bool](repeating: false, count: zoneRight - zoneLeft)
        var colTop = [Int](repeating: zoneBottom, count: zoneRight - zoneLeft)
        var colBot = [Int](repeating: zoneTop, count: zoneRight - zoneLeft)

        for x in zoneLeft..<zoneRight {
            let i = x - zoneLeft
            for y in zoneTop..<zoneBottom {
                let c = frame.rgb(x: x, y: y)
                if c.maxDiff(row.bgRGB) >= 16 && c.chroma <= 26 {
                    colHasInk[i] = true
                    colTop[i] = min(colTop[i], y)
                    colBot[i] = max(colBot[i], y + 1)
                }
            }
        }

        guard let lastInkRel = colHasInk.lastIndex(of: true) else { return nil }
        var startRel = lastInkRel
        while startRel > 0 && colHasInk[startRel - 1] { startRel -= 1 }
        let iconW = lastInkRel - startRel + 1
        let iconMinY = colTop[startRel...lastInkRel].min() ?? zoneBottom
        let iconMaxY = colBot[startRel...lastInkRel].max() ?? zoneTop
        let iconH = iconMaxY - iconMinY

        let minIcon = max(8, Int((10.0 * s).rounded()))
        let maxIcon = Int((26.0 * s).rounded())
        guard iconW >= minIcon, iconW <= maxIcon, iconH >= minIcon, iconH <= maxIcon else { return nil }
        let aspect = Double(iconW) / Double(max(1, iconH))
        guard aspect >= 0.65 && aspect <= 1.50 else { return nil }

        // Require a clear background gap immediately to the left of the muted icon.
        let iconMinX = zoneLeft + startRel
        let gapCheckW = max(4, Int((5.0 * s).rounded()))
        guard iconMinX - gapCheckW >= row.textLeft else { return nil }
        for gx in (iconMinX - gapCheckW)..<iconMinX {
            for y in iconMinY..<iconMaxY {
                if frame.rgb(x: gx, y: y).maxDiff(row.bgRGB) >= 16 {
                    return nil
                }
            }
        }
        return iconMinX
    }

    private static let mutedArtifactScalars = Set("🔕🔔🔇∅⊘⊗◯○□▢×✕/\\".unicodeScalars)

    private static func isMutedIconArtifact(
        _ obs: SidebarObservation,
        cleanText: String,
        index: Int,
        all: [SidebarObservation],
        row: SidebarRowSlot,
        mutedIconMinX: Int?,
        scale: Double
    ) -> Bool {
        let scalars = cleanText.unicodeScalars.filter { !$0.properties.isWhitespace }
        if scalars.isEmpty { return true }
        if scalars.allSatisfy({ mutedArtifactScalars.contains($0) }) { return true }
        guard index == all.count - 1 else { return false }
        if let iconX = mutedIconMinX, obs.rect.minX >= iconX - max(3, Int((3.0 * scale).rounded())) {
            return cleanText.count <= 2
        }
        // Even if the icon was slightly outside the strict pixel check, drop a tiny isolated far-right symbol.
        if all.count >= 2 && cleanText.count <= 2 {
            let prev = all[index - 1]
            let gap = Double(obs.rect.minX - prev.rect.maxX)
            let farRight = obs.rect.minX >= row.textRight - Int((34.0 * scale).rounded())
            if farRight && gap >= max(Double(prev.rect.height) * 1.8, Double(row.textRight - row.textLeft) * 0.08) {
                let hasCJK = cleanText.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
                if !hasCJK { return true }
            }
        }
        return false
    }

    // MARK: - Pixel-Level Ellipsis & Ink Profile Analysis

    private struct StripInkProfile {
        let minX: Int
        let colPeakDiff: [Int]
        let colTop: [Int]
        let colBot: [Int]
        let inkThresh: Int
        let lastInkX: Int?
    }

    private static func scanStripInk(
        in frame: SidebarFrame,
        rect: PixelRect,
        bgRGB: RGB
    ) -> StripInkProfile {
        let w = rect.width
        var colPeak = [Int](repeating: 0, count: w)
        var maxOverall = 0

        for x in rect.minX..<rect.maxX {
            var peak = 0
            for y in rect.minY..<rect.maxY {
                let d = frame.rgb(x: x, y: y).maxDiff(bgRGB)
                if d > peak { peak = d }
            }
            colPeak[x - rect.minX] = peak
            if peak > maxOverall { maxOverall = peak }
        }

        let inkThresh = max(16, min(24, maxOverall / 5))
        var colTop = [Int](repeating: rect.maxY, count: w)
        var colBot = [Int](repeating: rect.minY, count: w)
        var lastInkX: Int?

        for x in rect.minX..<rect.maxX {
            let i = x - rect.minX
            guard colPeak[i] >= inkThresh else { continue }
            var top = rect.maxY
            var bot = rect.minY
            for y in rect.minY..<rect.maxY {
                if frame.rgb(x: x, y: y).maxDiff(bgRGB) >= inkThresh {
                    if y < top { top = y }
                    if y + 1 > bot { bot = y + 1 }
                }
            }
            if bot > top {
                colTop[i] = top
                colBot[i] = bot
                lastInkX = x
            }
        }

        return StripInkProfile(
            minX: rect.minX,
            colPeakDiff: colPeak,
            colTop: colTop,
            colBot: colBot,
            inkThresh: inkThresh,
            lastInkX: lastInkX
        )
    }

    private struct InkRun {
        let start: Int
        let end: Int
        let top: Int
        let bot: Int

        var width: Int { end - start }
        var height: Int { max(0, bot - top) }
        var midX: Double { Double(start + end) * 0.5 }
        var midY: Double { Double(top + bot) * 0.5 }
    }

    private static func hasPixelEllipsis(
        profile: StripInkProfile,
        expectedTextHeight: Double,
        trailingOnly: Bool
    ) -> Bool {
        let w = profile.colPeakDiff.count
        guard w > 4 else { return false }

        // Segment contiguous ink runs.
        var runs: [InkRun] = []
        var i = 0
        while i < w {
            guard profile.colBot[i] > profile.colTop[i] else { i += 1; continue }
            let start = i
            var top = profile.colTop[i]
            var bot = profile.colBot[i]
            i += 1
            while i < w && profile.colBot[i] > profile.colTop[i] {
                if profile.colTop[i] < top { top = profile.colTop[i] }
                if profile.colBot[i] > bot { bot = profile.colBot[i] }
                i += 1
            }
            runs.append(InkRun(start: start, end: i, top: top, bot: bot))
        }
        guard runs.count >= 2 else { return false }

        let tallHeights = runs.map(\.height).filter { Double($0) >= max(6.0, expectedTextHeight * 0.45) }.sorted()
        let glyphH = Double(tallHeights.isEmpty ? Int(expectedTextHeight.rounded()) : tallHeights[(tallHeights.count * 3) / 4])
        guard glyphH >= 6.0 else { return false }

        let tallCutoff = max(5, Int((glyphH * 0.42).rounded()))
        let maxDotSize = max(4, Int((glyphH * 0.40).rounded()))
        let maxDotGap = max(4, Int((glyphH * 0.55).rounded()))
        let maxDistFromTall = max(12, Int((glyphH * 2.5).rounded()))

        var lastTallIndex: Int?
        var dots: [(runIndex: Int, run: InkRun)] = []

        for (idx, run) in runs.enumerated() {
            if run.height > tallCutoff {
                lastTallIndex = idx
                dots.removeAll(keepingCapacity: true)
                continue
            }

            guard let tallIdx = lastTallIndex else { continue }
            let tallEnd = runs[tallIdx].end
            let isAtTrailingEnd = idx == runs.count - 1

            // Case A: 3 discrete aligned dots (2x and crisp 1x "..." or "…").
            let isDot = run.width >= 1 && run.width <= maxDotSize
                && run.height >= 1 && run.height <= maxDotSize
                && abs(run.width - run.height) <= max(2, Int((glyphH * 0.22).rounded()))
                && (run.start - tallEnd) <= maxDistFromTall

            if isDot {
                if let prev = dots.last?.run {
                    let yDiff = abs(run.midY - prev.midY)
                    let wDiff = abs(run.width - prev.width)
                    let gap = run.start - prev.end
                    if yDiff > max(2.0, glyphH * 0.16)
                        || wDiff > max(2, Int((glyphH * 0.20).rounded()))
                        || gap > maxDotGap
                    {
                        dots.removeAll(keepingCapacity: true)
                    }
                }
                dots.append((idx, run))
                if dots.count == 3 {
                    let d0 = dots[0].run
                    let d1 = dots[1].run
                    let d2 = dots[2].run
                    let spacingDiff = abs((d2.midX - d1.midX) - (d1.midX - d0.midX))
                    let noTallAfter = !runs[(idx + 1)...].contains { $0.height > tallCutoff }
                    if spacingDiff <= max(2.2, glyphH * 0.20) && (!trailingOnly || noTallAfter) {
                        return true
                    }
                    dots.removeFirst()
                }
                continue
            }

            dots.removeAll(keepingCapacity: true)

            // Case B: Antialiased 1x "…" merged into a single low-height horizontal run with 3 distinct contrast peaks.
            if (!trailingOnly || isAtTrailingEnd)
                && run.height >= 1 && run.height <= max(5, Int((glyphH * 0.36).rounded()))
                && run.width >= max(5, Int((glyphH * 0.45).rounded()))
                && run.width <= max(28, Int((glyphH * 1.50).rounded()))
                && run.width >= run.height * 2
                && (run.start - tallEnd) <= max(10, Int((glyphH * 0.90).rounded()))
            {
                if hasThreeContrastPeaks(profile.colPeakDiff, start: run.start, end: run.end) {
                    return true
                }
            }
        }

        return false
    }

    /// Distinguish a merged 3-dot ellipsis ("…") from a solid flat stroke ("一", "-", "_").
    private static func hasThreeContrastPeaks(_ peaks: [Int], start: Int, end: Int) -> Bool {
        let len = end - start
        guard len >= 5 else { return false }
        let slice = Array(peaks[start..<end])
        guard let maxVal = slice.max(), maxVal >= 20 else { return false }

        let minPeak = max(16, (maxVal * 45) / 100)
        let minDip = max(6, (maxVal * 15) / 100)

        var peakPositions: [Int] = []
        var idx = 0
        while idx < len {
            let v = slice[idx]
            let leftOk = idx == 0 || v >= slice[idx - 1]
            if leftOk && v >= minPeak {
                var plateauEnd = idx
                while plateauEnd + 1 < len && slice[plateauEnd + 1] == v {
                    plateauEnd += 1
                }
                let rightOk = plateauEnd == len - 1 || v > slice[plateauEnd + 1]
                let strictLeft = idx == 0 || v > slice[idx - 1]
                if rightOk && (strictLeft || idx == 0) {
                    let center = (idx + plateauEnd) / 2
                    if let prevCenter = peakPositions.last {
                        let valley = slice[prevCenter...center].min() ?? v
                        if min(slice[prevCenter], v) - valley >= minDip {
                            peakPositions.append(center)
                        } else if v > slice[prevCenter] {
                            peakPositions[peakPositions.count - 1] = center
                        }
                    } else {
                        peakPositions.append(center)
                    }
                }
                idx = plateauEnd + 1
            } else {
                idx += 1
            }
        }

        guard peakPositions.count == 3 else { return false }
        let d01 = peakPositions[1] - peakPositions[0]
        let d12 = peakPositions[2] - peakPositions[1]
        return d01 >= 2 && d12 >= 2 && abs(d01 - d12) <= max(2, len / 4)
    }

    // MARK: - Text Helpers (Timestamps, Titles, Summaries, Truncation)

    private static let sidebarChromeTitles: Set<String> = [
        "搜索", "search", "折叠置顶聊天", "以下为新消息", "查看更多消息",
    ]
    private static let singleBoxGlyphs: Set<Character> = ["回", "口", "囗", "十", "一", "二", "三", "丨", "日", "目", "田"]

    private static let timestampRegexes: [NSRegularExpression] = [
        // Time of day: 14:32, 上午 10:20, 10:20 AM
        #"^(?:(?:上午|下午|晚上|凌晨|中午|早上)\s*)?(?:[01]?\d|2[0-3])[:：][0-5]\d(?:\s*(?:AM|PM|am|pm))?$"#,
        // Relative day: 刚刚, 今天, 昨天, 前天, Yesterday, Today (optional time)
        #"^(?:刚刚|今天|昨天|前天|(?i:just\s+now|today|yesterday))(?:\s+(?:[01]?\d|2[0-3])[:：][0-5]\d(?:\s*(?:AM|PM|am|pm))?)?$"#,
        // Day of week: 星期二, 周三, Mon, Tuesday
        #"^(?:(?:星期|周)[一二三四五六日天]|(?i:mon(?:day)?|tue(?:sday)?|wed(?:nesday)?|thu(?:rsday)?|fri(?:day)?|sat(?:urday)?|sun(?:day)?))$"#,
        // Numeric dates: 2026/12/28, 26/12/28, 12/28, 2026-12-28
        #"^(?:(?:\d{2}|\d{4})[/\-.])?(?:0?[1-9]|1[0-2])[/\-.](?:0?[1-9]|[12]\d|3[01])$"#,
        // CJK dates: 2026年12月28日, 12月28日
        #"^(?:\d{4}年)?(?:0?[1-9]|1[0-2])月(?:0?[1-9]|[12]\d|3[01])[日号]$"#,
        // English month date: Dec 28, Jan 2, 2026
        #"^(?i:(?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*\.?\s+(?:0?[1-9]|[12]\d|3[01])(?:,?\s*\d{2,4})?)$"#,
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    private static func isSidebarTimestamp(_ raw: String) -> Bool {
        let s = WeChatText.singleLine(WeChatText.sanitize(raw, as: .ocr))
        guard !s.isEmpty, s.count <= 24 else { return false }
        let range = NSRange(s.startIndex..<s.endIndex, in: s)
        return timestampRegexes.contains { $0.firstMatch(in: s, range: range) != nil }
    }

    private static func cleanTimeLabel(_ raw: String) -> String {
        WeChatText.singleLine(WeChatText.sanitize(raw, as: .ocr))
            .replacingOccurrences(of: "：", with: ":")
    }

    private static let attachedTimestampSuffixRegex = try? NSRegularExpression(
        pattern: #"((?:上午|下午|晚上|凌晨|中午|早上)?(?:[01]?\d|2[0-3])[:：][0-5]\d(?:\s*(?:AM|PM|am|pm))?|昨天|前天|今天|刚刚|星期[一二三四五六日天]|周[一二三四五六日天]|(?:\d{2}|\d{4})[/\-](?:0?[1-9]|1[0-2])[/\-](?:0?[1-9]|[12]\d|3[01])|(?:0?[1-9]|1[0-2])/(?:0?[1-9]|[12]\d|3[01])|(?:\d{4}年)?(?:0?[1-9]|1[0-2])月(?:0?[1-9]|[12]\d|3[01])[日号])$"#
    )

    private static func splitMergedTitleAndTimestamp(_ raw: String) -> (title: String, time: String, adjacentWithoutSpace: Bool)? {
        let s = WeChatText.singleLine(WeChatText.sanitize(raw, as: .ocrTitle))
        let tokens = s.split(separator: " ").map(String.init)
        if tokens.count >= 2 {
            for take in [2, 1] where tokens.count > take {
                let suffix = tokens.suffix(take).joined(separator: " ")
                if isSidebarTimestamp(suffix) {
                    let head = tokens.dropLast(take).joined(separator: " ")
                    if !head.isEmpty { return (head, suffix, false) }
                }
            }
        }
        // Also detect a title that collided directly into a timestamp with zero space (e.g. "长标题14:50").
        if let re = attachedTimestampSuffixRegex {
            let nsRange = NSRange(s.startIndex..<s.endIndex, in: s)
            if let match = re.firstMatch(in: s, range: nsRange),
               let r = Range(match.range(at: 1), in: s),
               r.lowerBound > s.startIndex
            {
                let head = String(s[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
                let suffix = String(s[r])
                if !head.isEmpty && isSidebarTimestamp(suffix) {
                    return (head, suffix, true)
                }
            }
        }
        return nil
    }

    private static func estimatedTimestampWidth(_ timePart: String, obsHeight: Double, scale: Double) -> Double {
        let em = max(9.0 * scale, min(obsHeight * 0.78, 12.6 * scale))
        var units = 0.0
        for scalar in timePart.unicodeScalars {
            if scalar.properties.isWhitespace {
                units += 0.28
            } else if (0x4E00...0x9FFF).contains(scalar.value) || (0x3000...0x303F).contains(scalar.value)
                        || (0xFF00...0xFFEF).contains(scalar.value)
            {
                units += 1.00
            } else if scalar.value < 128 && (scalar == ":" || scalar == "/" || scalar == "-" || scalar == "." || scalar == ",") {
                units += 0.32
            } else if scalar.value >= 0x61 && scalar.value <= 0x7A {
                units += 0.52
            } else {
                units += 0.60
            }
        }
        return max(em * 1.4, units * em)
    }

    private static func estimateMergedTimestampMinX(
        obs: SidebarObservation,
        titlePart: String,
        timePart: String,
        row: SidebarRowSlot,
        frame: SidebarFrame
    ) -> (minX: Int?, foundCleanGap: Bool) {
        // Precompute per-column peak contrast across the merged observation so we can both locate
        // the true rightmost ink and verify that the slice to the right of a candidate gap contains
        // only timestamp-contrast ink (never higher-contrast title characters clipped near wide dates).
        let obsW = obs.rect.width
        guard obsW >= 8 else { return (nil, false) }
        var colPeak = [Int](repeating: 0, count: obsW)
        var obsInkMaxX = obs.rect.minX
        for dx in 0..<obsW {
            let x = obs.rect.minX + dx
            var peak = 0
            for y in obs.rect.minY..<obs.rect.maxY {
                let d = frame.rgb(x: x, y: y).maxDiff(row.bgRGB)
                if d > peak { peak = d }
            }
            colPeak[dx] = peak
            if peak >= 18 { obsInkMaxX = x + 1 }
        }
        guard obsInkMaxX > obs.rect.minX + 8 else { return (nil, false) }

        let estTimeW = estimatedTimestampWidth(timePart, obsHeight: Double(obs.rect.height), scale: frame.scale)
        let minTimeW = max(8.0 * frame.scale, estTimeW * 0.70 - 3.0 * frame.scale)
        let maxTimeW = estTimeW * 1.24 + 4.0 * frame.scale
        let minGapLen = max(5, Int((5.0 * frame.scale).rounded()))

        let winStart = max(obs.rect.minX + (obsW * 30) / 100, obsInkMaxX - Int(maxTimeW.rounded()))
        let winEnd = min(
            obs.rect.maxX - max(6, Int((Double(obs.rect.height) * 0.5).rounded())),
            obsInkMaxX - Int(minTimeW.rounded())
        )
        guard winEnd > winStart else { return (nil, false) }

        // Compare title contrast (left 40% of merged box) against timestamp contrast (rightmost minTimeW).
        // When title ink is clearly stronger than muted timestamp ink (standard WeChat light & dark themes),
        // reject any candidate gap whose right side still contains title-strength ink.
        let inkRelEnd = obsInkMaxX - obs.rect.minX
        let leftSampleEnd = max(1, (inkRelEnd * 40) / 100)
        let rightSampleStart = max(0, inkRelEnd - max(4, Int(minTimeW.rounded())))
        let leftPeaks = colPeak[0..<leftSampleEnd].filter { $0 >= 18 }.sorted()
        let titlePeak = leftPeaks.isEmpty ? 0 : leftPeaks[(leftPeaks.count * 9) / 10]
        let timePeak = colPeak[rightSampleStart..<inkRelEnd].max() ?? 0
        let titleContrastCutoff: Int? = (titlePeak - timePeak >= 30)
            ? (timePeak + ((titlePeak - timePeak) * 55) / 100)
            : nil

        // Begin scanning slightly left of winStart so a wide gap ending inside [winStart...winEnd] is measured cleanly.
        let scanStart = max(obs.rect.minX + 1, winStart - max(minGapLen * 2, Int((16.0 * frame.scale).rounded())))
        let scanEnd = min(obs.rect.maxX - 1, winEnd)
        var bestGapStart = -1
        var bestGapEnd = -1
        var bestGapLen = 0
        var curStart = -1

        for x in scanStart...scanEnd {
            let hasInk = colPeak[x - obs.rect.minX] >= 18
            if !hasInk {
                if curStart < 0 { curStart = x }
            } else if curStart >= 0 {
                let gapEnd = x
                let len = gapEnd - curStart
                if gapEnd >= winStart && gapEnd <= winEnd && len >= minGapLen && len >= bestGapLen {
                    var rightPureTimestamp = true
                    if let cutoff = titleContrastCutoff {
                        let relStart = max(0, gapEnd - obs.rect.minX)
                        for rdx in relStart..<inkRelEnd where colPeak[rdx] >= cutoff {
                            rightPureTimestamp = false
                            break
                        }
                    }
                    if rightPureTimestamp {
                        bestGapLen = len
                        bestGapStart = curStart
                        bestGapEnd = gapEnd
                    }
                }
                curStart = -1
            }
        }
        if bestGapStart >= 0 && bestGapEnd > bestGapStart {
            return (bestGapEnd, true)
        }

        // No clean gap at the true timestamp boundary -> merged title and timestamp are crowded/clipped.
        let ratio = Double(titlePart.count) / Double(max(1, titlePart.count + timePart.count + 1))
        return (obs.rect.minX + Int((Double(obs.rect.width) * ratio).rounded()), false)
    }

    private static func joinPieces(_ pieces: [String]) -> String {
        var result = ""
        for piece in pieces {
            let trimmed = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if result.isEmpty {
                result = trimmed
            } else if let last = result.unicodeScalars.last,
                      let first = trimmed.unicodeScalars.first,
                      NativeWeChatOCRSensor.isCJKOrCJKPunctuation(last)
                        && NativeWeChatOCRSensor.isCJKOrCJKPunctuation(first)
            {
                result += trimmed
            } else {
                result += " " + trimmed
            }
        }
        return result
    }

    private static func isValidSidebarTitle(_ title: String) -> Bool {
        guard !title.isEmpty, title.count <= 80 else { return false }
        guard OCRQuality.accepts(title, title: true) else { return false }
        let lower = title.lowercased()
        guard !sidebarChromeTitles.contains(lower),
              !lower.hasPrefix("http://"), !lower.hasPrefix("https://"),
              !isSidebarTimestamp(title) else { return false }
        let alphaNumOrCJK = title.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || (0x4E00...0x9FFF).contains($0.value)
        }
        guard !alphaNumOrCJK.isEmpty else { return false }
        if title.count == 1, let ch = title.first {
            let isCJK = ch.unicodeScalars.allSatisfy { (0x4E00...0x9FFF).contains($0.value) }
            guard isCJK && !singleBoxGlyphs.contains(ch) else { return false }
        }
        return true
    }

    private static func hasTitleTruncationText(_ title: String) -> Bool {
        var stem = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if stem.contains("...") || stem.contains("..") || stem.contains("…")
            || stem.contains("⋯") || stem.contains("···") || stem.contains("•••")
        {
            return true
        }
        if let countRange = stem.range(of: #"\s*[（(]\s*\d{1,5}\s*[）)]$"#, options: .regularExpression) {
            stem.removeSubrange(countRange)
            stem = stem.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let last = stem.last else { return true }
        return last == "." || last == "…" || last == "⋯" || last == "。" || last == "·" || last == "•"
    }

    private static func hasSummaryTruncationText(_ summary: String) -> Bool {
        let s = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.hasSuffix("...") || s.hasSuffix("..") || s.hasSuffix("…")
            || s.hasSuffix("⋯") || s.hasSuffix("···") || s.hasSuffix("•••")
            || s.hasSuffix(". . .")
    }

    private static func isValidSidebarSummary(_ summary: String) -> Bool {
        guard !summary.isEmpty, summary.count <= 240 else { return false }
        if OCRQuality.accepts(summary, title: false) { return true }

        // Allow ordinary bracketed WeChat placeholders (e.g. "[图片]", "[语音]") and short truncated summaries ("收到...").
        var core = summary
        while core.hasSuffix(".") || core.hasSuffix("…") || core.hasSuffix("⋯")
                || core.hasSuffix("·") || core.hasSuffix("•") || core.hasSuffix(" ")
        {
            core.removeLast()
        }
        let openBrackets: Set<Character> = ["[", "［", "【"]
        let closeBrackets: Set<Character> = ["]", "］", "】"]
        if let first = core.first, openBrackets.contains(first),
           let closeIdx = core.firstIndex(where: { closeBrackets.contains($0) })
        {
            let inside = String(core[core.index(after: core.startIndex)..<closeIdx])
            let after = String(core[core.index(after: closeIdx)...]).trimmingCharacters(in: .whitespaces)
            if !inside.isEmpty && OCRQuality.accepts(inside, title: false) {
                return after.isEmpty || OCRQuality.accepts(after, title: false)
            }
        }
        return !core.isEmpty && OCRQuality.accepts(core, title: false)
    }
}
