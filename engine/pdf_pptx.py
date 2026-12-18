"""Prepare a local, self-contained Flat ODF presentation for Impress."""
import base64
import json
from pathlib import Path
import re
import resource
import sys
from xml.etree import ElementTree as ET

import pymupdf

sys.path.insert(0, str(Path(__file__).resolve().parent))
from pdf_xlsx import HINDI, read_hindi_cell

NS = {
    "office": "urn:oasis:names:tc:opendocument:xmlns:office:1.0",
    "style": "urn:oasis:names:tc:opendocument:xmlns:style:1.0",
    "text": "urn:oasis:names:tc:opendocument:xmlns:text:1.0",
    "draw": "urn:oasis:names:tc:opendocument:xmlns:drawing:1.0",
    "fo": "urn:oasis:names:tc:opendocument:xmlns:xsl-fo-compatible:1.0",
    "svg": "urn:oasis:names:tc:opendocument:xmlns:svg-compatible:1.0",
}
for key, uri in NS.items():
    ET.register_namespace(key, uri)


def qualified(name):
    prefix, local = name.split(":")
    return "{" + NS[prefix] + "}" + local


def node(parent, tag, attrs=None, text=None):
    tag = qualified(tag)
    attrs = {qualified(k): str(v) for k, v in (attrs or {}).items()}
    result = ET.SubElement(parent, tag, attrs) if parent is not None else ET.Element(tag, attrs)
    result.text = text
    return result


def pt(value):
    return f"{value:.4f}pt"


def build(root, helper, models):
    mode = (root / "pptx-mode.txt").read_text().strip()
    if mode not in ("visual", "editable"):
        raise ValueError("PPTX_MODE_INVALID")
    with pymupdf.open(root / "input.pdf") as pdf:
        if pdf.needs_pass or not 1 <= len(pdf) <= 50:
            raise ValueError("PPTX_PAGE_LIMIT")
        width, height = pdf[0].rect.width, pdf[0].rect.height
        if not 72 <= width <= 4032 or not 72 <= height <= 4032:
            raise ValueError("PPTX_SIZE_UNSUPPORTED")
        root_xml = node(None, "office:document", {"office:version": "1.3",
                        "office:mimetype": "application/vnd.oasis.opendocument.presentation"})
        common = node(root_xml, "office:styles")
        graphic = node(common, "style:style", {"style:name": "Positioned", "style:family": "graphic"})
        node(graphic, "style:graphic-properties", {
            "draw:fill": "none", "draw:stroke": "none", "fo:padding": "0pt",
            "draw:auto-grow-height": "false", "draw:auto-grow-width": "false",
            "draw:textarea-vertical-align": "top"})
        styles = node(root_xml, "office:automatic-styles")
        layout = node(styles, "style:page-layout", {"style:name": "PageSize"})
        node(layout, "style:page-layout-properties", {"fo:page-width": pt(width),
             "fo:page-height": pt(height), "fo:margin": "0pt",
             "style:print-orientation": "landscape" if width >= height else "portrait"})
        master = node(root_xml, "office:master-styles")
        node(master, "style:master-page", {"style:name": "Source", "style:page-layout-name": "PageSize"})
        body = node(node(root_xml, "office:body"), "office:presentation")
        mixed = False
        text_pages = 0
        hindi_review = False
        image_bytes = 0
        text_style_names = {}
        required_text = []
        for index, page in enumerate(pdf, 1):
            print(json.dumps({"progress": (index - 1) / len(pdf)}), flush=True)
            rect = page.rect
            if rect.is_empty:
                raise ValueError("PPTX_SIZE_UNSUPPORTED")
            mixed |= abs(rect.width - width) > .01 or abs(rect.height - height) > .01
            fit = min(width / rect.width, height / rect.height)
            left, top = (width - fit * rect.width) / 2, (height - fit * rect.height) / 2
            slide = node(body, "draw:page", {"draw:name": f"Page {index}", "draw:master-page-name": "Source"})

            def frame(x, y, w, h):
                return node(slide, "draw:frame", {"draw:style-name": "Positioned",
                            "svg:x": pt(left + fit*x), "svg:y": pt(top + fit*y),
                            "svg:width": pt(fit*w), "svg:height": pt(fit*h)})

            lines = []
            if mode == "editable":
                if page.rotation:
                    raise ValueError("PPTX_ROTATED_EDITABLE")
                blocks = page.get_text("dict", flags=pymupdf.TEXTFLAGS_TEXT)["blocks"]
                for block in blocks:
                    for line in block.get("lines", []):
                        if line["dir"][0] < .999 or line["wmode"]:
                            raise ValueError("PPTX_TRANSFORMED_TEXT")
                        for span in line["spans"]:
                            if span["text"].strip() and span.get("alpha", 255) != 0:
                                lines.append(span)
                if len(lines) > 2500:
                    raise ValueError("PPTX_TEXT_LIMIT")

            for span in lines:
                text = span["text"]
                if HINDI.search(text):
                    hindi_review = True
                    if helper and models and helper.is_file() and all(
                            (models / (lang + ".traineddata")).is_file() for lang in ("hin", "eng")):
                        bounds = pymupdf.Rect(span["bbox"]) + (-2, -2, 2, 2)
                        candidate = read_hindi_cell(page, bounds, helper, models, False)
                        if HINDI.search(candidate) and re.findall(r"\d+", text) == re.findall(r"\d+", candidate):
                            span["text"] = candidate
            # Rasterize the artwork without the text that is rebuilt above it.
            if lines:
                for span in lines:
                    bounds = pymupdf.Rect(span["bbox"])
                    page.add_redact_annot(bounds, fill=False, cross_out=False)
                page.apply_redactions(images=0, graphics=0, text=0)
                text_pages += 1
            scale = min(150 / 72, 3200 / max(rect.width, rect.height))
            image = page.get_pixmap(matrix=pymupdf.Matrix(scale, scale), alpha=False).tobytes("png")
            image_bytes += len(image)
            if image_bytes > 48 * 1024 * 1024:
                raise ValueError("PPTX_IMAGE_LIMIT")
            picture = node(frame(0, 0, rect.width, rect.height), "draw:image")
            node(picture, "office:binary-data", text=base64.b64encode(image).decode("ascii"))
            required_text.append([span["text"] for span in lines])
            for span in lines:
                x0, y0, x1, y1 = span["bbox"]
                family = re.sub(r"^[A-Z]{6}\+", "", span["font"])
                family = re.sub(r"[-,](BoldItalic|Bold|Italic|Regular)$", "", family, flags=re.I)
                font_size = pt(span["size"] * fit)
                color = f"#{span['color'] & 0xffffff:06x}"
                key = (family, font_size, color, span["flags"] & 18)
                if key not in text_style_names:
                    name = f"Text{len(text_style_names)}"
                    text_style_names[key] = name
                    style = node(styles, "style:style", {"style:name": name, "style:family": "paragraph"})
                    node(style, "style:paragraph-properties", {"fo:margin": "0pt"})
                    props = {"fo:font-family": family, "style:font-family-complex": family,
                             "fo:font-size": font_size, "style:font-size-complex": font_size,
                             "fo:color": color, "fo:font-weight": "bold" if span["flags"] & 16 else "normal",
                             "fo:font-style": "italic" if span["flags"] & 2 else "normal"}
                    node(style, "style:text-properties", props)
                text_box = node(frame(x0, y0, max(1, rect.width-x0), max(y1-y0, span["size"]*1.3)), "draw:text-box")
                node(text_box, "text:p", {"text:style-name": text_style_names[key]}, span["text"])
        if mode == "editable" and not text_pages:
            raise ValueError("PPTX_NO_TEXT")
        ET.ElementTree(root_xml).write(root / "input.fodp", encoding="utf-8", xml_declaration=True)
        (root / "pptx-report.json").write_text(json.dumps({"slides": len(pdf), "width": width, "height": height,
             "textPages": text_pages, "hindiReview": hindi_review, "mixedSizes": mixed, "expectedText": required_text}))


if __name__ == "__main__":
    resource.setrlimit(resource.RLIMIT_FSIZE, (100 * 1024 * 1024, 100 * 1024 * 1024))
    try:
        build(Path(sys.argv[1]), Path(sys.argv[3]) if len(sys.argv) > 3 and sys.argv[3] else None,
              Path(sys.argv[4]) if len(sys.argv) > 4 and sys.argv[4] else None)
    except Exception as error:
        code = str(error)
        print(json.dumps({"error": code if re.fullmatch(r"PPTX_[A-Z_]+", code) else "PPTX_ENGINE_FAILED"}), flush=True)
        sys.exit(1)
