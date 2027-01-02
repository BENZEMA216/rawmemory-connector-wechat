import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import WeChatConnectorHelper

/// Focused regressions and paired positive/negative controls for:
/// 1. High issue 3: right-reserve unrecognized ink guard across OCR and pictograph paths
///    (while preserving legitimate SF Symbol / drawn toolbar controls).
/// 2. Low issue 5: OCRImageLayout subtle divider continuity check so detached windows
///    with tall subtle body cards are not sliced while real subtle sidebar dividers hold.
/// 3. Count-only rejection and safe dropped-prefix retry without short-circuiting on "(28)".
final class HeaderReserveTests: XCTestCase {
    private typealias Sensor = NativeWeChatOCRSensor
    private typealias Item = NativeWeChatOCRSensor.ObsItem

    private func makeSensor(known: [(sid: String, name: String)] = []) -> Sensor {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wx-hdr-reserve-\(UUID().uuidString)")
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
        size: CGFloat = 30,
        weight: NSFont.Weight = .medium,
        color: NSColor
    ) -> CGSize {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: size, weight: weight),
            .foregroundColor: color,
        ]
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
    ) {
        let conf = NSImage.SymbolConfiguration(pointSize: side, weight: weight)
            .applying(.init(paletteColors: [color]))
        guard let sym = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(conf) else { return }
        let sh = side * sym.size.height / max(1, sym.size.width)
        sym.draw(in: NSRect(x: x, y: height - centerYFromTop - sh / 2, width: side, height: sh))
    }

    private func renderScene(
        width: Int = 1440,
        height: Int = 860,
        sidebarWidth: Int = 560,
        headerHeight: Int = 114,
        dark: Bool = true,
        sidebarHex: Int? = nil,
        dividerHex: Int? = nil,
        dividerWidth: CGFloat = 2,
        fullWidthHeaderRule: Bool = false,
        drawBody: ((CGContext, CGFloat, CGFloat, CGFloat) -> Void)? = nil,
        drawHeader: (CGContext, CGFloat, CGFloat, CGFloat) -> Void
    ) throws -> CGImage {
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let w = CGFloat(width), h = CGFloat(height), sideW = CGFloat(sidebarWidth)
        let bg = dark ? hexColor(0x1E1E1E) : hexColor(0xF5F5F5)
        let sideBg = sidebarHex.map(hexColor) ?? (dark ? hexColor(0x1B1B1B) : hexColor(0xEFEFEF))
        let div = dividerHex.map(hexColor) ?? (dark ? hexColor(0x2B2B2B) : hexColor(0xD8D8D8))
        let fg = dark ? hexColor(0xE2E2E2) : hexColor(0x1A1A1A)
        let bubble = dark ? hexColor(0x2C2C2C) : hexColor(0xFFFFFF)

        ctx.setFillColor(bg.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        if sidebarWidth > 0 {
            ctx.setFillColor(sideBg.cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: sideW, height: h))
            if dividerWidth > 0 {
                ctx.setFillColor(div.cgColor)
                ctx.fill(CGRect(x: sideW - 1, y: 0, width: dividerWidth, height: h))
            }
        }
        ctx.setFillColor(div.cgColor)
        let ruleX = fullWidthHeaderRule ? CGFloat(0) : sideW
        ctx.fill(CGRect(x: ruleX, y: h - CGFloat(headerHeight), width: w - ruleX, height: max(1, dividerWidth)))
        ctx.fill(CGRect(x: ruleX, y: 180, width: w - ruleX, height: max(1, dividerWidth)))

        if let drawBody {
            drawBody(ctx, w, h, sideW)
        } else {
            ctx.setFillColor(bubble.cgColor)
            ctx.fill(CGRect(x: sideW + 100, y: h - CGFloat(headerHeight) - 180, width: min(560, w - sideW - 140), height: 64))
        }

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        drawHeader(ctx, w, h, sideW)
        drawText("Synthetic verification message body", x: sideW + 120, top: CGFloat(headerHeight) + 132,
                 height: h, size: 28, weight: .regular, color: fg)
        return try XCTUnwrap(ctx.makeImage())
    }

    private func describeOutcome(_ outcome: Sensor.SurfaceCaptureOutcome) -> String {
        switch outcome {
        case .produced(let label, let events, _):
            return "produced(label='\(label)', count=\(events.count))"
        case .held(let miss, _): return "held(\(miss.rawValue))"
        case .alreadyCaptured: return "alreadyCaptured"
        case .noCandidates: return "noCandidates"
        case .noHeader(let miss): return "noHeader(\(miss.rawValue))"
        case .noBody: return "noBody"
        }
    }

    // MARK: - 1. High Issue 3: OCR right-reserve trailing content vs legitimate toolbar

    func testRightReserveBlocksTrailingContentWhilePreservingLegitimateToolbar() throws {
        let sensor = makeSensor()
        let longBase = "2026年端侧个人记忆系统架构评审与产品协同讨论群"
        let longWithCount = "\(longBase) (36)"
        var allowLong = ChatAmbientPolicy(ocrCaptureAllLocalOnly: false)
        allowLong.allowSessions = [ChatAmbientPolicy.canonicalSessionID(for: longWithCount)]

        let longDMStyle = "2026年端侧个人记忆系统架构评审与产品协同总群讨论"
        let shortBase = "端侧架构讨论组"
        var allowShort = ChatAmbientPolicy(ocrCaptureAllLocalOnly: false)
        allowShort.allowSessions = [ChatAmbientPolicy.canonicalSessionID(for: shortBase)]

        for dark in [true, false] {
            let fg = dark ? hexColor(0xE2E2E2) : hexColor(0x1A1A1A)
            let dim = dark ? hexColor(0x9A9A9A) : hexColor(0x707070)

            // 1a. Exact R3-rightEdgePRIVATE repro: long title ending near cropW + 44px gap + PRIVATE past cropW+20
            let imgPriv = try renderScene(width: 1440, height: 860, sidebarWidth: 560, dark: dark) { _, _, h, sideW in
                let sz = self.drawText(longWithCount, x: sideW + 32, top: 36, height: h, size: 30, color: fg)
                self.drawText("PRIVATE", x: sideW + 32 + sz.width + 44, top: 36, height: h, size: 30, color: fg)
            }
            let plPriv = sensor.detectPaneLeft(cgImage: imgPriv, hasSidebar: true)
            let diagPriv = try sensor.diagnoseChatHeader(imgPriv, paneLeft: plPriv)
            XCTAssertNil(diagPriv.header, "R3-rightEdgePRIVATE dark=\(dark) must reject header")
            XCTAssertEqual(diagPriv.miss, .layout, "R3-rightEdgePRIVATE dark=\(dark) must report .layout")
            let routePriv = try sensor.routeCapturedImage(
                imgPriv, surface: .chat, windowTitle: "微信", genericTitle: true,
                paneLeft: plPriv, inputFloor: 0.2, window: 401, policy: allowLong
            )
            if case .noHeader(.layout) = routePriv {
            } else {
                XCTFail("R3-rightEdgePRIVATE dark=\(dark) must fail closed as .noHeader(.layout), got \(describeOutcome(routePriv))")
            }

            // 1b. Exact R3-rightEdgeDetCount repro: long title ending near cropW + 38px gap + detached (36) past cropW+20
            let imgDetCount = try renderScene(width: 1440, height: 860, sidebarWidth: 560, dark: dark) { _, _, h, sideW in
                let sz = self.drawText(longDMStyle, x: sideW + 32, top: 36, height: h, size: 30, color: fg)
                self.drawText("(36)", x: sideW + 32 + sz.width + 38, top: 38, height: h, size: 26, color: fg)
            }
            let plCount = sensor.detectPaneLeft(cgImage: imgDetCount, hasSidebar: true)
            let diagCount = try sensor.diagnoseChatHeader(imgDetCount, paneLeft: plCount)
            XCTAssertNil(diagCount.header, "R3-rightEdgeDetCount dark=\(dark) must not drop trailing (36) in right reserve")
            XCTAssertEqual(diagCount.miss, .layout, "R3-rightEdgeDetCount dark=\(dark) must report .layout")

            // 1c. Shorter prefix (< 0.96 * cropW) with trailing text/count/symbol inside right reserve
            //     (including when followed by a far-right ellipsis button!)
            for (tag, suffix, withEllipsis) in [
                ("short-right-PRIVATE", "PRIVATE", false),
                ("short-right-count", "(36)", false),
                ("short-right-han", "乙", false),
                ("short-right-emoji", "🚀", false),
                ("short-right-before-ellipsis", "私", true),
            ] {
                let img = try renderScene(width: 1440, height: 860, sidebarWidth: 560, dark: dark) { _, winW, h, sideW in
                    self.drawText(shortBase, x: sideW + 32, top: 36, height: h, size: 30, color: fg)
                    // cropW is ~786 in pane (~1352 in window); place suffix at winW - 84 (inside right reserve, before ellipsis at winW - 44)
                    let sx = withEllipsis ? (winW - 86) : (winW - 68)
                    self.drawText(suffix, x: sx, top: 36, height: h, size: 26, color: fg)
                    if withEllipsis {
                        self.drawSFSymbol("ellipsis", x: winW - 40, centerYFromTop: 55, height: h, side: 24, color: dim)
                    }
                }
                let pl = sensor.detectPaneLeft(cgImage: img, hasSidebar: true)
                let diag = try sensor.diagnoseChatHeader(img, paneLeft: pl)
                XCTAssertNil(diag.header, "\(tag) dark=\(dark) must reject trailing ink in right reserve")
                XCTAssertEqual(diag.miss, .layout, "\(tag) dark=\(dark) must report .layout")
                let route = try sensor.routeCapturedImage(
                    img, surface: .chat, windowTitle: "微信", genericTitle: true,
                    paneLeft: pl, inputFloor: 0.2, window: 402, policy: allowShort
                )
                if case .produced = route {
                    XCTFail("\(tag) dark=\(dark) must never authorize allowlisted prefix")
                }
            }

            // 1d. Adjacent truncation "..." starting in right reserve (< 24px after text) must NEVER be mistaken for toolbar ellipsis
            let imgAdjDots = try renderScene(width: 1440, height: 860, sidebarWidth: 560, dark: dark) { _, _, h, sideW in
                let sz = self.drawText(longWithCount, x: sideW + 32, top: 36, height: h, size: 30, color: fg)
                self.drawText("...", x: sideW + 32 + sz.width + 14, top: 36, height: h, size: 30, color: fg)
            }
            let plDots = sensor.detectPaneLeft(cgImage: imgAdjDots, hasSidebar: true)
            let diagDots = try sensor.diagnoseChatHeader(imgAdjDots, paneLeft: plDots)
            XCTAssertNil(diagDots.header, "Adjacent '...' in right reserve dark=\(dark) must not be erased as toolbar ellipsis")

            // 1e. Non-ellipsis 3-character or colored marks in far-right reserve ("ooo", "xxx", "+++", colored 3 dots) must block
            for (badTag, badText, badSize) in [("ooo", "ooo", CGFloat(22)), ("xxx", "xxx", CGFloat(14)), ("+++", "+++", CGFloat(14))] {
                let imgBad = try renderScene(width: 1440, height: 860, sidebarWidth: 560, dark: dark) { _, winW, h, sideW in
                    self.drawText(shortBase, x: sideW + 32, top: 36, height: h, size: 30, color: fg)
                    self.drawText(badText, x: winW - 64, top: 44, height: h, size: badSize, color: dim)
                }
                let plBad = sensor.detectPaneLeft(cgImage: imgBad, hasSidebar: true)
                XCTAssertNil(try sensor.diagnoseChatHeader(imgBad, paneLeft: plBad).header,
                             "Non-ellipsis '\(badTag)' in far-right reserve dark=\(dark) must block")
            }

            let imgColoredDots = try renderScene(width: 1440, height: 860, sidebarWidth: 560, dark: dark) { ctx, winW, h, sideW in
                self.drawText(shortBase, x: sideW + 32, top: 36, height: h, size: 30, color: fg)
                ctx.setFillColor(NSColor.systemRed.cgColor)
                for dx in [0, 12, 24] {
                    ctx.fillEllipse(in: CGRect(x: winW - 64 + CGFloat(dx), y: h - 58, width: 6, height: 6))
                }
            }
            let plColored = sensor.detectPaneLeft(cgImage: imgColoredDots, hasSidebar: true)
            XCTAssertNil(try sensor.diagnoseChatHeader(imgColoredDots, paneLeft: plColored).header,
                         "Colored 3-dot mark in far-right reserve dark=\(dark) must block")

            // 1f. Positive controls: legitimate toolbar (long title + ellipsis, phone+video+ellipsis, subtle dark ellipsis, drawn 3-dot ellipsis)
            let imgLongFit = try renderScene(width: 1440, height: 860, sidebarWidth: 560, dark: dark) { _, winW, h, sideW in
                self.drawText(longWithCount, x: sideW + 32, top: 36, height: h, size: 30, color: fg)
                self.drawSFSymbol("ellipsis", x: winW - 48, centerYFromTop: 55, height: h, side: 24, color: dim)
            }
            let plLongFit = sensor.detectPaneLeft(cgImage: imgLongFit, hasSidebar: true)
            let diagLongFit = try sensor.diagnoseChatHeader(imgLongFit, paneLeft: plLongFit)
            XCTAssertEqual(diagLongFit.header.map { ChatAmbientPolicy.canonicalSessionKey(for: $0.label) },
                           ChatAmbientPolicy.canonicalSessionKey(for: longWithCount),
                           "Long near-edge unclipped title + far-right ellipsis dark=\(dark) must pass; miss=\(diagLongFit.miss?.rawValue ?? "nil")")

            let subtleIcon = dark
                ? NSColor(srgbRed: 0.25, green: 0.25, blue: 0.25, alpha: 1)
                : NSColor(srgbRed: 0.52, green: 0.52, blue: 0.52, alpha: 1)
            for width in [1150, 1440, 2200] {
                let imgToolbar = try renderScene(width: width, height: 860, sidebarWidth: 480, dark: dark) { _, winW, h, sideW in
                    self.drawText("\(shortBase) (28)", x: sideW + 40, top: 34, height: h, size: 32, color: fg)
                    self.drawSFSymbol("ellipsis", x: winW - 68, centerYFromTop: 55, height: h, side: 32, weight: .medium, color: subtleIcon)
                    self.drawSFSymbol("video.fill", x: winW - 138, centerYFromTop: 55, height: h, side: 36, weight: .regular, color: subtleIcon)
                    self.drawSFSymbol("phone", x: winW - 208, centerYFromTop: 55, height: h, side: 36, weight: .regular, color: subtleIcon)
                }
                let plTb = sensor.detectPaneLeft(cgImage: imgToolbar, hasSidebar: true)
                let diagTb = try sensor.diagnoseChatHeader(imgToolbar, paneLeft: plTb)
                XCTAssertEqual(diagTb.header.map { ChatAmbientPolicy.canonicalSessionKey(for: $0.label) },
                               ChatAmbientPolicy.canonicalSessionKey(for: "\(shortBase) (28)"),
                               "Toolbar width=\(width) dark=\(dark) must pass; miss=\(diagTb.miss?.rawValue ?? "nil")")
            }

            let imgDrawnDots = try renderScene(width: 1800, height: 860, sidebarWidth: 560, dark: dark) { ctx, winW, h, sideW in
                self.drawText("\(shortBase) (28)", x: sideW + 44, top: 34, height: h, size: 32, color: fg)
                ctx.setFillColor(dim.cgColor)
                for dx in [0, 12, 24] {
                    ctx.fillEllipse(in: CGRect(x: winW - 70 + CGFloat(dx), y: h - 58, width: 6, height: 6))
                }
            }
            let plDrawn = sensor.detectPaneLeft(cgImage: imgDrawnDots, hasSidebar: true)
            let diagDrawn = try sensor.diagnoseChatHeader(imgDrawnDots, paneLeft: plDrawn)
            XCTAssertEqual(diagDrawn.header.map { ChatAmbientPolicy.canonicalSessionKey(for: $0.label) },
                           ChatAmbientPolicy.canonicalSessionKey(for: "\(shortBase) (28)"),
                           "Drawn 3-dot More button dark=\(dark) must pass; miss=\(diagDrawn.miss?.rawValue ?? "nil")")
        }
    }

    // MARK: - 2. High Issue 3: Pictograph path right-reserve guard vs legitimate toolbar

    private func renderPictographBar(
        label: String,
        dark: Bool,
        compact: Bool,
        suffix: String? = nil,
        suffixOffsetPastCropW: Int = 28,
        toolbar: Bool = false
    ) throws -> CGImage {
        let w = 2400, h = 860, sideW = 600
        let cg = try XCTUnwrap(CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let bgLevel: CGFloat = dark ? 30 : 241
        let divLevel: CGFloat = dark ? 43 : 224
        let fgLevel: CGFloat = dark ? 226 : 28
        let dimLevel: CGFloat = dark ? 144 : 112
        func tone(_ level: CGFloat) -> NSColor {
            NSColor(deviceRed: level / 255, green: level / 255, blue: level / 255, alpha: 1)
        }
        cg.setFillColor(tone(bgLevel).cgColor)
        cg.fill(CGRect(x: 0, y: 0, width: w, height: h))
        cg.setFillColor(tone(divLevel).cgColor)
        cg.fill(CGRect(x: sideW, y: h - 136, width: w - sideW, height: 2))
        cg.fill(CGRect(x: sideW, y: 0, width: 1, height: h))

        let line = NSAttributedString(string: label, attributes: [
            .font: NSFont.systemFont(ofSize: 19, weight: .semibold),
            .foregroundColor: tone(fgLevel),
        ])
        let cutoff = 632 + Int(ceil(line.size().width * 2)) + 20
        let finalW = compact ? (cutoff + 88) : w
        let finalPaneW = finalW - sideW
        let rightReserve = Int(min(Double(finalPaneW) * 0.24, max(88.0, Double(finalPaneW) * 0.10)))
        let cropW = finalPaneW - rightReserve

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: false)

        cg.saveGState()
        cg.scaleBy(x: 2, y: 2)
        let base = CGFloat(h - 94) / 2
        line.draw(at: NSPoint(x: 632 / 2, y: base))
        if let suffix {
            let sx = sideW + cropW + suffixOffsetPastCropW
            (suffix as NSString).draw(
                at: NSPoint(x: CGFloat(sx) / 2, y: base),
                withAttributes: line.attributes(at: 0, effectiveRange: nil)
            )
        }
        cg.restoreGState()

        if toolbar {
            let iconColor = tone(dimLevel)
            drawSFSymbol("ellipsis", x: CGFloat(finalW - 68), centerYFromTop: 66, height: CGFloat(h), side: 32, color: iconColor)
            drawSFSymbol("video", x: CGFloat(finalW - 138), centerYFromTop: 66, height: CGFloat(h), side: 36, color: iconColor)
            drawSFSymbol("phone", x: CGFloat(finalW - 208), centerYFromTop: 66, height: CGFloat(h), side: 36, color: iconColor)
        }

        let full = try XCTUnwrap(cg.makeImage())
        guard compact else { return full }
        return try XCTUnwrap(full.cropping(to: CGRect(x: 0, y: 0, width: finalW, height: h)))
    }

    func testPictographPathBlocksRightReserveContentWhilePreservingToolbar() throws {
        let room = "🌻手工小组"
        let label = "\(room) (38)"
        let sid = ChatAmbientPolicy.canonicalSessionID(for: room)
        let policy = ChatAmbientPolicy(allowSessions: [room], ocrCaptureAllLocalOnly: true)
        let sensor = makeSensor(known: [(sid, room)])

        for dark in [true, false] {
            // 2a. Wide pictograph header (cropped.width - ink.maxX > 64!) with trailing suffix inside right reserve
            //     Previously bypassed hasPaneInkPastRightEdge completely!
            for suffix in ["PRIVATE", "乙", "🚀"] {
                let wideSuffix = try renderPictographBar(
                    label: label, dark: dark, compact: false, suffix: suffix, suffixOffsetPastCropW: 32
                )
                let diag = try sensor.diagnoseChatHeader(wideSuffix, paneLeft: 600.0 / Double(wideSuffix.width), policy: policy)
                XCTAssertNil(diag.header, "Wide pictograph with '\(suffix)' in right reserve dark=\(dark) must reject")
                XCTAssertEqual(diag.miss, .symbol, "Wide pictograph with '\(suffix)' in right reserve dark=\(dark) must report .symbol")
            }

            // 2b. Compact pictograph header with suffix starting past cropW+20 (previously missed by 20px window)
            let compactPast20 = try renderPictographBar(
                label: label, dark: dark, compact: true, suffix: "PRIVATE", suffixOffsetPastCropW: 28
            )
            let diagCompact = try sensor.diagnoseChatHeader(
                compactPast20, paneLeft: 600.0 / Double(compactPast20.width), policy: policy
            )
            XCTAssertNil(diagCompact.header, "Compact pictograph with suffix past cropW+20 dark=\(dark) must reject")
            XCTAssertEqual(diagCompact.miss, .symbol)

            // 2c. Positive control: known pictograph room with legitimate phone + video + ellipsis toolbar MUST succeed
            let withToolbar = try renderPictographBar(label: label, dark: dark, compact: false, toolbar: true)
            let diagOk = try sensor.diagnoseChatHeader(
                withToolbar, paneLeft: 600.0 / Double(withToolbar.width), policy: policy
            )
            XCTAssertEqual(diagOk.header?.label, label,
                           "Pictograph header with legitimate toolbar dark=\(dark) must recover; miss=\(diagOk.miss?.rawValue ?? "nil")")
            XCTAssertEqual(diagOk.header?.evidence, .pictograph)
        }
    }

    // MARK: - 3. Low Issue 5: Detached window subtle body card vs real subtle sidebar divider

    func testDetachedWindowSubtleBodyCardDoesNotSliceHeaderWhileRealSubtleDividerHolds() throws {
        let sensor = makeSensor()
        let title = "端侧架构讨论组 (16)"

        for dark in [true, false] {
            let fg = dark ? hexColor(0xE2E2E2) : hexColor(0x1A1A1A)
            let card = dark ? hexColor(0x222222) : hexColor(0xF1F1F1) // diff = 4 (triggers subtleHits)

            // 3a. Exact PROBE6 repro: wide detached sidebarless window with tall low-contrast body card
            let detachedCard = try renderScene(
                width: 1500, height: 1000, sidebarWidth: 0, headerHeight: 114,
                dark: dark, dividerWidth: 2, fullWidthHeaderRule: true,
                drawBody: { ctx, _, _, _ in
                    ctx.setFillColor(card.cgColor)
                    ctx.fill(CGRect(x: 280, y: 220, width: 620, height: 640))
                },
                drawHeader: { _, _, h, _ in
                    self.drawText(title, x: 52, top: 36, height: h, size: 32, color: fg)
                }
            )
            let plDetached = sensor.detectPaneLeft(cgImage: detachedCard, hasSidebar: true)
            XCTAssertLessThanOrEqual(plDetached, 0.03,
                                     "Detached window with tall subtle body card dark=\(dark) must stay single-pane; got \(plDetached)")
            let diagDetached = try sensor.diagnoseChatHeader(detachedCard, paneLeft: plDetached)
            XCTAssertEqual(diagDetached.header.map { ChatAmbientPolicy.canonicalSessionKey(for: $0.label) },
                           ChatAmbientPolicy.canonicalSessionKey(for: title),
                           "Detached window with tall subtle body card dark=\(dark) must read full title; miss=\(diagDetached.miss?.rawValue ?? "nil")")

            // Negative control: stale mismatching windowTitle on detached window with subtle card stays blocked
            let staleOut = try sensor.processCapturedImage(
                detachedCard, bundleIdentifier: "com.tencent.xinWeChat", windowTitle: "STALE OTHER CHAT",
                windowWidth: 750, window: 410, policy: ChatAmbientPolicy(ocrCaptureAllLocalOnly: true), force: true
            )
            if case .produced = staleOut {
                XCTFail("Detached window with mismatching windowTitle must still fail closed")
            }

            // 3b. Positive control: real main window with subtle 1px divider AND a tall subtle body card
            //     must still locate the true sidebar divider (never shadowed by body card)
            let subtleMain = try renderScene(
                width: 1800, height: 1200, sidebarWidth: 500, headerHeight: 114,
                dark: dark,
                sidebarHex: dark ? 0x1E1E1E : 0xF5F5F5,
                dividerHex: dark ? 0x222222 : 0xF1F1F1,
                dividerWidth: 1,
                fullWidthHeaderRule: true,
                drawBody: { ctx, _, _, sideW in
                    ctx.setFillColor(card.cgColor)
                    ctx.fill(CGRect(x: sideW + 180, y: 240, width: 520, height: 740))
                },
                drawHeader: { _, _, h, sideW in
                    self.drawText(title, x: sideW + 44, top: 36, height: h, size: 32, color: fg)
                }
            )
            let plMain = sensor.detectPaneLeft(cgImage: subtleMain, hasSidebar: true)
            let expectedRatio = 500.0 / 1800.0
            XCTAssertTrue(abs(plMain - expectedRatio) <= 0.012,
                          "Real subtle 1px sidebar divider + body card dark=\(dark) expected ~\(expectedRatio), got \(plMain)")
            let diagMain = try sensor.diagnoseChatHeader(subtleMain, paneLeft: plMain)
            XCTAssertEqual(diagMain.header.map { ChatAmbientPolicy.canonicalSessionKey(for: $0.label) },
                           ChatAmbientPolicy.canonicalSessionKey(for: title),
                           "Real subtle 1px sidebar divider + body card dark=\(dark) must read title")
        }
    }

    // MARK: - 4. Count-only rejection and safe dropped-prefix retry

    func testCountOnlyHeadersRejectCleanlyAndLegitimateNumberedTitlesStayAccepted() throws {
        let sensor = makeSensor()
        let policy = ChatAmbientPolicy(ocrCaptureAllLocalOnly: true)

        // 4a. Deterministic leftHeaderGroup must return nil for standalone & double counts
        let countOnlyCases: [(String, [Item])] = [
            ("ascii-count", [Item(text: "(28)", x: 0.05, y: 0.92, w: 0.05, h: 0.03, confidence: 0.95, isGreen: false)]),
            ("fullwidth-count", [Item(text: "（16）", x: 0.05, y: 0.92, w: 0.05, h: 0.03, confidence: 0.95, isGreen: false)]),
            ("double-count-single-box", [Item(text: "(123) (16)", x: 0.05, y: 0.92, w: 0.12, h: 0.03, confidence: 0.95, isGreen: false)]),
            ("double-count-two-boxes", [
                Item(text: "(123)", x: 0.05, y: 0.92, w: 0.06, h: 0.03, confidence: 0.95, isGreen: false),
                Item(text: "(16)", x: 0.12, y: 0.92, w: 0.05, h: 0.03, confidence: 0.95, isGreen: false),
            ]),
        ]
        for (tag, obs) in countOnlyCases {
            XCTAssertNil(
                Sensor.leftHeaderGroup(from: obs, paneLeft: 0, paneWidth: 1, maxStartRelX: 0.30),
                "leftHeaderGroup must return nil for \(tag)"
            )
        }

        // Positive deterministic counterpart: real room with parenthesized year + count stays accepted
        XCTAssertEqual(
            Sensor.leftHeaderGroup(
                from: [Item(text: "发布会议 (2026) (16)", x: 0.05, y: 0.92, w: 0.22, h: 0.03, confidence: 0.95, isGreen: false)],
                paneLeft: 0, paneWidth: 1, maxStartRelX: 0.30
            ),
            "发布会议 (2026) (16)"
        )

        // 4b. Real Vision CGImage: standalone "(28)", "（16）", "(123) (16)" must return .layout (never " (28)" -> .noBody or SHA1(""))
        for dark in [true, false] {
            let fg = dark ? hexColor(0xE2E2E2) : hexColor(0x1A1A1A)
            for label in ["(28)", "（16）", "(123) (16)"] {
                let img = try renderScene(width: 1440, height: 860, sidebarWidth: 560, dark: dark) { _, _, h, sideW in
                    self.drawText(label, x: sideW + 44, top: 36, height: h, size: 30, color: fg)
                }
                let pl = sensor.detectPaneLeft(cgImage: img, hasSidebar: true)
                let diag = try sensor.diagnoseChatHeader(img, paneLeft: pl)
                XCTAssertNil(diag.header, "Count-only '\(label)' dark=\(dark) must reject header; got '\(diag.header?.label ?? "nil")'")
                XCTAssertEqual(diag.miss, .layout, "Count-only '\(label)' dark=\(dark) must report .layout")
                let route = try sensor.routeCapturedImage(
                    img, surface: .chat, windowTitle: "微信", genericTitle: true,
                    paneLeft: pl, inputFloor: 0.2, window: 420, policy: policy
                )
                if case .noHeader(.layout) = route {
                } else {
                    XCTFail("Count-only '\(label)' dark=\(dark) must route to .noHeader(.layout), got \(describeOutcome(route))")
                }
            }

            // 4c. Positive Vision CGImage: wide dark/light windows with dim leading title + brighter (28) at x <= 0.30
            //     Must recover full title + count (never short-circuiting to " (28)").
            let dimLeading = dark ? hexColor(0x363636) : hexColor(0xDCDCDC)
            let imgDimLead = try renderScene(width: 2400, height: 860, sidebarWidth: 560, dark: dark) { _, _, h, sideW in
                let sz = self.drawText("端侧架构研发群", x: sideW + 44, top: 36, height: h, size: 30, color: dimLeading)
                self.drawText("(28)", x: sideW + 44 + sz.width + 24, top: 38, height: h, size: 28, color: fg)
            }
            let plDim = sensor.detectPaneLeft(cgImage: imgDimLead, hasSidebar: true)
            let diagDim = try sensor.diagnoseChatHeader(imgDimLead, paneLeft: plDim)
            XCTAssertEqual(diagDim.header.map { ChatAmbientPolicy.canonicalSessionKey(for: $0.label) },
                           ChatAmbientPolicy.canonicalSessionKey(for: "端侧架构研发群 (28)"),
                           "Dim leading title + bright (28) dark=\(dark) must recover full title")

            // 4d. Positive Vision CGImage: legitimate numbered title "发布会议 (2026) (16)" stays recognized
            let imgNumbered = try renderScene(width: 1440, height: 860, sidebarWidth: 560, dark: dark) { _, _, h, sideW in
                self.drawText("发布会议 (2026) (16)", x: sideW + 44, top: 36, height: h, size: 30, color: fg)
            }
            let plNum = sensor.detectPaneLeft(cgImage: imgNumbered, hasSidebar: true)
            let diagNum = try sensor.diagnoseChatHeader(imgNumbered, paneLeft: plNum)
            XCTAssertEqual(diagNum.header.map { ChatAmbientPolicy.canonicalSessionKey(for: $0.label) },
                           ChatAmbientPolicy.canonicalSessionKey(for: "发布会议 (2026) (16)"),
                           "Legitimate numbered title dark=\(dark) must stay accepted")
        }
    }

    func testWidePaneWithAdjacentDimCountAndMute() throws {
        let reader = makeSensor()
        let title = "端侧架构研发群"
        for gap in [CGFloat(16), 36] {
            let scene = try renderScene(width: 2200, height: 860, sidebarWidth: 560) { _, w, h, s in
                let size = self.drawText(title, x: s + 44, top: 36, height: h, color: self.hexColor(0xE2E2E2))
                let end = s + 44 + size.width + gap
                let count = self.drawText("(28)", x: end, top: 40, height: h, size: 24, color: self.hexColor(0x787878))
                let muted = self.hexColor(0x9A9A9A)
                self.drawSFSymbol("bell.slash", x: end + count.width + 12, centerYFromTop: 55, height: h, side: 26, color: muted)
                for (icon, offset) in [("ellipsis", 64), ("video", 134), ("phone", 204)] {
                    self.drawSFSymbol(icon, x: w - CGFloat(offset), centerYFromTop: 55, height: h, side: 28, color: muted)
                }
            }
            let pane = reader.detectPaneLeft(cgImage: scene, hasSidebar: true)
            let result = try reader.diagnoseChatHeader(scene, paneLeft: pane)
            let name = try XCTUnwrap(result.header?.label, "gap \(gap), \(String(describing: result.miss))")
            XCTAssertEqual(ChatAmbientPolicy.displayTitle(name), title)
            XCTAssertTrue(name.hasSuffix("(28)"))
        }
    }

    func testDimPunctuationDoesNotMatchPlainTitle() throws {
        let sensor = makeSensor()
        let title = "端侧架构讨论组"
        let policy = ChatAmbientPolicy(allowSessions: [ChatAmbientPolicy.canonicalSessionID(for: title)],
                                       defaultAllowedTier: "shareable")
        for dark in [true, false] {
            for mark in ["'", ",", ".", ""] {
                for count in [false, true] {
                    let scene = try renderScene(width: 1800, height: 860, sidebarWidth: 560, dark: dark) { _, _, h, left in
                        let fg = self.hexColor(dark ? 0xE2E2E2 : 0x1A1A1A)
                        let size = self.drawText(title, x: left + 44, top: 36, height: h, size: 32, color: fg)
                        let x = left + 44 + size.width + 2
                        let suffix = self.drawText(mark, x: x, top: 39, height: h, size: 26,
                                                   color: self.hexColor(dark ? 0x787878 : 0x909090))
                        if count {
                            self.drawText("(16)", x: x + suffix.width + 12, top: 36, height: h, size: 32, color: fg)
                        }
                    }
                    let pane = sensor.detectPaneLeft(cgImage: scene, hasSidebar: true)
                    let header = try sensor.readChatHeader(scene, paneLeft: pane)
                    let id = "dark \(dark), mark \(mark), count \(count)"
                    if mark.isEmpty {
                        XCTAssertEqual(header.map { ChatAmbientPolicy.displayTitle($0.label) }, title, id)
                    } else {
                        if let header {
                            XCTAssertNotEqual(ChatAmbientPolicy.canonicalSessionKey(for: header.label),
                                              ChatAmbientPolicy.canonicalSessionKey(for: title), id)
                        }
                        XCTAssertNil(try sensor.recognizeChat(scene, paneLeft: pane, inputFloor: 0.2, window: 70,
                                                             windowTitle: nil, policy: policy)?.0, id)
                    }
                }
            }
        }
    }
}
