#!/usr/bin/env python3
"""Assemble and audit an offline arm64 candidate without modifying source installs."""
import argparse
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
from app_icon import install_icon
from build_files import prepare_base_runtime
from distribution import native, closure, digest, prepare_notices, verify_inventory, check_python_isolation

ROOT = Path(__file__).resolve().parents[1]
def run(*args):
    result = subprocess.run([str(a) for a in args], text=True, capture_output=True)
    if result.returncode:
        raise RuntimeError(f"Command failed ({result.returncode}): {args[0]}\n{result.stderr[-6000:]}")
    return result.stdout.strip()


def dependencies(path):
    identities = set(run("otool", "-D", path).splitlines()[1:])
    return [ref for line in run("otool", "-L", path).splitlines()[1:]
            if line.startswith("\t") and (ref := line.strip().split(" (")[0]) not in identities]


def relocate(prefix, identity):
    """Close wheel and CPython dependencies within the candidate runtime."""
    libraries = prefix / "lib"
    pending = [p for p in prefix.rglob("*") if native(p)]
    seen = set()
    while pending:
        binary = pending.pop()
        if binary in seen:
            continue
        seen.add(binary)
        identities = set(run("otool", "-D", binary).splitlines()[1:])
        for ref in dependencies(binary):
            if ref.startswith(("/System/", "/usr/lib/")) or ref in identities:
                continue
            if ref.startswith("@loader_path/"):
                target = (binary.parent / ref.removeprefix("@loader_path/")).resolve()
                if not target.is_file():
                    raise RuntimeError("Missing loader dependency " + ref + " in " + str(binary))
                continue
            if ref.startswith("@executable_path/"):
                target = (prefix / "bin" / ref.removeprefix("@executable_path/")).resolve()
                if not target.is_file():
                    raise RuntimeError("Missing executable dependency " + ref)
                continue
            if ref.startswith("/"):
                origin = Path(ref).resolve(strict=True)
                target = libraries / origin.name
                if not target.exists():
                    shutil.copy2(origin, target)
                    pending.append(target)
            elif ref.startswith("@rpath/"):
                candidates = [p for p in prefix.rglob(Path(ref).name) if p.is_file()]
                if len(candidates) != 1:
                    raise RuntimeError("Ambiguous or missing runtime dependency " + ref)
                target = candidates[0]
            else:
                raise RuntimeError("Unsupported dependency " + ref)
            binary.chmod(binary.stat().st_mode | 0o200)
            run("install_name_tool", "-change", ref,
                "@loader_path/" + os.path.relpath(target, binary.parent), binary)
    for binary in sorted(seen):
        sign(binary, identity)
    return seen


def sign(path, identity, *, main=False):
    args = ["codesign", "--force", "--sign", identity]
    if identity != "-" or main:
        args += ["--options", "runtime"]
    if identity != "-":
        args += ["--timestamp"]
    run(*args, path)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--source-app", type=Path, default=ROOT / "build/SecurePDF.app")
    parser.add_argument("--artifex-python", type=Path, default=ROOT / "build/pdf2docx-trial/bin/python")
    parser.add_argument("--libreoffice", type=Path, default=Path("/Applications/LibreOffice.app"))
    parser.add_argument("--dmg", type=Path, help="Optional candidate DMG output path")
    parser.add_argument("--identity", default="-", help="Developer ID identity, or - for a local ad-hoc candidate")
    parser.add_argument("--output", type=Path, default=ROOT / "build/offline/SecurePDF.app")
    args = parser.parse_args()
    if args.output.exists() or args.output.with_suffix(".manifest.json").exists():
        raise SystemExit("Output already exists. Choose a fresh --output path.")
    if args.dmg and (args.dmg.exists() or args.dmg.is_symlink()):
        raise SystemExit("Choose a new DMG path.")
    run("codesign", "--verify", "--deep", "--strict", args.source_app)
    info = json.loads(run(args.artifex_python, "-I", "-c",
        "import json,sysconfig;from pdf2docx import Converter;"
        "print(json.dumps({k:sysconfig.get_path(k) for k in ['stdlib','purelib']}))"))
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".offline-package-", dir=args.output.parent) as stage:
        app = Path(stage) / "SecurePDF.app"
        skip_startup = shutil.ignore_patterns("sitecustomize.py", "usercustomize.py", "__pycache__", "*.pyc")
        shutil.copytree(args.source_app, app, symlinks=True, ignore=skip_startup)
        contents = app / "Contents"
        runtimes = contents / "Resources/Runtimes"
        runtimes.mkdir(parents=True, exist_ok=True)
        prepare_base_runtime(contents)
        runtime = runtimes / "Artifex/python"
        shutil.copytree(ROOT / "build/runtime-bundled/python", runtime, symlinks=True, ignore=skip_startup)
        stdlib = runtime / "lib/python3.14"
        for config_folder in stdlib.glob("config-*"):
            shutil.rmtree(config_folder)
        shutil.copytree(info["stdlib"], stdlib, dirs_exist_ok=True, symlinks=True,
                        ignore=shutil.ignore_patterns("site-packages", "__pycache__", "sitecustomize.py", "usercustomize.py", "test", "tests",
                                                     "idlelib", "tkinter", "ensurepip", "turtledemo", "config-*", "_tkinter*"))
        # Copy only from the explicitly selected local venv, never ambient site packages.
        shutil.copytree(info["purelib"], stdlib / "site-packages", symlinks=True,
                        ignore=shutil.ignore_patterns("__pycache__", "pip", "pip-*.dist-info"))
        for link in runtime.rglob("*"):
            if link.is_symlink() and not link.resolve().is_relative_to(runtime.resolve()):
                raise RuntimeError("External runtime symlink " + str(link))
        relocate(runtime, args.identity)
        python = runtime / "bin/python3.14"
        check_python_isolation(python)
        check_python_isolation(runtimes / "Base/python/bin/python3.14")
        run(python, "-I", "-B", "-c", "from pdf2docx import Converter; import cv2,numpy,lxml.etree,pymupdf")
        helper = contents / "Helpers/LibreOffice.app"
        helper.parent.mkdir(exist_ok=True)
        run("codesign", "--verify", "--deep", "--strict", args.libreoffice)
        run("/usr/bin/ditto", "--rsrc", "--extattr", args.libreoffice, helper)
        run("codesign", "--verify", "--deep", "--strict", helper)
        for link in helper.rglob("*"):
            if link.is_symlink() and not link.resolve().is_relative_to(helper.resolve()):
                raise RuntimeError("External LibreOffice symlink " + str(link))
        resources = contents / "Resources"
        config = json.loads((resources / "DevelopmentRuntime.json").read_text())
        config = {key: value.replace("Frameworks/EngineRuntime/", "Resources/Runtimes/Base/")
                  for key, value in config.items()}
        config.pop("pdf2docxTrialPython", None)
        config["artifexPython"] = str(python.relative_to(contents))
        config["bundledOffice"] = "true"
        if any(value.startswith("/") for value in config.values()):
            raise RuntimeError("External executable path remains in runtime configuration")
        (resources / "DevelopmentRuntime.json").write_text(json.dumps(config))
        import plistlib
        plist = contents / "Info.plist"
        app_info = plistlib.loads(plist.read_bytes())
        app_info["LSMinimumSystemVersion"] = "14.0"
        app_info["CFBundleIdentifier"] = "in.securepdf.desktop.offline-candidate"
        app_info["SecurePDFValidationTools"] = False
        plist.write_bytes(plistlib.dumps(app_info))
        install_icon(contents)
        license_dir = resources / "ThirdPartyNotices"
        license_dir.mkdir(exist_ok=True)
        shutil.copy2(helper / "Contents/Resources/LICENSE", license_dir / "LibreOffice-LICENSE")
        shutil.copy2(helper / "Contents/Resources/NOTICE", license_dir / "LibreOffice-NOTICE")
        python_license = Path(info["stdlib"]) / "LICENSE.txt"
        if python_license.is_file():
            shutil.copy2(python_license, license_dir / "CPython-LICENSE.txt")
        packages = json.loads(run(python, "-I", "-B", "-c",
            "from importlib.metadata import distributions;import json;"
            "print(json.dumps([{'name':d.metadata['Name'],'version':d.version,"
            "'license':d.metadata.get('License') or d.metadata.get('License-Expression')} for d in distributions()]))"))
        closure(contents, config)
        prepare_notices(resources, packages)
        inventory = []
        for path in sorted(contents.rglob("*")):
            if native(path):
                inventory.append({"path": str(path.relative_to(contents)),
                    "sha256BeforeFinalSigning": digest(path),
                    "installName": [line for line in run("otool", "-D", path).splitlines()[1:] if not line.endswith(":")],
                    "architectures": run("lipo", "-archs", path),
                    "dependencies": dependencies(path)})
        for item in inventory:
            if "arm64" not in item["architectures"].split():
                raise RuntimeError("Missing arm64 slice in " + item["path"])
            if any(ref.startswith("/") and not ref.startswith(("/System/", "/usr/lib/")) for ref in item["dependencies"]):
                raise RuntimeError("External dependency in " + item["path"])
        manifest = {"profile": "offline-candidate", "mainHardenedRuntime": True, "packages": packages, "nativeCode": inventory,
                    "signingIdentity": args.identity,
                    "hardenedRuntime": args.identity != "-",
                    "publicReleaseApproved": False,
                    "releaseGates": ["PyMuPDF AGPL/commercial compliance and corresponding-source obligations",
                                     "LibreOffice and transitive component license/source obligations",
                                     "Developer ID signing, notarization, stapling and Gatekeeper test",
                                     "Intel runtime qualification"]}
        (resources / "OfflineRuntimeManifest.json").write_text(json.dumps(manifest, indent=2))
        for path in contents.rglob("*"):
            if native(path) and path != contents / "MacOS/SecurePDF" and (args.identity != "-" or not path.is_relative_to(helper)):
                sign(path, args.identity)
        if args.identity != "-":
            bundles = [p for p in contents.rglob("*") if p.is_dir() and
                       p.suffix in (".app", ".framework", ".bundle")]
            for bundle in sorted(bundles, key=lambda p: len(p.parts), reverse=True):
                sign(bundle, args.identity)
        sign(app, args.identity, main=True)
        run("codesign", "--verify", "--deep", "--strict", app)
        detached = json.loads(json.dumps(manifest))
        for item in detached["nativeCode"]:
            item["sha256"] = digest(contents / item["path"])
        detached["hashPhase"] = "after final code signing"
        verify_inventory(contents, detached)
        detached_path = args.output.with_suffix(".manifest.json")
        with detached_path.open("x") as target:
            json.dump(detached, target, indent=2)
        app.rename(args.output)
    if args.dmg:
        from candidate_dmg import create
        create(args.output, args.dmg, args.identity)
    print(args.output)


if __name__ == "__main__":
    main()
