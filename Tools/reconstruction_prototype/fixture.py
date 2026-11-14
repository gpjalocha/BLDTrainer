#!/usr/bin/env python3
"""
Playback fixture for the 3D cube reconstruction player.

Takes the Tommy Cherry WR reconstruction (alg.cubing.net), and:
  1. Parses solution into PHYSICAL tokens (keeping slice/wide/rotation identity).
  2. Expands each token into fixed-frame outer quarter turns (rotations tracked
     & dropped) -- this is exactly the `decodedMoves` stream a BLE cube reports
     and the player renders. Each emitted outer move is tagged with the physical
     token it came from + whether that token was a slice/wide (the GROUND TRUTH
     for the same-axis grouping test).
  3. Assigns per-physical-token timestamps from the published splits/STPS, so an
     `M` gets ONE timestamp and its two outer moves land there +/- jitter --
     the shape real hardware produces. This is the `decodedMoveTimes` stream.
  4. Runs the same-axis grouping RULE on the timed stream and measures how well
     it recovers the ground-truth physical tokens (a number, not a screenshot).

The cubie simulator ({(pos, normal): face}) is lifted from
Tools/blddb/convert_blddb.py so the geometry stays consistent with the app.
"""

import math
import random
import re

# ---------------------------------------------------------------------------
# Notation / expansion (from convert_blddb.py)
# ---------------------------------------------------------------------------

SUFFIX_AMT = {None: 1, "": 1, "2": 2, "'": 3}
AMT_SUFFIX = {1: "", 2: "2", 3: "'"}
AXIS_OF = {"U": "y", "D": "y", "L": "x", "R": "x", "F": "z", "B": "z"}

EXPANSION = {
    **{f: ([(f, 1)], None) for f in "URFDLB"},
    "M": ([("L", -1), ("R", 1)], ("x", -1)),
    "E": ([("U", 1), ("D", -1)], ("y", -1)),
    "S": ([("F", -1), ("B", 1)], ("z", 1)),
    "r": ([("L", 1)], ("x", 1)),
    "l": ([("R", 1)], ("x", -1)),
    "u": ([("D", 1)], ("y", 1)),
    "d": ([("U", 1)], ("y", -1)),
    "f": ([("B", 1)], ("z", 1)),
    "b": ([("F", 1)], ("z", -1)),
    "x": ([], ("x", 1)),
    "y": ([], ("y", 1)),
    "z": ([], ("z", 1)),
}
SLICE_WIDE = set("MESrludfb")  # physical tokens that emit >1 outer move / drift

ROT_FACE_PERM = {
    "x": {"F": "U", "U": "B", "B": "D", "D": "F", "R": "R", "L": "L"},
    "y": {"F": "L", "L": "B", "B": "R", "R": "F", "U": "U", "D": "D"},
    "z": {"U": "R", "R": "D", "D": "L", "L": "U", "F": "F", "B": "B"},
}
TOKEN_RE = re.compile(r"([UDLRFBudlrfbMESxyz])(2|')?")


def parse_alg(alg):
    """Tokenize, splitting multi-move chunks like 'UD' into U, D."""
    out = []
    for chunk in alg.split():
        pos = 0
        for m in TOKEN_RE.finditer(chunk):
            if m.start() != pos:
                raise ValueError(f"bad token in {chunk!r}")
            out.append((m.group(1), SUFFIX_AMT[m.group(2)]))
            pos = m.end()
        if pos != len(chunk):
            raise ValueError(f"unparseable {chunk!r}")
    return out


def _apply_rotation(orient, axis, quarters):
    perm = ROT_FACE_PERM[axis]
    for _ in range(quarters % 4):
        inv = {dst: src for src, dst in perm.items()}
        orient = {w: orient[inv[w]] for w in orient}
    return orient


def expand_to_outer(tokens):
    """
    [(base, amt)] -> list of (face, dir, phys_index, is_slice_wide).
    dir is +1 (CW quarter) or -1 (CCW quarter); a token amt>1 emits that many.
    Rotations emit no outer moves but still advance the tracked frame.
    Returns (moves, n_phys_tokens).
    """
    orient = {f: f for f in "URFDLB"}
    moves = []
    for pi, (base, amt) in enumerate(tokens):
        faces, rot = EXPANSION[base]
        sw = base in SLICE_WIDE
        for face, mult in faces:
            actual = orient[face]
            net = (mult * amt) % 4  # 0..3 CW quarters
            if net == 0:
                continue
            # emit as signed quarter turns: 3 -> one CCW, else `net` CW
            if net == 3:
                moves.append((actual, -1, pi, sw))
            else:
                for _ in range(net):
                    moves.append((actual, +1, pi, sw))
        if rot is not None:
            ax, mult = rot
            orient = _apply_rotation(orient, ax, mult * amt)
    return moves, len(tokens)


# ---------------------------------------------------------------------------
# Cubie simulator (from convert_blddb.py) -- geometry source of truth
# ---------------------------------------------------------------------------

_ROT3 = {
    "x": lambda p: (p[0], p[2], -p[1]),
    "y": lambda p: (-p[2], p[1], p[0]),
    "z": lambda p: (p[1], -p[0], p[2]),
}
_AXIS_INDEX = {"x": 0, "y": 1, "z": 2}
_MOVE_DEF = {  # face -> (axis, dir sign, layer coord)
    "U": ("y", 1, 1), "D": ("y", -1, -1),
    "R": ("x", 1, 1), "L": ("x", -1, -1),
    "F": ("z", 1, 1), "B": ("z", -1, -1),
}
_NORMAL_FACE = {
    (0, 1, 0): "U", (0, -1, 0): "D", (1, 0, 0): "R",
    (-1, 0, 0): "L", (0, 0, 1): "F", (0, 0, -1): "B",
}

# Full move table incl. slices/wides/rotations (matches convert_blddb.py).
_MOVE_DEF_FULL = {
    "U": ("y", 1, lambda c: c == 1), "D": ("y", -1, lambda c: c == -1),
    "R": ("x", 1, lambda c: c == 1), "L": ("x", -1, lambda c: c == -1),
    "F": ("z", 1, lambda c: c == 1), "B": ("z", -1, lambda c: c == -1),
    "M": ("x", -1, lambda c: c == 0),
    "E": ("y", -1, lambda c: c == 0),
    "S": ("z", 1, lambda c: c == 0),
    "u": ("y", 1, lambda c: c >= 0), "d": ("y", -1, lambda c: c <= 0),
    "r": ("x", 1, lambda c: c >= 0), "l": ("x", -1, lambda c: c <= 0),
    "f": ("z", 1, lambda c: c >= 0), "b": ("z", -1, lambda c: c <= 0),
    "x": ("x", 1, lambda c: True),
    "y": ("y", 1, lambda c: True),
    "z": ("z", 1, lambda c: True),
}


def apply_token(state, base, amt):
    """Apply one real move token (face/slice/wide/rotation) to the cubie state."""
    axis, sign, in_layer = _MOVE_DEF_FULL[base]
    quarters = (sign * amt) % 4
    rot, idx = _ROT3[axis], _AXIS_INDEX[axis]
    new_state = {}
    for (pos, normal), color in state.items():
        if in_layer(pos[idx]):
            for _ in range(quarters):
                pos, normal = rot(pos), rot(normal)
        new_state[(pos, normal)] = color
    return new_state


def apply_tokens(state, tokens):
    for base, amt in tokens:
        state = apply_token(state, base, amt)
    return state


def solved_state():
    state = {}
    for gx in (-1, 0, 1):
        for gy in (-1, 0, 1):
            for gz in (-1, 0, 1):
                pos = (gx, gy, gz)
                if pos == (0, 0, 0):
                    continue
                for normal, face in _NORMAL_FACE.items():
                    if (normal[0] and normal[0] == gx) or \
                       (normal[1] and normal[1] == gy) or \
                       (normal[2] and normal[2] == gz):
                        state[(pos, normal)] = face
    return state


def apply_face(state, face, direction):
    """Apply one signed quarter turn of an outer face. direction +1 CW / -1 CCW."""
    axis, sign, layer = _MOVE_DEF[face]
    quarters = (sign * direction) % 4
    rot, idx = _ROT3[axis], _AXIS_INDEX[axis]
    new_state = {}
    for (pos, normal), color in state.items():
        if pos[idx] == layer:
            for _ in range(quarters):
                pos, normal = rot(pos), rot(normal)
        new_state[(pos, normal)] = color
    return new_state


# ---------------------------------------------------------------------------
# The reconstruction (Tommy Cherry official 11.56 3BLD WR)
# ---------------------------------------------------------------------------

# Memo orientation + edges + corners, executed moves only (comments stripped).
SOLUTION = " ".join([
    "x' y x'",
    # edges
    "R E' R2 E R",
    "S' R' F' R S R' F R",
    "U M U' l' E l U l' E' L U'",
    "R M U' M' U2 M U' M' R'",
    "M' U' L' U M U' L",
    # corners
    "R U' R' U R D' R' U' R U D R' U",
    "R U' D' R2 D R U2 R' D' R U2 R U D R'",
    "U R U2 R D R' U' R D' R2 U R U2 R'",
])

# Published splits (seconds) and STPS from the reconstruction annotations.
MEMO_TIME = 4.97
EDGES_START, EDGES_STPS = 4.97, 11.70   # 40 STM in 3.42 s
CORNERS_STPS = 13.25                     # 42 STM in 3.17 s
# Physical-token index ranges (into the token list, excluding leading rotations)
# are computed dynamically below.


# ---------------------------------------------------------------------------
# Timing: assign per-physical-token timestamps
# ---------------------------------------------------------------------------

def build_timed_stream(seed=7):
    rng = random.Random(seed)
    tokens = parse_alg(SOLUTION)
    moves, n_tokens = expand_to_outer(tokens)

    # Which physical tokens are edges vs corners: split at the token index where
    # the corners block begins. The corners block starts at solution token
    # for "R U' R' U R D'..." -- find it by counting.
    edges_tokens = parse_alg(" ".join([
        "x' y x'",
        "R E' R2 E R",
        "S' R' F' R S R' F R",
        "U M U' l' E l U l' E' L U'",
        "R M U' M' U2 M U' M' R'",
        "M' U' L' U M U' L",
    ]))
    n_edge_tokens = len(edges_tokens)

    # Count STM (physical outer/slice turns, rotations excluded) per section to
    # place timestamps. We assign each *physical token* a time; outer moves
    # inherit their token's time + small jitter.
    # Edges span: EDGES_START .. EDGES_START + edges_dur; edges_dur from STM/STPS.
    def is_rot(base):
        return base in "xyz"

    # STM count per token = number of outer faces it turns (1 for a face,
    # 2 for a slice, 1 for a wide, 0 for a rotation), each *amt weighted lightly.
    def stm_of(base, amt):
        if is_rot(base):
            return 0
        faces, _ = EXPANSION[base]
        # count a half-turn as ~1.3 STM-ish for pacing; STM proper counts it 1
        return len(faces)

    edge_stm = sum(stm_of(b, a) for b, a in tokens[:n_edge_tokens])
    corner_stm = sum(stm_of(b, a) for b, a in tokens[n_edge_tokens:])
    edges_dur = edge_stm / EDGES_STPS
    corners_dur = corner_stm / CORNERS_STPS

    # Walk tokens, accumulating time proportional to each token's STM, with a
    # little jitter and occasional seam pauses between algs.
    token_time = [0.0] * n_tokens
    t = EDGES_START
    for pi, (base, amt) in enumerate(tokens):
        if pi == n_edge_tokens:
            t += 0.18  # seam pause edges->corners
        s = stm_of(base, amt)
        stps = EDGES_STPS if pi < n_edge_tokens else CORNERS_STPS
        dt = (s / stps) if s else 0.02
        dt *= rng.uniform(0.75, 1.35)  # per-move pacing variance
        token_time[pi] = t + dt * 0.5  # timestamp ~ when the turn completes
        t += dt

    # Normalize so total exec matches the published 6.59 s (my STM pacing counts
    # a slice as 1 but emits 2 outer moves, so the raw schedule runs long).
    TARGET_EXEC = 6.59
    first_t = min(tt for tt in token_time)
    span = max(token_time) - first_t
    if span > 0:
        scale = TARGET_EXEC / span
        token_time = [EDGES_START + (tt - first_t) * scale for tt in token_time]

    # Build the timed outer-move stream. Each outer move gets its token time
    # plus small intra-token jitter so a slice's two outer moves are a few ms
    # apart (as hardware reports them), never exactly equal.
    timed = []  # (time, face, dir, phys_index, is_slice_wide)
    per_token_offset = {}
    for face, direction, pi, sw in moves:
        base_t = token_time[pi]
        k = per_token_offset.get(pi, 0)
        per_token_offset[pi] = k + 1
        jitter = k * rng.uniform(0.004, 0.012)  # 4-12 ms between the pair
        timed.append((base_t + jitter, face, direction, pi, sw))
    timed.sort(key=lambda x: x[0])
    return timed, tokens, n_edge_tokens, token_time


def build_real_token_stream(seed=7):
    """
    The PLAYER's actual input: the reconstruction as real tokens, each with a
    timestamp. [(time, base, amt)], plus (tokens, n_edge_tokens). Rotations are
    included (they consume time and reorient the whole cube on playback).
    """
    _timed, tokens, n_edge, token_time = build_timed_stream(seed)
    stream = [(token_time[i], base, amt) for i, (base, amt) in enumerate(tokens)]
    return stream, tokens, n_edge


# ---------------------------------------------------------------------------
# The GROUPING RULE under test: consecutive same-axis moves within a window
# animate together. Measure recovery of ground-truth physical tokens.
# ---------------------------------------------------------------------------

def group_moves(timed, window=0.050):
    """
    Group consecutive moves that share an axis AND fall within `window` seconds
    of the group's first move. Returns list of groups; each group = list of
    stream indices.
    """
    groups = []
    cur = []
    cur_axis = None
    cur_start = None
    for i, (t, face, d, pi, sw) in enumerate(timed):
        ax = AXIS_OF[face]
        if cur and ax == cur_axis and (t - cur_start) <= window:
            cur.append(i)
        else:
            if cur:
                groups.append(cur)
            cur = [i]
            cur_axis = ax
            cur_start = t
    if cur:
        groups.append(cur)
    return groups


def evaluate_grouping(timed):
    """Compare grouping against ground-truth slice/wide tokens."""
    groups = group_moves(timed)
    # Ground truth: outer moves sharing a phys_index that was slice/wide should
    # end up in the same group.
    from collections import defaultdict
    truth = defaultdict(list)  # phys_index -> stream indices (slice/wide only)
    for i, (t, face, d, pi, sw) in enumerate(timed):
        if sw:
            truth[pi].append(i)
    multi = {pi: idxs for pi, idxs in truth.items() if len(idxs) > 1}

    # For each multi-outer slice token, is the whole set within one group?
    idx_to_group = {}
    for gi, g in enumerate(groups):
        for i in g:
            idx_to_group[i] = gi
    recovered = 0
    for pi, idxs in multi.items():
        gs = {idx_to_group[i] for i in idxs}
        if len(gs) == 1:
            recovered += 1
    return groups, multi, recovered


if __name__ == "__main__":
    timed, tokens, n_edge, _tt = build_timed_stream()
    print(f"physical tokens: {len(tokens)}  outer moves: {len(timed)}")
    print(f"solve span: {timed[0][0]:.3f}s .. {timed[-1][0]:.3f}s "
          f"(exec {timed[-1][0]-timed[0][0]:.2f}s after {MEMO_TIME}s memo)")
    groups, multi, recovered = evaluate_grouping(timed)
    print(f"\nslice/wide tokens emitting >1 outer move: {len(multi)}")
    print(f"recovered as single group by same-axis rule: {recovered}/{len(multi)}")
    print(f"total animation groups: {len(groups)} "
          f"(vs {len(timed)} moves -> {len(timed)-len(groups)} merges)")
    # Show a few slice groupings
    print("\nsample slice tokens (phys_index: outer moves, times ms):")
    shown = 0
    for pi, idxs in list(multi.items())[:8]:
        detail = ", ".join(f"{timed[i][1]}{'+' if timed[i][2]>0 else '-'}@{timed[i][0]*1000:.0f}"
                            for i in idxs)
        print(f"  tok#{pi}: {detail}")
