import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import WeChatConnectorHelper

/// Focused regression and baseline-closure tests for monochrome and low-chroma
/// pictograph detection in `HeaderSymbols.hasUnresolvedHeaderSymbol`, paired
/// with dense/off-white/tinted/scaled text and supported-control positive controls.
final class HeaderMonochromeTests: XCTestCase {
    private typealias Sensor = NativeWeChatOCRSensor

    private func makeSensor(known: [(sid: String, name: String)] = []) -> Sensor {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wx-mono-test-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let engine = EngineManager(dataDir: dir, baseURL: URL(string: "http://127.0.0.1:1")!)
        engine.replaceKnownSessions(known)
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
        bgOverride: NSColor? = nil,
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
        let bg = bgOverride ?? (dark ? hexColor(0x1E1E1E) : hexColor(0xF5F5F5))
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
        let nw = Int(round(CGFloat(width) * scaleTo))
        let nh = Int(round(CGFloat(height) * scaleTo))
        let sctx = try XCTUnwrap(CGContext(
            data: nil, width: nw, height: nh, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        sctx.interpolationQuality = .high
        sctx.draw(raw, in: CGRect(x: 0, y: 0, width: nw, height: nh))
        return try XCTUnwrap(sctx.makeImage())
    }

    private func wasErasedByHeaderControls(_ image: CGImage, sensor: Sensor, paneLeft: Double) throws -> Bool {
        let bounds = sensor.headerBounds(image, paneLeft: paneLeft)
        let cropX = ceil(Double(image.width) * paneLeft)
        let paneW = floor(Double(image.width) - cropX)
        let rightReserve = min(paneW * 0.24, max(88.0, paneW * 0.10))
        let cropW = Int(floor(paneW - rightReserve))
        let pane = try XCTUnwrap(image.cropping(to: CGRect(x: cropX, y: 0, width: paneW, height: CGFloat(bounds.titleEnd))))
        let origCrop = try XCTUnwrap(pane.cropping(to: CGRect(x: 0, y: 0, width: cropW, height: pane.height)))
        let masked = try XCTUnwrap(Sensor.excludingHeaderControls(pane, cropWidth: cropW))
        let b1 = try XCTUnwrap(Sensor.RGBABuffer(cgImage: origCrop))
        let b2 = try XCTUnwrap(Sensor.RGBABuffer(cgImage: masked))
        return !b1.bytes.elementsEqual(b2.bytes)
    }

    private func assertBlockedAsSymbol(
        cases: [(glyph: String, dark: Bool, size: CGFloat)],
        label: String
    ) throws {
        let sensor = makeSensor()
        let baseName = "木工小课堂"
        let allowBase = ChatAmbientPolicy(
            allowSessions: [ChatAmbientPolicy.canonicalSessionID(for: baseName)],
            defaultAllowedTier: "shareable"
        )
        let paneLeft = 420.0 / 1400.0
        var failures: [String] = []

        for c in cases {
            let img = try renderScene(dark: c.dark) { _, _, h, sideW in
                let fg = c.dark ? self.hexColor(0xE2E2E2) : self.hexColor(0x1A1A1A)
                let sz = self.drawText(baseName, x: sideW + 40, top: 34, height: h, size: 32, weight: .medium, color: fg)
                _ = self.drawText(c.glyph, x: sideW + 40 + sz.width + 12, top: 34 + (32 - c.size) * 0.5,
                                  height: h, size: c.size, weight: .regular, color: fg)
            }
            let erased = try wasErasedByHeaderControls(img, sensor: sensor, paneLeft: paneLeft)
            let diag = try sensor.diagnoseChatHeader(img, paneLeft: paneLeft)
            let route = try sensor.routeCapturedImage(
                img, surface: .chat, windowTitle: "微信", genericTitle: true,
                paneLeft: paneLeft, inputFloor: 0.2, window: 20, policy: allowBase
            )
            let blockedRoute: Bool
            if case .noHeader(.symbol) = route { blockedRoute = true } else { blockedRoute = false }
            if erased || diag.header != nil || diag.miss != .symbol || !blockedRoute {
                failures.append(
                    "'\(c.glyph)' dark=\(c.dark) size=\(Int(c.size)): erased=\(erased) " +
                    "diag=(header:\(diag.header?.label ?? "nil"),miss:\(diag.miss?.rawValue ?? "nil")) route=\(route)"
                )
            }
        }
        XCTAssertTrue(
            failures.isEmpty,
            "\(label) failed (\(failures.count)/\(cases.count)):\n" + failures.joined(separator: "\n")
        )
    }

    // MARK: - 1. All 20 AcceptanceHeadReproTests.testRepro2 + 4 Probe 5 28px monochrome regressions

    func testMonochromeEmojiRegressionsBlockedAndNeverMisrouteToPlainBase() throws {
        let regressions: [(glyph: String, dark: Bool, size: CGFloat)] = [
            // 20 cases from AcceptanceHeadReproTests.testRepro2_MonochromeEmojiRegressions
            ("🕊️", true, 32), ("🕊️", false, 32),
            ("🐑", true, 32), ("🐑", true, 28),
            ("🦓", false, 32),
            ("🐺", false, 32),
            ("🎥", true, 32), ("🎥", true, 28),
            ("💿", true, 28), ("💿", false, 32),
            ("🦷", false, 32), ("🦷", false, 28),
            ("🌫️", false, 32), ("🌫️", false, 28),
            ("🔎", true, 32),
            ("🔦", true, 32),
            ("🐜", true, 32),
            ("♠️", true, 32), ("♣️", true, 32),
            ("◼️", false, 32),
            // 4 additional 28px regressions from Probe 5
            ("🕊️", true, 28),
            ("💿", false, 28),
            ("♠️", true, 28),
            ("♣️", true, 28),
        ]
        try assertBlockedAsSymbol(cases: regressions, label: "Monochrome emoji regressions")
    }

    // MARK: - 2. Closed baseline monochrome & low-chroma pictograph leaks in the same family

    func testBaselineMonochromePictographLeaksClosed() throws {
        let closedBaselineLeaks: [(glyph: String, dark: Bool, size: CGFloat)] = [
            ("🐑", false, 28),
            ("⚪", false, 28), ("⚪", false, 32),
            ("⬜", false, 28), ("⬜", false, 32),
            ("◾", false, 28), ("◾", false, 32),
            ("◽", false, 28), ("◽", false, 32), ("◽", true, 28), ("◽", true, 32),
            ("🤍", false, 28), ("🤍", false, 32),
            ("🗯️", true, 28),
            ("💀", true, 28),
            ("🎙️", false, 32), ("🎙️", true, 32),
            ("🔌", false, 32), ("🔌", true, 28), ("🔌", true, 32),
            ("🗑️", false, 32), ("🗑️", true, 28), ("🗑️", true, 32),
            ("🔗", true, 28), ("🔗", true, 32),
            ("🔦", true, 28),
            ("🕷️", true, 28),
            ("🐜", true, 28),
            ("📎", true, 28),
            ("🌑", true, 32),
        ]
        try assertBlockedAsSymbol(cases: closedBaselineLeaks, label: "Closed baseline monochrome leaks")
    }

    // MARK: - 3. Paired positive controls: dense/off-white/tinted/scaled text and supported controls

    func testMonochromeSignalsDoNotRejectDenseOffWhiteTintedOrScaledHeaders() throws {
        let sensor = makeSensor()
        let paneLeft = 420.0 / 1400.0

        // 3a. Direct pixel-level sweep over dense CJK/Latin/digit/punctuation strips
        let denseStrip = "囊 曦 墨 黑 霸 繁 警 赢 魔 餐 鑫 鬱 家 影 東 旗 福 群 冕 M W B Q 8 0 # @ % & (16) (128)"
        let directThemes: [(String, NSColor, [NSColor])] = [
            ("dark", NSColor(srgbRed: 0.10, green: 0.10, blue: 0.10, alpha: 1), [
                NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1),
                NSColor(srgbRed: 0.92, green: 0.92, blue: 0.90, alpha: 1), // warm off-white
                NSColor(srgbRed: 0.85, green: 0.87, blue: 0.90, alpha: 1), // cool off-white
                NSColor(srgbRed: 0.78, green: 0.83, blue: 0.91, alpha: 1), // uniformly tinted blue-grey (chroma 33)
                NSColor(srgbRed: 0.45, green: 0.45, blue: 0.45, alpha: 1),
                NSColor(srgbRed: 0.28, green: 0.28, blue: 0.28, alpha: 1),
            ]),
            ("light", NSColor(srgbRed: 0.96, green: 0.96, blue: 0.96, alpha: 1), [
                NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 1),
                NSColor(srgbRed: 0.12, green: 0.12, blue: 0.12, alpha: 1),
                NSColor(srgbRed: 0.45, green: 0.45, blue: 0.45, alpha: 1),
                NSColor(srgbRed: 0.76, green: 0.76, blue: 0.76, alpha: 1),
            ]),
        ]

        var directFailures: [String] = []
        for (theme, bg, fgs) in directThemes {
            for (fi, fg) in fgs.enumerated() {
                for (wName, weight) in [("reg", NSFont.Weight.regular), ("med", .medium), ("semi", .semibold), ("bold", .bold)] {
                    for smooth in [false, true] {
                        for (size, scale) in [(CGFloat(32), CGFloat(1.0)), (32, 1.25), (32, 0.85), (40, 1.0), (24, 1.0)] {
                            if (scale == 0.85 || size != 32) && (weight == .medium || weight == .semibold) { continue }
                            if scale == 0.85 && weight == .bold && smooth { continue }
                            let strip = "\(denseStrip) 龘"
                            let w = 1520, h = 112
                            let ctx = try XCTUnwrap(CGContext(
                                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                            ))
                            ctx.setAllowsAntialiasing(true)
                            ctx.setShouldAntialias(true)
                            ctx.setAllowsFontSmoothing(smooth)
                            ctx.setShouldSmoothFonts(smooth)
                            ctx.setFillColor(bg.cgColor)
                            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
                            NSGraphicsContext.saveGraphicsState()
                            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
                            (strip as NSString).draw(at: NSPoint(x: 20, y: CGFloat(h) - 24 - size - 6), withAttributes: [
                                .font: NSFont.systemFont(ofSize: size, weight: weight),
                                .foregroundColor: fg,
                            ])
                            NSGraphicsContext.restoreGraphicsState()
                            let raw = try XCTUnwrap(ctx.makeImage())
                            let img: CGImage
                            if scale == 1.0 {
                                img = raw
                            } else {
                                let nw = Int(round(CGFloat(w) * scale)), nh = Int(round(CGFloat(h) * scale))
                                let sctx = try XCTUnwrap(CGContext(
                                    data: nil, width: nw, height: nh, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                ))
                                sctx.interpolationQuality = .high
                                sctx.draw(raw, in: CGRect(x: 0, y: 0, width: nw, height: nh))
                                img = try XCTUnwrap(sctx.makeImage())
                            }
                            let pixels = try XCTUnwrap(Sensor.RGBABuffer(cgImage: img))
                            let bgL = try XCTUnwrap(pixels.canvasLuma)
                            var ink = [Bool](repeating: false, count: pixels.width)
                            for x in 0..<pixels.width {
                                for y in 2..<(pixels.height - 2) {
                                    let b = 4 * (y * pixels.width + x)
                                    let l = (Int(pixels.bytes[b]) + Int(pixels.bytes[b + 1]) + Int(pixels.bytes[b + 2])) / 3
                                    if abs(l - bgL) >= 14 { ink[x] = true; break }
                                }
                            }
                            if Sensor.hasUnresolvedHeaderSymbol(img, ink: ink) {
                                directFailures.append("\(theme) fg[\(fi)] \(wName) smooth=\(smooth) size=\(Int(size)) scale=\(scale)")
                            }
                        }
                    }
                }
            }
        }
        XCTAssertTrue(
            directFailures.isEmpty,
            "Real dense/tinted/scaled text falsely triggered hasUnresolvedHeaderSymbol (\(directFailures.count)):\n"
            + directFailures.prefix(10).joined(separator: "\n")
        )

        // 3b. End-to-end diagnoseChatHeader on full windows with dense CJK, tinted grey, scaled PingFang, and supported controls
        let headerCases: [(id: String, title: String, dark: Bool, fg: NSColor, weight: NSFont.Weight, smooth: Bool, scale: CGFloat, font: String?, control: String?)] = [
            ("dark-tinted-cool-cjk", "锦囊曦光群 (27)", true, NSColor(srgbRed: 0.78, green: 0.83, blue: 0.91, alpha: 1), .semibold, true, 1.0, nil, nil),
            ("dark-dense-pingfang-1.25x", "墨韵繁星群 (18)", true, NSColor(srgbRed: 0.88, green: 0.88, blue: 0.86, alpha: 1), .semibold, true, 1.25, "PingFangSC-Semibold", nil),
            ("light-dense-charcoal-1.25x", "曦光书社 (16)", false, NSColor(srgbRed: 0.14, green: 0.14, blue: 0.14, alpha: 1), .bold, true, 1.25, nil, nil),
            ("dark-muted-bell-fill", "木工小课堂 (24)", true, hexColor(0xE2E2E2), .medium, false, 1.0, nil, "bell.slash.fill"),
            ("light-pinned-fill", "木工小课堂 (24)", false, hexColor(0x1A1A1A), .medium, false, 1.0, nil, "pin.fill"),
            ("dark-latin-symbols", "Product Architecture (128)", true, hexColor(0xE2E2E2), .semibold, true, 1.0, nil, nil),
        ]
        for c in headerCases {
            let img = try renderScene(dark: c.dark, fontSmoothing: c.smooth, scaleTo: c.scale) { _, _, h, sideW in
                let sz = self.drawText(c.title, x: sideW + 40, top: 34, height: h, size: 32,
                                       weight: c.weight, color: c.fg, fontName: c.font)
                if let control = c.control {
                    let dim = c.dark ? self.hexColor(0x8E8E8E) : self.hexColor(0x767676)
                    try? self.drawSFSymbol(control, x: sideW + 40 + sz.width + 14,
                                           centerYFromTop: 54, height: h, side: 26, color: dim)
                }
            }
            let diag = try sensor.diagnoseChatHeader(img, paneLeft: paneLeft)
            let expectedKey = ChatAmbientPolicy.canonicalSessionKey(for: c.title)
            let actualKey = diag.header.map { ChatAmbientPolicy.canonicalSessionKey(for: $0.label) }
            XCTAssertNil(diag.miss, "\(c.id) unexpectedly missed with \(diag.miss?.rawValue ?? "nil")")
            XCTAssertEqual(actualKey, expectedKey, "\(c.id) header mismatch: \(diag.header?.label ?? "nil")")
        }
    }

    // MARK: - 4. Fail-closed privacy boundary: monochrome emoji rooms never misroute to plain base,
    //            and known color pictograph rooms still recover via PictographTitle.

    func testMonochromeEmojiRoomFailsClosedWithoutMisroutingAndColorPictographStillRecovers() throws {
        let baseName = "木工小课堂"
        let baseSID = ChatAmbientPolicy.canonicalSessionID(for: baseName)
        let paneLeft = 420.0 / 1400.0
        for (glyph, dark) in [("🕊️", true), ("◼️", false), ("🐑", true), ("🌫️", false)] {
            let exactRoom = "\(baseName) \(glyph)"
            let img = try renderScene(dark: dark) { _, _, h, sideW in
                let fg = dark ? self.hexColor(0xE2E2E2) : self.hexColor(0x1A1A1A)
                _ = self.drawText(exactRoom, x: sideW + 40, top: 34, height: h, size: 32, weight: .medium, color: fg)
            }
            let sensor = makeSensor(known: [(baseSID, baseName)])
            let policy = ChatAmbientPolicy(
                allowSessions: [baseSID],
                ocrCaptureAllLocalOnly: true,
                defaultAllowedTier: "shareable"
            )
            let diag = try sensor.diagnoseChatHeader(img, paneLeft: paneLeft, policy: policy)
            XCTAssertNil(diag.header, "\(exactRoom) dark=\(dark) must never read as plain base room")
            XCTAssertEqual(diag.miss, .symbol, "\(exactRoom) dark=\(dark) must fail closed as .symbol")
            let route = try sensor.routeCapturedImage(
                img, surface: .chat, windowTitle: "微信", genericTitle: true,
                paneLeft: paneLeft, inputFloor: 0.2, window: 21, policy: policy
            )
            guard case .noHeader(.symbol) = route else {
                XCTFail("Expected .noHeader(.symbol) for \(exactRoom) dark=\(dark), got \(route)")
                continue
            }
        }

        // Known color pictograph room still recovers through PictographTitle without regression.
        let colorRoom = "🌻手工小组"
        let colorSID = ChatAmbientPolicy.canonicalSessionID(for: colorRoom)
        let colorSensor = makeSensor(known: [(colorSID, colorRoom), (baseSID, baseName)])
        let colorPolicy = ChatAmbientPolicy(allowSessions: [colorRoom], ocrCaptureAllLocalOnly: true)
        let scene = try renderChatFixture(["Which fabric would work best?"], header: colorRoom, selected: colorRoom, dark: true)
        let colorDiag = try colorSensor.diagnoseChatHeader(scene, paneLeft: 0.28, policy: colorPolicy)
        XCTAssertNil(colorDiag.miss)
        XCTAssertEqual(colorDiag.header?.evidence, .pictograph)
        XCTAssertEqual(
            colorDiag.header.map { ChatAmbientPolicy.canonicalSessionKey(for: $0.label) },
            ChatAmbientPolicy.canonicalSessionKey(for: colorRoom)
        )
    }
}
