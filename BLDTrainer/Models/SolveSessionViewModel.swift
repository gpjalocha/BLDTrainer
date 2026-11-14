import Foundation
import Combine
import UIKit

enum SolvePhase {
    case idle        // showing scramble, finger not down
    case holding     // finger down, timer shown, not held still long enough yet (yellow)
    case armed       // finger held still long enough, releasing will start (green)
    case memoizing   // finger released, timer running, no move yet
    case solving     // first move detected
    case result      // DNF — showing memo/solve split, waiting for the cube to be solved
}

@MainActor
final class SolveSessionViewModel: ObservableObject {
    @Published var phase: SolvePhase = .idle {
        didSet { applyScreenWakeHold() }
    }

    /// Name of this view model's keep-awake assertion, distinct from the training session's so
    /// the two compose instead of clobbering each other.
    private static let solveWakeHoldID = "solve"

    /// Whether the screen must stay lit regardless of cube activity.
    ///
    /// The app-wide wake is move-driven (see ContentView), which is the wrong mechanism for a
    /// live attempt: a BLD memo is minutes of holding the cube perfectly *still*, so a slow
    /// memoizer would watch the screen dim mid-solve. A running attempt therefore holds
    /// outright.
    ///
    /// Deliberately NOT `.result`: that screen is a DNF recovery the user turns the cube out
    /// of, so the move bump already covers it — and the cube going to sleep mid-recovery is the
    /// common case (`completeResultRecoveryOnAssertion` exists for exactly that), which under a
    /// hold would pin the display on until the user found their way out of the screen.
    private var holdsScreenAwake: Bool {
        switch phase {
        case .holding, .armed, .memoizing, .solving: return true
        case .idle, .result:                         return false
        }
    }

    private func applyScreenWakeHold() {
        if holdsScreenAwake {
            ScreenWakeManager.shared.hold(Self.solveWakeHoldID)
        } else {
            ScreenWakeManager.shared.release(Self.solveWakeHoldID)
        }
    }

    /// True while a solve is actively being timed. The tab bar is locked to the Solve tab in
    /// this state so a stray tab tap can't silently abandon a running solve — leaving is only
    /// allowed once the timer has stopped.
    var isTimerRunning: Bool {
        phase == .memoizing || phase == .solving
    }

    /// True whenever a solve attempt is underway — from the initial touch-down hold, through
    /// memo/exec, and while a DNF/+2 result is waiting for the cube to be physically resolved.
    /// The tab bar is locked to the Solve tab for this whole span (see ContentView) so leaving
    /// mid-attempt (which would silently abandon it) isn't possible; only `.idle` unlocks.
    var isSolveInProgress: Bool {
        phase != .idle
    }

    @Published var solveType: SolveType = .normal
    @Published var scrambleDisplay: [String] = []

    /// The user's BLD solve order (Settings tab). Read live so changing it flips the parity
    /// label the next time the Solve tab renders, without restarting anything.
    var solveOrder: SolveOrder { AppSettings.shared.solveOrder }

    /// Whether to show the "Parity" label under the current scramble. Parity lands in the
    /// piece type executed FIRST for the given solve order (CEEC → edges, ECCE → corners),
    /// so the label only appears on that piece type's dedicated scramble.
    var showsParityLabel: Bool {
        guard !isGeneratingScramble,
              SolveScrambleGenerator.hasParity(scrambleMoves: scrambleDisplay) else { return false }
        switch solveOrder {
        case .ceec: return solveType == .edgesOnly
        case .ecce: return solveType == .cornersOnly
        }
    }

    @Published var elapsed: TimeInterval = 0

    /// Live scramble-progress highlighting, recomputed from scratch on every physical move —
    /// see `recomputeScrambleProgress()`. Pure prefix comparison, so "fixing" a wrong move by
    /// turning it back also auto-clears `correctionText` with no special-case recovery logic.
    @Published private(set) var tokenStates: [ScrambleTokenState] = []
    @Published private(set) var correctionText: String?

    @Published var lastMemoTime: Double = 0
    @Published var lastSolveTime: Double = 0
    @Published var lastTotalTime: Double = 0
    @Published var lastWasSuccess: Bool = true
    @Published var lastWasOffByOneFace: Bool = false

    /// DNF-screen hint when the residual state's cycle signature matches "correct solve with
    /// one extra ≤2-move sequence inserted somewhere" (see `SolveMistakeDetector`). Nil when
    /// the DNF doesn't look like that kind of mistake.
    @Published var dnfMistakeHint: String? = nil
    /// Raw solve-stream indices of the executed moves the mistake localizer blames for the
    /// last DNF (`SolveMistakeLocalizer`) — SolveAnalysisView renders them in yellow via each
    /// row's `rawIndices`. Lifecycle follows `lastAnalysis` (both describe the last finished
    /// solve), NOT `dnfMistakeHint` (cleared on `nextScramble()`, but the analysis page keeps
    /// showing the DNF'd solve after advancing): reset at every `stopTimer()`, refilled only
    /// on a localizable DNF.
    @Published var dnfMistakeHighlightIndices: Set<Int> = []
    @Published var lastAnalysis: [AnalyzedAlg] = []
    /// Raw per-move timestamps (seconds from timer start) of the solve behind `lastAnalysis` —
    /// the analysis page's execution graph plots these as the staircase x-values.
    @Published var lastAnalysisMoveTimes: [Double] = []
    /// The scramble of the solve behind `lastAnalysis` — shown atop the analysis page. Captured
    /// with the analysis (not read from `lastScrambleText`, which `nextScramble()` has already
    /// overwritten with the next scramble by the time the async analysis lands).
    @Published var lastAnalysisScramble: String = ""
    /// Storage id of the solve behind `lastAnalysis` — the analysis page persists the user's
    /// "which alg did I do here" picks onto that entry (`SolveTimesStorage.setAlgPick`).
    @Published private(set) var lastAnalysisEntryID: UUID?
    /// Storage id of the solve recorded by the last `stopTimer` — lets the last-solve edit
    /// buttons tell "the newest stored solve" apart from "the solve the analysis page shows"
    /// (they differ after a relaunch, or once that solve has been deleted).
    private var lastRecordedEntryID: UUID?

    /// Set as soon as the first move is detected, so the memo split can be shown immediately
    /// instead of only after the full solve is stopped.
    @Published var liveMemoTime: Double?

    /// The absolute cube state the displayed scramble should produce. Exposed so the view can
    /// compare it against `bluetooth.currentCubeState` to show a "scrambled correctly" indicator.
    private(set) var targetState: CubeState = .solved

    private let bluetooth: BluetoothManager
    private let storage: SolveTimesStorage
    private var cancellables = Set<AnyCancellable>()
    private var timerCancellable: AnyCancellable?
    private var dnfWatchCancellable: AnyCancellable?

    var isSolveTabVisible = false

    private var startTime: Date?
    private var firstMoveTime: Date?
    private var lastScrambleText: String = ""
    private var solveMoves: [String] = []
    private var solveTimes: [Double] = []

    // MARK: - Live scramble progress

    /// The moves the user has physically performed since this scramble was loaded, kept in minimal
    /// canonical form at all times by `ScrambleProgressEvaluator.reduced` (same-face turns combined
    /// across commuting moves, full cancellations dropped — so it may contain "2" tokens). Storing
    /// the raw stream instead would let mistake/correction detours pile up as residue that nets to
    /// the right state but wedges the matcher (see the `registerScrambleMove` note).
    private var registeredQuarterMoves: [String] = []
    /// The view model's own ledger of the physical cube, anchored at the last moment the cube was
    /// known (or asserted) to be solved — advanced on EVERY move event, in every phase, on every
    /// tab. Unlike `bluetooth.currentCubeState` it is immune to the `resetCubeState()` calls other
    /// tabs make (training re-anchors per pair), so it stays meaningful across tab trips: identity
    /// here means the physical cube really is back to solved, even after a Train-mode detour.
    private var physicalState: CubeState = .solved
    /// Set when moves arrive while the Solve tab is hidden — the registered-move ledger is then
    /// stale and must be reconciled on tab re-entry (`handleTabDidAppear()`).
    private var cubeMovedWhileAway = false
    /// True when the cube must be physically solved before the current scramble can be started —
    /// raised on tab re-entry (or solve-type switch) with an unsolved cube. While set, moves are
    /// not registered against the scramble; the progress sink just waits for `physicalState` to
    /// reach solved, then re-anchors everything.
    @Published private(set) var needsSolvedCube = false
    /// Dedicated subscription for progress tracking — kept separate from `cancellables`/
    /// `timerCancellable` because those are torn down by `stopTimer()`, but progress tracking
    /// must keep running across the whole idle (scrambling) phase. Subscribed once in `init`
    /// for the lifetime of the view model — see `subscribeScrambleProgressTracking()` for why
    /// it must never be re-subscribed.
    private var scrambleProgressCancellable: AnyCancellable?
    private var statCacheInvalidationCancellable: AnyCancellable?
    /// Cube-driven shortcuts on the idle scramble screen — see `MoveShortcutDetector`. Both
    /// patterns are net-identity, so the turns that trigger them still register against the
    /// scramble normally and cancel out; nothing has to be un-done afterwards.
    private var shortcuts = MoveShortcutDetector()
    /// Raised by the remove-last-solve gesture. The view answers it with the same confirmation
    /// the trash button shows and clears the flag — a four-turn gesture is deliberate enough to
    /// mean it, but not so unambiguous that it should delete a recorded solve unprompted.
    @Published var deleteLastSolveRequest = false

    /// Lifetime subscription to ConnectView's "Reset Cube" (a user assertion the physical cube
    /// is solved) — re-anchors `physicalState`, which deliberately ignores plain resets.
    private var solvedAssertionCancellable: AnyCancellable?

    /// True while no scramble is loaded because one is being generated in the background —
    /// only happens when the (disk-persisted) pool is dry: the very first launch, or switching
    /// type faster than the background generator refills. The view shows a spinner and the
    /// timer can't be armed (`isScrambledCorrectly` is gated on this).
    @Published private(set) var isGeneratingScramble = false
    /// Invalidates in-flight background generations when a newer scramble was already loaded.
    private var scrambleRequestID = 0

    /// Background-prefetched scrambles per type — every scramble is generated from `.solved`
    /// (DNF-adjusted "from current state" scrambles were removed: after a DNF you now have to
    /// physically resolve the cube before continuing, so every scramble's origin is always solved
    /// and can be computed ahead of time without knowing anything about the live cube state).
    /// Persisted across launches (as move lists in UserDefaults; targets are rebuilt by replaying
    /// the moves) so the app opens with scrambles ready instead of waiting for the solver's
    /// one-time table build + a synchronous first search.
    private let poolTargetSize = 2
    private var scramblePool: [SolveType: [(target: CubeState, moves: [String])]] = [:]
    private static let poolDefaultsKey = "solveScramblePool"

    init(bluetooth: BluetoothManager, storage: SolveTimesStorage = .shared) {
        self.bluetooth = bluetooth
        self.storage = storage
        // Tier-color percentile thresholds, restored from the last drag of the density
        // chart's divider lines (defaults: 50% / 80%).
        let defaults = UserDefaults.standard
        let storedMiddle = defaults.object(forKey: Self.tierMiddleKey) as? Double ?? 0.5
        let storedTop = defaults.object(forKey: Self.tierTopKey) as? Double ?? 0.8
        let middle = min(max(storedMiddle, 0.05), 0.93)
        self.tierMiddlePercentile = middle
        self.tierTopPercentile = min(max(storedTop, middle + 0.05), 0.98)
        // The scramble below assumes the cube starts solved — the tracked baseline must agree,
        // or any residual moves from before this view model existed would silently corrupt
        // every comparison against `targetState` (see SolveView's green-check and stopTimer()'s
        // success check).
        bluetooth.resetCubeState()
        subscribeScrambleProgressTracking()
        solvedAssertionCancellable = bluetooth.cubeSolvedAssertionPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                guard let self else { return }
                switch self.phase {
                case .idle:   self.completeSolvedCubeRecovery()
                case .result: self.completeResultRecoveryOnAssertion()
                default:      break   // mid-attempt: a reset can't mean "solved"
                }
            }
        // Deliberately not receive(on:)'d: objectWillChange fires synchronously before the
        // mutation, so the caches are already empty when the post-mutation render recomputes
        // them. An async hop could deliver the invalidation after that render, leaving a
        // stale table on screen until the next unrelated update.
        statCacheInvalidationCancellable = storage.objectWillChange
            .sink { [weak self] in self?.invalidateStatCaches() }
        scramblePool = Self.loadPersistedPool()
        requestScramble(for: solveType)
        for type in SolveType.allCases {
            refillPool(for: type)
        }
        rebuildDerivedMetrics()
    }

    func handleScreenWake() {
        guard isSolveTabVisible else { return }
        ScreenWakeManager.shared.bump()
    }

    /// Subscribed exactly once (from `init`) and never torn down — deliberately NOT restarted on
    /// tab appear/disappear, for two reasons:
    /// - Physical moves happen regardless of which tab is visible; dropping them while the Solve
    ///   tab is hidden desynced the progress display from the real cube on return.
    /// - `watchForCubeSolvedAfterDNF()` relies on receiving every move event *after* this sink
    ///   (Combine delivers in subscription order). Re-subscribing this tracker while a DNF watch
    ///   was live — e.g. flipping to the Connect tab and back mid-recovery — put it *behind* the
    ///   watcher, so the final fixing move advanced the phase to `.idle` first and was then
    ///   registered against the freshly loaded scramble as a bogus "Fix: <inverse of that move>".
    private func subscribeScrambleProgressTracking() {
        scrambleProgressCancellable = bluetooth.movePublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] event in
                guard let self else { return }
                // The physical ledger tracks every move unconditionally — it must stay true to
                // the real cube across phases and tab switches (see its declaration).
                self.physicalState.applyMoveString(event.moveString)
                // A cube turn while the timer is held/armed invalidates the hold: the
                // scramble is no longer on the cube, so starting would time a solve that
                // (partly) already happened. This also self-heals the stray-multi-touch
                // case where the hold gesture dies without an onEnded and the phase would
                // otherwise sit in .armed while the user solves the cube.
                if self.phase == .holding || self.phase == .armed {
                    self.phase = .idle
                }
                guard self.phase == .idle else { return }
                // Deliberately does NOT consume the event: both gestures are four quarter
                // turns of one face, so letting them register against the scramble as usual is
                // what makes them cancel out. Swallowing the last turn instead would strand
                // the first three as a bogus "Fix: U'" on a cube nobody actually turned.
                if self.isSolveTabVisible { self.handleShortcutGesture(event) }
                if self.needsSolvedCube {
                    if self.physicalState.isSolved { self.completeSolvedCubeRecovery() }
                    return
                }
                guard self.isSolveTabVisible else {
                    // Moves on other tabs never count toward the scramble; flag them so
                    // handleTabDidAppear() reconciles the stale registered-move ledger.
                    self.cubeMovedWhileAway = true
                    return
                }
                if self.physicalState.isSolved {
                    // Back at the scramble's starting point: whatever detour got here nets to
                    // nothing, so drop it wholesale instead of registering. Sequences like
                    // 6×(R U R' U') don't reduce syntactically — without this they'd linger as
                    // a bogus "Fix:" on a literally solved cube.
                    if !self.registeredQuarterMoves.isEmpty {
                        self.registeredQuarterMoves = []
                        self.recomputeScrambleProgress()
                    }
                    return
                }
                self.registerScrambleMove(event.moveString)
            }
    }

    /// Cube gestures for the last recorded solve, so a mis-timed or wrongly-judged attempt can
    /// be fixed without putting the cube down: `U4` flips its DNF flag (reversible — the same
    /// gesture flips it back), `U'4` asks to remove it.
    private func handleShortcutGesture(_ event: CubeMoveEvent) {
        shortcuts.register(event.moveString, at: event.timestamp)
        guard hasLastSolve else { return }
        if shortcuts.consume(MoveShortcut.uQuad) {
            setLastSolveDNF(!lastSolveIsDNF)
        } else if shortcuts.consume(MoveShortcut.uPrimeQuad) {
            deleteLastSolveRequest = true
        }
    }

    /// The cube (per the physical ledger) is solved again after a `needsSolvedCube` warning —
    /// re-anchor everything on it and present the current scramble afresh.
    private func completeSolvedCubeRecovery() {
        needsSolvedCube = false
        cubeMovedWhileAway = false
        physicalState = .solved
        bluetooth.resetCubeState()
        registeredQuarterMoves = []
        recomputeScrambleProgress()
    }

    /// ConnectView's "Reset Cube" while a DNF (or +2) result is waiting for the cube to be
    /// physically resolved. The watcher that normally clears that screen listens for *moves*,
    /// so it can only ever see a cube solved in front of it — after a disconnect (the cube
    /// sleeping mid-recovery is the common case) the moves that resolved the cube reached
    /// nobody, and the result screen sat on "Solve the cube to continue" forever, with no way
    /// out but "I've solved my cube", which only works if the user notices it.
    ///
    /// The assertion says exactly what the watcher is waiting for, so honour it: re-anchor the
    /// ledger and move on to the next scramble. The recorded solve is left alone — it was and
    /// stays a DNF.
    private func completeResultRecoveryOnAssertion() {
        dnfWatchCancellable?.cancel()
        physicalState = .solved
        nextScramble()
    }

    /// Escape hatch for a desynced ledger (missed BLE packets, wrong anchor): the user asserts
    /// the physical cube is solved, mirroring the DNF screen's "I've solved my cube".
    func markCubeAsSolved() {
        guard needsSolvedCube else { return }
        completeSolvedCubeRecovery()
    }

    // MARK: - Tab visibility

    func handleTabDidAppear() {
        isSolveTabVisible = true
        guard phase == .idle else { return }
        // Other tabs may have re-anchored the live tracked state (training resets per pair, even
        // with zero moves done) — restore it from the ledger so `isScrambledCorrectly` and the
        // end-of-solve solved check keep meaning "relative to the scramble's solved baseline".
        bluetooth.restoreCubeState(physicalState)
        guard cubeMovedWhileAway, !needsSolvedCube else { return }
        cubeMovedWhileAway = false
        guard !isGeneratingScramble else {
            if !physicalState.isSolved { needsSolvedCube = true }
            return
        }
        if physicalState == targetState {
            // Off-tab moves happened to leave the cube correctly scrambled — accept the scramble
            // as fully executed (the token display can't replay the real path, so show it done).
            registeredQuarterMoves = ScrambleProgressEvaluator.reduced(scrambleDisplay)
            recomputeScrambleProgress()
        } else if physicalState.isSolved {
            // Net effect of the detour was nothing — fresh start, no "Fix:".
            registeredQuarterMoves = []
            recomputeScrambleProgress()
        } else {
            needsSolvedCube = true
            registeredQuarterMoves = []
            recomputeScrambleProgress()
        }
    }

    func handleTabDidDisappear() {
        isSolveTabVisible = false
    }

    private func registerScrambleMove(_ move: String) {
        // Keep the whole array minimal, not just adjacent-inverse-cancelled: combine same-face
        // turns across commuting (same-axis) moves and drop full cancellations. This is what stops
        // mistake/correction detours (over-turns, a wrong move undone several turns later, etc.)
        // from accumulating as residue that only *nets* to the right state but desyncs the matcher.
        #if DEBUG
        let before = registeredQuarterMoves
        #endif
        registeredQuarterMoves = ScrambleProgressEvaluator.reduced(registeredQuarterMoves + [move])
        #if DEBUG
        DebugLog.log("[ScrambleProgress] recv \(move): [\(before.joined(separator: " "))] → [\(registeredQuarterMoves.joined(separator: " "))]")
        #endif
        recomputeScrambleProgress()
    }

    // MARK: - Scramble generation / prefetch pool

    func setSolveType(_ type: SolveType) {
        solveType = type
        pbCells = []   // PBs are per solve type — don't replay an old type's animation
        invalidateStatCaches()   // the sample series are per solve type
        if physicalState.isSolved {
            needsSolvedCube = false
            bluetooth.resetCubeState()
        } else {
            // Switching type with the cube still scrambled (e.g. mid-scramble, or right after
            // scrambling): don't silently redefine "solved" to the current mess — require a
            // physically solved cube before the new scramble can be started.
            needsSolvedCube = true
        }
        requestScramble(for: type)
    }

    private func loadScramble(_ pair: (target: CubeState, moves: [String])) {
        isGeneratingScramble = false
        shortcuts.reset()
        targetState = pair.target
        scrambleDisplay = pair.moves
        lastScrambleText = pair.moves.joined(separator: " ")
        phase = .idle

        registeredQuarterMoves = []
        recomputeScrambleProgress()
    }

    /// Delegates to the pure, testable `ScrambleProgressEvaluator` and republishes its result.
    private func recomputeScrambleProgress() {
        // Brute-force invariant, last line of defense for the whole "bogus Fix:" bug family:
        // a cube that is solved (per the physical ledger) can never owe a correction — whatever
        // detour is registered nets to nothing, so drop it before evaluating. Every path that
        // can put a "Fix:" on screen funnels through here.
        if physicalState.isSolved && !registeredQuarterMoves.isEmpty {
            registeredQuarterMoves = []
        }
        let progress = ScrambleProgressEvaluator.evaluate(
            scrambleMoves: scrambleDisplay,
            cubeMoves: registeredQuarterMoves
        )
        tokenStates = progress.tokenStates
        correctionText = progress.correctionMoves.isEmpty ? nil : progress.correctionMoves.joined(separator: " ")

        #if DEBUG
        // Everything the live scramble matcher looked at, so a misbehaving highlight/fix can be
        // reproduced offline by pasting `scramble` + `cubeMoves` straight into a unit test.
        func short(_ s: ScrambleTokenState) -> String {
            switch s {
            case .matched: return "green"
            case .partial: return "yellow"
            case .pending: return "white"
            }
        }
        let tokens = zip(scrambleDisplay, progress.tokenStates)
            .map { "\($0.0)=\(short($0.1))" }
            .joined(separator: " ")
        DebugLog.log("""
        [ScrambleProgress] ─────────────────────────────
          phase    : \(phase)
          scramble : \(scrambleDisplay.joined(separator: " "))
          cubeMoves: [\(registeredQuarterMoves.joined(separator: " "))]  (count \(registeredQuarterMoves.count))
          status   : \(progress.status)
          tokens   : \(tokens)
          matched  : \(progress.matchedTokens.joined(separator: " "))
          fix      : \(progress.correctionMoves.isEmpty ? "—" : progress.correctionMoves.joined(separator: " "))
        """)
        #endif
    }

    /// Loads the next scramble: instantly from the prefetch pool when one's available, otherwise
    /// (pool dry — first-ever launch, or solving/switching faster than the background generator)
    /// flips into a "generating" placeholder state and loads the scramble when the background
    /// search delivers it. Never runs the solver on the main thread.
    private func requestScramble(for type: SolveType) {
        scrambleRequestID += 1
        if var pool = scramblePool[type], !pool.isEmpty {
            let next = pool.removeFirst()
            scramblePool[type] = pool
            persistPool()
            refillPool(for: type)
            loadScramble(next)
            return
        }

        isGeneratingScramble = true
        scrambleDisplay = []
        phase = .idle
        registeredQuarterMoves = []
        recomputeScrambleProgress()
        refillPool(for: type)

        let requestID = scrambleRequestID
        Task.detached(priority: .userInitiated) { [weak self] in
            CubeSolver.warmUp()
            let target = SolveScrambleGenerator.randomTargetState(for: type)
            let moves = SolveScrambleGenerator.scrambleMoves(to: target)
            await MainActor.run {
                guard let self, self.scrambleRequestID == requestID else { return }
                self.loadScramble((target: target, moves: moves))
            }
        }
    }

    /// Types still owed refill scrambles, processed strictly one at a time (see below).
    private var refillQueue: [SolveType] = []
    /// The type whose scramble is being generated right now, if any.
    private var refillInFlight: SolveType?

    /// Tops the pool for `type` back up to `poolTargetSize`, one scramble at a time, generated
    /// off the main thread so the two-phase search never competes with the UI/timer.
    ///
    /// All types share ONE serial chain deliberately: at launch the refills all block on
    /// `CubeSolver`'s one-time table build, and running them as parallel detached tasks pinned
    /// several threads of Swift's small cooperative pool at once — starving any other detached
    /// work (e.g. the solve-analysis/stats tasks) queued behind them until the whole solver
    /// backlog drained. Serialized, background solver work occupies at most one pool thread.
    private func refillPool(for type: SolveType) {
        let pending = refillQueue.filter { $0 == type }.count + (refillInFlight == type ? 1 : 0)
        guard (scramblePool[type]?.count ?? 0) + pending < poolTargetSize else { return }
        refillQueue.append(type)
        processRefillQueue()
    }

    private func processRefillQueue() {
        guard refillInFlight == nil, !refillQueue.isEmpty else { return }
        let type = refillQueue.removeFirst()
        refillInFlight = type
        Task.detached(priority: .utility) { [weak self] in
            let target = SolveScrambleGenerator.randomTargetState(for: type)
            let moves = SolveScrambleGenerator.scrambleMoves(to: target)
            await MainActor.run {
                guard let self else { return }
                self.refillInFlight = nil
                self.scramblePool[type, default: []].append((target: target, moves: moves))
                self.persistPool()
                self.refillPool(for: type)   // re-enqueues while still under target
                self.processRefillQueue()
            }
        }
    }

    // MARK: - Pool persistence (so a fresh launch has scrambles before the solver warms up)

    /// Only the move lists are stored; each target state is rebuilt by replaying its moves
    /// (~20 `applyMoveString`s — trivial), which keeps `CubeState` out of the persisted format.
    private func persistPool() {
        let plain = Dictionary(uniqueKeysWithValues: scramblePool.map { type, list in
            (type.rawValue, list.map { $0.moves })
        })
        if let data = try? JSONEncoder().encode(plain) {
            UserDefaults.standard.set(data, forKey: Self.poolDefaultsKey)
        }
    }

    private static func loadPersistedPool() -> [SolveType: [(target: CubeState, moves: [String])]] {
        guard let data = UserDefaults.standard.data(forKey: poolDefaultsKey),
              let plain = try? JSONDecoder().decode([String: [[String]]].self, from: data)
        else { return [:] }
        var pool: [SolveType: [(target: CubeState, moves: [String])]] = [:]
        for (raw, moveLists) in plain {
            guard let type = SolveType(rawValue: raw) else { continue }
            pool[type] = moveLists.map { moves in
                var state = CubeState.solved
                for m in moves { state.applyMoveString(m) }
                return (target: state, moves: moves)
            }
        }
        return pool
    }

    /// Requests a fresh scramble (from solved) — used after a successful solve, and after a DNF
    /// once the cube has actually been physically resolved.
    func nextScramble() {
        // Deliberately does NOT assign `physicalState = .solved`. The ledger is event-derived,
        // and move events arrive one main-queue hop after the live state is mutated at
        // packet-decode time — so a caller acting on the live state (stopTimer's success check)
        // can run while the final move's event is still queued. Assigning .solved here and then
        // applying that queued event double-counted the move, leaving the ledger one move off
        // solved forever — the straggler registered against the fresh scramble as a bogus
        // "Fix: <inverse of the final move>" on a physically solved cube. Every path into here
        // has the cube solved per the events (DNF watcher — the tracker has already advanced
        // the ledger to solved) or per the live state (success — the ledger catches up on its
        // own as the queue drains); explicit user assertions re-anchor the ledger themselves
        // (markLastSolveAsSolved, completeSolvedCubeRecovery).
        needsSolvedCube = false
        cubeMovedWhileAway = false
        dnfMistakeHint = nil
        bluetooth.resetCubeState()
        requestScramble(for: solveType)
    }

    // MARK: - Timer control

    /// True once the cube's actually-tracked state matches the scramble's target — the timer
    /// can only be armed once this holds, so you can't accidentally start solving an
    /// unscrambled (or only partially scrambled) cube. Gated off entirely while a scramble is
    /// still being generated (`targetState` is stale then, and often trivially "solved").
    var isScrambledCorrectly: Bool {
        !isGeneratingScramble && !needsSolvedCube && bluetooth.currentCubeState == targetState
    }

    /// Finger touched down on a correctly-scrambled cube: show the timer immediately (yellow,
    /// not ready). The view promotes this to `.armed` via `armTimer()` only after the finger
    /// has stayed still long enough.
    func beginHold() {
        guard phase == .idle, isScrambledCorrectly else { return }
        elapsed = 0
        phase = .holding
    }

    func armTimer() {
        guard phase == .holding else { return }
        phase = .armed
    }

    /// Aborts a touch that didn't start the timer — either a release while still yellow, or a
    /// press that turned into a swipe/drag.
    func disarmIfNeeded() {
        guard phase == .holding || phase == .armed else { return }
        phase = .idle
    }

    func releaseTimer() {
        guard phase == .armed else { return }
        // Safety net for the same stray-multi-touch family: never start the timer unless
        // the cube still sits on the scramble. If moves happened since arming, the attempt
        // is void — disarm instead of recording a bogus near-zero solve.
        guard isScrambledCorrectly else { phase = .idle; return }
        // Do NOT reset the cube's tracked state here — it must stay anchored to the same
        // solved-at-scramble-time baseline established when the scramble was generated, so that
        // "solved" at the end of this attempt means the literal physical cube is solved (not
        // just "no moves since an arbitrary reset"). Resetting here was the bug: it silently
        // redefined "solved" to be whatever scrambled state the cube was already in.
        startTime = Date()
        firstMoveTime = nil
        liveMemoTime = nil
        solveMoves = []
        solveTimes = []
        phase = .memoizing
        elapsed = 0
        subscribeToMoves()
        startTicking()
    }

    func stopTimer() {
        guard phase == .solving || phase == .memoizing else { return }
        cancellables.removeAll()
        timerCancellable?.cancel()

        let now = Date()
        let start = startTime ?? now
        let firstMove = firstMoveTime ?? now
        let total = now.timeIntervalSince(start)
        let memo = firstMove.timeIntervalSince(start)
        let exec = now.timeIntervalSince(firstMove)
        let finalState = bluetooth.currentCubeState
        let success = finalState.isSolved
        let offByOneFace = !success && finalState.isOffByOneFaceTurn

        lastMemoTime = memo
        lastSolveTime = exec
        // WCA +2 convention: the 2s penalty is added to the recorded total for an off-by-one-face finish.
        lastTotalTime = offByOneFace ? total + 2 : total
        // An off-by-one-face finish still counts as "solved" for the purposes of this trainer
        // (it's a +2, not a DNF) — only a state that can't be fixed by a single face turn is DNF.
        lastWasSuccess = success || offByOneFace
        lastWasOffByOneFace = offByOneFace
        // Follows lastAnalysis' lifecycle: a fresh solve invalidates the previous solve's
        // highlights immediately (the DNF branch below refills it when localization succeeds).
        dnfMistakeHighlightIndices = []

        let movesToAnalyze = solveMoves
        let timesToAnalyze = solveTimes

        // Splits rounded to 1 ms — JSONEncoder would otherwise write ~17 significant digits.
        func ms(_ x: Double) -> Double { (x * 1000).rounded() / 1000 }
        let entry = SolveEntry(
            scramble: lastScrambleText,
            memoTime: ms(memo),
            solveTime: ms(exec),
            totalTime: ms(lastTotalTime),
            dnf: !(success || offByOneFace),
            plusTwo: offByOneFace,
            date: now,
            movesCompact: SolveMoveCodec.encodeMoves(movesToAnalyze),
            moveDeltasMs: SolveMoveCodec.encodeDeltasMs(timesToAnalyze)
        )
        storage.record(type: solveType, entry: entry)
        lastRecordedEntryID = entry.id

        // Run analysis on recorded solve moves (off main thread to avoid blocking UI); the same
        // pass supplies the alg count for the new entry's derived metrics (stats table page 2).
        // For a genuine DNF the mistake localizer runs FIRST (it used to be an independent
        // task): when it blames specific executed moves as extra, the reconstruction is re-run
        // without them — the stream then parses like the successful solve it almost was — with
        // the blamed moves re-inserted into their row so the analysis page shows the recognized
        // algs with the extras in yellow (`SolveAnalyzer.analyzeExcludingExtras`, which falls
        // back to the plain analysis when removing them doesn't verify as solved).
        let isDNF = !lastWasSuccess
        Task.detached(priority: .utility) { [weak self] in
            let localization: SolveMistakeLocalizer.Localization? = isDNF
                ? SolveMistakeLocalizer.localize(moves: movesToAnalyze, residual: finalState)
                : nil
            if isDNF {
                #if DEBUG
                DebugLog.log("[MistakeLocalizer] \(localization?.summary ?? "no localization") "
                    + "(stream: \(movesToAnalyze.joined(separator: " ")))")
                #endif
                // Result-screen hint + highlights land immediately, before the (potentially
                // slower, deadline-capped) analysis pass below. The localizer additionally
                // pins down WHERE (and, unlike the detector's signature fallback, WHICH move)
                // — when it succeeds, its position-specific summary replaces the detector's
                // face-ambiguous hint.
                let hint: String?
                if let localization {
                    hint = "Possible mistake: \(localization.summary)."
                         + (localization.highlightIndices.isEmpty
                            ? "" : "\nShown in yellow on the analysis page.")
                } else {
                    hint = SolveMistakeDetector.hintText(for: finalState)
                }
                await MainActor.run {
                    guard let self else { return }
                    // Highlights outlive the result screen (the analysis page keeps showing
                    // this solve), but the hint is result-screen-only — same guard as before.
                    self.dnfMistakeHighlightIndices = localization?.highlightIndices ?? []
                    if self.phase == .result, let hint { self.dnfMistakeHint = hint }
                }
            }
            let corrected = localization.flatMap {
                SolveAnalyzer.analyzeExcludingExtras(moves: movesToAnalyze,
                                                     times: timesToAnalyze,
                                                     localization: $0,
                                                     scramble: entry.scramble)
            }
            let analysis = corrected?.algs
                ?? SolveAnalyzer.analyze(moves: movesToAnalyze, times: timesToAnalyze)
            // Auto-learn the user's algs from clean solves only: every recognized alg whose
            // executed key has exactly one published form is evidently an alg the user
            // performs for that case — main when the case has none, otherwise an alternative
            // (a DNF's rows may carry re-inserted mistake moves, so those never teach).
            if !isDNF { AlgDatabase.shared.registerAlgUsage(from: analysis) }
            // Computed for DNFs too (a DNF still has a full move stream + exec time) so the
            // "last" stats row can bracket the move-derived values — DNFs stay excluded from
            // the series/averages, which read `.dnf` before ever touching `derivedMetrics`.
            let metrics = SolveDerivedStats.compute(for: entry, algCount: analysis.count)
            // Cache the fresh solve's metrics so the next launch warm-starts it too (no
            // pruning here — the rebuild's save takes care of deleted solves).
            if let metrics { DerivedMetricsCache.merge([entry.id.uuidString: metrics]) }
            await MainActor.run {
                guard let self else { return }
                self.lastAnalysis = analysis
                self.lastAnalysisMoveTimes = timesToAnalyze
                self.lastAnalysisScramble = entry.scramble
                self.lastAnalysisEntryID = entry.id
                if let metrics { self.derivedMetrics[entry.id] = metrics }
                // The corrected analysis pins the slip to ONE verified window — refine the
                // highlights from the localizer's union (which spans all commuting-alternative
                // readings) to exactly the moves treated as extra and re-inserted.
                if let corrected { self.dnfMistakeHighlightIndices = corrected.extraIndices }
            }
        }

        updatePBCells()

        if success {
            // No result screen on success: the splits + session stats are shown inline above
            // the next scramble, and the next scramble is generated immediately (instant, since
            // it comes off the prefetch pool) so there's nothing to tap through.
            nextScramble()
        } else {
            // +2 or DNF: show the result, then wait until the cube is physically solved before
            // letting the user continue. For +2 the user must execute that one remaining face
            // turn; for DNF they must fully resolve the cube.
            phase = .result
            if !lastWasSuccess {
                #if DEBUG
                DebugLog.log("[MistakeDetector] DNF residual\n" + SolveMistakeDetector.debugCycles(finalState))
                #endif
                // Genuine DNF: the merged analysis task above already ran the mistake
                // localizer first and posts the hint + yellow highlight indices.
            }
            watchForCubeSolvedAfterDNF()
        }
    }

    // MARK: - Editing the most recent solve

    /// The newest recorded solve of the current type — what the idle page's trash / DNF buttons
    /// act on. Not necessarily one recorded in this session (it survives relaunches).
    private var lastEntry: SolveEntry? { storage.entries(for: solveType).last }

    var hasLastSolve: Bool { phase == .idle && lastEntry != nil }

    var lastSolveIsDNF: Bool { lastEntry?.dnf == true }

    /// The last solve's result as shown next to the edit buttons: "total/memo", or
    /// "DNF(total/memo)" — the same split convention as the reconstruction's title.
    var lastSolveLabel: String? {
        guard let e = lastEntry else { return nil }
        let split = String(format: "%.2f/%.2f", e.totalTime, e.memoTime)
        return e.dnf ? "DNF(\(split))" : split
    }

    /// Short description of the solve the edit buttons would act on, for the confirmations.
    var lastSolveSummary: String? {
        guard let label = lastSolveLabel else { return nil }
        return "the last solve (\(label))"
    }

    /// Removes the newest recorded solve of the current type — for a mis-triggered timer or a
    /// solve the user doesn't want counted at all.
    func deleteLastSolve() {
        guard phase == .idle, let entry = lastEntry else { return }
        storage.delete(type: solveType, id: entry.id)
        derivedMetrics[entry.id] = nil
        // The analysis page is still showing this solve — drop it along with the entry.
        if lastRecordedEntryID == entry.id {
            lastRecordedEntryID = nil
            lastAnalysis = []
            lastAnalysisMoveTimes = []
            lastAnalysisScramble = ""
            lastAnalysisEntryID = nil
            dnfMistakeHighlightIndices = []
            dnfMistakeHint = nil
        }
    }

    /// Retroactively flips the newest recorded solve's DNF flag — either way. Marking a DNF
    /// covers a solve the user knows was wrong despite the cube reading solved; clearing one
    /// covers a wrongly auto-detected DNF the user has since confirmed. Scramble/times/moves are
    /// kept in both directions, so the reconstruction still works.
    func setLastSolveDNF(_ dnf: Bool) {
        guard phase == .idle, let entry = lastEntry, entry.dnf != dnf else { return }
        storage.setDNF(type: solveType, id: entry.id, dnf: dnf)
        if lastRecordedEntryID == entry.id {
            lastWasSuccess = !dnf
            lastWasOffByOneFace = false
        }
    }

    /// "I've solved my cube": the user vouches the physical cube is solved even though the
    /// tracked state disagrees (e.g. a corner twisted back by hand, which no move event reports),
    /// so advance immediately instead of waiting for the solved-watch. The recorded solve stays
    /// a DNF — this ends the recovery, it does not overturn the result.
    /// Not available for +2 finishes (those are already marked success, just need the fixing move).
    ///
    /// Goes through `BluetoothManager.assertCubeSolved()` — the exact path ConnectView's
    /// "Reset Cube" takes — rather than re-anchoring only this view model: the claim is about
    /// the physical cube, so every listener must hear it (the Connect tab's net, and anything
    /// else keeping a ledger), not just the Solve tab. Its sink (`.result` →
    /// `completeResultRecoveryOnAssertion`) re-anchors the ledger and loads the next scramble;
    /// both are also done synchronously here so the screen changes on the tap itself rather
    /// than one main-queue hop later, after which the sink finds `.idle` and its
    /// `completeSolvedCubeRecovery()` is a no-op re-anchor of an already-solved cube.
    func markLastSolveAsSolved() {
        guard phase == .result, !lastWasSuccess else { return }
        dnfWatchCancellable?.cancel()
        lastWasSuccess = true
        bluetooth.assertCubeSolved()
        // Genuine user assertion: the tracked events say "not solved" but the user vouches the
        // physical cube is solved — the one case where the ledger must be re-anchored by fiat.
        physicalState = .solved
        nextScramble()
    }

    /// Watches `movePublisher` (not `$currentCubeState`) deliberately: both this and
    /// `scrambleProgressCancellable` subscribe to the same publisher, so Combine delivers to
    /// them in subscription order on every move — the progress tracker (subscribed in `init`,
    /// so guaranteed earlier; see `subscribeScrambleProgressTracking()`) always runs before
    /// this one, and since `phase` is still `.result` at that point it's a no-op. If this
    /// instead watched `$currentCubeState` (a separate publisher with its own independent
    /// `.receive(on:)` scheduling), the cube-solved callback could fire and call
    /// `nextScramble()` — flipping `phase` to `.idle` for the *new* scramble — before the
    /// matching `movePublisher` event for that same final move had been delivered, causing that
    /// last fixing move to be wrongly recorded against the new scramble (shown as a bogus
    /// "Fix: <inverse of that move>").
    ///
    /// The solved check runs against a local shadow state advanced one event at a time — NOT the
    /// live `bluetooth.currentCubeState`. The live state is mutated synchronously at packet-decode
    /// time, while events reach these sinks a main-queue hop later, so when the final fix is a
    /// double turn (one packet decoding into two quarter-turn events) the live state already looks
    /// solved while processing the *first* event. Advancing on that would load the next scramble
    /// with the second event still queued, and the progress tracker (now back in `.idle`) would
    /// record it against the fresh scramble — the same bogus "Fix:" bug by another route. The
    /// shadow state only reads solved once the event for the actual solving move is processed.
    private func watchForCubeSolvedAfterDNF() {
        dnfWatchCancellable?.cancel()
        // `currentCubeState` is decoded and mutated on the main queue, and PassthroughSubject
        // doesn't replay — so at subscription time the shadow's baseline and the set of events
        // this sink will see are exactly complementary, with no gap or double-count.
        var shadowState = bluetooth.currentCubeState
        dnfWatchCancellable = bluetooth.movePublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] event in
                guard let self, self.phase == .result else { return }
                shadowState.applyMoveString(event.moveString)
                if shadowState.isSolved {
                    self.dnfWatchCancellable?.cancel()
                    self.nextScramble()
                }
            }
    }

    // MARK: - Session stats (shown inline above the scramble, scoped to the current solve type)

    /// One row of the idle stats table: single time, mean of 3, trimmed average of 5/12
    /// (ao5/ao12 drop the best and worst solve — standard WCA convention; a single DNF counts
    /// as the dropped worst, 2+ DNFs make the whole average a DNF), or mean of 100.
    enum SolveStatKind: CaseIterable {
        case time, mo3, ao5, ao12, mo100

        var label: String {
            switch self {
            case .time:  return "last"
            case .mo3:   return "mo3"
            case .ao5:   return "ao5"
            case .ao12:  return "ao12"
            case .mo100: return "mo100"
            }
        }

        var windowSize: Int {
            switch self {
            case .time:  return 1
            case .mo3:   return 3
            case .ao5:   return 5
            case .ao12:  return 12
            case .mo100: return 100
            }
        }

        /// Trimmed averages drop best + worst; time, mo3 and mo100 don't.
        var isTrimmed: Bool { self == .ao5 || self == .ao12 }

        /// mo100's windows slide over the non-DNF solves only — a DNF doesn't consume a window
        /// slot, so every value is a mean of exactly 100 *successful* solves. Two reasons: the
        /// strict "any DNF ⇒ DNF" mean convention (time/mo3) would leave a 100-solve BLD window
        /// permanently DNF, and the earlier "average whatever non-DNFs land in a 100-attempt
        /// window" produced degenerate bests (a DNF-heavy stretch with a handful of fast
        /// successes read as an absurdly low "mean of 100").
        var ignoresDNFs: Bool { self == .mo100 }
    }

    /// Which value a stats-table cell shows. The three time fields come straight off the
    /// entry; the three move-derived fields come from `derivedMetrics`. Raw values persist
    /// the user's column order (`solveStatFieldOrder` in UserDefaults, see SolveView).
    enum SolveStatField: String, CaseIterable, Hashable {
        case memo, exec, total
        case tps, execPerAlg, fluency

        /// Column-header / density-chart display name.
        var title: String {
            switch self {
            case .memo:       return "Memo"
            case .exec:       return "Exec"
            case .total:      return "Total"
            case .tps:        return "TPS"
            case .execPerAlg: return "Exec/alg"
            case .fluency:    return "Fluency"
            }
        }

        var isMoveDerived: Bool {
            switch self {
            case .memo, .exec, .total: return false
            case .tps, .execPerAlg, .fluency: return true
            }
        }

        /// TPS and fluency rank inverted — bigger is better — flipping "best" and the tier
        /// percentile (exec-per-alg stays lower-is-better like the time fields).
        var higherIsBetter: Bool { self == .tps || self == .fluency }

        var timeKeyPath: KeyPath<SolveEntry, Double>? {
            switch self {
            case .memo:  return \.memoTime
            case .exec:  return \.solveTime
            case .total: return \.totalTime
            default:     return nil
            }
        }
    }

    /// Move-stream-derived metrics per entry id, backing the stats table's second page.
    /// Filled in the background at init — warm-started from `DerivedMetricsCache` (formula-
    /// version-stamped, so formula changes still retroactively recompute the whole history)
    /// with only cache misses actually computed; the fresh entry is appended after each
    /// recorded solve (`stopTimer`).
    @Published private(set) var derivedMetrics: [UUID: DerivedSolveMetrics] = [:] {
        didSet { invalidateStatCaches() }   // move-derived stat series changed
    }

    /// Computes `derivedMetrics` for every stored entry with raw data, off the main thread —
    /// `SolveAnalyzer` runs per entry (clean solves ~1 ms, wall-clock capped at 1.5 s each).
    ///
    /// The active solve type is processed newest-first and results are published in small
    /// batches (not once at the very end): the stats table's windows (last/mo3/ao5/ao12) only
    /// ever look at the most recent solves, so this lets the three move-derived columns fill in
    /// almost immediately. Publishing only at the end instead left them blank until the *whole*
    /// history finished analyzing — many seconds on a mistake-heavy history (each unparseable
    /// solve burns the full 1.5 s cap) — so they appeared to "show up only after the first
    /// solve" (that solve's metrics are published separately by `stopTimer`).
    /// Merged (not assigned) so a solve recorded while this runs isn't clobbered.
    private func rebuildDerivedMetrics() {
        // Active type's newest solves first, then everything else — same priority order the
        // visible table cares about. Includes DNFs (see stopTimer) so a last-solve DNF has its
        // bracketed move-derived values ready after relaunch, without polluting the
        // DNF-excluding series.
        let active = Array(storage.entries(for: solveType).reversed())
            .filter { SolveDerivedStats.hasRawData($0) }
        let rest = SolveType.allCases
            .filter { $0 != solveType }
            .flatMap { Array(storage.entries(for: $0).reversed()) }
            .filter { SolveDerivedStats.hasRawData($0) }
        guard !active.isEmpty || !rest.isEmpty else { return }
        Task.detached(priority: .utility) { [weak self] in
            // Warm start: everything already in the formula-version-stamped disk cache is
            // published in one shot — on a typical relaunch that's the entire history, and the
            // passes below have nothing left to do. A version bump (or first launch after this
            // cache existed) loads empty and everything recomputes as before.
            let cached = DerivedMetricsCache.load()
            var hits: [UUID: DerivedSolveMetrics] = [:]
            for entry in active + rest {
                if let m = cached[entry.id.uuidString] { hits[entry.id] = m }
            }
            if !hits.isEmpty {
                let flush = hits
                await MainActor.run { self?.derivedMetrics.merge(flush) { current, _ in current } }
            }
            let activeMisses = active.filter { cached[$0.id.uuidString] == nil }
            let restMisses = rest.filter { cached[$0.id.uuidString] == nil }
            guard !activeMisses.isEmpty || !restMisses.isEmpty else { return }

            // Pass 1 — effectively instant: TPS and fluency are pure arithmetic over the move
            // timestamps (no `SolveAnalyzer`), so compute them for every miss in one go and
            // publish immediately. Two of the three move-derived columns (plus their "best"
            // sub-columns and tier percentiles, which rank against the whole history) fill in
            // at once; exec-per-alg cells render "–" until pass 2 reaches them. Keep-current
            // merge so a full metrics entry published by `stopTimer` mid-pass isn't downgraded.
            // These partials are NOT cached (see `DerivedMetricsCache`).
            var cheap: [UUID: DerivedSolveMetrics] = [:]
            for entry in activeMisses + restMisses {
                cheap[entry.id] = SolveDerivedStats.computeCheap(for: entry)
            }
            let cheapFlush = cheap
            await MainActor.run { self?.derivedMetrics.merge(cheapFlush) { current, _ in current } }

            // Pass 2 — the expensive part: exec-per-alg needs the full reconstruction, up to
            // `SolveAnalyzer`'s 1.5 s wall-clock cap per mistake-heavy/DNF solve, so this is
            // where a long history takes many seconds. Batched, active type first with a small
            // flush so the visible window completes earliest; overwriting merge because these
            // complete metrics must replace pass 1's execPerAlg-less placeholders.
            var computed: [String: DerivedSolveMetrics] = [:]
            func process(_ slice: [SolveEntry], flushEvery: Int) async {
                var batch: [UUID: DerivedSolveMetrics] = [:]
                // Complete metrics not yet written to disk — persisted at every UI flush, so an
                // app kill mid-rebuild (e.g. after a formulaVersion bump over a long history)
                // loses at most one batch instead of restarting the whole recompute next launch.
                var diskBatch: [String: DerivedSolveMetrics] = [:]
                for entry in slice {
                    let metrics = SolveDerivedStats.compute(for: entry)
                    batch[entry.id] = metrics
                    if let metrics {
                        computed[entry.id.uuidString] = metrics
                        diskBatch[entry.id.uuidString] = metrics
                    }
                    if batch.count >= flushEvery {
                        let flush = batch
                        batch.removeAll(keepingCapacity: true)
                        if !diskBatch.isEmpty {
                            DerivedMetricsCache.merge(diskBatch)
                            diskBatch.removeAll(keepingCapacity: true)
                        }
                        await MainActor.run { self?.derivedMetrics.merge(flush) { _, new in new } }
                    }
                }
                if !diskBatch.isEmpty { DerivedMetricsCache.merge(diskBatch) }
                if !batch.isEmpty {
                    let flush = batch
                    await MainActor.run { self?.derivedMetrics.merge(flush) { _, new in new } }
                }
            }
            await process(activeMisses, flushEvery: 4)
            await process(restMisses, flushEvery: 12)
            if !computed.isEmpty {
                // Everything is already on disk from the incremental merges — this final pass
                // only prunes rows for deleted solves (needs the full id set, so it can't happen
                // per batch).
                let validIDs = Set((active + rest).map(\.id.uuidString))
                DerivedMetricsCache.merge(computed, pruningTo: validIDs)
            }
        }
    }

    /// Times and TPS with 2 decimals; fluency (stored 0–1) shown on a 0–100 scale.
    private func formattedValue(_ v: Double, field: SolveStatField) -> String {
        switch field {
        case .fluency: return String(format: "%.1f", v * 100)
        default:       return String(format: "%.2f", v)
        }
    }

    /// One entry's contribution to a stat series. `.missing` = the entry should have a value
    /// but it isn't computed yet (metrics rebuild still running) — windows touching it show "–"
    /// rather than misreading it as a DNF.
    ///
    /// Internal, not private, because `SolveTimesTable` windows the same samples under the same
    /// DNF conventions — a second copy of those conventions is exactly how the times table and
    /// this table would come to disagree about the same ao5.
    enum StatSample {
        case value(Double)
        /// A DNF attempt, carrying the value it would have had (nil when uncomputable) —
        /// averages/windows ignore it, but the progression chart plots it in red.
        case dnf(Double?)
        case missing
    }

    enum WindowResult {
        case value(Double)
        case dnf
        case unavailable
    }

    // MARK: - Stat memoization
    //
    // `statDisplay` runs 30× (5 kinds × 6 fields) per render of the idle stats table, and the
    // table re-renders on every BLE packet — SolveContentView observes BluetoothManager, and
    // TabView keeps it alive even while another tab is frontmost, so training moves hit it too.
    // The sample series and the all-windows scan (O(N·100) for mo100) only actually change when
    // a solve is recorded/deleted, derived metrics arrive, or the solve type switches — so both
    // are memoized here and rebuilt lazily after `invalidateStatCaches()`.
    private var statSamplesCache: [SolveStatField: [StatSample]] = [:]
    private var statWindowsCache: [PBKey: [Double]] = [:]

    private func invalidateStatCaches() {
        statSamplesCache = [:]
        statWindowsCache = [:]
    }

    /// Memoized front of `computeStatSamples` — see the cache note above.
    private func statSamples(for field: SolveStatField) -> [StatSample] {
        if let cached = statSamplesCache[field] { return cached }
        let samples = computeStatSamples(for: field)
        statSamplesCache[field] = samples
        return samples
    }

    /// The series a given stat kind actually windows over: for `ignoresDNFs` kinds (mo100) the
    /// DNFs are dropped entirely — they don't consume window slots (see `ignoresDNFs`).
    private func kindSamples(for field: SolveStatField, kind: SolveStatKind) -> [StatSample] {
        let samples = statSamples(for: field)
        guard kind.ignoresDNFs else { return samples }
        return samples.filter { if case .dnf = $0 { return false } else { return true } }
    }

    /// Chronological series of `field` for the current solve type. For move-derived fields,
    /// entries recorded before raw capture existed can never have a value and are dropped from
    /// the series entirely (windows then span the solves that do have raw data).
    private func computeStatSamples(for field: SolveStatField) -> [StatSample] {
        let entries = storage.entries(for: solveType)
        if let keyPath = field.timeKeyPath {
            return entries.map { $0.dnf ? .dnf($0[keyPath: keyPath]) : .value($0[keyPath: keyPath]) }
        }
        return entries.filter(SolveDerivedStats.hasRawData).map { entry in
            if entry.dnf {
                return .dnf(derivedMetrics[entry.id].flatMap { metricValue($0, field: field) })
            }
            guard let metrics = derivedMetrics[entry.id],
                  let v = metricValue(metrics, field: field) else { return .missing }
            return .value(v)
        }
    }

    /// The density chart's data for one field: chronological non-DNF values over the most
    /// recent `limit` solves, on the *display* scale (fluency ×100 — matching the table and
    /// the chart's grid spacing; last element = most recent solve, the "last solve" marker),
    /// plus how many solves that window covered including DNFs — for the chart title's solve
    /// count and efficiency percentage.
    struct RecentStatSeries {
        let values: [Double]
        let solveCount: Int
        let dnfCount: Int
        /// Every attempt in the window chronologically, DNFs included (display scale) —
        /// the progression chart paints DNF attempts red. DNFs whose value can't be
        /// computed are skipped, so `points` may be shorter than the window.
        let points: [(value: Double, dnf: Bool)]

        /// Fraction of the window's solves that weren't DNF.
        var efficiency: Double? {
            solveCount > 0 ? Double(solveCount - dnfCount) / Double(solveCount) : nil
        }
    }

    func recentStatSeries(for field: SolveStatField, limit: Int = 100) -> RecentStatSeries {
        let recent = statSamples(for: field).suffix(limit)
        var values: [Double] = []
        var points: [(value: Double, dnf: Bool)] = []
        var dnfCount = 0
        func display(_ v: Double) -> Double { field == .fluency ? v * 100 : v }
        for sample in recent {
            switch sample {
            case .value(let v):
                values.append(display(v))
                points.append((display(v), false))
            case .dnf(let v):
                dnfCount += 1
                if let v { points.append((display(v), true)) }
            case .missing:      break
            }
        }
        return RecentStatSeries(values: values, solveCount: recent.count, dnfCount: dnfCount,
                                points: points)
    }

    private func metricValue(_ metrics: DerivedSolveMetrics, field: SolveStatField) -> Double? {
        switch field {
        case .tps:        return metrics.tps
        case .execPerAlg: return metrics.execPerAlg
        case .fluency:    return metrics.fluency
        default:          return nil
        }
    }

    /// Value of `kind` over exactly one window of samples (`window.count == kind.windowSize`).
    /// DNF conventions per the `SolveStatKind` doc; `higherIsBetter` decides which end of a
    /// trimmed average counts as "best" when a DNF already occupies the worst slot.
    /// `nonisolated` because it is pure arithmetic over its argument — the times table builds
    /// its rows off the main actor's schedule, and there is nothing here to protect.
    nonisolated static func windowValue(_ window: ArraySlice<StatSample>, kind: SolveStatKind,
                                        higherIsBetter: Bool) -> WindowResult {
        var values: [Double] = []
        var dnfCount = 0
        for sample in window {
            switch sample {
            case .value(let v): values.append(v)
            case .dnf:          dnfCount += 1
            case .missing:      return .unavailable
            }
        }
        if !kind.isTrimmed {
            if kind.ignoresDNFs {
                guard !values.isEmpty else { return .dnf }
                return .value(values.reduce(0, +) / Double(values.count))
            }
            guard dnfCount == 0 else { return .dnf }
            return .value(values.reduce(0, +) / Double(values.count))
        }
        guard dnfCount < 2 else { return .dnf }
        var sorted = values.sorted()
        // Drop best (direction-dependent end); a single DNF already is the dropped worst.
        if higherIsBetter { sorted.removeLast() } else { sorted.removeFirst() }
        if dnfCount == 0 {
            if higherIsBetter { sorted.removeFirst() } else { sorted.removeLast() }
        }
        return .value(sorted.reduce(0, +) / Double(sorted.count))
    }

    /// How the current value ranks against the history of the same stat — drives the current
    /// cell's highlight color (red / orange / yellow / green). The tier boundaries are the
    /// user-adjustable `tierMiddlePercentile` / `tierTopPercentile` (defaults 50% / 80%).
    enum StatTier {
        case none      // "–", nothing to rank against
        case dnf
        case bottom    // percentile < tierMiddlePercentile (orange)
        case middle    // tierMiddlePercentile ..< tierTopPercentile (yellow)
        case top       // percentile ≥ tierTopPercentile (green)
    }

    /// User-adjustable percentile thresholds behind the tier colors, shared by every stat —
    /// dragged as the grey divider lines on the density chart. Live `@Published` values so the
    /// table recolors while a line is being dragged; persisted on `persistTierThresholds()`.
    @Published private(set) var tierMiddlePercentile: Double
    @Published private(set) var tierTopPercentile: Double

    private static let tierMiddleKey = "solveTierMiddlePercentile"
    private static let tierTopKey = "solveTierTopPercentile"

    enum TierThreshold { case middle, top }

    /// Clamped so the two thresholds keep a ≥5-percentage-point gap and stay off the extremes.
    func updateTierThreshold(_ which: TierThreshold, to percentile: Double) {
        switch which {
        case .middle:
            tierMiddlePercentile = min(max(percentile, 0.05), tierTopPercentile - 0.05)
        case .top:
            tierTopPercentile = min(max(percentile, tierMiddlePercentile + 0.05), 0.98)
        }
    }

    func persistTierThresholds() {
        UserDefaults.standard.set(tierMiddlePercentile, forKey: Self.tierMiddleKey)
        UserDefaults.standard.set(tierTopPercentile, forKey: Self.tierTopKey)
    }

    /// The current-column cell of one stat row.
    struct StatCell {
        let text: String
        let tier: StatTier
        let isNewPB: Bool
    }

    /// Identifies one current-column cell (stat kind × field) — used to mark which cells
    /// just became personal bests so the view can play the "PB!" animation on exactly those.
    struct PBKey: Hashable {
        let kind: SolveStatKind
        let field: SolveStatField
    }

    /// Cells whose value became a new all-time best with the most recent recorded solve.
    /// The view consumes (removes) each key once its PB animation has finished.
    @Published private(set) var pbCells: Set<PBKey> = []

    func consumePB(_ key: PBKey) {
        pbCells.remove(key)
    }

    /// "current" (over the most recent solves) and "best" (best rolling window in the whole
    /// history) for one stat kind and one field.
    /// "–" = not enough solves yet, no non-DNF window (best), or move-derived values still
    /// being computed (see `StatSample.missing`).
    func statDisplay(kind: SolveStatKind, field: SolveStatField) -> (current: StatCell, best: String) {
        let samples = kindSamples(for: field, kind: kind)
        let n = kind.windowSize
        guard samples.count >= n else {
            return (StatCell(text: "–", tier: .none, isNewPB: false), "–")
        }
        let higherIsBetter = field.higherIsBetter

        // Every rolling window value in history — population for both "best" and the
        // percentile. Memoized (see the stat-cache note above statSamples).
        let cacheKey = PBKey(kind: kind, field: field)
        let allWindows: [Double]
        if let cached = statWindowsCache[cacheKey] {
            allWindows = cached
        } else {
            var windows: [Double] = []
            for start in 0...(samples.count - n) {
                if case .value(let v) = Self.windowValue(samples[start..<(start + n)], kind: kind,
                                                         higherIsBetter: higherIsBetter) {
                    windows.append(v)
                }
            }
            statWindowsCache[cacheKey] = windows
            allWindows = windows
        }
        let best = higherIsBetter ? allWindows.max() : allWindows.min()

        let current: StatCell
        switch Self.windowValue(samples.suffix(n), kind: kind, higherIsBetter: higherIsBetter) {
        case .value(let v):
            let plusTwoMark = kind == .time && field == .total
                && (storage.entries(for: solveType).last?.plusTwo ?? false)
            // Percentile = fraction of history this value beats.
            let worse = allWindows.filter { higherIsBetter ? $0 < v : $0 > v }.count
            let percentile = allWindows.isEmpty ? 0 : Double(worse) / Double(allWindows.count)
            let tier: StatTier = percentile >= tierTopPercentile ? .top
                : (percentile >= tierMiddlePercentile ? .middle : .bottom)
            current = StatCell(text: formattedValue(v, field: field) + (plusTwoMark ? "+" : ""),
                               tier: tier,
                               isNewPB: pbCells.contains(PBKey(kind: kind, field: field)))
        case .dnf:
            // For the single "last" solve, still surface what the raw value was — e.g.
            // "DNF(27.66)" — so a DNF isn't a total blank. Time fields read straight off the
            // entry; the move-derived fields come from `derivedMetrics` (computed for DNFs too).
            // The aggregate rows (mo3/ao5/ao12) have no single underlying solve to bracket.
            var dnfText = "DNF"
            if kind == .time, let last = storage.entries(for: solveType).last, last.dnf {
                if let keyPath = field.timeKeyPath {
                    dnfText += "(\(formattedValue(last[keyPath: keyPath], field: field)))"
                } else if let metrics = derivedMetrics[last.id],
                          let v = metricValue(metrics, field: field) {
                    dnfText += "(\(formattedValue(v, field: field)))"
                }
            }
            current = StatCell(text: dnfText, tier: .dnf, isNewPB: false)
        case .unavailable:
            current = StatCell(text: "–", tier: .none, isNewPB: false)
        }
        return (current, best.map { formattedValue($0, field: field) } ?? "–")
    }

    /// After recording a solve, marks which stat cells just became all-time bests: the newest
    /// window's value must strictly beat the best over all *previous* windows (so there has to
    /// be at least one earlier non-DNF window — the very first result isn't celebrated as a PB).
    /// Time fields only: the move-derived metrics for the new entry are computed asynchronously,
    /// so they aren't available at this point (and don't get the PB animation).
    private func updatePBCells() {
        var pbs: Set<PBKey> = []
        for field in [SolveStatField.memo, .exec, .total] {
            for kind in SolveStatKind.allCases {
                let samples = kindSamples(for: field, kind: kind)
                let n = kind.windowSize
                guard samples.count > n,
                      case .value(let current) = Self.windowValue(samples.suffix(n), kind: kind,
                                                                  higherIsBetter: false) else { continue }
                var previousBest: Double?
                for start in 0...(samples.count - n - 1) {
                    if case .value(let v) = Self.windowValue(samples[start..<(start + n)], kind: kind,
                                                             higherIsBetter: false) {
                        previousBest = previousBest.map { Swift.min($0, v) } ?? v
                    }
                }
                if let previousBest, current < previousBest {
                    pbs.insert(PBKey(kind: kind, field: field))
                }
            }
        }
        pbCells = pbs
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
        guard phase == .memoizing || phase == .solving else { return }
        let now = Date()
        if firstMoveTime == nil {
            firstMoveTime = now
            liveMemoTime = now.timeIntervalSince(startTime ?? now)
            phase = .solving
        }
        let elapsed = now.timeIntervalSince(startTime ?? now)
        solveMoves.append(event.moveString)
        solveTimes.append(elapsed)
    }

    private func startTicking() {
        timerCancellable?.cancel()
        timerCancellable = Timer.publish(every: 0.01, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self, let start = self.startTime else { return }
                self.elapsed = Date().timeIntervalSince(start)
            }
    }
}
