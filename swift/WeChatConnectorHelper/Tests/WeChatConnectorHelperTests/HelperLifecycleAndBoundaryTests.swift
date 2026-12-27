import AppKit
import Darwin
import Foundation
import XCTest
@testable import WeChatConnectorHelper

final class HelperLifecycleAndBoundaryTests: XCTestCase {
    private func makeTempRoot(prefix: String = "wx-polish") throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func posixMode(atPath path: String) throws -> mode_t {
        var st = stat()
        guard Darwin.lstat(path, &st) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return st.st_mode
    }

    // MARK: - P1-W1: Sleep/Lock Refresh Timer Suspension, Tolerance & Signal Handling

    @MainActor
    func testRefreshTimerDefaultsTo60sWith10PercentToleranceAndCleansUpOnTerminate() throws {
        let root = try makeTempRoot(prefix: "wx-timer-defaults")
        let wsCenter = NotificationCenter()
        let distCenter = NotificationCenter()
        let delegate = HelperDelegate(
            dataDir: root,
            baseURL: URL(string: "http://127.0.0.1:1")!,
            stateDir: root.appendingPathComponent("state"),
            workspaceNotificationCenter: wsCenter,
            distributedNotificationCenter: distCenter,
            startSensors: false,
            terminationSignals: []
        )
        defer { delegate.performShutdownOnce() }

        XCTAssertFalse(delegate.isRefreshTimerActive)
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))

        XCTAssertTrue(delegate.isRunning)
        XCTAssertTrue(delegate.isRefreshTimerActive)
        XCTAssertEqual(delegate.activeRefreshTimerInterval, 60.0)
        XCTAssertEqual(delegate.activeRefreshTimerTolerance, 6.0)

        delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        XCTAssertFalse(delegate.isRunning)
        XCTAssertTrue(delegate.didBeginShutdown)
        XCTAssertFalse(delegate.isRefreshTimerActive)
        XCTAssertNil(delegate.activeRefreshTimerInterval)
        XCTAssertNil(delegate.activeRefreshTimerTolerance)
    }

    @MainActor
    func testSleepDisplaySleepAndSessionResignSuspendAndResumeRefreshTimer() throws {
        let root = try makeTempRoot(prefix: "wx-timer-sleep")
        let wsCenter = NotificationCenter()
        let distCenter = NotificationCenter()
        var tickCount = 0
        var wakeCount = 0

        let delegate = HelperDelegate(
            dataDir: root,
            baseURL: URL(string: "http://127.0.0.1:1")!,
            stateDir: root.appendingPathComponent("state"),
            workspaceNotificationCenter: wsCenter,
            distributedNotificationCenter: distCenter,
            refreshInterval: 0.04,
            refreshTolerance: 0.004,
            startSensors: false,
            terminationSignals: [],
            onRefreshTick: { tickCount += 1 },
            onWakeResume: { wakeCount += 1 }
        )
        defer { delegate.performShutdownOnce() }

        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        XCTAssertTrue(delegate.isRefreshTimerActive)
        XCTAssertEqual(delegate.activeRefreshTimerInterval, 0.04)
        XCTAssertEqual(delegate.activeRefreshTimerTolerance, 0.004)

        // Confirm timer actually fires while awake.
        RunLoop.main.run(until: Date().addingTimeInterval(0.12))
        XCTAssertGreaterThan(tickCount, 0)

        // 1. System sleep suspends timer completely (0 ticks while asleep).
        wsCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertTrue(delegate.isSystemSleeping)
        XCTAssertTrue(delegate.isSuspendedForSleepOrLock)
        XCTAssertFalse(delegate.isRefreshTimerActive)
        let ticksAtSleep = tickCount
        RunLoop.main.run(until: Date().addingTimeInterval(0.14))
        XCTAssertEqual(tickCount, ticksAtSleep, "refreshTimer must not fire during system sleep")

        // System wake resumes timer.
        wsCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertFalse(delegate.isSystemSleeping)
        XCTAssertFalse(delegate.isSuspendedForSleepOrLock)
        XCTAssertTrue(delegate.isRefreshTimerActive)
        XCTAssertEqual(delegate.activeRefreshTimerTolerance, 0.004)
        XCTAssertEqual(wakeCount, 1)
        RunLoop.main.run(until: Date().addingTimeInterval(0.12))
        XCTAssertGreaterThan(tickCount, ticksAtSleep)

        // 2. Display sleep suspends timer; display wake resumes it.
        wsCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        XCTAssertTrue(delegate.isDisplayAsleep)
        XCTAssertFalse(delegate.isRefreshTimerActive)
        let ticksAtDisplaySleep = tickCount
        RunLoop.main.run(until: Date().addingTimeInterval(0.12))
        XCTAssertEqual(tickCount, ticksAtDisplaySleep)
        wsCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        XCTAssertFalse(delegate.isDisplayAsleep)
        XCTAssertTrue(delegate.isRefreshTimerActive)
        XCTAssertEqual(wakeCount, 2)

        // 3. Session resign suspends timer; session become active resumes it.
        wsCenter.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        XCTAssertTrue(delegate.isSessionLocked)
        XCTAssertFalse(delegate.isRefreshTimerActive)
        wsCenter.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        XCTAssertFalse(delegate.isSessionLocked)
        XCTAssertTrue(delegate.isRefreshTimerActive)
        XCTAssertEqual(wakeCount, 3)

        // 4. Screen lock distributed notification suspends timer; unlock resumes it.
        distCenter.post(name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        XCTAssertTrue(delegate.isSessionLocked)
        XCTAssertFalse(delegate.isRefreshTimerActive)
        distCenter.post(name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
        XCTAssertFalse(delegate.isSessionLocked)
        XCTAssertTrue(delegate.isRefreshTimerActive)
        XCTAssertEqual(wakeCount, 4)

        // 5. Overlapping display sleep + system sleep: Dark Wake (`didWake` without `screensDidWake`)
        //    must keep the refresh timer suspended until displays also wake.
        wsCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        wsCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertFalse(delegate.isRefreshTimerActive)
        wsCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertTrue(delegate.isSuspendedForSleepOrLock)
        XCTAssertFalse(delegate.isRefreshTimerActive, "Dark Wake with display still asleep must not resume timer")
        XCTAssertEqual(wakeCount, 4)
        wsCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        XCTAssertFalse(delegate.isSuspendedForSleepOrLock)
        XCTAssertTrue(delegate.isRefreshTimerActive)
        XCTAssertEqual(wakeCount, 5)

        // 6. Overlapping lock + display wake keeps timer suspended until unlocked.
        wsCenter.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        wsCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        wsCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        XCTAssertTrue(delegate.isSuspendedForSleepOrLock)
        XCTAssertFalse(delegate.isRefreshTimerActive)
        wsCenter.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        XCTAssertTrue(delegate.isRefreshTimerActive)
        XCTAssertEqual(wakeCount, 6)

        // 7. After shutdown, late wake notifications must never restart the timer.
        delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        XCTAssertFalse(delegate.isRefreshTimerActive)
        wsCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        wsCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        wsCenter.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        XCTAssertFalse(delegate.isRefreshTimerActive)
    }

    @MainActor
    func testSIGTERMAndSIGINTHandlersTriggerGracefulShutdownOnce() throws {
        // Snapshot and restore process signal dispositions so xctest stays clean.
        let prevTerm = Darwin.signal(SIGTERM, SIG_DFL)
        let prevInt = Darwin.signal(SIGINT, SIG_DFL)
        _ = Darwin.signal(SIGTERM, prevTerm)
        _ = Darwin.signal(SIGINT, prevInt)
        defer {
            _ = Darwin.signal(SIGTERM, prevTerm)
            _ = Darwin.signal(SIGINT, prevInt)
        }

        for sig in [SIGTERM, SIGINT] {
            let root = try makeTempRoot(prefix: "wx-signal-\(sig)")
            let wsCenter = NotificationCenter()
            let distCenter = NotificationCenter()
            let terminated = expectation(description: "Graceful shutdown on signal \(sig)")
            var terminateCalls = 0

            let delegate = HelperDelegate(
                dataDir: root,
                baseURL: URL(string: "http://127.0.0.1:1")!,
                stateDir: root.appendingPathComponent("state"),
                workspaceNotificationCenter: wsCenter,
                distributedNotificationCenter: distCenter,
                startSensors: false,
                terminationSignals: [SIGTERM, SIGINT],
                terminateAction: {
                    terminateCalls += 1
                    terminated.fulfill()
                }
            )
            defer { delegate.performShutdownOnce() }

            delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
            XCTAssertEqual(delegate.installedSignalNumbers, [SIGTERM, SIGINT])
            XCTAssertEqual(delegate.activeSignalSourceCount, 2)
            XCTAssertTrue(delegate.isRefreshTimerActive)

            XCTAssertEqual(Darwin.kill(Darwin.getpid(), sig), 0)
            wait(for: [terminated], timeout: 2.0)

            XCTAssertEqual(terminateCalls, 1)
            XCTAssertTrue(delegate.didBeginShutdown)
            XCTAssertFalse(delegate.isRunning)
            XCTAssertFalse(delegate.isRefreshTimerActive)
            XCTAssertEqual(delegate.activeSignalSourceCount, 0)

            // Subsequent applicationWillTerminate must be an idempotent no-op.
            delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
            XCTAssertEqual(terminateCalls, 1)
        }
    }

    // MARK: - P2-W2: CaptureBoundary.paused O_NOFOLLOW / O_NONBLOCK / fstat / Bounded Read

    func testCaptureBoundaryPausedRefusesSymlinksFIFOsDirsAndOversizedFiles() throws {
        let fm = FileManager.default
        let root = try makeTempRoot(prefix: "wx-pause")
        let pauseURL = root.appendingPathComponent("privacy_pause.json")

        // 1. Missing pause file -> not paused.
        XCTAssertFalse(CaptureBoundary.paused(in: root))

        // 2. Valid regular pause files.
        try Data(#"{"paused":false}"#.utf8).write(to: pauseURL, options: .atomic)
        XCTAssertFalse(CaptureBoundary.paused(in: root))

        try Data(#"{"paused":true}"#.utf8).write(to: pauseURL, options: .atomic)
        XCTAssertTrue(CaptureBoundary.paused(in: root))

        try Data(#"{"paused":true,"until_ms":2000}"#.utf8).write(to: pauseURL, options: .atomic)
        XCTAssertTrue(CaptureBoundary.paused(in: root, now: 1999))
        XCTAssertFalse(CaptureBoundary.paused(in: root, now: 2000))

        try Data(#"{"paused_until_ms":5000}"#.utf8).write(to: pauseURL, options: .atomic)
        XCTAssertTrue(CaptureBoundary.paused(in: root, now: 4999))
        XCTAssertFalse(CaptureBoundary.paused(in: root, now: 5000))

        // 3. Corrupt JSON -> fail closed.
        try Data("{".utf8).write(to: pauseURL, options: .atomic)
        XCTAssertTrue(CaptureBoundary.paused(in: root))
        try fm.removeItem(at: pauseURL)

        // 4. Symlink to valid unpaused file -> refused via O_NOFOLLOW (fail closed).
        let outside = try makeTempRoot(prefix: "wx-pause-outside")
        let unpausedTarget = outside.appendingPathComponent("unpaused.json")
        try Data(#"{"paused":false}"#.utf8).write(to: unpausedTarget, options: .atomic)
        try fm.createSymbolicLink(at: pauseURL, withDestinationURL: unpausedTarget)
        XCTAssertTrue(CaptureBoundary.paused(in: root), "symlinked privacy_pause.json must fail closed")
        try fm.removeItem(at: pauseURL)

        // 5. Dangling symlink -> refused via O_NOFOLLOW ELOOP (must NOT be mistaken for ENOENT).
        try fm.createSymbolicLink(at: pauseURL, withDestinationURL: outside.appendingPathComponent("missing.json"))
        XCTAssertTrue(CaptureBoundary.paused(in: root), "dangling symlink privacy_pause.json must fail closed")
        try fm.removeItem(at: pauseURL)

        // 6. Directory named privacy_pause.json -> refused via fstat S_ISREG.
        try fm.createDirectory(at: pauseURL, withIntermediateDirectories: true)
        XCTAssertTrue(CaptureBoundary.paused(in: root), "directory privacy_pause.json must fail closed")
        try fm.removeItem(at: pauseURL)

        // 7. FIFO (named pipe) with no writer -> must NOT block (O_NONBLOCK) and must fail closed (S_ISREG).
        XCTAssertEqual(Darwin.mkfifo(pauseURL.path, mode_t(0o600)), 0)
        let fifoStart = Date()
        let fifoPaused = CaptureBoundary.paused(in: root)
        let fifoElapsed = Date().timeIntervalSince(fifoStart)
        XCTAssertTrue(fifoPaused, "FIFO privacy_pause.json must fail closed")
        XCTAssertLessThan(fifoElapsed, 1.0, "FIFO read must return immediately via O_NONBLOCK")
        try fm.removeItem(at: pauseURL)

        // 8. Exact 64 KiB boundary succeeds; 64 KiB + 1 byte fails closed.
        let prefix = Data(#"{"paused":false"#.utf8)
        let suffix = Data("}".utf8)
        let exactPad = Data(repeating: 0x20, count: CaptureBoundary.maxPauseFileBytes - prefix.count - suffix.count)
        try (prefix + exactPad + suffix).write(to: pauseURL, options: .atomic)
        XCTAssertEqual((try fm.attributesOfItem(atPath: pauseURL.path)[.size] as? NSNumber)?.intValue, CaptureBoundary.maxPauseFileBytes)
        XCTAssertFalse(CaptureBoundary.paused(in: root), "exact maxPauseFileBytes valid JSON should be accepted")

        let overPad = Data(repeating: 0x20, count: CaptureBoundary.maxPauseFileBytes - prefix.count - suffix.count + 1)
        try (prefix + overPad + suffix).write(to: pauseURL, options: .atomic)
        XCTAssertEqual((try fm.attributesOfItem(atPath: pauseURL.path)[.size] as? NSNumber)?.intValue, CaptureBoundary.maxPauseFileBytes + 1)
        XCTAssertTrue(CaptureBoundary.paused(in: root), "oversized privacy_pause.json must fail closed")
    }

    // MARK: - P2-W2: DaemonHealthTracker 0o700 / 0o600 Atomic Write & Symlink Refusal

    func testDaemonHealthTrackerWrites0700DirAnd0600AtomicFileWithoutStrayTemps() throws {
        let fm = FileManager.default
        let root = try makeTempRoot(prefix: "wx-health-perms")
        let nestedDir = root.appendingPathComponent("plugin_state")
        let stateDir = nestedDir.appendingPathComponent("rawmemory-connector-wechat")
        let healthURL = stateDir.appendingPathComponent("daemon_health.json")

        let tracker = DaemonHealthTracker(healthURL: healthURL)
        _ = tracker.updatePermissions(screenCapture: true, accessibility: true, paused: false, notification: .attached, subscriptions: 1)
        tracker.flushSync()

        // Both newly created parent directories must be owner-only 0o700.
        let nestedMode = try posixMode(atPath: nestedDir.path)
        XCTAssertEqual(nestedMode & S_IFMT, S_IFDIR)
        XCTAssertEqual(nestedMode & 0o777, 0o700)

        let stateMode = try posixMode(atPath: stateDir.path)
        XCTAssertEqual(stateMode & S_IFMT, S_IFDIR)
        XCTAssertEqual(stateMode & 0o777, 0o700)

        // daemon_health.json must be a regular file with exact 0o600 mode and no stray temp files.
        let fileMode = try posixMode(atPath: healthURL.path)
        XCTAssertEqual(fileMode & S_IFMT, S_IFREG)
        XCTAssertEqual(fileMode & 0o777, 0o600)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: stateDir.path), ["daemon_health.json"])

        let firstJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: healthURL)) as? [String: Any])
        XCTAssertEqual(firstJSON["status"] as? String, "ok")
        XCTAssertEqual(firstJSON["notif_attached"] as? Bool, true)

        // Second atomic update overwrites cleanly, keeps 0o600, and leaves zero stray temp files.
        tracker.recordOcrTimeout()
        _ = tracker.updatePermissions(screenCapture: false, accessibility: true, paused: false)
        tracker.flushSync()

        let updatedMode = try posixMode(atPath: healthURL.path)
        XCTAssertEqual(updatedMode & S_IFMT, S_IFREG)
        XCTAssertEqual(updatedMode & 0o777, 0o600)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: stateDir.path), ["daemon_health.json"])

        let secondJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: healthURL)) as? [String: Any])
        XCTAssertEqual(secondJSON["status"] as? String, "degraded")
        XCTAssertEqual(secondJSON["ocr_timeouts"] as? Int, 1)

        // Pre-existing overly-permissive parent directory (0o755) is tightened to 0o700.
        let existingDir = root.appendingPathComponent("existing_state")
        try fm.createDirectory(at: existingDir, withIntermediateDirectories: true)
        XCTAssertEqual(Darwin.chmod(existingDir.path, mode_t(0o755)), 0)
        let existingHealth = existingDir.appendingPathComponent("daemon_health.json")
        let tracker2 = DaemonHealthTracker(healthURL: existingHealth)
        _ = tracker2.updatePermissions(screenCapture: true, accessibility: true, paused: false)
        tracker2.flushSync()
        XCTAssertEqual((try posixMode(atPath: existingDir.path)) & 0o777, 0o700)
        XCTAssertEqual((try posixMode(atPath: existingHealth.path)) & 0o777, 0o600)
    }

    func testDaemonHealthTrackerRefusesSymlinkedParentAncestorAndTarget() throws {
        let fm = FileManager.default
        let root = try makeTempRoot(prefix: "wx-health-sym")
        let outside = try makeTempRoot(prefix: "wx-health-outside")

        // 1. Symlinked immediate parent directory -> refused, outside dir remains untouched.
        let outsideParent = outside.appendingPathComponent("outside_state")
        try fm.createDirectory(at: outsideParent, withIntermediateDirectories: true)
        let linkedParent = root.appendingPathComponent("linked_state")
        try fm.createSymbolicLink(at: linkedParent, withDestinationURL: outsideParent)

        let linkedParentHealth = linkedParent.appendingPathComponent("daemon_health.json")
        XCTAssertFalse(DaemonHealthTracker.atomicWritePrivateJSON(Data("{}".utf8), to: linkedParentHealth))
        let trackerParent = DaemonHealthTracker(healthURL: linkedParentHealth)
        _ = trackerParent.updatePermissions(screenCapture: true, accessibility: true, paused: false)
        trackerParent.flushSync()
        XCTAssertTrue((try fm.contentsOfDirectory(atPath: outsideParent.path)).isEmpty)

        // 2. Missing subdirectory under a symlinked ancestor -> refused, nothing created outside.
        let nestedUnderSymlink = linkedParent.appendingPathComponent("nested/daemon_health.json")
        XCTAssertFalse(DaemonHealthTracker.atomicWritePrivateJSON(Data("{}".utf8), to: nestedUnderSymlink))
        XCTAssertTrue((try fm.contentsOfDirectory(atPath: outsideParent.path)).isEmpty)

        // 3. Symlinked target file pointing to outside sentinel -> refused, sentinel & symlink untouched.
        let realStateDir = root.appendingPathComponent("real_state")
        try fm.createDirectory(at: realStateDir, withIntermediateDirectories: true)
        let sentinel = outside.appendingPathComponent("sentinel.json")
        try Data("SENTINEL".utf8).write(to: sentinel, options: .atomic)
        let symlinkTarget = realStateDir.appendingPathComponent("daemon_health.json")
        try fm.createSymbolicLink(at: symlinkTarget, withDestinationURL: sentinel)

        XCTAssertFalse(DaemonHealthTracker.atomicWritePrivateJSON(Data(#"{"status":"ok"}"#.utf8), to: symlinkTarget))
        let trackerTarget = DaemonHealthTracker(healthURL: symlinkTarget)
        _ = trackerTarget.updatePermissions(screenCapture: true, accessibility: true, paused: false)
        trackerTarget.flushSync()

        XCTAssertEqual((try posixMode(atPath: symlinkTarget.path)) & S_IFMT, S_IFLNK)
        XCTAssertEqual(try String(contentsOf: sentinel, encoding: .utf8), "SENTINEL")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: realStateDir.path), ["daemon_health.json"])

        // 4. Dangling symlink target -> refused, symlink stays untouched and target is not created.
        try fm.removeItem(at: symlinkTarget)
        let nonexistentOutside = outside.appendingPathComponent("should_not_exist.json")
        try fm.createSymbolicLink(at: symlinkTarget, withDestinationURL: nonexistentOutside)
        XCTAssertFalse(DaemonHealthTracker.atomicWritePrivateJSON(Data(#"{"status":"ok"}"#.utf8), to: symlinkTarget))
        XCTAssertEqual((try posixMode(atPath: symlinkTarget.path)) & S_IFMT, S_IFLNK)
        XCTAssertFalse(fm.fileExists(atPath: nonexistentOutside.path))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: realStateDir.path), ["daemon_health.json"])

        // 5. Existing directory at target path -> refused cleanly, no stray temp files.
        try fm.removeItem(at: symlinkTarget)
        try fm.createDirectory(at: symlinkTarget, withIntermediateDirectories: true)
        XCTAssertFalse(DaemonHealthTracker.atomicWritePrivateJSON(Data(#"{"status":"ok"}"#.utf8), to: symlinkTarget))
        XCTAssertEqual((try posixMode(atPath: symlinkTarget.path)) & S_IFMT, S_IFDIR)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: realStateDir.path), ["daemon_health.json"])
    }
}
