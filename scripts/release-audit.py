#!/usr/bin/env python3
"""Read-only release evidence. A successful invocation is not release approval."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import struct
from distribution import closure, verify_inventory

ROOT = Path(__file__).resolve().parents[1]


def digest(path):
    checksum = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            checksum.update(chunk)
    return checksum.hexdigest()


def executable_sections(path):
    """Compare thin 64-bit Mach-O sections independently of signature blobs.

    Re-signing changes __LINKEDIT and load-command signature sizes. Compare
    named section bytes (including constants/data), never the signed-file hash.
    Unknown/truncated formats fail rather than produce a false parity result.
    """
    data = path.read_bytes()
    if data[:4] != b'\xcf\xfa\xed\xfe' or len(data) < 32:
        raise ValueError('Expected thin little-endian 64-bit Mach-O')
    count, length = struct.unpack_from('<II', data, 16)
    if count > 4096 or 32 + length > len(data):
        raise ValueError('Invalid Mach-O load commands')
    cursor, result = 32, []
    for _ in range(count):
        command, size = struct.unpack_from('<II', data, cursor)
        if size < 8 or cursor + size > 32 + length:
            raise ValueError('Invalid Mach-O command size')
        if command == 0x19:
            if size < 72:
                raise ValueError('Truncated segment')
            sections = struct.unpack_from('<I', data, cursor + 64)[0]
            if 72 + sections * 80 > size:
                raise ValueError('Truncated sections')
            for index in range(sections):
                section = cursor + 72 + index * 80
                name = data[section:section + 16].rstrip(b'\0').decode('ascii')
                segment = data[section + 16:section + 32].rstrip(b'\0').decode('ascii')
                byte_count, offset = struct.unpack_from('<QI', data, section + 40)
                flags = struct.unpack_from('<I', data, section + 64)[0]
                zero_fill = flags & 255 in (1, 12, 18)
                if not zero_fill and offset + byte_count > len(data):
                    raise ValueError('Section exceeds file')
                checksum = None if zero_fill else hashlib.sha256(data[offset:offset + byte_count]).hexdigest()
                result.append([segment, name, byte_count, flags, checksum])
        cursor += size
    if not result:
        raise ValueError('No Mach-O sections')
    return result


def runtime_check(contents, value):
    if not isinstance(value, str):
        return 'INVALID'
    if value in ('true', 'bundled'):
        return 'FLAG'
    path = Path(value)
    if path.is_absolute():
        return 'EXTERNAL'
    resolved = (contents / path).resolve()
    if not resolved.is_relative_to(contents.resolve()):
        return 'ESCAPES_BUNDLE'
    return 'BUNDLED' if resolved.exists() else 'MISSING'


def engine_drift(source, packaged):
    changed, missing = [], []
    for path in sorted(source.rglob('*')):
        relative = path.relative_to(source)
        if not path.is_file() or any(part in ('tests', '__pycache__') for part in relative.parts):
            continue
        candidate = packaged / relative
        if not candidate.is_file():
            missing.append(str(relative))
        elif digest(path) != digest(candidate):
            changed.append(str(relative))
    return {'changed': changed, 'missing': missing}


def probe(arguments):
    try:
        result = subprocess.run(arguments, capture_output=True, text=True, timeout=120)
        return {'exitCode': result.returncode, 'output': (result.stdout + result.stderr).strip()[-3000:]}
    except (OSError, subprocess.TimeoutExpired) as error:
        return {'exitCode': None, 'output': type(error).__name__}


def audit(app, reference=None):
    contents = app / 'Contents'
    resources = contents / 'Resources'
    config = json.loads((resources / 'DevelopmentRuntime.json').read_text())
    runtimes = {key: runtime_check(contents, value) for key, value in config.items()}
    drift = engine_drift(ROOT / 'engine', resources / 'engine')
    binary = contents / 'MacOS/SecurePDF'
    signing = probe(['/usr/bin/codesign', '-d', '--verbose=4', str(app)])
    verification = probe(['/usr/bin/codesign', '--verify', '--deep', '--strict', str(app)])
    gates = []
    def gate(name, status, detail):
        gates.append({'name': name, 'status': status, 'detail': detail})
    try:
        checked = closure(contents, config)
        gate('runtimeClosure', 'PASS', {'paths': runtimes, 'providers': checked})
    except (ValueError, TypeError, OSError, RuntimeError) as error:
        gate('runtimeClosure', 'FAIL', {'paths': runtimes, 'reason': type(error).__name__})
    gate('workerSourceParity', 'FAIL' if drift['changed'] or drift['missing'] else 'PASS', drift)
    if reference:
        try:
            same = executable_sections(binary) == executable_sections(reference / 'Contents/MacOS/SecurePDF')
            gate('currentExecutableSectionParity', 'PASS' if same else 'FAIL',
                 'Named Mach-O section sizes/flags/SHA-256; excludes signatures, symbol tables and load commands. Signature integrity is checked separately.')
        except ValueError as error:
            gate('currentExecutableSectionParity', 'FAIL', str(error))
    gate('signatureIntegrity', 'PASS' if verification['exitCode'] == 0 else 'FAIL', verification)
    developer_id = 'Authority=Developer ID Application:' in signing['output']
    hardened = any('flags=' in line and 'runtime' in line for line in signing['output'].splitlines())
    gate('mainHardenedRuntime', 'PASS' if hardened else 'FAIL', 'Host executable runtime flag')
    gate('developerIDHardenedRuntime', 'PASS' if developer_id and hardened else 'BLOCKED', signing)
    gate('notarizationTicket', 'PASS' if (ticket := probe(['/usr/bin/xcrun', 'stapler', 'validate', str(app)]))['exitCode'] == 0 else 'FAIL', ticket)
    gate('gatekeeper', 'PASS' if (assessment := probe(['/usr/sbin/spctl', '--assess', '--type', 'execute', '--verbose=2', str(app)]))['exitCode'] == 0 else 'FAIL', assessment)
    license_files = [name for name in ('LICENSE', 'LICENSE.txt', 'COPYING') if (ROOT / name).is_file()]
    gate('sourceLicenseDeclaration', 'PASS' if license_files else 'BLOCKED', license_files or 'No root license declaration; open-source intent alone is not a source-release artifact')
    gate('correspondingSourceAndNoticesReview', 'NOT RUN', 'Requires exact release source set and component review; presence of files alone is not acceptance')
    manifest = app.with_suffix('.manifest.json')
    if manifest.is_file():
        try:
            data = json.loads(manifest.read_text())
            count = verify_inventory(contents, data)
            gate('detachedNativeManifest', 'PASS', {'components': count})
        except (ValueError, KeyError, TypeError, OSError) as error:
            gate('detachedNativeManifest', 'FAIL', type(error).__name__)
    else:
        gate('detachedNativeManifest', 'NOT RUN', 'No detached post-signing native-code manifest')
    for name in ('cleanSecondMac', 'intelRuntime', 'installedGUINetworkDenial', 'hostilePDFSecurityReview'):
        gate(name, 'NOT RUN', 'Requires separate qualification; this audit does not infer it')
    return {'app': str(app), 'executableSHA256': digest(binary), 'architecture': probe(['/usr/bin/lipo', '-archs', str(binary)]),
            'gates': gates, 'publicReleaseApproved': False,
            'note': 'No files in the app were modified. PASS applies only to the named check, not product certification.'}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--app', type=Path, required=True)
    parser.add_argument('--reference-app', type=Path)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--strict', action='store_true', help='Exit 1 when any release gate is not PASS')
    args = parser.parse_args()
    report = audit(args.app.resolve(strict=True), args.reference_app)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(report, indent=2) + '\n')
    for item in report['gates']:
        print(item['status'], item['name'])
    if args.strict and any(g['status'] != 'PASS' for g in report['gates']):
        raise SystemExit(1)


if __name__ == '__main__':
    main()
