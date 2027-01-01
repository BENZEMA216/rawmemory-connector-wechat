import AppKit
import CoreGraphics
import XCTest
@testable import WeChatConnectorHelper

/// Offline synthetic CGImage (real Apple Vision) and deterministic observation regression tests
/// for visible group chat sender attribution and message separation.
/// Uses synthetic fixtures only — zero real user data, no network, no live windows.
final class GroupSenderReliabilityTests: XCTestCase {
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

        static let lightWeChat4 = Theme(
            sidebar: .hex(247, 247, 247),
            divider: .hex(229, 229, 229),
            canvas: .hex(243, 243, 243),
            headerBg: .hex(243, 243, 243),
            headerText: .black,
            peerBubble: .hex(255, 255, 255),
            peerText: .black,
            selfBubble: .hex(149, 236, 105),
            selfText: .black,
            labelText: NSColor(calibratedWhite: 0.54, alpha: 1.0),
            quoteFill: .hex(230, 230, 230),
            quoteText: NSColor(calibratedWhite: 0.42, alpha: 1.0)
        )

        static let lightFaintGrayLabel = Theme(
            sidebar: .hex(247, 247, 247),
            divider: .hex(229, 229, 229),
            canvas: .hex(243, 243, 243),
            headerBg: .hex(243, 243, 243),
            headerText: .black,
            peerBubble: .hex(255, 255, 255),
            peerText: .black,
            selfBubble: .hex(149, 236, 105),
            selfText: .black,
            labelText: NSColor(calibratedWhite: 0.62, alpha: 1.0), // #9E9E9E realistic macOS WeChat gray
            quoteFill: .hex(230, 230, 230),
            quoteText: NSColor(calibratedWhite: 0.45, alpha: 1.0)
        )

        static let darkWeChat4 = Theme(
            sidebar: .hex(29, 29, 29),
            divider: .hex(44, 44, 44),
            canvas: .hex(25, 25, 25),
            headerBg: .hex(25, 25, 25),
            headerText: .white,
            peerBubble: .hex(44, 44, 44),
            peerText: .white,
            selfBubble: .hex(38, 108, 67),
            selfText: .white,
            labelText: NSColor(calibratedWhite: 0.48, alpha: 1.0), // #7A7A7A dark mode gray
            quoteFill: .hex(34, 34, 34),
            quoteText: NSColor(calibratedWhite: 0.56, alpha: 1.0)
        )
    }

    private struct RenderedAvatar {
        let side: String
        let yTopFromTop: CGFloat
        let size: CGFloat
        let fill: RGB
        let text: String?
        let textColor: NSColor
        let xInset: CGFloat = 40
        let textOffsetY: CGFloat?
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
            fontSize: CGFloat = 22,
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
    }

    private struct RenderedCenteredNotice {
        let text: String
        let yTopFromTop: CGFloat
        let fontSize: CGFloat
    }

    private func renderGroupWindow(
        width: Int = 2000,
        height: Int = 2000,
        sidebarWidth: Int = 560,
        headerHeight: Int = 120,
        composerHeight: Int = 260,
        title: String,
        titleTopOffset: CGFloat = 46,
        titleFontSize: CGFloat = 34,
        theme: Theme = .lightWeChat4,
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

        ctx.setFillColor(red: theme.headerBg.r, green: theme.headerBg.g, blue: theme.headerBg.b, alpha: 1)
        ctx.fill(CGRect(x: sideW, y: h - CGFloat(headerHeight), width: w - sideW, height: CGFloat(headerHeight)))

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

        ctx.setFillColor(red: theme.divider.r, green: theme.divider.g, blue: theme.divider.b, alpha: 1)
        ctx.fill(CGRect(x: sideW, y: h - CGFloat(headerHeight), width: w - sideW, height: 2))
        ctx.fill(CGRect(x: sideW, y: CGFloat(composerHeight), width: w - sideW, height: 2))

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
            ctx.setFillColor(red: fill.r, green: fill.g, blue: fill.b, alpha: 1)
            ctx.fill(CGRect(x: bx, y: by, width: b.width, height: bubbleH))
        }

        for av in avatars {
            let ax = av.side == "self" ? (w - av.xInset - av.size) : (sideW + av.xInset)
            let ay = h - av.yTopFromTop - av.size
            ctx.setFillColor(red: av.fill.r, green: av.fill.g, blue: av.fill.b, alpha: 1)
            ctx.fill(CGRect(x: ax, y: ay, width: av.size, height: av.size))
        }

        let nameAttrsForMeasure: (CGFloat) -> [NSAttributedString.Key: Any] = { size in
            [.font: NSFont.systemFont(ofSize: size, weight: .regular)]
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
            let nameW = (lb.text as NSString).size(withAttributes: nameAttrsForMeasure(lb.fontSize)).width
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
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)

        let titleY = h - titleTopOffset - titleFontSize
        (title as NSString).draw(at: NSPoint(x: sideW + 46, y: titleY), withAttributes: [
            .font: NSFont.systemFont(ofSize: titleFontSize, weight: .medium),
            .foregroundColor: theme.headerText,
        ])

        for av in avatars {
            if let text = av.text {
                let ax = av.side == "self" ? (w - av.xInset - av.size) : (sideW + av.xInset)
                let ay = h - av.yTopFromTop - av.size
                let dy = av.textOffsetY ?? (av.size * 0.25)
                (text as NSString).draw(at: NSPoint(x: ax + 10, y: ay + dy), withAttributes: [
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

    // 1. Small gray and short sender labels in light & dark mode with realistic tight bubble spacing
    func testSmallGrayShortAndTightGroupSenderLabelsViaVision() throws {
        // Light mode with realistic #9E9E9E small 20px labels sitting 4px above peer bubbles
        let lightImg = try renderGroupWindow(
            width: 2000,
            height: 2000,
            sidebarWidth: 560,
            title: "GRAY LAB (12)",
            theme: .lightFaintGrayLabel,
            labels: [
                RenderedLabel(text: "李", yTopFromTop: 220, fontSize: 20),
                RenderedLabel(text: "王明", yTopFromTop: 340, fontSize: 20),
                RenderedLabel(text: "Bo", yTopFromTop: 460, fontSize: 20),
                RenderedLabel(text: "小A", yTopFromTop: 580, fontSize: 20),
            ],
            bubbles: [
                RenderedBubble(side: "peer", lines: ["First update from single char sender"], yTopFromTop: 248, width: 520),
                RenderedBubble(side: "peer", lines: ["Second update from two char sender"], yTopFromTop: 368, width: 520),
                RenderedBubble(side: "peer", lines: ["Third update from short ascii sender"], yTopFromTop: 488, width: 520),
                RenderedBubble(side: "peer", lines: ["Fourth update from mixed short sender"], yTopFromTop: 608, width: 520),
            ]
        )

        let lightBatch = try XCTUnwrap(recognizeAuto(lightImg, window: 301))
        let lightSummary = summarize(lightBatch.1)
        XCTAssertEqual(lightBatch.1.count, 4, "Light gray labels: \(lightSummary)")
        if lightBatch.1.count == 4 {
            XCTAssertEqual(lightBatch.1[0]["actor"] as? String, "李", "\(lightSummary)")
            XCTAssertEqual(lightBatch.1[1]["actor"] as? String, "王明", "\(lightSummary)")
            XCTAssertEqual(lightBatch.1[2]["actor"] as? String, "Bo", "\(lightSummary)")
            XCTAssertEqual(lightBatch.1[3]["actor"] as? String, "小A", "\(lightSummary)")
        }

        // Dark mode with #7A7A7A 20px labels sitting 4px above #2C2C2C peer bubbles
        let darkImg = try renderGroupWindow(
            width: 2000,
            height: 2000,
            sidebarWidth: 560,
            title: "DARK GRAY LAB (9)",
            theme: .darkWeChat4,
            labels: [
                RenderedLabel(text: "陈", yTopFromTop: 220, fontSize: 20),
                RenderedLabel(text: "Li", yTopFromTop: 340, fontSize: 20),
                RenderedLabel(text: "林舟", yTopFromTop: 460, fontSize: 20),
            ],
            bubbles: [
                RenderedBubble(side: "peer", lines: ["Dark mode message one"], yTopFromTop: 248, width: 420),
                RenderedBubble(side: "peer", lines: ["Dark mode message two"], yTopFromTop: 368, width: 420),
                RenderedBubble(side: "peer", lines: ["Dark mode message three"], yTopFromTop: 488, width: 420),
            ]
        )

        let darkBatch = try XCTUnwrap(recognizeAuto(darkImg, window: 302))
        let darkSummary = summarize(darkBatch.1)
        XCTAssertEqual(darkBatch.1.count, 3, "Dark gray labels: \(darkSummary)")
        if darkBatch.1.count == 3 {
            XCTAssertEqual(darkBatch.1[0]["actor"] as? String, "陈", "\(darkSummary)")
            XCTAssertEqual(darkBatch.1[1]["actor"] as? String, "Li", "\(darkSummary)")
            XCTAssertEqual(darkBatch.1[2]["actor"] as? String, "林舟", "\(darkSummary)")
        }
    }

    // 2. Long, mixed-character, and punctuated sender labels (including compact pane relWidth > 0.50 & count > 32)
    func testLongMixedAndPunctuatedSenderLabelsViaVision() throws {
        // Compact 1300px window (sidebar 480 -> pane 820px): long nickname exceeds relWidth 0.50 and 32 chars
        let img = try renderGroupWindow(
            width: 1300,
            height: 1600,
            sidebarWidth: 480,
            headerHeight: 120,
            composerHeight: 220,
            title: "PUNCT LAB (16)",
            theme: .lightWeChat4,
            labels: [
                RenderedLabel(text: "Alice, PM", xFromPaneLeft: 132, yTopFromTop: 200, fontSize: 22),
                RenderedLabel(text: "张三，前端", xFromPaneLeft: 132, yTopFromTop: 340, fontSize: 22),
                RenderedLabel(text: "Alex Rivera - Platform Engineering (SH)", xFromPaneLeft: 132, yTopFromTop: 480, fontSize: 21),
                RenderedLabel(text: "Dr. Lin @Acme", xFromPaneLeft: 132, yTopFromTop: 620, fontSize: 22),
            ],
            bubbles: [
                RenderedBubble(side: "peer", lines: ["Comma in English nickname"], yTopFromTop: 234, width: 420),
                RenderedBubble(side: "peer", lines: ["Comma in Chinese nickname"], yTopFromTop: 374, width: 420),
                RenderedBubble(side: "peer", lines: ["Long nickname over 32 chars and wide"], yTopFromTop: 514, width: 480),
                RenderedBubble(side: "peer", lines: ["Dot and corp suffix nickname"], yTopFromTop: 654, width: 440),
            ]
        )

        let batch = try XCTUnwrap(recognizeAuto(img, window: 303))
        let summary = summarize(batch.1)
        XCTAssertEqual(batch.1.count, 4, "Punctuated/long labels: \(summary)")
        guard batch.1.count == 4 else { return }

        XCTAssertEqual(batch.1[0]["actor"] as? String, "Alice, PM", "\(summary)")
        XCTAssertEqual(batch.1[1]["actor"] as? String, "张三，前端", "\(summary)")
        let thirdActor = (batch.1[2]["actor"] as? String ?? "")
            .replacingOccurrences(of: "（", with: "(")
            .replacingOccurrences(of: "）", with: ")")
        XCTAssertEqual(thirdActor, "Alex Rivera - Platform Engineering (SH)", "\(summary)")
        XCTAssertEqual(batch.1[3]["actor"] as? String, "Dr. Lin @Acme", "\(summary)")
    }

    // 3. Role badges: prefix & suffix (distinct space + 管理员/群主), neutral gray badges in dark mode, and unmerged badge rows
    func testRoleBadgesPrefixSuffixNeutralAndPreservedNicknames() throws {
        // Vision test: prefix badge, suffix badges ("Carol 管理员", "Dave 群主"), dark mode neutral gray badge, and non-badge "系统管理员"
        let lightImg = try renderGroupWindow(
            width: 2200,
            height: 2200,
            sidebarWidth: 560,
            title: "BADGE LAB (18)",
            theme: .lightWeChat4,
            labels: [
                RenderedLabel(text: "Alice", yTopFromTop: 200, fontSize: 22, prefixBadgeText: "群主", prefixBadgeFill: .hex(235, 165, 55)),
                RenderedLabel(text: "Carol", yTopFromTop: 340, fontSize: 22, suffixBadgeText: "管理员", suffixBadgeFill: .hex(62, 181, 117)),
                RenderedLabel(text: "Dave", yTopFromTop: 480, fontSize: 22, suffixBadgeText: "群主", suffixBadgeFill: .hex(235, 165, 55)),
                RenderedLabel(text: "系统管理员", yTopFromTop: 620, fontSize: 22),
            ],
            bubbles: [
                RenderedBubble(side: "peer", lines: ["Prefix owner badge message"], yTopFromTop: 238, width: 460),
                RenderedBubble(side: "peer", lines: ["Suffix admin badge message"], yTopFromTop: 378, width: 460),
                RenderedBubble(side: "peer", lines: ["Suffix owner badge message"], yTopFromTop: 518, width: 460),
                RenderedBubble(side: "peer", lines: ["Nickname containing admin without space"], yTopFromTop: 658, width: 520),
            ]
        )

        let lightBatch = try XCTUnwrap(recognizeAuto(lightImg, window: 304))
        let lightSummary = summarize(lightBatch.1)
        XCTAssertEqual(lightBatch.1.count, 4, "Role badge light: \(lightSummary)")
        if lightBatch.1.count == 4 {
            XCTAssertEqual(lightBatch.1[0]["actor"] as? String, "Alice", "\(lightSummary)")
            XCTAssertEqual(lightBatch.1[1]["actor"] as? String, "Carol", "\(lightSummary)")
            XCTAssertEqual(lightBatch.1[2]["actor"] as? String, "Dave", "\(lightSummary)")
            XCTAssertEqual(lightBatch.1[3]["actor"] as? String, "系统管理员", "\(lightSummary)")
        }

        // Dark mode with neutral gray role pill (#3A3A3A on #191919 canvas -> backdrop probe trap!)
        let darkImg = try renderGroupWindow(
            width: 2200,
            height: 1800,
            sidebarWidth: 560,
            title: "DARK BADGE LAB (10)",
            theme: .darkWeChat4,
            labels: [
                RenderedLabel(text: "Bob", yTopFromTop: 210, fontSize: 22, prefixBadgeText: "管理员", prefixBadgeFill: .hex(58, 58, 58)),
                RenderedLabel(text: "林舟", yTopFromTop: 360, fontSize: 22, suffixBadgeText: "管理员", suffixBadgeFill: .hex(58, 58, 58)),
            ],
            bubbles: [
                RenderedBubble(side: "peer", lines: ["Dark mode prefix gray badge"], yTopFromTop: 248, width: 460),
                RenderedBubble(side: "peer", lines: ["Dark mode suffix gray badge"], yTopFromTop: 398, width: 460),
            ]
        )

        let darkBatch = try XCTUnwrap(recognizeAuto(darkImg, window: 305))
        let darkSummary = summarize(darkBatch.1)
        XCTAssertEqual(darkBatch.1.count, 2, "Role badge dark: \(darkSummary)")
        if darkBatch.1.count == 2 {
            XCTAssertEqual(darkBatch.1[0]["actor"] as? String, "Bob", "\(darkSummary)")
            XCTAssertEqual(darkBatch.1[1]["actor"] as? String, "林舟", "\(darkSummary)")
        }

        // Deterministic observations: suffix badge + slightly vertically misaligned separate badge fragment
        let obs = [
            Item(text: "Erin 管理员", x: 0.34, y: 0.78, w: 0.14, h: 0.011, confidence: 0.95, isGreen: false),
            Item(text: "First deterministic badge msg", x: 0.345, y: 0.755, w: 0.28, h: 0.014, confidence: 0.95, isGreen: false),
            Item(text: "Frank 群主", x: 0.34, y: 0.68, w: 0.12, h: 0.011, confidence: 0.95, isGreen: false),
            Item(text: "Second deterministic badge msg", x: 0.345, y: 0.655, w: 0.28, h: 0.014, confidence: 0.95, isGreen: false),
            // Separate badge fragment sitting slightly lower than the nickname on the same label row
            Item(text: "Grace", x: 0.34, y: 0.583, w: 0.06, h: 0.011, confidence: 0.95, isGreen: false),
            Item(text: "管理员", x: 0.41, y: 0.575, w: 0.05, h: 0.010, confidence: 0.95, isGreen: false),
            Item(text: "Third msg with offset suffix badge", x: 0.345, y: 0.553, w: 0.28, h: 0.014, confidence: 0.95, isGreen: false),
        ]
        let detBatch = try XCTUnwrap(sensor.buildEvents(
            observations: obs,
            paneLeft: 0.28,
            overrideTitle: "BADGE DET (7)",
            policy: policy,
            window: 306
        ))
        let detSummary = summarize(detBatch.1)
        XCTAssertEqual(detBatch.1.count, 3, "Deterministic badge: \(detSummary)")
        if detBatch.1.count == 3 {
            XCTAssertEqual(detBatch.1[0]["actor"] as? String, "Erin", "\(detSummary)")
            XCTAssertEqual(detBatch.1[1]["actor"] as? String, "Frank", "\(detSummary)")
            XCTAssertEqual(detBatch.1[2]["actor"] as? String, "Grace", "\(detSummary)")
        }
    }

    // 4. Reserved sender labels ("self", "Self", "SELF", "self 管理员") must never produce false actor "self"
    func testReservedSenderLabelsNeverAssignFalseSelf() throws {
        // Vision test: Alice -> peer nicknamed "self" -> peer nicknamed "Self 管理员" -> real right self -> peer nicknamed "self-host"
        let img = try renderGroupWindow(
            width: 2200,
            height: 2200,
            sidebarWidth: 560,
            title: "RESERVED LAB (9)",
            theme: .lightWeChat4,
            labels: [
                RenderedLabel(text: "Alice", yTopFromTop: 200, fontSize: 22),
                RenderedLabel(text: "self", yTopFromTop: 325, fontSize: 22),
                RenderedLabel(text: "Self", yTopFromTop: 455, fontSize: 22, suffixBadgeText: "管理员", suffixBadgeFill: .hex(62, 181, 117)),
                RenderedLabel(text: "self-host", yTopFromTop: 720, fontSize: 22),
            ],
            bubbles: [
                RenderedBubble(side: "peer", lines: ["Message from Alice"], yTopFromTop: 236, width: 380),
                RenderedBubble(side: "peer", lines: ["Message from peer nicknamed self"], yTopFromTop: 361, width: 480),
                RenderedBubble(side: "peer", lines: ["Message from peer Self admin"], yTopFromTop: 491, width: 460),
                RenderedBubble(side: "self", lines: ["Genuine right green self message"], yTopFromTop: 600, width: 460),
                RenderedBubble(side: "peer", lines: ["Message from self-host member"], yTopFromTop: 756, width: 460),
            ]
        )

        let batch = try XCTUnwrap(recognizeAuto(img, window: 307))
        let summary = summarize(batch.1)
        XCTAssertEqual(batch.1.count, 5, "Reserved label Vision: \(summary)")
        guard batch.1.count == 5 else { return }

        XCTAssertEqual(batch.1[0]["actor"] as? String, "Alice", "\(summary)")
        XCTAssertEqual(batch.1[1]["actor"] as? String, "peer", "Peer nicknamed 'self' must fall back to 'peer', never 'self': \(summary)")
        XCTAssertEqual((batch.1[1]["context"] as? [String: Any])?["bubble_side"] as? String, "peer")
        XCTAssertEqual((batch.1[1]["content"] as? [String: String])?["text"], "Message from peer nicknamed self")

        XCTAssertEqual(batch.1[2]["actor"] as? String, "peer", "Peer nicknamed 'Self 管理员' must fall back to 'peer': \(summary)")
        XCTAssertEqual((batch.1[2]["context"] as? [String: Any])?["bubble_side"] as? String, "peer")
        XCTAssertEqual((batch.1[2]["content"] as? [String: String])?["text"], "Message from peer Self admin")

        XCTAssertEqual(batch.1[3]["actor"] as? String, "self", "\(summary)")
        XCTAssertEqual((batch.1[3]["context"] as? [String: Any])?["bubble_side"] as? String, "self")

        XCTAssertEqual(batch.1[4]["actor"] as? String, "self-host", "Non-reserved substring nickname must be preserved: \(summary)")

        // Deterministic observation test (rgba == nil): tight peer nicknamed "SELF" after "Alice" must NOT merge into Alice and must NOT emit "self"
        let obs = [
            Item(text: "Alice", x: 0.34, y: 0.78, w: 0.06, h: 0.010, confidence: 0.95, isGreen: false),
            Item(text: "First peer line", x: 0.342, y: 0.76, w: 0.18, h: 0.014, confidence: 0.95, isGreen: false),
            Item(text: "SELF", x: 0.34, y: 0.742, w: 0.05, h: 0.010, confidence: 0.95, isGreen: false),
            Item(text: "Second peer line", x: 0.342, y: 0.722, w: 0.18, h: 0.014, confidence: 0.95, isGreen: false),
        ]
        let detBatch = try XCTUnwrap(sensor.buildEvents(
            observations: obs,
            paneLeft: 0.28,
            overrideTitle: "RESERVED DET (5)",
            policy: policy,
            window: 308
        ))
        let detSummary = summarize(detBatch.1)
        XCTAssertEqual(detBatch.1.count, 2, "Tight reserved peer must stay separate from Alice: \(detSummary)")
        if detBatch.1.count == 2 {
            XCTAssertEqual(detBatch.1[0]["actor"] as? String, "Alice", "\(detSummary)")
            XCTAssertEqual(detBatch.1[1]["actor"] as? String, "peer", "\(detSummary)")
            XCTAssertEqual((detBatch.1[1]["content"] as? [String: String])?["text"], "Second peer line")
        }
        // Deterministic recall notice for a peer nicknamed "self" must NEVER become side="self" / actor="self",
        // while genuine "你撤回了一条消息" remains side="self" / actor="self".
        let recallObs = [
            Item(text: "\"self\"撤回了一条消息", x: 0.40, y: 0.72, w: 0.22, h: 0.014, confidence: 0.95, isGreen: false),
            Item(text: "self recalled a message", x: 0.40, y: 0.64, w: 0.22, h: 0.014, confidence: 0.95, isGreen: false),
            Item(text: "你撤回了一条消息", x: 0.40, y: 0.56, w: 0.18, h: 0.014, confidence: 0.95, isGreen: false),
        ]
        let recallBatch = try XCTUnwrap(sensor.buildEvents(
            observations: recallObs,
            paneLeft: 0.28,
            overrideTitle: "RESERVED RECALL (5)",
            policy: policy,
            window: 326
        ))
        XCTAssertEqual(recallBatch.1.count, 3)
        if recallBatch.1.count == 3 {
            XCTAssertEqual(recallBatch.1[0]["actor"] as? String, "peer")
            XCTAssertEqual((recallBatch.1[0]["context"] as? [String: Any])?["bubble_side"] as? String, "peer")
            XCTAssertEqual(recallBatch.1[1]["actor"] as? String, "peer")
            XCTAssertEqual((recallBatch.1[1]["context"] as? [String: Any])?["bubble_side"] as? String, "peer")
            XCTAssertEqual(recallBatch.1[2]["actor"] as? String, "self")
            XCTAssertEqual((recallBatch.1[2]["context"] as? [String: Any])?["bubble_side"] as? String, "self")
        }
    }

    // 5. Compact narrow window: long left peer bubble must NOT flip to self, and label with relLeft > 0.26 must still bind
    func testCompactNarrowWindowLongPeerBubbleDoesNotFlipToSelf() throws {
        // 1040x1200 with sidebar 460 -> pane 580px.
        // Avatar 40..112px; label at xFromPaneLeft = 154 (relLeft = 0.266 > old 0.26!).
        // Long white peer bubble extends from 154 to 534 (text ~170..515 -> relLeft ~0.29, relRight ~0.89 -> old rightAligned falsely marked it self!).
        let img = try renderGroupWindow(
            width: 1040,
            height: 1200,
            sidebarWidth: 460,
            headerHeight: 114,
            composerHeight: 200,
            title: "COMPACT LAB (7)",
            titleTopOffset: 42,
            titleFontSize: 30,
            theme: .lightWeChat4,
            avatars: [
                RenderedAvatar(side: "peer", yTopFromTop: 190, size: 72, fill: .hex(100, 140, 180), text: nil, textColor: .white, textOffsetY: nil),
                RenderedAvatar(side: "self", yTopFromTop: 390, size: 72, fill: .hex(110, 110, 130), text: nil, textColor: .white, textOffsetY: nil),
            ],
            labels: [
                RenderedLabel(text: "Lin", xFromPaneLeft: 154, yTopFromTop: 185, fontSize: 21),
            ],
            bubbles: [
                RenderedBubble(
                    side: "peer",
                    lines: ["Long peer message on narrow pane"],
                    yTopFromTop: 218,
                    width: 390,
                    fontSize: 24,
                    padX: 16,
                    padY: 14,
                    linePitch: 32,
                    xFromPaneLeft: 154,
                    rightInset: 36
                ),
                RenderedBubble(
                    side: "self",
                    lines: ["Got it"],
                    yTopFromTop: 390,
                    width: 120,
                    fontSize: 24,
                    padX: 16,
                    padY: 14,
                    linePitch: 32,
                    xFromPaneLeft: nil,
                    rightInset: 132
                ),
            ]
        )

        let batch = try XCTUnwrap(recognizeAuto(img, window: 309))
        let summary = summarize(batch.1)
        XCTAssertEqual(batch.1.count, 2, "Compact narrow window: \(summary)")
        guard batch.1.count == 2 else { return }

        XCTAssertEqual(batch.1[0]["actor"] as? String, "Lin", "Long peer bubble on narrow pane must keep sender Lin, not flip to self: \(summary)")
        XCTAssertEqual((batch.1[0]["context"] as? [String: Any])?["bubble_side"] as? String, "peer")
        XCTAssertEqual(batch.1[1]["actor"] as? String, "self", "\(summary)")
        XCTAssertEqual((batch.1[1]["context"] as? [String: Any])?["bubble_side"] as? String, "self")
    }

    // 6. Multi-line peer bubbles: slightly overlapping Vision line boxes must stay merged; distinct unlabelled peer bubble must stay separate
    func testMultilinePeerBubbleContinuityAndDistinctUnlabelledSeparation() throws {
        // Deterministic overlapping line boxes inside Alice's bubble (prev.yBottom - yTop == -0.002)
        // followed by a distinct peer bubble separated by a gap that should NOT merge into Alice
        let obs = [
            Item(text: "Alice", x: 0.34, y: 0.785, w: 0.06, h: 0.010, confidence: 0.95, isGreen: false),
            Item(text: "First line with descenders gypq", x: 0.342, y: 0.760, w: 0.28, h: 0.013, confidence: 0.95, isGreen: false),
            // Slightly overlaps line 1 bottom by 0.002 (yTop = 0.762 > prev.yBottom = 0.760)
            Item(text: "Second tight wrapped line", x: 0.342, y: 0.749, w: 0.24, h: 0.013, confidence: 0.95, isGreen: false),
            Item(text: "Third line done", x: 0.342, y: 0.735, w: 0.16, h: 0.013, confidence: 0.95, isGreen: false),
        ]
        let detBatch = try XCTUnwrap(sensor.buildEvents(
            observations: obs,
            paneLeft: 0.28,
            overrideTitle: "WRAP LAB (8)",
            policy: policy,
            window: 310
        ))
        let detSummary = summarize(detBatch.1)
        XCTAssertEqual(detBatch.1.count, 1, "Tight overlapping wrapped lines inside Alice's bubble must stay one event: \(detSummary)")
        if detBatch.1.count == 1 {
            XCTAssertEqual(detBatch.1[0]["actor"] as? String, "Alice", "\(detSummary)")
            XCTAssertEqual(
                (detBatch.1[0]["content"] as? [String: String])?["text"],
                "First line with descenders gypq\nSecond tight wrapped line\nThird line done"
            )
        }

        // Vision test: Alice's 3-line bubble (including paragraph gap inside same bubble) followed by a distinct unlabelled peer bubble
        let img = try renderGroupWindow(
            width: 2200,
            height: 2200,
            sidebarWidth: 560,
            title: "MULTI LAB (11)",
            theme: .lightWeChat4,
            labels: [
                RenderedLabel(text: "Alice", yTopFromTop: 200, fontSize: 22),
            ],
            bubbles: [
                RenderedBubble(
                    side: "peer",
                    lines: [
                        "First paragraph line one",
                        "First paragraph line two",
                        "Trailing short ok",
                    ],
                    yTopFromTop: 236,
                    width: 460,
                    fontSize: 28,
                    padX: 18,
                    padY: 14,
                    linePitch: 36
                ),
                // Separate peer bubble below Alice with NO label (e.g., label hidden or unread)
                RenderedBubble(
                    side: "peer",
                    lines: ["Distinct unlabelled message"],
                    yTopFromTop: 420,
                    width: 440,
                    fontSize: 28,
                    padX: 18,
                    padY: 14,
                    linePitch: 36
                ),
            ]
        )
        let visBatch = try XCTUnwrap(recognizeAuto(img, window: 311))
        let visSummary = summarize(visBatch.1)
        XCTAssertEqual(visBatch.1.count, 2, "Multi-line Vision: \(visSummary)")
        if visBatch.1.count == 2 {
            XCTAssertEqual(visBatch.1[0]["actor"] as? String, "Alice", "\(visSummary)")
            let body0 = (visBatch.1[0]["content"] as? [String: String])?["text"] ?? ""
            XCTAssertTrue(body0.contains("Trailing short ok"), "Lost trailing line: \(body0)")
            XCTAssertEqual(visBatch.1[1]["actor"] as? String, "peer", "Unlabelled bubble must NOT inherit Alice: \(visSummary)")
        }
    }

    // 7. Quoted replies (inside bubble AND WeChat macOS separate gray quote pill below bubble) must never misassign actor
    func testQuotedRepliesDoNotStealOrTransferActor() throws {
        // Vision test: Bob replies with separate gray quote pill "Alice: 周三前给方案" directly below his reply bubble,
        // followed by an unlabelled peer bubble "收到" AND Carol's reply with inline bracket quote.
        let img = try renderGroupWindow(
            width: 2200,
            height: 2200,
            sidebarWidth: 560,
            title: "QUOTE LAB (12)",
            theme: .lightWeChat4,
            labels: [
                RenderedLabel(text: "Bob", yTopFromTop: 200, fontSize: 22),
                RenderedLabel(text: "Carol", yTopFromTop: 560, fontSize: 22),
            ],
            bubbles: [
                // Bob's reply bubble
                RenderedBubble(side: "peer", lines: ["同意这个方案"], yTopFromTop: 236, width: 280),
                // Separate WeChat macOS gray quote pill right beneath Bob's reply
                RenderedBubble(
                    side: "peer",
                    lines: ["Alice: 周三前给方案"],
                    yTopFromTop: 304,
                    width: 340,
                    fontSize: 22,
                    padX: 14,
                    padY: 10,
                    linePitch: 28,
                    fillOverride: Theme.lightWeChat4.quoteFill,
                    textColorOverride: Theme.lightWeChat4.quoteText
                ),
                // Subsequent unlabelled peer bubble right below the quote pill (must NOT get actor "Alice: 周三前给方案" or "Alice"!)
                RenderedBubble(side: "peer", lines: ["我这边也确认好了"], yTopFromTop: 382, width: 340),
                // Carol's reply with inline bracket quote inside white peer bubble
                RenderedBubble(
                    side: "peer",
                    lines: ["「Bob：同意这个方案」", "那我今晚发版"],
                    yTopFromTop: 596,
                    width: 420
                ),
            ]
        )

        let batch = try XCTUnwrap(recognizeAuto(img, window: 312))
        let summary = summarize(batch.1)
        // Find the reply from Bob, the unlabelled peer message, and Carol's quoted reply
        let bobEvents = batch.1.filter { (($0["content"] as? [String: String])?["text"] ?? "").hasPrefix("同意这个方案") }
        let confirmEvents = batch.1.filter { (($0["content"] as? [String: String])?["text"] ?? "").contains("我这边也确认好了") }
        let carolEvents = batch.1.filter { (($0["content"] as? [String: String])?["text"] ?? "").contains("那我今晚发版") }

        XCTAssertEqual(bobEvents.count, 1, "Bob reply missing: \(summary)")
        XCTAssertEqual(bobEvents.first?["actor"] as? String, "Bob", "Bob reply actor wrong: \(summary)")

        XCTAssertEqual(confirmEvents.count, 1, "Unlabelled confirm missing: \(summary)")
        XCTAssertEqual(confirmEvents.first?["actor"] as? String, "peer", "Quote pill must NEVER become next bubble's actor: \(summary)")

        XCTAssertEqual(carolEvents.count, 1, "Carol reply missing: \(summary)")
        XCTAssertEqual(carolEvents.first?["actor"] as? String, "Carol", "Inline quote must keep Carol as actor: \(summary)")
        XCTAssertEqual((carolEvents.first?["context"] as? [String: Any])?["reply_to_sender"] as? String, "Bob", "\(summary)")

        // Ensure no event was falsely attributed to "Alice" or "Alice: 周三前给方案"
        XCTAssertFalse(
            batch.1.contains { ($0["actor"] as? String ?? "").contains("Alice") },
            "Quoted actor Alice must never become message actor: \(summary)"
        )

        // Deterministic observation test (rgba == nil): quote lines ("Alice: 原文", "回复 Alice: 原文", "引用 Alice: 原文") must never become sender labels
        let quoteObs = [
            Item(text: "Alice: 周三前给方案", x: 0.34, y: 0.78, w: 0.22, h: 0.011, confidence: 0.95, isGreen: false),
            Item(text: "好的没问题", x: 0.342, y: 0.755, w: 0.14, h: 0.014, confidence: 0.95, isGreen: false),
            Item(text: "回复 Bob: 明早同步", x: 0.34, y: 0.68, w: 0.22, h: 0.011, confidence: 0.95, isGreen: false),
            Item(text: "收到", x: 0.342, y: 0.655, w: 0.08, h: 0.014, confidence: 0.95, isGreen: false),
        ]
        let detBatch = try XCTUnwrap(sensor.buildEvents(
            observations: quoteObs,
            paneLeft: 0.28,
            overrideTitle: "QUOTE DET (6)",
            policy: policy,
            window: 313
        ))
        let detSummary = summarize(detBatch.1)
        XCTAssertFalse(
            detBatch.1.contains { ($0["actor"] as? String ?? "").contains("Alice") || ($0["actor"] as? String ?? "").contains("Bob") },
            "Quote text without rgba must never become sender actor: \(detSummary)"
        )
        XCTAssertTrue(
            detBatch.1.contains { (($0["content"] as? [String: String])?["text"] ?? "").contains("Alice: 周三前给方案") },
            "Quote line text must not be silently swallowed as sender label: \(detSummary)"
        )

        // Dark mode peer + self separate quote pills must attach to their reply bubble and not corrupt following unlabelled peer
        let darkQuoteImg = try renderGroupWindow(
            width: 2200,
            height: 2200,
            sidebarWidth: 560,
            title: "DARK QUOTE LAB (10)",
            theme: .darkWeChat4,
            labels: [
                RenderedLabel(text: "Bob", yTopFromTop: 200, fontSize: 22),
            ],
            bubbles: [
                RenderedBubble(side: "peer", lines: ["深色模式同意这个方案"], yTopFromTop: 236, width: 340),
                RenderedBubble(
                    side: "peer",
                    lines: ["Alice: 明天发版吗"],
                    yTopFromTop: 304,
                    width: 280,
                    fontSize: 21,
                    padX: 14,
                    padY: 10,
                    linePitch: 28,
                    fillOverride: Theme.darkWeChat4.quoteFill,
                    textColorOverride: Theme.darkWeChat4.quoteText
                ),
                RenderedBubble(side: "peer", lines: ["下一条无昵称消息"], yTopFromTop: 384, width: 300),
                RenderedBubble(side: "self", lines: ["没问题我来跟进"], yTopFromTop: 500, width: 300),
                RenderedBubble(
                    side: "self",
                    lines: ["Bob: 深色模式同意这个方案"],
                    yTopFromTop: 568,
                    width: 320,
                    fontSize: 21,
                    padX: 14,
                    padY: 10,
                    linePitch: 28,
                    fillOverride: Theme.darkWeChat4.quoteFill,
                    textColorOverride: Theme.darkWeChat4.quoteText
                ),
            ]
        )
        let darkQuoteBatch = try XCTUnwrap(recognizeAuto(darkQuoteImg, window: 327))
        let darkQuoteSummary = summarize(darkQuoteBatch.1)
        XCTAssertEqual(darkQuoteBatch.1.count, 3, "Dark quote pills must fold cleanly into their replies: \(darkQuoteSummary)")
        if darkQuoteBatch.1.count == 3 {
            XCTAssertEqual(darkQuoteBatch.1[0]["actor"] as? String, "Bob", "\(darkQuoteSummary)")
            XCTAssertEqual(darkQuoteBatch.1[1]["actor"] as? String, "peer", "\(darkQuoteSummary)")
            XCTAssertEqual((darkQuoteBatch.1[1]["content"] as? [String: String])?["text"], "下一条无昵称消息")
            XCTAssertEqual(darkQuoteBatch.1[2]["actor"] as? String, "self", "\(darkQuoteSummary)")
        }
    }

    // 8. Peer avatar containing text aligned with sender label or sitting between label and bubble must not pollute or break attribution
    func testPeerAvatarTextAlignedWithSenderLabelDoesNotCorruptAttribution() throws {
        // Non-green colored avatar with bold text "AB" aligned horizontally with "Alice" label,
        // and another avatar with text "DK" positioned vertically between "Bob" label and Bob's bubble text.
        let img = try renderGroupWindow(
            width: 2000,
            height: 1800,
            sidebarWidth: 560,
            title: "AVATAR LAB (10)",
            theme: .lightWeChat4,
            avatars: [
                // Avatar top aligned with label yTop=200; text near top of avatar aligns with "Alice" label!
                RenderedAvatar(side: "peer", yTopFromTop: 200, size: 76, fill: .hex(70, 120, 190), text: "AB", textColor: .white, textOffsetY: 36),
                // Avatar text sitting right between Bob's label (yTop=360) and Bob's bubble text (yTop=402)
                RenderedAvatar(side: "peer", yTopFromTop: 360, size: 76, fill: .hex(180, 90, 90), text: "DK", textColor: .white, textOffsetY: 22),
            ],
            labels: [
                RenderedLabel(text: "Alice", xFromPaneLeft: 136, yTopFromTop: 204, fontSize: 22),
                RenderedLabel(text: "Bob", xFromPaneLeft: 136, yTopFromTop: 356, fontSize: 22),
            ],
            bubbles: [
                RenderedBubble(side: "peer", lines: ["Avatar beside label check"], yTopFromTop: 242, width: 440, xFromPaneLeft: 136),
                RenderedBubble(side: "peer", lines: ["Avatar between label and bubble check"], yTopFromTop: 400, width: 520, xFromPaneLeft: 136),
            ]
        )

        let batch = try XCTUnwrap(recognizeAuto(img, window: 314))
        let summary = summarize(batch.1)
        XCTAssertEqual(batch.1.count, 2, "Avatar text must not create extra events or break sender attribution: \(summary)")
        guard batch.1.count == 2 else { return }

        XCTAssertEqual(batch.1[0]["actor"] as? String, "Alice", "Avatar text must not merge into Alice label: \(summary)")
        XCTAssertEqual(batch.1[1]["actor"] as? String, "Bob", "Avatar text between label and bubble must not drop Bob label: \(summary)")
    }

    // 9. Orphan & stale labels above stickers/media, system notices, dividers, and bottom edge must never leak or jump to later bubble
    func testOrphanStaleLabelsAndSystemNoticesNeverAttachAcrossBoundaries() throws {
        // Vision test:
        // - Dave's label above a compact 64px colored sticker, followed closely by an unlabelled peer bubble -> Dave MUST NOT jump across sticker!
        // - Centered group system notice ("Eve邀请Frank加入了群聊") above an unlabelled peer bubble -> notice MUST NOT become sender label!
        // - Orphan label "Grace" at bottom above composer (no bubble below) -> MUST NOT emit fake message!
        let img = try renderGroupWindow(
            width: 2200,
            height: 2200,
            sidebarWidth: 560,
            headerHeight: 120,
            composerHeight: 260,
            title: "ORPHAN LAB (15)",
            theme: .lightWeChat4,
            labels: [
                RenderedLabel(text: "Dave", yTopFromTop: 200, fontSize: 22),
                RenderedLabel(text: "Grace", yTopFromTop: 1840, fontSize: 22),
            ],
            bubbles: [
                // Unlabelled peer bubble positioned below Dave's 64px sticker
                RenderedBubble(side: "peer", lines: ["Message after compact sticker"], yTopFromTop: 332, width: 460),
                // Unlabelled peer bubble positioned below centered system notice
                RenderedBubble(side: "peer", lines: ["Message after system notice"], yTopFromTop: 520, width: 460),
            ],
            mediaBoxes: [
                // Compact 64px colored sticker under Dave's label (234..298)
                RenderedMediaBox(xFromPaneLeft: 132, yTopFromTop: 234, width: 120, height: 64, fill: .hex(240, 180, 60), borderFill: .hex(200, 130, 30)),
            ],
            notices: [
                RenderedCenteredNotice(text: "Eve邀请Frank加入了群聊", yTopFromTop: 455, fontSize: 21),
            ]
        )

        let batch = try XCTUnwrap(recognizeAuto(img, window: 315))
        let summary = summarize(batch.1)
        let afterSticker = batch.1.first { (($0["content"] as? [String: String])?["text"] ?? "").contains("Message after compact sticker") }
        let afterNotice = batch.1.first { (($0["content"] as? [String: String])?["text"] ?? "").contains("Message after system notice") }

        XCTAssertNotNil(afterSticker, "Missing post-sticker message: \(summary)")
        XCTAssertEqual(afterSticker?["actor"] as? String, "peer", "Dave must NEVER jump across a sticker onto an unlabelled bubble: \(summary)")

        XCTAssertNotNil(afterNotice, "Missing post-notice message: \(summary)")
        XCTAssertEqual(afterNotice?["actor"] as? String, "peer", "System notice must NEVER become sender label: \(summary)")

        XCTAssertFalse(
            batch.1.contains { ($0["actor"] as? String) == "Grace" || (($0["content"] as? [String: String])?["text"] ?? "") == "Grace" },
            "Bottom-edge orphan label Grace must not emit a message: \(summary)"
        )
    }

    func testRoleWordsInRealMessagesArePreserved() throws {
        for (index, theme) in [Theme.lightWeChat4, .darkWeChat4].enumerated() {
            let image = try renderGroupWindow(height: 1800, title: "GROUP CHAT (10)", theme: theme, bubbles: [
                RenderedBubble(side: "peer", lines: ["群主"], yTopFromTop: 220, width: 125),
                RenderedBubble(side: "peer", lines: ["管理员"], yTopFromTop: 307, width: 158),
                RenderedBubble(side: "peer", lines: ["请确认人数"], yTopFromTop: 394, width: 280)
            ])
            let (_, events) = try XCTUnwrap(recognizeAuto(image, window: UInt32(776 + index)))
            XCTAssertEqual(events.compactMap { ($0["content"] as? [String: String])?["text"] }, ["群主", "管理员", "请确认人数"])
            XCTAssertEqual(events.compactMap { $0["actor"] as? String }, ["peer", "peer", "peer"])
        }
    }

    func testBadgeWithoutVisibleNameDoesNotBecomeAMessage() throws {
        let image = try renderGroupWindow(height: 2200, title: "STANDALONE REPRO (8)", labels: [
            RenderedLabel(text: "", yTopFromTop: 200, prefixBadgeText: "群主", prefixBadgeFill: .hex(235, 165, 55)),
            RenderedLabel(text: "", yTopFromTop: 360, prefixBadgeText: "管理员", prefixBadgeFill: .hex(62, 181, 117))
        ], bubbles: [
            RenderedBubble(side: "peer", lines: ["今晚八点发版"], yTopFromTop: 242, width: 300),
            RenderedBubble(side: "peer", lines: ["测试已经通过"], yTopFromTop: 402, width: 300)
        ])
        let events = try XCTUnwrap(recognizeAuto(image, window: 761)).1
        XCTAssertEqual(events.compactMap { ($0["content"] as? [String: String])?["text"] }, ["今晚八点发版", "测试已经通过"])
        XCTAssertEqual(events.compactMap { $0["actor"] as? String }, ["peer", "peer"])
    }

    func testVoiceMessageSeparatesLabelFromNextMessage() throws {
        let image = try renderGroupWindow(height: 2200, title: "VOICE REPRO (12)", labels: [
            RenderedLabel(text: "Frank", yTopFromTop: 200)
        ], bubbles: [
            RenderedBubble(side: "peer", lines: ["Unlabelled message after voice bubble"], yTopFromTop: 294, width: 640)
        ], mediaBoxes: [
            .init(xFromPaneLeft: 132, yTopFromTop: 232, width: 90, height: 48, fill: .hex(255,255,255), borderFill: nil),
            .init(xFromPaneLeft: 150, yTopFromTop: 246, width: 14, height: 20, fill: .hex(38,38,38), borderFill: nil)
        ])
        let events = try XCTUnwrap(recognizeAuto(image, window: 762)).1
        XCTAssertEqual(events.compactMap { $0["actor"] as? String }, ["peer"])
    }

    func testDarkVoiceAndGrayBadgeStaySeparateFromText() throws {
        let theme = Theme.darkWeChat4
        let voice = try renderGroupWindow(height: 2200, title: "DARK VOICE (12)", theme: theme, labels: [
            RenderedLabel(text: "Frank", yTopFromTop: 200)
        ], bubbles: [
            RenderedBubble(side: "peer", lines: ["Unlabelled message after dark voice bubble"], yTopFromTop: 294, width: 640)
        ], mediaBoxes: [
            .init(xFromPaneLeft: 132, yTopFromTop: 232, width: 90, height: 48, fill: theme.peerBubble, borderFill: nil),
            .init(xFromPaneLeft: 150, yTopFromTop: 246, width: 14, height: 20, fill: .hex(217,217,217), borderFill: nil)
        ])
        let voiceEvents = try XCTUnwrap(recognizeAuto(voice, window: 785)).1
        XCTAssertEqual(voiceEvents.compactMap { $0["actor"] as? String }, ["peer"])
        let badge = try renderGroupWindow(height: 2200, title: "DARK BADGE SOLO (8)", theme: theme, labels: [
            RenderedLabel(text: "", yTopFromTop: 200, prefixBadgeText: "管理员", prefixBadgeFill: .hex(58, 58, 58))
        ], bubbles: [
            RenderedBubble(side: "peer", lines: ["Dark standalone gray badge"], yTopFromTop: 242, width: 460)
        ])
        let badgeEvents = try XCTUnwrap(recognizeAuto(badge, window: 786)).1
        XCTAssertEqual(badgeEvents.compactMap { ($0["content"] as? [String: String])?["text"] }, ["Dark standalone gray badge"])
        XCTAssertEqual(badgeEvents.compactMap { $0["actor"] as? String }, ["peer"])
    }

    func testShortQuoteContinuationDoesNotSwitchSides() throws {
        for (index, theme) in [Theme.lightWeChat4, .darkWeChat4].enumerated() {
            let image = try renderGroupWindow(height: 2200, title: "SELF QUOTE REPRO (10)", theme: theme, bubbles: [
                RenderedBubble(side: "self", lines: ["我来跟进"], yTopFromTop: 220, width: 180),
                RenderedBubble(side: "self", lines: ["Carol: 请大家确认本周三上午评审文档", "谢谢"], yTopFromTop: 288,
                               width: 480, fontSize: 22, padX: 14, padY: 10, linePitch: 28,
                               fillOverride: theme.quoteFill, textColorOverride: theme.quoteText),
                RenderedBubble(side: "peer", lines: ["收到"], yTopFromTop: 415, width: 152)
            ])
            let events = try XCTUnwrap(recognizeAuto(image, window: UInt32(779 + index))).1
            XCTAssertEqual(events.compactMap { $0["actor"] as? String }, ["self", "peer"], "\(summarize(events))")
            XCTAssertTrue((events.first?["content"] as? [String: String])?["text"]?.hasSuffix("谢谢") ?? false)
            XCTAssertEqual((events.last?["content"] as? [String: String])?["text"], "收到")
        }
    }

    func testMixedScriptFaintLabelIsRecheckedOnItsOwnPixels() throws {
        let image = try renderGroupWindow(height: 2200, title: "WEAK NONCJK REPRO (9)", labels: [
            RenderedLabel(text: "小A", yTopFromTop: 200, fontSize: 19, colorOverride: NSColor(calibratedWhite: 0.72, alpha: 1))
        ], bubbles: [
            RenderedBubble(side: "peer", lines: ["Message from XiaoA"], yTopFromTop: 226, width: 400)
        ])
        let pane = sensor.detectPaneLeft(cgImage: image, hasSidebar: true)
        let floor = sensor.inputBoundary(cgImage: image, paneLeft: pane)
        let header = try XCTUnwrap(sensor.readChatHeader(image, paneLeft: pane))
        let region = CGRect(x: pane, y: floor, width: 1 - pane, height: header.bodyTop - floor)
        var (items, pixels) = try sensor.runVisionOCRWithBuffer(on: image, probeGreen: true, region: region)
        for i in items.indices where items[i].text == "小A" { items[i].confidence = 0.30 }
        let events = try XCTUnwrap(sensor.buildEvents(observations: items, paneLeft: pane, overrideTitle: header.label,
                                                      policy: policy, window: 764, inputFloor: floor,
                                                      headerBottom: header.bodyTop, rgba: pixels)).1
        XCTAssertEqual(events.compactMap { $0["actor"] as? String }, ["小A"])
    }

    func testTwoVisibleSendersWhenTheHeaderOmitsTheCount() throws {
        // With no count in either title, two independent label/bubble pairs
        // establish a group. Never fold those names into the messages.
        for (i, theme) in [Theme.lightWeChat4, .darkWeChat4].enumerated() {
            let img = try renderGroupWindow(title: "PAPER WORKSHOP", theme: theme, labels: [
                RenderedLabel(text: "Amber", yTopFromTop: 208),
                RenderedLabel(text: "Beryl", yTopFromTop: 415)
            ], bubbles: [
                RenderedBubble(side: "peer", lines: ["Blue paper"], yTopFromTop: 246, width: 310),
                RenderedBubble(side: "peer", lines: ["White paper"], yTopFromTop: 453, width: 310),
                RenderedBubble(side: "peer", lines: ["Green paper"], yTopFromTop: 662, width: 310)
            ])
            let (name, events) = try XCTUnwrap(recognizeAuto(img, window: UInt32(740 + i)))
            XCTAssertEqual(name, "PAPER WORKSHOP")
            XCTAssertEqual(events.compactMap { $0["actor"] as? String }, ["Amber", "Beryl", "peer"])
            XCTAssertEqual(events.compactMap { ($0["content"] as? [String: Any])?["text"] as? String },
                           ["Blue paper", "White paper", "Green paper"])
            XCTAssertTrue(events.allSatisfy { ($0["context"] as? [String: Any])?["is_group"] as? Bool == true })
        }
    }

    func testDirectChatCannotBeChangedToGroupByShortMessagesOrSingleCaption() throws {
        for labels in [[], [RenderedLabel(text: "Detail", yTopFromTop: 208)],
                       [RenderedLabel(text: "Detail", yTopFromTop: 208),
                        RenderedLabel(text: "Detail", yTopFromTop: 415)]] {
            let img = try renderGroupWindow(title: "AMBER", labels: labels, bubbles: [
                RenderedBubble(side: "peer", lines: ["Blue"], yTopFromTop: 246, width: 150),
                RenderedBubble(side: "peer", lines: ["Green"], yTopFromTop: 453, width: 150)
            ])
            let (_, events) = try XCTUnwrap(recognizeAuto(img, window: UInt32(745 + labels.count)))
            XCTAssertFalse(events.isEmpty)
            XCTAssertTrue(events.allSatisfy { ($0["context"] as? [String: Any])?["is_group"] as? Bool == false }, "caption count \(labels.count) \(summarize(events))")
            XCTAssertTrue(events.allSatisfy { $0["actor"] as? String == "AMBER" })
        }
    }

    func testGroupNamesHiddenNeverSwallowsShortPeerMessages() throws {
        // Vision test (Dark mode) with 4 short consecutive unlabelled peer messages
        let darkImg = try renderGroupWindow(
            width: 2000,
            height: 1800,
            sidebarWidth: 560,
            title: "HIDDEN NAMES (8)",
            theme: .darkWeChat4,
            bubbles: [
                RenderedBubble(side: "peer", lines: ["收到"], yTopFromTop: 220, width: 120),
                RenderedBubble(side: "peer", lines: ["Alice"], yTopFromTop: 312, width: 140),
                RenderedBubble(side: "peer", lines: ["OK"], yTopFromTop: 404, width: 110),
                RenderedBubble(side: "peer", lines: ["明天三点开会"], yTopFromTop: 496, width: 260),
            ]
        )

        let darkBatch = try XCTUnwrap(recognizeAuto(darkImg, window: 316))
        let darkSummary = summarize(darkBatch.1)
        XCTAssertEqual(darkBatch.1.count, 4, "All 4 unlabelled dark peer bubbles must survive: \(darkSummary)")
        if darkBatch.1.count == 4 {
            XCTAssertEqual(darkBatch.1.map { ($0["content"] as? [String: String])?["text"] ?? "" }, ["收到", "Alice", "OK", "明天三点开会"])
            XCTAssertTrue(darkBatch.1.allSatisfy { ($0["actor"] as? String) == "peer" }, "\(darkSummary)")
        }

        // Deterministic observation test (rgba == nil): equal-height short first peer bubble "收到" followed by "明天三点开会"
        let obs = [
            Item(text: "收到", x: 0.34, y: 0.76, w: 0.06, h: 0.015, confidence: 0.95, isGreen: false),
            Item(text: "明天三点开会", x: 0.34, y: 0.71, w: 0.14, h: 0.015, confidence: 0.95, isGreen: false),
            Item(text: "好的", x: 0.34, y: 0.66, w: 0.06, h: 0.015, confidence: 0.95, isGreen: false),
        ]
        let detBatch = try XCTUnwrap(sensor.buildEvents(
            observations: obs,
            paneLeft: 0.28,
            overrideTitle: "HIDDEN DET (6)",
            policy: policy,
            window: 317
        ))
        let detSummary = summarize(detBatch.1)
        XCTAssertEqual(detBatch.1.count, 3, "Equal-height unlabelled peer sequence without rgba must not swallow first bubble '收到': \(detSummary)")
        if detBatch.1.count == 3 {
            XCTAssertEqual(detBatch.1.map { ($0["content"] as? [String: String])?["text"] ?? "" }, ["收到", "明天三点开会", "好的"])
            XCTAssertTrue(detBatch.1.allSatisfy { ($0["actor"] as? String) == "peer" }, "\(detSummary)")
        }
    }

    // 11. Policy contracts: allowlist, exclusion, pause, and conflicting windowTitle remain intact
    func testGroupSenderRecognitionPreservesPolicyPauseExclusionAndAllowlist() throws {
        let img = try renderGroupWindow(
            width: 1800,
            height: 1400,
            sidebarWidth: 500,
            title: "POLICY LAB (6)",
            theme: .lightWeChat4,
            labels: [
                RenderedLabel(text: "Alice", yTopFromTop: 200, fontSize: 22, suffixBadgeText: "管理员", suffixBadgeFill: .hex(62, 181, 117)),
            ],
            bubbles: [
                RenderedBubble(side: "peer", lines: ["Policy check message"], yTopFromTop: 238, width: 380),
            ]
        )

        // Paused sensor must return nil
        let pausedSensor = NativeWeChatOCRSensor(engine: engine, isPaused: { true }, onCaptureSummary: { _, _ in })
        let paneLeft = pausedSensor.detectPaneLeft(cgImage: img, hasSidebar: true)
        let floor = pausedSensor.inputBoundary(cgImage: img, paneLeft: paneLeft)
        XCTAssertNil(try pausedSensor.recognizeChat(img, paneLeft: paneLeft, inputFloor: floor, window: 318, windowTitle: nil, policy: policy))

        // Excluded title must return nil
        var excludedPolicy = policy
        excludedPolicy.ambientExcludeTitles.insert(ChatAmbientPolicy.canonicalSessionKey(for: "POLICY LAB"))
        XCTAssertNil(try sensor.recognizeChat(img, paneLeft: paneLeft, inputFloor: floor, window: 319, windowTitle: nil, policy: excludedPolicy))

        // Unlisted title with ocrCaptureAllLocalOnly == false must return nil
        let strictPolicy = ChatAmbientPolicy(ocrCaptureAllLocalOnly: false)
        XCTAssertNil(try sensor.recognizeChat(img, paneLeft: paneLeft, inputFloor: floor, window: 320, windowTitle: nil, policy: strictPolicy))

        // Conflicting windowTitle must return nil
        XCTAssertNil(try sensor.recognizeChat(img, paneLeft: paneLeft, inputFloor: floor, window: 321, windowTitle: "OTHER LAB (6)", policy: policy))
    }

    // 12. Probe tighter & harsher realistic visual edge cases on baseline
    func testHarsherVisualEdgeCasesTightLabelsShortBubblesStickersBadgesAndNoticesViaVision() throws {
        // 12A. Ultra-tight faint gray labels (18px #B0B0B0 on #F3F3F3, 2px above bubble top) +
        //      short 1-char tight-padded peer bubble ("好", padX=8, padY=6) +
        //      dark-mode gray pill badge next to 1-char name ("管理员 李") +
        //      compact window avatar with relRight ~ 0.19
        let tightLightImg = try renderGroupWindow(
            width: 2000,
            height: 2000,
            sidebarWidth: 560,
            title: "TIGHT LAB (10)",
            theme: Theme(
                sidebar: .hex(247, 247, 247),
                divider: .hex(229, 229, 229),
                canvas: .hex(243, 243, 243),
                headerBg: .hex(243, 243, 243),
                headerText: .black,
                peerBubble: .hex(255, 255, 255),
                peerText: .black,
                selfBubble: .hex(149, 236, 105),
                selfText: .black,
                labelText: NSColor(calibratedWhite: 0.69, alpha: 1.0), // #B0B0B0 faint WeChat gray
                quoteFill: .hex(230, 230, 230),
                quoteText: NSColor(calibratedWhite: 0.45, alpha: 1.0)
            ),
            labels: [
                // 2px gap between label bottom (~222) and white bubble top (224)!
                RenderedLabel(text: "李", yTopFromTop: 200, fontSize: 19),
                RenderedLabel(text: "Bo", yTopFromTop: 310, fontSize: 19),
                RenderedLabel(text: "王明", yTopFromTop: 420, fontSize: 19),
            ],
            bubbles: [
                // Ultra-tight 1-char bubble right beneath label
                RenderedBubble(side: "peer", lines: ["好"], yTopFromTop: 223, width: 52, fontSize: 28, padX: 8, padY: 6, linePitch: 34),
                RenderedBubble(side: "peer", lines: ["OK"], yTopFromTop: 333, width: 68, fontSize: 28, padX: 8, padY: 6, linePitch: 34),
                RenderedBubble(side: "peer", lines: ["Tight gap faint gray label test"], yTopFromTop: 443, width: 460, fontSize: 28, padX: 16, padY: 12, linePitch: 36),
            ]
        )
        let tightBatch = try XCTUnwrap(recognizeAuto(tightLightImg, window: 322))
        let tightSummary = summarize(tightBatch.1)
        XCTAssertEqual(tightBatch.1.count, 3, "Ultra-tight faint gray labels + short bubbles: \(tightSummary)")
        if tightBatch.1.count == 3 {
            XCTAssertEqual(tightBatch.1[0]["actor"] as? String, "李", "\(tightSummary)")
            XCTAssertEqual(tightBatch.1[1]["actor"] as? String, "Bo", "\(tightSummary)")
            XCTAssertEqual(tightBatch.1[2]["actor"] as? String, "王明", "\(tightSummary)")
        }

        // 12B. Dark mode gray pill badge (#3A3A3A) next to short 1-2 char name ("管理员 李" / "Bo 群主")
        let darkGrayPillImg = try renderGroupWindow(
            width: 2000,
            height: 1600,
            sidebarWidth: 560,
            title: "GRAY PILL DARK (8)",
            theme: .darkWeChat4,
            labels: [
                RenderedLabel(text: "李", yTopFromTop: 200, fontSize: 20, prefixBadgeText: "管理员", prefixBadgeFill: .hex(58, 58, 58)),
                RenderedLabel(text: "Bo", yTopFromTop: 340, fontSize: 20, suffixBadgeText: "群主", suffixBadgeFill: .hex(58, 58, 58)),
            ],
            bubbles: [
                RenderedBubble(side: "peer", lines: ["Short name with dark gray prefix pill"], yTopFromTop: 232, width: 520),
                RenderedBubble(side: "peer", lines: ["Short name with dark gray suffix pill"], yTopFromTop: 372, width: 520),
            ]
        )
        let pillBatch = try XCTUnwrap(recognizeAuto(darkGrayPillImg, window: 323))
        let pillSummary = summarize(pillBatch.1)
        XCTAssertEqual(pillBatch.1.count, 2, "Dark gray pill short name: \(pillSummary)")
        if pillBatch.1.count == 2 {
            XCTAssertEqual(pillBatch.1[0]["actor"] as? String, "李", "\(pillSummary)")
            XCTAssertEqual(pillBatch.1[1]["actor"] as? String, "Bo", "\(pillSummary)")
        }

        // 12C. Tall 2800px Retina window: orphan label "Dave" above compact 44px sticker + wide centered system notice right above unlabelled bubble
        let tallOrphanImg = try renderGroupWindow(
            width: 2000,
            height: 2800,
            sidebarWidth: 560,
            headerHeight: 120,
            composerHeight: 280,
            title: "TALL ORPHAN (14)",
            theme: .lightWeChat4,
            labels: [
                RenderedLabel(text: "Dave", yTopFromTop: 200, fontSize: 21),
            ],
            bubbles: [
                // 44px sticker occupies 230..274; unlabelled bubble starts at 286 (text ~300 -> gap ~76px -> 0.027; try 278 -> gap ~64px = 0.0228 < 0.025!)
                RenderedBubble(side: "peer", lines: ["Unlabelled after tight sticker"], yTopFromTop: 278, width: 460, padY: 10),
                // Unlabelled bubble right below wide centered system notice whose relLeft <= 0.26!
                RenderedBubble(side: "peer", lines: ["Unlabelled after wide notice"], yTopFromTop: 520, width: 460),
            ],
            mediaBoxes: [
                RenderedMediaBox(xFromPaneLeft: 132, yTopFromTop: 228, width: 100, height: 42, fill: .hex(240, 175, 55), borderFill: nil),
            ],
            notices: [
                // Wide centered notice on 1440px pane -> starts around x ~ 350 -> relLeft ~ 0.24 <= 0.26!
                RenderedCenteredNotice(text: "Alice邀请了Bob、Carol、Dave和Frank加入了群聊", yTopFromTop: 478, fontSize: 22),
            ]
        )
        let tallOrphanBatch = try XCTUnwrap(recognizeAuto(tallOrphanImg, window: 324))
        let tallOrphanSummary = summarize(tallOrphanBatch.1)
        let postSticker = tallOrphanBatch.1.first { (($0["content"] as? [String: String])?["text"] ?? "").contains("Unlabelled after tight sticker") }
        let postNotice = tallOrphanBatch.1.first { (($0["content"] as? [String: String])?["text"] ?? "").contains("Unlabelled after wide notice") }
        XCTAssertEqual(postSticker?["actor"] as? String, "peer", "Dave must not jump across 42px sticker on 2800px window: \(tallOrphanSummary)")
        XCTAssertEqual(postNotice?["actor"] as? String, "peer", "Wide centered system notice must not become sender label: \(tallOrphanSummary)")

        // 12D. Off-white/dimmed peer bubbles (#F7F7F7 on #EBEBEB, luma 247 vs 235 -> ok; try #F4F4F4 on #E6E6E6, luma 244 < 246!)
        //      Two distinct tight peer bubbles: Alice then unlabelled peer -> must NOT merge into Alice!
        let dimmedImg = try renderGroupWindow(
            width: 2200,
            height: 2400,
            sidebarWidth: 560,
            title: "DIMMED BUBBLE (7)",
            theme: Theme(
                sidebar: .hex(235, 235, 235),
                divider: .hex(215, 215, 215),
                canvas: .hex(230, 230, 230),
                headerBg: .hex(230, 230, 230),
                headerText: .black,
                peerBubble: .hex(244, 244, 244), // luma 244 < 246!
                peerText: .black,
                selfBubble: .hex(149, 236, 105),
                selfText: .black,
                labelText: NSColor(calibratedWhite: 0.45, alpha: 1.0),
                quoteFill: .hex(216, 216, 216),
                quoteText: NSColor(calibratedWhite: 0.40, alpha: 1.0)
            ),
            labels: [
                RenderedLabel(text: "Alice", yTopFromTop: 200, fontSize: 22),
            ],
            bubbles: [
                RenderedBubble(side: "peer", lines: ["Dimmed bubble one from Alice"], yTopFromTop: 236, width: 460, padY: 12),
                // Bubble 1 ends at 288; 16px canvas gap; Bubble 2 starts at 304 (text gap ~40px / 2400 = 0.0167 <= maxGap 0.026!)
                RenderedBubble(side: "peer", lines: ["Dimmed bubble two unlabelled"], yTopFromTop: 304, width: 460, padY: 12),
            ]
        )
        let dimmedBatch = try XCTUnwrap(recognizeAuto(dimmedImg, window: 325))
        let dimmedSummary = summarize(dimmedBatch.1)
        XCTAssertEqual(dimmedBatch.1.count, 2, "Dimmed distinct peer bubbles (luma 244) must stay separate: \(dimmedSummary)")
        if dimmedBatch.1.count == 2 {
            XCTAssertEqual(dimmedBatch.1[0]["actor"] as? String, "Alice", "\(dimmedSummary)")
            XCTAssertEqual(dimmedBatch.1[1]["actor"] as? String, "peer", "\(dimmedSummary)")
        }
    }
}
