import Foundation
import Combine

/// One user-defined algorithm. Keyed for lookup exactly like a published blddb entry:
/// `rawKey` = `RawMoveKey.canonical` of the executed outer moves (what the cube reported),
/// `stateKey` = `AlgDatabase.stateKey` of the case it solves. `display` is the pretty,
/// slice/wide/regrip-annotated string the user built. `table` is the `AlgDBTable.rawValue`
/// the case belongs to (so it merges into the right lookup table).
struct CustomAlgEntry: Codable, Equatable, Identifiable {
    let table: String
    let rawKey: String
    let stateKey: String
    let display: String
    /// True for an alg the app recorded by itself (an execution no published alg explains):
    /// `display` is then a best guess at the notation, because the cube can't tell a slice or a
    /// wide from its outer turns, and the user still has to say what their hands did. nil/false
    /// once they have. Optional so entries (and backups) written before this existed decode.
    var needsSpelling: Bool? = nil

    var id: String { [table, stateKey, rawKey, display].joined(separator: "|") }

    /// The outer moves the cube saw, recovered from the key — what the spelling flow
    /// (`AddCustomAlgView`) is seeded with. Parallel moves may come back in a different order
    /// than they were turned, which commutes and is how that flow sorts its chords anyway.
    var executedMoves: [String] { AlgDatabase.moves(fromRawKey: rawKey) }

    fileprivate func isSameExecution(as other: CustomAlgEntry) -> Bool {
        rawKey == other.rawKey && stateKey == other.stateKey
    }
}

/// Persists the user's custom algs and threads them into the rest of the app: on `add` each
/// entry is injected into `AlgDatabase`'s in-memory tables (so `match`, the orbit/conjugate
/// search, `algs(solving:)` and the ambiguity UI all surface it like a published alg) and
/// set as the case's main alg (`UserAlgStore`). On launch the entries are re-merged into the
/// tables as they build, so custom algs survive relaunch. UserDefaults key `userCustomAlgs`.
///
/// Because the blddb join key is invariant to notation, matching only ever uses `rawKey` —
/// the slice/wide/regrip choices in `display` are cosmetic and can never break a lookup.
final class UserCustomAlgStore: ObservableObject {
    static let shared = UserCustomAlgStore()

    private static let defaultsKey = "userCustomAlgs"
    private let lock = NSLock()
    private var entries: [CustomAlgEntry] {
        didSet { unspelledStates = Set(entries.filter { $0.needsSpelling == true }.map(\.stateKey)) }
    }
    /// Case keys with an auto-recorded alg still waiting to be spelled out — precomputed because
    /// `UserAlgStore.status(forCase:)` asks once per rendered table row.
    private var unspelledStates: Set<String> = []

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode([CustomAlgEntry].self, from: data) {
            entries = decoded
        } else {
            entries = []
        }
        // Property observers don't fire inside init.
        unspelledStates = Set(entries.filter { $0.needsSpelling == true }.map(\.stateKey))
    }

    /// Every stored custom alg. Thread-safe (read from AlgDatabase's table build off-main).
    func all() -> [CustomAlgEntry] {
        lock.lock(); defer { lock.unlock() }
        return entries
    }

    /// Custom algs for one case-state key.
    func entries(forState stateKey: String) -> [CustomAlgEntry] {
        lock.lock(); defer { lock.unlock() }
        return entries.filter { $0.stateKey == stateKey }
    }

    /// Whether the case has an auto-recorded alg the user hasn't spelled out yet. Thread-safe.
    func needsSpelling(forState stateKey: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return unspelledStates.contains(stateKey)
    }

    /// The auto-recorded algs of a case still waiting to be spelled out. Thread-safe.
    func unspelled(forState stateKey: String) -> [CustomAlgEntry] {
        lock.lock(); defer { lock.unlock() }
        guard unspelledStates.contains(stateKey) else { return [] }
        return entries.filter { $0.stateKey == stateKey && $0.needsSpelling == true }
    }

    /// Bulk import (backup restore): unions `incoming` in and injects each new entry into the
    /// live lookup tables, returning how many were new. Unlike `add` it does NOT touch the
    /// main-alg selection — a backup carries its own main algs, and letting each imported
    /// custom alg claim its case would overwrite them.
    @discardableResult
    func merge(_ incoming: [CustomAlgEntry]) -> Int {
        lock.lock()
        var fresh: [CustomAlgEntry] = []
        var superseded: [(guess: CustomAlgEntry, by: CustomAlgEntry)] = []
        for entry in incoming where !entries.contains(entry) {
            if entry.needsSpelling == true {
                // This device already knows the alg, spelled or not — don't ask about it twice.
                if entries.contains(where: entry.isSameExecution) { continue }
            } else {
                // The other device spelled out what this one only guessed at.
                let guesses = entries.filter { $0.needsSpelling == true && $0.isSameExecution(as: entry) }
                superseded += guesses.map { ($0, entry) }
                entries.removeAll(where: guesses.contains)
            }
            entries.append(entry)
            fresh.append(entry)
        }
        let snapshot = entries
        lock.unlock()
        guard !fresh.isEmpty else { return 0 }

        for (guess, entry) in superseded {
            AlgDatabase.shared.removeCustom(guess)
            UserAlgStore.shared.replaceAlg(guess.display, with: entry.display, forCase: entry.stateKey)
        }
        for entry in fresh { AlgDatabase.shared.injectCustom(entry) }
        persistAndNotify(snapshot)
        return fresh.count
    }

    /// Drop a replaced or rejected entry from the lookup tables and from the user's alg set.
    /// Call without holding `lock`.
    private func forget(_ entry: CustomAlgEntry) {
        AlgDatabase.shared.removeCustom(entry)
        UserAlgStore.shared.removeAlg(entry.display, forCase: entry.stateKey)
    }

    private func persistAndNotify(_ snapshot: [CustomAlgEntry]) {
        if let data = try? JSONEncoder().encode(snapshot) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
        let notify = {
            self.objectWillChange.send()
            // The book icons read this store through `UserAlgStore.status`, and nothing in that
            // store need have changed (confirming a guess as it stands, say).
            UserAlgStore.shared.statusDidChange()
        }
        if Thread.isMainThread { notify() } else { DispatchQueue.main.async(execute: notify) }
    }

    /// Record an execution no published alg explains, with a guessed notation, and leave it
    /// waiting for the user to spell out. It joins the case's algs right away — main when there
    /// is none, otherwise an alternative. `nil` when this execution is already on file.
    /// Callable from any thread.
    @discardableResult
    func recordUnspelled(table: AlgDBTable, rawKey: String, stateKey: String,
                         guess: String) -> CustomAlgEntry? {
        let entry = CustomAlgEntry(table: table.rawValue, rawKey: rawKey, stateKey: stateKey,
                                   display: guess, needsSpelling: true)
        lock.lock()
        guard !entries.contains(where: entry.isSameExecution) else {
            lock.unlock()
            return nil
        }
        entries.append(entry)
        let snapshot = entries
        lock.unlock()

        AlgDatabase.shared.injectCustom(entry)
        // Earlier versions filed such an execution as a wrapped reading of a similar published
        // alg ("x2 <alg> x2", "U <alg> U'") — the same moves under another name, so it takes that slot over.
        let store = UserAlgStore.shared
        let sameMoves = store.allAlgs(forCase: stateKey).first {
            AlgDatabase.rawKey(ofAlg: $0) == rawKey
        }
        if let sameMoves {
            store.replaceAlg(sameMoves, with: guess, forCase: stateKey)
        } else {
            store.recordUsage(guess, forCase: stateKey)
        }
        persistAndNotify(snapshot)
        return entry
    }

    /// Throw away an auto-recorded alg the user doesn't want to keep (a fumbled execution that
    /// still reached the case, say). Callable from any thread.
    func discard(_ entry: CustomAlgEntry) {
        lock.lock()
        entries.removeAll { $0 == entry }
        let snapshot = entries
        lock.unlock()
        forget(entry)
        persistAndNotify(snapshot)
    }

    /// Record a new custom alg: persist, inject into the live lookup tables, and file it in the
    /// user's alg set for the case — as the main alg by default, or as an alternative
    /// (`asMain: false`) when they already perform another alg for it and this is a second one.
    /// Replaces an auto-recorded guess of the same execution — this IS the user spelling it out.
    /// Idempotent on identical entries. Callable from any thread.
    func add(_ entry: CustomAlgEntry, asMain: Bool = true) {
        lock.lock()
        let guesses = entries.filter { $0.needsSpelling == true && $0.isSameExecution(as: entry) }
        entries.removeAll(where: guesses.contains)
        if !entries.contains(entry) { entries.append(entry) }
        let snapshot = entries
        lock.unlock()

        for guess in guesses { forget(guess) }
        AlgDatabase.shared.injectCustom(entry)
        if asMain {
            UserAlgStore.shared.setMainAlg(entry.display, forCase: entry.stateKey)
        } else {
            UserAlgStore.shared.addAlternative(entry.display, forCase: entry.stateKey)
        }
        persistAndNotify(snapshot)
    }
}
