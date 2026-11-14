import SwiftUI

/// Owns the app's single `BluetoothManager` **without observing it**.
///
/// Held directly as `@StateObject`, the manager's per-packet `objectWillChange` re-ran
/// `ContentView.body` — which re-creates all five tab view structs (including
/// `TrainingMenuView`, whose `@State` defaults generate every LTCT/twist case table and both
/// 552-pair selection sets in `init`) and re-evaluates every live tab's body, since a TabView
/// keeps the off-screen tabs alive. Measured on the iOS 26 simulator with the Train tab up:
/// ~1.6 ms of `ContentView.body` plus ~2.3 ms of `TrainingMenuView.body` *per packet*, for a
/// view that reads nothing off the manager at all. The box never publishes, so the views that
/// genuinely need live connection state keep observing it themselves through the environment
/// (`ConnectView`, `ConnectionWarningSection`, the Solve tab) — the same split
/// `TrainingMenuView` and `StatsView` already make by holding it as a plain `let`.
private final class BluetoothBox: ObservableObject {
    let manager = BluetoothManager()
}

struct ContentView: View {
    @StateObject private var bluetoothBox = BluetoothBox()
    private var bluetooth: BluetoothManager { bluetoothBox.manager }
    @StateObject private var storage   = TimesStorage.shared
    @StateObject private var solveStorage = SolveTimesStorage.shared
    @StateObject private var solveHolder = SolveViewModelHolder()

    @ObservedObject private var settings = AppSettings.shared
    @Environment(\.scenePhase) private var scenePhase

    private enum Tab: Int { case connect, train, solve, stats, settings }
    @State private var selectedTab: Tab = .connect

    /// While a solve attempt is underway (hold → memo/exec → pending DNF-recovery) the tab bar
    /// is locked to the Solve tab: any attempt to switch away is ignored so a stray tab tap
    /// can't silently abandon the solve.
    private var tabSelection: Binding<Tab> {
        Binding(
            get: { selectedTab },
            set: { newValue in
                if solveHolder.viewModel?.isSolveInProgress == true { return }
                // A TabView keeps off-screen tabs alive, so a text field left focused in one
                // (the lettering editor's hidden keystroke field, the memo dictionary) stays
                // first responder across the switch, and its keyboard inset shoves the
                // destination tab's layout up. Drop the keyboard before the switch lands.
                if newValue != selectedTab {
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                                    to: nil, from: nil, for: nil)
                }
                selectedTab = newValue
            }
        )
    }

    var body: some View {
        TabView(selection: tabSelection) {
            ConnectView()
                .tabItem {
                    // Custom wifi-fan-with-a-cube glyph — "cube.fill" read as a duplicate
                    // of the Solve tab's "cube" (see ConnectTabIcon).
                    Label {
                        Text("Connect")
                    } icon: {
                        Image(uiImage: ConnectTabIcon.image)
                            .renderingMode(.template)
                    }
                }
                .tag(Tab.connect)

            TrainingMenuView(bluetooth: bluetooth)
                .tabItem {
                    Label("Train", systemImage: "brain.head.profile")
                }
                .tag(Tab.train)

            SolveView(holder: solveHolder)
                .tabItem {
                    Label("Solve", systemImage: "cube")
                }
                .tag(Tab.solve)

            StatsView(bluetooth: bluetooth)
                .tabItem {
                    Label("Stats", systemImage: "chart.bar.fill")
                }
                .tag(Tab.stats)

            SettingsView()
                .tabItem {
                    Label("Settings", systemImage: "gearshape.fill")
                }
                .tag(Tab.settings)
        }
        .environmentObject(bluetooth)
        .environmentObject(storage)
        .environmentObject(solveStorage)
        .tint(.orange)
        // First launch on a device with no stored settings: ask for the buffers, orientation and
        // lettering before anything gets recorded under the wrong ones.
        .fullScreenCover(isPresented: Binding(get: { !settings.hasCompletedOnboarding },
                                              set: { if !$0 { settings.hasCompletedOnboarding = true } })) {
            OnboardingView()
        }
        // Wake-on-move, app-wide. Every screen here is read with both hands on a cube, so
        // iOS's "no touches = nobody's there" assumption is exactly wrong — but the fix is a
        // move-driven wake, not the unconditional foreground hold this used to take (which
        // kept the display lit while the user was reading the stats tab with the cube on the
        // desk). A turn buys `ScreenWakeManager.bumpDuration`; the one activity that must not
        // dim on a *still* cube (a running solve attempt — memo) takes its own hold on top,
        // and ScreenWakeManager ORs the two.
        //
        // Safe to attach here despite `ContentView` deliberately not observing `bluetooth`
        // (see BluetoothBox): `onReceive` touches no @State, so this fires per move without
        // re-evaluating the body.
        .onReceive(bluetooth.movePublisher) { _ in ScreenWakeManager.shared.bump() }
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                ScreenWakeManager.shared.reapply()
            } else {
                ScreenWakeManager.shared.clearBump()
            }
        }
        .onAppear {
            guard solveHolder.viewModel == nil else { return }
            // Created synchronously — its init never touches the solver (scrambles come from
            // the disk-persisted pool, or arrive async from the background generation it kicks
            // off), so the Solve tab is usable immediately. The one-time solver table build
            // still runs here in the background so pool refills don't pay it later.
            solveHolder.viewModel = SolveSessionViewModel(bluetooth: bluetooth, storage: solveStorage)
            // `.utility`, NOT `.userInitiated`: nothing on screen waits for this. The pool it
            // feeds is persisted across launches and `requestScramble` pops from it instantly;
            // the refill chain that actually needs the tables is itself `.utility`, and the one
            // path where the user IS waiting (an empty pool in `nextScramble`) keeps its own
            // `.userInitiated` warm-up. Measured in a Debug simulator build the table build runs
            // **12.3 s** (~0.5 s in Release) — a core pegged at just-below-UI priority for that
            // long at launch, for a prefetch, is the wrong trade on a phone.
            Task.detached(priority: .utility) {
                CubeSolver.warmUp()
            }
            Task.detached(priority: .utility) {
                AlgDatabase.warmUp()
            }
        }
    }
}

#Preview {
    ContentView()
}
