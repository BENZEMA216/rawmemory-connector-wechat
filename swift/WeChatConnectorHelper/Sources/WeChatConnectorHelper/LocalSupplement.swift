import Darwin
import Foundation

/// Only counters and a known status can leave the local child. In particular
/// never reflect an exception, path, argument, or notification text in health.
struct SupplementResult {
    let status: String
    let created: Int
    let skipped: Int
    var ok: Bool { status == "ok" || status == "unchanged" }
    static let unavailable = SupplementResult(status: "unavailable", created: 0, skipped: 0)

    static func decode(_ data: Data) -> Self? {
        guard data.count <= 8192,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let state = obj["status"] as? String
        guard let state, ["ok", "disabled", "paused", "busy", "blocked", "unavailable",
                          "permission_required", "partial", "degraded", "unchanged", "config_invalid",
                          "source_unavailable", "hub_unavailable", "access_denied", "error",
                          "concurrent_change"].contains(state) else { return nil }
        func count(_ field: String) -> Int? {
            guard let value = obj[field] else { return 0 }
            guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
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

    static func personalMode(_ root: URL) -> Bool {
        struct Mode: Decodable { let version: Int; let enabled: Bool }
        guard case .loaded(let data) = CaptureBoundary.readSmallFile(at: root.appendingPathComponent("personal_mode.json")),
              data.count <= 4096, let m = try? JSONDecoder().decode(Mode.self, from: data) else { return false }
        return m.version == 1 && m.enabled
    }

    static func command(_ job: Job, root: URL) -> (URL, [String])? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let hub = home.appendingPathComponent(".local/share/context-hub-v2")
        let plugin = hub.appendingPathComponent("plugins/rawmemory-connector-wechat")
        let helper = plugin.appendingPathComponent("bin/wechat-connector-helper")
        let python = hub.appendingPathComponent("runtime/bin/python")
        let script = plugin.appendingPathComponent("maintenance/" + job.script)
        guard root.standardizedFileURL.path == hub.path, root.resolvingSymlinksInPath().path == hub.path,
              Bundle.main.executableURL?.standardizedFileURL.path == helper.path else { return nil }
        for file in [helper, script, python.deletingLastPathComponent(), python.resolvingSymlinksInPath()] {
            var info = stat()
            guard file.resolvingSymlinksInPath().path == file.path, lstat(file.path, &info) == 0,
                  info.st_uid == getuid() || info.st_uid == 0, (info.st_mode & 0o022) == 0,
                  (info.st_mode & S_IFMT) == (file == python.deletingLastPathComponent() ? S_IFDIR : S_IFREG)
            else { return nil }
        }
        let options = job == .archive ? ["--apply"] : (job == .sidebar ? ["--capture"] : [])
        return (python, ["-IB", script.path, "--data-dir", hub.path] + options)
    }

    /// Run off the UI and capture threads. Sidebar data travels over an anonymous
    /// pipe. No command line, environment, temporary file or log contains it.
    static func perform(_ job: Job, root: URL, input: Data? = nil, permitted: () -> Bool) -> SupplementResult {
        guard (job == .sidebar) == (input != nil), (input?.count ?? 0) <= 16_384,
              let (python, argv) = command(job, root: root), permitted() else { return .unavailable }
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
            guard let result = SupplementResult.decode(data), !result.ok || child.terminationStatus == 0 else {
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

    mutating func finished(at now: TimeInterval, succeeded: Bool, created: Int) {
        running = false
        earliest = now + (succeeded ? 30 : 120)
        next = now + (succeeded && created >= 32 ? 50 : 300)
    }
}

/// Hook into the existing lifecycle heartbeat. The generation cancels a
/// pending child even if a lock and unlock occur between two timer ticks.
final class CatchupDriver: @unchecked Sendable {
    private let lock = NSLock()
    private var schedule = CatchupSchedule()
    private var generation: UInt64 = 0

    func suspend() {
        lock.withLock { generation &+= 1; schedule.suspend() }
    }

    func refresh(root: URL, health: DaemonHealthTracker) {
        let snapshot = health.snapshot()
        let policy = ChatAmbientPolicy.load(from: root, migrateLegacy: false)
        guard !snapshot.paused, policy.allowCatchup, LocalSupplement.personalMode(root),
              let controls = ChatControlStamp(in: root) else { suspend(); return }
        let ticket: UInt64? = lock.withLock {
            schedule.claim(at: ProcessInfo.processInfo.systemUptime, enabled: true,
                           attached: snapshot.notifAttached) ? generation : nil
        }
        guard let ticket else { return }
        DispatchQueue.global(qos: .utility).async { [self] in
            let result = LocalSupplement.perform(.catchup, root: root) {
                lock.withLock { generation == ticket } && CaptureBoundary.sessionAvailable() &&
                    !CaptureBoundary.paused(in: root) && LocalSupplement.personalMode(root) &&
                    ChatControlStamp(in: root) == controls
            }
            health.recordSupplement(.catchup, result)
            lock.withLock {
                schedule.finished(at: ProcessInfo.processInfo.systemUptime, succeeded: result.ok, created: result.created)
            }
        }
    }
}
