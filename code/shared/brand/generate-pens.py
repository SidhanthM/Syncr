#!/usr/bin/env python3
"""Syncr tool and action glyphs: feathered, sketch-like art from one source.

Every edge of a glyph is a few thin, tapered, nearly straight strands that pinch at one end, fan at the other and flick
past the corners, modelled on the owner's hand-drawn nib (design approved
2026-11-22). Glyphs on a 24 x 24 sheet: seven tools heads (fountain, ballpoint, fineliner, highlighter, eraser, lasso,
caret) leaning on 45 degrees, tip at lower left, each centred by its visible bounds, and five bar actions (undo, redo, fit,
more, grip). The companion's page adds the AI Lasso's head, bold copies of the controls it draws on a note (page_*), and the
pill's three words written with one stroke each and leaned like the wordmark (word_*; same strands, on a sheet WORD_HEIGHT high
and as wide as the word). Seeded per glyph, so the art is identical on every run. The order of the random draws is part of the art: do not
reorder loops.

A strand is kept as its centreline (x, y) and a half-width at every point; its outline is the left side going forward then the
right side coming back. The apps rebuild the outline exactly that way (tangent at a point = direction from the previous to the
next point, clamped at the ends), so a partial strand for the draw-on is a prefix of its points.

Data encoding (both apps): one base64 string per glyph, little-endian. u16 strand count; per strand u16 point count, u16
centreline length (1/256 unit), then per point three i16: x, y (1/1024 unit) and half-width (1/1024 unit). Centring and the
optical scale are baked in. The generator also writes each glyph's point count and a checksum (the sum of every i16 triple
value) next to the string; the apps' tests assert both after decoding.

Run: python3 code/shared/brand/generate-pens.py [--check]
Writes: pens/*.svg and pens/sheet-{light,dark}.png (sources and a preview), the phone's PenArtData.kt and the Mac's
PenArtData.swift (without the glyphs only the phone draws, `PHONE_ONLY`). --check compares the text outputs and writes nothing; it needs no Pillow (the preview sheets do).
"""
import base64, math, os, random, struct, sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.normpath(os.path.join(HERE, "..", "..", ".."))
PENS = os.path.join(HERE, "pens")
KOTLIN = os.path.join(ROOT, "code/android/app/src/main/java/dev/syncr/prototype/ui/PenArtData.kt")
SWIFT = os.path.join(ROOT, "code/mac/Sources/SyncrMac/PenArtData.swift")

SHEET = 24
BONE, INK, NIGHT, BONE_INK = "#FBFBFA", "#1E1E1E", "#141414", "#F0EFEA"
PARAMS = dict(weight=0.62, more=1, spread=1.15, reach=1.55)      # the approved look
ROW_PARAMS = dict(PARAMS, weight=1.2)                              # the library's rows: about twice the strand width of the tool heads
PAGE_PARAMS = dict(PARAMS, weight=2.6, spread=0.6, reach=0.8)     # controls on a note's page: heavy and tight, to read at a glance
POS_UNIT, LEN_UNIT = 1024, 256

def lerp(a, b, t): return (a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t)
def line(a, b, n=14): return [lerp(a, b, i / n) for i in range(n + 1)]
def cubic(p0, c1, c2, p1, n=22):
    out = []
    for i in range(n + 1):
        t = i / n; u = 1 - t
        out.append(tuple(u**3 * p0[k] + 3*u*u*t * c1[k] + 3*u*t*t * c2[k] + t**3 * p1[k] for k in (0, 1)))
    return out
def arc(cx, cy, rx, ry, a0, a1, tilt=0, n=40):
    out = []
    ct, st = math.cos(math.radians(tilt)), math.sin(math.radians(tilt))
    for i in range(n + 1):
        a = math.radians(a0 + (a1 - a0) * i / n)
        x, y = rx * math.cos(a), ry * math.sin(a)
        out.append((cx + x * ct - y * st, cy + x * st + y * ct))
    return out
def spline(points, closed=False, n=10):
    """Catmull-Rom through the points, densely sampled."""
    P = list(points); m = len(P); out = []
    last = m if closed else m - 1
    for i in range(last):
        g = (lambda k: P[k % m]) if closed else (lambda k: P[min(max(k, 0), m - 1)])
        p0, p1, p2, p3 = g(i - 1), g(i), g(i + 1), g(i + 2)
        c1 = (p1[0] + (p2[0] - p0[0]) / 6, p1[1] + (p2[1] - p0[1]) / 6)
        c2 = (p2[0] - (p3[0] - p1[0]) / 6, p2[1] - (p3[1] - p1[1]) / 6)
        seg = cubic(p1, c1, c2, p2, n)
        out += seg if not out else seg[1:]
    return out
def dashes(pts, dash, gap):
    """Cuts a dense polyline into dash pieces by length."""
    out, cur, acc, on = [], [pts[0]], 0.0, True
    for a, b in zip(pts, pts[1:]):
        acc += math.hypot(b[0] - a[0], b[1] - a[1])
        if on: cur.append(b)
        if acc >= (dash if on else gap):
            if on and len(cur) > 2: out.append(cur)
            on = not on; acc = 0.0; cur = [b]
    if on and len(cur) > 3: out.append(cur)
    return out
def mirror(pts): return [(-x, y) for x, y in pts]

def tangents(pts):
    out = []
    for i in range(len(pts)):
        a, b = pts[max(i - 1, 0)], pts[min(i + 1, len(pts) - 1)]
        d = math.hypot(b[0] - a[0], b[1] - a[1]) or 1
        out.append(((b[0] - a[0]) / d, (b[1] - a[1]) / d))
    return out

def plen(pts): return sum(math.hypot(b[0] - a[0], b[1] - a[1]) for a, b in zip(pts, pts[1:]))

def strand(pts, rng, w, fan, over, closed=False, pinch=0, anchor=False, reach=1.0):
    """One tapered strand along pts: ends slide sideways (the fan), run past the ends (the flick) and the width
    swells then thins. Returns a filled outline."""
    tg = tangents(pts)
    n = len(pts) - 1
    length = plen(pts)
    tight, wide = rng.uniform(-fan, fan) * 0.22, rng.uniform(-fan, fan)       # strands pinch at one end and fan at the other
    j0, j1 = (tight, wide) if pinch == 0 else (wide, tight)
    bow = rng.uniform(-fan, fan) * 0.7 + rng.choice((-1, 1)) * min(0.3, length * 0.02)
    wave, phase = rng.uniform(-fan, fan) * 0.3 * min(1, length / 9), rng.uniform(0, math.pi)
    bow *= min(1, length / 6)                                         # short edges stay crisp
    cap = max(0.5, length * 0.38)
    o0, o1 = min(cap, rng.uniform(*over) * reach), min(cap, rng.uniform(*over) * reach)
    short = 0.25 if reach <= 1 else 0.05                                       # longer strands also start late less often
    if anchor: fan = fan  # the first strand of an edge always spans it, so corners meet
    if not anchor and length > 5 and rng.random() < short: o0 = -rng.uniform(0.08, 0.24) * length   # some strands start late
    if not anchor and length > 5 and rng.random() < short * 0.8: o1 = -rng.uniform(0.08, 0.22) * length   # or stop early
    core = []
    for i, (p, t) in enumerate(zip(pts, tg)):
        s = i / n
        off = j0 + (j1 - j0) * s + bow * math.sin(math.pi * s) + wave * math.sin(2 * math.pi * s + phase)
        core.append((p[0] - t[1] * off, p[1] + t[0] * off))
    def ext(end, t, o, sign):
        return [(end[0] + sign * t[0] * o * k / 3, end[1] + sign * t[1] * o * k / 3) for k in (1, 2, 3)]
    def trim(c, o, front):
        # drop length |o| from one end
        need = -o; acc = 0.0; c = c if front else c[::-1]
        while len(c) > 3 and acc < need:
            acc += math.hypot(c[1][0] - c[0][0], c[1][1] - c[0][1]); c = c[1:]
        return c if front else c[::-1]
    if not closed:
        t0, t1 = tangents(core)[0], tangents(core)[-1]
        core = (ext(core[0], t0, o0, -1)[::-1] + core) if o0 > 0 else trim(core, o0, True)
        core = (core + ext(core[-1], t1, o1, 1)) if o1 > 0 else trim(core, o1, False)
    if rng.random() < 0.5: core = core[::-1]
    tg = tangents(core); m = len(core) - 1
    wmax = rng.uniform(*w)
    head = rng.uniform(0.10, 0.22); tail = rng.uniform(0.35, 0.6)
    half = []
    for i, (p, t) in enumerate(zip(core, tg)):
        s = i / m
        k = min(1, s / head) ** 0.7 * min(1, (1 - s) / tail) ** 0.9
        h = max(0.04, wmax * k) / 2
        half.append(h)
    return core, half

def edge(pts, n=4, w=(0.30, 0.56), fan=0.58, over=(0.3, 1.6), pinch=None):
    return dict(pts=pts, n=n, w=w, fan=fan, over=over, pinch=pinch)
def detail(pts, n=2, w=(0.28, 0.50), fan=0.30, over=(0.0, 0.6), pinch=None):
    return dict(pts=pts, n=n, w=w, fan=fan, over=over, pinch=pinch)
def loop(cx, cy, rx, ry, n=2, tilt=0, w=(0.2, 0.36)):
    return dict(loop=(cx, cy, rx, ry, tilt), n=n, w=w)

def rot(pts, deg, cx, cy):
    c, s = math.cos(math.radians(deg)), math.sin(math.radians(deg))
    return [(cx + x * c - y * s, cy + x * s + y * c) for x, y in pts]


# ---- the heads, tip down about (0, 0); placed (angle, cx, cy) afterwards ----
def heads():
    L = lambda a, b: line(a, b)
    fountain = dict(place=(45, 12, 12), parts=[
        edge(spline([(-5.6, -9.5), (-4.75, -7.3), (-4.3, -4.4), (-3.6, 0.4), (-2.35, 3.8), (-1.1, 6.6), (0, 10.6)]), pinch=1, over=(0.3, 1.8)),   # the flanks: a flared wing, a soft belly, then in to the tip
        edge(spline([(5.6, -9.3), (4.5, -7.3), (3.95, -4.6), (3.3, 0.0), (2.2, 3.4), (1.0, 6.4), (0, 10.6)]), pinch=1, over=(0.3, 1.8)),
        edge(spline([(-5.6, -9.5), (-4.6, -8.7), (-2.4, -7.3), (0.2, -7.0), (2.8, -7.4), (5.6, -9.3)]), over=(0.3, 1.5)),     # the hollow heel
        loop(0, -0.3, 1.45, 1.25, n=3),                                               # breather hole
        detail(spline([(0, 0.9), (0.15, 5.4), (0, 10.0)]), over=(0.0, 0.4)),          # slit
    ])
    ballpoint = dict(place=(45, 12.6, 11.4), parts=[
        edge(L((-3.7, -9.6), (-3.7, -2.6))), edge(L((3.7, -9.6), (3.7, -2.6))),      # the section
        detail(L((-3.7, -9.6), (3.7, -9.6)), n=1),                                    # where the barrel is cut
        detail(L((-3.7, -2.6), (3.7, -2.6))),                                         # seam
        edge(L((-3.7, -2.6), (-1.25, 7.2)), over=(0.2, 0.7)), edge(L((3.7, -2.6), (1.25, 7.2)), over=(0.2, 0.7)),   # cone
        detail(L((-2.0, 4.2), (2.0, 4.2)), n=1),                                      # collar
        loop(0, 8.7, 1.5, 1.5, n=3),                                                  # the ball
    ])
    fineliner = dict(place=(45, 12.9, 11.1), parts=[
        edge(L((-3.2, -9.6), (-3.2, -2.2))), edge(L((3.2, -9.6), (3.2, -2.2))),      # the section
        detail(L((-3.2, -9.6), (3.2, -9.6)), n=1),
        detail(L((-3.2, -6.9), (3.2, -6.9))), detail(L((-3.2, -4.9), (3.2, -4.9))),  # grip band
        edge(L((-3.2, -2.2), (-1.15, 3.6)), over=(0.2, 0.6)), edge(L((3.2, -2.2), (1.15, 3.6)), over=(0.2, 0.6)),   # cone
        detail(L((-1.15, 3.6), (1.15, 3.6)), n=1),
        edge(L((-1.0, 3.6), (-0.8, 7.6)), n=2, over=(0.0, 0.4)), edge(L((1.0, 3.6), (0.8, 7.6)), n=2, over=(0.0, 0.4)),   # metal sleeve
        edge(L((-0.8, 7.6), (0, 11.2)), n=2, over=(0.0, 0.6)), edge(L((0.8, 7.6), (0, 11.2)), n=2, over=(0.0, 0.6)),     # the point
    ])
    highlighter = dict(place=(45, 13.4, 10.4), parts=[
        edge(L((-4.6, -9.0), (-4.6, -2.6))), edge(L((4.6, -9.0), (4.6, -2.6))),      # the body
        detail(L((-4.6, -9.0), (4.6, -9.0)), n=1),
        detail(L((-4.6, -2.6), (4.6, -2.6))),                                         # shoulder
        edge(L((-4.6, -2.6), (-3.2, 1.2)), n=2, over=(0.1, 0.5)), edge(L((4.6, -2.6), (3.2, 1.2)), n=2, over=(0.1, 0.5)),
        detail(L((-3.2, 1.2), (3.2, 1.2)), n=1),                                      # the chisel's back edge
        edge(L((-3.2, 1.2), (-3.2, 9.4))), edge(L((3.2, 1.2), (3.2, 3.0)), n=2, over=(0.0, 0.4)),
        edge(L((-3.2, 9.4), (3.2, 3.0))),                                             # the cut, flat on the mark
    ], flat=[edge(L((2.2, 20.4), (11.8, 20.4)), n=5, w=(0.34, 0.62), fan=0.5, over=(0.2, 1.4))])   # the mark it leaves
    eraser = dict(place=(45, 12.2, 10.6), parts=[
        edge(L((-4.3, -7.6), (-4.3, 7.0))), edge(L((4.3, -7.6), (4.3, 7.0))),
        edge(L((-4.3, -7.6), (4.3, -7.6))), edge(L((-4.3, 7.0), (4.3, 7.0))),
        detail(L((-4.3, 0.8), (4.3, 0.8))),                                           # the sleeve's edge
    ], flat=[edge(L((6.4, 19.4), (20.6, 19.4)), n=3, over=(0.2, 1.0))])              # the line it rubs on
    E = lambda pts, **k: dict(dict(pts=pts, n=3, w=(0.30, 0.56), fan=0.34, over=(0.0, 0.6)), **k)
    tail = cubic((7.4, 14.9), (5.6, 16.6), (6.4, 18.3), (8.4, 18.6)) + cubic((8.4, 18.6), (10.2, 18.9), (10.5, 20.6), (9.0, 22.0))[1:]
    # freeform: an uneven dashed outline that does not quite close, like a selection being drawn
    bean = spline([(4.2, 9.4), (7.6, 4.6), (14.2, 3.6), (19.8, 6.6), (20.4, 12.2), (16.2, 15.4), (12.2, 14.6), (9.4, 19.2), (5.0, 17.6), (3.6, 13.2)], closed=True)
    lasso_free = dict(place=None, parts=[], flat=[E(d, n=3, fan=0.34, over=(0.0, 0.6)) for d in dashes(bean[6:], 3.6, 2.0)])
    lasso = lasso_free
    # the bar's actions, upright
    hook = line((4, 9), (14.5, 9)) + arc(14.5, 14.5, 5.5, 5.5, -90, 90, n=24)[1:] + line((14.5, 20), (11, 20))[1:]
    flip = lambda pts: [(24 - x, y) for x, y in pts]
    undo = dict(place=None, parts=[], flat=[E(line((9.2, 14.2), (4, 9)), over=(0.1, 0.7)), E(line((4, 9), (9.2, 3.8)), over=(0.1, 0.7)), E(hook, n=4, fan=0.4)])
    redo = dict(place=None, parts=[], flat=[E(flip(line((9.2, 14.2), (4, 9))), over=(0.1, 0.7)), E(flip(line((4, 9), (9.2, 3.8))), over=(0.1, 0.7)), E(flip(hook), n=4, fan=0.4)])
    corners = []
    for cx, cy, sx, sy in ((4, 4, 1, 1), (20, 4, -1, 1), (20, 20, -1, -1), (4, 20, 1, -1)):
        corners += [E(line((cx, cy + 5 * sy), (cx, cy)), over=(0.1, 0.8)), E(line((cx, cy), (cx + 5 * sx, cy)), over=(0.1, 0.8))]
    fit = dict(place=None, parts=[], flat=corners)
    dot = lambda x, y, r: dict(loop=(x, y, r, r, 0), n=5, w=(0.5, 0.85), wild=0.12, dot=True)
    more = dict(place=None, parts=[], flat=[dot(6, 12, 0.95), dot(12, 12, 0.95), dot(18, 12, 0.95)])
    grip = dict(place=None, parts=[], flat=[dot(x, y, 0.7) for y in (7, 12, 17) for x in (9, 15)])
    caret = dict(place=(14, 12, 12), parts=[
        edge(L((0, -8.6), (0, 8.6)), over=(0.0, 0.5)),
        edge(L((-3.3, -8.6), (3.3, -8.6)), n=2, over=(0.1, 0.8)), edge(L((-3.3, 8.6), (3.3, 8.6)), n=2, over=(0.1, 0.8)),
    ])
    # the Mac's Draw/Type button: the caret again, and a pen over the line it has drawn
    mode_type = caret
    mode_draw = dict(place=(45, 13.2, 9.8), parts=[
        edge(L((-2.8, -9.4), (-2.8, 4.4))), edge(L((2.8, -9.4), (2.8, 4.4))),
        detail(L((-2.8, -9.4), (2.8, -9.4)), n=1), detail(L((-2.8, 4.4), (2.8, 4.4)), n=1),
        edge(L((-2.8, 4.4), (0, 10.2)), n=2, over=(0.0, 0.5)), edge(L((2.8, 4.4), (0, 10.2)), n=2, over=(0.0, 0.5)),
    ], flat=[edge(L((3.5, 21.0), (21.0, 21.0)), n=3, over=(0.2, 1.0))])
    glyphs = more_glyphs(E, line, cubic, arc, spline, dashes)
    glyphs.update(mode_draw=mode_draw, mode_type=mode_type)
    glyphs.update(row_glyphs(E, glyphs))
    glyphs.update(page_glyphs(E, glyphs, more, bean))
    glyphs.update(chrome_glyphs(E))
    return dict(fountain=fountain, ballpoint=ballpoint, fineliner=fineliner, highlighter=highlighter, eraser=eraser, lasso=lasso, caret=caret,
                undo=undo, redo=redo, fit=fit, more=more, grip=grip, **glyphs)


def more_glyphs(E, line, cubic, arc, spline, dashes):
    """The home page's and the selection's glyphs: upright, centred by their visible bounds, at most a handful of strands per edge."""
    flat = lambda *parts: dict(place=None, parts=[], flat=list(parts))
    L = lambda a, b, **k: E(line(a, b), **k)
    ring = lambda cx, cy, r, n=3, w=(0.26, 0.46): dict(loop=(cx, cy, r, r, 0), n=n, w=w, wild=0.45)
    def box(x0, y0, x1, y1, **k):
        return [L((x0, y0), (x1, y0), **k), L((x1, y0), (x1, y1), **k), L((x1, y1), (x0, y1), **k), L((x0, y1), (x0, y0), **k)]
    def dashed_box(x0, y0, x1, y1, dash=3.4, gap=2.2):
        per = line((x0, y0), (x1, y0), 30) + line((x1, y0), (x1, y1), 30)[1:] + line((x1, y1), (x0, y1), 30)[1:] + line((x0, y1), (x0, y0), 30)[1:]
        return [E(d, n=3, fan=0.34, over=(0.0, 0.6)) for d in dashes(per, dash, gap)]
    def chevron(tip, a, b, **k):
        return [L(a, tip, over=(0.1, 0.7), **k), L(tip, b, over=(0.1, 0.7), **k)]
    g = {}
    # settings: three short sliders, each with one ring knob at a different place
    g["settings"] = flat(L((3.5, 5.5), (20.5, 5.5)), L((3.5, 12), (20.5, 12)), L((3.5, 18.5), (20.5, 18.5)),
                         ring(15.5, 5.5, 2.3, n=3), ring(8, 12, 2.3, n=3), ring(13, 18.5, 2.3, n=3))
    g["tablet"] = flat(*box(3.5, 5.5, 20.5, 18.5), L((9.5, 16), (14.5, 16), n=2, over=(0.0, 0.4)))
    nib = lambda pts: [(9.2 + x * 0.76, 13.2 + y * 0.76) for x, y in pts]
    g["nibplus"] = flat(
        E(nib(spline([(-5.6, -9.5), (-4.75, -7.3), (-4.3, -4.4), (-3.6, 0.4), (-2.35, 3.8), (-1.1, 6.6), (0, 10.6)])), n=4, pinch=1, over=(0.3, 1.2)),
        E(nib(spline([(5.6, -9.3), (4.5, -7.3), (3.95, -4.6), (3.3, 0.0), (2.2, 3.4), (1.0, 6.4), (0, 10.6)])), n=4, pinch=1, over=(0.3, 1.2)),
        E(nib(spline([(-5.6, -9.5), (-4.6, -8.7), (-2.4, -7.3), (0.2, -7.0), (2.8, -7.4), (5.6, -9.3)])), n=3, over=(0.3, 1.0)),
        dict(loop=(9.2, 12.9, 1.1, 1.0, 0), n=2, w=(0.26, 0.44), wild=0.4),
        E(nib(spline([(0, 0.9), (0.15, 5.4), (0, 10.0)])), n=2, over=(0.0, 0.3)),
        L((19.4, 2.6), (19.4, 9.0), n=3, over=(0.1, 0.5)), L((16.2, 5.8), (22.6, 5.8), n=3, over=(0.1, 0.5)))
    g["note"] = flat(*box(5, 3.5, 19, 20.5), L((8.5, 9), (15.5, 9), n=2), L((8.5, 13), (15.5, 13), n=2), L((8.5, 17), (13, 17), n=2))
    g["canvas"] = flat(
        L((3.5, 9.5), (3.5, 3.5)), L((3.5, 3.5), (9.5, 3.5)), L((20.5, 14.5), (20.5, 20.5)), L((20.5, 20.5), (14.5, 20.5)),
        E(cubic((7.5, 15.5), (9.5, 8.5), (12.5, 8.5), (14, 13)) + cubic((14, 13), (15, 15.5), (16.5, 14.5), (17.5, 10))[1:], n=3, fan=0.3, over=(0.0, 0.6)))
    g["search"] = flat(ring(10.2, 10.2, 5.9), L((14.6, 14.6), (20.5, 20.5), over=(0.1, 0.6)))
    g["archive"] = flat(*box(3.5, 4, 20.5, 8.8), L((5, 8.8), (5, 20)), L((19, 8.8), (19, 20)), L((5, 20), (19, 20)), L((9.6, 12.8), (14.4, 12.8), n=2))
    g["bin"] = flat(L((4, 6.5), (20, 6.5)), L((9.6, 3.8), (14.4, 3.8), n=2), L((9.6, 3.8), (9.6, 6.5), n=2, over=(0.0, 0.3)), L((14.4, 3.8), (14.4, 6.5), n=2, over=(0.0, 0.3)),
                    L((6, 6.5), (7.2, 20.5)), L((18, 6.5), (16.8, 20.5)), L((7.2, 20.5), (16.8, 20.5)), L((10.2, 10), (10.2, 17), n=2), L((13.8, 10), (13.8, 17), n=2))
    g["move"] = flat(L((12, 3.5), (12, 20.5)), L((3.5, 12), (20.5, 12)),
                     *chevron((12, 3.5), (9.2, 6.3), (14.8, 6.3), n=2), *chevron((12, 20.5), (9.2, 17.7), (14.8, 17.7), n=2),
                     *chevron((3.5, 12), (6.3, 9.2), (6.3, 14.8), n=2), *chevron((20.5, 12), (17.7, 9.2), (17.7, 14.8), n=2))
    g["rename"] = flat(*box(3.5, 6.5, 20.5, 17.5), L((9.5, 9.6), (9.5, 14.4), n=3, over=(0.0, 0.4)), L((7.9, 9.6), (11.1, 9.6), n=2, over=(0.0, 0.3)), L((7.9, 14.4), (11.1, 14.4), n=2, over=(0.0, 0.3)))
    g["share"] = flat(ring(6.2, 12, 2.3, n=3), ring(17.8, 5.8, 2.3, n=3), ring(17.8, 18.2, 2.3, n=3), L((8.3, 10.9), (15.7, 6.9)), L((8.3, 13.1), (15.7, 17.1)))
    g["import"] = flat(L((12, 3.5), (12, 14.5)), *chevron((12, 14.5), (7.4, 9.9), (16.6, 9.9)),
                       L((4.5, 15), (4.5, 20.5), n=3), L((4.5, 20.5), (19.5, 20.5)), L((19.5, 20.5), (19.5, 15), n=3))
    g["back"] = flat(*chevron((6.5, 12), (14.5, 4), (14.5, 20), n=4))
    g["close"] = flat(L((5.5, 5.5), (18.5, 18.5), n=4), L((18.5, 5.5), (5.5, 18.5), n=4))
    g["check"] = flat(L((4.2, 12.6), (9.4, 17.8), n=4), L((9.4, 17.8), (19.8, 6.2), n=4))
    g["boxlasso"] = flat(*dashed_box(3.8, 5.2, 20.2, 18.8))
    g["copy"] = flat(*box(4.5, 8.5, 15.5, 20.5), L((8.5, 8.5), (8.5, 3.5), n=2, over=(0.0, 0.4)), L((8.5, 3.5), (19.5, 3.5)), L((19.5, 3.5), (19.5, 15.5)), L((15.5, 15.5), (19.5, 15.5), n=2, over=(0.0, 0.4)))
    g["cut"] = flat(ring(7, 18, 2.6), ring(17, 18, 2.6), L((8.4, 15.8), (15.4, 3.5), n=3), L((15.6, 15.8), (8.6, 3.5), n=3))
    g["duplicate"] = flat(L((3.5, 3.5), (15, 3.5)), L((3.5, 3.5), (3.5, 15)), L((15, 3.5), (15, 9), n=2, over=(0.0, 0.3)), L((3.5, 15), (9, 15), n=2, over=(0.0, 0.3)), *box(9, 9, 20.5, 20.5))
    g["style"] = flat(ring(12, 15, 5.2), L((12, 3.2), (7.3, 12.7), n=3, over=(0.0, 0.5)), L((12, 3.2), (16.7, 12.7), n=3, over=(0.0, 0.5)))
    g["paste"] = flat(*box(5, 5.5, 19, 21), L((9, 3), (15, 3)), L((9, 3), (9, 7.4), n=2, over=(0.0, 0.3)), L((15, 3), (15, 7.4), n=2, over=(0.0, 0.3)),
                      L((8.5, 12), (15.5, 12), n=2), L((8.5, 16.2), (13, 16.2), n=2))
    g["sidebar"] = flat(*box(3.5, 4.5, 20.5, 19.5), L((9.5, 4.5), (9.5, 19.5)), L((5.5, 9), (7.5, 9), n=2), L((5.5, 12), (7.5, 12), n=2))
    # Tablet mode's rail: the trackpad (a pad with its two buttons) and Read (an eye)
    g["trackpad"] = flat(*box(3.5, 4.5, 20.5, 19.5), L((3.5, 15), (20.5, 15), n=2), L((12, 15), (12, 19.5), n=2, over=(0.0, 0.3)))
    g["eye"] = flat(E(spline([(2.8, 12), (7.2, 7.4), (12, 6.1), (16.8, 7.4), (21.2, 12)]), n=3, fan=0.3, over=(0.2, 0.9)),
                    E(spline([(2.8, 12), (7.2, 16.6), (12, 17.9), (16.8, 16.6), (21.2, 12)]), n=3, fan=0.3, over=(0.2, 0.9)),
                    ring(12, 12, 2.9, n=3))
    return g


def row_glyphs(E, home):
    """The library's row glyphs: Inbox and the twelve a notebook can wear (their names are the core's `NOTEBOOK_GLYPHS`), drawn in the
    same recipe as the rest but at row weight (see ROW_PARAMS). Archived and Recently deleted reuse the home page's drawings."""
    flat = lambda *parts: dict(place=None, parts=[], flat=list(parts))
    L = lambda a, b, **k: E(line(a, b), **k)
    def walk(pts, n=3, **k):                                   # a polyline: one edge per segment, so corners meet and flick
        return [L(a, b, n=n, **k) for a, b in zip(pts, pts[1:])]
    ring = lambda cx, cy, r, n=3: dict(loop=(cx, cy, r, r, 0), n=n, w=(0.26, 0.46), wild=0.45)
    half = lambda pts: [(24 - x, y) for x, y in pts]
    g = {}
    g["inbox"] = flat(*walk([(3, 13), (3, 20), (21, 20), (21, 13)]), *walk([(3, 13), (8, 13), (10, 16), (14, 16), (16, 13), (21, 13)], n=2),
                      *walk([(3, 13), (6, 5), (18, 5), (21, 13)]))
    g["folder"] = flat(*walk([(3.5, 6), (3.5, 19), (20.5, 19), (20.5, 9), (11.5, 9), (9.5, 6), (3.5, 6)]))
    g["book"] = flat(L((12, 7), (12, 21)), *walk([(12, 7), (4, 5), (4, 19), (12, 21)]), *walk([(12, 7), (20, 5), (20, 19), (12, 21)]))
    g["star"] = flat(*walk([(12, 3), (14.6, 9.2), (21, 9.6), (16, 13.8), (17.6, 20.2), (12, 16.6), (6.4, 20.2), (8, 13.8), (3, 9.6), (9.4, 9.2), (12, 3)], n=2))
    lobe = [(12, 20), (7.5, 15.8), (4, 11.8), (4, 7.8), (6.8, 5), (10, 5.6), (12, 8.4)]
    g["heart"] = flat(E(spline(lobe), n=3, fan=0.3, over=(0.0, 0.6)), E(spline(half(lobe)), n=3, fan=0.3, over=(0.0, 0.6)))
    g["flask"] = flat(L((9, 4), (15, 4), n=2), L((10, 4), (10, 10)), L((14, 4), (14, 10)), *walk([(10, 10), (4.5, 19.5), (19.5, 19.5), (14, 10)]), L((7.5, 15), (16.5, 15), n=2))
    g["code"] = flat(*walk([(9, 7), (4, 12), (9, 17)]), *walk([(15, 7), (20, 12), (15, 17)]), L((13.5, 5), (10.5, 19)))
    g["house"] = flat(*walk([(3, 12), (12, 4), (21, 12)]), *walk([(5.5, 10.5), (5.5, 20), (18.5, 20), (18.5, 10.5)]), *walk([(10, 20), (10, 14), (14, 14), (14, 20)], n=2))
    g["briefcase"] = flat(*walk([(3, 8), (21, 8), (21, 19), (3, 19), (3, 8)]), *walk([(9, 8), (9, 5), (15, 5), (15, 8)], n=2), L((3, 13), (21, 13), n=2))
    g["flag"] = flat(L((6, 3), (6, 21)), *walk([(6, 4.5), (19, 7.5), (6, 11.5)]))
    g["bolt"] = flat(*walk([(14, 3), (6, 13), (11.5, 13), (10, 21), (18, 10.5), (12.5, 10.5), (14, 3)]))
    g["cap"] = flat(*walk([(2, 9.5), (12, 5), (22, 9.5), (12, 14), (2, 9.5)]), *walk([(6.5, 11.8), (6.5, 16.5), (12, 19), (17.5, 16.5), (17.5, 11.8)], n=2), L((22, 9.5), (22, 15), n=2))
    g["music"] = flat(ring(7, 18.2, 2.2), ring(17, 16.2, 2.2), *walk([(9.2, 18), (9.2, 5.2), (19.2, 3.6), (19.2, 16)]))
    g["row_archive"], g["row_bin"] = home["archive"], home["bin"]
    return g


def page_glyphs(E, home, more, bean):
    """The companion's page: the AI Lasso's tool head, and the controls of a thread and of a sketch, drawn at PAGE_PARAMS."""
    flat = lambda *parts: dict(place=None, parts=[], flat=list(parts))
    L = lambda a, b, **k: E(line(a, b), **k)
    def walk(pts, n=3, **k): return [L(a, b, n=n, **k) for a, b in zip(pts, pts[1:])]
    g = {}
    # the lasso's own loop, drawn smaller, with "ai" written under its tail
    small = [(1.2 + (x - 3.6) * 0.82, 1.6 + (y - 3.6) * 0.82) for x, y in bean]
    thin = lambda pts: E(pts, n=2, fan=0.12, over=(0.0, 0.2))
    g["ailasso"] = flat(*[E(d, n=3, fan=0.3, over=(0.0, 0.5)) for d in dashes(small[6:], 3.0, 1.7)],
                        thin(arc(15.4, 19.2, 2.2, 2.3, 20, 380, n=28)), thin(line((17.6, 16.6), (17.6, 21.8))),
                        thin(line((21.2, 17.0), (20.9, 21.8))), thin(line((21.4, 13.9), (21.5, 14.8))))
    g["page_stop"] = flat(*walk([(7, 7), (17, 7), (17, 17), (7, 17), (7, 7)], over=(0.0, 0.6)))
    g["page_fold"] = flat(*walk([(5.5, 15), (12, 8.5), (18.5, 15)], n=4, over=(0.0, 0.7)))
    g["page_open"] = flat(*walk([(5.5, 9), (12, 15.5), (18.5, 9)], n=4, over=(0.0, 0.7)))
    g["page_pin"] = flat(*walk([(8.5, 3.5), (15.5, 3.5)], over=(0.1, 0.8)), *walk([(10, 3.5), (9.2, 10), (6, 13.5), (18, 13.5), (14.8, 10), (14, 3.5)], over=(0.0, 0.5)),
                         L((12, 13.5), (12, 21), over=(0.0, 0.6)))
    g["page_replay"] = flat(E(spline([(18.4, 8.6), (15, 5.2), (9.6, 4.8), (5.4, 8.6), (4.8, 14), (8.4, 18.6), (14, 19.2), (18.6, 15.4)]), n=3, fan=0.25, over=(0.0, 0.3)),
                            *walk([(19, 3.4), (18.7, 8.8), (13.4, 8.4)], over=(0.0, 0.4)))
    g["page_send"] = flat(L((3.5, 12), (20, 12), over=(0.0, 0.6)), *walk([(13.5, 5.5), (20, 12), (13.5, 18.5)], n=4, over=(0.0, 0.6)))
    g["page_close"], g["page_bin"], g["page_more"] = home["close"], home["bin"], more
    return g


def chrome_glyphs(E):
    """What the windows and sheets are worked with: folding, adding, settings pages, warnings, and the phone's typing bar."""
    flat = lambda *parts: dict(place=None, parts=[], flat=list(parts))
    L = lambda a, b, **k: E(line(a, b), **k)
    def walk(pts, n=3, **k): return [L(a, b, n=n, **k) for a, b in zip(pts, pts[1:])]
    ring = lambda cx, cy, r, n=3: dict(loop=(cx, cy, r, r, 0), n=n, w=(0.26, 0.46), wild=0.45)
    dot = lambda x, y, r: dict(loop=(x, y, r, r, 0), n=5, w=(0.4, 0.7), wild=0.12, dot=True)
    box = lambda x0, y0, x1, y1: walk([(x0, y0), (x1, y0), (x1, y1), (x0, y1), (x0, y0)])
    g = {}
    g["forward"] = flat(*walk([(9.5, 4), (17.5, 12), (9.5, 20)], n=4, over=(0.1, 0.7)))                       # `back`, the other way
    g["chevron"] = flat(*walk([(8.6, 5), (15.4, 12), (8.6, 19)], over=(0.0, 0.7)))                            # turned by the apps
    g["plus"] = flat(L((12, 4.5), (12, 19.5)), L((4.5, 12), (19.5, 12)))
    g["minus"] = flat(L((4.5, 12), (19.5, 12)))
    g["folderplus"] = flat(*walk([(2.5, 8), (2.5, 20.5), (18.5, 20.5), (18.5, 11), (10, 11), (8, 8), (2.5, 8)]), L((19.4, 1.8), (19.4, 8.2), over=(0.0, 0.4)), L((16.2, 5), (22.6, 5), over=(0.0, 0.4)))
    g["key"] = flat(*box(3.5, 4, 20.5, 20), *walk([(8.6, 16), (12, 7.8), (15.4, 16)], n=2), L((9.9, 13.2), (14.1, 13.2), n=2, over=(0.0, 0.3)))
    g["laptop"] = flat(*box(5, 4.5, 19, 15), *walk([(5, 15), (2.5, 19.5), (21.5, 19.5), (19, 15)]))
    g["attention"] = flat(ring(12, 12, 8.8), L((12, 7), (12, 13.2), over=(0.0, 0.4)), dot(12, 16.9, 0.75))
    g["minimap"] = flat(*box(2.5, 4.5, 21.5, 19.5), *box(12, 11.6, 18.6, 16.6))
    g["restore"] = flat(E(spline([(5.6, 8.6), (9, 5.2), (14.4, 4.8), (18.6, 8.6), (19.2, 14), (15.6, 18.6), (10, 19.2), (5.4, 15.4)]), fan=0.25, over=(0.0, 0.3)), *walk([(5, 3.4), (5.3, 8.8), (10.6, 8.4)], over=(0.0, 0.4)))
    g["bold"] = flat(L((7.2, 4), (7.2, 20), n=5), E(spline([(7.2, 4), (12.8, 4), (15.6, 7.8), (12.8, 11.6), (7.2, 11.7)]), n=5, over=(0.0, 0.4)), E(spline([(7.2, 11.7), (13.6, 11.9), (17, 15.9), (13.6, 19.9), (7.2, 20)]), n=5, over=(0.0, 0.4)))
    g["italic"] = flat(L((14.2, 4), (9.8, 20)), L((11, 4), (17.6, 4), n=2, over=(0.0, 0.5)), L((6.4, 20), (13, 20), n=2, over=(0.0, 0.5)))
    g["heading"] = flat(L((6, 4.5), (6, 19.5), n=4), L((18, 4.5), (18, 19.5), n=4), L((6, 12), (18, 12)))
    g["bullets"] = flat(*[p for y in (5.5, 12, 18.5) for p in (dot(4.6, y, 0.85), L((9, y), (20.5, y)))])
    g["todo"] = flat(*box(4, 4, 20, 20), *walk([(7.8, 12.2), (11, 15.6), (16.6, 8.4)]))
    lines = [L((3.5, 4.5), (20.5, 4.5)), L((11.5, 9.6), (20.5, 9.6), n=2), L((11.5, 14.4), (20.5, 14.4), n=2), L((3.5, 19.5), (20.5, 19.5))]
    g["indent"] = flat(*lines, *walk([(4, 9), (7.4, 12), (4, 15)], n=2, over=(0.0, 0.4)))
    g["outdent"] = flat(*lines, *walk([(7.4, 9), (4, 12), (7.4, 15)], n=2, over=(0.0, 0.4)))
    # the picture on an empty page: a pen writing on a sheet, tip at (11.4, 15.4), with a gap in the sheet's edge where the pen crosses it
    pen = lambda x, y: (11.4 + (y + x) * 0.707, 15.4 + (x - y) * 0.707)
    g["blank"] = flat(*walk([(17, 6.2), (17, 3), (3, 3), (3, 21.5), (17, 21.5), (17, 13.4)]),
                      E(spline([(5.6, 14.8), (6.8, 12.6), (7.6, 14.2), (7.2, 16), (8.6, 14.2), (9.4, 15.8), (11.4, 15.4)]), n=2, over=(0.0, 0.1)),
                      *[L(pen(*a), pen(*b)) for a, b in (((-1.9, 4.2), (-1.9, 14)), ((1.9, 4.2), (1.9, 14)), ((-1.9, 14), (1.9, 14)), ((-1.9, 4.2), (1.9, 4.2)))],
                      *[L(pen(*a), pen(0, 0), n=2, over=(0.0, 0.2)) for a in ((-1.9, 4.2), (1.9, 4.2))])
    g["slash"] = flat(L((15.8, 3.5), (8.2, 20.5), n=4))
    g["lines"] = flat(*[L((4, y), (x, y)) for y, x in ((4.5, 20), (9.5, 20), (14.5, 20), (19.5, 13))])
    g["numbered"] = flat(*walk([(3.4, 5), (5, 3.4), (5, 9.6)], n=2, over=(0.0, 0.3)), L((10, 6.5), (20.5, 6.5)), L((10, 17.5), (20.5, 17.5)),
                         E(spline([(3, 15.4), (4.8, 14), (6.4, 15.6), (5.2, 18), (3, 20.6)]), n=2, over=(0.0, 0.2)), L((3, 20.6), (6.9, 20.6), n=2, over=(0.0, 0.3)))
    g["quote"] = flat(L((4.5, 3.5), (4.5, 20.5), n=5), L((9.5, 6.5), (20.5, 6.5)), L((9.5, 12), (20.5, 12)), L((9.5, 17.5), (16.5, 17.5)))
    g["dashes"] = flat(*[L((x, 12), (x + 4.4, 12), over=(0.0, 0.4)) for x in (2.6, 9.8, 17)])
    g["strike"] = flat(E(spline([(16.6, 6.6), (12, 4), (7.8, 7.2), (12, 11.6), (16.6, 16), (12, 20), (7.2, 17.2)]), n=4, over=(0.0, 0.3)), L((4, 12), (20, 12)))
    g["link"] = flat(*[dict(loop=(x, y, 5.6, 3.1, -45), n=3, w=(0.26, 0.46), wild=0.3) for x, y in ((8.4, 15.6), (15.6, 8.4))])
    g["calendar"] = flat(*box(3.5, 5.5, 20.5, 20.5), L((3.5, 10.4), (20.5, 10.4)), L((8, 3), (8, 7.6), n=2), L((16, 3), (16, 7.6), n=2))
    g["clock"] = flat(ring(12, 12, 8.8), L((12, 6.6), (12, 12.4), over=(0.0, 0.4)), L((12, 12.4), (16, 14.6), over=(0.0, 0.4)))
    g["hidekeys"] = flat(*box(2.5, 3.5, 21.5, 14), L((8.4, 10.9), (15.6, 10.9), n=2), *[dot(x, 7, 0.5) for x in (6, 10, 14, 18)], *walk([(8.4, 17.6), (12, 21), (15.6, 17.6)], over=(0.0, 0.5)))
    return g


# ---- the pill's words: a one-stroke hand from the design page (section B), x-height 4, ascender 7, y up ----
def _l(*a): return [(a[i], a[i + 1]) for i in range(0, len(a), 2)]
def _a(cx, cy, rx, ry, a0, a1):
    n = max(2, math.ceil(abs(a1 - a0) / 18))
    return [(cx + rx * math.cos(math.radians(a0 + (a1 - a0) * i / n)), cy + ry * math.sin(math.radians(a0 + (a1 - a0) * i / n))) for i in range(n + 1)]
def _loop(x): return _l(x - .6, 1.6, x + 1.3, 6.2) + _a(x + .65, 6.3, .65, .75, 0, 180) + _l(x, 6.2, x, 0)      # a looped ascender
LETTERS = {
    "A": (5.8, [_l(0, 0, 2.6, 7, 4.8, 0), _l(1, 2.5, 4, 2.5)]),
    "S": (5.4, [_a(2.3, 5.2, 2, 1.8, 30, 270) + _a(2.3, 1.75, 2.3, 1.75, 90, -150)]),
    "C": (5.6, [_a(2.9, 3.5, 2.8, 3.5, 48, 312)]),
    "a": (5, [_a(2, 2, 2, 2, 25, 385), _l(4, 4, 4, 0)]),
    "c": (4.5, [_a(2, 2, 2, 2, 50, 310)]),
    "e": (5, [_l(.1, 2, 3.9, 2) + _a(2, 2, 2, 2, 0, 310)]),
    "g": (5, [_a(2, 2, 2, 2, 0, 360), _l(4, 4, 4, -1.4) + _a(2, -1.4, 2, 1.6, 0, -150)]),
    "h": (5, [_loop(.1), _a(2, 2, 2, 2, 175, 0) + _l(4, 2, 4, 0)]),
    "k": (4.5, [_loop(.1), _l(3.5, 4, .2, 1.6), _l(1.3, 2.4, 3.6, 0)]),
    "l": (2.6, [_loop(.5)]),
    "n": (5, [_l(0, 4, 0, 0), _a(2, 2, 2, 2, 175, 0) + _l(4, 2, 4, 0)]),
    "s": (4.5, [_a(2, 3, 1.7, 1, 35, 270) + _a(2, 1, 1.7, 1, 90, -145)]),
    "t": (4, [_l(1.4, 6.4, 1.4, 1) + _a(2.4, 1, 1, 1, 180, 300), _l(0, 4, 3.2, 4)]),
}
WORDS = {"word_ask": "Ask", "word_sketch": "Sketch", "word_challenge": "Challenge"}
SLANT, WORD_UNIT, WORD_HEIGHT, WORD_HALF = 0.36, 0.5, 5.6, 0.16       # the lean of the wordmark; sheet units per letter unit


def word(name):
    """(strands, width) of a lettered word on a sheet WORD_HEIGHT high: one strand per pen stroke, heavier across the nib."""
    rng = random.Random(sum(map(ord, name)) * 31)
    x, strokes = 1.4, []
    for ch in WORDS[name]:
        advance, paths = LETTERS[ch]
        lift, size = (rng.random() - .5) * .25, 1 + (rng.random() - .5) * .05
        for path in paths:
            strokes.append([((x + gx * size + SLANT * gy) * WORD_UNIT, (7.8 - gy * size + lift) * WORD_UNIT) for gx, gy in path])
        x += advance * size
    out = []
    for path in strokes:
        pts = [path[0]]
        for a, b in zip(path, path[1:]):
            n = max(1, math.ceil(math.dist(a, b) / 0.2))
            pts += [lerp(a, b, i / n) for i in range(1, n + 1)]
        pts = [pts[0]] + [((a[0] + b[0] + c[0]) / 3, (a[1] + b[1] + c[1]) / 3) for a, b, c in zip(pts, pts[1:], pts[2:])] + [pts[-1]]
        n = len(pts) - 1
        half = [WORD_HALF * (0.55 + 0.72 * abs(math.sin(math.atan2(t[1], t[0]) - 0.7))) * min(1, 0.45 + i / 3, 0.45 + (n - i) / 3)
                for i, t in enumerate(tangents(pts))]
        out.append((pts, half))
    return out, (x - 1 + SLANT * 7 + 1.4) * WORD_UNIT


ORDER = ["fountain", "ballpoint", "fineliner", "highlighter", "eraser", "lasso", "caret"]
ACTIONS = ["undo", "redo", "fit", "more", "grip"]
HOME = ["settings", "tablet", "nibplus", "note", "canvas", "search", "archive", "bin", "move", "rename", "share", "import", "back",
        "close", "check", "boxlasso", "copy", "cut", "duplicate", "style", "paste", "sidebar", "trackpad", "eye", "mode_draw", "mode_type"]
NOTEBOOK_GLYPHS = ["folder", "book", "star", "heart", "flask", "code", "house", "briefcase", "flag", "bolt", "cap", "music"]  # as the core's list
ROWS = ["inbox"] + NOTEBOOK_GLYPHS + ["row_archive", "row_bin"]
PAGE = ["page_stop", "page_fold", "page_open", "page_pin", "page_close", "page_replay", "page_bin", "page_send", "page_more"]
TYPING = ["bold", "italic", "heading", "bullets", "todo", "indent", "outdent", "slash", "hidekeys"]
SLASH = ["lines", "numbered", "quote", "dashes", "strike", "link", "calendar", "clock"]
CHROME = ["blank", "forward", "chevron", "plus", "minus", "folderplus", "key", "laptop", "attention", "restore", "minimap"] + TYPING + SLASH
DRAWINGS = ["art_ring", "art_circle", "art_wifi", "art_bluetooth", "art_slash", "art_phone", "art_page", "art_scrawl", "art_sun", "art_moon"]
GLYPHS = ORDER + ["ailasso"] + ACTIONS + HOME + ROWS + PAGE + CHROME + DRAWINGS
# Glyphs only the phone draws (the library's rows and the like): the Mac's file leaves them out.
PHONE_ONLY = {"trackpad", "inbox", "star", "heart", "flask", "house", "briefcase", "bolt", "cap", "music", "row_archive", "row_bin", "laptop", "indent", "outdent", "slash", "hidekeys", "attention"}
MAC_ONLY = {"forward", "folderplus", "key", "mode_draw", "mode_type"} | set(SLASH) | set(DRAWINGS)

OPTICAL = {"highlighter": 0.9, "eraser": 0.92}
CENTRE = {"fountain", "ballpoint", "fineliner", "highlighter", "eraser", "lasso", "caret"} | set(HOME) | set(ROWS) | set(PAGE) | set(CHROME) | {"ailasso"}


def outline(core, half):
    """The filled outline of a strand: left side going forward, right side coming back."""
    tg = tangents(core)
    left = [(p[0] - t[1] * h, p[1] + t[0] * h) for p, t, h in zip(core, tg, half)]
    right = [(p[0] + t[1] * h, p[1] - t[0] * h) for p, t, h in zip(core, tg, half)]
    return left + right[::-1]


def render(name, weight=1.0, more=0, spread=1.0, reach=1.0):
    """The strands of a glyph on the 24 grid, in drawing order: [(centreline, half-widths)], tools centred by their visual bounds."""
    h = heads()[name]
    rng = random.Random(sum(ord(c) * (i + 3) for i, c in enumerate(name)) * 7919)
    strands = []
    def do(part, place):
        w = (part["w"][0] * weight, part["w"][1] * weight)
        if "loop" in part:
            cx, cy, rx, ry, tilt = part["loop"]
            wild = part.get("wild", 1.0)
            for _ in range(part["n"] + (1 if more else 0)):
                k = 1 + rng.uniform(-0.18, 0.16) * wild
                if part.get("dot"): k = rng.uniform(0.2, 1.0)        # passes at every radius, so the scribble fills in
                a0 = rng.uniform(0, 360); turn = rng.uniform(1.05, 1.35)
                pts = arc(cx + rng.uniform(-.28, .28) * spread * wild, cy + rng.uniform(-.28, .28) * spread * wild, rx * k, ry * (1 + rng.uniform(-0.22, 0.1) * wild), a0, a0 + 360 * turn, tilt + rng.uniform(-25, 25) * min(1, wild * 2) * (0.3 if rx > 4 else 1), n=64 if rx > 2 else 24)
                if place: pts = rot(pts, place[0], 0, 0); pts = [(x + place[1], y + place[2]) for x, y in pts]
                strands.append(strand(pts, rng, w, 0.0, (0, 0), closed=True))
        else:
            pts = part["pts"]
            if place: pts = rot(pts, place[0], 0, 0); pts = [(x + place[1], y + place[2]) for x, y in pts]
            pinch = part.get("pinch"); pinch = rng.randrange(2) if pinch is None else pinch
            fan = part["fan"] * (0.35 if part["n"] == 1 else spread)      # a lone strand stays on its line
            for i in range(part["n"] + (more if part["n"] > 1 else 0)):
                strands.append(strand(pts, rng, w, fan * (0.3 if i == 0 else 1.0), part["over"], pinch=pinch, anchor=i == 0, reach=reach))
    for part in h["parts"]: do(part, h["place"])
    for part in h.get("flat", []): do(part, None)
    dx = dy = 0.0
    if name in CENTRE:
        polys = [outline(c, hw) for c, hw in strands]
        xs = [x for p in polys for x, _ in p]; ys = [y for p in polys for _, y in p]
        dx, dy = 12 - (min(xs) + max(xs)) / 2, 12 - (min(ys) + max(ys)) / 2
    k = OPTICAL.get(name, 1.0)                                      # the two with a mark under them are drawn a little smaller, to stay inside the disc
    place = lambda p: (12 + (p[0] + dx - 12) * k, 12 + (p[1] + dy - 12) * k)
    return [([place(p) for p in c], [x * k for x in hw]) for c, hw in strands]


def art(name):
    if name in DRAWINGS:
        return drawings()[name]
    return render(name, **(ROW_PARAMS if name in ROWS or name in CHROME[2:] else PAGE_PARAMS if name in PAGE or name.startswith("mode_") else PARAMS))


# ---- the Mac's settings drawings: the radio badges and the pictures beside its settings ----
def drawings():
    """Drawn on a 48 grid (they show large) and halved to the sheet. Seeded per drawing, never centred: their parts must line up."""
    def strands(pts, seed, n=3, w=(0.22, 0.42), fan=0.34, over=(0.1, 0.9)):
        rng = random.Random(seed)
        return [strand(pts, rng, w, fan * (0.3 if i == 0 else 1.0), over, anchor=i == 0) for i in range(n)]
    def walk(corners, seed): return [t for i, (a, b) in enumerate(zip(corners, corners[1:])) for t in strands(line(a, b), seed + i)]
    def squircle():
        pts = []
        for i in range(241):
            a = -math.pi / 2 + 2 * math.pi * i / 240
            c, s = math.cos(a), math.sin(a)
            r = 22 / (abs(c) ** 2.5 + abs(s) ** 2.5) ** (1 / 2.5)
            pts.append((24 + r * c, 24 + r * s))
        return pts
    wifi = strands(arc(24, 35, 1.1, 1.1, 0, 420), 51, 3, (0.45, 0.6), 0.2, (0, 0.2))
    for i, r in enumerate((6, 11, 16, 21)):
        wifi += strands(arc(24, 35, r, r * 0.95, 228, 312), 52 + i, 3, (0.24, 0.46), 0.4)
    top, bottom, a, b, c, d = (24, 10), (24, 38), (31, 17.5), (31, 30.5), (16.5, 17.5), (16.5, 30.5)
    bluetooth = [t for i, (p, q) in enumerate(((top, bottom), (c, b), (b, bottom), (d, a), (a, top)))
                 for t in strands(line(p, q), 63 + i, 3, (0.24, 0.46), 0.32, (0.1, 1.1))]
    sun = strands(arc(15, 24, 6, 6, -30, 400), 90)
    for i in range(8):
        t = i * math.pi / 4
        sun += strands(line((15 + 9 * math.cos(t), 24 + 9 * math.sin(t)), (15 + 13 * math.cos(t), 24 + 13 * math.sin(t))), 91 + i, 2)
    art = {
        # two strands a dash, clockwise from the top: the Mac fills it as a meter and sends a light round it
        "art_ring": [t for i, p in enumerate(dashes(squircle(), 6.4, 5.0)) for t in strands(p, 11 + i, 2, (0.16, 0.34), 0.22, (0.0, 0.3))],
        "art_circle": strands(squircle(), 40, 2, (0.16, 0.34), 0.22, (0.3, 1.2)),
        "art_wifi": [([(x, y - 1) for x, y in c], h) for c, h in wifi],
        "art_bluetooth": bluetooth,
        "art_slash": strands(line((6, 43), (44, 4)), 77, 3, (0.28, 0.5), 0.3, (0.2, 1.4)),
        "art_phone": walk([(17, 10), (31, 10), (31, 38), (17, 38), (17, 10)], 60) + strands(line((21, 34), (27, 34)), 66),
        "art_page": walk([(10, 8), (32, 8), (32, 40), (10, 40), (10, 8)], 70),
        "art_scrawl": strands(spline([(14, 26), (20, 18), (23, 30), (29, 21), (36, 27), (44, 17)]), 80, 3, (0.3, 0.52), 0.25),
        "art_sun": sun,
        "art_moon": strands(spline([(37, 14), (31, 18), (31, 28), (37, 33), (44, 31), (39, 27), (36, 21), (37, 14)]), 99, 4),
    }
    return {n: [([(x / 2, y / 2) for x, y in c], [h / 2 for h in half]) for c, half in s] for n, s in art.items()}


# ---- encoding ----
def q(v, unit): return int(round(v * unit))


def encode(strands):
    """(base64 text, point count, checksum) for one glyph's strands."""
    blob = struct.pack("<H", len(strands))
    total = checksum = 0
    for core, half in strands:
        blob += struct.pack("<HH", len(core), q(plen(core), LEN_UNIT))
        for (x, y), h in zip(core, half):
            t = (q(x, POS_UNIT), q(y, POS_UNIT), q(h, POS_UNIT))
            blob += struct.pack("<hhh", *t)
            checksum += sum(t)
        total += len(core)
    return base64.b64encode(blob).decode(), total, checksum


# ---- writers ----
def emit(path, text):
    """Writes a text output, or with --check fails when the committed one differs."""
    if "--check" in sys.argv:
        if not os.path.exists(path) or open(path).read() != text:
            sys.exit(f"Stale generated file: {path}")
    else:
        open(path, "w").write(text)


def path_d(strands):
    return "".join("M" + "L".join(f"{x:.2f},{y:.2f}" for x, y in outline(c, hw)) + "Z" for c, hw in strands)


def svg(strands, dark=False):
    paper, ink = (NIGHT, BONE_INK) if dark else (BONE, INK)
    return (f'<svg xmlns="http://www.w3.org/2000/svg" width="{SHEET * 8}" height="{SHEET * 8}" viewBox="0 0 {SHEET} {SHEET}">'
            f'<rect width="{SHEET}" height="{SHEET}" fill="{paper}"/><path d="{path_d(strands)}" fill="{ink}"/></svg>\n')


def write_kotlin(enc, words):
    rows = []
    glyphs = [n for n in GLYPHS if n not in MAC_ONLY]
    for n in glyphs + list(WORDS):
        b64, pts, chk = enc[n]
        assert len(b64) < 60000, f"{n} is too long for one JVM string constant"
        rows.append(f'    private const val {n.upper()}_DATA = "{b64}"')
    arts = "\n".join(f'    val {n.upper()} = PenArt("{n}", {n.upper()}_DATA, {enc[n][1]}, {enc[n][2]})' for n in glyphs)
    lettered = "\n".join(f'    val {n.upper()} = PenWord(PenArt("{n}", {n.upper()}_DATA, {enc[n][1]}, {enc[n][2]}), {words[n][1]:.3f}f)' for n in WORDS)
    emit(KOTLIN,
        "package dev.syncr.prototype.ui\n\n"
        "// Generated by code/shared/brand/generate-pens.py; do not edit.\n"
        f"// Feathered tool heads and bar actions on a {SHEET} x {SHEET} sheet. One base64 string per glyph (format in the generator's header),\n"
        "// decoded once and lazily; a plain float-array literal this size would overrun the JVM's method limit.\n\n"
        "/** One strand: its centreline length and, per point, x, y and half-width on the sheet ([xyh] holds the triples). */\n"
        "class PenStrand(val length: Float, val xyh: FloatArray) {\n    val count: Int get() = xyh.size / 3\n}\n\n"
        "/** A glyph: its strands in drawing order, decoded on first use. [points] and [checksum] come from the generator, for the tests. */\n"
        "class PenArt(val name: String, private val data: String, val points: Int, val checksum: Int) {\n"
        "    val strands: List<PenStrand> by lazy(LazyThreadSafetyMode.PUBLICATION) { PenArtCodec.decode(data) }\n}\n\n"
        "/** A lettered word: its strands on a sheet [PenArtData.WORD_HEIGHT] high and [width] wide. */\n"
        "class PenWord(val art: PenArt, val width: Float)\n\n"
        f"object PenArtData {{\n    const val WIDTH = {SHEET}f\n    const val HEIGHT = {SHEET}f\n\n"
        + "\n".join(rows) + "\n\n" + arts + f"\n\n    const val WORD_HEIGHT = {WORD_HEIGHT}f\n" + lettered + "\n}\n")


def write_swift(enc, words):
    rows = []
    for n in GLYPHS:
        if n in PHONE_ONLY: continue
        b64, pts, chk = enc[n]
        sw = "`import`" if n == "import" else n          # a Swift keyword
        rows.append(f'    package static let {sw} = Art(name: "{n}", points: {pts}, checksum: {chk}, data: "{b64}")')
    rows.append("\n    /// A lettered word: its strands on a sheet `wordHeight` high and `width` wide.\n"
                "    package struct Word { package let art: Art; package let width: Double }\n"
                f"    package static let wordHeight = {WORD_HEIGHT}")
    for n in WORDS:
        b64, pts, chk = enc[n]
        first, *rest = n.split("_")
        rows.append(f'    package static let {first}{"".join(r.title() for r in rest)} = Word(art: Art(name: "{n}", points: {pts}, checksum: {chk}, data: "{b64}"), width: {words[n][1]:.3f})')
    emit(SWIFT,
        "// Generated by code/shared/brand/generate-pens.py; do not edit.\n"
        f"// Feathered tool heads and bar actions on a {SHEET} x {SHEET} sheet. One base64 string per glyph (format in the generator's header),\n"
        "// decoded when first used.\n\n"
        "import Foundation\n\n"
        "package enum PenArtData {\n"
        f"    package static let width = {float(SHEET)}, height = {float(SHEET)}\n\n"
        "    /// One strand: its centreline length and, per point, x, y and half-width on the sheet ([xyh] holds the triples).\n"
        "    package struct Strand { package let length: Double; package let xyh: [Double]; package var count: Int { xyh.count / 3 } }\n"
        "    /// A glyph: its strands in drawing order. `points` and `checksum` come from the generator, for the checks.\n"
        "    package struct Art {\n"
        "        package let name: String; package let points: Int; package let checksum: Int; package let strands: [Strand]\n"
        "        init(name: String, points: Int, checksum: Int, data: String) {\n"
        "            self.name = name; self.points = points; self.checksum = checksum; strands = PenArtData.decode(data)\n"
        "        }\n    }\n\n" + "\n".join(rows) + "\n}\n")


def sheet(art_by_name, words, dark, name):
    from PIL import Image, ImageDraw
    cell, pad, ss, cols = 6, 2, 4, 6
    paper, ink = (NIGHT, BONE_INK) if dark else (BONE, INK)
    k = cell * ss
    rows = math.ceil(len(GLYPHS) / cols)
    im = Image.new("RGB", (((SHEET + pad) * cols + pad) * k, ((SHEET + pad) * rows + pad + SHEET) * k), paper)
    d = ImageDraw.Draw(im)
    for n, nm in enumerate(GLYPHS):
        ox, oy = (pad + (n % cols) * (SHEET + pad)) * k, (pad + (n // cols) * (SHEET + pad)) * k
        for c, hw in art_by_name[nm]:
            d.polygon([(ox + x * k, oy + y * k) for x, y in outline(c, hw)], fill=ink)
    at = pad
    for strands, width in words:                                  # the lettered words, in a strip under the glyphs
        for c, hw in strands:                                     # as quads: a looping stroke crosses itself, which Pillow would hollow
            pts = [((at + x * 2.8) * k, (pad + rows * (SHEET + pad) + y * 2.8) * k) for x, y in outline(c, hw)]
            for i in range(len(c) - 1):
                d.polygon([pts[i], pts[i + 1], pts[-i - 2], pts[-i - 1]], fill=ink)
        at += width * 2.8 + 6
    im.resize((im.width // ss, im.height // ss), Image.LANCZOS).save(os.path.join(PENS, name))


def main():
    check = "--check" in sys.argv
    if not check:
        os.makedirs(PENS, exist_ok=True)
    arts = {n: art(n) for n in GLYPHS}
    words = {n: word(n) for n in WORDS}
    enc = {n: encode(arts[n]) for n in GLYPHS}
    enc.update({n: encode(words[n][0]) for n in WORDS})
    for n in GLYPHS:
        emit(os.path.join(PENS, f"{n}.svg"), svg(arts[n]))
    write_kotlin(enc, words)
    write_swift(enc, words)
    if check:
        print("pen art: OK")
        return
    sheet(arts, words.values(), False, "sheet-light.png")
    sheet(arts, words.values(), True, "sheet-dark.png")
    print("glyphs:", ", ".join(f"{n} {len(arts[n])} strands {enc[n][1]} points {len(enc[n][0])} chars" for n in GLYPHS))


if __name__ == "__main__":
    main()
