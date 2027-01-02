import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import WeChatConnectorHelper

/// Offline synthetic CGImage (real Apple Vision) and deterministic tests for
/// direct group nickname OCR recovery, `learningAvatar` eligibility gating,
/// and anonymized per-bubble `labelIssue` diagnostics.
/// Uses synthetic isolated fixtures only — zero real user data, no network.
final class GroupNicknameLearningTests: XCTestCase {
    private typealias Sensor = NativeWeChatOCRSensor
    private typealias Item = Sensor.ObsItem
    private typealias Event = [String: Any]

    private static let closedLabelIssues: Set<String> = ["missing", "weak", "blocked", "budget", "layout"]

    private let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("group-nickname-learning-" + UUID().uuidString)
    private lazy var engine = EngineManager(dataDir: root, baseURL: URL(string: "http://127.0.0.1:1")!)
    private lazy var sensor = Sensor(engine: engine, isPaused: { false }, onCaptureSummary: { _, _ in })
    private var policy = ChatAmbientPolicy(ocrCaptureAllLocalOnly: true, groupRecallEnabled: true)

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.removeItem(at: root)
        }
    }

    private struct RGB {
        let r: CGFloat, g: CGFloat, b: CGFloat
        static func hex(_ r: Int, _ g: Int, _ b: Int) -> RGB {
            RGB(r: CGFloat(r) / 255.0, g: CGFloat(g) / 255.0, b: CGFloat(b) / 255.0)
        }
    }

    private struct Theme {
        let name: String
        let sidebar, divider, canvas, headerBg, peerBubble, selfBubble, quoteFill: RGB
        let headerText, peerText, selfText, labelText, quoteText: NSColor
        let neutralBadgeFill, ownerBadgeFill, adminBadgeFill: RGB

        static let dimDark1E = Theme(
            name: "dimDark1E",
            sidebar: .hex(29, 29, 29), divider: .hex(44, 44, 44), canvas: .hex(30, 30, 30),
            headerBg: .hex(30, 30, 30), peerBubble: .hex(46, 46, 46), selfBubble: .hex(38, 108, 67),
            quoteFill: .hex(38, 38, 38),
            headerText: .white, peerText: .white, selfText: .white,
            labelText: NSColor(calibratedWhite: 0.30, alpha: 1.0),
            quoteText: NSColor(calibratedWhite: 0.54, alpha: 1.0),
            neutralBadgeFill: .hex(58, 58, 58), ownerBadgeFill: .hex(214, 152, 48), adminBadgeFill: .hex(52, 156, 98)
        )

        static let dimDark24 = Theme(
            name: "dimDark24",
            sidebar: .hex(34, 34, 34), divider: .hex(50, 50, 50), canvas: .hex(36, 36, 36),
            headerBg: .hex(36, 36, 36), peerBubble: .hex(52, 52, 52), selfBubble: .hex(38, 108, 67),
            quoteFill: .hex(44, 44, 44),
            headerText: .white, peerText: NSColor(calibratedWhite: 0.92, alpha: 1.0), selfText: .white,
            labelText: NSColor(calibratedWhite: 0.33, alpha: 1.0),
            quoteText: NSColor(calibratedWhite: 0.56, alpha: 1.0),
            neutralBadgeFill: .hex(66, 66, 66), ownerBadgeFill: .hex(214, 152, 48), adminBadgeFill: .hex(52, 156, 98)
        )

        static let dimLightF3 = Theme(
            name: "dimLightF3",
            sidebar: .hex(247, 247, 247), divider: .hex(229, 229, 229), canvas: .hex(243, 243, 243),
            headerBg: .hex(243, 243, 243), peerBubble: .hex(255, 255, 255), selfBubble: .hex(149, 236, 105),
            quoteFill: .hex(230, 230, 230),
            headerText: .black, peerText: .black, selfText: .black,
            labelText: NSColor(calibratedWhite: 0.74, alpha: 1.0),
            quoteText: NSColor(calibratedWhite: 0.44, alpha: 1.0),
            neutralBadgeFill: .hex(216, 216, 216), ownerBadgeFill: .hex(235, 165, 55), adminBadgeFill: .hex(62, 181, 117)
        )

        static let dimLightEB = Theme(
            name: "dimLightEB",
            sidebar: .hex(240, 240, 240), divider: .hex(220, 220, 220), canvas: .hex(235, 235, 235),
            headerBg: .hex(235, 235, 235), peerBubble: .hex(252, 252, 252), selfBubble: .hex(149, 236, 105),
            quoteFill: .hex(222, 222, 222),
            headerText: .black, peerText: .black, selfText: .black,
            labelText: NSColor(calibratedWhite: 0.70, alpha: 1.0),
            quoteText: NSColor(calibratedWhite: 0.44, alpha: 1.0),
            neutralBadgeFill: .hex(206, 206, 206), ownerBadgeFill: .hex(225, 155, 50), adminBadgeFill: .hex(58, 172, 110)
        )
    }

    private enum AvatarKind {
        case distinctive(Int)
        case solid
        case none
    }

    private struct RowSpec {
        let side: String
        let label: String?
        let prefixBadge: String?
        let suffixBadge: String?
        let neutralBadge: Bool
        let message: String
        let quoteLine: String?
        let stickerText: String?
        let labelColor: NSColor?
        let labelYOffset: CGFloat
        let avatar: AvatarKind
        let bubbleW: CGFloat

        init(
            side: String = "peer",
            label: String?,
            prefixBadge: String? = nil,
            suffixBadge: String? = nil,
            neutralBadge: Bool = false,
            message: String,
            quoteLine: String? = nil,
            stickerText: String? = nil,
            labelColor: NSColor? = nil,
            labelYOffset: CGFloat = 0,
            avatar: AvatarKind = .distinctive(-1),
            bubbleW: CGFloat = 310
        ) {
            self.side = side
            self.label = label
            self.prefixBadge = prefixBadge
            self.suffixBadge = suffixBadge
            self.neutralBadge = neutralBadge
            self.message = message
            self.quoteLine = quoteLine
            self.stickerText = stickerText
            self.labelColor = labelColor
            self.labelYOffset = labelYOffset
            self.avatar = avatar
            self.bubbleW = bubbleW
        }
    }

    private func renderGroupScene(
        title: String,
        theme: Theme,
        backingScale: CGFloat,
        labelPt: CGFloat,
        bubblePt: CGFloat = 14,
        rows: [RowSpec],
        firstRowTop: CGFloat = 98,
        rowPitch: CGFloat = 84,
        logicalHOverride: CGFloat? = nil
    ) throws -> (image: CGImage, headerHeightPt: CGFloat, composerHeightPt: CGFloat) {
        let logicalW: CGFloat = 1200
        let headerH: CGFloat = 76
        let composerH: CGFloat = 150
        let logicalH = logicalHOverride ?? max(840, firstRowTop + CGFloat(rows.count) * rowPitch + composerH + 40)
        let sideW: CGFloat = 320
        let pixW = Int(round(logicalW * backingScale))
        let pixH = Int(round(logicalH * backingScale))

        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: pixW, height: pixH, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.scaleBy(x: backingScale, y: backingScale)

        ctx.setFillColor(red: theme.canvas.r, green: theme.canvas.g, blue: theme.canvas.b, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: logicalW, height: logicalH))
        ctx.setFillColor(red: theme.sidebar.r, green: theme.sidebar.g, blue: theme.sidebar.b, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: sideW, height: logicalH))
        ctx.setFillColor(red: 46.0 / 255.0, green: 46.0 / 255.0, blue: 46.0 / 255.0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 60, height: logicalH))
        ctx.setFillColor(red: theme.divider.r, green: theme.divider.g, blue: theme.divider.b, alpha: 1)
        ctx.fill(CGRect(x: sideW - 1, y: 0, width: 2, height: logicalH))

        let avatarSize: CGFloat = 36
        let avatarX: CGFloat = sideW + 20
        let colX: CGFloat = sideW + 68
        let bubbleH: CGFloat = 32

        ctx.saveGState()
        ctx.clip(to: CGRect(x: sideW, y: composerH, width: logicalW - sideW, height: logicalH - headerH - composerH))

        for (i, row) in rows.enumerated() {
            let labelTop = firstRowTop + CGFloat(i) * rowPitch + row.labelYOffset
            let bubbleTop = firstRowTop + CGFloat(i) * rowPitch + labelPt + 5

            if row.side == "peer" {
                let ay = logicalH - (firstRowTop + CGFloat(i) * rowPitch) - avatarSize
                switch row.avatar {
                case .distinctive(let rawIdx):
                    let seed = rawIdx >= 0 ? rawIdx : i
                    let darkPalette: [RGB] = [
                        .hex(42, 92, 178), .hex(158, 56, 66), .hex(44, 134, 88), .hex(112, 58, 158),
                        .hex(162, 94, 38), .hex(42, 118, 142), .hex(132, 62, 108), .hex(62, 104, 152),
                    ]
                    let brightPalette: [RGB] = [
                        .hex(238, 194, 62), .hex(246, 226, 136), .hex(198, 238, 142), .hex(118, 222, 214),
                        .hex(132, 194, 246), .hex(244, 184, 128), .hex(236, 168, 212), .hex(216, 236, 124),
                    ]
                    let c1 = darkPalette[seed % darkPalette.count]
                    let c2 = brightPalette[(seed * 3 + seed / darkPalette.count) % brightPalette.count]
                    ctx.setFillColor(red: c1.r, green: c1.g, blue: c1.b, alpha: 1)
                    ctx.fill(CGRect(x: avatarX, y: ay, width: avatarSize, height: avatarSize))
                    ctx.setFillColor(red: c2.r, green: c2.g, blue: c2.b, alpha: 1)
                    let split: CGFloat = avatarSize / 2
                    if seed.isMultiple(of: 2) {
                        ctx.fill(CGRect(x: avatarX, y: ay, width: split, height: split))
                        ctx.fill(CGRect(x: avatarX + split, y: ay + split, width: split, height: split))
                    } else {
                        ctx.fill(CGRect(x: avatarX + split, y: ay, width: split, height: split))
                        ctx.fill(CGRect(x: avatarX, y: ay + split, width: split, height: split))
                    }
                case .solid:
                    ctx.setFillColor(red: 72.0 / 255.0, green: 118.0 / 255.0, blue: 184.0 / 255.0, alpha: 1)
                    ctx.fill(CGRect(x: avatarX, y: ay, width: avatarSize, height: avatarSize))
                case .none:
                    break
                }
            }

            if row.stickerText != nil {
                // Compact colored sticker sitting directly in the label slot above the peer bubble.
                let stH: CGFloat = 18
                let stY = logicalH - (bubbleTop - 3)
                ctx.setFillColor(red: 210.0 / 255.0, green: 92.0 / 255.0, blue: 68.0 / 255.0, alpha: 1)
                ctx.fill(CGRect(x: colX, y: stY, width: 52, height: stH))
            }

            let bx = row.side == "self" ? (logicalW - 68 - row.bubbleW) : colX
            let by = logicalH - bubbleTop - bubbleH
            let fill = row.side == "self" ? theme.selfBubble : theme.peerBubble
            ctx.setFillColor(red: fill.r, green: fill.g, blue: fill.b, alpha: 1)
            let path = CGPath(roundedRect: CGRect(x: bx, y: by, width: row.bubbleW, height: bubbleH),
                              cornerWidth: 5, cornerHeight: 5, transform: nil)
            ctx.addPath(path)
            ctx.fillPath()

            if row.quoteLine != nil {
                let qTop = bubbleTop + bubbleH + 4
                let qH: CGFloat = 22
                let qy = logicalH - qTop - qH
                ctx.setFillColor(red: theme.quoteFill.r, green: theme.quoteFill.g, blue: theme.quoteFill.b, alpha: 1)
                let qp = CGPath(roundedRect: CGRect(x: bx, y: qy, width: 220, height: qH),
                                cornerWidth: 4, cornerHeight: 4, transform: nil)
                ctx.addPath(qp)
                ctx.fillPath()
            }

            if row.side == "peer" {
                var cursorX = colX
                let badgeFont = NSFont.systemFont(ofSize: max(9, labelPt - 1), weight: .medium)
                let nameFont = NSFont.systemFont(ofSize: labelPt, weight: .regular)
                if let badge = row.prefixBadge {
                    let bw = (badge as NSString).size(withAttributes: [.font: badgeFont]).width + 8
                    let bh = labelPt + 4
                    let bFill = row.neutralBadge ? theme.neutralBadgeFill : (badge == "群主" ? theme.ownerBadgeFill : theme.adminBadgeFill)
                    ctx.setFillColor(red: bFill.r, green: bFill.g, blue: bFill.b, alpha: 1)
                    let bp = CGPath(roundedRect: CGRect(x: cursorX, y: logicalH - labelTop - bh, width: bw, height: bh),
                                    cornerWidth: 3, cornerHeight: 3, transform: nil)
                    ctx.addPath(bp)
                    ctx.fillPath()
                    cursorX += bw + 6
                }
                if let name = row.label, !name.isEmpty {
                    cursorX += (name as NSString).size(withAttributes: [.font: nameFont]).width
                }
                if let badge = row.suffixBadge {
                    let bw = (badge as NSString).size(withAttributes: [.font: badgeFont]).width + 8
                    let bh = labelPt + 4
                    let bFill = row.neutralBadge ? theme.neutralBadgeFill : (badge == "群主" ? theme.ownerBadgeFill : theme.adminBadgeFill)
                    ctx.setFillColor(red: bFill.r, green: bFill.g, blue: bFill.b, alpha: 1)
                    let bp = CGPath(roundedRect: CGRect(x: cursorX + 6, y: logicalH - labelTop - bh, width: bw, height: bh),
                                    cornerWidth: 3, cornerHeight: 3, transform: nil)
                    ctx.addPath(bp)
                    ctx.fillPath()
                }
            }
        }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        for (i, row) in rows.enumerated() {
            let labelTop = firstRowTop + CGFloat(i) * rowPitch + row.labelYOffset
            let bubbleTop = firstRowTop + CGFloat(i) * rowPitch + labelPt + 5
            let bx = row.side == "self" ? (logicalW - 68 - row.bubbleW) : colX

            if let st = row.stickerText {
                let stY = logicalH - (bubbleTop - 3) + 2
                (st as NSString).draw(at: NSPoint(x: colX + 12, y: stY), withAttributes: [
                    .font: NSFont.systemFont(ofSize: 11, weight: .bold), .foregroundColor: NSColor.white
                ])
            }

            if row.side == "peer" {
                var cursorX = colX
                let badgeFont = NSFont.systemFont(ofSize: max(9, labelPt - 1), weight: .medium)
                let nameFont = NSFont.systemFont(ofSize: labelPt, weight: .regular)
                let badgeTextColor: NSColor = (row.neutralBadge && theme.name.contains("Light")) ? .darkGray : .white
                if let badge = row.prefixBadge {
                    let attrs: [NSAttributedString.Key: Any] = [.font: badgeFont, .foregroundColor: badgeTextColor]
                    let bw = (badge as NSString).size(withAttributes: attrs).width + 8
                    (badge as NSString).draw(at: NSPoint(x: cursorX + 4, y: logicalH - labelTop - labelPt - 2), withAttributes: attrs)
                    cursorX += bw + 6
                }
                if let name = row.label, !name.isEmpty {
                    let attrs: [NSAttributedString.Key: Any] = [.font: nameFont, .foregroundColor: row.labelColor ?? theme.labelText]
                    (name as NSString).draw(at: NSPoint(x: cursorX, y: logicalH - labelTop - labelPt - 2), withAttributes: attrs)
                    cursorX += (name as NSString).size(withAttributes: attrs).width
                }
                if let badge = row.suffixBadge {
                    let attrs: [NSAttributedString.Key: Any] = [.font: badgeFont, .foregroundColor: badgeTextColor]
                    (badge as NSString).draw(at: NSPoint(x: cursorX + 10, y: logicalH - labelTop - labelPt - 2), withAttributes: attrs)
                }
            }

            (row.message as NSString).draw(
                at: NSPoint(x: bx + 10, y: logicalH - bubbleTop - bubbleH + 7),
                withAttributes: [
                    .font: NSFont.systemFont(ofSize: bubblePt),
                    .foregroundColor: row.side == "self" ? theme.selfText : theme.peerText
                ]
            )
            if let q = row.quoteLine {
                let qTop = bubbleTop + bubbleH + 4
                (q as NSString).draw(
                    at: NSPoint(x: bx + 8, y: logicalH - qTop - 18),
                    withAttributes: [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: theme.quoteText]
                )
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        ctx.restoreGState()

        ctx.setFillColor(red: theme.headerBg.r, green: theme.headerBg.g, blue: theme.headerBg.b, alpha: 1)
        ctx.fill(CGRect(x: sideW, y: logicalH - headerH, width: logicalW - sideW, height: headerH))
        ctx.setFillColor(red: theme.divider.r, green: theme.divider.g, blue: theme.divider.b, alpha: 1)
        ctx.fill(CGRect(x: sideW, y: logicalH - headerH, width: logicalW - sideW, height: 2))
        ctx.fill(CGRect(x: sideW, y: composerH, width: logicalW - sideW, height: 2))

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        (title as NSString).draw(
            at: NSPoint(x: sideW + 24, y: logicalH - 48),
            withAttributes: [.font: NSFont.systemFont(ofSize: 22, weight: .medium), .foregroundColor: theme.headerText]
        )
        return (try XCTUnwrap(ctx.makeImage()), headerH, composerH)
    }

    private func readScene(
        _ scene: (image: CGImage, headerHeightPt: CGFloat, composerHeightPt: CGFloat),
        title: String,
        backingScale: CGFloat,
        window: UInt32,
        policyOverride: ChatAmbientPolicy? = nil
    ) throws -> VisibleChat {
        let pane = sensor.detectPaneLeft(cgImage: scene.image, hasSidebar: true)
        let floor = sensor.inputBoundary(cgImage: scene.image, paneLeft: pane)
        let bodyTop = 1.0 - Double((scene.headerHeightPt + 2) * backingScale) / Double(scene.image.height)
        let hdr = try sensor.readChatHeader(scene.image, paneLeft: pane)
            ?? Sensor.ChatHeader(label: title, bodyTop: bodyTop, evidence: .direct)
        return try XCTUnwrap(sensor.readChat(
            scene.image, paneLeft: pane, inputFloor: floor, window: window,
            windowTitle: nil, policy: policyOverride ?? policy, header: hdr
        ))
    }

    private func assertNoPrivateFieldsSerialized(in chat: VisibleChat, forbiddenRawTokens: [String] = []) throws {
        for row in chat.messages {
            if let issue = row.labelIssue {
                XCTAssertTrue(Self.closedLabelIssues.contains(issue), "Unexpected non-closed labelIssue '\(issue)'")
                for token in forbiddenRawTokens where !token.isEmpty {
                    XCTAssertFalse(issue.contains(token), "labelIssue must never contain raw text '\(token)'")
                }
            }
            if !chat.isGroup || !row.peer || row.actor != "peer" || row.recalled {
                XCTAssertNil(row.labelIssue, "Only unresolved non-recalled group peer rows may carry labelIssue")
            }
            let data = try JSONSerialization.data(withJSONObject: row.event, options: [])
            let json = try XCTUnwrap(String(data: data, encoding: .utf8))
            XCTAssertFalse(json.contains("learningAvatar"), "learningAvatar must never serialize into event")
            XCTAssertFalse(json.contains("learning_avatar"), "learning_avatar must never serialize into event")
            XCTAssertFalse(json.contains("labelIssue"), "labelIssue must never serialize into event")
            XCTAssertFalse(json.contains("label_issue"), "label_issue must never serialize into event")
        }
    }

    // 1. Real Apple Vision recovery on dim dark & dim light across realistic 1x and 2x scales:
    //    badge-pill isolation (prefix/suffix, colored & neutral, bracket/fusion elimination),
    //    faint/small single-char & mixed Han/Latin/digit names, spacing recovery, and "系统管理员" control.
    func testRealVisionBadgeFaintMixedAndSpacingRecoveryAt2xAnd1x() throws {
        let badgeRows = [
            RowSpec(label: "陈", prefixBadge: "群主", message: "Owner badge faint single char"),
            RowSpec(label: "王3", prefixBadge: "管理员", neutralBadge: true, message: "Neutral admin badge mixed"),
            RowSpec(label: "林舟 08", prefixBadge: "管理员", message: "Admin badge spaced mixed"),
            RowSpec(label: "Alex 08", prefixBadge: "群主", message: "Owner badge latin digit"),
            RowSpec(label: "白岩 2", suffixBadge: "管理员", neutralBadge: true, message: "Suffix neutral admin badge"),
            RowSpec(label: "海风一 星空 4月9日", prefixBadge: "管理员", message: "Badge long spaced han digit"),
            RowSpec(label: "林舟08", suffixBadge: "群主", message: "Suffix owner badge compact digit"),
            RowSpec(label: "系统管理员", message: "Plain nickname without badge pill"),
        ]
        let expectedBadges = ["陈", "王3", "林舟 08", "Alex 08", "白岩 2", "海风一 星空 4月9日", "林舟08", "系统管理员"]

        for (tIdx, theme) in [Theme.dimDark1E, .dimDark24, .dimLightF3, .dimLightEB].enumerated() {
            let scene = try renderGroupScene(
                title: "BADGE SUITE (16)", theme: theme, backingScale: 2.0, labelPt: 12, rows: badgeRows
            )
            let chat = try readScene(scene, title: "BADGE SUITE (16)", backingScale: 2.0, window: UInt32(8200 + tIdx))
            XCTAssertEqual(chat.messages.map(\.actor), expectedBadges, "2x_12pt badge suite theme=\(theme.name)")
            XCTAssertTrue(chat.messages.allSatisfy { $0.labelIssue == nil })
            XCTAssertTrue(chat.messages.allSatisfy { $0.learningAvatar != nil })
            try assertNoPrivateFieldsSerialized(in: chat, forbiddenRawTokens: expectedBadges)
        }

        // Realistic 1x_11pt faint/small/mixed dark & light Vision checks:
        // verifies key faint/mixed recoveries (`陈`, `王3`, `Bo`, `陈A9`) and zero weak-garbage actor leaks.
        let mixed1xRows = [
            RowSpec(label: "陈", message: "First 1x faint check"),
            RowSpec(label: "王3", message: "Second 1x faint check"),
            RowSpec(label: "Bo", message: "Third 1x faint check"),
            RowSpec(label: "林舟 08", message: "Fourth 1x faint check"),
            RowSpec(label: "陈A9", message: "Fifth 1x faint check"),
            RowSpec(label: "Alex 08", message: "Sixth 1x faint check"),
            RowSpec(label: "小K 2", message: "Seventh 1x faint check"),
        ]
        for (tIdx, theme) in [Theme.dimDark1E, .dimLightF3].enumerated() {
            let scene = try renderGroupScene(
                title: "MIXED 1X (14)", theme: theme, backingScale: 1.0, labelPt: 11, rows: mixed1xRows
            )
            let chat = try readScene(scene, title: "MIXED 1X (14)", backingScale: 1.0, window: UInt32(8220 + tIdx))
            XCTAssertEqual(chat.messages.count, 7, "theme=\(theme.name)")
            XCTAssertEqual(chat.messages[0].actor, "陈", "1x faint single Han theme=\(theme.name)")
            XCTAssertEqual(chat.messages[1].actor, "王3", "1x faint Han+digit theme=\(theme.name)")
            XCTAssertEqual(chat.messages[2].actor, "Bo", "1x faint short Latin theme=\(theme.name)")
            XCTAssertEqual(chat.messages[3].actor, "林舟 08", "1x faint mixed spaced theme=\(theme.name)")
            XCTAssertEqual(chat.messages[4].actor, "陈A9", "1x faint Han+Latin+digit theme=\(theme.name)")
            // Never accept corrupted weak 0.30 artifacts like "小小K2|" as a confirmed actor.
            for row in chat.messages {
                XCTAssertFalse(row.actor.contains("|"), "Corrupted weak cue leaked as actor: \(row.actor)")
                XCTAssertFalse(row.actor.contains("小小"), "Corrupted weak cue leaked as actor: \(row.actor)")
                XCTAssertNotNil(row.learningAvatar, "Safe 1x ordinary peer row must carry learningAvatar")
            }
            try assertNoPrivateFieldsSerialized(in: chat, forbiddenRawTokens: ["陈", "王3", "陈A9", "小K 2"])
        }
    }

    // 2. Real Apple Vision `learningAvatar` positive controls:
    //    confirmed row, clean missing label ("missing"), and safe weak/failed visual label ("weak")
    //    all carry the same geometrically verified PeerAvatar, while `.avatar` stays nil on weak/failed labels.
    func testLearningAvatarPopulatesForConfirmedMissingAndSafeWeakLabelsWhilePreservingDotAvatar() throws {
        // Frame A: Confirmed ordinary group peer rows for member 0 ("林舟 08") and member 1 ("陈")
        let confirmedScene = try renderGroupScene(
            title: "LEARN ROOM (12)", theme: .dimDark1E, backingScale: 2.0, labelPt: 12,
            rows: [
                RowSpec(label: "林舟 08", message: "Confirmed baseline message one", avatar: .distinctive(0)),
                RowSpec(label: "陈", message: "Confirmed baseline message two", avatar: .distinctive(1)),
            ]
        )
        let confirmed = try readScene(confirmedScene, title: "LEARN ROOM (12)", backingScale: 2.0, window: 8301)
        XCTAssertEqual(confirmed.messages.map(\.actor), ["林舟 08", "陈"])
        let av0 = try XCTUnwrap(confirmed.messages[0].learningAvatar)
        let av1 = try XCTUnwrap(confirmed.messages[1].learningAvatar)
        XCTAssertEqual(confirmed.messages[0].avatar, av0)
        XCTAssertEqual(confirmed.messages[1].avatar, av1)
        XCTAssertNotEqual(av0, av1)
        XCTAssertNil(confirmed.messages[0].labelIssue)
        XCTAssertNil(confirmed.messages[1].labelIssue)

        let off = try readScene(
            confirmedScene, title: "LEARN ROOM (12)", backingScale: 2.0, window: 8301,
            policyOverride: ChatAmbientPolicy(ocrCaptureAllLocalOnly: true)
        )
        XCTAssertEqual(off.messages.map(\.actor), confirmed.messages.map(\.actor))
        XCTAssertTrue(off.messages.allSatisfy { $0.learningAvatar == nil })
        XCTAssertEqual(off.messages.map(\.avatar), confirmed.messages.map(\.avatar))

        // Frame B: Same members with (0) hidden/missing label on clean canvas and
        //          (1) weak/unreadable faint ink (symbols failing OCRQuality) that fails Vision cleanly.
        let unresolvedScene = try renderGroupScene(
            title: "LEARN ROOM (12)", theme: .dimDark1E, backingScale: 2.0, labelPt: 12,
            rows: [
                RowSpec(label: nil, message: "Hidden nickname clean canvas message", avatar: .distinctive(0)),
                RowSpec(
                    label: "~~~###",
                    message: "Weak unreadable faint label message",
                    labelColor: NSColor(calibratedWhite: 0.22, alpha: 1.0),
                    avatar: .distinctive(1)
                ),
            ]
        )
        let unresolved = try readScene(unresolvedScene, title: "LEARN ROOM (12)", backingScale: 2.0, window: 8302)
        XCTAssertEqual(unresolved.messages.count, 2)
        // Row 0: clean missing label -> both .avatar (existing continuous_bubble) and .learningAvatar match av0, issue="missing"
        XCTAssertEqual(unresolved.messages[0].actor, "peer")
        XCTAssertEqual(unresolved.messages[0].avatar, av0)
        XCTAssertEqual(unresolved.messages[0].learningAvatar, av0)
        XCTAssertEqual(unresolved.messages[0].labelIssue, "missing")

        // Row 1: weak/failed visual label -> actor stays "peer", learningAvatar matches av1, issue="weak"
        XCTAssertEqual(unresolved.messages[1].actor, "peer")
        XCTAssertEqual(unresolved.messages[1].learningAvatar, av1)
        XCTAssertEqual(unresolved.messages[1].labelIssue, "weak")
        try assertNoPrivateFieldsSerialized(in: unresolved)
    }

    // 3. Exhaustive negative controls for `learningAvatar` & `labelIssue`:
    //    role-only, reserved self/我/peer, login code in label, secret in body, compact sticker media,
    //    self bubble, separate & inline quotes, attachment/URL, clipped label, edge bubble, recall,
    //    redacted tier, direct 1:1 chat, and solid/missing avatar.
    func testNegativeControlsBlockDangerousUnsafeMediaQuoteClippedSecretAndRecallRows() throws {
        // 3A. Dangerous labels & ambiguous media & quotes & self & secret & solid/missing avatar in one dark 2x scene
        let sceneA = try renderGroupScene(
            title: "SAFETY SUITE (15)", theme: .dimDark1E, backingScale: 2.0, labelPt: 12,
            rows: [
                RowSpec(label: nil, prefixBadge: "管理员", neutralBadge: true, message: "Role only admin message", avatar: .distinctive(0)),
                RowSpec(label: "self", message: "Reserved self label message", avatar: .distinctive(1)),
                RowSpec(label: "我", message: "Reserved wo label message", avatar: .distinctive(2)),
                RowSpec(label: "OTP 482961", message: "Login code in label message", avatar: .distinctive(3)),
                RowSpec(label: nil, message: "Compact sticker in label slot", stickerText: "陈", avatar: .distinctive(4)),
                RowSpec(label: "林舟 08", message: "Password = DEMO_SECRET_KEY", avatar: .distinctive(5)),
                RowSpec(label: "林舟 08", message: "Reply with separate quote pill", quoteLine: "Alice: prior note", avatar: .distinctive(6)),
                RowSpec(side: "self", label: nil, message: "Own outgoing green self message"),
                RowSpec(label: "林舟 08", message: "See report.pdf for details", avatar: .distinctive(7)),
                RowSpec(label: "林舟 08", message: "Solid flat avatar peer message", avatar: .solid),
                RowSpec(label: nil, message: "No avatar peer message", avatar: .none),
            ],
            rowPitch: 96
        )
        let chatA = try readScene(sceneA, title: "SAFETY SUITE (15)", backingScale: 2.0, window: 8401)
        func row(_ substr: String) throws -> VisibleChat.Row {
            try XCTUnwrap(chatA.messages.first { $0.body.contains(substr) }, "Missing row containing '\(substr)'")
        }

        // Role-only -> actor="peer", avatar=nil, learningAvatar=nil, labelIssue="blocked"
        let rRole = try row("Role only admin")
        XCTAssertEqual(rRole.actor, "peer")
        XCTAssertNil(rRole.avatar)
        XCTAssertNil(rRole.learningAvatar)
        XCTAssertEqual(rRole.labelIssue, "blocked")

        // Reserved "self" -> actor="peer", avatar=nil, learningAvatar=nil, labelIssue="blocked"
        let rSelfLbl = try row("Reserved self label")
        XCTAssertEqual(rSelfLbl.actor, "peer")
        XCTAssertNil(rSelfLbl.avatar)
        XCTAssertNil(rSelfLbl.learningAvatar)
        XCTAssertEqual(rSelfLbl.labelIssue, "blocked")

        // Reserved "我" -> actor="peer", avatar=nil, learningAvatar=nil, labelIssue="blocked"
        let rWoLbl = try row("Reserved wo label")
        XCTAssertEqual(rWoLbl.actor, "peer")
        XCTAssertNil(rWoLbl.avatar)
        XCTAssertNil(rWoLbl.learningAvatar)
        XCTAssertEqual(rWoLbl.labelIssue, "blocked")

        // Login code "OTP 482961" -> actor="peer", avatar=nil, learningAvatar=nil, labelIssue="blocked"
        let rOtp = try row("Login code in label")
        XCTAssertEqual(rOtp.actor, "peer")
        XCTAssertNil(rOtp.avatar)
        XCTAssertNil(rOtp.learningAvatar)
        XCTAssertEqual(rOtp.labelIssue, "blocked")
        XCTAssertFalse(String(describing: rOtp.event).contains("482961"))

        // Compact sticker "陈" in label slot -> actor="peer", learningAvatar=nil, labelIssue="layout"
        let rSticker = try row("Compact sticker in label")
        XCTAssertEqual(rSticker.actor, "peer")
        XCTAssertNil(rSticker.learningAvatar)
        XCTAssertEqual(rSticker.labelIssue, "layout")

        // Secret in message body -> resolved actor, labelIssue=nil, learningAvatar=nil
        let rSecret = try row("DEMO_SECRET_KEY")
        XCTAssertEqual(rSecret.actor, "林舟 08")
        XCTAssertNil(rSecret.learningAvatar)
        XCTAssertNil(rSecret.labelIssue)

        // Separate quote pill -> plain=false, learningAvatar=nil
        let rQuote = try row("Reply with separate quote")
        XCTAssertEqual(rQuote.actor, "林舟 08")
        XCTAssertFalse(rQuote.plain)
        XCTAssertNil(rQuote.learningAvatar)
        XCTAssertNil(rQuote.labelIssue)

        // Self green bubble -> actor="self", learningAvatar=nil, labelIssue=nil
        let rSelf = try row("Own outgoing green self")
        XCTAssertEqual(rSelf.actor, "self")
        XCTAssertNil(rSelf.learningAvatar)
        XCTAssertNil(rSelf.labelIssue)

        // Attachment (report.pdf) -> plain=false, learningAvatar=nil
        let rAttach = try row("See report.pdf")
        XCTAssertEqual(rAttach.actor, "林舟 08")
        XCTAssertFalse(rAttach.plain)
        XCTAssertNil(rAttach.learningAvatar)

        // Solid flat avatar & missing avatar -> learningAvatar=nil (never steals neighbor!)
        let rSolid = try row("Solid flat avatar")
        XCTAssertNil(rSolid.learningAvatar)
        let rNoAv = try row("No avatar peer")
        XCTAssertNil(rNoAv.learningAvatar)
        XCTAssertEqual(rNoAv.labelIssue, "missing")
        try assertNoPrivateFieldsSerialized(in: chatA, forbiddenRawTokens: ["OTP", "482961", "self", "管理员", "林舟 08"])

        // 3B. Top-clipped label AND boundary-touching edge bubble -> learningAvatar=nil
        let clippedLabelScene = try renderGroupScene(
            title: "CLIPPED SUITE (8)", theme: .dimDark1E, backingScale: 2.0, labelPt: 12,
            rows: [
                RowSpec(label: "陈晨 01", message: "Bubble under top-clipped label", labelYOffset: -12, avatar: .distinctive(0)),
                RowSpec(label: "林舟 08", message: "Normal middle positive control", avatar: .distinctive(1)),
            ],
            firstRowTop: 84,
            rowPitch: 120
        )
        let clippedChat = try readScene(clippedLabelScene, title: "CLIPPED SUITE (8)", backingScale: 2.0, window: 8402)
        XCTAssertEqual(clippedChat.messages.count, 2)
        XCTAssertEqual(clippedChat.messages[0].actor, "peer")
        XCTAssertNil(clippedChat.messages[0].learningAvatar, "Top-clipped label must block learningAvatar")
        XCTAssertEqual(clippedChat.messages[0].labelIssue, "layout")
        XCTAssertEqual(clippedChat.messages[1].actor, "林舟 08")
        XCTAssertNotNil(clippedChat.messages[1].learningAvatar)
        XCTAssertNil(clippedChat.messages[1].labelIssue)

        // Edge-touching bubble near bottom composer (touchesBoundary == true) -> learningAvatar=nil
        let edgeScene = try renderGroupScene(
            title: "EDGE SUITE (8)", theme: .dimDark1E, backingScale: 2.0, labelPt: 12,
            rows: [
                RowSpec(label: "林舟 08", message: "Bottom edge clipped bubble", avatar: .distinctive(0)),
            ],
            firstRowTop: 642,
            logicalHOverride: 840
        )
        let edgeChat = try readScene(edgeScene, title: "EDGE SUITE (8)", backingScale: 2.0, window: 8403)
        XCTAssertEqual(edgeChat.messages.count, 1)
        XCTAssertTrue(edgeChat.messages[0].touchesBoundary)
        XCTAssertNil(edgeChat.messages[0].learningAvatar, "Edge-touching bubble must not populate learningAvatar")

        // 3C. Redacted tier -> learningAvatar=nil, unresolved gets labelIssue="blocked"
        var redactedPolicy = ChatAmbientPolicy(ocrCaptureAllLocalOnly: true)
        let redSid = ChatAmbientPolicy.canonicalSessionID(for: "REDACTED SUITE")
        redactedPolicy.allowSessions = [redSid]
        redactedPolicy.sessionTiers = [redSid: "redacted"]
        let redScene = try renderGroupScene(
            title: "REDACTED SUITE (6)", theme: .dimDark1E, backingScale: 2.0, labelPt: 12,
            rows: [RowSpec(label: nil, message: "Redacted group peer message", avatar: .distinctive(0))]
        )
        let redChat = try readScene(redScene, title: "REDACTED SUITE (6)", backingScale: 2.0, window: 8404, policyOverride: redactedPolicy)
        XCTAssertEqual(redChat.messages.count, 1)
        XCTAssertNil(redChat.messages[0].learningAvatar)
        XCTAssertEqual(redChat.messages[0].labelIssue, "blocked")

        // 3D. Direct 1:1 chat -> learningAvatar=nil, labelIssue=nil
        let directScene = try renderGroupScene(
            title: "LIN ZHOU", theme: .dimDark1E, backingScale: 2.0, labelPt: 12,
            rows: [RowSpec(label: nil, message: "Direct one to one peer message", avatar: .distinctive(0))]
        )
        let directChat = try readScene(directScene, title: "LIN ZHOU", backingScale: 2.0, window: 8405)
        XCTAssertFalse(directChat.isGroup)
        XCTAssertEqual(directChat.messages[0].actor, "LIN ZHOU")
        XCTAssertNil(directChat.messages[0].learningAvatar)
        XCTAssertNil(directChat.messages[0].labelIssue)
    }

    // 4. Budget exhaustion emits closed code "budget" on overflow faint rows while keeping safe learningAvatar,
    //    and recalled rows never receive learningAvatar or labelIssue.
    func testBudgetExhaustionAndRecallDiagnostics() throws {
        // 12 rows with faint unreadable ink -> early rows spend the 16-read frame budget and return "weak",
        // later rows hit budget == 0 cleanly and report "budget" (with safe learningAvatar preserved!).
        let budgetRows = (0..<12).map { i in
            RowSpec(
                label: "~~~###",
                message: "Overflow budget test row \(i)",
                labelColor: NSColor(calibratedWhite: 0.22, alpha: 1.0),
                avatar: .distinctive(i)
            )
        }
        let scene = try renderGroupScene(
            title: "BUDGET SUITE (20)", theme: .dimDark1E, backingScale: 2.0, labelPt: 12,
            rows: budgetRows, rowPitch: 74
        )
        let chat = try readScene(scene, title: "BUDGET SUITE (20)", backingScale: 2.0, window: 8501)
        XCTAssertEqual(chat.messages.count, 12)
        let issues = chat.messages.compactMap(\.labelIssue)
        XCTAssertEqual(issues.count, 12)
        XCTAssertTrue(issues.contains("weak"), "Early unreadable faint rows should report 'weak', got \(issues)")
        XCTAssertTrue(issues.contains("budget"), "Overflow rows after budget cap should report 'budget', got \(issues)")
        for row in chat.messages where !row.touchesBoundary {
            XCTAssertEqual(row.actor, "peer")
            XCTAssertNotNil(row.learningAvatar, "Safe budget/weak non-edge peer row should retain verified learningAvatar")
        }
        try assertNoPrivateFieldsSerialized(in: chat)

        // Recalled row in deterministic group chat -> learningAvatar=nil, labelIssue=nil
        let recallChat = try XCTUnwrap(sensor.readChat(
            try renderChatFixture(["First confirmed line", "Second confirmed line"], header: "RECALL LAB", recall: true),
            paneLeft: 0.28, inputFloor: 0.2, window: 8502, windowTitle: nil, policy: policy, header: nil
        ))
        let recalledRows = recallChat.messages.filter(\.recalled)
        XCTAssertFalse(recalledRows.isEmpty)
        for r in recalledRows {
            XCTAssertNil(r.learningAvatar)
            XCTAssertNil(r.labelIssue)
        }
    }

    // 5. MixedSenderSpacing negative controls: never alters wrong letters, wrong digits,
    //    non-system font, or clipped boxes, while accurately resolving real 1x/2x mixed script spacing.
    func testMixedSenderSpacingPositiveAndNegativeControls() throws {
        func renderLabel(_ text: String, scale: CGFloat, pt: CGFloat, fontOverride: NSFont? = nil,
                         dimSuffix: String = "", joined: Bool = false,
                         primary: NSColor = Theme.dimDark1E.labelText, offset: CGFloat = 0) throws -> (Sensor.RGBABuffer, CGRect) {
            let font = fontOverride ?? NSFont.systemFont(ofSize: pt, weight: .regular)
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: primary]
            let sz = ((text + dimSuffix) as NSString).size(withAttributes: attrs)
            let lw = max(180, ceil(sz.width) + 64), lh = max(80, ceil(sz.height) + 48)
            let ctx = try XCTUnwrap(CGContext(
                data: nil, width: Int(lw * scale), height: Int(lh * scale), bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            ctx.setFillColor(red: Theme.dimDark1E.canvas.r, green: Theme.dimDark1E.canvas.g, blue: Theme.dimDark1E.canvas.b, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: lw * scale, height: lh * scale))
            ctx.scaleBy(x: scale, y: scale)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            let origin = NSPoint(x: 32 + offset, y: 24)
            let faint = NSColor(calibratedWhite: 0.175, alpha: 1)
            if joined {
                let line = NSMutableAttributedString(string: text + dimSuffix, attributes: attrs)
                line.addAttribute(.foregroundColor, value: faint,
                                  range: NSRange(location: text.utf16.count, length: dimSuffix.utf16.count))
                line.draw(at: origin)
            } else {
                (text as NSString).draw(at: origin, withAttributes: attrs)
                if !dimSuffix.isEmpty {
                    var dim = attrs
                    dim[.foregroundColor] = faint
                    let split = origin.x + (text as NSString).size(withAttributes: attrs).width
                    (dimSuffix as NSString).draw(at: NSPoint(x: split, y: 24), withAttributes: dim)
                }
            }
            NSGraphicsContext.restoreGraphicsState()
            let img = try XCTUnwrap(ctx.makeImage())
            let buf = try XCTUnwrap(Sensor.RGBABuffer(cgImage: img))
            let box = CGRect(x: origin.x / lw, y: 24 / lh, width: sz.width / lw, height: sz.height / lh)
            return (buf, box)
        }

        // Contrast changes must not turn the same nickname into a new actor.
        for (name, digits) in [("白岩", "2"), ("林舟", "08")] {
            for space in ["", " "] {
                let expected = name + space + digits
                let alternative = name + (space.isEmpty ? " " : "") + digits
                let (buf, box) = try renderLabel(name, scale: 2, pt: 12, dimSuffix: space + digits)
                XCTAssertEqual(Sensor.MixedSenderSpacing.confirm(alternative, at: box, in: buf), expected)
                XCTAssertEqual(Sensor.MixedSenderSpacing.confirm(expected, at: box, in: buf), expected)
                XCTAssertEqual(Sensor.MixedSenderSpacing.confirm("异名9", at: box, in: buf), "异名9")
            }
        }

        // Much brighter main text, with the faint tail drawn by either
        // text API. Both readings must settle on the same exact spelling.
        let dimCases: [(String, String, CGFloat, CGFloat, CGFloat)] = [
            ("团队成员", "1", 11, 2, 0), ("星空", "12", 14, 2, 0),
            ("米粒", "07", 14, 1, 0), ("夏日", "6", 13, 1, 0.5),
        ]
        for (name, digits, pt, scale, offset) in dimCases {
            for joined in [false, true] {
                for space in ["", " "] {
                    let (buf, box) = try renderLabel(name, scale: scale, pt: pt, dimSuffix: space + digits,
                                                     joined: joined, primary: NSColor(calibratedWhite: 0.50, alpha: 1),
                                                     offset: offset)
                    let expected = name + space + digits
                    let alternative = name + (space.isEmpty ? " " : "") + digits
                    XCTAssertEqual(Sensor.MixedSenderSpacing.confirm(alternative, at: box, in: buf), expected)
                    XCTAssertEqual(Sensor.MixedSenderSpacing.confirm(expected, at: box, in: buf), expected)
                    XCTAssertEqual(Sensor.MixedSenderSpacing.confirm("异名9", at: box, in: buf), "异名9")
                }
            }
        }

        // Positive controls at 1x and 2x
        for (scale, pt) in [(CGFloat(1.0), CGFloat(11)), (CGFloat(2.0), CGFloat(12))] {
            let (buf1, box1) = try renderLabel("小K 2", scale: scale, pt: pt)
            XCTAssertEqual(Sensor.MixedSenderSpacing.confirm("小K2", at: box1, in: buf1), "小K 2")
            XCTAssertEqual(Sensor.MixedSenderSpacing.confirm("小K 2", at: box1, in: buf1), "小K 2")

            let (buf2, box2) = try renderLabel("Alex 08", scale: scale, pt: pt)
            XCTAssertEqual(Sensor.MixedSenderSpacing.confirm("Alex08", at: box2, in: buf2), "Alex 08")
            XCTAssertEqual(Sensor.MixedSenderSpacing.confirm("Alex 08", at: box2, in: buf2), "Alex 08")

            let (buf3, box3) = try renderLabel("林舟08", scale: scale, pt: pt)
            XCTAssertEqual(Sensor.MixedSenderSpacing.confirm("林舟 08", at: box3, in: buf3), "林舟08")

            // An implausible reading-to-ink scale must not construct an
            // inverted font range, or correct an unrelated short nickname.
            let unfit = "AlpineCloud082031"
            XCTAssertEqual(Sensor.MixedSenderSpacing.confirm(unfit, at: box1, in: buf1), unfit)
            XCTAssertEqual(Sensor.MixedSenderSpacing.confirm("A3", at: box2, in: buf2), "A3")
            // Negative controls: wrong digit, wrong letter, clipped box, non-system font -> NEVER mutate!
            XCTAssertEqual(Sensor.MixedSenderSpacing.confirm("Alex09", at: box2, in: buf2), "Alex09")
            XCTAssertEqual(Sensor.MixedSenderSpacing.confirm("Blex08", at: box2, in: buf2), "Blex08")
            XCTAssertEqual(Sensor.MixedSenderSpacing.confirm("Alex08", at: box2.insetBy(dx: box2.width * 0.25, dy: 0), in: buf2), "Alex08")
            if let mono = NSFont(name: "Courier", size: pt) {
                let (mBuf, mBox) = try renderLabel("Alex 08", scale: scale, pt: pt, fontOverride: mono)
                XCTAssertEqual(Sensor.MixedSenderSpacing.confirm("Alex08", at: mBox, in: mBuf), "Alex08")
            }
        }
    }
}
