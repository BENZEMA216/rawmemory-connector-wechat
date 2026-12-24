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

    func recheckAttachment() {
        attachIfNeeded()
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

    private func reportHealth(axTrusted: Bool, attached: Bool) {
        if let (_, logLine) = engine.health?.updatePermissions(
            screenCapture: CGPreflightScreenCaptureAccess(),
            accessibility: axTrusted,
            paused: isPaused(),
            notifAttached: attached
        ), let logLine {
            fputs(logLine, stderr)
        }
    }

    private func attachIfNeeded() {
        let axTrusted = AXIsProcessTrusted()
        guard axTrusted else {
            if let oldObs = observer {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(oldObs), .defaultMode)
                observer = nil
            }
            ncPid = 0
            reportHealth(axTrusted: false, attached: false)
            return
        }
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.notificationcenterui")
        guard let nc = apps.first else {
            reportHealth(axTrusted: true, attached: false)
            return
        }
        if nc.processIdentifier == ncPid && observer != nil && kill(ncPid, 0) == 0 {
            reportHealth(axTrusted: true, attached: true)
            return
        }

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
        guard AXObserverCreate(ncPid, cb, &newObs) == .success, let obs = newObs else {
            ncPid = 0
            reportHealth(axTrusted: true, attached: false)
            return
        }
        let appElem = AXUIElementCreateApplication(ncPid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        AXObserverAddNotification(obs, appElem, kAXWindowCreatedNotification as CFString, refcon)
        AXObserverAddNotification(obs, appElem, kAXCreatedNotification as CFString, refcon)
        AXObserverAddNotification(obs, appElem, kAXLayoutChangedNotification as CFString, refcon)
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        observer = obs
        reportHealth(axTrusted: true, attached: true)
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
        guard ncPid > 0, !isPaused(), ChatAmbientPolicy.load(from: engine.dataDir).ambientNotifEnabled else { return }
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
        guard let ev = bannerEvent(lines: rawLines, policy: policy) else { return }
        Task { [engine, isPaused, onCaptureSummary] in
            let permittedCheck = {
                !isPaused() && policy == ChatAmbientPolicy.load(from: engine.dataDir)
            }
            var created = await engine.ingestBatch([ev], while: permittedCheck)
            if created == nil && permittedCheck() {
                // One bounded retry for transient Hub SQLite lock / 503 since banners vanish quickly.
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if permittedCheck() {
                    created = await engine.ingestBatch([ev], while: permittedCheck)
                }
            }
            if let created, created > 0 {
                engine.health?.recordCaptureSuccess(channel: "notif")
                await MainActor.run { onCaptureSummary("notification", created) }
            }
        }
    }

    private static func isMessageBody(_ text: String) -> Bool {
        let marker = WeChatText.uiMarker(text)
        return !marker.isEmpty && !marker.hasPrefix("[草稿]") && !maskedBodies.contains(marker)
    }

    func bannerEvent(lines rawLines: [String], policy: ChatAmbientPolicy) -> [String: Any]? {
        guard !isPaused(), policy.ambientNotifEnabled else { return nil }
        let cleaned = rawLines
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !Self.uiNoise.contains($0) }
        guard !cleaned.isEmpty else { return nil }

        func isAppLbl(_ s: String) -> Bool { s == "微信" || s.caseInsensitiveCompare("WeChat") == .orderedSame }
        func isCombined(_ s: String) -> Bool { s.hasPrefix("微信,") || s.hasPrefix("微信，") || s.lowercased().hasPrefix("wechat,") }
        guard let first = cleaned.first, isAppLbl(first) || isCombined(first) else { return nil }

        var parts = cleaned.filter { !isAppLbl($0) }
        if parts.count == 1 && isCombined(parts[0]) {
            let sp = parts[0].replacingOccurrences(of: "，", with: ",").split(separator: ",", maxSplits: 3, omittingEmptySubsequences: true)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !isAppLbl($0) }
            if !sp.isEmpty { parts = sp }
        } else {
            parts = parts.filter { !isCombined($0) }
        }
        guard parts.count >= 2 else { return nil }

        // Preserve AX field positions even when sanitization removes an entire title or sender.
        let rawTitle = WeChatText.sanitize(parts[0], as: .title)
        let subtitle = parts.count >= 3 ? WeChatText.sanitize(parts[1], as: .title) : ""
        let rawBody = WeChatText.sanitize(parts.count >= 3 ? parts[2...].joined(separator: "\n") : parts[1], as: .body)
        let cleanBody = rawBody.replacingOccurrences(
            of: #"^\[(?:\d+条|有人@我)\]\s*"#,
            with: "",
            options: .regularExpression
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isMessageBody(cleanBody) else { return nil }

        let normName = ChatAmbientPolicy.normalizeTitle(rawTitle)
        guard let resolved = policy.resolveSession(for: rawTitle, knownSessions: engine.snapshotKnownSessions(), fromOCR: false),
              policy.isTitleAllowedForNotif(normName, sid: resolved.sid) else { return nil }
        let nowSec = Date().timeIntervalSince1970

        // Group sender split ("Alice: 明天十点同步")
        var isGroup = rawTitle.range(of: #"[（(]\d+[）)]$"#, options: .regularExpression) != nil
        var actor = ChatAmbientPolicy.displayTitle(rawTitle)
        var bodyText = cleanBody
        if !subtitle.isEmpty && subtitle != normName && subtitle != actor {
            isGroup = true
            actor = subtitle
        } else if let colonIdx = cleanBody.firstIndex(where: { $0 == ":" || $0 == "：" }),
                  !OCRQuality.looksLikeCode(cleanBody) {
            let candSender = WeChatText.singleLine(String(cleanBody[..<colonIdx]))
            let candBody = String(cleanBody[cleanBody.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
            if !candSender.isEmpty && candSender.count <= 36 && !candBody.isEmpty && !candBody.hasPrefix("//")
                && !candSender.lowercased().hasPrefix("http") && Int(candSender) == nil
            {
                isGroup = true
                actor = candSender
                bodyText = candBody
            }
        }
        guard Self.isMessageBody(bodyText) else { return nil }

        let sid = resolved.sid
        let finalName = resolved.name
        engine.rememberKnownSession(sid: sid, name: resolved.policyName)

        let (tier, proj) = policy.resolvePrivacy(sessionID: sid, sessionName: resolved.policyName)
        let tsMs = Int64(nowSec * 1000.0)
        // 10-minute bucket ensures un-dismissed banners staying in Notification Center hash to the same source_id
        let tenMinBucket = tsMs / 600_000
        let fp = EngineManager.sha256Prefix("wx_notif|\(sid)|\(tenMinBucket)|\(actor)|\(EngineManager.normalizeMessageForDedup(bodyText))", length: 20)
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd"
        df.timeZone = TimeZone(secondsFromGMT: 0)
        let dayStr = df.string(from: Date())
        let epHash = EngineManager.sha256Prefix("wechat:\(sid):\(dayStr)", length: 14)
        let threadID = "wx_thr_\(sid)_\(dayStr)"
        let recall = WeChatRichContext.parseRecallNotice(bodyText)
        let evTitle = "\(finalName) · \(actor)"

        var content: [String: Any] = ["title": evTitle, "text": bodyText]
        if let r = bodyText.range(of: #"https?://[^\s<>\"'`()\[\]{}\u4e00-\u9fff]+"#, options: .regularExpression) {
            content["url"] = String(bodyText[r]).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?)'\"`"))
        }
        var ctx: [String: Any] = [
            "platform": "wechat",
            "session_id": sid,
            "session_name": finalName,
            "thread_id": threadID,
            "is_group": isGroup,
            "recalled": recall != nil,
            "message_state": recall != nil ? "recalled" : "active",
            "evidence_type": "os_notification",
            "capture_mode": "macos_notification_ax_native_app",
        ]
        var hashExtra: [String: String] = [
            "sid": sid,
            "actor": actor,
            "recalled": recall != nil ? "1" : "0",
        ]
        if let recall {
            ctx["recall_actor"] = recall.actor
        } else {
            if let quote = WeChatRichContext.parseQuotedReply(bodyText) {
                ctx["is_reply"] = true
                ctx["reply_to_sender"] = quote.sender
                ctx["reply_to_preview"] = quote.preview
                ctx["reply_to_hash"] = quote.previewHash
                hashExtra["reply_hash"] = quote.previewHash
            }
            let attachments = WeChatRichContext.extractAttachmentMetadata(bodyText)
            if !attachments.isEmpty {
                ctx["attachments"] = attachments.map { $0.toDict() }
                hashExtra["attachments"] = attachments.map { $0.name }.joined(separator: ",")
            }
            let (stage, deadlines) = WeChatRichContext.extractCommitmentSignals(bodyText)
            if let stage { ctx["commitment_stage"] = stage }
            if !deadlines.isEmpty { ctx["deadline_hints"] = deadlines }
        }
        let contentHash = EngineManager.computeContentHash(title: evTitle, text: bodyText, extra: hashExtra)
        var ev: [String: Any] = [
            "source": "wechat",
            "kind": "notification_message",
            "t_start": tsMs,
            "t_end": tsMs,
            "actor": actor,
            "device_id": EngineManager.defaultDeviceID(),
            "episode_id": "ep_chat_\(epHash)",
            "content": content,
            "context": ctx,
            "provenance": [
                "connector": "wechat-notification",
                "source_id": "wechat:\(sid):notif:\(fp)",
                "content_hash": contentHash,
                "locator": "wechat://notification/\(sid)#\(fp)",
            ],
            "privacy": [
                "tier": tier,
                "locked": tier != "shareable",
                "pii_tags": tier == "local_only" ? ["unlisted_im_chat"] : [],
            ],
        ]
        if let p = proj { ev["project"] = p }

        return ev
    }
}
