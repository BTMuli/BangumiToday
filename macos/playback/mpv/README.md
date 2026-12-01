# VideoToolbox AnimeJaNai filter

`vf_bt_animejanai.c` is project-owned LGPL-2.1-or-later code for the exact mpv
0.36.0 commit in `source.lock.json`. It is compiled into libmpv, not loaded as a
client script. `apply_overlay.py` verifies the original registration/build files
before adding the filter and the small Objective-C language setup correction
also used by media-kit/libmpv-darwin-build v0.6.0.

## Native build

The minimum target for both newly built libraries is macOS **15.0**, arm64.
The SDK preparation command reuses the exact media-kit v0.6.0 framework release
and obtains matching FFmpeg 6.0, libass 0.17.1 and uchardet 0.0.8 headers from
SHA-256 locked source archives. It runs FFmpeg's configure step to generate the
arm64 public header; it does not compile FFmpeg or its dependencies. Extracted
source/configuration files stay in a purpose-named `temp/` directory and are
removed on completion. `sdk.lock.json` records the upstream recipe, source URLs
and archive hashes. No Homebrew library is substituted, and no Pub cache file is
modified. Existing official release archives can be provided with
`--runtime-archive` to avoid downloading them again.

From the project root, with Xcode, Python 3, Meson, Ninja, CMake and pkg-config:

```sh
python3 scripts/prepare_macos_playback_sdk.py
./scripts/build_macos_playback.sh \
  --mpv-archive .dart_tool/playback_macos/downloads/v0.36.0.tar.gz \
  --sdk-prefix .dart_tool/playback_macos/sdk \
  --sdk-manifest .dart_tool/playback_macos/sdk-manifest.json
```

The first command prepares `.dart_tool/playback_macos/sdk`, its sibling
`sdk-manifest.json`, and the locked source archive in `downloads/`. The second
exports and overlays mpv, builds libmpv and the Core ML shim, and outputs
`.dart_tool/playback_macos/build/runtime`. An exact git checkout may instead be
given as `--mpv-source`; only the pinned commit is exported, without changing
that checkout. `--prepare-only` just exports/applies the source overlay and does
not require an SDK.

An existing static SDK is also accepted with a complete file inventory and
provenance. Optional dependency auto-detection and downloads are disabled. The
framework SDK keeps libass, iconv, zlib and uchardet, network/media codecs from
the unchanged FFmpeg frameworks, Cocoa/CoreAudio, CGL and VideoToolbox enabled,
matching the ordinary-playback capabilities of the original media-kit recipe.
Every dynamic dependency must resolve to the exact inventoried framework set or
a system library. A changed framework SDK lock rejects the old SDK with a
re-prepare instruction; existing SDK/build directories are never silently
deleted. Use new `--output`, `--manifest` and `--output-dir` paths when rebuilding
an existing preparation. These commands build only native playback code; they
do not build Flutter, launch playback/UI or perform final application signing.

The resulting `runtime/manifest.json` records `schemaVersion=1`,
`kind=bangumi-macos-playback-runtime`, `mpvVersion`, `mpvRevision`, `architecture`,
`minimumMacOS`, `shimABI`, `sdkProvenance`, `sdkManifestSha256`, overlay and ABI
header hashes, and `files` mapping every regular file's relative path to SHA-256.
`symlinks` maps relative link paths to their in-tree relative targets.
`frameworkDependencies` contains `{installName, bundlePath, binaryPath, sha256}`
records; for example the Avcodec entry refers to
`dependencies/Avcodec.framework/Versions/A/Avcodec`. All 17 dependency frameworks
are copied as complete, unchanged universal framework trees under
`runtime/dependencies/`; only new libmpv and the shim are arm64-only. The original
SDK manifest is copied to `sdk-manifest.json`, and fixed source license texts
are retained under `licenses/`. Older deployment targets of these locked
framework bytes are preserved. This packet is not itself an application bundle
or a claim that matching Core ML models are installed.

The exported `mpv_*` symbols must come from one runtime. The app embed step must
replace its bundled `Mpv.framework/Versions/A/Mpv` with this libmpv; loading a
second independent libmpv beside the Swift video plugin would mix player handles
between two libraries and is invalid. The embed step verifies this raw packet,
copies its raw dependency frameworks over the application's copies, then signs
the nested frameworks and shim before recording final signed hashes. Raw
framework hashes must not be compared directly to already-signed binary hashes.

## Filter contract

```text
vf=@bt-janai:bt_animejanai=slot=1:conf=<mpv-quoted absolute config>:fps=0:rate=1
```

The UTF-8 config has exactly these absolute paths and a lowercase manifest hash:

```ini
lib=/path/to/libbt_animejanai.dylib
cache=/writable/model-cache
manifest_sha256=<64 lowercase hex digits>
model_slot1_720=/path/to/performance-720.mlmodelc
model_slot1_1080=/path/to/performance-1080.mlmodelc
model_slot2_720=/path/to/balanced-720.mlmodelc
model_slot2_1080=/path/to/balanced-1080.mlmodelc
stats=/writable/player-generation-status.txt
```

The application verifies the pinned models before writing this config. Relative
paths, duplicates, unknown keys and oversized lines are rejected. No shell is
used. `slot` selects Performance or Balanced. Exact 1280×720 and 1920×1080 are
the first release's only shapes; outputs are 2560×1440 and 3840×2160. Inputs must
be progressive, unrotated, square-pixel, BT.709 limited SDR VideoToolbox NV12/P010
frames, with no Dolby Vision metadata. Missing matching CVPixelBuffer colour
attachments are added only after that mpv colour contract is confirmed;
contradictory metadata fails. The output retains PTS, duration, flags and colour
metadata, with chroma location explicitly changed to the shim's centred output.
Hardware contexts describe the output geometry and retain the decoder device.
Pixel buffers are released through FFmpeg reference counting, so outstanding
output frames may safely outlive the filter/model instance.

`fps` is retained frames per wall-clock second; effective media sampling
frequency is `fps / rate`. Rates at or below 1 keep every frame. A zero FPS with
a rate above 1 uses frame-index sampling while source cadence is unknown. A
discarded frame produces no output; raw and 2× frames are never interleaved.
`vf-command bt-janai frame-rate '<fps>,<rate>'` updates sampling without replacing
the model; mpv's original `vf.params` is not rewritten by runtime commands.
Seek/reset clears the sampling origin and reusable native caches. No lavfi
selector is installed, avoiding an implicit VideoToolbox hardware download.

Status snapshots use bounded, atomically replaced `key=value` text, at most once
per second except initial/failure transitions. `lastGpuMs` contains the measured
Metal conversion stages only. `predictionMs` is Core ML prediction wall time;
`processingMs` is the complete synchronous shim call. They must not be labelled
as GPU inference time. Core ML can copy tensors internally; the bridge never
claims end-to-end zero-copy.
