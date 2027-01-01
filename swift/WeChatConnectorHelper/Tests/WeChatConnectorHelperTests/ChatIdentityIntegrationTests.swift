import CoreGraphics
import XCTest
@testable import WeChatConnectorHelper

/// Only synthetic AX fields and Vision observations. No desktop access or network.
final class ChatIdentityIntegrationTests: XCTestCase {
    private typealias Event = [String: Any]
    private let engine = EngineManager(dataDir: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                                       baseURL: URL(string: "http://localhost")!)
    private lazy var ocr = NativeWeChatOCRSensor(engine: engine, isPaused: { false }, onCaptureSummary: { _, _ in })
    private lazy var banners = NativeWeChatNotifSensor(engine: engine, isPaused: { false }, onCaptureSummary: { _, _ in })
    private var policy = ChatAmbientPolicy(ocrCaptureAllLocalOnly: true, notifCaptureAllLocalOnly: true)
    private let room = "Fixture Studio"
    private let body = "第二版已经画好"

    private func incoming(_ fields: [String]) throws -> Event {
        try XCTUnwrap(banners.bannerEvent(lines: ["微信"] + fields, policy: policy))
    }

    private func bubble(_ title: String) throws -> Event {
        let text = NativeWeChatOCRSensor.ObsItem(text: body, x: 0.13, y: 0.52, w: 0.23, h: 0.024,
                                               confidence: 0.95, isGreen: false)
        return try XCTUnwrap(ocr.buildEvents(observations: [text], paneLeft: 0, overrideTitle: title,
                                             policy: policy, window: 4)?.1.first)
    }

    func testNoSenderIsNotTheGroupAndDoesNotBorrowLastSender() throws {
        let title = "\(room)（19）"
        XCTAssertEqual(try incoming([title, "松树", body])["actor"] as? String, "松树")
        for event in try [incoming([title, body]), incoming([title, room, body]), bubble(title)] {
            XCTAssertEqual(event["actor"] as? String, "peer")
            XCTAssertEqual((event["context"] as? Event)?["is_group"] as? Bool, true)
            XCTAssertEqual((event["content"] as? Event)?["text"] as? String, body)
        }
    }

    func testMutedGroupUsesSameIdentityAndUnknownSenderAcrossSurfaces() throws {
        for title in ["\(room) (16) 🔕", "\(room)（１６）", "\(room) (16)", "\(room)（ １６ ） 🔕"] {
            for event in try [incoming([title, body]), bubble(title)] {
                let ctx = event["context"] as? Event
                XCTAssertEqual(ctx?["is_group"] as? Bool, true, title)
                XCTAssertEqual(ctx?["session_id"] as? String, ChatAmbientPolicy.canonicalSessionID(for: room))
                XCTAssertEqual(event["actor"] as? String, "peer")
            }
        }
    }

    func testUntrustedSpeakerNamesCannotBecomeTheOwner() throws {
        for name in ["self", "我", "SELF", "Ｓｅｌｆ", "s\u{200D}elf"] {
            for event in try [incoming([room, name, body]), incoming([room, "\(name)：\(body)"]),
                              incoming([name, body]), bubble(name)] {
                XCTAssertEqual(event["actor"] as? String, "peer", name)
                XCTAssertEqual((event["content"] as? Event)?["text"] as? String, body)
            }
        }
        for name in ["Self Portrait", "我们", "我画的", "群主画室"] {
            XCTAssertEqual(try incoming([room, name, body])["actor"] as? String, name)
        }
    }

    func testQuotedNameInRecallCannotImpersonateOwnRecall() {
        for notice in ["“你”撤回了一条消息", "\"You\" recalled a message", "“self”撤回了一条消息", "“我”撤回了一条消息"] {
            XCTAssertEqual(WeChatRichContext.parseRecallNotice(notice)?.actor, "peer", notice)
        }
        for notice in ["你撤回了一条消息", "你 撤回了一条消息", "You recalled a message"] {
            XCTAssertEqual(WeChatRichContext.parseRecallNotice(notice)?.actor, "self")
        }
        XCTAssertEqual(WeChatRichContext.parseRecallNotice("“桃花”撤回了一条消息")?.actor, "桃花")
    }

    func testMissingOrRepeatingSubtitleCannotShiftReplyOrCodeIntoActor() throws {
        let title = "\(room) (22)"
        for heading in [title + " 🔕", "\(room)（22）"] {
            let repeated = try incoming([heading, title, "松树：请看清单"])
            XCTAssertEqual(repeated["actor"] as? String, "松树")
            XCTAssertEqual((repeated["content"] as? Event)?["text"] as? String, "请看清单")
        }
        for text in ["「原作者：草稿」\n请看第二版", "回复作者: 先确认", "https://example.invalid/fixture", "09:45 开始"] {
            let event = try incoming([title, text])
            XCTAssertEqual(event["actor"] as? String, "peer")
            XCTAssertEqual((event["content"] as? Event)?["text"] as? String, text)
        }
        let event = try incoming([title, "松树", "桃花：请看草稿"])
        XCTAssertEqual(event["actor"] as? String, "松树")
        XCTAssertEqual((event["content"] as? Event)?["text"] as? String, "桃花：请看草稿")
        XCTAssertEqual(try incoming([room, body])["actor"] as? String, room)
    }

    func testPeerCanTypeTheWordsOfASystemNotice() throws {
        let c = try XCTUnwrap(CGContext(data: nil, width: 1200, height: 800, bitsPerComponent: 8,
                                       bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        c.setFillColor(gray: 0.91, alpha: 1)
        c.fill(CGRect(x: 0, y: 0, width: 1200, height: 800))
        c.setFillColor(gray: 1, alpha: 1)
        c.fill(CGRect(x: 124, y: 300, width: 550, height: 92))
        let buffer = try XCTUnwrap(NativeWeChatOCRSensor.RGBABuffer(cgImage: try XCTUnwrap(c.makeImage())))
        for text in ["你撤回了一条消息", "You recalled a message", "19:30"] {
            let rows: [NativeWeChatOCRSensor.ObsItem] = [
                .init(text: "松果", x: 0.105, y: 0.5, w: 0.055, h: 0.026, confidence: 1, isGreen: false),
                .init(text: text, x: 0.125, y: 0.415, w: 0.38, h: 0.04, confidence: 1, isGreen: false)
            ]
            let events = try XCTUnwrap(ocr.buildEvents(observations: rows, paneLeft: 0, overrideTitle: room + "(16)",
                                                        policy: policy, window: 4, rgba: buffer)?.1)
            XCTAssertEqual(events.count, 1, text)
            XCTAssertEqual(events.first?["actor"] as? String, "松果", text)
            XCTAssertEqual((events.first?["content"] as? Event)?["text"] as? String, text)
            XCTAssertEqual((events.first?["context"] as? Event)?["recalled"] as? Bool, false)
        }
    }

    func testCandidateAccountingHasGroupDenominatorBeforeDedup() {
        let health = DaemonHealthTracker(healthURL: nil)
        let candidates: [Event] = [
            ["kind": "visible_message", "actor": "self", "context": ["is_group": true, "bubble_side": "self"]],
            ["kind": "visible_message", "actor": "known-synthetic", "context": ["is_group": true, "bubble_side": "peer"]],
            ["kind": "visible_message", "actor": "peer", "context": ["is_group": true, "bubble_side": "peer"]],
            ["kind": "visible_message", "actor": "peer", "context": ["is_group": false, "bubble_side": "peer"]],
            ["kind": "notification_message", "actor": "peer", "context": ["is_group": true]]
        ]
        health.recordChatCandidates(candidates)
        let summary = health.snapshot().toJSONObject()
        XCTAssertEqual(summary["ocr_group_peer_candidates"] as? Int, 2)
        XCTAssertEqual(summary["ocr_group_sender_unknown"] as? Int, 1)
        XCTAssertEqual(summary["ocr_self_candidates"] as? Int, 1)
        XCTAssertEqual(summary["ocr_created"] as? Int, 0)
        XCTAssertFalse(String(describing: summary).contains("known-synthetic"))
    }
}
