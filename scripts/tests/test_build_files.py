from pathlib import Path
import shutil
import stat
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from build_files import atomic_copy2


class BuildCopyTests(unittest.TestCase):
    def test_repeat_copytree_replaces_readonly_library_without_chmod(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            source, target = root/'source', root/'target'
            source.mkdir()
            library = source/'library.dylib'
            library.write_bytes(b'signed library bytes')
            library.chmod(0o444)
            for _ in range(2):
                shutil.copytree(source, target, dirs_exist_ok=True, copy_function=atomic_copy2)
                self.assertEqual((target/library.name).read_bytes(), library.read_bytes())
                self.assertEqual(stat.S_IMODE((target/library.name).stat().st_mode), 0o444)
            self.assertEqual(stat.S_IMODE(library.stat().st_mode), 0o444)
            self.assertFalse(list(target.glob('.securepdf-copy-*')))

    def test_failed_copy_preserves_previous_file(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            target = root/'library.dylib'
            target.write_bytes(b'previous build')
            target.chmod(0o444)
            with self.assertRaises(FileNotFoundError):
                atomic_copy2(root/'missing', target)
            self.assertEqual(target.read_bytes(), b'previous build')
            self.assertFalse(list(root.glob('.securepdf-copy-*')))


if __name__ == '__main__':
    unittest.main()
