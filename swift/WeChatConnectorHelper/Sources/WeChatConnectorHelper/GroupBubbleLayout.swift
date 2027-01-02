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

    static func localPixelBounds(for fullBox: CGRect, in rgba: RGBABuffer) -> (left: Int, right: Int, top: Int, bottom: Int)? {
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

    struct PeerBubbleEdges {
        let leftX: Int
        let topY: Int
        let textHeight: Int
    }

    @inline(__always)
    private static func isCanvasOrNearCanvas(in rgba: RGBABuffer, x: Int, y: Int, canvas: Int, tol: Int) -> Bool {
        let i = (y * rgba.width + x) * 4
        let r = Int(rgba.bytes[i]), g = Int(rgba.bytes[i + 1]), b = Int(rgba.bytes[i + 2])
        return max(r, max(g, b)) - min(r, min(g, b)) <= 14 && abs((r + g + b) / 3 - canvas) <= tol
    }

    @inline(__always)
    private static func isFillPixel(in rgba: RGBABuffer, x: Int, y: Int, target: Int, tol: Int) -> Bool {
        let i = (y * rgba.width + x) * 4
        let r = Int(rgba.bytes[i]), g = Int(rgba.bytes[i + 1]), b = Int(rgba.bytes[i + 2])
        return max(r, max(g, b)) - min(r, min(g, b)) <= 14 && abs((r + g + b) / 3 - target) <= tol
    }

    /// Trace exact pixel boundaries of a peer text bubble from its first text line.
    static func tracePeerBubbleEdges(
        box: CGRect,
        fillLuma: Int,
        paneLeft: Double,
        rgba: RGBABuffer
    ) -> PeerBubbleEdges? {
        guard let canvas = rgba.canvasLuma,
              let bPx = localPixelBounds(for: box, in: rgba),
              rgba.width > 0, rgba.height > 0, rgba.area.width > 0, rgba.area.height > 0
        else { return nil }
        let textH = max(1, bPx.bottom - bPx.top)
        guard textH >= 6, bPx.right - bPx.left >= 4 else { return nil }
        let paneLeftPx = max(0, Int(floor((paneLeft - Double(rgba.area.minX)) / Double(rgba.area.width) * Double(rgba.width))))
        let canvasTol = canvas >= 128 ? 4 : 5

        let sampleYs = (0..<5).map { bPx.top + (bPx.bottom - bPx.top) * $0 / 4 }
        let walkStartX = max(0, min(rgba.width - 1, bPx.left + min((bPx.right - bPx.left) / 4, 16)))
        guard walkStartX >= paneLeftPx else { return nil }
        var leftX: Int?
        var canvasCols = 0
        for x in stride(from: walkStartX, through: paneLeftPx, by: -1) {
            if sampleYs.allSatisfy({ isCanvasOrNearCanvas(in: rgba, x: x, y: $0, canvas: canvas, tol: canvasTol) }) {
                canvasCols += 1
                if canvasCols >= 2 { leftX = min(rgba.width - 1, x + 2); break }
            } else {
                canvasCols = 0
            }
        }
        guard let bubbleLeftX = leftX else { return nil }

        let xLo = max(bubbleLeftX + 2, min(rgba.width - 1, bPx.left))
        let xHi = min(rgba.width - 1, max(xLo, bPx.right))
        let sampleXs = (0..<7).map { xLo + (xHi - xLo) * $0 / 6 }

        // Walk upward out of the peer bubble fill. Even when a tight label sits 0-2px
        // above the bubble, fillHits drops to 0 immediately above the bubble's top edge.
        let topStart = max(0, min(rgba.height - 1, bPx.top + min(textH / 4, 6)))
        let topLimit = max(0, topStart - max(Int(ceil(Double(textH) * 2.5)), 64))
        var topY: Int?
        var nonFillRows = 0
        for y in stride(from: topStart, through: topLimit, by: -1) {
            var fillHits = 0
            var canvasHits = 0
            for x in sampleXs {
                if isFillPixel(in: rgba, x: x, y: y, target: fillLuma, tol: 6) {
                    fillHits += 1
                } else if isCanvasOrNearCanvas(in: rgba, x: x, y: y, canvas: canvas, tol: canvasTol) {
                    canvasHits += 1
                }
            }
            if fillHits == 0 && canvasHits >= 2 {
                nonFillRows += 1
                if nonFillRows >= 2 { topY = min(rgba.height - 1, y + 2); break }
            } else {
                nonFillRows = 0
            }
        }
        guard let bubbleTopY = topY else { return nil }

        return PeerBubbleEdges(leftX: bubbleLeftX, topY: bubbleTopY, textHeight: textH)
    }

    /// Return the pixel Y bottom of an earlier visible entry in `rgba` so a later
    /// bubble's label scan never reaches into a prior bubble, quote pill, or notice.
    static func entryBottomPixelY(box: CGRect, surface: LineSurface, rgba: RGBABuffer) -> Int? {
        guard let px = localPixelBounds(for: box, in: rgba) else { return nil }
        guard let canvas = rgba.canvasLuma else { return px.bottom }
        let fillTarget: Int?
        switch surface {
        case .peerBubble(let luma), .quotePill(let luma):
            fillTarget = luma
        case .greenSelf, .canvas, .unknown:
            fillTarget = nil
        }
        let textH = max(1, px.bottom - px.top)
        let maxPad = max(Int(ceil(Double(textH) * 1.8)), 36)
        let botLimit = min(rgba.height - 1, px.bottom + maxPad)
        let sampleXs = (0..<7).map { px.left + (px.right - px.left) * $0 / 6 }
        let canvasTol = canvas >= 128 ? 4 : 5

        if let fillTarget {
            var canvasRows = 0
            for y in px.bottom...botLimit {
                var fillHits = 0
                var canvasHits = 0
                for x in sampleXs {
                    if isFillPixel(in: rgba, x: x, y: y, target: fillTarget, tol: 6) { fillHits += 1 }
                    else if isCanvasOrNearCanvas(in: rgba, x: x, y: y, canvas: canvas, tol: canvasTol) { canvasHits += 1 }
                }
                if fillHits == 0 && canvasHits >= 5 {
                    canvasRows += 1
                    if canvasRows >= 2 { return max(px.bottom, y - 2) }
                } else {
                    canvasRows = 0
                }
            }
            return botLimit
        }
        if surface == .greenSelf {
            var nonGreenRows = 0
            for y in px.bottom...botLimit {
                var canvasHits = 0
                for x in sampleXs where isCanvasOrNearCanvas(in: rgba, x: x, y: y, canvas: canvas, tol: canvasTol) {
                    canvasHits += 1
                }
                if canvasHits >= 5 {
                    nonGreenRows += 1
                    if nonGreenRows >= 2 { return max(px.bottom, y - 2) }
                } else {
                    nonGreenRows = 0
                }
            }
            return botLimit
        }
        return px.bottom
    }

    /// Check whether a full-window observation box is clipped against the top boundary of the body crop.
    static func isLabelClippedAtBodyEdge(box: CGRect, rgba: RGBABuffer) -> Bool {
        guard let px = localPixelBounds(for: box, in: rgba) else { return false }
        return px.top <= 2 || px.left <= 2 || px.right >= rgba.width - 3
    }

    /// Geometrically locate an unclipped, single-line ink band on clean canvas directly above
    /// a visible peer text bubble. Returns `nil` immediately for blank canvas (hidden labels),
    /// intervening stickers/media/voice/quotes, clipped edges, or avatar gutter overlap.
    static func locateSenderLabelBandAbovePeerBubble(
        bubbleBox: CGRect,
        bubbleFillLuma: Int,
        paneLeft: Double,
        upperObstacleBox: CGRect?,
        upperObstacleSurface: LineSurface?,
        avatarRightPx: Int?,
        rgba: RGBABuffer
    ) -> CGRect? {
        if case .found(let rect) = probeSenderLabelBandAbovePeerBubble(
            bubbleBox: bubbleBox,
            bubbleFillLuma: bubbleFillLuma,
            paneLeft: paneLeft,
            upperObstacleBox: upperObstacleBox,
            upperObstacleSurface: upperObstacleSurface,
            avatarRightPx: avatarRightPx,
            rgba: rgba
        ) {
            return rect
        }
        return nil
    }

    /// Geometry-classified probe of the canvas band directly above a visible peer text bubble,
    /// distinguishing clean blank canvas (`.blank`), unclipped single-line ink (`.found`), and
    /// clipped/obstructed/media/ambiguous layout (`.layout`).
    static func probeSenderLabelBandAbovePeerBubble(
        bubbleBox: CGRect,
        bubbleFillLuma: Int,
        paneLeft: Double,
        upperObstacleBox: CGRect?,
        upperObstacleSurface: LineSurface?,
        avatarRightPx: Int?,
        weakBox: CGRect? = nil,
        rgba: RGBABuffer
    ) -> SenderBandProbe {
        guard let canvas = rgba.canvasLuma,
              let edges = tracePeerBubbleEdges(box: bubbleBox, fillLuma: bubbleFillLuma, paneLeft: paneLeft, rgba: rgba)
        else { return .layout }
        let paneLeftPx = max(0, Int(floor((paneLeft - Double(rgba.area.minX)) / Double(rgba.area.width) * Double(rgba.width))))
        guard edges.leftX >= max(4, paneLeftPx + 4), edges.topY >= 10 else { return .layout }

        let bandLeft: Int
        if let avatarRightPx {
            guard edges.leftX > avatarRightPx else { return .layout }
            bandLeft = max(4, max(edges.leftX - 2, avatarRightPx + 3))
        } else {
            bandLeft = max(4, edges.leftX - 2)
        }
        guard rgba.width - 1 > bandLeft + 12 else { return .layout }

        var ceilingY = 4
        var hasUpperObstacle = false
        if let upperObstacleBox, let upperObstacleSurface,
           let prevBot = entryBottomPixelY(box: upperObstacleBox, surface: upperObstacleSurface, rgba: rgba) {
            if prevBot + 2 > ceilingY {
                ceilingY = prevBot + 2
                hasUpperObstacle = true
            }
        }

        let maxSearchH = min(84, max(28, Int(ceil(Double(edges.textHeight) * 2.5))))
        // Retina labels at large text settings can exceed 46 pixels.
        // Keep the extra height tied to the observed message font size.
        let labelLimit = min(64, max(46, Int(ceil(Double(edges.textHeight) * 1.10))))
        let maxLabelH = min(labelLimit, max(20, Int(ceil(Double(edges.textHeight) * 1.35))))
        let searchTopY = max(ceilingY, edges.topY - maxSearchH)

        let inkThresh = 12
        let leftAlignLimit = min(rgba.width - 5, edges.leftX + max(28, edges.textHeight))
        // Anchor vertical row discovery in the left nickname column so a far-right scrollbar never distorts row height.
        let verticalScanRight = min(rgba.width - 5, max(leftAlignLimit + max(180, edges.textHeight * 8), bandLeft + 240))
        guard verticalScanRight > bandLeft + 12 else { return .layout }

        func pixelDelta(_ x: Int, _ y: Int) -> (delta: Int, chroma: Int, luma: Int) {
            let i = (y * rgba.width + x) * 4
            let r = Int(rgba.bytes[i]), g = Int(rgba.bytes[i + 1]), b = Int(rgba.bytes[i + 2])
            let luma = (r + g + b) / 3
            let chroma = max(r, max(g, b)) - min(r, min(g, b))
            let delta = max(abs(r - canvas), max(abs(g - canvas), abs(b - canvas)))
            return (delta, chroma, luma)
        }

        // Keep the normal 30 px cap for blank space. At Retina scale a
        // complete first-pass label can end a few pixels farther above the
        // bubble. Require an aligned observation and actual left-aligned ink inside that box.
        let normalGap = min(30, max(10, Int(ceil(Double(edges.textHeight) * 1.15))))
        let leftHintTol = max(8, edges.textHeight / 2)
        struct VerifiedHint {
            let left: Int
            let right: Int
            let top: Int
            let bottom: Int
        }
        var verifiedHint: VerifiedHint? = nil
        var maxGapAboveBubble = normalGap
        if let rawHint = weakBox.flatMap({ localPixelBounds(for: $0, in: rgba) }),
           rawHint.top >= ceilingY, rawHint.bottom < edges.topY,
           rawHint.right >= rawHint.left + 2,
           abs(rawHint.left - edges.leftX) <= leftHintTol,
           rawHint.bottom - rawHint.top >= 6, rawHint.bottom - rawHint.top <= edges.textHeight + 6 {
            let hx0 = max(bandLeft, rawHint.left)
            let hx1 = min(verticalScanRight, rawHint.right)
            let hy0 = max(searchTopY, rawHint.top)
            let hy1 = min(edges.topY - 1, rawHint.bottom)
            if hx1 >= hx0 + 1, hy1 >= hy0 + 1 {
                var hintMaxDelta = 0
                var hintInkPixels = 0
                var hintInkRows = 0
                var hintInkMinX = hx1 + 1
                var hintColHits = [Bool](repeating: false, count: hx1 - hx0 + 1)
                for y in hy0...hy1 {
                    var rowHit = false
                    for x in hx0...hx1 {
                        let d = pixelDelta(x, y).delta
                        if d >= inkThresh {
                            rowHit = true
                            hintInkPixels += 1
                            hintColHits[x - hx0] = true
                            if x < hintInkMinX { hintInkMinX = x }
                            if d > hintMaxDelta { hintMaxDelta = d }
                        }
                    }
                    if rowHit { hintInkRows += 1 }
                }
                let hintInkCols = hintColHits.reduce(0) { $0 + ($1 ? 1 : 0) }
                if hintMaxDelta >= 16, hintInkPixels >= 6, hintInkRows >= 2, hintInkCols >= 2,
                   abs(hintInkMinX - edges.leftX) <= leftHintTol {
                    verifiedHint = VerifiedHint(left: hx0, right: hx1, top: hy0, bottom: hy1)
                    maxGapAboveBubble = max(normalGap, min(44, edges.textHeight + 6, edges.topY - rawHint.bottom + 8))
                }
            }
        }

        if edges.topY - searchTopY < 10 {
            guard hasUpperObstacle, searchTopY < edges.topY, upperObstacleSurface != .unknown else { return .layout }
            // Tightly stacked unlabelled bubbles (e.g. hidden nicknames) leave a narrow pure-canvas gap.
            for y in searchTopY..<edges.topY {
                for x in bandLeft...verticalScanRight where pixelDelta(x, y).delta >= inkThresh {
                    return .layout
                }
            }
            return .blank
        }

        // Scan upward from just above the bubble's top edge to find ONLY the FIRST ink run.
        var inkBotY = -1
        var inkTopY = -1
        var blankStreak = 0
        var usedExtraGap = false
        let firstInkFloor = max(searchTopY, edges.topY - maxGapAboveBubble)

        for y in stride(from: edges.topY - 1, through: searchTopY, by: -1) {
            var hitsNearLeft = 0
            var totalHits = 0
            for x in bandLeft...verticalScanRight {
                if pixelDelta(x, y).delta >= inkThresh {
                    totalHits += 1
                    if x <= leftAlignLimit + max(80, edges.textHeight * 4) {
                        hitsNearLeft += 1
                    }
                }
            }
            let hasInk = inkBotY >= 0 ? (totalHits >= 1) : (totalHits >= 2 && hitsNearLeft >= 2)
            if hasInk {
                if inkBotY < 0 {
                    guard y >= firstInkFloor else { return .blank }
                    if edges.topY - y > normalGap {
                        guard let hint = verifiedHint, y >= hint.top - 2, y <= hint.bottom + 4 else { return .layout }
                        usedExtraGap = true
                    }
                    inkBotY = y
                }
                inkTopY = y
                blankStreak = 0
                // Stop early if the object is already taller than any valid sender label (e.g., photo/sticker/voice).
                if inkBotY - inkTopY + 1 > maxLabelH { return .layout }
            } else if inkBotY >= 0 {
                blankStreak += 1
                if blankStreak >= 2 { break }
            } else if y < firstInkFloor {
                return .blank
            }
        }

        guard inkBotY >= 0 else { return .blank }
        guard inkTopY >= 4, inkBotY - inkTopY + 1 >= 6, inkBotY - inkTopY + 1 <= maxLabelH else { return .layout }

        // Exclude only a continuous vertical scrollbar strip pinned to the far-right edge
        // (ink spanning continuously above the label band, through it, and alongside the peer bubble).
        var scanLimitRight = rgba.width - 1
        let scrollbarSearchMinX = max(bandLeft + 16, rgba.width - min(30, max(16, rgba.width / 32)))
        if inkTopY >= 3 && edges.topY + 2 < rgba.height {
            func isContinuousVerticalBarCol(_ x: Int, thresh: Int) -> Bool {
                for y in (inkTopY - 3)...(edges.topY + 2) where pixelDelta(x, y).delta < thresh {
                    return false
                }
                return true
            }
            var sawScrollbar = false
            for x in stride(from: rgba.width - 1, through: scrollbarSearchMinX, by: -1) {
                if isContinuousVerticalBarCol(x, thresh: sawScrollbar ? 8 : inkThresh) {
                    sawScrollbar = true
                    scanLimitRight = x - 1
                } else if sawScrollbar {
                    break
                }
            }
        }
        let rightEdgeClearLimit = min(rgba.width - 5, scanLimitRight - 4)
        guard scanLimitRight > bandLeft + 12, rightEdgeClearLimit > bandLeft + 4 else { return .layout }

        // Scan the full horizontal width to the body right edge so long unclipped names are retained intact
        // and right-clipped or post-gap continuing ink can never be sliced into a false prefix.
        let maxGapCols = max(48, edges.textHeight * 3)
        var colInkPixels = [Int](repeating: 0, count: scanLimitRight - bandLeft + 1)
        @discardableResult
        func accumulateRows(_ rowRange: ClosedRange<Int>) -> Int {
            var maxDelta = 0
            for y in rowRange {
                for x in bandLeft...scanLimitRight {
                    let d = pixelDelta(x, y).delta
                    if d >= inkThresh {
                        colInkPixels[x - bandLeft] += 1
                        if d > maxDelta { maxDelta = d }
                    }
                }
            }
            return maxDelta
        }
        func resolveHorizontalSpan() -> (minX: Int, maxX: Int)? {
            guard let firstCol = colInkPixels.firstIndex(where: { $0 > 0 }) else { return nil }
            let minX = bandLeft + firstCol
            guard minX <= leftAlignLimit else { return nil }
            var firstRunLastCol = firstCol
            var firstRunClosed = false
            var lastCol = firstCol
            var postGapInkPixels = 0
            var emptyCols = 0
            for idx in (firstCol + 1)..<colInkPixels.count {
                let count = colInkPixels[idx]
                if count > 0 {
                    lastCol = idx
                    if firstRunClosed {
                        postGapInkPixels += count
                    } else {
                        firstRunLastCol = idx
                    }
                    emptyCols = 0
                } else {
                    emptyCols += 1
                    if emptyCols > maxGapCols { firstRunClosed = true }
                }
            }
            if firstRunClosed && (postGapInkPixels >= 2 || bandLeft + lastCol > rightEdgeClearLimit) {
                return nil
            }
            let maxX = bandLeft + (firstRunClosed ? firstRunLastCol : lastCol)
            guard maxX >= minX + 4, maxX <= rightEdgeClearLimit else { return nil }
            return (minX, maxX)
        }

        guard accumulateRows(inkTopY...inkBotY) >= 16 else { return .blank }
        guard var span = resolveHorizontalSpan() else { return .layout }

        // Refine vertical bounds across the full horizontal ink span so tall ascenders, detached
        // top dots, or descenders on the right half of a long label are included without clipping.
        let origTopY = inkTopY
        let origBotY = inkBotY
        let refineRight = min(scanLimitRight, span.maxX + max(16, edges.textHeight))
        var topBlank = 0
        if inkTopY > ceilingY {
            for nextTop in stride(from: inkTopY - 1, through: ceilingY, by: -1) {
                var found = false
                for x in span.minX...refineRight where pixelDelta(x, nextTop).delta >= inkThresh {
                    found = true; break
                }
                if found {
                    guard inkBotY - nextTop + 1 <= maxLabelH else { return .layout }
                    inkTopY = nextTop
                    topBlank = 0
                } else {
                    topBlank += 1
                    if topBlank >= 2 { break }
                }
            }
        }
        if inkBotY + 1 < edges.topY {
            for nextBot in (inkBotY + 1)..<edges.topY {
                var found = false
                for x in span.minX...refineRight where pixelDelta(x, nextBot).delta >= inkThresh {
                    found = true; break
                }
                if found {
                    guard nextBot - inkTopY + 1 <= maxLabelH else { return .layout }
                    inkBotY = nextBot
                } else {
                    break
                }
            }
        }
        if inkTopY < origTopY { accumulateRows(inkTopY...(origTopY - 1)) }
        if inkBotY > origBotY { accumulateRows((origBotY + 1)...inkBotY) }
        if inkTopY < origTopY || inkBotY > origBotY {
            guard let refined = resolveHorizontalSpan() else { return .layout }
            span = refined
        }
        let inkMinX = span.minX
        let inkMaxX = span.maxX
        let inkH = inkBotY - inkTopY + 1
        guard inkTopY >= 4, inkH >= 6, inkH <= maxLabelH else { return .layout }

        // When the extra-gap hint opened the search past `normalGap`, prove the discovered ink band
        // itself contains real left-aligned ink overlapping the verified hint horizontally and vertically.
        if usedExtraGap || edges.topY - inkBotY > normalGap {
            guard let hint = verifiedHint else { return .layout }
            let ovLeft = max(inkMinX, hint.left)
            let ovRight = min(inkMaxX, hint.right)
            let ovTop = max(inkTopY, hint.top)
            let ovBot = min(inkBotY, hint.bottom)
            guard ovRight >= ovLeft + 1, ovBot >= ovTop + 1,
                  abs(inkMinX - edges.leftX) <= leftHintTol else { return .layout }
            var overlapMaxDelta = 0
            var overlapPixels = 0
            var overlapRows = 0
            var overlapColHits = [Bool](repeating: false, count: ovRight - ovLeft + 1)
            for y in ovTop...ovBot {
                var rowHit = false
                for x in ovLeft...ovRight {
                    let d = pixelDelta(x, y).delta
                    if d >= inkThresh {
                        rowHit = true
                        overlapPixels += 1
                        overlapColHits[x - ovLeft] = true
                        if d > overlapMaxDelta { overlapMaxDelta = d }
                    }
                }
                if rowHit { overlapRows += 1 }
            }
            let overlapCols = overlapColHits.reduce(0) { $0 + ($1 ? 1 : 0) }
            guard overlapMaxDelta >= 16, overlapPixels >= 6, overlapRows >= 2, overlapCols >= 2 else {
                return .layout
            }
        }

        // Catch faint anti-aliased strokes clipped against the rightmost border columns.
        let borderStart = max(inkMaxX + 1, scanLimitRight - 3)
        if borderStart <= scanLimitRight {
            for y in inkTopY...inkBotY {
                for x in borderStart...scanLimitRight {
                    if pixelDelta(x, y).delta >= 8 { return .layout }
                }
            }
        }

        // Require >= 3 pure-canvas rows directly above the full ink span (proves unclipped & separated from upper objects).
        let clearTopEnd = inkTopY - 1
        let clearTopStart = inkTopY - 3
        guard clearTopStart >= ceilingY else { return .layout }
        for y in clearTopStart...clearTopEnd {
            for x in max(bandLeft, inkMinX)...inkMaxX {
                if pixelDelta(x, y).delta >= inkThresh { return .layout }
            }
        }

        // Verify a 2px canvas gutter immediately left of bandLeft so ink never bleeds in from an avatar tile.
        let gutterLeft = max(0, bandLeft - 2)
        if gutterLeft < bandLeft {
            for y in inkTopY...inkBotY {
                for x in gutterLeft..<bandLeft {
                    if pixelDelta(x, y).delta >= inkThresh { return .layout }
                }
            }
        }

        // Reject solid bubble-filled or quote-filled objects (e.g. compact voice bubble or un-OCR'd quote pill).
        let inkW = inkMaxX - inkMinX + 1
        var solidBubbleFillRows = 0
        var solidUniformRows = 0
        for y in inkTopY...inkBotY {
            var bubbleFillCols = 0
            var nonCanvasCols = 0
            var minLuma = 255
            var maxLuma = 0
            for x in inkMinX...inkMaxX {
                let p = pixelDelta(x, y)
                if p.delta >= inkThresh {
                    nonCanvasCols += 1
                    minLuma = min(minLuma, p.luma)
                    maxLuma = max(maxLuma, p.luma)
                    if p.chroma <= 14 && abs(p.luma - bubbleFillLuma) <= 5 {
                        bubbleFillCols += 1
                    }
                }
            }
            if bubbleFillCols * 100 >= inkW * 70 { solidBubbleFillRows += 1 }
            if nonCanvasCols * 100 >= inkW * 85 && (maxLuma - minLuma) <= 10 { solidUniformRows += 1 }
        }
        if solidBubbleFillRows >= max(4, inkH / 2)
            || (inkW >= max(24, inkH * 2) && solidUniformRows >= max(5, (inkH * 2) / 3))
        {
            return .layout
        }

        let cropLeft = max(bandLeft - 2, inkMinX - 8)
        let cropRight = min(scanLimitRight + 1, inkMaxX + 10)
        let cropTop = max(ceilingY, inkTopY - 4)
        let cropBot = min(edges.topY, inkBotY + 3)
        guard cropRight - cropLeft >= 8, cropBot - cropTop >= 6 else { return .layout }
        return .found(CGRect(x: cropLeft, y: cropTop, width: cropRight - cropLeft, height: cropBot - cropTop))
    }
}
