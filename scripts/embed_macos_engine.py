"""Validate and embed the static arm64 bt_download install tree into a macOS app."""

import hashlib
import json
import os
import re
import shutil
import subprocess
import tempfile
from pathlib import Path, PurePosixPath


def tool(*args):
    return subprocess.run(args, check=True, capture_output=True, text=True).stdout


def validate_native(helper: Path):
    if tool("/usr/bin/lipo", "-archs", str(helper)).strip() != "arm64":
        raise ValueError("bt_download must be a thin arm64 executable")
    for line in tool("/usr/bin/otool", "-L", str(helper)).splitlines()[1:]:
        library = line.strip().split(" (", 1)[0]
        if not library.startswith(("/usr/lib/", "/System/Library/")):
            raise ValueError(f"Non-system dependency in static helper: {library}")
    commands = tool("/usr/bin/otool", "-l", str(helper))
    if "LC_RPATH" in commands:
        raise ValueError("Static bt_download must not retain runtime search paths")
    build = tool("/usr/bin/xcrun", "vtool", "-arch", "arm64", "-show-build", str(helper))
    minimum = re.search(r"\bminos\s+(\d+(?:\.\d+)+)", build)
    if not minimum or "platform MACOS" not in build:
        raise ValueError("Missing macOS deployment target in bt_download")
    version = tuple(int(part) for part in minimum[1].split("."))
    if version > (15, 0, 0)[:len(version)]:
        raise ValueError(f"bt_download requires macOS {minimum[1]}, expected <=15.0")


def validate_runtime(runtime: Path):
    manifest = json.loads((runtime / "runtime-manifest.json").read_text())
    if (manifest["schemaVersion"] != 1 or manifest["architecture"] != "arm64"
            or manifest["minimumSystemVersion"] not in {"13.0", "15.0"}):
        raise ValueError("Unsupported bt_download runtime manifest")
    # A previously built helper targeting 13 can run inside the macOS 15 app.
    # Preserve its real manifest and binary; new builds are produced at 15.
    sources = set()
    for entry in manifest["files"]:
        source = entry["source"]
        relative = PurePosixPath(source)
        if (relative.is_absolute() or ".." in relative.parts or "\\" in source
                or relative.as_posix() != source or source in sources):
            raise ValueError(f"Invalid runtime source path: {source}")
        expected = ("Helpers/bt_download" if source == "bt_download"
                    else "Resources/bt_download/" + source)
        if entry["bundlePath"] != expected:
            raise ValueError(f"Invalid bundle destination: {entry['bundlePath']}")
        if source != "bt_download" and not (
            source.startswith("licenses/") or source in {
                "THIRD_PARTY_NOTICES.txt", "sbom.spdx.json"
            }
        ):
            raise ValueError(f"Unexpected static runtime file: {source}")
        file = runtime / source
        if not file.resolve().is_relative_to(runtime.resolve()) or not file.is_file():
            raise ValueError(f"Missing or escaping runtime file: {source}")
        if hashlib.sha256(file.read_bytes()).hexdigest() != entry["sha256"]:
            raise ValueError(f"Runtime checksum mismatch: {source}")
        sources.add(source)
    required = {"bt_download", "sbom.spdx.json", "THIRD_PARTY_NOTICES.txt"}
    if not required <= sources or not any(s.startswith("licenses/") for s in sources):
        raise ValueError("Runtime is missing helper, SPDX or dependency licenses")
    actual = set()
    for file in runtime.rglob("*"):
        if file.is_symlink():
            raise ValueError(f"Symlink in static runtime: {file}")
        if file.is_file():
            actual.add(file.relative_to(runtime).as_posix())
    if actual != sources | {"runtime-manifest.json"}:
        raise ValueError("Runtime contains unlisted or missing files")
    if json.loads((runtime / "sbom.spdx.json").read_text())["spdxVersion"] != "SPDX-2.3":
        raise ValueError("Expected SPDX-2.3 metadata")
    if not os.access(runtime / "bt_download", os.X_OK):
        raise ValueError("bt_download is not executable")
    validate_native(runtime / "bt_download")
    return manifest


def embed(runtime: Path, contents: Path, sign_identity=None, hardened=False):
    # Validate everything before replacing any part of a previous build.
    manifest = validate_runtime(runtime)
    contents.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".bt-download-", dir=contents) as tmp:
        staged = Path(tmp)
        for entry in manifest["files"]:
            target = staged / entry["bundlePath"]
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(runtime / entry["source"], target)
        helper = staged / "Helpers/bt_download"
        if sign_identity:
            command = ["/usr/bin/codesign", "--force", "--sign", sign_identity]
            if hardened:
                command += ["--options", "runtime"]
            if sign_identity != "-":
                command.append("--timestamp")
            subprocess.run(command + [str(helper)], check=True)
        for entry in manifest["files"]:
            if entry["source"] == "bt_download":
                entry["sourceSha256"] = entry["sha256"]
                entry["sha256"] = hashlib.sha256(helper.read_bytes()).hexdigest()
        metadata = staged / "Resources/bt_download"
        (metadata / "runtime-manifest.json").write_text(
            json.dumps(manifest, indent=2) + "\n"
        )
        (contents / "Helpers").mkdir(exist_ok=True)
        (contents / "Resources").mkdir(exist_ok=True)
        os.replace(helper, contents / "Helpers/bt_download")
        destination = contents / "Resources/bt_download"
        if destination.exists():
            shutil.rmtree(destination)
        os.replace(metadata, destination)


def main():
    project = Path(os.environ["PROJECT_DIR"])
    runtime = Path(os.environ.get("BT_DOWNLOAD_RUNTIME_DIR") or (
        project.parent / "repos/bt_download/out/install/macos-arm64-release"
    ))
    if not runtime.is_absolute():
        runtime = project.parent / runtime
    if not (runtime / "runtime-manifest.json").is_file():
        raise ValueError(
            f"Missing complete bt_download runtime at {runtime}. "
            "Run VCPKG_ROOT=/path/to/vcpkg ./scripts/build_macos_engine.sh "
            "from the repository root, or set BT_DOWNLOAD_RUNTIME_DIR "
            "to an existing complete runtime."
        )
    contents = Path(os.environ["TARGET_BUILD_DIR"]) / os.environ["CONTENTS_FOLDER_PATH"]
    identity = (os.environ.get("EXPANDED_CODE_SIGN_IDENTITY")
                if os.environ.get("CODE_SIGNING_ALLOWED") != "NO" else None)
    embed(runtime, contents, identity, os.environ.get("ENABLE_HARDENED_RUNTIME") == "YES")
    print(f"Embedded verified arm64 bt_download runtime from {runtime}")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        raise SystemExit(f"error: Cannot embed bt_download: {error}") from error
