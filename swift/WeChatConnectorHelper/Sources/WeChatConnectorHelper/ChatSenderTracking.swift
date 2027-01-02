import Foundation

/// The identity assigned on the very first acknowledged observation of a
/// bubble. Neither text nor its bitmap is part of this in-memory receipt.
struct ChatReceipt {
    let source: String
    let locator: String
    let observed: Int64
    let ordinal: Int
    let episode: String
    let sequence: Int
    let previous: String?
    let bodyHash: String
    let unresolved: Bool

    init(_ row: VisibleChat.Row) {
        source = row.sourceID
        locator = (row.event["provenance"] as? VisibleChat.Event)?["locator"] as? String ?? ""
        observed = row.event["t_start"] as? Int64 ?? 0
        ordinal = row.context["visible_occurrence"] as? Int ?? 0
        episode = row.event["episode_id"] as? String ?? ""
        sequence = row.context["message_seq"] as? Int ?? 0
        previous = row.context["previous_source_id"] as? String
        bodyHash = EngineManager.sha256Prefix(row.body, length: 32)
        unresolved = row.actor == "peer"
    }
}

extension ChatHistory {
    /// With two directly read titles and an independent selection/caption
    /// witness, a single unique bubble can stay attached to its own receipt.
    /// This path is never available to bridge a missing title.
    private func senderPairs(_ next: Page) -> [Int: Int]? {
        if let pairs = bridge(next, forSender: true) { return pairs }
        guard gap == nil, scope.window.canBridge,
              page.allRowsCompleteAndPlain, next.allRowsCompleteAndPlain,
              page.anchors.count == next.anchors.count,
              let index = page.anchors.firstIndex(where: \.distinctive) else { return nil }

        // A short adjacent reply should not break the single-bubble proof.
        // Every other bubble must be present, unique, in order and unchanged.
        // Never use this fallback to assign a name to a short reply.
        if page.anchors.count > 1 {
            let pairs = page.alignedBubbles(next)
            guard pairs.count == page.anchors.count else { return nil }
            for i in page.anchors.indices where i != index {
                let old = page.anchors[i], new = next.anchors[i]
                guard pairs[i] == i, !old.distinctive, !new.distinctive,
                      old.original.bodyHash == new.original.bodyHash, old.avatar == new.avatar,
                      old.match.actor == new.match.actor else { return nil }
            }
        }
        let a = page.anchors[index], b = next.anchors[index]
        guard b.distinctive, a.match.side == "peer", a.match.key == b.match.key,
              a.match.actor == nil || b.match.actor == nil || a.match.actor == b.match.actor,
              a.avatar != nil, a.avatar == b.avatar else { return nil }
        let old = a.match.box, new = b.match.box
        // Vision's trailing edge can shift by a few pixels after scrolling.
        // Allow that extra jitter only for a fully aligned multi-row frame.
        let endTolerance: CGFloat = page.anchors.count == 1 ? 0.004 : 0.006
        guard abs(old.minX - new.minX) <= 0.004, abs(old.maxX - new.maxX) <= endTolerance,
              abs(old.height - new.height) <= 0.006,
              abs(old.midY - new.midY) <= min(0.045, 1.5 * min(old.height, new.height)) else { return nil }
        return [index: index]
    }

    /// An avatar is a veto or corroboration, never a directory of people. A
    /// label is usable only for the same unique bubble in an aligned scroll.
    func reconcileSenders(in chat: inout VisibleChat, next: inout Page) {
        guard let pairs = senderPairs(next) else { return }
        let observations = page.anchors + (gap?.frames.flatMap { $0.page.anchors } ?? []) + next.anchors
        var aliases = [String: String]()
        for (i, j) in pairs {
            let before = page.anchors[i], after = next.anchors[j]
            let receipt = before.original
            let idx = after.index
            guard before.match.side == "peer", receipt.bodyHash == after.original.bodyHash,
                  let avatar = before.avatar, avatar == after.avatar else { continue }
            // Another unreadable frame must not move the first receipt forward.
            if before.match.actor == nil, after.match.actor == nil,
               receipt.source == after.original.source {
                next.anchors[j].original = receipt
                continue
            }
            guard let actor = after.match.actor ?? before.match.actor,
                  WeChatText.incomingActor(actor) != "peer",
                  !observations.contains(where: { $0.avatar == avatar && $0.match.actor.map { $0 != actor } == true })
            else { continue }
            // A peer without a name can never overwrite a real name, and a
            // late label must not manufacture a second event with a new ID.
            if after.match.actor == nil || receipt.unresolved {
                aliases[chat.messages[idx].sourceID] = receipt.source
                chat.messages[idx].restoreIdentity(receipt, actor: actor, room: chat.name, sid: chat.sid,
                                                  newlyRead: before.match.actor == nil)
                next.anchors[j].match = .init(key: after.match.key, side: "peer", box: after.match.box, actor: actor)
            }
            next.anchors[j].original = receipt
        }
        guard !aliases.isEmpty else { return }
        for i in chat.messages.indices {
            if let old = chat.messages[i].context["previous_source_id"] as? String, let id = aliases[old] {
                chat.messages[i].context["previous_source_id"] = id
            }
        }
    }
}

private extension VisibleChat.Row {
    mutating func restoreIdentity(_ receipt: ChatReceipt, actor: String, room: String, sid: String, newlyRead: Bool) {
        guard var content = event["content"] as? VisibleChat.Event,
              var provenance = event["provenance"] as? [String: String] else { return }
        let title = "\(room) · \(actor)"
        content["title"] = title
        var ctx = context
        ctx["sender_evidence"] = newlyRead ? "later_label" : "continuous_bubble"
        if newlyRead { ctx["sender_observation_id"] = sourceID }
        ctx["previous_source_id"] = receipt.previous
        ctx["visible_occurrence"] = receipt.ordinal
        ctx["message_seq"] = receipt.sequence
        context = ctx
        event["content"] = content
        event["actor"] = actor
        event["episode_id"] = receipt.episode
        event["t_start"] = receipt.observed
        event["t_end"] = receipt.observed
        provenance["source_id"] = receipt.source
        provenance["locator"] = receipt.locator
        provenance["content_hash"] = EngineManager.computeContentHash(
            title: title, text: body, extra: ["sid": sid, "actor": actor, "recalled": "0"])
        event["provenance"] = provenance
        keepLocal()
    }
}
