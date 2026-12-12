import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Standalone headless macOS helper daemon for the community `rawmemory-connector-wechat` plugin.
/// Runs completely outside Raw Memory.app and communicates strictly via localhost HTTP `/api/v2/events/batch`.
@MainActor
final class HelperDelegate: NSObject, NSApplicationDelegate {
    private let engine: EngineManager
    private let ocrSensor: NativeWeChatOCRSensor
    private let notifSensor: NativeWeChatNotifSensor
    private var appObserver: NSObjectProtocol?
    private var refreshTimer: Timer?
    private var interruptions: [NSObjectProtocol] = []
    private var isWeChatActive: Bool = false

    init(dataDir: URL, baseURL: URL) {
        self.engine = EngineManager(dataDir: dataDir, baseURL: baseURL)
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

    func applicationDidFinishLaunching(_ notification: Notification) {
        fputs("[wechat-connector] started\n", stderr)
        Task { await engine.refreshKnownSessions() }
        notifSensor.start()

        if let front = NSWorkspace.shared.frontmostApplication {
            handleActivation(front)
        }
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
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 60.0, repeats: true) { [weak self] _ in
            guard let eng = self?.engine else { return }
            Task { await eng.refreshKnownSessions() }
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
    let delegate = HelperDelegate(dataDir: URL(fileURLWithPath: dataDirPath), baseURL: baseURL)
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
}
