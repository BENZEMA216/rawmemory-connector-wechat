import Foundation

/// Accessed only inside EngineManager's serialized delivery. The Hub accepts
/// revisions by source ID, but the original OCR ID includes the sender. A
/// later direct label may revise only a row this process just created.
struct SenderRevisions {
    typealias Event = [String: Any]

    private struct Receipt: Equatable {
        let id, episode, digest, locator: String
        let observed: Int64

        init?(_ event: Event) {
            guard let ctx = event["context"] as? Event, let privacy = event["privacy"] as? Event,
                  ctx["is_group"] as? Bool == true, ctx["bubble_side"] as? String == "peer",
                  ctx["recalled"] as? Bool == false, let sid = ctx["session_id"] as? String,
                  privacy["tier"] as? String == "local_only", privacy["locked"] as? Bool == true,
                  let time = event["t_start"] as? Int64, time == event["t_end"] as? Int64,
                  let ep = event["episode_id"] as? String, !ep.isEmpty,
                  let text = (event["content"] as? Event)?["text"] as? String, !text.isEmpty,
                  let prov = event["provenance"] as? Event, prov["connector"] as? String == "wechat-vision-ocr",
                  let src = prov["source_id"] as? String, src.hasPrefix("wechat:\(sid):ocr:"),
                  let location = prov["locator"] as? String else { return nil }
            id = src
            locator = location
            observed = time
            episode = ep
            digest = EngineManager.sha256Prefix(text, length: 32)
        }
    }

    /// Keys are digests of daily source IDs. A pending entry holds a digest
    /// of control file metadata. An empty value retires a corrected pair.
    /// The file can veto a replay after restart, never authorize an edit.
    private struct Ledger: Codable, Equatable {
        let day: Int
        var marks: [String: String] = [:]
    }

    struct Plan {
        var ordinary: [Event] = []
        var changes: [Event] = []
        var unavailable = false
    }

    private let file: URL
    private var created: [Receipt] = []
    private static let capacity = 1024

    init(stateDir: URL) {
        file = stateDir.appendingPathComponent("sender_revisions.json")
    }

    private func read(day: Int) -> Ledger? {
        switch CaptureBoundary.readSmallFile(at: file) {
        case .missing: return Ledger(day: day)
        case .unsafe: return nil
        case .loaded(let data):
            guard let saved = try? JSONDecoder().decode(Ledger.self, from: data),
                  saved.day >= 0, saved.day <= day, saved.marks.count <= Self.capacity,
                  saved.marks.allSatisfy({ key, value in
                      key.utf8.count == 32 && key.allSatisfy(\.isHexDigit)
                          && (value.isEmpty || value.utf8.count == 16 && value.allSatisfy(\.isHexDigit))
                  }) else { return nil }
            return saved.day == day ? saved : Ledger(day: day)
        }
    }

    private func anonymousID(_ event: Event, _ ctx: Event) -> String? {
        guard let sid = ctx["session_id"] as? String, let thread = ctx["thread_id"] as? String,
              thread.hasPrefix("wx_thr_\(sid)_"), let ordinal = ctx["visible_occurrence"] as? Int,
              let text = (event["content"] as? Event)?["text"] as? String else { return nil }
        let seed = VisibleChat.seed(sid: sid, day: String(thread.suffix(8)), side: "peer", body: text, sender: "peer")
        return "wechat:\(sid):ocr:\(VisibleChat.fingerprint(seed, ordinal: ordinal))"
    }

    private static func incomingGroupRow(_ event: Event) -> Bool {
        guard event["kind"] as? String == "visible_message", let ctx = event["context"] as? Event else { return false }
        return ctx["is_group"] as? Bool == true && ctx["bubble_side"] as? String == "peer"
            && ctx["recalled"] as? Bool != true
    }

    func prepare(_ events: [Event], controls: ChatControlStamp?,
                 now: TimeInterval = Date().timeIntervalSince1970) -> Plan {
        func digest(_ id: String) -> String { EngineManager.sha256Prefix(id, length: 32) }
        guard events.contains(where: Self.incomingGroupRow) else { return Plan(ordinary: events) }
        let day = Int(now / 86_400)
        let unavailable = Plan(ordinary: events.filter { !Self.incomingGroupRow($0) }, unavailable: true)
        guard let old = read(day: day), let stamp = controls?.digest else { return unavailable }
        var state = old
        var plan = Plan()
        let sourceIDs = events.compactMap { ($0["provenance"] as? Event)?["source_id"] as? String }
        for event in events {
            guard Self.incomingGroupRow(event), let ctx = event["context"] as? Event,
                  let id = (event["provenance"] as? Event)?["source_id"] as? String else {
                plan.ordinary.append(event)
                continue
            }
            let key = digest(id)
            if state.marks[key] == "" { continue }
            switch ctx["sender_evidence"] as? String {
            case "continuous_bubble":
                // Already acknowledged. Do not relock an earlier shared row.
                continue
            case "later_label":
                guard let proof = Receipt(event), created.contains(proof), old.marks[key] == stamp,
                      let actor = event["actor"] as? String, WeChatText.incomingActor(actor) != "peer",
                      proof.observed / 86_400_000 == Int64(day),
                      let alias = ctx["sender_observation_id"] as? String,
                      let sid = ctx["session_id"] as? String, alias.hasPrefix("wechat:\(sid):ocr:"),
                      !sourceIDs.contains(alias), sourceIDs.filter({ $0 == id }).count == 1,
                      state.marks[digest(alias)] == nil, state.marks.count < Self.capacity else { continue }
                state.marks[key] = ""
                state.marks[digest(alias)] = ""
                plan.changes.append(event)
            case "unknown":
                if Receipt(event) != nil, old.marks[key] == nil {
                    guard state.marks.count < Self.capacity else { plan.unavailable = true; continue }
                    state.marks[key] = stamp
                }
                plan.ordinary.append(event)
            default:
                // A deletion or privacy change breaks the live proof. Do not
                // recreate the withdrawn anonymous row under its named ID.
                if let original = anonymousID(event, ctx),
                   let prior = old.marks[digest(original)], !prior.isEmpty, prior != stamp { continue }
                plan.ordinary.append(event)
            }
        }
        if old != state {
            // Reserve before POST. A lost response cannot let a cold helper
            // overwrite a completed update with the original anonymous version.
            guard let data = try? JSONEncoder().encode(state),
                  DaemonHealthTracker.atomicWritePrivateJSON(data, to: file) else { return unavailable }
        }
        return plan
    }

    mutating func acknowledged(_ events: [Event], newCount: Int) {
        // The endpoint reports only aggregate statuses. A mixed acknowledgement
        // never proves which of the submitted unknown senders was newly created.
        for event in events {
            guard event["kind"] as? String == "visible_message",
                  let ctx = event["context"] as? Event, let proof = Receipt(event) else { continue }
            switch ctx["sender_evidence"] as? String {
            case "unknown" where newCount == events.count && event["actor"] as? String == "peer":
                created.append(proof)
            case "later_label":
                created.removeAll { $0.id == proof.id }
            default: continue
            }
        }
        if created.count > 128 { created.removeFirst(created.count - 128) }
    }
}
