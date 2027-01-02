import CoreGraphics
import Foundation

extension NativeWeChatOCRSensor {
    /// Read only the nickname band to the right of the avatar, above the
    /// peer bubble. A failed read is an unknown speaker, never body text.
    func readBesideAvatar(_ box: CGRect, _ sample: AvatarSample, _ body: RGBABuffer, _ budget: inout Int) -> ObsItem? {
        let tile = sample.bounds, area = body.area
        let left = tile.maxX + tile.width * 0.02
        let bottom = max(sample.line.maxY + 0.10 * tile.height, tile.minY + 0.31 * tile.height)
        let top = min(area.maxY, tile.maxY + tile.height * 0.07)
        let right = min(area.maxX, box.maxX + 0.5 * tile.width)
        guard box.maxX > left + tile.width * 0.10, box.midY > bottom, top > bottom,
              budget > 0, !isPaused(), !Task.isCancelled else { return nil }
        budget -= 1
        let region = CGRect(x: (left - area.minX) / area.width, y: (bottom - area.minY) / area.height,
                            width: (right - left) / area.width, height: (top - bottom) / area.height)
        guard let labels = try? runVisionOCR(on: body.image, probeGreen: false, region: region),
              labels.count == 1, var label = labels[0].cleaned(), label.confidence >= 0.5 else { return nil }
        label.x = area.minX + label.x * area.width
        label.y = area.minY + label.y * area.height
        label.w *= area.width
        label.h *= area.height
        let page = CGRect(x: label.x, y: label.y, width: label.w, height: label.h)
        guard page.maxX < right - 0.03 * tile.width, page.minX > left, page.intersects(box),
              Self.classifyLineSurface(box: page, isGreen: false, rgba: body) == .canvas else { return nil }
        label.labelOnly = true
        return label
    }

    /// Monotonic linear luminance stretch mapping canvas to light gray (245) and
    /// foreground ink to dark gray (20), padded on the same background for Vision.
    /// Never synthesizes pixels and returns nil when contrast is below real-ink threshold.
    private func contrastNormalizedTile(_ clip: CGImage, canvasLuma: Int, padX: Int = 24, padY: Int = 16) -> CGImage? {
        contrastNormalizedTile(clip, canvasLuma: canvasLuma, scale: 2, padX: padX, padY: padY)
    }

    /// A confident prefix is insufficient if Vision dropped a neighbouring
    /// digit. Extra ink can only request another read, never supply a name.
    static func hasUnclaimedLabelSuffix(_ box: CGRect, in body: RGBABuffer) -> Bool {
        guard let canvas = body.canvasLuma, let b = localPixelBounds(for: box, in: body) else { return false }
        let h = b.bottom - b.top
        let start = b.right + max(3, h / 5)
        let stop = min(body.width, b.right + min(68, max(24, h * 2)))
        guard (7...64).contains(h), start < stop else { return false }
        // Sample the middle of the row so neither the next bubble nor an
        // adjacent line can extend this label.
        let top = b.top + h / 6, bottom = b.bottom - h / 6
        var columns = 0
        for x in start..<stop {
            var hits = 0
            for y in top...bottom {
                let i = (y * body.width + x) * 4
                let g = Int(body.bytes[i + 1])
                if abs(g - canvas) >= 18 && abs(g - Int(body.bytes[i])) < 14 &&
                    abs(g - Int(body.bytes[i + 2])) < 14 {
                    hits += 1
                }
            }
            if hits >= 2 { columns += 1 }
            if columns >= 3 { return true }
        }
        return false
    }

    /// Broader suffix-ink guard used only on weak (< 0.50) direct `checkSenderLabel` calls:
    /// refuses confirming a truncated prefix when neutral, faint, or colored suffix ink sits
    /// directly to the right on the same visual row.
    private static func hasUnclaimedWeakSuffixInk(_ box: CGRect, in body: RGBABuffer) -> Bool {
        if hasUnclaimedLabelSuffix(box, in: body) { return true }
        guard let canvas = body.canvasLuma, let b = localPixelBounds(for: box, in: body) else { return false }
        let h = b.bottom - b.top
        let start = b.right + max(3, h / 5)
        let stop = min(body.width, b.right + min(68, max(24, h * 2)))
        guard (7...64).contains(h), start < stop else { return false }
        let top = b.top + h / 6, bottom = b.bottom - h / 6
        var columns = 0
        for x in start..<stop {
            var hits = 0
            for y in top...bottom {
                let i = (y * body.width + x) * 4
                let d = max(
                    abs(Int(body.bytes[i]) - canvas),
                    max(abs(Int(body.bytes[i + 1]) - canvas), abs(Int(body.bytes[i + 2]) - canvas))
                )
                if d >= 14 { hits += 1 }
            }
            if hits >= 2 { columns += 1 }
            if columns >= 3 { return true }
        }
        return false
    }

    /// Called only for a label already associated with a peer bubble. A local Vision read
    /// gets the full strokes of tiny gray characters that can disappear at window scale.
    func checkSenderLabel(
        _ item: ObsItem,
        in crop: RGBABuffer,
        budget: inout Int,
        maxBottomY: CGFloat? = nil
    ) -> String? {
        let original = item.text
        let weak = item.confidence < 0.5
        // Never confirm any sub-0.50 sender label without independent pixel verification.
        // Request a complete band reread if the isolated label cannot be verified.
        let needsProof = weak
        let fallback = needsProof ? nil : original
        guard budget > 0, crop.area.width > 0, crop.area.height > 0,
              !isPaused(), !Task.isCancelled else { return fallback }
        if weak {
            let itemBox = CGRect(x: item.x, y: item.y, width: item.w, height: item.h)
            if Self.hasUnclaimedWeakSuffixInk(itemBox, in: crop) {
                return nil
            }
        }

        // The observation is in full-window Vision coordinates, the image is the body
        // crop with its origin at the top left. Never extend into the header or composer.
        let w = CGFloat(crop.width) / crop.area.width
        let h = CGFloat(crop.height) / crop.area.height
        let box = CGRect(x: (item.x - crop.area.minX) * w, y: (crop.area.maxY - item.y - item.h) * h,
                         width: item.w * w, height: item.h * h)
        func isAsianScript(_ scalar: Unicode.Scalar) -> Bool {
            scalar.properties.isIdeographic
                || (0x3040...0x30FF).contains(scalar.value)
                || (0xAC00...0xD7AF).contains(scalar.value)
        }
        func simpleName(_ s: String) -> Bool {
            guard (1...16).contains(s.count),
                  !Self.groupRoleBadges.contains(s),
                  !s.hasPrefix("群主 "), !s.hasPrefix("管理员 "),
                  !s.hasSuffix(" 群主"), !s.hasSuffix(" 管理员"),
                  WeChatText.incomingActor(s) != "peer",
                  s.first != " ", s.last != " ", !s.contains("  ")
            else { return false }
            if weak {
                let hasToken = s.unicodeScalars.contains {
                    isAsianScript($0) || CharacterSet.alphanumerics.contains($0)
                }
                return hasToken && s.unicodeScalars.allSatisfy {
                    isAsianScript($0) || CharacterSet.alphanumerics.contains($0) || $0 == " "
                }
            }
            let hasAsian = s.unicodeScalars.contains(where: isAsianScript)
            return hasAsian && s.unicodeScalars.allSatisfy {
                isAsianScript($0)
                    || ($0.isASCII && CharacterSet.alphanumerics.contains($0))
                    || $0 == " "
            }
        }
        guard (weak || box.height <= 22), box.height <= 48, box.width <= 360,
              simpleName(original) else { return fallback }

        let origCompactCount = original.filter { !$0.isWhitespace }.count
        let canvas = crop.canvasLuma ?? 0

        func read(
            pad: CGFloat,
            magnify: Bool = false,
            contrastNormalize: Bool = false,
            minConf: Float = 0.5
        ) -> ObsItem? {
            let rawRect = box.insetBy(dx: -pad, dy: -pad / 2).integral
            let rect: CGRect
            if let maxBottomY {
                guard box.maxY <= maxBottomY + 3 else { return nil }
                let clampedMaxY = min(rawRect.maxY, maxBottomY)
                rect = CGRect(x: rawRect.minX, y: rawRect.minY, width: rawRect.width, height: clampedMaxY - rawRect.minY)
                guard rect.height >= max(6, box.height - 2) else { return nil }
            } else {
                rect = rawRect
            }
            guard budget > 0, !isPaused(), !Task.isCancelled,
                  CGRect(x: 0, y: 0, width: crop.width, height: crop.height).contains(rect),
                  let clip = crop.image.cropping(to: rect) else { return nil }
            let input: CGImage
            let padX: Double
            let padY: Double
            let scale: Double
            if contrastNormalize {
                guard let norm = contrastNormalizedTile(clip, canvasLuma: canvas, padX: 20, padY: 12) else { return nil }
                input = norm; padX = 20; padY = 12; scale = 2
            } else if magnify {
                // `clip` already carries `pad` pixels of real canvas margin on all sides;
                // pure 2x upscale preserves exact canvas continuity without a synthetic border seam.
                guard let up = upscaleAndPadTile(clip, bgGray: 0, padX: 0, padY: 0) else { return nil }
                input = up; padX = 0; padY = 0; scale = 2
            } else {
                input = clip; padX = 0; padY = 0; scale = 1
            }
            budget -= 1
            guard let lines = try? runVisionOCR(on: input, probeGreen: false), lines.count == 1 else { return nil }
            let rawFocused = lines[0]
            guard rawFocused.confidence >= minConf else { return nil }
            let sanitized = WeChatText.singleLine(WeChatText.sanitize(rawFocused.text, as: .ocr))
            guard !sanitized.isEmpty, OCRQuality.accepts(sanitized),
                  simpleName(sanitized),
                  sanitized.filter({ !$0.isWhitespace }).count == origCompactCount
            else { return nil }
            var focused = rawFocused
            focused.text = sanitized

            let outW = Double(rect.width) * scale + padX * 2
            let outH = Double(rect.height) * scale + padY * 2
            let midXInRect = ((focused.x + focused.w / 2) * outW - padX) / scale
            let midYTopInRect = (((1.0 - (focused.y + focused.h / 2)) * outH) - padY) / scale
            let targetMidX = Double(box.midX - rect.minX)
            let targetMidY = Double(box.midY - rect.minY)
            guard abs(midXInRect - targetMidX) <= Double(pad),
                  abs(midYTopInRect - targetMidY) <= Double(max(pad / 2, 4)) else { return nil }
            return focused
        }

        let first = read(pad: 12)
        if let first, first.confidence >= 0.8 {
            if first.text == original { return original }
            // A change requires two agreeing isolated reads. A conflicting label can
            // never replace the body or make the speaker the device owner.
            guard let second = read(pad: 20), second.confidence >= 0.8, first.text == second.text else { return nil }
            return first.text
        }

        if weak {
            // A faint, short CJK name can remain uncertain even in the isolated crop.
            // A magnified read may confirm the same spelling only. Stop at a conflict.
            if let first, original.count <= 3, first.text == original,
               original.unicodeScalars.allSatisfy({ $0.properties.isIdeographic }) {
                for pad: CGFloat in [8, 16] {
                    guard let larger = read(pad: pad, magnify: true) else { continue }
                    guard larger.text == original else { return nil }
                    if larger.confidence >= 0.8 { return original }
                }
                return nil
            }
            let up = read(pad: 8, magnify: true, minConf: 0.3)
            if let first, let up {
                if first.text != up.text { return fallback }
                if up.confidence >= 0.8 || (first.confidence >= 0.5 && up.confidence >= 0.5) {
                    return up.text
                }
            }
            if let norm = read(pad: 8, magnify: true, contrastNormalize: true, minConf: 0.3) {
                if let first, first.text != norm.text { return fallback }
                if let up, up.text != norm.text { return fallback }
                if let up, up.text == norm.text, max(up.confidence, norm.confidence) >= 0.5 {
                    return norm.text
                }
                if let first, first.text == norm.text, max(first.confidence, norm.confidence) >= 0.5 {
                    return norm.text
                }
            }
            return fallback
        }

        // Confident small Asian label (e.g. Asian+digits misread at window scale): only replace
        // when two independent isolated reads agree verbatim and do not conflict.
        if let first {
            if first.text == original { return original }
            let up = read(pad: 8, magnify: true, minConf: 0.5)
            if let up, up.text == first.text { return first.text }
            if let up, up.text != first.text { return original }
            if let norm = read(pad: 8, magnify: true, contrastNormalize: true, minConf: 0.5),
               norm.text == first.text {
                return first.text
            }
            return original
        }
        if original.contains(where: { $0.isNumber || $0 == " " }) {
            if let up = read(pad: 8, magnify: true, minConf: 0.5),
               let norm = read(pad: 8, magnify: true, contrastNormalize: true, minConf: 0.5),
               up.text == norm.text, up.text != original {
                return up.text
            }
        }
        return fallback
    }

    func confirmNicknameSpacing(
        _ observed: String,
        at box: CGRect,
        in rgba: RGBABuffer,
        spellingChecks: inout ChatLineSpelling
    ) -> String {
        let checked = spellingChecks.confirmNickname(observed, at: box, in: rgba)
        guard checked == observed else { return checked }
        return MixedSenderSpacing.confirm(observed, at: box, in: rgba)
    }

    /// Targeted spatial reread of the exact canvas band directly above a visible peer text bubble
    /// when pass-1 OCR missed the nickname or left only a weak/badge-only observation.
    /// Strictly bounded to geometry-verified unclipped canvas above the bubble; never crosses
    /// media, stickers, quotes, avatars, prior messages, system notices, or clipped edges.
    func readSenderLabelAboveBubble(
        bubbleBox: CGRect,
        bubbleFillLuma: Int,
        paneLeft: Double,
        paneWidth: Double,
        upperObstacleBox: CGRect?,
        upperObstacleSurface: LineSurface?,
        avatarRightPx: Int?,
        in rgba: RGBABuffer,
        budget: inout Int, spellingChecks: inout ChatLineSpelling
    ) -> String? {
        if case .recovered(let name) = diagnoseSenderLabelAboveBubble(
            bubbleBox: bubbleBox,
            bubbleFillLuma: bubbleFillLuma,
            paneLeft: paneLeft,
            paneWidth: paneWidth,
            upperObstacleBox: upperObstacleBox,
            upperObstacleSurface: upperObstacleSurface,
            avatarRightPx: avatarRightPx,
            in: rgba,
            budget: &budget,
            spellingChecks: &spellingChecks
        ) {
            return name
        }
        return nil
    }

    func diagnoseSenderLabelAboveBubble(
        bubbleBox: CGRect,
        bubbleFillLuma: Int,
        paneLeft: Double,
        paneWidth: Double,
        upperObstacleBox: CGRect?,
        upperObstacleSurface: LineSurface?,
        avatarRightPx: Int?,
        knownRoleBadge: Bool = false,
        roleBadgeOnlyObserved: Bool = false,
        weakBox: CGRect? = nil,
        in rgba: RGBABuffer,
        budget: inout Int,
        spellingChecks: inout ChatLineSpelling
    ) -> BandReadOutcome {
        guard !isPaused(), !Task.isCancelled, let canvas = rgba.canvasLuma else { return .layout }
        let probe = Self.probeSenderLabelBandAbovePeerBubble(
            bubbleBox: bubbleBox,
            bubbleFillLuma: bubbleFillLuma,
            paneLeft: paneLeft,
            upperObstacleBox: upperObstacleBox,
            upperObstacleSurface: upperObstacleSurface,
            avatarRightPx: avatarRightPx,
            weakBox: weakBox,
            rgba: rgba
        )
        let fullCropRect: CGRect
        switch probe {
        case .blank:
            return roleBadgeOnlyObserved ? .blocked : .missing
        case .layout:
            return .layout
        case .found(let rect):
            fullCropRect = rect
        }

        enum PillRead {
            case role(token: String, confidence: Float)
            case nonRole(confidence: Float)
            case empty
            case budget
        }

        func readPill(_ image: CGImage?, padX: Double, padY: Double, scale: Double, pillRect: CGRect) -> PillRead {
            guard !isPaused(), !Task.isCancelled, let image else { return .empty }
            guard budget > 0 else { return .budget }
            if !spellingChecks.takeBadgeRead() { budget -= 1 }
            guard let rawLines = try? runVisionOCR(on: image, probeGreen: false), !rawLines.isEmpty else {
                return .empty
            }
            let outW = Double(pillRect.width) * scale + padX * 2
            let outH = Double(pillRect.height) * scale + padY * 2
            var pieces: [(text: String, confidence: Float, localX: Double)] = []
            for raw in rawLines {
                guard raw.x >= -1e-5, raw.y >= -1e-5, raw.w > 0, raw.h > 0,
                      raw.x + raw.w <= 1.00001, raw.y + raw.h <= 1.00001
                else { return .empty }
                let lx = max(0, (raw.x * outW - padX) / scale)
                let lMaxX = min(Double(pillRect.width), ((raw.x + raw.w) * outW - padX) / scale)
                let lTop = max(0, ((1.0 - (raw.y + raw.h)) * outH - padY) / scale)
                let lBot = min(Double(pillRect.height), ((1.0 - raw.y) * outH - padY) / scale)
                guard lMaxX > lx + 1, lBot > lTop + 1 else { continue }
                let text = WeChatText.singleLine(WeChatText.sanitize(raw.text, as: .ocr))
                guard !text.isEmpty else { continue }
                pieces.append((text, raw.confidence, lx))
            }
            guard !pieces.isEmpty else { return .empty }
            let ordered = pieces.sorted { $0.localX < $1.localX }
            let joined = ordered.map(\.text).joined(separator: " ")
            let minConf = ordered.map(\.confidence).min() ?? 0
            if let token = Self.isolatedRoleBadgeToken(joined) {
                return .role(token: token, confidence: minConf)
            }
            return .nonRole(confidence: minConf)
        }

        enum PillCheck { case roleBadge, nonRole, unverified, budget }
        func verifyRoleBadgePill(_ pillRect: CGRect) -> PillCheck {
            guard !isPaused(), !Task.isCancelled, let pClip = rgba.image.cropping(to: pillRect) else {
                return .unverified
            }
            let pScale = (pillRect.height <= 22 && pillRect.width * 3 <= 2048) ? 3 : 2
            let altScale = (pScale == 3 && pillRect.width * 4 <= 2048) ? 4 : (pillRect.width * 3 <= 2048 ? 3 : 2)
            let pPadX = 20.0, pPadY = 14.0

            let upImg = upscaleAndPadTile(pClip, scale: pScale, bgGray: UInt8(clamping: canvas), padX: Int(pPadX), padY: Int(pPadY))
            let first = readPill(upImg, padX: pPadX, padY: pPadY, scale: Double(pScale), pillRect: pillRect)
            switch first {
            case .budget:
                return .budget
            case .role(_, let conf) where conf >= 0.50:
                return .roleBadge
            case .nonRole(let conf) where conf >= 0.50:
                return .nonRole
            case .role, .nonRole, .empty:
                break
            }

            let normImg = contrastNormalizedTile(pClip, canvasLuma: canvas, scale: pScale, padX: Int(pPadX), padY: Int(pPadY))
            let second = readPill(normImg, padX: pPadX, padY: pPadY, scale: Double(pScale), pillRect: pillRect)
            switch (first, second) {
            case (.budget, _), (_, .budget):
                return .budget
            case let (.role(t1, c1), .role(t2, c2)):
                return (t1 == t2 && c1 >= 0.30 && c2 >= 0.30 && max(c1, c2) >= 0.50) ? .roleBadge : .unverified
            case let (.empty, .role(t2, c2)):
                if c2 >= 0.80 { return .roleBadge }
                if c2 >= 0.30 {
                    let altImg = contrastNormalizedTile(pClip, canvasLuma: canvas, scale: altScale, padX: 28, padY: 18)
                    switch readPill(altImg, padX: 28, padY: 18, scale: Double(altScale), pillRect: pillRect) {
                    case .budget: return .budget
                    case .role(let t3, let c3) where t3 == t2 && max(c2, c3) >= 0.50:
                        return .roleBadge
                    case .nonRole:
                        return .nonRole
                    case .role, .empty:
                        return .unverified
                    }
                }
                return .unverified
            case let (.nonRole(c1), .role(t2, c2)):
                if c1 < 0.50 && c2 >= 0.50 {
                    let altImg = contrastNormalizedTile(pClip, canvasLuma: canvas, scale: altScale, padX: 28, padY: 18)
                    switch readPill(altImg, padX: 28, padY: 18, scale: Double(altScale), pillRect: pillRect) {
                    case .budget: return .budget
                    case .role(let t3, let c3) where t3 == t2 && c3 >= 0.50:
                        return .roleBadge
                    case .nonRole:
                        return .nonRole
                    case .role, .empty:
                        return .unverified
                    }
                }
                return .nonRole
            case (_, .nonRole), (.nonRole, .empty):
                return .nonRole
            case (.role, .empty), (.empty, .empty):
                return .unverified
            }
        }

        // A filled pill detected on the first pass is a requirement to verify,
        // never proof of a role. Do not fall back to reading it as a nickname.
        var activeCropRect = fullCropRect
        var isolatedNickRect: CGRect? = nil
        if let split = Self.detectBadgePillSplit(in: fullCropRect, rgba: rgba) {
            if let nickRect = split.nicknameRect {
                for pillRect in split.pillRects {
                    switch verifyRoleBadgePill(pillRect) {
                    case .roleBadge:
                        continue
                    case .nonRole, .unverified, .budget:
                        return .blocked
                    }
                }
                activeCropRect = nickRect
                isolatedNickRect = nickRect
            } else {
                // Single filled pill with no canvas-backed nickname ink beside it.
                if roleBadgeOnlyObserved { return .blocked }
                switch verifyRoleBadgePill(split.pillRects[0]) {
                case .roleBadge: return .blocked
                case .nonRole, .unverified, .budget: return .layout
                }
            }
        } else if knownRoleBadge {
            return .blocked
        }
        let isolatedSpacingSource = isolatedNickRect.flatMap { Self.isolatedCanvasNicknameBuffer(for: $0, in: rgba) }

        guard let clip = rgba.image.cropping(to: activeCropRect) else { return .layout }
        guard budget > 0 else { return .budget }

        let outDx = Double(rgba.area.width) / Double(rgba.width)
        let outDy = Double(rgba.area.height) / Double(rgba.height)

        enum SingleBandRead {
            case ok(name: String, confidence: Float)
            case weak
            case blocked
            case layout
            case budget
        }

        func readBand(_ input: CGImage, padX: Double, padY: Double, scale: Double) -> SingleBandRead {
            guard !isPaused(), !Task.isCancelled else { return .layout }
            guard budget > 0 else { return .budget }
            budget -= 1
            guard let rawLines = try? runVisionOCR(on: input, probeGreen: false), !rawLines.isEmpty else {
                return .weak
            }
            let outW = Double(activeCropRect.width) * scale + padX * 2
            let outH = Double(activeCropRect.height) * scale + padY * 2

            struct MappedPiece {
                let text: String
                let confidence: Float
                let localX: Double
                let localMaxX: Double
                let localTop: Double
                let localBot: Double
                let fullBox: CGRect
            }
            var pieces: [MappedPiece] = []
            for raw in rawLines {
                guard raw.confidence >= 0.30 else { return .weak }
                let text = WeChatText.singleLine(WeChatText.sanitize(raw.text, as: .ocr))
                guard !text.isEmpty, OCRQuality.accepts(text) else { return .weak }
                // Vision may place part of the bounding box in the solid
                // border we added ourselves. Intersect with real image pixels
                // before mapping back. Never accept a box beyond the tile.
                guard raw.x >= -1e-5, raw.y >= -1e-5, raw.w > 0, raw.h > 0,
                      raw.x + raw.w <= 1.00001, raw.y + raw.h <= 1.00001
                else { return .layout }
                let lx = max(0, (raw.x * outW - padX) / scale)
                let lMaxX = min(Double(activeCropRect.width), ((raw.x + raw.w) * outW - padX) / scale)
                let lTop = max(0, ((1.0 - (raw.y + raw.h)) * outH - padY) / scale)
                let lBot = min(Double(activeCropRect.height), ((1.0 - raw.y) * outH - padY) / scale)
                guard lMaxX > lx + 1, lBot > lTop + 1 else { return .layout }
                let absMinX = Double(activeCropRect.minX) + lx
                let absMaxX = Double(activeCropRect.minX) + lMaxX
                let absTop = Double(activeCropRect.minY) + lTop
                let absBot = Double(activeCropRect.minY) + lBot
                let fullBox = CGRect(
                    x: Double(rgba.area.minX) + absMinX * outDx,
                    y: Double(rgba.area.maxY) - absBot * outDy,
                    width: (absMaxX - absMinX) * outDx,
                    height: (absBot - absTop) * outDy
                )
                pieces.append(MappedPiece(
                    text: text, confidence: raw.confidence,
                    localX: lx, localMaxX: lMaxX, localTop: lTop, localBot: lBot,
                    fullBox: fullBox
                ))
            }
            guard !pieces.isEmpty else { return .weak }
            let ordered = pieces.sorted { $0.localX < $1.localX }

            // Require a single visual horizontal row (reject stacked lines or multi-line blocks).
            var unionBox = ordered[0].fullBox
            var minConf = ordered[0].confidence
            var joined = ordered[0].text
            for idx in 1..<ordered.count {
                let prev = ordered[idx - 1], cur = ordered[idx]
                let vOverlap = min(prev.localBot, cur.localBot) - max(prev.localTop, cur.localTop)
                let minH = min(prev.localBot - prev.localTop, cur.localBot - cur.localTop)
                let hGap = cur.localX - prev.localMaxX
                guard vOverlap >= minH * 0.25, hGap >= -minH * 0.6, hGap <= max(48.0, minH * 3.0) else {
                    return .layout
                }
                joined = "\(joined) \(cur.text)"
                unionBox = unionBox.union(cur.fullBox)
                minConf = min(minConf, cur.confidence)
            }

            // Verify unclipped boundaries and label scale first.
            guard !Self.isLabelClippedAtBodyEdge(box: unionBox, rgba: rgba),
                  Double(unionBox.height) < Double(bubbleBox.height) * 1.15
            else { return .layout }
            let marker = WeChatText.uiMarker(joined)
            if WeChatText.isDraftMarker(marker)
                || Self.chromeExact.contains(marker)
                || Self.noiseExact.contains(marker)
                || joined.range(of: Self.chatTimeDividerPattern, options: .regularExpression) != nil
                || WeChatRichContext.parseRecallNotice(joined) != nil
                || Self.containsSensitiveText(joined)
            {
                return .blocked
            }
            let relLeft = (Double(unionBox.minX) - paneLeft) / paneWidth
            let relWidth = Double(unionBox.width) / paneWidth
            if relLeft > 0.36 || relWidth > 0.80 {
                return .layout
            }
            guard Self.isPlausibleGroupSenderLabel(
                joined, relLeft: relLeft, relWidth: relWidth,
                onCanvas: true, puncChars: Self.senderLabelPunctuation
            ) else {
                let trimmed = joined.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.lowercased().contains("http") || trimmed.hasPrefix("@所有人")
                    || (trimmed.hasPrefix("[") && trimmed.hasSuffix("]"))
                    || trimmed.hasPrefix("「") || trimmed.hasPrefix("『")
                    || trimmed.contains(":") || trimmed.contains("：")
                {
                    return .blocked
                }
                return .weak
            }
            guard let normalized = Self.normalizeGroupSenderLabel(joined) else {
                return .blocked
            }

            // Require canvas backing on the non-badge name tokens (rejects quote pills & colored stickers).
            let nonBadgePieces = ordered.filter { !Self.groupRoleBadges.contains($0.text) }
            guard !nonBadgePieces.isEmpty else { return .blocked }
            let nameBox = nonBadgePieces.dropFirst().reduce(nonBadgePieces[0].fullBox) { $0.union($1.fullBox) }
            guard Self.classifyLineSurface(box: nameBox, isGreen: false, rgba: rgba) == .canvas,
                  !Self.hasInterveningNonCanvasObject(
                    labelBox: unionBox, bubbleBox: bubbleBox, bubbleFillLuma: bubbleFillLuma, rgba: rgba
                  )
            else { return .layout }

            let spelling: String
            if let iso = isolatedSpacingSource {
                spelling = confirmNicknameSpacing(normalized, at: iso.box, in: iso.buffer, spellingChecks: &spellingChecks)
            } else {
                spelling = confirmNicknameSpacing(normalized, at: nameBox, in: rgba, spellingChecks: &spellingChecks)
            }
            guard let checked = Self.normalizeGroupSenderLabel(spelling),
                  !Self.containsSensitiveText(checked) else { return .blocked }
            return .ok(name: checked, confidence: minConf)
        }

        let baseScale = (activeCropRect.height <= 22 && activeCropRect.width * 3 <= 4096) ? 3 : 2
        let altScale = (baseScale == 3 && activeCropRect.width * 4 <= 4096)
            ? 4
            : (activeCropRect.width * 3 <= 4096 ? 3 : 2)
        let upPadX = 24.0, upPadY = 16.0
        let altPadX = 36.0, altPadY = 22.0

        let first: SingleBandRead
        if let up = upscaleAndPadTile(clip, scale: baseScale, bgGray: UInt8(clamping: canvas), padX: Int(upPadX), padY: Int(upPadY)) {
            first = readBand(up, padX: upPadX, padY: upPadY, scale: Double(baseScale))
        } else {
            first = .weak
        }
        switch first {
        case .blocked: return .blocked
        case .layout: return .layout
        case .budget: return .budget
        case .ok(let name, let conf) where conf >= 0.80:
            return .recovered(name)
        case .ok, .weak:
            break
        }

        guard budget > 0 else { return .budget }
        let second: SingleBandRead
        if let norm = contrastNormalizedTile(clip, canvasLuma: canvas, scale: baseScale, padX: Int(upPadX), padY: Int(upPadY)) {
            second = readBand(norm, padX: upPadX, padY: upPadY, scale: Double(baseScale))
        } else {
            second = .weak
        }
        switch second {
        case .blocked: return .blocked
        case .layout: return .layout
        case .budget: return .budget
        case .ok, .weak:
            break
        }

        func readAltNormalized() -> SingleBandRead {
            guard budget > 0 else { return .budget }
            guard let normAlt = contrastNormalizedTile(clip, canvasLuma: canvas, scale: altScale, padX: Int(altPadX), padY: Int(altPadY)) else {
                return .weak
            }
            return readBand(normAlt, padX: altPadX, padY: altPadY, scale: Double(altScale))
        }

        switch (first, second) {
        case let (.ok(n1, c1), .ok(n2, c2)):
            if n1 == n2 {
                if max(c1, c2) >= 0.50 || (n1.count >= 4 && min(c1, c2) >= 0.30) {
                    return .recovered(n1)
                }
                let compactLen = n1.filter { $0 != " " }.count
                switch readAltNormalized() {
                case .blocked: return .blocked
                case .layout: return .layout
                case .budget: return .budget
                case .ok(let n3, let c3) where n3 == n1:
                    if c3 >= 0.50 || (compactLen >= 2 && max(c1, max(c2, c3)) >= 0.30) {
                        return .recovered(n1)
                    }
                    return .weak
                case .ok, .weak:
                    return .weak
                }
            }
            // Faint un-normalized read (<0.50) contradicted by >=0.50 contrast-normalized read:
            // confirm only when an independent second contrast-normalized scale agrees verbatim at >=0.50.
            if c1 < 0.50 && c2 >= 0.50 {
                switch readAltNormalized() {
                case .blocked: return .blocked
                case .layout: return .layout
                case .budget: return .budget
                case .ok(let n3, let c3) where n3 == n2 && c3 >= 0.50:
                    return .recovered(n2)
                case .ok, .weak:
                    return .weak
                }
            }
            return .weak

        case (.weak, .ok(let n2, let c2)):
            // Un-normalized read missed a genuinely faint label; corroborate with an independent
            // scale + padding contrast-normalized read so no single-scale artifact is accepted.
            if c2 >= 0.30 {
                switch readAltNormalized() {
                case .blocked: return .blocked
                case .layout: return .layout
                case .budget: return .budget
                case .ok(let n3, let c3) where n3 == n2 && max(c2, c3) >= 0.50:
                    return .recovered(n2)
                case .ok, .weak:
                    return .weak
                }
            }
            return .weak

        case (.ok(let n1, let c1), .weak):
            if c1 >= 0.50 {
                switch readBand(clip, padX: 0, padY: 0, scale: 1.0) {
                case .blocked: return .blocked
                case .layout: return .layout
                case .budget: return .budget
                case .ok(let nd, let cd) where nd == n1 && max(c1, cd) >= 0.50:
                    return .recovered(n1)
                case .ok, .weak:
                    return .weak
                }
            }
            return .weak

        default:
            return .weak
        }
    }
}
