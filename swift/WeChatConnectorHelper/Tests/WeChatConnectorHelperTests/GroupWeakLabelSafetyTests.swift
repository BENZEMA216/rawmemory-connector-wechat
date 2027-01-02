import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import WeChatConnectorHelper

/// Scoped regression tests for 0.4.16 Swift nickname OCR safety:
/// 1. Extra-gap `weakBox` proof requires actual left-aligned horizontal ink inside `hint`
///    while preserving genuine wide-gap Retina recovery (e.g. `testTwoFaint`).
/// 2. Colon-formatted OTP/sensitive labels, unsafe/restricted weak & strong hints
///    (including unclaimed suffix with role badge and budget exhaustion), and `!plausibleLabel`
///    canvas lines above peer bubbles never enable `learningAvatar`, `.avatar`, or false actors,
///    without falsely rejecting known valid nicknames.
/// Synthetic isolated fixtures only; zero real user data, zero network, zero GUI.
final class GroupWeakLabelSafetyTests: XCTestCase {
    private typealias Sensor = NativeWeChatOCRSensor
    private typealias Item = Sensor.ObsItem

    private let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("group-weak-label-safety-" + UUID().uuidString)
    private lazy var engine = EngineManager(dataDir: root, baseURL: URL(string: "http://127.0.0.1:1")!)
    private lazy var sensor = Sensor(engine: engine, isPaused: { false }, onCaptureSummary: { _, _ in })
    private var policyOn = ChatAmbientPolicy(ocrCaptureAllLocalOnly: true, groupRecallEnabled: true)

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
        let sidebar, divider, canvas, headerBg, peerBubble: RGB
        let headerText, peerText, labelText: NSColor
        let ownerFill, adminFill, neutralFill: RGB

        static let dark = Theme(
            name: "dark",
            sidebar: .hex(29, 29, 29), divider: .hex(44, 44, 44), canvas: .hex(30, 30, 30),
            headerBg: .hex(30, 30, 30), peerBubble: .hex(46, 46, 46),
            headerText: .white, peerText: .white,
            labelText: NSColor(calibratedWhite: 0.34, alpha: 1.0),
            ownerFill: .hex(214, 152, 48), adminFill: .hex(52, 156, 98), neutralFill: .hex(58, 58, 58)
        )

        static let light = Theme(
            name: "light",
            sidebar: .hex(247, 247, 247), divider: .hex(229, 229, 229), canvas: .hex(243, 243, 243),
            headerBg: .hex(243, 243, 243), peerBubble: .hex(255, 255, 255),
            headerText: .black, peerText: .black,
            labelText: NSColor(calibratedWhite: 0.70, alpha: 1.0),
            ownerFill: .hex(235, 165, 55), adminFill: .hex(62, 181, 117), neutralFill: .hex(216, 216, 216)
        )
    }

    private struct Row {
        var prefixPill: String? = nil
        var suffixPill: String? = nil
        var pillFill: RGB? = nil
        var pillTextColor: NSColor? = nil
        var label: String? = nil
        var labelColor: NSColor? = nil
        var labelOffsetXPt: CGFloat = 0
        var suffixText: String? = nil
        var suffixColor: NSColor? = nil
        var message: String
        var bubbleW: CGFloat = 360
        var avatarIdx: Int = 0
        var gapPt: CGFloat = 5
    }

    private func renderScene(
        title: String,
        theme: Theme,
        scale: CGFloat = 2.0,
        labelPt: CGFloat = 12,
        bubblePt: CGFloat = 14,
        rows: [Row],
        rowPitch: CGFloat = 86
    ) throws -> (image: CGImage, headerH: CGFloat, composerH: CGFloat) {
        let logicalW: CGFloat = 1200
        let headerH: CGFloat = 76
        let composerH: CGFloat = 150
        let firstRowTop: CGFloat = 104
        let logicalH = max(840, firstRowTop + CGFloat(rows.count) * rowPitch + composerH + 60)
        let sideW: CGFloat = 320
        let pixW = Int(round(logicalW * scale))
        let pixH = Int(round(logicalH * scale))

        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: pixW, height: pixH, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.scaleBy(x: scale, y: scale)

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
        let bubbleH: CGFloat = max(32, bubblePt + 18)

        let darkPal: [RGB] = [.hex(42, 92, 178), .hex(158, 56, 66), .hex(44, 134, 88), .hex(112, 58, 158)]
        let brightPal: [RGB] = [.hex(238, 194, 62), .hex(198, 238, 142), .hex(118, 222, 214), .hex(244, 184, 128)]

        for (i, row) in rows.enumerated() {
            let baseTop = firstRowTop + CGFloat(i) * rowPitch
            let bubbleTop = baseTop + labelPt + row.gapPt
            let labelTop = baseTop

            let ay = logicalH - baseTop - avatarSize
            let c1 = darkPal[row.avatarIdx % darkPal.count]
            let c2 = brightPal[(row.avatarIdx * 3 + 1) % brightPal.count]
            ctx.setFillColor(red: c1.r, green: c1.g, blue: c1.b, alpha: 1)
            ctx.fill(CGRect(x: avatarX, y: ay, width: avatarSize, height: avatarSize))
            ctx.setFillColor(red: c2.r, green: c2.g, blue: c2.b, alpha: 1)
            let half = avatarSize / 2
            ctx.fill(CGRect(x: avatarX, y: ay, width: half, height: half))
            ctx.fill(CGRect(x: avatarX + half, y: ay + half, width: half, height: half))

            let by = logicalH - bubbleTop - bubbleH
            ctx.setFillColor(red: theme.peerBubble.r, green: theme.peerBubble.g, blue: theme.peerBubble.b, alpha: 1)
            let path = CGPath(roundedRect: CGRect(x: colX, y: by, width: row.bubbleW, height: bubbleH),
                              cornerWidth: 5, cornerHeight: 5, transform: nil)
            ctx.addPath(path)
            ctx.fillPath()

            var cursorX = colX + row.labelOffsetXPt
            let badgeFont = NSFont.systemFont(ofSize: max(9, labelPt - 1), weight: .medium)
            let nameFont = NSFont.systemFont(ofSize: labelPt, weight: .regular)
            if let pre = row.prefixPill {
                let pFill = row.pillFill ?? (pre == "群主" ? theme.ownerFill : theme.adminFill)
                let bw = (pre as NSString).size(withAttributes: [.font: badgeFont]).width + 8
                let bh = labelPt + 4
                ctx.setFillColor(red: pFill.r, green: pFill.g, blue: pFill.b, alpha: 1)
                let bp = CGPath(roundedRect: CGRect(x: cursorX, y: logicalH - labelTop - bh, width: bw, height: bh),
                                cornerWidth: 3, cornerHeight: 3, transform: nil)
                ctx.addPath(bp)
                ctx.fillPath()
                cursorX += bw + 6
            }
            if let lbl = row.label, !lbl.isEmpty {
                cursorX += (lbl as NSString).size(withAttributes: [.font: nameFont]).width
            }
            if let sufTxt = row.suffixText, !sufTxt.isEmpty {
                cursorX += (sufTxt as NSString).size(withAttributes: [.font: nameFont]).width
            }
            if let suf = row.suffixPill {
                let pFill = row.pillFill ?? theme.neutralFill
                let bw = (suf as NSString).size(withAttributes: [.font: badgeFont]).width + 8
                let bh = labelPt + 4
                ctx.setFillColor(red: pFill.r, green: pFill.g, blue: pFill.b, alpha: 1)
                let bp = CGPath(roundedRect: CGRect(x: cursorX + 6, y: logicalH - labelTop - bh, width: bw, height: bh),
                                cornerWidth: 3, cornerHeight: 3, transform: nil)
                ctx.addPath(bp)
                ctx.fillPath()
            }
        }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        for (i, row) in rows.enumerated() {
            let baseTop = firstRowTop + CGFloat(i) * rowPitch
            let bubbleTop = baseTop + labelPt + row.gapPt
            let labelTop = baseTop
            var cursorX = colX + row.labelOffsetXPt
            let badgeFont = NSFont.systemFont(ofSize: max(9, labelPt - 1), weight: .medium)
            let nameFont = NSFont.systemFont(ofSize: labelPt, weight: .regular)
            let defaultPillText: NSColor = theme.name == "light" ? .darkGray : .white
            let pTextColor = row.pillTextColor ?? (row.pillFill == nil ? .white : defaultPillText)

            if let pre = row.prefixPill {
                let attrs: [NSAttributedString.Key: Any] = [.font: badgeFont, .foregroundColor: pTextColor]
                let bw = (pre as NSString).size(withAttributes: attrs).width + 8
                (pre as NSString).draw(at: NSPoint(x: cursorX + 4, y: logicalH - labelTop - labelPt - 2), withAttributes: attrs)
                cursorX += bw + 6
            }
            if let lbl = row.label, !lbl.isEmpty {
                let attrs: [NSAttributedString.Key: Any] = [.font: nameFont, .foregroundColor: row.labelColor ?? theme.labelText]
                (lbl as NSString).draw(at: NSPoint(x: cursorX, y: logicalH - labelTop - labelPt - 2), withAttributes: attrs)
                cursorX += (lbl as NSString).size(withAttributes: attrs).width
            }
            if let sufTxt = row.suffixText, !sufTxt.isEmpty {
                let attrs: [NSAttributedString.Key: Any] = [.font: nameFont, .foregroundColor: row.suffixColor ?? theme.labelText]
                (sufTxt as NSString).draw(at: NSPoint(x: cursorX, y: logicalH - labelTop - labelPt - 2), withAttributes: attrs)
                cursorX += (sufTxt as NSString).size(withAttributes: attrs).width
            }
            if let suf = row.suffixPill {
                let attrs: [NSAttributedString.Key: Any] = [.font: badgeFont, .foregroundColor: pTextColor]
                (suf as NSString).draw(at: NSPoint(x: cursorX + 10, y: logicalH - labelTop - labelPt - 2), withAttributes: attrs)
            }

            (row.message as NSString).draw(
                at: NSPoint(x: colX + 10, y: logicalH - bubbleTop - bubbleH + 7),
                withAttributes: [.font: NSFont.systemFont(ofSize: bubblePt), .foregroundColor: theme.peerText]
            )
        }
        NSGraphicsContext.restoreGraphicsState()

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
        _ scene: (image: CGImage, headerH: CGFloat, composerH: CGFloat),
        title: String,
        scale: CGFloat = 2.0,
        window: UInt32,
        policy: ChatAmbientPolicy? = nil
    ) throws -> VisibleChat {
        let pane = sensor.detectPaneLeft(cgImage: scene.image, hasSidebar: true)
        let floor = sensor.inputBoundary(cgImage: scene.image, paneLeft: pane)
        let bodyTop = 1.0 - Double((scene.headerH + 2) * scale) / Double(scene.image.height)
        let hdr = Sensor.ChatHeader(label: title, bodyTop: bodyTop, evidence: .direct)
        return try XCTUnwrap(sensor.readChat(
            scene.image, paneLeft: pane, inputFloor: floor, window: window,
            windowTitle: nil, policy: policy ?? policyOn, header: hdr
        ))
    }

    private func assertRowBlocked(_ row: VisibleChat.Row, _ context: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(row.actor, "peer", "\(context): actor must stay peer", file: file, line: line)
        XCTAssertNil(row.avatar, "\(context): avatar must be nil", file: file, line: line)
        XCTAssertNil(row.learningAvatar, "\(context): learningAvatar must be nil", file: file, line: line)
        XCTAssertEqual(row.labelIssue, "blocked", "\(context): labelIssue must be blocked", file: file, line: line)
    }

    // 1. Finding 2: Extra-gap `weakBox` proof must verify actual horizontal & left-aligned ink inside `hint`,
    //    never opening the 31-44px gap for empty or shifted-ink hints, while preserving genuine wide-gap recovery.
    func testExtraGapHintRequiresHorizontalInkAndPreservesGenuineWideGap() throws {
        // 1A. Negative control: empty left-aligned hint & wide empty-padded hint over shifted canvas text at gap > normalGap
        let shiftedScene = try renderScene(
            title: "GAP PROOF NEG (10)", theme: .dark, scale: 2.0, labelPt: 14, bubblePt: 24,
            rows: [
                Row(
                    label: "旁白文本",
                    labelColor: NSColor(calibratedWhite: 0.45, alpha: 1.0),
                    labelOffsetXPt: 14, // ~28px right of bubble left edge
                    message: "Large retina shifted text bubble",
                    bubbleW: 480,
                    avatarIdx: 0,
                    gapPt: 19 // ~34-36px gap (> normalGap 30, <= 44)
                )
            ],
            rowPitch: 150
        )
        let pane = sensor.detectPaneLeft(cgImage: shiftedScene.image, hasSidebar: true)
        let floor = sensor.inputBoundary(cgImage: shiftedScene.image, paneLeft: pane)
        let bodyTop = 1.0 - Double((shiftedScene.headerH + 2) * 2.0) / Double(shiftedScene.image.height)
        let area = CGRect(x: pane, y: floor, width: 1.0 - pane, height: bodyTop - floor)
        let (obs, rgbaOpt) = try sensor.runVisionOCRWithBuffer(on: shiftedScene.image, probeGreen: true, region: area)
        let rgba = try XCTUnwrap(rgbaOpt)
        let bub = try XCTUnwrap(obs.first { $0.text.contains("Large retina") })
        let lbl = try XCTUnwrap(obs.first { $0.text.contains("旁白") })
        let bubBox = CGRect(x: bub.x, y: bub.y, width: bub.w, height: bub.h)
        let lblBox = CGRect(x: lbl.x, y: lbl.y, width: lbl.w, height: lbl.h)
        guard case .peerBubble(let fill) = Sensor.classifyLineSurface(box: bubBox, isGreen: false, rgba: rgba),
              let edges = Sensor.tracePeerBubbleEdges(box: bubBox, fillLuma: fill, paneLeft: pane, rgba: rgba),
              let lblPx = Sensor.localPixelBounds(for: lblBox, in: rgba)
        else { return XCTFail("Failed to locate shifted large Retina bubble geometry") }

        XCTAssertGreaterThan(edges.topY - lblPx.bottom, 30, "Fixture must exercise extra gap > 30px")
        XCTAssertGreaterThan(lblPx.left - edges.leftX, max(8, edges.textHeight / 2), "Shifted text must sit right of left-align tolerance")

        let outDx = Double(rgba.area.width) / Double(rgba.width)
        let outDy = Double(rgba.area.height) / Double(rgba.height)

        // Control: no weakBox -> .blank
        XCTAssertEqual(
            Sensor.probeSenderLabelBandAbovePeerBubble(
                bubbleBox: bubBox, bubbleFillLuma: fill, paneLeft: pane,
                upperObstacleBox: nil, upperObstacleSurface: nil, avatarRightPx: nil, weakBox: nil, rgba: rgba
            ),
            .blank
        )

        // Empty left-aligned weakBox (14px wide, zero ink inside) -> must stay .blank and NEVER recover "旁白文本"
        let emptyWeakBox = CGRect(
            x: Double(rgba.area.minX) + Double(edges.leftX) * outDx,
            y: Double(rgba.area.maxY) - Double(lblPx.bottom) * outDy,
            width: 14.0 * outDx,
            height: Double(lblPx.bottom - lblPx.top) * outDy
        )
        XCTAssertEqual(
            Sensor.probeSenderLabelBandAbovePeerBubble(
                bubbleBox: bubBox, bubbleFillLuma: fill, paneLeft: pane,
                upperObstacleBox: nil, upperObstacleSurface: nil, avatarRightPx: nil, weakBox: emptyWeakBox, rgba: rgba
            ),
            .blank,
            "Empty weakBox with zero horizontal ink must not widen extra gap"
        )
        var budget = 16
        var sp = Sensor.ChatLineSpelling()
        XCTAssertEqual(
            sensor.diagnoseSenderLabelAboveBubble(
                bubbleBox: bubBox, bubbleFillLuma: fill, paneLeft: pane, paneWidth: 1.0 - pane,
                upperObstacleBox: nil, upperObstacleSurface: nil, avatarRightPx: nil,
                weakBox: emptyWeakBox, in: rgba, budget: &budget, spellingChecks: &sp
            ),
            .missing
        )

        // Wide empty-padded weakBox starting at edges.leftX and covering shifted text on the right -> must stay .blank
        let widePaddedWeakBox = CGRect(
            x: Double(rgba.area.minX) + Double(edges.leftX) * outDx,
            y: Double(rgba.area.maxY) - Double(lblPx.bottom) * outDy,
            width: Double(lblPx.right - edges.leftX + 2) * outDx,
            height: Double(lblPx.bottom - lblPx.top) * outDy
        )
        XCTAssertEqual(
            Sensor.probeSenderLabelBandAbovePeerBubble(
                bubbleBox: bubBox, bubbleFillLuma: fill, paneLeft: pane,
                upperObstacleBox: nil, upperObstacleSurface: nil, avatarRightPx: nil, weakBox: widePaddedWeakBox, rgba: rgba
            ),
            .blank,
            "Empty-padded weakBox whose actual ink is shifted right must not widen extra gap"
        )

        // 1B. Positive control: genuine left-aligned wide-gap Retina label ("风筝") at gap > 30px
        let genuineScene = try renderScene(
            title: "GAP PROOF POS (10)", theme: .dark, scale: 2.0, labelPt: 14, bubblePt: 24,
            rows: [
                Row(
                    label: "风筝",
                    labelColor: NSColor(calibratedWhite: 0.45, alpha: 1.0),
                    labelOffsetXPt: 0,
                    message: "Large retina genuine wide gap bubble",
                    bubbleW: 480,
                    avatarIdx: 1,
                    gapPt: 19
                )
            ],
            rowPitch: 150
        )
        let gPane = sensor.detectPaneLeft(cgImage: genuineScene.image, hasSidebar: true)
        let gFloor = sensor.inputBoundary(cgImage: genuineScene.image, paneLeft: gPane)
        let gTop = 1.0 - Double((genuineScene.headerH + 2) * 2.0) / Double(genuineScene.image.height)
        let gArea = CGRect(x: gPane, y: gFloor, width: 1.0 - gPane, height: gTop - gFloor)
        let (gObs, gRgbaOpt) = try sensor.runVisionOCRWithBuffer(on: genuineScene.image, probeGreen: true, region: gArea)
        let gRgba = try XCTUnwrap(gRgbaOpt)
        let gBub = try XCTUnwrap(gObs.first { $0.text.contains("genuine wide gap") })
        let gLbl = try XCTUnwrap(gObs.first { $0.text.contains("风筝") })
        let gBubBox = CGRect(x: gBub.x, y: gBub.y, width: gBub.w, height: gBub.h)
        let gLblBox = CGRect(x: gLbl.x, y: gLbl.y, width: gLbl.w, height: gLbl.h)
        guard case .peerBubble(let gFill) = Sensor.classifyLineSurface(box: gBubBox, isGreen: false, rgba: gRgba) else {
            return XCTFail("Failed to classify genuine wide gap bubble")
        }
        XCTAssertEqual(
            Sensor.probeSenderLabelBandAbovePeerBubble(
                bubbleBox: gBubBox, bubbleFillLuma: gFill, paneLeft: gPane,
                upperObstacleBox: nil, upperObstacleSurface: nil, avatarRightPx: nil, weakBox: nil, rgba: gRgba
            ),
            .blank,
            "Without a weak hint, the normal 30px cap must remain intact"
        )
        var gBudget = 16
        var gSp = Sensor.ChatLineSpelling()
        XCTAssertEqual(
            sensor.diagnoseSenderLabelAboveBubble(
                bubbleBox: gBubBox, bubbleFillLuma: gFill, paneLeft: gPane, paneWidth: 1.0 - gPane,
                upperObstacleBox: nil, upperObstacleSurface: nil, avatarRightPx: nil,
                weakBox: gLblBox, in: gRgba, budget: &gBudget, spellingChecks: &gSp
            ),
            .recovered("风筝"),
            "Genuine left-aligned wide-gap label with verified ink inside weakBox must still recover"
        )
    }

    // 2. Finding 3: Colon-formatted OTP & sensitive labels (normal contrast and faint under budget exhaustion)
    //    must block learningAvatar, avatar, and false actor, and never emit as spurious message bubbles.
    func testColonOTPAndSensitiveLabelsBlockLearningAvatarAvatarAndSpuriousBubbles() throws {
        // 2A. Normal-contrast dark & light scenes with colon OTP / full-width colon / password / verification code + valid controls
        let normalRows: [Row] = [
            Row(label: "OTP: 482961", message: "Peer under standard colon OTP", avatarIdx: 0),
            Row(label: "OTP：482961", message: "Peer under fullwidth colon OTP", avatarIdx: 1),
            Row(label: "密码: 123456", message: "Peer under colon password", avatarIdx: 2),
            Row(label: "验证码: 882910", message: "Peer under colon verification code", avatarIdx: 3),
            Row(label: "林舟 08", message: "Valid control Lin Zhou", avatarIdx: 0),
            Row(label: "系统管理员", message: "Valid control plain admin name", avatarIdx: 1),
        ]
        for (idx, theme) in [Theme.dark, Theme.light].enumerated() {
            let scene = try renderScene(title: "COLON OTP SUITE (12)", theme: theme, rows: normalRows)
            let chat = try readScene(scene, title: "COLON OTP SUITE (12)", window: UInt32(9500 + idx))
            XCTAssertEqual(chat.messages.count, normalRows.count, "No sensitive canvas label may leak as a message bubble (\(theme.name))")
            for msg in ["standard colon OTP", "fullwidth colon OTP", "colon password", "colon verification code"] {
                let r = try XCTUnwrap(chat.messages.first { $0.body.contains(msg) }, "Missing row \(msg)")
                assertRowBlocked(r, "\(theme.name) \(msg)")
            }
            let rValid1 = try XCTUnwrap(chat.messages.first { $0.body.contains("Valid control Lin Zhou") })
            XCTAssertEqual(rValid1.actor, "林舟 08", theme.name)
            XCTAssertNotNil(rValid1.learningAvatar, theme.name)
            XCTAssertNil(rValid1.labelIssue, theme.name)
            let rValid2 = try XCTUnwrap(chat.messages.first { $0.body.contains("Valid control plain admin name") })
            XCTAssertEqual(rValid2.actor, "系统管理员", theme.name)
            XCTAssertNotNil(rValid2.learningAvatar, theme.name)
            XCTAssertNil(rValid2.labelIssue, theme.name)
            for row in chat.messages {
                let data = try JSONSerialization.data(withJSONObject: row.event, options: [])
                let json = try XCTUnwrap(String(data: data, encoding: .utf8))
                XCTAssertFalse(json.contains("482961"))
                XCTAssertFalse(json.contains("123456"))
                XCTAssertFalse(json.contains("882910"))
            }
        }

        // 2B. Faint colon OTP & faint colon password AFTER budget-exhausting rows -> still blocked (never missing/budget/weak with learningAvatar)
        var faintRows: [Row] = (0..<8).map { i in
            Row(
                label: "~~~###",
                labelColor: NSColor(calibratedWhite: 0.20, alpha: 1.0),
                message: "Budget burner row \(i)",
                avatarIdx: i % 4
            )
        }
        faintRows.append(Row(
            label: "OTP: 482961",
            labelColor: NSColor(calibratedWhite: 0.22, alpha: 1.0),
            message: "Target under faint colon OTP after budget",
            avatarIdx: 1
        ))
        faintRows.append(Row(
            label: "密码: 123456",
            labelColor: NSColor(calibratedWhite: 0.22, alpha: 1.0),
            message: "Target under faint colon password after budget",
            avatarIdx: 2
        ))
        let faintScene = try renderScene(title: "FAINT COLON BUDGET (16)", theme: .dark, rows: faintRows, rowPitch: 74)
        let faintChat = try readScene(faintScene, title: "FAINT COLON BUDGET (16)", window: 9510)
        for msg in ["faint colon OTP", "faint colon password"] {
            let r = try XCTUnwrap(faintChat.messages.first { $0.body.contains(msg) })
            assertRowBlocked(r, msg)
        }
    }

    // 3. Finding 3: Unsafe/restricted weak & strong hints including unclaimed suffix with role badge
    //    and budget exhaustion must block learningAvatar, avatar, and false actor, while valid nicknames recover cleanly.
    func testUnsafeHintsUnclaimedSuffixRoleBadgeAndBudgetExhaustion() throws {
        // 3A. Budget-exhausted scene with unsafe hints & unclaimed suffix + role badge
        var rows: [Row] = (0..<8).map { i in
            Row(
                label: "~~~###",
                labelColor: NSColor(calibratedWhite: 0.20, alpha: 1.0),
                message: "Burner row \(i)",
                avatarIdx: i % 4
            )
        }
        // Reserved "self" + unreadable neutral unclaimed suffix ink ("   ###") under budget exhaustion
        rows.append(Row(
            label: "self",
            labelColor: NSColor(calibratedWhite: 0.36, alpha: 1.0),
            suffixText: "   ###",
            suffixColor: NSColor(calibratedWhite: 0.25, alpha: 1.0),
            message: "Budget exhausted self with unclaimed suffix",
            avatarIdx: 0
        ))
        // Reserved "我" + neutral suffix role badge [管理员] under budget exhaustion
        rows.append(Row(
            suffixPill: "管理员",
            pillFill: Theme.dark.neutralFill,
            label: "我",
            labelColor: NSColor(calibratedWhite: 0.36, alpha: 1.0),
            message: "Budget exhausted wo with suffix admin pill",
            avatarIdx: 1
        ))
        // Role badge [管理员] + reserved "self" (faint pill text so pass-1 drops pill text and sees "self" beside pill)
        rows.append(Row(
            prefixPill: "管理员",
            pillFill: Theme.dark.neutralFill,
            pillTextColor: NSColor(calibratedWhite: 0.30, alpha: 1.0),
            label: "self",
            labelColor: NSColor(calibratedWhite: 0.42, alpha: 1.0),
            message: "Budget exhausted admin pill plus self",
            avatarIdx: 2
        ))
        // Role badge [管理员] + name + unreadable neutral unclaimed suffix ink ("   ###") under budget exhaustion
        rows.append(Row(
            prefixPill: "管理员",
            pillFill: Theme.dark.adminFill,
            label: "林舟",
            labelColor: NSColor(calibratedWhite: 0.36, alpha: 1.0),
            suffixText: "   ###",
            suffixColor: NSColor(calibratedWhite: 0.25, alpha: 1.0),
            message: "Budget exhausted admin badge with unclaimed suffix",
            avatarIdx: 3
        ))
        // Standalone role badge [管理员] + faint unreadable ink under budget exhaustion
        rows.append(Row(
            prefixPill: "管理员",
            pillFill: Theme.dark.adminFill,
            label: "~~~###",
            labelColor: NSColor(calibratedWhite: 0.21, alpha: 1.0),
            message: "Budget exhausted standalone admin with faint ink",
            avatarIdx: 0
        ))

        let scene = try renderScene(title: "UNSAFE BUDGET SUITE (18)", theme: .dark, rows: rows, rowPitch: 74)
        let chat = try readScene(scene, title: "UNSAFE BUDGET SUITE (18)", window: 9520)
        for msg in [
            "self with unclaimed suffix",
            "wo with suffix admin pill",
            "admin pill plus self",
            "admin badge with unclaimed suffix",
            "standalone admin with faint ink",
        ] {
            let r = try XCTUnwrap(chat.messages.first { $0.body.contains(msg) }, "Missing row '\(msg)'")
            assertRowBlocked(r, msg)
        }

        // 3B. Non-exhausted positive controls: valid nicknames with unclaimed suffix / role badge still recover cleanly
        let posRows: [Row] = [
            Row(
                label: "我",
                labelColor: NSColor(calibratedWhite: 0.44, alpha: 1.0),
                suffixText: "们的猫",
                suffixColor: NSColor(calibratedWhite: 0.23, alpha: 1.0),
                message: "Valid nickname starting with wo",
                avatarIdx: 0
            ),
            Row(
                prefixPill: "管理员",
                pillFill: Theme.dark.adminFill,
                label: "林舟",
                labelColor: NSColor(calibratedWhite: 0.44, alpha: 1.0),
                suffixText: " 08",
                suffixColor: NSColor(calibratedWhite: 0.23, alpha: 1.0),
                message: "Valid admin badge with faint right digit",
                avatarIdx: 1
            ),
            Row(
                label: "群主小助手",
                message: "Valid plain role-substring nickname",
                avatarIdx: 2
            ),
            Row(
                prefixPill: "群主",
                pillFill: Theme.dark.ownerFill,
                label: "self",
                labelColor: NSColor(calibratedWhite: 0.44, alpha: 1.0),
                message: "Owner badge plus reserved self stays blocked",
                avatarIdx: 3
            ),
        ]
        let posScene = try renderScene(title: "POSITIVE CONTROLS (12)", theme: .dark, rows: posRows)
        let posChat = try readScene(posScene, title: "POSITIVE CONTROLS (12)", window: 9521)
        XCTAssertEqual(posChat.messages.count, 4)
        XCTAssertEqual(posChat.messages[0].actor, "我们的猫")
        XCTAssertNotNil(posChat.messages[0].learningAvatar)
        XCTAssertNil(posChat.messages[0].labelIssue)

        XCTAssertEqual(posChat.messages[1].actor, "林舟 08")
        XCTAssertNotNil(posChat.messages[1].learningAvatar)
        XCTAssertNil(posChat.messages[1].labelIssue)

        XCTAssertEqual(posChat.messages[2].actor, "群主小助手")
        XCTAssertNotNil(posChat.messages[2].learningAvatar)
        XCTAssertNil(posChat.messages[2].labelIssue)

        assertRowBlocked(posChat.messages[3], "Owner badge plus reserved self")
    }

    // 4. Finding 3: Non-plausible (`!plausibleLabel`) strong and weak canvas lines above peer bubbles
    //    must block learningAvatar, avatar, and false actor (including under budget exhaustion),
    //    and never pass as `weakBox` or emit as spurious message bubbles.
    func testNonPlausibleCanvasLabelsBlockLearningAvatarAndAvatar() throws {
        // 4A. Strong !plausibleLabel canvas lines above peer bubbles
        let strongRows: [Row] = [
            Row(label: "https://example.invalid/doc", message: "Peer under URL on canvas", avatarIdx: 0),
            Row(label: "@所有人", message: "Peer under at-all mention", avatarIdx: 1),
            Row(label: "[VIP]", message: "Peer under bracketed marker", avatarIdx: 2),
            Row(label: "Alice: prior quoted note", message: "Peer under colon quote line", avatarIdx: 3),
            Row(label: "陈", message: "Valid short control Chen", avatarIdx: 0),
        ]
        let strongScene = try renderScene(title: "NON PLAUSIBLE STRONG (12)", theme: .dark, rows: strongRows)
        let strongChat = try readScene(strongScene, title: "NON PLAUSIBLE STRONG (12)", window: 9530)
        XCTAssertEqual(strongChat.messages.count, strongRows.count, "No !plausibleLabel canvas line may leak as a message bubble")
        for msg in ["URL on canvas", "at-all mention", "bracketed marker", "colon quote line"] {
            let r = try XCTUnwrap(strongChat.messages.first { $0.body.contains(msg) }, "Missing row '\(msg)'")
            assertRowBlocked(r, msg)
        }
        let rChen = try XCTUnwrap(strongChat.messages.first { $0.body.contains("Valid short control Chen") })
        XCTAssertEqual(rChen.actor, "陈")
        XCTAssertNotNil(rChen.learningAvatar)
        XCTAssertNil(rChen.labelIssue)

        // 4B. Faint !plausibleLabel canvas lines under budget exhaustion
        var faintRows: [Row] = (0..<8).map { i in
            Row(
                label: "~~~###",
                labelColor: NSColor(calibratedWhite: 0.20, alpha: 1.0),
                message: "Non-plausible burner \(i)",
                avatarIdx: i % 4
            )
        }
        faintRows.append(Row(
            label: "Alice: prior note",
            labelColor: NSColor(calibratedWhite: 0.22, alpha: 1.0),
            message: "Peer under faint colon quote after budget",
            avatarIdx: 1
        ))
        faintRows.append(Row(
            label: "[VIP]",
            labelColor: NSColor(calibratedWhite: 0.22, alpha: 1.0),
            message: "Peer under faint bracket marker after budget",
            avatarIdx: 2
        ))
        let faintScene = try renderScene(title: "NON PLAUSIBLE FAINT (16)", theme: .dark, rows: faintRows, rowPitch: 74)
        let faintChat = try readScene(faintScene, title: "NON PLAUSIBLE FAINT (16)", window: 9531)
        for msg in ["faint colon quote", "faint bracket marker"] {
            let r = try XCTUnwrap(faintChat.messages.first { $0.body.contains(msg) })
            assertRowBlocked(r, msg)
        }
    }
}
