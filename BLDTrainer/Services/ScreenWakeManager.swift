import Foundation
import UIKit

/// Single owner of `UIApplication.shared.isIdleTimerDisabled`. Before this existed, solve
/// mode's wake-bump expiry (and SolveView's onDisappear) wrote `false` directly,
/// silently re-enabling the idle timer in the middle of a training session that had set it
/// `true` — the screen could then turn off mid-training even while the cube was moving.
///
/// Two kinds of keep-awake requests compose here:
/// - `hold(_:)` / `release(_:)` — a named assertion for an activity where the screen must not
///   dim even with the cube perfectly still. The only one is a running solve attempt: a BLD
///   memo is minutes of *holding the cube without turning it*, so a move-driven wake is exactly
///   the wrong mechanism there. (Training sessions used to hold for as long as their sheet was
///   open — pause and finished screens included — which kept the display lit with the cube on
///   the desk; a session is turned through case after case, so the bump covers it.)
/// - `bump()` — the app-wide "user just moved the cube" wake, auto-expiring after
///   `bumpDuration` without a move.
/// The idle timer stays disabled while any hold is active OR a bump hasn't expired yet.
///
/// There is deliberately no unconditional app-wide hold any more. One was taken for the whole
/// foreground lifetime (July 2026) on the reasoning that every screen here is read with both
/// hands on a cube — but it meant the display never slept anywhere in the app, cube or no cube,
/// which is a battery cost the app has no business imposing while the user is reading the stats
/// tab. The solve hold covers the one case that genuinely can't tolerate a dim; everything else
/// earns its wake from an actual move.
@MainActor
final class ScreenWakeManager {
    static let shared = ScreenWakeManager()

    private var holds = Set<String>()
    /// Whether a move bump is live. Cleared by the expiry work item ITSELF, never by comparing
    /// clocks: this used to be a `Date` deadline re-checked when the work item fired, but the
    /// work item runs on the uptime clock (`DispatchTime`) and `Date` is the NTP-slewed wall
    /// clock, so the item could fire a hair before `Date()` reached the deadline — the check
    /// then said "still bumped", nothing else was scheduled, and the screen stayed lit until
    /// the next move re-ran the same race. The user saw it as the screen never turning off.
    private var bumpActive = false
    private var bumpExpiryItem: DispatchWorkItem?

    /// How long one cube move keeps the screen awake. The user turns the cube and then *reads* —
    /// a scramble, a case, a reconstruction — with no further moves and no touches, so this must
    /// outlast a glance; but iOS's own Auto-Lock countdown only starts once the flag drops, so
    /// the real lit time is this PLUS the system setting. 180 s (Aug 2026) therefore read as
    /// "always on"; the user asked for 30 s (Sept 2026). 10 s was the original solve-only value.
    private let bumpDuration: TimeInterval = 30

    func hold(_ id: String) {
        holds.insert(id)
        apply()
    }

    func release(_ id: String) {
        holds.remove(id)
        apply()
    }

    func bump() {
        bumpActive = true
        bumpExpiryItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.bumpActive = false
            self?.apply()
        }
        bumpExpiryItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + bumpDuration, execute: item)
        apply()
    }

    /// Drops any unexpired bump. Called when the app leaves the foreground: the expiry work item
    /// can't fire while the process is suspended, so without this the flag would still be set
    /// from a move made minutes ago when the user comes back.
    func clearBump() {
        bumpActive = false
        bumpExpiryItem?.cancel()
        bumpExpiryItem = nil
        apply()
    }

    /// Re-asserts the flag from the current holds/bump. iOS does not guarantee an app's
    /// `isIdleTimerDisabled` survives a background round trip, so the foreground transition
    /// re-applies rather than assuming.
    func reapply() {
        apply()
    }

    /// Last value written, so the diagnostics log records transitions only — `apply()` runs on
    /// every move, and a line per move would bury everything else in the ring.
    private var lastApplied: Bool?

    private func apply() {
        let keepAwake = !holds.isEmpty || bumpActive
        UIApplication.shared.isIdleTimerDisabled = keepAwake
        guard keepAwake != lastApplied else { return }
        lastApplied = keepAwake
        // Event level so it reaches an exported log: "the screen never sleeps" is otherwise
        // impossible to tell apart from iOS's own Auto-Lock countdown, which only STARTS here.
        if keepAwake {
            let reasons = holds.sorted() + (bumpActive ? ["cube move"] : [])
            DebugLog.event("Screen: kept awake (\(reasons.joined(separator: ", ")))")
        } else {
            DebugLog.event("Screen: released — iOS Auto-Lock countdown starts now")
        }
    }
}
