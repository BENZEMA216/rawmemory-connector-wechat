import Foundation

/// A frame has two destinations. Only the event dictionaries go to the Hub.
/// Keep the image-derived, optional evidence on the local side of the ACK.
struct CaptureCommit {
    let learning: GroupLearning?
    private let install: () -> Void
    init(learning: GroupLearning? = nil, _ install: @escaping () -> Void) {
        self.learning = learning
        self.install = install
    }
    func callAsFunction() { install() }
}

struct GroupLearning {
    typealias Event = VisibleChat.Event
    struct Sample {
        let source: String
        let observed: Int64
        let avatar: NativeWeChatOCRSensor.PeerAvatar
    }

    let scope: ChatControlStamp
    let room: String
    let samples: [Sample]

    init?(_ chat: VisibleChat, history: ChatHistory?, root: URL) {
        guard let history, !history.scope.pixelTitle,
              chat.isGroup, history.scope.policy.allowsGroupRecall(id: chat.sid, title: chat.name),
              chat.sid == history.scope.sid, chat.name == history.scope.name,
              chat.messages.count <= 64, chat.tier != "redacted",
              let current = GroupConsent.stamp(root),
              GroupConsent.approved(root, room: (chat.sid, chat.name)),
              current == GroupConsent.stamp(root),
              history.scope.controls == ChatControlStamp(in: root) else { return nil }
        scope = current
        room = chat.sid
        samples = chat.messages.compactMap { row in
            guard row.peer, row.plain, !row.touchesBoundary, !row.recalled,
                  let avatar = row.learningAvatar,
                  row.context["title_evidence"] == nil,
                  row.context["session_id"] as? String == chat.sid,
                  row.context["is_group"] as? Bool == true,
                  row.context["sender_evidence"] == nil || row.context["sender_evidence"] as? String == "unknown",
                  row.labelIssue != "blocked",
                  let time = row.event["t_start"] as? Int64, time > 0,
                  let tier = (row.event["privacy"] as? Event)?["tier"] as? String,
                  tier == "local_only" || tier == "shareable" else { return nil }
            return Sample(source: row.sourceID, observed: time, avatar: avatar)
        }
        if samples.isEmpty { return nil }
    }

    static func approved(_ root: URL) -> Bool {
        GroupConsent.approved(root)
    }

    /// The aggregate Hub reply is not a per-row receipt. Never learn from
    /// existing rows, ambiguous mixed replies, or rows removed by dedup.
    func accepted(_ events: [Event], created: Int, now: Int64) -> [SenderLinks.Item] {
        guard created == events.count, created > 0 else { return [] }
        return samples.compactMap { sample in
            guard sample.observed <= now, events.contains(where: { event in
                (event["provenance"] as? Event)?["source_id"] as? String == sample.source &&
                event["t_start"] as? Int64 == sample.observed
            }) else { return nil }
            return SenderLinks.Item(room: room, source: sample.source, observed: sample.observed, avatar: sample.avatar)
        }
    }

    func record(_ events: [Event], created: Int, in root: URL, health: DaemonHealthTracker?,
                while permitted: () -> Bool) {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let batch = accepted(events, created: created, now: now)
        guard !batch.isEmpty else { return }
        func live() -> Bool {
            !Task.isCancelled && permitted() && Self.approved(root) && scope == GroupConsent.stamp(root)
        }
        guard live() else { return }
        let state = root.appendingPathComponent("plugin_state/rawmemory-connector-wechat")
        let saved = SenderLinks(stateDir: state).record(batch, now: now, while: live)
        health?.recordLearning(count: batch.count, saved: saved)
    }
}
