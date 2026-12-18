import Foundation
import Combine

/// The user's algorithms per case: one **main** alg plus any number of **alternatives**,
/// persisted in UserDefaults.
///
/// Keys are `AlgDatabase.stateKey` case-state strings (cp/co/ep/eo of the state the alg
/// solves when executed from solved — the same convention as training's `expectedStates`
/// and the blddb state index), so the set survives lettering-scheme and buffer edits
/// untouched. Values are full alg texts: published ones exactly as stored in blddb_algs.json,
/// the user's own (`UserCustomAlgStore`), or — recorded before December 2026 — a published alg
/// wrapped in a regrip or setup ("x' <alg> x"). So a list of them must not assume the db has each.
///
/// Main vs alternative: the main alg is the one the trainer's learning mode reveals and the
/// one a reconstruction row resolves to by default; alternatives are other algs the user
/// performs for the case (a different notation, a regripped variant, a second alg they are
/// switching between). An alg is never both — `setMainAlg` drops it from the alternatives.
///
/// Writers:
/// - automatic: a clean solve's rows are fed to `AlgDatabase.registerAlgUsage`, and a finished
///   training session's executions to `AlgDatabase.learnAlgs(from:preferred:)`; both set an
///   unset main and record a *different* unambiguous alg as an alternative (via `recordUsage`,
///   from a background task);
/// - manual: the reconstruction page's ambiguous-alg picker, and the training menu's
///   per-case alg sheet (tap = main, context menu = alternative).
///
/// Reads happen from background analysis tasks and view bodies alike, so the backing
/// dictionaries are lock-guarded; `objectWillChange` is always emitted on the main queue.
final class UserAlgStore: ObservableObject {
    static let shared = UserAlgStore()

    private static let defaultsKey = "userMainAlgs"
    private static let altDefaultsKey = "userAltAlgs"
    private static let pendingDefaultsKey = "userPendingAlgChoices"

    /// Where a case stands in the user's alg set — the training menu's and Stats tab's
    /// book-icon color, in precedence order.
    enum AlgStatus {
        /// Only the user knows what they performed (orange): an execution matched several
        /// published algs and their own algs don't single one out, or it matched none and was
        /// recorded as a new alg they haven't spelled out yet.
        case needsInput
        /// A main alg is set and nothing is waiting on the user (green).
        case assigned
        /// No main alg for the case yet (red).
        case unassigned

        /// Sort rank for the Stats tab's status column: the actionable states come first.
        var rank: Int {
            switch self {
            case .needsInput: return 0
            case .unassigned: return 1
            case .assigned:   return 2
            }
        }
    }

    private let lock = NSLock()
    private var mainAlgs: [String: String]
    /// caseKey -> the user's alternative algs for that case, in the order they were added.
    private var altAlgs: [String: [String]]
    /// caseKey -> the published algs an execution could equally well have been (identical
    /// outer moves). Recorded when a training session sees an execution the user's own algs
    /// can't attribute, and cleared the moment they can (see `refreshPendingAssumingLocked`).
    private var pendingAlgs: [String: [String]]

    /// Bumped on every mutation (main queue). Views that derive cached work from the
    /// alg selection — e.g. the reconstruction player's prebuilt schedule — key
    /// their rebuild on this, since `objectWillChange` alone can't re-fire a `.task(id:)`.
    private(set) var revision = 0

    init() {
        mainAlgs = UserDefaults.standard.dictionary(forKey: Self.defaultsKey)
            as? [String: String] ?? [:]
        altAlgs = UserDefaults.standard.dictionary(forKey: Self.altDefaultsKey)
            as? [String: [String]] ?? [:]
        pendingAlgs = UserDefaults.standard.dictionary(forKey: Self.pendingDefaultsKey)
            as? [String: [String]] ?? [:]
    }

    // MARK: - Reads

    /// The user's main alg for a case, or nil when none has been chosen yet. Thread-safe.
    func mainAlg(forCase caseKey: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return mainAlgs[caseKey]
    }

    /// The user's alternative algs for a case (main excluded), oldest first. Thread-safe.
    func alternatives(forCase caseKey: String) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return altAlgs[caseKey] ?? []
    }

    /// Every alg the user performs for a case, main first. Thread-safe.
    func allAlgs(forCase caseKey: String) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        let alts = altAlgs[caseKey] ?? []
        guard let main = mainAlgs[caseKey] else { return alts }
        return [main] + alts.filter { $0 != main }
    }

    func isAlternative(_ alg: String, forCase caseKey: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return altAlgs[caseKey]?.contains(alg) == true
    }

    /// Every stored main alg, case key -> alg text. Thread-safe (backup export).
    func allMainAlgs() -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return mainAlgs
    }

    /// Every stored alternative, case key -> algs. Thread-safe (backup export).
    func allAlternatives() -> [String: [String]] {
        lock.lock()
        defer { lock.unlock() }
        return altAlgs
    }

    /// The published algs a recorded execution of this case could equally well have been,
    /// or nil when nothing is waiting on the user. Non-nil is always *unresolved*: the entry
    /// is dropped as soon as the user's own algs single one of the candidates out.
    func pendingCandidates(forCase caseKey: String) -> [String]? {
        lock.lock()
        defer { lock.unlock() }
        return pendingAlgs[caseKey]
    }

    /// Every unresolved choice, case key -> candidates. Thread-safe (backup export).
    func allPendingChoices() -> [String: [String]] {
        lock.lock()
        defer { lock.unlock() }
        return pendingAlgs
    }

    /// The case's book-icon state. Orange (`needsInput`) wins over a set main alg: the user
    /// executed something the app can't attribute, and only they can say what it was.
    func status(forCase caseKey: String) -> AlgStatus {
        // Read before taking `lock`, so the two stores' locks never nest.
        if UserCustomAlgStore.shared.needsSpelling(forState: caseKey) { return .needsInput }
        lock.lock()
        defer { lock.unlock() }
        if pendingAlgs[caseKey] != nil { return .needsInput }
        return mainAlgs[caseKey] != nil ? .assigned : .unassigned
    }

    // MARK: - Writes

    /// Bulk import (backup restore), returning how many cases changed. Mains: with
    /// `overwriting` false a case that already has one keeps it (the auto-learn rule), with it
    /// true the incoming choice wins. Alternatives always union in, minus whatever ended up
    /// being the case's main — the two stay exclusive.
    @discardableResult
    func merge(mains incomingMains: [String: String],
               alternatives incomingAlts: [String: [String]],
               pending incomingPending: [String: [String]] = [:],
               overwriting: Bool) -> Int {
        lock.lock()
        var changed = 0
        for (caseKey, alg) in incomingMains {
            let current = mainAlgs[caseKey]
            guard current != alg, overwriting || current == nil else { continue }
            mainAlgs[caseKey] = alg
            changed += 1
        }
        for (caseKey, algs) in incomingAlts {
            var existing = altAlgs[caseKey] ?? []
            var added = false
            for alg in algs where alg != mainAlgs[caseKey] && !existing.contains(alg) {
                existing.append(alg)
                added = true
            }
            if added {
                altAlgs[caseKey] = existing
                changed += 1
            }
        }
        // A newly imported main may already sit in this device's alternatives.
        for (caseKey, main) in mainAlgs {
            guard let alts = altAlgs[caseKey], alts.contains(main) else { continue }
            let kept = alts.filter { $0 != main }
            altAlgs[caseKey] = kept.isEmpty ? nil : kept
        }
        // Unresolved choices union in (a case this device already asks about keeps its own
        // candidate list), then every touched case is re-checked against the merged alg set.
        for (caseKey, candidates) in incomingPending where pendingAlgs[caseKey] == nil {
            pendingAlgs[caseKey] = candidates
            changed += 1
        }
        let touched = Set(incomingMains.keys)
            .union(incomingAlts.keys).union(incomingPending.keys)
        for caseKey in touched where refreshPendingAssumingLocked(caseKey) { changed += 1 }
        let snapshot = snapshotAssumingLocked()
        lock.unlock()
        guard changed > 0 else { return 0 }
        persistAndNotify(snapshot)
        return changed
    }

    /// Set (or, with nil, clear) the main alg for a case. The alg stops being an
    /// alternative — main and alternative are exclusive. Callable from any thread.
    func setMainAlg(_ alg: String?, forCase caseKey: String) {
        lock.lock()
        var changed = false
        if mainAlgs[caseKey] != alg {
            mainAlgs[caseKey] = alg
            changed = true
        }
        if let alg, let alts = altAlgs[caseKey], alts.contains(alg) {
            let kept = alts.filter { $0 != alg }
            altAlgs[caseKey] = kept.isEmpty ? nil : kept
            changed = true
        }
        if refreshPendingAssumingLocked(caseKey) { changed = true }
        guard changed else {
            lock.unlock()
            return
        }
        let snapshot = snapshotAssumingLocked()
        lock.unlock()
        persistAndNotify(snapshot)
    }

    /// Auto-learn entry point: records `alg` as main only when the case has no main yet.
    /// Returns true when it did. Callable from any thread.
    @discardableResult
    func setMainIfUnset(_ alg: String, forCase caseKey: String) -> Bool {
        lock.lock()
        guard mainAlgs[caseKey] == nil else {
            lock.unlock()
            return false
        }
        mainAlgs[caseKey] = alg
        let kept = (altAlgs[caseKey] ?? []).filter { $0 != alg }
        altAlgs[caseKey] = kept.isEmpty ? nil : kept
        _ = refreshPendingAssumingLocked(caseKey)
        let snapshot = snapshotAssumingLocked()
        lock.unlock()
        persistAndNotify(snapshot)
        return true
    }

    /// Add an alternative alg for a case. No-op when it is already the main alg or already
    /// recorded. Callable from any thread.
    func addAlternative(_ alg: String, forCase caseKey: String) {
        lock.lock()
        guard mainAlgs[caseKey] != alg, altAlgs[caseKey]?.contains(alg) != true else {
            lock.unlock()
            return
        }
        altAlgs[caseKey, default: []].append(alg)
        _ = refreshPendingAssumingLocked(caseKey)
        let snapshot = snapshotAssumingLocked()
        lock.unlock()
        persistAndNotify(snapshot)
    }

    func removeAlternative(_ alg: String, forCase caseKey: String) {
        lock.lock()
        guard let existing = altAlgs[caseKey], existing.contains(alg) else {
            lock.unlock()
            return
        }
        let kept = existing.filter { $0 != alg }
        altAlgs[caseKey] = kept.isEmpty ? nil : kept
        _ = refreshPendingAssumingLocked(caseKey)
        let snapshot = snapshotAssumingLocked()
        lock.unlock()
        persistAndNotify(snapshot)
    }

    /// Drop an alg from the case entirely, main or alternative. Callable from any thread.
    func removeAlg(_ alg: String, forCase caseKey: String) {
        if mainAlg(forCase: caseKey) == alg { setMainAlg(nil, forCase: caseKey) }
        removeAlternative(alg, forCase: caseKey)
    }

    /// Put `new` in `old`'s place, keeping its role (main or alternative). Callable from any
    /// thread.
    func replaceAlg(_ old: String, with new: String, forCase caseKey: String) {
        guard old != new else { return }
        if mainAlg(forCase: caseKey) == old {
            setMainAlg(new, forCase: caseKey)
        } else {
            removeAlternative(old, forCase: caseKey)
            addAlternative(new, forCase: caseKey)
        }
    }

    /// A case's status changed for a reason outside this store (`UserCustomAlgStore`'s spelling
    /// questions). Main queue only.
    func statusDidChange() {
        revision &+= 1
        objectWillChange.send()
    }

    /// Toggle `alg`'s alternative status; returns whether it is an alternative afterwards.
    @discardableResult
    func toggleAlternative(_ alg: String, forCase caseKey: String) -> Bool {
        if isAlternative(alg, forCase: caseKey) {
            removeAlternative(alg, forCase: caseKey)
            return false
        }
        addAlternative(alg, forCase: caseKey)
        return isAlternative(alg, forCase: caseKey)
    }

    /// "The user just performed this alg for this case": it becomes the main alg when the
    /// case has none, and an alternative when it differs from the existing main. Used by
    /// the solve-mode auto-learner and the reconstruction picker.
    func recordUsage(_ alg: String, forCase caseKey: String) {
        if setMainIfUnset(alg, forCase: caseKey) { return }
        addAlternative(alg, forCase: caseKey)
    }

    /// "An execution of this case matched all of these published algs and nothing the user
    /// has recorded picks one" — the case starts asking for input (orange book icon) until
    /// they answer. Returns whether the ask was actually recorded: an execution the user's
    /// own algs already single out (or a single candidate) settles itself instead, which is
    /// what `refreshPendingAssumingLocked` decides. Callable from any thread.
    @discardableResult
    func requestChoice(among candidates: [String], forCase caseKey: String) -> Bool {
        guard candidates.count > 1 else { return false }
        lock.lock()
        guard pendingAlgs[caseKey] != candidates else {
            lock.unlock()
            return true          // already asking exactly this
        }
        pendingAlgs[caseKey] = candidates
        _ = refreshPendingAssumingLocked(caseKey)
        let asking = pendingAlgs[caseKey] != nil
        let snapshot = snapshotAssumingLocked()
        lock.unlock()
        persistAndNotify(snapshot)
        return asking
    }

    /// Stop asking about a case without recording an alg for it (the user dismissed the
    /// question, or the case's data went away). Callable from any thread.
    func clearChoice(forCase caseKey: String) {
        lock.lock()
        guard pendingAlgs.removeValue(forKey: caseKey) != nil else {
            lock.unlock()
            return
        }
        let snapshot = snapshotAssumingLocked()
        lock.unlock()
        persistAndNotify(snapshot)
    }

    /// Drops a case's pending question once the user's own algs answer it — exactly one of
    /// the candidates is an alg they perform, so that is what the execution was. Two or more
    /// matching (a main plus an equivalent alternative) stays ambiguous, the same rule the
    /// reconstruction's `userAlgsInKey` uses. Returns whether anything changed.
    /// Callers must hold `lock`.
    @discardableResult
    private func refreshPendingAssumingLocked(_ caseKey: String) -> Bool {
        guard let candidates = pendingAlgs[caseKey] else { return false }
        var mine: [String] = []
        if let main = mainAlgs[caseKey], candidates.contains(main) { mine.append(main) }
        for alt in altAlgs[caseKey] ?? [] where candidates.contains(alt) && !mine.contains(alt) {
            mine.append(alt)
        }
        guard mine.count == 1 else { return false }
        pendingAlgs[caseKey] = nil
        return true
    }

    private typealias Snapshot = (mains: [String: String],
                                  alts: [String: [String]],
                                  pending: [String: [String]])

    /// Callers must hold `lock`.
    private func snapshotAssumingLocked() -> Snapshot { (mainAlgs, altAlgs, pendingAlgs) }

    private func persistAndNotify(_ snapshot: Snapshot) {
        UserDefaults.standard.set(snapshot.mains, forKey: Self.defaultsKey)
        UserDefaults.standard.set(snapshot.alts, forKey: Self.altDefaultsKey)
        UserDefaults.standard.set(snapshot.pending, forKey: Self.pendingDefaultsKey)
        let notify = {
            self.revision &+= 1
            self.objectWillChange.send()
        }
        if Thread.isMainThread {
            notify()
        } else {
            DispatchQueue.main.async(execute: notify)
        }
    }
}
