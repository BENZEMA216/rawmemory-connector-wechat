import XCTest
@testable import WeChatConnectorHelper

// Exercise both producers with the same identity before and after the Hub
// refreshes its list. A spelling in that cache is not a second permission.
extension GroupReviewTests {
    private var variantTitles: [String] {
        ["研发群（核心）", "项目组：2026", "产品，设计", "测试\u{3000}群", "产品×设计", "协作…小组",
         "产品×设计\u{3000}一组"]
    }

    private var exampleBody: NativeWeChatOCRSensor.ObsItem {
        .init(text: "合成排期将在下周确定", x: 0.13, y: 0.52, w: 0.23, h: 0.024,
              confidence: 0.95, isGreen: false)
    }

    private func sensors() throws -> (EngineManager, NativeWeChatNotifSensor, NativeWeChatOCRSensor) {
        let engine = EngineManager(dataDir: root, baseURL: try XCTUnwrap(URL(string: "http://127.0.0.1:1")))
        return (engine, NativeWeChatNotifSensor(engine: engine, isPaused: { false }, onCaptureSummary: { _, _ in }),
                NativeWeChatOCRSensor(engine: engine, isPaused: { false }, onCaptureSummary: { _, _ in }))
    }

    private func scoped(_ title: String, changes: [String: Any] = [:]) throws -> ChatAmbientPolicy {
        let defaults: [String: Any] = [
            "group_recall_enabled": true, "ambient_watch_titles": [title],
            "allow_sessions": [ChatAmbientPolicy.displayTitle(title)], "default_allowed_tier": "shareable",
        ]
        try write(defaults.merging(changes) { _, new in new }, to: ChatAmbientPolicy.canonicalConfigRelativePath)
        return ChatAmbientPolicy.load(from: root)
    }

    private func checkLocal(_ event: [String: Any]?, _ title: String, group: Bool = true,
                            file: StaticString = #filePath, line: UInt = #line) {
        guard let ctx = event?["context"] as? [String: Any], let privacy = event?["privacy"] as? [String: Any]
        else { return XCTFail("missing \(title)", file: file, line: line) }
        XCTAssertEqual(ctx["session_name"] as? String, title, file: file, line: line)
        XCTAssertEqual(ctx["session_id"] as? String, ChatAmbientPolicy.canonicalSessionID(for: title), file: file, line: line)
        XCTAssertEqual(ctx["is_group"] as? Bool, group, file: file, line: line)
        XCTAssertEqual(privacy["tier"] as? String, "local_only", title, file: file, line: line)
        XCTAssertEqual(privacy["locked"] as? Bool, true, title, file: file, line: line)
    }

    func testLiteralTitleSurvivesSnapshotRefreshWithoutInheritingShareability() throws {
        for title in variantTitles {
            let (engine, notif, ocr) = try sensors()
            let sid = ChatAmbientPolicy.canonicalSessionID(for: title)
            let policy = try scoped(title)
            let lines = ["微信", title + " (12)", "Tester: 合成群聊排期记录"]
            checkLocal(notif.bannerEvent(lines: lines, policy: policy), title)
            engine.replaceKnownSessions([(sid: sid, name: title)])
            checkLocal(notif.bannerEvent(lines: lines, policy: policy), title)
            checkLocal(ocr.buildEvents(observations: [exampleBody], paneLeft: 0, overrideTitle: title + "（１２）",
                                       policy: policy, window: 77)?.1.first, title)
            // The DM must stay a DM and carry the literal name so it can veto learning.
            checkLocal(notif.bannerEvent(lines: ["微信", title, "合成单聊排期记录"], policy: policy), title, group: false)
            var restricted = policy
            restricted.sessionTiers = [sid: "redacted"]
            let event = try XCTUnwrap(notif.bannerEvent(lines: lines, policy: restricted))
            XCTAssertEqual((event["privacy"] as? [String: Any])?["tier"] as? String, "redacted")
        }
    }

    func testLiteralWatchDoesNotFollowAliasOrDisplayNameToAnotherRoom() throws {
        for title in variantTitles {
            let sid = ChatAmbientPolicy.canonicalSessionID(for: title)
            let plain = ChatAmbientPolicy.displayTitle(title)
            let cases: [[String: Any]] = [
                ["session_aliases": [sid: "99001@chatroom"], "allow_sessions": ["99001@chatroom"]],
                ["session_display_names": [sid: plain]], ["session_aliases": [sid: "99001@chatroom"]],
            ]
            for change in cases {
                let (_, notif, ocr) = try sensors()
                let policy = try scoped(title, changes: change)
                let lines = ["微信", title + " (12)", "Tester: 合成群聊排期记录"]
                XCTAssertNil(notif.bannerEvent(lines: lines, policy: policy), title)
                XCTAssertNil(ocr.buildEvents(observations: [exampleBody], paneLeft: 0, overrideTitle: title + " (12)",
                                             policy: policy, window: 77), title)
            }
        }
    }

    func testLiteralHeaderObservationsAndOverridesMustAgree() throws {
        for title in variantTitles {
            let (_, _, ocr) = try sensors()
            let policy = try scoped(title)
            var header = NativeWeChatOCRSensor.ObsItem(text: title + " (12)", x: 0.04, y: 0.92, w: 0.25, h: 0.03,
                                                       confidence: 0.95, isGreen: false)
            checkLocal(ocr.buildEvents(observations: [header, exampleBody], paneLeft: 0, overrideTitle: nil,
                                       policy: policy, window: 78)?.1.first, title)
            header.text = ChatAmbientPolicy.displayTitle(title) + " (12)"
            XCTAssertNil(ocr.buildEvents(observations: [header, exampleBody], paneLeft: 0, overrideTitle: title + " (12)",
                                         policy: policy, window: 78), title)
        }
    }

    func testInvisibleWatchesAreNotConsentButJoinedEmojiWork() throws {
        for bad in ["\u{200D}", "\u{200D}\u{200D}", "\u{FE0F}", "\u{200D}研发群", "研发群\u{200D}", "研\u{200D}发"] {
            _ = try scoped(bad)
            XCTAssertFalse(GroupLearning.approved(root), bad.debugDescription)
        }
        for good in ["👨‍👩‍👧‍👦 家庭群", "👩🏽‍💻 协作", "❤️‍🔥 设计"] {
            _ = try scoped(good)
            XCTAssertTrue(GroupLearning.approved(root), good)
        }
    }
}
