"""Bounded run edits inside a mixed-style PDF text object."""
from pypdf.generic import ArrayObject, ByteStringObject, FloatObject, NameObject, TextStringObject
from existing_text import raw_string, require


def find_runs(block, operations, fonts, page):
    # Neighbor checks are quadratic within one BT. Ordinary page scans stay
    # bounded even when an untrusted stream packs an entire page into one BT.
    if len(block["shows"]) > 256 or len(block["glyphs"]) > 4096:
        return
    spans = []
    for show in block["shows"]:
        if spans:
            previous = spans[-1][-1]
            gap = operations[previous["index"] + 1:show["index"]]
            if (show["style"] == previous["style"] and show["line"] == previous["line"]
                    and all(op in (b"Tf", b"Tc") for _, op in gap)):
                spans[-1].append(show)
                continue
        spans.append([show])

    crop = tuple(map(float, page.cropbox))
    for span in spans:
        first, last = span[0], span[-1]
        atoms = block["atoms"][first["first"]:last["last"]]
        glyphs = [glyph for atom in atoms for glyph in atom["glyphs"]]
        text = "".join(atom["text"] for atom in atoms)
        size, baseline = first["style"][1], glyphs[0]["y"]
        x = glyphs[0]["x"]
        right = max(glyph["x"] + glyph["width"] for glyph in glyphs)
        if (not text.strip() or len(text) > 512 or x >= right
                or any(glyph["x"] < x - .01 or abs(glyph["y"] - baseline) > .01 for glyph in glyphs)):
            continue
        # Reserve only the run's original footprint. Italic ink may extend
        # past its advance, but adjacent runs are never shifted or rewritten.
        ink = [(glyph, glyph["ink"]) for glyph in glyphs if glyph["ink"] is not None]
        left = min(x, *(glyph["x"] + glyph["leftBearing"] for glyph in glyphs))
        edge = max([right] + [glyph["x"] + box[2] * size for glyph, box in ink])
        bottom = max(crop[1], min(glyph["y"] + glyph["descent"] for glyph in glyphs))
        top = min(crop[3], max(glyph["y"] + glyph["ascent"] for glyph in glyphs))
        others = block["atoms"][:first["first"]] + block["atoms"][last["last"]:]
        for atom in others:
            for glyph in atom["glyphs"]:
                if glyph["y"] + glyph["ascent"] <= bottom or glyph["y"] + glyph["descent"] >= top:
                    continue
                neighbor = glyph["ink"]
                neighbor_left = glyph["x"] + (neighbor[0] * glyph["size"] if neighbor else 0)
                neighbor_right = glyph["x"] + (neighbor[2] * glyph["size"] if neighbor else glyph["width"])
                if glyph["x"] < x:
                    left = max(left, neighbor_right)
                else:
                    edge = min(edge, neighbor_left)
        left, edge = max(left, crop[0]), min(edge, crop[2])
        if not left < edge or not bottom < top or not left <= x <= edge:
            continue
        yield {
            "safe": True, "start": first["index"], "end": last["index"], "parent": block,
            "font": first["name"], "fontNames": {show["name"] for show in span},
            "size": size, "cm": block["cm"], "text": text, "glyphs": glyphs, "atoms": atoms,
            "x": x, "right": right, "baseline": baseline, "scaled": block.get("scaled", False),
            "finalFont": last["name"], "finalFontSize": last["fontSize"], "finalSpacing": last["spacing"],
            "runBounds": [left, bottom, edge, top], "resume": span,
            "widths": {show["name"]: fonts[show["name"]].widths for show in span},
        }


def splice(operations, run, replacement):
    """Start a private BT for the new run and restore the original text state."""
    first = run["resume"][0]
    line = first["line"]
    # TJ moves the current text cursor without changing the line matrix.
    # Subsequent relative Tj/TJ and Td must see their original coordinates.
    shift = (line[4] - first["origin"]) * 1000 / (line[0] * first["fontSize"])
    require(abs(shift) <= 1_000_000, "TEXT_EDIT_COMPLEX")
    restore = [([FloatObject(value) for value in line], b"Tm"),
               ([NameObject(first["name"]), FloatObject(first["fontSize"])], b"Tf")]
    if shift:
        restore.append(([ArrayObject([FloatObject(shift)])], b"TJ"))
    # Replay the original advances one at a time. Combining them into a
    # single adjustment can change downstream glyph hinting at pixel edges.
    # Numeric TJ entries carry no old text, visible or searchable.
    shows = {show["index"]: show for show in run["resume"]}
    for index in range(run["start"], run["end"] + 1):
        args, op = operations[index]
        if index not in shows:
            restore.append((args, op))
            continue
        show = shows[index]
        widths = run["widths"][show["name"]]
        spacing = 1000 * show["spacing"] / show["fontSize"]
        adjustments = []
        for value in args[0] if op == b"TJ" else args:
            if isinstance(value, (TextStringObject, ByteStringObject)):
                adjustments.extend(FloatObject(-widths[code] - spacing) for code in raw_string(value))
            else:
                adjustments.append(value)
        restore.append(([ArrayObject(adjustments)], b"TJ"))
    return (operations[:run["start"]] + [([], b"ET"), ([], b"BT")] + replacement
            + [([], b"ET"), ([], b"BT")] + restore + operations[run["end"] + 1:])


def require_fit(target, left, bottom, right, top):
    if bounds := target.get("runBounds"):
        require(left >= bounds[0] - .01 and bottom >= bounds[1] - .01
                and right <= bounds[2] + .01 and top <= bounds[3] + .01, "TEXT_EDIT_OVERFLOW")


def check_clip(page, run, blocks, fonts, ops):
    from text_edit_space import measure
    left, bottom, right, top = run["runBounds"]
    parent = run.get("parent", run)
    measure(page, dict(run, start=parent["start"]), blocks, fonts, ops,
            vertical=(bottom, top), must_contain=(left, right))
