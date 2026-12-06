#!/usr/bin/env python3
"""生成两张默认壁纸：宣纸·昼 / 墨蓝·夜。

纯标准库手写 PNG，先以 1280x800 绘制，再用 sips 整数倍放大到 2560x1600，
线条柔和且生成迅速。可重复运行，结果确定。
"""

import math
import random
import struct
import subprocess
import sys
import zlib
from pathlib import Path

W, H = 1280, 800
SCALE = 2


def chunk(tag: bytes, data: bytes) -> bytes:
    return (struct.pack(">I", len(data)) + tag + data
            + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF))


def write_png(path: Path, width: int, height: int, rows: list) -> None:
    raw = b"".join(b"\x00" + bytes(row) for row in rows)
    header = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    png = (b"\x89PNG\r\n\x1a\n"
           + chunk(b"IHDR", header)
           + chunk(b"IDAT", zlib.compress(raw, 6))
           + chunk(b"IEND", b""))
    path.write_bytes(png)


def mix(a, b, t):
    return tuple(int(a[i] + (b[i] - a[i]) * t) for i in range(3))


def render(mode: str, path: Path) -> None:
    night = mode == "night"
    if night:
        top, bottom = (22, 32, 41), (43, 58, 68)
        orb = (218, 203, 170)
        ridges = [(0.605, (38, 53, 62)), (0.715, (28, 41, 50)), (0.830, (17, 27, 35))]
        texture_amp = 2.0
    else:
        top, bottom = (225, 217, 201), (241, 236, 225)
        orb = (193, 138, 113)
        ridges = [(0.605, (172, 180, 171)), (0.715, (143, 155, 147)), (0.830, (110, 125, 119))]
        texture_amp = 2.6

    cx, cy, radius = W * 0.715, H * 0.285, H * 0.075
    halo = radius * 1.9

    sin_x = [math.sin(x * 0.013) for x in range(W)]
    cos_y = [math.cos(y * 0.019) for y in range(H)]
    sin_y = [math.sin(y * 0.007) for y in range(H)]

    ridge_lines = []
    for index, (base, _) in enumerate(ridges):
        phase = 0.8 + index * 1.7
        line = []
        for x in range(W):
            offset = (0.036 * math.sin(x * 0.0041 + phase)
                      + 0.019 * math.sin(x * 0.0107 + phase * 1.6)
                      + 0.008 * math.sin(x * 0.0233 + phase * 0.7))
            line.append((base + offset) * H)
        ridge_lines.append(line)

    rng = random.Random(20261109)
    stars = [(rng.randrange(0, W), rng.randrange(0, int(H * 0.55)), rng.choice([1, 1, 2]))
             for _ in range(70)] if night else []
    star_rows = {}
    for sx, sy, sr in stars:
        for dy in range(-sr, sr + 1):
            star_rows.setdefault(sy + dy, []).append((sx, sr))

    rows = []
    for y in range(H):
        row = bytearray(W * 3)
        t = y / (H - 1)
        bg = mix(top, bottom, t)
        paper = sin_y[y]

        dy = y - cy
        orb_half = math.sqrt(max(0.0, radius * radius - dy * dy)) if abs(dy) < radius else -1
        halo_half = math.sqrt(max(0.0, halo * halo - dy * dy)) if abs(dy) < halo else -1

        for x in range(W):
            grain = sin_x[x] * paper * texture_amp
            r, g, b = (bg[0] + grain, bg[1] + grain, bg[2] + grain)

            # 月晕／日晕
            if halo_half > 0 and abs(x - cx) < halo_half:
                d = math.hypot(x - cx, dy) / halo
                k = max(0.0, 1.0 - d) ** 2 * (0.20 if night else 0.13)
                r, g, b = mix((r, g, b), orb, k)

            # 星点
            if night and y in star_rows:
                for sx, sr in star_rows[y]:
                    if abs(x - sx) <= sr:
                        r += 26
                        g += 26
                        b += 22

            # 日／月本体
            if orb_half > 0 and abs(x - cx) < orb_half:
                d = math.hypot(x - cx, dy) / radius
                k = min(1.0, (1.0 - d) * 14)
                r, g, b = (r + (orb[0] - r) * k,
                           g + (orb[1] - g) * k,
                           b + (orb[2] - b) * k)

            # 三层远山，由远及近依次覆盖
            for index, (_, color) in enumerate(ridges):
                if y >= ridge_lines[index][x]:
                    shade = (y - ridge_lines[index][x]) / H * (7 if night else 5)
                    r = color[0] + shade + sin_x[x] * 1.2
                    g = color[1] + shade + sin_x[x] * 1.2
                    b = color[2] + shade + sin_x[x] * 1.2

            i = x * 3
            row[i] = max(0, min(255, int(r)))
            row[i + 1] = max(0, min(255, int(g)))
            row[i + 2] = max(0, min(255, int(b)))
        rows.append(row)

    write_png(path, W, H, rows)
    subprocess.run(["/usr/bin/sips", "-z", str(H * SCALE), str(W * SCALE),
                    str(path), "--out", str(path)],
                   check=True, stdout=subprocess.DEVNULL)


def main() -> None:
    out = Path(sys.argv[1] if len(sys.argv) > 1 else ".").expanduser().resolve()
    out.mkdir(parents=True, exist_ok=True)
    for mode, name in (("light", "宣纸·昼.png"), ("night", "墨蓝·夜.png")):
        target = out / name
        print(f"生成 {name} …", flush=True)
        render(mode, target)
        print(f"完成 {target}  ({target.stat().st_size // 1024} KB)")
    print("两张壁纸已就绪。")


if __name__ == "__main__":
    main()
