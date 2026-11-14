import XCTest
@testable import BLDTrainer

/// Tests for the extra-move mistake detector. The core idea (per the feature): take a random
/// scramble, use its inverse as the solution, splice one extra move into the middle, and the
/// detector — given only the final tracked state — must name that extra move (or its class).
/// Since the orbit-table refactor, a mistake at the END of the solve must be named *exactly*
/// (M, not "one of M/E/S"), because the exact pass maps the full state incl. the orbit vector.
final class SolveMistakeDetectorTests: XCTestCase {

    // MARK: - Helpers

    private static let outerMoves = ["U", "U'", "U2", "R", "R'", "R2", "F", "F'", "F2",
                                     "D", "D'", "D2", "L", "L'", "L2", "B", "B'", "B2"]

    /// Deterministic xorshift RNG so failures are reproducible (see the flaky-test note in CLAUDE.md).
    private struct RNG {
        var s: UInt64
        mutating func next(_ n: Int) -> Int {
            s ^= s << 13; s ^= s >> 7; s ^= s << 17
            return Int(s % UInt64(n))
        }
    }

    private func state(of moves: [String]) -> CubeState {
        var s = CubeState.solved
        moves.forEach { s.applyMoveString($0) }
        return s
    }

    private func randomMoves(_ count: Int, _ rng: inout RNG) -> [String] {
        (0..<count).map { _ in Self.outerMoves[rng.next(Self.outerMoves.count)] }
    }

    private func invert(_ moves: [String]) -> [String] {
        moves.reversed().map {
            if $0.hasSuffix("2") { return $0 }
            if $0.hasSuffix("'") { return String($0.dropLast()) }
            return $0 + "'"
        }
    }

    /// scramble + (first half of solution) + extra + (rest of solution), all as tracked moves.
    private func residual(scramble: [String], extra: [String], at k: Int) -> CubeState {
        let solution = invert(scramble)
        let cut = max(0, min(k, solution.count))
        return state(of: scramble + Array(solution[0..<cut]) + extra + Array(solution[cut...]))
    }

    // MARK: - Drift simulator (ground truth for mid-solve mistakes)

    /// Simulates real BLD physics: a center-shifting mistake rotates the core relative to the
    /// solver's hands, and the solver continues in the HAND frame — so the cube reports every
    /// subsequent user-frame turn as whichever face's center currently sits at that slot.
    /// Returns the move stream the cube reports (which the tracker composes into the residual).
    private func reportedStream(pre: [String], extra: [SolveMistakeDetector.PhysicalToken],
                                post: [String]) -> [String] {
        let slotNames = ["U", "R", "F", "D", "L", "B"]
        let slotIndex: [String: Int] = ["U": 0, "R": 1, "F": 2, "D": 3, "L": 4, "B": 5]
        var centers = Array(0..<6)     // centers[slot] = which face's center sits at this slot
        var reported: [String] = []
        func doUserMove(_ m: String) {
            let slot = slotIndex[String(m.prefix(1))]!
            reported.append(slotNames[centers[slot]] + m.dropFirst())
        }
        pre.forEach { doUserMove($0) }
        for tok in extra {
            tok.tracked.forEach { doUserMove($0) }   // compensation, relabeled by current drift
            let old = centers                        // then the physical center shift composes
            for slot in 0..<6 { centers[slot] = old[tok.state.centers[slot]] }
        }
        post.forEach { doUserMove($0) }
        return reported
    }

    /// Physically execute scramble + partial solution + extra sequence + rest of the solution
    /// (hand frame throughout) and return the tracked residual the detector will see.
    private func simulatedResidual(scramble: [String],
                                   extra: [SolveMistakeDetector.PhysicalToken],
                                   at k: Int) -> CubeState {
        let solution = invert(scramble)
        let cut = max(0, min(k, solution.count))
        return state(of: reportedStream(pre: scramble + Array(solution[0..<cut]),
                                        extra: extra,
                                        post: Array(solution[cut...])))
    }

    private func names(_ s: CubeState) -> [String] {
        SolveMistakeDetector.candidateExtraMoves(for: s).flatMap(\.names)
    }

    /// All named single moves: the 27 physical tokens plus the 18 wide compositions.
    private var allTokens: [SolveMistakeDetector.PhysicalToken] {
        SolveMistakeDetector.physicalTokens + SolveMistakeDetector.wideTokens
    }

    // MARK: - Rotation machinery invariants

    func testRotationGroupHas24Elements() {
        XCTAssertEqual(SolveMistakeDetector.rotations.count, 24)
    }

    func testConjugationInvarianceOfSignature() {
        func sig(_ s: CubeState) -> String {
            SolveMistakeDetector.signature(cp: s.cp, co: s.co, ep: s.ep, eo: s.eo)
        }
        func mul(_ a: CubeState, _ b: CubeState) -> CubeState {
            var r = a
            for i in 0..<8 { r.cp[i] = a.cp[b.cp[i]]; r.co[i] = (a.co[b.cp[i]] + b.co[i]) % 3 }
            for i in 0..<12 { r.ep[i] = a.ep[b.ep[i]]; r.eo[i] = (a.eo[b.ep[i]] + b.eo[i]) % 2 }
            return r
        }
        var rng = RNG(s: 0x51ED270B)
        for _ in 0..<200 {
            let g = state(of: randomMoves(3 + rng.next(12), &rng))
            let q = state(of: randomMoves(1 + rng.next(20), &rng))
            XCTAssertEqual(sig(mul(mul(q.inverse, g), q)), sig(g), "conjugation changed the signature")
        }
    }

    func testRegripRecoversSliceStructure() {
        for obs in [["R", "L'"], ["U", "D'"], ["F'", "B"]] {   // M, E, S
            let rg = SolveMistakeDetector.regrip(SolveMistakeDetector.observableState(of: obs))
            XCTAssertTrue(rg.cornersCleanable)
            XCTAssertTrue(rg.cornerCycles.isEmpty)
            XCTAssertEqual(rg.edgeCycles.map(\.0), [4])
            XCTAssertEqual(rg.orbitCycles.map(\.0), [4])
        }
        for obs in [["R2", "L2"], ["U2", "D2"], ["F2", "B2"]] {  // M2, E2, S2
            let rg = SolveMistakeDetector.regrip(SolveMistakeDetector.observableState(of: obs))
            XCTAssertTrue(rg.cornerCycles.isEmpty)
            XCTAssertEqual(rg.edgeCycles.map(\.0), [2, 2])
        }
    }

    // MARK: - Physical move set invariants (the table's orbit column source)

    func testPhysicalTokenCounts() {
        XCTAssertEqual(SolveMistakeDetector.physicalTokens.count, 27)
        XCTAssertEqual(SolveMistakeDetector.wideTokens.count, 18)
    }

    /// Each physical slice must be a true slice: corners solved, one edge 4-cycle (quarter) or
    /// two 2-cycles (half), and a matching non-identity orbit. This also pins the direction
    /// conventions: the self-derived baked rotation is unique, so a wrong direction anywhere
    /// would leave the corners unsolved and fail here.
    func testPhysicalSliceStatesAreTrueSlices() {
        for tok in SolveMistakeDetector.physicalTokens where !"URFDLB".contains(tok.name.first!) {
            let ec = SolveMistakeDetector.edgeCycles(tok.state.ep, tok.state.eo)
            let oc = SolveMistakeDetector.centerCycles(tok.state.centers)
            let isHalf = tok.name.hasSuffix("2")
            XCTAssertTrue(tok.state.cornersSolved, "\(tok.name) corners not solved")
            XCTAssertEqual(ec.map(\.0), isHalf ? [2, 2] : [4], "\(tok.name) edge cycles \(ec)")
            XCTAssertEqual(oc.map(\.0), isHalf ? [2, 2] : [4], "\(tok.name) orbit \(oc)")
        }
    }

    /// A wide move's tracked (hardware-reported) form must reduce to the opposite outer face —
    /// u ≡ D, r ≡ L, f ≡ B, etc. — pinning the wide = outer+slice composition directions.
    func testWideTokensTrackAsOppositeFace() {
        let expected: [String: String] = [
            "r": "L", "r'": "L'", "r2": "L2", "l": "R", "l'": "R'", "l2": "R2",
            "u": "D", "u'": "D'", "u2": "D2", "d": "U", "d'": "U'", "d2": "U2",
            "f": "B", "f'": "B'", "f2": "B2", "b": "F", "b'": "F'", "b2": "F2",
        ]
        for w in SolveMistakeDetector.wideTokens {
            XCTAssertEqual(SolveMistakeDetector.observableState(of: w.tracked),
                           SolveMistakeDetector.observableState(of: [expected[w.name]!]),
                           "wide \(w.name) tracked form is not \(expected[w.name]!)")
        }
    }

    // MARK: - Regression cases captured from the real app (debug DNF dumps)

    /// An extra S2 (frame-drifted: corners are a whole-cube half rotation) is matched in its
    /// orbit bucket, so it must now name the exact slice — S2 alone, not the M2/E2/S2 class
    /// and not the spurious `M E2 / M S2 / …` combos that merely share the signature.
    func testExtraS2DriftIsNamedExactly() {
        var s = CubeState.solved
        s.cp = [5, 4, 7, 6, 1, 0, 3, 2]; s.co = [0, 0, 0, 0, 0, 0, 0, 0]
        s.ep = [1, 5, 3, 7, 2, 6, 0, 4, 9, 8, 11, 10]; s.eo = [1, 0, 1, 0, 0, 1, 0, 1, 0, 0, 0, 0]

        let cands = SolveMistakeDetector.candidateExtraMoves(for: s)
        XCTAssertEqual(cands.count, 1, "should be the single exact slice, not a pile of combos")
        XCTAssertEqual(cands.first?.names, ["S2"])
        XCTAssertFalse(names(s).contains { $0.contains(" ") }, "no multi-move combos should leak in")
        XCTAssertEqual(SolveMistakeDetector.hintText(for: s)?.contains("slice double turn"), true)
    }

    /// An extra M (frame-drifted: corners are a whole-cube quarter rotation) names M exactly.
    func testExtraMDriftIsNamedExactly() {
        var s = CubeState.solved
        s.cp = [4, 5, 1, 0, 7, 6, 2, 3]; s.co = [2, 1, 2, 1, 1, 2, 1, 2]
        s.ep = [8, 11, 9, 1, 3, 5, 10, 7, 4, 6, 2, 0]; s.eo = [0, 0, 0, 1, 0, 1, 0, 0, 0, 0, 0, 0]

        let cands = SolveMistakeDetector.candidateExtraMoves(for: s)
        XCTAssertEqual(cands.first?.names, ["M"])
    }

    // MARK: - Generate-and-detect: random scramble, one spliced move, must be detected

    /// Physically-faithful mid-solve simulation (hand-frame tail, see `reportedStream`):
    /// every single move — outer, slice, or wide — buried inside a solve must be detected
    /// under its own name.
    func testEverySingleTokenExecutedMidSolveIsDetected() {
        var rng = RNG(s: 0xB16B00B5)
        for tok in allTokens {
            for _ in 0..<8 {
                let scramble = randomMoves(15, &rng)
                let k = 1 + rng.next(max(1, invert(scramble).count - 1))   // interior
                let s = simulatedResidual(scramble: scramble, extra: [tok], at: k)
                XCTAssertTrue(names(s).contains(tok.name),
                              "token \(tok.name) executed at \(k) not detected; got \(Set(names(s)))")
            }
        }
    }

    /// The regression from the DNF screen: a mid-solve outer half turn must list only outer
    /// spellings (U2 / R2 / …), never wide names (d2 / l2 / …) — under the drift model a real
    /// wide would have relabeled the rest of the solve, producing a different residual.
    func testMidSolveOuterHalfTurnListsOnlyOuterMoves() {
        var rng = RNG(s: 0x1DEA0FF)
        let scramble = randomMoves(15, &rng)
        let u2 = SolveMistakeDetector.physicalTokens.first { $0.name == "U2" }!
        let s = simulatedResidual(scramble: scramble, extra: [u2], at: 5)
        let got = names(s)
        XCTAssertTrue(got.contains("U2"), "got \(got)")
        XCTAssertTrue(got.allSatisfy { !"rludfbMES".contains($0.first!) },
                      "slice/wide names leaked into an outer-only match: \(got)")
    }

    /// The reported case that motivated the drift model: a physical "E2 L" buried mid-solve
    /// (hand-frame tail) must be detected as its slice+face class, "E2 L" included.
    func testMidSolveSliceFaceComboIsDetected() {
        var rng = RNG(s: 0xE2135EED)
        let byName = Dictionary(uniqueKeysWithValues:
            SolveMistakeDetector.physicalTokens.map { ($0.name, $0) })
        for _ in 0..<5 {
            let scramble = randomMoves(15, &rng)
            let k = 1 + rng.next(max(1, invert(scramble).count - 1))
            let s = simulatedResidual(scramble: scramble, extra: [byName["E2"]!, byName["L"]!], at: k)
            let cands = SolveMistakeDetector.candidateExtraMoves(for: s)
            XCTAssertTrue(cands.flatMap(\.names).contains("E2 L"),
                          "E2 L at \(k) not in candidates: \(Set(cands.flatMap(\.names)))")
            XCTAssertEqual(cands.first?.structure.contains("centers shifted"), true)
        }
    }

    func testEverySingleTokenSplicedAtEndIsDetected() {
        var rng = RNG(s: 0x0DDBA11E)
        for tok in allTokens {
            let scramble = randomMoves(15, &rng)
            // extra at the very end: solution fully applied, then the mistake
            let s = state(of: scramble + invert(scramble) + tok.tracked)
            XCTAssertTrue(names(s).contains(tok.name),
                          "end token \(tok.name) not detected; got \(Set(names(s)))")
        }
    }

    /// The orbit-exact pass at work: an end-of-solve slice/wide must never surface a
    /// single-slice name from a *different axis* (an extra M may read as "M / R L'",
    /// never as E or S).
    func testEndSplicedSliceNamesTheRightAxisOnly() {
        var rng = RNG(s: 0x0DDBA11E)
        let axisOf: [String: String] = ["M": "M", "E": "E", "S": "S",
                                        "r": "M", "l": "M", "u": "E", "d": "E", "f": "S", "b": "S"]
        for tok in allTokens where !"URFDLB".contains(tok.name.first!) {
            let scramble = randomMoves(15, &rng)
            let s = state(of: scramble + invert(scramble) + tok.tracked)
            let axis = axisOf[String(tok.name.prefix(1))]!
            let wrong = names(s).filter { n in
                let f = String(n.prefix(1))
                return ["M", "E", "S"].contains(f) && f != axis && !n.contains(" ")
            }
            XCTAssertTrue(wrong.isEmpty, "end \(tok.name) surfaced wrong-axis names \(wrong)")
        }
    }

    func testRandomTwoTokenMistakeProducesCandidates() {
        var rng = RNG(s: 0xCAFEF00D)
        let vocab = SolveMistakeDetector.physicalTokens
        for _ in 0..<150 {
            let a = vocab[rng.next(vocab.count)], b = vocab[rng.next(vocab.count)]
            let scramble = randomMoves(15, &rng)
            let k = 1 + rng.next(max(1, scramble.count))
            let s = simulatedResidual(scramble: scramble, extra: [a, b], at: k)
            if s.isSolved { continue }   // net-identity mistake (M M', U2 U2, …) — undetectable
            XCTAssertFalse(SolveMistakeDetector.candidateExtraMoves(for: s).isEmpty,
                           "pair \(a.name) \(b.name) produced no candidates")
        }
    }

    // MARK: - Negatives: ordinary BLD leftovers must not be mistaken for an extra move

    func testCommonLeftoversDoNotFalseMatch() {
        var edge3 = CubeState.solved; edge3.ep = [1, 5, 2, 3, 4, 0, 6, 7, 8, 9, 10, 11]
        XCTAssertTrue(SolveMistakeDetector.candidateExtraMoves(for: edge3).isEmpty, "edge 3-cycle")

        var corner3 = CubeState.solved; corner3.cp = [3, 1, 2, 7, 4, 5, 6, 0]
        XCTAssertTrue(SolveMistakeDetector.candidateExtraMoves(for: corner3).isEmpty, "corner 3-cycle")

        var twist = CubeState.solved; twist.co = [1, 2, 0, 0, 0, 0, 0, 0]
        XCTAssertTrue(SolveMistakeDetector.candidateExtraMoves(for: twist).isEmpty, "twisted pair")

        var flip = CubeState.solved; flip.eo = [1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        XCTAssertTrue(SolveMistakeDetector.candidateExtraMoves(for: flip).isEmpty, "flipped pair")
    }

    /// The structural passes must not fire slice claims on random genuine multi-move errors
    /// more than occasionally. History of the bound: 5% for the hardcoded-pattern matcher,
    /// 6.2% when the per-orbit table added combo shapes (M+S, M2+S2, …), 9.5% with the
    /// general drift tier that catches real mid-solve slice+face/wide mistakes (the "E2 L
    /// undetected" bug) — each step trades a little junk noise for real coverage, and the
    /// hint is phrased "possible" throughout. Bound 12% (measured 9.5% at this seed).
    func testSliceFalsePositiveRateIsLow() {
        var rng = RNG(s: 0xFEEDFACE)
        var fired = 0, total = 0
        for _ in 0..<3000 {
            let s = state(of: randomMoves(4 + rng.next(4), &rng))
            if s.isSolved { continue }
            total += 1
            if SolveMistakeDetector.candidateExtraMoves(for: s)
                .contains(where: { $0.structure.contains("slice") }) { fired += 1 }
        }
        let rate = Double(fired) / Double(total)
        XCTAssertLessThan(rate, 0.12, "slice false-positive rate too high: \(rate)")
    }

    func testSolvedCubeGivesNoHint() {
        XCTAssertNil(SolveMistakeDetector.hintText(for: .solved))
        XCTAssertTrue(SolveMistakeDetector.candidateExtraMoves(for: .solved).isEmpty)
    }
}

// MARK: - Localizer tests

/// Tests for the mistake POSITION finder (`SolveMistakeLocalizer`, the backward conjugation
/// walk). Ground truth is built the same way as the detector tests above: a random "correct"
/// solve stream, one slip spliced in (extra / missing / wrong-direction move), residual =
/// inverse(correct) composed with the executed stream — the localizer must name the slip AND
/// its position. Positions can legitimately smear across a few adjacent indices when the slip
/// commutes with its neighbors, so assertions allow that small window.
final class SolveMistakeLocalizerTests: XCTestCase {

    private static let quarterMoves = ["U", "U'", "R", "R'", "F", "F'",
                                       "D", "D'", "L", "L'", "B", "B'"]

    /// Deterministic xorshift RNG so failures are reproducible.
    private struct RNG {
        var s: UInt64
        mutating func next(_ n: Int) -> Int {
            s ^= s << 13; s ^= s >> 7; s ^= s << 17
            return Int(s % UInt64(n))
        }
    }

    private func state(of moves: [String]) -> CubeState {
        var s = CubeState.solved
        moves.forEach { s.applyMoveString($0) }
        return s
    }

    /// A quarter-turn stream with no immediate same-face repeats (like a real solve's events).
    private func randomStream(_ count: Int, _ rng: inout RNG) -> [String] {
        var out: [String] = []
        while out.count < count {
            let m = Self.quarterMoves[rng.next(Self.quarterMoves.count)]
            if out.last?.first == m.first { continue }
            out.append(m)
        }
        return out
    }

    /// Residual of `executed` deviating from `correct`: the scramble is by construction the
    /// inverse of the correct stream, so scramble ∘ correct = identity.
    private func residual(correct: [String], executed: [String]) -> CubeState {
        state(of: correct).inverse.applying(state(of: executed))
    }

    func testExtraQuarterMoveLocalized() {
        var rng = RNG(s: 0x1EA7_BEEF)
        for _ in 0..<40 {
            let correct = randomStream(60, &rng)
            let at = rng.next(correct.count + 1)
            let extra = Self.quarterMoves[rng.next(Self.quarterMoves.count)]
            var executed = correct
            executed.insert(extra, at: at)
            let loc = SolveMistakeLocalizer.localize(moves: executed,
                                                     residual: residual(correct: correct, executed: executed))
            guard let loc else { return XCTFail("extra \(extra) at \(at) not localized") }
            XCTAssertEqual(loc.kind, .extra)
            XCTAssertTrue(loc.highlightIndices.contains { abs($0 - at) <= 2 },
                          "extra \(extra) at \(at), highlighted \(loc.highlightIndices.sorted())")
            XCTAssertTrue(loc.summary.contains("extra \(extra) "), loc.summary)
        }
    }

    func testExtraHalfTurnLocalizedAsPair() {
        var rng = RNG(s: 0xD00D_F00D)
        for _ in 0..<40 {
            let correct = randomStream(60, &rng)
            let at = rng.next(correct.count + 1)
            let extra = Self.quarterMoves[rng.next(Self.quarterMoves.count)]
            var executed = correct
            executed.insert(contentsOf: [extra, extra], at: at)   // half turn = two quarter events
            let loc = SolveMistakeLocalizer.localize(moves: executed,
                                                     residual: residual(correct: correct, executed: executed))
            guard let loc else { return XCTFail("extra \(extra) \(extra) at \(at) not localized") }
            XCTAssertEqual(loc.kind, .extra)
            XCTAssertTrue(loc.highlightIndices.contains { abs($0 - at) <= 2 },
                          "extra pair at \(at), highlighted \(loc.highlightIndices.sorted())")
        }
    }

    func testMissingMoveLocalized() {
        var rng = RNG(s: 0xCAFE_BABE)
        for _ in 0..<40 {
            let correct = randomStream(60, &rng)
            let at = rng.next(correct.count)
            var executed = correct
            let skipped = executed.remove(at: at)
            let loc = SolveMistakeLocalizer.localize(moves: executed,
                                                     residual: residual(correct: correct, executed: executed))
            guard let loc else { return XCTFail("missing \(skipped) at \(at) not localized") }
            switch loc.kind {
            case .missing:
                XCTAssertTrue(loc.highlightIndices.isEmpty, "missing has no executed move to point at")
                XCTAssertTrue(loc.summary.contains("missing \(skipped) "), loc.summary)
            case .wrong, .extra:
                // Equivalent reading: when the skipped move commutes back to sit next to a
                // same-face executed move, "missing X before X'" IS "extra X'" (they cancel) or
                // "that X should have been X2" — the localizer prefers those because they give
                // an executed move to highlight. Verify it points at the right neighborhood.
                XCTAssertTrue(loc.highlightIndices.contains { abs($0 - at) <= 3 },
                              "missing \(skipped) at \(at) read as '\(loc.summary)', "
                            + "highlighted \(loc.highlightIndices.sorted())")
            }
        }
    }

    func testWrongDirectionLocalized() {
        var rng = RNG(s: 0xFACE_FEED)
        for _ in 0..<40 {
            let correct = randomStream(60, &rng)
            let at = rng.next(correct.count)
            var executed = correct
            let intended = executed[at]
            let did = intended.hasSuffix("'") ? String(intended.dropLast()) : intended + "'"
            executed[at] = did
            let loc = SolveMistakeLocalizer.localize(moves: executed,
                                                     residual: residual(correct: correct, executed: executed))
            guard let loc else { return XCTFail("wrong move at \(at) not localized") }
            XCTAssertEqual(loc.kind, .wrong)
            XCTAssertTrue(loc.highlightIndices.contains(at),
                          "wrong at \(at), highlighted \(loc.highlightIndices.sorted())")
            XCTAssertTrue(loc.summary.contains(intended), loc.summary)
        }
    }

    func testSolvedResidualAndEmptyStreamReturnNil() {
        XCTAssertNil(SolveMistakeLocalizer.localize(moves: ["R", "U"], residual: .solved))
        var oneMove = CubeState.solved
        oneMove.applyMoveString("R")
        XCTAssertNil(SolveMistakeLocalizer.localize(moves: [], residual: oneMove))
    }

    func testTwoSeparatedSlipsNotExplained() {
        // Two extra moves far apart aren't a single insertion — the walk must find nothing
        // rather than confabulate a position.
        var rng = RNG(s: 0x0B57_AC1E)
        let correct = randomStream(60, &rng)
        var executed = correct
        executed.insert("U", at: 10)
        executed.insert("R", at: 40)
        let loc = SolveMistakeLocalizer.localize(moves: executed,
                                                 residual: residual(correct: correct, executed: executed))
        XCTAssertNil(loc, "got \(loc?.summary ?? "")")
    }

    // MARK: - Slice / wide slips (drift-adjusted ledgers)

    /// Simulates the recorded stream for a mid-solve physical slice/wide turn, mirroring the
    /// drift physics of `SolveMistakeDetectorTests.reportedStream`: the turn arrives as its
    /// outer compensation, and every subsequent hand-frame move is reported under the shifted
    /// face labels (the core rotated relative to the solver's hands). The compensation is
    /// emitted as QUARTER events (hardware never reports an "R2" token) in reduced form
    /// (a wide r's formal `R R' L` compensation is physically just `L` — the R layer never
    /// moves relative to the core).
    private func recordedStream(pre: [String], tokens: [SolveMistakeDetector.PhysicalToken],
                                post: [String]) -> (recorded: [String], window: Int) {
        let slotNames = ["U", "R", "F", "D", "L", "B"]
        let slotIndex: [String: Int] = ["U": 0, "R": 1, "F": 2, "D": 3, "L": 4, "B": 5]
        var centers = Array(0..<6)
        var recorded: [String] = []
        func doUserMove(_ m: String) {
            let slot = slotIndex[String(m.prefix(1))]!
            recorded.append(slotNames[centers[slot]] + m.dropFirst())
        }
        pre.forEach { doUserMove($0) }     // pre-slip: no drift yet, recorded verbatim
        var window = 0
        for token in tokens {              // each token's compensation lands under the drift
            var net: [Character: Int] = [:]   // accumulated by the tokens BEFORE it
            for t in token.tracked {
                net[t.first!, default: 0] += t.hasSuffix("2") ? 2 : (t.hasSuffix("'") ? 3 : 1)
            }
            for (face, q) in net.sorted(by: { $0.key < $1.key }) {
                switch q % 4 {
                case 1: doUserMove(String(face)); window += 1
                case 2: doUserMove(String(face)); doUserMove(String(face)); window += 2
                case 3: doUserMove(String(face) + "'"); window += 1
                default: break
                }
            }
            let old = centers
            for slot in 0..<6 { centers[slot] = old[token.state.centers[slot]] }
        }
        post.forEach { doUserMove($0) }
        return (recorded, window)
    }

    /// Every slice and wide token (M/E/S and r/l/u/d/f/b × 1/'/2) must be localized by name
    /// at the exact compensation window, against a fully drift-relabeled recorded tail.
    func testSliceAndWideSlipsLocalizedExactly() {
        var rng = RNG(s: 0x51DE_CAFE)
        let tokens = (SolveMistakeDetector.physicalTokens + SolveMistakeDetector.wideTokens)
            .filter { $0.state.centers != Array(0..<6) }
        XCTAssertEqual(tokens.count, 27)
        for token in tokens {
            for _ in 0..<4 {
                let pre = randomStream(10 + rng.next(20), &rng)
                let post = randomStream(10 + rng.next(20), &rng)
                let (recorded, window) = recordedStream(pre: pre, tokens: [token], post: post)
                let loc = SolveMistakeLocalizer.localize(moves: recorded,
                                                         residual: residual(correct: pre + post,
                                                                            executed: recorded))
                guard let loc else { return XCTFail("extra \(token.name) not localized") }
                XCTAssertEqual(loc.kind, .extra, "\(token.name): \(loc.summary)")
                XCTAssertTrue(loc.summary.contains("extra \(token.name) "), loc.summary)
                XCTAssertTrue(loc.highlightIndices.isSuperset(of: Set(pre.count..<(pre.count + window))),
                              "\(token.name) at \(pre.count), highlighted \(loc.highlightIndices.sorted())")
            }
        }
    }

    /// Two consecutive physical turns as one slip (real field cases: M' S', E' M', S' E') —
    /// the composed ≤2-token candidates must localize with the full compensation window
    /// highlighted. The second token's compensation arrives relabeled through the first's
    /// drift; the composed candidate table encodes that.
    func testTwoTokenComboSlipsLocalized() {
        var rng = RNG(s: 0x2571_CE55)
        let byName = Dictionary(uniqueKeysWithValues:
            SolveMistakeDetector.physicalTokens.map { ($0.name, $0) })
        for combo in [["M'", "S'"], ["E'", "M'"], ["S'", "E'"], ["M", "U"], ["M2", "E'"]] {
            for _ in 0..<3 {
                let pre = randomStream(10 + rng.next(20), &rng)
                let post = randomStream(10 + rng.next(20), &rng)
                let tokens = combo.map { byName[$0]! }
                let (recorded, window) = recordedStream(pre: pre, tokens: tokens, post: post)
                let loc = SolveMistakeLocalizer.localize(moves: recorded,
                                                         residual: residual(correct: pre + post,
                                                                            executed: recorded))
                guard let loc else {
                    return XCTFail("extra \(combo.joined(separator: " ")) not localized")
                }
                XCTAssertEqual(loc.kind, .extra, "\(combo): \(loc.summary)")
                for t in combo {
                    XCTAssertTrue(loc.summary.contains(t), "\(combo): \(loc.summary)")
                }
                XCTAssertTrue(loc.highlightIndices.isSuperset(of: Set(pre.count..<(pre.count + window))),
                              "\(combo) at \(pre.count) w\(window): "
                            + "\(loc.highlightIndices.sorted()) — \(loc.summary)")
            }
        }
    }

    /// A real M2 often wobbles: a rotation threshold crossed and re-crossed emits a cancelling
    /// pair INSIDE the compensation window (here `R R'` mid-M2, an actual field failure —
    /// "detected but not localized"). The variable-length window gate must absorb it and still
    /// pin the slip, with the whole fumbled window highlighted.
    func testSliceWithWobbleInsideCompensationWindowStillLocalized() {
        var rng = RNG(s: 0x4D32_4D32)
        let pre = randomStream(25, &rng)
        let post = randomStream(25, &rng)
        let comp = ["R", "L'", "R", "R'", "R", "L'"]    // M2 events + one wobble pair
        func relabelX2(_ m: String) -> String {          // M2 drift: U↔D, F↔B, R/L fixed
            let map: [Character: String] = ["U": "D", "D": "U", "F": "B", "B": "F",
                                            "R": "R", "L": "L"]
            return map[m.first!]! + m.dropFirst()
        }
        let recorded = pre + comp + post.map(relabelX2)
        let loc = SolveMistakeLocalizer.localize(moves: recorded,
                                                 residual: residual(correct: pre + post,
                                                                    executed: recorded))
        guard let loc else { return XCTFail("wobbled M2 not localized") }
        XCTAssertTrue(loc.summary.contains("extra M2 "), loc.summary)
        XCTAssertTrue(loc.highlightIndices.isSuperset(of: Set(pre.count..<(pre.count + comp.count))),
                      "highlighted \(loc.highlightIndices.sorted()), window \(pre.count)..<\(pre.count + comp.count)")
    }

    /// A slice as the very last thing in the stream: E = its compensation with no tail to
    /// relabel — the slice name must still win over the raw "extra R L'" pair reading, and
    /// the rotated-frame note must be absent (nothing came after it).
    func testEndOfSolveSliceNamedAsSlice() {
        var rng = RNG(s: 0x0DD_ba11)
        let token = SolveMistakeDetector.physicalTokens.first { $0.name == "M" }!
        let pre = randomStream(30, &rng)
        let (recorded, window) = recordedStream(pre: pre, tokens: [token], post: [])
        let loc = SolveMistakeLocalizer.localize(moves: recorded,
                                                 residual: residual(correct: pre, executed: recorded))
        guard let loc else { return XCTFail("end-of-solve M not localized") }
        XCTAssertTrue(loc.summary.contains("extra M "), loc.summary)
        XCTAssertFalse(loc.summary.contains("rotated frame"), loc.summary)
        XCTAssertTrue(loc.highlightIndices.isSuperset(of: Set(pre.count..<(pre.count + window))))
    }
}
