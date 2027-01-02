import CoreGraphics
import CryptoKit
import Foundation

extension NativeWeChatOCRSensor {
    /// Compact in-memory equivalence signature of a bounded, distinctive peer avatar tile.
    /// Stores only a SHA-256 digest of the canonicalized 16x16 interior RGB core (no raw pixels,
    /// no persistence conformance, no printable fingerprint, no face recognition).
    ///
    /// Limits:
    /// - Exact equality holds across integer-pixel scroll, body cropping, horizontal pane shifts,
    ///   modest Vision text-box jitter, and rounded-corner light/dark canvas changes.
    /// - Subpixel resampling, cross-scale rasterization differences, or color-profile shifts fail
    ///   closed (non-equal).
    /// - Generic solid/near-flat tiles, partial/clipped tiles, tiles whose entire perimeter blends
    ///   into the chat canvas (within +/-7 RGB), and ambiguous gutter layouts return `nil`.
    struct PeerAvatar: Equatable, Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        private let digest: [UInt8]
        fileprivate init(digest: [UInt8]) { self.digest = digest }
        var description: String { "PeerAvatar" }
        var debugDescription: String { "PeerAvatar" }
    }

    private struct PeerAvatarLayout {
        struct Bubble { let topY, leftX, fillLuma: Int }

        let paneLeftX, textLeftX, textRightX, textTopY, textBottomY, textHeight, gutterWidth: Double
        let canvas: Int
        let bubble: Bubble?

        var bubbleGuardX: Int {
            let textLimit = Int(floor(textLeftX)) - 2
            return bubble.map { min(textLimit, $0.leftX - 2) } ?? textLimit
        }
    }

    private struct AvatarTileBox {
        let minX, maxX, minY, maxY, pixelCount: Int
        var width: Int { maxX - minX + 1 }
        var height: Int { maxY - minY + 1 }
        var side: Double { Double(width + height) * 0.5 }
        var fillRatio: Double { Double(pixelCount) / Double(max(1, width * height)) }
    }

    /// Extract a distinctive avatar tile equivalence signature for the peer message bubble whose
    /// first body text line is `firstLine` (normalized bottom-left Vision coordinates of the full
    /// window). `paneLeft` is the normalized chat pane left edge; `rgba.area` may be cropped.
    static func peerAvatar(in rgba: RGBABuffer, paneLeft: Double, firstLine: CGRect) -> PeerAvatar? {
        peerAvatarSample(in: rgba, paneLeft: paneLeft, firstLine: firstLine)?.value
    }

    struct AvatarSample {
        let line: CGRect
        let bounds: CGRect
        let value: PeerAvatar
    }

    static func peerAvatarSample(in rgba: RGBABuffer, paneLeft: Double, firstLine: CGRect) -> AvatarSample? {
        guard let layout = parsePeerAvatarLayout(in: rgba, paneLeft: paneLeft, firstLine: firstLine),
              let tile = locatePeerAvatarTile(in: rgba, layout: layout)
        else { return nil }
        guard let value = makePeerAvatarSignature(in: rgba, tile: tile) else { return nil }
        let dx = rgba.area.width / Double(rgba.width)
        let dy = rgba.area.height / Double(rgba.height)
        let bounds = CGRect(x: rgba.area.minX + Double(tile.minX) * dx,
                            y: rgba.area.maxY - Double(tile.maxY + 1) * dy,
                            width: Double(tile.width) * dx, height: Double(tile.height) * dy)
        return AvatarSample(line: firstLine, bounds: bounds, value: value)
    }

    @inline(__always)
    private static func isValidNormalizedRect(_ r: CGRect) -> Bool {
        guard !r.isNull, !r.isEmpty, !r.isInfinite else { return false }
        let x = Double(r.origin.x), y = Double(r.origin.y), w = Double(r.size.width), h = Double(r.size.height)
        return x.isFinite && y.isFinite && w.isFinite && h.isFinite && w > 0 && h > 0
            && x >= -1e-6 && y >= -1e-6 && (x + w) <= 1.0 + 1e-6 && (y + h) <= 1.0 + 1e-6
    }

    @inline(__always)
    private static func isCanvasPixel(in rgba: RGBABuffer, x: Int, y: Int, canvas: Int) -> Bool {
        let i = (y * rgba.width + x) * 4
        return max(abs(Int(rgba.bytes[i]) - canvas),
                   max(abs(Int(rgba.bytes[i + 1]) - canvas), abs(Int(rgba.bytes[i + 2]) - canvas))) <= 7
    }

    @inline(__always)
    private static func isNeutralFill(in rgba: RGBABuffer, x: Int, y: Int, target: Int, tol: Int) -> Bool {
        let i = (y * rgba.width + x) * 4
        let r = Int(rgba.bytes[i]), g = Int(rgba.bytes[i + 1]), b = Int(rgba.bytes[i + 2])
        return max(r, max(g, b)) - min(r, min(g, b)) <= 14 && abs((r + g + b) / 3 - target) <= tol
    }

    private static func parsePeerAvatarLayout(in rgba: RGBABuffer, paneLeft: Double, firstLine: CGRect) -> PeerAvatarLayout? {
        guard rgba.width > 0, rgba.height > 0, rgba.width <= 16_384, rgba.height <= 16_384,
              rgba.bytes.count >= rgba.width * rgba.height * 4,
              let canvas = rgba.canvasLuma,
              paneLeft.isFinite, paneLeft >= 0, paneLeft < 1.0,
              isValidNormalizedRect(rgba.area), isValidNormalizedRect(firstLine),
              Double(firstLine.minX) > paneLeft
        else { return nil }

        let areaMinX = Double(rgba.area.minX), areaMinY = Double(rgba.area.minY), areaMaxY = Double(rgba.area.maxY)
        let areaW = Double(rgba.area.width), areaH = Double(rgba.area.height)
        let scaleX = Double(rgba.width) / areaW, scaleY = Double(rgba.height) / areaH
        guard scaleX.isFinite, scaleY.isFinite, scaleX > 0, scaleY > 0 else { return nil }

        let paneLeftX = (paneLeft - areaMinX) * scaleX
        let textLeftX = (Double(firstLine.minX) - areaMinX) * scaleX
        let textRightX = (Double(firstLine.maxX) - areaMinX) * scaleX
        let textTopY = (areaMaxY - Double(firstLine.maxY)) * scaleY
        let textBottomY = (areaMaxY - Double(firstLine.minY)) * scaleY
        let textWidth = textRightX - textLeftX, textHeight = textBottomY - textTopY
        let gutterWidth = textLeftX - paneLeftX

        guard textWidth >= 4, textHeight >= 6, textHeight <= Double(rgba.height) * 0.45,
              textLeftX >= 0, textLeftX < Double(rgba.width), textRightX <= Double(rgba.width) + 2,
              textTopY >= -2, textBottomY <= Double(rgba.height) + 2,
              gutterWidth >= 32, gutterWidth <= max(480.0, textHeight * 9.5)
        else { return nil }

        let localLine = CGRect(x: (Double(firstLine.minX) - areaMinX) / areaW,
                               y: (Double(firstLine.minY) - areaMinY) / areaH,
                               width: Double(firstLine.width) / areaW,
                               height: Double(firstLine.height) / areaH)
        guard !rgba.isGreenBubble(bbox: localLine) else { return nil }

        let bubble: PeerAvatarLayout.Bubble?
        switch classifyLineSurface(box: firstLine, isGreen: false, rgba: rgba) {
        case .greenSelf, .quotePill:
            return nil
        case .peerBubble(let fillLuma):
            bubble = tracePeerBubble(in: rgba, paneLeftX: paneLeftX, textLeftX: textLeftX, textRightX: textRightX,
                                     textTopY: textTopY, textBottomY: textBottomY, fillLuma: fillLuma, canvas: canvas)
        case .canvas, .unknown:
            bubble = nil
        }

        return PeerAvatarLayout(paneLeftX: paneLeftX, textLeftX: textLeftX, textRightX: textRightX,
                                textTopY: textTopY, textBottomY: textBottomY, textHeight: textHeight,
                                gutterWidth: gutterWidth, canvas: canvas, bubble: bubble)
    }

    private static func tracePeerBubble(
        in rgba: RGBABuffer, paneLeftX: Double, textLeftX: Double, textRightX: Double,
        textTopY: Double, textBottomY: Double, fillLuma: Int, canvas: Int
    ) -> PeerAvatarLayout.Bubble? {
        let y0 = max(0, min(rgba.height - 1, Int(floor(textTopY))))
        let y1 = max(y0, min(rgba.height - 1, Int(ceil(textBottomY))))
        let sampleYs = (0..<5).map { y0 + (y1 - y0) * $0 / 4 }
        let walkStartX = max(0, min(rgba.width - 1, Int(floor(textLeftX + min((textRightX - textLeftX) * 0.25, 16.0)))))
        let walkLimitX = max(0, Int(floor(paneLeftX)))
        guard walkStartX >= walkLimitX else { return nil }

        var leftX: Int?
        var canvasCols = 0
        for x in stride(from: walkStartX, through: walkLimitX, by: -1) {
            if sampleYs.allSatisfy({ isCanvasPixel(in: rgba, x: x, y: $0, canvas: canvas) }) {
                canvasCols += 1
                if canvasCols >= 2 { leftX = min(rgba.width - 1, x + 2); break }
            } else {
                canvasCols = 0
            }
        }
        guard let bubbleLeftX = leftX else { return nil }

        let xLo = max(bubbleLeftX + 2, min(rgba.width - 1, Int(floor(textLeftX))))
        let xHi = min(rgba.width - 1, max(xLo, Int(floor(textRightX))))
        let sampleXs = (0..<7).map { xLo + (xHi - xLo) * $0 / 6 }
        let textH = max(1.0, textBottomY - textTopY)
        let walkStartY = max(0, min(rgba.height - 1, Int(floor(textTopY + min(textH * 0.25, 6.0)))))
        let walkLimitY = max(0, walkStartY - Int(ceil(max(textH * 2.5, 64.0))))

        var topY: Int?
        var canvasRows = 0
        for y in stride(from: walkStartY, through: walkLimitY, by: -1) {
            var canvasHits = 0, fillHits = 0
            for x in sampleXs {
                if isCanvasPixel(in: rgba, x: x, y: y, canvas: canvas) { canvasHits += 1 }
                else if isNeutralFill(in: rgba, x: x, y: y, target: fillLuma, tol: 6) { fillHits += 1 }
            }
            if canvasHits >= 6 && fillHits == 0 {
                canvasRows += 1
                if canvasRows >= 2 { topY = min(rgba.height - 1, y + 2); break }
            } else {
                canvasRows = 0
            }
        }
        return PeerAvatarLayout.Bubble(topY: topY ?? (walkLimitY == 0 ? 0 : Int(floor(textTopY))),
                                       leftX: bubbleLeftX, fillLuma: fillLuma)
    }

    private static func locatePeerAvatarTile(in rgba: RGBABuffer, layout: PeerAvatarLayout) -> AvatarTileBox? {
        let minSide = 20, maxSide = 240
        let seedMinX = max(0, Int(floor(layout.paneLeftX)))
        let guardX = layout.bubbleGuardX
        let seedMaxX = min(rgba.width - 1, guardX - 1)
        guard seedMaxX - seedMinX + 1 >= minSide else { return nil }

        let seedMinY = max(0, Int(floor(layout.textTopY - max(layout.gutterWidth * 1.35, layout.textHeight * 4.2))))
        let seedMaxY = min(rgba.height - 1, Int(ceil(layout.textBottomY + max(layout.gutterWidth * 0.95, layout.textHeight * 3.0))))
        guard seedMaxY >= seedMinY else { return nil }

        // Expand BFS past the seed window so tall/clipped objects overflow instead of slicing into false squares.
        let vPad = min(maxSide + 16, Int(ceil(layout.gutterWidth * 1.4)))
        let roiMinX = max(0, seedMinX - 4), roiMaxX = min(rgba.width - 1, guardX + 4)
        let roiMinY = max(0, seedMinY - vPad), roiMaxY = min(rgba.height - 1, seedMaxY + vPad)
        let roiW = roiMaxX - roiMinX + 1, roiH = roiMaxY - roiMinY + 1
        guard roiW > 0, roiH > 0, roiW * roiH <= 1_000_000 else { return nil }

        var visited = [UInt8](repeating: 0, count: roiW * roiH)
        var queue: [Int] = []
        queue.reserveCapacity(4096)
        var candidates: [AvatarTileBox] = []

        for y in seedMinY...seedMaxY {
            let rowOff = (y - roiMinY) * roiW
            for x in seedMinX...seedMaxX {
                let start = rowOff + (x - roiMinX)
                guard visited[start] == 0, !isCanvasPixel(in: rgba, x: x, y: y, canvas: layout.canvas) else { continue }
                visited[start] = 1
                queue.removeAll(keepingCapacity: true)
                queue.append(start)

                var head = 0, minX = x, maxX = x, minY = y, maxY = y, count = 0, overflowed = false
                while head < queue.count {
                    let cur = queue[head]; head += 1
                    let cy = cur / roiW + roiMinY, cx = cur % roiW + roiMinX
                    count += 1
                    minX = min(minX, cx); maxX = max(maxX, cx); minY = min(minY, cy); maxY = max(maxY, cy)
                    if count > 70_000 || (cx == roiMinX && roiMinX > 0) || (cx == roiMaxX && roiMaxX < rgba.width - 1)
                        || (cy == roiMinY && roiMinY > 0) || (cy == roiMaxY && roiMaxY < rgba.height - 1) {
                        overflowed = true
                    }
                    for ny in max(roiMinY, cy - 1)...min(roiMaxY, cy + 1) {
                        let nRow = (ny - roiMinY) * roiW
                        for nx in max(roiMinX, cx - 1)...min(roiMaxX, cx + 1) {
                            let nIdx = nRow + (nx - roiMinX)
                            if visited[nIdx] == 0 && !isCanvasPixel(in: rgba, x: nx, y: ny, canvas: layout.canvas) {
                                visited[nIdx] = 1
                                queue.append(nIdx)
                            }
                        }
                    }
                }
                guard !overflowed else { continue }
                let box = AvatarTileBox(minX: minX, maxX: maxX, minY: minY, maxY: maxY, pixelCount: count)
                if isPlausibleAvatar(box, in: rgba, layout: layout, minSide: minSide, maxSide: maxSide) {
                    candidates.append(box)
                }
            }
        }

        guard !candidates.isEmpty else { return nil }
        if candidates.count == 1 { return candidates[0] }
        candidates.sort { $0.maxY < $1.maxY }
        let lowest = candidates[candidates.count - 1]
        // Side-by-side or vertically overlapping tiles in the gutter are ambiguous.
        guard candidates.dropLast().allSatisfy({ $0.maxY < lowest.minY }) else { return nil }
        return lowest
    }

    private static func isPlausibleAvatar(
        _ tile: AvatarTileBox, in rgba: RGBABuffer, layout: PeerAvatarLayout, minSide: Int, maxSide: Int
    ) -> Bool {
        guard tile.minX >= 2, tile.minY >= 2, tile.maxX <= rgba.width - 3, tile.maxY <= rgba.height - 3,
              tile.maxX < layout.bubbleGuardX,
              (minSide...maxSide).contains(tile.width), (minSide...maxSide).contains(tile.height)
        else { return false }

        let maxDim = max(tile.width, tile.height)
        guard abs(tile.width - tile.height) <= max(2, Int(Double(maxDim) * 0.08)),
              tile.fillRatio >= 0.55
        else { return false }

        let side = tile.side
        let insetFromPane = Double(tile.minX) - layout.paneLeftX
        let gapToText = layout.textLeftX - Double(tile.maxX + 1)
        guard side >= layout.gutterWidth * 0.25, side <= layout.gutterWidth * 0.85,
              side >= layout.textHeight * 1.15, side <= layout.textHeight * 7.5,
              insetFromPane >= 2.0, insetFromPane <= max(side * 1.35, 24.0),
              gapToText >= max(4.0, side * 0.14), gapToText <= max(side * 1.75, 48.0),
              Double(tile.minY) <= layout.textTopY + max(4.0, layout.textHeight * 0.25),
              Double(tile.minY) < (layout.textTopY + layout.textBottomY) * 0.5,
              layout.textTopY - Double(tile.maxY + 1) <= max(12.0, side * 0.42)
        else { return false }

        if let bubble = layout.bubble {
            guard Double(bubble.topY) - Double(tile.minY) >= -max(6.0, side * 0.12),
                  Double(bubble.topY) - Double(tile.maxY + 1) <= max(8.0, side * 0.28)
            else { return false }
        }
        return !hasInterveningBubbleOrMedia(tile: tile, in: rgba, layout: layout)
    }

    private static func hasInterveningBubbleOrMedia(
        tile: AvatarTileBox, in rgba: RGBABuffer, layout: PeerAvatarLayout
    ) -> Bool {
        let targetTop = layout.bubble?.topY ?? Int(floor(layout.textTopY))
        let pyStart = max(0, tile.minY), pyEnd = min(rgba.height - 1, targetTop - 2)
        guard pyEnd - pyStart + 1 >= max(10, Int(Double(tile.height) * 0.35)) else { return false }

        let colBase = max(tile.maxX + 4, layout.bubble?.leftX ?? Int(floor(layout.textLeftX)))
        let xLo = min(rgba.width - 1, colBase + 4)
        let xHi = min(rgba.width - 1, colBase + max(24, Int(Double(tile.width) * 0.55)))
        guard xHi > xLo else { return false }
        let cols = (0..<7).map { xLo + (xHi - xLo) * $0 / 6 }

        let minBubbleRows = max(12, Int(Double(tile.height) * 0.36))
        let minTallMediaRows = max(16, Int(Double(tile.height) * 0.48))
        let minLowerMediaRows = max(12, Int(Double(tile.height) * 0.30))
        let badgeBottomLimit = tile.minY + Int(Double(tile.height) * 0.46)

        var bubbleRun = 0, sawBubble = false, gapAfterBubble = 0
        var mediaRun = 0, sawMedia = false, gapAfterMedia = 0

        for py in pyStart...pyEnd {
            var canvasHits = 0, bubbleHits = 0
            for px in cols {
                if isCanvasPixel(in: rgba, x: px, y: py, canvas: layout.canvas) { canvasHits += 1 }
                else if let fill = layout.bubble?.fillLuma,
                        isNeutralFill(in: rgba, x: px, y: py, target: fill, tol: 6) { bubbleHits += 1 }
            }
            if layout.bubble != nil && (bubbleHits >= 4 || (bubbleHits >= 2 && canvasHits <= 2)) {
                bubbleRun += 1; if bubbleRun >= minBubbleRows { sawBubble = true }; gapAfterBubble = 0
            } else if sawBubble && canvasHits >= 6 {
                gapAfterBubble += 1; if gapAfterBubble >= 3 { return true }
            } else {
                bubbleRun = 0
            }
            if 7 - canvasHits >= 5 {
                mediaRun += 1
                if mediaRun >= minTallMediaRows || (mediaRun >= minLowerMediaRows && py > badgeBottomLimit) {
                    sawMedia = true
                }
                gapAfterMedia = 0
            } else if sawMedia && canvasHits >= 6 {
                gapAfterMedia += 1; if gapAfterMedia >= 3 { return true }
            } else {
                mediaRun = 0
            }
        }
        return false
    }

    private static func makePeerAvatarSignature(in rgba: RGBABuffer, tile: AvatarTileBox) -> PeerAvatar? {
        // 15% inset stays strictly inside squares, rounded rects, and inscribed circles.
        let insetX = max(2, (tile.width * 3 + 10) / 20), insetY = max(2, (tile.height * 3 + 10) / 20)
        let cx0 = tile.minX + insetX, cy0 = tile.minY + insetY
        let cw = tile.maxX - insetX - cx0 + 1, ch = tile.maxY - insetY - cy0 + 1
        guard cw >= 8, ch >= 8 else { return nil }

        let grid = 16, cells = grid * grid, totalWeight = cw * ch
        var rgb = [UInt8](repeating: 0, count: cells * 3)
        var sumR = 0, sumG = 0, sumB = 0

        for gy in 0..<grid {
            let gyLo = gy * ch, gyHi = (gy + 1) * ch
            for gx in 0..<grid {
                let gxLo = gx * cw, gxHi = (gx + 1) * cw
                var accR = 0, accG = 0, accB = 0
                for sy in (gyLo / grid)...((gyHi - 1) / grid) {
                    let oy = min(gyHi, (sy + 1) * grid) - max(gyLo, sy * grid)
                    let rowBase = (cy0 + sy) * rgba.width
                    for sx in (gxLo / grid)...((gxHi - 1) / grid) {
                        let w = (min(gxHi, (sx + 1) * grid) - max(gxLo, sx * grid)) * oy
                        let i = (rowBase + cx0 + sx) * 4
                        accR += Int(rgba.bytes[i]) * w
                        accG += Int(rgba.bytes[i + 1]) * w
                        accB += Int(rgba.bytes[i + 2]) * w
                    }
                }
                let r = min(255, max(0, (accR * 2 + totalWeight) / (2 * totalWeight)))
                let g = min(255, max(0, (accG * 2 + totalWeight) / (2 * totalWeight)))
                let b = min(255, max(0, (accB * 2 + totalWeight) / (2 * totalWeight)))
                let out = (gy * grid + gx) * 3
                rgb[out] = UInt8(r); rgb[out + 1] = UInt8(g); rgb[out + 2] = UInt8(b)
                sumR += r; sumG += g; sumB += b
            }
        }

        let meanR = (sumR + cells / 2) / cells, meanG = (sumG + cells / 2) / cells, meanB = (sumB + cells / 2) / cells
        var deviations: [Int] = []
        deviations.reserveCapacity(cells)
        var distinct = 0
        for i in 0..<cells {
            let o = i * 3
            let d = abs(Int(rgb[o]) - meanR) + abs(Int(rgb[o + 1]) - meanG) + abs(Int(rgb[o + 2]) - meanB)
            deviations.append(d)
            if d >= 36 { distinct += 1 }
        }
        guard distinct >= 24 else { return nil }
        deviations.sort()
        guard deviations[(cells * 9) / 10] >= 48 else { return nil }

        var maxEdge = 0
        for gy in 0..<grid {
            for gx in 0..<grid {
                let o = (gy * grid + gx) * 3
                let r = Int(rgb[o]), g = Int(rgb[o + 1]), b = Int(rgb[o + 2])
                if gx + 1 < grid {
                    maxEdge = max(maxEdge, abs(r - Int(rgb[o + 3])) + abs(g - Int(rgb[o + 4])) + abs(b - Int(rgb[o + 5])))
                }
                if gy + 1 < grid {
                    let n = o + grid * 3
                    maxEdge = max(maxEdge, abs(r - Int(rgb[n])) + abs(g - Int(rgb[n + 1])) + abs(b - Int(rgb[n + 2])))
                }
            }
        }
        guard maxEdge >= 18 else { return nil }

        var hasher = SHA256()
        hasher.update(data: Data("peer-avatar:v1:".utf8))
        hasher.update(data: rgb)
        return PeerAvatar(digest: Array(hasher.finalize()))
    }
}

extension NativeWeChatOCRSensor.PeerAvatar {
    /// Derives a room-scoped, keyed opaque token (64 lowercase hex) without exposing the raw digest.
    func keyedToken(salt: Data, room: String) -> String? {
        guard salt.count == 32, !room.isEmpty, digest.count == 32 else { return nil }
        var roomScope = HMAC<SHA256>(key: SymmetricKey(data: salt))
        roomScope.update(data: Data("avatar-room\u{001F}".utf8))
        roomScope.update(data: Data(room.utf8))
        let roomKey = SymmetricKey(data: Data(roomScope.finalize()))
        var mac = HMAC<SHA256>(key: roomKey)
        mac.update(data: Data("avatar\u{001F}".utf8))
        mac.update(data: digest)
        let bytes = Array(mac.finalize())
        let hex: [UInt8] = Array("0123456789abcdef".utf8)
        var out = [UInt8](repeating: 0, count: bytes.count * 2)
        for (i, b) in bytes.enumerated() {
            out[i * 2] = hex[Int(b >> 4)]
            out[i * 2 + 1] = hex[Int(b & 0x0F)]
        }
        return String(decoding: out, as: UTF8.self)
    }
}
