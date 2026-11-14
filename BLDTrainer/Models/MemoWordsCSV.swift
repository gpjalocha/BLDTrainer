import Foundation

/// Reads a letter-pair → memo-word dictionary out of a CSV file, so a user can bring the word
/// list they already keep in a spreadsheet instead of typing several hundred rows into
/// `MemoDictionaryEditorView`.
///
/// The documented format is one pair per line, `AB,abelard` — first column the letter pair,
/// second the word. Everything beyond that is leniency, because these files come out of Excel,
/// Numbers and Google Sheets in whatever shape those chose: `;` and tab separators (what Excel
/// writes under a comma-decimal locale) are accepted alongside `,`, CRLF and classic-Mac CR line
/// endings are normalized, a UTF-8 BOM is stripped, and quoted fields follow RFC 4180 (`""` is a
/// literal quote inside a quoted field) so a word containing the separator survives.
///
/// Nothing is rejected wholesale: a line that doesn't parse — a header row, a stray note, a pair
/// that isn't two characters — is skipped and reported, so the caller can tell the user what was
/// ignored rather than failing the whole import over row 1.
///
/// Pure string in, dictionary out: no file system, no settings access (see `MemoWordsCSVTests`).
enum MemoWordsCSV {

    struct ParseResult {
        /// Pair (uppercased, exactly 2 characters) → word, in the file's own wording.
        var words: [String: String] = [:]
        /// 1-based numbers of the non-blank lines that were ignored.
        var skippedLines: [Int] = []
        /// Pairs listed more than once; the last occurrence won.
        var duplicatePairs: [String] = []

        var isEmpty: Bool { words.isEmpty }
    }

    /// Separators tried, in preference order when a file uses several.
    private static let separators: [Character] = [",", ";", "\t"]

    // MARK: - Text encoding

    /// Encodings a picked file is tried in, in tie-break order.
    ///
    /// UTF-8 is the only one that can be *ruled out*: invalid byte sequences make
    /// `String(data:encoding: .utf8)` return nil. Every legacy single-byte encoding below accepts
    /// essentially any byte, so a wrong one produces valid-looking nonsense rather than a failure
    /// — which is why `decode` scores them and why the caller is expected to SHOW its answer.
    ///
    /// Windows-1252 leads the legacy list because it is the commonest worldwide; a genuinely
    /// Central European file never reaches that tie-break, because the scoring has already
    /// rejected Windows-1252 for it.
    static let legacyEncodings: [String.Encoding] = [.windowsCP1252, .windowsCP1250, .isoLatin2]
    static let encodings: [String.Encoding] = [.utf8] + legacyEncodings

    static func encodingLabel(_ encoding: String.Encoding) -> String {
        switch encoding {
        case .utf8: return "Unicode (UTF-8)"
        case .windowsCP1252: return "Windows-1252 (Western European)"
        case .windowsCP1250: return "Windows-1250 (Central European)"
        case .isoLatin2: return "ISO-8859-2 (Latin-2)"
        default: return "\(encoding)"
        }
    }

    struct DecodeResult {
        let text: String
        let encoding: String.Encoding
        /// True when this decoding was inferred rather than named by the caller.
        let guessed: Bool
        /// True when the bytes are not valid UTF-8, so NO encoding can be proven for this file.
        ///
        /// Deliberately independent of `guessed`: it describes the FILE, not this particular
        /// decoding, so it stays true after the user has chosen one. A UI that stops offering the
        /// choice once a choice is made lets a first wrong answer become permanent.
        let ambiguous: Bool

        /// The first word-ish run containing a non-ASCII character — the only thing that actually
        /// tells a user whether the encoding is right, so the picker shows it.
        var accentedSample: String? {
            text.split(whereSeparator: { $0 == "," || $0 == ";" || $0 == "\t" || $0.isNewline })
                .first { $0.contains { !$0.isASCII } }
                .map { String($0).trimmingCharacters(in: .whitespaces) }
        }
    }

    /// Characters that belong in a word list: letters (with their combining marks), decimal
    /// digits, spaces and ordinary punctuation.
    ///
    /// Note `.decimalNumber` rather than "any number". That distinction is the whole heuristic:
    /// reading a Central European file as Windows-1252 turns `ł` into `³` and `ą` into `¹` —
    /// category `otherNumber` — and `ż` into `¿`. Those three are what give the wrong encoding a
    /// nonzero score, because the other Polish letters (`ć`→`æ`, `ę`→`ê`, `ń`→`ñ`) land on
    /// perfectly ordinary letters that no character-class test can object to.
    private static let allowedPunctuation = Set(".,;:!?'\"`^~()[]{}<>@#&*+=_/\\|%$€£-".unicodeScalars)

    private static func isPlausible(_ scalar: Unicode.Scalar) -> Bool {
        if scalar == "\n" || scalar == "\r" || scalar == "\t" { return true }
        if allowedPunctuation.contains(scalar) { return true }
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .nonspacingMark, .spacingMark, .enclosingMark,
             .decimalNumber, .spaceSeparator:
            return true
        default:
            return false
        }
    }

    /// How many characters have no business being in a word list.
    private static func implausibleCount(_ text: String) -> Int {
        text.unicodeScalars.reduce(0) { $0 + (isPlausible($1) ? 0 : 1) }
    }

    /// Turns the bytes of a picked file into text.
    ///
    /// The old version tried `[.utf8, .windowsCP1252, .isoLatin1]` in order and took the first
    /// that decoded. Two things were wrong with that. Windows-1252 accepts almost every byte, so
    /// it always won for a non-UTF-8 file and `.isoLatin1` was unreachable; and NEITHER of them
    /// is a Central European encoding, so a dictionary saved by Excel on a Polish Windows (which
    /// is Windows-1250) imported with every `ł` as `³`, `ą` as `¹` and `ż` as `¿` — a
    /// successful-looking import over corrupted words.
    ///
    /// Pass `forcing` to skip the inference and honour the user's own choice.
    static func decode(_ data: Data, forcing forced: String.Encoding? = nil) -> DecodeResult? {
        let ambiguous = String(data: data, encoding: .utf8) == nil

        if let forced {
            guard let text = String(data: data, encoding: forced) else { return nil }
            return DecodeResult(text: text, encoding: forced, guessed: false, ambiguous: ambiguous)
        }
        if !ambiguous, let text = String(data: data, encoding: .utf8) {
            return DecodeResult(text: text, encoding: .utf8, guessed: false, ambiguous: false)
        }
        // Every remaining candidate will "work", so pick the least implausible rather than the
        // first that happens to decode.
        var best: DecodeResult?
        var bestScore = Int.max
        for encoding in legacyEncodings {
            guard let text = String(data: data, encoding: encoding) else { continue }
            let score = implausibleCount(text)
            if score < bestScore {
                bestScore = score
                best = DecodeResult(text: text, encoding: encoding, guessed: true, ambiguous: true)
            }
        }
        return best
    }

    // MARK: - Export

    /// Writes the dictionary back out in the documented format, pair-sorted, so an export can be
    /// edited in a spreadsheet and imported again. Round-trips through `parse` (tested): a word
    /// containing the separator, a quote or a newline is quoted RFC-4180 style.
    static func encode(_ words: [String: String]) -> String {
        words.keys.sorted()
            .map { "\($0),\(quoteIfNeeded(words[$0] ?? ""))\n" }
            .joined()
    }

    private static func quoteIfNeeded(_ field: String) -> String {
        guard field.contains(where: { $0 == "\"" || $0 == "\n" || separators.contains($0) }) else {
            return field
        }
        return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    static func parse(_ text: String) -> ParseResult {
        var result = ParseResult()
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
        let separator = dominantSeparator(in: normalized)

        var seen = Set<String>()
        var duplicates = Set<String>()
        for (i, rawLine) in normalized.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let lineNumber = i + 1
            let line = String(rawLine)
            // Blank lines are structure, not errors — never reported.
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }

            let fields = splitFields(line, separator: separator)
            guard fields.count >= 2 else { result.skippedLines.append(lineNumber); continue }
            let pair = fields[0].trimmingCharacters(in: .whitespaces).uppercased()
            let word = fields[1].trimmingCharacters(in: .whitespaces)
            // Two characters exactly: pair strings are parsed as fixed-width everywhere else in
            // the app (times keys, memo lookups), and a longer "pair" would never be looked up.
            guard pair.count == 2, !word.isEmpty else {
                result.skippedLines.append(lineNumber)
                continue
            }
            if !seen.insert(pair).inserted { duplicates.insert(pair) }
            result.words[pair] = word
        }
        result.duplicatePairs = duplicates.sorted()
        return result
    }

    /// The separator that makes the most lines parse as "pair, word".
    ///
    /// Deliberately not "the character that occurs most": a semicolon-separated list whose words
    /// contain commas (`AB;abelard, the monk`) has just as many commas as semicolons, and picking
    /// the comma would import the whole `AB;abelard` as a pair — i.e. import nothing. Scoring by
    /// what actually yields a 2-character pair plus a non-empty word settles those files on the
    /// separator that works instead of on a character count.
    private static func dominantSeparator(in text: String) -> Character {
        let lines = text.split(separator: "\n").map(String.init)
        var best = separators[0]
        var bestScore = -1
        for candidate in separators {
            let score = lines.reduce(0) { score, line in
                let fields = splitFields(line, separator: candidate)
                guard fields.count >= 2,
                      fields[0].trimmingCharacters(in: .whitespaces).count == 2,
                      !fields[1].trimmingCharacters(in: .whitespaces).isEmpty else { return score }
                return score + 1
            }
            if score > bestScore {
                best = candidate
                bestScore = score
            }
        }
        return best
    }

    /// RFC 4180 field split: quotes protect the separator, `""` inside a quoted field is one
    /// literal quote.
    private static func splitFields(_ line: String, separator: Character) -> [String] {
        var fields: [String] = []
        var current = ""
        var inQuotes = false
        var iterator = line.makeIterator()
        var pending: Character? = iterator.next()

        while let ch = pending {
            pending = iterator.next()
            if ch == "\"" {
                if inQuotes, pending == "\"" {
                    current.append("\"")
                    pending = iterator.next()
                } else {
                    inQuotes.toggle()
                }
            } else if ch == separator, !inQuotes {
                fields.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        fields.append(current)
        return fields
    }
}
