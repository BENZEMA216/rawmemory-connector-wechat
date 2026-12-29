import AppKit
import Foundation

// This executable deliberately excludes main.swift. It never registers AX or captures a real screen.
@main
struct ControlledCapture {
    static var checks = 0
    static func check(_ condition: Bool, _ reason: String = #function, line: Int = #line) {
        guard condition else {
            fputs("FAIL \(line) \(reason)\n", stderr)
            exit(1)
        }
        checks += 1
    }

    static func frame(title: String = "ORCHARD ROOM", draft: String = "DRAFT HIDDEN",
                      messages: [String] = ["APPLE ALPHA", "BLUE BERRY", "PLUM PEAR"],
                      divider: Int = 180) -> CGImage {
        let ctx = CGContext(data: nil, width: 1600, height: 1000, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 1600, height: 1000))
        ctx.setFillColor(gray: 0.88, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 480, height: 1000))
        ctx.setFillColor(gray: 0.6, alpha: 1)
        ctx.fill(CGRect(x: 480, y: divider, width: 1120, height: 3))
        ctx.setFillColor(red: 0.5, green: 0.93, blue: 0.44, alpha: 1)
        ctx.fill(CGRect(x: 1170, y: 520, width: 365, height: 84))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        func label(_ str: String, _ x: Int, _ y: Int) {
            (str as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: [
                .font: NSFont.systemFont(ofSize: 40, weight: .medium), .foregroundColor: NSColor.black,
            ])
        }
        label("SIDEBAR OTHER", 40, 568)
        label(title, 535, 914)
        label(messages[0], 595, 721)
        label(messages[1], 1200, 540)
        label(messages[2], 595, 367)
        label(draft, 585, divider - 82)
        return ctx.makeImage()!
    }

    static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let pause = root.appendingPathComponent("privacy_pause.json")
        let legacyConfig = ChatAmbientPolicy.legacyConfigURL(in: root)
        let canonicalConfig = ChatAmbientPolicy.canonicalConfigURL(in: root)
        try fm.createDirectory(at: legacyConfig.deletingLastPathComponent(), withIntermediateDirectories: true)
        func write(_ s: String, _ url: URL) throws { try Data(s.utf8).write(to: url, options: .atomic) }
        check(!CaptureBoundary.paused(in: root), "absent pause file")
        try write(#"{"paused":true}"#, pause)
        check(CaptureBoundary.paused(in: root))
        try write(#"{"paused":true,"until_ms":1000}"#, pause)
        check(CaptureBoundary.paused(in: root, now: 999))
        check(!CaptureBoundary.paused(in: root, now: 1000))
        try write(#"{"paused_until_ms":5000}"#, pause)
        check(CaptureBoundary.paused(in: root, now: 100))
        check(!CaptureBoundary.paused(in: root, now: 5000))
        try write("{", pause)
        check(CaptureBoundary.paused(in: root))
        try fm.removeItem(at: pause)
        try fm.createSymbolicLink(at: pause, withDestinationURL: legacyConfig)
        check(CaptureBoundary.paused(in: root))
        try fm.removeItem(at: pause)

        for invalid in ["{", #"{"ambient_ocr_enabled":1}"#, #"{"default_allowed_tier":true}"#,
                        #"{"allow_sessions":"BAD"}"#, #"{"ambient_exclude_titles":"BAD"}"#,
                        #"{"session_tiers":{"other":false}}"#] {
            try write(invalid, legacyConfig)
            let p = ChatAmbientPolicy.load(from: root)
            check(!p.ambientOcrEnabled && !p.ambientNotifEnabled && !p.captureArticlesEnabled)
            check(!fm.fileExists(atPath: canonicalConfig.path), "malformed legacy must not migrate")
        }
        try write(#"{"ocr_capture_all_local_only":false,"notif_capture_all_local_only":false,"ambient_watch_titles":["ORCHARD ROOM"]}"#, legacyConfig)
        let policy = ChatAmbientPolicy.load(from: root)
        check(fm.fileExists(atPath: canonicalConfig.path), "valid legacy must migrate to canonical path")
        let title = "ORCHARD ROOM"
        check(policy.isTitleAllowedForOCR(title))
        check(!policy.isTitleAllowedForOCR("ORCHARD RO0M"))
        check(!policy.isTitleAllowedForNotif("ORCHARD RO0M"))
        check(policy.resolveSession(for: title, knownSessions: [("a", title), ("b", title)]) == nil)
        check(policy.resolveSession(for: title, knownSessions: [("a", "ORCHARD RO0M")])?.sid != "a")
        check(policy.resolveSession(for: title, knownSessions: [("archive", title)]) == nil)
        var linked = policy
        linked.sessionAliases[ChatAmbientPolicy.canonicalSessionID(for: title)] = "archive"
        check(linked.resolveSession(for: title, knownSessions: [("archive", title)])?.sid == "archive")
        check(!policy.articlesDefaultShareable)
        var byID = policy
        byID.ambientWatchTitles.removeAll()
        byID.allowSessions = ["a"]
        check(byID.isTitleAllowedForOCR(title, sid: "a"))
        check(byID.isTitleAllowedForNotif(title, sid: "a"))
        check(byID.resolvePrivacy(sessionID: "a", sessionName: title).tier == "shareable")
        byID.sessionTiers = ["a": "shareable", "orchardroom": "local_only"]
        check(byID.resolvePrivacy(sessionID: "a", sessionName: title).tier == "local_only")
        byID.sessionTiers = ["a": "shareable", "Orchard Room": "redacted"]
        check(byID.resolvePrivacy(sessionID: "a", sessionName: title).tier == "redacted")
        byID.sessionTiers = [ChatAmbientPolicy.canonicalSessionID(for: title): "local_only"]
        check(byID.resolvePrivacy(sessionID: "a", sessionName: "ALIAS", observedTitle: title).tier == "local_only")
        byID.sessionTiers = ["a": "private"]
        check(byID.resolvePrivacy(sessionID: "a", sessionName: title).tier == "local_only")
        byID.ambientExcludeTitles.insert(ChatAmbientPolicy.canonicalSessionKey(for: title))
        check(!byID.isTitleAllowedForOCR(title, sid: "a"))
        check(!byID.isTitleAllowedForNotif(title, sid: "a"))
        for url in ["http://example.com", "http://localhost@host", "http://localhost:70/?test",
                    "file:///tmp/test", "https://127.0.0.1:10/p", "http://127.0.0.1:65536"] {
            check(LocalHub.endpoint(url) == nil)
        }
        check(LocalHub.endpoint("http://127.0.0.1:8765/api/v2/events/batch")?.port == 8765)
        check(EngineManager.acknowledged(["existing": 2, "deleted_skipped": 1], expected: 3) == 0)
        check(EngineManager.acknowledged(["created": 1], expected: 2) == nil)
        check(EngineManager.acknowledged(["created": true], expected: 1) == nil)
        check(EngineManager.acknowledged(["updated": -1, "created": 2], expected: 1) == nil)

        var segments = SamplingContinuity()
        let initial = segments.token(window: 1, sid: "A", now: 0)
        segments.observeUnchanged(now: 3)
        segments.observeUnchanged(now: 6)
        check(segments.token(window: 1, sid: "A", now: 9) == initial)
        let switched = segments.token(window: 1, sid: "B", now: 12)
        check(switched != initial)
        let back = segments.token(window: 1, sid: "A", now: 15)
        check(back != initial && back != switched)
        segments.interrupt()
        let resumed = segments.token(window: 1, sid: "A", now: 18)
        check(resumed != back)
        let gap = segments.token(window: 1, sid: "A", now: 33)
        check(gap != resumed)
        check(segments.token(window: 2, sid: "A", now: 36) != gap)

        let endpoint = CommandLine.arguments.dropFirst().first
        let engine = EngineManager(dataDir: root, baseURL: LocalHub.endpoint(endpoint ?? "http://127.0.0.1:1")!)
        let paused = { CaptureBoundary.paused(in: root) }
        let sensor = NativeWeChatOCRSensor(engine: engine, isPaused: paused, onCaptureSummary: { _, _ in })
        let notif = NativeWeChatNotifSensor(engine: engine, isPaused: paused, onCaptureSummary: { _, _ in })
        let image = frame()
        let left = sensor.detectPaneLeft(cgImage: image, hasSidebar: true)
        let floor = sensor.inputBoundary(cgImage: image, paneLeft: left)
        check((0.29...0.33).contains(left) && floor == 0.20, "divider \(left), floor \(floor)")
        let resized = frame(divider: 350)
        check((0.35...0.37).contains(sensor.inputBoundary(cgImage: resized, paneLeft: left)), "resized draft")
        let hash = sensor.computeFrameHash(cgImage: image, paneLeft: left)
        check(!hash.isEmpty && hash == sensor.computeFrameHash(cgImage: frame(draft: "NEW DRAFT"), paneLeft: left))
        let edited = frame(messages: ["APPLE ALPHA", "BLUE BERRY", "PLUM PEAK"])
        check(hash != sensor.computeFrameHash(cgImage: edited, paneLeft: left))
        func recognize(_ input: CGImage, title: String? = nil) throws -> [[String: Any]] {
            try sensor.recognizeChat(input, paneLeft: left, inputFloor: sensor.inputBoundary(cgImage: input, paneLeft: left),
                                     window: 1, windowTitle: title, policy: policy)?.1 ?? []
        }
        let events = try recognize(image)
        func texts(_ items: [[String: Any]]) -> [String] {
            items.compactMap { ($0["content"] as? [String: String])?["text"] }
        }
        func source(_ event: [String: Any]) -> String { (event["provenance"] as! [String: String])["source_id"]! }
        check(texts(events) == ["APPLE ALPHA", "BLUE BERRY", "PLUM PEAR"], "Vision \(texts(events))")
        check((events[1]["actor"] as? String) == "self")
        check(events.allSatisfy { ($0["privacy"] as? [String: Any])?["tier"] as? String == "local_only" })
        check(try recognize(image, title: "PRIVATE ROOM").isEmpty)
        check(try recognize(frame(title: "OTHER ROOM")).isEmpty)
        check(try texts(recognize(resized)) == texts(events))
        engine.replaceKnownSessions([("a", title), ("b", title)])
        check(try recognize(image).isEmpty)
        engine.replaceKnownSessions([])
        try write(#"{"paused":true}"#, pause)
        check(try recognize(image).isEmpty)
        check(notif.bannerEvent(lines: ["微信", title, "APPLE ALPHA"], policy: policy) == nil)
        try fm.removeItem(at: pause)
        sensor.setWeChatFrontmost(false)
        let replay = try recognize(image)
        check(events.map(source) == replay.map(source))
        check((events[0]["episode_id"] as? String) != (replay[0]["episode_id"] as? String))
        let scroll = try recognize(frame(messages: ["PLUM PEAR", "BLUE BERRY", "GREEN MELON"]))
        check(texts(scroll) == ["PLUM PEAR", "BLUE BERRY", "GREEN MELON"], "scroll \(texts(scroll))")
        check(source(events[2]) == source(scroll[0]))
        check((replay[0]["episode_id"] as? String) == (scroll[0]["episode_id"] as? String))
        let repeated = try recognize(frame(messages: ["APPLE ALPHA", "APPLE ALPHA", "APPLE ALPHA"]))
        check(Set(repeated.map(source)).count == 3)
        check(notif.bannerEvent(lines: ["微信", title, "[草稿] not sent"], policy: policy) == nil)
        check(notif.bannerEvent(lines: ["WeChat", "OTHER ROOM", "hidden"], policy: policy) == nil)
        check(notif.bannerEvent(lines: ["Other", "微信", title, "private"], policy: policy) == nil)
        let banner = notif.bannerEvent(lines: ["微信", title, "APPLE ALPHA"], policy: policy)!
        check(notif.bannerEvent(lines: ["微信，ORCHARD ROOM，APPLE ALPHA"], policy: policy) != nil)
        var all = policy
        all.ocrCaptureAllLocalOnly = true
        all.notifCaptureAllLocalOnly = true
        check(all.isTitleAllowedForOCR("OTHER ROOM") && all.isTitleAllowedForNotif("OTHER ROOM"))
        let other = notif.bannerEvent(lines: ["微信", "OTHER ROOM", "PRIVATE NOTICE"], policy: all)
        check((other?["privacy"] as? [String: Any])?["tier"] as? String == "local_only")
        var granted = policy
        granted.allowSessions = ["orchardroom"]
        let approved = notif.bannerEvent(lines: ["微信", title, "ALLOWED NOTICE"], policy: granted)
        check((approved?["privacy"] as? [String: Any])?["tier"] as? String == "shareable")
        granted.sessionTiers = ["orchardroom": "local_only"]
        let restricted = notif.bannerEvent(lines: ["微信", title, "LOCKED NOTICE"], policy: granted)
        check((restricted?["privacy"] as? [String: Any])?["locked"] as? Bool == true)
        check((restricted?["privacy"] as? [String: Any])?["tier"] as? String == "local_only")

        // Verify recall, quoted reply, attachment metadata, ordering, content_hash, watchdog & health tracker
        check(((events[0]["provenance"] as? [String: String])?["content_hash"])?.count == 16, "content_hash")
        check(((events[1]["context"] as? [String: Any])?["previous_source_id"] as? String) == source(events[0]), "chain")
        check(((events[0]["context"] as? [String: Any])?["recalled"] as? Bool) == false, "recalled default")
        let recallBanner = notif.bannerEvent(lines: ["微信", title, "\"Peer\"撤回了一条消息"], policy: policy)
        check(((recallBanner?["context"] as? [String: Any])?["recalled"] as? Bool) == true, "notif recall")
        let fileBanner = notif.bannerEvent(lines: ["微信", title, "[文件] brief_v2.pdf 1.2 MB"], policy: policy)
        let fAtts = (fileBanner?["context"] as? [String: Any])?["attachments"] as? [[String: Any]]
        check(fAtts?.first?["name"] as? String == "brief_v2.pdf", "notif attachment")
        let quoteParsed = WeChatRichContext.parseQuotedReply("「Peer：周五前发我」\n好的，没问题")
        check(quoteParsed?.sender == "Peer" && quoteParsed?.preview == "周五前发我", "quote parse")
        let healthFile = root.appendingPathComponent("state/daemon_health.json")
        let tracker = DaemonHealthTracker(healthURL: healthFile)
        let (hSnap, hLog) = tracker.updatePermissions(screenCapture: false, accessibility: false, paused: false)
        tracker.flushSync()
        check(hSnap.status == "permission_required" && hLog != nil && fm.fileExists(atPath: healthFile.path), "health")
        for _ in 0..<3 { tracker.recordDeliveryFailure(code: "http_503") }
        _ = tracker.updatePermissions(screenCapture: true, accessibility: true, paused: false)
        check(tracker.snapshot().status == "degraded", "degraded on 3 failures")
        tracker.recordDeliveryOk()
        check(tracker.snapshot().status == "ok" && tracker.snapshot().consecutiveDeliveryFailures == 0, "delivery recovery")
        let timedSensor = NativeWeChatOCRSensor(engine: EngineManager(dataDir: root, baseURL: engine.baseURL, health: tracker), isPaused: paused, onCaptureSummary: { _, _ in })
        // Verify unaccepted pass calling interrupt() clears inFlight immediately (no 18s wedge!)
        await timedSensor.runLifecycleProbeForTesting {}
        check(!timedSensor.isCaptureInFlight, "interrupt must not wedge inFlight")
        timedSensor.inFlightWatchdogSeconds = 2.0
        timedSensor.simulateInFlightForTesting(startedAt: 10.0)
        check(!timedSensor.recoverStaleInFlightIfNeeded(now: 11.0), "watchdog not yet")
        check(timedSensor.recoverStaleInFlightIfNeeded(now: 13.0) && !timedSensor.isCaptureInFlight, "watchdog reset")
        // Verify left-aligned / green user bubble mentioning recall text is NOT misclassified as system recall notice
        let nonRecallObs = [
            NativeWeChatOCRSensor.ObsItem(text: "Alice撤回了一条消息", x: 0.72, y: 0.60, w: 0.22, h: 0.02, confidence: 0.85, isGreen: true),
            NativeWeChatOCRSensor.ObsItem(text: "你撤回了一条消息", x: 0.42, y: 0.45, w: 0.16, h: 0.02, confidence: 0.85, isGreen: false),
        ]
        let recallMix = timedSensor.buildEvents(observations: nonRecallObs, paneLeft: 0.0, overrideTitle: title, policy: policy, window: 9)?.1 ?? []
        check(recallMix.count == 2, "recall mix count")
        check(((recallMix[0]["context"] as? [String: Any])?["recalled"] as? Bool) == false, "green bubble not recall")
        check(((recallMix[1]["context"] as? [String: Any])?["recalled"] as? Bool) == true, "centered notice is recall")
        var didTimeout = false
        do {
            let _: Int = try await AsyncTimeout.run(seconds: 0.06, stage: "probe") {
                try await Task.sleep(nanoseconds: 3_000_000_000)
                return 1
            }
        } catch let e as CaptureTimeoutError {
            didTimeout = (e.stage == "probe")
        }
        check(didTimeout, "async timeout")
        // Verify watchdog default exceeds two 12s capture timeouts + processing headroom
        let defaultSensor = NativeWeChatOCRSensor(engine: engine, isPaused: paused, onCaptureSummary: { _, _ in })
        check(defaultSensor.inFlightWatchdogSeconds >= defaultSensor.captureTimeoutSeconds * 2.0 + 6.0, "watchdog >= 30s")

        // Stress test AsyncTimeout.run under 250 rapid completions (200 sequential + 50 concurrent): MUST be 0/250 false cancellations
        var falseCancelSeq = 0
        for i in 0..<200 {
            do {
                let got: Int = try await AsyncTimeout.run(seconds: 1.0, stage: "fast_seq") { i * 3 + 1 }
                if got != i * 3 + 1 { falseCancelSeq += 1 }
            } catch {
                falseCancelSeq += 1
            }
        }
        check(falseCancelSeq == 0, "async timeout sequential fast stress: \(falseCancelSeq)/200 failed")

        let falseCancelConcurrent = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
            for i in 0..<50 {
                group.addTask {
                    do {
                        let got: Int = try await AsyncTimeout.run(seconds: 1.0, stage: "fast_par") { i + 100 }
                        return got == i + 100
                    } catch {
                        return false
                    }
                }
            }
            var failures = 0
            for await ok in group {
                if !ok { failures += 1 }
            }
            return failures
        }
        check(falseCancelConcurrent == 0, "async timeout concurrent fast stress: \(falseCancelConcurrent)/50 failed")

        // Verify parent Task cancellation propagates immediately (well before 5s timeout)
        let cancelStart = Date()
        let cancelParent = Task<Bool, Never> {
            do {
                let _: Int = try await AsyncTimeout.run(seconds: 5.0, stage: "cancel_probe") {
                    try await Task.sleep(nanoseconds: 10_000_000_000)
                    return 1
                }
                return false
            } catch is CancellationError {
                return true
            } catch {
                return false
            }
        }
        try? await Task.sleep(nanoseconds: 40_000_000)
        cancelParent.cancel()
        let cancelledCleanly = await cancelParent.value
        check(cancelledCleanly && Date().timeIntervalSince(cancelStart) < 1.0, "parent cancellation")

        if endpoint != nil {
            // Loopback harness injects a 503, a redirect and an incomplete acknowledgement before accepting.
            check(await engine.ingestBatch(events, while: { false }) == nil)
            for _ in 0..<3 { check(await engine.ingestBatch(events, while: { true }) == nil) }
            check(await engine.ingestBatch(events, while: { true }) == 3, "retry must deliver all three")
            check(await engine.ingestBatch(replay, while: { true }) == 0)
            check(await engine.ingestBatch([banner], while: { true }) == 0)
            check(await engine.ingestBatch(scroll, while: { true }) == 1)
            check(await engine.ingestBatch(repeated, while: { true }) == 2)

            // Only the OS boundary is synthetic. Exercise the real delivery, ACK, and dedup path.
            var trusted = false
            var added = 0
            let recovery = NativeWeChatNotifSensor(
                engine: EngineManager(dataDir: root, baseURL: engine.baseURL, health: tracker),
                isPaused: paused, onCaptureSummary: { _, count in added += count },
                system: .init(
                    accessibility: { trusted }, screenCapture: { true }, centerPID: { 42 },
                    subscribe: { pid, _ in NativeWeChatNotifSensor.Subscription(pid: pid, count: 1) }
                )
            )
            recovery.start()
            defer { recovery.stop() }
            let lines = ["微信", title, "SYNTHETIC FIG"]
            check(recovery.handleBannerLines(lines, policy: policy) == nil)
            check(tracker.snapshot().notifState == .accessibilityDenied)
            trusted = true
            recovery.recheckAttachment()
            check(tracker.snapshot().notifAttached && tracker.snapshot().lastNotifAtMs == 0)
            await recovery.handleBannerLines(lines, policy: policy)?.value
            await recovery.handleBannerLines(lines, policy: policy)?.value
            check(added == 1 && tracker.snapshot().lastNotifAtMs > 0, "recovered banner delivered exactly once")
            trusted = false
            check(recovery.handleBannerLines(["微信", title, "REVOKED"], policy: policy) == nil)
            try write(#"{"paused":true}"#, pause)
            check(await engine.ingestBatch(events, while: { true }) == nil)
        }
        print("ControlledCapture checks=\(checks) vision=3/3 new_after_scroll=1 repeated_actor_occurrences=3 private_leaks=0")
    }
}
