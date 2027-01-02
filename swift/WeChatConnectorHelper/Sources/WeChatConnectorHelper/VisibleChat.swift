import CoreGraphics
import Foundation

/// Keep pixels and geometry outside the RawEvent. Only event dictionaries are serialized.
struct VisibleChat {
    typealias Event = [String: Any]
    let name: String
    let sid: String
    let episode: String
    let isGroup: Bool
    let tier: String
    var messages: [Row]
    var batch: (String, [Event]) { (name, messages.map(\.event)) }

    // Keep the deployed daily receipt format, including the actor suffix.
    static func seed(sid: String, day: String, side: String, body: String, sender: String?) -> String {
        let suffix = sender.map { "|\($0)" } ?? ""
        return "wx_vis|\(sid)|\(day)|\(side)|\(EngineManager.normalizeMessageForDedup(body))\(suffix)"
    }

    static func fingerprint(_ seed: String, ordinal: Int) -> String {
        EngineManager.sha256Prefix(ordinal == 0 ? seed : "\(seed)|#\(ordinal)", length: 20)
    }

    struct Row {
        var event: Event
        let firstBox: CGRect
        let plain: Bool
        let avatar: NativeWeChatOCRSensor.PeerAvatar?
        // The first line locates a scroll. The entire occupied interval is
        // needed to distinguish a new message from a clipped line of an old one.
        var fullBox: CGRect? = nil
        var touchesBoundary = false
        var learningAvatar: NativeWeChatOCRSensor.PeerAvatar? = nil
        var labelIssue: String? = nil

        var context: Event {
            get { event["context"] as? Event ?? [:] }
            set { event["context"] = newValue }
        }
        var peer: Bool { context["bubble_side"] as? String == "peer" }
        var actor: String { event["actor"] as? String ?? "peer" }
        var recalled: Bool { context["recalled"] as? Bool == true }
        var body: String { (event["content"] as? Event)?["text"] as? String ?? "" }
        var sourceID: String { (event["provenance"] as? Event)?["source_id"] as? String ?? "" }

        mutating func keepLocal() {
            guard var privacy = event["privacy"] as? Event,
                  privacy["tier"] as? String != "redacted" else { return }
            privacy["tier"] = "local_only"
            privacy["locked"] = true
            var tags = privacy["pii_tags"] as? [String] ?? []
            if !tags.contains("unlisted_im_chat") { tags.append("unlisted_im_chat") }
            privacy["pii_tags"] = tags
            event["privacy"] = privacy
        }
    }

    mutating func protectUnresolved() {
        guard isGroup else { return }
        for i in messages.indices where messages[i].peer && messages[i].actor == "peer" && !messages[i].recalled {
            messages[i].keepLocal()
            messages[i].context["sender_evidence"] = "unknown"
        }
    }
}
