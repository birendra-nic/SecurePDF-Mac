"""Copy generated build files without writing through existing signed binaries."""
import os
from pathlib import Path
import shutil
import tempfile


def atomic_copy2(source, destination):
    """Replace a file in its writable directory, preserving source mode/metadata.

    Bundled libraries may intentionally be 0444. Replacing their directory
    entries works without chmod, sudo, or modifying a running binary's inode.
    A failed copy leaves the previous destination intact.
    """
    destination = Path(destination)
    fd, temporary = tempfile.mkstemp(prefix='.securepdf-copy-', dir=destination.parent)
    os.close(fd)
    temporary = Path(temporary)
    try:
        shutil.copy2(source, temporary)
        os.replace(temporary, destination)
    finally:
        temporary.unlink(missing_ok=True)
    return str(destination)


def prepare_base_runtime(contents):
    """Normalize either generation of development bundle in a private staging tree."""
    contents = Path(contents)
    legacy = contents / 'Frameworks/EngineRuntime'
    target = contents / 'Resources/Runtimes/Base'
    if legacy.is_symlink() or target.is_symlink():
        raise ValueError('Refusing a linked runtime root')
    if legacy.exists():
        if target.exists():
            raise ValueError('Ambiguous base runtime. Rebuild a clean development app.')
        target.parent.mkdir(parents=True, exist_ok=True)
        legacy.rename(target)
    if not target.is_dir() or not (target / 'MANIFEST.json').is_file():
        raise ValueError('Bundled base runtime is missing or incomplete.')
    return target


def publish_development_app(staged, destination):
    """Publish a signed app on macOS. Never write through a running executable."""
    import ctypes
    import subprocess
    staged, destination = Path(staged), Path(destination)
    if staged.is_symlink() or destination.is_symlink():
        raise ValueError('Refusing to publish through a symbolic link.')
    subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(staged)], check=True)
    subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', str(staged)], check=True)
    if not destination.exists():
        staged.rename(destination)
        return
    if not (destination / 'Contents/MacOS/SecurePDF').is_file():
        raise ValueError('Destination is not a SecurePDF development bundle.')
    # RENAME_SWAP is a single same-volume operation. Keep the old bundle out
    # of TemporaryDirectory so a failed swap cannot remove the prior install.
    backups = destination.parent / 'rollback'
    backups.mkdir(exist_ok=True)
    folder = Path(tempfile.mkdtemp(prefix=destination.stem + '-', dir=backups))
    candidate = folder / 'bundle.previous'
    staged.rename(candidate)
    swap = ctypes.CDLL(None, use_errno=True).renamex_np
    swap.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
    swap.restype = ctypes.c_int
    if swap(os.fsencode(candidate), os.fsencode(destination), 0x2) != 0:
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code), str(destination))
    return candidate
