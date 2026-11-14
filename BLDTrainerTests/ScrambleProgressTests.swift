import XCTest
@testable import BLDTrainer

final class ScrambleProgressTests: XCTestCase {

    func testInOrderMatch() {
        let progress = ScrambleProgressEvaluator.evaluate(
            scrambleMoves: ["R", "L"],
            cubeMoves: ["R", "L"]
        )
        XCTAssertEqual(progress.status, .scrambled)
        XCTAssertEqual(progress.tokenStates, [.matched, .matched])
        XCTAssertTrue(progress.correctionMoves.isEmpty)
    }

    func testSwappedOppositeFacePairIsNotAFix() {
        // Scramble says "R L" but the user, correctly, did "L R" — these commute, so this
        // should NOT be reported as a divergence needing a fix.
        let progress = ScrambleProgressEvaluator.evaluate(
            scrambleMoves: ["R", "L"],
            cubeMoves: ["L", "R"]
        )
        XCTAssertEqual(progress.status, .scrambled)
        XCTAssertEqual(progress.tokenStates, [.matched, .matched])
        XCTAssertTrue(progress.correctionMoves.isEmpty)
    }

    func testSwappedPairOnlyFirstHalfDoneIsPendingNotFix() {
        // User has only done "L" so far (the second half of the swappable "R L" pair, done
        // first). This must not be reported as a divergence/fix — it's recognized in advance
        // as the swap's second half, leaving "R" as the only move still pending.
        let progress = ScrambleProgressEvaluator.evaluate(
            scrambleMoves: ["R", "L", "U"],
            cubeMoves: ["L"]
        )
        XCTAssertEqual(progress.status, .noFix)
        XCTAssertEqual(progress.tokenStates, [.pending, .matched, .pending])
        XCTAssertTrue(progress.correctionMoves.isEmpty)
    }

    func testSwappedPairWithGenuineWrongSecondMoveIsAFix() {
        let progress = ScrambleProgressEvaluator.evaluate(
            scrambleMoves: ["R", "L", "U"],
            cubeMoves: ["L", "D"]
        )
        XCTAssertEqual(progress.status, .fix)
    }

    func testNonCommutingFacesAreNotTreatedAsSwappable() {
        // R and U are on different axes but don't simply commute as a swap-pair in this
        // evaluator's sense (not opposite faces) — doing them out of order is a real divergence.
        let progress = ScrambleProgressEvaluator.evaluate(
            scrambleMoves: ["R", "U"],
            cubeMoves: ["U", "R"]
        )
        XCTAssertEqual(progress.status, .fix)
    }

    func testDoubleTurnMatchedThenOverTurnedGoesBackToPending() {
        // Reported bug (part 1): "D2 U" — user does D2 (matched), then D2 *again*. Four D
        // quarter-turns net to identity, so the "D2" token must fall back to pending, NOT stay
        // green with a spurious "Fix: D2".
        let progress = ScrambleProgressEvaluator.evaluate(
            scrambleMoves: ["D2", "U"],
            cubeMoves: ["D", "D", "D", "D"]
        )
        XCTAssertEqual(progress.status, .noFix)
        XCTAssertEqual(progress.tokenStates, [.pending, .pending])
        XCTAssertTrue(progress.correctionMoves.isEmpty)
    }

    func testCommutingSingleProceedsWhileEarlierDoubleUndone() {
        // Reported bug (part 2): after over-turning "D2" back to identity, doing the next move
        // "U" must turn "U" green and leave "D2" pending (U commutes with the undone D2) — the old
        // matcher wrongly reported "Fix: U'".
        let progress = ScrambleProgressEvaluator.evaluate(
            scrambleMoves: ["D2", "U"],
            cubeMoves: ["D", "D", "D", "D", "U"]
        )
        XCTAssertEqual(progress.status, .noFix)
        XCTAssertEqual(progress.tokenStates, [.pending, .matched])
        XCTAssertTrue(progress.correctionMoves.isEmpty)
    }

    func testDoubleAxisGroupCanBeCompletedOutOfOrder() {
        // Same "D2 U" group finished as U then D2 — fully matched, no fix.
        let progress = ScrambleProgressEvaluator.evaluate(
            scrambleMoves: ["D2", "U"],
            cubeMoves: ["U", "D", "D"]
        )
        XCTAssertEqual(progress.status, .scrambled)
        XCTAssertEqual(progress.tokenStates, [.matched, .matched])
        XCTAssertTrue(progress.correctionMoves.isEmpty)
    }

    func testHalfDoneDoubleIsPartial() {
        let progress = ScrambleProgressEvaluator.evaluate(
            scrambleMoves: ["D2", "U"],
            cubeMoves: ["D"]
        )
        XCTAssertEqual(progress.status, .noFix)
        XCTAssertEqual(progress.tokenStates, [.partial, .pending])
        XCTAssertTrue(progress.correctionMoves.isEmpty)
    }

    func testStrayMoveAfterFullyScrambledIsAFix() {
        let progress = ScrambleProgressEvaluator.evaluate(
            scrambleMoves: ["R"],
            cubeMoves: ["R", "F"]
        )
        XCTAssertEqual(progress.status, .fix)
        XCTAssertEqual(progress.tokenStates, [.matched])
        XCTAssertEqual(progress.correctionMoves, ["F'"])
    }

    func testWrongMovesCorrectionIsCompressedAcrossCommutingFaces() {
        // Scramble is "F2" but the user does U D U D U — a genuine divergence. The suggested fix
        // must compress across the commuting U/D faces to "U D2", not the raw "U' D' U' D' U'".
        let progress = ScrambleProgressEvaluator.evaluate(
            scrambleMoves: ["F2"],
            cubeMoves: ["U", "D", "U", "D", "U"]
        )
        XCTAssertEqual(progress.status, .fix)
        XCTAssertEqual(progress.correctionMoves, ["U", "D2"])
    }

    func testCanonicalizedInverseCancelsSameFaceAcrossSameAxis() {
        // Strays that the old adjacent-only merge rendered as "D2 U2 D2" must collapse to "U2":
        // the two D2s cancel through the intervening (commuting) U2.
        XCTAssertEqual(
            ScrambleProgressEvaluator.canonicalizedInverse(of: ["D", "D", "U", "U", "D", "D"]),
            ["U2"]
        )
        // The documented classic case still holds.
        XCTAssertEqual(
            ScrambleProgressEvaluator.canonicalizedInverse(of: ["L", "L", "U", "B", "B"]),
            ["B2", "U'", "L2"]
        )
    }

    func testReducedCombinesAndCancelsAcrossCommutingMoves() {
        typealias E = ScrambleProgressEvaluator
        XCTAssertEqual(E.reduced(["D", "D"]), ["D2"])                 // same face → double
        XCTAssertEqual(E.reduced(["D", "D'"]), [])                    // inverse → gone
        XCTAssertEqual(E.reduced(["D2", "D"]), ["D'"])               // D2 + D = D'
        XCTAssertEqual(E.reduced(["U2", "D", "U'"]), ["U", "D"])     // merge U across the commuting D
        XCTAssertEqual(E.reduced(["U2", "D", "U2"]), ["D"])          // U2+U2 cancels, D remains
        XCTAssertEqual(E.reduced(["F", "F", "U", "U'", "U"]), ["F2", "U"]) // mistake-and-correct collapses
        // A long residue array (of the kind seen in the wild) collapses to a handful of moves.
        XCTAssertEqual(
            E.reduced(["D", "D", "D", "D", "D", "D"]),               // six D quarter-turns = D2
            ["D2"]
        )
    }

    func testSwappedAxisPairFollowedByMoreScramble() {
        // The reported real-world case: "R L" in the scramble, performed as "L R", with more
        // scramble afterwards — the swap must not cause a spurious "Fix" further down the line.
        let progress = ScrambleProgressEvaluator.evaluate(
            scrambleMoves: ["R", "L", "U", "D2"],
            cubeMoves: ["L", "R", "U"]
        )
        XCTAssertEqual(progress.status, .noFix)
        XCTAssertEqual(progress.tokenStates, [.matched, .matched, .matched, .pending])
        XCTAssertTrue(progress.correctionMoves.isEmpty)
    }
}
