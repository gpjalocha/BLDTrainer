import Foundation
import Combine

/// App-wide user settings (Settings tab), persisted in UserDefaults: solve order (CEEC/ECCE),
/// solving orientation (top/front colors), buffer lists, lettering scheme, and the
/// letter-pair memo words. The per-buffer parity swap conventions join here when they get
/// parametrized.
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    private static let solveOrderKey    = "appSolveOrder"
    private static let topColorKey      = "appTopColor"
    private static let frontColorKey    = "appFrontColor"
    private static let edgeBuffersKey   = "appEdgeBuffers"
    private static let cornerBuffersKey = "appCornerBuffers"
    private static let cornerLettersKey = "appCornerLetters"
    private static let edgeLettersKey   = "appEdgeLetters"
    private static let memoWordsKey     = "appMemoWords"
    private static let onboardedKey     = "appHasCompletedOnboarding"

    /// Button orders in the Settings tab's orientation rows; `frontColorOrder` is also the
    /// scan order when a top-color change invalidates the current front color.
    static let topColorOrder:   [CubeColor] = [.white, .yellow, .red, .green, .orange, .blue]
    static let frontColorOrder: [CubeColor] = [.green, .red, .orange, .blue, .yellow, .white]

    /// BLD solve order (CEEC/ECCE). Drives the Solve tab's parity label (which scramble type
    /// shows it) and parity training (corner buffer + edge swap vs edge buffer + corner swap).
    @Published var solveOrder: SolveOrder {
        didSet { UserDefaults.standard.set(solveOrder.rawValue, forKey: Self.solveOrderKey) }
    }

    // MARK: - Solving orientation

    /// Color of the user's top face. Setting it auto-fixes `frontColor` if the pair became
    /// invalid (same or opposite color): the front advances to the next valid entry of
    /// `frontColorOrder` after its current value.
    @Published var topColor: CubeColor {
        didSet {
            UserDefaults.standard.set(topColor.rawValue, forKey: Self.topColorKey)
            if CubeOrientation.isValidPair(top: topColor, front: frontColor) {
                rebuildOrientation()
            } else {
                frontColor = Self.nextValidFront(after: frontColor, top: topColor)
                // frontColor's didSet rebuilds the orientation.
            }
        }
    }

    /// Color of the user's front face. Must never be set to `topColor` or its opposite —
    /// the Settings UI disables those buttons; programmatic setters must check
    /// `CubeOrientation.isValidPair` first.
    @Published var frontColor: CubeColor {
        didSet {
            UserDefaults.standard.set(frontColor.rawValue, forKey: Self.frontColorKey)
            rebuildOrientation()
        }
    }

    /// Derived orientation tables — the single source for every orientation-dependent
    /// mapping (`BluetoothManager.wcaPairToFace`, `MoveOrientation.moveString`,
    /// `CubeNetView` colors). Rebuilt synchronously whenever top/front change, so it is
    /// already current when SwiftUI re-renders after the @Published change.
    private(set) var orientation: CubeOrientation = .default

    private func rebuildOrientation() {
        orientation = CubeOrientation(top: topColor, front: frontColor) ?? .default
    }

    /// Next valid front color after `front` in `frontColorOrder` (wrapping) for the given top.
    static func nextValidFront(after front: CubeColor, top: CubeColor) -> CubeColor {
        let start = frontColorOrder.firstIndex(of: front) ?? 0
        for step in 1...frontColorOrder.count {
            let candidate = frontColorOrder[(start + step) % frontColorOrder.count]
            if CubeOrientation.isValidPair(top: top, front: candidate) { return candidate }
        }
        return front
    }

    // MARK: - Buffers

    /// The user's buffers as ORIENTED sticker names, in preferred execution (float) order —
    /// first entry is the main buffer. Order drives case generation (a buffer's cases
    /// exclude every earlier buffer's piece) and SolveAnalyzer's buffer ranking; exposed
    /// app-wide through `BLDBuffers.edges/corners`. Editing these never touches recorded
    /// times — TimesStorage keys stay whatever buffer string was active when trained, and
    /// the Stats tab lists user buffers ∪ stored keys so old data stays reachable.
    @Published var edgeBuffers: [String] {
        didSet { UserDefaults.standard.set(edgeBuffers, forKey: Self.edgeBuffersKey) }
    }

    @Published var cornerBuffers: [String] {
        didSet { UserDefaults.standard.set(cornerBuffers, forKey: Self.cornerBuffersKey) }
    }

    /// Keeps only valid sticker names with one buffer per physical piece (first occurrence
    /// wins); nil/empty falls back to the defaults so at least one buffer always exists.
    private static func sanitizedBuffers(_ stored: [String]?,
                                         stickerMap: [String: (Int, Int)],
                                         fallback: [String]) -> [String] {
        guard let stored else { return fallback }
        var seenPieces = Set<Int>()
        let cleaned = stored.filter { name in
            guard let piece = stickerMap[name]?.0 else { return false }
            return seenPieces.insert(piece).inserted
        }
        return cleaned.isEmpty ? fallback : cleaned
    }

    // MARK: - Lettering scheme

    /// User lettering scheme, stored sticker -> letter (keys are the fixed sticker sets from
    /// `StickerMap`; values are single uppercase characters, unique within each piece type —
    /// the editor enforces both by swapping on duplicate assignment). This is a pure DISPLAY
    /// scheme: all internal case identity stays in the canonical `LetterStickers` letters,
    /// and UI rendering remaps through `DisplayLetters` (backed by `letterTables`).
    @Published var cornerLetters: [String: String] {
        didSet {
            UserDefaults.standard.set(cornerLetters, forKey: Self.cornerLettersKey)
            rebuildLetterTables()
        }
    }

    @Published var edgeLetters: [String: String] {
        didSet {
            UserDefaults.standard.set(edgeLetters, forKey: Self.edgeLettersKey)
            rebuildLetterTables()
        }
    }

    /// Cached canonical-letter -> display-letter maps (rebuilt on scheme edits, not per
    /// lookup — SolveAnalyzer and the alg tables hit these in loops via `DisplayLetters`).
    private(set) var letterTables: LetterTables = LetterTables(cornerLetters: [:], edgeLetters: [:])

    private func rebuildLetterTables() {
        letterTables = LetterTables(cornerLetters: cornerLetters, edgeLetters: edgeLetters)
    }

    func resetLetterSchemeToDefault() {
        cornerLetters = LetterStickers.defaultCornerLetters
        edgeLetters = LetterStickers.defaultEdgeLetters
    }

    /// Replaces the display scheme with a published one (Speffz / Chichu). Display layer only —
    /// recorded times are keyed by canonical letters and are untouched.
    func applyLetterScheme(_ preset: LetterSchemePreset) {
        let scheme = preset.scheme
        cornerLetters = scheme.corners
        edgeLetters = scheme.edges
    }

    struct LetterTables {
        /// canonical letter -> user's display letter, composed through the shared sticker:
        /// canonical letter -> sticker (LetterStickers masters) -> user letter. A sticker
        /// missing from the user scheme falls back to its canonical letter.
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

    // MARK: - Letter-pair memo words

    /// letter pair (2 chars) -> memo word, user-editable. **Empty on a fresh install** — there is
    /// no built-in dictionary (see `MemoMap`); words are typed in `MemoDictionaryEditorView` or
    /// imported from a CSV, and a pair with no word simply shows its bare letters in training.
    @Published var memoWords: [String: String] {
        didSet { UserDefaults.standard.set(memoWords, forKey: Self.memoWordsKey) }
    }

    /// Drops every word. There is nothing to "reset to" — the shipped state is empty.
    func clearMemoWords() {
        memoWords = [:]
    }

    // MARK: - First-run setup

    /// False only until the setup guide has been walked through once. Everything it asks for has
    /// a working default, so the guide is a convenience, not a gate — but the defaults are one
    /// particular person's (white/red, UF/UFR buffers, Speffz-ish letters) and silently handing
    /// them to a new user makes every reconstruction label read wrong.
    @Published var hasCompletedOnboarding: Bool {
        didSet { UserDefaults.standard.set(hasCompletedOnboarding, forKey: Self.onboardedKey) }
    }

    /// UserDefaults keys that only exist once this app has stored settings on the device.
    private static let settingsKeys = [solveOrderKey, topColorKey, frontColorKey, edgeBuffersKey,
                                       cornerBuffersKey, cornerLettersKey, edgeLettersKey, memoWordsKey]

    // MARK: - Init

    private init() {
        let defaults = UserDefaults.standard
        solveOrder = defaults.string(forKey: Self.solveOrderKey)
            .flatMap(SolveOrder.init(rawValue:)) ?? .ceec

        let storedTop = defaults.string(forKey: Self.topColorKey).flatMap(CubeColor.init(rawValue:))
        let storedFront = defaults.string(forKey: Self.frontColorKey).flatMap(CubeColor.init(rawValue:))
        let top = storedTop ?? .white
        var front = storedFront ?? .red
        if !CubeOrientation.isValidPair(top: top, front: front) {
            front = Self.nextValidFront(after: front, top: top)
        }
        topColor = top
        frontColor = front

        edgeBuffers = Self.sanitizedBuffers(defaults.stringArray(forKey: Self.edgeBuffersKey),
                                            stickerMap: StickerMap.edges,
                                            fallback: BLDBuffers.defaultEdges)
        cornerBuffers = Self.sanitizedBuffers(defaults.stringArray(forKey: Self.cornerBuffersKey),
                                              stickerMap: StickerMap.corners,
                                              fallback: BLDBuffers.defaultCorners)

        cornerLetters = (defaults.dictionary(forKey: Self.cornerLettersKey) as? [String: String])
            ?? LetterStickers.defaultCornerLetters
        edgeLetters = (defaults.dictionary(forKey: Self.edgeLettersKey) as? [String: String])
            ?? LetterStickers.defaultEdgeLetters
        // No fallback dictionary: an install that has never stored words has none (see `MemoMap`).
        memoWords = (defaults.dictionary(forKey: Self.memoWordsKey) as? [String: String]) ?? [:]

        // The flag postdates the settings it covers, so an install that already stored ANY of
        // them configured itself before the guide existed — don't interrupt it with a tutorial
        // for choices it has already made. Only a genuinely empty install starts at false.
        if defaults.object(forKey: Self.onboardedKey) != nil {
            hasCompletedOnboarding = defaults.bool(forKey: Self.onboardedKey)
        } else {
            hasCompletedOnboarding = Self.settingsKeys.contains { defaults.object(forKey: $0) != nil }
        }

        // Property didSets don't run during init — build the derived tables directly.
        rebuildOrientation()
        rebuildLetterTables()
    }
}
