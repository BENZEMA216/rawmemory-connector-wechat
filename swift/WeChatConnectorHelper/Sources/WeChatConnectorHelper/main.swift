import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

/// Standalone headless macOS helper daemon for the community `rawmemory-connector-wechat` plugin.
/// Live events use loopback. Optional owner supplements use the local Hub runtime.
@MainActor
final class HelperDelegate: NSObject, NSApplicationDelegate {
    nonisolated static let defaultRefreshInterval: TimeInterval = 60.0
    nonisolated static let defaultRefreshTolerance: TimeInterval = 6.0

    private let dataDir: URL
    private let health: DaemonHealthTracker
    private let engine: EngineManager
    private let ocrSensor: NativeWeChatOCRSensor
    private let notifSensor: NativeWeChatNotifSensor
    private let catchup = CatchupDriver()
    private let workspaceNotificationCenter: NotificationCenter
    private let distributedNotificationCenter: NotificationCenter
    private let refreshInterval: TimeInterval
    private let refreshTolerance: TimeInterval
    private let startSensors: Bool
    private let terminationSignals: [Int32]
    private let onRefreshTick: (() -> Void)?
    private let onWakeResume: (() -> Void)?
    private let terminateAction: @MainActor () -> Void

    private var appObserver: NSObjectProtocol?
    private var refreshTimer: Timer?
    private var interruptions: [NSObjectProtocol] = []
    private var wakeObservers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []
    private var signalSources: [DispatchSourceSignal] = []

    private var isWeChatActive: Bool = false
    private(set) var isRunning: Bool = false
    private(set) var didBeginShutdown: Bool = false
    private(set) var isSystemSleeping: Bool = false
    private(set) var isDisplayAsleep: Bool = false
    private(set) var isSessionLocked: Bool = false
    private(set) var installedSignalNumbers: [Int32] = []

    var isSuspendedForSleepOrLock: Bool {
        isSystemSleeping || isDisplayAsleep || isSessionLocked
    }

    var shouldRunRefreshTimer: Bool {
        isRunning && !didBeginShutdown && !isSuspendedForSleepOrLock
    }

    var isRefreshTimerActive: Bool {
        refreshTimer?.isValid == true
    }

    var activeRefreshTimerInterval: TimeInterval? {
        guard let timer = refreshTimer, timer.isValid else { return nil }
        return timer.timeInterval
    }

    var activeRefreshTimerTolerance: TimeInterval? {
        guard let timer = refreshTimer, timer.isValid else { return nil }
        return timer.tolerance
    }

    var activeSignalSourceCount: Int {
        signalSources.count
    }

    init(
        dataDir: URL,
        baseURL: URL,
        stateDir: URL,
        workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        distributedNotificationCenter: NotificationCenter = DistributedNotificationCenter.default(),
        refreshInterval: TimeInterval = HelperDelegate.defaultRefreshInterval,
        refreshTolerance: TimeInterval = HelperDelegate.defaultRefreshTolerance,
        startSensors: Bool = true,
        terminationSignals: [Int32] = [SIGTERM, SIGINT],
        onRefreshTick: (() -> Void)? = nil,
        onWakeResume: (() -> Void)? = nil,
        terminateAction: (@MainActor () -> Void)? = nil
    ) {
        self.dataDir = dataDir
        self.health = DaemonHealthTracker(healthURL: stateDir.appendingPathComponent("daemon_health.json"))
        self.engine = EngineManager(dataDir: dataDir, baseURL: baseURL, health: health, stateDir: stateDir)
        self.workspaceNotificationCenter = workspaceNotificationCenter
        self.distributedNotificationCenter = distributedNotificationCenter
        self.refreshInterval = refreshInterval
        self.refreshTolerance = refreshTolerance
        self.startSensors = startSensors
        self.terminationSignals = terminationSignals
        self.onRefreshTick = onRefreshTick
        self.onWakeResume = onWakeResume
        self.terminateAction = terminateAction ?? {
            NSApp.terminate(nil)
            // `NSApp.terminate(nil)` does not return on normal termination; if a headless
            // `.prohibited` run-loop state defers it, exit cleanly now that sensors are stopped.
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.3) {
                Darwin.exit(0)
            }
        }
        self.ocrSensor = NativeWeChatOCRSensor(
            engine: engine,
            isPaused: { CaptureBoundary.paused(in: dataDir) || !CaptureBoundary.sessionAvailable() },
            onCaptureSummary: { _, count in
                fputs("[wechat-connector] OCR +\(count)\n", stderr)
            }
        )
        self.notifSensor = NativeWeChatNotifSensor(
            engine: engine,
            isPaused: { CaptureBoundary.paused(in: dataDir) || !CaptureBoundary.sessionAvailable() },
            onCaptureSummary: { _, count in
                fputs("[wechat-connector] NOTIF +\(count)\n", stderr)
            }
        )
        super.init()
    }

    private func refreshHealthAndSensors() {
        let (_, logLine) = health.updatePermissions(
            screenCapture: CGPreflightScreenCaptureAccess(),
            accessibility: AXIsProcessTrusted(),
            paused: CaptureBoundary.paused(in: dataDir) || !CaptureBoundary.sessionAvailable()
        )
        if let logLine { fputs(logLine, stderr) }
        notifSensor.recheckAttachment()
        catchup.refresh(root: dataDir, health: health)
        _ = ocrSensor.recoverStaleInFlightIfNeeded()
        if let front = NSWorkspace.shared.frontmostApplication {
            handleActivation(front)
        }
    }

    private func suspendRefreshTimer() {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    private func syncRefreshTimerState() {
        guard shouldRunRefreshTimer else {
            suspendRefreshTimer()
            return
        }
        // Prevent double-scheduling when display wake, system wake, and unlock fire back-to-back.
        if let existing = refreshTimer, existing.isValid {
            return
        }
        refreshTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: refreshInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.shouldRunRefreshTimer else { return }
                self.performPeriodicRefresh()
            }
        }
        // Allow macOS timer coalescing (10% tolerance) to batch wakeups for energy efficiency.
        timer.tolerance = refreshTolerance
        refreshTimer = timer
    }

    private func performPeriodicRefresh() {
        onRefreshTick?()
        guard startSensors else { return }
        refreshHealthAndSensors()
        Task { await engine.refreshKnownSessions() }
    }

    func handleSleepOrLockStateChange(
        systemSleeping: Bool? = nil,
        displayAsleep: Bool? = nil,
        sessionLocked: Bool? = nil
    ) {
        guard !didBeginShutdown else { return }
        let wasSuspended = isSuspendedForSleepOrLock
        if let value = systemSleeping { isSystemSleeping = value }
        if let value = displayAsleep { isDisplayAsleep = value }
        if let value = sessionLocked { isSessionLocked = value }
        let nowSuspended = isSuspendedForSleepOrLock

        if nowSuspended {
            isWeChatActive = false
            ocrSensor.stop()
            notifSensor.stop()
            catchup.suspend()
            suspendRefreshTimer()
            return
        }

        syncRefreshTimerState()
        isWeChatActive = false
        if startSensors {
            notifSensor.start()
            refreshHealthAndSensors()
        }
        if wasSuspended {
            onWakeResume?()
        }
    }

    /// Ignore default POSIX `SIGTERM`/`SIGINT` delivery and handle them via retained GCD
    /// signal sources on `.main` so plugin stops run graceful shutdown cleanup instead of
    /// exiting abruptly without invoking `applicationWillTerminate`.
    private func installTerminationSignalHandlers() {
        guard signalSources.isEmpty, !didBeginShutdown else { return }
        for sig in terminationSignals {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else {
                        Darwin.exit(0)
                    }
                    self.handleTerminationSignal()
                }
            }
            source.resume()
            signalSources.append(source)
            installedSignalNumbers.append(sig)
        }
    }

    private func handleTerminationSignal() {
        guard !didBeginShutdown else { return }
        performShutdownOnce()
        terminateAction()
    }

    private func installWorkspaceAndSessionObservers() {
        let center = workspaceNotificationCenter
        if startSensors {
            appObserver = center.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                MainActor.assumeIsolated {
                    self?.handleActivation(app)
                }
            }
        }
        interruptions.append(
            center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleSleepOrLockStateChange(systemSleeping: true)
                }
            }
        )
        interruptions.append(
            center.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleSleepOrLockStateChange(displayAsleep: true)
                }
            }
        )
        interruptions.append(
            center.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleSleepOrLockStateChange(sessionLocked: true)
                }
            }
        )
        wakeObservers.append(
            center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleSleepOrLockStateChange(systemSleeping: false)
                }
            }
        )
        wakeObservers.append(
            center.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleSleepOrLockStateChange(displayAsleep: false)
                }
            }
        )
        wakeObservers.append(
            center.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleSleepOrLockStateChange(sessionLocked: false)
                }
            }
        )

        let distCenter = distributedNotificationCenter
        distributedObservers.append(
            distCenter.addObserver(
                forName: Notification.Name("com.apple.screenIsLocked"),
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleSleepOrLockStateChange(sessionLocked: true)
                }
            }
        )
        distributedObservers.append(
            distCenter.addObserver(
                forName: Notification.Name("com.apple.screenIsUnlocked"),
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleSleepOrLockStateChange(sessionLocked: false)
                }
            }
        )
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !didBeginShutdown else { return }
        isRunning = true
        installTerminationSignalHandlers()
        fputs("[wechat-connector] started\n", stderr)
        if startSensors {
            notifSensor.start()
            refreshHealthAndSensors()
            Task { await engine.refreshKnownSessions() }
        }
        installWorkspaceAndSessionObservers()
        syncRefreshTimerState()
    }

    private func handleActivation(_ app: NSRunningApplication) {
        guard !isSuspendedForSleepOrLock, !didBeginShutdown else { return }
        let active = CaptureBoundary.bundleIDs.contains(app.bundleIdentifier ?? "")
        if active != isWeChatActive {
            isWeChatActive = active
            ocrSensor.setWeChatFrontmost(active)
        }
    }

    func performShutdownOnce() {
        guard !didBeginShutdown else { return }
        didBeginShutdown = true
        isRunning = false
        for source in signalSources {
            source.cancel()
        }
        signalSources.removeAll()
        if let obs = appObserver {
            workspaceNotificationCenter.removeObserver(obs)
            appObserver = nil
        }
        for observer in interruptions {
            workspaceNotificationCenter.removeObserver(observer)
        }
        interruptions.removeAll()
        for observer in wakeObservers {
            workspaceNotificationCenter.removeObserver(observer)
        }
        wakeObservers.removeAll()
        for observer in distributedObservers {
            distributedNotificationCenter.removeObserver(observer)
        }
        distributedObservers.removeAll()
        suspendRefreshTimer()
        isWeChatActive = false
        ocrSensor.stop()
        notifSensor.stop()
        catchup.suspend()
        if startSensors {
            health.flushSync()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        performShutdownOnce()
    }
}

func parseArg(_ flag: String, default fallback: String) -> String {
    let args = CommandLine.arguments
    if let idx = args.firstIndex(of: flag), idx + 1 < args.count {
        return args[idx + 1]
    }
    return fallback
}

if CommandLine.arguments.contains("--check-permissions") {
    let screenOk = CGPreflightScreenCaptureAccess()
    let axOk = AXIsProcessTrusted()
    let status = (screenOk && axOk) ? "ok" : ((!screenOk && !axOk) ? "permission_required" : "degraded")
    print("{\"status\":\"\(status)\",\"screen_capture_granted\":\(screenOk),\"accessibility_trusted\":\(axOk)}")
    exit(0)
}

if CommandLine.arguments.contains("--request-permissions") {
    let screenOk = CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess()
    let axOpts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
    let axOk = AXIsProcessTrustedWithOptions(axOpts)
    print("{\"screen_capture_granted\":\(screenOk),\"accessibility_trusted\":\(axOk)}")
    exit(0)
}

let defaultData = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".local/share/context-hub-v2").path
let dataDirPath = parseArg(
    "--data-dir",
    default: ProcessInfo.processInfo.environment["RAW_MEMORY_DATA_DIR"] ?? defaultData
)
if CommandLine.arguments.contains("--open-group-recall") {
    let root = URL(fileURLWithPath: dataDirPath)
    let opened = MainActor.assumeIsolated { GroupRecallWindow.open(root: root) }
    print(opened ? #"{"ok":true,"status":"ok"}"# : #"{"ok":false,"status":"unavailable"}"#)
    exit(opened ? 0 : 1)
}
if CommandLine.arguments.contains("--group-recall-window") {
    MainActor.assumeIsolated { GroupRecallWindow.run(root: URL(fileURLWithPath: dataDirPath)) }
    exit(0)
}
if CommandLine.arguments.contains("--local-archive") {
    let root = URL(fileURLWithPath: dataDirPath)
    let result = LocalSupplement.perform(.archive, root: root) {
        CaptureBoundary.sessionAvailable() && !CaptureBoundary.paused(in: root) && LocalSupplement.personalMode(root)
    }
    // The import may have committed readable files while reporting other
    // unavailable files. Keep that warning, without signaling a failed commit.
    let completed = result.ok || result.status == "degraded"
    let summary: [String: Any] = ["ok": completed, "status": result.status,
                                  "created": result.created, "skipped": result.skipped]
    if let json = try? JSONSerialization.data(withJSONObject: summary) {
        print(String(decoding: json, as: UTF8.self))
    }
    exit(completed ? 0 : 1)
}

let defaultState = URL(fileURLWithPath: dataDirPath)
    .appendingPathComponent("plugin_state/rawmemory-connector-wechat").path
let stateDirPath = parseArg(
    "--state-dir",
    default: ProcessInfo.processInfo.environment["RAW_MEMORY_PLUGIN_STATE_DIR"] ?? defaultState
)
let endpointStr = parseArg(
    "--endpoint",
    default: ProcessInfo.processInfo.environment["RAW_MEMORY_WORKBENCH_URL"] ?? "http://127.0.0.1:8765"
)
guard let baseURL = LocalHub.endpoint(endpointStr) else {
    fputs("[wechat-connector] a loopback Hub endpoint is required\n", stderr)
    exit(64)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    let delegate = HelperDelegate(
        dataDir: URL(fileURLWithPath: dataDirPath),
        baseURL: baseURL,
        stateDir: URL(fileURLWithPath: stateDirPath)
    )
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
}
