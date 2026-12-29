import ApplicationServices
import CryptoKit
import CoreGraphics
import Foundation
import ScreenCaptureKit
import Vision

/// In-process macOS WeChat 4.x Apple Vision OCR sensor (`Raw Memory.app` signed identity, zero disk screenshots).
final class NativeWeChatOCRSensor {
    private let engine: EngineManager
    private let isPaused: () -> Bool
    private let onCaptureSummary: (String, Int) -> Void

    private var foregroundTimer: Timer?
    private let stateLock = NSLock()
    private var lastFrameHashes: [UInt32: String] = [:]
    private var seenArticleParagraphs: [String: Set<String>] = [:]
    private var seenSurfaceFingerprints: Set<String> = []
    private var inFlight: Bool = false
    private var inFlightStartedAt: TimeInterval? = nil
    private var activeCaptureTask: Task<Void, Never>? = nil
    private var activeCaptureID: UInt64? = nil
    private var nextCaptureID: UInt64 = 0
    var captureTimeoutSeconds: TimeInterval = 12.0
    var inFlightWatchdogSeconds: TimeInterval = 32.0

    private enum WeChatWindowSurface {
        case chat
        case moments
        case article
        case favorites
        case channelsVideo
        case miniProgram
        case ignore
    }

    private func getFrameHash(for wid: UInt32) -> String? {
        stateLock.withLock { lastFrameHashes[wid] }
    }

    private func filterNewArticleParagraphs(articleID: String, paragraphs: [String]) -> [String] {
        stateLock.withLock {
            var seen = seenArticleParagraphs[articleID] ?? []
            var fresh: [String] = []
            for p in paragraphs {
                let norm = p.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                guard norm.count >= 4 else { continue }
                let key = EngineManager.sha256Prefix(norm.lowercased(), length: 16)
                if !seen.contains(key) {
                    seen.insert(key)
                    fresh.append(p)
                }
            }
            if seen.count > 800 {
                seen = Set(seen.prefix(400))
            }
            if seenArticleParagraphs.count > 160 {
                seenArticleParagraphs.removeAll(keepingCapacity: true)
            }
            seenArticleParagraphs[articleID] = seen
            return fresh
        }
    }

    private func rememberSurfaceFingerprint(_ fp: String) -> Bool {
        stateLock.withLock {
            if seenSurfaceFingerprints.contains(fp) { return false }
            if seenSurfaceFingerprints.count > 2000 {
                seenSurfaceFingerprints.removeAll(keepingCapacity: true)
            }
            seenSurfaceFingerprints.insert(fp)
            return true
        }
    }

    private static let chromeExact: Set<String> = [
        "微信", "WeChat", "搜索", "Search", "聊天", "通讯录", "收藏", "朋友圈", "视频号",
        "看一看", "搜一搜", "小程序", "发送", "Send", "表情", "发送文件", "截图", "聊天记录",
        "语音通话", "视频通话", "置顶", "更多", "折叠置顶聊天", "以下为新消息", "查看更多消息", "...", "···",
    ]
    private static let noiseExact: Set<String> = [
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

    private var epoch: UInt64 = 0
    private var continuity = SamplingContinuity()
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
            continuity.interrupt()
            lastFrameHashes.removeAll()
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
            continuity.interrupt()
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
        triggerScan(force: false)
        foregroundTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            self?.triggerScan(force: false)
        }
    }

    func stop() {
        foregroundTimer?.invalidate()
        foregroundTimer = nil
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
        guard !paused, screenGranted,
              let window = CaptureBoundary.frontWindow() else { interrupt(); return }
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

    private static let ignoredWindowKeywords: [String] = [
        "图片查看", "图片与视频", "文件预览", "设置", "偏好设置", "通讯录", "登录", "微信登录",
        "语音通话", "视频通话", "settings", "preferences",
    ]
    private static let momentsChromeExact: Set<String> = [
        "朋友圈", "Moments", "刷新", "消息", "赞", "评论", "全文", "收起", "删除", "拍摄", "发朋友圈",
        "新消息", "轻触更换相册封面", "查看", "更多", "...", "···", "取消",
    ]
    private static let articleChromeExact: Set<String> = [
        "微信", "WeChat", "返回", "前进", "刷新", "浮窗", "转发", "收藏", "分享", "赞", "在看",
        "写留言", "发消息", "关注", "已关注", "原创", "阅读原文", "轻触阅读原文", "微信扫一扫",
        "在默认浏览器中打开", "复制链接", "调整字体", "投诉", "搜索页面内容", "更多", "...", "···",
    ]

    private func classifyWindow(_ win: SCWindow) -> WeChatWindowSurface {
        let bundle = win.owningApplication?.bundleIdentifier ?? ""
        let title = (win.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = title.lowercased()

        // 1. WeChat Built-in Browser (Official Account articles, Top Stories, Search web pages)
        if bundle == "com.tencent.flue.WeChatAppEx" {
            return .article
        }
        // 2. WeChat Mini Programs
        if bundle == "com.tencent.flue.WeApp" {
            return .miniProgram
        }
        // 3. Main WeChat application (`com.tencent.xinWeChat`)
        let isMainWX = bundle == "com.tencent.xinWeChat"
        guard isMainWX else { return .ignore }

        if Self.ignoredWindowKeywords.contains(where: { title.contains($0) || lower == $0 }) {
            return .ignore
        }
        if title == "朋友圈" || lower == "moments" {
            return .moments
        }
        if title == "视频号" || lower == "channels" {
            return .channelsVideo
        }
        if title == "收藏" || lower == "favorites" || title == "订阅号消息" {
            return .favorites
        }
        if title == "看一看" || title == "搜一搜" || title == "公众号" {
            return .article
        }
        if title == "小程序" || lower == "mini program" {
            return .miniProgram
        }
        return .chat
    }

    private struct UncheckedBox<T>: @unchecked Sendable {
        let value: T
    }

    private func runCapturePass(policy: ChatAmbientPolicy, force: Bool, window: UInt32, generation: UInt64) async {
        let stillPermitted = { [self] in permitted(policy, window: window, generation: generation) }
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
            let surface = classifyWindow(win)
            switch surface {
            case .chat: guard policy.ambientOcrEnabled || policy.captureFavoritesEnabled else { return }
            case .moments: guard policy.captureMomentsEnabled else { return }
            case .article: guard policy.captureArticlesEnabled else { return }
            case .favorites: guard policy.captureFavoritesEnabled else { return }
            case .channelsVideo: guard policy.captureChannelsEnabled else { return }
            case .miniProgram: guard policy.captureMiniProgramEnabled else { return }
            case .ignore: return
            }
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
            let winTitle = (win.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let genericTitle = winTitle.isEmpty || winTitle == "微信" || winTitle.lowercased() == "wechat"
            let paneLeft = surface == .chat
                ? detectPaneLeft(cgImage: image, hasSidebar: genericTitle || win.frame.width >= 680)
                : 0.02
            let floor = surface == .chat ? inputBoundary(cgImage: image, paneLeft: paneLeft) : 0.06
            let frame = computeFrameHash(cgImage: image, paneLeft: paneLeft, heightRatio: 1 - floor)
            if !force, !frame.isEmpty, getFrameHash(for: window) == frame {
                engine.health?.recordRead(.unchanged)
                stateLock.withLock { continuity.observeUnchanged(now: ProcessInfo.processInfo.systemUptime) }
                accepted = true
                return
            }

            let built: (String, [[String: Any]])?
            if surface == .chat {
                guard let header = try readChatHeader(image, paneLeft: paneLeft) else {
                    engine.health?.recordRead(.noCandidates)
                    return
                }
                if genericTitle, ["订阅号消息", "收藏", "收藏详情"].contains(header.label) {
                    guard policy.captureFavoritesEnabled else { return }
                    stateLock.withLock { continuity.interrupt() }
                    let obs = try runVisionOCR(on: image, probeGreen: false)
                    built = buildSurfaceSnapshotEvents(observations: obs, surface: .favorites,
                                                       windowTitle: header.label, paneLeft: paneLeft, policy: policy)
                } else {
                    built = try recognizeChat(image, paneLeft: paneLeft, inputFloor: floor, window: window,
                                              windowTitle: genericTitle ? nil : winTitle, policy: policy, header: header)
                }
            } else {
                stateLock.withLock { continuity.interrupt() }
                let obs = try runVisionOCR(on: image, probeGreen: false)
                switch surface {
                case .moments: built = buildMomentEvents(observations: obs, policy: policy)
                case .article: built = buildArticleEvents(observations: obs, windowTitle: winTitle, policy: policy)
                case .favorites, .channelsVideo, .miniProgram:
                    built = buildSurfaceSnapshotEvents(observations: obs, surface: surface, windowTitle: winTitle,
                                                       paneLeft: paneLeft, policy: policy)
                default: return
                }
            }
            guard stillPermitted() else { return }
            guard let (label, events) = built, !events.isEmpty else {
                engine.health?.recordRead(.noCandidates)
                return
            }
            let result = await engine.ingestBatch(events, while: stillPermitted)
            engine.health?.recordOutcome(.ocr, candidates: events.count, created: result)
            guard let created = result, stillPermitted() else { return }
            accepted = stateLock.withLock {
                guard epoch == generation else { return false }
                lastFrameHashes[window] = frame
                return true
            }
            if accepted && created > 0 {
                engine.health?.recordCaptureSuccess(channel: "ocr")
                await MainActor.run { self.onCaptureSummary(label, created) }
            }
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

    func recognizeChat(_ image: CGImage, paneLeft: Double, inputFloor: Double, window: UInt32,
                       windowTitle: String?, policy: ChatAmbientPolicy,
                       header: ChatHeader? = nil) throws -> (String, [[String: Any]])? {
        guard policy.ambientOcrEnabled, !isPaused(),
              let header = try header ?? readChatHeader(image, paneLeft: paneLeft),
              header.bodyTop > inputFloor else { return nil }
        let rawTitle = header.label
        guard !Self.chromeExact.contains(rawTitle),
              ChatAmbientPolicy.isPlausibleChatTitle(rawTitle) else { return nil }
        let title = WeChatText.singleLine(WeChatText.sanitize(rawTitle, as: .ocrTitle))
        guard windowTitle.map({ ChatAmbientPolicy.canonicalSessionKey(for: WeChatText.sanitize($0, as: .title)) ==
                  ChatAmbientPolicy.canonicalSessionKey(for: title) }) ?? true,
              let resolved = policy.resolveSession(for: title, knownSessions: engine.snapshotKnownSessions()),
              policy.isTitleAllowedForOCR(title, sid: resolved.sid)
        else { return nil }
        // Vision uses bottom-left coordinates. Discard sidebar and draft input before recognizing chat text.
        let area = CGRect(x: paneLeft, y: inputFloor, width: 1 - paneLeft, height: header.bodyTop - inputFloor)
        let (obs, rgba) = try runVisionOCRWithBuffer(on: image, probeGreen: true, region: area)
        return buildEvents(observations: obs, paneLeft: paneLeft, overrideTitle: rawTitle, policy: policy,
                           window: window, inputFloor: inputFloor, headerBottom: header.bodyTop, rgba: rgba)
    }

    private func estimatePaneLeft(width: Int, hasSidebar: Bool) -> Double {
        guard hasSidebar else { return 0.02 }
        let logicalW = width >= 1800 ? Double(width) / 2.0 : Double(width)
        return min(0.38, max(0.22, 325.0 / max(1.0, logicalW)))
    }

    /// Detect the vertical 1px/2px separator column between WeChat's chat-list sidebar and right chat pane in <1ms.
    func detectPaneLeft(cgImage: CGImage, hasSidebar: Bool) -> Double {
        let fallback = estimatePaneLeft(width: cgImage.width, hasSidebar: hasSidebar)
        guard hasSidebar, cgImage.width >= 600, cgImage.height >= 400 else { return fallback }
        let sampleW = 320
        let sampleH = 120
        var gray = [UInt8](repeating: 0, count: sampleW * sampleH)
        let cs = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &gray, width: sampleW, height: sampleH, bitsPerComponent: 8,
            bytesPerRow: sampleW, space: cs, bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return fallback }
        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))

        let xMin = Int(Double(sampleW) * 0.22)
        let xMax = Int(Double(sampleW) * 0.44)
        let yStart = Int(Double(sampleH) * 0.16)
        let yEnd = Int(Double(sampleH) * 0.78)
        let rowCount = max(1, yEnd - yStart)

        var bestX = -1
        var bestScore = 0.0
        for x in xMin...xMax {
            var edgeHits = 0
            var lumSum = 0
            var lumSqSum = 0
            for y in yStart..<yEnd {
                let c = Int(gray[y * sampleW + x])
                let l = Int(gray[y * sampleW + max(0, x - 2)])
                let r = Int(gray[y * sampleW + min(sampleW - 1, x + 2)])
                if abs(c - l) >= 5 || abs(c - r) >= 5 || abs(l - r) >= 6 {
                    edgeHits += 1
                }
                lumSum += c
                lumSqSum += c * c
            }
            let edgeRatio = Double(edgeHits) / Double(rowCount)
            if edgeRatio < 0.72 { continue }
            let mean = Double(lumSum) / Double(rowCount)
            let variance = max(0.0, Double(lumSqSum) / Double(rowCount) - mean * mean)
            // True UI dividers have very low vertical luminance variance
            if variance <= 90.0 {
                let score = edgeRatio * 100.0 - variance * 0.25
                if score > bestScore {
                    bestScore = score
                    bestX = x
                }
            }
        }
        guard bestX > 0 else { return fallback }
        return min(0.45, max(0.20, Double(bestX) / Double(sampleW) + 0.006))
    }

    /// A resized composer can be much taller than the default. Look for a full-width rule above it.
    func inputBoundary(cgImage: CGImage, paneLeft: Double) -> Double {
        let width = 160, height = min(1200, cgImage.height)
        let fallback = 0.20
        guard height >= 100, let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ), let pixels = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return fallback }
        ctx.interpolationQuality = .medium
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        let start = Int((paneLeft + 0.03) * Double(width))
        let end = width - 4
        guard start < end else { return fallback }
        for row in (height * 35 / 100)...(height * 81 / 100) {
            var changes = 0
            for col in start..<end {
                let position = row * width + col
                let above = Int(pixels[position - width * 2])
                let below = Int(pixels[position + width * 2])
                let here = Int(pixels[position])
                if abs(here - above) >= 6 || abs(here - below) >= 6 { changes += 1 }
            }
            if changes * 10 >= (end - start) * 9 {
                return max(fallback, 1.0 - Double(row) / Double(height) + 0.005)
            }
        }
        return fallback
    }

    /// Preserve small glyph changes. Never use a failed render as the unchanged-frame sentinel.
    func computeFrameHash(cgImage: CGImage, paneLeft: Double, heightRatio: Double = 0.80) -> String {
        let x = Int(Double(cgImage.width) * paneLeft)
        let w = cgImage.width - x, h = Int(Double(cgImage.height) * heightRatio)
        guard w > 0, h > 0, w <= 16384, h <= 16384,
              let target = cgImage.cropping(to: CGRect(x: x, y: 0, width: w, height: h)),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let bytes = ctx.data else { return "" }
        ctx.draw(target, in: CGRect(x: 0, y: 0, width: w, height: h))
        let digest = withExtendedLifetime(ctx) {
            SHA256.hash(data: UnsafeRawBufferPointer(start: bytes, count: w * h))
        }
        return "\(x):\(w):\(h):" + digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    struct ObsItem {
        var text: String
        var x: Double
        var y: Double
        var w: Double
        var h: Double
        var confidence: Float
        var isGreen: Bool

        func cleaned(header: Bool = false) -> ObsItem? {
            guard confidence >= (header ? 0.35 : 0.30) else { return nil }
            var item = self
            item.text = WeChatText.sanitize(text, as: header ? .ocrTitle : .ocr)
            guard item.text.unicodeScalars.count > 3 || confidence >= 0.50 else { return nil }
            // Vision often reads a group's member count as a separate, punctuation-heavy fragment.
            let memberCount = header && item.text.range(of: #"^[（(]\d+[）)]$"#, options: .regularExpression) != nil
            guard memberCount || OCRQuality.accepts(item.text, title: header) else { return nil }
            return item
        }
    }

    struct RGBABuffer {
        let width: Int
        let height: Int
        let bytes: [UInt8]
        let area: CGRect

        init?(cgImage: CGImage, area: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)) {
            let w = cgImage.width
            let h = cgImage.height
            guard w > 0 && h > 0 else { return nil }
            var buf = [UInt8](repeating: 0, count: w * h * 4)
            let cs = CGColorSpaceCreateDeviceRGB()
            let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            guard let ctx = CGContext(
                data: &buf, width: w, height: h, bitsPerComponent: 8,
                bytesPerRow: w * 4, space: cs, bitmapInfo: info
            ) else { return nil }
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            self.width = w
            self.height = h
            self.bytes = buf
            self.area = area
        }

        @inline(__always)
        private static func isGreenPixel(r: Int, g: Int, b: Int) -> Bool {
            g >= 115 && (g - r) >= 24 && (g - b) >= 18
        }

        func isGreenBubble(bbox: CGRect) -> Bool {
            let leftPx = Int(bbox.minX * Double(width))
            let rightPx = Int(bbox.maxX * Double(width))
            let topPx = Int((1.0 - bbox.maxY) * Double(height))
            let botPx = Int((1.0 - bbox.minY) * Double(height))
            let midX = (leftPx + rightPx) / 2
            let midY = (topPx + botPx) / 2
            let padX = max(4, min(14, width / 140))
            let padY = max(3, min(10, height / 140))
            let probes = [
                (leftPx - padX, midY), (rightPx + padX, midY),
                (midX, topPx - padY), (midX, botPx + padY),
                (leftPx + 2, topPx - padY), (rightPx - 2, botPx + padY),
            ]
            var hits = 0
            for (px, py) in probes {
                guard px >= 0 && px < width && py >= 0 && py < height else { continue }
                let idx = (py * width + px) * 4
                let r = Int(bytes[idx]), g = Int(bytes[idx + 1]), b = Int(bytes[idx + 2])
                if Self.isGreenPixel(r: r, g: g, b: b) {
                    hits += 1
                }
            }
            return hits >= 2
        }

        private func peerBubbleFillLuma(bbox: CGRect) -> Int? {
            guard area.width > 0, area.height > 0 else { return nil }
            let localMinX = (bbox.minX - area.minX) / area.width
            let localMaxX = (bbox.maxX - area.minX) / area.width
            let localMinY = (bbox.minY - area.minY) / area.height
            let localMaxY = (bbox.maxY - area.minY) / area.height
            let leftPx = Int(localMinX * Double(width))
            let rightPx = Int(localMaxX * Double(width))
            let topPx = Int((1.0 - localMaxY) * Double(height))
            let botPx = Int((1.0 - localMinY) * Double(height))
            let midX = (leftPx + rightPx) / 2
            let midY = (topPx + botPx) / 2
            let padX = max(3, min(8, width / 180))
            let padY = max(2, min(6, height / 200))
            let probes = [
                (leftPx - padX, midY), (rightPx + padX, midY),
                (midX, topPx - padY), (midX, botPx + padY),
                (leftPx + 2, topPx - padY), (rightPx - 2, botPx + padY),
            ]
            var lumas: [Int] = []
            for (px, py) in probes {
                guard px >= 0 && px < width && py >= 0 && py < height else { continue }
                let idx = (py * width + px) * 4
                let r = Int(bytes[idx]), g = Int(bytes[idx + 1]), b = Int(bytes[idx + 2])
                if max(r, max(g, b)) - min(r, min(g, b)) <= 14 {
                    lumas.append((r + g + b) / 3)
                }
            }
            guard !lumas.isEmpty else { return nil }
            lumas.sort()
            return lumas[lumas.count / 2]
        }

        /// Check whether chat-canvas background separates two consecutive same-side OCR lines into distinct bubbles.
        /// Coordinates are in full-image Vision bottom-left normalized space.
        func hasBubbleGap(prevBox: CGRect, nextBox: CGRect, isGreen: Bool) -> Bool {
            guard area.width > 0, area.height > 0 else { return false }
            let overlapLo = max(prevBox.minX, nextBox.minX)
            let overlapHi = min(prevBox.maxX, nextBox.maxX)
            // When indented code/JSON inside a single bubble produces disjoint X spans, probe nextBox's span
            // (a genuine inter-bubble gap still runs continuously across the chat background).
            let xLo = overlapHi > overlapLo ? overlapLo : nextBox.minX
            let xHi = overlapHi > overlapLo ? overlapHi : nextBox.maxX
            guard xHi > xLo else { return true }

            let localYTop = (prevBox.minY - area.minY) / area.height
            let localYBot = (nextBox.maxY - area.minY) / area.height
            let rawStart = max(0, min(height - 1, Int((1.0 - localYTop) * Double(height))))
            let rawEnd = max(0, min(height - 1, Int((1.0 - localYBot) * Double(height))))
            let pyStart = rawEnd - rawStart >= 5 ? rawStart + 1 : rawStart
            let pyEnd = rawEnd - rawStart >= 5 ? rawEnd - 1 : rawEnd
            let minBgRows = max(3, height / 250)
            guard pyEnd - pyStart + 1 >= minBgRows else { return false }

            let localXLo = (xLo - area.minX) / area.width
            let localXHi = (xHi - area.minX) / area.width
            let pxLo = max(0, min(width - 1, Int(localXLo * Double(width))))
            let pxHi = max(0, min(width - 1, Int(localXHi * Double(width))))
            guard pxHi > pxLo else { return false }

            let sampleCount = 7
            let span = pxHi - pxLo
            let inset = min(4, span / 8)
            let colStart = pxLo + inset
            let colEnd = max(colStart, pxHi - inset)
            let cols: [Int] = (0..<sampleCount).map { i in
                colStart + (colEnd - colStart) * i / max(1, sampleCount - 1)
            }

            if isGreen {
                var consecutiveBgRows = 0
                for py in pyStart...pyEnd {
                    var greenHits = 0
                    for px in cols {
                        let idx = (py * width + px) * 4
                        let r = Int(bytes[idx]), g = Int(bytes[idx + 1]), b = Int(bytes[idx + 2])
                        if Self.isGreenPixel(r: r, g: g, b: b) {
                            greenHits += 1
                        }
                    }
                    if greenHits <= 1 {
                        consecutiveBgRows += 1
                        if consecutiveBgRows >= minBgRows { return true }
                    } else {
                        consecutiveBgRows = 0
                    }
                }
                return false
            }

            guard let fillLuma = peerBubbleFillLuma(bbox: prevBox) else { return false }
            let isLightBubble = fillLuma >= 252
            let isDarkBubble = fillLuma >= 34 && fillLuma <= 95
            guard isLightBubble || isDarkBubble else { return false }

            var consecutiveBgRows = 0
            for py in pyStart...pyEnd {
                var bgHits = 0
                for px in cols {
                    let idx = (py * width + px) * 4
                    let r = Int(bytes[idx]), g = Int(bytes[idx + 1]), b = Int(bytes[idx + 2])
                    let luma = (r + g + b) / 3
                    let chroma = max(r, max(g, b)) - min(r, min(g, b))
                    if isLightBubble {
                        if (chroma <= 14 && luma >= 180 && luma <= fillLuma - 4)
                            || (chroma > 18 && luma >= 100)
                        {
                            bgHits += 1
                        }
                    } else {
                        if (chroma <= 14 && luma <= fillLuma - 6)
                            || (chroma > 18 && luma <= 120)
                        {
                            bgHits += 1
                        }
                    }
                }
                if bgHits >= sampleCount - 1 {
                    consecutiveBgRows += 1
                    if consecutiveBgRows >= minBgRows { return true }
                } else {
                    consecutiveBgRows = 0
                }
            }
            return false
        }
    }

    private func runVisionOCR(on cgImage: CGImage, probeGreen: Bool, region: CGRect? = nil) throws -> [ObsItem] {
        try runVisionOCRWithBuffer(on: cgImage, probeGreen: probeGreen, region: region).0
    }

    private func runVisionOCRWithBuffer(on cgImage: CGImage, probeGreen: Bool, region: CGRect? = nil) throws -> ([ObsItem], RGBABuffer?) {
        // Crop explicitly so recognition and pixel probes share a well-defined transform across Vision revisions.
        let source: CGImage
        let area: CGRect
        if let region {
            let w = CGFloat(cgImage.width), h = CGFloat(cgImage.height)
            let rect = CGRect(x: ceil(region.minX * w), y: ceil((1 - region.maxY) * h),
                              width: floor(region.maxX * w) - ceil(region.minX * w),
                              height: floor((1 - region.minY) * h) - ceil((1 - region.maxY) * h))
            guard !rect.isEmpty, rect.minX >= 0, rect.minY >= 0, rect.maxX <= w, rect.maxY <= h,
                  let crop = cgImage.cropping(to: rect) else { return ([], nil) }
            source = crop
            area = CGRect(x: rect.minX / w, y: 1 - rect.maxY / h, width: rect.width / w, height: rect.height / h)
        } else {
            source = cgImage
            area = CGRect(x: 0, y: 0, width: 1, height: 1)
        }
        let rgba = probeGreen ? RGBABuffer(cgImage: source, area: area) : nil
        var out: [ObsItem] = []
        var errOut: Error?
        let req = VNRecognizeTextRequest { r, e in
            if let e = e { errOut = e; return }
            guard let results = r.results as? [VNRecognizedTextObservation] else { return }
            for o in results {
                guard let top = o.topCandidates(1).first else { continue }
                let txt = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
                if txt.isEmpty { continue }
                let local = o.boundingBox
                let box = CGRect(x: area.minX + local.minX * area.width, y: area.minY + local.minY * area.height,
                                 width: local.width * area.width, height: local.height * area.height)
                out.append(ObsItem(
                    text: txt,
                    x: Double(box.origin.x),
                    y: Double(box.origin.y),
                    w: Double(box.size.width),
                    h: Double(box.size.height),
                    confidence: top.confidence,
                    isGreen: rgba?.isGreenBubble(bbox: local) ?? false
                ))
            }
        }
        req.recognitionLevel = .accurate
        req.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        req.usesLanguageCorrection = true
        let handler = VNImageRequestHandler(cgImage: source, options: [:])
        try handler.perform([req])
        if let e = errOut { throw e }
        return (out, rgba)
    }

    struct ChatHeader {
        let label: String
        /// Bottom-left Vision coordinates, excluding the divider.
        let bodyTop: Double
    }

    /// The capture is always requested at 2x. The title stays the same height in points even when
    /// a window is stretched across the display. A missing divider leaves an untrusted gap.
    private func headerBounds(_ image: CGImage, paneLeft: Double) -> (titleEnd: Int, bodyStart: Int) {
        let fallback = (100, 136)
        let width = 160, height = 150
        guard image.height >= 320, image.width >= 320,
              let strip = image.cropping(to: CGRect(x: 0, y: 0, width: image.width, height: height)),
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let pixels = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return fallback }
        ctx.interpolationQuality = .medium
        ctx.draw(strip, in: CGRect(x: 0, y: 0, width: width, height: height))
        let start = max(0, Int((paneLeft + 0.03) * Double(width))), end = width - 4
        guard end - start >= 16 else { return fallback }
        // A full-width change in luminance can be a faint line in dark mode or a solid bar.
        // Compare three pixels apart across the pane to ignore shorter text and icon edges.
        for row in 84...140 {
            var hits = 0
            for col in start..<end {
                let offset = row * width + col
                if abs(Int(pixels[offset]) - Int(pixels[offset - 3 * width])) >= 5 { hits += 1 }
            }
            if hits * 10 >= (end - start) * 9 {
                return (min(112, row), row + 4)
            }
        }
        return fallback
    }

    /// Use one title observation for both surface classification and session routing.
    private func readChatHeader(_ image: CGImage, paneLeft: Double) throws -> ChatHeader? {
        let bounds = headerBounds(image, paneLeft: paneLeft)
        let rect = CGRect(x: ceil(Double(image.width) * paneLeft), y: 0,
                          width: floor(Double(image.width) * (1 - paneLeft) * 0.72),
                          height: CGFloat(bounds.titleEnd))
        guard let cropped = image.cropping(to: rect) else { return nil }
        let obs = try runVisionOCR(on: cropped, probeGreen: false)
        guard let label = Self.leftHeaderGroup(from: obs, paneLeft: 0, paneWidth: 1,
                                               maxStartRelX: 0.30) else { return nil }
        return ChatHeader(label: label, bodyTop: 1 - Double(bounds.bodyStart) / Double(image.height))
    }

    /// Never fall through to a lower row after rejecting a title or one of its suffixes.
    private static func leftHeaderGroup(
        from observations: [ObsItem], paneLeft: Double, paneWidth: Double, maxStartRelX: Double
    ) -> String? {
        let candidates = observations.filter { $0.x >= paneLeft && $0.x < paneLeft + paneWidth }
        func middle(_ item: ObsItem) -> Double { item.y + 0.5 * item.h }
        guard let top = candidates.max(by: { middle($0) < middle($1) }) else { return nil }
        let row = candidates.filter {
            let tolerance = min(0.12, max(0.015, 0.75 * max($0.h, top.h)))
            return middle(top) - middle($0) <= tolerance
        }.sorted { $0.x < $1.x }
        // A clipped name or a second group could turn an unapproved room into an approved prefix.
        guard let first = row.first, (first.x - paneLeft) / paneWidth <= maxStartRelX,
              row.allSatisfy({ ($0.x + $0.w - paneLeft) / paneWidth < 0.96 }) else { return nil }
        var right = first.x, fragments: [String] = []
        for item in row {
            if item.x - right > 0.06 * paneWidth { return nil }
            guard item.cleaned(header: true) != nil else { return nil }
            fragments.append(item.text)
            right = max(right, item.x + item.w)
        }
        return fragments.joined(separator: " ")
    }

    func buildEvents(
        observations: [ObsItem],
        paneLeft: Double,
        overrideTitle: String?,
        policy: ChatAmbientPolicy,
        window: UInt32,
        inputFloor: Double = 0.20,
        headerBottom: Double = 0.875,
        rgba: RGBABuffer? = nil
    ) -> (String, [[String: Any]])? {
        let paneWidth = max(0.2, 1.0 - paneLeft)
        var headerObs: [ObsItem] = []
        var chatObs: [ObsItem] = []
        for raw in observations {
            if raw.x < paneLeft || raw.x + raw.w > 1 { continue }
            if raw.y < inputFloor { continue }
            if raw.y >= headerBottom {
                headerObs.append(raw)
            } else if raw.y + raw.h <= headerBottom, let cleaned = raw.cleaned() {
                chatObs.append(cleaned)
            }
        }

        let selected = overrideTitle ?? Self.leftHeaderGroup(
            from: headerObs, paneLeft: paneLeft, paneWidth: paneWidth, maxStartRelX: 0.24
        )
        // NEVER fall back to "微信当前窗口" — skip non-chat / blank frames cleanly!
        guard !isPaused(), let selected, !Self.chromeExact.contains(selected),
              ChatAmbientPolicy.isPlausibleChatTitle(selected) else { return nil }
        let rawTitle = WeChatText.sanitize(selected, as: .ocrTitle)
        guard let resolved = policy.resolveSession(for: rawTitle, knownSessions: engine.snapshotKnownSessions()),
              policy.isTitleAllowedForOCR(rawTitle, sid: resolved.sid) else { return nil }
        let normName = resolved.name
        let sid = resolved.sid
        engine.rememberKnownSession(sid: sid, name: resolved.policyName)
        let isGroup = rawTitle.range(of: #"[（(]\d+[）)]$"#, options: .regularExpression) != nil
        let (tier, proj) = policy.resolvePrivacy(sessionID: sid, sessionName: resolved.policyName,
                                                 observedTitle: rawTitle)

        chatObs.sort { (-($0.y * 1000).rounded(), $0.x) < (-($1.y * 1000).rounded(), $1.x) }

        // Merge same horizontal line fragments
        var lines: [ObsItem] = []
        for ob in chatObs {
            if var prev = lines.last,
               abs(prev.y - ob.y) <= 0.012,
               ob.x >= prev.x,
               (ob.x - (prev.x + prev.w)) <= 0.08,
               prev.isGreen == ob.isGreen
            {
                prev.text = "\(prev.text) \(ob.text)".trimmingCharacters(in: .whitespaces)
                prev.w = max(prev.w, (ob.x + ob.w) - prev.x)
                prev.h = max(prev.h, ob.h)
                lines[lines.count - 1] = prev
            } else {
                lines.append(ob)
            }
        }

        struct Bubble {
            var side: String
            var senderLabel: String?
            var lines: [String]
            var yBottom: Double
            var lastBox: CGRect
            var isGreen: Bool
            var maxRelWidth: Double
            var recalled: Bool = false
            var recallActor: String? = nil
        }
        var bubbles: [Bubble] = []
        var pendingSender: (String, Double)? = nil
        var sawTimeDivider = false
        let timeRe = #"^(?:昨天|今天|前天|星期[一二三四五六日天]|周[一二三四五六日天]|\d{1,2}月\d{1,2}日)?\s*(?:上午|下午|晚上|凌晨|中午)?\s*\d{1,2}:\d{2}$"#
        let puncChars = CharacterSet(charactersIn: "。？！?!，,")

        for ln in lines {
            let txt = ln.text
            guard OCRQuality.accepts(txt) else { continue }
            let marker = WeChatText.uiMarker(txt)
            if marker.hasPrefix("[草稿]") { continue }
            if Self.chromeExact.contains(marker) || Self.noiseExact.contains(marker) { continue }
            let relLeft = (ln.x - paneLeft) / paneWidth
            let relRight = (ln.x + ln.w - paneLeft) / paneWidth
            let relCenter = (relLeft + relRight) / 2.0
            let relWidth = ln.w / paneWidth
            if relCenter >= 0.30 && relCenter <= 0.72 && relWidth <= 0.40,
               txt.range(of: timeRe, options: .regularExpression) != nil
            {
                sawTimeDivider = true
                pendingSender = nil
                continue
            }
            if !ln.isGreen && relCenter >= 0.25 && relCenter <= 0.75,
               let recall = WeChatRichContext.parseRecallNotice(txt) {
                pendingSender = nil
                let recallSide = recall.actor == "self" ? "self" : "peer"
                let lineBox = CGRect(x: ln.x, y: ln.y, width: ln.w, height: ln.h)
                bubbles.append(Bubble(
                    side: recallSide,
                    senderLabel: recall.actor == "self" ? nil : recall.actor,
                    lines: [txt],
                    yBottom: ln.y,
                    lastBox: lineBox,
                    isGreen: false,
                    maxRelWidth: relWidth,
                    recalled: true,
                    recallActor: recall.actor
                ))
                continue
            }
            let side = (ln.isGreen || (relRight >= 0.80 && relLeft >= 0.30)) ? "self" : "peer"
            if side == "peer" && isGroup && relLeft <= 0.20 && txt.count <= 18
                && txt.rangeOfCharacter(from: puncChars) == nil && !txt.contains("http")
                && pendingSender == nil
                && (bubbles.isEmpty || bubbles.last!.side != "peer" || (bubbles.last!.yBottom - (ln.y + ln.h)) > max(0.032, ln.h * 1.9))
            {
                pendingSender = (WeChatText.singleLine(txt), ln.y)
                continue
            }
            let yTop = ln.y + ln.h
            let maxGap = max(0.026, ln.h * 1.65)
            let lineBox = CGRect(x: ln.x, y: ln.y, width: ln.w, height: ln.h)
            if var prev = bubbles.last, !prev.recalled, prev.side == side, prev.isGreen == ln.isGreen,
               pendingSender == nil, (prev.yBottom - yTop) >= 0.0, (prev.yBottom - yTop) <= maxGap,
               !(rgba?.hasBubbleGap(prevBox: prev.lastBox, nextBox: lineBox, isGreen: ln.isGreen) ?? false)
            {
                prev.lines.append(txt)
                prev.yBottom = min(prev.yBottom, ln.y)
                prev.lastBox = lineBox
                prev.maxRelWidth = max(prev.maxRelWidth, relWidth)
                bubbles[bubbles.count - 1] = prev
            } else {
                var senderLbl: String? = nil
                if side == "peer", let p = pendingSender {
                    if (p.1 - yTop) <= 0.05 {
                        senderLbl = p.0
                    } else {
                        let pBox = CGRect(x: paneLeft, y: p.1, width: paneWidth * 0.25, height: 0.02)
                        bubbles.append(Bubble(side: "peer", senderLabel: nil, lines: [p.0], yBottom: p.1, lastBox: pBox, isGreen: false, maxRelWidth: 0.25))
                    }
                    pendingSender = nil
                }
                bubbles.append(Bubble(side: side, senderLabel: senderLbl, lines: [txt], yBottom: ln.y, lastBox: lineBox, isGreen: ln.isGreen, maxRelWidth: relWidth))
            }
        }
        if let p = pendingSender {
            let pBox = CGRect(x: paneLeft, y: p.1, width: paneWidth * 0.25, height: 0.02)
            bubbles.append(Bubble(side: "peer", senderLabel: nil, lines: [p.0], yBottom: p.1, lastBox: pBox, isGreen: false, maxRelWidth: 0.25))
        }

        // Chat-pane sanity guard: skip obvious full-width non-chat pages (articles/settings) with 0 green bubbles & 0 time dividers
        if bubbles.isEmpty { return nil }
        let greenCount = bubbles.filter { $0.isGreen }.count
        let selfCount = bubbles.filter { $0.side == "self" }.count
        if greenCount == 0 && !sawTimeDivider && selfCount == 0 && bubbles.count >= 4 {
            let avgRelW = bubbles.reduce(0.0) { $0 + $1.maxRelWidth } / Double(bubbles.count)
            if avgRelW > 0.65 {
                return nil
            }
        }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd"
        df.timeZone = TimeZone(secondsFromGMT: 0)
        let dayStr = df.string(from: Date())
        let sample = stateLock.withLock {
            continuity.token(window: window, sid: sid, now: ProcessInfo.processInfo.systemUptime)
        }
        let epHash = EngineManager.sha256Prefix("wechat:\(sid):\(dayStr):\(sample)", length: 14)
        let threadID = "wx_thr_\(sid)_\(dayStr)"
        var occurrences: [String: Int] = [:]
        let devID = EngineManager.defaultDeviceID()

        var events: [[String: Any]] = []
        var prevSourceID: String? = nil
        for (idx, b) in bubbles.enumerated() {
            let body = b.lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !Self.noiseExact.contains(body), OCRQuality.accepts(body) else { continue }
            let actor = b.recalled
                ? (b.recallActor ?? (b.side == "self" ? "self" : normName))
                : (b.side == "self" ? "self" : (b.senderLabel ?? (isGroup ? "peer" : normName)))
            let sender = isGroup && b.side != "self" ? "|\(actor)" : ""
            let key = "wx_vis|\(sid)|\(dayStr)|\(b.side)|\(EngineManager.normalizeMessageForDedup(body))\(sender)"
            let occurrence = occurrences[key, default: 0]
            occurrences[key] = occurrence + 1
            let fp = EngineManager.sha256Prefix(occurrence == 0 ? key : "\(key)|#\(occurrence)", length: 20)
            let sourceID = "wechat:\(sid):ocr:\(fp)"
            let tStart = nowMs + Int64(idx + 1)
            let evTitle = "\(normName) · \(actor)"
            var content: [String: Any] = ["title": evTitle, "text": body]
            if let r = body.range(of: #"https?://[^\s<>\"'`()\[\]{}\u4e00-\u9fff]+"#, options: .regularExpression) {
                content["url"] = String(body[r]).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?)'\"`"))
            }

            var ctx: [String: Any] = [
                "platform": "wechat",
                "session_id": sid,
                "session_name": normName,
                "thread_id": threadID,
                "message_seq": idx,
                "is_group": isGroup,
                "bubble_side": b.side,
                "visible_occurrence": occurrence,
                "green_bubble_detected": b.isGreen,
                "recalled": b.recalled,
                "message_state": b.recalled ? "recalled" : "active",
                "evidence_type": "visible_screen",
                "capture_mode": "apple_vision_ocr_native_app",
            ]
            if let prevSourceID { ctx["previous_source_id"] = prevSourceID }
            if let recallActor = b.recallActor { ctx["recall_actor"] = recallActor }

            var hashExtra: [String: String] = [
                "sid": sid,
                "actor": actor,
                "recalled": b.recalled ? "1" : "0",
            ]
            if !b.recalled {
                if let quote = WeChatRichContext.parseQuotedReply(body) {
                    ctx["is_reply"] = true
                    ctx["reply_to_sender"] = quote.sender
                    ctx["reply_to_preview"] = quote.preview
                    ctx["reply_to_hash"] = quote.previewHash
                    hashExtra["reply_hash"] = quote.previewHash
                }
                let attachments = WeChatRichContext.extractAttachmentMetadata(body)
                if !attachments.isEmpty {
                    ctx["attachments"] = attachments.map { $0.toDict() }
                    hashExtra["attachments"] = attachments.map { $0.name }.joined(separator: ",")
                }
                let (stage, deadlines) = WeChatRichContext.extractCommitmentSignals(body)
                if let stage { ctx["commitment_stage"] = stage }
                if !deadlines.isEmpty { ctx["deadline_hints"] = deadlines }
            }

            let contentHash = EngineManager.computeContentHash(title: evTitle, text: body, extra: hashExtra)
            var ev: [String: Any] = [
                "source": "wechat",
                "kind": "visible_message",
                "t_start": tStart,
                "t_end": tStart,
                "actor": actor,
                "device_id": devID,
                "episode_id": "ep_chat_\(epHash)",
                "content": content,
                "context": ctx,
                "provenance": [
                    "connector": "wechat-vision-ocr",
                    "source_id": sourceID,
                    "content_hash": contentHash,
                    "locator": "wechat://vision-ocr/\(sid)#\(fp)",
                ],
                "privacy": [
                    "tier": tier,
                    "locked": tier != "shareable",
                    "pii_tags": tier == "local_only" ? ["unlisted_im_chat"] : [],
                ],
            ]
            if let p = proj { ev["project"] = p }
            events.append(ev)
            prevSourceID = sourceID
        }
        return events.isEmpty ? nil : (normName, events)
    }

    // MARK: - Dedicated Non-Chat Surface Parsers (Moments / Official Account Articles / Favorites / Channels / MiniProgram)

    private func mergeHorizontalLines(_ rawObs: [ObsItem]) -> [ObsItem] {
        let sorted = rawObs.sorted { (-($0.y * 1000).rounded(), $0.x) < (-($1.y * 1000).rounded(), $1.x) }
        var lines: [ObsItem] = []
        for ob in sorted {
            if var prev = lines.last,
               abs(prev.y - ob.y) <= 0.012,
               ob.x >= prev.x,
               (ob.x - (prev.x + prev.w)) <= 0.09
            {
                prev.text = "\(prev.text) \(ob.text)".trimmingCharacters(in: .whitespaces)
                prev.w = max(prev.w, (ob.x + ob.w) - prev.x)
                prev.h = max(prev.h, ob.h)
                lines[lines.count - 1] = prev
            } else {
                lines.append(ob)
            }
        }
        return lines.filter { OCRQuality.accepts($0.text) }
    }

    private func utcDayString() -> String {
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd"
        df.timeZone = TimeZone(secondsFromGMT: 0)
        return df.string(from: Date())
    }

    /// Parse macOS WeChat Moments (`朋友圈`) feed into structured post blocks (strictly `local_only` by default).
    private func buildMomentEvents(
        observations: [ObsItem],
        policy: ChatAmbientPolicy
    ) -> (String, [[String: Any]])? {
        let filtered = observations.compactMap { $0.cleaned() }.filter { ob in
            ob.x >= 0.04 && (ob.x + ob.w) <= 0.98
                && ob.y >= 0.04 && ob.y <= 0.91
                && !Self.momentsChromeExact.contains(ob.text)
        }
        let lines = mergeHorizontalLines(filtered)
        guard !lines.isEmpty else { return nil }

        let timeMarkerRe = #"^(?:刚刚|\d+\s*(?:分钟前|小时前|天前)|昨天|今天|\d{1,2}月\d{1,2}日)(?:\s+\d{1,2}:\d{2})?$"#
        let puncChars = CharacterSet(charactersIn: "。？！?!，,：:；;")

        struct MomentPost {
            var lines: [String]
            var timeHint: String
        }
        var posts: [MomentPost] = []
        var curLines: [String] = []
        var prevBottom: Double = 1.0

        func flushPost(timeHint: String) {
            let cleaned = curLines.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if !cleaned.isEmpty {
                posts.append(MomentPost(lines: cleaned, timeHint: timeHint))
            }
            curLines.removeAll(keepingCapacity: true)
        }

        for ln in lines {
            let txt = ln.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if txt.isEmpty || Self.momentsChromeExact.contains(txt) { continue }
            if txt.range(of: timeMarkerRe, options: .regularExpression) != nil {
                flushPost(timeHint: txt)
                prevBottom = ln.y
                continue
            }
            let gap = prevBottom - (ln.y + ln.h)
            if !curLines.isEmpty && gap > 0.068 {
                flushPost(timeHint: "")
            }
            curLines.append(txt)
            prevBottom = ln.y
        }
        flushPost(timeHint: "")

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        let dayStr = utcDayString()
        let devID = EngineManager.defaultDeviceID()
        let epHash = EngineManager.sha256Prefix("wechat:moments:\(dayStr)", length: 14)
        let (tier, proj) = policy.resolvePrivacy(sessionID: "wx_surface_moments", sessionName: "朋友圈")

        var events: [[String: Any]] = []
        for (idx, post) in posts.enumerated() {
            var author = "朋友圈好友"
            var bodyLines = post.lines
            if let first = post.lines.first,
               post.lines.count >= 2,
               first.count >= 1 && first.count <= 22,
               first.rangeOfCharacter(from: puncChars) == nil,
               !first.contains("http")
            {
                author = WeChatText.singleLine(first)
                bodyLines = Array(post.lines.dropFirst())
            }
            let body = bodyLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            guard body.count >= 6, OCRQuality.accepts(body) else { continue }

            let fp = EngineManager.sha256Prefix("wx_mom|\(dayStr)|\(author)|\(body)", length: 20)
            if !rememberSurfaceFingerprint("mom:\(fp)") { continue }

            let tStart = nowMs + Int64(idx + 1)
            var content: [String: Any] = ["title": "\(author) 的朋友圈", "text": body]
            if let r = body.range(of: #"https?://[^\s<>\"'`()\[\]{}\u4e00-\u9fff]+"#, options: .regularExpression) {
                content["url"] = String(body[r]).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?)'\"`"))
            }
            var ev: [String: Any] = [
                "source": "wechat",
                "kind": "moment_post",
                "t_start": tStart,
                "t_end": tStart,
                "actor": author,
                "device_id": devID,
                "episode_id": "ep_wx_mom_\(epHash)",
                "content": content,
                "context": [
                    "platform": "wechat",
                    "wechat_surface": "moments",
                    "session_id": "wx_surface_moments",
                    "session_name": "朋友圈",
                    "author": author,
                    "time_hint": post.timeHint,
                    "evidence_type": "visible_screen",
                    "capture_mode": "apple_vision_ocr_moments",
                ],
                "provenance": [
                    "connector": "wechat-vision-ocr",
                    "source_id": "wechat:moments:ocr:\(fp)",
                    "content_hash": EngineManager.computeContentHash(title: "\(author) 的朋友圈", text: body),
                    "locator": "wechat://moments#\(fp)",
                ],
                "privacy": [
                    "tier": tier,
                    "locked": tier != "shareable",
                    "pii_tags": tier == "local_only" ? ["wechat_moments"] : [],
                ],
            ]
            if let p = proj { ev["project"] = p }
            events.append(ev)
        }
        return events.isEmpty ? nil : ("朋友圈", events)
    }

    /// Parse WeChat Built-In Browser (`WeChatAppEx`) Official Account / web articles with incremental scroll stitching.
    private func buildArticleEvents(
        observations: [ObsItem],
        windowTitle: String,
        policy: ChatAmbientPolicy
    ) -> (String, [[String: Any]])? {
        let filtered = observations.compactMap { $0.cleaned() }.filter { ob in
            ob.x >= 0.03 && (ob.x + ob.w) <= 0.98
                && ob.y >= 0.03 && ob.y <= 0.93
                && !Self.articleChromeExact.contains(ob.text)
        }
        let lines = mergeHorizontalLines(filtered)
        guard !lines.isEmpty else { return nil }

        // Resolve clean article title from macOS window title or top prominent line
        var title = WeChatText.sanitize(windowTitle, as: .title)
            .replacingOccurrences(of: #"\s*[-|–—]\s*(微信|WeChat)$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let genericTitles: Set<String> = ["", "微信", "wechat", "公众号", "看一看", "搜一搜", "网页"]
        if genericTitles.contains(title.lowercased()) {
            if let topLine = lines.first(where: { $0.y >= 0.72 && $0.text.count >= 4 && !Self.articleChromeExact.contains($0.text) }) {
                title = topLine.text
            } else if let first = lines.first(where: { $0.text.count >= 4 }) {
                title = first.text
            }
        }
        title = WeChatText.singleLine(title)
        guard title.count >= 2 else { return nil }
        if title.count > 120 { title = String(title.prefix(120)) }

        // Detect Official Account name if an early line has a short name + date marker
        var accountName = ""
        let dateHintRe = #"(20\d{2}[-年/]\d{1,2}[-月/]\d{1,2}|今天|昨天|\d+小时前)"#
        for ln in lines.prefix(6) {
            if ln.text != title && ln.text.count <= 40 && ln.text.range(of: dateHintRe, options: .regularExpression) != nil {
                let candidate = ln.text.replacingOccurrences(of: dateHintRe, with: "", options: .regularExpression)
                    .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "·|-—原创")))
                if !candidate.isEmpty && candidate.count <= 24 {
                    accountName = WeChatText.singleLine(candidate)
                    break
                }
            }
        }

        // Group lines into clean paragraphs
        var paragraphs: [String] = []
        var cur: [String] = []
        var prevBottom = 1.0
        func flushParagraph() {
            if OCRQuality.accepts(cur.joined(separator: "\n")) {
                paragraphs.append(cur.joined(separator: " "))
            }
            cur.removeAll(keepingCapacity: true)
        }
        for ln in lines {
            let txt = ln.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if txt.isEmpty || txt == title || Self.articleChromeExact.contains(txt) { continue }
            let gap = prevBottom - (ln.y + ln.h)
            if !cur.isEmpty && gap > max(0.025, ln.h * 1.55) {
                flushParagraph()
            }
            cur.append(txt)
            prevBottom = ln.y
        }
        flushParagraph()

        let articleID = "wx_art_\(EngineManager.sha256Prefix(title.lowercased(), length: 14))"
        let freshParagraphs = filterNewArticleParagraphs(articleID: articleID, paragraphs: paragraphs)
        let chunkBody = freshParagraphs.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard chunkBody.count >= 14 else { return nil }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        let dayStr = utcDayString()
        let devID = EngineManager.defaultDeviceID()
        let chunkFp = EngineManager.sha256Prefix("\(articleID)|\(dayStr)|\(chunkBody)", length: 20)
        let tier = policy.articlesDefaultShareable ? "shareable" : "local_only"
        let epHash = EngineManager.sha256Prefix("wechat:article:\(articleID):\(dayStr)", length: 14)

        var content: [String: Any] = ["title": title, "text": chunkBody]
        if let r = chunkBody.range(of: #"https?://[^\s<>\"'`()\[\]{}\u4e00-\u9fff]+"#, options: .regularExpression) {
            content["url"] = String(chunkBody[r]).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?)'\"`"))
        }
        let ev: [String: Any] = [
            "source": "wechat",
            "kind": "article_read",
            "t_start": nowMs,
            "t_end": nowMs,
            "actor": accountName.isEmpty ? "公众号" : accountName,
            "device_id": devID,
            "episode_id": "ep_wx_art_\(epHash)",
            "content": content,
            "context": [
                "platform": "wechat",
                "wechat_surface": "articles",
                "session_id": articleID,
                "session_name": title,
                "article_id": articleID,
                "article_title": title,
                "account_name": accountName,
                "evidence_type": "visible_screen",
                "capture_mode": "wechat_appex_ocr",
            ],
            "provenance": [
                "connector": "wechat-vision-ocr",
                "source_id": "wechat:\(articleID):chunk:\(chunkFp)",
                "content_hash": EngineManager.computeContentHash(title: title, text: chunkBody),
                "locator": "wechat://article/\(articleID)#\(chunkFp)",
            ],
            "privacy": [
                "tier": tier,
                "locked": tier != "shareable",
                "pii_tags": tier == "local_only" ? ["wechat_article"] : [],
            ],
        ]
        return ("公众号 · \(title.prefix(18))", [ev])
    }

    /// Parse Favorites / Subscriptions / Channels Video / Mini Program snapshots cleanly without polluting chat sessions.
    private func buildSurfaceSnapshotEvents(
        observations: [ObsItem],
        surface: WeChatWindowSurface,
        windowTitle: String,
        paneLeft: Double,
        policy: ChatAmbientPolicy
    ) -> (String, [[String: Any]])? {
        let filtered = observations.compactMap { $0.cleaned() }.filter { ob in
            ob.x >= paneLeft && (ob.x + ob.w) <= 0.98
                && ob.y >= 0.04 && ob.y <= 0.92
                && !Self.chromeExact.contains(ob.text)
                && !Self.articleChromeExact.contains(ob.text)
        }
        let lines = mergeHorizontalLines(filtered)
        guard !lines.isEmpty else { return nil }

        let surfaceKey: String
        let kind: String
        let defaultName: String
        switch surface {
        case .favorites:
            surfaceKey = "favorites"
            kind = "favorite_item"
            defaultName = "微信收藏 / 订阅号"
        case .channelsVideo:
            surfaceKey = "channels"
            kind = "channel_video"
            defaultName = "微信视频号"
        case .miniProgram:
            surfaceKey = "miniprogram"
            kind = "miniprogram_view"
            defaultName = "微信小程序"
        default:
            return nil
        }

        let cleanWinTitle = WeChatText.sanitize(windowTitle, as: .title)
        let title = (!cleanWinTitle.isEmpty && cleanWinTitle != "微信" && cleanWinTitle != "WeChat")
            ? cleanWinTitle
            : WeChatText.singleLine(lines.first?.text ?? defaultName)
        let body = lines
            .map { $0.text }
            .filter { $0 != title }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard body.count >= 12, OCRQuality.accepts(body) else { return nil }

        let dayStr = utcDayString()
        let sid = "wx_surface_\(surfaceKey)"
        let fp = EngineManager.sha256Prefix("\(surfaceKey)|\(dayStr)|\(title)|\(body)", length: 20)
        if !rememberSurfaceFingerprint("\(surfaceKey):\(fp)") { return nil }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        let devID = EngineManager.defaultDeviceID()
        let epHash = EngineManager.sha256Prefix("wechat:\(surfaceKey):\(dayStr)", length: 14)
        let (tier, proj) = policy.resolvePrivacy(sessionID: sid, sessionName: defaultName)

        var ev: [String: Any] = [
            "source": "wechat",
            "kind": kind,
            "t_start": nowMs,
            "t_end": nowMs,
            "actor": defaultName,
            "device_id": devID,
            "episode_id": "ep_wx_\(surfaceKey)_\(epHash)",
            "content": ["title": title, "text": String(body.prefix(4000))],
            "context": [
                "platform": "wechat",
                "wechat_surface": surfaceKey,
                "session_id": sid,
                "session_name": defaultName,
                "page_title": title,
                "evidence_type": "visible_screen",
                "capture_mode": "apple_vision_ocr_\(surfaceKey)",
            ],
            "provenance": [
                "connector": "wechat-vision-ocr",
                "source_id": "wechat:\(surfaceKey):ocr:\(fp)",
                "content_hash": EngineManager.computeContentHash(title: title, text: String(body.prefix(4000))),
                "locator": "wechat://\(surfaceKey)#\(fp)",
            ],
            "privacy": [
                "tier": tier,
                "locked": tier != "shareable",
                "pii_tags": tier == "local_only" ? ["wechat_\(surfaceKey)"] : [],
            ],
        ]
        if let p = proj { ev["project"] = p }
        return (defaultName, [ev])
    }
}
