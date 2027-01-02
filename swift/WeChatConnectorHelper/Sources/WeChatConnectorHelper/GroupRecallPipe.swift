import Darwin
import Foundation

struct RecallSearch: Encodable, Equatable, Sendable {
    var query = ""
    var room = ""
    var sender = ""
    var includeInferred = true
    var pending = false
    var offset = 0
    static let limit = 24

    // Mirror the private reader's input budget before starting a child.
    // Return only constant UI messages, never part of the owner's query.
    var validationError: String? {
        for value in [query, room, sender] {
            if value.unicodeScalars.count > 128 { return "请将每个搜索框的内容缩短到 128 个字符以内" }
            for scalar in value.unicodeScalars where scalar.value != 0x200D {
                switch scalar.properties.generalCategory {
                case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned:
                    return "搜索内容里有不可见的控制字符，请删去后重试"
                default: break
                }
            }
        }
        let terms = query.precomposedStringWithCompatibilityMapping
            .folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
            .split(whereSeparator: \.isWhitespace)
        return Set(terms).count > 12 ? "每次最多搜索 12 个不同的关键词" : nil
    }

    enum CodingKeys: String, CodingKey {
        case query, room, sender, pending, offset
        case includeInferred = "include_inferred"
    }
}

struct RecallPage: Decodable, Sendable {
    struct Summary: Decodable, Sendable {
        let confirmed, inferred, unknown: Int
        let links: String
        let limited: Bool
        let channels: [String: Int]
    }
    struct Message: Decodable, Sendable {
        enum State: String, Decodable { case confirmed, inferred, unknown }
        let at, end: Int64
        let actor, text, channel: String
        let state: State
        let truncated: Bool
        let routes: [String]
        let room, reason: String?
        let nearby, proof: [Message]?

        var valid: Bool {
            guard at > 0, end >= 0, !text.isEmpty, text.count <= 1200, actor.count <= 128 else { return false }
            return state == .unknown ? actor.isEmpty : !actor.isEmpty
        }
    }

    let status: String
    let items: [Message]
    let total: Int
    let summary: Summary

    static func parse(_ data: Data) -> RecallPage? {
        guard !data.isEmpty, data.count <= 512 * 1024,
              let page = try? JSONDecoder().decode(RecallPage.self, from: data),
              page.status == "ok", (0...8192).contains(page.total),
              page.items.count <= min(page.total, RecallSearch.limit),
              page.items.allSatisfy({ item in
                  guard item.valid, let room = item.room, !room.isEmpty, room.count <= 256,
                        let proof = item.proof, proof.count <= 4, let nearby = item.nearby, nearby.count <= 2
                  else { return false }
                  return (proof + nearby).allSatisfy { $0.valid && $0.proof == nil && $0.nearby == nil }
              }) else { return nil }
        return page
    }
}

/// Anonymous pipes only. Neither queries nor results enter arguments,
/// Workbench action output, disk caches or the helper's health state.
enum GroupRecallPipe {
    static func read(_ request: RecallSearch, root: URL, layout: LocalSupplement.Layout = .installed,
                     while permitted: () -> Bool) -> RecallPage? {
        guard request.validationError == nil, let data = try? JSONEncoder().encode(request), data.count <= 4096,
              let (python, args) = LocalSupplement.recallCommand(root: root, layout: layout),
              permitted() else { return nil }
        let child = Process(), input = Pipe(), output = Pipe()
        child.executableURL = python
        child.arguments = args
        child.currentDirectoryURL = root
        child.environment = ["HOME": FileManager.default.homeDirectoryForCurrentUser.path,
                             "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"]
        child.standardInput = input
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        let write = input.fileHandleForWriting, read = output.fileHandleForReading
        let done = DispatchSemaphore(value: 0)
        child.terminationHandler = { _ in done.signal() }
        defer {
            try? write.close()
            try? read.close()
            if child.isRunning { child.terminate() }
        }
        do {
            try child.run()
            guard fcntl(write.fileDescriptor, F_SETNOSIGPIPE, 1) != -1, permitted() else { return nil }
            try write.write(contentsOf: data)
            try write.close()
            var result = Data()
            let end = DispatchTime.now() + .seconds(25)
            var bytes = [UInt8](repeating: 0, count: 16 * 1024)
            var fd = pollfd(fd: read.fileDescriptor, events: Int16(POLLIN), revents: 0)
            // Drain while the interpreter writes. A full result page is
            // larger than a pipe buffer and cannot wait for process exit.
            while true {
                guard DispatchTime.now() < end, !Task.isCancelled, permitted() else { return nil }
                let ready = poll(&fd, 1, 150)
                if ready == 0 || (ready < 0 && errno == EINTR) { continue }
                guard ready > 0 else { return nil }
                let size = Darwin.read(fd.fd, &bytes, bytes.count)
                if size < 0 && errno == EINTR { continue }
                guard size >= 0, result.count + size <= 512 * 1024 else { return nil }
                if size == 0 { break }
                result.append(contentsOf: bytes.prefix(size))
            }
            guard done.wait(timeout: end) == .success, child.terminationReason == .exit,
                  child.terminationStatus == 0, permitted(), !Task.isCancelled else { return nil }
            return RecallPage.parse(result)
        } catch { return nil }
    }
}
