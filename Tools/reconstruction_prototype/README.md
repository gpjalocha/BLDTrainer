# 3D reconstruction player — offline prototype

Verified geometry + timing math for the planned 3D cube reconstruction playback
feature (a 1:1 timed replay, à la alg.cubing.net but driven by a per-move time
array). This is a **throwaway validation harness**, not shipping code — its job
was to de-risk the parts of the Swift port that could have been wrong, using the
Tommy Cherry official 11.56 3BLD WR reconstruction as a fixture. See
`../../CLAUDE.md` "Solve mode" and the `RECONSTRUCTION_PLAN.md` in this folder
for the actual iOS design.

## Running

Pure Python + Pillow, no other deps:

```sh
python3 -m venv venv && ./venv/bin/pip install Pillow
./venv/bin/python fixture.py       # timing + same-axis grouping numbers
./venv/bin/python frames2.py        # native slice/wide/rotation render + self-check
./venv/bin/python map_timing.py     # derive per-token schedule from raw BLE times
```

`frames.py` / `strip.py` are the earlier (superseded) variant that fed the
player the *expanded* BLE outer-move stream; kept only to show the "anti-slice
complement" look that motivated switching to native-token input.

## What each file is

| file | role |
|---|---|
| `fixture.py` | Parses the WR reconstruction → real tokens; expands to fixed-frame outer moves (tagged with source token + slice/wide flag); assigns per-token timestamps normalized to the published 6.59 s exec. Reuses `convert_blddb.py`'s cubie simulator (`{(pos,normal):face}`) so geometry matches the app. |
| `render.py` | Orthographic projector: sticker geometry, backface cull, painter's-algorithm depth sort, concurrent multi-layer turns. `MOVE_TABLE` + `token_turn()` animate **any** token (face/slice/wide/rotation). This is the code to port to a SwiftUI `Canvas`. |
| `frames2.py` | Renders native slice (`M`/`E`/`S` = middle layer), wide (2 layers), rotation (whole cube). Contains the **rotation-direction self-check** (see below). |
| `map_timing.py` | Implements the timing rule: token time = MAX of its constituent raw-move timestamps; rotations = 0 duration. Produces `timeline.png`. |
| `*.png` | Rendered evidence (contact sheet, native slice filmstrip, timing timeline). |

## Verified findings (carry these to the Swift port)

1. **Orthographic projection + centroid painter's sort is exact** for the convex
   cube — disjoint sticker planes never intersect, so no z-fighting even mid-turn
   or during concurrent multi-layer turns. SceneKit is unnecessary; use `Canvas`.

2. **Rotation-direction convention needs a self-check.** The simulator's discrete
   quarter (`_ROT3`) equals `render.rot_axis(-90°)`, so a continuous turn's angle
   at frac=1 is `-90°·sign·amt`, NOT `+90°·…`. The naive positive formula animates
   turns **backwards and snaps at the end** — invisible in a solved-cube round-trip
   test. `frames2.py::selfcheck()` asserts every token × amount converges to the
   discrete after-state. **Port this as a unit test.**

3. **Input = real reconstruction tokens, not the raw BLE stream.** Slices render
   as real middle-layer turns. Group raw moves to tokens by **index**
   (`AnalyzedAlg.rawIndices`), never by face letter — the raw stream is in the
   cube's fixed frame, the reconstruction in the solver's rotated frame, so
   letters differ after any rotation (see `timeline.png`: token `R2` under raw
   `F F`).

4. **A wide = 1 outer move + a rotation** (the app models `l = R x'`), so it
   carries a single raw timestamp, not a pair. Doesn't affect native rendering.

5. Fixture round-trips (`scramble + reconstruction == solved`); grouping recovers
   13/13 slices; derived schedule is monotonic.
