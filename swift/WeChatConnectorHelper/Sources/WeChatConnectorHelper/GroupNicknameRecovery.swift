import AppKit
import CoreGraphics
import Foundation

extension NativeWeChatOCRSensor {
    /// Closed anonymized diagnostic codes for unresolved group peer rows only.
    /// Never contains raw names, text, or pixel data and is never serialized into events or logs.
    enum LabelIssue: String, Equatable, Sendable {
        case missing
        case weak
        case blocked
        case budget
        case layout
    }

    /// Geometry classification of the canvas band directly above a peer text bubble.
    enum SenderBandProbe: Equatable {
        case found(CGRect)
        case blank
        case layout
    }

    /// Outcome of exact-band nickname recovery above a peer text bubble.
    enum BandReadOutcome: Equatable {
        case recovered(String)
        case missing
        case weak
        case blocked
        case budget
        case layout
    }

    /// Pixel-isolated filled role badge pill(s) separated by pure canvas from the nickname span.
    struct BadgePillSplit: Equatable {
        let pillRects: [CGRect]
        let nicknameRect: CGRect?
        let hasPrefixPill: Bool
        let hasSuffixPill: Bool
    }

    private static let sensitiveBodyRegex = try? NSRegularExpression(
        pattern: #"(?i)(?:密码|口令|令牌|验证码|pass(?:word|code)|secret|token|api[ _-]?key|bearer\s|-----BEGIN|(?:sk|ghp|xox[baprs])[-_][a-z0-9_-]{8})"#
    )

    static func containsSensitiveText(_ raw: String) -> Bool {
        if WeChatText.containsAccessCode(raw) { return true }
        guard let re = sensitiveBodyRegex else { return false }
        let range = NSRange(raw.startIndex..<raw.endIndex, in: raw)
        return re.firstMatch(in: raw, range: range) != nil
    }

    /// Return the canonical group role badge token ("群主" / "管理员") when an isolated pill crop
    /// contains ONLY that role badge (optionally wrapped in pill-border bracket artifacts Vision
    /// sometimes attaches to rounded pill borders).
    static func isolatedRoleBadgeToken(_ raw: String) -> String? {
        let trimmed = WeChatText.singleLine(WeChatText.sanitize(raw, as: .ocr))
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]【】()（）「」『』|丨·• "))
        return groupRoleBadges.contains(trimmed) ? trimmed : nil
    }

    /// Detect whether a stripped/normalized pill text is an explicit WeChat group role badge.
    /// Strips decorative bracket artifacts Vision sometimes attaches to rounded pill borders
    /// ONLY when inspecting an already geometrically isolated filled pill crop.
    static func isIsolatedRoleBadgeText(_ raw: String) -> Bool {
        isolatedRoleBadgeToken(raw) != nil
    }

    /// Upscale a small label crop by an integer factor (2x-4x) and pad on a uniform gray background.
    func upscaleAndPadTile(_ tile: CGImage, scale: Int, bgGray: UInt8, padX: Int, padY: Int) -> CGImage? {
        let factor = max(1, min(4, scale))
        let sw = tile.width * factor
        let sh = tile.height * factor
        let nw = sw + padX * 2
        let nh = sh + padY * 2
        guard sw > 0, sh > 0, nw <= 8192, nh <= 1024,
              let ctx = CGContext(
                data: nil, width: nw, height: nh, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return nil }
        let bg = CGFloat(bgGray) / 255.0
        ctx.interpolationQuality = .high
        ctx.setFillColor(red: bg, green: bg, blue: bg, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: nw, height: nh))
        ctx.draw(tile, in: CGRect(x: padX, y: padY, width: sw, height: sh))
        return ctx.makeImage()
    }

    /// Monotonic linear luminance stretch from real canvas/ink pixels to dark-on-light,
    /// upscaled by `scale` (2x-4x) and padded on the matching background for Vision.
    func contrastNormalizedTile(
        _ clip: CGImage,
        canvasLuma: Int,
        scale: Int,
        padX: Int = 24,
        padY: Int = 16
    ) -> CGImage? {
        let cw = clip.width, ch = clip.height
        guard cw > 0, ch > 0, cw <= 2048, ch <= 256 else { return nil }
        var gray = [UInt8](repeating: 0, count: cw * ch)
        let cs = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &gray, width: cw, height: ch, bitsPerComponent: 8, bytesPerRow: cw,
            space: cs, bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        ctx.draw(clip, in: CGRect(x: 0, y: 0, width: cw, height: ch))
        var maxDelta = 0
        for px in gray {
            let d = abs(Int(px) - canvasLuma)
            if d > maxDelta { maxDelta = d }
        }
        guard maxDelta >= 16 else { return nil }
        let gain = 225.0 / Double(maxDelta)
        var norm = [UInt8](repeating: 245, count: cw * ch)
        for i in 0..<gray.count {
            let d = abs(Int(gray[i]) - canvasLuma)
            norm[i] = UInt8(max(20, min(245, Int((245.0 - Double(d) * gain).rounded()))))
        }
        guard let provider = CGDataProvider(data: Data(norm) as CFData),
              let normImg = CGImage(
                width: cw, height: ch, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: cw,
                space: cs, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
              )
        else { return nil }
        return upscaleAndPadTile(normImg, scale: scale, bgGray: 245, padX: padX, padY: padY)
    }

    /// Geometrically detect filled badge pill(s) at the left and/or right edge of `cropRect`
    /// (pixel coordinates in `rgba`), separated by >= 2 pure-canvas columns from any nickname ink.
    /// Plain text on canvas (e.g. "系统管理员") never forms a solidly filled enclosed pill.
    static func detectBadgePillSplit(in cropRect: CGRect, rgba: RGBABuffer) -> BadgePillSplit? {
        guard let canvas = rgba.canvasLuma else { return nil }
        let x0 = max(0, Int(floor(cropRect.minX)))
        let x1 = min(rgba.width - 1, Int(ceil(cropRect.maxX)) - 1)
        let y0 = max(0, Int(floor(cropRect.minY)))
        let y1 = min(rgba.height - 1, Int(ceil(cropRect.maxY)) - 1)
        guard x1 - x0 + 1 >= 16, y1 - y0 + 1 >= 10 else { return nil }

        let w = x1 - x0 + 1
        let inkThresh = 12
        @inline(__always)
        func pixel(_ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int, delta: Int) {
            let i = (y * rgba.width + x) * 4
            let r = Int(rgba.bytes[i]), g = Int(rgba.bytes[i + 1]), b = Int(rgba.bytes[i + 2])
            let d = max(abs(r - canvas), max(abs(g - canvas), abs(b - canvas)))
            return (r, g, b, d)
        }

        var colHasInk = [Bool](repeating: false, count: w)
        for x in x0...x1 {
            for y in y0...y1 {
                if pixel(x, y).delta >= inkThresh {
                    colHasInk[x - x0] = true
                    break
                }
            }
        }

        // Partition into horizontal segments separated by >= 2 pure-canvas columns.
        var runs: [ClosedRange<Int>] = []
        var idx = 0
        while idx < w {
            while idx < w && !colHasInk[idx] { idx += 1 }
            guard idx < w else { break }
            let start = idx
            var end = idx
            var emptyRun = 0
            idx += 1
            while idx < w {
                if colHasInk[idx] {
                    end = idx
                    emptyRun = 0
                } else {
                    emptyRun += 1
                    if emptyRun >= 2 { break }
                }
                idx += 1
            }
            runs.append((x0 + start)...(x0 + end))
        }
        guard !runs.isEmpty else { return nil }

        func tightYBounds(_ xRange: ClosedRange<Int>) -> (top: Int, bot: Int)? {
            var top = y1 + 1, bot = y0 - 1
            for y in y0...y1 {
                for x in xRange where pixel(x, y).delta >= inkThresh {
                    top = min(top, y)
                    bot = max(bot, y)
                    break
                }
            }
            guard bot >= top else { return nil }
            return (top, bot)
        }

        func isFilledPill(_ xRange: ClosedRange<Int>) -> (top: Int, bot: Int)? {
            guard let vb = tightYBounds(xRange) else { return nil }
            let rw = xRange.count
            let rh = vb.bot - vb.top + 1
            guard rh >= 10, rw >= max(16, Int(Double(rh) * 1.35)), rw <= rh * 6 else { return nil }
            let insetX = max(2, min(rw / 6, rh / 3))
            let ix0 = xRange.lowerBound + insetX
            let ix1 = xRange.upperBound - insetX
            let interiorW = ix1 - ix0 + 1
            guard interiorW >= 8 else { return nil }

            let bandDepth = max(1, min(3, rh / 5))
            func bestBorderRow(_ rowRange: ClosedRange<Int>) -> (y: Int, hits: Int) {
                var bestY = rowRange.lowerBound
                var bestHits = -1
                for y in rowRange {
                    var hits = 0
                    for x in ix0...ix1 where pixel(x, y).delta >= inkThresh { hits += 1 }
                    if hits > bestHits { bestHits = hits; bestY = y }
                }
                return (bestY, bestHits)
            }
            let topBest = bestBorderRow(vb.top...min(vb.bot, vb.top + bandDepth))
            let botBest = bestBorderRow(max(vb.top, vb.bot - bandDepth)...vb.bot)
            guard topBest.hits * 100 >= interiorW * 88,
                  botBest.hits * 100 >= interiorW * 88,
                  botBest.y - topBest.y >= max(6, rh / 2)
            else { return nil }

            // Collect border pixels to find the consistent pill fill color.
            var rs: [Int] = [], gs: [Int] = [], bs: [Int] = []
            rs.reserveCapacity(interiorW * 2); gs.reserveCapacity(interiorW * 2); bs.reserveCapacity(interiorW * 2)
            for y in [topBest.y, botBest.y] {
                for x in ix0...ix1 {
                    let p = pixel(x, y)
                    if p.delta >= inkThresh { rs.append(p.r); gs.append(p.g); bs.append(p.b) }
                }
            }
            guard !rs.isEmpty else { return nil }
            rs.sort(); gs.sort(); bs.sort()
            let mr = rs[rs.count / 2], mg = gs[gs.count / 2], mb = bs[bs.count / 2]
            guard max(abs(mr - canvas), max(abs(mg - canvas), abs(mb - canvas))) >= 14 else { return nil }

            func matchesFill(_ p: (r: Int, g: Int, b: Int, delta: Int)) -> Bool {
                max(abs(p.r - mr), max(abs(p.g - mg), abs(p.b - mb))) <= 16
            }
            var topMatch = 0, botMatch = 0
            for x in ix0...ix1 {
                if matchesFill(pixel(x, topBest.y)) { topMatch += 1 }
                if matchesFill(pixel(x, botBest.y)) { botMatch += 1 }
            }
            guard topMatch * 100 >= interiorW * 80, botMatch * 100 >= interiorW * 80 else { return nil }

            // Verify vertical pill borders near both left and right ends.
            let midTop = vb.top + max(2, rh / 4)
            let midBot = vb.bot - max(2, rh / 4)
            let midH = midBot - midTop + 1
            guard midH >= 4 else { return nil }
            func hasVerticalWall(_ colRange: ClosedRange<Int>) -> Bool {
                for x in colRange {
                    var hits = 0
                    for y in midTop...midBot {
                        let p = pixel(x, y)
                        if matchesFill(p) || p.delta >= inkThresh { hits += 1 }
                    }
                    if hits * 100 >= midH * 75 { return true }
                }
                return false
            }
            guard hasVerticalWall(xRange.lowerBound...ix0), hasVerticalWall(ix1...xRange.upperBound) else {
                return nil
            }

            // Require contrasting interior text strokes (rejects flat decorative rectangles).
            let innerTop = min(vb.bot, topBest.y + 1)
            let innerBot = max(innerTop, botBest.y - 1)
            var textPixels = 0
            for y in innerTop...innerBot {
                for x in ix0...ix1 {
                    let p = pixel(x, y)
                    if max(abs(p.r - mr), max(abs(p.g - mg), abs(p.b - mb))) >= 22 {
                        textPixels += 1
                    }
                }
            }
            guard textPixels >= max(6, rh / 2) else { return nil }
            return vb
        }

        var prefixPillRange: (x: ClosedRange<Int>, y: (top: Int, bot: Int))?
        var suffixPillRange: (x: ClosedRange<Int>, y: (top: Int, bot: Int))?
        var startIdx = 0
        var endIdx = runs.count - 1

        if let vb = isFilledPill(runs[startIdx]) {
            prefixPillRange = (runs[startIdx], vb)
            startIdx += 1
        }
        if endIdx >= startIdx, let vb = isFilledPill(runs[endIdx]) {
            suffixPillRange = (runs[endIdx], vb)
            endIdx -= 1
        }

        guard prefixPillRange != nil || suffixPillRange != nil else { return nil }

        var pillRects: [CGRect] = []
        if let pre = prefixPillRange {
            let l = max(x0, pre.x.lowerBound - 2)
            let r = min(x1 + 1, pre.x.upperBound + 3)
            let t = max(y0, pre.y.top - 2)
            let b = min(y1 + 1, pre.y.bot + 3)
            pillRects.append(CGRect(x: l, y: t, width: r - l, height: b - t))
        }
        if let suf = suffixPillRange {
            let l = max(x0, suf.x.lowerBound - 2)
            let r = min(x1 + 1, suf.x.upperBound + 3)
            let t = max(y0, suf.y.top - 2)
            let b = min(y1 + 1, suf.y.bot + 3)
            pillRects.append(CGRect(x: l, y: t, width: r - l, height: b - t))
        }

        var nicknameRect: CGRect? = nil
        if startIdx <= endIdx {
            let nMinX = runs[startIdx].lowerBound
            let nMaxX = runs[endIdx].upperBound
            if let vb = tightYBounds(nMinX...nMaxX) {
                let leftBound = prefixPillRange.map { $0.x.upperBound + 1 } ?? x0
                let rightBound = suffixPillRange.map { $0.x.lowerBound } ?? (x1 + 1)
                let nl = max(leftBound, nMinX - 4)
                let nr = min(rightBound, nMaxX + 5)
                let nt = max(y0, vb.top - 3)
                let nb = min(y1 + 1, vb.bot + 3)
                if nr - nl >= 4 && nb - nt >= 6 {
                    nicknameRect = CGRect(x: nl, y: nt, width: nr - nl, height: nb - nt)
                }
            }
        }

        return BadgePillSplit(
            pillRects: pillRects,
            nicknameRect: nicknameRect,
            hasPrefixPill: prefixPillRange != nil,
            hasSuffixPill: suffixPillRange != nil
        )
    }

    /// Check whether a pass-1 observation box sits on or beside a filled badge pill in `rgba`.
    /// Clamps vertically above `bubbleTopPx` so padding never steps into the peer bubble below,
    /// anchors the left edge to the bubble's label column (`bubbleLeftPx - 2`) and strips any
    /// left-clipped foreign/avatar ink so tight gutters never bleed avatar pixels into `nicknameRect`,
    /// while still reaching `bubbleLeftPx` so a prefix pill dropped by pass-1 is detected from pixels.
    static func detectPassOneBadgePill(
        for fullBox: CGRect,
        bubbleLeftPx: Int? = nil,
        bubbleTopPx: Int? = nil,
        in rgba: RGBABuffer
    ) -> BadgePillSplit? {
        guard let b = localPixelBounds(for: fullBox, in: rgba) else { return nil }
        let h = max(1, b.bottom - b.top)
        let padX = max(8, h / 2)
        let padY = max(5, h / 3)
        let maxX = min(rgba.width, b.right + padX + 1)
        let minY = max(0, b.top - padY)
        let rawMaxY = min(rgba.height, b.bottom + padY + 1)
        let maxY = bubbleTopPx.map { min(rawMaxY, max(b.bottom + 1, $0)) } ?? rawMaxY
        var minX = max(0, bubbleLeftPx.map { $0 - 2 } ?? (b.left - padX))
        if let canvas = rgba.canvasLuma, minX > 0 {
            let inkThresh = 12
            func colHasInk(_ x: Int) -> Bool {
                guard x >= 0, x < rgba.width else { return false }
                for y in minY..<maxY {
                    let i = (y * rgba.width + x) * 4
                    let d = max(
                        abs(Int(rgba.bytes[i]) - canvas),
                        max(abs(Int(rgba.bytes[i + 1]) - canvas), abs(Int(rgba.bytes[i + 2]) - canvas))
                    )
                    if d >= inkThresh { return true }
                }
                return false
            }
            // Reject or advance past left-clipped ink crossing the crop boundary (e.g. avatar tile
            // on an ultra-tight gutter or direct calls without `bubbleLeftPx`).
            let hardLeftLimit = min(maxX, bubbleLeftPx ?? b.left)
            if colHasInk(minX) && colHasInk(minX - 1) {
                while minX < hardLeftLimit && colHasInk(minX) {
                    minX += 1
                }
                if colHasInk(minX) && colHasInk(minX - 1) {
                    return nil
                }
            }
        }
        guard maxX - minX >= 16, maxY - minY >= 10 else { return nil }
        return detectBadgePillSplit(
            in: CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY),
            rgba: rgba
        )
    }

    /// Build a clean canvas-padded `RGBABuffer` containing ONLY the exact pixels of `nickRect`
    /// (zero pixels inside `nickRect` are modified) so `ChatLineSpelling`, `SenderSpacing`, and
    /// `MixedSenderSpacing` can probe 6px margins without stepping into an adjacent badge pill.
    static func isolatedCanvasNicknameBuffer(
        for nickRect: CGRect,
        in rgba: RGBABuffer
    ) -> (buffer: RGBABuffer, box: CGRect)? {
        guard let canvas = rgba.canvasLuma else { return nil }
        let rx0 = max(0, Int(floor(nickRect.minX)))
        let ry0 = max(0, Int(floor(nickRect.minY)))
        let rw = min(rgba.width - rx0, Int(ceil(nickRect.maxX)) - rx0)
        let rh = min(rgba.height - ry0, Int(ceil(nickRect.maxY)) - ry0)
        guard rw >= 4, rh >= 6, rw <= 1600, rh <= 128,
              let clip = rgba.image.cropping(to: CGRect(x: rx0, y: ry0, width: rw, height: rh))
        else { return nil }
        let pad = 16
        let outW = rw + pad * 2
        let outH = rh + pad * 2
        guard let ctx = CGContext(
            data: nil, width: outW, height: outH, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        let bg = CGFloat(canvas) / 255.0
        ctx.setFillColor(red: bg, green: bg, blue: bg, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: outW, height: outH))
        ctx.draw(clip, in: CGRect(x: pad, y: pad, width: rw, height: rh))
        guard let img = ctx.makeImage(), let buf = RGBABuffer(cgImage: img) else { return nil }
        let box = CGRect(
            x: Double(pad) / Double(outW),
            y: Double(pad) / Double(outH),
            width: Double(rw) / Double(outW),
            height: Double(rh) / Double(outH)
        )
        return (buf, box)
    }

    /// Check whether `raw` contains an explicit standalone, space-delimited, or pill-border-delimited
    /// leading/trailing role badge token ("群主" / "管理员"). Never matches glued nickname substrings
    /// such as "系统管理员", "群主通知", or "群主小助手".
    static func textMentionsRoleBadge(_ raw: String) -> Bool {
        let clean = WeChatText.singleLine(WeChatText.sanitize(raw, as: .ocr))
        guard !clean.isEmpty else { return false }
        if isIsolatedRoleBadgeText(clean) { return true }
        if stripLeadingTrailingRoleBadges(clean) != clean { return true }
        let delims = CharacterSet(charactersIn: "[]【】()（）「」『』|丨·• ")
        for badge in ["群主", "管理员"] {
            if clean.hasPrefix(badge),
               let first = clean.dropFirst(badge.count).unicodeScalars.first,
               delims.contains(first) {
                return true
            }
            if clean.hasSuffix(badge),
               let last = clean.dropLast(badge.count).unicodeScalars.last,
               delims.contains(last) {
                return true
            }
            let leadTrimmed = String(String.UnicodeScalarView(clean.unicodeScalars.drop(while: { delims.contains($0) })))
            if leadTrimmed.count < clean.count, leadTrimmed.hasPrefix(badge) {
                let after = leadTrimmed.dropFirst(badge.count)
                if after.isEmpty || after.unicodeScalars.first.map({ delims.contains($0) }) == true {
                    return true
                }
            }
            let trailScalars = clean.unicodeScalars.reversed().drop(while: { delims.contains($0) }).reversed()
            let trailTrimmed = String(String.UnicodeScalarView(trailScalars))
            if trailTrimmed.count < clean.count, trailTrimmed.hasSuffix(badge) {
                let before = trailTrimmed.dropLast(badge.count)
                if before.isEmpty || before.unicodeScalars.last.map({ delims.contains($0) }) == true {
                    return true
                }
            }
        }
        return false
    }

    static func stripLeadingTrailingRoleBadges(_ raw: String) -> String {
        var clean = WeChatText.singleLine(raw)
        var changed = true
        while changed {
            changed = false
            for badge in ["群主", "管理员"] {
                let prefix = badge + " "
                if clean.hasPrefix(prefix) {
                    clean = String(clean.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                    changed = true
                }
                let suffix = " " + badge
                if clean.hasSuffix(suffix) {
                    clean = String(clean.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
                    changed = true
                }
            }
        }
        return clean
    }

    /// Pixel-verified script-boundary spacing confirmation for mixed Han/Latin/digit nicknames
    /// across realistic 1x and 2x captures. Never changes any non-space character; strictly
    /// fail-closed on non-system fonts, wrong letters, or clipped/ambiguous pixels.
    enum MixedSenderSpacing {
        private enum ScriptClass { case han, latin, digit, other }

        private static func scriptClass(_ ch: Character) -> ScriptClass {
            guard ch.unicodeScalars.count == 1, let s = ch.unicodeScalars.first else { return .other }
            if s.properties.isIdeographic { return .han }
            if s.isASCII {
                if (65...90).contains(s.value) || (97...122).contains(s.value) { return .latin }
                if (48...57).contains(s.value) { return .digit }
            }
            return .other
        }

        private static func scriptBoundaryVariants(_ raw: String) -> [String] {
            guard (2...24).contains(raw.count), !raw.contains("  "),
                  raw.first != " ", raw.last != " " else { return [] }
            let chars = Array(raw)
            var compact: [Character] = []
            var compactClasses: [ScriptClass] = []
            for ch in chars {
                if ch == " " { continue }
                let cls = scriptClass(ch)
                guard cls != .other else { return [] }
                compact.append(ch)
                compactClasses.append(cls)
            }
            guard (2...20).contains(compact.count) else { return [] }

            // Collect script-change boundaries (Han<->Latin, Han<->Digit, Latin<->Digit)
            // plus Han-after-"一" where Vision commonly drops spaces at 1x/small scale.
            var toggleIndices: [Int] = []
            for i in 1..<compact.count {
                if compactClasses[i - 1] != compactClasses[i]
                    || (compact[i - 1] == "一" && compactClasses[i] == .han)
                {
                    toggleIndices.append(i)
                }
            }
            guard !toggleIndices.isEmpty, toggleIndices.count <= 4 else { return [] }

            // Record existing space positions between compact characters (including same-script spaces).
            var baseSpaces = [Bool](repeating: false, count: compact.count)
            var ci = 0
            for ch in chars {
                if ch == " " {
                    if ci < compact.count { baseSpaces[ci] = true }
                } else {
                    ci += 1
                }
            }

            let combos = 1 << toggleIndices.count
            var variants: [String] = []
            variants.reserveCapacity(combos)
            var seen: Set<String> = []
            for mask in 0..<combos {
                var sp = baseSpaces
                for (bit, boundary) in toggleIndices.enumerated() {
                    sp[boundary] = (mask & (1 << bit)) != 0
                }
                var out = ""
                out.reserveCapacity(compact.count + 4)
                for i in compact.indices {
                    if i > 0 && sp[i] { out.append(" ") }
                    out.append(compact[i])
                }
                if seen.insert(out).inserted {
                    variants.append(out)
                }
            }
            return variants.count > 1 ? variants : []
        }

        private struct MonoPatch {
            let width: Int
            let height: Int
            let values: [Float] // normalized [0, 1] contrast
            var separateDigits = false
        }

        private static func extractInkPatch(from pixels: RGBABuffer, box: CGRect, numericTail: Bool) -> MonoPatch? {
            guard !box.isEmpty, pixels.area.contains(box),
                  let bg = pixels.canvasLuma,
                  let b = NativeWeChatOCRSensor.localPixelBounds(for: box, in: pixels) else { return nil }
            let left = max(0, b.left - 6)
            let top = max(0, b.top - 4)
            let right = min(pixels.width - 1, b.right + 6)
            let bottom = min(pixels.height - 1, b.bottom + 4)
            guard right > left, bottom > top, right - left <= 720, bottom - top <= 112 else { return nil }

            var peak = 0
            for y in top...bottom {
                for x in left...right {
                    let i = 4 * (y * pixels.width + x)
                    let g = Int(pixels.bytes[i + 1])
                    let d = abs(g - bg)
                    if d > 12 {
                        guard abs(Int(pixels.bytes[i]) - g) < 16,
                              abs(Int(pixels.bytes[i + 2]) - g) < 16 else { return nil }
                    }
                    if d > peak { peak = d }
                }
            }
            guard peak >= 18 else { return nil }

            // With a two-tone label a single threshold relative to the
            // brightest letter would crop the faint digits at both edges.
            let floor = 5
            let inkCut = numericTail ? floor : max(floor, peak / 8)
            var x0 = right, x1 = left, y0 = bottom, y1 = top
            for y in top...bottom {
                for x in left...right {
                    let g = Int(pixels.bytes[4 * (y * pixels.width + x) + 1])
                    if abs(g - bg) > inkCut {
                        x0 = min(x0, x); x1 = max(x1, x)
                        y0 = min(y0, y); y1 = max(y1, y)
                    }
                }
            }
            // Reject ink touching the search border (clipped or merged with another object).
            guard x0 > left, x1 < right, y0 > top, y1 < bottom else { return nil }
            let w = x1 - x0 + 1, h = y1 - y0 + 1
            guard (7...64).contains(h), (8...700).contains(w) else { return nil }

            let invPeak = 1.0 / Float(peak)
            var vals = [Float](repeating: 0, count: w * h)
            for y in 0..<h {
                for x in 0..<w {
                    let g = Int(pixels.bytes[4 * ((y0 + y) * pixels.width + (x0 + x)) + 1])
                    vals[y * w + x] = min(1.0, Float(abs(g - bg)) * invPeak)
                }
            }
            // Small numbers at the end of a label can be much dimmer than
            // the letters. Equalize only a spatially separate, legible run
            // at the right edge. Full-line glyph and spacing checks below
            // still have to agree, with the same confidence thresholds.
            var split = false
            if numericTail && peak >= 34 {
                var maxima = [Float](repeating: 0, count: w)
                for idx in vals.indices { maxima[idx % w] = max(maxima[idx % w], vals[idx]) }
                // Skip at most two antialiased edge columns. Require an
                // actual blank column before equalizing the number.
                let blank = (Float(floor) + 0.5) * invPeak
                if let end = maxima.lastIndex(where: { $0 >= 0.55 }), end >= w / 3,
                   let gap = maxima[(end + 1)...].firstIndex(where: { $0 < blank }), gap - end <= 3,
                   let start = maxima[gap...].firstIndex(where: { $0 > blank }),
                   w - start >= max(3, h / 4), w - start <= h * 2,
                   let faint = maxima[start...].max(), faint <= 0.45, faint * Float(peak) >= 12 {
                    split = true
                    for y in 0..<h {
                        for x in start..<w { vals[y * w + x] /= faint }
                    }
                }
            }
            return MonoPatch(width: w, height: h, values: vals, separateDigits: split)
        }

        private static func renderCandidatePatch(
            _ text: String, separateDigits: Bool, originX: CGFloat,
            pointSize: CGFloat,
            scale: CGFloat,
            weight: NSFont.Weight,
            targetW: Int,
            targetH: Int
        ) -> MonoPatch? {
            let font = NSFont.systemFont(ofSize: pointSize, weight: weight)
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
            // A change of color can split the number into a second text
            // run, with no automatic inter-script tracking across the gap.
            let boundary = separateDigits ? text.lastIndex(where: { !$0.isNumber && $0 != " " }).map { text.index(after: $0) } : nil
            let head = String(text[..<(boundary ?? text.endIndex)]) as NSString
            let tail = String(text[(boundary ?? text.endIndex)...]) as NSString
            let measured = head.size(withAttributes: attrs)
            let estW = (measured.width + tail.size(withAttributes: attrs).width) * scale
            let estH = measured.height * scale
            let widthTol = max(3.5, CGFloat(targetH) * 0.25)
            guard abs(estW - CGFloat(targetW)) <= widthTol,
                  estH >= CGFloat(targetH) * 0.8, estH <= CGFloat(targetH) * 2.4 else { return nil }

            let bufW = max(targetW + 32, Int(ceil(estW)) + 32)
            let bufH = max(targetH + 32, Int(ceil(estH)) + 32)
            guard bufW <= 900, bufH <= 200,
                  let ctx = CGContext(
                    data: nil, width: bufW, height: bufH, bitsPerComponent: 8, bytesPerRow: bufW * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                  ),
                  let base = ctx.data?.assumingMemoryBound(to: UInt8.self)
            else { return nil }

            ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: bufW, height: bufH))
            ctx.saveGState()
            ctx.scaleBy(x: scale, y: scale)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            head.draw(at: NSPoint(x: originX / scale, y: 12 / scale), withAttributes: attrs)
            if tail.length > 0 {
                tail.draw(at: NSPoint(x: originX / scale + measured.width, y: 12 / scale), withAttributes: attrs)
            }
            NSGraphicsContext.restoreGraphicsState()
            ctx.restoreGState()

            let px = UnsafeBufferPointer(start: base, count: bufW * bufH * 4)
            defer { withExtendedLifetime(ctx) {} }
            var peak = 0
            for i in 0..<(bufW * bufH) {
                let g = Int(px[i * 4 + 1])
                if g > peak { peak = g }
            }
            guard peak >= 40 else { return nil }
            let cut = max(5, peak / 8)
            var x0 = bufW, x1 = 0, y0 = bufH, y1 = 0
            for y in 0..<bufH {
                for x in 0..<bufW where Int(px[(y * bufW + x) * 4 + 1]) > cut {
                    x0 = min(x0, x); x1 = max(x1, x)
                    y0 = min(y0, y); y1 = max(y1, y)
                }
            }
            guard x1 >= x0, y1 >= y0 else { return nil }
            let rw = x1 - x0 + 1, rh = y1 - y0 + 1
            let maxWDimDiff = (targetH >= 14 || targetW >= 28) ? 2 : 1
            let maxHDimDiff = targetH >= 14 ? 2 : 1
            guard abs(rw - targetW) <= maxWDimDiff, abs(rh - targetH) <= maxHDimDiff else { return nil }

            let invPeak = 1.0 / Float(peak)
            var vals = [Float](repeating: 0, count: rw * rh)
            for y in 0..<rh {
                for x in 0..<rw {
                    vals[y * rw + x] = min(1.0, Float(px[((y0 + y) * bufW + (x0 + x)) * 4 + 1]) * invPeak)
                }
            }
            return MonoPatch(width: rw, height: rh, values: vals)
        }

        /// Compare observed and candidate normalized contrast patches. Returns both global MSE
        /// and worst local strip MSE (rejecting any single wrong character or non-system font).
        private static func patchMismatch(_ obs: MonoPatch, _ ref: MonoPatch, strips: Int) -> (global: Float, maxStrip: Float) {
            let maxW = max(obs.width, ref.width)
            let maxH = max(obs.height, ref.height)
            let stripCount = max(1, strips)
            var bestGlobal: Float = .infinity
            var bestMaxStrip: Float = .infinity

            for dy in -1...1 {
                for dx in -1...1 {
                    var totalErr: Float = 0
                    var stripErr = [Float](repeating: 0, count: stripCount)
                    var stripCnt = [Int](repeating: 0, count: stripCount)
                    for y in 0..<maxH {
                        let oy = y
                        let ry = y + dy
                        for x in 0..<maxW {
                            let ox = x
                            let rx = x + dx
                            let ov: Float = (ox >= 0 && ox < obs.width && oy >= 0 && oy < obs.height)
                                ? obs.values[oy * obs.width + ox] : 0
                            let rv: Float = (rx >= 0 && rx < ref.width && ry >= 0 && ry < ref.height)
                                ? ref.values[ry * ref.width + rx] : 0
                            let diff = ov - rv
                            let sq = diff * diff
                            totalErr += sq
                            let s = min(stripCount - 1, (x * stripCount) / max(1, maxW))
                            stripErr[s] += sq
                            stripCnt[s] += 1
                        }
                    }
                    let gMSE = totalErr / Float(max(1, maxW * maxH))
                    var worst: Float = 0
                    for s in 0..<stripCount where stripCnt[s] > 0 {
                        worst = max(worst, stripErr[s] / Float(stripCnt[s]))
                    }
                    if gMSE < bestGlobal {
                        bestGlobal = gMSE
                        bestMaxStrip = worst
                    }
                }
            }
            return (bestGlobal, bestMaxStrip)
        }

        static func confirm(_ observed: String, at box: CGRect, in pixels: RGBABuffer) -> String {
            guard !Task.isCancelled else { return observed }
            let variants = scriptBoundaryVariants(observed)
            guard variants.count > 1,
                  NativeWeChatOCRSensor.normalizeGroupSenderLabel(observed) == observed,
                  let obsPatch = extractInkPatch(from: pixels, box: box, numericTail:
                    observed.range(of: #"\p{Han} ?[0-9]{1,2}$"#, options: .regularExpression) != nil)
            else { return observed }

            let compactCount = observed.filter { $0 != " " }.count
            // Estimate physical font size from width (invariant to ascenders/descenders/line-leading).
            let refSample = (observed as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 32)])
            guard refSample.width > 0, refSample.width.isFinite else { return observed }
            let approxPxFont = 32.0 * Double(obsPatch.width + 2) / Double(refSample.width)

            var scores: [String: (global: Float, maxStrip: Float)] = [:]
            let scales: [CGFloat] = obsPatch.height <= 16 ? [1.0, 2.0] : [2.0, 1.0]
            let weights: [NSFont.Weight] = [.regular, .medium]
            // A dim suffix may be drawn as a separate run or colored
            // inside a single attributed string, with different kerning.
            let layouts = obsPatch.separateDigits ? [true, false] : [false]

            for variant in variants {
                if Task.isCancelled { return observed }
                let vWidth = (variant as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 32)]).width
                let varPxFont = vWidth > 0 ? (32.0 * Double(obsPatch.width + 2) / Double(vWidth)) : approxPxFont
                var bestForVariant: (global: Float, maxStrip: Float) = (.infinity, .infinity)
                for scale in scales {
                    // A half-pixel origin changes the rendered edges of
                    // small 1x labels. Compare both phases, without resampling.
                    let origins: [CGFloat] = obsPatch.separateDigits && scale == 1 && obsPatch.height <= 16
                        ? [12, 12.5] : [12]
                    let basePt = Int(round(varPxFont / Double(scale)))
                    // Wide badges, clipped glyphs or OCR omissions can make
                    // a scale impossible. Never construct an inverted range.
                    guard (5...50).contains(basePt) else { continue }
                    let ptRange = max(7, basePt - 2)...min(48, basePt + 2)
                    for pt in ptRange {
                        for weight in weights {
                            for separate in layouts {
                                for origin in origins {
                                    guard let refPatch = renderCandidatePatch(
                                        variant, separateDigits: separate, originX: origin,
                                        pointSize: CGFloat(pt), scale: scale, weight: weight,
                                        targetW: obsPatch.width, targetH: obsPatch.height
                                    ) else { continue }
                                    let err = patchMismatch(obsPatch, refPatch, strips: compactCount)
                                    if err.global < bestForVariant.global {
                                        bestForVariant = err
                                    }
                                }
                            }
                        }
                    }
                }
                scores[variant] = bestForVariant
            }

            let ranked = scores.sorted { $0.value.global < $1.value.global }
            guard let top = ranked.first, top.key != observed else { return observed }
            let topErr = top.value
            // Require tight global AND per-character-strip pixel agreement.
            let maxGlobal: Float = obsPatch.height <= 12 ? 0.045 : 0.032
            let maxStrip: Float = obsPatch.height <= 12 ? 0.070 : 0.055
            guard topErr.global <= maxGlobal, topErr.maxStrip <= maxStrip else { return observed }
            let obsErr = scores[observed]?.global ?? .infinity
            guard obsErr > topErr.global * 1.75, obsErr - topErr.global >= 0.014 else { return observed }
            if ranked.count > 1 {
                let runnerUp = ranked[1]
                if runnerUp.key != observed && runnerUp.value.global < topErr.global * 1.35 {
                    return observed
                }
            }
            return top.key
        }
    }
}
