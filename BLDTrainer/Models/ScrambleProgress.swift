import Foundation

enum ScrambleProgressStatus: Equatable {
    case noFix      // in sync with the scramble so far, nothing to fix, not finished yet
    case fix        // diverged — correctionMoves must be performed to get back in sync
    case scrambled  // every token matched, no leftover/wrong moves
}

/// Per-token highlight state for the live scramble display.
enum ScrambleTokenState: Equatable {
    case matched   // this token's quarter-turn(s) have all been physically performed
    case partial   // a correct-direction prefix has been done (e.g. one "L" turn of "L2")
    case pending   // not reached yet, or unreachable because of an earlier divergence
}

struct ScrambleProgress: Equatable {
    let status: ScrambleProgressStatus
    let tokenStates: [ScrambleTokenState]
    /// Leading `scrambleMoves` tokens confirmed fully executed, in order.
    let matchedTokens: [String]
    /// Canonicalized moves needed to undo the wrong moves and get back in sync.
    /// Empty whenever `status != .fix`.
    let correctionMoves: [String]
}

/// Pure, stateless comparison between a scramble (display tokens like "L2", "U'", "F") and the
/// quarter-turns the user has physically performed so far (raw hardware moves — always single
/// quarter-turns, e.g. "L" or "L'", never "2"). Takes only `scrambleMoves` and `cubeMoves` so it
/// can be tested without a BLE cube.
enum ScrambleProgressEvaluator {

    // MARK: - Axis-group model
    //
    // Faces on opposite ends of the same axis (U/D, R/L, F/B) act on disjoint layers, so their
    // turns commute — the cube ends up identical whichever order (and, for over-turns, whichever
    // quantity mod 4) they're done in. A maximal run of consecutive scramble tokens all on the
    // same axis (e.g. "D2 U", or "R L") is therefore a *group* the user may legitimately execute
    // in any interleaving. Progress is tracked as the net quarter-turn count per face, mod 4, so:
    //   • executing "R L" as "L R" is fully matched (order-independent),
    //   • over-turning "D2" into four D quarter-turns (net 0) un-matches it back to pending —
    //     rather than the old single-pointer matcher's spurious "Fix: D2", and lets a following
    //     "U" turn green while "D2" stays pending, since U commutes with the (undone) D2.
    // This replaces the previous strict left-to-right single-pointer matcher, which could neither
    // absorb over-turns nor commute a single move past an as-yet-unfinished *double* token.

    /// Axis index of a face letter: U/D → 0, R/L → 1, F/B → 2 (-1 for anything unexpected).
    private static func axis(_ face: Character) -> Int {
        switch face {
        case "U", "D": return 0
        case "R", "L": return 1
        case "F", "B": return 2
        default: return -1
        }
    }

    /// Target quarter-turns a scramble token represents: "" → 1, "2" → 2, "'" → 3.
    private static func power(_ token: String) -> Int {
        if token.hasSuffix("2") { return 2 }
        if token.hasSuffix("'") { return 3 }
        return 1
    }

    /// Quarter-turns a move string represents: "F" → 1, "F2" → 2, "F'" → 3. Raw hardware moves are
    /// always single quarter-turns, but the reduced `cubeMoves` array can now carry "2" tokens too.
    private static func quarterCount(_ move: String) -> Int {
        if move.hasSuffix("2") { return 2 }
        if move.hasSuffix("'") { return 3 }
        return 1
    }

    private enum FaceClass { case done, pending, partial, wrong }

    /// Classifies a face's net quarter-turns (mod 4) against its target for this group.
    /// `.pending` = not started but recoverable; `.partial` = a valid halfway point of a double;
    /// `.wrong` = turned somewhere a prefix of the target can't reach (over/opposite for a single,
    /// or any turn of a face the group never asked for).
    private static func classify(net: Int, target: Int) -> FaceClass {
        let n = ((net % 4) + 4) % 4
        if target == 0 { return n == 0 ? .done : .wrong }
        if target == 2 {
            switch n {
            case 2: return .done
            case 0: return .pending
            default: return .partial // 1 or 3 — one quarter of the double done, either direction
            }
        }
        // Single quarter target (1 or 3): only "not started" or "exactly done" are acceptable.
        if n == target { return .done }
        if n == 0 { return .pending }
        return .wrong
    }

    private struct Group {
        let tokens: [(index: Int, face: Character, power: Int)]
        let axis: Int
        let targetByFace: [Character: Int]
    }

    /// Splits the scramble into maximal runs of consecutive same-axis tokens.
    private static func buildGroups(_ scrambleMoves: [String]) -> [Group] {
        var groups: [Group] = []
        var i = 0
        while i < scrambleMoves.count {
            let ax = axis(scrambleMoves[i].first!)
            var tokens: [(index: Int, face: Character, power: Int)] = []
            var targetByFace: [Character: Int] = [:]
            var j = i
            while j < scrambleMoves.count, axis(scrambleMoves[j].first!) == ax {
                let token = scrambleMoves[j]
                let f = token.first!
                let p = power(token)
                tokens.append((index: j, face: f, power: p))
                targetByFace[f, default: 0] = (targetByFace[f, default: 0] + p) % 4
                j += 1
            }
            groups.append(Group(tokens: tokens, axis: ax, targetByFace: targetByFace))
            i = j
        }
        return groups
    }

    /// A group is satisfied when every target face is at its exact target and no other face on
    /// the axis has been turned.
    private static func isSatisfied(net: [Character: Int], group: Group) -> Bool {
        for (face, target) in group.targetByFace where classify(net: net[face] ?? 0, target: target) != .done {
            return false
        }
        for (face, n) in net where group.targetByFace[face] == nil && classify(net: n, target: 0) != .done {
            return false
        }
        return true
    }

    private static func groupHasWrong(net: [Character: Int], group: Group) -> Bool {
        net.contains { face, n in classify(net: n, target: group.targetByFace[face] ?? 0) == .wrong }
    }

    static func evaluate(scrambleMoves: [String], cubeMoves: [String]) -> ScrambleProgress {
        var tokenStates = [ScrambleTokenState](repeating: .pending, count: scrambleMoves.count)
        let groups = buildGroups(scrambleMoves)
        var idx = 0
        // Index into `cubeMoves` from which everything is a stray to be undone; nil until a
        // divergence is found.
        var wrongStart: Int?

        groupLoop: for group in groups {
            let groupStart = idx
            var net: [Character: Int] = [:]
            // Consume this group's same-axis moves. Stop as soon as the group is fully satisfied
            // so that any further same-axis turns (over-turns after a completed group) fall out as
            // strays rather than silently un-doing correct progress.
            while idx < cubeMoves.count, axis(cubeMoves[idx].first!) == group.axis {
                let f = cubeMoves[idx].first!
                net[f, default: 0] = (net[f, default: 0] + quarterCount(cubeMoves[idx])) % 4
                idx += 1
                if isSatisfied(net: net, group: group) { break }
            }

            if isSatisfied(net: net, group: group) {
                for t in group.tokens { tokenStates[t.index] = .matched }
                continue
            }

            // Group not yet complete — reflect each token's per-face progress.
            for t in group.tokens {
                switch classify(net: net[t.face] ?? 0, target: t.power) {
                case .done:    tokenStates[t.index] = .matched
                case .partial: tokenStates[t.index] = .partial
                case .pending, .wrong: tokenStates[t.index] = .pending
                }
            }

            let ranOut = idx == cubeMoves.count
            if groupHasWrong(net: net, group: group) {
                // The consumed moves themselves contain a mistake — undo the whole group onward.
                wrongStart = groupStart
            } else if !ranOut {
                // Clean partial progress, but the user moved on to a different axis before
                // finishing this group — the correct partial turns stay; only the later
                // different-axis strays need undoing.
                wrongStart = idx
            } // else: clean partial at the frontier (ran out of moves) — nothing to fix yet.
            break groupLoop
        }

        // All groups satisfied but extra moves remain → those trailing moves are strays.
        if wrongStart == nil, idx < cubeMoves.count {
            wrongStart = idx
        }

        let correctionMoves = wrongStart.map { canonicalizedInverse(of: Array(cubeMoves[$0...])) } ?? []
        let matchedTokens = Array(
            zip(scrambleMoves, tokenStates).prefix { $0.1 == .matched }.map { $0.0 }
        )

        let status: ScrambleProgressStatus
        if !correctionMoves.isEmpty {
            status = .fix
        } else if tokenStates.allSatisfy({ $0 == .matched }) && idx == cubeMoves.count {
            status = .scrambled
        } else {
            status = .noFix
        }

        return ScrambleProgress(
            status: status,
            tokenStates: tokenStates,
            matchedTokens: matchedTokens,
            correctionMoves: correctionMoves
        )
    }

    /// Priority used to emit the (commuting) faces of a single same-axis run in a stable order.
    private static let faceOrder: [Character: Int] = ["U": 0, "D": 1, "R": 2, "L": 3, "F": 4, "B": 5]

    private static func moveString(face: Character, quarters: Int) -> String {
        switch ((quarters % 4) + 4) % 4 {
        case 1: return "\(face)"
        case 2: return "\(face)2"
        case 3: return "\(face)'"
        default: return "" // 0 = full cancellation, never emitted
        }
    }

    /// Reduces a raw move sequence to minimal canonical notation, exploiting the fact that faces
    /// on the same axis commute (see the axis-group note above). Same-face turns are combined
    /// mod 4 *even when separated by other same-axis turns* — so `U D U D U` collapses to `U D2`
    /// and `D2 U2 D2` collapses to `U2`. Runs on different axes keep their relative order, since
    /// those turns do not commute.
    private static func canonicalize(_ moves: [(face: Character, quarters: Int)]) -> [(face: Character, quarters: Int)] {
        var atoms = moves.filter { $0.quarters % 4 != 0 }
        // Fixpoint: each pass merges same-face turns within every maximal same-axis run. A run
        // that fully cancels can bring two previously-separated same-axis runs together, so repeat
        // until the sequence stops shrinking.
        while true {
            var result: [(face: Character, quarters: Int)] = []
            var i = 0
            while i < atoms.count {
                let ax = axis(atoms[i].face)
                var perFace: [Character: Int] = [:]
                var seen: [Character] = []
                var j = i
                while j < atoms.count, axis(atoms[j].face) == ax {
                    if perFace[atoms[j].face] == nil { seen.append(atoms[j].face) }
                    perFace[atoms[j].face, default: 0] = (perFace[atoms[j].face, default: 0] + atoms[j].quarters) % 4
                    j += 1
                }
                for face in seen.sorted(by: { (faceOrder[$0] ?? 0) < (faceOrder[$1] ?? 0) })
                where (perFace[face] ?? 0) % 4 != 0 {
                    result.append((face, perFace[face]!))
                }
                i = j
            }
            if result.count == atoms.count { return result }
            atoms = result
        }
    }

    /// Reduces a move sequence to minimal canonical notation *in place* (no inversion): combines
    /// same-face turns across commuting (same-axis) moves and drops full cancellations. Used to
    /// keep the live `cubeMoves` array minimal so mistake/correction detours (e.g. an over-turn, or
    /// a wrong move undone several turns later) collapse instead of piling up as residue that
    /// desyncs the matcher — e.g. `D D` → `D2`, `D D D'` → `D`, `U2 D U'` → `U D`, `F2 U U' D` →
    /// `F2 D`. Accepts (and re-emits) both single quarter-turns and "2" tokens.
    static func reduced(_ moves: [String]) -> [String] {
        let atoms = moves.compactMap { move -> (face: Character, quarters: Int)? in
            guard let face = move.first else { return nil }
            return (face, quarterCount(move))
        }
        return canonicalize(atoms).map { moveString(face: $0.face, quarters: $0.quarters) }
    }

    /// Inverts each move, reverses their order (undo happens most-recent-first), then reduces the
    /// result to minimal canonical notation via `canonicalize` — e.g. undoing `L L U B B` reads
    /// `B2 U' L2`, and undoing the stray `U D U D U` reads `U D2` (not `U' D' U' D' U'`).
    static func canonicalizedInverse(of moves: [String]) -> [String] {
        let inverted = moves.reversed().map { move -> (face: Character, quarters: Int) in
            (move.first!, (4 - quarterCount(move)) % 4)
        }
        return canonicalize(inverted).map { moveString(face: $0.face, quarters: $0.quarters) }
    }
}
