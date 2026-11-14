import Foundation

enum SolveType: String, CaseIterable, Identifiable {
    case normal, cornersOnly, edgesOnly

    var id: String { rawValue }

    var label: String {
        switch self {
        case .normal:       return "Normal"
        case .cornersOnly:  return "Corners only"
        case .edgesOnly:    return "Edges only"
        }
    }
}

/// BLD solve order: which piece type is executed first. Determines where parity is felt
/// during memo — CEEC users absorb it in edges, ECCE users in corners. A user setting
/// (`AppSettings.shared.solveOrder`, Settings tab).
enum SolveOrder: String, CaseIterable, Identifiable {
    case ceec, ecce

    var id: String { rawValue }
    var label: String { rawValue.uppercased() }
}

enum SolveScrambleGenerator {

    /// Whether a scramble produces a state with parity (odd corner+edge permutation).
    /// Every quarter turn is an odd permutation and a half turn is even, so parity is
    /// simply the count of quarter-turn tokens mod 2 — no permutation math needed
    /// (scrambles are always applied to a solved cube).
    static func hasParity(scrambleMoves: [String]) -> Bool {
        scrambleMoves.filter { !$0.contains("2") }.count % 2 == 1
    }

    // MARK: - Permutation parity

    private static func permutationParity(_ perm: [Int]) -> Int {
        var p = perm
        var swaps = 0
        for i in 0..<p.count {
            while p[i] != i {
                let j = p[i]
                p.swapAt(i, j)
                swaps += 1
            }
        }
        return swaps % 2
    }

    private static func randomCornerOrientation() -> [Int] {
        var co = (0..<7).map { _ in Int.random(in: 0...2) }
        co.append((3 - co.reduce(0, +) % 3) % 3)
        return co
    }

    private static func randomEdgeOrientation() -> [Int] {
        var eo = (0..<11).map { _ in Int.random(in: 0...1) }
        eo.append(eo.reduce(0, +) % 2)
        return eo
    }

    // MARK: - Random target state

    static func randomTargetState(for type: SolveType) -> CubeState {
        var state = CubeState()
        switch type {
        case .normal:
            state.cp = Array(0..<8).shuffled()
            state.co = randomCornerOrientation()
            state.ep = Array(0..<12).shuffled()
            state.eo = randomEdgeOrientation()
            if permutationParity(state.cp) != permutationParity(state.ep) {
                state.ep.swapAt(0, 1) // UR <-> UF
            }
        case .cornersOnly:
            state.ep = Array(0..<12)
            state.eo = Array(repeating: 0, count: 12)
            state.cp = Array(0..<8).shuffled()
            state.co = randomCornerOrientation()
            if permutationParity(state.cp) != 0 {
                state.ep.swapAt(0, 1) // UR <-> UF, accepted convention for corners-only drilling
            }
        case .edgesOnly:
            state.cp = Array(0..<8)
            state.co = Array(repeating: 0, count: 8)
            state.ep = Array(0..<12).shuffled()
            state.eo = randomEdgeOrientation()
            if permutationParity(state.ep) != 0 {
                state.cp.swapAt(0, 3) // UFR <-> UBR, accepted convention for edges-only drilling
            }
        }
        return state
    }

    // MARK: - Move <-> string

    private static let faceLetters = ["U", "R", "F", "D", "L", "B"]
    private static let powerSuffix = ["", "2", "'"]

    private static func moveString(face: Int, power: Int) -> String {
        faceLetters[face] + powerSuffix[power]
    }

    private static func invert(_ move: (face: Int, power: Int)) -> (face: Int, power: Int) {
        let invPower = move.power == 0 ? 2 : (move.power == 2 ? 0 : 1)
        return (move.face, invPower)
    }

    // MARK: - Scramble generation

    /// Computes the move sequence that, applied to a cube currently at `origin`, produces `target`.
    /// With `origin = .solved` this is a normal scramble. With `origin` = the cube's current
    /// (unsolved) state, this is the DNF-adjusted "next scramble from here" sequence.
    static func scrambleMoves(from origin: CubeState = .solved, to target: CubeState) -> [String] {
        let relative = origin.inverse.applying(target)
        let solveMoves = CubeSolver.solve(relative)
        let scramble = solveMoves.reversed().map(invert)
        return scramble.map { moveString(face: $0.face, power: $0.power) }
    }

    // MARK: - Self-test (no XCTest target in this project — runs in debug builds, logs to console)

    /// Exercises exactly the path the app uses: generate a target, get the displayed scramble
    /// *strings*, parse them back via `CubeState.applyMoveString` (the same parser
    /// `CubeState.applyAlgorithm` uses), and verify the result equals the target. Also exercises
    /// the DNF-adjusted (`from: origin`) path. Logs PASS/FAIL per trial; returns true iff all pass.
    @discardableResult
    static func runSelfTest(trialsPerType: Int = 50) -> Bool {
        var allPassed = true
        for type in SolveType.allCases {
            for trial in 0..<trialsPerType {
                let target = randomTargetState(for: type)

                // Plain scramble (origin = solved)
                let scramble = scrambleMoves(to: target)
                var applied = CubeState()
                for move in scramble { applied.applyMoveString(move) }
                if applied != target {
                    allPassed = false
                    DebugLog.log("[SolveScrambleGenerator self-test] FAIL \(type) trial \(trial) (from solved): "
                          + "scramble=\(scramble.joined(separator: " "))")
                }

                // DNF-adjusted scramble (origin = some other unsolved state)
                let origin = randomTargetState(for: .normal)
                let scramble2 = scrambleMoves(from: origin, to: target)
                var applied2 = origin
                for move in scramble2 { applied2.applyMoveString(move) }
                if applied2 != target {
                    allPassed = false
                    DebugLog.log("[SolveScrambleGenerator self-test] FAIL \(type) trial \(trial) (DNF-adjusted): "
                          + "scramble=\(scramble2.joined(separator: " "))")
                }
            }
        }
        DebugLog.log(allPassed
              ? "[SolveScrambleGenerator self-test] PASS (\(trialsPerType) trials per type)"
              : "[SolveScrambleGenerator self-test] FAILURES DETECTED — see above")
        return allPassed
    }
}
