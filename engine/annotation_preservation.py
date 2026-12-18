"""Restore foreign page annotations from immutable sources, never flatten them.

The native stage supplies working page content and owned annotations. Admission
requires an ordered one-to-one semantic match of foreign annotations. References
between annotations are remapped locally; fields and cross-page replies fail
closed in this adapter. Decoded appearance/resource graphs are bounded/verified.
"""
import hashlib
import math
from pypdf import PdfWriter
from pypdf.generic import (ArrayObject, DictionaryObject, NameObject, IndirectObject,
                           StreamObject, ByteStringObject, TextStringObject)

OWNED = '/SecurePDFDrawingV1'
RELATIONS = ('/Popup', '/Parent', '/IRT')


def retain_pdf_version(writer, readers, reject):
    """Cloning a reader does not upgrade PdfWriter's default PDF 1.3 header.

    Keep the highest header/catalog version of every contributing document.
    Otherwise readers can ignore valid transparency/appearance resources even
    though their dictionaries and stream bytes survived cloning unchanged.
    """
    versions = tuple(f'%PDF-1.{minor}' for minor in range(8)) + ('%PDF-2.0',)
    headers = [writer.pdf_header]
    for reader in readers:
        headers.append(reader.pdf_header)
        catalog_version = reader.trailer['/Root'].get('/Version')
        if catalog_version is not None:
            headers.append('%PDF-' + str(catalog_version).removeprefix('/'))
    if any(header not in versions for header in headers):
        raise reject('PDF_VERSION_UNSUPPORTED')
    writer.pdf_header = max(headers, key=versions.index)


def resolved(value):
    return value.get_object() if hasattr(value, 'get_object') else value


def entries(page, reject):
    values = resolved(page.get('/Annots', []))
    if not isinstance(values, list) or len(values) > 1000:
        raise reject('ANNOTATION_LIMIT')
    result = [resolved(v) for v in values]
    if not all(isinstance(v, dict) for v in result):
        raise reject('ANNOTATION_STRUCTURE')
    return result


def foreign(value):
    return OWNED not in value and value.get('/Subtype') not in ('/Popup', '/Widget')


def same_target(a, b, reject):
    if a.get('/Subtype') != b.get('/Subtype') or a.get('/Contents') != b.get('/Contents'):
        return False
    try:
        x, y = a['/Rect'], b['/Rect']
        if len(x) != 4 or len(y) != 4 or not all(math.isfinite(float(v)) for v in [*x, *y]):
            return False
        def near(rect):
            return all(abs(float(v)-float(w)) <= 0.00011 for v,w in zip(rect,y))
        if near(x):
            return True
        # PDFKit normalizes sticky-note icons to a 24pt square anchored at
        # their top-left corner, even when it preserves Contents/Name. This
        # is an SDK serialization change, not an edit: restore source Rect.
        return a.get('/Subtype') == '/Text' and near([x[0], float(x[3])-24, float(x[0])+24, x[3]])
    except (KeyError, TypeError, ValueError):
        raise reject('ANNOTATION_STRUCTURE')


def graph(value, reject, seen=None, budget=None, depth=0):
    """Object-number-independent representation, including decoded AP bytes."""
    seen = {} if seen is None else seen
    budget = [0, 0] if budget is None else budget
    budget[0] += 1
    if depth > 64 or budget[0] > 50000:
        raise reject('ANNOTATION_LIMIT')
    if isinstance(value, IndirectObject):
        identity = (id(value.pdf), value.idnum, value.generation)
        if identity in seen:
            return ['ref', seen[identity]]
        seen[identity] = len(seen)
        value = value.get_object()
    if isinstance(value, dict):
        if value.get('/Type') in ('/Page', '/Pages', '/Catalog'):
            raise reject('ANNOTATION_RESOURCE_PAGE')
        data = None
        excluded = set()
        if isinstance(value, StreamObject):
            data = value.get_data()
            budget[1] += len(data)
            if len(data) > 16 * 1024 * 1024 or budget[1] > 32 * 1024 * 1024:
                raise reject('ANNOTATION_LIMIT')
            excluded = {'/Length', '/Filter', '/DecodeParms'}
        result = [[str(k), graph(v, reject, seen, budget, depth + 1)] for k, v in sorted(value.items()) if k not in excluded]
        return [result, hashlib.sha256(data).hexdigest()] if data is not None else result
    if isinstance(value, (list, tuple)):
        return [graph(v, reject, seen, budget, depth + 1) for v in value]
    if isinstance(value, TextStringObject):
        return ['text', str(value)]
    if isinstance(value, (bytes, ByteStringObject)):
        return ['bytes', bytes(value).hex()]
    if value is None or isinstance(value, (str, int, float, bool)):
        return value
    return str(value)


def signature(annotation, reject):
    # Page and annotation-relation ownership is verified separately.
    return graph(DictionaryObject({k: v for k, v in annotation.items() if k not in ('/P', *RELATIONS)}), reject)


def local_popups(values, page, reject):
    """Normalize a verified SDK detached parent copy to its unique page owner."""
    roots = [v for v in values if foreign(v)]
    for owner in roots:
        if '/Popup' not in owner:
            continue
        popup = resolved(owner['/Popup'])
        if not isinstance(popup, dict) or popup.get('/Subtype') != '/Popup' or '/Parent' not in popup:
            raise reject('ANNOTATION_RELATION_UNSUPPORTED')
        parent = resolved(popup['/Parent'])
        for node in [popup, parent]:
            if '/P' in node and node.raw_get('/P') != page.indirect_reference:
                raise reject('ANNOTATION_RELATION_UNSUPPORTED')
        if parent is not owner:
            # PDFKit can serialize an otherwise identical detached parent copy.
            # Never infer ownership from Contents/bounds alone.
            matches = [v for v in roots if signature(v, reject) == signature(parent, reject)]
            if len(matches) != 1 or matches[0] is not owner:
                raise reject('ANNOTATION_RELATION_UNSUPPORTED')
            popup[NameObject('/Parent')] = owner.indirect_reference
        if not any(popup is v for v in values):
            values.append(popup)
    return values


def annotation_graph(roots, values, reject):
    """Compare complete local relation topology and every popup's properties."""
    nodes = list(roots)
    for value in nodes:
        # Some SDKs serialize Popup -> Parent without Parent -> Popup.
        for popup in values:
            if popup.get('/Subtype') == '/Popup' and '/Parent' in popup and resolved(popup['/Parent']) is value and not any(popup is n for n in nodes):
                nodes.append(popup)
        for key in RELATIONS:
            if key in value:
                other = resolved(value[key])
                if not any(other is v for v in values):
                    raise reject('ANNOTATION_RELATION_UNSUPPORTED')
                if not any(other is v for v in nodes):
                    nodes.append(other)
    return [[signature(v, reject), [[key, next(i for i, n in enumerate(nodes) if n is resolved(v[key]))]
             for key in RELATIONS if key in v]] for v in nodes]


def restore(sources, native, mapping, root, read, reject, progress):
    writer = PdfWriter(clone_from=native)
    retain_pdf_version(writer, [native, *sources], reject)
    verified = []
    count = 0
    for position, item in enumerate(mapping):
        source = sources[item['source']].pages[item['index']]
        before = local_popups(entries(source, reject), source, reject)
        view = entries(native.pages[position], reject)
        originals = [v for v in before if foreign(v)]
        staged = [v for v in view if foreign(v)]
        if len(originals) != len(staged) or any(not same_target(a, b, reject) for a, b in zip(originals, staged)):
            raise reject('ANNOTATION_TARGET_CHANGED')
        if not originals:
            if any(v.get('/Subtype') == '/Popup' and ('/Parent' not in v or OWNED not in resolved(v['/Parent'])) for v in before):
                raise reject('ANNOTATION_RELATION_UNSUPPORTED')
            continue
        # Restore the complete local popup/reply graph, not references into a
        # different source PDF/page. Widgets remain the native/export policy.
        selected = {id(v): v for v in originals}
        pending = list(originals)
        while pending:
            current = pending.pop()
            for popup in before:
                if popup.get('/Subtype') == '/Popup' and '/Parent' in popup and resolved(popup['/Parent']) is current and id(popup) not in selected:
                    selected[id(popup)] = popup
                    pending.append(popup)
            for key in RELATIONS:
                if key not in current:
                    continue
                other = resolved(current[key])
                if not any(other is v for v in before) or other.get('/Subtype') == '/Widget' or OWNED in other:
                    raise reject('ANNOTATION_RELATION_UNSUPPORTED')
                if id(other) not in selected:
                    selected[id(other)] = other
                    pending.append(other)
        if any(v.get('/Subtype') == '/Popup' and id(v) not in selected and ('/Parent' not in v or OWNED not in resolved(v['/Parent'])) for v in before):
            raise reject('ANNOTATION_RELATION_UNSUPPORTED')
        expected_graph = annotation_graph(originals, before, reject)
        clones = {}
        for value in selected.values():
            signature(value, reject)  # Validate graph before pypdf recursion.
            copied = DictionaryObject({key: val.clone(writer) for key, val in value.items() if key not in ('/P', *RELATIONS)})
            copied[NameObject('/P')] = writer.pages[position].indirect_reference
            clones[id(value)] = writer._add_object(copied)
        for value in selected.values():
            for key in RELATIONS:
                if key in value:
                    clones[id(value)].get_object()[NameObject(key)] = clones[id(resolved(value[key]))]
        # Native Popup companions of restored Text notes are regenerated SDK
        # additions. Original popup relationships above are authoritative.
        output = ArrayObject()
        foreign_index = 0
        target_entries = entries(writer.pages[position], reject)
        for value in target_entries:
            if foreign(value):
                output.append(clones[id(originals[foreign_index])]);foreign_index += 1
            elif value.get('/Subtype') != '/Popup':
                if OWNED in value:
                    value[NameObject('/P')] = writer.pages[position].indirect_reference
                output.append(value.indirect_reference or writer._add_object(value))
        # A native owned note may reference a Popup absent from Annots or
        # missing its reverse Parent edge. Preserve it using the owned payload,
        # without borrowing a source foreign appearance.
        for owner in target_entries:
            if OWNED not in owner or '/Popup' not in owner:
                continue
            popup = resolved(owner['/Popup'])
            if popup.get('/Subtype') != '/Popup':
                raise reject('ANNOTATION_RELATION_UNSUPPORTED')
            if '/Parent' in popup and resolved(popup['/Parent']).get(OWNED) != owner[OWNED]:
                raise reject('ANNOTATION_RELATION_UNSUPPORTED')
            owners = [v for v in target_entries if OWNED in v and '/Popup' in v and resolved(v['/Popup']) is popup]
            if len(owners) != 1:
                raise reject('ANNOTATION_RELATION_UNSUPPORTED')
            popup[NameObject('/Parent')] = owner.indirect_reference
            popup[NameObject('/P')] = writer.pages[position].indirect_reference
            ref = popup.indirect_reference or writer._add_object(popup)
            if ref not in output:
                output.append(ref)
        for value in before:
            if value.get('/Subtype') == '/Popup' and id(value) in clones:
                output.append(clones[id(value)])
        writer.pages[position][NameObject('/Annots')] = output
        verified.append((position, expected_graph))
        count += len(originals)
        progress((position + 1) / len(mapping) * 0.7)
    # Remove superseded AP/resources from the output object table as well.
    writer.compress_identical_objects(remove_duplicates=False, remove_unreferenced=True)
    path = root / 'output.pdf'
    import os
    fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, 'wb') as stream:
        writer.write(stream)
    output = read(root, 'output.pdf')
    for position, expected in verified:
        actual = [v for v in entries(output.pages[position], reject) if foreign(v)]
        if annotation_graph(actual, entries(output.pages[position], reject), reject) != expected:
            raise reject('ANNOTATION_VERIFY_GRAPH')
        # Every output annotation's /P must refer to its own output page; local
        # graph targets must remain reachable within this page's Annots array.
        values = entries(output.pages[position], reject)
        for value in values:
            if '/P' in value and resolved(value['/P']) is not output.pages[position]:
                # Reader page wrappers may differ; compare indirect ownership.
                if value.raw_get('/P') != output.pages[position].indirect_reference:
                    raise reject('ANNOTATION_VERIFY_PAGE')
            for key in RELATIONS:
                if key in value and not any(resolved(value[key]) is v for v in values):
                    raise reject('ANNOTATION_VERIFY_RELATION')
    for i, page in enumerate(output.pages):
        a, b = page.get_contents(), native.pages[i].get_contents()
        if (a.get_data() if a else b'') != (b.get_data() if b else b''):
            raise reject('PDF_CONTENT_CHANGED')
    return {'pageCount': len(output.pages), 'annotationsPreserved': count}
