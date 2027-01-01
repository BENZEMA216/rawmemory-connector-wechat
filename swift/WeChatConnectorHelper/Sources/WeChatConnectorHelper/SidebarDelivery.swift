import CoreGraphics
import CryptoKit
import Foundation

/// Keep the sidebar out of the active conversation's frame digest and sender
/// tracking. Even a failed sidebar read must not interrupt a successful chat.
final class SidebarDelivery: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var running = false
    private var earliest: TimeInterval = 0
    private var last: Frame?

    private struct Frame: Equatable {
        let window: UInt32
        let control: ChatControlStamp
        let image: SHA256.Digest
    }

    func suspend() {
        lock.withLock { generation &+= 1; last = nil; earliest = 0 }
    }

    static func eligible(bundle: String?, surface: NativeWeChatOCRSensor.CapturedWindowSurface,
                         title: String, policy: ChatAmbientPolicy) -> Bool {
        policy.allowSidebar && bundle == "com.tencent.xinWeChat" &&
            surface == .chat && NativeWeChatOCRSensor.genericWindowTitle(title)
    }

    static func pack(_ readings: [SidebarReading], observed: Int64, policy: ChatAmbientPolicy,
                     known: [(sid: String, name: String)]) -> Data? {
        guard policy.allowSidebar, readings.count <= 40 else { return nil }
        let labels = Dictionary(grouping: readings) { ChatAmbientPolicy.canonicalSessionKey(for: $0.title) }
        let payload = readings.compactMap { row -> [String: Any]? in
            guard labels[ChatAmbientPolicy.canonicalSessionKey(for: row.title)]?.count == 1,
                  let target = policy.resolveSession(for: row.title, knownSessions: known),
                  policy.isTitleAllowedForOCR(row.title, sid: target.sid),
                  !NativeWeChatOCRSensor.isExplicitFavoritesHeader(row.title),
                  !NativeWeChatOCRSensor.isExplicitArticleHeader(row.title),
                  !row.title.contains("…"), !row.title.contains("..."), !row.title.contains("⋯"),
                  !row.summary.isEmpty, !row.timeLabel.isEmpty else { return nil }
            // Do not transmit a guessed sender or retain an avatar or a message ID.
            var item: [String: Any] = [
                "title": row.title, "summary": row.summary, "truncated": row.truncated,
                "timeLabel": row.timeLabel,
            ]
            if let n = row.unread { item["unread"] = n }
            return item
        }
        guard !payload.isEmpty,
              let bytes = try? JSONSerialization.data(withJSONObject: ["observed": observed, "rows": payload]),
              bytes.count <= 16_384 else { return nil }
        return bytes
    }

    private static func fingerprint(_ image: CGImage, pane: Double) -> SHA256.Digest? {
        guard pane.isFinite, (0.05...0.80).contains(pane), image.width <= 16384,
              (400...8192).contains(image.height) else { return nil }
        let width = Int((Double(image.width) * pane).rounded())
        guard (380...2048).contains(width),
              let tile = image.cropping(to: CGRect(x: 0, y: 0, width: width, height: image.height)),
              let raw = NativeWeChatOCRSensor.RGBABuffer(cgImage: tile) else { return nil }
        var hash = SHA256()
        raw.bytes.withUnsafeBytes { hash.update(bufferPointer: $0) }
        return hash.finalize()
    }

    func offer(_ image: CGImage, paneLeft: Double, window: UInt32, policy: ChatAmbientPolicy,
               controls: ChatControlStamp, observed: Int64, engine: EngineManager,
               permitted: @escaping () -> Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        let ticket = lock.withLock { () -> UInt64? in
            guard !running, now >= earliest else { return nil }
            running = true
            earliest = now + 2.5
            return generation
        }
        guard let ticket else { return }
        DispatchQueue.global(qos: .utility).async { [self] in
            func valid() -> Bool { lock.withLock { ticket == generation } && permitted() }
            defer { lock.withLock { running = false } }
            guard valid(), let hash = Self.fingerprint(image, pane: paneLeft) else { return }
            let frame = Frame(window: window, control: controls, image: hash)
            guard lock.withLock({ frame != last }) else { return }
            let result: SupplementResult
            do {
                let rows = try NativeWeChatOCRSensor.sidebarReadings(in: image, paneLeft: paneLeft)
                guard valid() else { return }
                if let input = Self.pack(rows, observed: observed, policy: policy, known: engine.snapshotKnownSessions()) {
                    result = LocalSupplement.perform(.sidebar, root: engine.dataDir, input: input, permitted: valid)
                } else {
                    result = SupplementResult(status: "ok", created: 0, skipped: rows.count)
                }
            } catch {
                result = .unavailable
            }
            guard valid() else { return }
            lock.withLock {
                if ticket != generation { return }
                if result.ok { last = frame }
                else { earliest = ProcessInfo.processInfo.systemUptime + 15 }
            }
            engine.health?.recordSupplement(.sidebar, result)
        }
    }
}
