#!/usr/bin/env python3
"""Assemble a local source preview from an explicit allowlist. No git mutation or upload."""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import tempfile
import zipfile
from publication_safety import private_content

ROOT = Path(__file__).resolve().parents[1]
TOOLS = ('app_icon', 'build-dev', 'build_files', 'candidate_dmg', 'distribution',
         'package-offline', 'prepare-source-review', 'prepare-github', 'publication_safety',
         'release-audit', 'runtime-poc')
FILES = ('LICENSE', 'NOTICE.md', 'THIRD_PARTY_NOTICES.md', 'CONTRIBUTING.md', 'SECURITY.md',
         '.gitignore', 'LICENSES/README.md', 'LICENSES/AGPL-3.0.txt', 'native/macos/Package.swift',
         'native/macos/Branding/SecurePDF.icns', 'native/macos/Branding/SecurePDF-Icon-Master.png')
TREES = {'native/macos/Sources': {'.swift'}, 'engine': {'.py', '.mjs', '.json', '.typed'},
         'scripts/tests': {'.py'}, '.github': {'.yml', '.md'}, 'docs/open-source': {'.md', '.json', '.txt'},
         'LICENSES': {'.txt', '.md'}}


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def inputs(root):
    for name in FILES:
        yield root / name, name
    for name in TOOLS:
        yield root / 'scripts' / (name + '.py'), 'scripts/' + name + '.py'
    yield root / 'publication/README.md', 'README.md'
    for path in sorted((root / 'publication/Tests').rglob('*')):
        if path.is_file():
            yield path, 'native/macos/Tests/SecurePDFTests/' + path.relative_to(root / 'publication/Tests').as_posix()
    for directory, suffixes in TREES.items():
        for path in sorted((root / directory).rglob('*')):
            if path.is_symlink():
                raise ValueError('Symlink requires review: ' + path.relative_to(root).as_posix())
            relative = path.relative_to(root / directory)
            if '__pycache__' in relative.parts or (directory == 'engine' and 'tests' in relative.parts):
                continue
            if directory == 'docs/open-source' and path.name == 'archive-verification.json':
                continue  # Post-export evidence must not recursively describe a previous ZIP.
            if path.is_file() and (path.suffix in suffixes or path.name == 'LICENSE'):
                name = path.relative_to(root).as_posix()
                if name not in FILES:
                    yield path, name


def stage(root, destination):
    archive_target = destination.parent / (destination.name + '.zip')
    if archive_target.exists() or archive_target.is_symlink():
        raise ValueError('Archive already exists')
    if destination.exists() or destination.is_symlink():
        raise ValueError('Choose a new output folder')
    destination.parent.mkdir(parents=True, exist_ok=True)
    records, seen = [], set()
    with tempfile.TemporaryDirectory(prefix='.source-preview-', dir=destination.parent) as temp:
        working = Path(temp) / 'source'
        working.mkdir()
        for original, name in inputs(root):
            if original.is_symlink() or not original.resolve().is_relative_to(root.resolve()):
                raise ValueError('Indirect source input')
            if name in seen or name.startswith('/') or '..' in Path(name).parts:
                raise ValueError('Duplicate or escaping path')
            seen.add(name)
            data = original.read_bytes()
            flags = private_content(data)
            if flags:
                raise ValueError('Review ' + name + ' (' + ', '.join(flags) + ')')
            output = working / name
            output.parent.mkdir(parents=True, exist_ok=True)
            output.write_bytes(data)
            records.append(dict(path=name, sha256=sha(output), bytes=len(data)))
        report = dict(format=1, files=records, published=False,
                      scope='Source preview. No private PDFs, historical docs, test outputs or binaries.',
                      limitations=['Full development tests and fixtures excluded',
                                   'External pdfengine source and bundled runtimes require separate source review'])
        (working / 'SOURCE_MANIFEST.json').write_text(json.dumps(report, indent=2) + '\n')
        archive = Path(temp) / 'SecurePDF-source-preview.zip'
        with zipfile.ZipFile(archive, 'x', compression=zipfile.ZIP_DEFLATED) as z:
            for file in sorted(working.rglob('*')):
                if file.is_file():
                    entry = zipfile.ZipInfo('SecurePDF/' + file.relative_to(working).as_posix(), (2026, 1, 1, 0, 0, 0))
                    entry.compress_type = zipfile.ZIP_DEFLATED
                    entry.external_attr = 0o100644 << 16
                    z.writestr(entry, file.read_bytes())
        with zipfile.ZipFile(archive) as z:
            if z.testzip() is not None:
                raise ValueError('Damaged archive')
        working.rename(destination)
        # Exclusive creation also guards a destination created during the scan.
        with archive.open('rb') as source, archive_target.open('xb') as target:
            shutil.copyfileobj(source, target)
    print('PASS',len(records),'source files. Archive SHA256',sha(destination.parent / (destination.name + '.zip')))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    if args.output.parent.joinpath(args.output.name + '.zip').exists():
        raise SystemExit('Archive already exists')
    stage(ROOT, args.output)
