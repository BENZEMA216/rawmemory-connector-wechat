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

    private func setFrameHash(_ hash: String, for wid: UInt32) {
        stateLock.withLock { lastFrameHashes[wid] = hash }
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

    func setWeChatFrontmost(_ active: Bool) {
        foregroundTimer?.invalidate()
        foregroundTimer = nil
        if active {
            // Capture immediately upon switching into WeChat, then every 3s while active
            triggerScan(force: false)
            foregroundTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
                self?.triggerScan(force: false)
            }
        } else {
            // Instant 0ms leave-window flush on Cmd-Tab away from WeChat!
            triggerScan(force: false)
        }
    }

    func stop() {
        foregroundTimer?.invalidate()
        foregroundTimer = nil
    }

    func triggerScan(force: Bool) {
        guard !inFlight else { return }
        if !force && isPaused() { return }
        guard CGPreflightScreenCaptureAccess() else { return }

        let policy = ChatAmbientPolicy.load(from: engine.dataDir)
        let anyExtendedSurface = policy.captureMomentsEnabled
            || policy.captureArticlesEnabled
            || policy.captureFavoritesEnabled
            || policy.captureChannelsEnabled
            || policy.captureMiniProgramEnabled
        if !force && !policy.ambientOcrEnabled && !anyExtendedSurface { return }
        if !force && !policy.ocrCaptureAllLocalOnly && policy.ambientWatchTitles.isEmpty && policy.allowSessions.isEmpty && !anyExtendedSurface {
            return
        }

        inFlight = true
        Task { [weak self] in
            defer { Task { @MainActor in self?.inFlight = false } }
            await self?.runCapturePass(policy: policy, force: force)
        }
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
        let appName = win.owningApplication?.applicationName ?? ""
        let bundle = win.owningApplication?.bundleIdentifier ?? ""
        let title = (win.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = title.lowercased()

        // 1. WeChat Built-in Browser (Official Account articles, Top Stories, Search web pages)
        if bundle == "com.tencent.flue.WeChatAppEx" {
            return .article
        }
        // 2. WeChat Mini Programs
        if bundle == "com.tencent.flue.WeApp" || appName == "Mini Program" {
            return .miniProgram
        }
        // 3. Main WeChat application (`com.tencent.xinWeChat`)
        let isMainWX = bundle == "com.tencent.xinWeChat" || appName == "WeChat" || appName == "微信"
        guard isMainWX else { return .ignore }

        if Self.ignoredWindowKeywords.contains(where: { title.contains($0) || lower == $0 }) {
            return .ignore
        }
        if title.contains("朋友圈") || lower == "moments" {
            return .moments
        }
        if title.contains("视频号") || lower == "channels" {
            return .channelsVideo
        }
        if title.contains("收藏") || lower == "favorites" || title.contains("订阅号消息") {
            return .favorites
        }
        if title.contains("看一看") || title.contains("搜一搜") || title.contains("公众号") {
            return .article
        }
        if title.contains("小程序") || lower == "mini program" {
            return .miniProgram
        }
        return .chat
    }

    private func runCapturePass(policy: ChatAmbientPolicy, force: Bool) async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            let candidates: [(SCWindow, WeChatWindowSurface)] = content.windows.compactMap { win in
                guard win.windowLayer == 0 && win.frame.width >= 320 && win.frame.height >= 320 else { return nil }
                let surface = classifyWindow(win)
                guard surface != .ignore else { return nil }
                return (win, surface)
            }.sorted { ($0.0.frame.width * $0.0.frame.height) > ($1.0.frame.width * $1.0.frame.height) }

            // Select up to 2 chat windows + active Moments / Article / Favorites / Channels / MiniProgram windows
            var targets: [(SCWindow, WeChatWindowSurface)] = []
            var chatCount = 0
            for (win, surface) in candidates {
                switch surface {
                case .chat:
                    if !force && !policy.ambientOcrEnabled && !policy.captureFavoritesEnabled && !policy.captureMomentsEnabled {
                        continue
                    }
                    if chatCount == 0 {
                        targets.append((win, .chat))
                        chatCount += 1
                    } else if chatCount < 2 {
                        let wt = (win.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        if !wt.isEmpty && wt != "微信" && wt.caseInsensitiveCompare("WeChat") != .orderedSame
                            && ChatAmbientPolicy.isPlausibleChatTitle(wt)
                        {
                            targets.append((win, .chat))
                            chatCount += 1
                        }
                    }
                case .moments:
                    if force || policy.captureMomentsEnabled { targets.append((win, .moments)) }
                case .article:
                    if force || policy.captureArticlesEnabled { targets.append((win, .article)) }
                case .favorites:
                    if force || policy.captureFavoritesEnabled { targets.append((win, .favorites)) }
                case .channelsVideo:
                    if force || policy.captureChannelsEnabled { targets.append((win, .channelsVideo)) }
                case .miniProgram:
                    if force || policy.captureMiniProgramEnabled { targets.append((win, .miniProgram)) }
                case .ignore:
                    break
                }
                if targets.count >= 4 { break }
            }

            for (win, surface) in targets {
                let filter = SCContentFilter(desktopIndependentWindow: win)
                let cfg = SCStreamConfiguration()
                cfg.width = max(1, Int(win.frame.width) * 2)
                cfg.height = max(1, Int(win.frame.height) * 2)
                cfg.showsCursor = false
                cfg.ignoreShadowsSingleWindow = true

                let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)

                if surface == .chat {
                    let hasSidebar = Int(win.frame.width) >= 680
                    let paneLeft = detectPaneLeft(cgImage: image, hasSidebar: hasSidebar)

                    // Fast header+chat frame-hash (<2ms) — skips ALL OCR if unchanged or user only typed in draft box
                    let fhash = computeFrameHash(cgImage: image, paneLeft: paneLeft)
                    if !force, let prev = getFrameHash(for: win.windowID), prev == fhash {
                        continue
                    }
                    setFrameHash(fhash, for: win.windowID)

                    // Check if the main WeChat window is currently showing "订阅号消息" or "收藏" in the right pane!
                    let rawHeader = try detectRawHeaderLabel(cgImage: image, paneLeft: paneLeft)
                    if let rh = rawHeader, (rh.contains("订阅号消息") || rh == "收藏" || rh.contains("收藏详情")) {
                        if force || policy.captureFavoritesEnabled {
                            let obs = try runVisionOCR(on: image, probeGreen: false)
                            if let (label, events) = buildSurfaceSnapshotEvents(
                                observations: obs,
                                surface: .favorites,
                                windowTitle: rh,
                                paneLeft: paneLeft,
                                policy: policy
                            ), !events.isEmpty {
                                let created = await engine.ingestBatch(events)
                                if created > 0 {
                                    await MainActor.run { self.onCaptureSummary(label, created) }
                                }
                            }
                        }
                        continue
                    }

                    guard force || policy.ambientOcrEnabled else { continue }
                    if !force && !policy.ocrCaptureAllLocalOnly && policy.ambientWatchTitles.isEmpty && policy.allowSessions.isEmpty {
                        continue
                    }

                    // Use native macOS window title for popped-out chat windows if clean
                    let rawWinTitle = (win.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    var detectedTitle: String? = nil
                    if !rawWinTitle.isEmpty && rawWinTitle != "微信" && rawWinTitle.caseInsensitiveCompare("WeChat") != .orderedSame
                        && ChatAmbientPolicy.isPlausibleChatTitle(rawWinTitle)
                    {
                        detectedTitle = rawWinTitle
                    }

                    // Stage 1: Always verify a real left-aligned chat header title BEFORE running full chat OCR!
                    if detectedTitle == nil {
                        detectedTitle = try detectHeaderTitle(cgImage: image, paneLeft: paneLeft)
                    }
                    guard let validTitle = detectedTitle, ChatAmbientPolicy.isPlausibleChatTitle(validTitle) else {
                        continue
                    }
                    if !force && !policy.isTitleAllowedForOCR(validTitle) {
                        continue
                    }

                    // Stage 2: Full in-RAM Vision OCR + green-bubble pixel probing
                    let obs = try runVisionOCR(on: image, probeGreen: true)
                    guard let (sessionName, events) = buildEvents(
                        observations: obs,
                        paneLeft: paneLeft,
                        overrideTitle: validTitle,
                        policy: policy
                    ), !events.isEmpty else {
                        continue
                    }
                    let created = await engine.ingestBatch(events)
                    if created > 0 {
                        await MainActor.run {
                            self.onCaptureSummary(sessionName, created)
                        }
                    }
                } else {
                    // Non-chat dedicated surfaces: Moments, Official Account / WeChatAppEx Articles, Favorites, Channels, MiniProgram
                    let fhash = computeFrameHash(cgImage: image, paneLeft: 0.02, heightRatio: 0.94)
                    if !force, let prev = getFrameHash(for: win.windowID), prev == fhash {
                        continue
                    }
                    setFrameHash(fhash, for: win.windowID)

                    let obs = try runVisionOCR(on: image, probeGreen: false)
                    let winTitle = (win.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let built: (String, [[String: Any]])?
                    switch surface {
                    case .moments:
                        built = buildMomentEvents(observations: obs, policy: policy)
                    case .article:
                        built = buildArticleEvents(observations: obs, windowTitle: winTitle, policy: policy)
                    case .favorites, .channelsVideo, .miniProgram:
                        built = buildSurfaceSnapshotEvents(
                            observations: obs,
                            surface: surface,
                            windowTitle: winTitle,
                            paneLeft: 0.02,
                            policy: policy
                        )
                    default:
                        built = nil
                    }
                    if let (label, events) = built, !events.isEmpty {
                        let created = await engine.ingestBatch(events)
                        if created > 0 {
                            await MainActor.run {
                                self.onCaptureSummary(label, created)
                            }
                        }
                    }
                }
            }
        } catch {
            // Silently recover on transient window-close / ScreenCaptureKit errors
        }
    }

    private func estimatePaneLeft(width: Int, hasSidebar: Bool) -> Double {
        guard hasSidebar else { return 0.02 }
        let logicalW = width >= 1800 ? Double(width) / 2.0 : Double(width)
        return min(0.38, max(0.22, 325.0 / max(1.0, logicalW)))
    }

    /// Detect the vertical 1px/2px separator column between WeChat's chat-list sidebar and right chat pane in <1ms.
    private func detectPaneLeft(cgImage: CGImage, hasSidebar: Bool) -> Double {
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

    private func computeFrameHash(cgImage: CGImage, paneLeft: Double, heightRatio: Double = 0.80) -> String {
        let w = cgImage.width
        let h = cgImage.height
        let cropRect = CGRect(
            x: Int(Double(w) * paneLeft),
            y: 0,
            width: max(1, Int(Double(w) * (0.98 - paneLeft))),
            height: max(1, Int(Double(h) * heightRatio))
        )
        let target = cgImage.cropping(to: cropRect) ?? cgImage
        let grid = 32
        var gray = [UInt8](repeating: 0, count: grid * grid)
        let cs = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &gray, width: grid, height: grid, bitsPerComponent: 8,
            bytesPerRow: grid, space: cs, bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return "" }
        ctx.interpolationQuality = .low
        ctx.draw(target, in: CGRect(x: 0, y: 0, width: grid, height: grid))
        var hash: UInt64 = 14695981039346656037
        for b in gray {
            hash ^= UInt64(b >> 3)
            hash = hash &* 1099511628211
        }
        return String(format: "%016llx", hash)
    }

    private struct ObsItem {
        var text: String
        var x: Double
        var y: Double
        var w: Double
        var h: Double
        var confidence: Float
        var isGreen: Bool
    }

    private struct RGBABuffer {
        let width: Int
        let height: Int
        let bytes: [UInt8]

        init?(cgImage: CGImage) {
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
                if g >= 115 && (g - r) >= 24 && (g - b) >= 18 {
                    hits += 1
                }
            }
            return hits >= 2
        }
    }

    private func runVisionOCR(on cgImage: CGImage, probeGreen: Bool) throws -> [ObsItem] {
        let rgba = probeGreen ? RGBABuffer(cgImage: cgImage) : nil
        var out: [ObsItem] = []
        var errOut: Error?
        let req = VNRecognizeTextRequest { r, e in
            if let e = e { errOut = e; return }
            guard let results = r.results as? [VNRecognizedTextObservation] else { return }
            for o in results {
                guard let top = o.topCandidates(1).first else { continue }
                let txt = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
                if txt.isEmpty { continue }
                let box = o.boundingBox
                out.append(ObsItem(
                    text: txt,
                    x: Double(box.origin.x),
                    y: Double(box.origin.y),
                    w: Double(box.size.width),
                    h: Double(box.size.height),
                    confidence: top.confidence,
                    isGreen: rgba?.isGreenBubble(bbox: box) ?? false
                ))
            }
        }
        req.recognitionLevel = .accurate
        req.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        req.usesLanguageCorrection = true
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try handler.perform([req])
        if let e = errOut { throw e }
        return out
    }

    /// Detect raw top-left header label without chat-title filtering (used to recognize 订阅号消息 / 收藏 views inside main window).
    private func detectRawHeaderLabel(cgImage: CGImage, paneLeft: Double) throws -> String? {
        let paneW = max(0.2, 1.0 - paneLeft)
        let rect = CGRect(
            x: Int(Double(cgImage.width) * paneLeft),
            y: 0,
            width: max(1, Int(Double(cgImage.width) * paneW * 0.65)),
            height: max(1, Int(Double(cgImage.height) * 0.125))
        )
        guard let cropped = cgImage.cropping(to: rect) else { return nil }
        let obs = try runVisionOCR(on: cropped, probeGreen: false)
            .filter { $0.confidence >= 0.35 && $0.x <= 0.35 }
            .sorted { ($0.x, -$0.y) < ($1.x, -$1.y) }
        return obs.first?.text
    }

    /// Extract the chat/group title strictly from the top-left of the right chat pane (excludes top-right toolbar icons).
    private func detectHeaderTitle(cgImage: CGImage, paneLeft: Double) throws -> String? {
        let paneW = max(0.2, 1.0 - paneLeft)
        // Crop ONLY the left 72% of the chat header bar so top-right pin/split/more icons NEVER enter OCR!
        let rect = CGRect(
            x: Int(Double(cgImage.width) * paneLeft),
            y: 0,
            width: max(1, Int(Double(cgImage.width) * paneW * 0.72)),
            height: max(1, Int(Double(cgImage.height) * 0.125))
        )
        guard let cropped = cgImage.cropping(to: rect) else { return nil }
        let obs = try runVisionOCR(on: cropped, probeGreen: false)
        return Self.selectLeftHeaderTitle(from: obs, paneLeft: 0.0, paneWidth: 1.0, maxStartRelX: 0.30)
    }

    private static func selectLeftHeaderTitle(
        from observations: [ObsItem],
        paneLeft: Double,
        paneWidth: Double,
        maxStartRelX: Double
    ) -> String? {
        let candidates = observations
            .filter { $0.confidence >= 0.30 && !Self.chromeExact.contains($0.text) }
            .sorted { ($0.x, -$0.y) < ($1.x, -$1.y) }
        guard !candidates.isEmpty else { return nil }

        // Merge horizontally adjacent fragments on the same title line (e.g. "群名" + "(12)" or CJK + ASCII)
        var merged: [ObsItem] = []
        for ob in candidates {
            let relLeft = (ob.x - paneLeft) / paneWidth
            if relLeft > 0.72 { continue }
            if var prev = merged.last,
               abs(prev.y - ob.y) <= 0.12,
               ob.x >= prev.x,
               (ob.x - (prev.x + prev.w)) <= 0.06 * paneWidth
            {
                prev.text = "\(prev.text) \(ob.text)".trimmingCharacters(in: .whitespaces)
                prev.w = max(prev.w, (ob.x + ob.w) - prev.x)
                prev.h = max(prev.h, ob.h)
                prev.confidence = max(prev.confidence, ob.confidence)
                merged[merged.count - 1] = prev
            } else {
                merged.append(ob)
            }
        }

        for item in merged {
            let relLeft = (item.x - paneLeft) / paneWidth
            if relLeft > maxStartRelX { continue }
            if ChatAmbientPolicy.isPlausibleChatTitle(item.text) {
                return item.text
            }
        }
        return nil
    }

    private func buildEvents(
        observations: [ObsItem],
        paneLeft: Double,
        overrideTitle: String?,
        policy: ChatAmbientPolicy
    ) -> (String, [[String: Any]])? {
        let paneWidth = max(0.2, 1.0 - paneLeft)
        var headerObs: [ObsItem] = []
        var chatObs: [ObsItem] = []
        for raw in observations {
            if raw.confidence < 0.20 { continue }
            if raw.x < paneLeft || (raw.x + raw.w * 0.5) < paneLeft { continue }
            if (raw.y + raw.h * 0.5) <= 0.19 { continue }
            if raw.y >= 0.875 {
                headerObs.append(raw)
            } else {
                chatObs.append(raw)
            }
        }

        var rawTitle = overrideTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if rawTitle.isEmpty || !ChatAmbientPolicy.isPlausibleChatTitle(rawTitle) {
            rawTitle = Self.selectLeftHeaderTitle(
                from: headerObs,
                paneLeft: paneLeft,
                paneWidth: paneWidth,
                maxStartRelX: 0.24
            ) ?? ""
        }
        // NEVER fall back to "微信当前窗口" — skip non-chat / blank frames cleanly!
        guard !rawTitle.isEmpty, ChatAmbientPolicy.isPlausibleChatTitle(rawTitle) else {
            return nil
        }
        let resolved = policy.resolveSession(for: rawTitle, knownSessions: engine.snapshotKnownSessions())
        let normName = resolved.name
        let sid = resolved.sid
        engine.rememberKnownSession(sid: sid, name: normName)
        let isGroup = rawTitle.range(of: #"[（(]\d+[）)]$"#, options: .regularExpression) != nil
        let (tier, proj) = policy.resolvePrivacy(sessionID: sid, sessionName: normName)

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
            var isGreen: Bool
            var maxRelWidth: Double
        }
        var bubbles: [Bubble] = []
        var pendingSender: (String, Double)? = nil
        var sawTimeDivider = false
        let timeRe = #"^(?:昨天|今天|前天|星期[一二三四五六日天]|周[一二三四五六日天]|\d{1,2}月\d{1,2}日)?\s*(?:上午|下午|晚上|凌晨|中午)?\s*\d{1,2}:\d{2}$"#
        let puncChars = CharacterSet(charactersIn: "。？！?!，,")

        for ln in lines {
            let txt = ln.text
            if Self.chromeExact.contains(txt) || Self.noiseExact.contains(txt) { continue }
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
            let side = (ln.isGreen || (relRight >= 0.80 && relLeft >= 0.30)) ? "self" : "peer"
            if side == "peer" && isGroup && relLeft <= 0.20 && txt.count <= 18
                && txt.rangeOfCharacter(from: puncChars) == nil && !txt.contains("http")
                && pendingSender == nil
                && (bubbles.isEmpty || bubbles.last!.side != "peer" || (bubbles.last!.yBottom - (ln.y + ln.h)) > max(0.032, ln.h * 1.9))
            {
                pendingSender = (txt, ln.y)
                continue
            }
            let yTop = ln.y + ln.h
            let maxGap = max(0.026, ln.h * 1.65)
            if var prev = bubbles.last, prev.side == side, prev.isGreen == ln.isGreen,
               pendingSender == nil, (prev.yBottom - yTop) >= 0.0, (prev.yBottom - yTop) <= maxGap
            {
                prev.lines.append(txt)
                prev.yBottom = min(prev.yBottom, ln.y)
                prev.maxRelWidth = max(prev.maxRelWidth, relWidth)
                bubbles[bubbles.count - 1] = prev
            } else {
                var senderLbl: String? = nil
                if side == "peer", let p = pendingSender {
                    if (p.1 - yTop) <= 0.05 {
                        senderLbl = p.0
                    } else {
                        bubbles.append(Bubble(side: "peer", senderLabel: nil, lines: [p.0], yBottom: p.1, isGreen: false, maxRelWidth: 0.25))
                    }
                    pendingSender = nil
                }
                bubbles.append(Bubble(side: side, senderLabel: senderLbl, lines: [txt], yBottom: ln.y, isGreen: ln.isGreen, maxRelWidth: relWidth))
            }
        }
        if let p = pendingSender {
            bubbles.append(Bubble(side: "peer", senderLabel: nil, lines: [p.0], yBottom: p.1, isGreen: false, maxRelWidth: 0.25))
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
        let epHash = EngineManager.sha256Prefix("wechat:\(sid):\(dayStr)", length: 14)
        let devID = EngineManager.defaultDeviceID()

        var events: [[String: Any]] = []
        for (idx, b) in bubbles.enumerated() {
            let body = b.lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if body.isEmpty || Self.noiseExact.contains(body) { continue }
            if engine.shouldSkipAsDuplicate(sid: sid, text: body, incomingKind: "visible_message", windowSeconds: 3600.0) {
                continue
            }
            engine.recordCapturedMessage(sid: sid, text: body, kind: "visible_message")
            let actor = b.side == "self" ? "self" : (b.senderLabel ?? (isGroup ? "peer" : normName))
            let fp = EngineManager.sha256Prefix("wx_vis|\(sid)|\(dayStr)|\(b.side)|\(EngineManager.normalizeMessageForDedup(body))", length: 20)
            let tStart = nowMs + Int64(idx + 1)
            var content: [String: Any] = ["title": "\(normName) · \(actor)", "text": body]
            if let r = body.range(of: #"https?://[^\s<>\"'`()\[\]{}\u4e00-\u9fff]+"#, options: .regularExpression) {
                content["url"] = String(body[r]).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?)'\"`"))
            }
            var ev: [String: Any] = [
                "source": "wechat",
                "kind": "visible_message",
                "t_start": tStart,
                "t_end": tStart,
                "actor": actor,
                "device_id": devID,
                "episode_id": "ep_chat_\(epHash)",
                "content": content,
                "context": [
                    "platform": "wechat",
                    "session_id": sid,
                    "session_name": normName,
                    "is_group": isGroup,
                    "bubble_side": b.side,
                    "green_bubble_detected": b.isGreen,
                    "evidence_type": "visible_screen",
                    "capture_mode": "apple_vision_ocr_native_app",
                ],
                "provenance": [
                    "connector": "wechat-vision-ocr",
                    "source_id": "wechat:\(sid):ocr:\(fp)",
                    "locator": "wechat://vision-ocr/\(sid)#\(fp)",
                ],
                "privacy": [
                    "tier": tier,
                    "pii_tags": tier == "local_only" ? ["unlisted_im_chat"] : [],
                ],
            ]
            if let p = proj { ev["project"] = p }
            events.append(ev)
        }
        return (normName, events)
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
        return lines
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
        let filtered = observations.filter { ob in
            ob.confidence >= 0.25
                && ob.x >= 0.04 && (ob.x + ob.w) <= 0.98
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
                author = first
                bodyLines = Array(post.lines.dropFirst())
            }
            let body = bodyLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            guard body.count >= 6 else { continue }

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
                    "locator": "wechat://moments#\(fp)",
                ],
                "privacy": [
                    "tier": tier,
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
        let filtered = observations.filter { ob in
            ob.confidence >= 0.25
                && ob.x >= 0.03 && (ob.x + ob.w) <= 0.98
                && ob.y >= 0.03 && ob.y <= 0.93
                && !Self.articleChromeExact.contains(ob.text)
        }
        let lines = mergeHorizontalLines(filtered)
        guard !lines.isEmpty else { return nil }

        // Resolve clean article title from macOS window title or top prominent line
        var title = windowTitle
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
                    accountName = candidate
                    break
                }
            }
        }

        // Group lines into clean paragraphs
        var paragraphs: [String] = []
        var cur: [String] = []
        var prevBottom = 1.0
        for ln in lines {
            let txt = ln.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if txt.isEmpty || txt == title || Self.articleChromeExact.contains(txt) { continue }
            let gap = prevBottom - (ln.y + ln.h)
            if !cur.isEmpty && gap > max(0.025, ln.h * 1.55) {
                paragraphs.append(cur.joined(separator: " "))
                cur.removeAll(keepingCapacity: true)
            }
            cur.append(txt)
            prevBottom = ln.y
        }
        if !cur.isEmpty {
            paragraphs.append(cur.joined(separator: " "))
        }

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
                "locator": "wechat://article/\(articleID)#\(chunkFp)",
            ],
            "privacy": [
                "tier": tier,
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
        let filtered = observations.filter { ob in
            ob.confidence >= 0.28
                && ob.x >= paneLeft && (ob.x + ob.w) <= 0.98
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

        let cleanWinTitle = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (!cleanWinTitle.isEmpty && cleanWinTitle != "微信" && cleanWinTitle != "WeChat")
            ? cleanWinTitle
            : (lines.first?.text ?? defaultName)
        let body = lines
            .map { $0.text }
            .filter { $0 != title }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard body.count >= 12 else { return nil }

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
                "locator": "wechat://\(surfaceKey)#\(fp)",
            ],
            "privacy": [
                "tier": tier,
                "pii_tags": tier == "local_only" ? ["wechat_\(surfaceKey)"] : [],
            ],
        ]
        if let p = proj { ev["project"] = p }
        return (defaultName, [ev])
    }
}
