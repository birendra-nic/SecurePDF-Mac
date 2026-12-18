"""Positioned Tj/TJ editing with immutable embedded font resources.

Latin text uses independently checked PDF code/width mappings. Complex-script
words reuse shaped glyph recipes already present in the same font resource.
"""
import hashlib
import math
import re
from copy import copy

from pypdf._cmap import get_encoding
from pypdf.generic import (
    ArrayObject, BooleanObject, ByteStringObject, ContentStream, DictionaryObject,
    FloatObject, IndirectObject, NameObject, TextStringObject,
)
from existing_text import TextEditRejected, raw_string, require, verify_owner, page_rotation


def number(value):
    require(isinstance(value, (int, float)) and math.isfinite(value) and abs(value) <= 1_000_000,
            "TEXT_EDIT_COMPLEX")
    return float(value)


class Font:
    def __init__(self, reference):
        font = reference.get_object()
        require(font.get("/Subtype") in ("/TrueType", "/Type1"), "TEXT_EDIT_ENCODING")
        self.key = (reference.idnum, reference.generation) if isinstance(reference, IndirectObject) else None
        self.name = str(font.get("/BaseFont", "")).lstrip("/")
        self.family = font.get("/SecurePDFFamily")
        self.macroman_cff = (font.get("/Subtype") == "/Type1"
                            and font.get("/Encoding") == "/MacRomanEncoding" and "/ToUnicode" not in font)
        self.face = re.sub(r"^[A-Z]{6}\+", "", self.name)
        descriptor = font.get("/FontDescriptor", DictionaryObject()).get_object()
        self.bbox = list(map(number, descriptor.get("/FontBBox", [-100, -300, 1200, 1000])))
        require(len(self.bbox) == 4 and self.bbox[1] < self.bbox[3], "TEXT_EDIT_ENCODING")
        self.mapping = {}
        self.widths = {}
        if (font.get("/BaseFont") == "/Courier" and font.get("/Encoding") == "/WinAnsiEncoding"
                and "/FontDescriptor" not in font and "/ToUnicode" not in font):
            self.mapping = {code: chr(code) for code in range(32, 127)}
            self.widths = dict.fromkeys(self.mapping, 600.0)
        else:
            descriptor = font.get("/FontDescriptor", DictionaryObject()).get_object()
            program = descriptor.get("/FontFile2") or descriptor.get("/FontFile") or descriptor.get("/FontFile3")
            require(program is not None and len(program.get_object().get_data()) <= 16 * 1024 * 1024,
                    "TEXT_EDIT_ENCODING")
            require(("/ToUnicode" in font or font.get("/Encoding") == "/MacRomanEncoding") and "/Widths" in font, "TEXT_EDIT_ENCODING")
            encoding, cmap = get_encoding(font)
            require(cmap.get(-1, 1) == 1, "TEXT_EDIT_ENCODING")
            widths, first = font["/Widths"].get_object(), int(font.get("/FirstChar", 0))
            require(0 <= first <= 255 and len(widths) <= 256 - first, "TEXT_EDIT_ENCODING")
            for offset, width in enumerate(widths):
                code = first + offset
                value = number(width)
                require(0 <= value <= 5000, "TEXT_EDIT_ENCODING")
                self.widths[code] = value
                raw = bytes([code]).decode(encoding) if isinstance(encoding, str) else encoding.get(code)
                text = cmap.get(raw, raw if "/ToUnicode" not in font else None)
                if isinstance(text, str) and text:
                    self.mapping[code] = text
        require(self.widths, "TEXT_EDIT_ENCODING")
        from font_glyph_bounds import mapped_boxes
        try:
            self.ink = mapped_boxes(font, self.widths)
        except (TextEditRejected, KeyError, TypeError, ValueError, IndexError, AttributeError):
            self.ink = None
        self.reverse = {}
        for code, text in self.mapping.items():
            if code in self.widths and self.widths[code] > 0:
                self.reverse.setdefault(text, code)

    def decode(self, code):
        return self.mapping.get(code)


def scan(reader, page_index, parse_ops):
    page = reader.pages[page_index]
    page_rotation(page)
    reference = page.raw_get("/Contents") if "/Contents" in page else None
    require(isinstance(reference, IndirectObject) and not isinstance(reference.get_object(), ArrayObject),
            "TEXT_EDIT_STREAM")
    ops = parse_ops(page, reader, [0])
    resources = page.get("/Resources", DictionaryObject()).get_object()
    font_resources = resources.get("/Font", DictionaryObject()).get_object()
    graphics_states = resources.get("/ExtGState", DictionaryObject()).get_object()
    fonts = {}
    state = {"cm": [1., 0., 0., 1., 0., 0.], "font": None, "size": 0., "Tr": 0., "Tc": 0.,
             "Tw": 0., "Tz": 100., "Ts": 0., "safe": True}
    stack, blocks = [], []
    outer_marks = 0
    block = None
    tm = line_matrix = None
    for index, (args, op) in enumerate(ops):
        if op == b"q":
            if block is not None:
                block["safe"] = False
            stack.append(copy(state))
        elif op == b"Q":
            if block is not None:
                block["safe"] = False
            require(stack, "TEXT_EDIT_COMPLEX")
            state = stack.pop()
        elif op == b"cm":
            require(len(args) == 6, "TEXT_EDIT_TRANSFORM")
            values = list(map(number, args))
            previous = state["cm"]
            uniform = values[0] == values[3] and values[1] == values[2] == 0 and 0 < values[0] <= 10
            state["safe"] &= uniform
            if block is not None:
                block["safe"] = False
            factor = previous[0]
            state["cm"] = [factor * values[0], 0, 0, factor * values[0],
                           previous[4] + factor * values[4], previous[5] + factor * values[5]]
        elif op == b"gs":
            settings = graphics_states.get(args[0]) if len(args) == 1 else None
            settings = settings.get_object() if settings is not None else None
            # Overprint changes paint compositing without changing text state.
            # Keep it in place and reject every other external state here.
            safe_overprint = (isinstance(settings, DictionaryObject)
                              and set(settings) <= {"/Type", "/OP", "/op", "/OPM"}
                              and settings.get("/Type", "/ExtGState") == "/ExtGState"
                              and all(isinstance(settings.get(key), BooleanObject)
                                      for key in ("/OP", "/op") if key in settings)
                              and settings.get("/OPM", 0) in (0, 1))
            state["safe"] &= safe_overprint
            if block is not None:
                block["safe"] = False
        elif op in (b"Tr", b"Tc", b"Tw", b"Tz", b"Ts"):
            require(len(args) == 1, "TEXT_EDIT_COMPLEX")
            state[op.decode()] = number(args[0])
        elif op == b"BT":
            require(block is None, "TEXT_EDIT_COMPLEX")
            block = {"start": index, "glyphs": [], "atoms": [], "marks": [], "safe": state["safe"],
                     "cm": list(state["cm"]), "fontNames": set(), "sizes": set(), "unknown": [],
                     "shows": [], "paint": 0, "outerMarks": outer_marks}
            tm = line_matrix = [1., 0., 0., 1., 0., 0.]
        elif op == b"ET":
            require(block is not None and not block["marks"], "TEXT_EDIT_COMPLEX")
            block["end"] = index
            if block["glyphs"] or block["unknown"]:
                blocks.append(block)
            block = None
        elif op == b"Tf":
            require(len(args) == 2, "TEXT_EDIT_COMPLEX")
            state["font"], state["size"] = str(args[0]), number(args[1])
        elif block is None and op in (b"BDC", b"BMC", b"EMC"):
            outer_marks += -1 if op == b"EMC" else 1
            require(0 <= outer_marks <= 32, "TEXT_EDIT_COMPLEX")
        elif block is not None:
            if op in (b"g", b"rg", b"k"):
                require(len(args) == {b"g": 1, b"rg": 3, b"k": 4}[op], "TEXT_EDIT_COMPLEX")
                block["paint"] += 1
            elif op == b"Tm":
                require(len(args) == 6, "TEXT_EDIT_COMPLEX")
                tm = list(map(number, args))
                line_matrix = list(tm)
                block["safe"] &= tm[0] == tm[3] and tm[1] == tm[2] == 0 and 0 < tm[0] <= 144
            elif op in (b"Td", b"TD"):
                require(len(args) == 2, "TEXT_EDIT_COMPLEX")
                line_matrix = list(line_matrix)
                line_matrix[4] += number(args[0]) * line_matrix[0]
                line_matrix[5] += number(args[1]) * line_matrix[3]
                tm = list(line_matrix)
            elif op in (b"BDC", b"BMC"):
                block["marked"] = True
                props = args[1] if op == b"BDC" and len(args) == 2 else None
                props = props.get_object() if hasattr(props, "get_object") else props
                container = isinstance(props, DictionaryObject) and props.get("/SecurePDFPositionedText") == 1
                if container and "/SecurePDFRunBounds" in props:
                    box = list(map(number, props["/SecurePDFRunBounds"]))
                    require(len(box) == 4 and box[0] < box[2] and box[1] < box[3]
                            and "runBounds" not in block, "TEXT_EDIT_COMPLEX")
                    block["runBounds"] = box
                actual = (props.get("/ActualText") if container else props.get("/SecurePDFWord", props.get("/ActualText"))) if isinstance(props, DictionaryObject) else None
                if actual is not None:
                    require(isinstance(actual, str) and len(actual) <= 512, "TEXT_EDIT_COMPLEX")
                else:
                    block["safe"] = False
                block["marks"].append({"text": actual, "glyphs": [], "start": index, "container": container,
                                       "atomStart": len(block["atoms"])})
                require(len(block["marks"]) <= 8, "TEXT_EDIT_COMPLEX")
            elif op == b"EMC":
                require(block["marks"], "TEXT_EDIT_COMPLEX")
                mark = block["marks"].pop()
                if mark["container"]:
                    if mark["text"]:
                        block["owned"] = True
                    block["safe"] &= "".join(atom["text"] or "" for atom in block["atoms"][mark["atomStart"]:]) == mark["text"]
                elif mark["glyphs"]:
                    if block["marks"] and not block["marks"][-1]["container"]:
                        block["safe"] = False
                    block["atoms"].append({"text": mark["text"], "glyphs": mark["glyphs"]})
            elif op in (b"Tj", b"TJ"):
                require(len(args) == 1, "TEXT_EDIT_COMPLEX")
                if op == b"Tj" and not raw_string(args[0]):
                    continue
                name, font_size = state["font"], state["size"]
                scale = state["cm"][0]
                size = font_size * tm[0] * scale
                origin_x = tm[4] * scale + state["cm"][4]
                origin_y = tm[5] * scale + state["cm"][5]
                try:
                    if name not in fonts:
                        fonts[name] = Font(font_resources.raw_get(name))
                    font = fonts[name]
                except (TextEditRejected, KeyError):
                    block["safe"] = False
                    descriptor = font_resources[name].get_object()
                    metrics = descriptor.get("/FontDescriptor", DictionaryObject()).get_object()
                    box = descriptor.get("/FontBBox", metrics.get("/FontBBox", [-1000, -1000, 2000, 2000]))
                    bottom, top = number(box[1]) * size / 1000, number(box[3]) * size / 1000
                    block["unknown"].append((origin_x, origin_y + bottom, origin_y + top))
                    continue
                block["fontNames"].add(name)
                block["sizes"].add(size)
                block["scaled"] = block.get("scaled", False) or tm[0] != 1 or scale != 1 or state["Tc"] != 0
                block["finalFont"] = name
                block["finalFontSize"] = font_size
                block["finalSpacing"] = state["Tc"]
                block["safe"] &= (state["safe"] and state["Tr"] == 0 and abs(state["Tc"] * tm[0] * scale) <= size * .25
                                  and state["Tw"] == 0 and state["Tz"] == 100 and state["Ts"] == 0
                                  and 1 <= size <= 144)
                values = args[0] if op == b"TJ" else [args[0]]
                atom_start = len(block["atoms"])
                cursor = tm[4]
                for value in values:
                    if isinstance(value, (TextStringObject, ByteStringObject)):
                        for code in raw_string(value):
                            if code not in font.widths:
                                block["safe"] = False
                                continue
                            width = font.widths[code] * size / 1000
                            ink = font.ink.get(code) if font.ink is not None else None
                            glyph = {"code": code, "x": tm[4] * scale + state["cm"][4],
                                     "font": name,
                                     "y": origin_y + state["Ts"] * tm[0] * scale, "width": width,
                                     "size": size,
                                     "leftBearing": (ink[0] if ink else font.bbox[0] / 1000) * size,
                                     "ascent": (ink[3] if ink else font.bbox[3] / 1000) * size,
                                     "descent": (ink[1] if ink else font.bbox[1] / 1000) * size,
                                     "ink": ink}
                            block["glyphs"].append(glyph)
                            if block["marks"]:
                                block["marks"][-1]["glyphs"].append(glyph)
                            else:
                                block["atoms"].append({"text": font.decode(code), "glyphs": [glyph]})
                            tm[4] += (font.widths[code] * font_size / 1000 + state["Tc"]) * tm[0]
                    else:
                        tm[4] -= number(value) * font_size * tm[0] / 1000
                if len(block["atoms"]) > atom_start:
                    block["shows"].append({
                        "index": index, "first": atom_start, "last": len(block["atoms"]),
                        "style": (font.face, size, block["paint"]), "name": name, "fontSize": font_size,
                        "spacing": state["Tc"], "origin": cursor, "line": list(line_matrix),
                    })
            else:
                block["safe"] = False
        # Outside text blocks, original graphic/path/image operators stay intact.
    require(block is None and not stack and not outer_marks, "TEXT_EDIT_COMPLEX")
    for block in blocks:
        families = {fonts[name].family for name in block["fontNames"] if name in fonts}
        own_family = bool(block.get("owned")) and len(families) == 1 and None not in families
        faces = {fonts[name].face for name in block["fontNames"]}
        same_face = len(faces) == 1 and bool(next(iter(faces)))
        block["safe"] &= all(isinstance(atom["text"], str) and atom["text"] for atom in block["atoms"])
        mixed = (not (same_face or own_family) or len(block["sizes"]) > 1
                 or any(show["style"][2] != block["paint"] for show in block["shows"]))
        if mixed:
            if block["safe"] and not (block.get("marked") or block["outerMarks"]):
                from mixed_text_runs import find_runs
                block["runs"] = list(find_runs(block, ops, fonts, page))
            block["safe"] = False
        elif block["paint"] and block.get("marked"):
            block["safe"] = False
        if not block["safe"]:
            continue
        block["font"] = sorted(block["fontNames"])[0]
        block["size"] = next(iter(block["sizes"]))
        block["text"] = "".join(atom["text"] for atom in block["atoms"])
        block["x"] = min(glyph["x"] for glyph in block["glyphs"])
        block["right"] = max(glyph["x"] + glyph["width"] for glyph in block["glyphs"])
        block["baseline"] = block["glyphs"][0]["y"]
        block["safe"] &= (len(block["text"]) <= 512
                          and max(abs(glyph["y"] - block["baseline"]) for glyph in block["glyphs"]) <= block["size"] * .4)
    return blocks, fonts, ops, reference


def inspect(reader, request, parse_ops):
    catalog = reader.trailer["/Root"]
    require(not any(key in catalog for key in ("/AcroForm", "/Perms", "/DSS", "/StructTreeRoot")),
            "TEXT_EDIT_PROTECTED")
    page_index = request["page"]
    require(type(page_index) is int and 0 <= page_index < len(reader.pages), "TEXT_EDIT_TARGET")
    blocks, fonts, ops, reference = scan(reader, page_index, parse_ops)
    verify_owner(reader, (reference.idnum, reference.generation))
    bounds = request["bounds"]
    require(isinstance(bounds, list) and len(bounds) == 4
            and all(type(value) in (int, float) and math.isfinite(value) for value in bounds),
            "TEXT_EDIT_TARGET")
    x, y, width, height = bounds
    runs = [run for block in blocks for run in block.get("runs", ())]
    targets = blocks + runs
    if request["text"] == "" and width == height == 0:
        # PDFKit can combine neighboring cells into one line or miss a glyph.
        # Resolve the pointer against actual painted text positions instead.
        candidates = [block for block in targets if block["safe"]
                      and block["x"] - (0 if "resume" in block else 1) <= x
                      <= block["right"] + (0 if "resume" in block else 1)
                      and block["baseline"] - block["size"] * .23 <= y <= block["baseline"] + block["size"] * .88]
    else:
        require(width > 0 and height > 0, "TEXT_EDIT_TARGET")
        candidates = [block for block in targets if block["safe"]
                      and block["x"] - 2 <= x and x + width <= block["right"] + 2
                      and y - 2 <= block["baseline"] <= y + height + 2
                      and height <= block["size"] * 2
                      and ("resume" not in block or request["text"].strip() in block["text"])]
        if not candidates and any(run["x"] < x + width and x < run["right"]
                                  and y - 2 <= run["baseline"] <= y + height + 2 for run in runs):
            raise TextEditRejected("TEXT_EDIT_MIXED_SELECTION")
    require(len(candidates) == 1, "TEXT_EDIT_TARGET")
    block = candidates[0]
    for other in blocks:
        if other is block or other is block.get("parent") or not other["glyphs"]:
            continue
        left = block.get("runBounds", [block["x"]])[0]
        require(not any(left < glyph["x"] + glyph["width"] - 1
                        and glyph["x"] < block["right"] - 1
                        and abs(glyph["y"] - block["baseline"]) < block["size"] * .7
                        for glyph in other["glyphs"]), "TEXT_EDIT_TARGET")
    font = fonts[block["font"]]
    cff_names = {name for name in block["fontNames"] if fonts[name].macroman_cff}
    if cff_names:
        observed = {name: set() for name in cff_names}
        for candidate in targets:
            if candidate["safe"]:
                for glyph in candidate["glyphs"]:
                    if glyph["font"] in observed:
                        observed[glyph["font"]].add(glyph["code"])
        block["observedCFF"] = observed
    from text_edit_space import centered_bounds, clear_width
    run_bounds = block.get("runBounds")
    if run_bounds:
        from mixed_text_runs import check_clip
        check_clip(reader.pages[page_index], block, blocks, fonts, ops)
    available = (run_bounds[2] - block["x"] if run_bounds
                 else clear_width(reader.pages[page_index], block, blocks, fonts, ops))
    target = {"pageRotation": page_rotation(reader.pages[page_index]), "page": page_index, "object": reference.idnum, "generation": reference.generation,
              "operator": block["start"], "endOperator": block["end"], "font": block["font"],
              "fontName": font.name, "text": block["text"], "x": block["x"],
              "baseline": block["baseline"], "width": block["right"] - block["x"],
              "size": block["size"], "mode": "positioned", "availableWidth": available,
              **({"scaled": True} if block.get("scaled") else {}),
              **({"runBounds": run_bounds} if run_bounds else {}),
              "fingerprint": hashlib.sha256(reader.pages[page_index].get_contents().get_data()).hexdigest()}
    centered = None if run_bounds else centered_bounds(reader.pages[page_index], block, blocks, fonts, ops)
    if centered is not None:
        target["centeredBounds"] = centered
    return target, block, font, ops


def words(block):
    """Whole shaped words, retaining every original glyph offset and mark."""
    result, current = [], []
    for atom in block["atoms"]:
        if atom["text"].isspace():
            if current:
                result.append(current)
                current = []
        elif any(character.isspace() for character in atom["text"]):
            return []
        else:
            current.append(atom)
    if current:
        result.append(current)
    return result


def glyphs_for(reader, replacement, target_font, parse_ops, observed=None):
    recipes = {}
    budget = 0
    for page_index in range(0 if replacement.isascii() else len(reader.pages)):
        try:
            blocks, fonts, ops, _ = scan(reader, page_index, parse_ops)
        except TextEditRejected:
            continue
        budget += len(ops)
        require(budget <= 1_000_000, "TEXT_EDIT_COMPLEX")
        for block in blocks:
            if not block["safe"] or len(block["fontNames"]) != 1 or fonts[block["font"]].key != target_font.key:
                continue
            for atoms in words(block):
                text = "".join(atom["text"] for atom in atoms)
                glyphs = [glyph for atom in atoms for glyph in atom["glyphs"]]
                x, baseline = min(glyph["x"] for glyph in glyphs), block["baseline"]
                scale = block["size"]
                advance = max(glyph["x"] + glyph["width"] for glyph in glyphs) - x
                if advance > 0 and len(recipes) < 20000:
                    recipes.setdefault(text, ([
                        {"code": glyph["code"], "x": (glyph["x"] - x) / scale,
                         "y": (glyph["y"] - baseline) / scale}
                        for glyph in glyphs], advance / scale))
    result, cursor = [], 0.
    for token in re.findall(r"\s+|\S+", replacement):
        group = {"text": token, "glyphs": []}
        if token in recipes and not token.isascii():
            glyphs, advance = recipes[token]
            group["glyphs"].extend(dict(glyph, x=glyph["x"] + cursor) for glyph in glyphs)
            cursor += advance
        else:
            # Non-Latin contextual glyph order cannot be inferred by reversing
            # ToUnicode. Such words must have a complete observed shaped recipe.
            require(token.isascii() and all(32 <= ord(character) <= 126 for character in token),
                    "TEXT_EDIT_RECIPE")
            offset = 0
            codes = sorted(target_font.reverse, key=lambda value: (-len(value), value))
            while offset < len(token):
                mapped = next((value for value in codes if token.startswith(value, offset)), None)
                require(mapped is not None, "TEXT_EDIT_GLYPH")
                code = target_font.reverse[mapped]
                if target_font.macroman_cff:
                    require(code in (observed or ()), "TEXT_EDIT_GLYPH")
                group["glyphs"].append({"code": code, "x": cursor, "y": 0.})
                cursor += target_font.widths[code] / 1000
                offset += len(mapped)
        result.append(group)
    return result, cursor


def subset_glyphs(replacement, fonts, preferred, block):
    """Join same-face subset encodings for straightforward LTR text."""
    reverse = {}
    for name in [preferred] + sorted(set(fonts) - {preferred}):
        font = fonts[name]
        for character, code in font.reverse.items():
            if (len(character) != 1 or font.macroman_cff
                    and code not in block.get("observedCFF", {}).get(name, ())):
                continue
            reverse.setdefault(character, (name, code))
    groups, advance = [], 0.
    for token in re.findall(r"\s+|\S+", replacement):
        glyphs = []
        for character in token:
            # Complex-script substitutions need real shaping, even when the
            # subset has nominal Unicode mappings for individual characters.
            require(character.isascii() or character in "₹€£¥¢–—−+×÷%’‘“”", "TEXT_EDIT_RECIPE")
            require(character in reverse, "TEXT_EDIT_GLYPH")
            name, code = reverse[character]
            glyphs.append({"code": code, "font": name, "x": advance, "y": 0.})
            advance += fonts[name].widths[code] / 1000
        groups.append({"text": token, "glyphs": glyphs})
    # Tabular digits often use equal advances. Keep their original glyph
    # positions, including tracking and TJ adjustments, when widths match.
    new_glyphs = [glyph for group in groups for glyph in group["glyphs"]]
    old_glyphs = block["glyphs"]
    size = block["size"]
    if len(new_glyphs) == len(old_glyphs) and all(
        abs(fonts[new["font"]].widths[new["code"]] * size / 1000 - old["width"]) < .001
        for new, old in zip(new_glyphs, old_glyphs)
    ):
        for new, old in zip(new_glyphs, old_glyphs):
            new["x"] = (old["x"] - block["x"]) / size
            new["y"] = (old["y"] - block["baseline"]) / size
        advance = (block["right"] - block["x"]) / size
    return groups, advance


def replace(reader, request, parse_ops):
    target, block, font, ops = inspect(reader, request, parse_ops)
    if "replacement" not in request:
        return target, None, None
    require(request["target"] == target, "TEXT_EDIT_STALE")
    replacement = request["replacement"]
    require(isinstance(replacement, str) and 0 < len(replacement) <= 512
            and replacement.strip() and replacement != target["text"]
            and not any(ord(character) < 32 for character in replacement), "TEXT_EDIT_TARGET")
    subset_fonts = {}
    if len(block["fontNames"]) > 1 or "runBounds" in target:
        _, page_fonts, _, _ = scan(reader, target["page"], parse_ops)
        subset_fonts = {name: page_fonts[name] for name in block["fontNames"]}
        glyphs, advance = subset_glyphs(replacement, subset_fonts, target["font"], block)
    else:
        glyphs, advance = glyphs_for(reader, replacement, font, parse_ops,
                                     block.get("observedCFF", {}).get(target["font"]))
    available = target["width"]
    if not subset_fonts and font.ink is not None:
        boxes = [(glyph, font.ink.get(glyph["code"])) for group in glyphs for glyph in group["glyphs"]]
        if all(glyph["code"] in font.ink for glyph, _ in boxes):
            painted = [(glyph, box) for glyph, box in boxes if box is not None]
            if painted:
                bottom = min(target["baseline"] + (glyph["y"] + box[1]) * target["size"] for glyph, box in painted)
                top = max(target["baseline"] + (glyph["y"] + box[3]) * target["size"] for glyph, box in painted)
                from text_edit_space import clear_width
                blocks, fonts, _, _ = scan(reader, target["page"], parse_ops)
                selected = next(item for item in blocks if item["start"] == block["start"])
                available = clear_width(reader.pages[target["page"]], selected, blocks, fonts, ops,
                                        vertical=(bottom, top))
    # Ink can overhang the final advance (for example italic glyphs).
    required_width = advance * target["size"]
    if not subset_fonts and font.ink is not None:
        required_width = max([required_width] + [
            (glyph["x"] + box[2]) * target["size"] for glyph, box in boxes if box is not None
        ])
    origin = target["x"]
    if "runBounds" in target:
        from mixed_text_runs import require_fit
        painted = []
        for group in glyphs:
            for glyph in group["glyphs"]:
                resource = subset_fonts[glyph["font"]]
                require(resource.ink is not None and glyph["code"] in resource.ink, "TEXT_EDIT_RECIPE")
                box = resource.ink[glyph["code"]]
                if box is not None:
                    painted.append(tuple((origin if i % 2 == 0 else target["baseline"])
                                         + (value + glyph["x" if i % 2 == 0 else "y"]) * target["size"]
                                         for i, value in enumerate(box)))
        require(painted, "TEXT_EDIT_TARGET")
        require_fit(target, min(box[0] for box in painted), min(box[1] for box in painted),
                    max(origin + required_width, max(box[2] for box in painted)), max(box[3] for box in painted))
        available = target["availableWidth"]
    if request.get("centerInClearSpace") is True:
        require("centeredBounds" in target, "TEXT_EDIT_OVERFLOW")
        left, right = target["centeredBounds"]
        origin = (left + right - advance * target["size"]) / 2
        # Check the painted extent as well as advance, using a conservative
        # font-wide envelope for any glyph with unknown precise ink bounds.
        for group in glyphs:
            for glyph in group["glyphs"]:
                glyph_font = subset_fonts.get(glyph.get("font"), font)
                ink = glyph_font.ink.get(glyph["code"], "unknown") if glyph_font.ink is not None else "unknown"
                if ink is None:
                    continue
                minimum, maximum = (glyph_font.bbox[0] / 1000, glyph_font.bbox[2] / 1000) if ink == "unknown" else (ink[0], ink[2])
                position = origin + glyph["x"] * target["size"]
                require(position + minimum * target["size"] >= left
                        and position + maximum * target["size"] <= right, "TEXT_EDIT_OVERFLOW")
        require(origin >= left and origin + required_width <= right, "TEXT_EDIT_OVERFLOW")
    else:
        require(required_width <= available + .01, "TEXT_EDIT_OVERFLOW")
    changed = list(ops)
    for index in range(block["start"] + 1, block["end"]):
        args, op = changed[index]
        if op in (b"Tj", b"TJ"):
            changed[index] = ([ByteStringObject(b"")], b"Tj")
        elif op == b"BDC":
            props = copy(args[1].get_object())
            props.pop(NameObject("/SecurePDFRunBounds"), None)
            for key in ("/ActualText", "/SecurePDFWord"):
                if key in props:
                    props[NameObject(key)] = TextStringObject("")
            changed[index] = ([args[0], props], op)
    scale = block["cm"][0]
    fresh = [
        ([NameObject(target["font"]), FloatObject(target["size"] / scale)], b"Tf"),
        positioned_mark(replacement, target)
    ]
    if block.get("scaled"):
        fresh.insert(0, ([FloatObject(0)], b"Tc"))
    active_font = target["font"]
    for group in glyphs:
        fresh.append(([NameObject("/Span"), DictionaryObject({
            NameObject("/SecurePDFWord"): TextStringObject(group["text"])
        })], b"BDC"))
        for glyph in group["glyphs"]:
            name = glyph.get("font", target["font"])
            if name != active_font:
                fresh.append(([NameObject(name), FloatObject(target["size"] / scale)], b"Tf"))
                active_font = name
            x = (origin - block["cm"][4] + glyph["x"] * target["size"]) / scale
            y = (target["baseline"] - block["cm"][5] + glyph["y"] * target["size"]) / scale
            fresh.extend([
                ([FloatObject(1), FloatObject(0), FloatObject(0), FloatObject(1), FloatObject(x), FloatObject(y)], b"Tm"),
                ([ByteStringObject(bytes([glyph["code"]]))], b"Tj"),
            ])
        fresh.append(([], b"EMC"))
    fresh.append(([], b"EMC"))
    if block.get("scaled") or subset_fonts:
        fresh.extend([
            ([NameObject(block["finalFont"]), FloatObject(block["finalFontSize"])], b"Tf"),
            ([FloatObject(block["finalSpacing"])], b"Tc"),
        ])
    if "resume" in block:
        from mixed_text_runs import splice
        changed = splice(ops, block, fresh)
    else:
        changed[block["end"]:block["end"]] = fresh
    return target, changed, replacement


def positioned_mark(text, target):
    props = DictionaryObject({
        NameObject("/ActualText"): TextStringObject(text),
        NameObject("/SecurePDFPositionedText"): FloatObject(1)
    })
    if "runBounds" in target:
        props[NameObject("/SecurePDFRunBounds")] = ArrayObject([FloatObject(value) for value in target["runBounds"]])
    return ([NameObject("/Span"), props], b"BDC")


def indexed_words(block):
    result, offset = [], 0
    for atom in block["atoms"]:
        text = atom["text"]
        length = len(text.encode("utf-16-le")) // 2
        if not text.isspace():
            glyphs = atom["glyphs"]
            x = min(glyph["x"] for glyph in glyphs)
            right = max(glyph["x"] + glyph["width"] for glyph in glyphs)
            result.append({"text": text, "start": offset, "length": length, "x": x,
                           "y": block["baseline"] - block["size"] * .25,
                           "width": right - x, "height": block["size"] * 1.25})
        offset += length
    return result
