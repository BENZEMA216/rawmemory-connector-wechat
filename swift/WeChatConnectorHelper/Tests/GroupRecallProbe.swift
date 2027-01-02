import AppKit
import Foundation
import SwiftUI

/// Only run by verify_group_recall.py in a disposable, synthetic Hub.
/// Never activates a window or reads a real screen, account or notification.
@main
struct GroupRecallProbe {
    static func check(_ value: Bool, line: Int = #line) {
        if !value {
            fputs("Group review verification failed at line \(line)\n", stderr)
            exit(1)
        }
    }

    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath()
        let endpoint = LocalHub.endpoint(CommandLine.arguments[2])!
        let action = CommandLine.arguments[3]
        let plugin = root.appendingPathComponent("plugins/rawmemory-connector-wechat")
        let layout = LocalSupplement.Layout(hub: root, helper: plugin.appendingPathComponent("bin/wechat-connector-helper"),
            python: root.appendingPathComponent("runtime/bin/python"), scriptsDir: plugin.appendingPathComponent("maintenance"),
            executable: Bundle.main.executableURL)
        check(root.path != LocalSupplement.Layout.installed.hub.path)
        check(FileManager.default.fileExists(atPath: root.appendingPathComponent(".only-fixtures").path))
        check(layout.executable?.standardizedFileURL == layout.helper.standardizedFileURL)
        if action == "review" || action == "cleared" {
            let request = RecallSearch(query: "sample", sender: action == "review" ? "Quartz" : "")
            let found = GroupRecallPipe.read(request, root: root, layout: layout) { GroupLearning.approved(root) }
            guard let found, let message = found.items.first else { check(false); return }
            check(found.total == 1 && message.text == "First sample ready")
            if action == "review" {
                check(message.actor == "Quartz" && message.state == .inferred)
                check(message.routes == ["avatar"] && message.proof?.count == 2)
                check(found.summary.inferred == 1 && found.summary.confirmed == 2)
                let hidden = GroupRecallPipe.read(.init(sender: "Quartz", includeInferred: false),
                                                  root: root, layout: layout) { true }
                check(hidden?.items.count == 2)
                if CommandLine.arguments.count == 5 {
                    let full = GroupRecallPipe.read(.init(), root: root, layout: layout) { true }
                    guard let full, full.items.count == 3 else { check(false); return }
                    try render(root: root, page: full, to: URL(fileURLWithPath: CommandLine.arguments[4]))
                }
            } else {
                check(message.actor.isEmpty && message.state == .unknown && message.proof?.isEmpty == true)
            }
            return
        }
        let senderState = root.appendingPathComponent("plugin_state/rawmemory-connector-wechat")
        if action == "forget" {
            check(SenderLinks(stateDir: senderState).forget(while: { true }))
            return
        }

        let tracker = DaemonHealthTracker(healthURL: nil)
        let engine = EngineManager(dataDir: root, baseURL: endpoint, health: tracker)
        let sensor = NativeWeChatOCRSensor(engine: engine, isPaused: { false }, onCaptureSummary: { _, _ in })
        let policy = ChatAmbientPolicy.load(from: root, migrateLegacy: false)
        if action == "literal" {
            // The Hub returns the literal name supplied by the first banner.
            // Refresh via the normal endpoint before creating either kind of
            // follow-up. A normalized allowlist entry must still not apply.
            let titles = policy.rawWatchTitles
            let banners = NativeWeChatNotifSensor(engine: engine, isPaused: { false }, onCaptureSummary: { _, _ in })
            func events(_ batch: Int) -> [[String: Any]] {
                titles.enumerated().compactMap { i, title in
                    let lines = ["微信", title + " (12)", "Tester: 合成通知第\(batch)批第\(i)项"]
                    return banners.bannerEvent(lines: lines, policy: policy)
                }
            }
            check(titles.count == 7)
            check(await engine.ingestBatch(events(1), while: { true }) == titles.count)
            engine.replaceKnownSessions([])
            await engine.refreshKnownSessions()
            check(Set(engine.snapshotKnownSessions().map(\.name)) == Set(titles))
            let screens = titles.enumerated().compactMap { i, title -> [String: Any]? in
                let observations = [
                    NativeWeChatOCRSensor.ObsItem(text: title + " (12)", x: 0.04, y: 0.92, w: 0.25, h: 0.03,
                                                  confidence: 0.95, isGreen: false),
                    NativeWeChatOCRSensor.ObsItem(text: "合成气泡第\(i)项排期已经确认", x: 0.13, y: 0.52, w: 0.23,
                                                  h: 0.024, confidence: 0.95, isGreen: false),
                ]
                return sensor.buildEvents(observations: observations, paneLeft: 0, overrideTitle: nil,
                                          policy: policy, window: 77)?.1.first
            }
            check(await engine.ingestBatch(screens, while: { true }) == titles.count)
            check(await engine.ingestBatch(events(2), while: { true }) == titles.count)
            let result = GroupRecallPipe.read(.init(), root: root, layout: layout) { GroupLearning.approved(root) }
            guard let result else { check(false); return }
            check(result.total == 3 * titles.count)
            for title in titles {
                check(result.items.filter { $0.room == title }.count == 3)
            }
            return
        }
        if action == "banner" || action == "conflict" {
            let sensor = NativeWeChatNotifSensor(engine: engine, isPaused: { false }, onCaptureSummary: { _, _ in })
            let name = action == "banner" ? "Quartz" : "Mica"
            guard let event = sensor.bannerEvent(lines: ["微信", "Marble Studio (12)", name + ": First sample ready"],
                                                  policy: policy) else { check(false); return }
            check(event["actor"] as? String == name)
            check(await engine.ingestBatch([event], while: { true }) == 1)
            let result = GroupRecallPipe.read(.init(query: "sample"), root: root, layout: layout) { true }
            guard let result, let row = result.items.first(where: { $0.channel == "screen" }) else {
                check(false); return
            }
            if action == "banner" {
                check(row.state == .inferred && row.actor == name && row.routes == ["notification"])
                check(result.items.count == 1 && row.proof?.first?.channel == "notification")
            } else {
                check(row.state == .unknown && row.actor.isEmpty && row.proof?.isEmpty == true)
            }
            return
        }
        let image = try renderChatFixture(["First sample ready", "Second draft checked", "Third review tomorrow"],
            header: "Marble Studio", hide: 0, dark: action == "dark")
        let read = try sensor.evaluateFrame(image, surface: .chat, title: "WeChat", width: 1000,
                                            window: 8, policy: policy, force: true)
        guard case let .produced(_, events, _) = read.1 else { check(false); return }
        check(events.map { $0["actor"] as? String } == ["peer", "Quartz", "Quartz"])
        let count = await sensor.acknowledge(read, window: 8, generation: sensor.epoch, permitted: { true })
        let path = senderState.appendingPathComponent("sender_links.json")
        let ledgerExists = FileManager.default.fileExists(atPath: path.path)
        check(count == (action == "error" ? nil : action == "mixed" ? 2 : 3))
        if action == "learn" || action == "dark" || action == "watched" {
            check(ledgerExists)
            check(tracker.snapshot().labelIssues["links_saved"] == 3)
        } else {
            check(!ledgerExists)
        }
    }

    @MainActor private static func render(root: URL, page: RecallPage, to output: URL) throws {
        // A synthetic view in memory only. Never bring this window on screen.
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let model = RecallModel(root: root)
        model.page = page
        model.selected = page.items.firstIndex { $0.state == .inferred } ?? 0
        let scene = NSHostingView(rootView: RecallView(model: model))
        let frame = NSRect(x: 0, y: 0, width: 960, height: 670)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = scene
        scene.frame = frame
        scene.layoutSubtreeIfNeeded()
        let rep = scene.bitmapImageRepForCachingDisplay(in: frame)!
        scene.cacheDisplay(in: frame, to: rep)
        check(!window.isVisible)
        try rep.representation(using: .png, properties: [:])!.write(to: output)
    }
}
