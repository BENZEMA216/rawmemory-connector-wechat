import AppKit
import ApplicationServices
import Foundation

/// A successful AXObserverCreate alone does not subscribe to any notifications.
enum NotificationState: String {
    case starting, paused, disabled, attached
    case noScope = "no_scope"
    case accessibilityDenied = "accessibility_denied"
    case centerUnavailable = "center_unavailable"
    case registrationFailed = "registration_failed"

    var unavailable: Bool {
        self == .accessibilityDenied || self == .centerUnavailable || self == .registrationFailed
    }
}

private extension ChatAmbientPolicy {
    var hasNotificationScope: Bool {
        notifCaptureAllLocalOnly || !ambientWatchTitles.isEmpty || !allowSessions.isEmpty
    }
}

/// Event-driven AX banner observer. The timer only reconciles the subscription, never banner contents.
final class NativeWeChatNotifSensor {
    private let engine: EngineManager
    private let isPaused: () -> Bool
    private let onCaptureSummary: (String, Int) -> Void

    /// Inject the OS boundary so recovery can be tested without requesting permissions
    /// or reading actual notifications. The wrapper owns the live run-loop source.
    struct System {
        var accessibility: () -> Bool = { AXIsProcessTrusted() }
        var screenCapture: () -> Bool = { CGPreflightScreenCaptureAccess() }
        var uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
        var centerPID: () -> pid_t? = {
            NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.notificationcenterui")
                .first(where: { !$0.isTerminated && $0.processIdentifier > 0 })?.processIdentifier
        }
        var subscribe: (pid_t, NativeWeChatNotifSensor) -> Subscription? = subscribeAX
    }

    final class DeliveryPermit {
        private let lock = NSLock()
        private var cancelled = false
        var active: Bool { lock.withLock { !cancelled } }
        func cancel() { lock.withLock { cancelled = true } }
    }

    final class Subscription {
        let pid: pid_t
        let count: Int
        private(set) var observer: AXObserver?
        private(set) var active = true

        init(pid: pid_t, count: Int, observer: AXObserver? = nil) {
            self.pid = pid
            self.count = count
            self.observer = observer
        }

        func cancel() {
            active = false
            if let observer {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
                self.observer = nil
            }
        }
    }

    private let system: System
    private var subscription: Subscription?
    private var deliveryPermit = DeliveryPermit()
    private var subscribedAt: TimeInterval = 0
    private var reattachTimer: Timer?

    private static let uiNoise: Set<String> = ["现在", "now", "回复", "Reply", "关闭", "Close", "选项", "Options"]
    private static let maskedBodies: Set<String> = [
        "你收到了一条消息", "您收到了一条新消息", "你收到了一条新消息", "收到一条新消息", "你有一条新消息",
        "you have received a new message", "new message",
        "[图片]", "[动画表情]", "[语音]", "[视频]", "[表情]", "[文件]", "[视频通话]", "[语音通话]",
        "[photo]", "[image]", "[sticker]", "[voice]", "[video]", "[file]",
    ]

    init(
        engine: EngineManager,
        isPaused: @escaping () -> Bool,
        onCaptureSummary: @escaping (String, Int) -> Void,
        system: System = System()
    ) {
        self.system = system
        self.engine = engine
        self.isPaused = isPaused
        self.onCaptureSummary = onCaptureSummary
    }

    func start() {
        guard reattachTimer == nil else { return }
        reattachTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
            self?.recheckAttachment()
        }
        recheckAttachment()
    }

    func stop() {
        guard let timer = reattachTimer else { return }
        timer.invalidate()
        reattachTimer = nil
        detach()
        report(.paused, trusted: system.accessibility())
    }

    private func detach() {
        deliveryPermit.cancel()
        deliveryPermit = DeliveryPermit()
        subscription?.cancel()
        subscription = nil
    }

    private func report(_ state: NotificationState, trusted: Bool) {
        if let (_, logLine) = engine.health?.updatePermissions(
            screenCapture: system.screenCapture(),
            accessibility: trusted,
            paused: state == .paused,
            notification: state,
            subscriptions: subscription?.count ?? 0
        ), let logLine {
            fputs(logLine, stderr)
        }
    }

    func recheckAttachment() {
        guard reattachTimer?.isValid == true else { return }
        let trusted = system.accessibility()
        func inactive(_ state: NotificationState) {
            detach()
            report(state, trusted: trusted)
        }
        guard !isPaused() else { return inactive(.paused) }
        let policy = ChatAmbientPolicy.load(from: engine.dataDir)
        guard policy.ambientNotifEnabled else { return inactive(.disabled) }
        guard policy.hasNotificationScope else { return inactive(.noScope) }
        guard trusted else { return inactive(.accessibilityDenied) }
        guard let pid = system.centerPID(), pid > 0 else { return inactive(.centerUnavailable) }
        let now = system.uptime()
        // Rebind periodically even on an unchanged PID. There is no receipt when
        // Notification Center silently drops an AX subscription across a session change.
        if subscription?.pid != pid || engine.health?.snapshot().notifAttached == false {
            detach()
        } else if now - subscribedAt < 900 {
            report(.attached, trusted: true)
            return
        }
        guard let candidate = system.subscribe(pid, self) else { return inactive(.registrationFailed) }
        guard candidate.count > 0 else {
            candidate.cancel()
            return inactive(.registrationFailed)
        }
        // Preserve deliveries already queued during a healthy same-process rotation.
        subscription?.cancel()
        subscription = candidate
        subscribedAt = now
        report(.attached, trusted: true)
    }

    static func registerNotifications(add: (CFString) -> AXError) -> Int {
        let names = [kAXWindowCreatedNotification, kAXCreatedNotification, kAXLayoutChangedNotification]
        return names.reduce(0) { $0 + (add($1 as CFString) == .success ? 1 : 0) }
    }

    private static func subscribeAX(pid: pid_t, sensor: NativeWeChatNotifSensor) -> Subscription? {
        var newObs: AXObserver?
        let cb: AXObserverCallback = { source, element, _, refcon in
            guard let refcon else { return }
            let watcher = Unmanaged<NativeWeChatNotifSensor>.fromOpaque(refcon).takeUnretainedValue()
            guard watcher.subscription?.observer === source else { return }
            guard watcher.system.accessibility(), !watcher.isPaused() else {
                watcher.recheckAttachment()
                return
            }
            watcher.handleBannerElement(element)
            watcher.scanCurrentWindows()
        }
        guard AXObserverCreate(pid, cb, &newObs) == .success, let obs = newObs else { return nil }
        let app = AXUIElementCreateApplication(pid)
        guard AXUIElementSetMessagingTimeout(app, 0.5) == .success else { return nil }
        let refcon = Unmanaged.passUnretained(sensor).toOpaque()
        let count = registerNotifications { AXObserverAddNotification(obs, app, $0, refcon) }
        guard count > 0 else { return nil }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        return Subscription(pid: pid, count: count, observer: obs)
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
        guard let ncPid = subscription?.pid, !isPaused() else { return }
        let policy = ChatAmbientPolicy.load(from: engine.dataDir)
        guard policy.ambientNotifEnabled, policy.hasNotificationScope else { return }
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
        guard subscription?.active == true, !isPaused() else { return }
        let policy = ChatAmbientPolicy.load(from: engine.dataDir)
        guard policy.ambientNotifEnabled, policy.hasNotificationScope else { return }

        var rawLines: [String] = []
        collectStrings(elem, depth: 0, out: &rawLines)
        handleBannerLines(rawLines, policy: policy)
    }

    @discardableResult
    func handleBannerLines(_ rawLines: [String], policy: ChatAmbientPolicy) -> Task<Void, Never>? {
        guard subscription?.active == true, system.accessibility(),
              let ev = bannerEvent(lines: rawLines, policy: policy) else { return nil }
        return Task { [engine, isPaused, onCaptureSummary, trusted = system.accessibility, permit = deliveryPermit] in
            let permittedCheck = {
                permit.active && trusted() && !isPaused() && policy == ChatAmbientPolicy.load(from: engine.dataDir)
            }
            var created = await engine.ingestBatch([ev], while: permittedCheck)
            if created == nil && permittedCheck() {
                // One bounded retry for transient Hub SQLite lock / 503 since banners vanish quickly.
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if permittedCheck() {
                    created = await engine.ingestBatch([ev], while: permittedCheck)
                }
            }
            engine.health?.recordOutcome(.notification, candidates: 1, created: created)
            if let created, created > 0 {
                engine.health?.recordCaptureSuccess(channel: "notif")
                await MainActor.run { onCaptureSummary("notification", created) }
            }
        }
    }

    private static func isMessageBody(_ text: String) -> Bool {
        let marker = WeChatText.uiMarker(text)
        return !marker.isEmpty && !WeChatText.isDraftMarker(marker) && !maskedBodies.contains(marker.lowercased())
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
            of: #"^(?:\[(?:\d+条|有人@我)\]\s*)+"#,
            with: "",
            options: .regularExpression
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isMessageBody(cleanBody), !WeChatText.containsAccessCode(cleanBody) else { return nil }

        let normName = ChatAmbientPolicy.normalizeTitle(rawTitle)
        guard let resolved = policy.resolveSession(for: rawTitle, knownSessions: engine.snapshotKnownSessions(), fromOCR: false),
              policy.isTitleAllowedForNotif(normName, sid: resolved.sid) else { return nil }
        let nowSec = Date().timeIntervalSince1970

        // Group sender split ("Alice: 明天十点同步")
        let title = ChatAmbientPolicy.chatTitle(rawTitle)
        var sender: String?
        var bodyText = cleanBody
        // AX can repeat the room name without its mute icon or with a different
        // count format. In that case the sender still precedes the message.
        if !subtitle.isEmpty,
           ChatAmbientPolicy.canonicalSessionKey(for: subtitle) != ChatAmbientPolicy.canonicalSessionKey(for: rawTitle) {
            sender = subtitle
        } else if let colonIdx = cleanBody.firstIndex(where: { $0 == ":" || $0 == "：" }),
                  cleanBody.range(of: #"^(?:[「『“"'>【({\[]|回复|回覆|(?i:reply(?:ing)?\s+to\b))"#,
                                  options: .regularExpression) == nil,
                  !OCRQuality.looksLikeCode(cleanBody) {
            let candSender = WeChatText.singleLine(String(cleanBody[..<colonIdx]))
            let candBody = String(cleanBody[cleanBody.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
            if !candSender.isEmpty && candSender.count <= 36 && !candBody.isEmpty && !candBody.hasPrefix("//")
                && !candSender.lowercased().hasPrefix("http") && Int(candSender) == nil
            {
                sender = candSender
                bodyText = candBody
            }
        }
        guard Self.isMessageBody(bodyText) else { return nil }
        let isGroup = title.hasCount || sender != nil
        let actor = WeChatText.incomingActor(sender ?? (isGroup ? "peer" : title.display))

        let sid = resolved.sid

        let (requested, proj) = policy.resolvePrivacy(sessionID: sid, sessionName: resolved.policyName,
                                                      observedTitle: rawTitle)
        guard let (finalName, tier) = policy.reviewedRoom(resolved.name, id: sid, observed: parts[0],
                                                          tier: requested) else { return nil }
        engine.rememberKnownSession(sid: sid, name: resolved.policyName)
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
