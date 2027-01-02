import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import WeChatConnectorHelper

/// Focused synthetic CGImage (real Apple Vision) and geometry tests for Defect 1:
/// right-edge clipping, wide-gap early-stop guards, right-half vertical bounds, and
/// far-right scrollbar handling in `GroupBubbleLayout.locateSenderLabelBandAbovePeerBubble`.
final class SenderBandEdgeTests: XCTestCase {
    private typealias Sensor = NativeWeChatOCRSensor
    private typealias Event = [String: Any]

    private let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("sender-band-edge-" + UUID().uuidString)
    private lazy var engine = EngineManager(dataDir: root, baseURL: URL(string: "http://127.0.0.1:1")!)
    private lazy var sensor = Sensor(engine: engine, isPaused: { false }, onCaptureSummary: { _, _ in })
    private var policy = ChatAmbientPolicy(ocrCaptureAllLocalOnly: true)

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
        let sidebar, divider, canvas, headerBg, peerBubble, scrollbar: RGB
        let headerText, peerText, labelText: NSColor
        let faintBorderDelta: Int // Signed luma shift from canvas for faint AA edge tests

        static let darkDim1E = Theme(
            name: "dark",
            sidebar: .hex(29, 29, 29), divider: .hex(44, 44, 44), canvas: .hex(30, 30, 30),
            headerBg: .hex(30, 30, 30), peerBubble: .hex(46, 46, 46), scrollbar: .hex(72, 72, 72),
            headerText: .white, peerText: .white, labelText: NSColor(calibratedWhite: 0.34, alpha: 1.0),
            faintBorderDelta: 10
        )
        static let lightFaint = Theme(
            name: "light",
            sidebar: .hex(247, 247, 247), divider: .hex(229, 229, 229), canvas: .hex(243, 243, 243),
            headerBg: .hex(243, 243, 243), peerBubble: .hex(255, 255, 255), scrollbar: .hex(198, 198, 198),
            headerText: .black, peerText: .black, labelText: NSColor(calibratedWhite: 0.72, alpha: 1.0),
            faintBorderDelta: -10
        )

        var canvasByte: Int { Int(round(canvas.r * 255.0)) }
    }

    private struct Label {
        let text: String
        let x: CGFloat
        let yTop: CGFloat
        let fontSize: CGFloat
        let color: NSColor?

        init(_ text: String, x: CGFloat = 136, yTop: CGFloat, fontSize: CGFloat = 20, color: NSColor? = nil) {
            self.text = text
            self.x = x
            self.yTop = yTop
            self.fontSize = fontSize
            self.color = color
        }
    }

    private struct Bubble {
        let text: String
        let yTop: CGFloat
        let width: CGFloat
        let x: CGFloat
        let fontSize: CGFloat

        init(_ text: String, yTop: CGFloat, width: CGFloat = 460, x: CGFloat = 136, fontSize: CGFloat = 28) {
            self.text = text
            self.yTop = yTop
            self.width = width
            self.x = x
            self.fontSize = fontSize
        }
    }

    private struct RectOverlay {
        let xFromPaneLeft: CGFloat
        let yTop: CGFloat
        let width: CGFloat
        let height: CGFloat
        let fill: RGB
    }

    private func render(
        width: Int,
        height: Int,
        sidebarWidth: Int,
        title: String,
        theme: Theme,
        labels: [Label],
        bubbles: [Bubble],
        overlays: [RectOverlay] = [],
        drawScrollbar: Bool = false
    ) throws -> CGImage {
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let w = CGFloat(width), h = CGFloat(height), sideW = CGFloat(sidebarWidth)
        let headerH: CGFloat = 120, composerH: CGFloat = 240

        ctx.setFillColor(red: theme.canvas.r, green: theme.canvas.g, blue: theme.canvas.b, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(red: theme.sidebar.r, green: theme.sidebar.g, blue: theme.sidebar.b, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: sideW, height: h))
        ctx.setFillColor(red: 46.0 / 255.0, green: 46.0 / 255.0, blue: 46.0 / 255.0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 120, height: h))
        ctx.setFillColor(red: theme.divider.r, green: theme.divider.g, blue: theme.divider.b, alpha: 1)
        ctx.fill(CGRect(x: sideW - 1, y: 0, width: 2, height: h))

        ctx.saveGState()
        ctx.clip(to: CGRect(x: sideW, y: composerH, width: w - sideW, height: h - headerH - composerH))

        for (i, b) in bubbles.enumerated() {
            let bh: CGFloat = 56
            let bx = sideW + b.x, by = h - b.yTop - bh
            ctx.setFillColor(red: theme.peerBubble.r, green: theme.peerBubble.g, blue: theme.peerBubble.b, alpha: 1)
            let path = CGPath(roundedRect: CGRect(x: bx, y: by, width: b.width, height: bh),
                              cornerWidth: 10, cornerHeight: 10, transform: nil)
            ctx.addPath(path)
            ctx.fillPath()
            let ax = sideW + 40, ay = h - (b.yTop - 22) - 72
            let c1 = i % 2 == 0 ? RGB.hex(60, 110, 180) : RGB.hex(170, 82, 74)
            let c2 = i % 2 == 0 ? RGB.hex(220, 175, 58) : RGB.hex(240, 220, 140)
            ctx.setFillColor(red: c1.r, green: c1.g, blue: c1.b, alpha: 1)
            ctx.fill(CGRect(x: ax, y: ay, width: 72, height: 72))
            ctx.setFillColor(red: c2.r, green: c2.g, blue: c2.b, alpha: 1)
            ctx.fill(CGRect(x: ax, y: ay, width: 36, height: 36))
            ctx.fill(CGRect(x: ax + 36, y: ay + 36, width: 36, height: 36))
        }

        for ov in overlays {
            ctx.setFillColor(red: ov.fill.r, green: ov.fill.g, blue: ov.fill.b, alpha: 1)
            ctx.fill(CGRect(x: sideW + ov.xFromPaneLeft, y: h - ov.yTop - ov.height, width: ov.width, height: ov.height))
        }

        if drawScrollbar {
            // Continuous macOS-style vertical scrollbar pinned near the far-right pane edge (inset 4px, 10px wide).
            ctx.setFillColor(red: theme.scrollbar.r, green: theme.scrollbar.g, blue: theme.scrollbar.b, alpha: 1)
            ctx.fill(CGRect(x: w - 14, y: composerH + 10, width: 10, height: h - headerH - composerH - 20))
        }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        for lb in labels {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: lb.fontSize),
                .foregroundColor: lb.color ?? theme.labelText
            ]
            (lb.text as NSString).draw(at: NSPoint(x: sideW + lb.x, y: h - lb.yTop - lb.fontSize - 4), withAttributes: attrs)
        }
        for b in bubbles {
            (b.text as NSString).draw(at: NSPoint(x: sideW + b.x + 18, y: h - (b.yTop + 14) - b.fontSize - 2), withAttributes: [
                .font: NSFont.systemFont(ofSize: b.fontSize),
                .foregroundColor: theme.peerText
            ])
        }
        NSGraphicsContext.restoreGraphicsState()
        ctx.restoreGState()

        ctx.setFillColor(red: theme.headerBg.r, green: theme.headerBg.g, blue: theme.headerBg.b, alpha: 1)
        ctx.fill(CGRect(x: sideW, y: h - headerH, width: w - sideW, height: headerH))
        ctx.setFillColor(red: theme.divider.r, green: theme.divider.g, blue: theme.divider.b, alpha: 1)
        ctx.fill(CGRect(x: sideW, y: h - headerH, width: w - sideW, height: 2))
        ctx.fill(CGRect(x: sideW, y: composerH, width: w - sideW, height: 2))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        (title as NSString).draw(at: NSPoint(x: sideW + 46, y: h - 46 - 34), withAttributes: [
            .font: NSFont.systemFont(ofSize: 34, weight: .medium),
            .foregroundColor: theme.headerText
        ])
        return try XCTUnwrap(ctx.makeImage())
    }

    private func runSpatialRereadOnly(
        on img: CGImage,
        bubblePrefixes: [String],
        window: UInt32
    ) throws -> (actors: [String], bubbles: [Sensor.ObsItem], paneLeft: Double, rgba: Sensor.RGBABuffer) {
        let pane = sensor.detectPaneLeft(cgImage: img, hasSidebar: true)
        let floor = sensor.inputBoundary(cgImage: img, paneLeft: pane)
        let header = try XCTUnwrap(sensor.readChatHeader(img, paneLeft: pane))
        let region = CGRect(x: pane, y: floor, width: 1 - pane, height: header.bodyTop - floor)
        let (rawObs, rgbaOpt) = try sensor.runVisionOCRWithBuffer(on: img, probeGreen: true, region: region)
        let rgba = try XCTUnwrap(rgbaOpt)
        let onlyBubbles = rawObs
            .filter { obs in bubblePrefixes.contains { obs.text.hasPrefix($0) } }
            .sorted { $0.y > $1.y }
        let events = try XCTUnwrap(sensor.buildEvents(
            observations: onlyBubbles,
            paneLeft: pane,
            overrideTitle: header.label,
            policy: policy,
            window: window,
            inputFloor: floor,
            headerBottom: header.bodyTop,
            rgba: rgba
        )).1
        let actors = events.map { $0["actor"] as? String ?? "?" }
        return (actors, onlyBubbles, pane, rgba)
    }

    private func normalizeParens(_ s: String) -> String {
        s.replacingOccurrences(of: "（", with: "(").replacingOccurrences(of: "）", with: ")")
    }

    private func rect(of item: Sensor.ObsItem) -> CGRect {
        CGRect(x: item.x, y: item.y, width: item.w, height: item.h)
    }

    private func locateBand(
        for bubble: Sensor.ObsItem,
        paneLeft: Double,
        upper: Sensor.ObsItem? = nil,
        rgba: Sensor.RGBABuffer
    ) throws -> CGRect? {
        let bubbleBox = rect(of: bubble)
        let surface = Sensor.classifyLineSurface(box: bubbleBox, isGreen: bubble.isGreen, rgba: rgba)
        guard case .peerBubble(let fillLuma) = surface else {
            XCTFail("Expected peer bubble surface for '\(bubble.text)', got \(surface)")
            return nil
        }
        let upperBox = upper.map { rect(of: $0) }
        let upperSurface = upper.map { Sensor.classifyLineSurface(box: rect(of: $0), isGreen: $0.isGreen, rgba: rgba) }
        return Sensor.locateSenderLabelBandAbovePeerBubble(
            bubbleBox: bubbleBox,
            bubbleFillLuma: fillLuma,
            paneLeft: paneLeft,
            upperObstacleBox: upperBox,
            upperObstacleSurface: upperSurface,
            avatarRightPx: nil,
            rgba: rgba
        )
    }

    /// Positive controls: truly complete unclipped long visible nicknames that extend past
    /// the legacy 78% `scanRight` cutoff recover complete verbatim on both compact (1300px)
    /// and wide (2000px) windows, in both dark and light themes.
    func testUnclippedLongNamesPastLegacyScanRightRecoverCompleteOnCompactAndWideWindows() throws {
        let compactLong = "Alex Rivera Platform Engineering Core Storage Systems Lead (Bob)"
        let compactAsian = "林舟 平台存储架构可靠性与分发内核研发团队 08"
        let wideLong = "Alex Rivera Core Storage Reliability Systems Lead (08)"
        let wideClipped = "Samantha Chen Distributed Storage Infrastructure Reliability Engineering Team Lead Core Systems Group"

        for (idx, theme) in [Theme.darkDim1E, Theme.lightFaint].enumerated() {
            // Compact 1300x1600, sidebar 480 -> pane ~816px (legacy scanRight ~665px).
            // Label 0 (~630px -> x=136..766) and Label 1 (~575px -> x=136..711) both cross 665px unclipped.
            let compactImg = try render(
                width: 1300, height: 1600, sidebarWidth: 480,
                title: "COMPACT LONG (12)", theme: theme,
                labels: [
                    Label(compactLong, x: 136, yTop: 210, fontSize: 20),
                    Label(compactAsian, x: 136, yTop: 390, fontSize: 24),
                    Label("陈", x: 136, yTop: 570, fontSize: 18),
                ],
                bubbles: [
                    Bubble("First compact long latin message", yTop: 238, width: 460),
                    Bubble("Second compact long asian message", yTop: 422, width: 460),
                    Bubble("Third short positive control", yTop: 598, width: 460),
                ]
            )
            let compact = try runSpatialRereadOnly(
                on: compactImg,
                bubblePrefixes: ["First", "Second", "Third"],
                window: UInt32(900 + idx)
            )
            XCTAssertEqual(compact.actors.count, 3, "theme=\(theme.name)")
            XCTAssertEqual(normalizeParens(compact.actors[0]), compactLong,
                           "Compact unclipped long Latin name must recover complete (theme=\(theme.name))")
            XCTAssertEqual(compact.actors[1].replacingOccurrences(of: " ", with: ""),
                           compactAsian.replacingOccurrences(of: " ", with: ""),
                           "Compact unclipped long CJK+digit name must recover complete (theme=\(theme.name))")
            XCTAssertTrue(compact.actors[1].hasSuffix("08"),
                          "Trailing digit token past legacy scanRight must not be clipped (theme=\(theme.name), got '\(compact.actors[1])')")
            XCTAssertEqual(compact.actors[2], "陈", "theme=\(theme.name)")

            // Wide 2000x1600, sidebar 560 -> pane ~1440px (legacy scanRight ~1152px).
            // Label 0 at 32px font extends past x=1152 (~x=136..1210, relWidth ~0.75 <= 0.80, unclipped).
            // Label 1 is right-clipped past x=1440 -> must refuse as "peer".
            let wideImg = try render(
                width: 2000, height: 1600, sidebarWidth: 560,
                title: "WIDE LONG (18)", theme: theme,
                labels: [
                    Label(wideLong, x: 136, yTop: 204, fontSize: 32),
                    Label(wideClipped, x: 136, yTop: 410, fontSize: 32),
                    Label("林舟 08", x: 136, yTop: 610, fontSize: 22),
                ],
                bubbles: [
                    Bubble("First wide long unclipped msg", yTop: 246, width: 560, fontSize: 32),
                    Bubble("Second wide right clipped msg", yTop: 452, width: 560, fontSize: 32),
                    Bubble("Third wide positive control", yTop: 644, width: 560, fontSize: 32),
                ]
            )
            let wide = try runSpatialRereadOnly(
                on: wideImg,
                bubblePrefixes: ["First", "Second", "Third"],
                window: UInt32(910 + idx)
            )
            XCTAssertEqual(wide.actors.count, 3, "theme=\(theme.name)")
            XCTAssertEqual(normalizeParens(wide.actors[0]), wideLong,
                           "Wide unclipped long name past legacy scanRight must recover complete (theme=\(theme.name))")
            XCTAssertEqual(wide.actors[1], "peer",
                           "Wide right-clipped name must refuse as peer (theme=\(theme.name))")
            XCTAssertEqual(wide.actors[2], "林舟 08", "theme=\(theme.name)")
        }
    }

    /// Paired negative controls for right-edge clipping, faint anti-aliased right-border ink,
    /// and over-wide (> 0.80 pane width) names that must never be sliced into shorter prefixes.
    func testRightClippedFaintBorderAndOverwideLabelsRefuseWithoutPrefixes() throws {
        let rightClipped = "Samantha Chen Distributed Storage Infrastructure Reliability Engineering Team Lead"
        // > 0.80 pane width on 816px pane (~665px wide -> x=136..801, unclipped, relWidth ~0.815 > 0.80).
        let overwide = "Jordan Patel Distributed Storage Systems Infrastructure Lead 04218"
        let nearEdge = "Alex Rivera Platform Core Storage Reliability Engineering Lead"
        let completeLong = "Alex Rivera Platform Engineering Core Storage Systems Lead (Bob)"

        for (idx, theme) in [Theme.darkDim1E, Theme.lightFaint].enumerated() {
            let faintByte = max(0, min(255, theme.canvasByte + theme.faintBorderDelta))
            let faintBorder = RGB.hex(faintByte, faintByte, faintByte)
            // Pane starts at x=480 on width=1300 -> paneWidth=820; border at xFromPaneLeft=817..819 (last 3px).
            let img = try render(
                width: 1300, height: 1600, sidebarWidth: 480,
                title: "EDGE CLIPPED (14)", theme: theme,
                labels: [
                    Label(rightClipped, x: 136, yTop: 210, fontSize: 20),
                    Label(overwide, x: 136, yTop: 390, fontSize: 21),
                    Label(nearEdge, x: 136, yTop: 570, fontSize: 20),
                    Label(completeLong, x: 136, yTop: 750, fontSize: 20),
                ],
                bubbles: [
                    Bubble("First right clipped msg", yTop: 238, width: 460),
                    Bubble("Second overwide unclipped msg", yTop: 418, width: 460),
                    Bubble("Third faint border clip msg", yTop: 598, width: 460),
                    Bubble("Fourth complete long control", yTop: 778, width: 460),
                ],
                overlays: [
                    // Faint anti-aliased clipped stroke (delta = 10, below inkThresh 12, >= 8) in rightmost 3 cols of label 2.
                    RectOverlay(xFromPaneLeft: 817, yTop: 573, width: 3, height: 18, fill: faintBorder),
                ]
            )
            let res = try runSpatialRereadOnly(
                on: img,
                bubblePrefixes: ["First", "Second", "Third", "Fourth"],
                window: UInt32(920 + idx)
            )
            XCTAssertEqual(res.actors.count, 4, "theme=\(theme.name)")
            XCTAssertEqual(res.actors[0], "peer", "Right-clipped label must refuse as peer (theme=\(theme.name))")
            XCTAssertEqual(res.actors[1], "peer", "Overwide (> 0.80 relWidth) label must refuse rather than truncate (theme=\(theme.name))")
            XCTAssertEqual(res.actors[2], "peer", "Faint AA right-border ink must refuse as peer (theme=\(theme.name))")
            XCTAssertEqual(normalizeParens(res.actors[3]), completeLong,
                           "Paired complete long control must still recover verbatim (theme=\(theme.name))")

            // Direct geometry check: right-clipped (0) and faint-border-clipped (2) return nil immediately
            // without spending Vision rereads, while unclipped complete (3) returns a full crop.
            XCTAssertNil(try locateBand(for: res.bubbles[0], paneLeft: res.paneLeft, rgba: res.rgba),
                         "Right-clipped band must return nil directly (theme=\(theme.name))")
            XCTAssertNil(try locateBand(for: res.bubbles[2], paneLeft: res.paneLeft, upper: res.bubbles[1], rgba: res.rgba),
                         "Faint right-border clipped band must return nil directly (theme=\(theme.name))")
            XCTAssertNotNil(try locateBand(for: res.bubbles[3], paneLeft: res.paneLeft, upper: res.bubbles[2], rgba: res.rgba),
                            "Paired unclipped complete band must locate cleanly (theme=\(theme.name))")
        }
    }

    /// Early-stop mid-name negative controls: ink reappearing after a wide horizontal gap (> maxGapCols)
    /// must never stop early and authorize only the leading prefix, whether the trailing ink hits the
    /// right edge or is a faint unclipped token. Paired with normal intra-name spacing positive control.
    func testPostGapContinuingInkNeverEarlyStopsIntoLeadingPrefix() throws {
        for (idx, theme) in [Theme.darkDim1E, Theme.lightFaint].enumerated() {
            let faintTrailingColor = theme.name == "dark"
                ? NSColor(calibratedWhite: 0.21, alpha: 1.0) // delta ~23 on canvas 30 (visible to inkThresh, faint for Vision)
                : NSColor(calibratedWhite: 0.86, alpha: 1.0) // delta ~24 on canvas 243
            let img = try render(
                width: 1300, height: 1600, sidebarWidth: 480,
                title: "GAP GUARD (10)", theme: theme,
                labels: [
                    // Row 0: prefix + wide gap (>140px) + continuing tail clipped at right edge.
                    Label("Alex Rivera", x: 136, yTop: 210, fontSize: 20),
                    Label("Distributed Storage Engineering Team Lead", x: 390, yTop: 210, fontSize: 20),
                    // Row 1: prefix + wide gap (>130px) + unclipped faint trailing token.
                    Label("Lin Zhou", x: 136, yTop: 390, fontSize: 20),
                    Label("Core", x: 370, yTop: 390, fontSize: 20, color: faintTrailingColor),
                    // Row 2 (positive control): normal intra-name spacing (< maxGapCols).
                    Label("Chen Wei 08", x: 136, yTop: 570, fontSize: 20),
                ],
                bubbles: [
                    Bubble("First wide gap right clipped msg", yTop: 238, width: 460),
                    Bubble("Second wide gap faint tail msg", yTop: 418, width: 460),
                    Bubble("Third normal spaced positive msg", yTop: 598, width: 460),
                ]
            )
            let res = try runSpatialRereadOnly(
                on: img,
                bubblePrefixes: ["First", "Second", "Third"],
                window: UInt32(930 + idx)
            )
            XCTAssertEqual(res.actors.count, 3, "theme=\(theme.name)")
            XCTAssertEqual(res.actors[0], "peer",
                           "Wide gap + right-clipped tail must never authorize leading prefix (theme=\(theme.name))")
            XCTAssertEqual(res.actors[1], "peer",
                           "Wide gap + unclipped trailing ink must never early-stop into prefix (theme=\(theme.name))")
            XCTAssertEqual(res.actors[2], "Chen Wei 08",
                           "Normal spaced name positive control must recover complete (theme=\(theme.name))")

            XCTAssertNil(try locateBand(for: res.bubbles[0], paneLeft: res.paneLeft, rgba: res.rgba),
                         "Post-gap clipped band must return nil directly (theme=\(theme.name))")
            XCTAssertNil(try locateBand(for: res.bubbles[1], paneLeft: res.paneLeft, upper: res.bubbles[0], rgba: res.rgba),
                         "Post-gap trailing ink band must return nil directly (theme=\(theme.name))")
        }
    }

    /// Edge geometry control: a long name whose left half (within the anchor vertical scan column)
    /// contains only lowercase x-height letters while its right half contains tall ascenders,
    /// detached dots, and descenders must still expand vertically and recover complete; a paired
    /// negative control with an upper obstacle intruding above ONLY the right half must refuse.
    func testRightHalfAscendersDescendersRecoverWhileRightHalfTopObstacleRefuses() throws {
        // Left prefix uses only lowercase x-height letters (no ascenders/descenders in verticalScanRight),
        // while the right tail past verticalScanRight contains tall ascenders, detached dot, and descenders.
        let lowerLeftTallRight = "core server room user area zone crew owner menu source (Bigpy)"

        for (idx, theme) in [Theme.darkDim1E, Theme.lightFaint].enumerated() {
            let obstacleFill = theme.name == "dark" ? RGB.hex(90, 90, 90) : RGB.hex(170, 170, 170)
            let img = try render(
                width: 1300, height: 1600, sidebarWidth: 480,
                title: "VERTICAL REFINE (11)", theme: theme,
                labels: [
                    Label(lowerLeftTallRight, x: 136, yTop: 210, fontSize: 20),
                    Label(lowerLeftTallRight, x: 136, yTop: 390, fontSize: 20),
                ],
                bubbles: [
                    Bubble("First lower left tall right msg", yTop: 238, width: 460),
                    Bubble("Second right half top obstacle", yTop: 418, width: 460),
                ],
                overlays: [
                    // Intrudes into the 3px clearTop rows strictly above the right half (x=620..710) of label 1.
                    RectOverlay(xFromPaneLeft: 620, yTop: 382, width: 90, height: 10, fill: obstacleFill),
                ]
            )
            let res = try runSpatialRereadOnly(
                on: img,
                bubblePrefixes: ["First", "Second"],
                window: UInt32(940 + idx)
            )
            let band0 = try locateBand(for: res.bubbles[0], paneLeft: res.paneLeft, rgba: res.rgba)
            XCTAssertNotNil(band0, "Long label with right-half ascenders/descenders must locate band (theme=\(theme.name))")
            XCTAssertEqual(res.actors.count, 2, "theme=\(theme.name)")
            XCTAssertEqual(normalizeParens(res.actors[0]), lowerLeftTallRight,
                           "Long label with right-half ascenders/descenders must recover complete (theme=\(theme.name))")
            XCTAssertEqual(res.actors[1], "peer",
                           "Upper obstacle intruding above right half must refuse as peer (theme=\(theme.name))")
            XCTAssertNil(try locateBand(for: res.bubbles[1], paneLeft: res.paneLeft, upper: res.bubbles[0], rgba: res.rgba),
                         "Right-half clearTop intrusion must return nil directly (theme=\(theme.name))")
        }
    }

    /// Edge scrollbar control: a continuous far-right vertical scrollbar does not break recovery
    /// of complete long or short nicknames, while a label clipped against that scrollbar is refused.
    func testFarRightVerticalScrollbarExcludedWhileScrollbarClippedLabelRefused() throws {
        let completeLong = "Alex Rivera Platform Engineering Core Storage Systems Lead (Bob)"
        let scrollbarClipped = "Samantha Chen Distributed Storage Infrastructure Reliability Engineering Lead"

        for (idx, theme) in [Theme.darkDim1E, Theme.lightFaint].enumerated() {
            let img = try render(
                width: 1300, height: 1600, sidebarWidth: 480,
                title: "SCROLLBAR EDGE (15)", theme: theme,
                labels: [
                    Label(completeLong, x: 136, yTop: 210, fontSize: 20),
                    Label(scrollbarClipped, x: 136, yTop: 390, fontSize: 20),
                    Label("陈", x: 136, yTop: 570, fontSize: 18),
                ],
                bubbles: [
                    Bubble("First unclipped with scrollbar", yTop: 238, width: 460),
                    Bubble("Second clipped at scrollbar", yTop: 418, width: 460),
                    Bubble("Third short with scrollbar", yTop: 598, width: 460),
                ],
                drawScrollbar: true
            )
            let res = try runSpatialRereadOnly(
                on: img,
                bubblePrefixes: ["First", "Second", "Third"],
                window: UInt32(950 + idx)
            )
            XCTAssertEqual(res.actors.count, 3, "theme=\(theme.name)")
            XCTAssertEqual(normalizeParens(res.actors[0]), completeLong,
                           "Complete long label with far-right scrollbar must recover complete (theme=\(theme.name))")
            XCTAssertEqual(res.actors[1], "peer",
                           "Label clipped against far-right scrollbar must refuse as peer (theme=\(theme.name))")
            XCTAssertEqual(res.actors[2], "陈",
                           "Short label with far-right scrollbar must recover (theme=\(theme.name))")
            XCTAssertNil(try locateBand(for: res.bubbles[1], paneLeft: res.paneLeft, upper: res.bubbles[0], rgba: res.rgba),
                         "Scrollbar-clipped band must return nil directly (theme=\(theme.name))")
        }
    }
}
