#!/usr/bin/env python3
"""
Real-token player: renders the reconstruction with slice/wide/rotation moves
animated NATIVELY (M = middle slice, r = two layers, x = whole-cube spin).

Includes a numeric self-check that every token's mid-turn animation converges
to the discrete after-state (guards the rotation-direction convention).
"""
import math
from PIL import Image, ImageDraw
import fixture as fx
import render as rd

# ---- self-check: animation angle at frac=1 must equal the discrete move -----
def selfcheck():
    bad = []
    for base in rd.MOVE_TABLE:
        for amt in (1, 2, 3):
            layer, axis, ang = rd.token_turn(base, amt, 1.0)
            # rotate a sample layer cubie's position+normal by the continuous
            # angle, compare to discrete apply_token on solved geometry.
            for pos in list(layer)[:4]:
                cont = rd.rot_axis(pos, axis, ang)
                cont = tuple(round(v) for v in cont)
                # discrete: apply just this token to a single-cubie ghost
                d = pos
                a2, s2, _ = fx._MOVE_DEF_FULL[base]
                q = (s2 * amt) % 4
                for _ in range(q):
                    d = fx._ROT3[a2](d)
                if cont != d:
                    bad.append((base, amt, pos, cont, d))
    if bad:
        print("SELF-CHECK FAILED:")
        for b in bad[:8]:
            print("  ", b)
    else:
        print("self-check OK: all tokens animate toward the correct end state")
    return not bad

assert selfcheck()

# ---- build the real-token timed stream --------------------------------------
stream, tokens, n_edge = fx.build_real_token_stream()
print(f"real tokens: {len(tokens)} | slice/wide/rot present: "
      f"{sorted({b for _,b,_ in stream if b in set('MESrludfbxyz')})}")

solved = fx.solved_state()
# scramble = inverse of the whole reconstruction applied to solved
inv = [(b, (-amt) % 4 if False else {1:3,2:2,3:1}[amt]) for _, b, amt in reversed(stream)]
scramble = fx.apply_tokens(solved, inv)
check = fx.apply_tokens(scramble, [(b, a) for _, b, a in stream])
print("scramble + reconstruction == solved:", check == solved)

def state_before(k):
    return fx.apply_tokens(scramble, [(b, a) for _, b, a in stream[:k]])

def frame(state, turning=None, **kw):
    return rd.render_state(state, turning=turning, size=460, **kw)

# find representative token indices
def first_idx(pred):
    return next(i for i, (_, b, a) in enumerate(stream) if pred(b, a))

i_slice = first_idx(lambda b, a: b in "MES")
i_wide  = first_idx(lambda b, a: b in "rludfb")
i_rot   = first_idx(lambda b, a: b in "xyz")

panels = []
panels.append(("solved", frame(solved)))
panels.append(("scramble", frame(scramble)))

def mid(i, label):
    b, a = stream[i][1], stream[i][2]
    st = state_before(i)
    turning = [rd.token_turn(b, a, 0.5)]
    nm = b + {1:"",2:"2",3:"′"}[a]
    panels.append((f"{label}: {nm} @50%", frame(st, turning=turning)))

mid(i_slice, "slice (native)")
mid(i_wide, "wide")
mid(i_rot, "rotation")

# a plain quarter turn on solved, both directions, to eyeball convention
panels.append(("R @50% on solved",
               frame(solved, turning=[rd.token_turn("R", 1, 0.5)])))
panels.append(("R' @50% on solved",
               frame(solved, turning=[rd.token_turn("R", 3, 0.5)])))
# rotation drag still works on top of everything
panels.append(("scramble + y-drag 40°", frame(scramble, azim=math.radians(40+35))))

cols = 3
rows = (len(panels)+cols-1)//cols
pad, lh, ps = 12, 22, 460
sheet = Image.new("RGB", (cols*ps+(cols+1)*pad, rows*(ps+lh)+(rows+1)*pad), (255,255,255))
sd = ImageDraw.Draw(sheet)
for i,(label,im) in enumerate(panels):
    r,c = divmod(i,cols)
    x = pad+c*(ps+pad); y = pad+r*(ps+lh+pad)
    sd.text((x+4,y+4), label, fill=(0,0,0))
    sheet.paste(im,(x,y+lh))
sheet.save("contact_sheet2.png")
print(f"wrote contact_sheet2.png ({len(panels)} panels)")

# filmstrip of the slice animating natively 0->done
b,a = stream[i_slice][1], stream[i_slice][2]
before = state_before(i_slice)
strip_imgs = []
for frac in (0.0,0.25,0.5,0.75,1.0):
    t = None if frac==0 else [rd.token_turn(b,a,frac)]
    strip_imgs.append((frame(before, turning=t), f"{int(frac*100)}%"))
strip_imgs[-1] = (frame(state_before(i_slice+1)), "done")
n=len(strip_imgs); psS=300
si = Image.new("RGB",(n*psS+(n+1)*8, psS+30),(255,255,255))
sdi = ImageDraw.Draw(si)
nm = b+{1:"",2:"2",3:"′"}[a]
sdi.text((8,6), f"native slice {nm} (middle layer)", fill=(0,0,0))
for k,(im,cap) in enumerate(strip_imgs):
    im2 = im.resize((psS,psS)); x=8+k*(psS+8)
    si.paste(im2,(x,26)); sdi.text((x+4,30),cap,fill=(30,30,30))
si.save("strip_slice_native.png")
print("wrote strip_slice_native.png")
