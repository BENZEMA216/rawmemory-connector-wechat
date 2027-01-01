import AppKit
import CoreGraphics
import XCTest
@testable import WeChatConnectorHelper

/// Synthetic in-memory CGImage and Vision observation fixtures probing foreground OCR quality.
/// No real user data, no screenshots on disk, no network, and no live WeChat interaction.
final class ForegroundExtractionQualityTests: XCTestCase {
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

        static let lightWeChat4 = Theme(
            sidebar: .hex(247, 247, 247),
            divider: .hex(229, 229, 229),
            canvas: .hex(243, 243, 243),
            headerBg: .hex(243, 243, 243),
            headerText: .black,
            peerBubble: .hex(255, 255, 255),
            peerText: .black,
            selfBubble: .hex(149, 236, 105), // #95EC69
            selfText: .black,
            labelText: NSColor(calibratedWhite: 0.48, alpha: 1.0)
        )

        static let darkWeChat4DeepGreen = Theme(
            sidebar: .hex(29, 29, 29),
            divider: .hex(44, 44, 44),
            canvas: .hex(25, 25, 25),
            headerBg: .hex(25, 25, 25),
            headerText: .white,
            peerBubble: .hex(44, 44, 44),
            peerText: .white,
            selfBubble: .hex(38, 108, 67), // #266C43 deep dark-mode green
            selfText: .white,
            labelText: NSColor(calibratedWhite: 0.56, alpha: 1.0)
        )
    }

    private struct RenderedAvatar {
        let side: String // "peer" or "self"
        let yTopFromTop: CGFloat
        let size: CGFloat
        let fill: RGB
        let text: String?
        let textColor: NSColor
    }

    private struct RenderedLabel {
        let text: String
        let xFromPaneLeft: CGFloat
        let yTopFromTop: CGFloat
        let fontSize: CGFloat
        let badgeText: String?
        let badgeFill: RGB?
    }

    private struct RenderedBubble {
        let side: String // "peer" or "self"
        let lines: [String]
        let yTopFromTop: CGFloat
        let width: CGFloat
        let fontSize: CGFloat
        let padX: CGFloat
        let padY: CGFloat
        let linePitch: CGFloat
        let xFromPaneLeft: CGFloat? // optional explicit offset for peer
        let rightInset: CGFloat // distance from pane right edge for self
        let fillOverride: RGB?
    }

    private func renderWeChatWindow(
        width: Int,
        height: Int,
        sidebarWidth: Int,
        headerHeight: Int = 120,
        composerHeight: Int = 300,
        title: String?,
        titleTopOffset: CGFloat = 46,
        titleFontSize: CGFloat = 34,
        draft: String? = "DRAFT SECRET DO NOT CAPTURE",
        theme: Theme = .lightWeChat4,
        avatars: [RenderedAvatar] = [],
        labels: [RenderedLabel] = [],
        bubbles: [RenderedBubble] = []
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

        // Chat canvas
        ctx.setFillColor(red: theme.canvas.r, green: theme.canvas.g, blue: theme.canvas.b, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

        // Header background
        ctx.setFillColor(red: theme.headerBg.r, green: theme.headerBg.g, blue: theme.headerBg.b, alpha: 1)
        ctx.fill(CGRect(x: sideW, y: h - CGFloat(headerHeight), width: w - sideW, height: CGFloat(headerHeight)))

        // Sidebar (optional WeChat 4.x dark icon rail + chat-list column)
        if sidebarWidth > 0 {
            ctx.setFillColor(red: theme.sidebar.r, green: theme.sidebar.g, blue: theme.sidebar.b, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: sideW, height: h))
            if sidebarWidth >= 240 {
                // 120px (60pt at 2x) dark icon rail on the far left edge, matching real macOS WeChat 4.x.
                ctx.setFillColor(red: 46.0 / 255.0, green: 46.0 / 255.0, blue: 46.0 / 255.0, alpha: 1)
                ctx.fill(CGRect(x: 0, y: 0, width: 120, height: h))
            }
            // 2px vertical separator
            ctx.setFillColor(red: theme.divider.r, green: theme.divider.g, blue: theme.divider.b, alpha: 1)
            ctx.fill(CGRect(x: sideW - 1, y: 0, width: 2, height: h))
        }

        // 2px horizontal header divider
        ctx.setFillColor(red: theme.divider.r, green: theme.divider.g, blue: theme.divider.b, alpha: 1)
        ctx.fill(CGRect(x: sideW, y: h - CGFloat(headerHeight), width: w - sideW, height: 2))

        // 2px horizontal composer divider
        ctx.fill(CGRect(x: sideW, y: CGFloat(composerHeight), width: w - sideW, height: 2))

        // Draw bubble rectangles
        for b in bubbles {
            let fill = b.fillOverride ?? (b.side == "self" ? theme.selfBubble : theme.peerBubble)
            let bubbleH = b.padY * 2 + b.fontSize + CGFloat(max(0, b.lines.count - 1)) * b.linePitch
            let bx: CGFloat
            if b.side == "self" {
                bx = w - b.rightInset - b.width
            } else {
                bx = sideW + (b.xFromPaneLeft ?? 132)
            }
            let by = h - b.yTopFromTop - bubbleH
            ctx.setFillColor(red: fill.r, green: fill.g, blue: fill.b, alpha: 1)
            ctx.fill(CGRect(x: bx, y: by, width: b.width, height: bubbleH))
        }

        // Draw avatars
        for av in avatars {
            let ax = av.side == "self" ? (w - 40 - av.size) : (sideW + 40)
            let ay = h - av.yTopFromTop - av.size
            ctx.setFillColor(red: av.fill.r, green: av.fill.g, blue: av.fill.b, alpha: 1)
            ctx.fill(CGRect(x: ax, y: ay, width: av.size, height: av.size))
        }

        // Draw label badges
        for lb in labels {
            if let badge = lb.badgeText, let fill = lb.badgeFill {
                let bx = sideW + lb.xFromPaneLeft
                let bw = CGFloat(badge.count) * (lb.fontSize * 1.15) + 16
                let bh = lb.fontSize + 10
                let by = h - lb.yTopFromTop - bh
                ctx.setFillColor(red: fill.r, green: fill.g, blue: fill.b, alpha: 1)
                ctx.fill(CGRect(x: bx, y: by, width: bw, height: bh))
            }
        }

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)

        if let title {
            let titleY = h - titleTopOffset - titleFontSize
            (title as NSString).draw(at: NSPoint(x: sideW + 46, y: titleY), withAttributes: [
                .font: NSFont.systemFont(ofSize: titleFontSize, weight: .medium),
                .foregroundColor: theme.headerText,
            ])
        }

        if let draft {
            (draft as NSString).draw(at: NSPoint(x: sideW + 50, y: max(20, CGFloat(composerHeight) - 110)), withAttributes: [
                .font: NSFont.systemFont(ofSize: 28, weight: .regular),
                .foregroundColor: theme.peerText,
            ])
        }

        for av in avatars {
            if let text = av.text {
                let ax = av.side == "self" ? (w - 40 - av.size) : (sideW + 40)
                let ay = h - av.yTopFromTop - av.size
                (text as NSString).draw(at: NSPoint(x: ax + 12, y: ay + 18), withAttributes: [
                    .font: NSFont.systemFont(ofSize: 30, weight: .bold),
                    .foregroundColor: av.textColor,
                ])
            }
        }

        for lb in labels {
            var x = sideW + lb.xFromPaneLeft
            if let badge = lb.badgeText {
                let by = h - lb.yTopFromTop - lb.fontSize - 6
                (badge as NSString).draw(at: NSPoint(x: x + 8, y: by), withAttributes: [
                    .font: NSFont.systemFont(ofSize: lb.fontSize, weight: .medium),
                    .foregroundColor: NSColor.white,
                ])
                x += CGFloat(badge.count) * (lb.fontSize * 1.15) + 26
            }
            let ly = h - lb.yTopFromTop - lb.fontSize - 4
            (lb.text as NSString).draw(at: NSPoint(x: x, y: ly), withAttributes: [
                .font: NSFont.systemFont(ofSize: lb.fontSize, weight: .regular),
                .foregroundColor: theme.labelText,
            ])
        }

        for b in bubbles {
            let textColor = b.side == "self" ? theme.selfText : theme.peerText
            let bx: CGFloat
            if b.side == "self" {
                bx = w - b.rightInset - b.width
            } else {
                bx = sideW + (b.xFromPaneLeft ?? 132)
            }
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

    // 1. Ordinary right green bubbles: compact Mac window, dark-mode deep green, short/long/multi-line replies
    func testOutgoingGreenBubblesAcrossShortLongMultilineAndDarkMode() throws {
        // Dark-mode 2x window (1520x1200, sidebar 540 -> pane 980px = 490pt) with deep green #266C43 bubbles,
        // short reply ("好"), long 3-line wrapped reply ending in a short left-aligned line ("好的"),
        // and tight bubble padding where fixed exterior probes can overshoot or hit adjacent lines.
        let image = try renderWeChatWindow(
            width: 1520,
            height: 1200,
            sidebarWidth: 540,
            headerHeight: 120,
            composerHeight: 240,
            title: "ORCHARD ROOM",
            theme: .darkWeChat4DeepGreen,
            avatars: [
                RenderedAvatar(side: "peer", yTopFromTop: 180, size: 72, fill: .hex(100, 130, 180), text: nil, textColor: .white),
                RenderedAvatar(side: "self", yTopFromTop: 310, size: 72, fill: .hex(90, 90, 120), text: nil, textColor: .white),
                RenderedAvatar(side: "self", yTopFromTop: 430, size: 72, fill: .hex(90, 90, 120), text: nil, textColor: .white),
            ],
            bubbles: [
                RenderedBubble(
                    side: "peer",
                    lines: ["Can we ship the patch before five?"],
                    yTopFromTop: 180,
                    width: 520,
                    fontSize: 28,
                    padX: 18,
                    padY: 14,
                    linePitch: 36,
                    xFromPaneLeft: 132,
                    rightInset: 132,
                    fillOverride: nil
                ),
                // Short outgoing reply with compact padding and rightInset = 180 (relRight ~0.78 < 0.80!)
                RenderedBubble(
                    side: "self",
                    lines: ["好"],
                    yTopFromTop: 310,
                    width: 78,
                    fontSize: 28,
                    padX: 16,
                    padY: 12,
                    linePitch: 36,
                    xFromPaneLeft: nil,
                    rightInset: 180,
                    fillOverride: nil
                ),
                // Long 3-line wrapped outgoing reply (relLeft ~0.18 < 0.30, short last line left-aligned!)
                RenderedBubble(
                    side: "self",
                    lines: [
                        "I finished verifying every regression case",
                        "across light and dark Mac window layouts",
                        "好的",
                    ],
                    yTopFromTop: 430,
                    width: 620,
                    fontSize: 28,
                    padX: 18,
                    padY: 12,
                    linePitch: 36,
                    xFromPaneLeft: nil,
                    rightInset: 180,
                    fillOverride: nil
                ),
            ]
        )

        let batch = try XCTUnwrap(recognizeAuto(image, window: 201))
        XCTAssertEqual(batch.0, "ORCHARD ROOM")
        let events = batch.1
        XCTAssertEqual(events.count, 3, "Expected 1 peer + 2 self bubbles, got: \(events.compactMap { ($0["content"] as? [String: String])?["text"] })")
        guard events.count == 3 else { return }

        XCTAssertEqual(events[0]["actor"] as? String, "ORCHARD ROOM")
        XCTAssertEqual((events[0]["context"] as? [String: Any])?["bubble_side"] as? String, "peer")

        XCTAssertEqual(events[1]["actor"] as? String, "self")
        XCTAssertEqual((events[1]["context"] as? [String: Any])?["bubble_side"] as? String, "self")
        XCTAssertEqual((events[1]["context"] as? [String: Any])?["green_bubble_detected"] as? Bool, true)
        XCTAssertEqual((events[1]["content"] as? [String: String])?["text"], "好")

        XCTAssertEqual(events[2]["actor"] as? String, "self")
        XCTAssertEqual((events[2]["context"] as? [String: Any])?["bubble_side"] as? String, "self")
        XCTAssertEqual((events[2]["context"] as? [String: Any])?["green_bubble_detected"] as? Bool, true)
        let thirdText = (events[2]["content"] as? [String: String])?["text"] ?? ""
        XCTAssertTrue(thirdText.contains("好的"), "Short last line of multi-line outgoing bubble must remain merged into self bubble: \(thirdText)")
        XCTAssertFalse(events.contains { (($0["content"] as? [String: String])?["text"] ?? "").contains("DRAFT") })
    }

    // 2. High-DPI wide & tall Mac windows: recent outgoing reply right above composer + wide sidebar detection + tall header
    func testHighDPITallAndWideMacWindowsCaptureRecentOutgoingReplyWithoutDraftOrTitleBleed() throws {
        // 3200x2400 (1600x1200pt at 2x Retina):
        // - sidebar 600px (0.1875 < 0.22 old xMin!) with realistic subtle #F7F7F7 vs #F3F3F3 + 2px #E5E5E5 divider
        // - header 140px (70pt at 2x) with title sitting lower at y=78..116 (clipped by old min(112, row)!)
        // - composer 300px (150pt at 2x = 0.125 from bottom), draft at y=200 from bottom
        // - newest outgoing green reply sitting right above composer at yTopFromTop = 2000 (height ~60px -> y=0.14..0.167, BELOW old 0.20 floor!)
        let image = try renderWeChatWindow(
            width: 3200,
            height: 2400,
            sidebarWidth: 600,
            headerHeight: 140,
            composerHeight: 300,
            title: "PINE STUDIO",
            titleTopOffset: 80,
            titleFontSize: 36,
            draft: "UNSENT COMPOSER DRAFT TEXT",
            theme: .lightWeChat4,
            bubbles: [
                RenderedBubble(
                    side: "peer",
                    lines: ["Did you push the latest build yet?"],
                    yTopFromTop: 1840,
                    width: 640,
                    fontSize: 30,
                    padX: 20,
                    padY: 16,
                    linePitch: 40,
                    xFromPaneLeft: 132,
                    rightInset: 132,
                    fillOverride: nil
                ),
                RenderedBubble(
                    side: "self",
                    lines: ["Just sent it now"],
                    yTopFromTop: 1980,
                    width: 360,
                    fontSize: 30,
                    padX: 20,
                    padY: 16,
                    linePitch: 40,
                    xFromPaneLeft: nil,
                    rightInset: 132,
                    fillOverride: nil
                ),
            ]
        )

        let paneLeft = sensor.detectPaneLeft(cgImage: image, hasSidebar: true)
        XCTAssertTrue((0.17...0.205).contains(paneLeft), "Wide high-DPI sidebar divider (~0.1875) must be detected accurately, got \(paneLeft)")

        let floor = sensor.inputBoundary(cgImage: image, paneLeft: paneLeft)
        XCTAssertTrue((0.125...0.145).contains(floor), "Tall high-DPI composer divider (~0.125) must not clamp to 0.20 and crop newest reply, got \(floor)")

        let batch = try XCTUnwrap(sensor.recognizeChat(
            image,
            paneLeft: paneLeft,
            inputFloor: floor,
            window: 202,
            windowTitle: nil,
            policy: policy
        ))
        XCTAssertEqual(batch.0, "PINE STUDIO")
        let texts = batch.1.compactMap { ($0["content"] as? [String: String])?["text"] }
        XCTAssertEqual(texts.count, 2, "Must capture both peer question and recent outgoing reply right above composer; got \(texts)")
        XCTAssertEqual(batch.1.last?["actor"] as? String, "self")
        XCTAssertEqual((batch.1.last?["context"] as? [String: Any])?["green_bubble_detected"] as? Bool, true)
        XCTAssertFalse(texts.joined(separator: " ").contains("UNSENT"))
    }

    // 3. Group sender attribution on tall high-DPI window: back-to-back peers, green role badge, long nickname, self interleaved
    func testGroupSenderAttributionOnHighDPIWindowAcrossSpeakersAndRoleBadge() throws {
        // 2200x2400 (1100x1200pt at 2x):
        // Back-to-back peer messages separated by realistic 20pt (40px = 0.0167 < old 0.032!) gap,
        // including a longer nickname ("Chen Wei (Frontend)") and a green "管理员" role badge next to "Bob".
        let image = try renderWeChatWindow(
            width: 2200,
            height: 2400,
            sidebarWidth: 600,
            headerHeight: 120,
            composerHeight: 300,
            title: "CEDAR GROUP (14)",
            theme: .lightWeChat4,
            avatars: [
                RenderedAvatar(side: "peer", yTopFromTop: 220, size: 72, fill: .hex(120, 140, 180), text: nil, textColor: .white),
                RenderedAvatar(side: "peer", yTopFromTop: 380, size: 72, fill: .hex(180, 120, 100), text: nil, textColor: .white),
                RenderedAvatar(side: "self", yTopFromTop: 550, size: 72, fill: .hex(90, 110, 130), text: nil, textColor: .white),
                RenderedAvatar(side: "peer", yTopFromTop: 680, size: 72, fill: .hex(130, 160, 110), text: nil, textColor: .white),
            ],
            labels: [
                RenderedLabel(text: "Alice", xFromPaneLeft: 132, yTopFromTop: 215, fontSize: 22, badgeText: nil, badgeFill: nil),
                // Only ~40px (0.0167) below Alice's bubble bottom! Plus green "管理员" badge!
                RenderedLabel(text: "Bob", xFromPaneLeft: 132, yTopFromTop: 375, fontSize: 22, badgeText: "管理员", badgeFill: .hex(62, 181, 117)),
                RenderedLabel(text: "Chen Wei (Frontend)", xFromPaneLeft: 132, yTopFromTop: 675, fontSize: 22, badgeText: nil, badgeFill: nil),
            ],
            bubbles: [
                RenderedBubble(
                    side: "peer",
                    lines: ["First agenda item is ready"],
                    yTopFromTop: 255,
                    width: 480,
                    fontSize: 28,
                    padX: 18,
                    padY: 14,
                    linePitch: 36,
                    xFromPaneLeft: 132,
                    rightInset: 132,
                    fillOverride: nil
                ),
                RenderedBubble(
                    side: "peer",
                    lines: ["Second item looks solid", "Let us review after lunch"],
                    yTopFromTop: 415,
                    width: 480,
                    fontSize: 28,
                    padX: 18,
                    padY: 14,
                    linePitch: 36,
                    xFromPaneLeft: 132,
                    rightInset: 132,
                    fillOverride: nil
                ),
                RenderedBubble(
                    side: "self",
                    lines: ["收到"],
                    yTopFromTop: 550,
                    width: 110,
                    fontSize: 28,
                    padX: 18,
                    padY: 14,
                    linePitch: 36,
                    xFromPaneLeft: nil,
                    rightInset: 132,
                    fillOverride: nil
                ),
                RenderedBubble(
                    side: "peer",
                    lines: ["Frontend PR is green now"],
                    yTopFromTop: 715,
                    width: 480,
                    fontSize: 28,
                    padX: 18,
                    padY: 14,
                    linePitch: 36,
                    xFromPaneLeft: 132,
                    rightInset: 132,
                    fillOverride: nil
                ),
            ]
        )

        let batch = try XCTUnwrap(recognizeAuto(image, window: 203))
        XCTAssertEqual(batch.0, "CEDAR GROUP")
        let events = batch.1
        let summary = events.map { "\($0["actor"] ?? "?"):\((($0["content"] as? [String: String])?["text"]) ?? "")" }
        XCTAssertEqual(events.count, 4, "Expected 4 group messages, got \(summary)")
        guard events.count == 4 else { return }

        XCTAssertEqual(events[0]["actor"] as? String, "Alice", "got \(summary)")
        XCTAssertEqual(events[1]["actor"] as? String, "Bob", "got \(summary)")
        XCTAssertEqual(events[2]["actor"] as? String, "self", "got \(summary)")
        let fourthActor = (events[3]["actor"] as? String ?? "")
            .replacingOccurrences(of: "（", with: "(")
            .replacingOccurrences(of: "）", with: ")")
        XCTAssertEqual(fourthActor, "Chen Wei (Frontend)", "got \(summary)")
        XCTAssertTrue(events.allSatisfy { ($0["context"] as? [String: Any])?["is_group"] as? Bool == true })
    }

    // 4. No sender misassignment when group nicknames are OFF (short peer bubble must NOT become next bubble's sender!)
    //    and orphaned on-canvas label above a non-text image/sticker must NOT become a fake message or misassign across self.
    func testGroupChatWithoutNicknamesAndOrphanedSenderLabelDoNotMisassign() throws {
        let image = try renderWeChatWindow(
            width: 2000,
            height: 2000,
            sidebarWidth: 560,
            headerHeight: 120,
            composerHeight: 280,
            title: "MAPLE TEAM (8)",
            theme: .lightWeChat4,
            labels: [
                // Orphaned on-canvas sender label above an image/sticker (no text bubble below it), followed by a self reply
                RenderedLabel(text: "Dave", xFromPaneLeft: 132, yTopFromTop: 580, fontSize: 22, badgeText: nil, badgeFill: nil),
            ],
            bubbles: [
                // Two short peer messages inside white bubbles with NO sender labels above them
                RenderedBubble(
                    side: "peer",
                    lines: ["收到"],
                    yTopFromTop: 220,
                    width: 110,
                    fontSize: 28,
                    padX: 18,
                    padY: 14,
                    linePitch: 36,
                    xFromPaneLeft: 132,
                    rightInset: 132,
                    fillOverride: nil
                ),
                RenderedBubble(
                    side: "peer",
                    lines: ["明天三点开会"],
                    yTopFromTop: 340,
                    width: 260,
                    fontSize: 28,
                    padX: 18,
                    padY: 14,
                    linePitch: 36,
                    xFromPaneLeft: 132,
                    rightInset: 132,
                    fillOverride: nil
                ),
                // Self green bubble after Dave's orphaned label (e.g. Dave sent a photo)
                RenderedBubble(
                    side: "self",
                    lines: ["OK"],
                    yTopFromTop: 760,
                    width: 100,
                    fontSize: 28,
                    padX: 18,
                    padY: 14,
                    linePitch: 36,
                    xFromPaneLeft: nil,
                    rightInset: 132,
                    fillOverride: nil
                ),
                // Another unlabelled peer bubble after self (must NOT inherit "Dave"!)
                RenderedBubble(
                    side: "peer",
                    lines: ["See you then"],
                    yTopFromTop: 890,
                    width: 260,
                    fontSize: 28,
                    padX: 18,
                    padY: 14,
                    linePitch: 36,
                    xFromPaneLeft: 132,
                    rightInset: 132,
                    fillOverride: nil
                ),
            ]
        )

        let batch = try XCTUnwrap(recognizeAuto(image, window: 204))
        let events = batch.1
        let summary = events.map { "\($0["actor"] ?? "?"):\((($0["content"] as? [String: String])?["text"]) ?? "")" }
        XCTAssertEqual(events.count, 4, "Must keep both short peer bubbles + self + final peer without emitting orphaned Dave label; got \(summary)")
        guard events.count == 4 else { return }

        XCTAssertEqual((events[0]["content"] as? [String: String])?["text"], "收到")
        XCTAssertEqual(events[0]["actor"] as? String, "peer")
        XCTAssertEqual((events[1]["content"] as? [String: String])?["text"], "明天三点开会")
        XCTAssertEqual(events[1]["actor"] as? String, "peer", "Short peer bubble '收到' must never be swallowed as sender name for next bubble")
        XCTAssertEqual(events[2]["actor"] as? String, "self")
        XCTAssertEqual(events[3]["actor"] as? String, "peer", "Orphaned label before self bubble must never attach to later peer bubble")
    }

    // 5. No mistaken green avatars: green peer avatar with crisp letters on the left must never become a self bubble or pollute peer text
    func testGreenPeerAvatarWithTextIsNotMistakenForSelfBubble() throws {
        let image = try renderWeChatWindow(
            width: 2000,
            height: 1600,
            sidebarWidth: 560,
            headerHeight: 120,
            composerHeight: 260,
            title: "BIRCH ROOM",
            theme: .lightWeChat4,
            avatars: [
                // Bright WeChat-green peer avatar on the left with readable letters "WX"
                RenderedAvatar(side: "peer", yTopFromTop: 240, size: 76, fill: .hex(149, 236, 105), text: "WX", textColor: .black),
                // Right-side self avatar with readable letters "ME"
                RenderedAvatar(side: "self", yTopFromTop: 420, size: 76, fill: .hex(149, 236, 105), text: "ME", textColor: .black),
            ],
            bubbles: [
                RenderedBubble(
                    side: "peer",
                    lines: ["Peer message beside green avatar"],
                    yTopFromTop: 240,
                    width: 520,
                    fontSize: 28,
                    padX: 18,
                    padY: 14,
                    linePitch: 36,
                    xFromPaneLeft: 140,
                    rightInset: 140,
                    fillOverride: nil
                ),
                RenderedBubble(
                    side: "self",
                    lines: ["Actual outgoing reply"],
                    yTopFromTop: 420,
                    width: 380,
                    fontSize: 28,
                    padX: 18,
                    padY: 14,
                    linePitch: 36,
                    xFromPaneLeft: nil,
                    rightInset: 140,
                    fillOverride: nil
                ),
            ]
        )

        let batch = try XCTUnwrap(recognizeAuto(image, window: 205))
        let events = batch.1
        let summary = events.map { "\($0["actor"] ?? "?"):\((($0["content"] as? [String: String])?["text"]) ?? "")" }
        XCTAssertEqual(events.count, 2, "Green peer/self avatars must not produce extra bubbles; got \(summary)")
        guard events.count == 2 else { return }

        XCTAssertEqual(events[0]["actor"] as? String, "BIRCH ROOM")
        XCTAssertEqual((events[0]["content"] as? [String: String])?["text"], "Peer message beside green avatar")
        XCTAssertEqual(events[1]["actor"] as? String, "self")
        XCTAssertEqual((events[1]["content"] as? [String: String])?["text"], "Actual outgoing reply")
    }

    // 6. Stale title vs body: conflicting windowTitle or conflicting overrideTitle with visible header must fail closed
    func testStaleTitleVsBodyFailsClosedWithoutForcedCapture() throws {
        let image = try renderWeChatWindow(
            width: 1800,
            height: 1400,
            sidebarWidth: 500,
            headerHeight: 120,
            composerHeight: 260,
            title: "ACTUAL ROOM",
            theme: .lightWeChat4,
            bubbles: [
                RenderedBubble(
                    side: "self",
                    lines: ["Confidential outgoing note"],
                    yTopFromTop: 300,
                    width: 440,
                    fontSize: 28,
                    padX: 18,
                    padY: 14,
                    linePitch: 36,
                    xFromPaneLeft: nil,
                    rightInset: 132,
                    fillOverride: nil
                ),
            ]
        )

        // Stale SCWindow title disagreeing with rendered header must return nil
        XCTAssertNil(try recognizeAuto(image, window: 206, windowTitle: "STALE PREVIOUS ROOM"))

        // Conflicting overrideTitle vs visible header observation in buildEvents must also return nil
        let conflictingObs = [
            NativeWeChatOCRSensor.ObsItem(text: "ACTUAL ROOM", x: 0.34, y: 0.94, w: 0.18, h: 0.02, confidence: 0.98, isGreen: false),
            NativeWeChatOCRSensor.ObsItem(text: "Confidential outgoing note", x: 0.62, y: 0.60, w: 0.25, h: 0.02, confidence: 0.98, isGreen: true),
        ]
        XCTAssertNil(sensor.buildEvents(
            observations: conflictingObs,
            paneLeft: 0.28,
            overrideTitle: "STALE PREVIOUS ROOM",
            policy: policy,
            window: 207
        ))

        // Matching windowTitle succeeds cleanly
        let matched = try XCTUnwrap(recognizeAuto(image, window: 208, windowTitle: "ACTUAL ROOM"))
        XCTAssertEqual(matched.0, "ACTUAL ROOM")
        XCTAssertEqual(matched.1.count, 1)
        XCTAssertEqual(matched.1.first?["actor"] as? String, "self")
    }

    // 7. Tight vertical pitch on tall high-DPI window must not horizontally smash separate lines or sender labels
    func testTallWindowTightLinePitchDoesNotHorizontallySmashLines() throws {
        let obs = [
            // Sender label and bubble line separated vertically by 0.011 on a tall 2800px window (h ~ 0.008..0.010)
            NativeWeChatOCRSensor.ObsItem(text: "Alice", x: 0.34, y: 0.612, w: 0.05, h: 0.008, confidence: 0.95, isGreen: false),
            NativeWeChatOCRSensor.ObsItem(text: "First wrapped line", x: 0.342, y: 0.601, w: 0.22, h: 0.010, confidence: 0.95, isGreen: false),
            NativeWeChatOCRSensor.ObsItem(text: "Second wrapped line", x: 0.343, y: 0.5895, w: 0.20, h: 0.010, confidence: 0.95, isGreen: false),
        ]
        let batch = try XCTUnwrap(sensor.buildEvents(
            observations: obs,
            paneLeft: 0.28,
            overrideTitle: "TALL GROUP (6)",
            policy: policy,
            window: 209
        ))
        XCTAssertEqual(batch.1.count, 1)
        XCTAssertEqual(batch.1[0]["actor"] as? String, "Alice")
        XCTAssertEqual(
            (batch.1[0]["content"] as? [String: String])?["text"],
            "First wrapped line\nSecond wrapped line"
        )
    }

    // 8. Ordinary Light Mode right green bubbles (#95EC69 & #A9EA7A): tight padding, short replies, adjacent distinct bubbles, multi-line with short trailing line
    func testLightModeOrdinaryRightGreenBubblesShortAdjacentAndTightMultiline() throws {
        let image = try renderWeChatWindow(
            width: 2400,
            height: 1800,
            sidebarWidth: 600,
            headerHeight: 120,
            composerHeight: 280,
            title: "WILLOW ROOM",
            theme: .lightWeChat4,
            avatars: [
                RenderedAvatar(side: "self", yTopFromTop: 220, size: 72, fill: .hex(100, 120, 140), text: nil, textColor: .white),
                RenderedAvatar(side: "self", yTopFromTop: 310, size: 72, fill: .hex(100, 120, 140), text: nil, textColor: .white),
                RenderedAvatar(side: "self", yTopFromTop: 420, size: 72, fill: .hex(100, 120, 140), text: nil, textColor: .white),
                RenderedAvatar(side: "self", yTopFromTop: 550, size: 72, fill: .hex(100, 120, 140), text: nil, textColor: .white),
            ],
            bubbles: [
                // Short 1-char reply with compact padding (padX=10, padY=8) where fixed 14px/10px probes overshoot
                RenderedBubble(
                    side: "self",
                    lines: ["好"],
                    yTopFromTop: 220,
                    width: 56,
                    fontSize: 28,
                    padX: 10,
                    padY: 8,
                    linePitch: 34,
                    xFromPaneLeft: nil,
                    rightInset: 132,
                    fillOverride: .hex(149, 236, 105) // #95EC69
                ),
                // Adjacent distinct short green bubble separated by 24px canvas gap (must stay separate!)
                RenderedBubble(
                    side: "self",
                    lines: ["马上看"],
                    yTopFromTop: 310,
                    width: 126,
                    fontSize: 28,
                    padX: 10,
                    padY: 8,
                    linePitch: 34,
                    xFromPaneLeft: nil,
                    rightInset: 132,
                    fillOverride: .hex(169, 234, 122) // #A9EA7A
                ),
                // Short ASCII reply
                RenderedBubble(
                    side: "self",
                    lines: ["OK"],
                    yTopFromTop: 420,
                    width: 76,
                    fontSize: 28,
                    padX: 12,
                    padY: 8,
                    linePitch: 34,
                    xFromPaneLeft: nil,
                    rightInset: 132,
                    fillOverride: .hex(149, 236, 105)
                ),
                // Tight 3-line wrapped green bubble ending in short left-aligned line ("嗯")
                RenderedBubble(
                    side: "self",
                    lines: [
                        "This is the first line of a longer reply",
                        "and this middle line sits between lines",
                        "嗯",
                    ],
                    yTopFromTop: 550,
                    width: 680,
                    fontSize: 28,
                    padX: 10,
                    padY: 8,
                    linePitch: 34,
                    xFromPaneLeft: nil,
                    rightInset: 132,
                    fillOverride: .hex(149, 236, 105)
                ),
            ]
        )

        let batch = try XCTUnwrap(recognizeAuto(image, window: 210))
        XCTAssertEqual(batch.0, "WILLOW ROOM")
        let events = batch.1
        let summary = events.map { "\($0["actor"] ?? "?"):\((($0["content"] as? [String: String])?["text"]) ?? "")" }
        XCTAssertEqual(events.count, 4, "Expected 4 distinct self bubbles, got \(summary)")
        guard events.count == 4 else { return }

        for (idx, ev) in events.enumerated() {
            XCTAssertEqual(ev["actor"] as? String, "self", "event[\(idx)] \(summary)")
            XCTAssertEqual((ev["context"] as? [String: Any])?["bubble_side"] as? String, "self", "event[\(idx)]")
            XCTAssertEqual((ev["context"] as? [String: Any])?["green_bubble_detected"] as? Bool, true, "event[\(idx)]")
        }
        XCTAssertEqual((events[0]["content"] as? [String: String])?["text"], "好")
        XCTAssertEqual((events[1]["content"] as? [String: String])?["text"], "马上看")
        XCTAssertEqual((events[2]["content"] as? [String: String])?["text"], "OK")
        let multi = (events[3]["content"] as? [String: String])?["text"] ?? ""
        XCTAssertTrue(multi.contains("middle line") && multi.contains("嗯"), "Multi-line green bubble split or lost lines: \(multi)")
    }

    // 9. Dark Mode group chat with very tight back-to-back speaker gaps (22px below previous bubble, 8px above next bubble)
    func testDarkModeGroupChatTightBackToBackSpeakersAndSelf() throws {
        let image = try renderWeChatWindow(
            width: 2200,
            height: 2400,
            sidebarWidth: 600,
            headerHeight: 120,
            composerHeight: 300,
            title: "SPRUCE GROUP (9)",
            theme: .darkWeChat4DeepGreen,
            labels: [
                RenderedLabel(text: "Alice", xFromPaneLeft: 132, yTopFromTop: 220, fontSize: 22, badgeText: nil, badgeFill: nil),
                // Bubble 0 spans 256..312; Bob's label starts at 334 (only 22px below bubble 0!) and sits 8px above Bubble 1 (366)
                RenderedLabel(text: "Bob", xFromPaneLeft: 132, yTopFromTop: 334, fontSize: 22, badgeText: nil, badgeFill: nil),
                // Bubble 1 spans 366..422; Carol's label starts at 444 (only 22px below bubble 1!)
                RenderedLabel(text: "Carol", xFromPaneLeft: 132, yTopFromTop: 444, fontSize: 22, badgeText: nil, badgeFill: nil),
            ],
            bubbles: [
                RenderedBubble(
                    side: "peer",
                    lines: ["Dark mode message from first speaker"],
                    yTopFromTop: 256,
                    width: 520,
                    fontSize: 28,
                    padX: 18,
                    padY: 14,
                    linePitch: 36,
                    xFromPaneLeft: 132,
                    rightInset: 132,
                    fillOverride: nil
                ),
                RenderedBubble(
                    side: "peer",
                    lines: ["Immediate follow up from second speaker"],
                    yTopFromTop: 366,
                    width: 540,
                    fontSize: 28,
                    padX: 18,
                    padY: 14,
                    linePitch: 36,
                    xFromPaneLeft: 132,
                    rightInset: 132,
                    fillOverride: nil
                ),
                RenderedBubble(
                    side: "peer",
                    lines: ["Third speaker right after"],
                    yTopFromTop: 476,
                    width: 420,
                    fontSize: 28,
                    padX: 18,
                    padY: 14,
                    linePitch: 36,
                    xFromPaneLeft: 132,
                    rightInset: 132,
                    fillOverride: nil
                ),
                RenderedBubble(
                    side: "self",
                    lines: ["收到，我来处理"],
                    yTopFromTop: 580,
                    width: 260,
                    fontSize: 28,
                    padX: 18,
                    padY: 14,
                    linePitch: 36,
                    xFromPaneLeft: nil,
                    rightInset: 132,
                    fillOverride: nil
                ),
            ]
        )

        let batch = try XCTUnwrap(recognizeAuto(image, window: 211))
        let events = batch.1
        let summary = events.map { "\($0["actor"] ?? "?"):\((($0["content"] as? [String: String])?["text"]) ?? "")" }
        XCTAssertEqual(events.count, 4, "Expected 4 dark-mode group messages, got \(summary)")
        guard events.count == 4 else { return }

        XCTAssertEqual(events[0]["actor"] as? String, "Alice", "got \(summary)")
        XCTAssertEqual(events[1]["actor"] as? String, "Bob", "got \(summary)")
        XCTAssertEqual(events[2]["actor"] as? String, "Carol", "got \(summary)")
        XCTAssertEqual(events[3]["actor"] as? String, "self", "got \(summary)")
        XCTAssertEqual((events[3]["context"] as? [String: Any])?["green_bubble_detected"] as? Bool, true)
    }

    // 10. Standalone left green peer avatar (e.g. peer sent a photo/sticker with no OCR text beside avatar) must not emit a self bubble
    func testStandaloneLeftGreenAvatarDoesNotBecomeSelfMessage() throws {
        let image = try renderWeChatWindow(
            width: 2000,
            height: 1600,
            sidebarWidth: 560,
            headerHeight: 120,
            composerHeight: 260,
            title: "ELM ROOM",
            theme: .lightWeChat4,
            avatars: [
                RenderedAvatar(side: "peer", yTopFromTop: 260, size: 76, fill: .hex(149, 236, 105), text: "WX", textColor: .black),
            ],
            bubbles: [
                RenderedBubble(
                    side: "peer",
                    lines: ["Only real message in room"],
                    yTopFromTop: 460,
                    width: 440,
                    fontSize: 28,
                    padX: 18,
                    padY: 14,
                    linePitch: 36,
                    xFromPaneLeft: 140,
                    rightInset: 140,
                    fillOverride: nil
                ),
            ]
        )

        let batch = try XCTUnwrap(recognizeAuto(image, window: 212))
        let events = batch.1
        let summary = events.map { "\($0["actor"] ?? "?"):\((($0["content"] as? [String: String])?["text"]) ?? "")" }
        XCTAssertEqual(events.count, 1, "Standalone left green avatar must be filtered out; got \(summary)")
        XCTAssertEqual(events.first?["actor"] as? String, "ELM ROOM")
        XCTAssertEqual((events.first?["content"] as? [String: String])?["text"], "Only real message in room")
    }

    // 11. Label positions on narrow compact window (relLeft > 0.20) & short window (label gap > 0.05) + group count from matching windowTitle
    func testLabelPositionsOnCompactAndShortWindowsAndGroupWindowTitleHint() throws {
        // Compact narrow window (1200x780, sidebar 460 -> pane 740px):
        // Sender label at xFromPaneLeft = 162 -> relLeft = 0.219 (> old 0.20!),
        // vertical gap from label bottom to bubble text top ~46px / 780 = 0.059 (> old 0.05!).
        let image = try renderWeChatWindow(
            width: 1200,
            height: 780,
            sidebarWidth: 460,
            headerHeight: 114,
            composerHeight: 160,
            title: "ASH SQUAD",
            titleTopOffset: 42,
            titleFontSize: 32,
            theme: .lightWeChat4,
            labels: [
                RenderedLabel(text: "Lin", xFromPaneLeft: 162, yTopFromTop: 180, fontSize: 22, badgeText: nil, badgeFill: nil),
            ],
            bubbles: [
                RenderedBubble(
                    side: "peer",
                    lines: ["Compact window check"],
                    yTopFromTop: 234,
                    width: 340,
                    fontSize: 26,
                    padX: 16,
                    padY: 16,
                    linePitch: 34,
                    xFromPaneLeft: 162,
                    rightInset: 110,
                    fillOverride: nil
                ),
            ]
        )

        // Matching windowTitle provides the "(11)" group count suffix when header omitted it
        let batch = try XCTUnwrap(recognizeAuto(image, window: 213, windowTitle: "ASH SQUAD (11)"))
        XCTAssertEqual(batch.0, "ASH SQUAD")
        XCTAssertEqual(batch.1.count, 1)
        XCTAssertEqual(batch.1[0]["actor"] as? String, "Lin")
        XCTAssertEqual((batch.1[0]["context"] as? [String: Any])?["is_group"] as? Bool, true)
    }
}
