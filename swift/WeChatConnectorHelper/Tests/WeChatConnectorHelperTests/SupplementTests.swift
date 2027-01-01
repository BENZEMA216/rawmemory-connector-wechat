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
        for key in [side, notice] {
            XCTAssertEqual(try read([key: 1]), .failClosed())
        }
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
        XCTAssertNil(SupplementResult.decode(Data(#"{"status":"ok","created":-1}"#.utf8)))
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
