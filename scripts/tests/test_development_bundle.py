from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from build_files import prepare_base_runtime, publish_development_app


class BundleSafetyTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)

    def bundle(self, name, data):
        bundle = self.root / name
        exe = bundle / 'Contents/MacOS/SecurePDF'
        exe.parent.mkdir(parents=True)
        exe.write_bytes(data)
        return bundle

    def test_legacy_and_current_layout(self):
        legacy = self.root / 'Frameworks/EngineRuntime'
        legacy.mkdir(parents=True)
        (legacy / 'MANIFEST.json').write_text('{}')
        target = prepare_base_runtime(self.root)
        self.assertEqual(target, self.root / 'Resources/Runtimes/Base')
        self.assertFalse(legacy.exists())
        self.assertEqual(prepare_base_runtime(self.root), target)
        legacy.mkdir()
        with self.assertRaises(ValueError):
            prepare_base_runtime(self.root)

    def test_missing_or_linked_runtime_rejected(self):
        with self.assertRaises(ValueError):
            prepare_base_runtime(self.root)
        legacy = self.root / 'Frameworks/EngineRuntime'
        legacy.parent.mkdir()
        legacy.symlink_to(self.root)
        with self.assertRaises(ValueError):
            prepare_base_runtime(self.root)

    @patch('subprocess.run')
    def test_rejected_signature_keeps_installed_bundle(self, run):
        installed = self.bundle('installed.app', b'previous')
        staged = self.bundle('new.app', b'new')
        run.side_effect = [None, subprocess.CalledProcessError(1, 'codesign')]
        with self.assertRaises(subprocess.CalledProcessError):
            publish_development_app(staged, installed)
        self.assertEqual((installed / 'Contents/MacOS/SecurePDF').read_bytes(), b'previous')
        self.assertIn('--strict', run.call_args.args[0])

    @unittest.skipUnless(sys.platform == 'darwin', 'macOS renamex_np')
    @patch('subprocess.run')
    def test_atomic_replacement_retains_previous_bundle(self, run):
        installed = self.bundle('installed.app', b'previous')
        staged = self.bundle('new.app', b'new')
        backup = publish_development_app(staged, installed)
        self.assertEqual((installed / 'Contents/MacOS/SecurePDF').read_bytes(), b'new')
        self.assertEqual((backup / 'Contents/MacOS/SecurePDF').read_bytes(), b'previous')
