"""Artifex table geometry and local OCR routes for editable SpreadsheetML."""
import csv
from dataclasses import dataclass
import io
import json
import math
import os
from pathlib import Path
import re
import resource
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from xlsx_package import typed, write, verify


@dataclass(frozen=True)
class Options:
    pages: list
    route: str
    language: str
    dateOrder: str
    includeVisuals: bool

    @classmethod
    def read(cls, root):
        data = json.loads((root / "xlsx-options.json").read_bytes())
        if (set(data) != {"pages", "route", "language", "dateOrder", "includeVisuals"} or
                not isinstance(data["pages"], list) or not 1 <= len(data["pages"]) <= 50 or
                any(type(p) is not int or not 1 <= p <= 1000 for p in data["pages"]) or
                data["pages"] != sorted(set(data["pages"])) or
                data["route"] not in ("auto", "native", "ocr") or
                data["language"] not in ("eng", "hin", "eng+hin") or
                data["dateOrder"] not in ("dmy", "mdy", "text") or type(data["includeVisuals"]) is not bool):
            raise ValueError("XLSX_OPTIONS_INVALID")
        return cls(**data)


def progress(value):
    # Consumed by the supervisor and emitted with the protocol request ID.
    print(json.dumps({"progress": value}), flush=True)


def table_model(rows, cells, position, index, route, options, confidence=None):
    count = max((len(row) for row in rows), default=0)
    if not 2 <= len(rows) <= 5000 or not 2 <= count <= 100 or len(rows) * count > 50000:
        return None
    if sum(bool(c["raw"].strip()) for c in cells) < 4:
        return None
    # Header hints come from all top rows so a merged title does not hide identifiers.
    headers = [" ".join(row[col] or "" for row in rows[:min(2, len(rows))]
                        if col < len(row)) for col in range(count)]
    for cell in cells:
        cell.update(typed(cell["raw"], headers[cell["column"]] if cell["row"] else "", options.dateOrder))
    return {"name": f"{'OCR Data' if route == 'ocr' else 'Data'} p{position} t{index}",
            "page": position, "route": route, "rows": len(rows), "columns": count,
            "confidence": confidence, "cells": cells}


def native_row(table, row_index, row):
    """Recover a one-row stream table when its cells align with the parent grid."""
    for column, cell in enumerate(row):
        if not cell:
            continue
        blocks = list(cell.blocks)
        nested = [block for block in blocks if getattr(block, "is_table_block", False)]
        if not nested:
            yield column, cell, cell.bbox, cell.bg_color
            continue
        if len(blocks) != 1 or table.num_rows < 2:
            raise ValueError("XLSX_NESTED_TABLE")
        child = nested[0]
        row_span, column_span = cell.merged_cells
        if (child.is_lattice_table_block or child.num_rows != 1 or row_span != 1
                or column_span < 2 or child.num_cols != column_span):
            raise ValueError("XLSX_NESTED_TABLE")
        parts = list(child[0])
        if any(not part or part.merged_cells != (1, 1)
               or any(getattr(block, "is_table_block", False) for block in part.blocks)
               for part in parts):
            raise ValueError("XLSX_NESTED_TABLE")
        # Prefer the nearest intact row, either above or below this group.
        candidates = sorted((index for index in range(table.num_rows) if index != row_index),
                            key=lambda index: abs(index - row_index))
        for index in candidates:
            references = [table[index][column + offset] for offset in range(column_span)]
            if all(reference and reference.merged_cells[1] == 1
                   and reference.bbox.x0 <= (part.bbox.x0 + part.bbox.x1) / 2 <= reference.bbox.x1
                   for part, reference in zip(parts, references)):
                for offset, (part, reference) in enumerate(zip(parts, references)):
                    bounds = reference.bbox
                    yield column + offset, part, (bounds.x0, cell.bbox.y0, bounds.x1, cell.bbox.y1), cell.bg_color
                break
        else:
            raise ValueError("XLSX_NESTED_TABLE")



HINDI = re.compile(r"[\u0900-\u097f]")


def read_hindi_cell(page, box, helper, models, multiline):
    import cv2
    import numpy as np
    import pymupdf
    clip = pymupdf.Rect(box)
    clip = pymupdf.Rect(clip.x0 + 1.5, clip.y0 + 1.5, clip.x1 - 1.5, clip.y1 - 1.5) & page.rect
    if clip.is_empty:
        return ""
    scale = min(6, 2400 / max(clip.width, clip.height))
    pixmap = page.get_pixmap(matrix=pymupdf.Matrix(scale, scale), clip=clip, colorspace=pymupdf.csGRAY)
    gray = np.frombuffer(pixmap.samples, np.uint8).reshape(pixmap.height, pixmap.width)
    binary = cv2.threshold(gray, 0, 255, cv2.THRESH_BINARY | cv2.THRESH_OTSU)[1]
    if np.median(binary) == 0:
        binary = 255 - binary
    padded = cv2.copyMakeBorder(binary, 24, 24, 24, 24, cv2.BORDER_CONSTANT, value=255)
    result = subprocess.run([str(helper), "stdin", "stdout", "--tessdata-dir", str(models),
                             "-l", "hin+eng", "--psm", "6" if multiline else "7"],
                            input=cv2.imencode(".png", padded)[1].tobytes(),
                            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=True, timeout=10)
    return result.stdout.decode("utf-8").strip()


def native_tables(path, position, options, source_page=None, helper=None, models=None):
    from pdf2docx import Converter
    converter = Converter(str(path))
    try:
        settings = converter.default_settings
        settings.update(ignore_page_error=False, multi_processing=False)
        converter.parse(pages=[position - 1], **settings)
        page = converter.pages[position - 1]
        if not page.finalized:
            raise ValueError("XLSX_PAGE_PARSE_FAILED")
        output = []
        can_read_hindi = (source_page is not None and not source_page.rotation and helper and models
                          and helper.is_file() and all((models / (lang + ".traineddata")).is_file()
                                                       for lang in ("hin", "eng")))
        for section in page.sections:
            for column in section:
                for table in column.blocks.table_blocks:
                    rows, cells = [], []
                    widths = [0.0] * table.num_cols
                    heights = []
                    recovered = 0
                    review = 0
                    for row_index, row in enumerate(table):
                        values = [None] * table.num_cols
                        heights.append(round(row.height, 2))
                        for column_index, cell, box, background in native_row(table, row_index, row):
                            import pymupdf
                            bounds = pymupdf.Rect(box)
                            raw = cell.text or ""
                            row_span, col_span = map(int, cell.merged_cells)
                            if col_span == 1:
                                widths[column_index] = round(bounds.width, 2)
                            style = {}
                            if background is not None:
                                style["fill"] = f"{background & 0xffffff:06X}"
                            if source_page is not None and not source_page.rotation:
                                blocks = source_page.get_text("dict", clip=bounds, flags=pymupdf.TEXTFLAGS_TEXT)["blocks"]
                                text_lines = [line for block in blocks for line in block.get("lines", [])]
                                spans = [span for line in text_lines for span in line["spans"] if span["text"].strip()]
                                if spans:
                                    span = max(spans, key=lambda item: len(item["text"].strip()))
                                    style.update(font=span["font"], size=round(span["size"], 2),
                                                 color=f"{span['color'] & 0xffffff:06X}", bold=bool(span["flags"] & 16))
                                if can_read_hindi and HINDI.search(raw):
                                    recognized = read_hindi_cell(source_page, bounds, helper, models, len(text_lines) > 1)
                                    if HINDI.search(recognized) and re.findall(r"\d+", raw) == re.findall(r"\d+", recognized):
                                        raw = recognized
                                        recovered += 1
                                    else:
                                        review += 1
                            values[column_index] = raw
                            cells.append({"row": row_index, "column": column_index,
                                          "rowSpan": row_span, "columnSpan": col_span,
                                          "raw": raw, "style": style})
                        rows.append(values)
                    model = table_model(rows, cells, position, len(output) + 1, "native", options)
                    if model:
                        model.update(columnWidths=widths, rowHeights=heights, hindiOCRCells=recovered, hindiReviewCells=review)
                        output.append(model)
        return output
    finally:
        converter.close()


def lines(mask, axis, minimum):
    import numpy as np
    positions = np.flatnonzero(np.count_nonzero(mask, axis=axis) >= minimum).tolist()
    groups = []
    for value in positions:
        if not groups or value - groups[-1][-1] > 2:
            groups.append([])
        groups[-1].append(value)
    return [round(sum(group) / len(group)) for group in groups]


def scan_tables(page, root, position, options, helper, models):
    import cv2
    import numpy as np
    scale = min(240 / 72, 4000 / max(page.rect.width, page.rect.height))
    bitmap = page.get_pixmap(matrix=__import__("pymupdf").Matrix(scale, scale), alpha=False)
    if bitmap.width * bitmap.height > 16_000_000:
        raise ValueError("XLSX_IMAGE_LIMIT")
    rgb = np.frombuffer(bitmap.samples, dtype=np.uint8).reshape(bitmap.height, bitmap.width, 3)
    gray = cv2.cvtColor(rgb, cv2.COLOR_RGB2GRAY)
    binary = cv2.threshold(gray, 0, 255, cv2.THRESH_BINARY_INV | cv2.THRESH_OTSU)[1]
    horizontal = cv2.morphologyEx(binary, cv2.MORPH_OPEN,
                                  cv2.getStructuringElement(cv2.MORPH_RECT, (max(20, bitmap.width // 30), 1)))
    vertical = cv2.morphologyEx(binary, cv2.MORPH_OPEN,
                                cv2.getStructuringElement(cv2.MORPH_RECT, (1, max(20, bitmap.height // 30))))
    grid = cv2.bitwise_or(horizontal, vertical)
    contours = cv2.findContours(grid, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE)[0]
    areas = sorted([cv2.boundingRect(c) for c in contours], key=lambda area: (area[1], area[0]))
    output = []
    for x, y, width, height in areas:
        if width < bitmap.width * .2 or height < 60:
            continue
        xs = lines(vertical[y:y + height, x:x + width], 0, height * .35)
        ys = lines(horizontal[y:y + height, x:x + width], 1, width * .35)
        if len(xs) < 3 or len(ys) < 3:
            continue
        if len(xs) > 101 or len(ys) > 5001 or (len(xs) - 1) * (len(ys) - 1) > 50000:
            raise ValueError("XLSX_CELL_LIMIT")
        image = gray[y:y + height, x:x + width].copy()
        image[cv2.dilate(grid[y:y + height, x:x + width], np.ones((3, 3), np.uint8)) > 0] = 255
        image = cv2.copyMakeBorder(image, 12, 12, 12, 12, cv2.BORDER_CONSTANT, value=255)
        staged = root / "xlsx-ocr.png"
        cv2.imwrite(str(staged), image)
        try:
            result = subprocess.run([str(helper), str(staged), "stdout", "--tessdata-dir", str(models),
                                     "-l", options.language, "--psm", "6", "--dpi", "240", "-c", "tessedit_create_tsv=1"],
                                    stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=True, timeout=90)
        finally:
            staged.unlink(missing_ok=True)
        if len(result.stdout) > 8 * 1024 * 1024:
            raise ValueError("XLSX_OCR_LIMIT")
        words = []
        for item in csv.DictReader(io.StringIO(result.stdout.decode("utf-8")), delimiter="\t"):
            text = item.get("text", "").strip()
            if item.get("level") == "5" and text:
                confidence = float(item["conf"])
                if not math.isfinite(confidence):
                    raise ValueError("XLSX_OCR_INVALID")
                words.append((float(item["left"]) - 12, float(item["top"]) - 12,
                              float(item["width"]), float(item["height"]), text, confidence))
        if len(words) > 50000:
            raise ValueError("XLSX_OCR_LIMIT")
        nr, nc = len(ys) - 1, len(xs) - 1
        parent = list(range(nr * nc))

        def find(index):
            while parent[index] != index:
                parent[index] = parent[parent[index]]
                index = parent[index]
            return index

        def union(left, right):
            parent[find(right)] = find(left)

        for r in range(nr):
            for c in range(nc):
                if c + 1 < nc:
                    edge = vertical[y + ys[r] + 3:y + ys[r + 1] - 3,
                                    x + xs[c + 1] - 2:x + xs[c + 1] + 3]
                    if np.count_nonzero(edge) < max(1, ys[r + 1] - ys[r]) * .35:
                        union(r * nc + c, r * nc + c + 1)
                if r + 1 < nr:
                    edge = horizontal[y + ys[r + 1] - 2:y + ys[r + 1] + 3,
                                      x + xs[c] + 3:x + xs[c + 1] - 3]
                    if np.count_nonzero(edge) < max(1, xs[c + 1] - xs[c]) * .35:
                        union(r * nc + c, (r + 1) * nc + c)
        groups = {}
        for r in range(nr):
            for c in range(nc):
                groups.setdefault(find(r * nc + c), []).append((r, c))
        cells = []
        values = [[""] * nc for _ in range(nr)]
        assigned = 0
        for group in groups.values():
            r0, c0 = min(r for r, _ in group), min(c for _, c in group)
            r1, c1 = max(r for r, _ in group) + 1, max(c for _, c in group) + 1
            if len(group) != (r1 - r0) * (c1 - c0):
                raise ValueError("XLSX_IRREGULAR_SCAN_GRID")
            contained = [word for word in words if xs[c0] <= word[0] + word[2] / 2 <= xs[c1]
                         and ys[r0] <= word[1] + word[3] / 2 <= ys[r1]]
            assigned += len(contained)
            text = " ".join(word[4] for word in sorted(contained, key=lambda w: (round(w[1] / 15), w[0])))
            values[r0][c0] = text
            cells.append({"row": r0, "column": c0, "rowSpan": r1 - r0, "columnSpan": c1 - c0, "raw": text})
        if assigned != len(words):
            raise ValueError("XLSX_UNASSIGNED_OCR")
        confidence = sum(w[5] for w in words) / len(words) if words else 0
        model = table_model(values, sorted(cells, key=lambda c: (c["row"], c["column"])),
                            position, len(output) + 1, "ocr", options, confidence)
        if model:
            output.append(model)
    return output


def extract(root, options, helper, models):
    import pymupdf
    document = pymupdf.open(root / "input.pdf")
    try:
        if document.needs_pass or document.page_count > 1000 or max(options.pages) > document.page_count:
            raise ValueError("XLSX_INPUT_INVALID")
        tables, pages, warnings = [], [], []
        total_cells, total_images = 0, 0
        for offset, position in enumerate(options.pages):
            progress(.1 + .75 * offset / len(options.pages))
            page = document[position - 1]
            found = []
            if options.route != "ocr" and page.get_text().strip():
                found = native_tables(root / "input.pdf", position, options, page, helper, models)
            if not found and options.route != "native":
                if helper is None or models is None or any(
                        not (models / (code + ".traineddata")).is_file() for code in options.language.split("+")):
                    raise ValueError("XLSX_OCR_UNAVAILABLE")
                found = scan_tables(page, root, position, options, helper, models)
            if not found:
                warnings.append(f"No table found on page {position}. Scanned borderless or unclear grids need review.")
            if any(t["route"] == "ocr" for t in found):
                warnings.append(f"Page {position} uses OCR. Review every value and identifier against the source.")
            if any(t["route"] == "native" and any(re.search(r"[\u0900-\u097f]", c["raw"])
                   for c in t["cells"]) for t in found):
                recovered = sum(t.get("hindiOCRCells", 0) for t in found)
                if recovered:
                    warnings.append(f"Page {position}: Hindi OCR was used in {recovered} cells. Review spelling and numbers against the source.")
                review = sum(t.get("hindiReviewCells", 0) for t in found)
                if review:
                    warnings.append(f"Page {position}: PDF text was kept in {review} Hindi cells where OCR was unclear or changed digits.")
                elif not recovered:
                    warnings.append(f"Page {position} contains Hindi text. Compare spelling and spacing with the source preview.")
            tables.extend(found)
            total_cells += sum(t["rows"] * t["columns"] for t in found)
            if total_cells > 50000 or len(tables) > 200:
                raise ValueError("XLSX_CELL_LIMIT")
            bitmap = page.get_pixmap(matrix=pymupdf.Matrix(min(96 / 72, 1600 / max(page.rect.width, page.rect.height)),
                                                           min(96 / 72, 1600 / max(page.rect.width, page.rect.height))),
                                      alpha=False)
            path = root / f"preview-{position}.png"
            bitmap.save(path)
            total_images += path.stat().st_size
            if total_images > 60 * 1024 * 1024:
                raise ValueError("XLSX_IMAGE_LIMIT")
            pages.append({"position": position, "pixelWidth": bitmap.width, "pixelHeight": bitmap.height})
        if not tables:
            raise ValueError("XLSX_NO_TABLES")
        model = {"version": 1, "tables": tables, "pages": pages, "warnings": warnings,
                 "includeVisuals": options.includeVisuals, "dateOrder": options.dateOrder}
        data = json.dumps(model, ensure_ascii=False)
        if len(data.encode()) > 16 * 1024 * 1024:
            raise ValueError("XLSX_MODEL_LIMIT")
        (root / "xlsx-model.json").write_text(data, encoding="utf-8")
    finally:
        document.close()


def read_model(root):
    path = root / "xlsx-model.json"
    if path.stat().st_size > 16 * 1024 * 1024 or path.is_symlink():
        raise ValueError("XLSX_MODEL_INVALID")
    model = json.loads(path.read_bytes())
    if model["version"] != 1 or not 1 <= len(model["tables"]) <= 200:
        raise ValueError("XLSX_MODEL_INVALID")
    count = 0
    for table in model["tables"]:
        occupied = set()
        if not 2 <= table["rows"] <= 5000 or not 2 <= table["columns"] <= 100:
            raise ValueError("XLSX_MODEL_INVALID")
        for cell in table["cells"]:
            count += 1
            if count > 50000 or not 1 <= cell["rowSpan"] <= table["rows"] or not 1 <= cell["columnSpan"] <= table["columns"]:
                raise ValueError("XLSX_MODEL_INVALID")
            if not 0 <= cell["row"] < table["rows"] or not 0 <= cell["column"] < table["columns"]:
                raise ValueError("XLSX_MODEL_INVALID")
            for row in range(cell["row"], cell["row"] + cell["rowSpan"]):
                for col in range(cell["column"], cell["column"] + cell["columnSpan"]):
                    if row >= table["rows"] or col >= table["columns"] or (row, col) in occupied:
                        raise ValueError("XLSX_OVERLAPPING_CELLS")
                    occupied.add((row, col))
            if cell["kind"] not in ("text", "date", "number", "decimal", "percent") or len(cell["value"]) > 32767:
                raise ValueError("XLSX_MODEL_INVALID")
    for page in model["pages"]:
        if type(page["position"]) is not int or not 1 <= page["position"] <= 1000:
            raise ValueError("XLSX_MODEL_INVALID")
    return model


if __name__ == "__main__":
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    resource.setrlimit(resource.RLIMIT_FSIZE, (100 * 1024 * 1024, 100 * 1024 * 1024))
    resource.setrlimit(resource.RLIMIT_CPU, (240, 240))
    root, command = Path(sys.argv[1]), sys.argv[2]
    try:
        if command == "pdf_xlsx_extract":
            helper = Path(sys.argv[3]) if len(sys.argv) > 3 and sys.argv[3] else None
            models = Path(sys.argv[4]) if len(sys.argv) > 4 and sys.argv[4] else None
            extract(root, Options.read(root), helper, models)
        elif command == "pdf_xlsx_write":
            write(root, read_model(root), root / "result.xlsx")
        elif command == "pdf_xlsx_verify":
            verify(root / "result.xlsx", read_model(root))
        else:
            raise ValueError("XLSX_COMMAND_INVALID")
    except Exception as error:
        code = str(error) if re.fullmatch(r"XLSX_[A-Z_]+", str(error)) else "XLSX_ENGINE_FAILED"
        print(json.dumps({"error": code}), flush=True)
        sys.exit(1)
