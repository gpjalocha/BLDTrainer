import Foundation
import Combine
import SwiftUI
import UIKit

// MARK: - Training configuration

struct TrainingConfig {
    var pieceType: PieceType = .corner
    var buffer: String = "UFR"
    var firstTarget: String = "A"
    var mode: TrainingMode = .single
    /// How many cases the session draws from the pool it would otherwise train in full
    /// (`Int.max` = all of them). Applies to every training type: corner/edge marathon draws
    /// from the buffer's whole pair pool, every other type from the menu table's selected rows.
    var caseCount: Int = .max
    /// Which `caseCount` cases to draw when the pool is bigger than the count.
    var casePriority: CasePriority = .none
    var threshold: Double = 2.0
    /// How many repeat passes over still-slow pairs are allowed before the session
    /// force-finishes (leftovers land in `unfinishedPairs`).
    var maxRepeats: Int = 3
    var ltctSubsets: Set<String> = ["UU", "UD", "DU", "DD"]
    /// 3-twist / 2-twist only: which U/D-layer subsets to train. Order-free (the two twisted
    /// corners are unordered), so there is no "DU".
    var twistSubsets: Set<String> = ["UU", "UD", "DD"]
    /// T2C only: layers of the two swapped corners, order-free like `twistSubsets`.
    var t2cSubsets: Set<String> = ["UU", "UD", "DD"]
    /// Parity only: the mental swap ("UF-UR" style token) and the solve order captured at
    /// session start — the cases differ per order (CEEC: corner targets, ECCE: edge targets).
    var paritySwap: String = "UF-UR"
    var parityOrder: SolveOrder = .ceec
    /// Learning mode (every mode except corner/edge marathon): times are NOT recorded, and the
    /// case's main alg (`UserAlgStore`) is revealed once the user stalls: `learningRevealDelay`
    /// seconds with no reaction to the case, or `learningStallDelay` seconds after their last
    /// move. The menu only allows it once every trained case has a main alg.
    var learningMode: Bool = false
    /// What the session shows for each case: the letters, the memo word, or both.
    var display: PairDisplay = .both
    /// Train just these cases (from the menu's alg table): the case-table types plus
    /// corner/edge single-pair mode (there = visible ∩ selected, which also enforces the
    /// "Include inverse" toggle). nil = all (corner/edge marathon).
    var selectedPairs: Set<String>? = nil

    /// How long learning mode waits for the first move before showing the alg.
    static let learningRevealDelay: Double = 3
    /// How long learning mode waits after the most recent move before showing the alg: a
    /// user who started turning and then got stuck mid-alg needs it just as much as one who
    /// never started. Longer than `learningRevealDelay` because a short pause to think
    /// between moves is normal execution, not a request for help.
    static let learningStallDelay: Double = 5

    enum TrainingMode: String { case single, marathon }

    /// How a case is presented during the session. Some blinders drill the letters, some the
    /// memo image, some want both — it changes nothing but the session screen.
    enum PairDisplay: String, CaseIterable, Identifiable {
        case both, letters, word

        var id: String { rawValue }

        var label: String {
            switch self {
            case .both:    return "Both"
            case .letters: return "Letters"
            case .word:    return "Word"
            }
        }

        var showsLetters: Bool { self != .word }
        var showsWord: Bool { self != .letters }
    }

    /// How a session draws `caseCount` cases out of a bigger pool. Both non-random modes
    /// always deliver the requested count: they rank the WHOLE pool (untrained cases
    /// included) and take the head, so a barely-trained buffer just fills up with untrained
    /// cases in random order rather than yielding a short session.
    enum CasePriority: String, CaseIterable, Identifiable {
        /// Uniformly random, the original behavior.
        case none
        /// Mostly the slowest cases (highest all-time trimmed average), with
        /// `randomShare` of the draw left random — see `TrainingSessionViewModel.rankedDraw`.
        /// Untrained cases have no average to rank on and sink below every trained one.
        case slowest
        /// Fewest recorded attempts first (never-trained = 0), ties shuffled.
        case lessTrained

        var id: String { rawValue }

        var label: String {
            switch self {
            case .none:        return "None"
            case .slowest:     return "Slowest"
            case .lessTrained: return "Less trained"
            }
        }

        /// Fraction of the draw filled at random rather than off the ranking. Drilling the
        /// literal top-N slowest cases means the same cases every session until they move,
        /// and never seeing the rest — a fifth of the session kept random keeps the whole
        /// set in rotation while the bulk of it still goes where it is needed.
        var randomShare: Double {
            switch self {
            case .none:        return 1
            case .slowest:     return 0.2
            case .lessTrained: return 0
            }
        }

        /// One-line explanation behind the menu's (?) icon.
        var help: String {
            switch self {
            case .none:        return "Cases are drawn uniformly at random."
            case .slowest:
                return "80% of the session is drawn from your slowest cases (by all-time "
                     + "trimmed average), the other 20% at random so the rest of the set "
                     + "still comes up. Untrained cases rank below every trained one."
            case .lessTrained:
                return "The cases you have trained least often come first, never-trained "
                     + "ones included."
            }
        }
    }

    var category: String {
        switch pieceType {
        case .corner:       return "corners BLD"
        case .edge:         return "edges BLD"
        case .ltct:         return "LTCT"
        case .t2c:          return "T2C"
        case .corner3Twist: return "corners BLD 3-twists"
        case .corner2Twist: return "corners BLD 2-twists"
        case .edgeTwist:    return "edges BLD twists"
        case .parity:       return "parity"
        }
    }

    /// Buffer axis of the storage key. Parity cases differ per mental swap — the same letter
    /// with a different swap is a different alg — so the swap is part of the key.
    var storageBuffer: String {
        pieceType == .parity ? "\(buffer) \(paritySwap)" : buffer
    }
}

// MARK: - Training phase

enum TrainingPhase {
    case idle
    case showingPair
    case executing
    case completed
    case finished
}

// MARK: - Training Session ViewModel

@MainActor
final class TrainingSessionViewModel: ObservableObject {
    @Published var phase: TrainingPhase = .idle
    @Published var currentPairIndex: Int = 0
    @Published var pairs: [String] = []
    @Published var expectedStates: [CubeState] = []
    @Published var currentMemo: String = ""
    @Published var nextMemo: String = ""
    @Published var lastTotalTime: Double = 0
    @Published var lastReactionTime: Double = 0
    @Published var sessionLog: [LogEntry] = []
    @Published var isActive: Bool = false
    /// Session paused from the cube (`MoveShortcut.dQuadLabel`) or the pause button: the case
    /// is hidden, the attempt in progress is discarded, and nothing is tracked until the
    /// resume gesture (`MoveShortcut.uInverseLabel`) or the play button restarts it.
    @Published private(set) var isPaused: Bool = false
    /// Pairs still over the threshold when the session ended because `maxRepeats` ran out.
    @Published var unfinishedPairs: [String] = []
    /// Learning mode: the current case's main alg once it has been revealed (after
    /// `TrainingConfig.learningRevealDelay` seconds without a move), else nil. Cleared at
    /// every new pair; stays up for the rest of a pair once shown.
    @Published var revealedAlg: String?
    /// Post-session auto-learn (see `learnAlgsFromSession`): cases whose execution matched
    /// several published algs, so only the user can say which one they performed. Filled once
    /// the session finishes; answering a case removes it from the list. Skipping is fine —
    /// the questions persist in `UserAlgStore` and stay visible on the menu's alg table.
    @Published var algChoices: [AlgDatabase.TrainingAlgChoice] = []
    /// Post-session auto-learn: cases executed with an alg nobody published. Each is already
    /// recorded as the user's own; the finished screen asks how the moves were turned.
    @Published var newAlgs: [AlgDatabase.TrainingNewAlg] = []
    /// The latest completed case's verdict against `config.threshold`, driving the session
    /// screen's green (at or under) / red (over) blink. `id` advances on every completion so
    /// two greens in a row each blink.
    struct CompletionFlash: Equatable {
        let id: Int
        let underThreshold: Bool
    }
    @Published private(set) var completionFlash: CompletionFlash?
    /// Cases that gained a main alg / an alternative from this session's executions.
    @Published var learnedMainAlgs: [String] = []
    @Published var learnedAlternativeAlgs: [String] = []

    struct LogEntry: Identifiable {
        let id = UUID()
        let pair: String
        let memo: String
        let totalTime: Double
        let reactionTime: Double
        let tps: Double
        let timestamp: Date
    }

    var config: TrainingConfig
    private let bluetooth: BluetoothManager
    private let storage: TimesStorage
    private var cancellables = Set<AnyCancellable>()

    // Timing
    private var startTime: Date?
    private var firstMoveTime: Date?
    private var moveCountAtStart: Int = 0
    /// Seconds from the pair's start to each executed move — the input `SolveDerivedStats.fluency`
    /// needs (same shape as a solve's `decodedMoveTimes`: [0] is the reaction, and the pacing
    /// score normalizes by the first→last span, so the reaction doesn't leak into it).
    private var moveTimes: [Double] = []
    /// The current pair's executed moves, in the user's solving orientation (reset per pair
    /// alongside `moveTimes`) — the input the post-session alg auto-learn matches against the
    /// db, exactly like a solve reconstruction's per-row moves.
    private var pairMoves: [String] = []
    /// One clean execution per case (latest wins), collected across the session's passes.
    private var executions: [String: AlgDatabase.TrainingExecution] = [:]
    private var didLearnAlgs = false

    // Marathon repeat tracking
    private var slowPairIndices: [Int] = []
    private var repeatPassCount = 0

    // Learning mode: the pending "show the alg" reveal for the current pair.
    private var revealTask: Task<Void, Never>?

    /// Cube-driven shortcuts (reset / pause / resume) — see `MoveShortcutDetector`. Every
    /// pattern is net-identity, so recognizing one never disturbs the case being trained.
    private var shortcuts = MoveShortcutDetector()

    init(config: TrainingConfig, bluetooth: BluetoothManager, storage: TimesStorage = .shared) {
        self.config   = config
        self.bluetooth = bluetooth
        self.storage  = storage
    }

    // MARK: - Setup

    func startSession() {
        generatePairs()
        guard !pairs.isEmpty else { return }
        isActive = true
        isPaused = false
        phase = .idle
        currentPairIndex = 0
        sessionLog = []
        slowPairIndices = []
        repeatPassCount = 0
        unfinishedPairs = []
        executions = [:]
        didLearnAlgs = false
        algChoices = []
        newAlgs = []
        learnedMainAlgs = []
        learnedAlternativeAlgs = []
        advanceToNextPair()
    }

    /// Ends the session early (the "End" button, or the sheet going away). The executions so
    /// far are still worth learning from — a session abandoned at case 60 of 66 saw 60 real
    /// algs — so the same auto-learn pass runs; its questions just land in `UserAlgStore`
    /// (orange book icons in the menu) instead of on a finished screen nobody will see.
    func stopSession() {
        isActive = false
        isPaused = false
        phase = .idle
        cancelReveal()
        cancellables.removeAll()
        learnAlgsFromSession()
    }

    private func generatePairs() {
        if config.pieceType == .ltct {
            var cases = BLDPairGenerator.generateLTCTCases(subsets: config.ltctSubsets)
            if let chosen = config.selectedPairs {
                cases = cases.filter { chosen.contains($0.pair) }
            }
            setCases(drawCases(cases, pair: \.pair), pair: \.pair, state: \.state)
            return
        }
        if config.pieceType == .t2c {
            var cases = BLDPairGenerator.generateT2CCases(subsets: config.t2cSubsets)
            if let chosen = config.selectedPairs {
                cases = cases.filter { chosen.contains($0.pair) }
            }
            setCases(drawCases(cases, pair: \.pair), pair: \.pair, state: \.state)
            return
        }
        if config.pieceType == .corner3Twist {
            var cases = BLDPairGenerator.generateCorner3TwistCases(subsets: config.twistSubsets)
            if let chosen = config.selectedPairs {
                cases = cases.filter { chosen.contains($0.pair) }
            }
            setCases(drawCases(cases, pair: \.pair), pair: \.pair, state: \.state)
            return
        }
        if config.pieceType == .corner2Twist {
            var cases = BLDPairGenerator.generateCorner2TwistCases(subsets: config.twistSubsets)
            if let chosen = config.selectedPairs {
                cases = cases.filter { chosen.contains($0.pair) }
            }
            setCases(drawCases(cases, pair: \.pair), pair: \.pair, state: \.state)
            return
        }
        if config.pieceType == .edgeTwist {
            var cases = BLDPairGenerator.generateEdgeTwistCases()
            if let chosen = config.selectedPairs {
                cases = cases.filter { chosen.contains($0.pair) }
            }
            setCases(drawCases(cases, pair: \.pair), pair: \.pair, state: \.state)
            return
        }
        if config.pieceType == .parity {
            var cases = BLDPairGenerator.generateParityCases(
                order: config.parityOrder, buffer: config.buffer, swap: config.paritySwap)
            if let chosen = config.selectedPairs {
                cases = cases.filter { chosen.contains($0.letter) }
            }
            setCases(drawCases(cases, pair: \.letter), pair: \.letter, state: \.state)
            return
        }
        switch config.mode {
        case .single:
            var generated = BLDPairGenerator.generatePairs(
                type: config.pieceType,
                buffer: config.buffer,
                firstTarget: config.firstTarget
            )
            // The menu's alg table: deselected rows and (with "Include inverse" off) the
            // target-leading inverse pairs are dropped here.
            if let chosen = config.selectedPairs {
                generated = generated.filter(chosen.contains)
            }
            pairs = drawCases(generated, pair: { $0 })
        case .marathon:
            let pool = BLDPairGenerator.marathonPool(
                type: config.pieceType,
                buffer: config.buffer
            )
            pairs = drawCases(pool, pair: { $0 })
        }
        expectedStates = BLDPairGenerator.expectedStates(
            type: config.pieceType,
            buffer: config.buffer,
            pairs: pairs
        )
    }

    /// Publishes a drawn case list (the case-table types carry their own states, so they never
    /// go through `BLDPairGenerator.expectedStates`).
    private func setCases<C>(_ cases: [C], pair: (C) -> String, state: (C) -> CubeState) {
        pairs = cases.map(pair)
        expectedStates = cases.map(state)
    }

    /// Draws `config.caseCount` of `cases` per `config.casePriority`, shuffled.
    ///
    /// Ranking is over the WHOLE pool, so the requested count is always met: with two trained
    /// cases and a count of 20, "slowest" yields those two plus 18 random untrained ones. The
    /// picked set is then shuffled — the priority decides WHICH cases are trained, not the
    /// order they come up in (a fixed slowest-first order would also leak the ranking to the
    /// user mid-session).
    /// `pair` is `@escaping` because the ranking key below stores it in a closure — the draw
    /// is entirely synchronous, but a closure held in a `let` is escaping as far as the
    /// compiler is concerned.
    private func drawCases<C>(_ cases: [C], pair: @escaping (C) -> String) -> [C] {
        let count = config.caseCount
        guard count > 0, count < cases.count else { return cases.shuffled() }

        // Rank key, ascending — the head of the sort is what gets drawn.
        let key: ((C) -> Double)?
        switch config.casePriority {
        case .none:
            key = nil
        case .slowest:
            // Untrained cases have no average; negating turns "slowest first" into an
            // ascending key, and their sentinel keeps them below every trained one.
            key = { [storage, config] c in
                let entry = storage.entry(category: config.category,
                                          buffer: config.storageBuffer, pair: pair(c))
                return entry.count == 0 ? 1 : -entry.avgTrimmed
            }
        case .lessTrained:
            key = { [storage, config] c in
                Double(storage.entry(category: config.category,
                                     buffer: config.storageBuffer, pair: pair(c)).count)
            }
        }

        guard let key else { return Array(cases.shuffled().prefix(count)) }
        return rankedDraw(cases, key: key,
                          count: count, randomShare: config.casePriority.randomShare)
    }

    /// `count` cases: the head of the ranking by ascending `key`, with `randomShare` of the
    /// draw reserved for cases picked at random from everything the ranking didn't take.
    ///
    /// The random remainder is the point (see `CasePriority.randomShare`): a pure top-N draw
    /// serves the same cases every session until their averages move, and the rest of the set
    /// is never seen at all. Ties inside the ranking are broken randomly (a pre-shuffle plus a
    /// stable-by-construction sort), so an all-equal tier — e.g. every case untrained — is a
    /// uniform random draw rather than generation order.
    private func rankedDraw<C>(_ cases: [C], key: (C) -> Double,
                               count: Int, randomShare: Double) -> [C] {
        let randomCount = min(count, Int((Double(count) * randomShare).rounded(.down)))
        let rankedCount = count - randomCount
        let sorted = cases.shuffled().enumerated()
            .map { (offset: $0.offset, element: $0.element, key: key($0.element)) }
            .sorted { ($0.key, $0.offset) < ($1.key, $1.offset) }
            .map(\.element)
        var drawn = Array(sorted.prefix(rankedCount))
        // The random share comes strictly from what the ranking left over, so the two parts
        // can't overlap and the session always holds exactly `count` distinct cases.
        drawn += sorted.dropFirst(rankedCount).shuffled().prefix(randomCount)
        return drawn.shuffled()
    }

    // MARK: - Pair progression

    private func advanceToNextPair() {
        guard currentPairIndex < pairs.count else {
            handleSessionEnd()
            return
        }

        let pair = pairs[currentPairIndex]
        currentMemo = memoText(for: pair)
        shortcuts.reset()
        nextMemo = currentPairIndex + 1 < pairs.count ? memoText(for: pairs[currentPairIndex + 1]) : ""

        // Reset cube state and begin
        bluetooth.resetCubeState()
        startTime = Date()
        firstMoveTime = nil
        moveTimes = []
        pairMoves = []
        moveCountAtStart = bluetooth.moveCount
        phase = .showingPair
        cancelReveal()
        scheduleRevealIfLearning(after: TrainingConfig.learningRevealDelay)

        // Start listening to moves IMMEDIATELY - no delay
        // This ensures we catch the first move without lag
        subscribeToMoves()
    }
    
    // MARK: - Learning mode

    /// (Re)arms the "show me the alg" reveal for the current pair: after `delay` seconds with
    /// no move, the case's main alg (`UserAlgStore`, keyed by the pair's expected state)
    /// appears. Armed with `learningRevealDelay` when the pair is shown and re-armed with
    /// `learningStallDelay` on every move, so it is an inactivity timer — the alg shows
    /// whenever the user stops turning, before OR after their first move. (It used to be
    /// cancelled for good by the first move, so a user who turned a few moves and then got
    /// stuck never saw it.) Once shown, the alg stays for the rest of the pair.
    private func scheduleRevealIfLearning(after delay: Double) {
        revealTask?.cancel()
        revealTask = nil
        guard config.learningMode, revealedAlg == nil, isActive, !isPaused,
              currentPairIndex < expectedStates.count else { return }
        let caseKey = AlgDatabase.stateKey(expectedStates[currentPairIndex])
        guard let alg = UserAlgStore.shared.mainAlg(forCase: caseKey) else { return }
        let index = currentPairIndex
        // A `Task` rather than a dispatched work item: this class is `@MainActor`, so the
        // continuation after the sleep is already main-isolated and can touch `revealedAlg`
        // without a Sendable-closure escape hatch.
        revealTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds:
                UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self, self.isActive,
                  self.currentPairIndex == index else { return }
            self.revealedAlg = alg
        }
    }

    private func cancelReveal() {
        revealTask?.cancel()
        revealTask = nil
        revealedAlg = nil
    }

    private func subscribeToMoves() {
        cancellables.removeAll()
        bluetooth.movePublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] event in
                self?.handleMove(event)
            }
            .store(in: &cancellables)
    }

    private func handleMove(_ event: CubeMoveEvent) {
        guard isActive else { return }
        shortcuts.register(event.moveString, at: event.timestamp)

        if isPaused {
            // Nothing else reads the stream while paused, which is exactly why the resume
            // gesture may be a bare `U U'` — during a session that pattern is an ordinary
            // mistake-correction and would fire constantly.
            if shortcuts.consume(MoveShortcut.uInverse)
                || shortcuts.consume(MoveShortcut.uPrimeInverse) {
                resumeSession()
            }
            return
        }
        // Every move — the shortcut gestures' included — restarts the reveal's inactivity
        // clock (`pauseSession` below cancels it again for D4).
        scheduleRevealIfLearning(after: TrainingConfig.learningStallDelay)
        if shortcuts.consumeQuadEitherDirection(face: "U") {
            resetCurrentCase()
            return
        }
        if shortcuts.consumeQuadEitherDirection(face: "D") {
            pauseSession()
            return
        }

        // Record first move time (reaction time)
        if firstMoveTime == nil {
            firstMoveTime = event.timestamp
            phase = .executing
        }
        if let start = startTime {
            moveTimes.append(event.timestamp.timeIntervalSince(start))
        }
        pairMoves.append(event.moveString)

        // Check if cube matches expected state
        checkExpectedState()
    }

    private func checkExpectedState() {
        guard currentPairIndex < expectedStates.count else { return }
        let expected = expectedStates[currentPairIndex]
        guard bluetooth.currentCubeState.asString() == expected.asString() else {
            // Check if we accidentally skipped to a future state (canceled moves)
            checkForCanceledStates()
            return
        }

        // Solved!
        completePair()
    }
    
    private func checkForCanceledStates() {
        // Chaining consecutive algs without resetting only makes sense for the free-buffer
        // 3-cycle types (corners/edges). The fixed-buffer case-table types (LTCT, twists,
        // parity) each train a single self-contained alg, so a "canceled" composition would
        // just be a false skip — never look for one there.
        guard config.pieceType == .corner || config.pieceType == .edge else { return }
        // bluetooth.currentCubeState starts from solved at the beginning of each pair.
        // If the user executes the current alg plus one or more following algs without
        // resetting in between, the resulting state equals the composition of those
        // consecutive pair states (all relative to a fresh solved start).
        // We build that composition incrementally and check each prefix.
        guard currentPairIndex < expectedStates.count else { return }
        var accumulated = expectedStates[currentPairIndex]
        for k in (currentPairIndex + 1)..<expectedStates.count {
            accumulated = accumulated.applying(expectedStates[k])
            // If the composition of the chained pairs is the solved cube (e.g. AC followed
            // by CA), the user could skip both cases by doing nothing / self-cancelling moves
            // (U U'). A solved cube must never count as completing these pairs.
            if accumulated.isSolved { continue }
            if bluetooth.currentCubeState == accumulated {
                log("Canceled: executed pairs \(currentPairIndex) through \(k), advancing to \(k + 1)")
                currentPairIndex = k + 1
                advanceToNextPair()
                return
            }
        }
    }

    private func completePair() {
        let now = Date()
        let start = startTime ?? now
        let firstMove = firstMoveTime ?? now
        let totalTime    = now.timeIntervalSince(start)
        let reactionTime = firstMove.timeIntervalSince(start)
        let execTime     = now.timeIntervalSince(firstMove)
        let moves        = bluetooth.moveCount - moveCountAtStart
        let tps          = moves > 0 && execTime > 0 ? Double(moves) / execTime : 0

        let pair = pairs[currentPairIndex]
        recordExecution(pair: pair)

        // Store timing — except in learning mode, which is practice with the alg on hand and
        // would otherwise pollute the case's history with times the user was shown through.
        if !config.learningMode {
            storage.record(
                category: config.category,
                buffer: config.storageBuffer,
                pair: pair,
                reaction: reactionTime,
                execTime: execTime,
                totalTime: totalTime,
                tps: tps,
                fluency: SolveDerivedStats.fluency(times: moveTimes)
            )
        }

        // Track slow pairs for repeat pass (marathon mode, or the case-table types which
        // always run once)
        let tracksSlowPairs = config.mode == .marathon || config.pieceType.usesCaseTable
        if tracksSlowPairs && (totalTime > config.threshold || tps < 10) {
            slowPairIndices.append(currentPairIndex)
        }

        lastTotalTime    = totalTime
        lastReactionTime = reactionTime
        completionFlash = CompletionFlash(id: (completionFlash?.id ?? 0) + 1,
                                          underThreshold: totalTime <= config.threshold)
        phase = .completed

        let entry = LogEntry(
            pair: pair,
            memo: currentMemo,
            totalTime: totalTime,
            reactionTime: reactionTime,
            tps: tps,
            timestamp: now
        )
        sessionLog.append(entry)

        // Move to next pair WITHOUT delay — start listening immediately
        currentPairIndex += 1
        cancellables.removeAll()
        advanceToNextPair()
    }

    // MARK: - Reset / pause

    /// Re-anchors the cube for the case in progress — the "Reset Cube" button, and the
    /// `MoveShortcut.uQuadLabel` gesture that saves reaching for the phone after a slip.
    ///
    /// The clock keeps running: the attempt really did take this long, and pretending
    /// otherwise would quietly reward mistakes. What is dropped is the recorded move stream,
    /// which described a cube state that no longer exists — leaving it would score the case's
    /// fluency on moves that were undone, and hand the alg auto-learn an execution that
    /// replays to nothing (`recordExecution` would reject it anyway, one step later).
    func resetCurrentCase() {
        guard isActive, !isPaused else { return }
        bluetooth.resetCubeState()
        moveTimes = []
        pairMoves = []
        shortcuts.reset()
    }

    /// Pauses the session: the case is hidden and its attempt is thrown away, so the user can
    /// look away, fix the cube, or answer the door without a running clock deciding that the
    /// case is one they are slow at. Resuming starts the same case over from scratch.
    func pauseSession() {
        guard isActive, !isPaused else { return }
        isPaused = true
        cancelReveal()
        startTime = nil
        firstMoveTime = nil
        moveTimes = []
        pairMoves = []
        shortcuts.reset()
        phase = .showingPair
    }

    /// Restarts the paused case from scratch (a fresh cube anchor, a fresh clock).
    ///
    /// Deferred by one main-queue hop because the resume gesture arrives *inside* the move
    /// sink, and `advanceToNextPair` tears that subscription down to make a new one. Combine
    /// tolerates that, but the hop keeps the re-subscription out of the delivery it was
    /// triggered by — and `isPaused` clearing with it means the paused screen stays up until
    /// the case is genuinely re-armed, instead of flashing the old one for a frame.
    func resumeSession() {
        guard isActive, isPaused else { return }
        shortcuts.reset()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isActive, self.isPaused else { return }
            self.isPaused = false
            self.advanceToNextPair()
        }
    }

    // MARK: - Alg auto-learn

    /// Files the just-finished pair's moves as the case's execution, to be matched against the
    /// blddb after the session (`learnAlgsFromSession`).
    ///
    /// Only a stream that replays from solved back to the case's own expected state is kept:
    /// the pair is complete when the *cube* reaches that state, but the recorded stream can
    /// still disagree with it — a mid-pair "Reset Cube" re-anchors the cube without clearing
    /// what was already recorded, and a dropped BLE notification loses a move outright. Either
    /// way the leftover stream is not the alg the user performed, and learning a main alg from
    /// it would be worse than learning nothing.
    private func recordExecution(pair: String) {
        guard currentPairIndex < expectedStates.count, !pairMoves.isEmpty else { return }
        let expected = expectedStates[currentPairIndex]
        var replay = CubeState()
        for move in pairMoves { replay.applyMoveString(move) }
        guard replay == expected else { return }
        executions[AlgDatabase.stateKey(expected)] =
            AlgDatabase.TrainingExecution(pair: pair, state: expected, moves: pairMoves)
    }

    /// Matches every case executed this session against the blddb and records what it can:
    /// an unambiguous execution becomes the case's main alg (or an alternative when the case
    /// already has a different main), an ambiguous one becomes a question for the user. Runs
    /// off-main — the first db touch parses 1.45 MB — and publishes the questions to the
    /// finished screen, where they can be answered or skipped.
    private func learnAlgsFromSession() {
        let batch = Array(executions.values)
        // Runs at most once per session: `stopSession` fires again when the finished screen's
        // sheet is dismissed, and re-asking questions the user just answered would undo them.
        guard !batch.isEmpty, !didLearnAlgs else { return }
        didLearnAlgs = true
        let preferred = AlgDatabase.preferredTable(forTraining: config.pieceType)
        Task.detached(priority: .utility) { [weak self] in
            let outcome = AlgDatabase.shared.learnAlgs(from: batch, preferred: preferred)
            await MainActor.run {
                guard let self else { return }
                self.learnedMainAlgs = outcome.learnedMains.sorted()
                self.learnedAlternativeAlgs = outcome.learnedAlternatives.sorted()
                self.algChoices = outcome.choices.sorted { $0.pair < $1.pair }
                self.newAlgs = outcome.newAlgs.sorted { $0.pair < $1.pair }
            }
        }
    }

    /// The user answered one of the finished screen's questions: the alg joins their set for
    /// the case (main when it has none, else an alternative), which also settles the pending
    /// question in `UserAlgStore`.
    func answerAlgChoice(_ choice: AlgDatabase.TrainingAlgChoice, alg: String) {
        UserAlgStore.shared.recordUsage(alg, forCase: choice.caseKey)
        UserAlgStore.shared.clearChoice(forCase: choice.caseKey)
        algChoices.removeAll { $0.caseKey == choice.caseKey }
    }

    /// The user spelled out a new alg (`UserCustomAlgStore` has already replaced the guess).
    func didSpellAlg(_ alg: AlgDatabase.TrainingNewAlg) {
        newAlgs.removeAll { $0.caseKey == alg.caseKey }
    }

    /// The blddb table this session's cases belong to — where a custom alg for one of them
    /// merges in.
    var preferredAlgTable: AlgDBTable {
        AlgDatabase.preferredTable(forTraining: config.pieceType)
    }

    private func handleSessionEnd() {
        let tracksSlowPairs = config.mode == .marathon || config.pieceType.usesCaseTable
        if tracksSlowPairs && !slowPairIndices.isEmpty && repeatPassCount < config.maxRepeats {
            // Re-run slow pairs
            repeatPassCount += 1
            let repeatPairs  = slowPairIndices.map { pairs[$0] }
            let repeatStates = slowPairIndices.map { expectedStates[$0] }
            pairs          = repeatPairs
            expectedStates = repeatStates
            slowPairIndices = []
            currentPairIndex = 0
            advanceToNextPair()
        } else {
            // Still-slow pairs at the maxRepeats cutoff are the session's unfinished algs.
            // Deduped: marathon's random pair list can contain the same pair twice, and the
            // finished view's ForEach uses the pair string as its identity.
            var seen = Set<String>()
            unfinishedPairs = slowPairIndices.map { pairs[$0] }.filter { seen.insert($0).inserted }
            cancelReveal()
            phase = .finished
            isActive = false
            learnAlgsFromSession()
        }
    }

    // MARK: - Helpers

    /// Canonical pair -> what the user reads: their display letters (Settings lettering scheme)
    /// plus whatever rewrite the case type is memorized with (a buffer 2-twist's). `pairs`,
    /// storage keys, and selections all stay canonical; only rendering remaps.
    ///
    /// LTCT is the exception: its third target (the twisted corner's home sticker) is dropped
    /// here, so the session screen shows the bare pair ("BI", not "BI C"). It is always
    /// derivable from the second letter, and mid-execution the two shot targets are what the
    /// user reads. The menu's alg table still spells it out.
    func displayLabel(_ pair: String) -> String {
        let label = caseLabel(pair)
        return config.pieceType == .ltct ? label.memoPair : label.text
    }

    /// The case's memo word (keyed by the display letters the user memorizes).
    func memoWord(for pair: String) -> String {
        caseLabel(pair).word
    }

    private func caseLabel(_ pair: String) -> DisplayLetters.CaseLabel {
        DisplayLetters.caseLabel(pair, type: config.pieceType, parityOrder: config.parityOrder)
    }

    private func memoText(for pair: String) -> String { memoWord(for: pair) }

    var currentPairDisplay: String {
        guard currentPairIndex < pairs.count else { return "" }
        return displayLabel(pairs[currentPairIndex])
    }

    var progress: Double {
        guard !pairs.isEmpty else { return 0 }
        return Double(currentPairIndex) / Double(pairs.count)
    }
    
    private func log(_ msg: @autoclosure () -> String) {
        DebugLog.log("[TrainingVM] \(msg())")
    }
}

// MARK: - CubeState extension for cumulative state

extension CubeState {
    /// Apply another CubeState's permutation and orientation as a cumulative move
    func applying(_ other: CubeState) -> CubeState {
        var result = self
        var temp = CubeState()
        
        // Apply `other` on top of `self` by treating it as a series of 3-cycles
        // For now, just return other (simpler: expected states are independent)
        // In reality, we'd need to multiply the cube states
        
        // For BLD pairs (3-cycles), we can compute the cumulative state more directly:
        // Just apply the permutation of `other` to `self`
        for i in 0..<8 {
            result.cp[i] = self.cp[other.cp[i]]
            result.co[i] = (self.co[other.cp[i]] + other.co[i]) % 3
        }
        for i in 0..<12 {
            result.ep[i] = self.ep[other.ep[i]]
            result.eo[i] = (self.eo[other.ep[i]] + other.eo[i]) % 2
        }
        return result
    }
}
