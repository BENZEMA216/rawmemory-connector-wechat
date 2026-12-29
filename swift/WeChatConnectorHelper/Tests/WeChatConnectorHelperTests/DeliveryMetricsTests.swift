import Foundation
import XCTest
@testable import WeChatConnectorHelper

final class DeliveryMetricsTests: XCTestCase {
    func testReadAndDeliveryCountersStaySeparate() throws {
        let tracker = DaemonHealthTracker(healthURL: nil)
        for read in [DaemonHealthTracker.ReadOutcome.unchanged, .error, .noCandidates] {
            tracker.setOcrInFlight(true)
            tracker.setOcrInFlight(true)
            tracker.recordRead(read)
            tracker.setOcrInFlight(false)
        }
        tracker.recordOutcome(.notification, candidates: 1, created: nil)
        tracker.recordOutcome(.notification, candidates: 1, created: 1)
        tracker.recordOutcome(.ocr, candidates: 3, created: 2)
        tracker.recordOutcome(.ocr, candidates: 1, created: 0)
        tracker.recordOutcome(.ocr, candidates: 1, created: 2)
        tracker.recordOutcome(.ocr, candidates: -1, created: nil)
        let obj = tracker.snapshot().toJSONObject()
        XCTAssertGreaterThan(try XCTUnwrap(obj["last_ocr_attempt_ms"] as? Int64), 0)
        for (key, n) in ["ocr_attempts": 3, "ocr_unchanged": 1, "ocr_read_errors": 1,
                         "ocr_no_candidates": 1, "ocr_candidates": 5, "ocr_created": 2,
                         "ocr_unconfirmed": 1, "notif_candidates": 2, "notif_created": 1,
                         "notif_unconfirmed": 1] {
            XCTAssertEqual(obj[key] as? Int, n, key)
        }
        XCTAssertTrue(JSONSerialization.isValidJSONObject(obj))
    }

    func testOldCompletionCannotCancelReplacementAfterWatchdog() async {
        let tracker = DaemonHealthTracker(healthURL: nil)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let engine = EngineManager(dataDir: dir, baseURL: URL(string: "http://127.0.0.1:1")!, health: tracker)
        let sensor = NativeWeChatOCRSensor(engine: engine, isPaused: { false }, onCaptureSummary: { _, _ in XCTFail() })
        let (started, ready) = AsyncStream<Void>.makeStream()
        let (stop, release) = AsyncStream<Void>.makeStream()
        let fresh = Task {
            await sensor.runLifecycleProbeForTesting {
                ready.yield()
                for await _ in stop { break }
                XCTAssertFalse(Task.isCancelled)
            }
        }
        for await _ in started { break }
        // The synthetic pass is current. Simulate a previous epoch completing.
        sensor.interrupt(onlyIfCurrent: UInt64.max)
        XCTAssertTrue(sensor.isCaptureInFlight)
        release.finish()
        await fresh.value
        XCTAssertFalse(tracker.snapshot().ocrInFlight)
    }
}
