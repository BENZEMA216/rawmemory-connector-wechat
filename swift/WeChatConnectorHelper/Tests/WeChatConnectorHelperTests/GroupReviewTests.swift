import AppKit
import SwiftUI
import XCTest
@testable import WeChatConnectorHelper

final class GroupReviewTests: XCTestCase {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent(UUID().uuidString)

    override func setUpWithError() throws {
        try super.setUpWithError()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try write(["version": 1, "enabled": true], to: "personal_mode.json")
        try write(["enabled": ["rawmemory-connector-wechat": true]], to: "plugins/plugins_state.json")
        try write(["group_recall_enabled": true, "ocr_capture_all_local_only": true],
                  to: "plugin_configs/rawmemory-connector-wechat.json")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        try super.tearDownWithError()
    }

    func write(_ obj: [String: Any], to name: String) throws {
        let path = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: obj).write(to: path, options: .atomic)
    }

    func testCanonicalGroupOptInAndPrivacyGates() throws {
        let cfg = ChatAmbientPolicy.canonicalConfigURL(in: root)
        XCTAssertTrue(GroupLearning.approved(root))
        XCTAssertFalse(ChatAmbientPolicy().allowGroupRecall)
        try write(["paused": true], to: "privacy_pause.json")
        XCTAssertFalse(GroupLearning.approved(root))
        try FileManager.default.removeItem(at: root.appendingPathComponent("privacy_pause.json"))
        try write(["enabled": ["rawmemory-connector-wechat": true],
                   "privacy_overrides": ["rawmemory-connector-wechat": "redacted"]], to: "plugins/plugins_state.json")
        XCTAssertFalse(GroupLearning.approved(root))
        try write(["enabled": ["rawmemory-connector-wechat": true]], to: "plugins/plugins_state.json")
        try write(["version": 1, "enabled": false], to: "personal_mode.json")
        XCTAssertFalse(GroupLearning.approved(root))
        try write(["version": 1, "enabled": true], to: "personal_mode.json")
        try write(["default_allowed_tier": "redacted"], to: "inbox/chat/chat_allowlist.json")
        XCTAssertFalse(GroupLearning.approved(root))
        try FileManager.default.removeItem(at: cfg)
        try write(["group_recall_enabled": true, "ocr_capture_all_local_only": true],
                  to: "inbox/chat/chat_allowlist.json")
        XCTAssertFalse(ChatAmbientPolicy.load(from: root).allowGroupRecall)
        XCTAssertFalse(GroupLearning.approved(root))
        XCTAssertFalse(try String(contentsOf: cfg, encoding: .utf8).contains("group_recall_enabled"))
        for bad in [1, false, "true", NSNull()] as [Any] {
            try write(["ocr_capture_all_local_only": true, "group_recall_enabled": bad],
                      to: "plugin_configs/rawmemory-connector-wechat.json")
            XCTAssertFalse(GroupLearning.approved(root))
        }
    }

    func page(size: Int = 2, state: String = "inferred", actor: String = "Test Actor",
              width: Int = 32, reason: String = "avatar_anchors") throws -> Data {
        let event: [String: Any] = [
            "actor": actor, "text": String(repeating: "甲", count: width), "state": state,
            "channel": "screen", "at": 1_760_000_000_000, "end": 0,
            "room": "Synthetic room", "routes": ["avatar"], "truncated": false,
            "proof": [], "nearby": [], "reason": reason
        ]
        return try JSONSerialization.data(withJSONObject: [
            "status": "ok", "items": Array(repeating: event, count: size), "total": size,
            "summary": ["confirmed": 0, "inferred": size, "unknown": 0,
                        "links": "ok", "limited": false, "channels": ["screen": size]]
        ])
    }

    func testUnknownNeverDisplaysAnActorOrUnboundedPayload() throws {
        XCTAssertNil(RecallPage.parse(try page(state: "unknown")))
        XCTAssertNil(RecallPage.parse(try page(size: 25)))
        XCTAssertNil(RecallPage.parse(try page(state: "invented")))
        XCTAssertNil(RecallPage.parse(try page(actor: "")))
        XCTAssertNil(RecallPage.parse(try page(width: 1201)))
        XCTAssertNil(RecallPage.parse(Data(count: 524289)))
        let unknown = try XCTUnwrap(RecallPage.parse(try page(state: "unknown", actor: ""))?.items.first)
        XCTAssertEqual(unknown.speaker, "待确认")
        let inferred = try XCTUnwrap(RecallPage.parse(try page())?.items.first)
        XCTAssertEqual(inferred.speaker, "Test Actor（推测）")
        XCTAssertEqual(inferred.explanation, "同群多条独立记录的头像与昵称一致")
    }

    func testPendingExplanationsDoNotImplyAConfirmedIdentity() throws {
        for (reason, term) in [
            ("weak_text", "常见"), ("isolated_avatar", "一条"), ("coarse_sidebar", "时间"),
            ("avatar_collision", "多人"), ("ambiguous_sidebar", "摘要"),
            ("truncated", "截断"), ("duplicate_target", "相同内容"), ("avatar_anchors", "证据不足")
        ] {
            let row = try XCTUnwrap(RecallPage.parse(page(state: "unknown", actor: "", reason: reason))?.items.first)
            XCTAssertTrue(row.explanation.contains(term), reason)
            XCTAssertEqual(row.speaker, "待确认")
        }
    }

    func testInputFeedbackForLongOrMultiTermSearchKeepsOwnerStringsPrivate() {
        XCTAssertNil(RecallSearch(query: "混合 测试 👩‍💻", room: "课题组", sender: "示例 3").validationError)
        XCTAssertNil(RecallSearch(query: String(repeating: "组 ", count: 64)).validationError)
        for query in [RecallSearch(query: (0...12).map(String.init).joined(separator: " ")),
                      RecallSearch(sender: String(repeating: "甲", count: 129)),
                      RecallSearch(room: "示例\u{202e}群")] {
            XCTAssertNotNil(query.validationError)
            XCTAssertFalse(query.validationError?.contains("示例") == true)
        }
    }

    func testPrivateChildDrainsBigReplyAndRejectsRevocationAndScriptSwap() throws {
        let bin = root.appendingPathComponent("bin")
        let py = bin.appendingPathComponent("python")
        let helper = bin.appendingPathComponent("helper")
        let fixture = root.appendingPathComponent("payload")
        let script = root.appendingPathComponent("group_recall.py")
        let output = try page(size: 24, width: 1200)
        XCTAssertGreaterThan(output.count, 65_536)
        try output.write(to: fixture)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try Data().write(to: script)
        try Data().write(to: helper)
        let mock = """
        #!/bin/sh
        [ "$#" -eq 5 ] && [ "$1" = "-IB" ] && [ "$3" = "--data-dir" ] && [ "$5" = "--owner-pipe" ] || exit 1
        /usr/bin/grep -q 'private-fixture-term' || exit 1
        exec /bin/cat "$4/payload"
        """
        try Data(mock.utf8).write(to: py)
        XCTAssertEqual(chmod(py.path, 0o700), 0)
        let layout = LocalSupplement.Layout(hub: root, helper: helper, python: py, scriptsDir: root, executable: helper)
        let request = RecallSearch(query: "private-fixture-term")
        XCTAssertNil(LocalSupplement.recallCommand(root: root))
        let approved = try XCTUnwrap(LocalSupplement.recallCommand(root: root, layout: layout))
        XCTAssertFalse(approved.1.joined().contains(request.query))
        let result = GroupRecallPipe.read(request, root: root, layout: layout) { true }
        XCTAssertEqual(result?.items.count, 24)
        var checks = 0
        XCTAssertNil(GroupRecallPipe.read(request, root: root, layout: layout) {
            checks += 1
            return checks < 4
        })
        XCTAssertGreaterThanOrEqual(checks, 4)
        XCTAssertEqual(chmod(script.path, 0o666), 0)
        XCTAssertNil(GroupRecallPipe.read(request, root: root, layout: layout) { true })
        try FileManager.default.removeItem(at: script)
        try FileManager.default.createSymbolicLink(at: script, withDestinationURL: fixture)
        XCTAssertNil(LocalSupplement.recallCommand(root: root, layout: layout))
    }

    @MainActor func testViewClearsPrivateDataOnLosingScopeAndOnLeave() throws {
        let model = RecallModel(root: root)
        XCTAssertTrue(model.approved)
        model.request = RecallSearch(query: "synthetic", room: "a", sender: "fixture", offset: 24)
        model.page = try XCTUnwrap(RecallPage.parse(try page()))
        model.eraseResults()
        XCTAssertEqual(model.request, RecallSearch())
        XCTAssertNil(model.page)
        try write(["version": 1, "enabled": false], to: "personal_mode.json")
        model.checkAccess()
        XCTAssertFalse(model.approved)
    }

    func testAmbiguousConsentDoesNotAuthorizeNewLearning() throws {
        for (path, raw) in [
            ("plugin_configs/rawmemory-connector-wechat.json",
             #"{"group_recall_enabled":false, "group_recall_\u0065nabled":true, "ocr_capture_all_local_only":true}"#),
            ("personal_mode.json", #"{"version":1,"enabled":false,"enabled":true}"#),
            ("personal_mode.json", #"{"version":1,"enabled":true,"enabled":false}"#),
            ("plugin_configs/rawmemory-connector-wechat.json",
             #"{"group_recall_enabled":true,"group_recall_enabled":false,"ocr_capture_all_local_only":true}"#),
            ("plugins/plugins_state.json",
             #"{"enabled":{"rawmemory-connector-wechat":false,"rawmemory-connector-wechat":true}}"#),
        ] {
            let file = root.appendingPathComponent(path)
            let original = try Data(contentsOf: file)
            try Data(raw.utf8).write(to: file)
            XCTAssertFalse(GroupLearning.approved(root), path)
            try original.write(to: file)
        }
        try write(["modules": ["chat": ["enabled": false]]], to: "builtin_modules_config.json")
        XCTAssertFalse(GroupLearning.approved(root))
        try write(["modules": ["chat": ["enabled": true, "privacy_tier": "redacted"]]],
                  to: "builtin_modules_config.json")
        XCTAssertFalse(GroupLearning.approved(root))
        try write(["modules": ["chat": ["enabled": true]]], to: "builtin_modules_config.json")
        XCTAssertTrue(GroupLearning.approved(root))
    }

    func testApprovalParserHandlesEscapedStringsAndNestedDuplicateFields() {
        XCTAssertNotNil(GroupConsent.unambiguous(Data(#"{"names":["a:b","a\"b",{"ok":true}]}"#.utf8)))
        for input in [#"{"a":[{"b":1,"\u0062":1}]}"#, #"{"opt":true,"opt":false}"#, #"{"opt":true,}"#] {
            XCTAssertNil(GroupConsent.unambiguous(Data(input.utf8)))
        }
    }

    func testSenderHealthHasOnlyClosedCodes() throws {
        let monitor = DaemonHealthTracker(healthURL: nil)
        let rows: [VisibleChat.Row] = ["weak", "missing", "blocked", "layout", "budget", "forbidden_name"].map { key in
            var row = VisibleChat.Row(event: ["context": ["bubble_side": "peer"], "actor": "peer"],
                                      firstBox: .zero, plain: true, avatar: nil)
            row.labelIssue = key
            return row
        }
        monitor.recordLabelIssues(VisibleChat(name: "forbidden_name", sid: "demo", episode: "test", isGroup: true,
                                              tier: "local_only", messages: rows))
        let obj = monitor.snapshot().toJSONObject()
        for reason in ["weak", "missing", "blocked", "layout", "budget", "other"] {
            XCTAssertEqual(obj["ocr_sender_" + reason] as? Int, 1)
        }
        XCTAssertFalse(String(decoding: try JSONSerialization.data(withJSONObject: obj),
                              as: UTF8.self).contains("forbidden_name"))
    }
}


extension GroupReviewTests {
    func testInvalidPauseHistoryAndConfigurationErrorCannotAuthorizeLearning() throws {
        let file = "plugin_configs/rawmemory-connector-wechat.json"
        let valid = ["group_recall_enabled": true, "ocr_capture_all_local_only": true]
        try write(valid.merging(["config_error": true]) { _, new in new }, to: file)
        XCTAssertFalse(GroupLearning.approved(root))
        try write(valid, to: file)
        for bad in [
            #"{"paused_until_ms":0,"intervals":"oops"}"#,
            #"{"paused_until_ms":0,"intervals":[[10,9]]}"#,
            #"{"paused_until_ms":0,"intervals":[[1,10],[5,6]]}"#,
            #"{"paused_until_ms":0,"intervals":[[false,10]]}"#,
            #"{"paused_until_ms":0,"intervals":[[0.1,10]]}"#,
            #"{"paused_until_ms":0,"intervals":[],"archived_intervals":1}"#,
            #"{"paused_until_ms":0,"intervals":[],"archived_intervals":true}"#,
            #"{"archived_intervals":false}"#,
        ] {
            try Data(bad.utf8).write(to: root.appendingPathComponent("privacy_pause.json"), options: .atomic)
            XCTAssertFalse(GroupLearning.approved(root), bad)
        }
        try write(["paused_until_ms": 0, "intervals": [[50, 90]], "archived_intervals": true],
                  to: "privacy_pause.json")
        try write(["paused_until_ms": 0, "intervals": []], to: "privacy_pause_history.json")
        XCTAssertFalse(GroupLearning.approved(root))
        try write(["paused_until_ms": 0, "intervals": [[10, 51]]], to: "privacy_pause_history.json")
        XCTAssertTrue(GroupLearning.approved(root))
        try write(["paused_until_ms": 0, "intervals": [[10, 51]], "archived_intervals": true],
                  to: "privacy_pause_history.json")
        XCTAssertFalse(GroupLearning.approved(root))
    }

    func testUnsafeLearningFileStillAllowsReviewOfDirectEvidence() throws {
        let folder = root.appendingPathComponent("plugin_state/rawmemory-connector-wechat")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("sender_links.json")
        let source = root.appendingPathComponent("other")
        try Data("not a ledger".utf8).write(to: source)
        try FileManager.default.linkItem(at: source, to: file)
        XCTAssertNotNil(GroupConsent.stamp(root, review: true))
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: source)
        XCTAssertNotNil(GroupConsent.stamp(root, review: true))
        XCTAssertTrue(GroupLearning.approved(root))
        XCTAssertEqual(try Data(contentsOf: source), Data("not a ledger".utf8))
    }
}


extension GroupReviewTests {
    func testReviewStaysOpenAcrossAppendsAndInvalidatesOnErasureOrOwnerChanges() throws {
        let file = "plugin_state/rawmemory-connector-wechat/sender_links.json"
        let path = root.appendingPathComponent(file)
        func save(_ salt: String, stamp: Int64) throws {
            let row: [String: Any] = ["key": String(repeating: "e", count: 64),
                                      "avatar": String(repeating: "b", count: 64), "at": stamp]
            try write(["salt": String(repeating: salt, count: 64), "version": 1, "rows": [row]], to: file)
            XCTAssertEqual(chmod(path.path, 0o600), 0)
        }
        func open() throws -> ReviewAccess {
            let stamp = try XCTUnwrap(GroupConsent.stamp(root, review: true))
            return try XCTUnwrap(ReviewAccess(root, expected: stamp))
        }
        try save("a", stamp: 1_750_000_000_000)
        var access = try open()
        XCTAssertEqual(access.check(root), .stable)
        try save("a", stamp: 1_750_000_010_000)
        XCTAssertEqual(access.check(root), .appended)
        XCTAssertEqual(access.check(root), .stable)
        try save("c", stamp: 1_750_000_030_000)
        XCTAssertEqual(access.check(root), .cleared)
        var reopened = try open()
        try FileManager.default.removeItem(at: path)
        XCTAssertEqual(reopened.check(root), .cleared)
        var empty = try open()
        try write(["paused": true], to: "privacy_pause.json")
        XCTAssertEqual(empty.check(root), .revoked)
    }

    func testRestrictionsAcrossCanonicalAndLegacyRoomAliasesOnlyVeto() throws {
        let name = "Sample Lab"
        let sid = ChatAmbientPolicy.canonicalSessionID(for: name)
        let room = (id: sid, title: name)
        let plugin = "plugin_configs/rawmemory-connector-wechat.json"
        try write(["group_recall_enabled": true, "ocr_capture_all_local_only": true,
                   "session_aliases": [sid: "second-synthetic"]], to: plugin)
        XCTAssertTrue(GroupConsent.approved(root, room: room))
        try write(["session_aliases": ["second-synthetic": "third-synthetic"],
                   "session_tiers": ["third-synthetic": "redacted"]], to: "inbox/chat/chat_allowlist.json")
        XCTAssertFalse(GroupConsent.approved(root, room: room))
        XCTAssertTrue(GroupConsent.approved(root, room: ("other-id", "Other group")))
        try write(["ambient_exclude_titles": [name]], to: "inbox/chat/chat_allowlist.json")
        XCTAssertFalse(GroupConsent.approved(root, room: room))
    }
}


extension GroupReviewTests {
    func testPersonalGroupReviewWorksForExactWatchTitlesWithoutGlobalCapture() throws {
        let file = "plugin_configs/rawmemory-connector-wechat.json"
        let title = "Synthetic Lab"
        let sid = ChatAmbientPolicy.canonicalSessionID(for: title)
        let empty: [String: Any] = ["ambient_ocr_enabled": true, "group_recall_enabled": true]
        try write(empty, to: file)
        XCTAssertFalse(GroupLearning.approved(root))
        try write(empty.merging(["ambient_watch_titles": [title]]) { _, new in new }, to: file)
        XCTAssertTrue(GroupLearning.approved(root))
        XCTAssertTrue(GroupConsent.approved(root, room: (sid, title)))
        XCTAssertFalse(GroupConsent.approved(root, room: (sid, "SyntheticLab")))
        XCTAssertFalse(GroupConsent.approved(root, room: ("unrelated-id", title)))
        XCTAssertFalse(GroupConsent.approved(root, room: ("other", "Other")))
        let policy = ChatAmbientPolicy.load(from: root)
        XCTAssertFalse(policy.ocrCaptureAllLocalOnly)
        XCTAssertFalse(policy.allowSidebar)
        XCTAssertFalse(policy.allowCatchup)
        XCTAssertFalse(policy.isTitleAllowedForOCR("Other"))
        XCTAssertTrue(policy.allowsGroupRecall(id: sid, title: title, observed: title + " (12)"))
        XCTAssertFalse(policy.allowsGroupRecall(id: sid, title: title, observed: "SyntheticLab (12)"))
        try write(["ambient_exclude_titles": [title]], to: "inbox/chat/chat_allowlist.json")
        XCTAssertFalse(GroupConsent.approved(root, room: (sid, title)))
    }
}


extension GroupReviewTests {
    func testAlternatePictographIdentifiersNeverBecomeLearningAnchors() throws {
        let title = "Room 🏠☀"
        let sid = ChatAmbientPolicy.canonicalSessionID(for: title)
        let denied = ChatAmbientPolicy.canonicalSessionID(for: title + "\u{FE0F}")
        let plugin = "plugin_configs/rawmemory-connector-wechat.json"
        try write(["group_recall_enabled": true, "ocr_capture_all_local_only": true,
                   "session_tiers": [denied: "redacted"]], to: plugin)
        XCTAssertFalse(GroupConsent.approved(root, room: (sid, title)))
        XCTAssertTrue(GroupConsent.approved(root, room: ("synthetic", "A separate room")))
        try write(["group_recall_enabled": true, "ocr_capture_all_local_only": true,
                   "session_aliases": [denied: "synthetic-id"]], to: plugin)
        try write(["exclude_sessions": ["synthetic-id"]], to: "inbox/chat/chat_allowlist.json")
        XCTAssertFalse(GroupConsent.approved(root, room: ("test@chatroom", title)))
        try write(["exclude_sessions": ["unrelated"]], to: "inbox/chat/chat_allowlist.json")
        XCTAssertTrue(GroupConsent.approved(root, room: ("test@chatroom", "🍏🍉🥕🍓🍐🥝🍅🍊 Market")))
    }

    func testReviewInvalidatesWhenParentPermissionsWidenBetweenQueries() throws {
        let file = "plugin_state/rawmemory-connector-wechat/sender_links.json"
        let path = root.appendingPathComponent(file)
        try write(["salt": String(repeating: "a", count: 64), "version": 1, "rows": []], to: file)
        XCTAssertEqual(chmod(path.path, 0o600), 0)
        let folder = path.deletingLastPathComponent()
        let stamp = try XCTUnwrap(GroupConsent.stamp(root, review: true))
        var access = try XCTUnwrap(ReviewAccess(root, expected: stamp))
        XCTAssertEqual(access.check(root), .stable)
        XCTAssertEqual(chmod(folder.path, 0o775), 0)
        defer { _ = chmod(folder.path, 0o700) }
        XCTAssertEqual(access.check(root), .cleared)
    }
}


extension GroupReviewTests {
    func testScopedFullwidthWatchPreservesOnlyTheObservedSpelling() throws {
        let file = "plugin_configs/rawmemory-connector-wechat.json"
        let titles = ["研发群（核心）", "项目组：2026", "产品，设计", "测试\u{3000}群", "产品×设计", "协作…小组"]
        let engine = EngineManager(dataDir: root, baseURL: try XCTUnwrap(URL(string: "http://127.0.0.1:1")))
        let sensor = NativeWeChatNotifSensor(engine: engine, isPaused: { false }, onCaptureSummary: { _, _ in })
        let ocr = NativeWeChatOCRSensor(engine: engine, isPaused: { false }, onCaptureSummary: { _, _ in })
        let sample = NativeWeChatOCRSensor.ObsItem(text: "样例排期本周确定", x: 0.13, y: 0.52, w: 0.23, h: 0.024,
                                                   confidence: 0.95, isGreen: false)
        for title in titles {
            let sid = ChatAmbientPolicy.canonicalSessionID(for: title)
            try write(["group_recall_enabled": true, "ambient_watch_titles": [title]], to: file)
            let policy = ChatAmbientPolicy.load(from: root)
            XCTAssertTrue(GroupConsent.approved(root, room: (sid, title)), title)
            XCTAssertFalse(GroupConsent.approved(root, room: (sid, ChatAmbientPolicy.displayTitle(title))), title)
            XCTAssertFalse(GroupConsent.approved(root, room: ("other", title)), title)
            let banner = try XCTUnwrap(sensor.bannerEvent(lines: ["微信", title + " (12)", "Sample: 深色测试样例排期"],
                                                         policy: policy), title)
            let ctx = try XCTUnwrap(banner["context"] as? [String: Any])
            XCTAssertEqual(ctx["session_name"] as? String, title)
            XCTAssertEqual(ctx["session_id"] as? String, sid)
            XCTAssertEqual((banner["privacy"] as? [String: Any])?["tier"] as? String, "local_only")
            let row = try XCTUnwrap(ocr.buildEvents(observations: [sample], paneLeft: 0, overrideTitle: title + "（１２）",
                                                    policy: policy, window: 11)?.1.first, title)
            let context = try XCTUnwrap(row["context"] as? [String: Any])
            XCTAssertEqual(context["session_name"] as? String, title)
            XCTAssertEqual(context["session_id"] as? String, sid)
            XCTAssertEqual(context["is_group"] as? Bool, true)
            XCTAssertEqual((row["privacy"] as? [String: Any])?["tier"] as? String, "local_only")
        }
        for title in ["研发群（核心）", "项目组：2026", "产品×设计"] {
            let plain = ChatAmbientPolicy.displayTitle(title)
            try write(["group_recall_enabled": true, "ambient_watch_titles": [plain]], to: file)
            let policy = ChatAmbientPolicy.load(from: root)
            let body = "Sample: 本周测试安排已经确定"
            XCTAssertNil(sensor.bannerEvent(lines: ["微信", title + " (12)", body], policy: policy))
            XCTAssertNil(ocr.buildEvents(observations: [sample], paneLeft: 0, overrideTitle: title + " (12)",
                                         policy: policy, window: 12))
            XCTAssertNotNil(ocr.buildEvents(observations: [sample], paneLeft: 0, overrideTitle: plain + " (12)",
                                            policy: policy, window: 12))
            try write(["group_recall_enabled": true, "ambient_watch_titles": [title]], to: file)
            let exact = ChatAmbientPolicy.load(from: root)
            XCTAssertNil(sensor.bannerEvent(lines: ["微信", plain + " (12)", body], policy: exact))
            XCTAssertNil(ocr.buildEvents(observations: [sample], paneLeft: 0, overrideTitle: plain + " (12)",
                                         policy: exact, window: 13))
        }
        for title in titles {
            let plain = ChatAmbientPolicy.displayTitle(title)
            var policy = ChatAmbientPolicy(groupRecallEnabled: true)
            policy.rawWatchTitles = [title]
            policy.allowSessions = [plain]
            policy.ambientWatchTitles = [ChatAmbientPolicy.canonicalSessionKey(for: plain)]
            policy.defaultAllowedTier = "shareable"
            let banner = try XCTUnwrap(sensor.bannerEvent(lines: ["微信", title + " (12)", "Sample: 群聊记录测试"],
                                                         policy: policy))
            XCTAssertEqual((banner["privacy"] as? [String: Any])?["tier"] as? String, "local_only")
            XCTAssertEqual((banner["context"] as? [String: Any])?["session_name"] as? String, title)
        }
        let broad = ChatAmbientPolicy(ocrCaptureAllLocalOnly: true)
        XCTAssertNil(broad.resolveSession(for: "产品×设计 (12)", knownSessions: []))
        var scoped = ChatAmbientPolicy.load(from: root)
        scoped.allowSessions = ["产品设计"]
        scoped.defaultAllowedTier = "shareable"
        let local = try XCTUnwrap(ocr.buildEvents(observations: [sample], paneLeft: 0,
                                                  overrideTitle: "产品×设计 (12)", policy: scoped, window: 14)?.1.first)
        XCTAssertEqual((local["privacy"] as? [String: Any])?["tier"] as? String, "local_only")
        XCTAssertEqual((local["context"] as? [String: Any])?["session_name"] as? String, "产品×设计")
        for bad in ["研发群（１２）", "A (42)", "测试  群", "\u{202e}名称", "A\0B", "截断…", "🔕", "A\nB"] {
            try write(["group_recall_enabled": true, "ambient_watch_titles": [bad]], to: file)
            XCTAssertFalse(GroupLearning.approved(root))
        }
    }
}
