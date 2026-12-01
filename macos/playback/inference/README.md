# macOS AnimeJaNai 帧桥

独立的 arm64 `libbt_animejanai.dylib`，仅通过 `aji_macos.h` 中的 C ABI
与自编 mpv 滤镜连接。项目与库均要求 macOS 15.0 或更高版本，固定模型使用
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

两次 Metal 提交与 Core ML 预测均同步等待完成。输入 pixel buffer 和 plane
纹理引用保留到提交完成后，`process` 成功返回 +1 引用的输出 buffer，由调用方
`CVPixelBufferRelease`。输出使用 2×2 box chroma，标记为 center；滤镜的
`AVFrame` 元数据也应标记 center。没有帧时序修改，flush 由 `reset` 清理缓存。

张量采用 `OneComponent16Half` pixel buffer，NCHW 通道映射为 `W×3H` 纹理。
Metal 与 Core ML 共享 IOSurface，正常路径不访问张量的 CPU 指针；检查实际
row pitch 与 `MLMultiArray.strides`，避免将有行填充的存储当成紧密排列。

Core ML 可以忽略 `outputBackings`；此时按返回张量的实际 strides 拷贝到
按需分配的共享 Metal buffer，并累计 `output_copy_bytes`。`input_copy_bytes` 仅表示
本帧桥的显式 CPU 拷贝；Core ML 内部复制成本未知，不能将此链路宣称为零复制。
`output_backing_used`、GPU 转换时间和预测时间用于观察，不替代持续吞吐测量。
输出池分配阈值限制当前格式的在途 buffer，耗尽时明确返回错误，不等待下游释放。

模型准备阶段将锁定图两端的多步重排替换为原生 `pixel_unshuffle(2)` /
`pixel_shuffle(4)`，净放大仍为 2×，CRD 通道顺序及学习权重不变。
运行时保持 `MLComputeUnitsAll` 和原有累加精度。FastPrediction 的 M2 热态吞吐
更好，但首次 specialization 曾耗时 6–32 秒；在后台准备接入前保留默认策略，
避免超过播放器的 3 秒输出确认窗口。

调用方检查所有返回值，任何模型、GPU、色彩或预算错误都应保留普通播放。
同一 context 的操作内部串行化；`close` 必须由调用方安排在所有操作结束之后。
不允许把输入的 HDR、非方形像素、旋转或隔行元数据伪标为 BT.709 SDR。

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
