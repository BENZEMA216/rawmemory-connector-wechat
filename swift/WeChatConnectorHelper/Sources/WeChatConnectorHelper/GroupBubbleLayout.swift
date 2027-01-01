import CoreGraphics
import Foundation

extension NativeWeChatOCRSensor {
    enum LineSurface: Equatable {
        case greenSelf
        case peerBubble(fillLuma: Int)
        case quotePill(fillLuma: Int)
        case canvas
        case unknown

        var isPeerBubble: Bool {
            if case .peerBubble = self { return true }
            return false
        }
    }

    private static func localPixelBounds(for fullBox: CGRect, in rgba: RGBABuffer) -> (left: Int, right: Int, top: Int, bottom: Int)? {
        guard rgba.area.width > 0, rgba.area.height > 0, rgba.width > 0, rgba.height > 0 else { return nil }
        let localX = (fullBox.minX - rgba.area.minX) / rgba.area.width
        let localMaxX = (fullBox.maxX - rgba.area.minX) / rgba.area.width
        let localY = (fullBox.minY - rgba.area.minY) / rgba.area.height
        let localMaxY = (fullBox.maxY - rgba.area.minY) / rgba.area.height
        let left = max(0, min(rgba.width - 1, Int(localX * Double(rgba.width))))
        let right = max(left, min(rgba.width - 1, Int(localMaxX * Double(rgba.width))))
        let top = max(0, min(rgba.height - 1, Int((1.0 - localMaxY) * Double(rgba.height))))
        let bottom = max(top, min(rgba.height - 1, Int((1.0 - localY) * Double(rgba.height))))
        return (left, right, top, bottom)
    }

    private static func fallbackSurface(for box: CGRect, isGreen: Bool, rgba: RGBABuffer) -> LineSurface {
        let isLight = (rgba.canvasLuma ?? 243) >= 128
        let canvas = rgba.canvasLuma ?? (isLight ? 243 : 25)
        switch rgba.backdropKind(fullBox: box, isGreen: isGreen) {
        case .green: return .greenSelf
        case .peerBubble: return .peerBubble(fillLuma: isLight ? max(canvas + 4, 250) : canvas + 15)
        case .canvas: return .canvas
        case .unknown: return .unknown
        }
    }

    static func classifyLineSurface(box: CGRect, isGreen: Bool, rgba: RGBABuffer) -> LineSurface {
        if isGreen { return .greenSelf }
        guard let canvas = rgba.canvasLuma, let px = localPixelBounds(for: box, in: rgba) else {
            return fallbackSurface(for: box, isGreen: isGreen, rgba: rgba)
        }
        let boxH = max(1, px.bottom - px.top)
        let off = max(1, min(3, boxH / 8))
        let isLight = canvas >= 128
        let canvasTol = isLight ? 2 : 3
        let bubbleMinDelta = isLight ? 4 : 6

        struct EdgeStats {
            var neutral = 0, colored = 0, canvas = 0
            var bubbleLumas: [Int] = [], darkerLumas: [Int] = []
            var isBubble: Bool { neutral >= 1 && bubbleLumas.count * 100 >= neutral * 65 }
            var isDarker: Bool { neutral >= 1 && darkerLumas.count * 100 >= neutral * 65 }
            var isCanvas: Bool { neutral >= 1 && canvas * 100 >= neutral * 50 }
        }

        func probeEdge(_ points: [(Int, Int)]) -> EdgeStats {
            var s = EdgeStats()
            for (x, y) in points where x >= 0 && x < rgba.width && y >= 0 && y < rgba.height {
                let idx = (y * rgba.width + x) * 4
                let r = Int(rgba.bytes[idx]), g = Int(rgba.bytes[idx + 1]), b = Int(rgba.bytes[idx + 2])
                guard max(r, max(g, b)) - min(r, min(g, b)) <= 14 else { s.colored += 1; continue }
                let luma = (r + g + b) / 3
                s.neutral += 1
                if abs(luma - canvas) <= canvasTol {
                    s.canvas += 1
                } else if luma - canvas >= bubbleMinDelta && (isLight || luma <= 115) {
                    s.bubbleLumas.append(luma)
                } else if isLight && canvas - luma >= 4 && luma >= 165 {
                    s.darkerLumas.append(luma)
                }
            }
            return s
        }

        let sideYs = [px.top + boxH / 4, (px.top + px.bottom) / 2, px.bottom - boxH / 4]
        let top = probeEdge((0..<7).map { (px.left + (px.right - px.left) * $0 / 6, px.top - off) })
        let bot = probeEdge((0..<7).map { (px.left + (px.right - px.left) * $0 / 6, px.bottom + off) })
        let left = probeEdge(sideYs.map { (px.left - off, $0) })
        let right = probeEdge(sideYs.map { (px.right + off, $0) })

        // Text bounded on both left and right by saturated pixels sits inside a colored avatar/badge tile, not on canvas.
        if left.colored >= 2 && right.colored >= 2 { return .unknown }

        // Peer bubbles surround text on left + right plus at least one of top/bottom (tolerates Vision top overshoot).
        if left.isBubble && right.isBubble && (top.isBubble || bot.isBubble) {
            let all = (left.bubbleLumas + right.bubbleLumas + (top.isBubble ? top.bubbleLumas : []) + (bot.isBubble ? bot.bubbleLumas : [])).sorted()
            return .peerBubble(fillLuma: all[all.count / 2])
        }
        // Light-mode muted quote pill sits darker than canvas on left + right plus top/bottom.
        if isLight && left.isDarker && right.isDarker && (top.isDarker || bot.isDarker) {
            let all = (left.darkerLumas + right.darkerLumas + (top.isDarker ? top.darkerLumas : []) + (bot.isDarker ? bot.darkerLumas : [])).sorted()
            return .quotePill(fillLuma: all[all.count / 2])
        }
        // Plain canvas labels and badge+name labels sit on canvas across at least one side plus top/left/right.
        let tlrNeutral = top.neutral + left.neutral + right.neutral
        let tlrCanvas = top.canvas + left.canvas + right.canvas
        if tlrNeutral >= 3 && (left.isCanvas || right.isCanvas) && tlrCanvas * 100 >= tlrNeutral * 35 {
            return .canvas
        }
        return fallbackSurface(for: box, isGreen: isGreen, rgba: rgba)
    }

    static func hasVerticalCanvasSeparator(
        prevBox: CGRect,
        nextBox: CGRect,
        isGreen: Bool,
        prevSurface: LineSurface,
        rgba: RGBABuffer
    ) -> Bool {
        if rgba.hasBubbleGap(prevBox: prevBox, nextBox: nextBox, isGreen: isGreen) {
            return true
        }
        guard !isGreen, case .peerBubble(let fillLuma) = prevSurface,
              let canvas = rgba.canvasLuma,
              abs(fillLuma - canvas) >= (canvas >= 128 ? 4 : 6),
              let prevPx = localPixelBounds(for: prevBox, in: rgba),
              let nextPx = localPixelBounds(for: nextBox, in: rgba)
        else { return false }

        let pyStart = min(rgba.height - 1, prevPx.bottom + 1)
        let pyEnd = max(0, nextPx.top - 1)
        let minBgRows = max(3, rgba.height / 250)
        guard pyEnd - pyStart + 1 >= minBgRows else { return false }

        let overlapLo = max(prevPx.left, nextPx.left)
        let overlapHi = min(prevPx.right, nextPx.right)
        let pxLo = overlapHi > overlapLo ? overlapLo : nextPx.left
        let pxHi = overlapHi > overlapLo ? overlapHi : nextPx.right
        guard pxHi > pxLo else { return false }

        let sampleCount = 7
        let inset = min(4, (pxHi - pxLo) / 8)
        let colStart = pxLo + inset
        let colEnd = max(colStart, pxHi - inset)
        let cols = (0..<sampleCount).map { i in colStart + (colEnd - colStart) * i / max(1, sampleCount - 1) }
        let tol = canvas >= 128 ? 3 : 4

        var consecutive = 0
        for py in pyStart...pyEnd {
            var hits = 0
            for px in cols {
                let idx = (py * rgba.width + px) * 4
                let r = Int(rgba.bytes[idx]), g = Int(rgba.bytes[idx + 1]), b = Int(rgba.bytes[idx + 2])
                if max(r, max(g, b)) - min(r, min(g, b)) <= 14 && abs((r + g + b) / 3 - canvas) <= tol {
                    hits += 1
                }
            }
            if hits >= sampleCount - 1 {
                consecutive += 1
                if consecutive >= minBgRows { return true }
            } else {
                consecutive = 0
            }
        }
        return false
    }

    static func hasInterveningNonCanvasObject(
        labelBox: CGRect,
        bubbleBox: CGRect,
        bubbleFillLuma: Int,
        rgba: RGBABuffer
    ) -> Bool {
        guard let canvas = rgba.canvasLuma,
              let lPx = localPixelBounds(for: labelBox, in: rgba),
              let bPx = localPixelBounds(for: bubbleBox, in: rgba)
        else { return false }

        let labelH = max(1, lPx.bottom - lPx.top)
        let pyStart = min(rgba.height - 1, lPx.bottom + max(4, min(8, labelH / 3)))
        let pyEnd = max(0, bPx.top - 2)
        guard pyEnd - pyStart + 1 >= 4 else { return false }

        let xLo = max(0, min(lPx.left, bPx.left))
        // Peer media and the next bubble start in the same left column. Keep
        // samples in that column even for a long nickname or a full-width reply.
        let probeSpan = max(lPx.right, min(bPx.right, xLo + max(48, (bPx.right - bPx.left) / 2)))
        let xHi = min(rgba.width - 1, xLo + 96, probeSpan)
        guard xHi > xLo else { return false }

        let sampleCount = 7
        let cols = (0..<sampleCount).map { i in xLo + (xHi - xLo) * i / max(1, sampleCount - 1) }
        let canvasTol = canvas >= 128 ? 3 : 4

        var foreignStreak = 0
        var bubbleStreak = 0
        var enteredBubble = false
        var canvasAfterBubbleStreak = 0

        for py in pyStart...pyEnd {
            var canvasHits = 0
            var bubbleHits = 0
            var foreignHits = 0
            for px in cols {
                let idx = (py * rgba.width + px) * 4
                let r = Int(rgba.bytes[idx]), g = Int(rgba.bytes[idx + 1]), b = Int(rgba.bytes[idx + 2])
                let chroma = max(r, max(g, b)) - min(r, min(g, b))
                let luma = (r + g + b) / 3
                if chroma <= 14 && abs(luma - canvas) <= canvasTol {
                    canvasHits += 1
                } else if chroma <= 14 && abs(luma - bubbleFillLuma) <= 5 {
                    bubbleHits += 1
                } else {
                    foreignHits += 1
                }
            }
            if foreignHits >= 5 {
                foreignStreak += 1
                if foreignStreak >= 4 { return true }
            } else {
                foreignStreak = 0
            }
            // A short voice bubble may span only four of seven samples above
            // a wide text bubble. Still require a run of fill and a distinct gap.
            if bubbleHits >= 4 {
                bubbleStreak += 1
                if bubbleStreak >= 3 { enteredBubble = true }
                canvasAfterBubbleStreak = 0
            } else if enteredBubble && canvasHits >= 5 {
                canvasAfterBubbleStreak += 1
                if canvasAfterBubbleStreak >= 3 { return true }
            } else {
                bubbleStreak = 0
            }
        }
        return false
    }
}
