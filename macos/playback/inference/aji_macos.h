#ifndef BT_AJI_MACOS_H
#define BT_AJI_MACOS_H

#include <CoreVideo/CoreVideo.h>
#include <stddef.h>
#include <stdint.h>

#if defined(__cplusplus)
extern "C" {
#endif

#define BT_AJI_MACOS_ABI_VERSION 1u

#if defined(__GNUC__)
#define BT_AJI_MACOS_API __attribute__((visibility("default")))
#else
#define BT_AJI_MACOS_API
#endif

typedef struct bt_aji_macos_context bt_aji_macos_context;
typedef struct bt_aji_macos_pipeline bt_aji_macos_pipeline;

enum bt_aji_macos_result {
  BT_AJI_MACOS_OK = 0,
  BT_AJI_MACOS_PENDING = 1,
  BT_AJI_MACOS_INVALID_ARGUMENT = -1,
  BT_AJI_MACOS_UNSUPPORTED = -2,
  BT_AJI_MACOS_MODEL_ERROR = -3,
  BT_AJI_MACOS_GPU_ERROR = -4,
  BT_AJI_MACOS_RESOURCE_LIMIT = -5,
  BT_AJI_MACOS_INTERNAL_ERROR = -6,
};

typedef struct bt_aji_macos_config {
  uint32_t struct_size;
  uint32_t abi_version;
  // UTF-8 paths; strings are copied by create. Model must be .mlmodelc,
  // .mlpackage or .mlmodel; a package is compiled into the writable cache.
  const char* model_path;
  const char* cache_directory;
  // Lowercase SHA-256 of the pinned model/conversion manifest. The caller
  // verifies model assets before create; this key namespaces compiled cache.
  const char* manifest_sha256;
  // Exact FP16 NCHW feature names, normally "input" and "output".
  const char* input_name;
  const char* output_name;
  // First release supports 1280x720 and 1920x1080, fixed 2x output.
  uint32_t input_width;
  uint32_t input_height;
  // At most this many IOSurface buffers may be allocated by the output pool.
  // 0 selects the default (6); values above 12 are rejected.
  uint32_t output_pool_limit;
  uint32_t reserved;
} bt_aji_macos_config;

typedef struct bt_aji_macos_status {
  uint32_t struct_size;
  int32_t last_result;
  uint64_t processed_frames;
  uint64_t input_copy_bytes;
  uint64_t output_copy_bytes;
  double last_input_gpu_ms;
  double last_prediction_ms;
  double last_output_gpu_ms;
  uint32_t input_width;
  uint32_t input_height;
  uint32_t output_width;
  uint32_t output_height;
  uint32_t output_backing_used;
  uint32_t reserved;
  char gpu_name[128];
  char error[512];
} bt_aji_macos_status;

// Calls on the same context are serialized internally. close must not run
// concurrently with any call. No C++ or Objective-C exception crosses the ABI.
BT_AJI_MACOS_API int bt_aji_macos_create(
    const bt_aji_macos_config* config, bt_aji_macos_context** context);

// Load and warm a FastPrediction model on a background worker before installing
// the video filter. The opaque process-local ID owns the loaded model until
// release_prepared; active contexts retain it independently. This can take tens
// of seconds and must never be called on a playback or UI thread. The output ID
// is set to zero on error; the function returns a bt_aji_macos_result code.
BT_AJI_MACOS_API int bt_aji_macos_prepare(
    const bt_aji_macos_config* config, uint64_t* prepared_model);
// Async callers reserve ownership before starting their worker. Releasing that
// ID while prepare_reserved is running removes registry ownership immediately;
// the worker will dispose its eventual model even if the caller/engine is gone.
BT_AJI_MACOS_API int bt_aji_macos_reserve_prepared(uint64_t* prepared_model);
BT_AJI_MACOS_API int bt_aji_macos_prepare_reserved(
    const bt_aji_macos_config* config, uint64_t prepared_model);
BT_AJI_MACOS_API int bt_aji_macos_create_prepared(
    const bt_aji_macos_config* config, uint64_t prepared_model,
    bt_aji_macos_context** context);
BT_AJI_MACOS_API void bt_aji_macos_release_prepared(uint64_t prepared_model);

// Single owner thread. The callback can run on a worker before submit returns.
// It may only signal the owner and must remain valid through pipeline_close.
BT_AJI_MACOS_API int bt_aji_macos_pipeline_create(
    const bt_aji_macos_config* config, uint64_t prepared_model,
    void (*wakeup)(void*), void* opaque, bt_aji_macos_pipeline** pipeline);
// Retains input on success. PENDING means both slots are occupied.
BT_AJI_MACOS_API int bt_aji_macos_pipeline_submit(
    bt_aji_macos_pipeline* pipeline, CVPixelBufferRef input);
// Take the oldest completion (+1 output) or return PENDING without consuming.
// processing_ms estimates the service interval, excluding idle time.
BT_AJI_MACOS_API int bt_aji_macos_pipeline_receive(
    bt_aji_macos_pipeline* pipeline, CVPixelBufferRef* output,
    bt_aji_macos_status* status, double* processing_ms);
// Both calls wait for outstanding work and callbacks and discard old frames.
BT_AJI_MACOS_API void bt_aji_macos_pipeline_reset(bt_aji_macos_pipeline* pipeline);
BT_AJI_MACOS_API void bt_aji_macos_pipeline_close(bt_aji_macos_pipeline* pipeline);

// Input is borrowed. Success returns a +1 retained IOSurface CVPixelBuffer;
// caller releases it using CVPixelBufferRelease. Output is NULL on failure.
// Accepts video-range NV12/P010, BT.709 SDR, with the configured dimensions.
// This synchronous first implementation waits for both Metal stages before
// returning; Core ML may copy memory internally, so it is not zero-copy.
BT_AJI_MACOS_API int bt_aji_macos_process(
    bt_aji_macos_context* context, CVPixelBufferRef input,
    CVPixelBufferRef* output);

// Flushes reusable Core Video caches. The model has no temporal state.
BT_AJI_MACOS_API int bt_aji_macos_reset(bt_aji_macos_context* context);
BT_AJI_MACOS_API int bt_aji_macos_get_status(
    bt_aji_macos_context* context, bt_aji_macos_status* status);
BT_AJI_MACOS_API void bt_aji_macos_close(bt_aji_macos_context* context);

// Thread-local diagnostic for failed create calls, copied into caller storage.
BT_AJI_MACOS_API void bt_aji_macos_last_error(char* error, size_t capacity);

#if defined(__cplusplus)
}
#endif

#endif
