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

    func testUnreadableOrReservedNicknameDoesNotVetoOrdinaryText() async throws {
        let clear = try renderChatFixture(Array(lines.prefix(2)), header: room)
        _ = try commit(routed(clear))
        try await acceptGap(renderChatFixture(lines, header: nil, labels: [2: "self"]))
        let events = try commit(routed(clear))
        let pending = try XCTUnwrap(events.first { text($0) == lines[2] })
        XCTAssertEqual(pending["actor"] as? String, "peer")
        XCTAssertEqual((pending["privacy"] as? Event)?["tier"] as? String, "local_only")
        XCTAssertEqual((pending["context"] as? Event)?["title_evidence"] as? String, "confirmed_across_gap")
    }

    func testTwoFaintCJKGlyphsCanRecoverOnTheSameTileInBothThemes() async throws {
        let rows = ["今天准备拍日落", "明天开始选照片", "相册最后再排版"]
        for (width, height, pane, point, dark) in [(2000,1600,560,36,false), (3024,1898,718,46,true)] {
            reader.interrupt()
            func step(_ gap: Bool, _ shift: Int) throws -> Sensor.SurfaceCaptureOutcome {
                let img = try renderChatFixture(gap ? rows : Array(rows.prefix(2)), header: gap ? nil : "多彩摄影社",
                    selected: "多彩", offset: shift, hide: shift <= 0 ? 0 : nil, dark: dark,
                    labels: [0: "向日葵", 1: "白月光", 2: "风筝"], layout: (width, height, pane, point))
                return try reader.evaluateFrame(img, surface: .chat, title: "WeChat", width: Double(width) / 2,
                                                window: 8, policy: policy, force: true).1
            }
            let first = try commit(step(false, 0))
            XCTAssertEqual(first.count, 2)
            let n = await reader.acknowledge(("without", try step(true, -28)), window: 8, generation: reader.epoch,
                                              permitted: { true })
            XCTAssertEqual(n, 0)
            let events = try commit(step(false, 12))
            XCTAssertEqual(events.count, 3)
            let third = try XCTUnwrap(events.first { text($0) == rows[2] })
            XCTAssertEqual(third["actor"] as? String, "风筝")
            XCTAssertEqual((third["privacy"] as? Event)?["locked"] as? Bool, true)
        }
    }

    func testConflictingAvatarCannotLendANicknameThroughEitherHeldFrame() async throws {
        for conflictFirst in [true, false] {
            reader.interrupt()
            let first = try commit(routed(renderChatFixture(lines, header: room)))
            XCTAssertEqual(first.first?["actor"] as? String, "Quartz")
            for conflict in [conflictFirst, !conflictFirst] {
                let extra = conflict ? ["Another sample answer"] : []
                let missing = try routed(renderChatFixture(lines + extra, header: nil, hide: 0, labels: [3: "Cedar"]))
                let n = await reader.acknowledge(("", missing), window: 8, generation: reader.epoch, permitted: { true })
                XCTAssertEqual(n, 0)
            }
            XCTAssertEqual(reader.chatHistory?.gap?.count, 2)
            let read = try commit(routed(renderChatFixture(lines, header: room, hide: 0)))
            let firstRow = try XCTUnwrap(read.first { text($0) == lines[0] })
            XCTAssertEqual(firstRow["actor"] as? String, "peer")
            XCTAssertEqual((firstRow["privacy"] as? Event)?["tier"] as? String, "local_only")
        }
    }

    func testExpiredHoldCannotAdvertiseSuccessfulCapture() async throws {
        var t = 100.0
        reader.uptime = { t }
        _ = try commit(routed(renderChatFixture(Array(lines.prefix(2)), header: room)))
        let held = try routed(renderChatFixture(lines, header: nil))
        t += ChatHistory.maxGap + 0.01
        let result = await reader.acknowledge(("x", held), window: 8, generation: reader.epoch, permitted: { true })
        XCTAssertNil(result)
        XCTAssertNil(reader.chatHistory?.gap)
    }

    func testDraftMarkersInBothLanguagesNeverBecomeChat() {
        func obs(_ body: String, _ y: Double) -> Sensor.ObsItem {
            .init(text: body, x: 0.36, y: y, w: 0.22, h: 0.026, confidence: 0.99, isGreen: false)
        }
        let items = [obs(room + " (24)", 0.93), obs("[草稿] not sent", 0.71), obs("[Draft] not sent", 0.60),
                     obs("[DRAFT] not sent", 0.51), obs("Draft the chapter", 0.40)]
        let result = reader.buildEvents(observations: items, paneLeft: 0.28, overrideTitle: nil, policy: policy, window: 8)
        XCTAssertEqual(result?.1.map(text), ["Draft the chapter"])
    }

    func testSelectedRowsDifferingOnlyAtTheirRightEdgeCannotBeBridged() throws {
        let prefix = "Marble Atelier   "
        func proof(_ suffix: String) throws -> ChatWindowProof {
            ChatWindowProof(try renderChatFixture(lines, header: room, selected: prefix + suffix),
                            window: 8, paneLeft: 0.28, inputFloor: 0.2, nativeTitle: nil)
        }
        let a = try proof("A"), b = try proof("B")
        XCTAssertTrue(a.canBridge)
        XCTAssertNotEqual(a, b)
    }

    func testRevealedFirstOrLastLineOfAMultilineMessageWinsEvenAfterTwoMisses() throws {
        let clear = try renderChatFixture(lines, header: room)
        let header = try XCTUnwrap(reader.readChatHeader(clear, paneLeft: 0.28))
        let sample = try XCTUnwrap(reader.readChat(clear, paneLeft: 0.28, inputFloor: 0.2, window: 8,
                                                  windowTitle: nil, policy: policy, header: header))
        _ = try commit(routed(renderChatFixture(Array(lines.prefix(2)), header: room)))
        let confirmed = try XCTUnwrap(reader.chatHistory)
        for firstClipped in [true, false] {
            for plain in [true, false] {
                var live = confirmed
                XCTAssertTrue(live.hold(sample))
                var short = sample
                let old = short.messages.removeLast()
                XCTAssertTrue(live.hold(short))
                var body = try XCTUnwrap(old.event["content"] as? Event)
                let extra = plain ? "Second visible line" : "document.pdf"
                body["text"] = firstClipped ? extra + "\n" + old.body : old.body + "\n" + extra
                let newLine = old.firstBox.offsetBy(dx: 0, dy: old.firstBox.height * (firstClipped ? 1.3 : -1.3))
                let revised = old.event.merging(["content": body]) { _, value in value }
                short.messages.append(.init(event: revised, firstBox: firstClipped ? newLine : old.firstBox,
                                            plain: plain, avatar: nil, fullBox: newLine.union(old.firstBox)))
                live.recover(into: &short, next: .init(short))
                XCTAssertEqual(short.messages.count, 3)
                XCTAssertFalse(short.messages.contains(where: { $0.body == old.body }))
            }
        }
    }

    func testSameReplyOnBothSidesPreservesEachSpeaker() throws {
        let clear = try renderChatFixture(lines, header: room)
        let sample = try XCTUnwrap(reader.readChat(clear, paneLeft: 0.28, inputFloor: 0.2, window: 8,
                                                  windowTitle: nil, policy: policy, header: nil))
        _ = try commit(routed(renderChatFixture(Array(lines.prefix(2)), header: room)))
        var live = try XCTUnwrap(reader.chatHistory)
        XCTAssertTrue(live.hold(sample))
        var next = sample
        var own = next.messages.removeLast()
        own.event["actor"] = "self"
        own.context["bubble_side"] = "self"
        let box = CGRect(x: 0.74, y: 0.27, width: 0.14, height: 0.024)
        next.messages.append(.init(event: own.event, firstBox: box, plain: true, avatar: nil))
        live.recover(into: &next, next: .init(next))
        XCTAssertEqual(next.messages.filter { $0.body == own.body }.map(\.actor), ["Quartz", "self"])
    }

    func testSingleDistinctiveBubbleWithTwoConfirmedTitlesCanRecoverANickname() throws {
        for dark in [false, true] {
            reader.interrupt()
            let row = [lines[0]]
            let first = try commit(routed(renderChatFixture(row, header: room, hide: 0, dark: dark)))
            let revealed = try commit(routed(renderChatFixture(row, header: room, offset: -32, dark: dark)))
            XCTAssertEqual((revealed[0]["context"] as? Event)?["sender_evidence"] as? String, "later_label")
            XCTAssertEqual((first[0]["provenance"] as? Event)?["source_id"] as? String,
                           (revealed[0]["provenance"] as? Event)?["source_id"] as? String)
            let hidden = try commit(routed(renderChatFixture(row, header: room, hide: 0, dark: dark)))
            XCTAssertEqual(hidden[0]["actor"] as? String, "Quartz")
            guard case .noHeader = try routed(renderChatFixture(row, header: nil, dark: dark)) else {
                return XCTFail("One message cannot prove a missing group title")
            }
        }
    }

    func testSingleBubbleNeverUsesATinyReplyBigJumpOrChangedAvatarAsProof() throws {
        for (body, delta, flipped) in [("Yep", 0, false), (lines[0], 360, false), (lines[0], 12, true)] {
            reader.interrupt()
            _ = try commit(routed(renderChatFixture([body], header: room)))
            let now = try commit(routed(renderChatFixture([body], header: room, offset: delta, hide: 0,
                                                          alternate: flipped ? 0 : nil)))
            XCTAssertEqual(now[0]["actor"] as? String, "peer")
            XCTAssertEqual((now[0]["context"] as? Event)?["sender_evidence"] as? String, "unknown")
        }
    }

    func testExpiredTitleRecoveryIsNeverSubmittedToDelayedDelivery() async throws {
        var t = 400.0
        reader.uptime = { t }
        let viewport = try renderChatFixture(Array(lines.prefix(2)), header: room)
        _ = try commit(routed(viewport))
        t += 3
        try await acceptGap(renderChatFixture(lines, header: nil))
        t += 3
        let prepared = try routed(viewport)
        // Release the original proof before a busy delivery queue opens.
        t += 15
        var checks = 0
        let result = await reader.acknowledge(("delayed", prepared), window: 8, generation: reader.epoch,
                                              permitted: { checks += 1; return true })
        XCTAssertNil(result)
        XCTAssertEqual(checks, 1, "Should reject before EngineManager is invoked")
    }

    func testPixelConfirmedSeparatorCanMaintainLocalIdentityButCannotGrantSharing() async throws {
        for name in [#"H\tPlan-读书室"#, "Alpha · Beta"] {
            reader.interrupt()
            let sid = ChatAmbientPolicy.canonicalSessionID(for: name)
            policy.allowSessions = [sid]
            let two = Array(lines.prefix(2))
            let clear = try renderChatFixture(two, header: name, hide: 0)
            let head = try XCTUnwrap(reader.readChatHeader(clear, paneLeft: 0.28))
            XCTAssertTrue(head.inferredSeparator)
            let first = try commit(routed(clear))
            XCTAssertEqual(first.count, 2)
            XCTAssertTrue(first.allSatisfy { ($0["privacy"] as? Event)?["tier"] as? String == "local_only" })
            XCTAssertTrue(reader.chatHistory?.page.anchors.first?.avatar != nil)
            try await acceptGap(renderChatFixture(lines, header: nil, offset: -20, hide: 0))
            let next = try commit(routed(renderChatFixture(two, header: name, offset: -34)))
            XCTAssertEqual(next.count, 3)
            let changed = try XCTUnwrap(next.first { text($0) == lines[0] })
            XCTAssertEqual((changed["context"] as? Event)?["sender_evidence"] as? String, "later_label")
            XCTAssertTrue(next.allSatisfy { ($0["privacy"] as? Event)?["tier"] as? String == "local_only" })
            XCTAssertTrue(next.allSatisfy { ($0["privacy"] as? Event)?["locked"] as? Bool == true })
        }
    }

    func testPixelConfirmedTitleCannotBridgeWithoutSecondWitnessOrIntoPlainRoom() async throws {
        let dotted = "Alpha · Beta"
        let two = Array(lines.prefix(2))
        let noWitness = try renderChatFixture(two, header: dotted, selected: "")
        _ = try commit(routed(noWitness))
        XCTAssertNil(reader.chatHistory)
        reader.interrupt()
        _ = try commit(routed(renderChatFixture(two, header: dotted)))
        try await acceptGap(renderChatFixture(lines, header: nil))
        let normal = try commit(routed(renderChatFixture(two, header: "AlphaBeta")))
        XCTAssertEqual(normal.map(text), two)
        reader.interrupt()
        policy.workbenchExclusions = [ChatAmbientPolicy.canonicalSessionID(for: dotted)]
        let rejected = try routed(renderChatFixture(lines, header: dotted))
        if case .produced = rejected { XCTFail("An excluded conversation generated a delivery") }
        XCTAssertNil(reader.chatHistory)
    }

    func testSecondClearObservationSupersedesBoundaryButNeverTheReverse() throws {
        let two = Array(lines.prefix(2))
        let view = try renderChatFixture(two, header: room)
        _ = try commit(routed(view))
        let confirmed = try XCTUnwrap(reader.chatHistory)
        let full = try XCTUnwrap(reader.readChat(renderChatFixture(lines, header: room), paneLeft: 0.28, inputFloor: 0.2,
                                                window: 8, windowTitle: nil, policy: policy, header: nil))
        var boundary = full
        boundary.messages[2].touchesBoundary = true
        for (first, second) in [(boundary, full), (full, boundary), (boundary, boundary)] {
            var live = confirmed
            XCTAssertTrue(live.hold(first))
            XCTAssertTrue(live.hold(second))
            var restored = full
            restored.messages.removeLast()
            live.recover(into: &restored, next: .init(restored))
            let complete = !first.messages[2].touchesBoundary || !second.messages[2].touchesBoundary
            XCTAssertEqual(restored.messages.filter { $0.body == lines[2] }.count, complete ? 1 : 0)
        }
    }

    func testUnrelatedMultilineLinkCannotReissueAGroupMemberUnderANewID() throws {
        policy.allowSessions = [ChatAmbientPolicy.canonicalSessionID(for: room)]
        let masked = try renderChatFixture(lines, header: room, hide: 0)
        let shown = try renderChatFixture(lines, header: room, offset: 20)
        func read(_ img: CGImage, clipped: Bool) throws -> VisibleChat {
            var chat = try XCTUnwrap(reader.readChat(img, paneLeft: 0.28, inputFloor: 0.2, window: 8,
                                                   windowTitle: nil, policy: policy, header: nil))
            chat.protectUnresolved()
            var item = chat.messages[2].event
            item["content"] = ["text": clipped ? "Review the guide" : "Review the guide\nhttps://example.invalid/guide"]
            let box = CGRect(x: 0.38, y: clipped ? 0.218 : 0.2305, width: 0.18, height: 0.024)
            chat.messages.append(.init(event: item, firstBox: box, plain: clipped, avatar: nil,
                                      fullBox: clipped ? box : box.union(box.offsetBy(dx: 0, dy: -0.034)),
                                      touchesBoundary: clipped))
            return chat
        }
        let proof = ChatWindowProof(masked, window: 8, paneLeft: 0.28, inputFloor: 0.2, nativeTitle: nil)
        let header = try XCTUnwrap(reader.readChatHeader(masked, paneLeft: 0.28))
        let initial = try commit(reader.prepareChat(read(masked, clipped: false), proof: proof, policy: policy, header: header))
        var held = try XCTUnwrap(reader.chatHistory)
        XCTAssertTrue(try held.hold(read(masked, clipped: false)))
        var afterGap = try read(shown, clipped: true)
        var restored = ChatHistory.Page(afterGap)
        XCTAssertNil(held.bridge(restored), "A conflicting missing line still blocks title-based recovery")
        held.reconcileSenders(in: &afterGap, next: &restored)
        XCTAssertEqual(afterGap.messages[0].context["sender_evidence"] as? String, "later_label")
        let next = try commit(reader.prepareChat(read(shown, clipped: true), proof: proof, policy: policy, header: header))
        XCTAssertEqual((next[0]["context"] as? Event)?["sender_evidence"] as? String, "later_label")
        XCTAssertEqual((initial[0]["provenance"] as? Event)?["source_id"] as? String,
                       (next[0]["provenance"] as? Event)?["source_id"] as? String)
        XCTAssertEqual((next[0]["privacy"] as? Event)?["tier"] as? String, "local_only")
    }

    func testShortReplyDoesNotBreakTrackingOfAdjacentLongMessage() throws {
        // Adding a one-word reply to an otherwise trackable frame used to
        // create a fresh named copy when the first speaker became visible.
        for (index, dark) in [(0, true), (1, false)] {
            reader.interrupt()
            let rows = index == 0 ? [lines[0], "Yep"] : ["Yep", lines[0]]
            let first = try commit(routed(renderChatFixture(rows, header: room, hide: index, dark: dark)))
            let next = try commit(routed(renderChatFixture(rows, header: room, offset: -32, dark: dark)))
            XCTAssertEqual(first.map(text), rows)
            XCTAssertEqual(next.map(text), rows)
            let original = try XCTUnwrap(first.first { text($0) == lines[0] })
            let revealed = try XCTUnwrap(next.first { text($0) == lines[0] })
            XCTAssertEqual(original["actor"] as? String, "peer")
            XCTAssertEqual(revealed["actor"] as? String, "Quartz")
            XCTAssertEqual((revealed["context"] as? Event)?["sender_evidence"] as? String, "later_label")
            XCTAssertEqual((revealed["provenance"] as? Event)?["source_id"] as? String,
                           (original["provenance"] as? Event)?["source_id"] as? String)
            XCTAssertEqual((revealed["privacy"] as? Event)?["locked"] as? Bool, true)
            let back = try commit(routed(renderChatFixture(rows, header: room, hide: index, dark: dark)))
            XCTAssertEqual(back.first { text($0) == lines[0] }?["actor"] as? String, "Quartz")
        }
    }

    func testShortReplyNeverEstablishesTitleOrLendsItsSender() throws {
        let rows = [lines[0], "Yep"]
        func start() throws {
            reader.interrupt()
            _ = try commit(routed(renderChatFixture(rows, header: room)))
        }
        try start()
        guard case .noHeader = try routed(renderChatFixture(rows, header: nil)) else {
            return XCTFail("A short reply must not establish a missing title")
        }
        for second in [
            try renderChatFixture(rows, header: room, hide: 1),
            try renderChatFixture([lines[0], "Bye"], header: room, hide: 0),
            try renderChatFixture(rows, header: room, hide: 0, alternate: 0),
            try renderChatFixture(rows, header: room, hide: 0, labels: [1: "Cedar"]),
            try renderChatFixture(rows, header: room, offset: 150, hide: 0),
            try renderChatFixture(rows, header: room, selected: "Another", hide: 0)
        ] {
            try start()
            let events = try commit(routed(second))
            XCTAssertTrue(events.contains { ($0["context"] as? Event)?["sender_evidence"] as? String == "unknown" })
            XCTAssertFalse(events.contains { ($0["context"] as? Event)?["sender_evidence"] as? String == "continuous_bubble" })
        }
    }

    func testLoginCodeInNicknamePositionCannotBecomeAnAuthor() throws {
        let label = "OTP 482961"
        policy.allowSessions = [room]
        let clear = try commit(routed(renderChatFixture([lines[0]], header: room, labels: [0: label])))
        XCTAssertEqual(clear.map(text), [lines[0]])
        let row = try XCTUnwrap(clear.first)
        XCTAssertEqual(row["actor"] as? String, "peer")
        XCTAssertFalse(String(describing: row).contains("482961"))
        XCTAssertEqual((row["privacy"] as? Event)?["tier"] as? String, "local_only")
        XCTAssertEqual((row["privacy"] as? Event)?["locked"] as? Bool, true)
    }
}
