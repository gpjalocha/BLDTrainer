// Golden-vector harness for the BLD case generators.
//
// Concatenated after CubeState.swift + CubeOrientation.swift + BLDData.swift +
// BLDPairGenerator.swift by generate.sh. Those files reach for `AppSettings.shared` (buffers,
// lettering, memo words), which in the app is a UserDefaults-backed ObservableObject — far too
// much to drag into a script. This stub supplies exactly the surface they touch, seeded with
// the shipped defaults, so the printed vectors are what a fresh install generates.

// ---- stubs ----
enum SolveOrder: String { case ceec, ecce }

struct LetterSchemePreset { let scheme: (corners: [String: String], edges: [String: String]) }

final class AppSettings {
    static let shared = AppSettings()
    var edgeBuffers = BLDBuffers.defaultEdges
    var cornerBuffers = BLDBuffers.defaultCorners
    var memoWords: [String: String] = [:]
    var cornerLetters = LetterStickers.defaultCornerLetters
    var edgeLetters = LetterStickers.defaultEdgeLetters
    var orientation = CubeOrientation.default
    struct LetterTables {
        let cornerDisplay: [String: String]
        let edgeDisplay: [String: String]
        init(cornerLetters: [String: String], edgeLetters: [String: String]) {
            cornerDisplay = Dictionary(uniqueKeysWithValues: LetterStickers.corners.map {
                (letter, sticker) in (letter, cornerLetters[sticker] ?? letter)
            })
            edgeDisplay = Dictionary(uniqueKeysWithValues: LetterStickers.edges.map {
                (letter, sticker) in (letter, edgeLetters[sticker] ?? letter)
            })
        }
    }
    lazy var letterTables = LetterTables(cornerLetters: cornerLetters, edgeLetters: edgeLetters)
}

// ---- golden vector harness ----
func stateKey(_ s: CubeState) -> String {
    (s.cp.map(String.init) + ["|"] + s.co.map(String.init) + ["|"]
     + s.ep.map(String.init) + ["|"] + s.eo.map(String.init)).joined(separator: "")
}

print("### marathonPool corner UFR")
print(BLDPairGenerator.marathonPool(type: .corner, buffer: "UFR").joined(separator: " "))
print("### marathonPool edge UF")
print(BLDPairGenerator.marathonPool(type: .edge, buffer: "UF").joined(separator: " "))
print("### marathonPool edge UR (third float)")
print(BLDPairGenerator.marathonPool(type: .edge, buffer: "UR").joined(separator: " "))

print("### expectedState corner UFR")
for pair in ["AJ", "JA", "BD", "EK", "TZ"] {
    let s = BLDPairGenerator.expectedState(type: .corner, buffer: "UFR", pair: pair)
    print("\(pair) \(s.map(stateKey) ?? "nil")")
}
print("### expectedState edge UF")
for pair in ["AB", "BA", "CD", "JL", "SU"] {
    let s = BLDPairGenerator.expectedState(type: .edge, buffer: "UF", pair: pair)
    print("\(pair) \(s.map(stateKey) ?? "nil")")
}

print("### ltct")
for c in BLDPairGenerator.generateLTCTCases() { print("\(c.pair) \(c.subset) \(stateKey(c.state))") }
print("### corner3twist")
for c in BLDPairGenerator.generateCorner3TwistCases() { print("\(c.pair) \(c.subset) \(stateKey(c.state))") }
print("### corner2twist")
for c in BLDPairGenerator.generateCorner2TwistCases() { print("\(c.pair) \(c.subset) \(stateKey(c.state))") }
print("### edgetwist")
for c in BLDPairGenerator.generateEdgeTwistCases() { print("\(c.pair) \(stateKey(c.state))") }
print("### parity ceec UFR UF-UR")
for c in BLDPairGenerator.generateParityCases(order: .ceec, buffer: "UFR", swap: "UF-UR") {
    print("\(c.letter) \(stateKey(c.state))")
}
print("### parity ecce UF UFR-UBR")
for c in BLDPairGenerator.generateParityCases(order: .ecce, buffer: "UF", swap: "UFR-UBR") {
    print("\(c.letter) \(stateKey(c.state))")
}
print("### labelLetters")
for (pair, type) in [("AJ", PieceType.ltct), ("XJ", .corner2Twist), ("JB", .corner2Twist),
                     ("AB", .corner), ("AB", .edge)] {
    let l = BLDPairGenerator.labelLetters(forPair: pair, type: type)
    print("\(pair) \(type.rawValue) \(l.pair) \(l.extra ?? "-")")
}
