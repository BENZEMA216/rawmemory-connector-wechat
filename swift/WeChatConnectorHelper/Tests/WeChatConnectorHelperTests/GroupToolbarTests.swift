import AppKit
import XCTest
@testable import WeChatConnectorHelper

final class GroupToolbarTests: XCTestCase {
    typealias Sensor = NativeWeChatOCRSensor

    private enum Variation { case normal, withoutChevron, withoutDots, extraInk, clipping, wrongIcon, noButtons, aboveIcon, belowIcon, byRim, noButtonsWithSuffix }

    private func render(_ title: String, dark: Bool, scale: CGFloat = 1,
                        variation: Variation = .normal, sender: String? = nil, faintTop: Bool = false) throws -> CGImage {
        let w = 2112, h = 1024, sidebar = 512
        let ctx = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        func gray(_ level: Int) -> NSColor {
            let luma = CGFloat(level) / 255
            return NSColor(deviceRed: luma, green: luma, blue: luma, alpha: 1)
        }
        let bg = dark ? 31 : 240, direction = dark ? 1 : -1
        let fg = gray(dark ? 228 : 24), buttons = gray(bg + 128 * direction)
        func rect(_ x: Int, _ top: Int, _ width: Int, _ height: Int) -> CGRect {
            CGRect(x: x, y: h - top - height, width: width, height: height)
        }
        ctx.setFillColor(gray(bg).cgColor)
        ctx.fill(rect(0, 0, w, h))
        ctx.setFillColor(gray(bg + 42 * direction).cgColor)
        ctx.fill(rect(0, 0, sidebar, h))
        ctx.setFillColor(gray(bg + 12 * direction).cgColor)
        ctx.fill(rect(sidebar, 134, w - sidebar, 2))
        ctx.setFillColor(gray(bg + 60 * direction).cgColor)
        ctx.fill(rect(0, 0, w, 3))
        ctx.setFillColor(gray(bg + 21 * direction).cgColor)
        ctx.fill(rect(w / 2, 3, w / 2, 5))
        ctx.fill(rect(w - 7, 0, 7, h))
        ctx.fill(rect(w - 16, 0, 11, 11))
        ctx.fill(rect(w - 8, 0, 2, 21))
        ctx.setFillColor(gray(bg).cgColor)
        ctx.fill(rect(w - 1, 21, 1, 1))

        if faintTop {
            ctx.setFillColor(gray(bg + 26 * direction).cgColor)
            ctx.fill(rect(0, 1, w, 7))
            ctx.setFillColor(gray(bg + 9 * direction).cgColor)
            ctx.fill(rect(0, 0, w, 1))
        }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        func text(_ value: String, x: Int, top: Int, size: CGFloat, color: NSColor? = nil) {
            (value as NSString).draw(at: CGPoint(x: CGFloat(x), y: CGFloat(h - top) - size * 1.2), withAttributes: [
                .font: NSFont.systemFont(ofSize: size, weight: .medium), .foregroundColor: color ?? fg])
        }
        text(title, x: variation == .clipping ? sidebar - 9 : sidebar + 36, top: 44, size: 36)
        if let sender {
            ctx.setFillColor(gray(bg + 30 * direction).cgColor)
            ctx.fill(rect(sidebar, 762, w - sidebar, 2))
            ctx.setFillColor(NSColor.blue.cgColor)
            ctx.fill(rect(sidebar + 40, 280, 100, 100))
            ctx.setFillColor(NSColor.yellow.cgColor)
            ctx.fill(rect(sidebar + 48, 293, 34, 48))
            ctx.setFillColor(NSColor.orange.cgColor)
            ctx.fill(rect(sidebar + 90, 326, 42, 38))
            text(sender, x: sidebar + 166, top: 286, size: 48, color: gray(122))
            ctx.setFillColor(gray(dark ? 47 : 255).cgColor)
            ctx.fill(rect(sidebar + 166, 355, 365, 112))
            text("大家明天见", x: sidebar + 192, top: 378, size: 54)
        } else {
            text("Secondary text", x: sidebar + 160, top: 144, size: 36)
        }
        NSGraphicsContext.restoreGraphicsState()
        ctx.setFillColor(fg.cgColor)
        if variation == .noButtonsWithSuffix { ctx.fill(rect(w - 134, 50, 14, 36)) }
        if variation == .byRim { ctx.fill(rect(w - 17, 52, 9, 35)) }
        if variation == .aboveIcon { ctx.fill(rect(w - 182, 10, 11, 6)) }
        if variation == .belowIcon { ctx.fill(rect(w - 145, 116, 10, 10)) }
        if variation != .noButtons && variation != .noButtonsWithSuffix {
            ctx.setFillColor(buttons.cgColor)
            ctx.setStrokeColor(buttons.cgColor)
            ctx.setLineWidth(3)
            ctx.setLineCap(.round)
            func line(_ points: [(Int, Int)]) {
                ctx.beginPath()
                for (i, point) in points.enumerated() {
                    let at = CGPoint(x: w - point.0, y: h - point.1)
                    if i == 0 { ctx.move(to: at) } else { ctx.addLine(to: at) }
                }
                ctx.strokePath()
            }
            ctx.strokeEllipse(in: rect(w - 282, 54, 36, 32))
            if variation != .withoutDots {
                for pos in [273, 265, 257] { ctx.fillEllipse(in: rect(w - pos, 67, 4, 4)) }
            }
            if variation != .withoutChevron { line([(226, 67), (220, 73), (214, 67)]) }
            if variation == .wrongIcon {
                ctx.fill(rect(w - 171, 53, 38, 34))
            } else {
                line([(168, 54), (171, 63), (164, 74), (152, 84), (143, 86), (138, 81),
                      (147, 74), (153, 77), (162, 67), (159, 59), (165, 54), (168, 54)])
                ctx.stroke(rect(w - 151, 54, 13, 9))
                line([(138, 59), (133, 55), (133, 63), (138, 59)])
            }
            for pos in [90, 76, 62] { ctx.fillEllipse(in: rect(w - pos, 66, 8, 8)) }
            if variation == .extraInk { ctx.fill(rect(w - 121, 54, 6, 35)) }
        }
        let image = try XCTUnwrap(ctx.makeImage())
        if scale == 1 { return image }
        let sw = Int(CGFloat(w) * scale), sh = Int(CGFloat(h) * scale)
        let target = try XCTUnwrap(CGContext(data: nil, width: sw, height: sh, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        target.interpolationQuality = .high
        target.draw(image, in: CGRect(x: 0, y: 0, width: sw, height: sh))
        return try XCTUnwrap(target.makeImage())
    }

    private func reader() -> Sensor {
        let engine = EngineManager(dataDir: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                                   baseURL: URL(string: "http://127.0.0.1:1")!)
        return Sensor(engine: engine, isPaused: { false }, onCaptureSummary: { _, _ in })
    }

    /// A faint outer column and a one-column extension at the rounded
    /// corner leave 767 above-threshold pixels in a 9 by 96 pixel band.
    private func softEdge(_ scene: CGImage, dark: Bool, gaps: Range<Int> = 20..<24,
                          broken: Bool = false, extra: Bool = false) throws -> CGImage {
        let w = scene.width, h = scene.height
        let c = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        c.draw(scene, in: CGRect(x: 0, y: 0, width: w, height: h))
        func bar(_ fromRight: Int, _ y: Int, _ width: Int, _ rows: Int, _ contrast: Int) {
            let v = CGFloat(dark ? 31 + contrast : 240 - contrast) / 255
            c.setFillColor(red: v, green: v, blue: v, alpha: 1)
            c.fill(CGRect(x: w - fromRight, y: h - y - rows, width: width, height: rows))
        }
        bar(9, 0, 9, h, 0)
        bar(8, 0, 8, h, 41)
        bar(9, 0, 1, 21, 19)
        bar(1, gaps.lowerBound, 1, gaps.count, 6)
        if broken { bar(5, 59, 1, 4, 0) }
        if extra { bar(17, 48, 9, 43, 41) }
        return try XCTUnwrap(c.makeImage())
    }

    func testSoftOuterEdgeKeepsTheFullHeaderAndSender() throws {
        for dark in [true, false] {
            let input = try render("Atlas Workshop (18)", dark: dark, sender: "Orchid", faintTop: true)
            let image = try softEdge(input, dark: dark)
            let sensor = reader()
            let result = try sensor.diagnoseChatHeader(image, paneLeft: 512.0 / 2112)
            XCTAssertEqual(result.header?.label, "Atlas Workshop (18)", "\(dark) \(String(describing: result.miss))")
            var policy = ChatAmbientPolicy(ocrCaptureAllLocalOnly: true)
            policy.groupRecallEnabled = true
            let (_, capture) = try sensor.evaluateFrame(image, surface: .chat, title: "WeChat",
                width: CGFloat(image.width) / 2, window: 52, policy: policy, force: true)
            guard case .produced(_, let events, _) = capture, let event = events.first else {
                XCTFail("missing chat on soft edge")
                continue
            }
            XCTAssertEqual(events.count, 1)
            XCTAssertEqual((event["context"] as? [String: Any])?["session_name"] as? String, "Atlas Workshop")
            XCTAssertEqual(event["actor"] as? String, "Orchid")
            XCTAssertEqual((event["privacy"] as? [String: Any])?["tier"] as? String, "local_only")
        }
    }

    func testSoftEdgeCannotHideANameSuffixOrValidatePartialControls() throws {
        let sensor = reader()
        for dark in [false, true] {
            for variation in [Variation.withoutChevron, .withoutDots, .extraInk, .clipping, .wrongIcon,
                              .aboveIcon, .belowIcon, .byRim, .noButtonsWithSuffix] {
                let scene = try render("Atlas Workshop", dark: dark, variation: variation, faintTop: true)
                let image = try softEdge(scene, dark: dark)
                XCTAssertNil(try sensor.readChatHeader(image, paneLeft: 512.0 / 2112), "\(variation)")
            }
            let scene = try render("Atlas Workshop", dark: dark, faintTop: true)
            for image in [try softEdge(scene, dark: dark, broken: true),
                          try softEdge(scene, dark: dark, extra: true),
                          try softEdge(scene, dark: dark, gaps: 20..<25),
                          try softEdge(scene, dark: dark, gaps: 67..<71)] {
                XCTAssertNil(try sensor.readChatHeader(image, paneLeft: 512.0 / 2112))
            }
            let longer = try render("Atlas Workshop Private (18)", dark: dark, faintTop: true)
            let result = try sensor.readChatHeader(softEdge(longer, dark: dark), paneLeft: 512.0 / 2112)
            XCTAssertNotEqual(result.map { ChatAmbientPolicy.displayTitle($0.label) }, "Atlas Workshop")
        }
    }


    func testOneFaintRowBeforeWindowRimKeepsGroupCountAndCompleteName() throws {
        let sensor = reader()
        for dark in [false, true] {
            for variation in [Variation.normal, .noButtons] {
                let image = try render("Atlas Workshop (18)", dark: dark, variation: variation, faintTop: true)
                let result = try sensor.diagnoseChatHeader(image, paneLeft: 512.0 / 2112)
                XCTAssertEqual(result.header?.label, "Atlas Workshop (18)", "\(dark) \(variation) \(String(describing: result.miss))")
            }
        }
    }

    func testFaintRimDoesNotHideUnverifiedInkOrAFalseToolbar() throws {
        let sensor = reader()
        for dark in [false, true] {
            for variation in [Variation.withoutChevron, .withoutDots, .extraInk, .clipping, .wrongIcon,
                              .aboveIcon, .belowIcon, .byRim, .noButtonsWithSuffix] {
                let image = try render("Atlas Workshop", dark: dark, variation: variation, faintTop: true)
                let result = try sensor.diagnoseChatHeader(image, paneLeft: 512.0 / 2112)
                XCTAssertNil(result.header, "\(dark) \(variation)")
            }
        }
    }

    func testIsolatedLinesDoNotAuthorizeToolbarRemoval() throws {
        for dark in [false, true] {
            let scene = try render("Atlas Workshop (18)", dark: dark, faintTop: true)
            let pane = try XCTUnwrap(scene.cropping(to: CGRect(x: 512, y: 0, width: 1600, height: 132)))
            XCTAssertTrue(Sensor.hasCompactToolbar(pane))
            for solidRows in [1, 2] {
                let ctx = try XCTUnwrap(CGContext(data: nil, width: 1600, height: 132,
                    bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                ctx.draw(pane, in: CGRect(x: 0, y: 0, width: 1600, height: 132))
                let v = CGFloat(dark ? 31 : 240) / 255
                ctx.setFillColor(red: v, green: v, blue: v, alpha: 1)
                ctx.fill(CGRect(x: 0, y: 124, width: 1600, height: 7 - solidRows))
                XCTAssertFalse(Sensor.hasCompactToolbar(try XCTUnwrap(ctx.makeImage())))
            }
        }
    }

    func testFullToolbarAcrossScalesAndThemes() throws {
        let sensor = reader()
        for dark in [false, true] {
            for scale: CGFloat in [0.5, 0.75, 0.9, 1, 1.1, 1.25] {
                let scene = try render("Atlas Workshop (18)", dark: dark, scale: scale)
                let ratio = ceil(512 * scale) / CGFloat(scene.width)
                let outcome = try sensor.diagnoseChatHeader(scene, paneLeft: ratio)
                let name = outcome.header.map { ChatAmbientPolicy.chatTitle($0.label) }
                XCTAssertEqual(name?.display, "Atlas Workshop", "dark=\(dark) scale=\(scale) \(String(describing: outcome.miss))")
                XCTAssertEqual(name?.hasCount, true)
            }
        }
    }

    func testControlsAreNotEnoughWhenInkOrPartsDisagree() throws {
        let sensor = reader()
        for dark in [false, true] {
            for variation in [Variation.withoutChevron, .withoutDots, .extraInk, .clipping, .wrongIcon] {
                let scene = try render("Atlas Workshop (18)", dark: dark, variation: variation)
                let outcome = try sensor.diagnoseChatHeader(scene, paneLeft: 512.0 / 2112)
                XCTAssertNil(outcome.header, "\(variation)")
            }
        }
    }

    func testToolbarCannotRemoveARealNameSuffixOrDisambiguateAnEllipsis() throws {
        let sensor = reader()
        for name in ["Atlas Workshop Private", "Atlas Workshop B", "Atlas Workshop…"] {
            let scene = try render(name, dark: true)
            let outcome = try sensor.diagnoseChatHeader(scene, paneLeft: 512.0 / 2112)
            let detected = outcome.header.map { ChatAmbientPolicy.displayTitle($0.label) }
            XCTAssertNotEqual(detected, "Atlas Workshop")
            if name.hasSuffix("…") { XCTAssertNil(outcome.header) }
            else { XCTAssertEqual(detected, name) }
        }
    }
    func testSmallDiagonalWithGroupToolbarSurvivesCompactCapture() throws {
        let sensor = reader()
        let title = #"Q\rLab-木工交流会 (36)"#
        for scale: CGFloat in [0.5, 1] {
            let image = try render(title, dark: true, scale: scale)
            let outcome = try sensor.diagnoseChatHeader(image, paneLeft: 512.0 / 2112)
            XCTAssertEqual(outcome.header.map { ChatAmbientPolicy.canonicalSessionKey(for: $0.label) },
                           ChatAmbientPolicy.canonicalSessionKey(for: title), "\(scale) \(String(describing: outcome.miss))")
            XCTAssertTrue(outcome.header?.requiresLocalCapture(hasCaption: false) ?? false)
        }
    }

    func testVerifiedOuterFrameWithoutTheGroupControls() throws {
        let sensor = reader()
        for dark in [false, true] {
            for name in ["Atlas Workshop", "Atlas Workshop S"] {
                let scene = try render(name, dark: dark, variation: .noButtons)
                let outcome = try sensor.diagnoseChatHeader(scene, paneLeft: 512.0 / 2112)
                XCTAssertEqual(outcome.header.map { ChatAmbientPolicy.displayTitle($0.label) }, name)
            }
        }
    }

    func testPartialToolbarAndUnrelatedMarksAreNotPartOfTheFrame() throws {
        let sensor = reader()
        for variation in [Variation.aboveIcon, .belowIcon, .byRim, .noButtonsWithSuffix] {
            let scene = try render("Atlas Workshop", dark: true, variation: variation)
            let outcome = try sensor.diagnoseChatHeader(scene, paneLeft: 512.0 / 2112)
            XCTAssertNil(outcome.header, "\(variation)")
        }
    }

    func testWholeChatAtMultipleScalesKeepsOneRoomAndOnePeer() throws {
        let title = #"Q\rLab-木工交流会"#
        let nickname = "松林社 鹿鸣 3月8日"
        let policy = ChatAmbientPolicy(ocrCaptureAllLocalOnly: true)
        typealias Event = [String: Any]
        var sourceIDs = Set<String>()
        var roomIDs = Set<String>()
        for scale: CGFloat in [1, 0.5, 0.75, 0.9, 1.1, 1.25] {
            let image = try render(title + " (36)", dark: true, scale: scale, sender: nickname)
            let sensor = reader()
            let (_, result) = try sensor.evaluateFrame(image, surface: .chat, title: "WeChat",
                width: CGFloat(image.width) / 2, window: 315, policy: policy, force: true)
            guard case .produced(_, let rows, _) = result else {
                XCTFail("no chat at scale \(scale)")
                continue
            }
            XCTAssertEqual(rows.count, 1)
            let row = try XCTUnwrap(rows.first)
            let context = try XCTUnwrap(row["context"] as? Event)
            XCTAssertEqual(context["is_group"] as? Bool, true)
            XCTAssertEqual(context["bubble_side"] as? String, "peer")
            XCTAssertEqual(context["session_name"] as? String, title, "\(scale)")
            XCTAssertEqual(row["actor"] as? String, nickname, "\(scale)")
            XCTAssertEqual((row["content"] as? Event)?["text"] as? String, "大家明天见", "\(scale)")
            XCTAssertEqual((row["privacy"] as? Event)?["tier"] as? String, "local_only")
            let provenance = try XCTUnwrap(row["provenance"] as? Event)
            sourceIDs.insert(try XCTUnwrap(provenance["source_id"] as? String))
            roomIDs.insert(try XCTUnwrap(context["session_id"] as? String))
        }
        XCTAssertEqual(sourceIDs.count, 1)
        XCTAssertEqual(roomIDs.count, 1)
    }

    func testRealSpacesInLongNicknamesKeepSameWordsDistinct() throws {
        let policy = ChatAmbientPolicy(ocrCaptureAllLocalOnly: true)
        let names = ["松林社鹿鸣3月8日", "松林社 鹿鸣3月8日", "松林社鹿鸣 3月8日", "松林社 鹿鸣 3月8日"]
        var identities = Set<String>()
        for name in names {
            let image = try render("Atlas Workshop (18)", dark: true, sender: name)
            let sensor = reader()
            let (_, result) = try sensor.evaluateFrame(image, surface: .chat, title: "WeChat",
                width: CGFloat(image.width) / 2, window: 316, policy: policy, force: true)
            guard case .produced(_, let rows, _) = result, rows.count == 1, let event = rows.first else {
                XCTFail("missing chat for \(name)")
                continue
            }
            XCTAssertEqual(event["actor"] as? String, name)
            let provenance = try XCTUnwrap(event["provenance"] as? [String: Any])
            identities.insert(try XCTUnwrap(provenance["source_id"] as? String))
        }
        XCTAssertEqual(identities.count, names.count)
    }
}
