import SwiftUI

@main
struct BLDTrainerApp: App {
    // NOTE: no startup self-test here. `SolveScrambleGenerator.runSelfTest` used to run on every
    // DEBUG launch (120 solver searches) — it monopolized the Swift-concurrency thread pool for
    // minutes, starving e.g. the solve-stats graph computation ("no data" panes). Call it
    // manually if the scramble pipeline changes.
    var body: some Scene {
        WindowGroup {
            RootView()
        }
    }
}
