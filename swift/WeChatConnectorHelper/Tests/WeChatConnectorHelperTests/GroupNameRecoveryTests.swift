import AppKit
import CoreGraphics
import XCTest
@testable import WeChatConnectorHelper

/// Offline synthetic CGImage (real Apple Vision) and deterministic observation tests
/// for direct group nickname recovery on visible text bubbles, with paired negative controls.
/// Uses synthetic fixtures only — zero real user data, no screenshots on disk, no network.
final class GroupNameRecoveryTests: XCTestCase {
    private let engine = EngineManager(
        dataDir: FileManager.default.temporaryDirectory,
        baseURL: URL(string: "http://127.0.0.1:1")!
    )
    private lazy var sensor = NativeWeChatOCRSensor(
        engine: engine,
        isPaused: { false },
        onCaptureSummary: { _, _ in }
    )
    private var policy = ChatAmbientPolicy(ocrCaptureAllLocalOnly: true)
    private typealias Item = NativeWeChatOCRSensor.ObsItem

    private struct RGB {
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat

        static func hex(_ r: Int, _ g: Int, _ b: Int) -> RGB {
            RGB(r: CGFloat(r) / 255.0, g: CGFloat(g) / 255.0, b: CGFloat(b) / 255.0)
        }
    }

    private struct Theme {
        let sidebar: RGB
        let divider: RGB
        let canvas: RGB
        let headerBg: RGB
        let headerText: NSColor
        let peerBubble: RGB
        let peerText: NSColor
        let selfBubble: RGB
        let selfText: NSColor
        let labelText: NSColor
        let quoteFill: RGB
        let quoteText: NSColor

        static let darkGrayCanvas = Theme(
            sidebar: .hex(34, 34, 34),
            divider: .hex(50, 50, 50),
            canvas: .hex(36, 36, 36), // #242424 gray dark canvas
            headerBg: .hex(36, 36, 36),
            headerText: .white,
            peerBubble: .hex(52, 52, 52),
            peerText: NSColor(calibratedWhite: 0.92, alpha: 1.0),
            selfBubble: .hex(38, 108, 67),
            selfText: .white,
            labelText: NSColor(calibratedWhite: 0.36, alpha: 1.0), // #5C5C5C dim gray label
            quoteFill: .hex(44, 44, 44),
            quoteText: NSColor(calibratedWhite: 0.56, alpha: 1.0)
        )

        static let darkDim1E = Theme(
            sidebar: .hex(29, 29, 29),
            divider: .hex(44, 44, 44),
            canvas: .hex(30, 30, 30), // #1E1E1E dark canvas
            headerBg: .hex(30, 30, 30),
            headerText: .white,
            peerBubble: .hex(46, 46, 46),
            peerText: .white,
            selfBubble: .hex(38, 108, 67),
            selfText: .white,
            labelText: NSColor(calibratedWhite: 0.33, alpha: 1.0), // #545454
            quoteFill: .hex(38, 38, 38),
            quoteText: NSColor(calibratedWhite: 0.54, alpha: 1.0)
        )

        static let darkMediumGray = Theme(
            sidebar: .hex(29, 29, 29),
            divider: .hex(44, 44, 44),
            canvas: .hex(25, 25, 25),
            headerBg: .hex(25, 25, 25),
            headerText: .white,
            peerBubble: .hex(44, 44, 44),
            peerText: .white,
            selfBubble: .hex(38, 108, 67),
            selfText: .white,
            labelText: NSColor(calibratedWhite: 0.45, alpha: 1.0),
            quoteFill: .hex(34, 34, 34),
            quoteText: NSColor(calibratedWhite: 0.56, alpha: 1.0)
        )

        static let lightFaintGray = Theme(
            sidebar: .hex(247, 247, 247),
            divider: .hex(229, 229, 229),
            canvas: .hex(243, 243, 243),
            headerBg: .hex(243, 243, 243),
            headerText: .black,
            peerBubble: .hex(255, 255, 255),
            peerText: .black,
            selfBubble: .hex(149, 236, 105),
            selfText: .black,
            labelText: NSColor(calibratedWhite: 0.72, alpha: 1.0), // #B8B8B8 faint light gray
            quoteFill: .hex(230, 230, 230),
            quoteText: NSColor(calibratedWhite: 0.44, alpha: 1.0)
        )
    }

    private struct RenderedAvatar {
        let side: String
        let yTopFromTop: CGFloat
        let size: CGFloat
        let fill: RGB
        let accent: RGB?
        let text: String?
        let textColor: NSColor
        let xInset: CGFloat

        init(
            side: String = "peer",
            yTopFromTop: CGFloat,
            size: CGFloat = 72,
            fill: RGB = .hex(72, 118, 184),
            accent: RGB? = .hex(232, 180, 62),
            text: String? = nil,
            textColor: NSColor = .white,
            xInset: CGFloat = 40
        ) {
            self.side = side
            self.yTopFromTop = yTopFromTop
            self.size = size
            self.fill = fill
            self.accent = accent
            self.text = text
            self.textColor = textColor
            self.xInset = xInset
        }
    }

    private struct RenderedLabel {
        let text: String
        let xFromPaneLeft: CGFloat
        let yTopFromTop: CGFloat
        let fontSize: CGFloat
        let prefixBadgeText: String?
        let prefixBadgeFill: RGB?
        let suffixBadgeText: String?
        let suffixBadgeFill: RGB?
        let colorOverride: NSColor?

        init(
            text: String,
            xFromPaneLeft: CGFloat = 132,
            yTopFromTop: CGFloat,
            fontSize: CGFloat = 20,
            prefixBadgeText: String? = nil,
            prefixBadgeFill: RGB? = nil,
            suffixBadgeText: String? = nil,
            suffixBadgeFill: RGB? = nil,
            colorOverride: NSColor? = nil
        ) {
            self.text = text
            self.xFromPaneLeft = xFromPaneLeft
            self.yTopFromTop = yTopFromTop
            self.fontSize = fontSize
            self.prefixBadgeText = prefixBadgeText
            self.prefixBadgeFill = prefixBadgeFill
            self.suffixBadgeText = suffixBadgeText
            self.suffixBadgeFill = suffixBadgeFill
            self.colorOverride = colorOverride
        }
    }

    private struct RenderedBubble {
        let side: String
        let lines: [String]
        let yTopFromTop: CGFloat
        let width: CGFloat
        let fontSize: CGFloat
        let padX: CGFloat
        let padY: CGFloat
        let linePitch: CGFloat
        let xFromPaneLeft: CGFloat?
        let rightInset: CGFloat
        let cornerRadius: CGFloat
        let fillOverride: RGB?
        let textColorOverride: NSColor?

        init(
            side: String,
            lines: [String],
            yTopFromTop: CGFloat,
            width: CGFloat,
            fontSize: CGFloat = 28,
            padX: CGFloat = 18,
            padY: CGFloat = 14,
            linePitch: CGFloat = 36,
            xFromPaneLeft: CGFloat? = nil,
            rightInset: CGFloat = 132,
            cornerRadius: CGFloat = 10,
            fillOverride: RGB? = nil,
            textColorOverride: NSColor? = nil
        ) {
            self.side = side
            self.lines = lines
            self.yTopFromTop = yTopFromTop
            self.width = width
            self.fontSize = fontSize
            self.padX = padX
            self.padY = padY
            self.linePitch = linePitch
            self.xFromPaneLeft = xFromPaneLeft
            self.rightInset = rightInset
            self.cornerRadius = cornerRadius
            self.fillOverride = fillOverride
            self.textColorOverride = textColorOverride
        }
    }

    private struct RenderedMediaBox {
        let xFromPaneLeft: CGFloat
        let yTopFromTop: CGFloat
        let width: CGFloat
        let height: CGFloat
        let fill: RGB
        let borderFill: RGB?
        let text: String?
        let textColor: NSColor

        init(
            xFromPaneLeft: CGFloat,
            yTopFromTop: CGFloat,
            width: CGFloat,
            height: CGFloat,
            fill: RGB,
            borderFill: RGB? = nil,
            text: String? = nil,
            textColor: NSColor = .white
        ) {
            self.xFromPaneLeft = xFromPaneLeft
            self.yTopFromTop = yTopFromTop
            self.width = width
            self.height = height
            self.fill = fill
            self.borderFill = borderFill
            self.text = text
            self.textColor = textColor
        }
    }

    private struct RenderedCenteredNotice {
        let text: String
        let yTopFromTop: CGFloat
        let fontSize: CGFloat
    }

    private func renderWindow(
        width: Int = 2400,
        height: Int = 1800,
        sidebarWidth: Int = 600,
        headerHeight: Int = 120,
        composerHeight: Int = 260,
        title: String,
        titleTopOffset: CGFloat = 46,
        titleFontSize: CGFloat = 34,
        theme: Theme = .darkGrayCanvas,
        avatars: [RenderedAvatar] = [],
        labels: [RenderedLabel] = [],
        bubbles: [RenderedBubble] = [],
        mediaBoxes: [RenderedMediaBox] = [],
        notices: [RenderedCenteredNotice] = []
    ) throws -> CGImage {
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let w = CGFloat(width)
        let h = CGFloat(height)
        let sideW = CGFloat(sidebarWidth)

        ctx.setFillColor(red: theme.canvas.r, green: theme.canvas.g, blue: theme.canvas.b, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

        if sidebarWidth > 0 {
            ctx.setFillColor(red: theme.sidebar.r, green: theme.sidebar.g, blue: theme.sidebar.b, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: sideW, height: h))
            if sidebarWidth >= 240 {
                ctx.setFillColor(red: 46.0 / 255.0, green: 46.0 / 255.0, blue: 46.0 / 255.0, alpha: 1)
                ctx.fill(CGRect(x: 0, y: 0, width: 120, height: h))
            }
            ctx.setFillColor(red: theme.divider.r, green: theme.divider.g, blue: theme.divider.b, alpha: 1)
            ctx.fill(CGRect(x: sideW - 1, y: 0, width: 2, height: h))
        }

        // Clip body content strictly between header and composer dividers.
        ctx.saveGState()
        ctx.clip(to: CGRect(x: sideW, y: CGFloat(composerHeight), width: w - sideW, height: h - CGFloat(headerHeight) - CGFloat(composerHeight)))

        for m in mediaBoxes {
            let mx = sideW + m.xFromPaneLeft
            let my = h - m.yTopFromTop - m.height
            ctx.setFillColor(red: m.fill.r, green: m.fill.g, blue: m.fill.b, alpha: 1)
            ctx.fill(CGRect(x: mx, y: my, width: m.width, height: m.height))
            if let border = m.borderFill {
                ctx.setStrokeColor(red: border.r, green: border.g, blue: border.b, alpha: 1)
                ctx.setLineWidth(3)
                ctx.stroke(CGRect(x: mx, y: my, width: m.width, height: m.height))
            }
        }

        for b in bubbles {
            let fill = b.fillOverride ?? (b.side == "self" ? theme.selfBubble : theme.peerBubble)
            let bubbleH = b.padY * 2 + b.fontSize + CGFloat(max(0, b.lines.count - 1)) * b.linePitch
            let bx = b.side == "self" ? (w - b.rightInset - b.width) : (sideW + (b.xFromPaneLeft ?? 132))
            let by = h - b.yTopFromTop - bubbleH
            let rect = CGRect(x: bx, y: by, width: b.width, height: bubbleH)
            ctx.setFillColor(red: fill.r, green: fill.g, blue: fill.b, alpha: 1)
            if b.cornerRadius > 0 {
                let r = min(b.cornerRadius, min(rect.width, rect.height) * 0.4)
                let path = CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
                ctx.addPath(path)
                ctx.fillPath()
            } else {
                ctx.fill(rect)
            }
        }

        for av in avatars {
            let ax = av.side == "self" ? (w - av.xInset - av.size) : (sideW + av.xInset)
            let ay = h - av.yTopFromTop - av.size
            let rect = CGRect(x: ax, y: ay, width: av.size, height: av.size)
            ctx.setFillColor(red: av.fill.r, green: av.fill.g, blue: av.fill.b, alpha: 1)
            ctx.fill(rect)
            if let accent = av.accent {
                ctx.setFillColor(red: accent.r, green: accent.g, blue: accent.b, alpha: 1)
                ctx.fill(CGRect(x: ax, y: ay, width: av.size / 2, height: av.size / 2))
                ctx.fill(CGRect(x: ax + av.size / 2, y: ay + av.size / 2, width: av.size / 2, height: av.size / 2))
            }
        }

        for lb in labels {
            var cursorX = sideW + lb.xFromPaneLeft
            if let badge = lb.prefixBadgeText, let fill = lb.prefixBadgeFill {
                let bw = (badge as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: lb.fontSize, weight: .medium)]).width + 16
                let bh = lb.fontSize + 10
                let by = h - lb.yTopFromTop - bh
                ctx.setFillColor(red: fill.r, green: fill.g, blue: fill.b, alpha: 1)
                ctx.fill(CGRect(x: cursorX, y: by, width: bw, height: bh))
                cursorX += bw + 14
            }
            let nameW = (lb.text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: lb.fontSize, weight: .regular)]).width
            cursorX += nameW
            if let badge = lb.suffixBadgeText, let fill = lb.suffixBadgeFill {
                let bx = cursorX + 14
                let bw = (badge as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: lb.fontSize, weight: .medium)]).width + 16
                let bh = lb.fontSize + 10
                let by = h - lb.yTopFromTop - bh
                ctx.setFillColor(red: fill.r, green: fill.g, blue: fill.b, alpha: 1)
                ctx.fill(CGRect(x: bx, y: by, width: bw, height: bh))
            }
        }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)

        for m in mediaBoxes {
            if let text = m.text {
                let mx = sideW + m.xFromPaneLeft
                let my = h - m.yTopFromTop - m.height
                (text as NSString).draw(at: NSPoint(x: mx + 24, y: my + max(4, (m.height - 22) * 0.5)), withAttributes: [
                    .font: NSFont.systemFont(ofSize: 20, weight: .bold),
                    .foregroundColor: m.textColor,
                ])
            }
        }

        for av in avatars {
            if let text = av.text {
                let ax = av.side == "self" ? (w - av.xInset - av.size) : (sideW + av.xInset)
                let ay = h - av.yTopFromTop - av.size
                (text as NSString).draw(at: NSPoint(x: ax + 10, y: ay + av.size * 0.25), withAttributes: [
                    .font: NSFont.systemFont(ofSize: 28, weight: .bold),
                    .foregroundColor: av.textColor,
                ])
            }
        }

        for lb in labels {
            var cursorX = sideW + lb.xFromPaneLeft
            if let badge = lb.prefixBadgeText {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: lb.fontSize, weight: .medium),
                    .foregroundColor: NSColor.white,
                ]
                let bw = (badge as NSString).size(withAttributes: attrs).width + 16
                let by = h - lb.yTopFromTop - lb.fontSize - 6
                (badge as NSString).draw(at: NSPoint(x: cursorX + 8, y: by), withAttributes: attrs)
                cursorX += bw + 14
            }
            let nameAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: lb.fontSize, weight: .regular),
                .foregroundColor: lb.colorOverride ?? theme.labelText,
            ]
            let ly = h - lb.yTopFromTop - lb.fontSize - 4
            (lb.text as NSString).draw(at: NSPoint(x: cursorX, y: ly), withAttributes: nameAttrs)
            cursorX += (lb.text as NSString).size(withAttributes: nameAttrs).width
            if let badge = lb.suffixBadgeText {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: lb.fontSize, weight: .medium),
                    .foregroundColor: NSColor.white,
                ]
                let by = h - lb.yTopFromTop - lb.fontSize - 6
                (badge as NSString).draw(at: NSPoint(x: cursorX + 14 + 8, y: by), withAttributes: attrs)
            }
        }

        for n in notices {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: n.fontSize, weight: .regular),
                .foregroundColor: theme.labelText,
            ]
            let tw = (n.text as NSString).size(withAttributes: attrs).width
            let nx = sideW + (w - sideW - tw) * 0.5
            let ny = h - n.yTopFromTop - n.fontSize - 4
            (n.text as NSString).draw(at: NSPoint(x: nx, y: ny), withAttributes: attrs)
        }

        for b in bubbles {
            let textColor = b.textColorOverride ?? (b.side == "self" ? theme.selfText : theme.peerText)
            let bx = b.side == "self" ? (w - b.rightInset - b.width) : (sideW + (b.xFromPaneLeft ?? 132))
            for (idx, line) in b.lines.enumerated() {
                let lineTop = b.yTopFromTop + b.padY + CGFloat(idx) * b.linePitch
                let ly = h - lineTop - b.fontSize - 2
                (line as NSString).draw(at: NSPoint(x: bx + b.padX, y: ly), withAttributes: [
                    .font: NSFont.systemFont(ofSize: b.fontSize, weight: .regular),
                    .foregroundColor: textColor,
                ])
            }
        }

        NSGraphicsContext.restoreGraphicsState()
        ctx.restoreGState()

        ctx.setFillColor(red: theme.headerBg.r, green: theme.headerBg.g, blue: theme.headerBg.b, alpha: 1)
        ctx.fill(CGRect(x: sideW, y: h - CGFloat(headerHeight), width: w - sideW, height: CGFloat(headerHeight)))
        ctx.setFillColor(red: theme.divider.r, green: theme.divider.g, blue: theme.divider.b, alpha: 1)
        ctx.fill(CGRect(x: sideW, y: h - CGFloat(headerHeight), width: w - sideW, height: 2))
        ctx.fill(CGRect(x: sideW, y: CGFloat(composerHeight), width: w - sideW, height: 2))

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        let titleY = h - titleTopOffset - titleFontSize
        (title as NSString).draw(at: NSPoint(x: sideW + 46, y: titleY), withAttributes: [
            .font: NSFont.systemFont(ofSize: titleFontSize, weight: .medium),
            .foregroundColor: theme.headerText,
        ])

        return try XCTUnwrap(ctx.makeImage())
    }

    private func recognizeAuto(_ image: CGImage, window: UInt32, hasSidebar: Bool = true, windowTitle: String? = nil) throws -> (String, [[String: Any]])? {
        let paneLeft = sensor.detectPaneLeft(cgImage: image, hasSidebar: hasSidebar)
        let floor = sensor.inputBoundary(cgImage: image, paneLeft: paneLeft)
        return try sensor.recognizeChat(image, paneLeft: paneLeft, inputFloor: floor, window: window, windowTitle: windowTitle, policy: policy)
    }

    private func summarize(_ events: [[String: Any]]) -> [String] {
        events.map { ev in
            let actor = ev["actor"] as? String ?? "?"
            let side = (ev["context"] as? [String: Any])?["bubble_side"] as? String ?? "?"
            let text = (ev["content"] as? [String: String])?["text"] ?? ""
            return "[\(side)|\(actor)] \(text)"
        }
    }

    // 1. Gray dark canvas (#242424 + #5C5C5C & #1E1E1E + #545454 tight 1px) on Retina 3024x1898 via real Vision.
    //    Reproduces missed single-char name ('陈') and dropped low-confidence CJK+digit ('王3') on baseline.
    func testGrayDarkCanvasTightAndMissedNamesViaVision() throws {
        // Sample 1A: #1E1E1E dark canvas, #545454 16px labels, 1px tight gap above #2E2E2E peer bubbles
        let dark1E = try renderWindow(
            width: 3024,
            height: 1898,
            sidebarWidth: 718,
            headerHeight: 120,
            composerHeight: 240,
            title: "DARK TIGHT LAB (14)",
            theme: .darkDim1E,
            avatars: [
                RenderedAvatar(yTopFromTop: 210, size: 74, fill: .hex(60, 110, 180), accent: .hex(220, 175, 58)),
                RenderedAvatar(yTopFromTop: 375, size: 74, fill: .hex(170, 82, 74), accent: .hex(240, 220, 140)),
                RenderedAvatar(yTopFromTop: 540, size: 74, fill: .hex(68, 152, 108), accent: .hex(210, 235, 170)),
                RenderedAvatar(yTopFromTop: 705, size: 74, fill: .hex(126, 76, 168), accent: .hex(88, 196, 188)),
                RenderedAvatar(yTopFromTop: 870, size: 74, fill: .hex(184, 126, 56), accent: .hex(80, 140, 196)),
            ],
            labels: [
                RenderedLabel(text: "陈", xFromPaneLeft: 138, yTopFromTop: 210, fontSize: 16),
                RenderedLabel(text: "王3", xFromPaneLeft: 138, yTopFromTop: 375, fontSize: 16),
                RenderedLabel(text: "林舟 08", xFromPaneLeft: 138, yTopFromTop: 540, fontSize: 16),
                RenderedLabel(text: "Bo", xFromPaneLeft: 138, yTopFromTop: 705, fontSize: 16),
                RenderedLabel(text: "阿明 95", xFromPaneLeft: 138, yTopFromTop: 870, fontSize: 16),
            ],
            bubbles: [
                RenderedBubble(side: "peer", lines: ["Synthetic peer reply number 1"], yTopFromTop: 231, width: 520, xFromPaneLeft: 138),
                RenderedBubble(side: "peer", lines: ["Synthetic peer reply number 2"], yTopFromTop: 396, width: 520, xFromPaneLeft: 138),
                RenderedBubble(side: "peer", lines: ["Synthetic peer reply number 3"], yTopFromTop: 561, width: 520, xFromPaneLeft: 138),
                RenderedBubble(side: "peer", lines: ["Synthetic peer reply number 4"], yTopFromTop: 726, width: 520, xFromPaneLeft: 138),
                RenderedBubble(side: "peer", lines: ["Synthetic peer reply number 5"], yTopFromTop: 891, width: 520, xFromPaneLeft: 138),
            ]
        )
        let dark1EBatch = try XCTUnwrap(recognizeAuto(dark1E, window: 901))
        let dark1ESummary = summarize(dark1EBatch.1)
        XCTAssertEqual(
            dark1EBatch.1.map { $0["actor"] as? String ?? "?" },
            ["陈", "王3", "林舟 08", "Bo", "阿明 95"],
            "Dark #1E1E1E tight 16px: \(dark1ESummary)"
        )

        // Sample 1B: #242424 gray dark canvas, #5C5C5C 18px labels, 2px tight gap above #343434 peer bubbles
        let grayDark = try renderWindow(
            width: 3024,
            height: 1898,
            sidebarWidth: 718,
            headerHeight: 120,
            composerHeight: 240,
            title: "GRAY DARK LAB (12)",
            theme: .darkGrayCanvas,
            avatars: [
                RenderedAvatar(yTopFromTop: 210, size: 74, fill: .hex(60, 110, 180), accent: .hex(220, 175, 58)),
                RenderedAvatar(yTopFromTop: 375, size: 74, fill: .hex(170, 82, 74), accent: .hex(240, 220, 140)),
                RenderedAvatar(yTopFromTop: 540, size: 74, fill: .hex(68, 152, 108), accent: .hex(210, 235, 170)),
                RenderedAvatar(yTopFromTop: 705, size: 74, fill: .hex(126, 76, 168), accent: .hex(88, 196, 188)),
            ],
            labels: [
                RenderedLabel(text: "陈", xFromPaneLeft: 138, yTopFromTop: 210, fontSize: 18),
                RenderedLabel(text: "王3", xFromPaneLeft: 138, yTopFromTop: 375, fontSize: 18),
                RenderedLabel(text: "陈晨 01", xFromPaneLeft: 138, yTopFromTop: 540, fontSize: 18),
                RenderedLabel(text: "007", xFromPaneLeft: 138, yTopFromTop: 705, fontSize: 18),
            ],
            bubbles: [
                RenderedBubble(side: "peer", lines: ["Gray dark canvas first reply"], yTopFromTop: 234, width: 520, xFromPaneLeft: 138),
                RenderedBubble(side: "peer", lines: ["Gray dark canvas second reply"], yTopFromTop: 399, width: 520, xFromPaneLeft: 138),
                RenderedBubble(side: "peer", lines: ["Gray dark canvas third reply"], yTopFromTop: 564, width: 520, xFromPaneLeft: 138),
                RenderedBubble(side: "peer", lines: ["Gray dark canvas fourth reply"], yTopFromTop: 729, width: 520, xFromPaneLeft: 138),
            ]
        )
        let grayDarkBatch = try XCTUnwrap(recognizeAuto(grayDark, window: 902))
        let grayDarkSummary = summarize(grayDarkBatch.1)
        XCTAssertEqual(
            grayDarkBatch.1.map { $0["actor"] as? String ?? "?" },
            ["陈", "王3", "陈晨 01", "007"],
            "Gray dark #242424: \(grayDarkSummary)"
        )
    }

    // 2. Faint light Retina canvas (#B8B8B8 on #F3F3F3, 3024x1898, 2px tight gap) + dark 3456x2234 & Asian+digit+space names.
    //    Reproduces missed '陈' and 'Bo' AND misread '冻晨 01'/'练晨 01' -> '陈晨 01' on baseline.
    func testLightFaintRetinaAndAsianDigitSpaceNamesViaVision() throws {
        // Sample 2A: Light #B8B8B8 18px labels on 3024x1898 (baseline misses '陈' and 'Bo', misreads '陈晨 01' as '冻晨 01')
        let lightImg = try renderWindow(
            width: 3024,
            height: 1898,
            sidebarWidth: 718,
            headerHeight: 120,
            composerHeight: 240,
            title: "LIGHT FAINT RETINA (16)",
            theme: .lightFaintGray,
            avatars: [
                RenderedAvatar(yTopFromTop: 210, size: 74, fill: .hex(54, 112, 184), accent: .hex(232, 190, 74)),
                RenderedAvatar(yTopFromTop: 375, size: 74, fill: .hex(184, 86, 72), accent: .hex(242, 224, 150)),
                RenderedAvatar(yTopFromTop: 540, size: 74, fill: .hex(62, 154, 114), accent: .hex(198, 232, 154)),
                RenderedAvatar(yTopFromTop: 705, size: 74, fill: .hex(132, 74, 168), accent: .hex(88, 192, 186)),
                RenderedAvatar(yTopFromTop: 870, size: 74, fill: .hex(190, 128, 54), accent: .hex(76, 130, 192)),
                RenderedAvatar(yTopFromTop: 1035, size: 74, fill: .hex(70, 138, 160), accent: .hex(230, 195, 100)),
            ],
            labels: [
                RenderedLabel(text: "陈", xFromPaneLeft: 138, yTopFromTop: 210, fontSize: 18),
                RenderedLabel(text: "林舟 08", xFromPaneLeft: 138, yTopFromTop: 375, fontSize: 18),
                RenderedLabel(text: "Bo", xFromPaneLeft: 138, yTopFromTop: 540, fontSize: 18),
                RenderedLabel(text: "007", xFromPaneLeft: 138, yTopFromTop: 705, fontSize: 18),
                RenderedLabel(text: "小张 2026", xFromPaneLeft: 138, yTopFromTop: 870, fontSize: 18),
                RenderedLabel(text: "陈晨 01", xFromPaneLeft: 138, yTopFromTop: 1035, fontSize: 18),
            ],
            bubbles: [
                RenderedBubble(side: "peer", lines: ["Light faint message one"], yTopFromTop: 234, width: 460, xFromPaneLeft: 138),
                RenderedBubble(side: "peer", lines: ["Light faint message two"], yTopFromTop: 399, width: 460, xFromPaneLeft: 138),
                RenderedBubble(side: "peer", lines: ["Light faint message three"], yTopFromTop: 564, width: 460, xFromPaneLeft: 138),
                RenderedBubble(side: "peer", lines: ["Light faint message four"], yTopFromTop: 729, width: 460, xFromPaneLeft: 138),
                RenderedBubble(side: "peer", lines: ["Light faint message five"], yTopFromTop: 894, width: 460, xFromPaneLeft: 138),
                RenderedBubble(side: "peer", lines: ["Light faint message six"], yTopFromTop: 1059, width: 460, xFromPaneLeft: 138),
            ]
        )
        let lightBatch = try XCTUnwrap(recognizeAuto(lightImg, window: 903))
        let lightSummary = summarize(lightBatch.1)
        XCTAssertEqual(
            lightBatch.1.map { $0["actor"] as? String ?? "?" },
            ["陈", "林舟 08", "Bo", "007", "小张 2026", "陈晨 01"],
            "Light faint Retina: \(lightSummary)"
        )

        // Sample 2B: Tight dark & light back-to-back peer bubbles with spaced/digit labels
        for (idx, theme) in [Theme.darkMediumGray, Theme.lightFaintGray].enumerated() {
            let tightImg = try renderWindow(
                width: 2200,
                height: 1800,
                sidebarWidth: 560,
                title: "TIGHT BACKTOBACK (11)",
                theme: theme,
                avatars: [
                    RenderedAvatar(yTopFromTop: 200, size: 70, fill: .hex(56, 118, 190), accent: .hex(225, 184, 66)),
                    RenderedAvatar(yTopFromTop: 298, size: 70, fill: .hex(174, 82, 74), accent: .hex(240, 210, 130)),
                    RenderedAvatar(yTopFromTop: 396, size: 70, fill: .hex(68, 152, 112), accent: .hex(210, 232, 168)),
                ],
                labels: [
                    RenderedLabel(text: "陈明 2", xFromPaneLeft: 132, yTopFromTop: 198, fontSize: 19),
                    RenderedLabel(text: "陈晨 01", xFromPaneLeft: 132, yTopFromTop: 296, fontSize: 19),
                    RenderedLabel(text: "A9", xFromPaneLeft: 132, yTopFromTop: 394, fontSize: 19),
                ],
                bubbles: [
                    RenderedBubble(side: "peer", lines: ["Tight spaced first reply"], yTopFromTop: 221, width: 380, padY: 12, xFromPaneLeft: 132),
                    RenderedBubble(side: "peer", lines: ["Tight spaced second reply"], yTopFromTop: 319, width: 380, padY: 12, xFromPaneLeft: 132),
                    RenderedBubble(side: "peer", lines: ["Tight spaced third reply"], yTopFromTop: 417, width: 380, padY: 12, xFromPaneLeft: 132),
                ]
            )
            let batch = try XCTUnwrap(recognizeAuto(tightImg, window: UInt32(904 + idx)))
            let summary = summarize(batch.1)
            XCTAssertEqual(
                batch.1.map { $0["actor"] as? String ?? "?" },
                ["陈明 2", "陈晨 01", "A9"],
                "Tight theme \(idx): \(summary)"
            )
        }
    }

    // 3. Low-confidence (0.30) short/numeric/ASCII labels, missed pass-1 names, badge-only pass-1 with missed faint name,
    //    and missed name in a count-less group (where two other speakers prove group status).
    func testLowConfidenceAndMissedPassOneLabelsRecoveredFromExactPixels() throws {
        // Sample 3A: Dark window with simulated pass-1 degradation (0.30 conf on short/numeric, dropped labels, badge-only)
        let img = try renderWindow(
            width: 2400,
            height: 1800,
            sidebarWidth: 600,
            title: "RECOVERY LAB (15)",
            theme: .darkMediumGray,
            avatars: [
                RenderedAvatar(yTopFromTop: 200, size: 74, fill: .hex(58, 114, 186), accent: .hex(232, 185, 62)),
                RenderedAvatar(yTopFromTop: 360, size: 74, fill: .hex(178, 84, 72), accent: .hex(240, 214, 138)),
                RenderedAvatar(yTopFromTop: 520, size: 74, fill: .hex(68, 152, 108), accent: .hex(210, 232, 168)),
                RenderedAvatar(yTopFromTop: 680, size: 74, fill: .hex(126, 76, 168), accent: .hex(88, 196, 188)),
                RenderedAvatar(yTopFromTop: 840, size: 74, fill: .hex(184, 126, 56), accent: .hex(80, 140, 196)),
            ],
            labels: [
                RenderedLabel(text: "王3", xFromPaneLeft: 138, yTopFromTop: 198, fontSize: 19),
                RenderedLabel(text: "Bo", xFromPaneLeft: 138, yTopFromTop: 358, fontSize: 19),
                RenderedLabel(text: "007", xFromPaneLeft: 138, yTopFromTop: 518, fontSize: 19),
                RenderedLabel(text: "陈晨 01", xFromPaneLeft: 138, yTopFromTop: 678, fontSize: 19),
                RenderedLabel(text: "王明", xFromPaneLeft: 138, yTopFromTop: 838, fontSize: 19, prefixBadgeText: "管理员", prefixBadgeFill: .hex(58, 58, 58)),
            ],
            bubbles: [
                RenderedBubble(side: "peer", lines: ["Low confidence CJK digit name"], yTopFromTop: 224, width: 520, xFromPaneLeft: 138),
                RenderedBubble(side: "peer", lines: ["Low confidence short ascii name"], yTopFromTop: 384, width: 520, xFromPaneLeft: 138),
                RenderedBubble(side: "peer", lines: ["Low confidence numeric nickname"], yTopFromTop: 544, width: 520, xFromPaneLeft: 138),
                RenderedBubble(side: "peer", lines: ["Completely missed pass-one label"], yTopFromTop: 704, width: 520, xFromPaneLeft: 138),
                RenderedBubble(side: "peer", lines: ["Badge-only pass-one with missed name"], yTopFromTop: 864, width: 540, xFromPaneLeft: 138),
            ]
        )

        let pane = sensor.detectPaneLeft(cgImage: img, hasSidebar: true)
        let floor = sensor.inputBoundary(cgImage: img, paneLeft: pane)
        let header = try XCTUnwrap(sensor.readChatHeader(img, paneLeft: pane))
        let region = CGRect(x: pane, y: floor, width: 1 - pane, height: header.bodyTop - floor)
        let (rawObs, rgba) = try sensor.runVisionOCRWithBuffer(on: img, probeGreen: true, region: region)

        var simulated: [Item] = []
        var keptBadge = false
        for var ob in rawObs {
            let t = ob.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.contains("陈晨") || t == "01" { continue }
            if t == "管理员" {
                keptBadge = true
                simulated.append(ob)
                continue
            }
            if t.contains("王明") {
                if !keptBadge && t.contains("管理员") {
                    // Simulate pass-1 seeing only the bright badge text "管理员" while missing faint "王明"
                    ob.text = "管理员"
                    ob.w *= 0.45
                    keptBadge = true
                    simulated.append(ob)
                }
                continue
            }
            if t == "王3" || t == "Bo" || t == "007" {
                ob.confidence = 0.30
            }
            simulated.append(ob)
        }

        let batch = try XCTUnwrap(sensor.buildEvents(
            observations: simulated,
            paneLeft: pane,
            overrideTitle: header.label,
            policy: policy,
            window: 906,
            inputFloor: floor,
            headerBottom: header.bodyTop,
            rgba: rgba
        ))
        let summary = summarize(batch.1)
        XCTAssertEqual(
            batch.1.map { $0["actor"] as? String ?? "?" },
            ["王3", "Bo", "007", "陈晨 01", "王明"],
            "Low-conf & missed pass-1: \(summary)"
        )

        // Sample 3B: Header omits member count; two clear speakers establish group, 3rd speaker's faint label missed in pass-1 recovers
        let noCountImg = try renderWindow(
            width: 3024,
            height: 1898,
            sidebarWidth: 718,
            title: "PAPER STUDIO",
            theme: .darkDim1E,
            avatars: [
                RenderedAvatar(yTopFromTop: 210, size: 74, fill: .hex(60, 110, 180), accent: .hex(220, 175, 58)),
                RenderedAvatar(yTopFromTop: 375, size: 74, fill: .hex(170, 82, 74), accent: .hex(240, 220, 140)),
                RenderedAvatar(yTopFromTop: 540, size: 74, fill: .hex(68, 152, 108), accent: .hex(210, 235, 170)),
            ],
            labels: [
                RenderedLabel(text: "Amber", xFromPaneLeft: 138, yTopFromTop: 208, fontSize: 20, colorOverride: NSColor(calibratedWhite: 0.56, alpha: 1)),
                RenderedLabel(text: "Beryl", xFromPaneLeft: 138, yTopFromTop: 373, fontSize: 20, colorOverride: NSColor(calibratedWhite: 0.56, alpha: 1)),
                RenderedLabel(text: "陈", xFromPaneLeft: 138, yTopFromTop: 540, fontSize: 16),
            ],
            bubbles: [
                RenderedBubble(side: "peer", lines: ["First group update without header count"], yTopFromTop: 236, width: 540, xFromPaneLeft: 138),
                RenderedBubble(side: "peer", lines: ["Second group update without header count"], yTopFromTop: 401, width: 540, xFromPaneLeft: 138),
                RenderedBubble(side: "peer", lines: ["Third group update with dim faint name"], yTopFromTop: 561, width: 540, xFromPaneLeft: 138),
            ]
        )
        let noCountBatch = try XCTUnwrap(recognizeAuto(noCountImg, window: 907))
        let noCountSummary = summarize(noCountBatch.1)
        XCTAssertEqual(noCountBatch.0, "PAPER STUDIO")
        XCTAssertEqual(noCountBatch.1.map { $0["actor"] as? String ?? "?" }, ["Amber", "Beryl", "陈"], "\(noCountSummary)")
        XCTAssertTrue(noCountBatch.1.allSatisfy { ($0["context"] as? [String: Any])?["is_group"] as? Bool == true })
    }

    // 4. Fragmented Asian+digit observations (deterministic with vertical jitter + real dark CGImage with weak numeric fragment & partial suffix).
    func testFragmentedAsianDigitAndLowConfSuffixLabels() throws {
        // Sample 4A: Deterministic without rgba — vertically jittered side-by-side fragments on same nickname row
        let detObs = [
            Item(text: "陈晨", x: 0.34, y: 0.783, w: 0.045, h: 0.011, confidence: 0.95, isGreen: false),
            Item(text: "01", x: 0.391, y: 0.7785, w: 0.022, h: 0.008, confidence: 0.90, isGreen: false),
            Item(text: "First fragmented deterministic message", x: 0.342, y: 0.755, w: 0.30, h: 0.015, confidence: 0.95, isGreen: false),
            Item(text: "林舟", x: 0.34, y: 0.684, w: 0.045, h: 0.011, confidence: 0.95, isGreen: false),
            Item(text: "2026", x: 0.394, y: 0.680, w: 0.040, h: 0.008, confidence: 0.90, isGreen: false),
            Item(text: "Second fragmented deterministic message", x: 0.342, y: 0.655, w: 0.30, h: 0.015, confidence: 0.95, isGreen: false),
        ]
        let detBatch = try XCTUnwrap(sensor.buildEvents(
            observations: detObs,
            paneLeft: 0.28,
            overrideTitle: "FRAG DET (9)",
            policy: policy,
            window: 908
        ))
        let detSummary = summarize(detBatch.1)
        XCTAssertEqual(detBatch.1.count, 2, "Det fragmented: \(detSummary)")
        XCTAssertEqual(detBatch.1.map { $0["actor"] as? String ?? "?" }, ["陈晨 01", "林舟 2026"], "\(detSummary)")

        // Sample 4B: Real dark CGImage where pass-1 split "陈晨 01" into "陈晨"(0.9) + "01"(0.30) and left only partial "王"(0.30)
        let img = try renderWindow(
            width: 2200,
            height: 1600,
            sidebarWidth: 560,
            title: "FRAG PIXEL (9)",
            theme: .darkMediumGray,
            avatars: [
                RenderedAvatar(yTopFromTop: 200, size: 72, fill: .hex(56, 114, 184), accent: .hex(232, 185, 62)),
                RenderedAvatar(yTopFromTop: 360, size: 72, fill: .hex(174, 82, 74), accent: .hex(240, 214, 138)),
            ],
            labels: [
                RenderedLabel(text: "陈晨 01", xFromPaneLeft: 136, yTopFromTop: 198, fontSize: 19),
                RenderedLabel(text: "王3", xFromPaneLeft: 136, yTopFromTop: 358, fontSize: 19),
            ],
            bubbles: [
                RenderedBubble(side: "peer", lines: ["Message with low-conf digit fragment"], yTopFromTop: 224, width: 500, xFromPaneLeft: 136),
                RenderedBubble(side: "peer", lines: ["Message with partial dropped suffix"], yTopFromTop: 384, width: 500, xFromPaneLeft: 136),
            ]
        )
        let pane = sensor.detectPaneLeft(cgImage: img, hasSidebar: true)
        let floor = sensor.inputBoundary(cgImage: img, paneLeft: pane)
        let header = try XCTUnwrap(sensor.readChatHeader(img, paneLeft: pane))
        let region = CGRect(x: pane, y: floor, width: 1 - pane, height: header.bodyTop - floor)
        let (rawObs, rgba) = try sensor.runVisionOCRWithBuffer(on: img, probeGreen: true, region: region)

        var fragObs: [Item] = []
        for ob in rawObs {
            let t = ob.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.contains("陈晨") {
                fragObs.append(Item(text: "陈晨", x: ob.x, y: ob.y + 0.002, w: ob.w * 0.55, h: ob.h, confidence: 0.90, isGreen: false))
                fragObs.append(Item(text: "01", x: ob.x + ob.w * 0.62, y: ob.y - 0.001, w: ob.w * 0.35, h: ob.h * 0.78, confidence: 0.30, isGreen: false))
                continue
            }
            if t.contains("王") {
                fragObs.append(Item(text: "王", x: ob.x, y: ob.y, w: ob.w * 0.45, h: ob.h, confidence: 0.30, isGreen: false))
                continue
            }
            fragObs.append(ob)
        }
        let fragBatch = try XCTUnwrap(sensor.buildEvents(
            observations: fragObs,
            paneLeft: pane,
            overrideTitle: header.label,
            policy: policy,
            window: 909,
            inputFloor: floor,
            headerBottom: header.bodyTop,
            rgba: rgba
        ))
        let fragSummary = summarize(fragBatch.1)
        XCTAssertEqual(fragBatch.1.map { $0["actor"] as? String ?? "?" }, ["陈晨 01", "王3"], "Frag pixel: \(fragSummary)")
        // A confident prefix joined to an incomplete digit must be recovered
        // from the complete label band, even though the merged text is long.
        if let index = fragObs.firstIndex(where: { $0.text == "01" && $0.confidence < 0.50 }) {
            fragObs[index].text = "0"
            fragObs[index].w *= 0.5
            let partial = try XCTUnwrap(sensor.buildEvents(observations: fragObs,
                paneLeft: pane, overrideTitle: header.label, policy: policy, window: 929,
                inputFloor: floor, headerBottom: header.bodyTop, rgba: rgba))
            XCTAssertEqual(partial.1.compactMap { $0["actor"] as? String }, ["陈晨 01", "王3"])
        } else {
            XCTFail("The synthetic weak digit control was not exercised")
        }
    }

    // 5. PAIRED NEGATIVE CONTROLS — Hidden labels, avatars with text, neighboring speakers, short peer messages,
    //    stickers/media/voice, quote pills, system notices, time dividers, standalone role badges, clipped boundaries, and reserved self.
    func testPairedNegativeControlsHiddenAvatarsAndNeighbors() throws {
        // Sample 5A: Dark mode hidden labels + solid & patterned avatars containing text ("陈", "01") + short peer bubble ("林舟")
        //            + neighboring speaker ("Alice") tightly above unlabelled peer bubble + self bubble
        let img = try renderWindow(
            width: 2400,
            height: 1800,
            sidebarWidth: 600,
            title: "NEG HIDDEN AVATAR (10)",
            theme: .darkGrayCanvas,
            avatars: [
                // Solid avatar (PeerAvatar returns nil) with crisp text "陈" only 14px left of bubble!
                RenderedAvatar(yTopFromTop: 220, size: 74, fill: .hex(60, 110, 180), accent: nil, text: "陈", xInset: 50),
                RenderedAvatar(yTopFromTop: 320, size: 74, fill: .hex(170, 82, 74), accent: .hex(240, 220, 140), text: "01", xInset: 50),
                RenderedAvatar(yTopFromTop: 430, size: 74, fill: .hex(68, 152, 108), accent: .hex(210, 235, 170), xInset: 50),
                RenderedAvatar(yTopFromTop: 550, size: 74, fill: .hex(126, 76, 168), accent: .hex(88, 196, 188), xInset: 50),
            ],
            labels: [
                RenderedLabel(text: "Alice", xFromPaneLeft: 138, yTopFromTop: 428, fontSize: 19),
            ],
            bubbles: [
                RenderedBubble(side: "peer", lines: ["林舟"], yTopFromTop: 220, width: 130, xFromPaneLeft: 138),
                RenderedBubble(side: "peer", lines: ["Unlabelled message below short peer bubble"], yTopFromTop: 320, width: 580, xFromPaneLeft: 138),
                RenderedBubble(side: "peer", lines: ["Alice neighboring speaker message"], yTopFromTop: 454, width: 480, xFromPaneLeft: 138),
                RenderedBubble(side: "peer", lines: ["Unlabelled tight message below Alice"], yTopFromTop: 550, width: 500, xFromPaneLeft: 138),
                RenderedBubble(side: "self", lines: ["Self reply stays self"], yTopFromTop: 650, width: 320),
            ]
        )
        let batch = try XCTUnwrap(recognizeAuto(img, window: 910))
        let summary = summarize(batch.1)
        XCTAssertEqual(batch.1.count, 5, "Hidden/avatar/neighbor: \(summary)")
        XCTAssertEqual(batch.1.map { $0["actor"] as? String ?? "?" }, ["peer", "peer", "Alice", "peer", "self"], "\(summary)")
        XCTAssertEqual(
            batch.1.map { ($0["content"] as? [String: String])?["text"] ?? "" },
            [
                "林舟",
                "Unlabelled message below short peer bubble",
                "Alice neighboring speaker message",
                "Unlabelled tight message below Alice",
                "Self reply stays self",
            ]
        )
    }

    // 6. PAIRED NEGATIVE CONTROLS — Stickers (including compact text-bearing sticker), voice bubbles,
    //    separate quote pills, centered system notices & time dividers, standalone role badges, reserved "self"/"我", and clipped edges.
    func testPairedNegativeControlsMediaQuotesRolesNoticesClippedAndSelf() throws {
        // Sample 6A: Dark mode sticker with label above, compact text sticker, dark voice bubble with label above,
        //            quote pill, system notice, time divider, standalone role badge, and reserved "self" / "我"
        let img = try renderWindow(
            width: 2400,
            height: 2400,
            sidebarWidth: 600,
            headerHeight: 120,
            composerHeight: 240,
            title: "NEG BOUNDARIES (12)",
            theme: .darkMediumGray,
            avatars: [
                RenderedAvatar(yTopFromTop: 190, size: 74, fill: .hex(60, 110, 180)),
                RenderedAvatar(yTopFromTop: 322, size: 74, fill: .hex(170, 82, 74)),
                RenderedAvatar(yTopFromTop: 462, size: 74, fill: .hex(68, 152, 108)),
                RenderedAvatar(yTopFromTop: 610, size: 74, fill: .hex(126, 76, 168)),
                RenderedAvatar(yTopFromTop: 775, size: 74, fill: .hex(184, 126, 56)),
                RenderedAvatar(yTopFromTop: 980, size: 74, fill: .hex(80, 140, 196)),
                RenderedAvatar(yTopFromTop: 1150, size: 74, fill: .hex(160, 90, 130)),
                RenderedAvatar(yTopFromTop: 1320, size: 74, fill: .hex(90, 160, 130)),
                RenderedAvatar(yTopFromTop: 1490, size: 74, fill: .hex(130, 100, 175)),
            ],
            labels: [
                RenderedLabel(text: "Dave", xFromPaneLeft: 138, yTopFromTop: 188, fontSize: 19),
                RenderedLabel(text: "Frank", xFromPaneLeft: 138, yTopFromTop: 460, fontSize: 19),
                RenderedLabel(text: "Bob", xFromPaneLeft: 138, yTopFromTop: 773, fontSize: 19),
                RenderedLabel(text: "", xFromPaneLeft: 138, yTopFromTop: 1318, fontSize: 19, prefixBadgeText: "管理员", prefixBadgeFill: .hex(58, 58, 58)),
                RenderedLabel(text: "self", xFromPaneLeft: 138, yTopFromTop: 1488, fontSize: 19),
            ],
            bubbles: [
                RenderedBubble(side: "peer", lines: ["Message after colored sticker"], yTopFromTop: 322, width: 480, xFromPaneLeft: 138),
                RenderedBubble(side: "peer", lines: ["Message after dark voice bubble"], yTopFromTop: 556, width: 500, xFromPaneLeft: 138),
                RenderedBubble(side: "peer", lines: ["Message after compact text sticker"], yTopFromTop: 668, width: 500, xFromPaneLeft: 138),
                RenderedBubble(side: "peer", lines: ["Bob reply text"], yTopFromTop: 800, width: 320, xFromPaneLeft: 138),
                RenderedBubble(
                    side: "peer",
                    lines: ["Alice: quoted prior line"],
                    yTopFromTop: 868,
                    width: 360,
                    fontSize: 20,
                    padX: 14,
                    padY: 10,
                    linePitch: 26,
                    xFromPaneLeft: 138,
                    fillOverride: Theme.darkMediumGray.quoteFill,
                    textColorOverride: Theme.darkMediumGray.quoteText
                ),
                RenderedBubble(side: "peer", lines: ["Unlabelled after quote pill"], yTopFromTop: 980, width: 480, xFromPaneLeft: 138),
                RenderedBubble(side: "peer", lines: ["Unlabelled after system notice"], yTopFromTop: 1180, width: 520, xFromPaneLeft: 138),
                RenderedBubble(side: "peer", lines: ["Standalone role badge stays peer"], yTopFromTop: 1354, width: 520, xFromPaneLeft: 138),
                RenderedBubble(side: "peer", lines: ["Reserved self label stays peer"], yTopFromTop: 1516, width: 480, xFromPaneLeft: 138),
            ],
            mediaBoxes: [
                // 68px colored sticker under Dave
                RenderedMediaBox(xFromPaneLeft: 138, yTopFromTop: 218, width: 120, height: 68, fill: .hex(230, 170, 52), borderFill: .hex(180, 120, 30)),
                // Dark voice bubble under Frank
                RenderedMediaBox(xFromPaneLeft: 138, yTopFromTop: 490, width: 92, height: 48, fill: Theme.darkMediumGray.peerBubble),
                RenderedMediaBox(xFromPaneLeft: 156, yTopFromTop: 504, width: 14, height: 20, fill: .hex(217, 217, 217)),
                // Compact 36px colored sticker with text "陈" inside right above unlabelled bubble at 668
                RenderedMediaBox(xFromPaneLeft: 138, yTopFromTop: 626, width: 100, height: 36, fill: .hex(210, 92, 68), text: "陈"),
            ],
            notices: [
                RenderedCenteredNotice(text: "14:32", yTopFromTop: 942, fontSize: 18),
                RenderedCenteredNotice(text: "Eve邀请Frank加入了群聊", yTopFromTop: 1126, fontSize: 20),
            ]
        )
        let batch = try XCTUnwrap(recognizeAuto(img, window: 911))
        let summary = summarize(batch.1)
        let messageEvents = batch.1.filter { (($0["content"] as? [String: String])?["text"] ?? "").count > 4 }
        XCTAssertEqual(messageEvents.count, 8, "Boundaries dark: \(summary)")
        XCTAssertEqual(
            messageEvents.map { $0["actor"] as? String ?? "?" },
            ["peer", "peer", "peer", "Bob", "peer", "peer", "peer", "peer"],
            "\(summary)"
        )
        XCTAssertFalse(
            batch.1.contains { ($0["actor"] as? String) == "陈" || ($0["actor"] as? String) == "Dave" || ($0["actor"] as? String) == "Frank" || ($0["actor"] as? String) == "Alice" || ($0["actor"] as? String) == "self" },
            "Must never assign sticker/media/quote/reserved label as actor: \(summary)"
        )

        // Sample 6B: Compact text sticker AND reserved sentinels ("我", "self") missed in pass-1
        //            must still stay "peer" even when spatial band reread runs on the exact pixels.
        let reservedImg = try renderWindow(
            width: 2200,
            height: 1500,
            sidebarWidth: 560,
            title: "NEG RESERVED MISSED (8)",
            theme: .darkMediumGray,
            labels: [
                RenderedLabel(text: "我", xFromPaneLeft: 136, yTopFromTop: 200, fontSize: 19),
                RenderedLabel(text: "self", xFromPaneLeft: 136, yTopFromTop: 360, fontSize: 19),
            ],
            bubbles: [
                RenderedBubble(side: "peer", lines: ["First bubble under missed wo label"], yTopFromTop: 226, width: 480, xFromPaneLeft: 136),
                RenderedBubble(side: "peer", lines: ["Second bubble under missed self label"], yTopFromTop: 386, width: 480, xFromPaneLeft: 136),
                RenderedBubble(side: "peer", lines: ["Third bubble under missed text sticker"], yTopFromTop: 558, width: 500, xFromPaneLeft: 136),
            ],
            mediaBoxes: [
                RenderedMediaBox(xFromPaneLeft: 136, yTopFromTop: 516, width: 100, height: 36, fill: .hex(210, 92, 68), text: "陈"),
            ]
        )
        let rPane = sensor.detectPaneLeft(cgImage: reservedImg, hasSidebar: true)
        let rFloor = sensor.inputBoundary(cgImage: reservedImg, paneLeft: rPane)
        let rHeader = try XCTUnwrap(sensor.readChatHeader(reservedImg, paneLeft: rPane))
        let rRegion = CGRect(x: rPane, y: rFloor, width: 1 - rPane, height: rHeader.bodyTop - rFloor)
        let (rRaw, rRgba) = try sensor.runVisionOCRWithBuffer(on: reservedImg, probeGreen: true, region: rRegion)
        let rOnlyBubbles = rRaw.filter { $0.text.count >= 10 }
        let rBatch = try XCTUnwrap(sensor.buildEvents(
            observations: rOnlyBubbles, paneLeft: rPane, overrideTitle: rHeader.label,
            policy: policy, window: 912, inputFloor: rFloor, headerBottom: rHeader.bodyTop, rgba: rRgba
        ))
        let rSummary = summarize(rBatch.1)
        XCTAssertEqual(rBatch.1.count, 3, "Missed reserved/sticker: \(rSummary)")
        XCTAssertEqual(rBatch.1.map { $0["actor"] as? String ?? "?" }, ["peer", "peer", "peer"], "\(rSummary)")

        // Sample 6C: Top-clipped nickname at header boundary (half cut off by header bar) must NOT fabricate a partial name
        let clippedTop = try renderWindow(
            width: 2400,
            height: 1600,
            sidebarWidth: 600,
            headerHeight: 120,
            title: "NEG CLIPPED (8)",
            theme: .darkMediumGray,
            labels: [
                RenderedLabel(text: "陈晨 01", xFromPaneLeft: 138, yTopFromTop: 112, fontSize: 22),
            ],
            bubbles: [
                RenderedBubble(side: "peer", lines: ["Bubble right under clipped top label"], yTopFromTop: 142, width: 520, xFromPaneLeft: 138),
            ]
        )
        let clippedBatch = try XCTUnwrap(recognizeAuto(clippedTop, window: 913))
        let clippedSummary = summarize(clippedBatch.1)
        XCTAssertEqual(clippedBatch.1.count, 1, "Clipped top: \(clippedSummary)")
        XCTAssertEqual(clippedBatch.1[0]["actor"] as? String, "peer", "Clipped top label must not be trusted: \(clippedSummary)")
    }

    // 7. Policy, direct-chat preservation, pause, redacted tier, and conflicting windowTitle controls
    func testDirectChatPolicyRedactedAndPausePreserved() throws {
        // Sample 7A: Direct 1:1 chat with no count and one caption stays non-group
        let directImg = try renderWindow(
            width: 2200,
            height: 1600,
            sidebarWidth: 560,
            title: "LIN ZHOU",
            theme: .darkMediumGray,
            labels: [
                RenderedLabel(text: "Detail", xFromPaneLeft: 136, yTopFromTop: 198, fontSize: 19),
            ],
            bubbles: [
                RenderedBubble(side: "peer", lines: ["One to one message one"], yTopFromTop: 226, width: 420, xFromPaneLeft: 136),
                RenderedBubble(side: "peer", lines: ["One to one message two"], yTopFromTop: 340, width: 420, xFromPaneLeft: 136),
            ]
        )
        let directBatch = try XCTUnwrap(recognizeAuto(directImg, window: 914))
        XCTAssertTrue(directBatch.1.allSatisfy { ($0["context"] as? [String: Any])?["is_group"] as? Bool == false })
        XCTAssertTrue(directBatch.1.allSatisfy { $0["actor"] as? String == "LIN ZHOU" })

        // Sample 7B: Paused sensor & conflicting windowTitle fail closed
        let paused = NativeWeChatOCRSensor(engine: engine, isPaused: { true }, onCaptureSummary: { _, _ in })
        let pane = paused.detectPaneLeft(cgImage: directImg, hasSidebar: true)
        let floor = paused.inputBoundary(cgImage: directImg, paneLeft: pane)
        XCTAssertNil(try paused.recognizeChat(directImg, paneLeft: pane, inputFloor: floor, window: 915, windowTitle: nil, policy: policy))
        XCTAssertNil(try sensor.recognizeChat(directImg, paneLeft: pane, inputFloor: floor, window: 916, windowTitle: "OTHER ROOM", policy: policy))

        // Sample 7C: Redacted tier preserves redaction and does not run spatial label reread
        let groupImg = try renderWindow(
            width: 2200,
            height: 1400,
            sidebarWidth: 560,
            title: "REDACTED ROOM (6)",
            theme: .darkMediumGray,
            labels: [
                RenderedLabel(text: "陈晨 01", xFromPaneLeft: 136, yTopFromTop: 198, fontSize: 19),
            ],
            bubbles: [
                RenderedBubble(side: "peer", lines: ["Redacted message content"], yTopFromTop: 224, width: 420, xFromPaneLeft: 136),
            ]
        )
        let gPane = sensor.detectPaneLeft(cgImage: groupImg, hasSidebar: true)
        let gFloor = sensor.inputBoundary(cgImage: groupImg, paneLeft: gPane)
        let gHeader = try XCTUnwrap(sensor.readChatHeader(groupImg, paneLeft: gPane))
        let gRegion = CGRect(x: gPane, y: gFloor, width: 1 - gPane, height: gHeader.bodyTop - gFloor)
        let (gRaw, gRgba) = try sensor.runVisionOCRWithBuffer(on: groupImg, probeGreen: true, region: gRegion)
        let gOnlyBubbles = gRaw.filter { $0.text.contains("Redacted") }
        var redactedPolicy = ChatAmbientPolicy(ocrCaptureAllLocalOnly: true)
        let sid = ChatAmbientPolicy.canonicalSessionID(for: "REDACTED ROOM")
        redactedPolicy.allowSessions = [sid]
        redactedPolicy.sessionTiers = [sid: "redacted"]
        let redBatch = try XCTUnwrap(sensor.buildEvents(
            observations: gOnlyBubbles, paneLeft: gPane, overrideTitle: gHeader.label,
            policy: redactedPolicy, window: 917, inputFloor: gFloor, headerBottom: gHeader.bodyTop, rgba: gRgba
        ))
        XCTAssertEqual(redBatch.1.count, 1)
        XCTAssertEqual((redBatch.1[0]["privacy"] as? [String: Any])?["tier"] as? String, "redacted")
        XCTAssertEqual(redBatch.1[0]["actor"] as? String, "peer", "Redacted tier must not trigger spatial label reread")
    }

    func testDistinguishDashFromHanNumeralAndPreserveNumberSpacing() throws {
        try verifyRenderedNames(["竹舟 08", "冬青—周末 5月8号", "peer", "冬青一周末 5月8号", "方舟09"])
    }

    func testDigitAfterSingleCharacterOnlyChangesSpacingWithPixelEvidence() throws {
        try verifyRenderedNames(["新 8", "新8", "peer", "白岩 2", "白岩2"])
    }

    private func verifyRenderedNames(_ people: [String]) throws {
        for (i, theme) in [Theme.darkDim1E, .darkGrayCanvas, .lightFaintGray, .lightFaintGray].enumerated() {
            let size: CGFloat = i.isMultiple(of: 2) ? 18 : 36
            var avatars: [RenderedAvatar] = []
            var labels: [RenderedLabel] = []
            var bubbles: [RenderedBubble] = []
            for (j, name) in people.enumerated() {
                let y = CGFloat(191 + j * 234)
                avatars.append(RenderedAvatar(yTopFromTop: y, size: 92, fill: .hex(61 + j * 21, 106, 213 - j * 23)))
                // No nickname above the middle bubble. Never borrow a name from a neighbour.
                if j != 2 {
                    labels.append(RenderedLabel(text: name, xFromPaneLeft: 162, yTopFromTop: y, fontSize: size))
                }
                bubbles.append(RenderedBubble(side: "peer", lines: ["第\(j + 1)份材料明早确认"],
                    yTopFromTop: y + round(size * 1.42) + 5, width: 543, fontSize: 36, xFromPaneLeft: 162))
            }
            let image = try renderWindow(width: 3000, height: 1820, sidebarWidth: 710,
                headerHeight: 134, composerHeight: 412, title: "木工社 (28)", titleFontSize: 38,
                theme: theme, avatars: avatars, labels: labels, bubbles: bubbles)
            let chat = try XCTUnwrap(recognizeAuto(image, window: UInt32(3200 + i)))
            XCTAssertEqual(chat.0, "木工社")
            XCTAssertEqual(chat.1.compactMap { $0["actor"] as? String }, people, "layout \(i)")
        }
    }

    func testSpellingNeedsAnExactVisibleLabelAndHasABoundedFrameBudget() throws {
        let printed = "冬青—周末 5月8号", fused = "冬青一周末5月8号"
        let image = try renderWindow(width: 1800, height: 1100, sidebarWidth: 560, title: "纸艺 (6)",
            labels: [RenderedLabel(text: printed, xFromPaneLeft: 162, yTopFromTop: 350, fontSize: 36)])
        typealias Sensor = NativeWeChatOCRSensor
        let body = try XCTUnwrap(Sensor.RGBABuffer(cgImage: image))
        let rect = CGRect(x: 718.0 / 1800, y: 700.0 / 1100, width: 306.0 / 1800, height: 56.0 / 1100)
        var spelling = Sensor.ChatLineSpelling()
        for _ in 0..<10 {
            XCTAssertEqual(spelling.confirmNickname(fused, at: rect, in: body), printed)
        }
        XCTAssertEqual(spelling.confirmNickname(fused, at: rect, in: body), fused)
        var fresh = Sensor.ChatLineSpelling()
        let unrelated = "青霜一周末5月8号"
        XCTAssertEqual(fresh.confirmNickname(unrelated, at: rect, in: body), unrelated)
        XCTAssertEqual(fresh.confirmNickname(fused, at: rect.insetBy(dx: 0.03, dy: 0), in: body), fused)
        XCTAssertEqual(fresh.confirmNickname(fused, at: .zero, in: body), fused)
        XCTAssertEqual(fresh.confirmNickname(fused, at: .null, in: body), fused)
        XCTAssertEqual(fresh.confirmNickname(fused, at: .infinite, in: body), fused)
    }

    func testReplySpacingUsesEachBubbleAndCannotChangeLetters() throws {
        typealias Sensor = NativeWeChatOCRSensor
        let spaced = "Please check this", fused = "Pleasecheck this"
        for dark in [true, false] {
            let image = try renderChatFixture([spaced, fused], header: "Test workshop", dark: dark)
            let rgba = try XCTUnwrap(Sensor.RGBABuffer(cgImage: image))
            var checks = Sensor.ChatLineSpelling()
            let forms: Set = [fused, spaced]
            for i in 0...1 {
                let top = 310 + i * 216
                let rect = CGRect(x: 745.0 / 2000, y: CGFloat(1600 - top - 46) / 1600,
                                  width: 342.0 / 2000, height: 49.0 / 1600)
                let fill = Int(rgba.bytes[((top + 14) * rgba.width + 735) * 4 + 1])
                let printed = i == 0 ? spaced : fused
                let misread = i == 0 ? fused : spaced
                XCTAssertEqual(checks.confirmReply(misread, forms: forms, at: rect, in: rgba, fill: fill), printed)
                XCTAssertEqual(checks.confirmReply(printed, forms: forms, at: rect, in: rgba, fill: fill), printed)
                let wrong = "Please check that"
                XCTAssertEqual(checks.confirmReply(wrong, forms: [wrong, printed], at: rect, in: rgba, fill: fill), wrong)
                XCTAssertEqual(checks.confirmReply(misread, forms: [misread], at: rect, in: rgba, fill: fill), misread)
                XCTAssertEqual(checks.confirmReply(misread, forms: forms, at: rect.insetBy(dx: 0.03, dy: 0),
                                                   in: rgba, fill: fill), misread)
            }
        }
        for protected in ["ABC 123456", "https://example.invalid", "a.b", "quoted: word", "One\nTwo"] {
            XCTAssertNil(Sensor.ChatLineSpelling.replyKey(protected))
        }
    }

    func testNoWeakNicknameCanGainCertaintyFromRoleOrPrefix() throws {
        let image = try renderWindow(width: 2400, height: 2000, sidebarWidth: 600, title: "Sketch circle",
            theme: .darkDim1E,
            labels: [
                RenderedLabel(text: "王3", xFromPaneLeft: 138, yTopFromTop: 210, fontSize: 16,
                              prefixBadgeText: "管理员", prefixBadgeFill: .hex(58, 58, 58)),
                RenderedLabel(text: "Amber", xFromPaneLeft: 138, yTopFromTop: 380,
                              colorOverride: NSColor(calibratedWhite: 0.56, alpha: 1)),
                RenderedLabel(text: "Beryl", xFromPaneLeft: 138, yTopFromTop: 550,
                              colorOverride: NSColor(calibratedWhite: 0.56, alpha: 1))
            ], bubbles: [
                RenderedBubble(side: "peer", lines: ["First admin note"], yTopFromTop: 244, width: 500, xFromPaneLeft: 138),
                RenderedBubble(side: "peer", lines: ["Second short reply"], yTopFromTop: 408, width: 500, xFromPaneLeft: 138),
                RenderedBubble(side: "peer", lines: ["Third short reply"], yTopFromTop: 578, width: 500, xFromPaneLeft: 138)
            ])
        let batch = try XCTUnwrap(recognizeAuto(image, window: 4500))
        XCTAssertEqual(batch.1.compactMap { $0["actor"] as? String }, ["王3", "Amber", "Beryl"])
        let canvas = try XCTUnwrap(NativeWeChatOCRSensor.RGBABuffer(cgImage: image))
        // An isolated, already verified label beside an avatar is excluded
        // from body text too. It must retain its name without a third read.
        var confirmed = Item(text: "Quartz", x: 0.56, y: 0.55, w: 0.055, h: 0.01, confidence: 1, isGreen: false)
        confirmed.labelOnly = true
        var exhausted = 0
        XCTAssertEqual(sensor.checkSenderLabel(confirmed, in: canvas, budget: &exhausted), "Quartz")
        for name in ["管理员 1", "0 群主", "青禾 0", "管理员 王"] {
            var fragment = Item(text: name, x: 0.56, y: 0.55, w: 0.055, h: 0.01, confidence: 0.30, isGreen: false)
            fragment.labelOnly = true
            var budget = 0
            XCTAssertNil(sensor.checkSenderLabel(fragment, in: canvas, budget: &budget))
            budget = 4
            XCTAssertNil(sensor.checkSenderLabel(fragment, in: canvas, budget: &budget))
        }
    }
}
