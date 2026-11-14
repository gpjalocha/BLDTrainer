import Foundation

// MARK: - CubeRenderModel
//
// Pure geometry + move model backing the 3D reconstruction player (Solve tab).
// No SwiftUI/UIKit imports, so it unit-tests on the simulator and smoke-tests
// standalone (concatenate + `swift`, per CLAUDE.md). Ported from the verified
// Python prototype in Tools/reconstruction_prototype/.
//
// Frame: +x = R, +y = U, +z = F. Face letters follow CubeState's face order
// (U=0, R=1, F=2, D=3, L=4, B=5 — see `Face.index`, which indexes
// `CubeOrientation.userFaceColors` for display colors). Moves are in the user's
// solving frame: the analyzer's output is already frame-relative, so applying
// "U" here turns the +y layer directly — no WCA remap.
//
// The state is 54 stickers, each a (cubie position, outward normal) pair on the
// 3×3×3 grid carrying a face color. A move rotates the affected layer's stickers
// with integer quarter-turn maps (`rotateQuarterCW`); the renderer interpolates
// a turn continuously (`rotate`) and `token(_:amount:frac:)` gives the layer +
// axis + angle. The load-bearing subtlety — the continuous angle sign — is
// asserted by `rotationConventionFailures()` (see the unit test).

enum Axis: Int { case x = 0, y = 1, z = 2 }

/// A sticker's home face. `index` matches CubeState / `userFaceColors` ordering.
enum Face: String, CaseIterable {
    case U, R, F, D, L, B
    var index: Int {
        switch self {
        case .U: return 0
        case .R: return 1
        case .F: return 2
        case .D: return 3
        case .L: return 4
        case .B: return 5
        }
    }
}

enum CubeRenderModel {

    // MARK: Sticker / State

    struct Sticker: Hashable {
        let pos: SIMD3<Int>       // cubie grid position, each coord in {-1,0,1}
        let normal: SIMD3<Int>    // outward unit normal of this face
    }

    struct State: Equatable {
        var stickers: [Sticker: Face]
    }

    /// The six outward face normals and the face each carries when solved.
    static let faceNormals: [(normal: SIMD3<Int>, face: Face)] = [
        (SIMD3(0, 1, 0), .U), (SIMD3(0, -1, 0), .D),
        (SIMD3(1, 0, 0), .R), (SIMD3(-1, 0, 0), .L),
        (SIMD3(0, 0, 1), .F), (SIMD3(0, 0, -1), .B),
    ]

    /// The 26 cubie positions (all grid cells except the core).
    static let allPositions: [SIMD3<Int>] = {
        var out: [SIMD3<Int>] = []
        for x in -1...1 { for y in -1...1 { for z in -1...1 {
            if x == 0 && y == 0 && z == 0 { continue }
            out.append(SIMD3(x, y, z))
        } } }
        return out
    }()

    /// A freshly solved cube (54 stickers).
    static func solved() -> State {
        var stickers: [Sticker: Face] = [:]
        for pos in allPositions {
            for (normal, face) in faceNormals {
                let onFace = (normal.x != 0 && normal.x == pos.x)
                          || (normal.y != 0 && normal.y == pos.y)
                          || (normal.z != 0 && normal.z == pos.z)
                if onFace { stickers[Sticker(pos: pos, normal: normal)] = face }
            }
        }
        return State(stickers: stickers)
    }

    // MARK: Move table

    struct MoveDef {
        let axis: Axis
        let sign: Int                 // +1 = CW about the positive axis end
        let inLayer: (Int) -> Bool    // does this coord (on `axis`) turn?
    }

    /// Every recognized token base: faces, slices (M/E/S), wides (r/l/u/d/f/b),
    /// rotations (x/y/z). Matches convert_blddb.py's `_MOVE_DEF`.
    static func moveDef(_ base: Character) -> MoveDef? {
        switch base {
        case "U": return MoveDef(axis: .y, sign:  1, inLayer: { $0 == 1 })
        case "D": return MoveDef(axis: .y, sign: -1, inLayer: { $0 == -1 })
        case "R": return MoveDef(axis: .x, sign:  1, inLayer: { $0 == 1 })
        case "L": return MoveDef(axis: .x, sign: -1, inLayer: { $0 == -1 })
        case "F": return MoveDef(axis: .z, sign:  1, inLayer: { $0 == 1 })
        case "B": return MoveDef(axis: .z, sign: -1, inLayer: { $0 == -1 })
        case "M": return MoveDef(axis: .x, sign: -1, inLayer: { $0 == 0 })
        case "E": return MoveDef(axis: .y, sign: -1, inLayer: { $0 == 0 })
        case "S": return MoveDef(axis: .z, sign:  1, inLayer: { $0 == 0 })
        case "u": return MoveDef(axis: .y, sign:  1, inLayer: { $0 >= 0 })
        case "d": return MoveDef(axis: .y, sign: -1, inLayer: { $0 <= 0 })
        case "r": return MoveDef(axis: .x, sign:  1, inLayer: { $0 >= 0 })
        case "l": return MoveDef(axis: .x, sign: -1, inLayer: { $0 <= 0 })
        case "f": return MoveDef(axis: .z, sign:  1, inLayer: { $0 >= 0 })
        case "b": return MoveDef(axis: .z, sign: -1, inLayer: { $0 <= 0 })
        case "x": return MoveDef(axis: .x, sign:  1, inLayer: { _ in true })
        case "y": return MoveDef(axis: .y, sign:  1, inLayer: { _ in true })
        case "z": return MoveDef(axis: .z, sign:  1, inLayer: { _ in true })
        default:  return nil
        }
    }

    /// All recognized bases, in a stable order (for the self-check / iteration).
    static let allBases: [Character] = Array("UDRLFBMESudrlfbxyz")

    struct Token: Equatable {
        let base: Character
        let amount: Int     // 1, 2, or 3 (3 = prime / one CCW quarter)
    }

    /// Parse one notation token ("R", "U2", "M'", "x'"). Accepts ' ’ - as prime.
    static func parse(_ token: String) -> Token? {
        guard let first = token.first, moveDef(first) != nil else { return nil }
        switch token.dropFirst() {
        case "":            return Token(base: first, amount: 1)
        case "2":           return Token(base: first, amount: 2)
        case "'", "’", "-": return Token(base: first, amount: 3)
        default:            return nil
        }
    }

    // MARK: Rotations

    /// One clockwise integer quarter turn about `axis` (viewed from its positive
    /// end). Matches the prototype's `_ROT3` — the geometric source of truth.
    static func rotateQuarterCW(_ v: SIMD3<Int>, _ axis: Axis) -> SIMD3<Int> {
        switch axis {
        case .x: return SIMD3(v.x, v.z, -v.y)
        case .y: return SIMD3(-v.z, v.y, v.x)
        case .z: return SIMD3(v.y, -v.x, v.z)
        }
    }

    /// Continuous rotation about `axis` by `angle` radians (for interpolated
    /// turns). NB: this is the OPPOSITE sense to `rotateQuarterCW` —
    /// `rotateQuarterCW == rotate(·, -90°)` — which is exactly why the continuous
    /// angle in `token(_:amount:frac:)` carries a leading minus. See the
    /// self-check.
    static func rotate(_ v: SIMD3<Double>, _ axis: Axis, _ angle: Double) -> SIMD3<Double> {
        let c = cos(angle), s = sin(angle)
        switch axis {
        case .x: return SIMD3(v.x, c * v.y - s * v.z, s * v.y + c * v.z)
        case .y: return SIMD3(c * v.x + s * v.z, v.y, -s * v.x + c * v.z)
        case .z: return SIMD3(c * v.x - s * v.y, s * v.x + c * v.y, v.z)
        }
    }

    // MARK: Applying moves (discrete)

    static func apply(_ state: State, base: Character, amount: Int) -> State {
        guard let def = moveDef(base) else { return state }
        let quarters = ((def.sign * amount) % 4 + 4) % 4
        let idx = def.axis.rawValue
        var out: [Sticker: Face] = [:]
        out.reserveCapacity(state.stickers.count)
        for (sticker, face) in state.stickers {
            var pos = sticker.pos, normal = sticker.normal
            if def.inLayer(pos[idx]) {
                for _ in 0..<quarters {
                    pos = rotateQuarterCW(pos, def.axis)
                    normal = rotateQuarterCW(normal, def.axis)
                }
            }
            out[Sticker(pos: pos, normal: normal)] = face
        }
        return State(stickers: out)
    }

    static func apply(_ state: State, token: String) -> State {
        guard let t = parse(token) else { return state }
        return apply(state, base: t.base, amount: t.amount)
    }

    static func apply(_ state: State, sequence: [String]) -> State {
        sequence.reduce(state) { apply($0, token: $1) }
    }

    // MARK: Turn animation

    struct LayerTurn {
        let layer: Set<SIMD3<Int>>
        let axis: Axis
        let angle: Double
        /// Does the core turn with this layer (slices and wides/rotations do,
        /// outer face turns don't)? Only `project`'s hidden-face culling needs it:
        /// the core is a cell like any other when deciding whether a cubie's inner
        /// face is pressed against something that moves with it.
        let turnsCore: Bool
    }

    /// The cubie positions turned by `base`.
    static func turningLayer(_ base: Character) -> Set<SIMD3<Int>> {
        guard let def = moveDef(base) else { return [] }
        let idx = def.axis.rawValue
        return Set(allPositions.filter { def.inLayer($0[idx]) })
    }

    /// The layer + axis + continuous angle for `base` at animation fraction
    /// `frac` in [0, 1]. At frac = 1 this reproduces the discrete move exactly
    /// (asserted by `rotationConventionFailures`). A prime (amount 3) animates
    /// the SHORT way (one CCW quarter), not 270°.
    ///
    /// A half-turn (amount 2) reaches the same state whichever way it spins, so the
    /// discrete result is direction-agnostic; `doubleReversed` flips only the
    /// ANIMATION sense (a `D2` the user turned as `D' D'` should sweep the opposite
    /// way to one turned as `D D`). Ignored for singles/primes.
    static func token(_ base: Character, amount: Int, frac: Double,
                      doubleReversed: Bool = false) -> LayerTurn {
        let def = moveDef(base)!                       // callers pass valid bases
        var signedQuarter = def.sign * (amount == 3 ? -1 : amount)
        if amount == 2, doubleReversed { signedQuarter = -signedQuarter }
        let angle = (-Double.pi / 2.0) * Double(signedQuarter) * frac
        return LayerTurn(layer: turningLayer(base), axis: def.axis, angle: angle,
                         turnsCore: def.inLayer(0))
    }

    // MARK: Orthographic projection

    struct ProjectedFace {
        let face: Face?               // nil = bare cubie body (interior plastic)
        let corners: [SIMD2<Double>]  // 4 points, math coords (y up), origin-centered
        let depth: Double             // view-space z; larger = nearer the camera
        let isTurning: Bool           // part of an in-flight layer turn (for highlights)
    }

    /// How far a sticker floats above its cubie's surface, so the painter sort
    /// always puts it after the body quad it sits on (they'd otherwise be exactly
    /// coplanar and order arbitrarily).
    static let stickerLift = 0.003

    /// The 4 corners of a cubie face in 3D: `inset` = half-width (0.5 = the full
    /// cubie face, less = a sticker), `lift` = distance out along the normal.
    static func stickerCorners(pos: SIMD3<Int>, normal: SIMD3<Int>,
                               inset: Double, lift: Double = 0) -> [SIMD3<Double>] {
        let axisN = normal.x != 0 ? 0 : (normal.y != 0 ? 1 : 2)
        let a1 = (axisN + 1) % 3, a2 = (axisN + 2) % 3
        var e1 = SIMD3<Double>(repeating: 0); e1[a1] = 1
        var e2 = SIMD3<Double>(repeating: 0); e2[a2] = 1
        let center = dbl(pos) + (0.5 + lift) * dbl(normal)
        let offsets: [(Double, Double)] = [(-1, -1), (1, -1), (1, 1), (-1, 1)]
        return offsets.map { center + $0.0 * inset * e1 + $0.1 * inset * e2 }
    }

    /// Backface-culled, painter-sorted (far → near) faces for an orthographic
    /// view. `elevation` tilts to look down at the top; `azimuth` spins about y
    /// (the drag axis). `turning` interpolates in-flight layer turns. Depth sort
    /// is exact for the convex cube — disjoint sticker planes never intersect.
    ///
    /// With `showBody` each cubie also emits its exposed full-size faces
    /// (`face == nil`), so the cube renders as solid plastic rather than a shell of
    /// floating stickers — otherwise the background shows through the gaps between
    /// stickers and straight through the cube whenever a turn opens it up. Faces
    /// buried against a co-moving neighbour aren't emitted at all, so an assembled
    /// cube costs exactly the 27 quads the visible stickers sit on.
    static func project(_ state: State,
                        elevation: Double = 0.60,
                        azimuth: Double = 0.62,
                        turning: [LayerTurn] = [],
                        inset: Double = 0.48,
                        showBody: Bool = true) -> [ProjectedFace] {
        let eps = 0.02
        func view(_ v: SIMD3<Double>) -> SIMD3<Double> {
            rotate(rotate(v, .y, azimuth), .x, elevation)
        }
        var out: [ProjectedFace] = []
        out.reserveCapacity(showBody ? 128 : 54)

        func emit(pos: SIMD3<Int>, normal: SIMD3<Int>, face: Face?,
                  inset: Double, lift: Double) {
            var corners = stickerCorners(pos: pos, normal: normal, inset: inset, lift: lift)
            var normalD = dbl(normal)
            let turn = turning.first(where: { $0.layer.contains(pos) })
            if let turn {
                corners = corners.map { rotate($0, turn.axis, turn.angle) }
                normalD = rotate(normalD, turn.axis, turn.angle)
            }
            let vn = view(normalD)
            if vn.z <= eps { return }                  // facing away from camera
            let vc = corners.map(view)
            let depth = vc.reduce(0.0) { $0 + $1.z } / Double(vc.count)
            out.append(ProjectedFace(face: face,
                                     corners: vc.map { SIMD2($0.x, $0.y) },
                                     depth: depth,
                                     isTurning: turn != nil))
        }

        if showBody {
            // A cubie face pressed flat against a neighbour that turns WITH it can
            // never be seen, so it isn't emitted: it would be pure overdraw, and a
            // buried quad is exactly the case where sorting by centroid depth can
            // paint over a surface sticker in front of it. Faces along a turning
            // layer's seam have no such neighbour, so they appear as the layer opens.
            let core = SIMD3<Int>(0, 0, 0)
            let occupied = Set(allPositions)
            func group(_ p: SIMD3<Int>) -> Int? {
                p == core ? turning.firstIndex { $0.turnsCore }
                          : turning.firstIndex { $0.layer.contains(p) }
            }
            for pos in allPositions {
                let g = group(pos)
                for (normal, _) in faceNormals {
                    let neighbour = pos &+ normal
                    let filled = occupied.contains(neighbour) || neighbour == core
                    if filled, group(neighbour) == g { continue }
                    emit(pos: pos, normal: normal, face: nil, inset: 0.5, lift: 0)
                }
            }
        }
        for (sticker, face) in state.stickers {
            emit(pos: sticker.pos, normal: sticker.normal, face: face,
                 inset: inset, lift: stickerLift)
        }
        return out.sorted { $0.depth < $1.depth }
    }

    // MARK: Colors

    /// The physical color a face carries under the user's solving orientation.
    /// (Kept here — CubeOrientation is pure Foundation — so the view only maps
    /// CubeColor → SwiftUI Color.)
    static func color(_ face: Face, in orientation: CubeOrientation) -> CubeColor {
        orientation.userFaceColors[face.index]
    }

    // MARK: Self-check (guards the rotation-direction convention)

    /// Every token's continuous animation at frac = 1 must land on the exact
    /// discrete after-state. Returns human-readable failures (empty = OK). The
    /// naive `+90°` convention passes a solved-cube round-trip yet animates
    /// backwards and snaps — only this converge-to-discrete check catches it.
    static func rotationConventionFailures() -> [String] {
        var failures: [String] = []
        for base in allBases {
            guard let def = moveDef(base) else { continue }
            for amount in 1...3 {
                let turn = token(base, amount: amount, frac: 1.0)
                let quarters = ((def.sign * amount) % 4 + 4) % 4
                for pos in turn.layer {
                    let continuous = roundToInt(rotate(dbl(pos), turn.axis, turn.angle))
                    var discrete = pos
                    for _ in 0..<quarters { discrete = rotateQuarterCW(discrete, def.axis) }
                    if continuous != discrete {
                        failures.append("\(base)\(amount) @\(pos): cont \(continuous) != disc \(discrete)")
                    }
                }
            }
        }
        return failures
    }

    // MARK: Small helpers

    private static func dbl(_ v: SIMD3<Int>) -> SIMD3<Double> {
        SIMD3(Double(v.x), Double(v.y), Double(v.z))
    }

    private static func roundToInt(_ v: SIMD3<Double>) -> SIMD3<Int> {
        SIMD3(Int(v.x.rounded()), Int(v.y.rounded()), Int(v.z.rounded()))
    }
}
