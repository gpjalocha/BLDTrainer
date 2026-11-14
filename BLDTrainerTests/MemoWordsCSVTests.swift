import XCTest
@testable import BLDTrainer

/// `MemoWordsCSV` is the one part of the letter-pair import that can go wrong silently — a
/// mis-split line turns into a wrong memo word rather than an error — and it is pure, so it is
/// tested directly rather than through the file picker.
final class MemoWordsCSVTests: XCTestCase {

    func testDocumentedFormat() {
        let r = MemoWordsCSV.parse("AB,abelard\nAC,acorn\nBD,badger\n")
        XCTAssertEqual(r.words, ["AB": "abelard", "AC": "acorn", "BD": "badger"])
        XCTAssertTrue(r.skippedLines.isEmpty)
        XCTAssertTrue(r.duplicatePairs.isEmpty)
    }

    func testPairsAreUppercasedAndFieldsTrimmed() {
        let r = MemoWordsCSV.parse("ab , abelard \n  ac,acorn")
        XCTAssertEqual(r.words, ["AB": "abelard", "AC": "acorn"])
    }

    /// Excel under a comma-decimal locale writes `;`; some exports write tabs. Neither should
    /// need the user to reformat the file.
    func testSemicolonAndTabSeparators() {
        XCTAssertEqual(MemoWordsCSV.parse("AB;abelard\nAC;acorn").words,
                       ["AB": "abelard", "AC": "acorn"])
        XCTAssertEqual(MemoWordsCSV.parse("AB\tabelard\nAC\tacorn").words,
                       ["AB": "abelard", "AC": "acorn"])
    }

    /// A word containing the separator only survives if quotes are honoured.
    func testQuotedFieldKeepsSeparatorAndEscapedQuote() {
        let r = MemoWordsCSV.parse("AB,\"abelard, the monk\"\nAC,\"say \"\"acorn\"\"\"")
        XCTAssertEqual(r.words["AB"], "abelard, the monk")
        XCTAssertEqual(r.words["AC"], "say \"acorn\"")
    }

    /// A comma inside a word must not tip the separator vote away from the semicolon actually
    /// separating the columns.
    func testDominantSeparatorWinsOverCommasInsideWords() {
        let r = MemoWordsCSV.parse("AB;abelard, the monk\nAC;acorn, small\nBD;badger, striped")
        XCTAssertEqual(r.words, ["AB": "abelard, the monk",
                                 "AC": "acorn, small",
                                 "BD": "badger, striped"])
    }

    func testCRLFAndClassicMacLineEndingsAndBOM() {
        XCTAssertEqual(MemoWordsCSV.parse("\u{FEFF}AB,abelard\r\nAC,acorn\r\n").words,
                       ["AB": "abelard", "AC": "acorn"])
        XCTAssertEqual(MemoWordsCSV.parse("AB,abelard\rAC,acorn").words,
                       ["AB": "abelard", "AC": "acorn"])
    }

    /// A header row is the most common first line in an exported sheet; it must be skipped, not
    /// imported as a pair, and not abort the file.
    func testHeaderRowIsSkippedAndReported() {
        let r = MemoWordsCSV.parse("pair,word\nAB,abelard\n")
        XCTAssertEqual(r.words, ["AB": "abelard"])
        XCTAssertEqual(r.skippedLines, [1])
    }

    func testBlankLinesAreIgnoredWithoutBeingReported() {
        let r = MemoWordsCSV.parse("AB,abelard\n\n   \nAC,acorn\n")
        XCTAssertEqual(r.words.count, 2)
        XCTAssertTrue(r.skippedLines.isEmpty)
    }

    /// Pair strings are parsed as exactly two characters everywhere else in the app, so anything
    /// else would import a key that can never be looked up.
    func testWrongLengthPairsAndMissingWordsAreSkipped() {
        let r = MemoWordsCSV.parse("A,short\nABC,long\nAB,\nAC,acorn\nno-separator-line\n")
        XCTAssertEqual(r.words, ["AC": "acorn"])
        XCTAssertEqual(r.skippedLines, [1, 2, 3, 5])
    }

    func testDuplicatePairKeepsLastAndIsReported() {
        let r = MemoWordsCSV.parse("AB,first\nAC,acorn\nAB,second\n")
        XCTAssertEqual(r.words["AB"], "second")
        XCTAssertEqual(r.duplicatePairs, ["AB"])
    }

    /// Non-Latin letters are legal in the lettering scheme (any single character is), so the
    /// parser must count characters, not bytes.
    func testTwoCharacterPairOfNonASCIILetters() {
        let r = MemoWordsCSV.parse("ŁÓ,łódka")
        XCTAssertEqual(r.words, ["ŁÓ": "łódka"])
    }

    func testExtraColumnsAreIgnored() {
        let r = MemoWordsCSV.parse("AB,abelard,note,3\n")
        XCTAssertEqual(r.words, ["AB": "abelard"])
    }

    func testEmptyInputIsEmptyNotAnError() {
        let r = MemoWordsCSV.parse("")
        XCTAssertTrue(r.isEmpty)
        XCTAssertTrue(r.skippedLines.isEmpty)
    }

    // MARK: - Export

    /// Export exists so the import can be exercised — which is only true if it round-trips.
    func testEncodeRoundTripsThroughParse() {
        let words = ["AB": "abelard", "AC": "acorn", "ZZ": "zebra"]
        XCTAssertEqual(MemoWordsCSV.parse(MemoWordsCSV.encode(words)).words, words)
    }

    func testEncodeIsSortedAndInTheDocumentedFormat() {
        XCTAssertEqual(MemoWordsCSV.encode(["BD": "badger", "AB": "abelard"]),
                       "AB,abelard\nBD,badger\n")
    }

    /// A word containing the separator, a quote or a newline must come back byte-identical.
    func testEncodeQuotesAwkwardWordsAndTheySurvive() {
        let words = ["AB": "abelard, the monk", "AC": "say \"acorn\"", "AD": "two\nlines", "AE": "semi;colon"]
        let text = MemoWordsCSV.encode(words)
        XCTAssertTrue(text.contains("\"abelard, the monk\""))
        XCTAssertEqual(MemoWordsCSV.parse(text).words["AB"], "abelard, the monk")
        XCTAssertEqual(MemoWordsCSV.parse(text).words["AC"], "say \"acorn\"")
        XCTAssertEqual(MemoWordsCSV.parse(text).words["AE"], "semi;colon")
    }

    /// A full-size dictionary is the realistic export payload — every pair over the 24 lettering
    /// letters, with the kind of words a real list carries (diacritics, `|` alternatives, the
    /// separators and quotes that must survive quoting). Synthesized rather than read from a
    /// shipped constant: the app deliberately has no built-in dictionary (see `MemoMap`).
    func testFullSizeDictionaryRoundTrips() {
        let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWX")
        let flavours = ["żółw", "cat|kot", "abelard, the monk", "say \"acorn\"", "semi;colon",
                        "tab\tstop", "plain"]
        var words: [String: String] = [:]
        for (i, a) in letters.enumerated() {
            for (j, b) in letters.enumerated() where a != b {
                words["\(a)\(b)"] = "\(flavours[(i + j) % flavours.count])-\(i)\(j)"
            }
        }
        XCTAssertEqual(words.count, 24 * 23)
        XCTAssertEqual(MemoWordsCSV.parse(MemoWordsCSV.encode(words)).words, words)
    }

    // MARK: - Text encoding

    /// `AK,kałach` / `BG,bóg` / `CW,ćwiczyć` / `DU,duży` / `AB,bądz` in Windows-1250 — what
    /// Excel on a Polish Windows writes.
    private static let polishCP1250 = Data([
        0x41, 0x4B, 0x2C, 0x6B, 0x61, 0xB3, 0x61, 0x63, 0x68, 0x0A, // AK,kałach  (ł = B3)
        0x42, 0x47, 0x2C, 0x62, 0xF3, 0x67, 0x0A,                   // BG,bóg     (ó = F3)
        0x43, 0x57, 0x2C, 0xE6, 0x77, 0x69, 0x63, 0x7A, 0x79, 0xE6, 0x0A, // CW,ćwiczyć (ć = E6)
        0x44, 0x55, 0x2C, 0x64, 0x75, 0xBF, 0x79, 0x0A,             // DU,duży    (ż = BF)
        0x41, 0x42, 0x2C, 0x62, 0xB9, 0x64, 0x7A, 0x0A,             // AB,bądz    (ą = B9)
    ])

    private static let polishWords = ["AK": "kałach", "BG": "bóg", "CW": "ćwiczyć",
                                      "DU": "duży", "AB": "bądz"]

    /// The reported bug. The old chain was `[.utf8, .windowsCP1252, .isoLatin1]`, first match
    /// wins — and Windows-1252 accepts essentially every byte, so it always won for a non-UTF-8
    /// file (making `.isoLatin1` unreachable) and NEITHER of the two is a Central European
    /// encoding. A Polish dictionary imported with every accented letter replaced by a symbol.
    func testWindows1250FileIsNotReadAsWindows1252() {
        let oldChain = [String.Encoding.utf8, .windowsCP1252, .isoLatin1]
            .compactMap { String(data: Self.polishCP1250, encoding: $0) }.first
        XCTAssertEqual(oldChain?.contains("ka³ach"), true, "precondition: the old chain mangled it")

        let decoded = MemoWordsCSV.decode(Self.polishCP1250)
        XCTAssertEqual(decoded?.encoding, .windowsCP1250)
        XCTAssertEqual(decoded.map { MemoWordsCSV.parse($0.text).words }, Self.polishWords)
    }

    func testUTF8IsDetectedAndNeverCalledAGuess() {
        let decoded = MemoWordsCSV.decode(Data("AK,kałach\nBG,bóg\n".utf8))
        XCTAssertEqual(decoded?.encoding, .utf8)
        XCTAssertEqual(decoded?.guessed, false)
        XCTAssertEqual(decoded?.ambiguous, false)
        XCTAssertEqual(decoded.map { MemoWordsCSV.parse($0.text).words },
                       ["AK": "kałach", "BG": "bóg"])
    }

    /// A Western European file must not be dragged onto the Central European codepage: nothing
    /// scores badly either way, so the tie has to fall to the commoner encoding.
    func testWesternEuropeanFileStaysOnWindows1252() {
        // AB,café / CD,naïve
        let data = Data([0x41, 0x42, 0x2C, 0x63, 0x61, 0x66, 0xE9, 0x0A,
                         0x43, 0x44, 0x2C, 0x6E, 0x61, 0xEF, 0x76, 0x65, 0x0A])
        let decoded = MemoWordsCSV.decode(data)
        XCTAssertEqual(decoded?.encoding, .windowsCP1252)
        XCTAssertEqual(decoded.map { MemoWordsCSV.parse($0.text).words },
                       ["AB": "café", "CD": "naïve"])
    }

    /// `ambiguous` describes the FILE, not one decoding of it, so it survives the user naming an
    /// encoding. The import dialog offers its encoding buttons on this flag — tying them to
    /// `guessed` instead would hide them the moment they were used, making a first wrong choice
    /// permanent.
    func testAmbiguitySurvivesAForcedEncoding() {
        XCTAssertEqual(MemoWordsCSV.decode(Self.polishCP1250)?.ambiguous, true)
        for encoding in MemoWordsCSV.encodings {
            guard let forced = MemoWordsCSV.decode(Self.polishCP1250, forcing: encoding) else { continue }
            XCTAssertEqual(forced.encoding, encoding)
            XCTAssertEqual(forced.guessed, false)
            XCTAssertTrue(forced.ambiguous, "\(encoding) forced on a non-UTF-8 file")
        }
    }

    func testValidUTF8IsNeverAmbiguousEvenWhenAnotherEncodingIsForced() {
        let data = Data("AK,kałach\n".utf8)
        XCTAssertEqual(MemoWordsCSV.decode(data)?.ambiguous, false)
        XCTAssertEqual(MemoWordsCSV.decode(data, forcing: .windowsCP1250)?.ambiguous, false)
    }

    /// UTF-8 is the one candidate that can fail, which is why the import filters the buttons it
    /// offers by what actually decodes rather than listing all four.
    func testForcingUTF8OnNonUTF8BytesFails() {
        XCTAssertNil(MemoWordsCSV.decode(Self.polishCP1250, forcing: .utf8))
    }

    /// The accented sample is what a reader actually judges the encoding by, so it has to come
    /// from the file rather than from a label.
    func testAccentedSampleComesFromTheFile() {
        XCTAssertEqual(MemoWordsCSV.decode(Self.polishCP1250)?.accentedSample, "kałach")
        XCTAssertEqual(MemoWordsCSV.decode(Self.polishCP1250, forcing: .windowsCP1252)?.accentedSample,
                       "ka³ach")
        // A pure-ASCII file has nothing to show, and must not invent something.
        XCTAssertNil(MemoWordsCSV.decode(Data("AB,abelard\n".utf8))?.accentedSample)
    }

    /// Exports carry a UTF-8 BOM so Excel on Windows does not open them in the system ANSI
    /// codepage — the round trip that turns a good dictionary into a Windows-1250 one.
    func testBOMPrefixedExportReimportsAsUTF8() {
        let exported = Data("\u{FEFF}".utf8) + Data(MemoWordsCSV.encode(Self.polishWords).utf8)
        let decoded = MemoWordsCSV.decode(exported)
        XCTAssertEqual(decoded?.encoding, .utf8)
        XCTAssertEqual(decoded.map { MemoWordsCSV.parse($0.text).words }, Self.polishWords)
    }
}
