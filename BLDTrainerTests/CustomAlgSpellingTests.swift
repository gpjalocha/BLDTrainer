import XCTest
@testable import BLDTrainer

/// Tests for the custom-alg spelling engine (`CustomAlgSpelling`): reduction of a raw captured
/// stream, the per-chord slice/wide alternatives, the regrip drift that "adjusts the next
/// moves", and the regrip round-trip. Pure logic — no hardware, no bundle.
final class CustomAlgSpellingTests: XCTestCase {

    private func label(_ opts: [CustomAlgSpelling.Spelling]) -> [String] { opts.map(\.label) }

    // MARK: Reduction (step 4)

    func testReduceCancelsParallelRuns() {
        // U D U' U D -> U D2 (the U's cancel to one, the D's merge to D2), one chord.
        XCTAssertEqual(CustomAlgSpelling.reduceChords(["U", "D", "U'", "U", "D"]), [["U", "D2"]])
        XCTAssertEqual(CustomAlgSpelling.reduceChords(["F'", "F'"]), [["F2"]])
        // Different-axis moves stay separate chords in execution order.
        XCTAssertEqual(CustomAlgSpelling.reduceChords(["R", "U", "R'"]), [["R"], ["U"], ["R'"]])
    }

    // MARK: Slice alternatives + drift propagation (step 5)

    func testChordOffersSliceAndPropagatesDrift() {
        let f0 = CustomAlgSpelling.identityFrame
        let a = CustomAlgSpelling.options(forRawChord: ["U", "D'"], frame: f0)
        XCTAssertEqual(label(a).first, "U D'", "pure-outer default is first")
        XCTAssertTrue(label(a).contains("E"), "U D' offers the slice E")
        // No duplicate outer orderings (D' U vs U D').
        XCTAssertEqual(label(a).filter { $0.contains("U") && $0.contains("D") }.count, 1)

        // Pick E, then the next raw chord U' D must offer E' (the drift adjusted it).
        let e = try! XCTUnwrap(a.first { $0.label == "E" })
        let f1 = CustomAlgSpelling.advance(frame: f0, picking: e)
        let b = CustomAlgSpelling.options(forRawChord: ["U'", "D"], frame: f1)
        XCTAssertTrue(label(b).contains("E'"), "after E, the next chord offers E'")
    }

    /// A single recorded move is ambiguous too: a wide `d` turns the D and E layers, which the
    /// cube reports as a plain `U` with a y' drift. The outer default stays first.
    func testLoneOuterMoveOffersWideAlternative() {
        let opts = CustomAlgSpelling.options(forRawChord: ["U"], frame: CustomAlgSpelling.identityFrame)
        XCTAssertEqual(label(opts).first, "U", "pure-outer default is first")
        XCTAssertTrue(label(opts).contains("d"), "a recorded U is equally the wide d: \(label(opts))")
        XCTAssertEqual(label(CustomAlgSpelling.options(forRawChord: ["L"],
                                                       frame: CustomAlgSpelling.identityFrame)).first,
                       "L")
        XCTAssertTrue(label(CustomAlgSpelling.options(forRawChord: ["L"],
                                                      frame: CustomAlgSpelling.identityFrame)).contains("r"),
                      "a recorded L is equally the wide r")
    }

    /// Mixed slice+outer chords: `U2 D` is turned as `U' E'` at least as often as flat.
    func testChordOffersMixedSliceAndOuterSpelling() {
        let opts = CustomAlgSpelling.options(forRawChord: ["U2", "D"],
                                             frame: CustomAlgSpelling.identityFrame)
        XCTAssertEqual(label(opts).first, "U2 D")
        XCTAssertTrue(label(opts).contains("U' E'"), "U2 D offers U' E': \(label(opts))")
    }

    /// Each option is one physically distinct execution — equivalent spellings of the same
    /// turns (`D E` and `d`, `M r` and `R`) collapse, so the picker stays short.
    func testOptionsAreDedupedAndFew() {
        for chord in [["U"], ["R"], ["U", "D'"], ["U2", "D"], ["R2", "L2"], ["F", "B'"]] {
            let opts = CustomAlgSpelling.options(forRawChord: chord,
                                                 frame: CustomAlgSpelling.identityFrame)
            XCTAssertLessThanOrEqual(opts.count, 4, "\(chord) → \(label(opts))")
            XCTAssertEqual(Set(label(opts)).count, opts.count, "no duplicate labels")
            XCTAssertEqual(Set(opts.map(\.driftCenters)).count, opts.count,
                           "one option per drift class: \(label(opts))")
        }
    }

    /// Cross-check of the drift composition the table is built on, through an independent
    /// path: expand each option's tokens into the moves the cube would record — walking the
    /// fixed↔hand FACE MAPS rather than conjugating states — and require that stream to
    /// reproduce the chord. (The two disagree for 180° drifts if the second token of a pair
    /// isn't relabeled, which is exactly the trap this guards.)
    func testEveryOptionReproducesItsChordThroughFaceMaps() {
        let tokens = Dictionary(uniqueKeysWithValues:
            (SolveMistakeDetector.physicalTokens + SolveMistakeDetector.wideTokens)
                .map { ($0.name, $0) })
        func recorded(_ spelling: [String]) -> CubeState {
            var frame = CustomAlgSpelling.identityFrame     // fixed -> hand
            var state = CubeState.solved
            for name in spelling {
                let token = tokens[name]!
                let handToFixed = Dictionary(uniqueKeysWithValues: frame.map { ($0.value, $0.key) })
                for move in token.tracked {
                    state.applyMoveString(String(handToFixed[move.first!]!) + move.dropFirst())
                }
                frame = CustomAlgSpelling.compose(
                    CustomAlgSpelling.frameMap(fromCenters: token.state.centers), frame)
            }
            return state
        }
        var checked = 0
        for chord in [["U"], ["U'"], ["U2"], ["R"], ["L"], ["R2"], ["U", "D'"], ["U2", "D"],
                      ["U", "D"], ["R", "L'"], ["R", "L"], ["R2", "L2"], ["F", "B'"]] {
            var expected = CubeState.solved
            chord.forEach { expected.applyMoveString($0) }
            for option in CustomAlgSpelling.options(forRawChord: chord,
                                                    frame: CustomAlgSpelling.identityFrame) {
                XCTAssertEqual(recorded(option.tokens), expected,
                               "\(option.label) must record as \(chord.joined(separator: " "))")
                checked += 1
            }
        }
        XCTAssertGreaterThan(checked, 30)
    }

    // MARK: Regrip (step 2)

    func testTwentyFourRegripsIdentityFirst() {
        let r = CustomAlgSpelling.rotations
        XCTAssertEqual(r.count, 24)
        XCTAssertEqual(r.first?.tokens, [], "identity (No regrip) is first")
        XCTAssertTrue(r.dropFirst().allSatisfy { !$0.tokens.isEmpty }, "others carry display tokens")
        XCTAssertEqual(Set(r.map(\.label)).count, 24, "all labels distinct")
    }

    func testRegripDisplayWraps() {
        let x = try! XCTUnwrap(CustomAlgSpelling.rotations.first { $0.label == "x" })
        XCTAssertEqual(CustomAlgSpelling.display(chordTokens: [["R"], ["U"], ["R'"]], regrip: x),
                       "x R U R' x'")
    }

    func testRegripRoundTripRecoversHandMoves() {
        // A hand alg executed under an x regrip is reported fixed-frame as its x-relabel;
        // starting the walk with frame = x.map must recover the original hand moves.
        let x = try! XCTUnwrap(CustomAlgSpelling.rotations.first { $0.label == "x" })
        let inv = Dictionary(uniqueKeysWithValues: x.map.map { ($0.value, $0.key) })
        let hand = ["R", "U", "R'", "F"]
        let capturedFixed = hand.map { CustomAlgSpelling.relabel($0, by: inv) }

        var frame = x.map
        var recovered: [String] = []
        for chord in CustomAlgSpelling.reduceChords(capturedFixed) {
            let opts = CustomAlgSpelling.options(forRawChord: chord, frame: frame)
            recovered += opts[0].tokens
            frame = CustomAlgSpelling.advance(frame: frame, picking: opts[0])
        }
        XCTAssertEqual(recovered, hand)
    }

    // MARK: Inverse case (3-cycles)

    func testInverseAlgAndInverseCase() {
        // Inverting the alg string is reverse-tokens + invert-each, notation-agnostic.
        XCTAssertEqual(AddCustomAlgView.invertAlg("x R U R' x'"), "x R U' R' x'")
        XCTAssertEqual(AddCustomAlgView.invertAlg("f' R' S R2 S' R' f"), "f' R S R2 S' R f")

        // Inverse moves from solved reach the inverse case state.
        let moves = ["R", "U", "R'", "F'", "U'", "F"]
        var t = CubeState(); for m in moves { t.applyMoveString(m) }
        let inv = moves.reversed().map { m -> String in
            m.hasSuffix("2") ? m : (m.hasSuffix("'") ? String(m.dropLast()) : m + "'")
        }
        var ti = CubeState(); for m in inv { ti.applyMoveString(m) }
        XCTAssertEqual(ti, t.inverse)
    }

    // MARK: Injection (custom alg becomes a first-class lookup entry)

    func testInjectedCustomAlgResolvesInMatch() {
        // The blddb tables come from the app bundle; skip if unavailable in this test host.
        let probe = AnalyzedAlg(type: .cornerCycleNoBuffer(letters: "", stickers: ""),
                                moves: ["R", "U", "R'", "U'"],
                                startTime: 0, endTime: 0, canceledMoves: nil, rawIndices: [])
        let key = RawMoveKey.canonical(probe.moves).key
        var state = CubeState()
        for m in probe.moves { state.applyMoveString(m) }
        let stateKey = AlgDatabase.stateKey(state)

        let display = "my custom R U R' U'"
        AlgDatabase.shared.injectCustom(CustomAlgEntry(
            table: AlgDBTable.corner.rawValue, rawKey: key, stateKey: stateKey, display: display))
        UserAlgStore.shared.setMainAlg(display, forCase: stateKey)

        let match = AlgDatabase.shared.match(for: probe)
        XCTAssertNotNil(match, "an injected custom rawKey must match")
        XCTAssertEqual(match?.displayAlg, display, "the custom alg is resolved as the main")

        UserAlgStore.shared.setMainAlg(nil, forCase: stateKey)   // don't leak into other tests
    }
}
