import Darwin
import Foundation

/// Only counters and a known status can leave the local child. In particular
/// never reflect an exception, path, argument, or notification text in health.
struct SupplementResult {
    let status: String
    let created: Int
    let skipped: Int
    var ok: Bool { status == "ok" || status == "unchanged" }
    /// Non-error non-write statuses (`busy`, `disabled`, `paused`) stay `ok == false`
    /// so delivery caches never treat them as written, without counting as failures.
    var failed: Bool { !ok && !["busy", "disabled", "paused"].contains(status) }
    var retryable: Bool { status == "busy" }
    static let unavailable = SupplementResult(status: "unavailable", created: 0, skipped: 0)

    static func decode(_ data: Data) -> Self? {
        guard data.count <= 8192,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let state = obj["status"] as? String
        guard let state, ["ok", "disabled", "paused", "busy", "blocked", "unavailable",
                          "permission_required", "partial", "degraded", "unchanged", "config_invalid",
                          "source_missing", "source_unavailable", "hub_unavailable", "access_denied",
                          "error", "concurrent_change"].contains(state) else { return nil }
        func count(_ field: String) -> Int? {
            guard let value = obj[field] else { return 0 }
            guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                  !CFNumberIsFloatType(n),
                  let i = value as? Int, (0...10_000_000).contains(i) else { return nil }
            return i
        }
        guard let created = count("created"), let skipped = count("skipped") else { return nil }
        return Self(status: state, created: created, skipped: skipped)
    }
}

/// These operations require the owner's installed Hub runtime. Never execute
/// anything selected by a configuration file, the data-dir argument, or PATH.
enum LocalSupplement {
    private static let pluginID = "rawmemory-connector-wechat"

    enum Job: String {
        case catchup, sidebar, archive
        var script: String {
            switch self {
            case .catchup: return "notification_catchup.py"
            case .sidebar: return "sidebar_previews.py"
            case .archive: return "local_archive.py"
            }
        }
    }

    struct Layout {
        let hub: URL
        let helper: URL
        let python: URL
        let scriptsDir: URL
        let executable: URL?

        static var installed: Layout {
            let home = FileManager.default.homeDirectoryForCurrentUser
            let hub = home.appendingPathComponent(".local/share/context-hub-v2")
            let plugin = hub.appendingPathComponent("plugins/rawmemory-connector-wechat")
            return Layout(
                hub: hub,
                helper: plugin.appendingPathComponent("bin/wechat-connector-helper"),
                python: hub.appendingPathComponent("runtime/bin/python"),
                scriptsDir: plugin.appendingPathComponent("maintenance"),
                executable: Bundle.main.executableURL
            )
        }
    }

    static func personalMode(_ root: URL) -> Bool {
        let path = root.appendingPathComponent("personal_mode.json")
        var info = stat()
        guard lstat(path.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
              info.st_uid == getuid(),
              case .loaded(let data) = CaptureBoundary.readSmallFile(at: path),
              data.count <= 4096,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(obj.keys) == ["version", "enabled"],
              let version = obj["version"] as? NSNumber,
              CFGetTypeID(version) != CFBooleanGetTypeID(), !CFNumberIsFloatType(version),
              version.intValue == 1,
              let enabled = obj["enabled"] as? NSNumber,
              CFGetTypeID(enabled) == CFBooleanGetTypeID()
        else { return false }
        return enabled.boolValue
    }

    static func pluginApproved(_ root: URL) -> Bool {
        let pluginsDir = root.appendingPathComponent("plugins")
        var dirInfo = stat(), stateInfo = stat()
        guard lstat(pluginsDir.path, &dirInfo) == 0,
              (dirInfo.st_mode & S_IFMT) == S_IFDIR,
              dirInfo.st_uid == getuid() else { return false }
        let stateURL = pluginsDir.appendingPathComponent("plugins_state.json")
        guard lstat(stateURL.path, &stateInfo) == 0,
              (stateInfo.st_mode & S_IFMT) == S_IFREG, stateInfo.st_nlink == 1,
              stateInfo.st_uid == getuid(),
              case .loaded(let data) = CaptureBoundary.readSmallFile(at: stateURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        func dict(_ key: String) -> [String: Any]? {
            guard let raw = obj[key] else { return [:] }
            return raw as? [String: Any]
        }
        guard let enabled = dict("enabled"),
              let desired = dict("daemon_desired"),
              let overrides = dict("privacy_overrides") else { return false }
        guard let flag = enabled[pluginID] as? NSNumber,
              CFGetTypeID(flag) == CFBooleanGetTypeID(), flag.boolValue else { return false }
        if let want = desired[pluginID], !(want is NSNull) {
            guard let flag = want as? NSNumber,
                  CFGetTypeID(flag) == CFBooleanGetTypeID(), flag.boolValue else { return false }
        }
        if let tier = overrides[pluginID], !(tier is NSNull) {
            guard let value = tier as? String, ["shareable", "local_only"].contains(value) else { return false }
        }
        return true
    }

    static func canonicalApproved(in root: URL) -> Bool {
        guard !CaptureBoundary.paused(in: root),
              personalMode(root),
              pluginApproved(root) else { return false }
        let canonical = ChatAmbientPolicy.canonicalConfigURL(in: root)
        var dirInfo = stat(), fileInfo = stat()
        guard lstat(canonical.deletingLastPathComponent().path, &dirInfo) == 0,
              (dirInfo.st_mode & S_IFMT) == S_IFDIR,
              dirInfo.st_uid == getuid(),
              lstat(canonical.path, &fileInfo) == 0,
              (fileInfo.st_mode & S_IFMT) == S_IFREG, fileInfo.st_nlink == 1,
              fileInfo.st_uid == getuid() else { return false }
        return true
    }

    static func catchupApproved(in root: URL) -> Bool {
        canonicalApproved(in: root) && ChatAmbientPolicy.load(from: root, migrateLegacy: false).allowCatchup
    }

    static func command(_ job: Job, root: URL) -> (URL, [String])? {
        command(job, root: root, layout: .installed)
    }

    static func command(_ job: Job, root: URL, layout: Layout) -> (URL, [String])? {
        let options = job == .archive ? ["--apply"] : (job == .sidebar ? ["--capture"] : [])
        return command(script: job.script, options: options, root: root, layout: layout)
    }

    static func recallCommand(root: URL, layout: Layout = .installed) -> (URL, [String])? {
        command(script: "group_recall.py", options: ["--owner-pipe"], root: root, layout: layout)
    }

    private static func command(script name: String, options: [String], root: URL, layout: Layout) -> (URL, [String])? {
        let hub = layout.hub.standardizedFileURL
        let helper = layout.helper.standardizedFileURL
        let python = layout.python.standardizedFileURL
        let script = layout.scriptsDir.appendingPathComponent(name).standardizedFileURL
        var hubInfo = stat()
        guard root.standardizedFileURL.path == hub.path,
              root.resolvingSymlinksInPath().path == hub.path,
              lstat(hub.path, &hubInfo) == 0,
              (hubInfo.st_mode & S_IFMT) == S_IFDIR,
              hubInfo.st_uid == getuid(),
              layout.executable?.standardizedFileURL.path == helper.path else { return nil }
        for file in [helper, script, python.deletingLastPathComponent(), python.resolvingSymlinksInPath()] {
            var info = stat()
            guard file.resolvingSymlinksInPath().path == file.path, lstat(file.path, &info) == 0,
                  info.st_uid == getuid() || info.st_uid == 0, (info.st_mode & 0o022) == 0,
                  (info.st_mode & S_IFMT) == (file == python.deletingLastPathComponent() ? S_IFDIR : S_IFREG)
            else { return nil }
        }
        return (python, ["-IB", script.path, "--data-dir", hub.path] + options)
    }

    /// Run off the UI and capture threads. Sidebar data travels over an anonymous
    /// pipe. No command line, environment, temporary file or log contains it.
    static func perform(_ job: Job, root: URL, input: Data? = nil, permitted: () -> Bool) -> SupplementResult {
        perform(job, root: root, input: input, layout: .installed, permitted: permitted)
    }

    static func perform(_ job: Job, root: URL, input: Data? = nil, layout: Layout, permitted: () -> Bool) -> SupplementResult {
        guard (job == .sidebar) == (input != nil), (input?.count ?? 0) <= 16_384,
              let (python, argv) = command(job, root: root, layout: layout), permitted() else { return .unavailable }
        let child = Process()
        child.executableURL = python
        child.arguments = argv
        child.currentDirectoryURL = root
        child.environment = ["HOME": FileManager.default.homeDirectoryForCurrentUser.path,
                             "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"]
        let inbox = Pipe(), output = Pipe()
        if input == nil { child.standardInput = FileHandle.nullDevice }
        else { child.standardInput = inbox }
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        child.terminationHandler = { _ in done.signal() }
        do {
            try child.run()
            if let input {
                let handle = inbox.fileHandleForWriting
                defer { try? handle.close() }
                guard fcntl(handle.fileDescriptor, F_SETNOSIGPIPE, 1) != -1, permitted() else {
                    if child.isRunning { child.terminate() }
                    return .unavailable
                }
                try handle.write(contentsOf: input)
            }
            let deadline = DispatchTime.now() + .seconds(job == .archive ? 240 : 60)
            while done.wait(timeout: .now() + .milliseconds(250)) == .timedOut {
                if DispatchTime.now() >= deadline || !permitted() {
                    if child.isRunning { child.terminate() }
                    return .unavailable
                }
            }
            let data = try output.fileHandleForReading.read(upToCount: 8193) ?? Data()
            guard let result = SupplementResult.decode(data),
                  (result.failed && result.status != "degraded") || child.terminationStatus == 0 else {
                return .unavailable
            }
            return result
        } catch {
            if child.isRunning { child.terminate() }
            return .unavailable
        }
    }
}

struct CatchupSchedule {
    private var pending = true
    private var previousAttachment = false
    private var running = false
    private var next: TimeInterval = 0
    private var earliest: TimeInterval = 0

    mutating func suspend() {
        pending = true
        previousAttachment = false
    }

    mutating func claim(at now: TimeInterval, enabled: Bool, attached: Bool) -> Bool {
        guard enabled else { suspend(); return false }
        if attached && !previousAttachment { pending = true }
        previousAttachment = attached
        guard !running, now >= earliest, pending || now >= next else { return false }
        pending = false
        running = true
        return true
    }

    mutating func finished(at now: TimeInterval, succeeded: Bool, created: Int, retry: Bool = false) {
        running = false
        earliest = now + (succeeded || retry ? 30 : 120)
        next = now + ((succeeded && created >= 32) || retry ? 50 : 300)
    }
}

/// Hook into the existing lifecycle heartbeat. The generation cancels a
/// pending child even if a lock and unlock occur between two timer ticks.
final class CatchupDriver: @unchecked Sendable {
    private let lock = NSLock()
    private var schedule = CatchupSchedule()
    private var generation: UInt64 = 0
    private let layout: LocalSupplement.Layout
    private let sessionAvailable: () -> Bool

    init(
        layout: LocalSupplement.Layout = .installed,
        sessionAvailable: @escaping () -> Bool = CaptureBoundary.sessionAvailable
    ) {
        self.layout = layout
        self.sessionAvailable = sessionAvailable
    }

    func suspend() {
        lock.withLock { generation &+= 1; schedule.suspend() }
    }

    func refresh(root: URL, health: DaemonHealthTracker) {
        let snapshot = health.snapshot()
        guard !snapshot.paused, sessionAvailable(), LocalSupplement.catchupApproved(in: root),
              let controls = ChatControlStamp(in: root) else { suspend(); return }
        let ticket: UInt64? = lock.withLock {
            schedule.claim(at: ProcessInfo.processInfo.systemUptime, enabled: true,
                           attached: snapshot.notifAttached) ? generation : nil
        }
        guard let ticket else { return }
        DispatchQueue.global(qos: .utility).async { [self] in
            let result = LocalSupplement.perform(.catchup, root: root, layout: layout) {
                lock.withLock { generation == ticket } && sessionAvailable() &&
                    LocalSupplement.catchupApproved(in: root) &&
                    ChatControlStamp(in: root) == controls
            }
            // A lock, suspension or consent change can cancel the child after
            // launch. Preserve any confirmed count, without reporting a fault
            // or forcing the long error backoff after the owner resumes.
            let allowed = sessionAvailable() && LocalSupplement.catchupApproved(in: root)
                && ChatControlStamp(in: root) == controls
            let report = lock.withLock { () -> SupplementResult in
                let cancelled = generation != ticket || !allowed
                if cancelled { schedule.suspend() }
                schedule.finished(at: ProcessInfo.processInfo.systemUptime, succeeded: result.ok,
                                  created: result.created, retry: result.retryable || cancelled)
                return cancelled && result.status == "unavailable"
                    ? SupplementResult(status: "paused", created: result.created, skipped: result.skipped)
                    : result
            }
            health.recordSupplement(.catchup, report)
        }
    }
}
