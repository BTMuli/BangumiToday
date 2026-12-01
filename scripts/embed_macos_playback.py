"""Verify, stage and sign the pinned macOS playback runtime using stdlib only."""

import argparse
import hashlib
import importlib.util
import json
import os
import re
import shutil
import stat
import subprocess
import tempfile
from pathlib import Path, PurePosixPath

ROOT = Path(__file__).resolve().parents[1]
MPV_BINARY = "Frameworks/Mpv.framework/Versions/A/Mpv"
SHIM_BINARY = "Frameworks/bt_animejanai/libbt_animejanai.dylib"
METADATA = "Resources/bt_animejanai"
MPV_ID = "@rpath/Mpv.framework/Versions/A/Mpv"
SHIM_ID = "@rpath/bt_animejanai/libbt_animejanai.dylib"
LOADS = {"LC_LOAD_DYLIB", "LC_LOAD_WEAK_DYLIB", "LC_REEXPORT_DYLIB",
         "LC_LOAD_UPWARD_DYLIB", "LC_LAZY_LOAD_DYLIB"}


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def relative_path(value):
    if not isinstance(value, str):
        raise ValueError("A relative POSIX path is required")
    path = PurePosixPath(value)
    if (not path.parts or path.is_absolute() or ".." in path.parts
            or "\\" in value or path.as_posix() != value
            or any(ord(c) < 32 for c in value)):
        raise ValueError(f"Unsafe playback path: {value!r}")
    return path


def safe_path(root, value):
    path = root.joinpath(*relative_path(value).parts)
    if not path.resolve().is_relative_to(root.resolve()):
        raise ValueError(f"Playback path escapes its tree: {value}")
    return path


def inventory(root):
    """Inventory physical entries without following framework directory links."""
    files, links = {}, {}
    for directory, dirs, names in os.walk(root, followlinks=False):
        for name in sorted(dirs + names):
            path = Path(directory) / name
            key = path.relative_to(root).as_posix()
            relative_path(key)
            mode = path.lstat().st_mode
            if stat.S_ISLNK(mode):
                target = os.readlink(path)
                if (not target or Path(target).is_absolute() or "\\" in target
                        or not path.resolve(strict=True).is_relative_to(root.resolve())):
                    raise ValueError(f"Escaping or invalid playback symlink: {key}")
                links[key] = target
            elif stat.S_ISREG(mode):
                files[key] = sha256(path)
            elif not stat.S_ISDIR(mode):
                raise ValueError(f"Unsupported playback filesystem entry: {key}")
    return files, links


def tool(*args):
    result = subprocess.run(args, check=True, capture_output=True, text=True)
    return result.stdout


def native_info(path):
    archs = tool("/usr/bin/lipo", "-archs", str(path)).strip().split()
    if "arm64" not in archs:
        raise ValueError(f"Playback native binary lacks arm64: {path}")
    output = tool("/usr/bin/otool", "-arch", "arm64", "-l", str(path))
    record = {"archs": archs, "dependencies": [], "rpaths": [], "id": None}
    minimum = None
    for block in re.split(r"(?m)^Load command \d+\s*$", output)[1:]:
        match = re.search(r"(?m)^\s*cmd (\S+)", block)
        if not match:
            continue
        command = match[1]
        if command in LOADS or command == "LC_ID_DYLIB":
            name = re.search(r"(?m)^\s*name (.+) \(offset \d+\)", block)[1]
            if command == "LC_ID_DYLIB":
                record["id"] = name
            else:
                record["dependencies"].append(name)
        elif command == "LC_RPATH":
            record["rpaths"].append(re.search(
                r"(?m)^\s*path (.+) \(offset \d+\)", block)[1])
        elif command == "LC_BUILD_VERSION":
            if not re.search(r"(?m)^\s*platform (?:1|MACOS)\s*$", block):
                raise ValueError(f"Playback binary is not macOS: {path}")
            minimum = re.search(r"(?m)^\s*minos (\S+)", block)[1]
        elif command == "LC_VERSION_MIN_MACOSX":
            minimum = re.search(r"(?m)^\s*version (\S+)", block)[1]
    if not minimum or not re.fullmatch(r"\d+(?:\.\d+){0,2}", minimum):
        raise ValueError(f"Missing playback deployment target: {path}")
    parts = tuple(map(int, minimum.split(".")))
    version = parts + (0,) * (3 - len(parts))
    if version > (15, 0, 0):
        raise ValueError(f"Playback binary requires macOS {minimum}: {path}")
    record["minimum"] = version
    return record


def system_path(value):
    return (value.startswith(("/System/Library/", "/usr/lib/"))
            and ".." not in PurePosixPath(value).parts)


def validate_source_record(record, repo=ROOT):
    overlay = repo / "macos/playback/mpv"
    lock = json.loads((overlay / "source.lock.json").read_text(encoding="utf-8"))
    if (record.get("schemaVersion") != 1
            or record.get("kind") != "bangumi-macos-playback-runtime"
            or record.get("architecture") != "arm64"
            or record.get("minimumMacOS") != "15.0"
            or record.get("shimABI") != 1
            or record.get("mpvVersion") != lock["version"]
            or record.get("mpvRevision") != lock["revision"]):
        raise ValueError("Playback runtime pin, architecture or ABI differs")
    expected = {name: sha256(overlay / name) for name in (
        "source.lock.json", "apply_overlay.py", "vf_bt_animejanai.c")}
    if record.get("overlay") != expected or record.get("abiHeaderSha256") != sha256(
            repo / "macos/playback/inference/aji_macos.h"):
        raise ValueError("Playback overlay or ABI changed; rebuild the native runtime")
    if not record.get("sdkProvenance"):
        raise ValueError("Playback SDK provenance is missing")


def framework_records(record):
    result, paths, identifiers = [], set(), set()
    for item in record.get("frameworkDependencies", []):
        bundle = str(relative_path(item["bundlePath"]))
        binary = str(relative_path(item["binaryPath"]))
        parts = PurePosixPath(bundle).parts
        identifier = item["installName"]
        if (len(parts) != 2 or parts[0] != "dependencies"
                or not parts[1].endswith(".framework")
                or not binary.startswith(bundle + "/")
                or not identifier.startswith("@rpath/")):
            raise ValueError("Invalid playback framework mapping")
        relative_path(identifier[len("@rpath/"):])
        if bundle in paths or identifier in identifiers:
            raise ValueError("Duplicate playback framework mapping")
        paths.add(bundle)
        identifiers.add(identifier)
        result.append(item)
    return result


def validate_binaries(root, record, *, embedded=False):
    frameworks = framework_records(record)
    binaries = [(MPV_BINARY if embedded else "libmpv.2.dylib", MPV_ID, True),
                (SHIM_BINARY if embedded else "libbt_animejanai.dylib", SHIM_ID, True)]
    for item in frameworks:
        path = item["binaryPath"]
        if embedded:
            path = "Frameworks/" + path[len("dependencies/"):]
        binaries.append((path, item["installName"], False))
    allowed = {identifier for _, identifier, _ in binaries}
    for name, identifier, thin in binaries:
        path = safe_path(root, name)
        info = native_info(path)
        if info["id"] != identifier or (thin and info["archs"] != ["arm64"]):
            raise ValueError(f"Unexpected playback install ID or architecture: {name}")
        if thin and info["minimum"] != (15, 0, 0):
            raise ValueError(f"Playback core must target macOS 15: {name}")
        for dependency in info["dependencies"]:
            if not system_path(dependency) and dependency not in allowed:
                raise ValueError(f"Unlisted playback dependency in {name}: {dependency}")
        for rpath in info["rpaths"]:
            if not (rpath == "@loader_path" or rpath.startswith("@loader_path/")
                    or rpath == "@executable_path" or rpath.startswith("@executable_path/")
                    or system_path(rpath)):
                raise ValueError(f"Nonportable playback search path: {rpath}")


def validate_runtime(runtime, repo=ROOT):
    if runtime.is_symlink() or not runtime.is_dir():
        raise ValueError(f"Missing regular playback runtime directory: {runtime}")
    record = json.loads((runtime / "manifest.json").read_text(encoding="utf-8"))
    validate_source_record(record, repo)
    expected = record["files"]
    links = record.get("symlinks", {})
    if not isinstance(expected, dict) or not isinstance(links, dict):
        raise ValueError("Playback runtime requires file and symlink inventories")
    for name in (*expected, *links):
        relative_path(name)
    files, actual_links = inventory(runtime)
    files.pop("manifest.json", None)
    if files != expected or actual_links != links:
        raise ValueError("Playback runtime has missing, unlisted or changed files/links")
    required = {"libmpv.2.dylib", "libbt_animejanai.dylib", "sdk-manifest.json"}
    if not required <= expected.keys():
        raise ValueError("Playback runtime is incomplete")
    if sha256(runtime / "sdk-manifest.json") != record["sdkManifestSha256"]:
        raise ValueError("Playback SDK manifest hash differs")
    sdk = json.loads((runtime / "sdk-manifest.json").read_text(encoding="utf-8"))
    if sdk.get("schemaVersion") != 1 or sdk.get("provenance") != record["sdkProvenance"]:
        raise ValueError("Playback SDK provenance differs")
    frameworks = framework_records(record)
    mapped = {item["bundlePath"] for item in frameworks}
    for item in frameworks:
        if expected.get(item["binaryPath"]) != item["sha256"]:
            raise ValueError("Playback framework hash differs from its inventory")
    for name in (*expected, *links):
        if name in required:
            continue
        if name.startswith("licenses/") and name in expected:
            continue
        if not any(name.startswith(bundle + "/") for bundle in mapped):
            raise ValueError(f"Unexpected playback packet entry: {name}")
    validate_binaries(runtime, record)
    return record


def validate_models(models, repo=ROOT):
    if models.is_symlink() or not models.is_dir():
        raise ValueError("Prepared Core ML models must be a regular directory")
    spec = importlib.util.spec_from_file_location(
        "bt_coreml_preparation", repo / "scripts/prepare_macos_animejanai.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    lock = json.loads((repo / "windows/playback/inference/dependencies.lock.json")
                      .read_text(encoding="utf-8"))
    return module.verify_prepared(models, lock)


def sign(path, identity, hardened):
    command = ["/usr/bin/codesign", "--force", "--sign", identity]
    if hardened:
        command += ["--options", "runtime"]
    if identity != "-":
        command.append("--timestamp")
    subprocess.run(command + [str(path)], check=True)


def remove(path):
    if path.is_symlink() or path.is_file():
        path.unlink()
    elif path.exists():
        shutil.rmtree(path)


def replace_group(staged, contents, names):
    """Roll back every installed tree if any destination replacement fails."""
    history = []
    try:
        for index, name in enumerate(names):
            target = safe_path(contents, name)
            target.parent.mkdir(parents=True, exist_ok=True)
            backup = staged / "rollback" / str(index)
            backup.parent.mkdir(exist_ok=True)
            if target.exists() or target.is_symlink():
                os.replace(target, backup)
            history.append((target, backup))
            os.replace(staged / name, target)
    except BaseException:
        for target, backup in reversed(history):
            remove(target)
            if backup.exists() or backup.is_symlink():
                os.replace(backup, target)
        raise


def embed(runtime, models, contents, identity="-", hardened=False, repo=ROOT):
    record = validate_runtime(runtime, repo)
    validate_models(models, repo)
    existing = safe_path(contents, "Frameworks/Mpv.framework")
    if not existing.is_dir() or existing.is_symlink():
        raise ValueError("CocoaPods must embed Mpv.framework before the playback phase")
    inventory(existing)
    with tempfile.TemporaryDirectory(prefix=".bt-playback-", dir=contents) as temporary:
        staged = Path(temporary)
        mpv = staged / "Frameworks/Mpv.framework"
        shutil.copytree(existing, mpv, symlinks=True)
        shutil.copy2(runtime / "libmpv.2.dylib", staged / MPV_BINARY)
        shim = staged / SHIM_BINARY
        shim.parent.mkdir(parents=True)
        shutil.copy2(runtime / "libbt_animejanai.dylib", shim)
        trees = ["Frameworks/Mpv.framework", "Frameworks/bt_animejanai"]
        for item in framework_records(record):
            target = "Frameworks/" + item["bundlePath"][len("dependencies/"):]
            shutil.copytree(runtime / item["bundlePath"], staged / target, symlinks=True)
            trees.append(target)
        metadata = staged / METADATA
        metadata.mkdir(parents=True)
        shutil.copytree(models, metadata / "models")
        if (runtime / "licenses").is_dir():
            shutil.copytree(runtime / "licenses", metadata / "licenses")
        shutil.copy2(runtime / "sdk-manifest.json", metadata / "sdk-manifest.json")
        # Recheck copied bytes before signing changes the native files/resources.
        for name, expected in record["files"].items():
            destination = (MPV_BINARY if name == "libmpv.2.dylib" else
                           SHIM_BINARY if name == "libbt_animejanai.dylib" else
                           METADATA + "/sdk-manifest.json" if name == "sdk-manifest.json" else
                           METADATA + "/" + name if name.startswith("licenses/") else
                           "Frameworks/" + name[len("dependencies/"):])
            if sha256(safe_path(staged, destination)) != expected:
                raise ValueError(f"Playback source changed during embedding: {name}")
        validate_models(metadata / "models", repo)
        # Nested bundles first, then the standalone shim, then Mpv itself.
        frameworks = [p for p in (staged / "Frameworks").rglob("*.framework")
                      if p != mpv and not p.is_symlink()]
        for framework in sorted(frameworks, key=lambda p: len(p.parts), reverse=True):
            sign(framework, identity or "-", hardened)
        sign(shim, identity or "-", hardened)
        sign(mpv, identity or "-", hardened)
        files, links = {}, {}
        for name in trees:
            tree_files, tree_links = inventory(staged / name)
            files.update({name + "/" + key: value for key, value in tree_files.items()})
            links.update({name + "/" + key: value for key, value in tree_links.items()})
        final = {"schemaVersion": 1, "architecture": "arm64", "minimumMacOS": "15.0",
                 "modelsManifestSha256": sha256(metadata / "models/manifest.json"),
                 "source": record, "symlinks": links,
                 "files": [{"bundlePath": name, "sha256": digest,
                            "bytes": (staged / name).stat().st_size}
                           for name, digest in sorted(files.items())]}
        (metadata / "runtime-manifest.json").write_text(
            json.dumps(final, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        validate_embedded(staged, repo, verify_signatures=False)
        replace_group(staged, contents, trees + [METADATA])
    return final


def validate_embedded(contents, repo=ROOT, verify_signatures=True):
    metadata = contents / METADATA
    manifest = metadata / "runtime-manifest.json"
    shim = contents / SHIM_BINARY
    if (not metadata.exists() and not metadata.is_symlink()
            and not shim.parent.exists() and not shim.parent.is_symlink()):
        return None
    if not manifest.is_file() or manifest.is_symlink() or not shim.is_file():
        raise ValueError("Partial embedded Core ML playback runtime")
    record = json.loads(manifest.read_text(encoding="utf-8"))
    if (record.get("schemaVersion") != 1 or record.get("architecture") != "arm64"
            or record.get("minimumMacOS") != "15.0"):
        raise ValueError("Unsupported embedded playback manifest")
    source = record["source"]
    validate_source_record(source, repo)
    validate_models(metadata / "models", repo)
    metadata_files, metadata_links = inventory(metadata)
    model_files, model_links = inventory(metadata / "models")
    licenses = {name: digest for name, digest in source["files"].items()
                if name.startswith("licenses/")}
    expected_metadata = {"models/" + name for name in model_files} | {
        "runtime-manifest.json", "sdk-manifest.json"} | set(licenses)
    if metadata_links or model_links or set(metadata_files) != expected_metadata:
        raise ValueError("Unlisted files or links in playback metadata")
    if any(metadata_files.get(name) != digest for name, digest in licenses.items()):
        raise ValueError("Embedded playback license changed")
    if sha256(metadata / "models/manifest.json") != record["modelsManifestSha256"]:
        raise ValueError("Embedded Core ML model manifest changed")
    if sha256(metadata / "sdk-manifest.json") != source["sdkManifestSha256"]:
        raise ValueError("Embedded playback SDK manifest changed")
    trees = ["Frameworks/Mpv.framework", "Frameworks/bt_animejanai"] + [
        "Frameworks/" + item["bundlePath"][len("dependencies/"):]
        for item in framework_records(source)]
    actual, links = {}, {}
    for tree in trees:
        directory = safe_path(contents, tree)
        if not directory.is_dir() or directory.is_symlink():
            raise ValueError(f"Missing embedded playback tree: {tree}")
        tree_files, tree_links = inventory(directory)
        actual.update({tree + "/" + key: value for key, value in tree_files.items()})
        links.update({tree + "/" + key: value for key, value in tree_links.items()})
    expected = {}
    for entry in record["files"]:
        name = str(relative_path(entry["bundlePath"]))
        if name in expected:
            raise ValueError("Duplicate embedded playback file")
        path = safe_path(contents, name)
        if not path.is_file() or path.is_symlink() or path.stat().st_size != entry["bytes"]:
            raise ValueError(f"Missing or resized embedded playback file: {name}")
        expected[name] = entry["sha256"]
    if actual != expected or links != record.get("symlinks", {}):
        raise ValueError("Embedded playback files or links changed after signing")
    validate_binaries(contents, source, embedded=True)
    if verify_signatures:
        for tree in trees:
            path = contents / (SHIM_BINARY if tree == "Frameworks/bt_animejanai" else tree)
            tool("/usr/bin/codesign", "--verify", "--strict", str(path))
    return record


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--validate-inputs", action="store_true")
    parser.add_argument("--runtime", type=Path)
    parser.add_argument("--models", type=Path)
    args = parser.parse_args()
    runtime_value = args.runtime or os.environ.get("BT_PLAYBACK_RUNTIME_DIR")
    models_value = args.models or os.environ.get("BT_COREML_MODELS_DIR")
    runtime = Path(runtime_value or ROOT / ".dart_tool/playback_macos/build/runtime")
    models = Path(models_value or ROOT / ".dart_tool/macos_animejanai/models")
    runtime = runtime if runtime.is_absolute() else ROOT / runtime
    models = models if models.is_absolute() else ROOT / models
    if not runtime.exists() and not runtime_value and not models_value:
        print("No optional macOS playback runtime; keeping ordinary playback")
        return
    if args.validate_inputs:
        validate_runtime(runtime)
        validate_models(models)
        print(f"Verified macOS playback inputs: {runtime}")
        return
    products = os.environ.get("BUILT_PRODUCTS_DIR") or os.environ.get("TARGET_BUILD_DIR")
    if not products:
        raise ValueError("BUILT_PRODUCTS_DIR is required for playback embedding")
    contents = Path(products) / os.environ["CONTENTS_FOLDER_PATH"]
    identity = os.environ.get("EXPANDED_CODE_SIGN_IDENTITY") or "-"
    embed(runtime, models, contents, identity,
          os.environ.get("ENABLE_HARDENED_RUNTIME") == "YES")
    print(f"Embedded verified arm64 Core ML playback runtime from {runtime}")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, TypeError, subprocess.CalledProcessError) as error:
        raise SystemExit(f"error: Cannot embed macOS playback: {error}") from error
