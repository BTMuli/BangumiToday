# macOS AnimeJaNai 帧桥

独立的 arm64 `libbt_animejanai.dylib`，通过 `aji_macos.h` 中的 C ABI
连接 Dart 后台 worker 与自编 mpv 滤镜。项目与库均要求 macOS 15.0 或更高版本，固定模型使用
Core ML specification 9；创建推理上下文时也会检查系统版本。

输入限 IOSurface 承载的 1280×720 / 1920×1080、BT.709 SDR、video-range
NV12 / P010；模型为单输入、单输出、FP16 NCHW、固定 2×。调用方先校验
模型包清单与每个资源的 SHA-256，再将清单摘要传入配置。模型编译缓存按
清单摘要、系统构建版本、源路径及尺寸隔离，文件锁和原子目录移动协调多个播放进程。

```text
CVPixelBuffer YUV → Metal BT.709 转换 → IOSurface FP16 NCHW
  → Core ML prediction（请求 IOSurface 输出 backing）
  → Metal BT.709 转换 → IOSurface NV12 / P010 输出池
```

同步接口逐步等待两次 Metal 提交与 Core ML 预测完成。输入 pixel buffer 和 plane
纹理引用保留到提交完成后，`process` 成功返回 +1 引用的输出 buffer，由调用方
`CVPixelBufferRelease`。输出使用 2×2 box chroma，标记为 center；滤镜的
`AVFrame` 元数据也应标记 center。没有帧时序修改，flush 由 `reset` 清理缓存。

张量采用 `OneComponent16Half` pixel buffer，NCHW 通道映射为 `W×3H` 纹理。
Metal 与 Core ML 共享 IOSurface，正常帧处理不访问张量的 CPU 指针；检查实际
row pitch 与 `MLMultiArray.strides`，避免将有行填充的存储当成紧密排列。

Core ML 可以忽略 `outputBackings`；此时按返回张量的实际 strides 拷贝到
按需分配的共享 Metal buffer，并累计 `output_copy_bytes`。`input_copy_bytes` 仅表示
本帧桥的显式 CPU 拷贝；Core ML 内部复制成本未知，不能将此链路宣称为零复制。
`output_backing_used`、GPU 转换时间和预测时间用于观察，不替代持续吞吐测量。
输出池分配阈值限制当前格式的在途 buffer，耗尽时明确返回错误，不等待下游释放。

新导出的 `metal-crd4-v3` 包保留原生 `pixel_unshuffle(2)`，将末端卷积的
`[1,48,H/2,W/2]` FP16 结果直接交给 Metal。每线程还原一个 4×4 块，按原顺序
写出四组 2×2 亮度和色度。48 个平面共用带行距的 IOSurface buffer 视图，
映射失败或 Core ML 未采用 backing 时按实际 strides 复制到紧密排列的备用缓冲。
学习权重、净放大倍率和输出颜色契约不变。旧 `native-pixel-rearrange-v2` 包
仍走三通道路径。已有旧缓存时，先移走原模型目录或指定新的
`--output-directory`，重新运行 `scripts/prepare_macos_animejanai.py` 并打包新资源。
运行时保持 `MLComputeUnitsAll` 和原有累加精度。生产链路先调用
`bt_aji_macos_reserve_prepared` 预留进程内 token，再由后台 worker 调用
`bt_aji_macos_prepare_reserved`，使用 FastPrediction / Infrequent 加载模型并执行
一次预测预热。预热以 CPU 清零新分配的输入张量，完成后才将模型填入预留 slot；
首次准备可能持续数十秒，期间继续当前播放，模型准备完成后才安装 AI 滤镜。
`bt_aji_macos_prepare` 则提供同步预留并准备的组合入口。

滤镜配置的必需字段 `prepared_model` 是上述 token 的无符号十进制表示，不能跨进程
复用。生产滤镜通过 `bt_aji_macos_pipeline_create` 建立双槽，内部使用
`bt_aji_macos_create_prepared` 检查模型路径、清单摘要、
特征名称及尺寸与 token 一致，分配独立帧资源，但不重新加载或特化模型；缺失、
已释放或不匹配的 token 明确失败。尚在准备的 slot 使用 `try_lock` 检查并立即失败，
不阻塞播放线程等待后台模型。`bt_aji_macos_create` 保留默认优化策略，供独立
探针使用，不作为生产滤镜的回退路径。

注册表和活动 context 各自保留共享模型的引用。`bt_aji_macos_release_prepared`
移除注册表引用后，已有 context 仍可继续预测；最后一个引用释放后才销毁模型。
同一流水线的两个槽独立持有张量与输出 backing，共用模型、Metal 队列和输出池。
两条串行队列允许相邻帧的颜色转换与预测重叠。两槽与备用缓冲的实际总预算
加输出池超过设备建议工作集的一半时，滤镜退回单槽同步处理。

`pipeline_submit` 保留输入引用。`pipeline_receive` 按提交顺序取出完成的输出。
两槽占满或队首尚未完成时相应接口返回 `BT_AJI_MACOS_PENDING`。工作线程只发送
唤醒通知，mpv 线程负责帧元数据和 pin 操作。上游 EOF 和尺寸切换等待先前结果排空。
重置和关闭等待已提交的工作及回调退出，释放旧帧。
每个播放器保留一个已准备模型，关闭 AI 后再次开启可复用；替换模型或关闭播放器时
释放其 token。取消后台准备或关闭播放器时，立即调用
`bt_aji_macos_release_prepared` 移除预留 slot，无需等待 Core ML 完成或 worker
返回结果。已开始的 worker 自持 slot 的 `shared_ptr`，无法中断的特化完成后
自然释放最终模型，且不能重新注册已取消的 token；即使 Flutter engine 已关闭、
结果回调无法送达，也不依赖回调清理模型。

调用方检查所有返回值，任何模型、GPU、色彩或预算错误都应保留普通播放。
同一 context 的操作内部串行化；`close` 必须由调用方安排在所有操作结束之后。
不允许把输入的 HDR、非方形像素、旋转或隔行元数据伪标为 BT.709 SDR。
同步路径的 `processingMs` 是完整调用耗时。双槽连续供帧时使用相邻输出完成间隔，
输入晚于上次预测完成时取预测耗时与两次 Metal 执行总耗时的较大值，排除断供等待。
播放器按 `processingMs` 自动调整推理前的选帧。两个新样本连续超预算时，
以 15% 余量估算能力，并按源帧率及播放速度的整数分频降低保留帧率；
24 FPS、50 / 90 ms 的例子分别降为 12 / 8 FPS。正常 1× 同样适用，
通过原生 `frame-rate` 命令原位调整，保留输入 PTS，不重载模型或改变音频速度。
渲染端 VO 掉帧连续两个窗口超过阈值时，同样先按整数分频降低一档，
不因旧的 1% 掉帧阈值直接关闭 AI。原位改档命令成功后，留出 4 秒恢复期，
让既有队列和音画同步追赶完成；恢复期后的新窗口才参与判定。
恢复需要八个连续好样本，渲染端也不能有掉帧压力；新档保留 30% 余量，
每次只升一档。最低自动抽帧档不低于 4 个 wall FPS；无法继续降档时仍
连续三个窗口不满足预算或渲染要求，或严重停顿时，才恢复普通播放。
暂停、缓冲、准备期、跳转与长采样间隔不积累旧证据；模型及媒体替换清空已测能力，
未知源帧率时不推断采样频率。Windows 保持原有倍速抽帧策略。

## 严格定时供帧工具

`bt_aji_paced` 只在显式指定目标时构建。它使用正式双槽接口，轮换高频、
灰阶渐变和固定种子噪声三种 1080p NV12 输入。先预热 5 帧，再按 24 FPS
绝对时间供帧。严格定时器合并多个到期事件时仍保留每帧的计划时间。
工具不修改播放器供帧、选帧或 PTS。使用已校验的模型目录以及独立缓存目录。

```sh
work="$PWD/temp/macos-paced"
models="$PWD/.dart_tool/macos_animejanai/models"
python3 scripts/prepare_macos_animejanai.py --verify-only --output-directory "$models" &&
cmake -S macos/playback/inference -B "$work/build" -DCMAKE_BUILD_TYPE=Release &&
cmake --build "$work/build" --target bt_aji_paced &&
"$work/build/bt_aji_paced" "$models" "$work/cache" 2880 > "$work/frames.csv"
```

CSV 中唤醒、提交和输出完成时间都相对于各帧的计划供帧时刻，单位为 ms。
提交时间包含双槽背压。完成时刻由工作线程记录，排空后统一写出。
标准错误输出中的 `late` 统计交付超过两个帧周期的数量，不能代表实际播放掉帧。
`peak_debt_ms` 为任一连续区间内预测累计耗时减去对应帧时间预算的最大正差值。

## 无界面测量（2026-12-10）

Apple M2 上使用同一合成高频 NV12 帧，原策略与后台预热 FastPrediction
串行对比；每组额外预热 5 帧、测量 45 帧，每次释放输出。耗时包括两次
Metal 转换、Core ML 预测及同步等待，不含解码、字幕、mpv / Flutter 渲染。

| 输入 / 模型 | 默认 → FastPrediction P50 | 帧桥吞吐 |
| --- | ---: | ---: |
| 720p Performance | 40.8 → 24.8 ms | 25.3 → 40.8 FPS |
| 1080p Performance | 72.5 → 50.3 ms | 13.7 → 20.1 FPS |
| 720p Balanced | 59.8 → 38.1 ms | 16.7 → 25.8 FPS |
| 1080p Balanced | 131.9 → 87.9 ms | 7.5 → 11.3 FPS |

四组各检查 NV12 / P010，共八组输出与默认策略逐像素一致，均采用输出 backing，
正常帧路径显式 CPU 复制为零。首次试跑模型准备约 4.8–22.4 秒；复用已预热模型
创建 context 约 0.5–6.1 ms。已验证跨线程准备、共享模型并发 context、释放 token
后活动 context 继续预测、未完成准备的即时取消及 Dart worker 事件循环响应。
这些是短时合成帧结果，受系统缓存、后台负载和温度影响，不代表端到端实时帧率。

独立构建（不构建或启动应用）：

```sh
cmake -S macos/playback/inference \
  -B temp/macos-janai-native-check/inference/build \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0
cmake --build temp/macos-janai-native-check/inference/build
```

接口依据：[Core ML 输出 backing](https://developer.apple.com/documentation/coreml/mlpredictionoptions/outputbackings)、
[MLMultiArray 指针和 strides](https://developer.apple.com/documentation/coreml/mlmultiarray)、
[IOSurface 张量](https://developer.apple.com/documentation/coreml/mlmultiarray/init(pixelbuffer:shape:))、
[预测优化策略](https://developer.apple.com/documentation/coreml/mlspecializationstrategy/fastprediction)、
[Core Video Metal 纹理映射](https://developer.apple.com/documentation/corevideo/cvmetaltexturecachecreatetexturefromimage(_:_:_:_:_:_:_:_:_:))。
