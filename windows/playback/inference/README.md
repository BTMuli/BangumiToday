# AnimeJaNai 推理桥

Windows x64 原生实现，通过项目自有 aji ABI v9 垫片接入固定版本 mpv 滤镜，
已接入应用的 AI 流畅 / AI 高质量选项及打包流程。
默认后端是 TensorRT；`backend=directml` 仅用于显式开发诊断。
组件缺失、引擎准备期间或推理失败时保持普通播放，不自动切换后端。

## 代码与帧路径

| 文件 | 职责 |
|---|---|
| `aji_abi.h` / `aji_bridge.cc` | 滤镜 ABI、配置、模型 slot、状态与错误边界 |
| `frame_contract.*` / `frame_converter.*` / `shaders/` | 输入准入、尺寸规划、GPU YUV ↔ FP16 RGB 转换；TensorRT 输出缓冲区由转换着色器直接读取 |
| `frame_pipeline.*` / `interop.*` | 帧编排、共享纹理、fence 与资源回收 |
| `cuda_api.*` / `trt_session.*` | CUDA 互操作、TensorRT 推理及 CUDA Graph 复用 |
| `trt_engine_cache.*` / `trt_precompile.*` | 本机引擎构建、缓存及设置页预编译入口 |
| `dml_session.*` / `node_placement.*` | ORT DirectML 执行与 GPU 节点分配诊断 |
| `gpu_capabilities.*` / `frame_budget.*` | 实际播放显卡能力查询、持续超预算与低吞吐检测 |
| `trusted_assets.*` / `*.lock.json` | 固定依赖、大小、SHA-256 与资源租约 |

```text
D3D11 NV12/P010 → FP16 RGB 纹理 → NCHW 张量
  TensorRT：CUDA 映射 / 输入打包拷贝 → 模型推理 → 直接写入 CUDA 映射的 D3D11 缓冲区
  DirectML：D3D12 共享纹理 / buffer → 模型推理 → 共享 RGB 纹理
→ GPU YUV 转换 → NV12/P010 输出帧
```

像素不经 CPU 回读。D3D11 提交使用完整的多线程临界区，与硬解和渲染后端（原生 D3D11 或 ANGLE）
协调共享上下文；跨 API 访问通过 CUDA map/unmap 或共享 fence 排序。
TensorRT 的模型输出张量绑定到注册给 CUDA 的 D3D11 缓冲区，推理结果不再回写成
纹理；转换着色器按平面偏移读取同一块打包 FP16 内存。CUDA Graph 在缓冲区地址
绑定后捕获，地址变化时回退普通 enqueue。

## 播放契约

- 支持无旋转的 SDR NV12/P010，色彩矩阵为 BT.601 或 BT.709，范围为有限范围。
  播放和导出在准备引擎前检查 mpv 的解码参数，推理时按实际帧的矩阵双向转换。
  按解码尺寸固定放大 2×，mpv 保留像素宽高比并按显示比例缩放。
  补齐后的模型输出不超过 3840×2160。padding 复制边缘，输出裁去补齐部分。
- slot 1 为 Performance（AI 流畅），slot 2 为 Balanced（AI 高质量）。
  两者均为官方 V3.1 FP16 模型，不接入旧版 V3 Compact Quality。
  插值和预缩放尚未实现；DirectML 禁用 CPU EP 回退。
- 正常 GPU 播放、Anime4K 和 AI 使用 `hwdec=d3d11va`。AI 通过带 `conf`
  的 AnimeJaNai 滤镜启用；Dart 读回校验滤镜链，安装失败时撤销并恢复普通播放。
- AI 倍速播放在推理前按媒体时间选帧，保留 PTS 和音频时钟。目标推理频率
  不超过源视频正常帧率、显示刷新率与 60 FPS 上限；帧率未知时先按帧序号选帧。
  selector 与 AI 滤镜一并安装，倍速更新复用推理上下文；1× / 慢放不抽帧。
- AI 与 Anime4K 按视口、源比例及输出预算决定最终纹理尺寸，无需放大时恢复
  普通播放。窗口变化只调整纹理，同档滤镜保留；全屏过渡合并应用最终视口。
  720p 固定推理到 1440p，1080p 固定推理到 2160p；屏幕为 2K 或 4K 均不改变
  这两种推理尺寸，mpv 再缩放到实际显示区域。
- GPU 持续超预算、低吞吐或持续渲染丢帧触发降级。Dart 按窗口比较 mpv VO
  丢帧与原生渲染损失（超时跳帧加异步替换），取较大值以免重复计数。
  推理前按计划选帧不计为丢帧。原生计数不可用时仍保留 VO 和吞吐保护。
- 实时配置的 `playback_budget` 对应当前播放器在 `aji.dll` 注册的预算。
  `bt_aji_playback_budget` 同步倍速和选帧后的每秒目标帧数，慢放按源帧率
  乘以倍速计算。倍速或目标变化时重新统计，旧 GPU 采样仍正常回收。
  状态中的 `sourceFps` 保留源帧率，`budgetMs` 表示当前每帧预算。
  离线导出不使用此预算。性能降级后降低倍速可重试。

配置由 [playback_inference.cmake](../../cmake/playback_inference.cmake) 生成，
与 `aji.dll` 同目录，格式为 UTF-8 `key=value`：

```ini
backend=tensorrt
runtime_dir=playback_inference
model_dir=playback_inference/models
default_slot=1
slot1=<Performance 模型文件名>
slot2=<Balanced 模型文件名>
```

相对路径按配置文件解析。应用生成播放配置时补入 `trt_dir` 和 `engine_cache`。
可用 `stats=<路径>` 覆盖默认 `%LOCALAPPDATA%/BangumiToday/animejanai-stats.txt`；
快照最多每秒更新一次，包含后端、GPU、阶段、尺寸、计数、GPU 耗时和错误原因。
`cpu*Ms` 字段用于区分上下文争用与提交耗时，不代表 GPU 时间。
TensorRT 路径的 `gpuOutputCopyMs` 接近 0（输出直接写入缓冲区），
`gpuInputCopyMs` 仍是输入打包拷贝。

### 排查推理与播放慢帧

播放快照的 `trtReusedSession=1` 表示复用了预热会话。播放和导出汇总的
`trtGraphFrames`、`trtEnqueueFrames` 统计实际走 CUDA Graph 和直接
`enqueueV3` 的帧数，不含预热。`gpuPendingSkips` 统计因上一次 GPU 计时
尚未回收而未开启常规计时的提交次数。这些帧仍执行推理。退出时未完成的
采样或时间戳不可用也会降低覆盖率。

需要关联慢帧时，启动前设 `BANGUMI_PLAYBACK_DIAGNOSTICS=trace`。仅实时
TensorRT 播放增加 12 对独立 CUDA 事件，最多保留最近 96 条完成记录。
时间线与播放状态按相同频率写入两个文件。时间线文件名在 `stats` 路径后
追加 `.trace`，例如 `<实例>.stats.trace`。播放状态文件仍受 16 KiB 限制。
两个文件分别原子替换，读取时用 `phase`、`pipelineGeneration` 和
`framesInferred` 核对快照，按播放实例、管线代次和推理帧号去重。
应用移除滤镜配置时会清理对应时间线，需要留存时请在播放期间采集。
默认不采集时间线，设为 `0` 仍关闭实时扩展统计。额外事件可能扰动计时，
不用于正式吞吐对照，也不参与帧预算判定。

- `traceSubmitted`、`traceCompleted` 和 `traceMissed` 分别为提交尝试、
  已收集和漏采的累计次数。槽满、提交中断或事件无法回收均计入漏采，
  剩余为仍可回收的在途事件。`traceFailed=1` 表示提交或追踪出现错误。
  事件未就绪时不等待，槽满时不覆盖在途记录。
- `inferenceTrace` 用分号分隔记录。各列依次为推理帧号、主机提交前和
  观察到完成时的单调时钟微秒、相对本管线首个参考事件的 GPU 起点毫秒、
  推理区间毫秒、该帧是否开启了常规 GPU 计时（0 或 1）。
- 同一快照的 `filterCalls` 为当前管线累计记录数，`filterTrace` 保留最近
  512 条调用，按播放实例、`pipelineGeneration` 和调用序号去重。分号分隔
  记录，列为调用序号、种类、进入桥接层时间、取得互斥锁时间、记录时间、
  当前已提交帧数、票据。三个时间均与 `inferenceTrace` 共用单调时钟微秒。
  - `P` 是已建立管线时的 `aji_poll`，取锁即记录，票据为 0。mpv 此时
    还没检查输出需求或读取新输入，同一帧可以轮询多次。
  - `I` 在 `aji_infer` 成功返回前记录，包含本次快照准备开销，下一次
    快照才可见。用已提交帧数匹配推理帧号。
  - `W` 是已成功完成的 `aji_wait`。用票据匹配被等待的 `I`，它可以
    早于当前提交数。切换管线、起播或结尾排空时不假定固定的帧号差。
- 分析长提交间隔时，先核对调用序号连续，再拆分上次提交到返回、
  等待旧票据、下次轮询前的间隔、轮询至推理入口、入口至本次提交。
  轮询间隔也包括调度和等待下游的时间，不能直接当作解码耗时。
- 在短窗口内，对每条记录用主机提交时刻减 GPU 起点得到参考时刻下界，
  用主机观察时刻减 GPU 终点得到上界。统一单位后取交集，留出计时精度
  与时钟漂移余量。交集为空或过宽时不能精确定位。将区间与同进程渲染
  日志的 `gpu_wait_start_steady_us` 和 `copy_wait` 毫秒对齐。起点为 0 表示
  未测量。一次等待可覆盖多次推理，渲染序号与推理帧号不能直接对应。

## 准备与打包

在项目根目录执行，需要 VS x64 C++ 工具链、CMake 和 Windows SDK：

```powershell
./scripts/prepare_playback_inference.ps1
./scripts/verify_playback_inference_prerequisites.ps1 `
  -RuntimeDirectory .dart_tool/playback_inference/base/runtime

cmake -S windows/playback/inference -B .dart_tool/playback_inference/build `
  -A x64 `
  -DPLAYBACK_ORT_SDK_DIR="$PWD/.dart_tool/playback_inference/base/sdk/onnxruntime" `
  -DPLAYBACK_DML_SDK_DIR="$PWD/.dart_tool/playback_inference/base/sdk/directml" `
  -DPLAYBACK_TRT_SDK_DIR="$PWD/.dart_tool/playback_inference/base/sdk/tensorrt"
cmake --build .dart_tool/playback_inference/build --config Release
```

`fxc.exe` 在构建期生成内嵌着色器，可用 `PLAYBACK_FXC_EXECUTABLE` 指定路径。
准备脚本按锁文件校验并提取模型、ORT、DirectML、CRT 和 SDK 头文件，不执行
CRT 安装包。默认输出为 `.dart_tool/playback_inference/base`；现有输出只校验复用，
依赖或 NOTICE 变化时须重新准备资源，可用 `-OutputDirectory` 指定新目录。

本地发布脚本 `dev_build.ps1` 和 release CI 已调用准备脚本。直接使用
`flutter run` / `flutter build` 前需先手工准备资源，CMake 只校验，不自动下载缺失资源。
应用 CMake 构建垫片并安装为 `aji.dll`，
配置及四个 CRT DLL 放在可执行文件旁，基础推理资源与许可放在 `playback_inference/`。
SDK 头文件和 NVIDIA 大运行库不进入应用包；`verify_windows_bundle.ps1` 校验
哈希、x64 PE、依赖闭合与模型 slot。第三方归属见 [NOTICE](THIRD_PARTY_NOTICES.txt)，
固定 libmpv 的来源与 GPL 构建限制见 [libmpv NOTICE](../../licenses/libmpv/NOTICE.md)。

## TensorRT 组件与引擎

版本与文件以 [组件锁](trt-components.lock.json) 和 [SDK 锁](trt-sdk.lock.json) 为准。
当前对齐 AnimeJaNai 3.11.1 的 ABI v9，固定 TensorRT 11.4.0.106 / CUDA 13.4，
仅开放 SM89、SM90、SM100、SM120，
要求实际播放 D3D11 adapter 对应 NVIDIA CUDA device，驱动 API 版本至少 13040。

用户在设置中主动下载组件，选择画质不会自行下载。组件按架构校验并安装到
系统文档目录下的 `BangumiToday/playback-tensorrt/11.4.0.106/sm<架构>`，通常为
`Documents/BangumiToday/playback-tensorrt/11.4.0.106/sm<架构>`；
旧版 `%LOCALAPPDATA%/BangumiToday/playback-tensorrt` 中的已知数据会尝试迁移，
实际路径以应用解析的目录为准，避免 MSIX 对 LocalAppData 的重定向差异。
不安装 Toolkit、驱动或修改 PATH。

组件源为上游 `animejanai-inference` 的 `runtime-2` 固定运行库包；包内文件
直接位于归档根目录，逐文件清单包含 TensorRT 第三方声明。推理桥继续由本项目
构建，不使用上游推理 DLL；ABI v9 的时序接口报告无时序模型，不启用 RIFE。
从旧版升级时需重新准备基础资源和 TensorRT SDK；准备脚本遇到旧版输出会拒绝
复用，可先清理 `.dart_tool/playback_inference/base`，或指定新的输出目录。

开发者可独立准备：

```powershell
./scripts/prepare_playback_tensorrt.ps1 -HeadersOnly
./scripts/prepare_playback_tensorrt.ps1 -ComputeCapability 89
```

基础准备脚本已自动执行 `-HeadersOnly`；组件参数也接受 `90`、`100`、`120`。
设置页“组件与引擎”标题旁的刷新图标重新检测显卡并强制校验组件，检查期间显示
进度环，安装或预编译期间禁用。安装后按 1080p 高质量 → 1080p 流畅 →
720p 高质量 → 720p 流畅的顺序预编译四个常用引擎，其他尺寸按需构建。
预编译与播放使用同一模型、尺寸和缓存规则。
构建使用受限子进程、GPU 锁、取消和 15 分钟超时；引擎校验并预热后原子发布，
缓存身份包含模型、尺寸、版本、驱动和 GPU。活动引擎有租约保护，缓存预算 4 GiB。
GPU 的持久身份使用 CUDA UUID，不包含随 Windows 重启变化的 adapter LUID；
进程内准备记录与构建互斥仍使用 LUID。该身份格式变更会使旧引擎重新准备一次，
随后同一 GPU 的缓存可跨系统重启复用，其他兼容性字段仍严格校验。

编译日志从组件 SHA-256 校验开始记录，包含文件校验进度、阶段耗时、缓存检查、
`trtexec --verbose` 输出、每 5 秒的编译存活提示、引擎加载与 GPU 预热、缓存发布。
状态显示当前阶段及累计耗时；单份日志最多 128 MiB，界面只读取有界尾部。
播放配置为每一代创建独立 Windows 取消事件，点击取消会立即发出信号，
无需等待播放操作队列；文件哈希每 64 KiB 检查取消，编译子进程等待也监听该事件。
已进入 TensorRT/CUDA 的同步驱动调用仍须返回后才能安全释放资源。

## 验证边界

2026-11-15 通过隔离的持久缓存身份功能检查，覆盖 LUID / 设备序号变化后的复用，
以及 GPU UUID、模型、尺寸、驱动、TensorRT / CUDA 版本变化后的失效。
基础包已恢复为两个 V3.1 模型并通过资源校验，未启动应用或构建完整项目。

3.11.1 适配已核对官方发行清单和各架构组件哈希，并通过 ABI v9 必需导出、
结构布局、独立推理桥编译、新 libmpv / TensorRT DLL 加载，以及 SM89 组件
安装和应用端扁平归档解包校验。19 项现有 Dart 功能回归通过；未启动应用或
构建完整项目，真实播放和其他架构的推理仍需手工验收。

已有隔离检查覆盖帧转换、同步、ABI、缓存、组件安装及纯 Dart 控制逻辑，
并做过 RTX 4070 Laptop 的独立原生链路短片段复测。
本轮另用一次性原生 harness 验证了映射缓冲区的写入与读取：TensorRT 输出直接
落在 D3D11 缓冲区，转换着色器的亮度结果与 CPU 参考逐点一致（9424 个样本最大
差 0 个码值），输出回写耗时从播放实测的 1.26 ms/帧降到 0.002 ms/帧。
这些结果不代表完整 Flutter 播放或各支持架构均已验收。
长播放、PTS / seek / 暂停 / 连播、全屏切换、设备对齐与恢复、画质及端到端性能、
干净 Windows/MSIX 环境仍需手工验收；SM90 / SM100 / SM120 实机验证、
项目托管组件、完整 TensorRT 许可材料和固定 LGPL 构建仍待落实。
完整目标与后续工作见 [接入方案](../../../docs/feat/animejanai-onnx.md)。
