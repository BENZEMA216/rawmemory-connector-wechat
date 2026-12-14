import XCTest
@testable import WeChatConnectorHelper

/// Synthetic Vision observations and AX fields only. Never start a sensor or send a batch.
final class CaptureTextTests: XCTestCase {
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
}
