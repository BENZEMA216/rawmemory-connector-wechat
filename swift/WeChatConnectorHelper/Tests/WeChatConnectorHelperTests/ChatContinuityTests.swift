import AppKit
import XCTest
@testable import WeChatConnectorHelper

/// Generated windows only. No screen recording, Accessibility, or user data.
final class ChatContinuityTests: XCTestCase {
    typealias Sensor = NativeWeChatOCRSensor
    typealias Event = [String: Any]
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    lazy var engine = EngineManager(dataDir: root, baseURL: URL(string: "http://127.0.0.1:1")!)
    lazy var reader = Sensor(engine: engine, isPaused: { false }, onCaptureSummary: { _, _ in })
    let room = "Marble Studio"
    var policy = ChatAmbientPolicy(ocrCaptureAllLocalOnly: true)
    let lines = ["First sample ready", "Second draft checked", "Third review tomorrow"]

    func routed(_ image: CGImage, window: UInt32 = 8, native: String = "WeChat") throws -> Sensor.SurfaceCaptureOutcome {
        try reader.routeCapturedImage(image, surface: .chat, windowTitle: native,
            genericTitle: Sensor.genericWindowTitle(native), paneLeft: 0.28, inputFloor: 0.2, window: window, policy: policy)
    }

    func commit(_ outcome: Sensor.SurfaceCaptureOutcome, file: StaticString = #filePath,
                line: UInt = #line) throws -> [Event] {
        guard case let .produced(_, events, commit) = outcome else {
            XCTFail("No delivery", file: file, line: line)
            return []
        }
        reader.stateLock.withLock { commit() }
        return events
    }

    func text(_ event: Event) -> String { (event["content"] as? Event)?["text"] as? String ?? "" }

    func testSidebarOnlyConfirmsASelectionNeverAName() throws {
        func proof(_ title: String?, _ selected: String, window: UInt32 = 8) throws -> ChatWindowProof {
            ChatWindowProof(try renderChatFixture(lines, header: title, selected: selected),
                            window: window, paneLeft: 0.28, inputFloor: 0.2, nativeTitle: nil)
        }
        let first = try proof(room, "Studio")
        XCTAssertTrue(first.canBridge)
        XCTAssertEqual(try proof(nil, "Studio"), first)
        XCTAssertNotEqual(try proof(nil, "Forest"), first)
        XCTAssertNotEqual(try proof(nil, "Studio", window: 13), first)
        XCTAssertFalse(try proof(nil, "").canBridge)
    }

    func testTemporaryBlankHeaderCanRecoverOnlyTheMissingOrdinaryLine() async throws {
        let anchor = Array(lines.prefix(2))
        let first = try commit(routed(renderChatFixture(anchor, header: room)))
        XCTAssertEqual(first.map(text), anchor)
        let gap = try routed(renderChatFixture(lines, header: nil, offset: -35))
        if case .produced = gap { XCTFail("Unconfirmed room posted") }
        let held = await reader.acknowledge(("blank", gap), window: 8, generation: reader.epoch, permitted: { true })
        XCTAssertEqual(held, 0)
        let events = try commit(routed(renderChatFixture(anchor, header: room, offset: -62)))
        let recovered = events.filter { text($0) == lines.last }
        XCTAssertEqual(recovered.count, 1)
        let privacy = recovered.first?["privacy"] as? Event
        XCTAssertEqual(privacy?["tier"] as? String, "local_only")
        XCTAssertEqual(privacy?["locked"] as? Bool, true)
    }

    func testKnownPeerDoesNotTurnIntoANewAnonymousBubbleOnScroll() throws {
        for dark in [true, false] {
            reader.interrupt()
            let first = try commit(routed(renderChatFixture(lines, header: room, dark: dark)))
            XCTAssertEqual(first.map(text), lines)
            XCTAssertEqual(first.first?["actor"] as? String, "Quartz")
            let next = try commit(routed(renderChatFixture(lines, header: room, offset: 48, hide: 0, dark: dark)))
            let same = try XCTUnwrap(next.first { text($0) == lines[0] })
            XCTAssertEqual(same["actor"] as? String, "Quartz")
            XCTAssertEqual((same["provenance"] as? Event)?["source_id"] as? String,
                           (first.first?["provenance"] as? Event)?["source_id"] as? String)
        }
    }

    func testUnresolvedMemberIsPrivateEvenInAnAllowedRoom() throws {
        policy.allowSessions = [ChatAmbientPolicy.canonicalSessionID(for: room)]
        let row = try XCTUnwrap(commit(routed(renderChatFixture(lines, header: room, hide: 0))).first)
        XCTAssertEqual(row["actor"] as? String, "peer")
        XCTAssertEqual((row["privacy"] as? Event)?["tier"] as? String, "local_only")
        XCTAssertEqual((row["privacy"] as? Event)?["locked"] as? Bool, true)
    }

    func acceptGap(_ image: CGImage, native: String = "WeChat") async throws {
        let outcome = try routed(image, native: native)
        guard case .held = outcome else { return XCTFail("Expected a provisional read") }
        let n = await reader.acknowledge(("fixture", outcome), window: 8, generation: reader.epoch, permitted: { true })
        XCTAssertEqual(n, 0)
    }

    func testBothSidesMustAgreeAndRevisitOfUnchangedPaneIsProcessed() async throws {
        let anchor = try renderChatFixture(Array(lines.prefix(2)), header: room)
        let gap = try renderChatFixture(lines, header: nil)
        let clear = try routed(anchor)
        let other = try renderChatFixture(Array(lines.prefix(2)), header: "Lattice Club")
        let otherSelection = try renderChatFixture(lines, header: nil, selected: "Friends")
        let short = try renderChatFixture([lines[0], lines[2]], header: nil)
        let crossed = try renderChatFixture([lines[1], lines[0], lines[2]], header: nil)
        let same = try renderChatFixture(lines, header: nil)
        for image in [short, crossed, otherSelection] {
            reader.interrupt()
            _ = try commit(clear)
            guard case .noHeader = try routed(image) else { return XCTFail("Unrelated frame accepted") }
        }
        _ = try commit(clear)
        guard case .noHeader = try routed(gap, window: 100) else { return XCTFail("Window mismatch") }
        try await acceptGap(same)
        let batch = try commit(routed(other))
        XCTAssertFalse(batch.map(text).contains(lines[2]))
        XCTAssertTrue(batch.allSatisfy { ($0["context"] as? Event)?["session_name"] as? String == "Lattice Club" })

        reader.interrupt()
        _ = try commit(clear)
        try await acceptGap(gap)
        let one = try renderChatFixture([lines[1]], header: room)
        XCTAssertEqual(try commit(routed(one)).map(text), [lines[1]])
        XCTAssertEqual(try commit(routed(anchor)).map(text), Array(lines.prefix(2)))
    }

    func testHoldHasFiniteTimeAndFrameLimitsAndAbortDropsTheGap() async throws {
        let anchor = try renderChatFixture(Array(lines.prefix(2)), header: room)
        let gap = try renderChatFixture(lines, header: nil)
        var now = 100.0
        reader.uptime = { now }
        for reason in ["interrupt", "timeout", "backward", "policy", "pause", "tombstone", "override"] {
            reader.interrupt()
            now = 100
            _ = try commit(routed(anchor))
            now = 103
            try await acceptGap(gap)
            switch reason {
            case "interrupt": reader.interrupt()
            case "timeout": now = 120
            case "backward": now = 88
            case "policy": policy.notifCaptureAllLocalOnly.toggle()
            default:
                let files = ["pause": "privacy_pause_history.json", "tombstone": "raw/_tombstones.jsonl",
                             "override": "raw/_privacy_overrides.jsonl"]
                let url = root.appendingPathComponent(try XCTUnwrap(files[reason]))
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("{}".utf8).write(to: url)
            }
            XCTAssertEqual(try commit(routed(anchor)).map(text), Array(lines.prefix(2)), reason)
        }
        _ = try commit(routed(anchor))
        try await acceptGap(gap)
        try await acceptGap(gap)
        guard case .noHeader = try routed(gap) else { return XCTFail("Unbounded title cache") }
        try FileManager.default.removeItem(at: root)
    }

    func testNoTitleNoPredecessorNoKnownSessionOrBodyDelivery() async throws {
        let gap = try renderChatFixture(lines, header: nil)
        guard case .noHeader = try routed(gap) else { return XCTFail("Cold read") }
        XCTAssertTrue(engine.snapshotKnownSessions().isEmpty)
        let first = try renderChatFixture(Array(lines.prefix(2)), header: room)
        _ = try commit(routed(first))
        let stale = try routed(gap)
        let gen = reader.epoch
        reader.interrupt()
        let result = await reader.acknowledge(("old", stale), window: 8, generation: gen, permitted: { true })
        XCTAssertNil(result)
        XCTAssertNil(reader.chatHistory)
        _ = try commit(routed(first))
        let denied = try routed(gap)
        let blocked = await reader.acknowledge(("denied", denied), window: 8, generation: reader.epoch, permitted: { false })
        XCTAssertNil(blocked)
        XCTAssertNil(reader.chatHistory?.gap)
        let proof = ChatWindowProof(gap, window: 8, paneLeft: 0.28, inputFloor: 0.2, nativeTitle: nil)
        for miss in HeaderMiss.allCases where miss != .blank && miss != .unreadable {
            guard case .noHeader = try reader.holdMissingTitle(gap, proof: proof, paneLeft: 0.28, inputFloor: 0.2,
                policy: policy, miss: miss) else { return XCTFail("Uncertain name bridged") }
        }
    }

    func testNoPendingTextSurvivesRecallOrPolicyChangesAndRedactionsNeverBuffer() async throws {
        let clear = try renderChatFixture(Array(lines.prefix(2)), header: room)
        let gap = try renderChatFixture(lines, header: nil)
        _ = try commit(routed(clear))
        try await acceptGap(gap)
        policy.ambientExcludeTitles = [ChatAmbientPolicy.canonicalSessionKey(for: room)]
        guard case .noBody = try routed(clear) else { return XCTFail("Exclusion ignored") }
        reader.interrupt()
        policy.ambientExcludeTitles = []
        policy.allowSessions = [room]
        policy.sessionTiers = [room: "redacted"]
        let events = try commit(routed(clear))
        XCTAssertEqual((events[0]["privacy"] as? Event)?["tier"] as? String, "redacted")
        guard case .noHeader = try routed(gap) else { return XCTFail("Redacted gap") }
    }

    func testTitleRestoredWithLineStillVisibleDoesNotAddAnExtraEvent() async throws {
        _ = try commit(routed(renderChatFixture(Array(lines.prefix(2)), header: room)))
        try await acceptGap(renderChatFixture(lines, header: nil))
        let current = try commit(routed(renderChatFixture(lines, header: room)))
        XCTAssertEqual(current.map(text), lines)
        XCTAssertEqual(Set(current.compactMap { ($0["provenance"] as? Event)?["source_id"] as? String }).count, 3)
    }

    func testRenderedAvatarIsStableOnActualBodyCropAndNicknameLoss() throws {
        for dark in [false, true] {
            var tokens = [Sensor.PeerAvatar]()
            for offset in [0, 48] {
                let image = try renderChatFixture(lines, header: room, offset: offset, hide: offset == 0 ? nil : 0, dark: dark)
                let chat = try XCTUnwrap(reader.readChat(image, paneLeft: 0.28, inputFloor: 0.2, window: 8,
                                                       windowTitle: nil, policy: policy, header: nil))
                XCTAssertEqual(chat.messages.count, 3)
                for (i, line) in chat.messages.enumerated() {
                    XCTAssertTrue(line.plain, "row \(i) has actor \(line.actor); dark \(dark), offset \(offset)")
                    if let token = line.avatar { tokens.append(token) }
                    else { XCTFail("row \(i) actor \(line.actor) first line \(line.firstBox), dark \(dark), offset \(offset)") }
                }
            }
            XCTAssertEqual(Set(tokens).count, 1)
        }
    }

    func testLatePeerUsesOriginalReceiptAndTimestampInBothThemes() throws {
        for dark in [false, true] {
            reader.interrupt()
            let first = try commit(routed(renderChatFixture(lines, header: room, hide: 0, dark: dark)))
            XCTAssertEqual(first[0]["actor"] as? String, "peer")
            let image = try renderChatFixture(lines, header: room, offset: -46, dark: dark)
            let after = try commit(routed(image))
            let a = try XCTUnwrap(first[0]["provenance"] as? Event)
            let b = try XCTUnwrap(after[0]["provenance"] as? Event)
            XCTAssertEqual(after[0]["actor"] as? String, "Quartz")
            XCTAssertEqual(a["source_id"] as? String, b["source_id"] as? String)
            XCTAssertEqual(a["locator"] as? String, b["locator"] as? String)
            XCTAssertNotEqual(a["content_hash"] as? String, b["content_hash"] as? String)
            XCTAssertEqual(first[0]["t_start"] as? Int64, after[0]["t_start"] as? Int64)
            XCTAssertEqual((after[1]["context"] as? Event)?["previous_source_id"] as? String, b["source_id"] as? String)
            XCTAssertEqual((after[0]["context"] as? Event)?["sender_evidence"] as? String, "later_label")
            XCTAssertEqual((after[0]["privacy"] as? Event)?["locked"] as? Bool, true)
            let again = try commit(routed(renderChatFixture(lines, header: room, offset: 12, dark: dark)))
            XCTAssertEqual((again[0]["provenance"] as? Event)?["source_id"] as? String, b["source_id"] as? String)
        }
    }

    func testSecondObscuredFrameStillUsesFirstReceipt() throws {
        let first = try commit(routed(renderChatFixture(lines, header: room, hide: 0)))
        _ = try commit(routed(renderChatFixture(lines, header: room, offset: 48, hide: 0)))
        let after = try commit(routed(renderChatFixture(lines, header: room, offset: -46)))
        XCTAssertEqual((after[0]["context"] as? Event)?["sender_evidence"] as? String, "later_label")
        XCTAssertEqual(first[0]["t_start"] as? Int64, after[0]["t_start"] as? Int64)
        XCTAssertTrue(after.allSatisfy { $0["actor"] as? String == "Quartz" })
    }

    func testRecallAfterTitleGapNeverPublishesPendingText() async throws {
        let anchor = Array(lines.prefix(2))
        _ = try commit(routed(renderChatFixture(anchor, header: room)))
        try await acceptGap(renderChatFixture(lines, header: nil))
        let events = try commit(routed(renderChatFixture(anchor, header: room, recall: true)))
        XCTAssertTrue(events.contains { ($0["context"] as? Event)?["recalled"] as? Bool == true })
        XCTAssertFalse(events.map(text).contains(lines[2]))
        XCTAssertNil(reader.chatHistory)
    }

    func testShortReplyCanBeMatchedBesideTwoDistinctiveNeighborsButDoesNotProveARoom() async throws {
        let rows = ["Yep"] + Array(lines.prefix(2))
        _ = try commit(routed(renderChatFixture(rows, header: room)))
        let later = try commit(routed(renderChatFixture(rows, header: room, offset: 48, hide: 0)))
        XCTAssertEqual(later.map(text), rows)
        XCTAssertEqual(later.first?["actor"] as? String, "Quartz")
        XCTAssertEqual((later.first?["context"] as? Event)?["sender_evidence"] as? String, "continuous_bubble")
        let tooFew = try renderChatFixture(Array(rows.prefix(2)) + [lines[2]], header: nil)
        guard case .noHeader = try routed(tooFew) else { return XCTFail("One short reply as second witness") }
    }

    func testConflictingReuseOfAvatarAndChangedAvatarCannotTransferNames() throws {
        for (labels, alternate) in [([1: "Cedar"], nil as Int?), ([:], 0)] {
            reader.interrupt()
            _ = try commit(routed(renderChatFixture(lines, header: room, labels: labels)))
            let later = try commit(routed(renderChatFixture(lines, header: room, offset: 48, hide: 0,
                                                          labels: labels, alternate: alternate)))
            XCTAssertEqual(later.map(text), lines)
            XCTAssertEqual(later.first?["actor"] as? String, "peer")
            XCTAssertEqual((later.first?["context"] as? Event)?["sender_evidence"] as? String, "unknown")
        }
    }

    func testRepeatedTextDoesNotLetAnotherMemberLendAName() throws {
        let rows = lines + [lines[0]]
        let first = try commit(routed(renderChatFixture(rows, header: room, labels: [3: "Cedar"], alternate: 3)))
        XCTAssertEqual(first.map(text), rows)
        let next = try commit(routed(renderChatFixture(rows, header: room, offset: 48, hide: 0,
                                                       labels: [3: "Cedar"], alternate: 3)))
        XCTAssertEqual(next.first?["actor"] as? String, "peer")
        XCTAssertEqual(next.last?["actor"] as? String, "Cedar")
        XCTAssertFalse(next.contains { ($0["context"] as? Event)?["sender_evidence"] as? String == "continuous_bubble" })
    }

    func testSlotReplacementDuringBlankIsNotAnExtraMessage() async throws {
        let changed = [lines[0], "Different middle draft", lines[2]]
        let clear = try renderChatFixture(lines, header: room)
        _ = try commit(routed(clear))
        let gap = try routed(renderChatFixture(changed, header: nil))
        if case .held = gap {
            _ = await reader.acknowledge(("", gap), window: 8, generation: reader.epoch, permitted: { true })
        }
        XCTAssertEqual(try commit(routed(clear)).map(text), lines)
    }

    func testIdleGapExpiresAndAnOldTimerCannotEraseANewerGap() async throws {
        _ = try commit(routed(renderChatFixture(Array(lines.prefix(2)), header: room)))
        let gap = try renderChatFixture(lines, header: nil)
        try await acceptGap(gap)
        let stale = try XCTUnwrap(reader.chatHistory?.gap?.id)
        try await acceptGap(gap)
        let active = try XCTUnwrap(reader.chatHistory?.gap?.id)
        XCTAssertNotEqual(stale, active)
        reader.expireGap(stale, after: 0)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(reader.stateLock.withLock { reader.chatHistory?.gap?.id }, active)
        reader.expireGap(active, after: 0)
        for _ in 0..<100 {
            if reader.stateLock.withLock({ reader.chatHistory == nil }) { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Retained an expired provisional frame")
    }

    func testHoldSkipsSecretsAndNonTextAndDropsOverflow() throws {
        let first = try renderChatFixture(Array(lines.prefix(2)), header: room)
        _ = try commit(routed(first))
        let chat = try XCTUnwrap(reader.readChat(renderChatFixture(lines, header: room),
            paneLeft: 0.28, inputFloor: 0.2, window: 8, windowTitle: nil, policy: policy, header: nil))
        for text in ["验证码 123456", "otp 829 140", "Password = TEST", "bearer fixture",
                     "token=display", "https://example.invalid/test", String(repeating: "x", count: 4097)] {
            var candidate = chat.messages[2]
            candidate.event["content"] = ["text": text]
            XCTAssertFalse(candidate.safeToHold)
        }
        for (n, size) in [(13, 4), (5, 3500)] {
            var history = try XCTUnwrap(reader.chatHistory)
            var large = chat
            large.messages.removeLast()
            for i in 0..<n {
                var candidate = chat.messages[2]
                candidate.event["content"] = ["text": String(repeating: "A", count: size) + String(i)]
                let box = CGRect(x: 0.38, y: 0.54 - 0.03 * Double(i), width: 0.16, height: 0.02)
                large.messages.append(.init(event: candidate.event, firstBox: box, plain: true, avatar: nil))
            }
            XCTAssertFalse(history.hold(large))
            XCTAssertNil(history.gap)
        }
    }
}
