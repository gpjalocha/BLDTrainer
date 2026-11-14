#!/usr/bin/env python3
"""
Convert blddb *Manmade.json algorithm files into rawMovesFormat lookup tables.

rawMovesFormat is the canonical join key for matching a reconstructed solve
(raw outer-layer moves from the smart cube) to a human-readable algorithm:
  - wide moves / slice moves / rotations are rewritten as outer-layer moves
    in a fixed frame (the rotation component is tracked and dropped)
  - adjacent same-face moves merge/cancel, including across a commuting
    opposite-face move (e.g. "Rw M'" -> L + L R' -> "L2R'")
  - each maximal run of parallel (same-axis) moves is sorted alphabetically
    (e.g. R' L' -> "L'R'")
  - output is concatenated without spaces: "LFR'F'L'RURU'R'"

Every conversion is verified with an independent cubie-level simulator:
the converted sequence, followed by the whole-cube rotation implied by the
original alg (read off the center stickers), must reproduce the exact same
cube state as the original alg.

Usage:
  python3 convert_blddb.py --data-dir <dir with *Manmade.json> --out-dir <dir>
  python3 convert_blddb.py --selftest
"""

import argparse
import json
import re
import sys
from pathlib import Path

# ---------------------------------------------------------------------------
# Notation
# ---------------------------------------------------------------------------

TOKEN_RE = re.compile(r"^([UDLRFBudlrfbMESxyz])(2|')?$")
RAW_TOKEN_RE = re.compile(r"([URFDLB])(2|')?")
SUFFIX_AMT = {None: 1, "": 1, "2": 2, "'": 3}
AMT_SUFFIX = {1: "", 2: "2", 3: "'"}
AXIS_OF = {"U": 0, "D": 0, "L": 1, "R": 1, "F": 2, "B": 2}

# Each token base expands (frame-independently) into outer-face moves plus an
# optional whole-cube rotation, e.g. M = L' R x'  (multipliers scale with the
# token's amount, so M2 = L2 R2 x2 and M' = L R' x).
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

# One clockwise quarter of each rotation, as "face -> where that face ends up".
ROT_FACE_PERM = {
    "x": {"F": "U", "U": "B", "B": "D", "D": "F", "R": "R", "L": "L"},
    "y": {"F": "L", "L": "B", "B": "R", "R": "F", "U": "U", "D": "D"},
    "z": {"U": "R", "R": "D", "D": "L", "L": "U", "F": "F", "B": "B"},
}


def parse_alg(alg):
    """'Rw U2 M'' -> [(base, amount 1..3), ...]; raises on unknown tokens."""
    out = []
    for tok in alg.split():
        m = TOKEN_RE.match(tok)
        if not m:
            raise ValueError(f"unknown move token {tok!r} in {alg!r}")
        out.append((m.group(1), SUFFIX_AMT[m.group(2)]))
    return out


def parse_raw(raw):
    """'L2R'' -> [(face, amount), ...] (concatenated rawMovesFormat string)."""
    out, consumed = [], 0
    for m in RAW_TOKEN_RE.finditer(raw):
        out.append((m.group(1), SUFFIX_AMT[m.group(2)]))
        consumed += len(m.group(0))
    if consumed != len(raw):
        raise ValueError(f"unparseable raw string {raw!r}")
    return out


# ---------------------------------------------------------------------------
# Conversion
# ---------------------------------------------------------------------------

def _apply_rotation(orient, axis, quarters):
    """Update the written-face -> actual-face map after a whole-cube rotation."""
    perm = ROT_FACE_PERM[axis]
    for _ in range(quarters % 4):
        inv = {dst: src for src, dst in perm.items()}
        orient = {w: orient[inv[w]] for w in orient}
    return orient


def _push_reduced(stack, face, amt):
    """Append a move, merging with the same face across commuting neighbors."""
    amt %= 4
    if amt == 0:
        return
    i = len(stack) - 1
    while i >= 0 and AXIS_OF[stack[i][0]] == AXIS_OF[face]:
        if stack[i][0] == face:
            merged = (stack[i][1] + amt) % 4
            if merged == 0:
                stack.pop(i)
            else:
                stack[i] = (face, merged)
            return
        i -= 1
    stack.append((face, amt))


def _sort_parallel_runs(moves):
    """Alphabetically sort each maximal run of same-axis moves (L'R' not R'L')."""
    out, i = [], 0
    while i < len(moves):
        j = i
        while j < len(moves) and AXIS_OF[moves[j][0]] == AXIS_OF[moves[i][0]]:
            j += 1
        out.extend(sorted(moves[i:j]))
        i = j
    return out


def convert(tokens):
    """[(base, amt)] -> (rawMovesFormat string, final orientation map)."""
    orient = {f: f for f in "URFDLB"}  # written face -> actual face
    stack = []
    for base, amt in tokens:
        faces, rot = EXPANSION[base]
        for face, mult in faces:
            _push_reduced(stack, orient[face], (mult * amt) % 4)
        if rot is not None:
            axis, mult = rot
            orient = _apply_rotation(orient, axis, mult * amt)
    moves = _sort_parallel_runs(stack)
    return "".join(f + AMT_SUFFIX[a] for f, a in moves), orient


def raw_moves_format(alg):
    return convert(parse_alg(alg))[0]


# ---------------------------------------------------------------------------
# M-axis mirroring
# ---------------------------------------------------------------------------
# Reflection across the M plane (x -> -x). Faces R/L (and wides r/l) swap and
# invert direction; every other face/slice/rotation keeps its letter with the
# direction inverted — except M and x, whose slice/axis lies IN the mirror
# plane, making them fully invariant (consistent with M = L' R x' mapping to
# R L' x' = itself under this table). Sticker-checked: mirror of R (FR column
# up) moves the FL column up, which is L'.

_MIRROR_BASE = {**{f: f for f in "UDFBMESudfbxyz"}, "R": "L", "L": "R",
                "r": "l", "l": "r"}
_MIRROR_KEEPS_AMT = {"M", "x"}


def mirror_alg(alg):
    """Token-level M-mirror: 'R U R' D2' -> 'L' U' L D2'."""
    out = []
    for base, amt in parse_alg(alg):
        mb = _MIRROR_BASE[base]
        ma = amt if base in _MIRROR_KEEPS_AMT else (4 - amt) % 4
        out.append(mb + AMT_SUFFIX[ma])
    return " ".join(out)


# ---------------------------------------------------------------------------
# Independent verification: cubie-level simulator
# ---------------------------------------------------------------------------
# Stickers are (cubie position, outward normal) pairs on a 3x3x3 grid; moves
# rotate positions and normals with 3D quarter-turn maps. This shares no group
# identities with the converter above, so it is a genuine cross-check.

_ROT3 = {  # one CW quarter viewed from the positive end of the axis
    "x": lambda p: (p[0], p[2], -p[1]),
    "y": lambda p: (-p[2], p[1], p[0]),
    "z": lambda p: (p[1], -p[0], p[2]),
}
_AXIS_INDEX = {"x": 0, "y": 1, "z": 2}

_MOVE_DEF = {  # base -> (rotation axis, direction sign, layer predicate)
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

_NORMAL_FACE = {
    (0, 1, 0): "U", (0, -1, 0): "D", (1, 0, 0): "R",
    (-1, 0, 0): "L", (0, 0, 1): "F", (0, 0, -1): "B",
}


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


def apply_tokens(state, tokens):
    for base, amt in tokens:
        axis, sign, in_layer = _MOVE_DEF[base]
        quarters = (sign * amt) % 4
        rot, idx = _ROT3[axis], _AXIS_INDEX[axis]
        new_state = {}
        for (pos, normal), color in state.items():
            if in_layer(pos[idx]):
                for _ in range(quarters):
                    pos, normal = rot(pos), rot(normal)
            new_state[(pos, normal)] = color
        state = new_state
    return state


def _all_orientation_seqs():
    """24 whole-cube orientations as rotation token sequences."""
    seqs = []
    for pre in ([], [("x", 1)], [("x", 2)], [("x", 3)], [("z", 1)], [("z", 3)]):
        for k in range(4):
            seqs.append(pre + [("y", 1)] * k)
    return seqs


_CENTER_KEYS = [((n[0], n[1], n[2]), n) for n in _NORMAL_FACE]


def _center_signature(state):
    return tuple(state[k] for k in _CENTER_KEYS)


_ROTATION_BY_CENTERS = {
    _center_signature(apply_tokens(solved_state(), seq)): seq
    for seq in _all_orientation_seqs()
}


def verify(alg, raw):
    """True iff raw + (rotation pinned by the original's centers) == alg."""
    original = apply_tokens(solved_state(), parse_alg(alg))
    fixup = _ROTATION_BY_CENTERS[_center_signature(original)]
    converted = apply_tokens(solved_state(), parse_raw(raw) + fixup)
    return converted == original


def _reflect_state(state):
    """Mirror a simulator state across the M plane (x -> -x, colors R<->L)."""
    swap = {"R": "L", "L": "R"}
    return {((-p[0], p[1], p[2]), (-n[0], n[1], n[2])): swap.get(c, c)
            for (p, n), c in state.items()}


def verify_mirror(alg, mirrored):
    """True iff mirrored's cubie-level effect is the exact reflection of alg's."""
    original = apply_tokens(solved_state(), parse_alg(alg))
    image = apply_tokens(solved_state(), parse_alg(mirrored))
    return image == _reflect_state(original)


# ---------------------------------------------------------------------------
# Batch conversion of blddb Manmade files
# ---------------------------------------------------------------------------

MANMADE_FILES = [
    "cornerManmade", "edgeManmade", "flipsManmade",
    "ltctManmade", "parityManmade", "twistsManmade",
]


def convert_file(in_path, out_path, do_verify=True):
    data = json.loads(Path(in_path).read_text())
    out = {}
    stats = {"algs": 0, "verify_failed": [], "variant_mismatch": []}
    for case, entries in data.items():
        rows, seen_raw = [], set()
        for entry in entries:
            variants = entry[0]
            if not variants:
                continue
            stats["algs"] += 1
            raws = [raw_moves_format(v) for v in variants]
            if len(set(raws)) > 1:
                stats["variant_mismatch"].append((case, variants, raws))
            if do_verify:
                for v, r in zip(variants, raws):
                    if not verify(v, r):
                        stats["verify_failed"].append((case, v, r))
            raw = raws[0]
            if raw not in seen_raw:
                seen_raw.add(raw)
                rows.append({"raw": raw, "alg": variants[0]})
        out[case] = rows
    Path(out_path).write_text(
        json.dumps(out, ensure_ascii=False, separators=(",", ":")) + "\n")
    return stats


# Mirrored variants are generated only for tables whose cases survive an
# M-mirror as cases anyone actually trains: 3-cycles, edge flips, and pure
# corner twists (verified: no twists case touches an edge). LTCT and parity
# cases embed a UF-UR-convention edge swap, which mirrors to UF-UL — a
# convention nobody uses — so those tables get no mirrors.
MIRRORED_TYPES = {"corner", "edge", "flips", "twists"}


def build_app_database(data_dir, app_out, do_verify=True):
    """Emit the single app-bundled lookup file: type -> { rawMovesFormat: [algs] }.

    The raw string is the O(1) join key SolveAnalyzer uses after canonicalizing
    an executed alg's moves; the type key lets the app check the table matching
    the analyzer's classification first. Values are EVERY published notation
    with those executed moves (all variants of all entries, in blddb order —
    the first is the default display), because distinct written algs (e.g.
    "d2 M U' M' d2 M U M'" vs "U2 M' U' M U2 M U M'") can share one key and
    only the user knows which one they execute. M-mirrors of every alg are
    appended for MIRRORED_TYPES (after all originals, so blddb's own algs
    keep display priority), deduplicated by exact alg text per key.
    """
    type_of_file = {
        "cornerManmade": "corner", "edgeManmade": "edge",
        "flipsManmade": "flips", "ltctManmade": "ltct",
        "parityManmade": "parity", "twistsManmade": "twists",
    }
    db = {}
    dupes = 0
    mirror_added = 0
    for name, type_key in type_of_file.items():
        data = json.loads((Path(data_dir) / f"{name}.json").read_text())
        table = {}

        def add(alg, case):
            nonlocal dupes
            raw = raw_moves_format(alg)
            if not raw:
                return False  # pure-rotation alg, unmatchable from outer moves
            if do_verify and not verify(alg, raw):
                raise AssertionError(f"verify failed: {case} {alg!r}")
            algs = table.setdefault(raw, [])
            if alg in algs:
                dupes += 1  # exact same notation listed twice — keep first
                return False
            algs.append(alg)
            return True

        originals = []
        for case, entries in data.items():
            for entry in entries:
                for alg in entry[0]:
                    if add(alg, case):
                        originals.append((alg, case))
        if type_key in MIRRORED_TYPES:
            for alg, case in originals:
                mirrored = mirror_alg(alg)
                if do_verify and not verify_mirror(alg, mirrored):
                    raise AssertionError(
                        f"mirror check failed: {case} {alg!r} -> {mirrored!r}")
                if add(mirrored, f"mirror of {case}"):
                    mirror_added += 1
        db[type_key] = table
    # A raw key appearing under two types would make the fallback search
    # ambiguous — report it (same moves = same cube effect, so this should
    # only ever be the same alg listed in two files).
    cross = {}
    for type_key, table in db.items():
        for raw in table:
            cross.setdefault(raw, []).append(type_key)
    cross_dupes = {r: ts for r, ts in cross.items() if len(ts) > 1}
    Path(app_out).write_text(
        json.dumps(db, ensure_ascii=False, separators=(",", ":"),
                   sort_keys=True) + "\n")
    total = sum(len(t) for t in db.values())
    total_algs = sum(len(a) for t in db.values() for a in t.values())
    ambiguous = sum(1 for t in db.values() for a in t.values() if len(a) > 1)
    size_kb = Path(app_out).stat().st_size / 1024
    print(f"app database: {total} keys / {total_algs} algs -> {app_out} "
          f"({size_kb:.0f} KB), ambiguous keys (>1 alg): {ambiguous}, "
          f"mirrors added: {mirror_added}, exact-duplicate notations skipped: "
          f"{dupes}, cross-type duplicate raws: {len(cross_dupes)}")
    for raw, types in list(cross_dupes.items())[:10]:
        print(f"  raw {raw!r} appears in: {types}")


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[1])
    ap.add_argument("--data-dir", type=Path, help="dir with *Manmade.json inputs")
    ap.add_argument("--out-dir", type=Path, help="dir for *ManmadeRaw.json outputs")
    ap.add_argument("--app-out", type=Path,
                    help="write the single app-bundle lookup JSON to this path")
    ap.add_argument("--no-verify", action="store_true",
                    help="skip simulator verification (faster)")
    ap.add_argument("--selftest", action="store_true",
                    help="run built-in conversion checks and exit")
    args = ap.parse_args()

    if args.selftest:
        return selftest()
    if args.app_out:
        if not args.data_dir:
            ap.error("--app-out requires --data-dir")
        build_app_database(args.data_dir, args.app_out,
                           do_verify=not args.no_verify)
        if not args.out_dir:
            return 0
    if not args.data_dir or not args.out_dir:
        ap.error("--data-dir and --out-dir are required (or use --selftest)")

    args.out_dir.mkdir(parents=True, exist_ok=True)
    total_algs, any_bad = 0, False
    for name in MANMADE_FILES:
        in_path = args.data_dir / f"{name}.json"
        if not in_path.exists():
            print(f"{name}: MISSING, skipped")
            continue
        out_path = args.out_dir / f"{name}Raw.json"
        stats = convert_file(in_path, out_path, do_verify=not args.no_verify)
        total_algs += stats["algs"]
        size_kb = out_path.stat().st_size / 1024
        print(f"{name}: {stats['algs']} algs -> {out_path.name} ({size_kb:.0f} KB), "
              f"verify failures: {len(stats['verify_failed'])}, "
              f"variant raw mismatches: {len(stats['variant_mismatch'])}")
        for case, variants, raws in stats["variant_mismatch"][:10]:
            print(f"  variant mismatch in {case}: {variants} -> {raws}")
        for case, alg, raw in stats["verify_failed"][:10]:
            print(f"  VERIFY FAILED in {case}: {alg!r} -> {raw!r}")
            any_bad = True
    print(f"total algs converted: {total_algs}")
    return 1 if any_bad else 0


def selftest():
    cases = [
        # (alg, expected rawMovesFormat or None to just verify+print)
        ("Rw M'", "L2R'"),
        ("Rw U R' U' M U R U' R'", None),
        ("R U R' U'", "RUR'U'"),
        ("M2", "L2R2"),
        ("x U x'", "F"),
        ("y R y'", "B"),
        ("z U z'", "L"),
        ("Lw' U Lw", None),
        ("E' S M2 E S'", None),
        ("R L' R L R2 L'", None),  # merge across parallel moves
        ("Uw2 D2", None),
        ("F B' S", None),
    ]
    ok = True
    for alg, expected in cases:
        alg_std = alg.replace("Rw", "r").replace("Lw'", "l'").replace("Lw", "l") \
                     .replace("Uw", "u")
        raw = raw_moves_format(alg_std)
        good = verify(alg_std, raw)
        status = "ok" if good else "SIM MISMATCH"
        if expected is not None and raw != expected:
            status += f" (expected {expected})"
        if "SIM" in status or "expected" in status:
            ok = False
        print(f"{alg_std:28s} -> {raw:20s} [{status}]")
    # every single token must verify on its own
    for base in EXPANSION:
        for amt in (1, 2, 3):
            raw, _ = convert([(base, amt)])
            if not verify(base + AMT_SUFFIX[amt], raw):
                print(f"TOKEN FAILED: {base}{AMT_SUFFIX[amt]} -> {raw}")
                ok = False
    # mirror: known-good example, then simulator reflection check per token
    # and on mixed algs
    known = mirror_alg("R U R' D2 R U' R' D2")
    if known != "L' U' L D2 L' U L D2":
        print(f"MIRROR MAP WRONG: {known!r}")
        ok = False
    mirror_cases = ["R U R' D2 R U' R' D2", "d2 M U' M' d2 M U M'",
                    "U R S R2 S' R U'", "r U R' U' r' F R F'",
                    "x M' U M U2 M' U M x'", "E' S M2 E S'"] + \
                   [b + s for b in EXPANSION for s in ("", "2", "'")]
    for alg in mirror_cases:
        m = mirror_alg(alg)
        if not verify_mirror(alg, m):
            print(f"MIRROR FAILED: {alg!r} -> {m!r}")
            ok = False
        if not verify(m, raw_moves_format(m)):
            print(f"MIRROR RAW FAILED: {alg!r} -> {m!r}")
            ok = False
    print("selftest:", "PASS" if ok else "FAIL")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
