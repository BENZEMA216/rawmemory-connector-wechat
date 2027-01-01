import CoreGraphics
import Foundation

/// One reason per rejected frame. These fixed counter names are the only
/// information about rejected titles that goes into the health report.
enum HeaderMiss: String, CaseIterable {
    case blank, truncated, symbol, layout, unreadable, disagreement, punctuation

    var sawText: Bool {
        switch self {
        case .blank, .truncated, .unreadable: return false
        default: return true
        }
    }
}

extension NativeWeChatOCRSensor {
    struct ChatHeader {
        let label: String
        /// Bottom-left Vision coordinates, excluding the divider.
        let bodyTop: Double
        /// Pixel evidence can restore a separator for local use. It cannot
        /// extend a permission by itself.
        let inferredSeparator: Bool
    }

    /// The capture is always requested at 2x. The title stays the same height in points even when
    /// a window is stretched across the display. A missing divider leaves an untrusted gap.
    private func headerBounds(_ image: CGImage, paneLeft: Double) -> (titleEnd: Int, bodyStart: Int) {
        let fallback = (112, 136)
        let width = 160, height = min(196, image.height)
        guard image.height >= 320, image.width >= 320, height >= 150,
              let strip = image.cropping(to: CGRect(x: 0, y: 0, width: image.width, height: height)),
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let pixels = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return fallback }
        ctx.interpolationQuality = .medium
        ctx.draw(strip, in: CGRect(x: 0, y: 0, width: width, height: height))
        let start = max(0, Int((paneLeft + 0.03) * Double(width))), end = width - 4
        let span = end - start
        guard span >= 16 else { return fallback }
        // A full-width change in luminance can be a faint 1px hairline in light/dark mode or a solid bar.
        // Compare three pixels apart across the pane to ignore shorter text and icon edges.
        let maxRow = min(184, height - 4)
        var subtleHit: Int?
        for row in 72...maxRow {
            var strongHits = 0
            var subtleHits = 0
            var lumSum = 0
            var lumSqSum = 0
            for col in start..<end {
                let offset = row * width + col
                let cur = Int(pixels[offset])
                let diff = abs(cur - Int(pixels[offset - 3 * width]))
                if diff >= 5 { strongHits += 1 }
                if diff >= 3 { subtleHits += 1 }
                lumSum += cur
                lumSqSum += cur * cur
            }
            if strongHits * 10 >= span * 9 {
                return (max(72, row - 2), row + 4)
            }
            if subtleHit == nil && subtleHits * 100 >= span * 92 {
                let mean = Double(lumSum) / Double(span)
                let variance = max(0.0, Double(lumSqSum) / Double(span) - mean * mean)
                if variance <= 25.0 {
                    subtleHit = row
                }
            }
        }
        if let row = subtleHit {
            return (max(72, row - 2), row + 4)
        }
        return fallback
    }

    private struct HeaderInkProfile {
        let gray: [UInt8]
        let maxX: Int
        let columnHasInk: [Bool]
        let bgGray: UInt8
    }

    private func inspectHeaderInk(_ cropped: CGImage) -> HeaderInkProfile? {
        let w = cropped.width
        let h = cropped.height
        guard w > 0, h > 4 else { return nil }
        var gray = [UInt8](repeating: 0, count: w * h)
        guard let ctx = CGContext(
            data: &gray, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: w, height: h))

        var samples: [UInt8] = []
        samples.reserveCapacity(64)
        for gy in 0..<4 {
            let py = max(1, min(h - 2, (h * (gy * 2 + 1)) / 8))
            for gx in 0..<16 {
                let px = max(0, min(w - 1, (w * (gx * 2 + 1)) / 32))
                samples.append(gray[py * w + px])
            }
        }
        samples.sort()
        let bgGray = samples[samples.count / 2]
        let bgInt = Int(bgGray)

        var columnHasInk = [Bool](repeating: false, count: w)
        var maxX = -1
        for x in 0..<w {
            for y in 2..<(h - 2) {
                if abs(Int(gray[y * w + x]) - bgInt) >= 14 {
                    columnHasInk[x] = true
                    maxX = x
                    break
                }
            }
        }
        guard maxX >= 0 else { return nil }
        return HeaderInkProfile(gray: gray, maxX: maxX, columnHasInk: columnHasInk, bgGray: bgGray)
    }

    private func headerTiles(width: Int, ink: HeaderInkProfile) -> [Range<Int>] {
        guard width > 1280 else { return [0..<width] }
        // Keep every connected run of title ink in a single read. Overlapping
        // OCR boxes can represent different pieces of one name, so deduplicating
        // them by box area can silently remove an entire suffix. A sparse header
        // can still be split, but only through a wide band of empty columns.
        var tiles: [Range<Int>] = []
        var start = 0
        while start <= ink.maxX {
            var end = min(width, start + 1200)
            while end < width {
                let gap = (end - 80)..<min(width, end + 80)
                guard let next = ink.columnHasInk[gap].lastIndex(of: true) else { break }
                end = min(width, next + 81)
            }
            tiles.append(start..<end)
            guard end < width, let nextInk = ink.columnHasInk[end...].firstIndex(of: true) else { break }
            start = max(end, nextInk - 80)
        }
        return tiles
    }

    func upscaleAndPadTile(_ tile: CGImage, bgGray: UInt8, padX: Int, padY: Int) -> CGImage? {
        let sw = tile.width * 2
        let sh = tile.height * 2
        let nw = sw + padX * 2
        let nh = sh + padY * 2
        guard let ctx = CGContext(
            data: nil, width: nw, height: nh, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        let bg = CGFloat(bgGray) / 255.0
        ctx.interpolationQuality = .high
        ctx.setFillColor(red: bg, green: bg, blue: bg, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: nw, height: nh))
        ctx.draw(tile, in: CGRect(x: padX, y: padY, width: sw, height: sh))
        return ctx.makeImage()
    }

    private func runHeaderTiles(
        _ cropped: CGImage,
        tiles: [Range<Int>],
        bgGray: UInt8,
        upscalePad: Bool
    ) throws -> [ObsItem] {
        let totalW = Double(cropped.width)
        let totalH = Double(cropped.height)
        let padX = 40
        let padY = 60
        var merged: [ObsItem] = []

        for range in tiles {
            guard !isPaused(), !Task.isCancelled else { return [] }
            let tileRect = CGRect(x: range.lowerBound, y: 0, width: range.count, height: cropped.height)
            guard let tileImg = cropped.cropping(to: tileRect) else { return [] }
            let input: CGImage
            if upscalePad {
                guard let padded = upscaleAndPadTile(tileImg, bgGray: bgGray, padX: padX, padY: padY) else { return [] }
                input = padded
            } else {
                input = tileImg
            }
            let rawObs = try runVisionOCR(on: input, probeGreen: false)
            // Do not authorize just the first tile if a separate ink region
            // couldn't be read. A padded retry must cover the same regions.
            if tiles.count > 1 && rawObs.isEmpty { return [] }
            let tileW = Double(range.count)
            for ob in rawObs {
                let localX: Double
                let localW: Double
                let localY: Double
                let localH: Double
                if upscalePad {
                    let outW = tileW * 2.0 + Double(padX * 2)
                    let outH = totalH * 2.0 + Double(padY * 2)
                    localX = (ob.x * outW - Double(padX)) / (tileW * 2.0)
                    localW = (ob.w * outW) / (tileW * 2.0)
                    localY = (ob.y * outH - Double(padY)) / (totalH * 2.0)
                    localH = (ob.h * outH) / (totalH * 2.0)
                } else {
                    localX = ob.x
                    localW = ob.w
                    localY = ob.y
                    localH = ob.h
                }
                let mappedX = (Double(range.lowerBound) + localX * tileW) / totalW
                let mappedW = (localW * tileW) / totalW
                let candidate = ObsItem(
                    text: ob.text,
                    x: mappedX,
                    y: localY,
                    w: mappedW,
                    h: localH,
                    confidence: ob.confidence,
                    isGreen: false
                )
                merged.append(candidate)
            }
        }
        return merged
    }

    private static func extractedTrailingMemberCount(_ text: String) -> String? {
        guard let range = text.range(of: #"[（(]\s*(\d{1,5})\s*[）)]$"#, options: .regularExpression) else { return nil }
        return String(text[range].unicodeScalars.filter { CharacterSet.decimalDigits.contains($0) })
    }

    /// In detached windows Vision sometimes joins a window button to the first
    /// word. Move the left crop only after verifying three aligned, regularly
    /// spaced macOS buttons. Never strip dots from recognized title text.
    private func windowButtonEnd(_ image: CGImage) -> Double {
        guard image.width >= 180, image.height >= 96,
              let band = image.cropping(to: CGRect(x: 0, y: 0, width: 180, height: 96)),
              let pixels = RGBABuffer(cgImage: band) else { return 0 }
        for y in stride(from: 20, through: 76, by: 4) {
            var spans = Array(repeating: [Int](), count: 3)
            for x in 6..<pixels.width {
                let i = 4 * (y * pixels.width + x)
                let r = pixels.bytes[i], g = pixels.bytes[i + 1], b = pixels.bytes[i + 2]
                if r > 190 && g < 145 && b < 145 { spans[0].append(x) }
                if r > 190 && g >= 145 && b < 120 { spans[1].append(x) }
                if r < 130 && g > 145 && b < 135 { spans[2].append(x) }
            }
            guard spans.allSatisfy({ span in
                guard let first = span.first, let last = span.last else { return false }
                return (18...28).contains(span.count) && last - first <= 28
            }) else { continue }
            let x = spans.map { $0[$0.count / 2] }
            guard x[0] < 62, (32...48).contains(x[1] - x[0]),
                  abs((x[1] - x[0]) - (x[2] - x[1])) <= 3 else { continue }
            return Double(x[2] + 15)
        }
        return 0
    }

    /// Use one title observation for both surface classification and session routing.
    func readChatHeader(_ image: CGImage, paneLeft: Double) throws -> ChatHeader? {
        try inspectChatHeader(image, paneLeft: paneLeft).header
    }

    /// Distinguish empty crops and rejected text without logging either title or image.
    func inspectChatHeader(_ image: CGImage, paneLeft: Double) throws -> (header: ChatHeader?, sawText: Bool) {
        let result = try diagnoseChatHeader(image, paneLeft: paneLeft)
        return (result.header, result.miss?.sawText ?? true)
    }

    func diagnoseChatHeader(_ image: CGImage, paneLeft: Double) throws -> (header: ChatHeader?, miss: HeaderMiss?) {
        let bounds = headerBounds(image, paneLeft: paneLeft)
        let sidebarless = paneLeft <= 0.03
        let cropX = max(ceil(Double(image.width) * paneLeft), sidebarless ? windowButtonEnd(image) : 0)
        let paneW = floor(Double(image.width) - cropX)
        let rightReserve = min(paneW * 0.24, max(88.0, paneW * 0.10))
        let cropW = floor(paneW - rightReserve)
        guard cropW >= 64, bounds.titleEnd >= 40 else { return (nil, .blank) }
        let rect = CGRect(x: cropX, y: 0, width: paneW, height: CGFloat(bounds.titleEnd))
        guard let pane = image.cropping(to: rect),
              let cropped = Self.excludingHeaderControls(pane, cropWidth: Int(cropW)),
              let ink = inspectHeaderInk(cropped) else { return (nil, .blank) }
        guard !Self.hasTitleEllipsis(gray: ink.gray, ink: ink.columnHasInk, background: ink.bgGray)
        else { return (nil, .truncated) }
        guard !Self.hasUnresolvedHeaderSymbol(cropped, ink: ink.columnHasInk) else { return (nil, .symbol) }
        let tiles = headerTiles(width: cropped.width, ink: ink)
        let bodyTop = 1 - Double(bounds.bodyStart) / Double(image.height)

        let marks = HeaderPunctuation(gray: ink.gray, background: ink.bgGray, width: cropped.width)
        func accepted(_ label: String, corroborating other: String? = nil) throws -> (ChatHeader?, HeaderMiss?) {
            guard let verified = try checkingPunctuation(label, image: cropped, marks: marks) else { return (nil, .punctuation) }
            let key = ChatAmbientPolicy.canonicalSessionKey(for: verified)
            if let other, other != label {
                // At different scales the same diagonal can look like
                // a letter or disappear. Test both reads against the ink.
                guard let checked = try checkingPunctuation(other, image: cropped, marks: marks),
                      ChatAmbientPolicy.canonicalSessionKey(for: checked) == key else { return (nil, .disagreement) }
            }
            let inferred = verified != label || verified.contains("\\") ||
                verified.contains(where: ChatAmbientPolicy.middleDots.contains)
            return (ChatHeader(label: verified, bodyTop: bodyTop, inferredSeparator: inferred), nil)
        }

        func evaluate(_ obs: [ObsItem], minLongConfidence: Float) -> String? {
            Self.extractHeaderGroup(
                from: obs,
                paneLeft: 0,
                paneWidth: 1,
                maxStartRelX: 0.30,
                cropWidthPx: cropW,
                cropHeightPx: Double(bounds.titleEnd),
                sidebarless: sidebarless,
                checkLeftClip: !sidebarless,
                minLongConfidence: minLongConfidence
            )
        }

        let obs1 = try runHeaderTiles(cropped, tiles: tiles, bgGray: ink.bgGray, upscalePad: false)
        if let label = evaluate(obs1, minLongConfidence: 0.35) {
            return try accepted(label)
        }

        if !isPaused(), !Task.isCancelled, tiles.count == 1, obs1.count == 1, let item = obs1.first,
           let name = marks.confirmedShortLatin(item) {
            return (ChatHeader(label: name, bodyTop: bodyTop, inferredSeparator: true), nil)
        }

        // On an ultrawide strip Vision can return no boxes at all for a
        // two-character title. Require pixel evidence for the entire name.
        if tiles.count == 1, obs1.count <= 1, (obs1.first?.text.count ?? 0) <= 5,
           let name = try readShortDottedPair(cropped, readings: obs1, background: ink.bgGray, marks: marks) {
            return (ChatHeader(label: name, bodyTop: bodyTop, inferredSeparator: true), nil)
        }

        // Only retry on a padded 2x crop when native OCR returned empty despite visible ink or hit
        // Vision's 0.30 discrete confidence bucket on an otherwise structurally valid header.
        let lowConf1 = obs1.isEmpty ? nil : evaluate(obs1, minLongConfidence: 0.30)
        let onlyControls = obs1.allSatisfy {
            Self.isSupportedHeaderAffordance($0, relX: $0.x, relW: $0.w, sidebarless: sidebarless)
        }
        guard !isPaused(), !Task.isCancelled, onlyControls || lowConf1 != nil else { return (nil, .layout) }

        let obs2 = try runHeaderTiles(cropped, tiles: tiles, bgGray: ink.bgGray, upscalePad: true)
        if lowConf1 == nil, let label = evaluate(obs2, minLongConfidence: 0.35) {
            return try accepted(label)
        }
        if let c1 = lowConf1,
           let c2 = evaluate(obs2, minLongConfidence: 0.30),
           ChatAmbientPolicy.isPlausibleChatTitle(c1),
           ChatAmbientPolicy.isPlausibleChatTitle(c2),
           Self.extractedTrailingMemberCount(c1) == Self.extractedTrailingMemberCount(c2)
        {
            return try accepted(c1, corroborating: c2)
        }
        return (nil, obs1.isEmpty && obs2.isEmpty ? .unreadable : .disagreement)
    }

    private static let inlineHeaderIconScalars = Set("🔔🔕📌□▢◯⊕⊗⊞⊡≡⋮▸▾◂▴".unicodeScalars)
    private static let farRightHeaderControlScalars = Set("🔔🔕📌□▢◯⊕⊗⊞⊡≡⋮⋯▸▾◂▴×✕·…•。◦—-+|.".unicodeScalars)
    private static let trafficLightDotScalars = Set("•●○◦·.".unicodeScalars)

    private static func isSupportedHeaderAffordance(
        _ item: ObsItem,
        relX: Double,
        relW: Double,
        sidebarless: Bool
    ) -> Bool {
        let trimmed = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let scalars = trimmed.unicodeScalars.filter { !$0.properties.isWhitespace }
        guard !scalars.isEmpty else { return false }
        for s in scalars {
            if CharacterSet.alphanumerics.contains(s) { return false }
            if (0x3400...0x9FFF).contains(s.value) || (0xF900...0xFAFF).contains(s.value)
                || (0x20000...0x2FA1F).contains(s.value)
            {
                return false
            }
        }
        if scalars.allSatisfy({ inlineHeaderIconScalars.contains($0) }) {
            return true
        }
        if relX >= 0.72 && relW <= 0.12 && scalars.allSatisfy({ farRightHeaderControlScalars.contains($0) }) {
            return true
        }
        if sidebarless && relX <= 0.12 && relW <= 0.14 && item.confidence <= 0.35
            && scalars.allSatisfy({ trafficLightDotScalars.contains($0) })
        {
            return true
        }
        return false
    }

    private static func hasTrailingTruncationMarker(_ text: String) -> Bool {
        var stem = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let countRange = stem.range(of: #"\s*[（(]\s*\d{1,5}\s*[）)]$"#, options: .regularExpression) {
            stem.removeSubrange(countRange)
            stem = stem.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let last = stem.last else { return false }
        return last == "." || last == "…" || last == "⋯" || last == "。" || last == "·" || last == "•"
    }

    /// Never fall through to a lower row after rejecting a title or one of its suffixes.
    static func leftHeaderGroup(
        from observations: [ObsItem], paneLeft: Double, paneWidth: Double, maxStartRelX: Double
    ) -> String? {
        extractHeaderGroup(
            from: observations,
            paneLeft: paneLeft,
            paneWidth: paneWidth,
            maxStartRelX: maxStartRelX,
            cropWidthPx: nil,
            cropHeightPx: nil,
            sidebarless: false,
            checkLeftClip: false,
            minLongConfidence: 0.35
        )
    }

    private static func extractHeaderGroup(
        from observations: [ObsItem],
        paneLeft: Double,
        paneWidth: Double,
        maxStartRelX: Double,
        cropWidthPx: Double?,
        cropHeightPx: Double?,
        sidebarless: Bool,
        checkLeftClip: Bool,
        minLongConfidence: Float
    ) -> String? {
        let candidates = observations.filter { item in
            guard item.x >= paneLeft && item.x < paneLeft + paneWidth else { return false }
            let relX = (item.x - paneLeft) / paneWidth
            let relW = item.w / paneWidth
            return !isSupportedHeaderAffordance(item, relX: relX, relW: relW, sidebarless: sidebarless)
        }
        func middle(_ item: ObsItem) -> Double { item.y + 0.5 * item.h }
        guard let top = candidates.max(by: { middle($0) < middle($1) }) else { return nil }
        let row = candidates.filter {
            let tolerance = max(0.005, 0.75 * max($0.h, top.h))
            return middle(top) - middle($0) <= tolerance
        }.sorted { $0.x < $1.x }
        // A clipped name or a second group could turn an unapproved room into an approved prefix.
        guard let first = row.first, (first.x - paneLeft) / paneWidth <= maxStartRelX,
              row.allSatisfy({ ($0.x + $0.w - paneLeft) / paneWidth < 0.96 }) else { return nil }
        if checkLeftClip, let cropW = cropWidthPx, (first.x - paneLeft) * cropW < 4.0 {
            return nil
        }

        var right = first.x
        var joined = ""
        for (idx, item) in row.enumerated() {
            guard let cleaned = item.cleaned(header: true, minLongConfidence: minLongConfidence) else { return nil }
            let isCount = ObsItem.isMemberCountFragment(cleaned.text)
            if !isCount && hasTrailingTruncationMarker(cleaned.text) { return nil }
            let gap = idx == 0 ? 0.0 : (item.x - right)
            if idx > 0 {
                let isLast = idx == row.count - 1
                let isTrailingMemberCount = isLast
                    && !joined.isEmpty
                    && isCount
                    && extractedTrailingMemberCount(joined) == nil
                let maxNonCountGap: Double
                let maxDetachedCountGap: Double
                if let cropW = cropWidthPx, let cropH = cropHeightPx, cropW > 0 {
                    let hPx = max(first.h, item.h) * cropH
                    maxNonCountGap = min(0.06 * paneWidth, max(0.012 * paneWidth, (hPx * 2.0) / cropW))
                    maxDetachedCountGap = min(0.24 * paneWidth, max(0.04 * paneWidth, (hPx * 5.0) / cropW))
                } else {
                    maxNonCountGap = 0.06 * paneWidth
                    maxDetachedCountGap = 0.22 * paneWidth
                }
                let allowedGap = isTrailingMemberCount ? maxDetachedCountGap : maxNonCountGap
                if gap > allowedGap { return nil }
            }
            let piece: String
            if isCount, let digits = extractedTrailingMemberCount(cleaned.text) {
                piece = "(\(digits))"
            } else {
                piece = cleaned.text
            }
            if joined.isEmpty {
                joined = piece
            } else if gap <= 0.008 * paneWidth,
                      let lastScalar = joined.unicodeScalars.last,
                      let firstScalar = piece.unicodeScalars.first,
                      isCJKOrCJKPunctuation(lastScalar) && isCJKOrCJKPunctuation(firstScalar)
            {
                joined += piece
            } else {
                joined += " " + piece
            }
            right = max(right, item.x + item.w)
        }
        guard !joined.isEmpty, !hasTrailingTruncationMarker(joined) else { return nil }
        if let range = joined.range(of: #"\s*[（(]\s*(\d{1,5})\s*[）)]$"#, options: .regularExpression),
           let digits = extractedTrailingMemberCount(joined)
        {
            joined.replaceSubrange(range, with: " (\(digits))")
        }
        return joined
    }
}
