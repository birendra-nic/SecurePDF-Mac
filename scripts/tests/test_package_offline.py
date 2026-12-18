import importlib.util
from pathlib import Path
import tempfile
import unittest

spec = importlib.util.spec_from_file_location("offline_packager", Path(__file__).parents[1] / "package-offline.py")
packager = importlib.util.module_from_spec(spec)
spec.loader.exec_module(packager)


class NativeInventoryTests(unittest.TestCase):
    def test_java_class_magic_does_not_enter_macho_signing_inventory(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "Document.class"
            path.write_bytes(bytes.fromhex("cafebabe00000034"))
            self.assertFalse(packager.native(path))
            path.write_bytes(bytes.fromhex("cafebabe00000002"))
            self.assertTrue(packager.native(path))

    def test_external_symlink_is_not_native_code(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            target = root / "binary"
            target.write_bytes(bytes.fromhex("cffaedfe00000000"))
            alias = root / "alias"
            alias.symlink_to(target)
            self.assertTrue(packager.native(target))
            self.assertFalse(packager.native(alias))
