#!/usr/bin/env python3
"""Build or rehearse installing a local SecurePDF DMG. Never installs into /Applications."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile
from distribution import closure, digest, verify_inventory

GUIDE = """SecurePDF • Apple Silicon • Local evaluation

1. Drag SecurePDF onto Applications. Wait until the copy finishes.
2. Eject the disk image. Open SecurePDF from Applications.
3. Keep your original PDF. Save Copy writes edits to a separate file.

This evaluation build is locally signed. It is not notarized by Apple.
If macOS blocks it, stop and obtain an approved release. Do not disable Gatekeeper.
All PDF processing is local. No additional Office or Python installation is required.

SecurePDF को Applications पर खींचें। कॉपी पूरी होने पर DMG eject करें।
Applications में SecurePDF खोलें। बदलाव अलग फ़ाइल में रखने के लिए Save Copy चुनें।
यह स्थानीय परीक्षण की प्रति है। Apple notarization अभी बाकी है।
macOS रोकता है तो उसकी सुरक्षा सेटिंग बंद न करें।
"""


def run(*args):
    subprocess.run([str(arg) for arg in args], check=True, timeout=900)


def verify_app(app, manifest):
    run('/usr/bin/codesign', '--verify', '--deep', '--strict', app)
    contents = app / 'Contents'
    closure(contents, json.loads((contents / 'Resources/DevelopmentRuntime.json').read_text()))
    return verify_inventory(contents, manifest)


def create(app, destination, identity='-'):
    if destination.suffix.lower() != '.dmg' or destination.exists() or destination.is_symlink():
        raise ValueError('Choose a new .dmg path')
    manifest_path = app.with_suffix('.manifest.json')
    manifest = json.loads(manifest_path.read_text())
    verify_app(app, manifest)
    if manifest.get('signingIdentity') != identity:
        raise ValueError('DMG and app signing identities must match')
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='.securepdf-image-', dir=destination.parent) as temp:
        folder = Path(temp)
        root = folder / 'image'
        root.mkdir()
        run('/usr/bin/ditto', '--rsrc', '--extattr', app, root / 'SecurePDF.app')
        (root / 'Applications').symlink_to('/Applications')
        (root / 'Install SecurePDF.txt').write_text(GUIDE, encoding='utf-8')
        image = folder / 'SecurePDF.dmg'
        run('/usr/bin/hdiutil', 'create', '-srcfolder', root, '-volname', 'SecurePDF — Apple Silicon',
            '-format', 'UDZO', image)
        args = ['/usr/bin/codesign', '--sign', identity, '--identifier', 'in.securepdf.desktop.candidate.dmg']
        if identity != '-':
            args.append('--timestamp')
        run(*args, image)
        run('/usr/bin/codesign', '--verify', '--strict', image)
        run('/usr/bin/hdiutil', 'verify', image)
        os.link(image, destination)  # no overwrite, even on a racing destination
    print('DMG SHA256', digest(destination), flush=True)


def rehearse(image, manifest_path, target):
    if target.exists() or target.is_symlink():
        raise ValueError('Use an unused installation folder')
    manifest = json.loads(manifest_path.read_text())
    run('/usr/bin/codesign', '--verify', '--strict', image)
    run('/usr/bin/hdiutil', 'verify', image)
    with tempfile.TemporaryDirectory(prefix='SecurePDF-Mount-') as parent:
        mount = Path(parent) / 'disk'
        mount.mkdir()
        run('/usr/bin/hdiutil', 'attach', '-readonly', '-nobrowse', '-mountpoint', mount, image)
        try:
            if os.readlink(mount / 'Applications') != '/Applications' or not (mount / 'Install SecurePDF.txt').is_file():
                raise ValueError('Installation link or instructions missing')
            verify_app(mount / 'SecurePDF.app', manifest)
            target.mkdir(parents=True, mode=0o700)
            run('/usr/bin/ditto', '--rsrc', '--extattr', mount / 'SecurePDF.app', target / 'SecurePDF.app')
        finally:
            run('/usr/bin/hdiutil', 'detach', mount)
    count = verify_app(target / 'SecurePDF.app', manifest)
    print('PASS detached install, application signature, runtime paths and native hashes:', count)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--app', type=Path, required=True)
    parser.add_argument('--dmg', type=Path, required=True)
    parser.add_argument('--test-install', type=Path)
    args = parser.parse_args()
    if args.test_install is None:
        create(args.app, args.dmg)
    else:
        rehearse(args.dmg, args.app.with_suffix('.manifest.json'), args.test_install)
