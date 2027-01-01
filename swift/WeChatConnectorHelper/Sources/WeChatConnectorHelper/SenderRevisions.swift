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

    /// A per-day veto, never authority for edits. A leading "-" retires the
    /// pair, preserving the withdrawal stamp for same-text occurrence shifts.
    fileprivate struct Ledger: Codable, Equatable {
        let day: Int
        var marks: [String: String] = [:]
    }

    /// Write ahead of the *corresponding* request. Lost replies must not
    /// enable a cold replay. A known unsent request can release its own marks.
    fileprivate struct Reservation {
        let before: Ledger
        let after: Ledger
    }

    struct Plan {
        var ordinary: [Event] = []
        var changes: [Event] = []
        var unavailable = false
        fileprivate var ordinaryWrite: Reservation?
        fileprivate var changeWrite: Reservation?
        var hasSenderWork: Bool { ordinaryWrite != nil || changeWrite != nil }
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
                      let stamp = value.dropFirst(value.hasPrefix("-") ? 1 : 0)
                      return key.utf8.count == 24 && key.allSatisfy(\.isHexDigit)
                          && stamp.utf8.count == 32 && stamp.allSatisfy(\.isHexDigit)
                  }) else { return nil }
            return saved.day == day ? saved : Ledger(day: day)
        }
    }

    private func replace(_ prior: Ledger, with next: Ledger) -> Bool {
        guard read(day: prior.day) == prior,
              let data = try? JSONEncoder().encode(next),
              data.count <= CaptureBoundary.maxPauseFileBytes else { return false }
        return DaemonHealthTracker.atomicWritePrivateJSON(data, to: file)
    }

    func reserveChanges(_ plan: Plan) -> Bool {
        guard let write = plan.changeWrite else { return plan.changes.isEmpty }
        return replace(write.before, with: write.after)
    }

    func releaseUnsent(_ plan: Plan, changes: Bool) {
        guard let write = changes ? plan.changeWrite : plan.ordinaryWrite else { return }
        // If another writer changed state, retain the newer vetoes.
        _ = replace(write.after, with: write.before)
    }

    private func observationKeys(_ event: Event, _ ctx: Event, actor: String) -> (exact: String, first: String)? {
        guard let sid = ctx["session_id"] as? String, let thread = ctx["thread_id"] as? String,
              thread == "wx_thr_\(sid)_\(thread.suffix(8))", thread.suffix(8).allSatisfy(\.isNumber),
              let ordinal = ctx["visible_occurrence"] as? Int, ordinal >= 0,
              let text = (event["content"] as? Event)?["text"] as? String else { return nil }
        let seed = VisibleChat.seed(sid: sid, day: String(thread.suffix(8)), side: "peer", body: text, sender: actor)
        func key(_ n: Int) -> String {
            Self.digest("wechat:\(sid):ocr:\(VisibleChat.fingerprint(seed, ordinal: n))")
        }
        let first = key(0)
        return (ordinal == 0 ? first : key(ordinal), first)
    }

    // Daily source fingerprints are 80 bits. A 96-bit lookup key keeps a
    // full 1,024-entry ledger, including withdrawals, inside the 64 KiB cap.
    private static func digest(_ source: String) -> String {
        EngineManager.sha256Prefix(source, length: 24)
    }

    private static func incomingGroupRow(_ event: Event) -> Bool {
        guard event["kind"] as? String == "visible_message", let ctx = event["context"] as? Event else { return false }
        return ctx["is_group"] as? Bool == true && ctx["bubble_side"] as? String == "peer"
            && ctx["recalled"] as? Bool != true
    }

    func prepare(_ events: [Event], controls: ChatControlStamp?,
                 now: TimeInterval = Date().timeIntervalSince1970) -> Plan {
        guard events.contains(where: Self.incomingGroupRow) else { return Plan(ordinary: events) }
        let day = Int(now / 86_400)
        let unavailable = Plan(ordinary: events.filter { !Self.incomingGroupRow($0) }, unavailable: true)
        guard let old = read(day: day), let controls else { return unavailable }
        let archive = controls.archiveDigest
        let stamp = controls.digest + archive
        var state = old
        var plan = Plan()
        var edits: [(event: Event, key: String, alias: String)] = []
        let sourceIDs = events.compactMap { ($0["provenance"] as? Event)?["source_id"] as? String }
        for event in events {
            guard Self.incomingGroupRow(event), let ctx = event["context"] as? Event,
                  let id = (event["provenance"] as? Event)?["source_id"] as? String else {
                plan.ordinary.append(event)
                continue
            }
            let key = Self.digest(id)
            if state.marks[key]?.hasPrefix("-") == true { continue }
            let anonymous = observationKeys(event, ctx, actor: "peer")
            if let anonymous, let prior = old.marks[anonymous.first], !prior.hasSuffix(archive) {
                // Occurrences are counted per actor. The second "agreed" can
                // change from peer #0 to a named #1 after a deletion.
                continue
            }
            switch ctx["sender_evidence"] as? String {
            case "continuous_bubble":
                // Already acknowledged. Do not relock an earlier shared row.
                continue
            case "later_label":
                guard let proof = Receipt(event), created.contains(proof), old.marks[key] == stamp,
                      let actor = event["actor"] as? String, WeChatText.incomingActor(actor) != "peer",
                      proof.observed / 86_400_000 == Int64(day),
                      let alias = ctx["sender_observation_id"] as? String,
                      anonymous?.exact == key,
                      observationKeys(event, ctx, actor: actor)?.exact == Self.digest(alias),
                      !sourceIDs.contains(alias), sourceIDs.filter({ $0 == id }).count == 1 else { continue }
                edits.append((event, key, Self.digest(alias)))
            case "unknown":
                if (event["privacy"] as? Event)?["tier"] as? String == "redacted" {
                    plan.ordinary.append(event)
                    continue
                }
                guard Receipt(event) != nil, let anonymous, anonymous.exact == key,
                      event["actor"] as? String == "peer" else { continue }
                let keys = Set([key, anonymous.first]).filter { state.marks[$0] == nil }
                guard state.marks.count + keys.count <= Self.capacity else { plan.unavailable = true; continue }
                for new in keys { state.marks[new] = stamp }
                plan.ordinary.append(event)
            default:
                if let anonymous, let prior = old.marks[anonymous.exact],
                   !prior.hasPrefix("-"), prior != stamp { continue }
                plan.ordinary.append(event)
            }
        }
        if old != state {
            guard replace(old, with: state) else { return unavailable }
            plan.ordinaryWrite = Reservation(before: old, after: state)
        }
        // A failed ordinary delivery must not consume a revision that never
        // reached the wire. Reserve the pair only immediately before that POST.
        let pending = state
        for edit in edits {
            guard state.marks[edit.alias] == nil,
                  edits.filter({ $0.alias == edit.alias }).count == 1 else { continue }
            guard state.marks.count < Self.capacity else { plan.unavailable = true; continue }
            state.marks[edit.key] = "-" + stamp
            state.marks[edit.alias] = "-" + stamp
            plan.changes.append(edit.event)
        }
        if state != pending { plan.changeWrite = Reservation(before: pending, after: state) }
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
