"""Read bounded glyph boxes from a directly mapped simple TrueType subset."""
import struct

from existing_text import require


def mapped_boxes(font, widths):
    descriptor = font.get("/FontDescriptor", {}).get_object()
    if (font.get("/Subtype") != "/TrueType" or font.get("/Encoding") is not None
            or not int(descriptor.get("/Flags", 0)) & 4 or "/FontFile2" not in descriptor):
        return None
    data = descriptor["/FontFile2"].get_data()
    if not 12 <= len(data) <= 16 * 1024 * 1024 or data[:4] not in (b"\x00\x01\x00\x00", b"true"):
        return None

    def read(fmt, offset):
        length = struct.calcsize(fmt)
        require(0 <= offset <= len(data) - length, "TEXT_EDIT_ENCODING")
        return struct.unpack_from(fmt, data, offset)

    count = read(">H", 4)[0]
    require(count <= 128, "TEXT_EDIT_ENCODING")
    tables = {}
    for index in range(count):
        tag, _, start, length = read(">4sIII", 12 + 16 * index)
        require(start + length <= len(data), "TEXT_EDIT_ENCODING")
        tables[tag] = (start, length)

    def table(tag, minimum):
        start, length = tables[tag]
        require(length >= minimum, "TEXT_EDIT_ENCODING")
        return start

    head, maxp, cmap = table(b"head", 54), table(b"maxp", 6), table(b"cmap", 4)
    units = read(">H", head + 18)[0]
    glyph_count = read(">H", maxp + 4)[0]
    long_locations = read(">h", head + 50)[0]
    require(16 <= units <= 16384 and 1 <= glyph_count <= 65535 and long_locations in (0, 1),
            "TEXT_EDIT_ENCODING")
    mapping = None
    cmap_count = read(">H", cmap + 2)[0]
    require(cmap_count <= 64 and 4 + cmap_count * 8 <= tables[b"cmap"][1], "TEXT_EDIT_ENCODING")
    for index in range(cmap_count):
        platform, encoding, offset = read(">HHI", cmap + 4 + index * 8)
        start = cmap + offset
        if platform == 1 and encoding == 0 and read(">H", start)[0] == 0:
            require(start + 262 <= cmap + tables[b"cmap"][1], "TEXT_EDIT_ENCODING")
            mapping = data[start + 6:start + 262]
            break
    if mapping is None:
        return None

    locations = table(b"loca", (glyph_count + 1) * (4 if long_locations else 2))
    glyf, glyf_length = tables[b"glyf"]
    hhea, hmtx = table(b"hhea", 36), table(b"hmtx", 4)
    metrics_count = read(">H", hhea + 34)[0]
    require(1 <= metrics_count <= glyph_count and tables[b"hmtx"][1] >= metrics_count * 4,
            "TEXT_EDIT_ENCODING")

    def glyph_offset(index):
        if long_locations:
            return read(">I", locations + index * 4)[0]
        return read(">H", locations + index * 2)[0] * 2

    result = {}
    for code, width in widths.items():
        gid = mapping[code]
        require(gid < glyph_count, "TEXT_EDIT_ENCODING")
        if gid == 0:
            continue
        advance = read(">H", hmtx + min(gid, metrics_count - 1) * 4)[0] * 1000 / units
        # PDF widths and the embedded program must independently agree.
        if abs(advance - width) > 1.5:
            return None
        start, end = glyph_offset(gid), glyph_offset(gid + 1)
        require(0 <= start <= end <= glyf_length, "TEXT_EDIT_ENCODING")
        if start == end:
            result[code] = None
        else:
            require(end - start >= 10, "TEXT_EDIT_ENCODING")
            _, left, bottom, right, top = read(">hhhhh", glyf + start)
            require(left <= right and bottom <= top, "TEXT_EDIT_ENCODING")
            result[code] = (left / units, bottom / units, right / units, top / units)
    return result
