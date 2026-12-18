#!/usr/bin/env python3
"""Local, allowlisted source review kit. Never fetch, upload or approve licenses."""
import argparse
import json
from pathlib import Path
import re
import zipfile
from distribution import digest

ROOT = Path(__file__).resolve().parents[1]
TOOLS = ('app_icon', 'build-dev', 'build_files', 'candidate_dmg', 'distribution',
         'package-offline', 'prepare-source-review', 'release-audit', 'runtime-poc', 'publication_safety')
from publication_safety import private_content



def sources():
    yield ROOT / 'native/macos/Package.swift'
    for name in ('SecurePDF.icns', 'SecurePDF-Icon-Master.png'):
        yield ROOT / 'native/macos/Branding' / name
    for name in TOOLS:
        yield ROOT / 'scripts' / (name + '.py')
    for directory, extensions in [('native/macos/Sources', {'.swift'}), ('engine', {'.py', '.mjs', '.typed'})]:
        for item in sorted((ROOT / directory).rglob('*')):
            if item.is_symlink():
                raise ValueError('Source symlink requires review')
            if not item.is_file() or {'tests', '__pycache__'}.intersection(item.parts):
                continue
            if item.suffix in extensions or item.name in ('LICENSE', 'PYPDF_MANIFEST.json'):
                yield item
            elif item.name != '.DS_Store':
                raise ValueError('Unexpected source input requires review: ' + item.name)


def prepare(app, image, output):
    manifest = app.with_suffix('.manifest.json')
    report = {'scope': 'Private review of first-party build inputs and vendored engine. Not a complete corresponding-source offer.',
              'publicationApproved': False, 'dmgSHA256': digest(image), 'manifestSHA256': digest(manifest),
              'hostSHA256': digest(app/'Contents/MacOS/SecurePDF'), 'files': {},
              'outstanding': ['Owner license declaration and authorization', 'External pdfengine source, WASM and JS provenance',
                              'Matching Python, native wheels and linked library sources and notices',
                              'LibreOffice, model data, font and other third-party redistribution review']}
    for file in sources():
        key = str(file.relative_to(ROOT))
        if file.is_symlink() or file.resolve() != file or private_content(file.read_bytes()):
            raise ValueError('Private or indirect input requires review: ' + key)
        if key.startswith('engine/') and digest(file) != digest(app/'Contents/Resources'/key):
            raise ValueError('Packaged engine mismatch: ' + key)
        report['files'][key] = digest(file)
    with zipfile.ZipFile(output, 'x', compression=zipfile.ZIP_DEFLATED) as archive:
        for key in report['files']:
            archive.write(ROOT / key, 'SecurePDF/' + key)
        archive.writestr('REVIEW.json', json.dumps(report, indent=2))
    with zipfile.ZipFile(output) as archive:
        if archive.testzip() is not None:
            raise ValueError('Archive verification failed')
    print('PASS', len(report['files']), 'review inputs. No publication. Archive SHA-256', digest(output))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ('app', 'dmg', 'output'):
        parser.add_argument('--'+key, type=Path, required=True)
    args = parser.parse_args()
    prepare(args.app, args.dmg, args.output)
