import AppKit
import XCTest
@testable import WeChatConnectorHelper

/// Render real monochrome system symbols independently of the helper. They
/// are handled very differently by Vision from a string containing an emoji.
final class HeaderControlTests: XCTestCase {
    typealias Sensor = NativeWeChatOCRSensor
    let engine = EngineManager(dataDir: FileManager.default.temporaryDirectory,
                               baseURL: URL(string: "http://localhost")!)
    lazy var sensor = Sensor(engine: engine, isPaused: { false }, onCaptureSummary: { _, _ in })
    let group = "木工小课堂"

    private func scene(dark: Bool, width: Int = 1250, symbol: String? = nil, size: Int = 31,
                       toolbar: Bool = false, suffix: String = "", title: String? = nil,
                       suffixX: CGFloat? = nil, fontSize: CGFloat = 32, titleGray: CGFloat? = nil) throws -> CGImage {
        let height = 940
        let ctx = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(gray: dark ? 0.10 : 0.96, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(gray: dark ? 0.19 : 0.76, alpha: 1)
        ctx.fill(CGRect(x: 0, y: height - 113, width: width, height: 2))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        let fg: NSColor = dark ? .white : .black
        let muted = NSColor(calibratedWhite: dark ? 0.60 : 0.52, alpha: 1)
        @discardableResult
        func text(_ s: String, _ x: CGFloat, _ y: CGFloat, _ color: NSColor) -> CGFloat {
            let line = NSAttributedString(string: s, attributes: [
                .font: NSFont.systemFont(ofSize: fontSize, weight: .medium), .foregroundColor: color
            ])
            line.draw(at: CGPoint(x: x, y: CGFloat(height) - y - line.size().height))
            return x + ceil(line.size().width)
        }
        func stamp(_ name: String, _ x: CGFloat, _ side: CGFloat) throws {
            let conf = NSImage.SymbolConfiguration(pointSize: side, weight: .regular)
                .applying(.init(paletteColors: [muted]))
            let symbol = try XCTUnwrap(NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(conf))
            let h = side * symbol.size.height / symbol.size.width
            symbol.draw(in: NSRect(x: x, y: CGFloat(height - 55) - h / 2, width: side, height: h))
        }
        let end = text(title ?? "\(group) (27)", 48, 34, titleGray.map { NSColor(calibratedWhite: $0, alpha: 1) } ?? fg)
        if let symbol { try stamp(symbol, end + 14, CGFloat(size)) }
        if !suffix.isEmpty { text(suffix, suffixX ?? (end + 14 + (symbol == nil ? 0 : CGFloat(size + 10))), 34, muted) }
        if toolbar {
            try stamp("ellipsis", CGFloat(width - 72), 38)
            try stamp("video", CGFloat(width - 148), 40)
            try stamp("phone", CGFloat(width - 226), 40)
        }
        text("第一块橡木板", 116, 282, fg)
        text("请看图纸", 116, 440, fg)
        return try XCTUnwrap(ctx.makeImage())
    }

    func testMutedAndPinnedSymbolsDoNotChangeGroupOrBypassExclusion() throws {
        let key = ChatAmbientPolicy.canonicalSessionID(for: group)
        var excluded = ChatAmbientPolicy(ocrCaptureAllLocalOnly: true)
        excluded.ambientExcludeTitles.insert(ChatAmbientPolicy.canonicalSessionKey(for: group))
        for dark in [false, true] {
            for (name, size) in [("bell.slash", 28), ("bell.slash.fill", 35), ("pin.fill", 31)] {
                let scene = try scene(dark: dark, symbol: name, size: size)
                let head = try sensor.readChatHeader(scene, paneLeft: 0.0)
                XCTAssertEqual(head.map { ChatAmbientPolicy.canonicalSessionID(for: $0.label) }, key, "\(dark) \(name)")
                XCTAssertEqual(head.map { ChatAmbientPolicy.chatTitle($0.label).hasCount }, true)
                let match = try sensor.recognizeChat(scene, paneLeft: 0, inputFloor: 0.2, window: 4,
                                                     windowTitle: nil, policy: excluded)
                XCTAssertNil(match?.0)
            }
        }
    }

    func testToolbarDoesNotSilenceCompactGroup() throws {
        for dark in [false, true] {
            for w in [670, 1150, 1920] {
                let img = try scene(dark: dark, width: w, symbol: "bell.slash", toolbar: true)
                let header = try sensor.readChatHeader(img, paneLeft: 0)
                XCTAssertEqual(header?.label, "\(group) (27)", "width \(w), dark=\(dark)")
            }
        }
    }

    func testRealSuffixesCannotBecomeApprovedPrefix() throws {
        let key = ChatAmbientPolicy.canonicalSessionID(for: group)
        let policy = ChatAmbientPolicy(allowSessions: [key])
        for suffix in ["千", "必", "免", "禾", "PRIVATE", "保密", "…"] {
            for symbol in [nil, "pin.fill"] {
                let img = try scene(dark: false, symbol: symbol, suffix: suffix)
                let head = try sensor.readChatHeader(img, paneLeft: 0.0)
                XCTAssertNotEqual(head.map { ChatAmbientPolicy.canonicalSessionID(for: $0.label) }, key, suffix)
                let match = try sensor.recognizeChat(img, paneLeft: 0, inputFloor: 0.2, window: 1,
                                                     windowTitle: nil, policy: policy)
                XCTAssertNil(match?.0, suffix)
            }
        }
    }

    func testThinVerticalLetteringIsNotAPeerOrAName() throws {
        let image = try scene(dark: true, width: 1800)
        let pixels = try XCTUnwrap(Sensor.RGBABuffer(cgImage: image))
        let items: [Sensor.ObsItem] = [
            .init(text: "First page", x: 0.08, y: 0.66, w: 0.20, h: 0.04, confidence: 1, isGreen: true),
            .init(text: "Shelf", x: 0.28, y: 0.42, w: 0.009, h: 0.055, confidence: 0.9, isGreen: false),
            .init(text: "好", x: 0.14, y: 0.25, w: 0.015, h: 0.035, confidence: 1, isGreen: true),
        ]
        let result = try XCTUnwrap(sensor.buildEvents(observations: items, paneLeft: 0,
            overrideTitle: "\(group) (22)", policy: ChatAmbientPolicy(ocrCaptureAllLocalOnly: true),
            window: 2, rgba: pixels))
        let words = result.1.compactMap { ($0["content"] as? [String: Any])?["text"] as? String }
        XCTAssertEqual(words, ["First page", "好"])
    }

    func testDiagonalTitleSeparatorSurvivesWideDarkWindows() throws {
        for title in [#"T\rBlue-周末活动 (36)"#, #"B\mLake-春季摄影社 (11)"#, #"H\tPlan-读书室 (32)"#] {
            for width in [1540, 2310] {
                let img = try scene(dark: true, width: width, title: title)
                let parsed = try sensor.readChatHeader(img, paneLeft: 0)
                XCTAssertEqual(parsed.map { ChatAmbientPolicy.canonicalSessionKey(for: $0.label) },
                               ChatAmbientPolicy.canonicalSessionKey(for: title), "\(title) \(width)")
            }
        }
    }

    func testLargeGroupCountIsNotADiagonalStroke() throws {
        for dark in [true, false] {
            for title in ["Blue / Pink (15)", "Chemistry v2.1 (36)", "HKtPlan-读书室 (32)"] {
                let img = try scene(dark: dark, width: 2310, title: title, fontSize: 38)
                let hdr = try sensor.readChatHeader(img, paneLeft: 0)
                XCTAssertEqual(hdr.map { ChatAmbientPolicy.canonicalSessionKey(for: $0.label) },
                               ChatAmbientPolicy.canonicalSessionKey(for: title), title)
                XCTAssertTrue(hdr.map { ChatAmbientPolicy.chatTitle($0.label).hasCount } == true)
            }
        }
    }

    func testSmallDiagonalAndVerticalLetterAreDisambiguated() throws {
        for title in [#"B\mLake-春季摄影社 (11)"#, #"K\wCamp-小组会议 (13)"#, #"R\bNote-画册讨论 (38)"#] {
            for dark in [false, true] {
                let frame = try scene(dark: dark, title: title, fontSize: 28)
                let hdr = try sensor.readChatHeader(frame, paneLeft: 0)
                XCTAssertEqual(hdr.map { ChatAmbientPolicy.canonicalSessionKey(for: $0.label) },
                               ChatAmbientPolicy.canonicalSessionKey(for: title), "\(title) \(dark)")
            }
        }
    }

    func testSpacedAndRepeatedDotsKeepTheRightRoom() throws {
        for dark in [false, true] {
            for title in ["项目 · 讨论", "Alpha · Beta", "Alpha·Beta·Gamma", "2026·研发·核心 (12)"] {
                let img = try scene(dark: dark, title: title)
                let hdr = try sensor.readChatHeader(img, paneLeft: 0)
                XCTAssertEqual(hdr.map { ChatAmbientPolicy.canonicalSessionKey(for: $0.label) },
                               ChatAmbientPolicy.canonicalSessionKey(for: title), "\(title) \(dark)")
                let other = title.replacingOccurrences(of: "·", with: "・")
                let policy = ChatAmbientPolicy(allowSessions: [ChatAmbientPolicy.canonicalSessionID(for: other)])
                XCTAssertNil(try sensor.recognizeChat(img, paneLeft: 0, inputFloor: 0.2, window: 7,
                                                     windowTitle: nil, policy: policy)?.0)
            }
        }
    }

    func testDimDotCannotSelectAnAllowedPlainName() throws {
        for dark in [false, true] {
            let img = try scene(dark: dark, title: "Alpha·Beta", titleGray: dark ? 0.42 : 0.62)
            let hdr = try sensor.readChatHeader(img, paneLeft: 0)
            XCTAssertEqual(hdr.map { ChatAmbientPolicy.canonicalSessionKey(for: $0.label) }, "alpha·beta")
            let policy = ChatAmbientPolicy(allowSessions: [ChatAmbientPolicy.canonicalSessionID(for: "AlphaBeta")])
            XCTAssertNil(try sensor.recognizeChat(img, paneLeft: 0, inputFloor: 0.2, window: 3,
                                                 windowTitle: nil, policy: policy)?.0)
        }
        let blank = Sensor.HeaderPunctuation(gray: Array(repeating: 240, count: 120 * 80), background: 240, width: 120)
        XCTAssertNil(blank.checkingDots(in: "AlphaBeta"))
    }

    func testSmallLatinShapesCannotSelectAnotherGroup() throws {
        for dark in [false, true] {
            for (name, other) in [("BIood-Test (27)", "Blood-Test"), ("Blood-Test (27)", "BIood-Test"),
                                  ("g.y 讨论组 (6)", "gy 讨论组"), ("p.q", "b·d"), ("p·q", "b·d")] {
                let img = try scene(dark: dark, title: name)
                let header = try sensor.readChatHeader(img, paneLeft: 0)
                XCTAssertEqual(header.map { ChatAmbientPolicy.canonicalSessionKey(for: $0.label) },
                               ChatAmbientPolicy.canonicalSessionKey(for: name), "\(name) \(dark)")
                let policy = ChatAmbientPolicy(allowSessions: [ChatAmbientPolicy.canonicalSessionID(for: other)])
                XCTAssertNil(try sensor.recognizeChat(img, paneLeft: 0, inputFloor: 0.2, window: 4,
                                                     windowTitle: nil, policy: policy)?.0)
            }
        }
    }

    func testTwoScaleDiagonalWithDifferentMissingGlyphs() throws {
        let name = #"H\tPlan-读书室 (32)"#
        for w in [1260, 2140] {
            let img = try scene(dark: true, width: w, title: name, fontSize: 28)
            let header = try XCTUnwrap(sensor.readChatHeader(img, paneLeft: 0))
            XCTAssertEqual(ChatAmbientPolicy.canonicalSessionKey(for: header.label),
                           ChatAmbientPolicy.canonicalSessionKey(for: name))
            XCTAssertTrue(header.inferredSeparator)
        }
    }

    func testPixelDotCannotDisappearIntoASharedName() throws {
        for title in ["Box·Club (16)", "Spring·Design", "Ink·Lake (31)", "印刷·工坊 (36)", "印刷•工坊 (36)"] {
            let collapsed = title.filter { !ChatAmbientPolicy.middleDots.contains($0) }
            let shared = ChatAmbientPolicy(allowSessions: [ChatAmbientPolicy.canonicalSessionID(for: collapsed)])
            for dark in [true, false] {
                let img = try scene(dark: dark, width: 1250, title: title)
                let header = try sensor.readChatHeader(img, paneLeft: 0)
                XCTAssertEqual(header.map { ChatAmbientPolicy.canonicalSessionKey(for: $0.label) },
                               ChatAmbientPolicy.canonicalSessionKey(for: title), "\(title) \(dark)")
                let result = try sensor.recognizeChat(img, paneLeft: 0, inputFloor: 0.2, window: 9,
                                                      windowTitle: nil, policy: shared)
                XCTAssertNil(result?.0)
            }
        }
    }

    func testRealMonochromeSuffixInkSurvivesControlMasking() throws {
        for letter in ["Q", "0", "人", "2", "Z", "8", "O", "东", "☯", "!", "9"] {
            let img = try scene(dark: true, width: 630, suffix: letter, suffixX: 412)
            let strip = try XCTUnwrap(img.cropping(to: CGRect(x: 0, y: 0, width: img.width, height: 108)))
            let original = try XCTUnwrap(Sensor.RGBABuffer(cgImage: strip))
            let cropped = try XCTUnwrap(Sensor.excludingHeaderControls(strip, cropWidth: strip.width))
            let tested = try XCTUnwrap(Sensor.RGBABuffer(cgImage: cropped))
            XCTAssertTrue(original.bytes.elementsEqual(tested.bytes), letter)
        }
    }

    func testShortDottedNamesAreConfirmedWithoutCreatingAPlainRoom() throws {
        for title in ["松·竹", "云·三", "风·车"] {
            let key = ChatAmbientPolicy.canonicalSessionKey(for: title)
            for dark in [false, true] {
                let frame = try scene(dark: dark, width: 1450, title: title)
                let header = try sensor.readChatHeader(frame, paneLeft: 0)
                XCTAssertEqual(header.map { ChatAmbientPolicy.canonicalSessionKey(for: $0.label) }, key)
                let denied = ChatAmbientPolicy(ocrCaptureAllLocalOnly: true, ambientExcludeTitles: [key])
                XCTAssertNil(try sensor.recognizeChat(frame, paneLeft: 0, inputFloor: 0.2, window: 42,
                                                      windowTitle: nil, policy: denied)?.0)
            }
        }
    }

    func testUnconfirmedSeparatorIsLocalEvenIfTheResemblingTitleIsAllowed() throws {
        let name = "Ink·Lake"
        let policy = ChatAmbientPolicy(allowSessions: [name], ocrCaptureAllLocalOnly: true)
        let frame = try scene(dark: true, width: 1250, title: "\(name) (31)")
        for native in [nil, name] {
            let result = try XCTUnwrap(sensor.recognizeChat(frame, paneLeft: 0, inputFloor: 0.2, window: 9,
                                                            windowTitle: native, policy: policy))
            let privacy = try XCTUnwrap(result.1.first?["privacy"] as? [String: Any])
            XCTAssertEqual(privacy["tier"] as? String, native == nil ? "local_only" : "shareable")
        }
        var redacted = policy
        redacted.sessionTiers[name] = "redacted"
        let result = try XCTUnwrap(sensor.recognizeChat(frame, paneLeft: 0, inputFloor: 0.2, window: 9,
                                                        windowTitle: nil, policy: redacted))
        XCTAssertEqual((result.1.first?["privacy"] as? [String: Any])?["tier"] as? String, "redacted")
    }
}
