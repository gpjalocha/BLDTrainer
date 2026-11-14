import SwiftUI

// MARK: - CubeCanvas
//
// The rendering primitive for the 3D reconstruction player: draws a
// `CubeRenderModel.State` as an orthographic cube (backface-culled,
// painter-sorted by the model).

struct CubeCanvas: View {
    var state: CubeRenderModel.State
    var elevation: Double = 0.60
    var azimuth: Double = 0.62
    /// In-flight layer turn(s) to interpolate (usually 0 or 1 for a single token).
    var turning: [CubeRenderModel.LayerTurn] = []
    /// Solving orientation → sticker colors (defaults to the live app setting).
    var orientation: CubeOrientation = AppSettings.shared.orientation
    /// Outline the in-flight turn's stickers in yellow (DNF mistake highlight).
    var highlightTurn: Bool = false

    /// Cubie plastic — fills the gaps between stickers and the interior exposed by
    /// an in-flight turn, so the cube reads as solid instead of see-through
    /// (deliberately not `.black`: a hair lighter keeps the sticker outlines
    /// readable against it in dark mode).
    private let bodyColor = Color(white: 0.08)

    var body: some View {
        Canvas { context, size in
            let projected = CubeRenderModel.project(state,
                                                    elevation: elevation,
                                                    azimuth: azimuth,
                                                    turning: turning)
            // Projected coords are origin-centered, y-up, spanning roughly ±1.8.
            let scale = min(size.width, size.height) / 4.8
            let cx = size.width / 2, cy = size.height / 2

            for face in projected {
                var path = Path()
                for (i, p) in face.corners.enumerated() {
                    let pt = CGPoint(x: cx + p.x * scale, y: cy - p.y * scale)
                    if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
                }
                path.closeSubpath()
                guard let sticker = face.face else {
                    // Bare cubie body: black plastic, no outline (its edges are
                    // hidden under the stickers' own strokes on the outside, and
                    // an outline would just add seams inside an opened layer).
                    context.fill(path, with: .color(bodyColor))
                    continue
                }
                let color = CubeRenderModel.color(sticker, in: orientation).swiftUIColor
                context.fill(path, with: .color(color))
                if highlightTurn && face.isTurning {
                    context.stroke(path, with: .color(.yellow), lineWidth: 3)
                } else {
                    context.stroke(path, with: .color(.black), lineWidth: 1.5)
                }
            }
        }
    }
}

// MARK: - CubeReconstructionPlayer
//
// A self-contained 3D playback of a recorded solve: play/pause, speed, step, a
// draggable progress bar, and a y-axis drag to rotate the view. Reads its cube
// state from a `ReconstructionSchedule`.
//
// Two external inputs, both optional:
//   • `externalScrub` — the analysis staircase's scrub time; when non-nil the
//     player shows that instant and playback is paused (one shared scrub surface).
//   • `seekRequest`   — a one-shot jump (e.g. tapping a reconstruction row);
//     the player moves there, pauses, and clears the binding.
//
// The y-drag lives on the cube's own frame and the progress scrub on the bar's
// own frame — deliberately separated so neither fights the other or the
// enclosing page swipe (see the SolveView gesture footgun).

struct CubeReconstructionPlayer: View {
    let schedule: ReconstructionSchedule
    /// Timeline left edge (memo end). The cube shows the scramble across
    /// [lowerBound, first move].
    var lowerBound: Double
    /// Raw-stream indices blamed for a DNF — the in-flight move flashes yellow
    /// while one of these is animating.
    var extraMoveIndices: Set<Int> = []
    var externalScrub: Double? = nil
    @Binding var seekRequest: Double?
    /// Raised while the user drags on the cube or progress bar, so the enclosing
    /// pager suppresses its page swipe (same flag the staircase scrub uses).
    @Binding var interacting: Bool
    /// Published outward: the instant currently shown, so the execution staircase
    /// and the reconstruction rows can draw a synchronized playback cursor.
    @Binding var playhead: Double?

    /// Left edge of the timeline — strictly before the first move so the cube
    /// rests on the SCRAMBLE (0 moves applied), not the first move. `lowerBound`
    /// (memo end) can equal the first move's timestamp, which would otherwise
    /// show the cube one move in.
    let timelineStart: Double

    @State private var playbackTime: Double
    @State private var isPlaying = false
    @State private var speed: Double = 1
    @State private var anchorWall = Date()
    @State private var anchorTime: Double = 0
    // Default framing: looking at the cube's RIGHT-front, slightly head-on.
    // Negative azimuth brings the R face forward (positive showed the L face);
    // 0.5 is a touch less side-angle than the old 0.62.
    @State private var azimuth: Double = -0.5
    @State private var azimuthAnchor: Double = -0.5
    @State private var elevation: Double = 0.60
    @State private var elevationAnchor: Double = 0.60

    private let speeds: [Double] = [0.25, 0.5, 1, 2]

    init(schedule: ReconstructionSchedule, lowerBound: Double,
         extraMoveIndices: Set<Int> = [], externalScrub: Double? = nil,
         seekRequest: Binding<Double?> = .constant(nil),
         interacting: Binding<Bool> = .constant(false),
         playhead: Binding<Double?> = .constant(nil)) {
        self.schedule = schedule
        self.lowerBound = lowerBound
        self.extraMoveIndices = extraMoveIndices
        self.externalScrub = externalScrub
        self._seekRequest = seekRequest
        self._interacting = interacting
        self._playhead = playhead
        let firstAnim = schedule.moves.first?.animStart ?? lowerBound
        let start = min(lowerBound, firstAnim) - 0.02
        self.timelineStart = start
        self._playbackTime = State(initialValue: start)
    }

    private var upperBound: Double { max(schedule.finishTime, timelineStart + 0.001) }

    private func shownTime(now: Date) -> Double {
        if let s = externalScrub { return min(max(s, timelineStart), upperBound) }
        if isPlaying {
            return min(anchorTime + now.timeIntervalSince(anchorWall) * speed, upperBound)
        }
        return playbackTime
    }

    var body: some View {
        VStack(spacing: 8) {
            TimelineView(.animation(paused: !isPlaying && externalScrub == nil)) { context in
                let shown = shownTime(now: context.date)
                let seek = schedule.stateAt(shown)
                content(shown: shown, seek: seek)
                    .onChange(of: shown >= upperBound) { atEnd in
                        if atEnd && isPlaying { pause(at: upperBound) }
                    }
                    // Mirror the shown instant out so the staircase + rows can draw a
                    // synchronized cursor. Throttled to ~30 Hz (the cube itself animates at
                    // the TimelineView's full rate) so the enclosing view — which rebuilds
                    // the solution rows — isn't re-rendered 60×/s. Must derive the time from
                    // the onChange PARAMETER: the captured `shown` is the previous render's
                    // value here, which left the cursor one discrete jump (arrow/alg-step)
                    // behind the cube.
                    .onChange(of: (shown * 30).rounded()) { q in playhead = q / 30 }
            }
        }
        // Track the scrub finger so playback stays where the scrub ended. When
        // `externalScrub` clears (finger up), `shownTime` falls back to
        // `playbackTime`, which we've kept pinned to the last scrubbed instant —
        // otherwise the cube would snap back to wherever playback last paused.
        .onChange(of: externalScrub) { s in
            if let s { pause(at: min(max(s, timelineStart), upperBound)) }
        }
        .onChange(of: seekRequest) { req in
            if let req { pause(at: min(max(req, lowerBound), upperBound)); seekRequest = nil }
        }
    }

    @ViewBuilder
    private func content(shown: Double,
                         seek: (state: CubeRenderModel.State,
                                turning: [CubeRenderModel.LayerTurn])) -> some View {
        VStack(spacing: 8) {
            algStrip(shown: shown)
            CubeCanvas(state: seek.state, elevation: elevation, azimuth: azimuth,
                       turning: seek.turning, highlightTurn: isBlamed(at: shown))
                .frame(height: 200)
                .overlay(alignment: .topTrailing) {
                    // Playback clock (seconds from timer start) so the shown instant
                    // lines up with the execution staircase's x-axis and the timer.
                    Text(String(format: "%.2fs", max(shown, 0)))
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(6)
                }
                .contentShape(Rectangle())
                .gesture(orbitDrag)
            controls
            progressBar(shown: shown)
        }
    }

    // MARK: Current-alg strip
    //
    // The tokens of the alg currently being executed, colored by progress:
    // already-executed moves green, the in-flight move light green, the rest grey.
    // The "current alg" is the one owning the most recently STARTED move, so it
    // stays lit through the pause after its last move until the next alg begins.

    @ViewBuilder
    private func algStrip(shown: Double) -> some View {
        if let alg = currentAlgIndex(at: shown) {
            let toks = schedule.moves.filter { $0.algIndex == alg && !$0.isRotation }
            // Auto-follow: keep the most recently started token centered so long
            // algs never need a manual swipe. `focus` moves discretely per token,
            // so the onChange scroll fires once per move, not per frame.
            let focus = toks.lastIndex(where: { $0.animStart <= shown + 1e-9 }) ?? 0
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(toks.enumerated()), id: \.offset) { i, m in
                            Text(tokenString(m))
                                .fontWeight(moveState(m, at: shown) == .executing ? .bold : .regular)
                                .foregroundColor(moveColor(m, at: shown))
                                .id(i)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 4)
                }
                .onAppear { proxy.scrollTo(focus, anchor: .center) }
                .onChange(of: focus) { f in
                    withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(f, anchor: .center) }
                }
            }
            // New alg = new strip identity, so the scroll position starts fresh
            // (and onAppear re-centers) instead of inheriting the old offset.
            .id(alg)
            .font(.body.monospaced())
            .frame(height: 22)
        } else {
            Color.clear.frame(height: 22)
        }
    }

    private enum MoveState { case done, executing, pending }

    private func moveState(_ m: ScheduledMove, at t: Double) -> MoveState {
        if m.time <= t { return .done }
        if m.animStart <= t { return .executing }
        return .pending
    }

    private func moveColor(_ m: ScheduledMove, at t: Double) -> Color {
        switch moveState(m, at: t) {
        case .done:      return .green
        case .executing: return Color(red: 0.5, green: 0.95, blue: 0.55)   // light green
        case .pending:   return .secondary
        }
    }

    private func tokenString(_ m: ScheduledMove) -> String {
        String(m.base) + (m.amount == 2 ? "2" : m.amount == 3 ? "'" : "")
    }

    /// The alg owning the most recently started move at `t` (falls back to the
    /// first move's alg before anything has begun).
    private func currentAlgIndex(at t: Double) -> Int? {
        var current: Int? = nil
        for m in schedule.moves where m.animStart <= t + 1e-9 {
            if m.algIndex != nil { current = m.algIndex }
        }
        return current ?? schedule.moves.first(where: { $0.algIndex != nil })?.algIndex
    }

    // MARK: Controls

    private var controls: some View {
        HStack(spacing: 18) {
            Button { stepAlg(-1) } label: { Image(systemName: "backward.end.fill") }
            Button { step(-1) } label: { Image(systemName: "backward.frame.fill") }
            Button { togglePlay() } label: {
                Image(systemName: isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 34))
            }
            Button { step(1) } label: { Image(systemName: "forward.frame.fill") }
            Button { stepAlg(1) } label: { Image(systemName: "forward.end.fill") }
        }
        .font(.title3)
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)                       // center the transport cluster
        .overlay(alignment: .trailing) {
            Menu {
                ForEach(speeds, id: \.self) { s in
                    Button { speed = s; if isPlaying { play() } } label: {
                        Label(speedLabel(s), systemImage: speed == s ? "checkmark" : "")
                    }
                }
            } label: {
                Text(speedLabel(speed)).font(.subheadline.monospacedDigit())
                    .frame(minWidth: 42)
            }
            .buttonStyle(.plain)
        }
    }

    private func progressBar(shown: Double) -> some View {
        GeometryReader { geo in
            let frac = (shown - timelineStart) / (upperBound - timelineStart)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.25)).frame(height: 4)
                Capsule().fill(Color.accentColor)
                    .frame(width: max(0, min(1, frac)) * geo.size.width, height: 4)
                Circle().fill(Color.accentColor)
                    .frame(width: 14, height: 14)
                    .offset(x: max(0, min(1, frac)) * geo.size.width - 7)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        interacting = true
                        let f = min(max(v.location.x / geo.size.width, 0), 1)
                        pause(at: timelineStart + f * (upperBound - timelineStart))
                    }
                    .onEnded { _ in DispatchQueue.main.async { interacting = false } }
            )
        }
        .frame(height: 20)
    }

    // MARK: Gestures

    /// Drag on the cube orbits the view: horizontal spins about y (azimuth),
    /// vertical tilts about x (elevation) — dragging up looks under the cube.
    /// Raises `interacting` on the first movement so the pager's page-swipe (which
    /// needs 25 pt) and the enclosing scroll are suppressed before they can trigger.
    private var orbitDrag: some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { v in
                interacting = true
                azimuth = azimuthAnchor + Double(v.translation.width) * 0.01
                // Clamp shy of ±90° so the cube never flips through the pole.
                elevation = min(max(elevationAnchor + Double(v.translation.height) * 0.01,
                                    -1.45), 1.45)
            }
            // Defer the reset so the pager's simultaneous onEnded still sees the
            // flag set (else a big rotate drag would end as a page swipe).
            .onEnded { _ in
                azimuthAnchor = azimuth
                elevationAnchor = elevation
                DispatchQueue.main.async { interacting = false }
            }
    }

    // MARK: Playback control

    /// The instant currently shown. While playing, `playbackTime` only holds the
    /// play-start anchor (the live time is derived from the wall clock), so any
    /// action taken mid-playback — pause, step, alg-jump — must read THIS, not the
    /// stale `playbackTime`, or it acts from where Play was pressed.
    private func liveTime() -> Double {
        if isPlaying {
            return min(anchorTime + Date().timeIntervalSince(anchorWall) * speed, upperBound)
        }
        return playbackTime
    }

    private func togglePlay() {
        if isPlaying { pause(at: liveTime()) }
        else {
            if playbackTime >= upperBound - 0.001 { playbackTime = timelineStart }  // replay
            play()
        }
    }

    private func play() {
        anchorTime = playbackTime
        anchorWall = Date()
        isPlaying = true
    }

    private func pause(at t: Double) {
        playbackTime = t
        isPlaying = false
        // Push the instant out immediately so the staircase cursor tracks discrete
        // actions (arrows, alg-jump, bar drag) in lockstep. The throttled onChange
        // inside the TimelineView only fires while playing/scrubbing, and lands a
        // render behind the cube (which reads `shown` directly) when paused.
        playhead = t
    }

    /// Step to the previous/next move's completion time.
    private func step(_ dir: Int) {
        let times = schedule.moves.map(\.time)
        let now = liveTime()
        if dir > 0, let next = times.first(where: { $0 > now + 1e-6 }) {
            pause(at: next)
        } else if dir < 0, let prev = times.last(where: { $0 < now - 1e-6 }) {
            pause(at: prev)
        } else if dir < 0 {
            pause(at: timelineStart)
        }
    }

    /// Completion time (last move) of each alg, ascending — the alg-boundary marks
    /// the ⏮/⏭ jump lands on.
    private var algEndTimes: [Double] {
        var byAlg: [Int: Double] = [:]
        for m in schedule.moves {
            guard let a = m.algIndex else { continue }
            byAlg[a] = max(byAlg[a] ?? -.infinity, m.time)
        }
        return byAlg.values.sorted()
    }

    /// Jump to the end of the next/previous alg.
    private func stepAlg(_ dir: Int) {
        let ends = algEndTimes
        let now = liveTime()
        if dir > 0, let next = ends.first(where: { $0 > now + 1e-6 }) {
            pause(at: next)
        } else if dir < 0, let prev = ends.last(where: { $0 < now - 1e-6 }) {
            pause(at: prev)
        } else if dir < 0 {
            pause(at: timelineStart)
        }
    }

    private func isBlamed(at t: Double) -> Bool {
        guard !extraMoveIndices.isEmpty else { return false }
        // The move currently animating: animStart ≤ t < time.
        for m in schedule.moves where m.animStart <= t && t < m.time {
            if m.rawIndices.contains(where: extraMoveIndices.contains) { return true }
        }
        return false
    }

    private func speedLabel(_ s: Double) -> String {
        s == s.rounded() ? "\(Int(s))×" : "\(s)×"
    }
}

// MARK: - Previews

#Preview("Solved") {
    CubeCanvas(state: CubeRenderModel.solved())
        .frame(width: 300, height: 300)
        .padding()
}

#Preview("Mid-turn R") {
    CubeCanvas(state: CubeRenderModel.solved(),
               turning: [CubeRenderModel.token("R", amount: 1, frac: 0.5)])
        .frame(width: 300, height: 300)
        .padding()
}

#Preview("Player") {
    // A synthetic schedule: scramble = inverse of a short sequence, so it solves.
    let moves = ["R", "U", "R'", "U'", "F2", "D", "L2", "B'", "R", "U2"]
    let times = stride(from: 5.0, through: 6.8, by: 0.2).map { $0 }
    func inv(_ t: String) -> String {
        let tok = CubeRenderModel.parse(t)!
        let a = 4 - tok.amount
        return String(tok.base) + (a == 1 ? "" : a == 2 ? "2" : "'")
    }
    let scramble = CubeRenderModel.apply(CubeRenderModel.solved(), sequence: moves.reversed().map(inv))
    let schedule = ReconstructionSchedule.build(rawMoves: moves, rawTimes: times,
                                                scramble: scramble)
    return CubeReconstructionPlayer(schedule: schedule, lowerBound: 5.0)
        .padding()
}
