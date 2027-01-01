import CoreGraphics
import Foundation

struct ChatFrameOverlap: Sendable {
    struct Anchor: Equatable, Sendable {
        let key: String
        let side: String
        let box: CGRect
        let actor: String?

        init(key: String, side: String, box: CGRect, actor: String?) {
            self.key = key
            self.side = side
            self.box = box
            self.actor = actor
        }
    }

    private enum Side: Equatable {
        case peer
        case selfSide

        init?(_ raw: String) {
            switch raw {
            case "peer": self = .peer
            case "self": self = .selfSide
            default: return nil
            }
        }
    }

    private enum KeySlot {
        case unique(Int)
        case reused
    }

    private enum VerticalClip {
        case none
        case top
        case bottom
    }

    private struct ValidAnchor {
        let index: Int
        let key: String
        let side: Side
        let box: CGRect
        let actor: String?
    }

    private struct MatchedPair {
        let previous: ValidAnchor
        let current: ValidAnchor
        let dy: Double
        let dx: Double
    }

    private static let maxAnchors = 128
    private static let maxTextBytes = 256
    private static let boundEpsilon = 1e-9
    private static let clipEdgeJitter = 0.004
    private static let maxHorizontalEdgeDelta = 0.030
    private static let maxWidthRatio = 1.35
    private static let maxHeightDiff = 0.015
    private static let maxHeightRatio = 1.5
    private static let maxClippedHeightRatio = 2.0
    private static let minVerticalSpreadTolerance = 0.008
    private static let maxVerticalSpreadTolerance = 0.025
    private static let verticalSpreadHeightScale = 0.75

    static func match(_ previous: [Anchor], _ current: [Anchor]) -> [Int: Int] {
        guard let validPrev = validate(previous),
              let validCurr = validate(current)
        else { return [:] }

        let prevSlots = indexKeys(validPrev)
        let currSlots = indexKeys(validCurr)

        var pairs: [MatchedPair] = []
        pairs.reserveCapacity(min(validPrev.count, validCurr.count))
        var lastCurrIndex = -1
        var minDy = Double.infinity
        var maxDy = -Double.infinity
        var minDx = Double.infinity
        var maxDx = -Double.infinity

        for prev in validPrev {
            guard case .unique = prevSlots[prev.key],
                  case .unique(let currIndex) = currSlots[prev.key]
            else { continue }

            guard currIndex > lastCurrIndex else { return [:] }
            lastCurrIndex = currIndex

            let curr = validCurr[currIndex]
            guard prev.side == curr.side,
                  actorsCompatible(prev.actor, curr.actor),
                  horizontalMatches(prev.box, curr.box)
            else { return [:] }

            let clip = verticalClip(
                prev: prev, curr: curr,
                prevCount: validPrev.count, currCount: validCurr.count
            )
            guard heightMatches(prev.box, curr.box, clipped: clip != .none) else { return [:] }

            let dy: Double
            switch clip {
            case .none:
                dy = Double(curr.box.midY - prev.box.midY)
            case .top:
                dy = Double(curr.box.minY - prev.box.minY)
            case .bottom:
                dy = Double(curr.box.maxY - prev.box.maxY)
            }
            let dx = Double(curr.box.midX - prev.box.midX)

            minDy = min(minDy, dy)
            maxDy = max(maxDy, dy)
            minDx = min(minDx, dx)
            maxDx = max(maxDx, dx)
            pairs.append(MatchedPair(previous: prev, current: curr, dy: dy, dx: dx))
        }

        guard pairs.count >= 2 else { return [:] }

        let refHeight = median(pairs.map { Double(max($0.previous.box.height, $0.current.box.height)) })
        let verticalTolerance = min(
            maxVerticalSpreadTolerance,
            max(minVerticalSpreadTolerance, refHeight * verticalSpreadHeightScale)
        )
        guard maxDy - minDy <= verticalTolerance,
              maxDx - minDx <= maxHorizontalEdgeDelta
        else { return [:] }

        if hasUnmatchedSlotConflict(validPrev: validPrev, validCurr: validCurr, pairs: pairs) {
            return [:]
        }

        var result: [Int: Int] = [:]
        result.reserveCapacity(pairs.count)
        for pair in pairs {
            result[pair.previous.index] = pair.current.index
        }
        return result
    }

    private static func validate(_ anchors: [Anchor]) -> [ValidAnchor]? {
        guard anchors.count >= 2, anchors.count <= maxAnchors else { return nil }
        var validated: [ValidAnchor] = []
        validated.reserveCapacity(anchors.count)

        for (index, anchor) in anchors.enumerated() {
            guard isValidToken(anchor.key),
                  let side = Side(anchor.side)
            else { return nil }

            let actor: String?
            if let rawActor = anchor.actor {
                guard isValidToken(rawActor) else { return nil }
                let trimmed = rawActor.trimmingCharacters(in: .whitespacesAndNewlines)
                let lower = trimmed.lowercased()
                if (side == .peer && lower == "self") || (side == .selfSide && lower == "peer") {
                    return nil
                }
                actor = trimmed
            } else {
                actor = nil
            }

            let x = Double(anchor.box.origin.x)
            let y = Double(anchor.box.origin.y)
            let w = Double(anchor.box.size.width)
            let h = Double(anchor.box.size.height)
            guard x.isFinite, y.isFinite, w.isFinite, h.isFinite,
                  w > 0, h > 0,
                  x >= 0, y >= 0,
                  x + w <= 1.0 + boundEpsilon,
                  y + h <= 1.0 + boundEpsilon
            else { return nil }

            let box = CGRect(x: x, y: y, width: w, height: h)
            if let prior = validated.last {
                guard Double(prior.box.midY) > Double(box.midY),
                      Double(prior.box.minY) >= Double(box.midY) - boundEpsilon,
                      Double(prior.box.midY) >= Double(box.maxY) - boundEpsilon
                else { return nil }
            }

            validated.append(ValidAnchor(index: index, key: anchor.key, side: side, box: box, actor: actor))
        }
        return validated
    }

    private static func isValidToken(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= maxTextBytes else { return false }
        var hasVisible = false
        for scalar in value.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F { return false }
            if !scalar.properties.isWhitespace { hasVisible = true }
        }
        return hasVisible
    }

    private static func indexKeys(_ anchors: [ValidAnchor]) -> [String: KeySlot] {
        var slots: [String: KeySlot] = [:]
        slots.reserveCapacity(anchors.count)
        for anchor in anchors {
            slots[anchor.key] = slots[anchor.key] == nil ? .unique(anchor.index) : .reused
        }
        return slots
    }

    private static func actorsCompatible(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs, let rhs else { return true }
        return lhs == rhs
    }

    private static func horizontalMatches(_ a: CGRect, _ b: CGRect) -> Bool {
        let minXDiff = abs(Double(a.minX - b.minX))
        let maxXDiff = abs(Double(a.maxX - b.maxX))
        let wA = Double(a.width)
        let wB = Double(b.width)
        let wDiff = abs(wA - wB)
        guard minXDiff <= maxHorizontalEdgeDelta,
              maxXDiff <= maxHorizontalEdgeDelta,
              wDiff <= maxHorizontalEdgeDelta
        else { return false }
        let overlap = Double(min(a.maxX, b.maxX) - max(a.minX, b.minX))
        guard overlap >= max(wA, wB) * 0.5 else { return false }
        return max(wA, wB) <= min(wA, wB) * maxWidthRatio
    }

    private static func verticalClip(
        prev: ValidAnchor,
        curr: ValidAnchor,
        prevCount: Int,
        currCount: Int
    ) -> VerticalClip {
        let pH = Double(prev.box.height)
        let cH = Double(curr.box.height)
        let pTop = Double(prev.box.maxY)
        let cTop = Double(curr.box.maxY)
        let pBot = Double(prev.box.minY)
        let cBot = Double(curr.box.minY)

        let topClipped = (prev.index == 0 && pH < cH && cBot < pBot && pTop >= cTop - clipEdgeJitter)
            || (curr.index == 0 && cH < pH && pBot < cBot && cTop >= pTop - clipEdgeJitter)
        let bottomClipped = (prev.index == prevCount - 1 && pH < cH && cTop > pTop && pBot <= cBot + clipEdgeJitter)
            || (curr.index == currCount - 1 && cH < pH && pTop > cTop && cBot <= pBot + clipEdgeJitter)

        if topClipped && !bottomClipped { return .top }
        if bottomClipped && !topClipped { return .bottom }
        return .none
    }

    private static func heightMatches(_ a: CGRect, _ b: CGRect, clipped: Bool) -> Bool {
        let hA = Double(a.height)
        let hB = Double(b.height)
        guard abs(hA - hB) <= maxHeightDiff else { return false }
        let ratio = clipped ? maxClippedHeightRatio : maxHeightRatio
        return max(hA, hB) <= min(hA, hB) * ratio
    }

    private static func hasUnmatchedSlotConflict(
        validPrev: [ValidAnchor],
        validCurr: [ValidAnchor],
        pairs: [MatchedPair]
    ) -> Bool {
        let matchedPrev = Set(pairs.map(\.previous.index))
        let matchedCurr = Set(pairs.map(\.current.index))
        let unmatchedPrev = validPrev.filter { !matchedPrev.contains($0.index) }
        let unmatchedCurr = validCurr.filter { !matchedCurr.contains($0.index) }
        guard !unmatchedPrev.isEmpty, !unmatchedCurr.isEmpty else { return false }

        let shiftY = median(pairs.map(\.dy))
        for prev in unmatchedPrev {
            let expectedMidY = Double(prev.box.midY) + shiftY
            for curr in unmatchedCurr {
                let slotTol = Double(min(prev.box.height, curr.box.height)) * 0.75
                if abs(expectedMidY - Double(curr.box.midY)) <= slotTol {
                    if prev.side != curr.side || !actorsCompatible(prev.actor, curr.actor) {
                        return true
                    }
                }
            }
        }
        return false
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            return (sorted[mid - 1] + sorted[mid]) * 0.5
        }
        return sorted[mid]
    }
}
