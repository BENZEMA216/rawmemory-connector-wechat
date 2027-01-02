import AppKit
import Foundation

/// Runs only against the fixture relay in verify_continuity.py. No AX or screen access.
@main
struct ContinuityProbe {
    typealias Sensor = NativeWeChatOCRSensor

    static func require(_ condition: Bool, line: Int = #line) {
        if !condition {
            fputs("Continuity probe failed at line \(line)\n", stderr)
            exit(1)
        }
    }

    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let endpoint = LocalHub.endpoint(CommandLine.arguments[2])!
        let action = CommandLine.arguments[3]
        let room = ["separator": #"H\tPlan-读书室"#, "pictograph": "🌻手工小组",
                    "presentation": "🌻\u{FE0F}手工小组", "smallGroup": "家"][action] ?? "Marble Studio"
        let lines = action == "single" ? ["First sample ready"] :
            ["First sample ready", "Second draft checked", "Third review tomorrow"]
        var policy = ChatAmbientPolicy(ocrCaptureAllLocalOnly: true)
        if action != "smallGroup" && action != "similarNames" {
            policy.allowSessions = [ChatAmbientPolicy.canonicalSessionID(for: room)]
        }
        let health = DaemonHealthTracker(healthURL: nil)
        let engine = EngineManager(dataDir: root, baseURL: endpoint, health: health)
        if action == "pictograph" || action == "presentation" {
            engine.replaceKnownSessions([room, "🌸手工小组", "手工小组"].map {
                (sid: ChatAmbientPolicy.canonicalSessionID(for: $0), name: $0)
            })
        }
        let sensor = Sensor(engine: engine, isPaused: { false }, onCaptureSummary: { _, _ in })
        func frame(_ image: CGImage, force: Bool = false) throws -> (String, Sensor.SurfaceCaptureOutcome) {
            try sensor.evaluateFrame(image, surface: .chat, title: "WeChat", width: 1000,
                                     window: 8, policy: policy, force: force)
        }
        func submit(_ image: CGImage, force: Bool = false) async throws -> Int? {
            try await sensor.acknowledge(frame(image, force: force), window: 8, generation: sensor.epoch, permitted: { true })
        }
        switch action {
        case "initial", "afterControl":
            let hidden = action == "initial"
            let image = try renderChatFixture(lines, header: room, offset: hidden ? 0 : -46, hide: hidden ? 0 : nil)
            require(try await submit(image) == (hidden ? 3 : 0))
        case "name", "retry", "existing", "revisit", "priorBanner", "priorBubble", "busyInitial", "mixedRetry", "single":
            let hidden = try renderChatFixture(lines, header: room, hide: 0)
            let mixed = action == "mixedRetry"
            let named = try renderChatFixture(mixed ? lines + ["Next sample arrived"] : lines, header: room, offset: -46)
            let before = try await submit(hidden)
            if action == "priorBanner" || action == "priorBubble" {
                let sid = ChatAmbientPolicy.canonicalSessionID(for: room)
                engine.recordCapturedMessage(sid: "\(sid)|sender:Quartz|0", text: lines[0],
                    kind: action == "priorBanner" ? "notification_message" : "visible_message")
            }
            require(before == (action == "revisit" || action == "existing" ? 0 : lines.count))
            let n = try await submit(named, force: true)
            require(n == (mixed ? 1 : 0))
            let again = try await submit(hidden)
            require(again == 0)
            let actual = action != "revisit" && action != "existing"
            require(health.snapshot().ocrSenderUpdates == (actual ? 1 : 0))
            require(health.snapshot().ocrSenderTrackedCandidates >= 1)
        case "presentation":
            let panel = try renderChatFixture([lines[0]], header: room, dark: true)
            let sibling = ChatAmbientPolicy.canonicalSessionID(for: "🌻手工小组")
            policy.workbenchExclusions = [sibling]
            guard case .noHeader = try frame(panel).1 else { return require(false) }
            policy.workbenchExclusions.removeAll()
            require(try await submit(panel, force: true) == 1)
            require(health.snapshot().ocrTitlePictographFrames == 1)
        case "similarNames":
            let labels = [0: "冬青—周末 5月8号", 1: "冬青一周末 5月8号", 2: "新 8", 3: "新8"]
            let rows = Array(repeating: "Ready to check", count: 4)
            let panel = try renderChatFixture(rows, header: room, dark: true, labels: labels)
            require(try await submit(panel) == 4)
            require(try await submit(panel, force: true) == 0)
        case "smallGroup":
            let roomRows = Array(lines.prefix(1))
            for count in [6, 8] {
                let screen = try renderChatFixture(roomRows, header: room, selected: room, dark: true, memberCount: count)
                require(try await submit(screen, force: true) == (count == 6 ? 1 : 0))
            }
        case "shortNeighbor":
            let two = [lines[0], "Yep"]
            let hidden = try renderChatFixture(two, header: room, hide: 0)
            let named = try renderChatFixture(two, header: room, offset: -32)
            require(try await submit(hidden) == 2)
            require(try await submit(named, force: true) == 0)
            require(try await submit(hidden) == 0)
            require(health.snapshot().ocrSenderUpdates == 1)
        case "separator", "pictograph":
            let two = Array(lines.prefix(2))
            require(try await submit(renderChatFixture(two, header: room, hide: 0)) == 2)
            require(try await submit(renderChatFixture(lines, header: nil, offset: -20, hide: 0)) == 0)
            require(try await submit(renderChatFixture(two, header: room, offset: -34)) == 1)
            require(health.snapshot().ocrTitleHeld == 1)
            require(health.snapshot().ocrTitleRecoveredCandidates == 1)
            require(health.snapshot().ocrTitleConfirmedFrames == 2)
            require(health.snapshot().ocrTitlePictographFrames == (action == "pictograph" ? 2 : 0))
            require(health.snapshot().ocrSenderUpdates == 1)
        case "title", "switch":
            let clear = try renderChatFixture(Array(lines.prefix(2)), header: room)
            let lost = try renderChatFixture(lines, header: nil)
            require(try await submit(clear) == 2)
            guard case .alreadyCaptured = try frame(clear).1 else { return require(false) }
            require(try await submit(lost) == 0)
            require(sensor.chatHistory?.gap?.rows.count == 1)
            if action == "switch" {
                let changed = try renderChatFixture(Array(lines.prefix(2)), header: room, selected: "Distant")
                require(try await submit(changed) == 0)
            } else {
                require(try await submit(clear) == 1)
            }
            require(sensor.chatHistory?.gap == nil)
            require(health.snapshot().ocrTitleHeld == 1)
            require(health.snapshot().ocrTitleRecoveredCandidates == (action == "title" ? 1 : 0))
            if action == "switch" {
                // The pane is unchanged, but the selected row just changed.
                guard case .noCandidates = try frame(clear).1 else { return require(false) }
            } else {
                require(try await submit(clear) == 0)
            }
        default: require(false)
        }
    }
}
