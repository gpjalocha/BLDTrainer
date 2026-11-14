import Foundation

// MARK: - Two-phase (Kociemba-style) cube solver
//
// Coordinates:
//   twist = corner orientation (base-3 over co[0..6], 0..2186)
//   flip  = edge orientation   (base-2 over eo[0..10], 0..2047)
//   slice = which 4 of the 12 edge positions hold the "slice" pieces (FR/FL/BL/BR = 8,9,10,11), 0..494
// Phase 1 solves (twist, flip, slice) all to 0 (the G1 subgroup: <U,D,L2,R2,F2,B2>-reachable).
// Phase 2 solves the resulting G1 state to identity (corner perm, ud-edge perm, slice-internal
// perm all 0) using only G1-group moves.
//
// Search is classic Kociemba iterative-deepening DFS (IDA*) per phase: phase 1 finds its
// optimal solution (≤12 moves) using the combined (slice,twist)/(slice,flip) pruning tables,
// then phase 2 finds its optimal continuation (≤18 moves) using combined
// (cornerPerm,slicePerm)/(udEdgePerm,slicePerm) pruning tables. The combined phase-2 tables are
// what keeps this fast — an earlier weighted-A* variant that pruned phase 2 with three
// independent single-coordinate tables had a multi-second worst-case tail (the max of weak
// heuristics barely cuts the 40320×40320×24 space); the combined tables prune it to
// milliseconds. Total solutions average ~22 moves — not minimal, which is fine for scrambles.

enum CubeSolver {

    // MARK: - Combinatorics helpers

    private static let binom: [[Int]] = {
        var b = Array(repeating: Array(repeating: 0, count: 13), count: 13)
        for n in 0...12 {
            b[n][0] = 1
            guard n >= 1 else { continue }
            for k in 1...n {
                b[n][k] = b[n - 1][k - 1] + (k <= n - 1 ? b[n - 1][k] : 0)
            }
        }
        return b
    }()

    /// Rank of an ascending 4-subset of {0..11} (combination number system).
    private static func combIndex(_ positions: [Int]) -> Int {
        var idx = 0
        for (i, p) in positions.enumerated() { idx += binom[p][i + 1] }
        return idx
    }

    /// Inverse of combIndex: returns the 4 ascending positions for a given rank (0..494).
    private static func combDecode(_ index: Int) -> [Int] {
        var result = [Int](repeating: 0, count: 4)
        var rem = index
        var p = 11
        for i in stride(from: 3, through: 0, by: -1) {
            while binom[p][i + 1] > rem { p -= 1 }
            result[i] = p
            rem -= binom[p][i + 1]
            p -= 1
        }
        return result
    }

    /// Rank of an n-element permutation (factorial number system).
    private static func permIndex(_ perm: [Int]) -> Int {
        var idx = 0
        for i in 0..<(perm.count - 1) {
            var smaller = 0
            for j in (i + 1)..<perm.count where perm[j] < perm[i] { smaller += 1 }
            idx = idx * (perm.count - i) + smaller
        }
        return idx
    }

    /// Inverse of permIndex for n elements.
    private static func permDecode(_ index: Int, n: Int = 8) -> [Int] {
        var available = Array(0..<n)
        var result = [Int]()
        var rem = index
        var radix = n - 1
        for _ in 0..<(n - 1) {
            let f = factorial(radix)
            let pick = rem / f
            rem %= f
            result.append(available.remove(at: pick))
            radix -= 1
        }
        result.append(available[0])
        return result
    }

    private static func factorial(_ n: Int) -> Int {
        n <= 1 ? 1 : (2...n).reduce(1, *)
    }

    // MARK: - Coordinate encode

    static func twistIndex(_ co: [Int]) -> Int {
        var idx = 0
        for i in 0..<7 { idx += co[i] * Int(pow(3.0, Double(i))) }
        return idx
    }

    static func flipIndex(_ eo: [Int]) -> Int {
        var idx = 0
        for i in 0..<11 { idx += eo[i] << i }
        return idx
    }

    /// 0 means the slice pieces (8,9,10,11) sit at positions 8-11 (the solved/G1 arrangement) —
    /// i.e. this is the *complement* rank of `combIndex`, since combIndex(...) == 494 for that
    /// (lexicographically largest) combination, not 0.
    static func sliceIndex(_ ep: [Int]) -> Int {
        let positions = (0..<12).filter { ep[$0] >= 8 }
        return 494 - combIndex(positions)
    }

    static func cornerPermIndex(_ cp: [Int]) -> Int { permIndex(cp) }

    static func udEdgePermIndex(_ ep: [Int]) -> Int { permIndex(Array(ep[0..<8])) }

    /// Permutation of the 4 slice pieces (8,9,10,11) among themselves, 0..23.
    static func sliceSortedIndex(_ ep: [Int]) -> Int { permIndex(ep[8..<12].map { $0 - 8 }) }

    // MARK: - Coordinate decode (for table building)

    private static func decodeCo(_ idx: Int) -> [Int] {
        var co = [Int](repeating: 0, count: 8)
        var rem = idx
        for i in 0..<7 { co[i] = rem % 3; rem /= 3 }
        let sum = co[0..<7].reduce(0, +)
        co[7] = (3 - sum % 3) % 3
        return co
    }

    private static func decodeEo(_ idx: Int) -> [Int] {
        var eo = [Int](repeating: 0, count: 12)
        var rem = idx
        for i in 0..<11 { eo[i] = rem & 1; rem >>= 1 }
        eo[11] = eo[0..<11].reduce(0, +) % 2
        return eo
    }

    private static func decodeSliceEp(_ idx: Int) -> [Int] {
        let positions = Set(combDecode(494 - idx))
        var ep = [Int](repeating: 0, count: 12)
        var slicePieces = [8, 9, 10, 11]
        var udPieces = Array(0..<8)
        for pos in 0..<12 {
            if positions.contains(pos) {
                ep[pos] = slicePieces.removeFirst()
            } else {
                ep[pos] = udPieces.removeFirst()
            }
        }
        return ep
    }

    // MARK: - Per-move coordinate steppers (mirrors CubeState.applyBaseMove math)

    private static func stepCo(_ co: [Int], move: Int, power: Int) -> [Int] {
        let m = CubeState.moves[move]
        var cur = co
        let times = power == 1 ? 2 : (power == 2 ? 3 : 1)
        for _ in 0..<times {
            var next = [Int](repeating: 0, count: 8)
            for to in 0..<8 { next[to] = (cur[m.cp[to]] + m.co[to]) % 3 }
            cur = next
        }
        return cur
    }

    private static func stepEo(_ eo: [Int], move: Int, power: Int) -> [Int] {
        let m = CubeState.moves[move]
        var cur = eo
        let times = power == 1 ? 2 : (power == 2 ? 3 : 1)
        for _ in 0..<times {
            var next = [Int](repeating: 0, count: 12)
            for to in 0..<12 { next[to] = (cur[m.ep[to]] + m.eo[to]) % 2 }
            cur = next
        }
        return cur
    }

    private static func stepEpFull(_ ep: [Int], move: Int, power: Int) -> [Int] {
        let m = CubeState.moves[move]
        var cur = ep
        let times = power == 1 ? 2 : (power == 2 ? 3 : 1)
        for _ in 0..<times {
            var next = [Int](repeating: 0, count: 12)
            for to in 0..<12 { next[to] = cur[m.ep[to]] }
            cur = next
        }
        return cur
    }

    private static func stepCp(_ cp: [Int], move: Int, power: Int) -> [Int] {
        let m = CubeState.moves[move]
        var cur = cp
        let times = power == 1 ? 2 : (power == 2 ? 3 : 1)
        for _ in 0..<times {
            var next = [Int](repeating: 0, count: 8)
            for to in 0..<8 { next[to] = cur[m.cp[to]] }
            cur = next
        }
        return cur
    }

    // MARK: - Moves

    /// All 18 face moves (face 0..5, power 0=single 1=double 2=inverse) used in phase 1.
    private static let allMoves: [(face: Int, power: Int)] = {
        var result: [(face: Int, power: Int)] = []
        for f in 0..<6 { for p in 0..<3 { result.append((f, p)) } }
        return result
    }()

    /// G1-group generator moves used in phase 2: U,U2,U',D,D2,D',L2,R2,F2,B2.
    private static let phase2Moves: [(face: Int, power: Int)] = [
        (0, 0), (0, 1), (0, 2),
        (3, 0), (3, 1), (3, 2),
        (4, 1), (1, 1), (2, 1), (5, 1)
    ]

    // MARK: - Lazily-built tables

    private struct Tables {
        // [coordIndex][moveIndex] -> new coordinate
        let twistMove: [[Int]]
        let flipMove: [[Int]]
        let sliceMove: [[Int]]
        let cornerPermMove: [[Int]]
        let udEdgePermMove: [[Int]]
        let sliceSortedMove: [[Int]]

        let sliceTwistDist: [UInt8]
        let sliceFlipDist: [UInt8]
        let cornerSliceDist: [UInt8]
        let udEdgeSliceDist: [UInt8]
    }

    private static let tables: Tables = buildTables()

    private static func buildTables() -> Tables {
        // twist / flip / slice transition tables over all 18 moves
        var twistMove = [[Int]](repeating: [Int](repeating: 0, count: 18), count: 2187)
        for idx in 0..<2187 {
            let co = decodeCo(idx)
            for (m, mv) in allMoves.enumerated() {
                twistMove[idx][m] = twistIndex(stepCo(co, move: mv.face, power: mv.power))
            }
        }
        var flipMove = [[Int]](repeating: [Int](repeating: 0, count: 18), count: 2048)
        for idx in 0..<2048 {
            let eo = decodeEo(idx)
            for (m, mv) in allMoves.enumerated() {
                flipMove[idx][m] = flipIndex(stepEo(eo, move: mv.face, power: mv.power))
            }
        }
        var sliceMove = [[Int]](repeating: [Int](repeating: 0, count: 18), count: 495)
        for idx in 0..<495 {
            let ep = decodeSliceEp(idx)
            for (m, mv) in allMoves.enumerated() {
                sliceMove[idx][m] = sliceIndex(stepEpFull(ep, move: mv.face, power: mv.power))
            }
        }

        // phase-2 corner / ud-edge / slice-internal permutation transition tables over the 10 G1 moves
        var cornerPermMove = [[Int]](repeating: [Int](repeating: 0, count: 10), count: 40320)
        for idx in 0..<40320 {
            let cp = permDecode(idx)
            for (m, mv) in phase2Moves.enumerated() {
                cornerPermMove[idx][m] = permIndex(stepCp(cp, move: mv.face, power: mv.power))
            }
        }
        var udEdgePermMove = [[Int]](repeating: [Int](repeating: 0, count: 10), count: 40320)
        for idx in 0..<40320 {
            let udPerm = permDecode(idx)
            var ep = [Int](repeating: 0, count: 12)
            for i in 0..<8 { ep[i] = udPerm[i] }
            for i in 8..<12 { ep[i] = i }
            for (m, mv) in phase2Moves.enumerated() {
                let newEp = stepEpFull(ep, move: mv.face, power: mv.power)
                udEdgePermMove[idx][m] = permIndex(Array(newEp[0..<8]))
            }
        }
        var sliceSortedMove = [[Int]](repeating: [Int](repeating: 0, count: 10), count: 24)
        for idx in 0..<24 {
            let perm = permDecode(idx, n: 4)
            var ep = [Int](repeating: 0, count: 12)
            for i in 0..<8 { ep[i] = i }
            for i in 0..<4 { ep[8 + i] = 8 + perm[i] }
            for (m, mv) in phase2Moves.enumerated() {
                let newEp = stepEpFull(ep, move: mv.face, power: mv.power)
                sliceSortedMove[idx][m] = permIndex(Array(newEp[8..<12]).map { $0 - 8 })
            }
        }

        // BFS pruning tables: combined (twist,slice) and (flip,slice) over all 18 moves
        let sliceTwistDist = bfsCombined(size: 2187 * 495, coordSize: 495,
                                          coordMove: sliceMove, otherMove: twistMove,
                                          moveCount: 18)
        let sliceFlipDist = bfsCombined(size: 2048 * 495, coordSize: 495,
                                         coordMove: sliceMove, otherMove: flipMove,
                                         moveCount: 18)

        // combined phase-2 pruning tables (cornerPerm,slicePerm) and (udEdgePerm,slicePerm)
        // over the 10 G1 moves — projections of the full phase-2 state, so admissible
        let cornerSliceDist = bfsCombined(size: 40320 * 24, coordSize: 24,
                                           coordMove: sliceSortedMove, otherMove: cornerPermMove,
                                           moveCount: 10)
        let udEdgeSliceDist = bfsCombined(size: 40320 * 24, coordSize: 24,
                                           coordMove: sliceSortedMove, otherMove: udEdgePermMove,
                                           moveCount: 10)

        return Tables(twistMove: twistMove, flipMove: flipMove, sliceMove: sliceMove,
                      cornerPermMove: cornerPermMove, udEdgePermMove: udEdgePermMove,
                      sliceSortedMove: sliceSortedMove,
                      sliceTwistDist: sliceTwistDist, sliceFlipDist: sliceFlipDist,
                      cornerSliceDist: cornerSliceDist, udEdgeSliceDist: udEdgeSliceDist)
    }

    /// BFS over combined index = other*coordSize + coord, where `coordMove`/`otherMove`
    /// are independent per-coordinate transition tables sharing the same move indices.
    private static func bfsCombined(size: Int, coordSize: Int,
                                     coordMove: [[Int]], otherMove: [[Int]],
                                     moveCount: Int) -> [UInt8] {
        var dist = [UInt8](repeating: 255, count: size)
        dist[0] = 0
        var frontier = [0]
        var depth: UInt8 = 0
        while !frontier.isEmpty {
            var next: [Int] = []
            for state in frontier {
                let other = state / coordSize
                let coord = state % coordSize
                for m in 0..<moveCount {
                    let newCoord = coordMove[coord][m]
                    let newOther = otherMove[other][m]
                    let newState = newOther * coordSize + newCoord
                    if dist[newState] == 255 {
                        dist[newState] = depth + 1
                        next.append(newState)
                    }
                }
            }
            frontier = next
            depth += 1
        }
        return dist
    }

    // MARK: - IDA* search (iterative-deepening DFS with pruning-table cutoffs)

    // Faces are 0=U,1=R,2=F,3=D,4=L,5=B, so the opposite of face f is (f+3)%6. Successive moves
    // on the same face are skipped (they merge into one turn), and opposite-face pairs are only
    // explored in low-face-first order (U D ≡ D U — searching both just doubles the work).
    private static func isRedundant(face: Int, afterFace lastFace: Int) -> Bool {
        face == lastFace || face + 3 == lastFace
    }

    // MARK: - Phase 1 search (coordinates: twist, flip, slice)

    private static func phase1Solve(_ start: CubeState) -> [(face: Int, power: Int)] {
        let twist0 = twistIndex(start.co)
        let flip0 = flipIndex(start.eo)
        let slice0 = sliceIndex(start.ep)
        if twist0 == 0 && flip0 == 0 && slice0 == 0 { return [] }

        let h0 = max(Int(tables.sliceTwistDist[twist0 * 495 + slice0]),
                     Int(tables.sliceFlipDist[flip0 * 495 + slice0]))
        var path = [Int]()
        for depth in h0...12 where search1(twist0, flip0, slice0,
                                           remaining: depth, lastFace: -1, path: &path) {
            return path.map { allMoves[$0] }
        }
        return []  // unreachable for valid cube states (phase-1 depth is ≤ 12)
    }

    private static func search1(_ twist: Int, _ flip: Int, _ slice: Int,
                                remaining: Int, lastFace: Int, path: inout [Int]) -> Bool {
        if twist == 0 && flip == 0 && slice == 0 {
            // A solution ending in a G1 move (U/D any power, or any half turn) was already in
            // G1 one move earlier, so a shorter iteration found it — reject the redundant form.
            if let last = path.last, last / 3 == 0 || last / 3 == 3 || last % 3 == 1 { return false }
            return remaining == 0 ? true : false
        }
        if remaining == 0 { return false }
        let h = max(Int(tables.sliceTwistDist[twist * 495 + slice]),
                    Int(tables.sliceFlipDist[flip * 495 + slice]))
        if h > remaining { return false }
        for m in 0..<18 {
            let face = m / 3
            if isRedundant(face: face, afterFace: lastFace) { continue }
            path.append(m)
            if search1(tables.twistMove[twist][m], tables.flipMove[flip][m],
                       tables.sliceMove[slice][m],
                       remaining: remaining - 1, lastFace: face, path: &path) {
                return true
            }
            path.removeLast()
        }
        return false
    }

    // MARK: - Phase 2 search (coordinates: cornerPerm, udEdgePerm, sliceSorted)

    private static func phase2Solve(_ start: CubeState) -> [(face: Int, power: Int)] {
        let corner0 = cornerPermIndex(start.cp)
        let ud0 = udEdgePermIndex(start.ep)
        let slice0 = sliceSortedIndex(start.ep)
        if corner0 == 0 && ud0 == 0 && slice0 == 0 { return [] }

        let h0 = max(Int(tables.cornerSliceDist[corner0 * 24 + slice0]),
                     Int(tables.udEdgeSliceDist[ud0 * 24 + slice0]))
        var path = [Int]()
        for depth in h0...18 where search2(corner0, ud0, slice0,
                                           remaining: depth, lastFace: -1, path: &path) {
            return path.map { phase2Moves[$0] }
        }
        return []  // unreachable for valid G1 states (phase-2 depth is ≤ 18)
    }

    private static func search2(_ corner: Int, _ ud: Int, _ slice: Int,
                                remaining: Int, lastFace: Int, path: inout [Int]) -> Bool {
        if corner == 0 && ud == 0 && slice == 0 { return remaining == 0 }
        if remaining == 0 { return false }
        let h = max(Int(tables.cornerSliceDist[corner * 24 + slice]),
                    Int(tables.udEdgeSliceDist[ud * 24 + slice]))
        if h > remaining { return false }
        for m in 0..<10 {
            let face = phase2Moves[m].face
            if isRedundant(face: face, afterFace: lastFace) { continue }
            path.append(m)
            if search2(tables.cornerPermMove[corner][m], tables.udEdgePermMove[ud][m],
                       tables.sliceSortedMove[slice][m],
                       remaining: remaining - 1, lastFace: face, path: &path) {
                return true
            }
            path.removeLast()
        }
        return false
    }

    // MARK: - Public API

    /// Forces the (lazily-built) move/pruning tables to be built now. Call from a background
    /// thread/task before first use so the one-time table build doesn't block the UI.
    static func warmUp() { _ = tables }

    /// Returns the moves that solve `state` to identity when applied in order.
    static func solve(_ state: CubeState) -> [(face: Int, power: Int)] {
        if state == .solved { return [] }
        let p1 = phase1Solve(state)
        var mid = state
        for mv in p1 { mid.applyMove(face: mv.face, power: mv.power) }
        let p2 = phase2Solve(mid)
        return concatenateMoves(p1, p2)
    }

    /// Concatenates two move sequences, merging/cancelling moves on the same face.
    /// Phase 1 and phase 2 are solved independently, so naively appending them can leave
    /// back-to-back turns of the same face (or turns separated by parallel/commuting moves).
    /// This merges all such pairs, including those separated only by opposite-face moves
    /// (e.g., U2 D2 U' → U D2, since U and D commute and U2 + U' = U).
    static func concatenateMoves(
        _ first: [(face: Int, power: Int)],
        _ second: [(face: Int, power: Int)]
    ) -> [(face: Int, power: Int)] {
        var result = first + second

        // Iteratively merge same-face moves, including those separated by opposite-face moves.
        var changed = true
        while changed {
            changed = false

            // First pass: merge directly adjacent same-face moves.
            // (max() guards the range: a full cancellation can leave `result` empty.)
            for i in 0..<max(result.count - 1, 0) {
                if result[i].face == result[i + 1].face {
                    let combinedQuarters = (result[i].power + 1 + result[i + 1].power + 1) % 4
                    result.remove(at: i + 1)
                    if combinedQuarters != 0 {
                        result[i] = (result[i].face, combinedQuarters - 1)
                    } else {
                        result.remove(at: i)
                    }
                    changed = true
                    break
                }
            }

            if changed { continue }

            // Second pass: merge same-face moves separated only by opposite-face moves.
            // (e.g., U and U' separated by D2, since U and D commute).
            for i in 0..<result.count {
                // A partner needs to sit at least 2 slots later; past this point the j-range
                // below would be invalid (lowerBound > upperBound traps).
                guard i + 2 < result.count else { break }
                for j in (i + 2)..<result.count {
                    guard result[i].face == result[j].face else { continue }

                    let isFace = result[i].face
                    let oppositeFace = (isFace + 3) % 6
                    var canMerge = true
                    for k in (i + 1)..<j {
                        if result[k].face != oppositeFace {
                            canMerge = false
                            break
                        }
                    }

                    guard canMerge else { continue }

                    let combinedQuarters = (result[i].power + 1 + result[j].power + 1) % 4
                    result.remove(at: j)
                    if combinedQuarters != 0 {
                        result[i] = (result[i].face, combinedQuarters - 1)
                    } else {
                        result.remove(at: i)
                    }
                    changed = true
                    break
                }
                if changed { break }
            }
        }

        return result
    }
}
