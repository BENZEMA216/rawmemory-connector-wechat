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
        enum Evidence { case direct, separator, pictograph }
        let evidence: Evidence
        var inferredSeparator: Bool { evidence == .separator }

        // A caption can corroborate an uncertain separator. A recovered
        // pictograph always stays local, even on a named detached window.
        func requiresLocalCapture(hasCaption: Bool) -> Bool {
            evidence == .pictograph || (inferredSeparator && !hasCaption)
        }
    }

    /// The capture is always requested at 2x. The title stays the same height in points even when
    /// a window is stretched across the display. A missing divider leaves an untrusted gap.
    func headerBounds(_ image: CGImage, paneLeft: Double) -> (titleEnd: Int, bodyStart: Int) {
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
        for row in 60...maxRow {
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
            if row < 72 {
                // A 1x image may put the separator at 67px. Only shift the
                // message boundary if the controls confirm the smaller scale.
                let x = max(0, ceil(Double(image.width) * paneLeft))
                if strongHits * 100 >= span * 95,
                   let compact = image.cropping(to: CGRect(x: x, y: 0, width: Double(image.width) - x,
                                                           height: Double(row - 2))),
                   Self.hasCompactToolbar(compact) {
                    return (row - 2, row + 4)
                }
                continue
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
        let dividerWidth: Int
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
        // A Retina sidebar rule can occupy the first 1–3 columns. Do not
        // move the OCR crop, which changes Vision's sampling. Ignore only a
        // solid, full-height line followed by at least four clear columns.
        let rule = (0..<min(w, 4)).prefix { x in
            let top = Int(gray[2 * w + x])
            // A dim divider may just reach the RGB edge threshold on one
            // channel without triggering the grayscale text threshold.
            return abs(top - bgInt) >= 6 && (2..<(h - 2)).allSatisfy { y in
                abs(Int(gray[y * w + x]) - top) <= 3
            }
        }.count
        let isolated = rule < 4 && w >= rule + 4 && !columnHasInk.dropFirst(rule).prefix(4).contains(true)
        let dividerWidth = isolated ? rule : 0
        guard maxX >= dividerWidth else { return nil }
        for x in 0..<dividerWidth { columnHasInk[x] = false }
        return HeaderInkProfile(gray: gray, maxX: maxX, columnHasInk: columnHasInk,
                                bgGray: bgGray, dividerWidth: dividerWidth)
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
        upscalePad: Bool,
        clearLeftMargin: Bool = false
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
                let rawMappedX = (Double(range.lowerBound) + localX * tileW) / totalW
                let rawMappedW = (localW * tileW) / totalW
                let clampSubpixelLeft = !upscalePad && clearLeftMargin && range.lowerBound == 0
                    && rawMappedX < 0.0 && rawMappedX * totalW >= -1.0
                let mappedX = clampSubpixelLeft ? 0.0 : rawMappedX
                let mappedW = clampSubpixelLeft ? max(0.0, rawMappedW + rawMappedX) : rawMappedW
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

    func diagnoseChatHeader(_ image: CGImage, paneLeft: Double, policy: ChatAmbientPolicy? = nil,
                            nativeTitle: String? = nil) throws -> (header: ChatHeader?, miss: HeaderMiss?) {
        let bounds = headerBounds(image, paneLeft: paneLeft)
        let sidebarless = paneLeft <= 0.03
        let cropX = max(ceil(Double(image.width) * paneLeft), sidebarless ? windowButtonEnd(image) : 0)
        let paneW = floor(Double(image.width) - cropX)
        let rightReserve = min(paneW * 0.24, max(88.0, paneW * 0.10))
        let cropW = floor(paneW - rightReserve)
        guard cropW >= 64, bounds.titleEnd >= 40 else { return (nil, .blank) }
        let rect = CGRect(x: cropX, y: 0, width: paneW, height: CGFloat(bounds.titleEnd))
        guard let rawPane = image.cropping(to: rect) else { return (nil, .blank) }
        let pane = Self.excludingGroupToolbar(rawPane)
        guard let cropped = Self.excludingHeaderControls(pane, cropWidth: Int(cropW)),
              let ink = inspectHeaderInk(cropped) else { return (nil, .blank) }
        guard !Self.hasTitleEllipsis(gray: ink.gray, ink: ink.columnHasInk, background: ink.bgGray)
        else { return (nil, .truncated) }
        let unrecognizedRightReserve = Self.hasUnrecognizedRightReserveInk(
            pane, cropWidth: cropped.width, bgGray: ink.bgGray
        )
        let tiles = headerTiles(width: cropped.width, ink: ink)
        let bodyTop = 1 - Double(bounds.bodyStart) / Double(image.height)
        guard let controls = Self.verifiedHeaderControlColumns(cropped, ink: ink.columnHasInk) else {
            // Near the toolbar a word can start outside the title crop.
            // Matching only the rendered prefix would pick the wrong chat.
            guard let policy, policy.ambientOcrEnabled, !isPaused(), !Task.isCancelled,
                  !unrecognizedRightReserve,
                  let shape = PictographTitle(cropped, dividerWidth: ink.dividerWidth) else { return (nil, .symbol) }
            let known = engine.snapshotKnownSessions()
            var names = Set(known.map(\.name))
            names.formUnion(policy.rawWatchTitles)
            names.formUnion(policy.allowSessions)
            if let nativeTitle { names.insert(ChatAmbientPolicy.displayTitle(nativeTitle)) }
            let readings = try runHeaderTiles(cropped, tiles: tiles, bgGray: ink.bgGray, upscalePad: false)
            guard let label = shape.verified(names, knownIDs: Set(known.map(\.sid)), policy: policy,
                                             readings: readings, cancelled: { self.isPaused() || Task.isCancelled })
            else { return (nil, .symbol) }
            return (ChatHeader(label: label, bodyTop: bodyTop, evidence: .pictograph), nil)
        }
        guard !unrecognizedRightReserve else { return (nil, .layout) }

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
            return (ChatHeader(label: verified, bodyTop: bodyTop, evidence: inferred ? .separator : .direct), nil)
        }

        let leftEdgeHasInk = ink.columnHasInk.prefix(4).contains(true)
        let rightEdgeHasInk = ink.columnHasInk.suffix(6).contains(true)
        func evaluate(_ obs: [ObsItem], minLongConfidence: Float) -> String? {
            guard let label = Self.extractHeaderGroup(
                from: obs,
                paneLeft: 0,
                paneWidth: 1,
                maxStartRelX: 0.30,
                cropWidthPx: cropW,
                cropHeightPx: Double(bounds.titleEnd),
                sidebarless: sidebarless,
                checkLeftClip: !sidebarless,
                leftEdgeHasInk: leftEdgeHasInk,
                rightEdgeHasInk: rightEdgeHasInk,
                minLongConfidence: minLongConfidence
            ) else { return nil }
            guard Self.headerObservationsCoverTitleInk(
                cropped,
                gray: ink.gray,
                columnHasInk: ink.columnHasInk,
                background: ink.bgGray,
                observations: obs,
                sidebarless: sidebarless,
                controls: controls
            ) else { return nil }
            return label
        }

        let obs1 = try runHeaderTiles(
            cropped, tiles: tiles, bgGray: ink.bgGray, upscalePad: false, clearLeftMargin: !leftEdgeHasInk
        )
        if let label = evaluate(obs1, minLongConfidence: 0.35) {
            return try accepted(label)
        }

        if !isPaused(), !Task.isCancelled, tiles.count == 1, obs1.count == 1, let item = obs1.first,
           let name = marks.confirmedShortLatin(item) {
            return (ChatHeader(label: name, bodyTop: bodyTop, evidence: .separator), nil)
        }

        // On an ultrawide strip Vision can return no boxes at all for a
        // two-character title. Require pixel evidence for the entire name.
        if tiles.count == 1, obs1.count <= 1, (obs1.first?.text.count ?? 0) <= 5,
           let name = try readShortDottedPair(cropped, readings: obs1, background: ink.bgGray, marks: marks) {
            return (ChatHeader(label: name, bodyTop: bodyTop, evidence: .separator), nil)
        }

        // Only retry on a padded 2x crop when native OCR returned empty despite visible ink,
        // hit Vision's 0.30 discrete confidence bucket, or dropped leading visible ink on an
        // otherwise structurally valid header. Never accept a padded retry that drops a suffix.
        let lowConf1 = obs1.isEmpty ? nil : evaluate(obs1, minLongConfidence: 0.30)
        let onlyControls = obs1.allSatisfy {
            Self.isSupportedHeaderAffordance($0, relX: $0.x, relW: $0.w, sidebarless: sidebarless)
        }
        let retryLayout = lowConf1 == nil && !onlyControls && Self.shouldRetryPaddedHeader(
            obs1: obs1,
            ink: ink,
            cropW: cropW,
            cropH: Double(bounds.titleEnd),
            sidebarless: sidebarless,
            leftEdgeHasInk: leftEdgeHasInk,
            rightEdgeHasInk: rightEdgeHasInk
        )
        guard !isPaused(), !Task.isCancelled, onlyControls || lowConf1 != nil || retryLayout else { return (nil, .layout) }

        let obs2 = try runHeaderTiles(cropped, tiles: tiles, bgGray: ink.bgGray, upscalePad: true)
        let firstInkX = ink.columnHasInk.firstIndex(of: true) ?? cropped.width
        func acceptRecovered(_ candidateObs: [ObsItem]) throws -> (ChatHeader?, HeaderMiss?)? {
            guard let label = evaluate(candidateObs, minLongConfidence: 0.35) else { return nil }
            guard (!retryLayout && lowConf1 == nil) || Self.paddedReadCoversFirstPass(
                obs1: obs1,
                obs2: candidateObs,
                firstInkX: firstInkX,
                cropW: cropW,
                sidebarless: sidebarless
            ) else { return nil }
            return try accepted(label)
        }
        if lowConf1 == nil, let recovered = try acceptRecovered(obs2) {
            return recovered
        }
        if let c1 = lowConf1,
           let c2 = evaluate(obs2, minLongConfidence: 0.30),
           ChatAmbientPolicy.isPlausibleChatTitle(c1),
           ChatAmbientPolicy.isPlausibleChatTitle(c2),
           Self.extractedTrailingMemberCount(c1) == Self.extractedTrailingMemberCount(c2)
        {
            return try accepted(c1, corroborating: c2)
        }
        // Wide headers leave a long empty trailing void after a short title, which can make
        // Vision downsample small dim counts or mixed tokens on both 1x and 2x passes. Only
        // after both full-tile passes fail on a structurally valid row, retry with the empty
        // right void trimmed while keeping full confidence and first-pass coverage guards.
        // Sometimes the only weak component is a separate member count.
        // Re-read the entire line with less empty space, and require the exact
        // same title and complete count. A bare prefix cannot pass here.
        let row = Self.headerTopRow(from: obs1)
        let retryCount = lowConf1.flatMap { text -> String? in
            guard row.count == 2, row[0].confidence >= 0.5, row[1].confidence < 0.35,
                  ObsItem.isMemberCountFragment(row[1].text),
                  Self.extractedTrailingMemberCount(text) != nil,
                  ChatAmbientPolicy.isPlausibleChatTitle(text),
                  obs2.allSatisfy({ $0.confidence < 0.35 }) else { return nil }
            return text
        }
        if retryLayout || retryCount != nil, tiles.count == 1, let tile = tiles.first,
           let lastInk = ink.columnHasInk[tile].lastIndex(of: true)
        {
            let trimmedEnd = min(tile.upperBound, max(tile.lowerBound + 240, lastInk + 101))
            if trimmedEnd < tile.upperBound - 40 {
                let tightTiles = [tile.lowerBound..<trimmedEnd]
                for padded in [false, true] {
                    guard !isPaused(), !Task.isCancelled else { break }
                    let obsTight = try runHeaderTiles(
                        cropped, tiles: tightTiles, bgGray: ink.bgGray, upscalePad: padded, clearLeftMargin: !leftEdgeHasInk
                    )
                    if let retryCount, evaluate(obsTight, minLongConfidence: 0.35) != retryCount { continue }
                    if let recovered = try acceptRecovered(obsTight) {
                        return recovered
                    }
                }
            }
        }
        if retryLayout { return (nil, .layout) }
        return (nil, obs1.isEmpty && obs2.isEmpty ? .unreadable : .disagreement)
    }

    private static let inlineHeaderIconScalars = Set("🔔🔕📌□▢◯⊕⊗⊞⊡≡⋮▸▾◂▴".unicodeScalars)
    private static let farRightHeaderControlScalars = Set("🔔🔕📌□▢◯⊕⊗⊞⊡≡⋮⋯▸▾◂▴×✕·…•。◦—-+|.".unicodeScalars)
    private static let trafficLightDotScalars = Set("•●○◦·.".unicodeScalars)

    static func isSupportedHeaderAffordance(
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

    static func headerRowCandidates(
        from observations: [ObsItem],
        paneLeft: Double,
        paneWidth: Double,
        sidebarless: Bool
    ) -> [ObsItem] {
        observations.filter { item in
            guard item.x >= paneLeft && item.x < paneLeft + paneWidth else { return false }
            let relX = (item.x - paneLeft) / paneWidth
            let relW = item.w / paneWidth
            return !isSupportedHeaderAffordance(item, relX: relX, relW: relW, sidebarless: sidebarless)
        }
    }

    static func headerTopRow(from candidates: [ObsItem]) -> [ObsItem] {
        func middle(_ item: ObsItem) -> Double { item.y + 0.5 * item.h }
        guard let top = candidates.max(by: { middle($0) < middle($1) }) else { return [] }
        return candidates.filter {
            let tolerance = max(0.005, 0.75 * max($0.h, top.h))
            return middle(top) - middle($0) <= tolerance
        }.sorted { $0.x < $1.x }
    }

    private static func headerGapLimits(
        heightNorm: Double,
        paneWidth: Double,
        cropWidthPx: Double?,
        cropHeightPx: Double?
    ) -> (nonCount: Double, detachedCount: Double) {
        if let cropW = cropWidthPx, let cropH = cropHeightPx, cropW > 0 {
            let hPx = heightNorm * cropH
            let nonCount = min(0.10 * paneWidth, max(0.012 * paneWidth, (hPx * 2.0) / cropW))
            let detachedCount = min(0.28 * paneWidth, max(0.04 * paneWidth, (hPx * 5.0) / cropW))
            return (nonCount, detachedCount)
        }
        return (0.06 * paneWidth, 0.22 * paneWidth)
    }

    private static func headerIsRightClipped(
        row: [ObsItem],
        paneLeft: Double,
        paneWidth: Double,
        cropWidthPx: Double?,
        rightEdgeHasInk: Bool?
    ) -> Bool {
        guard let cropW = cropWidthPx, let rightEdgeHasInk, cropW > 0 else {
            return !row.allSatisfy({ ($0.x + $0.w - paneLeft) / paneWidth < 0.96 })
        }
        return row.contains { item in
            let relRight = (item.x + item.w - paneLeft) / paneWidth
            guard relRight >= 0.96 else { return false }
            let marginPx = (1.0 - relRight) * cropW
            return rightEdgeHasInk || marginPx < 8.0
        }
    }

    private static func looksLikePartialCountFragment(_ text: String) -> Bool {
        let scalars = text.unicodeScalars.filter { !$0.properties.isWhitespace }
        guard !scalars.isEmpty, scalars.count <= 6 else { return false }
        var hasDigit = false
        for s in scalars {
            if CharacterSet.decimalDigits.contains(s) || (0x2460...0x2473).contains(s.value) || s.value == 0x24EA {
                hasDigit = true
            } else if CharacterSet.letters.contains(s) || (0x3400...0x9FFF).contains(s.value)
                || (0xF900...0xFAFF).contains(s.value) || (0x20000...0x2FA1F).contains(s.value)
            {
                return false
            }
        }
        return hasDigit
    }

    private static func shouldRetryPaddedHeader(
        obs1: [ObsItem],
        ink: HeaderInkProfile,
        cropW: Double,
        cropH: Double,
        sidebarless: Bool,
        leftEdgeHasInk: Bool,
        rightEdgeHasInk: Bool
    ) -> Bool {
        let candidates = headerRowCandidates(from: obs1, paneLeft: 0, paneWidth: 1, sidebarless: sidebarless)
        guard !candidates.isEmpty else { return false }
        if !sidebarless && leftEdgeHasInk { return false }

        let firstInkX = ink.columnHasInk.firstIndex(of: true) ?? ink.columnHasInk.count
        let obs1MinX = (candidates.map(\.x).min() ?? 1.0) * cropW
        // Vision can skip the leading title words on a 1x dark strip and only emit the trailing count.
        if Double(firstInkX) <= cropW * 0.30 && (obs1MinX - Double(firstInkX)) >= 24.0 {
            return true
        }

        let row = headerTopRow(from: candidates)
        guard let first = row.first, first.x <= 0.30,
              !headerIsRightClipped(row: row, paneLeft: 0, paneWidth: 1, cropWidthPx: cropW, rightEdgeHasInk: rightEdgeHasInk),
              row.contains(where: { $0.confidence < 0.50 }) else { return false }

        var right = first.x
        var maxH = first.h
        for (idx, item) in row.enumerated() {
            let sanitized = WeChatText.sanitize(item.text, as: .ocrTitle)
            let isCount = ObsItem.isMemberCountFragment(sanitized)
            if item.confidence >= 0.50 && !isCount && hasTrailingTruncationMarker(sanitized) { return false }
            if idx > 0 {
                let gap = item.x - right
                let limits = headerGapLimits(heightNorm: max(maxH, item.h), paneWidth: 1, cropWidthPx: cropW, cropHeightPx: cropH)
                let isLast = idx == row.count - 1
                let countLike = isLast && (isCount || (item.confidence < 0.50 && looksLikePartialCountFragment(sanitized)))
                if gap > (countLike ? limits.detachedCount : limits.nonCount) { return false }
            }
            right = max(right, item.x + item.w)
            maxH = max(maxH, item.h)
        }
        return true
    }

    private static func hasInkColumns(
        in pixels: RGBABuffer,
        columns: Range<Int>,
        background bg: Int
    ) -> Bool {
        let clampedStart = max(0, columns.lowerBound)
        let clampedEnd = min(pixels.width, columns.upperBound)
        guard clampedStart < clampedEnd, pixels.height > 4 else { return false }
        for x in clampedStart..<clampedEnd {
            for y in 2..<(pixels.height - 2) {
                let i = 4 * (y * pixels.width + x)
                if abs(Int(pixels.bytes[i]) - bg) >= 12
                    || abs(Int(pixels.bytes[i + 1]) - bg) >= 12
                    || abs(Int(pixels.bytes[i + 2]) - bg) >= 12
                {
                    return true
                }
            }
        }
        return false
    }

    /// Recognize only a verified far-right monochrome 3-dot More button ("ellipsis") separated
    /// cleanly from any preceding ink so trailing text or adjacent truncation dots stay blocked.
    private static func erasingFarRightEllipsisControl(
        _ pane: CGImage,
        pixels: RGBABuffer,
        cropWidth: Int,
        background bg: Int
    ) -> CGImage {
        let w = pixels.width, h = pixels.height
        guard cropWidth < w, h > 4 else { return pane }
        var ink = [Bool](repeating: false, count: w)
        for x in 0..<w {
            for y in 2..<(h - 2) {
                let i = 4 * (y * w + x)
                if abs(Int(pixels.bytes[i]) - bg) >= 12
                    || abs(Int(pixels.bytes[i + 1]) - bg) >= 12
                    || abs(Int(pixels.bytes[i + 2]) - bg) >= 12
                {
                    ink[x] = true
                    break
                }
            }
        }

        func previousRun(before limit: Int) -> Range<Int>? {
            guard limit > 0, let last = ink[..<limit].lastIndex(of: true) else { return nil }
            let start = (ink[..<last].lastIndex(of: false) ?? -1) + 1
            return start..<(last + 1)
        }

        guard let run2 = previousRun(before: w),
              let run1 = previousRun(before: run2.lowerBound),
              let run0 = previousRun(before: run1.lowerBound)
        else { return pane }

        guard run0.lowerBound >= max(cropWidth, w - 96),
              run2.upperBound - run0.lowerBound <= 56,
              (1...18).contains(run1.lowerBound - run0.upperBound),
              (1...18).contains(run2.lowerBound - run1.upperBound)
        else { return pane }
        if let prevInk = ink[..<run0.lowerBound].lastIndex(of: true),
           run0.lowerBound - prevInk < 24
        {
            return pane
        }

        struct DotMetrics {
            let coreW: Int
            let coreH: Int
            let midX: Double
            let midY: Double
            let peak: Int
        }
        var dots: [DotMetrics] = []
        dots.reserveCapacity(3)
        for run in [run0, run1, run2] {
            guard (2...14).contains(run.count) else { return pane }
            var rawTop = h, rawBottom = -1, peak = 0
            for x in run {
                for y in 2..<(h - 2) {
                    let i = 4 * (y * w + x)
                    let r = Int(pixels.bytes[i]), g = Int(pixels.bytes[i + 1]), b = Int(pixels.bytes[i + 2])
                    let diff = max(abs(r - bg), max(abs(g - bg), abs(b - bg)))
                    guard diff >= 12 else { continue }
                    guard max(r, max(g, b)) - min(r, min(g, b)) < 16 else { return pane }
                    rawTop = min(rawTop, y)
                    rawBottom = max(rawBottom, y)
                    peak = max(peak, abs((r + g + b) / 3 - bg))
                }
            }
            guard peak >= 20, rawTop <= rawBottom, (2...14).contains(rawBottom - rawTop + 1) else { return pane }
            let coreThreshold = max(12, peak / 2)
            var coreLeft = w, coreRight = -1, coreTop = h, coreBottom = -1, coreCount = 0
            for x in run {
                for y in rawTop...rawBottom {
                    let i = 4 * (y * w + x)
                    let luma = (Int(pixels.bytes[i]) + Int(pixels.bytes[i + 1]) + Int(pixels.bytes[i + 2])) / 3
                    if abs(luma - bg) >= coreThreshold {
                        coreLeft = min(coreLeft, x)
                        coreRight = max(coreRight, x)
                        coreTop = min(coreTop, y)
                        coreBottom = max(coreBottom, y)
                        coreCount += 1
                    }
                }
            }
            guard coreLeft <= coreRight, coreTop <= coreBottom else { return pane }
            let coreW = coreRight - coreLeft + 1
            let coreH = coreBottom - coreTop + 1
            guard (2...12).contains(coreW), (2...12).contains(coreH),
                  abs(coreW - coreH) <= 3, coreCount * 2 >= coreW * coreH else { return pane }
            let cx = (coreLeft + coreRight) / 2
            let cy = (coreTop + coreBottom) / 2
            let ci = 4 * (cy * w + cx)
            let centerLuma = (Int(pixels.bytes[ci]) + Int(pixels.bytes[ci + 1]) + Int(pixels.bytes[ci + 2])) / 3
            guard abs(centerLuma - bg) >= coreThreshold else { return pane }
            dots.append(DotMetrics(
                coreW: coreW,
                coreH: coreH,
                midX: Double(coreLeft + coreRight) * 0.5,
                midY: Double(coreTop + coreBottom) * 0.5,
                peak: peak
            ))
        }

        let widths = dots.map(\.coreW), heights = dots.map(\.coreH)
        let midYs = dots.map(\.midY), peaks = dots.map(\.peak)
        guard let minW = widths.min(), let maxW = widths.max(), maxW - minW <= 2,
              let minH = heights.min(), let maxH = heights.max(), maxH - minH <= 2,
              let minY = midYs.min(), let maxY = midYs.max(), maxY - minY <= 2.0,
              let minP = peaks.min(), let maxP = peaks.max(), maxP - minP <= max(16, maxP / 4),
              abs((dots[2].midX - dots[1].midX) - (dots[1].midX - dots[0].midX)) <= 3.0
        else { return pane }

        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return pane }
        ctx.draw(pane, in: CGRect(x: 0, y: 0, width: w, height: h))
        let fill = CGFloat(bg) / 255.0
        ctx.setFillColor(red: fill, green: fill, blue: fill, alpha: 1)
        ctx.fill(CGRect(x: run0.lowerBound, y: 0, width: run2.upperBound - run0.lowerBound, height: h))
        return ctx.makeImage() ?? pane
    }

    /// Reject any frame where unrecognized ink (suffix text, detached count, truncation, or
    /// unknown symbol) remains anywhere in the right reserve after stripping verified controls.
    private static func hasUnrecognizedRightReserveInk(_ pane: CGImage, cropWidth: Int, bgGray: UInt8) -> Bool {
        guard cropWidth < pane.width, pane.height > 4 else { return false }
        guard let pixels = RGBABuffer(cgImage: pane) else { return true }
        let bg = pixels.canvasLuma ?? Int(bgGray)
        guard hasInkColumns(in: pixels, columns: cropWidth..<pane.width, background: bg) else { return false }
        let withoutEllipsis = erasingFarRightEllipsisControl(pane, pixels: pixels, cropWidth: cropWidth, background: bg)
        guard let cleaned = Self.excludingHeaderControls(withoutEllipsis, cropWidth: withoutEllipsis.width),
              let cleanedPixels = RGBABuffer(cgImage: cleaned)
        else { return true }
        return hasInkColumns(
            in: cleanedPixels,
            columns: cropWidth..<cleanedPixels.width,
            background: cleanedPixels.canvasLuma ?? bg
        )
    }

    private static func hasOnlyMemberCountTokens(_ text: String) -> Bool {
        var remaining = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var stripped = false
        while let range = remaining.range(of: #"\s*[（(]\s*\d+\s*[）)]$"#, options: .regularExpression) {
            remaining.removeSubrange(range)
            remaining = remaining.trimmingCharacters(in: .whitespacesAndNewlines)
            stripped = true
        }
        return stripped && remaining.isEmpty
    }

    private static func paddedReadCoversFirstPass(
        obs1: [ObsItem],
        obs2: [ObsItem],
        firstInkX: Int,
        cropW: Double,
        sidebarless: Bool
    ) -> Bool {
        let c1 = headerRowCandidates(from: obs1, paneLeft: 0, paneWidth: 1, sidebarless: sidebarless)
        let row1 = headerTopRow(from: c1)
        let row2 = headerTopRow(from: headerRowCandidates(from: obs2, paneLeft: 0, paneWidth: 1, sidebarless: sidebarless))
        guard !row1.isEmpty, !row2.isEmpty else { return false }
        func rowMid(_ row: [ObsItem]) -> Double {
            row.map { $0.y + 0.5 * $0.h }.reduce(0, +) / Double(row.count)
        }
        let maxH = max(row1.map(\.h).max() ?? 0, row2.map(\.h).max() ?? 0)
        guard abs(rowMid(row1) - rowMid(row2)) <= max(0.005, 0.75 * maxH) else { return false }
        let obs1MinX = (c1.map(\.x).min() ?? 1.0) * cropW
        let obs1MaxX = (c1.map { $0.x + $0.w }.max() ?? 0.0) * cropW
        let obs2MinX = (row2.map(\.x).min() ?? 1.0) * cropW
        let obs2MaxX = (row2.map { $0.x + $0.w }.max() ?? 0.0) * cropW
        return obs2MaxX >= obs1MaxX - 12.0 && obs2MinX <= min(obs1MinX, Double(firstInkX) + 18.0) + 12.0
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
        leftEdgeHasInk: Bool? = nil,
        rightEdgeHasInk: Bool? = nil,
        minLongConfidence: Float
    ) -> String? {
        let candidates = headerRowCandidates(
            from: observations, paneLeft: paneLeft, paneWidth: paneWidth, sidebarless: sidebarless
        )
        let row = headerTopRow(from: candidates)
        // A clipped name or a second group could turn an unapproved room into an approved prefix.
        guard let first = row.first, (first.x - paneLeft) / paneWidth <= maxStartRelX,
              !headerIsRightClipped(
                row: row,
                paneLeft: paneLeft,
                paneWidth: paneWidth,
                cropWidthPx: cropWidthPx,
                rightEdgeHasInk: rightEdgeHasInk
              ) else { return nil }
        if checkLeftClip, let cropW = cropWidthPx {
            if let leftEdgeHasInk {
                if leftEdgeHasInk { return nil }
            } else if (first.x - paneLeft) * cropW < 4.0 {
                return nil
            }
        }

        var right = first.x
        var maxCleanedH = first.h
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
                let limits = headerGapLimits(
                    heightNorm: max(maxCleanedH, item.h),
                    paneWidth: paneWidth,
                    cropWidthPx: cropWidthPx,
                    cropHeightPx: cropHeightPx
                )
                let allowedGap = isTrailingMemberCount ? limits.detachedCount : limits.nonCount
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
            maxCleanedH = max(maxCleanedH, item.h)
        }
        guard !joined.isEmpty, !hasOnlyMemberCountTokens(joined), !hasTrailingTruncationMarker(joined) else { return nil }
        if let range = joined.range(of: #"\s*[（(]\s*(\d{1,5})\s*[）)]$"#, options: .regularExpression),
           let digits = extractedTrailingMemberCount(joined)
        {
            joined.replaceSubrange(range, with: " (\(digits))")
        }
        return joined
    }
}
