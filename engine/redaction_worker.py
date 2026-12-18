"""Permanent local redaction, protocol v1, fixed private files."""
import json
import io
import math
import os
from pathlib import Path
import resource
import stat
import sys
import uuid

import pymupdf as fitz
sys.path.insert(0, str(Path(__file__).resolve().parent / "vendor"))
from pypdf import PdfReader, PdfWriter
from pypdf import filters
from pypdf.generic import ContentStream, DictionaryObject, ArrayObject, IndirectObject, StreamObject

for setting in ("MAX_DECLARED_STREAM_LENGTH", "MAX_ARRAY_BASED_STREAM_OUTPUT_LENGTH",
                "JBIG2_MAX_OUTPUT_LENGTH", "LZW_MAX_OUTPUT_LENGTH", "RUN_LENGTH_MAX_OUTPUT_LENGTH",
                "ZLIB_MAX_OUTPUT_LENGTH"):
    setattr(filters, setting, 16 * 1024 * 1024)


class Rejected(Exception):
    pass


def require(condition, code):
    if not condition:
        raise Rejected(code)


def regular(root, name, limit):
    path = root / name
    info = path.lstat()
    require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1
            and info.st_uid == os.getuid() and info.st_size <= limit, "REDACTION_PATH")
    return path


def strip_alternate_text(data):
    """Remove logical/alternate copies that MuPDF redaction can leave in BDC."""
    reader = PdfReader(io.BytesIO(data), strict=True)
    writer = PdfWriter(clone_from=reader)
    pending, visited, budget = [writer.root_object], set(), 250_000
    while pending:
        value = pending.pop()
        budget -= 1
        require(budget >= 0, "REDACTION_LIMIT")
        if isinstance(value, IndirectObject):
            if value.idnum in visited:
                continue
            visited.add(value.idnum)
            value = value.get_object()
        if isinstance(value, DictionaryObject):
            for key in ("/ActualText", "/Alt", "/E", "/PieceInfo", "/Metadata", "/Thumb"):
                value.pop(key, None)
            if isinstance(value, StreamObject) and value.get("/Subtype") == "/Form":
                stream = clean_stream(value, writer)
                value.set_data(stream.get_data())
            pending.extend(value.values())
        elif isinstance(value, ArrayObject):
            pending.extend(value)
    for page in writer.pages:
        contents = page.get_contents()
        if contents is not None:
            page.replace_contents(clean_stream(contents, writer))
    buffer = io.BytesIO()
    writer.write(buffer)
    require(buffer.tell() <= 100 * 1024 * 1024, "REDACTION_LIMIT")
    return buffer.getvalue()


def clean_stream(value, writer):
    require(len(value.get_data()) <= 16 * 1024 * 1024, "REDACTION_LIMIT")
    stream = ContentStream(value, writer)
    require(len(stream.operations) <= 300_000, "REDACTION_LIMIT")
    stream.operations = [(args, op) for args, op in stream.operations if op not in (b"BDC", b"BMC", b"EMC")]
    return stream


def traced_characters(page):
    """Use positioned character boxes, independent of font-wide line height."""
    for span in page.get_texttrace():
        for code, glyph, origin, bounds in span["chars"]:
            require(all(math.isfinite(v) for v in (*origin, *bounds)), "REDACTION_TEXT_VERIFY")
            yield code, tuple(origin), fitz.Rect(bounds)


def verify_removed_text(page, boxes, removed):
    for code, origin, bounds in traced_characters(page):
        require(not any(bounds.intersects(box) for box in boxes), "REDACTION_TEXT_VERIFY")
        # A targeted original character must not reappear at its old position,
        # including when a rewritten font changes its reported bounding box.
        require(not any(code == old_code and abs(origin[0] - old_origin[0]) <= .01
                        and abs(origin[1] - old_origin[1]) <= .01
                        for old_code, old_origin in removed), "REDACTION_TEXT_VERIFY")


def redact(root, progress=lambda value: None):
    plan = json.loads(regular(root, "redaction.json", 65536).read_bytes())
    require(isinstance(plan, dict) and set(plan) == {"version", "regions"}
            and type(plan["version"]) is int and plan["version"] == 1,
            "REDACTION_PLAN")
    regions = plan["regions"]
    require(isinstance(regions, list) and 0 < len(regions) <= 200, "REDACTION_PLAN")
    source = regular(root, "input.pdf", 100 * 1024 * 1024)
    output = root / "output.pdf"
    require(not output.exists() and not output.is_symlink(), "REDACTION_DESTINATION")
    with fitz.open(source) as original:
        require(not original.is_encrypted, "REDACTION_PROTECTED")
        require(0 < original.page_count <= 1000 and original.xref_length() <= 100000, "REDACTION_LIMIT")
        require(not original.get_ocgs(), "REDACTION_LAYERS")
        require(not any(page.first_widget or page.first_annot for page in original), "REDACTION_ANNOTATIONS")
        require(not any(original.xref_get_key(xref, "Type") == ("name", "/Sig")
                        or original.xref_get_key(xref, "FT") == ("name", "/Sig")
                        for xref in range(1, original.xref_length())), "REDACTION_SIGNATURE")
    sanitized = strip_alternate_text(source.read_bytes())
    with fitz.open(stream=sanitized, filetype="pdf") as document:
        require(not document.is_encrypted and 0 < document.page_count <= 1000, "REDACTION_PROTECTED")
        require(not document.get_ocgs(), "REDACTION_LAYERS")
        # Hidden metadata/attachments and bookmarks are removed from the derived
        # copy. Forms, signatures and annotations need a separate verified policy.
        for page in document:
            require(not page.first_widget and not page.first_annot, "REDACTION_ANNOTATIONS")
            require(page.rect.width <= 14400 and page.rect.height <= 14400, "REDACTION_LIMIT")
        for xref in range(1, document.xref_length()):
            if (document.xref_get_key(xref, "Type") == ("name", "/Sig")
                    or document.xref_get_key(xref, "FT") == ("name", "/Sig")):
                raise Rejected("REDACTION_SIGNATURE")
        grouped = {}
        for region in regions:
            require(isinstance(region, dict) and set(region) == {"page", "rect"}, "REDACTION_PLAN")
            index, box = region["page"], region["rect"]
            require(type(index) is int and 0 <= index < document.page_count
                    and isinstance(box, list) and len(box) == 4
                    and all(type(v) in (float, int) and math.isfinite(v) for v in box), "REDACTION_PLAN")
            page = document[index]
            # Swift sends canonical PDF coordinates. MuPDF's page transformation
            # supplies crop offset and PDF bottom-left to unrotated top-left mapping.
            rect = fitz.Rect(*box) * page.transformation_matrix
            require(not rect.is_empty and not rect.is_infinite and rect.width >= .5 and rect.height >= .5,
                    "REDACTION_PLAN")
            bounds = page.rect * page.derotation_matrix
            require(bounds.contains(rect), "REDACTION_BOUNDS")
            grouped.setdefault(index, []).append(rect)
        geometry = [(tuple(p.mediabox), tuple(p.cropbox), p.rotation) for p in document]
        removed = {}
        for index, boxes in grouped.items():
            page = document[index]
            removed[index] = [(code, origin) for code, origin, bounds in traced_characters(page)
                              if any(bounds.intersects(box) for box in boxes)]
            for rect in boxes:
                page.add_redact_annot(rect, fill=(0, 0, 0), cross_out=False)
            require(page.apply_redactions(images=2, graphics=2, text=0), "REDACTION_APPLY")
            progress((list(grouped).index(index) + 1) / len(grouped) * .75)
        document.set_toc([])
        document.scrub(attached_files=True, clean_pages=True, embedded_files=True,
                       hidden_text=True, javascript=True, metadata=True, redactions=False,
                       remove_links=True, reset_fields=True, reset_responses=True,
                       thumbnails=True, xml_metadata=True)
        # Discard alternate representations and old logical strings attached to
        # structure trees or marked content. Clean page streams before saving.
        for key in ("StructTreeRoot", "MarkInfo", "Names", "PieceInfo", "Metadata"):
            document.xref_set_key(document.pdf_catalog(), key, "null")
        for page in document:
            for key in ("PieceInfo", "Metadata"):
                document.xref_set_key(page.xref, key, "null")
        document.save(output, garbage=4, clean=True, deflate=True,
                      incremental=False, encryption=fitz.PDF_ENCRYPT_NONE)
    os.chmod(output, 0o600)
    with fitz.open(output) as checked:
        require(checked.page_count == len(geometry) and checked.embfile_count() == 0
                and not checked.get_toc() and not checked.get_xml_metadata(), "REDACTION_VERIFY")
        for index, page in enumerate(checked):
            require((tuple(page.mediabox), tuple(page.cropbox), page.rotation) == geometry[index]
                    and not page.first_annot and not page.first_widget, "REDACTION_VERIFY")
            if index in grouped:
                verify_removed_text(page, grouped[index], removed[index])
    progress(1)


def main():
    request_id = str(uuid.UUID(int=0))
    def emit(status, progress=None, code=None):
        print(json.dumps(dict(protocolVersion=1, requestId=request_id, status=status,
                              result={}, warnings=[], progress=progress,
                              error=dict(code=code, message="Redaction could not be verified safely.") if code else None)),
              flush=True)
    try:
        if os.getpgrp() != os.getpid():
            os.setsid()
        resource.setrlimit(resource.RLIMIT_CPU, (110, 110))
        resource.setrlimit(resource.RLIMIT_FSIZE, (100 * 1024 * 1024,) * 2)
        resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
        sys.setrecursionlimit(256)
        raw = sys.stdin.buffer.readline(16385)
        require(len(raw) <= 16384 and raw.endswith(b"\n"), "REDACTION_PLAN")
        request = json.loads(raw)
        require(set(request) == {"protocolVersion", "requestId", "command", "input", "options"}
                and type(request["protocolVersion"]) is int and request["protocolVersion"] == 1
                and request["command"] == "pdf_redact"
                and request["input"] == {} and request["options"] == {}, "REDACTION_PLAN")
        uuid.UUID(request["requestId"])
        request_id = request["requestId"]
        root = Path(sys.argv[1])
        info = root.lstat()
        require(not root.is_symlink() and stat.S_ISDIR(info.st_mode) and info.st_uid == os.getuid()
                and info.st_mode & 0o077 == 0, "REDACTION_PATH")
        root = root.resolve(strict=True)
        redact(root, lambda value: emit("progress", progress=value))
        emit("success")
    except Rejected as error:
        emit("error", code=str(error))
    except Exception:
        emit("error", code="REDACTION_FAILED")


if __name__ == "__main__":
    main()
