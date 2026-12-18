"""Build a local DOCX from a private, native-generated page plan."""
import json
import os
import re
import stat
import subprocess
import sys
from pathlib import Path
from xml.parsers import expat
from zipfile import ZipFile, ZIP_DEFLATED

W = "http://schemas.openxmlformats.org/wordprocessingml/2006/main"
R = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
REL = "http://schemas.openxmlformats.org/package/2006/relationships"
WP = "http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing"
A = "http://schemas.openxmlformats.org/drawingml/2006/main"
PIC = "http://schemas.openxmlformats.org/drawingml/2006/picture"


def paragraph(text):
    text = re.sub(r"[^\x09\x0a\x0d\x20-\ud7ff\ue000-\ufffd\U00010000-\U0010ffff]", "", text)
    text = text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
    return (f'<w:p><w:r><w:rPr><w:rFonts w:ascii="Arial" w:hAnsi="Arial" '
            f'w:cs="Devanagari Sangam MN"/><w:lang w:val="en-US" w:bidi="hi-IN"/>'
            f'</w:rPr><w:t xml:space="preserve">{text}</w:t></w:r></w:p>')


def editable(text):
    rows = [re.split(r"\t+| {3,}", line.strip()) for line in text.splitlines()]
    index = 0
    while index < len(rows):
        width = len(rows[index])
        end = index + 1
        if 2 <= width <= 8:
            while end < len(rows) and len(rows[end]) == width:
                end += 1
        if end - index >= 2:
            yield ('<w:tbl><w:tblPr><w:tblW w:w="5000" w:type="pct"/></w:tblPr>'
                   '<w:tblGrid>' + '<w:gridCol/>' * width + '</w:tblGrid>')
            for row in rows[index:end]:
                yield '<w:tr>' + ''.join('<w:tc>' + paragraph(cell) + '</w:tc>' for cell in row) + '</w:tr>'
            yield '</w:tbl>'
        else:
            yield paragraph("   ".join(rows[index]))
        index = end


def section(width, height, margin):
    return (f'<w:sectPr><w:type w:val="nextPage"/><w:pgSz w:w="{width}" w:h="{height}"'
            + (' w:orient="landscape"' if width > height else '') +
            f'/><w:pgMar w:top="{margin}" w:right="{margin}" w:bottom="{margin}" '
            f'w:left="{margin}" w:header="0" w:footer="0" w:gutter="0"/></w:sectPr>')


def picture(index, width, height, following_section):
    scale = min((width - 80) / width, (height - 260) / height)
    x, y = int(width * scale * 635), int(height * scale * 635)
    return (f'<w:p><w:pPr><w:spacing w:before="0" w:after="0"/><w:jc w:val="center"/>'
            f'{following_section}</w:pPr><w:r><w:drawing><wp:inline><wp:extent cx="{x}" cy="{y}"/>'
            f'<wp:docPr id="{index}" name="Page {index}"/><a:graphic><a:graphicData uri="{PIC}">'
            f'<pic:pic><pic:nvPicPr><pic:cNvPr id="{index}" name="Page {index}"/><pic:cNvPicPr/>'
            f'</pic:nvPicPr><pic:blipFill><a:blip r:embed="rId{index}"/><a:stretch><a:fillRect/>'
            f'</a:stretch></pic:blipFill><pic:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="{x}" cy="{y}"/>'
            f'</a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></pic:spPr></pic:pic>'
            f'</a:graphicData></a:graphic></wp:inline></w:drawing></w:r></w:p>')


def file(root, name, limit):
    path = root / name
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_size > limit:
        raise ValueError("Invalid staged file")
    return path


def build(root):
    plan = json.loads(file(root, "docx-plan.json", 65536).read_bytes())
    pages, mode = plan["pages"], plan["mode"]
    if mode not in ("visual", "editable") or not 1 <= len(pages) <= 500:
        raise ValueError("Invalid plan")
    visual = mode == "visual"
    output = root / "result.docx"
    with ZipFile(output, "x", ZIP_DEFLATED) as doc:
        doc.writestr("[Content_Types].xml",
            '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
            '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
            '<Default Extension="png" ContentType="image/png"/>'
            '<Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/></Types>')
        doc.writestr("_rels/.rels",
            f'<Relationships xmlns="{REL}"><Relationship Id="rId1" Type="{R}/officeDocument" Target="word/document.xml"/></Relationships>')
        links = []
        with doc.open("word/document.xml", "w") as body:
            def write(xml):
                body.write(xml.encode("utf-8"))
            write(f'<w:document xmlns:w="{W}" xmlns:r="{R}" xmlns:wp="{WP}" xmlns:a="{A}" xmlns:pic="{PIC}"><w:body>')
            for index, size in enumerate(pages, 1):
                width, height = size
                if not all(type(value) is int and 2000 <= value <= 31680 for value in size):
                    raise ValueError("Invalid dimensions")
                if visual:
                    write(picture(index, width, height, section(width, height, 40) if index < len(pages) else ""))
                    links.append(f'<Relationship Id="rId{index}" Type="{R}/image" Target="media/page-{index}.png"/>')
                else:
                    for part in editable(file(root, f"docx-{index}.txt", 1024 * 1024).read_text(encoding="utf-8")):
                        write(part)
                    if index < len(pages):
                        write('<w:p><w:r><w:br w:type="page"/></w:r></w:p>')
            write(section(width, height, 40 if visual else 900) + '</w:body></w:document>')
        if visual:
            for index in range(1, len(pages) + 1):
                doc.write(file(root, f"docx-{index}.png", 96 * 1024 * 1024), f"word/media/page-{index}.png")
            doc.writestr("word/_rels/document.xml.rels", f'<Relationships xmlns="{REL}">' + "".join(links) + '</Relationships>')
    verify(output)


def verify(output, require_text=False):
    has_text = False
    with ZipFile(output) as doc:
        if doc.testzip():
            raise ValueError("Corrupt DOCX")
        for required in ("[Content_Types].xml", "_rels/.rels", "word/document.xml"):
            doc.getinfo(required)
        for name in doc.namelist():
            if name.endswith((".xml", ".rels")):
                parser = expat.ParserCreate(namespace_separator=" ")
                if name == "word/document.xml" and require_text:
                    in_text = False

                    def start(tag, _attributes):
                        nonlocal in_text
                        in_text = tag == W + " t"

                    def end(_tag):
                        nonlocal in_text
                        in_text = False

                    def characters(value):
                        nonlocal has_text
                        if in_text and value.strip():
                            has_text = True

                    parser.StartElementHandler = start
                    parser.EndElementHandler = end
                    parser.CharacterDataHandler = characters
                with doc.open(name) as xml:
                    parser.ParseFile(xml)
    if require_text and not has_text:
        raise ValueError("No editable text")


if __name__ == "__main__":
    request = json.loads(sys.stdin.buffer.readline(65537))
    reply = {"protocolVersion": 1, "requestId": request["requestId"], "warnings": []}
    try:
        root = Path(sys.argv[1])
        info = root.lstat()
        if (request["protocolVersion"] != 1 or request["command"] not in ("pdf_docx_write", "pdf_docx_layout", "pdf_docx_artifex") or
                root.parent != Path("/private/tmp") or not root.name.startswith("SPOCR-") or
                not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077):
            raise ValueError("Invalid request")
        if request["command"] != "pdf_docx_write":
            # Foundation may already have started the worker as a process-group leader.
            if os.getpgrp() != os.getpid():
                os.setsid()
            file(root, "input.pdf", 100 * 1024 * 1024)
            if request["command"] in ("pdf_docx_artifex"):
                python = sys.argv[2]
                args = [python, "-I", "-B", str(Path(__file__).with_name("pdf2docx_trial.py")), str(root)]
            else:
                node, bundle, wasm = sys.argv[2:]
                args = [node, "--max-old-space-size=768", bundle, str(root), wasm]
            subprocess.run(args,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True, timeout=160)
            verify(file(root, "result.docx", 100 * 1024 * 1024), require_text=True)

        else:
            build(root)
        reply.update(status="success", result={}, error=None)
    except (OSError, ValueError, TypeError, KeyError, expat.ExpatError, subprocess.SubprocessError):
        reply.update(status="error", error={"code": "DOCX_BUILD_FAILED", "message": "Unable to package DOCX"})
    print(json.dumps(reply))
