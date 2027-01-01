import Foundation
import XCTest
@testable import WeChatConnectorHelper

final class ForegroundSamplingTests: XCTestCase {
    func testShortForegroundVisitGetsSecondChanceAndStopCancelsBothTimers() {
        var samples = 0
        var timers: [Timer] = []
        let sampler = ForegroundSampler(schedule: { timers.append($0) })
        sampler.start { samples += 1 }
        XCTAssertEqual(samples, 1)
        XCTAssertEqual(timers.count, 2)
        guard timers.count == 2 else { return }
        XCTAssertGreaterThan(timers[0].fireDate.timeIntervalSinceNow, 0)
        XCTAssertLessThan(timers[0].fireDate.timeIntervalSinceNow, 1)
        XCTAssertEqual(timers[1].timeInterval, 3)
        timers[0].fire()
        XCTAssertEqual(samples, 2)
        sampler.start { samples += 1 }
        XCTAssertEqual(samples, 3)
        XCTAssertFalse(timers[1].isValid)
        sampler.stop()
        for timer in timers { timer.fire() }
        XCTAssertEqual(samples, 3)
        XCTAssertTrue(timers.allSatisfy { !$0.isValid })
    }

    func testUnreadCountDoesNotChangeMainWindowIdentity() {
        for title in ["", "微信", " 微信(17)", "微信（2）", "WeChat (3)", " WECHAT "] {
            XCTAssertTrue(NativeWeChatOCRSensor.genericWindowTitle(title))
        }
        for title in ["实验室(10)", "微信读书", "🔔", "(18)", "WeChat Test"] {
            XCTAssertFalse(NativeWeChatOCRSensor.genericWindowTitle(title))
        }
    }

    func testUnavailableHeaderAndBodyCountsDoNotRecordContentOrInflateReceipts() throws {
        let tracker = DaemonHealthTracker(healthURL: nil)
        for stage in [DaemonHealthTracker.ReadOutcome.noHeader, .noBody, .noHeader, .noCandidates] {
            tracker.recordRead(stage)
        }
        tracker.recordChatCandidates([
            ["kind": "visible_message", "context": ["bubble_side": "self"],
             "content": ["text": "do-not-copy-this-into-diagnostics"]],
            ["kind": "visible_message", "actor": "peer", "context": ["is_group": true]],
            ["kind": "visible_message", "actor": "unprinted", "context": ["is_group": true]],
            ["kind": "article_read", "context": ["bubble_side": "self"]]
        ])
        let obj = tracker.snapshot().toJSONObject()
        for (k, n) in ["ocr_no_header": 2, "ocr_no_body": 1, "ocr_no_candidates": 4,
                       "ocr_self_candidates": 1, "ocr_group_sender_unknown": 1, "ocr_created": 0] {
            XCTAssertEqual(obj[k] as? Int, n, k)
        }
        let string = String(decoding: try JSONSerialization.data(withJSONObject: obj), as: UTF8.self)
        XCTAssertFalse(string.contains("unprinted"))
        XCTAssertFalse(string.contains("do-not-copy"))
    }

    func testDuplicateFilteredBeforeDeliveryIsCountedOnlyOnItsChannel() async {
        let tracker = DaemonHealthTracker(healthURL: nil)
        let engine = EngineManager(dataDir: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                                   baseURL: URL(string: "http://127.0.0.1:1")!, health: tracker)
        engine.recordCapturedMessage(sid: "test|peer|0", text: "一组测试", kind: "notification_message")
        for kind in ["visible_message", "notification_message"] {
            let n = await engine.ingestBatch([["kind": kind, "context": ["session_id": "test"],
                                              "content": ["text": "一组测试"]]], while: { true })
            XCTAssertEqual(n, 0)
        }
        let obj = tracker.snapshot().toJSONObject()
        for key in ["ocr_duplicate", "notif_duplicate"] { XCTAssertEqual(obj[key] as? Int, 1) }
        XCTAssertEqual(obj["last_delivery_ok_at_ms"] as? Int64, 0)
    }
}
