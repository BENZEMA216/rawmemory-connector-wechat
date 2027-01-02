import AppKit
import CoreGraphics
import XCTest
@testable import WeChatConnectorHelper

/// Offline synthetic 2x dark WeChat (#1E1E1E / #E2E2E2) CGImage and deterministic
/// observation regressions for `.layout` misses in the main window header pipeline,
/// paired with adversarial negative controls.
final class HeaderLayoutReliabilityTests: XCTestCase {
    private typealias Item = NativeWeChatOCRSensor.ObsItem

    private func makeSensor(paused: @escaping () -> Bool = { false }) -> NativeWeChatOCRSensor {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wx-hdr-layout-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let engine = EngineManager(dataDir: dir, baseURL: URL(string: "http://127.0.0.1:1")!)
        return NativeWeChatOCRSensor(engine: engine, isPaused: paused, onCaptureSummary: { _, _ in })
    }

    private func rgb(_ hex: Int) -> NSColor {
        NSColor(
            calibratedRed: CGFloat((hex >> 16) & 0xFF) / 255.0,
            green: CGFloat((hex >> 8) & 0xFF) / 255.0,
            blue: CGFloat(hex & 0xFF) / 255.0,
            alpha: 1.0
        )
    }

    @discardableResult
    private func drawText(
        _ text: String,
        x: CGFloat,
        topFromTop: CGFloat,
        height h: CGFloat,
        size: CGFloat = 32,
        weight: NSFont.Weight = .medium,
        color: NSColor
    ) -> CGSize {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: size, weight: weight),
            .foregroundColor: color,
        ]
        let sz = (text as NSString).size(withAttributes: attrs)
        (text as NSString).draw(at: NSPoint(x: x, y: h - topFromTop - sz.height), withAttributes: attrs)
        return sz
    }

    private func drawSFSymbol(
        _ name: String,
        x: CGFloat,
        centerYFromTop: CGFloat,
        height h: CGFloat,
        size: CGFloat,
        color: NSColor
    ) {
        let conf = NSImage.SymbolConfiguration(pointSize: size, weight: .regular)
            .applying(.init(paletteColors: [color]))
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(conf) else { return }
        let sh = size * symbol.size.height / max(1, symbol.size.width)
        symbol.draw(in: NSRect(x: x, y: h - centerYFromTop - sh / 2, width: size, height: sh))
    }

    /// Render a realistic 2x macOS dark WeChat main window (#1E1E1E chat canvas, #E2E2E2 text).
    private func renderDarkWeChatWindow(
        width: Int,
        height: Int = 1200,
        sidebarWidth: Int,
        iconRailWidth: Int = 120,
        headerHeight: Int = 114,
        bgHex: Int = 0x1E1E1E,
        sidebarHex: Int = 0x1B1B1B,
        railHex: Int = 0x242424,
        dividerHex: Int = 0x2B2B2B,
        dividerWidth: CGFloat = 2,
        headerDividerHeight: CGFloat = 2,
        fullWidthHeaderRule: Bool = false,
        sidebarChrome: Bool = true,
        drawHeader: (CGContext, CGFloat, CGFloat, CGFloat) -> Void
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

        ctx.setFillColor(rgb(bgHex).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

        if sidebarWidth > 0 {
            ctx.setFillColor(rgb(sidebarHex).cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: sideW, height: h))
            if iconRailWidth > 0 && sidebarWidth > iconRailWidth + 80 {
                ctx.setFillColor(rgb(railHex).cgColor)
                ctx.fill(CGRect(x: 0, y: 0, width: CGFloat(iconRailWidth), height: h))
            }
            if sidebarChrome {
                let listX = CGFloat(min(iconRailWidth, max(0, sidebarWidth - 160)))
                ctx.setFillColor(rgb(0x282828).cgColor)
                ctx.fill(CGRect(x: listX + 20, y: h - 76, width: max(60, sideW - listX - 90), height: 48))
                if sideW - listX > 100 {
                    ctx.fill(CGRect(x: sideW - 58, y: h - 76, width: 42, height: 48))
                }
                for row in 0..<6 {
                    let ry = h - CGFloat(headerHeight) - CGFloat(row + 1) * 124
                    if ry < 0 { break }
                    if row == 1 {
                        ctx.setFillColor(rgb(0x2D2D2D).cgColor)
                        ctx.fill(CGRect(x: listX, y: ry, width: sideW - listX, height: 124))
                    }
                    ctx.setFillColor(red: 0.35, green: 0.45, blue: 0.58, alpha: 1)
                    ctx.fill(CGRect(x: listX + 20, y: ry + 26, width: 68, height: 68))
                }
            }
            if dividerWidth > 0 {
                ctx.setFillColor(rgb(dividerHex).cgColor)
                // Match ChatTitleReliabilityTests' 2px centered divider at sideW - 1 (and integer-aligned 1px hairline).
                ctx.fill(CGRect(x: sideW - 1, y: 0, width: dividerWidth, height: h))
            }
        }

        if headerDividerHeight > 0 {
            ctx.setFillColor(rgb(dividerHex).cgColor)
            let ruleX = fullWidthHeaderRule ? CGFloat(0) : sideW
            ctx.fill(CGRect(x: ruleX, y: h - CGFloat(headerHeight), width: w - ruleX, height: headerDividerHeight))
        }
        ctx.setFillColor(rgb(dividerHex).cgColor)
        ctx.fill(CGRect(x: sideW, y: 240, width: w - sideW, height: 2))

        // Dark peer message bubble
        ctx.setFillColor(rgb(0x2C2C2C).cgColor)
        ctx.fill(CGRect(x: sideW + 110, y: h - CGFloat(headerHeight) - 184, width: min(460, w - sideW - 140), height: 64))

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)

        if sidebarWidth > 0 && sidebarChrome {
            let listX = CGFloat(min(iconRailWidth, max(0, sidebarWidth - 160)))
            drawText("搜索", x: listX + 34, topFromTop: 38, height: h, size: 22, weight: .regular, color: rgb(0x7A7A7A))
            if sideW - listX > 100 {
                drawText("+", x: sideW - 46, topFromTop: 36, height: h, size: 28, weight: .regular, color: rgb(0x9A9A9A))
            }
        }

        drawHeader(ctx, w, h, sideW)
        drawText("合成测试消息", x: sideW + 130, topFromTop: CGFloat(headerHeight) + 134, height: h, size: 28, weight: .regular, color: rgb(0xE2E2E2))

        return try XCTUnwrap(ctx.makeImage())
    }

    private func assertProducedGroup(
        _ image: CGImage,
        expectedTitle: String,
        windowWidth: Double,
        window: UInt32,
        sensor: NativeWeChatOCRSensor,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let policy = ChatAmbientPolicy(ocrCaptureAllLocalOnly: true)
        let outcome = try sensor.processCapturedImage(
            image,
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "微信",
            windowWidth: windowWidth,
            window: window,
            policy: policy,
            force: true
        )
        guard case .produced(let label, let events, _) = outcome else {
            XCTFail("Expected .produced('\(expectedTitle)'), got \(outcome)", file: file, line: line)
            return
        }
        XCTAssertEqual(
            ChatAmbientPolicy.canonicalSessionKey(for: label),
            ChatAmbientPolicy.canonicalSessionKey(for: expectedTitle),
            "Unexpected group label '\(label)' for '\(expectedTitle)'",
            file: file,
            line: line
        )
        XCTAssertEqual(events.count, 1, file: file, line: line)
        XCTAssertEqual((events.first?["context"] as? [String: Any])?["is_group"] as? Bool, true, file: file, line: line)
    }

    // MARK: - 1. Subtle 1px / low-contrast dark sidebar dividers

    func testDarkWeChatSubtleSidebarDividerLocatesPaneWithoutClippingOrSidebarLeak() throws {
        let sensor = makeSensor()
        let fg = rgb(0xE2E2E2)

        // Positive samples: subtle 1px dark dividers (diff 3-4 on #1E1E1E), subtle pane step (#212121 vs #1E1E1E),
        // and unified WeChat 4.x dark sidebar with aligned horizontal search-bar rule.
        let positiveCases: [(tag: String, width: Int, sideW: Int, sideHex: Int, divHex: Int, divW: CGFloat, fullRule: Bool)] = [
            ("1px_22_narrow_s480", 1600, 480, 0x1E1E1E, 0x222222, 1, false),
            ("1px_22_wide_s720", 1800, 720, 0x1E1E1E, 0x222222, 1, false),
            ("1px_1A_wide_s820", 2560, 820, 0x1E1E1E, 0x1A1A1A, 1, false),
            ("step_21_narrow_s480", 1600, 480, 0x212121, 0x1E1E1E, 0, false),
            ("step_21_wide_s520", 2560, 520, 0x212121, 0x1E1E1E, 0, false),
            ("unified_wx4_22_s500", 1800, 500, 0x1E1E1E, 0x222222, 1, true),
            ("unified_wx4_21_s500", 1800, 500, 0x1E1E1E, 0x212121, 1, true),
        ]

        for (idx, tc) in positiveCases.enumerated() {
            let img = try renderDarkWeChatWindow(
                width: tc.width,
                sidebarWidth: tc.sideW,
                bgHex: 0x1E1E1E,
                sidebarHex: tc.sideHex,
                dividerHex: tc.divHex,
                dividerWidth: tc.divW,
                headerDividerHeight: max(1, tc.divW),
                fullWidthHeaderRule: tc.fullRule
            ) { _, _, h, sW in
                self.drawText("端侧研发群 (16)", x: sW + 44, topFromTop: 36, height: h, size: 32, color: fg)
            }
            let detected = sensor.detectPaneLeft(cgImage: img, hasSidebar: true)
            let expectedRatio = Double(tc.sideW) / Double(tc.width)
            XCTAssertTrue(
                abs(detected - expectedRatio) <= 0.012,
                "[\(tc.tag)] expected paneLeft near \(expectedRatio), got \(detected)"
            )
            try assertProducedGroup(
                img,
                expectedTitle: "端侧研发群 (16)",
                windowWidth: Double(tc.width) / 2.0,
                window: UInt32(1000 + idx),
                sensor: sensor
            )
        }

        // Negative control 1a: genuine wide sidebarless detached dark window must STILL detect single-pane.
        let detachedDark = try renderDarkWeChatWindow(
            width: 1500,
            height: 1000,
            sidebarWidth: 0,
            iconRailWidth: 0,
            bgHex: 0x1E1E1E,
            dividerHex: 0x2B2B2B,
            dividerWidth: 0,
            headerDividerHeight: 2,
            fullWidthHeaderRule: true,
            sidebarChrome: false
        ) { _, _, h, _ in
            self.drawText("端侧研发群 (16)", x: 52, topFromTop: 38, height: h, size: 32, color: fg)
        }
        XCTAssertLessThanOrEqual(sensor.detectPaneLeft(cgImage: detachedDark, hasSidebar: true), 0.03)
        let detachedOut = try sensor.processCapturedImage(
            detachedDark,
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "端侧研发群 (16)",
            windowWidth: 750,
            window: 1020,
            policy: ChatAmbientPolicy(ocrCaptureAllLocalOnly: true),
            force: true
        )
        guard case .produced(let detachedLabel, _, _) = detachedOut else {
            return XCTFail("Detached dark single-pane window must still succeed; got \(detachedOut)")
        }
        XCTAssertEqual(detachedLabel, "端侧研发群")

        // Negative control 1b: excluded chat behind subtle 1px divider must remain blocked.
        let excludedImg = try renderDarkWeChatWindow(
            width: 1800,
            sidebarWidth: 720,
            bgHex: 0x1E1E1E,
            sidebarHex: 0x1E1E1E,
            dividerHex: 0x222222,
            dividerWidth: 1,
            headerDividerHeight: 1
        ) { _, _, h, sW in
            self.drawText("端侧研发群 (16)", x: sW + 44, topFromTop: 36, height: h, size: 32, color: fg)
        }
        var excludedPolicy = ChatAmbientPolicy(ocrCaptureAllLocalOnly: true)
        excludedPolicy.ambientExcludeTitles.insert(ChatAmbientPolicy.canonicalSessionKey(for: "端侧研发群"))
        let excludedOut = try sensor.processCapturedImage(
            excludedImg,
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "微信",
            windowWidth: 900,
            window: 1021,
            policy: excludedPolicy,
            force: true
        )
        if case .produced = excludedOut {
            XCTFail("Excluded chat behind subtle divider must stay blocked")
        }
    }

    // MARK: - 2. Wide & mid-width detached dim counts, short tokens & multi-token spacing

    func testWideAndMidWidthDetachedDimCountAndMultiTokenTitlesRecoverWhileBlockingSuffixes() throws {
        let sensor = makeSensor()
        let fg = rgb(0xE2E2E2)
        let dim1 = rgb(0x9A9A9A)
        let dim2 = rgb(0x787878)

        // 2a. Wide dark windows with small dim detached count (previously failed .layout due to 1200px empty-void tile + no 2x retry)
        for (idx, width) in [2200, 3024, 3840].enumerated() {
            let img = try renderDarkWeChatWindow(width: width, sidebarWidth: 560) { _, _, h, sW in
                let sz = self.drawText("产品讨论组", x: sW + 44, topFromTop: 34, height: h, size: 32, color: fg)
                self.drawText("(16)", x: sW + 44 + sz.width + 18, topFromTop: 42, height: h, size: 24, color: dim2)
            }
            try assertProducedGroup(
                img,
                expectedTitle: "产品讨论组 (16)",
                windowWidth: Double(width) / 2.0,
                window: UInt32(1100 + idx),
                sensor: sensor
            )
        }

        // 2b. Mid-width dark windows with smaller dim baseline-offset detached count (+40px)
        for (idx, cfg) in [(1440, CGFloat(20), CGFloat(48)), (1800, CGFloat(24), CGFloat(44))].enumerated() {
            let img = try renderDarkWeChatWindow(width: cfg.0, sidebarWidth: 560) { _, _, h, sW in
                let sz = self.drawText("端侧架构讨论组", x: sW + 44, topFromTop: 36, height: h, size: 32, color: fg)
                self.drawText("(28)", x: sW + 44 + sz.width + 40, topFromTop: cfg.2, height: h, size: cfg.1, color: dim1)
            }
            try assertProducedGroup(
                img,
                expectedTitle: "端侧架构讨论组 (28)",
                windowWidth: Double(cfg.0) / 2.0,
                window: UInt32(1110 + idx),
                sensor: sensor
            )
        }

        // 2c. Multi-token spaced mixed Latin/CJK across mid-width and very wide dark windows
        for (idx, width) in [1280, 1600, 2400, 3440].enumerated() {
            let img = try renderDarkWeChatWindow(width: width, sidebarWidth: 560) { _, _, h, sW in
                var x = sW + 44
                let s1 = self.drawText("Raw Memory", x: x, topFromTop: 36, height: h, size: 32, color: fg)
                x += s1.width + 48
                let s2 = self.drawText("研发群", x: x, topFromTop: 36, height: h, size: 32, color: fg)
                x += s2.width + 16
                self.drawText("(18)", x: x, topFromTop: 38, height: h, size: 28, color: dim1)
            }
            try assertProducedGroup(
                img,
                expectedTitle: "Raw Memory 研发群 (18)",
                windowWidth: Double(width) / 2.0,
                window: UInt32(1120 + idx),
                sensor: sensor
            )
        }

        // 2d. Multi-token with dim dash & dim count on mid-width dark window
        let dashImg = try renderDarkWeChatWindow(width: 1600, sidebarWidth: 560) { _, _, h, sW in
            var x = sW + 44
            for (txt, sz, col) in [
                ("Backend", CGFloat(32), fg),
                ("-", CGFloat(28), dim1),
                ("Infra 核心组", CGFloat(32), fg),
                ("(19)", CGFloat(26), dim2),
            ] {
                let s = self.drawText(txt, x: x, topFromTop: 36 + (34 - sz) * 0.5, height: h, size: sz, color: col)
                x += s.width + 18
            }
        }
        try assertProducedGroup(dashImg, expectedTitle: "Backend - Infra 核心组 (19)", windowWidth: 800, window: 1130, sensor: sensor)

        // 2e. Short 3-char Latin title + detached count on wide dark windows
        for (idx, width) in [2200, 3024, 3840].enumerated() {
            let img = try renderDarkWeChatWindow(width: width, sidebarWidth: 560) { _, _, h, sW in
                let sz = self.drawText("ops", x: sW + 44, topFromTop: 34, height: h, size: 32, color: fg)
                self.drawText("(16)", x: sW + 44 + sz.width + 70, topFromTop: 40, height: h, size: 24, color: dim1)
            }
            try assertProducedGroup(
                img,
                expectedTitle: "ops (16)",
                windowWidth: Double(width) / 2.0,
                window: UInt32(1140 + idx),
                sensor: sensor
            )
        }

        // Paired negative controls:
        var allowPrefix = ChatAmbientPolicy(ocrCaptureAllLocalOnly: false)
        allowPrefix.allowSessions = [ChatAmbientPolicy.canonicalSessionID(for: "端侧架构讨论组")]

        // 2f-neg1: Genuinely unclosed detached "(28" (no closing paren in pixels) must NOT authorize "端侧架构讨论组" or become a group!
        let unclosedImg = try renderDarkWeChatWindow(width: 1800, sidebarWidth: 560) { _, _, h, sW in
            let sz = self.drawText("端侧架构讨论组", x: sW + 44, topFromTop: 36, height: h, size: 32, color: fg)
            self.drawText("(28", x: sW + 44 + sz.width + 76, topFromTop: 44, height: h, size: 24, color: dim1)
        }
        let unclosedOut = try sensor.processCapturedImage(
            unclosedImg, bundleIdentifier: "com.tencent.xinWeChat", windowTitle: "微信",
            windowWidth: 900, window: 1150, policy: allowPrefix, force: true
        )
        if case .produced = unclosedOut {
            XCTFail("Unclosed detached '(28' must never authorize allowlisted prefix")
        }

        // 2f-neg2: Separated dim and bright real suffixes (+84px PRIVATE, +150px 隐私) must fail closed as .layout.
        for (idx, suffixCase) in [("PRIVATE", CGFloat(84), fg), ("PRIVATE", CGFloat(84), dim2), ("隐私", CGFloat(150), dim2)].enumerated() {
            let suffixImg = try renderDarkWeChatWindow(width: 1800, sidebarWidth: 560) { _, _, h, sW in
                let sz = self.drawText("端侧架构讨论组", x: sW + 44, topFromTop: 36, height: h, size: 32, color: fg)
                self.drawText(suffixCase.0, x: sW + 44 + sz.width + suffixCase.1, topFromTop: 36, height: h, size: 32, color: suffixCase.2)
            }
            let pl = sensor.detectPaneLeft(cgImage: suffixImg, hasSidebar: true)
            let (hdr, miss) = try sensor.diagnoseChatHeader(suffixImg, paneLeft: pl)
            XCTAssertNil(hdr, "Separated suffix '\(suffixCase.0)' must be rejected")
            XCTAssertEqual(miss, .layout, "Separated suffix '\(suffixCase.0)' must report .layout")
            let out = try sensor.processCapturedImage(
                suffixImg, bundleIdentifier: "com.tencent.xinWeChat", windowTitle: "微信",
                windowWidth: 900, window: UInt32(1151 + idx), policy: allowPrefix, force: true
            )
            if case .produced = out {
                XCTFail("Separated suffix '\(suffixCase.0)' must never match allowlisted prefix")
            }
        }

        // 2f-neg3: Close dim genuine suffix ("保密", "XY", "千") must NEVER be dropped by 2x retry to match allowlisted prefix.
        for (idx, suffix) in ["保密", "XY", "千"].enumerated() {
            let closeSuffixImg = try renderDarkWeChatWindow(width: 1800, sidebarWidth: 560) { _, _, h, sW in
                let sz = self.drawText("端侧架构讨论组", x: sW + 44, topFromTop: 36, height: h, size: 32, color: fg)
                self.drawText(suffix, x: sW + 44 + sz.width + 18, topFromTop: 42, height: h, size: 22, color: dim2)
            }
            let out = try sensor.processCapturedImage(
                closeSuffixImg, bundleIdentifier: "com.tencent.xinWeChat", windowTitle: "微信",
                windowWidth: 900, window: UInt32(1160 + idx), policy: allowPrefix, force: true
            )
            if case .produced = out {
                XCTFail("Dim close suffix '\(suffix)' must never be dropped to authorize allowlisted prefix")
            }
        }

        // 2f-neg4: Hidden middle dot on dark #1E1E1E must NEVER match plain allowlisted name.
        let dottedImg = try renderDarkWeChatWindow(width: 1800, sidebarWidth: 560) { _, _, h, sW in
            self.drawText("Alpha·Beta (16)", x: sW + 44, topFromTop: 36, height: h, size: 32, color: fg)
        }
        let allowPlain = ChatAmbientPolicy(allowSessions: [ChatAmbientPolicy.canonicalSessionID(for: "AlphaBeta")])
        let dottedOut = try sensor.processCapturedImage(
            dottedImg, bundleIdentifier: "com.tencent.xinWeChat", windowTitle: "微信",
            windowWidth: 900, window: 1170, policy: allowPlain, force: true
        )
        if case .produced = dottedOut {
            XCTFail("Dotted dark title 'Alpha·Beta' must never authorize 'AlphaBeta'")
        }

        // 2f-neg5: Truncated ellipsis before count on dark #1E1E1E must fail closed.
        let truncImg = try renderDarkWeChatWindow(width: 1800, sidebarWidth: 560) { _, _, h, sW in
            self.drawText("端侧架构讨论组… (28)", x: sW + 44, topFromTop: 36, height: h, size: 32, color: fg)
        }
        let truncOut = try sensor.processCapturedImage(
            truncImg, bundleIdentifier: "com.tencent.xinWeChat", windowTitle: "微信",
            windowWidth: 900, window: 1171, policy: allowPrefix, force: true
        )
        if case .produced = truncOut {
            XCTFail("Truncated dark title must fail closed")
        }
    }

    // MARK: - 3. Detached count + mute bell + far-right toolbar (1x partial drop of leading title ink)

    func testDarkComboDetachedCountMuteAndToolbarRecoversMissingLeadingInk() throws {
        let sensor = makeSensor()
        let fg = rgb(0xE2E2E2)
        let dim1 = rgb(0x9A9A9A)
        let dim2 = rgb(0x787878)

        let comboCases: [(width: Int, gap: CGFloat)] = [
            (1200, 16), (1200, 36), (1440, 16), (1440, 36), (1440, 72),
        ]
        for (idx, tc) in comboCases.enumerated() {
            let img = try renderDarkWeChatWindow(width: tc.width, sidebarWidth: 560) { _, winW, h, sW in
                let sz = self.drawText("端侧架构研发群", x: sW + 44, topFromTop: 36, height: h, size: 30, color: fg)
                let csz = self.drawText("(28)", x: sW + 44 + sz.width + tc.gap, topFromTop: 40, height: h, size: 24, color: dim2)
                self.drawSFSymbol("bell.slash", x: sW + 44 + sz.width + tc.gap + csz.width + 12, centerYFromTop: 55, height: h, size: 26, color: dim1)
                self.drawSFSymbol("ellipsis", x: winW - 64, centerYFromTop: 55, height: h, size: 28, color: dim1)
                self.drawSFSymbol("video", x: winW - 134, centerYFromTop: 55, height: h, size: 28, color: dim1)
                self.drawSFSymbol("phone", x: winW - 204, centerYFromTop: 55, height: h, size: 28, color: dim1)
            }
            try assertProducedGroup(
                img,
                expectedTitle: "端侧架构研发群 (28)",
                windowWidth: Double(tc.width) / 2.0,
                window: UInt32(1200 + idx),
                sensor: sensor
            )
        }

        // Negative control 3a: misplaced/right-shifted title with NO leading ink must stay .layout!
        let misplacedImg = try renderDarkWeChatWindow(width: 1440, sidebarWidth: 560) { _, _, h, sW in
            self.drawText("端侧架构研发群 (28)", x: sW + 340, topFromTop: 36, height: h, size: 30, color: fg)
        }
        let misplacedPane = sensor.detectPaneLeft(cgImage: misplacedImg, hasSidebar: true)
        let (misplacedHdr, misplacedMiss) = try sensor.diagnoseChatHeader(misplacedImg, paneLeft: misplacedPane)
        XCTAssertNil(misplacedHdr)
        XCTAssertEqual(misplacedMiss, .layout)

        // Negative control 3b: standalone "(28)" with no title ink must stay .layout!
        let standaloneCountImg = try renderDarkWeChatWindow(width: 1440, sidebarWidth: 560) { _, _, h, sW in
            self.drawText("(28)", x: sW + 44, topFromTop: 40, height: h, size: 26, color: fg)
        }
        let standaloneOut = try sensor.processCapturedImage(
            standaloneCountImg, bundleIdentifier: "com.tencent.xinWeChat", windowTitle: "微信",
            windowWidth: 720, window: 1210, policy: ChatAmbientPolicy(ocrCaptureAllLocalOnly: true), force: true
        )
        if case .produced = standaloneOut {
            XCTFail("Standalone '(28)' must never produce a chat event")
        }
    }

    // MARK: - 4. Unequal box heights in multi-token headers

    func testUnequalBoxHeightsPreserveDetachedCountScalingWhileBlockingSuffix() throws {
        let sensor = makeSensor()
        let fg = rgb(0xE2E2E2)
        let dim1 = rgb(0x9A9A9A)
        let dim2 = rgb(0x787878)

        // Positive: small leading lowercase token + tall CJK middle token + detached small count
        for (idx, width) in [1440, 2200, 3440].enumerated() {
            let img = try renderDarkWeChatWindow(width: width, sidebarWidth: 560) { _, _, h, sW in
                var x = sW + 44
                let s1 = self.drawText("ops", x: x, topFromTop: 46, height: h, size: 22, color: dim1)
                x += s1.width + 32
                let s2 = self.drawText("端侧核心研发讨论组", x: x, topFromTop: 30, height: h, size: 36, color: fg)
                x += s2.width + 130
                self.drawText("(24)", x: x, topFromTop: 46, height: h, size: 22, color: dim2)
            }
            try assertProducedGroup(
                img,
                expectedTitle: "ops 端侧核心研发讨论组 (24)",
                windowWidth: Double(width) / 2.0,
                window: UInt32(1300 + idx),
                sensor: sensor
            )
        }

        // Negative control 4a: same unequal-height prefix followed by separated PRIVATE (+130px) must reject as .layout!
        let badSuffixImg = try renderDarkWeChatWindow(width: 2200, sidebarWidth: 560) { _, _, h, sW in
            var x = sW + 44
            let s1 = self.drawText("ops", x: x, topFromTop: 46, height: h, size: 22, color: dim1)
            x += s1.width + 32
            let s2 = self.drawText("端侧核心研发讨论组", x: x, topFromTop: 30, height: h, size: 36, color: fg)
            x += s2.width + 130
            self.drawText("PRIVATE", x: x, topFromTop: 42, height: h, size: 24, color: fg)
        }
        let pl = sensor.detectPaneLeft(cgImage: badSuffixImg, hasSidebar: true)
        let (badHdr, badMiss) = try sensor.diagnoseChatHeader(badSuffixImg, paneLeft: pl)
        XCTAssertNil(badHdr)
        XCTAssertEqual(badMiss, .layout)

        // Negative control 4b: second title below a rejected unequal-height top row must never fall through!
        let secondRowResult = NativeWeChatOCRSensor.leftHeaderGroup(
            from: [
                Item(text: "ops", x: 0.05, y: 0.955, w: 0.04, h: 0.014, confidence: 0.95, isGreen: false),
                Item(text: "端侧核心研发讨论组", x: 0.11, y: 0.950, w: 0.20, h: 0.026, confidence: 0.98, isGreen: false),
                Item(text: "PRIVATE", x: 0.45, y: 0.955, w: 0.10, h: 0.020, confidence: 0.98, isGreen: false),
                Item(text: "ALLOWED ROOM", x: 0.05, y: 0.895, w: 0.18, h: 0.022, confidence: 0.98, isGreen: false),
            ],
            paneLeft: 0,
            paneWidth: 1,
            maxStartRelX: 0.30
        )
        XCTAssertNil(secondRowResult)
    }

    // MARK: - 5. Pixel-verified left & right margins vs genuine clipping

    func testPixelAwareMarginsKeepUnclippedTitlesWhileBlockingGenuineClipping() throws {
        let sensor = makeSensor()
        let fg = rgb(0xE2E2E2)
        let dim1 = rgb(0x9A9A9A)

        // 5a. Compact left padding (12px, 16px from divider) where pixel ink has clean margin even though Vision box pads to x=0
        for (idx, padX) in [CGFloat(12), CGFloat(16)].enumerated() {
            let img = try renderDarkWeChatWindow(width: 1800, sidebarWidth: 560) { _, _, h, sW in
                self.drawText("端侧架构组 (16)", x: sW + padX, topFromTop: 36, height: h, size: 32, color: fg)
            }
            try assertProducedGroup(img, expectedTitle: "端侧架构组 (16)", windowWidth: 900, window: UInt32(1400 + idx), sensor: sensor)
        }

        // 5b. Long unclipped title on mid-width window ending inside cropW with clear dark margin before rightReserve & ellipsis
        let longFitTitle = "2026年端侧个人记忆系统架构评审与产品协同讨论群 (36)"
        let longFitImg = try renderDarkWeChatWindow(width: 1440, sidebarWidth: 560) { _, winW, h, sW in
            self.drawText(longFitTitle, x: sW + 32, topFromTop: 36, height: h, size: 30, color: fg)
            self.drawSFSymbol("ellipsis", x: winW - 48, centerYFromTop: 55, height: h, size: 24, color: dim1)
        }
        try assertProducedGroup(longFitImg, expectedTitle: longFitTitle, windowWidth: 720, window: 1410, sensor: sensor)

        // Negative control 5c: genuinely right-clipped title crossing cropW must fail closed and never authorize allowlisted prefix!
        let clippedLongTitle = "Raw Memory 端侧架构与产品协同讨论群 (42)"
        let clippedRightImg = try renderDarkWeChatWindow(width: 1200, sidebarWidth: 520) { _, _, h, sW in
            self.drawText(clippedLongTitle, x: sW + 40, topFromTop: 36, height: h, size: 30, color: fg)
        }
        let clippedPane = sensor.detectPaneLeft(cgImage: clippedRightImg, hasSidebar: true)
        let (clippedHdr, clippedMiss) = try sensor.diagnoseChatHeader(clippedRightImg, paneLeft: clippedPane)
        XCTAssertNil(clippedHdr, "Right-clipped title must reject instead of emitting truncated count")
        XCTAssertEqual(clippedMiss, .layout)

        // Negative control 5d: suffix starting immediately past cropW across a word space must NOT authorize allowlisted prefix!
        let boundarySuffixImg = try renderDarkWeChatWindow(width: 1440, sidebarWidth: 560) { _, _, h, sW in
            let sz = self.drawText(longFitTitle, x: sW + 32, topFromTop: 36, height: h, size: 30, color: fg)
            self.drawText("PRIVATE", x: sW + 32 + sz.width + 20, topFromTop: 36, height: h, size: 30, color: fg)
        }
        var allowLong = ChatAmbientPolicy(ocrCaptureAllLocalOnly: false)
        allowLong.allowSessions = [ChatAmbientPolicy.canonicalSessionID(for: longFitTitle)]
        let boundaryOut = try sensor.processCapturedImage(
            boundarySuffixImg, bundleIdentifier: "com.tencent.xinWeChat", windowTitle: "微信",
            windowWidth: 720, window: 1412, policy: allowLong, force: true
        )
        if case .produced = boundaryOut {
            XCTFail("Title with continuing suffix immediately past cropW must fail closed")
        }

        // Negative control 5e: genuinely left-clipped title (ink sliced at column 0 by paneLeft) must fail closed!
        let leftClippedImg = try renderDarkWeChatWindow(width: 1800, sidebarWidth: 560) { _, _, h, sW in
            self.drawText("端侧架构组 (16)", x: sW + 44, topFromTop: 36, height: h, size: 32, color: fg)
        }
        // Pass a paneLeft that slices right through the middle of "端侧架构组"
        let (leftClipHdr, leftClipMiss) = try sensor.diagnoseChatHeader(leftClippedImg, paneLeft: 650.0 / 1800.0)
        XCTAssertNil(leftClipHdr, "Genuinely left-clipped title must be rejected")
        XCTAssertEqual(leftClipMiss, .layout)
    }

    func testOneDigitMemberBadgeDoesNotInvalidateShortRoomName() throws {
        let names = ["家 (6)", "群 (8)", "A-B (5)", "[群] (9)", "A & B (7)"]
        for title in names {
            XCTAssertTrue(ChatAmbientPolicy.isPlausibleChatTitle(title), title)
        }
        for (i, title) in names.enumerated() {
            let img = try renderDarkWeChatWindow(width: 1800, sidebarWidth: 560) { _, _, h, sW in
                self.drawText(title, x: sW + 32, topFromTop: 36, height: h, size: 36, color: self.rgb(0xE2E2E2))
            }
            try assertProducedGroup(img, expectedTitle: title, windowWidth: 900,
                                    window: UInt32(1600 + i), sensor: makeSensor())
        }
    }

    func testShortTitlePreservesSuffixAndExclusionChecks() {
        func read(_ title: String, excluding name: String? = nil) -> String? {
            var policy = ChatAmbientPolicy(ocrCaptureAllLocalOnly: true)
            if let name { policy.workbenchExclusions = [ChatAmbientPolicy.canonicalSessionKey(for: name)] }
            let observation = Item(text: title, x: 0.06, y: 0.95, w: 0.13, h: 0.024, confidence: 0.95, isGreen: false)
            let message = Item(text: "Example message", x: 0.15, y: 0.66, w: 0.23, h: 0.03,
                               confidence: 0.95, isGreen: false)
            return makeSensor().buildEvents(observations: [observation, message], paneLeft: 0,
                                             overrideTitle: nil, policy: policy, window: 1650)?.0
        }
        XCTAssertEqual(read("家（6）"), "家")
        XCTAssertEqual(read("家 ( 6 )"), "家")
        XCTAssertNil(read("家 (6)", excluding: "家"))
        XCTAssertNil(read("[群] (9)", excluding: "[群]"))
        for title in ["(9)", " (6)", "回 (7)", "A (6)", "三 (5)", "组\u{430} (8)", "消息详情 (5)",
                      "群… (6)", "家... (6)", "A!!! (5)", "家（7)", "家 (7）"] {
            XCTAssertNil(read(title), title)
        }
        XCTAssertFalse(OCRQuality.accepts("家 (6)", title: true))
    }
}
