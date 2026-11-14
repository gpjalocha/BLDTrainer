import Foundation

// MARK: - ReconstructionSchedule
//
// Turns a recorded solve into a timed stream of moves the 3D player replays 1:1.
// Pure logic (drives CubeRenderModel), no SwiftUI — unit- and smoke-testable.
//
// Two ways to build a schedule:
//
// LAYER 1 — `build(rawMoves:rawTimes:…)`: the raw executed OUTER-move stream
// (`SolveEntry.decodedMoves` + `decodedMoveTimes`). Truest 1:1 by state, but a
// slice the user physically turned (an `M`) arrives as its two outer components
// (`L' R`), so it renders as two outer layers rather than a middle slice. Kept as
// the always-correct fallback.
//
// LAYER 2 — `buildNative(rows:…)`: renders each cleanly-matched alg with its
// NATIVE reconstruction notation (slices M/E/S, wides r/l/u…, rotations x/y/z) —
// exactly the tokens the solution card shows — so the cube turns what the user's
// hands actually did. A middle slice looks like a middle slice; a regrip rotates
// the whole cube. Correctness is guaranteed PER ROW: the native tokens are only
// used when applying them reproduces the same state as the row's raw outer moves
// (they always should — the blddb match means the display alg's outer expansion
// equals the executed key — but a net-rotated display alg would drift, so we
// verify and fall back to that row's raw outer moves if it doesn't). The schedule
// therefore always replays scramble → solved, whatever the notation.
//
// CHORDS (both layers): genuinely parallel moves — different layers turned at the
// same instant, e.g. `U D'` done in one motion, or a slice's two outer components
// — arrive within a few ms of each other. `groupChords` fuses such a run into one
// shared animation window so they animate together instead of the second one
// snapping invisibly (the "parallel move flashes" bug). Detection = adjacent,
// near-simultaneous, and turning DISJOINT layers (so they commute / can co-turn).

struct ScheduledMove {
    /// Move base — Layer 1 emits only outer faces (U/R/F/D/L/B); Layer 2 also
    /// emits slices (M/E/S), wides (r/l/u/d/f/b), and rotations (x/y/z).
    let base: Character
    let amount: Int          // 1, 2, or 3 (3 = prime)
    /// Seconds from timer start at which the move COMPLETES. For a chord, all
    /// members share the chord's completion time (the max of their raw times).
    var time: Double
    /// When the animation should START. For a chord, all members share the start.
    var animStart: Double
    /// True for whole-cube rotations (Layer 2) — a regrip keyframe: animates the
    /// whole cube over `rotationDuration` (sine-eased), never part of a chord.
    /// Always false in Layer 1.
    let isRotation: Bool
    /// The AnalyzedAlg this move belongs to, if analysis was supplied (row link).
    let algIndex: Int?
    /// Raw-stream indices this token covers (one for a Layer-1 / fallback move;
    /// empty for a native token, which is a clean match and never DNF-blamed).
    /// Drives the DNF mistake highlight.
    let rawIndices: [Int]
    /// Moves sharing a chordId animate concurrently over one shared window.
    var chordId: Int = 0
    /// For a half-turn (amount 2), whether the user physically spun it opposite to
    /// the default animation sense (e.g. `D2` executed as `D' D'`). Purely visual —
    /// the discrete state is the same either way. Always false for singles/primes.
    var doubleReversed: Bool = false

    var duration: Double { max(time - animStart, 0) }
}

struct ReconstructionSchedule {
    /// The scrambled state the replay starts from (scramble applied to solved).
    let scramble: CubeRenderModel.State
    /// Moves in execution order, strictly non-decreasing in `time`.
    let moves: [ScheduledMove]
    /// Right edge of the timeline (timer stop), for the playback clock.
    let finishTime: Double

    var startTime: Double { moves.first?.time ?? 0 }

    /// Both builders funnel through here AFTER spacing: the min-gap pushes and the
    /// inserted rotation keyframes can extend the timeline past the recorded timer
    /// stop, so the right edge must cover the last scheduled completion or playback
    /// would end mid-animation.
    init(scramble: CubeRenderModel.State, spaced: [ScheduledMove], finishTime: Double?) {
        self.scramble = scramble
        self.moves = spaced
        self.finishTime = max(finishTime ?? 0, spaced.map(\.time).max() ?? 0)
    }

    // MARK: Tuning

    /// A move animates over the gap since the previous move, capped to `maxDuration`
    /// (a pause stays a pause) and floored to `minDuration` (a fast burst still reads
    /// as motion).
    static let maxDuration = 0.18
    static let minDuration = 0.04
    /// Two adjacent moves are treated as one simultaneous chord only when their
    /// completion times are within this window (and their layers are disjoint).
    /// Parallel moves land ~10–20 ms apart; even at 15 TPS sequential moves are
    /// ~66 ms apart, so 35 ms cleanly separates "together" from "fast but ordered".
    static let chordEpsilon = 0.035
    /// A whole-cube rotation (regrip) is a synthetic keyframe — it produces no wire
    /// events, so it has no real timestamps. It animates over this constant window,
    /// scheduled BETWEEN the neighboring moves' windows (`enforceMinGap`), pushing
    /// the following moves later when the real pause is too short to fit it.
    static let rotationDuration = 0.25

    // MARK: Build (Layer 1 — raw outer stream)

    /// Build from the raw executed stream. `rawMoves`/`rawTimes` are
    /// `SolveEntry.decodedMoves`/`decodedMoveTimes`. `analysis` (optional) tags each
    /// move with its owning alg. `scramble` is the start state.
    static func build(rawMoves: [String],
                      rawTimes: [Double],
                      analysis: [AnalyzedAlg] = [],
                      scramble: CubeRenderModel.State,
                      finishTime: Double? = nil) -> ReconstructionSchedule {
        let n = min(rawMoves.count, rawTimes.count)
        var algOfRaw: [Int: Int] = [:]
        for (ai, alg) in analysis.enumerated() {
            for raw in alg.rawIndices { if let raw { algOfRaw[raw] = ai } }
        }

        var out: [ScheduledMove] = []
        out.reserveCapacity(n)
        var prevTime = rawTimes.first ?? 0
        for i in 0..<n {
            guard let token = CubeRenderModel.parse(rawMoves[i]) else { continue }
            let t = rawTimes[i]
            let dur = min(max(t - prevTime, minDuration), maxDuration)
            out.append(ScheduledMove(base: token.base, amount: token.amount,
                                     time: t, animStart: t - dur, isRotation: false,
                                     algIndex: algOfRaw[i], rawIndices: [i]))
            prevTime = t
        }
        return ReconstructionSchedule(scramble: scramble,
                                      spaced: enforceMinGap(groupChords(out)),
                                      finishTime: finishTime)
    }

    /// Convenience: build straight from an analyzed solve, reconstructing the raw
    /// move stream from each alg's `rawIndices` (non-nil entries partition the raw
    /// stream in order). `moveTimes` is `decodedMoveTimes`; `scrambleMoves` the
    /// scramble as space-split tokens.
    static func build(analysis: [AnalyzedAlg],
                      moveTimes: [Double],
                      scrambleMoves: [String],
                      finishTime: Double? = nil) -> ReconstructionSchedule {
        var pairs: [(raw: Int, move: String)] = []
        for alg in analysis {
            for (m, ri) in zip(alg.moves, alg.rawIndices) where ri != nil {
                pairs.append((ri!, m))
            }
        }
        pairs.sort { $0.raw < $1.raw }
        let scramble = CubeRenderModel.apply(CubeRenderModel.solved(), sequence: scrambleMoves)
        return build(rawMoves: pairs.map(\.move), rawTimes: moveTimes,
                     analysis: analysis, scramble: scramble, finishTime: finishTime)
    }

    // MARK: Build (Layer 2 — native notation)

    /// One reconstruction row handed to `buildNative`: the raw outer moves the cube
    /// reported (always present — the source of truth and the timing) plus, when the
    /// row matched a case cleanly, the native display tokens to render instead.
    struct NativeRow {
        /// Raw outer moves for this row, in execution order (== `rawTimes`/`rawIndices`).
        var rawMoves: [String]
        /// Timestamp each raw move completed, ascending.
        var rawTimes: [Double]
        /// Raw-stream index of each raw move (for the DNF blame highlight).
        var rawIndices: [Int]
        /// Index of this row's alg in the analysis (row link), if any.
        var algIndex: Int?
        /// Native tokens (slices/wides/rotations) to render, or nil to render the
        /// raw outer moves. Used only if it reproduces the raw state transition.
        var nativeTokens: [String]?
    }

    private static func isRotation(_ base: Character) -> Bool {
        base == "x" || base == "y" || base == "z"
    }

    /// A half-turn native token (`D2`, `M2`, `r2`…) reaches the same state whichever
    /// way it spins, so the display alg carries no direction — but the user physically
    /// turned it one way, and the raw quarter-turns composing it record which. Sum the
    /// signed rotation about the token's axis over its raw window and compare its sense
    /// to the token's default double animation:
    ///
    /// - An OUTER face (U/D/R/L/F/B) reports ITSELF, so its raw window rotates the axis
    ///   in the same sense as the token's own `def.sign` when turned the default way;
    ///   an opposite net (`D' D'` under `D2`) is reversed.
    /// - A SLICE/WIDE (M/E/S, r/l/…) is reported as its OUTER compensation (`M → L' R`,
    ///   `r → L x`), whose net axis rotation is always the OPPOSITE sign to the slice's
    ///   own `def.sign` (verified for all nine over the render model) — so the same-sign
    ///   case is the default and the opposite-sign case is reversed. This inversion is
    ///   why the naive outer-face rule silently mis-rendered every slice double.
    ///
    /// `rawWindow` must already be relabeled into the token's NOTATION frame — a
    /// slice/wide/rotation EARLIER in the row drifts the hardware frame, so e.g. an
    /// `R2` after an `E'` arrives as `B' B'` on the wire; without the relabel those
    /// are a foreign axis, net 0, and the double silently kept its default sense
    /// (a real field bug: hands `R' R'` rendered as `R R`). Ambiguous/empty windows
    /// keep the default sense.
    private static func doubleReversed(base: Character, rawWindow: [String]) -> Bool {
        guard let def = CubeRenderModel.moveDef(base) else { return false }
        var net = 0
        for raw in rawWindow {
            guard let t = CubeRenderModel.parse(raw),
                  let d = CubeRenderModel.moveDef(t.base), d.axis == def.axis else { continue }
            net += d.sign * (t.amount == 3 ? -1 : t.amount)   // signed quarter count
        }
        guard net != 0 else { return false }
        let sameSign = (net > 0) == (def.sign > 0)
        let isOuter = "UDRLFB".contains(base)
        return isOuter ? !sameSign : sameSign
    }

    /// How many raw quarter-turn events a native token stands for, for timestamp
    /// mapping. The raw stream is quarter turns, so a half-turn (`amount == 2`) is two
    /// events. A slice (M/E/S) is two outer components. A WIDE (r/l/u/d/f/b) is one:
    /// blddb notates it as "outer face + whole-cube rotation" and the converter drops
    /// the rotation (remapping the rest of the alg), so the wide contributes a single
    /// outer move to the raw stream, exactly like a face — e.g. `R` → 1, `R2` → 2,
    /// `l` → 1, `M'` → 2, `M2` → 4. Rotations (handled separately) are zero. Used only
    /// when the row's spans sum to its raw-move count; turn-wobble or interleaved
    /// slice events break that sum and fall back to proportional timing.
    private static func rawSpan(_ token: CubeRenderModel.Token) -> Int {
        let quarters = token.amount == 2 ? 2 : 1
        switch token.base {
        case "M", "E", "S": return 2 * quarters   // slice = two outer components
        default:            return quarters        // outer face, or wide (rotation dropped)
        }
    }

    /// Build a native-notation schedule. Each row renders its `nativeTokens` when
    /// they reproduce the row's raw outer transition, else the raw moves; the cube
    /// state is advanced by the raw truth regardless, so the replay always solves.
    /// `memoTime` seeds the first move's timing (end of memo). Returns nil only if
    /// there are no moves at all.
    static func buildNative(rows: [NativeRow],
                            scramble: CubeRenderModel.State,
                            memoTime: Double,
                            finishTime: Double? = nil) -> ReconstructionSchedule? {
        var out: [ScheduledMove] = []
        var running = scramble
        var lastRealTime = memoTime

        for row in rows {
            let truth = CubeRenderModel.apply(running, sequence: row.rawMoves)
            defer { running = truth }

            // Prefer native tokens, but only if they reproduce the raw transition.
            var tokens = row.rawMoves
            var native = false
            if let nt = row.nativeTokens,
               CubeRenderModel.apply(running, sequence: nt) == truth {
                tokens = nt
                native = true
            }

            // Each real (non-rotation) token consumes, IN ORDER, as many of the
            // row's raw timestamps as its outer-move span (face = 1, slice/wide = 2,
            // rotation = 0) and completes at the MAX of that group — so a slice built
            // from its two outer components lands on the later of the two, while a
            // plain 1:1 move keeps its OWN timestamp (no proportional drift). This
            // holds only when the spans sum to the raw-move count; otherwise (an
            // unexpected native factorization) fall back to the old proportional
            // grouping so timing degrades rather than corrupts.
            let parsed: [(str: String, tok: CubeRenderModel.Token)] =
                tokens.compactMap { s in CubeRenderModel.parse(s).map { (s, $0) } }
            let realCount = parsed.filter { !isRotation($0.tok.base) }.count
            let nr = row.rawTimes.count
            let spans = parsed.map { isRotation($0.tok.base) ? 0 : rawSpan($0.tok) }
            let useSpans = (nr > 0 && spans.reduce(0, +) == nr)
            func proportionalTime(_ j: Int) -> Double {
                guard nr > 0, realCount > 0 else { return lastRealTime }
                let hi = Int((Double(j + 1) / Double(realCount) * Double(nr)).rounded(.up)) - 1
                return row.rawTimes[min(max(hi, 0), nr - 1)]
            }

            var realIdx = 0     // index among non-rotation tokens (proportional fallback)
            var rawCursor = 0   // next unconsumed raw timestamp (span mapping)
            // Tokens already emitted in this row — their accumulated drift is the
            // hardware frame the CURRENT token's raw window was recorded in.
            var priorTokens: [String] = []
            for (ti, entry) in parsed.enumerated() {
                let tok = entry.tok
                defer { priorTokens.append(entry.str) }
                if isRotation(tok.base) {
                    // Regrip keyframe. Emitted at the current instant as a placeholder;
                    // `enforceMinGap` re-times it into its own `rotationDuration` window
                    // between the neighboring moves (it has no real timestamp of its own).
                    out.append(ScheduledMove(base: tok.base, amount: tok.amount,
                                             time: lastRealTime, animStart: lastRealTime,
                                             isRotation: true, algIndex: row.algIndex,
                                             rawIndices: []))
                    continue
                }
                // Blame indices only for raw (fallback) rows, where tokens are 1:1
                // with the raw stream; native rows are clean matches, never blamed.
                let t: Double
                var blame: [Int] = []
                // A displayed half-turn spins the way the hands did (from its raw
                // window), not the notation's default — computed only where the span
                // mapping gives a clean window (else the default sense). The window is
                // hardware-frame; the row's earlier slices/wides/rotations drifted
                // that frame, so relabel it back to notation faces first.
                var reversed = false
                if useSpans {
                    let lo = rawCursor, hi = min(rawCursor + spans[ti], nr) - 1
                    t = row.rawTimes[min(max(hi, 0), nr - 1)]
                    if !native {
                        for k in lo...max(lo, hi) where k < row.rawIndices.count {
                            blame.append(row.rawIndices[k])
                        }
                    }
                    if tok.amount == 2 {
                        let wLo = min(lo, row.rawMoves.count)
                        let wHi = min(max(lo, hi) + 1, row.rawMoves.count)
                        if wLo < wHi {
                            let toNotation = MoveTokenAlgebra.inverted(
                                MoveTokenAlgebra.driftFaceMap(of: priorTokens))
                            let window = row.rawMoves[wLo..<wHi].map {
                                MoveTokenAlgebra.relabel($0, through: toNotation)
                            }
                            reversed = doubleReversed(base: tok.base, rawWindow: window)
                        }
                    }
                    rawCursor += spans[ti]
                } else {
                    t = proportionalTime(realIdx)
                    if !native, realIdx < row.rawIndices.count { blame = [row.rawIndices[realIdx]] }
                }
                let dur = min(max(t - lastRealTime, minDuration), maxDuration)
                out.append(ScheduledMove(base: tok.base, amount: tok.amount,
                                         time: t, animStart: t - dur, isRotation: false,
                                         algIndex: row.algIndex, rawIndices: blame,
                                         doubleReversed: reversed))
                lastRealTime = t
                realIdx += 1
            }
        }

        guard !out.isEmpty else { return nil }
        return ReconstructionSchedule(scramble: scramble,
                                      spaced: enforceMinGap(groupChords(dropCancellingRotations(out))),
                                      finishTime: finishTime)
    }

    // MARK: Cancelling regrip pairs

    private static func tokenString(_ m: ScheduledMove) -> String {
        String(m.base) + (m.amount == 2 ? "2" : m.amount == 3 ? "'" : "")
    }

    /// Drop a pair of whole-cube rotations that cancel each other out with nothing but a
    /// net-identity detour between them (`x'` … `x`).
    ///
    /// A cancelled seam splits one physical move across two rows, and when both halves are
    /// wides/slices the leftovers are pure frame bookkeeping. The solution card combines them
    /// across the row boundary (`MoveTokenAlgebra.combineSeamResidue`), but the player keeps
    /// each row's own tokens — they have to reproduce that row's raw transition or its slices
    /// drop back to their wire components — so the pair reaches the schedule as two
    /// `rotationDuration` keyframes that spin the cube away and straight back, half a second
    /// the hands never spent. And when a mistake was taken back right at that seam
    /// (`… x'` | `[R'] [R] x …`) the two aren't even adjacent, which is the reported case.
    ///
    /// The pair is removable whenever the moves BETWEEN them compose to the identity — a
    /// taken-back mistake is exactly that: with `W = identity`, `ρ·W·ρ⁻¹ = identity`, so every
    /// state before and after the window is untouched and only the two animations go away. The
    /// window's moves are relabeled through ρ (they were written in the rotated frame and now
    /// run in the unrotated one), and the rewrite is verified against `CubeRenderModel` before
    /// it's accepted: this list is what the player replays, so a wrong edit here would show the
    /// wrong layers turning. Deliberately NOT part of the per-row native acceptance test above
    /// — each row still validates with its rotations in place, so a slice stays a slice.
    static func dropCancellingRotations(_ moves: [ScheduledMove]) -> [ScheduledMove] {
        var out = moves
        var changed = true
        while changed {
            changed = false
            for i in out.indices where out[i].isRotation {
                var j = i + 1
                while j < out.count, !out[j].isRotation { j += 1 }
                guard j < out.count,
                      MoveTokenAlgebra.combine(tokenString(out[i]), tokenString(out[j])) == .identity,
                      let window = unrotatedWindow(Array(out[(i + 1)..<j]),
                                                   through: tokenString(out[i]))
                else { continue }
                out.replaceSubrange(i...j, with: window)
                changed = true
                break                       // indices shifted; rescan
            }
        }
        return out
    }

    /// The moves inside a cancelling rotation pair, rewritten to run WITHOUT the pair: each is
    /// relabeled from the rotated frame back into the physical one, so it still turns the layer
    /// the hands turned. nil unless the rewrite provably does the same thing the window did
    /// inside the rotations AND amounts to nothing overall (`ρ·W·ρ⁻¹ == W' == identity`) —
    /// which is the exact condition under which the pair may go.
    private static func unrotatedWindow(_ window: [ScheduledMove],
                                        through rotation: String) -> [ScheduledMove]? {
        let map = MoveTokenAlgebra.driftFaceMap(of: [rotation])
        var out = window
        for k in out.indices {
            let token = MoveTokenAlgebra.relabel(tokenString(out[k]), through: map)
            guard let t = CubeRenderModel.parse(token) else { return nil }
            out[k] = ScheduledMove(base: t.base, amount: t.amount,
                                   time: window[k].time, animStart: window[k].animStart,
                                   isRotation: false, algIndex: window[k].algIndex,
                                   rawIndices: window[k].rawIndices,
                                   chordId: window[k].chordId,
                                   doubleReversed: window[k].doubleReversed)
        }
        let solved = CubeRenderModel.solved()
        let inside = [rotation] + window.map(tokenString) + [invertRotationToken(rotation)]
        let rewritten = out.map(tokenString)
        guard CubeRenderModel.apply(solved, sequence: rewritten) == solved,
              CubeRenderModel.apply(solved, sequence: inside)
                  == CubeRenderModel.apply(solved, sequence: rewritten) else { return nil }
        return out
    }

    private static func invertRotationToken(_ t: String) -> String {
        t.hasSuffix("2") ? t : (t.hasSuffix("'") ? String(t.dropLast()) : t + "'")
    }

    // MARK: Chord grouping

    /// Fuse runs of adjacent, near-simultaneous, disjoint-layer moves into one shared
    /// animation window so they animate concurrently. Order is preserved; only each
    /// member's `animStart`/`time`/`chordId` is rewritten. Rotations never chord.
    static func groupChords(_ moves: [ScheduledMove]) -> [ScheduledMove] {
        guard !moves.isEmpty else { return moves }
        var out = moves
        var cid = 0
        var i = 0
        while i < out.count {
            var group = [i]
            var union = out[i].isRotation ? Set<SIMD3<Int>>() :
                CubeRenderModel.turningLayer(out[i].base)
            var j = i + 1
            while !out[i].isRotation, j < out.count, !out[j].isRotation,
                  abs(out[j].time - out[i].time) <= chordEpsilon {
                let layer = CubeRenderModel.turningLayer(out[j].base)
                if layer.isDisjoint(with: union) {
                    group.append(j)
                    union.formUnion(layer)
                    j += 1
                } else { break }
            }
            if group.count > 1 {
                let animStart = group.map { out[$0].animStart }.min()!
                let time = group.map { out[$0].time }.max()!
                for k in group {
                    out[k].animStart = animStart
                    out[k].time = time
                    out[k].chordId = cid
                }
            } else {
                out[i].chordId = cid
            }
            cid += 1
            i = j
        }
        return out
    }

    // MARK: Minimum-gap spacing

    /// Guarantee every move a visible animation window. The renderer can't begin a
    /// move until the previous chord completes (`stateAt` applies settled moves and
    /// animates only the one active chord), so two consecutive non-parallel moves
    /// whose completion times are closer than `minDuration` render the second one
    /// as an instantaneous "light-speed" flash. This happens when a row's native
    /// notation is a different factorization than the hands' physical moves (no
    /// clean 1:1 mapping) and proportional timing lands two tokens on one clustered
    /// raw pair, and on genuinely fast bursts.
    ///
    /// Members of one chord keep their shared instant (a real slice still lands as a
    /// single simultaneous motion); only the gap BETWEEN chords is widened, and only
    /// when it's too small. Catch-up (`max` against the real time) bounds the drift:
    /// an isolated tight cluster shifts forward by at most a few tens of ms and snaps
    /// straight back to real timing at the next real pause, so pauses and
    /// normal-paced moves are untouched.
    ///
    /// ROTATIONS (regrip keyframes) are re-timed here wholesale: each gets its own
    /// `rotationDuration` window, placed to END right when the next real move's
    /// animation begins (so the regrip reads as the lead-in to the alg it belongs
    /// to) but never starting before the previous chord completes. When the real
    /// pause is shorter than the window, the rotation starts immediately after the
    /// previous chord and the following moves are pushed later by the ordinary
    /// catch-up mechanism above — the animated regrip borrows time rather than
    /// swallowing (or being swallowed by) a too-short pause. A run of consecutive
    /// rotations shares one lookahead so each still gets a full window.
    static func enforceMinGap(_ moves: [ScheduledMove]) -> [ScheduledMove] {
        guard !moves.isEmpty else { return moves }
        var out = moves
        var prevTime = -Double.infinity
        var i = 0
        while i < out.count {
            if out[i].isRotation {
                var r = i
                while r < out.count, out[r].isRotation { r += 1 }
                // Earliest possible start: after the previous chord (or the built
                // placeholder instant when the schedule opens with a rotation).
                var start = prevTime.isFinite ? prevTime : out[i].animStart
                // Anchor the block to finish as the next real move's window opens.
                if r < out.count {
                    start = max(start, out[r].animStart - rotationDuration * Double(r - i))
                }
                for k in i..<r {
                    out[k].animStart = start
                    out[k].time = start + rotationDuration
                    start += rotationDuration
                }
                prevTime = start
                i = r
                continue
            }
            let cid = out[i].chordId
            var j = i
            while j < out.count, out[j].chordId == cid, !out[j].isRotation { j += 1 }
            let realTime = out[i].time            // chord members share this
            let newTime = max(realTime, prevTime + minDuration)
            let shift = newTime - realTime
            for k in i..<j {
                out[k].time = newTime
                out[k].animStart += shift
                // Never open a window under the previous chord/rotation — the
                // renderer can't animate it until that one completes, and a
                // pre-dated start renders as a mid-turn snap.
                if prevTime.isFinite { out[k].animStart = max(out[k].animStart, prevTime) }
            }
            prevTime = newTime
            i = j
        }
        return out
    }

    // MARK: Seeking

    /// The cube state at time `t`, plus any in-flight turns to interpolate. Moves
    /// whose completion time ≤ `t` are fully applied; the one chord currently
    /// animating (`animStart ≤ t < time`) is returned as partial `LayerTurn`s (its
    /// members share the window, so they animate together). An in-flight ROTATION
    /// animates the whole cube, sine-eased (a regrip settles into the new grip
    /// rather than spinning at constant speed); layer moves stay linear. Full
    /// replay from the scramble every call — ≤~90 moves, trivially cheap.
    func stateAt(_ t: Double) -> (state: CubeRenderModel.State,
                                  turning: [CubeRenderModel.LayerTurn]) {
        var state = scramble
        var turning: [CubeRenderModel.LayerTurn] = []
        var activeChord: Int? = nil
        for m in moves {
            if m.time <= t {
                state = CubeRenderModel.apply(state, base: m.base, amount: m.amount)
            } else if m.animStart <= t {
                if activeChord == nil { activeChord = m.chordId }
                guard m.chordId == activeChord else { break }   // next chord not started
                var frac = m.duration > 0 ? min(max((t - m.animStart) / m.duration, 0), 1) : 1
                if m.isRotation { frac = (1 - cos(.pi * frac)) / 2 }   // sine ease-in-out
                turning.append(CubeRenderModel.token(m.base, amount: m.amount,
                                                     frac: frac,
                                                     doubleReversed: m.doubleReversed))
            } else {
                break                        // future move
            }
        }
        return (state, turning)
    }

    /// The fully-applied state at or before `t` with no in-flight turn.
    func settledState(at t: Double) -> CubeRenderModel.State {
        var state = scramble
        for m in moves where m.time <= t {
            state = CubeRenderModel.apply(state, base: m.base, amount: m.amount)
        }
        return state
    }
}
