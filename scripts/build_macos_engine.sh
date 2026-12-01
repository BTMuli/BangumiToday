#!/usr/bin/env bash
# Prepare the complete runtime consumed by Xcode's Embed Download Engine phase.
set -euo pipefail

if [[ "${1:-}" == "--help" ]]; then
  echo 'Usage: VCPKG_ROOT=/path/to/vcpkg ./scripts/build_macos_engine.sh'
  echo 'Builds and installs the macOS arm64 Release engine, then validates its runtime.'
  exit 0
fi
if [[ "$#" != 0 ]]; then
  echo 'error: Unexpected arguments; use --help for usage.' >&2
  exit 1
fi
if [[ "$(uname -s)" != Darwin ]]; then
  echo 'error: The macOS engine requires macOS and the Xcode toolchain.' >&2
  exit 1
fi
if [[ -z "${VCPKG_ROOT:-}" || ! -f "$VCPKG_ROOT/scripts/buildsystems/vcpkg.cmake" ]]; then
  echo 'error: Set VCPKG_ROOT to a complete vcpkg checkout before running this script.' >&2
  exit 1
fi
export VCPKG_ROOT="$(cd "$VCPKG_ROOT" && pwd)"
for tool in cmake ninja clang++ pkg-config python3; do
  if ! command -v "$tool" >/dev/null; then
    echo "error: Required tool not found: $tool" >&2
    exit 1
  fi
done

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_dir="$(cd "$script_dir/.." && pwd)"
engine_dir="$repo_dir/repos/bt_download"
if [[ ! -f "$engine_dir/CMakePresets.json" ]]; then
  echo 'error: Initialize the bt_download submodule with git submodule update --init --recursive.' >&2
  exit 1
fi

# Avoid saturating a development machine while compiling template-heavy sources.
export CMAKE_BUILD_PARALLEL_LEVEL="${CMAKE_BUILD_PARALLEL_LEVEL:-4}"
export VCPKG_MAX_CONCURRENCY="${VCPKG_MAX_CONCURRENCY:-4}"
cd "$engine_dir"
cmake --preset macos-arm64-release
cmake --build --preset macos-arm64-release
cmake --install out/build/macos-arm64-release

runtime="$engine_dir/out/install/macos-arm64-release"
PYTHONDONTWRITEBYTECODE=1 python3 - "$script_dir" "$runtime" <<'PY'
import sys
from pathlib import Path

sys.path.insert(0, sys.argv[1])
from embed_macos_engine import validate_runtime

validate_runtime(Path(sys.argv[2]))
PY
echo "Prepared and validated bt_download runtime: $runtime"
