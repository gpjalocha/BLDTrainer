import Foundation

// MARK: - Canonical raw-move key

/// Canonicalizes a sequence of executed outer-layer moves into the rawMovesFormat
/// join key used by the bundled blddb lookup tables (Tools/blddb/convert_blddb.py
/// generates them with the exact same reduction, so keys match byte-for-byte):
///   - same-face moves merge mod 4, including across a commuting opposite-face move
///     (L R L' -> R), and identity results drop out
///   - each maximal run of parallel (same-axis) moves is sorted alphabetically
///   - concatenated without spaces: "RUR'U'", "L2R'"
enum RawMoveKey {

    private static let axisOf: [Character: Int] = [
        "U": 0, "D": 0, "L": 1, "R": 1, "F": 2, "B": 2,
    ]

    struct Result {
        let key: String
        /// Indices into the input move list of moves that cancelled to identity —
        /// the "wrong move + its undo" pairs (e.g. the `R R'` inside
        /// `... U' R R' M ...`). Rendered in red by the analysis view.
        let correctionIndices: Set<Int>
        /// True when the execution likely contained a corrected mistake: cancelled
        /// moves, or three identical quarter turns in a row (U' U' U' — wanted U,
        /// did U', corrected the long way around). The triple case sets no
        /// `correctionIndices`: it can't be localized, and some blinders execute
        /// R3 deliberately in place of R'.
        let hadCorrections: Bool
        /// The reduced moves in EXECUTION order (before the parallel-run sort that
        /// produces `key`) — the setup-move conjugate detection needs the real
        /// first/last executed tokens, which the sorted key may reorder.
        let reduced: [(face: Character, amt: Int)]
    }

    private static func amount(of move: String) -> Int {
        move.hasSuffix("'") ? 3 : (move.hasSuffix("2") ? 2 : 1)
    }

    /// The reduced key still matches the clean alg after a corrected mistake, so
    /// without the correction reporting a fixed error would silently display as a
    /// perfect execution.
    static func canonical(_ moves: [String]) -> Result {
        var corrections = Set<Int>()
        var tripleRun = false
        if moves.count >= 3 {
            for i in 0...(moves.count - 3) where moves[i] == moves[i + 1] && moves[i] == moves[i + 2] {
                tripleRun = true
                break
            }
        }
        // Adjacent inverse pair (R R') — the greedy merge below can absorb one
        // without ever cancelling to zero (R R R' merges as R2+R' -> R), so scan
        // for it directly. No reduced alg ever expands to an adjacent inverse
        // pair: that would be a wasted move.
        if moves.count >= 2 {
            for i in 0...(moves.count - 2) {
                if moves[i].first == moves[i + 1].first,
                   (amount(of: moves[i]) + amount(of: moves[i + 1])) % 4 == 0 {
                    corrections.insert(i)
                    corrections.insert(i + 1)
                }
            }
        }

        var stack: [(face: Character, amt: Int, indices: [Int])] = []
        for (idx, m) in moves.enumerated() {
            guard let face = m.first, let axis = axisOf[face] else { continue }
            let amt = amount(of: m)
            var i = stack.count - 1
            var merged = false
            while i >= 0, axisOf[stack[i].face] == axis {
                if stack[i].face == face {
                    let sum = (stack[i].amt + amt) % 4
                    if sum == 0 {
                        corrections.formUnion(stack[i].indices)
                        corrections.insert(idx)
                        stack.remove(at: i)
                    } else {
                        stack[i].amt = sum
                        stack[i].indices.append(idx)
                    }
                    merged = true
                    break
                }
                i -= 1
            }
            if !merged { stack.append((face, amt, [idx])) }
        }

        let reduced = stack.map { (face: $0.face, amt: $0.amt) }
        let key = serializeKey(reduced)
        return Result(key: key, correctionIndices: corrections,
                      hadCorrections: tripleRun || !corrections.isEmpty,
                      reduced: reduced)
    }

    /// Sort each maximal run of parallel (same-axis) moves alphabetically and
    /// concatenate — the final canonicalization step shared by `canonical` and
    /// `remap` (and by AlgDatabase's setup-conjugate middle-key lookup).
    static func serializeKey(_ moves: [(face: Character, amt: Int)]) -> String {
        var sorted: [(face: Character, amt: Int)] = []
        var i = 0
        while i < moves.count {
            var j = i
            while j < moves.count, axisOf[moves[j].face] == axisOf[moves[i].face] { j += 1 }
            sorted.append(contentsOf: moves[i..<j].sorted { $0.face < $1.face })
            i = j
        }
        return sorted.map { String($0.face) + ($0.amt == 2 ? "2" : $0.amt == 3 ? "'" : "") }
            .joined()
    }

    // MARK: Whole-cube rotation orbit

    /// All 24 cube orientations, identity first. `map` is the face relabeling written moves
    /// pick up when the cube is held in that orientation (an alg executed after a regrip
    /// reports `map`-relabeled faces: written = map(reported)); `tokens` is a shortest
    /// rotation sequence (e.g. ["y'"], ["x2", "y"]) that performs that regrip. BFS over the
    /// 9 rotation tokens guarantees ≤2 tokens per orientation.
    static let rotationOrbit: [(map: [Character: Character], tokens: [String])] = {
        let x: [Character: Character] = ["F": "U", "U": "B", "B": "D", "D": "F", "R": "R", "L": "L"]
        let y: [Character: Character] = ["F": "L", "L": "B", "B": "R", "R": "F", "U": "U", "D": "D"]
        let z: [Character: Character] = ["U": "R", "R": "D", "D": "L", "L": "U", "F": "F", "B": "B"]
        let identity: [Character: Character] =
            ["U": "U", "D": "D", "L": "L", "R": "R", "F": "F", "B": "B"]
        // compose(a, b) = the relabeling of doing rotation a then rotation b (b ∘ a on faces).
        func compose(_ a: [Character: Character], _ b: [Character: Character]) -> [Character: Character] {
            a.mapValues { b[$0]! }
        }
        func signature(_ m: [Character: Character]) -> String { String("URFDLB".map { m[$0]! }) }
        let generators: [(token: String, map: [Character: Character])] = [
            ("x", x), ("y", y), ("z", z),
            ("x'", inverse(x)), ("y'", inverse(y)), ("z'", inverse(z)),
            ("x2", compose(x, x)), ("y2", compose(y, y)), ("z2", compose(z, z)),
        ]
        var seen = Set<String>()
        var order: [(map: [Character: Character], tokens: [String])] = []
        var frontier: [(map: [Character: Character], tokens: [String])] = [(identity, [])]
        while !frontier.isEmpty {
            let (m, tokens) = frontier.removeFirst()
            guard seen.insert(signature(m)).inserted else { continue }
            order.append((m, tokens))
            for g in generators { frontier.append((compose(m, g.map), tokens + [g.token])) }
        }
        return order
    }()

    /// Face relabelings of all 24 cube orientations, identity first (see `rotationOrbit`).
    static var rotationMaps: [[Character: Character]] { rotationOrbit.map(\.map) }

    static func inverse(_ map: [Character: Character]) -> [Character: Character] {
        var inv: [Character: Character] = [:]
        for (k, v) in map { inv[v] = k }
        return inv
    }

    /// Relabel a canonical key's faces through a rotation map and re-sort the
    /// parallel runs (amounts are unchanged — rotations preserve handedness).
    static func remap(_ key: String, with map: [Character: Character]) -> String {
        var moves: [(face: Character, amt: Int)] = []
        var i = key.startIndex
        while i < key.endIndex {
            guard let face = map[key[i]] else { return key }  // malformed — give up
            i = key.index(after: i)
            var amt = 1
            if i < key.endIndex, key[i] == "2" { amt = 2; i = key.index(after: i) }
            else if i < key.endIndex, key[i] == "'" { amt = 3; i = key.index(after: i) }
            moves.append((face, amt))
        }
        return serializeKey(moves)
    }
}

// MARK: - Re-inserting a corrected mistake into a matched alg

/// When a reconstruction row matches a blddb alg *after* a corrected mistake was
/// reduced away (an `R R'` the user took back mid-alg), the recognized alg is what
/// should be shown — but with those cancelled moves put back at the point they were
/// executed, so the row still reflects what the hands did. Because the alg's own
/// slice moves drift the frame, a move recorded as `F` after an `E` is written `R`
/// in the alg's notation; the extras are relabeled through that accumulated drift.
///
/// Expansion semantics are byte-identical to `Tools/blddb/convert_blddb.py` (same
/// EXPANSION table, same rotation perms) — the alg's outer expansion is exactly the
/// executed stream minus the corrections, so counting real (non-correction) moves
/// locates the seam.
///
/// The rendered pieces are VERIFIED to expand back to the executed stream move for
/// move (`reproduces`), and nil is returned when they can't be: this line is also what
/// the 3D player replays (`ReconstructionSchedule.buildNative` only accepts native
/// tokens that reproduce the row's raw transition), so a line one move off silently
/// dropped the whole row back to raw outer moves — a slice the user turned then
/// replayed as its two wire components (`S` as `F' B`).
enum AlgCorrectionInsert {
    /// base -> (outer components (face, direction multiplier), optional whole-cube rotation).
    private static let expansion: [Character: (faces: [(Character, Int)], rot: (Character, Int)?)] = [
        "U": ([("U", 1)], nil), "D": ([("D", 1)], nil), "L": ([("L", 1)], nil),
        "R": ([("R", 1)], nil), "F": ([("F", 1)], nil), "B": ([("B", 1)], nil),
        "M": ([("L", -1), ("R", 1)], ("x", -1)),
        "E": ([("U", 1), ("D", -1)], ("y", -1)),
        "S": ([("F", -1), ("B", 1)], ("z", 1)),
        "r": ([("L", 1)], ("x", 1)), "l": ([("R", 1)], ("x", -1)),
        "u": ([("D", 1)], ("y", 1)), "d": ([("U", 1)], ("y", -1)),
        "f": ([("B", 1)], ("z", 1)), "b": ([("F", 1)], ("z", -1)),
        "x": ([], ("x", 1)), "y": ([], ("y", 1)), "z": ([], ("z", 1)),
    ]

    /// One clockwise quarter of each rotation, as source-face -> destination-face.
    private static let rotPerm: [Character: [Character: Character]] = [
        "x": ["F": "U", "U": "B", "B": "D", "D": "F", "R": "R", "L": "L"],
        "y": ["F": "L", "L": "B", "B": "R", "R": "F", "U": "U", "D": "D"],
        "z": ["U": "R", "R": "D", "D": "L", "L": "U", "F": "F", "B": "B"],
    ]

    private static let identityOrient: [Character: Character] =
        ["U": "U", "D": "D", "L": "L", "R": "R", "F": "F", "B": "B"]

    /// Update the written-face -> actual-face map after `quarters` of a whole-cube rotation.
    private static func rotated(_ orient: [Character: Character], axis: Character, quarters: Int) -> [Character: Character] {
        guard let perm = rotPerm[axis] else { return orient }
        var out = orient
        var inv: [Character: Character] = [:]
        for (src, dst) in perm { inv[dst] = src }
        for _ in 0..<(((quarters % 4) + 4) % 4) {
            var next = out
            for w in out.keys { next[w] = out[inv[w]!]! }
            out = next
        }
        return out
    }

    private static func amount(of move: String) -> Int {
        move.hasSuffix("'") ? 3 : (move.hasSuffix("2") ? 2 : 1)
    }

    /// A rendered token of the corrected line and whether it is one of the re-inserted
    /// (red) correction moves.
    struct Piece: Equatable { let token: String; let isCorrection: Bool }

    /// A token list expanded into the outer QUARTER turns the hardware reports, with the
    /// per-token bookkeeping the placement needs: `cumulative[i]` = quarters emitted
    /// through token i, `orientAfter[i]` = the written->actual orientation in force after
    /// it. Half turns count as the TWO events they are on the wire (`R2` -> `R R`) — the
    /// old one-per-face count put every run after a half turn one token too early.
    private static func expand(_ tokens: [String])
        -> (moves: [String], cumulative: [Int], orientAfter: [[Character: Character]])? {
        var orient = identityOrient
        var moves: [String] = []
        var cumulative: [Int] = []
        var orientAfter: [[Character: Character]] = []
        for tok in tokens {
            guard let base = tok.first, let exp = expansion[base] else { return nil }
            let amt = amount(of: tok)
            for (face, mult) in exp.faces {
                let q = ((mult * amt) % 4 + 4) % 4
                guard q != 0 else { continue }
                let actual = orient[face] ?? face
                if q == 3 { moves.append(String(actual) + "'") }
                else { for _ in 0..<q { moves.append(String(actual)) } }
            }
            if let (axis, mult) = exp.rot { orient = rotated(orient, axis: axis, quarters: mult * amt) }
            cumulative.append(moves.count)
            orientAfter.append(orient)
        }
        return (moves, cumulative, orientAfter)
    }

    /// The outer quarter turns the cube would report for a written alg (slices, wides and
    /// rotations allowed). nil on a token this notation doesn't have.
    static func outerMoves(of tokens: [String]) -> [String]? { expand(tokens)?.moves }

    /// `displayTokens` (a matched alg's shown tokens, slices/wides allowed) with the
    /// cancelled moves of `rawMoves` re-inserted at the point they were executed,
    /// relabeled through the drift orientation there. Returns nil when the line can't be
    /// built so that it reproduces the executed stream exactly — the caller then falls
    /// back to rendering the raw executed moves.
    ///
    /// `correctionIndices` is only a HINT of where the extras are — it over-reports
    /// whenever a taken-back move sits next to an identical alg move, because canonical's
    /// adjacent-inverse scan flags overlapping pairs (`R' | R' R R'` — an `R2` turned as
    /// two `R'` with a wobble in it — comes back as three flagged indices where only two
    /// moves are extra). Re-inserting all of them made the line, and the 3D player's
    /// replay of it, one move richer than the hands were. So the count is taken from the
    /// alg itself (executed − expansion) and candidate blame sets are tried in turn until
    /// one reproduces the executed stream.
    static func insert(displayTokens: [String], rawMoves: [String],
                       correctionIndices: Set<Int>) -> [Piece]? {
        guard !correctionIndices.isEmpty, let alg = expand(displayTokens) else { return nil }
        let extraCount = rawMoves.count - alg.moves.count
        guard extraCount > 0 else { return nil }

        for extras in extraCandidates(reported: correctionIndices, count: extraCount,
                                      alg: alg.moves, executed: rawMoves) {
            if let pieces = place(extras: extras, displayTokens: displayTokens,
                                  rawMoves: rawMoves, alg: alg),
               reproduces(pieces, rawMoves) {
                return pieces
            }
        }
        return nil
    }

    /// Blame sets to try, best-reading first: the reported indices when their count already
    /// matches, then — since the over-report only ever pads a run at its ends — every
    /// contiguous sub-window of the reported runs summing to `count`, and finally a plain
    /// left-to-right alignment of the alg's expansion against the executed stream.
    ///
    /// Sub-windows are needed rather than one clever rule because the executed stream is
    /// not a literal expansion of the alg: a half turn can be turned either way (`R2` as
    /// `R R` or `R' R'`) and a slice's two outer components arrive in either order, so
    /// which of the same-face moves is "the alg's" is genuinely ambiguous. Every valid
    /// reading reaches the same state, so the first that verifies is as good as any.
    private static func extraCandidates(reported: Set<Int>, count: Int,
                                        alg: [String], executed: [String]) -> [[Int]] {
        let sorted = reported.sorted().filter { $0 >= 0 && $0 < executed.count }
        var out: [[Int]] = []
        if sorted.count == count { out.append(sorted) }

        // Maximal contiguous runs of reported indices; the true extras are a contiguous
        // window inside each (a mistake and its undo are consecutive events).
        var runs: [[Int]] = []
        for i in sorted {
            if var last = runs.last, last.last! + 1 == i { last.append(i); runs[runs.count - 1] = last }
            else { runs.append([i]) }
        }
        if sorted.count > count, runs.count <= 4 {
            var windows: [[Int]] = [[]]
            for run in runs {
                var next: [[Int]] = []
                for prefix in windows {
                    for len in 0...run.count where prefix.count + len <= count {
                        // Latest window first: the reading where the alg's own move comes
                        // before the taken-back pair, rather than after it.
                        for start in (0...(run.count - len)).reversed() where len > 0 || start == 0 {
                            next.append(prefix + Array(run[start..<(start + len)]))
                        }
                    }
                }
                windows = next
                if windows.count > 256 { windows = Array(windows.prefix(256)) }
            }
            out += windows.filter { $0.count == count && $0 != sorted }
        }

        if let aligned = extrasByAlignment(alg: alg, executed: executed) { out.append(aligned) }
        return out
    }

    /// The executed moves the alg's own expansion doesn't account for, by walking both
    /// streams left to right: anything the expansion doesn't claim in order is an extra.
    /// nil when the expansion isn't contained in the executed stream at all (not a
    /// corrected execution of this alg — the caller falls back to raw).
    private static func extrasByAlignment(alg: [String], executed: [String]) -> [Int]? {
        var extras: [Int] = []
        var j = 0
        for (i, move) in executed.enumerated() {
            if j < alg.count, alg[j] == move { j += 1 } else { extras.append(i) }
        }
        return j == alg.count ? extras : nil
    }

    /// Build the rendered line: each contiguous run of extras goes after the display token
    /// whose expansion covers the last real move before it, relabeled from the hardware
    /// frame into the notation frame in force there.
    private static func place(extras: [Int], displayTokens: [String], rawMoves: [String],
                              alg: (moves: [String], cumulative: [Int],
                                    orientAfter: [[Character: Character]])) -> [Piece]? {
        let extraSet = Set(extras)
        var runs: [(start: Int, moves: [String])] = []
        var i = 0
        while i < extras.count {
            var j = i
            while j + 1 < extras.count && extras[j + 1] == extras[j] + 1 { j += 1 }
            let idxs = Array(extras[i...j])
            guard idxs.allSatisfy({ $0 < rawMoves.count }) else { return nil }
            runs.append((idxs[0], idxs.map { rawMoves[$0] }))
            i = j + 1
        }

        var insertions: [Int: [String]] = [:]  // display position -> relabeled tokens
        for run in runs {
            let n = (0..<run.start).filter { !extraSet.contains($0) }.count
            var pos = 0
            var orientHere = identityOrient
            if n > 0 {
                if let t = alg.cumulative.firstIndex(where: { $0 >= n }) {
                    pos = t + 1
                    orientHere = alg.orientAfter[t]
                } else {
                    pos = displayTokens.count
                    orientHere = alg.orientAfter.last ?? identityOrient
                }
            }
            let inv = RawMoveKey.inverse(orientHere)  // actual-face -> written-face
            let relabeled: [String] = run.moves.map { m in
                guard let f = m.first, let w = inv[f] else { return m }
                return String(w) + m.dropFirst()
            }
            insertions[pos, default: []].append(contentsOf: relabeled)
        }

        var pieces: [Piece] = []
        for pos in 0...displayTokens.count {
            for t in insertions[pos] ?? [] { pieces.append(Piece(token: t, isCorrection: true)) }
            if pos < displayTokens.count { pieces.append(Piece(token: displayTokens[pos], isCorrection: false)) }
        }
        return pieces
    }

    /// Does the rendered line turn what the cube reported? This is the invariant every
    /// consumer relies on — the solution card claims these are the moves the hands made,
    /// and the 3D player only replays a row's native tokens when they reproduce its raw
    /// transition. Exact move-for-move agreement is the normal case; the state fallback
    /// covers a run of extras the cube reported INSIDE one display token (a mistake
    /// between the two quarters of a half turn), which can only be drawn next to that
    /// token — the same harmless approximation as before, and still a replay that solves.
    private static func reproduces(_ pieces: [Piece], _ rawMoves: [String]) -> Bool {
        guard let expanded = expand(pieces.map(\.token))?.moves else { return false }
        if expanded == rawMoves { return true }
        let solved = CubeRenderModel.solved()
        return CubeRenderModel.apply(solved, sequence: expanded)
            == CubeRenderModel.apply(solved, sequence: rawMoves)
    }
}

// MARK: - Bundled blddb lookup

/// One table per blddb source file, so the analyzer's classification picks the
/// matching table first and the rest serve as fallback. Raw string values are the
/// case type keys in blddb_algs.json.
enum AlgDBTable: String, CaseIterable {
    case corner, edge, flips, ltct, parity, twists
}

struct AlgDBMatch {
    /// Human-readable alg for the row: the resolved db alg (the user's main alg for the
    /// case when one is set and shares this key, else the first published one), wrapped
    /// in regrip rotations on a rotation-orbit hit, or in its setup/undo moves on a
    /// conjugate hit.
    let displayAlg: String
    let table: AlgDBTable
    let rawKey: String
    /// The executed moves contained a corrected mistake (see RawMoveKey.canonical) —
    /// the match is against the *reduced* moves, so surface the raw ones too.
    let hadCorrections: Bool
    /// The cancelled mistake+undo moves, as indices into the executed move list.
    let correctionIndices: Set<Int>
    /// EVERY published alg with this key, unwrapped and in db order — the same executed
    /// outer moves can be the written form of several algs (e.g. "d2 M U' M' d2 M U M'"
    /// vs "U2 M' U' M U2 M U M'"), and only the user knows which one they perform.
    /// Empty for conjugate (setup) hits, which never drive the ambiguity UI.
    let alternatives: [String]
    /// `AlgDatabase.stateKey` of the case this key solves — the identity `UserAlgStore`
    /// keys main algs by. Nil for conjugate hits.
    let caseKey: String?
    /// True when `displayAlg` was resolved through one of the user's own algs for the case
    /// (the main alg, a single matching alternative, or an explicit per-row pick) rather
    /// than falling back to the first published alg.
    let usedMainAlg: Bool
    /// The user's algs (main first, then alternatives) that share this key — i.e. the ones
    /// the executed moves could equally well have been. Two or more means the user performs
    /// several written forms with identical outer moves, so only they know which one it was:
    /// the reconstruction offers the picker even though a main alg exists.
    let userAlgsInKey: [String]
    /// True when the match is a setup-conjugate reading (S A S') rather than the key
    /// itself: `displayAlg` then contains the executed setup and undo moves around the
    /// published alg.
    let isConjugate: Bool
}

/// Loads BLDTrainer/Resources/blddb_algs.json ({ type: { rawMovesFormat: [algs] } },
/// ~24k keys) once, lazily and thread-safely. `warmUp()` is fired from
/// ContentView's launch task alongside CubeSolver.warmUp() so the first analysis
/// page never pays the parse on the main thread.
final class AlgDatabase {
    static let shared = AlgDatabase()

    private let lock = NSLock()
    private var tables: [AlgDBTable: [String: [String]]]?
    /// Case-state key -> every db alg producing that state (see `algs(solving:preferred:)`).
    private var stateIndex: [String: [CaseAlg]]?

    static func warmUp() { _ = shared.loadedTables() }

    /// One loaded table, rawKey -> published algs. Exposed for tests that need a real key
    /// (e.g. one carrying several written forms) rather than a hardcoded one.
    func table(_ table: AlgDBTable) -> [String: [String]]? { loadedTables()[table] }

    private func loadedTables() -> [AlgDBTable: [String: [String]]] {
        lock.lock()
        defer { lock.unlock() }
        return tablesAssumingLocked()
    }

    /// NSLock is non-recursive — callers must hold `lock`.
    private func tablesAssumingLocked() -> [AlgDBTable: [String: [String]]] {
        if let tables { return tables }
        var result: [AlgDBTable: [String: [String]]] = [:]
        if let url = Bundle.main.url(forResource: "blddb_algs", withExtension: "json"),
           let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([String: [String: [String]]].self, from: data) {
            for (key, table) in decoded {
                if let t = AlgDBTable(rawValue: key) { result[t] = table }
            }
        }
        // Merge the user's persisted custom algs so they behave exactly like published ones
        // across relaunches (see UserCustomAlgStore). Matching only ever uses the rawKey.
        for entry in UserCustomAlgStore.shared.all() {
            guard let table = AlgDBTable(rawValue: entry.table) else { continue }
            var list = result[table]?[entry.rawKey] ?? []
            if !list.contains(entry.display) {
                list.append(entry.display)
                result[table, default: [:]][entry.rawKey] = list
            }
        }
        tables = result
        return result
    }

    /// Inject a user's custom alg into the live in-memory tables (and the state index if it's
    /// already built) so every lookup path surfaces it like a published alg. Idempotent —
    /// safe even when the entry was already merged at load. Called by `UserCustomAlgStore.add`.
    func injectCustom(_ entry: CustomAlgEntry) {
        guard let table = AlgDBTable(rawValue: entry.table) else { return }
        lock.lock()
        defer { lock.unlock() }
        _ = tablesAssumingLocked()   // ensure built (also merges persisted entries)
        if !(tables?[table]?[entry.rawKey]?.contains(entry.display) ?? false) {
            tables?[table, default: [:]][entry.rawKey, default: []].append(entry.display)
        }
        if stateIndex != nil {
            let ca = CaseAlg(display: entry.display, table: table)
            if stateIndex?[entry.stateKey]?.contains(ca) != true {
                stateIndex?[entry.stateKey, default: []].append(ca)
            }
        }
    }

    /// Undo `injectCustom` for an entry that was replaced or discarded.
    func removeCustom(_ entry: CustomAlgEntry) {
        guard let table = AlgDBTable(rawValue: entry.table) else { return }
        lock.lock()
        defer { lock.unlock() }
        if var algs = tables?[table]?[entry.rawKey] {
            algs.removeAll { $0 == entry.display }
            tables?[table]?[entry.rawKey] = algs.isEmpty ? nil : algs
        }
        if var algs = stateIndex?[entry.stateKey] {
            algs.removeAll { $0 == CaseAlg(display: entry.display, table: table) }
            stateIndex?[entry.stateKey] = algs.isEmpty ? nil : algs
        }
    }

    /// The table a training type's cases live in on blddb (the fallback search covers the
    /// rest anyway — this just orders the lookup).
    static func preferredTable(forTraining pieceType: PieceType) -> AlgDBTable {
        switch pieceType {
        case .corner:                      return .corner
        case .edge:                        return .edge
        // blddb files T2C in its LTCT table (126 of that table's 378 cases).
        case .ltct, .t2c:                  return .ltct
        case .parity:                      return .parity
        case .corner3Twist, .corner2Twist: return .twists
        case .edgeTwist:                   return .flips
        }
    }

    /// The table where an alg of this analyzed type lives on blddb; nil = no
    /// expectation (search all).
    static func preferredTable(for type: AlgType) -> AlgDBTable? {
        switch type {
        case .edgeCycle, .edgeCycleNoBuffer: return .edge
        case .cornerCycle, .cornerCycleNoBuffer: return .corner
        case .edgeTwist: return .flips
        case .cornerTwist, .corner3Twist: return .twists
        case .parity: return .parity
        case .ltct, .t2c: return .ltct
        // No published table; the fallback search still covers a custom alg for one.
        case .edge2e2e: return .edge
        case .corner2c2c: return .corner
        case .mistake: return nil
        }
    }

    /// O(1) join: canonicalize the executed moves and look the key up, preferred
    /// table first, then the others (cross-type keys are unique — verified at
    /// generation time — so the fallback can't return a wrong-type alg).
    /// If nothing matches as executed, check the alg's rotation orbit: the same
    /// alg performed with the cube regripped reports relabeled faces. On an orbit
    /// hit the db alg is shown wrapped in the regrip rotation and its undo
    /// (e.g. "x' <alg> x") — the user almost always just regripped and executed
    /// the alg as published, so the conjugate is what they actually did (and as a
    /// move sequence it is exactly the executed fixed-frame moves).
    /// If the orbit misses too, try the setup-conjugate reading: strip 1–3 setup
    /// moves (`S A S'` — the executed stream starts with moves the tail undoes in
    /// reverse) and look the middle up the same way, shown as "<setup> <alg> <undo>".
    /// Last, the cyclic-shift reading (`cyclicConjugateMatch`): the alg started from a
    /// different point in its cycle, whose undo was never executed.
    ///
    /// A key can carry several published algs (identical executed moves, different
    /// written forms); the display resolves through `preferred` (an explicit per-row
    /// pick the user made on this solve) when given, else the user's main alg for the
    /// case, else its single matching alternative, else the first published alg, and
    /// `alternatives` carries the whole list for the ambiguity UI.
    func match(for alg: AnalyzedAlg, preferring preferred: String? = nil) -> AlgDBMatch? {
        let canonical = RawMoveKey.canonical(alg.moves)
        guard !canonical.key.isEmpty else { return nil }
        let all = loadedTables()
        var order = AlgDBTable.allCases
        if let preferred = Self.preferredTable(for: alg.type),
           let idx = order.firstIndex(of: preferred) {
            order.remove(at: idx)
            order.insert(preferred, at: 0)
        }
        if let hit = orbitLookup(canonical.key, tables: all, order: order) {
            let caseKey = Self.caseKey(forRawKey: hit.key)
            let resolution = Self.resolveDisplay(hit.algs, caseKey: caseKey, preferred: preferred)
            let shown = hit.tokens.isEmpty ? resolution.display
                                           : Self.regripDisplay(resolution.display,
                                                                tokens: hit.tokens)
            return AlgDBMatch(displayAlg: shown, table: hit.table, rawKey: hit.key,
                              hadCorrections: canonical.hadCorrections,
                              correctionIndices: canonical.correctionIndices,
                              alternatives: hit.algs, caseKey: caseKey,
                              usedMainAlg: resolution.usedUserAlg,
                              userAlgsInKey: resolution.userAlgs, isConjugate: false)
        }
        if let hit = conjugateMatch(canonical, tables: all, order: order) { return hit }
        return cyclicConjugateMatch(canonical, tables: all, order: order)
    }

    /// The key looked up across the whole-cube rotation orbit (identity first) and the
    /// given table order. Returns the matched (possibly relabeled) key, its algs, and
    /// the regrip tokens (empty on the identity orbit).
    private func orbitLookup(_ canonicalKey: String,
                             tables: [AlgDBTable: [String: [String]]],
                             order: [AlgDBTable])
        -> (key: String, algs: [String], table: AlgDBTable, tokens: [String])? {
        for (map, tokens) in RawMoveKey.rotationOrbit {
            let key = RawMoveKey.remap(canonicalKey, with: map)
            for table in order {
                if let algs = tables[table]?[key], !algs.isEmpty {
                    return (key, algs, table, tokens)
                }
            }
        }
        return nil
    }

    /// Setup-conjugate fallback: for setup lengths 1…3, when the reduced executed
    /// stream starts with moves its tail undoes in reverse order (s1 s2 … A … s2⁻¹ s1⁻¹),
    /// look the middle up. Two passes: every setup depth with a plain (identity-frame)
    /// middle first, then every depth again allowing the middle's rotation orbit — a
    /// deeper plain setup ("U B <alg> B' U'") reads better than a shallower one whose
    /// middle only matches regripped. Within a pass, shortest setup first. Display shows
    /// the executed setup/undo tokens verbatim around the published alg.
    ///
    /// Known limitation: a setup move that same-face-merges into the alg's own first or
    /// last move disappears from the reduced stream, so such wraps aren't detected.
    private func conjugateMatch(_ canonical: RawMoveKey.Result,
                                tables: [AlgDBTable: [String: [String]]],
                                order: [AlgDBTable]) -> AlgDBMatch? {
        let reduced = canonical.reduced
        for allowOrbit in [false, true] {
            for k in 1...3 where reduced.count >= 2 * k + 1 {
                var isSetup = true
                for i in 0..<k {
                    let s = reduced[i], u = reduced[reduced.count - 1 - i]
                    if s.face != u.face || (s.amt + u.amt) % 4 != 0 {
                        isSetup = false
                        break
                    }
                }
                guard isSetup else { continue }
                let middle = Array(reduced[k..<(reduced.count - k)])
                let middleKey = RawMoveKey.serializeKey(middle)
                guard !middleKey.isEmpty else { continue }
                let hit: (key: String, algs: [String], table: AlgDBTable, tokens: [String])?
                if allowOrbit {
                    hit = orbitLookup(middleKey, tables: tables, order: order)
                } else if let direct = Self.tableLookup(middleKey, tables: tables, order: order) {
                    hit = (middleKey, direct.algs, direct.table, [])
                } else {
                    hit = nil
                }
                guard let hit else { continue }
                let caseKey = Self.caseKey(forRawKey: hit.key)
                let resolved = Self.resolveDisplay(hit.algs, caseKey: caseKey).display
                let core = hit.tokens.isEmpty ? resolved
                                              : Self.regripDisplay(resolved, tokens: hit.tokens)
                let setup = reduced[0..<k].map(Self.moveToken)
                let undo = reduced.suffix(k).map(Self.moveToken)
                return AlgDBMatch(displayAlg: (setup + [core] + undo).joined(separator: " "),
                                  table: hit.table, rawKey: hit.key,
                                  hadCorrections: canonical.hadCorrections,
                                  correctionIndices: canonical.correctionIndices,
                                  alternatives: [], caseKey: nil,
                                  usedMainAlg: false, userAlgsInKey: [], isConjugate: true)
            }
        }
        return nil
    }

    /// Longest wrapper a cyclic-shift reading may add on each side of the alg.
    private static let maxCyclicWrap = 4

    /// Cyclic-shift conjugate fallback — the same alg started from a different point in its
    /// cycle. A commutator executed as `B A' B' A` when the published form is `A B A' B'`, or
    /// an alg whose setup move merged into a neighbour so the literal `S … S⁻¹` shape
    /// `conjugateMatch` looks for never appears in the stream.
    ///
    /// Split the executed stream as `P·Q`: the rotated sequence `Q·P` equals `P⁻¹·(P·Q)·P`,
    /// so when THAT is published the execution reads as `P <alg> P⁻¹`, which expands
    /// move-for-move back to what the hands turned (`P Q P P⁻¹ = P Q`) — like the
    /// rotation-orbit conjugate, it can restate the moves but never mislabel them. The same
    /// shift is equally writable around the suffix (`Y⁻¹ <alg> Y` with `Y = Q`, since
    /// `Y⁻¹·(Y·P)·Y = P·Y`), so both of the user's readings come out of one loop and the
    /// shorter wrapper is the one displayed.
    ///
    /// Wrappers are capped at `maxCyclicWrap` tokens per side and tried shortest first: every
    /// shift is a valid reading, so without a cap a long stream would always find one, and
    /// "8 setup moves around a 3-move alg" reads worse than "not recognized". Plain hits
    /// before regripped ones, same as `conjugateMatch`.
    private func cyclicConjugateMatch(_ canonical: RawMoveKey.Result,
                                      tables: [AlgDBTable: [String: [String]]],
                                      order: [AlgDBTable]) -> AlgDBMatch? {
        let reduced = canonical.reduced
        let n = reduced.count
        guard n >= 2 else { return nil }
        // Shortest wrapper first; the shift itself breaks ties so the reading is
        // deterministic (`sorted(by:)` is not stable).
        let shifts = (1..<n)
            .filter { min($0, n - $0) <= Self.maxCyclicWrap }
            .sorted { (min($0, n - $0), $0) < (min($1, n - $1), $1) }
        for allowOrbit in [false, true] {
            for k in shifts {
                let rotatedMoves = (reduced[k...] + reduced[..<k]).map(Self.moveToken)
                let rotated = RawMoveKey.canonical(rotatedMoves)
                // The unshifted key already missed above — a shift back onto it can't hit.
                guard !rotated.key.isEmpty, rotated.key != canonical.key else { continue }
                let hit: (key: String, algs: [String], table: AlgDBTable, tokens: [String])?
                if allowOrbit {
                    hit = orbitLookup(rotated.key, tables: tables, order: order)
                } else if let direct = Self.tableLookup(rotated.key, tables: tables, order: order) {
                    hit = (rotated.key, direct.algs, direct.table, [])
                } else {
                    hit = nil
                }
                guard let hit else { continue }
                let resolved = Self.resolveDisplay(hit.algs,
                                                   caseKey: Self.caseKey(forRawKey: hit.key)).display
                let core = hit.tokens.isEmpty ? resolved
                                              : Self.regripDisplay(resolved, tokens: hit.tokens)
                // Wrap in the prefix P, or in the suffix's inverse — whichever is shorter.
                let setup: [String], undo: [String]
                if k <= n - k {
                    setup = reduced[..<k].map(Self.moveToken)
                    undo = reduced[..<k].reversed().map(Self.invertedToken)
                } else {
                    setup = reduced[k...].reversed().map(Self.invertedToken)
                    undo = reduced[k...].map(Self.moveToken)
                }
                return AlgDBMatch(displayAlg: (setup + [core] + undo).joined(separator: " "),
                                  table: hit.table, rawKey: hit.key,
                                  hadCorrections: canonical.hadCorrections,
                                  correctionIndices: canonical.correctionIndices,
                                  alternatives: [], caseKey: nil,
                                  usedMainAlg: false, userAlgsInKey: [], isConjugate: true)
            }
        }
        return nil
    }

    private static func tableLookup(_ key: String,
                                    tables: [AlgDBTable: [String: [String]]],
                                    order: [AlgDBTable]) -> (algs: [String], table: AlgDBTable)? {
        for table in order {
            if let algs = tables[table]?[key], !algs.isEmpty { return (algs, table) }
        }
        return nil
    }

    private static func moveToken(_ m: (face: Character, amt: Int)) -> String {
        String(m.face) + (m.amt == 2 ? "2" : m.amt == 3 ? "'" : "")
    }

    private static func invertedToken(_ m: (face: Character, amt: Int)) -> String {
        moveToken((face: m.face, amt: (4 - m.amt) % 4))
    }

    /// Pick the display alg for a key's list, and report which of the user's own algs
    /// (main first, then alternatives) share the key.
    ///
    /// Order: an explicit `preferred` pick (the alg the user said they executed on this
    /// row) wins, then the case's main alg, then a single matching alternative — several
    /// matching alternatives with no main are genuinely ambiguous, so the first published
    /// alg is shown and the caller offers the picker. Falls back to the first published alg.
    private static func resolveDisplay(_ algs: [String], caseKey: String?,
                                       preferred: String? = nil)
        -> (display: String, usedUserAlg: Bool, userAlgs: [String]) {
        guard let caseKey else { return (algs.first ?? "", false, []) }
        let store = UserAlgStore.shared
        let mine = store.allAlgs(forCase: caseKey).filter(algs.contains)
        if let preferred, algs.contains(preferred) {
            return (preferred, true, mine)
        }
        if let main = store.mainAlg(forCase: caseKey), algs.contains(main) {
            return (main, true, mine)
        }
        if mine.count == 1, let only = mine.first {
            return (only, true, mine)
        }
        return (algs.first ?? "", false, mine)
    }

    /// The case-state key a rawKey's moves produce from solved — a handful of
    /// `applyMoveString` calls, cheap enough to run per match.
    static func caseKey(forRawKey rawKey: String) -> String {
        var state = CubeState()
        for move in moves(fromRawKey: rawKey) { state.applyMoveString(move) }
        return stateKey(state)
    }

    // MARK: Auto-learn

    /// What an execution turned out to be.
    private enum ExecutionReading {
        /// Published with exactly these moves — every written form that shares them.
        case published([String])
        /// Not published for this case. `guess` is the notation to file it under until the user
        /// says how they turned it.
        case new(guess: String)
    }

    /// Longest execution (in reduced outer turns) worth recording as ONE new alg. The longest
    /// real one in ~7000 recorded solves is a 32-turn corner twist; beyond that a block is two
    /// algs back to back or a fumble that happened to end on the case.
    private static let maxNewAlgTurns = 32

    private func read(_ canonical: RawMoveKey.Result,
                      tables: [AlgDBTable: [String: [String]]],
                      order: [AlgDBTable]) -> ExecutionReading {
        if let published = Self.tableLookup(canonical.key, tables: tables, order: order) {
            return .published(published.algs)
        }
        // `match`'s other readings (regripped, inside setup moves, started mid-cycle) say the
        // moves RESEMBLE a published alg, not that the db has this one for this case. Taking
        // them as known filed a genuinely new "R' D R2 U' R' D R U R' D' R' D' R" as
        // "x2 R' U R2 … x2", announced it as learned, and hid it — no list of the case's algs
        // contains that text. So all of them count as new; the reading only helps guess the
        // notation, and a user who really did regrip says so when they spell it out.
        let similar: String?
        if let hit = orbitLookup(canonical.key, tables: tables, order: order), let alg = hit.algs.first {
            similar = Self.regripDisplay(alg, tokens: hit.tokens)
        } else {
            similar = (conjugateMatch(canonical, tables: tables, order: order)
                ?? cyclicConjugateMatch(canonical, tables: tables, order: order))?.displayAlg
        }
        return .new(guess: Self.guessedSpelling(canonical, similarTo: similar))
    }

    /// Notation for a new alg before the user has spelled it out: the outer moves as the cube
    /// saw them — unless the moves read as a published alg with slices or wides in it, whose
    /// notation is far likelier to be what the hands did than `R' L` for every `M`.
    private static func guessedSpelling(_ canonical: RawMoveKey.Result,
                                        similarTo reading: String?) -> String {
        let outer = canonical.reduced.map(moveToken).joined(separator: " ")
        guard let reading else { return outer }
        let tokens = mergeRepeats(reading.split(separator: " ").map(String.init))
        guard tokens.contains(where: { "MESudrlfb".contains($0.first!) }),
              let moves = AlgCorrectionInsert.outerMoves(of: tokens),
              RawMoveKey.canonical(moves).key == canonical.key else { return outer }
        return tokens.joined(separator: " ")
    }

    /// "… R R' U U" → "… U2": neighbouring turns of the same layer, which wrapping an alg in its
    /// setup moves leaves behind at both ends.
    private static func mergeRepeats(_ tokens: [String]) -> [String] {
        func amount(_ t: String) -> Int { t.hasSuffix("'") ? 3 : t.hasSuffix("2") ? 2 : 1 }
        var out: [String] = []
        for token in tokens {
            guard let last = out.last, last.first == token.first else { out.append(token); continue }
            out.removeLast()
            let sum = (amount(last) + amount(token)) % 4
            if sum != 0 { out.append(moveToken((face: token.first!, amt: sum))) }
        }
        return out
    }

    /// `RawMoveKey` of a written alg — what an execution of it looks like to the cube.
    static func rawKey(ofAlg alg: String) -> String? {
        AlgCorrectionInsert.outerMoves(of: alg.split(separator: " ").map(String.init))
            .map { RawMoveKey.canonical($0).key }
    }

    /// Every table, the given one first.
    private static func tableOrder(preferring preferred: AlgDBTable?) -> [AlgDBTable] {
        guard let preferred else { return AlgDBTable.allCases }
        return [preferred] + AlgDBTable.allCases.filter { $0 != preferred }
    }

    /// Auto-learn the user's algs from a finished clean solve. Each recognized row is an alg the
    /// user evidently performs for that case — main when it has none, otherwise an alternative:
    /// - exactly one published alg has those moves ⇒ that one;
    /// - several do ⇒ left alone: only the user knows which written form they did, and the
    ///   reconstruction's picker asks;
    /// - none does ⇒ recorded as a new alg (`UserCustomAlgStore.recordUnspelled`), which the
    ///   reconstruction row and the case's alg sheet then ask the user to spell out.
    /// Called from the solve-analysis background task.
    func registerAlgUsage(from analysis: [AnalyzedAlg]) {
        let all = loadedTables()
        for alg in analysis {
            if case .mistake = alg.type { continue }
            let canonical = RawMoveKey.canonical(alg.moves)
            // A row with a corrected mistake reduces to the alg's key, but the extra moves
            // mean the execution wasn't clean — don't learn an alg from it.
            guard !canonical.key.isEmpty, !canonical.hadCorrections else { continue }
            let table = Self.preferredTable(for: alg.type)
            let caseKey = Self.caseKey(forRawKey: canonical.key)
            switch read(canonical, tables: all, order: Self.tableOrder(preferring: table)) {
            case .published(let algs):
                guard algs.count == 1, let only = algs.first else { continue }
                UserAlgStore.shared.recordUsage(only, forCase: caseKey)
            case .new(let guess):
                guard canonical.reduced.count <= Self.maxNewAlgTurns else { continue }
                UserCustomAlgStore.shared.recordUnspelled(table: table ?? .corner,
                                                          rawKey: canonical.key,
                                                          stateKey: caseKey, guess: guess)
            }
        }
    }

    // MARK: Training auto-learn

    /// One case the user executed during a training session: the moves the cube recorded
    /// while they solved it, plus the case's identity.
    struct TrainingExecution {
        /// Canonical letters of the case (for labeling the post-session review only).
        let pair: String
        /// The case's expected state — the target an "add your own alg" flow captures against,
        /// and the source of `caseKey`.
        let state: CubeState
        /// `AlgDatabase.stateKey` of the case — the training pair's expected state, which the
        /// execution reached, so it equals the executed key's own case key by construction.
        var caseKey: String { AlgDatabase.stateKey(state) }
        let moves: [String]
    }

    /// A case whose execution matched several published algs: identical outer moves, different
    /// written forms, and the user's own algs don't pick one. Only they know which they did.
    struct TrainingAlgChoice: Identifiable {
        let pair: String
        let caseKey: String
        /// Every published alg with those executed moves, db order.
        let candidates: [String]
        var id: String { caseKey }
    }

    /// A case executed with an alg the db doesn't have. It is already recorded (with a guessed
    /// notation) by the time this exists; what is left is for the user to spell out what their
    /// hands did (`AddCustomAlgView`, seeded with these moves instead of a fresh capture).
    struct TrainingNewAlg: Identifiable {
        let pair: String
        let state: CubeState
        /// The executed moves, in the user's solving frame, exactly as the cube reported them
        /// (the spelling flow reduces them itself — `R R' R` → `R`, `U' U'` → `U2`).
        let moves: [String]
        /// The notation it was filed under.
        let guess: String
        var caseKey: String { AlgDatabase.stateKey(state) }
        var id: String { caseKey }
    }

    struct TrainingLearnOutcome {
        /// Cases that gained a main alg from this session.
        let learnedMains: [String]
        /// Cases where a *different* unambiguous alg joined the user's alternatives.
        let learnedAlternatives: [String]
        /// Cases now asking the user which alg they performed (`UserAlgStore.requestChoice`).
        let choices: [TrainingAlgChoice]
        /// Cases executed with an unpublished alg, now recorded and waiting to be spelled out.
        let newAlgs: [TrainingNewAlg]
    }

    /// Auto-learn the user's algs from a finished training session — the same rule solve mode
    /// applies to a clean reconstruction (`registerAlgUsage`), except that here the case is
    /// known up front, so an *ambiguous* execution is worth remembering: it becomes a pending
    /// question (orange book icon) the user can answer after the session or any time later.
    ///
    /// Per execution: canonicalize the executed moves, drop it if it contained a corrected
    /// mistake (extra moves that cancelled — not a clean performance to learn from), then read
    /// it (`read`) and act on what it was:
    /// - **published** — one candidate text is what they did: main when the case
    ///   has none, alternative when it differs from the existing main. Several ⇒ ask.
    /// - **new** — recorded on the spot as their own alg with a guessed notation, and reported
    ///   back so the finished screen can ask how the moves were turned.
    ///
    /// Callable from any thread; call it off-main (the first call may parse the 1.45 MB db).
    func learnAlgs(from executions: [TrainingExecution],
                   preferred: AlgDBTable) -> TrainingLearnOutcome {
        let all = loadedTables()
        let order = Self.tableOrder(preferring: preferred)
        let store = UserAlgStore.shared
        var learnedMains: [String] = []
        var learnedAlternatives: [String] = []
        var choices: [TrainingAlgChoice] = []
        var newAlgs: [TrainingNewAlg] = []
        for execution in executions {
            let canonical = RawMoveKey.canonical(execution.moves)
            guard !canonical.key.isEmpty, !canonical.hadCorrections else { continue }
            let candidates: [String]
            switch read(canonical, tables: all, order: order) {
            case .published(let algs):
                candidates = algs
            case .new(let guess):
                guard canonical.reduced.count <= Self.maxNewAlgTurns,
                      UserCustomAlgStore.shared.recordUnspelled(
                        table: preferred, rawKey: canonical.key,
                        stateKey: execution.caseKey, guess: guess) != nil else { continue }
                newAlgs.append(TrainingNewAlg(pair: execution.pair, state: execution.state,
                                              moves: execution.moves, guess: guess))
                continue
            }
            if candidates.count == 1, let only = candidates.first {
                if store.setMainIfUnset(only, forCase: execution.caseKey) {
                    learnedMains.append(execution.pair)
                } else if store.mainAlg(forCase: execution.caseKey) != only,
                          !store.isAlternative(only, forCase: execution.caseKey) {
                    store.addAlternative(only, forCase: execution.caseKey)
                    learnedAlternatives.append(execution.pair)
                }
            } else if store.requestChoice(among: candidates, forCase: execution.caseKey) {
                choices.append(TrainingAlgChoice(pair: execution.pair,
                                                 caseKey: execution.caseKey,
                                                 candidates: candidates))
            }
        }
        return TrainingLearnOutcome(learnedMains: learnedMains,
                                    learnedAlternatives: learnedAlternatives,
                                    choices: choices, newAlgs: newAlgs)
    }

    // MARK: Case → algs lookup (state-keyed)

    struct CaseAlg: Identifiable, Equatable {
        /// Human-readable alg exactly as published on blddb (wide/slice moves, spaces).
        let display: String
        let table: AlgDBTable
        var id: String { table.rawValue + "|" + display }
    }

    /// Every db alg for a training case: executing a table entry's rawKey from solved
    /// produces exactly the case state the alg solves — the same convention as training's
    /// `expectedStates` (cube starts solved, executing the alg must reach the case state) —
    /// so the case row's generated `CubeState` keys the index directly. Preferred table's
    /// algs first, then shorter algs first. First call builds the index (~16k rawKey
    /// replays) — call off-main.
    func algs(solving state: CubeState, preferred: AlgDBTable?) -> [CaseAlg] {
        let hits = loadedStateIndex()[Self.stateKey(state)] ?? []
        return hits.sorted { a, b in
            if (a.table == preferred) != (b.table == preferred) { return a.table == preferred }
            let la = a.display.split(separator: " ").count
            let lb = b.display.split(separator: " ").count
            if la != lb { return la < lb }
            return a.display < b.display
        }
    }

    private func loadedStateIndex() -> [String: [CaseAlg]] {
        lock.lock()
        defer { lock.unlock() }
        if let stateIndex { return stateIndex }
        var index: [String: [CaseAlg]] = [:]
        for (table, entries) in tablesAssumingLocked() {
            for (rawKey, displays) in entries {
                var state = CubeState()
                for move in Self.moves(fromRawKey: rawKey) { state.applyMoveString(move) }
                let key = Self.stateKey(state)
                for display in displays {
                    index[key, default: []].append(CaseAlg(display: display, table: table))
                }
            }
        }
        stateIndex = index
        return index
    }

    /// A rawKey's tokens ("L2R'U" -> ["L2", "R'", "U"]). Parallel runs are sorted in the key
    /// but parallel moves commute, so applying them in written order gives the exact state.
    static func moves(fromRawKey key: String) -> [String] {
        var result: [String] = []
        var i = key.startIndex
        while i < key.endIndex {
            var move = String(key[i])
            i = key.index(after: i)
            if i < key.endIndex, key[i] == "2" || key[i] == "'" {
                move.append(key[i])
                i = key.index(after: i)
            }
            result.append(move)
        }
        return result
    }

    /// Canonical case identity: the cp/co/ep/eo of the state a case's alg produces from
    /// solved. Shared by the state index, `UserAlgStore` main-alg keys, and the trainer's
    /// per-case alg sheet.
    static func stateKey(_ s: CubeState) -> String {
        (s.cp + s.co + s.ep + s.eo).map(String.init).joined(separator: ",")
    }

    // MARK: Regrip display (rotation-orbit hits)

    /// Wrap a db alg in the regrip rotation and its undo: tokens are the rotations whose
    /// relabeling matched the executed moves to the db key, so "tokens alg tokens⁻¹" in
    /// standard notation reproduces move-for-move the fixed-frame moves the user executed.
    static func regripDisplay(_ display: String, tokens: [String]) -> String {
        let closing = tokens.reversed().map(invertRotationToken)
        return (tokens + [display] + closing).joined(separator: " ")
    }

    private static func invertRotationToken(_ t: String) -> String {
        if t.hasSuffix("2") { return t }
        if t.hasSuffix("'") { return String(t.dropLast()) }
        return t + "'"
    }
}
