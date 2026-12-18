import importlib.util
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from publication_safety import private_content
spec = importlib.util.spec_from_file_location('github_preview', Path(__file__).parents[1]/'prepare-github.py')
preview = importlib.util.module_from_spec(spec)
spec.loader.exec_module(preview)


class PublicationTests(unittest.TestCase):
    def test_rejects_private_keys_without_a_directory_prefix(self):
        key = b'-----BEGIN ' + b'RSA PRIVATE KEY-----'
        self.assertIn('private-key',private_content(key))
        self.assertIn('volume-directory',private_content(b'/Volumes/' + b'example/doc.pdf'))
        self.assertIn('user-directory',private_content(b'/Users/' + b'example/file'))
        self.assertIn('github-token',private_content(b'ghp_' + b'A'*36))
        self.assertFalse(private_content(b'password = supplied_by_user\n'))

    def test_failed_scan_has_no_publishable_directory(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            source = root/'private.py'
            source.write_bytes(b'-----BEGIN ' + b'PRIVATE KEY-----')
            with patch.object(preview,'inputs',return_value=iter([(source,'file.py')])):
                with self.assertRaises(ValueError):
                    preview.stage(root, root/'out')
            self.assertFalse((root/'out').exists())
            self.assertFalse((root/'out.zip').exists())
            self.assertEqual(list(root.glob('.source-preview-*')), [])

    def test_rejects_symlink_and_preserves_existing_output(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            source=root/'source'
            source.write_bytes(b'data')
            link=root/'linked'
            link.symlink_to(source)
            with patch.object(preview,'inputs',return_value=iter([(link,'file.py')])):
                with self.assertRaises(ValueError):preview.stage(root,root/'out')
            (root/'out').mkdir()
            with self.assertRaises(ValueError):preview.stage(root,root/'out')

    def test_exact_bytes_hashes_and_no_extra_files(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp)
            source=root/'source'
            source.write_bytes(b'public source')
            with patch.object(preview,'inputs',return_value=iter([(source,'file.py')])):
                preview.stage(root,root/'out')
            self.assertEqual((root/'out/file.py').read_bytes(),source.read_bytes())
            import json,zipfile
            report=json.loads((root/'out/SOURCE_MANIFEST.json').read_text())
            self.assertEqual(report['files'][0]['sha256'],preview.sha(source))
            with zipfile.ZipFile(root/'out.zip') as z:
                self.assertIsNone(z.testzip())
                self.assertEqual(set(z.namelist()),{'SecurePDF/file.py','SecurePDF/SOURCE_MANIFEST.json'})
