import AppKit
import CoreGraphics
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

    static func paused(in root: URL, now: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> Bool {
        struct State: Decodable {
            let paused: Bool?
            let until_ms: Int64?
            let paused_until_ms: Int64?
        }
        let url = root.appendingPathComponent("privacy_pause.json")
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attrs[.type] as? FileAttributeType == .typeRegular,
                  (attrs[.size] as? NSNumber)?.intValue ?? Int.max <= 16384 else { return true }
            let state = try JSONDecoder().decode(State.self, from: Data(contentsOf: url))
            if let until = state.paused_until_ms, until > now { return true }
            guard state.paused == true else { return false }
            return state.until_ms.map { $0 > now } ?? true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return false
        } catch { return true }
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
        var notifAttached: Bool = false
        var ocrInFlight: Bool = false
        var ocrTimeouts: Int = 0
        var ocrWatchdogResets: Int = 0
        var lastOcrAtMs: Int64 = 0
        var lastNotifAtMs: Int64 = 0
        var lastDeliveryOkAtMs: Int64 = 0
        var consecutiveDeliveryFailures: Int = 0
        var lastErrorCode: String = ""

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
                "ocr_in_flight": ocrInFlight,
                "ocr_timeouts": ocrTimeouts,
                "ocr_watchdog_resets": ocrWatchdogResets,
                "last_ocr_at_ms": lastOcrAtMs,
                "last_notif_at_ms": lastNotifAtMs,
                "last_delivery_ok_at_ms": lastDeliveryOkAtMs,
                "consecutive_delivery_failures": consecutiveDeliveryFailures,
            ]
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
        if state.paused {
            state.status = "paused"
            if state.lastErrorCode.hasPrefix("tcc_") { state.lastErrorCode = "" }
        } else if !state.screenCaptureGranted && !state.accessibilityTrusted {
            state.status = "permission_required"
            state.lastErrorCode = "tcc_screen_and_accessibility_denied"
        } else if !state.screenCaptureGranted {
            state.status = "degraded"
            state.lastErrorCode = "tcc_screen_capture_denied"
        } else if !state.accessibilityTrusted {
            state.status = "degraded"
            state.lastErrorCode = "tcc_accessibility_denied"
        } else if state.consecutiveDeliveryFailures >= 3 {
            state.status = "degraded"
        } else {
            state.status = "ok"
            if state.lastErrorCode.hasPrefix("tcc_") { state.lastErrorCode = "" }
        }
    }

    @discardableResult
    func updatePermissions(screenCapture: Bool, accessibility: Bool, paused: Bool, notifAttached: Bool? = nil) -> (Snapshot, String?) {
        let now = Self.nowMs()
        let (snap, logLine, shouldPersist): (Snapshot, String?, Bool) = lock.withLock {
            state.screenCaptureGranted = screenCapture
            state.accessibilityTrusted = accessibility
            state.paused = paused
            if let notifAttached { state.notifAttached = notifAttached }
            recomputeLocked(now: now)
            let key = "\(state.status)|sc=\(state.screenCaptureGranted)|ax=\(state.accessibilityTrusted)|p=\(state.paused)|na=\(state.notifAttached)"
            var line: String? = nil
            var persistNow = (now - lastPersistedAtMs) >= 30_000
            if key != lastLoggedKey {
                lastLoggedKey = key
                persistNow = true
                let hint = (!screenCapture || !accessibility) && !paused
                    ? " hint=regrant_macos_tcc_if_host_resigned"
                    : ""
                line = "[wechat-connector] health status=\(state.status) screen_capture=\(screenCapture) accessibility=\(accessibility) notif_attached=\(state.notifAttached) paused=\(paused)\(hint)\n"
            }
            if persistNow { lastPersistedAtMs = now }
            return (state, line, persistNow)
        }
        if shouldPersist { schedulePersist() }
        return (snap, logLine)
    }

    func setOcrInFlight(_ active: Bool) {
        lock.withLock {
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

    private func writeLatestLockedSnapshot() {
        guard let url = healthURL else { return }
        let snap = lock.withLock { state }
        do {
            let dir = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: snap.toJSONObject(), options: [.sortedKeys])
            let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
            try data.write(to: tmp, options: .atomic)
            _ = try? FileManager.default.replaceItemAt(url, withItemAt: tmp)
            if FileManager.default.fileExists(atPath: tmp.path) {
                try? FileManager.default.removeItem(at: tmp)
            }
        } catch {
            // Best-effort health file persistence must never crash the sensor.
        }
    }
}
