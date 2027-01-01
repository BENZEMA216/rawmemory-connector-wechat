import AppKit
import CoreGraphics
import Vision
import XCTest
@testable import WeChatConnectorHelper

final class SidebarRecognitionTests: XCTestCase {
    private struct SyntheticRowSpec {
        enum Badge {
            case none
            case count(String)
            case muteDot
        }

        let title: String
        let summary: String
        let timeLabel: String
        let selected: Bool
        let selectedColor: NSColor?
        let insetSelected: Bool
        let pinned: Bool
        let badge: Badge
        let mutedIcon: Bool
        let avatarColor: NSColor
        let avatarInteriorText: String?
        let drawFaintTitleEllipsis: Bool
        let drawFaintSummaryEllipsis: Bool
        let hardClipTitleToTimestamp: Bool
        let hardClipExactTitle: Bool

        init(
            title: String,
            summary: String,
            timeLabel: String = "14:32",
            selected: Bool = false,
            selectedColor: NSColor? = nil,
            insetSelected: Bool = false,
            pinned: Bool = false,
            badge: Badge = .none,
            mutedIcon: Bool = false,
            avatarColor: NSColor = NSColor(red: 0.25, green: 0.48, blue: 0.78, alpha: 1),
            avatarInteriorText: String? = nil,
            drawFaintTitleEllipsis: Bool = false,
            drawFaintSummaryEllipsis: Bool = false,
            hardClipTitleToTimestamp: Bool = false,
            hardClipExactTitle: Bool = false
        ) {
            self.title = title
            self.summary = summary
            self.timeLabel = timeLabel
            self.selected = selected
            self.selectedColor = selectedColor
            self.insetSelected = insetSelected
            self.pinned = pinned
            self.badge = badge
            self.mutedIcon = mutedIcon
            self.avatarColor = avatarColor
            self.avatarInteriorText = avatarInteriorText
            self.drawFaintTitleEllipsis = drawFaintTitleEllipsis
            self.drawFaintSummaryEllipsis = drawFaintSummaryEllipsis
            self.hardClipTitleToTimestamp = hardClipTitleToTimestamp
            self.hardClipExactTitle = hardClipExactTitle
        }
    }

    private struct LayoutSpec {
        let width: Int
        let height: Int
        let railWidth: Int
        let sidebarRight: Int
        let headerHeight: Int
        let rowHeight: Int
        let firstRowTop: Int
        let avatarLeftOffset: Int
        let avatarSize: Int
        let textLeftOffset: Int
        let rightMargin: Int
        let scale: CGFloat
        let dark: Bool
        let drawHeaderDivider: Bool
        let drawRailDivider: Bool

        static var typical2xLight: LayoutSpec {
            LayoutSpec(
                width: 3024,
                height: 1898,
                railWidth: 120,
                sidebarRight: 718,
                headerHeight: 136,
                rowHeight: 160,
                firstRowTop: 136,
                avatarLeftOffset: 24,
                avatarSize: 100,
                textLeftOffset: 144,
                rightMargin: 26,
                scale: 2.0,
                dark: false,
                drawHeaderDivider: true,
                drawRailDivider: true
            )
        }

        static var typical2xDark: LayoutSpec {
            LayoutSpec(
                width: 2400,
                height: 1500,
                railWidth: 120,
                sidebarRight: 718,
                headerHeight: 136,
                rowHeight: 160,
                firstRowTop: 136,
                avatarLeftOffset: 24,
                avatarSize: 100,
                textLeftOffset: 144,
                rightMargin: 26,
                scale: 2.0,
                dark: true,
                drawHeaderDivider: true,
                drawRailDivider: true
            )
        }

        static var typical1xLight: LayoutSpec {
            LayoutSpec(
                width: 1512,
                height: 949,
                railWidth: 60,
                sidebarRight: 359,
                headerHeight: 68,
                rowHeight: 80,
                firstRowTop: 68,
                avatarLeftOffset: 12,
                avatarSize: 50,
                textLeftOffset: 72,
                rightMargin: 13,
                scale: 1.0,
                dark: false,
                drawHeaderDivider: true,
                drawRailDivider: true
            )
        }
    }

    private func makeSensor() -> NativeWeChatOCRSensor {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wx-sidebar-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let engine = EngineManager(dataDir: dir, baseURL: URL(string: "http://127.0.0.1:1")!)
        return NativeWeChatOCRSensor(engine: engine, isPaused: { false }, onCaptureSummary: { _, _ in })
    }

    private func fillTop(
        _ cg: CGContext,
        canvasHeight h: CGFloat,
        x: CGFloat,
        top: CGFloat,
        width: CGFloat,
        height: CGFloat,
        color: NSColor
    ) {
        cg.setFillColor(color.cgColor)
        cg.fill(CGRect(x: x, y: h - top - height, width: width, height: height))
    }

    private func fillRoundedTop(
        _ cg: CGContext,
        canvasHeight h: CGFloat,
        x: CGFloat,
        top: CGFloat,
        width: CGFloat,
        height: CGFloat,
        radius: CGFloat,
        color: NSColor
    ) {
        let rect = CGRect(x: x, y: h - top - height, width: width, height: height)
        let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        cg.setFillColor(color.cgColor)
        cg.addPath(path)
        cg.fillPath()
    }

    @discardableResult
    private func drawTextTop(
        _ text: String,
        canvasHeight h: CGFloat,
        x: CGFloat,
        top: CGFloat,
        size: CGFloat,
        weight: NSFont.Weight = .regular,
        color: NSColor
    ) -> CGSize {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: size, weight: weight),
            .foregroundColor: color,
        ]
        let ns = text as NSString
        let sz = ns.size(withAttributes: attrs)
        ns.draw(at: NSPoint(x: x, y: h - top - sz.height), withAttributes: attrs)
        return sz
    }

    private func renderSidebarWindow(
        layout: LayoutSpec,
        rows: [SyntheticRowSpec],
        noAvatarBannerText: String? = nil,
        bannerHeight: Int = 0,
        bodyCanaryTitle: String = "BODY_HEADER_CANARY",
        bodyCanaryMessage: String = "BODY_SECRET_DO_NOT_OCR",
        sidebarColorOverride: NSColor? = nil,
        pinnedColorOverride: NSColor? = nil,
        extraOverlay: ((CGContext, CGFloat, LayoutSpec) -> Void)? = nil
    ) throws -> CGImage {
        let w = CGFloat(layout.width)
        let h = CGFloat(layout.height)
        let s = layout.scale
        let cg = try XCTUnwrap(CGContext(
            data: nil,
            width: layout.width,
            height: layout.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))

        let railColor = layout.dark
            ? NSColor(red: 28 / 255.0, green: 28 / 255.0, blue: 28 / 255.0, alpha: 1)
            : NSColor(red: 234 / 255.0, green: 234 / 255.0, blue: 234 / 255.0, alpha: 1)
        let sidebarColor = sidebarColorOverride ?? (layout.dark
            ? NSColor(red: 34 / 255.0, green: 34 / 255.0, blue: 34 / 255.0, alpha: 1)
            : NSColor(red: 247 / 255.0, green: 247 / 255.0, blue: 247 / 255.0, alpha: 1))
        let pinnedColor = pinnedColorOverride ?? (layout.dark
            ? NSColor(red: 43 / 255.0, green: 43 / 255.0, blue: 43 / 255.0, alpha: 1)
            : NSColor(red: 237 / 255.0, green: 237 / 255.0, blue: 237 / 255.0, alpha: 1))
        let bodyColor = layout.dark
            ? NSColor(red: 25 / 255.0, green: 25 / 255.0, blue: 25 / 255.0, alpha: 1)
            : NSColor(red: 243 / 255.0, green: 243 / 255.0, blue: 243 / 255.0, alpha: 1)
        let dividerColor = layout.dark
            ? NSColor(red: 52 / 255.0, green: 52 / 255.0, blue: 52 / 255.0, alpha: 1)
            : NSColor(red: 222 / 255.0, green: 222 / 255.0, blue: 222 / 255.0, alpha: 1)
        let searchFill = layout.dark
            ? NSColor(red: 46 / 255.0, green: 46 / 255.0, blue: 46 / 255.0, alpha: 1)
            : NSColor(red: 232 / 255.0, green: 232 / 255.0, blue: 232 / 255.0, alpha: 1)
        let titleColor = layout.dark
            ? NSColor(white: 0.93, alpha: 1)
            : NSColor(white: 0.10, alpha: 1)
        let subColor = layout.dark
            ? NSColor(white: 0.56, alpha: 1)
            : NSColor(white: 0.52, alpha: 1)
        let timeColor = layout.dark
            ? NSColor(white: 0.50, alpha: 1)
            : NSColor(white: 0.58, alpha: 1)
        let selectedGreen = layout.dark
            ? NSColor(red: 22 / 255.0, green: 125 / 255.0, blue: 74 / 255.0, alpha: 1)
            : NSColor(red: 15 / 255.0, green: 175 / 255.0, blue: 105 / 255.0, alpha: 1)

        // Base fills
        fillTop(cg, canvasHeight: h, x: 0, top: 0, width: w, height: h, color: bodyColor)
        fillTop(cg, canvasHeight: h, x: 0, top: 0, width: CGFloat(layout.sidebarRight), height: h, color: sidebarColor)
        fillTop(cg, canvasHeight: h, x: 0, top: 0, width: CGFloat(layout.railWidth), height: h, color: railColor)

        // Traffic lights & toolbar icons in left navigation rail
        if layout.railWidth >= 48 {
            let dotR = 6 * s
            let colors: [NSColor] = [.systemRed, .systemYellow, .systemGreen]
            for (idx, c) in colors.enumerated() {
                fillRoundedTop(
                    cg,
                    canvasHeight: h,
                    x: (12 + CGFloat(idx) * 16) * s,
                    top: 14 * s,
                    width: dotR * 2,
                    height: dotR * 2,
                    radius: dotR,
                    color: c
                )
            }
            for iconIdx in 0..<4 {
                fillRoundedTop(
                    cg,
                    canvasHeight: h,
                    x: CGFloat(layout.railWidth) * 0.5 - 12 * s,
                    top: (70 + CGFloat(iconIdx) * 48) * s,
                    width: 24 * s,
                    height: 24 * s,
                    radius: 5 * s,
                    color: iconIdx == 0 ? selectedGreen : subColor
                )
            }
        }

        // Rail divider
        if layout.drawRailDivider && layout.railWidth > 0 {
            fillTop(cg, canvasHeight: h, x: CGFloat(layout.railWidth) - s * 0.5, top: 0, width: max(1, s), height: h, color: dividerColor)
        }

        // Vertical divider between sidebar and conversation body
        fillTop(cg, canvasHeight: h, x: CGFloat(layout.sidebarRight), top: 0, width: max(1, s), height: h, color: dividerColor)

        // Body header and composer dividers
        fillTop(cg, canvasHeight: h, x: CGFloat(layout.sidebarRight), top: CGFloat(layout.headerHeight), width: w - CGFloat(layout.sidebarRight), height: max(1, s), color: dividerColor)
        fillTop(cg, canvasHeight: h, x: CGFloat(layout.sidebarRight), top: h - 180 * s, width: w - CGFloat(layout.sidebarRight), height: max(1, s), color: dividerColor)

        // Sidebar search bar & "+" button
        let listLeft = CGFloat(layout.railWidth)
        let listW = CGFloat(layout.sidebarRight - layout.railWidth)
        let searchTop = max(14 * s, CGFloat(layout.headerHeight) * 0.34)
        let searchH = 26 * s
        let plusSize = 26 * s
        let searchW = max(60 * s, listW - 24 * s - plusSize - 10 * s)
        fillRoundedTop(cg, canvasHeight: h, x: listLeft + 12 * s, top: searchTop, width: searchW, height: searchH, radius: 5 * s, color: searchFill)
        fillRoundedTop(cg, canvasHeight: h, x: listLeft + 12 * s + searchW + 10 * s, top: searchTop, width: plusSize, height: plusSize, radius: 5 * s, color: searchFill)

        // Draw rows
        let effectiveStart = layout.firstRowTop + bannerHeight
        let avatarMarginY = CGFloat(layout.rowHeight - layout.avatarSize) * 0.5
        let titleFontSize = 15.5 * s
        let timeFontSize = 12.0 * s
        let summaryFontSize = 13.0 * s

        for (index, row) in rows.enumerated() {
            let rTop = CGFloat(effectiveStart + index * layout.rowHeight)
            let rH = CGFloat(layout.rowHeight)
            if rTop >= h || rTop + rH <= 0 { continue }

            // Row background
            if row.selected {
                let rowSelectedColor = row.selectedColor ?? selectedGreen
                if row.insetSelected {
                    fillRoundedTop(
                        cg,
                        canvasHeight: h,
                        x: listLeft + 6 * s,
                        top: rTop + 3 * s,
                        width: listW - 12 * s,
                        height: rH - 6 * s,
                        radius: 8 * s,
                        color: rowSelectedColor
                    )
                } else {
                    fillTop(cg, canvasHeight: h, x: listLeft, top: rTop, width: listW, height: rH, color: rowSelectedColor)
                }
            } else if row.pinned {
                fillTop(cg, canvasHeight: h, x: listLeft, top: rTop, width: listW, height: rH, color: pinnedColor)
            }

            // Avatar tile with inner visual detail so it looks like a real photo/icon avatar
            let ax = listLeft + CGFloat(layout.avatarLeftOffset)
            let ay = rTop + avatarMarginY
            let aSize = CGFloat(layout.avatarSize)
            fillRoundedTop(cg, canvasHeight: h, x: ax, top: ay, width: aSize, height: aSize, radius: 6 * s, color: row.avatarColor)
            if row.avatarInteriorText == nil {
                fillRoundedTop(
                    cg,
                    canvasHeight: h,
                    x: ax + aSize * 0.18,
                    top: ay + aSize * 0.22,
                    width: aSize * 0.42,
                    height: aSize * 0.34,
                    radius: 4 * s,
                    color: NSColor(white: 0.92, alpha: 0.65)
                )
                fillRoundedTop(
                    cg,
                    canvasHeight: h,
                    x: ax + aSize * 0.45,
                    top: ay + aSize * 0.56,
                    width: aSize * 0.36,
                    height: aSize * 0.28,
                    radius: 3 * s,
                    color: NSColor(red: 0.95, green: 0.72, blue: 0.25, alpha: 0.85)
                )
            }

            // Muted bell icon on right of summary line
            if row.mutedIcon {
                let bellSize = 15 * s
                let bx = CGFloat(layout.sidebarRight - layout.rightMargin) - bellSize
                let by = rTop + rH * 0.66 - bellSize * 0.35
                cg.saveGState()
                let iconColor = row.selected ? NSColor.white.withAlphaComponent(0.75) : subColor
                cg.setStrokeColor(iconColor.cgColor)
                cg.setLineWidth(1.5 * s)
                let bellRect = CGRect(x: bx + 2 * s, y: h - (by + bellSize - 2 * s), width: bellSize - 4 * s, height: bellSize - 4 * s)
                cg.strokeEllipse(in: bellRect)
                cg.move(to: CGPoint(x: bx + 1 * s, y: h - (by + 1 * s)))
                cg.addLine(to: CGPoint(x: bx + bellSize - 1 * s, y: h - (by + bellSize - 1 * s)))
                cg.strokePath()
                cg.restoreGState()
            }
        }

        // Draw text using NSGraphicsContext
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: false)

        // Rail label text (toolbar control)
        if layout.railWidth >= 48 {
            _ = drawTextTop("聊天", canvasHeight: h, x: 10 * s, top: 270 * s, size: 11 * s, weight: .regular, color: subColor)
        }

        // Search placeholder
        _ = drawTextTop("搜索", canvasHeight: h, x: listLeft + 24 * s, top: searchTop + 4 * s, size: 12 * s, weight: .regular, color: subColor)
        _ = drawTextTop("+", canvasHeight: h, x: listLeft + 12 * s + searchW + 17 * s, top: searchTop + 1 * s, size: 16 * s, weight: .regular, color: subColor)

        // Optional no-avatar header banner below search bar
        if let bannerText = noAvatarBannerText, bannerHeight > 0 {
            fillTop(cg, canvasHeight: h, x: listLeft, top: CGFloat(layout.headerHeight), width: listW, height: CGFloat(bannerHeight), color: pinnedColor)
            fillTop(cg, canvasHeight: h, x: listLeft, top: CGFloat(layout.headerHeight + bannerHeight - 1), width: listW, height: max(1, s * 0.5), color: dividerColor)
            _ = drawTextTop(
                bannerText,
                canvasHeight: h,
                x: listLeft + 28 * s,
                top: CGFloat(layout.headerHeight) + CGFloat(bannerHeight) * 0.30,
                size: 13 * s,
                weight: .regular,
                color: subColor
            )
        }

        // Conversation body text (right of sidebarRight) - canary that MUST never be read
        _ = drawTextTop(bodyCanaryTitle, canvasHeight: h, x: CGFloat(layout.sidebarRight) + 28 * s, top: 22 * s, size: 18 * s, weight: .medium, color: titleColor)
        _ = drawTextTop(bodyCanaryMessage, canvasHeight: h, x: CGFloat(layout.sidebarRight) + 80 * s, top: CGFloat(layout.headerHeight) + 80 * s, size: 16 * s, weight: .regular, color: titleColor)

        // Row texts & unread badges
        let textX = listLeft + CGFloat(layout.textLeftOffset)
        let rightEdge = CGFloat(layout.sidebarRight - layout.rightMargin)

        for (index, row) in rows.enumerated() {
            let rTop = CGFloat(effectiveStart + index * layout.rowHeight)
            let rH = CGFloat(layout.rowHeight)
            if rTop >= h || rTop + rH <= 0 { continue }

            let tTop = rTop + rH * 0.21
            let timeTop = rTop + rH * 0.26
            let sumTop = rTop + rH * 0.60

            let useLightSelectedText = row.selected && row.selectedColor == nil
            let rowTitleColor = useLightSelectedText ? NSColor.white : titleColor
            let rowSubColor = useLightSelectedText ? NSColor.white.withAlphaComponent(0.85) : subColor
            let rowTimeColor = useLightSelectedText ? NSColor.white.withAlphaComponent(0.85) : timeColor

            if let interiorText = row.avatarInteriorText {
                let ax = listLeft + CGFloat(layout.avatarLeftOffset)
                let ay = rTop + avatarMarginY
                let aSize = CGFloat(layout.avatarSize)
                _ = drawTextTop(
                    interiorText,
                    canvasHeight: h,
                    x: ax + aSize * 0.56,
                    top: ay + aSize * 0.08,
                    size: 14 * s,
                    weight: .bold,
                    color: .white
                )
            }

            // Right-aligned timestamp
            var timeLeftX = rightEdge
            if !row.timeLabel.isEmpty {
                let timeAttrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: timeFontSize, weight: .regular),
                    .foregroundColor: rowTimeColor,
                ]
                let tSize = (row.timeLabel as NSString).size(withAttributes: timeAttrs)
                timeLeftX = rightEdge - tSize.width
                (row.timeLabel as NSString).draw(at: NSPoint(x: timeLeftX, y: h - timeTop - tSize.height), withAttributes: timeAttrs)
            }

            // Title (optionally left-aligned and stretched right up against timestamp for hard-clip test)
            let titleDrawX = textX
            let titleSz: CGSize
            if row.hardClipTitleToTimestamp {
                // Draw a left-aligned title whose right ink terminates ~1.5-2pt before the timestamp.
                let baseAttrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: titleFontSize, weight: .medium),
                    .foregroundColor: rowTitleColor,
                ]
                var candidate = row.title
                if !row.hardClipExactTitle {
                    while (candidate as NSString).size(withAttributes: baseAttrs).width < (timeLeftX - textX - 24 * s) {
                        candidate += "甲"
                    }
                    candidate += "乙丙丁"
                }
                let maxClipW = max(10, timeLeftX - textX - 1.5 * s)
                cg.saveGState()
                cg.clip(to: CGRect(x: textX, y: h - (tTop + titleFontSize * 1.5), width: maxClipW, height: titleFontSize * 2.0))
                titleSz = drawTextTop(candidate, canvasHeight: h, x: titleDrawX, top: tTop, size: titleFontSize, weight: .medium, color: rowTitleColor)
                cg.restoreGState()
            } else {
                titleSz = drawTextTop(row.title, canvasHeight: h, x: titleDrawX, top: tTop, size: titleFontSize, weight: .medium, color: rowTitleColor)
            }

            // Synthetic faint pixel ellipsis dots right after title (Vision omits them; pixel check must catch them)
            if row.drawFaintTitleEllipsis {
                let dotSize = max(2.0, 1.5 * s)
                let dotStep = max(4.0, 3.5 * s)
                let dotBaseX = titleDrawX + titleSz.width + 3.0 * s
                let dotTop = tTop + titleSz.height * 0.72
                let dotColor = layout.dark
                    ? NSColor(white: 0.30, alpha: 1)
                    : NSColor(white: 0.80, alpha: 1)
                for d in 0..<3 {
                    fillTop(
                        cg,
                        canvasHeight: h,
                        x: dotBaseX + CGFloat(d) * dotStep,
                        top: dotTop,
                        width: dotSize,
                        height: dotSize,
                        color: dotColor
                    )
                }
            }

            // Summary text
            let sumSz = drawTextTop(row.summary, canvasHeight: h, x: textX, top: sumTop, size: summaryFontSize, weight: .regular, color: rowSubColor)

            if row.drawFaintSummaryEllipsis {
                let dotSize = max(2.0, 1.5 * s)
                let dotStep = max(4.0, 3.5 * s)
                let dotBaseX = textX + sumSz.width + 3.0 * s
                let dotTop = sumTop + sumSz.height * 0.72
                let dotColor = layout.dark
                    ? NSColor(white: 0.30, alpha: 1)
                    : NSColor(white: 0.80, alpha: 1)
                for d in 0..<3 {
                    fillTop(
                        cg,
                        canvasHeight: h,
                        x: dotBaseX + CGFloat(d) * dotStep,
                        top: dotTop,
                        width: dotSize,
                        height: dotSize,
                        color: dotColor
                    )
                }
            }

            // Unread badge over top-right corner of avatar
            let ax = listLeft + CGFloat(layout.avatarLeftOffset)
            let ay = rTop + avatarMarginY
            let aSize = CGFloat(layout.avatarSize)
            let red = NSColor(red: 250 / 255.0, green: 81 / 255.0, blue: 81 / 255.0, alpha: 1)
            switch row.badge {
            case .none:
                break
            case .muteDot:
                let d = 9 * s
                fillRoundedTop(cg, canvasHeight: h, x: ax + aSize - d * 0.55, top: ay - d * 0.35, width: d, height: d, radius: d * 0.5, color: red)
            case .count(let label):
                let badgeH = 18 * s
                let badgeW = max(badgeH, CGFloat(label.count) * 9.5 * s + 9 * s)
                let bx = min(ax + aSize - badgeW * 0.52, ax + aSize + 7 * s - badgeW)
                let by = ay - badgeH * 0.38
                fillRoundedTop(cg, canvasHeight: h, x: bx, top: by, width: badgeW, height: badgeH, radius: badgeH * 0.5, color: red)
                let bAttrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 12 * s, weight: .semibold),
                    .foregroundColor: NSColor.white,
                ]
                let bSz = (label as NSString).size(withAttributes: bAttrs)
                (label as NSString).draw(
                    at: NSPoint(x: bx + (badgeW - bSz.width) * 0.5, y: h - (by + (badgeH - bSz.height) * 0.5) - bSz.height),
                    withAttributes: bAttrs
                )
            }
        }

        // Re-mask search header area over any scrolled clipped top row (just like real WeChat scroll view clip!)
        if layout.firstRowTop < layout.headerHeight {
            fillTop(cg, canvasHeight: h, x: listLeft, top: 0, width: listW, height: CGFloat(layout.headerHeight), color: sidebarColor)
            fillRoundedTop(cg, canvasHeight: h, x: listLeft + 12 * s, top: searchTop, width: searchW, height: searchH, radius: 5 * s, color: searchFill)
            fillRoundedTop(cg, canvasHeight: h, x: listLeft + 12 * s + searchW + 10 * s, top: searchTop, width: plusSize, height: plusSize, radius: 5 * s, color: searchFill)
            _ = drawTextTop("搜索", canvasHeight: h, x: listLeft + 24 * s, top: searchTop + 4 * s, size: 12 * s, weight: .regular, color: subColor)
            _ = drawTextTop("+", canvasHeight: h, x: listLeft + 12 * s + searchW + 17 * s, top: searchTop + 1 * s, size: 16 * s, weight: .regular, color: subColor)
        }

        // Header horizontal divider under search bar
        if layout.drawHeaderDivider {
            fillTop(cg, canvasHeight: h, x: listLeft, top: CGFloat(layout.headerHeight) - max(1, s * 0.5), width: listW, height: max(1, s), color: dividerColor)
        }

        extraOverlay?(cg, h, layout)

        return try XCTUnwrap(cg.makeImage())
    }

    // MARK: - 1. Typical 2x Retina Light Mode + Selected Row + Toolbar + Body Isolation

    func testTypical2xLightSidebarExtractsInactiveRowsAndSkipsSelectedAndChrome() throws {
        let sensor = makeSensor()
        let layout = LayoutSpec.typical2xLight
        let rows: [SyntheticRowSpec] = [
            SyntheticRowSpec(
                title: "产品研发组",
                summary: "明天上午十点评审新方案",
                timeLabel: "14:32",
                pinned: true,
                badge: .count("3"),
                avatarColor: NSColor(red: 0.24, green: 0.49, blue: 0.80, alpha: 1)
            ),
            SyntheticRowSpec(
                title: "当前选中会话",
                summary: "这条绿底选中行不应被提取",
                timeLabel: "14:28",
                selected: true,
                badge: .none,
                avatarColor: NSColor(red: 0.65, green: 0.36, blue: 0.58, alpha: 1)
            ),
            SyntheticRowSpec(
                title: "架构讨论群",
                summary: "接口文档已经更新到了最新...",
                timeLabel: "昨天",
                mutedIcon: true,
                avatarColor: NSColor(red: 0.82, green: 0.48, blue: 0.24, alpha: 1)
            ),
            SyntheticRowSpec(
                title: "Alice Chen",
                summary: "Sounds good see you at 3pm",
                timeLabel: "星期二",
                badge: .count("12"),
                avatarColor: NSColor(red: 0.32, green: 0.38, blue: 0.68, alpha: 1)
            ),
            SyntheticRowSpec(
                title: "运维值班",
                summary: "部署已经完成",
                timeLabel: "12/28",
                badge: .muteDot,
                mutedIcon: true,
                // Green avatar on an inactive row must NOT be mistaken for a selected green row
                avatarColor: NSColor(red: 0.10, green: 0.68, blue: 0.38, alpha: 1)
            ),
        ]

        let image = try renderSidebarWindow(layout: layout, rows: rows)
        let paneLeft = sensor.detectPaneLeft(cgImage: image, hasSidebar: true)
        let readings = try NativeWeChatOCRSensor.sidebarReadings(in: image, paneLeft: paneLeft)

        XCTAssertEqual(readings.count, 4, "Expected 4 inactive rows (skipping 1 green selected row); got \(readings)")
        guard readings.count == 4 else { return }

        // Row 0: pinned, unread 3, untruncated
        XCTAssertEqual(readings[0].title, "产品研发组")
        XCTAssertTrue(readings[0].summary.contains("评审新方案"), "Unexpected summary: \(readings[0].summary)")
        XCTAssertEqual(readings[0].timeLabel, "14:32")
        XCTAssertEqual(readings[0].unread, 3)
        XCTAssertFalse(readings[0].truncated)

        // Row 2 (green selected row 1 was skipped): muted bell + truncated summary
        XCTAssertEqual(readings[1].title, "架构讨论群")
        XCTAssertTrue(readings[1].summary.contains("接口文档"), "Unexpected summary: \(readings[1].summary)")
        XCTAssertEqual(readings[1].timeLabel, "昨天")
        XCTAssertNil(readings[1].unread)
        XCTAssertTrue(readings[1].truncated)

        // Row 3: unread 12, English summary
        XCTAssertEqual(readings[2].title, "Alice Chen")
        XCTAssertTrue(readings[2].summary.lowercased().contains("sounds good"), "Unexpected summary: \(readings[2].summary)")
        XCTAssertEqual(readings[2].timeLabel, "星期二")
        XCTAssertEqual(readings[2].unread, 12)
        XCTAssertFalse(readings[2].truncated)

        // Row 4: green avatar on inactive row + mute dot (no numeric count)
        XCTAssertEqual(readings[3].title, "运维值班")
        XCTAssertTrue(readings[3].summary.contains("部署"), "Unexpected summary: \(readings[3].summary)")
        XCTAssertEqual(readings[3].timeLabel, "12/28")
        XCTAssertNil(readings[3].unread)
        XCTAssertFalse(readings[3].truncated)

        // Verify neither selected row, toolbar chrome, search field, nor conversation body leaked
        for r in readings {
            XCTAssertFalse(r.title.contains("当前选中会话"))
            XCTAssertFalse(r.title.contains("搜索"))
            XCTAssertFalse(r.title.contains("聊天"))
            XCTAssertFalse(r.title.contains("BODY_HEADER_CANARY"))
            XCTAssertFalse(r.summary.contains("BODY_SECRET_DO_NOT_OCR"))
        }
    }

    // MARK: - 2. Dark Mode 2x and 1x Scale Support

    func testDarkMode2xAnd1xScaleExtraction() throws {
        let sensor = makeSensor()

        // 2x Dark Mode
        let darkRows: [SyntheticRowSpec] = [
            SyntheticRowSpec(
                title: "设计评审",
                summary: "深色模式切图已经上传",
                timeLabel: "09:15",
                pinned: true,
                badge: .count("5")
            ),
            SyntheticRowSpec(
                title: "暗色选中群",
                summary: "深色模式选中行必须跳过",
                timeLabel: "09:10",
                selected: true
            ),
            SyntheticRowSpec(
                title: "发布协同",
                summary: "请确认一下回归测试清单...",
                timeLabel: "昨天",
                mutedIcon: true
            ),
        ]
        let darkImg = try renderSidebarWindow(layout: .typical2xDark, rows: darkRows)
        let darkPaneLeft = sensor.detectPaneLeft(cgImage: darkImg, hasSidebar: true)
        let darkReadings = try NativeWeChatOCRSensor.sidebarReadings(in: darkImg, paneLeft: darkPaneLeft)

        XCTAssertEqual(darkReadings.count, 2, "Expected 2 inactive rows in dark mode; got \(darkReadings)")
        if darkReadings.count == 2 {
            XCTAssertEqual(darkReadings[0].title, "设计评审")
            XCTAssertEqual(darkReadings[0].timeLabel, "09:15")
            XCTAssertEqual(darkReadings[0].unread, 5)
            XCTAssertFalse(darkReadings[0].truncated)

            XCTAssertEqual(darkReadings[1].title, "发布协同")
            XCTAssertEqual(darkReadings[1].timeLabel, "昨天")
            XCTAssertNil(darkReadings[1].unread)
            XCTAssertTrue(darkReadings[1].truncated)
        }

        // 1x Light Mode
        let rows1x: [SyntheticRowSpec] = [
            SyntheticRowSpec(
                title: "测试小队",
                summary: "一倍屏下预览文字正常识别",
                timeLabel: "11:20",
                badge: .count("7")
            ),
            SyntheticRowSpec(
                title: "选中行一倍屏",
                summary: "一倍屏选中行跳过",
                timeLabel: "11:05",
                selected: true
            ),
            SyntheticRowSpec(
                title: "文档同步",
                summary: "这里是一段普通截断的摘要...",
                timeLabel: "昨天",
                mutedIcon: true
            ),
        ]
        let img1x = try renderSidebarWindow(layout: .typical1xLight, rows: rows1x)
        let paneLeft1x = Double(LayoutSpec.typical1xLight.sidebarRight + 2) / Double(LayoutSpec.typical1xLight.width)
        XCTAssertNotNil(SidebarDelivery.fingerprint(img1x, pane: paneLeft1x),
                        "Extraction cannot run if delivery silently rejects a standard 1x sidebar")
        XCTAssertNil(SidebarDelivery.fingerprint(img1x, pane: .nan))
        XCTAssertNil(SidebarDelivery.fingerprint(img1x, pane: 0.95))
        let readings1x = try NativeWeChatOCRSensor.sidebarReadings(in: img1x, paneLeft: paneLeft1x)

        XCTAssertEqual(readings1x.count, 2, "Expected 2 inactive rows at 1x scale; got \(readings1x)")
        if readings1x.count == 2 {
            XCTAssertEqual(readings1x[0].title, "测试小队")
            XCTAssertEqual(readings1x[0].timeLabel, "11:20")
            XCTAssertEqual(readings1x[0].unread, 7)
            XCTAssertFalse(readings1x[0].truncated)

            XCTAssertEqual(readings1x[1].title, "文档同步")
            XCTAssertEqual(readings1x[1].timeLabel, "昨天")
            XCTAssertTrue(readings1x[1].truncated)
        }
    }

    // MARK: - 3. Conservative Truncated Title Rejection (incl. OCR Omitting Ellipsis) & Truncated Summary Flag

    func testTruncatedTitlesRejectedConservativelyAndTruncatedSummariesFlagged() throws {
        let sensor = makeSensor()
        let rows: [SyntheticRowSpec] = [
            // Row 0: Explicit ASCII ellipsis in title -> MUST REJECT
            SyntheticRowSpec(
                title: "核心战略项目...",
                summary: "这是一条正常预览",
                timeLabel: "15:01"
            ),
            // Row 1: Explicit Unicode ellipsis in title -> MUST REJECT
            SyntheticRowSpec(
                title: "年度预算审批…",
                summary: "也是一条正常预览",
                timeLabel: "15:00"
            ),
            // Row 2: Visually drawn ellipsis dots right after title (even if Vision omits ellipsis) -> MUST REJECT
            SyntheticRowSpec(
                title: "机密讨论组",
                summary: "像素级省略号测试",
                timeLabel: "14:55",
                drawFaintTitleEllipsis: true
            ),
            // Row 3: Title hard-clipped right against timestamp -> MUST REJECT
            SyntheticRowSpec(
                title: "贴边截断名称",
                summary: "标题贴近时间戳",
                timeLabel: "14:50",
                hardClipTitleToTimestamp: true
            ),
            // Row 4: Valid title ending in "一" (control: horizontal stroke must NOT false-positive as ellipsis!)
            SyntheticRowSpec(
                title: "研发一部一",
                summary: "普通完整摘要内容。",
                timeLabel: "14:40"
            ),
            // Row 5: Valid title with pixel-level omitted-ellipsis summary -> MUST ACCEPT with truncated=true
            SyntheticRowSpec(
                title: "产品设计组",
                summary: "待会把原型稿发到群里",
                timeLabel: "14:35",
                drawFaintSummaryEllipsis: true
            ),
            // Row 6: Valid longer title with numeric token + comfortable gap before timestamp -> MUST ACCEPT
            SyntheticRowSpec(
                title: "Team 2026 Review",
                summary: "Sprint notes updated",
                timeLabel: "14:20"
            ),
        ]

        let image = try renderSidebarWindow(layout: .typical2xLight, rows: rows)
        let paneLeft = sensor.detectPaneLeft(cgImage: image, hasSidebar: true)

        // Confirm raw Vision actually omits the faint pixel ellipsis on Row 2 ("机密讨论组") so our
        // rejection proves pixel-level ellipsis detection rather than text punctuation matching.
        let row2Crop = try XCTUnwrap(image.cropping(to: CGRect(x: 256, y: 136 + 2 * 160, width: 440, height: 86)))
        var rawRow2Texts: [String] = []
        let rawReq = VNRecognizeTextRequest { req, _ in
            for obs in (req.results as? [VNRecognizedTextObservation]) ?? [] {
                if let top = obs.topCandidates(1).first { rawRow2Texts.append(top.string) }
            }
        }
        rawReq.recognitionLevel = .accurate
        rawReq.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        rawReq.usesLanguageCorrection = true
        try VNImageRequestHandler(cgImage: row2Crop, orientation: .up, options: [:]).perform([rawReq])
        XCTAssertTrue(
            rawRow2Texts.contains("机密讨论组"),
            "Fixture must verify Vision omits the faint ellipsis on Row 2; raw Vision returned \(rawRow2Texts)"
        )

        let readings = try NativeWeChatOCRSensor.sidebarReadings(in: image, paneLeft: paneLeft)

        XCTAssertEqual(readings.count, 3, "Only the 3 untruncated titles should pass; got \(readings)")
        guard readings.count == 3 else { return }

        XCTAssertEqual(readings[0].title, "研发一部一")
        XCTAssertFalse(readings[0].truncated)

        XCTAssertEqual(readings[1].title, "产品设计组")
        XCTAssertTrue(readings[1].truncated, "Summary with Vision-omitted pixel ellipsis must be flagged truncated")

        XCTAssertEqual(readings[2].title, "Team 2026 Review")
        XCTAssertEqual(readings[2].timeLabel, "14:20")
        XCTAssertFalse(readings[2].truncated)
    }

    // MARK: - 4. Skip No-Avatar Header, Search Field, Popup Overlay, Standalone Popup, and Partial Clipped Rows

    func testSkipsNoAvatarHeaderPopupOverlayAndPartialClippedRows() throws {
        let sensor = makeSensor()

        // A. No-avatar banner below search bar + popup overlay covering rows 1..2 + clipped bottom row
        let layout = LayoutSpec(
            width: 2400,
            height: 980, // 136 header + 76 banner + 4 * 160 = 852; row 4 starts at 852..1012 -> CLIPPED at 980!
            railWidth: 120,
            sidebarRight: 718,
            headerHeight: 136,
            rowHeight: 160,
            firstRowTop: 136,
            avatarLeftOffset: 24,
            avatarSize: 100,
            textLeftOffset: 144,
            rightMargin: 26,
            scale: 2.0,
            dark: false,
            drawHeaderDivider: true,
            drawRailDivider: true
        )

        let rows: [SyntheticRowSpec] = [
            SyntheticRowSpec(title: "可见首行", summary: "顶部无头像横幅之后的完整行", timeLabel: "16:10"),
            SyntheticRowSpec(title: "弹窗遮挡行甲", summary: "被右键菜单覆盖不应提取", timeLabel: "16:05"),
            SyntheticRowSpec(title: "弹窗遮挡行乙", summary: "同样被右键菜单覆盖", timeLabel: "16:00"),
            SyntheticRowSpec(title: "可见末行", summary: "弹窗下方的完整行", timeLabel: "15:55"),
            SyntheticRowSpec(title: "底部残缺行", summary: "被窗口底部截断不应提取", timeLabel: "15:50"),
        ]

        let imageWithPopup = try renderSidebarWindow(
            layout: layout,
            rows: rows,
            noAvatarBannerText: "Windows 微信已登录",
            bannerHeight: 76
        ) { cg, h, spec in
            // Floating right-click context menu popup covering rows 1 and 2 (y = 380..690, x = 290..620)
            let popX: CGFloat = 290
            let popTop: CGFloat = 380
            let popW: CGFloat = 330
            let popH: CGFloat = 300
            let rect = CGRect(x: popX, y: h - popTop - popH, width: popW, height: popH)
            cg.setFillColor(NSColor.white.cgColor)
            cg.fill(rect)
            cg.setStrokeColor(NSColor(white: 0.72, alpha: 1).cgColor)
            cg.setLineWidth(3)
            cg.stroke(rect)

            let menuItems = ["置顶", "标为未读", "消息免打扰", "删除聊天"]
            for (i, label) in menuItems.enumerated() {
                _ = self.drawTextTop(
                    label,
                    canvasHeight: h,
                    x: popX + 28,
                    top: popTop + 26 + CGFloat(i) * 66,
                    size: 26,
                    weight: .regular,
                    color: .black
                )
            }
        }

        let paneLeft = sensor.detectPaneLeft(cgImage: imageWithPopup, hasSidebar: true)
        let readings = try NativeWeChatOCRSensor.sidebarReadings(in: imageWithPopup, paneLeft: paneLeft)

        XCTAssertEqual(readings.map(\.title), ["可见首行", "可见末行"], "Should skip banner, popup-occluded rows, and bottom clipped row; got \(readings)")

        // B. Top-clipped scrolled row (firstRowTop shifted up under header by 70px)
        let scrolledLayout = LayoutSpec(
            width: 2400,
            height: 760,
            railWidth: 120,
            sidebarRight: 718,
            headerHeight: 136,
            rowHeight: 160,
            firstRowTop: 66, // Row 0 spans y=66..226 (top 70px clipped by header!), Row 1 spans 226..386 (complete)
            avatarLeftOffset: 24,
            avatarSize: 100,
            textLeftOffset: 144,
            rightMargin: 26,
            scale: 2.0,
            dark: false,
            drawHeaderDivider: true,
            drawRailDivider: true
        )
        let scrolledRows: [SyntheticRowSpec] = [
            SyntheticRowSpec(title: "顶部残缺行", summary: "上半截被搜索栏裁切", timeLabel: "17:00"),
            SyntheticRowSpec(title: "完整中间行", summary: "完整显示在视口内", timeLabel: "16:45"),
        ]
        let scrolledImg = try renderSidebarWindow(layout: scrolledLayout, rows: scrolledRows)
        let scrolledPaneLeft = sensor.detectPaneLeft(cgImage: scrolledImg, hasSidebar: true)
        let scrolledReadings = try NativeWeChatOCRSensor.sidebarReadings(in: scrolledImg, paneLeft: scrolledPaneLeft)

        XCTAssertEqual(scrolledReadings.map(\.title), ["完整中间行"], "Top-clipped row must be skipped; got \(scrolledReadings)")

        // C. Standalone single-pane / popup window (paneLeft <= 0.03) -> returns []
        let standaloneReadings = try NativeWeChatOCRSensor.sidebarReadings(in: scrolledImg, paneLeft: 0.02)
        XCTAssertTrue(standaloneReadings.isEmpty)

        // D. Standalone modal popup dialog (no main-window chat list rows) even with mid paneLeft -> returns []
        let popupCtx = try XCTUnwrap(CGContext(
            data: nil, width: 900, height: 640, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        popupCtx.setFillColor(NSColor.white.cgColor)
        popupCtx.fill(CGRect(x: 0, y: 0, width: 900, height: 640))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: popupCtx, flipped: false)
        _ = drawTextTop("转发给", canvasHeight: 640, x: 28, top: 24, size: 28, weight: .semibold, color: .black)
        for idx in 0..<4 {
            _ = drawTextTop("联系人选项\(idx + 1)", canvasHeight: 640, x: 32, top: 120 + CGFloat(idx) * 80, size: 24, weight: .regular, color: .black)
        }
        NSGraphicsContext.restoreGraphicsState()
        let popupImg = try XCTUnwrap(popupCtx.makeImage())
        XCTAssertTrue(try NativeWeChatOCRSensor.sidebarReadings(in: popupImg, paneLeft: 0.35).isEmpty)
    }

    // MARK: - 7. Unread Badge Digits (incl. 5, 6, 9, 99+) and 1x Dark Mode

    func testUnreadBadgeDigitsAnd1xDarkMode() throws {
        let sensor = makeSensor()
        let badgeRows: [SyntheticRowSpec] = [
            SyntheticRowSpec(title: "甲组", summary: "[图片]", timeLabel: "10:01", badge: .count("5")),
            SyntheticRowSpec(title: "乙组", summary: "未读六条", timeLabel: "10:02", badge: .count("6")),
            SyntheticRowSpec(title: "丙组", summary: "未读九条", timeLabel: "10:03", badge: .count("9")),
            SyntheticRowSpec(title: "丁组", summary: "未读九十九加", timeLabel: "10:04", badge: .count("99+")),
        ]
        let badgeImg = try renderSidebarWindow(layout: .typical2xLight, rows: badgeRows)
        let badgePaneLeft = sensor.detectPaneLeft(cgImage: badgeImg, hasSidebar: true)
        let badgeReadings = try NativeWeChatOCRSensor.sidebarReadings(in: badgeImg, paneLeft: badgePaneLeft)
        XCTAssertEqual(badgeReadings.map(\.unread), [5, 6, 9, 99], "Unread badge digits failed; got \(badgeReadings)")
        XCTAssertTrue(badgeReadings.first?.summary.contains("图片") == true, "Bracketed media summary should survive; got \(String(describing: badgeReadings.first?.summary))")

        // 1x Dark Mode with truncated title control
        let dark1xLayout = LayoutSpec(
            width: 1512,
            height: 949,
            railWidth: 60,
            sidebarRight: 359,
            headerHeight: 68,
            rowHeight: 80,
            firstRowTop: 68,
            avatarLeftOffset: 12,
            avatarSize: 50,
            textLeftOffset: 72,
            rightMargin: 13,
            scale: 1.0,
            dark: true,
            drawHeaderDivider: true,
            drawRailDivider: true
        )
        let dark1xRows: [SyntheticRowSpec] = [
            SyntheticRowSpec(title: "夜间值班", summary: "一切运行平稳", timeLabel: "23:45", badge: .count("6")),
            SyntheticRowSpec(title: "夜间截断群", summary: "被省略号截断", timeLabel: "23:40", drawFaintTitleEllipsis: true),
            SyntheticRowSpec(title: "暗色一倍选中", summary: "必须跳过", timeLabel: "23:30", selected: true),
        ]
        let dark1xImg = try renderSidebarWindow(layout: dark1xLayout, rows: dark1xRows)
        let dark1xPaneLeft = Double(dark1xLayout.sidebarRight + 2) / Double(dark1xLayout.width)
        let dark1xReadings = try NativeWeChatOCRSensor.sidebarReadings(in: dark1xImg, paneLeft: dark1xPaneLeft)
        XCTAssertEqual(dark1xReadings.count, 1, "Expected only 1 valid inactive row in 1x dark mode; got \(dark1xReadings)")
        if let only = dark1xReadings.first {
            XCTAssertEqual(only.title, "夜间值班")
            XCTAssertEqual(only.timeLabel, "23:45")
            XCTAssertEqual(only.unread, 6)
            XCTAssertFalse(only.truncated)
        }
    }

    // MARK: - 5. Variable Layout & Inset Selected Row

    func testVariableSidebarLayoutsAndInsetSelectedRow() throws {
        let sensor = makeSensor()

        // Compact narrower sidebar (460px wide) with shorter 136px row height, 84x84 avatars, and inset green card
        let compactLayout = LayoutSpec(
            width: 1920,
            height: 1200,
            railWidth: 112,
            sidebarRight: 580,
            headerHeight: 118,
            rowHeight: 136,
            firstRowTop: 118,
            avatarLeftOffset: 20,
            avatarSize: 84,
            textLeftOffset: 122,
            rightMargin: 20,
            scale: 2.0,
            dark: false,
            drawHeaderDivider: true,
            drawRailDivider: true
        )
        let compactRows: [SyntheticRowSpec] = [
            SyntheticRowSpec(title: "前端小组", summary: "构建已经通过", timeLabel: "10:05", badge: .count("1")),
            SyntheticRowSpec(title: "圆角选中行", summary: "圆角绿卡同样跳过", timeLabel: "09:50", selected: true, insetSelected: true),
            SyntheticRowSpec(title: "后端接口", summary: "新的字段规范发你了", timeLabel: "昨天"),
        ]
        let compactImg = try renderSidebarWindow(layout: compactLayout, rows: compactRows)
        let compactPaneLeft = sensor.detectPaneLeft(cgImage: compactImg, hasSidebar: true)
        let compactReadings = try NativeWeChatOCRSensor.sidebarReadings(in: compactImg, paneLeft: compactPaneLeft)

        XCTAssertEqual(compactReadings.count, 2, "Expected 2 rows on compact variable layout; got \(compactReadings)")
        if compactReadings.count == 2 {
            XCTAssertEqual(compactReadings[0].title, "前端小组")
            XCTAssertEqual(compactReadings[0].unread, 1)
            XCTAssertEqual(compactReadings[1].title, "后端接口")
            XCTAssertEqual(compactReadings[1].timeLabel, "昨天")
        }

        // Wide sidebar (820px right edge) with seamless rail (no rail divider) and taller 172px row height
        let wideLayout = LayoutSpec(
            width: 2560,
            height: 1440,
            railWidth: 128,
            sidebarRight: 860,
            headerHeight: 144,
            rowHeight: 172,
            firstRowTop: 144,
            avatarLeftOffset: 26,
            avatarSize: 104,
            textLeftOffset: 152,
            rightMargin: 28,
            scale: 2.0,
            dark: false,
            drawHeaderDivider: false,
            drawRailDivider: false
        )
        let wideRows: [SyntheticRowSpec] = [
            SyntheticRowSpec(title: "宽侧栏群聊", summary: "宽侧栏布局下的完整预览", timeLabel: "2026/12/28"),
            SyntheticRowSpec(title: "宽侧栏选中", summary: "必须跳过", timeLabel: "2026/12/27", selected: true),
            SyntheticRowSpec(title: "数据平台", summary: "指标看板已刷新", timeLabel: "12月26日"),
        ]
        let wideImg = try renderSidebarWindow(layout: wideLayout, rows: wideRows)
        let widePaneLeft = sensor.detectPaneLeft(cgImage: wideImg, hasSidebar: true)
        let wideReadings = try NativeWeChatOCRSensor.sidebarReadings(in: wideImg, paneLeft: widePaneLeft)

        XCTAssertEqual(wideReadings.map(\.title), ["宽侧栏群聊", "数据平台"], "Wide variable layout failed; got \(wideReadings)")
    }

    // MARK: - 6. Boundedness, Body Non-OCR Isolation, and Invalid Inputs

    func testBoundednessAndNeverOCRsConversationBody() throws {
        // A. Invalid paneLeft values and tiny images fail closed
        let smallCtx = try XCTUnwrap(CGContext(
            data: nil, width: 120, height: 120, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let tinyImg = try XCTUnwrap(smallCtx.makeImage())
        XCTAssertTrue(try NativeWeChatOCRSensor.sidebarReadings(in: tinyImg, paneLeft: 0.25).isEmpty)

        let baseImg = try renderSidebarWindow(
            layout: .typical2xLight,
            rows: [SyntheticRowSpec(title: "测试群", summary: "正常消息", timeLabel: "12:00")]
        )
        for badPaneLeft in [-0.2, 0.0, 0.02, 0.85, 1.2, Double.nan, Double.infinity] {
            XCTAssertTrue(
                try NativeWeChatOCRSensor.sidebarReadings(in: baseImg, paneLeft: badPaneLeft).isEmpty,
                "Invalid paneLeft \(badPaneLeft) must return empty"
            )
        }

        // B. Physical body isolation proof: sidebar left of paneLeft is EMPTY, while a full fake sidebar
        //    with avatars/titles/timestamps is drawn inside the conversation body (right of paneLeft).
        let isolationImg = try renderSidebarWindow(
            layout: .typical2xLight,
            rows: []
        ) { cg, h, spec in
            // Draw a realistic fake chat row completely inside the conversation body (x > sidebarRight)
            let bodyStart = CGFloat(spec.sidebarRight + 80)
            self.fillRoundedTop(cg, canvasHeight: h, x: bodyStart, top: 200, width: 100, height: 100, radius: 12, color: .systemBlue)
            _ = self.drawTextTop("BODY_FAKE_CHAT", canvasHeight: h, x: bodyStart + 120, top: 204, size: 31, weight: .medium, color: .black)
            _ = self.drawTextTop("18:45", canvasHeight: h, x: bodyStart + 440, top: 210, size: 24, weight: .regular, color: .gray)
            _ = self.drawTextTop("BODY_FAKE_SUMMARY", canvasHeight: h, x: bodyStart + 120, top: 266, size: 26, weight: .regular, color: .gray)
        }
        let exactPaneLeft = Double(LayoutSpec.typical2xLight.sidebarRight) / Double(LayoutSpec.typical2xLight.width)
        let isolatedReadings = try NativeWeChatOCRSensor.sidebarReadings(in: isolationImg, paneLeft: exactPaneLeft)
        XCTAssertTrue(isolatedReadings.isEmpty, "Must never OCR anything right of paneLeft; got \(isolatedReadings)")

        // C. Tall sidebar with 45 rows stays bounded (<= 40 readings)
        let tallLayout = LayoutSpec(
            width: 1600,
            height: 7500, // fits 45 rows of 160px
            railWidth: 120,
            sidebarRight: 718,
            headerHeight: 136,
            rowHeight: 160,
            firstRowTop: 136,
            avatarLeftOffset: 24,
            avatarSize: 100,
            textLeftOffset: 144,
            rightMargin: 26,
            scale: 2.0,
            dark: false,
            drawHeaderDivider: true,
            drawRailDivider: true
        )
        let manyRows = (0..<45).map { idx in
            SyntheticRowSpec(
                title: "项目小组\(idx + 1)",
                summary: "第\(idx + 1)条进度同步",
                timeLabel: "10:\(String(format: "%02d", idx % 60))"
            )
        }
        let tallImg = try renderSidebarWindow(layout: tallLayout, rows: manyRows)
        let tallPaneLeft = Double(tallLayout.sidebarRight + 2) / Double(tallLayout.width)
        let tallReadings = try NativeWeChatOCRSensor.sidebarReadings(in: tallImg, paneLeft: tallPaneLeft)
        XCTAssertGreaterThan(tallReadings.count, 0)
        XCTAssertLessThanOrEqual(tallReadings.count, 40, "Sidebar extraction must be strictly bounded")
    }

    // MARK: - 8. Hard-Clipped Titles With Internal Punctuation/Spaces (incl. Dunhao)

    func testHardClippedTitlesWithInternalPunctuationAndSpacesRejected() throws {
        let sensor = makeSensor()

        // 2x narrow sidebar where hard-clipped titles collide right against timestamps
        let layout2x = LayoutSpec(
            width: 2400,
            height: 1600,
            railWidth: 120,
            sidebarRight: 640,
            headerHeight: 136,
            rowHeight: 160,
            firstRowTop: 136,
            avatarLeftOffset: 24,
            avatarSize: 100,
            textLeftOffset: 144,
            rightMargin: 26,
            scale: 2.0,
            dark: false,
            drawHeaderDivider: true,
            drawRailDivider: true
        )
        let rows2x: [SyntheticRowSpec] = [
            // Hard-clipped CJK title with dunhao ("、") -> MUST REJECT
            SyntheticRowSpec(
                title: "核心研发、跨部门协作委员会",
                summary: "顿号宽间隔硬裁切测试",
                timeLabel: "14:30",
                hardClipTitleToTimestamp: true,
                hardClipExactTitle: true
            ),
            // Hard-clipped multi-word English title with double space -> MUST REJECT
            SyntheticRowSpec(
                title: "Alpha  Beta  GammaDeltaEpsilon",
                summary: "Spaced English hard clip test",
                timeLabel: "14:28",
                hardClipTitleToTimestamp: true,
                hardClipExactTitle: true
            ),
            // Hard-clipped CJK title with fullwidth space -> MUST REJECT
            SyntheticRowSpec(
                title: "产品部\u{3000}核心架构讨论委员会",
                summary: "全角空格硬裁切测试",
                timeLabel: "14:26",
                hardClipTitleToTimestamp: true,
                hardClipExactTitle: true
            ),
            // Hard-clipped CJK title with Chinese comma ("，") -> MUST REJECT
            SyntheticRowSpec(
                title: "项目组，跨部门协作讨论委员会",
                summary: "中文逗号硬裁切测试",
                timeLabel: "14:24",
                hardClipTitleToTimestamp: true,
                hardClipExactTitle: true
            ),
            // Dunhao title with Vision-omitted faint ellipsis -> MUST REJECT
            SyntheticRowSpec(
                title: "核心研发、讨论组",
                summary: "顿号配弱省略号测试",
                timeLabel: "14:22",
                drawFaintTitleEllipsis: true
            ),
            // Negative control 1: unclipped dunhao title with comfortable gap -> MUST ACCEPT
            SyntheticRowSpec(
                title: "核心研发、跨部门",
                summary: "完整顿号标题对照",
                timeLabel: "14:20"
            ),
            // Negative control 2: unclipped multi-word English title -> MUST ACCEPT
            SyntheticRowSpec(
                title: "Alpha Beta",
                summary: "Complete spaced title control",
                timeLabel: "14:15"
            ),
            // Negative control 3: unclipped dunhao title with CJK timestamp ("昨天") -> MUST ACCEPT
            SyntheticRowSpec(
                title: "研发、运维值班",
                summary: "中文时间戳完整对照",
                timeLabel: "昨天"
            ),
        ]
        let img2x = try renderSidebarWindow(layout: layout2x, rows: rows2x)
        let pane2x = sensor.detectPaneLeft(cgImage: img2x, hasSidebar: true)
        let readings2x = try NativeWeChatOCRSensor.sidebarReadings(in: img2x, paneLeft: pane2x)
        XCTAssertEqual(
            readings2x.map(\.title),
            ["核心研发、跨部门", "Alpha Beta", "研发、运维值班"],
            "Hard-clipped titles with internal punctuation/spaces must be rejected while complete controls pass; got \(readings2x)"
        )

        // 1x narrow sidebar with dunhao hard-clipped title + complete control
        let layout1x = LayoutSpec(
            width: 1200,
            height: 600,
            railWidth: 60,
            sidebarRight: 320,
            headerHeight: 68,
            rowHeight: 80,
            firstRowTop: 68,
            avatarLeftOffset: 12,
            avatarSize: 50,
            textLeftOffset: 72,
            rightMargin: 13,
            scale: 1.0,
            dark: false,
            drawHeaderDivider: true,
            drawRailDivider: true
        )
        let rows1x: [SyntheticRowSpec] = [
            SyntheticRowSpec(
                title: "核心研发、跨部门协作委员会",
                summary: "一倍屏顿号硬裁切测试",
                timeLabel: "14:30",
                hardClipTitleToTimestamp: true,
                hardClipExactTitle: true
            ),
            SyntheticRowSpec(
                title: "核心研发、跨部门",
                summary: "一倍屏完整标题对照",
                timeLabel: "14:20"
            ),
        ]
        let img1x = try renderSidebarWindow(layout: layout1x, rows: rows1x)
        let pane1x = Double(layout1x.sidebarRight + 2) / Double(layout1x.width)
        let readings1x = try NativeWeChatOCRSensor.sidebarReadings(in: img1x, paneLeft: pane1x)
        XCTAssertEqual(
            readings1x.map(\.title),
            ["核心研发、跨部门"],
            "1x hard-clipped dunhao title must be rejected while complete control passes; got \(readings1x)"
        )
    }

    // MARK: - 9. Dim & Unfocused Selected Rows vs Pinned, Gray, and Dark Themes

    func testDimAndUnfocusedSelectedRowsSkippedWithoutDroppingPinnedOrDarkRows() throws {
        let sensor = makeSensor()

        // A. Light mode 2x: keep pinned & normal; skip unfocused gray, inset gray, and muted light-green selected rows
        let lightRows: [SyntheticRowSpec] = [
            SyntheticRowSpec(title: "浅色置顶群", summary: "置顶浅灰行应保留", timeLabel: "14:40", pinned: true),
            SyntheticRowSpec(title: "浅色普通群", summary: "普通未选中行应保留", timeLabel: "14:35"),
            SyntheticRowSpec(
                title: "浅色灰底选中",
                summary: "焦点移至输入框时的灰底选中",
                timeLabel: "14:30",
                selected: true,
                selectedColor: NSColor(red: 217 / 255.0, green: 217 / 255.0, blue: 217 / 255.0, alpha: 1)
            ),
            SyntheticRowSpec(
                title: "圆角灰卡选中",
                summary: "圆角内嵌灰底选中行",
                timeLabel: "14:25",
                selected: true,
                selectedColor: NSColor(red: 217 / 255.0, green: 217 / 255.0, blue: 217 / 255.0, alpha: 1),
                insetSelected: true
            ),
            SyntheticRowSpec(
                title: "淡绿选中行",
                summary: "低饱和淡绿选中行",
                timeLabel: "14:20",
                selected: true,
                selectedColor: NSColor(red: 207 / 255.0, green: 229 / 255.0, blue: 216 / 255.0, alpha: 1)
            ),
        ]
        let lightImg = try renderSidebarWindow(layout: .typical2xLight, rows: lightRows)
        let lightReadings = try NativeWeChatOCRSensor.sidebarReadings(
            in: lightImg,
            paneLeft: sensor.detectPaneLeft(cgImage: lightImg, hasSidebar: true)
        )
        XCTAssertEqual(
            lightReadings.map(\.title),
            ["浅色置顶群", "浅色普通群"],
            "Light mode must skip gray & muted-green selected rows while keeping pinned & normal rows; got \(lightReadings)"
        )

        // B. Dark mode 2x: keep pinned, normal & green-avatar inactive; skip muted dark-green (#263B32, #1F382C),
        //    unfocused dark-gray (#3A3A3A), and tinted blue accent (#283E52) selected rows
        let darkRows: [SyntheticRowSpec] = [
            SyntheticRowSpec(title: "深色置顶群", summary: "深色置顶行应保留", timeLabel: "22:20", pinned: true),
            SyntheticRowSpec(
                title: "深色绿头像",
                summary: "深色普通绿头像行应保留",
                timeLabel: "22:15",
                avatarColor: NSColor(red: 0.10, green: 0.68, blue: 0.38, alpha: 1)
            ),
            SyntheticRowSpec(
                title: "暗绿选中甲",
                summary: "低亮度暗绿选中行",
                timeLabel: "22:10",
                selected: true,
                selectedColor: NSColor(red: 38 / 255.0, green: 59 / 255.0, blue: 50 / 255.0, alpha: 1)
            ),
            SyntheticRowSpec(
                title: "暗绿选中乙",
                summary: "更暗绿选中行",
                timeLabel: "22:08",
                selected: true,
                selectedColor: NSColor(red: 31 / 255.0, green: 56 / 255.0, blue: 44 / 255.0, alpha: 1)
            ),
            SyntheticRowSpec(
                title: "深灰选中行",
                summary: "深色灰底选中行",
                timeLabel: "22:05",
                selected: true,
                selectedColor: NSColor(red: 58 / 255.0, green: 58 / 255.0, blue: 58 / 255.0, alpha: 1)
            ),
            SyntheticRowSpec(
                title: "暗蓝选中行",
                summary: "深色蓝调选中行",
                timeLabel: "22:02",
                selected: true,
                selectedColor: NSColor(red: 40 / 255.0, green: 62 / 255.0, blue: 82 / 255.0, alpha: 1)
            ),
        ]
        let darkImg = try renderSidebarWindow(layout: .typical2xDark, rows: darkRows)
        let darkReadings = try NativeWeChatOCRSensor.sidebarReadings(
            in: darkImg,
            paneLeft: sensor.detectPaneLeft(cgImage: darkImg, hasSidebar: true)
        )
        XCTAssertEqual(
            darkReadings.map(\.title),
            ["深色置顶群", "深色绿头像"],
            "Dark mode must skip dim green, gray & blue selected rows while keeping pinned & normal rows; got \(darkReadings)"
        )

        // C. Majority-pinned dark mode 2x: 3 pinned + 1 normal kept, 1 gray selected skipped
        let majPinnedDark: [SyntheticRowSpec] = [
            SyntheticRowSpec(title: "置顶一号", summary: "第一条置顶消息", timeLabel: "21:30", pinned: true),
            SyntheticRowSpec(title: "置顶二号", summary: "第二条置顶消息", timeLabel: "21:25", pinned: true),
            SyntheticRowSpec(title: "置顶三号", summary: "第三条置顶消息", timeLabel: "21:20", pinned: true),
            SyntheticRowSpec(title: "常规未置顶", summary: "普通暗色底行", timeLabel: "21:15"),
            SyntheticRowSpec(
                title: "多数置顶灰选",
                summary: "灰底选中必须跳过",
                timeLabel: "21:10",
                selected: true,
                selectedColor: NSColor(red: 58 / 255.0, green: 58 / 255.0, blue: 58 / 255.0, alpha: 1)
            ),
        ]
        let majPinnedImg = try renderSidebarWindow(layout: .typical2xDark, rows: majPinnedDark)
        let majPinnedReadings = try NativeWeChatOCRSensor.sidebarReadings(
            in: majPinnedImg,
            paneLeft: sensor.detectPaneLeft(cgImage: majPinnedImg, hasSidebar: true)
        )
        XCTAssertEqual(
            majPinnedReadings.map(\.title),
            ["置顶一号", "置顶二号", "置顶三号", "常规未置顶"],
            "Majority-pinned dark mode must still drop gray selected row without dropping pinned or normal rows; got \(majPinnedReadings)"
        )

        // D. Gray-tinted light theme control: ordinary gray sidebar (#E5E5E5) + pinned (#D8D8D8) must NOT be generically dropped
        let grayThemeRows: [SyntheticRowSpec] = [
            SyntheticRowSpec(title: "灰主题置顶", summary: "灰色主题置顶行", timeLabel: "16:10", pinned: true),
            SyntheticRowSpec(title: "灰主题常规", summary: "灰色主题常规行", timeLabel: "16:05"),
        ]
        let grayThemeImg = try renderSidebarWindow(
            layout: .typical2xLight,
            rows: grayThemeRows,
            sidebarColorOverride: NSColor(red: 229 / 255.0, green: 229 / 255.0, blue: 229 / 255.0, alpha: 1),
            pinnedColorOverride: NSColor(red: 216 / 255.0, green: 216 / 255.0, blue: 216 / 255.0, alpha: 1)
        )
        let grayThemeReadings = try NativeWeChatOCRSensor.sidebarReadings(
            in: grayThemeImg,
            paneLeft: sensor.detectPaneLeft(cgImage: grayThemeImg, hasSidebar: true)
        )
        XCTAssertEqual(
            grayThemeReadings.map(\.title),
            ["灰主题置顶", "灰主题常规"],
            "Ordinary neutral gray theme must not be dropped; got \(grayThemeReadings)"
        )

        // E. 1x Dark mode with pinned, normal, muted dark-green selected, and unfocused dark-gray selected
        let dark1xLayout = LayoutSpec(
            width: 1512,
            height: 949,
            railWidth: 60,
            sidebarRight: 359,
            headerHeight: 68,
            rowHeight: 80,
            firstRowTop: 68,
            avatarLeftOffset: 12,
            avatarSize: 50,
            textLeftOffset: 72,
            rightMargin: 13,
            scale: 1.0,
            dark: true,
            drawHeaderDivider: true,
            drawRailDivider: true
        )
        let dark1xRows: [SyntheticRowSpec] = [
            SyntheticRowSpec(title: "一倍暗置顶", summary: "一倍屏置顶保留", timeLabel: "23:10", pinned: true),
            SyntheticRowSpec(title: "一倍暗常规", summary: "一倍屏常规保留", timeLabel: "23:05"),
            SyntheticRowSpec(
                title: "一倍暗绿选",
                summary: "一倍屏暗绿跳过",
                timeLabel: "23:02",
                selected: true,
                selectedColor: NSColor(red: 38 / 255.0, green: 59 / 255.0, blue: 50 / 255.0, alpha: 1)
            ),
            SyntheticRowSpec(
                title: "一倍暗灰选",
                summary: "一倍屏暗灰跳过",
                timeLabel: "23:00",
                selected: true,
                selectedColor: NSColor(red: 58 / 255.0, green: 58 / 255.0, blue: 58 / 255.0, alpha: 1)
            ),
        ]
        let dark1xImg = try renderSidebarWindow(layout: dark1xLayout, rows: dark1xRows)
        let dark1xReadings = try NativeWeChatOCRSensor.sidebarReadings(
            in: dark1xImg,
            paneLeft: Double(dark1xLayout.sidebarRight + 2) / Double(dark1xLayout.width)
        )
        XCTAssertEqual(
            dark1xReadings.map(\.title),
            ["一倍暗置顶", "一倍暗常规"],
            "1x dark mode must skip dim green & gray selected rows while keeping pinned & normal rows; got \(dark1xReadings)"
        )
    }

    // MARK: - 10. Red Avatar Interior Art Never Hallucinates Unread Badge

    func testRedAvatarInteriorGraphicsNeverHallucinateUnreadBadge() throws {
        let sensor = makeSensor()
        let redA = NSColor(red: 230 / 255.0, green: 45 / 255.0, blue: 45 / 255.0, alpha: 1)
        let redB = NSColor(red: 235 / 255.0, green: 50 / 255.0, blue: 50 / 255.0, alpha: 1)

        // 2x: Red avatars with interior white digits (single & double digit) vs real protruding unread badges
        let rows2x: [SyntheticRowSpec] = [
            SyntheticRowSpec(title: "红头像五号", summary: "头像内数字五零未读", timeLabel: "14:32", avatarColor: redA, avatarInteriorText: "5"),
            SyntheticRowSpec(title: "红头像九号", summary: "头像内数字九零未读", timeLabel: "14:30", avatarColor: redB, avatarInteriorText: "9"),
            SyntheticRowSpec(title: "红头像十二", summary: "头像内十二零未读", timeLabel: "14:28", avatarColor: redA, avatarInteriorText: "12"),
            SyntheticRowSpec(title: "真实未读五", summary: "真实角标未读五条", timeLabel: "14:25", badge: .count("5")),
            SyntheticRowSpec(title: "真实未读多", summary: "真实角标九十九加", timeLabel: "14:20", badge: .count("99+")),
        ]
        let img2x = try renderSidebarWindow(layout: .typical2xLight, rows: rows2x)
        let readings2x = try NativeWeChatOCRSensor.sidebarReadings(
            in: img2x,
            paneLeft: sensor.detectPaneLeft(cgImage: img2x, hasSidebar: true)
        )
        XCTAssertEqual(readings2x.count, 5, "Expected 5 rows; got \(readings2x)")
        if readings2x.count == 5 {
            XCTAssertNil(readings2x[0].unread, "Red avatar interior digit must not hallucinate unread count")
            XCTAssertNil(readings2x[1].unread, "Red avatar interior digit must not hallucinate unread count")
            XCTAssertNil(readings2x[2].unread, "Red avatar interior multi-digit must not hallucinate unread count")
            XCTAssertEqual(readings2x[3].unread, 5)
            XCTAssertEqual(readings2x[4].unread, 99)
        }

        // 1x: Red avatar with interior white digit vs real protruding badge
        let rows1x: [SyntheticRowSpec] = [
            SyntheticRowSpec(title: "一倍红头像", summary: "一倍屏红头像无未读", timeLabel: "11:20", avatarColor: redA, avatarInteriorText: "6"),
            SyntheticRowSpec(title: "一倍真未读", summary: "一倍屏真实角标六", timeLabel: "11:15", badge: .count("6")),
        ]
        let img1x = try renderSidebarWindow(layout: .typical1xLight, rows: rows1x)
        let readings1x = try NativeWeChatOCRSensor.sidebarReadings(
            in: img1x,
            paneLeft: Double(LayoutSpec.typical1xLight.sidebarRight + 2) / Double(LayoutSpec.typical1xLight.width)
        )
        XCTAssertEqual(readings1x.count, 2, "Expected 2 rows at 1x; got \(readings1x)")
        if readings1x.count == 2 {
            XCTAssertNil(readings1x[0].unread, "1x red avatar interior digit must not hallucinate unread count")
            XCTAssertEqual(readings1x[1].unread, 6)
        }
    }

    // MARK: - 11. Flat Header (No Divider) Guards Top-Clipped First Row on 2x and 1x

    func testFlatHeaderTopClippedFirstRowSkippedOn2xAnd1x() throws {
        let sensor = makeSensor()

        // 2x flat header (drawHeaderDivider: false) with slightly scrolled top-clipped rows (firstRowTop=96, 100, 102)
        for clippedFirstTop in [96, 100, 102] {
            let flatClipped2x = LayoutSpec(
                width: 2400,
                height: 900,
                railWidth: 120,
                sidebarRight: 718,
                headerHeight: 136,
                rowHeight: 160,
                firstRowTop: clippedFirstTop,
                avatarLeftOffset: 24,
                avatarSize: 100,
                textLeftOffset: 144,
                rightMargin: 26,
                scale: 2.0,
                dark: false,
                drawHeaderDivider: false,
                drawRailDivider: true
            )
            let rows = [
                SyntheticRowSpec(title: "平头顶部裁切行", summary: "顶部被无分割线搜索栏裁切", timeLabel: "16:00"),
                SyntheticRowSpec(title: "平头完整第二行", summary: "完整可见的第二行", timeLabel: "15:55"),
                SyntheticRowSpec(title: "平头完整第三行", summary: "完整可见的第三行", timeLabel: "15:50"),
            ]
            let img = try renderSidebarWindow(layout: flatClipped2x, rows: rows)
            let readings = try NativeWeChatOCRSensor.sidebarReadings(
                in: img,
                paneLeft: sensor.detectPaneLeft(cgImage: img, hasSidebar: true)
            )
            XCTAssertEqual(
                readings.map(\.title),
                ["平头完整第二行", "平头完整第三行"],
                "2x flat header firstRowTop=\(clippedFirstTop) must skip top-clipped first row; got \(readings)"
            )
        }

        // 2x flat header negative control: unclipped first row (firstRowTop == headerHeight) MUST be kept
        let flatComplete2x = LayoutSpec(
            width: 2400,
            height: 900,
            railWidth: 120,
            sidebarRight: 718,
            headerHeight: 136,
            rowHeight: 160,
            firstRowTop: 136,
            avatarLeftOffset: 24,
            avatarSize: 100,
            textLeftOffset: 144,
            rightMargin: 26,
            scale: 2.0,
            dark: false,
            drawHeaderDivider: false,
            drawRailDivider: true
        )
        let completeImg2x = try renderSidebarWindow(layout: flatComplete2x, rows: [
            SyntheticRowSpec(title: "平头完整首行", summary: "首行完全可见", timeLabel: "16:10"),
            SyntheticRowSpec(title: "平头完整次行", summary: "次行完全可见", timeLabel: "16:05"),
        ])
        let completeReadings2x = try NativeWeChatOCRSensor.sidebarReadings(
            in: completeImg2x,
            paneLeft: sensor.detectPaneLeft(cgImage: completeImg2x, hasSidebar: true)
        )
        XCTAssertEqual(
            completeReadings2x.map(\.title),
            ["平头完整首行", "平头完整次行"],
            "2x flat header unclipped first row must be preserved; got \(completeReadings2x)"
        )

        // 2x single visible row under flat header: top-clipped rejected, unclipped preserved
        let singleClippedLayout = LayoutSpec(
            width: 2400, height: 900, railWidth: 120, sidebarRight: 718,
            headerHeight: 136, rowHeight: 160, firstRowTop: 96,
            avatarLeftOffset: 24, avatarSize: 100, textLeftOffset: 144, rightMargin: 26,
            scale: 2.0, dark: false, drawHeaderDivider: false, drawRailDivider: true
        )
        let singleClippedImg = try renderSidebarWindow(
            layout: singleClippedLayout,
            rows: [SyntheticRowSpec(title: "单行裁切首行", summary: "唯一行被裁切", timeLabel: "16:00")]
        )
        XCTAssertTrue(
            try NativeWeChatOCRSensor.sidebarReadings(
                in: singleClippedImg,
                paneLeft: sensor.detectPaneLeft(cgImage: singleClippedImg, hasSidebar: true)
            ).isEmpty,
            "Single top-clipped row under flat header must be skipped"
        )
        let singleCompleteImg = try renderSidebarWindow(
            layout: flatComplete2x,
            rows: [SyntheticRowSpec(title: "单行完整首行", summary: "唯一行完整显示", timeLabel: "16:00")]
        )
        XCTAssertEqual(
            try NativeWeChatOCRSensor.sidebarReadings(
                in: singleCompleteImg,
                paneLeft: sensor.detectPaneLeft(cgImage: singleCompleteImg, hasSidebar: true)
            ).map(\.title),
            ["单行完整首行"],
            "Single unclipped row under flat header must be preserved"
        )

        // 1x flat header: top-clipped first row skipped, unclipped first row preserved
        let flatClipped1x = LayoutSpec(
            width: 1512,
            height: 600,
            railWidth: 60,
            sidebarRight: 359,
            headerHeight: 68,
            rowHeight: 80,
            firstRowTop: 48,
            avatarLeftOffset: 12,
            avatarSize: 50,
            textLeftOffset: 72,
            rightMargin: 13,
            scale: 1.0,
            dark: false,
            drawHeaderDivider: false,
            drawRailDivider: true
        )
        let clipped1xImg = try renderSidebarWindow(layout: flatClipped1x, rows: [
            SyntheticRowSpec(title: "一倍平头裁切", summary: "顶部裁切跳过", timeLabel: "16:00"),
            SyntheticRowSpec(title: "一倍平头完整", summary: "完整显示保留", timeLabel: "15:50"),
        ])
        let clipped1xReadings = try NativeWeChatOCRSensor.sidebarReadings(
            in: clipped1xImg,
            paneLeft: Double(flatClipped1x.sidebarRight + 2) / Double(flatClipped1x.width)
        )
        XCTAssertEqual(
            clipped1xReadings.map(\.title),
            ["一倍平头完整"],
            "1x flat header must skip top-clipped first row; got \(clipped1xReadings)"
        )

        let flatComplete1x = LayoutSpec(
            width: 1512,
            height: 600,
            railWidth: 60,
            sidebarRight: 359,
            headerHeight: 68,
            rowHeight: 80,
            firstRowTop: 68,
            avatarLeftOffset: 12,
            avatarSize: 50,
            textLeftOffset: 72,
            rightMargin: 13,
            scale: 1.0,
            dark: false,
            drawHeaderDivider: false,
            drawRailDivider: true
        )
        let complete1xImg = try renderSidebarWindow(layout: flatComplete1x, rows: [
            SyntheticRowSpec(title: "一倍首行完整", summary: "完整首行保留", timeLabel: "16:10"),
            SyntheticRowSpec(title: "一倍次行完整", summary: "完整次行保留", timeLabel: "16:05"),
        ])
        let complete1xReadings = try NativeWeChatOCRSensor.sidebarReadings(
            in: complete1xImg,
            paneLeft: Double(flatComplete1x.sidebarRight + 2) / Double(flatComplete1x.width)
        )
        XCTAssertEqual(
            complete1xReadings.map(\.title),
            ["一倍首行完整", "一倍次行完整"],
            "1x flat header unclipped first row must be preserved; got \(complete1xReadings)"
        )
    }

    // MARK: - 12. S1: Wide-Timestamp Hard-Clipped Cut Titles Rejected & Unclipped Wide Dates Preserved

    func testWideTimestampHardClippedTitlesRejectedAndUnclippedWideDatesKept() throws {
        let sensor = makeSensor()

        // 2x narrow sidebar mixing hard-clipped titles against wide timestamps and unclipped wide-date controls
        let layout2x = LayoutSpec(
            width: 2400,
            height: 1600,
            railWidth: 120,
            sidebarRight: 640,
            headerHeight: 136,
            rowHeight: 160,
            firstRowTop: 136,
            avatarLeftOffset: 24,
            avatarSize: 100,
            textLeftOffset: 144,
            rightMargin: 26,
            scale: 2.0,
            dark: false,
            drawHeaderDivider: true,
            drawRailDivider: true
        )
        let rows2x: [SyntheticRowSpec] = [
            // Hard-clipped cut titles against wide timestamps -> MUST ALL BE REJECTED
            SyntheticRowSpec(
                title: "核心研发、跨部门协作委员会",
                summary: "长日期顿号硬裁切",
                timeLabel: "2026/12/28",
                hardClipTitleToTimestamp: true,
                hardClipExactTitle: true
            ),
            SyntheticRowSpec(
                title: "核心研发、跨部门协作委员会",
                summary: "十二小时制顿号硬裁切",
                timeLabel: "上午 10:20",
                hardClipTitleToTimestamp: true,
                hardClipExactTitle: true
            ),
            SyntheticRowSpec(
                title: "Core Dev Alpha Release Group",
                summary: "English spaced wide-date clip",
                timeLabel: "2026/12/28",
                hardClipTitleToTimestamp: true,
                hardClipExactTitle: true
            ),
            // Negative controls: unclipped titles with wide timestamps (incl. Chinese 2026/12 dates) -> MUST ALL PASS
            SyntheticRowSpec(title: "研发、产品组", summary: "完整顿号配长日期", timeLabel: "2026/12/28"),
            SyntheticRowSpec(title: "研发小组", summary: "中文完整日期对照", timeLabel: "2026年12月28日"),
            SyntheticRowSpec(title: "产品讨论", summary: "上午时间完整对照", timeLabel: "上午 10:20"),
            SyntheticRowSpec(title: "Core Dev", summary: "English complete wide-date control", timeLabel: "2026/12/28"),
        ]
        let img2x = try renderSidebarWindow(layout: layout2x, rows: rows2x)
        let readings2x = try NativeWeChatOCRSensor.sidebarReadings(
            in: img2x,
            paneLeft: sensor.detectPaneLeft(cgImage: img2x, hasSidebar: true)
        )
        XCTAssertEqual(
            readings2x.map(\.title),
            ["研发、产品组", "研发小组", "产品讨论", "Core Dev"],
            "Wide-timestamp hard-clipped titles must be rejected while unclipped wide dates survive; got \(readings2x)"
        )
        if readings2x.count == 4 {
            XCTAssertEqual(readings2x[0].timeLabel, "2026/12/28")
            XCTAssertEqual(readings2x[1].timeLabel, "2026年12月28日")
            XCTAssertEqual(readings2x[3].timeLabel, "2026/12/28")
        }

        // Standard-width 2x sidebar: unclipped dunhao titles with real Chinese 2026/12 dates survive while hard-clipped Chinese-date title rejects
        let stdRows2x: [SyntheticRowSpec] = [
            SyntheticRowSpec(
                title: "核心研发、跨部门协作委员会讨论群组",
                summary: "中文长日期硬裁切应拒绝",
                timeLabel: "2026年12月28日",
                hardClipTitleToTimestamp: true,
                hardClipExactTitle: true
            ),
            SyntheticRowSpec(title: "核心研发、跨部门", summary: "标准宽顿号斜杠日期", timeLabel: "2026/12/28"),
            SyntheticRowSpec(title: "核心研发、产品", summary: "标准宽顿号中文日期", timeLabel: "2026年12月28日"),
            SyntheticRowSpec(title: "研发、产品组", summary: "单日斜杠日期对照", timeLabel: "2026/12/5"),
        ]
        let stdImg2x = try renderSidebarWindow(layout: .typical2xLight, rows: stdRows2x)
        let stdReadings2x = try NativeWeChatOCRSensor.sidebarReadings(
            in: stdImg2x,
            paneLeft: sensor.detectPaneLeft(cgImage: stdImg2x, hasSidebar: true)
        )
        XCTAssertEqual(
            stdReadings2x.map(\.title),
            ["核心研发、跨部门", "核心研发、产品", "研发、产品组"],
            "Standard-width unclipped dunhao titles with Chinese 2026/12 dates must survive; got \(stdReadings2x)"
        )
        if stdReadings2x.count == 3 {
            XCTAssertEqual(stdReadings2x[0].timeLabel, "2026/12/28")
            XCTAssertEqual(stdReadings2x[1].timeLabel, "2026年12月28日")
            XCTAssertEqual(stdReadings2x[2].timeLabel, "2026/12/5")
        }

        // Tight-but-unclipped (22px / 11pt gap) 2x sidebar with 8-char dunhao title + full Chinese date "2026年12月28日"
        let tightCleanLayout2x = LayoutSpec(
            width: 2400, height: 900, railWidth: 120, sidebarRight: 736,
            headerHeight: 136, rowHeight: 160, firstRowTop: 136,
            avatarLeftOffset: 24, avatarSize: 100, textLeftOffset: 144, rightMargin: 26,
            scale: 2.0, dark: false, drawHeaderDivider: true, drawRailDivider: true
        )
        let tightCleanImg = try renderSidebarWindow(layout: tightCleanLayout2x, rows: [
            SyntheticRowSpec(title: "核心研发、跨部门", summary: "紧凑无裁切中文日期", timeLabel: "2026年12月28日"),
        ])
        let tightCleanReadings = try NativeWeChatOCRSensor.sidebarReadings(
            in: tightCleanImg,
            paneLeft: sensor.detectPaneLeft(cgImage: tightCleanImg, hasSidebar: true)
        )
        XCTAssertEqual(tightCleanReadings.map(\.title), ["核心研发、跨部门"],
                       "Unclipped 8-char dunhao title with 11pt gap before 2026年12月28日 must survive; got \(tightCleanReadings)")
        XCTAssertEqual(tightCleanReadings.first?.timeLabel, "2026年12月28日")

        // 1x scale: wide-timestamp hard-clipped title rejected, unclipped 2026/12 & Chinese date preserved
        let layout1x = LayoutSpec(
            width: 1512,
            height: 700,
            railWidth: 60,
            sidebarRight: 359,
            headerHeight: 68,
            rowHeight: 80,
            firstRowTop: 68,
            avatarLeftOffset: 12,
            avatarSize: 50,
            textLeftOffset: 72,
            rightMargin: 13,
            scale: 1.0,
            dark: false,
            drawHeaderDivider: true,
            drawRailDivider: true
        )
        let rows1x: [SyntheticRowSpec] = [
            SyntheticRowSpec(
                title: "核心研发、跨部门协作委员会",
                summary: "一倍屏长日期硬裁切",
                timeLabel: "2026/12/28",
                hardClipTitleToTimestamp: true,
                hardClipExactTitle: true
            ),
            SyntheticRowSpec(title: "研发小组", summary: "一倍屏斜杠日期保留", timeLabel: "2026/12/28"),
            SyntheticRowSpec(title: "产品组", summary: "一倍屏中文日期保留", timeLabel: "2026年12月28日"),
        ]
        let img1x = try renderSidebarWindow(layout: layout1x, rows: rows1x)
        let readings1x = try NativeWeChatOCRSensor.sidebarReadings(
            in: img1x,
            paneLeft: Double(layout1x.sidebarRight + 2) / Double(layout1x.width)
        )
        XCTAssertEqual(
            readings1x.map(\.title),
            ["研发小组", "产品组"],
            "1x wide-timestamp clip must be rejected while unclipped 1x 2026/12 dates survive; got \(readings1x)"
        )
    }

    // MARK: - 13. S2: 9-Grid Red Corner Tile + Protruding Mute Dot Never Hallucinates Unread

    func testNineGridRedCornerWithMuteDotNeverHallucinatesUnreadOn2xAnd1x() throws {
        let sensor = makeSensor()
        let red = NSColor(red: 230 / 255.0, green: 45 / 255.0, blue: 45 / 255.0, alpha: 1)

        func drawNineGrid(
            cg: CGContext, h: CGFloat, layout: LayoutSpec, rowIndex: Int,
            topRightColor: NSColor, digit: String, addMuteDot: Bool
        ) {
            let s = layout.scale
            let listLeft = CGFloat(layout.railWidth)
            let rTop = CGFloat(layout.firstRowTop + rowIndex * layout.rowHeight)
            let ax = listLeft + CGFloat(layout.avatarLeftOffset)
            let ay = rTop + CGFloat(layout.rowHeight - layout.avatarSize) * 0.5
            let aSize = CGFloat(layout.avatarSize)
            fillRoundedTop(cg, canvasHeight: h, x: ax, top: ay, width: aSize, height: aSize, radius: 5 * s, color: NSColor(white: 0.88, alpha: 1))
            let pad = 2 * s, gap = 2 * s
            let cell = (aSize - pad * 2 - gap * 2) / 3.0
            for gy in 0..<3 {
                for gx in 0..<3 {
                    let c = (gx == 2 && gy == 0) ? topRightColor : NSColor.systemTeal
                    fillTop(cg, canvasHeight: h, x: ax + pad + CGFloat(gx) * (cell + gap), top: ay + pad + CGFloat(gy) * (cell + gap), width: cell, height: cell, color: c)
                }
            }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: false)
            _ = drawTextTop(digit, canvasHeight: h, x: ax + pad + 2 * (cell + gap) + 3 * s, top: ay + pad + 1 * s, size: 11 * s, weight: .bold, color: .white)
            NSGraphicsContext.restoreGraphicsState()
            if addMuteDot {
                let d = 8 * s
                fillRoundedTop(cg, canvasHeight: h, x: ax + aSize - d * 0.5, top: ay - d * 0.5, width: d, height: d, radius: d * 0.5, color: red)
            }
        }

        // 2x: 9-grid red corner + mute dot vs teal corner + mute dot vs real protruding numbered badges
        let rows2x: [SyntheticRowSpec] = [
            SyntheticRowSpec(title: "九宫格红角免打扰", summary: "红角配红点不应报数字", timeLabel: "14:32"),
            SyntheticRowSpec(title: "九宫格青角对照", summary: "青角配红点对照零未读", timeLabel: "14:30"),
            SyntheticRowSpec(title: "真实数字五", summary: "真实角标五条未读", timeLabel: "14:25", badge: .count("5")),
            SyntheticRowSpec(title: "真实数字多", summary: "真实角标九十九加", timeLabel: "14:20", badge: .count("99+")),
        ]
        let img2x = try renderSidebarWindow(layout: .typical2xLight, rows: rows2x) { cg, h, spec in
            drawNineGrid(cg: cg, h: h, layout: spec, rowIndex: 0, topRightColor: red, digit: "5", addMuteDot: true)
            drawNineGrid(cg: cg, h: h, layout: spec, rowIndex: 1, topRightColor: .systemTeal, digit: "5", addMuteDot: true)
        }
        let readings2x = try NativeWeChatOCRSensor.sidebarReadings(
            in: img2x,
            paneLeft: sensor.detectPaneLeft(cgImage: img2x, hasSidebar: true)
        )
        XCTAssertEqual(readings2x.count, 4, "Expected 4 rows; got \(readings2x)")
        if readings2x.count == 4 {
            XCTAssertNil(readings2x[0].unread, "2x 9-grid red corner + mute dot must not hallucinate unread")
            XCTAssertNil(readings2x[1].unread)
            XCTAssertEqual(readings2x[2].unread, 5)
            XCTAssertEqual(readings2x[3].unread, 99)
        }

        // 1x: 9-grid red corner + mute dot vs real protruding badge
        let rows1x: [SyntheticRowSpec] = [
            SyntheticRowSpec(title: "一倍红角免打扰", summary: "一倍屏红角红点零未读", timeLabel: "11:20"),
            SyntheticRowSpec(title: "一倍真实未读", summary: "一倍屏真实角标六", timeLabel: "11:15", badge: .count("6")),
        ]
        let img1x = try renderSidebarWindow(layout: .typical1xLight, rows: rows1x) { cg, h, spec in
            drawNineGrid(cg: cg, h: h, layout: spec, rowIndex: 0, topRightColor: red, digit: "6", addMuteDot: true)
        }
        let readings1x = try NativeWeChatOCRSensor.sidebarReadings(
            in: img1x,
            paneLeft: Double(LayoutSpec.typical1xLight.sidebarRight + 2) / Double(LayoutSpec.typical1xLight.width)
        )
        XCTAssertEqual(readings1x.count, 2, "Expected 2 rows at 1x; got \(readings1x)")
        if readings1x.count == 2 {
            XCTAssertNil(readings1x[0].unread, "1x 9-grid red corner + mute dot must not hallucinate unread")
            XCTAssertEqual(readings1x[1].unread, 6)
        }
    }

    // MARK: - 14. S3: Flat-Header Half-Clipped Title With Unclipped Avatar Rejected on 2x and 1x

    func testFlatHeaderHalfClippedTitleWithUnclippedAvatarRejectedOn2xAnd1x() throws {
        let sensor = makeSensor()

        func renderCompactFlatHeader(
            w: Int, h: Int, railW: Int, sidebarR: Int, headerH: Int, firstTop: Int, scale: CGFloat,
            titles: [String]
        ) throws -> CGImage {
            let cg = try XCTUnwrap(CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            let wf = CGFloat(w), hf = CGFloat(h)
            let sideC = NSColor(white: 247 / 255.0, alpha: 1)
            let railC = NSColor(white: 234 / 255.0, alpha: 1)
            let bodyC = NSColor(white: 243 / 255.0, alpha: 1)
            let divC = NSColor(white: 222 / 255.0, alpha: 1)
            let searchC = NSColor(white: 232 / 255.0, alpha: 1)

            fillTop(cg, canvasHeight: hf, x: 0, top: 0, width: wf, height: hf, color: bodyC)
            fillTop(cg, canvasHeight: hf, x: 0, top: 0, width: CGFloat(sidebarR), height: hf, color: sideC)
            fillTop(cg, canvasHeight: hf, x: 0, top: 0, width: CGFloat(railW), height: hf, color: railC)
            fillTop(cg, canvasHeight: hf, x: CGFloat(railW) - scale * 0.5, top: 0, width: max(1, scale), height: hf, color: divC)
            fillTop(cg, canvasHeight: hf, x: CGFloat(sidebarR), top: 0, width: max(1, scale), height: hf, color: divC)

            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: false)

            let rowH = 64 * scale
            let aSize = 40 * scale
            let aOffY = 12 * scale
            let textX = CGFloat(railW) + 62 * scale
            let rightEdge = CGFloat(sidebarR) - 13 * scale
            for (idx, title) in titles.enumerated() {
                let rTop = CGFloat(firstTop) + CGFloat(idx) * rowH
                fillRoundedTop(cg, canvasHeight: hf, x: CGFloat(railW) + 12 * scale, top: rTop + aOffY, width: aSize, height: aSize, radius: 5 * scale, color: .systemBlue)
                _ = drawTextTop(title, canvasHeight: hf, x: textX, top: rTop + 5 * scale, size: 15 * scale, weight: .medium, color: NSColor(white: 0.1, alpha: 1))
                let timeStr = "16:0\(idx)"
                let tAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: max(12.0, 11.0 * scale)), .foregroundColor: NSColor(white: 0.58, alpha: 1)]
                let tSz = (timeStr as NSString).size(withAttributes: tAttrs)
                (timeStr as NSString).draw(at: NSPoint(x: rightEdge - tSz.width, y: hf - (rTop + 11 * scale) - tSz.height), withAttributes: tAttrs)
                _ = drawTextTop("第\(idx + 1)行完整摘要", canvasHeight: hf, x: textX, top: rTop + 36 * scale, size: max(13.0, 12.0 * scale), color: NSColor(white: 0.52, alpha: 1))
            }

            // Flat search header mask (NO divider hairline)
            let listL = CGFloat(railW), listW = CGFloat(sidebarR - railW)
            fillTop(cg, canvasHeight: hf, x: listL, top: 0, width: listW, height: CGFloat(headerH), color: sideC)
            fillRoundedTop(cg, canvasHeight: hf, x: listL + 12 * scale, top: CGFloat(headerH) * 0.34, width: listW - 60 * scale, height: 26 * scale, radius: 5 * scale, color: searchC)
            return try XCTUnwrap(cg.makeImage())
        }

        // 2x clipped (firstTop=112 under 136px flat header -> avatar 136..216 unclipped, title top sliced 14px!)
        let clipped2x = try renderCompactFlatHeader(
            w: 2400, h: 900, railW: 120, sidebarR: 718, headerH: 136, firstTop: 112, scale: 2.0,
            titles: ["白玉兰研发群", "正常第二行", "正常第三行"]
        )
        let clippedReadings2x = try NativeWeChatOCRSensor.sidebarReadings(
            in: clipped2x, paneLeft: sensor.detectPaneLeft(cgImage: clipped2x, hasSidebar: true)
        )
        XCTAssertEqual(clippedReadings2x.map(\.title), ["正常第二行", "正常第三行"],
                       "2x flat-header half-clipped title must be rejected; got \(clippedReadings2x)")

        // 2x negative control: identical compact flat-header layout unclipped (firstTop=136) -> all 3 preserved
        let unclipped2x = try renderCompactFlatHeader(
            w: 2400, h: 900, railW: 120, sidebarR: 718, headerH: 136, firstTop: 136, scale: 2.0,
            titles: ["白玉兰研发群", "正常第二行", "正常第三行"]
        )
        let unclippedReadings2x = try NativeWeChatOCRSensor.sidebarReadings(
            in: unclipped2x, paneLeft: sensor.detectPaneLeft(cgImage: unclipped2x, hasSidebar: true)
        )
        XCTAssertEqual(unclippedReadings2x.map(\.title), ["白玉兰研发群", "正常第二行", "正常第三行"],
                       "Unclipped compact flat-header rows must be preserved; got \(unclippedReadings2x)")

        // 2x negative control: unclipped lowercase ASCII first row + CJK second row under flat header -> both preserved
        let lower2x = try renderCompactFlatHeader(
            w: 2400, h: 900, railW: 120, sidebarR: 718, headerH: 136, firstTop: 136, scale: 2.0,
            titles: ["dev", "正常第二行"]
        )
        let lowerReadings2x = try NativeWeChatOCRSensor.sidebarReadings(
            in: lower2x, paneLeft: sensor.detectPaneLeft(cgImage: lower2x, hasSidebar: true)
        )
        XCTAssertEqual(lowerReadings2x.map(\.title), ["dev", "正常第二行"],
                       "Unclipped lowercase ASCII first row must not be dropped; got \(lowerReadings2x)")

        // 2x single clipped row under flat header -> rejected
        let singleClip2x = try renderCompactFlatHeader(
            w: 2400, h: 900, railW: 120, sidebarR: 718, headerH: 136, firstTop: 112, scale: 2.0,
            titles: ["白玉兰研发群"]
        )
        XCTAssertTrue(
            try NativeWeChatOCRSensor.sidebarReadings(
                in: singleClip2x, paneLeft: sensor.detectPaneLeft(cgImage: singleClip2x, hasSidebar: true)
            ).isEmpty,
            "Single half-clipped compact row under flat header must be rejected"
        )

        // 1x compact flat header: clipped first row (firstTop=56 under 68px header) rejected, unclipped (firstTop=68) preserved
        let clipped1x = try renderCompactFlatHeader(
            w: 1512, h: 600, railW: 60, sidebarR: 359, headerH: 68, firstTop: 56, scale: 1.0,
            titles: ["白玉兰研发群", "一倍正常二", "一倍正常三"]
        )
        let clippedReadings1x = try NativeWeChatOCRSensor.sidebarReadings(in: clipped1x, paneLeft: 361.0 / 1512.0)
        XCTAssertEqual(clippedReadings1x.map(\.title), ["一倍正常二", "一倍正常三"],
                       "1x flat-header half-clipped title must be rejected; got \(clippedReadings1x)")

        let unclipped1x = try renderCompactFlatHeader(
            w: 1512, h: 600, railW: 60, sidebarR: 359, headerH: 68, firstTop: 68, scale: 1.0,
            titles: ["白玉兰研发群", "一倍正常二"]
        )
        let unclippedReadings1x = try NativeWeChatOCRSensor.sidebarReadings(in: unclipped1x, paneLeft: 361.0 / 1512.0)
        XCTAssertEqual(unclippedReadings1x.map(\.title), ["白玉兰研发群", "一倍正常二"],
                       "1x unclipped compact flat-header rows must be preserved; got \(unclippedReadings1x)")
    }

    // MARK: - 15. S4: All-Pinned Dark & Light Sidebars Skip Unfocused Gray Selection Without Generic Drops

    func testAllPinnedDarkAndLightSidebarsSkipUnfocusedSelectedWithoutGenericDrops() throws {
        let sensor = makeSensor()
        let darkSelGray = NSColor(white: 58 / 255.0, alpha: 1) // #3A3A3A
        let lightSelGray = NSColor(white: 217 / 255.0, alpha: 1) // #D9D9D9

        // A. 2x all-pinned dark sidebar (#2B2B2B) with 1 unfocused gray selected row (#3A3A3A)
        let allPinnedDarkWithSel: [SyntheticRowSpec] = [
            SyntheticRowSpec(title: "暗色灰选行", summary: "全置顶暗色灰选应跳过", timeLabel: "22:35", selected: true, selectedColor: darkSelGray),
            SyntheticRowSpec(title: "暗置顶一", summary: "置顶摘要一", timeLabel: "22:34", pinned: true),
            SyntheticRowSpec(title: "暗置顶二", summary: "置顶摘要二", timeLabel: "22:33", pinned: true),
            SyntheticRowSpec(title: "暗置顶三", summary: "置顶摘要三", timeLabel: "22:32", pinned: true),
            SyntheticRowSpec(title: "暗置顶四", summary: "置顶摘要四", timeLabel: "22:31", pinned: true),
            SyntheticRowSpec(title: "暗置顶五", summary: "置顶摘要五", timeLabel: "22:30", pinned: true),
        ]
        let darkAllPinnedSelImg = try renderSidebarWindow(layout: .typical2xDark, rows: allPinnedDarkWithSel)
        let darkAllPinnedSelTitles = try NativeWeChatOCRSensor.sidebarReadings(
            in: darkAllPinnedSelImg,
            paneLeft: sensor.detectPaneLeft(cgImage: darkAllPinnedSelImg, hasSidebar: true)
        ).map(\.title)
        XCTAssertEqual(darkAllPinnedSelTitles, ["暗置顶一", "暗置顶二", "暗置顶三", "暗置顶四", "暗置顶五"],
                       "All-pinned dark sidebar must skip unfocused gray selected row and keep all pinned rows; got \(darkAllPinnedSelTitles)")

        // B. Negative control: all-pinned dark sidebar with NO selected row keeps all pinned rows
        let allPinnedDarkNoSel = Array(allPinnedDarkWithSel.dropFirst())
        let darkAllPinnedCleanImg = try renderSidebarWindow(layout: .typical2xDark, rows: allPinnedDarkNoSel)
        let darkAllPinnedCleanTitles = try NativeWeChatOCRSensor.sidebarReadings(
            in: darkAllPinnedCleanImg,
            paneLeft: sensor.detectPaneLeft(cgImage: darkAllPinnedCleanImg, hasSidebar: true)
        ).map(\.title)
        XCTAssertEqual(darkAllPinnedCleanTitles, ["暗置顶一", "暗置顶二", "暗置顶三", "暗置顶四", "暗置顶五"],
                       "All-pinned dark sidebar without selection must keep all pinned rows; got \(darkAllPinnedCleanTitles)")

        // C. 2x all-pinned light sidebar (#EDEDED) with 1 unfocused light-gray selected row (#D9D9D9)
        let allPinnedLightWithSel: [SyntheticRowSpec] = [
            SyntheticRowSpec(title: "浅色灰选行", summary: "全置顶浅色灰选应跳过", timeLabel: "15:35", selected: true, selectedColor: lightSelGray),
            SyntheticRowSpec(title: "浅置顶一", summary: "浅色置顶一", timeLabel: "15:34", pinned: true),
            SyntheticRowSpec(title: "浅置顶二", summary: "浅色置顶二", timeLabel: "15:33", pinned: true),
            SyntheticRowSpec(title: "浅置顶三", summary: "浅色置顶三", timeLabel: "15:32", pinned: true),
            SyntheticRowSpec(title: "浅置顶四", summary: "浅色置顶四", timeLabel: "15:31", pinned: true),
        ]
        let lightAllPinnedSelImg = try renderSidebarWindow(layout: .typical2xLight, rows: allPinnedLightWithSel)
        let lightAllPinnedSelTitles = try NativeWeChatOCRSensor.sidebarReadings(
            in: lightAllPinnedSelImg,
            paneLeft: sensor.detectPaneLeft(cgImage: lightAllPinnedSelImg, hasSidebar: true)
        ).map(\.title)
        XCTAssertEqual(lightAllPinnedSelTitles, ["浅置顶一", "浅置顶二", "浅置顶三", "浅置顶四"],
                       "All-pinned light sidebar must skip unfocused gray selected row and keep all pinned rows; got \(lightAllPinnedSelTitles)")

        // D. Negative control: dim dark theme (#181818 canvas + #222222 pinned) keeps all rows
        let dimDarkImg = try renderSidebarWindow(
            layout: .typical2xDark,
            rows: [
                SyntheticRowSpec(title: "超暗置顶", summary: "低亮度深色置顶", timeLabel: "23:10", pinned: true),
                SyntheticRowSpec(title: "超暗常规", summary: "低亮度深色常规", timeLabel: "23:05"),
            ],
            sidebarColorOverride: NSColor(white: 24 / 255.0, alpha: 1),
            pinnedColorOverride: NSColor(white: 34 / 255.0, alpha: 1)
        )
        let dimDarkTitles = try NativeWeChatOCRSensor.sidebarReadings(
            in: dimDarkImg,
            paneLeft: sensor.detectPaneLeft(cgImage: dimDarkImg, hasSidebar: true)
        ).map(\.title)
        XCTAssertEqual(dimDarkTitles, ["超暗置顶", "超暗常规"],
                       "Dim dark theme rows must not be dropped; got \(dimDarkTitles)")

        // E. 1x all-pinned dark sidebar skips unfocused gray selected row and keeps pinned rows
        let dark1xLayout = LayoutSpec(
            width: 1512, height: 949, railWidth: 60, sidebarRight: 359,
            headerHeight: 68, rowHeight: 80, firstRowTop: 68,
            avatarLeftOffset: 12, avatarSize: 50, textLeftOffset: 72, rightMargin: 13,
            scale: 1.0, dark: true, drawHeaderDivider: true, drawRailDivider: true
        )
        let dark1xAllPinnedImg = try renderSidebarWindow(layout: dark1xLayout, rows: [
            SyntheticRowSpec(title: "一倍全置顶灰选", summary: "一倍屏灰选跳过", timeLabel: "22:35", selected: true, selectedColor: darkSelGray),
            SyntheticRowSpec(title: "一倍置顶甲", summary: "一倍置顶摘要甲", timeLabel: "22:30", pinned: true),
            SyntheticRowSpec(title: "一倍置顶乙", summary: "一倍置顶摘要乙", timeLabel: "22:25", pinned: true),
            SyntheticRowSpec(title: "一倍置顶丙", summary: "一倍置顶摘要丙", timeLabel: "22:20", pinned: true),
        ])
        let dark1xAllPinnedTitles = try NativeWeChatOCRSensor.sidebarReadings(
            in: dark1xAllPinnedImg,
            paneLeft: Double(dark1xLayout.sidebarRight + 2) / Double(dark1xLayout.width)
        ).map(\.title)
        XCTAssertEqual(dark1xAllPinnedTitles, ["一倍置顶甲", "一倍置顶乙", "一倍置顶丙"],
                       "1x all-pinned dark sidebar must skip unfocused gray selected row; got \(dark1xAllPinnedTitles)")
    }
}
