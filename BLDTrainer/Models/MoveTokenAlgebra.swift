import Foundation

// MARK: - MoveTokenAlgebra
//
// Same-axis layer arithmetic and center-drift bookkeeping for single move tokens
// (outer faces, slices M/E/S, wides r/l/u/d/f/b, rotations x/y/z), built directly
// on `CubeRenderModel.moveDef` so the algebra can never disagree with the 3D
// player's geometry. Pure logic — no SwiftUI, unit- and smoke-testable.
//
// Powers the seam-cancellation display in `SolveAnalysisView`: the analyzer cancels
// OUTER moves at an alg seam (they're what the hardware reports), but the db alg's
// edge token can be a slice or wide — removing the cancelled moves from the display
// then needs real layer algebra (`M · R' = r'`, `R · l' = x`, `S' · B F' = z'`),
// plus a face relabel when the alg's own slices drifted the hardware frame away
// from the notation frame. Same-face merging alone appended bogus tokens the hands
// never turned (`… U M R'` / `R l' U …`), which also broke the 3D player's
// token↔timestamp mapping for those rows.

enum MoveTokenAlgebra {

    // MARK: - Tokens as layer-turn vectors

    /// A token reduced to its axis plus the quarter turns (mod 4, measured in the
    /// axis-POSITIVE direction: R / U / F) of its three layers, ordered
    /// [positive outer, middle, negative outer]. All layers on one axis commute, so
    /// two same-axis tokens compose by adding vectors.
    struct Token: Equatable {
        let axis: Axis
        let vec: [Int]      // 3 entries, each 0...3
    }

    /// Layer coordinates along the axis matching `vec`'s order.
    private static let layerCoords = [1, 0, -1]

    static func parse(_ token: String) -> Token? {
        guard let t = CubeRenderModel.parse(token),
              let def = CubeRenderModel.moveDef(t.base) else { return nil }
        let q = ((def.sign * t.amount) % 4 + 4) % 4
        return Token(axis: def.axis, vec: layerCoords.map { def.inLayer($0) ? q : 0 })
    }

    private static func key(_ t: Token) -> Int {
        ((t.axis.rawValue * 4 + t.vec[0]) * 4 + t.vec[1]) * 4 + t.vec[2]
    }

    /// (axis, vec) → the unique single token producing it, over every base × {1,2,3}.
    private static let singleTokens: [Int: String] = {
        var out: [Int: String] = [:]
        for base in CubeRenderModel.allBases {
            for suffix in ["", "2", "'"] {
                let name = String(base) + suffix
                if let t = parse(name) { out[key(t)] = name }
            }
        }
        return out
    }()

    enum Combined: Equatable {
        case identity
        case single(String)
    }

    /// `a` then `b` as one token, when both parse to the SAME axis and their layer
    /// sum is expressible as a single token (or nothing). nil = different axes,
    /// unparseable, or the sum needs more than one token.
    static func combine(_ a: String, _ b: String) -> Combined? {
        guard let ta = parse(a), let tb = parse(b), ta.axis == tb.axis else { return nil }
        let sum = zip(ta.vec, tb.vec).map { ($0 + $1) % 4 }
        if sum == [0, 0, 0] { return .identity }
        guard let t = singleTokens[key(Token(axis: ta.axis, vec: sum))] else { return nil }
        return .single(t)
    }

    static func isRotation(_ token: String) -> Bool {
        token.first.map { "xyz".contains($0) } ?? false
    }

    // MARK: - Drift face map (notation face → hardware face)

    private static let faceChars: [Character] = ["U", "R", "F", "D", "L", "B"]
    private static let identityMap: [Character: Character] =
        Dictionary(uniqueKeysWithValues: faceChars.map { ($0, $0) })

    private static let normalByFace: [Character: SIMD3<Int>] = [
        "U": SIMD3(0, 1, 0), "D": SIMD3(0, -1, 0),
        "R": SIMD3(1, 0, 0), "L": SIMD3(-1, 0, 0),
        "F": SIMD3(0, 0, 1), "B": SIMD3(0, 0, -1),
    ]
    private static let faceByNormal: [SIMD3<Int>: Character] =
        Dictionary(uniqueKeysWithValues: normalByFace.map { ($1, $0) })

    /// Where each face's CONTENT lands after one CW quarter rotation about `axis`
    /// (the geometric source of truth: `CubeRenderModel.rotateQuarterCW`).
    private static func quarterContentMap(_ axis: Axis) -> [Character: Character] {
        var out: [Character: Character] = [:]
        for (c, n) in normalByFace {
            out[c] = faceByNormal[CubeRenderModel.rotateQuarterCW(n, axis)]
        }
        return out
    }

    /// `outer ∘ inner` — apply `inner` first.
    private static func compose(_ outer: [Character: Character],
                                _ inner: [Character: Character]) -> [Character: Character] {
        var out: [Character: Character] = [:]
        for f in faceChars { out[f] = outer[inner[f] ?? f] ?? f }
        return out
    }

    /// All drift maps are permutations of the 6 faces.
    static func inverted(_ map: [Character: Character]) -> [Character: Character] {
        Dictionary(uniqueKeysWithValues: map.map { ($1, $0) })
    }

    /// After `tokens`, the core (center spider) has rotated by every slice/wide/rotation
    /// quarter in the sequence: turning the face the NOTATION calls `f` is reported by
    /// the hardware as face `map[f]`. A token's drift is its MIDDLE-layer component (the
    /// centers ride the middle slice), so outer-only sequences map to identity.
    /// Equivalent check (tested): `map[f]` == the center sticker sitting at position `f`
    /// after applying `tokens` in `CubeRenderModel`.
    static func driftFaceMap(of tokens: [String]) -> [Character: Character] {
        var map = identityMap
        for tok in tokens {
            guard let t = parse(tok) else { continue }
            let m = t.vec[1]
            guard m != 0 else { continue }
            let step = quarterContentMap(t.axis)
            var d = identityMap
            for _ in 0..<((4 - m) % 4) { d = compose(d, step) }   // φ_token = content-map⁻ᵐ
            map = compose(map, d)   // later tokens innermost: φ(f) = φ_prev(φ_token(f))
        }
        return map
    }

    /// An OUTER move token with its face substituted through `map` (rotations preserve
    /// handedness, so the power carries over unchanged). Unknown faces pass through.
    static func relabel(_ move: String, through map: [Character: Character]) -> String {
        guard let f = move.first, let g = map[f] else { return move }
        return String(g) + move.dropFirst()
    }

    // MARK: - Seam merging (display)

    /// tokens ← tokens · move: merge into the last token when the algebra allows (a
    /// same-axis layer sum that reads as one token — `M · R' = r'`; an exact cancel
    /// removes it), else append.
    static func mergeIntoEnd(_ tokens: inout [String], _ move: String) {
        if let last = tokens.last, let c = combine(last, move) {
            switch c {
            case .identity:      tokens.removeLast()
            case .single(let t): tokens[tokens.count - 1] = t
            }
        } else {
            tokens.append(move)
        }
    }

    /// tokens ← move · tokens: same, into the first token.
    static func mergeIntoFront(_ tokens: inout [String], _ move: String) {
        if let first = tokens.first, let c = combine(move, first) {
            switch c {
            case .identity:      tokens.removeFirst()
            case .single(let t): tokens[0] = t
            }
        } else {
            tokens.insert(move, at: 0)
        }
    }

    /// Inverse of one outer move token.
    private static func invert(_ move: String) -> String {
        move.hasSuffix("'") ? String(move.dropLast())
            : move.hasSuffix("2") ? move
            : move + "'"
    }

    /// A matched db alg's tokens with the analyzer's seam cancellations applied — only
    /// what the hands actually turned at this row. `trailingCancel`/`leadingCancel` are
    /// the analyzer's cancelParts: outer moves in the HARDWARE frame that the split
    /// appended to this alg (trailing) / prepended inverted to it (leading). Removing
    /// the trailing cancel first relabels each move back into the notation frame
    /// through the alg's own accumulated drift (after `R U S`, the hardware's `U'` is
    /// the notation's `R'`); the leading cancel sits BEFORE the alg, where the notation
    /// frame and the hardware frame coincide.
    static func applySeams(displayAlg: String,
                           leadingCancel: [String], applyLeading: Bool,
                           trailingCancel: [String], applyTrailing: Bool) -> [String] {
        var tokens = displayAlg.split(separator: " ").map(String.init)
        if applyTrailing, !trailingCancel.isEmpty {
            let toNotation = inverted(driftFaceMap(of: tokens))
            for m in trailingCancel.reversed() {
                mergeIntoEnd(&tokens, relabel(invert(m), through: toNotation))
            }
        }
        if applyLeading, !leadingCancel.isEmpty {
            for m in leadingCancel.reversed() { mergeIntoFront(&tokens, m) }
        }
        return tokens
    }

    /// Cross-seam residue: after both sides of one cancelled seam were merged, the
    /// first alg's last token and the next alg's first token can still be two halves
    /// of ONE physical move (`… r'` + `x …` = a single `L'`) or a pure regrip pair
    /// (`… z'` + `z …` = nothing at all). Combine them ONLY when a whole-cube rotation
    /// is involved — a rotation is zero physical moves, pure frame bookkeeping. Two
    /// plain content tokens stay separate: they were two real hand moves, and merging
    /// them would cancel more than the analyzer found. A combined content token lands
    /// on the non-rotation side, so each row's tokens keep covering that row's raw
    /// events. nil = nothing to combine (leave both rows as they are).
    ///
    /// `tailSkip`/`headSkip` let the residue tokens sit BEHIND re-inserted
    /// corrected-mistake moves (a row rendered as `[R'] [R] x U' …` — the taken-back
    /// pair the user turned before starting the alg): the two boundary tokens are then
    /// `tail[count-1-tailSkip]` and `head[headSkip]`. Crossing is allowed only when the
    /// skipped tokens compose to IDENTITY, which is exactly what a taken-back mistake
    /// is — the merged token then reproduces the same state at the same physical move
    /// count, wherever in the pair it is drawn. Without this, a mistake at the start of
    /// an alg left the whole seam uncombined and the reconstruction showed the
    /// bookkeeping rotations raw (`… x' | R' R x …`).
    static func combineSeamResidue(tail: [String], head: [String],
                                   tailSkip: Int = 0, headSkip: Int = 0)
        -> (tail: [String], head: [String])? {
        let ti = tail.count - 1 - tailSkip
        let hi = headSkip
        guard ti >= 0, hi < head.count,
              isIdentity(Array(tail.suffix(tailSkip)) + Array(head.prefix(headSkip)))
        else { return nil }
        let ta = tail[ti], hb = head[hi]
        guard isRotation(ta) || isRotation(hb),
              let c = combine(ta, hb) else { return nil }
        var newTail = tail, newHead = head
        switch c {
        case .identity:
            newTail.remove(at: ti); newHead.remove(at: hi)
        case .single(let t):
            if isRotation(ta), !isRotation(hb) {
                newTail.remove(at: ti); newHead[hi] = t
            } else {
                newTail[ti] = t; newHead.remove(at: hi)
            }
        }
        return (newTail, newHead)
    }

    /// Does this token sequence do nothing at all to the cube? (An empty sequence does.)
    static func isIdentity(_ tokens: [String]) -> Bool {
        guard !tokens.isEmpty else { return true }
        let solved = CubeRenderModel.solved()
        return CubeRenderModel.apply(solved, sequence: tokens) == solved
    }
}
