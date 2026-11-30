import AppKit
import ApplicationServices
import Foundation

/// In-process 0%-CPU event-driven macOS Notification Center AX banner observer for WeChat.
final class NativeWeChatNotifSensor {
    private let engine: EngineManager
    private let isPaused: () -> Bool
    private let onCaptureSummary: (String, Int) -> Void

    private var observer: AXObserver?
    private var reattachTimer: Timer?
    private var ncPid: pid_t = 0
    private var recentFingerprints: [(String, TimeInterval)] = []

    private static let uiNoise: Set<String> = ["现在", "now", "回复", "Reply", "关闭", "Close", "选项", "Options"]
    private static let maskedBodies: Set<String> = [
        "你收到了一条消息", "您收到了一条新消息", "You have received a new message",
        "[图片]", "[动画表情]", "[语音]", "[视频]",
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

    func start() {
        stop()
        attachIfNeeded()
        reattachTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
            self?.attachIfNeeded()
        }
    }

    func stop() {
        reattachTimer?.invalidate()
        reattachTimer = nil
        if let obs = observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
            observer = nil
        }
        ncPid = 0
    }

    private func attachIfNeeded() {
        guard AXIsProcessTrusted() else { return }
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.notificationcenterui")
        guard let nc = apps.first else { return }
        if nc.processIdentifier == ncPid && observer != nil { return }

        if let oldObs = observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(oldObs), .defaultMode)
            observer = nil
        }
        ncPid = nc.processIdentifier
        var newObs: AXObserver?
        let cb: AXObserverCallback = { _, element, _, refcon in
            guard let refcon = refcon else { return }
            let watcher = Unmanaged<NativeWeChatNotifSensor>.fromOpaque(refcon).takeUnretainedValue()
            watcher.handleBannerElement(element)
            watcher.scanCurrentWindows()
        }
        guard AXObserverCreate(ncPid, cb, &newObs) == .success, let obs = newObs else { return }
        let appElem = AXUIElementCreateApplication(ncPid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        AXObserverAddNotification(obs, appElem, kAXWindowCreatedNotification as CFString, refcon)
        AXObserverAddNotification(obs, appElem, kAXCreatedNotification as CFString, refcon)
        AXObserverAddNotification(obs, appElem, kAXLayoutChangedNotification as CFString, refcon)
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        observer = obs
    }

    private func axString(_ el: AXUIElement, _ attr: String) -> String {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success else { return "" }
        return (ref as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private func axChildren(_ el: AXUIElement) -> [AXUIElement] {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &ref) == .success else { return [] }
        return (ref as? [AXUIElement]) ?? []
    }

    private func collectStrings(_ el: AXUIElement, depth: Int, out: inout [String]) {
        if depth > 8 || out.count >= 24 { return }
        let ident = axString(el, kAXIdentifierAttribute as String)
        if ident.hasPrefix("widget-") { return }
        let role = axString(el, kAXRoleAttribute as String)
        let subrole = axString(el, kAXSubroleAttribute as String)
        if role == (kAXStaticTextRole as String) {
            for attr in [kAXValueAttribute as String, kAXTitleAttribute as String] {
                let v = axString(el, attr)
                if !v.isEmpty && !out.contains(v) { out.append(v) }
            }
        } else if subrole == "AXNotificationCenterBanner" || subrole == "AXNotificationCenterAlert" || role == "AXGroup" {
            let desc = axString(el, kAXDescriptionAttribute as String)
            if !desc.isEmpty && (desc.contains("微信") || desc.localizedCaseInsensitiveContains("WeChat")) && !out.contains(desc) {
                out.append(desc)
            }
        }
        for ch in axChildren(el) { collectStrings(ch, depth: depth + 1, out: &out) }
    }

    private func scanCurrentWindows() {
        guard ncPid > 0 else { return }
        let appElem = AXUIElementCreateApplication(ncPid)
        var winsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElem, kAXWindowsAttribute as CFString, &winsRef) == .success,
              let wins = winsRef as? [AXUIElement]
        else { return }
        for win in wins {
            let ident = axString(win, kAXIdentifierAttribute as String)
            if ident.hasPrefix("widget-") { continue }
            handleBannerElement(win)
        }
    }

    private func handleBannerElement(_ elem: AXUIElement) {
        guard !isPaused() else { return }
        let policy = ChatAmbientPolicy.load(from: engine.dataDir)
        guard policy.ambientNotifEnabled else { return }

        var rawLines: [String] = []
        collectStrings(elem, depth: 0, out: &rawLines)
        let cleaned = rawLines
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !Self.uiNoise.contains($0) }
        guard !cleaned.isEmpty else { return }

        func isAppLbl(_ s: String) -> Bool { s == "微信" || s.caseInsensitiveCompare("WeChat") == .orderedSame }
        func isCombined(_ s: String) -> Bool { s.hasPrefix("微信,") || s.hasPrefix("微信，") || s.lowercased().hasPrefix("wechat,") }
        guard cleaned.contains(where: { isAppLbl($0) || isCombined($0) }) else { return }

        var parts = cleaned.filter { !isAppLbl($0) }
        if parts.count == 1 && isCombined(parts[0]) {
            let sp = parts[0].split(separator: ",", maxSplits: 3, omittingEmptySubsequences: true)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !isAppLbl($0) }
            if !sp.isEmpty { parts = sp }
        } else {
            parts = parts.filter { !isCombined($0) }
        }
        guard parts.count >= 2 else { return }

        let rawTitle = parts[0]
        let subtitle = parts.count >= 3 ? parts[1] : ""
        let rawBody = parts.count >= 3 ? parts[2...].joined(separator: "\n") : parts[1]
        let cleanBody = rawBody.replacingOccurrences(
            of: #"^\[(?:\d+条|有人@我|草稿)\]\s*"#,
            with: "",
            options: .regularExpression
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanBody.isEmpty && !Self.maskedBodies.contains(cleanBody) else { return }

        let normName = ChatAmbientPolicy.normalizeTitle(rawTitle)
        guard policy.isTitleAllowedForNotif(normName) else { return }

        // Deduplicate AX layout redraws & un-dismissed banners staying in Notification Center (10-minute window)
        let nowSec = Date().timeIntervalSince1970
        recentFingerprints.removeAll { (nowSec - $0.1) > 600.0 }
        let dedupKey = "\(normName)|\(subtitle)|\(EngineManager.normalizeMessageForDedup(cleanBody))"
        if recentFingerprints.contains(where: { $0.0 == dedupKey }) { return }
        recentFingerprints.append((dedupKey, nowSec))

        // Group sender split ("Alice: 明天十点同步")
        var isGroup = rawTitle.range(of: #"[（(]\d+[）)]$"#, options: .regularExpression) != nil
        var actor = normName
        var bodyText = cleanBody
        if !subtitle.isEmpty && subtitle != normName {
            isGroup = true
            actor = subtitle
        } else if let colonIdx = cleanBody.firstIndex(where: { $0 == ":" || $0 == "：" }) {
            let candSender = String(cleanBody[..<colonIdx]).trimmingCharacters(in: .whitespaces)
            let candBody = String(cleanBody[cleanBody.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
            if !candSender.isEmpty && candSender.count <= 36 && !candBody.isEmpty
                && !candSender.lowercased().hasPrefix("http") && Int(candSender) == nil
            {
                isGroup = true
                actor = candSender
                bodyText = candBody
            }
        }
        guard !bodyText.isEmpty && !Self.maskedBodies.contains(bodyText) else { return }

        let resolved = policy.resolveSession(for: normName, knownSessions: engine.snapshotKnownSessions())
        let sid = resolved.sid
        let finalName = resolved.name
        engine.rememberKnownSession(sid: sid, name: finalName)

        // Cross-channel dedup against recent Vision OCR captures & earlier banner emissions (60-minute window)
        if engine.shouldSkipAsDuplicate(sid: sid, text: bodyText, incomingKind: "notification_message", windowSeconds: 3600.0) {
            return
        }
        engine.recordCapturedMessage(sid: sid, text: bodyText, kind: "notification_message")

        let (tier, proj) = policy.resolvePrivacy(sessionID: sid, sessionName: finalName)
        let tsMs = Int64(nowSec * 1000.0)
        // 10-minute bucket ensures un-dismissed banners staying in Notification Center hash to the same source_id
        let tenMinBucket = tsMs / 600_000
        let fp = EngineManager.sha256Prefix("wx_notif|\(sid)|\(tenMinBucket)|\(actor)|\(EngineManager.normalizeMessageForDedup(bodyText))", length: 20)
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd"
        df.timeZone = TimeZone(secondsFromGMT: 0)
        let epHash = EngineManager.sha256Prefix("wechat:\(sid):\(df.string(from: Date()))", length: 14)

        var content: [String: Any] = ["title": "\(finalName) · \(actor)", "text": bodyText]
        if let r = bodyText.range(of: #"https?://[^\s<>\"'`()\[\]{}\u4e00-\u9fff]+"#, options: .regularExpression) {
            content["url"] = String(bodyText[r]).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?)'\"`"))
        }
        var ev: [String: Any] = [
            "source": "wechat",
            "kind": "notification_message",
            "t_start": tsMs,
            "t_end": tsMs,
            "actor": actor,
            "device_id": EngineManager.defaultDeviceID(),
            "episode_id": "ep_chat_\(epHash)",
            "content": content,
            "context": [
                "platform": "wechat",
                "session_id": sid,
                "session_name": finalName,
                "is_group": isGroup,
                "evidence_type": "os_notification",
                "capture_mode": "macos_notification_ax_native_app",
            ],
            "provenance": [
                "connector": "wechat-notification",
                "source_id": "wechat:\(sid):notif:\(fp)",
                "locator": "wechat://notification/\(sid)#\(fp)",
            ],
            "privacy": [
                "tier": tier,
                "pii_tags": tier == "local_only" ? ["unlisted_im_chat"] : [],
            ],
        ]
        if let p = proj { ev["project"] = p }

        Task { [engine, onCaptureSummary] in
            let created = await engine.ingestBatch([ev])
            if created > 0 {
                await MainActor.run { onCaptureSummary(finalName, created) }
            }
        }
    }
}
