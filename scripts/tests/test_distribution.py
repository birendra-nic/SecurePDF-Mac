import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from distribution import closure, digest, verify_inventory, prepare_notices
from candidate_dmg import create, rehearse


class DistributionTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.c = self.root / 'Contents'
        self.c.mkdir()

    def test_inventory_rejects_mutation_and_unlisted_binaries(self):
        path = self.c / 'test'
        path.write_bytes(bytes.fromhex('cffaedfe00000000'))
        manifest = {'nativeCode': [{'path': 'test', 'sha256': digest(path)}]}
        self.assertEqual(verify_inventory(self.c, manifest), 1)
        other = self.c / 'extra'
        other.write_bytes(path.read_bytes())
        with self.assertRaises(ValueError):
            verify_inventory(self.c, manifest)
        other.unlink()
        path.write_bytes(path.read_bytes() + b'changed')
        with self.assertRaises(ValueError):
            verify_inventory(self.c, manifest)

    def test_no_manifest_traversal_or_duplicates(self):
        path = self.c / 'test'
        path.write_bytes(bytes.fromhex('cffaedfe00000000'))
        row = {'path': 'test', 'sha256': digest(path)}
        for rows in [[row, row], [dict(row, path='../test')], []]:
            with self.assertRaises(ValueError):
                verify_inventory(self.c, {'nativeCode': rows})

    def test_runtime_validation(self):
        paths = {n: n for n in ('python', 'node', 'qpdf', 'tesseract', 'artifexPython', 'tessdata')}
        paths['bundledOffice'] = 'true'
        for n in ('python', 'node', 'qpdf', 'tesseract', 'artifexPython',
                  'Helpers/LibreOffice.app/Contents/MacOS/soffice', 'tessdata/eng.traineddata',
                  'tessdata/hin.traineddata'):
            f = self.c / n
            f.parent.mkdir(parents=True, exist_ok=True)
            f.write_bytes(b'test')
            f.chmod(0o755)
        self.assertIn('office', closure(self.c, paths))
        for bad in [{}, dict(paths, python='/bin/sh'), dict(paths, pdf2docxTrialPython='trial'),
                    dict(paths, bundledOffice='false')]:
            with self.assertRaises((ValueError, OSError)):
                closure(self.c, bad)
        (self.c / 'python').unlink()
        (self.c / 'python').symlink_to('/bin/sh')
        with self.assertRaises(ValueError):
            closure(self.c, paths)

    def test_model_integrity_and_source_path_privacy(self):
        base = self.c / 'Runtimes/Base'
        (base / 'tessdata').mkdir(parents=True)
        (self.c / 'ThirdPartyNotices').mkdir()
        records = []
        for lang in ('eng', 'hin'):
            path = base / 'tessdata' / (lang + '.traineddata')
            path.write_text(lang)
            records.append(dict(language=lang, source='/private/local/model.gz', sha256=digest(path)))
        index = base / 'OCR-MODELS.json'
        index.write_text(json.dumps(records))
        prepare_notices(self.c, [])
        self.assertNotIn('/private/', index.read_text())
        path.write_text('truncated')
        with self.assertRaises(ValueError):
            prepare_notices(self.c, [])

    @patch('candidate_dmg.run')
    def test_never_overwrite_installer_or_target(self, run):
        image = self.root / 'old.dmg'
        image.write_bytes(b'previous')
        with self.assertRaises(ValueError):
            create(self.c, image)
        with self.assertRaises(ValueError):
            rehearse(image, self.root / 'missing', self.c)
        self.assertEqual(image.read_bytes(), b'previous')
        run.assert_not_called()

    @patch('subprocess.run')
    def test_python_path_excludes_machine_site_packages(self, run):
        from distribution import check_python_isolation
        exe = self.c / 'python/bin/python3.14'
        local = str(self.c.resolve() / 'python/lib/python3.14')
        run.return_value.stdout = json.dumps([local])
        self.assertEqual(check_python_isolation(exe), 1)
        run.return_value.stdout = json.dumps([local, '/opt/homebrew/lib/python3.14/site-packages'])
        with self.assertRaises(ValueError):
            check_python_isolation(exe)
