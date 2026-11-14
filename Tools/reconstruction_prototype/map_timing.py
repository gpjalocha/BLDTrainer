#!/usr/bin/env python3
"""
Derive the PLAYER's per-token schedule from the raw BLE outer-move stream, using
the mapping rule:
  - each reconstruction token owns a group of raw outer moves (here: the `pi`
    tag; in the app: AnalyzedAlg.rawIndices into the raw stream)
  - token timestamp = MAX of its constituent raw-move timestamps
    (so a slice M = [L' @3.44, R @3.45] -> M @3.45)
  - rotations (x/y/z) emit no outer moves -> zero duration, fire instantly
Then verify the derived schedule is monotonic and plays back 1:1.
"""
from collections import defaultdict
from PIL import Image, ImageDraw
import fixture as fx


def derive_schedule(seed=7):
    timed, tokens, n_edge, _tt = fx.build_timed_stream(seed)
    by_tok = defaultdict(list)          # token index -> [raw move times]
    raw_of = defaultdict(list)          # token index -> [(face,dir,time)]
    for (t, face, d, pi, sw) in timed:
        by_tok[pi].append(t)
        raw_of[pi].append((face, d, t))

    schedule = []   # dict per token
    prev_move_t = timed[0][0]
    for i, (base, amt) in enumerate(tokens):
        if base in "xyz":
            schedule.append(dict(i=i, base=base, amt=amt, kind="rotation",
                                 time=prev_move_t, duration=0.0, raw=[]))
            continue
        ts = by_tok.get(i, [])
        assert ts, f"non-rotation token {base} had no raw moves"
        t = max(ts)                     # <-- the rule: pick the higher timestamp
        kind = ("slice" if base in "MES" else
                "wide" if base in "rludfb" else "face")
        schedule.append(dict(i=i, base=base, amt=amt, kind=kind, time=t,
                             duration=None, raw=raw_of[i]))
        prev_move_t = t

    # animation duration for a move = gap from the previous MOVE's time
    last_t = timed[0][0]
    for s in schedule:
        if s["kind"] == "rotation":
            continue
        s["duration"] = round(s["time"] - last_t, 3)
        last_t = s["time"]
    return schedule, tokens, timed


def verify(schedule, timed):
    move_times = [s["time"] for s in schedule if s["kind"] != "rotation"]
    mono = all(b >= a - 1e-9 for a, b in zip(move_times, move_times[1:]))
    # every raw move's time is <= its token time, and the max equals it
    ok_max = True
    for s in schedule:
        if s["raw"]:
            if abs(max(t for _, _, t in s["raw"]) - s["time"]) > 1e-9:
                ok_max = False
    rotations = [s for s in schedule if s["kind"] == "rotation"]
    return mono, ok_max, len(rotations)


def nm(base, amt):
    return base + {1: "", 2: "2", 3: "'"}[amt]


if __name__ == "__main__":
    schedule, tokens, timed = derive_schedule()
    mono, ok_max, n_rot = verify(schedule, timed)
    print(f"tokens: {len(schedule)}  raw outer moves: {len(timed)}  "
          f"rotations(0s): {n_rot}")
    print(f"schedule monotonic: {mono}   token time == max(raw times): {ok_max}")

    print("\nslice/wide tokens -> raw moves [times ms] -> picked (max):")
    shown = 0
    for s in schedule:
        if s["kind"] in ("slice", "wide") and shown < 8:
            raw = "  ".join(f"{f}{'′' if d<0 else ''}@{t*1000:.0f}"
                            for f, d, t in s["raw"])
            print(f"  {nm(s['base'],s['amt']):<3} <- [{raw}]  =>  {s['time']*1000:.0f} ms")
            shown += 1

    print("\nrotations (assigned instantaneous, 0 s):")
    for s in schedule:
        if s["kind"] == "rotation":
            print(f"  {nm(s['base'],s['amt']):<3} @ {s['time']*1000:.0f} ms  dur=0")

    # ---- timeline visualization of the first ~1.1 s of execution -----------
    W, H = 1500, 300
    img = Image.new("RGB", (W, H), (255, 255, 255))
    dr = ImageDraw.Draw(img)
    t0 = timed[0][0]
    window = 1.15
    def X(t): return 60 + (t - t0) / window * (W - 120)
    y_raw, y_tok = 90, 210
    dr.text((10, y_raw - 40), "raw BLE outer moves (each dot = one event)", fill=(0,0,0))
    dr.text((10, y_tok + 30), "reconstruction tokens (tick at derived time; slice/wide collapse the pair to max)", fill=(0,0,0))
    # axis
    dr.line((60, y_raw, W-60, y_raw), fill=(200,200,200))
    dr.line((60, y_tok, W-60, y_tok), fill=(200,200,200))
    KIND_COL = {"face": (60,60,60), "slice": (200,30,45), "wide": (0,120,200),
                "rotation": (150,90,200)}
    # raw dots
    for (t, face, d, pi, sw) in timed:
        if t - t0 > window: continue
        x = X(t)
        col = (200,30,45) if sw else (60,60,60)
        dr.ellipse((x-4, y_raw-4, x+4, y_raw+4), fill=col)
        dr.text((x-6, y_raw-22), f"{face}{'′' if d<0 else ''}", fill=col)
    # token ticks + connectors
    for s in schedule:
        if s["time"] - t0 > window: continue
        x = X(s["time"])
        col = KIND_COL[s["kind"]]
        dr.line((x, y_tok-10, x, y_tok+10), fill=col, width=3)
        dr.text((x-6, y_tok+14), nm(s["base"], s["amt"]), fill=col)
        # connectors from constituent raw dots to the token tick
        for f, d, t in s["raw"]:
            if t - t0 > window: continue
            dr.line((X(t), y_raw+6, x, y_tok-12), fill=col + (0,), width=1)
            dr.line((X(t), y_raw+6, x, y_tok-12), fill=tuple(min(255,c+120) for c in col))
    img.save("timeline.png")
    print("\nwrote timeline.png")
