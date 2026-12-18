"""Build and install SecurePDF's native macOS icon before app signing."""
from pathlib import Path
import plistlib
import subprocess
import tempfile

from build_files import atomic_copy2

ROOT = Path(__file__).resolve().parents[1]
ICON = ROOT / "native/macos/Branding/SecurePDF.icns"


def build_icon():
    source = ICON.with_name("SecurePDF-Icon-Master.png")
    with tempfile.TemporaryDirectory(prefix="securepdf-icon-") as directory:
        iconset = Path(directory) / "SecurePDF.iconset"
        iconset.mkdir()
        for points in (16, 32, 128, 256, 512):
            for scale in (1, 2):
                pixels = points * scale
                suffix = "@2x" if scale == 2 else ""
                output = iconset / f"icon_{points}x{points}{suffix}.png"
                subprocess.run(["/usr/bin/sips", "-z", str(pixels), str(pixels),
                                str(source), "--out", str(output)], check=True, capture_output=True)
        generated = Path(directory) / ICON.name
        subprocess.run(["/usr/bin/iconutil", "-c", "icns", str(iconset),
                        "-o", str(generated)], check=True)
        atomic_copy2(generated, ICON)


def install_icon(contents):
    contents = Path(contents)
    resources = contents / "Resources"
    resources.mkdir(parents=True, exist_ok=True)
    atomic_copy2(ICON, resources / ICON.name)
    plist = contents / "Info.plist"
    info = plistlib.loads(plist.read_bytes())
    info["CFBundleIconFile"] = ICON.name
    with tempfile.TemporaryDirectory(prefix="securepdf-icon-plist-") as directory:
        staged = Path(directory) / "Info.plist"
        staged.write_bytes(plistlib.dumps(info))
        atomic_copy2(staged, plist)


if __name__ == "__main__":
    import argparse
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--install", type=Path, help="Existing .app to update before signing")
    args = parser.parse_args()
    if args.install:
        install_icon(args.install / "Contents")
    else:
        build_icon()
