#!/usr/bin/env python3
"""从现有的图标资源生成外壳用的图标（src/node/app/icons/）。图标或下面的图形改了才需要运行；要在 macOS 上（用到 iconutil 与 sips）。

- icon.icns、icon.png：应用图标，原样取出；
- icon.ico：Windows 的应用图标，缩成资源管理器与任务栏用的各档大小；
- tray/：菜单栏图标，只有形状（黑色加透明度），颜色由外壳按任务栏的深浅与有没有更新着色。
  macOS 的警告图标用系统的符号；它的许可不允许用在别的平台，Windows 的由这里画。
"""

import pathlib
import shutil
import struct
import subprocess
import tempfile
import zlib

ROOT = pathlib.Path(__file__).resolve().parents[2]
SOURCE = ROOT / "src/node/macos/Resources"
ICONS = ROOT / "src/node/app/icons"


def ico(images: list[tuple[int, bytes]]) -> bytes:
    """Windows Vista 起，图标文件里可以直接放 PNG。"""
    offset = 6 + 16 * len(images)
    entries, data = b"", b""
    for size, png in images:
        entries += struct.pack("<BBBBHHII", size % 256, size % 256, 0, 0, 1, 32, len(png), offset + len(data))
        data += png
    return struct.pack("<HHH", 0, 1, len(images)) + entries + data


def png(size: int, alpha: list[int]) -> bytes:
    def chunk(kind: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

    rows = b"".join(
        b"\0" + b"".join(bytes((0, 0, 0, a)) for a in alpha[y * size : (y + 1) * size]) for y in range(size)
    )
    header = struct.pack(">IIBBBBB", size, size, 8, 6, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(rows, 9)) + chunk(b"IEND", b"")


def segment(px: float, py: float, a: tuple[float, float], b: tuple[float, float]) -> float:
    """点到线段的距离。"""
    dx, dy = b[0] - a[0], b[1] - a[1]
    t = max(0.0, min(1.0, ((px - a[0]) * dx + (py - a[1]) * dy) / (dx * dx + dy * dy)))
    return ((px - a[0] - t * dx) ** 2 + (py - a[1] - t * dy) ** 2) ** 0.5


def warning(x: float, y: float) -> bool:
    """圆角三角形里镂空一个感叹号。坐标在 18×18 的画布上，与菜单栏图标的留白相同。"""
    corners = [(9.0, 3.4), (15.3, 14.2), (2.7, 14.2)]
    edges = list(zip(corners, corners[1:] + corners[:1]))
    inside = all((bx - ax) * (y - ay) - (by - ay) * (x - ax) >= 0 for (ax, ay), (bx, by) in edges)
    radius = 1.7
    if not inside and min(segment(x, y, a, b) for a, b in edges) > radius:
        return False
    stem = segment(x, y, (9.0, 6.9), (9.0, 10.1)) <= 0.95
    dot = (x - 9.0) ** 2 + (y - 12.9) ** 2 <= 1.05**2
    return not (stem or dot)


def rasterize(size: int) -> bytes:
    samples = 8
    step = 18 / size / samples
    alpha = []
    for row in range(size):
        for column in range(size):
            hits = sum(
                warning((column * samples + i + 0.5) * step, (row * samples + j + 0.5) * step)
                for i in range(samples)
                for j in range(samples)
            )
            alpha.append(round(255 * hits / samples**2))
    return png(size, alpha)


def main() -> None:
    (ICONS / "tray").mkdir(parents=True, exist_ok=True)
    shutil.copyfile(SOURCE / "AppIcon.icns", ICONS / "icon.icns")
    with tempfile.TemporaryDirectory() as directory:
        iconset = pathlib.Path(directory) / "AppIcon.iconset"
        subprocess.run(["iconutil", "-c", "iconset", SOURCE / "AppIcon.icns", "-o", iconset], check=True)
        shutil.copyfile(iconset / "icon_512x512.png", ICONS / "icon.png")

        images = []
        for size in [16, 24, 32, 48, 64, 128, 256]:
            exact = iconset / f"icon_{size}x{size}.png"
            if not exact.exists():
                exact = pathlib.Path(directory) / f"{size}.png"
                largest = iconset / "icon_512x512@2x.png"
                subprocess.run(
                    ["sips", "-z", str(size), str(size), largest, "--out", exact], check=True, capture_output=True
                )
            images.append((size, exact.read_bytes()))
        (ICONS / "icon.ico").write_bytes(ico(images))

    for state in ["Recording", "Paused"]:
        for scale in ["", "@2x"]:
            shutil.copyfile(SOURCE / f"MenuBar/MenuBar{state}{scale}.png", ICONS / f"tray/{state.lower()}{scale}.png")
    (ICONS / "tray/warning.png").write_bytes(rasterize(18))
    (ICONS / "tray/warning@2x.png").write_bytes(rasterize(36))


if __name__ == "__main__":
    main()
