# Native D3D11 playback

Windows playback prefers native D3D11 when supported. ANGLE remains selectable
and the initialization fallback. Measurements below record the 2026-12-27
development and validation sessions, not guarantees for other hardware.

## Select and roll back

Settings > Application Configuration > Playback Renderer provides D3D11 and ANGLE.
The choice is persisted as `playbackRendererBackend`. The main engine snapshots
the launch preference once and supplies it to every child Player at bootstrap;
new Players in the same process retain that launch preference. Settings uses
the same icon toggle group as the video export dialog. Its single-line subtitle
shows the confirmed actual renderer (or unknown), fallback and the pending
next-start preference when changed. Selection transactions serialize persistence
and explicit restart across
Settings mounts. Selection never opens a restart confirmation dialog. Returning
to the launch preference clears pending restart, and the inline immediate
restart action is available only for a successfully saved pending preference.

An explicit saved preference wins over `BANGUMI_PLAYBACK_RENDERER`; that
process-local benchmark override applies only if no valid saved choice exists.
Without either, D3D11 is preferred. No machine-wide environment is changed.
The actual backend is published by native initialization and shown in playback
information and Settings via generation- and sequence-validated child reports.
It is cleared when playback has no active media or the child closes/hides;
fallback is shown separately from pending restart. Unsupported native
context/adapter initialization retries ANGLE, then software. A lost GPU device
follows software recovery. A later shader failure is not automatically treated
as unsupported initialization; select ANGLE to revert.

Immediate restart uses the main engine's existing graceful teardown. Only
after playback and persistence cleanup does it start a helper waiting at
most 60 seconds for the old process to exit; then a clean app process starts
in the same environment and working directory. It does not replay one-time
protocol arguments. The developer confirmed immediate restart in a packaged
build. The IDE-managed Debug session did not relaunch successfully; its process
tree may end before the helper survives. Standalone packaged startup is the
verified restart path.

## Contract

- A private multithread-protected D3D11 device uses the baseline's default
  hardware-adapter selection. The default-eligibility check now requires the
  actual Flutter consumer's hardware adapter LUID to match this producer;
  unknown, software or different adapters conservatively fall back to ANGLE.
  The producer is not silently moved to another GPU.
- mpv writes directly to each newly allocated shared BGRA8 render target.
  There is no explicit terminal CopyResource in this backend.
- The whole immediate-context state sequence is protected; ClearState restores
  default state at each mpv rendering/update boundary.
- EVENT query/Flush1 completion is checked before publication, with a bounded
  one-second failure timeout. The first GetData allows submission; later
  checks use DONOTFLUSH. This is producer completion, not proof that Flutter
  has finished sampling.
- No already-published texture is reused. No texture pool, consumer fence or
  asynchronous producer pipeline is added.
- Flutter shared-HANDLE descriptors, registration, old-frame lifetimes and UI
  composition are unchanged.
- Existing diagnostic stages retain their names for comparison. In native mode,
  copy_submit/copy_wait describe completion-query submission/wait, not a copy.
- render_d3d11.h is an unmodified copy from the pinned fork commit
  042613482dd6fad51a0cf8dc728cd74d2a9ad665, blob
  7fa4c12ce40d42ad062aebe39154ad12d8c89fd5; its license is retained.

## Non-UI checks

From the project root (use the installed CMake executable if not on PATH):

```powershell
cmake -S test/playback/native_gpu -B temp/d3d11-direct-check/build -G 'Visual Studio 18 2026' -A x64
cmake --build temp/d3d11-direct-check/build --config Release --target d3d11_surface_regression playback_gpu_regression frame_scheduler_regression
ctest --test-dir temp/d3d11-direct-check/build -C Release -R '^(d3d11_surface_regression|playback_gpu_regression|frame_scheduler_regression)$' --output-on-failure
cmake --build temp/d3d11-direct-check/build --config Release --target mpv_d3d11_regression
& temp/d3d11-direct-check/build/Release/mpv_d3d11_regression.exe (Resolve-Path build/windows/x64/libmpv-ajan-20261111/libmpv-2.dll)
```

The WARP direct-target test covers immutable old pixels, fresh handles, failed
render publication, resize and separate-device sharing. The opt-in libmpv test
loads the exact supplied DLL and renders eight 1080p generated green frames through
the hardware D3D11 backend, imports the finished handle on a second device and
checks pixels. It reports completion wait/polls and rejects three successive
post-warm-up waits above 200 ms. This is a gross-stall check, not a benchmark.
It does not read media files, open a window, use audio, invoke
TensorRT or validate hardware decoding.

## Playback validation and limits

Ordinary hardware-decoded playback was manually verified after the query fix.
Anime4K High and AnimeJaNai activation were also verified in the app on an
RTX 4070 Laptop GPU. This is not comprehensive filter, pixel-accuracy, or
adapter-compatibility acceptance. Different/unsupported hardware and multi-GPU
adapter fallback, all Anime4K/AI presets, 8/10-bit SDR color, anamorphic ASS,
rotation/flip, resize/DPR/fullscreen/cross-screen, paused seek, OSD, screenshots,
device-loss recovery and sustained playback remain broader acceptance work.

For further performance checks, alternate ANGLE/native on the same warmed-up
clip at 1x, then 3x, with matching source, output size, quality and refresh rate.
Compare producer-ready latency and actual video sequence delivery separately
from window presents. A static-texture consumer control must preserve repaint
and Present cadence. Native-vs-ANGLE A/B cannot isolate copy cost: it changes
mapping, shader translation and submission as well.

## 2026-12-27 query submission regression and correction

The first playback test (RTX 4070 Laptop, 1080p H.264 23.976 fps, d3d11va,
upscale off) produced about 1.68 frames/sec: 9 native frames per 5.34 sec.
CPU mpv rendering was roughly 0.3-0.4 ms; producer completion wait was
roughly 590-600 ms with exactly 256 GetData calls per frame. mpv reported
1,674 output drops and zero decoder drops by 22:16:29. No explicit final
copy takes place, and this is not decoded-frame or Present performance.

With Flutter closed, a standalone probe using the exact pinned mpv DLL at
1920x1080 reproduced the stall on synthetic CPU frames and the same local
file with both software decode and d3d11va. It rendered into a fresh immutable
shared texture each frame; no audio, Flutter, scaling plugins, or GUI.

| Independent 12-frame video probe | Completion polls | Wait (ms) |
|---|---:|---:|
| Original, software decode | 256 | 583.64-665.21 |
| Original, d3d11va | 256 | 570.09-627.37 |
| First GetData allows flush, d3d11va | 1-2 | 0.06-0.86 |
| Extra Flush after ClearState, d3d11va | 1-3 | 0.004-2.15 |
| Every GetData allows flush, d3d11va | 2 | 0.20-1.01 |

Synthetic original 9-frame sample: 256 polls and 580.31-603.65 ms wait;
the 5-second source ended before 12 frames could be rendered. The result
implicates query/driver submission progression rather than shader, decoder,
or Flutter import cost. The isolated test cannot establish the driver's
internal reason for 256 polls. The chosen narrow fix permits flush via
GetData(...,0) on the first poll, then uses DONOTFLUSH as before. Still
requires S_OK before publication, same timer, deadline, fresh texture and
device-lost handling. At this historical experiment stage ANGLE was still the
default and the local IDE experiment was temporarily disabled. After retesting,
native D3D11 became the preferred backend on supported Windows hardware.

Microsoft documents the DONOTFLUSH progression caveat:
https://learn.microsoft.com/en-us/windows/win32/api/d3d11/ne-d3d11-d3d11_async_getdata_flag

The above A/B used a temporary source variant equivalent to the chosen
first-poll fix. It is not full Flutter playback or a benchmark of presented
frames. The subsequent application retest is recorded below.

## 2026-12-27 renderer identity and upscale activation

The corrected D3D11 application session reported 1,757 successful native
outputs, zero render failures, 1.94 ms average render time and 9.17 ms max
(1.42 ms average producer completion wait). This is producer timing, not
displayed-frame or full-performance A/B data.

In the same session, the upscale coordinator applied mode off with the
reason "waiting for renderer information", even after SDR was known. It
only recognized GL_RENDERER from the OpenGL path. The D3D11 renderer uses
the same libmpv GPU video pipeline with SPIR-V/HLSL shader translation,
but provides no GL renderer string. This blocked both shader presets and
AnimeJaNai before installation, not evidence of a compiled shader/AI failure.

After a successful native D3D11 context initialization, the producer now
publishes its actual UTF-8 DXGI adapter description asynchronously through
the Player's user-data/bangumi/d3d11-renderer property. Device loss publishes
a software-renderer marker; disposal clears the property. The Dart
coordinator observes and decodes the value and replans without overriding
the ANGLE/macOS log-based adapter discovery. A CPU-only pinned-DLL probe
confirmed the asynchronous property write and JSON-string read; two Dart
regressions cover shader and AI plan installation without GL renderer
evidence, with AI software fallback and clearing. Both passed, as did
strict Dart analysis and the changed native translation unit (/W4 /WX).

Subsequent application testing confirmed Anime4K High and AnimeJaNai were
activated with native D3D11. For further regression checks, use a viewport
larger than the SDR source, confirm the native_renderer adapter diagnostic,
enabled plan, shader/vf installation and expected output resize. The planner
fix is not proof that every filter or model works on D3D11.


## 2026-12-27 matched 240 Hz High comparison

One real-app matched pair used an RTX 4070 Laptop GPU, 1080p H.264 at
23.976 fps with d3d11va, Anime4K High, 1x speed, fullscreen, 2560x1440 video
output and a nominal 240 Hz display. Each 30-second telemetry capture used the
same clip segment, with NVML power and PDH engine utilization. Native render
summaries covered approximately 49 seconds of active ANGLE playback and 60
seconds of D3D11 playback.

| Metric | ANGLE | Native D3D11 |
|---|---:|---:|
| Mean GPU power (W) | 55.38 | 51.15 |
| Mean GPU 3D engine utilization (%) | 35.16 | 30.52 |
| Mean GPU copy engine utilization (%) | 3.29 | 2.89 |
| Mean native producer render time (ms) | 16.91 | 13.91 |
| Mean producer completion wait (ms) | 13.32 | 11.62 |
| Native producer frames per second | ~23.98 | ~23.98 |
| Observed mpv output / decoder drops | 0 / 0 | 0 / 0 |

Native render failures and deadline skips were zero in both intervals.
GPU power was about 7.6% lower and native producer render time about 17.7%
lower for D3D11 in this one pair. Producer average and copy engine utilization
are not measurements of explicit terminal copy cost. PresentMon ETW capture
was unavailable due to permissions, so neither displayed unique-frame count
nor presentation latency was measured. There were no repetitions, 60 Hz or
3x measurements, and no matched AI benchmark; the result does not establish
a general performance advantage across workloads or adapters.
