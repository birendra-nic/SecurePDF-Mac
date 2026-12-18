#!/usr/bin/env python3
"""Local-only relocatable runtime proof, not a licensed/signed release build.

Copies only this worker's loaded stdlib extensions; no download or pip install.
Writes a dependency manifest and rejects non-system dylib dependencies.
"""
import gzip
import dataclasses
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import resource
import shutil
import subprocess
import sys
import sysconfig
import uuid
from build_files import atomic_copy2

ROOT = Path(__file__).resolve().parents[1]
target = ROOT/'build/runtime-bundled'
if target.exists() and '--resume' not in sys.argv:
    raise SystemExit('Refusing to overwrite runtime-poc; inspect or choose a fresh build directory.')
prefix = target/'python'
(prefix/'bin').mkdir(parents=True, exist_ok=True)
(prefix/'lib').mkdir(exist_ok=True)
version = f'{sys.version_info.major}.{sys.version_info.minor}'
stdlib = prefix/'lib'/f'python{version}'
shutil.copytree(sysconfig.get_path('stdlib'), stdlib, dirs_exist_ok=True, copy_function=atomic_copy2, ignore=shutil.ignore_patterns('site-packages', '__pycache__', 'test', 'tests', 'lib-dynload', 'idlelib', 'tkinter', 'ensurepip', 'turtledemo'))
dynload = stdlib/'lib-dynload'; dynload.mkdir(exist_ok=True)
# Import worker's exact dependency set before enumerating loaded extensions.
for name in ('worker','office_worker','pdf_worker','security_worker','ocr_worker'):
    spec = importlib.util.spec_from_file_location('securepdf_'+name, ROOT/('engine/'+name+'.py'))
    module = importlib.util.module_from_spec(spec); sys.modules[spec.name] = module; spec.loader.exec_module(module)
extensions = sorted({Path(m.__file__) for m in sys.modules.values() if getattr(m, '__file__', '').endswith('.so')})
for path in extensions: atomic_copy2(path, dynload/path.name)
python = prefix/'bin'/f'python{version}'
framework_executable = Path(sys.base_prefix)/'Resources/Python.app/Contents/MacOS/Python'
atomic_copy2(framework_executable if framework_executable.exists() else Path(sys.executable).resolve(), python)
dependencies = subprocess.check_output(['otool', '-L', str(python)], text=True).splitlines()[1:]
original = next(line.strip().split(' (')[0] for line in dependencies if 'Python.framework' in line)
library = prefix/'lib'/f'libpython{version}.dylib'
atomic_copy2(Path(original).resolve(), library)
subprocess.run(['install_name_tool', '-change', original, f'@executable_path/../lib/{library.name}', str(python)], check=True)
subprocess.run(['install_name_tool', '-id', f'@rpath/{library.name}', str(library)], check=True)
atomic_copy2(shutil.which('node'), target/'node')
# Native security provider; copy its actual dylib closure and notices.
qpdf_origin=Path(shutil.which('qpdf')).resolve()
atomic_copy2(qpdf_origin,target/'qpdf')
qpdf_lib=qpdf_origin.parent.parent/'lib/libqpdf.30.dylib'
atomic_copy2(qpdf_lib,prefix/'lib/libqpdf.30.dylib')
subprocess.run(['install_name_tool','-id','@rpath/libqpdf.30.dylib',str(prefix/'lib/libqpdf.30.dylib')],check=True)
subprocess.run(['install_name_tool','-change','@rpath/libqpdf.30.dylib','@executable_path/python/lib/libqpdf.30.dylib',str(target/'qpdf')],check=True)
for name in ['LICENSE.txt','NOTICE.md']:atomic_copy2(qpdf_origin.parent.parent/name,target/('QPDF-'+name))
atomic_copy2(Path('/opt/homebrew/opt/jpeg-turbo/LICENSE.md'),target/'JPEG-TURBO-LICENSE.md')
atomic_copy2(Path('/opt/homebrew/opt/jpeg-turbo/share/doc/libjpeg-turbo/README.ijg'),target/'JPEG-TURBO-README.ijg')
# Task16 uses local, repository-supplied language data with native Tesseract.
tesseract_origin = Path(shutil.which('tesseract')).resolve()
atomic_copy2(tesseract_origin, target/'tesseract')
data = target/'tessdata'
data.mkdir(exist_ok=True)
web_models = ROOT.parent/'SecurePDF/assets/vendor/tessdata/4.0.0'
models = []
for language in ['eng', 'hin']:
    archive = web_models/(language+'.traineddata.gz')
    payload = gzip.decompress(archive.read_bytes())
    if not 1000 < len(payload) < 32*1024*1024:
        raise SystemExit('Unexpected OCR model size')
    (data/(language+'.traineddata')).write_bytes(payload)
    models.append({'language':language,'source':str(archive),'sha256':hashlib.sha256(payload).hexdigest(),'bytes':len(payload)})
for name in ['pdf.ttf', 'osd.traineddata']:
    atomic_copy2(Path('/opt/homebrew/share/tessdata')/name, data/name)
atomic_copy2(tesseract_origin.parent.parent/'LICENSE', target/'TESSERACT-LICENSE')
(target/'OCR-MODELS.json').write_text(json.dumps(models,indent=2)+'\n')
queue = [*dynload.iterdir(), library, python, target/'node',target/'qpdf',target/'tesseract',prefix/'lib/libqpdf.30.dylib']
seen = set()
while queue:
    binary = queue.pop(0)
    if binary in seen: continue
    seen.add(binary)
    refs = subprocess.check_output(['otool', '-L', str(binary)], text=True).splitlines()[1:]
    for line in refs:
        if not line.startswith('\t'): continue
        ref = line.strip().split(' (')[0]
        if ref.startswith('/opt/homebrew/'):
            local = prefix/'lib'/Path(ref).name
            if not local.exists():
                atomic_copy2(Path(ref).resolve(), local)
                subprocess.run(['install_name_tool', '-id', '@rpath/'+local.name, str(local)], check=True)
            queue.append(local)
            relative = os.path.relpath(local, binary.parent)
            subprocess.run(['install_name_tool', '-change', ref, '@loader_path/'+relative, str(binary)], check=True)
# Resolve rpath/loader references recursively too. A Mach-O inventory must
# prove every bundled reference exists, rather than merely accepting @rpath.
pending = list(seen)
while pending:
    binary = pending.pop(0)
    refs = subprocess.check_output(['otool', '-L', str(binary)], text=True).splitlines()[1:]
    for line in refs:
        if not line.startswith('\t'):
            continue
        ref = line.strip().split(' (')[0]
        if ref.startswith('@rpath/'):
            local = prefix/'lib'/Path(ref).name
            if not local.exists():
                origin = Path('/opt/homebrew/lib')/local.name
                if not origin.is_file():
                    raise SystemExit('Unresolved OCR/runtime dependency: '+ref)
                atomic_copy2(origin.resolve(), local)
                subprocess.run(['install_name_tool','-id','@rpath/'+local.name,str(local)],check=True)
            relative = os.path.relpath(local,binary.parent)
            subprocess.run(['install_name_tool','-change',ref,'@loader_path/'+relative,str(binary)],check=True)
        elif ref.startswith('@loader_path/'):
            local = (binary.parent/ref[len('@loader_path/'):]).resolve()
            if not local.is_file():
                raise SystemExit('Missing bundled dependency: '+ref)
        elif ref.startswith('/opt/homebrew/'):
            local = prefix/'lib'/Path(ref).name
            if not local.exists():
                atomic_copy2(Path(ref).resolve(),local)
                subprocess.run(['install_name_tool','-id','@rpath/'+local.name,str(local)],check=True)
            relative=os.path.relpath(local,binary.parent)
            subprocess.run(['install_name_tool','-change',ref,'@loader_path/'+relative,str(binary)],check=True)
        else:
            continue
        if local not in seen:
            seen.add(local)
            pending.append(local)
# Decimal's transitive native dependency carries a separate notice.
if (prefix/'lib/libmpdec.4.dylib').exists():
    notice = Path('/opt/homebrew/opt/mpdecimal/COPYRIGHT.txt')
    if not notice.is_file():
        raise SystemExit('Missing mpdecimal redistribution notice; inspect the installed runtime.')
    atomic_copy2(notice, target/'MPDECIMAL-COPYRIGHT.txt')
manifest = []
for binary in sorted(seen):
    lines = subprocess.check_output(['otool', '-L', str(binary)], text=True).splitlines()[1:]
    refs = [line.strip().split(' (')[0] for line in lines if line.startswith('\t')]
    if any(not ref.startswith(('/usr/lib/', '/System/', '@')) for ref in refs):
        raise SystemExit(f'Unclosed native dependency in {binary.name}: {refs}')
    subprocess.run(['codesign', '--force', '--sign', '-', str(binary)], check=True, capture_output=True)
    manifest.append({'path': str(binary.relative_to(target)), 'sha256': hashlib.sha256(binary.read_bytes()).hexdigest(), 'dependencies': refs, 'architecture': subprocess.check_output(['lipo', '-archs', str(binary)], text=True).strip()})
# CPython license is in the standard library LICENSE.txt; do not invent grants
# for Node or project code. This build remains a private packaging experiment.
probe = subprocess.check_output([str(python), '-I', '-S', '-c', 'import sys,resource,subprocess,uuid,json,dataclasses,zipfile,plistlib,xml.etree.ElementTree; print(sys.prefix); print(sys.path)'], text=True)
assert str(prefix) in probe and '/opt/homebrew' not in probe, probe
with __import__('tempfile').TemporaryDirectory(prefix='SecurePDF-runtime-') as root:
    request = dict(protocolVersion=1, requestId=str(uuid.uuid4()), command='health', input={}, options={})
    result = subprocess.run([str(python), '-I', '-S', str(ROOT/'engine/worker.py'), root, str(target/'node')], input=json.dumps(request)+'\n', capture_output=True, text=True, check=True)
    assert json.loads(result.stdout)['status']=='success', result.stdout
(target/'MANIFEST.json').write_text(json.dumps(manifest, indent=2)+'\n')
print('PASS relocated isolated CPython health, closed dylib inventory; '+str(target))
