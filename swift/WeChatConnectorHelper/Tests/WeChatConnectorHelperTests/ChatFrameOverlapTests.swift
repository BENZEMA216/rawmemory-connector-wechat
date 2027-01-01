import CoreGraphics
import XCTest
@testable import WeChatConnectorHelper

final class ChatFrameOverlapTests: XCTestCase {
    private typealias Anchor = ChatFrameOverlap.Anchor

    private func anchor(
        _ key: String,
        side: String = "peer",
        x: CGFloat = 0.34,
        y: CGFloat,
        w: CGFloat = 0.24,
        h: CGFloat = 0.025,
        actor: String? = nil
    ) -> Anchor {
        Anchor(key: key, side: side, box: CGRect(x: x, y: y, width: w, height: h), actor: actor)
    }

    // MARK: - Positive cases

    func testStaticFrameWithTinyJitterMatchesAllUniqueAnchors() {
        let previous = [
            anchor("dig_a1", side: "peer", x: 0.340, y: 0.780, w: 0.220, h: 0.024, actor: "member_a"),
            anchor("dig_b2", side: "self", x: 0.620, y: 0.640, w: 0.240, h: 0.025, actor: "self"),
            anchor("dig_c3", side: "peer", x: 0.340, y: 0.490, w: 0.310, h: 0.024, actor: nil),
        ]
        let current = [
            anchor("dig_a1", side: "peer", x: 0.345, y: 0.783, w: 0.216, h: 0.025, actor: "member_a"),
            anchor("dig_b2", side: "self", x: 0.616, y: 0.637, w: 0.245, h: 0.024, actor: "self"),
            anchor("dig_c3", side: "peer", x: 0.344, y: 0.493, w: 0.304, h: 0.026, actor: nil),
        ]

        XCTAssertEqual(ChatFrameOverlap.match(previous, current), [0: 0, 1: 1, 2: 2])
    }

    func testScrollDownWithCroppedTopAndNewBottomMatchesOverlap() {
        let previous = [
            anchor("dig_01", side: "peer", x: 0.33, y: 0.82, w: 0.26, h: 0.024, actor: "member_a"),
            anchor("dig_02", side: "self", x: 0.64, y: 0.68, w: 0.22, h: 0.024, actor: "self"),
            anchor("dig_03", side: "peer", x: 0.33, y: 0.52, w: 0.28, h: 0.024, actor: "member_b"),
            anchor("dig_04", side: "peer", x: 0.33, y: 0.36, w: 0.19, h: 0.024, actor: "member_a"),
        ]
        let current = [
            anchor("dig_03", side: "peer", x: 0.334, y: 0.742, w: 0.276, h: 0.025, actor: nil),
            anchor("dig_04", side: "peer", x: 0.332, y: 0.579, w: 0.193, h: 0.024, actor: "member_a"),
            anchor("dig_05", side: "self", x: 0.66, y: 0.42, w: 0.20, h: 0.024, actor: "self"),
            anchor("dig_06", side: "peer", x: 0.33, y: 0.27, w: 0.25, h: 0.024, actor: "member_b"),
        ]

        XCTAssertEqual(ChatFrameOverlap.match(previous, current), [2: 0, 3: 1])
    }

    func testScrollUpWithOlderTopAndCroppedBottomMatchesOverlap() {
        let previous = [
            anchor("dig_03", side: "peer", x: 0.34, y: 0.76, w: 0.25, h: 0.025, actor: nil),
            anchor("dig_04", side: "self", x: 0.63, y: 0.61, w: 0.23, h: 0.025, actor: "self"),
            anchor("dig_05", side: "peer", x: 0.34, y: 0.46, w: 0.27, h: 0.025, actor: "member_b"),
        ]
        let current = [
            anchor("dig_01", side: "peer", x: 0.34, y: 0.81, w: 0.22, h: 0.025, actor: "member_a"),
            anchor("dig_02", side: "self", x: 0.66, y: 0.67, w: 0.20, h: 0.025, actor: "self"),
            anchor("dig_03", side: "peer", x: 0.343, y: 0.518, w: 0.248, h: 0.026, actor: "member_a"),
            anchor("dig_04", side: "self", x: 0.628, y: 0.371, w: 0.232, h: 0.025, actor: nil),
        ]

        XCTAssertEqual(ChatFrameOverlap.match(previous, current), [0: 2, 1: 3])
    }

    func testVerticallyClippedEndAnchorStillMatchesWhenIntactEdgeAgrees() {
        // Bottom anchor clipped at the composer floor (minY clipped, maxY intact at 0.226).
        let previousDown = [
            anchor("dig_a", side: "peer", x: 0.34, y: 0.68, w: 0.24, h: 0.025, actor: "member_a"),
            anchor("dig_b", side: "peer", x: 0.34, y: 0.50, w: 0.26, h: 0.025, actor: "member_b"),
            anchor("dig_c", side: "self", x: 0.65, y: 0.212, w: 0.21, h: 0.014, actor: "self"),
        ]
        let currentDown = [
            anchor("dig_a", side: "peer", x: 0.34, y: 0.83, w: 0.24, h: 0.025, actor: "member_a"),
            anchor("dig_b", side: "peer", x: 0.34, y: 0.65, w: 0.26, h: 0.025, actor: "member_b"),
            anchor("dig_c", side: "self", x: 0.65, y: 0.351, w: 0.21, h: 0.025, actor: "self"),
            anchor("dig_d", side: "peer", x: 0.34, y: 0.22, w: 0.20, h: 0.025, actor: "member_a"),
        ]
        XCTAssertEqual(ChatFrameOverlap.match(previousDown, currentDown), [0: 0, 1: 1, 2: 2])

        // Top anchor clipped at the header bar (maxY clipped, minY intact at 0.855).
        let previousUp = [
            anchor("dig_t", side: "peer", x: 0.34, y: 0.855, w: 0.24, h: 0.014, actor: nil),
            anchor("dig_m", side: "self", x: 0.65, y: 0.68, w: 0.21, h: 0.025, actor: "self"),
        ]
        let currentUp = [
            anchor("dig_t", side: "peer", x: 0.34, y: 0.705, w: 0.24, h: 0.025, actor: "member_a"),
            anchor("dig_m", side: "self", x: 0.65, y: 0.53, w: 0.21, h: 0.025, actor: "self"),
        ]
        XCTAssertEqual(ChatFrameOverlap.match(previousUp, currentUp), [0: 0, 1: 1])
    }

    func testReusedKeysAndUnmatchedMiddleAreNotExtrapolated() {
        let previous = [
            anchor("dig_u1", side: "peer", x: 0.34, y: 0.80, w: 0.24, h: 0.024, actor: "member_a"),
            anchor("dig_fwd", side: "peer", x: 0.34, y: 0.66, w: 0.28, h: 0.024, actor: "member_a"),
            anchor("dig_fwd", side: "peer", x: 0.34, y: 0.52, w: 0.28, h: 0.024, actor: "member_a"),
            anchor("dig_u2", side: "self", x: 0.64, y: 0.38, w: 0.22, h: 0.024, actor: "self"),
        ]
        let current = [
            anchor("dig_u1", side: "peer", x: 0.34, y: 0.84, w: 0.24, h: 0.024, actor: "member_a"),
            anchor("dig_fwd", side: "peer", x: 0.34, y: 0.70, w: 0.28, h: 0.024, actor: "member_a"),
            anchor("dig_fwd", side: "peer", x: 0.34, y: 0.56, w: 0.28, h: 0.024, actor: "member_a"),
            anchor("dig_u2", side: "self", x: 0.64, y: 0.42, w: 0.22, h: 0.024, actor: "self"),
        ]
        XCTAssertEqual(ChatFrameOverlap.match(previous, current), [0: 0, 3: 3])

        // OCR typo changes the middle anchor key; surrounding unique keys still match without extrapolating index 1.
        let prevTypo = [
            anchor("dig_u1", side: "peer", x: 0.34, y: 0.78, w: 0.24, h: 0.024, actor: "member_a"),
            anchor("dig_mid_a", side: "peer", x: 0.34, y: 0.63, w: 0.26, h: 0.024, actor: "member_a"),
            anchor("dig_u2", side: "self", x: 0.64, y: 0.48, w: 0.22, h: 0.024, actor: "self"),
        ]
        let currTypo = [
            anchor("dig_u1", side: "peer", x: 0.34, y: 0.83, w: 0.24, h: 0.024, actor: "member_a"),
            anchor("dig_mid_b", side: "peer", x: 0.34, y: 0.68, w: 0.26, h: 0.024, actor: "member_a"),
            anchor("dig_u2", side: "self", x: 0.64, y: 0.53, w: 0.22, h: 0.024, actor: "self"),
        ]
        XCTAssertEqual(ChatFrameOverlap.match(prevTypo, currTypo), [0: 0, 2: 2])
    }

    // MARK: - Adversarial & boundary cases

    func testRejectsInsufficientOrSingleOverlap() {
        let single = [anchor("dig_a", y: 0.70)]
        XCTAssertTrue(ChatFrameOverlap.match([], []).isEmpty)
        XCTAssertTrue(ChatFrameOverlap.match(single, single).isEmpty)

        let prev = [anchor("dig_a", y: 0.75), anchor("dig_b", y: 0.55)]
        let currOne = [anchor("dig_b", y: 0.75), anchor("dig_c", y: 0.55)]
        let currNone = [anchor("dig_c", y: 0.75), anchor("dig_d", y: 0.55)]
        XCTAssertTrue(ChatFrameOverlap.match(prev, currOne).isEmpty)
        XCTAssertTrue(ChatFrameOverlap.match(prev, currNone).isEmpty)
    }

    func testRejectsRepeatedForwardsAndReusedKeysBelowTwoUnique() {
        let repeated = [
            anchor("dig_fwd", y: 0.78),
            anchor("dig_fwd", y: 0.62),
            anchor("dig_fwd", y: 0.46),
        ]
        XCTAssertTrue(ChatFrameOverlap.match(repeated, repeated).isEmpty)

        let alternatingRepeats = [
            anchor("dig_fwd_1", y: 0.80),
            anchor("dig_fwd_2", y: 0.68),
            anchor("dig_fwd_1", y: 0.56),
            anchor("dig_fwd_2", y: 0.44),
        ]
        XCTAssertTrue(ChatFrameOverlap.match(alternatingRepeats, alternatingRepeats).isEmpty)

        let oneUniquePlusRepeat = [
            anchor("dig_u1", y: 0.78),
            anchor("dig_fwd", y: 0.62),
            anchor("dig_fwd", y: 0.46),
        ]
        XCTAssertTrue(ChatFrameOverlap.match(oneUniquePlusRepeat, oneUniquePlusRepeat).isEmpty)

        // Key unique in previous becomes reused in current, leaving only 1 unique key.
        let prevUnique = [
            anchor("dig_u1", y: 0.78),
            anchor("dig_fwd", y: 0.62),
        ]
        let currReused = [
            anchor("dig_u1", y: 0.78),
            anchor("dig_fwd", y: 0.62),
            anchor("dig_fwd", y: 0.46),
        ]
        XCTAssertTrue(ChatFrameOverlap.match(prevUnique, currReused).isEmpty)
        XCTAssertTrue(ChatFrameOverlap.match(currReused, prevUnique).isEmpty)
    }

    func testRejectsCrossedMatches() {
        let prevPair = [anchor("dig_a", y: 0.75), anchor("dig_b", y: 0.55)]
        let currSwapped = [anchor("dig_b", y: 0.75), anchor("dig_a", y: 0.55)]
        XCTAssertTrue(ChatFrameOverlap.match(prevPair, currSwapped).isEmpty)

        // Two anchors agree on dy = +0.05, but a third unique shared key crosses them.
        let prevTriple = [
            anchor("dig_a", y: 0.80),
            anchor("dig_c", y: 0.65),
            anchor("dig_b", y: 0.50),
        ]
        let currCrossed = [
            anchor("dig_a", y: 0.85),
            anchor("dig_b", y: 0.55),
            anchor("dig_c", y: 0.40),
        ]
        XCTAssertTrue(ChatFrameOverlap.match(prevTriple, currCrossed).isEmpty)
    }

    func testRejectsConflictingSideAndSpeakers() {
        let prev = [
            anchor("dig_a", side: "peer", x: 0.34, y: 0.78, actor: "member_a"),
            anchor("dig_b", side: "peer", x: 0.34, y: 0.62, actor: "member_a"),
            anchor("dig_c", side: "peer", x: 0.34, y: 0.46, actor: "member_b"),
        ]
        let flippedSide = [
            anchor("dig_a", side: "peer", x: 0.34, y: 0.83, actor: "member_a"),
            anchor("dig_b", side: "peer", x: 0.34, y: 0.67, actor: "member_a"),
            anchor("dig_c", side: "self", x: 0.34, y: 0.51, actor: "self"),
        ]
        XCTAssertTrue(ChatFrameOverlap.match(prev, flippedSide).isEmpty)

        let conflictingSpeaker = [
            anchor("dig_a", side: "peer", x: 0.34, y: 0.83, actor: "member_a"),
            anchor("dig_b", side: "peer", x: 0.34, y: 0.67, actor: "member_a"),
            anchor("dig_c", side: "peer", x: 0.34, y: 0.51, actor: "member_c"),
        ]
        XCTAssertTrue(ChatFrameOverlap.match(prev, conflictingSpeaker).isEmpty)

        // Conflicting unmatched anchor occupying the same shifted vertical slot.
        let prevSlot = [
            anchor("dig_a", side: "peer", x: 0.34, y: 0.78, actor: "member_a"),
            anchor("dig_x", side: "peer", x: 0.34, y: 0.63, actor: "member_a"),
            anchor("dig_b", side: "peer", x: 0.34, y: 0.48, actor: "member_a"),
        ]
        let currOppositeSlot = [
            anchor("dig_a", side: "peer", x: 0.34, y: 0.83, actor: "member_a"),
            anchor("dig_y", side: "self", x: 0.66, y: 0.68, actor: "self"),
            anchor("dig_b", side: "peer", x: 0.34, y: 0.53, actor: "member_a"),
        ]
        XCTAssertTrue(ChatFrameOverlap.match(prevSlot, currOppositeSlot).isEmpty)

        let currDifferentSpeakerSlot = [
            anchor("dig_a", side: "peer", x: 0.34, y: 0.83, actor: "member_a"),
            anchor("dig_y", side: "peer", x: 0.34, y: 0.695, actor: "member_z"),
            anchor("dig_b", side: "peer", x: 0.34, y: 0.53, actor: "member_a"),
        ]
        XCTAssertTrue(ChatFrameOverlap.match(prevSlot, currDifferentSpeakerSlot).isEmpty)
    }

    func testRejectsInconsistentVerticalTranslation() {
        let prev = [
            anchor("dig_a", y: 0.75),
            anchor("dig_b", y: 0.55),
        ]
        let currStretched = [
            anchor("dig_a", y: 0.82), // dy = +0.07
            anchor("dig_b", y: 0.57), // dy = +0.02
        ]
        XCTAssertTrue(ChatFrameOverlap.match(prev, currStretched).isEmpty)

        let prevThree = [
            anchor("dig_a", y: 0.75),
            anchor("dig_b", y: 0.60),
            anchor("dig_c", y: 0.40),
        ]
        let currOneOff = [
            anchor("dig_a", y: 0.80), // dy = +0.05
            anchor("dig_b", y: 0.65), // dy = +0.05
            anchor("dig_c", y: 0.52), // dy = +0.12
        ]
        XCTAssertTrue(ChatFrameOverlap.match(prevThree, currOneOff).isEmpty)
    }

    func testRejectsDissimilarHorizontalOrHeightGeometry() {
        let prev = [
            anchor("dig_a", x: 0.34, y: 0.76, w: 0.24, h: 0.025),
            anchor("dig_b", x: 0.34, y: 0.58, w: 0.24, h: 0.025),
        ]
        let shiftedX = [
            anchor("dig_a", x: 0.40, y: 0.81, w: 0.24, h: 0.025),
            anchor("dig_b", x: 0.40, y: 0.63, w: 0.24, h: 0.025),
        ]
        XCTAssertTrue(ChatFrameOverlap.match(prev, shiftedX).isEmpty)

        let widened = [
            anchor("dig_a", x: 0.34, y: 0.81, w: 0.32, h: 0.025),
            anchor("dig_b", x: 0.34, y: 0.63, w: 0.24, h: 0.025),
        ]
        XCTAssertTrue(ChatFrameOverlap.match(prev, widened).isEmpty)

        let oppositeHorizontalDrift = [
            anchor("dig_a", x: 0.362, y: 0.81, w: 0.24, h: 0.025),
            anchor("dig_b", x: 0.318, y: 0.63, w: 0.24, h: 0.025),
        ]
        XCTAssertTrue(ChatFrameOverlap.match(prev, oppositeHorizontalDrift).isEmpty)

        let rescaledHeight = [
            anchor("dig_a", x: 0.34, y: 0.81, w: 0.24, h: 0.050),
            anchor("dig_b", x: 0.34, y: 0.63, w: 0.24, h: 0.025),
        ]
        XCTAssertTrue(ChatFrameOverlap.match(prev, rescaledHeight).isEmpty)

        let prevShort = [
            anchor("dig_a", x: 0.34, y: 0.76, w: 0.04, h: 0.025),
            anchor("dig_b", x: 0.34, y: 0.58, w: 0.24, h: 0.025),
        ]
        let doubledShortWidth = [
            anchor("dig_a", x: 0.34, y: 0.81, w: 0.075, h: 0.025),
            anchor("dig_b", x: 0.34, y: 0.63, w: 0.24, h: 0.025),
        ]
        XCTAssertTrue(ChatFrameOverlap.match(prevShort, doubledShortWidth).isEmpty)

        // Narrow anchor shifted completely off its previous horizontal span even within 0.030 edge delta.
        let prevNarrow = [
            anchor("dig_a", x: 0.340, y: 0.76, w: 0.025, h: 0.025),
            anchor("dig_b", x: 0.340, y: 0.58, w: 0.240, h: 0.025),
        ]
        let disjointNarrow = [
            anchor("dig_a", x: 0.365, y: 0.81, w: 0.025, h: 0.025),
            anchor("dig_b", x: 0.340, y: 0.63, w: 0.240, h: 0.025),
        ]
        XCTAssertTrue(ChatFrameOverlap.match(prevNarrow, disjointNarrow).isEmpty)

        // Tall-window thin lines reject a full-line vertical drift (0.010 > 0.008).
        let prevThin = [
            anchor("dig_a", x: 0.34, y: 0.70, w: 0.20, h: 0.010),
            anchor("dig_b", x: 0.34, y: 0.60, w: 0.20, h: 0.010),
        ]
        let driftedThin = [
            anchor("dig_a", x: 0.34, y: 0.75, w: 0.20, h: 0.010),
            anchor("dig_b", x: 0.34, y: 0.66, w: 0.20, h: 0.010),
        ]
        XCTAssertTrue(ChatFrameOverlap.match(prevThin, driftedThin).isEmpty)

        // Subnormal-scale width or height jumps cannot bypass ratio checks via small absolute diffs.
        let tinyBoxPrev = [
            anchor("dig_a", x: 0.34, y: 0.75, w: 0.001, h: 0.001),
            anchor("dig_b", x: 0.34, y: 0.55, w: 0.200, h: 0.025),
        ]
        let tinyBoxWide = [
            anchor("dig_a", x: 0.34, y: 0.80, w: 0.004, h: 0.001),
            anchor("dig_b", x: 0.34, y: 0.60, w: 0.200, h: 0.025),
        ]
        let tinyBoxTall = [
            anchor("dig_a", x: 0.34, y: 0.80, w: 0.001, h: 0.004),
            anchor("dig_b", x: 0.34, y: 0.60, w: 0.200, h: 0.025),
        ]
        XCTAssertTrue(ChatFrameOverlap.match(tinyBoxPrev, tinyBoxWide).isEmpty)
        XCTAssertTrue(ChatFrameOverlap.match(tinyBoxPrev, tinyBoxTall).isEmpty)
    }

    func testRejectsInvalidBoundsNonFiniteAndCorruptedFields() {
        let goodPrev = [anchor("dig_a", y: 0.75), anchor("dig_b", y: 0.55)]
        let goodCurr = [anchor("dig_a", y: 0.80), anchor("dig_b", y: 0.60)]

        let badRects: [CGRect] = [
            CGRect(x: .nan, y: 0.35, width: 0.20, height: 0.025),
            CGRect(x: 0.34, y: .infinity, width: 0.20, height: 0.025),
            CGRect(x: 0.34, y: 0.35, width: -.infinity, height: 0.025),
            CGRect(x: 0.34, y: 0.35, width: 0.20, height: .nan),
            .null,
            .infinite,
            .zero,
            CGRect(x: -0.01, y: 0.35, width: 0.20, height: 0.025),
            CGRect(x: 0.34, y: -0.01, width: 0.20, height: 0.025),
            CGRect(x: 0.85, y: 0.35, width: 0.20, height: 0.025),
            CGRect(x: 0.34, y: 0.99, width: 0.20, height: 0.025),
            CGRect(x: 0.34, y: 0.35, width: -0.10, height: 0.025),
            CGRect(x: 0.34, y: 0.35, width: 0.20, height: 0.0),
        ]
        for rect in badRects {
            let poisoned = goodPrev + [Anchor(key: "dig_bad", side: "peer", box: rect, actor: nil)]
            XCTAssertTrue(ChatFrameOverlap.match(poisoned, goodCurr).isEmpty, "Expected empty for rect \(rect)")
            XCTAssertTrue(ChatFrameOverlap.match(goodPrev, goodCurr + [Anchor(key: "dig_bad", side: "peer", box: rect, actor: nil)]).isEmpty)
        }

        // Non-top-to-bottom order (ascending Y or equal Y or overlapping centers).
        let bottomToTop = [anchor("dig_a", y: 0.55), anchor("dig_b", y: 0.75)]
        XCTAssertTrue(ChatFrameOverlap.match(bottomToTop, bottomToTop).isEmpty)

        let equalY = [anchor("dig_a", y: 0.60), anchor("dig_b", y: 0.60)]
        XCTAssertTrue(ChatFrameOverlap.match(equalY, equalY).isEmpty)

        let overlappingBoxes = [
            anchor("dig_a", y: 0.605, h: 0.030),
            anchor("dig_b", y: 0.595, h: 0.030),
        ]
        XCTAssertTrue(ChatFrameOverlap.match(overlappingBoxes, overlappingBoxes).isEmpty)

        // Invalid side, key, and contradictory actor sentinels.
        let badSide = [anchor("dig_a", side: "unknown", y: 0.75), anchor("dig_b", y: 0.55)]
        XCTAssertTrue(ChatFrameOverlap.match(badSide, badSide).isEmpty)

        let emptyKey = [anchor("   ", y: 0.75), anchor("dig_b", y: 0.55)]
        XCTAssertTrue(ChatFrameOverlap.match(emptyKey, emptyKey).isEmpty)

        let emptyActor = [anchor("dig_a", y: 0.75, actor: " "), anchor("dig_b", y: 0.55)]
        XCTAssertTrue(ChatFrameOverlap.match(emptyActor, emptyActor).isEmpty)

        let peerClaimingSelf = [anchor("dig_a", side: "peer", y: 0.75, actor: "self"), anchor("dig_b", y: 0.55)]
        XCTAssertTrue(ChatFrameOverlap.match(peerClaimingSelf, peerClaimingSelf).isEmpty)

        let selfClaimingPeer = [anchor("dig_a", side: "self", y: 0.75, actor: "peer"), anchor("dig_b", y: 0.55)]
        XCTAssertTrue(ChatFrameOverlap.match(selfClaimingPeer, selfClaimingPeer).isEmpty)
    }

    func testRejectsExcessiveInputSafely() {
        func makeFrame(count: Int, yShift: CGFloat) -> [Anchor] {
            let step: CGFloat = 0.80 / CGFloat(count)
            let h = step * 0.45
            return (0..<count).map { idx in
                let y = 0.90 - CGFloat(idx + 1) * step + yShift
                return anchor("dig_\(idx)", y: y, h: h)
            }
        }

        let boundedPrev = makeFrame(count: 128, yShift: 0.0)
        let boundedCurr = makeFrame(count: 128, yShift: 0.02)
        XCTAssertEqual(ChatFrameOverlap.match(boundedPrev, boundedCurr).count, 128)

        let oversizedPrev = makeFrame(count: 129, yShift: 0.0)
        let oversizedCurr = makeFrame(count: 129, yShift: 0.02)
        XCTAssertTrue(ChatFrameOverlap.match(oversizedPrev, oversizedCurr).isEmpty)

        let longKey = String(repeating: "a", count: 257)
        let oversizedKey = [anchor(longKey, y: 0.75), anchor("dig_b", y: 0.55)]
        XCTAssertTrue(ChatFrameOverlap.match(oversizedKey, oversizedKey).isEmpty)

        let longActor = String(repeating: "m", count: 257)
        let oversizedActor = [anchor("dig_a", y: 0.75, actor: longActor), anchor("dig_b", y: 0.55)]
        XCTAssertTrue(ChatFrameOverlap.match(oversizedActor, oversizedActor).isEmpty)
    }
}
