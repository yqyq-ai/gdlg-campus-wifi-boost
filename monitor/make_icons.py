"""生成托盘图标的 .ico 文件（绿/黄/红三个状态）。只用标准库。"""
import os
import struct
import zlib

BASE = os.path.dirname(os.path.abspath(__file__))
COLORS = {
    "ok": (63, 185, 80),
    "warn": (210, 153, 34),
    "bad": (248, 81, 73),
}


def png(w, h, rows):
    raw = bytearray()
    for row in rows:
        raw.append(0)
        for r, g, b, a in row:
            raw += bytes((r, g, b, a))

    def chunk(tag, data):
        return (struct.pack(">I", len(data)) + tag + data
                + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF))

    ihdr = struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr)
            + chunk(b"IDAT", zlib.compress(bytes(raw), 9)) + chunk(b"IEND", b""))


def circle(w, h, rgb):
    cx, cy = (w - 1) / 2.0, (h - 1) / 2.0
    r = w / 2.0 - 1.0
    rows = []
    for y in range(h):
        row = []
        for x in range(w):
            d = ((x - cx) ** 2 + (y - cy) ** 2) ** 0.5
            if d <= r - 0.5:
                a = 255
            elif d >= r + 0.5:
                a = 0
            else:
                a = int(255 * (r + 0.5 - d))
            row.append((rgb[0], rgb[1], rgb[2], a))
        rows.append(row)
    return rows


def ico(images):
    head = struct.pack("<HHH", 0, 1, len(images))
    offset = 6 + 16 * len(images)
    entries, blobs = b"", b""
    for w, h, data in images:
        entries += struct.pack("<BBBBHHII", w, h, 0, 0, 1, 32, len(data), offset)
        blobs += data
        offset += len(data)
    return head + entries + blobs


def main():
    for name, rgb in COLORS.items():
        images = [(s, s, png(s, s, circle(s, s, rgb))) for s in (16, 32)]
        path = os.path.join(BASE, "tray_%s.ico" % name)
        with open(path, "wb") as f:
            f.write(ico(images))
        print("%s  %d 字节" % (os.path.basename(path), os.path.getsize(path)))


if __name__ == "__main__":
    main()
