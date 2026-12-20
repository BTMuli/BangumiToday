# Build & Release Reference

Contents:
1. Required config (never commit)
2. Local dev run
3. Quality gates (local == CI)
4. Release build (local: dev_build.ps1)
5. CI release
6. MSIX config
7. Pitfalls

## Required config (never commit)

- `.dart-define.json` (gitignored) for local runs:
  ```json
  { "BANGUMI_APP_ID": "xxx", "BANGUMI_APP_SECRET": "xxx" }
  ```
- `.env` (gitignored) for local release: `BANGUMI_APP_ID`, `BANGUMI_APP_SECRET`, `MSIX_VERSION` (x.x.x.x), `SIGN_RAW`, `SIGN_SECRET`.
- `BTMuli.pfx` (gitignored) is the local MSIX signing cert (`genSign.ps1` regenerates it); CI uses the `MSIX_CERTIFICATE_BASE64` secret instead.

## Local dev run

- `flutter pub get`
- `flutter run --dart-define-from-file=.dart-define.json` (add `-d windows` / `-d macos`)

## Local verification

There is no PR / `main` `quality.yml` or `flutter-ci.yml` job.
`release.yml` packages Windows artifacts on `v*.*.*` tags and does not run
`dart analyze`.

Before committing, run locally:

1. `dart format --output=none --set-exit-if-changed lib`
2. `dart analyze --fatal-infos --fatal-warnings lib`
3. `flutter build windows --debug`
4. `./scripts/verify_windows_bundle.ps1 -BundlePath build/windows/x64/runner/Debug`

## Release build (local: `dev_build.ps1`)

The script detects the host and installs the verified Release build by default. Use `-SkipInstall` for packaging only or `-EngineRuntimePath <dir>` to reuse a complete native runtime.

On Apple Silicon macOS, `pwsh -File ./dev_build.ps1` delegates to `scripts/build_macos.sh --release --install` with `.dart-define.json`. The shell entry point also works without PowerShell. It verifies the app and DMG before installation. Existing installations are replaced in place after checking the staged copy. First installs prefer `/Applications` and fall back to `~/Applications` when necessary.

On Windows:

1. Reads `.env` for sign secret and version. Rejects lower versions and increments the revision of `MSIX_VERSION` on equality. Use `-SelectVersion` for interactive selection.
2. Writes a temporary `build_config.json` with app id/secret (removed in `finally`).
3. Builds `repos/bt_download` via CMake preset `windows-x64-release` and installs the runtime (reuse an existing runtime with `-EngineRuntimePath <dir>`). Engine tests are opt-in and stay out of this path: the shipped presets force `BT_DOWNLOAD_BUILD_TESTS=OFF`, so neither `dev_build.ps1` nor `release.yml` builds or runs them. Run them by hand with `cmake --preset windows-x64-debug-tests && cmake --build --preset windows-x64-debug-tests && ctest --preset windows-x64-debug-tests`.
4. Sets `BT_DOWNLOAD_RUNTIME_DIR`, then `flutter build windows --release --dart-define-from-file=build_config.json`.
5. Verifies the bundle with `scripts/verify_windows_bundle.ps1` (exe present, `bt_download/` runtime files + SPDX-2.3 SBOM, and optional SHA-256 parity against the source runtime).
6. `scripts/package_windows_msix.ps1` stages the App Installer configuration and calls `msix:create` with the final four-part version and the signing certificate. It produces `BangumiToday_dev_<v>.msix` in the project root.
7. Unless `-SkipInstall` is set, installs via `Add-AppxPackage`, verifies the installed version and registers the firewall rule (unless `-SkipFirewallRule` is set).

## CI release (`.github/workflows/release.yml`)

- Flutter is pinned to `3.52.0-0.2.pre` on the `beta` channel, matching the development SDK baseline (bundled Dart `3.15.0 (build 3.15.0-235.1.beta)`) to include the Windows ANGLE fix for crashes when creating a second engine ([Flutter issue](https://github.com/flutter/flutter/issues/197347), [ANGLE issue](https://issues.angleproject.org/issues/587081198)).
- Builds the engine on the runner (`VCPKG_INSTALLATION_ROOT`), `flutter build windows --release --dart-define-from-file=build_config.json`, verifies the bundle with SHA-256 parity, zips the Release folder, creates `BangumiToday.msix` plus a Store variant (`dart run msix:create --store true -i 27581BTMuli.BangumiToday -b "CN=5FE33156-..." -n BangumiToday_Store`), exports the public signing certificate (`BTMuli.cer`, no private key) from the PFX, uploads artifacts, and drafts a GitHub release that includes the `.cer` for sideload trust.

## MSIX config (`pubspec.yaml` `msix_config`)

- `display_name: BangumiToday`, `identity_name: BangumiToday`, `protocol_activation: BangumiToday`, `logo_path: assets/images/logo.png`, publisher `CN=目棃, C=CN, E=bt-muli@outlook.com`, languages `en-us, zh-cn`.
- The local and CI sideload packages embed `windows/packaging/msix/Msix.AppInstaller.Data/MSIXAppInstallerData.xml`. The installer shows the generated 300 × 300 logo on the right.
- `pubspec.yaml` `version: 0.8.0+22` is separate from the MSIX `MSIX_VERSION` in `.env`.

## Pitfalls

- Windows PowerShell 5.1 decodes BOM-less UTF-8 as GBK: read skill/docs files with `-Encoding UTF8` and write UTF-8 files with `[Text.UTF8Encoding]::new($false)`.
- `verify_windows_bundle.ps1` throws on any missing runtime file - the bundled engine is mandatory for Windows builds.
- lint-staged with many staged Dart files at once can freeze the machine; commit at most ~10 files per commit and `amend` for the rest.
- Never commit `.env`, `.dart-define.json`, `build_config.json`, `BTMuli.pfx`, or other secret-bearing files.
