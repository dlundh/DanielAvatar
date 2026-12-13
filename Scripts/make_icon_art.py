"""Draws Scripts/AppIcon-1024.png — the friendly face (Warm): two eyes, and a voice waveform for a mouth
that curves into a smile. Needs: pip install cairocffi.  Then Scripts/make_icon.sh builds the .icns."""
import math, sys, os
import cairocffi as cairo

S, M, BODY = 1024, 100, 824

def squircle(c, x, y, w, h, n=5.0, steps=360):
    cx, cy, a, b = x + w / 2, y + h / 2, w / 2, h / 2
    for i in range(steps + 1):
        t = 2 * math.pi * i / steps
        ct, st = math.cos(t), math.sin(t)
        px = cx + a * math.copysign(abs(ct) ** (2 / n), ct)
        py = cy + b * math.copysign(abs(st) ** (2 / n), st)
        (c.move_to if i == 0 else c.line_to)(px, py)
    c.close_path()

def base(c, top, bottom):
    for i in range(24, 0, -1):
        squircle(c, M - i * 0.3, M + 14 + i * 0.2, BODY + i * 0.6, BODY + i * 0.6)
        c.set_source_rgba(0, 0, 0, 0.018); c.fill()
    squircle(c, M, M, BODY, BODY)
    c.save(); c.clip_preserve()
    g = cairo.LinearGradient(0, M, 0, M + BODY)
    g.add_color_stop_rgb(0, *top); g.add_color_stop_rgb(1, *bottom)
    c.set_source(g); c.fill()

def finish(c):
    sh = cairo.LinearGradient(0, M, 0, M + BODY * 0.5)
    sh.add_color_stop_rgba(0, 1, 1, 1, 0.12); sh.add_color_stop_rgba(1, 1, 1, 1, 0)
    squircle(c, M, M, BODY, BODY); c.set_source(sh); c.fill()
    c.restore()
    squircle(c, M + 1.5, M + 1.5, BODY - 3, BODY - 3)
    c.set_source_rgba(1, 1, 1, 0.12); c.set_line_width(3); c.stroke()

def pill(c, x, cy, w, h, grad=None, rgba=None):
    r = w / 2
    c.new_sub_path(); c.arc(x, cy - h / 2 + r, r, math.pi, 0); c.arc(x, cy + h / 2 - r, r, 0, math.pi); c.close_path()
    if grad: c.set_source(grad)
    else: c.set_source_rgba(*rgba)
    c.fill()

def wave(c, cx, cy, heights, step, w, col_top, col_bot):
    n = len(heights)
    for i, h in enumerate(heights):
        x = cx + (i - (n - 1) / 2) * step
        g = cairo.LinearGradient(0, cy - h / 2, 0, cy + h / 2)
        g.add_color_stop_rgb(0, *col_top); g.add_color_stop_rgb(1, *col_bot)
        pill(c, x, cy, w, h, grad=g)


def glow(c, x, y, r, rgba):
    g = cairo.RadialGradient(x, y, 10, x, y, r)
    g.add_color_stop_rgba(0, *rgba); g.add_color_stop_rgba(1, rgba[0], rgba[1], rgba[2], 0)
    c.set_source(g); c.paint()

# 2 — Warm: coral to plum, all-white face, a little happier (eyes tilted, wave smiles)
def v2(path):
    s = cairo.ImageSurface(cairo.FORMAT_ARGB32, S, S); c = cairo.Context(s)
    base(c, (1.0, 0.55, 0.40), (0.55, 0.16, 0.50))
    glow(c, 512, 440, 420, (1, 0.95, 0.85, 0.22))
    for ex in (404, 620):
        pill(c, ex, 430, 96, 150, rgba=(1, 1, 1, 1))
    hs = [60, 100, 140, 160, 140, 100, 60]
    for i, h in enumerate(hs):
        x = 512 + (i - 3) * 52
        dy = -abs(i - 3) * 12          # outer bars sit higher: the waveform curves into a smile
        pill(c, x, 660 + dy, 34, h, rgba=(1, 1, 1, 0.96))
    finish(c); s.write_to_png(path)


v2(os.path.join(os.path.dirname(os.path.abspath(__file__)), "AppIcon-1024.png"))
