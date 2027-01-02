import CoreGraphics
import Foundation

/// A single foreground sequence. Confirmed frames keep only matching evidence.
/// Unconfirmed text is bounded, volatile, never sent as a separate stream.
struct ChatHistory {
    struct Scope: Equatable {
        let window: ChatWindowProof
        let policy: ChatAmbientPolicy
        let controls: ChatControlStamp
        let sid: String
        let name: String
        let title: String
        let day: String
        var titleEvidence: NativeWeChatOCRSensor.ChatHeader.Evidence = .direct
        var pixelTitle: Bool { titleEvidence != .direct }
    }
    struct Anchor {
        let index: Int
        let distinctive: Bool
        var match: ChatFrameOverlap.Anchor
        let avatar: NativeWeChatOCRSensor.PeerAvatar?
        var original: ChatReceipt
    }
    struct Page {
        private struct Slot {
            let key: String
            let box: CGRect
            let lineHeight: CGFloat
        }
        private var slots: [Slot] = []
        private var clipped = false
        var allRowsCompleteAndPlain: Bool { !clipped && slots.count == anchors.count }
        var anchors: [Anchor] = []
        var bodies: Set<String> = []
        init(_ chat: VisibleChat) {
            for (index, row) in chat.messages.enumerated() {
                let key = row.bodyKey
                bodies.insert(key)
                clipped = clipped || row.touchesBoundary
                slots.append(Slot(key: key, box: row.fullBox ?? row.firstBox, lineHeight: row.firstBox.height))
                guard row.plain else { continue }
                let actor: String? = row.actor == "peer" ? nil : row.actor
                anchors.append(Anchor(index: index, distinctive: row.distinctive, match: .init(key: key, side: row.peer ? "peer" : "self",
                    box: row.firstBox, actor: actor), avatar: row.avatar, original: ChatReceipt(row)))
            }
        }
        func alignedBubbles(_ next: Page) -> [Int: Int] {
            let pairs = ChatFrameOverlap.match(anchors.map(\.match), next.anchors.map(\.match))
            guard !pairs.isEmpty else { return [:] }
            for (i, j) in pairs {
                if let a = anchors[i].avatar, let b = next.anchors[j].avatar, a != b { return [:] }
            }
            return pairs
        }

        func matches(_ next: Page) -> [Int: Int] {
            let pairs = alignedBubbles(next)
            guard !pairs.isEmpty else { return [:] }
            // A changed OCR reading at an occupied spot can confirm surrounding
            // geometry. It must never be added as an extra message in a gap.
            let shifts = pairs.map { next.anchors[$1].match.box.midY - anchors[$0].match.box.midY }.sorted()
            let delta = shifts[shifts.count / 2]
            // A newly revealed suffix can turn a bubble into an attachment,
            // link or reply. These still occupy space, even as non-anchors.
            for old in slots where !next.bodies.contains(old.key) {
                let box = old.box.offsetBy(dx: 0, dy: delta)
                for new in next.slots where !bodies.contains(new.key) {
                    let overlap = min(box.maxY, new.box.maxY) - max(box.minY, new.box.minY)
                    if overlap >= min(old.lineHeight, new.lineHeight) * 0.25 { return [:] }
                }
            }
            return pairs
        }
    }
    static let maxGap: TimeInterval = 10.5

    struct HeldPage {
        let page: Page
        let carried: [Int: Int]
    }
    struct Gap {
        let id = UUID()
        let previous: HeldPage?
        let latest: HeldPage
        let rows: [VisibleChat.Row]
        var page: Page { latest.page }
        var frames: [HeldPage] { previous.map { [$0, latest] } ?? [latest] }
        var count: Int { previous == nil ? 1 : 2 }
    }

    let scope: Scope
    let rawTitle: String
    let episode: String
    let page: Page
    var lastClear: TimeInterval
    var gap: Gap?

    mutating func heartbeat(at now: TimeInterval) {
        if gap == nil && (0...7.5).contains(now - lastClear) { lastClear = now }
    }

    func valid(at now: TimeInterval) -> Bool {
        (0...(gap == nil ? 7.5 : Self.maxGap)).contains(now - lastClear)
    }

    /// Require at least two of the *same* original anchors throughout every
    /// step. Pairwise overlap alone permits a chain to drift to another chat.
    func bridge(_ next: Page, forSender: Bool = false) -> [Int: Int]? {
        // A sender correction uses only intact matched bubbles, with two
        // confirmed titles and a second witness. Missing-message recovery
        // also needs the unmatched slots clear of contradictory text.
        func pairs(from frame: Page) -> [Int: Int] {
            forSender && scope.window.canBridge ? frame.alignedBubbles(next) : frame.matches(next)
        }
        var direct = pairs(from: page)
        // Recheck both held frames. A partial bubble or conflicting avatar
        // in the first can have already scrolled away in the second.
        for frame in gap?.frames ?? [] {
            let last = pairs(from: frame.page)
            direct = direct.filter { a, b in frame.carried[a].flatMap { last[$0] } == b }
        }
        // Short replies can follow a proved scroll, never establish it.
        guard direct.keys.filter({ page.anchors[$0].distinctive }).count >= 2 else { return nil }
        return direct
    }

    mutating func hold(_ chat: VisibleChat) -> Bool {
        guard chat.sid == scope.sid, chat.name == scope.name, chat.isGroup, chat.tier != "redacted",
              (gap?.count ?? 0) < 2, chat.messages.count <= 64,
              !chat.messages.contains(where: \.recalled) else { return false }
        let next = Page(chat)
        guard let carried = bridge(next) else { return false }
        var pending = gap?.rows ?? []
        let counts = Dictionary(grouping: chat.messages, by: \.bodyKey)
        for var row in chat.messages where row.safeToHold {
            let key = row.bodyKey
            guard counts[key]?.count == 1, !page.bodies.contains(key) else { continue }
            row.keepLocal()
            row.context["title_evidence"] = "confirmed_across_gap"
            row.context.removeValue(forKey: "previous_source_id")
            if let i = pending.firstIndex(where: { $0.bodyKey == key }) {
                // A second frame can show the same message completely.
                // Use its own evidence, never borrow the clipped sender.
                if pending[i].touchesBoundary && !row.touchesBoundary { pending[i] = row }
            } else {
                pending.append(row)
            }
        }
        guard pending.count <= 12, pending.reduce(0, { $0 + $1.body.utf8.count }) <= 16_384 else { return false }
        gap = Gap(previous: gap?.latest, latest: HeldPage(page: next, carried: carried), rows: pending)
        return true
    }

    func recover(into chat: inout VisibleChat, next: Page) {
        guard let gap, bridge(next) != nil else { return }
        // The freshly read row wins when text is still visible. Only deliver
        // missed rows and never make the raw archive twice for one bubble.
        let missing = gap.rows.filter { !$0.touchesBoundary && !next.bodies.contains($0.bodyKey) }
        chat.messages.insert(contentsOf: missing, at: 0)
    }
}

extension VisibleChat.Row {
    var bodyKey: String {
        // Replying with the exact same words on the opposite side is common.
        (peer ? "p" : "s") + EngineManager.sha256Prefix(WeChatText.singleLine(body), length: 32)
    }
    var distinctive: Bool {
        let letters = body.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        return letters.count >= 5 && Set(letters).count >= 4
    }
    var safeToHold: Bool {
        guard plain, !recalled, body.utf8.count <= 4096, !body.contains("://"), !WeChatText.containsAccessCode(body)
        else { return false }
        return body.range(of: #"(?i)(?:密码|口令|令牌|验证码|pass(?:word|code)|secret|token|api[ _-]?key|bearer\s|-----BEGIN|(?:sk|ghp|xox[baprs])[-_][a-z0-9_-]{8})"#,
                          options: .regularExpression) == nil
    }
}

extension NativeWeChatOCRSensor {
    func holdMissingTitle(_ image: CGImage, proof: ChatWindowProof, paneLeft: Double, inputFloor: Double,
                          policy: ChatAmbientPolicy, miss: HeaderMiss,
                          nativeTitle: String? = nil) throws -> SurfaceCaptureOutcome {
        guard miss == .blank || miss == .unreadable,
              policy.ambientOcrEnabled, !isPaused(), proof.canBridge,
              var prior = stateLock.withLock({ chatHistory }),
              prior.scope.policy == policy, prior.scope.window == proof,
              prior.scope.controls == ChatControlStamp(in: engine.dataDir),
              prior.scope.day == utcDayString(), prior.valid(at: uptime()) else { return .noHeader(miss) }
        let bounds = headerBounds(image, paneLeft: paneLeft)
        let top = 1 - Double(bounds.bodyStart) / Double(image.height)
        let provisional = ChatHeader(label: prior.rawTitle, bodyTop: top,
                                     evidence: prior.scope.titleEvidence)
        guard var chat = try readChat(image, paneLeft: paneLeft, inputFloor: inputFloor, window: proof.window,
                                      windowTitle: nativeTitle ?? proof.caption, policy: policy, header: provisional,
                                      pendingEpisode: prior.episode) else { return .noHeader(miss) }
        chat.protectUnresolved()
        guard prior.valid(at: uptime()), prior.hold(chat), let token = prior.gap?.id else { return .noHeader(miss) }
        return .held(miss, commit: { [weak self] in
            guard let self, prior.valid(at: self.uptime()),
                  self.chatHistory?.scope == prior.scope,
                  prior.scope.controls == ChatControlStamp(in: self.engine.dataDir) else { return false }
            self.chatHistory = prior
            self.expireGap(token, after: ChatHistory.maxGap - (self.uptime() - prior.lastClear))
            return true
        })
    }

    /// Capture only a nonce. A timer must neither retain pending rows nor
    /// clear the evidence of a later room if the next sample never arrives.
    func expireGap(_ id: UUID, after seconds: TimeInterval) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0, seconds)) { [weak self] in
            guard let self else { return }
            self.stateLock.withLock {
                if self.chatHistory?.gap?.id == id { self.endChat() }
            }
        }
    }

    func prepareChat(_ input: VisibleChat, proof: ChatWindowProof, policy: ChatAmbientPolicy,
                     header: ChatHeader) -> SurfaceCaptureOutcome {
        let pictograph = header.evidence == .pictograph
        func delivery(_ chat: VisibleChat, history: ChatHistory?) -> SurfaceCaptureOutcome {
            engine.health?.recordLabelIssues(chat)
            let learning = GroupLearning(chat, history: history, root: engine.dataDir)
            return .produced(label: chat.name, events: chat.batch.1, commit: CaptureCommit(learning: learning) { [weak self] in
                self?.chatHistory = history
                self?.engine.health?.recordConfirmedTitle(pictograph: pictograph)
            })
        }

        guard input.isGroup, input.tier != "redacted",
              input.messages.count <= 64, !input.messages.contains(where: \.recalled),
              let stamp = ChatControlStamp(in: engine.dataDir) else {
            return delivery(input, history: nil)
        }
        let scope = ChatHistory.Scope(window: proof, policy: policy, controls: stamp, sid: input.sid, name: input.name,
            title: ChatAmbientPolicy.displayTitle(header.label), day: utcDayString(),
            titleEvidence: header.evidence)
        // Inferred titles need a separate witness to carry evidence between
        // frames. A selection alone can corroborate only local capture.
        guard !scope.pixelTitle || (proof.canBridge && (proof.caption != nil || input.tier == "local_only")) else {
            return delivery(input, history: nil)
        }
        let now = uptime()
        var chat = input
        var next = ChatHistory.Page(chat)
        if let prior = stateLock.withLock({ chatHistory }), prior.valid(at: now) {
            if prior.scope == scope {
                prior.reconcileSenders(in: &chat, next: &next)
                prior.recover(into: &chat, next: next)
            } else if prior.gap != nil && prior.scope.window == proof {
                // The header changed under a stationary selection during a
                // gap. A direct read is still valid, but it cannot carry the
                // prior gap or become proof for another uncertain frame.
                return delivery(input, history: nil)
            }
        }
        let history = ChatHistory(scope: scope, rawTitle: header.label, episode: input.episode, page: next, lastClear: now)
        return delivery(chat, history: history)
    }
}
