import AppKit
import XCTest
@testable import WeChatConnectorHelper

final class PictographTitleTests: XCTestCase {
    typealias Sensor = NativeWeChatOCRSensor
    typealias Event = [String: Any]
    let room = "🌻手工小组"
    private var base: ChatAmbientPolicy {
        ChatAmbientPolicy(allowSessions: [room, "手工小组"], ocrCaptureAllLocalOnly: true)
    }

    private func route(_ label: String, known: [String], policy: ChatAmbientPolicy,
                       dark: Bool = true, native: String? = nil, paused: Bool = false,
                       duplicate: Bool = false, renamedID: String? = nil) throws -> [Event] {
        let engine = EngineManager(dataDir: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                                   baseURL: URL(string: "http://127.0.0.1:1")!)
        var rooms = known.map { (sid: ChatAmbientPolicy.canonicalSessionID(for: $0), name: $0) }
        if duplicate { rooms.append((sid: "other", name: label)) }
        if let renamedID { rooms.append((sid: renamedID, name: "Another Art Room")) }
        engine.replaceKnownSessions(rooms)
        let sensor = Sensor(engine: engine, isPaused: { paused }, onCaptureSummary: { _, _ in })
        let scene = try renderChatFixture(["Which fabric would work best?"], header: label, selected: label, dark: dark)
        let result = try sensor.routeCapturedImage(scene, surface: .chat, windowTitle: native ?? "WeChat",
                                                  genericTitle: native == nil, paneLeft: 0.28, inputFloor: 0.2,
                                                  window: 1, policy: policy)
        if case .produced(_, let rows, _) = result { return rows }
        return []
    }

    func testConfirmedWholeTitleRestoresSymbolAndCountWithoutGrantingSharing() throws {
        for title in [room, "春日🚀画室", "Craft Group🎨"] {
            for dark in [true, false] {
                var policy = base
                policy.allowSessions.insert(title)
                let rows = try route(title, known: [title, "手工小组", "🌸手工小组"], policy: policy, dark: dark)
                XCTAssertEqual(rows.count, 1, "\(title) dark=\(dark)")
                guard let row = rows.first else { continue }
                let context = try XCTUnwrap(row["context"] as? Event)
                XCTAssertEqual(context["session_id"] as? String, ChatAmbientPolicy.canonicalSessionID(for: title))
                XCTAssertEqual(context["session_name"] as? String, title)
                XCTAssertEqual(context["is_group"] as? Bool, true)
                let privacy = try XCTUnwrap(row["privacy"] as? Event)
                XCTAssertEqual(privacy["tier"] as? String, "local_only")
                XCTAssertEqual(privacy["locked"] as? Bool, true)
            }
        }
    }

    func testUnknownSymbolSuffixOrConflictingCaptionCannotSelectAKnownRoom() throws {
        for name in ["🌸手工小组", "手工小组🌻", room + "乙", room + "…", "🌻手工小组🚀"] {
            XCTAssertTrue(try route(name, known: [room, "手工小组"], policy: base).isEmpty, name)
        }
        XCTAssertTrue(try route(room, known: [room], policy: base, native: "手工小组").isEmpty)
        XCTAssertTrue(try route(room, known: [room], policy: base, duplicate: true).isEmpty)
    }

    func testExactPixelsCannotBypassScopeOrPause() throws {
        var policy = base
        policy.ambientExcludeTitles = [ChatAmbientPolicy.canonicalSessionKey(for: room)]
        XCTAssertTrue(try route(room, known: [room], policy: policy).isEmpty)
        XCTAssertTrue(try route(room, known: [room], policy: base, paused: true).isEmpty)
        let other = ChatAmbientPolicy(allowSessions: ["手工小组"])
        XCTAssertTrue(try route(room, known: [room], policy: other).isEmpty)
    }

    private func titleBar(_ label: String, dark: Bool, scale: Int = 2, size: Int = 38,
                          weight: NSFont.Weight = .semibold, divider: Bool = false,
                          compact: Bool = false, suffix: String = "") throws -> CGImage {
        let w = 2400, h = 860
        let cg = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        func tone(_ level: CGFloat) -> NSColor {
            NSColor(deviceRed: level / 255, green: level / 255, blue: (level + 1) / 255, alpha: 1)
        }
        cg.setFillColor(tone(dark ? 30 : 241).cgColor)
        cg.fill(CGRect(x: 0, y: 0, width: w, height: h))
        cg.setFillColor(tone(dark ? 43 : 224).cgColor)
        cg.fill(CGRect(x: 600, y: h - 136, width: w - 600, height: 2))
        if divider { cg.fill(CGRect(x: 600, y: 0, width: 1, height: h)) }
        let zoom = CGFloat(scale)
        cg.scaleBy(x: zoom, y: zoom)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: false)
        let line = NSAttributedString(string: label, attributes: [
            .font: NSFont.systemFont(ofSize: CGFloat(size) / zoom, weight: weight),
            .foregroundColor: tone(dark ? 226 : 28)])
        let base = CGFloat(h - 94) / zoom
        line.draw(at: NSPoint(x: 632 / zoom, y: base))
        let cutoff = 632 + Int(ceil(line.size().width * zoom)) + 20
        if !suffix.isEmpty {
            (suffix as NSString).draw(at: NSPoint(x: CGFloat(cutoff + 2) / zoom, y: base),
                withAttributes: line.attributes(at: 0, effectiveRange: nil))
        }
        let full = try XCTUnwrap(cg.makeImage())
        guard compact else { return full }
        return try XCTUnwrap(full.cropping(to: CGRect(x: 0, y: 0, width: cutoff + 88, height: h)))
    }

    func testNativeBackingScaleAndOffWhiteForeground() throws {
        let engine = EngineManager(dataDir: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                                   baseURL: URL(string: "http://127.0.0.1:1")!)
        let sensor = Sensor(engine: engine, isPaused: { false }, onCaptureSummary: { _, _ in })
        let label = room + " (38)"
        for dark in [true, false] {
            for scale in [1, 2] {
                let scene = try titleBar(label, dark: dark, scale: scale)
                let read = try sensor.diagnoseChatHeader(scene, paneLeft: 0.25, policy: base)
                XCTAssertEqual(read.header?.label, label, "dark=\(dark), scale=\(scale), \(String(describing: read.miss))")
            }
        }
    }

    func testSamePictureWithDifferentUnicodeCannotBypassAnExclusionOrTier() throws {
        // The variation selector can produce indistinguishable pixels.
        let variant = "🌻\u{FE0F}手工小组"
        let key = ChatAmbientPolicy.canonicalSessionKey(for: variant)
        XCTAssertNotEqual(key, ChatAmbientPolicy.canonicalSessionKey(for: room))
        var policy = base
        policy.workbenchExclusions = [key]
        XCTAssertTrue(try route(variant, known: [room], policy: policy).isEmpty)
        policy.workbenchExclusions = []
        policy.sessionTiers = [key: "redacted"]
        let protected = try route(variant, known: [room], policy: policy)
        XCTAssertFalse(protected.contains { ($0["privacy"] as? Event)?["tier"] as? String != "redacted" })
        XCTAssertTrue(try route(room, known: [room, variant], policy: base).isEmpty)
    }

    func testCaptionAloneCanSupplyTheMatchingNameOnlyForLocalCapture() throws {
        let policy = ChatAmbientPolicy(ocrCaptureAllLocalOnly: true)
        let rows = try route(room, known: [], policy: policy, native: room + " (24)")
        XCTAssertEqual(rows.count, 1)
        let privacy = try XCTUnwrap(rows.first?["privacy"] as? Event)
        XCTAssertEqual(privacy["tier"] as? String, "local_only")
        XCTAssertEqual(privacy["locked"] as? Bool, true)
        XCTAssertTrue(try route(room, known: [], policy: policy).isEmpty)
        XCTAssertTrue(try route(room, known: [], policy: policy, native: "🌺手工小组 (24)").isEmpty)
        let explicitlyAllowed = try route(room, known: [room], policy: base, native: room + " (24)")
        XCTAssertEqual((explicitlyAllowed.first?["privacy"] as? Event)?["tier"] as? String, "local_only")
    }

    func testHealthCountsOnlyAcknowledgedChatFramesAndStoresNoTitle() async throws {
        let health = DaemonHealthTracker(healthURL: nil)
        let engine = EngineManager(dataDir: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                                   baseURL: URL(string: "http://127.0.0.1:1")!, health: health)
        let sensor = Sensor(engine: engine, isPaused: { false }, onCaptureSummary: { _, _ in })
        for label in [room, "Marble Studio"] {
            let image = try renderChatFixture(["A sample for counting"], header: label)
            let result = try sensor.routeCapturedImage(image, surface: .chat, windowTitle: "WeChat", genericTitle: true,
                                                       paneLeft: 0.28, inputFloor: 0.2, window: 11, policy: base)
            guard case .produced(_, _, let commit) = result else { return XCTFail("Missing test frame") }
            let before = health.snapshot().toJSONObject()
            _ = await sensor.acknowledge(("", result), window: 11, generation: sensor.epoch, permitted: { false })
            XCTAssertEqual(health.snapshot().toJSONObject()["ocr_title_confirmed_frames"] as? Int,
                           before["ocr_title_confirmed_frames"] as? Int)
            sensor.stateLock.withLock { commit() }
        }
        let counts = health.snapshot().toJSONObject()
        XCTAssertEqual(counts["ocr_title_confirmed_frames"] as? Int, 2)
        XCTAssertEqual(counts["ocr_title_pictograph_frames"] as? Int, 1)
        XCTAssertEqual(counts["ocr_created"] as? Int, 0)
        XCTAssertFalse(String(describing: counts).contains(room))
    }

    func testFullHeightSidebarRuleAndSuffixOutsideCrop() throws {
        let engine = EngineManager(dataDir: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                                   baseURL: URL(string: "http://127.0.0.1:1")!)
        let sensor = Sensor(engine: engine, isPaused: { false }, onCaptureSummary: { _, _ in })
        let label = room + " (38)"
        func identified(_ frame: CGImage) throws -> String? {
            try sensor.diagnoseChatHeader(frame, paneLeft: 600.0 / Double(frame.width), policy: base).header?.label
        }
        XCTAssertEqual(try identified(titleBar(label, dark: true, divider: true)), label)
        XCTAssertEqual(try identified(titleBar(label, dark: true, compact: true)), label)
        XCTAssertNil(try identified(titleBar(label, dark: true, compact: true, suffix: "乙")))
    }

    func testKnownVariationSelectorKeepsItsOwnIdentity() throws {
        for label in ["🌻\u{FE0F}手工小组", "❤️读书室", "☀️摄影社"] {
            for dark in [true, false] {
                let policy = ChatAmbientPolicy(allowSessions: [label], ocrCaptureAllLocalOnly: true)
                let events = try route(label, known: [label], policy: policy, dark: dark)
                XCTAssertEqual(events.count, 1, "\(label), dark=\(dark)")
                guard let row = events.first else { continue }
                let context = try XCTUnwrap(row["context"] as? Event)
                XCTAssertEqual(context["session_id"] as? String, ChatAmbientPolicy.canonicalSessionID(for: label))
                let privacy = try XCTUnwrap(row["privacy"] as? Event)
                XCTAssertEqual(privacy["tier"] as? String, "local_only")
                XCTAssertEqual(privacy["locked"] as? Bool, true)
            }
        }
    }

    func testEquivalentPixelsCannotBypassSessionIDOrAliasRules() throws {
        let alt = "🌻\u{FE0F}手工小组"
        for (known, other) in [(room, alt), (alt, room)] {
            let own = ChatAmbientPolicy.canonicalSessionID(for: known)
            let sibling = ChatAmbientPolicy.canonicalSessionID(for: other)
            let base = ChatAmbientPolicy(allowSessions: [own], ocrCaptureAllLocalOnly: true)
            var policy = base
            policy.workbenchExclusions = [sibling]
            XCTAssertTrue(try route(other, known: [known], policy: policy).isEmpty)
            XCTAssertTrue(try route(known, known: [known], policy: policy, native: known).isEmpty)
            policy = base
            policy.ambientExcludeTitles = [sibling]
            XCTAssertTrue(try route(other, known: [known], policy: policy).isEmpty)
            policy = base
            policy.sessionTiers = [sibling: "redacted"]
            XCTAssertTrue(try route(other, known: [known], policy: policy).isEmpty)
            policy = base
            policy.sessionAliases = [sibling: "imported", "imported": "private"]
            policy.workbenchExclusions = ["private"]
            XCTAssertTrue(try route(other, known: [known], policy: policy).isEmpty)
            policy = base
            policy.sessionDisplayNames = ["visible-name": other]
            policy.workbenchExclusions = ["visible-name"]
            XCTAssertTrue(try route(other, known: [known], policy: policy).isEmpty)
            policy = base
            policy.sessionAliases = [own: "changelog"]
            policy.allowSessions = ["changelog"]
            let matched = try route(known, known: [known], policy: policy)
            XCTAssertEqual((matched.first?["context"] as? Event)?["session_id"] as? String, "changelog")
            XCTAssertEqual((matched.first?["privacy"] as? Event)?["tier"] as? String, "local_only")
        }
    }

    func testStableIDsForSeveralSymbolsAndRenamedRooms() throws {
        let title = "🌻春日手工画室🚀"
        let id = ChatAmbientPolicy.canonicalSessionID(for: title)
        let base = ChatAmbientPolicy(allowSessions: [id], ocrCaptureAllLocalOnly: true)
        let plain = try route(title, known: [title], policy: base)
        XCTAssertEqual((plain.first?["context"] as? Event)?["session_id"] as? String, id)
        for other in ["🌻\u{FE0F}春日手工画室🚀", title + "\u{FE0E}", "🌻\u{FE0F}春日手工画室🚀\u{FE0F}"] {
            let sibling = ChatAmbientPolicy.canonicalSessionID(for: other)
            var policy = base
            policy.workbenchExclusions = [sibling]
            XCTAssertTrue(try route(title, known: [title], policy: policy).isEmpty)
            XCTAssertTrue(try route(title, known: [title], policy: base, renamedID: sibling).isEmpty)
        }
        let unrelated = ChatAmbientPolicy.canonicalSessionID(for: "🌻秋日手工画室🚀")
        var allowed = base
        allowed.workbenchExclusions = [unrelated]
        let visible = try route(title, known: [title], policy: allowed, renamedID: unrelated)
        XCTAssertEqual((visible.first?["context"] as? Event)?["session_id"] as? String, id)
    }

    func testSecondPresentationMarkerOnAWatchDoesNotOverridePolicy() throws {
        // The watch predates the main symbol block. Its selector is also
        // invisible on macOS, even though its session ID changes.
        let title = "🌻手工小组⌚"
        let id = ChatAmbientPolicy.canonicalSessionID(for: title)
        let permitted = ChatAmbientPolicy(allowSessions: [title], ocrCaptureAllLocalOnly: true)
        var excluded = permitted
        excluded.workbenchExclusions = [ChatAmbientPolicy.canonicalSessionID(for: title + "\u{FE0F}")]
        for dark in [true, false] {
            XCTAssertEqual(try route(title, known: [title], policy: permitted, dark: dark).count, 1)
            XCTAssertTrue(try route(title, known: [title], policy: excluded, dark: dark).isEmpty)
        }
        let panel = try titleBar(title, dark: true)
        let crop = try XCTUnwrap(panel.cropping(to: CGRect(x: 600, y: 0, width: 850, height: 125)))
        let shape = try XCTUnwrap(Sensor.PictographTitle(crop))
        let readings = [Sensor.ObsItem(text: "手工小组", x: 0.1, y: 0.5, w: 0.2, h: 0.2,
                                       confidence: 0.95, isGreen: false)]
        XCTAssertEqual(shape.verified([title], knownIDs: [id], policy: permitted, readings: readings, cancelled: { false }), title)
        XCTAssertNil(shape.verified([title], knownIDs: [id], policy: excluded, readings: readings, cancelled: { false }))
    }
}
