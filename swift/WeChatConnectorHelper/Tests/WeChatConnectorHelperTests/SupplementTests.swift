import Foundation
import XCTest
@testable import WeChatConnectorHelper

final class SupplementTests: XCTestCase {
    func testIndependentConsentAndMalformedSettings() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = ChatAmbientPolicy.canonicalConfigURL(in: root)
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        func read(_ extra: [String: Any]) throws -> ChatAmbientPolicy {
            let flags = ["ocr_capture_all_local_only": true, "notif_capture_all_local_only": true] as [String: Any]
            try JSONSerialization.data(withJSONObject: flags.merging(extra) { _, value in value }).write(to: path, options: .atomic)
            return ChatAmbientPolicy.load(from: root, migrateLegacy: false)
        }
        let side = "sidebar_previews_enabled", notice = "notification_catchup_enabled"
        let off = try read([:])
        XCTAssertFalse(off.allowSidebar || off.allowCatchup)
        XCTAssertTrue(try read([side: true]).allowSidebar)
        XCTAssertFalse(try read([side: true]).allowCatchup)
        XCTAssertTrue(try read([notice: true]).allowCatchup)
        XCTAssertFalse(try read([notice: true]).allowSidebar)
        XCTAssertFalse(try read([notice: true, "ambient_notif_enabled": false]).allowCatchup)
        XCTAssertFalse(try read([side: true, "ocr_capture_all_local_only": false]).allowSidebar)
        XCTAssertFalse(try read([notice: true, "default_allowed_tier": "redacted"]).allowCatchup)
        XCTAssertFalse(try read([side: true, "default_allowed_tier": "redacted"]).allowSidebar)
        for key in [side, notice] {
            XCTAssertEqual(try read([key: 1]), .failClosed())
        }

        // Legacy-only config must never enable local supplements, even with opt-in flags set.
        try FileManager.default.removeItem(at: path)
        let legacy = ChatAmbientPolicy.legacyConfigURL(in: root)
        try FileManager.default.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: [
            "ambient_notif_enabled": true,
            "notif_capture_all_local_only": true,
            "notification_catchup_enabled": true,
            "ocr_capture_all_local_only": true,
            "sidebar_previews_enabled": true,
        ]).write(to: legacy, options: .atomic)
        let legacyOnly = ChatAmbientPolicy.load(from: root, migrateLegacy: false)
        XCTAssertFalse(legacyOnly.allowCatchup)
        XCTAssertFalse(legacyOnly.allowSidebar)
        let migrated = ChatAmbientPolicy.load(from: root)
        XCTAssertFalse(migrated.allowSidebar)
        XCTAssertFalse(migrated.allowCatchup)
        let reread = ChatAmbientPolicy.load(from: root)
        XCTAssertFalse(reread.allowSidebar)
        XCTAssertFalse(reread.allowCatchup)

        // Legacy default_allowed_tier == "redacted" overrides canonical supplement scope.
        try JSONSerialization.data(withJSONObject: ["default_allowed_tier": "redacted"]).write(to: legacy, options: .atomic)
        XCTAssertFalse(try read([notice: true]).allowCatchup)
        XCTAssertFalse(try read([side: true]).allowSidebar)
    }

    func testCatchupStartupWakeReattachNoStormOrOverlap() {
        var clock = CatchupSchedule()
        XCTAssertFalse(clock.claim(at: 100, enabled: false, attached: false))
        XCTAssertTrue(clock.claim(at: 100, enabled: true, attached: false))
        XCTAssertFalse(clock.claim(at: 999, enabled: true, attached: true))
        clock.finished(at: 1000, succeeded: true, created: 0)
        XCTAssertFalse(clock.claim(at: 1001, enabled: true, attached: true))
        XCTAssertTrue(clock.claim(at: 1061, enabled: true, attached: true))
        clock.finished(at: 1062, succeeded: true, created: 0)
        XCTAssertFalse(clock.claim(at: 1123, enabled: true, attached: true))
        XCTAssertFalse(clock.claim(at: 1184, enabled: true, attached: false))
        XCTAssertTrue(clock.claim(at: 1245, enabled: true, attached: true))
        clock.finished(at: 1246, succeeded: true, created: 0)
        XCTAssertFalse(clock.claim(at: 1307, enabled: true, attached: true))
        clock.suspend()
        XCTAssertTrue(clock.claim(at: 1308, enabled: true, attached: true))
        clock.finished(at: 1309, succeeded: true, created: 32)
        XCTAssertTrue(clock.claim(at: 1370, enabled: true, attached: true))
        clock.finished(at: 1371, succeeded: false, created: 0)
        XCTAssertFalse(clock.claim(at: 1432, enabled: true, attached: true))
        XCTAssertTrue(clock.claim(at: 2000, enabled: true, attached: true))
    }

    func testCatchupScheduleRetriesTransientBusyWithoutStorm() {
        var clock = CatchupSchedule()
        XCTAssertTrue(clock.claim(at: 100, enabled: true, attached: true))
        clock.finished(at: 101, succeeded: false, created: 0, retry: true)
        // Blocked before 50s steady retry when no wake/reattach occurred.
        XCTAssertFalse(clock.claim(at: 130, enabled: true, attached: true))
        XCTAssertFalse(clock.claim(at: 150, enabled: true, attached: true))
        // Retries promptly at 50s instead of waiting 300s.
        XCTAssertTrue(clock.claim(at: 151, enabled: true, attached: true))
        clock.finished(at: 152, succeeded: false, created: 0, retry: true)
        // Reattach after busy still respects the 30s anti-storm floor (earliest = 182).
        XCTAssertFalse(clock.claim(at: 160, enabled: true, attached: false))
        XCTAssertFalse(clock.claim(at: 170, enabled: true, attached: true))
        XCTAssertTrue(clock.claim(at: 182, enabled: true, attached: true))
        // Real failure still backs off 120s/300s.
        clock.finished(at: 183, succeeded: false, created: 0, retry: false)
        XCTAssertFalse(clock.claim(at: 250, enabled: true, attached: true))
        XCTAssertFalse(clock.claim(at: 482, enabled: true, attached: true))
        XCTAssertTrue(clock.claim(at: 483, enabled: true, attached: true))
    }

    func testAggregateOnly() {
        let h = DaemonHealthTracker(healthURL: nil)
        let sample = Data(#"{"status":"ok","created":5,"extra":"never-log"}"#.utf8)
        guard let result = SupplementResult.decode(sample) else { return XCTFail() }
        h.recordSupplement(.catchup, result)
        h.recordSupplement(.sidebar, .unavailable)
        let counters = h.snapshot().toJSONObject()
        XCTAssertEqual(counters["catchup_created"] as? Int, 5)
        XCTAssertEqual(counters["sidebar_failed"] as? Int, 1)
        XCTAssertFalse(String(describing: counters).contains("never-log"))
        XCTAssertNil(SupplementResult.decode(Data(#"{"status":"ok","created":true}"#.utf8)))
        XCTAssertNil(SupplementResult.decode(Data(#"{"status":"ok","created":1.5}"#.utf8)))
        XCTAssertNil(SupplementResult.decode(Data(#"{"status":"ok","created":-1}"#.utf8)))
    }

    func testSupplementStatusClassificationAndHealthCounters() throws {
        let h = DaemonHealthTracker(healthURL: nil)

        // Non-write statuses stay ok == false (never cached as delivered) without incrementing *_failed.
        for status in ["busy", "disabled", "paused"] {
            let res = try XCTUnwrap(SupplementResult.decode(Data("{\"status\":\"\(status)\",\"created\":0}".utf8)))
            XCTAssertFalse(res.ok, "\(status) must not be treated as delivery success")
            XCTAssertFalse(res.failed, "\(status) must not inflate failure counter")
            XCTAssertEqual(res.retryable, status == "busy")
            h.recordSupplement(.catchup, res)
        }
        var counters = h.snapshot().toJSONObject()
        XCTAssertEqual(counters["catchup_runs"] as? Int, 3)
        XCTAssertNil(counters["catchup_failed"])
        XCTAssertEqual(counters["catchup_status"] as? String, "paused")

        // source_missing decodes cleanly and preserves partial created count as a failure.
        let missing = try XCTUnwrap(SupplementResult.decode(Data(#"{"status":"source_missing","reason":"notification_db_missing","created":2}"#.utf8)))
        XCTAssertFalse(missing.ok)
        XCTAssertTrue(missing.failed)
        XCTAssertFalse(missing.retryable)
        XCTAssertEqual(missing.created, 2)
        h.recordSupplement(.catchup, missing)
        counters = h.snapshot().toJSONObject()
        XCTAssertEqual(counters["catchup_status"] as? String, "source_missing")
        XCTAssertEqual(counters["catchup_created"] as? Int, 2)
        XCTAssertEqual(counters["catchup_failed"] as? Int, 1)

        // ok and unchanged stay successful and non-failing.
        let unchanged = try XCTUnwrap(SupplementResult.decode(Data(#"{"status":"unchanged","created":0}"#.utf8)))
        XCTAssertTrue(unchanged.ok)
        XCTAssertFalse(unchanged.failed)
    }

    func testOnDeviceApprovalRequiredBeforeCatchup() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("rm-approve-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        func writeJSON(_ obj: Any, rel: String) throws {
            let url = root.appendingPathComponent(rel)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: obj)
            try data.write(to: url, options: .atomic)
        }

        // Canonical opt-in omitting default-true ambient_notif_enabled.
        try writeJSON(["version": 1, "enabled": true], rel: "personal_mode.json")
        try writeJSON([
            "enabled": ["rawmemory-connector-wechat": true],
            "daemon_desired": ["rawmemory-connector-wechat": true],
            "privacy_overrides": ["rawmemory-connector-wechat": "shareable"],
        ], rel: "plugins/plugins_state.json")
        try writeJSON([
            "notif_capture_all_local_only": true,
            "notification_catchup_enabled": true,
        ], rel: ChatAmbientPolicy.canonicalConfigRelativePath)
        XCTAssertTrue(LocalSupplement.catchupApproved(in: root))

        // Revoking personal_mode (false, extra key, wrong version) blocks approval.
        try writeJSON(["version": 1, "enabled": false], rel: "personal_mode.json")
        XCTAssertFalse(LocalSupplement.catchupApproved(in: root))
        try writeJSON(["version": 1, "enabled": true, "extra": true], rel: "personal_mode.json")
        XCTAssertFalse(LocalSupplement.catchupApproved(in: root))
        try writeJSON(["version": 1, "enabled": true], rel: "personal_mode.json")
        XCTAssertTrue(LocalSupplement.catchupApproved(in: root))

        // Revoking plugins_state (disabled, daemon_desired false, redacted override, non-bool, missing).
        for badState in [
            ["enabled": ["rawmemory-connector-wechat": false]],
            ["enabled": ["rawmemory-connector-wechat": 1]],
            ["enabled": ["rawmemory-connector-wechat": true], "daemon_desired": ["rawmemory-connector-wechat": false]],
            ["enabled": ["rawmemory-connector-wechat": true], "privacy_overrides": ["rawmemory-connector-wechat": "redacted"]],
        ] as [[String: Any]] {
            try writeJSON(badState, rel: "plugins/plugins_state.json")
            XCTAssertFalse(LocalSupplement.catchupApproved(in: root))
        }
        try fm.removeItem(at: root.appendingPathComponent("plugins/plugins_state.json"))
        XCTAssertFalse(LocalSupplement.catchupApproved(in: root))
        try writeJSON(["enabled": ["rawmemory-connector-wechat": true]], rel: "plugins/plugins_state.json")
        XCTAssertTrue(LocalSupplement.catchupApproved(in: root))

        // Active privacy pause blocks approval.
        let futureMs = Int64(Date().timeIntervalSince1970 * 1000) + 600_000
        try writeJSON(["paused_until_ms": futureMs, "intervals": []], rel: "privacy_pause.json")
        XCTAssertFalse(LocalSupplement.catchupApproved(in: root))
        try fm.removeItem(at: root.appendingPathComponent("privacy_pause.json"))
        XCTAssertTrue(LocalSupplement.catchupApproved(in: root))

        // Explicit ambient_notif_enabled: false or default_allowed_tier: redacted blocks approval.
        try writeJSON([
            "ambient_notif_enabled": false,
            "notif_capture_all_local_only": true,
            "notification_catchup_enabled": true,
        ], rel: ChatAmbientPolicy.canonicalConfigRelativePath)
        XCTAssertFalse(LocalSupplement.catchupApproved(in: root))
        try writeJSON([
            "notif_capture_all_local_only": true,
            "notification_catchup_enabled": true,
            "default_allowed_tier": "redacted",
        ], rel: ChatAmbientPolicy.canonicalConfigRelativePath)
        XCTAssertFalse(LocalSupplement.catchupApproved(in: root))

        // Legacy-only config without canonical file blocks approval.
        let canonicalURL = ChatAmbientPolicy.canonicalConfigURL(in: root)
        try fm.removeItem(at: canonicalURL)
        try writeJSON([
            "ambient_notif_enabled": true,
            "notif_capture_all_local_only": true,
            "notification_catchup_enabled": true,
        ], rel: ChatAmbientPolicy.legacyConfigRelativePath)
        XCTAssertFalse(LocalSupplement.catchupApproved(in: root))
    }

    func testSyntheticNoNetworkChildLaunchAndGuardEnforcement() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("rm-child-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: base) }

        let hub = base.appendingPathComponent("hub")
        let plugin = hub.appendingPathComponent("plugins/rawmemory-connector-wechat")
        let helper = plugin.appendingPathComponent("bin/wechat-connector-helper")
        let scriptsDir = plugin.appendingPathComponent("maintenance")
        let script = scriptsDir.appendingPathComponent("notification_catchup.py")
        let runtimeBin = hub.appendingPathComponent("runtime/bin")
        let pythonReal = runtimeBin.appendingPathComponent("python-real")
        let python = runtimeBin.appendingPathComponent("python")
        let marker = base.appendingPathComponent("invoked.marker")

        for dir in [hub, helper.deletingLastPathComponent(), scriptsDir, runtimeBin] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            XCTAssertEqual(chmod(dir.path, 0o700), 0)
        }
        // Dummy non-executed helper marker file + symlinked synthetic runtime stub (mirrors venv layout).
        try Data("#!/bin/sh\nexit 99\n".utf8).write(to: helper)
        XCTAssertEqual(chmod(helper.path, 0o755), 0)

        let stubPython = """
        #!/bin/sh
        if [ "$1" != "-IB" ] || [ "$3" != "--data-dir" ] || [ "$4" != "\(hub.path)" ]; then
          printf '{"status":"error"}'
          exit 1
        fi
        exec /bin/sh "$2"
        """
        try Data(stubPython.utf8).write(to: pythonReal)
        XCTAssertEqual(chmod(pythonReal.path, 0o755), 0)
        try fm.createSymbolicLink(at: python, withDestinationURL: pythonReal)

        func setStub(_ body: String) throws {
            try Data(body.utf8).write(to: script, options: .atomic)
            XCTAssertEqual(chmod(script.path, 0o644), 0)
        }
        try setStub("printf '{\"status\":\"ok\",\"created\":2}'\nexit 0\n")

        let layout = LocalSupplement.Layout(
            hub: hub, helper: helper, python: python, scriptsDir: scriptsDir, executable: helper
        )

        // Real production guard (.installed) must still reject the temporary hub!
        XCTAssertNil(LocalSupplement.command(.catchup, root: hub))

        // Pinned synthetic layout rejects mismatched root, mismatched executable, and world-writable script.
        XCTAssertNil(LocalSupplement.command(.catchup, root: base, layout: layout))
        let wrongExec = LocalSupplement.Layout(
            hub: hub, helper: helper, python: python, scriptsDir: scriptsDir, executable: base.appendingPathComponent("other")
        )
        XCTAssertNil(LocalSupplement.command(.catchup, root: hub, layout: wrongExec))
        XCTAssertEqual(chmod(script.path, 0o666), 0)
        XCTAssertNil(LocalSupplement.command(.catchup, root: hub, layout: layout))
        XCTAssertEqual(chmod(script.path, 0o644), 0)
        XCTAssertNotNil(LocalSupplement.command(.catchup, root: hub, layout: layout))

        // 1. Successful ok response (exit 0) and exit-1 rejection for ok.
        let okRes = LocalSupplement.perform(.catchup, root: hub, layout: layout) { true }
        XCTAssertEqual(okRes.status, "ok")
        XCTAssertEqual(okRes.created, 2)
        XCTAssertTrue(okRes.ok)
        XCTAssertFalse(okRes.failed)

        try setStub("printf '{\"status\":\"ok\",\"created\":2}'\nexit 1\n")
        XCTAssertEqual(LocalSupplement.perform(.catchup, root: hub, layout: layout) { true }.status, "unavailable")

        // 2. source_missing with partial created=1 and exit 1 preserves status and created count.
        try setStub("printf '{\"status\":\"source_missing\",\"reason\":\"notification_db_missing\",\"created\":1}'\nexit 1\n")
        let missingRes = LocalSupplement.perform(.catchup, root: hub, layout: layout) { true }
        XCTAssertEqual(missingRes.status, "source_missing")
        XCTAssertEqual(missingRes.created, 1)
        XCTAssertFalse(missingRes.ok)
        XCTAssertTrue(missingRes.failed)

        // 3. busy (exit 0) stays ok==false, failed==false, retryable==true; busy (exit 1) rejected.
        try setStub("printf '{\"status\":\"busy\",\"reason\":\"lock_busy\",\"created\":0}'\nexit 0\n")
        let busyRes = LocalSupplement.perform(.catchup, root: hub, layout: layout) { true }
        XCTAssertEqual(busyRes.status, "busy")
        XCTAssertFalse(busyRes.ok)
        XCTAssertFalse(busyRes.failed)
        XCTAssertTrue(busyRes.retryable)

        try setStub("printf '{\"status\":\"busy\",\"reason\":\"lock_busy\",\"created\":0}'\nexit 1\n")
        XCTAssertEqual(LocalSupplement.perform(.catchup, root: hub, layout: layout) { true }.status, "unavailable")

        // 4. Mid-run permission revocation terminates the child and returns unavailable.
        try setStub("exec /bin/sleep 5\n")
        let lock = NSLock()
        var checks = 0
        let revokedRes = LocalSupplement.perform(.catchup, root: hub, layout: layout) {
            lock.withLock { checks += 1; return checks <= 1 }
        }
        XCTAssertEqual(revokedRes.status, "unavailable")

        // 5. CatchupDriver refuses to spawn when on-device approval is absent, and launches once approved.
        try setStub("touch \"\(marker.path)\"\nprintf '{\"status\":\"source_missing\",\"created\":1}'\nexit 1\n")
        let health = DaemonHealthTracker(healthURL: nil)
        let driver = CatchupDriver(layout: layout, sessionAvailable: { true })
        driver.refresh(root: hub, health: health)
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertFalse(fm.fileExists(atPath: marker.path))
        XCTAssertNil(health.snapshot().toJSONObject()["catchup_runs"])

        // Grant proper on-device approvals (canonical opt-in omitting default-true ambient_notif_enabled).
        try JSONSerialization.data(withJSONObject: ["version": 1, "enabled": true])
            .write(to: hub.appendingPathComponent("personal_mode.json"), options: .atomic)
        let pluginsState = hub.appendingPathComponent("plugins/plugins_state.json")
        try JSONSerialization.data(withJSONObject: ["enabled": ["rawmemory-connector-wechat": true]])
            .write(to: pluginsState, options: .atomic)
        let canonical = ChatAmbientPolicy.canonicalConfigURL(in: hub)
        try fm.createDirectory(at: canonical.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: [
            "notif_capture_all_local_only": true,
            "notification_catchup_enabled": true,
        ]).write(to: canonical, options: .atomic)

        driver.refresh(root: hub, health: health)
        let deadline = Date().addingTimeInterval(5.0)
        while (health.snapshot().toJSONObject()["catchup_runs"] as? Int ?? 0) < 1 && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        let snap = health.snapshot().toJSONObject()
        XCTAssertTrue(fm.fileExists(atPath: marker.path))
        XCTAssertEqual(snap["catchup_runs"] as? Int, 1)
        XCTAssertEqual(snap["catchup_status"] as? String, "source_missing")
        XCTAssertEqual(snap["catchup_created"] as? Int, 1)
        XCTAssertEqual(snap["catchup_failed"] as? Int, 1)

        // Fresh driver receiving busy (exit 0) does not increment catchup_failed.
        try setStub("printf '{\"status\":\"busy\",\"created\":0}'\nexit 0\n")
        let busyHealth = DaemonHealthTracker(healthURL: nil)
        let busyDriver = CatchupDriver(layout: layout, sessionAvailable: { true })
        busyDriver.refresh(root: hub, health: busyHealth)
        let busyDeadline = Date().addingTimeInterval(5.0)
        while (busyHealth.snapshot().toJSONObject()["catchup_runs"] as? Int ?? 0) < 1 && Date() < busyDeadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        let busySnap = busyHealth.snapshot().toJSONObject()
        XCTAssertEqual(busySnap["catchup_runs"] as? Int, 1)
        XCTAssertEqual(busySnap["catchup_status"] as? String, "busy")
        XCTAssertNil(busySnap["catchup_failed"])

        // Stopping a live child on screen lock is an expected cancellation.
        try fm.removeItem(at: marker)
        try setStub("touch \"\(marker.path)\"\nexec /bin/sleep 4\n")
        let pausedHealth = DaemonHealthTracker(healthURL: nil)
        let interrupted = CatchupDriver(layout: layout, sessionAvailable: { true })
        interrupted.refresh(root: hub, health: pausedHealth)
        let until = Date().addingTimeInterval(5)
        while !fm.fileExists(atPath: marker.path) && Date() < until { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertTrue(fm.fileExists(atPath: marker.path))
        interrupted.suspend()
        while pausedHealth.snapshot().toJSONObject()["catchup_runs"] == nil && Date() < until {
            Thread.sleep(forTimeInterval: 0.02)
        }
        let stopped = pausedHealth.snapshot().toJSONObject()
        XCTAssertEqual(stopped["catchup_runs"] as? Int, 1)
        XCTAssertEqual(stopped["catchup_status"] as? String, "paused")
        XCTAssertNil(stopped["catchup_failed"])
    }

    func testInactiveRowsNeverUseActiveRoomPermissionsOrResolveAmbiguousNames() throws {
        var p = ChatAmbientPolicy(ocrCaptureAllLocalOnly: true, sidebarPreviewsEnabled: true)
        let host = "com.tencent.xinWeChat"
        XCTAssertTrue(SidebarDelivery.eligible(bundle: host, surface: .chat, title: "微信 (7)", policy: p))
        XCTAssertFalse(SidebarDelivery.eligible(bundle: host, surface: .chat, title: "示例群聊", policy: p))
        XCTAssertFalse(SidebarDelivery.eligible(bundle: host, surface: .favorites, title: "微信", policy: p))
        XCTAssertFalse(SidebarDelivery.eligible(bundle: "com.tencent.flue.WeChatAppEx", surface: .chat, title: "", policy: p))
        let make = { (name: String) in
            SidebarReading(title: name, summary: "会议资料在哪里…", timeLabel: "11:30", unread: 3, truncated: true)
        }
        let rows = ["示例房间", "示例·活动", "重复房间", "重复房间", "测试省略…", "公众号", "服务号", "同名房间"].map(make)
        p.ambientExcludeTitles = ["示例活动"]
        let known = [(sid:"id1",name:"同名房间"), (sid:"id2",name:"同名房间")]
        let bytes = try XCTUnwrap(SidebarDelivery.pack(rows, observed: 10, policy: p, known: known))
        let pack = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let content = try XCTUnwrap(pack["rows"] as? [[String: Any]])
        XCTAssertEqual(content.compactMap { $0["title"] as? String }, ["示例房间"])
        XCTAssertEqual(content.first?["truncated"] as? Bool, true)
        XCTAssertEqual(content.first?["unread"] as? Int, 3)
        XCTAssertNil(content.first?["actor"])
        XCTAssertNil(content.first?["session_id"])
        p.sidebarPreviewsEnabled = false
        XCTAssertNil(SidebarDelivery.pack(rows, observed: 10, policy: p, known: known))
    }

    func testCannotLaunchFromArbitraryDataFolder() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("untrusted")
        XCTAssertNil(LocalSupplement.command(.catchup, root: root))
        XCTAssertNil(LocalSupplement.command(.sidebar, root: root))
        XCTAssertNil(LocalSupplement.command(.archive, root: root))
    }
}
