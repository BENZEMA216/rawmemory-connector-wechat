import AppKit
import CoreGraphics
import Darwin
import Foundation

/// Restrict the helper to the owner's local Hub, including when a custom port is used.
enum LocalHub {
    static func endpoint(_ supplied: String) -> URL? {
        guard var parts = URLComponents(string: supplied),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host?.lowercased(), ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              ["", "/", "/api/v2/events/batch", "/api/v2/events/batch/"].contains(parts.path),
              (1...65535).contains(parts.port ?? 80) else { return nil }
        parts.path = ""
        return parts.url
    }

    final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}

/// A corrupt, unavailable or linked privacy switch is never treated as consent to collect.
enum CaptureBoundary {
    static let bundleIDs: Set<String> = [
        "com.tencent.xinWeChat", "com.tencent.flue.WeChatAppEx", "com.tencent.flue.WeApp",
    ]

    static let maxPauseFileBytes = 64 * 1024

    enum LocalFile {
        case missing
        case loaded(Data)
        case unsafe
    }

    static func readSmallFile(at url: URL) -> LocalFile {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            return errno == ENOENT ? .missing : .unsafe
        }
        defer { _ = Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG, st.st_nlink == 1,
              st.st_size >= 0,
              st.st_size <= Int64(maxPauseFileBytes)
        else {
            return .unsafe
        }

        var data = Data()
        data.reserveCapacity(min(Int(st.st_size), maxPauseFileBytes))
        var buf = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0 {
                if data.count + n > maxPauseFileBytes {
                    return .unsafe
                }
                data.append(buf, count: n)
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                return .unsafe
            }
        }
        return .loaded(data)
    }

    static func paused(in root: URL, now: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> Bool {
        struct State: Decodable {
            let paused: Bool?
            let until_ms: Int64?
            let paused_until_ms: Int64?
        }
        let url = root.appendingPathComponent("privacy_pause.json")
        switch readSmallFile(at: url) {
        case .missing:
            return false
        case .unsafe:
            return true
        case .loaded(let data):
            do {
                let state = try JSONDecoder().decode(State.self, from: data)
                if let until = state.paused_until_ms, until > now { return true }
                guard state.paused == true else { return false }
                return state.until_ms.map { $0 > now } ?? true
            } catch {
                return true
            }
        }
    }

    static func sessionAvailable() -> Bool {
        guard let properties = CGSessionCopyCurrentDictionary() as? [String: Any],
              properties[kCGSessionOnConsoleKey as String] as? Bool == true,
              properties["CGSSessionScreenIsLocked"] as? Bool != true,
              CGDisplayIsAsleep(CGMainDisplayID()) == 0 else { return false }
        return true
    }

    /// Inspect window order only. Do not choose the largest window or a background conversation.
    static func frontWindow() -> CGWindowID? {
        guard sessionAvailable(), let app = NSWorkspace.shared.frontmostApplication,
              bundleIDs.contains(app.bundleIdentifier ?? ""), !app.isHidden,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return nil }
        for item in windows where (item[kCGWindowLayer as String] as? Int) == 0 {
            guard item[kCGWindowOwnerPID as String] as? pid_t == app.processIdentifier else { return nil }
            return item[kCGWindowNumber as String] as? CGWindowID
        }
        return nil
    }
}

/// Activation can precede a visible window. A short visit can end before the ordinary 3s tick.
final class ForegroundSampler {
    private let schedule: (Timer) -> Void
    private var timers: [Timer] = []

    init(schedule: @escaping (Timer) -> Void = { RunLoop.main.add($0, forMode: .common) }) {
        self.schedule = schedule
    }

    func start(_ sample: @escaping () -> Void) {
        stop()
        timers = [Timer(timeInterval: 0.6, repeats: false) { _ in sample() },
                  Timer(timeInterval: 3.0, repeats: true) { _ in sample() }]
        timers.forEach(schedule)
        sample()
    }

    func stop() {
        timers.forEach { $0.invalidate() }
        timers.removeAll()
    }

    deinit { stop() }
}

/// A session may be sampled in several unrelated stretches. Never join a transcript across a break.
struct SamplingContinuity {
    private var prior: (window: UInt32, sid: String, time: TimeInterval, token: UUID)?
    mutating func interrupt() { prior = nil }

    mutating func observeUnchanged(now: TimeInterval) {
        guard let old = prior, (0...7.5).contains(now - old.time) else { interrupt(); return }
        prior = (old.window, old.sid, now, old.token)
    }

    mutating func token(window: UInt32, sid: String, now: TimeInterval) -> UUID {
        let token: UUID
        if let old = prior, old.window == window, old.sid == sid, (0...7.5).contains(now - old.time) {
            token = old.token
        } else { token = UUID() }
        prior = (window, sid, now, token)
        return token
    }
}

struct CaptureTimeoutError: Error, Equatable {
    let stage: String
}

/// Non-blocking deadline race for OS XPC calls (ScreenCaptureKit) that may ignore Swift task cancellation.
/// Installs continuation BEFORE starting work and buffers early cancellation so rapid completions
/// can never race into a spurious `CancellationError` or leak timers.
enum AsyncTimeout {
    private final class RaceState: @unchecked Sendable {
        private let lock = NSLock()
        private var resumed = false
        private var cancelledBeforeInstall = false
        private var work: Task<Void, Never>?
        private var timer: DispatchWorkItem?
        private var continuation: CheckedContinuation<Any, Error>?

        /// Step 1: Must run before launching `work` or `timer`.
        /// Returns `false` if parent cancellation already arrived before install.
        func installContinuation(_ continuation: CheckedContinuation<Any, Error>) -> Bool {
            lock.withLock {
                if cancelledBeforeInstall || resumed {
                    resumed = true
                    return false
                }
                self.continuation = continuation
                return true
            }
        }

        /// Step 2: Attach launched `work` and `timer`. Returns `false` if already completed/cancelled.
        func attach(work: Task<Void, Never>, timer: DispatchWorkItem) -> Bool {
            let (alreadyDone, shouldCancelWork): (Bool, Bool) = lock.withLock {
                if resumed {
                    return (true, cancelledBeforeInstall)
                }
                self.work = work
                self.timer = timer
                return (false, false)
            }
            if alreadyDone {
                timer.cancel()
                if shouldCancelWork {
                    work.cancel()
                }
                return false
            }
            return true
        }

        func finishSuccess(_ value: Any) {
            let (cont, t): (CheckedContinuation<Any, Error>?, DispatchWorkItem?) = lock.withLock {
                guard !resumed else { return (nil, nil) }
                resumed = true
                let c = continuation
                let tm = timer
                continuation = nil
                work = nil
                timer = nil
                return (c, tm)
            }
            t?.cancel()
            cont?.resume(returning: value)
        }

        func finishFailure(_ error: Error, cancelWork: Bool) {
            let (cont, w, t): (CheckedContinuation<Any, Error>?, Task<Void, Never>?, DispatchWorkItem?) = lock.withLock {
                if continuation == nil && !resumed {
                    if error is CancellationError {
                        cancelledBeforeInstall = true
                    }
                    return (nil, nil, nil)
                }
                guard !resumed else { return (nil, nil, nil) }
                resumed = true
                if error is CancellationError {
                    cancelledBeforeInstall = true
                }
                let c = continuation
                let wk = work
                let tm = timer
                continuation = nil
                work = nil
                timer = nil
                return (c, wk, tm)
            }
            t?.cancel()
            if cancelWork { w?.cancel() }
            cont?.resume(throwing: error)
        }
    }

    static func run<T: Sendable>(
        seconds: TimeInterval,
        stage: String = "capture",
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let bounded = max(0.05, seconds)
        try Task.checkCancellation()
        let state = RaceState()
        let raw: Any = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Any, Error>) in
                guard state.installContinuation(continuation) else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let work = Task.detached(priority: .userInitiated) {
                    do {
                        let value = try await operation()
                        state.finishSuccess(value)
                    } catch {
                        state.finishFailure(error, cancelWork: false)
                    }
                }
                let timer = DispatchWorkItem {
                    state.finishFailure(CaptureTimeoutError(stage: stage), cancelWork: true)
                }
                if state.attach(work: work, timer: timer) {
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + bounded, execute: timer)
                }
            }
        } onCancel: {
            state.finishFailure(CancellationError(), cancelWork: true)
        }
        return raw as! T
    }
}

/// Privacy-safe daemon health & TCC permission telemetry written atomically to `<state_dir>/daemon_health.json`.
/// Never records chat text, contact names, window titles, or user paths.
final class DaemonHealthTracker: @unchecked Sendable {
    struct Snapshot: Equatable {
        var status: String = "starting"
        var pid: Int32 = ProcessInfo.processInfo.processIdentifier
        var startedAtMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000.0)
        var heartbeatAtMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000.0)
        var screenCaptureGranted: Bool = false
        var accessibilityTrusted: Bool = false
        var paused: Bool = false
        var notifState: NotificationState = .starting
        var notifSubscriptionCount = 0
        var notifUnavailableSinceMs: Int64 = 0
        var notifAttached: Bool { notifState == .attached && notifSubscriptionCount > 0 }
        // Counts since process start. Count a candidate only once after
        // retries finish. Neither an empty read nor a duplicate is a new row.
        var ocrAttempts = 0
        var ocrUnchanged = 0
        var ocrNoCandidates = 0
        var ocrNoHeader = 0, ocrHeaderTextRejected = 0, ocrNoBody = 0, ocrNoWindow = 0
        var headerMisses: [HeaderMiss: Int] = [:]
        var ocrSelfCandidates = 0, ocrGroupPeerCandidates = 0, ocrGroupSenderUnknown = 0
        var ocrTitleHeld = 0, ocrTitleRecoveredCandidates = 0
        var ocrTitleConfirmedFrames = 0, ocrTitlePictographFrames = 0
        var labelIssues: [String: Int] = [:]
        var ocrSenderTrackedCandidates = 0, ocrSenderUpdates = 0
        var ocrDuplicate = 0, notifDuplicate = 0
        var ocrReadErrors = 0
        var lastOcrAttemptMs: Int64 = 0
        var notifCandidates = 0, notifCreated = 0, notifUnconfirmed = 0
        var ocrCandidates = 0, ocrCreated = 0, ocrUnconfirmed = 0
        var ocrInFlight: Bool = false
        var ocrTimeouts: Int = 0
        var ocrWatchdogResets: Int = 0
        var lastOcrAtMs: Int64 = 0
        var lastNotifAtMs: Int64 = 0
        var lastDeliveryOkAtMs: Int64 = 0
        var consecutiveDeliveryFailures: Int = 0
        var lastErrorCode: String = ""
        var supplements: [String: Int] = [:]
        var supplementState: [String: String] = [:]

        func toJSONObject() -> [String: Any] {
            var obj: [String: Any] = [
                "status": status,
                "pid": Int(pid),
                "started_at_ms": startedAtMs,
                "heartbeat_at_ms": heartbeatAtMs,
                "screen_capture_granted": screenCaptureGranted,
                "accessibility_trusted": accessibilityTrusted,
                "paused": paused,
                "notif_attached": notifAttached,
                "notif_state": notifState.rawValue,
                "notif_subscription_count": notifSubscriptionCount,
                "notif_unavailable_since_ms": notifUnavailableSinceMs,
                "ocr_attempts": ocrAttempts,
                "last_ocr_attempt_ms": lastOcrAttemptMs,
                "ocr_unchanged": ocrUnchanged,
                "ocr_no_candidates": ocrNoCandidates,
                "ocr_no_header": ocrNoHeader,
                "ocr_header_text_rejected": ocrHeaderTextRejected,
                "ocr_no_body": ocrNoBody,
                "ocr_no_window": ocrNoWindow,
                "ocr_self_candidates": ocrSelfCandidates,
                "ocr_group_peer_candidates": ocrGroupPeerCandidates,
                "ocr_group_sender_unknown": ocrGroupSenderUnknown,
                "ocr_title_held": ocrTitleHeld,
                "ocr_title_confirmed_frames": ocrTitleConfirmedFrames,
                "ocr_title_pictograph_frames": ocrTitlePictographFrames,
                "ocr_title_recovered_candidates": ocrTitleRecoveredCandidates,
                "ocr_sender_tracked_candidates": ocrSenderTrackedCandidates,
                "ocr_sender_updates": ocrSenderUpdates,
                "ocr_duplicate": ocrDuplicate,
                "notif_duplicate": notifDuplicate,
                "ocr_read_errors": ocrReadErrors,
                "notif_candidates": notifCandidates,
                "notif_created": notifCreated,
                "notif_unconfirmed": notifUnconfirmed,
                "ocr_candidates": ocrCandidates,
                "ocr_created": ocrCreated,
                "ocr_unconfirmed": ocrUnconfirmed,
                "ocr_in_flight": ocrInFlight,
                "ocr_timeouts": ocrTimeouts,
                "ocr_watchdog_resets": ocrWatchdogResets,
                "last_ocr_at_ms": lastOcrAtMs,
                "last_notif_at_ms": lastNotifAtMs,
                "last_delivery_ok_at_ms": lastDeliveryOkAtMs,
                "consecutive_delivery_failures": consecutiveDeliveryFailures,
            ]
            for (key, value) in labelIssues { obj["ocr_sender_" + key] = value }
            for (key, value) in supplements { obj[key] = value }
            for (key, value) in supplementState { obj[key] = value }
            for reason in HeaderMiss.allCases {
                obj["ocr_header_" + reason.rawValue] = headerMisses[reason, default: 0]
            }
            if !lastErrorCode.isEmpty {
                obj["last_error_code"] = lastErrorCode
            }
            return obj
        }
    }

    private let healthURL: URL?
    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "rawmemory.wechat.health.io", qos: .utility)
    private var state = Snapshot()
    private var lastLoggedKey: String = ""
    private var lastPersistedAtMs: Int64 = 0

    init(healthURL: URL?) {
        self.healthURL = healthURL
    }

    private static func nowMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000.0)
    }

    private func recomputeLocked(now: Int64) {
        state.heartbeatAtMs = now
        if state.lastErrorCode.hasPrefix("notif_") { state.lastErrorCode = "" }
        let requiresAX = state.notifState != .disabled && state.notifState != .noScope
        if state.paused {
            state.status = "paused"
            if state.lastErrorCode.hasPrefix("tcc_") { state.lastErrorCode = "" }
        } else if !state.screenCaptureGranted && !state.accessibilityTrusted && requiresAX {
            state.status = "permission_required"
            state.lastErrorCode = "tcc_screen_and_accessibility_denied"
        } else if !state.screenCaptureGranted {
            state.status = "degraded"
            state.lastErrorCode = "tcc_screen_capture_denied"
        } else if !state.accessibilityTrusted && requiresAX {
            state.status = "degraded"
            state.lastErrorCode = "tcc_accessibility_denied"
        } else if state.notifState.unavailable {
            state.status = "degraded"
            state.lastErrorCode = "notif_" + state.notifState.rawValue
        } else if state.consecutiveDeliveryFailures >= 3 {
            state.status = "degraded"
        } else {
            state.status = "ok"
            if state.lastErrorCode.hasPrefix("tcc_") { state.lastErrorCode = "" }
        }
    }

    @discardableResult
    func updatePermissions(
        screenCapture: Bool, accessibility: Bool, paused: Bool,
        notification: NotificationState? = nil, subscriptions: Int = 0
    ) -> (Snapshot, String?) {
        let now = Self.nowMs()
        let (snap, logLine, shouldPersist): (Snapshot, String?, Bool) = lock.withLock {
            state.screenCaptureGranted = screenCapture
            state.accessibilityTrusted = accessibility
            state.paused = paused
            // The independent OCR heartbeat can detect a revoked permission early, but
            // it cannot prove an AX banner subscription is active or clear its failure.
            var next = notification
            if paused {
                next = .paused
            } else if notification == nil && !accessibility && state.notifState == .attached {
                next = .accessibilityDenied
            }
            if var next {
                if next == .attached && (!accessibility || subscriptions < 1) {
                    next = accessibility ? .registrationFailed : .accessibilityDenied
                }
                state.notifState = next
                state.notifSubscriptionCount = next == .attached ? subscriptions : 0
                if next.unavailable {
                    if state.notifUnavailableSinceMs == 0 { state.notifUnavailableSinceMs = now }
                } else {
                    state.notifUnavailableSinceMs = 0
                }
            }
            recomputeLocked(now: now)
            let key = "\(state.status)|sc=\(state.screenCaptureGranted)|ax=\(state.accessibilityTrusted)|p=\(state.paused)|na=\(state.notifState.rawValue)|ns=\(state.notifSubscriptionCount)"
            var line: String? = nil
            var persistNow = (now - lastPersistedAtMs) >= 30_000
            if key != lastLoggedKey {
                lastLoggedKey = key
                persistNow = true
                let hint = state.lastErrorCode.hasPrefix("tcc_") && !paused
                    ? " hint=regrant_macos_tcc_if_host_resigned"
                    : ""
                line = "[wechat-connector] health status=\(state.status) screen_capture=\(screenCapture) accessibility=\(accessibility) notif_attached=\(state.notifAttached) notif_state=\(state.notifState.rawValue) paused=\(paused)\(hint)\n"
            }
            if persistNow { lastPersistedAtMs = now }
            return (state, line, persistNow)
        }
        if shouldPersist { schedulePersist() }
        return (snap, logLine)
    }

    enum Channel { case ocr, notification }
    enum ReadOutcome { case unchanged, noCandidates, noHeader, headerMiss(HeaderMiss), noBody, noWindow, error }

    func recordRead(_ outcome: ReadOutcome) {
        lock.withLock {
            switch outcome {
            case .unchanged: state.ocrUnchanged += 1
            case .noCandidates: state.ocrNoCandidates += 1
            case .headerMiss(let miss):
                state.headerMisses[miss, default: 0] += 1
                if miss.sawText { state.ocrHeaderTextRejected += 1 }
                fallthrough
            case .noHeader:
                state.ocrNoCandidates += 1
                state.ocrNoHeader += 1
            case .noBody:
                state.ocrNoCandidates += 1
                state.ocrNoBody += 1
            case .noWindow: state.ocrNoWindow += 1
            case .error: state.ocrReadErrors += 1
            }
        }
    }

    func recordChatCandidates(_ events: [[String: Any]]) {
        var own = 0, groupPeers = 0, unknown = 0, recovered = 0, tracked = 0
        for event in events where event["kind"] as? String == "visible_message" {
            guard let context = event["context"] as? [String: Any] else { continue }
            if context["title_evidence"] as? String == "confirmed_across_gap" { recovered += 1 }
            if context["sender_evidence"] as? String == "continuous_bubble" { tracked += 1 }
            if context["bubble_side"] as? String == "self" { own += 1 }
            else if context["is_group"] as? Bool == true {
                groupPeers += 1
                if event["actor"] as? String == "peer" { unknown += 1 }
            }
        }
        lock.withLock {
            state.ocrSelfCandidates += own
            state.ocrGroupPeerCandidates += groupPeers
            state.ocrGroupSenderUnknown += unknown
            state.ocrTitleRecoveredCandidates += recovered
            state.ocrSenderTrackedCandidates += tracked
        }
    }

    func recordSupplement(_ job: LocalSupplement.Job, _ result: SupplementResult) {
        lock.withLock {
            let key = job.rawValue + "_"
            state.supplements[key + "runs", default: 0] += 1
            state.supplements[key + "created", default: 0] += result.created
            state.supplements[key + "skipped", default: 0] += result.skipped
            if result.failed { state.supplements[key + "failed", default: 0] += 1 }
            state.supplements[key + "last_at_ms"] = Int(Self.nowMs())
            state.supplementState[key + "status"] = result.status
        }
        schedulePersist()
    }

    // Confirmed foreground chat batches, including deduplicated deliveries.
    // Counts are per frame, never per message or unique conversation.
    func recordConfirmedTitle(pictograph: Bool) {
        lock.withLock {
            state.ocrTitleConfirmedFrames += 1
            if pictograph { state.ocrTitlePictographFrames += 1 }
        }
    }

    func recordTitleHold() {
        lock.withLock { state.ocrTitleHeld += 1 }
    }

    // Accept only closed diagnostic codes. An unexpected label must never
    // become a key or a value in health JSON.
    func recordLabelIssues(_ chat: VisibleChat) {
        guard chat.isGroup else { return }
        lock.withLock {
            for row in chat.messages where row.peer && row.actor == "peer" && !row.recalled {
                let issue: String
                switch row.labelIssue {
                case "missing", "weak", "budget", "blocked", "layout": issue = row.labelIssue ?? "other"
                default: issue = "other"
                }
                state.labelIssues[issue, default: 0] += 1
            }
        }
    }

    func recordLearning(count: Int, saved: Bool) {
        lock.withLock {
            state.labelIssues[saved ? "links_saved" : "links_unsaved", default: 0] += count
        }
    }

    func recordSenderUpdates(_ count: Int) {
        lock.withLock { state.ocrSenderUpdates += count }
    }

    func recordDuplicate(_ channel: Channel) {
        lock.withLock {
            switch channel {
            case .ocr: state.ocrDuplicate += 1
            case .notification: state.notifDuplicate += 1
            }
        }
    }

    /// A nil result includes permission changes and failed acknowledgements.
    /// This is an observation of the delivery boundary, not an upstream total.
    func recordOutcome(_ channel: Channel, candidates: Int, created: Int?) {
        guard candidates > 0 else { return }
        let valid = created.flatMap { (0...candidates).contains($0) ? $0 : nil }
        lock.withLock {
            switch channel {
            case .notification:
                state.notifCandidates += candidates
                state.notifCreated += valid ?? 0
                if valid == nil { state.notifUnconfirmed += candidates }
            case .ocr:
                state.ocrCandidates += candidates
                state.ocrCreated += valid ?? 0
                if valid == nil { state.ocrUnconfirmed += candidates }
            }
        }
    }

    func setOcrInFlight(_ active: Bool) {
        lock.withLock {
            if active && !state.ocrInFlight {
                state.ocrAttempts += 1
                state.lastOcrAttemptMs = Self.nowMs()
            }
            state.ocrInFlight = active
            state.heartbeatAtMs = Self.nowMs()
        }
    }

    func recordOcrTimeout() {
        lock.withLock {
            state.ocrTimeouts += 1
            state.lastErrorCode = "ocr_capture_timeout"
            recomputeLocked(now: Self.nowMs())
        }
        schedulePersist()
    }

    func recordOcrWatchdogReset() {
        lock.withLock {
            state.ocrWatchdogResets += 1
            state.ocrInFlight = false
            state.lastErrorCode = "ocr_watchdog_reset"
            recomputeLocked(now: Self.nowMs())
        }
        schedulePersist()
    }

    func recordDeliveryOk() {
        let now = Self.nowMs()
        lock.withLock {
            state.lastDeliveryOkAtMs = now
            state.consecutiveDeliveryFailures = 0
            if !state.lastErrorCode.hasPrefix("tcc_") { state.lastErrorCode = "" }
            recomputeLocked(now: now)
        }
        schedulePersist()
    }

    func recordCaptureSuccess(channel: String) {
        let now = Self.nowMs()
        lock.withLock {
            if channel == "ocr" { state.lastOcrAtMs = now }
            if channel == "notif" { state.lastNotifAtMs = now }
            state.lastDeliveryOkAtMs = now
            state.consecutiveDeliveryFailures = 0
            if !state.lastErrorCode.hasPrefix("tcc_") { state.lastErrorCode = "" }
            recomputeLocked(now: now)
        }
        schedulePersist()
    }

    func recordDeliveryFailure(code: String) {
        lock.withLock {
            state.consecutiveDeliveryFailures += 1
            state.lastErrorCode = code
            recomputeLocked(now: Self.nowMs())
        }
        schedulePersist()
    }

    func snapshot() -> Snapshot {
        lock.withLock { state }
    }

    func persistCurrent() {
        lock.withLock {
            let now = Self.nowMs()
            lastPersistedAtMs = now
            recomputeLocked(now: now)
        }
        schedulePersist()
    }

    /// Synchronous drain for deterministic unit tests.
    func flushSync() {
        ioQueue.sync { self.writeLatestLockedSnapshot() }
    }

    private func schedulePersist() {
        guard healthURL != nil else { return }
        ioQueue.async { [weak self] in
            self?.writeLatestLockedSnapshot()
        }
    }

    private static func trimTrailingSlash(_ path: String) -> String {
        var trimmed = path
        while trimmed.count > 1 && trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
    }

    private static func openOrCreatePrivateDirectoryFD(at dir: URL) -> Int32? {
        var current = dir
        var missing: [String] = []
        var st = stat()
        while Darwin.lstat(trimTrailingSlash(current.path), &st) != 0 {
            guard errno == ENOENT else { return nil }
            let name = current.lastPathComponent
            let parent = current.deletingLastPathComponent()
            guard !name.isEmpty, name != "/", name != ".", name != "..",
                  trimTrailingSlash(parent.path) != trimTrailingSlash(current.path)
            else {
                return nil
            }
            missing.append(name)
            current = parent
        }
        // Refuse symlinked or non-directory existing parent/ancestor.
        guard (st.st_mode & S_IFMT) == S_IFDIR else { return nil }

        var dirfd = Darwin.open(
            trimTrailingSlash(current.path),
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        )
        guard dirfd >= 0 else { return nil }

        for name in missing.reversed() {
            if Darwin.mkdirat(dirfd, name, mode_t(0o700)) != 0 && errno != EEXIST {
                _ = Darwin.close(dirfd)
                return nil
            }
            let nextfd = Darwin.openat(dirfd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            _ = Darwin.close(dirfd)
            guard nextfd >= 0 else { return nil }
            dirfd = nextfd
            var childSt = stat()
            guard Darwin.fstat(dirfd, &childSt) == 0,
                  (childSt.st_mode & S_IFMT) == S_IFDIR
            else {
                _ = Darwin.close(dirfd)
                return nil
            }
            if childSt.st_uid == Darwin.geteuid() {
                _ = Darwin.fchmod(dirfd, mode_t(0o700))
            }
        }

        var finalSt = stat()
        guard Darwin.fstat(dirfd, &finalSt) == 0,
              (finalSt.st_mode & S_IFMT) == S_IFDIR
        else {
            _ = Darwin.close(dirfd)
            return nil
        }
        let homePath = trimTrailingSlash(FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path)
        let dirPath = trimTrailingSlash(dir.standardizedFileURL.path)
        let protectedDirs: Set<String> = ["/", "/tmp", "/private/tmp", homePath]
        if finalSt.st_uid == Darwin.geteuid(),
           !protectedDirs.contains(dirPath),
           (finalSt.st_mode & 0o777) != 0o700
        {
            _ = Darwin.fchmod(dirfd, mode_t(0o700))
        }
        return dirfd
    }

    @discardableResult
    static func atomicWritePrivateJSON(_ data: Data, to url: URL) -> Bool {
        let fileName = url.lastPathComponent
        guard !fileName.isEmpty, fileName != ".", fileName != "..", !fileName.contains("/") else {
            return false
        }
        let dir = url.deletingLastPathComponent()
        guard let dirfd = openOrCreatePrivateDirectoryFD(at: dir) else {
            return false
        }
        defer { _ = Darwin.close(dirfd) }

        // Refuse symlink or non-regular target before creating temp file.
        var targetSt = stat()
        if Darwin.fstatat(dirfd, fileName, &targetSt, AT_SYMLINK_NOFOLLOW) == 0 {
            guard (targetSt.st_mode & S_IFMT) == S_IFREG else {
                return false
            }
        } else if errno != ENOENT {
            return false
        }

        let tmpName = ".\(fileName).\(UUID().uuidString).tmp"
        let fd = Darwin.openat(
            dirfd,
            tmpName,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            mode_t(0o600)
        )
        guard fd >= 0 else { return false }

        var fdClosed = false
        var renamed = false
        defer {
            if !fdClosed {
                _ = Darwin.close(fd)
            }
            if !renamed {
                _ = Darwin.unlinkat(dirfd, tmpName, 0)
            }
        }

        // Explicitly enforce 0o600 regardless of process umask.
        guard Darwin.fchmod(fd, mode_t(0o600)) == 0 else { return false }

        var writeOk = true
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var written = 0
            while written < rawBuf.count {
                let n = Darwin.write(fd, base.advanced(by: written), rawBuf.count - written)
                if n > 0 {
                    written += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    writeOk = false
                    break
                }
            }
        }
        guard writeOk, Darwin.fsync(fd) == 0 else { return false }
        let closeResult = Darwin.close(fd)
        fdClosed = true
        guard closeResult == 0 else { return false }

        // Re-verify target immediately before atomic rename so a symlink cannot be replaced.
        var preRenameSt = stat()
        if Darwin.fstatat(dirfd, fileName, &preRenameSt, AT_SYMLINK_NOFOLLOW) == 0 {
            guard (preRenameSt.st_mode & S_IFMT) == S_IFREG else {
                return false
            }
        } else if errno != ENOENT {
            return false
        }

        guard Darwin.renameat(dirfd, tmpName, dirfd, fileName) == 0 else {
            return false
        }
        renamed = true
        return true
    }

    private func writeLatestLockedSnapshot() {
        guard let url = healthURL else { return }
        let snap = lock.withLock { state }
        guard let data = try? JSONSerialization.data(withJSONObject: snap.toJSONObject(), options: [.sortedKeys]) else {
            return
        }
        // Best-effort private health file persistence must never crash the sensor.
        Self.atomicWritePrivateJSON(data, to: url)
    }
}
