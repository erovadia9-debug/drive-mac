# Converts a QEMU screendump (binary PPM, P6) to PNG, half size, using only the standard library.
import struct, sys, zlib
src, dst = sys.argv[1], sys.argv[2]
d = open(src, "rb").read()
# header: P6 <w> <h> <max> then one whitespace byte
fields, pos = [], 0
while len(fields) < 4:
    while d[pos:pos+1].isspace(): pos += 1
    if d[pos:pos+1] == b"#":
        pos = d.index(b"\n", pos) + 1; continue
    start = pos
    while not d[pos:pos+1].isspace(): pos += 1
    fields.append(d[start:pos])
pos += 1
w, h = int(fields[1]), int(fields[2])
px = d[pos:pos + w * h * 3]
rows = []
for y in range(0, h, 2):
    row = px[y * w * 3:(y + 1) * w * 3]
    half = bytearray()
    for x in range(0, w, 2):
        half += row[x * 3:x * 3 + 3]
    rows.append(b"\x00" + bytes(half))
W2, H2 = (w + 1) // 2, len(rows)
def chunk(t, b): return struct.pack(">I", len(b)) + t + b + struct.pack(">I", zlib.crc32(t + b) & 0xffffffff)
png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", W2, H2, 8, 2, 0, 0, 0)) \
    + chunk(b"IDAT", zlib.compress(b"".join(rows), 6)) + chunk(b"IEND", b"")
open(dst, "wb").write(png)
