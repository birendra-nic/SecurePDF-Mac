"""Local-only checks shared by the candidate builder and installed copy audit."""
import hashlib
import json
from pathlib import Path
import re

MAGIC = {b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe", b"\xfe\xed\xfa\xcf",
         b"\xfe\xed\xfa\xce", b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca",
         b"\xca\xfe\xba\xbf", b"\xbf\xba\xfe\xca"}


def native(path):
    if path.is_symlink() or not path.is_file():
        return False
    with path.open("rb") as stream:
        header = stream.read(8)
    if header[:4] not in MAGIC:
        return False
    if header[:4] in (b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca", b"\xca\xfe\xba\xbf", b"\xbf\xba\xfe\xca"):
        endian = "big" if header[0] == 0xca else "little"
        return 1 <= int.from_bytes(header[4:8], endian) <= 32
    return True


def digest(path):
    checksum = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            checksum.update(chunk)
    return checksum.hexdigest()


def closure(contents, config):
    required = {'python', 'node', 'qpdf', 'tesseract', 'tessdata', 'artifexPython'}
    if not required.issubset(config) or config.get('bundledOffice') != 'true':
        raise ValueError('Incomplete offline runtime configuration')
    if set(config) - required - {'bundledOffice', 'pdfengineDOCX'}:
        raise ValueError('Unexpected development runtime key')
    paths = {key: config[key] for key in required}
    paths['office'] = 'Helpers/LibreOffice.app/Contents/MacOS/soffice'
    for lang in ('eng', 'hin'):
        paths[lang] = paths['tessdata'] + '/' + lang + '.traineddata'
    if 'pdfengineDOCX' in config:
        if config['pdfengineDOCX'] != 'bundled':
            raise ValueError('Invalid PDF engine mode')
        paths['docx'] = 'Resources/engine/pdfengine-docx.mjs'
        paths['pdfium'] = 'Resources/engine/pdfengine-pdfium.wasm'
    for name, relative in paths.items():
        path = Path(relative)
        file = (contents / path).resolve(strict=True)
        if path.is_absolute() or '..' in path.parts or not file.is_relative_to(contents.resolve()):
            raise ValueError('External runtime path for ' + name)
        if name == 'tessdata':
            if not file.is_dir():
                raise ValueError('Missing OCR data directory')
        elif not file.is_file() or not file.stat().st_size:
            raise ValueError('Invalid runtime file for ' + name)
        elif name in required | {'office'} and not file.stat().st_mode & 0o111:
            raise ValueError('Non-executable provider ' + name)
    for file in contents.rglob('*'):
        if file.is_symlink() and not file.resolve(strict=True).is_relative_to(contents.resolve()):
            raise ValueError('Symlink escapes app')
    return sorted(paths)


def verify_inventory(contents, manifest):
    files = {str(p.relative_to(contents)): p for p in contents.rglob('*') if native(p)}
    seen, invalid = set(), []
    for item in manifest.get('nativeCode', []):
        key = item['path']
        # Never resolve a manifest-controlled path. Compare against a fresh walk.
        if key in seen or key not in files or item.get('sha256') != digest(files[key]):
            invalid.append(key)
        seen.add(key)
    if not files or invalid or set(files) != seen:
        raise ValueError('Invalid native inventory: %d mismatched, %d unlisted' %
                         (len(invalid), len(set(files) - seen)))
    return len(files)


def prepare_notices(resources, packages):
    folder = resources / 'ThirdPartyNotices'
    base = resources / 'Runtimes/Base'
    models_file = base / 'OCR-MODELS.json'
    models = json.loads(models_file.read_text())
    for record in models:
        if record['language'] not in ('eng', 'hin'):
            raise ValueError('Unexpected OCR model')
        model = base / 'tessdata' / (record['language'] + '.traineddata')
        if digest(model) != record['sha256']:
            raise ValueError('OCR model checksum mismatch')
        record['source'] = Path(record['source']).name
    if sorted(r['language'] for r in models) != ['eng', 'hin']:
        raise ValueError('Missing or duplicate OCR models')
    models_file.write_text(json.dumps(models, indent=2) + '\n')
    rows = ['SecurePDF offline candidate | component index', '',
            'This local build is for evaluation. Publication is not approved.',
            'Individual components retain their own licenses. Paths are relative to Contents/Resources.',
            'LibreOffice includes its own fonts, notices and license in Contents/Helpers/LibreOffice.app.',
            'Artifex runtime Python distributions and declared license metadata follow.',
            'Review the shipped license texts for terms and corresponding source requirements.', '']
    for item in sorted(packages, key=lambda item: item['name'].lower()):
        info = item.get('license') or 'No license declared in package metadata'
        rows.append('%s %s — %s' % (item['name'], item['version'], info.splitlines()[0][:220]))
    rows.extend(['', 'Included notices and license files'])
    entries = {}
    for file in sorted(resources.rglob('*')):
        if file.is_file() and not file.is_symlink() and re.search(r'license|licence|notice|copyright|copying', file.name, re.I):
            if file.suffix in ('.py', '.pyc', '.so'):
                continue
            entries[file.relative_to(resources).as_posix()] = digest(file)
    rows.extend(entries)
    (folder / 'COMPONENTS.txt').write_text('\n'.join(rows) + '\n')
    (folder / 'notice-hashes.json').write_text(json.dumps(entries, indent=2) + '\n')


def check_python_isolation(executable):
    """Probe the actual startup path, including sitecustomize and .pth effects."""
    import subprocess
    probe = subprocess.run([str(executable), '-I', '-B', '-c',
                            'import json,sys;print(json.dumps(sys.path))'],
                           check=True, capture_output=True, text=True, timeout=30,
                           env={'PATH': '/usr/bin:/bin', 'LANG': 'en_US.UTF-8'})
    paths = json.loads(probe.stdout)
    prefix = executable.resolve().parent.parent
    if not paths or not all(Path(path).is_absolute() and Path(path).resolve().is_relative_to(prefix) for path in paths):
        raise ValueError('Python can import from outside its packaged runtime')
    return len(paths)
