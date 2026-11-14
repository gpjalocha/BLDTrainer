import XCTest
@testable import BLDTrainer

// Geometry + move-model tests for the 3D reconstruction player's CubeRenderModel.
// Pure logic, no hardware. The headline test is `testRotationConvention` — it
// guards the one subtle invariant (continuous turn direction) that a solved-cube
// round-trip would silently pass while animating backwards.

final class CubeRenderModelTests: XCTestCase {

    typealias M = CubeRenderModel

    // MARK: Rotation-direction convention (the guardrail)

    /// Every token × amount, animated continuously to frac = 1, must land on the
    /// exact discrete after-state for every cubie in its layer.
    func testRotationConvention() {
        let failures = M.rotationConventionFailures()
        XCTAssertTrue(failures.isEmpty,
                      "rotation convention broken:\n" + failures.prefix(10).joined(separator: "\n"))
    }

    // MARK: Solved state

    func testSolvedHas54Stickers() {
        XCTAssertEqual(M.solved().stickers.count, 54)
        // 9 of each face color.
        var counts: [Face: Int] = [:]
        for face in M.solved().stickers.values { counts[face, default: 0] += 1 }
        for face in Face.allCases { XCTAssertEqual(counts[face], 9, "\(face)") }
    }

    // MARK: Move algebra

    func testQuadrupleTurnIsIdentity() {
        for base in "URFDLBMESudrlfbxyz" {
            var s = M.solved()
            for _ in 0..<4 { s = M.apply(s, base: base, amount: 1) }
            XCTAssertEqual(s, M.solved(), "\(base)×4 should be identity")
        }
    }

    func testMoveThenInverseIsIdentity() {
        for token in ["R", "U2", "M'", "r", "l'", "S", "E", "x", "y'", "F2"] {
            let s1 = M.apply(M.solved(), token: token)
            let s2 = M.apply(s1, token: inverse(token))
            XCTAssertEqual(s2, M.solved(), "\(token) then \(inverse(token))")
        }
    }

    func testSliceIsNotIdentityButTurnsOnlyMiddle() {
        let s = M.apply(M.solved(), token: "M")
        XCTAssertNotEqual(s, M.solved())
        // A middle slice leaves the U and D face centers' cubies (|y| = 1) alone
        // on the y axis; M turns the x-middle layer, so only |x| = 0 cubies move.
        let moved = M.solved().stickers.keys.filter { M.solved().stickers[$0] != nil }
            .filter { key in s.stickers[key] != M.solved().stickers[key] }
        XCTAssertTrue(moved.allSatisfy { $0.pos.x == 0 }, "M moved a non-middle cubie")
    }

    // MARK: Real reconstruction round-trips (slices, wides, rotations)

    func testWRReconstructionRoundTrips() {
        // The Tommy Cherry WR solution (memo rotations + edges + corners), the
        // same fixture the Python prototype validated.
        let solution = [
            "x'", "y", "x'",
            "R", "E'", "R2", "E", "R",
            "S'", "R'", "F'", "R", "S", "R'", "F", "R",
            "U", "M", "U'", "l'", "E", "l", "U", "l'", "E'", "L", "U'",
            "R", "M", "U'", "M'", "U2", "M", "U'", "M'", "R'",
            "M'", "U'", "L'", "U", "M", "U'", "L",
            "R", "U'", "R'", "U", "R", "D'", "R'", "U'", "R", "U", "D", "R'", "U",
            "R", "U'", "D'", "R2", "D", "R", "U2", "R'", "D'", "R", "U2", "R", "U", "D", "R'",
            "U", "R", "U2", "R", "D", "R'", "U'", "R", "D'", "R2", "U", "R", "U2", "R'",
        ]
        let scrambled = M.apply(M.solved(), sequence: solution)
        XCTAssertNotEqual(scrambled, M.solved(), "solution shouldn't fixed-point")
        let back = M.apply(scrambled, sequence: solution.reversed().map(inverse))
        XCTAssertEqual(back, M.solved(), "solution ∘ inverse(solution) should solve")
    }

    // MARK: Parsing

    func testParse() {
        XCTAssertEqual(M.parse("R"), M.Token(base: "R", amount: 1))
        XCTAssertEqual(M.parse("U2"), M.Token(base: "U", amount: 2))
        XCTAssertEqual(M.parse("M'"), M.Token(base: "M", amount: 3))
        XCTAssertEqual(M.parse("x'"), M.Token(base: "x", amount: 3))
        XCTAssertNil(M.parse("Q"))
        XCTAssertNil(M.parse("R3"))
    }

    // MARK: Projection

    func testProjectionShowsExactlyThreeFaces() {
        // From a generic isometric view, exactly three faces (27 stickers) face
        // the camera; the back three are culled.
        let projected = M.project(M.solved()).filter { $0.face != nil }
        XCTAssertEqual(projected.count, 27)
    }

    func testSolidBodyOnlyShowsThroughAnOpenedLayer() {
        // An assembled cube hides its plastic entirely behind the stickers: the
        // only body faces facing the camera are the 27 outer ones the stickers
        // sit on. Opening a layer exposes the interior, which must be filled —
        // otherwise the background shows straight through the cube.
        let closed = M.project(M.solved()).filter { $0.face == nil }
        XCTAssertEqual(closed.count, 27, "an assembled cube exposes no interior")

        // A whole-cube rotation opens nothing either — the layer is everything.
        let spun = M.project(M.solved(), turning: [M.token("y", amount: 1, frac: 0.5)])
        XCTAssertEqual(spun.filter { $0.face == nil }.count, 27, "a rotation opens no seam")

        let turning = [M.token("U", amount: 1, frac: 0.5)]
        let open = M.project(M.solved(), turning: turning).filter { $0.face == nil }
        XCTAssertGreaterThan(open.count, 27, "a mid-turn cube must expose interior plastic")

        // A slice separates on both sides, so it opens more than a face turn.
        let slice = M.project(M.solved(), turning: [M.token("M", amount: 1, frac: 0.5)])
        XCTAssertGreaterThan(slice.filter { $0.face == nil }.count, open.count)

        // ...and body faces can be switched off (sticker-only shell).
        XCTAssertTrue(M.project(M.solved(), showBody: false).allSatisfy { $0.face != nil })
    }

    func testStickersDrawOverTheirOwnBodyFace() {
        // Each sticker floats just above its cubie face, so the painter sort can
        // never put the black plastic on top of it.
        func centroid(_ f: M.ProjectedFace) -> SIMD2<Double> {
            f.corners.reduce(SIMD2(0, 0), +) / Double(f.corners.count)
        }
        let projected = M.project(M.solved())
        let bodies = projected.filter { $0.face == nil }
        for sticker in projected where sticker.face != nil {
            let c = centroid(sticker)
            // The body quad this sticker sits on shares its centroid, up to the
            // sticker's outward lift (distinct cubie faces are ≥ 0.5 apart).
            let host = bodies.first {
                let d = centroid($0) - c
                return d.x * d.x + d.y * d.y < 0.01
            }
            XCTAssertNotNil(host, "every visible sticker sits on a body face")
            if let host {
                XCTAssertLessThan(host.depth, sticker.depth,
                                  "the body must be painted before its sticker")
            }
        }
    }

    func testProjectionTagsTurningStickers() {
        // No turn: nothing is tagged. A U turn tags exactly the U-layer stickers
        // that remain visible.
        XCTAssertTrue(M.project(M.solved()).allSatisfy { !$0.isTurning })
        let turning = [M.token("U", amount: 1, frac: 0.5)]
        let projected = M.project(M.solved(), turning: turning)
        XCTAssertTrue(projected.contains { $0.isTurning }, "a U turn should tag turning stickers")
        XCTAssertTrue(projected.contains { !$0.isTurning }, "lower layers aren't turning")
    }

    func testProjectionIsSortedFarToNear() {
        let projected = M.project(M.solved())
        let depths = projected.map(\.depth)
        XCTAssertEqual(depths, depths.sorted(), "stickers must be painter-sorted")
    }

    func testYDragRevealsDifferentFaces() {
        // Spinning 180° about y swaps the two visible side faces but keeps the
        // top (U) visible — a y-rotation fixes the vertical axis, and the
        // downward elevation always shows the top.
        let front = Set(M.project(M.solved(), azimuth: 0.62, showBody: false).map(\.face))
        let back = Set(M.project(M.solved(), azimuth: 0.62 + .pi, showBody: false).map(\.face))
        XCTAssertEqual(front.count, 3)
        XCTAssertEqual(back.count, 3)
        XCTAssertNotEqual(front, back, "a 180° spin should change the visible faces")
        XCTAssertEqual(front.intersection(back), [.U], "only the top stays under a y-spin")
    }

    // MARK: Helpers

    /// Inverse of one notation token (base kept, amount 1↔3, 2 fixed).
    private func inverse(_ token: String) -> String {
        guard let t = M.parse(token) else { return token }
        let invAmount = 4 - t.amount           // 1→3, 2→2, 3→1
        let suffix = invAmount == 1 ? "" : (invAmount == 2 ? "2" : "'")
        return String(t.base) + suffix
    }
}
