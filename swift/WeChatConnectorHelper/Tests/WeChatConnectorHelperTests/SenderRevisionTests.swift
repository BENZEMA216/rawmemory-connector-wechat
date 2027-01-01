import Foundation
import XCTest
@testable import WeChatConnectorHelper

/// No network. A genuine Hub can also return ambiguous mixed results.
final class SenderRevisionTests: XCTestCase {
    typealias Event = [String: Any]
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var file: URL { root.appendingPathComponent("state/sender_revisions.json") }
    private var controls: ChatControlStamp? { ChatControlStamp(in: root) }
    private func ledger() -> SenderRevisions { SenderRevisions(stateDir: file.deletingLastPathComponent()) }
    private let now: TimeInterval = 1_800_000_000

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    private func row(_ evidence: String?, room: String = "fixture-room", body: String = "An ordinary synthetic reply",
                     actor: String = "Quartz", ordinal: Int = 0, day: String = "20270115") -> Event {
        func id(_ sender: String) -> String {
            let seed = VisibleChat.seed(sid: room, day: day, side: "peer", body: body, sender: sender)
            return "wechat:\(room):ocr:\(VisibleChat.fingerprint(seed, ordinal: ordinal))"
        }
        let anonymous = evidence == "unknown"
        let source = id(anonymous || evidence == "later_label" ? "peer" : actor)
        var ctx: Event = ["session_id": room, "thread_id": "wx_thr_\(room)_\(day)", "is_group": true,
                          "bubble_side": "peer", "recalled": false, "visible_occurrence": ordinal]
        if let evidence { ctx["sender_evidence"] = evidence }
        if evidence == "later_label" { ctx["sender_observation_id"] = id(actor) }
        return ["source": "wechat", "kind": "visible_message", "t_start": Int64(now * 1000),
                "t_end": Int64(now * 1000), "episode_id": "synthetic-episode",
                "actor": anonymous ? "peer" : actor, "context": ctx, "content": ["text": body],
                "privacy": ["tier": "local_only", "locked": true] as Event,
                "provenance": ["connector": "wechat-vision-ocr", "source_id": source, "locator": "fixture-origin"]]
    }

    func testReceiptRequiresNewWholeAcknowledgementInThisProcess() throws {
        let initial = row("unknown")
        let edit = row("later_label")
        var current = ledger()
        XCTAssertEqual(current.prepare([initial], controls: controls, now: now).ordinary.count, 1)
        XCTAssertTrue(current.prepare([edit], controls: controls, now: now).changes.isEmpty)
        for (batch, count) in [([initial], 0), ([initial, row(nil, body: "Another item")], 1)] {
            current.acknowledged(batch, newCount: count)
            XCTAssertTrue(current.prepare([edit], controls: controls, now: now).changes.isEmpty)
        }
        current.acknowledged([initial], newCount: 1)
        XCTAssertTrue(ledger().prepare([edit], controls: controls, now: now).changes.isEmpty)
        XCTAssertTrue(current.prepare([edit, edit], controls: controls, now: now).changes.isEmpty)
        XCTAssertTrue(current.prepare([edit, row(nil)], controls: controls, now: now).changes.isEmpty)
        let authorized = current.prepare([edit], controls: controls, now: now)
        XCTAssertEqual(authorized.changes.count, 1)
        XCTAssertTrue(current.reserveChanges(authorized))
        current.acknowledged([edit], newCount: 0)
        for event in [initial, edit, row(nil), row("continuous_bubble")] {
            let plan = ledger().prepare([event], controls: controls, now: now)
            XCTAssertTrue(plan.ordinary.isEmpty && plan.changes.isEmpty && !plan.unavailable)
        }
        XCTAssertEqual(ledger().prepare([row(nil, actor: "Cedar")], controls: controls, now: now).ordinary.count, 1)
    }

    func testInterveningDeletionCannotTurnUnknownIntoNewNamedRowInAnotherProcess() throws {
        let original = row("unknown")
        var live = ledger()
        let first = live.prepare([original], controls: controls, now: now)
        live.acknowledged(first.ordinary, newCount: 1)
        let prior = try Data(contentsOf: file)
        let old = controls
        try Data("{}".utf8).write(to: root.appendingPathComponent("privacy_pause_history.json"))
        XCTAssertNotEqual(old, controls)
        XCTAssertTrue(live.prepare([row("later_label")], controls: controls, now: now).changes.isEmpty)
        XCTAssertTrue(ledger().prepare([row(nil)], controls: controls, now: now).ordinary.isEmpty)
        let unaffected = [row(nil, room: "different"), row(nil, body: "A different text"),
                          row(nil, ordinal: 1), row(nil, day: "20270116")]
        XCTAssertEqual(ledger().prepare(unaffected, controls: controls, now: now).ordinary.count, unaffected.count)
        XCTAssertEqual(ledger().prepare([row(nil)], controls: controls, now: now + 86400).ordinary.count, 1)
        XCTAssertEqual(prior, try Data(contentsOf: file))
    }

    func testOnlyTheExactLockedOriginalCanBeCompleted() {
        var live = ledger()
        let first = live.prepare([row("unknown")], controls: controls, now: now)
        live.acknowledged(first.ordinary, newCount: 1)
        let edit = row("later_label")
        for change: Event in [
            ["content": ["text": "changed"]], ["actor": "self"], ["actor": "peer"], ["actor": "我"],
            ["t_start": Int64(now * 1000 + 1), "t_end": Int64(now * 1000 + 1)], ["episode_id": "other"],
            ["privacy": ["tier": "shareable", "locked": false] as Event],
            ["privacy": ["tier": "local_only", "locked": false] as Event]
        ] {
            let candidate = edit.merging(change) { _, value in value }
            XCTAssertTrue(live.prepare([candidate], controls: controls, now: now).changes.isEmpty)
        }
        XCTAssertEqual(live.prepare([edit], controls: controls, now: now).changes.count, 1)
    }

    func testStateContainsNoPlaintextAndChangingFilesCannotAuthorizeEdits() throws {
        var live = ledger()
        let initial = live.prepare([row("unknown")], controls: controls, now: now)
        live.acknowledged(initial.ordinary, newCount: 1)
        let fm = FileManager.default
        let attr = try fm.attributesOfItem(atPath: file.path)
        XCTAssertEqual((attr[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let raw = try String(contentsOf: file, encoding: .utf8)
        for field in ["fixture", "ordinary", "Quartz", "episode", "avatar", "peer", "wechat"] {
            XCTAssertFalse(raw.contains(field))
        }
        let elsewhere = root.appendingPathComponent("other")
        try fm.moveItem(at: file, to: elsewhere)
        for mode in ["symlink", "hardlink", "malformed", "oversized"] {
            switch mode {
            case "symlink": try fm.createSymbolicLink(at: file, withDestinationURL: elsewhere)
            case "hardlink": try fm.linkItem(at: elsewhere, to: file)
            case "oversized": try Data(repeating: 32, count: 65537).write(to: file)
            default: try Data("{".utf8).write(to: file)
            }
            let plan = live.prepare([row("later_label"), ["kind": "article_read"]], controls: controls, now: now)
            XCTAssertTrue(plan.unavailable)
            XCTAssertTrue(plan.changes.isEmpty)
            XCTAssertEqual(plan.ordinary.count, 1)
            XCTAssertEqual(try String(contentsOf: elsewhere, encoding: .utf8), raw)
            try fm.removeItem(at: file)
        }
    }

    func testReserveOnlyAtSendAndUndoOnlyAnUnsentRequest() throws {
        let initial = row("unknown")
        let edit = row("later_label")
        var live = ledger()
        let original = live.prepare([initial], controls: controls, now: now)
        live.acknowledged(original.ordinary, newCount: 1)
        let mixed = live.prepare([row("unknown", body: "New ordinary line"), edit], controls: controls, now: now)
        XCTAssertEqual(mixed.changes.count, 1)
        XCTAssertEqual(mixed.ordinary.count, 1)
        // The ordinary request did not leave the process.
        live.releaseUnsent(mixed, changes: false)
        let retry = live.prepare([edit], controls: controls, now: now)
        XCTAssertEqual(retry.changes.count, 1)
        XCTAssertTrue(live.reserveChanges(retry))
        XCTAssertTrue(live.prepare([edit], controls: controls, now: now).changes.isEmpty)
        live.releaseUnsent(retry, changes: true)
        let next = live.prepare([edit], controls: controls, now: now)
        XCTAssertEqual(next.changes.count, 1)
        XCTAssertTrue(live.reserveChanges(next))
        // A response lost after a possible commit must never unlock a cold replay.
        XCTAssertTrue(ledger().prepare([initial, row(nil)], controls: controls, now: now).ordinary.isEmpty)
        let second = live.prepare([row("unknown", body: "Unrelated new row")], controls: controls, now: now)
        XCTAssertEqual(second.ordinary.count, 1)
        let state = try Data(contentsOf: file)
        live.releaseUnsent(next, changes: true)
        XCTAssertEqual(try Data(contentsOf: file), state)
    }

    func testOrdinalChangeCannotUndoWithdrawalOrOverrideEvenAfterRestart() throws {
        for action in ["_tombstones.jsonl", "_privacy_overrides.jsonl"] {
            for ordinal in [0, 1] {
                let raw = root.appendingPathComponent("raw")
                try FileManager.default.createDirectory(at: raw, withIntermediateDirectories: true)
                let initial = row("unknown", ordinal: ordinal)
                var live = ledger()
                let result = live.prepare([initial], controls: controls, now: now)
                live.acknowledged(result.ordinary, newCount: 1)
                try Data("{}".utf8).write(to: raw.appendingPathComponent(action))
                let changed = [row(nil), row(nil, ordinal: 1), row("unknown", ordinal: 1 - ordinal)]
                let cold = ledger().prepare(changed, controls: controls, now: now)
                XCTAssertTrue(cold.ordinary.isEmpty)
                XCTAssertTrue(live.prepare([row("later_label", ordinal: ordinal)], controls: controls, now: now).changes.isEmpty)
                let other = [row(nil, room: "unrelated"), row(nil, body: "A different message")]
                XCTAssertEqual(ledger().prepare(other, controls: controls, now: now).ordinary.count, 2)
                try FileManager.default.removeItem(at: root)
            }
        }
    }

    func testFullLedgerIsReadableAndNewEntriesNeverEvictPriorGuards() throws {
        let batch = (0..<1024).map { row("unknown", body: "row \($0)") }
        let plan = ledger().prepare(batch, controls: controls, now: now)
        XCTAssertEqual(plan.ordinary.count, 1024)
        XCTAssertLessThanOrEqual(try Data(contentsOf: file).count, CaptureBoundary.maxPauseFileBytes)
        let next = ledger().prepare([row("unknown"), row(nil, body: "Unrelated")], controls: controls, now: now)
        XCTAssertTrue(next.unavailable)
        XCTAssertEqual(next.ordinary.count, 1)
        XCTAssertEqual(next.ordinary.first?["actor"] as? String, "Quartz")
    }

    func testDefiniteConnectionFailureLeavesNoGhostUnknown() async throws {
        let unavailableHub = EngineManager(dataDir: root, baseURL: URL(string: "http://127.0.0.1:1")!,
                                           stateDir: file.deletingLastPathComponent())
        let sent = await unavailableHub.ingestBatch([row("unknown")], while: { true })
        XCTAssertNil(sent)
        try Data("{}".utf8).write(to: root.appendingPathComponent("privacy_pause_history.json"))
        XCTAssertEqual(ledger().prepare([row(nil)], controls: controls).ordinary.count, 1)
        var live = ledger()
        let clock = Date().timeIntervalSince1970
        func fresh(_ evidence: String) -> Event {
            let ts = Int64(clock * 1000)
            return row(evidence).merging(["t_start": ts, "t_end": ts]) { _, value in value }
        }
        let retried = live.prepare([fresh("unknown")], controls: controls, now: clock)
        live.acknowledged(retried.ordinary, newCount: 1)
        XCTAssertEqual(live.prepare([fresh("later_label")], controls: controls, now: clock).changes.count, 1)
    }

    func testValidReceiptCannotRetireAnotherActorsObservationOrModifyItsThread() {
        var live = ledger()
        let initial = live.prepare([row("unknown")], controls: controls, now: now)
        live.acknowledged(initial.ordinary, newCount: 1)
        let target = row("later_label")
        let other = row(nil, actor: "Cedar")
        let foreignAlias = (other["provenance"] as? Event)?["source_id"] as? String
        for change: Event in [
            ["sender_observation_id": foreignAlias ?? ""],
            ["visible_occurrence": 1],
            ["thread_id": "wx_thr_fixture-room_20270116"]
        ] {
            var forged = target
            forged["context"] = (target["context"] as? Event)?.merging(change) { _, value in value }
            XCTAssertTrue(live.prepare([forged], controls: controls, now: now).changes.isEmpty)
        }
        XCTAssertEqual(live.prepare([target], controls: controls, now: now).changes.count, 1)
    }

    func testRedactedObservationIsPassedThroughWithNoEditableReceipt() {
        var live = ledger()
        var restricted = row("unknown")
        restricted["privacy"] = ["tier": "redacted", "locked": true] as Event
        let result = live.prepare([restricted], controls: controls, now: now)
        XCTAssertEqual(result.ordinary.count, 1)
        XCTAssertEqual((result.ordinary.first?["privacy"] as? Event)?["tier"] as? String, "redacted")
        live.acknowledged(result.ordinary, newCount: 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(live.prepare([row("later_label")], controls: controls, now: now).changes.isEmpty)
    }
}
