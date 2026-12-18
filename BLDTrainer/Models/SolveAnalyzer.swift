import Foundation

// MARK: - Result types

enum AlgType: Equatable {
    // `letters` are in the user's DISPLAY scheme (DisplayLetters) — analysis output is pure
    // presentation, never stored, so it labels with whatever scheme the user reads today.
    // `buffer` is the sticker the cycle runs from, ORIENTED as the user declares it in Settings
    // ("FU" when that is their buffer, not "UF") — the targets are named relative to it. Compare
    // by piece (BLDBuffers.isMainBuffer) to tell main vs floating.
    case edgeCycle(letters: String, stickers: String, buffer: String)
    case cornerCycle(letters: String, stickers: String, buffer: String)
    // No declared buffer in the cycle. `letters` is the closed-cycle notation (pieces in order
    // plus the first repeated, e.g. "BGEB"); `stickers` is the three cycle stickers.
    case edgeCycleNoBuffer(letters: String, stickers: String)
    case cornerCycleNoBuffer(letters: String, stickers: String)
    case edgeTwist(stickers: String)
    case cornerTwist(stickers: String)
    case parity(edgeStickers: String, cornerStickers: String)
    case corner3Twist
    case ltct
    /// Twisted 2-corner: two edges swapped plus two NON-buffer corners swapped, with the corner
    /// buffer itself left twisted in place — the LTCT's sibling (blddb files it in the same
    /// table). An LTCT swaps the buffer and twists some other corner.
    /// `stickers`/`letters` are the three targets it is memorized as ("UBR-UBL-BRU" / "CAI").
    case t2c(edgeStickers: String, stickers: String, letters: String)
    /// Two pairs of edges swapped, nothing else touched. `stickers` is "UF-UB, DF-DB".
    case edge2e2e(stickers: String)
    /// Two pairs of corners swapped, nothing else touched.
    case corner2c2c(stickers: String)
    case mistake
}

struct AnalyzedAlg {
    let type: AlgType
    let moves: [String]
    let startTime: Double
    let endTime: Double
    let canceledMoves: String?
    /// For each entry of `moves`, its index in the raw solve stream `analyze` was called with,
    /// or nil for a synthetic seam move inserted by a cancelled-move split. Parallel to
    /// `moves` — lets views map a raw-stream annotation (e.g. the DNF mistake localizer's
    /// extra-move indices) onto this row's rendering. Sliced everywhere `times` is, so the
    /// two can never drift apart.
    var rawIndices: [Int?] = []
}

// MARK: - Analyzer

struct SolveAnalyzer {

    // UF = piece index 1, UFR = piece index 0

    // MARK: Helpers

    static func invAlg(_ moves: [String]) -> [String] {
        moves.reversed().map { m in
            if m.hasSuffix("'") { return String(m.dropLast()) }
            if m.hasSuffix("2") { return m }
            return m + "'"
        }
    }

    private static func applyMoves(_ moves: [String], to state: CubeState) -> CubeState {
        var s = state
        for m in moves { s.applyMoveString(m) }
        return s
    }

    // JS-style: for each displaced piece (in piece-index order), its current POSITION.
    // JS: [...Array(n).keys()].map(x=>ep.indexOf(x)).filter((i,v)=> i!=v)
    private static func jsCycleEdges(_ s: CubeState) -> [Int] {
        (0..<12).compactMap { piece in
            guard let pos = s.ep.firstIndex(of: piece), pos != piece else { return nil }
            return pos
        }
    }

    private static func jsCycleCorners(_ s: CubeState) -> [Int] {
        (0..<8).compactMap { piece in
            guard let pos = s.cp.firstIndex(of: piece), pos != piece else { return nil }
            return pos
        }
    }

    // Element-wise diff count between two states — mirrors JS stateCheck and checkDiff.
    // [#ep-diffs, #eo-diffs, #cp-diffs, #co-diffs]
    private static func jsDiff(_ a: CubeState, _ b: CubeState) -> [Int] {
        [
            (0..<12).filter { a.ep[$0] != b.ep[$0] }.count,
            (0..<12).filter { a.eo[$0] != b.eo[$0] }.count,
            (0..<8).filter  { a.cp[$0] != b.cp[$0] }.count,
            (0..<8).filter  { a.co[$0] != b.co[$0] }.count,
        ]
    }

    // Checks if a JS-style diff vector matches any recognized single algorithm.
    // ep==3&&cp==0: edge 3-cycle; ep==0&&cp==3: corner 3-cycle; etc.
    // `rare` additionally admits 2e2e / 2c2c — see `analyzeWithRarePass`.
    private static func isKnownAlgDiff(_ d: [Int], rare: Bool) -> Bool {
        let ep = d[0], eo = d[1], cp = d[2], co = d[3]
        if ep == 0 && eo == 0 && cp == 0 && co == 0 { return true }  // solved
        if ep == 3 && cp == 0 && co == 0 { return true }               // edge 3-cycle
        if ep == 0 && cp == 3 && eo == 0 { return true }               // corner 3-cycle
        if ep == 0 && eo == 2 && cp == 0 && co == 0 { return true }    // edge twist
        if ep == 0 && eo == 0 && cp == 0 && co == 2 { return true }    // corner twist
        if ep == 0 && eo == 0 && cp == 0 && co == 3 { return true }    // corner 3-twist
        if ep == 2 && cp == 2 { return true }                           // parity
        if rare && ep == 4 && cp == 0 && co == 0 { return true }        // 2e2e
        if rare && ep == 0 && eo == 0 && cp == 4 { return true }        // 2c2c
        return false
    }

    // Heuristic LTCT detection: 2-edge cycle + 2-corner cycle + ≥1 corner twist in place.
    private static func isLTCTDiff(_ d: [Int]) -> Bool {
        d[0] == 2 && d[2] == 2 && d[3] >= 1
    }

    // Last-resort classifications: net states that are more often the *composition* of two
    // simpler buffer-anchored algs (with or without cancelled moves at the seam) than
    // something the user actually executed as one alg. Never register one of these while a
    // split — clean or cancelled — is still possible.
    private static func isLastResortType(_ t: AlgType) -> Bool {
        switch t {
        case .ltct, .t2c, .edgeCycleNoBuffer, .cornerCycleNoBuffer,
             .edge2e2e, .corner2c2c: return true
        default: return false
        }
    }

    /// Longest block (in reduced outer turns, so a slice counts two and a taken-back wobble none)
    /// believable as ONE 2e2e / 2c2c alg. The longest genuine one on record is an 18-turn 2c2c;
    /// a 40-turn stretch that happens to net two swaps is several algs with a slip in them, and
    /// "mistake somewhere here" is the truer label for it.
    private static let maxRareAlgTurns = 24

    private static func isPlausibleLength(_ t: AlgType, _ moves: [String]) -> Bool {
        switch t {
        case .edge2e2e, .corner2c2c: return RawMoveKey.canonical(moves).reduced.count <= maxRareAlgTurns
        default: return true
        }
    }

    // MARK: Buffer ordering

    /// Priority of a piece's home position as a declared buffer (lower = "mainer" buffer).
    /// Declared buffers rank by their position in BLDBuffers; non-buffer pieces rank after all
    /// buffers, keeping a stable index order among themselves (relevant for floating cases where
    /// neither swapped piece is a declared buffer).
    private static func bufferRank(_ pieceIndex: Int, _ type: PieceType) -> Int {
        // Piece-based match: the user's buffer list stores oriented sticker names ("FD",
        // "RFU"), so an exact string compare against the home sticker would miss them.
        let order = type == .edge ? BLDBuffers.edges : BLDBuffers.corners
        return BLDBuffers.rank(ofPiece: pieceIndex, type: type) ?? (order.count + pieceIndex)
    }

    /// The sticker a piece is shot FROM: the user's declared buffer sticker when the piece is one
    /// of their buffers (they may store any orientation — "FU", "RFU"), else its home sticker.
    ///
    /// The orientation is not cosmetic. A case's targets are named relative to the buffer
    /// sticker, so the same cycle read from FU has every target flipped compared to UF: with the
    /// buffer at orientation `ob`, a state built from stickers (buf, ob) → (t0, a) → (t1, b)
    /// leaves `ori[t0] = a − ob` and `ori[t1] = b − a`. Every label here used to assume ob = 0.
    private static func bufferSticker(_ piece: Int, _ type: PieceType) -> (name: String, ori: Int) {
        BLDBuffers.shootingSticker(ofPiece: piece, type: type)
    }

    // MARK: Case detection from state

    /// The single case `state` is, or nil. `rare` also recognizes 2e2e and 2c2c, which the
    /// analyzer only does in its second pass (`analyzeWithRarePass`): two ordinary 3-cycles
    /// sharing two pieces compose to exactly these states, so reading them as one case is only
    /// right once every ordinary reading has failed.
    static func detectAlgType(_ state: CubeState, rare: Bool = false) -> AlgType? {
        let ec = state.edgeCycleIndices.count
        let et = state.edgeTwistIndices.count
        let cc = state.cornerCycleIndices.count
        let ct = state.cornerTwistIndices.count
        if ec == 3 && et == 0 && cc == 0 && ct == 0 { return detectEdgeCycle(state) }
        if ec == 0 && et == 0 && cc == 3 && ct == 0 { return detectCornerCycle(state) }
        if ec == 0 && et == 2 && cc == 0 && ct == 0 {
            let s = state.edgeTwistIndices.compactMap { StickerMap.edgesRev[0]?[$0] }.joined(separator: "-")
            return .edgeTwist(stickers: s)
        }
        if ec == 0 && et == 0 && cc == 0 && ct == 2 {
            let s = state.cornerTwistIndices.compactMap { StickerMap.cornersRev[0]?[$0] }.joined(separator: "-")
            return .cornerTwist(stickers: s)
        }
        if ec == 2 && et == 0 && cc == 2 && ct == 0 { return detectParity(state) }
        if ec == 0 && et == 0 && cc == 0 && ct == 3 { return .corner3Twist }
        if ec == 2 && cc == 2 && ct >= 1 { return detectT2C(state) ?? .ltct }
        if rare && ec == 4 && et == 0 && cc == 0 && ct == 0 {
            return .edge2e2e(stickers: swapPairs(state.ep, state.eo, type: .edge))
        }
        if rare && ec == 0 && et == 0 && cc == 4 && ct == 0 {
            return .corner2c2c(stickers: swapPairs(state.cp, state.co, type: .corner))
        }
        return nil
    }

    /// T2C: the main corner buffer is the ONE corner twisted in place and neither swapped
    /// corner is it. nil = an LTCT (or an untidier relative of one).
    private static func detectT2C(_ state: CubeState) -> AlgType? {
        guard state.cornerTwistIndices.count == 1, let twisted = state.cornerTwistIndices.first,
              bufferRank(twisted, .corner) == 0 else { return nil }
        let targets = BLDPairGenerator.t2cTargets(state, buffer: twisted) ?? []
        return .t2c(edgeStickers: swapPairs(state.ep, state.eo, type: .edge, fromBuffer: false),
                    stickers: targets.joined(separator: "-"),
                    letters: targets.map { DisplayLetters.cornerSticker($0) ?? "?" }.joined())
    }

    /// "A-B" for every swapped pair in a permutation made only of 2-cycles, joined by ", ".
    /// Each pair is written like a 3-cycle's "buffer → target": the mainer piece leads with the
    /// sticker it is shot from (`bufferSticker`), the other with the sticker that one shoots to.
    /// `fromBuffer` false = a mental swap rather than a target shot from the buffer (the edge half
    /// of a CEEC parity): written from home stickers, "UF-UR", the way the parity trainer names
    /// swaps, whatever orientation the user's buffer is declared in.
    private static func swapPairs(_ perm: [Int], _ ori: [Int], type: PieceType,
                                  fromBuffer: Bool = true) -> String {
        let rev = type == .edge ? StickerMap.edgesRev : StickerMap.cornersRev
        return perm.indices.filter { perm[$0] != $0 }
            .sorted { bufferRank($0, type) < bufferRank($1, type) }
            .reduce(into: [(Int, Int)]()) { pairs, piece in
                if !pairs.contains(where: { $0.1 == piece }) { pairs.append((piece, perm[piece])) }
            }
            .map { lead, target in
                let from = fromBuffer ? bufferSticker(lead, type) : (name: rev[0]?[lead] ?? "?", ori: 0)
                return from.name + "-" + (rev[(ori[target] + from.ori) % rev.count]?[target] ?? "?")
            }
            .joined(separator: ", ")
    }

    private static func detectEdgeCycle(_ state: CubeState) -> AlgType {
        var cycle = jsCycleEdges(state)
        guard cycle.count == 3 else { return .edgeCycleNoBuffer(letters: "?", stickers: "?") }

        // Use the highest-priority declared buffer present in the cycle (UF, else a float
        // buffer like UB), so a cycle that runs from a secondary buffer is still lettered.
        let bufPiece = cycle.min { bufferRank($0, .edge) < bufferRank($1, .edge) }!
        if bufferRank(bufPiece, .edge) < BLDBuffers.edges.count,
           let bufInd = cycle.firstIndex(of: bufPiece) {
            // Buffer position is in cycle — reorder so buffer is first, then resolve direction
            let next = cycle[(bufInd + 1) % 3]
            if state.ep[cycle[bufInd]] == next {
                cycle = [cycle[bufInd], cycle[(bufInd+2)%3], cycle[(bufInd+1)%3]]
            } else {
                cycle = [cycle[bufInd], cycle[(bufInd+1)%3], cycle[(bufInd+2)%3]]
            }
            let t0 = cycle[1], t1 = cycle[2]
            let buf = bufferSticker(bufPiece, .edge)
            let tw0 = (state.eo[t0] + buf.ori) % 2
            let tw1 = (state.eo[t1] + tw0) % 2
            let s0 = StickerMap.edgesRev[tw0]?[t0] ?? "?"
            let s1 = StickerMap.edgesRev[tw1]?[t1] ?? "?"
            let l0 = DisplayLetters.edgeSticker(s0) ?? "?"
            let l1 = DisplayLetters.edgeSticker(s1) ?? "?"
            return .edgeCycle(letters: l0+l1, stickers: s0+"-"+s1, buffer: buf.name)
        } else {
            // Outside every declared buffer — closed-cycle notation (no buffer to anchor pairs).
            if state.ep[cycle[0]] != cycle[1] { cycle = [cycle[0], cycle[2], cycle[1]] }
            let twists = [0, state.eo[cycle[0]], (2 + state.eo[cycle[1]] - state.eo[cycle[0]]) % 2]
            let s = (0..<3).map { StickerMap.edgesRev[twists[$0]]?[cycle[$0]] ?? "?" }
            let l = s.map { DisplayLetters.edgeSticker($0) ?? "?" }
            return .edgeCycleNoBuffer(letters: l.joined() + l[0], stickers: s.joined(separator: "-"))
        }
    }

    private static func detectCornerCycle(_ state: CubeState) -> AlgType {
        var cycle = jsCycleCorners(state)
        guard cycle.count == 3 else { return .cornerCycleNoBuffer(letters: "?", stickers: "?") }

        // Use the highest-priority declared buffer present in the cycle (UFR, else UBR), so a
        // cycle that runs from a secondary buffer is still lettered with that buffer's scheme.
        let bufPiece = cycle.min { bufferRank($0, .corner) < bufferRank($1, .corner) }!
        if bufferRank(bufPiece, .corner) < BLDBuffers.corners.count,
           let bufInd = cycle.firstIndex(of: bufPiece) {
            let next = cycle[(bufInd + 1) % 3]
            if state.cp[cycle[bufInd]] == next {
                cycle = [cycle[bufInd], cycle[(bufInd+2)%3], cycle[(bufInd+1)%3]]
            } else {
                cycle = [cycle[bufInd], cycle[(bufInd+1)%3], cycle[(bufInd+2)%3]]
            }
            let t0 = cycle[1], t1 = cycle[2]
            let buf = bufferSticker(bufPiece, .corner)
            let tw0 = (state.co[t0] + buf.ori) % 3
            let tw1 = (state.co[t1] + tw0) % 3
            let s0 = StickerMap.cornersRev[tw0]?[t0] ?? "?"
            let s1 = StickerMap.cornersRev[tw1]?[t1] ?? "?"
            let l0 = DisplayLetters.cornerSticker(s0) ?? "?"
            let l1 = DisplayLetters.cornerSticker(s1) ?? "?"
            return .cornerCycle(letters: l0+l1, stickers: s0+"-"+s1, buffer: buf.name)
        } else {
            if state.cp[cycle[0]] != cycle[1] { cycle = [cycle[0], cycle[2], cycle[1]] }
            let twists = [0, state.co[cycle[0]], (3 + state.co[cycle[1]] - state.co[cycle[0]]) % 3]
            let s = (0..<3).map { StickerMap.cornersRev[twists[$0]]?[cycle[$0]] ?? "?" }
            let l = s.map { DisplayLetters.cornerSticker($0) ?? "?" }
            return .cornerCycleNoBuffer(letters: l.joined() + l[0], stickers: s.joined(separator: "-"))
        }
    }

    private static func detectParity(_ state: CubeState) -> AlgType {
        // Each swapped pair is written like a 3-cycle's "buffer → target": the "mainer" piece
        // (e.g. UF before UB, UFR before UBR; piece order when neither is a declared buffer)
        // leads with the sticker it is shot from, the other with the sticker it is shot to.
        // The buffer's own sticker is what defines the swap, so it is never printed at whatever
        // orientation the state happens to leave it in — a UFR-FDL parity once read "RFU-FDL".
        // Only the solve order's LAST piece type is actually shot; the other half is the mental
        // swap (CEEC ends on corners, ECCE on edges).
        let ceec = AppSettings.shared.solveOrder == .ceec
        let es = swapPairs(state.ep, state.eo, type: .edge, fromBuffer: !ceec)
        let cs = swapPairs(state.cp, state.co, type: .corner, fromBuffer: ceec)
        return .parity(edgeStickers: es, cornerStickers: cs)
    }

    private static let singleMoves = ["R","R'","R2","U","U'","U2","F","F'","F2",
                                      "D","D'","D2","L","L'","L2","B","B'","B2"]

    // MARK: - Main entry point (port of BLDStateRegisterHelper)

    /// Wall-clock cap for one `analyze` call. The split search is exponential on streams with
    /// an unparseable stretch (mistakes/DNF): every depth-0 boundary trial and every
    /// `validCancelSplit` probe re-analyzes the whole remainder recursively, and on such
    /// streams they reject *everything* while the final answer ends up coming from the cheap
    /// unvalidated fallbacks anyway (measured, release build: 3 comms + 12 random moves = 7s;
    /// 4 comms + 15 random = 22s; longer = effectively forever — that was the Stats-tab
    /// "Analyzing solve…" hang). Past the deadline the analysis stays correct but degrades in
    /// two steps: first validated probes stop (splits commit on the cheap checks alone, the
    /// pre-validation behavior), then the cancel-seam scans stop too (a remaining garbage tail
    /// registers as one mistake block). Clean solves finish in ~1 ms and never come near it.
    private struct Deadline {
        let expiresAt: Date
        /// Whether 2e2e / 2c2c may be recognized (the second pass — `analyzeWithRarePass`).
        /// Travels with the deadline because it is threaded through exactly the same calls.
        var rare = false
        var expired: Bool { Date() > expiresAt }
    }

    static func analyze(moves: [String], times: [Double], depthOneSize: Int = 8,
                        timeLimit: TimeInterval = 1.5) -> [AnalyzedAlg] {
        analyzeWithRarePass(moves: moves, times: times, indices: moves.indices.map { $0 },
                            depthOneSize: depthOneSize, timeLimit: timeLimit)
    }

    /// Wall-clock cap of the second pass — see `analyzeWithRarePass`.
    private static let rarePassTimeLimit: TimeInterval = 0.5

    /// The analysis proper: an ordinary pass, then — only when that one left a `.mistake` block
    /// — a second pass over the whole stream that also recognizes 2e2e and 2c2c.
    ///
    /// Two passes rather than two more entries in the classifier because these cases are
    /// genuinely ambiguous: any two 3-cycles through the same two pieces compose to a 2e2e, so
    /// admitting it up front would let it swallow ordinary comms. Run this way, a solve the
    /// ordinary pass already explains can't change at all, and the second reading is taken only
    /// when it explains EVERYTHING (no mistake block left) — a partial improvement would be
    /// trading one guess for another.
    private static func analyzeWithRarePass(moves: [String], times: [Double], indices: [Int?],
                                            depthOneSize: Int, timeLimit: TimeInterval) -> [AnalyzedAlg] {
        let timeOfIndex = Dictionary(zip(indices, times).compactMap { i, t in i.map { ($0, t) } },
                                     uniquingKeysWith: { first, _ in first })
        func pass(rare: Bool, limit: TimeInterval) -> [AnalyzedAlg] {
            var result: [AnalyzedAlg] = []
            analyzeHelper(moves: moves, times: times, indices: indices,
                          depthOneSize: depthOneSize, result: &result, canceledMoves: nil,
                          deadline: Deadline(expiresAt: Date().addingTimeInterval(limit), rare: rare))
            return splitT2CsIntoCommAndParity(mergeEdgeCyclePairsIntoTwists(result),
                                              time: { timeOfIndex[$0] })
        }
        func hasMistake(_ algs: [AnalyzedAlg]) -> Bool {
            algs.contains { if case .mistake = $0.type { return true } else { return false } }
        }
        let ordinary = pass(rare: false, limit: timeLimit)
        guard hasMistake(ordinary) else { return ordinary }
        let rare = pass(rare: true, limit: min(timeLimit, rarePassTimeLimit))
        guard !rare.isEmpty, !hasMistake(rare) else { return ordinary }
        // A rare case may only explain moves the ordinary pass could NOT. If it covers an alg
        // that pass did recognize, it is that alg glued to its neighbour (two comms through the
        // same two pieces), not a 2e2e anybody executed.
        for alg in rare {
            switch alg.type {
            case .edge2e2e, .corner2c2c: break
            default: continue
            }
            let covered = Set(alg.rawIndices.compactMap { $0 })
            let swallowsKnownAlg = ordinary.contains { row in
                if case .mistake = row.type { return false }
                let own = row.rawIndices.compactMap { $0 }
                return !own.isEmpty && own.allSatisfy(covered.contains)
            }
            if swallowsKnownAlg { return ordinary }
        }
        return rare
    }

    // MARK: - DNF re-analysis without localized extra moves

    /// The successful reconstruction hiding inside a one-slip DNF, plus which raw-stream
    /// moves were treated as the slip (re-inserted display-only → the views' yellow set).
    struct CorrectedAnalysis {
        let algs: [AnalyzedAlg]
        let extraIndices: Set<Int>
    }

    /// Analysis of a DNF the mistake localizer explained as a single slip: each
    /// `StreamCorrection` — drop the extra events (relabeling a drift-shifted tail back into
    /// the hands' frame), substitute the intended move for a wrong one, or insert a skipped
    /// move — is tried in order (the corrections are ALTERNATIVE readings of one slip, so
    /// their union would never verify), and the first whose corrected stream replays
    /// (scramble + corrected moves) to solved is analyzed. The stream then parses exactly
    /// like the successful solve it would have been. For display, every dropped executed
    /// move (extras; a wrong reading's executed move) is re-inserted into the row that spans
    /// it — still yellow via its raw-stream index — while substituted/inserted intended
    /// tokens stay in the rows as synthetic nil-rawIndex moves (the seam-cancel convention),
    /// so the blddb key lookup sees the intended alg. `rawIndices` keep pointing into the
    /// ORIGINAL stream throughout (the corrected analysis is seeded with the kept moves'
    /// original indices; a relabeled tail move keeps its index).
    ///
    /// Nil when no correction verifies — callers fall back to the plain `analyze`.
    static func analyzeExcludingExtras(moves: [String], times: [Double],
                                       localization: SolveMistakeLocalizer.Localization,
                                       scramble: String,
                                       depthOneSize: Int = 8,
                                       timeLimit: TimeInterval = 1.5) -> CorrectedAnalysis? {
        guard moves.count == times.count, !moves.isEmpty, !scramble.isEmpty else { return nil }
        var scrambled = CubeState.solved
        scrambled.applyAlgorithm(scramble)

        for correction in localization.corrections {
            // A wrong reading = drop the executed move + insert the intended one in its place.
            let removed = correction.removedIndices.union(correction.replacements.keys)
            var insertions = correction.insertions
            for (i, intended) in correction.replacements { insertions[i] = intended }
            guard !removed.isEmpty || !insertions.isEmpty,
                  removed.allSatisfy(moves.indices.contains),
                  insertions.keys.allSatisfy({ $0 >= 0 && $0 <= moves.count }) else { continue }
            let tailStart = removed.isEmpty ? Int.max : removed.max()! + 1

            var corrMoves: [String] = [], corrTimes: [Double] = [], corrIndices: [Int?] = []
            for i in 0...moves.count {
                if let intended = insertions[i] {
                    // Intended tokens the user never executed — synthetic, no raw index.
                    let t = i < moves.count ? times[i] : (times.last ?? 0)
                    for tok in intended.split(separator: " ") {
                        corrMoves.append(String(tok)); corrTimes.append(t); corrIndices.append(nil)
                    }
                }
                guard i < moves.count, !removed.contains(i) else { continue }
                var move = moves[i]
                if i >= tailStart, let map = correction.tailRelabel,
                   let face = move.first, let hands = map[face] {
                    move = String(hands) + move.dropFirst()
                }
                corrMoves.append(move); corrTimes.append(times[i]); corrIndices.append(i)
            }
            guard !corrMoves.isEmpty else { continue }
            var check = scrambled
            for m in corrMoves { check.applyMoveString(m) }
            guard check.isSolved else { continue }

            var algs = analyzeWithRarePass(moves: corrMoves, times: corrTimes, indices: corrIndices,
                                           depthOneSize: depthOneSize, timeLimit: timeLimit)
            guard !algs.isEmpty else { continue }

            for e in removed.sorted() { reinsertExtra(at: e, moves: moves, times: times, into: &algs) }
            return CorrectedAnalysis(algs: algs, extraIndices: removed)
        }
        return nil
    }

    /// Puts one removed extra move back into the output rows: into the row whose kept moves
    /// bracket it, or — when it fell in the gap between two rows — the time-closer neighbor.
    /// The row's time span stretches to cover the move's timestamp, so the execution graph's
    /// stage bands still cover every executed move.
    private static func reinsertExtra(at e: Int, moves: [String], times: [Double],
                                      into algs: inout [AnalyzedAlg]) {
        // First row holding a kept move later than e; nil → e comes after every kept move.
        let after = algs.firstIndex { $0.rawIndices.contains { ($0 ?? -1) > e } }
        var ai = after ?? algs.count - 1
        if let after, after > 0,
           algs[after].rawIndices.compactMap({ $0 }).min().map({ $0 > e }) == true,
           times[e] - algs[after - 1].endTime <= algs[after].startTime - times[e] {
            // Between two rows: the time-closer neighbor wins (<= so a window inserted
            // move-by-move chains into one row — each insertion extends that row's span,
            // pulling the next one the same way — instead of splitting across the seam).
            ai = after - 1
        }
        let alg = algs[ai]
        let pos = alg.rawIndices.firstIndex { ($0 ?? -1) > e } ?? alg.moves.count
        var m = alg.moves, r = alg.rawIndices
        m.insert(moves[e], at: pos)
        r.insert(e, at: pos)
        algs[ai] = AnalyzedAlg(type: alg.type, moves: m,
                               startTime: min(alg.startTime, times[e]),
                               endTime: max(alg.endTime, times[e]),
                               canceledMoves: alg.canceledMoves, rawIndices: r)
    }

    /// Two consecutive edge 3-cycles whose composition is exactly two edges flipped in place
    /// are one edge-twist solution (the standard two-comms-through-the-buffer way of solving
    /// two flipped edges), not two independent cycles — merge them into a single .edgeTwist.
    private static func mergeEdgeCyclePairsIntoTwists(_ algs: [AnalyzedAlg]) -> [AnalyzedAlg] {
        func isEdgeCycle(_ t: AlgType) -> Bool {
            switch t {
            case .edgeCycle, .edgeCycleNoBuffer: return true
            default: return false
            }
        }
        var out: [AnalyzedAlg] = []
        var i = 0
        while i < algs.count {
            if i + 1 < algs.count, isEdgeCycle(algs[i].type), isEdgeCycle(algs[i + 1].type) {
                var m1 = algs[i].moves, m2 = algs[i + 1].moves
                var i1 = algs[i].rawIndices, i2 = algs[i + 1].rawIndices
                // A cancelled seam between the two comms means both segments carry synthetic
                // cancel/inverse-cancel moves (see applySplit) — strip them so the merged alg
                // holds only moves the user actually executed.
                if let cancel = algs[i].canceledMoves {
                    let k = cancel.split(separator: " ").count
                    if m1.count > k && m2.count > k {
                        m1.removeLast(k)
                        m2.removeFirst(k)
                        i1.removeLast(k)
                        i2.removeFirst(k)
                    }
                }
                let state = applyMoves(m1 + m2, to: .solved)
                if case let .edgeTwist(stickers)? = detectAlgType(state) {
                    out.append(AnalyzedAlg(type: .edgeTwist(stickers: stickers),
                                           moves: m1 + m2,
                                           startTime: algs[i].startTime,
                                           endTime: algs[i + 1].endTime,
                                           canceledMoves: algs[i + 1].canceledMoves,
                                           rawIndices: i1 + i2))
                    i += 2
                    continue
                }
            }
            out.append(algs[i])
            i += 1
        }
        return out
    }

    /// A row read as a T2C is nearly always a corner comm run into a parity alg with one
    /// cancelled move: the two compose to exactly that state, and the analyzer's seam search only
    /// tries a shortlist of positions, so some of those seams reach the last-resort reading. Try
    /// every position once, and keep the T2C only when none of them yields two ordinary algs.
    ///
    /// A post-pass, not another search step: inside `analyzeHelper` the same check runs once per
    /// recursive trial and eats the deadline on messy streams, which makes their reconstruction
    /// WORSE (measured over ~7000 real solves). Here it is 18 states per position, once per row.
    /// `time` is a raw-stream index's timestamp (rows only keep their own start and end).
    private static func splitT2CsIntoCommAndParity(_ algs: [AnalyzedAlg],
                                                   time: (Int) -> Double?) -> [AnalyzedAlg] {
        algs.flatMap { alg -> [AnalyzedAlg] in
            guard case .t2c = alg.type else { return [alg] }
            return splitIntoCommAndParity(alg, time: time) ?? [alg]
        }
    }

    private static func splitIntoCommAndParity(_ alg: AnalyzedAlg,
                                               time: (Int) -> Double?) -> [AnalyzedAlg]? {
        let n = alg.moves.count
        guard n > 6, alg.rawIndices.count == n else { return nil }
        func isCommAndParity(_ a: AlgType?, _ b: AlgType?) -> Bool {
            switch (a, b) {
            case (.cornerCycle?, .parity?), (.parity?, .cornerCycle?): return true
            default: return false
            }
        }
        var prefix = applyMoves(Array(alg.moves.prefix(3)), to: .solved)
        for cut in 4...(n - 3) {                         // moves in the first part
            prefix.applyMoveString(alg.moves[cut - 1])
            for cancel in singleMoves {
                var first = prefix
                first.applyMoveString(cancel)
                guard let a = detectAlgType(first), !isLastResortType(a) else { continue }
                let restMoves = invAlg([cancel]) + alg.moves[cut...]
                let b = detectAlgType(applyMoves(restMoves, to: .solved))
                guard isCommAndParity(a, b), let b else { continue }
                // Same seam convention as `applySplit`: synthetic moves carry no raw index, the
                // appended one its alg's last timestamp, the prepended one the next alg's first.
                let t0 = alg.rawIndices[..<cut].compactMap { $0 }.last.flatMap(time) ?? alg.startTime
                let t1 = alg.rawIndices[cut...].compactMap { $0 }.first.flatMap(time) ?? t0
                return [
                    AnalyzedAlg(type: a, moves: Array(alg.moves[..<cut]) + [cancel],
                                startTime: alg.startTime, endTime: t0, canceledMoves: cancel,
                                rawIndices: Array(alg.rawIndices[..<cut]) + [nil]),
                    AnalyzedAlg(type: b, moves: restMoves,
                                startTime: t1, endTime: alg.endTime, canceledMoves: alg.canceledMoves,
                                rawIndices: [nil] + Array(alg.rawIndices[cut...])),
                ]
            }
        }
        return nil
    }

    private static func analyzeHelper(
        moves: [String],
        times: [Double],
        indices: [Int?],
        depthOneSize: Int,
        result: inout [AnalyzedAlg],
        canceledMoves: String?,
        deadline: Deadline
    ) {
        guard !moves.isEmpty else { return }

        let invMoves = invAlg(moves)
        let invState = applyMoves(invMoves, to: .solved)
        let stateCheck = jsDiff(invState, .solved)

        // Trivially solved
        if stateCheck == [0,0,0,0] { return }

        // Whole block is a single recognized alg. detectAlgType on the forward state is the
        // authoritative classifier: it confirms this is a real known case (two consecutive
        // same-buffer 3-cycles can compose to a state that passes isKnownAlgDiff but isn't in
        // the lookup tables → returns nil → falls through to the split search). Crucially, it
        // also distinguishes a parity (orientation lives on the two swapped corners, ct==0)
        // from an LTCT (an extra corner twisted *in place*, ct>=1) — a distinction the
        // count-based isKnownAlgDiff/isLTCTDiff vectors cannot see, since both are ep==2,cp==2.
        // NB: last-resort types (.ltct and the no-buffer cycles) are deliberately NOT accepted
        // here. An LTCT-signature state is very often two simpler algs executed back to back
        // (parity + corner 3-twist, corner 3-cycle + parity, …), and a closed cycle outside
        // every declared buffer is usually two buffer comms whose buffer motion cancels out.
        // Both fall through to the split searches and are registered by the fallbacks below
        // only when no decomposition exists.
        // Parity is deferred the same way: an edge comm followed by a parity alg composes to a
        // 2e2c parity signature too, so a parity-looking block is only registered whole (by the
        // parity fallback below) after the split searches found no decomposition.
        var wholeIsParity = false
        if isKnownAlgDiff(stateCheck, rare: deadline.rare) {
            let forwardState = applyMoves(moves, to: .solved)
            if let t = detectAlgType(forwardState, rare: deadline.rare), !isLastResortType(t) {
                if case .parity = t {
                    wholeIsParity = true
                } else {
                    registerSegment(moves: moves, times: times, indices: indices,
                                    canceledMoves: canceledMoves, rare: deadline.rare, result: &result)
                    return
                }
            }
        }

        // Compute per-move cumulative max-diff (applying moves to identity cube)
        var cubeDiffMax: [Int] = []
        var trackState = CubeState.solved
        for m in moves {
            trackState.applyMoveString(m)
            cubeDiffMax.append(jsDiff(trackState, .solved).max() ?? 0)
        }

        // Candidate split points: low diff, skip first 5 and last 5, cap at index 20
        let searchIndexes = cubeDiffMax.indices
            .sorted { cubeDiffMax[$0] < cubeDiffMax[$1] }
            .filter { $0 > 5 && $0 < cubeDiffMax.count - 5 && $0 < 20 }
            .prefix(depthOneSize)

        let singleMoves = Self.singleMoves

        // Depth-0: scan ALL valid split points for a clean boundary (no cancel move).
        // Pre-build prefix states of invMoves so each idx is O(1) to evaluate.
        // baseStates[k] = applyMoves(invMoves.prefix(k+1), .solved) = inv(moves[n-k-1 .. n-1]).
        // jsDiff(baseStates[prefixLen-1], .solved) = diffCounts(remaining moves[idx+1..]).
        // jsDiff(invState, baseStates[prefixLen-1]) = diffCounts(first part moves[0..idx]).
        // Both parts must be known alg states for this to be a true, clean boundary.
        var invPrefixStates: [CubeState] = []
        do {
            var s = CubeState.solved
            for m in invMoves {
                s.applyMoveString(m)
                invPrefixStates.append(s)
            }
        }
        let n = moves.count
        // Pre-build forward prefix states for detectAlgType verification.
        var fwdPrefixStates: [CubeState] = []
        do {
            var s = CubeState.solved
            for m in moves {
                s.applyMoveString(m)
                fwdPrefixStates.append(s)
            }
        }
        for idx in 5..<max(5, n - 5) {   // max() guards short sequences (n <= 10 → empty range)
            let prefixLen = n - idx - 1
            guard prefixLen >= 1 && prefixLen <= invPrefixStates.count else { continue }
            let baseState = invPrefixStates[prefixLen - 1]
            let dFirst = jsDiff(invState, baseState)
            // dFirst = diffCounts(first part). Must look like a known alg, and the
            // forward state of the prefix must be a recognized BLD pair (prevents false
            // positives when two same-buffer cycles compose to accidentally have cp=3).
            guard isKnownAlgDiff(dFirst, rare: deadline.rare) || isLTCTDiff(dFirst) else { continue }
            let segForwardState = fwdPrefixStates[idx]
            guard let segType = detectAlgType(segForwardState, rare: deadline.rare),
                  isPlausibleLength(segType, Array(moves.prefix(idx + 1))) else { continue }
            // Only accept this boundary if the REMAINDER also decomposes cleanly (no mistakes).
            // Otherwise it's a false split — e.g. a genuine single LTCT whose prefix happens to
            // look like a 3-cycle but leaves an unrecognizable tail. Trial-analyze, then commit.
            let rest = Array(moves.dropFirst(idx + 1))
            let restTimes = Array(times.dropFirst(idx + 1))
            let restIndices = Array(indices.dropFirst(idx + 1))
            let seg = Array(moves.prefix(idx + 1))
            let segTimes = Array(times.prefix(idx + 1))
            let segIndices = Array(indices.prefix(idx + 1))
            if !deadline.expired {
                var trial: [AnalyzedAlg] = []
                analyzeHelper(moves: rest, times: restTimes, indices: restIndices,
                              depthOneSize: depthOneSize,
                              result: &trial, canceledMoves: nil, deadline: deadline)
                if trial.contains(where: { if case .mistake = $0.type { return true } else { return false } }) {
                    continue
                }
                registerSegment(moves: seg, times: segTimes, indices: segIndices,
                                canceledMoves: nil, rare: deadline.rare, result: &result)
                result.append(contentsOf: trial)
            } else {
                // Deadline passed: accept the boundary on the cheap checks alone (pre-validation
                // behavior) instead of trial-analyzing the remainder yet again.
                registerSegment(moves: seg, times: segTimes, indices: segIndices,
                                canceledMoves: nil, rare: deadline.rare, result: &result)
                analyzeHelper(moves: rest, times: restTimes, indices: restIndices,
                              depthOneSize: depthOneSize,
                              result: &result, canceledMoves: nil, deadline: deadline)
            }
            return
        }

        // Validated cancel-split acceptance: the first part (prefix + cancel moves) must
        // classify as a non-last-resort alg AND the remainder (inverse cancels + rest) must
        // decompose without mistakes. This lets LTCT-signature and outside-buffer-cycle states
        // — usually two buffer-anchored algs with cancelled moves at the seam — be split by
        // the cancel searches, while a genuine single LTCT (whose candidate remainders are all
        // garbage) is rejected everywhere and falls through to the fallbacks below instead of
        // being force-split into cornerCycle + mistake.
        func validCancelSplit(_ idx: Int, _ cancelParts: [String]) -> Bool {
            var segState = fwdPrefixStates[idx]
            for m in cancelParts { segState.applyMoveString(m) }
            guard let t = detectAlgType(segState, rare: deadline.rare), !isLastResortType(t) else { return false }
            // A parity-signature block must not be split as a corner comm with 2+ cancelled
            // moves: some single parity algs (e.g. UF-UR UFR-UBL,
            // R' D' R U2 R' D F R2 U' R' U' R U R' F' R U R' U) falsely decompose exactly that
            // way. Clean boundaries and 1-cancel splits remain allowed (the real
            // edge-comm-then-parity compositions split there).
            if wholeIsParity, cancelParts.count >= 2, case .cornerCycle = t { return false }
            // Past the deadline → report "no validated split found" so the caller falls through
            // to the cheap unvalidated searches, rather than burning another recursive re-analysis.
            guard !deadline.expired else { return false }
            let restMoves = invAlg(cancelParts) + Array(moves.dropFirst(idx + 1))
            let restTimes = [Double](repeating: 0, count: cancelParts.count) + Array(times.dropFirst(idx + 1))
            let restIndices = [Int?](repeating: nil, count: cancelParts.count) + Array(indices.dropFirst(idx + 1))
            var trial: [AnalyzedAlg] = []
            analyzeHelper(moves: restMoves, times: restTimes, indices: restIndices,
                          depthOneSize: depthOneSize,
                          result: &trial, canceledMoves: nil, deadline: deadline)
            guard !trial.isEmpty else { return false }  // degenerate: remainder solved → its moves would vanish
            return !trial.contains { if case .mistake = $0.type { return true } else { return false } }
        }

        // Depth-1/2/3 cancel searches, validated split parts only. Skipped once the deadline has
        // passed: validCancelSplit rejects everything then, so the scans would be pure waste —
        // the unvalidated searches below take over (they're cheap: no recursive trials).
        // Shallowest first, so a seam expressible with fewer cancelled moves is never described
        // with more.
        if !deadline.expired,
           let (splitIdx, cm, d) = searchDepth1(moves: moves, invMoves: invMoves, invState: invState,
                                                 searchIndexes: Array(searchIndexes), singleMoves: singleMoves,
                                                 deadline: deadline, accept: validCancelSplit) {
            applySplit(moves: moves, times: times, indices: indices, splitIdx: splitIdx, cancelParts: [cm], depth: d,
                       depthOneSize: depthOneSize, result: &result, deadline: deadline)
            return
        }
        if !deadline.expired,
           let (splitIdx, cm1, cm2, d) = searchDepth2(moves: moves, invMoves: invMoves, invState: invState,
                                                       searchIndexes: Array(searchIndexes), singleMoves: singleMoves,
                                                       deadline: deadline, accept: validCancelSplit) {
            applySplit(moves: moves, times: times, indices: indices, splitIdx: splitIdx, cancelParts: [cm1, cm2], depth: d,
                       depthOneSize: depthOneSize, result: &result, deadline: deadline)
            return
        }
        if !deadline.expired,
           let (splitIdx, cm1, cm2, cm3, d) = searchDepth3(moves: moves, invMoves: invMoves, invState: invState,
                                                            searchIndexes: Array(searchIndexes), singleMoves: singleMoves,
                                                            deadline: deadline, accept: validCancelSplit) {
            applySplit(moves: moves, times: times, indices: indices, splitIdx: splitIdx, cancelParts: [cm1, cm2, cm3], depth: d,
                       depthOneSize: depthOneSize, result: &result, deadline: deadline)
            return
        }

        // Parity fallback — reached when a parity-signature block survived the split searches
        // above (no clean boundary, no validated cancel split), so this really is one parity
        // alg executed whole. Also the landing spot once the deadline has expired (validated
        // probes stop then), which restores the cheap pre-validation behavior for parity.
        if wholeIsParity {
            registerSegment(moves: moves, times: times, indices: indices,
                            canceledMoves: canceledMoves, rare: deadline.rare, result: &result)
            return
        }

        // LTCT fallback — reached only when neither a clean boundary (depth-0) nor a validated
        // cancel split exists, so this really is a single LTCT.
        if isLTCTDiff(stateCheck) {
            let type = detectT2C(applyMoves(moves, to: .solved)) ?? .ltct
            result.append(AnalyzedAlg(type: type, moves: moves,
                                      startTime: times.first ?? 0, endTime: times.last ?? 0,
                                      canceledMoves: canceledMoves, rawIndices: indices))
            return
        }

        // Outside-buffer closed-cycle fallback — same policy as LTCT: only believe the user
        // solved a closed cycle outside every declared buffer as one alg once no decomposition
        // into buffer-anchored algs was found. (In the rare pass, 2e2e / 2c2c land here too.)
        if isKnownAlgDiff(stateCheck, rare: deadline.rare) {
            let forwardState = applyMoves(moves, to: .solved)
            if let t = detectAlgType(forwardState, rare: deadline.rare), isLastResortType(t),
               isPlausibleLength(t, moves) {
                registerSegment(moves: moves, times: times, indices: indices,
                                canceledMoves: canceledMoves, rare: deadline.rare, result: &result)
                return
            }
        }

        // Unvalidated cancel searches (legacy behavior) — e.g. an alg whose prefix is itself
        // last-resort (an LTCT executed with a cancellation into the next alg), which the
        // validated pass deliberately skips.
        if let (splitIdx, cm, d) = searchDepth1(moves: moves, invMoves: invMoves, invState: invState,
                                                 searchIndexes: Array(searchIndexes), singleMoves: singleMoves,
                                                 deadline: deadline, accept: { _, _ in true }) {
            applySplit(moves: moves, times: times, indices: indices, splitIdx: splitIdx, cancelParts: [cm], depth: d,
                       depthOneSize: depthOneSize, result: &result, deadline: deadline)
            return
        }
        if let (splitIdx, cm1, cm2, d) = searchDepth2(moves: moves, invMoves: invMoves, invState: invState,
                                                       searchIndexes: Array(searchIndexes), singleMoves: singleMoves,
                                                       deadline: deadline, accept: { _, _ in true }) {
            applySplit(moves: moves, times: times, indices: indices, splitIdx: splitIdx, cancelParts: [cm1, cm2], depth: d,
                       depthOneSize: depthOneSize, result: &result, deadline: deadline)
            return
        }
        // Depth 3 stays deadline-gated even here: unlike depths 1-2 it is not cheap, and past the
        // deadline the stream is a garbage tail that no split will rescue anyway.
        if !deadline.expired,
           let (splitIdx, cm1, cm2, cm3, d) = searchDepth3(moves: moves, invMoves: invMoves, invState: invState,
                                                            searchIndexes: Array(searchIndexes), singleMoves: singleMoves,
                                                            deadline: deadline, accept: { _, _ in true }) {
            applySplit(moves: moves, times: times, indices: indices, splitIdx: splitIdx, cancelParts: [cm1, cm2, cm3], depth: d,
                       depthOneSize: depthOneSize, result: &result, deadline: deadline)
            return
        }

        // Could not parse — register as mistake
        result.append(AnalyzedAlg(type: .mistake, moves: moves,
                                  startTime: times.first ?? 0, endTime: times.last ?? 0,
                                  canceledMoves: nil, rawIndices: indices))
    }

    // MARK: - Depth-1 search

    private static func searchDepth1(
        moves: [String], invMoves: [String], invState: CubeState,
        searchIndexes: [Int], singleMoves: [String],
        deadline: Deadline,
        accept: (Int, [String]) -> Bool
    ) -> (idx: Int, cancelMove: String, depth: Int)? {
        for idx in searchIndexes {
            let prefixLen = moves.count - idx - 1
            guard prefixLen > 0 else { continue }
            let baseState = applyMoves(Array(invMoves.prefix(prefixLen)), to: .solved)
            for m in singleMoves {
                var testState = baseState
                testState.applyMoveString(m)
                let d = jsDiff(invState, testState)
                if (isKnownAlgDiff(d, rare: deadline.rare) || isLTCTDiff(d)) && accept(idx, [m]) {
                    return (idx, m, 1)
                }
            }
        }
        return nil
    }

    // MARK: - Depth-3 search

    /// Three cancelled moves at one seam — an alg ending `… R U R'` run straight into one
    /// starting `R U' R'` leaves three moves' worth of cancellation, which depths 1 and 2 can't
    /// express, so the whole block used to register as one mistake.
    ///
    /// Costs 18³ state applies per candidate index against depth 2's 18², so it runs only after
    /// both shallower searches have failed and only while the deadline holds (it is the one
    /// cancel scan the "cheap fallback" tier can't afford). Two consecutive cancel moves on the
    /// same face are skipped: they always reduce to a single move (or none), which the depth-1
    /// and depth-2 passes have already tried, and letting them through would put an unreduced
    /// `R R2` into the seam for the display layer to render.
    private static func searchDepth3(
        moves: [String], invMoves: [String], invState: CubeState,
        searchIndexes: [Int], singleMoves: [String],
        deadline: Deadline,
        accept: (Int, [String]) -> Bool
    ) -> (idx: Int, m1: String, m2: String, m3: String, depth: Int)? {
        for idx in searchIndexes {
            guard !deadline.expired else { return nil }
            let prefixLen = moves.count - idx - 1
            guard prefixLen > 0 else { continue }
            let baseState = applyMoves(Array(invMoves.prefix(prefixLen)), to: .solved)
            for m1 in singleMoves {
                var s1 = baseState
                s1.applyMoveString(m1)
                for m2 in singleMoves where m2.first != m1.first {
                    var s2 = s1
                    s2.applyMoveString(m2)
                    for m3 in singleMoves where m3.first != m2.first {
                        var s3 = s2
                        s3.applyMoveString(m3)
                        let d = jsDiff(invState, s3)
                        if (isKnownAlgDiff(d, rare: deadline.rare) || isLTCTDiff(d)) && accept(idx, [m1, m2, m3]) {
                            return (idx, m1, m2, m3, 3)
                        }
                    }
                }
            }
        }
        return nil
    }

    // MARK: - Depth-2 search

    private static func searchDepth2(
        moves: [String], invMoves: [String], invState: CubeState,
        searchIndexes: [Int], singleMoves: [String],
        deadline: Deadline,
        accept: (Int, [String]) -> Bool
    ) -> (idx: Int, m1: String, m2: String, depth: Int)? {
        for idx in searchIndexes {
            let prefixLen = moves.count - idx - 1
            guard prefixLen > 0 else { continue }
            let baseState = applyMoves(Array(invMoves.prefix(prefixLen)), to: .solved)
            for m1 in singleMoves {
                var s1 = baseState
                s1.applyMoveString(m1)
                for m2 in singleMoves {
                    var s2 = s1
                    s2.applyMoveString(m2)
                    let d = jsDiff(invState, s2)
                    if (isKnownAlgDiff(d, rare: deadline.rare) || isLTCTDiff(d)) && accept(idx, [m1, m2]) {
                        return (idx, m1, m2, 2)
                    }
                }
            }
        }
        return nil
    }

    // MARK: - Apply split and recurse

    private static func applySplit(
        moves: [String], times: [Double], indices: [Int?],
        splitIdx: Int, cancelParts: [String], depth: Int,
        depthOneSize: Int,
        result: inout [AnalyzedAlg],
        deadline: Deadline
    ) {
        let invCancel = invAlg(cancelParts)
        let insertionMoves = cancelParts + invCancel
        // The appended cancel moves belong to the END of the previous alg → give them its last
        // real move's timestamp. The prepended inverse-cancel moves begin the NEXT alg → give
        // them the next real move's timestamp, so the next alg's startTime reflects its first
        // real move and the pause between algs isn't collapsed to 0.00s at a cancelled seam.
        let prevEndTime = splitIdx < times.count ? times[splitIdx] : (times.last ?? 0)
        let nextStartTime = (splitIdx + 1) < times.count ? times[splitIdx + 1] : prevEndTime
        let insertionTimes = Array(repeating: prevEndTime, count: cancelParts.count)
                           + Array(repeating: nextStartTime, count: invCancel.count)

        var newMoves = Array(moves)
        var newTimes = Array(times)
        var newIndices = Array(indices)
        newMoves.insert(contentsOf: insertionMoves, at: splitIdx + 1)
        newTimes.insert(contentsOf: insertionTimes, at: splitIdx + 1)
        newIndices.insert(contentsOf: [Int?](repeating: nil, count: insertionMoves.count), at: splitIdx + 1)

        let segEnd = splitIdx + 1 + depth
        let segMoves = Array(newMoves.prefix(segEnd))
        let segTimes = Array(newTimes.prefix(segEnd))
        let segIndices = Array(newIndices.prefix(segEnd))

        let cancelLabel = cancelParts.joined(separator: " ")
        registerSegment(moves: segMoves, times: segTimes, indices: segIndices,
                        canceledMoves: cancelLabel, rare: deadline.rare, result: &result)

        let restMoves = Array(newMoves.dropFirst(segEnd))
        let restTimes = Array(newTimes.dropFirst(segEnd))
        let restIndices = Array(newIndices.dropFirst(segEnd))
        analyzeHelper(moves: restMoves, times: restTimes, indices: restIndices,
                      depthOneSize: depthOneSize,
                      result: &result, canceledMoves: nil, deadline: deadline)
    }

    // MARK: - Register one segment

    private static func registerSegment(
        moves: [String], times: [Double], indices: [Int?],
        canceledMoves: String?,
        rare: Bool,
        result: inout [AnalyzedAlg]
    ) {
        // Detect from forward state (applying moves to solved), same as JS identityCube after BLDStateRegister
        let forwardState = applyMoves(moves, to: .solved)
        let algType = detectAlgType(forwardState, rare: rare) ?? .mistake
        result.append(AnalyzedAlg(
            type: algType, moves: moves,
            startTime: times.first ?? 0, endTime: times.last ?? 0,
            canceledMoves: canceledMoves, rawIndices: indices
        ))
    }
}
