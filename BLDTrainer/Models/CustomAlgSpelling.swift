import Foundation

/// Turns a stream of raw outer moves captured from the cube into a human-readable alg the
/// user can shape — the engine behind the "add a custom alg" flow.
///
/// The captured stream is always outer-layer face turns in the fixed solving frame (the cube
/// can't report a slice; a physical M arrives as its `R L'` compensation with the tail
/// relabeled by the induced frame drift). This engine lets the user re-spell each parallel
/// (same-axis) chord as a slice/wide/outer sequence and propagates the regrip each slice
/// induces onto the later chords — exactly the physics already modeled by
/// `SolveMistakeDetector.physicalTokens` (each token carries its `.tracked` outer
/// compensation and its true physical `RegripCube`, whose center permutation IS the drift).
///
/// Crucially the choices here are **cosmetic only**: the blddb lookup key is
/// `RawMoveKey.canonical(capturedOuterMoves)` regardless of how the chords are spelled, so a
/// mislabeled slice can never break matching — only the displayed string.
enum CustomAlgSpelling {

    // MARK: - Face / frame helpers

    /// Face index order shared with `SolveMistakeDetector` (U=0,R=1,F=2,D=3,L=4,B=5).
    static let faceChars: [Character] = ["U", "R", "F", "D", "L", "B"]
    private static let faceIndex: [Character: Int] =
        Dictionary(uniqueKeysWithValues: faceChars.enumerated().map { ($1, $0) })
    private static let axisOf: [Character: Int] =
        ["U": 0, "D": 0, "R": 1, "L": 1, "F": 2, "B": 2]

    /// A whole-cube rotation as a **fixed→hand** face relabeling: a move on physical (fixed)
    /// face `f` is what the user, holding the cube in this orientation, perceives (and would
    /// write) as `map[f]`. Identity = no regrip. Derived from a `RegripCube.centers`
    /// permutation (`centers[position] = source face`, so fixed→hand = its inverse).
    typealias FrameMap = [Character: Character]

    static let identityFrame: FrameMap =
        Dictionary(uniqueKeysWithValues: faceChars.map { ($0, $0) })

    /// fixed→hand map for a `centers` permutation (position→source): the hand position of
    /// source face `f` is the slot `to` with `centers[to] == f`.
    static func frameMap(fromCenters centers: [Int]) -> FrameMap {
        var map: FrameMap = [:]
        for f in 0..<6 {
            let pos = centers.firstIndex(of: f) ?? f
            map[faceChars[f]] = faceChars[pos]
        }
        return map
    }

    /// Compose two fixed→hand frames: `outer` is applied on top of `inner` (the accumulated
    /// drift after `inner` further relabeled by the new slice's `outer`).
    static func compose(_ outer: FrameMap, _ inner: FrameMap) -> FrameMap {
        var out: FrameMap = [:]
        for (f, h) in inner { out[f] = outer[h] ?? h }
        return out
    }

    /// Relabel one outer move token ("U", "R'", "F2") through a fixed→hand frame.
    static func relabel(_ move: String, by frame: FrameMap) -> String {
        guard let f = move.first, let h = frame[f] else { return move }
        return String(h) + move.dropFirst()
    }

    // MARK: - The 24 regrip orientations (for the step-2 picker + drift lookup)

    /// One whole-cube orientation: its fixed→hand relabel, a display token sequence
    /// (`[]` = identity / "no regrip"), and the raw center permutation that identifies it.
    struct Rotation {
        let map: FrameMap
        let tokens: [String]
        let centers: [Int]
        var label: String { tokens.isEmpty ? "No regrip" : tokens.joined(separator: " ") }
    }

    /// The 24 orientations, identity first, pairing `SolveMistakeDetector.rotations` (which
    /// carry the center permutations) with `RawMoveKey.rotationOrbit` (which carries the
    /// display tokens) by matching their fixed→hand face maps.
    static let rotations: [Rotation] = {
        // orbit map is written = map(reported) with reported = fixed → it is already fixed→hand.
        let orbit = RawMoveKey.rotationOrbit
        return SolveMistakeDetector.rotations.map { rc -> Rotation in
            let map = frameMap(fromCenters: rc.centers)
            let tokens = orbit.first(where: { $0.map == map })?.tokens ?? []
            return Rotation(map: map, tokens: tokens, centers: rc.centers)
        }
        // identity first
        .sorted { ($0.tokens.count, $0.label) < ($1.tokens.count, $1.label) }
    }()

    // MARK: - Spelling table (per-chord equivalent slice/wide/outer sequences)

    /// One way to spell a parallel chord: its display tokens (hand-frame), and the frame
    /// drift it induces on later chords (identity for a pure-outer spelling).
    struct Spelling: Identifiable {
        let tokens: [String]
        let driftCenters: [Int]
        var label: String { tokens.joined(separator: " ") }
        var isOuterOnly: Bool { tokens.allSatisfy { "URFDLB".contains($0.first!) } }
        var id: String { label }
    }

    private struct ObsKey: Hashable { let cp, co, ep, eo: [Int] }
    private static func obsKey(_ s: CubeState) -> ObsKey {
        ObsKey(cp: s.cp, co: s.co, ep: s.ep, eo: s.eo)
    }

    /// The state a list of fixed-frame outer moves produces from solved.
    private static func state(of moves: [String]) -> CubeState {
        var s = CubeState.solved
        moves.forEach { s.applyMoveString($0) }
        return s
    }

    /// Stable ordering of the commuting tokens within one chord: outer faces (U,R,F,D,L,B)
    /// first, then slices (M,E,S), then wides — so equivalent spellings dedupe to one label
    /// and read consistently ("U D2", not "D2 U").
    private static func tokenSortKey(_ token: String) -> (Int, Int) {
        let c = token.first!
        if let i = faceIndex[c] { return (0, i) }                 // outer
        if let i = "MES".firstIndex(of: c) { return (1, "MES".distance(from: "MES".startIndex, to: i)) }
        let lower = Character(c.uppercased())
        return (2, faceIndex[lower] ?? 0)                         // wide (u,r,f,d,l,b)
    }
    private static func sortTokens(_ tokens: [String]) -> [String] {
        tokens.sorted { tokenSortKey($0) < tokenSortKey($1) }
    }

    /// Compose two center permutations (position→source), `a` then `b`.
    private static func composeCenters(_ a: [Int], _ b: [Int]) -> [Int] {
        (0..<6).map { a[b[$0]] }
    }

    /// The axis a token turns about (0 = U/D, 1 = R/L, 2 = F/B), for every notation:
    /// outer, slice (M/E/S) and wide (lowercase). Only same-axis tokens can share a chord.
    private static func tokenAxis(_ name: String) -> Int? {
        switch Character(name.prefix(1).uppercased()) {
        case "U", "D", "E": return 0
        case "R", "L", "M": return 1
        case "F", "B", "S": return 2
        default: return nil
        }
    }

    /// The face a token belongs to, for the "never two tokens on the same face" rule
    /// (`R r'` is not a chord anybody turns — it is just `M`). Slices are their own face.
    private static func tokenFace(_ name: String) -> Character {
        Character(name.prefix(1).uppercased())
    }

    /// The whole-cube rotation a drift's centers permutation performs, as piece action.
    private static func rotationPieces(centers: [Int]) -> CubeState {
        guard let r = SolveMistakeDetector.rotations.first(where: { $0.centers == centers })
        else { return .solved }
        return CubeState(cp: r.cp, co: r.co, ep: r.ep, eo: r.eo)
    }

    /// tracked-observable (centers-identity) state → every ≤2-token same-axis spelling that
    /// produces it, with the drift each one carries. Built once from the physical/wide token
    /// set: outer moves, slices, wides, and every same-axis pair of them.
    ///
    /// A pair's recorded compensation is NOT simply the two tokens' compensations
    /// concatenated — the second token is turned in the frame the first one drifted into, so
    /// its events arrive relabeled: `comp(a then b) = comp_a ∘ (ζ_a ∘ comp_b ∘ ζ_a⁻¹)`, the
    /// same composition law `SolveMistakeLocalizer.driftGroups` is built on (it only shows up
    /// for 180° drifts within one axis — `u2` swaps U and D — which is exactly why the old
    /// outer-only pair loop never needed it).
    ///
    /// Spellings that are the same PHYSICAL execution (same compensation *and* same drift,
    /// e.g. `D E` and `d`, or `M r` and `R`) collapse to their best-ranked label, so each
    /// chord offers one row per genuinely different way to turn it.
    private static let table: [ObsKey: [Spelling]] = {
        var out: [ObsKey: [Spelling]] = [:]
        let singles = SolveMistakeDetector.physicalTokens + SolveMistakeDetector.wideTokens
        let identityCenters = Array(0..<6)

        func add(tokens rawTokens: [String], comp: CubeState, centers: [Int]) {
            guard comp != .solved else { return }              // identity chord
            let key = obsKey(comp)
            let sp = Spelling(tokens: sortTokens(rawTokens), driftCenters: centers)
            if let i = out[key]?.firstIndex(where: { $0.driftCenters == centers }) {
                if rank(sp) < rank(out[key]![i]) { out[key]![i] = sp }
                return
            }
            out[key, default: []].append(sp)
        }

        func comp(_ t: SolveMistakeDetector.PhysicalToken) -> CubeState { state(of: t.tracked) }

        for t in singles {
            add(tokens: [t.name], comp: comp(t), centers: t.state.centers)
        }
        for a in singles {
            guard let axA = tokenAxis(a.name) else { continue }
            let compA = comp(a)
            let zetaA: CubeState? = a.state.centers == identityCenters
                ? nil : rotationPieces(centers: a.state.centers)
            for b in singles where tokenAxis(b.name) == axA
                                && tokenFace(b.name) != tokenFace(a.name) {
                let compB = comp(b)
                let relabeledB = zetaA.map { $0.applying(compB).applying($0.inverse) } ?? compB
                add(tokens: [a.name, b.name], comp: compA.applying(relabeledB),
                    centers: composeCenters(a.state.centers, b.state.centers))
            }
        }
        return out
    }()

    /// Ordering for a chord's options, most plausible execution first: pure outer (the
    /// default), then a lone slice, then a lone wide, then a pair with one slice, a pair with
    /// one wide, and finally two non-outer tokens; ties alphabetical. The pair tiers matter:
    /// `U2 D` is turned as `U' E'` far more often than as the equivalent `E2 u'`.
    private static func rank(_ s: Spelling) -> (Int, Int, String) {
        func isOuter(_ t: String) -> Bool { "URFDLB".contains(t.first!) }
        func isSlice(_ t: String) -> Bool { "MES".contains(t.first!) }
        let tier: Int
        if s.isOuterOnly { tier = 0 }
        else if s.tokens.count == 1 { tier = isSlice(s.tokens[0]) ? 1 : 2 }
        else {
            let nonOuter = s.tokens.filter { !isOuter($0) }
            if nonOuter.count == 1 { tier = isSlice(nonOuter[0]) ? 3 : 4 } else { tier = 5 }
        }
        return (tier, s.tokens.count, s.label)
    }

    // MARK: - Public: reduce + walk

    /// Reduce a raw captured stream to parallel chords in execution order
    /// (`U D U' U D → [["U","D2"]]` grouped by axis), cancelling same-face runs mod 4.
    static func reduceChords(_ rawMoves: [String]) -> [[String]] {
        let reduced = RawMoveKey.canonical(rawMoves).reduced   // [(face, amt)] execution order
        var chords: [[String]] = []
        var i = 0
        while i < reduced.count {
            var j = i
            let ax = axisOf[reduced[i].face]
            var chord: [String] = []
            while j < reduced.count, axisOf[reduced[j].face] == ax {
                let m = reduced[j]
                chord.append(String(m.face) + (m.amt == 2 ? "2" : m.amt == 3 ? "'" : ""))
                j += 1
            }
            chords.append(sortTokens(chord))
            i = j
        }
        return chords
    }

    /// Spelling options for one raw chord given the current hand frame. options[0] is the
    /// pure-outer default (the relabeled raw moves); slice/wide alternatives follow.
    ///
    /// Every chord is offered, single moves included: a lone recorded `U` is equally the
    /// hands turning `U` or the hands turning the wide `d` (which the cube reports as U with
    /// a y' drift), and only the user knows which. The list is one row per physically
    /// distinct execution — 2–4 rows in practice.
    static func options(forRawChord raw: [String], frame: FrameMap) -> [Spelling] {
        let hand = sortTokens(raw.map { relabel($0, by: frame) })
        let outer = Spelling(tokens: hand, driftCenters: Array(0..<6))
        var opts = (table[obsKey(state(of: hand))] ?? []).sorted { rank($0) < rank($1) }
        // Guarantee the pure-outer default is present and first (the table always contains it
        // as the sorted outer combo, but be defensive against an ordering surprise).
        if !opts.contains(where: { $0.isOuterOnly && $0.tokens == hand }) {
            opts.insert(outer, at: 0)
        }
        return opts
    }

    /// Frame after choosing `spelling` in the current `frame` (drift composes on top).
    static func advance(frame: FrameMap, picking spelling: Spelling) -> FrameMap {
        compose(frameMap(fromCenters: spelling.driftCenters), frame)
    }

    /// Final display string: the chosen chord tokens joined, wrapped in the regrip and its
    /// undo when one was chosen (`x <moves> x'`).
    static func display(chordTokens: [[String]], regrip: Rotation) -> String {
        let body = chordTokens.flatMap { $0 }.joined(separator: " ")
        if regrip.tokens.isEmpty { return body }
        return AlgDatabase.regripDisplay(body, tokens: regrip.tokens)
    }
}
