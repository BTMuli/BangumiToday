"""Install a verified local BangumiToday build without merging app bundles."""

import argparse
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


def install_directory(name):
    system = Path("/Applications")
    user = Path.home() / "Applications"
    for directory in (system, user):
        if os.path.lexists(directory / name):
            return directory
    return system if os.access(system, os.W_OK) else user


def check_identity(app):
    if app.is_symlink() or not app.is_dir() or app.suffix != ".app":
        raise ValueError(f"Expected a regular app bundle: {app}")
    with (app / "Contents/Info.plist").open("rb") as source:
        if plistlib.load(source).get("CFBundleIdentifier") != "ink.btmuli.app.bangumiToday":
            raise ValueError(f"Unexpected bundle identifier: {app}")


def install(app, manifest, directory):
    check_identity(app)
    directory.mkdir(parents=True, exist_ok=True)
    target = directory / app.name
    # Stage on the destination volume so the final renames never copy files.
    stage = Path(tempfile.mkdtemp(prefix=".bangumi-install-", dir=directory))
    candidate = stage / app.name
    previous = stage / "previous"
    installed = False
    try:
        subprocess.run(["/usr/bin/ditto", app, candidate], check=True)
        verifier = Path(__file__).with_name("verify_macos_bundle.py")
        subprocess.run([sys.executable, verifier, candidate, "--manifest", manifest], check=True)
        if os.path.lexists(target):
            check_identity(target)
            processes = subprocess.check_output(["/bin/ps", "-axww", "-o", "comm="], text=True)
            if any(line.startswith(f"{target}/Contents/") for line in processes.splitlines()):
                raise ValueError(f"Quit BangumiToday before replacing {target}")
            target.rename(previous)
        try:
            candidate.rename(target)
            installed = True
        except BaseException:
            if previous.exists():
                previous.rename(target)
            raise
    finally:
        # Preserve the backup if even the rollback failed.
        if previous.exists() and not installed:
            print(f"Previous installation retained at {previous}", file=sys.stderr)
        else:
            shutil.rmtree(stage)
    print(f"Installed BangumiToday: {target}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("manifest", type=Path)
    args = parser.parse_args()
    try:
        if sys.platform != "darwin":
            raise ValueError("Installation requires macOS")
        install(args.app, args.manifest, install_directory(args.app.name))
    except (OSError, ValueError, plistlib.InvalidFileException, subprocess.CalledProcessError) as error:
        sys.exit(f"error: {error}")
