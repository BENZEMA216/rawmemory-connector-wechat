import AppKit
import CoreGraphics
import CoreText
import Foundation

extension NativeWeChatOCRSensor {
    /// Post-OCR header ink coverage guard.
    ///
    /// Thin single-tone pictographs (e.g. anchor, web, spider, faint mouse, black heart,
    /// musical notes, footprints) and omitted suffixes can pass pre-OCR shaded-mark checks
    /// while Vision either drops them outside its text boxes or swallows a detached trailing
    /// or leading glyph inside a single observation's bounding box. Reject any OCR pass that
    /// leaves substantial non-control header ink unaccounted for, while preserving verified
    /// color controls (`🔔`/`🔕`/`📌`), supported OCR affordances, dim/rescaled text, and
    /// normal Vision bounding-box slack.
    static func headerObservationsCoverTitleInk(
        _ cropped: CGImage,
        gray: [UInt8],
        columnHasInk: [Bool],
        background: UInt8,
        observations: [ObsItem],
        sidebarless: Bool,
        controls: [ClosedRange<Int>]
    ) -> Bool {
        let w = columnHasInk.count
        let h = cropped.height
        guard w == cropped.width, w > 0, h >= 5, gray.count == w * h,
              observations.allSatisfy({ item in
                  (-1...2).contains(item.x) && (-1...2).contains(item.y) &&
                      (0...2).contains(item.w) && (0...2).contains(item.h)
              }) else { return false }
        let candidates = headerRowCandidates(
            from: observations, paneLeft: 0, paneWidth: 1, sidebarless: sidebarless
        )
        let row = headerTopRow(from: candidates)
        guard !row.isEmpty else { return false }
        let affordances = observations.filter { item in
            guard item.x >= 0 && item.x < 1 else { return false }
            return isSupportedHeaderAffordance(item, relX: item.x, relW: item.w, sidebarless: sidebarless)
        }

        let bg = Int(background)
        var rowTop = h, rowBottom = 0
        for item in row {
            let t = Int(floor((1.0 - item.y - item.h) * Double(h)))
            let b = Int(ceil((1.0 - item.y) * Double(h)))
            rowTop = min(rowTop, t)
            rowBottom = max(rowBottom, b)
        }
        let rowH = max(12, rowBottom - rowTop)
        let bandTop = max(2, rowTop - max(10, rowH / 2))
        let bandBottom = min(h - 3, rowBottom + max(10, rowH / 2))
        guard bandTop <= bandBottom else { return false }

        func coveredByControl(_ range: Range<Int>) -> Bool {
            // A verified pin has a neutral tip extending to the lower left.
            // Bound the extension to part of the icon. A separate nearby
            // mark cannot qualify solely because it was close to a control.
            controls.contains { icon in
                let tip = min(12, max(4, (icon.count + 2) / 3))
                return range.overlaps(icon.lowerBound..<(icon.upperBound + 1))
                    && range.lowerBound >= icon.lowerBound - tip && range.upperBound <= icon.upperBound + 5
            }
        }

        // Compute per-column ink metrics inside the header title band.
        var bandInk = [Bool](repeating: false, count: w)
        var colTop = [Int](repeating: h, count: w)
        var colBot = [Int](repeating: -1, count: w)
        var colPx = [Int](repeating: 0, count: w)
        for x in 0..<w where columnHasInk[x] {
            for y in bandTop...bandBottom where abs(Int(gray[y * w + x]) - bg) >= 14 {
                bandInk[x] = true
                if y < colTop[x] { colTop[x] = y }
                if y > colBot[x] { colBot[x] = y }
                colPx[x] += 1
            }
        }

        // 1. External uncovered ink outside the union of accepted row boxes + affordances.
        let boxPad = 4
        var covered = [Bool](repeating: false, count: w)
        var rowIntervals: [(Int, Int)] = []
        rowIntervals.reserveCapacity(row.count)
        for item in row {
            let rawL = max(0, Int(floor(item.x * Double(w))))
            let rawR = min(w, Int(ceil((item.x + item.w) * Double(w))))
            rowIntervals.append((rawL, rawR))
            let x0 = max(0, rawL - boxPad)
            let x1 = min(w, rawR + boxPad)
            if x0 < x1 {
                for x in x0..<x1 { covered[x] = true }
            }
        }
        for item in affordances {
            let x0 = max(0, Int(floor(item.x * Double(w))) - boxPad)
            let x1 = min(w, Int(ceil((item.x + item.w) * Double(w))) + boxPad)
            if x0 < x1 {
                for x in x0..<x1 { covered[x] = true }
            }
        }

        var x = 0
        while x < w {
            guard bandInk[x] && !covered[x] else { x += 1; continue }
            let start = x
            var end = x
            var minY = h, maxY = -1, px = 0
            while x < w {
                if bandInk[x] && !covered[x] {
                    minY = min(minY, colTop[x])
                    maxY = max(maxY, colBot[x])
                    px += colPx[x]
                    end = x + 1
                    x += 1
                } else if !covered[x], x - end < 2 {
                    // Bridge 1-2px internal blank column gaps inside a split thin-line glyph.
                    x += 1
                } else {
                    break
                }
            }
            let spanW = end - start
            let spanH = maxY >= minY ? (maxY - minY + 1) : 0
            let distToRow = rowIntervals.map { interval -> Int in
                if end <= interval.0 { return interval.0 - end }
                if start >= interval.1 { return start - interval.1 }
                return 0
            }.min() ?? w
            let significantCompact = spanW >= 8 && spanH >= 6 && px >= 28
            let significantDetachedNarrow = distToRow >= 8 && spanW >= 4 && spanH >= 14 && px >= 24
            if (significantCompact || significantDetachedNarrow),
               !coveredByControl(start..<end),
               !isDetachedCountCircleAffordance(
                cropped, gray: gray, background: bg, width: w,
                columns: start..<end, minY: minY, maxY: maxY,
                row: row, rowIntervals: rowIntervals
               ) {
                return false
            }
        }

        // 2. Swallowed detached glyph inside a single observation's bounding box.
        //    Vision occasionally wraps a trailing or leading omitted monochrome symbol
        //    inside the adjacent text observation's box while emitting only the plain text.
        for item in row {
            let trimmed = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let rawL = max(0, Int(floor(item.x * Double(w))))
            let rawR = min(w, Int(ceil((item.x + item.w) * Double(w))))
            guard rawR - rawL >= 32 else { continue }

            // Group bridged ink runs (gap <= 2px) inside this observation's x-range.
            struct InkChunk {
                let start: Int
                let end: Int
                let top: Int
                let bottom: Int
                let px: Int
            }
            var runs: [InkChunk] = []
            var rx = rawL
            while rx < rawR {
                guard bandInk[rx] else { rx += 1; continue }
                let s = rx
                var e = rx, t = h, b = -1, p = 0
                while rx < rawR {
                    if bandInk[rx] {
                        t = min(t, colTop[rx]); b = max(b, colBot[rx]); p += colPx[rx]
                        e = rx + 1; rx += 1
                    } else if rx - e < 2 {
                        rx += 1
                    } else {
                        break
                    }
                }
                runs.append(InkChunk(start: s, end: e, top: t, bottom: b, px: p))
            }
            guard runs.count >= 2, let firstRun = runs.first, let lastRun = runs.last else { continue }
            let fullTop = runs.map(\.top).min() ?? 0
            let fullBot = runs.map(\.bottom).max() ?? 0
            let fullH = max(10, fullBot - fullTop + 1)
            let gapThreshold = max(9, Int(round(Double(fullH) * 0.30)))

            // Split into word-level segments separated by gaps >= gapThreshold.
            var segments: [InkChunk] = []
            var cur = firstRun
            for next in runs.dropFirst() {
                if next.start - cur.end >= gapThreshold {
                    segments.append(cur)
                    cur = next
                } else {
                    cur = InkChunk(
                        start: cur.start, end: next.end,
                        top: min(cur.top, next.top), bottom: max(cur.bottom, next.bottom),
                        px: cur.px + next.px
                    )
                }
            }
            segments.append(cur)
            guard segments.count > expectedGapSegmentCount(for: trimmed),
                  let leading = segments.first, let trailing = segments.last else { continue }

            let fullW = lastRun.end - firstRun.start
            // Check trailing detached segment and leading detached segment.
            let checks: [(detached: InkChunk, bodyStart: Int, bodyEnd: Int, bodyTop: Int, bodyBot: Int)] = [
                (
                    detached: trailing,
                    bodyStart: leading.start,
                    bodyEnd: segments[segments.count - 2].end,
                    bodyTop: segments.dropLast().map(\.top).min() ?? fullTop,
                    bodyBot: segments.dropLast().map(\.bottom).max() ?? fullBot
                ),
                (
                    detached: leading,
                    bodyStart: segments[1].start,
                    bodyEnd: trailing.end,
                    bodyTop: segments.dropFirst().map(\.top).min() ?? fullTop,
                    bodyBot: segments.dropFirst().map(\.bottom).max() ?? fullBot
                ),
            ]
            for check in checks {
                let detW = check.detached.end - check.detached.start
                let detH = check.detached.bottom - check.detached.top + 1
                guard detW >= 10, detH >= 6, check.detached.px >= 28 else { continue }
                if coveredByControl(check.detached.start..<check.detached.end) { continue }

                let bodyW = check.bodyEnd - check.bodyStart
                let bodyH = max(10, check.bodyBot - check.bodyTop + 1)
                guard bodyW >= 16,
                      let bounds = expectedTextInkWidthBounds(
                        for: trimmed,
                        minHeight: Double(min(bodyH, fullH)),
                        maxHeight: Double(max(bodyH, fullH))
                      ) else { continue }

                let maxAllowedW = bounds.maxWidth * 1.06 + max(12.0, Double(bodyH) * 0.45)
                let midExpected = 0.5 * (bounds.minWidth + bounds.maxWidth)
                if Double(fullW) > maxAllowedW,
                   Double(bodyW) >= bounds.minWidth * 0.82,
                   abs(Double(bodyW) - midExpected) + Double(bodyH) * 0.35 < abs(Double(fullW) - midExpected) {
                    return false
                }
            }
        }

        return true
    }

    /// Allow a monochrome hollow circle affordance (`◯`) sitting cleanly inside the
    /// detached gap between a group title and its trailing `(count)` fragment without
    /// exempting pictographs, letters, or trailing symbols.
    private static func isDetachedCountCircleAffordance(
        _ cropped: CGImage,
        gray: [UInt8],
        background bg: Int,
        width w: Int,
        columns: Range<Int>,
        minY: Int,
        maxY: Int,
        row: [ObsItem],
        rowIntervals: [(Int, Int)]
    ) -> Bool {
        guard row.count >= 2, row.count == rowIntervals.count,
              let lastItem = row.last,
              ObsItem.isMemberCountFragment(WeChatText.sanitize(lastItem.text, as: .ocrTitle))
        else { return false }
        let prevRight = rowIntervals[row.count - 2].1
        let countLeft = rowIntervals[row.count - 1].0
        guard columns.lowerBound - prevRight >= 16,
              countLeft - columns.upperBound >= 16
        else { return false }

        let spanW = columns.count
        let spanH = maxY - minY + 1
        guard (14...28).contains(spanW), (14...28).contains(spanH), abs(spanW - spanH) <= 2 else { return false }
        guard let pixels = RGBABuffer(cgImage: cropped), pixels.width == w else { return false }

        let cx = Double(columns.lowerBound + columns.upperBound - 1) * 0.5
        let cy = Double(minY + maxY) * 0.5
        let radius = Double(spanW + spanH) * 0.25
        var total = 0
        var ring = 0
        var octants = 0
        var quadrants = [0, 0, 0, 0]
        for y in minY...maxY {
            for x in columns {
                let idx = y * w + x
                let lumaDiff = abs(Int(gray[idx]) - bg)
                let dx = Double(x) - cx
                let dy = Double(y) - cy
                let dist = hypot(dx, dy)
                if dist < radius * 0.45 {
                    // The hollow interior must stay clean canvas background (rejects dark-filled
                    // glyphs such as a black heart on dark mode whose interior falls below 14).
                    if lumaDiff > 5 { return false }
                    continue
                }
                guard lumaDiff >= 14 else { continue }
                let b = 4 * idx
                let r = Int(pixels.bytes[b]), g = Int(pixels.bytes[b + 1]), bl = Int(pixels.bytes[b + 2])
                guard max(r, max(g, bl)) - min(r, min(g, bl)) < 16 else { return false }
                total += 1
                if dist >= radius * 0.65 && dist <= radius * 1.15 {
                    ring += 1
                    let angle = atan2(dy, dx) + .pi
                    let oct = min(7, max(0, Int(floor(angle / (.pi / 4.0)))))
                    octants |= (1 << oct)
                    let q = (dy >= 0 ? 2 : 0) + (dx >= 0 ? 1 : 0)
                    quadrants[q] += 1
                }
            }
        }
        guard total >= 28, ring * 5 >= total * 4, octants == 0xFF,
              let minQ = quadrants.min(), let maxQ = quadrants.max(),
              minQ >= 4, maxQ * 3 <= minQ * 4
        else { return false }
        return true
    }

    /// Count the maximum number of space- or bracket-separated ink segments that `text`
    /// can legitimately produce inside a single Vision observation box.
    private static func expectedGapSegmentCount(for text: String) -> Int {
        var count = 0
        var inSegment = false
        for ch in text {
            if ch.isWhitespace {
                inSegment = false
            } else if ch == "（" || ch == "(" || ch == "【" || ch == "[" || ch == "「" {
                count += 1
                inSegment = true
            } else if !inSegment {
                count += 1
                inSegment = true
            }
        }
        return max(1, count)
    }

    /// Estimate the scale-invariant ink width range of `text` using system font metrics
    /// across regular..bold weights and both original and ASCII-parenthesized forms.
    private static func expectedTextInkWidthBounds(
        for text: String,
        minHeight: Double,
        maxHeight: Double
    ) -> (minWidth: Double, maxWidth: Double)? {
        var variants: [String] = [text]
        let asciiParens = text
            .replacingOccurrences(of: "（", with: " (")
            .replacingOccurrences(of: "）", with: ")")
        if asciiParens != text { variants.append(asciiParens) }

        var minAspect = Double.greatestFiniteMagnitude
        var maxAspect = 0.0
        for variant in variants {
            for weight in [NSFont.Weight.regular, .medium, .bold] {
                let font = NSFont.systemFont(ofSize: 32, weight: weight)
                let line = CTLineCreateWithAttributedString(
                    NSAttributedString(string: variant, attributes: [.font: font])
                )
                let bounds = CTLineGetImageBounds(line, nil)
                guard bounds.width > 1, bounds.height > 4 else { continue }
                let aspect = Double(bounds.width / bounds.height)
                if aspect < minAspect { minAspect = aspect }
                if aspect > maxAspect { maxAspect = aspect }
            }
        }
        guard maxAspect > 0, minAspect.isFinite else { return nil }
        return (minAspect * minHeight, maxAspect * maxHeight)
    }
}
