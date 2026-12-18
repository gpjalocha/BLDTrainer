import Foundation

// MARK: - BLD Buffers
// Single source of truth for the user's buffer priority, in float order (mainest first).
// Used to order pieces "buffer-first" when labeling parity / outside-buffer cycles, and as
// the float order for pair generation. Backed by the Settings tab's "Buffers" section
// (`AppSettings.edgeBuffers`/`cornerBuffers`). Entries are ORIENTED sticker names — the
// user can store the same buffer in any of its orientations ("UF" vs "FU", "UFR" vs
// "RFU"), so consumers must match entries by PIECE (`rank`/`isMainBuffer`), never by
// exact string comparison.
struct BLDBuffers {
    /// Fresh-install defaults (also the fallback when the persisted list decodes empty).
    static let defaultEdges = ["UF", "UB", "UR", "UL", "FR", "FL", "FD", "BR", "DB"]
    static let defaultCorners = ["UFR", "UBR"]

    /// Edge buffers, priority order: first entry is the main buffer, the rest are floats.
    static var edges: [String] { AppSettings.shared.edgeBuffers }
    /// Corner buffers, priority order: first entry is the main buffer.
    static var corners: [String] { AppSettings.shared.cornerBuffers }

    static func order(_ type: PieceType) -> [String] { type == .edge ? edges : corners }

    private static func stickerMap(_ type: PieceType) -> [String: (Int, Int)] {
        type == .edge ? StickerMap.edges : StickerMap.corners
    }

    /// Buffer-priority index of a physical piece (nil = not a declared buffer). Piece-based,
    /// so any stored orientation of a buffer sticker matches.
    static func rank(ofPiece piece: Int, type: PieceType) -> Int? {
        let sm = stickerMap(type)
        return order(type).firstIndex { sm[$0]?.0 == piece }
    }

    /// Buffer-priority index of a sticker's piece (nil = not a declared buffer).
    static func rank(of sticker: String, type: PieceType) -> Int? {
        guard let piece = stickerMap(type)[sticker]?.0 else { return nil }
        return rank(ofPiece: piece, type: type)
    }

    /// Whether `sticker` is (any orientation of) the main buffer piece.
    static func isMainBuffer(_ sticker: String, type: PieceType) -> Bool {
        rank(of: sticker, type: type) == 0
    }

    /// The sticker a piece is shot FROM: the user's declared buffer sticker when the piece is one
    /// of their buffers (stored in any orientation — "FU", "RFU"), else its home sticker.
    static func shootingSticker(ofPiece piece: Int, type: PieceType) -> (name: String, ori: Int) {
        if let rank = rank(ofPiece: piece, type: type) {
            let name = order(type)[rank]
            return (name, stickerMap(type)[name]?.1 ?? 0)
        }
        let rev = type == .edge ? StickerMap.edgesRev : StickerMap.cornersRev
        return (rev[0]?[piece] ?? "?", 0)
    }

    /// The same physical sticker rotated one orientation step: DF→FD→DF; UFR→RFU→FRU→UFR
    /// (clockwise around the piece). Backs the Settings buffer chips' rotate button.
    static func rotated(_ sticker: String, type: PieceType) -> String {
        guard let (piece, ori) = stickerMap(type)[sticker] else { return sticker }
        let n = type == .edge ? 2 : 3
        let rev = type == .edge ? StickerMap.edgesRev : StickerMap.cornersRev
        return rev[(ori + 1) % n]?[piece] ?? sticker
    }
}

// MARK: - Sticker Map
// Maps sticker name (e.g. "UFR") -> (pieceIndex, orientationIndex)
// Mirrors JS sticker_map

struct StickerMap {
    static let edges: [String: (Int, Int)] = [
        "UR":(0,0),"UF":(1,0),"UL":(2,0),"UB":(3,0),
        "DR":(4,0),"DF":(5,0),"DL":(6,0),"DB":(7,0),
        "FR":(8,0),"FL":(9,0),"BL":(10,0),"BR":(11,0),
        "RU":(0,1),"FU":(1,1),"LU":(2,1),"BU":(3,1),
        "RD":(4,1),"FD":(5,1),"LD":(6,1),"BD":(7,1),
        "RF":(8,1),"LF":(9,1),"LB":(10,1),"RB":(11,1)
    ]
    static let corners: [String: (Int, Int)] = [
        "UFR":(0,0),"UFL":(1,0),"UBL":(2,0),"UBR":(3,0),
        "DFR":(4,0),"DFL":(5,0),"DBL":(6,0),"DBR":(7,0),
        "RFU":(0,1),"FLU":(1,1),"LBU":(2,1),"BRU":(3,1),
        "FDR":(4,1),"LDF":(5,1),"BDL":(6,1),"RBD":(7,1),
        "FRU":(0,2),"LFU":(1,2),"BLU":(2,2),"RBU":(3,2),
        "RDF":(4,2),"FDL":(5,2),"LBD":(6,2),"BDR":(7,2)
    ]

    // Reverse maps: (pieceIndex, orientationIndex) -> sticker name
    static let edgesRev: [Int: [Int: String]] = {
        var result: [Int: [Int: String]] = [:]
        for (name, val) in edges {
            if result[val.1] == nil { result[val.1] = [:] }
            result[val.1]![val.0] = name
        }
        return result
    }()

    static let cornersRev: [Int: [Int: String]] = {
        var result: [Int: [Int: String]] = [:]
        for (name, val) in corners {
            if result[val.1] == nil { result[val.1] = [:] }
            result[val.1]![val.0] = name
        }
        return result
    }()
}

// MARK: - Letter Stickers
// Maps letter -> sticker name for each buffer
// Mirrors JS letter_stickers (your personal BLD lettering scheme)

struct LetterStickers {
    // Master lettering: letter -> sticker, covering ALL stickers (buffer pieces included).
    // These are the CANONICAL letters — the permanent identity of every case. Storage keys
    // (TimesStorage pairs), case generation, and the menu's selection sets all live in
    // canonical letters forever, so a user scheme change never touches recorded data.
    // The user-editable scheme (Settings tab) is a pure DISPLAY layer: remap canonical
    // letters to the user's at render time via `DisplayLetters`, never store the result.
    // The scheme is buffer-independent; a specific buffer's valid-target set is *derived*
    // (see letterMap(for:)) by excluding the pieces of that buffer and every earlier float
    // buffer in BLDBuffers — so adding, rotating, or reordering buffers (Settings tab) is a
    // change in the BLDBuffers lists, never new lettering tables.
    static let corners: [String: String] = [
        "A":"UBL","B":"UFL","C":"UBR","D":"LBU","E":"DFR",
        "F":"DFL","G":"DBL","H":"DBR","I":"BRU","J":"FLU",
        "K":"FDL","L":"FDR","M":"BLU","P":"BDL","O":"BDR",
        "R":"LBD","S":"RBU","T":"RDF","U":"RBD","W":"LFU","Z":"LDF",
        "X":"UFR","Y":"RFU","Q":"FRU"    // UFR buffer piece's own stickers
    ]
    static let edges: [String: String] = [
        "A":"UB","B":"UL","C":"UR","D":"LB","E":"DF",
        "F":"DL","G":"DB","H":"DR","I":"RU","J":"FL",
        "K":"FD","L":"FR","M":"BU","N":"BR","O":"BD",
        "P":"BL","R":"LD","S":"RF","T":"RD","U":"RB",
        "W":"LU","Z":"LF",
        "X":"UF","Q":"FU"                // UF buffer piece's own stickers
    ]

    // Master reverse: sticker -> canonical letter. Buffer-independent — use this to label any
    // solved sticker (a sticker always has its letter, regardless of which buffer is in play).
    static let cornersToLetter: [String: String] = Dictionary(uniqueKeysWithValues: corners.map { ($1, $0) })
    static let edgesToLetter:   [String: String] = Dictionary(uniqueKeysWithValues: edges.map { ($1, $0) })

    /// Seeds for the user's *display* scheme in AppSettings (sticker -> letter) — a fresh
    /// install displays the canonical letters unchanged.
    static let defaultCornerLetters: [String: String] = cornersToLetter
    static let defaultEdgeLetters: [String: String] = edgesToLetter

    private static func master(_ type: PieceType) -> [String: String] { type == .edge ? edges : corners }
    private static func stickerMap(_ type: PieceType) -> [String: (Int, Int)] {
        type == .edge ? StickerMap.edges : StickerMap.corners
    }

    /// Piece indices that cannot be targets for `buffer`: the buffer's own piece plus the pieces
    /// of every earlier buffer in float order (already solved by the time you reach this buffer).
    static func excludedPieces(buffer: String, type: PieceType) -> Set<Int> {
        let order = type == .edge ? BLDBuffers.edges : BLDBuffers.corners
        let sm = stickerMap(type)
        guard let piece = sm[buffer]?.0 else { return [] }
        guard let idx = BLDBuffers.rank(ofPiece: piece, type: type) else {
            return [piece]   // undeclared buffer: exclude just its own piece
        }
        return Set(order.prefix(idx + 1).compactMap { sm[$0]?.0 })
    }

    /// Valid letter -> sticker map for `buffer`: master minus the excluded pieces.
    static func letterMap(for buffer: String, type: PieceType) -> [String: String] {
        let excluded = excludedPieces(buffer: buffer, type: type)
        let sm = stickerMap(type)
        return master(type).filter { !excluded.contains(sm[$0.value]?.0 ?? -1) }
    }

    /// Valid sticker -> letter map for `buffer` (for generation; labeling should prefer the
    /// buffer-independent cornersToLetter/edgesToLetter masters).
    static func reverseLetterMap(for buffer: String, type: PieceType) -> [String: String] {
        Dictionary(uniqueKeysWithValues: letterMap(for: buffer, type: type).map { ($1, $0) })
    }
}

// MARK: - Display Letters
// Canonical letters -> the user's display letters (Settings tab lettering scheme).
// Everything internal (case generation, TimesStorage keys, menu selections, TrainingConfig)
// stays canonical so recorded data survives scheme edits; UI rendering remaps through here.
// The mapping composes the two sticker-keyed dictionaries: canonical letter -> sticker
// (LetterStickers masters) -> user letter (AppSettings.cornerLetters/edgeLetters), cached in
// AppSettings.letterTables.

enum DisplayLetters {
    /// Remaps every character of a canonical corner-letter string (pair "CF", parity "C").
    static func corners(_ letters: String) -> String {
        remap(letters, with: AppSettings.shared.letterTables.cornerDisplay)
    }

    /// Remaps every character of a canonical edge-letter string.
    static func edges(_ letters: String) -> String {
        remap(letters, with: AppSettings.shared.letterTables.edgeDisplay)
    }

    /// Piece-kind dispatch. Parity letters follow the solve order's buffer kind
    /// (CEEC = corner letters, ECCE = edge letters).
    static func remap(_ letters: String, type: PieceType, parityOrder: SolveOrder) -> String {
        switch type {
        case .edge, .edgeTwist: return edges(letters)
        case .parity:           return parityOrder == .ceec ? corners(letters) : edges(letters)
        case .corner, .ltct, .t2c, .corner3Twist, .corner2Twist: return corners(letters)
        }
    }

    /// Display remap for a stored-times pair, dispatched by TimesStorage category (parity's
    /// letter kind is recovered from the buffer key's leading buffer name: 3 chars = corner).
    static func forCategory(_ category: String, buffer: String, letters: String) -> String {
        switch category {
        case "edges BLD", "edges BLD twists":
            return edges(letters)
        case "parity":
            let bufferName = buffer.split(separator: " ").first ?? ""
            return bufferName.count == 3 ? corners(letters) : edges(letters)
        default:
            return corners(letters)
        }
    }

    /// What a training case is labeled with on screen, plus the plain pair its memo word is
    /// keyed by. The two differ only for the case types whose label carries an extra letter
    /// (LTCT, T2C) or is rewritten (buffer 2-twists) — see `BLDPairGenerator.labelLetters`.
    struct CaseLabel {
        /// The rendered label ("AJ B", "CAI", "JB", "AB").
        let text: String
        /// The two display letters `MemoMap` is keyed by ("AJ", "CA", "JB", "AB").
        let memoPair: String
        /// A letter memorized after the word because nothing else tells it (T2C's third target:
        /// "CAI" is "Cab I"). nil when the word alone identifies the case.
        var spokenLetter: String? = nil

        /// Whether the user's dictionary has a word for this case.
        var hasWord: Bool { MemoMap.word(for: memoPair) != memoPair }

        /// The word as memorized, falling back to the letters when there is none.
        var word: String {
            guard let spokenLetter else { return MemoMap.word(for: memoPair) }
            return hasWord ? MemoMap.word(for: memoPair) + " " + spokenLetter : text
        }
    }

    static func caseLabel(_ pair: String, type: PieceType, parityOrder: SolveOrder) -> CaseLabel {
        let parts = BLDPairGenerator.labelLetters(forPair: pair, type: type)
        let shown = remap(parts.pair, type: type, parityOrder: parityOrder)
        guard let extra = parts.extra else { return CaseLabel(text: shown, memoPair: shown) }
        let third = remap(extra, type: type, parityOrder: parityOrder)
        if type == .t2c {
            return CaseLabel(text: shown + third, memoPair: shown, spokenLetter: third)
        }
        return CaseLabel(text: shown + " " + third, memoPair: shown)
    }

    /// Label for a stored-times pair, dispatched by TimesStorage category (the display twin of
    /// `forCategory`, which stays the plain per-character remap the memo keys need).
    static func caseLabel(category: String, buffer: String, letters: String) -> CaseLabel {
        switch category {
        case "LTCT":
            return caseLabel(letters, type: .ltct, parityOrder: .ceec)
        case "T2C":
            return caseLabel(letters, type: .t2c, parityOrder: .ceec)
        case "corners BLD 2-twists":
            return caseLabel(letters, type: .corner2Twist, parityOrder: .ceec)
        default:
            let shown = forCategory(category, buffer: buffer, letters: letters)
            return CaseLabel(text: shown, memoPair: shown)
        }
    }

    /// The user's display letter for a sticker — for labeling solve-analysis output, which
    /// is pure display (never stored).
    static func cornerSticker(_ sticker: String) -> String? {
        AppSettings.shared.cornerLetters[sticker]
    }

    static func edgeSticker(_ sticker: String) -> String? {
        AppSettings.shared.edgeLetters[sticker]
    }

    private static func remap(_ letters: String, with map: [String: String]) -> String {
        letters.map { map[String($0)] ?? String($0) }.joined()
    }
}

/// The raw values are persisted (the training menu's per-type display preference keys off
/// them) — rename a case and that user setting silently resets to its default.
enum PieceType: String, CaseIterable {
    case edge, corner, ltct, t2c, corner3Twist, corner2Twist, edgeTwist, parity

    /// The case-table types: fixed buffer, selectable alg table in the menu, every case shown
    /// once (shuffled) plus threshold-driven repeat passes — no single/marathon mode choice.
    var usesCaseTable: Bool {
        switch self {
        case .ltct, .t2c, .corner3Twist, .corner2Twist, .edgeTwist, .parity: return true
        case .edge, .corner: return false
        }
    }
}

// MARK: - Move Orientation
// WCA standard moves (index 0-11) -> solving orientation remapping.
// The mapping follows the user's top/front colors (Settings tab) via
// AppSettings.orientation; the default (white top, red front) gives
// WCA: F F' B B' U U' D D' L L' R R'  ->  user: L L' R R' U U' D D' B B' F F'.

struct MoveOrientation {
    /// Converts a WCA move index (0-11, order F F' B B' U U' D D' L L' R R') to the move
    /// string in the user's solving orientation (AppSettings top/front colors).
    static func moveString(forWCAIndex index: Int) -> String? {
        let moves = AppSettings.shared.orientation.userMoves
        guard index >= 0 && index < moves.count else { return nil }
        return moves[index]
    }
}

// MARK: - Memo Word Map
// Memo word associations for letter pairs. There is deliberately NO built-in dictionary: memo
// words are one person's private associations (names, in-jokes, whatever sticks), so a shipped
// default would hand every user someone else's memory — and a real user's word list into every
// build. The app starts empty and the words come from the user, typed in the Settings tab's
// letter-pairs dictionary or imported from a CSV (`MemoWordsCSV`, Settings/onboarding import
// button); from then on they live in `AppSettings.memoWords` (UserDefaults) and travel between
// devices through `BackupTransfer`. The author's own list is kept in `Tools/memo_words.csv` in
// this repo, importable like any other, and is NOT part of the app target.

struct MemoMap {
    /// Looks up the memo word for a pair in the user's DISPLAY letters — words belong to the
    /// letters the user memorizes, so remap canonical pairs through `DisplayLetters` first.
    /// A lettering-scheme change never rewrites this dictionary; whichever case displays
    /// "CF" afterwards shows the "CF" word.
    ///
    /// Falls back to the bare pair, which is what a user with no dictionary yet sees everywhere.
    static func word(for pair: String) -> String {
        return AppSettings.shared.memoWords[pair] ?? pair
    }
}
