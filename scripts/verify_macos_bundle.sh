#!/bin/bash
# Read-only validation; manifests are written outside the signed app.
set -euo pipefail
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec python3 "$script_dir/verify_macos_bundle.py" "$@"
