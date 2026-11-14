#!/usr/bin/env python3
"""Generate the frames to eyeball + a contact sheet."""
import math
from PIL import Image
import fixture as fx
import render as rd

timed, tokens, n_edge = fx.build_timed_stream()
# stream as (time, face, dir, pi, sw); render.state_after expects [_, face, dir]
moves = [(t, f, d, pi, sw) for (t, f, d, pi, sw) in timed]

solved = fx.solved_state()
scramble = rd.state_after(solved, [(0, f, -d) for (_, f, d, *_ ) in reversed(moves)],
                          len(moves))  # inverse of whole solution

# sanity: applying the whole solution to scramble must solve it
check = rd.state_after(scramble, moves, len(moves))
print("scramble+solution == solved:", check == solved)

def frame(state, **kw):
    return rd.render_state(state, size=460, **kw)

panels = []

# 1. solved
panels.append(("solved", frame(solved)))
# 2. scramble (start of playback)
panels.append(("scramble", frame(scramble)))
# 3. a quarter through the solve, static
mid = rd.state_after(scramble, moves, len(moves)//3)
panels.append(("~33% through", frame(mid)))
# A single outer move animates as: rotate layer_positions(face) about its axis
# by sign*dir*angle (matching apply_face's quarters = sign*dir).
def turn_of(face, direction, frac):
    axis, sign, _ = fx._MOVE_DEF[face]
    return (rd.layer_positions(face), axis, sign * direction * frac * math.radians(90))

# 4. mid-turn of an OUTER move (depth-sort stress): halfway through move 30
before30 = rd.state_after(scramble, moves, 30)
panels.append(("outer turn @50%",
               frame(before30, turning=[turn_of(moves[30][1], moves[30][2], 0.5)])))

# 5. mid-turn of a SLICE: its two outer moves animate CONCURRENTLY, each with
#    its own layer + direction (this is exactly the player's same-axis group).
slice_pi = next(pi for (_, f, d, pi, sw) in moves if sw)
slice_moves = [(i, m) for i, m in enumerate(moves) if m[3] == slice_pi]
first_idx = slice_moves[0][0]
before_slice = rd.state_after(scramble, moves, first_idx)
slice_turns = [turn_of(m[1], m[2], 0.5) for _, m in slice_moves]
panels.append((f"slice @50% ({'+'.join(m[1]+('′' if m[2]<0 else '') for _,m in slice_moves)})",
               frame(before_slice, turning=slice_turns)))

# 6-9. y-rotation sweep of the scramble (the drag axis)
for deg in (0, 45, 90, 180):
    panels.append((f"y-drag {deg}deg",
                   frame(scramble, azim=math.radians(deg))))

# Contact sheet
cols = 3
rows = (len(panels) + cols - 1) // cols
pad = 12; label_h = 22; ps = 460
sheet = Image.new("RGB", (cols*ps + (cols+1)*pad,
                          rows*(ps+label_h) + (rows+1)*pad), (255,255,255))
from PIL import ImageDraw
sd = ImageDraw.Draw(sheet)
for i, (label, im) in enumerate(panels):
    r, c = divmod(i, cols)
    x = pad + c*(ps+pad)
    y = pad + r*(ps+label_h+pad)
    sd.text((x+4, y+4), label, fill=(0,0,0))
    sheet.paste(im, (x, y+label_h))
sheet.save("contact_sheet.png")
print(f"wrote contact_sheet.png ({len(panels)} panels)")
