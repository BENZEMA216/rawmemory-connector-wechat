import AppKit
import XCTest
@testable import WeChatConnectorHelper

/// Synthetic Vision observations and AX fields only. Never start a sensor or send a batch.
final class CaptureTextTests: XCTestCase {
    func testOnlyConsistentIntegerBatchReceiptAdvancesDedup() throws {
        let valid: [String: Any] = ["created": 1, "existing": 1, "updated": 0, "submitted": 2,
                                    "ok": true, "status": "ok", "errors": [], "failed": 0]
        XCTAssertEqual(EngineManager.acknowledged(valid, expected: 2), 1)
        let bad: [[String: Any]] = [
            ["created": true], ["created": 1.0], ["created": -1], ["ok": false], ["ok": 1],
            ["status": "partial"], ["errors": ["fixture"]], ["error": "failed"],
            ["submitted": 1], ["accepted": 0], ["accepted": 2.0],
            ["rejected": 1], ["failed": 1], ["dropped": 1], ["spooled": 1],
        ]
        for patch in bad {
            let receipt = valid.merging(patch) { _, new in new }
            XCTAssertNil(EngineManager.acknowledged(receipt, expected: 2), String(describing: patch.keys))
        }
        let raw = Data(#"{"created":1.0,"existing":1}"#.utf8)
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        XCTAssertNil(EngineManager.acknowledged(parsed, expected: 2))
    }

    private typealias Item = NativeWeChatOCRSensor.ObsItem
    private typealias Event = [String: Any]
    private let engine = EngineManager(dataDir: FileManager.default.temporaryDirectory,
                                       baseURL: URL(string: "http://localhost")!)
    private lazy var ocr = NativeWeChatOCRSensor(engine: engine, isPaused: { false }, onCaptureSummary: { _, _ in })
    private lazy var notif = NativeWeChatNotifSensor(engine: engine, isPaused: { false }, onCaptureSummary: { _, _ in })
    private var policy = ChatAmbientPolicy(ocrCaptureAllLocalOnly: true, notifCaptureAllLocalOnly: true)
    private let room = "Fixture Room"

    private func item(_ text: String, _ confidence: Float = 0.75, x: Double = 0.1, y: Double = 0.7) -> Item {
        Item(text: text, x: x, y: y, w: 0.12, h: 0.02, confidence: confidence, isGreen: false)
    }

    private func events(_ observations: [Item], header: Bool = false) -> [Event] {
        ocr.buildEvents(observations: observations, paneLeft: 0, overrideTitle: header ? nil : room,
                        policy: policy, window: 1)?.1 ?? []
    }

    private func texts(_ observations: [Item]) -> [String] {
        events(observations).compactMap { ($0["content"] as? [String: String])?["text"] }
    }

    func testShortRepliesAndMixedASCII() {
        for sample in ["好", "收到", "OK", "嗯", "谢谢", "1", "666", "明天见", "PR #14 已经 merge 了",
                       "API 返回 200", "👍", "😂", "好👍\u{FE0F}", "👍👍👍👍", "café", "Демо"] {
            XCTAssertEqual(texts([item(sample)]), [sample])
        }
    }

    func testPunctuationHeavyURLsCommandsAndCode() {
        for sample in ["https://x.test/?a=1&b=2#/_-+/", "http://x.test/?!?//+=&", #"{"x":1}"#,
                       #"[{},{"k":[] }]"#, #""x": [],"#, "f(x);", "if (x) {}", "x = [];", "a[0]++", "x==1",
                       "ls -a -l", "$ echo '!!!'", "git diff --stat", "./x -a -b", #"curl -H "X: y""#] {
            XCTAssertEqual(texts([item(sample)]), [sample], sample)
        }
        XCTAssertTrue(texts([item("http://x.test/\u{3400}")]).isEmpty)
        XCTAssertEqual(texts([item("{"), item(#""x": 1"#, y: 0.66), item("}", y: 0.62)]),
                       ["{\n\"x\": 1\n}"])
    }

    func testConfidenceBoundariesAfterSanitizing() {
        XCTAssertTrue(texts([item("ABCD", 0.299)]).isEmpty)
        XCTAssertEqual(texts([item("ABCD", 0.30)]), ["ABCD"])
        for sample in ["OK", "👍", "明天见", "&#x597D;", "A\u{200B}\u{E000}B"] {
            XCTAssertTrue(texts([item(sample, 0.499)]).isEmpty, sample)
            XCTAssertEqual(texts([item(sample, 0.50)]).count, 1, sample)
        }
        XCTAssertTrue(events([item(room, 0.349, y: 0.91), item("好")], header: true).isEmpty)
        XCTAssertEqual(events([item(room, 0.35, y: 0.91), item("好")], header: true).count, 1)
        XCTAssertTrue(events([item("合成", 0.49, y: 0.91), item("好")], header: true).isEmpty)
    }

    func testGarbleRejectedInBothHeaderAndBodyBeforeNormalization() {
        for glyph in ["\u{3400}", "\u{4DBF}", "\u{20000}", "\u{2A700}", "\u{2B740}", "\u{2B820}",
                      "\u{2CEB0}", "\u{2FA1F}", "\u{F900}", "\u{FAFF}", "ł", "ë", "Д", "\u{0301}"] {
            let sample = "模拟" + glyph
            XCTAssertFalse(ChatAmbientPolicy.isPlausibleChatTitle(sample), sample)
            XCTAssertTrue(events([item(sample, y: 0.9), item("好")], header: true).isEmpty, sample)
            XCTAssertTrue(texts([item(sample)]).isEmpty, sample)
        }
        for sample in ["!!?!", "====", "...", "____", "----", "A!!!", "一\n甲\n二\n乙", "模拟&#xF900;"] {
            XCTAssertTrue(events([item(sample, y: 0.9), item("好")], header: true).isEmpty, sample)
            XCTAssertTrue(texts([item(sample)]).isEmpty, sample)
        }
    }

    func testJoinedFragmentsAndVerticalBubble() {
        XCTAssertTrue(texts([item("合成"), item("Д", x: 0.24)]).isEmpty)
        XCTAssertTrue(texts([item("!!"), item("!!", x: 0.24)]).isEmpty)
        XCTAssertTrue(texts([item("甲"), item("乙", y: 0.66), item("丙", y: 0.62), item("丁", y: 0.58)]).isEmpty)
        XCTAssertEqual(texts([item("甲"), item("乙", y: 0.6), item("丙", y: 0.5), item("丁", y: 0.4)]),
                       ["甲", "乙", "丙", "丁"])
        XCTAssertEqual(texts([item("合成"), item("====", y: 0.66), item("通过", y: 0.5)]), ["合成", "通过"])
    }

    func testBadHeaderFragmentCannotRedirectToAnAllowedPrefix() throws {
        policy.ocrCaptureAllLocalOnly = false
        policy.ambientWatchTitles = ["fixtureroom"]
        let prefix = item(room, y: 0.91)
        for suffix in [item("\u{F900}", x: 0.24, y: 0.91), item("XY", 0.49, x: 0.24, y: 0.91)] {
            XCTAssertTrue(events([prefix, suffix, item("好")], header: true).isEmpty)
        }
        let group = try XCTUnwrap(events([prefix, item("(12)", x: 0.24, y: 0.91), item("好")], header: true).first)
        XCTAssertEqual((group["context"] as? Event)?["is_group"] as? Bool, true)
    }

    func testOCRCleansFieldsBeforeSessionMatchingAndFingerprinting() throws {
        policy.ocrCaptureAllLocalOnly = false
        policy.ambientWatchTitles = ["fixtureroom"]
        let a = try XCTUnwrap(events([item("Fixture\u{E123}\n  Room", y: 0.91),
                                      item("示例\u{200F} &amp; &#x1F44D;")], header: true).first)
        let b = try XCTUnwrap(events([item("示例 & 👍")]).first)
        XCTAssertEqual((a["context"] as? Event)?["session_name"] as? String, room)
        XCTAssertEqual((a["content"] as? Event)?["text"] as? String, "示例 & 👍")
        XCTAssertEqual((a["provenance"] as? Event)?["source_id"] as? String,
                       (b["provenance"] as? Event)?["source_id"] as? String)
    }

    func testNotificationCleansTitleActorAndBody() throws {
        let event = try XCTUnwrap(notif.bannerEvent(lines: [
            "微信", "Fixture\r\n \u{200B}Room\u{F8FF}", "合成\u{0301}\n角色&#x200E;",
            "[2条] 示例\u{0}&#xfffd;\t&amp;\n&#x1F602;👍\u{2069}",
        ], policy: policy))
        XCTAssertEqual((event["context"] as? Event)?["session_name"] as? String, room)
        XCTAssertEqual(event["actor"] as? String, "合成 角色")
        XCTAssertEqual((event["content"] as? Event)?["title"] as? String, "Fixture Room · 合成 角色")
        XCTAssertEqual((event["content"] as? Event)?["text"] as? String, "示例\t&\n😂👍")
    }

    func testNotificationPreservesStructuredTextAndGroupSenders() throws {
        for sample in [#"{"x": 1}"#, "https://x.test/?x=1&y=2", "链接 https://x.test/", "合成 café Д", "====", "👍"] {
            let event = try XCTUnwrap(notif.bannerEvent(lines: ["WeChat", room, sample], policy: policy))
            XCTAssertEqual((event["content"] as? Event)?["text"] as? String, sample)
        }
        let group = try XCTUnwrap(notif.bannerEvent(lines: ["微信", room, "合成角色: 好"], policy: policy))
        XCTAssertEqual(group["actor"] as? String, "合成角色")
        XCTAssertEqual((group["content"] as? Event)?["text"] as? String, "好")
    }

    func testMixedTitleSpacingAndNonOCRNames() throws {
        let title = "合成\r\n Room"
        let banner = try XCTUnwrap(notif.bannerEvent(lines: ["微信", title, "好"], policy: policy))
        let bubble = try XCTUnwrap(events([item(title, y: 0.91), item("好")], header: true).first)
        for event in [banner, bubble] {
            XCTAssertEqual((event["context"] as? Event)?["session_name"] as? String, "合成 Room")
            XCTAssertEqual((event["context"] as? Event)?["session_id"] as? String,
                           ChatAmbientPolicy.canonicalSessionID(for: "合成Room"))
        }
        XCTAssertNotNil(notif.bannerEvent(lines: ["微信", "合成 café", "好"], policy: policy))
        XCTAssertTrue(events([item("合成 café", y: 0.91), item("好")], header: true).isEmpty)
    }

    func testNotificationDoesNotPromoteAnEmptyTitleOrMaskedBody() {
        for lines in [["微信", "\u{E111}", "合成角色", "好"], ["微信", room, "\u{E111}\u{FFFD}"],
                      ["微信", room, "[草\u{200C}稿] 文本"], ["微信", room, "合成: [图\u{200D}片]"],
                      ["微信", room, "\u{202E}[草稿] 文本"], ["微信", room, "[图\u{200D}片]"]] {
            XCTAssertNil(notif.bannerEvent(lines: lines, policy: policy))
        }
        policy.ambientExcludeTitles = ["fixtureroom"]
        XCTAssertNil(notif.bannerEvent(lines: ["微信", "Fixture\rRoom", "好"], policy: policy))
    }

    func testJoinedEmojiInCapturedHeadersAndMessages() throws {
        let title = "合成 👨‍👩‍👧‍👦 A\u{200C}B"
        for body in ["👩‍💻!", "👨‍👩‍👧‍👦", "A\u{200C}B"] {
            let banner = try XCTUnwrap(notif.bannerEvent(lines: ["微信", title, body], policy: policy))
            let bubble = try XCTUnwrap(events([item(title, y: 0.91), item(body)], header: true).first)
            for event in [banner, bubble] {
                XCTAssertEqual((event["context"] as? Event)?["session_name"] as? String, title)
                XCTAssertEqual((event["content"] as? Event)?["text"] as? String, body)
            }
        }
        XCTAssertTrue(texts([item("[草\u{200D}稿] 文本"), item("[图\u{200C}片]", y: 0.5)]).isEmpty)
    }

    func testCachedDisplayNameCleanupRetainsPrivacyOverride() throws {
        let sid = ChatAmbientPolicy.canonicalSessionID(for: room)
        let label = "Synthetic\nRoom\u{E000}"
        policy.sessionDisplayNames[sid] = label
        policy.allowSessions = [sid]
        policy.sessionTiers[label] = "local_only"
        let banner = try XCTUnwrap(notif.bannerEvent(lines: ["微信", room, "合成"], policy: policy))
        let bubble = try XCTUnwrap(events([item("合成")]).first)
        for event in [banner, bubble] {
            XCTAssertEqual((event["context"] as? Event)?["session_name"] as? String, "Synthetic Room")
            XCTAssertEqual((event["privacy"] as? Event)?["tier"] as? String, "local_only")
        }
    }

    private func renderBubbleCanvas(
        bg: (CGFloat, CGFloat, CGFloat),
        bubbleFill: (CGFloat, CGFloat, CGFloat),
        textColor: NSColor,
        bubbles: [(rect: CGRect, lines: [(text: String, x: CGFloat, y: CGFloat)])]
    ) -> CGImage {
        let w = 1200, h = 1000
        let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(red: bg.0, green: bg.1, blue: bg.2, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(red: 0.90, green: 0.90, blue: 0.90, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 320, height: h))
        ctx.setFillColor(red: 0.65, green: 0.65, blue: 0.65, alpha: 1)
        ctx.fill(CGRect(x: 320, y: 180, width: w - 320, height: 3))
        for b in bubbles {
            ctx.setFillColor(red: bubbleFill.0, green: bubbleFill.1, blue: bubbleFill.2, alpha: 1)
            ctx.fill(b.rect)
        }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        ("Fixture Room" as NSString).draw(at: NSPoint(x: 370, y: 915), withAttributes: [
            .font: NSFont.systemFont(ofSize: 34, weight: .medium),
            .foregroundColor: bg.0 < 0.5 ? NSColor.white : NSColor.black,
        ])
        for b in bubbles {
            for ln in b.lines {
                (ln.text as NSString).draw(at: NSPoint(x: ln.x, y: ln.y), withAttributes: [
                    .font: NSFont.systemFont(ofSize: 24, weight: .regular),
                    .foregroundColor: textColor,
                ])
            }
        }
        return ctx.makeImage()!
    }

    func testAdjacentGreenAndPeerBubblesDoNotMergeWhileWrappedBubbleMerges() throws {
        // Two adjacent single-line green bubbles separated by a narrow (~0.025) Light Mode canvas gap
        // plus one 2-line wrapped green bubble below them.
        let lightGreenImg = renderBubbleCanvas(
            bg: (250.0 / 255.0, 250.0 / 255.0, 250.0 / 255.0),
            bubbleFill: (157.0 / 255.0, 242.0 / 255.0, 159.0 / 255.0),
            textColor: .black,
            bubbles: [
                // Bubble 1 (y 730..774), text y ~738..762
                (CGRect(x: 740, y: 730, width: 400, height: 44), [("ALPHA ONE", 760, 738)]),
                // Narrow 12px background gap (718..730); text-to-text gap ~20px (0.020 <= maxGap 0.026!)
                // Bubble 2 (y 674..718), text y ~682..706
                (CGRect(x: 740, y: 674, width: 400, height: 44), [("BRAVO TWO", 760, 682)]),
                // Wrapped single 2-line bubble (y 480..576), solid green between lines
                (CGRect(x: 740, y: 480, width: 400, height: 96), [("CHARLIE LINE ONE", 760, 536), ("CHARLIE LINE TWO", 760, 496)]),
            ]
        )
        let greenEvents = try XCTUnwrap(ocr.recognizeChat(
            lightGreenImg, paneLeft: 0.28, inputFloor: 0.20, window: 1, windowTitle: nil, policy: policy
        )).1
        let greenTexts = greenEvents.compactMap { ($0["content"] as? [String: String])?["text"] }
        XCTAssertEqual(greenTexts, ["ALPHA ONE", "BRAVO TWO", "CHARLIE LINE ONE\nCHARLIE LINE TWO"])

        // Two adjacent Light Mode peer white bubbles (#FFFFFF on #FAFAFA) + one 2-line wrapped white bubble
        let lightPeerImg = renderBubbleCanvas(
            bg: (250.0 / 255.0, 250.0 / 255.0, 250.0 / 255.0),
            bubbleFill: (1.0, 1.0, 1.0),
            textColor: .black,
            bubbles: [
                (CGRect(x: 380, y: 730, width: 400, height: 44), [("PEER ONE", 400, 738)]),
                (CGRect(x: 380, y: 674, width: 400, height: 44), [("PEER TWO", 400, 682)]),
                (CGRect(x: 380, y: 480, width: 400, height: 96), [("PEER WRAP ONE", 400, 536), ("PEER WRAP TWO", 400, 496)]),
            ]
        )
        let peerEvents = try XCTUnwrap(ocr.recognizeChat(
            lightPeerImg, paneLeft: 0.28, inputFloor: 0.20, window: 2, windowTitle: nil, policy: policy
        )).1
        let peerTexts = peerEvents.compactMap { ($0["content"] as? [String: String])?["text"] }
        XCTAssertEqual(peerTexts, ["PEER ONE", "PEER TWO", "PEER WRAP ONE\nPEER WRAP TWO"])

        // Dark Mode peer bubbles (#2C2C2C on #191919) + wrapped dark peer bubble
        let darkPeerImg = renderBubbleCanvas(
            bg: (25.0 / 255.0, 25.0 / 255.0, 25.0 / 255.0),
            bubbleFill: (44.0 / 255.0, 44.0 / 255.0, 44.0 / 255.0),
            textColor: .white,
            bubbles: [
                (CGRect(x: 380, y: 730, width: 400, height: 44), [("DARK ONE", 400, 738)]),
                (CGRect(x: 380, y: 674, width: 400, height: 44), [("DARK TWO", 400, 682)]),
                (CGRect(x: 380, y: 480, width: 400, height: 96), [("DARK WRAP ONE", 400, 536), ("DARK WRAP TWO", 400, 496)]),
            ]
        )
        // Draw dark-mode readable white header title for darkPeerImg
        let darkEvents = try XCTUnwrap(ocr.recognizeChat(
            darkPeerImg, paneLeft: 0.28, inputFloor: 0.20, window: 3, windowTitle: nil, policy: policy
        )).1
        let darkTexts = darkEvents.compactMap { ($0["content"] as? [String: String])?["text"] }
        XCTAssertEqual(darkTexts, ["DARK ONE", "DARK TWO", "DARK WRAP ONE\nDARK WRAP TWO"])

        // Dark Mode green bubbles (#3EB575 on #191919) + wrapped dark green bubble
        let darkGreenImg = renderBubbleCanvas(
            bg: (25.0 / 255.0, 25.0 / 255.0, 25.0 / 255.0),
            bubbleFill: (62.0 / 255.0, 181.0 / 255.0, 117.0 / 255.0),
            textColor: .black,
            bubbles: [
                (CGRect(x: 740, y: 730, width: 400, height: 44), [("DGREEN ONE", 760, 738)]),
                (CGRect(x: 740, y: 674, width: 400, height: 44), [("DGREEN TWO", 760, 682)]),
                (CGRect(x: 740, y: 480, width: 400, height: 96), [("DGREEN WRAP ONE", 760, 536), ("DGREEN WRAP TWO", 760, 496)]),
            ]
        )
        let darkGreenEvents = try XCTUnwrap(ocr.recognizeChat(
            darkGreenImg, paneLeft: 0.28, inputFloor: 0.20, window: 4, windowTitle: nil, policy: policy
        )).1
        let darkGreenTexts = darkGreenEvents.compactMap { ($0["content"] as? [String: String])?["text"] }
        XCTAssertEqual(darkGreenTexts, ["DGREEN ONE", "DGREEN TWO", "DGREEN WRAP ONE\nDGREEN WRAP TWO"])
    }

    func testOCRRecallReplyAttachmentOrderingAndContentHash() throws {
        let obs = [
            item("请帮我周五前发一下 proposal_v2.pdf 2.4 MB", x: 0.1, y: 0.78),
            Item(text: "「Peer：请帮我周五前发一下 proposal_v2.pdf」", x: 0.55, y: 0.66, w: 0.35, h: 0.02, confidence: 0.85, isGreen: true),
            Item(text: "好的，我来整理后发你", x: 0.55, y: 0.635, w: 0.30, h: 0.02, confidence: 0.85, isGreen: true),
            item("你撤回了一条消息", x: 0.38, y: 0.48),
        ]
        let evs = events(obs)
        XCTAssertEqual(evs.count, 3)

        // 1. Request with attachment metadata & deadline hint
        let firstCtx = try XCTUnwrap(evs[0]["context"] as? Event)
        XCTAssertEqual(firstCtx["message_seq"] as? Int, 0)
        XCTAssertEqual(firstCtx["recalled"] as? Bool, false)
        XCTAssertEqual(firstCtx["commitment_stage"] as? String, "request")
        let atts = try XCTUnwrap(firstCtx["attachments"] as? [[String: Any]])
        XCTAssertEqual(atts.first?["name"] as? String, "proposal_v2.pdf")
        XCTAssertEqual(atts.first?["ext"] as? String, "pdf")
        let deadlines = try XCTUnwrap(firstCtx["deadline_hints"] as? [String])
        XCTAssertTrue(deadlines.contains(where: { $0.contains("周五") }))

        // 2. Quoted reply chained via previous_source_id & thread_id
        let secondCtx = try XCTUnwrap(evs[1]["context"] as? Event)
        let firstSid = try XCTUnwrap((evs[0]["provenance"] as? [String: String])?["source_id"])
        XCTAssertEqual(secondCtx["previous_source_id"] as? String, firstSid)
        XCTAssertEqual(secondCtx["thread_id"] as? String, firstCtx["thread_id"] as? String)
        XCTAssertEqual(secondCtx["is_reply"] as? Bool, true)
        XCTAssertEqual(secondCtx["reply_to_sender"] as? String, "Peer")
        XCTAssertEqual(secondCtx["commitment_stage"] as? String, "promise")
        let chash = try XCTUnwrap((evs[1]["provenance"] as? [String: String])?["content_hash"])
        XCTAssertEqual(chash.count, 16)

        // 3. Recall notice flagged explicitly
        let thirdCtx = try XCTUnwrap(evs[2]["context"] as? Event)
        XCTAssertEqual(thirdCtx["recalled"] as? Bool, true)
        XCTAssertEqual(thirdCtx["message_state"] as? String, "recalled")
        XCTAssertEqual(thirdCtx["recall_actor"] as? String, "self")
    }

    func testNotificationRecallAndAttachmentMetadata() throws {
        let recallEv = try XCTUnwrap(notif.bannerEvent(lines: ["微信", room, "\"Alice\"撤回了一条消息"], policy: policy))
        let rCtx = try XCTUnwrap(recallEv["context"] as? Event)
        XCTAssertEqual(rCtx["recalled"] as? Bool, true)
        XCTAssertEqual(rCtx["recall_actor"] as? String, "Alice")

        let fileEv = try XCTUnwrap(notif.bannerEvent(lines: ["微信", room, "[文件] release_plan.xlsx 480 KB"], policy: policy))
        let fCtx = try XCTUnwrap(fileEv["context"] as? Event)
        let atts = try XCTUnwrap(fCtx["attachments"] as? [[String: Any]])
        XCTAssertEqual(atts.first?["name"] as? String, "release_plan.xlsx")
        XCTAssertEqual(atts.first?["size_text"] as? String, "480 KB")
        XCTAssertEqual(((fileEv["provenance"] as? [String: String])?["content_hash"])?.count, 16)
    }

    func testOCRWatchdogAndAsyncTimeoutAndHealthTracker() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("wx-health-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let healthURL = tmpDir.appendingPathComponent("daemon_health.json")
        let tracker = DaemonHealthTracker(healthURL: healthURL)
        let localEngine = EngineManager(dataDir: tmpDir, baseURL: URL(string: "http://127.0.0.1:8765")!, health: tracker)
        let sensor = NativeWeChatOCRSensor(engine: localEngine, isPaused: { false }, onCaptureSummary: { _, _ in })
        sensor.inFlightWatchdogSeconds = 5.0

        // 1. Permission-denied state surfaces explicitly without PII
        let (snapDenied, logLine) = tracker.updatePermissions(screenCapture: false, accessibility: false, paused: false)
        tracker.flushSync()
        XCTAssertEqual(snapDenied.status, "permission_required")
        XCTAssertEqual(snapDenied.lastErrorCode, "tcc_screen_and_accessibility_denied")
        XCTAssertNotNil(logLine)
        let persisted = try JSONSerialization.jsonObject(with: Data(contentsOf: healthURL)) as? [String: Any]
        XCTAssertEqual(persisted?["status"] as? String, "permission_required")

        // 2. Unaccepted pass interrupt clears inFlight immediately (no 18s wedge)
        await sensor.runLifecycleProbeForTesting {}
        XCTAssertFalse(sensor.isCaptureInFlight)

        // 3. Watchdog resets stuck inFlight task cleanly
        sensor.simulateInFlightForTesting(startedAt: 100.0)
        XCTAssertTrue(sensor.isCaptureInFlight)
        XCTAssertFalse(sensor.recoverStaleInFlightIfNeeded(now: 103.0))
        XCTAssertTrue(sensor.recoverStaleInFlightIfNeeded(now: 106.0))
        XCTAssertFalse(sensor.isCaptureInFlight)
        XCTAssertEqual(tracker.snapshot().ocrWatchdogResets, 1)

        // 4. AsyncTimeout rapid-return stress (200 sequential + 50 concurrent -> 0 false cancellations)
        for i in 0..<200 {
            let val: Int = try await AsyncTimeout.run(seconds: 1.0, stage: "fast") { i }
            XCTAssertEqual(val, i)
        }
        let concurrentOk = await withTaskGroup(of: Bool.self, returning: Bool.self) { group in
            for i in 0..<50 {
                group.addTask {
                    (try? await AsyncTimeout.run(seconds: 1.0, stage: "fast_par") { i }) == i
                }
            }
            var allOk = true
            for await ok in group { if !ok { allOk = false } }
            return allOk
        }
        XCTAssertTrue(concurrentOk)

        // 5. AsyncTimeout unblocks stalled async work cleanly
        do {
            let _: Int = try await AsyncTimeout.run(seconds: 0.08, stage: "test_hang") {
                try await Task.sleep(nanoseconds: 5_000_000_000)
                return 42
            }
            XCTFail("Expected CaptureTimeoutError")
        } catch let err as CaptureTimeoutError {
            XCTAssertEqual(err.stage, "test_hang")
        }
    }
}
