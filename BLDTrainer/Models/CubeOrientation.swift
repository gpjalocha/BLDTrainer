import Foundation

// MARK: - Cube colors

/// The six sticker colors. Raw values persist in UserDefaults (Settings tab orientation).
enum CubeColor: String, CaseIterable, Codable {
    case white, yellow, red, orange, green, blue

    var opposite: CubeColor {
        switch self {
        case .white:  return .yellow
        case .yellow: return .white
        case .red:    return .orange
        case .orange: return .red
        case .green:  return .blue
        case .blue:   return .green
        }
    }

    var label: String { rawValue.capitalized }

    /// Unit vector of the face carrying this color in WCA standard orientation
    /// (white top, green front): x = R, y = U, z = F.
    fileprivate var wcaVector: SIMD3<Int> {
        switch self {
        case .white:  return SIMD3(0, 1, 0)
        case .yellow: return SIMD3(0, -1, 0)
        case .green:  return SIMD3(0, 0, 1)
        case .blue:   return SIMD3(0, 0, -1)
        case .red:    return SIMD3(1, 0, 0)
        case .orange: return SIMD3(-1, 0, 0)
        }
    }

    fileprivate static func color(forWCAVector v: SIMD3<Int>) -> CubeColor {
        allCases.first { $0.wcaVector == v }!
    }
}

// MARK: - Cube orientation

/// The user's solving orientation, defined by which color faces up and which faces front
/// (the Settings tab's two color rows). Everything orientation-dependent in the app derives
/// from this one struct: the physical color on each user-frame face (cube net rendering),
/// the hardware WCA-frame move -> user-frame face mapping (`BluetoothManager`), and the
/// user-frame move strings (`MoveOrientation`). The default (white top, red front)
/// reproduces the previously hardcoded tables exactly.
struct CubeOrientation: Equatable {
    let top: CubeColor
    let front: CubeColor

    /// Physical color on each user-frame face, indexed U=0, R=1, F=2, D=3, L=4, B=5
    /// (CubeState's face order).
    let userFaceColors: [CubeColor]

    /// WCA move pair (order F,B,U,D,L,R — pair = wcaIndex >> 1) -> user-frame face index.
    /// Default orientation: [4, 1, 0, 3, 5, 2].
    let wcaPairToFace: [Int]

    /// wcaIndex (0-11, pair order F F' B B' U U' D D' L L' R R') -> move string in the
    /// user's frame. Default orientation: L L' R R' U U' D D' B B' F F'.
    let userMoves: [String]

    static let `default` = CubeOrientation(top: .white, front: .red)!

    /// Top and front must be different, non-opposite colors (they share an edge).
    static func isValidPair(top: CubeColor, front: CubeColor) -> Bool {
        front != top && front != top.opposite
    }

    init?(top: CubeColor, front: CubeColor) {
        guard Self.isValidPair(top: top, front: front) else { return nil }
        self.top = top
        self.front = front

        // Right face color = cross product of up and front axes (right-handed frame).
        let u = top.wcaVector, f = front.wcaVector
        let r = SIMD3(u.y * f.z - u.z * f.y,
                      u.z * f.x - u.x * f.z,
                      u.x * f.y - u.y * f.x)
        let right = CubeColor.color(forWCAVector: r)

        let colors = [top, right, front, top.opposite, right.opposite, front.opposite]
        userFaceColors = colors

        // A physical turn of the WCA face carrying color c is a turn of whichever
        // user-frame face c sits on. WCA pair order F,B,U,D,L,R, standard scheme colors:
        let wcaPairColors: [CubeColor] = [.green, .blue, .white, .yellow, .orange, .red]
        let pairToFace = wcaPairColors.map { colors.firstIndex(of: $0)! }
        wcaPairToFace = pairToFace

        let faceNames = ["U", "R", "F", "D", "L", "B"]
        userMoves = (0..<12).map { faceNames[pairToFace[$0 >> 1]] + ($0 & 1 == 1 ? "'" : "") }
    }
}
