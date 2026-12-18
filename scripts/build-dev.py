#!/usr/bin/env python3
"""Build a development .app. Intentionally not a redistributable runtime bundle."""
import json
import os
import tempfile
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
from build_files import atomic_copy2, publish_development_app
from app_icon import install_icon

root = Path(__file__).resolve().parents[1]
scratch = Path(os.environ.get('SECUREPDF_SWIFT_SCRATCH', '/private/tmp/securepdf-macos-build'))
build = ['swift', 'build', '--package-path', str(root/'native/macos'), '--scratch-path', str(scratch)]
if '--release' in sys.argv:
    if '--verification-name' not in sys.argv:
        raise SystemExit('Use --verification-name to keep the release input separate from the editor.')
    build += ['-c', 'release', '-Xswiftc', '-debug-prefix-map', '-Xswiftc', f'{root}=.',
              '-Xswiftc', '-file-prefix-map', '-Xswiftc', f'{root}=.']
subprocess.run(build + ['--disable-sandbox', '-j', '5'], check=True)
binary_dir = subprocess.check_output(build + ['--show-bin-path'], text=True).strip()
verification_name = None
if '--verification-name' in sys.argv:
    index = sys.argv.index('--verification-name')
    verification_name = sys.argv[index + 1] if index + 1 < len(sys.argv) else ''
    if not re.fullmatch(r'[A-Za-z0-9-]{1,40}', verification_name):
        raise SystemExit('Verification name must contain 1-40 ASCII letters, digits or hyphens.')
page_verification = '--page-verification' in sys.argv
page_smoke = '--page-management-smoke' in sys.argv or page_verification
thumbnail_smoke = '--thumbnail-smoke' in sys.argv
smoke = '--smoke' in sys.argv or thumbnail_smoke or page_smoke or verification_name is not None
app_name = f'SecurePDF-Verification-{verification_name}.app' if verification_name else 'SecurePDF-Page-Verification.app' if page_verification else 'SecurePDF-Page-Smoke.app' if page_smoke else 'SecurePDF-Thumbnail-Smoke.app' if thumbnail_smoke else ('SecurePDF-Task01-Smoke.app' if smoke else 'SecurePDF.app')
destination = root/'build'/app_name
destination.parent.mkdir(exist_ok=True)
with tempfile.TemporaryDirectory(prefix='.securepdf-dev-', dir=destination.parent) as folder:
    app = Path(folder)/app_name/'Contents'
    (app/'MacOS').mkdir(parents=True, exist_ok=True)
    (app/'Resources').mkdir(exist_ok=True)
    atomic_copy2(Path(binary_dir)/'SecurePDF', app/'MacOS/SecurePDF')
    shutil.copytree(root/'engine', app/'Resources/engine', dirs_exist_ok=True, copy_function=atomic_copy2, ignore=shutil.ignore_patterns('__pycache__', 'tests'))
    runtime = root/'build/runtime-bundled'
    if runtime.exists() and (runtime/'MANIFEST.json').exists():
        bundled = app/'Resources/Runtimes/Base'
        shutil.copytree(runtime, bundled, dirs_exist_ok=True, copy_function=atomic_copy2,
                        ignore=shutil.ignore_patterns("sitecustomize.py", "usercustomize.py", "__pycache__", "*.pyc"))
        python_binary = next((bundled/'python/bin').glob('python*'))
        config = {'python': str(python_binary.relative_to(app)), 'node': 'Resources/Runtimes/Base/node','qpdf':'Resources/Runtimes/Base/qpdf', 'tesseract':'Resources/Runtimes/Base/tesseract', 'tessdata':'Resources/Runtimes/Base/tessdata'}
    else:
        config = {'python': sys.executable, 'node': shutil.which('node'),'qpdf':shutil.which('qpdf')}
    pdfengine_source = os.environ.get("SECUREPDF_PDFENGINE_SOURCE")
    if pdfengine_source:
        source = Path(pdfengine_source).resolve(strict=True)
        bundlers = sorted((source/'node_modules/.pnpm').glob('esbuild@*/node_modules/esbuild/bin/esbuild'))
        if not bundlers:
            raise SystemExit("Install the local pdfengine build dependencies before packaging its DOCX provider.")
        entry = (root/'engine/pdfengine_docx_entry.mjs').read_text().replace(
            '"@pdfengine/engine"', json.dumps(str(source/'packages/engine/src/index.ts')))
        with tempfile.TemporaryDirectory(prefix="securepdf-pdfengine-") as stage:
            bundle = Path(stage)/'pdfengine-docx.mjs'
            subprocess.run([str(bundlers[-1]), '--bundle', '--platform=node', '--format=esm',
                            '--sourcefile=pdfengine-docx-entry.mjs', f'--outfile={bundle}',
                            "--banner:js=import { createRequire } from 'node:module'; const require = createRequire(import.meta.url);"],
                           input=entry, text=True, check=True)
            atomic_copy2(bundle, app/'Resources/engine/pdfengine-docx.mjs')
        atomic_copy2(source/'packages/extract/wasm/pdfium.wasm', app/'Resources/engine/pdfengine-pdfium.wasm')
        config['pdfengineDOCX'] = 'bundled'
    trial_python = os.environ.get("SECUREPDF_PDF2DOCX_PYTHON")
    if trial_python:
        # Keep the venv launcher path. Resolving its symlink would bypass pyvenv.cfg.
        trial_python = os.path.abspath(trial_python)
        subprocess.run([trial_python, '-I', '-c', 'from pdf2docx import Converter'], check=True)
        config['pdf2docxTrialPython'] = trial_python
    (app/'Resources/DevelopmentRuntime.json').write_text(json.dumps(config))
    pptx_type = {
        'UTTypeIdentifier': 'org.openxmlformats.presentationml.presentation',
        'UTTypeDescription': 'PowerPoint Presentation',
        'UTTypeConformsTo': ['public.data'],
        'UTTypeTagSpecification': {
            'public.filename-extension': ['pptx'],
            'public.mime-type': ['application/vnd.openxmlformats-officedocument.presentationml.presentation'],
        },
    }
    with (app/'Info.plist').open('wb') as target:
        plistlib.dump({'CFBundleExecutable': 'SecurePDF', 'CFBundleIdentifier': (f'in.securepdf.desktop.verification-{verification_name.lower()}' if verification_name else 'in.securepdf.desktop.page-verification' if page_verification else 'in.securepdf.desktop.page-smoke' if page_smoke else 'in.securepdf.desktop.thumbnail-smoke' if thumbnail_smoke else ('in.securepdf.desktop.task01-smoke' if smoke else 'in.securepdf.desktop.preview')), 'CFBundleName': 'SecurePDF', 'CFBundlePackageType': 'APPL', 'CFBundleShortVersionString': '0.1.0', 'CFBundleVersion': '1', 'LSMinimumSystemVersion': '13.0', 'NSHighResolutionCapable': True, 'SecurePDFValidationTools': smoke, 'UTImportedTypeDeclarations': [pptx_type], 'CFBundleDocumentTypes': [{'CFBundleTypeName': 'PDF document', 'CFBundleTypeRole': 'Editor', 'LSItemContentTypes': ['com.adobe.pdf'], 'LSHandlerRank': 'Alternate'}]}, target)
    install_icon(app)
    previous = publish_development_app(app.parent, destination)
    if previous:
        print('Previous bundle retained at', previous)
print(destination)
