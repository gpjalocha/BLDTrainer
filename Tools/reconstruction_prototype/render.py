#!/usr/bin/env python3
"""
Orthographic renderer for the cube reconstruction player prototype.

Projects the cubie simulator state (from fixture.py) with a fixed isometric
elevation + a variable y-azimuth (the drag axis), backface-culls, painter-sorts
disjoint stickers, and animates in-flight layer turns. Pure math + Pillow, no
numpy -- this is the geometry to port to a SwiftUI Canvas.
"""

import math
from PIL import Image, ImageDraw

import fixture as fx

# --- Full move table: base -> (axis, sign, layer predicate over coord) ------
# Matches convert_blddb.py's _MOVE_DEF exactly (faces, slices, wides, rotations).
MOVE_TABLE = {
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

_ALL_POS = [(gx, gy, gz) for gx in (-1, 0, 1) for gy in (-1, 0, 1)
            for gz in (-1, 0, 1) if (gx, gy, gz) != (0, 0, 0)]


def token_layer(base):
    """Cubie positions belonging to `base`'s turning layer(s)."""
    axis, _sign, pred = MOVE_TABLE[base]
    idx = fx._AXIS_INDEX[axis]
    return {p for p in _ALL_POS if pred(p[idx])}


def token_turn(base, amt, frac):
    """
    (layer_set, axis, angle) animating `base` (amount 1..3) at `frac` in [0,1].
    Angle convention derived + asserted in _selфcheck: the simulator's discrete
    _ROT3 quarter equals render.rot_axis(-90 deg), so angle(1) = -90*sign*amt.
    Amount 3 ("'") is stored as amt=3 but animates the SHORT way (-90*sign*-1).
    """
    axis, sign, _pred = MOVE_TABLE[base]
    q = sign * (amt if amt != 3 else -1)          # signed quarters, short path
    ang = math.radians(-90.0 * q) * frac
    return (token_layer(base), axis, ang)

# --- Colors (app default orientation: white top, red front) ---------------
FACE_RGB = {
    "U": (245, 245, 245),  # white
    "D": (255, 213, 0),    # yellow
    "F": (0, 158, 96),     # green
    "B": (0, 70, 173),     # blue
    "R": (200, 30, 45),    # red
    "L": (255, 88, 0),     # orange
}
BG = (250, 250, 252)
EDGE = (20, 20, 24)

# --- 3D helpers (row-vector * matrix not needed; use explicit rotations) ---

def rot_x(p, a):
    c, s = math.cos(a), math.sin(a)
    x, y, z = p
    return (x, c * y - s * z, s * y + c * z)

def rot_y(p, a):
    c, s = math.cos(a), math.sin(a)
    x, y, z = p
    return (c * x + s * z, y, -s * x + c * z)

def rot_axis(p, axis, a):
    if axis == "x": return rot_x(p, a)
    if axis == "y": return rot_y(p, a)
    # z
    c, s = math.cos(a), math.sin(a)
    x, y, z = p
    return (c * x - s * y, s * x + c * y, z)


# --- Sticker geometry ------------------------------------------------------
# A sticker sits on the outward face of a cubie: center = pos + 0.5*normal,
# spanning the two axes orthogonal to normal. We build its 4 corners in world
# space, then apply (optional) turn rotation, then the view rotation.

def sticker_corners(pos, normal, inset=0.46):
    # in-plane basis: any two axes != normal axis
    ax = 0 if normal[0] else (1 if normal[1] else 2)
    e1 = [0, 0, 0]; e2 = [0, 0, 0]
    a1 = (ax + 1) % 3; a2 = (ax + 2) % 3
    e1[a1] = 1; e2[a2] = 1
    center = [pos[i] + 0.5 * normal[i] for i in range(3)]
    corners = []
    for sx, sy in ((-1, -1), (1, -1), (1, 1), (-1, 1)):
        corners.append(tuple(center[i] + sx * inset * e1[i] + sy * inset * e2[i]
                             for i in range(3)))
    return corners


def render_state(state, turning=None, elev=0.60, azim=0.62,
                 size=520, scale=78, out=None):
    """
    state: {(pos, normal): face}
    turning: a list of (set_of_layer_positions, axis, angle_radians) in-flight
             turns applied concurrently (a slice = its two outer layers, each
             with its own axis-signed angle). A single tuple is also accepted.
             Positions in a set get rotated by that turn's angle about its axis.
    elev/azim: view rotation. elev tilts to look DOWN at the cube (see the top),
             azim spins about y (the drag axis). Default = isometric 3-face view.
    """
    if turning is not None and not isinstance(turning, list):
        turning = [turning]
    img = Image.new("RGB", (size, size), BG)
    dr = ImageDraw.Draw(img, "RGBA")
    cx = cy = size / 2

    def view(p):
        # optional turn, then azimuth (y), then elevation (x)
        p = rot_y(p, azim)
        p = rot_x(p, elev)
        return p

    faces = []  # (avg_z, screen_pts, rgb, is_turning)
    for (pos, normal), face in state.items():
        corners = sticker_corners(pos, normal)
        if turning is not None:
            for layer_set, axis, ang in turning:
                if pos in layer_set:
                    corners = [rot_axis(c, axis, ang) for c in corners]
                    normal = rot_axis(normal, axis, ang)
                    break  # a cubie belongs to at most one turning layer
        # cull: normal after view must point toward camera (+z)
        nz = view(tuple(normal))[2]
        if nz <= 0.02:
            continue
        vc = [view(c) for c in corners]
        avg_z = sum(c[2] for c in vc) / 4
        pts = [(cx + c[0] * scale, cy - c[1] * scale) for c in vc]
        # shade slightly by facing angle for depth cueing
        rgb = FACE_RGB[face]
        shade = 0.72 + 0.28 * max(0.0, min(1.0, nz))
        rgb = tuple(int(v * shade) for v in rgb)
        faces.append((avg_z, pts, rgb))

    faces.sort(key=lambda f: f[0])  # painter: far (small z) first
    for _, pts, rgb in faces:
        dr.polygon(pts, fill=rgb + (255,), outline=EDGE, width=3)

    if out:
        img.save(out)
    return img


# --- Build scramble + per-move states from the fixture --------------------

def inverse_stream(moves):
    """moves: [(face, dir, ...)] -> reversed with flipped directions."""
    return [(f, -d) for (f, d, *_ ) in reversed(moves)]


def state_after(scramble_state, moves, k):
    """Apply first k outer moves of the stream to the scramble state."""
    s = scramble_state
    for i in range(k):
        f, d = moves[i][1], moves[i][2]
        s = fx.apply_face(s, f, d)
    return s


def layer_positions(face):
    """Positions belonging to the outer layer of `face` (pre-turn)."""
    axis, sign, layer = fx._MOVE_DEF[face]
    idx = fx._AXIS_INDEX[axis]
    out = set()
    for gx in (-1, 0, 1):
        for gy in (-1, 0, 1):
            for gz in (-1, 0, 1):
                if (gx, gy, gz) == (0, 0, 0):
                    continue
                if (gx, gy, gz)[idx] == layer:
                    out.add((gx, gy, gz))
    return out
