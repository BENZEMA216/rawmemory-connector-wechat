import AppKit
import CoreGraphics
import XCTest
@testable import WeChatConnectorHelper

/// Offline synthetic CoreGraphics and `diagnoseChatHeader` reliability tests for
/// `HeaderMiss.symbol` false rejections and supported monochrome header controls,
/// paired with negative controls for unknown pictographs, control-shaped letters,
/// truncation markers, and privacy exclusions.
final class HeaderSymbolReliabilityTests: XCTestCase {
    private typealias Sensor = NativeWeChatOCRSensor

    private func makeSensor() -> NativeWeChatOCRSensor {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wx-symbol-rel-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let engine = EngineManager(dataDir: dir, baseURL: URL(string: "http://127.0.0.1:1")!)
        return NativeWeChatOCRSensor(engine: engine, isPaused: { false }, onCaptureSummary: { _, _ in })
    }

    private func renderHeaderWindow(
        width: Int = 1400,
        height: Int = 520,
        sidebarWidth: Int = 420,
        headerHeight: Int = 114,
        bgColor: NSColor,
        dividerColor: NSColor,
        fontSmoothing: Bool = false,
        scaleTo: CGFloat = 1.0,
        bodyColor: NSColor? = nil,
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
        ctx.setFillColor(bgColor.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        if sidebarWidth > 0 {
            ctx.setFillColor(dividerColor.cgColor)
            ctx.fill(CGRect(x: sideW - 1, y: 0, width: 2, height: h))
        }
        ctx.setFillColor(dividerColor.cgColor)
        ctx.fill(CGRect(x: sideW, y: h - CGFloat(headerHeight), width: w - sideW, height: 2))

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        drawHeader(ctx, w, h, sideW)
        if let bodyColor {
            _ = drawLabel("SYNTHETIC MESSAGE BODY", x: sideW + 80, top: CGFloat(headerHeight) + 90,
                          height: h, size: 28, weight: .regular, color: bodyColor)
        }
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

    @discardableResult
    private func drawLabel(
        _ text: String,
        x: CGFloat,
        top: CGFloat,
        height: CGFloat,
        size: CGFloat = 32,
        weight: NSFont.Weight = .medium,
        color: NSColor,
        fontName: String? = nil
    ) -> CGFloat {
        let font = fontName.flatMap { NSFont(name: $0, size: size) }
            ?? NSFont.systemFont(ofSize: size, weight: weight)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let ns = text as NSString
        let sz = ns.size(withAttributes: attrs)
        ns.draw(at: NSPoint(x: x, y: height - top - sz.height), withAttributes: attrs)
        return ceil(sz.width)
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
        let sym = try XCTUnwrap(NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(conf))
        let h = side * sym.size.height / max(1, sym.size.width)
        sym.draw(in: NSRect(x: x, y: height - centerYFromTop - h / 2, width: side, height: h))
    }

    private func drawTwoToneMonochromeBadge(
        in ctx: CGContext,
        x: CGFloat,
        centerYFromTop: CGFloat,
        height: CGFloat,
        side: CGFloat,
        dark: Bool
    ) {
        let y = height - centerYFromTop - side / 2
        ctx.setFillColor(gray: dark ? 0.85 : 0.72, alpha: 1)
        ctx.fillEllipse(in: CGRect(x: x, y: y, width: side, height: side))
        ctx.setFillColor(gray: dark ? 0.35 : 0.20, alpha: 1)
        ctx.fillEllipse(in: CGRect(x: x + side * 0.25, y: y + side * 0.25, width: side * 0.5, height: side * 0.5))
    }

    private func drawShadedMonochromeSphere(
        in ctx: CGContext,
        x: CGFloat,
        centerYFromTop: CGFloat,
        height: CGFloat,
        side: CGFloat,
        dark: Bool
    ) {
        let y = height - centerYFromTop - side / 2
        let cs = CGColorSpaceCreateDeviceGray()
        let comps: [CGFloat] = dark ? [0.95, 1, 0.55, 1] : [0.75, 1, 0.20, 1]
        guard let grad = CGGradient(colorSpace: cs, colorComponents: comps, locations: [0, 1], count: 2) else { return }
        ctx.saveGState()
        ctx.addEllipse(in: CGRect(x: x, y: y, width: side, height: side))
        ctx.clip()
        ctx.drawLinearGradient(grad, start: CGPoint(x: x, y: y + side), end: CGPoint(x: x, y: y), options: [])
        ctx.restoreGState()
    }

    // MARK: - 1. Dark mode, off-white foreground, semibold/bold anti-aliased CJK, and display scaling

    func testDarkModeOffWhiteAndSemiboldCJKNotRejectedAsSymbol() throws {
        let sensor = makeSensor()
        let darkBg = NSColor(srgbRed: 0.10, green: 0.10, blue: 0.10, alpha: 1)
        let darkDiv = NSColor(srgbRed: 0.20, green: 0.20, blue: 0.20, alpha: 1)
        let lightBg = NSColor(srgbRed: 0.96, green: 0.96, blue: 0.96, alpha: 1)
        let lightDiv = NSColor(srgbRed: 0.82, green: 0.82, blue: 0.82, alpha: 1)
        let paneLeft = 420.0 / 1400.0

        struct TextCase {
            let id: String
            let title: String
            let bg: NSColor
            let div: NSColor
            let fg: NSColor
            let weight: NSFont.Weight
            let smooth: Bool
            let scale: CGFloat
            let fontName: String?
        }

        let cases: [TextCase] = [
            // Dark mode pure white & off-white bold/semibold CJK with CoreText font smoothing at 1.0x
            TextCase(id: "dark-white-bold-smooth-1x", title: "墨韵曦光群 (16)", bg: darkBg, div: darkDiv,
                     fg: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1), weight: .bold, smooth: true, scale: 1.0, fontName: nil),
            TextCase(id: "dark-offwhite-warm-bold-smooth-1x", title: "锦囊曦光群 (27)", bg: darkBg, div: darkDiv,
                     fg: NSColor(srgbRed: 0.92, green: 0.92, blue: 0.90, alpha: 1), weight: .bold, smooth: true, scale: 1.0, fontName: nil),
            TextCase(id: "dark-offwhite-cool-bold-smooth-1x", title: "锦囊研发群 (12)", bg: darkBg, div: darkDiv,
                     fg: NSColor(srgbRed: 0.85, green: 0.87, blue: 0.90, alpha: 1), weight: .bold, smooth: true, scale: 1.0, fontName: nil),
            // Dark mode off-white at scaled Retina 1.25x (no font smoothing, medium/semibold CJK)
            TextCase(id: "dark-offwhite-med-1.25x", title: "墨韵画室 (42)", bg: darkBg, div: darkDiv,
                     fg: NSColor(srgbRed: 0.90, green: 0.90, blue: 0.90, alpha: 1), weight: .medium, smooth: false, scale: 1.25, fontName: nil),
            TextCase(id: "dark-offwhite-semi-1.25x", title: "墨韵繁星群 (18)", bg: darkBg, div: darkDiv,
                     fg: NSColor(srgbRed: 0.88, green: 0.88, blue: 0.86, alpha: 1), weight: .semibold, smooth: false, scale: 1.25, fontName: nil),
            TextCase(id: "dark-offwhite-pingfang-semi-1.25x", title: "架构研发群 (16)", bg: darkBg, div: darkDiv,
                     fg: NSColor(srgbRed: 0.88, green: 0.88, blue: 0.88, alpha: 1), weight: .semibold, smooth: true, scale: 1.25, fontName: "PingFangSC-Semibold"),
            // Light mode charcoal semibold CJK at 1.25x & font smoothing
            TextCase(id: "light-charcoal-semi-1.25x", title: "墨韵画室 (42)", bg: lightBg, div: lightDiv,
                     fg: NSColor(srgbRed: 0.12, green: 0.12, blue: 0.12, alpha: 1), weight: .semibold, smooth: false, scale: 1.25, fontName: nil),
            TextCase(id: "light-charcoal-pingfang-semi-1.25x", title: "墨韵繁星群 (35)", bg: lightBg, div: lightDiv,
                     fg: NSColor(srgbRed: 0.15, green: 0.15, blue: 0.15, alpha: 1), weight: .semibold, smooth: true, scale: 1.25, fontName: "PingFangSC-Semibold"),
        ]

        var failures: [String] = []
        for c in cases {
            let img = try renderHeaderWindow(
                bgColor: c.bg, dividerColor: c.div, fontSmoothing: c.smooth, scaleTo: c.scale
            ) { _, _, h, sideW in
                _ = drawLabel(c.title, x: sideW + 40, top: 34, height: h, size: 32,
                              weight: c.weight, color: c.fg, fontName: c.fontName)
            }
            let res = try sensor.diagnoseChatHeader(img, paneLeft: paneLeft)
            let expectedKey = ChatAmbientPolicy.canonicalSessionKey(for: c.title)
            let actualKey = res.header.map { ChatAmbientPolicy.canonicalSessionKey(for: $0.label) }
            if res.miss != nil || actualKey != expectedKey {
                failures.append("\(c.id): got header=\(res.header?.label ?? "nil") miss=\(res.miss?.rawValue ?? "none")")
            }
        }
        XCTAssertTrue(failures.isEmpty, "Real off-white/semibold CJK headers failed (\(failures.count)/\(cases.count)):\n" + failures.joined(separator: "\n"))
    }

    // MARK: - 2. Neutral grey UI foregrounds and dimmer member counts (dark & light, 1.0x and scaled)

    func testNeutralGreyUIForegroundAndMemberCountsNotRejectedAsSymbol() throws {
        let sensor = makeSensor()
        let darkBg = NSColor(srgbRed: 0.10, green: 0.10, blue: 0.10, alpha: 1)
        let darkDiv = NSColor(srgbRed: 0.20, green: 0.20, blue: 0.20, alpha: 1)
        let lightBg = NSColor(srgbRed: 0.96, green: 0.96, blue: 0.96, alpha: 1)
        let lightDiv = NSColor(srgbRed: 0.82, green: 0.82, blue: 0.82, alpha: 1)
        let paneLeft = 420.0 / 1400.0

        struct GreyCase {
            let id: String
            let name: String
            let count: String?
            let bg: NSColor
            let div: NSColor
            let titleFg: NSColor
            let countFg: NSColor?
            let weight: NSFont.Weight
            let smooth: Bool
            let scale: CGFloat
        }

        let cases: [GreyCase] = [
            // Dark mode neutral grey foregrounds at native 1.0x
            GreyCase(id: "dark-grey-0.45-semi-smooth-1x", name: "曦光书社", count: "(16)", bg: darkBg, div: darkDiv,
                     titleFg: NSColor(srgbRed: 0.45, green: 0.45, blue: 0.45, alpha: 1), countFg: nil,
                     weight: .semibold, smooth: true, scale: 1.0),
            GreyCase(id: "dark-grey-0.32-bold-nosmooth-1x", name: "曦光书社", count: "(16)", bg: darkBg, div: darkDiv,
                     titleFg: NSColor(srgbRed: 0.32, green: 0.32, blue: 0.32, alpha: 1), countFg: nil,
                     weight: .bold, smooth: false, scale: 1.0),
            GreyCase(id: "dark-grey-0.28-med-nosmooth-1x", name: "墨韵画室", count: "(42)", bg: darkBg, div: darkDiv,
                     titleFg: NSColor(srgbRed: 0.28, green: 0.28, blue: 0.28, alpha: 1), countFg: nil,
                     weight: .medium, smooth: false, scale: 1.0),
            // Light mode neutral grey foregrounds at native 1.0x
            GreyCase(id: "light-grey-0.60-semi-smooth-1x", name: "曦光书社", count: "(16)", bg: lightBg, div: lightDiv,
                     titleFg: NSColor(srgbRed: 0.60, green: 0.60, blue: 0.60, alpha: 1), countFg: nil,
                     weight: .semibold, smooth: true, scale: 1.0),
            GreyCase(id: "light-grey-0.70-med-smooth-1x", name: "墨韵画室", count: "(42)", bg: lightBg, div: lightDiv,
                     titleFg: NSColor(srgbRed: 0.70, green: 0.70, blue: 0.70, alpha: 1), countFg: nil,
                     weight: .medium, smooth: true, scale: 1.0),
            GreyCase(id: "light-grey-0.76-med-nosmooth-1x", name: "产品讨论群", count: "(27)", bg: lightBg, div: lightDiv,
                     titleFg: NSColor(srgbRed: 0.76, green: 0.76, blue: 0.76, alpha: 1), countFg: nil,
                     weight: .medium, smooth: false, scale: 1.0),
            // Neutral grey at scaled 1.25x
            GreyCase(id: "light-grey-0.45-semi-1.25x", name: "墨韵曦光群", count: "(16)", bg: lightBg, div: lightDiv,
                     titleFg: NSColor(srgbRed: 0.45, green: 0.45, blue: 0.45, alpha: 1), countFg: nil,
                     weight: .semibold, smooth: false, scale: 1.25),
            GreyCase(id: "dark-grey-0.55-semi-1.25x", name: "墨韵曦光群", count: "(16)", bg: darkBg, div: darkDiv,
                     titleFg: NSColor(srgbRed: 0.55, green: 0.55, blue: 0.55, alpha: 1), countFg: nil,
                     weight: .semibold, smooth: false, scale: 1.25),
            // Off-white / charcoal title paired with dimmer neutral grey member count
            GreyCase(id: "dark-offwhite-title-dim-count-1x", name: "产品讨论群", count: "(128)", bg: darkBg, div: darkDiv,
                     titleFg: NSColor(srgbRed: 0.90, green: 0.90, blue: 0.90, alpha: 1),
                     countFg: NSColor(srgbRed: 0.28, green: 0.28, blue: 0.28, alpha: 1),
                     weight: .semibold, smooth: true, scale: 1.0),
            GreyCase(id: "light-charcoal-title-dim-count-1x", name: "产品讨论群", count: "(128)", bg: lightBg, div: lightDiv,
                     titleFg: NSColor(srgbRed: 0.10, green: 0.10, blue: 0.10, alpha: 1),
                     countFg: NSColor(srgbRed: 0.76, green: 0.76, blue: 0.76, alpha: 1),
                     weight: .semibold, smooth: true, scale: 1.0),
        ]

        var failures: [String] = []
        for c in cases {
            let fullTitle = c.count.map { "\(c.name) \($0)" } ?? c.name
            let img = try renderHeaderWindow(
                bgColor: c.bg, dividerColor: c.div, fontSmoothing: c.smooth, scaleTo: c.scale
            ) { _, _, h, sideW in
                if let count = c.count, let countFg = c.countFg {
                    let tw = drawLabel(c.name, x: sideW + 40, top: 34, height: h, size: 32, weight: c.weight, color: c.titleFg)
                    _ = drawLabel(count, x: sideW + 40 + tw + 12, top: 34, height: h, size: 32, weight: .medium, color: countFg)
                } else {
                    _ = drawLabel(fullTitle, x: sideW + 40, top: 34, height: h, size: 32, weight: c.weight, color: c.titleFg)
                }
            }
            let res = try sensor.diagnoseChatHeader(img, paneLeft: paneLeft)
            let expectedKey = ChatAmbientPolicy.canonicalSessionKey(for: fullTitle)
            let actualKey = res.header.map { ChatAmbientPolicy.canonicalSessionKey(for: $0.label) }
            let hasCount = res.header.map { ChatAmbientPolicy.chatTitle($0.label).hasCount } ?? false
            if res.miss != nil || actualKey != expectedKey || (c.count != nil && !hasCount) {
                failures.append("\(c.id): got header=\(res.header?.label ?? "nil") miss=\(res.miss?.rawValue ?? "none")")
            }
        }
        XCTAssertTrue(failures.isEmpty, "Neutral grey foreground/count headers failed (\(failures.count)/\(cases.count)):\n" + failures.joined(separator: "\n"))
    }

    // MARK: - 3. Muted group controls and toolbar icons across greys, weights, sizes, and split icons

    func testMutedGroupsAndToolbarControlsAcrossGreysWeightsAndSplitIcons() throws {
        let sensor = makeSensor()
        let darkBg = NSColor(srgbRed: 0.10, green: 0.10, blue: 0.10, alpha: 1)
        let darkDiv = NSColor(srgbRed: 0.20, green: 0.20, blue: 0.20, alpha: 1)
        let lightBg = NSColor(srgbRed: 0.95, green: 0.95, blue: 0.95, alpha: 1)
        let lightDiv = NSColor(srgbRed: 0.82, green: 0.82, blue: 0.82, alpha: 1)
        let group = "木工小课堂"
        let title = "\(group) (27)"
        let expectedKey = ChatAmbientPolicy.canonicalSessionKey(for: title)

        var failures: [String] = []

        // 3a. Low-contrast subtle neutral grey muted bell / pin icons (peak ~ 34..40 < old 42 gate)
        let subtleIndicators: [(String, Bool, String, CGFloat, NSFont.Weight, CGFloat)] = [
            ("light-bell.slash.fill-0.80", false, "bell.slash.fill", 0.80, .regular, 30),
            ("light-pin.fill-0.80", false, "pin.fill", 0.80, .regular, 28),
            ("dark-bell.slash.fill-0.24", true, "bell.slash.fill", 0.24, .regular, 30),
            ("dark-pin.fill-0.24", true, "pin.fill", 0.24, .regular, 28),
            // Non-regular weights & smaller sizes
            ("light-bell.slash-light-22", false, "bell.slash", 0.50, .light, 22),
            ("dark-bell.slash-light-24", true, "bell.slash", 0.58, .light, 24),
            ("light-speaker.slash-medium-20", false, "speaker.slash", 0.50, .medium, 20),
            ("dark-bell.slash-semibold-26", true, "bell.slash", 0.58, .semibold, 26),
        ]
        for (id, dark, icon, iconGray, weight, side) in subtleIndicators {
            let bg = dark ? darkBg : lightBg
            let div = dark ? darkDiv : lightDiv
            let fg = NSColor(srgbRed: dark ? 0.90 : 0.10, green: dark ? 0.90 : 0.10, blue: dark ? 0.90 : 0.10, alpha: 1)
            let img = try renderHeaderWindow(bgColor: bg, dividerColor: div, bodyColor: fg) { _, _, h, sideW in
                let tw = drawLabel(title, x: sideW + 40, top: 34, height: h, size: 32, weight: .medium, color: fg)
                try? drawSFSymbol(icon, x: sideW + 40 + tw + 14, centerYFromTop: 55, height: h,
                                  side: side, weight: weight, color: NSColor(srgbRed: iconGray, green: iconGray, blue: iconGray, alpha: 1))
            }
            let res = try sensor.diagnoseChatHeader(img, paneLeft: 420.0 / 1400.0)
            let actualKey = res.header.map { ChatAmbientPolicy.canonicalSessionKey(for: $0.label) }
            if res.miss != nil || actualKey != expectedKey {
                failures.append("\(id): got header=\(res.header?.label ?? "nil") miss=\(res.miss?.rawValue ?? "none")")
            }
            // Privacy control: excluded group stays blocked even when subtle muted indicator is removed
            var excluded = ChatAmbientPolicy(ocrCaptureAllLocalOnly: true)
            excluded.ambientExcludeTitles.insert(ChatAmbientPolicy.canonicalSessionKey(for: group))
            let match = try sensor.recognizeChat(img, paneLeft: 420.0 / 1400.0, inputFloor: 0.2,
                                                 window: 701, windowTitle: nil, policy: excluded)
            XCTAssertNil(match?.0, "Excluded group must stay blocked for \(id)")
        }

        // 3b. Toolbar icons on compact windows: medium/light weights and split-column `video.fill`
        let toolbarCases: [(String, Bool, String, NSFont.Weight, CGFloat)] = [
            ("light-toolbar-video-medium", false, "video", .medium, 0.48),
            ("dark-toolbar-video-medium", true, "video", .medium, 0.60),
            ("light-toolbar-video.fill-regular", false, "video.fill", .regular, 0.48),
            ("dark-toolbar-video.fill-regular", true, "video.fill", .regular, 0.60),
            ("light-toolbar-video.fill-medium", false, "video.fill", .medium, 0.48),
            ("dark-toolbar-video.fill-subtle", true, "video.fill", .regular, 0.25),
        ]
        for (id, dark, videoName, weight, iconGray) in toolbarCases {
            let bg = dark ? darkBg : lightBg
            let div = dark ? darkDiv : lightDiv
            let fg = NSColor(srgbRed: dark ? 0.90 : 0.10, green: dark ? 0.90 : 0.10, blue: dark ? 0.90 : 0.10, alpha: 1)
            let ic = NSColor(srgbRed: iconGray, green: iconGray, blue: iconGray, alpha: 1)
            let img = try renderHeaderWindow(width: 1150, height: 520, sidebarWidth: 480, bgColor: bg, dividerColor: div) { _, w, h, sideW in
                _ = drawLabel(title, x: sideW + 40, top: 34, height: h, size: 32, weight: .medium, color: fg)
                try? drawSFSymbol("ellipsis", x: w - 68, centerYFromTop: 55, height: h, side: 32, weight: weight, color: ic)
                try? drawSFSymbol(videoName, x: w - 138, centerYFromTop: 55, height: h, side: 36, weight: weight, color: ic)
                try? drawSFSymbol("phone", x: w - 208, centerYFromTop: 55, height: h, side: 36, weight: weight, color: ic)
            }
            let res = try sensor.diagnoseChatHeader(img, paneLeft: 480.0 / 1150.0)
            let actualKey = res.header.map { ChatAmbientPolicy.canonicalSessionKey(for: $0.label) }
            if res.miss != nil || actualKey != expectedKey {
                failures.append("\(id): got header=\(res.header?.label ?? "nil") miss=\(res.miss?.rawValue ?? "none")")
            }
        }

        XCTAssertTrue(failures.isEmpty, "Muted/toolbar control headers failed (\(failures.count)/\(subtleIndicators.count + toolbarCases.count)):\n" + failures.joined(separator: "\n"))
    }

    // MARK: - 4. Paired negative controls: unknown pictographs, control-shaped letters, and truncation

    func testNegativeControlsPictographsControlShapedLettersAndTruncationStayBlocked() throws {
        let sensor = makeSensor()
        let darkBg = NSColor(srgbRed: 0.10, green: 0.10, blue: 0.10, alpha: 1)
        let darkDiv = NSColor(srgbRed: 0.20, green: 0.20, blue: 0.20, alpha: 1)
        let lightBg = NSColor(srgbRed: 0.96, green: 0.96, blue: 0.96, alpha: 1)
        let lightDiv = NSColor(srgbRed: 0.82, green: 0.82, blue: 0.82, alpha: 1)
        let paneLeft = 420.0 / 1400.0
        let baseName = "木工小课堂"
        let allowBaseOnly = ChatAmbientPolicy(allowSessions: [ChatAmbientPolicy.canonicalSessionID(for: baseName)])

        // 4a. Unknown monochrome & color pictographs in real headers MUST reject as `.symbol`
        for dark in [false, true] {
            let bg = dark ? darkBg : lightBg
            let div = dark ? darkDiv : lightDiv
            let fg = NSColor(srgbRed: dark ? 0.90 : 0.10, green: dark ? 0.90 : 0.10, blue: dark ? 0.90 : 0.10, alpha: 1)

            for glyph in ["💬", "⚽", "🚀", "⚫", "🐼"] {
                let img = try renderHeaderWindow(bgColor: bg, dividerColor: div, bodyColor: fg) { _, _, h, sideW in
                    let tw = drawLabel(baseName, x: sideW + 40, top: 34, height: h, size: 32, weight: .medium, color: fg)
                    _ = drawLabel(glyph, x: sideW + 40 + tw + 12, top: 34, height: h, size: 28, weight: .regular, color: fg)
                }
                let diag = try sensor.diagnoseChatHeader(img, paneLeft: paneLeft)
                XCTAssertNil(diag.header, "Unknown pictograph \(glyph) dark=\(dark) must fail closed")
                XCTAssertEqual(diag.miss, .symbol, "Unknown pictograph \(glyph) dark=\(dark) must report .symbol")
                XCTAssertNil(try sensor.recognizeChat(img, paneLeft: paneLeft, inputFloor: 0.2,
                                                      window: 710, windowTitle: nil, policy: allowBaseOnly)?.0)
            }

            // Synthetic monochrome 2-tone badge & shaded sphere must reject as `.symbol`
            let badgeImg = try renderHeaderWindow(bgColor: bg, dividerColor: div, bodyColor: fg) { ctx, _, h, sideW in
                let tw = drawLabel(baseName, x: sideW + 40, top: 34, height: h, size: 32, weight: .medium, color: fg)
                drawTwoToneMonochromeBadge(in: ctx, x: sideW + 40 + tw + 14, centerYFromTop: 55, height: h, side: 28, dark: dark)
            }
            let badgeDiag = try sensor.diagnoseChatHeader(badgeImg, paneLeft: paneLeft)
            XCTAssertNil(badgeDiag.header)
            XCTAssertEqual(badgeDiag.miss, .symbol, "Two-tone monochrome badge dark=\(dark) must report .symbol")

            let sphereImg = try renderHeaderWindow(bgColor: bg, dividerColor: div, bodyColor: fg) { ctx, _, h, sideW in
                let tw = drawLabel(baseName, x: sideW + 40, top: 34, height: h, size: 32, weight: .medium, color: fg)
                drawShadedMonochromeSphere(in: ctx, x: sideW + 40 + tw + 14, centerYFromTop: 55, height: h, side: 28, dark: dark)
            }
            let sphereDiag = try sensor.diagnoseChatHeader(sphereImg, paneLeft: paneLeft)
            XCTAssertNil(sphereDiag.header)
            XCTAssertEqual(sphereDiag.miss, .symbol, "Shaded monochrome sphere dark=\(dark) must report .symbol")
        }

        // 4b. Control-shaped letters at subtle neutral grey & varied weights MUST survive control masking
        //     and NEVER collapse into an allowlisted prefix!
        let controlShaped = ["Q", "0", "人", "2", "Z", "8", "O", "东", "☯", "!", "9", "千", "必", "免", "禾", "曦", "墨", "X", "%", "P"]
        for dark in [false, true] {
            let bg = dark ? darkBg : lightBg
            let div = dark ? darkDiv : lightDiv
            let titleFg = NSColor(srgbRed: dark ? 0.90 : 0.10, green: dark ? 0.90 : 0.10, blue: dark ? 0.90 : 0.10, alpha: 1)
            // Subtle neutral grey matching lowered HeaderControls contrast threshold
            let suffixGray: CGFloat = dark ? 0.25 : 0.79
            let suffixColor = NSColor(srgbRed: suffixGray, green: suffixGray, blue: suffixGray, alpha: 1)

            for letter in controlShaped {
                let img = try renderHeaderWindow(width: 630, height: 360, sidebarWidth: 0, bgColor: bg, dividerColor: div) { _, _, h, _ in
                    _ = drawLabel("\(baseName) (27)", x: 48, top: 34, height: h, size: 32, weight: .medium, color: titleFg)
                    _ = drawLabel(letter, x: 412, top: 34, height: h, size: 32, weight: .semibold, color: suffixColor)
                }
                let strip = try XCTUnwrap(img.cropping(to: CGRect(x: 0, y: 0, width: img.width, height: 108)))
                let orig = try XCTUnwrap(Sensor.RGBABuffer(cgImage: strip))
                let masked = try XCTUnwrap(Sensor.excludingHeaderControls(strip, cropWidth: strip.width))
                let after = try XCTUnwrap(Sensor.RGBABuffer(cgImage: masked))
                XCTAssertTrue(orig.bytes.elementsEqual(after.bytes),
                              "Control-shaped letter '\(letter)' dark=\(dark) must never be erased by excludingHeaderControls")
            }
        }

        // 4c. Truncation markers (even subtle neutral grey, even with gap bridging) MUST fail closed as `.truncated`
        for dark in [false, true] {
            let bg = dark ? darkBg : lightBg
            let div = dark ? darkDiv : lightDiv
            let fg = NSColor(srgbRed: dark ? 0.88 : 0.12, green: dark ? 0.88 : 0.12, blue: dark ? 0.88 : 0.12, alpha: 1)
            for suffix in ["…", "...", "… (27)", "... (27)"] {
                let img = try renderHeaderWindow(bgColor: bg, dividerColor: div, bodyColor: fg) { _, _, h, sideW in
                    _ = drawLabel("\(baseName)\(suffix)", x: sideW + 40, top: 34, height: h, size: 32, weight: .medium, color: fg)
                }
                let diag = try sensor.diagnoseChatHeader(img, paneLeft: paneLeft)
                XCTAssertNil(diag.header, "Truncated title '\(baseName)\(suffix)' dark=\(dark) must fail closed")
                XCTAssertEqual(diag.miss, .truncated, "Truncated title '\(baseName)\(suffix)' dark=\(dark) must report .truncated")
                XCTAssertNil(try sensor.recognizeChat(img, paneLeft: paneLeft, inputFloor: 0.2,
                                                      window: 720, windowTitle: nil, policy: allowBaseOnly)?.0)
            }
        }
    }

    func testCharacterReadAtEmojiPositionWithMuteAndCallButtons() throws {
        let name = "🌻手工小组"
        let label = name + " (24)"
        let sensor = makeSensor()
        let policy = ChatAmbientPolicy(allowSessions: [name, "手工小组"], ocrCaptureAllLocalOnly: true)
        func gray(_ value: Int) -> NSColor {
            let v = CGFloat(value) / 255
            return NSColor(deviceRed: v, green: v, blue: v, alpha: 1)
        }
        for dark in [true, false] {
            let scene = try renderHeaderWindow(height: 860, bgColor: gray(dark ? 30 : 245),
                                                dividerColor: gray(dark ? 43 : 216)) { _, w, h, left in
                let width = self.drawLabel(label, x: left + 40, top: 34, height: h, size: 32, color: gray(dark ? 226 : 28))
                for (symbol, x) in [("bell.slash", left + 54 + width), ("phone", w - 204), ("video", w - 134)] {
                    do {
                        try self.drawSFSymbol(symbol, x: x, centerYFromTop: 55, height: h,
                                              side: 28, color: gray(dark ? 144 : 112))
                    } catch { XCTFail("Control rendering failed") }
                }
            }
            let result = try sensor.diagnoseChatHeader(scene, paneLeft: 0.3, policy: policy)
            XCTAssertEqual(result.header?.label, label)
            XCTAssertEqual(result.header?.evidence, .pictograph)
            var other = policy
            other.allowSessions = ["🌷手工小组", "手工小组"]
            XCTAssertNil(try sensor.diagnoseChatHeader(scene, paneLeft: 0.3, policy: other).header)
        }
    }
}
