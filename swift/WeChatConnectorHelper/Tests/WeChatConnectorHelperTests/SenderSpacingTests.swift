import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import WeChatConnectorHelper

/// Independent synthetic-only XCTest suite for scaled Han+number sender spacing stability.
/// Uses wholly fictional names, offscreen CGImage renders (system 24pt at 2x = 48 physical px Han
/// resampled across 0.5/0.75/0.90/1.0/1.10/1.25 plus 1x native), neutral dark and light canvases,
/// real Apple Vision end-to-end checks, and deterministic space-mutation + negative-control matrices.
final class SenderSpacingTests: XCTestCase {
    private typealias Sensor = NativeWeChatOCRSensor
    private typealias Event = [String: Any]

    private let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("sender-spacing-" + UUID().uuidString)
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
        let sidebar, divider, canvas, headerBg, peerBubble: RGB
        let headerText, peerText, labelText: NSColor

        static let darkNeutral = Theme(
            name: "dark",
            sidebar: .hex(28, 28, 28),
            divider: .hex(44, 44, 44),
            canvas: .hex(26, 26, 26),
            headerBg: .hex(26, 26, 26),
            peerBubble: .hex(44, 44, 44),
            headerText: .white,
            peerText: NSColor(calibratedWhite: 0.92, alpha: 1.0),
            labelText: NSColor(calibratedWhite: 0.42, alpha: 1.0)
        )

        static let lightNeutral = Theme(
            name: "light",
            sidebar: .hex(247, 247, 247),
            divider: .hex(229, 229, 229),
            canvas: .hex(243, 243, 243),
            headerBg: .hex(243, 243, 243),
            peerBubble: .hex(255, 255, 255),
            headerText: .black,
            peerText: .black,
            labelText: NSColor(calibratedWhite: 0.64, alpha: 1.0)
        )
    }

    /// Resample an offscreen CGImage by an arbitrary display/capture raster scale.
    private func scaleRaster(_ image: CGImage, by factor: CGFloat) throws -> CGImage {
        if abs(factor - 1.0) < 0.0001 { return image }
        let outW = max(16, Int(round(CGFloat(image.width) * factor)))
        let outH = max(16, Int(round(CGFloat(image.height) * factor)))
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: outW, height: outH, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: outW, height: outH))
        return try XCTUnwrap(ctx.makeImage())
    }

    /// Render a single standalone label at native system 24pt in a 2x (48px Han) or 1x (24px Han) backing buffer,
    /// optionally resampled by `rasterScale`, returning the RGBABuffer and normalized Vision-space box.
    private func renderLabelCrop(
        text: String,
        theme: Theme,
        backingScale: CGFloat = 2.0,
        pointSize: CGFloat = 24.0,
        rasterScale: CGFloat = 1.0,
        weight: NSFont.Weight = .regular,
        fontOverride: NSFont? = nil
    ) throws -> (rgba: Sensor.RGBABuffer, box: CGRect) {
        let font = fontOverride ?? NSFont.systemFont(ofSize: pointSize, weight: weight)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: theme.labelText]
        let ptSize = (text as NSString).size(withAttributes: attrs)
        let padPt: CGFloat = 48
        let logicalW = max(260, ceil(ptSize.width) + padPt * 2)
        let logicalH = max(120, ceil(ptSize.height) + padPt * 2)
        let pixW = Int(round(logicalW * backingScale))
        let pixH = Int(round(logicalH * backingScale))

        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: pixW, height: pixH, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(red: theme.canvas.r, green: theme.canvas.g, blue: theme.canvas.b, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: pixW, height: pixH))
        ctx.saveGState()
        ctx.scaleBy(x: backingScale, y: backingScale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        let drawX = padPt
        let drawY = padPt
        (text as NSString).draw(at: NSPoint(x: drawX, y: drawY), withAttributes: attrs)
        NSGraphicsContext.restoreGraphicsState()
        ctx.restoreGState()

        let baseImage = try XCTUnwrap(ctx.makeImage())
        let finalImage = try scaleRaster(baseImage, by: rasterScale)
        let rgba = try XCTUnwrap(Sensor.RGBABuffer(cgImage: finalImage))
        // Normalized Vision coordinates (origin bottom-left).
        let box = CGRect(
            x: Double(drawX / logicalW),
            y: Double(drawY / logicalH),
            width: Double(ptSize.width / logicalW),
            height: Double(ptSize.height / logicalH)
        )
        return (rgba, box)
    }

    /// Render a synthetic group chat window at native 2x (system 24pt labels = 48 physical px Han),
    /// where every row has a distinct avatar, nickname, and message bubble, then scale the whole raster.
    private func renderGroupChatWindow(
        names: [String],
        theme: Theme,
        backingScale: CGFloat = 2.0,
        labelPointSize: CGFloat = 24.0,
        rasterScale: CGFloat = 1.0,
        title: String = "星海夜谈 (16)"
    ) throws -> CGImage {
        let logicalW: CGFloat = 1400
        let logicalH: CGFloat = 1080
        let sideW: CGFloat = 350
        let headerH: CGFloat = 73
        let composerH: CGFloat = 180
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
        ctx.fill(CGRect(x: 0, y: 0, width: 64, height: logicalH))
        ctx.setFillColor(red: theme.divider.r, green: theme.divider.g, blue: theme.divider.b, alpha: 1)
        ctx.fill(CGRect(x: sideW - 1, y: 0, width: 2, height: logicalH))

        let rowPitch: CGFloat = 152
        let bubbleW: CGFloat = 390
        let bubbleH: CGFloat = 46

        ctx.saveGState()
        ctx.clip(to: CGRect(x: sideW, y: composerH, width: logicalW - sideW, height: logicalH - headerH - composerH))
        for (i, _) in names.enumerated() {
            let labelTop = 98 + CGFloat(i) * rowPitch
            let bubbleTop = labelTop + labelPointSize + 12
            let bx = sideW + 92
            let by = logicalH - bubbleTop - bubbleH
            ctx.setFillColor(red: theme.peerBubble.r, green: theme.peerBubble.g, blue: theme.peerBubble.b, alpha: 1)
            let path = CGPath(roundedRect: CGRect(x: bx, y: by, width: bubbleW, height: bubbleH),
                              cornerWidth: 8, cornerHeight: 8, transform: nil)
            ctx.addPath(path)
            ctx.fillPath()

            let ax = sideW + 26
            let ay = logicalH - labelTop - 50
            let c1 = RGB.hex(64 + i * 23, 112 + (i % 3) * 18, 188 - i * 19)
            let c2 = RGB.hex(222 - i * 14, 178 + (i % 2) * 20, 74 + i * 16)
            ctx.setFillColor(red: c1.r, green: c1.g, blue: c1.b, alpha: 1)
            ctx.fill(CGRect(x: ax, y: ay, width: 50, height: 50))
            ctx.setFillColor(red: c2.r, green: c2.g, blue: c2.b, alpha: 1)
            ctx.fill(CGRect(x: ax, y: ay, width: 25, height: 25))
            ctx.fill(CGRect(x: ax + 25, y: ay + 25, width: 25, height: 25))
        }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        for (i, name) in names.enumerated() {
            let labelTop = 98 + CGFloat(i) * rowPitch
            let bubbleTop = labelTop + labelPointSize + 12
            (name as NSString).draw(
                at: NSPoint(x: sideW + 92, y: logicalH - labelTop - labelPointSize - 4),
                withAttributes: [.font: NSFont.systemFont(ofSize: labelPointSize), .foregroundColor: theme.labelText]
            )
            ("第\(i + 1)条测试消息请查收" as NSString).draw(
                at: NSPoint(x: sideW + 92 + 14, y: logicalH - bubbleTop - bubbleH + 10),
                withAttributes: [.font: NSFont.systemFont(ofSize: 21), .foregroundColor: theme.peerText]
            )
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
            at: NSPoint(x: sideW + 26, y: logicalH - 48),
            withAttributes: [.font: NSFont.systemFont(ofSize: 22, weight: .medium), .foregroundColor: theme.headerText]
        )
        let baseImage = try XCTUnwrap(ctx.makeImage())
        return try scaleRaster(baseImage, by: rasterScale)
    }

    /// End-to-end Apple Vision across raster scales (0.5 / 0.75 / 0.90 / 1.0 / 1.10 / 1.25 + 1x native)
    ///    on both dark and light neutral canvases for long grey Han+number nicknames and paired controls.
    func testRealVisionScaledRendersPreserveStableActorsAndSourceIDs() throws {
        let names = [
            "海风一 星空 4月9日",
            "远山一 暮色 2月5日",
            "海风一星空4月9日",
            "寒枝林 东篱 2月5日",
            "A 青禾 3月8日",
        ]
        let configs: [(label: String, backing: CGFloat, scale: CGFloat)] = [
            ("1x", 1.0, 1.0),
            ("2x*0.50", 2.0, 0.50),
            ("2x*0.75", 2.0, 0.75),
            ("2x*0.90", 2.0, 0.90),
            ("2x*1.00", 2.0, 1.00),
            ("2x*1.10", 2.0, 1.10),
            ("2x*1.25", 2.0, 1.25),
        ]

        var totalSlots = 0
        var correctSlots = 0
        var unresolvedSlots = 0
        var falseChanges = 0

        var baselineSourceIDs: [String]?
        for (tIdx, theme) in [Theme.darkNeutral, Theme.lightNeutral].enumerated() {
            for (cIdx, cfg) in configs.enumerated() {
                let img = try renderGroupChatWindow(
                    names: names, theme: theme,
                    backingScale: cfg.backing, labelPointSize: 24.0, rasterScale: cfg.scale
                )
                let pane = sensor.detectPaneLeft(cgImage: img, hasSidebar: true)
                let floor = sensor.inputBoundary(cgImage: img, paneLeft: pane)
                let chat = try XCTUnwrap(sensor.recognizeChat(
                    img, paneLeft: pane, inputFloor: floor,
                    window: UInt32(5100 + tIdx * 20 + cIdx), windowTitle: nil, policy: policy
                ))
                let actors = chat.1.map { $0["actor"] as? String ?? "?" }
                let sourceIDs = try chat.1.map { event -> String in
                    let origin = try XCTUnwrap(event["provenance"] as? Event)
                    let id = try XCTUnwrap(origin["source_id"] as? String)
                    XCTAssertFalse(id.isEmpty)
                    return id
                }
                XCTAssertEqual(Set(sourceIDs).count, names.count)
                XCTAssertEqual(actors.count, names.count, "theme=\(theme.name) cfg=\(cfg.label)")
                for (expected, got) in zip(names, actors) {
                    totalSlots += 1
                    if got == expected {
                        correctSlots += 1
                    } else if got.filter({ $0 != " " }) == expected.filter({ $0 != " " }) {
                        unresolvedSlots += 1
                    } else {
                        falseChanges += 1
                    }
                }
                if let ref = baselineSourceIDs {
                    XCTAssertEqual(sourceIDs, ref, "source_id drifted across scales: theme=\(theme.name) cfg=\(cfg.label) actors=\(actors)")
                } else {
                    baselineSourceIDs = sourceIDs
                }
                XCTAssertEqual(actors, names, "theme=\(theme.name) cfg=\(cfg.label)")
            }
        }
        XCTAssertEqual(totalSlots, 70)
        XCTAssertEqual(correctSlots, totalSlots)
        XCTAssertEqual(unresolvedSlots + falseChanges, 0)
    }

    /// Deterministic observations with inserted, missing, or shifted spaces against identical pixel data
    ///    across 1x and 2x*(0.5/0.75/0.90/1.0/1.10/1.25) on neutral dark and light canvases.
    func testDeterministicSpaceMutationsResolveCorrectlyAcrossScales() throws {
        struct Case {
            let printed: String
            let mutated: [String]
        }
        let positiveCases: [Case] = [
            Case(printed: "海风一 星空 4月9日", mutated: [
                "海风一星空4月9日",
                "海风一星空 4月9日",
                "海风一 星空4月9日",
                "海风一 星空 4月 9日",
                "海风 一 星空 4月9日",
            ]),
            Case(printed: "远山一 暮色 2月5日", mutated: [
                "远山一暮色2月5日",
                "远山一暮色 2月5日",
                "远山一 暮色2月5日",
                "远山一 暮色 2 月5日",
            ]),
            Case(printed: "海风一星空4月9日", mutated: [
                "海风一 星空 4月9日",
                "海风一星空 4月9日",
                "海风一 星空4月9日",
            ]),
            Case(printed: "寒枝林 东篱 2月5日", mutated: [
                "寒枝林东篱2月5日",
                "寒枝林东篱 2月5日",
                "寒枝林 东篱2月5日",
                "寒枝 林 东篱 2月5日",
            ]),
            Case(printed: "寒枝林东篱2月5日", mutated: [
                "寒枝林 东篱 2月5日",
                "寒枝林 东篱2月5日",
                "寒枝林东篱 2月5日",
            ]),
            Case(printed: "海风一 星空4月9日", mutated: [
                "海风一 星空 4月9日",
                "海风一星空 4月9日",
                "海风一星空4月9日",
            ]),
            Case(printed: "A 青禾 3月8日", mutated: [
                "A青禾3月8日",
                "A青禾 3月8日",
                "A 青禾3月8日",
            ]),
            Case(printed: "A青禾3月8日", mutated: [
                "A 青禾 3月8日",
                "A 青禾3月8日",
                "A青禾 3月8日",
            ]),
            Case(printed: "新 8", mutated: ["新8"]),
            Case(printed: "新8", mutated: ["新 8"]),
            Case(printed: "白岩 2", mutated: ["白岩2"]),
            Case(printed: "白岩2", mutated: ["白岩 2"]),
        ]
        let configs: [(label: String, backing: CGFloat, scale: CGFloat)] = [
            ("1x", 1.0, 1.0),
            ("2x*0.50", 2.0, 0.50),
            ("2x*0.75", 2.0, 0.75),
            ("2x*0.90", 2.0, 0.90),
            ("2x*1.00", 2.0, 1.00),
            ("2x*1.10", 2.0, 1.10),
            ("2x*1.25", 2.0, 1.25),
        ]

        var totalMutated = 0
        var resolvedCorrect = 0
        var unresolved = 0
        var falseChanges = 0
        var identityChecked = 0
        var identityFalseChanges = 0

        for theme in [Theme.darkNeutral, Theme.lightNeutral] {
            for cfg in configs {
                for c in positiveCases {
                    let (rgba, box) = try renderLabelCrop(
                        text: c.printed, theme: theme,
                        backingScale: cfg.backing, pointSize: 24.0, rasterScale: cfg.scale
                    )
                    // Identity check: observing the already-printed exact spelling must NEVER change.
                    var idChecker = Sensor.ChatLineSpelling()
                    let idOut = idChecker.confirmNickname(c.printed, at: box, in: rgba)
                    identityChecked += 1
                    if idOut != c.printed {
                        identityFalseChanges += 1
                    }
                    XCTAssertEqual(idOut, c.printed, "Identity false change: printed='\(c.printed)' got='\(idOut)' theme=\(theme.name) cfg=\(cfg.label)")

                    // Mutation checks: wrong spacing must recover printed or stay observed (never invent a third wrong form).
                    for obs in c.mutated {
                        var checker = Sensor.ChatLineSpelling()
                        let out = checker.confirmNickname(obs, at: box, in: rgba)
                        totalMutated += 1
                        if out == c.printed {
                            resolvedCorrect += 1
                        } else if out == obs {
                            unresolved += 1
                        } else {
                            falseChanges += 1
                        }
                        XCTAssertEqual(out, c.printed, "Mutation unresolved/wrong: printed='\(c.printed)' obs='\(obs)' got='\(out)' theme=\(theme.name) cfg=\(cfg.label)")
                    }
                }
            }
        }
        XCTAssertEqual(totalMutated, 448)
        XCTAssertEqual(resolvedCorrect, totalMutated)
        XCTAssertEqual(identityChecked, 168)
        XCTAssertEqual(unresolved + falseChanges + identityFalseChanges, 0)
    }

    func testNarrowCharactersDoNotMoveSpacesInCorrectNames() throws {
        let names = ["旧 0", "旧 2", "野 0", "云中城 飞行 4区3团", "晚星社 行舟1月6日"]
        for weight in [NSFont.Weight.regular, .medium] {
            for scale: CGFloat in [0.5, 0.8, 1, 1.25] {
                var checks = Sensor.ChatLineSpelling()
                for name in names {
                    let (pixels, box) = try renderLabelCrop(
                        text: name, theme: .lightNeutral, backingScale: 1, pointSize: 48,
                        rasterScale: scale, weight: weight)
                    XCTAssertEqual(checks.confirmNickname(name, at: box, in: pixels), name,
                                   "scale=\(scale), weight=\(weight.rawValue)")
                }
            }
        }
    }

    /// Negative controls: unrelated letters, different row pixels, shifted/clipped/invalid boxes,
    ///    non-system font uncertainty, and frame budget exhaustion must NEVER change observed spelling.
    func testNegativeControlsNeverChangeLettersOrInferFromOtherRowsOrUncertainPixels() throws {
        var checked = 0
        var falseChanges = 0

        func assertPreserved(_ observed: String, at box: CGRect, in rgba: Sensor.RGBABuffer, _ reason: String) {
            var checker = Sensor.ChatLineSpelling()
            let out = checker.confirmNickname(observed, at: box, in: rgba)
            checked += 1
            if out != observed { falseChanges += 1 }
            XCTAssertEqual(out, observed, "\(reason): obs='\(observed)' got='\(out)'")
        }

        for theme in [Theme.darkNeutral, Theme.lightNeutral] {
            for scale: CGFloat in [0.50, 0.75, 1.00, 1.25] {
                let (rgbaA, boxA) = try renderLabelCrop(text: "海风一 星空 4月9日", theme: theme, backingScale: 2.0, pointSize: 24.0, rasterScale: scale)
                let (rgbaB, boxB) = try renderLabelCrop(text: "远山一 暮色 2月5日", theme: theme, backingScale: 2.0, pointSize: 24.0, rasterScale: scale)

                // Unrelated letters on exact same pixel box.
                assertPreserved("青霜一星空4月9日", at: boxA, in: rgbaA, "unrelated Han prefix (\(theme.name) \(scale))")
                assertPreserved("海风一星云4月9日", at: boxA, in: rgbaA, "single wrong Han char (\(theme.name) \(scale))")
                assertPreserved("海风一星空4月8日", at: boxA, in: rgbaA, "single wrong digit (\(theme.name) \(scale))")
                // Different row pixels (same character count and spacing shape, completely different name).
                assertPreserved("海风一星空4月9日", at: boxB, in: rgbaB, "different row pixels (\(theme.name) \(scale))")
                assertPreserved("远山一暮色2月5日", at: boxA, in: rgbaA, "swapped row pixels (\(theme.name) \(scale))")
                // Invalid / clipped / shifted boxes.
                assertPreserved("海风一星空4月9日", at: boxA.insetBy(dx: boxA.width * 0.25, dy: 0), in: rgbaA, "horizontally clipped box (\(theme.name) \(scale))")
                assertPreserved("海风一星空4月9日", at: .zero, in: rgbaA, "zero box")
                assertPreserved("海风一星空4月9日", at: .null, in: rgbaA, "null box")
                assertPreserved("海风一星空4月9日", at: .infinite, in: rgbaA, "infinite box")
                // Uncertain non-system monospace font rendering (different glyph metrics).
                if let mono = NSFont(name: "Courier", size: 24.0) {
                    let (rgbaMono, boxMono) = try renderLabelCrop(
                        text: "海风一 星空 4月9日", theme: theme,
                        backingScale: 2.0, pointSize: 24.0, rasterScale: scale, fontOverride: mono
                    )
                    assertPreserved("海风一星空4月9日", at: boxMono, in: rgbaMono, "non-system font uncertain (\(theme.name) \(scale))")
                }
            }
        }

        // Frame budget exhaustion (exact cap of 10 checks per frame preserved).
        let (rgba, box) = try renderLabelCrop(text: "海风一 星空 4月9日", theme: .darkNeutral, backingScale: 2.0, pointSize: 24.0, rasterScale: 0.75)
        var budgeted = Sensor.ChatLineSpelling()
        for _ in 0..<10 {
            _ = budgeted.confirmNickname("海风一星空4月9日", at: box, in: rgba)
        }
        let afterBudget = budgeted.confirmNickname("海风一星空4月9日", at: box, in: rgba)
        checked += 1
        if afterBudget != "海风一星空4月9日" { falseChanges += 1 }
        XCTAssertEqual(afterBudget, "海风一星空4月9日", "Budget exhaustion must preserve observed spelling")
        XCTAssertEqual(checked, 81)
        XCTAssertEqual(falseChanges, 0)
    }
}
