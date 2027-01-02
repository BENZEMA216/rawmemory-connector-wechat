import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import WeChatConnectorHelper

/// Regression tests for Swift Findings 1 and 4 (0.4.16):
/// - Finding 1: Pill verification requires positive verified role text with proper evidence;
///   non-role or unverified pills fail closed to unsafe (`learningAvatar == nil`, no wrong actor),
///   never bypassed by `textMentionsRoleBadge` substring checks or `fullCropRect` fallthrough.
/// - Finding 4: `detectPassOneBadgePill` constrains tight avatar gutters without bleeding avatar
///   pixels into `nicknameRect`; direct `checkSenderLabel` refuses weak partial prefixes when
///   unclaimed suffix ink is present.
/// Synthetic isolated fixtures only; zero real user data, zero GUI, zero network.
final class GroupBadgeSafetyTests: XCTestCase {
    private typealias Sensor = NativeWeChatOCRSensor
    private typealias Item = Sensor.ObsItem

    private let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("wx0416-badge-safety-" + UUID().uuidString)
    private lazy var engine = EngineManager(dataDir: root, baseURL: URL(string: "http://127.0.0.1:1")!)
    private lazy var sensor = Sensor(engine: engine, isPaused: { false }, onCaptureSummary: { _, _ in })
    private var policyOn = ChatAmbientPolicy(ocrCaptureAllLocalOnly: true, groupRecallEnabled: true)
    private var policyOff = ChatAmbientPolicy(ocrCaptureAllLocalOnly: true, groupRecallEnabled: false)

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
        let ownerFill, adminFill, neutralFill, nonRoleFill: RGB
        let pillText, neutralPillText: NSColor

        static let dark = Theme(
            name: "dark",
            sidebar: .hex(29, 29, 29), divider: .hex(44, 44, 44), canvas: .hex(30, 30, 30),
            headerBg: .hex(30, 30, 30), peerBubble: .hex(46, 46, 46),
            headerText: .white, peerText: .white,
            labelText: NSColor(calibratedWhite: 0.34, alpha: 1.0),
            ownerFill: .hex(214, 152, 48), adminFill: .hex(52, 156, 98),
            neutralFill: .hex(58, 58, 58), nonRoleFill: .hex(185, 76, 62),
            pillText: .white, neutralPillText: .white
        )

        static let light = Theme(
            name: "light",
            sidebar: .hex(247, 247, 247), divider: .hex(229, 229, 229), canvas: .hex(243, 243, 243),
            headerBg: .hex(243, 243, 243), peerBubble: .hex(255, 255, 255),
            headerText: .black, peerText: .black,
            labelText: NSColor(calibratedWhite: 0.70, alpha: 1.0),
            ownerFill: .hex(235, 165, 55), adminFill: .hex(62, 181, 117),
            neutralFill: .hex(216, 216, 216), nonRoleFill: .hex(212, 84, 68),
            pillText: .white, neutralPillText: .darkGray
        )
    }

    private struct Row {
        var prefixPill: String? = nil
        var suffixPill: String? = nil
        var pillFill: RGB? = nil
        var pillTextColor: NSColor? = nil
        var label: String? = nil
        var labelColor: NSColor? = nil
        var message: String
        var bubbleW: CGFloat = 340
        var avatarIdx: Int = 0
    }

    private struct Scene {
        let image: CGImage
        let headerH: CGFloat
        let scale: CGFloat
        let avatarRightFromPanePt: CGFloat
    }

    private func renderScene(
        title: String,
        theme: Theme,
        scale: CGFloat = 2.0,
        labelPt: CGFloat = 12,
        bubblePt: CGFloat = 14,
        avatarGapPt: CGFloat = 12,
        rows: [Row],
        rowPitch: CGFloat = 94
    ) throws -> Scene {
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
        let colX: CGFloat = avatarX + avatarSize + avatarGapPt
        let bubbleH: CGFloat = max(32, bubblePt + 18)

        for (i, row) in rows.enumerated() {
            let baseTop = firstRowTop + CGFloat(i) * rowPitch
            let bubbleTop = baseTop + labelPt + 5
            let labelTop = baseTop

            let ay = logicalH - baseTop - avatarSize
            let darkPal: [RGB] = [.hex(42, 92, 178), .hex(158, 56, 66), .hex(44, 134, 88), .hex(112, 58, 158)]
            let brightPal: [RGB] = [.hex(238, 194, 62), .hex(198, 238, 142), .hex(118, 222, 214), .hex(244, 184, 128)]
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
            let bp = CGPath(roundedRect: CGRect(x: colX, y: by, width: row.bubbleW, height: bubbleH),
                            cornerWidth: 5, cornerHeight: 5, transform: nil)
            ctx.addPath(bp)
            ctx.fillPath()

            var cursorX = colX
            let badgeFont = NSFont.systemFont(ofSize: max(9, labelPt - 1), weight: .medium)
            let nameFont = NSFont.systemFont(ofSize: labelPt, weight: .regular)
            let pFill = row.pillFill ?? theme.nonRoleFill
            if let pre = row.prefixPill {
                let bw = (pre as NSString).size(withAttributes: [.font: badgeFont]).width + 8
                let bh = labelPt + 4
                ctx.setFillColor(red: pFill.r, green: pFill.g, blue: pFill.b, alpha: 1)
                let pp = CGPath(roundedRect: CGRect(x: cursorX, y: logicalH - labelTop - bh, width: bw, height: bh),
                                cornerWidth: 3, cornerHeight: 3, transform: nil)
                ctx.addPath(pp)
                ctx.fillPath()
                cursorX += bw + 6
            }
            if let lbl = row.label, !lbl.isEmpty {
                cursorX += (lbl as NSString).size(withAttributes: [.font: nameFont]).width
            }
            if let suf = row.suffixPill {
                let bw = (suf as NSString).size(withAttributes: [.font: badgeFont]).width + 8
                let bh = labelPt + 4
                ctx.setFillColor(red: pFill.r, green: pFill.g, blue: pFill.b, alpha: 1)
                let pp = CGPath(roundedRect: CGRect(x: cursorX + 6, y: logicalH - labelTop - bh, width: bw, height: bh),
                                cornerWidth: 3, cornerHeight: 3, transform: nil)
                ctx.addPath(pp)
                ctx.fillPath()
            }
        }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        for (i, row) in rows.enumerated() {
            let baseTop = firstRowTop + CGFloat(i) * rowPitch
            let bubbleTop = baseTop + labelPt + 5
            let labelTop = baseTop
            var cursorX = colX
            let badgeFont = NSFont.systemFont(ofSize: max(9, labelPt - 1), weight: .medium)
            let nameFont = NSFont.systemFont(ofSize: labelPt, weight: .regular)
            let pText = row.pillTextColor ?? theme.pillText

            if let pre = row.prefixPill {
                let attrs: [NSAttributedString.Key: Any] = [.font: badgeFont, .foregroundColor: pText]
                let bw = (pre as NSString).size(withAttributes: attrs).width + 8
                (pre as NSString).draw(at: NSPoint(x: cursorX + 4, y: logicalH - labelTop - labelPt - 2), withAttributes: attrs)
                cursorX += bw + 6
            }
            if let lbl = row.label, !lbl.isEmpty {
                let attrs: [NSAttributedString.Key: Any] = [.font: nameFont, .foregroundColor: row.labelColor ?? theme.labelText]
                (lbl as NSString).draw(at: NSPoint(x: cursorX, y: logicalH - labelTop - labelPt - 2), withAttributes: attrs)
                cursorX += (lbl as NSString).size(withAttributes: attrs).width
            }
            if let suf = row.suffixPill {
                let attrs: [NSAttributedString.Key: Any] = [.font: badgeFont, .foregroundColor: pText]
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
        return Scene(image: try XCTUnwrap(ctx.makeImage()), headerH: headerH, scale: scale, avatarRightFromPanePt: 20 + avatarSize)
    }

    private func readScene(_ scene: Scene, title: String, window: UInt32, policy: ChatAmbientPolicy? = nil) throws -> VisibleChat {
        let pane = sensor.detectPaneLeft(cgImage: scene.image, hasSidebar: true)
        let floor = sensor.inputBoundary(cgImage: scene.image, paneLeft: pane)
        let bodyTop = 1.0 - Double((scene.headerH + 2) * scene.scale) / Double(scene.image.height)
        let hdr = Sensor.ChatHeader(label: title, bodyTop: bodyTop, evidence: .direct)
        return try XCTUnwrap(sensor.readChat(
            scene.image, paneLeft: pane, inputFloor: floor, window: window,
            windowTitle: nil, policy: policy ?? policyOn, header: hdr
        ))
    }

    private func ocrBody(_ scene: Scene) throws -> (obs: [Item], rgba: Sensor.RGBABuffer, pane: Double, floor: Double, bodyTop: Double) {
        let pane = sensor.detectPaneLeft(cgImage: scene.image, hasSidebar: true)
        let floor = sensor.inputBoundary(cgImage: scene.image, paneLeft: pane)
        let bodyTop = 1.0 - Double((scene.headerH + 2) * scene.scale) / Double(scene.image.height)
        let area = CGRect(x: pane, y: floor, width: 1.0 - pane, height: bodyTop - floor)
        let (obs, rgbaOpt) = try sensor.runVisionOCRWithBuffer(on: scene.image, probeGreen: true, region: area)
        return (obs, try XCTUnwrap(rgbaOpt), pane, floor, bodyTop)
    }

    // MARK: - Finding 1: Non-role & unverified pills

    func testTextMentionsRoleBadgeRejectsNicknameSubstringsWhilePreservingTokenizedRoleBadges() {
        for substringName in [
            "系统管理员",
            "VIP 系统管理员",
            "草稿 群主通知",
            "置顶 群主小助手",
            "Bot 系统管理员",
            "群主通知",
            "群主小助手",
            "小王管理员",
        ] {
            XCTAssertFalse(Sensor.textMentionsRoleBadge(substringName),
                           "Plain substring nickname '\(substringName)' must not match textMentionsRoleBadge")
        }
        for roleToken in [
            "群主",
            "管理员",
            "[群主]",
            "【管理员】",
            "群主 陈",
            "Self 管理员",
            "群主】陈",
            "群主| 陈",
            "陈【管理员】",
        ] {
            XCTAssertTrue(Sensor.textMentionsRoleBadge(roleToken),
                          "Explicit role badge token '\(roleToken)' must match textMentionsRoleBadge")
        }
    }

    func testSeparateBadgeObservationIsNotAnExtraMessageButBubbleTextIsPreserved() throws {
        let rows = [
            Row(prefixPill: "VIP", label: "系统管理员", message: "Non role VIP pill next to role substring name", avatarIdx: 0),
            Row(prefixPill: "草稿", label: "群主通知", message: "Draft pill next to role substring text", avatarIdx: 1),
            Row(prefixPill: "置顶", label: "群主小助手", message: "Pinned pill next to role substring name", avatarIdx: 2),
            Row(prefixPill: "草稿", label: "林舟", message: "Draft pill next to ordinary name", avatarIdx: 3),
            Row(prefixPill: "广告", label: "白岩", message: "Ad pill next to ordinary name", avatarIdx: 0)
        ]
        for (idx, theme) in [Theme.dark, Theme.light].enumerated() {
            let scene = try renderScene(title: "PROBE PILL (12)", theme: theme, rows: rows)
            let chat = try readScene(scene, title: "PROBE PILL (12)", window: UInt32(9630 + idx))
            XCTAssertEqual(chat.messages.count, rows.count, theme.name)
            XCTAssertFalse(chat.messages.contains { $0.body == "草稿" })
            XCTAssertTrue(chat.messages.allSatisfy { $0.actor == "peer" && $0.learningAvatar == nil && $0.avatar == nil })
            XCTAssertEqual(chat.messages.map { $0.body.lowercased() }, rows.map { $0.message.lowercased() })
            let ordinary = [Row(label: "林舟", message: "草稿", avatarIdx: 1),
                            Row(label: "林舟", message: "普通聊天内容不应被过滤", avatarIdx: 2)]
            let regular = try renderScene(title: "BUBBLE TEXT (12)", theme: theme, rows: ordinary)
            let retained = try readScene(regular, title: "BUBBLE TEXT (12)", window: UInt32(9640 + idx))
            XCTAssertEqual(retained.messages.map(\.body), ordinary.map(\.message))
        }
    }

    func testBadgeVerificationHasItsOwnFrameLimit() {
        var frame = Sensor.ChatLineSpelling()
        for _ in 0..<8 { XCTAssertTrue(frame.takeBadgeRead()) }
        XCTAssertFalse(frame.takeBadgeRead())
        XCTAssertFalse(frame.takeBadgeRead())
        var next = Sensor.ChatLineSpelling()
        XCTAssertTrue(next.takeBadgeRead())
    }

    func testSeparatedRoleWordInsideNameCannotVouchForAnUnrelatedPill() throws {
        let rows = [
            Row(prefixPill: "VIP", label: "小王 管理员", message: "Summer plans moved to Friday", avatarIdx: 0),
            Row(suffixPill: "广告", label: "群主 小山", message: "Spring plans begin next week", avatarIdx: 1),
            Row(prefixPill: "Bot", label: "群主 清风", message: "Autumn work starts tomorrow", avatarIdx: 2)
        ]
        for (idx, theme) in [Theme.dark, Theme.light].enumerated() {
            let scene = try renderScene(title: "TOKEN SAFETY (14)", theme: theme, rows: rows)
            let chat = try readScene(scene, title: "TOKEN SAFETY (14)", window: UInt32(9340 + idx))
            for spec in rows {
                let row = try XCTUnwrap(chat.messages.first { $0.body.contains(spec.message.prefix(12)) })
                XCTAssertEqual(row.actor, "peer", theme.name)
                XCTAssertNil(row.avatar, theme.name)
                XCTAssertNil(row.learningAvatar, theme.name)
            }
        }
    }

    func testNonRolePillsBesideRoleSubstringAndOrdinaryNamesFailClosedUnsafe() throws {
        let rows = [
            Row(prefixPill: "VIP", label: "系统管理员", message: "VIP pill next to role substring name", avatarIdx: 0),
            Row(prefixPill: "草稿", label: "群主通知", message: "Draft pill next to owner substring text", avatarIdx: 1),
            Row(prefixPill: "置顶", label: "群主小助手", message: "Pinned pill next to owner helper name", avatarIdx: 2),
            Row(prefixPill: "Bot", pillFill: .hex(88, 64, 140), label: "系统管理员", message: "Bot pill next to role substring name", avatarIdx: 3),
            Row(prefixPill: "草稿", label: "林舟", message: "Draft pill next to ordinary name", avatarIdx: 0),
            Row(prefixPill: "广告", label: "白岩", message: "Ad pill next to ordinary name", avatarIdx: 1),
        ]
        for (idx, theme) in [Theme.dark, Theme.light].enumerated() {
            let scene = try renderScene(title: "BADGE SAFETY (14)", theme: theme, rows: rows)
            let chat = try readScene(scene, title: "BADGE SAFETY (14)", window: UInt32(9500 + idx))
            for spec in rows {
                let row = try XCTUnwrap(
                    chat.messages.first { $0.body.contains(spec.message.prefix(16)) },
                    "Missing row for '\(spec.message)' theme=\(theme.name)"
                )
                XCTAssertEqual(row.actor, "peer",
                               "Non-role pill row '\(spec.message)' must stay anonymous peer (theme=\(theme.name), got '\(row.actor)')")
                XCTAssertNil(row.learningAvatar,
                             "Non-role pill row '\(spec.message)' must be unsafe for learning (theme=\(theme.name))")
                XCTAssertNil(row.avatar,
                             "Non-role pill row '\(spec.message)' must not link continuous avatar (theme=\(theme.name))")
                XCTAssertTrue(row.labelIssue == "blocked" || row.labelIssue == "layout",
                              "Expected unsafe labelIssue on '\(spec.message)' theme=\(theme.name), got '\(row.labelIssue ?? "nil")'")
            }

            // Gating off still keeps learningAvatar nil and never leaks raw pill/label text into event JSON.
            let chatOff = try readScene(scene, title: "BADGE SAFETY (14)", window: UInt32(9510 + idx), policy: policyOff)
            XCTAssertTrue(chatOff.messages.allSatisfy { $0.learningAvatar == nil })
        }

        // Faint low-contrast non-role pills in dark mode must also fail closed to unsafe (never fall through to fullCropRect).
        let faintRows = [
            Row(prefixPill: "草稿", pillFill: .hex(72, 72, 72), pillTextColor: NSColor(calibratedWhite: 0.42, alpha: 1.0),
                label: "群主通知", message: "Faint draft pill plus role substring", avatarIdx: 0),
            Row(prefixPill: "广告", pillFill: .hex(72, 72, 72), pillTextColor: NSColor(calibratedWhite: 0.42, alpha: 1.0),
                label: "林舟", message: "Faint ad pill plus ordinary name", avatarIdx: 1),
            Row(prefixPill: "Bot", pillFill: .hex(88, 64, 140), pillTextColor: NSColor(calibratedWhite: 0.60, alpha: 1.0),
                label: "系统管理员", message: "Faint bot pill plus role substring", avatarIdx: 2),
        ]
        let faintScene = try renderScene(title: "FAINT PILL (12)", theme: .dark, rows: faintRows)
        let faintChat = try readScene(faintScene, title: "FAINT PILL (12)", window: 9520)
        for spec in faintRows {
            let row = try XCTUnwrap(faintChat.messages.first { $0.body.contains(spec.message.prefix(16)) })
            XCTAssertEqual(row.actor, "peer", "Faint non-role pill '\(spec.message)' leaked actor '\(row.actor)'")
            XCTAssertNil(row.learningAvatar, "Faint non-role pill '\(spec.message)' must stay unsafe for learning")
            XCTAssertNil(row.avatar, "Faint non-role pill '\(spec.message)' must not expose continuous avatar")
            XCTAssertTrue(row.labelIssue == "blocked" || row.labelIssue == "layout",
                          "Unexpected labelIssue '\(row.labelIssue ?? "nil")' for '\(spec.message)'")
        }
    }

    func testDiagnoseRejectsNonRoleUnverifiedAndBudgetExhaustedPillsEvenWhenKnownRoleBadgeTrue() throws {
        let rows = [
            // Row 0: clear non-role pill [VIP] + "系统管理员"
            Row(prefixPill: "VIP", label: "系统管理员", message: "Direct VIP pill check", avatarIdx: 0),
            // Row 1: unreadable / unverified filled pill ("~~~") + "林舟"
            Row(prefixPill: "~~~", pillFill: .hex(74, 74, 74), pillTextColor: NSColor(calibratedWhite: 0.43, alpha: 1.0),
                label: "林舟", message: "Direct unverified pill check", avatarIdx: 1),
            // Row 2: legitimate [管理员] pill + "陈" (for budget == 0 unverified check)
            Row(prefixPill: "管理员", pillFill: Theme.dark.adminFill, label: "陈", message: "Direct budget zero pill check", avatarIdx: 2),
            // Row 3: standalone non-role sticker pill with no nickname (budget == 0 must stay .layout, not .budget)
            Row(prefixPill: "VIP", label: nil, message: "Direct standalone pill budget check", avatarIdx: 3),
        ]
        let scene = try renderScene(title: "DIRECT PILL (10)", theme: .dark, rows: rows)
        let (obs, rgba, pane, _, _) = try ocrBody(scene)
        let paneW = 1.0 - pane

        func diagnoseRow(_ prefix: String, knownRoleBadge: Bool, budget: inout Int) throws -> Sensor.BandReadOutcome {
            let bub = try XCTUnwrap(obs.first { $0.text.contains(prefix) })
            let box = CGRect(x: bub.x, y: bub.y, width: bub.w, height: bub.h)
            guard case .peerBubble(let fill) = Sensor.classifyLineSurface(box: box, isGreen: false, rgba: rgba) else {
                XCTFail("Expected peerBubble for \(prefix)")
                return .layout
            }
            var sp = Sensor.ChatLineSpelling()
            return sensor.diagnoseSenderLabelAboveBubble(
                bubbleBox: box, bubbleFillLuma: fill, paneLeft: pane, paneWidth: paneW,
                upperObstacleBox: nil, upperObstacleSurface: nil, avatarRightPx: nil,
                knownRoleBadge: knownRoleBadge, roleBadgeOnlyObserved: false, weakBox: nil,
                in: rgba, budget: &budget, spellingChecks: &sp
            )
        }

        var b0 = 16
        XCTAssertEqual(try diagnoseRow("Direct VIP pill", knownRoleBadge: true, budget: &b0), .blocked,
                       "knownRoleBadge=true must never skip pill verification for [VIP]")

        var b1 = 16
        XCTAssertEqual(try diagnoseRow("Direct unverified pill", knownRoleBadge: true, budget: &b1), .blocked,
                       "Unverified unreadable pill beside nickname must fail closed to .blocked even with knownRoleBadge=true")
        var b1b = 16
        XCTAssertEqual(try diagnoseRow("Direct unverified pill", knownRoleBadge: false, budget: &b1b), .blocked,
                       "Unverified unreadable pill beside nickname must fail closed to .blocked")

        var b2 = 0
        XCTAssertEqual(try diagnoseRow("Direct budget zero pill", knownRoleBadge: true, budget: &b2), .blocked,
                       "Pill that cannot be verified due to zero budget must reject to unsafe (.blocked), not .budget")

        var b3 = 0
        XCTAssertEqual(try diagnoseRow("Direct standalone pill", knownRoleBadge: false, budget: &b3), .layout,
                       "Standalone pill that cannot be verified due to zero budget must reject to .layout, not .budget")
    }

    func testLegitimateRoleBadgesPreservedAcrossThemesStylesPositionsAndScales() throws {
        for (idx, theme) in [Theme.dark, Theme.light].enumerated() {
            let rows = [
                Row(prefixPill: "群主", pillFill: theme.ownerFill, label: "陈", message: "Owner prefix single char", avatarIdx: 0),
                Row(prefixPill: "管理员", pillFill: theme.neutralFill, pillTextColor: theme.neutralPillText,
                    label: "王3", message: "Neutral admin prefix mixed", avatarIdx: 1),
                Row(prefixPill: "管理员", pillFill: theme.adminFill, label: "林舟 08", message: "Admin prefix spaced", avatarIdx: 2),
                Row(suffixPill: "管理员", pillFill: theme.neutralFill, pillTextColor: theme.neutralPillText,
                    label: "白岩 2", message: "Neutral admin suffix", avatarIdx: 3),
                Row(suffixPill: "群主", pillFill: theme.ownerFill, label: "林舟08", message: "Owner suffix compact", avatarIdx: 0),
                Row(label: "系统管理员", message: "Plain role substring without pill", avatarIdx: 1),
            ]
            let expected = ["陈", "王3", "林舟 08", "白岩 2", "林舟08", "系统管理员"]
            let scene = try renderScene(title: "LEGIT ROLE (14)", theme: theme, scale: 2.0, labelPt: 12, rows: rows)
            let chat = try readScene(scene, title: "LEGIT ROLE (14)", window: UInt32(9530 + idx))
            XCTAssertEqual(chat.messages.map(\.actor), expected, "2x legit role badges theme=\(theme.name)")
            XCTAssertTrue(chat.messages.allSatisfy { $0.labelIssue == nil })
            XCTAssertTrue(chat.messages.allSatisfy { $0.learningAvatar != nil })

            // Direct diagnoseSenderLabelAboveBubble with knownRoleBadge=false must also recover every legitimate role pill.
            let (obs, rgba, pane, _, _) = try ocrBody(scene)
            let paneW = 1.0 - pane
            for (rIdx, spec) in rows.prefix(5).enumerated() {
                let bub = try XCTUnwrap(obs.first { $0.text.contains(spec.message) })
                let box = CGRect(x: bub.x, y: bub.y, width: bub.w, height: bub.h)
                guard case .peerBubble(let fill) = Sensor.classifyLineSurface(box: box, isGreen: false, rgba: rgba) else {
                    XCTFail("Expected peerBubble for \(spec.message)")
                    continue
                }
                var budget = 16
                var sp = Sensor.ChatLineSpelling()
                let outcome = sensor.diagnoseSenderLabelAboveBubble(
                    bubbleBox: box, bubbleFillLuma: fill, paneLeft: pane, paneWidth: paneW,
                    upperObstacleBox: nil, upperObstacleSurface: nil, avatarRightPx: nil,
                    knownRoleBadge: false, roleBadgeOnlyObserved: false, weakBox: nil,
                    in: rgba, budget: &budget, spellingChecks: &sp
                )
                XCTAssertEqual(outcome, .recovered(expected[rIdx]),
                               "Direct diagnose must verify & preserve legit role pill '\(spec.message)' theme=\(theme.name)")
            }
        }

        // 1x small scale positive controls for legitimate role badges.
        let rows1x = [
            Row(prefixPill: "群主", pillFill: Theme.dark.ownerFill, label: "陈", message: "Small 1x owner badge", avatarIdx: 0),
            Row(prefixPill: "管理员", pillFill: Theme.dark.neutralFill, label: "王3", message: "Small 1x neutral admin badge", avatarIdx: 1),
        ]
        let scene1x = try renderScene(title: "LEGIT 1X (10)", theme: .dark, scale: 1.0, labelPt: 11, rows: rows1x)
        let chat1x = try readScene(scene1x, title: "LEGIT 1X (10)", window: 9540)
        XCTAssertEqual(chat1x.messages.map(\.actor), ["陈", "王3"])
    }

    // MARK: - Finding 4A: Tight gutter constraint in detectPassOneBadgePill

    func testDetectPassOneBadgePillConstrainsTightAvatarGutterWithoutAvatarBleed() throws {
        // Test 6pt (12px) and ultra-tight 2pt (4px) and 1pt (2px) gutters on large 18pt/22pt @ 2x suffix badges.
        for (labelPt, avatarGapPt) in [(CGFloat(18), CGFloat(6)), (CGFloat(22), CGFloat(2)), (CGFloat(18), CGFloat(1))] {
            let scene = try renderScene(
                title: "TIGHT GUTTER (8)", theme: .dark, scale: 2.0, labelPt: labelPt, bubblePt: 16,
                avatarGapPt: avatarGapPt,
                rows: [
                    Row(suffixPill: "管理员", pillFill: Theme.dark.adminFill, label: "林舟 08",
                        message: "Tight gutter suffix badge row", avatarIdx: 0),
                ],
                rowPitch: 120
            )
            let (obs, rgba, pane, _, _) = try ocrBody(scene)
            let bub = try XCTUnwrap(obs.first { $0.text.contains("Tight gutter") })
            let bubBox = CGRect(x: bub.x, y: bub.y, width: bub.w, height: bub.h)
            guard case .peerBubble(let fill) = Sensor.classifyLineSurface(box: bubBox, isGreen: false, rgba: rgba),
                  let edges = Sensor.tracePeerBubbleEdges(box: bubBox, fillLuma: fill, paneLeft: pane, rgba: rgba)
            else {
                return XCTFail("Failed to trace peer bubble for labelPt=\(labelPt) gap=\(avatarGapPt)")
            }
            let labelObs = obs.filter { $0.y > bub.y + bub.h }
            let first = try XCTUnwrap(labelObs.first)
            let union = labelObs.dropFirst().reduce(CGRect(x: first.x, y: first.y, width: first.w, height: first.h)) {
                $0.union(CGRect(x: $1.x, y: $1.y, width: $1.w, height: $1.h))
            }
            let gutterPx = Int(round(avatarGapPt * 2.0))
            let avatarRightPx = edges.leftX - gutterPx

            // With bubbleLeftPx (existing caller contract, avatarRightPx omitted).
            let split = try XCTUnwrap(
                Sensor.detectPassOneBadgePill(for: union, bubbleLeftPx: edges.leftX, bubbleTopPx: edges.topY, in: rgba),
                "Expected suffix pill split for labelPt=\(labelPt) gap=\(avatarGapPt)"
            )
            XCTAssertTrue(split.hasSuffixPill)
            XCTAssertFalse(split.hasPrefixPill)
            let nickRect = try XCTUnwrap(split.nicknameRect)
            XCTAssertGreaterThanOrEqual(nickRect.minX, CGFloat(avatarRightPx),
                                        "nickRect.minX=\(nickRect.minX) bled into avatar (avatarRightPx=\(avatarRightPx), edges.leftX=\(edges.leftX), gapPt=\(avatarGapPt))")
            XCTAssertGreaterThanOrEqual(nickRect.minX, CGFloat(edges.leftX - 2),
                                        "nickRect.minX=\(nickRect.minX) must not extend past edges.leftX-2=\(edges.leftX - 2)")

            // Also verify zero bright-avatar pixels (gold/blue checkerboard) exist inside nickRect.
            let x0 = max(0, Int(floor(nickRect.minX)))
            let x1 = min(rgba.width - 1, Int(ceil(nickRect.maxX)) - 1)
            let y0 = max(0, Int(floor(nickRect.minY)))
            let y1 = min(rgba.height - 1, Int(ceil(nickRect.maxY)) - 1)
            var coloredPixels = 0
            for y in y0...y1 {
                for x in x0...x1 {
                    let i = (y * rgba.width + x) * 4
                    let r = Int(rgba.bytes[i]), g = Int(rgba.bytes[i + 1]), b = Int(rgba.bytes[i + 2])
                    if max(r, max(g, b)) - min(r, min(g, b)) >= 25 { coloredPixels += 1 }
                }
            }
            XCTAssertEqual(coloredPixels, 0, "Avatar pixels leaked into nickRect=\(nickRect) for gapPt=\(avatarGapPt)")

            // Without bubbleLeftPx (direct caller): left-bleed guard must still exclude the avatar tile.
            let splitNoBubbleLeft = try XCTUnwrap(
                Sensor.detectPassOneBadgePill(for: union, bubbleLeftPx: nil, bubbleTopPx: edges.topY, in: rgba)
            )
            let nickNoBubble = try XCTUnwrap(splitNoBubbleLeft.nicknameRect)
            XCTAssertGreaterThanOrEqual(nickNoBubble.minX, CGFloat(avatarRightPx),
                                        "Direct call without bubbleLeftPx bled into avatar (minX=\(nickNoBubble.minX) < \(avatarRightPx))")
        }

        // Positive control: dropped prefix pill is still recovered when fullBox starts at the nickname.
        let prefixScene = try renderScene(
            title: "PREFIX RECOVER (8)", theme: .dark, scale: 2.0, labelPt: 14, bubblePt: 14, avatarGapPt: 6,
            rows: [
                Row(prefixPill: "管理员", pillFill: Theme.dark.adminFill, label: "林舟 08",
                    message: "Prefix pill dropped from pass one box", avatarIdx: 0),
            ]
        )
        let (pObs, pRgba, pPane, _, _) = try ocrBody(prefixScene)
        let pBub = try XCTUnwrap(pObs.first { $0.text.contains("Prefix pill dropped") })
        let pBubBox = CGRect(x: pBub.x, y: pBub.y, width: pBub.w, height: pBub.h)
        guard case .peerBubble(let pFill) = Sensor.classifyLineSurface(box: pBubBox, isGreen: false, rgba: pRgba),
              let pEdges = Sensor.tracePeerBubbleEdges(box: pBubBox, fillLuma: pFill, paneLeft: pPane, rgba: pRgba)
        else { return XCTFail("Failed prefix bubble trace") }
        let pLbl = try XCTUnwrap(pObs.first { $0.text.contains("林舟") })
        // Simulate pass-1 returning only the right half (nickname box) after dropping prefix pill.
        let nickOnlyBox = CGRect(x: pLbl.x + pLbl.w * 0.45, y: pLbl.y, width: pLbl.w * 0.55, height: pLbl.h)
        let prefixSplit = try XCTUnwrap(
            Sensor.detectPassOneBadgePill(for: nickOnlyBox, bubbleLeftPx: pEdges.leftX, bubbleTopPx: pEdges.topY, in: pRgba),
            "Prefix pill starting at bubbleLeftPx must still be detected when pass-1 only covers nickname"
        )
        XCTAssertTrue(prefixSplit.hasPrefixPill)
        XCTAssertNotNil(prefixSplit.nicknameRect)
    }

    // MARK: - Finding 4B: Weak direct checkSenderLabel on suffix ink

    func testDirectCheckSenderLabelRejectsWeakPrefixWhenUnclaimedSuffixInkExists() throws {
        func makeCanvas(
            bgGray: CGFloat,
            prefixText: String,
            prefixWhite: CGFloat,
            suffixText: String?,
            suffixWhite: CGFloat,
            suffixPill: (text: String, fill: RGB)? = nil
        ) throws -> (Sensor.RGBABuffer, Item) {
            let c = try XCTUnwrap(CGContext(
                data: nil, width: 600, height: 300, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            c.setFillColor(gray: bgGray, alpha: 1)
            c.fill(CGRect(x: 0, y: 0, width: 600, height: 300))
            if let pill = suffixPill {
                c.setFillColor(red: pill.fill.r, green: pill.fill.g, blue: pill.fill.b, alpha: 1)
                let pPath = CGPath(roundedRect: CGRect(x: 190, y: 95, width: 66, height: 24),
                                   cornerWidth: 4, cornerHeight: 4, transform: nil)
                c.addPath(pPath)
                c.fillPath()
            }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
            (prefixText as NSString).draw(at: CGPoint(x: 102, y: 98), withAttributes: [
                .font: NSFont.systemFont(ofSize: 18),
                .foregroundColor: NSColor(calibratedWhite: prefixWhite, alpha: 1),
            ])
            if let suffixText {
                (suffixText as NSString).draw(at: CGPoint(x: 196, y: 98), withAttributes: [
                    .font: NSFont.systemFont(ofSize: 18),
                    .foregroundColor: NSColor(calibratedWhite: suffixWhite, alpha: 1),
                ])
            }
            if let pill = suffixPill {
                (pill.text as NSString).draw(at: CGPoint(x: 198, y: 99), withAttributes: [
                    .font: NSFont.systemFont(ofSize: 15, weight: .medium),
                    .foregroundColor: NSColor.white,
                ])
            }
            NSGraphicsContext.restoreGraphicsState()
            let img = try XCTUnwrap(c.makeImage())
            let buf = try XCTUnwrap(Sensor.RGBABuffer(cgImage: img, area: CGRect(x: 0.25, y: 0.2, width: 0.75, height: 0.6)))
            let item = Item(
                text: prefixText,
                x: 0.25 + (102.0 / 600.0) * 0.75,
                y: 0.2 + (98.0 / 300.0) * 0.6,
                w: (74.0 / 600.0) * 0.75,
                h: (22.0 / 300.0) * 0.6,
                confidence: 0.30,
                isGreen: false
            )
            return (buf, item)
        }

        // 1. Weak 0.30 prefix "白色花房" with normal-contrast unread suffix "08" -> nil (0 budget spent).
        let (bufNormal, weakNormal) = try makeCanvas(
            bgGray: 0.95, prefixText: "白色花房", prefixWhite: 0.55, suffixText: "08", suffixWhite: 0.55
        )
        var budget1 = 6
        XCTAssertNil(sensor.checkSenderLabel(weakNormal, in: bufNormal, budget: &budget1),
                     "Weak direct prefix must fail closed when unclaimed suffix '08' exists")
        XCTAssertEqual(budget1, 6, "Weak prefix rejected by suffix ink should spend zero Vision budget")

        // 2. Weak 0.30 prefix "白色花房" with faint dark-canvas suffix "08" (delta ~16) -> nil.
        let (bufFaint, weakFaint) = try makeCanvas(
            bgGray: 30.0 / 255.0, prefixText: "白色花房", prefixWhite: 0.45, suffixText: "08", suffixWhite: 0.18
        )
        var budget2 = 6
        XCTAssertNil(sensor.checkSenderLabel(weakFaint, in: bufFaint, budget: &budget2),
                     "Weak direct prefix must fail closed when faint suffix ink exists")
        XCTAssertEqual(budget2, 6)

        // 3. Weak 0.30 prefix "白色花房" beside colored suffix pill [VIP] -> nil.
        let (bufPill, weakPill) = try makeCanvas(
            bgGray: 0.95, prefixText: "白色花房", prefixWhite: 0.55, suffixText: nil, suffixWhite: 0.55,
            suffixPill: (text: "VIP", fill: .hex(212, 84, 68))
        )
        var budget3 = 6
        XCTAssertNil(sensor.checkSenderLabel(weakPill, in: bufPill, budget: &budget3),
                     "Weak direct prefix beside colored suffix pill must fail closed")
        XCTAssertEqual(budget3, 6)

        // 4. Positive control: weak 0.30 "白色花房" alone on clean canvas still confirms.
        let (bufClean, weakClean) = try makeCanvas(
            bgGray: 0.95, prefixText: "白色花房", prefixWhite: 0.55, suffixText: nil, suffixWhite: 0.55
        )
        var budget4 = 6
        XCTAssertEqual(sensor.checkSenderLabel(weakClean, in: bufClean, budget: &budget4), "白色花房",
                       "Weak direct label without suffix ink must still confirm on clean canvas")
        XCTAssertLessThan(budget4, 6)
    }
}
