#!/usr/bin/env bash
# Build only the fixed native playback runtime. Never builds or starts Flutter.
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: ./scripts/build_macos_playback.sh [options]

  --mpv-source DIR       Existing git checkout containing the pinned mpv commit
  --mpv-archive FILE     Exact fixed archive, as an alternative to a checkout
  --sdk-prefix DIR       Inventoried framework or static FFmpeg/libass SDK
  --sdk-manifest FILE    SDK provenance + complete SHA-256 file inventory
  --output-dir DIR       New/empty output directory (default: .dart_tool/playback_macos/build)
  --jobs N              Native compilation parallelism (default: 4)
  --prepare-only        Export fixed mpv + apply overlay, without a build or SDK
  --help                Show this help

This build performs no downloads. prepare_macos_playback_sdk.py can prepare the
fixed framework SDK beforehand. The mpv commit is fixed in
macos/playback/mpv/source.lock.json; changing HEAD or the source pin is not a
build-time override. The script uses git archive of that exact commit and does
not modify the checkout. Required SDK packages: libavcodec, libavfilter,
libavformat, libavutil, libswresample, libswscale, libass and uchardet. Their transitive
libraries, headers, .pc files, notices and source provenance must be in
the SDK prefix and its manifest; ambient Homebrew dependencies are not used.

SDK manifest JSON:
  {"schemaVersion":1,"provenance":"<source revisions/build recipe>",
   "files":{"include/...":"<sha256>","lib/...":"<sha256>",...}}
Every regular file must be listed; symbolic links must resolve inside the SDK.
The manifest itself must be outside the SDK. Use the same prefix path recorded
by its pkg-config files, or provide a correctly relocated SDK.

Requires native Apple Silicon macOS, Xcode, Python 3, Meson, Ninja, pkg-config
and CMake. Output runtime/libmpv.2.dylib has the Mpv.framework install name;
runtime/libbt_animejanai.dylib is the dynamically loaded Core ML bridge.
runtime/manifest.json records the fixed source, overlay, SDK and binary hashes.
Dynamic dependencies must be system libraries or exact inventoried frameworks;
the latter are copied in full to runtime/dependencies for subsequent embedding.
Installing into the app and final nested signing are handled separately. A
successful native build does not imply models exist or playback is validated.
USAGE
}

fail() { echo "error: $*" >&2; exit 1; }
value() { [[ "$#" -ge 2 && -n "$2" && "$2" != --* ]] || fail "Missing value for $1"; }
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_dir="$(cd "$script_dir/.." && pwd)"
source_dir=''
source_archive=''
sdk_prefix=''
sdk_manifest=''
output_dir="$repo_dir/.dart_tool/playback_macos/build"
jobs=4
prepare_only=false
while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --mpv-source) value "$@"; source_dir="$2"; shift 2 ;;
    --mpv-archive) value "$@"; source_archive="$2"; shift 2 ;;
    --sdk-prefix) value "$@"; sdk_prefix="$2"; shift 2 ;;
    --sdk-manifest) value "$@"; sdk_manifest="$2"; shift 2 ;;
    --output-dir) value "$@"; output_dir="$2"; shift 2 ;;
    --jobs) value "$@"; jobs="$2"; shift 2 ;;
    --prepare-only) prepare_only=true; shift ;;
    *) fail "Unknown argument: $1; use --help" ;;
  esac
done
[[ "$jobs" =~ ^[1-9][0-9]?$ && "$jobs" -le 64 ]] || fail '--jobs must be 1..64'
[[ ( -n "$source_dir" && -z "$source_archive" ) || ( -z "$source_dir" && -n "$source_archive" ) ]] ||
  fail 'Provide exactly one of --mpv-source or --mpv-archive'
[[ "$(uname -s)" == Darwin && "$(uname -m)" == arm64 ]] ||
  fail 'Run natively on Apple Silicon macOS with Xcode, not through Rosetta'
for tool in python3 git tar xcrun; do
  command -v "$tool" >/dev/null || fail "Required tool not found: $tool"
done
absolute_path() {
  python3 -c 'from pathlib import Path; import sys; print(Path(sys.argv[1]).resolve())' "$1"
}
output_dir="$(absolute_path "$output_dir")"
lock="$repo_dir/macos/playback/mpv/source.lock.json"
revision="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["revision"])' "$lock")"
if [[ -n "$source_dir" ]]; then
  source_dir="$(absolute_path "$source_dir")"
  git -C "$source_dir" cat-file -e "$revision^{commit}" 2>/dev/null ||
    fail "The checkout does not contain the fixed mpv commit $revision"
else
  source_archive="$(absolute_path "$source_archive")"
  python3 - "$lock" "$source_archive" <<'PYARCHIVE'
import hashlib,json,sys
from pathlib import Path
if hashlib.sha256(Path(sys.argv[2]).read_bytes()).hexdigest() != json.loads(Path(sys.argv[1]).read_text())["archiveSha256"]:
    raise SystemExit("error: Source archive does not match the fixed mpv archive hash")
PYARCHIVE
fi
[[ ! -e "$output_dir" || ( -d "$output_dir" && -z "$(ls -A "$output_dir")" ) ]] ||
  fail 'Output must be a new or empty directory; existing build outputs are never deleted'

if [[ "$prepare_only" == false ]]; then
  [[ -n "$sdk_prefix" && -n "$sdk_manifest" ]] ||
    fail 'A complete existing SDK and --sdk-manifest are required; no SDK is downloaded'
  for tool in meson ninja pkg-config cmake otool lipo install_name_tool; do
    command -v "$tool" >/dev/null || fail "Required tool not found: $tool"
  done
  sdk_prefix="$(absolute_path "$sdk_prefix")"
  sdk_manifest="$(absolute_path "$sdk_manifest")"
  prefer_static=true
  if [[ "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("linkage", "static"))' "$sdk_manifest")" == frameworks ]]; then
    prefer_static=false
  fi
  python3 - "$sdk_prefix" "$sdk_manifest" "$repo_dir/macos/playback/mpv/sdk.lock.json" <<'PY'
import hashlib
import json
import sys
from pathlib import Path

root, manifest, lock = (Path(x).resolve() for x in sys.argv[1:])
try:
    if not root.is_dir() or manifest.is_relative_to(root):
        raise ValueError("SDK must exist and its manifest must be outside it")
    value = json.loads(manifest.read_text())
    if value.get("schemaVersion") != 1 or not value.get("provenance"):
        raise ValueError("SDK manifest requires schemaVersion=1 and provenance")
    if value.get("linkage") == "frameworks" and value.get("sourceLockSha256") != hashlib.sha256(lock.read_bytes()).hexdigest():
        raise ValueError("Fixed SDK lock changed; run prepare_macos_playback_sdk.py into a new SDK directory and provide its manifest. Existing SDK files are not modified.")
    files = value["files"]
    actual = set()
    for path in root.rglob("*"):
        resolved = path.resolve(strict=True)
        if not resolved.is_relative_to(root):
            raise ValueError(f"SDK symlink escapes its prefix: {path}")
        if not path.is_file():
            continue
        name = path.relative_to(root).as_posix()
        actual.add(name)
        digest = hashlib.sha256(path.read_bytes()).hexdigest()
        if files.get(name) != digest:
            raise ValueError(f"SDK file missing from manifest or hash differs: {name}")
    if actual != set(files):
        raise ValueError("SDK manifest contains missing or non-file paths")
    if not actual:
        raise ValueError("SDK inventory is empty")
except (OSError, ValueError, KeyError, TypeError) as error:
    raise SystemExit(f"error: {error}") from None
PY
  # Restrict discovery to the explicitly inventoried SDK; auto optional packages
  # and Meson subproject downloads are disabled below.
  export PKG_CONFIG_PATH=''
  export PKG_CONFIG_LIBDIR="$sdk_prefix/lib/pkgconfig:$sdk_prefix/share/pkgconfig"
  for package in libavcodec libavfilter libavformat libavutil libswresample libswscale libass uchardet; do
    pkg-config --exists "$package" || fail "SDK is missing pkg-config package: $package"
    pc_dir="$(pkg-config --variable=pcfiledir "$package")"
    [[ "$pc_dir" == "$sdk_prefix/"* ]] || fail "Package resolved outside SDK: $package"
    # The link check below also rejects accidental shared/non-system libraries.
    pkg-config --static --libs "$package" >/dev/null || fail "Incomplete SDK closure: $package"
  done
fi

mkdir -p "$output_dir/source"
if [[ -n "$source_dir" ]]; then
  git -C "$source_dir" archive "$revision" | tar -x -C "$output_dir/source"
else
  tar -xf "$source_archive" --strip-components 1 -C "$output_dir/source"
fi
PYTHONDONTWRITEBYTECODE=1 python3 "$repo_dir/macos/playback/mpv/apply_overlay.py" "$output_dir/source"
if [[ "$prepare_only" == true ]]; then
  echo "Prepared fixed mpv source overlay only: $output_dir/source"
  exit 0
fi

export MACOSX_DEPLOYMENT_TARGET=15.0
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
export CC="$(xcrun --find clang)"
export OBJC="$CC"
export CXX="$(xcrun --find clang++)"
export CFLAGS="-arch arm64 -mmacosx-version-min=15.0 -isysroot \"$SDKROOT\""
export OBJCFLAGS="$CFLAGS"
export LDFLAGS="$CFLAGS"
meson setup "$output_dir/mpv-build" "$output_dir/source" \
  --prefix="$output_dir/install" --buildtype=release --wrap-mode=nodownload \
  -Dauto_features=disabled -Dprefer_static="$prefer_static" -Dgpl=false -Dcplayer=false \
  -Dlibmpv=true -Dbuild-date=false -Dtests=false -Dta-leak-report=false \
  -Diconv=enabled -Duchardet=enabled -Dzlib=enabled \
  -Dcoreaudio=enabled -Dcocoa=enabled -Dgl=enabled \
  -Dplain-gl=enabled -Dgl-cocoa=enabled -Dvideotoolbox-gl=enabled \
  -Dswift-build=disabled -Dmanpage-build=disabled
meson compile -C "$output_dir/mpv-build" -j "$jobs"
meson install -C "$output_dir/mpv-build"
cmake -S "$repo_dir/macos/playback/inference" -B "$output_dir/shim-build" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 -DCMAKE_OSX_SYSROOT="$SDKROOT" \
  -DCMAKE_INSTALL_PREFIX="$output_dir/install"
cmake --build "$output_dir/shim-build" --parallel "$jobs"
cmake --install "$output_dir/shim-build"
mkdir -p "$output_dir/runtime"
cp -L "$output_dir/install/lib/libmpv.2.dylib" "$output_dir/runtime/libmpv.2.dylib"
cp -L "$output_dir/install/lib/libbt_animejanai.dylib" "$output_dir/runtime/libbt_animejanai.dylib"
install_name_tool -id '@rpath/Mpv.framework/Versions/A/Mpv' "$output_dir/runtime/libmpv.2.dylib"
install_name_tool -id '@rpath/bt_animejanai/libbt_animejanai.dylib' "$output_dir/runtime/libbt_animejanai.dylib"
python3 - "$repo_dir" "$output_dir" "$sdk_prefix" "$sdk_manifest" <<'PY'
import hashlib
import json
import re
import shutil
import subprocess
import sys
from pathlib import Path

repo, output, sdk, sdk_manifest = map(Path, sys.argv[1:])
runtime = output / "runtime"
def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()

try:
    sdk_record = json.loads(sdk_manifest.read_text())
    frameworks = []
    allowed = set()
    for entry in sdk_record.get("frameworkDependencies", []):
        origin = sdk / entry["bundlePath"]
        name = origin.name
        relative = f"dependencies/{name}"
        shutil.copytree(origin, runtime / relative, symlinks=True)
        binary = f"{relative}/Versions/A/{name.removesuffix('.framework')}"
        if sha(runtime / binary) != entry["sha256"]:
            raise ValueError(f"SDK framework binary checksum differs: {name}")
        allowed.add(entry["installName"])
        frameworks.append({"installName": entry["installName"],
                           "bundlePath": relative, "binaryPath": binary,
                           "sha256": entry["sha256"]})
    libraries = [(path, True) for path in runtime.glob("*.dylib")]
    libraries += [(runtime / entry["binaryPath"], False) for entry in frameworks]
    for path, newly_built in libraries:
        if subprocess.check_output(["lipo", "-archs", str(path)], text=True).strip() != "arm64":
            if newly_built or "arm64" not in subprocess.check_output(["lipo", "-archs", str(path)], text=True).split():
                raise ValueError(f"Library is missing the arm64 architecture: {path.name}")
        lines = subprocess.check_output(["otool", "-arch", "arm64", "-L", str(path)], text=True).splitlines()
        # Header + install ID precede the dynamically loaded dependencies.
        for line in lines[2:]:
            dep = line.strip().split(" (", 1)[0]
            if not dep.startswith(("/System/Library/", "/usr/lib/")) and dep not in allowed:
                raise ValueError(f"Non-system dynamic dependency in {path.name}: {dep}")
        load_commands = subprocess.check_output(["otool", "-arch", "arm64", "-l", str(path)], text=True)
        for rpath in re.findall(r"cmd LC_RPATH\n.*?path (.*?) \(offset", load_commands, re.S):
            if not rpath.startswith(("@loader_path", "@executable_path", "/usr/lib")):
                raise ValueError(f"Nonportable rpath in {path.name}: {rpath}")
        if newly_built:
            targets = re.findall(r"\bminos\s+(\d+(?:\.\d+)*)", load_commands)
            if not targets or any(tuple(map(int, value.split('.'))) + (0,) * (3 - len(value.split('.'))) > (15, 0, 0) for value in targets):
                raise ValueError(f"New native library requires a system newer than macOS 15: {path.name}")
    overlay = repo / "macos/playback/mpv"
    lock = json.loads((overlay / "source.lock.json").read_text())
    record = {
        "schemaVersion": 1, "kind": "bangumi-macos-playback-runtime",
        "architecture": "arm64", "minimumMacOS": "15.0", "shimABI": 1,
        "mpvVersion": lock["version"], "mpvRevision": lock["revision"],
        "sdkProvenance": sdk_record["provenance"],
        "sdkManifestSha256": sha(sdk_manifest),
        "overlay": {name: sha(overlay / name) for name in
                    ("source.lock.json", "apply_overlay.py", "vf_bt_animejanai.c")},
        "abiHeaderSha256": sha(repo / "macos/playback/inference/aji_macos.h"),
        "frameworkDependencies": frameworks,
    }
    shutil.copyfile(sdk_manifest, runtime / "sdk-manifest.json")
    if (sdk / "share/licenses").exists():
        shutil.copytree(sdk / "share/licenses", runtime / "licenses")
    record["files"] = {path.relative_to(runtime).as_posix(): sha(path)
                       for path in sorted(runtime.rglob("*"))
                       if path.is_file() and not path.is_symlink()}
    record["symlinks"] = {path.relative_to(runtime).as_posix(): str(path.readlink())
                          for path in sorted(runtime.rglob("*")) if path.is_symlink()}
    (runtime / "manifest.json").write_text(json.dumps(record, indent=2) + "\n")
except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
    raise SystemExit(f"error: Native runtime is not portable: {error}") from None
PY
echo "Built native playback runtime only: $output_dir/runtime"
