"""Validate a relocatable arm64 macOS app without altering signed content.

Apple references:
https://developer.apple.com/documentation/xcode/creating-distribution-signed-code-for-the-mac
https://developer.apple.com/library/archive/technotes/tn2206/
https://developer.apple.com/library/archive/documentation/DeveloperTools/Conceptual/DynamicLibraries/100-Articles/RunpathDependentLibraries.html
"""

import argparse
import hashlib
import importlib.util
import json
import os
import plistlib
import re
import stat
import subprocess
import sys
from pathlib import Path, PurePosixPath

MACHO_MAGIC = {
    bytes.fromhex(value) for value in (
        "feedface", "cefaedfe", "feedfacf", "cffaedfe",
        "cafebabe", "bebafeca", "cafebabf", "bfbafeca",
    )
}
LOAD_COMMANDS = {
    "LC_LOAD_DYLIB", "LC_LOAD_WEAK_DYLIB", "LC_REEXPORT_DYLIB",
    "LC_LOAD_UPWARD_DYLIB", "LC_LAZY_LOAD_DYLIB",
}


def tool(*args):
    result = subprocess.run(args, capture_output=True, text=True)
    if result.returncode:
        raise ValueError(f"{args[0]} failed for {args[-1]}: {result.stderr.strip()}")
    return result.stdout + result.stderr


def version(value):
    if not isinstance(value, str) or not re.fullmatch(r"\d+(?:\.\d+){0,2}", value):
        raise ValueError(f"Invalid version: {value!r}")
    parts = tuple(map(int, value.split(".")))
    return parts + (0,) * (3 - len(parts))


def contained(path, app, *, strict=False):
    resolved = path.resolve(strict=strict)
    if not resolved.is_relative_to(app):
        raise ValueError(f"Path escapes app: {path}")
    return resolved


def bundle_entries(app):
    """Walk physical entries once, retaining framework links without following them."""
    entries = []
    for directory, dirs, files in os.walk(app, followlinks=False):
        for name in sorted(dirs + files):
            path = Path(directory) / name
            mode = path.lstat().st_mode
            if stat.S_ISLNK(mode):
                target = os.readlink(path)
                if Path(target).is_absolute():
                    raise ValueError(f"Absolute symlink in app: {path}")
                contained(path, app, strict=True)
                entries.append(path)
            elif stat.S_ISREG(mode):
                entries.append(path)
            elif not stat.S_ISDIR(mode):
                raise ValueError(f"Unsupported filesystem entry: {path}")
    return sorted(entries)


def is_macho(path):
    if path.is_symlink() or not path.is_file():
        return False
    with path.open("rb") as source:
        return source.read(4) in MACHO_MAGIC


def system_path(value):
    # Shared-cache libraries need not exist as individual files on the build host.
    return value.startswith(("/usr/lib/", "/System/Library/")) and ".." not in Path(value).parts


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def native_info(path):
    archs = tool("/usr/bin/lipo", "-archs", str(path)).strip().split()
    if "arm64" not in archs:
        raise ValueError(f"Missing arm64 slice: {path} ({' '.join(archs)})")
    output = tool("/usr/bin/otool", "-arch", "arm64", "-l", str(path))
    dependencies, rpaths = [], []
    minimum = None
    for block in re.split(r"(?m)^Load command \d+\s*$", output)[1:]:
        match = re.search(r"(?m)^\s*cmd (\S+)", block)
        if not match:
            continue
        command = match[1]
        if command in LOAD_COMMANDS:
            dependencies.append(re.search(r"(?m)^\s*name (.+) \(offset \d+\)", block)[1])
        elif command == "LC_RPATH":
            rpaths.append(re.search(r"(?m)^\s*path (.+) \(offset \d+\)", block)[1])
        elif command == "LC_BUILD_VERSION":
            if not re.search(r"(?m)^\s*platform (?:1|MACOS)\s*$", block):
                raise ValueError(f"Non-macOS arm64 binary: {path}")
            minimum = re.search(r"(?m)^\s*minos (\S+)", block)[1]
        elif command == "LC_VERSION_MIN_MACOSX":
            minimum = re.search(r"(?m)^\s*version (\S+)", block)[1]
    if minimum is None or version(minimum) > version("15.0"):
        raise ValueError(f"Invalid minimum macOS version {minimum!r}: {path}")
    # LC_ID_DYLIB is deliberately not treated as a load dependency.
    return {"dependencies": dependencies, "rpaths": rpaths, "archs": archs}


def expand_path(value, loader, executable, app):
    for token, base in (("@loader_path", loader.parent),
                        ("@executable_path", executable.parent)):
        if value == token or value.startswith(token + "/"):
            return contained(base / value[len(token):].lstrip("/"), app)
    if system_path(value):
        return Path(value)
    raise ValueError(f"Non-relocatable dependency or run path {value!r} in {loader}")


def validate_dependencies(app, binaries, executable, engine, lan):
    info = {path: native_info(path) for path in binaries}
    for helper in (engine, lan):
        if info[helper]["archs"] != ["arm64"]:
            raise ValueError(f"{helper.name} must be a thin arm64 executable")
    if info[engine]["rpaths"] or any(
        not system_path(dependency) for dependency in info[engine]["dependencies"]
    ):
        raise ValueError("Static bt_download must have only system dependencies and no rpaths")
    visited = set()

    def visit(path, entrypoint, inherited, chain):
        local = tuple(expand_path(item, path, entrypoint, app)
                      for item in info[path]["rpaths"])
        search = tuple(dict.fromkeys(local + inherited))
        state = (path, entrypoint, search)
        if state in visited or path in chain:
            return
        visited.add(state)
        for dependency in info[path]["dependencies"]:
            if system_path(dependency):
                continue
            if dependency.startswith("@rpath/"):
                suffix = dependency[len("@rpath/"):]
                if ".." in PurePosixPath(suffix).parts:
                    raise ValueError(f"Parent traversal in dependency: {dependency}")
                candidates = [base / suffix for base in search]
            else:
                candidates = [expand_path(dependency, path, entrypoint, app)]
            resolved = None
            for candidate in candidates:
                if system_path(str(candidate)):
                    # Swift runtime libraries may be supplied solely by dyld's cache.
                    if candidate.name.startswith("libswift") and candidate.suffix == ".dylib":
                        resolved = candidate
                        break
                    if candidate.is_file():
                        resolved = candidate
                        break
                    continue
                target = contained(candidate, app)
                if target.is_file():
                    if target not in info:
                        raise ValueError(f"Dependency is not a bundled Mach-O: {target}")
                    resolved = target
                    break
            if resolved is None:
                raise ValueError(f"Unresolved dependency {dependency!r} in {path}")
            if resolved in info:
                visit(resolved, entrypoint, search, chain | {path})

    for entrypoint in (executable, engine, lan):
        visit(entrypoint, entrypoint, (), set())
    main_paths = tuple(expand_path(item, executable, executable, app)
                       for item in info[executable]["rpaths"])
    # Plugins and native assets can be dlopen'ed instead of appearing in LC_LOAD_DYLIB.
    reached = {state[0] for state in visited}
    for path in binaries:
        if path not in reached:
            visit(path, executable, main_paths, set())
    return len(info)


def relative_path(value):
    if not isinstance(value, str):
        raise ValueError("Manifest path must be a string")
    path = PurePosixPath(value)
    if not value or path.is_absolute() or ".." in path.parts or "\\" in value or path.as_posix() != value:
        raise ValueError(f"Invalid manifest path: {value!r}")
    return path


def validate_engine(app):
    contents = app / "Contents"
    metadata = contents / "Resources/bt_download"
    for directory in (metadata, contents / "Helpers"):
        if directory.is_symlink():
            raise ValueError(f"Symlink in engine runtime directory: {directory}")
    manifest = json.loads((metadata / "runtime-manifest.json").read_text())
    if (manifest["schemaVersion"] != 1 or manifest["architecture"] != "arm64"
            or manifest["minimumSystemVersion"] not in {"13.0", "15.0"}):
        raise ValueError("Unsupported engine runtime manifest")
    sources = set()
    for entry in manifest["files"]:
        source = str(relative_path(entry["source"]))
        expected = "Helpers/bt_download" if source == "bt_download" else "Resources/bt_download/" + source
        if source in sources or entry["bundlePath"] != expected:
            raise ValueError(f"Duplicate or invalid engine destination: {source}")
        if source != "bt_download" and not (source.startswith("licenses/") or source in {
            "THIRD_PARTY_NOTICES.txt", "sbom.spdx.json"
        }):
            raise ValueError(f"Unexpected engine runtime file: {source}")
        original = contents / expected
        if original.is_symlink():
            raise ValueError(f"Symlink in engine runtime: {source}")
        path = contained(original, app, strict=True)
        if not path.is_file() or sha256(path) != entry["sha256"]:
            raise ValueError(f"Engine checksum mismatch: {source}")
        sources.add(source)
    required = {"bt_download", "sbom.spdx.json", "THIRD_PARTY_NOTICES.txt"}
    if not required <= sources or not any(item.startswith("licenses/") for item in sources):
        raise ValueError("Missing engine helper, SPDX metadata or licenses")
    actual = set()
    for path in metadata.rglob("*"):
        if path.is_symlink():
            raise ValueError(f"Symlink in engine metadata: {path}")
        if path.is_file():
            actual.add(path.relative_to(metadata).as_posix())
    if actual != (sources - {"bt_download"}) | {"runtime-manifest.json"}:
        raise ValueError("Unlisted or missing engine metadata files")
    if json.loads((metadata / "sbom.spdx.json").read_text())["spdxVersion"] != "SPDX-2.3":
        raise ValueError("Expected SPDX-2.3 engine SBOM")


def validate_signature(path, distribution=False, executable=False):
    command = ["/usr/bin/codesign", "--verify", "--strict", "--all-architectures"]
    if distribution:
        command += ["-R", "anchor apple generic"]
    tool(*command, str(path))
    if distribution:
        details = tool("/usr/bin/codesign", "--display", "--verbose=4", str(path))
        if not re.search(r"(?m)^Authority=Developer ID Application:", details):
            raise ValueError(f"Missing Developer ID Application signature: {path}")
        if not re.search(r"(?m)^Timestamp=.+", details):
            raise ValueError(f"Missing secure signing timestamp: {path}")
        if executable and not re.search(r"flags=0x[0-9a-f]+\([^)]*\bruntime\b", details):
            raise ValueError(f"Hardened runtime is not enabled: {path}")


def inventory(app, entries):
    records = []
    for path in entries:
        entry = {"path": path.relative_to(app).as_posix(),
                 "mode": stat.S_IMODE(path.lstat().st_mode)}
        if path.is_symlink():
            entry["symlink"] = os.readlink(path)
        else:
            entry["sha256"] = sha256(path)
        records.append(entry)
    return {"schemaVersion": 1, "files": records}


def external_manifest(path, app):
    path = path.resolve()
    if path.is_relative_to(app):
        raise ValueError("Whole-app manifest must be outside the signed app")
    return path


def validate(app, expected_version=None, build_number=None, distribution=False):
    app = app.resolve(strict=True)
    if not app.is_dir() or app.suffix != ".app":
        raise ValueError("Expected a .app directory")
    entries = bundle_entries(app)
    contents = app / "Contents"
    with (contents / "Info.plist").open("rb") as source:
        plist = plistlib.load(source)
    name = plist["CFBundleExecutable"]
    if not isinstance(name, str) or Path(name).name != name or name in {".", ".."}:
        raise ValueError("Invalid CFBundleExecutable")
    if plist["CFBundlePackageType"] != "APPL" or not plist["CFBundleIdentifier"]:
        raise ValueError("Missing application bundle identity")
    version(plist["CFBundleShortVersionString"])
    version(plist["CFBundleVersion"])
    if version(plist["LSMinimumSystemVersion"]) != version("15.0"):
        raise ValueError("App minimum system version must be macOS 15.0")
    if expected_version is not None and plist["CFBundleShortVersionString"] != expected_version:
        raise ValueError("App version does not match --version")
    if build_number is not None and plist["CFBundleVersion"] != build_number:
        raise ValueError("App build number does not match --build-number")
    executable = contained(contents / "MacOS" / name, app, strict=True)
    engine = contained(contents / "Helpers/bt_download", app, strict=True)
    lan = contents / "Helpers/bt_lan"
    if lan.is_symlink():
        raise ValueError(f"Symlink in LAN service: {lan}")
    lan = contained(lan, app, strict=True)
    executables = (executable, engine, lan)
    for path in executables:
        if not path.is_file() or not os.access(path, os.X_OK) or not is_macho(path):
            raise ValueError(f"Missing or non-executable Mach-O: {path}")
    for resource in ("Frameworks/FlutterMacOS.framework", "Frameworks/App.framework/Resources/flutter_assets"):
        if not contained(contents / resource, app, strict=True).is_dir():
            raise ValueError(f"Missing Flutter resource: {resource}")
    validate_engine(app)
    # The optional AI runtime binds the replaced mpv framework, its native
    # dependencies and the four fixed Core ML packages to one final inventory.
    specification = importlib.util.spec_from_file_location(
        "bangumi_macos_playback", Path(__file__).with_name("embed_macos_playback.py"))
    playback = importlib.util.module_from_spec(specification)
    specification.loader.exec_module(playback)
    playback.validate_embedded(contents)
    binaries = [path for path in entries if is_macho(path)]
    count = validate_dependencies(app, binaries, *executables)
    for path in binaries:
        validate_signature(path, distribution, path in executables)
    validate_signature(app, distribution, executable=True)
    # --deep is used only for verification, never for signing.
    tool("/usr/bin/codesign", "--verify", "--deep", "--strict", "--all-architectures", str(app))
    return app, entries, count


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--distribution", action="store_true", help="Require Developer ID, secure timestamps and hardened main/helper; notarization is a separate gate")
    parser.add_argument("--version", dest="expected_version")
    parser.add_argument("--build-number")
    manifests = parser.add_mutually_exclusive_group()
    manifests.add_argument("--write-manifest", type=Path, help="Write final signed bundle inventory outside the app")
    manifests.add_argument("--manifest", type=Path, help="Compare bundle against an existing whole-app inventory")
    args = parser.parse_args()
    app, entries, count = validate(args.app, args.expected_version, args.build_number, args.distribution)
    if args.manifest:
        if json.loads(external_manifest(args.manifest, app).read_text()) != inventory(app, entries):
            raise ValueError("Whole-app manifest mismatch; signed bundle content changed")
    if args.write_manifest:
        external_manifest(args.write_manifest, app).write_text(json.dumps(inventory(app, entries), indent=2) + "\n")
    mode = "Developer ID distribution" if args.distribution else "local signed"
    print(f"Verified {mode} arm64 app: {app} ({count} Mach-O files)")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, TypeError, plistlib.InvalidFileException, RuntimeError) as error:
        print(f"error: {error}", file=sys.stderr)
        raise SystemExit(1) from error
