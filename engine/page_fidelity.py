"""Rebuild edited copies from authorized source pages without repainting them."""
import hashlib
import os

from pypdf import PdfWriter
from pypdf.generic import (ArrayObject, DictionaryObject, IndirectObject, NameObject,
                            StreamObject, NumberObject, TextStringObject)
from annotation_preservation import OWNED, entries, resolved, retain_pdf_version

PAINT = ('/Contents', '/Resources', '/Group')


def fingerprint(page, reject):
    """Object-number independent comparison. Never decode image/font streams."""
    digest = hashlib.sha256()
    seen = set()
    nodes = 0

    def visit(obj, depth=0):
        nonlocal nodes
        nodes += 1
        if depth > 64 or nodes > 100_000:
            raise reject('PDF_RESOURCE_LIMIT')
        if isinstance(obj, IndirectObject):
            key = (obj.idnum, obj.generation)
            if key in seen:
                raise reject('PDF_RESOURCE_CYCLE')
            seen.add(key)
            visit(obj.get_object(), depth + 1)
            seen.remove(key)
        elif isinstance(obj, dict):
            if obj.get('/Type') in ('/Page', '/Pages', '/Catalog'):
                raise reject('PDF_RESOURCE_PAGE')
            digest.update(b'{')
            for name, value in sorted(obj.items()):
                if name == '/Length' and isinstance(obj, StreamObject):
                    continue
                visit(name, depth + 1)
                visit(value, depth + 1)
            if isinstance(obj, StreamObject):
                digest.update(b'stream' + hashlib.sha256(obj._data).digest())
            digest.update(b'}')
        elif isinstance(obj, list):
            digest.update(b'[')
            for value in obj:
                visit(value, depth + 1)
            digest.update(b']')
        else:
            # pypdf normalizes string encoding on write.
            value = str(obj) if isinstance(obj, TextStringObject) else obj
            digest.update((type(value).__name__ + ':' + repr(value) + ';').encode('utf-8'))

    visit({key: page.get(key) for key in PAINT})
    return digest.digest()


def apply_drawings(target, view, writer, reject):
    # Existing widgets must stay attached to their original AcroForm tree.
    # Copy only command-backed annotations, never a native /P page graph.
    kept = ArrayObject()
    for ref in resolved(target.get('/Annots', [])):
        item = resolved(ref)
        if OWNED in item or (item.get('/Subtype') == '/Popup' and
                             OWNED in resolved(item.get('/Parent', {}))):
            continue
        kept.append(ref)
    for item in entries(view, reject):
        if OWNED not in item:
            continue
        if '/IRT' in item or '/Parent' in item:
            raise reject('ANNOTATION_RELATION_UNSUPPORTED')
        def copy_local(value):
            clone = DictionaryObject({k: v.clone(writer) for k, v in value.items()
                                      if k not in ('/P', '/Parent', '/Popup')})
            clone[NameObject('/P')] = target.indirect_reference
            ref = writer._add_object(clone)
            kept.append(ref)
            return clone, ref
        clone, ref = copy_local(item)
        if '/Popup' in item:
            popup = item['/Popup']
            if popup.get('/Subtype') != '/Popup':
                raise reject('ANNOTATION_RELATION_UNSUPPORTED')
            child, child_ref = copy_local(popup)
            child[NameObject('/Parent')] = ref
            clone[NameObject('/Popup')] = child_ref
    if kept:
        target[NameObject('/Annots')] = kept
    else:
        target.pop('/Annots', None)


def preserve_pages(sources, native, mapping, changed, primary, root, read, reject, progress):
    same = primary and len(sources) == 1 and len(sources[0].pages) == len(mapping) and all(
        item['index'] == i for i, item in enumerate(mapping))
    # On structural edits keep the admitted, remapped catalog. Never clone
    # an entire source into a subset export or reintroduce omitted pages.
    writer = PdfWriter(clone_from=sources[0] if same else native)
    retain_pdf_version(writer, [native, *sources], reject)
    expected = []
    for i, item in enumerate(mapping):
        original = sources[item['source']].pages[item['index']]
        target, view = writer.pages[i], native.pages[i]
        expected.append(fingerprint(original, reject))
        if same:
            target[NameObject('/Rotate')] = NumberObject(view.rotation)
            if i in changed:
                apply_drawings(target, view, writer, reject)
        else:
            for key in PAINT:
                if key in original:
                    target[NameObject(key)] = original.raw_get(key).clone(writer)
                else:
                    target.pop(key, None)
        progress(0.65 * (i + 1) / len(mapping))
    writer.compress_identical_objects(remove_duplicates=False, remove_unreferenced=True)
    fd = os.open(root / 'output.pdf', os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, 'wb') as stream:
        writer.write(stream)
    check = read(root, 'output.pdf')
    if len(check.pages) != len(mapping):
        raise reject('PDF_PAGE_COUNT_CHANGED')
    for i, page in enumerate(check.pages):
        if page.rotation != native.pages[i].rotation or fingerprint(page, reject) != expected[i]:
            raise reject('PDF_PAINT_CHANGED')
        if same:
            def widgets(p):
                return [fingerprint({'/Resources': {k: a.get(k) for k in
                        ('/AP', '/AS', '/DA', '/Rect', '/T', '/V')}}, reject)
                        for a in entries(p, reject) if a.get('/Subtype') == '/Widget']
            if widgets(page) != widgets(sources[0].pages[i]):
                raise reject('PDF_WIDGET_CHANGED')
        progress(0.65 + 0.35 * (i + 1) / len(mapping))
    return {'pageCount':len(check.pages)}
