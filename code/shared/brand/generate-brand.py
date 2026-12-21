#!/usr/bin/env python3
"""Syncr brand generator: the handwritten mark, the signature and the icons, from three centrelines.

A port of the design page's script (tasks/_shared/design/handwritten/review-final.html: sample, ribbon, strands, pencil, box,
framed, sig). Every line is a centreline plus a half-width, tapered at both ends; the pencil is seeded strands in the
tool-head recipe. Same seeds, same art, every run. Palette: black ground, bone line, salmon pencil, black only.

Run: python3 code/shared/brand/generate-brand.py [--no-icns | --check]
Writes: Android drawables (launcher, themed, splash, top-band signature), the Mac signature table and Syncr.icns, and
PNG/SVG previews in this folder. --check compares the text outputs and writes nothing; it needs no Pillow (the PNGs
and the icon do).
"""
import math, os, re, shutil, subprocess, sys, tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.normpath(os.path.join(HERE, "..", "..", ".."))
RES = os.path.join(ROOT, "code/android/app/src/main/res")
MAC = os.path.join(ROOT, "code/mac")

NIGHT, BONE, SALMON = "#141414", "#E9E6DF", "#D39999"

# ---- the owner's lines, in the sketch's own pixels (the page's data) ----
MARK = "M503,237 C510,212 515,190 511,174 S478,141 432,140 S250,185 248,248 S318,338 372,380 S458,462 456,506 S400,622 306,652 S172,676 163,648 S206,574 300,546 S520,522 600,566"                  # the S, wide loop, ending at the pencil tip (850 x 780 box)
FRAME = "M96,74 C380,62 640,58 770,66 C832,70 852,112 853,184 C857,360 856,520 850,640 C846,722 800,764 720,767 C480,773 240,770 72,764 C10,760 -20,712 -21,640 C-25,470 -23,300 -16,182 C-12,108 34,74 140,70"                # the phone icon's hand-drawn frame
LOCK = "M503,237 C510,212 515,190 511,174 S478,141 432,140 S250,185 248,248 S318,338 372,380 S458,462 456,506 S400,622 306,652 S172,676 163,648 S206,574 300,546 C313,542 352,528 378,525 C404,522 434,525 456,526 C478,527 493,530 508,533 C523,536 533,540 548,545 C563,550 581,557 598,561 C615,565 613,566 648,568 C683,570 668,576 728,576 C788,576 861,575 928,571 C995,567 1078,557 1128,552 C1178,547 1200,545 1228,540 C1256,535 1282,530 1298,523 C1314,516 1320,504 1325,500"                  # the signature's S and its underline (1330 x 652 box from 110, 84)
YNCR = "M596,506 C598,500 604,482 609,471 C614,461 621,452 627,443 C634,434 643,424 648,419 C654,414 657,413 660,413 C662,413 663,415 663,420 C663,425 659,436 657,445 C655,453 652,464 650,471 C649,478 648,483 649,486 C650,489 654,491 657,492 C660,492 663,491 668,488 C673,485 680,479 687,474 C694,468 701,462 708,454 C715,446 722,436 728,425 C735,414 740,397 745,388 C751,379 759,375 762,373 C765,371 766,370 764,376 C761,381 753,396 747,405 C741,414 734,422 727,431 C721,440 712,447 707,457 C701,466 699,476 695,488 C692,499 689,514 685,528 C681,541 675,557 671,571 C667,585 665,597 661,611 C657,625 652,642 648,655 C643,668 639,680 635,688 C632,696 627,704 625,704 C622,705 621,697 620,691 C619,685 619,678 620,668 C622,658 625,643 629,631 C633,619 638,608 644,595 C651,582 661,566 668,555 C675,544 679,537 685,528 C692,518 700,507 707,498 C714,488 720,479 727,471 C734,462 740,455 746,447 C753,439 758,432 767,424 C775,415 786,402 795,393 C804,384 814,376 821,370 C828,365 833,361 838,360 C843,358 847,358 849,359 C851,360 851,361 850,366 C849,371 846,379 841,390 C836,400 826,417 820,428 C813,439 807,448 800,458 C794,467 785,481 780,488 C775,495 773,499 772,501 C773,499 775,495 780,488 C785,481 794,467 800,458 C807,448 813,439 820,428 C826,417 834,399 841,390 C848,381 855,377 861,373 C868,368 875,363 881,360 C886,358 892,357 896,358 C899,359 902,362 903,366 C903,371 902,377 899,385 C897,393 891,404 887,415 C883,425 878,437 875,448 C872,458 869,469 869,475 C869,481 872,483 875,485 C878,487 881,488 888,487 C895,486 908,482 915,478 C923,474 927,471 935,464 C942,458 953,447 962,438 C970,429 981,419 989,411 C996,403 1002,397 1008,390 C1015,383 1022,377 1029,371 C1035,366 1043,361 1048,358 C1053,354 1059,352 1062,351 C1057,355 1042,369 1034,375 C1026,381 1021,381 1015,386 C1008,391 1000,398 995,404 C990,411 986,418 983,425 C980,432 979,440 979,447 C979,455 981,463 984,468 C987,474 992,476 997,479 C1002,481 1009,483 1016,484 C1022,484 1030,482 1035,482 C1041,481 1044,482 1049,479 C1055,477 1061,471 1068,467 C1074,463 1081,459 1088,454 C1095,450 1102,444 1108,440 C1114,435 1119,433 1125,429 C1130,424 1135,418 1140,412 C1144,405 1149,395 1151,388 C1154,381 1154,375 1156,369 C1158,362 1161,355 1162,350 C1163,345 1163,342 1162,340 C1161,338 1159,336 1158,336 C1156,336 1153,337 1151,339 C1149,341 1146,347 1146,351 C1145,354 1147,356 1150,358 C1152,360 1157,360 1161,361 C1166,362 1171,363 1177,364 C1182,365 1191,368 1193,368 C1192,370 1190,375 1187,381 C1184,387 1178,398 1176,405 C1174,412 1174,419 1174,425 C1175,431 1177,435 1179,439 C1182,443 1185,447 1189,450 C1192,453 1197,458 1201,459 C1206,460 1210,459 1215,458 C1219,456 1223,453 1229,450 C1234,447 1241,444 1247,441 C1253,437 1260,435 1266,430 C1272,426 1282,417 1285,414"                  # the owner's own letters
SIG_BOX = (110, 84, 1330, 652)
HW = 2.5                           # the page's "Regular" line half-width
PHONE_HW = 6.3                     # frame and S on the 108 dp icon: about 0.25 px at 48 dp, the page's 48 px tile
SAFE_R = 33.0                      # dp: the adaptive icon's safe circle (66 dp across), centre 54


# ---- the page's maths ----
class Ribbon(list):
    """A filled outline of a tapered line: left edge out, right edge back. Rasters draw it as quads (it may cross itself)."""


def imul(a, b):
    return (a * b) & 0xFFFFFFFF


def rng(seed):
    s = [seed & 0xFFFFFFFF]

    def r():
        s[0] = (s[0] + 0x6D2B79F5) & 0xFFFFFFFF
        t = imul(s[0] ^ (s[0] >> 15), 1 | s[0])
        t = ((t + imul(t ^ (t >> 7), 61 | t)) & 0xFFFFFFFF) ^ t
        return ((t ^ (t >> 14)) & 0xFFFFFFFF) / 4294967296
    return r


def smooth(x):
    x = max(0.0, min(1.0, x))
    return x * x * (3 - 2 * x)


def sample(d):
    """A path of M, C and S commands as points every 2 units along its length (the page uses getPointAtLength)."""
    tok = re.findall(r"[MCS]|-?\d+\.?\d*", d)
    poly, i, cur, ctl = [], 0, None, None
    while i < len(tok):
        c = tok[i]; i += 1
        if c == "M":
            cur = (float(tok[i]), float(tok[i + 1])); i += 2; ctl = cur; poly.append(cur); continue
        if c == "C":
            n = [(float(tok[i + j]), float(tok[i + j + 1])) for j in (0, 2, 4)]; i += 6; c1, c2, p3 = n
        else:
            n = [(float(tok[i + j]), float(tok[i + j + 1])) for j in (0, 2)]; i += 4
            c1, (c2, p3) = (2 * cur[0] - ctl[0], 2 * cur[1] - ctl[1]), n
        for k in range(1, 201):
            t, u = k / 200, 1 - k / 200
            poly.append(tuple(u ** 3 * cur[a] + 3 * u * u * t * c1[a] + 3 * u * t * t * c2[a] + t ** 3 * p3[a] for a in (0, 1)))
        cur, ctl = p3, c2
    cum = [0.0]
    for a, b in zip(poly, poly[1:]):
        cum.append(cum[-1] + math.dist(a, b))
    n, pts, j = math.ceil(cum[-1] / 2), [], 0
    for k in range(n + 1):
        target = cum[-1] * k / n
        while j < len(cum) - 2 and cum[j + 1] < target:
            j += 1
        f = (target - cum[j]) / ((cum[j + 1] - cum[j]) or 1)
        pts.append((poly[j][0] + (poly[j + 1][0] - poly[j][0]) * f, poly[j][1] + (poly[j + 1][1] - poly[j][1]) * f))
    return pts


def ribbon(pts, hw, tin=.06, tout=.12):
    n, left, right = len(pts) - 1, [], []
    for i in range(n + 1):
        p, q0, q1 = pts[i], pts[max(0, i - 3)], pts[min(n, i + 3)]
        dx, dy = q1[0] - q0[0], q1[1] - q0[1]
        m = math.hypot(dx, dy) or 1
        dx, dy = dx / m, dy / m
        t = i / n
        h = hw * min(.3 + .7 * smooth(t / tin), .22 + .78 * smooth((1 - t) / tout))
        left.append((p[0] - dy * h, p[1] + dx * h)); right.append((p[0] + dy * h, p[1] - dx * h))
    return Ribbon(left + right[::-1])


def quad(a, b, c):
    return [((1 - t) ** 2 * a[0] + 2 * t * (1 - t) * b[0] + t * t * c[0], (1 - t) ** 2 * a[1] + 2 * t * (1 - t) * b[1] + t * t * c[1])
            for t in (k / 8 for k in range(1, 9))]


def strands(a, b, r, n=3, w=1.1, fan=2.4, flick=.07):
    """A few thin strands from a to b: pinched at both ends, bowed a hair, flicking past b. Quadratics are flattened."""
    out = []
    for _ in range(n):
        dx, dy = b[0] - a[0], b[1] - a[1]
        ln = math.hypot(dx, dy); ux, uy = dx / ln, dy / ln; nx, ny = -uy, ux
        o0 = (r() - .5) * fan * .6
        o1 = (r() - .5) * fan * 2
        ext = ln * flick * (.3 + r())
        pre = ln * flick * .6 * r()
        s = (a[0] - ux * pre + nx * o0, a[1] - uy * pre + ny * o0)
        e = (b[0] + ux * ext + nx * o1, b[1] + uy * ext + ny * o1)
        bow = (r() - .5) * ln * .025
        m = ((s[0] + e[0]) / 2 + nx * bow, (s[1] + e[1]) / 2 + ny * bow)
        h = w * (.6 + .7 * r())
        out.append([s] + quad(s, (m[0] + nx * h, m[1] + ny * h), e) + quad(e, (m[0] - nx * h, m[1] - ny * h), s))
    return out


def pencil(kind, w):
    """The pencil, tip at 0,0, pointing down: [(alpha, polygons)]. 'solid' is the small cut."""
    if kind == "solid":
        return [(1, [[(0, 1), (-12, -36), (-12, -206), (12, -206), (12, -36)]])]
    r = rng(11)
    def e(a, b, n, o=1):
        return (o, strands(a, b, r, n=n, w=w))
    layers = [e((-12, -205), (-12, -36), 3), e((12, -205), (12, -36), 3), e((-4, -203), (-3.5, -40), 2, .6),
              e((5, -203), (5, -40), 1, .6), e((-13, -36), (13, -37), 2), e((-12, -36), (0, 1), 3), e((12, -36), (0, 1), 3),
              e((-12, -205), (12, -206), 2), e((-10, -211), (10, -211), 1, .7)]
    return layers + [(1, [[(0, 1), (-3.4, -10), (3.4, -10)]])]


def place(layers, tx, ty, deg, scale=1.0):
    """The page's translate(tx,ty) rotate(deg) scale(scale), for pencil layers."""
    c, s = math.cos(math.radians(deg)), math.sin(math.radians(deg))
    return [(a, [type(p)((tx + scale * (x * c - y * s), ty + scale * (x * s + y * c)) for x, y in p) for p in polys])
            for a, polys in layers]


# ---- scenes: lists of (role, alpha, polygons), role "ink" or "accent", in the sketch's pixels ----
S_PTS, FRAME_PTS, LOCK_PTS, YNCR_PTS = sample(MARK), sample(FRAME), sample(LOCK), sample(YNCR)


def mark(hw, kind):
    return [("ink", 1, [ribbon(S_PTS, hw)])] + [("accent", a, p) for a, p in
            place(pencil(kind, max(.9, hw * .48)), *S_PTS[-1], 15)]


def phone(hw):
    tip = S_PTS[-1]
    return ([("ink", .85, [ribbon(FRAME_PTS, hw * .7, .03, .05)]), ("ink", 1, [ribbon(S_PTS, hw)])]
            + [("accent", a, p) for a, p in place(pencil("feather", max(.9, hw * .48) / 2.9), tip[0] + 22, tip[1] - 14, 23, 2.9)])


def signature(hw, kind):
    return ([("ink", 1, [ribbon(LOCK_PTS, hw, .04, .1), ribbon(YNCR_PTS, hw * .8, .02, .04)])]
            + [("accent", a, p) for a, p in place(pencil(kind, max(.9, hw * .48)), 1325, 500, 15)])


def points(scene):
    return [q for _, _, polys in scene for p in polys for q in p]


def mark_box():
    """The page's box(): a square centred on the visible bounds (the line and the pencil's top corners)."""
    c, s = math.cos(math.radians(15)), math.sin(math.radians(15))
    tip = S_PTS[-1]
    pts = S_PTS + [(tip[0] + x * c - y * s, tip[1] + x * s + y * c) for x, y in ((-13, -224), (13, -224))]
    xs, ys = [p[0] for p in pts], [p[1] for p in pts]
    return (min(xs) + max(xs)) / 2, (min(ys) + max(ys)) / 2, max(max(xs) - min(xs), max(ys) - min(ys))


def mac_k(px):
    """The page's small-cut weights for the Mac icon: heavier lines at 64 px and under."""
    return 1 if px >= 256 else 1.5 if px >= 64 else 2.6 if px >= 32 else 3.6


# ---- writers ----
def emit(path, text):
    """Writes a text output, or with --check fails when the committed one differs."""
    if "--check" in sys.argv:
        if not os.path.exists(path) or open(path).read() != text:
            sys.exit(f"Stale generated file: {path}")
    else:
        open(path, "w").write(text)


def path_data(polys, tx=0.0, ty=0.0, s=1.0):
    return " ".join("M" + " ".join(f"{(x - tx) * s:.1f},{(y - ty) * s:.1f}" for x, y in p) + " Z" for p in map(list, polys))


def vector(name, w, h, vw, vh, layers, comment):
    """layers: (colour, alpha, pathData). Resource strings top out near 32k characters, so a layer splits into paths."""
    body = ""
    for col, alpha, polys, tx, ty, s in layers:
        chunk, size = [], 0
        for p in list(polys) + [None]:
            if p is None or (chunk and size + len(p) * 12 > 24000):
                a = f'\n        android:fillAlpha="{alpha}"' if alpha != 1 else ""
                body += f'    <path\n        android:fillColor="{col}"{a}\n        android:pathData="{path_data(chunk, tx, ty, s)}" />\n'
                chunk, size = [], 0
            if p is not None:
                chunk.append(p); size += len(p) * 12
    emit(os.path.join(RES, "drawable", name),
         f'<?xml version="1.0" encoding="utf-8"?>\n<!-- {comment} Generated by code/shared/brand/generate-brand.py; do not edit. -->\n'
         f'<vector xmlns:android="http://schemas.android.com/apk/res/android"\n    android:width="{w}dp"\n    android:height="{h}dp"\n'
         f'    android:viewportWidth="{vw}"\n    android:viewportHeight="{vh}">\n{body}</vector>\n')


def phone_fit(scene):
    """Centre of the visible bounds, and the scale that puts every point inside the safe circle."""
    pts = points(scene)
    xs, ys = [p[0] for p in pts], [p[1] for p in pts]
    cx, cy = (min(xs) + max(xs)) / 2, (min(ys) + max(ys)) / 2
    return cx, cy, SAFE_R / max(math.dist((cx, cy), p) for p in pts)


def write_android():
    scene = phone(PHONE_HW)
    cx, cy, s = phone_fit(scene)
    tx, ty = cx - 54 / s, cy - 54 / s            # a point maps to (p - t) * s, so the centre lands on 54, 54
    def layers(ink, accent):
        return [(ink if role == "ink" else accent, a, polys, tx, ty, s) for role, a, polys in scene]
    vector("ic_launcher_foreground.xml", 108, 108, 108, 108, layers(BONE, SALMON),
           "Launcher foreground: the framed S with the pencil breaking out of the frame, inside the 66dp safe circle. Black ground is the colour ic_launcher_background.")
    vector("ic_launcher_monochrome.xml", 108, 108, 108, 108, layers("#FF000000", "#FF000000"),
           "Themed-icon layer: the same drawing in one colour; the launcher tints it.")
    vector("ic_splash.xml", 108, 108, 108, 108, layers("@color/syncr_ink", "@color/syncr_accent"),
           "Splash icon: the launcher drawing in the page's ink so it shows in light and dark.")
    x, y, w, h = SIG_BOX
    sig = signature(9, "solid")
    wdp = round(40 * w / h, 1)
    for name, role, col, c in (("syncr_wordmark_ink.xml", "ink", "#FF000000", "the signature's line in one colour, tinted in code"),
                               ("syncr_wordmark_pencil.xml", "accent", SALMON, "the signature's pencil, same viewport as the line")):
        vector(name, wdp, 40, w, h, [(col, a, polys, x, y, 1) for r, a, polys in sig if r == role], f"The small-cut signature: {c}.")


def write_mac_table():
    x, y, w, h = SIG_BOX
    sig = signature(9, "solid")
    paths = {role: path_data([p for r, _, polys in sig if r == role for p in polys], x, y) for role in ("ink", "accent")}
    emit(os.path.join(MAC, "Sources/SyncrMac/BrandWordmarkData.swift"),
         "// Generated by code/shared/brand/generate-brand.py; do not edit.\n"
         "/// The small-cut signature as polygons: `M x,y x,y ... Z` per outline, in a width x height box.\n"
         f"enum BrandWordmarkData {{\n    static let width = {w}, height = {h}\n"
         f"    static let ink = \"{paths['ink']}\"\n    static let accent = \"{paths['accent']}\"\n}}\n")


def svg(scene, vb, bg, ink, accent):
    x, y, w, h = vb
    body = "".join(f'<path d="{path_data(polys)}" fill="{ink if role == "ink" else accent}"'
                   + (f' opacity="{a}"' if a != 1 else "") + "/>" for role, a, polys in scene)
    return (f'<svg xmlns="http://www.w3.org/2000/svg" width="{w / 2:.0f}" height="{h / 2:.0f}" viewBox="{x:.1f} {y:.1f} {w:.1f} {h:.1f}">'
            f'<rect x="{x:.1f}" y="{y:.1f}" width="{w:.1f}" height="{h:.1f}" fill="{bg}"/>{body}</svg>\n')


# ---- rasters (Pillow) ----
def draw_scene(im, scene, to_px, ss, ink, accent):
    """Draws scene layers onto the RGBA image im; to_px maps a scene point to image pixels."""
    from PIL import Image, ImageDraw
    for role, a, polys in scene:
        layer = Image.new("RGBA", im.size, (0, 0, 0, 0))
        d = ImageDraw.Draw(layer)
        col = ink if role == "ink" else accent
        fill = tuple(int(col[i:i + 2], 16) for i in (1, 3, 5)) + (255,)
        for p in polys:
            q = [to_px(pt) for pt in p]
            if isinstance(p, Ribbon):
                n = len(q) // 2
                left, right = q[:n], q[n:][::-1]
                for i in range(n - 1):
                    d.polygon([left[i], left[i + 1], right[i + 1], right[i]], fill=fill)
            else:
                d.polygon(q, fill=fill)
        if a != 1:
            layer.putalpha(layer.getchannel("A").point(lambda v: int(v * a)))
        im.alpha_composite(layer)


def tile(px, draw, round_r=.225, ground=NIGHT, margin=0.0, shadow=False):
    """A px square icon: black rounded body (inset by margin of px), the drawing from draw(img, size, ss) on it."""
    from PIL import Image, ImageDraw, ImageFilter
    ss = max(1, min(4, 2048 // px)); N = px * ss
    base = Image.new("RGBA", (N, N), (0, 0, 0, 0))
    m = margin * N
    body = [m, m, N - m, N - m]
    if shadow:
        sh = Image.new("RGBA", (N, N), (0, 0, 0, 0))
        ImageDraw.Draw(sh).rounded_rectangle([body[0], body[1] + 12 * N / 1024, body[2], body[3] + 12 * N / 1024], radius=round_r * (N - 2 * m), fill=(0, 0, 0, 90))
        base.alpha_composite(sh.filter(ImageFilter.GaussianBlur(14 * N / 1024)))
    ImageDraw.Draw(base).rounded_rectangle(body, radius=round_r * (N - 2 * m), fill=ground)
    draw(base, N, ss)
    return base.resize((px, px), Image.LANCZOS)


def mac_icon(px):
    cx, cy, side = mark_box()
    side *= 1.44                                         # the page's 22% margin each side
    kind = "solid" if px <= 32 else "feather"
    scene = mark(HW * mac_k(px), kind)
    def draw(im, N, ss):
        body = N * 824 / 1024
        draw_scene(im, scene, lambda p: (N / 2 + (p[0] - cx) / side * body, N / 2 + (p[1] - cy) / side * body), ss, BONE, SALMON)
    return tile(px, draw, margin=100 / 1024, shadow=True)


def phone_icon(px):
    scene = phone(PHONE_HW)
    cx, cy, s = phone_fit(scene)
    def draw(im, N, ss):
        draw_scene(im, scene, lambda p: (N / 2 + (p[0] - cx) * s * N / 108, N / 2 + (p[1] - cy) * s * N / 108), ss, BONE, SALMON)
    return tile(px, draw, round_r=.25)


def write_png_previews(icns):
    from PIL import Image, ImageDraw
    big = mac_icon(1024)
    big.save(os.path.join(HERE, "icon-1024.png"))
    # the signature on black, the small cut the apps use
    x, y, w, h = SIG_BOX
    pad, k = 40, 1
    W, H = int(w * k / 2) + 2 * pad, int(h * k / 2) + 2 * pad
    ss = 3
    im = Image.new("RGBA", (W * ss, H * ss), NIGHT)
    draw_scene(im, signature(9, "solid"), lambda p: ((p[0] - x) / 2 * ss + pad * ss, (p[1] - y) / 2 * ss + pad * ss), ss, BONE, SALMON)
    im.resize((W, H), Image.LANCZOS).save(os.path.join(HERE, "wordmark-dark.png"))
    # the sheet: the Mac icon at every cut above, the phone icon (with its safe circle) below
    sizes = (512, 128, 64, 32, 16)
    sheet = Image.new("RGB", (sum(sizes) + 40 * (len(sizes) + 1), 512 + 96 + 512 // 2 + 160), "#2A2927")
    xx = 40
    for s_ in sizes:
        t = mac_icon(s_); sheet.paste(t, (xx, 40 + (512 - s_) // 2), t); xx += s_ + 40
    xx, yy = 40, 40 + 512 + 40
    for s_ in (256, 96, 48):
        t = phone_icon(s_)
        if s_ == 256:
            ImageDraw.Draw(t).ellipse([128 - 33 / 108 * 256, 128 - 33 / 108 * 256, 128 + 33 / 108 * 256, 128 + 33 / 108 * 256], outline="#555")
        sheet.paste(t, (xx, yy + (256 - s_) // 2), t); xx += s_ + 40
    sheet.save(os.path.join(HERE, "icon-preview.png"))
    if not icns:
        return
    if not shutil.which("iconutil"):
        print("iconutil not found; skipping Syncr.icns")
        return
    tmp = tempfile.mkdtemp()
    iconset = os.path.join(tmp, "Syncr.iconset")
    os.makedirs(iconset)
    for s_ in (16, 32, 128, 256, 512):
        mac_icon(s_).save(os.path.join(iconset, f"icon_{s_}x{s_}.png"))
        mac_icon(s_ * 2).save(os.path.join(iconset, f"icon_{s_}x{s_}@2x.png"))
    os.makedirs(os.path.join(MAC, "Resources"), exist_ok=True)
    subprocess.run(["iconutil", "-c", "icns", iconset, "-o", os.path.join(MAC, "Resources/Syncr.icns")], check=True)
    shutil.rmtree(tmp)


def main():
    write_android()
    write_mac_table()
    x, y, w, h = SIG_BOX
    emit(os.path.join(HERE, "wordmark-dark.svg"), svg(signature(9, "solid"), (x - 80, y - 80, w + 160, h + 160), NIGHT, BONE, SALMON))
    if "--check" in sys.argv:
        print("brand: OK")
        return
    write_png_previews("--no-icns" not in sys.argv)
    print("brand: written")


if __name__ == "__main__":
    main()
