# 3D reconstruction player — Swift implementation plan

Ports the verified prototype (this folder) into the app. Target: a 3D cube on
the Solve tab's **analysis page** that replays a recorded solve 1:1 in time,
scrubbable via the existing execution staircase, with slice/wide/rotation moves
animated natively.

## Placement decision

**Not a new pager page.** The cube lives *inside* `SolveAnalysisView`, above the
`SolveExecutionGraphView`. Reasons:
- The staircase already owns a `minimumDistance: 0` scrub drag that sets
  `isScrubbing` (suppressing the pager's page-swipe). Reuse it to drive the cube
  — no second scrub surface.
- Adding a real pager page means a third horizontal gesture beside paging + scrub
  (see the `SolveView` footgun: a distance-0 drag over a `UISegmentedControl`
  starves it even as `simultaneousGesture`). Containing the cube in the analysis
  ScrollView keeps its y-drag local.

## New files (+ pbxproj entries — manual, per CLAUDE.md: one PBXBuildFile, one
PBXFileReference, group children, Sources phase)

| file | contents |
|---|---|
| `Models/CubeRenderModel.swift` | Pure geometry: 26-cubie state as `[(pos, normal): Face]`, `MOVE_TABLE` (face/slice/wide/rotation → axis+sign+layer predicate), `tokenLayer(_:)`, `tokenTurn(base:amt:frac:)`. Direct port of `render.py`'s tables + `fixture.py`'s `apply_token`. **No SwiftUI/UIKit imports** → smoke-testable per CLAUDE.md. |
| `Models/ReconstructionSchedule.swift` | Builds the timed real-token stream from `[AnalyzedAlg]` + `moveTimes` (the hard part — see below). |
| `Views/CubeReconstructionView.swift` | The `Canvas` renderer + playback controls + y-drag. |
| `BLDTrainerTests/CubeRenderModelTests.swift` | The rotation-direction self-check (port of `frames2.py::selfcheck`) + round-trip + schedule monotonicity. |

## Part 1 — Geometry (`CubeRenderModel`), lowest risk

Straight port of `render.py`. Key invariants already proven:
- Orthographic projection, backface cull (`viewNormal.z > ε`), centroid painter's
  sort. Exact for the convex cube; no depth buffer needed.
- **Rotation-direction convention: `angle(frac) = -90° · sign · signedAmt · frac`.**
  The naive `+90°` animates backwards and snaps. Port `selfcheck()` as a unit test
  asserting `rotAxis(pos, tokenTurn(base,amt,1).angle) == discreteApply(base,amt)`
  for all 17 tokens × {1,2,3}. **This test is the guardrail — write it first.**
- Colors from `AppSettings.orientation.userFaceColors` (like `CubeNetView`), not
  hardcoded — moves are frame-relative.

Ship criterion: unit tests green; a SwiftUI preview renders a solved cube at the
iso angle matching `contact_sheet2.png`.

## Part 2 — The schedule builder (`ReconstructionSchedule`) — the real work

Input: `[AnalyzedAlg]` (each has `.moves` raw quarter turns, `.rawIndices` →
indices into the raw stream, `.type`) + `moveTimes: [Double]` + the per-row
`displayAlg` (from `AlgDatabase`, the slice/wide notation). Output:
`[(token: String, amt: Int, time: Double, layer/​axis)]` — one entry per REAL
token, monotonic in time.

Per alg, two cases:

**Clean rows** (`match.correctionIndices.isEmpty`, no DNF highlight — the same
condition `solutionLine` uses to show `displayAlg`):
1. Tokenize `match.displayAlg`; strip any regrip wrapper rotations (`x' … x`) —
   they're display-only, assign them 0 duration.
2. Expand each display token to fixed-frame outer moves (reuse the app's existing
   expansion — the same logic `RawMoveKey.canonical` / `convert_blddb` use).
3. Walk the expansion in parallel with `alg.moves`, greedily consuming raw moves
   per display token. Same-face merges (`R R`→`R2`) consume 2; a slice (`M`→`L' R`)
   consumes 2; a face consumes 1. **Token time = max of consumed raw moves'
   `moveTimes[rawIndices[k]]`** (the user's rule — order-independent, so the
   parallel-run sorting in rawMovesFormat doesn't matter). Rotations consume 0 →
   0 duration.

   This is exactly `map_timing.py`, but the grouping comes from walking the
   display expansion instead of the fixture's `pi` tag.

**Messy rows** (corrections, DNF `.mistake`, or `displayAlg` absent): don't try to
recover slices. Emit `alg.moves` directly as face tokens, each timed by its own
`moveTimes[rawIndices[k]]`. Fidelity loss is limited to rows already flagged as
messy in the UI. Carry `rawIndices` onto each emitted token so DNF highlight
(`extraMoveIndices`) can color the in-flight move yellow, matching the rows.

Seek: `stateAt(time)` = replay from scramble applying every token with
`time ≤ t`, then interpolate the one in-flight token by its `frac`. ≤~90 tokens,
so seeking is a full replay every frame — trivially cheap, no incremental state.

Ship criterion: a test asserts the schedule is monotonic and that
`scramble ∘ allTokens == solved` for a corpus of stored clean solves.

## Part 3 — View + interaction (`CubeReconstructionView`)

- **Render** with `Canvas` (`context.fill(Path(...))` per sticker, sorted). One
  `TimelineView(.animation)` or a `CADisplayLink`-backed clock drives playback.
- **Playback clock**: `playbackTime` advances real-time (× speed) from the first
  token to `finishTime`. Move animation: each token animates over
  `min(k/localTPS, 40…180ms)` ending at its timestamp (proven timing model);
  pauses render as stillness. Rotations snap (0 s).
- **Controls**: play/pause, speed (0.25–2×), step ±1 token, and a progress bar.
  Reuse `moveTimes`/token times.
- **Scrub link**: lift the staircase's existing `scrubTime` from local `@State`
  to a `Binding<Double?>` owned by the analysis page; the cube reads it. When
  non-nil, the cube shows `stateAt(scrubTime)` and playback pauses. `isScrubbing`
  already suppresses the pager swipe — no new gesture on the pager.
- **Row-tap seek**: tapping a solution row seeks to that alg's `startTime`
  (`AnalyzedAlg.startTime` already exists). Reuse to auto-scroll/expand like the
  DNF path does.
- **DNF highlight**: color the in-flight move yellow when its `rawIndices` ∈
  `extraMoveIndices` (same source the rows use).
- **Y-drag**: a `DragGesture` on the cube's frame maps horizontal translation →
  azimuth (continuous, light inertia), vertical → nothing. Composes on top of the
  playback orientation (a reconstruction `x`/`y` reorients the model; the drag is
  a separate view rotation). Contain it: the cube frame claims horizontal drags,
  the enclosing ScrollView keeps vertical. This is the one interaction the
  prototype can't verify — validate on device early.

## Build order (each step independently checkable)

1. `CubeRenderModel` + tests (self-check first). Preview a solved cube. *No app
   wiring.*
2. `ReconstructionSchedule` + monotonicity/round-trip test against stored solves.
   *Pure logic, testable headless.*
3. `CubeReconstructionView` static: render `stateAt(scrubTime)` driven by a debug
   slider. Confirm slice/wide/rotation look right on real solves.
4. Playback clock + controls.
5. Wire scrub `Binding` + row-tap seek + DNF highlight into `SolveAnalysisView`.
6. Y-drag; **device pass** for gesture arbitration + perf (Canvas redraw at 60fps
   over ~54 stickers should be fine, but measure with Instruments).

## Known caveats (from prototype)

- Wide = 1 outer move + rotation (`l = R x'`), so a wide's raw group is a single
  timestamp. Renders natively as 2 layers regardless.
- Messy/DNF rows degrade to raw-face timing, no slice recovery — acceptable, they're
  already visually flagged.
- Legacy solves without raw data: no player (same gate as the staircase —
  `moveTimes.isEmpty`).
- `SolveReconstructionView` (stored-solve view) can reuse all of this by replaying
  scramble+moves, exactly as it already reruns the localizer.
