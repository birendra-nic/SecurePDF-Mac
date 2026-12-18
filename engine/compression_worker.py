"""Offline qpdf cleanup and bounded JPEG replacement in a private workspace."""

import math
import json
import os
from pathlib import Path
import re
import resource
import stat
import struct
import zlib
import subprocess
import sys
import tempfile
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parent))
from pdf_worker import MAX_FILE, Rejected, fixed, read
from pypdf import PdfWriter
from pypdf.filters import ASCII85Decode
from pypdf.generic import ContentStream, NameObject, NumberObject

PRESETS = {"detail": (300, 90), "balanced": (150, 80), "compact": (96, 72)}
IMAGE_KEYS = {
    "/Type", "/Subtype", "/Width", "/Height", "/ColorSpace", "/BitsPerComponent",
    "/Filter", "/Length", "/Interpolate", "/DecodeParms",
}


def jpeg_size(data):
    """Read bounded SOF dimensions before invoking a native image decoder."""
    if data[:2] != b"\xff\xd8":
        return None
    position = 2
    while position + 9 < min(len(data), 1024 * 1024):
        if data[position] != 255:
            return None
        marker = data[position + 1]
        if marker == 255:
            position += 1
            continue
        length = int.from_bytes(data[position + 2:position + 4], "big")
        if length < 2 or position + 2 + length > len(data):
            return None
        if marker in (0xC0, 0xC1, 0xC2) and length >= 8 and data[position + 4] == 8:
            height = int.from_bytes(data[position + 5:position + 7], "big")
            width = int.from_bytes(data[position + 7:position + 9], "big")
            return width, height, data[position + 9]
        if marker in (0xDA, 0xD9):
            return None
        position += 2 + length
    return None


def jpeg_data(image):
    data = image._data
    if len(data) > 16 * 1024 * 1024:
        return None
    encoding = image.get("/Filter")
    if encoding == "/DCTDecode":
        return data
    if encoding == ["/ASCII85Decode", "/DCTDecode"]:
        return ASCII85Decode.decode(data)
    return None


def image_components(image):
    color = image.get("/ColorSpace")
    color = color.get_object() if color is not None else None
    direct = {"/DeviceGray": 1, "/DeviceRGB": 3}.get(str(color))
    if direct:
        return direct, None
    if isinstance(color, list) and len(color) == 2 and color[0] == "/ICCBased":
        profile = color[1].get_object()
        components = profile.get("/N")
        data = profile.get_data()
        if (components in (1, 3) and 128 <= len(data) <= 1024 * 1024 and data[36:40] == b"acsp"
                and data[16:20] == (b"GRAY" if components == 1 else b"RGB ")):
            return int(components), data
    return None, None


def flate_samples(image, width, height, components):
    encoding = image.get("/Filter")
    if encoding != "/FlateDecode":
        return None
    if width * height * components > 16 * 1024 * 1024:
        return None
    data = image.get_data()
    return data if len(data) == width * height * components else None


def png_bytes(samples, width, height, components, profile):
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    header = struct.pack(">IIBBBBB", width, height, 8, 0 if components == 1 else 2, 0, 0, 0)
    compressor = zlib.compressobj()
    parts = []
    stride = width * components
    for row in range(height):
        parts.append(compressor.compress(b"\0" + samples[row * stride:(row + 1) * stride]))
    parts.append(compressor.flush())
    color = chunk(b"iCCP", b"PDF profile\0\0" + zlib.compress(profile)) if profile else b""
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + color + chunk(b"IDAT", b"".join(parts)) + chunk(b"IEND", b"")


def same_profile_samples(original, encoded):
    if encoded is None or len(original) != len(encoded):
        return False
    # sips resets the header's rendering-intent preference during resampling.
    # All sample-encoding/color-transform bytes must still match. The PDF keeps
    # the original ICC profile, including its original intent.
    return original[:64] == encoded[:64] and original[68:] == encoded[68:]


def jpeg_profile(data):
    chunks = {}
    position = 2
    while position + 4 < len(data):
        if data[position] != 255:
            break
        marker = data[position + 1]
        if marker in (0xDA, 0xD9):
            break
        length = int.from_bytes(data[position + 2:position + 4], "big")
        if length < 2 or position + 2 + length > len(data):
            break
        payload = data[position + 4:position + 2 + length]
        if marker == 0xE2 and payload.startswith(b"ICC_PROFILE\0") and len(payload) >= 14:
            chunks[payload[12]] = (payload[13], payload[14:])
        position += 2 + length
    if not chunks:
        return None
    count = next(iter(chunks.values()))[0]
    if set(chunks) != set(range(1, count + 1)) or any(value[0] != count for value in chunks.values()):
        return None
    return b"".join(chunks[index][1] for index in range(1, count + 1))


def page_image_sizes(page):
    """Maximum physical footprint for direct page images, in PDF points."""
    resources = page.get("/Resources")
    resources = resources.get_object() if resources else {}
    objects = resources.get("/XObject")
    objects = objects.get_object() if objects else {}
    blocked, visited = set(), set()
    pending = [obj.get_object() for obj in objects.values() if obj.get_object().get("/Subtype") == "/Form"]
    while pending:
        form = pending.pop()
        if id(form) in visited:
            continue
        visited.add(id(form))
        if len(visited) > 10000:
            raise Rejected("IMAGE_LIMIT")
        nested_resources = form.get("/Resources")
        nested = nested_resources.get_object().get("/XObject") if nested_resources else None
        if nested:
            for reference in nested.get_object().values():
                obj = reference.get_object()
                if obj.get("/Subtype") == "/Image":
                    blocked.add(id(obj))
                elif obj.get("/Subtype") == "/Form":
                    pending.append(obj)
    content = page.get_contents()
    if content is None:
        return {}, blocked
    if len(content.get_data()) > 16 * 1024 * 1024:
        raise Rejected("CONTENT_LIMIT")
    operations = ContentStream(content, page.pdf).operations
    if len(operations) > 200000:
        raise Rejected("CONTENT_LIMIT")
    matrix = (1, 0, 0, 1, 0, 0)
    stack, sizes = [], {}
    unit = float(page.get("/UserUnit", 1))
    if not math.isfinite(unit) or not 0 < unit <= 75000:
        raise Rejected("INVALID_GEOMETRY")
    for operands, operator in operations:
        if operator == b"q":
            stack.append(matrix)
            if len(stack) > 100:
                raise Rejected("CONTENT_LIMIT")
        elif operator == b"Q":
            if not stack:
                raise Rejected("INVALID_GEOMETRY")
            matrix = stack.pop()
        elif operator == b"cm":
            a,b,c,d,e,f = map(float, operands)
            x,y,z,w,u,v = matrix
            matrix = (a*x+b*z, a*y+b*w, c*x+d*z, c*y+d*w, e*x+f*z+u, e*y+f*w+v)
            if not all(math.isfinite(value) and abs(value) <= 1e9 for value in matrix):
                raise Rejected("INVALID_GEOMETRY")
        elif operator == b"Do":
            obj = objects.get(operands[0])
            if obj is None:
                continue
            image = obj.get_object()
            if image.get("/Subtype") != "/Image":
                continue
            width = math.hypot(matrix[0], matrix[1]) * unit
            height = math.hypot(matrix[2], matrix[3]) * unit
            previous = sizes.get(id(image), (0, 0))
            sizes[id(image)] = (max(previous[0], width), max(previous[1], height))
    return sizes, blocked


def target_size(width, height, footprint, dpi):
    # Honor both physical axes for skewed or nonuniform placements.
    scale = min(1, max(footprint[0] * dpi / (72 * width), footprint[1] * dpi / (72 * height)))
    return max(1, math.ceil(width * scale)), max(1, math.ceil(height * scale))


def inspect_images(pages, progress):
    images = []
    footprints = {}
    blocked = set()
    seen = set()
    has_text = False
    annotated = 0
    for index, page in enumerate(pages):
        # Sample only lightweight content presence here. PDFKit verifies actual text after compression.
        if page.get("/Annots"):
            annotated += 1
        if index < 5 and not has_text:
            has_text = bool((page.extract_text() or "").strip())
        placements, excluded = page_image_sizes(page)
        blocked.update(excluded)
        for key, size in placements.items():
            old = footprints.get(key, (0, 0))
            footprints[key] = max(old[0], size[0]), max(old[1], size[1])
        resources = page.get("/Resources")
        objects = resources.get_object().get("/XObject") if resources else None
        if objects:
            for reference in objects.get_object().values():
                image = reference.get_object()
                if image.get("/Subtype") != "/Image":
                    continue
                key = id(image)
                if key in seen:
                    continue
                seen.add(key)
                if len(seen) > 20000:
                    raise Rejected("IMAGE_LIMIT")
                if set(image) - IMAGE_KEYS or image.get("/BitsPerComponent") != 8:
                    continue
                components, profile = image_components(image)
                width, height = int(image["/Width"]), int(image["/Height"])
                if components and width > 0 and height > 0 and width * height <= 40_000_000:
                    data = jpeg_data(image)
                    if (data and jpeg_size(data) == (width, height, components)) or flate_samples(image, width, height, components) is not None:
                        images.append((image, width, height, components))
        if index % 10 == 0:
            progress(0.05 + 0.20 * (index + 1) / len(pages))
    images = [(image, width, height, components, footprints[id(image)])
              for image, width, height, components in images
              if id(image) in footprints and id(image) not in blocked and min(footprints[id(image)]) > 0]
    return images, len(seen), annotated, has_text


def run_tool(args):
    try:
        result = subprocess.run(args, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                stderr=subprocess.DEVNULL, timeout=105, check=False)
    except subprocess.TimeoutExpired as error:
        raise Rejected("COMPRESSION_TIMEOUT") from error
    return result.returncode == 0


def rewrite(qpdf, source, output, recompress=True):
    # Quartz print PDFs can mark unused slots as in use at offset zero.
    # Permit only this diagnostic and still require a clean output check.
    with tempfile.TemporaryFile(dir=output.parent) as diagnostics:
        try:
            result = subprocess.run(
                [str(qpdf), "--object-streams=generate", "--stream-data=compress"]
                + (["--recompress-flate", "--compression-level=9"] if recompress else [])
                + [str(source), str(output)],
                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=diagnostics,
                timeout=105, check=False,
            )
        except subprocess.TimeoutExpired as error:
            raise Rejected("COMPRESSION_TIMEOUT") from error
        if result.returncode == 0:
            return
        if result.returncode == 3 and diagnostics.tell() <= 65536:
            diagnostics.seek(0)
            lines = diagnostics.read().splitlines()
            pattern = (rb"WARNING: " + re.escape(os.fsencode(source))
                       + rb" \(object [0-9]+ [0-9]+\): object has offset 0 - "
                         rb"a common error handled correctly by qpdf and most other applications")
            summary = b"qpdf: operation succeeded with warnings; resulting file may have some problems"
            if len(lines) > 1 and lines[-1] == summary and all(re.fullmatch(pattern, line) for line in lines[:-1]):
                return
        raise Rejected("QPDF_REWRITE_FAILED")


def downsample(images, settings, root, progress, recompress=False):
    dpi, quality = settings
    changed = 0
    original = root / "image.png"
    resized = root / "resized.jpg"
    for index, (image, width, height, components, footprint) in enumerate(images):
        target = target_size(width, height, footprint, dpi)
        jpeg = jpeg_data(image)
        if target == (width, height) and not recompress and jpeg is not None:
            continue
        _, profile = image_components(image)
        if jpeg is not None:
            original.write_bytes(jpeg)
        else:
            samples = flate_samples(image, width, height, components)
            if samples is None:
                continue
            original.write_bytes(png_bytes(samples, width, height, components, profile))
            del samples
        try:
            if not run_tool(["/usr/bin/sips", "-s", "format", "jpeg", "-s", "formatOptions", str(quality),
                             "--resampleHeightWidth", str(target[1]), str(target[0]), str(original), "--out", str(resized)]):
                continue
            data = fixed(root, "resized.jpg").read_bytes()
            if (len(data) < len(image._data) and jpeg_size(data) == (*target, components)
                    and (profile is None or same_profile_samples(profile, jpeg_profile(data)))):
                image._data = data
                image[NameObject("/Filter")] = NameObject("/DCTDecode")
                image.pop(NameObject("/DecodeParms"), None)
                image[NameObject("/Width")] = NumberObject(target[0])
                image[NameObject("/Height")] = NumberObject(target[1])
                changed += 1
        finally:
            original.unlink(missing_ok=True)
            resized.unlink(missing_ok=True)
        progress(0.25 + 0.55 * (index + 1) / len(images))
    return changed


def verify_content(original, optimized):
    if len(original.pages) != len(optimized.pages):
        raise Rejected("PAGE_COUNT")
    total = 0
    for before, after in zip(original.pages, optimized.pages):
        a, b = before.get_contents(), after.get_contents()
        source = a.get_data() if a is not None else b""
        target = b.get_data() if b is not None else b""
        total += len(source)
        if total > 128 * 1024 * 1024:
            raise Rejected("CONTENT_LIMIT")
        if source != target:
            raise Rejected("PAGE_CONTENT_CHANGED")


def main():
    try:
        os.setsid()
    except OSError:
        pass
    resource.setrlimit(resource.RLIMIT_CPU, (110, 110))
    resource.setrlimit(resource.RLIMIT_FSIZE, (MAX_FILE, MAX_FILE))
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    os.umask(0o077)
    request_id = ""

    def emit(status, **fields):
        frame = dict(protocolVersion=1, requestId=request_id, status=status,
                     warnings=[], error=None, result=None)
        frame.update(fields)
        print(json.dumps(frame), flush=True)

    try:
        frame = sys.stdin.buffer.readline(4097)
        if len(frame) > 4096:
            raise Rejected("INVALID_REQUEST")
        request = json.loads(frame)
        request_id = str(uuid.UUID(request["requestId"])).upper()
        if (set(request) != {"protocolVersion", "requestId", "command", "input", "options"}
                or type(request["protocolVersion"]) is not int or request["protocolVersion"] != 1
                or request["options"] != {}):
            raise Rejected("INVALID_REQUEST")
        command = request["command"]
        values = request["input"]
        if command == "pdf_compression_analyze" and values == {}:
            preset = None
        elif command == "pdf_compress" and isinstance(values, dict) and set(values) == {"preset"}:
            preset = values["preset"]
            if not isinstance(preset, str) or preset not in {"lossless", *PRESETS}:
                raise Rejected("INVALID_PRESET")
        elif command == "pdf_compress" and isinstance(values, dict) and set(values) == {"dpi", "quality"}:
            if not all(isinstance(value, str) and value.isascii() and value.isdigit() for value in values.values()):
                raise Rejected("INVALID_PRESET")
            dpi, quality = int(values["dpi"]), int(values["quality"])
            if not 96 <= dpi <= 300 or not 60 <= quality <= 90:
                raise Rejected("INVALID_PRESET")
            preset = "target"
        else:
            raise Rejected("INVALID_REQUEST")

        root, qpdf = map(Path, sys.argv[1:])
        info = root.lstat()
        if (root.parent != Path("/private/tmp") or root != root.resolve()
                or not root.name.startswith("SPCompress-") or info.st_uid != os.getuid()
                or not stat.S_ISDIR(info.st_mode) or stat.S_IMODE(info.st_mode) != 0o700):
            raise Rejected("INVALID_WORKSPACE")
        for name in ("output.pdf", "cleanup.pdf", "images.pdf", "image.jpg", "image.png", "resized.jpg"):
            path = root / name
            if path.exists() or path.is_symlink():
                raise Rejected("OUTPUT_EXISTS")
        source = fixed(root, "input.pdf")
        pdf = read(root, "input.pdf")
        if len(pdf.xref_objStm) + sum(map(len, pdf.xref.values())) > 100000:
            raise Rejected("PDF_INPUT_LIMIT")
        catalog = pdf.root_object
        metadata = catalog.get("/Metadata")
        metadata_bytes = metadata.get_object().get_data().lower() if metadata else b""
        archival = b"pdfaid" in metadata_bytes or b"aiim.org/pdfa/ns/id" in metadata_bytes
        if any(key in catalog for key in ("/AcroForm", "/Perms", "/DSS")) or archival:
            raise Rejected("PROTECTED_STRUCTURE")
        progress = lambda value: emit("progress", progress=value)
        # Cloning the complete document keeps links, metadata, streams and catalog
        # objects. Only qualified JPEG stream data and dimensions are replaced.
        writer = PdfWriter(clone_from=pdf) if preset in PRESETS or preset == "target" else None
        pages = writer.pages if writer is not None else pdf.pages
        images, image_count, annotated, has_text = inspect_images(pages, progress)
        result = {
            "inputBytes": source.stat().st_size, "pageCount": len(pages),
            "directImages": image_count, "annotatedPages": annotated, "sampleHasText": has_text,
            "estimates": {
                name: sum(round(len(image._data) * (1 - (0.4 if image.get("/Filter") == "/FlateDecode" else 1) * math.prod(target_size(width, height, footprint, dpi)) / (width * height)))
                          for image, width, height, _, footprint in images)
                for name, (dpi, _) in PRESETS.items()
            },
            "changedImages": 0, "outputBytes": None, "eligibleImages": len(images),
        }
        if preset is not None:
            if writer is not None:
                result["changedImages"] = downsample(images, (dpi, quality) if preset == "target" else PRESETS[preset], root, progress, recompress=preset == "target")
                source = root / "images.pdf"
                writer.write(source)
            output = root / "output.pdf"
            rewrite(qpdf, source, output)
            if output.stat().st_size >= result["inputBytes"]:
                alternative = root / "cleanup.pdf"
                try:
                    rewrite(qpdf, source, alternative, recompress=False)
                    if alternative.stat().st_size < output.stat().st_size:
                        alternative.replace(output)
                finally:
                    alternative.unlink(missing_ok=True)
            progress(0.9)
            result["outputBytes"] = fixed(root, "output.pdf").stat().st_size
            if not run_tool([str(qpdf), "--check", str(output)]):
                raise Rejected("QPDF_VALIDATION_FAILED")
            verify_content(pdf, read(root, "output.pdf"))
        emit("success", result={"compression": result})
    except Rejected as error:
        emit("error", error={"code": str(error), "message": "PDF compression could not be completed."})
    except Exception:
        emit("error", error={"code": "COMPRESSION_FAILED", "message": "The PDF could not be safely processed."})


if __name__ == "__main__":
    main()
