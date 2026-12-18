import importlib.util
from pathlib import Path
import tempfile
import unittest
import struct

spec = importlib.util.spec_from_file_location('release_audit', Path(__file__).parents[1] / 'release-audit.py')
audit = importlib.util.module_from_spec(spec)
spec.loader.exec_module(audit)


class ReleaseAuditTests(unittest.TestCase):
    def test_section_parity_ignores_signature_tail_but_detects_code_change(self):
        header = struct.pack('<IIIIIIII', 0xFEEDFACF, 0x0100000C, 0, 2, 1, 152, 0, 0)
        segment = bytearray(152)
        struct.pack_into('<II', segment, 0, 0x19, 152)
        struct.pack_into('<I', segment, 64, 1)
        segment[72:88] = b'__text'.ljust(16, b'\0')
        segment[88:104] = b'__TEXT'.ljust(16, b'\0')
        struct.pack_into('<QI', segment, 112, 4, 184)
        with tempfile.TemporaryDirectory() as folder:
            original, signed = Path(folder) / 'a', Path(folder) / 'b'
            original.write_bytes(header + segment + b'CODE' + b'old signature')
            signed.write_bytes(header + segment + b'CODE' + b'new signature')
            self.assertEqual(audit.executable_sections(original), audit.executable_sections(signed))
            signed.write_bytes(header + segment + b'FAIL')
            self.assertNotEqual(audit.executable_sections(original), audit.executable_sections(signed))
            signed.write_bytes(b'not macho')
            with self.assertRaises(ValueError):
                audit.executable_sections(signed)

    def test_runtime_rejects_external_traversal_missing_and_symlink_escape(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            contents = root / 'Contents'
            contents.mkdir()
            (contents / 'python').write_bytes(b'runtime')
            (contents / 'alias').symlink_to(root)
            self.assertEqual(audit.runtime_check(contents, 'python'), 'BUNDLED')
            self.assertEqual(audit.runtime_check(contents, '/usr/bin/python3'), 'EXTERNAL')
            self.assertEqual(audit.runtime_check(contents, '../escape'), 'ESCAPES_BUNDLE')
            self.assertEqual(audit.runtime_check(contents, 'alias/file'), 'ESCAPES_BUNDLE')
            self.assertEqual(audit.runtime_check(contents, 'absent'), 'MISSING')
            self.assertEqual(audit.runtime_check(contents, 'true'), 'FLAG')

    def test_worker_drift_catches_modified_and_missing_files(self):
        with tempfile.TemporaryDirectory() as folder:
            source, bundle = Path(folder) / 'source', Path(folder) / 'bundle'
            source.mkdir(); bundle.mkdir()
            for name, data in [('same.py', b'same'), ('changed.py', b'new'), ('missing.py', b'needed')]:
                (source / name).write_bytes(data)
            (bundle / 'same.py').write_bytes(b'same')
            (bundle / 'changed.py').write_bytes(b'old')
            (source / 'tests').mkdir()
            (source / 'tests' / 'qa.py').write_bytes(b'not shipped')
            self.assertEqual(audit.engine_drift(source, bundle), {'changed': ['changed.py'], 'missing': ['missing.py']})
