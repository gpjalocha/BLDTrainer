import XCTest
@testable import BLDTrainer

// Schedule tests: Layer-1 (raw executed stream), Layer-2 (native notation with
// per-row fallback), and chord fusion of parallel moves. Pure logic, no hardware.

final class ReconstructionScheduleTests: XCTestCase {

    typealias M = CubeRenderModel

    private let moves = ["R", "U", "R'", "U'", "F2", "D'", "L2", "B", "R", "U2"]
    // Increasing times with a deliberate long pause before "B" (index 7).
    private let times = [1.00, 1.12, 1.25, 1.34, 1.50, 1.61, 1.80, 2.60, 2.71, 2.80]

    private func inverse(_ token: String) -> String {
        guard let t = M.parse(token) else { return token }
        let a = 4 - t.amount
        return String(t.base) + (a == 1 ? "" : a == 2 ? "2" : "'")
    }

    /// A schedule whose scramble is the inverse of `moves`, so replaying solves.
    private func makeSchedule(analysis: [AnalyzedAlg] = []) -> ReconstructionSchedule {
        let scramble = M.apply(M.solved(), sequence: moves.reversed().map(inverse))
        return ReconstructionSchedule.build(rawMoves: moves, rawTimes: times,
                                            analysis: analysis, scramble: scramble)
    }

    func testMonotonic() {
        let s = makeSchedule()
        let t = s.moves.map(\.time)
        XCTAssertEqual(t, t.sorted())
        XCTAssertEqual(s.moves.count, moves.count)
    }

    func testReplayEndsSolved() {
        let s = makeSchedule()
        XCTAssertEqual(s.settledState(at: s.finishTime + 1), M.solved())
        XCTAssertEqual(s.stateAt(s.finishTime + 1).state, M.solved())
        XCTAssertTrue(s.stateAt(s.finishTime + 1).turning.isEmpty)
    }

    func testStateBeforeFirstMoveIsScramble() {
        let s = makeSchedule()
        // Before the first move's animation window opens: pure scramble, no turn.
        let before = s.stateAt(s.moves[0].animStart - 0.001)
        XCTAssertEqual(before.state, s.scramble)
        XCTAssertTrue(before.turning.isEmpty)
        // Inside the window (just before completion) the first move is animating.
        XCTAssertEqual(s.stateAt(s.moves[0].time - 0.001).turning.count, 1)
        // At its completion time it's fully applied.
        XCTAssertEqual(s.settledState(at: s.moves[0].time),
                       M.apply(s.scramble, token: moves[0]))
    }

    func testMidMoveHasOneInFlightTurn() {
        let s = makeSchedule()
        // Halfway through move index 3 ("U'").
        let m = s.moves[3]
        let t = m.animStart + m.duration / 2
        let seek = s.stateAt(t)
        XCTAssertEqual(seek.turning.count, 1, "exactly one move should be animating")
        // Moves 0..<3 are fully applied; move 3 is not yet complete.
        let expected = M.apply(s.scramble, sequence: Array(moves[0..<3]))
        XCTAssertEqual(seek.state, expected)
        XCTAssertEqual(s.settledState(at: t), expected)
    }

    func testPauseIsNotAnimatedAcross() {
        // The long gap before "B" (index 7) must be capped, not a 0.8 s turn.
        let s = makeSchedule()
        XCTAssertEqual(s.moves[7].duration, ReconstructionSchedule.maxDuration, accuracy: 1e-9)
        // A burst move stays short (its own small gap).
        XCTAssertLessThanOrEqual(s.moves[2].duration, ReconstructionSchedule.maxDuration)
    }

    func testAlgIndexTagging() {
        // Two algs partitioning the raw stream: [0..5) and [5..10).
        let a0 = AnalyzedAlg(type: .mistake, moves: Array(moves[0..<5]),
                             startTime: 1.0, endTime: 1.61,
                             canceledMoves: nil, rawIndices: [0, 1, 2, 3, 4])
        let a1 = AnalyzedAlg(type: .mistake, moves: Array(moves[5..<10]),
                             startTime: 1.61, endTime: 2.80,
                             canceledMoves: nil, rawIndices: [5, 6, 7, 8, 9])
        let s = makeSchedule(analysis: [a0, a1])
        XCTAssertEqual(s.moves[0].algIndex, 0)
        XCTAssertEqual(s.moves[4].algIndex, 0)
        XCTAssertEqual(s.moves[5].algIndex, 1)
        XCTAssertEqual(s.moves[9].algIndex, 1)
    }

    func testEachMoveCoversItsRawIndex() {
        let s = makeSchedule()
        for (i, m) in s.moves.enumerated() { XCTAssertEqual(m.rawIndices, [i]) }
    }

    // MARK: Chords (parallel moves)

    private func chordSchedule(_ mv: [String], _ tm: [Double]) -> ReconstructionSchedule {
        let scr = M.apply(M.solved(), sequence: mv.reversed().map(inverse))
        return ReconstructionSchedule.build(rawMoves: mv, rawTimes: tm, scramble: scr)
    }

    func testParallelMovesAnimateTogether() {
        // U and D' turned in one motion: disjoint layers, ~10 ms apart → one chord.
        let s = chordSchedule(["U", "D'"], [1.00, 1.01])
        XCTAssertEqual(s.moves[0].chordId, s.moves[1].chordId, "parallel moves share a chord")
        XCTAssertEqual(s.moves[0].time, s.moves[1].time, "chord members complete together")
        XCTAssertEqual(s.moves[0].animStart, s.moves[1].animStart)
        // Mid-window BOTH animate simultaneously (the bug was the 2nd snapping).
        let t = s.moves[0].animStart + s.moves[0].duration / 2
        XCTAssertEqual(s.stateAt(t).turning.count, 2, "both parallel moves animate at once")
        XCTAssertEqual(s.settledState(at: 2), M.solved())
    }

    func testNonDisjointCloseMovesDoNotChord() {
        // R then U ~10 ms apart share the UFR corner cubies → genuinely sequential.
        let s = chordSchedule(["R", "U"], [1.00, 1.01])
        XCTAssertNotEqual(s.moves[0].chordId, s.moves[1].chordId)
        let t = s.moves[0].animStart + s.moves[0].duration / 2
        XCTAssertEqual(s.stateAt(t).turning.count, 1, "only one of R/U animates at a time")
    }

    func testDisjointButSlowMovesDoNotChord() {
        // R then L a full 0.2 s apart: disjoint layers but clearly ordered.
        let s = chordSchedule(["R", "L"], [1.00, 1.20])
        XCTAssertNotEqual(s.moves[0].chordId, s.moves[1].chordId)
    }

    // MARK: Native build (Layer 2)

    func testNativeBuildRendersSliceTokens() {
        // A row whose native tokens (incl. a slice) reproduce its raw transition is
        // rendered natively — the slice base survives into the schedule.
        let seq = ["M", "U", "M'", "U'"]
        let scr = M.apply(M.solved(), sequence: seq.reversed().map(inverse))
        let row = ReconstructionSchedule.NativeRow(
            rawMoves: seq, rawTimes: [1.0, 1.1, 1.2, 1.3], rawIndices: [0, 1, 2, 3],
            algIndex: 0, nativeTokens: seq)
        let s = ReconstructionSchedule.buildNative(rows: [row], scramble: scr, memoTime: 0.9)!
        XCTAssertEqual(s.moves.map(\.base), ["M", "U", "M", "U"])
        XCTAssertEqual(s.settledState(at: s.finishTime + 1), M.solved())
    }

    func testNativeBuildFallsBackWhenNativeMismatches() {
        // Native tokens that DON'T reproduce the raw transition are ignored; the raw
        // outer move renders instead, keeping its blame index.
        let row = ReconstructionSchedule.NativeRow(
            rawMoves: ["R"], rawTimes: [1.0], rawIndices: [7],
            algIndex: 0, nativeTokens: ["M"])   // M ≠ R (M moves centers)
        let scr = M.apply(M.solved(), token: inverse("R"))
        let s = ReconstructionSchedule.buildNative(rows: [row], scramble: scr, memoTime: 0.9)!
        XCTAssertEqual(s.moves.map(\.base), ["R"], "mismatched native falls back to raw")
        XCTAssertEqual(s.moves[0].rawIndices, [7], "fallback keeps the blame index")
        XCTAssertEqual(s.settledState(at: 2), M.solved())
    }

    /// The `x R x'` fixture (== R as a state, so native is accepted) used by the
    /// rotation-keyframe tests below.
    private func regripSchedule() -> ReconstructionSchedule {
        let row = ReconstructionSchedule.NativeRow(
            rawMoves: ["R"], rawTimes: [1.0], rawIndices: [0],
            algIndex: 0, nativeTokens: ["x", "R", "x'"])
        let scr = M.apply(M.solved(), token: inverse("R"))
        return ReconstructionSchedule.buildNative(rows: [row], scramble: scr, memoTime: 0.9)!
    }

    func testRotationKeyframeGetsConstantWindow() {
        // Each rotation is an animated regrip keyframe with its own constant
        // `rotationDuration` window. The tight pause around R can't fit one, so R
        // is pushed past the first regrip's window (and stays visible) instead of
        // the regrip snapping instantaneously.
        let s = regripSchedule()
        XCTAssertEqual(s.moves.map(\.base), ["x", "R", "x"])
        XCTAssertEqual(s.moves.map(\.isRotation), [true, false, true])
        let rot = ReconstructionSchedule.rotationDuration
        XCTAssertEqual(s.moves[0].duration, rot, accuracy: 1e-9)
        XCTAssertEqual(s.moves[2].duration, rot, accuracy: 1e-9)
        XCTAssertGreaterThanOrEqual(s.moves[1].animStart, s.moves[0].time - 1e-9,
                                    "R's window opens only after the regrip completes")
        XCTAssertGreaterThanOrEqual(s.moves[1].duration,
                                    ReconstructionSchedule.minDuration - 1e-9)
        // The trailing rotation extends the timeline: playback must reach its end.
        XCTAssertGreaterThanOrEqual(s.finishTime, s.moves[2].time - 1e-9)
        XCTAssertEqual(s.settledState(at: s.finishTime + 1), M.solved())
    }

    func testRotationAnimatesWholeCubeSineEased() {
        // Mid-regrip the WHOLE cube (all 26 cubies) is in flight, and the angle is
        // sine-eased: a quarter of the way through the window the swept angle is
        // (1 − cos(π/4))/2 of the full quarter turn, well short of the linear 25 %.
        let s = regripSchedule()
        let m = s.moves[0]
        let seek = s.stateAt(m.animStart + m.duration / 4)
        XCTAssertEqual(seek.turning.count, 1)
        XCTAssertEqual(seek.turning[0].layer.count, 26, "a regrip turns every cubie")
        let eased = (1 - cos(Double.pi * 0.25)) / 2
        XCTAssertEqual(seek.turning[0].angle, -Double.pi / 2 * eased, accuracy: 1e-9)
        // And it still converges to the exact discrete state at the window's end.
        XCTAssertEqual(s.settledState(at: m.time),
                       M.apply(s.scramble, token: "x"))
    }

    func testRotationAnchorsToNextMoveAcrossLongPause() {
        // R … long pause … x U x' (== F). With pause to spare the regrip anchors to
        // END exactly when U's animation window opens, and U keeps its real time —
        // the rotation borrows from the pause, never from the moves.
        let row = ReconstructionSchedule.NativeRow(
            rawMoves: ["R", "F"], rawTimes: [1.0, 3.0], rawIndices: [0, 1],
            algIndex: 0, nativeTokens: ["R", "x", "U", "x'"])
        let scr = M.apply(M.solved(), sequence: ["F'", "R'"])
        let s = ReconstructionSchedule.buildNative(rows: [row], scramble: scr, memoTime: 0.9)!
        XCTAssertEqual(s.moves.map(\.isRotation), [false, true, false, true])
        XCTAssertEqual(s.moves[0].time, 1.0, accuracy: 1e-9)
        XCTAssertEqual(s.moves[1].duration, ReconstructionSchedule.rotationDuration,
                       accuracy: 1e-9)
        XCTAssertEqual(s.moves[1].time, s.moves[2].animStart, accuracy: 1e-9,
                       "regrip completes exactly as the next move's window opens")
        XCTAssertEqual(s.moves[2].time, 3.0, accuracy: 1e-9,
                       "the real move keeps its real timestamp")
        XCTAssertEqual(s.settledState(at: s.finishTime + 1), M.solved())
    }

    /// A cancelled seam whose two halves are wides/slices leaves each row a bookkeeping
    /// rotation (`… x'` | `x …`). The card combines those away, but the player keeps each
    /// row's own tokens (they must reproduce that row's raw transition or its slices drop to
    /// their wire components), so the pair used to reach the schedule as two regrip keyframes
    /// — half a second of the cube spinning away and straight back, which the hands never did.
    /// Field capture (the reported solve): `R U R' U' M' U R U' r'` then
    /// `r U' R U M U' R' U R'` with the seam's `L`/`L'` cancelled and an `R' R` taken back at
    /// the start of the second alg.
    func testAdjacentCancellingRegripsAreDropped() {
        let raw0 = ["R", "U", "R'", "U'", "L", "R'", "F", "R", "F'"]
        let raw1 = ["R'", "R", "F'", "R", "F", "L'", "L", "L'", "R", "U'", "R'", "U", "R'"]
        let times0 = [7.70, 7.75, 7.84, 7.93, 8.02, 8.02, 8.18, 8.23, 8.29]
        let times1 = [8.51, 8.96, 9.17, 9.29, 9.37, 9.49, 9.62, 9.74,
                      9.92, 9.93, 10.07, 10.11, 10.24]
        let scr = M.apply(M.solved(), sequence: (raw0 + raw1).reversed().map(inverse))
        let rows = [
            ReconstructionSchedule.NativeRow(
                rawMoves: raw0, rawTimes: times0, rawIndices: Array(raw0.indices),
                algIndex: 0,
                nativeTokens: ["R", "U", "R'", "U'", "M'", "U", "R", "U'", "x'"]),
            ReconstructionSchedule.NativeRow(
                rawMoves: raw1, rawTimes: times1,
                rawIndices: Array(raw0.count ..< raw0.count + raw1.count),
                algIndex: 1,
                nativeTokens: ["R'", "R", "x", "U'", "R", "U", "M",
                               "L", "L'", "U'", "R'", "U", "R'"]),
        ]
        let s = ReconstructionSchedule.buildNative(rows: rows, scramble: scr, memoTime: 7.0)!
        XCTAssertFalse(s.moves.contains { $0.isRotation },
                       "the seam's x'/x pair never happened: \(s.moves.map { String($0.base) })")
        XCTAssertEqual(s.moves.filter { $0.base == "M" }.count, 2,
                       "both rows still replay natively, so the slices survive")
        XCTAssertEqual(s.settledState(at: s.finishTime + 1), M.solved())
    }

    /// The moves a dropped rotation pair swallows have to come out on the face they really
    /// turned: inside an `x'` … `x` pair a written `F` is physically the U layer
    /// (`x' F F' x == U U'`), so dropping the rotations without relabeling would animate the
    /// wrong layer — the pair's whole point is that the cube never moved.
    func testDroppedRegripPairRelabelsTheWindowItSwallows() {
        func rot(_ base: Character, _ amount: Int) -> ScheduledMove {
            ScheduledMove(base: base, amount: amount, time: 2, animStart: 2,
                          isRotation: true, algIndex: 0, rawIndices: [])
        }
        func move(_ base: Character, _ amount: Int, _ t: Double) -> ScheduledMove {
            ScheduledMove(base: base, amount: amount, time: t, animStart: t - 0.05,
                          isRotation: false, algIndex: 0, rawIndices: [])
        }
        let input = [move("R", 1, 1.0), rot("x", 3),
                     move("F", 1, 2.0), move("F", 3, 2.1),
                     rot("x", 1), move("U", 1, 3.0)]
        let out = ReconstructionSchedule.dropCancellingRotations(input)
        func tokens(_ ms: [ScheduledMove]) -> [String] {
            ms.map { String($0.base) + ($0.amount == 2 ? "2" : $0.amount == 3 ? "'" : "") }
        }
        XCTAssertEqual(tokens(out), ["R", "U", "U'", "U"])
        XCTAssertEqual(M.apply(M.solved(), sequence: tokens(out)),
                       M.apply(M.solved(), sequence: tokens(input)),
                       "the rewrite must not change what the replay does")
        XCTAssertEqual(out.map(\.time), [1.0, 2.0, 2.1, 3.0], "timing is untouched")
    }

    /// A rotation pair with a real move between them stays — the moves it wraps are the frame
    /// the following tokens were written in, not a detour.
    func testRegripPairAroundRealMovesIsKept() {
        let s = regripSchedule()           // x R x'
        XCTAssertEqual(s.moves.map(\.isRotation), [true, false, true])
    }

    func testPlainMoveBeforeCollapseKeepsOwnTimestamp() {
        // Regression: a plain 1:1 move preceding a collapsed token must keep its OWN
        // raw timestamp — the old proportional mapping shifted it forward onto the
        // next raw time (the "starts from 7.96 instead of 7.82" bug). Native [U, R2]
        // spans [1, 2] summing to the 3 raw events, so times map in order.
        let row = ReconstructionSchedule.NativeRow(
            rawMoves: ["U", "R", "R"], rawTimes: [1.00, 1.10, 1.20], rawIndices: [0, 1, 2],
            algIndex: 0, nativeTokens: ["U", "R2"])       // U R R == U R2
        let scr = M.apply(M.solved(), sequence: ["R2", "U'"])
        let s = ReconstructionSchedule.buildNative(rows: [row], scramble: scr, memoTime: 0.9)!
        XCTAssertEqual(s.moves.map(\.base), ["U", "R"])
        XCTAssertEqual(s.moves[0].time, 1.00, accuracy: 1e-9, "plain U keeps its own raw time")
        XCTAssertEqual(s.moves[1].time, 1.20, accuracy: 1e-9, "R2 lands on the later raw time")
        XCTAssertEqual(s.settledState(at: 2), M.solved())
    }

    func testWideSpansOneRawMoveNotTwo() {
        // A wide (r/l/u/d/f/b) is "outer face + whole-cube rotation" with the rotation
        // dropped, so it maps to ONE raw move — not two. `l x == R`, so native
        // [l, x, D2] reproduces raw [R, D, D]; the wide `l` must take R's time (1.0),
        // and D2 the later of the two D's (1.2). The old wide=2 span mis-summed and
        // fell through to proportional timing, shifting `l` onto D's time.
        let row = ReconstructionSchedule.NativeRow(
            rawMoves: ["R", "D", "D"], rawTimes: [1.00, 1.10, 1.20], rawIndices: [0, 1, 2],
            algIndex: 0, nativeTokens: ["l", "x", "D2"])
        let scr = M.apply(M.solved(), sequence: ["D'", "D'", "R'"])
        let s = ReconstructionSchedule.buildNative(rows: [row], scramble: scr, memoTime: 0.9)!
        XCTAssertEqual(s.moves.map(\.base), ["l", "x", "D"])
        XCTAssertEqual(s.moves.map(\.isRotation), [false, true, false])
        XCTAssertEqual(s.moves[0].time, 1.00, accuracy: 1e-9, "wide takes its single raw move's time")
        // (Under the old wide=2 mis-span, proportional timing shifted `l` to 1.10.)
        // The x regrip between l and D2 is an animated keyframe the 0.2 s pause
        // can't fit, so D2 is pushed just past the rotation's window instead of
        // keeping its raw 1.20.
        XCTAssertEqual(s.moves[2].time,
                       s.moves[1].time + ReconstructionSchedule.minDuration,
                       accuracy: 1e-9)
        XCTAssertEqual(s.moves[2].amount, 2)
        XCTAssertEqual(s.settledState(at: s.finishTime + 1), M.solved())
    }

    func testNativeCollapsedTokenOwnsLaterTimestamp() {
        // Two raw moves (R R) collapsing to one native token (R2): the single token
        // owns both raw times and completes at the LATER one — the generalized
        // "pick the higher timestamp" rule for a slice built from two components.
        let row = ReconstructionSchedule.NativeRow(
            rawMoves: ["R", "R"], rawTimes: [2.00, 2.02], rawIndices: [3, 4],
            algIndex: 0, nativeTokens: ["R2"])   // R R == R2, so native is accepted
        let s = ReconstructionSchedule.buildNative(rows: [row], scramble: M.apply(M.solved(), token: "R2"),
                                                   memoTime: 1.9)!
        XCTAssertEqual(s.moves.map(\.base), ["R"])
        XCTAssertEqual(s.moves[0].amount, 2)
        XCTAssertEqual(s.moves[0].time, 2.02, accuracy: 1e-9, "collapsed token takes the max raw time")
        XCTAssertEqual(s.settledState(at: 3), M.solved())
    }

    // MARK: Half-turn direction (doubleReversed)

    /// A single-row native schedule whose fixture is first sanity-checked: the native
    /// tokens must reproduce the raw transition, or buildNative silently falls back
    /// to raw and the direction assertions test nothing.
    private func directionSchedule(raw: [String], native: [String]) -> ReconstructionSchedule {
        XCTAssertEqual(M.apply(M.solved(), sequence: native),
                       M.apply(M.solved(), sequence: raw),
                       "test fixture: native \(native) ≠ raw \(raw)")
        let row = ReconstructionSchedule.NativeRow(
            rawMoves: raw, rawTimes: raw.indices.map { 1.0 + Double($0) * 0.3 },
            rawIndices: Array(raw.indices), algIndex: 0, nativeTokens: native)
        return ReconstructionSchedule.buildNative(rows: [row], scramble: M.solved(),
                                                  memoTime: 0.5)!
    }

    private func half(_ base: Character, in s: ReconstructionSchedule) -> ScheduledMove? {
        s.moves.first { $0.base == base && $0.amount == 2 }
    }

    /// Field bug: an `R2` after an `E'` in the same row arrives on the wire as `B' B'`
    /// (the slice drifted the hardware frame). Hands turned `R' R'`, so the half-turn
    /// must animate reversed — the un-relabeled window read as a foreign axis, net 0,
    /// and silently kept the default CW sense (rendered `R R`).
    func testHalfTurnDirectionUnderCrossAxisDrift() {
        // Physical E' R' R' E R: E' → U' D, hands R' R' report as B' B',
        // E undoes the drift (U D'), the final R is back on-frame.
        let s = directionSchedule(raw: ["U'", "D", "B'", "B'", "U", "D'", "R"],
                                  native: ["E'", "R2", "E", "R"])
        XCTAssertTrue(s.moves.contains { $0.base == "E" }, "native tokens were not used")
        let r2 = half("R", in: s)
        XCTAssertNotNil(r2)
        XCTAssertEqual(r2?.doubleReversed, true,
                       "R2 executed as B' B' under E' drift must animate as R' R'")
    }

    /// No drift: an outer half-turn follows the hands' direction directly.
    func testOuterHalfTurnDirectionNoDrift() {
        XCTAssertEqual(half("R", in: directionSchedule(raw: ["R", "R"],
                                                       native: ["R2"]))?.doubleReversed, false)
        XCTAssertEqual(half("R", in: directionSchedule(raw: ["R'", "R'"],
                                                       native: ["R2"]))?.doubleReversed, true)
    }

    /// Slice doubles keep the inverted-sign rule (a slice's compensation net is
    /// opposite to its own sign): M M arrives as R L' R L' and is the DEFAULT sense;
    /// M' M' (R' L R' L) is reversed. The trailing x2 balances the row so the native
    /// tokens verify (a bare M2 differs from its compensation by a whole-cube x2).
    func testSliceHalfTurnDirection() {
        XCTAssertEqual(half("M", in: directionSchedule(raw: ["R", "L'", "R", "L'"],
                                                       native: ["M2", "x2"]))?.doubleReversed, false)
        XCTAssertEqual(half("M", in: directionSchedule(raw: ["R'", "L", "R'", "L"],
                                                       native: ["M2", "x2"]))?.doubleReversed, true)
    }

    // MARK: Minimum-gap spacing

    func testTooCloseSequentialMovesGetSpaced() {
        // R then U only 0.01 s apart share the UFR corner → sequential, not a chord.
        // Without spacing the U would render over 0.01 s (a "light-speed" flash);
        // enforceMinGap pushes it to R + minDuration so it stays visible.
        let s = chordSchedule(["R", "U"], [1.00, 1.01])
        XCTAssertNotEqual(s.moves[0].chordId, s.moves[1].chordId)
        XCTAssertGreaterThanOrEqual(
            s.moves[1].time - s.moves[0].time,
            ReconstructionSchedule.minDuration - 1e-9,
            "second move is pushed at least minDuration past the first")
        XCTAssertEqual(s.settledState(at: 3), M.solved(), "spacing never changes the outcome")
    }

    func testChordMembersStayTogetherAfterSpacing() {
        // A genuine parallel pair (U D', disjoint, 0.01 s apart) must keep sharing one
        // instant — spacing only widens gaps BETWEEN chords, never within one.
        let s = chordSchedule(["U", "D'"], [1.00, 1.01])
        XCTAssertEqual(s.moves[0].chordId, s.moves[1].chordId)
        XCTAssertEqual(s.moves[0].time, s.moves[1].time, accuracy: 1e-9)
    }

    func testSpacingDoesNotDriftPastRealPauses() {
        // A tight R U cluster followed by a real pause: the pushed U must snap back so
        // the later move keeps its own (real) timestamp — no accumulated drift.
        let s = chordSchedule(["R", "U", "R'"], [1.00, 1.01, 2.00])
        XCTAssertEqual(s.moves[2].time, 2.00, accuracy: 1e-9,
                       "the move after the pause keeps its real time")
        XCTAssertEqual(s.moves.map(\.time), s.moves.map(\.time).sorted(),
                       "times stay non-decreasing")
    }
}
