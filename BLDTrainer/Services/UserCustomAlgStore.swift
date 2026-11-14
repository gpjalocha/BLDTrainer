import Foundation
import Combine

/// One user-defined algorithm. Keyed for lookup exactly like a published blddb entry:
/// `rawKey` = `RawMoveKey.canonical` of the executed outer moves (what the cube reported),
/// `stateKey` = `AlgDatabase.stateKey` of the case it solves. `display` is the pretty,
/// slice/wide/regrip-annotated string the user built. `table` is the `AlgDBTable.rawValue`
/// the case belongs to (so it merges into the right lookup table).
struct CustomAlgEntry: Codable, Equatable {
    let table: String
    let rawKey: String
    let stateKey: String
    let display: String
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
    private var entries: [CustomAlgEntry]

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode([CustomAlgEntry].self, from: data) {
            entries = decoded
        } else {
            entries = []
        }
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

    /// Bulk import (backup restore): unions `incoming` in and injects each new entry into the
    /// live lookup tables, returning how many were new. Unlike `add` it does NOT touch the
    /// main-alg selection — a backup carries its own main algs, and letting each imported
    /// custom alg claim its case would overwrite them.
    @discardableResult
    func merge(_ incoming: [CustomAlgEntry]) -> Int {
        lock.lock()
        var fresh: [CustomAlgEntry] = []
        for entry in incoming where !entries.contains(entry) {
            entries.append(entry)
            fresh.append(entry)
        }
        let snapshot = entries
        lock.unlock()
        guard !fresh.isEmpty else { return 0 }

        if let data = try? JSONEncoder().encode(snapshot) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
        for entry in fresh { AlgDatabase.shared.injectCustom(entry) }

        if Thread.isMainThread {
            objectWillChange.send()
        } else {
            DispatchQueue.main.async { self.objectWillChange.send() }
        }
        return fresh.count
    }

    /// Record a new custom alg: persist, inject into the live lookup tables, and file it in the
    /// user's alg set for the case — as the main alg by default, or as an alternative
    /// (`asMain: false`) when they already perform another alg for it and this is a second one.
    /// Idempotent on identical entries. Callable from any thread.
    func add(_ entry: CustomAlgEntry, asMain: Bool = true) {
        lock.lock()
        if !entries.contains(entry) { entries.append(entry) }
        let snapshot = entries
        lock.unlock()

        if let data = try? JSONEncoder().encode(snapshot) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
        AlgDatabase.shared.injectCustom(entry)
        if asMain {
            UserAlgStore.shared.setMainAlg(entry.display, forCase: entry.stateKey)
        } else {
            UserAlgStore.shared.addAlternative(entry.display, forCase: entry.stateKey)
        }

        if Thread.isMainThread {
            objectWillChange.send()
        } else {
            DispatchQueue.main.async { self.objectWillChange.send() }
        }
    }
}
