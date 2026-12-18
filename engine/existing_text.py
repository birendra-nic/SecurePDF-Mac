"""Conservative direct-page Tj replacement using the bundled pypdf parser."""
import math
import os
from pypdf import PdfWriter
from pypdf.generic import (
    ArrayObject, ByteStringObject, ContentStream, DictionaryObject,
    IndirectObject, NameObject, TextStringObject,
)


class TextEditRejected(Exception):
    pass


def require(condition, reason):
    if not condition:
        raise TextEditRejected(reason)


def page_rotation(page):
    # /Rotate is page display metadata. All targets, metrics and operands stay
    # in unrotated PDF user space; never rotate the streams or transfer boxes.
    rotation = page.get('/Rotate', 0)
    if isinstance(rotation, IndirectObject):
        rotation = rotation.get_object()
    require(isinstance(rotation, int) and not isinstance(rotation, bool)
            and rotation % 90 == 0, "TEXT_EDIT_PAGE_ROTATION")
    require(page.user_unit == 1, "TEXT_EDIT_TRANSFORM")
    return int(rotation) % 360


def verify_page_geometry(before, after):
    require(len(before.pages) == len(after.pages), "TEXT_EDIT_VERIFY")
    for a, b in zip(before.pages, after.pages):
        require(a.rotation == b.rotation
                and a.user_unit == b.user_unit, "TEXT_EDIT_VERIFY")
        for box in ['mediabox', 'cropbox', 'bleedbox', 'trimbox', 'artbox']:
            require(list(getattr(a, box)) == list(getattr(b, box)), "TEXT_EDIT_VERIFY")


def raw_string(value):
    require(isinstance(value, (TextStringObject, ByteStringObject)), "TEXT_EDIT_ENCODING")
    return value.original_bytes if isinstance(value, TextStringObject) else bytes(value)


def plain_text(data):
    require(0 < len(data) <= 160 and all(32 <= byte <= 126 for byte in data), "TEXT_EDIT_ENCODING")
    return data.decode("ascii")


def verify_owner(reader, stream):
    """Count references in the reachable graph without decoding other streams."""
    pending = [reader.trailer]
    visited = set()
    references = 0
    budget = 250_000
    while pending:
        value = pending.pop()
        budget -= 1
        require(budget >= 0, "TEXT_EDIT_COMPLEX")
        if isinstance(value, IndirectObject):
            key = (value.idnum, value.generation)
            if key == stream:
                references += 1
                require(references == 1, "TEXT_EDIT_SHARED")
            if key not in visited:
                visited.add(key)
                pending.append(value.get_object())
        elif isinstance(value, DictionaryObject):
            require(value.get("/Type") != "/Sig" and value.get("/FT") != "/Sig",
                    "TEXT_EDIT_PROTECTED")
            pending.extend(value.values())
        elif isinstance(value, ArrayObject):
            pending.extend(value)
    require(references == 1, "TEXT_EDIT_SHARED")


def inspect(reader, request, parse_ops):
    catalog = reader.trailer["/Root"]
    require(not any(key in catalog for key in ("/AcroForm", "/Perms", "/DSS", "/StructTreeRoot")),
            "TEXT_EDIT_PROTECTED")
    index = request["page"]
    require(type(index) is int and 0 <= index < len(reader.pages), "TEXT_EDIT_TARGET")
    for candidate in reader.pages:
        annotations = candidate.get("/Annots")
        if annotations is not None:
            require(not any(item.get_object().get("/Subtype") == "/Widget"
                            for item in annotations.get_object()), "TEXT_EDIT_PROTECTED")
    page = reader.pages[index]
    rotation = page_rotation(page)
    require("/Contents" in page, "TEXT_EDIT_NO_TEXT")
    reference = page.raw_get("/Contents")
    require(isinstance(reference, IndirectObject) and not isinstance(reference.get_object(), ArrayObject),
            "TEXT_EDIT_STREAM")
    stream = (reference.idnum, reference.generation)
    verify_owner(reader, stream)
    ops = parse_ops(page, reader, [0])
    resources = page.get("/Resources", DictionaryObject()).get_object()
    fonts = resources.get("/Font", DictionaryObject()).get_object()
    images = resources.get("/XObject", DictionaryObject()).get_object()
    # No CTM, clipping, transparency, marked content, inherited text state
    # changes, sequential shows, or Form invocation in the admitted grammar.
    graphics = set(b"m l c v y h re S s f F f* B B* b b* n w J j M d g G rg RG k K".split())
    runs = []
    position = 0
    while position < len(ops):
        operands, operator = ops[position]
        if operator == b"Do":
            image = images.get(operands[0]) if len(operands) == 1 else None
            require(image is not None and image.get_object().get("/Subtype") == "/Image", "TEXT_EDIT_FORM")
        elif operator == b"BT":
            block = ops[position:position + 5]
            require([op for _, op in block] == [b"BT", b"Tf", b"Tm", b"Tj", b"ET"], "TEXT_EDIT_COMPLEX")
            font_args, matrix, show = block[1][0], block[2][0], block[3][0]
            require(len(font_args) == 2 and len(matrix) == 6 and len(show) == 1, "TEXT_EDIT_COMPLEX")
            name = font_args[0]
            font = fonts.get(name)
            require(font is not None, "TEXT_EDIT_ENCODING")
            font = font.get_object()
            # Base-14 Courier has fixed 600-unit advances. Explicit WinAnsi
            # with no overrides is identity for the supported ASCII subset.
            require(font.get("/Subtype") == "/Type1" and font.get("/BaseFont") == "/Courier"
                    and font.get("/Encoding") == "/WinAnsiEncoding"
                    and not any(key in font for key in ("/Widths", "/FontDescriptor", "/ToUnicode")),
                    "TEXT_EDIT_ENCODING")
            require(list(matrix[:4]) == [1, 0, 0, 1], "TEXT_EDIT_TRANSFORM")
            x, y, size = float(matrix[4]), float(matrix[5]), float(font_args[1])
            require(all(math.isfinite(n) and abs(n) <= 14400 for n in (x, y, size))
                    and 1 <= size <= 144, "TEXT_EDIT_TRANSFORM")
            text = plain_text(raw_string(show[0]))
            width = size * 0.6 * len(text)
            runs.append({"page": index, "object": stream[0], "generation": stream[1],
                         "operator": position + 3, "font": str(name), "text": text,
                         "x": x, "baseline": y, "width": width, "size": size})
            position += 5
            continue
        else:
            require(operator in graphics, "TEXT_EDIT_COMPLEX")
        position += 1

    require(runs, "TEXT_EDIT_NO_TEXT")
    bounds = request["bounds"]
    require(isinstance(bounds, list) and len(bounds) == 4
            and all(type(n) in (float, int) and math.isfinite(n) for n in bounds)
            and bounds[2] > 0 and bounds[3] > 0, "TEXT_EDIT_TARGET")
    x, y, width, height = bounds
    candidates = [run for run in runs if run["text"] == request["text"]
                  and abs(run["x"] - x) <= 2 and abs(run["width"] - width) <= 2
                  and y - 1 <= run["baseline"] <= y + height + 1]
    require(len(candidates) == 1, "TEXT_EDIT_TARGET")
    target = candidates[0]
    target["pageRotation"] = rotation
    box = page.cropbox
    require(float(box.left) <= target["x"] and target["x"] + target["width"] <= float(box.right)
            and float(box.bottom) <= target["baseline"] - target["size"] * .25
            and target["baseline"] + target["size"] <= float(box.top), "TEXT_EDIT_TRANSFORM")
    left, baseline, span, size = (target[key] for key in ("x", "baseline", "width", "size"))
    for run in runs:
        if run is target:
            continue
        require(not (left - 1 < run["x"] + run["width"] and run["x"] < left + span + 1
                     and baseline - size * .25 < run["baseline"] + run["size"]
                     and run["baseline"] - run["size"] * .25 < baseline + size),
                "TEXT_EDIT_TARGET")
    return target, ops


def execute(root, reader, request, parse_ops, reopen):
    require(isinstance(request, dict) and set(request) in (
        {"page", "text", "bounds"}, {"page", "text", "bounds", "target", "replacement"},
        {"page", "text", "bounds", "target", "replacement", "shaped"},
        {"page", "text", "bounds", "target", "replacement", "centerInClearSpace"},
        {"page", "text", "bounds", "target", "replacement", "centerInClearSpace", "shaped"}),
        "TEXT_EDIT_TARGET")
    if "centerInClearSpace" in request:
        require(request["centerInClearSpace"] is True and request.get("target", {}).get("mode") == "positioned", "TEXT_EDIT_TARGET")
    if request.get("text") == "" or request.get("target", {}).get("mode") == "positioned":
        return execute_positioned(root, reader, request, parse_ops, reopen)
    try:
        target, ops = inspect(reader, request, parse_ops)
    except TextEditRejected as error:
        if str(error) not in ("TEXT_EDIT_COMPLEX", "TEXT_EDIT_ENCODING"):
            raise
        return execute_positioned(root, reader, request, parse_ops, reopen)
    if "replacement" not in request:
        return target
    require(request["target"] == target, "TEXT_EDIT_STALE")
    replacement = request["replacement"]
    require(isinstance(replacement, str) and replacement.isascii(), "TEXT_EDIT_ENCODING")
    encoded = replacement.encode("ascii")
    plain_text(encoded)
    require(replacement.strip() == replacement and replacement != target["text"], "TEXT_EDIT_TARGET")
    require(len(encoded) * target["size"] * .6 <= target["width"] + 1e-7, "TEXT_EDIT_OVERFLOW")

    writer = PdfWriter(clone_from=reader)
    writer.pdf_header = reader.pdf_header
    page_index, operator = target["page"], target["operator"]
    staged = ContentStream(None, writer)
    edited_ops = list(ops)
    edited_ops[operator] = ([ByteStringObject(encoded)], b"Tj")
    staged.operations = edited_ops
    writer.pages[page_index].replace_contents(staged)
    descriptor = os.open(root / "output.pdf", os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, 0o600)
    with os.fdopen(descriptor, "wb") as stream:
        writer.write(stream)
    result = reopen(root, "output.pdf")
    verify_page_geometry(reader, result)
    for index, (before, after) in enumerate(zip(reader.pages, result.pages)):
        if index == page_index:
            checked = parse_ops(after, result, [0])
            require(len(checked) == len(ops), "TEXT_EDIT_VERIFY")
            for number, ((original, op), (new, new_op)) in enumerate(zip(ops, checked)):
                require(op == new_op, "TEXT_EDIT_VERIFY")
                if op == b"Tj":
                    require(len(new) == 1 and raw_string(new[0]) == (
                        encoded if number == operator else raw_string(original[0])), "TEXT_EDIT_VERIFY")
                else:
                    require(original == new, "TEXT_EDIT_VERIFY")
        else:
            old_stream, new_stream = before.get_contents(), after.get_contents()
            require((old_stream.get_data() if old_stream else b"") ==
                    (new_stream.get_data() if new_stream else b""), "TEXT_EDIT_VERIFY")
    return target


def execute_positioned(root, reader, request, parse_ops, reopen):
    import positioned_text
    if "shaped" in request:
        import shaped_text
        fragment = reopen(root, "shaped.pdf")
        require(len(fragment.pages) == 1, "TEXT_EDIT_SHAPING")
        target, block, operations, glyphs, resources, words, origin = shaped_text.prepare(reader, request, fragment, parse_ops)
        writer = PdfWriter(clone_from=reader)
        changed = shaped_text.apply(writer, target, block, operations, glyphs, resources, words, request["shaped"], origin)
    else:
        target, changed, replacement = positioned_text.replace(reader, request, parse_ops)
        if changed is None:
            return target
        writer = PdfWriter(clone_from=reader)
    writer.pdf_header = max(reader.pdf_header, "%PDF-1.4")
    producer = str((reader.metadata or {}).get("/Producer", ""))
    markers = [
        ("SecurePDF Positioned Text", target.get("scaled") or target.get("runBounds")),
        ("SecurePDF Shaped Text", "shaped" in request and not request["replacement"].isascii()),
    ]
    added = [marker for marker, needed in markers if needed and marker not in producer]
    if added:
        writer.add_metadata({"/Producer": "; ".join(filter(None, [producer, *added]))})
    stream = ContentStream(None, writer)
    stream.operations = changed
    writer.pages[target["page"]].replace_contents(stream)
    descriptor = os.open(root / "output.pdf", os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, 0o600)
    with os.fdopen(descriptor, "wb") as output:
        writer.write(output)
    checked = reopen(root, "output.pdf")
    verify_page_geometry(reader, checked)
    # Compare the complete parsed edit plan. Only the admitted text block may
    # differ, while all unrelated operator operands retain their original values.
    actual = parse_ops(checked.pages[target["page"]], checked, [0])
    def canonical(operations):
        result = ContentStream(None, writer)
        normalized = []
        for operands, operator in operations:
            if operator == b"Tj":
                operands = [ByteStringObject(raw_string(operands[0]))]
            elif operator == b"TJ":
                operands = [ArrayObject([ByteStringObject(raw_string(value))
                                         if isinstance(value, (TextStringObject, ByteStringObject)) else value
                                         for value in operands[0]])]
            normalized.append((operands, operator))
        result.operations = normalized
        return result.get_data()
    require(canonical(actual) == canonical(changed), "TEXT_EDIT_VERIFY")
    for index, (before, after) in enumerate(zip(reader.pages, checked.pages)):
        if index == target["page"]:
            continue
        a, b = before.get_contents(), after.get_contents()
        require((a.get_data() if a else b"") == (b.get_data() if b else b""), "TEXT_EDIT_VERIFY")
    return target
