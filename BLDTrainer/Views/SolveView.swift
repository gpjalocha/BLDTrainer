import SwiftUI
import UIKit

struct SolveView: View {
    @EnvironmentObject var bluetooth: BluetoothManager
    @ObservedObject var holder: SolveViewModelHolder

    var body: some View {
        VStack(spacing: 0) {
            if let vm = holder.viewModel {
                // Scramble-progress tracking is NOT started/stopped here on appear/disappear —
                // the view model subscribes once in its init. Re-subscribing on tab re-entry
                // flipped the movePublisher delivery order behind the DNF-recovery watcher
                // (see subscribeScrambleProgressTracking()), causing a bogus "Fix:" after DNFs.
                SolveContentView(vm: vm, bluetooth: bluetooth)
            } else {
                CubeLoadingView(label: "Preparing solver…")
            }
        }
        // No idle-timer cleanup here: ScreenWakeManager owns the flag, and the move bump
        // expires on its own — writing `false` directly would clobber other tabs' holds.
    }
}

private struct SolveContentView: View {
    @ObservedObject var vm: SolveSessionViewModel
    @ObservedObject var bluetooth: BluetoothManager

    // Horizontal pager: -1 = times table (left), 0 = scramble/timer, 1 = analysis (right)
    @State private var currentPage = 0
    @State private var dragOffset: CGFloat = 0
    // Inner pager of the idle stats table: two pages of 3 stat columns each, in the
    // user-arranged `statFieldOrder`. Persists across solves so a user watching page 1
    // keeps seeing it.
    @State private var statsTablePage = 0
    @State private var statsTableDrag: CGFloat = 0
    @State private var statsTableWidth: CGFloat = 0
    // Tapped stat column — shows its density chart between the table and the scramble.
    @State private var selectedStatField: SolveSessionViewModel.SolveStatField?
    // User-arranged order of the 6 stat columns: order[0..<3] = table page 0, [3..<6] = page 1.
    @State private var statFieldOrder = SolveContentView.loadStatFieldOrder()
    // Long-press column reordering (see statsTableGesture).
    @State private var reorderField: SolveSessionViewModel.SolveStatField?
    @State private var reorderOffsetX: CGFloat = 0
    @State private var reorderPickupBaseX: CGFloat = 0
    @State private var reorderPickupItem: DispatchWorkItem?
    @State private var statsSwipeActive = false
    @State private var statsPressLocation: CGPoint?
    @State private var lastReorderPageFlip = Date.distantPast
    // Still observed with the stats-graphs page disabled: the idle stats table reads storage
    // entries via vm.statDisplay, and deleting solves elsewhere must refresh it.
    @ObservedObject private var solveStorage = SolveTimesStorage.shared

    // Hold-to-arm, measured from touch-down: nothing happens for `settleDuration` (the scramble
    // stays on screen), then the timer appears on yellow (.holding), then it turns green
    // (.armed, releasing starts) at `armHoldDuration` — so a quick tap or the start of a swipe
    // (e.g. over to the analysis page) never starts it, and never flashes the timer either.
    private static let armHoldDuration: TimeInterval = 0.4
    // Settle window before the timer is shown at all. A swipe has travelled past
    // `settleMoveTolerance` by now, so it goes straight to the next page with no yellow flash.
    private static let settleDuration: TimeInterval = 0.2
    // Horizontal travel (in pt, with 1.5× horizontal dominance) that cancels the press during
    // the settle window. Much tighter than armHoldMoveTolerance because a real swipe has to be
    // caught before the timer shows; the dominance requirement is what keeps the ~20–40 pt
    // non-dominant jump of a finger settling onto the glass from cancelling a genuine hold.
    private static let settleMoveTolerance: CGFloat = 20
    // Movement (in pt) tolerated before a press is treated as a drag/swipe rather than a hold.
    // Kept generous because laying the rest of the finger down after the tip touches shifts the
    // reported touch centroid by ~20pt in one jump — that settling must NOT cancel the hold. A
    // real page swipe still has to travel 50pt (endPageSwipeIfNeeded) to commit, so raising this
    // doesn't make accidental page changes any easier.
    private static let armHoldMoveTolerance: CGFloat = 250
    // Horizontal travel that latches a press into a page swipe (with 1.5× horizontal
    // dominance). Deliberately well below armHoldMoveTolerance so pages start following the
    // finger early — a settling finger jumps ~20–40 pt with no horizontal dominance, so this
    // can't misfire and cancel a hold that the 150 pt tolerance would have kept alive.
    private static let pageSwipeStartThreshold: CGFloat = 270
    @State private var armWorkItem: DispatchWorkItem?
    @State private var settleWorkItem: DispatchWorkItem?
    // Set when the settle window elapses without the press being cancelled — the timer may show.
    @State private var settleElapsed = false
    // Latched once a press is recognized as a page swipe — the rest of the touch tracks the
    // finger 1:1 instead of re-testing the threshold on every change.
    @State private var pageSwipeLatched = false
    // Once the finger has moved past tolerance, the whole press is a navigation gesture —
    // don't re-schedule an arm even if it comes back to rest. Reset on finger lift.
    @State private var holdCancelled = false
    // True while the finger is scrubbing the analysis page's execution graph. The graph's
    // scrub drag and the page-level swipe are simultaneous gestures, so without this flag a
    // horizontal scrub would also swipe back to the scramble page.
    @State private var analysisScrubbing = false
    // Shown when the hold-to-arm delay elapses with no cube connected — the point where the
    // timer would have turned green, so the user learns why it never will.
    @State private var showNoCubeAlert = false
    // Fluency column's (?) explainer sheet — opened from the stats table's own gesture (a
    // Button there would fight the table's minimumDistance-0 drag), see statsTableGesture.
    @State private var showFluencyInfo = false
    // Last-solve edit confirmations (delete / flip DNF).
    @State private var showDeleteLastConfirm = false
    @State private var showDNFLastConfirm = false
    // Frames of the two last-solve buttons, in the scramble area's coordinate space. The
    // hold-to-arm gesture covers this area with a minimumDistance-0 drag, which would swallow a
    // Button's taps — so the buttons are plain views and the gesture hit-tests these rects
    // itself (same pattern the stats table uses for its columns).
    @State private var deleteButtonFrame: CGRect = .zero
    @State private var dnfButtonFrame: CGRect = .zero
    // Which last-solve button the current press started on, if any — the press then does
    // nothing else (no hold, no arm) and fires that button's confirmation on release.
    @State private var pressedLastSolveButton: LastSolveButton?

    private enum LastSolveButton { case delete, dnf }

    /// Coordinate space the hold gesture and the last-solve button frames are both measured in.
    private static let scrambleAreaSpace = "solveScrambleArea"

    private var isScrambledCorrectly: Bool {
        vm.phase == .idle && vm.isScrambledCorrectly
    }

    var body: some View {
        VStack(spacing: 0) {
            // Solve-type picker belongs to the scramble/timer page only — it pages away
            // (with the freed space going to the graphs/analysis pages) when swiping sideways.
            if currentPage == 0 {
                Picker("Type", selection: Binding(
                    get: { vm.solveType },
                    set: { vm.setSolveType($0); StatsNavContext.last = .solve($0) }
                )) {
                    ForEach(SolveType.allCases) { type in
                        Text(type.label).tag(type)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.top, 8)
                .disabled(vm.phase != .idle)
            }

            Spacer(minLength: 0)

            // The timer zone stays in the hierarchy under the result screen, hidden, instead of
            // being swapped out for it. Swapped out, everything it holds — the new solve's
            // analysis page (blddb lookups per row + the 3D player's schedule build, both on
            // main), the times table, the stats table's invalidated caches — was built from
            // scratch the moment the cube read solved, a visible ~0.5 s freeze between the
            // last fixing turn and the next scramble. Kept alive, all of that is built while
            // the result screen is up, and leaving it only flips the opacity.
            ZStack {
                timerZone
                    .opacity(vm.phase == .result ? 0 : 1)
                    .allowsHitTesting(vm.phase != .result)
                    .accessibilityHidden(vm.phase == .result)
                if vm.phase == .result {
                    resultView.padding(.vertical, 16)
                }
            }

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Hardware-keyboard spacebar (Mac / iPad with keyboard): space-down/space-up mirror the
        // touch gesture's finger-down/finger-up exactly, so the same hold-to-arm flow applies.
        // UIKit presses (not .onKeyPress/.keyboardShortcut) because those need SwiftUI focus,
        // which is unreliable in an iOS app running on the Mac — and neither reports key-up.
        .background(
            SpaceKeyCatcher(onDown: spaceKeyDown, onUp: spaceKeyUp, onOtherKey: otherKeyDown)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
        )
        // A second finger touching down kills timerHoldGesture WITHOUT an onEnded, so an
        // armed (green) timer stayed green forever after both fingers lifted. This watches
        // raw touches window-wide and finishes what onEnded would have done once the last
        // finger is up (see handleAllTouchesLifted).
        .background(
            AllTouchesUpCatcher(onAllTouchesUp: handleAllTouchesLifted)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
        )
        // Hiding the bar outright, not just rejecting the selection binding: ContentView's
        // rejecting binding is the model-level guard, but the tab bar still consumes the tap
        // and (depending on the SwiftUI version) can move its own selection ahead of the
        // binding it then fails to write. With no bar on screen mid-attempt there is nothing
        // to tap, and the timer gets the full height. Applied here rather than in ContentView
        // because this view already observes the phase.
        .toolbar(vm.isSolveInProgress ? .hidden : .visible, for: .tabBar)
        .onAppear {
            vm.handleTabDidAppear()
            StatsNavContext.last = .solve(vm.solveType)
        }
        .onDisappear { vm.handleTabDidDisappear() }
        // The U'4 cube gesture asks for the same confirmation the trash button does.
        .onChange(of: vm.deleteLastSolveRequest) { requested in
            guard requested else { return }
            vm.deleteLastSolveRequest = false
            showDeleteLastConfirm = true
        }
        .onReceive(bluetooth.movePublisher) { _ in vm.handleScreenWake() }
        // Reset to scramble page when we leave idle
        .onChange(of: vm.phase) { phase in
            if phase != .idle && phase != .holding {
                withAnimation { currentPage = 0; dragOffset = 0 }
                analysisScrubbing = false
            }
        }
        // Deleting the last solve drops its analysis, so the analysis page stops existing —
        // without this the pager would sit on a now-blank page 1. Only page 1: the times table
        // (-1) is always there, and yanking the user off it because they deleted a solve while
        // reading it would be the opposite of helpful.
        .onChange(of: vm.lastAnalysis.isEmpty) { isEmpty in
            if isEmpty, currentPage == 1 {
                withAnimation { currentPage = 0; dragOffset = 0 }
            }
        }
        .alert("No Cube Connected", isPresented: $showNoCubeAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("No cube connected. Go to Connect tab first.")
        }
        .sheet(isPresented: $showFluencyInfo) {
            FluencyInfoView()
        }
        .confirmationDialog("Remove last solve?",
                            isPresented: $showDeleteLastConfirm,
                            titleVisibility: .visible) {
            Button("Remove", role: .destructive) { vm.deleteLastSolve() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(vm.lastSolveSummary.map { "This permanently deletes \($0)." } ?? "")
        }
        .confirmationDialog(vm.lastSolveIsDNF ? "Mark last solve as solved?"
                                              : "Mark last solve as DNF?",
                            isPresented: $showDNFLastConfirm,
                            titleVisibility: .visible) {
            if vm.lastSolveIsDNF {
                Button("Mark as Solved") { vm.setLastSolveDNF(false) }
            } else {
                Button("Mark as DNF", role: .destructive) { vm.setLastSolveDNF(true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(vm.lastSolveSummary.map {
                vm.lastSolveIsDNF ? "\($0) will count as a successful solve."
                                  : "\($0) will be recorded as a DNF."
            } ?? "")
        }
    }

    /// The last solve's result and the two edit actions for it, shown under the scramble: the
    /// time (or `DNF(total/memo)`) on the left, then a joined trash / DNF pair.
    ///
    /// The buttons are plain views, not `Button`s — this sits inside the hold-to-arm gesture's
    /// area, whose minimumDistance-0 drag would swallow their taps — so they report their frames
    /// and `timerHoldGesture` hit-tests them (see `pressedLastSolveButton`).
    private var lastSolveActions: some View {
        HStack(spacing: 12) {
            if let label = vm.lastSolveLabel {
                // Deliberately NOT the running timer's seven-segment face (tried and reverted —
                // the digital look didn't read well at this size). A plain large font, digits
                // monospaced so the readout doesn't jitter as times change; a DNF turns the
                // whole readout red, a successful solve reads in the plain foreground color.
                Text(label)
                    .font(.title3.monospacedDigit())
                    .foregroundColor(vm.lastSolveIsDNF ? .red : .primary)
                    // The trash/DNF buttons next to it are fixed-width, so this Text is the one
                    // the layout squeezes — the long `DNF(12.34/5.67)` form shrinks rather than
                    // truncating on the narrowest phones.
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }

            HStack(spacing: 0) {
                // Each button carries the cube gesture that does the same thing — they are
                // only worth having if the user knows they exist (see
                // `SolveSessionViewModel.handleShortcutGesture`).
                VStack(spacing: 0) {
                    Image(systemName: "trash")
                        .font(.footnote)
                    Text(MoveShortcut.uPrimeQuadLabel)
                        .font(.system(size: 8, design: .monospaced))
                }
                .foregroundColor(.red)
                .frame(width: 52, height: 34)
                .background(frameReporter { deleteButtonFrame = $0 })
                .background(pressHighlight(.delete))

                Rectangle()
                    .fill(Color.secondary.opacity(0.35))
                    .frame(width: 1, height: 24)

                // Already a DNF: the button now *undoes* it, so it drops the red destructive
                // look and reads as a neutral action.
                VStack(spacing: 0) {
                    Text("DNF")
                        .font(.caption.bold())
                    Text(MoveShortcut.uQuadLabel)
                        .font(.system(size: 8, design: .monospaced))
                }
                .foregroundColor(vm.lastSolveIsDNF ? .secondary : .red)
                .frame(width: 52, height: 34)
                .background(frameReporter { dnfButtonFrame = $0 })
                .background(pressHighlight(.dnf))
            }
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.secondary.opacity(0.4), lineWidth: 0.5)
            )
        }
    }

    /// Reports a subview's frame in the scramble area's coordinate space.
    private func frameReporter(_ store: @escaping (CGRect) -> Void) -> some View {
        GeometryReader { geo in
            let frame = geo.frame(in: .named(Self.scrambleAreaSpace))
            Color.clear
                .onAppear { store(frame) }
                .onChange(of: frame) { store($0) }
        }
    }

    /// Pressed-state fill, standing in for the highlight a real Button would give.
    private func pressHighlight(_ button: LastSolveButton) -> some View {
        RoundedRectangle(cornerRadius: 8)
            .fill(Color.secondary.opacity(pressedLastSolveButton == button ? 0.2 : 0))
    }

    /// The last-solve button under a touch, if any.
    private func lastSolveButton(at location: CGPoint) -> LastSolveButton? {
        if deleteButtonFrame.contains(location) { return .delete }
        if dnfButtonFrame.contains(location) { return .dnf }
        return nil
    }

    // Idle stats table: one row per stat kind (time, mo3, ao5, ao12); one column group per stat
    // field, split into current/best sub-columns and separated by thick vertical rules. Lives on
    // the scramble page only, so it pages away together with the scramble when swiping to the
    // graphs/analysis pages — and is itself a two-page horizontal pager over the user-ordered
    // 6 stat columns (3 per page, edge chevron hinting at the other page). It owns its own
    // gesture (the hold-to-arm gesture covers only the area below it): a horizontal drag pages,
    // a tap on a column toggles its density chart, and a long-press picks the column up to drag
    // it into a new slot — hovering at the table edge flips the page, so columns can move
    // between the two pages. The order persists in UserDefaults.
    private typealias StatField = SolveSessionViewModel.SolveStatField

    private static let statFieldOrderKey = "solveStatFieldOrder"
    private static let defaultStatFieldOrder: [StatField] =
        [.memo, .exec, .total, .tps, .execPerAlg, .fluency]

    private static func loadStatFieldOrder() -> [StatField] {
        guard let raw = UserDefaults.standard.stringArray(forKey: statFieldOrderKey) else {
            return defaultStatFieldOrder
        }
        let fields = raw.compactMap(StatField.init(rawValue:))
        // Accept only a full permutation of the 6 fields — anything else falls back.
        return fields.count == defaultStatFieldOrder.count && Set(fields).count == fields.count
            ? fields : defaultStatFieldOrder
    }

    // Fixed row heights so the label column and the six independently laid-out stat columns
    // stay row-aligned.
    private static let statLabelWidth: CGFloat = 40   // must fit "mo100" in caption2 untruncated
    private static let statHeaderRowHeight: CGFloat = 13
    private static let statSubHeaderRowHeight: CGFloat = 11
    private static let statValueRowHeight: CGFloat = 16
    private static let statRowSpacing: CGFloat = 5
    private static let statSeparatorWidth: CGFloat = 2
    private static let statsInnerPadding: CGFloat = 8

    private var statsBar: some View {
        // The row-label column sits OUTSIDE the paged ZStack so it stays frozen while the
        // stat columns swipe; pages therefore stride by `statsPagedWidth`, not the full
        // table width.
        HStack(spacing: 0) {
            statLabelColumn
            ZStack {
                statsPage(0)
                    .offset(x: statsPageOffset(0))
                statsPage(1)
                    .offset(x: statsPageOffset(1))
                    // Until the width is measured both pages would sit at offset 0 — keep page 1
                    // invisible for that first layout pass instead of overlapping page 0.
                    .opacity(statsTableWidth > 0 ? 1 : 0)
            }
            // Pages sliding mid-swipe must clip at the paged area's edge, not the table's —
            // otherwise they'd cover the frozen label column.
            .clipped()
        }
        .padding(.vertical, 8)
        .padding(.horizontal, Self.statsInnerPadding)
        // The column separators are shapes, i.e. vertically greedy — without pinning the
        // table to its ideal height they'd stretch it to fill the page's spare space.
        .fixedSize(horizontal: false, vertical: true)
        .background(GeometryReader { geo in
            Color.clear
                .onAppear { statsTableWidth = geo.size.width }
                .onChange(of: geo.size.width) { statsTableWidth = $0 }
        })
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.secondary.opacity(0.4), lineWidth: 0.5)
        )
        .overlay(alignment: statsTablePage == 0 ? .trailing : .leading) {
            Image(systemName: statsTablePage == 0 ? "chevron.compact.right" : "chevron.compact.left")
                .font(.caption)
                .foregroundColor(.secondary)
                .padding(.horizontal, 2)
        }
        .contentShape(Rectangle())
        .gesture(statsTableGesture)
        .padding(.horizontal, 12)
        .padding(.top, 8)
    }

    /// Width of the paged area — the stat columns without the frozen label column. This is the
    /// page stride: a page must move exactly this far for the next one to land in place.
    private var statsPagedWidth: CGFloat {
        max(0, statsTableWidth - 2 * Self.statsInnerPadding - Self.statLabelWidth)
    }

    private func statsPageOffset(_ page: Int) -> CGFloat {
        CGFloat(page - statsTablePage) * statsPagedWidth + statsTableDrag
    }

    private func statsPage(_ page: Int) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(statFieldOrder[(page * 3)..<(page * 3 + 3)].enumerated()),
                    id: \.element) { slot, field in
                if slot > 0 {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(Color.secondary.opacity(0.35))
                        .frame(width: Self.statSeparatorWidth)
                        .padding(.vertical, 2)
                }
                statColumn(field)
            }
        }
    }

    private var statLabelColumn: some View {
        VStack(spacing: Self.statRowSpacing) {
            Color.clear.frame(height: Self.statHeaderRowHeight)
            Color.clear.frame(height: Self.statSubHeaderRowHeight)
            Divider()
            ForEach(SolveSessionViewModel.SolveStatKind.allCases, id: \.self) { kind in
                Text(kind.label)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: Self.statValueRowHeight)
            }
        }
        .frame(width: Self.statLabelWidth)
    }

    private func statColumn(_ field: StatField) -> some View {
        VStack(spacing: Self.statRowSpacing) {
            statGroupHeader(field.title, info: field == .fluency)
                .frame(height: Self.statHeaderRowHeight)
            HStack(spacing: 2) {
                statSubHeader("current")
                statSubHeader("best")
            }
            .frame(height: Self.statSubHeaderRowHeight)
            Divider()
            ForEach(SolveSessionViewModel.SolveStatKind.allCases, id: \.self) { kind in
                let display = vm.statDisplay(kind: kind, field: field)
                HStack(spacing: 2) {
                    currentStatCell(display.current, kind: kind, field: field)
                    statCell(display.best, dimmed: true)
                }
                .frame(height: Self.statValueRowHeight)
            }
        }
        .frame(maxWidth: .infinity)
        .background(
            // Lifted-card look while this column is being drag-reordered.
            RoundedRectangle(cornerRadius: 6)
                .fill(Color(.systemBackground))
                .shadow(color: .black.opacity(0.3), radius: 3)
                .padding(-3)
                .opacity(reorderField == field ? 1 : 0)
        )
        .overlay(
            // Highlight for the column whose density chart is showing.
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color.accentColor, lineWidth: 1.5)
                .padding(-2)
                .opacity(selectedStatField == field ? 1 : 0)
        )
        .offset(x: reorderField == field ? reorderOffsetX : 0)
        .zIndex(reorderField == field ? 1 : 0)
    }

    /// `info: true` draws a (?) glyph after the title. It's not a Button — the table's
    /// minimumDistance-0 drag owns every touch here — so the tap is recognized in
    /// `statsTableGesture` by hit-testing the header row (see `isHeaderRow`).
    private func statGroupHeader(_ text: String, info: Bool = false) -> some View {
        HStack(spacing: 2) {
            Text(text)
            if info {
                Image(systemName: "questionmark.circle")
                    .font(.system(size: 9))
            }
        }
        .font(.caption2.bold())
        .foregroundColor(.secondary)
        .frame(maxWidth: .infinity)
    }

    /// True for a y position inside the column-title row of the stats table (its top padding
    /// plus the header row's height).
    private func isHeaderRow(_ y: CGFloat) -> Bool {
        y >= 0 && y <= 8 + Self.statHeaderRowHeight + 4
    }

    private func statSubHeader(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 9))
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity)
    }

    // MARK: Stats-table gesture (page swipe / tap-to-select / long-press reorder)

    /// One gesture for the whole table. A drag past ~12 pt cancels the pending long-press
    /// pickup and, if horizontal, becomes a page swipe; releasing with the finger (nearly)
    /// still is a tap, toggling the pressed column's density chart; holding still for 0.35 s
    /// picks the column up for reordering.
    private var statsTableGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if reorderField != nil {
                    updateReorderDrag(value)
                    return
                }
                if statsPressLocation == nil {
                    statsPressLocation = value.startLocation
                    scheduleReorderPickup(at: value.startLocation)
                }
                let dx = value.translation.width
                let dy = value.translation.height
                if !statsSwipeActive && (abs(dx) > 12 || abs(dy) > 12) {
                    cancelReorderPickup()
                    if abs(dx) > abs(dy) * 1.5 { statsSwipeActive = true }
                }
                if statsSwipeActive { statsTableDrag = dx }
            }
            .onEnded { value in
                cancelReorderPickup()
                let wasSwipe = statsSwipeActive
                statsPressLocation = nil
                statsSwipeActive = false

                if reorderField != nil {
                    endReorderDrag()
                    return
                }
                if wasSwipe {
                    let dx = value.translation.width
                    var page = statsTablePage
                    if abs(dx) > 40 && abs(dx) > abs(value.translation.height) * 1.5 {
                        page += dx < 0 ? 1 : -1
                    }
                    withAnimation(.easeOut(duration: 0.2)) {
                        statsTablePage = min(max(page, 0), 1)
                        statsTableDrag = 0
                    }
                    return
                }
                guard abs(value.translation.width) < 12, abs(value.translation.height) < 12,
                      let field = statField(at: value.startLocation) else { return }
                // Tapping the Fluency title (its (?) glyph row) explains the stat instead of
                // toggling the density chart.
                if field == .fluency, isHeaderRow(value.startLocation.y) {
                    showFluencyInfo = true
                    return
                }
                withAnimation(.easeOut(duration: 0.25)) {
                    selectedStatField = selectedStatField == field ? nil : field
                }
            }
    }

    private func scheduleReorderPickup(at location: CGPoint) {
        let item = DispatchWorkItem {
            guard !statsSwipeActive, reorderField == nil,
                  let field = statField(at: location),
                  let idx = statFieldOrder.firstIndex(of: field) else { return }
            reorderPickupBaseX = columnBaseX(globalIndex: idx)
            reorderOffsetX = 0
            withAnimation(.easeOut(duration: 0.15)) { reorderField = field }
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        }
        reorderPickupItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: item)
    }

    private func cancelReorderPickup() {
        reorderPickupItem?.cancel()
        reorderPickupItem = nil
    }

    /// Equal width of one stat column group (3 per page, after the label column and separators).
    private var statColumnWidth: CGFloat {
        max(1, (statsTableWidth - 2 * Self.statsInnerPadding - Self.statLabelWidth
                - 2 * Self.statSeparatorWidth) / 3)
    }

    /// Slot (0–2) within the visible page for an x position in the table's coordinate space.
    private func statSlot(atX x: CGFloat) -> Int {
        let origin = Self.statsInnerPadding + Self.statLabelWidth
        let span = statColumnWidth + Self.statSeparatorWidth
        return min(max(Int((x - origin) / span), 0), 2)
    }

    /// The stat column under a touch location, nil for the row-label column / before layout.
    private func statField(at location: CGPoint) -> StatField? {
        guard statsTableWidth > 0,
              location.x >= Self.statsInnerPadding + Self.statLabelWidth else { return nil }
        let idx = statsTablePage * 3 + statSlot(atX: location.x)
        return statFieldOrder.indices.contains(idx) ? statFieldOrder[idx] : nil
    }

    /// A column's resting left edge in the table's coordinate space, given the visible page —
    /// columns on the other page sit off-screen by ±statsPagedWidth (the page stride).
    private func columnBaseX(globalIndex: Int) -> CGFloat {
        let pageOffset = CGFloat(globalIndex / 3 - statsTablePage) * statsPagedWidth
        return pageOffset + Self.statsInnerPadding + Self.statLabelWidth
            + CGFloat(globalIndex % 3) * (statColumnWidth + Self.statSeparatorWidth)
    }

    private func updateReorderDrag(_ value: DragGesture.Value) {
        guard let field = reorderField, var idx = statFieldOrder.firstIndex(of: field) else { return }

        // Hovering at the table edge flips to the other page, carrying the dragged column
        // across (debounced so it doesn't immediately bounce back).
        if Date().timeIntervalSince(lastReorderPageFlip) > 0.5 {
            if statsTablePage == 0, value.location.x > statsTableWidth - 12 {
                flipPageDuringReorder(to: 1, movingFrom: idx, toIndex: 3)
            } else if statsTablePage == 1, value.location.x < 12 {
                flipPageDuringReorder(to: 0, movingFrom: idx, toIndex: 2)
            }
            idx = statFieldOrder.firstIndex(of: field) ?? idx
        }

        // Reorder within the visible page as the finger crosses slot boundaries.
        let target = statsTablePage * 3 + statSlot(atX: value.location.x)
        if target != idx, statFieldOrder.indices.contains(target) {
            withAnimation(.easeOut(duration: 0.15)) {
                statFieldOrder.move(fromOffsets: IndexSet(integer: idx),
                                    toOffset: target > idx ? target + 1 : target)
            }
            idx = target
        }
        // Keep the lifted column under the finger: its natural (layout) position may have
        // just changed, so the offset is finger-anchored minus the current resting position.
        reorderOffsetX = reorderPickupBaseX + value.translation.width - columnBaseX(globalIndex: idx)
    }

    private func flipPageDuringReorder(to page: Int, movingFrom idx: Int, toIndex target: Int) {
        lastReorderPageFlip = Date()
        withAnimation(.easeOut(duration: 0.25)) {
            statsTablePage = page
            statFieldOrder.move(fromOffsets: IndexSet(integer: idx),
                                toOffset: target > idx ? target + 1 : target)
        }
    }

    private func endReorderDrag() {
        let field = reorderField
        withAnimation(.easeOut(duration: 0.2)) { reorderOffsetX = 0 }
        // Keep the lifted styling until the settle animation lands, then drop it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            if reorderField == field { reorderField = nil }
        }
        UserDefaults.standard.set(statFieldOrder.map(\.rawValue), forKey: Self.statFieldOrderKey)
    }

    /// Current-column cell: colored by how the value ranks against history, and — right after
    /// a solve that set a new all-time best — briefly showing "PB!" before fading to the value.
    @ViewBuilder
    private func currentStatCell(_ cell: SolveSessionViewModel.StatCell,
                                 kind: SolveSessionViewModel.SolveStatKind,
                                 field: SolveSessionViewModel.SolveStatField) -> some View {
        if cell.isNewPB {
            PBFadeCell(finalText: cell.text, finalColor: tierColor(cell.tier)) {
                vm.consumePB(SolveSessionViewModel.PBKey(kind: kind, field: field))
            }
        } else {
            Text(cell.text)
                .font(.caption.monospacedDigit())
                .foregroundColor(tierColor(cell.tier))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity)
        }
    }

    private func tierColor(_ tier: SolveSessionViewModel.StatTier) -> Color {
        switch tier {
        case .none:   return .primary
        case .dnf:    return .red
        case .bottom: return .orange
        case .middle: return .yellow
        case .top:    return .green
        }
    }

    private func statCell(_ text: String, dimmed: Bool = false) -> some View {
        Text(text)
            .font(.caption.monospacedDigit())
            .foregroundColor(dimmed ? .secondary : .primary)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .frame(maxWidth: .infinity)
    }

    /// Renders `scrambleDisplay` as one `Text` built from per-token colored runs — green once a
    /// token's quarter-turns have all been physically performed, yellow for a correct-direction
    /// partial (e.g. one "L" turn done out of "L2"), default otherwise.
    private var styledScramble: Text {
        var result = Text("")
        for (index, token) in vm.scrambleDisplay.enumerated() {
            let state = vm.tokenStates.indices.contains(index) ? vm.tokenStates[index] : .pending
            result = result + Text(token).foregroundColor(color(for: state))
            if index < vm.scrambleDisplay.count - 1 {
                result = result + Text("  ")
            }
        }
        return result
    }

    private func color(for state: ScrambleTokenState) -> Color {
        switch state {
        case .matched: return .green
        case .partial: return .yellow
        case .pending: return .primary
        }
    }

    // MARK: - Tappable timer zone (kept separate from the picker so it doesn't steal touches)

    private var timerZone: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                // Times table page (-1, to the left). Like the analysis page it gets only the
                // swipe gesture (a real minimum distance), never the hold gesture: a
                // minimumDistance-0 drag over a scrolling table would swallow its scrolling,
                // and the same trick starved a UISegmentedControl of taps when the stats-graphs
                // page lived here.
                SolveTimesTableView(entries: solveStorage.entries(for: vm.solveType),
                                    solveType: vm.solveType)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .offset(x: -geo.size.width + pageOffset(width: geo.size.width))
                    .simultaneousGesture(pageSwipeGesture)

                // Scramble / timer page — the only page with the touch-down (hold-to-arm)
                // gesture, attached inside scramblePage below the stats table (which pages
                // horizontally with its own gesture instead)
                scramblePage
                    .frame(width: geo.size.width, height: geo.size.height)
                    .offset(x: pageOffset(width: geo.size.width))

                // Analysis page (to the right); simultaneous so its ScrollView keeps scrolling
                if !vm.lastAnalysis.isEmpty {
                    SolveAnalysisView(analysis: vm.lastAnalysis,
                                      scramble: vm.lastAnalysisScramble,
                                      memoTime: vm.lastMemoTime,
                                      moveTimes: vm.lastAnalysisMoveTimes,
                                      finishTime: vm.lastMemoTime + vm.lastSolveTime,
                                      isScrubbing: $analysisScrubbing,
                                      extraMoveIndices: vm.dnfMistakeHighlightIndices,
                                      bluetooth: bluetooth,
                                      solveID: vm.lastAnalysisEntryID,
                                      solveType: vm.solveType)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .offset(x: geo.size.width + pageOffset(width: geo.size.width))
                        .simultaneousGesture(pageSwipeGesture)
                }

                // Page indicator dots
                HStack(spacing: 6) {
                    ForEach(availablePages, id: \.self) { page in
                        Circle()
                            .fill(page == currentPage ? Color.primary : Color.secondary)
                            .frame(width: 6, height: 6)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .padding(.bottom, 8)
            }
            .clipped()
        }
    }

    /// Full touch-down gesture for the scramble page: hold-to-arm, stop-on-tap, and page swiping.
    private var timerHoldGesture: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.scrambleAreaSpace))
            .onChanged { value in
                let dx = value.translation.width
                let dy = value.translation.height
                // A press that began on one of the last-solve buttons is that button's tap and
                // nothing else — never a hold, an arm, or a page swipe.
                if pressedLastSolveButton != nil { return }
                if vm.phase == .idle, armWorkItem == nil, !pageSwipeLatched,
                   let button = lastSolveButton(at: value.startLocation) {
                    pressedLastSolveButton = button
                    return
                }
                if pageSwipeLatched {
                    dragOffset = dx
                    return
                }
                // Latch into a horizontal page swipe once the drag is clearly horizontal and no
                // timer is running. The initial catch-up is animated so the page doesn't teleport
                // by the recognition distance — from there it tracks the finger directly.
                if (vm.phase == .idle || vm.phase == .holding)
                    && abs(dx) > Self.pageSwipeStartThreshold && abs(dx) > abs(dy) * 1.5 {
                    pageSwipeLatched = true
                    cancelArmHold()
                    holdCancelled = true
                    vm.disarmIfNeeded()
                    withAnimation(.interactiveSpring(response: 0.2, dampingFraction: 0.9)) {
                        dragOffset = dx
                    }
                } else {
                    dragOffset = 0
                    switch vm.phase {
                    case .idle:
                        guard currentPage == 0, !holdCancelled else { break }
                        // Touch-down: start the settle clock, but show nothing yet — a swipe
                        // starting here must not flash the timer on its way to the next page.
                        if armWorkItem == nil { scheduleHoldTimers() }
                        if !settleElapsed {
                            // Still within the settle window: any dominant horizontal travel
                            // means this press is a swipe, not a hold.
                            if abs(dx) > Self.settleMoveTolerance && abs(dx) > abs(dy) * 1.5 {
                                cancelArmHold()
                                holdCancelled = true
                            }
                        } else if abs(dx) <= Self.armHoldMoveTolerance,
                                  abs(dy) <= Self.armHoldMoveTolerance {
                            // Settle window passed and the press is still a hold, but beginHold
                            // no-oped (cube wasn't scrambled yet) — keep retrying.
                            vm.beginHold()
                        }
                    case .holding:
                        if abs(dx) > Self.armHoldMoveTolerance || abs(dy) > Self.armHoldMoveTolerance {
                            cancelArmHold()
                            holdCancelled = true
                            vm.disarmIfNeeded()
                        }
                    default:
                        break
                    }
                }
            }
            .onEnded { value in
                if let button = pressedLastSolveButton {
                    pressedLastSolveButton = nil
                    // Only a tap counts: a drag off the button cancels it, like a real Button.
                    guard lastSolveButton(at: value.location) == button else { return }
                    switch button {
                    case .delete: showDeleteLastConfirm = true
                    case .dnf:    showDNFLastConfirm = true
                    }
                    return
                }
                let wasSwipe = pageSwipeLatched
                pageSwipeLatched = false
                cancelArmHold()
                holdCancelled = false

                if endPageSwipeIfNeeded(value, latchedFromHold: wasSwipe) {
                    vm.disarmIfNeeded()
                    return
                }
                // A latched swipe that fell back under the commit threshold has already
                // disarmed — it must not fall through to the timer actions below.
                if wasSwipe { return }

                switch vm.phase {
                case .holding:
                    vm.disarmIfNeeded()  // released before the hold completed — don't start
                case .armed:
                    vm.releaseTimer()
                case .memoizing, .solving:
                    vm.stopTimer()
                default:
                    break
                }
            }
    }

    /// Completion-of-record for a press whose DragGesture was killed by a second finger — the
    /// gesture then never fires onEnded, which used to park the phase on `.armed` (green) with
    /// no fingers on the glass, and could leave `holdCancelled`/`pageSwipeLatched`/a mid-swipe
    /// `dragOffset` stuck until some future press. Called (already deferred one main-queue hop,
    /// see AllTouchesUpCatcher) whenever the last touch anywhere in the window lifts: a press
    /// that ended normally has run its onEnded synchronously inside that touch event, so every
    /// step below is then a no-op — only a cancelled press has anything left to finish.
    private func handleAllTouchesLifted() {
        pressedLastSolveButton = nil
        pageSwipeLatched = false
        cancelArmHold()
        holdCancelled = false
        if dragOffset != 0 {
            withAnimation(.spring(response: 0.25, dampingFraction: 1)) { dragOffset = 0 }
        }
        switch vm.phase {
        case .armed:
            vm.releaseTimer()      // hands are free — start, exactly as the lost release would
        case .holding:
            vm.disarmIfNeeded()    // released while still yellow aborts, cancelled or not
        default:
            break
        }
    }

    /// Navigation-only swipe for the stats/analysis pages. The 25pt minimum distance means it
    /// never activates on a tap, so embedded controls (range picker, scroll view) work normally.
    private var pageSwipeGesture: some Gesture {
        DragGesture(minimumDistance: 25)
            .onChanged { value in
                guard vm.phase == .idle, !analysisScrubbing else { return }
                let dx = value.translation.width
                guard abs(dx) > abs(value.translation.height) * 1.5 else { return }
                if dragOffset == 0 {
                    // First recognized change arrives with ~25 pt already travelled — ease the
                    // page into position instead of teleporting it by that distance.
                    withAnimation(.interactiveSpring(response: 0.2, dampingFraction: 0.9)) {
                        dragOffset = dx
                    }
                } else {
                    dragOffset = dx
                }
            }
            .onEnded { value in
                guard !analysisScrubbing else {
                    dragOffset = 0
                    return
                }
                _ = endPageSwipeIfNeeded(value)
            }
    }

    /// Shared swipe completion: changes page if the drag qualifies, else springs back.
    /// Returns true if it was handled as a page swipe. Folds flick velocity in via the
    /// predicted end translation, so a quick short flick still turns the page.
    ///
    /// `latchedFromHold`: while the timer is yellow (`.holding`) a page turn must come
    /// from a drag that latched past `pageSwipeStartThreshold` — the plain 50 pt commit
    /// distance sits well inside the 100 pt hold tolerance, so a finger rolling during a
    /// hold kept reading as a page swipe on release.
    private func endPageSwipeIfNeeded(_ value: DragGesture.Value,
                                      latchedFromHold: Bool = true) -> Bool {
        let dx = value.translation.width
        let projected = value.predictedEndTranslation.width
        let horizontal = abs(dx) > abs(value.translation.height) * 1.5
        let isSwipe = horizontal && (abs(dx) > 50 || abs(projected) > 140)
            && (vm.phase == .idle || latchedFromHold)

        if (vm.phase == .idle || vm.phase == .holding) && isSwipe {
            let proposed = currentPage + (dx < 0 ? 1 : -1)
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                currentPage = min(max(proposed, availablePages.first ?? 0),
                                  availablePages.last ?? 0)
                dragOffset = 0
            }
            return true
        }
        withAnimation(.spring(response: 0.25, dampingFraction: 1)) { dragOffset = 0 }
        return false
    }

    /// Schedules both hold stages from touch-down: the timer appears at `settleDuration`, and it
    /// arms at `armHoldDuration`. Both are cancelled together by `cancelArmHold()`.
    private func scheduleHoldTimers() {
        let settle = DispatchWorkItem {
            settleElapsed = true
            vm.beginHold()
        }
        settleWorkItem = settle
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleDuration, execute: settle)
        scheduleArmHold()
    }

    private func scheduleArmHold() {
        let item = DispatchWorkItem {
            // With no cube connected the hold can never arm (`beginHold` no-oped — the tracked
            // state can't match the scramble) — surface why instead of silently doing nothing.
            if bluetooth.isCubeConnected {
                vm.armTimer()
            } else {
                showNoCubeAlert = true
            }
        }
        armWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.armHoldDuration, execute: item)
    }

    private func cancelArmHold() {
        armWorkItem?.cancel()
        armWorkItem = nil
        settleWorkItem?.cancel()
        settleWorkItem = nil
        settleElapsed = false
    }

    // Spacebar equivalents of the touch gesture: key-down = finger-down, key-up = finger-up.
    // A key never "moves", so the swipe/tolerance branches of timerHoldGesture don't apply.
    private func spaceKeyDown() {
        guard currentPage == 0, vm.phase == .idle else { return }
        vm.beginHold()
        if armWorkItem == nil { scheduleArmHold() }
    }

    private func spaceKeyUp() {
        cancelArmHold()
        switch vm.phase {
        case .holding:
            vm.disarmIfNeeded()  // released before the hold completed — don't start
        case .armed:
            vm.releaseTimer()
        case .memoizing, .solving:
            vm.stopTimer()
        default:
            break
        }
    }

    // Any non-space hardware key stops a running timer (matching stackmat/keyboard-timer
    // convention where any key halts the clock). Returns true when it consumed the press;
    // false lets the key fall through to normal handling (e.g. while idle).
    private func otherKeyDown() -> Bool {
        switch vm.phase {
        case .memoizing, .solving:
            vm.stopTimer()
            return true
        default:
            return false
        }
    }

    /// Pages the pager can land on, left to right: the times table (-1) and the scramble page
    /// are always there, analysis (1) only once a solve has been analyzed.
    private var availablePages: [Int] {
        vm.lastAnalysis.isEmpty ? [-1, 0] : [-1, 0, 1]
    }

    private func pageOffset(width: CGFloat) -> CGFloat {
        -CGFloat(currentPage) * width + dragOffset
    }

    private var scramblePage: some View {
        VStack(spacing: 0) {
            // Also built under the (opaque) result screen, so the table's caches — invalidated
            // by the solve just recorded — are refilled before the scramble page shows again.
            if vm.phase == .idle || vm.phase == .result {
                statsBar
                // Density chart of the tapped stat column — inserted above the flexible
                // scramble area, so the (vertically centered) scramble shifts down with it.
                if let field = selectedStatField {
                    SolveStatDensityView(
                        field: field,
                        series: vm.recentStatSeries(for: field),
                        middlePercentile: vm.tierMiddlePercentile,
                        topPercentile: vm.tierTopPercentile,
                        onThresholdChange: { vm.updateTierThreshold($0, to: $1) },
                        onThresholdDragEnded: { vm.persistTierThresholds() }
                    )
                    .transition(.opacity)
                }
            }
            // Hold-to-arm (and tap-to-stop) covers everything below the stats table; keeping it
            // off the table lets the table own its horizontal paging gesture. While the timer
            // runs the table is hidden, so this area is then the whole page and a tap anywhere
            // still stops the solve.
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                scrambleContent
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            // Named so the gesture's locations and the last-solve buttons' reported frames are
            // in the same space (see lastSolveButton(at:)).
            .coordinateSpace(name: Self.scrambleAreaSpace)
            .gesture(timerHoldGesture)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(backgroundColor(vm.phase))
    }

    private var scrambleContent: some View {
        VStack(spacing: 24) {
            if !bluetooth.isCubeConnected {
                Label("Cube disconnected — go to Connect tab", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption.bold())
                    .foregroundColor(.orange)
                    .padding(.horizontal, 24)
            } else if vm.needsSolvedCube {
                VStack(spacing: 6) {
                    Label("Cube is not solved — solve it before starting", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.bold())
                        .foregroundColor(.orange)
                    // Escape hatch for a desynced move ledger (e.g. dropped BLE packets while on
                    // another tab) — same pattern as the DNF screen's "I've solved my cube".
                    Button("It's already solved") {
                        vm.markCubeAsSolved()
                    }
                    .font(.caption)
                }
                .padding(.horizontal, 24)
            }

            if vm.isGeneratingScramble {
                CubeLoadingView(label: "Generating scramble…")
                    .padding(.horizontal, 24)
            } else {
                styledScramble
                    .font(.system(size: 22, weight: .medium, design: .monospaced))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                    .opacity(vm.phase == .idle ? 1 : 0.3)

                if vm.showsParityLabel {
                    Text("Parity")
                        .font(.subheadline.bold())
                        .foregroundColor(.purple)
                        .opacity(vm.phase == .idle ? 1 : 0.3)
                }
            }

            // Last solve's result + its edit actions, directly under the scramble; the "Fix:"
            // hint below sits under them.
            if vm.phase == .idle, vm.hasLastSolve, !vm.isGeneratingScramble {
                lastSolveActions
            }

            // ONE fixed-height slot for the two hints under the scramble. They used to be
            // conditional views inside this vertically-centred stack, so the first wrong turn
            // of a scramble made the "Fix:" line appear and shoved the scramble up by its
            // height plus the stack's spacing — exactly while the user is reading the tokens.
            // Reserved for the whole idle phase, so nothing moves as the hint changes.
            if vm.phase == .idle, !vm.isGeneratingScramble {
                scrambleHintSlot
            }

            if vm.phase != .idle {
                SevenSegmentText(text: formatted(vm.elapsed),
                                 height: 72,
                                 color: vm.phase == .solving ? .orange : .blue)

                // Gated to .solving: liveMemoTime still holds the previous solve's split while
                // the timer is merely held/armed, and showing that stale value was confusing.
                if vm.phase == .solving, let memo = vm.liveMemoTime {
                    Text("Memo: \(formatted(memo))")
                        .font(.headline.monospacedDigit())
                        .foregroundColor(.secondary)
                }
            }
        }
    }

    /// The correction / readiness hint under the scramble, in a fixed-height box (see the
    /// call site). The two states are mutually exclusive — a correctly scrambled cube owes no
    /// correction — so they share the slot.
    private var scrambleHintSlot: some View {
        ZStack {
            if let correction = vm.correctionText {
                Text("Fix: \(correction)")
                    .font(.system(size: 18, weight: .semibold, design: .monospaced))
                    .foregroundColor(.red)
                    .multilineTextAlignment(.center)
                    // A long correction shrinks rather than growing the slot back into a
                    // layout jump.
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .padding(.horizontal, 24)
            } else if isScrambledCorrectly {
                Text(!vm.lastAnalysis.isEmpty ? "hold to start  ·  swipe for analysis" : "hold to start")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .frame(height: 26)
    }

    private var resultView: some View {
        VStack(spacing: 16) {
            if vm.lastWasOffByOneFace {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 48))
                    .foregroundColor(.orange)

                HStack(spacing: 32) {
                    VStack { Text("Memo").font(.caption).foregroundColor(.secondary); Text(formatted(vm.lastMemoTime)).font(.headline.monospacedDigit()) }
                    VStack { Text("Solve").font(.caption).foregroundColor(.secondary); Text(formatted(vm.lastSolveTime)).font(.headline.monospacedDigit()) }
                }

                Text("+2 (\(formatted(vm.lastTotalTime)))")
                    .font(.subheadline.bold())
                    .foregroundColor(.orange)

                Text("One move off — fix it to continue")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 48))
                    .foregroundColor(.red)

                HStack(spacing: 32) {
                    VStack { Text("Memo").font(.caption).foregroundColor(.secondary); Text(formatted(vm.lastMemoTime)).font(.headline.monospacedDigit()) }
                    VStack { Text("Solve").font(.caption).foregroundColor(.secondary); Text(formatted(vm.lastSolveTime)).font(.headline.monospacedDigit()) }
                }

                Text("DNF")
                    .font(.subheadline.bold())
                    .foregroundColor(.red)

                Text("Solve the cube to continue")
                    .font(.caption)
                    .foregroundColor(.secondary)

                if let hint = vm.dnfMistakeHint {
                    Text(hint)
                        .font(.caption)
                        .foregroundColor(.orange)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }

                Button("I've solved my cube") {
                    vm.markLastSolveAsSolved()
                }
                .font(.caption)
            }
        }
    }

    private func backgroundColor(_ phase: SolvePhase) -> Color {
        switch phase {
        case .idle:       return Color(.systemBackground)
        case .holding:    return Color.yellow.opacity(0.3)
        case .armed:      return Color.green.opacity(0.3)
        case .memoizing:  return Color.blue.opacity(0.1)
        case .solving:    return Color.orange.opacity(0.1)
        case .result:     return Color(.systemBackground)
        }
    }

    private func formatted(_ time: TimeInterval) -> String {
        String(format: "%.2f", time)
    }
}

// MARK: - Seven-segment timer display

/// LCD-style seven-segment rendering of a timer string — the solve timer's display face.
/// Unlit segments show as a faint ghost like a real digital clock, and the digits lean
/// slightly right. Fixed per-character advance, so the running timer never jitters
/// horizontally. The running timer is the only caller left, so only digits and '.' are used
/// today; the letters and brackets stay in the table (each approximated on the seven segments
/// the way a real LCD does) so a `DNF(12.34/5.67)` form can render on the same face.
struct SevenSegmentText: View {
    let text: String
    let height: CGFloat
    let color: Color

    // Segment indices: 0=top, 1=top-right, 2=bottom-right, 3=bottom, 4=bottom-left,
    // 5=top-left, 6=middle.
    private static let lit: [Character: Set<Int>] = [
        "0": [0, 1, 2, 3, 4, 5], "1": [1, 2], "2": [0, 1, 6, 4, 3], "3": [0, 1, 6, 2, 3],
        "4": [5, 6, 1, 2], "5": [0, 5, 6, 2, 3], "6": [0, 5, 6, 4, 3, 2], "7": [0, 1, 2],
        "8": [0, 1, 2, 3, 4, 5, 6], "9": [0, 1, 2, 3, 5, 6],
        // Uppercase D and N have no distinct seven-segment form (D reads as 0, N as a filled
        // block), so both take their lowercase shapes — the conventional LCD spelling.
        "D": [1, 2, 3, 4, 6], "N": [2, 4, 6], "F": [0, 4, 5, 6],
        "(": [0, 3, 4, 5], ")": [0, 1, 2, 3], "/": [1, 4],
    ]

    private var digitW: CGFloat { height * 0.52 }
    private var dotW: CGFloat { height * 0.18 }
    private var charGap: CGFloat { height * 0.16 }
    private var thickness: CGFloat { height * 0.115 }
    /// Rightward lean: x is sheared by `slant · (h/2 − y)`.
    private var slant: CGFloat { 0.09 }

    private func advance(_ ch: Character) -> CGFloat {
        ch == "." ? dotW : digitW
    }

    private var totalWidth: CGFloat {
        let glyphs = text.reduce(CGFloat(0)) { $0 + advance($1) }
        let gaps = CGFloat(max(text.count - 1, 0)) * charGap
        return glyphs + gaps + slant * height   // room for the shear overhang
    }

    var body: some View {
        Canvas { ctx, size in
            var x = slant * height / 2
            for ch in text {
                if ch == "." {
                    let t = thickness
                    let cx = x + dotW / 2
                    let cy = size.height - t / 2
                    let rect = Path(ellipseIn: CGRect(x: cx - t / 2, y: cy - t / 2,
                                                      width: t, height: t))
                    ctx.fill(sheared(rect, height: size.height), with: .color(color))
                } else if let on = Self.lit[ch] {
                    for seg in 0..<7 {
                        let path = sheared(segmentPath(seg, x: x), height: size.height)
                        let segColor = on.contains(seg) ? color : color.opacity(0.10)
                        ctx.fill(path, with: .color(segColor))
                    }
                }
                x += advance(ch) + charGap
            }
        }
        .frame(width: totalWidth, height: height)
    }

    /// Classic elongated-hexagon segment, in the digit's local box at origin `x`.
    private func segmentPath(_ seg: Int, x: CGFloat) -> Path {
        let t = thickness
        let inset = t / 2
        let g = height * 0.016          // gap between adjacent segments
        let left = x + inset, right = x + digitW - inset
        let top = inset, mid = height / 2, bot = height - inset

        func horizontal(_ y: CGFloat) -> Path {
            var p = Path()
            p.move(to: CGPoint(x: left + g, y: y))
            p.addLine(to: CGPoint(x: left + g + t / 2, y: y - t / 2))
            p.addLine(to: CGPoint(x: right - g - t / 2, y: y - t / 2))
            p.addLine(to: CGPoint(x: right - g, y: y))
            p.addLine(to: CGPoint(x: right - g - t / 2, y: y + t / 2))
            p.addLine(to: CGPoint(x: left + g + t / 2, y: y + t / 2))
            p.closeSubpath()
            return p
        }
        func vertical(_ vx: CGFloat, _ y0: CGFloat, _ y1: CGFloat) -> Path {
            var p = Path()
            p.move(to: CGPoint(x: vx, y: y0 + g))
            p.addLine(to: CGPoint(x: vx + t / 2, y: y0 + g + t / 2))
            p.addLine(to: CGPoint(x: vx + t / 2, y: y1 - g - t / 2))
            p.addLine(to: CGPoint(x: vx, y: y1 - g))
            p.addLine(to: CGPoint(x: vx - t / 2, y: y1 - g - t / 2))
            p.addLine(to: CGPoint(x: vx - t / 2, y: y0 + g + t / 2))
            p.closeSubpath()
            return p
        }

        switch seg {
        case 0:  return horizontal(top)
        case 1:  return vertical(right, top, mid)
        case 2:  return vertical(right, mid, bot)
        case 3:  return horizontal(bot)
        case 4:  return vertical(left, mid, bot)
        case 5:  return vertical(left, top, mid)
        default: return horizontal(mid)
        }
    }

    /// Applies the rightward lean: x' = x + slant·(h/2 − y).
    private func sheared(_ path: Path, height h: CGFloat) -> Path {
        let transform = CGAffineTransform(a: 1, b: 0, c: -slant, d: 1,
                                          tx: slant * h / 2, ty: 0)
        return path.applying(transform)
    }
}

/// "PB!" celebration for one stats-table cell: shown solid green for 1 s, then linearly
/// cross-faded into the actual result text. Calls `onFinished` once fully faded so the
/// view model can drop the PB flag (the cell then renders as a normal colored value).
private struct PBFadeCell: View {
    let finalText: String
    let finalColor: Color
    let onFinished: () -> Void

    private static let holdDuration: TimeInterval = 1.0
    private static let fadeDuration: TimeInterval = 0.8

    @State private var pbOpacity: Double = 1

    var body: some View {
        ZStack {
            Text(finalText)
                .foregroundColor(finalColor)
                .opacity(1 - pbOpacity)
            Text("PB!")
                .bold()
                .foregroundColor(.green)
                .opacity(pbOpacity)
        }
        .font(.caption.monospacedDigit())
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .frame(maxWidth: .infinity)
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.holdDuration) {
                withAnimation(.linear(duration: Self.fadeDuration)) { pbOpacity = 0 }
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.fadeDuration + 0.05) {
                    onFinished()
                }
            }
        }
    }
}

/// Explainer sheet for the experimental Fluency stat, opened by the (?) in its column header.
/// Kept in plain text + a laid-out formula rather than rendered LaTeX — there is no math
/// typesetter in the app, and the expression is small enough to read as Unicode.
private struct FluencyInfoView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Fluency is an experimental statistic that scores how **evenly you paced your execution** — not how fast it was. A solve whose moves come out at a perfectly constant rate scores 100; long pauses between algs (or bursts followed by stalls) pull it down.")
                        .font(.callout)

                    Divider()

                    Text("How it's computed").font(.headline)

                    Text("For a solve with m executed moves, move n is compared against the diagonal of the moves-vs-time plot: the fraction of moves completed, n⁄m, versus the fraction of execution time elapsed at that move,")
                        .font(.callout)

                    formula("e(n)  =  ( tₙ − t₁ ) ⁄ ( tₘ − t₁ )")

                    Text("Deviations from that diagonal cost quadratically, and the per-move scores are averaged over all m moves:")
                        .font(.callout)

                    formula("F  =  ¹⁄ₘ · Σₙ ( 1 − 2·| n⁄m − e(n) | )²")

                    Text("The value is displayed on a 0–100 scale (F × 100).")
                        .font(.callout)

                    Divider()

                    VStack(alignment: .leading, spacing: 8) {
                        bullet("F = 100 means perfectly even pacing.")
                        bullet("Normalized by the execution span (first move → last move), so memo length never affects it.")
                        bullet("Higher is better — unlike the time columns, its \"best\" and color tiers rank the other way round.")
                        bullet("Undefined for solves with fewer than 2 moves, or with no raw move data.")
                    }

                    Text("It is experimental: treat it as a relative pacing indicator across your own solves, not as a calibrated score.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                .padding(20)
            }
            .navigationTitle("Fluency")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func formula(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 14, weight: .medium, design: .monospaced))
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 10)
            .padding(.horizontal, 8)
            .background(Color(.secondarySystemBackground))
            .cornerRadius(8)
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("•")
            Text(text)
        }
        .font(.callout)
    }
}

final class SolveViewModelHolder: ObservableObject {
    @Published var viewModel: SolveSessionViewModel?
}

/// Zero-size view that reports hardware-keyboard spacebar down/up via UIKit's
/// `pressesBegan`/`pressesEnded`. Key events reach it through the responder chain (it grabs
/// first responder whenever it's in the window), not hit-testing — so its zero frame is fine.
private struct SpaceKeyCatcher: UIViewRepresentable {
    let onDown: () -> Void
    let onUp: () -> Void
    // Called for any non-space key-down. Returns true if it consumed the press (e.g. stopped a
    // running timer); false lets the key fall through the responder chain normally.
    let onOtherKey: () -> Bool

    func makeUIView(context: Context) -> SpaceKeyUIView {
        SpaceKeyUIView()
    }

    func updateUIView(_ view: SpaceKeyUIView, context: Context) {
        view.onSpaceDown = onDown
        view.onSpaceUp = onUp
        view.onOtherKey = onOtherKey
        // Re-assert first responder on every SwiftUI update: an alert (or anything else) can
        // silently take it, and without it no key events arrive at all.
        DispatchQueue.main.async {
            if view.window != nil, !view.isFirstResponder {
                view.becomeFirstResponder()
            }
        }
    }
}

private final class SpaceKeyUIView: UIView {
    var onSpaceDown: () -> Void = {}
    var onSpaceUp: () -> Void = {}
    var onOtherKey: () -> Bool = { false }
    // Ignore duplicate downs and ups without a matching down (e.g. space pressed on another
    // tab, released after switching here).
    private var spaceIsDown = false

    override var canBecomeFirstResponder: Bool { true }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        // Deferred: becomeFirstResponder fails while the view is still being installed.
        DispatchQueue.main.async { [weak self] in
            self?.becomeFirstResponder()
        }
    }

    private func containsSpace(_ presses: Set<UIPress>) -> Bool {
        presses.contains { $0.key?.keyCode == .keyboardSpacebar }
    }

    private func containsAnyKey(_ presses: Set<UIPress>) -> Bool {
        presses.contains { $0.key != nil }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if containsSpace(presses), !spaceIsDown {
            spaceIsDown = true
            onSpaceDown()
            return
        }
        // Any other hardware key: let the handler stop a running timer. If it consumes the
        // press, swallow it; otherwise fall through to the normal responder chain.
        if !containsSpace(presses), containsAnyKey(presses), onOtherKey() {
            return
        }
        super.pressesBegan(presses, with: event)
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if containsSpace(presses), spaceIsDown {
            spaceIsDown = false
            onSpaceUp()
        } else {
            super.pressesEnded(presses, with: event)
        }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if containsSpace(presses), spaceIsDown {
            spaceIsDown = false
            onSpaceUp()
        } else {
            super.pressesCancelled(presses, with: event)
        }
    }
}

/// Reports the moment the LAST finger lifts off the window, regardless of which view owned the
/// touches. This is the only reliable signal after a multi-touch kills a SwiftUI DragGesture:
/// the gesture is cancelled without onEnded, so the view never hears about the release at all.
/// Implemented as a gesture recognizer on the window (window recognizers observe every touch in
/// their window) that never leaves `.possible` — it can't steal, delay, or cancel anything.
private struct AllTouchesUpCatcher: UIViewRepresentable {
    /// Fired one main-queue hop after the last touch ends/cancels — so when a press DID end
    /// normally, its onEnded (delivered synchronously inside the touch event) has already run.
    let onAllTouchesUp: () -> Void

    func makeUIView(context: Context) -> TouchObservingView {
        TouchObservingView()
    }

    func updateUIView(_ view: TouchObservingView, context: Context) {
        view.onAllTouchesUp = onAllTouchesUp
    }

    final class TouchObservingView: UIView {
        var onAllTouchesUp: () -> Void = {}
        private var recognizer: AllTouchesRecognizer?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let recognizer {
                recognizer.view?.removeGestureRecognizer(recognizer)
                self.recognizer = nil
            }
            guard let window else { return }
            let rec = AllTouchesRecognizer(target: nil, action: nil)
            rec.onAllTouchesUp = { [weak self] in self?.onAllTouchesUp() }
            window.addGestureRecognizer(rec)
            recognizer = rec
        }
    }
}

private final class AllTouchesRecognizer: UIGestureRecognizer {
    var onAllTouchesUp: () -> Void = {}
    private var activeTouches = Set<UITouch>()

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        activeTouches.formUnion(touches)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {}

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        activeTouches.subtract(touches)
        fireIfIdle()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        activeTouches.subtract(touches)
        fireIfIdle()
    }

    override func reset() {
        super.reset()
        activeTouches.removeAll()
    }

    private func fireIfIdle() {
        guard activeTouches.isEmpty else { return }
        // Deferred one hop: (1) a surviving DragGesture's onEnded runs synchronously inside
        // this same touch event and must win the race; (2) if a new touch lands before the
        // hop drains, the press is live again and firing would wrongly cancel its hold.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.activeTouches.isEmpty else { return }
            self.onAllTouchesUp()
        }
    }
}
