import SwiftUI
import UIKit

struct TrainingMenuView: View {
    // Plain reference, deliberately NOT @EnvironmentObject/@ObservedObject: BluetoothManager
    // publishes several properties on every BLE packet, and observing it here re-ran this whole
    // body — including the alg table's sort — per cube move, even mid-session (the menu stays
    // live under the session sheet). Only `startSession` reads it (an action, no observation
    // needed); the live connection warning lives in `ConnectionWarningSection` below.
    let bluetooth: BluetoothManager
    @EnvironmentObject var storage: TimesStorage
    @ObservedObject private var settings = AppSettings.shared
    /// Drives the per-row book-icon color (red = no main alg yet) and learning mode's
    /// readiness check. Mutations are rare (a picked alg), unlike BluetoothManager's.
    @ObservedObject private var userAlgs = UserAlgStore.shared

    // The menu's session settings persist across launches (`trainingMenu.*` keys): a user who
    // trains edge marathons of 20 at a 2 s threshold wants to come back to exactly that. The
    // selection/subset sets persist too, through `loadPersistedSets`/`persistSet` below
    // (`@AppStorage` has no `Set` support).
    @AppStorage("trainingMenu.pieceType") private var pieceType: PieceType = .corner
    @AppStorage("trainingMenu.buffer") private var buffer: String = "UFR"
    @AppStorage("trainingMenu.firstTarget") private var firstTarget: String = "A"
    @AppStorage("trainingMenu.marathonCount") private var marathonCount: Int = 20
    /// Count for the alg-table types (LTCT / parity / twists / flips). Separate from
    /// `marathonCount` so each keeps its own sensible default: a marathon is a
    /// "give me 20 of these" session, while a case table trains everything selected unless
    /// the user says otherwise.
    @AppStorage("trainingMenu.tableCount") private var tableCount: Int = .max
    @AppStorage("trainingMenu.casePriority") private var casePriority: TrainingConfig.CasePriority = .none
    @AppStorage("trainingMenu.threshold") private var threshold: Double = 2.0
    @AppStorage("trainingMenu.maxRepeats") private var maxRepeats: Int = 3
    @AppStorage("trainingMenu.mode") private var trainingMode: TrainingConfig.TrainingMode = .single
    @State private var ltctSubsets: Set<String> = ["UU", "UD", "DU", "DD"]
    @State private var twistSubsets: Set<String> = ["UU", "UD", "DD"]
    @State private var t2cSubsets: Set<String> = ["UU", "UD", "DD"]
    @AppStorage("trainingMenu.paritySwap") private var paritySwap: String = "UF-UR"
    // Alg-table selections (LTCT / 3-twist / parity): every case starts selected. LTCT keeps
    // state for ALL subsets so toggling a subset off and back on restores that subset's row
    // selections; parity likewise keeps one letter set across buffer/swap changes (letters are
    // shared between the tables, so a deselection survives switching swap and back).
    @State private var selectedLTCTPairs: Set<String> = PairSeeds.ltct
    @State private var selectedT2CPairs: Set<String> = PairSeeds.t2c
    @State private var selected3TwistPairs: Set<String> = PairSeeds.twist3
    @State private var selected2TwistPairs: Set<String> = PairSeeds.twist2
    @State private var selectedEdgeTwistPairs: Set<String> = PairSeeds.edgeTwist
    @State private var selectedParityLetters: Set<String> = PairSeeds.parityLetters
    // Corner/edge single-pair table selections: seeded with every ordered pair of distinct
    // canonical letters so deselections persist across buffer / first-target / inverse changes.
    @State private var selectedCornerPairs: Set<String> = PairSeeds.cornerPairs
    @State private var selectedEdgePairs: Set<String> = PairSeeds.edgePairs
    /// Single-pair mode: also list the inverse pairs (target-then-first-target) in the table.
    @AppStorage("trainingMenu.includeInverse") private var includeInverse = true
    /// The persisted sets are read once per menu lifetime — `onAppear` fires again every time
    /// the Train tab comes back, and re-reading then would be harmless but pointless.
    @State private var didLoadPersistedSets = false
    /// Non-nil = the per-case blddb alg sheet is up.
    @State private var algSheetInfo: CaseAlgSheetInfo?
    @State private var showingSession = false
    @State private var showNoCubeAlert = false
    /// Learning mode: nothing is recorded to the stats, and the case's main alg appears after
    /// `TrainingConfig.learningRevealDelay` seconds of no reaction. Marathon has no case table
    /// (and no per-case alg to reveal), so it is off there.
    @AppStorage("trainingMenu.learningMode") private var learningMode = false
    @State private var showMissingAlgsAlert = false
    /// How many cases that alert has to name — filled by `startSession`, which computed
    /// `missingMainAlgPairs` to decide whether to block in the first place.
    ///
    /// The alert's `message` builder must read only stored values: SwiftUI's
    /// `alert(_:isPresented:actions:message:)` takes **non-escaping** builders and evaluates
    /// them on every body pass, not at presentation time, so interpolating
    /// `missingMainAlgPairs` there re-derived every selected case's state and alg status on
    /// each render — 40% of this view's body time with a case table on screen (measured 2.5 →
    /// 1.5 ms single-pair, 14.9 → 9.2 ms LTCT).
    @State private var missingAlgCount = 0
    /// What the session screen shows per case — letters, memo word, or both. Persisted (unlike
    /// the rest of the menu's state): it is a reading preference, not a session parameter.
    /// Stored **per training type** as `"<PieceType.rawValue>=<PairDisplay.rawValue>"` entries
    /// joined by `;` — the types are read differently (a 3-letter LTCT label wants its word,
    /// a 2-twist rarely has one), so one global setting was wrong. A bare legacy value with no
    /// `=` is read as the choice for every type, so upgrades keep what the user picked.
    @AppStorage("trainingPairDisplay") private var pairDisplayRaw =
        TrainingConfig.PairDisplay.both.rawValue

    private static func allOrderedPairs<S: Sequence>(_ letters: S) -> Set<String> where S.Element == String {
        let all = Array(letters)
        var pairs = Set<String>()
        for a in all { for b in all where a != b { pairs.insert(a + b) } }
        return pairs
    }

    /// The "everything selected" seeds for the tables above, generated **once**.
    ///
    /// A `@State` default is an ordinary initializer expression: Swift evaluates it every time
    /// the view struct is created, i.e. on every rebuild of the parent, and SwiftUI then throws
    /// the value away because the state box already exists. As inline expressions these eight
    /// seeds re-generated all four case tables (LTCT alone builds 252 `CubeState`s) and both
    /// 552-element pair sets on every one of those rebuilds. Sets are copy-on-write, so reading
    /// them off a `static let` costs a retain.
    private enum PairSeeds {
        static let ltct = Set(BLDPairGenerator.generateLTCTCases().map(\.pair))
        static let t2c = Set(BLDPairGenerator.generateT2CCases().map(\.pair))
        static let twist3 = Set(BLDPairGenerator.generateCorner3TwistCases().map(\.pair))
        static let twist2 = Set(BLDPairGenerator.generateCorner2TwistCases().map(\.pair))
        static let edgeTwist = Set(BLDPairGenerator.generateEdgeTwistCases().map(\.pair))
        static let parityLetters = Set(LetterStickers.corners.keys).union(LetterStickers.edges.keys)
        static let cornerPairs = TrainingMenuView.allOrderedPairs(LetterStickers.corners.keys)
        static let edgePairs = TrainingMenuView.allOrderedPairs(LetterStickers.edges.keys)
    }

    /// Fixed count steps; `countOptions(total:)` drops the ones that would exceed the pool
    /// and always appends "ALL".
    private let countSteps = [10, 20, 50, 100]
    private let thresholds = [1.0, 1.5, 2.0, 2.5, 3.0, 3.5]
    private let maxRepeatsOptions = [1, 2, 3, 4, 5]
    private let allLTCTSubsets = ["UU", "UD", "DU", "DD"]
    // The two twisted (T2C: swapped) corners are unordered, so there is no "DU" (unlike LTCT, where the
    // first letter is the last corner target and the second the twisted corner).
    private let allTwistSubsets = ["UU", "UD", "DD"]
    private let typeOptions: [(label: String, type: PieceType)] = [
        ("Corners", .corner), ("Edges", .edge), ("LTCT", .ltct), ("T2C", .t2c),
        ("Parity", .parity), ("3-Twist", .corner3Twist), ("2-Twist", .corner2Twist), ("E-Flip", .edgeTwist)
    ]

    // The user's buffer lists (Settings tab), in preferred execution order.
    private var availableBuffers: [String] {
        pieceType == .edge ? settings.edgeBuffers : settings.cornerBuffers
    }

    private var availableFirstTargets: [String] {
        let type: PieceType = (pieceType == .ltct || pieceType == .t2c || pieceType == .corner3Twist)
            ? .corner : pieceType
        let map = LetterStickers.letterMap(for: buffer, type: type)
        return Array(map.keys).sorted()
    }

    /// Table rows for the current LTCT subset selection.
    private var visibleLTCTPairs: [String] {
        BLDPairGenerator.generateLTCTCases(subsets: ltctSubsets).map(\.pair).sorted()
    }

    private var visibleT2CPairs: [String] {
        BLDPairGenerator.generateT2CCases(subsets: t2cSubsets).map(\.pair).sorted()
    }

    /// Table rows for the current twist subset selection.
    private var visible3TwistPairs: [String] {
        BLDPairGenerator.generateCorner3TwistCases(subsets: twistSubsets).map(\.pair).sorted()
    }

    private var visible2TwistPairs: [String] {
        BLDPairGenerator.generateCorner2TwistCases(subsets: twistSubsets).map(\.pair).sorted()
    }

    private var allEdgeTwistPairs: [String] {
        BLDPairGenerator.generateEdgeTwistCases().map(\.pair).sorted()
    }

    // Parity options follow the solve order (Settings tab): CEEC trains a corner buffer with
    // an edge mental swap, ECCE an edge buffer with a corner mental swap.
    private var parityBuffers: [String] {
        BLDPairGenerator.parityBufferOptions(for: settings.solveOrder)
    }

    private var paritySwaps: [String] {
        BLDPairGenerator.paritySwapOptions(for: settings.solveOrder)
    }

    /// Table rows for the current parity buffer + swap (single letters, sorted).
    private var parityLetters: [String] {
        BLDPairGenerator.generateParityCases(order: settings.solveOrder,
                                             buffer: buffer, swap: paritySwap).map(\.letter)
    }

    /// Corner/edge single-pair table rows: every pair involving the first target
    /// (first-target-leading, plus the inverses when `includeInverse` is on), excluding the
    /// first target's own piece, the buffer, and earlier buffers (via `letterMap`).
    private var visibleSinglePairs: [String] {
        guard pieceType == .corner || pieceType == .edge else { return [] }
        let map = LetterStickers.letterMap(for: buffer, type: pieceType)
        let sm = pieceType == .edge ? StickerMap.edges : StickerMap.corners
        guard let ftSticker = map[firstTarget], let ftPiece = sm[ftSticker]?.0 else { return [] }
        let letters = map.filter { sm[$0.value]?.0 != ftPiece }.keys
        return letters.flatMap {
            includeInverse ? [firstTarget + $0, $0 + firstTarget] : [firstTarget + $0]
        }.sorted()
    }

    private var usesAlgTable: Bool {
        pieceType.usesCaseTable
            || ((pieceType == .corner || pieceType == .edge) && trainingMode == .single)
    }

    /// The rows the session would actually train: visible in the table AND selected.
    private var selectedVisiblePairs: [String] {
        switch pieceType {
        case .ltct:         return visibleLTCTPairs.filter(selectedLTCTPairs.contains)
        case .t2c:          return visibleT2CPairs.filter(selectedT2CPairs.contains)
        case .corner3Twist: return visible3TwistPairs.filter(selected3TwistPairs.contains)
        case .corner2Twist: return visible2TwistPairs.filter(selected2TwistPairs.contains)
        case .edgeTwist:    return allEdgeTwistPairs.filter(selectedEdgeTwistPairs.contains)
        case .parity:       return parityLetters.filter(selectedParityLetters.contains)
        case .corner where trainingMode == .single:
            return visibleSinglePairs.filter(selectedCornerPairs.contains)
        case .edge where trainingMode == .single:
            return visibleSinglePairs.filter(selectedEdgePairs.contains)
        default:            return []
        }
    }

    /// Ensure the selected buffer still exists in the user's (Settings-editable) buffer list.
    private func normalizeBufferSelection() {
        let valid = pieceType == .parity ? parityBuffers : availableBuffers
        guard !valid.contains(buffer) else { return }
        buffer = valid.first ?? buffer
        firstTarget = availableFirstTargets.first ?? "A"
    }

    // MARK: - Persisted sets

    /// The menu's `Set` state, persisted as the **complement** of each set's seed: what the
    /// user deselected (or, for subsets, switched off). Storing the gaps rather than the
    /// selection keeps the common all-selected case an empty string, and a case added by a
    /// later build (or a letter that becomes valid) simply shows up selected.
    private enum PersistedSet: String, CaseIterable {
        case ltctSubsets, twistSubsets, t2cSubsets, ltct, t2c, twist3, twist2, edgeTwist, parity
        case cornerPairs, edgePairs

        var key: String { "trainingMenu.deselected.\(rawValue)" }

        var seed: Set<String> {
            switch self {
            case .ltctSubsets:  return ["UU", "UD", "DU", "DD"]
            case .twistSubsets, .t2cSubsets: return ["UU", "UD", "DD"]
            case .ltct:         return PairSeeds.ltct
            case .t2c:          return PairSeeds.t2c
            case .twist3:       return PairSeeds.twist3
            case .twist2:       return PairSeeds.twist2
            case .edgeTwist:    return PairSeeds.edgeTwist
            case .parity:       return PairSeeds.parityLetters
            case .cornerPairs:  return PairSeeds.cornerPairs
            case .edgePairs:    return PairSeeds.edgePairs
            }
        }
    }

    private func setBinding(_ set: PersistedSet) -> Binding<Set<String>> {
        switch set {
        case .ltctSubsets:  return $ltctSubsets
        case .twistSubsets: return $twistSubsets
        case .t2cSubsets:   return $t2cSubsets
        case .ltct:         return $selectedLTCTPairs
        case .t2c:          return $selectedT2CPairs
        case .twist3:       return $selected3TwistPairs
        case .twist2:       return $selected2TwistPairs
        case .edgeTwist:    return $selectedEdgeTwistPairs
        case .parity:       return $selectedParityLetters
        case .cornerPairs:  return $selectedCornerPairs
        case .edgePairs:    return $selectedEdgePairs
        }
    }

    private func loadPersistedSets() {
        guard !didLoadPersistedSets else { return }
        didLoadPersistedSets = true
        let defaults = UserDefaults.standard
        for set in PersistedSet.allCases {
            guard let raw = defaults.string(forKey: set.key), !raw.isEmpty else { continue }
            let deselected = Set(raw.split(separator: ",").map(String.init))
            let restored = set.seed.subtracting(deselected)
            // The subset chips keep at least one subset on; never restore an empty one.
            if [.ltctSubsets, .twistSubsets, .t2cSubsets].contains(set) && restored.isEmpty { continue }
            setBinding(set).wrappedValue = restored
        }
    }

    private func persistSet(_ set: PersistedSet) {
        // The load itself fires these onChanges; writing back what was just read is harmless,
        // but writing the seeds back before the load ran would wipe the stored choice.
        guard didLoadPersistedSets else { return }
        let deselected = set.seed.subtracting(setBinding(set).wrappedValue)
        UserDefaults.standard.set(deselected.sorted().joined(separator: ","), forKey: set.key)
    }

    /// Persisted scalars a newer build (or a Settings edit) can leave pointing at nothing:
    /// a threshold dropped from the option list, a first target the buffer no longer offers,
    /// a parity swap the solve order doesn't have. Snapped, not left as a blank picker.
    private func normalizePersistedScalars() {
        if !thresholds.contains(threshold) {
            threshold = thresholds.min { abs($0 - threshold) < abs($1 - threshold) } ?? 2.0
        }
        if !maxRepeatsOptions.contains(maxRepeats) { maxRepeats = 3 }
        if pieceType == .corner || pieceType == .edge,
           !availableFirstTargets.contains(firstTarget) {
            firstTarget = availableFirstTargets.first ?? "A"
        }
        if !paritySwaps.contains(paritySwap) { paritySwap = paritySwaps.first ?? "UF-UR" }
    }

    /// Reset buffer + swap to the current solve order's defaults when entering parity mode
    /// (or when the solve order itself changes while parity options are in play).
    private func resetParityDefaults() {
        buffer = parityBuffers.first ?? (settings.solveOrder == .ceec ? "UFR" : "UF")
        if !paritySwaps.contains(paritySwap) {
            paritySwap = paritySwaps.first ?? "UF-UR"
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                // Connection warning (isolated so only this trivial view observes bluetooth)
                ConnectionWarningSection()

                // Training type — chip grid (8 types no longer fit a segmented picker)
                Section("Training Type") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: 8) {
                        ForEach(typeOptions, id: \.type) { option in
                            let selected = pieceType == option.type
                            Button(action: { pieceType = option.type }) {
                                Text(option.label)
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.7)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 6)
                                    .background(selected ? Color.orange : Color(.secondarySystemBackground))
                                    .foregroundColor(selected ? .white : .primary)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 2)
                    .onChange(of: pieceType) { _ in
                        if pieceType == .parity {
                            resetParityDefaults()
                        } else {
                            buffer = (pieceType == .edge || pieceType == .edgeTwist)
                                ? (settings.edgeBuffers.first ?? "UF")
                                : (settings.cornerBuffers.first ?? "UFR")
                        }
                        firstTarget = availableFirstTargets.first ?? "A"
                    }
                }

                displaySection

                // Learning mode is offered wherever there is a case table (i.e. everything
                // except corner/edge marathon, which has no per-case alg to reveal).
                if usesAlgTable {
                    learningModeSection
                }

                if pieceType == .ltct {
                    // Bound once: the case generators are the expensive part of this view, and
                    // the session section needs the same row list the table renders.
                    let pairs = visibleLTCTPairs
                    Section("LTCT Subsets") {
                        subsetButtons(options: allLTCTSubsets, selection: $ltctSubsets)
                    }

                    sessionSettingsSection(total: selectedCount(pairs, in: selectedLTCTPairs))
                    algTableSection(pairs: pairs, selection: $selectedLTCTPairs,
                                    category: "LTCT")
                } else if pieceType == .t2c {
                    let pairs = visibleT2CPairs
                    Section {
                        subsetButtons(options: allTwistSubsets, selection: $t2cSubsets)
                    } header: {
                        HStack(spacing: 5) {
                            Text("T2C Subsets")
                            HelpIcon(title: "T2C", text: "Twisted 2-corner: UF and UR swapped, "
                                     + "two other corners swapped, and the buffer (UFR) home but "
                                     + "twisted.\n\nThe letters are the three targets you shoot: "
                                     + "the first corner, the second corner, then back to the "
                                     + "first corner at another sticker.")
                        }
                    }

                    sessionSettingsSection(total: selectedCount(pairs, in: selectedT2CPairs))
                    algTableSection(pairs: pairs, selection: $selectedT2CPairs, category: "T2C")
                } else if pieceType == .corner3Twist {
                    // No buffer/firstTarget/mode config needed — always UFR buffer
                    let pairs = visible3TwistPairs
                    Section("Subsets") {
                        subsetButtons(options: allTwistSubsets, selection: $twistSubsets)
                    }

                    sessionSettingsSection(total: selectedCount(pairs, in: selected3TwistPairs))
                    algTableSection(pairs: pairs, selection: $selected3TwistPairs,
                                    category: "corners BLD 3-twists")
                } else if pieceType == .corner2Twist {
                    // Always UFR buffer, no config beyond subsets + session size
                    let pairs = visible2TwistPairs
                    Section("Subsets") {
                        subsetButtons(options: allTwistSubsets, selection: $twistSubsets)
                    }

                    sessionSettingsSection(total: selectedCount(pairs, in: selected2TwistPairs))
                    algTableSection(pairs: pairs, selection: $selected2TwistPairs,
                                    category: "corners BLD 2-twists")
                } else if pieceType == .edgeTwist {
                    // Always UF buffer, no config beyond the session size
                    let pairs = allEdgeTwistPairs
                    sessionSettingsSection(total: selectedCount(pairs, in: selectedEdgeTwistPairs))
                    algTableSection(pairs: pairs, selection: $selectedEdgeTwistPairs,
                                    category: "edges BLD twists", bufferKey: "UF")
                } else if pieceType == .parity {
                    Section("Parity Case") {
                        // Only worth asking when the user has more than one buffer declared
                        // for the order's piece type — otherwise it's the only possibility.
                        if parityBuffers.count > 1 {
                            Picker(settings.solveOrder == .ceec ? "Corner buffer" : "Edge buffer",
                                   selection: $buffer) {
                                ForEach(parityBuffers, id: \.self) { Text($0).tag($0) }
                            }
                        }
                        Picker(settings.solveOrder == .ceec ? "Edge swap" : "Corner swap",
                               selection: $paritySwap) {
                            ForEach(paritySwaps, id: \.self) { Text($0).tag($0) }
                        }
                    }

                    let letters = parityLetters
                    sessionSettingsSection(total: selectedCount(letters, in: selectedParityLetters))
                    algTableSection(pairs: letters, selection: $selectedParityLetters,
                                    category: "parity", bufferKey: "\(buffer) \(paritySwap)")
                } else {
                    // Buffer (corners / edges only)
                    Section("Buffer") {
                        Picker("Buffer", selection: $buffer) {
                            ForEach(availableBuffers, id: \.self) { Text($0).tag($0) }
                        }
                        .onChange(of: buffer) { _ in firstTarget = availableFirstTargets.first ?? "A" }
                    }

                    Section("Mode") {
                        Picker("Mode", selection: $trainingMode) {
                            Text("Single Pair").tag(TrainingConfig.TrainingMode.single)
                            Text("Marathon").tag(TrainingConfig.TrainingMode.marathon)
                        }
                        .pickerStyle(.segmented)

                        if trainingMode == .single {
                            Picker("First Target", selection: $firstTarget) {
                                ForEach(availableFirstTargets, id: \.self) { letter in
                                    // Canonical letter tag, user's display letter shown.
                                    Text(pieceType == .edge ? DisplayLetters.edges(letter)
                                                            : DisplayLetters.corners(letter))
                                        .tag(letter)
                                }
                            }
                            Toggle("Include inverse", isOn: $includeInverse)
                        } else {
                            countPickerRow(total: availableCaseCount)
                            priorityPickerRow
                            thresholdPickerRow
                            maxRepeatsPickerRow
                        }
                    }

                    if trainingMode == .single {
                        // Single-pair mode gets the same selectable case table as the
                        // case-table types (one row per pair for the chosen first target).
                        algTableSection(pairs: visibleSinglePairs,
                                        selection: pieceType == .edge ? $selectedEdgePairs
                                                                      : $selectedCornerPairs,
                                        category: pieceType == .edge ? "edges BLD" : "corners BLD",
                                        bufferKey: buffer)
                    }
                }
            }
            // Only the alg table's rows are short enough to reach this; every other row's
            // default padding already makes it taller.
            .environment(\.defaultMinListRowHeight, 24)
            .safeAreaInset(edge: .bottom) {
                // Docked for EVERY type, marathon included: always visible however far the
                // form (alg table, session rows) is scrolled. Marathon has no row selection,
                // so only the table modes can be disabled by an empty one.
                Button(action: startSession) {
                    Label("Start Training", systemImage: "play.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .disabled(usesAlgTable && selectedVisiblePairs.isEmpty)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(.thinMaterial)
            }
            .navigationTitle("BLD Trainer")
            // Buffer edits in Settings (remove/rotate/reorder) can invalidate the current
            // selection — snap back to the list head instead of leaving a blank picker.
            .onAppear {
                loadPersistedSets()
                normalizeBufferSelection()
                normalizePersistedScalars()
                normalizeCaseCount()
                publishStatsContext()
            }
            // A buffer or subset change can shrink the pool below the chosen count — snap it
            // back to ALL rather than leaving a picker showing a number it can't deliver.
            //
            // Driven off the structural inputs rather than the derived count: recomputing the
            // pool on every render to watch it for changes would re-run the case generators
            // this view is already careful not to call twice. A count the *row* selection has
            // shrunk past needs no write-back either — `caseCountBinding` reads it as ALL and
            // `drawCases` treats any count at or above the pool as "all of them".
            .onChange(of: pieceType) { _ in normalizeCaseCount(); publishStatsContext() }
            .onChange(of: buffer) { _ in normalizeCaseCount(); publishStatsContext() }
            .onChange(of: trainingMode) { _ in normalizeCaseCount() }
            .onChange(of: ltctSubsets) { _ in normalizeCaseCount(); persistSet(.ltctSubsets) }
            .onChange(of: twistSubsets) { _ in normalizeCaseCount(); persistSet(.twistSubsets) }
            .onChange(of: t2cSubsets) { _ in normalizeCaseCount(); persistSet(.t2cSubsets) }
            .onChange(of: selectedLTCTPairs) { _ in persistSet(.ltct) }
            .onChange(of: selectedT2CPairs) { _ in persistSet(.t2c) }
            .onChange(of: selected3TwistPairs) { _ in persistSet(.twist3) }
            .onChange(of: selected2TwistPairs) { _ in persistSet(.twist2) }
            .onChange(of: selectedEdgeTwistPairs) { _ in persistSet(.edgeTwist) }
            .onChange(of: selectedParityLetters) { _ in persistSet(.parity) }
            .onChange(of: selectedCornerPairs) { _ in persistSet(.cornerPairs) }
            .onChange(of: selectedEdgePairs) { _ in persistSet(.edgePairs) }
            .onChange(of: paritySwap) { _ in publishStatsContext() }
            .onChange(of: settings.edgeBuffers) { _ in normalizeBufferSelection() }
            .onChange(of: settings.cornerBuffers) { _ in normalizeBufferSelection() }
            // A solve-order change (Settings tab) redefines what parity cases even are —
            // re-derive the buffer/swap defaults so stale ECCE/CEEC options never linger.
            .onChange(of: settings.solveOrder) { _ in
                if pieceType == .parity { resetParityDefaults() }
                else if !paritySwaps.contains(paritySwap) {
                    paritySwap = paritySwaps.first ?? "UF-UR"
                }
            }
            // (Lettering-scheme edits don't touch any state here: pairs, selections, and
            // firstTarget are all canonical letters; only rendering remaps via DisplayLetters.)
            .sheet(isPresented: $showingSession) {
                TrainingSessionView(config: makeConfig())
            }
            .sheet(item: $algSheetInfo) { info in
                CaseAlgSheet(info: info, bluetooth: bluetooth)
            }
            .alert("No Cube Connected", isPresented: $showNoCubeAlert) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("No cube connected. Go to Connect tab first.")
            }
            .alert("Main Algs Missing", isPresented: $showMissingAlgsAlert) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Learning mode shows you the alg for each case, so every case it trains "
                     + "needs a main alg. Pick one for the \(missingAlgCount) case"
                     + "\(missingAlgCount == 1 ? "" : "s") whose book icon isn't "
                     + "green (tap the icon, then tap the alg you use), or deselect those rows.")
            }
        }
    }

    /// The stored per-type displays. An entry this build doesn't understand is dropped; a bare
    /// legacy value (no `=`) becomes the entry for every type.
    private var pairDisplays: [PieceType: TrainingConfig.PairDisplay] {
        if !pairDisplayRaw.contains("="), let legacy = TrainingConfig.PairDisplay(rawValue: pairDisplayRaw) {
            return Dictionary(uniqueKeysWithValues: PieceType.allCases.map { ($0, legacy) })
        }
        var out: [PieceType: TrainingConfig.PairDisplay] = [:]
        for entry in pairDisplayRaw.split(separator: ";") {
            let parts = entry.split(separator: "=", maxSplits: 1)
            guard parts.count == 2,
                  let type = PieceType(rawValue: String(parts[0])),
                  let value = TrainingConfig.PairDisplay(rawValue: String(parts[1])) else { continue }
            out[type] = value
        }
        return out
    }

    /// The chosen display for the type being configured, defaulting to "both".
    private var pairDisplay: TrainingConfig.PairDisplay {
        pairDisplays[pieceType] ?? .both
    }

    /// Writes the whole map back, not just the edited type — so a legacy global choice is
    /// materialized per type on the first edit instead of being lost.
    private func setPairDisplay(_ value: TrainingConfig.PairDisplay) {
        var map = pairDisplays
        map[pieceType] = value
        pairDisplayRaw = PieceType.allCases
            .compactMap { type in map[type].map { "\(type.rawValue)=\($0.rawValue)" } }
            .joined(separator: ";")
    }

    /// What each case shows during the session: its letters, its memo word, or both. Per
    /// training type — the same picker, a different stored entry for each.
    private var displaySection: some View {
        Section("Display") {
            Picker("Show", selection: Binding(get: { pairDisplay },
                                              set: { setPairDisplay($0) })) {
                ForEach(TrainingConfig.PairDisplay.allCases) { option in
                    Text(option.label).tag(option)
                }
            }
            .pickerStyle(.segmented)
        }
    }

    /// Learning mode: drill the selected cases with their algs on hand. Nothing is written to
    /// the stats (a case you had to be shown isn't a time worth ranking), and each case's main
    /// alg appears once the user hesitates. It needs a main alg for every case it would train,
    /// so it names the ones still missing — the same rows whose book icon is red.
    private var learningModeSection: some View {
        Section {
            Toggle("Learning mode", isOn: $learningMode)
            if learningMode {
                let missing = missingMainAlgPairs
                if missing.isEmpty {
                    Label("All selected cases have a main alg.", systemImage: "checkmark.circle")
                        .font(.footnote)
                        .foregroundColor(.green)
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("\(missing.count) selected case\(missing.count == 1 ? "" : "s") "
                              + "without a main alg", systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote.bold())
                            .foregroundColor(.red)
                        Text("Open the book icon on those rows and pick the alg you use: "
                             + missing.prefix(12).map(displayLetters).joined(separator: " ")
                             + (missing.count > 12 ? " …" : ""))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
        } header: {
            Text("Learning")
        } footer: {
            if learningMode {
                Text("Times are not recorded in learning mode. Your main alg for the case "
                     + String(format: "appears after %.0f s without a move, or %.0f s after your last move.",
                              TrainingConfig.learningRevealDelay, TrainingConfig.learningStallDelay))
            }
        }
    }

    /// A row's canonical pair/letter as the user reads it (same label the table shows).
    private func displayLetters(_ pair: String) -> String {
        DisplayLetters.caseLabel(pair, type: pieceType, parityOrder: settings.solveOrder).text
    }

    /// Selected + visible cases that have no main alg yet — learning mode's blockers.
    private var missingMainAlgPairs: [String] {
        let pairs = selectedVisiblePairs
        guard !pairs.isEmpty else { return [] }
        let cfg = makeConfig()
        let states = caseStates(for: pairs, category: cfg.category, bufferKey: cfg.storageBuffer)
        return pairs.filter { (pair: String) -> Bool in
            guard let state = states[pair] else { return true }
            return userAlgs.mainAlg(forCase: AlgDatabase.stateKey(state)) == nil
        }
    }

    // MARK: - Session size (count / prioritize / repeats)

/// Which configurations expose a Count/Prioritize control. Corner/edge **single-pair**
    /// mode deliberately doesn't: it trains the table's selection as-is, and a count inherited
    /// from another type would silently cut the session down with nothing on screen saying so.
    private var usesCaseCount: Bool {
        pieceType.usesCaseTable || trainingMode == .marathon
    }

    /// How many cases the current configuration *could* train — what "ALL" means, and the
    /// ceiling the count steps are filtered against. For the case-table types that is the
    /// selected rows; for a corner/edge marathon, the buffer's whole pair pool.
    private var availableCaseCount: Int {
        if pieceType.usesCaseTable { return selectedVisiblePairs.count }
        guard usesCaseCount, pieceType == .corner || pieceType == .edge else { return 0 }
        return BLDPairGenerator.marathonPool(type: pieceType, buffer: buffer).count
    }

    /// The count steps that fit inside `total`, plus "ALL(total)". A DB-buffer marathon has
    /// 24 cases, so offering 50 or 100 there is offering the same session three times over.
    private func countOptions(total: Int) -> [Int] {
        countSteps.filter { $0 < total } + [Int.max]
    }

    private func countLabel(_ count: Int, total: Int) -> String {
        count == Int.max ? "ALL(\(total))" : "\(count)"
    }

    /// Where the count for the current type is stored (the two defaults differ — see
    /// `tableCount`). Only meaningful while `usesCaseCount`.
    private var storedCaseCount: Binding<Int> {
        pieceType.usesCaseTable ? $tableCount : $marathonCount
    }

    /// The count as the picker sees it: a stored value the current selection can no longer
    /// supply reads as "ALL" instead of leaving the picker blank. `total` is passed in rather
    /// than re-derived — the caller already has it, and deriving it runs a case generator.
    private func caseCountBinding(total: Int) -> Binding<Int> {
        let stored = storedCaseCount
        let options = countOptions(total: total)
        return Binding(get: { options.contains(stored.wrappedValue) ? stored.wrappedValue : .max },
                       set: { stored.wrappedValue = $0 })
    }

    /// Snaps a count that the current buffer/subset selection can't supply back to ALL.
    private func normalizeCaseCount() {
        guard usesCaseCount else { return }
        let stored = storedCaseCount
        if !countOptions(total: availableCaseCount).contains(stored.wrappedValue) {
            stored.wrappedValue = .max
        }
    }

    /// A form row of "label (?) … picker", used for every session-size setting. Built by hand
    /// rather than with `Picker`'s own label so the (?) is a separately tappable control.
    private func helpPickerRow<T: Hashable>(_ title: String, help: String,
                                            selection: Binding<T>, options: [T],
                                            label: @escaping (T) -> String) -> some View {
        HStack(spacing: 5) {
            Text(title)
            HelpIcon(title: title, text: help)
            Spacer(minLength: 8)
            Picker(title, selection: selection) {
                ForEach(options, id: \.self) { option in
                    Text(label(option)).tag(option)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
        }
    }

    /// How many of `pairs` the user has selected — the alg-table types' "ALL".
    private func selectedCount(_ pairs: [String], in selection: Set<String>) -> Int {
        pairs.reduce(0) { $0 + (selection.contains($1) ? 1 : 0) }
    }

    private func countPickerRow(total: Int) -> some View {
        helpPickerRow(
            "Count", help: "How many cases this session trains, drawn from the "
                + "\(total) case\(total == 1 ? "" : "s") the current selection covers. "
                + "The list follows that selection: change the buffer or a subset and any "
                + "count too big for what is left falls back to ALL.",
            selection: caseCountBinding(total: total), options: countOptions(total: total),
            label: { countLabel($0, total: total) })
    }

    private var priorityPickerRow: some View {
        helpPickerRow(
            "Prioritize", help: "Which cases the draw favours when the count is smaller than "
                + "the selection.\n\n"
                + TrainingConfig.CasePriority.allCases
                    .map { "\($0.label): \($0.help)" }
                    .joined(separator: "\n\n"),
            selection: $casePriority, options: TrainingConfig.CasePriority.allCases,
            label: { $0.label })
    }

    private var thresholdPickerRow: some View {
        helpPickerRow(
            "Repeat threshold (s)", help: "A case slower than this (or under 10 turns per "
                + "second) is queued for another pass at the end of the session, so the ones "
                + "you fumbled come back while they are still fresh.",
            selection: $threshold, options: thresholds,
            label: { String(format: "%.1f s", $0) })
    }

    private var maxRepeatsPickerRow: some View {
        helpPickerRow(
            "Max repeats", help: "How many extra passes over the still-slow cases a session "
                + "may run before it ends anyway. Whatever is still over the threshold at that "
                + "point is listed on the finished screen instead of looping forever.",
            selection: $maxRepeats, options: maxRepeatsOptions,
            label: { "\($0)" })
    }

    /// Count + priority + repeat settings — the alg-table types' session-size section.
    private func sessionSettingsSection(total: Int) -> some View {
        Section("Session") {
            countPickerRow(total: total)
            priorityPickerRow
            thresholdPickerRow
            maxRepeatsPickerRow
        }
    }

    /// Chip row for subset selection (LTCT's UU/UD/DU/DD, twists' UU/UD/DD). At least one
    /// subset always stays selected.
    private func subsetButtons(options: [String], selection: Binding<Set<String>>) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: 8) {
            ForEach(options, id: \.self) { subset in
                let selected = selection.wrappedValue.contains(subset)
                Button(action: {
                    if selected && selection.wrappedValue.count > 1 {
                        selection.wrappedValue.remove(subset)
                    } else {
                        selection.wrappedValue.insert(subset)
                    }
                }) {
                    Text(subset)
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(selected ? Color.orange : Color(.secondarySystemBackground))
                        .foregroundColor(selected ? .white : .primary)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: - Per-case blddb algs

    /// The blddb table the current training type's cases live in (fallback search covers
    /// the rest anyway — this just orders the results).
    private var preferredAlgTable: AlgDBTable {
        AlgDatabase.preferredTable(forTraining: pieceType)
    }

    /// Every visible case's state, keyed by its pair/letter — the key for the blddb case→algs
    /// lookup and for the user's main alg (`UserAlgStore`, via `AlgDatabase.stateKey`).
    /// Built ONCE per table render: the case-table generators produce the whole case list, so
    /// asking them per row was quadratic (66 rows × 66 generated cases every body evaluation).
    private func caseStates(for pairs: [String], category: String,
                            bufferKey: String) -> [String: CubeState] {
        BLDPairGenerator.caseStates(category: category, buffer: bufferKey, pairs: pairs)
    }

    private func showAlgs(for row: AlgRowStats, bufferKey: String) {
        guard let state = row.state else { return }
        algSheetInfo = CaseAlgSheetInfo(title: "\(row.display) · \(bufferKey)",
                                        state: state, preferred: preferredAlgTable)
    }

    // MARK: - Alg table

    private enum AlgSortColumn { case alg, count, avg, avg5, last }
    @State private var algSort: AlgSortColumn = .alg
    @State private var algSortDescending = false

    private func setAlgSort(_ column: AlgSortColumn) {
        if algSort == column {
            algSortDescending.toggle()
        } else {
            algSort = column
            // Times/N start slowest/most-trained first; the alg column alphabetical.
            algSortDescending = column != .alg
        }
    }

    /// One table row's precomputed display stats. Built once per body evaluation — `avgTrimmed`
    /// sorts the case's whole attempt history, so it must never run inside a sort comparator
    /// (O(log P) times per row) or once more per rendered row, as it originally did.
    private struct AlgRowStats: Identifiable {
        let pair: String        // canonical letters (selection/storage key)
        let display: String     // user's display letters (rendered + Alg-column sort)
        let count: Int
        let avgTrimmed: Double
        let avg5: Double
        let last: Double?
        /// The case's CubeState (nil only if the generators don't know this pair) and where it
        /// stands in the user's alg set — the book icon's color (green assigned / orange needs
        /// input / red none). Learning mode requires a main alg, i.e. anything but red.
        let state: CubeState?
        let algStatus: UserAlgStore.AlgStatus
        var id: String { pair }
    }

    /// Rows with their stats computed once each, ordered per the tapped column. Untrained cases
    /// always sink to the bottom of a stat sort (alphabetical among themselves).
    private func algRowStats(_ pairs: [String], category: String, bufferKey: String) -> [AlgRowStats] {
        let states = caseStates(for: pairs, category: category, bufferKey: bufferKey)
        let rows = pairs.map { pair -> AlgRowStats in
            let e = storage.entry(category: category, buffer: bufferKey, pair: pair)
            let display = DisplayLetters.caseLabel(category: category, buffer: bufferKey,
                                                   letters: pair).text
            let state = states[pair]
            let status = state.map { userAlgs.status(forCase: AlgDatabase.stateKey($0)) }
                ?? .unassigned
            return AlgRowStats(pair: pair, display: display, count: e.count, avgTrimmed: e.avgTrimmed,
                               avg5: e.avgTotal5, last: e.lastTotal,
                               state: state, algStatus: status)
        }
        guard algSort != .alg else {
            return algSortDescending ? rows.sorted { $0.display > $1.display }
                                     : rows.sorted { $0.display < $1.display }
        }
        func value(_ row: AlgRowStats) -> Double? {
            guard row.count > 0 else { return nil }
            switch algSort {
            case .count: return Double(row.count)
            case .avg:   return row.avgTrimmed
            case .avg5:  return row.avg5
            case .last:  return row.last
            case .alg:   return nil
            }
        }
        return rows.sorted { a, b in
            switch (value(a), value(b)) {
            case (nil, nil):             return a.display < b.display
            case (nil, _):               return false
            case (_, nil):               return true
            case (let va?, let vb?):
                if va == vb { return a.display < b.display }
                return algSortDescending ? va > vb : va < vb
            }
        }
    }

    private func sortHeader(_ label: String, column: AlgSortColumn,
                            width: CGFloat, alignment: Alignment = .trailing) -> some View {
        Button(action: { setAlgSort(column) }) {
            HStack(spacing: 2) {
                if alignment == .trailing { Spacer(minLength: 0) }
                Text(label)
                if algSort == column {
                    Image(systemName: algSortDescending ? "chevron.down" : "chevron.up")
                        .font(.system(size: 7, weight: .bold))
                }
                if alignment == .leading { Spacer(minLength: 0) }
            }
        }
        .buttonStyle(.plain)
        .frame(width: width, alignment: alignment)
    }

    /// Selectable alg table (all `usesCaseTable` types): one row per case with total attempt
    /// count, trimmed all-time average, avg-of-5 and last time; tap a row to toggle it, tap a
    /// column header to sort by it (again to reverse), header button (de)selects every visible
    /// row at once. `bufferKey` is the stored-times buffer axis (parity keys on buffer+swap).
    private func algTableSection(pairs: [String], selection: Binding<Set<String>>,
                                 category: String, bufferKey: String = "UFR") -> some View {
        let selectedCount = pairs.filter { selection.wrappedValue.contains($0) }.count
        let allSelected = selectedCount == pairs.count && !pairs.isEmpty
        let ordered = algRowStats(pairs, category: category, bufferKey: bufferKey)
        return Section {
            HStack(spacing: 8) {
                sortHeader("Alg", column: .alg, width: 56, alignment: .leading)
                Spacer(minLength: 0)
                sortHeader("N", column: .count, width: 30)
                sortHeader("avg", column: .avg, width: 50)
                sortHeader("avg 5", column: .avg5, width: 50)
                sortHeader("last", column: .last, width: 50)
            }
            .font(.caption.bold())
            .foregroundColor(.secondary)
            .padding(.vertical, 2)
            .listRowInsets(Self.algTableRowInsets)

            ForEach(ordered) { row in
                algRow(row: row, selected: selection.wrappedValue.contains(row.pair),
                       toggle: {
                    if selection.wrappedValue.contains(row.pair) {
                        selection.wrappedValue.remove(row.pair)
                    } else {
                        selection.wrappedValue.insert(row.pair)
                    }
                },
                       showAlgs: { showAlgs(for: row, bufferKey: bufferKey) })
            }
        } header: {
            HStack {
                Text("Algs (\(selectedCount)/\(pairs.count) selected)")
                Spacer()
                Button(allSelected ? "Deselect all" : "Select all") {
                    if allSelected {
                        selection.wrappedValue.subtract(pairs)
                    } else {
                        selection.wrappedValue.formUnion(pairs)
                    }
                }
                .font(.caption)
            }
        }
    }

    private func algRow(row: AlgRowStats, selected: Bool,
                        toggle: @escaping () -> Void,
                        showAlgs: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Text(row.display)
                .font(.headline.monospaced())
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .frame(width: 56)
                .padding(.vertical, 2)
                .background(selected ? Color.orange : Color(.secondarySystemBackground))
                .foregroundColor(selected ? .white : .secondary)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            // blddb algs for this case (borderless so the row tap still toggles selection).
            Button(action: showAlgs) {
                Image(systemName: "text.book.closed")
                    .font(.footnote)
                    .foregroundColor(AlgStatusIcon.color(row.algStatus))
            }
            .buttonStyle(.borderless)
            Spacer(minLength: 0)
            Text(row.count == 0 ? "-" : "\(row.count)")
                .font(.caption.monospacedDigit())
                .foregroundColor(.secondary)
                .frame(width: 30, alignment: .trailing)
            Text(row.count == 0 ? "-" : String(format: "%.2f", row.avgTrimmed))
                .font(.subheadline.monospacedDigit())
                .foregroundColor(timeColor(row.avgTrimmed))
                .frame(width: 50, alignment: .trailing)
            Text(row.avg5 == 0 ? "-" : String(format: "%.2f", row.avg5))
                .font(.subheadline.monospacedDigit())
                .foregroundColor(timeColor(row.avg5))
                .frame(width: 50, alignment: .trailing)
            Text(row.last.map { String(format: "%.2f", $0) } ?? "-")
                .font(.subheadline.monospacedDigit())
                .foregroundColor(.secondary)
                .frame(width: 50, alignment: .trailing)
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: toggle)
        .listRowInsets(Self.algTableRowInsets)
    }

    /// Alg-table rows are dense (a set can run to hundreds of cases), so they drop the Form's
    /// default ~11 pt vertical row padding; the Form's `defaultMinListRowHeight` is lowered to
    /// match, since the 44 pt default would otherwise put the height straight back.
    private static let algTableRowInsets = EdgeInsets(top: 3, leading: 20, bottom: 3, trailing: 20)

    /// Same color code as the Stats tab's pair rows.
    private func timeColor(_ t: Double) -> Color {
        if t == 0   { return .gray }
        if t < 2.0  { return .green }
        if t < 3.0  { return .yellow }
        return .red
    }

    /// Publish the configured category/buffer so the Stats tab lands on it when opened next.
    private func publishStatsContext() {
        let cfg = makeConfig()
        StatsNavContext.last = .training(category: cfg.category, buffer: cfg.storageBuffer)
    }

    private func makeConfig() -> TrainingConfig {
        TrainingConfig(
            pieceType: pieceType,
            // The fixed-buffer case-table types pin their buffer; parity uses the chosen
            // (order-dependent) one.
            buffer: {
                switch pieceType {
                case .ltct, .t2c, .corner3Twist, .corner2Twist: return "UFR"
                case .edgeTwist:                                return "UF"
                default:                                        return buffer
                }
            }(),
            firstTarget: firstTarget,
            mode: trainingMode,
            // Unclamped on purpose: `drawCases` already treats any count at or above the
            // pool size as "train everything", so a stale 20 left over from a bigger subset
            // means exactly what the picker is showing (ALL) without re-deriving the pool here.
            // Forced to ALL where no count row is shown (see `usesCaseCount`).
            caseCount: usesCaseCount ? storedCaseCount.wrappedValue : .max,
            casePriority: usesCaseCount ? casePriority : .none,
            threshold: threshold,
            maxRepeats: maxRepeats,
            ltctSubsets: ltctSubsets,
            twistSubsets: twistSubsets,
            t2cSubsets: t2cSubsets,
            paritySwap: paritySwap,
            parityOrder: settings.solveOrder,
            // Marathon has no case table, so learning mode never applies there even if the
            // toggle was left on while switching modes.
            learningMode: learningMode && usesAlgTable,
            display: pairDisplay,
            selectedPairs: {
                switch pieceType {
                case .ltct:         return selectedLTCTPairs
                case .t2c:          return selectedT2CPairs
                case .corner3Twist: return selected3TwistPairs
                case .corner2Twist: return selected2TwistPairs
                case .edgeTwist:    return selectedEdgeTwistPairs
                case .parity:       return selectedParityLetters
                case .corner, .edge:
                    // Visible ∩ selected — the generator emits both pair orders, so the
                    // include-inverse toggle only holds through the visible-set filter.
                    return trainingMode == .single ? Set(selectedVisiblePairs) : nil
                }
            }()
        )
    }

    private func startSession() {
        guard bluetooth.isCubeConnected else {
            showNoCubeAlert = true
            return
        }
        // Learning mode reveals the case's main alg — it can't start on cases that have none.
        if learningMode, usesAlgTable {
            let missing = missingMainAlgPairs
            if !missing.isEmpty {
                missingAlgCount = missing.count
                showMissingAlgsAlert = true
                return
            }
        }
        showingSession = true
    }


}

// MARK: - Alg-assignment book icon

/// The shared meaning of the book icon on every case row (training menu + Stats tab):
/// green = a main alg is set, orange = an execution matched several algs and the app needs
/// the user to say which they did, red = no main alg at all.
enum AlgStatusIcon {
    static let systemName = "text.book.closed"

    static func color(_ status: UserAlgStore.AlgStatus) -> Color {
        switch status {
        case .assigned:   return .green
        case .needsInput: return .orange
        case .unassigned: return .red
        }
    }
}

// MARK: - Per-case blddb alg sheet

struct CaseAlgSheetInfo: Identifiable {
    let title: String          // "<display pair> · <buffer key>"
    let state: CubeState
    let preferred: AlgDBTable
    var id: String { title }
}

/// Every published blddb alg for one training case, loaded from the state-keyed index
/// (`AlgDatabase.algs(solving:preferred:)`). The first-ever open pays the one-time index
/// build (~16k rawKey replays), hence the off-main task + spinner.
/// The user's algs for the case (`UserAlgStore`) are hoisted to the top and marked — the main
/// alg first with an orange star, then any alternatives. Tapping a row makes that alg the main
/// one; its context menu adds/removes it as an alternative (an alg the user also performs for
/// this case) and copies it.
/// Questions only the user can answer come first, above the full list: an execution that matched
/// several published algs (which one was it?), and a new alg recorded from a solve or a training
/// session (how were its moves turned?).
struct CaseAlgSheet: View {
    let info: CaseAlgSheetInfo
    /// Cube to capture a custom alg on; nil hides the "Add" button (the Stats tab deliberately
    /// doesn't observe `BluetoothManager` — see StatsView).
    var bluetooth: BluetoothManager?
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var userAlgs = UserAlgStore.shared
    @ObservedObject private var customAlgs = UserCustomAlgStore.shared
    @State private var algs: [AlgDatabase.CaseAlg]?
    @State private var showAddAlg = false
    @State private var showNoCube = false
    /// Non-nil = the spelling flow is up for an auto-recorded alg.
    @State private var spelling: CustomAlgEntry?

    private var caseKey: String { AlgDatabase.stateKey(info.state) }

    /// Db order with the user's own algs hoisted to the front: main first, then alternatives
    /// in the order they were recorded. One the db has no entry for is listed all the same:
    /// earlier versions filed some executions as "x2 <alg> x2", which is nobody's published
    /// text, and dropping those here made a "recorded" alg impossible to find.
    private func displayOrder(_ algs: [AlgDatabase.CaseAlg],
                              main: String?, alternatives: [String]) -> [AlgDatabase.CaseAlg] {
        let mine = (main.map { [$0] } ?? []) + alternatives
        guard !mine.isEmpty else { return algs }
        let rank = Dictionary(uniqueKeysWithValues: mine.enumerated().map { ($0.element, $0.offset) })
        let hoisted = mine.map { alg in
            algs.first { $0.display == alg }
                ?? AlgDatabase.CaseAlg(display: alg, table: info.preferred)
        }
        return hoisted + algs.filter { rank[$0.display] == nil }
    }

    var body: some View {
        NavigationStack {
            Group {
                if let algs {
                    if algs.isEmpty, userAlgs.allAlgs(forCase: caseKey).isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "questionmark.circle")
                                .font(.largeTitle)
                                .foregroundColor(.secondary)
                            Text("No algs found in the database for this case.")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .padding()
                    } else {
                        let main = userAlgs.mainAlg(forCase: caseKey)
                        let alternatives = userAlgs.alternatives(forCase: caseKey)
                        List {
                            newAlgSection
                            pendingChoiceSection
                            Section {
                                ForEach(displayOrder(algs, main: main,
                                                     alternatives: alternatives)) { alg in
                                    let isMain = alg.display == main
                                    let isAlt = alternatives.contains(alg.display)
                                    Button {
                                        UserAlgStore.shared.setMainAlg(alg.display,
                                                                       forCase: caseKey)
                                    } label: {
                                        HStack {
                                            Text(alg.display)
                                                .font(.subheadline.monospaced())
                                                .foregroundColor(.primary)
                                                .fixedSize(horizontal: false, vertical: true)
                                            Spacer()
                                            if isMain {
                                                Label("Main", systemImage: "star.fill")
                                                    .font(.caption.bold())
                                                    .foregroundColor(.orange)
                                                    .labelStyle(.titleAndIcon)
                                            } else if isAlt {
                                                Label("Alt", systemImage: "star.leadinghalf.filled")
                                                    .font(.caption.bold())
                                                    .foregroundColor(.blue)
                                                    .labelStyle(.titleAndIcon)
                                            }
                                        }
                                    }
                                    .contextMenu {
                                        if !isMain {
                                            Button {
                                                UserAlgStore.shared.setMainAlg(alg.display,
                                                                               forCase: caseKey)
                                            } label: {
                                                Label("Set as main", systemImage: "star.fill")
                                            }
                                            Button {
                                                UserAlgStore.shared.toggleAlternative(
                                                    alg.display, forCase: caseKey)
                                            } label: {
                                                Label(isAlt ? "Remove alternative"
                                                            : "Add as alternative",
                                                      systemImage: isAlt ? "star.slash"
                                                                         : "star.leadinghalf.filled")
                                            }
                                        }
                                        Button {
                                            UIPasteboard.general.string = alg.display
                                        } label: {
                                            Label("Copy", systemImage: "doc.on.doc")
                                        }
                                    }
                                }
                            } footer: {
                                Text("Tap an alg to make it your main alg for this case. "
                                     + "Hold an alg for more — including adding it as an "
                                     + "alternative you also perform for this case.")
                            }
                        }
                        .listStyle(.plain)
                    }
                } else {
                    CubeLoadingView(label: "Loading algs…")
                }
            }
            .navigationTitle(info.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let bluetooth {
                    ToolbarItem(placement: .cancellationAction) {
                        Button {
                            if bluetooth.isCubeConnected { showAddAlg = true } else { showNoCube = true }
                        } label: {
                            Label("Add", systemImage: "plus")
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .task { await loadAlgs() }
        .sheet(isPresented: $showAddAlg) {
            if let bluetooth {
                AddCustomAlgView(target: info.state, preferred: info.preferred, bluetooth: bluetooth) {
                    Task { await loadAlgs() }
                }
            }
        }
        .sheet(item: $spelling) { entry in
            AddCustomAlgView(target: info.state, preferred: info.preferred,
                             capturedMoves: entry.executedMoves, bluetooth: bluetooth) {
                Task { await loadAlgs() }
            }
        }
        .alert("No Cube Connected", isPresented: $showNoCube) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Connect a cube (Connect tab) to record your own alg.")
        }
    }

    /// Algs recorded from the user's own executions that they haven't spelled out yet.
    @ViewBuilder
    private var newAlgSection: some View {
        let unspelled = customAlgs.unspelled(forState: caseKey)
        if !unspelled.isEmpty {
            Section {
                ForEach(unspelled) { entry in
                    Button { spelling = entry } label: {
                        HStack {
                            Text(entry.display)
                                .font(.subheadline.monospaced())
                                .foregroundColor(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption2.bold())
                                .foregroundColor(.secondary)
                        }
                    }
                }
            } header: {
                Label("How did you turn it?", systemImage: "questionmark.circle.fill")
                    .foregroundColor(.orange)
            } footer: {
                Text("You executed this and it isn't in the alg database, so it was saved as "
                     + "your own alg. The cube can't tell slices and wides from outer turns. "
                     + "Tap it to spell it out, or to remove it.")
            }
        }
    }

    /// The unanswered "which of these did you do?" question a training session left for this
    /// case (`UserAlgStore.requestChoice`). Answering records the alg — main when the case has
    /// none, else an alternative — which settles the question; "None of these" drops it without
    /// recording anything, for an execution that was really a custom alg or a misexecution.
    @ViewBuilder
    private var pendingChoiceSection: some View {
        if let candidates = userAlgs.pendingCandidates(forCase: caseKey) {
            Section {
                ForEach(candidates, id: \.self) { alg in
                    Button {
                        UserAlgStore.shared.recordUsage(alg, forCase: caseKey)
                        UserAlgStore.shared.clearChoice(forCase: caseKey)
                    } label: {
                        AlgChoiceRow(alg: alg, caseKey: caseKey)
                    }
                }
                Button("None of these") {
                    UserAlgStore.shared.clearChoice(forCase: caseKey)
                }
                .font(.subheadline)
                .foregroundColor(.secondary)
            } header: {
                Label("Which alg did you do?", systemImage: "questionmark.circle.fill")
                    .foregroundColor(.orange)
            } footer: {
                Text("You trained this case and these published algs all produce exactly the "
                     + "moves the cube saw, so it can't tell them apart.")
            }
        }
    }

    private func loadAlgs() async {
        let state = info.state
        let preferred = info.preferred
        algs = await Task.detached(priority: .userInitiated) {
            AlgDatabase.shared.algs(solving: state, preferred: preferred)
        }.value
    }
}

/// The one part of the training menu that needs LIVE connection state. Isolated so the
/// per-BLE-packet re-renders its observation causes stay confined to this trivial body —
/// the menu itself holds bluetooth as a plain reference (see TrainingMenuView.bluetooth).
private struct ConnectionWarningSection: View {
    @EnvironmentObject var bluetooth: BluetoothManager

    var body: some View {
        if case .disconnected = bluetooth.connectionState {
            Section {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                    Text("No cube connected. Go to Connect tab first.")
                        .font(.footnote)
                }
            }
        }
    }
}

#Preview {
    TrainingMenuView(bluetooth: BluetoothManager())
        .environmentObject(BluetoothManager())
        .environmentObject(TimesStorage.shared)
}
