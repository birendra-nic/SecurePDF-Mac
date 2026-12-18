"""Bounded, literal-value SpreadsheetML writer and semantic reopen verification."""
from datetime import date
from decimal import Decimal
from pathlib import Path
import re
from xml.etree import ElementTree as E
from zipfile import ZipFile, ZIP_DEFLATED

S = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
R = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
P = "http://schemas.openxmlformats.org/package/2006/relationships"
CT = "http://schemas.openxmlformats.org/package/2006/content-types"
E.register_namespace("", S)
E.register_namespace("r", R)


def xml(tag, attributes=None, parent=None, text=None):
    element = E.Element("{" + S + "}" + tag, attributes or {})
    element.text = text
    if parent is not None:
        parent.append(element)
    return element


def address(row, col):
    letters = ""
    while col:
        col, remainder = divmod(col - 1, 26)
        letters = chr(65 + remainder) + letters
    return letters + str(row)


def typed(raw, header, date_order):
    value = raw.strip()
    original = value
    compact = re.sub(r"\s+", " ", value)
    identifier = bool(re.search(r"\b(id|account|acct|code|reference|ref|invoice|phone|pin|number|no)\b", header, re.I))
    if identifier or re.fullmatch(r"[+-]?0\d+", compact):
        return {"raw": raw, "kind": "text", "value": original}
    match = re.fullmatch(r"(\d{4})-(\d{2})-(\d{2})", compact)
    fields = None
    if match:
        fields = tuple(map(int, match.groups()))
    elif date_order != "text":
        match = re.fullmatch(r"(\d{1,2})[/-](\d{1,2})[/-](\d{4})", compact)
        if match:
            first, second, year = map(int, match.groups())
            fields = (year, second, first) if date_order == "dmy" else (year, first, second)
    if fields:
        try:
            day = date(*fields)
            if day >= date(1900, 3, 1):
                return {"raw": raw, "kind": "date", "value": str((day - date(1899, 12, 30)).days)}
        except ValueError:
            pass
        return {"raw": raw, "kind": "text", "value": original}
    negative = compact.startswith("(") and compact.endswith(")")
    number = compact[1:-1] if negative else compact
    currency = number.startswith(("₹", "$", "€", "£"))
    if currency:
        number = number[1:].strip()
    percent = number.endswith("%")
    if percent:
        number = number[:-1].strip()
    pattern = r"[+-]?(?:\d+|\d{1,3}(?:,\d{3})+|\d{1,2}(?:,\d{2})*,\d{3})(?:\.\d+)?"
    if re.fullmatch(pattern, number):
        plain = number.replace(",", "")
        unsigned = plain.lstrip("+-")
        significant = unsigned.replace(".", "").lstrip("0")
        # Excel stores at most 15 significant digits. Treat longer identifiers as text.
        if len(significant) <= 15 and not re.match(r"0\d", unsigned):
            numeric = Decimal(plain) * (-1 if negative else 1)
            if percent:
                numeric /= 100
            kind = "percent" if percent else "decimal" if currency or "." in number else "number"
            return {"raw": raw, "kind": kind, "value": str(numeric)}
    return {"raw": raw, "kind": "text", "value": original}


def write(root, model, output):
    tables = model["tables"]
    styles = E.Element("{" + S + "}styleSheet")
    fonts = xml("fonts", {"count": "2"}, styles)
    font = xml("font", parent=fonts)
    xml("sz", {"val": "11"}, font)
    xml("name", {"val": "Arial"}, font)
    header_font = xml("font", parent=fonts)
    xml("sz", {"val": "11"}, header_font)
    xml("name", {"val": "Arial"}, header_font)
    xml("b", parent=header_font)
    fills = xml("fills", {"count": "3"}, styles)
    for pattern in ("none", "gray125"):
        xml("patternFill", {"patternType": pattern}, xml("fill", parent=fills))
    solid = xml("patternFill", {"patternType": "solid"}, xml("fill", parent=fills))
    xml("fgColor", {"rgb": "FFDCE6F1"}, solid)
    xml("bgColor", {"indexed": "64"}, solid)
    borders = xml("borders", {"count": "1"}, styles)
    xml("border", parent=borders)
    base = xml("cellStyleXfs", {"count": "1"}, styles)
    xml("xf", {"numFmtId": "0", "fontId": "0", "fillId": "0", "borderId": "0"}, base)
    formats = xml("cellXfs", {"count": "6"}, styles)
    for fmt in ("0", "2", "14", "10", "1"):
        xf = xml("xf", {"numFmtId": fmt, "fontId": "0", "fillId": "0", "borderId": "0",
                        "xfId": "0", "applyNumberFormat": "1", "applyAlignment": "1"}, formats)
        xml("alignment", {"vertical": "top", "wrapText": "1"}, xf)
    header_style = xml("xf", {"numFmtId": "0", "fontId": "1", "fillId": "2", "borderId": "0",
                              "xfId": "0", "applyAlignment": "1"}, formats)
    xml("alignment", {"vertical": "center", "wrapText": "1"}, header_style)
    normal = xml("cellStyles", {"count": "1"}, styles)
    xml("cellStyle", {"name": "Normal", "xfId": "0", "builtinId": "0"}, normal)
    style_ids = {}

    def style_index(cell):
        kind = cell["kind"]
        source = cell.get("style", {})
        if not source:
            if cell["row"] == 0 and kind == "text":
                return 5
            return {"text": 0, "decimal": 1, "date": 2, "percent": 3, "number": 4}[kind]
        family = re.sub(r"^[A-Z]{6}\+", "", source.get("font", "Arial"))
        family = re.sub(r"[-,](?:Bold|Italic|Regular|BoldItalic)$", "", family, flags=re.I)
        size = max(8, min(72, source.get("size", 11)))
        color = source.get("color", "000000")
        fill = source.get("fill")
        bold = source.get("bold", False)
        key = (kind, family, size, color, fill, bold)
        if key in style_ids:
            return style_ids[key]
        font_id = len(fonts)
        font = xml("font", parent=fonts)
        if bold:
            xml("b", parent=font)
        xml("sz", {"val": str(size)}, font)
        xml("color", {"rgb": "FF" + color}, font)
        xml("name", {"val": family}, font)
        fonts.set("count", str(len(fonts)))
        fill_id = 0
        if fill:
            fill_id = len(fills)
            pattern = xml("patternFill", {"patternType": "solid"}, xml("fill", parent=fills))
            xml("fgColor", {"rgb": "FF" + fill}, pattern)
            xml("bgColor", {"indexed": "64"}, pattern)
            fills.set("count", str(len(fills)))
        style_ids[key] = len(formats)
        num_fmt = {"text": "0", "decimal": "2", "date": "14", "percent": "10", "number": "1"}[kind]
        xf = xml("xf", {"numFmtId": num_fmt, "fontId": str(font_id), "fillId": str(fill_id),
                       "borderId": "0", "xfId": "0", "applyFont": "1", "applyFill": "1",
                       "applyNumberFormat": "1", "applyAlignment": "1"}, formats)
        xml("alignment", {"vertical": "center", "wrapText": "1"}, xf)
        formats.set("count", str(len(formats)))
        return style_ids[key]

    sheets = [(table["name"], table) for table in tables]
    if model["includeVisuals"]:
        sheets += [(f"Visual p{page['position']}", page) for page in model["pages"]]
    workbook = xml("workbook")
    sheet_nodes = xml("sheets", parent=workbook)
    relationships = E.Element("Relationships", {"xmlns": P})
    types = E.Element("Types", {"xmlns": CT})
    for extension, content in [("rels", "application/vnd.openxmlformats-package.relationships+xml"),
                               ("xml", "application/xml"), ("png", "image/png")]:
        E.SubElement(types, "Default", Extension=extension, ContentType=content)
    E.SubElement(types, "Override", PartName="/xl/workbook.xml",
                 ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml")
    E.SubElement(types, "Override", PartName="/xl/styles.xml",
                 ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml")
    with ZipFile(output, "x", ZIP_DEFLATED) as package:
        def put(name, node):
            package.writestr(name, E.tostring(node, encoding="utf-8", xml_declaration=True))
        for index, (name, content) in enumerate(sheets, 1):
            xml("sheet", {"name": name, "sheetId": str(index), "{" + R + "}id": f"rId{index}"}, sheet_nodes)
            E.SubElement(relationships, "Relationship", Id=f"rId{index}", Type=R + "/worksheet",
                         Target=f"worksheets/sheet{index}.xml")
            E.SubElement(types, "Override", PartName=f"/xl/worksheets/sheet{index}.xml",
                         ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml")
            sheet = xml("worksheet")
            views = xml("sheetViews", parent=sheet)
            view = xml("sheetView", {"workbookViewId": "0"}, views)
            xml("pane", {"ySplit": "1", "topLeftCell": "A2", "activePane": "bottomLeft", "state": "frozen"}, view)
            columns = xml("cols", parent=sheet)
            count = content.get("columns", 8)
            widths = content.get("columnWidths", [])
            for col in range(1, count + 1):
                width = max(8, min(120, widths[col - 1] / 5.25)) if col <= len(widths) and widths[col - 1] > 0 else 22
                xml("col", {"min": str(col), "max": str(col), "width": f"{width:.2f}", "customWidth": "1"}, columns)
            data = xml("sheetData", parent=sheet)
            if "cells" in content:
                row_nodes = {}
                heights = content.get("rowHeights", [])
                for cell in content["cells"]:
                    row = cell["row"] + 1
                    if row not in row_nodes:
                        height = max(15, min(409, heights[row - 1])) if row <= len(heights) else 32
                        row_nodes[row] = xml("row", {"r": str(row), "ht": f"{height:.2f}", "customHeight": "1"}, data)
                    attrs = {"r": address(row, cell["column"] + 1)}
                    kind = cell["kind"]
                    attrs["s"] = str(style_index(cell))
                    if kind == "text":
                        attrs["t"] = "inlineStr"
                        node = xml("c", attrs, row_nodes[row])
                        text = xml("t", {"{http://www.w3.org/XML/1998/namespace}space": "preserve"},
                                   xml("is", parent=node), cell["value"])
                    else:
                        xml("v", parent=xml("c", attrs, row_nodes[row]), text=cell["value"])
                merged = [cell for cell in content["cells"] if cell["rowSpan"] > 1 or cell["columnSpan"] > 1]
                if merged:
                    merges = xml("mergeCells", {"count": str(len(merged))}, sheet)
                    for cell in merged:
                        ref = address(cell["row"] + 1, cell["column"] + 1) + ":" + address(
                            cell["row"] + cell["rowSpan"], cell["column"] + cell["columnSpan"])
                        xml("mergeCell", {"ref": ref}, merges)
            else:
                row = xml("row", {"r": "1"}, data)
                xml("t", parent=xml("is", parent=xml("c", {"r": "A1", "t": "inlineStr"}, row)),
                    text=f"Source page {content['position']} — image preview")
                xml("drawing", {"{" + R + "}id": "rId1"}, sheet)
                drawing = E.Element("xdr:wsDr", {
                    "xmlns:xdr": "http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing",
                    "xmlns:a": "http://schemas.openxmlformats.org/drawingml/2006/main", "xmlns:r": R})
                anchor = E.SubElement(drawing, "xdr:oneCellAnchor")
                start = E.SubElement(anchor, "xdr:from")
                for tag, value in (("col", "0"), ("colOff", "0"), ("row", "1"), ("rowOff", "0")):
                    E.SubElement(start, "xdr:" + tag).text = value
                E.SubElement(anchor, "xdr:ext", cx=str(content["pixelWidth"] * 9525),
                             cy=str(content["pixelHeight"] * 9525))
                pic = E.SubElement(anchor, "xdr:pic")
                nv = E.SubElement(pic, "xdr:nvPicPr")
                E.SubElement(nv, "xdr:cNvPr", id=str(index), name="Source preview")
                E.SubElement(nv, "xdr:cNvPicPr")
                fill = E.SubElement(pic, "xdr:blipFill")
                E.SubElement(fill, "a:blip", {"r:embed": "rId1"})
                E.SubElement(E.SubElement(fill, "a:stretch"), "a:fillRect")
                shape = E.SubElement(pic, "xdr:spPr")
                E.SubElement(E.SubElement(shape, "a:prstGeom", prst="rect"), "a:avLst")
                E.SubElement(anchor, "xdr:clientData")
                put(f"xl/drawings/drawing{index}.xml", drawing)
                rel = E.Element("Relationships", {"xmlns": P})
                E.SubElement(rel, "Relationship", Id="rId1", Type=R + "/image", Target=f"../media/source{index}.png")
                put(f"xl/drawings/_rels/drawing{index}.xml.rels", rel)
                rel = E.Element("Relationships", {"xmlns": P})
                E.SubElement(rel, "Relationship", Id="rId1", Type=R + "/drawing", Target=f"../drawings/drawing{index}.xml")
                put(f"xl/worksheets/_rels/sheet{index}.xml.rels", rel)
                E.SubElement(types, "Override", PartName=f"/xl/drawings/drawing{index}.xml",
                             ContentType="application/vnd.openxmlformats-officedocument.drawing+xml")
                image = root / f"preview-{content['position']}.png"
                package.write(image, f"xl/media/source{index}.png")
            drawing_reference = sheet.find("{" + S + "}drawing")
            if drawing_reference is not None:
                sheet.remove(drawing_reference)
            xml("pageMargins", {"left": "0.25", "right": "0.25", "top": "0.4", "bottom": "0.4",
                                "header": "0.2", "footer": "0.2"}, sheet)
            if drawing_reference is not None:
                sheet.append(drawing_reference)
            put(f"xl/worksheets/sheet{index}.xml", sheet)
        E.SubElement(relationships, "Relationship", Id="rIdStyles", Type=R + "/styles", Target="styles.xml")
        put("xl/workbook.xml", workbook)
        put("xl/_rels/workbook.xml.rels", relationships)
        put("xl/styles.xml", styles)
        rel = E.Element("Relationships", {"xmlns": P})
        E.SubElement(rel, "Relationship", Id="rId1", Type=R + "/officeDocument", Target="xl/workbook.xml")
        put("_rels/.rels", rel)
        put("[Content_Types].xml", types)
    verify(output, model)


def verify(path, model):
    ns = {"s": S, "r": R}
    with ZipFile(path) as package:
        if package.testzip():
            raise ValueError("XLSX_ARCHIVE_INVALID")
        shared = []
        if "xl/sharedStrings.xml" in package.namelist():
            shared = ["".join(node.itertext()) for node in E.fromstring(package.read("xl/sharedStrings.xml"))]
        rels = {node.attrib["Id"]: node.attrib["Target"] for node in
                E.fromstring(package.read("xl/_rels/workbook.xml.rels"))}
        sheets = {}
        for node in E.fromstring(package.read("xl/workbook.xml")).findall("s:sheets/s:sheet", ns):
            target = rels[node.attrib["{" + R + "}id"]]
            target = target.lstrip("/") if target.startswith("/") else "xl/" + target
            sheets[node.attrib["name"]] = E.fromstring(package.read(target))
        style_root = E.fromstring(package.read("xl/styles.xml"))
        xfs = style_root.find("s:cellXfs", ns)
        custom_formats = {int(n.attrib["numFmtId"]): n.attrib["formatCode"] for n in style_root.findall("s:numFmts/s:numFmt", ns)}
        for table in model["tables"]:
            sheet = sheets[table["name"]]
            cells = {node.attrib["r"]: node for node in sheet.findall(".//s:sheetData/s:row/s:c", ns)}
            for expected in table["cells"]:
                node = cells.get(address(expected["row"] + 1, expected["column"] + 1))
                if node is None and expected["kind"] == "text" and expected["value"] == "":
                    continue
                if node is None or node.find("s:f", ns) is not None:
                    raise ValueError("XLSX_CELL_MISSING")
                raw = node.findtext("s:v", "", ns)
                kind = node.attrib.get("t", "n")
                if kind == "s":
                    value = shared[int(raw)]
                elif kind == "inlineStr":
                    value = "".join(node.find("s:is", ns).itertext())
                else:
                    value = raw
                if expected["kind"] == "text":
                    if kind not in ("s", "inlineStr") or value != expected["value"]:
                        raise ValueError("XLSX_TEXT_CHANGED")
                elif kind != "n" or Decimal(value) != Decimal(expected["value"]):
                    raise ValueError("XLSX_NUMBER_CHANGED")
                if expected["kind"] == "date":
                    fmt = int(xfs[int(node.attrib.get("s", "0"))].attrib.get("numFmtId", "0"))
                    if fmt not in range(14, 23) and not re.search(r"[dy]", custom_formats.get(fmt, ""), re.I):
                        raise ValueError("XLSX_DATE_FORMAT_CHANGED")
            merges = {node.attrib["ref"] for node in sheet.findall("s:mergeCells/s:mergeCell", ns)}
            expected_merges = {address(c["row"] + 1, c["column"] + 1) + ":" +
                               address(c["row"] + c["rowSpan"], c["column"] + c["columnSpan"])
                               for c in table["cells"] if c["rowSpan"] > 1 or c["columnSpan"] > 1}
            if merges != expected_merges:
                raise ValueError("XLSX_MERGES_CHANGED")
        if model["includeVisuals"]:
            for page in model["pages"]:
                if sheets[f"Visual p{page['position']}"].find("s:drawing", ns) is None:
                    raise ValueError("XLSX_VISUAL_MISSING")
