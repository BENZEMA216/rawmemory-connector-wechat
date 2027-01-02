import ApplicationServices
import CryptoKit
import CoreGraphics
import Foundation
import ScreenCaptureKit
import Vision

/// Images stay in memory while the same window is visible and permitted.
final class NativeWeChatOCRSensor {
    let engine: EngineManager
    let isPaused: () -> Bool
    private let onCaptureSummary: (String, Int) -> Void

    private let foregroundSampler = ForegroundSampler()
    private let sidebar = SidebarDelivery()
    let stateLock = NSLock()
    private var lastFrameHashes: [UInt32: String] = [:]
    var seenArticleParagraphs: [String: Set<String>] = [:]
    var seenSurfaceFingerprints: Set<String> = []
    private var inFlight: Bool = false
    private var inFlightStartedAt: TimeInterval? = nil
    private var activeCaptureTask: Task<Void, Never>? = nil
    private var activeCaptureID: UInt64? = nil
    private var nextCaptureID: UInt64 = 0
    var captureTimeoutSeconds: TimeInterval = 12.0
    var inFlightWatchdogSeconds: TimeInterval = 32.0

    enum CapturedWindowSurface: String, Equatable {
        case chat
        case moments
        case article
        case favorites
        case channelsVideo
        case miniProgram
        case ignore
    }

    enum SurfaceCaptureOutcome {
        case produced(label: String, events: [[String: Any]], commit: CaptureCommit)
        case held(HeaderMiss, commit: () -> Bool)
        case alreadyCaptured
        case noCandidates, noHeader(HeaderMiss), noBody
    }

    struct ActiveArticleContext {
        let articleID: String
        let title: String
        let accountName: String
    }

    var activeArticleByWindow: [UInt32: ActiveArticleContext] = [:]
    var seenArticleTexts: [String: [String]] = [:]
    var seenMomentNormalizedBodies: [String] = []

    private func getFrameHash(for wid: UInt32) -> String? {
        stateLock.withLock { lastFrameHashes[wid] }
    }

    static let chromeExact: Set<String> = [
        "微信", "WeChat", "搜索", "Search", "聊天", "通讯录", "收藏", "朋友圈", "视频号",
        "看一看", "搜一搜", "小程序", "发送", "Send", "表情", "发送文件", "截图", "聊天记录",
        "语音通话", "视频通话", "置顶", "更多", "折叠置顶聊天", "以下为新消息", "查看更多消息", "...", "···",
    ]
    static let noiseExact: Set<String> = [
        "[动画表情]", "[表情]", "[图片]", "[语音]", "[视频]", "[Sticker]", "[Photo]", "[Image]", "[Emoji]",
    ]

    init(
        engine: EngineManager,
        isPaused: @escaping () -> Bool,
        onCaptureSummary: @escaping (String, Int) -> Void
    ) {
        self.engine = engine
        self.isPaused = isPaused
        self.onCaptureSummary = onCaptureSummary
    }

    private(set) var epoch: UInt64 = 0
    var continuity = SamplingContinuity()
    var chatHistory: ChatHistory?
    var uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    // Called with stateLock held. Title continuity cannot outlive sampling.
    func endChat() {
        continuity.interrupt()
        chatHistory = nil
    }
    private var lastWindow: UInt32?
    private var lastPolicy: ChatAmbientPolicy?
    private var lastSample: TimeInterval?

    func interrupt(onlyIfCurrent generation: UInt64? = nil) {
        let staleTask: Task<Void, Never>? = stateLock.withLock {
            // A timed-out capture may finish after the watchdog started a
            // replacement. Its defer must not cancel the replacement task.
            if let generation, generation != epoch { return nil }
            epoch &+= 1
            lastWindow = nil
            lastSample = nil
            lastPolicy = nil
            endChat()
            lastFrameHashes.removeAll()
            activeArticleByWindow.removeAll()
            seenArticleTexts.removeAll()
            seenMomentNormalizedBodies.removeAll()
            seenArticleParagraphs.removeAll()
            seenSurfaceFingerprints.removeAll()
            let t = activeCaptureTask
            activeCaptureTask = nil
            return t
        }
        staleTask?.cancel()
    }

    /// Watchdog recovery for uncooperative ScreenCaptureKit XPC hangs that could otherwise wedge `inFlight` permanently.
    @discardableResult
    func recoverStaleInFlightIfNeeded(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        let (wasReset, staleTask): (Bool, Task<Void, Never>?) = stateLock.withLock {
            guard inFlight, let started = inFlightStartedAt, (now - started) >= inFlightWatchdogSeconds else {
                return (false, nil)
            }
            epoch &+= 1
            inFlight = false
            inFlightStartedAt = nil
            activeCaptureID = nil
            endChat()
            lastFrameHashes.removeAll()
            let t = activeCaptureTask
            activeCaptureTask = nil
            return (true, t)
        }
        if wasReset {
            staleTask?.cancel()
            engine.health?.recordOcrWatchdogReset()
            fputs("[wechat-connector] ocr_watchdog_reset\n", stderr)
            return true
        }
        return false
    }

    /// Test hook to simulate a stalled capture pass safely without calling ScreenCaptureKit.
    func simulateInFlightForTesting(startedAt: TimeInterval) {
        stateLock.withLock {
            nextCaptureID &+= 1
            inFlight = true
            inFlightStartedAt = startedAt
            activeCaptureID = nextCaptureID
            activeCaptureTask = Task { try? await Task.sleep(nanoseconds: 60_000_000_000) }
        }
    }

    /// Run a synthetic capture pass through the same `inFlight` / `activeCaptureID` / `interrupt()` lifecycle.
    func runLifecycleProbeForTesting(work: @escaping @Sendable () async -> Void) async {
        let now = ProcessInfo.processInfo.systemUptime
        let (generation, passID): (UInt64, UInt64) = stateLock.withLock {
            nextCaptureID &+= 1
            let pid = nextCaptureID
            inFlight = true
            inFlightStartedAt = now
            activeCaptureID = pid
            return (epoch, pid)
        }
        engine.health?.setOcrInFlight(true)
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                let stillOwned = self.stateLock.withLock { () -> Bool in
                    guard self.activeCaptureID == passID else { return false }
                    self.inFlight = false
                    self.inFlightStartedAt = nil
                    self.activeCaptureTask = nil
                    self.activeCaptureID = nil
                    return true
                }
                if stillOwned { self.engine.health?.setOcrInFlight(false) }
            }
            await work()
            // Mimic unaccepted runCapturePass defer calling interrupt() before returning.
            self.interrupt(onlyIfCurrent: generation)
        }
        stateLock.withLock {
            if activeCaptureID == passID && inFlight {
                activeCaptureTask = task
            }
        }
        await task.value
    }

    var isCaptureInFlight: Bool {
        stateLock.withLock { inFlight }
    }

    func setWeChatFrontmost(_ active: Bool) {
        stop()
        guard active else { return }
        foregroundSampler.start { [weak self] in
            self?.triggerScan(force: false)
        }
    }

    func stop() {
        foregroundSampler.stop()
        sidebar.suspend()
        interrupt()
    }

    func triggerScan(force: Bool) {
        let paused = isPaused()
        let screenGranted = CGPreflightScreenCaptureAccess()
        if let (_, logLine) = engine.health?.updatePermissions(
            screenCapture: screenGranted,
            accessibility: AXIsProcessTrusted(),
            paused: paused
        ), let logLine {
            fputs(logLine, stderr)
        }
        guard !paused, screenGranted else { interrupt(); return }
        guard let window = CaptureBoundary.frontWindow() else {
            engine.health?.recordRead(.noWindow)
            interrupt()
            return
        }
        let policy = ChatAmbientPolicy.load(from: engine.dataDir)
        guard policy.ambientOcrEnabled || policy.captureMomentsEnabled ||
                policy.captureArticlesEnabled || policy.captureFavoritesEnabled ||
                policy.captureChannelsEnabled || policy.captureMiniProgramEnabled else { interrupt(); return }

        let now = ProcessInfo.processInfo.systemUptime
        _ = recoverStaleInFlightIfNeeded(now: now)
        if stateLock.withLock({
            lastWindow != window || lastPolicy != policy || now - (lastSample ?? now) > 7.5
        }) { interrupt() }
        guard let (generation, passID): (UInt64, UInt64) = stateLock.withLock({
            guard !inFlight else { return nil }
            nextCaptureID &+= 1
            let pid = nextCaptureID
            inFlight = true
            inFlightStartedAt = now
            activeCaptureID = pid
            lastWindow = window
            lastPolicy = policy
            lastSample = now
            return (epoch, pid)
        }) else { return }
        engine.health?.setOcrInFlight(true)
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                let stillOwned = self.stateLock.withLock { () -> Bool in
                    guard self.activeCaptureID == passID else { return false }
                    self.inFlight = false
                    self.inFlightStartedAt = nil
                    self.activeCaptureTask = nil
                    self.activeCaptureID = nil
                    return true
                }
                if stillOwned {
                    self.engine.health?.setOcrInFlight(false)
                }
            }
            await self.runCapturePass(policy: policy, force: force, window: window, generation: generation)
        }
        stateLock.withLock {
            if activeCaptureID == passID && inFlight {
                activeCaptureTask = task
            }
        }
    }

    private func permitted(_ policy: ChatAmbientPolicy, window: UInt32, generation: UInt64) -> Bool {
        !isPaused() && CaptureBoundary.frontWindow() == window &&
        ChatAmbientPolicy.load(from: engine.dataDir) == policy && stateLock.withLock { epoch == generation }
    }

    static let momentsChromeExact: Set<String> = [
        "朋友圈", "Moments", "刷新", "消息", "赞", "评论", "全文", "收起", "删除", "拍摄", "发朋友圈",
        "新消息", "轻触更换相册封面", "查看", "更多", "...", "···", "取消",
    ]
    static let articleChromeExact: Set<String> = [
        "微信", "WeChat", "返回", "前进", "刷新", "浮窗", "转发", "收藏", "分享", "赞", "在看",
        "写留言", "发消息", "关注", "已关注", "原创", "阅读原文", "轻触阅读原文", "微信扫一扫",
        "在默认浏览器中打开", "复制链接", "调整字体", "投诉", "搜索页面内容", "更多", "...", "···",
    ]

    private struct UncheckedBox<T>: @unchecked Sendable {
        let value: T
    }

    private func runCapturePass(policy: ChatAmbientPolicy, force: Bool, window: UInt32, generation: UInt64) async {
        let controls = ChatControlStamp(in: engine.dataDir)
        let stillPermitted = { [self] in
            permitted(policy, window: window, generation: generation) &&
                ChatControlStamp(in: engine.dataDir) == controls
        }
        var accepted = false
        defer { if !accepted { interrupt(onlyIfCurrent: generation) } }
        let timeoutSec = captureTimeoutSeconds
        do {
            let contentBox = try await AsyncTimeout.run(seconds: timeoutSec, stage: "shareable_content") {
                let c = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                return UncheckedBox(value: c)
            }
            let content = contentBox.value
            guard let win = content.windows.first(where: { $0.windowID == window }),
                  win.windowLayer == 0, win.isOnScreen, win.frame.width >= 320, win.frame.height >= 320,
                  stillPermitted() else { return }
            let title = (win.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let surface = classifyWindowSurface(bundleIdentifier: win.owningApplication?.bundleIdentifier ?? "",
                                                title: title)
            guard Self.enabled(surface, policy) else { return }
            let filterBox = UncheckedBox(value: SCContentFilter(desktopIndependentWindow: win))
            let cfg = SCStreamConfiguration()
            cfg.width = max(1, Int(win.frame.width) * 2)
            cfg.height = max(1, Int(win.frame.height) * 2)
            cfg.showsCursor = false
            cfg.ignoreShadowsSingleWindow = true
            let cfgBox = UncheckedBox(value: cfg)

            let imageBox = try await AsyncTimeout.run(seconds: timeoutSec, stage: "screenshot_capture") {
                let img = try await SCScreenshotManager.captureImage(
                    contentFilter: filterBox.value,
                    configuration: cfgBox.value
                )
                return UncheckedBox(value: img)
            }
            let image = imageBox.value
            guard stillPermitted() else { return }
            if let controls, SidebarDelivery.eligible(bundle: win.owningApplication?.bundleIdentifier,
                                                      surface: surface, title: title, policy: policy),
               LocalSupplement.personalMode(engine.dataDir), LocalSupplement.pluginApproved(engine.dataDir) {
                let pane = detectPaneLeft(cgImage: image, hasSidebar: true)
                sidebar.offer(image, paneLeft: pane, window: window, policy: policy, controls: controls,
                              observed: Int64(Date().timeIntervalSince1970 * 1000), engine: engine) { [weak self] in
                    guard let self, !self.isPaused(), CaptureBoundary.frontWindow() == window else { return false }
                    return ChatControlStamp(in: self.engine.dataDir) == controls &&
                        LocalSupplement.personalMode(self.engine.dataDir) && LocalSupplement.pluginApproved(self.engine.dataDir)
                }
            }
            let frame = try evaluateFrame(image, surface: surface, title: title, width: win.frame.width,
                                          window: window, policy: policy, force: force)
            let result = await acknowledge(frame, window: window, generation: generation, permitted: stillPermitted)
            accepted = result != nil
        } catch let timeout as CaptureTimeoutError {
            engine.health?.recordOcrTimeout()
            fputs("[wechat-connector] ocr_capture_timeout stage=\(timeout.stage)\n", stderr)
        } catch is CancellationError {
            // Cancelled cleanly by interrupt or foreground switch.
        } catch {
            engine.health?.recordRead(.error)
            // An unreadable window breaks continuity. Retry from a fresh frame on the next tick.
        }
    }

    func evaluateFrame(
        _ image: CGImage, surface: CapturedWindowSurface, title: String, width: Double,
        window: UInt32, policy: ChatAmbientPolicy, force: Bool
    ) throws -> (String, SurfaceCaptureOutcome) {
        guard !isPaused(), Self.enabled(surface, policy) else { return ("", .noCandidates) }
        let generic = Self.genericWindowTitle(title)
        let left = surface == .chat ? detectPaneLeft(cgImage: image, hasSidebar: generic || width >= 680) : 0.02
        let floor = surface == .chat ? inputBoundary(cgImage: image, paneLeft: left) : 0.06
        let hash = computeFrameHash(cgImage: image, paneLeft: left, heightRatio: 1 - floor)
        let frame = hash.isEmpty ? "" : surface.rawValue + "|" + EngineManager.sha256Prefix(title) + "|" + hash
        if !force, !frame.isEmpty, getFrameHash(for: window) == frame {
            // The pane digest deliberately excludes the sidebar. A selection
            // change can precede the body repaint, including A → B → A.
            if surface == .chat, let scope = stateLock.withLock({ chatHistory?.scope }) {
                let proof = ChatWindowProof(image, window: window, paneLeft: left, inputFloor: floor,
                                            nativeTitle: generic ? nil : title)
                if scope.window != proof || scope.policy != policy || scope.day != utcDayString() ||
                    scope.controls != ChatControlStamp(in: engine.dataDir) {
                    return (frame, .noCandidates)
                }
            }
            return (frame, .alreadyCaptured)
        }
        let outcome = try routeCapturedImage(image, surface: surface, windowTitle: title, genericTitle: generic,
                                             paneLeft: left, inputFloor: floor, window: window, policy: policy)
        return (frame, outcome)
    }

    func acknowledge(
        _ read: (String, SurfaceCaptureOutcome), window: UInt32,
        generation: UInt64, permitted: () -> Bool
    ) async -> Int? {
        guard permitted() else { return nil }
        let (frame, outcome) = read
        switch outcome {
        case .alreadyCaptured:
            return stateLock.withLock {
                guard epoch == generation else { return nil }
                engine.health?.recordRead(.unchanged)
                let now = uptime()
                continuity.observeUnchanged(now: now)
                chatHistory?.heartbeat(at: now)
                if !frame.isEmpty { lastFrameHashes[window] = frame }
                return 0
            }
        case .held(let miss, let commit):
            return stateLock.withLock {
                guard epoch == generation else { return nil }
                engine.health?.recordRead(.headerMiss(miss))
                // A restored title may redraw exactly the last acknowledged frame.
                // It must be read again before pending text can leave memory.
                lastFrameHashes.removeValue(forKey: window)
                guard commit() else { return nil }
                engine.health?.recordTitleHold()
                return 0
            }
        case .noCandidates:
            engine.health?.recordRead(.noCandidates)
            return nil
        case .noHeader(let miss):
            engine.health?.recordRead(.headerMiss(miss))
            return nil
        case .noBody:
            engine.health?.recordRead(.noBody)
            return nil
        case .produced(let label, let events, let commit):
            // Delivery can wait behind another channel. Expiry or an
            // interrupt while queued must revoke the provisional evidence.
            let reliesOnHistory = events.contains { row in
                guard let ctx = row["context"] as? [String: Any] else { return false }
                return ctx["title_evidence"] != nil || ctx["sender_evidence"] as? String == "later_label"
                    || ctx["sender_evidence"] as? String == "continuous_bubble"
            }
            func evidenceIsLive() -> Bool {
                guard reliesOnHistory else { return true }
                return stateLock.withLock {
                    guard epoch == generation, let current = chatHistory,
                          current.scope.window.window == window, current.valid(at: uptime()) else { return false }
                    return current.scope.controls == ChatControlStamp(in: engine.dataDir)
                }
            }
            guard evidenceIsLive() else { return nil }
            engine.health?.recordChatCandidates(events)
            let result = await engine.ingestBatch(events, learning: commit.learning, while: { permitted() && evidenceIsLive() })
            engine.health?.recordOutcome(.ocr, candidates: events.count, created: result)
            guard let created = result, permitted() else { return nil }
            let accepted = stateLock.withLock {
                guard epoch == generation else { return false }
                if !frame.isEmpty { lastFrameHashes[window] = frame }
                commit()
                return true
            }
            guard accepted else { return nil }
            if created > 0 {
                engine.health?.recordCaptureSuccess(channel: "ocr")
                await MainActor.run { self.onCaptureSummary(label, created) }
            }
            return created
        }
    }

    func utcDayString() -> String {
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd"
        df.timeZone = TimeZone(secondsFromGMT: 0)
        return df.string(from: Date())
    }
}
