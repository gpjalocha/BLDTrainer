import Foundation

// MARK: - BLD Pair Generator

struct BLDPairGenerator {

    // MARK: - Permute a 3-cycle onto a CubeState

    /// Apply a corner 3-cycle: buffer -> target1 -> target2 -> buffer
    /// Mirrors JS permuteCycleCorners()
    static func permuteCycleCorners(buffer: String, cycle: String) -> CubeState {
        guard let bufSticker  = StickerMap.corners[buffer],
              let letterMap   = Optional(LetterStickers.letterMap(for: buffer, type: .corner))
        else { return .solved }

        let letters = cycle.map(String.init)
        guard letters.count == 2,
              let s1 = letterMap[letters[0]],
              let s2 = letterMap[letters[1]],
              let st1 = StickerMap.corners[s1],
              let st2 = StickerMap.corners[s2]
        else { return .solved }

        let orbit: [(Int, Int)] = [bufSticker, st1, st2]
        var state = CubeState()
        applyCornerCycle(&state, orbit: orbit)
        return state
    }

    /// Apply an edge 3-cycle: buffer -> target1 -> target2 -> buffer
    /// Mirrors JS permuteCycleEdges()
    static func permuteCycleEdges(buffer: String, cycle: String) -> CubeState {
        guard let bufSticker = StickerMap.edges[buffer],
              let letterMap  = Optional(LetterStickers.letterMap(for: buffer, type: .edge))
        else { return .solved }

        let letters = cycle.map(String.init)
        guard letters.count == 2,
              let s1 = letterMap[letters[0]],
              let s2 = letterMap[letters[1]],
              let st1 = StickerMap.edges[s1],
              let st2 = StickerMap.edges[s2]
        else { return .solved }

        let orbit: [(Int, Int)] = [bufSticker, st1, st2]
        var state = CubeState()
        applyEdgeCycle(&state, orbit: orbit)
        return state
    }

    // MARK: - Cycle application (mirrors JS cornerMultiply / edgesMultiply)

    /// Apply a 3-cycle given as [(pieceIndex, orientationIndex)] triples.
    /// The cycle goes orbit[0] -> orbit[1] -> orbit[2] -> orbit[0].
    private static func applyCornerCycle(_ state: inout CubeState, orbit: [(Int, Int)]) {
        let from = orbit.map { $0.0 }
        let to   = [from[1], from[2], from[0]]
        let ori  = orbit.map { $0.1 }
        let orDelta = [
            (3 - ori[0] + ori[1]) % 3,
            (3 - ori[1] + ori[2]) % 3,
            (3 + ori[0] - ori[2]) % 3
        ]
        var newCp = state.cp
        var newCo = state.co
        for k in 0..<3 {
            newCp[to[k]] = state.cp[from[k]]
            newCo[to[k]] = (state.co[from[k]] + orDelta[k]) % 3
        }
        state.cp = newCp
        state.co = newCo
    }

    private static func applyEdgeCycle(_ state: inout CubeState, orbit: [(Int, Int)]) {
        let from = orbit.map { $0.0 }
        let to   = [from[1], from[2], from[0]]
        let ori  = orbit.map { $0.1 }
        let orDelta = [
            (2 - ori[0] + ori[1]) % 2,
            (2 - ori[1] + ori[2]) % 2,
            (2 + ori[0] - ori[2]) % 2
        ]
        var newEp = state.ep
        var newEo = state.eo
        for k in 0..<3 {
            newEp[to[k]] = state.ep[from[k]]
            newEo[to[k]] = (state.eo[from[k]] + orDelta[k]) % 2
        }
        state.ep = newEp
        state.eo = newEo
    }

    // MARK: - Generate pair list

    /// Generate all valid pairs for a buffer + first target.
    /// Returns array of pair strings like ["AJ", "JA", "AB", "BA", ...]
    static func generatePairs(type: PieceType, buffer: String, firstTarget: String) -> [String] {
        let letterMap = LetterStickers.letterMap(for: buffer, type: type)
        let stickerMap = type == .edge ? StickerMap.edges : StickerMap.corners

        // Piece indices to ignore: buffer piece + first target piece + earlier buffers
        var ignoreIndices: Set<Int> = []

        if let bufSticker = stickerMap[buffer] {
            ignoreIndices.insert(bufSticker.0)
        }
        if let ft = letterMap[firstTarget], let ftSticker = stickerMap[ft] {
            ignoreIndices.insert(ftSticker.0)
        }

        // For edges: also ignore earlier buffers in float order (piece-based match — the
        // buffer string may be stored in any orientation)
        if type == .edge {
            let floatOrder = Array(BLDBuffers.edges.dropFirst())  // float buffers after the main
            if let bufPiece = stickerMap[buffer]?.0,
               let bufIdx = floatOrder.firstIndex(where: { stickerMap[$0]?.0 == bufPiece }) {
                for i in 0..<bufIdx {
                    if let s = stickerMap[floatOrder[i]] {
                        ignoreIndices.insert(s.0)
                    }
                }
            }
        }

        // Collect valid letters (piece indices not in ignoreIndices)
        let reverseMap = LetterStickers.reverseLetterMap(for: buffer, type: type)
        var validLetters: [String] = []
        for (stickerName, sticker) in stickerMap {
            if !ignoreIndices.contains(sticker.0),
               let letter = reverseMap[stickerName] {
                if !validLetters.contains(letter) {
                    validLetters.append(letter)
                }
            }
        }

        // Generate pairs: [firstTarget + letter, letter + firstTarget]
        var pairs: [String] = []
        for letter in validLetters {
            pairs.append(firstTarget + letter)
            pairs.append(letter + firstTarget)
        }
        return pairs.shuffled()
    }

    /// Generate all pairs for marathon mode (no first target restriction), randomly picking
    /// `count` of them. Use `marathonPool(type:buffer:)` when the caller wants to choose
    /// which ones itself (see `TrainingConfig.MarathonPriority`).
    static func generateAllPairs(type: PieceType, buffer: String, count: Int) -> [String] {
        Array(marathonPool(type: type, buffer: buffer).shuffled().prefix(count))
    }

    /// Every valid marathon pair for this buffer, in generation order (no shuffle, no limit).
    static func marathonPool(type: PieceType, buffer: String) -> [String] {
        let letterMap = LetterStickers.letterMap(for: buffer, type: type)
        let stickerMap = type == .edge ? StickerMap.edges : StickerMap.corners

        var ignoreIndices: Set<Int> = []
        if let bufSticker = stickerMap[buffer] {
            ignoreIndices.insert(bufSticker.0)
        }
        if type == .edge {
            let floatOrder = Array(BLDBuffers.edges.dropFirst())  // float buffers after the main
            if let bufPiece = stickerMap[buffer]?.0,
               let bufIdx = floatOrder.firstIndex(where: { stickerMap[$0]?.0 == bufPiece }) {
                for i in 0..<bufIdx {
                    if let s = stickerMap[floatOrder[i]] { ignoreIndices.insert(s.0) }
                }
            }
        }

        let reverseMap = LetterStickers.reverseLetterMap(for: buffer, type: type)
        var validLetters: [String] = []
        for (stickerName, sticker) in stickerMap {
            if !ignoreIndices.contains(sticker.0),
               let letter = reverseMap[stickerName],
               !validLetters.contains(letter) {
                validLetters.append(letter)
            }
        }

        var pairs: [String] = []
        for fe in validLetters {
            for se in validLetters {
                if let fSticker = stickerMap[letterMap[fe] ?? ""],
                   let sSticker = stickerMap[letterMap[se] ?? ""],
                   !ignoreIndices.contains(fSticker.0),
                   !ignoreIndices.contains(sSticker.0),
                   fSticker.0 != sSticker.0 {
                    pairs.append(fe + se)
                }
            }
        }
        return pairs
    }

    // MARK: - LTCT

    /// Build the expected CubeState for one LTCT case.
    /// Mirrors JS LTCT() with buffer=UFR(0) and edgeSwap=UF(1)↔UR(0).
    /// - targetIdx:  corner piece index of the last target (1-7)
    /// - twistIdx:   corner piece index of the twisted corner (1-7, ≠ targetIdx)
    /// - twistDir:   1 = CW twist on twist corner, 2 = CCW
    /// - targetTwist: orientation of the target corner in the solved state (0/1/2)
    static func ltctState(targetIdx: Int, twistIdx: Int, twistDir: Int, targetTwist: Int) -> CubeState? {
        guard targetIdx != twistIdx,
              let sticker0 = StickerMap.cornersRev[targetTwist]?[targetIdx],
              let letter0  = LetterStickers.cornersToLetter[sticker0],
              let sticker1 = StickerMap.cornersRev[(3 - twistDir) % 3]?[twistIdx],
              let letter1  = LetterStickers.cornersToLetter[sticker1]
        else { return nil }

        var state = CubeState()
        // Swap UF(1) ↔ UR(0) — the edge parity that always accompanies LTCT
        state.ep[0] = 1; state.ep[1] = 0
        // Swap buffer(0) ↔ target corner
        state.cp[0] = targetIdx; state.cp[targetIdx] = 0
        // Corner orientations
        state.co[0]         = (6 - targetTwist - twistDir) % 3
        state.co[targetIdx] = targetTwist
        state.co[twistIdx]  = twistDir
        return state
    }

    struct LTCTCase {
        let pair: String
        let state: CubeState
        let subset: String  // "UU", "UD", "DU", "DD"
    }

    /// Generate all LTCT cases for UFR buffer, optionally filtered by subset.
    static func generateLTCTCases(subsets: Set<String>? = nil) -> [LTCTCase] {
        var seen = Set<String>()
        var result: [LTCTCase] = []
        for i in 1..<8 {
            for j in 1..<8 where j != i {
                for twistDir in 1...2 {
                    for targetTwist in 0...2 {
                        guard let state = ltctState(targetIdx: i, twistIdx: j, twistDir: twistDir, targetTwist: targetTwist) else { continue }
                        let subset = (i <= 3 ? "U" : "D") + (j <= 3 ? "U" : "D")
                        if let filter = subsets, !filter.contains(subset) { continue }
                        // Derive letter pair
                        guard let s0 = StickerMap.cornersRev[targetTwist]?[i],
                              let l0 = LetterStickers.cornersToLetter[s0],
                              let s1 = StickerMap.cornersRev[(3 - twistDir) % 3]?[j],
                              let l1 = LetterStickers.cornersToLetter[s1]
                        else { continue }
                        let pair = l0 + l1
                        guard !seen.contains(pair) else { continue }
                        seen.insert(pair)
                        result.append(LTCTCase(pair: pair, state: state, subset: subset))
                    }
                }
            }
        }
        return result
    }

    // MARK: - T2C (twisted 2-corner)

    struct T2CCase {
        /// THREE canonical letters: the two swapped corners' stickers, then the UFR sticker that
        /// names the buffer's twist ("ADY"). This is the STORED identity only; on screen the case
        /// is labeled by the targets it is memorized as (`t2cTargets`, "CAI").
        let pair: String
        let state: CubeState
        let subset: String  // "UU", "UD", "DD" — layers of the two swapped corners (unordered)
    }

    /// Every T2C case: the UF-UR swap plus two non-buffer corners swapped, with the buffer (UFR)
    /// home but twisted — what is left when corners end on a twisted buffer and one unsolved
    /// swap. C(7,2) × 3 × 2 = 126 cases, exactly the 126 of blddb's 378 "ltct" cases whose
    /// twisted corner is the buffer (`generateLTCTCases` is the other 252).
    ///
    /// Same conventions as `ltctState`: the first corner is shot from its home sticker to
    /// `cornersRev[targetTwist][j]`, and the buffer's twist is named by its shooting target
    /// `cornersRev[(3 - twistDir) % 3][0]` — which is also how blddb letters these cases.
    static func generateT2CCases(subsets: Set<String>? = nil) -> [T2CCase] {
        var result: [T2CCase] = []
        func letter(_ piece: Int, _ ori: Int) -> String? {
            StickerMap.cornersRev[ori]?[piece].flatMap { LetterStickers.cornersToLetter[$0] }
        }
        for i in 1..<8 {
            for j in (i + 1)..<8 {
                let subset = (i <= 3 ? "U" : "D") + (j <= 3 ? "U" : "D")
                if let filter = subsets, !filter.contains(subset) { continue }
                for targetTwist in 0...2 {
                    for twistDir in 1...2 {
                        guard let from = letter(i, 0), let to = letter(j, targetTwist),
                              let twist = letter(0, (3 - twistDir) % 3) else { continue }
                        result.append(T2CCase(pair: from + to + twist,
                                              state: t2cState(i, j, targetTwist: targetTwist,
                                                              twistDir: twistDir),
                                              subset: subset))
                    }
                }
            }
        }
        return result
    }

    private static func t2cState(_ i: Int, _ j: Int, targetTwist: Int, twistDir: Int) -> CubeState {
        var state = CubeState()
        state.ep[0] = 1; state.ep[1] = 0
        state.cp[i] = j; state.cp[j] = i
        state.co[0] = twistDir
        state.co[j] = targetTwist
        state.co[i] = (6 - targetTwist - twistDir) % 3
        return state
    }

    /// The three stickers a T2C is memorized as: shoot the buffer to the first corner, then to
    /// the second, then back to the first at another sticker — UBR → UBL → BRU is "CAI". In alg
    /// terms the comm to the first two followed by the parity to the third.
    ///
    /// Any of the six stickers of the two corners could start the cycle. The one that does is the
    /// user's own floating buffer when one is involved (shot from the sticker they declared),
    /// otherwise the first corner in piece order (U layer before D), from its U/D sticker.
    ///
    /// With the lead at orientation `a`, composing comm(lead, b) with parity(c) leaves
    /// `co[other] = b − a` and `co[buffer] = a − c`, hence the two lines below.
    static func t2cTargets(_ state: CubeState, buffer: Int = 0) -> [String]? {
        let swapped = (0..<8).filter { state.cp[$0] != $0 }
            .sorted { rank($0) < rank($1) }
        guard swapped.count == 2, let lead = swapped.first, let other = swapped.last,
              state.co[buffer] != 0 else { return nil }
        let from = BLDBuffers.shootingSticker(ofPiece: lead, type: .corner)
        let second = StickerMap.cornersRev[(from.ori + state.co[other]) % 3]?[other]
        let third = StickerMap.cornersRev[(from.ori + 3 - state.co[buffer]) % 3]?[lead]
        guard let second, let third else { return nil }
        return [from.name, second, third]

        func rank(_ piece: Int) -> Int {
            BLDBuffers.rank(ofPiece: piece, type: .corner) ?? BLDBuffers.corners.count + piece
        }
    }

    /// The letters of `t2cTargets` for a stored T2C pair.
    private static func t2cLabelLetters(_ pair: String) -> [String]? {
        let stickers = pair.map { LetterStickers.corners[String($0)].flatMap { StickerMap.corners[$0] } }
        guard stickers.count == 3, let i = stickers[0], let j = stickers[1], let twist = stickers[2],
              i.0 != j.0 else { return nil }
        let state = t2cState(i.0, j.0, targetTwist: j.1, twistDir: (3 - twist.1) % 3)
        let letters = t2cTargets(state)?.compactMap { LetterStickers.cornersToLetter[$0] }
        return letters?.count == 3 ? letters : nil
    }

    // MARK: - Corner 3-Twist

    struct Corner3TwistCase {
        let pair: String
        let state: CubeState
        let subset: String  // "UU", "UD", "DD" — layers of the two non-buffer corners
    }

    /// Build the CubeState for a corner 3-twist case.
    /// Mirrors JS corner3twist(): buffer (index 0) + indices i and j all get co = twistDir.
    /// - cornerIndices: two corner piece indices (1-7), both different
    /// - twistDir: 1 (CW on all three) or 2 (CCW on all three)
    static func corner3TwistState(cornerIndices: (Int, Int), twistDir: Int) -> CubeState? {
        let (i, j) = cornerIndices
        guard i != j, i >= 1, i <= 7, j >= 1, j <= 7 else { return nil }
        var state = CubeState()
        state.co[0] = twistDir   // buffer piece (UFR = index 0)
        state.co[i] = twistDir
        state.co[j] = twistDir
        return state
    }

    /// Generate all corner 3-twist cases for UFR buffer, optionally filtered by subset
    /// ("UU"/"UD"/"DD" — layers of the two non-buffer corners; index-ordered so no "DU").
    /// Mirrors JS generatePairs3Twists().
    static func generateCorner3TwistCases(subsets: Set<String>? = nil) -> [Corner3TwistCase] {
        var result: [Corner3TwistCase] = []
        for i in 1..<8 {
            for j in (i+1)..<8 {
                let subset = (i <= 3 ? "U" : "D") + (j <= 3 ? "U" : "D")
                if let filter = subsets, !filter.contains(subset) { continue }
                for twistDir in 1...2 {
                    guard let state = corner3TwistState(cornerIndices: (i, j), twistDir: twistDir) else { continue }
                    // Pair label: sticker at orientation (3-twistDir) for each index, looked up as a letter
                    let oriForLabel = (3 - twistDir) % 3
                    guard let s0 = StickerMap.cornersRev[oriForLabel]?[i],
                          let l0 = LetterStickers.cornersToLetter[s0],
                          let s1 = StickerMap.cornersRev[oriForLabel]?[j],
                          let l1 = LetterStickers.cornersToLetter[s1]
                    else { continue }
                    result.append(Corner3TwistCase(pair: l0 + l1, state: state, subset: subset))
                }
            }
        }
        return result
    }

    // MARK: - Corner 2-Twist (one corner CW + one CCW, solvable as a single alg)

    struct Corner2TwistCase {
        let pair: String
        let state: CubeState
        let subset: String  // "UU", "UD", "DD" — layers of the two corners (order-free, no "DU")
    }

    /// Label letter for a corner twisted in place by `twistDir` (co value: 1 = CW, 2 = CCW):
    /// `cornersRev[(3-twistDir)%3][index]` — the same shooting-target convention the 3-twist
    /// labels use (NOT the position of the U/D sticker, which would be `cornersRev[twistDir]`).
    /// The buffer (UFR, index 0) is the exception: always its own UFR letter, "_" if undefined.
    static func corner2TwistLetter(cornerIndex: Int, twistDir: Int) -> String {
        let sticker = cornerIndex == 0 ? "UFR" : StickerMap.cornersRev[3 - twistDir]?[cornerIndex]
        return sticker.flatMap { LetterStickers.cornersToLetter[$0] } ?? "_"
    }

    /// All C(8,2) × 2 = 56 corner 2-twist cases: for each unordered pair of corners, one case
    /// per assignment of the CW/CCW directions, optionally filtered by subset. Pair label
    /// follows piece-index order (buffer UFR is index 0, so it naturally leads when involved);
    /// the subset is likewise index-ordered, so U always precedes D (corner indices 0–3 are
    /// the U layer).
    static func generateCorner2TwistCases(subsets: Set<String>? = nil) -> [Corner2TwistCase] {
        var result: [Corner2TwistCase] = []
        for i in 0..<8 {
            for j in (i + 1)..<8 {
                let subset = (i <= 3 ? "U" : "D") + (j <= 3 ? "U" : "D")
                if let filter = subsets, !filter.contains(subset) { continue }
                for (di, dj) in [(1, 2), (2, 1)] {
                    var state = CubeState()
                    state.co[i] = di
                    state.co[j] = dj
                    let pair = corner2TwistLetter(cornerIndex: i, twistDir: di)
                             + corner2TwistLetter(cornerIndex: j, twistDir: dj)
                    result.append(Corner2TwistCase(pair: pair, state: state, subset: subset))
                }
            }
        }
        return result
    }

    // MARK: - Edge Twist (two flipped edges)

    struct EdgeTwistCase {
        let pair: String
        let state: CubeState
    }

    /// Label letter for a flipped edge: the letter of its oriented-side sticker — the U sticker
    /// for U-layer edges, the D sticker for D-layer edges, the F/B sticker for E-slice edges.
    /// Those are exactly the orientation-0 stickers in StickerMap. "_" if the scheme has no
    /// letter for that sticker.
    static func edgeTwistLetter(edgeIndex: Int) -> String {
        StickerMap.edgesRev[0]?[edgeIndex].flatMap { LetterStickers.edgesToLetter[$0] } ?? "_"
    }

    /// All C(12,2) = 66 edge twist cases (two edges flipped in place). The buffer (UF) leads
    /// the pair label when involved; otherwise piece-index order.
    static func generateEdgeTwistCases() -> [EdgeTwistCase] {
        let bufferIndex = StickerMap.edges["UF"]?.0 ?? 1
        var result: [EdgeTwistCase] = []
        for i in 0..<12 {
            for j in (i + 1)..<12 {
                var state = CubeState()
                state.eo[i] = 1
                state.eo[j] = 1
                let (a, b) = j == bufferIndex ? (j, i) : (i, j)
                result.append(EdgeTwistCase(pair: edgeTwistLetter(edgeIndex: a)
                                                + edgeTwistLetter(edgeIndex: b),
                                            state: state))
            }
        }
        return result
    }

    // MARK: - Case label letters (display only)

    /// The letters a case is LABELED with, derived from its canonical stored pair.
    ///
    /// Two case types are memorized with letters the stored pair doesn't spell out. Both are
    /// pure presentation — the stored pair stays the case's identity (`TimesStorage` keys, the
    /// menu's selection sets), so nothing here needs a data migration:
    /// - **LTCT** carries a third letter: the twisted corner's own oriented (U/D) sticker. The
    ///   blinder memorizes three targets — the last corner target, then the two that twist the
    ///   last corner in place — and the third is always that corner's home sticker ("AJ" with
    ///   J = FLU is executed as A, J, then B = UFL).
    /// - A **corner 2-twist involving the buffer** is memorized as the two targets on the ONE
    ///   other corner (where its U/D facelet sits, then where it belongs), never as
    ///   "buffer + corner": the stored "X…" pair displays as "…<home letter>" ("XJ" → "JB").
    ///   The buffer's own twist is implied — it is whatever the other corner's isn't.
    ///
    /// - A **T2C** is memorized as three targets (`t2cTargets`): the stored "AIY" displays as
    ///   "CAI", its memo word looked up by the first two ("Cab I").
    ///
    /// Returns the (possibly rewritten) two-letter pair plus an optional extra letter.
    static func labelLetters(forPair pair: String, type: PieceType) -> (pair: String, extra: String?) {
        switch type {
        case .ltct:
            guard pair.count == 2, let last = pair.last else { return (pair, nil) }
            return (pair, cornerHomeLetter(forLetter: String(last)))
        case .t2c:
            guard let letters = t2cLabelLetters(pair) else { return (pair, nil) }
            return (letters[0] + letters[1], letters[2])
        case .corner2Twist:
            return (corner2TwistLabelPair(pair) ?? pair, nil)
        default:
            return (pair, nil)
        }
    }

    /// The canonical letter of the U/D sticker of the corner a letter names — i.e. the
    /// orientation-0 facelet of that letter's piece, where its U/D sticker belongs.
    static func cornerHomeLetter(forLetter letter: String) -> String? {
        guard let sticker = LetterStickers.corners[letter],
              let piece = StickerMap.corners[sticker]?.0,
              let home = StickerMap.cornersRev[0]?[piece]
        else { return nil }
        return LetterStickers.cornersToLetter[home]
    }

    /// A buffer-involving 2-twist pair rewritten as the two targets on the non-buffer corner.
    /// nil when the pair's leading letter isn't the buffer piece (nothing to rewrite).
    private static func corner2TwistLabelPair(_ pair: String) -> String? {
        let letters = pair.map(String.init)
        guard letters.count == 2,
              let bufferSticker = LetterStickers.corners[letters[0]],
              StickerMap.corners[bufferSticker]?.0 == 0,
              let home = cornerHomeLetter(forLetter: letters[1])
        else { return nil }
        return letters[1] + home
    }

    // MARK: - Parity

    /// Mental-swap options per solve order. CEEC parity leaves the corner buffer swapped with
    /// a last corner target plus two edges swapped (the mental swap); ECCE is the mirror —
    /// edge buffer ↔ last edge target plus two corners swapped. All swap stickers are the
    /// U-face ones, so the swap itself never carries orientation.
    static func paritySwapOptions(for order: SolveOrder) -> [String] {
        switch order {
        case .ceec: return ["UF-UR", "UL-UB", "UR-UL", "UF-UB", "UF-UL", "UB-UR"]
        case .ecce: return ["UFR-UBR", "UFR-UBL", "UFR-UFL", "UFL-UBR", "UBR-UBL", "UFL-UBL"]
        }
    }

    /// Buffers eligible for parity training: the piece type that ENDS on the last target —
    /// corners for CEEC, edges for ECCE. All the user's declared buffers of that type.
    static func parityBufferOptions(for order: SolveOrder) -> [String] {
        order == .ceec ? BLDBuffers.corners : BLDBuffers.edges
    }

    struct ParityCase {
        let letter: String   // single letter — parity has exactly one last target
        let state: CubeState
    }

    /// Two-sticker swap: the piece under sticker `a` lands where sticker `b` points and vice
    /// versa. Same orientation-delta convention as `applyCornerCycle` reduced to a 2-cycle.
    private static func applyCornerSwap(_ state: inout CubeState, a: (Int, Int), b: (Int, Int)) {
        state.cp[b.0] = a.0
        state.co[b.0] = (b.1 - a.1 + 3) % 3
        state.cp[a.0] = b.0
        state.co[a.0] = (a.1 - b.1 + 3) % 3
    }

    private static func applyEdgeSwap(_ state: inout CubeState, a: (Int, Int), b: (Int, Int)) {
        state.ep[b.0] = a.0
        state.eo[b.0] = (b.1 - a.1 + 2) % 2
        state.ep[a.0] = b.0
        state.eo[a.0] = (a.1 - b.1 + 2) % 2
    }

    /// Build the CubeState for one parity case. `swap` is a "UF-UR" / "UFR-UBR" style token
    /// from `paritySwapOptions(for:)`; `letter` is the single last-target letter, valid for
    /// `buffer` (i.e. in `LetterStickers.letterMap` for the order's buffer piece type).
    static func parityState(order: SolveOrder, buffer: String, swap: String,
                            letter: String) -> CubeState? {
        let parts = swap.split(separator: "-").map(String.init)
        guard parts.count == 2 else { return nil }
        var state = CubeState()
        switch order {
        case .ceec:
            guard let buf = StickerMap.corners[buffer],
                  let targetName = LetterStickers.letterMap(for: buffer, type: .corner)[letter],
                  let target = StickerMap.corners[targetName],
                  let e1 = StickerMap.edges[parts[0]],
                  let e2 = StickerMap.edges[parts[1]]
            else { return nil }
            applyCornerSwap(&state, a: buf, b: target)
            applyEdgeSwap(&state, a: e1, b: e2)
        case .ecce:
            guard let buf = StickerMap.edges[buffer],
                  let targetName = LetterStickers.letterMap(for: buffer, type: .edge)[letter],
                  let target = StickerMap.edges[targetName],
                  let c1 = StickerMap.corners[parts[0]],
                  let c2 = StickerMap.corners[parts[1]]
            else { return nil }
            applyEdgeSwap(&state, a: buf, b: target)
            applyCornerSwap(&state, a: c1, b: c2)
        }
        return state
    }

    /// All parity cases for a buffer + mental swap, one per valid single-letter last target,
    /// sorted by letter.
    static func generateParityCases(order: SolveOrder, buffer: String, swap: String) -> [ParityCase] {
        let type: PieceType = order == .ceec ? .corner : .edge
        let letters = LetterStickers.letterMap(for: buffer, type: type).keys.sorted()
        return letters.compactMap { letter in
            parityState(order: order, buffer: buffer, swap: swap, letter: letter)
                .map { ParityCase(letter: letter, state: $0) }
        }
    }

    static func expectedState(type: PieceType, buffer: String, pair: String) -> CubeState? {
        guard pair.count == 2 else { return nil }
        switch type {
        case .corner: return permuteCycleCorners(buffer: buffer, cycle: pair)
        case .edge:   return permuteCycleEdges(buffer: buffer, cycle: pair)
        case .ltct, .t2c, .corner3Twist, .corner2Twist, .edgeTwist, .parity:
            return nil  // generated via dedicated case generators
        }
    }

    /// Returns expected states for an array of pairs.
    static func expectedStates(type: PieceType, buffer: String, pairs: [String]) -> [CubeState] {
        pairs.compactMap { expectedState(type: type, buffer: buffer, pair: $0) }
    }

    /// The case state behind every one of `pairs`, keyed by the pair — the identity both the
    /// blddb case→algs index and `UserAlgStore` use (via `AlgDatabase.stateKey`).
    ///
    /// Built in ONE pass per call: the case-table generators each produce their whole case
    /// list, so asking them per pair is quadratic. `buffer` is the `TimesStorage` buffer axis,
    /// i.e. for parity the combined "<buffer> <swap>" key — whose solve order is recovered
    /// from the buffer name's length (3 = corner buffer = CEEC), the same trick
    /// `DisplayLetters.forCategory` uses.
    static func caseStates(category: String, buffer: String,
                           pairs: [String]) -> [String: CubeState] {
        switch category {
        case "corners BLD":
            return pairs.reduce(into: [:]) { $0[$1] = expectedState(type: .corner, buffer: buffer, pair: $1) }
        case "edges BLD":
            return pairs.reduce(into: [:]) { $0[$1] = expectedState(type: .edge, buffer: buffer, pair: $1) }
        case "LTCT":
            return generateLTCTCases().reduce(into: [:]) { $0[$1.pair] = $1.state }
        case "T2C":
            return generateT2CCases().reduce(into: [:]) { $0[$1.pair] = $1.state }
        case "corners BLD 3-twists":
            return generateCorner3TwistCases().reduce(into: [:]) { $0[$1.pair] = $1.state }
        case "corners BLD 2-twists":
            return generateCorner2TwistCases().reduce(into: [:]) { $0[$1.pair] = $1.state }
        case "edges BLD twists":
            return generateEdgeTwistCases().reduce(into: [:]) { $0[$1.pair] = $1.state }
        case "parity":
            let parts = buffer.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return [:] }
            let order: SolveOrder = parts[0].count == 3 ? .ceec : .ecce
            return generateParityCases(order: order, buffer: parts[0], swap: parts[1])
                .reduce(into: [:]) { $0[$1.letter] = $1.state }
        default:
            return [:]
        }
    }
}
