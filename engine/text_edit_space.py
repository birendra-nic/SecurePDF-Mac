"""Conservative free space for a horizontal text block, in PDF coordinates."""
from pypdf.generic import DictionaryObject
from existing_text import TextEditRejected, require


def intersection(a, b):
    return (max(a[0], b[0]), max(a[1], b[1]), min(a[2], b[2]), min(a[3], b[3]))


def overlaps(a, b):
    return a[0] < b[2] and b[0] < a[2] and a[1] < b[3] and b[1] < a[3]


def clear_width(page, block, blocks, fonts, operations, vertical=None):
    """Return original width whenever clipping/paint cannot be bounded safely."""
    original = block["right"] - block["x"]
    if block.get("scaled"):
        return original
    try:
        return max(original, measure(page, block, blocks, fonts, operations, vertical))
    except (TextEditRejected, KeyError, TypeError, ValueError, IndexError, AttributeError):
        return original


def centered_bounds(page, block, blocks, fonts, operations, vertical=None):
    """Only offer centering when the original line is centered in a real clip."""
    if not block.get("scaled"):
        return None
    try:
        return measure(page, block, blocks, fonts, operations, vertical=vertical, centered=True)
    except (TextEditRejected, KeyError, TypeError, ValueError, IndexError, AttributeError):
        return None


def measure(page, block, blocks, fonts, operations, vertical=None, centered=False, must_contain=None):
    from positioned_text import number
    font = fonts[block["font"]]
    x, right, size, baseline = block["x"], block["right"], block["size"], block["baseline"]
    if centered:
        # The declared font-wide envelope is conservative for fonts where a
        # verified per-code glyph box is unavailable.
        bottom = baseline + size * font.bbox[1] / 1000
        top = baseline + size * font.bbox[3] / 1000
        if vertical is not None:
            bottom, top = vertical
    elif vertical is not None:
        bottom, top = vertical
    else:
        require(font.ink is not None and all(glyph["code"] in font.ink for glyph in block["glyphs"]), "TEXT_EDIT_SPACE")
        ink = [glyph for glyph in block["glyphs"] if glyph["ink"] is not None]
        require(ink, "TEXT_EDIT_SPACE")
        bottom, top = vertical or (min(glyph["y"] + glyph["descent"] for glyph in ink),
                                  max(glyph["y"] + glyph["ascent"] for glyph in ink))
    clip = tuple(map(float, page.cropbox))
    band = (clip[0] if centered else x, bottom, clip[2], top)
    limit = clip[2] - 2
    blockers = []
    backgrounds = []
    for other in blocks:
        if other is block:
            continue
        for glyph in other["glyphs"]:
            box = (glyph["x"], glyph["y"] + glyph["descent"], glyph["x"] + glyph["width"],
                   glyph["y"] + glyph["ascent"])
            if centered:
                blockers.append(box)
            elif overlaps(band, box) and box[2] > right:
                limit = min(limit, max(right, box[0] - 2))
        for gx, gy_bottom, gy_top in other.get("unknown", []):
            box = (gx, gy_bottom, clip[2], gy_top)
            if centered:
                blockers.append(box)
            elif overlaps(band, box):
                limit = min(limit, max(right, gx - 2))

    for reference in page.get("/Annots", []):
        annotation = reference.get_object()
        rect = annotation.get("/Rect")
        require(rect is not None and len(rect) == 4, "TEXT_EDIT_SPACE")
        blockers.append(tuple(map(float, rect)))

    matrix, stack, path = [1., 0., 0., 1., 0., 0.], [], []
    width, rectangle, inside_text, selected_clip = 1., False, False, None
    explicit_clip = selected_explicit = False

    def point(px, py):
        px, py = number(px), number(py)
        return (px * matrix[0] + py * matrix[2] + matrix[4],
                px * matrix[1] + py * matrix[3] + matrix[5])

    def path_box():
        require(path, "TEXT_EDIT_SPACE")
        return (min(p[0] for p in path), min(p[1] for p in path),
                max(p[0] for p in path), max(p[1] for p in path))

    for index, (args, operator) in enumerate(operations):
        if centered:
            if operator in (b"Tm", b"cm"):
                a, b, c, d, _, _ = map(number, args)
                require(a == d and b == c == 0 and a > 0, "TEXT_EDIT_SPACE")
            elif operator in (b"'", b'"', b"T*", b"TD", b"TL"):
                raise TextEditRejected("TEXT_EDIT_SPACE")
            elif operator in (b"Tr", b"Tw", b"Ts", b"Tz"):
                require(number(args[0]) == (100 if operator == b"Tz" else 0), "TEXT_EDIT_SPACE")
        if operator == b"BT":
            inside_text = True
            if index == block["start"]:
                selected_clip = clip
                selected_explicit = explicit_clip
        elif operator == b"ET":
            inside_text = False
        elif inside_text:
            continue
        elif operator == b"q":
            stack.append((list(matrix), clip, width, explicit_clip))
        elif operator == b"Q":
            require(stack, "TEXT_EDIT_SPACE")
            matrix, clip, width, explicit_clip = stack.pop()
        elif operator == b"cm":
            a, b, c, d, e, f = map(number, args)
            m = matrix
            matrix = [a*m[0]+b*m[2], a*m[1]+b*m[3], c*m[0]+d*m[2], c*m[1]+d*m[3],
                      e*m[0]+f*m[2]+m[4], e*m[1]+f*m[3]+m[5]]
        elif operator == b"w":
            width = number(args[0]) * max(abs(matrix[0]) + abs(matrix[2]), abs(matrix[1]) + abs(matrix[3]))
        elif operator == b"re":
            px, py, pw, ph = map(number, args)
            rectangle = not path and matrix[1] == matrix[2] == 0
            path.extend(point(qx, qy) for qx, qy in ((px, py), (px+pw, py), (px+pw, py+ph), (px, py+ph)))
        elif operator in (b"m", b"l", b"c", b"v", b"y"):
            rectangle = False
            path.extend(point(args[i], args[i+1]) for i in range(0, len(args), 2))
        elif operator in (b"W", b"W*"):
            require(rectangle, "TEXT_EDIT_SPACE")
            clip = intersection(clip, path_box())
            explicit_clip = True
        elif operator in (b"S", b"s", b"f", b"F", b"f*", b"B", b"B*", b"b", b"b*"):
            box = path_box()
            stroke = operator not in (b"f", b"F", b"f*")
            if stroke:
                box = (box[0]-width/2, box[1]-width/2, box[2]+width/2, box[3]+width/2)
            painted = intersection(box, clip)
            if overlaps(band, painted):
                # A pre-existing rectangular fill behind the original line
                # supplies its background. Growth must stay within that fill.
                background = (rectangle and not stroke and index < block["start"]
                              and painted[0] <= x and painted[2] >= right
                              and painted[1] <= bottom and painted[3] >= top)
                if background:
                    limit = min(limit, painted[2] - 2)
                    if centered:
                        backgrounds.append(painted)
                else:
                    blockers.append(painted)
            path, rectangle = [], False
        elif operator == b"n":
            path, rectangle = [], False
        elif operator == b"Do":
            resources = page.get("/Resources", DictionaryObject()).get_object()
            obj = resources.get("/XObject", DictionaryObject()).get_object()[args[0]].get_object()
            if obj.get("/Subtype") == "/Image":
                points = [point(px, py) for px, py in ((0, 0), (1, 0), (1, 1), (0, 1))]
            else:
                # Form resource matrices and nested paint require separate proof.
                raise TextEditRejected("TEXT_EDIT_SPACE")
            box = (min(p[0] for p in points), min(p[1] for p in points),
                   max(p[0] for p in points), max(p[1] for p in points))
            blockers.append(intersection(box, clip))
        elif operator in (b"gs", b"sh", b"INLINE IMAGE", b"BI"):
            raise TextEditRejected("TEXT_EDIT_SPACE")

    require(selected_clip is not None and bottom >= selected_clip[1] and top <= selected_clip[3],
            "TEXT_EDIT_SPACE")
    if must_contain is not None:
        require(selected_clip[0] <= must_contain[0] and must_contain[1] <= selected_clip[2],
                "TEXT_EDIT_SPACE")
    if centered:
        center = (x + right) / 2
        clip_width = selected_clip[2] - selected_clip[0]
        require(selected_explicit and abs(center - (selected_clip[0] + selected_clip[2]) / 2)
                <= max(2, clip_width * .02), "TEXT_EDIT_SPACE")
        left, edge = selected_clip[0] + 2, selected_clip[2] - 2
        for background in backgrounds:
            left, edge = max(left, background[0] + 2), min(edge, background[2] - 2)
        for box in blockers:
            if not overlaps(band, box):
                continue
            if box[2] <= x:
                left = max(left, box[2] + 2)
            elif box[0] >= right:
                edge = min(edge, box[0] - 2)
            else:
                raise TextEditRejected("TEXT_EDIT_SPACE")
        radius = min(center - left, edge - center)
        require(radius * 2 > right - x + 8, "TEXT_EDIT_SPACE")
        return [center - radius, center + radius]
    limit = min(limit, selected_clip[2] - 2)
    for box in blockers:
        if overlaps(band, box) and box[2] > right:
            limit = min(limit, max(right, box[0] - 2))
    return max(right, limit) - x
