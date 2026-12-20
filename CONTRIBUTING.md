# Contributing to BangumiToday

> 中文版：[贡献指南](./docs/贡献指南.md)

BangumiToday is a personal Flutter desktop project under active development.
Bug reports, documentation fixes and focused pull requests are welcome. Please
follow the [Code of Conduct](./CODE_OF_CONDUCT.md); report vulnerabilities using
the private contact in the [Security Policy](./SECURITY.md).

## Before making changes

- Search existing Issues and Discussions first. Use the
  [Issue templates](https://github.com/BTMuli/BangumiToday/issues/new/choose) for
  reproducible bugs and concrete feature requests.
- Discuss large features, architecture changes or new native dependencies with
  the maintainer before investing in an implementation.
- Base your branch and pull request on **`master`**, the repository's default
  branch. Keep each change focused and explain its purpose and validation.
- Include the app version, OS and installation method in bug reports. Redact
  tokens, private RSS URLs and personal paths; share crash dumps privately when
  necessary.

## Development environment

The development and release SDK baseline is **Flutter `3.52.0-0.2.pre` beta**, matching
[`pubspec.yaml`](./pubspec.yaml) and the
[release workflow](./.github/workflows/release.yml). The Dart constraint is
`>=3.9.0 <4.0.0`; use the bundled Dart `3.15.0 (build 3.15.0-235.1.beta)`.
This version includes the Windows ANGLE fix for crashes when creating a second engine
([flutter/flutter#197347](https://github.com/flutter/flutter/issues/197347)).
Older Flutter versions below the declared minimum are unsupported.

Packaging targets Windows x64 and macOS arm64. The macOS deployment target is
15.0. Minimum-version and independent-machine validation remain pending.
Linux, mobile and web are not
current project targets. Windows builds require Visual Studio's **Desktop
development with C++** workload, Windows SDK, CMake and vcpkg. The native build
uses `VCPKG_ROOT`, `VCPKG_INSTALLATION_ROOT` or Visual Studio's bundled vcpkg.

Windows/macOS builds also require **Go 1.23+** on `PATH` to bundle the
`repos/bt_lan` service. Alternatively, set `BT_LAN_EXECUTABLE` to a prebuilt
Windows x64 or macOS arm64 helper. Installed apps do not need Go. See the
[`bt_lan` README](./repos/bt_lan/README.md) for the current LAN sharing scope.

Fork the repository if you need to, then clone and install dependencies:

```shell
git clone https://github.com/BTMuli/BangumiToday.git
cd BangumiToday
git submodule init
git config submodule.repos/bt_download.url https://github.com/BTMuli/bt_download.git
git submodule update --init --recursive
flutter pub get
dart run husky install
```

The submodule URL in [`.gitmodules`](./.gitmodules) uses SSH. The local override
above allows HTTPS-only contributors to initialize it without a GitHub SSH key;
it does not modify `.gitmodules`. If SSH is already configured, cloning with
`--recurse-submodules` is sufficient. For an existing checkout, initialize the
submodule before building.

Create a topic branch from `master`. Agents creating a branch use the `codex/`
prefix as configured for this workspace.

## OAuth configuration and running

Create a Bangumi application at [Bangumi developer settings](https://bgm.tv/dev/app).
Set its callback URL to `BangumiToday://oauth/bangumi/callback`, as defined in
[`app_constants.dart`](./lib/core/constants/app_constants.dart). Create the
ignored `.dart-define.json` file in the project root:

```json
{
  "BANGUMI_APP_ID": "your-app-id",
  "BANGUMI_APP_SECRET": "your-app-secret"
}
```

These values are compile-time defines. Flutter does not load `.env` at runtime,
and compile-time injection does not keep secrets unrecoverable from desktop
binaries. Do not commit credentials or signing keys.

Before the first Windows run/build, prepare the pinned playback assets:

```powershell
./scripts/prepare_playback_inference.ps1
flutter run -d windows --dart-define-from-file=.dart-define.json
```

This downloads and verifies the base inference resources and SDK headers under
`.dart_tool/playback_inference/`. CMake checks these files and builds the native
shim; it does not prepare missing inference resources. Full NVIDIA TensorRT
runtime components are installed separately by the user through Settings.

When `BT_DOWNLOAD_RUNTIME_DIR` is unset, Windows CMake also builds and installs
the `bt_download` submodule's Release runtime and bundles it with the runner,
including Debug/Profile builds. A first build can therefore take considerable
time. Set `VCPKG_ROOT` if automatic discovery fails.

For macOS development, use Apple Silicon with Xcode, the Flutter desktop
toolchain, CMake, Ninja, pkg-config, Python 3 and a complete vcpkg checkout.
Prepare the bundled engine before running:

```shell
export VCPKG_ROOT="/path/to/vcpkg"
./scripts/build_macos_engine.sh
flutter run -d macos --dart-define-from-file=.dart-define.json
```

Xcode embeds the complete Release runtime from
`repos/bt_download/out/install/macos-arm64-release`, including for Debug/Profile.
Set `BT_DOWNLOAD_RUNTIME_DIR` to reuse a different complete install directory.
Rebuild the engine after changing its sources. The engine preparation defaults
to four parallel jobs and never enables or runs the opt-in engine tests.

macOS supports the bundled engine, manual proxies and static HTTP/HTTPS system
proxies with change monitoring. PAC, auto-discovery and SOCKS remain unsupported.
Native Anime4K/AnimeJaNai playback enhancements remain Windows-specific.
macOS 26 uses native Liquid Glass for navigation and calendar controls, with
system materials on earlier versions and solid surfaces for accessibility
display settings. Closing the window keeps background tasks running by default;
Dock or window/menu-bar actions reopen it. Cmd+, opens Settings, Cmd+W closes
the window and Cmd+Q performs full cleanup before quitting. Disabling background
operation makes closing the window request a full exit instead.
macOS playback now uses a single independent player window, as on Windows.
On both platforms, **More settings → Open player window** (更多设置→打开播放窗口)
opens or reactivates it. The player retains
the native titlebar and traffic lights; the green button and F / Enter / Escape
share native fullscreen. Closing the player saves progress, stops playback and
hides it. Native changes require a rebuild and restart for manual acceptance;
the agent has not launched or driven the app to verify this behavior.

## Local build and installation

Prepare the host toolchain and configuration, quit any running copy of the app,
then run [`dev_build.ps1`](./dev_build.ps1) from the repository root. It builds
and verifies a Release package for the host OS, then installs it without launching it.

```powershell
./dev_build.ps1
./dev_build.ps1 -SkipInstall
./dev_build.ps1 -EngineRuntimePath "/path/to/runtime"
```

Use `-SkipInstall` for packaging only or `-EngineRuntimePath` to reuse a complete
download engine runtime for the host. See below for Windows MSIX signing and
version settings. On Apple Silicon Macs, use PowerShell 7 with
`pwsh -File ./dev_build.ps1` or run `./scripts/build_macos.sh --release --install`
directly. macOS uses `.dart-define.json` and needs no Windows signing settings.

## macOS local builds and verification

With the toolchain, pinned submodule and `.dart-define.json` prepared, run:

```shell
export VCPKG_ROOT="/path/to/vcpkg"
./scripts/build_macos.sh --release
./scripts/build_macos.sh --debug --runtime-dir "/path with spaces/runtime"
```

The script checks Flutter `3.52.0-0.2.pre beta` and its bundled Dart SDK, resolves locked
dependencies, builds or validates the engine, then builds and verifies the app.
`--runtime-dir` or an existing `BT_DOWNLOAD_RUNTIME_DIR` reuses a complete runtime.
`--skip-engine` reuses that environment variable or the default install path.
Debug apps also use the Release engine. See `--help` for all options.
Outputs are under `build/macos/Build/Products/{Release,Debug}/bangumi_today.app`.
After bundle verification, Release builds create and verify
`build/macos/BangumiToday_macos_arm64.dmg`. Open the image and drag
`bangumi_today.app` to `Applications` to install. Alternatively, `--install` installs
the verified Release app directly. First installs use `/Applications` when writable
and `~/Applications` otherwise. Updates replace an existing app in place only if
its name and bundle ID match and it is no longer running. Use `--no-dmg` to skip packaging.
Debug builds always skip it. The app retains its local signature. Developer ID
signing and Apple notarization remain pending.

The build script writes a full bundle manifest outside the app. To verify
an existing bundle and record or compare its final signed contents:

```shell
./scripts/verify_macos_bundle.sh \
  "build/macos/Build/Products/Release/bangumi_today.app" \
  --write-manifest "build/macos/local-bundle-manifest.json"
./scripts/verify_macos_bundle.sh \
  "build/macos/Build/Products/Release/bangumi_today.app" \
  --manifest "build/macos/local-bundle-manifest.json"
```

Checks cover bundle structure, arm64 support, deployment targets, Mach-O
dependencies/rpaths, executable permissions, engine hashes, licenses, SPDX
metadata and valid local signatures. The full manifest records hashes, modes
and symlinks; generate it after final signing to detect later changes.
`--distribution` additionally requires Developer ID, Hardened Runtime and secure
timestamps. The verifier itself does not sign, notarize or package a DMG.

The build script forwards a fixed runpath setting through Flutter to Xcode,
avoiding inherited CocoaPods paths to the local Swift toolchain. Existing Debug
output also contained an absolute SwiftPM `PackageFrameworks` runpath. If Xcode
still injects such paths, strict verification fails: resolve them before signing
and rebuild, rather than modifying a signed app and reusing its old signature or
manifest. This entry point has only received static and argument validation.

Core data uses Application Support and rebuildable caches use Caches, resolved
through `path_provider`. Both use `development` (Debug/Profile) or `production`
(Release) beneath the bundle identity. Downloads use Downloads or a chosen
directory; credentials use Keychain. Bundle files are read-only at runtime.

Manual acceptance still covers login persistence, real downloads and recovery,
playback and the actual hardware decoder, subtitles/screenshots/fullscreen,
audio device changes, notification permissions and clicks, window close/quit,
sleep/wake, external displays and unavailable external volumes. macOS 13.0 and
an independent arm64 machine without Flutter/Homebrew need separate validation.

## Where changes belong

| Path | Responsibility |
| --- | --- |
| `lib/pages/` | Feature pages and components used only by that page |
| `lib/widgets/` | Components shared by multiple pages |
| `lib/data/`, `lib/domain/`, `lib/request/` | Repositories, parsers and network access |
| `lib/models/` | Data models and generated serialization code |
| `lib/database/drift/` | SQLite schema, generated database and migrations |
| `lib/database/app/`, `lib/database/bangumi/` | Database accessors |
| `lib/providers/`, `lib/store/` | Riverpod wiring and application state |
| `lib/core/` | Shared services, configuration and utilities |
| `windows/playback/` | Windows renderer and inference integration |
| `repos/bt_download/` | C++ download-engine submodule |
| `test/` | Maintained functional regression tests and fixtures |

When changing JSON models or the Drift schema, regenerate and include the
relevant tracked outputs:

```shell
dart run build_runner build --delete-conflicting-outputs
```

Keep migrations for existing installations. The app and `bt_download` ship as
one version: protocol changes must update both sides together. Do not add
compatibility guesses for mismatched app/engine versions. For AniBT work, use
the [AniBT skill](./.agents/skills/anibt/SKILL.md) and current official API documents.

## Style and validation

Follow [`analysis_options.yaml`](./analysis_options.yaml) and
[`AGENTS.md`](./AGENTS.md). Keep dependencies alphabetized by package name within
`dependencies`, `dev_dependencies` and `dependency_overrides`, preserving
versions, sources and associated comments. Match existing UI controls and keep
actions visible; the detailed interaction rules are in `AGENTS.md`.

For Dart changes, run formatting and static analysis for the affected scope.
The repository-wide `lib` checks are:

```shell
dart format --output=none --set-exit-if-changed lib
dart analyze --fatal-infos --fatal-warnings lib
```

Run relevant functional tests when behavior changes. Examples of maintained
regression tests cover comments, search filters, resource parsing, episode
matching, subtitle discovery and download diagnostics. Choose the affected suites:

```shell
flutter test test/bangumi
flutter test test/rss_bmf
flutter test test/playback
flutter test test/download
```

Keep lasting functional regression tests and fixtures under `test/`. Put
one-off verification scripts, fixtures and outputs in a purpose-named directory
under `temp/`, then delete them after verification. Do not submit throwaway
verification files. UI interaction tests are not part of the default workflow;
the developer performs UI acceptance manually.

Documentation-only changes need link/content checks, not an app build. Full
builds, launching the app and manual UI checks are performed by the developer
as needed; agents require an explicit request to do them. There is currently
no PR/default-branch quality workflow. Tag packaging does not run Dart analysis
or functional tests, so report the checks actually performed in your PR.

## Windows packaging (manual)

The native runtime is part of the Windows bundle. To reuse a separately built
engine, point `BT_DOWNLOAD_RUNTIME_DIR` at its **complete install directory**,
not its build directory or a lone `bt_download.exe`. Include DLLs, MSVC runtime,
licenses, notices and the SPDX SBOM.

After a Windows build, verify the bundle; adjust the configuration path to the
build you are checking:

```powershell
./scripts/verify_windows_bundle.ps1 `
  -BundlePath build/windows/x64/runner/Release `
  -EngineRuntimePath $env:BT_DOWNLOAD_RUNTIME_DIR
```

Omit `-EngineRuntimePath` if that environment variable is unset. Supplying it
also checks engine files against the source runtime by SHA-256. See the
[playback integration](./windows/playback/README.md) and
[inference preparation](./windows/playback/inference/README.md) for native assets
and third-party notices; the current Windows libmpv binary is a GPL build.

For a local MSIX release, [`dev_build.ps1`](./dev_build.ps1) reads `SIGN_SECRET`
and the four-part `MSIX_VERSION` from the ignored `.env`, and uses `BTMuli.pfx`.
OAuth values come from `.dart-define.json` when it exists, otherwise from `.env`.
It prepares playback resources, builds or reuses the engine, verifies the bundle
and creates `BangumiToday_dev_<MSIX_VERSION>.msix` in the project root.
If the installed version matches, the script increments the revision in `.env`
automatically. Use `-SelectVersion` to choose the increment interactively.
Versions below the installed version are rejected. Successful installations
register the download engine firewall rule unless `-SkipFirewallRule` is set.
`-SkipInstall` also skips firewall registration. Temporary `build_config.json`
is removed in `finally`.

The [`v*.*.*` tag workflow](./.github/workflows/release.yml) builds the Windows
ZIP, MSIX and Store-MSIX packages and `BangumiToday_<tag>_macos_arm64.dmg` in
parallel. Once both builds succeed, CI creates a single **draft** GitHub release.
CI uses
`BANGUMI_APP_ID`, `BANGUMI_APP_SECRET`, `MSIX_CERTIFICATE_BASE64` and `SIGN_SECRET`
secrets; the exported `BTMuli.cer` is a public certificate without a private key.
Creating the Store artifact does not itself publish it to Microsoft Store.

Engine tests are opt-in and excluded from both release paths. To run them by
hand inside `repos/bt_download`:

```shell
cmake --preset windows-x64-debug-tests
cmake --build --preset windows-x64-debug-tests
ctest --preset windows-x64-debug-tests
```

## Commits and pull requests

Commit subjects and bodies must use Chinese. Subjects must follow the
[Gitmoji](https://gitmoji.dev/) format `<emoji> <description>`, for example
`📝 同步功能说明文档`, with a concise imperative description and no Conventional
Commit prefix such as `fix:` or `feat:`. Use the
[Gitmoji commit skill](./.agents/skills/gitmoji-commit/SKILL.md) and its
[selection reference](./.agents/skills/gitmoji-commit/references/emoji-selection.md).
Choose the emoji from the primary intent of the actual staged diff, considering
specific-purpose icons before generic ones.

Keep commits focused. The installed pre-commit hook sorts imports, formats
tracked Dart files in batches and runs `lint_staged`; it may change files beyond
the ones you edited. Review the working tree afterward. Large staged Dart
changes can make `lint_staged` resource-intensive. Split by independent purpose
where appropriate; a file-count threshold is not a reason to rewrite history.

If the hook leaves only formatting changes in tracked Dart files after creating
a local commit, stage those changes and amend that commit instead of creating a
separate formatting commit. Never amend a commit that has already been pushed.

Agents must stop at the working tree after completing an authorized change and
only commit, amend, rebase, cherry-pick, revert or push when explicitly requested
by the user, as required by `AGENTS.md`.

Open the PR against `master`, describe the problem and resulting behavior, link
related Issues and list validation results and limitations. Include updated
documentation and relevant generated files. For UI changes, add developer-made
screenshots when available and state any manual acceptance still outstanding.
