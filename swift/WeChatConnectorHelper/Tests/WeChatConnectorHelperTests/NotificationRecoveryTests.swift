import ApplicationServices
import Foundation
import XCTest
@testable import WeChatConnectorHelper

/// Exercise the real timer, registration decisions and health writer with no live AX or screen access.
final class NotificationRecoveryTests: XCTestCase {
    private typealias Sensor = NativeWeChatNotifSensor

    private final class Fixture {
        var access = false
        var paused = false
        var pid: pid_t? = 42
        var now: TimeInterval = 120
        var results: [AXError] = [.success, .notificationUnsupported, .success]
        var attempts = 0
        var subscriptions = [Sensor.Subscription]()
        let root: URL
        let health: DaemonHealthTracker
        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            health = DaemonHealthTracker(healthURL: root.appendingPathComponent("state/daemon_health.json"))
            try FileManager.default.createDirectory(at: root.appendingPathComponent("plugin_configs"),
                                                    withIntermediateDirectories: true)
            try config()
        }
        func config(_ text: String = #"{"ambient_watch_titles":["Synthetic Room"]}"#) throws {
            try Data(text.utf8).write(to: ChatAmbientPolicy.canonicalConfigURL(in: root), options: .atomic)
        }
        func sensor() -> Sensor {
            let engine = EngineManager(dataDir: root, baseURL: URL(string: "http://127.0.0.1:1")!, health: health)
            return Sensor(
                engine: engine, isPaused: { self.paused }, onCaptureSummary: { _, _ in XCTFail("No real capture") },
                system: .init(
                    accessibility: { self.access }, screenCapture: { true }, uptime: { self.now },
                    centerPID: { self.pid }, subscribe: { pid, _ in
                        self.attempts += 1
                        var replies = self.results
                        let count = Sensor.registerNotifications { _ in replies.removeFirst() }
                        XCTAssertTrue(replies.isEmpty)
                        let lease = Sensor.Subscription(pid: pid, count: count)
                        self.subscriptions.append(lease)
                        return lease
                    }
                )
            )
        }
        func cleanup(_ sensor: Sensor) {
            sensor.stop()
            health.flushSync()
            try? FileManager.default.removeItem(at: root)
        }
    }

    @MainActor
    func testAccessRestoredRegistrationFailureAndRecoveryWithoutDaemonRestart() throws {
        let f = try Fixture()
        let sensor = f.sensor()
        defer { f.cleanup(sensor) }
        sensor.start()
        let denied = f.health.snapshot()
        XCTAssertEqual(denied.notifState, .accessibilityDenied)
        XCTAssertGreaterThan(denied.notifUnavailableSinceMs, 0)
        XCTAssertEqual(denied.lastErrorCode, "tcc_accessibility_denied")
        XCTAssertEqual(f.attempts, 0)
        f.access = true
        f.results = [.failure, .cannotComplete, .notificationUnsupported]
        sensor.recheckAttachment()
        f.health.recordCaptureSuccess(channel: "ocr")
        let failed = f.health.snapshot()
        XCTAssertEqual(failed.status, "degraded")
        XCTAssertEqual(failed.lastErrorCode, "notif_registration_failed")
        XCTAssertEqual(failed.notifState, .registrationFailed)
        XCTAssertFalse(failed.notifAttached)
        XCTAssertEqual(failed.notifUnavailableSinceMs, denied.notifUnavailableSinceMs)
        f.results = [.notificationUnsupported, .success, .cannotComplete]
        sensor.recheckAttachment()
        let attached = f.health.snapshot()
        XCTAssertTrue(attached.notifAttached)
        XCTAssertEqual(attached.notifSubscriptionCount, 1)
        XCTAssertEqual(attached.notifUnavailableSinceMs, 0)
        XCTAssertEqual(attached.lastErrorCode, "")
        XCTAssertEqual(attached.status, "ok")
        XCTAssertEqual(attached.lastNotifAtMs, 0, "subscription must never fabricate captured events")
        XCTAssertEqual(f.attempts, 2)
        f.health.flushSync()
        let saved = try Data(contentsOf: f.root.appendingPathComponent("state/daemon_health.json"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        XCTAssertEqual(json["notif_state"] as? String, "attached")
        XCTAssertEqual(json["notif_subscription_count"] as? Int, 1)
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("Synthetic Room"))
        f.access = false
        sensor.recheckAttachment()
        XCTAssertEqual(f.health.snapshot().notifState, .accessibilityDenied)
        XCTAssertFalse(try XCTUnwrap(f.subscriptions.last).active)
    }

    @MainActor
    func testRebindOnCenterRestartExpiryAndWakeWithoutPollingWindows() throws {
        let f = try Fixture()
        f.access = true
        let sensor = f.sensor()
        defer { f.cleanup(sensor) }
        sensor.start()
        sensor.start()
        sensor.recheckAttachment()
        XCTAssertEqual(f.attempts, 1)
        let first = try XCTUnwrap(f.subscriptions.last)
        f.now += 901
        sensor.recheckAttachment()
        XCTAssertFalse(first.active)
        XCTAssertEqual(f.attempts, 2)
        f.pid = 87
        sensor.recheckAttachment()
        XCTAssertEqual(f.subscriptions.last?.pid, 87)
        XCTAssertEqual(f.attempts, 3)
        f.pid = nil
        sensor.recheckAttachment()
        XCTAssertEqual(f.health.snapshot().notifState, .centerUnavailable)
        XCTAssertTrue(f.subscriptions.allSatisfy { !$0.active })
        f.pid = 87
        sensor.recheckAttachment()
        XCTAssertEqual(f.attempts, 4)
        sensor.stop()
        sensor.recheckAttachment()
        XCTAssertEqual(f.attempts, 4)
        XCTAssertEqual(f.health.snapshot().notifState, .paused)
        XCTAssertTrue(f.subscriptions.allSatisfy { !$0.active })
        sensor.start()
        XCTAssertEqual(f.attempts, 5)
        XCTAssertTrue(f.health.snapshot().notifAttached)
    }

    @MainActor
    func testBriefRevocationBetweenTimerTicksForcesFreshSubscription() throws {
        let f = try Fixture()
        f.access = true
        let sensor = f.sensor()
        defer { f.cleanup(sensor) }
        sensor.start()
        let first = try XCTUnwrap(f.subscriptions.last)
        f.health.updatePermissions(screenCapture: true, accessibility: false, paused: false)
        XCTAssertFalse(f.health.snapshot().notifAttached)
        f.health.updatePermissions(screenCapture: true, accessibility: true, paused: false)
        XCTAssertFalse(f.health.snapshot().notifAttached)
        sensor.recheckAttachment()
        XCTAssertFalse(first.active)
        XCTAssertEqual(f.attempts, 2)
        XCTAssertTrue(f.health.snapshot().notifAttached)
    }

    @MainActor
    func testNoConsentOrPausedNeverMountsAndOldLeaseDies() throws {
        let f = try Fixture()
        let sensor = f.sensor()
        defer { f.cleanup(sensor) }
        try f.config("{}")
        sensor.start()
        XCTAssertEqual(f.health.snapshot().notifState, .noScope)
        XCTAssertEqual(f.health.snapshot().status, "ok")
        f.access = true
        try f.config(#"{"ambient_notif_enabled":false,"notif_capture_all_local_only":true}"#)
        sensor.recheckAttachment()
        XCTAssertEqual(f.health.snapshot().notifState, .disabled)
        try f.config()
        f.paused = true
        sensor.recheckAttachment()
        XCTAssertEqual(f.health.snapshot().notifState, .paused)
        XCTAssertEqual(f.attempts, 0)
        f.paused = false
        sensor.recheckAttachment()
        XCTAssertEqual(f.attempts, 1)
        try f.config("{")
        sensor.recheckAttachment()
        XCTAssertEqual(f.health.snapshot().notifState, .disabled)
        XCTAssertFalse(try XCTUnwrap(f.subscriptions.last).active)
        XCTAssertEqual(f.health.snapshot().notifUnavailableSinceMs, 0)
    }
}
