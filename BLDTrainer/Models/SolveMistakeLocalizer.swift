import Foundation

/// Locates WHERE in a recorded solve stream a single outer-move slip happened, given the DNF
/// residual state. Complements `SolveMistakeDetector`, which identifies WHAT was inserted from
/// the residual alone but cannot see position (and, for its structural pass, cannot even tell
/// which face was turned — every quarter turn shares one cycle signature).
///
/// ## The math (backward conjugation walk)
/// Let the executed solve stream be m1..mn and E the tracked residual at DNF
/// (scramble ∘ all executed moves; identity would mean solved). If the stream is "a correct
/// solve with sequence X inserted at gap k" (gap k = between moves k and k+1), then with
/// S_k = m(k+1) ∘ … ∘ mn (the suffix transform) the intended prefix satisfies P = S_k⁻¹, so
///
///     E = S_k⁻¹ ∘ X ∘ S_k            extra executed moves — X IS moves k+1..k+j
///     E = S_k⁻¹ ∘ X⁻¹ ∘ S_k          missing move — X was intended at gap k but skipped
///     E = S_j⁻¹ ∘ X⁻¹ ∘ m_j ∘ S_j    wrong move — executed m_j where X was intended
///
/// (This conjugation is also why the residual's cycle ELEMENTS never match the mistake move's
/// own piece indices unless the slip was at the very end — the suffix relabels them.)
/// Define D_k = S_k ∘ E ∘ S_k⁻¹. Then D_n = E and D_(k-1) = m_k ∘ D_k ∘ m_k⁻¹ — one cheap
/// incremental update per move walking backward — and each hypothesis is an O(1) exact
/// state-equality / hash-lookup test per gap:
///
///     EXTRA move at index i    ⇔  D_(i+1) == state(m_i)
///     EXTRA pair at (i, i+1)   ⇔  D_(i+2) == state(m_i) ∘ state(m_(i+1))   (half turns = two
///                                  identical quarter events arrive this way)
///     MISSING X at gap k       ⇔  D_k⁻¹ == state(X)     for X in the 18 moves / move pairs
///     WRONG move at index i    ⇔  state(m_i) ∘ D_(i+1)⁻¹ == state(X), X ≠ m_i
///
/// The full scan is O(n) state multiplications — well under a millisecond for a real solve.
///
/// ## Slice / wide slips (drift-adjusted ledgers)
/// A physical slice or wide turn never appears in the stream — the cube reports layer motion
/// relative to its core, so M arrives as the compensation events R L' (and r as just L), and
/// every move recorded AFTER the slip is relabeled through the drift rotation ρ (the core
/// rotated relative to the solver's hands; see the drift model in `SolveMistakeDetector`).
/// The trailing drift factor breaks the plain walk's fixed-candidate test, but it factors out
/// analytically because each candidate pins its ρ: with S̃ = the RECORDED suffix after the
/// compensation window and W = that window's product,
///
///     S̃ ∘ (ρ∘E) ∘ S̃⁻¹  =  ρ ∘ W          (at the slip gap)
///
/// — so one extra backward ledger per distinct drift rotation (≤23), seeded with ρ∘E and
/// walked with the same recurrence, turns every center-shifting candidate into the same O(1)
/// hash-lookup test per gap against the fixed target ρ∘comp. Candidates are ALL ≤2-token
/// physical sequences (M' S', E' M', M U, …, the detector's naming space) — see `driftGroups`
/// for the composite comp law and the ζ²-commutation trap that a conjugated-X target form
/// falls into. A hit is additionally gated on the recorded window's PRODUCT
/// equaling the candidate's compensation state — which anchors the position to real recorded
/// moves and is robust to event order/direction variants (hardware may deliver an M2 as any
/// interleaving of R/L quarter events, in either direction pair). Validated against
/// drift-simulated streams: 450/450 slips at the exact gap, zero false candidates.
///
/// ## Ambiguity
/// One physical slip can match at several adjacent positions (the insertion commutes with its
/// neighbors — an extra U slides freely past U'/D moves), and an extra X is always
/// re-expressible as a missing X⁻¹ at the two adjacent gaps. `localize` coalesces: outer
/// single extras beat window-anchored slice/wide readings beat outer pair extras beat
/// wrong-move readings beat missing readings beat unanchored slice/wide readings, and all
/// surviving positions are reported (the spread IS the uncertainty). Note an end-of-solve slice legitimately matches both ways (E = R L' with no
/// tail to relabel is also a clean "extra R L'" pair) — the slice name wins the tie because
/// it's the likelier physical event for a blindfolded solver.
enum SolveMistakeLocalizer {

    // MARK: - Public API

    struct Localization {
        enum Kind { case extra, missing, wrong }
        let kind: Kind
        /// Indices into the solve move stream of the executed moves at fault (extra/wrong).
        /// Empty for `.missing` — there is no executed move to point at.
        let highlightIndices: Set<Int>
        /// Ready-to-display position hint, e.g. "extra F' at move 43 of 118".
        let summary: String
        /// The slip as concrete stream edits — `.extra` window-anchored readings only (wrong/
        /// missing have no executed moves whose removal restores the solve). Each entry is one
        /// ALTERNATIVE reading of the same single slip (position smears across commuting
        /// neighbors, so `highlightIndices` is their union): apply exactly one. Consumers try
        /// them in order and verify by replay (`SolveAnalyzer.analyzeExcludingExtras`).
        let corrections: [StreamCorrection]
    }

    /// One reading of the slip as an edit of the recorded stream that reproduces the correct
    /// solve the user intended:
    /// - extra:   delete `removedIndices` (the extra events; a slice's compensation window
    ///            incl. wobble) and, for slice/wide slips, relabel the face letter of every
    ///            move AFTER the window back into the hands' frame via `tailRelabel`;
    /// - wrong:   `replacements` — the executed move at that index is dropped and the
    ///            intended token analyzed in its place;
    /// - missing: `insertions` — the intended token(s) enter the stream at that position,
    ///            having never been executed.
    /// Consumers verify by replay and, for display, re-insert every dropped executed move
    /// (yellow) while substituted/inserted tokens carry no raw index (synthetic, like the
    /// analyzer's seam-cancel moves).
    struct StreamCorrection {
        /// A contiguous window of raw-stream indices to drop (extra readings).
        let removedIndices: Set<Int>
        /// Recorded face → hands-frame face, to undo the drift relabeling on every move after
        /// the removed window. Nil for outer-move extras (no drift).
        let tailRelabel: [Character: Character]?
        /// Executed-move index → the intended token analyzed in its place (wrong readings).
        let replacements: [Int: String]
        /// Insertion position (before the move at that index; `moves.count` = at the end) →
        /// intended token(s), space-separated (missing readings).
        let insertions: [Int: String]

        init(removedIndices: Set<Int> = [], tailRelabel: [Character: Character]? = nil,
             replacements: [Int: String] = [:], insertions: [Int: String] = [:]) {
            self.removedIndices = removedIndices
            self.tailRelabel = tailRelabel
            self.replacements = replacements
            self.insertions = insertions
        }
    }

    /// One window-anchored "extra" hit of either the plain walk (tailRelabel nil) or a drift
    /// ledger (tailRelabel = the group's recorded→hands face map).
    private struct ExtraHit {
        let index: Int
        let length: Int
        let name: String
        let tailRelabel: [Character: Character]?
    }

    /// Scan the executed solve stream for a single-slip explanation of `residual`.
    /// Nil when no single extra/missing/wrong outer move (or 2-move sequence) explains it.
    static func localize(moves: [String], residual: CubeState) -> Localization? {
        guard !residual.isSolved, !moves.isEmpty else { return nil }
        let n = moves.count
        let mStates = moves.map { state(of: $0) }
        let mInverse = mStates.map { $0.inverse }

        var extras: [ExtraHit] = []
        var wrongs: [(index: Int, intended: String)] = []
        var missings: [(gap: Int, name: String)] = []

        var D = residual                                  // D_g, starting at gap n
        for g in stride(from: n, through: 0, by: -1) {
            defer {                                       // step down to D_(g-1)
                if g >= 1 { D = mStates[g-1].applying(D).applying(mInverse[g-1]) }
            }

            let Dinv = D.inverse
            if let x = singleByState[StateKey(Dinv)] {
                missings.append((gap: g, name: x))
            } else if let x = pairByState[StateKey(Dinv)] {
                missings.append((gap: g, name: x))
            }
            if g >= 1 {
                if D == mStates[g-1] {
                    extras.append(ExtraHit(index: g-1, length: 1, name: moves[g-1],
                                           tailRelabel: nil))
                } else if let x = singleByState[StateKey(mStates[g-1].applying(Dinv))],
                          x != moves[g-1] {
                    wrongs.append((index: g-1, intended: x))
                }
            }
            if g >= 2, D == mStates[g-2].applying(mStates[g-1]) {
                extras.append(ExtraHit(index: g-2, length: 2,
                                       name: "\(moves[g-2]) \(moves[g-1])",
                                       tailRelabel: nil))
            }
        }

        // Slice/wide pass: one drift-adjusted ledger per distinct drift rotation (see the
        // type doc). Same recurrence, seed = ρ ∘ residual, fixed-state targets.
        var driftExtras: [ExtraHit] = []
        var driftLoose: [(gap: Int, window: Int, name: String)] = []
        for group in driftGroups {
            var Dρ = group.seedRotation.applying(residual)
            for g in stride(from: n, through: 0, by: -1) {
                defer {
                    if g >= 1 { Dρ = mStates[g-1].applying(Dρ).applying(mInverse[g-1]) }
                }
                if let ci = group.byTarget[StateKey(Dρ)] {
                    let cand = group.candidates[ci]
                    // Gate on a recorded window's product being the candidate's compensation
                    // state — anchors the hit to real recorded moves, order/direction-agnostic.
                    // Try lengths w…w+4, shortest first: a turn wobble (rotation threshold
                    // crossed and re-crossed mid-slice) inserts cancelling pairs INSIDE the
                    // window, which the product absorbs but an exact-length window would miss —
                    // that was a real "detected but not localized" M2. The slack also covers
                    // longer executions of the same physical sequence (r done as R M').
                    var gated = false
                    if g >= cand.window {
                        for len in cand.window...min(cand.window + 4, g) {
                            var win = CubeState.solved
                            for i in (g - len)..<g { win.applyMoveString(moves[i]) }
                            guard win == cand.compensation else { continue }
                            if !driftExtras.contains(where: { $0.index == g - len && $0.name == cand.name }) {
                                driftExtras.append(ExtraHit(index: g - len, length: len,
                                                            name: cand.name,
                                                            tailRelabel: group.undoRelabel))
                            }
                            gated = true
                            break
                        }
                    }
                    // Algebra-confirmed but no clean window (heavier fumbling around the
                    // slip): keep as an approximate-position fallback rather than dropping
                    // a real localization on the floor.
                    if !gated { driftLoose.append((gap: g, window: cand.window, name: cand.name)) }
                }
            }
        }

        return coalesce(extras: extras, driftExtras: driftExtras, driftLoose: driftLoose,
                        wrongs: wrongs, missings: missings, moves: moves)
    }

    // MARK: - Coalescing into one displayable answer

    /// Extras beat wrong-move readings beat missing readings (an extra X always re-expresses
    /// as "missing X⁻¹" at the adjacent gaps, and occasionally as a wrong-move — the extra is
    /// the direct statement: delete these executed moves and the solve works). Within extras:
    /// outer single > slice/wide > outer pair (a slice's end-of-solve residual also reads as
    /// its compensation pair, and the slice is the likelier physical event; an outer single
    /// can never be drift-confused, so it stays on top).
    private static func coalesce(extras: [ExtraHit],
                                 driftExtras: [ExtraHit],
                                 driftLoose: [(gap: Int, window: Int, name: String)],
                                 wrongs: [(index: Int, intended: String)],
                                 missings: [(gap: Int, name: String)],
                                 moves: [String]) -> Localization? {
        let n = moves.count

        func extraResult(_ chosen: [ExtraHit],
                         note: String? = nil) -> Localization {
            var indices = Set<Int>()
            for e in chosen {
                for i in e.index..<(e.index + e.length) { indices.insert(i) }
            }
            let name = chosen[0].name
            let first = indices.min()! + 1
            let last = indices.max()! + 1
            let position = first == last ? "at move \(first)" : "at moves \(first)–\(last)"
            var summary = "extra \(name) \(position) of \(n)"
            if let note { summary += " — \(note)" }
            // Each hit is one self-sufficient reading of the slip — one correction per hit.
            let corrections = chosen.map {
                StreamCorrection(removedIndices: Set($0.index..<($0.index + $0.length)),
                                 tailRelabel: $0.tailRelabel)
            }
            return Localization(kind: .extra, highlightIndices: indices, summary: summary,
                                corrections: corrections)
        }

        let singleExtras = extras.filter { $0.length == 1 }
        if !singleExtras.isEmpty { return extraResult(singleExtras) }

        if !driftExtras.isEmpty {
            // The rest of the recorded stream sits in a rotated frame — worth telling the
            // user, unless the slip was the very last thing they did.
            let end = driftExtras.map { $0.index + $0.length }.max()!
            return extraResult(driftExtras,
                               note: end < n ? "moves after it were tracked in a rotated frame" : nil)
        }

        if !extras.isEmpty { return extraResult(extras) }

        if let w = wrongs.first {
            // Several wrong-move readings of one slip are rare; the first (latest in the solve,
            // since the walk runs backward) is as good as any — all get highlighted.
            let indices = Set(wrongs.map(\.index))
            return Localization(kind: .wrong, highlightIndices: indices,
                                summary: "move \(w.index + 1) of \(n) was \(moves[w.index]) — "
                                       + "\(w.intended) would have been correct",
                                corrections: wrongs.map {
                                    StreamCorrection(replacements: [$0.index: $0.intended])
                                })
        }

        if let m = missings.first {
            let gaps = missings.map(\.gap)
            let lo = gaps.min()!, hi = gaps.max()!
            let position = lo == hi ? "before move \(min(lo + 1, n))"
                                    : "between moves \(lo) and \(hi + 1)"
            return Localization(kind: .missing, highlightIndices: [],
                                summary: "missing \(m.name) \(position) of \(n)",
                                corrections: missings.map {
                                    StreamCorrection(insertions: [$0.gap: $0.name])
                                })
        }

        // Ungated drift hits, LAST: the ledger algebra confirmed a slice/wide slip and its
        // gap, but no clean compensation window anchors it (heavily fumbled execution).
        // Report the approximate position without highlighting — the gap can smear backward
        // through moves that commute with the slip, so the number is "around", not exact.
        // Bottom of the priority order because with neither a window anchor nor exactness of
        // position it is the weakest reading — an outer wrong/missing residual can trip a
        // drift ledger coincidentally somewhere ungated, and must not be hijacked by it.
        if let loose = driftLoose.first {
            let minGap = driftLoose.map(\.gap).min()!
            let maxGap = driftLoose.map(\.gap).max()!
            var summary = "extra \(loose.name) around move \(max(1, minGap - loose.window + 1)) of \(n)"
            if maxGap < n { summary += " — moves after it were tracked in a rotated frame" }
            return Localization(kind: .extra, highlightIndices: [], summary: summary,
                                corrections: [])
        }

        return nil
    }

    // MARK: - Move tables

    private static let all18 = ["U", "U'", "U2", "R", "R'", "R2", "F", "F'", "F2",
                                "D", "D'", "D2", "L", "L'", "L2", "B", "B'", "B2"]

    private static func state(of token: String) -> CubeState {
        var s = CubeState()
        s.applyMoveString(token)
        return s
    }

    /// Hash key for a CubeState (CubeState itself stays un-Hashable; only this table needs it).
    private struct StateKey: Hashable {
        let cp: [Int], co: [Int], ep: [Int], eo: [Int]
        init(_ s: CubeState) { cp = s.cp; co = s.co; ep = s.ep; eo = s.eo }
    }

    private static let singleByState: [StateKey: String] = {
        var d: [StateKey: String] = [:]
        for t in all18 { d[StateKey(state(of: t))] = t }
        return d
    }()

    /// 2-move sequences not already reachable as a single move (or identity) — the MISSING
    /// lookup's second tier, mirroring `SolveMistakeDetector`'s ≤2-token candidate space.
    private static let pairByState: [StateKey: String] = {
        var d: [StateKey: String] = [:]
        for a in all18 {
            for b in all18 {
                var s = state(of: a)
                s.applyMoveString(b)
                let key = StateKey(s)
                if s.isSolved || singleByState[key] != nil || d[key] != nil { continue }
                d[key] = "\(a) \(b)"
            }
        }
        return d
    }()

    // MARK: - Physical-sequence drift tables (composed in the detector's physical group)

    private struct DriftCandidate {
        let name: String            // "M", "r2", "M' S'", "M U", …
        /// Quarter-turn events the compensation occupies in the recorded stream
        /// (M → 2 for R L'; M2 → 4; r → 1 for the lone L; M' S' → 4). On physical duplicates
        /// the SMALLEST spelling's count is kept ("r" over "R M'") — the w…w+4 gate slack
        /// covers the longer executions of the same physical sequence.
        let window: Int
        /// Expected product of that window (tracked frame). For a multi-token sequence this
        /// accounts for the later tokens' compensation arriving relabeled through the earlier
        /// tokens' drift: comp(a then b) = comp_a ∘ (ζ_a∘comp_b∘ζ_a⁻¹).
        let compensation: CubeState
    }

    private struct DriftGroup {
        /// ρ's piece action — the ledger seed multiplier (seed = ρ ∘ residual).
        let seedRotation: CubeState
        /// Ledger target state (ρ⁻¹ ∘ X_phys ∘ ρ) → index into `candidates`. Unique within a
        /// group: same centers + same target ⇒ same physical state (conjugation is injective).
        let byTarget: [StateKey: Int]
        let candidates: [DriftCandidate]
        /// Recorded face → hands-frame face, undoing this drift's relabeling of the tail.
        /// Pure face arithmetic from the group's centers map γ (γ[slot] = which face's center
        /// sits at that slot after the slip): a hands-frame turn of face f is recorded as γ[f],
        /// so the undo is γ[f] → f. Feeds `StreamCorrection.tailRelabel`.
        let undoRelabel: [Character: Character]
    }

    /// Every ≤2-token physical sequence with a center shift — the same candidate space the
    /// detector names hints from — grouped by total drift rotation (≤23 groups). All built by
    /// COMPOSITION from `SolveMistakeDetector.physicalTokens` (one source of drift physics).
    ///
    /// The ledger identity (derived from the two simulator-verified facts — a face relabeled
    /// through drift γ is the conjugate ζ∘m∘ζ⁻¹ by γ's rotation state, and face-at-slot maps
    /// compose like the states): with S̃ = the RECORDED suffix after the compensation window,
    /// W = that window's product, and ζ = the slip's total drift rotation,
    ///
    ///     S̃ ∘ (ζ∘E) ∘ S̃⁻¹  =  ζ ∘ W
    ///
    /// so each candidate's target is simply ζ∘comp, where comp = its expected window product,
    /// built recursively: comp(single) = its tracked compensation; comp(a then b) =
    /// comp_a ∘ (ζ_a∘comp_b∘ζ_a⁻¹) — the second token's events arrive relabeled through the
    /// first's drift. NB an earlier form of the target, ζ⁻¹∘X∘ζ with X = the slip's physical
    /// state (= W∘ζ), agreed with ζ∘W for every SINGLE token — a slice's drift rotation shares
    /// its axis, so ζ² commutes with it — and only mixed-axis pairs (M' S', E' M', …) exposed
    /// the difference. Don't "simplify" back to a conjugated-X form without re-running the
    /// two-token combo tests.
    private static let driftGroups: [DriftGroup] = {
        let identityCenters = Array(0..<6)
        func composeCenters(_ a: [Int], _ b: [Int]) -> [Int] { (0..<6).map { a[b[$0]] } }
        func rotationPieces(centers: [Int]) -> CubeState {
            let r = SolveMistakeDetector.rotations.first { $0.centers == centers }!
            return CubeState(cp: r.cp, co: r.co, ep: r.ep, eo: r.eo)
        }
        /// Quarter-turn event count of one token's compensation: net per-face turns mod 4
        /// (the faces of one compensation are parallel, so per-face nets are exact),
        /// 90°/270° = 1 event, 180° = 2, cancelled = 0 (a wide r's formal `R R' L` is
        /// physically the single event L).
        func eventCount(_ tracked: [String]) -> Int {
            var net: [Character: Int] = [:]
            for t in tracked {
                net[t.first!, default: 0] += t.hasSuffix("2") ? 2 : (t.hasSuffix("'") ? 3 : 1)
            }
            return net.values.reduce(0) { $0 + [0, 1, 2, 1][$1 % 4] }
        }
        func trackedState(_ tok: SolveMistakeDetector.PhysicalToken) -> CubeState {
            var s = CubeState.solved
            tok.tracked.forEach { s.applyMoveString($0) }
            return s
        }

        struct Raw { let name: String; let comp: CubeState; let centers: [Int]; let window: Int }
        var raws: [Raw] = []
        let singles = SolveMistakeDetector.physicalTokens
        // Singles first — their names and event counts win on physical duplicates
        // ("M2" over "M M", wide r's 1-event window over the 3-event "R M'" execution).
        for tok in singles + SolveMistakeDetector.wideTokens {
            raws.append(Raw(name: tok.name, comp: trackedState(tok),
                            centers: tok.state.centers, window: eventCount(tok.tracked)))
        }
        for a in singles {
            let compA = trackedState(a)
            let zetaA: CubeState? = a.state.centers == identityCenters
                ? nil : rotationPieces(centers: a.state.centers)
            for b in singles {
                let compB = trackedState(b)
                let relabeledB = zetaA.map { $0.applying(compB).applying($0.inverse) } ?? compB
                raws.append(Raw(name: "\(a.name) \(b.name)",
                                comp: compA.applying(relabeledB),
                                centers: composeCenters(a.state.centers, b.state.centers),
                                window: eventCount(a.tracked) + eventCount(b.tracked)))
            }
        }

        struct PhysKey: Hashable { let comp: StateKey; let centers: [Int] }
        var groups: [[Int]: (rotation: CubeState, byTarget: [StateKey: Int],
                             candidates: [DriftCandidate])] = [:]
        var seen: [PhysKey: (centers: [Int], index: Int)] = [:]
        for raw in raws {
            guard raw.centers != identityCenters,        // outer-equivalent: main walk's job
                  raw.comp != .solved else { continue }  // pure regrip is not a mistake
            let key = PhysKey(comp: StateKey(raw.comp), centers: raw.centers)
            if let prior = seen[key] {
                // Same physical sequence, different spelling — keep the smallest window.
                let g = groups[prior.centers]!
                if raw.window < g.candidates[prior.index].window {
                    let old = g.candidates[prior.index]
                    groups[prior.centers]!.candidates[prior.index] =
                        DriftCandidate(name: old.name, window: raw.window,
                                       compensation: old.compensation)
                }
                continue
            }
            let rho = rotationPieces(centers: raw.centers)
            let cand = DriftCandidate(name: raw.name, window: raw.window, compensation: raw.comp)
            var g = groups[raw.centers] ?? (rho, [:], [])
            g.byTarget[StateKey(rho.applying(raw.comp))] = g.candidates.count
            g.candidates.append(cand)
            groups[raw.centers] = g
            seen[key] = (raw.centers, g.candidates.count - 1)
        }
        let slotNames: [Character] = ["U", "R", "F", "D", "L", "B"]
        return groups.map { centers, g in
            var undo: [Character: Character] = [:]
            for f in 0..<6 { undo[slotNames[centers[f]]] = slotNames[f] }
            return DriftGroup(seedRotation: g.rotation, byTarget: g.byTarget,
                              candidates: g.candidates, undoRelabel: undo)
        }
    }()
}
