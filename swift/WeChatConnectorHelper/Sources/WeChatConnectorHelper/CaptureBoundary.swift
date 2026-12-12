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
