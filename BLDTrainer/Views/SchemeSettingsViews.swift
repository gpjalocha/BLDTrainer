import SwiftUI

// MARK: - Published lettering schemes

/// The two named schemes blddb offers (https://v2.blddb.net/code), as one-tap presets.
///
/// Each is 48 letters in `LetterSchemeNetView.entryOrder` — faces U, L, F, R, B, D, each face in
/// reading order with the center skipped, i.e. exactly the cells blddb's own net draws. Both were
/// read off that page and checked to assign 24 distinct letters to the 24 corner stickers and 24
/// to the 24 edge stickers, which the scheme editor's swap rule and `DisplayLetters` both rely on
/// (`LetterSchemePresetTests`).
///
/// Applying one overwrites only the DISPLAY scheme (`AppSettings.cornerLetters/edgeLetters`), so
/// it never touches recorded times — those are keyed by canonical letters.
enum LetterSchemePreset: String, CaseIterable, Identifiable {
    case speffz
    case chichu

    var id: String { rawValue }

    var title: String {
        switch self {
        case .speffz: return "Speffz"
        case .chichu: return "Chichu"
        }
    }

    private var letters: String {
        switch self {
        //     U          L          F          R          B          D
        case .speffz: return "AABDBDCC" + "EEFHFHGG" + "IIJLJLKK" + "MMNPNPOO" + "QQRTRTSS" + "UUVXVXWW"
        case .chichu: return "DEGCGAAJ" + "EDCXTQLM" + "BBLSQNJY" + "KHIRZZPS" + "HFFYWTNP" + "WIXKOOMR"
        }
    }

    /// sticker name -> letter, split by piece kind (the shape `AppSettings` stores).
    var scheme: (corners: [String: String], edges: [String: String]) {
        var corners: [String: String] = [:]
        var edges: [String: String] = [:]
        for (sticker, letter) in zip(LetterSchemeNetView.entryOrder, letters) {
            if sticker.isCorner { corners[sticker.name] = String(letter) }
            else { edges[sticker.name] = String(letter) }
        }
        return (corners, edges)
    }

    /// The preset the given scheme *is*, if any — drives the "currently applied" checkmark.
    static func matching(corners: [String: String], edges: [String: String]) -> LetterSchemePreset? {
        allCases.first { preset in
            let s = preset.scheme
            return s.corners == corners && s.edges == edges
        }
    }
}

/// One-tap row of the published schemes, with a checkmark on whichever the current scheme
/// already is. Shared by the scheme editor and the first-run setup guide.
struct LetterSchemePresetPicker: View {
    @ObservedObject private var settings = AppSettings.shared
    @State private var confirming: LetterSchemePreset?

    private var current: LetterSchemePreset? {
        LetterSchemePreset.matching(corners: settings.cornerLetters, edges: settings.edgeLetters)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ForEach(LetterSchemePreset.allCases) { preset in
                    let isCurrent = preset == current
                    Button {
                        // Overwriting 48 hand-edited stickers is not something to do on a stray
                        // tap, but re-applying the scheme already in use changes nothing.
                        if isCurrent { return }
                        confirming = preset
                    } label: {
                        HStack(spacing: 5) {
                            if isCurrent { Image(systemName: "checkmark").font(.caption.bold()) }
                            Text(preset.title)
                        }
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(isCurrent ? Color.accentColor.opacity(0.2) : Color.secondary.opacity(0.15))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(isCurrent ? Color.accentColor : Color.clear, lineWidth: 1.5)
                        )
                    }
                    .buttonStyle(.plain)   // in a Form the default style makes the row one tap target
                }
            }
            Text(current == nil
                 ? "Your scheme is custom. Tap one to replace it with that published scheme (blddb.net)."
                 : "\(current!.title) is applied. Individual stickers can still be edited above.")
                .font(.footnote)
                .foregroundColor(.secondary)
        }
        .padding(.vertical, 2)
        .confirmationDialog("Use the \(confirming?.title ?? "") scheme?",
                            isPresented: Binding(get: { confirming != nil },
                                                 set: { if !$0 { confirming = nil } }),
                            titleVisibility: .visible,
                            presenting: confirming) { preset in
            Button("Apply \(preset.title)") { settings.applyLetterScheme(preset) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This relabels all 48 stickers. Recorded times and memo words are not affected — letters are only how cases are displayed.")
        }
    }
}

// MARK: - Lettered cube net

/// A solved-cube net (same cross layout as `CubeNetView`) with the user's lettering scheme
/// drawn on every corner/edge sticker. Face colors follow the Settings orientation
/// (top/front colors). With `onTapSticker` set, stickers become tappable (the editor);
/// without it the view is a passive preview.
struct LetterSchemeNetView: View {
    var cellSize: CGFloat = 26
    /// When set, this sticker is drawn with the editing caret highlight.
    var cursor: (name: String, isCorner: Bool)? = nil
    var onTapSticker: ((_ sticker: String, _ isCorner: Bool) -> Void)? = nil

    @ObservedObject private var settings = AppSettings.shared

    private let spacing: CGFloat = 1
    private var faceSize: CGFloat { cellSize * 3 + spacing * 2 }

    /// Keyboard-entry order for the editor: face by face U, L, F, R, B, D, each face in
    /// reading order (top-left → bottom-right, skipping the center). 48 stickers total.
    static let entryOrder: [(name: String, isCorner: Bool)] = {
        let faces = [0, 4, 2, 1, 5, 3]        // U L F R B D
        let cells = [0, 1, 2, 3, 5, 6, 7, 8]  // reading order, center (4) skipped
        var out: [(String, Bool)] = []
        for f in faces {
            for c in cells {
                if let s = faceletSticker[f * 9 + c] { out.append((s.name, s.isCorner)) }
            }
        }
        return out
    }()

    /// facelet index (0-53, URFDLB faces × 9 cells) -> sticker name + piece kind, derived
    /// from the same facelet tables `CubeState.asString()` uses. Centers have no entry.
    private static let faceletSticker: [Int: (name: String, isCorner: Bool)] = {
        let cornerFacelets: [[Int]] = [
            [8,9,20],[6,18,38],[0,36,47],[2,45,11],
            [29,26,15],[27,44,24],[33,53,42],[35,17,51]
        ]
        let edgeFacelets: [[Int]] = [
            [5,10],[7,19],[3,37],[1,46],
            [32,16],[28,25],[30,43],[34,52],
            [23,12],[21,41],[50,39],[48,14]
        ]
        var out: [Int: (String, Bool)] = [:]
        for i in 0..<8 {
            for n in 0..<3 {
                if let s = StickerMap.cornersRev[n]?[i] { out[cornerFacelets[i][n]] = (s, true) }
            }
        }
        for i in 0..<12 {
            for n in 0..<2 {
                if let s = StickerMap.edgesRev[n]?[i] { out[edgeFacelets[i][n]] = (s, false) }
            }
        }
        return out
    }()

    var body: some View {
        VStack(spacing: spacing) {
            HStack(spacing: spacing) {
                placeholder
                faceGrid(0) // U
                placeholder
                placeholder
            }
            HStack(spacing: spacing) {
                faceGrid(4) // L
                faceGrid(2) // F
                faceGrid(1) // R
                faceGrid(5) // B
            }
            HStack(spacing: spacing) {
                placeholder
                faceGrid(3) // D
                placeholder
                placeholder
            }
        }
    }

    private var placeholder: some View {
        Color.clear.frame(width: faceSize, height: faceSize)
    }

    private func faceGrid(_ face: Int) -> some View {
        let color = settings.orientation.userFaceColors[face]
        return VStack(spacing: spacing) {
            ForEach(0..<3, id: \.self) { row in
                HStack(spacing: spacing) {
                    ForEach(0..<3, id: \.self) { col in
                        cell(face: face, index: row * 3 + col, color: color)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func cell(face: Int, index: Int, color: CubeColor) -> some View {
        let sticker = Self.faceletSticker[face * 9 + index]
        let isCursor = sticker.map { $0.name == cursor?.name && $0.isCorner == cursor?.isCorner } ?? false
        let base = ZStack {
            Rectangle().fill(color.swiftUIColor)
            if isCursor { Rectangle().fill(Color.accentColor.opacity(0.28)) }
            if let sticker {
                Text(letter(for: sticker))
                    .font(.system(size: cellSize * 0.55, weight: .semibold, design: .rounded))
                    .foregroundColor(color.contrastingTextColor)
            }
        }
        .frame(width: cellSize, height: cellSize)
        .overlay(Rectangle().stroke(Color.black.opacity(0.4), lineWidth: 0.5))
        .overlay(Rectangle().stroke(Color.accentColor, lineWidth: isCursor ? 2.5 : 0))

        if let onTapSticker, let sticker {
            base
                .contentShape(Rectangle())
                .onTapGesture { onTapSticker(sticker.name, sticker.isCorner) }
        } else {
            base
        }
    }

    private func letter(for sticker: (name: String, isCorner: Bool)) -> String {
        let dict = sticker.isCorner ? settings.cornerLetters : settings.edgeLetters
        return dict[sticker.name] ?? "·"
    }
}

// MARK: - Lettering scheme editor

/// Tap a sticker on the net to change its letter. Letters are single characters (pair
/// strings, memo-word keys, and stored times all parse pairs as exactly two characters —
/// multi-character "letters" like "sz" would corrupt them). Assigning a letter already used
/// by another sticker of the same piece kind swaps the two letters, so the scheme always
/// stays complete and unambiguous.
struct LetterSchemeEditorView: View {
    @ObservedObject private var settings = AppSettings.shared

    /// Index into `LetterSchemeNetView.entryOrder` currently receiving keystrokes; nil = no caret.
    @State private var cursorIndex: Int?
    /// Buffer for the hidden keystroke-capture field.
    @State private var entryText = ""
    @State private var showResetConfirm = false
    @FocusState private var keyboardFocused: Bool

    private var order: [(name: String, isCorner: Bool)] { LetterSchemeNetView.entryOrder }
    private var cursorSticker: (name: String, isCorner: Bool)? {
        guard let i = cursorIndex, order.indices.contains(i) else { return nil }
        return order[i]
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                LetterSchemeNetView(cellSize: 26, cursor: cursorSticker) { name, isCorner in
                    moveCursor(toSticker: name, isCorner: isCorner)
                }
                .padding(.top, 12)

                // Hidden field: holds the keyboard up and captures one character per sticker.
                TextField("", text: $entryText)
                    .focused($keyboardFocused)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .keyboardType(.default)
                    .frame(width: 1, height: 1)
                    .opacity(0.01)
                    .onChange(of: entryText) { _, newValue in handleEntry(newValue) }

                Text(caption)
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .padding(.horizontal)
                    .multilineTextAlignment(.center)

                Divider().padding(.horizontal)

                VStack(alignment: .leading, spacing: 8) {
                    Text("Published schemes")
                        .font(.subheadline.bold())
                    LetterSchemePresetPicker()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal)
                .padding(.bottom, 16)
            }
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Lettering Scheme")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Reset") { showResetConfirm = true }
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { dismissCaret() }
            }
        }
        .confirmationDialog("Reset the lettering scheme to the built-in default?",
                            isPresented: $showResetConfirm, titleVisibility: .visible) {
            Button("Reset to default", role: .destructive) { settings.resetLetterSchemeToDefault() }
        }
        // Leaving with the caret live (Back, or a tab switch — the tab stays alive off screen)
        // must release the hidden field, or @FocusState re-claims the keyboard on return and
        // its inset follows the user to whatever screen they went to.
        .onDisappear { dismissCaret() }
    }

    private var caption: String {
        if let s = cursorSticker {
            return "Typing into the \(s.name) \(s.isCorner ? "corner" : "edge") sticker — the caret moves to the next sticker after each letter. Tap any sticker to jump the caret there; picking a letter already used by another same-kind sticker swaps the two."
        }
        return "Tap a sticker to start typing. Each letter fills one sticker and the caret advances (U → L → F → R → B → D, reading order). Statistics stay attached to the physical cases; memo words stay attached to the letters."
    }

    // MARK: - Caret

    private func moveCursor(toSticker name: String, isCorner: Bool) {
        cursorIndex = order.firstIndex { $0.name == name && $0.isCorner == isCorner }
        entryText = ""
        keyboardFocused = true
    }

    private func dismissCaret() {
        keyboardFocused = false
        cursorIndex = nil
    }

    /// Consumes the newest typed grapheme, writes it to the current sticker, and advances.
    private func handleEntry(_ text: String) {
        guard let idx = cursorIndex, order.indices.contains(idx), let ch = text.last else { return }
        entryText = ""   // re-fires onChange with "" — the `text.last` guard above no-ops it
        let sticker = order[idx]
        if assign(letter: String(ch), toSticker: sticker.name, isCorner: sticker.isCorner) {
            cursorIndex = (idx + 1) % order.count   // wrap so entry can continue past the last sticker
        }
    }

    /// Sets `sticker`'s letter, swapping with any same-kind sticker that already holds it.
    /// Returns false (no advance) for input that isn't a single character after normalizing.
    @discardableResult
    private func assign(letter raw: String, toSticker sticker: String, isCorner: Bool) -> Bool {
        let letter = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard letter.count == 1 else { return false }
        var dict = isCorner ? settings.cornerLetters : settings.edgeLetters
        guard let old = dict[sticker] else { return false }
        if letter != old {
            if let other = dict.first(where: { $0.value == letter && $0.key != sticker })?.key {
                dict[other] = old
            }
            dict[sticker] = letter
            if isCorner { settings.cornerLetters = dict } else { settings.edgeLetters = dict }
        }
        return true   // valid single character (even if unchanged) — advance the caret
    }
}

// MARK: - Letter-pair word dictionary editor

/// Editable letter-pair -> memo-word dictionary (training/stats show these words under each
/// pair). Edits persist immediately; the built-in dictionary remains available via Reset.
struct MemoDictionaryEditorView: View {
    @ObservedObject private var settings = AppSettings.shared

    @State private var search = ""
    @State private var newPair = ""
    @State private var newWord = ""
    @State private var showResetConfirm = false

    private var filteredPairs: [String] {
        let all = settings.memoWords.keys.sorted()
        guard !search.isEmpty else { return all }
        let q = search.uppercased()
        return all.filter {
            $0.contains(q) || (settings.memoWords[$0] ?? "").localizedCaseInsensitiveContains(search)
        }
    }

    private var canAdd: Bool {
        newPair.trimmingCharacters(in: .whitespaces).count == 2
            && !newWord.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        List {
            Section {
                MemoWordsCSVImportButton()
            } footer: {
                Text(MemoWordsCSVImportButton.formatDescription)
            }
            Section("Add pair") {
                HStack(spacing: 12) {
                    TextField("AB", text: $newPair)
                        .frame(width: 56)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .font(.system(.body, design: .monospaced))
                    TextField("word", text: $newWord)
                        .autocorrectionDisabled()
                    Button("Add") { addPair() }
                        .disabled(!canAdd)
                }
            }
            Section {
                ForEach(filteredPairs, id: \.self) { pair in
                    HStack(spacing: 12) {
                        Text(pair)
                            .font(.system(.body, design: .monospaced)).bold()
                            .frame(width: 44, alignment: .leading)
                        TextField("word", text: wordBinding(for: pair))
                            .autocorrectionDisabled()
                    }
                }
                .onDelete { offsets in
                    let pairs = filteredPairs
                    for i in offsets { settings.memoWords.removeValue(forKey: pairs[i]) }
                }
            } footer: {
                if settings.memoWords.isEmpty {
                    Text("No words yet. Add pairs above or import a CSV — until then every case shows its bare letters.")
                } else {
                    Text("\(settings.memoWords.count) pairs. Swipe left to delete one. Pairs without a word show the bare letters in training.")
                }
            }
        }
        .searchable(text: $search, prompt: "Search pair or word")
        .navigationTitle("Letter Pair Words")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button("Clear") { showResetConfirm = true }
                .disabled(settings.memoWords.isEmpty)
        }
        // There is no built-in dictionary to restore, so the destructive action is simply "empty
        // it" — the state the app ships in.
        .confirmationDialog("Delete all \(settings.memoWords.count) memo words?",
                            isPresented: $showResetConfirm, titleVisibility: .visible) {
            Button("Clear all words", role: .destructive) { settings.clearMemoWords() }
        }
    }

    private func wordBinding(for pair: String) -> Binding<String> {
        Binding(get: { settings.memoWords[pair] ?? "" },
                set: { settings.memoWords[pair] = $0 })
    }

    private func addPair() {
        let pair = newPair.trimmingCharacters(in: .whitespaces).uppercased()
        let word = newWord.trimmingCharacters(in: .whitespaces)
        guard pair.count == 2, !word.isEmpty else { return }
        settings.memoWords[pair] = word
        newPair = ""
        newWord = ""
    }
}

#Preview("Letter scheme editor") {
    NavigationStack { LetterSchemeEditorView() }
}

#Preview("Memo dictionary") {
    NavigationStack { MemoDictionaryEditorView() }
}
