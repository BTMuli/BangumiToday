#!/usr/bin/env python3
"""Prepare the fixed media-kit framework SDK without compiling FFmpeg/libass."""

import argparse
import hashlib
import json
import platform
import re
import shutil
import subprocess
import tarfile
import tempfile
import urllib.request
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
LOCK = REPO / "macos/playback/mpv/sdk.lock.json"


def digest(path: Path) -> str:
    with path.open("rb") as file:
        result = hashlib.sha256()
        for block in iter(lambda: file.read(1024 * 1024), b""):
            result.update(block)
    return result.hexdigest()


def archive_file(name, entry, downloads, supplied=None):
    target = supplied or downloads / Path(entry["url"]).name
    if not target.exists():
        if supplied:
            raise ValueError(f"Archive does not exist: {supplied}")
        request = urllib.request.Request(entry["url"], headers={"User-Agent": "BangumiToday"})
        temporary = target.with_name(target.name + ".download")
        try:
            with urllib.request.urlopen(request, timeout=90) as source, temporary.open("wb") as file:
                shutil.copyfileobj(source, file)
            if digest(temporary) != entry["sha256"]:
                raise ValueError(f"Pinned archive checksum differs: {name}")
            temporary.rename(target)
        finally:
            temporary.unlink(missing_ok=True)
    if digest(target) != entry["sha256"]:
        raise ValueError(f"Pinned archive checksum differs: {name}")
    return target


def extract(archive: Path, destination: Path):
    """Extract trusted-hash archives, retaining safe in-tree framework links."""
    destination.mkdir(parents=True)
    with tarfile.open(archive) as tar:
        links = []
        for item in tar:
            parts = Path(item.name).parts[1:]
            if not parts:
                continue
            if item.name.startswith("/") or ".." in parts:
                raise ValueError("Archive path escapes extraction directory")
            target = destination.joinpath(*parts)
            if item.issym():
                link = Path(item.linkname)
                if link.is_absolute() or not (target.parent / link).resolve().is_relative_to(destination.resolve()):
                    raise ValueError("Archive symlink escapes extraction directory")
                links.append((target, item.linkname))
            elif item.isdir():
                target.mkdir(parents=True, exist_ok=True)
            elif item.isfile():
                target.parent.mkdir(parents=True, exist_ok=True)
                with tar.extractfile(item) as source, target.open("wb") as file:
                    shutil.copyfileobj(source, file)
                target.chmod(item.mode & 0o777)
            else:
                raise ValueError("Unsupported archive entry")
        for target, link in links:
            target.parent.mkdir(parents=True, exist_ok=True)
            target.symlink_to(link)


def numeric_define(source: Path, macro: str) -> int:
    for path in source.glob("version*.h"):
        match = re.search(r"^#define\s+" + re.escape(macro) + r"\s+(\d+)\b", path.read_text(), re.M)
        if match:
            return int(match[1])
    raise ValueError(f"Missing exact header version: {macro}")


def prepare(args):
    if platform.system() != "Darwin" or platform.machine() != "arm64":
        raise ValueError("Run natively on Apple Silicon macOS with Xcode")
    output = args.output.resolve()
    manifest = args.manifest.resolve()
    if manifest.is_relative_to(output):
        raise ValueError("SDK manifest must be outside the SDK prefix")
    if output.exists() and any(output.iterdir()):
        raise ValueError("SDK output must be new or empty; existing files are never deleted")
    work_parent = args.work_dir.resolve()
    if not work_parent.is_relative_to((REPO / "temp").resolve()):
        raise ValueError("One-off source/configure files must stay under project temp/")
    downloads = args.downloads.resolve()
    if downloads.is_relative_to(output):
        raise ValueError("Download cache must be outside the SDK prefix")
    downloads.mkdir(parents=True, exist_ok=True)
    work_parent.mkdir(parents=True, exist_ok=True)
    lock = json.loads(LOCK.read_text())
    archives = {
        name: archive_file(name, entry, downloads,
                           args.runtime_archive.resolve() if name == "runtime" and args.runtime_archive else None)
        for name, entry in lock.items() if isinstance(entry, dict) and "url" in entry
    }
    with tempfile.TemporaryDirectory(prefix="sdk-", dir=work_parent) as temporary:
        work = Path(temporary)
        for name in ("runtime", "ffmpeg", "libass", "uchardet", "mpv"):
            extract(archives[name], work / name)
        # Configure only: obtains FFmpeg's own arm64 avconfig.h. No dependency
        # objects or programs are built. The distributed framework bytes stay
        # untouched, including their actual older deployment target.
        clang = subprocess.check_output(["xcrun", "--find", "clang"], text=True).strip()
        command = ["./configure", "--disable-everything", "--disable-programs",
                   "--disable-doc", "--disable-x86asm", "--disable-autodetect",
                   "--arch=aarch64", "--target-os=darwin", f"--cc={clang}",
                   "--extra-cflags=-arch arm64 -mmacosx-version-min=15.0"]
        process = subprocess.run(command, cwd=work / "ffmpeg", text=True,
                                 stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if process.returncode:
            raise ValueError("FFmpeg header configuration failed:\n" + process.stdout[-4000:])
        output.mkdir(parents=True, exist_ok=True)
        includes = output / "include"
        packages = {}
        names = {"libavcodec": "Avcodec", "libavfilter": "Avfilter", "libavformat": "Avformat",
                 "libavutil": "Avutil", "libswresample": "Swresample", "libswscale": "Swscale"}
        for name, framework in names.items():
            source = work / "ffmpeg" / name
            target = includes / name
            target.mkdir(parents=True)
            for header in source.glob("*.h"):
                shutil.copyfile(header, target / header.name)
            stem = name.upper()
            version = ".".join(str(numeric_define(source, f"{stem}_VERSION_{part}"))
                               for part in ("MAJOR", "MINOR", "MICRO"))
            packages[name] = (framework, version)
        ass = includes / "ass"
        ass.mkdir()
        for name in ("ass.h", "ass_types.h"):
            shutil.copyfile(work / "libass/libass" / name, ass / name)
        packages["libass"] = ("Ass", "0.17.1")
        uchardet = includes / "uchardet"
        uchardet.mkdir()
        shutil.copyfile(work / "uchardet/src/uchardet.h", uchardet / "uchardet.h")
        packages["uchardet"] = ("Uchardet", "0.0.8")
        frameworks = output / "Frameworks"
        frameworks.mkdir()
        dependency_records = []
        for xcframework in sorted((work / "runtime").glob("*.xcframework")):
            name = xcframework.stem
            if name == "Mpv":
                continue
            source = xcframework / "macos-arm64_x86_64" / f"{name}.framework"
            target = frameworks / source.name
            shutil.copytree(source, target, symlinks=True)
            binary = target / "Versions/A" / name
            lines = subprocess.check_output(["otool", "-arch", "arm64", "-L", str(binary)], text=True).splitlines()
            identifier = lines[1].strip().split(" (", 1)[0]
            dependency_records.append({"installName": identifier,
                                       "bundlePath": f"Frameworks/{name}.framework",
                                       "binaryPath": f"Frameworks/{name}.framework/Versions/A/{name}",
                                       "sha256": digest(binary)})
            for _, (framework, version) in packages.items():
                if framework == name and name not in ("Ass", "Uchardet") and f"current version {version})" not in lines[1]:
                    raise ValueError(f"Header/binary version mismatch for {name}")
        pc = output / "lib/pkgconfig"
        pc.mkdir(parents=True)
        for name, (framework, version) in packages.items():
            # pkg-config quoting preserves prefixes containing spaces.
            include = "${prefix}/include/uchardet" if name == "uchardet" else "${prefix}/include"
            (pc / f"{name}.pc").write_text(
                f"prefix={output}\nName: {name}\nDescription: fixed media-kit v0.6.0 {framework}\n"
                f"Version: {version}\nCflags: -I\"{include}\"\n"
                f"Libs: -F\"${{prefix}}/Frameworks\" -framework {framework}\n")
        licenses = output / "share/licenses"
        for name, source in (("ffmpeg", work / "ffmpeg"), ("libass", work / "libass"),
                             ("uchardet", work / "uchardet"), ("mpv", work / "mpv")):
            target = licenses / name
            target.mkdir(parents=True)
            for pattern in ("COPYING*", "LICENSE*"):
                for file in source.glob(pattern):
                    if file.is_file():
                        shutil.copyfile(file, target / file.name)
        # Binary SDK inventory is over the unmodified official framework bytes.
        inventory = {file.relative_to(output).as_posix(): digest(file)
                     for file in sorted(output.rglob("*")) if file.is_file()}
        record = {"schemaVersion": 1, "linkage": "frameworks",
                  "provenance": lock["recipe"], "sourceLockSha256": digest(LOCK),
                  "archives": {name: entry["sha256"] for name, entry in lock.items() if isinstance(entry, dict)},
                  "packages": {name: version for name, (_, version) in packages.items()},
                  "frameworkDependencies": dependency_records, "files": inventory}
        manifest.parent.mkdir(parents=True, exist_ok=True)
        manifest.write_text(json.dumps(record, indent=2) + "\n")
    print(f"Prepared fixed framework SDK: {output}")
    print(f"SDK manifest: {manifest}")
    print(f"Pinned mpv archive: {archives['mpv']}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    base = REPO / ".dart_tool/playback_macos"
    parser.add_argument("--output", type=Path, default=base / "sdk")
    parser.add_argument("--manifest", type=Path, default=base / "sdk-manifest.json")
    parser.add_argument("--downloads", type=Path, default=base / "downloads")
    parser.add_argument("--runtime-archive", type=Path, help="Reuse the exact official v0.6.0 archive")
    parser.add_argument("--work-dir", type=Path, default=REPO / "temp/macos-playback-sdk-prepare")
    args = parser.parse_args()
    try:
        prepare(args)
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"error: {error}\n")
