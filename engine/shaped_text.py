"""Import native CoreText glyphs as real text; retain the surrounding stream."""
import math
import re
from copy import copy
from pypdf.generic import ByteStringObject, DictionaryObject, FloatObject, NameObject, TextStringObject
from existing_text import require, raw_string


def font_data(font):
    from positioned_text import Font
    # Generated simple fonts may contain an encoded space-only subset without
    # ToUnicode. Its MacRoman mapping is still explicitly defined by the PDF.
    return Font(font)


def glyphs(fragment, parse_ops, size):
    page = fragment.pages[0]
    resources = page['/Resources']['/Font']
    fonts = {str(name): font_data(value) for name, value in resources.items()}
    require(0 < len(fonts) <= 8 and not page.get('/Annots'), 'TEXT_EDIT_SHAPING')
    result, tm, current, fs, spacing, in_text = [], None, None, 0., 0., False
    allowed = {b'q', b'Q', b'cs', b'sc', b'g', b'rg', b'k', b'BT', b'ET', b'Tc', b'Tm', b'Tf', b'Tj', b'TJ', b'BDC', b'EMC'}
    for args, op in parse_ops(page, fragment, [0]):
        require(op in allowed, 'TEXT_EDIT_SHAPING')
        if op == b'BT': in_text, tm = True, [1., 0., 0., 1., 0., 0.]
        elif op == b'ET': in_text = False
        elif op == b'Tc': spacing = float(args[0])
        elif op == b'Tf': current, fs = str(args[0]), float(args[1])
        elif op == b'Tm':
            tm = list(map(float, args))
            require(abs(tm[0] - size) < .001 and tm[1] == tm[2] == 0 and abs(tm[3] - size) < .001, 'TEXT_EDIT_SHAPING')
        elif op in (b'Tj', b'TJ'):
            require(in_text and current in fonts and fs == 1, 'TEXT_EDIT_SHAPING')
            font = fonts[current]
            for value in args[0] if op == b'TJ' else [args[0]]:
                if isinstance(value, (ByteStringObject, TextStringObject)):
                    for code in raw_string(value):
                        require(code in font.widths, 'TEXT_EDIT_SHAPING')
                        result.append({'font': current, 'code': code, 'x': tm[4] - 10, 'y': tm[5] - 30,
                                       'width': font.widths[code] * size / 1000})
                        tm[4] += (font.widths[code] / 1000 + spacing) * size
                else: tm[4] -= float(value) / 1000 * size
    require(result and len(result) <= 4096, 'TEXT_EDIT_SHAPING')
    return result, resources


def prepare(reader, request, fragment, parse_ops):
    from positioned_text import inspect, scan
    target, block, _, operations = inspect(reader, request, parse_ops)
    require(request['target'] == target, 'TEXT_EDIT_STALE')
    plan, text = request['shaped'], request['replacement']
    require(isinstance(plan, dict) and set(plan) == {'version','fontName','advance','left','right','bottom','top','words'}
            and type(plan['version']) is int and plan['version'] == 1 and isinstance(text, str) and 0 < len(text) <= 512
            and text != target['text'] and not any(ord(c) < 32 for c in text), 'TEXT_EDIT_SHAPING')
    require(isinstance(plan['fontName'], str) and len(plan['fontName']) <= 128, 'TEXT_EDIT_SHAPING')
    for key in ('advance', 'left', 'right', 'bottom', 'top'):
        require(type(plan[key]) in (float,int) and math.isfinite(plan[key]) and abs(plan[key]) < 10000, 'TEXT_EDIT_SHAPING')
    require(plan['advance'] > 0 and plan['bottom'] < plan['top'], 'TEXT_EDIT_SHAPING')
    words = plan['words']
    require(isinstance(words,list) and 0 < len(words) <= 512, 'TEXT_EDIT_SHAPING')
    previous = 0.
    for word in words:
        require(isinstance(word,dict) and set(word) == {'text','x','width'} and isinstance(word['text'],str)
                and word['text'] and len(word['text']) <= 512, 'TEXT_EDIT_SHAPING')
        x, width = word['x'], word['width']
        require(type(x) in (float,int) and type(width) in (float,int) and math.isfinite(x + width)
                and abs(x - previous) <= .02 and width > 0, 'TEXT_EDIT_SHAPING')
        previous = x + width
    require(''.join(w['text'] for w in words) == text and abs(previous - plan['advance']) < .02, 'TEXT_EDIT_SHAPING')
    output, resources = glyphs(fragment, parse_ops, target['size'])
    for name, ref in resources.items():
        f = ref.get_object()
        base = re.sub(r'^[A-Z]{6}\+', '', str(f['/BaseFont']).lstrip('/'))
        require(base == plan['fontName'], 'TEXT_EDIT_SHAPING')
    require(min(g['x'] for g in output) >= -2 and max(g['x'] + g['width'] for g in output) <= plan['advance'] + 2,
            'TEXT_EDIT_SHAPING')
    from text_edit_space import centered_bounds, clear_width, measure
    page = reader.pages[target['page']]
    vertical = (target['baseline'] + plan['bottom'], target['baseline'] + plan['top'])
    crop = page.cropbox
    left = float(crop.left)
    origin = target['x']
    if target.get('runBounds'):
        from mixed_text_runs import require_fit
        require(not request.get('centerInClearSpace'), 'TEXT_EDIT_OVERFLOW')
        right = origin + target['availableWidth']
        require_fit(target, origin + plan['left'], vertical[0],
                    origin + max(plan['advance'], plan['right']), vertical[1])
    else:
        blocks, fonts, _, _ = scan(reader, target['page'], parse_ops)
        selected = next(b for b in blocks if b['start'] == block['start'])
        if request.get('centerInClearSpace'):
            require('centeredBounds' in target, 'TEXT_EDIT_OVERFLOW')
            checked = centered_bounds(page, selected, blocks, fonts, operations, vertical)
            require(checked is not None, 'TEXT_EDIT_OVERFLOW')
            left = max(left, target['centeredBounds'][0], checked[0])
            right = min(float(crop.right), target['centeredBounds'][1], checked[1])
            origin = (left + right - plan['advance']) / 2
        else:
            available = clear_width(page, selected, blocks, fonts, operations, vertical)
            if target.get('scaled'):
                # Verify the new font's vertical extent against the original clip.
                measure(page, selected, blocks, fonts, operations, vertical)
            right = min(float(crop.right), origin + available)
    require(origin + plan['left'] >= left and origin >= left
            and vertical[0] >= float(crop.bottom) and vertical[1] <= float(crop.top)
            and origin + max(plan['advance'], plan['right']) <= right + .01, 'TEXT_EDIT_OVERFLOW')
    return target, block, operations, output, resources, words, origin


def apply(writer, target, block, operations, glyph_list, resources, words, plan, origin):
    from positioned_text import positioned_mark
    page = writer.pages[target['page']]
    page_resources = copy(page['/Resources'])
    fonts = copy(page_resources.get('/Font', DictionaryObject()).get_object())
    names = {}
    for index, (name, value) in enumerate(resources.items()):
        i = index
        while NameObject('/SPHindi' + str(i)) in fonts: i += 1
        alias = NameObject('/SPHindi' + str(i)); names[str(name)] = alias
        resource = value.get_object().clone(writer)
        resource[NameObject('/SecurePDFFamily')] = TextStringObject(plan['fontName'])
        fonts[alias] = writer._add_object(resource)
    page_resources[NameObject('/Font')] = fonts
    page[NameObject('/Resources')] = page_resources
    changed = list(operations)
    for index in range(block['start'] + 1, block['end']):
        args, op = changed[index]
        if op in (b'Tj', b'TJ'): changed[index] = ([ByteStringObject(b'')], b'Tj')
        elif op == b'BDC':
            props = copy(args[1].get_object())
            props.pop(NameObject('/SecurePDFRunBounds'), None)
            for key in ('/ActualText', '/SecurePDFWord'):
                if key in props: props[NameObject(key)] = TextStringObject('')
            changed[index] = ([args[0], props], op)
    fresh = [positioned_mark(''.join(w['text'] for w in words), target)]
    scale = block['cm'][0]
    if block.get('scaled'):
        fresh.insert(0, ([FloatObject(0)], b'Tc'))
    used = set()
    for word_index, word in enumerate(words):
        fresh.append(([NameObject('/Span'), DictionaryObject({NameObject('/SecurePDFWord'): TextStringObject(word['text'])})], b'BDC'))
        for i, glyph in enumerate(glyph_list):
            if i in used: continue
            center = glyph['x'] + glyph['width'] / 2
            if word['x'] - .02 <= center <= word['x'] + word['width'] + .02 or word_index == len(words) - 1:
                used.add(i)
                x = (origin - block['cm'][4] + glyph['x']) / scale
                y = (target['baseline'] - block['cm'][5] + glyph['y']) / scale
                fresh.extend([([names[glyph['font']], FloatObject(target['size'] / scale)], b'Tf'),
                              ([FloatObject(v) for v in (1,0,0,1,x,y)], b'Tm'),
                              ([ByteStringObject(bytes([glyph['code']]))], b'Tj')])
        fresh.append(([], b'EMC'))
    require(len(used) == len(glyph_list), 'TEXT_EDIT_SHAPING')
    fresh.append(([], b'EMC'))
    fresh.append(([NameObject(block['finalFont']), FloatObject(block['finalFontSize'])], b'Tf'))
    if block.get('scaled'):
        fresh.append(([FloatObject(block['finalSpacing'])], b'Tc'))
    if 'resume' in block:
        from mixed_text_runs import splice
        return splice(operations, block, fresh)
    changed[block['end']:block['end']] = fresh
    return changed
