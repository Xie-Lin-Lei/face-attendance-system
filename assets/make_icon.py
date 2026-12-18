# -*- coding: utf-8 -*-
"""生成应用图标 assets/app.ico（纯 Python，无第三方依赖）。

设计：蓝色渐变圆角方块 + 白色笑脸（对应页面品牌 logo）+ 右下角绿色对勾徽标。
同时输出 assets/app_preview.png（256x256）便于预览。

用法：python assets/make_icon.py
"""
import math
import os
import struct
import sys
import zlib

W = 512  # 母版分辨率（后续按面积平均缩放，自带抗锯齿）

R = bytearray(W * W)
G = bytearray(W * W)
B = bytearray(W * W)
A = bytearray(W * W)

RECT_X0, RECT_Y0, RECT_X1, RECT_Y1, RECT_RAD = 28.0, 28.0, 484.0, 484.0, 110.0


def in_rounded_rect(px, py):
    cx = min(max(px, RECT_X0 + RECT_RAD), RECT_X1 - RECT_RAD)
    cy = min(max(py, RECT_Y0 + RECT_RAD), RECT_Y1 - RECT_RAD)
    dx = px - cx
    dy = py - cy
    return dx * dx + dy * dy <= RECT_RAD * RECT_RAD


def set_px(x, y, cr, cg, cb):
    i = y * W + x
    R[i] = cr
    G[i] = cg
    B[i] = cb
    A[i] = 255


def draw_rounded_bg():
    top = (63, 131, 247)     # #3F83F7
    bottom = (30, 64, 175)   # #1E40AF
    for y in range(W):
        py = y + 0.5
        for x in range(W):
            px = x + 0.5
            if not in_rounded_rect(px, py):
                continue
            t = 0.65 * (py - RECT_Y0) / (RECT_Y1 - RECT_Y0) + 0.35 * (px - RECT_X0) / (RECT_X1 - RECT_X0)
            t = min(1.0, max(0.0, t))
            set_px(x, y,
                   int(round(top[0] + (bottom[0] - top[0]) * t)),
                   int(round(top[1] + (bottom[1] - top[1]) * t)),
                   int(round(top[2] + (bottom[2] - top[2]) * t)))


def draw_ring(cx, cy, radius, half_width, color):
    outer = radius + half_width
    inner = radius - half_width
    x0 = max(0, int(math.floor(cx - outer)) - 1)
    x1 = min(W - 1, int(math.ceil(cx + outer)) + 1)
    y0 = max(0, int(math.floor(cy - outer)) - 1)
    y1 = min(W - 1, int(math.ceil(cy + outer)) + 1)
    outer2 = outer * outer
    inner2 = inner * inner
    for y in range(y0, y1 + 1):
        py = y + 0.5
        for x in range(x0, x1 + 1):
            px = x + 0.5
            if not in_rounded_rect(px, py):
                continue
            d2 = (px - cx) ** 2 + (py - cy) ** 2
            if inner2 <= d2 <= outer2:
                set_px(x, y, *color)


def draw_disc(cx, cy, radius, color, clip=True):
    x0 = max(0, int(math.floor(cx - radius)) - 1)
    x1 = min(W - 1, int(math.ceil(cx + radius)) + 1)
    y0 = max(0, int(math.floor(cy - radius)) - 1)
    y1 = min(W - 1, int(math.ceil(cy + radius)) + 1)
    r2 = radius * radius
    for y in range(y0, y1 + 1):
        py = y + 0.5
        for x in range(x0, x1 + 1):
            px = x + 0.5
            if (px - cx) ** 2 + (py - cy) ** 2 <= r2:
                if (not clip) or in_rounded_rect(px, py):
                    set_px(x, y, *color)


def draw_bezier_stroke(p0, p1, p2, half_width, color, steps=48):
    pts = []
    for i in range(steps + 1):
        t = i / steps
        mt = 1 - t
        pts.append((mt * mt * p0[0] + 2 * mt * t * p1[0] + t * t * p2[0],
                    mt * mt * p0[1] + 2 * mt * t * p1[1] + t * t * p2[1]))
    xs = [p[0] for p in pts]
    ys = [p[1] for p in pts]
    x0 = max(0, int(math.floor(min(xs) - half_width)) - 1)
    x1 = min(W - 1, int(math.ceil(max(xs) + half_width)) + 1)
    y0 = max(0, int(math.floor(min(ys) - half_width)) - 1)
    y1 = min(W - 1, int(math.ceil(max(ys) + half_width)) + 1)
    h2 = half_width * half_width
    segs = list(zip(pts, pts[1:]))
    for y in range(y0, y1 + 1):
        py = y + 0.5
        for x in range(x0, x1 + 1):
            px = x + 0.5
            if not in_rounded_rect(px, py):
                continue
            for (ax, ay), (bx, by) in segs:
                vx = bx - ax
                vy = by - ay
                wx = px - ax
                wy = py - ay
                l2 = vx * vx + vy * vy
                t = 0.0 if l2 == 0 else max(0.0, min(1.0, (wx * vx + wy * vy) / l2))
                dx = wx - t * vx
                dy = wy - t * vy
                if dx * dx + dy * dy <= h2:
                    set_px(x, y, *color)
                    break


def draw_polyline_stroke(points, half_width, color):
    h2 = half_width * half_width
    xs = [p[0] for p in points]
    ys = [p[1] for p in points]
    x0 = max(0, int(math.floor(min(xs) - half_width)) - 1)
    x1 = min(W - 1, int(math.ceil(max(xs) + half_width)) + 1)
    y0 = max(0, int(math.floor(min(ys) - half_width)) - 1)
    y1 = min(W - 1, int(math.ceil(max(ys) + half_width)) + 1)
    segs = list(zip(points, points[1:]))
    for y in range(y0, y1 + 1):
        py = y + 0.5
        for x in range(x0, x1 + 1):
            px = x + 0.5
            if not in_rounded_rect(px, py):
                continue
            for (ax, ay), (bx, by) in segs:
                vx = bx - ax
                vy = by - ay
                wx = px - ax
                wy = py - ay
                l2 = vx * vx + vy * vy
                t = 0.0 if l2 == 0 else max(0.0, min(1.0, (wx * vx + wy * vy) / l2))
                dx = wx - t * vx
                dy = wy - t * vy
                if dx * dx + dy * dy <= h2:
                    set_px(x, y, *color)
                    break


def build_master():
    white = (255, 255, 255)
    draw_rounded_bg()
    # 笑脸（与页面品牌 SVG 一致的圆脸 + 眼睛 + 微笑）
    draw_ring(256.0, 232.0, 122.0, 14.5, white)
    draw_disc(212.0, 208.0, 17.0, white)
    draw_disc(300.0, 208.0, 17.0, white)
    draw_bezier_stroke((186.0, 276.0), (256.0, 336.0), (326.0, 276.0), 13.5, white)
    # 右下角对勾徽标
    draw_disc(384.0, 384.0, 87.0, white, clip=False)
    draw_disc(384.0, 384.0, 77.0, (34, 197, 94), clip=False)
    draw_polyline_stroke([(348.0, 386.0), (375.0, 413.0), (428.0, 356.0)], 16.0, white)


def area_resize(nw, nh):
    """从母版 W×W 做面积平均缩放（预乘 alpha），返回 RGBA bytearray"""
    out = bytearray(nw * nh * 4)
    sx = W / nw
    sy = W / nh
    for oy in range(nh):
        y0 = oy * sy
        y1 = (oy + 1) * sy
        iy0 = int(y0)
        iy1 = min(W, int(math.ceil(y1)))
        wy = [min(y1, iy + 1) - max(y0, iy) for iy in range(iy0, iy1)]
        for ox in range(nw):
            x0 = ox * sx
            x1 = (ox + 1) * sx
            ix0 = int(x0)
            ix1 = min(W, int(math.ceil(x1)))
            wx = [min(x1, ix + 1) - max(x0, ix) for ix in range(ix0, ix1)]
            sr = sg = sb = sa = wtot = 0.0
            for iy in range(iy0, iy1):
                wv = wy[iy - iy0]
                row = iy * W
                for ix in range(ix0, ix1):
                    w = wv * wx[ix - ix0]
                    i = row + ix
                    av = A[i]
                    if av:
                        sr += R[i] * av * w
                        sg += G[i] * av * w
                        sb += B[i] * av * w
                        sa += av * w
                    wtot += w
            idx = (oy * nw + ox) * 4
            if sa > 0:
                out[idx] = int(round(sr / sa))
                out[idx + 1] = int(round(sg / sa))
                out[idx + 2] = int(round(sb / sa))
                out[idx + 3] = int(round(sa / wtot))
            else:
                out[idx + 3] = 0
    return out


def make_dib(size, rgba):
    """32bpp BMP DIB（含 AND 掩码），用于 ICO 条目"""
    mask_stride = ((size + 31) // 32) * 4
    header = struct.pack('<IiiHHIIiiII', 40, size, size * 2, 1, 32, 0,
                         size * size * 4 + mask_stride * size, 0, 0, 0, 0)
    xor_rows = []
    and_rows = []
    for y in range(size - 1, -1, -1):
        row = bytearray()
        mrow = bytearray(mask_stride)
        for x in range(size):
            i = (y * size + x) * 4
            rr, gg, bb, aa = rgba[i], rgba[i + 1], rgba[i + 2], rgba[i + 3]
            row += bytes((bb, gg, rr, aa))
            if aa < 128:
                mrow[x // 8] |= (0x80 >> (x % 8))
        xor_rows.append(bytes(row))
        and_rows.append(bytes(mrow))
    return header + b''.join(xor_rows) + b''.join(and_rows)


def write_ico(path, images):
    """images: [(size, rgba_bytes), ...]"""
    count = len(images)
    entries = bytearray()
    blobs = bytearray()
    offset = 6 + 16 * count
    for size, rgba in images:
        dib = make_dib(size, rgba)
        wb = 0 if size >= 256 else size
        entries += struct.pack('<BBBBHHII', wb, wb, 0, 0, 1, 32, len(dib), offset)
        blobs += dib
        offset += len(dib)
    header = struct.pack('<HHH', 0, 1, count)
    with open(path, 'wb') as f:
        f.write(header + bytes(entries) + bytes(blobs))


def write_png(path, size, rgba):
    def chunk(tag, data):
        c = struct.pack('>I', len(data)) + tag + data
        return c + struct.pack('>I', zlib.crc32(tag + data) & 0xffffffff)

    raw = bytearray()
    for y in range(size):
        raw.append(0)
        raw += rgba[y * size * 4:(y + 1) * size * 4]
    ihdr = struct.pack('>IIBBBBB', size, size, 8, 6, 0, 0, 0)
    png = b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', ihdr) + chunk(b'IDAT', zlib.compress(bytes(raw), 9)) + chunk(b'IEND', b'')
    with open(path, 'wb') as f:
        f.write(png)


def main():
    here = os.path.dirname(os.path.abspath(__file__))
    build_master()
    sizes = [16, 24, 32, 48, 64, 128, 256]
    images = []
    resized = {}
    for s in sizes:
        rgba = area_resize(s, s)
        resized[s] = rgba
        images.append((s, rgba))
    ico_path = os.path.join(here, 'app.ico')
    write_ico(ico_path, images)
    png_path = os.path.join(here, 'app_preview.png')
    write_png(png_path, 256, resized[256])
    print('ICO=%s bytes=%d' % (ico_path, os.path.getsize(ico_path)))
    print('PNG=%s bytes=%d' % (png_path, os.path.getsize(png_path)))
    return 0


if __name__ == '__main__':
    sys.exit(main())
