import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Standalone headless macOS helper daemon for the community `rawmemory-connector-wechat` plugin.
/// Runs completely outside Raw Memory.app and communicates strictly via localhost HTTP `/api/v2/events/batch`.
@MainActor
final class HelperDelegate: NSObject, NSApplicationDelegate {
    private let dataDir: URL
    private let health: DaemonHealthTracker
    private let engine: EngineManager
    private let ocrSensor: NativeWeChatOCRSensor
    private let notifSensor: NativeWeChatNotifSensor
    private var appObserver: NSObjectProtocol?
    private var refreshTimer: Timer?
    private var interruptions: [NSObjectProtocol] = []
    private var wakeObservers: [NSObjectProtocol] = []
    private var isWeChatActive: Bool = false

    init(dataDir: URL, baseURL: URL, stateDir: URL) {
        self.dataDir = dataDir
        self.health = DaemonHealthTracker(healthURL: stateDir.appendingPathComponent("daemon_health.json"))
        self.engine = EngineManager(dataDir: dataDir, baseURL: baseURL, health: health)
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
        _ = ocrSensor.recoverStaleInFlightIfNeeded()
        if let front = NSWorkspace.shared.frontmostApplication {
            handleActivation(front)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        fputs("[wechat-connector] started\n", stderr)
        refreshHealthAndSensors()
        Task { await engine.refreshKnownSessions() }
        notifSensor.start()

        appObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            MainActor.assumeIsolated {
                self?.handleActivation(app)
            }
        }
        let center = NSWorkspace.shared.notificationCenter
        for event in [NSWorkspace.screensDidSleepNotification, NSWorkspace.willSleepNotification,
                      NSWorkspace.sessionDidResignActiveNotification] {
            interruptions.append(center.addObserver(forName: event, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.ocrSensor.interrupt() }
            })
        }
        for event in [NSWorkspace.screensDidWakeNotification, NSWorkspace.didWakeNotification,
                      NSWorkspace.sessionDidBecomeActiveNotification] {
            wakeObservers.append(center.addObserver(forName: event, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isWeChatActive = false
                    self?.refreshHealthAndSensors()
                }
            })
        }
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.refreshHealthAndSensors()
                Task { await self.engine.refreshKnownSessions() }
            }
        }
    }

    private func handleActivation(_ app: NSRunningApplication) {
        let active = CaptureBoundary.bundleIDs.contains(app.bundleIdentifier ?? "")
        if active != isWeChatActive {
            isWeChatActive = active
            ocrSensor.setWeChatFrontmost(active)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let obs = appObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        for observer in interruptions { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        interruptions.removeAll()
        for observer in wakeObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        wakeObservers.removeAll()
        refreshTimer?.invalidate()
        ocrSensor.stop()
        notifSensor.stop()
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
