#!/usr/bin/env bash
# Build an arm64 app and Release DMG. Developer ID signing and notarization are separate.
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: VCPKG_ROOT=/path/to/vcpkg ./scripts/build_macos.sh [options]

  --debug                       Build Debug instead of Release
  --release                     Build Release and package a DMG (default)
  --no-dmg                      Skip DMG packaging (Debug always skips it)
  --install                     Install the verified Release app locally
  --runtime-dir DIR             Reuse a complete engine runtime; do not build it
  --skip-engine                 Reuse BT_DOWNLOAD_RUNTIME_DIR or the default runtime
  --dart-define-from-file FILE  Use this JSON config (default: .dart-define.json)
  --manifest FILE               Write the verified bundle inventory outside the app
  --playback-runtime-dir DIR   Use a prepared AnimeJaNai native playback runtime
  --coreml-models-dir DIR      Use the verified four Core ML model packages
  --help                        Show this help

Requires native arm64 macOS, Xcode, Flutter 3.49.0-0.2.pre beta / bundled Dart,
and a locked pub dependency graph. The default engine build uses the fixed
macos-arm64-release preset with engine tests disabled. Setting
BT_DOWNLOAD_RUNTIME_DIR also selects an existing runtime without rebuilding it.
The script owns LD_RUNPATH_SEARCH_PATHS to keep the bundle portable; unset any
custom FLUTTER_XCODE_LD_RUNPATH_SEARCH_PATHS before invoking it.

The resulting app uses the project's local signing settings. Release mode alone
does not make a Developer ID signed, notarized distribution. This script neither
uploads the app nor launches it.
USAGE
}

fail() {
  echo "error: $*" >&2
  exit 1
}

need_value() {
  [[ "$#" -ge 2 && -n "$2" && "$2" != --* ]] ||
    fail "Missing value for $1; use --help for usage."
}

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_dir="$(cd "$script_dir/.." && pwd)"
mode=release
package_dmg=true
install_app=false
skip_engine=false
runtime_dir="${BT_DOWNLOAD_RUNTIME_DIR:-}"
[[ -z "$runtime_dir" ]] || skip_engine=true
define_file="$repo_dir/.dart-define.json"
manifest_file=''
playback_runtime="${BT_PLAYBACK_RUNTIME_DIR:-}"
coreml_models="${BT_COREML_MODELS_DIR:-}"

while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --debug) mode=debug; shift ;;
    --release) mode=release; shift ;;
    --no-dmg) package_dmg=false; shift ;;
    --install) install_app=true; shift ;;
    --runtime-dir)
      need_value "$@"
      runtime_dir="$2"
      skip_engine=true
      shift 2
      ;;
    --skip-engine) skip_engine=true; shift ;;
    --dart-define-from-file)
      need_value "$@"
      define_file="$2"
      shift 2
      ;;
    --manifest)
      need_value "$@"
      manifest_file="$2"
      shift 2
      ;;
    --playback-runtime-dir)
      need_value "$@"
      playback_runtime="$2"
      shift 2
      ;;
    --coreml-models-dir)
      need_value "$@"
      coreml_models="$2"
      shift 2
      ;;
    *) fail "Unknown argument: $1; use --help for usage." ;;
  esac
done

[[ "$install_app" == false || "$mode" == release ]] ||
  fail '--install requires a Release build.'
[[ "$(uname -s)" == Darwin && "$(uname -m)" == arm64 ]] ||
  fail 'Run this script natively on Apple Silicon macOS (not through Rosetta).'
for required_tool in flutter python3 xcrun; do
  command -v "$required_tool" >/dev/null ||
    fail "Required tool not found: $required_tool"
done
xcrun --find clang >/dev/null || fail 'Select a complete Xcode toolchain first.'
[[ -f "$script_dir/verify_macos_bundle.sh" ]] ||
  fail 'Missing scripts/verify_macos_bundle.sh; restore the complete checkout.'

absolute_path() {
  python3 -c 'from pathlib import Path; import sys; print(Path(sys.argv[1]).resolve())' "$1"
}

# Resolve explicit paths relative to the caller, before changing directories.
define_file="$(absolute_path "$define_file")"
if [[ -z "$runtime_dir" ]]; then
  runtime_dir="$repo_dir/repos/bt_download/out/install/macos-arm64-release"
else
  runtime_dir="$(absolute_path "$runtime_dir")"
fi
if [[ -n "$manifest_file" ]]; then
  manifest_file="$(absolute_path "$manifest_file")"
fi
if [[ -n "$playback_runtime" ]]; then
  export BT_PLAYBACK_RUNTIME_DIR="$(absolute_path "$playback_runtime")"
fi
if [[ -n "$coreml_models" ]]; then
  export BT_COREML_MODELS_DIR="$(absolute_path "$coreml_models")"
fi
[[ -f "$define_file" ]] ||
  fail "Missing app config: $define_file. Create the ignored .dart-define.json with BANGUMI_APP_ID and BANGUMI_APP_SECRET."
python3 - "$define_file" <<'PY'
import json
import sys
from pathlib import Path

try:
    config = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
    if not isinstance(config, dict) or any(
        not isinstance(config.get(key), str) or not config[key].strip()
        for key in ("BANGUMI_APP_ID", "BANGUMI_APP_SECRET")
    ):
        raise ValueError("Required fields must be nonempty strings")
except (OSError, ValueError):
    # Do not echo config values or JSON parser excerpts containing credentials.
    raise SystemExit("error: Invalid app config; provide valid JSON with "
                     "BANGUMI_APP_ID and BANGUMI_APP_SECRET strings.") from None
PY

cd "$repo_dir"
# Flutter forwards FLUTTER_XCODE_* as xcodebuild command-line settings. Avoid
# inheriting CocoaPods' developer-toolchain rpath before the final Xcode signing.
# The verifier still rejects any extra absolute rpaths injected by Xcode/SwiftPM.
portable_rpaths='@executable_path/../Frameworks @loader_path/Frameworks /usr/lib/swift'
if [[ -n "${FLUTTER_XCODE_LD_RUNPATH_SEARCH_PATHS:-}" &&
      "$FLUTTER_XCODE_LD_RUNPATH_SEARCH_PATHS" != "$portable_rpaths" ]]; then
  fail 'Unset FLUTTER_XCODE_LD_RUNPATH_SEARCH_PATHS; this script configures the portable bundle search paths.'
fi
export FLUTTER_XCODE_LD_RUNPATH_SEARCH_PATHS="$portable_rpaths"
# Keep the SDK aligned with Windows, pinned for the ANGLE multi-engine crash.
# https://github.com/flutter/flutter/issues/197347
# https://issues.angleproject.org/issues/587081198
sdk_version="$(flutter --version --machine)"
printf '%s\n' "$sdk_version" | python3 -c '
import json, sys
version = json.load(sys.stdin)
if (version.get("frameworkVersion") != "3.49.0-0.2.pre"
        or version.get("channel") != "beta"
        or version.get("dartSdkVersion") != "3.14.0 (build 3.14.0-211.1.beta)"):
    raise SystemExit("error: Use Flutter 3.49.0-0.2.pre beta with its bundled Dart SDK.")
'

if [[ "$skip_engine" == false ]]; then
  echo 'Building the pinned macOS arm64 Release download engine...'
  "$script_dir/build_macos_engine.sh"
else
  echo "Reusing download engine runtime: $runtime_dir"
fi

# Validate a reused runtime before pub resolution or a lengthy Flutter build.
PYTHONDONTWRITEBYTECODE=1 python3 - "$script_dir" "$runtime_dir" <<'PY'
import sys
from pathlib import Path

sys.path.insert(0, sys.argv[1])
from embed_macos_engine import validate_runtime

try:
    validate_runtime(Path(sys.argv[2]))
except Exception as error:
    raise SystemExit(f"error: Invalid engine runtime: {error}") from None
PY
export BT_DOWNLOAD_RUNTIME_DIR="$runtime_dir"

# Verify optional AI resources before Flutter starts a complete app build.
PYTHONDONTWRITEBYTECODE=1 python3 "$script_dir/embed_macos_playback.py" \
  --validate-inputs

echo 'Resolving the locked Flutter dependencies...'
flutter pub get --enforce-lockfile
echo "Building the local macOS arm64 app ($mode)..."
flutter build macos "--$mode" --no-pub "--dart-define-from-file=$define_file"

configuration=Release
[[ "$mode" != debug ]] || configuration=Debug
app_filename_file="$repo_dir/macos/Flutter/ephemeral/.app_filename"
[[ -f "$app_filename_file" ]] ||
  fail 'Xcode did not write the app filename; inspect the Flutter build output.'
app_filename="$(cat "$app_filename_file")"
[[ "$app_filename" == *.app && "$app_filename" != */* &&
   "$app_filename" != *$'\n'* && "$app_filename" != *$'\r'* ]] ||
  fail 'Xcode returned an invalid app filename.'
app_path="$repo_dir/build/macos/Build/Products/$configuration/$app_filename"
[[ -d "$app_path" ]] || fail "Build completed without the expected app: $app_path"
if [[ -z "$manifest_file" ]]; then
  manifest_file="${app_path%.app}.bundle-manifest.json"
fi
"$script_dir/verify_macos_bundle.sh" "$app_path" --write-manifest "$manifest_file"
echo "Verified local app: $app_path"
echo "Bundle inventory: $manifest_file"

if [[ "$mode" == release && "$package_dmg" == true ]]; then
  dmg_dir="$repo_dir/build/macos"
  dmg_path="$dmg_dir/BangumiToday_macos_arm64.dmg"
  # Stage only the app and the install shortcut, never the entire Products directory.
  staging="$(mktemp -d "$dmg_dir/.dmg.XXXXXX")"
  trap 'rm -rf "$staging"' EXIT
  mkdir "$staging/volume"
  ditto "$app_path" "$staging/volume/$app_filename"
  ln -s /Applications "$staging/volume/Applications"
  hdiutil create -volname BangumiToday -srcfolder "$staging/volume" \
    -fs HFS+ -format UDZO "$staging/package.dmg"
  hdiutil verify "$staging/package.dmg"
  # Keep the previous image intact if creation or verification fails.
  mv -f "$staging/package.dmg" "$dmg_path"
  echo "Verified DMG: $dmg_path"
fi
if [[ "$install_app" == true ]]; then
  python3 "$script_dir/install_macos_app.py" "$app_path" "$manifest_file"
fi
echo 'Developer ID signing and notarization are still required for distribution.'
