#!/usr/bin/env python3
"""Filmstrips: one outer move animating 0->100%, and one slice 0->100%."""
import math
from PIL import Image, ImageDraw
import fixture as fx, render as rd

timed, tokens, n_edge = fx.build_timed_stream()
moves = list(timed)
solved = fx.solved_state()
scramble = rd.state_after(solved, [(0, f, -d) for (_, f, d, *_ ) in reversed(moves)], len(moves))

def turn_of(face, direction, frac):
    axis, sign, _ = fx._MOVE_DEF[face]
    return (rd.layer_positions(face), axis, sign * direction * frac * math.radians(90))

def strip(states_turns, label, out, ps=300):
    n = len(states_turns)
    img = Image.new("RGB", (n*ps + (n+1)*8, ps + 30), (255,255,255))
    d = ImageDraw.Draw(img)
    d.text((8, 6), label, fill=(0,0,0))
    for i, (st, turning, cap) in enumerate(states_turns):
        pan = rd.render_state(st, turning=turning, size=ps)
        x = 8 + i*(ps+8)
        img.paste(pan, (x, 26))
        d.text((x+4, 26+4), cap, fill=(30,30,30))
    img.save(out)
    print("wrote", out)

# One outer move: move index 30. Animate before-state through the turn.
i = 30
before = rd.state_after(scramble, moves, i)
f, dr_ = moves[i][1], moves[i][2]
seq = []
for frac in (0.0, 0.25, 0.5, 0.75, 1.0):
    turning = None if frac == 0.0 else [turn_of(f, dr_, frac)]
    seq.append((before, turning, f"{int(frac*100)}%"))
# final frame = actual applied state (sanity that end matches)
seq[-1] = (rd.state_after(scramble, moves, i+1), None, "done")
strip(seq, f"outer move {f}{'′' if dr_<0 else ''} (index {i})", "strip_outer.png")

# One slice: its two outer moves concurrently.
slice_pi = next(pi for (_, f, d, pi, sw) in moves if sw)
sm = [(k, m) for k, m in enumerate(moves) if m[3] == slice_pi]
fi = sm[0][0]
before_s = rd.state_after(scramble, moves, fi)
seq2 = []
for frac in (0.0, 0.25, 0.5, 0.75, 1.0):
    turning = None if frac == 0.0 else [turn_of(m[1], m[2], frac) for _, m in sm]
    seq2.append((before_s, turning, f"{int(frac*100)}%"))
seq2[-1] = (rd.state_after(scramble, moves, sm[-1][0]+1), None, "done")
lbl = "+".join(m[1]+('′' if m[2]<0 else '') for _,m in sm)
strip(seq2, f"slice {lbl} (concurrent outer moves)", "strip_slice.png")
