import AppKit
import XCTest
@testable import WeChatConnectorHelper

/// A deliberately left-indented first message must never become a conversation identity.
final class HeaderCaptureTests: XCTestCase {
    private let engine = EngineManager(dataDir: FileManager.default.temporaryDirectory,
                                       baseURL: URL(string: "http://localhost")!)
    private lazy var sensor = NativeWeChatOCRSensor(engine: engine, isPaused: { false }, onCaptureSummary: { _, _ in })
    private var policy = ChatAmbientPolicy(ocrCaptureAllLocalOnly: true)
    private typealias Item = NativeWeChatOCRSensor.ObsItem

    private func item(_ text: String, _ x: Double, _ y: Double, _ confidence: Float = 0.97) -> Item {
        Item(text: text, x: x, y: y, w: 0.12, h: 0.02, confidence: confidence, isGreen: false)
    }

    func testHighestRowControlsRoutingIncludingWhenRejected() throws {
        let lower = [item("OTHER ROOM", 0.04, 0.885), item("MESSAGE TEXT", 0.12, 0.66)]
        func route(_ header: [Item]) -> String? {
            sensor.buildEvents(observations: lower + header, paneLeft: 0.0, overrideTitle: nil,
                               policy: policy, window: 40)?.0
        }
        XCTAssertEqual(route([item("ORCHARD ROOM", 0.14, 0.955)]), "ORCHARD ROOM")
        XCTAssertNil(route([item("服务通知", 0.14, 0.955)]))
        XCTAssertNil(route([item("收藏", 0.14, 0.955)]))
        XCTAssertNil(route([item("ORCHARD ROOM", 0.14, 0.955), item("XY", 0.27, 0.95, 0.1)]))
        policy.ambientExcludeTitles.insert(ChatAmbientPolicy.canonicalSessionKey(for: "ORCHARD ROOM"))
        XCTAssertNil(route([item("ORCHARD ROOM", 0.14, 0.955)]))
    }

    // Same 2x point scale as the sensor, with a fixed-size title and optional low-contrast rule.
    private func frame(_ height: Int, _ dark: Bool, _ divider: Bool, title: Bool = true,
                       titleX: Int = 626, labelText: String = "ORCHARD ROOM",
                       extra: (String, Int)? = nil) throws -> CGImage {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 1800, height: height, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(gray: dark ? 0.10 : 0.99, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 1800, height: height))
        ctx.setFillColor(gray: dark ? 0.20 : 0.82, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 500, height: height))
        if divider {
            ctx.fill(CGRect(x: 500, y: height - 114, width: 1300, height: 2))
        }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        func label(_ text: String, _ x: Int, _ bottom: Int) {
            (text as NSString).draw(at: NSPoint(x: x, y: height - bottom), withAttributes: [
                .font: NSFont.systemFont(ofSize: 32, weight: .medium),
                .foregroundColor: dark ? NSColor.white : NSColor.black,
            ])
        }
        if title { label(labelText, titleX, 78) }
        if let (suffix, x) = extra { label(suffix, x, 78) }
        label("OTHER ROOM", 540, 188)
        label("MESSAGE TEXT", 587, 388)
        return try XCTUnwrap(ctx.makeImage())
    }

    func testClippedNameDoesNotInheritPrefixEvenIfVisionMissesDots() throws {
        let prefix = "绘画研习室"
        let sid = ChatAmbientPolicy.canonicalSessionID(for: prefix)
        var restricted = ChatAmbientPolicy(allowSessions: [sid])
        restricted.ambientWatchTitles = [prefix]
        for dark in [false, true] {
            for suffix in ["…", "...", "⋯", "… (16)", "... (16)"] {
                let shot = try frame(1300, dark, true, titleX: 550, labelText: prefix, extra: (suffix, 740))
                let seen = try sensor.recognizeChat(shot, paneLeft: 0.28, inputFloor: 0.2, window: 12,
                                                    windowTitle: nil, policy: restricted)
                XCTAssertNil(seen?.0, suffix)
                XCTAssertNil(try sensor.readChatHeader(shot, paneLeft: 0.28)?.label, suffix)
            }
            let menu = try frame(1300, dark, true, titleX: 550, labelText: prefix, extra: ("⋯", 1480))
            let label = try XCTUnwrap(sensor.readChatHeader(menu, paneLeft: 0.28)?.label)
            XCTAssertEqual(ChatAmbientPolicy.canonicalSessionID(for: label), sid)
        }
    }

    func testBlankHeaderAndRejectedTextHaveSeparateCountsAndNoContents() async throws {
        let health = DaemonHealthTracker(healthURL: nil)
        let local = EngineManager(dataDir: engine.dataDir, baseURL: engine.baseURL, health: health)
        let reader = NativeWeChatOCRSensor(engine: local, isPaused: { false }, onCaptureSummary: { _, _ in })
        for misplaced in [false, true] {
            let image = try frame(1300, false, true, title: misplaced, titleX: 960)
            let read = try reader.routeCapturedImage(image, surface: .chat, windowTitle: "WeChat",
                                                    genericTitle: true, paneLeft: 0.28, inputFloor: 0.2,
                                                    window: 81, policy: policy)
            guard case .noHeader = read else { return XCTFail("Unexpected chat identity") }
            _ = await reader.acknowledge(("", read), window: 81, generation: 0, permitted: { true })
        }
        let counts = health.snapshot().toJSONObject()
        XCTAssertEqual(counts["ocr_no_header"] as? Int, 2)
        XCTAssertEqual(counts["ocr_header_text_rejected"] as? Int, 1)
        XCTAssertEqual(counts["ocr_header_blank"] as? Int, 1)
        XCTAssertEqual(counts["ocr_header_layout"] as? Int, 1)
        XCTAssertFalse(String(describing: counts).contains("ORCHARD"))
    }

    func testTitleMissReasonsAreExclusiveAndRecordedOnlyAfterPermission() async throws {
        let health = DaemonHealthTracker(healthURL: nil)
        let local = EngineManager(dataDir: engine.dataDir, baseURL: engine.baseURL, health: health)
        let reader = NativeWeChatOCRSensor(engine: local, isPaused: { false }, onCaptureSummary: { _, _ in })
        for (suffix, metric) in [("…", "truncated"), ("🚀", "symbol")] {
            let image = try frame(1300, false, true, titleX: 550, labelText: "晨读计划", extra: (suffix, 704))
            let read = try reader.routeCapturedImage(image, surface: .chat, windowTitle: "WeChat",
                                                     genericTitle: true, paneLeft: 0.28, inputFloor: 0.2,
                                                     window: 5, policy: policy)
            guard case .noHeader = read else { return XCTFail("Unexpected header") }
            _ = await reader.acknowledge(("", read), window: 5, generation: 0, permitted: { false })
            XCTAssertEqual(health.snapshot().toJSONObject()["ocr_header_" + metric] as? Int, 0)
            _ = await reader.acknowledge(("", read), window: 5, generation: 0, permitted: { true })
            XCTAssertEqual(health.snapshot().toJSONObject()["ocr_header_" + metric] as? Int, 1)
        }
        let counts = health.snapshot().toJSONObject()
        XCTAssertEqual(counts["ocr_no_header"] as? Int, 2)
        XCTAssertEqual(counts["ocr_no_candidates"] as? Int, 2)
        XCTAssertEqual(counts["ocr_created"] as? Int, 0)
        XCTAssertFalse(String(describing: counts).contains("晨读计划"))
    }

    func testFixedPointHeaderKeepsFirstBubbleAndItsPrivacy() throws {
        for (i, pair) in [(2000, false), (2000, true), (3100, true), (780, false)].enumerated() {
            for divider in [true, false] {
                let image = try frame(pair.0, pair.1, divider)
                let batch = try XCTUnwrap(sensor.recognizeChat(image, paneLeft: 0.28, inputFloor: 0.2,
                                                            window: UInt32(60 + 2 * i + (divider ? 1 : 0)),
                                                            windowTitle: nil, policy: policy))
                XCTAssertEqual(batch.0, "ORCHARD ROOM", "\(pair), rule=\(divider)")
                let texts = batch.1.compactMap { ($0["content"] as? [String: String])?["text"] }
                XCTAssertEqual(texts, ["OTHER ROOM", "MESSAGE TEXT"], "\(pair), rule=\(divider)")
                XCTAssertTrue(batch.1.allSatisfy { ($0["privacy"] as? [String: Any])?["tier"] as? String == "local_only" })
            }
        }
    }

    func testSeparateOrCroppedSuffixCannotGrantAccessToAPrefix() {
        policy.ocrCaptureAllLocalOnly = false
        let key = ChatAmbientPolicy.canonicalSessionID(for: "ORCHARD ROOM")
        policy.allowSessions = [key]
        for x in [0.36, 0.84] {
            let observations = [item("ORCHARD ROOM", 0.13, 0.955), item("PRIVATE", x, 0.95),
                                item("MESSAGE TEXT", 0.12, 0.66)]
            let batch = sensor.buildEvents(observations: observations, paneLeft: 0, overrideTitle: nil,
                                           policy: policy, window: 41)
            XCTAssertNil(batch?.0)
        }
        let clipped = Item(text: "ORCHARD ROOM", x: 0.10, y: 0.95, w: 0.89, h: 0.02,
                           confidence: 0.98, isGreen: false)
        let batch = sensor.buildEvents(observations: [clipped, item("MESSAGE TEXT", 0.12, 0.66)],
                                       paneLeft: 0, overrideTitle: nil, policy: policy, window: 42)
        XCTAssertNil(batch?.0)
    }

    func testBodyMatchingAuthorizedTitleCannotInheritItsGrant() throws {
        let image = try frame(2000, false, true)
        policy.allowSessions = [ChatAmbientPolicy.canonicalSessionID(for: "OTHER ROOM")]
        let batch = try XCTUnwrap(sensor.recognizeChat(image, paneLeft: 0.28, inputFloor: 0.2,
                                                      window: 80, windowTitle: nil, policy: policy))
        XCTAssertEqual(batch.0, "ORCHARD ROOM")
        XCTAssertFalse(batch.1.isEmpty)
        XCTAssertTrue(batch.1.allSatisfy { ($0["privacy"] as? [String: Any])?["tier"] as? String == "local_only" })
        policy.ocrCaptureAllLocalOnly = false
        let rejected = try sensor.recognizeChat(image, paneLeft: 0.28, inputFloor: 0.2,
                                                window: 81, windowTitle: nil, policy: policy)
        XCTAssertNil(rejected?.0)
    }

    func testNoHeaderOrExcludedHeaderDoesNotAdoptFirstMessage() throws {
        policy.ambientExcludeTitles.insert(ChatAmbientPolicy.canonicalSessionKey(for: "ORCHARD ROOM"))
        for title in [false, true] {
            for divider in [true, false] {
                let image = try frame(2000, false, divider, title: title)
                let batch = try sensor.recognizeChat(image, paneLeft: 0.28, inputFloor: 0.2,
                                                     window: 72, windowTitle: nil, policy: policy)
                XCTAssertNil(batch?.0, "title=\(title), rule=\(divider)")
            }
        }
    }
}
