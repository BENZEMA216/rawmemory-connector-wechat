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
        let insetSelected: Bool
        let pinned: Bool
        let badge: Badge
        let mutedIcon: Bool
        let avatarColor: NSColor
        let drawFaintTitleEllipsis: Bool
        let drawFaintSummaryEllipsis: Bool
        let hardClipTitleToTimestamp: Bool

        init(
            title: String,
            summary: String,
            timeLabel: String = "14:32",
            selected: Bool = false,
            insetSelected: Bool = false,
            pinned: Bool = false,
            badge: Badge = .none,
            mutedIcon: Bool = false,
            avatarColor: NSColor = NSColor(red: 0.25, green: 0.48, blue: 0.78, alpha: 1),
            drawFaintTitleEllipsis: Bool = false,
            drawFaintSummaryEllipsis: Bool = false,
            hardClipTitleToTimestamp: Bool = false
        ) {
            self.title = title
            self.summary = summary
            self.timeLabel = timeLabel
            self.selected = selected
            self.insetSelected = insetSelected
            self.pinned = pinned
            self.badge = badge
            self.mutedIcon = mutedIcon
            self.avatarColor = avatarColor
            self.drawFaintTitleEllipsis = drawFaintTitleEllipsis
            self.drawFaintSummaryEllipsis = drawFaintSummaryEllipsis
            self.hardClipTitleToTimestamp = hardClipTitleToTimestamp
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
        let sidebarColor = layout.dark
            ? NSColor(red: 34 / 255.0, green: 34 / 255.0, blue: 34 / 255.0, alpha: 1)
            : NSColor(red: 247 / 255.0, green: 247 / 255.0, blue: 247 / 255.0, alpha: 1)
        let pinnedColor = layout.dark
            ? NSColor(red: 43 / 255.0, green: 43 / 255.0, blue: 43 / 255.0, alpha: 1)
            : NSColor(red: 237 / 255.0, green: 237 / 255.0, blue: 237 / 255.0, alpha: 1)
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
                if row.insetSelected {
                    fillRoundedTop(
                        cg,
                        canvasHeight: h,
                        x: listLeft + 6 * s,
                        top: rTop + 3 * s,
                        width: listW - 12 * s,
                        height: rH - 6 * s,
                        radius: 8 * s,
                        color: selectedGreen
                    )
                } else {
                    fillTop(cg, canvasHeight: h, x: listLeft, top: rTop, width: listW, height: rH, color: selectedGreen)
                }
            } else if row.pinned {
                fillTop(cg, canvasHeight: h, x: listLeft, top: rTop, width: listW, height: rH, color: pinnedColor)
            }

            // Avatar tile with inner visual detail so it looks like a real photo/icon avatar
            let ax = listLeft + CGFloat(layout.avatarLeftOffset)
            let ay = rTop + avatarMarginY
            let aSize = CGFloat(layout.avatarSize)
            fillRoundedTop(cg, canvasHeight: h, x: ax, top: ay, width: aSize, height: aSize, radius: 6 * s, color: row.avatarColor)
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

            let rowTitleColor = row.selected ? NSColor.white : titleColor
            let rowSubColor = row.selected ? NSColor.white.withAlphaComponent(0.85) : subColor
            let rowTimeColor = row.selected ? NSColor.white.withAlphaComponent(0.85) : timeColor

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
                // Draw a left-aligned title whose right ink terminates 2px before the timestamp.
                let baseAttrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: titleFontSize, weight: .medium),
                    .foregroundColor: rowTitleColor,
                ]
                var candidate = row.title
                while (candidate as NSString).size(withAttributes: baseAttrs).width < (timeLeftX - textX - 24 * s) {
                    candidate += "甲"
                }
                let maxClipW = max(10, timeLeftX - textX - 2 * s)
                cg.saveGState()
                cg.clip(to: CGRect(x: textX, y: h - (tTop + titleFontSize * 1.5), width: maxClipW, height: titleFontSize * 2.0))
                titleSz = drawTextTop(candidate + "乙丙丁", canvasHeight: h, x: titleDrawX, top: tTop, size: titleFontSize, weight: .medium, color: rowTitleColor)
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
}
