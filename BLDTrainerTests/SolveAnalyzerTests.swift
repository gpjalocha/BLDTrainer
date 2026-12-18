import XCTest
@testable import BLDTrainer

// MARK: - Helpers

private func syntheticTimes(for moves: [String]) -> [Double] {
    moves.indices.map { Double($0) }
}

private func parseMoves(_ s: String) -> [String] {
    s.split(separator: " ").map(String.init)
}

private let faceLetters = ["U", "R", "F", "D", "L", "B"]
private let powerSuffix  = ["", "2", "'"]

private func toMoveStrings(_ moves: [(face: Int, power: Int)]) -> [String] {
    moves.map { faceLetters[$0.face] + powerSuffix[$0.power] }
}

private func solveMoves(for state: CubeState) -> [String] {
    toMoveStrings(CubeSolver.solve(state))
}

// MARK: - SolveAnalyzerTests

final class SolveAnalyzerTests: XCTestCase {

    private func analyze(_ s: String) -> [AnalyzedAlg] {
        let m = parseMoves(s)
        return SolveAnalyzer.analyze(moves: m, times: syntheticTimes(for: m))
    }

    // MARK: - Core regression: no spurious cancel on clean alg boundaries

    /// Two consecutive corner 3-cycles with no shared/cancelled moves must produce
    /// 2 results, both with canceledMoves == nil.
    func testTwoCornerCyclesNoCancelledMoves() throws {
        let pairs = BLDPairGenerator.generateAllPairs(type: .corner, buffer: "UFR", count: 2)
        guard pairs.count >= 2 else { throw XCTSkip("generateAllPairs returned < 2 pairs") }

        let states = BLDPairGenerator.expectedStates(type: .corner, buffer: "UFR", pairs: Array(pairs.prefix(2)))
        guard states.count == 2 else { throw XCTSkip("Could not build states for these pairs") }

        let alg1 = solveMoves(for: states[0])
        let alg2 = solveMoves(for: states[1])
        guard !alg1.isEmpty, !alg2.isEmpty else { throw XCTSkip("CubeSolver returned empty") }

        let combined = alg1 + alg2
        let result = SolveAnalyzer.analyze(moves: combined, times: syntheticTimes(for: combined))

        XCTAssertEqual(result.count, 2, "expected 2 results, got \(result.count)")
        guard result.count >= 1 else { return }
        XCTAssertNil(result[0].canceledMoves, "First alg must have no cancel")
        guard result.count >= 2 else { return }
        XCTAssertNil(result[1].canceledMoves, "Second alg must have no cancel")
    }

    func testTwoEdgeCyclesNoCancelledMoves() throws {
        let pairs = BLDPairGenerator.generateAllPairs(type: .edge, buffer: "UF", count: 2)
        guard pairs.count >= 2 else { throw XCTSkip("generateAllPairs returned < 2 pairs") }

        let states = BLDPairGenerator.expectedStates(type: .edge, buffer: "UF", pairs: Array(pairs.prefix(2)))
        guard states.count == 2 else { throw XCTSkip("Could not build states") }

        let alg1 = solveMoves(for: states[0])
        let alg2 = solveMoves(for: states[1])
        guard !alg1.isEmpty, !alg2.isEmpty else { throw XCTSkip("CubeSolver returned empty") }

        let combined = alg1 + alg2
        let result = SolveAnalyzer.analyze(moves: combined, times: syntheticTimes(for: combined))

        XCTAssertEqual(result.count, 2,
            "Two clean edge comms (\(alg1) | \(alg2)) → expected 2, got \(result.count): \(result.map { "\($0.type)" })")
        guard result.count >= 1 else { return }
        XCTAssertNil(result[0].canceledMoves, "First alg: no cancel expected")
        guard result.count >= 2 else { return }
        XCTAssertNil(result[1].canceledMoves, "Second alg: no cancel expected")
    }

    func testThreeCornerCyclesNoCancelledMoves() throws {
        let pairs = BLDPairGenerator.generateAllPairs(type: .corner, buffer: "UFR", count: 3)
        guard pairs.count >= 3 else { throw XCTSkip("generateAllPairs returned < 3 pairs") }

        let states = BLDPairGenerator.expectedStates(type: .corner, buffer: "UFR", pairs: Array(pairs.prefix(3)))
        guard states.count == 3 else { throw XCTSkip("Could not build 3 states") }

        let algs = states.map { solveMoves(for: $0) }
        guard algs.allSatisfy({ !$0.isEmpty }) else { throw XCTSkip("CubeSolver returned empty for one pair") }

        let combined = algs.flatMap { $0 }
        let result = SolveAnalyzer.analyze(moves: combined, times: syntheticTimes(for: combined))

        XCTAssertEqual(result.count, 3,
            "Three clean comms → expected 3, got \(result.count): \(result.map { "\($0.type) cancel=\(String(describing: $0.canceledMoves))" })")
        for (i, alg) in result.enumerated() {
            XCTAssertNil(alg.canceledMoves, "Alg \(i) must have no cancel")
        }
    }

    // MARK: - Mistake detection

    func testMistakeSequence() {
        let result = analyze("R U R' F B L")
        XCTAssertFalse(result.isEmpty)
    }

    // MARK: - DNF re-analysis without localized extra moves

    private let comm = parseMoves("R U R' D R U' R' D'")          // corner 3-cycle commutator
    private let uPerm = parseMoves("R U' R U R U R U' R' U' R2")  // Ua perm — edge 3-cycle

    /// Replays scramble + executed to the residual the localizer sees at DNF time.
    private func residual(scramble: String, executed: [String]) -> CubeState {
        var s = CubeState.solved
        s.applyAlgorithm(scramble)
        executed.forEach { s.applyMoveString($0) }
        return s
    }

    /// Asserts the corrected analysis is the clean 2-alg reconstruction with every executed
    /// move (extras included) appearing exactly once, extras re-inserted at their raw indices.
    private func assertTwoAlgReconstruction(_ corrected: SolveAnalyzer.CorrectedAnalysis,
                                            moves: [String], times: [Double],
                                            file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(corrected.algs.count, 2,
            "expected the clean 2-alg reconstruction, got \(corrected.algs.map { "\($0.type)" })",
            file: file, line: line)
        XCTAssertFalse(corrected.algs.contains { if case .mistake = $0.type { return true }; return false },
            "no mistake block — the corrected stream is a successful solve", file: file, line: line)
        let allRaw = corrected.algs.flatMap { $0.rawIndices }.compactMap { $0 }.sorted()
        XCTAssertEqual(allRaw, Array(moves.indices), file: file, line: line)
        for e in corrected.extraIndices {
            guard let alg = corrected.algs.first(where: { $0.rawIndices.contains(e) }) else {
                XCTFail("extra move \(e) not re-inserted into any row", file: file, line: line)
                continue
            }
            // The row's span covers the re-inserted move's timestamp.
            XCTAssertLessThanOrEqual(alg.startTime, times[e], file: file, line: line)
            XCTAssertGreaterThanOrEqual(alg.endTime, times[e], file: file, line: line)
        }
    }

    /// End-to-end: two clean algs with one extra outer move slipped in between — localize,
    /// then `analyzeExcludingExtras` must reconstruct both algs as if the solve had been
    /// successful, with the extra move re-inserted (carrying its raw-stream index).
    func testExtraMoveExcludedReconstruction() throws {
        let clean = comm + uPerm
        let scramble = SolveAnalyzer.invAlg(clean).joined(separator: " ")
        var moves = clean
        let extraIdx = comm.count
        moves.insert("F", at: extraIdx)                           // the slip, at the seam
        let times = syntheticTimes(for: moves)

        let loc = try XCTUnwrap(SolveMistakeLocalizer.localize(
            moves: moves, residual: residual(scramble: scramble, executed: moves)))
        XCTAssertEqual(loc.kind, .extra)
        XCTAssertFalse(loc.corrections.isEmpty)

        let corrected = try XCTUnwrap(SolveAnalyzer.analyzeExcludingExtras(
            moves: moves, times: times, localization: loc, scramble: scramble))
        assertTwoAlgReconstruction(corrected, moves: moves, times: times)
        XCTAssertEqual(corrected.extraIndices, [extraIdx])
        let row = corrected.algs.first { $0.rawIndices.contains(extraIdx) }!
        XCTAssertEqual(row.moves[row.rawIndices.firstIndex(of: extraIdx)!], "F")
    }

    /// An extra move next to a same-face alg move smears across several commuting readings —
    /// the localizer's highlight union can't be removed wholesale (that was a real "still
    /// shows Mistake somewhere here" bug); the per-candidate corrections must be tried until
    /// one verifies.
    func testAmbiguousExtraMoveStillReconstructed() throws {
        let clean = comm + uPerm
        let scramble = SolveAnalyzer.invAlg(clean).joined(separator: " ")
        var moves = clean
        moves.insert("R", at: comm.count)   // extra R right before uPerm's leading R
        let times = syntheticTimes(for: moves)

        let loc = try XCTUnwrap(SolveMistakeLocalizer.localize(
            moves: moves, residual: residual(scramble: scramble, executed: moves)))
        XCTAssertEqual(loc.kind, .extra)

        let corrected = try XCTUnwrap(SolveAnalyzer.analyzeExcludingExtras(
            moves: moves, times: times, localization: loc, scramble: scramble))
        assertTwoAlgReconstruction(corrected, moves: moves, times: times)
        XCTAssertEqual(corrected.extraIndices.count, 1)
        XCTAssertTrue(loc.highlightIndices.isSuperset(of: corrected.extraIndices))
    }

    /// A physical slice slip mid-solve: the cube records its outer compensation and the whole
    /// tail in a rotated frame. The correction must drop the compensation window AND relabel
    /// the tail back into the hands' frame — the reconstruction then shows the algs the user
    /// actually executed (uPerm verbatim), not the frame-shifted recording.
    func testSliceSlipReconstructedInHandsFrame() throws {
        let slotNames = ["U", "R", "F", "D", "L", "B"]
        let slotIndex: [String: Int] = ["U": 0, "R": 1, "F": 2, "D": 3, "L": 4, "B": 5]
        for name in ["M", "M2", "E'"] {
            let token = (SolveMistakeDetector.physicalTokens.first { $0.name == name })!
            // Compensation as quarter events; tail recorded through the drift (same
            // convention as SolveMistakeDetectorTests' simulator).
            let comp = token.tracked.flatMap { t -> [String] in
                t.hasSuffix("2") ? [String(t.first!), String(t.first!)] : [t]
            }
            let relabeledTail = uPerm.map {
                slotNames[token.state.centers[slotIndex[String($0.prefix(1))]!]] + $0.dropFirst()
            }
            let moves = comm + comp + relabeledTail
            let times = syntheticTimes(for: moves)
            let scramble = SolveAnalyzer.invAlg(comm + uPerm).joined(separator: " ")

            let loc = try XCTUnwrap(SolveMistakeLocalizer.localize(
                moves: moves, residual: residual(scramble: scramble, executed: moves)),
                "\(name) slip not localized")
            XCTAssertTrue(loc.summary.contains("extra \(name) "), loc.summary)

            let corrected = try XCTUnwrap(SolveAnalyzer.analyzeExcludingExtras(
                moves: moves, times: times, localization: loc, scramble: scramble),
                "\(name): no correction verified")
            assertTwoAlgReconstruction(corrected, moves: moves, times: times)
            // The verified window can shift across commuting neighbors (an M's window may
            // trade its R for the tail's leading R — physically identical), so assert size
            // and containment in the union rather than the exact indices.
            XCTAssertEqual(corrected.extraIndices.count, comp.count, "\(name): wrong window size")
            XCTAssertTrue(loc.highlightIndices.isSuperset(of: corrected.extraIndices),
                          "\(name): window \(corrected.extraIndices.sorted()) outside "
                        + "union \(loc.highlightIndices.sorted())")
            // The tail row shows the hands-frame uPerm (minus the re-inserted comp moves).
            let tailRow = corrected.algs[1]
            let ownMoves = tailRow.rawIndices.indices
                .filter { !(tailRow.rawIndices[$0].map(corrected.extraIndices.contains) ?? false) }
                .map { tailRow.moves[$0] }
            XCTAssertEqual(ownMoves, uPerm, "\(name): tail not relabeled back to hands frame")
        }
    }

    /// A wrong move ("move N was R — F2 would have been correct", the real field case that
    /// still showed "Mistake somewhere here"): the correction substitutes the intended token
    /// for the executed one — the reconstruction shows both algs recognized, with the executed
    /// move re-inserted (yellow) next to the intended token, which enters the row as a
    /// synthetic nil-rawIndex move so the blddb key sees the intended alg.
    func testWrongMoveSubstitutedReconstruction() throws {
        let clean = comm + uPerm
        let scramble = SolveAnalyzer.invAlg(clean).joined(separator: " ")
        var moves = clean
        let wrongIdx = 3
        let intended = moves[wrongIdx]       // "D"
        moves[wrongIdx] = "F"                // executed F where D belonged
        let times = syntheticTimes(for: moves)

        let loc = try XCTUnwrap(SolveMistakeLocalizer.localize(
            moves: moves, residual: residual(scramble: scramble, executed: moves)))
        XCTAssertEqual(loc.kind, .wrong)
        XCTAssertFalse(loc.corrections.isEmpty)

        let corrected = try XCTUnwrap(SolveAnalyzer.analyzeExcludingExtras(
            moves: moves, times: times, localization: loc, scramble: scramble))
        assertTwoAlgReconstruction(corrected, moves: moves, times: times)
        XCTAssertEqual(corrected.extraIndices, [wrongIdx])

        let row = corrected.algs.first { $0.rawIndices.contains(wrongIdx) }!
        let pos = row.rawIndices.firstIndex(of: wrongIdx)!
        XCTAssertEqual(row.moves[pos], "F", "the executed move is what renders yellow")
        // The intended token sits in the same row as a synthetic (nil-rawIndex) move.
        XCTAssertTrue(row.rawIndices.indices.contains {
            row.rawIndices[$0] == nil && row.moves[$0] == intended
        }, "intended \(intended) not present as a synthetic move in \(row.moves)")
    }

    /// A missing move: the correction inserts the intended token at the gap (synthetic, no
    /// raw index, nothing yellow — nothing was executed) and the reconstruction recognizes
    /// both algs.
    func testMissingMoveInsertedReconstruction() throws {
        let clean = comm + uPerm
        let scramble = SolveAnalyzer.invAlg(clean).joined(separator: " ")
        var moves = clean
        let skipped = moves.remove(at: comm.count + 2)   // uPerm's 3rd move, faces differ around it
        let times = syntheticTimes(for: moves)

        let loc = try XCTUnwrap(SolveMistakeLocalizer.localize(
            moves: moves, residual: residual(scramble: scramble, executed: moves)))
        XCTAssertEqual(loc.kind, .missing)

        let corrected = try XCTUnwrap(SolveAnalyzer.analyzeExcludingExtras(
            moves: moves, times: times, localization: loc, scramble: scramble))
        assertTwoAlgReconstruction(corrected, moves: moves, times: times)
        XCTAssertTrue(corrected.extraIndices.isEmpty, "nothing executed to highlight")
        XCTAssertTrue(corrected.algs.contains { alg in
            alg.rawIndices.indices.contains { alg.rawIndices[$0] == nil && alg.moves[$0] == skipped }
        }, "skipped \(skipped) not present as a synthetic move")
    }

    /// A correction that doesn't replay to solved (bogus blame) must be rejected —
    /// `analyzeExcludingExtras` returns nil and callers fall back to the plain analysis.
    func testUnverifiedCorrectionYieldsNil() {
        let clean = comm + uPerm
        let scramble = SolveAnalyzer.invAlg(clean).joined(separator: " ")
        var moves = clean
        moves.insert("F", at: comm.count)
        let loc = SolveMistakeLocalizer.Localization(
            kind: .extra, highlightIndices: [0], summary: "",
            corrections: [SolveMistakeLocalizer.StreamCorrection(removedIndices: [0])])
        XCTAssertNil(SolveAnalyzer.analyzeExcludingExtras(moves: moves,
                                                          times: syntheticTimes(for: moves),
                                                          localization: loc, scramble: scramble))
    }

    // MARK: - Add your own captured-solve test cases here
    
//     Copy the full move sequence from a real solve, then assert the expected alg count,
//     types, and cancel/no-cancel per step.
//    
//     func testMyRealSolve() {
//         let m = parseMoves("D' U2 R' F R2 U' R' U' R U R' F' R U R' U D")
//         let result = SolveAnalyzer.analyze(moves: m, times: syntheticTimes(for: m))
//         XCTAssertEqual(result.count, 2)
//         XCTAssertNil(result[0].canceledMoves)
//         if case .cornerCycle(let letters, _) = result[0].type {
//             XCTAssertEqual(letters, "TK")
//         } else { XCTFail("Expected corner cycle") }
//         if case .edgeCycleNoBuffer(stickers: "UB-UR-UL") = result[1].type {
//             XCTAssertEqual(letters, "BC")
//         } else { XCTFail("Expected edge UB \(result[1].type)") }
//     }
    
    func testMyRealSolvePairity() {
        let m = parseMoves("D' U2 R' F R2 U' R' U' R U R' F' R U R' U D")
        let result = SolveAnalyzer.analyze(moves: m, times: syntheticTimes(for: m))
        XCTAssertEqual(result.count, 1)
        guard result.count >= 1 else { return }
        XCTAssertNil(result[0].canceledMoves)
        if case let .parity(edgeStickers, cornerStickers) = result[0].type {
            // Each pair reads buffer-first, and the BUFFER is always named by its HOME sticker:
            // its own sticker is what defines the swap ("shoot UFR to <target>"). This
            // expectation used to be "RFU-BDR" — the buffer printed at whatever orientation the
            // state happened to leave it in, which named a sticker nobody memorizes. That was
            // fixed in `detectParity` but the assertion was never updated with it.
            XCTAssertEqual(edgeStickers, "UF-UR")       // buffer UF, then target UR
            XCTAssertEqual(cornerStickers, "UFR-BDR")   // buffer UFR, then target BDR
        } else { XCTFail("Expected parity, got \(result[0].type)") }
    }

    // MARK: - Parity must not swallow splittable composites

    func testEdgeCommThenParitySplits() {
        // Real capture: UF-UR-UB edge comm directly followed by the UF-UR UFR-UBR parity alg.
        // The net state is itself a parity signature (UB-UR + UFR-UBR), so before parity was
        // deferred to the split searches this registered instantly as ONE parity.
        let m = parseMoves("R' R' U' R R F' B U' U' B' F U R R R U R' F' R U R' U' R' F R R U' R' U'")
        let result = SolveAnalyzer.analyze(moves: m, times: syntheticTimes(for: m))
        XCTAssertEqual(result.count, 2, "should split, got \(result.map { "\($0.type)" })")
        guard result.count == 2 else { return }
        if case .edgeCycle = result[0].type {} else { XCTFail("first should be edgeCycle, got \(result[0].type)") }
        if case .parity = result[1].type {} else { XCTFail("second should be parity, got \(result[1].type)") }
    }

    func testParityDoesNotFalseSplitAsCornerCommWithTwoCancels() {
        // The UF-UR UFR-UBL parity alg decomposes (falsely) as a corner comm + parity with two
        // cancelled moves at the seam — the ≥2-cancel corner-comm guard must keep it whole.
        let m = parseMoves("R' D' R U U R' D F R R U' R' U' R U R' F' R U R' U")
        let result = SolveAnalyzer.analyze(moves: m, times: syntheticTimes(for: m))
        XCTAssertEqual(result.count, 1, "must stay one parity, got \(result.map { "\($0.type)" })")
        guard let first = result.first else { return }
        if case .parity = first.type {} else { XCTFail("expected parity, got \(first.type)") }
    }

    // MARK: - Consecutive edge comms composing to two flips are one edge twist

    func testTwoEdgeCommsComposingToFlipsMergeIntoEdgeTwist() {
        // Real capture: UB-floating ZG + OZ comms whose composition is FL and DB flipped in
        // place — the standard two-comms way of solving two flipped edges, one alg.
        let m = parseMoves("B D U' L' L' U D' B B L' L' B' R L' D L' L' D' L R'")
        let result = SolveAnalyzer.analyze(moves: m, times: syntheticTimes(for: m))
        XCTAssertEqual(result.count, 1, "two comms → one twist, got \(result.map { "\($0.type)" })")
        guard let first = result.first else { return }
        if case let .edgeTwist(stickers) = first.type {
            XCTAssertEqual(stickers, "DB-FL")
        } else { XCTFail("expected edgeTwist, got \(first.type)") }
    }

    // MARK: - Secondary-buffer 3-cycle labeling
    //
    // A cycle that does NOT contain the main buffer but runs from a secondary buffer (UBR for
    // corners, UB for edges) must still be lettered with that buffer's scheme — round-trip the
    // generator (which builds the cycle from letters) back through the analyzer.

    // Note: the analyzer reports the two targets in its own traversal order, which is the
    // reverse of the generator's "buffer -> t1 -> t2" letter order (a pre-existing direction
    // convention, identical for the main buffer). The point of these tests is that the cycle is
    // lettered from the SECONDARY buffer at all (not returned as cornerCycleNoBuffer).

    func testCornerCycleFromSecondaryBufferUBR() throws {
        let state = BLDPairGenerator.permuteCycleCorners(buffer: "UBR", cycle: "AE")  // UBR->A(UBL)->E(DFR)
        let moves = solveMoves(for: state)
        guard !moves.isEmpty else { throw XCTSkip("CubeSolver returned empty") }
        let result = SolveAnalyzer.analyze(moves: moves, times: syntheticTimes(for: moves))
        XCTAssertEqual(result.count, 1)
        guard result.count >= 1 else { return }
        if case let .cornerCycle(letters, stickers, buffer) = result[0].type {
            XCTAssertEqual(letters, "EA")              // UBR-buffer letters (reverse traversal order)
            XCTAssertEqual(stickers, "DFR-UBL")        // targets E, A
            XCTAssertEqual(buffer, "UBR")              // floating secondary buffer
        } else { XCTFail("Expected cornerCycle, got \(result[0].type)") }
    }

    func testEdgeCycleFromSecondaryBufferUB() throws {
        let state = BLDPairGenerator.permuteCycleEdges(buffer: "UB", cycle: "CE")  // UB->C(UR)->E(DF)
        let moves = solveMoves(for: state)
        guard !moves.isEmpty else { throw XCTSkip("CubeSolver returned empty") }
        let result = SolveAnalyzer.analyze(moves: moves, times: syntheticTimes(for: moves))
        XCTAssertEqual(result.count, 1)
        guard result.count >= 1 else { return }
        if case let .edgeCycle(letters, stickers, buffer) = result[0].type {
            XCTAssertEqual(letters, "EC")              // UB-buffer letters (reverse traversal order)
            XCTAssertEqual(stickers, "DF-UR")          // targets E, C
            XCTAssertEqual(buffer, "UB")               // floating secondary buffer
        } else { XCTFail("Expected edgeCycle, got \(result[0].type)") }
    }

    func testEdgeCycleOutsideAllBuffers() throws {
        // 3-cycle among DR(4), DL(6), BL(10) — none are declared edge buffers.
        var state = CubeState()
        state.ep[4] = 10; state.ep[6] = 4; state.ep[10] = 6
        let moves = solveMoves(for: state)
        guard !moves.isEmpty else { throw XCTSkip("CubeSolver returned empty") }
        let result = SolveAnalyzer.analyze(moves: moves, times: syntheticTimes(for: moves))
        XCTAssertEqual(result.count, 1)
        guard result.count == 1 else { return }
        if case let .edgeCycleNoBuffer(letters, stickers) = result[0].type {
            XCTAssertEqual(letters, "PHFP")            // closed cycle: BL→DR→DL→BL
            XCTAssertEqual(stickers, "BL-DR-DL")
        } else { XCTFail("Expected edgeCycleNoBuffer, got \(result[0].type)") }
    }

    // MARK: - Pause across a cancelled seam must not be 0

    func testPauseNonZeroAcrossCancelledSeam() throws {
        // Build corner comms and merge them so the seam cancels (concatenateMoves collapses
        // same-face moves), forcing the analyzer into a depth-1/2 cancel split. Then the second
        // alg's startTime must be strictly after the first alg's endTime (real move timestamps),
        // not collapsed to the same value.
        let pairs = BLDPairGenerator.generateAllPairs(type: .corner, buffer: "UFR", count: 30)
        for i in stride(from: 0, to: pairs.count - 1, by: 2) {
            let states = BLDPairGenerator.expectedStates(type: .corner, buffer: "UFR",
                                                         pairs: [pairs[i], pairs[i + 1]])
            guard states.count == 2 else { continue }
            let merged = CubeSolver.concatenateMoves(CubeSolver.solve(states[0]),
                                                     CubeSolver.solve(states[1]))
            let moves = toMoveStrings(merged)
            guard moves.count > 10 else { continue }
            let result = SolveAnalyzer.analyze(moves: moves, times: syntheticTimes(for: moves))
            // Look for a cancel split (an alg carrying canceledMoves) with a following alg.
            guard let ci = result.firstIndex(where: { $0.canceledMoves != nil }),
                  ci + 1 < result.count else { continue }
            let prev = result[ci], next = result[ci + 1]
            XCTAssertGreaterThan(next.startTime, prev.endTime,
                "pause across cancelled seam collapsed to 0 (prev.end=\(prev.endTime), next.start=\(next.startTime))")
            return
        }
        throw XCTSkip("no cancelled-seam split found in sampled pairs")
    }

    // MARK: - LTCT must not swallow splittable composites
    //
    // An LTCT-signature net state (2e2c + corner twist) that is really two algs executed back to
    // back must be split, not collapsed into a single .ltct. A genuine single LTCT still stays
    // .ltct (see testGeneratedLTCTStaysLTCT).

    func testParityPlusCorner3TwistNotLTCT() {
        // First part is a parity, second part is a corner 3-twist.
        let m = parseMoves("R D' U R' F' R U R' U' R' F R R U' R' U' R D R' R R U R' U R' D' R L F' F' L' U U R R D R")
        let result = SolveAnalyzer.analyze(moves: m, times: syntheticTimes(for: m))
        XCTAssertEqual(result.count, 2, "should split, got \(result.map { "\($0.type)" })")
        guard result.count == 2 else { return }
        if case .parity = result[0].type {} else { XCTFail("first should be parity, got \(result[0].type)") }
        XCTAssertEqual("\(result[1].type)", "corner3Twist")
    }

    func testCorner3CyclePlusParityNotLTCT() {
        // First part is a corner 3-cycle, second part is a parity.
        let m = parseMoves("R' R' D' R U' R' D R U R U R' U R U' B L' B L B' B' R B' R' B")
        let result = SolveAnalyzer.analyze(moves: m, times: syntheticTimes(for: m))
        XCTAssertEqual(result.count, 2, "should split, got \(result.map { "\($0.type)" })")
        guard result.count == 2 else { return }
        if case .cornerCycle = result[0].type {} else { XCTFail("first should be cornerCycle, got \(result[0].type)") }
        if case .parity = result[1].type {} else { XCTFail("second should be parity, got \(result[1].type)") }
    }

    func testLTCTWithCancelledSeamSplitsIntoCommPlusParity() {
        // Real capture: net state is LTCT-signature, but it's a corner comm cancelling into a
        // parity. Must be split by the validated cancel search, not swallowed as .ltct.
        let m = parseMoves("R U' L U R' U' L' U' B' R' U R U' R' R' F R F' R U' B")
        let result = SolveAnalyzer.analyze(moves: m, times: syntheticTimes(for: m))
        XCTAssertEqual(result.count, 2, "should split, got \(result.map { "\($0.type)" })")
        guard result.count == 2 else { return }
        if case .cornerCycle = result[0].type {} else { XCTFail("first should be cornerCycle, got \(result[0].type)") }
        XCTAssertNotNil(result[0].canceledMoves, "seam cancel must be reported")
        if case .parity = result[1].type {} else { XCTFail("second should be parity, got \(result[1].type)") }
    }

    func testLongLTCTSignatureWithCancelledSeamSplits() {
        // Real capture: LTCT-signature net state that is a corner comm + parity with a
        // cancelled D' at the seam.
        let m = parseMoves("D R U' R' U U R' D R U U R' D' R R U R' U U R' F R R U' R' U' R U R' F' R U R' U D'")
        let result = SolveAnalyzer.analyze(moves: m, times: syntheticTimes(for: m))
        XCTAssertEqual(result.count, 2, "should split, got \(result.map { "\($0.type)" })")
        guard result.count == 2 else { return }
        if case .cornerCycle = result[0].type {} else { XCTFail("first should be cornerCycle, got \(result[0].type)") }
        if case .parity = result[1].type {} else { XCTFail("second should be parity, got \(result[1].type)") }
    }

    // MARK: - Outside-buffer cycles must not swallow splittable composites
    //
    // A closed cycle outside every declared buffer is usually two buffer comms whose buffer
    // motion cancels out — split it. A genuinely single outside-buffer alg still registers as
    // no-buffer (see testEdgeCycleOutsideAllBuffers above).

    func testOutsideBufferCornerCycleWithCancelledSeamSplits() {
        // Real capture: net state is a corner 3-cycle outside all declared buffers, actually
        // two UFR comms with a cancelled move at the seam.
        let m = parseMoves("D R' D R U' R' D' R D' F F R B R' F F R B' R' U")
        let result = SolveAnalyzer.analyze(moves: m, times: syntheticTimes(for: m))
        XCTAssertEqual(result.count, 2, "should split, got \(result.map { "\($0.type)" })")
        guard result.count == 2 else { return }
        for (i, alg) in result.enumerated() {
            if case .cornerCycle = alg.type {} else { XCTFail("alg \(i) should be cornerCycle, got \(alg.type)") }
        }
        XCTAssertNotNil(result[0].canceledMoves, "seam cancel must be reported")
    }

    func testGeneratedLTCTStaysLTCT() throws {
        let cases = BLDPairGenerator.generateLTCTCases(subsets: ["UU", "UD", "DU", "DD"])
        guard let ltct = cases.first else { throw XCTSkip("no LTCT cases generated") }
        let moves = solveMoves(for: ltct.state)
        guard !moves.isEmpty else { throw XCTSkip("CubeSolver returned empty") }
        let result = SolveAnalyzer.analyze(moves: moves, times: syntheticTimes(for: moves))
        XCTAssertEqual(result.count, 1, "a genuine single LTCT must not split: \(result.map { "\($0.type)" })")
        guard result.count == 1 else { return }
        XCTAssertEqual("\(result[0].type)", "ltct")
    }

    // MARK: - rawIndices threading (DNF mistake-highlight support)

    /// Every analyzed row's `rawIndices` must stay parallel to its `moves`, non-nil entries
    /// must carry the raw stream's token at that index (nil = synthetic seam move), and across
    /// all rows the non-nil entries must reproduce 0..<n exactly once, in order — the invariant
    /// SolveAnalysisView relies on to map the DNF localizer's raw-stream indices onto rows.
    private func assertRawIndicesPartition(_ s: String, file: StaticString = #filePath, line: UInt = #line) {
        let m = parseMoves(s)
        let result = SolveAnalyzer.analyze(moves: m, times: syntheticTimes(for: m))
        for (r, alg) in result.enumerated() {
            XCTAssertEqual(alg.rawIndices.count, alg.moves.count,
                           "row \(r) (\(alg.type)): rawIndices not parallel to moves", file: file, line: line)
            for (j, raw) in alg.rawIndices.enumerated() where raw != nil {
                XCTAssertEqual(alg.moves[j], m[raw!],
                               "row \(r) move \(j): rawIndex \(raw!) points at a different token", file: file, line: line)
            }
        }
        let real = result.flatMap(\.rawIndices).compactMap { $0 }
        XCTAssertEqual(real, Array(0..<m.count),
                       "non-nil rawIndices must partition the raw stream in order", file: file, line: line)
    }

    func testRawIndicesPartitionCleanSplit() {
        // Edge comm + parity, splits at a clean boundary — no synthetics anywhere.
        assertRawIndicesPartition("R' R' U' R R F' B U' U' B' F U R R R U R' F' R U R' U' R' F R R U' R' U'")
    }

    func testRawIndicesPartitionCancelledSeam() {
        // Corner comm cancelling into a parity — both segments carry synthetic seam moves,
        // which must be nil while the real indices stay a clean partition.
        assertRawIndicesPartition("R U' L U R' U' L' U' B' R' U R U' R' R' F R F' R U' B")
    }

    func testRawIndicesPartitionMergedEdgeTwist() {
        // Two edge comms merged into one .edgeTwist — the merge strips seam synthetics.
        assertRawIndicesPartition("B D U' L' L' U D' B B L' L' B' R L' D L' L' D' L R'")
    }

    func testRawIndicesPartitionMistakeBlock() {
        assertRawIndicesPartition("R U R' F B L")
    }
}

// MARK: - AlgDatabase case → algs index

/// Verifies the state-direction convention of `AlgDatabase.algs(solving:preferred:)`:
/// executing a db entry's rawKey from solved must land exactly on the case state the
/// generators produce (training's expectedStates convention). If these fail with empty
/// results, the index and the generators disagree on direction (state vs its inverse).
// MARK: - 2e2e / 2c2c / T2C

final class RareCaseAnalyzerTests: XCTestCase {

    private func analyze(_ s: String) -> [AnalyzedAlg] {
        let m = parseMoves(s)
        return SolveAnalyzer.analyze(moves: m, times: syntheticTimes(for: m))
    }

    private func kind(_ type: AlgType) -> String {
        "\(type)".components(separatedBy: "(")[0]
    }

    /// cornersOnly #816 of the author's own solves: a corner 2-twist cancelling into a 2c2c.
    func testRealSolve2c2c() {
        let r = analyze("D R U' R' U R D D' U' R' D R U R' U' R U R' D D R D "
            + "R' L R' L R' D L R' L R' U U L R' L R' D L R' L R' U U R D' R'")
        XCTAssertFalse(r.contains { kind($0.type) == "mistake" }, "\(r.map(\.type))")
        XCTAssertEqual(r.map { kind($0.type) }.last, "corner2c2c")
    }

    func test2e2eAloneAndBeforeAnotherAlg() {
        // M2 U2 M2 U2, as the cube reports it (an M2 is R2 L2 with the frame turned over).
        let alg = "R R L L D D R R L L U U"
        let r = analyze(alg)
        XCTAssertEqual(r.map { kind($0.type) }, ["edge2e2e"])
        let after = analyze(alg + " R' D' R U U R' D R U U")
        XCTAssertEqual(after.map { kind($0.type) }, ["edge2e2e", "cornerCycle"])
    }

    /// Two comms through the same two pieces compose to a 2e2e / 2c2c. They must stay two comms.
    func testOrdinaryCommsAreNeverReadAsRareCases() {
        let comm = "R' D' R U U R' D R U U"
        let inverseOfAnother = "U R' D' R U U R' D R U"
        let r = analyze(comm + " " + inverseOfAnother)
        XCTAssertFalse(r.contains { ["edge2e2e", "corner2c2c"].contains(kind($0.type)) })
        XCTAssertFalse(r.contains { kind($0.type) == "mistake" })
    }

    /// normal #4295: a corner comm run into a J-perm with one cancelled move. The net state is
    /// a T2C, and the seam is outside the search shortlist — it used to read "LTCT".
    func testCommIntoParityIsNotAT2C() {
        let r = analyze("R' D R U U R' D' R U' R' U' R U R' F' R U R' U' R' F R R U' U'")
        XCTAssertEqual(r.map { kind($0.type) }, ["cornerCycle", "parity"])
        // The seam convention every consumer relies on: the synthetic moves carry no raw index
        // and the real ones still partition the stream in order.
        XCTAssertEqual(r.flatMap(\.rawIndices).compactMap { $0 }, Array(0..<25))
        XCTAssertEqual(r[0].canceledMoves, r[0].moves.last)
        XCTAssertNil(r[0].rawIndices.last!)
        XCTAssertNil(r[1].rawIndices.first!)
        XCTAssertLessThan(r[0].endTime, r[1].startTime)
    }

    /// A published T2C alg is one alg, labeled by its swaps and the twisted buffer.
    func testPublishedT2CIsRecognized() {
        // R' U L U' R U L2 U2 L U L' U L
        let r = analyze("R' U L U' R U L L U U L U L' U L")
        guard r.count == 1, case .t2c(let edges, let stickers, let letters) = r[0].type else {
            return XCTFail("expected one T2C, got \(r.map(\.type))")
        }
        XCTAssertEqual(edges, "UF-UR")
        XCTAssertEqual(stickers, "UFL-UBL-FLU")
        XCTAssertEqual(letters, ["UFL", "UBL", "FLU"].compactMap(DisplayLetters.cornerSticker).joined())
    }

    /// The trainer's 126 T2C cases: distinct, disjoint from LTCT, and each one in the bundled db.
    func testT2CCasesMatchTheDatabase() {
        let cases = BLDPairGenerator.generateT2CCases()
        XCTAssertEqual(cases.count, 126)
        XCTAssertEqual(Set(cases.map(\.pair)).count, 126)
        let keys = Set(cases.map { AlgDatabase.stateKey($0.state) })
        XCTAssertEqual(keys.count, 126)
        XCTAssertTrue(keys.isDisjoint(with: BLDPairGenerator.generateLTCTCases()
            .map { AlgDatabase.stateKey($0.state) }))
        for c in cases {
            XCTAssertFalse(AlgDatabase.shared.algs(solving: c.state, preferred: .ltct).isEmpty, c.pair)
        }
    }

    /// A T2C is labeled by the targets it is memorized as: UBR → UBL → BRU is "CAI", spoken
    /// "Cab I". Every label has to BE its case, i.e. comm(first two) then parity(third).
    func testT2CLabelsAreTheTargetsShot() throws {
        let savedBuffers = AppSettings.shared.cornerBuffers
        let savedWords = AppSettings.shared.memoWords
        defer {
            AppSettings.shared.cornerBuffers = savedBuffers
            AppSettings.shared.memoWords = savedWords
        }
        for buffers in [["UFR", "UBR"], ["UFR"], ["UFR", "BRU", "FDL"]] {
            AppSettings.shared.cornerBuffers = buffers
            var seen = Set<String>()
            for c in BLDPairGenerator.generateT2CCases() {
                let label = BLDPairGenerator.labelLetters(forPair: c.pair, type: .t2c)
                let third = try XCTUnwrap(label.extra, c.pair)
                XCTAssertTrue(seen.insert(label.pair + third).inserted)
                // (The comm is built without the float-order exclusions of `letterMap`.)
                AppSettings.shared.cornerBuffers = ["UFR"]
                let comm = BLDPairGenerator.permuteCycleCorners(buffer: "UFR", cycle: label.pair)
                let parity = try XCTUnwrap(BLDPairGenerator.parityState(
                    order: .ceec, buffer: "UFR", swap: "UF-UR", letter: third))
                XCTAssertEqual(comm.applying(parity), c.state, label.pair + third)
                AppSettings.shared.cornerBuffers = buffers
            }
            XCTAssertEqual(seen.count, 126)
        }
        // The same reading the LTCT label uses: "AJ B" is comm(A, J) then parity(B).
        AppSettings.shared.cornerBuffers = ["UFR"]
        for c in BLDPairGenerator.generateLTCTCases() {
            let third = try XCTUnwrap(BLDPairGenerator.labelLetters(forPair: c.pair, type: .ltct).extra)
            let parity = try XCTUnwrap(BLDPairGenerator.parityState(
                order: .ceec, buffer: "UFR", swap: "UF-UR", letter: third))
            XCTAssertEqual(BLDPairGenerator.permuteCycleCorners(buffer: "UFR", cycle: c.pair)
                .applying(parity), c.state, c.pair)
        }

        AppSettings.shared.cornerBuffers = ["UFR", "UBR"]
        AppSettings.shared.memoWords = [DisplayLetters.corners("CA"): "Cab"]
        let cai = DisplayLetters.caseLabel(category: "T2C", buffer: "UFR", letters: "AIY")
        XCTAssertEqual(cai.text, DisplayLetters.corners("CAI"))
        XCTAssertEqual(cai.word, "Cab " + DisplayLetters.corners("I"))
        AppSettings.shared.memoWords = [:]
        XCTAssertEqual(cai.word, cai.text, "no word for the pair: just the letters")
    }
}

// MARK: - Labels follow the buffer sticker the user declared

final class BufferOrientationLabelTests: XCTestCase {

    private var savedEdges: [String] = []
    private var savedCorners: [String] = []

    override func setUp() {
        savedEdges = AppSettings.shared.edgeBuffers
        savedCorners = AppSettings.shared.cornerBuffers
    }

    override func tearDown() {
        AppSettings.shared.edgeBuffers = savedEdges
        AppSettings.shared.cornerBuffers = savedCorners
    }

    /// Whatever sticker the buffer is declared as, the reconstruction must letter a case with the
    /// letters the trainer generated it from. An FU buffer used to be lettered as if it were UF.
    func testEveryBufferOrientationReadsBackItsOwnLetters() throws {
        for buffer in ["UF", "FU", "BU", "DF"] {
            AppSettings.shared.edgeBuffers = [buffer]
            for pair in BLDPairGenerator.marathonPool(type: .edge, buffer: buffer) {
                let state = try XCTUnwrap(BLDPairGenerator.expectedState(type: .edge, buffer: buffer, pair: pair))
                guard case .edgeCycle(let letters, _, let shown)? = SolveAnalyzer.detectAlgType(state) else {
                    return XCTFail("\(buffer) \(pair) not recognized")
                }
                XCTAssertEqual(letters, DisplayLetters.edges(pair))
                XCTAssertEqual(shown, buffer)
            }
        }
        for buffer in ["UFR", "RFU", "FRU"] {
            AppSettings.shared.cornerBuffers = [buffer]
            for pair in BLDPairGenerator.marathonPool(type: .corner, buffer: buffer) {
                let state = try XCTUnwrap(BLDPairGenerator.expectedState(type: .corner, buffer: buffer, pair: pair))
                guard case .cornerCycle(let letters, _, let shown)? = SolveAnalyzer.detectAlgType(state) else {
                    return XCTFail("\(buffer) \(pair) not recognized")
                }
                XCTAssertEqual(letters, DisplayLetters.corners(pair))
                XCTAssertEqual(shown, buffer)
            }
        }
    }
}

final class AlgDatabaseCaseAlgsTests: XCTestCase {

    func testCornerPairStateHasDatabaseAlgs() throws {
        // Canonical "AB" = UBL then UFL targets from the UFR buffer — a bread-and-butter
        // comm that blddb's Manmade corner table certainly covers.
        let state = try XCTUnwrap(
            BLDPairGenerator.expectedState(type: .corner, buffer: "UFR", pair: "AB"))
        let algs = AlgDatabase.shared.algs(solving: state, preferred: .corner)
        XCTAssertFalse(algs.isEmpty, "no blddb algs found for corner pair AB (UFR buffer)")
        XCTAssertEqual(algs.first?.table, .corner)
    }

    func testEdgePairStateHasDatabaseAlgs() throws {
        let state = try XCTUnwrap(
            BLDPairGenerator.expectedState(type: .edge, buffer: "UF", pair: "AB"))
        let algs = AlgDatabase.shared.algs(solving: state, preferred: .edge)
        XCTAssertFalse(algs.isEmpty, "no blddb algs found for edge pair AB (UF buffer)")
        XCTAssertEqual(algs.first?.table, .edge)
    }

    func testEdgeTwistCaseHasDatabaseAlgs() throws {
        // A UF-involving double flip — blddb's flips table is keyed on the UF buffer.
        let cases = BLDPairGenerator.generateEdgeTwistCases()
        let ufCase = try XCTUnwrap(cases.first { $0.state.eo[1] == 1 })  // UF flipped
        let algs = AlgDatabase.shared.algs(solving: ufCase.state, preferred: .flips)
        XCTAssertFalse(algs.isEmpty, "no blddb algs found for edge twist \(ufCase.pair)")
    }
}

// MARK: - AlgDatabase match: multi-alg keys, main-alg resolution, conjugates, mirrors

/// Exercises the multi-alg database format against real bundled data. Test vectors were
/// verified against the generated blddb_algs.json at conversion time:
/// - key U2LR'F'L'RU2L'RBLR' carries exactly the two written forms of one edge alg
///   ("d2 M U' M' d2 M U M'" and "U2 M' U' M U2 M U M'") — the false-positive that
///   motivated keeping every published notation per key;
/// - "L' U' L D2 L' U L D2" exists only as the generated M-mirror of
///   "R U R' D2 R U' R' D2".
final class AlgDatabaseMatchTests: XCTestCase {

    private func probe(_ moves: [String]) -> AnalyzedAlg {
        AnalyzedAlg(type: .mistake, moves: moves, startTime: 0, endTime: 0,
                    canceledMoves: nil, rawIndices: [])
    }

    /// The two-notations key from the user-reported false positive: both written forms
    /// must be listed, with the first published one as the default display.
    func testAmbiguousKeyCarriesAllWrittenForms() throws {
        let moves = ["U2", "L", "R'", "F'", "L'", "R", "U2", "L'", "R", "B", "L", "R'"]
        let match = try XCTUnwrap(AlgDatabase.shared.match(for: probe(moves)))
        XCTAssertFalse(match.isConjugate)
        XCTAssertEqual(match.alternatives.count, 2, "expected exactly 2 algs for this key")
        XCTAssertTrue(match.alternatives.contains("d2 M U' M' d2 M U M'"))
        XCTAssertTrue(match.alternatives.contains("U2 M' U' M U2 M U M'"))
        XCTAssertEqual(match.displayAlg, match.alternatives[0])
        XCTAssertFalse(match.usedMainAlg)
        XCTAssertNotNil(match.caseKey)
    }

    /// Setting a main alg for the case must flip the resolution to it.
    func testMainAlgResolvesAmbiguousKey() throws {
        let moves = ["U2", "L", "R'", "F'", "L'", "R", "U2", "L'", "R", "B", "L", "R'"]
        let first = try XCTUnwrap(AlgDatabase.shared.match(for: probe(moves)))
        let caseKey = try XCTUnwrap(first.caseKey)
        let preferred = try XCTUnwrap(
            first.alternatives.first { $0 != first.displayAlg })
        let previous = UserAlgStore.shared.mainAlg(forCase: caseKey)
        defer { UserAlgStore.shared.setMainAlg(previous, forCase: caseKey) }

        UserAlgStore.shared.setMainAlg(preferred, forCase: caseKey)
        let resolved = try XCTUnwrap(AlgDatabase.shared.match(for: probe(moves)))
        XCTAssertEqual(resolved.displayAlg, preferred)
        XCTAssertTrue(resolved.usedMainAlg)
    }

    /// With no main alg but exactly ONE of the user's alternatives in the key, that
    /// alternative settles the row — the display flips to it and it is reported as the user's
    /// alg for the key (so the reconstruction doesn't nag for a choice it can infer).
    func testSingleAlternativeResolvesAmbiguousKey() throws {
        let moves = ["U2", "L", "R'", "F'", "L'", "R", "U2", "L'", "R", "B", "L", "R'"]
        let first = try XCTUnwrap(AlgDatabase.shared.match(for: probe(moves)))
        let caseKey = try XCTUnwrap(first.caseKey)
        let other = try XCTUnwrap(first.alternatives.first { $0 != first.displayAlg })
        let previousMain = UserAlgStore.shared.mainAlg(forCase: caseKey)
        defer {
            UserAlgStore.shared.removeAlternative(other, forCase: caseKey)
            UserAlgStore.shared.setMainAlg(previousMain, forCase: caseKey)
        }
        UserAlgStore.shared.setMainAlg(nil, forCase: caseKey)
        UserAlgStore.shared.addAlternative(other, forCase: caseKey)

        let resolved = try XCTUnwrap(AlgDatabase.shared.match(for: probe(moves)))
        XCTAssertEqual(resolved.displayAlg, other)
        XCTAssertTrue(resolved.usedMainAlg)
        XCTAssertEqual(resolved.userAlgsInKey, [other])
    }

    /// Main + an equivalent alternative in the SAME key: the executed moves can't tell them
    /// apart, so both are reported (the reconstruction re-offers the picker) and an explicit
    /// per-row pick overrides the main.
    func testMainPlusEquivalentAlternativeStaysPickable() throws {
        let moves = ["U2", "L", "R'", "F'", "L'", "R", "U2", "L'", "R", "B", "L", "R'"]
        let first = try XCTUnwrap(AlgDatabase.shared.match(for: probe(moves)))
        let caseKey = try XCTUnwrap(first.caseKey)
        let main = first.displayAlg
        let other = try XCTUnwrap(first.alternatives.first { $0 != main })
        let previousMain = UserAlgStore.shared.mainAlg(forCase: caseKey)
        defer {
            UserAlgStore.shared.removeAlternative(other, forCase: caseKey)
            UserAlgStore.shared.setMainAlg(previousMain, forCase: caseKey)
        }
        UserAlgStore.shared.setMainAlg(main, forCase: caseKey)
        UserAlgStore.shared.addAlternative(other, forCase: caseKey)

        let resolved = try XCTUnwrap(AlgDatabase.shared.match(for: probe(moves)))
        XCTAssertEqual(resolved.displayAlg, main)
        XCTAssertEqual(resolved.userAlgsInKey, [main, other])
        let picked = try XCTUnwrap(AlgDatabase.shared.match(for: probe(moves), preferring: other))
        XCTAssertEqual(picked.displayAlg, other)
        XCTAssertTrue(picked.usedMainAlg)
    }

    /// Solve-mode auto-learning: an unambiguous row teaches the main alg when the case has
    /// none, and an *alternative* when the case's main is a different alg.
    func testRegisterAlgUsageLearnsMainThenAlternative() throws {
        let moves = ["L'", "U'", "L", "D2", "L'", "U", "L", "D2"]   // single published form
        let match = try XCTUnwrap(AlgDatabase.shared.match(for: probe(moves)))
        XCTAssertEqual(match.alternatives.count, 1, "test needs an unambiguous key")
        let caseKey = try XCTUnwrap(match.caseKey)
        let learned = match.displayAlg
        let previousMain = UserAlgStore.shared.mainAlg(forCase: caseKey)
        defer {
            UserAlgStore.shared.removeAlternative(learned, forCase: caseKey)
            UserAlgStore.shared.setMainAlg(previousMain, forCase: caseKey)
        }

        UserAlgStore.shared.setMainAlg(nil, forCase: caseKey)
        AlgDatabase.shared.registerAlgUsage(from: [probeCycle(moves)])
        XCTAssertEqual(UserAlgStore.shared.mainAlg(forCase: caseKey), learned)
        XCTAssertTrue(UserAlgStore.shared.alternatives(forCase: caseKey).isEmpty)

        // A different main for the same case: the executed alg is now an alternative.
        UserAlgStore.shared.setMainAlg("some other alg", forCase: caseKey)
        AlgDatabase.shared.registerAlgUsage(from: [probeCycle(moves)])
        XCTAssertEqual(UserAlgStore.shared.mainAlg(forCase: caseKey), "some other alg")
        XCTAssertEqual(UserAlgStore.shared.alternatives(forCase: caseKey), [learned])
    }

    /// Training auto-learn: an unambiguous execution teaches the case's main alg, exactly like
    /// a clean solve row does.
    func testTrainingLearnsMainFromUnambiguousExecution() throws {
        let moves = ["L'", "U'", "L", "D2", "L'", "U", "L", "D2"]   // single published form
        let match = try XCTUnwrap(AlgDatabase.shared.match(for: probe(moves)))
        XCTAssertEqual(match.alternatives.count, 1, "test needs an unambiguous key")
        let caseKey = try XCTUnwrap(match.caseKey)
        let learned = match.displayAlg
        let previousMain = UserAlgStore.shared.mainAlg(forCase: caseKey)
        defer {
            UserAlgStore.shared.removeAlternative(learned, forCase: caseKey)
            UserAlgStore.shared.setMainAlg(previousMain, forCase: caseKey)
        }

        UserAlgStore.shared.setMainAlg(nil, forCase: caseKey)
        let outcome = AlgDatabase.shared.learnAlgs(
            from: [execution(pair: "AB", moves: moves)], preferred: .corner)
        XCTAssertEqual(outcome.learnedMains, ["AB"])
        XCTAssertTrue(outcome.choices.isEmpty)
        XCTAssertTrue(outcome.newAlgs.isEmpty)
        XCTAssertEqual(UserAlgStore.shared.mainAlg(forCase: caseKey), learned)
        XCTAssertEqual(UserAlgStore.shared.status(forCase: caseKey), .assigned)
    }

    /// An execution several published algs share is not guessed at: the case starts asking the
    /// user (orange book icon), and their answer both records the alg and settles the question.
    func testTrainingAsksWhenExecutionIsAmbiguous() throws {
        // Find any key in the corner table carrying more than one published form.
        let ambiguous = try XCTUnwrap(ambiguousCornerKey(), "db has no multi-alg corner key")
        let caseKey = AlgDatabase.caseKey(forRawKey: ambiguous.key)
        let previousMain = UserAlgStore.shared.mainAlg(forCase: caseKey)
        defer {
            UserAlgStore.shared.clearChoice(forCase: caseKey)
            for alg in ambiguous.algs { UserAlgStore.shared.removeAlternative(alg, forCase: caseKey) }
            UserAlgStore.shared.setMainAlg(previousMain, forCase: caseKey)
        }
        UserAlgStore.shared.setMainAlg(nil, forCase: caseKey)

        let moves = AlgDatabase.moves(fromRawKey: ambiguous.key)
        let outcome = AlgDatabase.shared.learnAlgs(
            from: [execution(pair: "CD", moves: moves)], preferred: .corner)
        XCTAssertTrue(outcome.learnedMains.isEmpty, "an ambiguous execution must not be guessed")
        XCTAssertEqual(outcome.choices.map(\.pair), ["CD"])
        XCTAssertEqual(outcome.choices.first?.candidates, ambiguous.algs)
        XCTAssertEqual(UserAlgStore.shared.status(forCase: caseKey), .needsInput)
        XCTAssertNil(UserAlgStore.shared.mainAlg(forCase: caseKey))

        // Answering records the alg, which resolves the question by itself.
        let picked = try XCTUnwrap(ambiguous.algs.first)
        UserAlgStore.shared.recordUsage(picked, forCase: caseKey)
        XCTAssertEqual(UserAlgStore.shared.mainAlg(forCase: caseKey), picked)
        XCTAssertNil(UserAlgStore.shared.pendingCandidates(forCase: caseKey))
        XCTAssertEqual(UserAlgStore.shared.status(forCase: caseKey), .assigned)
    }

    /// A main alg that already sits among the candidates answers the question up front — the
    /// case never starts asking (the reconstruction's `userAlgsInKey` rule).
    func testTrainingSkipsAskWhenUserAlgResolvesTheKey() throws {
        let ambiguous = try XCTUnwrap(ambiguousCornerKey(), "db has no multi-alg corner key")
        let caseKey = AlgDatabase.caseKey(forRawKey: ambiguous.key)
        let previousMain = UserAlgStore.shared.mainAlg(forCase: caseKey)
        defer { UserAlgStore.shared.setMainAlg(previousMain, forCase: caseKey) }

        UserAlgStore.shared.setMainAlg(ambiguous.algs[0], forCase: caseKey)
        let outcome = AlgDatabase.shared.learnAlgs(
            from: [execution(pair: "CD", moves: AlgDatabase.moves(fromRawKey: ambiguous.key))],
            preferred: .corner)
        XCTAssertTrue(outcome.choices.isEmpty)
        XCTAssertNil(UserAlgStore.shared.pendingCandidates(forCase: caseKey))
        XCTAssertEqual(UserAlgStore.shared.status(forCase: caseKey), .assigned)
    }

    /// Forget everything the tests below record for a case, and put the user's main alg back.
    private func withCleanCase(_ moves: [String], _ body: (String) throws -> Void) rethrows {
        let caseKey = AlgDatabase.stateKey(execution(pair: "", moves: moves).state)
        let store = UserAlgStore.shared, custom = UserCustomAlgStore.shared
        let previousMain = store.mainAlg(forCase: caseKey)
        let previousAlts = store.alternatives(forCase: caseKey)
        func clear() {
            custom.entries(forState: caseKey).forEach(custom.discard)
            store.allAlgs(forCase: caseKey).forEach { store.removeAlg($0, forCase: caseKey) }
        }
        clear()
        defer {
            clear()
            store.setMainAlg(previousMain, forCase: caseKey)
            previousAlts.forEach { store.addAlternative($0, forCase: caseKey) }
        }
        try body(caseKey)
    }

    /// The reported bug: this alg isn't published, but it READS as a published one turned with an
    /// x2 regrip. It used to be announced as "alternative recorded" and filed under that wrapped
    /// text, which no list of the case's algs contains — so it was nowhere to be found.
    private let reportedNewAlg = ["R'", "D", "R", "R", "U'", "R'", "D", "R", "U",
                                  "R'", "D'", "R'", "D'", "R"]
    private let reportedNewAlgText = "R' D R2 U' R' D R U R' D' R' D' R"

    func testTrainingRecordsNewAlgAndAsksForItsSpelling() throws {
        try withCleanCase(reportedNewAlg) { caseKey in
            let run = execution(pair: "EF", moves: reportedNewAlg)
            let outcome = AlgDatabase.shared.learnAlgs(from: [run], preferred: .corner)
            XCTAssertEqual(outcome.newAlgs.map(\.pair), ["EF"])
            XCTAssertEqual(outcome.newAlgs.first?.moves, reportedNewAlg)
            XCTAssertTrue(outcome.learnedMains.isEmpty && outcome.learnedAlternatives.isEmpty,
                          "a new alg is reported once, as new")

            // Recorded, findable in the case's alg list, and waiting for the user.
            XCTAssertEqual(UserAlgStore.shared.mainAlg(forCase: caseKey), reportedNewAlgText)
            XCTAssertTrue(AlgDatabase.shared.algs(solving: run.state, preferred: .corner)
                .contains { $0.display == reportedNewAlgText })
            XCTAssertEqual(UserAlgStore.shared.status(forCase: caseKey), .needsInput)
            let entry = try XCTUnwrap(UserCustomAlgStore.shared.unspelled(forState: caseKey).first)
            XCTAssertEqual(RawMoveKey.canonical(entry.executedMoves).key, entry.rawKey)

            // Executing it again is no news.
            let again = AlgDatabase.shared.learnAlgs(from: [run], preferred: .corner)
            XCTAssertTrue(again.newAlgs.isEmpty && again.learnedMains.isEmpty
                          && again.learnedAlternatives.isEmpty)

            // Spelling it out replaces the guess everywhere and settles the question.
            let spelled = "R' D R2 U' R' D R U R' D' R' D' r x'"
            UserCustomAlgStore.shared.add(CustomAlgEntry(
                table: entry.table, rawKey: entry.rawKey, stateKey: caseKey, display: spelled))
            XCTAssertEqual(UserAlgStore.shared.allAlgs(forCase: caseKey), [spelled])
            XCTAssertEqual(UserAlgStore.shared.status(forCase: caseKey), .assigned)
            XCTAssertFalse(AlgDatabase.shared.algs(solving: run.state, preferred: .corner)
                .contains { $0.display == reportedNewAlgText })
        }
    }

    /// With a main alg already set, the new alg joins as an alternative — and discarding it
    /// leaves the case exactly as it was.
    func testNewAlgBecomesAlternativeAndCanBeDiscarded() throws {
        try withCleanCase(reportedNewAlg) { caseKey in
            UserAlgStore.shared.setMainAlg("some other alg", forCase: caseKey)
            _ = AlgDatabase.shared.learnAlgs(
                from: [execution(pair: "EF", moves: reportedNewAlg)], preferred: .corner)
            XCTAssertEqual(UserAlgStore.shared.mainAlg(forCase: caseKey), "some other alg")
            XCTAssertEqual(UserAlgStore.shared.alternatives(forCase: caseKey), [reportedNewAlgText])

            let entry = try XCTUnwrap(UserCustomAlgStore.shared.unspelled(forState: caseKey).first)
            UserCustomAlgStore.shared.discard(entry)
            XCTAssertEqual(UserAlgStore.shared.allAlgs(forCase: caseKey), ["some other alg"])
            XCTAssertEqual(UserAlgStore.shared.status(forCase: caseKey), .assigned)
            XCTAssertNil(AlgDatabase.shared.table(.corner)?[entry.rawKey])
        }
    }

    /// What the bug left behind on a device — the same moves filed as a wrapped reading — is
    /// taken over by the recorded alg instead of sitting next to it.
    func testNewAlgReplacesItsOldWrappedText() throws {
        try withCleanCase(reportedNewAlg) { caseKey in
            let wrapped = "x2 R' U R2 D' R' U R D R' U' R' U' R x2"   // what it was filed as
            UserAlgStore.shared.setMainAlg("some other alg", forCase: caseKey)
            UserAlgStore.shared.addAlternative(wrapped, forCase: caseKey)
            _ = AlgDatabase.shared.learnAlgs(
                from: [execution(pair: "EF", moves: reportedNewAlg)], preferred: .corner)
            XCTAssertEqual(UserAlgStore.shared.alternatives(forCase: caseKey), [reportedNewAlgText])
        }
    }

    /// Solve mode records a new alg the same way, and the reconstruction then recognizes the row.
    func testCleanSolveRecordsNewAlg() throws {
        try withCleanCase(reportedNewAlg) { caseKey in
            AlgDatabase.shared.registerAlgUsage(from: [probeCycle(reportedNewAlg)])
            XCTAssertEqual(UserAlgStore.shared.mainAlg(forCase: caseKey), reportedNewAlgText)
            XCTAssertEqual(UserAlgStore.shared.status(forCase: caseKey), .needsInput)
            let match = try XCTUnwrap(AlgDatabase.shared.match(for: probeCycle(reportedNewAlg)))
            XCTAssertFalse(match.isConjugate)
            XCTAssertEqual(match.displayAlg, reportedNewAlgText)
        }
    }

    /// An execution with a taken-back mistake in it is not a clean performance of anything.
    func testNewAlgIsNotLearnedFromCorrectedExecution() throws {
        let fumbled = ["U", "U'"] + reportedNewAlg
        withCleanCase(fumbled) { caseKey in
            let outcome = AlgDatabase.shared.learnAlgs(
                from: [execution(pair: "EF", moves: fumbled)], preferred: .corner)
            XCTAssertTrue(outcome.newAlgs.isEmpty)
            XCTAssertTrue(UserAlgStore.shared.allAlgs(forCase: caseKey).isEmpty)
        }
    }

    /// A published alg turned with the cube held differently isn't published for THIS case, so
    /// it is recorded and asked about like any other new alg — the user says whether they
    /// regripped. When its notation has slices in it, the guess keeps that notation.
    func testRegrippedPublishedAlgIsRecordedAsNew() throws {
        let published = "U2 M' U' M U2 M U M'"
        let outer = try XCTUnwrap(AlgCorrectionInsert.outerMoves(
            of: (["x"] + published.split(separator: " ").map(String.init) + ["x'"])))
        let key = RawMoveKey.canonical(outer).key
        guard !AlgDBTable.allCases.contains(where: { AlgDatabase.shared.table($0)?[key] != nil })
        else { throw XCTSkip("the db now publishes this alg in the rotated frame too") }

        try withCleanCase(outer) { caseKey in
            let outcome = AlgDatabase.shared.learnAlgs(
                from: [execution(pair: "GH", moves: outer)], preferred: .edge)
            XCTAssertEqual(outcome.newAlgs.map(\.pair), ["GH"])
            XCTAssertEqual(UserAlgStore.shared.status(forCase: caseKey), .needsInput)
            let guess = try XCTUnwrap(outcome.newAlgs.first?.guess)
            XCTAssertEqual(AlgDatabase.rawKey(ofAlg: guess), key, "a guess must be the same moves")
            XCTAssertTrue(guess.contains("M"), guess)
        }
    }

    /// A training execution built the way the session records one: the case state is exactly
    /// what replaying the moves from solved produces.
    private func execution(pair: String, moves: [String]) -> AlgDatabase.TrainingExecution {
        var state = CubeState()
        for m in moves { state.applyMoveString(m) }
        return .init(pair: pair, state: state, moves: moves)
    }

    /// A corner-table key with more than one published alg, if the db has one.
    private func ambiguousCornerKey() -> (key: String, algs: [String])? {
        AlgDatabase.shared.table(.corner)?
            .filter { $0.value.count > 1 }
            .sorted { $0.key < $1.key }        // deterministic pick
            .first
            .map { ($0.key, $0.value) }
    }

    /// `registerAlgUsage` skips `.mistake` rows, so give it a real alg type.
    private func probeCycle(_ moves: [String]) -> AnalyzedAlg {
        AnalyzedAlg(type: .cornerCycle(letters: "", stickers: "", buffer: "UFR"),
                    moves: moves, startTime: 0, endTime: 0,
                    canceledMoves: nil, rawIndices: [])
    }

    /// An M-mirror generated at conversion time must be directly matchable.
    func testMirroredAlgMatches() throws {
        let moves = ["L'", "U'", "L", "D2", "L'", "U", "L", "D2"]
        let match = try XCTUnwrap(AlgDatabase.shared.match(for: probe(moves)))
        XCTAssertEqual(match.table, .corner)
        XCTAssertEqual(match.displayAlg, "L' U' L D2 L' U L D2")
        XCTAssertFalse(match.isConjugate)
    }

    /// A 2-move setup around a published comm: the whole sequence isn't published (in any
    /// rotation — verified against the generated json), so it must resolve as a conjugate,
    /// preferring the deeper plain setup over a shallower orbit-matched middle.
    func testTwoMoveSetupConjugateDetected() throws {
        let comm = ["R", "U", "R'", "D2", "R", "U'", "R'", "D2"]
        let moves = ["U", "B"] + comm + ["B'", "U'"]
        let match = try XCTUnwrap(AlgDatabase.shared.match(for: probe(moves)))
        XCTAssertTrue(match.isConjugate)
        XCTAssertEqual(match.displayAlg, "U B R U R' D2 R U' R' D2 B' U'")
        XCTAssertTrue(match.alternatives.isEmpty, "conjugate hits never drive the ambiguity UI")
        XCTAssertNil(match.caseKey)
    }

    /// The alg started one move late: `U2 R' U R D R' U' R U2 D'` is published in no rotation,
    /// but rotating the stream by one (`R' U R D R' U' R U2 D' U2`, whose seam `U2 … U2`
    /// cancels) is the published `R' U R D R' U' R D'`. The reading wraps the shifted-off
    /// prefix around it, which expands back to exactly what was turned.
    func testCyclicShiftConjugateDetected() throws {
        let moves = ["U2", "R'", "U", "R", "D", "R'", "U'", "R", "U2", "D'"]
        XCTAssertNil(AlgDatabase.shared.table(.corner)?[RawMoveKey.canonical(moves).key],
                     "precondition: the executed stream itself is not published")
        let match = try XCTUnwrap(AlgDatabase.shared.match(for: probe(moves)))
        XCTAssertTrue(match.isConjugate)
        XCTAssertEqual(match.displayAlg, "U2 R' U R D R' U' R D' U2")
        XCTAssertTrue(match.alternatives.isEmpty, "conjugate hits never drive the ambiguity UI")
        XCTAssertNil(match.caseKey)
    }

    /// The other reading of the same mechanism: when the SUFFIX is what belongs at the front
    /// (`X = A·Y` with `Y·A` published), the display wraps the suffix's inverse — the shorter
    /// of the two wrappers always wins, so a 1-move tail beats a 7-move head.
    func testCyclicShiftPrefersShorterSuffixWrapper() throws {
        let moves = ["F", "R2", "D2", "B", "F'", "R2", "U2", "B'"]
        let match = try XCTUnwrap(AlgDatabase.shared.match(for: probe(moves)))
        XCTAssertTrue(match.isConjugate)
        XCTAssertEqual(match.displayAlg, "B S' U2 R2 S R2 U2 B'")
        XCTAssertEqual(match.table, .edge)
    }

    /// Every conjugate reading must be an exact restatement of the executed moves — turning
    /// the displayed alg has to leave the cube in the state the executed stream did (centers
    /// included, so a wrapper that didn't cancel would show up).
    func testCyclicShiftDisplayTurnsTheSameCube() throws {
        for moves in [["U2", "R'", "U", "R", "D", "R'", "U'", "R", "U2", "D'"],
                      ["F", "R2", "D2", "B", "F'", "R2", "U2", "B'"]] {
            let match = try XCTUnwrap(AlgDatabase.shared.match(for: probe(moves)))
            let shown = CubeRenderModel.apply(CubeRenderModel.solved(),
                                              sequence: match.displayAlg.split(separator: " ")
                                                  .map(String.init))
            XCTAssertEqual(shown, CubeRenderModel.apply(CubeRenderModel.solved(), sequence: moves),
                           "\(match.displayAlg) must be the same turns as \(moves.joined(separator: " "))")
        }
    }

    /// A published alg executed verbatim must NOT be reported as a conjugate even when its
    /// outer moves happen to start/end with an inverse pair (direct hits take precedence).
    func testDirectHitBeatsConjugateReading() throws {
        // "F R U R' D2 R U' R' D2 F'" is itself published in the corner table.
        let moves = ["F", "R", "U", "R'", "D2", "R", "U'", "R'", "D2", "F'"]
        let match = try XCTUnwrap(AlgDatabase.shared.match(for: probe(moves)))
        XCTAssertFalse(match.isConjugate)
        XCTAssertEqual(match.table, .corner)
    }

    // MARK: - Re-inserting a corrected mistake into a matched alg

    /// Real capture: an edge comm executed with an extra `F F'` taken back mid-alg. The reduced
    /// stream matches the blddb edge alg `U E R' E R2 E' R' U' E'`; the cancelled `F F'` must be
    /// put back where it was executed and, because the preceding `E` drifts the frame, relabeled
    /// to `R R'`.
    func testCorrectedMistakeReinsertedAndRelabeledThroughDrift() throws {
        let raw = parseMoves("U D' U F F' F' U D' L L U' D F' U' D U'")
        let canonical = RawMoveKey.canonical(raw)
        XCTAssertEqual(canonical.correctionIndices, [3, 4])
        let match = try XCTUnwrap(AlgDatabase.shared.match(
            for: AnalyzedAlg(type: .edgeCycle(letters: "", stickers: "", buffer: "UF"),
                             moves: raw, startTime: 0, endTime: 0,
                             canceledMoves: nil, rawIndices: [])))
        let pieces = try XCTUnwrap(AlgCorrectionInsert.insert(
            displayTokens: match.displayAlg.split(separator: " ").map(String.init),
            rawMoves: raw, correctionIndices: match.correctionIndices))
        let rendered = pieces.map { $0.isCorrection ? "[\($0.token)]" : $0.token }.joined(separator: " ")
        XCTAssertEqual(rendered, "U E [R] [R'] R' E R2 E' R' U' E'")
    }

    /// No slice before the correction → no relabeling; the extras stay on their executed face.
    func testCorrectedMistakeWithoutDriftKeepsFace() throws {
        let pieces = try XCTUnwrap(AlgCorrectionInsert.insert(
            displayTokens: ["R", "U", "R'", "U'"],
            rawMoves: ["R", "F", "F'", "U", "R'", "U'"], correctionIndices: [1, 2]))
        let rendered = pieces.map { $0.isCorrection ? "[\($0.token)]" : $0.token }.joined(separator: " ")
        XCTAssertEqual(rendered, "R [F] [F'] U R' U'")
    }

    /// A corrected mistake in a row whose trailing move cancelled into the next alg: the seam
    /// algebra is applied to the db alg FIRST (`M'` + cancelled `R'` → `r`), then the corrections
    /// are re-inserted into the merged tokens — the row keeps native notation instead of falling
    /// back to raw outer moves (the `SolveAnalysisView.correctedPieces` composition; before it,
    /// any corrected row at a cancelled seam rendered raw, showing `M` as `L' R`).
    func testCorrectedMistakeAtCancelledSeamKeepsNativeNotation() throws {
        // "M D R' E R2 E' R' D' M'" executed with an F F' take-back after the R', and the
        // alg's final R' cancelled into the next alg (a synthetic seam slot, never executed).
        let executed = parseMoves("L' R F R' F F' B F' U U B' F R' F' L")
        let fullMoves = executed + ["R'"]
        let canonical = RawMoveKey.canonical(fullMoves)
        XCTAssertEqual(canonical.correctionIndices, [4, 5])
        let seamTokens = MoveTokenAlgebra.applySeams(
            displayAlg: "M D R' E R2 E' R' D' M'",
            leadingCancel: [], applyLeading: false,
            trailingCancel: ["R'"], applyTrailing: true)
        XCTAssertEqual(seamTokens.joined(separator: " "), "M D R' E R2 E' R' D' r")
        let pieces = try XCTUnwrap(AlgCorrectionInsert.insert(
            displayTokens: seamTokens, rawMoves: executed,
            correctionIndices: canonical.correctionIndices))
        let rendered = pieces.map { $0.isCorrection ? "[\($0.token)]" : $0.token }.joined(separator: " ")
        XCTAssertEqual(rendered, "M D R' [D] [D'] E R2 E' R' D' r")
    }

    /// A taken-back move executed right next to an IDENTICAL alg move: canonical's
    /// adjacent-inverse scan flags overlapping pairs, so it reports all three of
    /// `R' | R R'` as cancelled. Blaming all three re-inserted one move too many — the
    /// line no longer turned what the hands turned, and because `buildNative` only
    /// replays native tokens that reproduce the row's raw transition, the 3D player
    /// silently dropped the whole row back to raw outer moves (the reported bug: the
    /// alg's `S` played back as `F' B`). Only the true extras may be blamed.
    func testCorrectionAdjacentToIdenticalAlgMoveBlamesOnlyTheExtras() throws {
        // "R' U S R2 S' R2 U' R" (blddb edge) executed with an R R' taken back right
        // after its own opening R'.
        let executed = parseMoves("R' R R' U F' B U U F B' R R U' R")
        let canonical = RawMoveKey.canonical(executed)
        XCTAssertEqual(canonical.correctionIndices, [0, 1, 2], "canonical over-reports here")
        let match = try XCTUnwrap(AlgDatabase.shared.match(
            for: AnalyzedAlg(type: .edgeCycle(letters: "", stickers: "", buffer: "UF"),
                             moves: executed, startTime: 0, endTime: 0,
                             canceledMoves: nil, rawIndices: [])))
        XCTAssertEqual(match.displayAlg, "R' U S R2 S' R2 U' R")
        let pieces = try XCTUnwrap(AlgCorrectionInsert.insert(
            displayTokens: match.displayAlg.split(separator: " ").map(String.init),
            rawMoves: executed, correctionIndices: match.correctionIndices))
        let rendered = pieces.map { $0.isCorrection ? "[\($0.token)]" : $0.token }.joined(separator: " ")
        XCTAssertEqual(rendered, "R' [R] [R'] U S R2 S' R2 U' R")

        // ...and the row therefore still replays natively: the slice stays a slice.
        let scramble = CubeRenderModel.apply(CubeRenderModel.solved(),
                                             sequence: executed.reversed().map(inverseToken))
        let row = ReconstructionSchedule.NativeRow(
            rawMoves: executed,
            rawTimes: (0..<executed.count).map { 1.0 + Double($0) * 0.1 },
            rawIndices: Array(executed.indices), algIndex: 0,
            nativeTokens: pieces.map(\.token))
        let schedule = try XCTUnwrap(ReconstructionSchedule.buildNative(
            rows: [row], scramble: scramble, memoTime: 0.9))
        XCTAssertTrue(schedule.moves.contains { $0.base == "S" },
                      "the player must keep the slice, not its F' B components")
        XCTAssertEqual(schedule.settledState(at: schedule.finishTime + 1), CubeRenderModel.solved())
    }

    /// Field capture (the reported bug, from the app's own per-row dump): the edge comm
    /// `R' U S R2 S' R2 U' R` executed with the `R2` turned as two `R'` and a wobble inside
    /// it, so the stream ends `… R' R' R R'`. Only TWO of those four moves are extra, but
    /// canonical flags three; blaming all three broke the line and dropped the row to raw
    /// in the player, where the `S` showed as `F' B`. Note the stream is not a literal
    /// expansion of the alg either — the slice arrives as `B F'`, the alg writes `F' B`.
    func testWobbleInsideAHalfTurnBlamesOnlyTheExtras() throws {
        let executed = parseMoves("R' U B F' U U B' F R' R' R R' U' R")
        let canonical = RawMoveKey.canonical(executed)
        XCTAssertEqual(canonical.correctionIndices, [9, 10, 11], "canonical flags one too many")
        let match = try XCTUnwrap(AlgDatabase.shared.match(
            for: AnalyzedAlg(type: .edgeCycle(letters: "", stickers: "", buffer: "UF"),
                             moves: executed, startTime: 0, endTime: 0,
                             canceledMoves: nil, rawIndices: [])))
        XCTAssertEqual(match.displayAlg, "R' U S R2 S' R2 U' R")
        let pieces = try XCTUnwrap(AlgCorrectionInsert.insert(
            displayTokens: match.displayAlg.split(separator: " ").map(String.init),
            rawMoves: executed, correctionIndices: match.correctionIndices))
        XCTAssertEqual(pieces.filter(\.isCorrection).count, 2)
        let rendered = pieces.map { $0.isCorrection ? "[\($0.token)]" : $0.token }.joined(separator: " ")
        XCTAssertEqual(rendered, "R' U S R2 S' R2 [R] [R'] U' R")

        // The row must still replay natively — that is the whole point.
        let scramble = CubeRenderModel.apply(CubeRenderModel.solved(),
                                             sequence: executed.reversed().map(inverseToken))
        let row = ReconstructionSchedule.NativeRow(
            rawMoves: executed,
            rawTimes: (0..<executed.count).map { 1.0 + Double($0) * 0.1 },
            rawIndices: Array(executed.indices), algIndex: 0,
            nativeTokens: pieces.map(\.token))
        let schedule = try XCTUnwrap(ReconstructionSchedule.buildNative(
            rows: [row], scramble: scramble, memoTime: 0.9))
        XCTAssertTrue(schedule.moves.contains { $0.base == "S" },
                      "the player must keep the slice, not its F' B components")
        XCTAssertEqual(schedule.settledState(at: schedule.finishTime + 1), CubeRenderModel.solved())
    }

    /// Inverse of one notation token, for building a scramble from a solution.
    private func inverseToken(_ token: String) -> String {
        token.hasSuffix("'") ? String(token.dropLast())
            : token.hasSuffix("2") ? token
            : token + "'"
    }
}

// MARK: - MoveTokenAlgebra (seam-cancellation display algebra)

/// The layer arithmetic and drift relabeling behind the solution card's seam merging
/// (`MoveTokenAlgebra`). The field bug: a cancellation into a slice/wide edge token was
/// appended instead of merged (`… U M R'` / `R l' U …`), showing moves the hands never
/// turned and breaking the 3D player's token↔timestamp mapping.
final class MoveTokenAlgebraTests: XCTestCase {

    private let allTokens: [String] = CubeRenderModel.allBases.flatMap { b in
        ["", "2", "'"].map { String(b) + $0 }
    }

    /// Every combine result must reproduce the pair's state in the render model
    /// (the geometric source of truth the 3D player uses).
    func testCombineSoundAgainstRenderModel() {
        var merges = 0
        for a in allTokens {
            for b in allTokens {
                guard let c = MoveTokenAlgebra.combine(a, b) else { continue }
                merges += 1
                let pair = CubeRenderModel.apply(CubeRenderModel.solved(), sequence: [a, b])
                switch c {
                case .identity:
                    XCTAssertEqual(pair, CubeRenderModel.solved(), "\(a) \(b)")
                case .single(let t):
                    XCTAssertEqual(pair, CubeRenderModel.apply(CubeRenderModel.solved(), sequence: [t]),
                                   "\(a) \(b) → \(t)")
                }
            }
        }
        XCTAssertGreaterThan(merges, 300)   // all same-axis pairs actually combine
        XCTAssertNil(MoveTokenAlgebra.combine("U", "R"))
    }

    func testCombineSpotCases() {
        XCTAssertEqual(MoveTokenAlgebra.combine("M", "R'"), .single("r'"))
        XCTAssertEqual(MoveTokenAlgebra.combine("R", "l'"), .single("x"))
        XCTAssertEqual(MoveTokenAlgebra.combine("S'", "B"), .single("b"))
        XCTAssertEqual(MoveTokenAlgebra.combine("b", "F'"), .single("z'"))
        XCTAssertEqual(MoveTokenAlgebra.combine("U2", "U"), .single("U'"))
        XCTAssertEqual(MoveTokenAlgebra.combine("r'", "x"), .single("L'"))
        XCTAssertEqual(MoveTokenAlgebra.combine("z'", "z"), .identity)
    }

    /// The drift map must agree with where the render model's center stickers end up:
    /// map[f] == the center sitting at position f after the sequence.
    func testDriftFaceMapMatchesCenters() {
        let normals: [Character: SIMD3<Int>] = [
            "U": SIMD3(0, 1, 0), "D": SIMD3(0, -1, 0), "R": SIMD3(1, 0, 0),
            "L": SIMD3(-1, 0, 0), "F": SIMD3(0, 0, 1), "B": SIMD3(0, 0, -1),
        ]
        var seed: UInt64 = 0x5eed
        func rnd(_ n: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int(seed >> 33) % n
        }
        for _ in 0..<200 {
            let seq = (0..<(1 + rnd(8))).map { _ in allTokens[rnd(allTokens.count)] }
            let map = MoveTokenAlgebra.driftFaceMap(of: seq)
            let state = CubeRenderModel.apply(CubeRenderModel.solved(), sequence: seq)
            for (f, n) in normals {
                let center = state.stickers[CubeRenderModel.Sticker(pos: n, normal: n)]!
                XCTAssertEqual(String(map[f]!), center.rawValue, "seq \(seq) face \(f)")
            }
        }
    }

    /// User-reported case 1: `… U' L' U M | l' U R' E R U'` executed as one `L'` at the
    /// seam (hardware cancel `R`). Display must read `… U' L' U L' | U R' E R U'` — same
    /// physical move count as the recorded stream — not `… U M R' | R l' U …`.
    func testSeamSliceWideMergesToSingleOuterMove() throws {
        let tail = MoveTokenAlgebra.applySeams(displayAlg: "U' L' U M",
                                               leadingCancel: [], applyLeading: false,
                                               trailingCancel: ["R"], applyTrailing: true)
        let head = MoveTokenAlgebra.applySeams(displayAlg: "l' U R' E R U'",
                                               leadingCancel: ["R"], applyLeading: true,
                                               trailingCancel: [], applyTrailing: false)
        XCTAssertEqual(tail, ["U'", "L'", "U", "r'"])
        XCTAssertEqual(head, ["x", "U", "R'", "E", "R", "U'"])
        let (t, h) = try XCTUnwrap(MoveTokenAlgebra.combineSeamResidue(tail: tail, head: head))
        XCTAssertEqual(t, ["U'", "L'", "U", "L'"])
        XCTAssertEqual(h, ["U", "R'", "E", "R", "U'"])
    }

    /// ...but that combination is a CARD rendering of the seam as a whole: it moves a token
    /// across the row boundary, so NEITHER row reproduces its own raw transition afterwards.
    /// `ReconstructionSchedule.buildNative` accepts a row's native tokens only when they do,
    /// so the 3D player must keep the split form (`SolveAnalysisView.ResolvedRow.playerTokens`)
    /// — with the combined form both rows silently replayed as raw outer moves and every
    /// slice in them showed as its wire components (`M` as `L' R`, `S` as `F' B`).
    func testCombinedSeamResidueBreaksPerRowReplay() throws {
        let solved = CubeRenderModel.solved()
        // What the hardware recorded per row: each alg minus the cancelled `R` at the seam.
        let tailTruth = CubeRenderModel.apply(
            CubeRenderModel.apply(solved, sequence: ["U'", "L'", "U", "M"]), token: "R'")
        let headTruth = CubeRenderModel.apply(
            CubeRenderModel.apply(solved, token: "R"), sequence: ["l'", "U", "R'", "E", "R", "U'"])

        let tail = ["U'", "L'", "U", "r'"], head = ["x", "U", "R'", "E", "R", "U'"]
        XCTAssertEqual(CubeRenderModel.apply(solved, sequence: tail), tailTruth,
                       "the split form must replay the row exactly")
        XCTAssertEqual(CubeRenderModel.apply(solved, sequence: head), headTruth)

        let (t, h) = try XCTUnwrap(MoveTokenAlgebra.combineSeamResidue(tail: tail, head: head))
        XCTAssertNotEqual(CubeRenderModel.apply(solved, sequence: t), tailTruth,
                          "combining moves the frame change onto the neighbour")
        XCTAssertNotEqual(CubeRenderModel.apply(solved, sequence: h), headTruth)
        // Together they still cover the seam — only the boundary moved.
        XCTAssertEqual(CubeRenderModel.apply(solved, sequence: t + h),
                       CubeRenderModel.apply(solved, sequence: tail + head))
    }

    /// User-reported case 2: `… R U S' | S U' R` with the whole seam cancelled (hardware
    /// `F B'`): `S' B F' = z'`, `F B' S = z`, and the z'·z regrip pair disappears —
    /// display `… R U | U' R`, zero seam moves, matching the recorded stream.
    func testSeamFullSliceCancellationDisappears() throws {
        let tail = MoveTokenAlgebra.applySeams(displayAlg: "R U S'",
                                               leadingCancel: [], applyLeading: false,
                                               trailingCancel: ["F", "B'"], applyTrailing: true)
        let head = MoveTokenAlgebra.applySeams(displayAlg: "S U' R",
                                               leadingCancel: ["F", "B'"], applyLeading: true,
                                               trailingCancel: [], applyTrailing: false)
        XCTAssertEqual(tail, ["R", "U", "z'"])
        XCTAssertEqual(head, ["z", "U'", "R"])
        let (t, h) = try XCTUnwrap(MoveTokenAlgebra.combineSeamResidue(tail: tail, head: head))
        XCTAssertEqual(t, ["R", "U"])
        XCTAssertEqual(h, ["U'", "R"])
    }

    /// A trailing cancel is reported in the HARDWARE frame; when the alg's own slices
    /// drifted the frame, the merge must relabel it back into notation faces first
    /// (after `R U S`, the hardware's `U` is the notation's `R`).
    func testTrailingCancelRelabeledThroughDrift() {
        let tokens = MoveTokenAlgebra.applySeams(displayAlg: "R U S",
                                                 leadingCancel: [], applyLeading: false,
                                                 trailingCancel: ["U"], applyTrailing: true)
        XCTAssertEqual(tokens, ["R", "U", "S", "R'"])
    }

    /// Never cancel more than the analyzer found: two plain content tokens meeting at a
    /// seam are two real hand moves and must stay separate.
    func testResidueNeverMergesPlainContent() {
        XCTAssertNil(MoveTokenAlgebra.combineSeamResidue(tail: ["R", "U'"], head: ["U", "R'"]))
    }

    /// A rotation residue combining with a content token lands on the content side,
    /// so each row's tokens keep covering that row's raw events.
    func testResidueLandsOnContentSide() throws {
        let (t, h) = try XCTUnwrap(MoveTokenAlgebra.combineSeamResidue(tail: ["R", "U", "z'"],
                                                                       head: ["f", "U'"]))
        XCTAssertEqual(t, ["R", "U"])
        XCTAssertEqual(h, ["B", "U'"])
    }

    /// User-reported case 3 (real capture): the second alg opened with a mistake taken
    /// straight back (`R' 8.51 R 8.96`). Those two re-inserted red moves sit BEFORE the alg's
    /// own leading token, so the seam's two bookkeeping rotations never met each other and the
    /// card showed `… R U' x' | R' R x U' R U …`. A taken-back pair does nothing to the cube,
    /// so the residue must resolve straight across it: the rotations disappear and the red
    /// moves stay exactly where they were executed.
    func testSeamResidueCombinesAcrossReinsertedCorrection() throws {
        let moves = parseMoves("R U R' U' L R' F R F' R' R F' R F L' L L' R U' R' U R'")
        let analysis = SolveAnalyzer.analyze(moves: moves, times: syntheticTimes(for: moves))
        XCTAssertEqual(analysis.count, 2)
        XCTAssertEqual(analysis[0].canceledMoves, "L'")

        // Row 0: clean match; the trailing cancel merges into the alg's edge `r'` → `x'`.
        let first = try XCTUnwrap(AlgDatabase.shared.match(for: analysis[0]))
        let tail = MoveTokenAlgebra.applySeams(displayAlg: first.displayAlg,
                                               leadingCancel: [], applyLeading: false,
                                               trailingCancel: ["L'"], applyTrailing: true)
        XCTAssertEqual(tail.last, "x'")

        // Row 1: matched after the corrected mistake; the leading cancel merges into the alg's
        // `r` → `x`, and the taken-back `R' R` is re-inserted in front of it.
        let second = try XCTUnwrap(AlgDatabase.shared.match(for: analysis[1]))
        let algTokens = MoveTokenAlgebra.applySeams(displayAlg: second.displayAlg,
                                                    leadingCancel: ["L'"], applyLeading: true,
                                                    trailingCancel: [], applyTrailing: false)
        XCTAssertEqual(algTokens.first, "x")
        let executed = Array(analysis[1].moves.dropFirst())   // drop the synthetic seam slot
        let pieces = try XCTUnwrap(AlgCorrectionInsert.insert(
            displayTokens: algTokens, rawMoves: executed,
            correctionIndices: Set(second.correctionIndices.map { $0 - 1 })))
        XCTAssertEqual(Array(pieces.prefix(2).map(\.token)), ["R'", "R"])
        XCTAssertTrue(pieces.prefix(2).allSatisfy(\.isCorrection))

        let head = pieces.map(\.token)
        XCTAssertNil(MoveTokenAlgebra.combineSeamResidue(tail: tail, head: head),
                     "the two rotations don't meet without looking past the re-inserted moves")
        let (t, h) = try XCTUnwrap(MoveTokenAlgebra.combineSeamResidue(tail: tail, head: head,
                                                                       headSkip: 2))
        XCTAssertFalse(t.contains(where: MoveTokenAlgebra.isRotation), "\(t)")
        XCTAssertFalse(h.contains(where: MoveTokenAlgebra.isRotation), "\(h)")
        XCTAssertEqual(Array(h.prefix(2)), ["R'", "R"], "the red moves stay put")
        // Same state, same physical moves as the hardware recorded — only the seam's
        // bookkeeping went away.
        let solved = CubeRenderModel.solved()
        XCTAssertEqual(CubeRenderModel.apply(solved, sequence: t + h),
                       CubeRenderModel.apply(solved, sequence: tail + head))
    }

    /// Symmetric case: the take-back sits at the END of the first row, behind its residue.
    func testSeamResidueCombinesAcrossTrailingReinsertedCorrection() throws {
        let (t, h) = try XCTUnwrap(MoveTokenAlgebra.combineSeamResidue(
            tail: ["R", "U", "z'", "F", "F'"], head: ["z", "R"], tailSkip: 2))
        XCTAssertEqual(t, ["R", "U", "F", "F'"])
        XCTAssertEqual(h, ["R"])
    }

    /// Only a net-identity detour may be crossed: skipping over real content moves would
    /// claim the rotation happened somewhere the hands never were.
    func testSeamResidueRefusesToCrossContentMoves() {
        XCTAssertNil(MoveTokenAlgebra.combineSeamResidue(tail: ["R", "U", "z'"],
                                                         head: ["U", "z", "R"], headSkip: 1))
        XCTAssertNil(MoveTokenAlgebra.combineSeamResidue(tail: ["R", "z'", "U"],
                                                         head: ["z", "R"], tailSkip: 1))
    }

    /// Legacy same-face partial merge still works through the general algebra
    /// (leading `U2` under a cancelled `U` reads `U'`).
    func testPartialOuterMergeUnchanged() {
        let tokens = MoveTokenAlgebra.applySeams(displayAlg: "U2 R U' R'",
                                                 leadingCancel: ["U"], applyLeading: true,
                                                 trailingCancel: [], applyTrailing: false)
        XCTAssertEqual(tokens, ["U'", "R", "U'", "R'"])
    }
}
