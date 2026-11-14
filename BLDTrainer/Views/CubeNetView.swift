import SwiftUI

/// Renders a flattened cube net (cross layout) from a 54-character URFDLB facelet string,
/// as produced by `CubeState.asString()`.
struct CubeNetView: View {
    let facelets: String

    // Re-render when the user changes the solving orientation (top/front colors).
    @ObservedObject private var settings = AppSettings.shared

    private let cellSize: CGFloat = 18
    private let cellSpacing: CGFloat = 1

    private var faceSize: CGFloat { cellSize * 3 + cellSpacing * 2 }

    private var chars: [Character] { Array(facelets) }

    private func faceColors(_ faceIndex: Int) -> [Color] {
        guard chars.count == 54 else { return Array(repeating: .gray, count: 9) }
        let start = faceIndex * 9
        return chars[start..<(start + 9)].map(colorFor)
    }

    // CubeState's internal face indices are tracked in the user's solving orientation
    // (Settings tab top/front colors; default red-front, white-top), not WCA standard
    // (green-front). The face-letter -> physical-color mapping comes from
    // AppSettings.orientation, matching BluetoothManager's wcaPairToFace mapping.
    private static let faceLetterToIndex: [Character: Int] =
        ["U": 0, "R": 1, "F": 2, "D": 3, "L": 4, "B": 5]

    private func colorFor(_ c: Character) -> Color {
        guard let face = Self.faceLetterToIndex[c] else { return .gray }
        return settings.orientation.userFaceColors[face].swiftUIColor
    }

    var body: some View {
        VStack(spacing: cellSpacing) {
            HStack(spacing: cellSpacing) {
                placeholder
                FaceGrid(colors: faceColors(0), cellSize: cellSize, spacing: cellSpacing) // U
                placeholder
                placeholder
            }
            HStack(spacing: cellSpacing) {
                FaceGrid(colors: faceColors(4), cellSize: cellSize, spacing: cellSpacing) // L
                FaceGrid(colors: faceColors(2), cellSize: cellSize, spacing: cellSpacing) // F
                FaceGrid(colors: faceColors(1), cellSize: cellSize, spacing: cellSpacing) // R
                FaceGrid(colors: faceColors(5), cellSize: cellSize, spacing: cellSpacing) // B
            }
            HStack(spacing: cellSpacing) {
                placeholder
                FaceGrid(colors: faceColors(3), cellSize: cellSize, spacing: cellSpacing) // D
                placeholder
                placeholder
            }
        }
    }

    private var placeholder: some View {
        Color.clear.frame(width: faceSize, height: faceSize)
    }
}

extension CubeColor {
    var swiftUIColor: Color {
        switch self {
        case .white:  return .white
        case .yellow: return .yellow
        case .red:    return .red
        case .orange: return .orange
        case .green:  return .green
        case .blue:   return .blue
        }
    }

    /// Legible text color for a letter drawn on this sticker color.
    var contrastingTextColor: Color {
        switch self {
        case .blue, .red, .green: return .white
        case .white, .yellow, .orange: return .black
        }
    }
}

private struct FaceGrid: View {
    let colors: [Color]
    let cellSize: CGFloat
    let spacing: CGFloat

    var body: some View {
        VStack(spacing: spacing) {
            ForEach(0..<3, id: \.self) { row in
                HStack(spacing: spacing) {
                    ForEach(0..<3, id: \.self) { col in
                        let idx = row * 3 + col
                        Rectangle()
                            .fill(idx < colors.count ? colors[idx] : Color.gray)
                            .frame(width: cellSize, height: cellSize)
                            .overlay(Rectangle().stroke(Color.black.opacity(0.4), lineWidth: 0.5))
                    }
                }
            }
        }
    }
}

#Preview {
    CubeNetView(facelets: CubeState.solved.asString())
        .padding()
}
