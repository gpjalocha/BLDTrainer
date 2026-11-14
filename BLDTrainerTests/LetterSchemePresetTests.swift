import XCTest
@testable import BLDTrainer

/// The published-scheme presets are 48 hand-transcribed letters each, read off blddb's net. A
/// transcription slip wouldn't crash anything — it would silently mislabel one sticker forever —
/// so the structural invariants and the well-known Speffz assignments are asserted here.
final class LetterSchemePresetTests: XCTestCase {

    /// `DisplayLetters` inverts these maps and the scheme editor swaps on collision: a repeated
    /// letter within one piece kind would make a case unaddressable.
    func testEveryPresetIsAComplete48StickerBijection() {
        for preset in LetterSchemePreset.allCases {
            let s = preset.scheme
            XCTAssertEqual(s.corners.count, 24, "\(preset.title) corners")
            XCTAssertEqual(s.edges.count, 24, "\(preset.title) edges")
            XCTAssertEqual(Set(s.corners.values).count, 24, "\(preset.title) corner letters must be distinct")
            XCTAssertEqual(Set(s.edges.values).count, 24, "\(preset.title) edge letters must be distinct")
            XCTAssertEqual(Set(s.corners.keys), Set(StickerMap.corners.keys), "\(preset.title) corner stickers")
            XCTAssertEqual(Set(s.edges.keys), Set(StickerMap.edges.keys), "\(preset.title) edge stickers")
            XCTAssertTrue(s.corners.values.allSatisfy { $0.count == 1 }, "\(preset.title): letters are single characters")
            XCTAssertTrue(s.edges.values.allSatisfy { $0.count == 1 }, "\(preset.title): letters are single characters")
        }
    }

    /// Speffz is fixed and public — if the entryOrder mapping were off by a face or a cell, these
    /// would be the first thing to break.
    func testSpeffzMatchesThePublishedScheme() {
        let s = LetterSchemePreset.speffz.scheme
        // U face, clockwise from UBL.
        XCTAssertEqual(s.corners["UBL"], "A")
        XCTAssertEqual(s.corners["UBR"], "B")
        XCTAssertEqual(s.corners["UFR"], "C")
        XCTAssertEqual(s.corners["UFL"], "D")
        XCTAssertEqual(s.edges["UB"], "A")
        XCTAssertEqual(s.edges["UR"], "B")
        XCTAssertEqual(s.edges["UF"], "C")
        XCTAssertEqual(s.edges["UL"], "D")
        // Face starts: L=E, F=I, R=M, B=Q, D=U — corners and edges alike.
        XCTAssertEqual(s.corners["LBU"], "E")
        XCTAssertEqual(s.corners["FLU"], "I")
        XCTAssertEqual(s.corners["RFU"], "M")
        XCTAssertEqual(s.corners["BRU"], "Q")
        XCTAssertEqual(s.corners["DFL"], "U")
        XCTAssertEqual(s.edges["LU"], "E")
        XCTAssertEqual(s.edges["FU"], "I")
        XCTAssertEqual(s.edges["RU"], "M")
        XCTAssertEqual(s.edges["BU"], "Q")
        XCTAssertEqual(s.edges["DF"], "U")
    }

    /// Chichu is a different scheme, not a relabelling of Speffz.
    func testChichuDiffersFromSpeffz() {
        XCTAssertNotEqual(LetterSchemePreset.chichu.scheme.corners,
                          LetterSchemePreset.speffz.scheme.corners)
        XCTAssertNotEqual(LetterSchemePreset.chichu.scheme.edges,
                          LetterSchemePreset.speffz.scheme.edges)
    }

    func testMatchingRecognisesEachPresetAndRejectsACustomScheme() {
        for preset in LetterSchemePreset.allCases {
            let s = preset.scheme
            XCTAssertEqual(LetterSchemePreset.matching(corners: s.corners, edges: s.edges), preset)
        }
        var custom = LetterSchemePreset.speffz.scheme
        // Swap two corner letters — still a valid scheme, but no longer a published one.
        let a = custom.corners["UBL"], b = custom.corners["UBR"]
        custom.corners["UBL"] = b
        custom.corners["UBR"] = a
        XCTAssertNil(LetterSchemePreset.matching(corners: custom.corners, edges: custom.edges))
    }

    /// The app's own default scheme is neither preset — the picker must show "custom" for it
    /// rather than a bogus checkmark.
    func testShippedDefaultIsNotAPreset() {
        XCTAssertNil(LetterSchemePreset.matching(corners: LetterStickers.defaultCornerLetters,
                                                 edges: LetterStickers.defaultEdgeLetters))
    }
}
