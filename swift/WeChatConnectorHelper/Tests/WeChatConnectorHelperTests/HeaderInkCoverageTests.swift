import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import WeChatConnectorHelper

/// Focused tests for post-OCR header ink coverage (`HeaderInkCoverage.swift`),
/// covering all 15 thin-line/split-column baseline monochrome leaks from Probe 5,
/// leading/infix/detached-count symbol controls, and positive controls for real
/// labels, controls, dim text, wide fonts, and display resampling.
final class HeaderInkCoverageTests: XCTestCase {
    private typealias Sensor = NativeWeChatOCRSensor

    private func makeSensor() -> Sensor {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wx-inkcov-test-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let engine = EngineManager(dataDir: dir, baseURL: URL(string: "http://127.0.0.1:1")!)
        return Sensor(engine: engine, isPaused: { false }, onCaptureSummary: { _, _ in })
    }

    private func hexColor(_ hex: Int) -> NSColor {
        NSColor(
            deviceRed: CGFloat((hex >> 16) & 0xFF) / 255.0,
            green: CGFloat((hex >> 8) & 0xFF) / 255.0,
            blue: CGFloat(hex & 0xFF) / 255.0,
            alpha: 1.0
        )
    }

    @discardableResult
    private func drawText(
        _ text: String,
        x: CGFloat,
        top: CGFloat,
        height: CGFloat,
        size: CGFloat = 32,
        weight: NSFont.Weight = .medium,
        color: NSColor,
        fontName: String? = nil
    ) -> CGSize {
        let font = fontName.flatMap { NSFont(name: $0, size: size) }
            ?? NSFont.systemFont(ofSize: size, weight: weight)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let ns = text as NSString
        let sz = ns.size(withAttributes: attrs)
        ns.draw(at: NSPoint(x: x, y: height - top - sz.height), withAttributes: attrs)
        return sz
    }

    private func drawSFSymbol(
        _ name: String,
        x: CGFloat,
        centerYFromTop: CGFloat,
        height: CGFloat,
        side: CGFloat,
        weight: NSFont.Weight = .regular,
        color: NSColor
    ) throws {
        let conf = NSImage.SymbolConfiguration(pointSize: side, weight: weight)
            .applying(.init(paletteColors: [color]))
        let sym = try XCTUnwrap(
            NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(conf)
        )
        let sh = side * sym.size.height / max(1, sym.size.width)
        sym.draw(in: NSRect(x: x, y: height - centerYFromTop - sh / 2, width: side, height: sh))
    }

    private func renderScene(
        width: Int = 1400,
        height: Int = 520,
        sidebarWidth: Int = 420,
        headerHeight: Int = 114,
        dark: Bool = true,
        fontSmoothing: Bool = false,
        scaleTo: CGFloat = 1.0,
        drawHeader: (CGContext, CGFloat, CGFloat, CGFloat) -> Void
    ) throws -> CGImage {
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(fontSmoothing)
        ctx.setShouldSmoothFonts(fontSmoothing)
        let w = CGFloat(width), h = CGFloat(height), sideW = CGFloat(sidebarWidth)
        let bg = dark ? hexColor(0x1E1E1E) : hexColor(0xF5F5F5)
        let div = dark ? hexColor(0x2B2B2B) : hexColor(0xD8D8D8)
        let fg = dark ? hexColor(0xE2E2E2) : hexColor(0x1A1A1A)
        let bubble = dark ? hexColor(0x2C2C2C) : hexColor(0xFFFFFF)

        ctx.setFillColor(bg.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        if sidebarWidth > 0 {
            ctx.setFillColor((dark ? hexColor(0x1B1B1B) : hexColor(0xEFEFEF)).cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: sideW, height: h))
            ctx.setFillColor(div.cgColor)
            ctx.fill(CGRect(x: sideW - 1, y: 0, width: 2, height: h))
        }
        ctx.setFillColor(div.cgColor)
        ctx.fill(CGRect(x: sideW, y: h - CGFloat(headerHeight), width: w - sideW, height: 2))
        ctx.fill(CGRect(x: sideW, y: 120, width: w - sideW, height: 2))
        ctx.setFillColor(bubble.cgColor)
        ctx.fill(CGRect(x: sideW + 100, y: h - CGFloat(headerHeight) - 180,
                        width: min(560, w - sideW - 140), height: 64))

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        drawHeader(ctx, w, h, sideW)
        _ = drawText("Synthetic verification message body", x: sideW + 120,
                     top: CGFloat(headerHeight) + 132, height: h, size: 28, weight: .regular, color: fg)
        NSGraphicsContext.restoreGraphicsState()

        let raw = try XCTUnwrap(ctx.makeImage())
        guard scaleTo != 1.0 else { return raw }
        let nw = Int(round(CGFloat(width) * scaleTo)), nh = Int(round(CGFloat(height) * scaleTo))
        let sctx = try XCTUnwrap(CGContext(
            data: nil, width: nw, height: nh, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        sctx.interpolationQuality = .high
        sctx.draw(raw, in: CGRect(x: 0, y: 0, width: nw, height: nh))
        return try XCTUnwrap(sctx.makeImage())
    }

    // MARK: - 1. All 15 remaining thin-line / split-column baseline leaks from Probe 5

    func testAll15RemainingThinLineMonochromeLeaksFailClosedWithoutMisrouting() throws {
        let sensor = makeSensor()
        let baseName = "木工小课堂"
        let allowBase = ChatAmbientPolicy(
            allowSessions: [ChatAmbientPolicy.canonicalSessionID(for: baseName)],
            defaultAllowedTier: "shareable"
        )
        let paneLeft = 420.0 / 1400.0
        let leaks15: [(glyph: String, dark: Bool, size: CGFloat)] = [
            // Light mode (8)
            ("🗯️", false, 28),
            ("🎶", false, 28),
            ("🖱️", false, 28),
            ("🕷️", false, 28),
            ("⚓", false, 28),
            ("💭", false, 32),
            ("🖱️", false, 32),
            ("🕷️", false, 32),
            // Dark mode (7)
            ("🖤", true, 28),
            ("🎶", true, 28),
            ("🕸️", true, 28),
            ("⚓", true, 28),
            ("👣", true, 32),
            ("🖤", true, 32),
            ("🎶", true, 32),
        ]

        var failures: [String] = []
        for c in leaks15 {
            let img = try renderScene(dark: c.dark) { _, _, h, sideW in
                let fg = c.dark ? self.hexColor(0xE2E2E2) : self.hexColor(0x1A1A1A)
                let tsz = self.drawText(baseName, x: sideW + 40, top: 34, height: h, size: 32, weight: .medium, color: fg)
                _ = self.drawText(c.glyph, x: sideW + 40 + tsz.width + 12,
                                  top: 34 + (32 - c.size) * 0.5, height: h, size: c.size, weight: .regular, color: fg)
            }
            let diag = try sensor.diagnoseChatHeader(img, paneLeft: paneLeft)
            let route = try sensor.routeCapturedImage(
                img, surface: .chat, windowTitle: "微信", genericTitle: true,
                paneLeft: paneLeft, inputFloor: 0.2, window: 40, policy: allowBase
            )
            let blockedRoute: Bool
            if case .noHeader = route { blockedRoute = true } else { blockedRoute = false }
            if diag.header != nil || diag.miss == nil || !blockedRoute {
                failures.append(
                    "'\(c.glyph)' dark=\(c.dark) size=\(Int(c.size)): " +
                    "diag=(header:\(diag.header?.label ?? "nil"),miss:\(diag.miss?.rawValue ?? "nil")) route=\(route)"
                )
            }
        }
        XCTAssertTrue(
            failures.isEmpty,
            "Thin-line monochrome baseline leaks still admitted (\(failures.count)/\(leaks15.count)):\n"
            + failures.joined(separator: "\n")
        )
    }

    // MARK: - 2. Leading, infix, detached-count gap, standalone circle, and clipped-prefix controls

    func testLeadingInfixGapSymbolsStandaloneCircleAndClippedPrefixStayBlocked() throws {
        let sensor = makeSensor()
        let paneLeft = 420.0 / 1400.0
        let baseName = "木工小课堂"
        let allowBase = ChatAmbientPolicy(
            allowSessions: [ChatAmbientPolicy.canonicalSessionID(for: baseName)],
            defaultAllowedTier: "shareable"
        )

        // 2a. Leading and infix thin-line monochrome symbols must not collapse into the plain base name
        let variants: [(id: String, text: String, dark: Bool)] = [
            ("leading-anchor-dark", "⚓ 木工小课堂", true),
            ("leading-web-dark", "🕸️ 木工小课堂", true),
            ("leading-heart-dark", "🖤 木工小课堂", true),
            ("leading-thought-light", "💭 木工小课堂", false),
            ("infix-anchor-dark", "木工 ⚓ 小课堂", true),
        ]
        for v in variants {
            let img = try renderScene(dark: v.dark) { _, _, h, sideW in
                let fg = v.dark ? self.hexColor(0xE2E2E2) : self.hexColor(0x1A1A1A)
                _ = self.drawText(v.text, x: sideW + 40, top: 34, height: h, size: 32, weight: .medium, color: fg)
            }
            let route = try sensor.routeCapturedImage(
                img, surface: .chat, windowTitle: "微信", genericTitle: true,
                paneLeft: paneLeft, inputFloor: 0.2, window: 41, policy: allowBase
            )
            if case .produced(let label, _, _) = route {
                XCTFail("\(v.id) must never route into plain base room; admitted '\(label)'")
            }
        }

        // 2b. Real thin-line emojis placed inside a detached-count gap MUST stay blocked (never exempted like hollow circle)
        let groupBase = "架构组"
        let allowGroup = ChatAmbientPolicy(
            allowSessions: [ChatAmbientPolicy.canonicalSessionID(for: "\(groupBase) (16)")],
            defaultAllowedTier: "shareable"
        )
        for (glyph, dark) in [("⚓", true), ("🕸️", true), ("🖤", true), ("💭", false)] {
            let img = try renderScene(width: 1800, height: 520, sidebarWidth: 560, dark: dark) { _, _, h, sideW in
                let fg = dark ? self.hexColor(0xE2E2E2) : self.hexColor(0x1A1A1A)
                let tw = self.drawText(groupBase, x: sideW + 44, top: 34, height: h, size: 32, weight: .medium, color: fg).width
                _ = self.drawText(glyph, x: sideW + 44 + tw + 26, top: 36, height: h, size: 28, weight: .regular, color: fg)
                _ = self.drawText("(16)", x: sideW + 44 + tw + 84, top: 34, height: h, size: 32, weight: .medium, color: fg)
            }
            let route = try sensor.routeCapturedImage(
                img, surface: .chat, windowTitle: "微信", genericTitle: true,
                paneLeft: 560.0 / 1800.0, inputFloor: 0.2, window: 42, policy: allowGroup
            )
            guard case .noHeader = route else {
                XCTFail("Emoji '\(glyph)' in detached-count gap dark=\(dark) must fail closed, got \(route)")
                continue
            }
        }

        // 2c. Standalone hollow circle with NO trailing detached count must stay blocked
        let loneCircleImg = try renderScene(width: 1400, height: 520, sidebarWidth: 420, dark: false) { ctx, _, h, sideW in
            let fg = self.hexColor(0x1A1A1A)
            let tw = self.drawText(groupBase, x: sideW + 44, top: 34, height: h, size: 32, weight: .medium, color: fg).width
            ctx.setStrokeColor(gray: 0.48, alpha: 1)
            ctx.setLineWidth(2)
            ctx.strokeEllipse(in: CGRect(x: sideW + 44 + tw + 26, y: h - 62, width: 22, height: 22))
        }
        let loneDiag = try sensor.diagnoseChatHeader(loneCircleImg, paneLeft: paneLeft)
        XCTAssertNil(loneDiag.header, "Standalone trailing circle without detached count must fail closed")
        XCTAssertNotNil(loneDiag.miss)

        // 2d. Left-clipped prefix still stays blocked
        let clippedImg = try renderScene(width: 1400, height: 520, sidebarWidth: 420, dark: true) { _, _, h, sideW in
            let fg = self.hexColor(0xE2E2E2)
            _ = self.drawText("木工小课堂", x: sideW - 14, top: 34, height: h, size: 32, weight: .medium, color: fg)
        }
        let clippedDiag = try sensor.diagnoseChatHeader(clippedImg, paneLeft: paneLeft)
        XCTAssertNil(clippedDiag.header, "Left-clipped title must remain rejected")
        XCTAssertEqual(clippedDiag.miss, .layout)
    }

    // MARK: - 3. Paired positive controls: real labels, controls, dim text, wide fonts, and resampling

    func testRealLabelsControlsDimWideFontsAndRescaledHeadersStayAccepted() throws {
        let sensor = makeSensor()
        let paneLeft = 420.0 / 1400.0

        struct PosCase {
            let id: String
            let drawTitle: String
            let expectedTitle: String
            let dark: Bool
            let fg: NSColor?
            let weight: NSFont.Weight
            let smooth: Bool
            let scale: CGFloat
            let fontName: String?
            let sfControl: String?
            let toolbar: Bool
        }

        let cases: [PosCase] = [
            PosCase(id: "regular-cjk-dark", drawTitle: "木工小课堂", expectedTitle: "木工小课堂",
                    dark: true, fg: nil, weight: .regular, smooth: false, scale: 1.0, fontName: nil, sfControl: nil, toolbar: false),
            PosCase(id: "tight-cjk-count-light", drawTitle: "木工小课堂 (28)", expectedTitle: "木工小课堂 (28)",
                    dark: false, fg: nil, weight: .medium, smooth: true, scale: 1.0, fontName: nil, sfControl: nil, toolbar: false),
            PosCase(id: "split-radical-cjk-bold", drawTitle: "川小心明汉课堂", expectedTitle: "川小心明汉课堂",
                    dark: true, fg: nil, weight: .bold, smooth: true, scale: 1.0, fontName: nil, sfControl: nil, toolbar: false),
            PosCase(id: "dim-dark-0.28", drawTitle: "墨韵画室 (42)", expectedTitle: "墨韵画室 (42)",
                    dark: true, fg: NSColor(srgbRed: 0.28, green: 0.28, blue: 0.28, alpha: 1),
                    weight: .medium, smooth: false, scale: 1.0, fontName: nil, sfControl: nil, toolbar: false),
            PosCase(id: "dim-light-0.76", drawTitle: "产品讨论群 (27)", expectedTitle: "产品讨论群 (27)",
                    dark: false, fg: NSColor(srgbRed: 0.76, green: 0.76, blue: 0.76, alpha: 1),
                    weight: .medium, smooth: false, scale: 1.0, fontName: nil, sfControl: nil, toolbar: false),
            PosCase(id: "wide-font-multiword-short-tail", drawTitle: "Project Alpha X", expectedTitle: "Project Alpha X",
                    dark: true, fg: nil, weight: .medium, smooth: true, scale: 1.0, fontName: "Menlo-Regular", sfControl: nil, toolbar: false),
            PosCase(id: "pingfang-semibold-1.25x", drawTitle: "锦囊曦光群 (128)", expectedTitle: "锦囊曦光群 (128)",
                    dark: true, fg: NSColor(srgbRed: 0.90, green: 0.90, blue: 0.88, alpha: 1),
                    weight: .semibold, smooth: true, scale: 1.25, fontName: "PingFangSC-Semibold", sfControl: nil, toolbar: false),
            PosCase(id: "downscale-0.85x", drawTitle: "端侧架构研发群 (16)", expectedTitle: "端侧架构研发群 (16)",
                    dark: true, fg: nil, weight: .medium, smooth: true, scale: 0.85, fontName: nil, sfControl: nil, toolbar: false),
            PosCase(id: "latin-antialiased-1.25x", drawTitle: "Product Team Q&A (16)", expectedTitle: "Product Team Q&A (16)",
                    dark: false, fg: nil, weight: .bold, smooth: true, scale: 1.25, fontName: nil, sfControl: nil, toolbar: false),
            PosCase(id: "emoji-bell-dark", drawTitle: "木工小课堂 🔔", expectedTitle: "木工小课堂",
                    dark: true, fg: nil, weight: .medium, smooth: false, scale: 1.0, fontName: nil, sfControl: nil, toolbar: false),
            PosCase(id: "emoji-muted-light", drawTitle: "木工小课堂 🔕", expectedTitle: "木工小课堂",
                    dark: false, fg: nil, weight: .medium, smooth: false, scale: 1.0, fontName: nil, sfControl: nil, toolbar: false),
            PosCase(id: "emoji-pin-dark", drawTitle: "木工小课堂 📌", expectedTitle: "木工小课堂",
                    dark: true, fg: nil, weight: .medium, smooth: false, scale: 1.0, fontName: nil, sfControl: nil, toolbar: false),
            PosCase(id: "sf-bell-slash-and-toolbar", drawTitle: "木工小课堂 (24)", expectedTitle: "木工小课堂 (24)",
                    dark: true, fg: nil, weight: .medium, smooth: false, scale: 1.0, fontName: nil, sfControl: "bell.slash", toolbar: true),
            PosCase(id: "sf-pin-fill-light", drawTitle: "木工小课堂 (24)", expectedTitle: "木工小课堂 (24)",
                    dark: false, fg: nil, weight: .medium, smooth: false, scale: 1.0, fontName: nil, sfControl: "pin.fill", toolbar: true),
        ]

        var failures: [String] = []
        for c in cases {
            let img = try renderScene(dark: c.dark, fontSmoothing: c.smooth, scaleTo: c.scale) { _, w, h, sideW in
                let fg = c.fg ?? (c.dark ? self.hexColor(0xE2E2E2) : self.hexColor(0x1A1A1A))
                let sz = self.drawText(c.drawTitle, x: sideW + 40, top: 34, height: h, size: 32,
                                       weight: c.weight, color: fg, fontName: c.fontName)
                let dim = c.dark ? self.hexColor(0x8A8A8A) : self.hexColor(0x767676)
                if let sf = c.sfControl {
                    try? self.drawSFSymbol(sf, x: sideW + 40 + sz.width + 14,
                                           centerYFromTop: 54, height: h, side: 26, color: dim)
                }
                if c.toolbar {
                    try? self.drawSFSymbol("phone", x: w - 204, centerYFromTop: 55, height: h, side: 28, color: dim)
                    try? self.drawSFSymbol("video", x: w - 134, centerYFromTop: 55, height: h, side: 28, color: dim)
                    try? self.drawSFSymbol("ellipsis", x: w - 64, centerYFromTop: 55, height: h, side: 28, color: dim)
                }
            }
            let diag = try sensor.diagnoseChatHeader(img, paneLeft: paneLeft)
            let expectedKey = ChatAmbientPolicy.canonicalSessionKey(for: c.expectedTitle)
            let actualKey = diag.header.map { ChatAmbientPolicy.canonicalSessionKey(for: $0.label) }
            if diag.miss != nil || actualKey != expectedKey {
                failures.append("\(c.id): got header=\(diag.header?.label ?? "nil") miss=\(diag.miss?.rawValue ?? "none")")
            }
        }
        XCTAssertTrue(
            failures.isEmpty,
            "Positive real headers over-rejected (\(failures.count)/\(cases.count)):\n"
            + failures.joined(separator: "\n")
        )
    }

    func testTightMonochromeSymbolCannotBecomeAnAsteriskRoom() throws {
        let sensor = makeSensor()
        let base = "木工小课堂"
        let starred = base + "*"
        let allow = ChatAmbientPolicy(
            allowSessions: Set([base, starred].map(ChatAmbientPolicy.canonicalSessionID(for:))),
            defaultAllowedTier: "shareable"
        )
        for dark in [true, false] {
            for line in [base + "🕷️", starred, "Weekly Notes*"] {
                let img = try renderScene(dark: dark) { _, _, h, s in
                    self.drawText(line, x: s + 40, top: 34, height: h, size: 32, weight: .medium,
                                  color: self.hexColor(dark ? 0xE2E2E2 : 0x1A1A1A))
                }
                let header = try sensor.diagnoseChatHeader(img, paneLeft: 420.0 / 1400)
                if line.last == "*" {
                    XCTAssertEqual(header.header?.label, line, "dark \(dark), \(String(describing: header.miss))")
                } else {
                    XCTAssertNotEqual(header.header?.label, starred, "dark \(dark)")
                    let output = try sensor.routeCapturedImage(img, surface: .chat, windowTitle: "微信", genericTitle: true,
                        paneLeft: 420.0 / 1400, inputFloor: 0.2, window: 45, policy: allow)
                    if case .produced(let label, _, _) = output {
                        XCTFail("Pictograph routed to \(label) dark \(dark)")
                    }
                }
            }
        }
    }
}
