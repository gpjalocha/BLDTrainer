import Foundation

/// Detects a plausible *extra move sequence* (≤2 moves HTM, including slice and wide moves)
/// accidentally inserted somewhere inside an otherwise-correct blindfolded solve, given only
/// the DNF residual cube state.
///
/// ## The physical table and the orbit column
/// Every candidate sequence over {U,R,F,D,L,B,M,E,S} × {1,',2} (all singles and pairs — wide
/// moves arise for free as outer+slice pairs: r = R M', u = U E', f = F S, …) is stored by its
/// *physical* state: corners, edges, AND the raw 6-center permutation it performs — the
/// **orbit column**. Outer-only sequences carry the identity orbit [0,1,2,3,4,5]; every
/// slice-involving sequence moves centers.
///
/// The tracked `CubeState` has no centers: the hardware reports a slice as its outer-layer
/// compensation (M as `R L'`). Each slice's physical state is self-derived at build time as
/// tracked · (the unique corner-cleaning rotation) — unique because the rotation group acts
/// faithfully on corners — and that unique rotation IS the baked one, so its center
/// permutation is the slice's true orbit; no hand-written slice tables to get a direction
/// wrong.
///
/// ## The drift model (what a mid-solve residual actually looks like)
/// A center-shifting mistake X physically rotates the core relative to the solver's hands
/// (an E2 spins it y2), and a blindfolded solver keeps executing the rest of the solution B
/// in the HAND frame — so the cube reports the whole tail relabeled through that rotation.
/// The final tracked residual is therefore
///     residual = B⁻¹ · Xphysical · B · drift
/// — the mistake's *physical* form conjugated by the tail, times a leftover frame-drift
/// rotation — and NOT a conjugate of X's tracked compensation form. Composing the residual
/// with the rotation r that undoes the drift exposes X's cycle structure, and r's center
/// permutation is X's orbit; r = identity covers outer-only mistakes (no drift).
///
/// ## Matching passes
/// 1. **Exact** — a full-state hit (pieces + orbit vector) in some regrip names the *exact*
///    sequence executed: "M", not "one of M/E/S". Sound when the mistake happened at (or
///    conjugates cleanly to) the end of the solve.
/// 2. **Structural** — mid-solve, conjugation relabels pieces but preserves cycle structure:
///    match the conjugation-invariant signature of multiply(residual, r) *within orbit bucket
///    r.centers*, for every regrip r. Tiers, most reliable first: (a) corner-solving regrips —
///    pure slices, whose corners stay an exact rotation; (b) the identity regrip — outer-only
///    mistakes; (c) any other regrip — slice+face and wide mistakes, whose corners are
///    conjugated and so can't confirm the regrip. Caveat: deep mid-solve the matching orbit
///    can differ from the physical one (conjugation can map x-corners onto y-corners), so the
///    hint stays phrased as "possible".
enum SolveMistakeDetector {

    // MARK: - Public API

    struct Candidate {
        /// All move-sequence spellings that produce this exact state (capped),
        /// e.g. ["M"] (physical, orbit-mapped) or ["M", "R L'"] (tracked identity-orbit form).
        let names: [String]
        /// True if any spelling involves a slice or wide move — the physical cube would then
        /// also show displaced centers (the orbit change).
        let involvesSliceOrWide: Bool
        /// Human description of the entry's structure, e.g.
        /// "slice quarter turn — corners untouched, edges 4-cycle, centers shifted".
        let structure: String

        var display: String { names.joined(separator: " / ") }
    }

    /// Candidate extra sequences that match the residual DNF state (see the matching passes
    /// in the type doc). Empty when the state doesn't look like "correct solve + one inserted
    /// sequence".
    static func candidateExtraMoves(for residual: CubeState) -> [Candidate] {
        guard !residual.isSolved else { return [] }
        let base = RegripCube(cp: residual.cp, co: residual.co, ep: residual.ep, eo: residual.eo,
                              centers: identityCenters)

        // Pass 1 — exact orbit-mapped lookup. The tracked residual has identity centers, so
        // multiply(base, r) lands in orbit bucket r.centers automatically; a full-state hit
        // names the exact sequence. Non-identity orbits first so the most specific structure
        // (e.g. "slice quarter turn") headlines the hint; the identity-orbit (no-regrip) hit,
        // when present, is appended last.
        var exact: [Candidate] = []
        for r in rotations where r != RegripCube() {
            if let i = table.byState[StateKey(multiply(base, r))] {
                exact.append(table.entries[i])
            }
        }
        if let i = table.byState[StateKey(base)] { exact.append(table.entries[i]) }
        if !exact.isEmpty { return exact }

        // Pass 2 — structural drift match (see the drift model in the type doc): for every
        // regrip r, match the conjugation-invariant signature of residual·r within orbit
        // bucket r.centers. Tiered by reliability.
        var tierSlice: [Candidate] = []      // (a) corner-solving regrips — pure slices
        var tierDrift: [Candidate] = []      // (c) other regrips — slice+face / wide mistakes
        var seenSlice = Set<Int>(), seenDrift = Set<Int>()
        for r in rotations where r != RegripCube() {
            let g = multiply(base, r)
            let sig = signature(cp: g.cp, co: g.co, ep: g.ep, eo: g.eo)
            let hits = table.bySignatureInOrbit[g.centers]?[sig] ?? []
            if g.cornersSolved {
                for i in hits where seenSlice.insert(i).inserted { tierSlice.append(table.entries[i]) }
            } else {
                for i in hits where seenDrift.insert(i).inserted { tierDrift.append(table.entries[i]) }
            }
        }
        // (b) identity regrip — outer-only mistakes (no drift).
        let sig = signature(cp: base.cp, co: base.co, ep: base.ep, eo: base.eo)
        let tierOuter = (table.bySignatureInOrbit[identityCenters]?[sig] ?? []).map { table.entries[$0] }

        if !tierSlice.isEmpty {
            // A single-token slice hit is the simplest explanation — trust it exclusively,
            // keeping combo noise out. When only multi-token combos matched, hedge: a buried
            // plain slice can land on a wrong combo's shape, so append the alternatives.
            if tierSlice.contains(where: { $0.names.contains { !$0.contains(" ") } }) {
                return tierSlice
            }
            return tierSlice + tierOuter + tierDrift
        }
        if !tierOuter.isEmpty { return tierOuter }
        return tierDrift
    }

    /// True if two cycle lists (each `(length, orientationSum)`) are identical.
    private static func cyclesEqual(_ a: [(Int, Int)], _ b: [(Int, Int)]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
    }

    /// Ready-to-display hint for the DNF screen, or nil when nothing matches.
    static func hintText(for residual: CubeState) -> String? {
        let candidates = candidateExtraMoves(for: residual)
        guard let first = candidates.first else { return nil }
        // Exact/orbit matches pin the sequence down; signature fallbacks can't tell WHICH
        // face was turned (an extra U matches every quarter turn), so several spellings are
        // listed. Lead with the structural description and dedupe names across candidates.
        var seenNames = Set<String>(), names: [String] = []
        for n in candidates.flatMap(\.names) where seenNames.insert(n).inserted { names.append(n) }
        let examples = names.prefix(4).joined(separator: " / ")
        let more = names.count > 4 ? " (or \(names.count - 4) more)" : ""
        var text = "Possible extra move: a \(first.structure).\nLooks like: \(examples)\(more)."
        if candidates.contains(where: \.involvesSliceOrWide) {
            text += "\nA slice/wide variant would also have shifted the centers."
        }
        return text
    }

    // MARK: - Extended cube model (corners + edges + centers)

    /// Corners + edges (the tracked/observable frame, same layout as `CubeState`) plus a
    /// 6-center permutation (U=0,R=1,F=2,D=3,L=4,B=5) so slices/wides/rotations can be modeled
    /// by their true effect. The tracker never sees `centers`; they are the table's orbit column.
    struct RegripCube: Equatable {
        var cp = Array(0..<8)
        var co = Array(repeating: 0, count: 8)
        var ep = Array(0..<12)
        var eo = Array(repeating: 0, count: 12)
        var centers = Array(0..<6)

        var cornersSolved: Bool { cp == Array(0..<8) && co.allSatisfy { $0 == 0 } }
    }

    /// A whole-cube move/rotation as pull-back deltas, applied like `CubeState.applyBaseMove`:
    /// `new[to] = old[from]` for permutation, plus an orientation delta.
    private struct Delta {
        let cp: [Int], co: [Int], ep: [Int], eo: [Int], ct: [Int]
    }

    private static func apply(_ d: Delta, to s: RegripCube) -> RegripCube {
        var r = RegripCube()
        for to in 0..<8 {
            r.cp[to] = s.cp[d.cp[to]]
            r.co[to] = (s.co[d.cp[to]] + d.co[to]) % 3
        }
        for to in 0..<12 {
            r.ep[to] = s.ep[d.ep[to]]
            r.eo[to] = (s.eo[d.ep[to]] + d.eo[to]) % 2
        }
        for to in 0..<6 { r.centers[to] = s.centers[d.ct[to]] }
        return r
    }

    /// Compose two states: `a` performed first, then `b` (= b ∘ a).
    private static func multiply(_ a: RegripCube, _ b: RegripCube) -> RegripCube {
        var r = RegripCube()
        for i in 0..<8 {
            r.cp[i] = a.cp[b.cp[i]]
            r.co[i] = (a.co[b.cp[i]] + b.co[i]) % 3
        }
        for i in 0..<12 {
            r.ep[i] = a.ep[b.ep[i]]
            r.eo[i] = (a.eo[b.ep[i]] + b.eo[i]) % 2
        }
        for i in 0..<6 { r.centers[i] = a.centers[b.centers[i]] }
        return r
    }

    // MARK: - Base moves (outer) and rotation generators

    private static let identityCenters = Array(0..<6)

    /// Outer face moves reuse `CubeState`'s tables and leave centers fixed.
    private static func outerDelta(_ face: Int) -> Delta {
        let m = CubeState.moves[face]
        return Delta(cp: m.cp, co: m.co, ep: m.ep, eo: m.eo, ct: identityCenters)
    }

    /// Whole-cube rotation x (follows R: U→F→D→B), derived by hand and verified in tests.
    private static let rotXDelta = Delta(
        cp: [3, 2, 6, 7, 0, 1, 5, 4],
        co: [2, 1, 2, 1, 1, 2, 1, 2],
        ep: [11, 3, 10, 7, 8, 1, 9, 5, 0, 2, 6, 4],
        eo: [0, 1, 0, 1, 0, 1, 0, 1, 0, 0, 0, 0],
        ct: [5, 1, 0, 2, 4, 3])

    /// Whole-cube rotation y (follows U: F→L→B→R).
    private static let rotYDelta = Delta(
        cp: [3, 0, 1, 2, 7, 4, 5, 6],
        co: [0, 0, 0, 0, 0, 0, 0, 0],
        ep: [3, 0, 1, 2, 7, 4, 5, 6, 11, 8, 9, 10],
        eo: [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1],
        ct: [0, 5, 1, 3, 2, 4])

    static func applyMoveTokens(_ tokens: [String], to start: RegripCube) -> RegripCube {
        let faceMap = ["U": 0, "R": 1, "F": 2, "D": 3, "L": 4, "B": 5]
        var s = start
        for t in tokens {
            guard let face = faceMap[String(t.prefix(1))] else { continue }
            let times = t.hasSuffix("2") ? 2 : (t.hasSuffix("'") ? 3 : 1)
            let d = outerDelta(face)
            for _ in 0..<times { s = apply(d, to: s) }
        }
        return s
    }

    /// The 24 whole-cube rotations, generated by composing x and y from the identity.
    static let rotations: [RegripCube] = {
        let x = apply(rotXDelta, to: RegripCube())
        let y = apply(rotYDelta, to: RegripCube())
        var seen: [RegripCube] = []
        var frontier = [RegripCube()]
        while let s = frontier.popLast() {
            if seen.contains(s) { continue }
            seen.append(s)
            frontier.append(multiply(s, x))
            frontier.append(multiply(s, y))
        }
        return seen
    }()

    // MARK: - Regrip: recover a tracked move's true structure + orbit

    struct Regripped {
        /// Corner cycles as (length, twistSum mod 3), edge cycles as (length, flipSum mod 2).
        let cornerCycles: [(Int, Int)]
        let edgeCycles: [(Int, Int)]
        /// The center permutation the physical move performed (the orbit), as its cycles.
        let orbitCycles: [(Int, Int)]
        /// True if some regrip left the corners solved (the move is slice-like / cleanly a
        /// single-orbit move in some orientation).
        let cornersCleanable: Bool
    }

    /// Search the 24 regrips for one that leaves `observable`'s corners solved. The observable
    /// is a tracked state (centers identity); the cleaning rotation's own center permutation is
    /// the physical move's orbit. Falls back to the observable's own cycles when nothing cleans.
    static func regrip(_ observable: RegripCube) -> Regripped {
        for r in rotations {
            let cand = multiply(observable, r)
            if cand.cornersSolved {
                return Regripped(
                    cornerCycles: cornerCycles(cand.cp, cand.co),
                    edgeCycles: edgeCycles(cand.ep, cand.eo),
                    // r cleans the corners; the baked rotation was r, so the physical move's
                    // center action equals r's center permutation.
                    orbitCycles: centerCycles(r.centers),
                    cornersCleanable: true)
            }
        }
        return Regripped(
            cornerCycles: cornerCycles(observable.cp, observable.co),
            edgeCycles: edgeCycles(observable.ep, observable.eo),
            orbitCycles: [],
            cornersCleanable: false)
    }

    // MARK: - Cycle extraction & signature

    private static func perms(_ perm: [Int], _ ori: [Int], mod: Int) -> [(Int, Int)] {
        var seen = [Bool](repeating: false, count: perm.count)
        var out: [(Int, Int)] = []
        for start in perm.indices where !seen[start] {
            var len = 0, twist = 0, i = start
            repeat {
                seen[i] = true
                len += 1
                twist += ori[i]
                i = perm[i]
            } while i != start
            twist %= mod
            if len > 1 || twist != 0 { out.append((len, twist)) }
        }
        return out.sorted { $0.0 != $1.0 ? $0.0 < $1.0 : $0.1 < $1.1 }
    }

    static func cornerCycles(_ cp: [Int], _ co: [Int]) -> [(Int, Int)] { perms(cp, co, mod: 3) }
    static func edgeCycles(_ ep: [Int], _ eo: [Int]) -> [(Int, Int)] { perms(ep, eo, mod: 2) }
    static func centerCycles(_ ct: [Int]) -> [(Int, Int)] {
        perms(ct, Array(repeating: 0, count: 6), mod: 1)
    }

    /// Conjugation-invariant key of a tracked state: its corner and edge cycle structure.
    static func signature(cp: [Int], co: [Int], ep: [Int], eo: [Int]) -> String {
        let c = cornerCycles(cp, co)
        let e = edgeCycles(ep, eo)
        return "C" + c.map { "(\($0.0),\($0.1))" }.joined()
             + "E" + e.map { "(\($0.0),\($0.1))" }.joined()
    }

    /// The user's `(corners);(edges);(orbit)` notation for a regripped move, e.g.
    /// `(4)';(4)';(4)` — corner 4-cycle, oriented edge 4-cycle, center 4-cycle.
    static func cycleNotation(_ r: Regripped) -> String {
        func fmt(_ cs: [(Int, Int)]) -> String {
            cs.isEmpty ? "-" : cs.map { $0.1 == 0 ? "(\($0.0))" : "(\($0.0))'" }.joined()
        }
        return "\(fmt(r.cornerCycles));\(fmt(r.edgeCycles));\(fmt(r.orbitCycles))"
    }

    // MARK: - Physical move set

    /// One single move in the physical frame: its display name, the outer-move expansion the
    /// smart cube reports for it (compensation form for slices), and its true physical state
    /// with the orbit column filled in.
    struct PhysicalToken {
        let name: String
        let tracked: [String]
        let state: RegripCube
    }

    /// The 27 single moves: {U,R,F,D,L,B,M,E,S} × {1,',2}. Outer moves leave centers fixed.
    /// Each slice's physical state is derived as tracked-compensation · (the unique
    /// corner-cleaning rotation): rotations act faithfully on corners, so exactly one rotation
    /// solves the tracked form's corners, and it is the baked whole-cube rotation itself
    /// (M = R L' x') — its center permutation is the slice's true orbit.
    static let physicalTokens: [PhysicalToken] = {
        var out: [PhysicalToken] = []
        for face in ["U", "R", "F", "D", "L", "B"] {
            for s in ["", "'", "2"] {
                let mv = face + s
                out.append(PhysicalToken(name: mv, tracked: [mv],
                                         state: applyMoveTokens([mv], to: RegripCube())))
            }
        }
        let sliceTracked: [(String, [String])] = [
            ("M", ["R", "L'"]), ("M'", ["R'", "L"]), ("M2", ["R2", "L2"]),
            ("E", ["U", "D'"]), ("E'", ["U'", "D"]), ("E2", ["U2", "D2"]),
            ("S", ["F'", "B"]), ("S'", ["F", "B'"]), ("S2", ["F2", "B2"]),
        ]
        for (name, tr) in sliceTracked {
            let t = applyMoveTokens(tr, to: RegripCube())
            guard let cleaner = rotations.first(where: {
                $0 != RegripCube() && multiply(t, $0).cornersSolved
            }) else { fatalError("no corner-cleaning rotation for slice \(name)") }
            out.append(PhysicalToken(name: name, tracked: tr, state: multiply(t, cleaner)))
        }
        return out
    }()

    /// The 18 wide moves as named outer+slice compositions (r = R M', u = U E', f = F S, …).
    /// The pair loop regenerates the same states; registering these by name just gives the
    /// merged table entry its friendly single-token spelling.
    static let wideTokens: [PhysicalToken] = {
        let pairs: [(String, String, String)] = [
            ("r", "R", "M'"), ("r'", "R'", "M"), ("r2", "R2", "M2"),
            ("l", "L", "M"), ("l'", "L'", "M'"), ("l2", "L2", "M2"),
            ("u", "U", "E'"), ("u'", "U'", "E"), ("u2", "U2", "E2"),
            ("d", "D", "E"), ("d'", "D'", "E'"), ("d2", "D2", "E2"),
            ("f", "F", "S"), ("f'", "F'", "S'"), ("f2", "F2", "S2"),
            ("b", "B", "S'"), ("b'", "B'", "S"), ("b2", "B2", "S2"),
        ]
        let byName = Dictionary(uniqueKeysWithValues: physicalTokens.map { ($0.name, $0) })
        return pairs.map { wide, a, b in
            let ta = byName[a]!, tb = byName[b]!
            return PhysicalToken(name: wide, tracked: ta.tracked + tb.tracked,
                                 state: multiply(ta.state, tb.state))
        }
    }()

    /// The observable (tracked, centers-identity) state a token sequence produces.
    static func observableState(of outerMoves: [String]) -> RegripCube {
        applyMoveTokens(outerMoves, to: RegripCube())
    }

    // MARK: - Human description of an entry's structure

    private static func structureText(of s: RegripCube) -> String {
        let c = cornerCycles(s.cp, s.co)
        let e = edgeCycles(s.ep, s.eo)
        let o = centerCycles(s.centers)
        func list(_ cs: [(Int, Int)]) -> String {
            cs.isEmpty ? "none" : cs.map { "\($0.0)-cycle" }.joined(separator: " + ")
        }
        if o.isEmpty {
            if c.count == 1, e.count == 1, c[0].0 == e[0].0 {
                let word = c[0].0 == 2 ? "double turn" : "quarter turn"
                return "\(word) — a \(c[0].0)-cycle of corners and of edges"
            }
            return "2-move sequence — corners \(list(c)), edges \(list(e))"
        }
        if c.isEmpty {
            let kind = e.allSatisfy { $0.0 == 2 } ? "slice double turn" : "slice quarter turn"
            return "\(kind) — corners untouched, edges \(list(e)), centers shifted"
        }
        return "wide turn / slice+face sequence — corners \(list(c)), edges \(list(e)), centers shifted"
    }

    // MARK: - Precomputed table (all sequences ≤2 tokens, orbit column included)

    private struct StateKey: Hashable {
        let cp: [Int], co: [Int], ep: [Int], eo: [Int], ct: [Int]
        init(_ s: RegripCube) { cp = s.cp; co = s.co; ep = s.ep; eo = s.eo; ct = s.centers }
    }

    private struct Table {
        var entries: [Candidate] = []
        /// Exact physical state (pieces + orbit) → entry.
        var byState: [StateKey: Int] = [:]
        /// Orbit column (raw center vector) → conjugation-invariant signature → entries.
        var bySignatureInOrbit: [[Int]: [String: [Int]]] = [:]
    }

    private static let maxNamesPerEntry = 3

    private static func isSliceOrWideName(_ name: String) -> Bool {
        name.split(separator: " ").contains { !"URFDLB".contains($0.first!) }
    }

    private static let table: Table = {
        var t = Table()

        func register(name: String, state: RegripCube, sliceOrWide: Bool) {
            guard state != RegripCube() else { return }
            let key = StateKey(state)
            let isSingleToken = !name.contains(" ")
            if let i = t.byState[key] {
                let e = t.entries[i]
                let firstOuterSpelling = !sliceOrWide && !e.names.contains(where: { !isSliceOrWideName($0) })
                if e.names.count < maxNamesPerEntry && !e.names.contains(name)
                    && (isSingleToken || firstOuterSpelling) {
                    t.entries[i] = Candidate(names: e.names + [name],
                                             involvesSliceOrWide: e.involvesSliceOrWide || sliceOrWide,
                                             structure: e.structure)
                }
                return
            }
            t.byState[key] = t.entries.count
            t.entries.append(Candidate(names: [name], involvesSliceOrWide: sliceOrWide,
                                       structure: structureText(of: state)))
            t.bySignatureInOrbit[state.centers, default: [:]][
                signature(cp: state.cp, co: state.co, ep: state.ep, eo: state.eo),
                default: []].append(t.entries.count - 1)
        }

        /// Register a sequence by its physical state only (orbit column = its center vector).
        /// No tracked-compensation aliases: under the drift model a mid-solve slice residual
        /// never resembles the compensation form (the reported tail is relabeled by the drift),
        /// so those aliases matched nothing physical and only added display noise (u2 next to
        /// D2). End-of-solve compensation readings still surface via the exact pass, which
        /// hits the physical outer entry (R L') alongside the slice entry (M).
        func registerSequence(name: String, tokens: [PhysicalToken]) {
            let physical = tokens.dropFirst().reduce(tokens[0].state) { multiply($0, $1.state) }
            register(name: name, state: physical,
                     sliceOrWide: physical.centers != identityCenters)
        }

        for tok in physicalTokens { registerSequence(name: tok.name, tokens: [tok]) }
        for w in wideTokens { registerSequence(name: w.name, tokens: [w]) }
        for a in physicalTokens {
            for b in physicalTokens {
                registerSequence(name: a.name + " " + b.name, tokens: [a, b])
            }
        }
        return t
    }()
}

#if DEBUG
extension SolveMistakeDetector {
    /// x whole-cube rotation as a state (follows R: U→F→D→B), for regrip debugging. This is the
    /// regrip that cleans an extra-M residual (tracked `R L'`) back to a pure slice.
    static var rotationY2: RegripCube { apply(rotYDelta, to: apply(rotYDelta, to: RegripCube())) }

    private static func cycleNotation(of c: RegripCube) -> String {
        cycleNotation(Regripped(cornerCycles: cornerCycles(c.cp, c.co),
                                edgeCycles: edgeCycles(c.ep, c.eo),
                                orbitCycles: centerCycles(c.centers),
                                cornersCleanable: false))
    }

    /// Debug dump of a tracked state in `(corners);(edges);(orbit)` notation, in the standard
    /// frame and after regripping by x, plus displacement counts and a full 24-regrip scan
    /// (which whole-cube rotations leave the corners solved, and what edge cycle each exposes).
    /// Call from lldb, e.g. `po SolveMistakeDetector.debugCycles(bluetooth.currentCubeState)`.
    static func debugCycles(_ s: CubeState) -> String {
        let std = RegripCube(cp: s.cp, co: s.co, ep: s.ep, eo: s.eo, centers: Array(0..<6))
        let movedC = (0..<8).filter { s.cp[$0] != $0 || s.co[$0] != 0 }.count
        let movedE = (0..<12).filter { s.ep[$0] != $0 || s.eo[$0] != 0 }.count
        func lens(_ cs: [(Int, Int)]) -> String { cs.map { "(\($0.0))" }.joined() }

        // Is the whole tracked state just a whole-cube rotation (pure reference-frame drift)?
        let frameDrift = rotations.contains { $0 != RegripCube() && $0 == std }
        // Do corners alone equal a rotation (corners solved-but-rotated, error confined to edges)?
        let cornerFrame = rotations.first { $0 != RegripCube() && $0.cp == std.cp && $0.co == std.co } != nil

        var cleaners: [String] = []
        for r in rotations where r != RegripCube() {
            let cand = multiply(std, r)
            if cand.cornersSolved {
                let ec = edgeCycles(cand.ep, cand.eo)
                let cls: String
                if cyclesEqual(ec, [(4, 0)]) { cls = "one edge 4-cycle → SLICE-class M/E/S (by structure)" }
                else if cyclesEqual(ec, [(2, 0), (2, 0)]) { cls = "two edge 2-cycles → SLICE-class M2/E2/S2" }
                else if cyclesEqual(ec, [(4, 0), (4, 0)]) { cls = "two edge 4-cycles → SLICE-class M+S" }
                else if cyclesEqual(ec, [(6, 0)]) { cls = "one edge 6-cycle → SLICE-class M+S2" }
                else { cls = "edges \(lens(ec)) → not slice-class" }
                cleaners.append("regrip orbit \(lens(centerCycles(r.centers))) → \(cls)")
            }
        }
        return """
        cube cycles (corners;edges;orbit)
          standard : \(cycleNotation(of: std))
          x  orbit : \(cycleNotation(of: multiply(std, rotationY2)))
          displaced: corners=\(movedC), edges=\(movedE)  (a ≤2-HTM slip moves ≤8 corners, ≤8 edges)
          frame    : \(frameDrift ? "WHOLE STATE is a rotation — pure frame drift, cube physically solved" : cornerFrame ? "CORNERS are a pure rotation — error is on edges only" : "not a pure rotation")
          cp=\(s.cp) co=\(s.co)
          ep=\(s.ep) eo=\(s.eo)
          corner-solving regrips: \(cleaners.isEmpty ? "none" : cleaners.joined(separator: "  |  "))
        """
    }
}
#endif
