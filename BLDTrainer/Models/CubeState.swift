import Foundation

// MARK: - Cube State

/// Mirrors the JS Cube class state: cp/co for corners, ep/eo for edges.
/// Corner indices: URF=0, UFL=1, UBL=2, UBR=3, DFR=4, DLF=5, DBL=6, DRB=7
/// Edge indices:   UR=0, UF=1, UL=2, UB=3, DR=4, DF=5, DL=6, DB=7, FR=8, FL=9, BL=10, BR=11
struct CubeState: Equatable {
    var cp: [Int] = Array(0..<8)   // corner permutation
    var co: [Int] = Array(repeating: 0, count: 8)  // corner orientation (0,1,2)
    var ep: [Int] = Array(0..<12)  // edge permutation
    var eo: [Int] = Array(repeating: 0, count: 12) // edge orientation (0,1)

    static let solved = CubeState()

    var isSolved: Bool { self == .solved }

    /// Returns a string representation matching the JS asString() output.
    func asString() -> String {
        let cornerFacelets: [[Int]] = [
            [8,9,20],[6,18,38],[0,36,47],[2,45,11],
            [29,26,15],[27,44,24],[33,53,42],[35,17,51]
        ]
        let edgeFacelets: [[Int]] = [
            [5,10],[7,19],[3,37],[1,46],
            [32,16],[28,25],[30,43],[34,52],
            [23,12],[21,41],[50,39],[48,14]
        ]
        let centerFacelets = [4,13,22,31,40,49]
        let cornerColors = [
            ["U","R","F"],["U","F","L"],["U","L","B"],["U","B","R"],
            ["D","F","R"],["D","L","F"],["D","B","L"],["D","R","B"]
        ]
        let edgeColors = [
            ["U","R"],["U","F"],["U","L"],["U","B"],
            ["D","R"],["D","F"],["D","L"],["D","B"],
            ["F","R"],["F","L"],["B","L"],["B","R"]
        ]
        let centerColors = ["U","R","F","D","L","B"]

        var result = Array(repeating: "", count: 54)

        for i in 0..<6 {
            result[centerFacelets[i]] = centerColors[i]
        }
        for i in 0..<8 {
            let corner = cp[i]
            let ori    = co[i]
            for n in 0..<3 {
                result[cornerFacelets[i][(n + ori) % 3]] = cornerColors[corner][n]
            }
        }
        for i in 0..<12 {
            let edge = ep[i]
            let ori  = eo[i]
            for n in 0..<2 {
                result[edgeFacelets[i][(n + ori) % 2]] = edgeColors[edge][n]
                
            }
        }
        return result.joined()
    }
}

// MARK: - Move application

extension CubeState {
    // Base move definitions mirroring JS Cube.moves[]
    // Each entry: (cp, co, ep, eo)
    static let moves: [(cp:[Int],co:[Int],ep:[Int],eo:[Int])] = [
        // U
        ([3,0,1,2,4,5,6,7],[0,0,0,0,0,0,0,0],[3,0,1,2,4,5,6,7,8,9,10,11],[0,0,0,0,0,0,0,0,0,0,0,0]),
        // R
        ([4,1,2,0,7,5,6,3],[2,0,0,1,1,0,0,2],[8,1,2,3,11,5,6,7,4,9,10,0],[0,0,0,0,0,0,0,0,0,0,0,0]),
        // F
        ([1,5,2,3,0,4,6,7],[1,2,0,0,2,1,0,0],[0,9,2,3,4,8,6,7,1,5,10,11],[0,1,0,0,0,1,0,0,1,1,0,0]),
        // D
        ([0,1,2,3,5,6,7,4],[0,0,0,0,0,0,0,0],[0,1,2,3,5,6,7,4,8,9,10,11],[0,0,0,0,0,0,0,0,0,0,0,0]),
        // L
        ([0,2,6,3,4,1,5,7],[0,1,2,0,0,2,1,0],[0,1,10,3,4,5,9,7,8,2,6,11],[0,0,0,0,0,0,0,0,0,0,0,0]),
        // B
        ([0,1,3,7,4,5,2,6],[0,0,1,2,0,0,2,1],[0,1,2,11,4,5,6,10,8,9,3,7],[0,0,0,1,0,0,0,1,0,0,1,1]),
    ]

    /// True if this state is exactly one face-turn away from solved (i.e. the solver "finished"
    /// but left one layer twisted by 90/180/270°) — the classic +2 penalty case. Checks all
    /// 6 faces × 3 powers (18 candidate states) rather than just the 6 single-quarter-turns,
    /// since a half-turn or counter-turn off is just as plausible a mistake.
    var isOffByOneFaceTurn: Bool {
        guard !isSolved else { return false }
        for face in 0..<6 {
            for power in 0..<3 {
                var candidate = self
                candidate.applyMove(face: face, power: power)
                if candidate.isSolved { return true }
            }
        }
        return false
    }

    /// Apply a single face move (0=U,1=R,2=F,3=D,4=L,5=B) with power (0=once,1=double,2=inverse).
    mutating func applyMove(face: Int, power: Int) {
        let m = CubeState.moves[face]
        let times = power == 1 ? 2 : (power == 2 ? 3 : 1)
        for _ in 0..<times {
            applyBaseMove(m)
        }
    }

    private mutating func applyBaseMove(_ m: (cp:[Int],co:[Int],ep:[Int],eo:[Int])) {
        var newCp = Array(repeating: 0, count: 8)
        var newCo = Array(repeating: 0, count: 8)
        var newEp = Array(repeating: 0, count: 12)
        var newEo = Array(repeating: 0, count: 12)

        for to in 0..<8 {
            let from   = m.cp[to]
            newCp[to]  = cp[from]
            newCo[to]  = (co[from] + m.co[to]) % 3
        }
        for to in 0..<12 {
            let from   = m.ep[to]
            newEp[to]  = ep[from]
            newEo[to]  = (eo[from] + m.eo[to]) % 2
        }
        cp = newCp; co = newCo; ep = newEp; eo = newEo
    }

    /// Apply a move string like "R", "U'", "F2".
    mutating func applyMoveString(_ move: String) {
        let faceMap = ["U":0,"R":1,"F":2,"D":3,"L":4,"B":5]
        guard !move.isEmpty, let face = faceMap[String(move.prefix(1))] else { return }
        let suffix = move.dropFirst()
        let power: Int
        if suffix == "2"      { power = 1 }
        else if suffix == "'" { power = 2 }
        else                  { power = 0 }
        applyMove(face: face, power: power)
    }

    /// Apply a space-separated algorithm string.
    mutating func applyAlgorithm(_ alg: String) {
        alg.split(separator: " ").forEach { applyMoveString(String($0)) }
    }
}

// MARK: - Group inverse

extension CubeState {
    /// The inverse cube state: applying `self` then `self.inverse` (or vice versa) yields solved.
    var inverse: CubeState {
        var inv = CubeState()
        for i in 0..<8 {
            inv.cp[cp[i]] = i
            inv.co[cp[i]] = (3 - co[i]) % 3
        }
        for i in 0..<12 {
            inv.ep[ep[i]] = i
            inv.eo[ep[i]] = (2 - eo[i]) % 2
        }
        return inv
    }
}

// MARK: - BLD-specific helpers

extension CubeState {
    /// Returns indices of edges not in their home position (cycle elements).
    var edgeCycleIndices: [Int] {
        (0..<12).filter { ep[$0] != $0 }
    }

    /// Returns indices of edges in their home position but flipped.
    var edgeTwistIndices: [Int] {
        (0..<12).filter { ep[$0] == $0 && eo[$0] != 0 }
    }

    /// Returns indices of corners not in their home position.
    var cornerCycleIndices: [Int] {
        (0..<8).filter { cp[$0] != $0 }
    }

    /// Returns indices of corners in their home position but twisted.
    var cornerTwistIndices: [Int] {
        (0..<8).filter { cp[$0] == $0 && co[$0] != 0 }
    }

    /// Diff counts [edgeCycle, edgeTwist, cornerCycle, cornerTwist] matching JS BLDStateRegister logic.
    var diffCounts: [Int] {
        [edgeCycleIndices.count, edgeTwistIndices.count,
         cornerCycleIndices.count, cornerTwistIndices.count]
    }
}
