"""Offline OCR on fixed private images, then source-preserving invisible-layer assembly."""
import csv
import io
import json
import math
import os
from pathlib import Path
import resource
import stat
import subprocess
import sys
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parent))
from pdf_worker import read, fixed, Rejected, MAX_FILE
from pypdf import PdfReader, PdfWriter, Transformation
from pypdf.generic import BooleanObject, ContentStream, DictionaryObject, NameObject, NumberObject


def recognize(root, helper, models, language):
    if language not in ("eng", "hin", "eng+hin"):
        raise Rejected("OCR_LANGUAGE_UNSUPPORTED")
    if any(not (models / (code + ".traineddata")).is_file() for code in language.split("+")):
        raise Rejected("OCR_MODEL_MISSING")
    image = fixed(root, "page.png")
    for name in ["layer.pdf", "layer.tsv", "report.json"]:
        if (root / name).exists() or (root / name).is_symlink():
            raise Rejected("OUTPUT_EXISTS")
    command = [str(helper), str(image), str(root / "layer"), "--tessdata-dir", str(models),
               "-l", language, "--oem", "1", "--psm", "1", "--dpi", "240",
               "-c", "textonly_pdf=1", "-c", "tessedit_create_pdf=1", "-c", "tessedit_create_tsv=1"]
    result = subprocess.run(command, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                            stderr=subprocess.DEVNULL, timeout=105,
                            env={"PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8", "OMP_THREAD_LIMIT": "2"})
    if result.returncode:
        raise Rejected("OCR_ENGINE_FAILED")
    data = fixed(root, "layer.tsv").read_bytes()
    if len(data) > 4 * 1024 * 1024:
        raise Rejected("OCR_TEXT_LIMIT")
    words, confidence, lines = [], [], []
    previous_line = None
    for row in csv.DictReader(io.StringIO(data.decode("utf-8")), delimiter="\t"):
        text = row.get("text", "").strip()
        if row.get("level") == "5" and text:
            value = float(row["conf"])
            if not math.isfinite(value):
                raise Rejected("OCR_RESPONSE_INVALID")
            line = tuple(row.get(key) for key in ("page_num", "block_num", "par_num", "line_num"))
            if line != previous_line:
                lines.append([])
                previous_line = line
            lines[-1].append(text)
            words.append(text)
            confidence.append(max(0, min(100, value)))
        if len(words) > 50000:
            raise Rejected("OCR_TEXT_LIMIT")
    text = "\n".join(" ".join(line) for line in lines)
    stats = {"words": len(words), "confidence": sum(confidence) / len(confidence) if confidence else 0,
             "lowConfidenceWords": sum(value < 60 for value in confidence)}
    (root / "report.json").write_text(json.dumps({"text": text, **stats}, ensure_ascii=False))
    fixed(root, "layer.pdf")
    return stats


class OCRIncrementalWriter(PdfWriter):
    def _write_increment(self, stream):
        # The pinned pypdf xref-stream writer omits the stream's own entry.
        # A classic incremental table avoids that defect while retaining
        # the entire original PDF as the prefix of the searchable copy.
        entries = []
        stream.write(b"\n")
        for reference in self.list_objects_in_increment():
            number = reference.idnum
            if any(generation and number in objects for generation, objects in self._reader.xref.items()):
                raise Rejected("OCR_STRUCTURE_UNSUPPORTED")
            entries.append((number, stream.tell()))
            stream.write(f"{number} 0 obj\n".encode())
            reference.get_object().write_to_stream(stream)
            stream.write(b"\nendobj\n")
        start = stream.tell()
        stream.write(b"xref\n")
        for number, offset in entries:
            stream.write(f"{number} 1\n{offset:010d} 00000 n \n".encode())
        trailer = DictionaryObject({
            NameObject("/Size"): NumberObject(len(self._objects) + 1),
            NameObject("/Root"): self.root_object.indirect_reference,
            NameObject("/Prev"): NumberObject(self._reader._startxref),
        })
        for name, value in [("/Info", self._info.indirect_reference if self._info else None), ("/ID", self._ID)]:
            if value is not None:
                trailer[NameObject(name)] = value
        stream.write(b"trailer\n")
        trailer.write_to_stream(stream)
        stream.write(f"\nstartxref\n{start}\n%%EOF\n".encode())


def assemble(root):
    plan = json.loads(fixed(root, "plan.json").read_bytes())
    positions = plan.get("positions")
    if (set(plan) != {"positions"} or not isinstance(positions, list) or len(positions) > 1000
            or any(type(index) is not int for index in positions) or len(set(positions)) != len(positions)):
        raise Rejected("OCR_PLAN_INVALID")
    original = read(root, "input.pdf")
    if any(key in original.root_object for key in ["/AcroForm", "/Perms", "/DSS"]):
        raise Rejected("OCR_STRUCTURE_UNSUPPORTED")
    if any(not 1 <= index <= len(original.pages) for index in positions):
        raise Rejected("OCR_PLAN_INVALID")
    writer = OCRIncrementalWriter(str(root / "input.pdf"), incremental=True)
    for index in positions:
        layer = PdfReader(fixed(root, f"layer-{index}.pdf"), strict=True)
        if layer.is_encrypted or len(layer.pages) != 1:
            raise Rejected("OCR_LAYER_INVALID")
        page = layer.pages[0]
        operations = ContentStream(page.get_contents(), layer).operations
        modes = [values for values, op in operations if op == b"Tr"]
        allowed = {b"q", b"Q", b"cm", b"BT", b"ET", b"Tr", b"Tf", b"Tm", b"Td", b"Tz", b"Tj", b"TJ"}
        if (not modes or any(values != [3] for values in modes)
                or any(op not in allowed for _, op in operations)):
            raise Rejected("OCR_LAYER_VISIBLE")
        target = writer.pages[index - 1]
        crop = target.cropbox
        x, y, width, height = float(crop.left), float(crop.bottom), float(crop.width), float(crop.height)
        rotation = target.rotation % 360
        w, h = float(page.mediabox.width), float(page.mediabox.height)
        if rotation not in (0, 90, 180, 270) or min(w, h, width, height) <= 0:
            raise Rejected("OCR_GEOMETRY")
        sx, sy = (height / w, width / h) if rotation % 180 else (width / w, height / h)
        transforms = {0: (sx, 0, 0, sy, x, y), 90: (0, sx, -sy, 0, x + width, y),
                      180: (-sx, 0, 0, -sy, x + width, y + height),
                      270: (0, -sx, sy, 0, x, y + height)}
        target.merge_transformed_page(page, Transformation(transforms[rotation]), over=True, expand=False)
        target[NameObject("/SecurePDFOCRTextLayer")] = BooleanObject(True)
    writer.add_metadata({"/Producer": "SecurePDF OCR"})
    output = root / "output.pdf"
    if output.exists() or output.is_symlink():
        raise Rejected("OUTPUT_EXISTS")
    writer.write(output)
    fixed(root, "output.pdf")
    return {"words": 0, "confidence": 0, "lowConfidenceWords": 0}


def main():
    try:
        os.setsid()
    except OSError:
        pass
    os.umask(0o077)
    resource.setrlimit(resource.RLIMIT_CPU, (110, 110))
    resource.setrlimit(resource.RLIMIT_FSIZE, (MAX_FILE, MAX_FILE))
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    request_id = ""
    def emit(status, **fields):
        result = dict(protocolVersion=1, requestId=request_id, status=status, result=None, warnings=[], error=None)
        result.update(fields)
        print(json.dumps(result), flush=True)
    try:
        data = sys.stdin.buffer.readline(4097)
        if len(data) > 4096:
            raise Rejected("INVALID_REQUEST")
        request = json.loads(data)
        request_id = request["requestId"]
        uuid.UUID(request_id)
        if (set(request) != {"protocolVersion", "requestId", "command", "input", "options"}
                or type(request["protocolVersion"]) is not int or request["protocolVersion"] != 1 or request["options"] != {}):
            raise Rejected("INVALID_REQUEST")
        root, helper, models = map(Path, sys.argv[1:])
        info = root.lstat()
        if (root != root.resolve() or root.parent != Path("/private/tmp") or not root.name.startswith("SPOCR-")
                or not stat.S_ISDIR(info.st_mode) or stat.S_IMODE(info.st_mode) != 0o700 or info.st_uid != os.getuid()):
            raise Rejected("INVALID_WORKSPACE")
        emit("progress", progress=0.05)
        if request["command"] == "pdf_ocr_page" and set(request["input"]) == {"language"}:
            result = recognize(root, helper, models, request["input"]["language"])
        elif request["command"] == "pdf_ocr_assemble" and request["input"] == {}:
            result = assemble(root)
        else:
            raise Rejected("INVALID_REQUEST")
        emit("success", result={"ocr": result})
    except Rejected as error:
        emit("error", error={"code": str(error), "message": "Offline OCR could not complete safely."})
    except subprocess.TimeoutExpired:
        emit("error", error={"code": "OCR_TIMEOUT", "message": "OCR timed out on this page."})
    except Exception:
        emit("error", error={"code": "OCR_FAILED", "message": "Offline OCR failed. Keep the original PDF."})


if __name__ == "__main__":
    main()
