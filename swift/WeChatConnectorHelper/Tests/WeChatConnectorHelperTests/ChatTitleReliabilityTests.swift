import AppKit
import CoreGraphics
import CoreImage
import XCTest
@testable import WeChatConnectorHelper

/// Offline synthetic 2x desktop CGImage and deterministic Vision observation regressions
/// for foreground chat header/title recognition reliability and identity/permission boundaries.
final class ChatTitleReliabilityTests: XCTestCase {
    private typealias Item = NativeWeChatOCRSensor.ObsItem

    private func makeSensor(paused: @escaping () -> Bool = { false }) -> (NativeWeChatOCRSensor, EngineManager) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wx-title-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let engine = EngineManager(dataDir: dir, baseURL: URL(string: "http://127.0.0.1:1")!)
        let sensor = NativeWeChatOCRSensor(engine: engine, isPaused: paused, onCaptureSummary: { _, _ in })
        return (sensor, engine)
    }

    private func item(
        _ text: String,
        x: Double,
        y: Double,
        w: Double = 0.12,
        h: Double = 0.02,
        confidence: Float = 0.97,
        isGreen: Bool = false
    ) -> Item {
        Item(text: text, x: x, y: y, w: w, h: h, confidence: confidence, isGreen: isGreen)
    }

    private func drawText(
        _ text: String,
        x: CGFloat,
        topFromTop: CGFloat,
        height h: CGFloat,
        size: CGFloat = 32,
        weight: NSFont.Weight = .medium,
        color: NSColor = .black
    ) -> CGFloat {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: size, weight: weight),
            .foregroundColor: color,
        ]
        let ns = text as NSString
        let sz = ns.size(withAttributes: attrs)
        ns.draw(at: NSPoint(x: x, y: h - topFromTop - sz.height), withAttributes: attrs)
        return sz.width
    }

    private func renderWindow(
        width: Int,
        height: Int,
        sidebarWidth: Int,
        darkIconRailWidth: Int = 120,
        headerHeight: Int = 114,
        headerBgLuma: CGFloat? = nil,
        headerDividerHeight: CGFloat = 2,
        headerDividerLuma: CGFloat? = nil,
        composerHeight: Int = 240,
        dark: Bool = false,
        sidebarContent: Bool = true,
        bodyText: String = "SYNTHETIC MESSAGE BODY",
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

        let canvasG: CGFloat = dark ? 25.0 / 255.0 : 243.0 / 255.0
        let hdrG: CGFloat = headerBgLuma ?? canvasG
        let sideG: CGFloat = dark ? 29.0 / 255.0 : 247.0 / 255.0
        let divG: CGFloat = dark ? 44.0 / 255.0 : 229.0 / 255.0

        ctx.setFillColor(gray: canvasG, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

        ctx.setFillColor(gray: hdrG, alpha: 1)
        ctx.fill(CGRect(x: sideW, y: h - CGFloat(headerHeight), width: w - sideW, height: CGFloat(headerHeight)))

        if sidebarWidth > 0 {
            ctx.setFillColor(gray: sideG, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: sideW, height: h))
            if darkIconRailWidth > 0 && sidebarWidth > darkIconRailWidth + 80 {
                ctx.setFillColor(gray: dark ? 35.0 / 255.0 : 46.0 / 255.0, alpha: 1)
                ctx.fill(CGRect(x: 0, y: 0, width: CGFloat(darkIconRailWidth), height: h))
            }
            if sidebarContent {
                let listX = CGFloat(min(darkIconRailWidth, max(0, sidebarWidth - 160)))
                let listW = sideW - listX
                for row in 0..<6 {
                    let ry = h - CGFloat(headerHeight) - CGFloat(row + 1) * 124
                    if ry < 0 { break }
                    if row == 1 {
                        ctx.setFillColor(gray: dark ? 48.0 / 255.0 : 212.0 / 255.0, alpha: 1)
                        ctx.fill(CGRect(x: listX, y: ry, width: listW, height: 124))
                    }
                    ctx.setFillColor(red: 0.42, green: 0.54, blue: 0.70, alpha: 1)
                    ctx.fill(CGRect(x: listX + 18, y: ry + 26, width: 68, height: 68))
                }
            }
            ctx.setFillColor(gray: divG, alpha: 1)
            ctx.fill(CGRect(x: sideW - 1, y: 0, width: 2, height: h))
        }

        if headerDividerHeight > 0 {
            ctx.setFillColor(gray: headerDividerLuma ?? divG, alpha: 1)
            ctx.fill(CGRect(x: sideW, y: h - CGFloat(headerHeight), width: w - sideW, height: headerDividerHeight))
        }

        ctx.setFillColor(gray: divG, alpha: 1)
        ctx.fill(CGRect(x: sideW, y: CGFloat(composerHeight), width: w - sideW, height: 2))

        // White/dark peer bubble behind body message
        let msgTop = CGFloat(headerHeight) + 120
        let msgY = h - msgTop - 64
        ctx.setFillColor(gray: dark ? 44.0 / 255.0 : 1.0, alpha: 1)
        ctx.fill(CGRect(x: sideW + 110, y: msgY, width: min(520, w - sideW - 150), height: 64))

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)

        if sidebarContent && sidebarWidth > 0 {
            let listX = CGFloat(min(darkIconRailWidth, max(0, sidebarWidth - 160)))
            _ = drawText("搜索", x: listX + 28, topFromTop: 38, height: h, size: 22, weight: .regular, color: .gray)
        }

        drawHeader(ctx, w, h, sideW)

        _ = drawText(
            bodyText,
            x: sideW + 132,
            topFromTop: msgTop + 14,
            height: h,
            size: 28,
            weight: .regular,
            color: dark ? .white : .black
        )

        return try XCTUnwrap(ctx.makeImage())
    }

    private func blurImage(_ image: CGImage, radius: Double) throws -> CGImage {
        let ci = CIImage(cgImage: image)
        let filter = try XCTUnwrap(CIFilter(name: "CIGaussianBlur"))
        filter.setValue(ci, forKey: kCIInputImageKey)
        filter.setValue(radius, forKey: kCIInputRadiusKey)
        let ciCtx = CIContext()
        return try XCTUnwrap(ciCtx.createCGImage(try XCTUnwrap(filter.outputImage), from: ci.extent))
    }

    // MARK: - 1. Detached group member count (Vision 2x) vs separated PRIVATE suffix control

    func testDetachedGroupMemberCountRecoversWhileSeparatedPrivateSuffixBlocks() throws {
        let (sensor, _) = makeSensor()
        var policy = ChatAmbientPolicy(ocrCaptureAllLocalOnly: true)

        // Exact 2x synthetic baseline: 1800x1460 canvas, pane starts at 560, title 32px at x=604 top=34,
        // detached (16) a further 84px right of the end of a short Han title on the same row.
        let detachedCountImg = try renderWindow(width: 1800, height: 1460, sidebarWidth: 560, headerHeight: 114) { _, _, h, _ in
            let tw = drawText("架构组", x: 604, topFromTop: 34, height: h, size: 32)
            _ = drawText("(16)", x: 604 + tw + 84, topFromTop: 34, height: h, size: 32)
        }
        let outcome = try sensor.processCapturedImage(
            detachedCountImg,
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "微信",
            windowWidth: 900,
            window: 301,
            policy: policy,
            force: true
        )
        guard case .produced(let label, let events, _) = outcome else {
            return XCTFail("Detached group member count (+84px) must be recognized instead of noHeader; got \(outcome)")
        }
        XCTAssertEqual(label, "架构组")
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual((events.first?["context"] as? [String: Any])?["is_group"] as? Bool, true)

        // Detached count with a small non-text icon between title and (16)
        let iconGapImg = try renderWindow(width: 1800, height: 1460, sidebarWidth: 560, headerHeight: 114) { ctx, _, h, _ in
            let tw = drawText("架构组", x: 604, topFromTop: 34, height: h, size: 32)
            ctx.setStrokeColor(gray: 0.48, alpha: 1)
            ctx.setLineWidth(2)
            ctx.strokeEllipse(in: CGRect(x: 604 + tw + 26, y: h - 62, width: 22, height: 22))
            _ = drawText("(16)", x: 604 + tw + 84, topFromTop: 34, height: h, size: 32)
        }
        let iconGapOutcome = try sensor.processCapturedImage(
            iconGapImg,
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "微信",
            windowWidth: 900,
            window: 302,
            policy: policy,
            force: true
        )
        guard case .produced(let iconLabel, let iconEvents, _) = iconGapOutcome else {
            return XCTFail("Detached count with small icon in gap must be recognized; got \(iconGapOutcome)")
        }
        XCTAssertEqual(iconLabel, "架构组")
        XCTAssertEqual((iconEvents.first?["context"] as? [String: Any])?["is_group"] as? Bool, true)

        // Control: separated PRIVATE suffix 84px right of the exact same title MUST stay blocked (noHeader)
        let privateSuffixImg = try renderWindow(width: 1800, height: 1460, sidebarWidth: 560, headerHeight: 114) { _, _, h, _ in
            let tw = drawText("架构组", x: 604, topFromTop: 34, height: h, size: 32)
            _ = drawText("PRIVATE", x: 604 + tw + 84, topFromTop: 34, height: h, size: 32)
        }
        let privateOutcome = try sensor.processCapturedImage(
            privateSuffixImg,
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "微信",
            windowWidth: 900,
            window: 303,
            policy: policy,
            force: true
        )
        guard case .noHeader = privateOutcome else {
            return XCTFail("Separated PRIVATE suffix (+84px) must fail closed as noHeader; got \(privateOutcome)")
        }

        // Allowlist-only mode for "架构组" must NEVER admit the separated PRIVATE variant
        var allowOnly = ChatAmbientPolicy(ocrCaptureAllLocalOnly: false)
        allowOnly.allowSessions = [ChatAmbientPolicy.canonicalSessionID(for: "架构组")]
        let allowPrivateOutcome = try sensor.processCapturedImage(
            privateSuffixImg,
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "微信",
            windowWidth: 900,
            window: 304,
            policy: allowOnly,
            force: true
        )
        guard case .noHeader = allowPrivateOutcome else {
            return XCTFail("Allowlisted prefix must never accept separated PRIVATE suffix; got \(allowPrivateOutcome)")
        }

        // Exclusion contract: excluded "架构组" must remain blocked even with detached (16)
        policy.ambientExcludeTitles.insert(ChatAmbientPolicy.canonicalSessionKey(for: "架构组"))
        let excludedOutcome = try sensor.processCapturedImage(
            detachedCountImg,
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "微信",
            windowWidth: 900,
            window: 305,
            policy: policy,
            force: true
        )
        if case .produced = excludedOutcome {
            XCTFail("Excluded chat must never produce events even when detached count is recognized")
        }
    }

    // MARK: - 2. Deterministic detached count, malformed suffix, truncation & second-row guards

    func testDetachedMemberCountAndSuffixGuardsDeterministicObservations() {
        let (sensor, _) = makeSensor()
        var allowPolicy = ChatAmbientPolicy(ocrCaptureAllLocalOnly: false)
        allowPolicy.allowSessions = [ChatAmbientPolicy.canonicalSessionID(for: "ORCHARD ROOM")]
        let body = item("SYNTHETIC BODY", x: 0.12, y: 0.66)

        // Positive: detached trailing count within bounded distance (gap = 0.095 > old 0.06)
        let detached = sensor.buildEvents(
            observations: [
                item("ORCHARD ROOM", x: 0.05, y: 0.955, w: 0.16),
                item("(16)", x: 0.305, y: 0.955, w: 0.05),
                body,
            ],
            paneLeft: 0,
            overrideTitle: nil,
            policy: allowPolicy,
            window: 310
        )
        XCTAssertEqual(detached?.0, "ORCHARD ROOM")
        XCTAssertEqual((detached?.1.first?["context"] as? [String: Any])?["is_group"] as? Bool, true)

        // Positive: full-width detached count with slightly smaller 3-scalar "(5)" at conf 0.42
        let smallCount = sensor.buildEvents(
            observations: [
                item("ORCHARD ROOM", x: 0.05, y: 0.955, w: 0.16),
                item("（5）", x: 0.30, y: 0.952, w: 0.04, confidence: 0.42),
                body,
            ],
            paneLeft: 0,
            overrideTitle: nil,
            policy: allowPolicy,
            window: 311
        )
        XCTAssertEqual(smallCount?.0, "ORCHARD ROOM")
        XCTAssertEqual((smallCount?.1.first?["context"] as? [String: Any])?["is_group"] as? Bool, true)

        // Negatives: malformed count, trailing PRIVATE after count, far-away count, standalone count,
        // truncation ellipsis, and ambiguous second row under rejected top row must ALL return nil.
        let negativeHeaders: [(String, [Item])] = [
            ("malformed_alnum_count", [item("ORCHARD ROOM", x: 0.05, y: 0.955, w: 0.16), item("(16x)", x: 0.30, y: 0.955, w: 0.06)]),
            ("unclosed_count", [item("ORCHARD ROOM", x: 0.05, y: 0.955, w: 0.16), item("(16", x: 0.30, y: 0.955, w: 0.05)]),
            ("count_then_private", [
                item("ORCHARD ROOM", x: 0.05, y: 0.955, w: 0.16),
                item("(16)", x: 0.30, y: 0.955, w: 0.05),
                item("PRIVATE", x: 0.38, y: 0.955, w: 0.10),
            ]),
            ("far_away_count", [item("ORCHARD ROOM", x: 0.05, y: 0.955, w: 0.16), item("(16)", x: 0.78, y: 0.955, w: 0.05)]),
            ("standalone_count", [item("(16)", x: 0.05, y: 0.955, w: 0.05)]),
            ("truncated_ascii_ellipsis", [item("ORCHARD ROOM...", x: 0.05, y: 0.955, w: 0.22)]),
            ("truncated_unicode_ellipsis", [item("ORCHARD ROOM…", x: 0.05, y: 0.955, w: 0.22)]),
            ("truncated_single_period", [item("ORCHARD ROOM.", x: 0.05, y: 0.955, w: 0.20)]),
            ("truncated_period_before_count", [item("ORCHARD ROOM. (16)", x: 0.05, y: 0.955, w: 0.24)]),
            ("truncated_ellipsis_before_count", [item("ORCHARD ROOM… (16)", x: 0.05, y: 0.955, w: 0.24)]),
            ("truncated_period_split_before_count", [item("ORCHARD ROOM.", x: 0.05, y: 0.955, w: 0.20), item("(16)", x: 0.30, y: 0.955, w: 0.05)]),
            ("adjacent_ellipsis_fragment", [item("ORCHARD ROOM", x: 0.05, y: 0.955, w: 0.16), item("...", x: 0.22, y: 0.955, w: 0.03)]),
            ("second_row_under_malformed_top", [
                item("ORCHARD ROOM", x: 0.05, y: 0.955, w: 0.16),
                item("PRIVATE", x: 0.32, y: 0.955, w: 0.10),
                item("ORCHARD ROOM", x: 0.05, y: 0.895, w: 0.16),
            ]),
            ("double_count_suffix", [
                item("ORCHARD ROOM (16)", x: 0.05, y: 0.955, w: 0.20),
                item("(99)", x: 0.34, y: 0.955, w: 0.05),
            ]),
        ]

        for (name, headerObs) in negativeHeaders {
            let result = sensor.buildEvents(
                observations: headerObs + [body],
                paneLeft: 0,
                overrideTitle: nil,
                policy: allowPolicy,
                window: 312
            )
            XCTAssertNil(result, "Adversarial case '\(name)' must fail closed")
        }
    }

    // MARK: - 3. Supported non-text header affordances vs non-droppable text suffixes

    func testSupportedHeaderAffordancesIgnoredWhileRealSuffixesStillBlock() throws {
        let (sensor, _) = makeSensor()
        var allowPolicy = ChatAmbientPolicy(ocrCaptureAllLocalOnly: false)
        allowPolicy.allowSessions = [ChatAmbientPolicy.canonicalSessionID(for: "ORCHARD ROOM")]
        let body = item("SYNTHETIC BODY", x: 0.12, y: 0.66)

        // Deterministic positives: far-right More control ("⋯", "•。。"), higher top-right "⋯", mute bell "🔕" in gap
        XCTAssertEqual(
            NativeWeChatOCRSensor.leftHeaderGroup(
                from: [item("ORCHARD ROOM", x: 0.05, y: 0.95, w: 0.18), item("⋯", x: 0.91, y: 0.95, w: 0.04, confidence: 0.30)],
                paneLeft: 0, paneWidth: 1, maxStartRelX: 0.30
            ),
            "ORCHARD ROOM"
        )
        XCTAssertEqual(
            NativeWeChatOCRSensor.leftHeaderGroup(
                from: [item("ORCHARD ROOM", x: 0.05, y: 0.95, w: 0.18), item("•。。", x: 0.92, y: 0.95, w: 0.03, confidence: 0.30)],
                paneLeft: 0, paneWidth: 1, maxStartRelX: 0.30
            ),
            "ORCHARD ROOM"
        )
        XCTAssertEqual(
            NativeWeChatOCRSensor.leftHeaderGroup(
                from: [item("ORCHARD ROOM", x: 0.05, y: 0.91, w: 0.18), item("⋯", x: 0.91, y: 0.97, w: 0.04, confidence: 0.30)],
                paneLeft: 0, paneWidth: 1, maxStartRelX: 0.30
            ),
            "ORCHARD ROOM"
        )
        XCTAssertEqual(
            NativeWeChatOCRSensor.leftHeaderGroup(
                from: [
                    item("ORCHARD ROOM", x: 0.05, y: 0.95, w: 0.18),
                    item("🔕", x: 0.25, y: 0.95, w: 0.02, confidence: 0.40),
                    item("(16)", x: 0.30, y: 0.95, w: 0.05),
                ],
                paneLeft: 0, paneWidth: 1, maxStartRelX: 0.30
            ),
            "ORCHARD ROOM (16)"
        )

        // Crop-local vertical tolerance: smaller count fragment shifted vertically in 112px crop must NOT be dropped
        XCTAssertEqual(
            NativeWeChatOCRSensor.leftHeaderGroup(
                from: [
                    item("ORCHARD ROOM", x: 0.05, y: 0.38, w: 0.28, h: 0.34),
                    item("(16)", x: 0.36, y: 0.28, w: 0.08, h: 0.22),
                ],
                paneLeft: 0, paneWidth: 1, maxStartRelX: 0.30
            ),
            "ORCHARD ROOM (16)"
        )
        // Adversarial counterpart: shifted smaller PRIVATE suffix in crop coords must NEVER be dropped!
        XCTAssertNil(
            NativeWeChatOCRSensor.leftHeaderGroup(
                from: [
                    item("ORCHARD ROOM", x: 0.05, y: 0.38, w: 0.28, h: 0.34),
                    item("PRIVATE", x: 0.45, y: 0.28, w: 0.16, h: 0.22),
                ],
                paneLeft: 0, paneWidth: 1, maxStartRelX: 0.30
            )
        )

        // Negatives: real text suffixes / garble / search control at far right MUST STILL BLOCK
        for badRight in [
            item("PRIVATE", x: 0.80, y: 0.95, w: 0.12),
            item("搜索", x: 0.82, y: 0.95, w: 0.08),
            item("XY", x: 0.84, y: 0.95, w: 0.05, confidence: 0.30),
            item("\u{F900}", x: 0.25, y: 0.95, w: 0.03),
        ] {
            XCTAssertNil(
                sensor.buildEvents(
                    observations: [item("ORCHARD ROOM", x: 0.05, y: 0.95, w: 0.18), badRight, body],
                    paneLeft: 0,
                    overrideTitle: nil,
                    policy: allowPolicy,
                    window: 320
                ),
                "Non-affordance '\(badRight.text)' must never be ignored"
            )
        }

        // Vision 2x image with drawn far-right 3-dot More button + mute bell icon next to title (and spaced count)
        let withIcons = try renderWindow(width: 1800, height: 1460, sidebarWidth: 560, headerHeight: 112) { ctx, w, h, sideW in
            let tw = drawText("桂花书画社 (16)", x: sideW + 44, topFromTop: 34, height: h, size: 32)
            _ = drawText("🔕", x: sideW + 44 + tw + 12, topFromTop: 35, height: h, size: 32)
            ctx.setFillColor(gray: 0.35, alpha: 1)
            for dx in [0, 12, 24] {
                ctx.fillEllipse(in: CGRect(x: w - 70 + CGFloat(dx), y: h - 62, width: 6, height: 6))
            }
            _ = drawText("...", x: w - 180, topFromTop: 34, height: h, size: 32, color: .darkGray)
        }
        var allowHan = ChatAmbientPolicy(ocrCaptureAllLocalOnly: false)
        allowHan.allowSessions = [ChatAmbientPolicy.canonicalSessionID(for: "桂花书画社")]
        let iconOutcome = try sensor.processCapturedImage(
            withIcons,
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "微信",
            windowWidth: 900,
            window: 321,
            policy: allowHan,
            force: true
        )
        guard case .produced(let iconLabel, let iconEvents, _) = iconOutcome else {
            return XCTFail("Header with far-right More dots and mute bell must succeed; got \(iconOutcome)")
        }
        XCTAssertEqual(iconLabel, "桂花书画社")
        XCTAssertEqual((iconEvents.first?["context"] as? [String: Any])?["is_group"] as? Bool, true)

        // Vision 2x ellipsis truncation regressions (FrameLab geometry: 1800x1460, pane 560, sep 112, headerX 44, top 34):
        // Visibly truncated "桂花书画社…" (even when Vision misreads … as .) and "桂花书画社… (16)" MUST reject as noHeader,
        // and separated Chinese private suffix "隐私" (+150px) MUST reject as noHeader.
        let truncatedEllipsis = try renderWindow(width: 1800, height: 1460, sidebarWidth: 560, headerHeight: 112) { _, _, h, sideW in
            _ = drawText("桂花书画社…", x: sideW + 44, topFromTop: 34, height: h, size: 32)
        }
        let truncOut = try sensor.processCapturedImage(
            truncatedEllipsis,
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "微信",
            windowWidth: 900,
            window: 322,
            policy: allowHan,
            force: true
        )
        guard case .noHeader = truncOut else {
            return XCTFail("Visibly truncated '桂花书画社…' must fail closed as noHeader even if Vision reads '.' ; got \(truncOut)")
        }

        let truncatedBeforeCount = try renderWindow(width: 1800, height: 1460, sidebarWidth: 560, headerHeight: 112) { _, _, h, sideW in
            _ = drawText("桂花书画社… (16)", x: sideW + 44, topFromTop: 34, height: h, size: 32)
        }
        let truncCountOut = try sensor.processCapturedImage(
            truncatedBeforeCount,
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "微信",
            windowWidth: 900,
            window: 323,
            policy: allowHan,
            force: true
        )
        guard case .noHeader = truncCountOut else {
            return XCTFail("Visibly truncated '桂花书画社… (16)' must fail closed as noHeader; got \(truncCountOut)")
        }

        let separatedZhSuffix = try renderWindow(width: 1800, height: 1460, sidebarWidth: 560, headerHeight: 112) { _, _, h, sideW in
            let tw = drawText("桂花书画社", x: sideW + 44, topFromTop: 34, height: h, size: 32)
            _ = drawText("隐私", x: sideW + 44 + tw + 150, topFromTop: 35, height: h, size: 32)
        }
        let zhSuffixOut = try sensor.processCapturedImage(
            separatedZhSuffix,
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "微信",
            windowWidth: 900,
            window: 324,
            policy: allowHan,
            force: true
        )
        guard case .noHeader = zhSuffixOut else {
            return XCTFail("Separated Chinese suffix '隐私' (+150px) must fail closed as noHeader; got \(zhSuffixOut)")
        }
    }

    // MARK: - 4. Compact windows: wide sidebar (>48%), dark icon rail (>=13%), and long titles

    func testCompactWindowPaneEdgeAndLongTitleWithoutClipping() throws {
        let (sensor, _) = makeSensor()
        let policy = ChatAmbientPolicy(ocrCaptureAllLocalOnly: true)

        // 4a. Compact 1120x800 with sidebar 560px (50.0% > old 48% ceiling)
        let compact50 = try renderWindow(width: 1120, height: 800, sidebarWidth: 560, darkIconRailWidth: 120, headerHeight: 114) { _, _, h, sideW in
            _ = drawText("ORCHARD ROOM", x: sideW + 38, topFromTop: 40, height: h, size: 30)
        }
        let out50 = try sensor.processCapturedImage(
            compact50,
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "微信",
            windowWidth: 560,
            window: 330,
            policy: policy,
            force: true
        )
        guard case .produced(let label50, _, _) = out50 else {
            return XCTFail("Compact 1120px window with 50% sidebar must recognize header; got \(out50)")
        }
        XCTAssertEqual(label50, "ORCHARD ROOM")

        // 4b. Compact 1000x760 where 136px dark icon rail sits at 13.6% (>= old 13% scan start!)
        let compactRail = try renderWindow(width: 1000, height: 760, sidebarWidth: 460, darkIconRailWidth: 136, headerHeight: 114) { _, _, h, sideW in
            _ = drawText("林深", x: sideW + 36, topFromTop: 40, height: h, size: 32)
        }
        let outRail = try sensor.processCapturedImage(
            compactRail,
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "微信",
            windowWidth: 500,
            window: 331,
            policy: policy,
            force: true
        )
        guard case .produced(let labelRail, _, _) = outRail else {
            return XCTFail("Compact window with 136px dark icon rail must locate true sidebar edge; got \(outRail)")
        }
        XCTAssertEqual(labelRail, "林深")

        // 4c. Compact 1280x840 with sidebar 560 (pane 720px) and long group title previously clipped by 0.72 crop
        let compactLong = try renderWindow(width: 1280, height: 840, sidebarWidth: 560, darkIconRailWidth: 120, headerHeight: 114) { _, _, h, sideW in
            _ = drawText("端侧记忆系统架构研发讨论群 (15)", x: sideW + 40, topFromTop: 40, height: h, size: 32)
        }
        let outLong = try sensor.processCapturedImage(
            compactLong,
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "微信",
            windowWidth: 640,
            window: 332,
            policy: policy,
            force: true
        )
        guard case .produced(let labelLong, let longEvents, _) = outLong else {
            return XCTFail("Long title fitting inside compact pane must not be falsely clipped at 0.72; got \(outLong)")
        }
        XCTAssertEqual(labelLong, "端侧记忆系统架构研发讨论群")
        XCTAssertEqual((longEvents.first?["context"] as? [String: Any])?["is_group"] as? Bool, true)

        // 4d. Adversarial negative: genuinely right-clipped title extending off the right edge of the pane must still reject
        let genuinelyClipped = try renderWindow(width: 1100, height: 800, sidebarWidth: 560, darkIconRailWidth: 120, headerHeight: 114) { _, _, h, sideW in
            _ = drawText("ORCHARD ROOM PRIVATE LONG TITLE", x: sideW + 40, topFromTop: 40, height: h, size: 34)
        }
        var allowOrchard = ChatAmbientPolicy(ocrCaptureAllLocalOnly: false)
        allowOrchard.allowSessions = [ChatAmbientPolicy.canonicalSessionID(for: "ORCHARD ROOM")]
        let clippedOut = try sensor.processCapturedImage(
            genuinelyClipped,
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "微信",
            windowWidth: 550,
            window: 333,
            policy: allowOrchard,
            force: true
        )
        if case .produced = clippedOut {
            XCTFail("Right-clipped unapproved long title must never match an allowlisted prefix")
        }
    }

    // MARK: - 5. Maximized / ultrawide 4K/5K/6K windows: narrow sidebar (<13%), short Han titles, no left truncation

    func testMaximizedUltrawidePaneEdgeAndShortTitleWithoutFalseEmptyOrLeftTruncation() throws {
        let (sensor, _) = makeSensor()
        let policy = ChatAmbientPolicy(ocrCaptureAllLocalOnly: true)

        // 5a. 4K (3840x2160) with 460px sidebar (12.0% < old 13% floor) and 1-char & 2-char Han titles
        for (idx, title) in ["林深", "家"].enumerated() {
            let img4K = try renderWindow(width: 3840, height: 2160, sidebarWidth: 460, darkIconRailWidth: 120, headerHeight: 120) { _, _, h, sideW in
                _ = drawText(title, x: sideW + 46, topFromTop: 42, height: h, size: 32)
            }
            let out = try sensor.processCapturedImage(
                img4K,
                bundleIdentifier: "com.tencent.xinWeChat",
                windowTitle: "微信",
                windowWidth: 1920,
                window: UInt32(340 + idx),
                policy: policy,
                force: true
            )
            guard case .produced(let label, _, _) = out else {
                return XCTFail("4K maximized window with 460px sidebar must recognize '\(title)'; got \(out)")
            }
            XCTAssertEqual(label, title)
        }

        // 5b. 5K (5120x2880) with 600px sidebar (11.7% < old 13%): "ORCHARD ROOM" must NOT truncate to "HARD ROOM", and "林深" must not be empty!
        let img5KEng = try renderWindow(width: 5120, height: 2880, sidebarWidth: 600, darkIconRailWidth: 120, headerHeight: 120) { _, _, h, sideW in
            _ = drawText("ORCHARD ROOM", x: sideW + 46, topFromTop: 42, height: h, size: 32)
        }
        let pane5KEng = sensor.detectPaneLeft(cgImage: img5KEng, hasSidebar: true)
        XCTAssertTrue((0.110...0.125).contains(pane5KEng), "5K sidebar divider (~0.117) must be detected accurately; got \(pane5KEng)")
        let hdr5KEng = try XCTUnwrap(sensor.readChatHeader(img5KEng, paneLeft: pane5KEng))
        XCTAssertEqual(hdr5KEng.label, "ORCHARD ROOM", "5K sidebar fallback must never slice off 'ORC' to read 'HARD ROOM'")

        let body5K = try sensor.processCapturedImage(
            img5KEng, bundleIdentifier: "com.tencent.xinWeChat", windowTitle: "微信",
            windowWidth: 2560, window: 448, policy: policy, force: true
        )
        guard case .produced(let label5K, let events5K, _) = body5K else {
            return XCTFail("5K chat should keep both header and message. Got \(body5K)")
        }
        XCTAssertEqual(label5K, "ORCHARD ROOM")
        XCTAssertEqual(events5K.count, 1)
        XCTAssertEqual((events5K.first?["content"] as? [String: Any])?["text"] as? String, "SYNTHETIC MESSAGE BODY")

        let img5KHan = try renderWindow(width: 5120, height: 2880, sidebarWidth: 600, darkIconRailWidth: 120, headerHeight: 120) { _, _, h, sideW in
            _ = drawText("林深", x: sideW + 46, topFromTop: 42, height: h, size: 32)
        }
        let pane5KHan = sensor.detectPaneLeft(cgImage: img5KHan, hasSidebar: true)
        let hdr5KHan = try XCTUnwrap(sensor.readChatHeader(img5KHan, paneLeft: pane5KHan))
        XCTAssertEqual(hdr5KHan.label, "林深")

        // 5c. 6K (6016x3384) with 600px sidebar (10.0%): extreme aspect ratio must not cause empty or hallucinated read
        let img6KHan = try renderWindow(width: 6016, height: 3384, sidebarWidth: 600, darkIconRailWidth: 120, headerHeight: 120) { _, _, h, sideW in
            _ = drawText("家", x: sideW + 46, topFromTop: 42, height: h, size: 32)
        }
        let pane6KHan = sensor.detectPaneLeft(cgImage: img6KHan, hasSidebar: true)
        let hdr6KHan = try XCTUnwrap(sensor.readChatHeader(img6KHan, paneLeft: pane6KHan))
        XCTAssertEqual(hdr6KHan.label, "家")

        // 5d. Adversarial negative on 5K: separated PRIVATE suffix on the far right (beyond first 1200px tile!) must STILL block!
        let img5KPrivate = try renderWindow(width: 5120, height: 2880, sidebarWidth: 600, darkIconRailWidth: 120, headerHeight: 120) { _, _, h, sideW in
            _ = drawText("ORCHARD ROOM", x: sideW + 46, topFromTop: 42, height: h, size: 32)
            _ = drawText("PRIVATE", x: sideW + 2200, topFromTop: 42, height: h, size: 32)
        }
        let pane5KPriv = sensor.detectPaneLeft(cgImage: img5KPrivate, hasSidebar: true)
        XCTAssertNil(try sensor.readChatHeader(img5KPrivate, paneLeft: pane5KPriv),
                     "5K tiled header OCR must still inspect ink beyond 1200px and reject separated PRIVATE")
    }

    // MARK: - 6. Wide sidebarless detached pop-out chat window

    func testContinuousTitleAtTheOldCropBoundaryHasOneIdentity() throws {
        let (sensor, _) = makeSensor()
        let longName = "Raw Memory Core Engineering Architecture Release Coordination Working Group"
        for (base, suffix) in [
            (longName, " VIP"), (longName, " PRIVATE"), (longName, " (28)"),
            (longName, " International Steering Committee (42)"),
            ("2027年第一季度端侧个人记忆系统架构评审与发布协同核心工作总群推进联席小组", " 隐私")
        ] {
            let image = try renderWindow(width: 3024, height: 1800, sidebarWidth: 560) { _, _, h, pane in
                let width = drawText(base, x: pane + 46, topFromTop: 36, height: h)
                _ = drawText(suffix, x: pane + 46 + width, topFromTop: 36, height: h)
            }
            let left = sensor.detectPaneLeft(cgImage: image, hasSidebar: true)
            let header = try XCTUnwrap(sensor.readChatHeader(image, paneLeft: left))
            let actual = ChatAmbientPolicy.chatTitle(header.label)
            let expected = ChatAmbientPolicy.chatTitle(base + suffix)
            XCTAssertEqual(ChatAmbientPolicy.canonicalSessionID(for: actual.display),
                           ChatAmbientPolicy.canonicalSessionID(for: expected.display), header.label)
            XCTAssertEqual(actual.hasCount, expected.hasCount)
            var restricted = ChatAmbientPolicy(ocrCaptureAllLocalOnly: false)
            restricted.allowSessions = [ChatAmbientPolicy.canonicalSessionID(for: base)]
            restricted.ambientExcludeTitles = [ChatAmbientPolicy.canonicalSessionKey(for: base + suffix)]
            let output = try sensor.processCapturedImage(
                image, bundleIdentifier: "com.tencent.xinWeChat", windowTitle: "微信",
                windowWidth: 1512, window: 380, policy: restricted, force: true
            )
            if case .produced = output { XCTFail("An allowed prefix cannot authorize the excluded room") }
        }
    }

    func testMissingColorGlyphCannotAuthorizeAnotherRoom() throws {
        let (sensor, _) = makeSensor()
        let plain = "端侧研发组"
        let variants = ["🚀 端侧研发组 (8)", "端侧研发组 🎉 (8)", "端侧🚀研发组 (8)", "端侧研发组 🚀",
                        "🚀端侧研发组", "端侧研发组🪴", "⚽ 端侧研发组 (8)", "端侧⚽研发组 (8)",
                        "端侧研发组 ⚽", "端侧研发组💬"]
        for dark in [false, true] {
            for (idx, title) in (variants + [plain + " (8)", plain + " (8) 🔕"]).enumerated() {
                let img = try renderWindow(width: 1800, height: 1400, sidebarWidth: 560, dark: dark) { _, _, h, pane in
                    _ = drawText(title, x: pane + 46, topFromTop: 36, height: h, color: dark ? .white : .black)
                }
                var policy = ChatAmbientPolicy(ocrCaptureAllLocalOnly: false)
                policy.allowSessions = [ChatAmbientPolicy.canonicalSessionID(for: plain)]
                if idx < variants.count {
                    policy.ambientExcludeTitles = [ChatAmbientPolicy.canonicalSessionKey(for: title)]
                }
                let out = try sensor.processCapturedImage(
                    img, bundleIdentifier: "com.tencent.xinWeChat", windowTitle: "微信", windowWidth: 900,
                    window: UInt32(910 + idx), policy: policy, force: true
                )
                if case .produced(let name, _, _) = out {
                    XCTAssertGreaterThanOrEqual(idx, variants.count, "Lost a distinguishing glyph: \(title)")
                    XCTAssertEqual(name, plain)
                } else {
                    XCTAssertLessThan(idx, variants.count, "Valid plain or muted room: \(title)")
                }
            }
        }
    }

    func testTrafficLightsOnDetachedDarkAndLightWindows() throws {
        let (sensor, _) = makeSensor()
        let p = ChatAmbientPolicy(ocrCaptureAllLocalOnly: true)
        for dark in [true, false] {
            for (width, centerY, title) in [(1500, 52, "ORCHARD ROOM (16)"),
                                             (1500, 44, "ORCHARD ROOM (16)"), (1000, 44, "产品组 (12)")] {
                let image = try renderWindow(width: width, height: width == 1000 ? 800 : 1000,
                                             sidebarWidth: 0, dark: dark, sidebarContent: false) { ctx, _, h, _ in
                    for (n, c) in [NSColor.systemRed, .systemYellow, .systemGreen].enumerated() {
                        ctx.setFillColor(c.cgColor)
                        ctx.fillEllipse(in: CGRect(x: 28 + n * 40, y: Int(h) - centerY - 12, width: 24, height: 24))
                    }
                    _ = drawText(title, x: 184, topFromTop: 36, height: h, color: dark ? .white : .black)
                }
                let outcome = try sensor.processCapturedImage(
                    image, bundleIdentifier: "com.tencent.xinWeChat", windowTitle: title,
                    windowWidth: Double(width) / 2, window: 381, policy: p, force: true
                )
                guard case .produced(let label, let events, _) = outcome else {
                    XCTFail("Missed detached chat at \(width) \(centerY) dark \(dark)")
                    continue
                }
                XCTAssertEqual(label, ChatAmbientPolicy.displayTitle(title))
                XCTAssertEqual(events.count, 1)
            }
        }
    }

    func testWideSidebarlessDetachedWindowRecognizesHeaderWithoutSidebarFallback() throws {
        let (sensor, _) = makeSensor()
        let policy = ChatAmbientPolicy(ocrCaptureAllLocalOnly: true)

        // 1500x1000 (750pt >= 680pt) standalone detached chat window with NO sidebar:
        // evaluateFrame passes hasSidebar: true because width >= 680, yet there is no sidebar divider.
        let popout = try renderWindow(
            width: 1500,
            height: 1000,
            sidebarWidth: 0,
            darkIconRailWidth: 0,
            headerHeight: 114,
            sidebarContent: false
        ) { _, _, h, _ in
            _ = drawText("ORCHARD ROOM", x: 52, topFromTop: 40, height: h, size: 32)
        }

        let out = try sensor.processCapturedImage(
            popout,
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "ORCHARD ROOM",
            windowWidth: 750,
            window: 350,
            policy: policy,
            force: true
        )
        guard case .produced(let label, _, _) = out else {
            return XCTFail("Wide sidebarless detached window must detect single-pane layout and read header; got \(out)")
        }
        XCTAssertEqual(label, "ORCHARD ROOM")

        // Negative: stale mismatching windowTitle must still fail closed!
        let staleOut = try sensor.processCapturedImage(
            popout,
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "STALE PREVIOUS CHAT",
            windowWidth: 750,
            window: 351,
            policy: policy,
            force: true
        )
        if case .produced = staleOut {
            XCTFail("Wide detached window with mismatching windowTitle must fail closed")
        }
    }

    // MARK: - 7. Faint / subtle header dividers on taller headers & never reusing earlier title or body

    func testFaintAndTallHeaderDividersKeepTitleWithoutSlicingOrAdoptingBody() throws {
        let (sensor, _) = makeSensor()
        let policy = ChatAmbientPolicy(ocrCaptureAllLocalOnly: true)

        // 7a. Faint 1px light divider (diff = 4: 239 on 243) on 138px header with title at top=74..108
        let faintLight = try renderWindow(
            width: 1800, height: 1400, sidebarWidth: 560,
            headerHeight: 138, headerDividerHeight: 1, headerDividerLuma: 239.0 / 255.0
        ) { _, _, h, sideW in
            _ = drawText("ORCHARD ROOM", x: sideW + 46, topFromTop: 74, height: h, size: 34)
        }
        let lightOut = try sensor.processCapturedImage(
            faintLight,
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "微信",
            windowWidth: 900,
            window: 360,
            policy: policy,
            force: true
        )
        guard case .produced(let lightLabel, _, _) = lightOut else {
            return XCTFail("Faint 1px light header divider must not fall back and slice title; got \(lightOut)")
        }
        XCTAssertEqual(lightLabel, "ORCHARD ROOM")

        // 7b. Faint 1px dark divider (diff = 4: 29 on 25) on 136px header with title at top=74..108
        let faintDark = try renderWindow(
            width: 1800, height: 1400, sidebarWidth: 560, darkIconRailWidth: 0,
            headerHeight: 136, headerDividerHeight: 1, headerDividerLuma: 29.0 / 255.0, dark: true
        ) { _, _, h, sideW in
            _ = drawText("ORCHARD ROOM", x: sideW + 46, topFromTop: 74, height: h, size: 34, color: .white)
        }
        let darkOut = try sensor.processCapturedImage(
            faintDark,
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "微信",
            windowWidth: 900,
            window: 361,
            policy: policy,
            force: true
        )
        guard case .produced(let darkLabel, _, _) = darkOut else {
            return XCTFail("Faint 1px dark header divider must not fall back and slice title; got \(darkOut)")
        }
        XCTAssertEqual(darkLabel, "ORCHARD ROOM")

        // 7c. Subtle background step (diff = 4, no hairline) on 136px header
        let stepOnly = try renderWindow(
            width: 1800, height: 1400, sidebarWidth: 560,
            headerHeight: 136, headerBgLuma: 247.0 / 255.0, headerDividerHeight: 0
        ) { _, _, h, sideW in
            _ = drawText("ORCHARD ROOM", x: sideW + 46, topFromTop: 74, height: h, size: 34)
        }
        let stepOut = try sensor.processCapturedImage(
            stepOnly,
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "微信",
            windowWidth: 900,
            window: 362,
            policy: policy,
            force: true
        )
        guard case .produced(let stepLabel, _, _) = stepOut else {
            return XCTFail("Subtle header-to-canvas luma step must detect header bottom; got \(stepOut)")
        }
        XCTAssertEqual(stepLabel, "ORCHARD ROOM")

        // 7d. Negative: blank header right after a successful frame on the SAME window must return noHeader
        // and NEVER reuse the earlier title or infer "ORCHARD ROOM" from the body!
        let blankAfterSuccess = try renderWindow(
            width: 1800, height: 1400, sidebarWidth: 560, headerHeight: 114,
            bodyText: "ORCHARD ROOM"
        ) { _, _, _, _ in }
        let blankOut = try sensor.processCapturedImage(
            blankAfterSuccess,
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "微信",
            windowWidth: 900,
            window: 360,
            policy: policy,
            force: true
        )
        guard case .noHeader = blankOut else {
            return XCTFail("Blank header must return noHeader and never reuse earlier title or body; got \(blankOut)")
        }
    }

    // MARK: - 8. False empty edge crops & mixed-script Vision 0.30 titles vs unreadable/paused negatives

    func testFalseEmptyAndMixedScriptGroupTitlesRecoverAcrossScalesWhileRejectingNoise() throws {
        let (sensor, _) = makeSensor()
        let policy = ChatAmbientPolicy(ocrCaptureAllLocalOnly: true)

        // 8a. Tight top-edge single-char Han "家" (top=4 and top=16 previously returned [] on raw crop!)
        for (idx, topOffset) in [CGFloat(4), CGFloat(16)].enumerated() {
            let tightTop = try renderWindow(width: 1800, height: 1400, sidebarWidth: 560, headerHeight: 114) { _, _, h, sideW in
                _ = drawText("家", x: sideW + 46, topFromTop: topOffset, height: h, size: 32)
            }
            let out = try sensor.processCapturedImage(
                tightTop,
                bundleIdentifier: "com.tencent.xinWeChat",
                windowTitle: "微信",
                windowWidth: 900,
                window: UInt32(370 + idx),
                policy: policy,
                force: true
            )
            guard case .produced(let label, _, _) = out else {
                return XCTFail("Tight top-edge single-char Han '家' (top=\(topOffset)) must not false-empty; got \(out)")
            }
            XCTAssertEqual(label, "家")
        }

        // 8b. Crisp mixed-script/group titles that Vision quantizes to c=0.30 on raw crop
        let mixedCases: [(rendered: String, expectedDisplay: String)] = [
            ("产品群 (16)", "产品群"),
            ("A-B 讨论群 (9)", "A-B 讨论群"),
            ("v2.0 发布群 (19)", "v2.0 发布群"),
            ("Alex / 研发 (12)", "Alex / 研发"),
        ]
        for (idx, entry) in mixedCases.enumerated() {
            let img = try renderWindow(width: 1800, height: 1400, sidebarWidth: 560, headerHeight: 114) { _, _, h, sideW in
                _ = drawText(entry.rendered, x: sideW + 46, topFromTop: 38, height: h, size: 32)
            }
            let out = try sensor.processCapturedImage(
                img,
                bundleIdentifier: "com.tencent.xinWeChat",
                windowTitle: "微信",
                windowWidth: 900,
                window: UInt32(374 + idx),
                policy: policy,
                force: true
            )
            guard case .produced(let label, let events, _) = out else {
                return XCTFail("Crisp mixed-script group title '\(entry.rendered)' must recover; got \(out)")
            }
            XCTAssertEqual(
                ChatAmbientPolicy.canonicalSessionKey(for: label),
                ChatAmbientPolicy.canonicalSessionKey(for: entry.expectedDisplay),
                "Got unexpected label '\(label)' for '\(entry.rendered)'"
            )
            XCTAssertEqual((events.first?["context"] as? [String: Any])?["is_group"] as? Bool, true)
        }

        // 8c. Smaller gray "(5)" count next to Han title
        let grayCountImg = try renderWindow(width: 1800, height: 1400, sidebarWidth: 560, headerHeight: 114) { _, _, h, sideW in
            let tw = drawText("产品群", x: sideW + 46, topFromTop: 34, height: h, size: 34)
            _ = drawText("(5)", x: sideW + 46 + tw + 18, topFromTop: 44, height: h, size: 22, color: NSColor(calibratedWhite: 0.45, alpha: 1))
        }
        let grayOut = try sensor.processCapturedImage(
            grayCountImg,
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "微信",
            windowWidth: 900,
            window: 380,
            policy: policy,
            force: true
        )
        guard case .produced(let grayLabel, let grayEvents, _) = grayOut else {
            return XCTFail("Han title with smaller gray '(5)' must recover; got \(grayOut)")
        }
        XCTAssertEqual(grayLabel, "产品群")
        XCTAssertEqual((grayEvents.first?["context"] as? [String: Any])?["is_group"] as? Bool, true)

        // 8d. Negatives: faint noise dots, icon-only header, heavily blurred header, and paused sensor must NEVER produce events
        let noiseDots = try renderWindow(width: 1800, height: 1400, sidebarWidth: 560, headerHeight: 114) { ctx, _, h, sideW in
            ctx.setFillColor(gray: 0.85, alpha: 1)
            for i in 0..<8 {
                ctx.fill(CGRect(x: sideW + 50 + CGFloat(i * 14), y: h - 60 + CGFloat((i % 3) * 5), width: 6, height: 6))
            }
        }
        let blurredBase = try renderWindow(width: 1800, height: 1400, sidebarWidth: 560, headerHeight: 114) { _, _, h, sideW in
            _ = drawText("ORCHARD ROOM", x: sideW + 46, topFromTop: 38, height: h, size: 32)
        }
        let heavilyBlurred = try blurImage(blurredBase, radius: 7.0)

        for (idx, badImg) in [noiseDots, heavilyBlurred].enumerated() {
            let out = try sensor.processCapturedImage(
                badImg,
                bundleIdentifier: "com.tencent.xinWeChat",
                windowTitle: "微信",
                windowWidth: 900,
                window: UInt32(390 + idx),
                policy: policy,
                force: true
            )
            if case .produced = out {
                XCTFail("Unreadable/noise header[\(idx)] must never produce events")
            }
        }

        let (pausedSensor, _) = makeSensor(paused: { true })
        let pausedOut = try pausedSensor.processCapturedImage(
            grayCountImg,
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "微信",
            windowWidth: 900,
            window: 395,
            policy: policy,
            force: true
        )
        if case .produced = pausedOut {
            XCTFail("Paused sensor must never capture even with valid header")
        }
    }
}
